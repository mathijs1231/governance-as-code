#Requires -Version 7.6
<#
.SYNOPSIS
    Writes the files for a new solution: where it comes from and goes to, and its own pipelines. Runs from Azure Pipelines.
.DESCRIPTION
    Makes solutions/<name>/solution.yaml, and copies the files in pipelines/new-solution/ to pipelines/solutions/<name>/ with the
    name of the solution and its variable group filled in. Stages them. After this, templates/steps/open-pull-request.yml checks them and opens the pull
    request. Nothing changes in the tenant.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER Solution
    Unique name of the solution.
.PARAMETER VariableGroup
    The variable group in the Azure DevOps Library with the names of the service connections.
.PARAMETER Environment
    The name of the environment for dev, eval, test, acc and prod. 'none' skips a stage.
.PARAMETER PullRequestFile
    Gets the branch, title and description for New-PullRequest.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Solution,
    [Parameter(Mandatory)] [string] $VariableGroup,
    [Parameter(Mandatory)] [hashtable] $Environment,
    [Parameter(Mandatory)] [string] $PullRequestFile
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = (Resolve-Path $ConfigurationRoot).Path

if ($Solution -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw "'$Solution' is not a unique name. It is in the Name column of the solution list, not the Display name."
}
# It goes into YAML files.
if ($VariableGroup -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$') { throw "'$VariableGroup' is not a name for a variable group. Use letters, digits, '-', '_' and '.', such as otap-hr." }
if (Test-Path "$root/solutions/$Solution") { throw "$Solution is already in solutions/." }
$lines = foreach ($stage in 'dev', 'eval', 'test', 'acc', 'prod') {
    $name = "$($Environment[$stage])".Trim()
    if ($name -eq 'none' -and $stage -ne 'dev') { continue }
    if ($name -cnotmatch '^[a-z0-9-]+$') { throw "'$name' is not the name of an environment for $stage. It is the name of its file in environments/, such as hr-dev." }
    "  ${stage}: $name"
}

$null = New-Item "$root/solutions/$Solution", "$root/pipelines/solutions/$Solution" -ItemType Directory -Force
@(
    '# yaml-language-server: $schema=https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas/solution.schema.json'
    '# Where the solution comes from (dev) and where it goes. The names are the ones in environments/ and business-lines/.'
    'environments:'
    $lines
) | Set-Content "$root/solutions/$Solution/solution.yaml"
foreach ($name in 'export.yml', 'deploy.yml') {
    (Get-Content "$root/pipelines/new-solution/$name" -Raw).Replace('SolutionName', $Solution).Replace('OtapVariableGroup', $VariableGroup) |
        Set-Content "$root/pipelines/solutions/$Solution/$name" -NoNewline
}
git -C $root add --all "solutions/$Solution" "pipelines/solutions/$Solution"

[ordered]@{
    Branch      = "new-solution/$Solution-$env:BUILD_BUILDID"
    Title       = "Add the solution $Solution"
    Description = "Requested by $env:BUILD_REQUESTEDFOR with the $env:BUILD_DEFINITIONNAME pipeline.`n`n" +
    "After the merge:`n`n" +
    "1. Create the variable group $VariableGroup in the Library, if it is not there yet, with serviceConnection and prodServiceConnection.`n" +
    "2. Create two pipelines in Azure DevOps, from pipelines/solutions/$Solution/export.yml and deploy.yml.`n" +
    "3. Run the export pipeline. It opens a pull request with the solution.`n" +
    '4. Merge that one. The deploy pipeline then starts.'
} | ConvertTo-Json | Set-Content $PullRequestFile
