#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Checks a client's configuration files offline: first against the JSON schemas, then against each other.
.DESCRIPTION
    Prints one line per problem and throws if there are any, so a pipeline step fails.
    Nothing is sent to a tenant.
.PARAMETER ConfigurationRoot
    Folder that contains environments/ and dlp/. Defaults to the example client in this repository.
.EXAMPLE
    ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot ../contoso-governance
#>
[CmdletBinding()]
param(
    [string] $ConfigurationRoot = (Join-Path $PSScriptRoot '../../client-template')
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $ConfigurationRoot).Path
$schemas = (Resolve-Path (Join-Path $PSScriptRoot '../../configuration/schemas')).Path
$problems = [System.Collections.Generic.List[string]]::new()

# Reads a YAML file and validates it. Returns $null if the file cannot be used in the later checks.
function Read-ConfigurationFile {
    param([string] $Path, [string] $Schema)

    $name = [System.IO.Path]::GetRelativePath($root, $Path)
    try {
        $data = Get-Content $Path -Raw | ConvertFrom-Yaml -Ordered
        $json = ConvertTo-Json $data -Depth 20
    } catch {
        $problems.Add("${name}: not valid YAML. $($_.Exception.InnerException?.Message ?? $_.Exception.Message)")
        return
    }
    $schemaErrors = @()
    $valid = Test-Json -Json $json -SchemaFile (Join-Path $schemas $Schema) -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if (-not $valid) {
        foreach ($schemaError in $schemaErrors) { $problems.Add("${name}: $($schemaError.Exception.Message)") }
        return
    }
    $data
}

function Get-ConfigurationFile {
    param([string] $Folder)

    $path = Join-Path $root $Folder
    if (Test-Path $path) { Get-ChildItem $path -Filter '*.yaml' -File | Where-Object Name -NE '_tenant.yaml' }
}

$tenantPath = Join-Path $root 'environments/_tenant.yaml'
$tenant = $null
if (Test-Path $tenantPath) {
    $tenant = Read-ConfigurationFile $tenantPath 'tenant.schema.json'
} else {
    $problems.Add('environments/_tenant.yaml: file is missing.')
}

$environmentFiles = @(Get-ConfigurationFile 'environments')
$environments = [ordered]@{}
foreach ($file in $environmentFiles) {
    $data = Read-ConfigurationFile $file.FullName 'environment.schema.json'
    if ($data) { $environments[$file.BaseName] = $data }
}
if (-not $environmentFiles) { $problems.Add('environments/: no environment files found.') }

$policies = [ordered]@{}
$policyFiles = @(Get-ConfigurationFile 'dlp')
foreach ($file in $policyFiles) {
    $data = Read-ConfigurationFile $file.FullName 'dlp-policy.schema.json'
    if ($data) { $policies[$file.BaseName] = $data }
}

# Environments: allowed region, unique name and URL.
foreach ($name in $environments.Keys) {
    if ($tenant) {
        $location = $environments[$name]['location'] ?? $tenant['defaults']['location']
        if ($location -notin $tenant['allowedLocations']) {
            $problems.Add("environments/$name.yaml: location '$location' is not in allowedLocations.")
        }
    }
}
foreach ($property in 'displayName', 'domain') {
    $environments.Values | Group-Object { $_[$property] } | Where-Object Count -GT 1 | ForEach-Object {
        $problems.Add("environments/: $property '$($_.Name)' is used by more than one environment.")
    }
}

# DLP policies: known environments, one group per connector, and a final catch-all for custom connectors.
foreach ($name in $policies.Keys) {
    $policy = $policies[$name]
    foreach ($environment in $policy['environments']) {
        if ($environment -notin $environmentFiles.BaseName) {
            $problems.Add("dlp/$name.yaml: environment '$environment' has no file in environments/.")
        }
    }
    $connectors = $policy['connectors']
    @($connectors['business']) + @($connectors['nonBusiness']) + @($connectors['blocked']) |
        Group-Object | Where-Object Count -GT 1 | ForEach-Object {
            $problems.Add("dlp/$name.yaml: connector '$($_.Name)' is in more than one group.")
        }
    $patterns = @($policy['customConnectors'] | ForEach-Object { $_['hostUrlPattern'] })
    if ($patterns.IndexOf('*') -ne $patterns.Count - 1) {
        $problems.Add("dlp/$name.yaml: the last customConnectors pattern must be '*', and only the last.")
    }
}

# Every environment needs a policy. Skipped if a policy file was unreadable, because the answer would be a guess.
if ($policies.Count -eq $policyFiles.Count) {
    $covered = @($policies.Values | ForEach-Object { $_['environments'] })
    foreach ($name in $environments.Keys) {
        if ($name -notin $covered) { $problems.Add("environments/$name.yaml: no DLP policy applies to this environment.") }
    }
}

if ($problems.Count) {
    $problems | ForEach-Object { Write-Host "  x $_" }
    throw "Configuration check failed with $($problems.Count) problem(s)."
}
Write-Host "Configuration check passed: $($environments.Count) environment(s), $($policies.Count) DLP policy file(s)."
