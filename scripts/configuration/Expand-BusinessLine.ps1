#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Combines the standard in configuration/blueprint.yaml with the files in business-lines/, and the settings of environment
    groups with their environments.
.DESCRIPTION
    Copies the settings of a client to an empty folder and adds the files that each business line stands for, such as
    environments/finance-dev.yaml and dlp/policies/finance-nonprod.yaml. The check, Terraform and the other scripts read that
    folder, so for them a business line is the same as files that somebody wrote.

    An environment also gets the environmentSettings of its environment group. When both have a setting, the group decides.

    Nothing changes in the client's repository, and nothing is sent to a tenant. The same files always give the same result.
    Throws with one problem per line when a business line cannot be used.
.PARAMETER ConfigurationRoot
    Folder of the client's repository.
.PARAMETER Destination
    Folder for the result. It must not exist yet.
.PARAMETER PassThru
    Returns what was made:
      Files  the path of each new file, with the business line that it comes from
      Lines  Source, Environments, Groups and Allowed (the connectors it adds) of each business line
      Overlaps  File, Group, Setting and IsSame (whether the values are equal) of each setting that an environment and its
                group both have
.EXAMPLE
    ./scripts/configuration/Expand-BusinessLine.ps1 -ConfigurationRoot ../contoso-governance -Destination ./out/contoso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Destination,
    [switch] $PassThru
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Blueprint.ps1')
. (Join-Path $PSScriptRoot 'Connector.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path
$schemaFile = Join-Path $PSScriptRoot '../../configuration/schemas/business-line.schema.json'
$problems = [System.Collections.Generic.List[string]]::new()
$files = [ordered]@{}
$lines = [System.Collections.Generic.List[object]]::new()

# Puts the values of Extra on top of Base. A list replaces the whole list.
function Merge-Setting {
    param([System.Collections.IDictionary] $Base, [System.Collections.IDictionary] $Extra)

    foreach ($key in $Extra.Keys) {
        if ($Base[$key] -is [System.Collections.IDictionary] -and $Extra[$key] -is [System.Collections.IDictionary]) { Merge-Setting $Base[$key] $Extra[$key] }
        else { $Base[$key] = $Extra[$key] }
    }
}

# Returns the settings that are in both, with a name such as organizationSettings.isauditenabled.
function Get-Overlap {
    param([System.Collections.IDictionary] $Own, [System.Collections.IDictionary] $Group, [string] $Prefix)

    foreach ($key in $Group.Keys | Where-Object { $Own.Contains($_) }) {
        if ($Own[$key] -is [System.Collections.IDictionary] -and $Group[$key] -is [System.Collections.IDictionary]) { Get-Overlap $Own[$key] $Group[$key] "$Prefix$key." }
        else { [pscustomobject]@{ Setting = "$Prefix$key"; IsSame = "$($Own[$key])" -eq "$($Group[$key])" } }
    }
}

# Reads one file in business-lines/. Returns nothing when it cannot be used.
function Read-BusinessLine {
    param([System.IO.FileInfo] $File, [string] $Source)

    try { $line = Get-Content $File -Raw | ConvertFrom-Yaml -Ordered } catch {
        $problems.Add("${Source}: not valid YAML. $($_.Exception.InnerException?.Message ?? $_.Exception.Message)")
        return
    }
    $schemaErrors = @()
    if (Test-Json -Json (ConvertTo-Json $line -Depth 20) -SchemaFile $schemaFile -ErrorAction SilentlyContinue -ErrorVariable schemaErrors) { return $line }
    foreach ($schemaError in $schemaErrors) { $problems.Add("${Source}: $($schemaError.Exception.Message)") }
}

# Moves connectors in the policies of a business line. Allow and Block hold names, without references to a set.
function Edit-LineConnector {
    param([object[]] $LineFiles, [string[]] $Allow, [string[]] $Block, [string] $Source)

    $withoutConnectorPolicy = @(($LineFiles | Where-Object Kind -EQ 'environmentGroup').Part | Where-Object { $_ -notin ($LineFiles | Where-Object Kind -EQ 'connectorPolicy').Part })
    foreach ($file in $LineFiles | Where-Object Kind -EQ 'dataPolicy') {
        $policy = $file.Content
        $classified = [ordered]@{}
        foreach ($class in 'business', 'nonBusiness', 'blocked') {
            $classified[$class] = @(Resolve-ConnectorSet $policy.connectorGroups[$class] $connectorSets | Where-Object { $_ -notin $Allow -and $_ -notin $Block })
        }
        # Without connectors in business, everything that is not blocked can be used together.
        if ($classified.business -or $policy.defaultClassification -eq 'blocked') { $classified.business += $Allow }
        # An advanced connector policy blocks them already.
        if ($file.Part -in $withoutConnectorPolicy) { $classified.blocked += @($Block | Where-Object { -not (Test-UnblockableConnector $_) }) }
        $policy.connectorGroups = [ordered]@{}
        foreach ($class in $classified.Keys | Where-Object { $classified[$_] }) { $policy.connectorGroups[$class] = @($classified[$class] | Select-Object -Unique) }
        foreach ($connector in $Block | Where-Object { $policy.connectorRules -and $policy.connectorRules.Contains($_) }) { $policy.connectorRules.Remove($connector) }
        if ($policy.Contains('connectorRules') -and -not $policy.connectorRules.Count) { $policy.Remove('connectorRules') }
    }
    foreach ($policy in $LineFiles | Where-Object Kind -EQ 'connectorPolicy' | ForEach-Object Content) {
        $kept = @($policy.allowedConnectors | Where-Object { $_.connector -notin $Block })
        $policy.allowedConnectors = $kept + @($Allow | Where-Object { $_ -notin $kept.connector } | ForEach-Object { [ordered]@{ connector = $_ } })
    }

    foreach ($connector in $Block | Where-Object { $withoutConnectorPolicy -and (Test-UnblockableConnector $_) }) {
        $problems.Add("${Source}: connector '$connector' cannot be blocked by a data policy. First give the group $($withoutConnectorPolicy -join ' and ') an advancedConnectorPolicy in configuration/blueprint.yaml.")
    }
}

# --- Copy ------------------------------------------------------------------------------------------------------------
if (Test-Path $Destination) { throw "The folder $Destination already exists. Choose another one." }
$null = New-Item $Destination -ItemType Directory
$combined = (Resolve-Path $Destination).Path
foreach ($folder in 'configuration', 'dlp', 'environments', 'policies') {
    if (Test-Path (Join-Path $root $folder)) { Copy-Item (Join-Path $root $folder) $combined -Recurse }
}

# --- Business lines --------------------------------------------------------------------------------------------------
$lineFiles = @(Get-ChildItem (Join-Path $root 'business-lines/*.yaml') -File -ErrorAction Ignore | Sort-Object Name)
if ($lineFiles) {
    $blueprint = Read-Blueprint $root
    $connectorSets = Read-ConnectorSet $root
    $neverAllowed = @(Resolve-ConnectorSet $blueprint.neverAllowConnectors $connectorSets)
}
foreach ($file in $lineFiles) {
    $source = "business-lines/$($file.Name)"
    $line = Read-BusinessLine $file $source
    if (-not $line) { continue }
    try {
        $set = Get-BlueprintFile -Root $combined -Name $file.BaseName -Purpose $line.purpose -Owner $line.owner -Stage $line.stages
    } catch {
        $problems.Add("${source}: $($_.Exception.Message)")
        continue
    }
    $taken = @($set.Files.Path | Where-Object { Test-Path (Join-Path $combined $_) })
    if ($taken) {
        $problems.Add("${source}: $($taken -join ', ') already exists. Remove that file, or take its stage out of this one.")
        continue
    }

    foreach ($stage in $line.environmentSettings.Keys) {
        $environment = $set.Files | Where-Object { $_.Kind -eq 'environment' -and $_.Part -eq $stage }
        if ($environment) { Merge-Setting $environment.Content $line.environmentSettings[$stage] }
        else { $problems.Add("${source}: environmentSettings.$stage has no effect, because $stage is not in stages.") }
    }

    # Only the groups that belong to this business line alone.
    $own = @($set.Groups | Where-Object { $_.OfSet -and -not $_.Exists })
    foreach ($part in $line.groupRules.Keys) {
        if ($part -in $own.Part) {
            Merge-Setting ($set.Files | Where-Object { $_.Kind -eq 'environmentGroup' -and $_.Part -eq $part }).Content.groups[0] $line.groupRules[$part]
        } else {
            $problems.Add("${source}: groupRules.$part has no effect. The groups of this business line are: $($own.Part -join ', ').")
        }
    }

    $allow = @(Resolve-ConnectorSet $line.connectors.allow $connectorSets)
    $block = @(Resolve-ConnectorSet $line.connectors.block $connectorSets)
    foreach ($connector in @($allow) + @($block) | Where-Object { $_ -like '@set:*' }) { $problems.Add("${source}: '$connector' has no file in dlp/connector-groups/.") }
    foreach ($connector in $allow | Where-Object { $_ -in $block }) { $problems.Add("${source}: connector '$connector' is in both allow and block.") }
    foreach ($connector in $allow | Where-Object { $_ -in $neverAllowed }) {
        $problems.Add("${source}: connector '$connector' is in neverAllowConnectors of configuration/blueprint.yaml, so no business line may allow it.")
    }
    if ($allow -or $block) {
        $ownFiles = @($set.Files | Where-Object { $_.Kind -in 'environmentGroup', 'dataPolicy', 'connectorPolicy' -and $_.Part -in $own.Part })
        $changeable = @($own | Where-Object { $_.Part -in ($ownFiles | Where-Object Kind -NE 'environmentGroup').Part })
        $notChangeable = @($set.Files | Where-Object { $_.Kind -eq 'environment' -and $_.Content.environmentGroup -notin $changeable.Key })
        if ($notChangeable) {
            $problems.Add("${source}: connectors has no effect in $($notChangeable.Part -join ' and '), because this business line has no data policy or connector policy of its own there.")
        } else {
            Edit-LineConnector $ownFiles $allow $block $source
        }
    }

    foreach ($new in $set.Files) {
        Write-SettingsFile $combined $new.Path $new.Schema $new.Content
        $files[$new.Path] = $source
    }
    $environments = @($set.Files | Where-Object Kind -EQ 'environment' | ForEach-Object { "$($file.BaseName)-$($_.Part)" })
    $lines.Add([pscustomobject]@{ Source = $source; Environments = $environments; Groups = @(($set.Groups | Where-Object Exists -EQ $false).Key); Allowed = $allow })
    Write-Host "  $source stands for $($environments -join ', ')"
}
if ($problems.Count) { throw $problems -join "`n" }

# --- Policies that leave out the business lines ----------------------------------------------------------------------
foreach ($file in $lines.Groups ? (Get-ChildItem (Join-Path $combined 'dlp/policies/*.yaml') -File -ErrorAction Ignore) : @()) {
    # A file that cannot be read is for the check to report.
    try { $policy = Get-Content $file -Raw | ConvertFrom-Yaml -Ordered } catch { continue }
    if (-not $policy.scope.exceptBusinessLines) { continue }
    $policy.scope.type = 'ExceptEnvironments'
    $policy.scope.environmentGroups = @(@($policy.scope.environmentGroups) + @($lines.Groups) | Where-Object { $_ } | Select-Object -Unique)
    Write-SettingsFile $combined "dlp/policies/$($file.Name)" 'dlp-policy.schema.json' $policy
}

# --- Environments that get settings from their group -----------------------------------------------------------------
$settingsByGroup = @{}
foreach ($file in Get-ChildItem (Join-Path $combined 'configuration/environment-groups.yaml'), (Join-Path $combined 'configuration/environment-groups/*.yaml') -File -ErrorAction Ignore) {
    # A file that cannot be read is for the check to report.
    try { $groups = (Get-Content $file -Raw | ConvertFrom-Yaml -Ordered).groups } catch { continue }
    foreach ($group in $groups | Where-Object { $_.environmentSettings -is [System.Collections.IDictionary] }) { $settingsByGroup["$($group.key)"] = $group.environmentSettings }
}
$overlaps = @(
    foreach ($file in $settingsByGroup.Count ? (Get-ChildItem (Join-Path $combined 'environments/*.yaml'), (Join-Path $combined 'environments/sandboxes/*.yaml') -File -Exclude '_tenant.yaml' -ErrorAction Ignore) : @()) {
        try { $environment = Get-Content $file -Raw | ConvertFrom-Yaml -Ordered } catch { continue }
        $settings = $settingsByGroup["$($environment.environmentGroup)"]
        if (-not $settings) { continue }
        $path = [System.IO.Path]::GetRelativePath($combined, $file.FullName).Replace('\', '/')
        # An environment with overrides of its own also has to name the profile.
        Get-Overlap $environment $settings | Where-Object { -not ($_.IsSame -and $_.Setting -eq 'otherSettings.profile') } |
            Select-Object @{ Name = 'File'; Expression = { $path } }, @{ Name = 'Group'; Expression = { $environment.environmentGroup } }, Setting, IsSame
        Merge-Setting $environment $settings
        Write-SettingsFile $combined $path 'environment.schema.json' $environment
    }
)

if ($PassThru) { [pscustomobject]@{ Files = $files; Lines = $lines; Overlaps = $overlaps } }
