#Requires -Version 7.6
<#
.SYNOPSIS
    Goes on with an open pull request in Azure Repos: checks out its branch and adds the latest changes on main to it.
.DESCRIPTION
    Does nothing without an open pull request, and the checkout then stays on main. Does not commit anything.
    New-PullRequest.ps1 adds a commit to the pull request when this script checked out its branch.
.PARAMETER ConfigurationRoot
    Checkout of main in the client's repository, with the whole history and persistCredentials.
.PARAMETER Branch
    Branch of the pull request.
.PARAMETER ReplacedFolder
    Folder that the next steps write again. Conflicts with main in it do not matter.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Branch,
    [Parameter(Mandatory)] [string] $ReplacedFolder
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'PullRequestApi.ps1')
if ($env:BUILD_SOURCEBRANCH -ne 'refs/heads/main') { throw 'Start this pipeline on the branch main.' }

$pullRequest = Get-OpenPullRequest $Branch
if (-not $pullRequest) { Write-Host "There is no open pull request for $Branch. This run starts from main."; return }

$main = git -C $ConfigurationRoot rev-parse HEAD
git -C $ConfigurationRoot fetch --quiet origin "+refs/heads/${Branch}:refs/remotes/origin/$Branch"
git -C $ConfigurationRoot checkout --quiet -B $Branch "origin/$Branch"
& {
    $PSNativeCommandUseErrorActionPreference = $false # A conflict gives an exit code.
    git -C $ConfigurationRoot -c user.name=merge -c user.email=pipeline@localhost merge --quiet --no-commit --no-ff $main | Write-Host
}
$conflicts = @(git -C $ConfigurationRoot diff --name-only --diff-filter=U | Where-Object { -not $_.StartsWith("$ReplacedFolder/") })
if ($conflicts) { throw "Pull request $($pullRequest.pullRequestId) has conflicts with main. Solve them there and run this pipeline again: $($conflicts -join ', ')." }
# A merge that could not start at all leaves no MERGE_HEAD, and then main is not in the branch either.
if (-not (Test-Path (Join-Path $ConfigurationRoot '.git/MERGE_HEAD')) -and (git -C $ConfigurationRoot merge-base HEAD $main) -ne $main) {
    throw "Main cannot be added to pull request $($pullRequest.pullRequestId). The reason is above."
}
Write-Host "This run goes on with pull request $($pullRequest.pullRequestId): $($pullRequest.title)"
$global:LASTEXITCODE = 0
