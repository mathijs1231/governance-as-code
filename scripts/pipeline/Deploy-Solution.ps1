#Requires -Version 7.6
<#
.SYNOPSIS
    Imports the solutions from Build-Solution.ps1 in the environments of one stage and publishes their agents.
.DESCRIPTION
    Runs from Azure Pipelines. Looks at every environment first, and changes nothing when one of them has a newer or an
    unmanaged version. A solution that already has this version is not imported again, so a stage can be repeated.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDirectory,
    [Parameter(Mandatory)] [ValidateSet('test', 'acc', 'prod')] [string] $Stage
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$package = (Resolve-Path $PackageDirectory).Path

$solutions = @(Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json | Where-Object { $_.environments.$Stage })
if (-not $solutions) { throw "No solution goes to $Stage." }
$urls = & (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain $solutions.environments.$Stage.domain

$installed = @{}
foreach ($solution in $solutions) {
    $target = $solution.environments.$Stage
    $url = $urls[$target.domain]
    $headers = @{ Authorization = "Bearer $(az account get-access-token --resource $url --query accessToken --output tsv)" }
    $query = "solutions?`$select=version,ismanaged&`$filter=uniquename eq '$($solution.name)'"
    $current = (Invoke-RestMethod "$url/api/data/v9.2/$query" -Headers $headers).value | Select-Object -First 1
    if (-not $current) { continue }
    if (-not $current.ismanaged) {
        throw "$($target.name) has an unmanaged version of $($solution.name). Remove it there first."
    }
    if ([version]$current.version -gt [version]$solution.version) {
        throw "$($target.name) already has $($solution.name) $($current.version), which is newer than $($solution.version). To go back, revert the change in Git."
    }
    $installed[$solution.name] = [version]$current.version
}

foreach ($solution in $solutions) {
    $target = $solution.environments.$Stage
    $url = $urls[$target.domain]
    if ($installed[$solution.name] -eq [version]$solution.version) {
        Write-Host "$($target.name) already has $($solution.name) $($solution.version)."
    } else {
        $import = @(
            '--environment', $url, '--path', "$package/$($solution.name).zip", '--activate-plugins', '--async', '--max-async-wait-time', '120'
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
    foreach ($agent in $solution.agents) { pac copilot publish --environment $url --bot $agent | Write-Host }
}
