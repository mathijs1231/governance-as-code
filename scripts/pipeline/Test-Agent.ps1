#Requires -Version 7.6
<#
.SYNOPSIS
    Runs the test sets of agents in TEST with the evaluation of Copilot Studio, and fails when too few answers are good.
.DESCRIPTION
    Runs from Azure Pipelines, after Deploy-Solution.ps1, for the solutions with agentTests in their solution.yaml. Tests the
    published version, which is the one that users get. Every run costs Copilot Credits.
    The log has the outcome of each test case, and the reason when it failed. Copilot Studio shows the answers only to the
    one who started the test, which is the pipeline here.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDirectory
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
        throw "Copilot Studio does not let the service connection test this agent: $_`nSee 'Test the agents' in docs/runbooks/solutions.md."
    }
}

$solutions = @(Get-Content "$PackageDirectory/solutions.json" -Raw | ConvertFrom-Json | Where-Object { $_.agentTests -and $_.environments.test })
if (-not $solutions) { Write-Host 'No solution in this run has agentTests.'; return }
$environments = Get-Environment

# --- Find all test sets before the first one starts ------------------------------------------------------------------
$tests = @(foreach ($solution in $solutions) {
        $target = $solution.environments.test
        $environment = $environments | Where-Object { $_.properties.linkedEnvironmentMetadata.domainName -eq $target.domain }
        $url = $environment.properties.linkedEnvironmentMetadata.instanceUrl.TrimEnd('/')
        foreach ($test in $solution.agentTests) {
            $agent = Read-ApiList "$url/api/data/v9.2/bots?`$select=botid&`$filter=schemaname eq '$($test.agent)'" $url | Select-Object -First 1
            if (-not $agent) { throw "$($target.name) has no agent $($test.agent)." }
            $path = "$($environment.name)/bots/$($agent.botid)/api/makerevaluation"
            $sets = @((Invoke-Evaluation "$path/testsets").value | Where-Object state -EQ 'Active')
            $set = @($sets | Where-Object displayName -EQ $test.testSet)
            if ($set.Count -ne 1) {
                throw "$($test.agent) has $($set.Count) active test sets with the name '$($test.testSet)' in $($target.name), instead of one. It has: $($sets.displayName -join ', ')."
            }
            [pscustomobject]@{
                Name = "$($test.agent), $($test.testSet)"; Path = $path; TestSet = $set[0].id; Version = $solution.version
                PassRate = $test.passRate ?? 100; Connection = $test.connectionId
            }
        }
    })

# --- Run them one by one, because an agent can only run one at a time ------------------------------------------------
# The sign-in lasts at least an hour, and cannot be renewed.
$deadline = [datetime]::UtcNow.AddMinutes(45)
$failed = @(foreach ($test in $tests) {
        $request = @{ evaluationRunName = "$($test.Version) from deploy-solutions"; runOnPublishedBot = $true }
        if ($test.Connection) { $request.mcsConnectionId = $test.Connection }
        $id = (Invoke-Evaluation "$($test.Path)/testsets/$($test.TestSet)/run" Post $request).runId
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
