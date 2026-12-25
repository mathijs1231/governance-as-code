#Requires -Version 7.6
<#
.SYNOPSIS
    Creates the files for new environments and opens a pull request with them, from Azure Pipelines.
.DESCRIPTION
    Runs New-EnvironmentSet.ps1 and Test-Configuration.ps1 on the checkout of the client's repository. When both succeed,
    it pushes a new branch and opens a pull request against the branch that the pipeline was started from.
    Signs in with the access token of the pipeline run. Nothing changes in the tenant.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER SharedGroup
    'new' gives the set its own environment groups. Any other value is the name of the set whose groups it shares.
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

$set = @{ ConfigurationRoot = $ConfigurationRoot; Name = $Name; Purpose = $Purpose; Owner = $Owner; Stage = $Stage }
if ($SharedGroup -ne 'new') { $set.SharedGroup = $SharedGroup }
& (Join-Path $PSScriptRoot '../configuration/New-EnvironmentSet.ps1') @set
& (Join-Path $PSScriptRoot '../validation/Test-Configuration.ps1') -ConfigurationRoot $ConfigurationRoot

$pullRequest = @{
    ConfigurationRoot = $ConfigurationRoot
    Branch            = "new-environments/$Name-$env:BUILD_BUILDID"
    Title             = "Add $($Stage.ToUpperInvariant() -join ', ') for $Name"
    Description       = "$Purpose`n`nRequested by $env:BUILD_REQUESTEDFOR with the new-environments pipeline.`n`n" +
    'Change the files in this branch if something has to be different. After the merge, platform-provision makes a plan and waits for approval.'
}
git -C $ConfigurationRoot add --all
& (Join-Path $PSScriptRoot 'New-PullRequest.ps1') @pullRequest
