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

foreach ($variable in 'SYSTEM_ACCESSTOKEN', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'BUILD_REPOSITORY_ID', 'BUILD_SOURCEBRANCH', 'BUILD_BUILDID') {
    if (-not [Environment]::GetEnvironmentVariable($variable)) {
        throw "Environment variable $variable is missing. Run this script from templates/stages/new-environments.yml."
    }
}
if (-not $Stage) { throw 'Choose at least one environment.' }

$set = @{ ConfigurationRoot = $ConfigurationRoot; Name = $Name; Purpose = $Purpose; Owner = $Owner; Stage = $Stage }
if ($SharedGroup -ne 'new') { $set.SharedGroup = $SharedGroup }
& (Join-Path $PSScriptRoot '../configuration/New-EnvironmentSet.ps1') @set
& (Join-Path $PSScriptRoot '../validation/Test-Configuration.ps1') -ConfigurationRoot $ConfigurationRoot

$title = "Add $($Stage.ToUpperInvariant() -join ', ') for $Name"
$branch = "new-environments/$Name-$env:BUILD_BUILDID"
git -C $ConfigurationRoot checkout --quiet -b $branch
git -C $ConfigurationRoot add --all
git -C $ConfigurationRoot -c user.name='new-environments pipeline' -c user.email='pipeline@localhost' commit --quiet -m $title
git -C $ConfigurationRoot push --quiet origin $branch

$request = @{
    Method      = 'Post'
    Uri         = "$($env:SYSTEM_COLLECTIONURI.TrimEnd('/'))/$env:SYSTEM_TEAMPROJECTID/_apis/git/repositories/$env:BUILD_REPOSITORY_ID/pullrequests?api-version=7.1"
    Headers     = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
    ContentType = 'application/json; charset=utf-8'
    Body        = ConvertTo-Json @{
        sourceRefName = "refs/heads/$branch"
        targetRefName = $env:BUILD_SOURCEBRANCH
        title         = $title
        description   = "$Purpose`n`nRequested by $env:BUILD_REQUESTEDFOR with the new-environments pipeline.`n`n" +
        'Change the files in this branch if something has to be different. After the merge, platform-provision makes a plan and waits for approval.'
    }
}
$pullRequest = Invoke-RestMethod @request
Write-Host "Opened pull request $($pullRequest.pullRequestId): $title"
