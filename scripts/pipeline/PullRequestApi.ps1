# The pull requests of the client's repository in Azure Repos. Dot-source this file in a pipeline.
# Signs in with the access token of the pipeline run.
foreach ($variable in 'SYSTEM_ACCESSTOKEN', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'BUILD_REPOSITORY_ID', 'BUILD_SOURCEBRANCH') {
    if (-not [Environment]::GetEnvironmentVariable($variable)) {
        throw "Environment variable $variable is missing. Run this script from a pipeline in client-template/pipelines."
    }
}
$pullRequestsUri = "$($env:SYSTEM_COLLECTIONURI.TrimEnd('/'))/$env:SYSTEM_TEAMPROJECTID/_apis/git/repositories/$env:BUILD_REPOSITORY_ID/pullrequests?api-version=7.1"
$pullRequestHeaders = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }

# Returns the open pull request from this branch to the branch that the pipeline was started from. There can be only one.
function Get-OpenPullRequest {
    param([string] $Branch)

    $search = "searchCriteria.status=active&searchCriteria.sourceRefName=refs/heads/$Branch&searchCriteria.targetRefName=$env:BUILD_SOURCEBRANCH"
    (Invoke-RestMethod -Uri "$pullRequestsUri&$search" -Headers $pullRequestHeaders).value | Select-Object -First 1
}
