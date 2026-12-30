#Requires -Version 7.6
<#
.SYNOPSIS
    Runs test sets of agents with the evaluation of Copilot Studio, and fails when too few answers are good.
.DESCRIPTION
    Runs from Azure Pipelines in two ways:
      deploy-solutions   after Deploy-Solution.ps1, in TEST, for the solutions with agentTests in their solution.yaml. Tests the
                         published version, which is the one that users get.
      test-agent         by hand, for one agent in any environment except production. Without the name of a test set it only
                         lists the test sets, which is free and shows whether the service connection has access.
    Every test costs Copilot Credits.
    The log has the outcome of each test case, and the reason when it failed. Copilot Studio shows the answers only to the
    one who started the test, which is the pipeline here.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER EnvironmentName
    Name of the environment in environments/ or business-lines/, such as dev.
.PARAMETER AgentName
    Name of the agent in Copilot Studio, or its schema name.
.PARAMETER TestSetName
    Name of the test set. Leave it out to list the test sets of the agent.
.PARAMETER ConnectionId
    Copilot Studio connection of the user who asks the questions. Without it, nobody is signed in.
.PARAMETER Published
    Tests the published version of the agent instead of the draft.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'Package')] [string] $PackageDirectory,
    [Parameter(Mandatory, ParameterSetName = 'Agent')] [string] $ConfigurationRoot,
    [Parameter(Mandatory, ParameterSetName = 'Agent')] [string] $EnvironmentName,
    [Parameter(Mandatory, ParameterSetName = 'Agent')] [string] $AgentName,
    [Parameter(ParameterSetName = 'Agent')] [string] $TestSetName,
    [Parameter(ParameterSetName = 'Agent')] [string] $ConnectionId,
    [Parameter(ParameterSetName = 'Agent')] [switch] $Published
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')
$api = 'https://api.powerplatform.com'

function Invoke-Evaluation {
    param([string] $Path, [string] $Method = 'Get', $Body)

    # Starting a test again after an error could run it twice, and pay for it twice.
    $attempts = $Method -eq 'Post' ? 1 : 4
    try { Invoke-Api "$api/copilotstudio/environments/${Path}?api-version=2024-10-01" $api $Method $Body $attempts } catch {
        if ([int]$_.Exception.Response.StatusCode -notin 401, 403) { throw }
        throw "Copilot Studio only lets a signed-in user test an agent, not a service connection: $_`nSee 'Test the agents' in docs/runbooks/solutions.md."
    }
}

# --- What to test ----------------------------------------------------------------------------------------------------
if ($PackageDirectory) {
    $requests = @(foreach ($solution in Get-Content "$PackageDirectory/solutions.json" -Raw | ConvertFrom-Json) {
            if (-not $solution.environments.test) { continue }
            foreach ($test in $solution.agentTests | Where-Object { $_ }) {
                @{
                    Target = $solution.environments.test; Agent = $test.agent; TestSet = $test.testSet; PassRate = $test.passRate ?? 100
                    Connection = $test.connectionId; Published = $true; RunName = "$($solution.version) from deploy-solutions"
                }
            }
        })
    if (-not $requests) { Write-Host 'No solution in this run has agentTests.'; return }
} else {
    . (Join-Path $PSScriptRoot '../configuration/Environment.ps1')
    $files = Read-EnvironmentFile (Resolve-Path $ConfigurationRoot).Path
    $settings = $files[$EnvironmentName]
    if (-not $settings) { throw "There is no environment '$EnvironmentName' in environments/ or business-lines/. There is: $(($files.Keys | Sort-Object) -join ', ')." }
    # A question can make the agent do something, such as sending a message.
    if ($settings.stage -eq 'prod') { throw "$EnvironmentName is a production environment. Test the agent in another one." }
    $requests = @(@{
            Target = @{ name = $EnvironmentName; domain = $settings.domain }; Agent = $AgentName; TestSet = $TestSetName; PassRate = 100
            Connection = $ConnectionId; Published = [bool]$Published; RunName = "$env:BUILD_BUILDNUMBER from test-agent"
        })
}

# --- Find all test sets before the first one starts ------------------------------------------------------------------
$environments = Get-Environment
$tests = @(foreach ($request in $requests) {
        $target = $request.Target
        $environment = $environments | Where-Object { $_.properties.linkedEnvironmentMetadata.domainName -eq $target.domain }
        if (-not $environment) { throw "The service connection does not see the environment $($target.name) ($($target.domain)) in this tenant." }
        $url = $environment.properties.linkedEnvironmentMetadata.instanceUrl.TrimEnd('/')
        $agents = @(Read-ApiList "$url/api/data/v9.2/bots?`$select=botid,name,schemaname" $url)
        $agent = @($agents | Where-Object { $request.Agent -in $_.schemaname, $_.name })
        if ($agent.Count -ne 1) {
            throw "$($target.name) has $($agent.Count) agents with the name '$($request.Agent)', instead of one. It has: $(($agents | ForEach-Object { "$($_.name) ($($_.schemaname))" }) -join ', ')."
        }
        $path = "$($environment.name)/bots/$($agent[0].botid)/api/makerevaluation"
        $sets = @((Invoke-Evaluation "$path/testsets").value | Where-Object state -EQ 'Active')
        if (-not $request.TestSet) {
            Write-Host "The service connection can read the test sets of $($request.Agent) in $($target.name). There are $($sets.Count):"
            foreach ($set in $sets) { Write-Host "  $($set.displayName) ($($set.totalTestCases) test cases)" }
            return
        }
        $set = @($sets | Where-Object displayName -EQ $request.TestSet)
        if ($set.Count -ne 1) {
            throw "$($request.Agent) has $($set.Count) active test sets with the name '$($request.TestSet)' in $($target.name), instead of one. It has: $($sets.displayName -join ', ')."
        }
        [pscustomobject]@{
            Name = "$($request.Agent), $($request.TestSet)"; Path = $path; TestSet = $set[0].id; RunName = $request.RunName
            PassRate = $request.PassRate; Connection = $request.Connection; Published = $request.Published
        }
    })

# --- Run them one by one, because an agent can only run one at a time ------------------------------------------------
# The sign-in lasts at least an hour, and cannot be renewed.
$deadline = [datetime]::UtcNow.AddMinutes(45)
$failed = @(foreach ($test in $tests) {
        $body = @{ evaluationRunName = $test.RunName; runOnPublishedBot = $test.Published }
        if ($test.Connection) { $body.mcsConnectionId = $test.Connection }
        $id = (Invoke-Evaluation "$($test.Path)/testsets/$($test.TestSet)/run" Post $body).runId
        do {
            Start-Sleep -Seconds 15
            $run = Invoke-Evaluation "$($test.Path)/testruns/$id"
            if ([datetime]::UtcNow -gt $deadline) { throw "The tests take longer than 45 minutes. $($test.Name) is $($run.state)." }
        } while ($run.state -in 'Queued', 'InProgress', 'Unknown')

        $passed = 0
        foreach ($case in $run.testCasesResults | Where-Object { $_ }) {
            $good = $case.metricsResults -and (@($case.metricsResults.result.status) -ne 'Pass').Count -eq 0
            if ($good) { $passed++ }
            Write-Host "$($good ? 'passed' : 'FAILED') $($case.testCaseId)"
            foreach ($metric in $case.metricsResults | Where-Object { $_ -and $_.result.status -ne 'Pass' }) {
                # A model wrote the reason. Without ## Azure DevOps cannot take a part of it for a command.
                $reason = "$($metric.result.errorReason) $($metric.result.aiResultReason)" -replace '\s+', ' ' -replace '#+', '#'
                Write-Host "  $($metric.type) $($metric.result.status): $($reason.Trim())"
            }
        }
        $rate = $run.totalTestCases ? [Math]::Floor(100 * $passed / $run.totalTestCases) : 0
        Write-Host "$($test.Name): $passed of $($run.totalTestCases) test cases passed ($rate%), and $($test.PassRate)% is needed. State: $($run.state)."
        if ($run.state -ne 'Completed' -or $rate -lt $test.PassRate) { $test.Name }
    })
if ($failed) { throw "These tests did not pass: $($failed -join '; '). The reasons are above." }
