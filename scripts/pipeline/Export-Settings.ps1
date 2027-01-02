#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Reads the settings of all environments and environment groups in the tenant, and writes them in the client's repository.
.DESCRIPTION
    Only reads from the tenant. templates/stages/export-settings.yml has a step for each action:
      Groups         reads the environment groups
      Environments   reads the environments
      Write          writes and stages the files, after everything was read. After this,
                     templates/steps/open-pull-request.yml opens the pull request.
    Groups and Environments run inside an AzureCLI@2 task, which supplies the identity of the service connection.

    Write makes in the checkout of the client's repository:
      inventory/environments/<name>.yaml        one environment. The part above otherSettings has the format of a file in
                                                environments/. Terraform cannot manage what is below it.
      inventory/environment-groups/<name>.yaml  one environment group, with its rules
    These files are an overview. Nothing reads them, so a change in them does not reach the tenant.

    The overview also has the environments and groups of the business lines. Nothing is added to business-lines/, because
    those files only say what is different from the standard.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER WorkDirectory
    Folder that the actions share.
.PARAMETER PullRequestFile
    Only for Write. Gets the branch, title and description for New-PullRequest.ps1.
.PARAMETER AddToFiles
    Only for Write. Also adds the settings to the files of the environments and environment groups, so that platform-provision
    manages them from then on. A setting that is already in a file keeps the value of the file. The advanced connector policy of
    a group gets a file of its own when it has none yet. Sets the variable settingsAdded when a file changed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Groups', 'Environments', 'Write')] [string] $Action,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $WorkDirectory,
    [string] $PullRequestFile,
    [switch] $AddToFiles
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$root = (Resolve-Path $ConfigurationRoot).Path
$powerApps = 'https://service.powerapps.com'
$powerPlatform = 'https://api.powerplatform.com'
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')

# The schema of the files decides which settings Terraform can manage.
$schemaFile = Join-Path $PSScriptRoot '../../configuration/schemas/environment.schema.json'
$organizationSettings = (Get-Content $schemaFile -Raw | ConvertFrom-Json -AsHashtable).properties.organizationSettings
$organizationSchema = ConvertTo-Json $organizationSettings -Depth 20
$groupSchema = Get-Content (Join-Path $PSScriptRoot '../../configuration/schemas/environment-groups.schema.json') -Raw | ConvertFrom-Json -AsHashtable
$definitions = @{ '$defs' = $groupSchema.'$defs' }
$otherRulesSchema = ConvertTo-Json ($definitions + @{ '$ref' = '#/$defs/otherRules' }) -Depth 20
$securityPolicySchema = ConvertTo-Json ($definitions + $groupSchema.properties.groups.items.properties.contentSecurityPolicy) -Depth 20
$connectorPolicySchema = Get-Content (Join-Path $PSScriptRoot '../../configuration/schemas/acp.schema.json') -Raw

# The rules that have their own place in the files. The others go in otherRules.
$managedRules = @(
    'Sharing (App)', 'AdminDigest', 'SolutionChecker', 'MakerOnboarding', 'Lifecycle', 'Copilot (App)', 'GenerativeAISettings'
    'MakerOnboardingContent', 'ConnectorManagement', 'AdvancedConnectorPoliciesOnly', 'PowerAppsContentSecurityPolicy'
)
# Never written: text that may be a secret, IDs, and columns that are not a setting or that change by themselves.
$secret = 'key|token|secret|password|credential|certificate'
$noSetting = '^_|@|xml$|themedata$|^versionnumber$|^(current|next)\w*number$'
$guid = '^\{?[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}\}?$'

# --- Reading ---------------------------------------------------------------------------------------------------------
# Runs a part of the export that may fail, for example because the pipeline identity has no access to one environment.
function Read-Part {
    param([string] $Name, [System.Collections.Generic.List[string]] $NotRead, [scriptblock] $Script)

    try { & $Script } catch {
        $status = $_.Exception.Response.StatusCode
        $NotRead.Add($status ? "$Name (HTTP $([int]$status))" : $Name)
        Write-Host "  ! Could not read $($Name): $($_.Exception.Message)"
    }
}

# Returns the settings in an object from the service, by name and without empty ones.
function Select-Setting {
    param($Object, [string[]] $Except)

    $result = [ordered]@{}
    foreach ($property in $Object.PSObject.Properties | Sort-Object Name) {
        $value = $property.Value
        if ("$value" -eq '' -or $value -is [datetime] -or $value -match $guid) { continue }
        if ($property.Name -match $noSetting -or $property.Name -in $Except) { continue }
        if ($value -is [string] -and $property.Name -match $secret) { continue }
        $result[$property.Name] = $value
    }
    $result
}

# Returns the settings of an environment that a file in environments/ can contain.
function Select-OrganizationSetting {
    param($Organization, [hashtable] $SettingList, [bool] $Managed)

    $result = [ordered]@{}
    foreach ($name in $organizationSettings.properties.Keys) {
        if (-not $Managed -and $name -in $managedEnvironmentNames) { continue }
        $value = $name -in $settingListNames ? $SettingList[$name] : $Organization.$name
        if ("$value" -eq '') { continue }
        if ($name -in $settingListNames) {
            if ($organizationSettings.properties[$name].type -eq 'boolean') { $value = $value -in 'true', '1' }
            elseif ($value -match '^\d+$') { $value = [int]$value }
        }
        $json = ConvertTo-Json @{ $name = $value }
        if (Test-Json -Json $json -Schema $organizationSchema -ErrorAction Ignore) { $result[$name] = $value }
        else { Write-Host "  ! $name is '$value', which Terraform does not accept. It stays out of the files." }
    }
    $result
}

# Returns the connector policy of a group in the format of policies/advanced-connector-policies/.
function ConvertTo-ConnectorPolicy {
    param([string] $GroupKey, [System.Collections.IDictionary] $Rules)

    [ordered]@{
        environmentGroup                     = $GroupKey
        enforceAdvancedConnectorPoliciesOnly = [bool]$Rules['AdvancedConnectorPoliciesOnly'].EnableAdvancedConnectorPoliciesOnly
        # In the order of the service, because Terraform sees another order as a change.
        allowedConnectors                    = @(
            foreach ($allowed in $Rules['ConnectorManagement'].AllowedConnectorList) {
                $connector = [ordered]@{ connector = $allowed.AllowedConnector -replace '^.*/' }
                if ($allowed.AllowedActionsMode -eq 'SomeAllowed') { $connector.actions = @($allowed.AllowedActions) }
                $connector
            }
        )
    }
}

# Returns the content security policy of a group in the format of contentSecurityPolicy.
function ConvertTo-ContentSecurityPolicy {
    param([System.Collections.IDictionary] $Rule)

    $result = [ordered]@{}
    # The number is the bit for strict mode. Code apps do not have that.
    foreach ($app in @('modelDrivenApps', '', 1), @('canvasApps', 'ForCanvas', 8), @('codeApps', 'ForCodeApps', 0)) {
        $name, $suffix, $strictBit = $app
        $result[$name] = [ordered]@{ enabled = [bool]$Rule["IsContentSecurityPolicyEnabled$suffix"] }
        if ([int]$Rule.ContentSecurityPolicyOptions -band $strictBit) { $result[$name].strict = $true }
        $json = $Rule["ContentSecurityPolicyConfiguration$suffix"]
        $directives = $json ? (ConvertFrom-Json $json -AsHashtable) : @{}
        if (-not $directives.Count) { continue }
        $result[$name].sources = [ordered]@{}
        foreach ($directive in $directives.Keys | Sort-Object) {
            # Img-Src becomes imgSrc.
            $first, $second = $directive.ToLowerInvariant() -split '-', 2
            $key = $first + [cultureinfo]::InvariantCulture.TextInfo.ToTitleCase("$second")
            $result[$name].sources[$key] = @($directives[$directive].sources | ForEach-Object source)
        }
    }
    if ($Rule.ContentSecurityPolicyReportUri) { $result.reportUri = $Rule.ContentSecurityPolicyReportUri }
    if ($Rule.ContentSecurityPolicyReportingEndpoint) { $result.reportingEndpoint = $Rule.ContentSecurityPolicyReportingEndpoint }
    $result
}

# --- Writing ---------------------------------------------------------------------------------------------------------
function ConvertTo-FileName {
    param([string] $DisplayName, [string] $Id, [string[]] $Taken)

    $name = ($DisplayName.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $name) { return $Id }
    $name -in $Taken ? "$name-$($Id.Substring(0, 8).ToLowerInvariant().Trim('-'))" : $name
}

function Write-Overview {
    param([string] $Path, [System.Collections.IDictionary] $Content)

    $file = Join-Path $root $Path
    $null = New-Item (Split-Path $file) -ItemType Directory -Force
    $filled = [ordered]@{}
    foreach ($name in $Content.Keys) {
        $value = $Content[$name]
        if ($null -eq $value -or $value -is [string] -and -not $value) { continue }
        if ($value -is [System.Collections.ICollection] -and -not $value.Count) { continue }
        $filled[$name] = $value
    }
    '# Read from the tenant by the export-settings pipeline. A change in this file does not reach the tenant.', (ConvertTo-Yaml $filled).TrimEnd() |
        Set-Content $file
}

function Format-Value {
    param($Value)

    if ($Value -is [bool]) { return "$Value".ToLowerInvariant() }
    if ($Value -is [string]) { return "'$($Value.Replace("'", "''"))'" }
    "$Value"
}

# Returns the lines of one setting. A list or a deeper object takes more than one line.
function Format-Setting {
    param([string] $Name, $Value, [string] $Indent)

    if ($Value -is [string] -or $Value -is [ValueType]) { return "$Indent${Name}: $(Format-Value $Value)" }
    (ConvertTo-Yaml ([ordered]@{ $Name = $Value })).TrimEnd() -split "`r?`n" | ForEach-Object { "$Indent$_" }
}

# Adds the settings that a part of a YAML file does not have yet, and returns their names. Works on the lines, so that
# comments stay. Current is what the part contains now, from line Start to End. Its settings start with Indent.
function Add-Setting {
    param(
        [System.Collections.Generic.List[string]] $Lines, [int] $Start, [int] $End, [string] $Indent,
        [System.Collections.IDictionary] $Current, [System.Collections.IDictionary] $Settings
    )

    foreach ($name in $Settings.Keys) {
        $value = $Settings[$name]
        $count = $Lines.Count
        if ($value -isnot [System.Collections.IDictionary]) {
            if (-not $Current.Contains($name)) { $Lines.InsertRange($End, [string[]]@(Format-Setting $name $value $Indent)); $name }
            $End += $Lines.Count - $count
            continue
        }
        $missing = @($value.Keys | Where-Object { -not $Current.Contains($name) -or $_ -notin $Current[$name].Keys })
        if (-not $missing) { continue }

        $deeper = "$Indent  "
        $position = $End
        if ($Current.Contains($name)) {
            for ($header = $Start; $header -lt $End -and $Lines[$header] -cnotmatch "^$Indent${name}:\s*(#.*)?$"; $header++) { }
            if ($header -eq $End) { Write-Host "  ! $name is on one line in the file. Give each setting its own line to add the others."; continue }
            # The block ends after its last indented line.
            $position = $header + 1
            for ($i = $position; $i -lt $End -and $Lines[$i] -match "^($Indent\s|\s*#|\s*$)"; $i++) {
                if ($Lines[$i] -match '^\s+[^\s#]') {
                    if ($position -eq $header + 1) { $deeper = $Lines[$i] -replace '\S.*$' }
                    $position = $i + 1
                }
            }
        } else {
            $Lines.Insert($End, "$Indent${name}:")
            $position = $End + 1
        }
        $Lines.InsertRange($position, [string[]]@($missing | ForEach-Object { Format-Setting $_ $value[$_] $deeper }))
        $missing | ForEach-Object { "$name.$_" }
        $End += $Lines.Count - $count
    }
}

function Add-EnvironmentSetting {
    param([string] $Path, [System.Collections.IDictionary] $Settings)

    $lines = [System.Collections.Generic.List[string]]@(Get-Content $Path)
    Add-Setting $lines 0 $lines.Count '' (Get-Content $Path -Raw | ConvertFrom-Yaml) $Settings
    Set-Content $Path $lines
}

# The same for one group in a list of groups.
function Add-GroupSetting {
    param([string] $Path, [string] $Key, [System.Collections.IDictionary] $Settings)

    $lines = [System.Collections.Generic.List[string]]@(Get-Content $Path)
    $current = (Get-Content $Path -Raw | ConvertFrom-Yaml)['groups'] | Where-Object { $_['key'] -eq $Key }
    $first = $lines | Select-String '^(\s*)-(\s+)\S' | Select-Object -First 1
    if (-not $first) { Write-Host "  ! The groups in $Path are on one line, so nothing was added to $Key."; return }
    $dash = $first.Matches[0].Groups[1].Value
    $indent = "$dash $($first.Matches[0].Groups[2].Value)"
    for ($start = $first.LineNumber - 1; $start -lt $lines.Count; $start = $end) {
        # A group ends before the next dash, without the comments and empty lines in between.
        for ($end = $start + 1; $end -lt $lines.Count -and $lines[$end] -match "^($indent|\s*#|\s*$)"; $end++) { }
        $last = $end
        while ($lines[$last - 1] -match '^\s*(#.*)?$') { $last-- }
        if ($lines[$start..($last - 1)] -match "^($dash-\s+|$indent)key:\s*['`"]?$Key['`"]?\s*(#.*)?$") {
            Add-Setting $lines $start $last $indent $current $Settings
            break
        }
    }
    Set-Content $Path $lines
}

# --- The files that are there ----------------------------------------------------------------------------------------
$connectorPolicyFolder = 'policies/advanced-connector-policies'
$combined = Join-Path ([System.IO.Path]::GetTempPath()) "settings-$([guid]::NewGuid())"
try {
    $businessLines = & (Join-Path $PSScriptRoot '../configuration/Expand-BusinessLine.ps1') -ConfigurationRoot $root -Destination $combined -PassThru 6>$null

    $environmentFiles = foreach ($file in Get-ChildItem (Join-Path $combined 'environments/*.yaml'), (Join-Path $combined 'environments/sandboxes/*.yaml') -ErrorAction Ignore) {
        if ($file.Name -eq '_tenant.yaml') { continue }
        $data = Get-Content $file -Raw | ConvertFrom-Yaml
        $relative = [System.IO.Path]::GetRelativePath($combined, $file.FullName).Replace('\', '/')
        [pscustomobject]@{
            Name = $file.BaseName; Path = Join-Path $root $relative; Domain = $data['domain']; EnvironmentId = $data['environmentId']
            Relative = $relative; BusinessLine = $businessLines.Files[$relative]
        }
    }
    $groupFiles = @{}
    foreach ($file in Get-ChildItem (Join-Path $combined 'configuration/environment-groups.yaml'), (Join-Path $combined 'configuration/environment-groups/*.yaml') -ErrorAction Ignore) {
        $relative = [System.IO.Path]::GetRelativePath($combined, $file.FullName).Replace('\', '/')
        foreach ($group in (Get-Content $file -Raw | ConvertFrom-Yaml)['groups']) {
            $groupFiles[$group['displayName']] = [pscustomobject]@{
                Key = $group['key']; Path = Join-Path $root $relative; Data = $group; BusinessLine = $businessLines.Files[$relative]
            }
        }
    }
    $groupsWithConnectorPolicy = @(
        foreach ($file in Get-ChildItem (Join-Path $combined "$connectorPolicyFolder/*.yaml") -ErrorAction Ignore) {
            $file.BaseName
            (Get-Content $file -Raw | ConvertFrom-Yaml)['environmentGroup']
        }
    )
} finally {
    Remove-Item $combined -Recurse -Force -ErrorAction Ignore
}

# --- What the actions share ------------------------------------------------------------------------------------------
# Everything is read before the first file changes, so what Groups and Environments found waits here for Write.
$stateFile = Join-Path $WorkDirectory 'settings.xml'
$state = $Action -eq 'Groups' ? $null : (Import-Clixml $stateFile)

# The sign-in of the task is only good for new tokens during the first minutes, so all of them come first.
function Get-AllHeader {
    param([string[]] $Resource)

    foreach ($name in $Resource | Where-Object { $_ }) {
        try { $null = Get-Header $name.TrimEnd('/') } catch { Write-Host "  ! No token for ${name}: $($_.Exception.Message)" }
    }
}

# --- Read the environment groups -------------------------------------------------------------------------------------
if ($Action -eq 'Groups') {
    $groups = @(Get-EnvironmentGroup)
    $environments = @(Get-Environment)
    Write-Host "Found $($environments.Count) environment(s) and $($groups.Count) environment group(s)."

    Get-AllHeader $powerPlatform

    $notReadAnywhere = [System.Collections.Generic.List[string]]::new()
    $overviews = [ordered]@{}
    $groupsToAdd = [ordered]@{}
    $connectorPoliciesToAdd = [ordered]@{}
    $notAdded = [System.Collections.Generic.List[string]]::new()
    # The settings that each group decides for its environments, so they cannot be in the file of one environment.
    $lockedByGroup = @{}
    $taken = @($groupFiles.Values.Key)
    foreach ($group in $groups) {
        Write-Host "Environment group $($group.displayName)"
        $notRead = [System.Collections.Generic.List[string]]::new()
        $ruleSet = Read-Part 'rules' $notRead { Get-GroupRuleSet $group.id }
        $policy = Read-Part 'rule-based policies' $notRead { Get-GroupPolicy $group.id }
        $rules = Get-RuleValue $ruleSet $policy
        $lockedByGroup[$group.id] = @(
            foreach ($values in $rules.Values) { $values.Keys }
            if ($notRead.Count -or $rules.Contains('GenerativeAISettings')) { 'moveDataAcrossRegions', 'bingSearch' }
        )

        $file = $groupFiles[$group.displayName]
        $key = $file.Key
        $name = $key ?? (ConvertTo-FileName $group.displayName $group.id $taken)
        $taken += $name
        $managed = [ordered]@{}
        $other = [ordered]@{}
        foreach ($rule in $rules.Keys | Sort-Object) { ($rule -in $managedRules ? $managed : $other)[$rule] = $rules[$rule] }
        $overviews["inventory/environment-groups/$name.yaml"] = [ordered]@{
            displayName        = $group.displayName
            description        = $group.description
            key                = $key
            environmentGroupId = $group.id
            environments       = @($environments | Where-Object { $_.properties.parentEnvironmentGroup.id -eq $group.id } | ForEach-Object { $_.properties.displayName })
            rules              = $managed
            otherRules         = $other
            notRead            = $notRead
        }
        $notRead | ForEach-Object { $notReadAnywhere.Add("$($group.displayName): $_") }

        if ($file -and -not $file.BusinessLine) {
            $settings = [ordered]@{}
            if ($rules['Lifecycle'].RetentionPeriod -match '^(7|14|21|28)\.') { $settings.backupRetentionDays = [int]$Matches[1] }
            if ($rules['Copilot (App)'].Count) { $settings.aiGeneratedDescriptions = $rules['Copilot (App)'].DisableAiGeneratedDescriptions -ne 'true' }
            if ($rules['GenerativeAISettings'].Count -eq 2) {
                $settings.generativeAi = [ordered]@{
                    bingSearch            = $rules['GenerativeAISettings'].bingChatEnabled -eq 'true'
                    moveDataAcrossRegions = $rules['GenerativeAISettings'].crossGeoCopilotDataMovementEnabled -eq 'true'
                }
            }
            $settings.otherRules = [ordered]@{}
            foreach ($rule in $other.Keys) {
                $values = [ordered]@{}
                foreach ($setting in $other[$rule].Keys | Where-Object { $null -ne $other[$rule][$_] }) { $values[$setting] = $other[$rule][$setting] }
                if (-not $values.Count) { continue }
                if (Test-Json -Json (ConvertTo-Json @{ $rule = $values } -Depth 20) -Schema $otherRulesSchema -ErrorAction Ignore) { $settings.otherRules[$rule] = $values }
                else { $notAdded.Add("$($group.displayName): the rule $rule. Its values have a form that the files do not accept.") }
            }
            if ($rules.Contains('PowerAppsContentSecurityPolicy')) {
                $securityPolicy = ConvertTo-ContentSecurityPolicy $rules['PowerAppsContentSecurityPolicy']
                if (Test-Json -Json (ConvertTo-Json $securityPolicy -Depth 20) -Schema $securityPolicySchema -ErrorAction Ignore) { $settings.contentSecurityPolicy = $securityPolicy }
                elseif (-not $file.Data.Contains('contentSecurityPolicy')) {
                    $notAdded.Add("$($group.displayName): the content security policy. It has a form that the files do not accept. The values are in ``inventory/environment-groups/$name.yaml``.")
                }
            }
            $groupsToAdd[$group.displayName] = $settings
            $connectorPolicy = ConvertTo-ConnectorPolicy $key $rules
            if ($key -notin $groupsWithConnectorPolicy -and ($rules.Contains('ConnectorManagement') -or $connectorPolicy.enforceAdvancedConnectorPoliciesOnly)) {
                if (Test-Json -Json (ConvertTo-Json $connectorPolicy -Depth 20) -Schema $connectorPolicySchema -ErrorAction Ignore) {
                    $connectorPoliciesToAdd["$connectorPolicyFolder/$key.yaml"] = $connectorPolicy
                } else {
                    $notAdded.Add("$($group.displayName): the advanced connector policy. It has a form that the files do not accept. The values are in ``inventory/environment-groups/$name.yaml``.")
                }
            }
        }
    }

    $null = New-Item $WorkDirectory -ItemType Directory -Force
    @{
        Groups = @($groups | Select-Object id, displayName); LockedByGroup = $lockedByGroup; Overviews = $overviews; GroupsToAdd = $groupsToAdd
        ConnectorPoliciesToAdd = $connectorPoliciesToAdd; NotAdded = $notAdded; NotReadAnywhere = $notReadAnywhere
    } | Export-Clixml $stateFile -Depth 30
    return
}

# --- Read the environments -------------------------------------------------------------------------------------------
if ($Action -eq 'Environments') {
    $groups = $state.Groups
    $lockedByGroup = $state.LockedByGroup
    $overviews = $state.Overviews
    $notReadAnywhere = [System.Collections.Generic.List[string]]@($state.NotReadAnywhere)
    $toAdd = [ordered]@{}
    $environments = @(Get-Environment)
    Get-AllHeader (@($powerPlatform) + @($environments.properties.linkedEnvironmentMetadata.instanceUrl))
    $taken = @($environmentFiles.Name)
    foreach ($listed in $environments) {
        Write-Host "Environment $($listed.properties.displayName)"
        $notRead = [System.Collections.Generic.List[string]]::new()
        # The list leaves out some settings.
        $details = Read-Part 'details' $notRead {
            Invoke-Api "$environmentsUri/$($listed.name)?`$expand=properties/billingPolicy,properties/copilotPolicies&api-version=2023-06-01" $powerApps
        }
        $environment = $details ?? $listed
        $properties = $environment.properties
        $dataverse = $properties.linkedEnvironmentMetadata
        $group = $groups | Where-Object id -EQ $properties.parentEnvironmentGroup.id
        $isManaged = $group -or $properties.governanceConfiguration.protectionLevel -eq 'Standard'

        # The settings that a file in environments/ can contain, with the same names.
        $settings = [ordered]@{}
        if ($properties.updateCadence.id) { $settings.updateCadence = $properties.updateCadence.id }
        if ($dataverse.instanceUrl) {
            $settings.administrationMode = $properties.states.runtime.id -eq 'AdminMode'
            $settings.backgroundOperations = $dataverse.backgroundOperationsState -ne 'Disabled'
        }
        $generativeAi = [ordered]@{
            moveDataAcrossRegions = $properties.copilotPolicies.crossGeoCopilotDataMovementEnabled
            bingSearch            = $properties.bingChatEnabled
            microsoft365Services  = $properties.m365Enabled
            flexRouting           = $properties.copilotPolicies.crossBoundaryCopilotDataMovementEnabled
        }
        foreach ($name in @($generativeAi.Keys)) { if ($null -eq $generativeAi[$name]) { $generativeAi.Remove($name) } }
        if ($generativeAi.Count) { $settings.generativeAi = $generativeAi }

        $other = [ordered]@{ managedEnvironment = Select-Setting $properties.governanceConfiguration.settings.extendedSettings }
        Read-Part 'settings in the Power Platform API' $notRead {
            $response = Invoke-Api "$powerPlatform/environmentmanagement/environments/$($environment.name)/settings?api-version=2024-10-01" $powerPlatform
            $other.powerPlatform = Select-Setting ($response.objectResult | Select-Object -First 1) -Except 'id', 'tenantId'
        }
        if ($dataverse.instanceUrl) {
            Read-Part 'settings in Dataverse' $notRead {
                $current = Get-DataverseSetting $dataverse.instanceUrl.TrimEnd('/')
                $supported = Select-OrganizationSetting $current.Organization $current.SettingList $isManaged
                if ($supported.Count) { $settings.organizationSettings = $supported }
                $other.dataverse = Select-Setting $current.Organization -Except @($supported.Keys)
                $other.dataverseSettingList = Select-Setting ([pscustomobject]$current.SettingList) -Except @($supported.Keys)
            }
        }

        $file = $environmentFiles | Where-Object { $_.EnvironmentId -eq $environment.name -or $dataverse.domainName -and $_.Domain -eq $dataverse.domainName } |
            Select-Object -First 1
        $name = $file.Name ?? (ConvertTo-FileName $properties.displayName $environment.name $taken)
        $taken += $name
        $overview = [ordered]@{
            displayName      = $properties.displayName
            description      = $properties.description
            file             = $file.BusinessLine ?? $file.Relative
            environmentId    = $environment.name
            type             = $properties.environmentSku
            region           = $environment.location
            domain           = $dataverse.domainName
            language         = $dataverse.baseLanguage
            securityGroup    = $dataverse.securityGroupId
            environmentGroup = $group ? ($groupFiles[$group.displayName].Key ?? $group.displayName) : $null
        }
        foreach ($setting in $settings.Keys) { $overview[$setting] = $settings[$setting] }
        foreach ($part in @($other.Keys)) { if (-not $other[$part].Count) { $other.Remove($part) } }
        $overview.otherSettings = $other
        $overview.notRead = $notRead
        $overviews["inventory/environments/$name.yaml"] = $overview
        $notRead | ForEach-Object { $notReadAnywhere.Add("$($properties.displayName): $_") }

        if ($file -and -not $file.BusinessLine) {
            # What the file of the group sets for all its environments also stays out of the file of one environment.
            $fromGroup = $group ? $groupFiles[$group.displayName].Data.environmentSettings : $null
            foreach ($name in 'updateCadence', 'administrationMode', 'backgroundOperations' | Where-Object { $_ -in $fromGroup.Keys }) { $settings.Remove($name) }
            foreach ($part in 'generativeAi', 'organizationSettings' | Where-Object { $group -and $settings[$_] }) {
                $free = [ordered]@{}
                foreach ($name in $settings[$part].Keys | Where-Object { $_ -notin $lockedByGroup[$group.id] -and $_ -notin $fromGroup.$part.Keys }) { $free[$name] = $settings[$part][$name] }
                $settings[$part] = $free
            }
            $toAdd[$file.Path] = $settings
        }
    }

    $state.EnvironmentCount = $environments.Count
    $state.NotReadAnywhere = $notReadAnywhere
    $state.ToAdd = $toAdd
    $state | Export-Clixml $stateFile -Depth 30
    return
}

# --- Write the files -------------------------------------------------------------------------------------------------
if (-not $PullRequestFile) { throw 'Write needs a PullRequestFile.' }
$overviews = $state.Overviews
$toAdd = $state.ToAdd
$groupsToAdd = $state.GroupsToAdd
$connectorPoliciesToAdd = $state.ConnectorPoliciesToAdd
$notAdded = @($state.NotAdded)
$notReadAnywhere = @($state.NotReadAnywhere)

# The overview is new every time, so what is gone from the tenant also disappears here.
$inventory = Join-Path $root 'inventory'
if (Test-Path $inventory) { Remove-Item $inventory -Recurse }
foreach ($path in $overviews.Keys) { Write-Overview $path $overviews[$path] }

$added = [ordered]@{}
if ($AddToFiles) {
    foreach ($path in $toAdd.Keys) {
        $names = @(Add-EnvironmentSetting $path $toAdd[$path])
        if ($names) { $added[[System.IO.Path]::GetRelativePath($root, $path).Replace('\', '/')] += $names }
    }
    foreach ($name in $groupsToAdd.Keys) {
        $file = $groupFiles[$name]
        $names = @(Add-GroupSetting $file.Path $file.Key $groupsToAdd[$name])
        if ($names) { $added[[System.IO.Path]::GetRelativePath($root, $file.Path).Replace('\', '/')] += $names }
    }
    foreach ($path in $connectorPoliciesToAdd.Keys) {
        $null = New-Item (Join-Path $root $connectorPolicyFolder) -ItemType Directory -Force
        '# yaml-language-server: $schema=https://raw.githubusercontent.com/mathijs1231/governance-as-code/main/configuration/schemas/acp.schema.json',
        (ConvertTo-Yaml $connectorPoliciesToAdd[$path] -Options WithIndentedSequences).TrimEnd() | Set-Content (Join-Path $root $path)
        $added[$path] = @($connectorPoliciesToAdd[$path].Keys)
    }
    if ($added.Count) { Write-Host '##vso[task.setvariable variable=settingsAdded]true' }
}

git -C $root add --all
Write-Host "Wrote $($overviews.Count) file(s) in inventory/, and added settings to $($added.Count) other file(s)."

$description = @(
    "The settings of $($state.EnvironmentCount) environment(s) and $(@($state.Groups).Count) environment group(s), as they are in the tenant now."
    ''
    '`inventory/` is an overview. A change there does not reach the tenant.'
    if ($added.Count) {
        ''
        'These files now also contain the current settings, so platform-provision manages them after the merge:'
        ''
        $added.Keys | Select-Object -First 20 | ForEach-Object { "- ``$_``: $($added[$_].Count) setting(s)" }
        if ($added.Count -gt 20) { "- and $($added.Count - 20) more" }
    }
    if ($AddToFiles -and $businessLines.Files.Count) {
        ''
        'Nothing was added to `business-lines/`. When an environment there differs from its settings, the next apply changes it back.'
    }
    if ($AddToFiles -and $notAdded.Count) {
        ''
        'These are in the tenant, but not in the files. The next apply can remove a connector policy or content security policy that is not in the files:'
        ''
        $notAdded | ForEach-Object { "- $_" }
    }
    if ($notReadAnywhere.Count) {
        ''
        'The pipeline identity could not read everything:'
        ''
        $notReadAnywhere | Select-Object -First 20 | ForEach-Object { "- $_" }
        if ($notReadAnywhere.Count -gt 20) { "- and $($notReadAnywhere.Count - 20) more, see ``notRead`` in the files" }
    }
    ''
    "Requested by $env:BUILD_REQUESTEDFOR with the export-settings pipeline."
) -join "`n"
[ordered]@{
    Branch      = "export-settings/$env:BUILD_BUILDID"
    Title       = 'Save the current settings of the tenant'
    Description = $description
} | ConvertTo-Json | Set-Content $PullRequestFile
