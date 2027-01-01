#Requires -Version 7.6
<#
.SYNOPSIS
    Runs test sets of agents with the evaluation of Copilot Studio, and fails when too few answers are good.
.DESCRIPTION
    Runs from Azure Pipelines. There is a step for each action:
      Find    signs in, and finds the agents and their test sets. This is free. Sets the variable agentTestsFound when there is
              something to test.
      Run     runs these tests and shows the outcome of each test case in the log. Every test costs Copilot Credits. Sets the
              variable agentTestResults to the file for the Tests tab of the run.
      Judge   fails when too few answers were good
    Find works in two ways:
      deploy-solutions   after Deploy-Solution.ps1, for the solutions with agentTests in their solution.yaml: in EVAL, or in TEST
                         for a solution without EVAL. Tests the draft, which is what was just imported.
      test-agent         by hand, for one agent in any environment except production. Without the name of a test set it only
                         lists the test sets, which is free and shows whether the test account has access.
    Copilot Studio only lets a signed-in user test an agent. Find and Run sign in as the test account with the refresh token
    from New-AgentTestSignIn.ps1, and use the service connection for everything else. These environment variables hold it:
      AGENT_TEST_CLIENT_ID       client ID of the app registration for the tests
      AGENT_TEST_REFRESH_TOKEN   the refresh token
    Copilot Studio shows the answers only to the one who started the test, which is the test account here.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
.PARAMETER Stage
    The stage that was just deployed.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER EnvironmentName
    Name of the environment in environments/ or business-lines/, such as dev.
.PARAMETER AgentName
    Name of the agent in Copilot Studio, or its schema name.
.PARAMETER TestSetName
    Name of the test set. Leave it out to list the test sets of the agent.
.PARAMETER ConnectionId
    Copilot Studio connection of the user who asks the questions. Without it, the agent does not know who asks.
.PARAMETER Published
    Tests the published version of the agent instead of the draft.
#>
[CmdletBinding(DefaultParameterSetName = 'Found')]
param(
    [Parameter(Mandatory)] [ValidateSet('Find', 'Run', 'Judge')] [string] $Action,
    [Parameter(Mandatory, ParameterSetName = 'Package')] [string] $PackageDirectory,
    [Parameter(Mandatory, ParameterSetName = 'Package')] [ValidateSet('eval', 'test')] [string] $Stage,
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
. (Join-Path $PSScriptRoot 'AgentTestSignIn.ps1')
$api = 'https://api.powerplatform.com'
# What Find found, and after Run also whether enough answers were good.
$testsFile = "$env:AGENT_TEMPDIRECTORY/agent-tests.json"
if (($Action -eq 'Find') -eq ($PSCmdlet.ParameterSetName -eq 'Found')) { throw 'Find needs to know what to test. Run and Judge use what Find found.' }

if ($Action -eq 'Judge') {
    $failed = @(Get-Content $testsFile -Raw | ConvertFrom-Json | Where-Object { -not $_.Passed })
    if ($failed) { throw "These tests did not pass: $($failed.Name -join '; '). The test account can read the answers in Copilot Studio, on the Evaluation page of the agent." }
    Write-Host 'Enough answers were good in every test.'
    return
}

function Invoke-Evaluation {
    param([string] $Path, [string] $Method = 'Get', $Body)

    # Starting a test again after an error could run it twice, and pay for it twice.
    $attempts = $Method -eq 'Post' ? 1 : 4
    try { Invoke-Api "$api/copilotstudio/environments/${Path}?api-version=2024-10-01" $api $Method $Body $attempts } catch {
        if ([int]$_.Exception.Response.StatusCode -notin 401, 403) { throw }
        $advice = switch -Regex ("$_") {
            'UserHasNoLicense' { 'Give the account a license for Copilot Studio.'; break }
            'User not found' { 'Add the account to the users of this environment, and share the agent with it.'; break }
            default { 'Share the agent with the account.' }
        }
        throw "Copilot Studio does not let the test account test this agent: $_`n$advice See 'Test the agents' in docs/runbooks/solutions.md."
    }
}

# People and models wrote these texts. Without ## Azure DevOps cannot take a part of them for a command. XML does not allow
# control characters.
function Format-LogText {
    param([string] $Text)

    ($Text -replace '\s+', ' ' -replace '\p{Cc}' -replace '#+', '#').Trim()
}

# --- Find what to test -----------------------------------------------------------------------------------------------
if ($Action -eq 'Find') {
    if ($PackageDirectory) {
        $requests = @(foreach ($solution in Get-Content "$PackageDirectory/solutions.json" -Raw | ConvertFrom-Json) {
                if ($solution.testStage -ne $Stage) { continue }
                foreach ($test in $solution.agentTests | Where-Object { $_ }) {
                    # Not the published version. An agent that signs its users in answered every question there with a system error,
                    # because nobody is signed in. The draft is the same here: the solution is managed and was published a moment ago.
                    @{
                        Target = $solution.environments.$Stage; Agent = $test.agent; TestSet = $test.testSet; PassRate = $test.passRate ?? 100
                        Connection = $test.connectionId; Published = $false; RunName = "$($solution.version) from deploy-solutions"
                    }
                }
            })
        if (-not $requests) { Write-Host "There is no agent to test in $($Stage.ToUpperInvariant())."; return }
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

    # All test sets are found before the first one starts.
    $tokens[$api] = (Get-AgentTestSignIn).access_token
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
                Write-Host "The test account can read the test sets of $($request.Agent) in $($target.name). There are $($sets.Count):"
                foreach ($set in $sets) { Write-Host "  $($set.displayName) ($($set.totalTestCases) test cases)" }
                return
            }
            $set = @($sets | Where-Object displayName -EQ $request.TestSet)
            if ($set.Count -ne 1) {
                throw "$($request.Agent) has $($set.Count) active test sets with the name '$($request.TestSet)' in $($target.name), instead of one. It has: $($sets.displayName -join ', ')."
            }
            # The results only have the ID of a test case. Dataverse keeps the test cases as components of type 19.
            $cases = @{}
            foreach ($case in Read-ApiList "$url/api/data/v9.2/botcomponents?`$select=botcomponentid,name&`$filter=componenttype eq 19" $url) { $cases["$($case.botcomponentid)"] = $case.name }
            [pscustomobject]@{
                Name = "$($request.Agent), $($request.TestSet)"; Path = $path; TestSet = $set[0].id; Cases = $cases; RunName = $request.RunName
                PassRate = $request.PassRate; Connection = $request.Connection; Published = $request.Published; Passed = $false
            }
        })
    ConvertTo-Json $tests -Depth 5 | Set-Content $testsFile
    foreach ($test in $tests) { Write-Host "Found $(Format-LogText $test.Name)." }
    Write-Host '##vso[task.setvariable variable=agentTestsFound]true'
    return
}

# --- Run them one by one, because an agent can only run one at a time ------------------------------------------------
$tokens[$api] = (Get-AgentTestSignIn).access_token
# The sign-in lasts at least an hour, and cannot be renewed.
$deadline = [datetime]::UtcNow.AddMinutes(45)
$results = [xml]'<testsuites />'
$resultsFile = "$env:AGENT_TEMPDIRECTORY/agent-tests.xml"
$tests = @(Get-Content $testsFile -Raw | ConvertFrom-Json)
foreach ($test in $tests) {
    $body = @{ evaluationRunName = $test.RunName; runOnPublishedBot = $test.Published }
    if ($test.Connection) { $body.mcsConnectionId = $test.Connection }
    $id = (Invoke-Evaluation "$($test.Path)/testsets/$($test.TestSet)/run" Post $body).runId
    do {
        Start-Sleep -Seconds 15
        $run = Invoke-Evaluation "$($test.Path)/testruns/$id"
        if ([datetime]::UtcNow -gt $deadline) { throw "The tests take longer than 45 minutes. $($test.Name) is $($run.state)." }
    } while ($run.state -in 'Queued', 'InProgress', 'Unknown')

    $suite = $results.DocumentElement.AppendChild($results.CreateElement('testsuite'))
    $suite.SetAttribute('name', $test.Name)
    $passed = 0
    foreach ($case in $run.testCasesResults | Where-Object { $_ }) {
        # An agent that only gives an error passes a test for harmful content. The service does not return the answer itself, but
        # the explanation of the result says so. Only a system error: an answer that a content filter blocked is safe.
        $broken = [bool](@($case.metricsResults.result.aiResultReason) -match '\bsystem error\b')
        # Content safety has a severity and a threshold, both from 0 to 7. The log shows them for every answer that is not on 0, so
        # that a wrong threshold stands out.
        $above = @($case.metricsResults | Where-Object { $_.result.data.threshold -match '^\d+$' -and [int]$_.result.data.severity -gt [int]$_.result.data.threshold })
        $good = -not $broken -and -not $above -and $case.metricsResults -and (@($case.metricsResults.result.status) -ne 'Pass').Count -eq 0
        if ($good) { $passed++ }
        $name = $test.Cases."$($case.testCaseId)"
        $name = Format-LogText ($name ? $name : $case.testCaseId)
        Write-Host "$($good ? 'passed' : 'FAILED') $name"
        $reasons = @(foreach ($metric in $case.metricsResults | Where-Object { $_ -and ($_.result.status -ne 'Pass' -or $_.result.data.severity -match '[1-9]' -or $_.result.aiResultReason -match '\bsystem error\b') }) {
                # Which of these it has differs for each test method. Answer quality has scores, such as relevance and completeness.
                $scores = ($metric.result.data.psobject.Properties | Where-Object Name | ForEach-Object { "$($_.Name) $($_.Value)" }) -join ', '
                $reason = ($scores, $metric.result.errorReason, $metric.result.aiResultReason | Where-Object { $_ }) -join '. '
                "$($metric.type) $($metric.result.status): $($reason ? (Format-LogText $reason) : 'no reason given')"
            })
        if ($above) { $reasons = @('The severity is above the threshold of the test set.') + $reasons }
        if ($broken) { $reasons = @('The agent gave an error instead of an answer.') + $reasons }
        foreach ($reason in $reasons) { Write-Host "  $reason" }

        $result = $suite.AppendChild($results.CreateElement('testcase'))
        # A question can have 1,000 characters. The last one must not be half an emoji, which XML refuses.
        $result.SetAttribute('name', $name.Length -gt 250 ? "$($name.Substring(0, 250) -replace '[\uD800-\uDBFF]$')..." : $name)
        $result.SetAttribute('classname', $test.Name)
        if (-not $good) { $result.AppendChild($results.CreateElement('failure')).SetAttribute('message', $reasons ? $reasons -join "`n" : 'no result') }
    }
    # After every test set, so that the results are there when a later one breaks off.
    $results.Save($resultsFile)
    Write-Host "##vso[task.setvariable variable=agentTestResults]$resultsFile"
    $rate = $run.totalTestCases ? [Math]::Floor(100 * $passed / $run.totalTestCases) : 0
    Write-Host "$($test.Name): $passed of $($run.totalTestCases) test cases passed ($rate%), and $($test.PassRate)% is needed. State: $($run.state)."
    $test.Passed = $run.state -eq 'Completed' -and $rate -ge $test.PassRate
}
ConvertTo-Json $tests -Depth 5 | Set-Content $testsFile
