#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Reads the settings of all environments and environment groups in the tenant, and opens a pull request with them.
.DESCRIPTION
    Runs inside an AzureCLI@2 task, which supplies the identity of the service connection. Only reads from the tenant.

    Writes in the checkout of the client's repository:
      inventory/environments/<name>.yaml        one environment. The part above otherSettings has the format of a file in
                                                environments/. Terraform cannot manage what is below it.
      inventory/environment-groups/<name>.yaml  one environment group, with its rules
    These files are an overview. Nothing reads them, so a change in them does not reach the tenant.

    When nothing changed since the previous export, there is no pull request.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER AddToFiles
    Also adds the settings to the files in environments/, so that Terraform manages them from then on. A setting that is
    already in a file keeps the value of the file.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [switch] $AddToFiles
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$root = (Resolve-Path $ConfigurationRoot).Path
$powerApps = 'https://service.powerapps.com'
$powerPlatform = 'https://api.powerplatform.com'
$environmentsUri = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments'
$groupsUri = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/environmentGroups'

# The schema of the files decides which settings Terraform can manage.
$schemaFile = Join-Path $PSScriptRoot '../../configuration/schemas/environment.schema.json'
$organizationSettings = (Get-Content $schemaFile -Raw | ConvertFrom-Json -AsHashtable).properties.organizationSettings
$organizationSchema = ConvertTo-Json $organizationSettings -Depth 20

# Dataverse keeps these outside the organization table.
$settingListNames = @(
    'EnableCopilotAnswerControl', 'appcopilotenabled', 'FormPredictEnabled', 'FormPredictSmartPasteEnabledOnByDefault'
    'FormFillBarUXEnabled', 'NLGridSearchSetting', 'NLChartDataVisualizationSetting'
)
# The service refuses these for an environment that is not managed.
$managedEnvironmentNames = @(
    'enableipbasedcookiebinding', 'enableipbasedfirewallrule', 'enableipbasedfirewallruleinauditmode', 'allowapplicationuseraccess'
    'allowmicrosofttrustedservicetags', 'allowediprangeforfirewall', 'allowedservicetagsforfirewall', 'reverseproxyipaddresses'
)
# The rules that configuration/environment-groups.yaml, its profiles and the advanced connector policies cover.
$managedRules = @(
    'Sharing (App)', 'AdminDigest', 'SolutionChecker', 'MakerOnboarding', 'Lifecycle', 'Copilot (App)', 'GenerativeAISettings'
    'MakerOnboardingContent', 'ConnectorManagement', 'AdvancedConnectorPoliciesOnly', 'PowerAppsContentSecurityPolicy'
)
# Never written: text that may be a secret, IDs, and columns that are not a setting or that change by themselves.
$secret = 'key|token|secret|password|credential|certificate'
$noSetting = '^_|@|xml$|themedata$|^versionnumber$|^(current|next)\w*number$'
$guid = '^\{?[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}\}?$'

# --- Reading ---------------------------------------------------------------------------------------------------------
$tokens = @{}
function Get-Header {
    param([string] $Resource)

    if (-not $tokens[$Resource]) {
        $tokens[$Resource] = az account get-access-token --resource $Resource --query accessToken --output tsv
    }
    @{ Authorization = "Bearer $($tokens[$Resource])" }
}

function Read-Api {
    param([string] $Uri, [string] $Resource)

    $headers = Get-Header $Resource
    for ($attempt = 1; ; $attempt++) {
        try { return Invoke-RestMethod $Uri -Headers $headers } catch {
            # Trying again only helps when the service is busy or cannot be reached, not when it refuses.
            $status = [int]$_.Exception.Response.StatusCode
            if ($attempt -eq 4 -or $status -in 400..428 -or $status -in 430..499) { throw }
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Read-List {
    param([string] $Uri, [string] $Resource)

    while ($Uri) {
        $page = Read-Api $Uri $Resource
        $page.value | Where-Object { $_ }
        $Uri = $page.nextLink ?? $page.'@odata.nextLink'
    }
}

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

# Adds the settings that a YAML file does not have yet, and returns their names. Works on the text, so that comments stay.
function Add-Setting {
    param([string] $Path, [System.Collections.IDictionary] $Settings)

    $current = Get-Content $Path -Raw | ConvertFrom-Yaml
    $lines = [System.Collections.Generic.List[string]]@(Get-Content $Path)
    foreach ($name in $Settings.Keys) {
        $value = $Settings[$name]
        if ($value -isnot [System.Collections.IDictionary]) {
            if (-not $current.Contains($name)) { $lines.Add("${name}: $(Format-Value $value)"); $name }
            continue
        }
        $missing = @($value.Keys | Where-Object { -not $current.Contains($name) -or $_ -notin $current[$name].Keys })
        if (-not $missing) { continue }

        $indent = '  '
        if ($current.Contains($name)) {
            $header = $lines | Select-String "^${name}:\s*(#.*)?$" -CaseSensitive | Select-Object -First 1
            if (-not $header) { Write-Host "  ! $name is on one line in $Path. Give each setting its own line to add the others."; continue }
            # The block ends after its last indented line. LineNumber starts at 1, so it is the index of the next line.
            $end = $header.LineNumber
            for ($i = $end; $i -lt $lines.Count -and $lines[$i] -match '^(\s|#|$)'; $i++) {
                if ($lines[$i] -match '^(\s+)[^\s#]') { $indent = $Matches[1]; $end = $i + 1 }
            }
        } else {
            $lines.Add("${name}:")
            $end = $lines.Count
        }
        $lines.InsertRange($end, [string[]]@($missing | ForEach-Object { "$indent${_}: $(Format-Value $value[$_])" }))
        $missing | ForEach-Object { "$name.$_" }
    }
    Set-Content $Path $lines
}

# --- The files that are there ----------------------------------------------------------------------------------------
$environmentFiles = foreach ($file in Get-ChildItem (Join-Path $root 'environments/*.yaml'), (Join-Path $root 'environments/sandboxes/*.yaml') -ErrorAction Ignore) {
    if ($file.Name -eq '_tenant.yaml') { continue }
    $data = Get-Content $file -Raw | ConvertFrom-Yaml
    [pscustomobject]@{
        Name = $file.BaseName; Path = $file.FullName; Domain = $data['domain']; EnvironmentId = $data['environmentId']
        Relative = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
    }
}
$groupKeys = @{}
foreach ($file in Get-ChildItem (Join-Path $root 'configuration/environment-groups.yaml'), (Join-Path $root 'configuration/environment-groups/*.yaml') -ErrorAction Ignore) {
    foreach ($group in (Get-Content $file -Raw | ConvertFrom-Yaml)['groups']) { $groupKeys[$group['displayName']] = $group['key'] }
}

# --- Read the tenant -------------------------------------------------------------------------------------------------
$groups = @(Read-List "${groupsUri}?api-version=2021-04-01" $powerApps | Sort-Object displayName, id)
$environments = @(Read-List "${environmentsUri}?api-version=2023-06-01" $powerApps | Sort-Object { $_.properties.displayName }, name)
Write-Host "Found $($environments.Count) environment(s) and $($groups.Count) environment group(s)."

# The sign-in of the task is only good for new tokens during the first minutes, so all of them come first.
foreach ($resource in @($powerPlatform) + @($environments.properties.linkedEnvironmentMetadata.instanceUrl)) {
    if (-not $resource) { continue }
    try { $null = Get-Header $resource.TrimEnd('/') } catch { Write-Host "  ! No token for ${resource}: $($_.Exception.Message)" }
}

# Everything is read before the first file changes. The overview is new every time, so what is gone also disappears there.
$notReadAnywhere = [System.Collections.Generic.List[string]]::new()
$overviews = [ordered]@{}
# Groups that decide about Bing and moving data for their environments, or whose rules are unknown.
$groupsWithAiRule = @()
$taken = @($groupKeys.Values)
foreach ($group in $groups) {
    Write-Host "Environment group $($group.displayName)"
    $notRead = [System.Collections.Generic.List[string]]::new()
    $rules = [ordered]@{}
    Read-Part 'rules' $notRead {
        foreach ($parameter in (Read-List "$powerPlatform/governance/environmentGroups/$($group.id)/ruleSets?api-version=2024-10-01" $powerPlatform).parameters) {
            $name = $parameter.resourceType -in $null, 'NotSpecified' ? $parameter.type : "$($parameter.type) ($($parameter.resourceType))"
            $values = [ordered]@{}
            foreach ($value in $parameter.value) { $values[$value.id] = $value.value }
            $rules[$name] = $values
        }
    }
    Read-Part 'rule-based policies' $notRead {
        $policies = "$powerPlatform/governance/ruleBasedPolicies"
        foreach ($assignment in Read-List "$policies/environmentGroups/$($group.id)/assignments?includeRuleSetCounts=true&api-version=2024-10-01" $powerPlatform) {
            foreach ($rule in (Read-Api "$policies/$($assignment.policyId)?api-version=2024-10-01" $powerPlatform).ruleSets) { $rules[$rule.id] = $rule.inputs }
        }
    }
    if ($notRead.Count -or $rules.Contains('GenerativeAISettings')) { $groupsWithAiRule += $group.id }

    $key = $groupKeys[$group.displayName]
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
}

$toAdd = [ordered]@{}
$taken = @($environmentFiles.Name)
foreach ($listed in $environments) {
    Write-Host "Environment $($listed.properties.displayName)"
    $notRead = [System.Collections.Generic.List[string]]::new()
    # The list leaves out some settings.
    $details = Read-Part 'details' $notRead {
        Read-Api "$environmentsUri/$($listed.name)?`$expand=properties/billingPolicy,properties/copilotPolicies&api-version=2023-06-01" $powerApps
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
        $response = Read-Api "$powerPlatform/environmentmanagement/environments/$($environment.name)/settings?api-version=2024-10-01" $powerPlatform
        $other.powerPlatform = Select-Setting ($response.objectResult | Select-Object -First 1) -Except 'id', 'tenantId'
    }
    if ($dataverse.instanceUrl) {
        Read-Part 'settings in Dataverse' $notRead {
            $url = $dataverse.instanceUrl.TrimEnd('/')
            $organization = (Read-Api "$url/api/data/v9.2/organizations" $url).value | Select-Object -First 1
            $settingList = @{}
            foreach ($setting in (Read-Api "$url/api/data/v9.2/RetrieveSettingList()" $url).SettingDetailCollection) { $settingList[$setting.Name] = $setting.Value }
            $supported = Select-OrganizationSetting $organization $settingList $isManaged
            if ($supported.Count) { $settings.organizationSettings = $supported }
            $other.dataverse = Select-Setting $organization -Except @($supported.Keys)
            $other.dataverseSettingList = Select-Setting ([pscustomobject]$settingList) -Except @($supported.Keys)
        }
    }

    $file = $environmentFiles | Where-Object { $_.EnvironmentId -eq $environment.name -or $dataverse.domainName -and $_.Domain -eq $dataverse.domainName } |
        Select-Object -First 1
    $name = $file.Name ?? (ConvertTo-FileName $properties.displayName $environment.name $taken)
    $taken += $name
    $overview = [ordered]@{
        displayName      = $properties.displayName
        description      = $properties.description
        file             = $file.Relative
        environmentId    = $environment.name
        type             = $properties.environmentSku
        region           = $environment.location
        domain           = $dataverse.domainName
        language         = $dataverse.baseLanguage
        securityGroup    = $dataverse.securityGroupId
        environmentGroup = $group ? ($groupKeys[$group.displayName] ?? $group.displayName) : $null
    }
    foreach ($setting in $settings.Keys) { $overview[$setting] = $settings[$setting] }
    foreach ($part in @($other.Keys)) { if (-not $other[$part].Count) { $other.Remove($part) } }
    $overview.otherSettings = $other
    $overview.notRead = $notRead
    $overviews["inventory/environments/$name.yaml"] = $overview
    $notRead | ForEach-Object { $notReadAnywhere.Add("$($properties.displayName): $_") }

    if ($file) {
        # A rule of the group locks these two for its environments, so they cannot be in the file of one environment.
        if ($settings.generativeAi -and $group.id -in $groupsWithAiRule) {
            $settings.generativeAi = [ordered]@{}
            foreach ($name in $generativeAi.Keys) {
                if ($name -notin 'moveDataAcrossRegions', 'bingSearch') { $settings.generativeAi[$name] = $generativeAi[$name] }
            }
        }
        $toAdd[$file.Path] = $settings
    }
}

# --- Write the files and open the pull request -----------------------------------------------------------------------
$inventory = Join-Path $root 'inventory'
if (Test-Path $inventory) { Remove-Item $inventory -Recurse }
foreach ($path in $overviews.Keys) { Write-Overview $path $overviews[$path] }

$added = [ordered]@{}
if ($AddToFiles) {
    foreach ($path in $toAdd.Keys) {
        $names = @(Add-Setting $path $toAdd[$path])
        if ($names) { $added[[System.IO.Path]::GetRelativePath($root, $path).Replace('\', '/')] = $names }
    }
    if ($added.Count) { & (Join-Path $PSScriptRoot '../validation/Test-Configuration.ps1') -ConfigurationRoot $root }
}

git -C $root add --all
if (-not (git -C $root status --porcelain)) {
    Write-Host 'The settings are the same as in the repository, so there is no pull request.'
    return
}

$description = @(
    "The settings of $($environments.Count) environment(s) and $($groups.Count) environment group(s), as they are in the tenant now."
    ''
    '`inventory/` is an overview. A change there does not reach the tenant.'
    if ($added.Count) {
        ''
        'These files now also contain the current settings, so Terraform manages them after the merge:'
        ''
        $added.Keys | Select-Object -First 20 | ForEach-Object { "- ``$_``: $($added[$_].Count) setting(s)" }
        if ($added.Count -gt 20) { "- and $($added.Count - 20) more" }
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
$pullRequest = @{
    ConfigurationRoot = $root
    Branch            = "export-settings/$env:BUILD_BUILDID"
    Title             = 'Save the current settings of the tenant'
    Description       = $description
}
& (Join-Path $PSScriptRoot 'New-PullRequest.ps1') @pullRequest
