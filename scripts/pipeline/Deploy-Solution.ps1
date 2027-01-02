#Requires -Version 7.6
<#
.SYNOPSIS
    Imports the solutions from Build-Solution.ps1 in the environments of one stage and publishes their agents.
.DESCRIPTION
    Runs from Azure Pipelines. templates/steps/deploy-solutions.yml has a step for each action:
      Check     looks at every environment, and stops when one of them has a newer or an unmanaged version
      Import    imports the solutions, except the ones that already have this version, so a stage can be repeated
      Publish   publishes the agents, because users keep the previous version until then
      Verify    looks for flows that are off and for connection references without a connection
    Nothing changes before every environment passed the check. An agent that is not published or a flow that is off makes the
    stage fail, so that later stages do not run. A connection reference without a connection gives a warning, because an agent
    can also ask each user to sign in. Import sets the variable solutionsImported, so that Verify also runs when an agent could
    not be published.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Check', 'Import', 'Publish', 'Verify')] [string] $Action,
    [Parameter(Mandatory)] [string] $PackageDirectory,
    [Parameter(Mandatory)] [ValidateSet('eval', 'test', 'acc', 'prod')] [string] $Stage
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')
$package = (Resolve-Path $PackageDirectory).Path

$solutions = @(Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json | Where-Object { $_.environments.$Stage })
if (-not $solutions) { throw "No solution goes to $Stage." }
# Every step signs in again, because an import can take longer than a sign-in is valid.
$urls = & (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain $solutions.environments.$Stage.domain
$problems = [System.Collections.Generic.List[string]]::new()

if ($Action -in 'Check', 'Import') {
    $installed = @{}
    foreach ($solution in $solutions) {
        $target = $solution.environments.$Stage
        $url = $urls[$target.domain]
        $query = "solutions?`$select=version,ismanaged&`$filter=uniquename eq '$($solution.name)'"
        $current = Read-ApiList "$url/api/data/v9.2/$query" $url | Select-Object -First 1
        foreach ($needed in $solution.dependsOn) {
            if (-not (Read-ApiList "$url/api/data/v9.2/solutions?`$select=version&`$filter=uniquename eq '$needed'" $url)) {
                throw "$($solution.name) needs $needed, and $($target.name) does not have that yet. Deploy $needed there first."
            }
        }
        if (-not $current) {
            Write-Host "$($target.name) does not have $($solution.name) yet. This run has $($solution.version)."
            continue
        }
        if (-not $current.ismanaged) {
            throw "$($target.name) has an unmanaged version of $($solution.name). Remove it there first."
        }
        if ([version]$current.version -gt [version]$solution.version) {
            throw "$($target.name) already has $($solution.name) $($current.version), which is newer than $($solution.version). To go back, revert the change in Git."
        }
        $installed[$solution.name] = [version]$current.version
        Write-Host "$($target.name) has $($solution.name) $($current.version). This run has $($solution.version)."
    }
}

if ($Action -eq 'Import') {
    foreach ($solution in $solutions) {
        $target = $solution.environments.$Stage
        $url = $urls[$target.domain]
        if ($installed[$solution.name] -eq [version]$solution.version) {
            Write-Host "$($solution.name) $($solution.version) is not imported again in $($target.name)."
            continue
        }
        # The stage that tests the agents has a file of its own when there are shared test sets.
        $zip = "$package/$($solution.name).$Stage.zip", "$package/$($solution.name).zip" | Where-Object { Test-Path $_ } | Select-Object -First 1
        $import = @(
            '--environment', $url, '--path', $zip, '--activate-plugins', '--async', '--max-async-wait-time', '120'
            # An upgrade also removes the components that are no longer in the solution. It needs an earlier version.
            if ($installed[$solution.name]) { '--stage-and-upgrade' }
        )
        $file = "$package/$($solution.name).$Stage.json"
        $settings = Get-Content $file -Raw | ConvertFrom-Json
        if ($settings.EnvironmentVariables.Count + $settings.ConnectionReferences.Count) { $import += '--settings-file', $file }
        # Dataverse refuses an import during another one, such as from the pipeline of another solution.
        for ($attempt = 1; ; $attempt++) {
            $result = @(& {
                    $PSNativeCommandUseErrorActionPreference = $false # An exit code would stop the script.
                    pac solution import @import 2>&1 | ForEach-Object { Write-Host $_; "$_" }
                })
            if ($LASTEXITCODE -eq 0) { break }
            if ($attempt -eq 60 -or -not ($result -match 'Cannot start .*\[.*running at this moment')) { throw "$($solution.name) is not imported in $($target.name). The reason is above." }
            Write-Host "$($target.name) is busy with another solution. The next attempt is in a minute."
            Start-Sleep -Seconds 60
        }
        Write-Host "Imported $($solution.name) $($solution.version) in $($target.name)."
    }
    Write-Host '##vso[task.setvariable variable=solutionsImported]true'
}

if ($Action -eq 'Publish') {
    foreach ($solution in $solutions) {
        $target = $solution.environments.$Stage
        $url = $urls[$target.domain]
        foreach ($agent in $solution.agents) {
            # The CLI ends with a sentence in its own language, and then the status and a time: Succeeded [12/31/2026 19:00:05]. Without
            # a status it was refused, with an exit code. That also happens right after the first import, because the agent is not ready.
            for ($attempt = 1; ; $attempt++) {
                $result = @(& {
                        $PSNativeCommandUseErrorActionPreference = $false # An exit code would stop the script.
                        pac copilot publish --environment $url --bot $agent | ForEach-Object { Write-Host $_; $_ }
                    })
                $refused = -not ($result -cmatch '\b(Succeeded|Finished|Failed|FinishedWithErrors) \[')
                if (-not $refused -or $attempt -eq 5) { break }
                Write-Host "Publishing $agent was refused. The next attempt is in 30 seconds."
                Start-Sleep -Seconds 30
            }
            if (-not ($result -cmatch '\b(Succeeded|Finished) \[')) {
                $why = ($result -match '^\s*Error:' -join ' ').Trim()
                $problems.Add("Agent $agent is not published in $($target.name). $($why ? $why : 'Publish it in Copilot Studio to see why.')")
            }
        }
    }
    if (-not $problems) { Write-Host "All agents are published in $($Stage.ToUpperInvariant())." }
}

if ($Action -eq 'Verify') {
    foreach ($solution in $solutions) {
        $target = $solution.environments.$Stage
        $url = $urls[$target.domain]
        if ($solution.flows) {
            $on = @(Read-ApiList "$url/api/data/v9.2/workflows?`$select=workflowid&`$filter=category eq 5 and statecode eq 1" $url | ForEach-Object workflowid)
            foreach ($flow in $solution.flows | Where-Object id -NotIn $on) {
                $problems.Add("Flow '$($flow.name)' is off in $($target.name). Check its connections and turn it on there.")
            }
        }
        if ($solution.connectionReferences) {
            $bound = @(Read-ApiList "$url/api/data/v9.2/connectionreferences?`$select=connectionreferencelogicalname&`$filter=connectionid ne null" $url |
                    ForEach-Object connectionreferencelogicalname)
            foreach ($reference in $solution.connectionReferences | Where-Object { $_ -notin $bound }) {
                Write-Host "##vso[task.logissue type=warning]$reference has no connection in $($target.name)."
            }
        }
    }
    if (-not $problems) { Write-Host "All flows are on in $($Stage.ToUpperInvariant())." }
}

if ($problems) { throw "The import is done, but not everything works. Correct this and rerun the failed job:`n$($problems -join "`n")" }
# The exit code of a command that was allowed to fail would make the step in Azure Pipelines fail.
$global:LASTEXITCODE = 0
