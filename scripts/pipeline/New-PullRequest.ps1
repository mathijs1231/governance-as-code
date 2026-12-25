#Requires -Version 7.6
<#
.SYNOPSIS
    Commits the staged files of a checkout to a new branch and opens a pull request in Azure Repos.
.DESCRIPTION
    Signs in with the access token of the pipeline run. The pull request goes to the branch that the pipeline was started
    from.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Branch,
    [Parameter(Mandatory)] [string] $Title,
    [Parameter(Mandatory)] [string] $Description
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($variable in 'SYSTEM_ACCESSTOKEN', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'BUILD_REPOSITORY_ID', 'BUILD_SOURCEBRANCH') {
    if (-not [Environment]::GetEnvironmentVariable($variable)) {
        throw "Environment variable $variable is missing. Run this script from a pipeline in client-template/pipelines."
    }
}

git -C $ConfigurationRoot checkout --quiet -b $Branch
git -C $ConfigurationRoot -c user.name='governance-as-code pipeline' -c user.email='pipeline@localhost' commit --quiet -m $Title
git -C $ConfigurationRoot push --quiet origin $Branch

$request = @{
    Method      = 'Post'
    Uri         = "$($env:SYSTEM_COLLECTIONURI.TrimEnd('/'))/$env:SYSTEM_TEAMPROJECTID/_apis/git/repositories/$env:BUILD_REPOSITORY_ID/pullrequests?api-version=7.1"
    Headers     = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
    ContentType = 'application/json; charset=utf-8'
    Body        = ConvertTo-Json @{
        sourceRefName = "refs/heads/$Branch"
        targetRefName = $env:BUILD_SOURCEBRANCH
        title         = $Title
        description   = $Description
    }
}
$pullRequest = Invoke-RestMethod @request
Write-Host "Opened pull request $($pullRequest.pullRequestId): $Title"
