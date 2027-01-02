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
.PARAMETER BusinessLine
    Short name of the OTAP line, such as hr. Its environments hr-dev, hr-test, hr-acc and hr-prod are used, as far as they exist,
    and the variable group otap-hr. Every solution also goes through the environment eval.
.PARAMETER PullRequestFile
    Gets the branch, title and description for New-PullRequest.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Solution,
    [Parameter(Mandatory)] [string] $BusinessLine,
    [Parameter(Mandatory)] [string] $PullRequestFile
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot '../configuration/Environment.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path

if ($Solution -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw "'$Solution' is not a unique name. It is in the Name column of the solution list, not the Display name."
}
if (Test-Path "$root/solutions/$Solution") { throw "$Solution is already in solutions/." }
$environments = Read-EnvironmentFile $root
# The names come from a file, so what somebody typed cannot change the YAML.
if ("$BusinessLine-dev" -cnotin $environments.Keys) {
    $known = $environments.Keys | Where-Object { $_ -clike '*-dev' } | ForEach-Object { $_ -replace '-dev$' } | Sort-Object
    throw "There is no $BusinessLine-dev to export from. Run new-environments first and merge its pull request. There is: $($known -join ', ')."
}
if ('eval' -cnotin $environments.Keys) { throw "Every solution goes through EVAL first. Add environments/eval.yaml, see 'Test in an environment of its own' in docs/runbooks/solutions.md." }
$variableGroup = "otap-$BusinessLine"
$lines = foreach ($stage in 'dev', 'eval', 'test', 'acc', 'prod') {
    $name = $stage -eq 'eval' ? 'eval' : "$BusinessLine-$stage"
    if ($name -cin $environments.Keys) { "  ${stage}: $name" }
}

$null = New-Item "$root/solutions/$Solution", "$root/pipelines/solutions/$Solution" -ItemType Directory -Force
@(
    '# yaml-language-server: $schema=https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas/solution.schema.json'
    '# Where the solution comes from (dev) and where it goes. The names are the ones in environments/ and business-lines/.'
    'environments:'
    $lines
) | Set-Content "$root/solutions/$Solution/solution.yaml"
foreach ($name in 'export.yml', 'deploy.yml') {
    (Get-Content "$root/pipelines/new-solution/$name" -Raw).Replace('SolutionName', $Solution).Replace('OtapVariableGroup', $variableGroup) |
        Set-Content "$root/pipelines/solutions/$Solution/$name" -NoNewline
}
git -C $root add --all "solutions/$Solution" "pipelines/solutions/$Solution"

[ordered]@{
    Branch      = "new-solution/$Solution-$env:BUILD_BUILDID"
    Title       = "Add the solution $Solution"
    Description = "Requested by $env:BUILD_REQUESTEDFOR with the $env:BUILD_DEFINITIONNAME pipeline.`n`n" +
    "After the merge:`n`n" +
    "1. Create the variable group $variableGroup in the Library, if it is not there yet, with serviceConnection and prodServiceConnection.`n" +
    "2. Create two pipelines in Azure DevOps, from pipelines/solutions/$Solution/export.yml and deploy.yml.`n" +
    "3. Run the export pipeline. It opens a pull request with the solution.`n" +
    '4. Merge that one. The deploy pipeline then starts.'
} | ConvertTo-Json | Set-Content $PullRequestFile
