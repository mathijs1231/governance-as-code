#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Writes the files for one environment or a set of environments (DEV, TEST, ACC, PROD) from the client's blueprint.
    The stage developer is a developer environment for one person, the owner.
.DESCRIPTION
    Reads configuration/blueprint.yaml in the client's repository. For every stage it writes the environment, its
    Entra group and its roles. It also writes the environment groups that do not exist yet, with their policies.
    Everything for one environment is in files with the same name, such as hr-test.yaml. Existing files never change.

    Nothing is sent to a tenant. Run Test-Configuration.ps1 afterwards, and open a pull request with the new files.
.PARAMETER Name
    Short name of the set, such as hr. Environments are called hr-dev, hr-test, hr-acc and hr-prod.
.PARAMETER SharedGroup
    Name of an existing set. The new environments join its environment groups, with the same settings and policies.
    Leave it out to give this set its own groups.
.EXAMPLE
    ./scripts/configuration/New-EnvironmentSet.ps1 -ConfigurationRoot ../contoso-governance -Name hr `
        -Purpose 'HR apps' -Owner jdoe@contoso.com
.EXAMPLE
    ./scripts/configuration/New-EnvironmentSet.ps1 -ConfigurationRoot ../contoso-governance -Name finance `
        -Purpose 'Finance apps' -Owner jdoe@contoso.com -Stage dev, prod -SharedGroup hr
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [string] $Purpose,
    [Parameter(Mandatory)] [string] $Owner,
    [ValidateSet('dev', 'test', 'acc', 'prod', 'developer')] [string[]] $Stage = @('dev', 'test', 'acc', 'prod'),
    [string] $SharedGroup
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $ConfigurationRoot).Path

if ($Name -cnotmatch '^[a-z][a-z0-9]{1,14}$') { throw "Name '$Name' must be 2 to 15 lowercase letters or digits and start with a letter." }
if ($SharedGroup -and $SharedGroup -cnotmatch '^[a-z][a-z0-9-]*$') { throw "Shared group '$SharedGroup' is not the name of a set." }
if ($Owner -notmatch '^[^@\s]+@[^@\s]+$') { throw "Owner '$Owner' is not an email address." }
if ($Purpose -notmatch '\S' -or $Purpose -match '[\p{Cc}]' -or $Purpose.Length -gt 200) { throw 'The purpose must be one line of at most 200 characters.' }

$blueprintPath = Join-Path $root 'configuration/blueprint.yaml'
if (-not (Test-Path $blueprintPath)) { throw 'configuration/blueprint.yaml is missing. Copy it from client-template/ in the product repository.' }
$blueprint = Get-Content $blueprintPath -Raw | ConvertFrom-Yaml -Ordered

$group = $SharedGroup ? $SharedGroup : $Name
$values = [System.Collections.Generic.Dictionary[string, string]]::new()
$values['name'] = $Name
$values['NAME'] = $Name.ToUpperInvariant()
$values['group'] = $group
$values['GROUP'] = $group.ToUpperInvariant()
$values['purpose'] = $Purpose.Trim()
$values['owner'] = $Owner

# Fills in the placeholders after the YAML is read, so no value can change the structure of a file.
function Expand-Placeholder {
    param($Node)

    if ($Node -is [string]) {
        return [regex]::Replace($Node, '__(name|NAME|group|GROUP|purpose|owner)__', { param($match) $values[$match.Groups[1].Value] })
    }
    if ($Node -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Node.Keys) { $copy[$key] = Expand-Placeholder $Node[$key] }
        return $copy
    }
    if ($Node -is [System.Collections.IList]) {
        return , @(foreach ($item in $Node) { Expand-Placeholder $item })
    }
    $Node
}

$existingGroups = @(
    foreach ($file in Get-ChildItem (Join-Path $root 'configuration/environment-groups.yaml'), (Join-Path $root 'configuration/environment-groups/*.yaml') -File -ErrorAction Ignore) {
        (Get-Content $file -Raw | ConvertFrom-Yaml).groups.key
    }
)
$files = [ordered]@{}
function Add-File {
    param([string] $Path, [string] $Schema, $Content)

    $files[$Path] = "# yaml-language-server: `$schema=https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas/$Schema`n" + (ConvertTo-Yaml $Content -Options WithIndentedSequences)
}

# --- Environments ----------------------------------------------------------------------------------------------------
$neededGroups = [System.Collections.Generic.HashSet[string]]::new()
$groupsOfSet = [System.Collections.Generic.HashSet[string]]::new()
foreach ($key in 'dev', 'test', 'acc', 'prod', 'developer' | Where-Object { $_ -in $Stage }) {
    if (-not $blueprint.stages.Contains($key)) { throw "configuration/blueprint.yaml has no stage '$key'." }
    $parts = Expand-Placeholder $blueprint.stages[$key]
    $file = "$Name-$key.yaml"
    Add-File "environments/$file" 'environment.schema.json' $parts.environment
    if ($parts.securityGroups) { Add-File "configuration/security/groups/$file" 'security-groups.schema.json' ([ordered]@{ groups = $parts.securityGroups }) }
    if ($parts.roleAssignments) { Add-File "configuration/security/role-assignments/$file" 'role-assignments.schema.json' ([ordered]@{ assignments = $parts.roleAssignments }) }
    if ($parts.environment.environmentGroup) { $null = $neededGroups.Add($parts.environment.environmentGroup) }
    # A group without the placeholder, such as the one for developer environments, does not belong to a set.
    if ($blueprint.stages[$key].environment.environmentGroup -like '*__group__*') { $null = $groupsOfSet.Add($parts.environment.environmentGroup) }
}

# --- Environment groups ----------------------------------------------------------------------------------------------
$missingGroups = @($neededGroups | Where-Object { $_ -notin $existingGroups })
$notShared = @($missingGroups | Where-Object { $_ -in $groupsOfSet })
if ($SharedGroup -and $notShared) { throw "Set '$SharedGroup' has no environment group '$($notShared -join "' or '")', so it cannot be shared." }
$groupParts = Expand-Placeholder $blueprint.environmentGroups
foreach ($parts in $groupParts) {
    $key = $parts.environmentGroup.key
    if ($key -notin $missingGroups) { continue }
    Add-File "configuration/environment-groups/$key.yaml" 'environment-groups.schema.json' ([ordered]@{ groups = @($parts.environmentGroup) })
    if ($parts.dataPolicy) { Add-File "dlp/policies/$key.yaml" 'dlp-policy.schema.json' $parts.dataPolicy }
    if ($parts.advancedConnectorPolicy) { Add-File "policies/advanced-connector-policies/$key.yaml" 'acp.schema.json' $parts.advancedConnectorPolicy }
}

# --- Write -----------------------------------------------------------------------------------------------------------
$existingFiles = @($files.Keys | Where-Object { Test-Path (Join-Path $root $_) })
if ($existingFiles) { throw "These files already exist, so nothing was written: $($existingFiles -join ', '). Edit them to change the environment." }
foreach ($path in $files.Keys) {
    $target = Join-Path $root $path
    $null = New-Item (Split-Path $target) -ItemType Directory -Force
    Set-Content $target $files[$path] -NoNewline
    Write-Host "  + $path"
}
foreach ($key in $neededGroups | Where-Object { $_ -in $existingGroups }) { Write-Host "  = existing environment group $key" }
