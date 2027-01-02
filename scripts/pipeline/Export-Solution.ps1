#Requires -Version 7.6
<#
.SYNOPSIS
    Gets a solution from its DEV environment and writes its source in the client's repository, from Azure Pipelines.
.DESCRIPTION
    templates/stages/export-solutions.yml has a step for each action:
      Check     checks the request, before anything is read from the tenant
      Publish   publishes all customizations in the DEV environment, because an export only contains published ones
      Export    downloads the solution
      Write     unpacks it and stages the files. After this, templates/steps/open-pull-request.yml opens the pull request.
    Write makes in the checkout of the client's repository:
      solutions/<name>/src/                          the unpacked solution, which replaces the previous one
      solutions/<name>/settings/<environment>.json   an entry for each environment variable and connection reference
    Values that are already in the settings files stay.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER WorkDirectory
    Folder that the actions share. Check makes it.
.PARAMETER Solution
    Unique name of the solution. Its solution.yaml has the environment to export from.
.PARAMETER PullRequestFile
    Only for Write. Gets the branch, folder, title and description for New-PullRequest.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Check', 'Publish', 'Export', 'Write')] [string] $Action,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $WorkDirectory,
    [Parameter(Mandatory)] [string] $Solution,
    [string] $PullRequestFile
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot '../configuration/Environment.ps1')
. (Join-Path $PSScriptRoot '../configuration/TestSet.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path
if ($Solution -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw "'$Solution' is not a unique name. It is in the Name column of the solution list, not the Display name."
}
$folder = "$root/solutions/$Solution"
if (-not (Test-Path "$folder/solution.yaml")) { throw "$Solution is not in the repository yet. Run the new-solution pipeline first." }
$targets = (Get-Content "$folder/solution.yaml" -Raw | ConvertFrom-Yaml -Ordered).environments
$source = $targets.dev

if ($Action -eq 'Check') {
    $settings = (Read-EnvironmentFile $root)[$source]
    if (-not $settings) { throw "There is no environment '$source' in environments/ or business-lines/." }
    if ($settings.stage -notin 'dev', 'sandbox') { throw "$source is a $($settings.stage) environment. Export from DEV or a sandbox." }
    Write-Host "$Solution comes from $source."
    return
}

$work = (New-Item $WorkDirectory -ItemType Directory -Force).FullName

# --- Publish and export ----------------------------------------------------------------------------------------------
if ($Action -in 'Publish', 'Export') {
    $domain = (Read-EnvironmentFile $root)[$source].domain
    # Each of them signs in again, because publishing can take long.
    $url = (& (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain $domain)[$domain]
    if ($Action -eq 'Publish') {
        pac solution publish --environment $url --async | Write-Host
        return
    }
    # The CLI finds the managed file by its name, and the source in src/ then describes both.
    pac solution export --environment $url --name $Solution --path "$work/$Solution.zip" --async | Write-Host
    pac solution export --environment $url --name $Solution --path "$work/${Solution}_managed.zip" --managed --async | Write-Host
    return
}

# --- Write -----------------------------------------------------------------------------------------------------------
if (-not $PullRequestFile) { throw 'Write needs a PullRequestFile.' }
$null = New-Item "$folder/settings" -ItemType Directory -Force

if (Test-Path "$folder/src") { Remove-Item "$folder/src" -Recurse -Force }
pac solution unpack --zipfile "$work/$Solution.zip" --folder "$folder/src" --packagetype Both | Write-Host

pac solution create-settings --solution-folder "$folder/src" --settings-file "$work/$Solution.json" | Write-Host
$required = Get-Content "$work/$Solution.json" -Raw | ConvertFrom-Json
$skipped = $Solution -in (Get-EvalSolution $root) ? @('dev') : @('dev', 'eval')
foreach ($target in $targets.Keys | Where-Object { $_ -notin $skipped } | ForEach-Object { $targets[$_] }) {
    $file = "$folder/settings/$target.json"
    $current = (Test-Path $file) ? (Get-Content $file -Raw | ConvertFrom-Json) : $null
    [ordered]@{
        EnvironmentVariables = @(foreach ($variable in $required.EnvironmentVariables | Sort-Object SchemaName) {
                $value = ($current.EnvironmentVariables | Where-Object SchemaName -EQ $variable.SchemaName).Value
                $entry = [ordered]@{ SchemaName = $variable.SchemaName; Value = "$value" }
                if ($variable.DefaultValue) { $entry.DefaultValue = "$($variable.DefaultValue)" }
                $entry
            })
        ConnectionReferences = @(foreach ($reference in $required.ConnectionReferences | Sort-Object LogicalName) {
                $connection = ($current.ConnectionReferences | Where-Object LogicalName -EQ $reference.LogicalName).ConnectionId
                [ordered]@{ LogicalName = $reference.LogicalName; ConnectionId = "$connection"; ConnectorId = $reference.ConnectorId }
            })
    } | ConvertTo-Json -Depth 5 | Set-Content $file
}
# --force, because .gitignore can match a file inside a solution.
git -C $root add --all --force "solutions/$Solution"

[ordered]@{
    Branch      = "export-solutions/$Solution"
    Folder      = "solutions/$Solution"
    Title       = "Export $Solution from $source"
    Description = "Requested by $env:BUILD_REQUESTEDFOR with the $env:BUILD_DEFINITIONNAME pipeline.`n`n" +
    "Fill in the values in solutions/$Solution/settings/ that are still empty. pr-validate lists them. " +
    'The next export adds a commit to this pull request and keeps those values. After the merge, the solution is built and deployed.'
} | ConvertTo-Json | Set-Content $PullRequestFile
