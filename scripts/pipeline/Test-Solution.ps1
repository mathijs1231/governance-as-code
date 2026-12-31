#Requires -Version 7.6
<#
.SYNOPSIS
    Runs Microsoft's solution checker on the solutions from Build-Solution.ps1 and fails when it finds a critical issue.
.DESCRIPTION
    Runs from Azure Pipelines, for a pull request. Changes nothing in the tenant. An environment with solutionCheckerMode
    'block' refuses a solution with a critical issue, so this finds it before the merge. Other issues do not stop the run.
    The check uses the rights of the pipeline identity in the DEV environment of the solution, and the region of that environment.
.PARAMETER PackageDirectory
    The output of Build-Solution.ps1.
.PARAMETER ReportDirectory
    Gets a folder for each solution, with the report of the solution checker (SARIF).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDirectory,
    [Parameter(Mandatory)] [string] $ReportDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$package = (Resolve-Path $PackageDirectory).Path

$solutions = @(Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json)
if (-not $solutions) {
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
        if ($critical) {
            Write-Host "##vso[task.logissue type=error]$($solution.name) has $critical critical issue(s). The report is an artifact of this run."
            $solution.name
        }
    })
if ($refused) { throw "Correct the critical issues in DEV and export again: $($refused -join ', ')." }
