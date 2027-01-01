#Requires -Version 7.6
<#
.SYNOPSIS
    Commits the staged files of a checkout to a new branch and opens a pull request in Azure Repos. Does nothing without them.
.DESCRIPTION
    Signs in with the access token of the pipeline run. The pull request goes to the branch that the pipeline was started
    from.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER PullRequestFile
    JSON file with Branch, Title and Description, from the step that wrote and staged the files.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $PullRequestFile
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($variable in 'SYSTEM_ACCESSTOKEN', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'BUILD_REPOSITORY_ID', 'BUILD_SOURCEBRANCH') {
    if (-not [Environment]::GetEnvironmentVariable($variable)) {
        throw "Environment variable $variable is missing. Run this script from a pipeline in client-template/pipelines."
    }
}

if (-not (git -C $ConfigurationRoot diff --cached --name-only)) {
    Write-Host 'The repository already has all of this, so there is no pull request.'
    return
}
$new = Get-Content $PullRequestFile -Raw | ConvertFrom-Json

git -C $ConfigurationRoot checkout --quiet -b $new.Branch
git -C $ConfigurationRoot -c user.name='governance-as-code pipeline' -c user.email='pipeline@localhost' commit --quiet -m $new.Title
git -C $ConfigurationRoot push --quiet origin $new.Branch

$request = @{
    Method      = 'Post'
    Uri         = "$($env:SYSTEM_COLLECTIONURI.TrimEnd('/'))/$env:SYSTEM_TEAMPROJECTID/_apis/git/repositories/$env:BUILD_REPOSITORY_ID/pullrequests?api-version=7.1"
    Headers     = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
    ContentType = 'application/json; charset=utf-8'
    Body        = ConvertTo-Json @{
        sourceRefName = "refs/heads/$($new.Branch)"
        targetRefName = $env:BUILD_SOURCEBRANCH
        title         = $new.Title
        description   = $new.Description
    }
}
$pullRequest = Invoke-RestMethod @request
Write-Host "Opened pull request $($pullRequest.pullRequestId): $($new.Title)"
