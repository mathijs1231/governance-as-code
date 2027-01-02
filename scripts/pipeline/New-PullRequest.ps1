#Requires -Version 7.6
<#
.SYNOPSIS
    Commits the staged files of a checkout and opens a pull request in Azure Repos. Does nothing without them.
.DESCRIPTION
    Signs in with the access token of the pipeline run. The pull request goes to the branch that the pipeline was started
    from. When Resume-PullRequest.ps1 checked out the branch of an open pull request, that one gets the commit.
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

. (Join-Path $PSScriptRoot 'PullRequestApi.ps1')

if (-not (git -C $ConfigurationRoot diff --cached --name-only)) {
    Write-Host 'The repository already has all of this, so there is no pull request.'
    return
}
$new = Get-Content $PullRequestFile -Raw | ConvertFrom-Json
$commit = '-c', 'user.name=governance-as-code pipeline', '-c', 'user.email=pipeline@localhost', 'commit', '--quiet', '-m', $new.Title

if ((git -C $ConfigurationRoot branch --show-current) -eq $new.Branch) {
    # Only changes on main are no reason for a commit, because a commit can take away the approvals.
    if ($new.Folder -and -not (git -C $ConfigurationRoot diff --cached --name-only HEAD -- $new.Folder)) {
        Write-Host 'The pull request already has all of this.'
        return
    }
    git -C $ConfigurationRoot @commit
    $pullRequest = Get-OpenPullRequest $new.Branch
    if (-not $pullRequest) { throw 'Somebody completed or closed the pull request during this run. Run this pipeline again.' }
    # Fails when somebody changed the branch during this run. Nothing is lost then.
    git -C $ConfigurationRoot push --quiet origin $new.Branch
    Write-Host "Added a commit to pull request $($pullRequest.pullRequestId): $($pullRequest.title)"
    return
}

git -C $ConfigurationRoot checkout --quiet -b $new.Branch
git -C $ConfigurationRoot @commit
# The branch can be left from a pull request that is completed or closed. The new one starts again from main. The branch must
# still be what it is now, so that two runs cannot overwrite each other.
$old = (git -C $ConfigurationRoot ls-remote origin "refs/heads/$($new.Branch)") -split '\s' | Select-Object -First 1
if ($old -and (Get-OpenPullRequest $new.Branch)) { throw 'Somebody opened a pull request for this branch during this run. Run this pipeline again.' }
git -C $ConfigurationRoot push --quiet "--force-with-lease=refs/heads/$($new.Branch):$old" origin $new.Branch
if ($old) { Write-Host "Replaced the old branch $($new.Branch), which was at commit $old." }

$request = @{
    Method      = 'Post'
    Uri         = $pullRequestsUri
    Headers     = $pullRequestHeaders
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
