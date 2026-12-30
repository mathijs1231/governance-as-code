#Requires -Version 7.6
<#
.SYNOPSIS
    Creates the settings for new environments and opens a pull request with them, from Azure Pipelines.
.DESCRIPTION
    DEV, TEST, ACC and PROD become a business line, or are added to one that exists (New-BusinessLine.ps1). A developer
    environment and environments that join the groups of another business line get their own files (New-EnvironmentSet.ps1).
    When Test-Configuration.ps1 accepts the result, it pushes a new branch and opens a pull request against the branch that
    the pipeline was started from.
    Signs in with the access token of the pipeline run. Nothing changes in the tenant.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER SharedGroup
    'new' makes a business line with its own environment groups and policies. Any other value is the name of the business
    line, or of an existing set, whose groups the environments join.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [string] $Purpose,
    [Parameter(Mandatory)] [string] $Owner,
    [string[]] $Stage,
    [string] $SharedGroup = 'new'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

if (-not $Stage) { throw 'Choose at least one environment.' }

$request = @{ ConfigurationRoot = $ConfigurationRoot; Name = $Name; Purpose = $Purpose; Owner = $Owner }
$ownFiles = @($Stage)
if ($SharedGroup -eq 'new') {
    $ownFiles = @($Stage | Where-Object { $_ -eq 'developer' })
    $lineStages = @($Stage | Where-Object { $_ -ne 'developer' })
    if ($lineStages) { & (Join-Path $PSScriptRoot '../configuration/New-BusinessLine.ps1') @request -Stage $lineStages }
} else {
    $request.SharedGroup = $SharedGroup
}
if ($ownFiles) { & (Join-Path $PSScriptRoot '../configuration/New-EnvironmentSet.ps1') @request -Stage $ownFiles }
& (Join-Path $PSScriptRoot '../validation/Test-Configuration.ps1') -ConfigurationRoot $ConfigurationRoot

$pullRequest = @{
    ConfigurationRoot = $ConfigurationRoot
    Branch            = "new-environments/$Name-$env:BUILD_BUILDID"
    Title             = "Add $($Stage.ToUpperInvariant() -join ', ') for $Name"
    Description       = "$Purpose`n`nRequested by $env:BUILD_REQUESTEDFOR with the $env:BUILD_DEFINITIONNAME pipeline.`n`n" +
    'Change the files in this branch if something has to be different. For a business line, that is one file in business-lines/. After the merge, platform-provision makes a plan and waits for approval.'
}
git -C $ConfigurationRoot add --all
& (Join-Path $PSScriptRoot 'New-PullRequest.ps1') @pullRequest
