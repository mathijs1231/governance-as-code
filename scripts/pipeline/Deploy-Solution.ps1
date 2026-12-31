#Requires -Version 7.6
<#
.SYNOPSIS
    Imports the solutions from Build-Solution.ps1 in the environments of one stage and publishes their agents.
.DESCRIPTION
    Runs from Azure Pipelines. Looks at every environment first, and changes nothing when one of them has a newer or an
    unmanaged version. A solution that already has this version is not imported again, so a stage can be repeated.
    Afterwards it checks what the import does not report: agents that are not published and flows that are off make the
    stage fail, so that later stages do not run. A connection reference without a connection gives a warning, because an
    agent can also ask each user to sign in.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDirectory,
    [Parameter(Mandatory)] [ValidateSet('eval', 'test', 'acc', 'prod')] [string] $Stage
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')
$package = (Resolve-Path $PackageDirectory).Path

$solutions = @(Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json | Where-Object { $_.environments.$Stage })
if (-not $solutions) { throw "No solution goes to $Stage." }
$urls = & (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain $solutions.environments.$Stage.domain

$installed = @{}
foreach ($solution in $solutions) {
    $target = $solution.environments.$Stage
    $url = $urls[$target.domain]
    $query = "solutions?`$select=version,ismanaged&`$filter=uniquename eq '$($solution.name)'"
    $current = Read-ApiList "$url/api/data/v9.2/$query" $url | Select-Object -First 1
    if (-not $current) { continue }
    if (-not $current.ismanaged) {
        throw "$($target.name) has an unmanaged version of $($solution.name). Remove it there first."
    }
    if ([version]$current.version -gt [version]$solution.version) {
        throw "$($target.name) already has $($solution.name) $($current.version), which is newer than $($solution.version). To go back, revert the change in Git."
    }
    $installed[$solution.name] = [version]$current.version
}

$problems = [System.Collections.Generic.List[string]]::new()
foreach ($solution in $solutions) {
    $target = $solution.environments.$Stage
    $url = $urls[$target.domain]
    if ($installed[$solution.name] -eq [version]$solution.version) {
        Write-Host "$($target.name) already has $($solution.name) $($solution.version)."
    } else {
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
        pac solution import @import | Write-Host
        Write-Host "Imported $($solution.name) $($solution.version) in $($target.name)."
    }
    # Users keep the previous version of an agent until it is published.
    foreach ($agent in $solution.agents) {
        # When publishing fails, the CLI ends with an exit code, or only with Fail or Unknown on its last line. An exit code would
        # stop the script before the reason is in the log, and before the other agents are published.
        $result = & {
            $PSNativeCommandUseErrorActionPreference = $false
            pac copilot publish --environment $url --bot $agent | ForEach-Object { Write-Host $_; $_ }
        }
        if (-not (@($result) -match '^\s*Success\s*$')) {
            $why = (@($result) -match '^\s*Error:' -join ' ').Trim()
            $problems.Add("Agent $agent is not published in $($target.name). $($why ? $why : 'Publish it in Copilot Studio to see why.')")
        }
    }
}

# --- Check what is in the environments now ---------------------------------------------------------------------------
$tokens.Clear() # An import can take longer than the tokens from before it are valid.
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
if ($problems) { throw "The import is done, but not everything works. Correct this and rerun the failed job:`n$($problems -join "`n")" }
Write-Host "All flows are on and all agents are published in $($Stage.ToUpperInvariant())."
