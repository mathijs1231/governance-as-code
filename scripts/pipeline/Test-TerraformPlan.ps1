#Requires -Version 7.6
<#
.SYNOPSIS
    Stops a pipeline when a Terraform plan would delete something.
.DESCRIPTION
    Reads the output of "terraform show -json". A replacement counts as a deletion, because Terraform
    deletes the old environment and its data before or after it creates the new one.
.PARAMETER PlanJsonPath
    File with the output of "terraform show -json <plan file>".
.PARAMETER AllowDelete
    Reports deletions as warnings and lets the plan through.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PlanJsonPath,
    [switch] $AllowDelete
)

$ErrorActionPreference = 'Stop'
$plan = Get-Content $PlanJsonPath -Raw | ConvertFrom-Json -Depth 100
if (-not $plan.format_version) { throw "$PlanJsonPath is not a Terraform plan in JSON format." }

$changes = @($plan.resource_changes | Where-Object { $_ -and $_.mode -eq 'managed' })
$deletions = @($changes | Where-Object { $_.change.actions -contains 'delete' })
foreach ($deletion in $deletions) {
    $kind = $deletion.change.actions -contains 'create' ? 'delete and recreate' : 'delete'
    Write-Host "##vso[task.logissue type=warning]The plan will $kind $($deletion.address)"
}

if ($deletions -and -not $AllowDelete) {
    throw "The plan deletes $($deletions.Count) resource(s). Run the pipeline with 'Allow deletions' if that is intended."
}
$active = @($changes | Where-Object { ($_.change.actions -join ',') -notin 'no-op', 'read' })
Write-Host "Plan check passed: $($active.Count) change(s), $($deletions.Count) deletion(s)."
