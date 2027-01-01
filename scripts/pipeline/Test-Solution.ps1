#Requires -Version 7.6
<#
.SYNOPSIS
    Runs Microsoft's solution checker on the solutions from Build-Solution.ps1, or fails when it found a critical issue.
.DESCRIPTION
    Runs from Azure Pipelines, for a pull request. Changes nothing in the tenant. An environment with solutionCheckerMode
    'block' refuses a solution with a critical issue, so this finds it before the merge. Other issues do not stop the run.
    Run does the check and keeps the number of critical issues in PackageDirectory. Judge fails when there is one. Between them,
    the pipeline publishes the report.
    The check uses the rights of the pipeline identity in the DEV environment of the solution, and the region of that environment.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
.PARAMETER ReportDirectory
    Only for Run. Gets a folder for each solution, with the report of the solution checker (SARIF).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Run', 'Judge')] [string] $Action,
    [Parameter(Mandatory)] [string] $PackageDirectory,
    [string] $ReportDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$package = (Resolve-Path $PackageDirectory).Path
$resultFile = "$package/critical-issues.json"

if ($Action -eq 'Judge') {
    $refused = @(Get-Content $resultFile -Raw | ConvertFrom-Json)
    foreach ($solution in $refused) { Write-Host "##vso[task.logissue type=error]$($solution.name) has $($solution.count) critical issue(s). The report is an artifact of this run." }
    if ($refused) { throw "Correct the critical issues in DEV and export again: $($refused.name -join ', ')." }
    Write-Host 'The solution checker found no critical issues.'
    return
}
if (-not $ReportDirectory) { throw 'Run needs a ReportDirectory.' }

$solutions = @(Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json)
if (-not $solutions) {
    '[]' | Set-Content $resultFile
    # Also in the report, because the next step publishes that folder and it would be empty.
    $null = New-Item $ReportDirectory -ItemType Directory -Force
    'The pull request only removes solutions, so there is nothing to check.' | Tee-Object "$ReportDirectory/nothing-to-check.txt" | Write-Host
    return
}
$urls = & (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain $solutions.source.domain

# Without a region, the CLI sends the solution to the checker service in the United States, whatever the environment is.
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')
$regions = @{}
Get-Environment | Where-Object { $_.properties.linkedEnvironmentMetadata } |
    ForEach-Object { $regions[$_.properties.linkedEnvironmentMetadata.domainName] = $_.location }

$refused = @(foreach ($solution in $solutions) {
        $region = $regions[$solution.source.domain]
        if (-not $region) { throw "The region of environment '$($solution.source.domain)' is unknown, so $($solution.name) was not sent to the solution checker." }
        $report = (New-Item (Join-Path $ReportDirectory $solution.name) -ItemType Directory -Force).FullName
        $log = pac solution check --environment $urls[$solution.source.domain] --geo $region --path "$package/$($solution.name).zip" --outputDirectory $report |
            ForEach-Object { Write-Host $_; $_ }
        foreach ($file in Get-ChildItem $report -Filter *.zip) {
            Expand-Archive $file $report -Force
            Remove-Item $file
        }
        # The CLI shows the number of issues in a table with a column for each severity. No table means no check, and that must not pass.
        if (($log -join "`n") -notmatch 'Critical\s+High\s+Medium\s+Low\s+Informational\W+(\d+)') {
            throw "The solution checker gave no result for $($solution.name). Its output is above."
        }
        $critical = [int]$Matches[1]
        if ($critical) { @{ name = $solution.name; count = $critical } }
    })
ConvertTo-Json $refused | Set-Content $resultFile
