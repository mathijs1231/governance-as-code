#Requires -Version 7.6
<#
.SYNOPSIS
    Gets solutions from their DEV environment and opens a pull request with their source, from Azure Pipelines.
.DESCRIPTION
    For every solution it writes in the checkout of the client's repository:
      solutions/<name>/src/                          the unpacked solution, which replaces the previous one
      solutions/<name>/solution.yaml                 the environments to deploy to, only when the file does not exist
      solutions/<name>/settings/<environment>.json   an entry for each environment variable and connection reference
    Values that are already in the settings files stay. When nothing changed, there is no pull request.
    Publishes all customizations in the DEV environment first, because an export only contains published ones.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER Solution
    Unique names of the solutions.
.PARAMETER Environment
    Name of the environment, such as hr-dev. Only needed for a solution that has no solution.yaml yet.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string[]] $Solution,
    [string] $Environment
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot '../configuration/Environment.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path
$environments = Read-EnvironmentFile $root

# Leaves out the environments that do not exist. A person can add them to solution.yaml later.
function Write-SolutionFile {
    param([string] $Path, [string] $Source, [bool] $HasAgent)

    # All agents share this environment for their tests, so it has no name for each business line.
    $evaluation = ($HasAgent -and $environments['eval'].stage -eq 'test') ? '  eval: eval' : @()
    $lines = foreach ($stage in 'test', 'acc', 'prod') {
        $target = $Source -replace 'dev$', $stage
        if ($target -ne $Source -and $environments[$target].stage -eq $stage) { "  ${stage}: $target" }
    }
    @(
        '# yaml-language-server: $schema=https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas/solution.schema.json'
        '# Where the solution comes from (dev) and where it goes. The names are the ones in environments/ and business-lines/.'
        'environments:'
        "  dev: $Source"
        $evaluation
        $lines
    ) | Set-Content $Path
}

# --- Check the request before anything is read from the tenant -------------------------------------------------------
$sources = [ordered]@{}
foreach ($name in $Solution) {
    if ($name -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
        throw "'$name' is not a unique name. It is in the Name column of the solution list, not the Display name."
    }
    $file = "$root/solutions/$name/solution.yaml"
    $source = (Test-Path $file) ? (Get-Content $file -Raw | ConvertFrom-Yaml).environments.dev : $Environment
    if (-not $source) { throw "$name is not in the repository yet. Fill in the environment to export it from." }
    if ($Environment -and $source -ne $Environment) {
        throw "solutions/$name/solution.yaml says that $name comes from $source, not from $Environment."
    }
    $sources[$name] = $source
}
$domains = [ordered]@{}
foreach ($source in $sources.Values | Select-Object -Unique) {
    if ($source -cnotin $environments.Keys) { throw "There is no environment '$source' in environments/ or business-lines/." }
    $settings = $environments[$source]
    if ($settings.stage -notin 'dev', 'sandbox') { throw "$source is a $($settings.stage) environment. Export from DEV or a sandbox." }
    $domains[$source] = $settings.domain
}

# --- Export ----------------------------------------------------------------------------------------------------------
$urls = & (Join-Path $PSScriptRoot 'Connect-PowerPlatform.ps1') -Domain @($domains.Values)
foreach ($domain in $domains.Values) { pac solution publish --environment $urls[$domain] --async | Write-Host }

$work = Join-Path ([System.IO.Path]::GetTempPath()) "$([guid]::NewGuid())"
$null = New-Item $work -ItemType Directory
foreach ($name in $sources.Keys) {
    $url = $urls[$domains[$sources[$name]]]
    $folder = "$root/solutions/$name"
    $null = New-Item "$folder/settings" -ItemType Directory -Force

    # The CLI finds the managed file by its name, and the source in src/ then describes both.
    pac solution export --environment $url --name $name --path "$work/$name.zip" --async | Write-Host
    pac solution export --environment $url --name $name --path "$work/${name}_managed.zip" --managed --async | Write-Host
    if (Test-Path "$folder/src") { Remove-Item "$folder/src" -Recurse -Force }
    pac solution unpack --zipfile "$work/$name.zip" --folder "$folder/src" --packagetype Both | Write-Host

    if (-not (Test-Path "$folder/solution.yaml")) { Write-SolutionFile "$folder/solution.yaml" $sources[$name] (Test-Path "$folder/src/bots") }

    pac solution create-settings --solution-folder "$folder/src" --settings-file "$work/$name.json" | Write-Host
    $required = Get-Content "$work/$name.json" -Raw | ConvertFrom-Json
    $targets = (Get-Content "$folder/solution.yaml" -Raw | ConvertFrom-Yaml -Ordered).environments
    foreach ($target in $targets.Keys | Where-Object { $_ -ne 'dev' } | ForEach-Object { $targets[$_] }) {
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
}
Remove-Item $work -Recurse -Force

# --- Pull request ----------------------------------------------------------------------------------------------------
& (Join-Path $PSScriptRoot '../validation/Test-Configuration.ps1') -ConfigurationRoot $root
# --force, because .gitignore can match a file inside a solution.
foreach ($name in $sources.Keys) { git -C $root add --all --force "solutions/$name" }
if (-not (git -C $root diff --cached --name-only)) {
    Write-Host 'The repository already has the latest version, so there is no pull request.'
    return
}
$pullRequest = @{
    ConfigurationRoot = $root
    Branch            = "export-solutions/$env:BUILD_BUILDID"
    Title             = "Export $($sources.Keys -join ', ') from $($domains.Keys -join ', ')"
    Description       = "Requested by $env:BUILD_REQUESTEDFOR with the export-solutions pipeline.`n`n" +
    'Fill in the values in solutions/*/settings/ that are still empty. pr-validate lists them. ' +
    'After the merge, deploy-solutions builds the solutions and deploys them.'
}
& (Join-Path $PSScriptRoot 'New-PullRequest.ps1') @pullRequest
