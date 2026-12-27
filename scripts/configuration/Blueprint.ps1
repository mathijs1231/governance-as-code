# Functions that turn configuration/blueprint.yaml into settings files. New-EnvironmentSet.ps1 writes those files to the
# client's repository once. Expand-BusinessLine.ps1 makes them again in every pipeline run. Dot-source this file.

$schemaUri = 'https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas'

# Fills in the placeholders after the YAML is read, so no value can change the structure of a file.
function Expand-Placeholder {
    param($Node, [System.Collections.Generic.Dictionary[string, string]] $Values)

    if ($Node -is [string]) {
        return [regex]::Replace($Node, '__(name|NAME|group|GROUP|purpose|owner)__', { param($match) $Values[$match.Groups[1].Value] })
    }
    if ($Node -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Node.Keys) { $copy[$key] = Expand-Placeholder $Node[$key] $Values }
        return $copy
    }
    if ($Node -is [System.Collections.IList]) {
        return , @(foreach ($item in $Node) { Expand-Placeholder $item $Values })
    }
    $Node
}

# Returns the keys of the environment groups that have a file.
function Get-EnvironmentGroupKey {
    param([string] $Root)

    foreach ($file in Get-ChildItem (Join-Path $Root 'configuration/environment-groups.yaml'), (Join-Path $Root 'configuration/environment-groups/*.yaml') -File -ErrorAction Ignore) {
        (Get-Content $file -Raw | ConvertFrom-Yaml).groups.key
    }
}

# Returns the blueprint. Throws with one problem per line when it cannot be used.
function Read-Blueprint {
    param([string] $Root)

    $name = 'configuration/blueprint.yaml'
    $path = Join-Path $Root $name
    if (-not (Test-Path $path)) { throw "$name is missing. Copy it from client-template/ in the product repository." }
    try { $blueprint = Get-Content $path -Raw | ConvertFrom-Yaml -Ordered } catch {
        throw "${name}: not valid YAML. $($_.Exception.InnerException?.Message ?? $_.Exception.Message)"
    }
    $schemaErrors = @()
    $schema = Join-Path $PSScriptRoot '../../configuration/schemas/blueprint.schema.json'
    if (-not (Test-Json -Json (ConvertTo-Json $blueprint -Depth 20) -SchemaFile $schema -ErrorAction SilentlyContinue -ErrorVariable schemaErrors)) {
        throw ($schemaErrors | ForEach-Object { "${name}: $($_.Exception.Message)" }) -join "`n"
    }
    $blueprint
}

function Assert-SetInput {
    param([string] $Name, [string] $Purpose, [string] $Owner)

    if ($Name -cnotmatch '^[a-z][a-z0-9]{1,14}$') { throw "Name '$Name' must be 2 to 15 lowercase letters or digits and start with a letter." }
    if ($Owner -notmatch '^[^@\s]+@[^@\s]+$') { throw "Owner '$Owner' is not an email address." }
    if ($Purpose -notmatch '\S' -or $Purpose -match '[\p{Cc}]' -or $Purpose.Length -gt 200) { throw 'The purpose must be one line of at most 200 characters.' }
}

# Returns the files for a set of environments, without writing them:
#   Files   Path, Schema, Content, Kind (what it describes) and Part (the stage, or the name of the group in this set)
#   Groups  Key, Part, OfSet (false when sets have it in common) and Exists (it already has a file in Root)
function Get-BlueprintFile {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Purpose,
        [Parameter(Mandatory)] [string] $Owner,
        [Parameter(Mandatory)] [string[]] $Stage,
        [string] $SharedGroup
    )

    Assert-SetInput -Name $Name -Purpose $Purpose -Owner $Owner
    if ($SharedGroup -and $SharedGroup -cnotmatch '^[a-z][a-z0-9-]*$') { throw "Shared group '$SharedGroup' is not the name of a set." }

    $blueprint = Read-Blueprint $Root
    $setOfGroups = $SharedGroup ? $SharedGroup : $Name
    $values = [System.Collections.Generic.Dictionary[string, string]]::new()
    $values['name'] = $Name
    $values['NAME'] = $Name.ToUpperInvariant()
    $values['group'] = $setOfGroups
    $values['GROUP'] = $setOfGroups.ToUpperInvariant()
    $values['purpose'] = $Purpose.Trim()
    $values['owner'] = $Owner

    $files = [System.Collections.Generic.List[object]]::new()
    $groups = [ordered]@{}
    $existing = @(Get-EnvironmentGroupKey $Root)
    foreach ($key in 'dev', 'test', 'acc', 'prod', 'developer' | Where-Object { $_ -in $Stage }) {
        if (-not $blueprint.stages.Contains($key)) { throw "configuration/blueprint.yaml has no stage '$key'." }
        $parts = Expand-Placeholder $blueprint.stages[$key] $values
        $file = "$Name-$key.yaml"
        $files.Add([pscustomobject]@{ Path = "environments/$file"; Schema = 'environment.schema.json'; Content = $parts.environment; Kind = 'environment'; Part = $key })
        if ($parts.securityGroups) {
            $files.Add([pscustomobject]@{ Path = "configuration/security/groups/$file"; Schema = 'security-groups.schema.json'; Content = [ordered]@{ groups = $parts.securityGroups }; Kind = 'securityGroups'; Part = $key })
        }
        if ($parts.roleAssignments) {
            $files.Add([pscustomobject]@{ Path = "configuration/security/role-assignments/$file"; Schema = 'role-assignments.schema.json'; Content = [ordered]@{ assignments = $parts.roleAssignments }; Kind = 'roleAssignments'; Part = $key })
        }
        $group = $parts.environment.environmentGroup
        if ($group -and -not $groups.Contains($group)) {
            # A group without the placeholder, such as the one for developer environments, does not belong to a set.
            $inBlueprint = $blueprint.stages[$key].environment.environmentGroup
            $groups[$group] = [pscustomobject]@{
                Key = $group; Part = $inBlueprint -replace '^__group__-' -replace '__group__', $setOfGroups
                OfSet = $inBlueprint -clike '*__group__*'; Exists = $group -in $existing
            }
        }
    }

    $groupParts = Expand-Placeholder $blueprint.environmentGroups $values
    foreach ($parts in $groupParts) {
        $group = $groups[$parts.environmentGroup.key]
        if (-not $group -or $group.Exists) { continue }
        $file = "$($group.Key).yaml"
        $files.Add([pscustomobject]@{ Path = "configuration/environment-groups/$file"; Schema = 'environment-groups.schema.json'; Content = [ordered]@{ groups = @($parts.environmentGroup) }; Kind = 'environmentGroup'; Part = $group.Part })
        if ($parts.dataPolicy) {
            $files.Add([pscustomobject]@{ Path = "dlp/policies/$file"; Schema = 'dlp-policy.schema.json'; Content = $parts.dataPolicy; Kind = 'dataPolicy'; Part = $group.Part })
        }
        if ($parts.advancedConnectorPolicy) {
            $files.Add([pscustomobject]@{ Path = "policies/advanced-connector-policies/$file"; Schema = 'acp.schema.json'; Content = $parts.advancedConnectorPolicy; Kind = 'connectorPolicy'; Part = $group.Part })
        }
    }
    [pscustomobject]@{ Files = $files; Groups = @($groups.Values) }
}

function Write-SettingsFile {
    param([string] $Root, [string] $Path, [string] $Schema, $Content)

    $target = Join-Path $Root $Path
    $null = New-Item (Split-Path $target) -ItemType Directory -Force
    Set-Content $target ("# yaml-language-server: `$schema=$schemaUri/$Schema`n" + (ConvertTo-Yaml $Content -Options WithIndentedSequences)) -NoNewline
}
