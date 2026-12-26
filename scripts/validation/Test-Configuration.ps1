#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Checks a client's settings offline: against the JSON schemas, against each other and against the compliance rules.
.DESCRIPTION
    Prints one line per finding. Problems (x) make the script throw, so a pipeline step fails. Warnings (!) do not.
    docs/compliance-rules.md describes the rules GAC001 to GAC010. Nothing is sent to a tenant.
.PARAMETER ConfigurationRoot
    Folder that contains environments/, configuration/, policies/, dlp/ and solutions/. Defaults to the client template.
.PARAMETER AsOf
    Date used to decide whether something has expired. Defaults to today (UTC), like the Terraform code.
.EXAMPLE
    ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot ../contoso-governance
#>
[CmdletBinding()]
param(
    [string] $ConfigurationRoot = (Join-Path $PSScriptRoot '../../client-template'),
    [datetime] $AsOf = [datetime]::UtcNow.Date
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $ConfigurationRoot).Path
$schemas = (Resolve-Path (Join-Path $PSScriptRoot '../../configuration/schemas')).Path
$problems = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()

# https://learn.microsoft.com/power-platform/admin/dlp-connector-classification#list-of-connectors-that-you-cant-block
$unblockableConnectors = @(
    'shared_approvals', 'shared_commondataservice', 'shared_commondataserviceforapps', 'shared_conversionservice'
    'shared_excelonlinebusiness', 'shared_flowpush', 'shared_kaizala', 'shared_office365', 'shared_office365groups'
    'shared_office365groupsmail', 'shared_office365users', 'shared_onedriveforbusiness', 'shared_onenote'
    'shared_planner', 'shared_powerappsnotification', 'shared_powerappsnotificationv2', 'shared_powerbi'
    'shared_powervirtualagents', 'shared_sharepointonline', 'shared_shifts', 'shared_skypeforbiz', 'shared_teams'
    'shared_todo', 'shared_yammer'
)
$makerRoles = 'Environment Maker', 'System Customizer', 'Bot Author'
# https://learn.microsoft.com/power-platform/admin/managed-environment-overview
$managedEnvironmentSettings = 'ipbased|firewall|^allowapplicationuseraccess$|^allowmicrosofttrustedservicetags$|^reverseproxyipaddresses$'
$deployedStages = 'test', 'acc', 'prod'

function Test-Schema {
    param($Data, [string] $Schema, [string] $Name)

    $schemaErrors = @()
    $json = ConvertTo-Json $Data -Depth 20
    $valid = Test-Json -Json $json -SchemaFile (Join-Path $schemas $Schema) -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    foreach ($schemaError in $schemaErrors) { $problems.Add("${Name}: $($schemaError.Exception.Message)") }
    $valid
}

# Reads the YAML and JSON files that match a path and returns the valid ones by file name without extension, or by folder
# name for solution.yaml.
# Sets $script:unreadable when a file is left out, because later checks could then draw wrong conclusions.
function Read-Configuration {
    param([string] $Path, [string] $Schema)

    $result = [ordered]@{}
    foreach ($file in Get-ChildItem (Join-Path $root $Path) -File -ErrorAction Ignore) {
        if ($file.Name -eq '_tenant.yaml' -and $Schema -ne 'tenant.schema.json') { continue }
        $name = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
        try {
            $data = Get-Content $file -Raw | ConvertFrom-Yaml -Ordered
        } catch {
            $problems.Add("${name}: not valid $($file.Extension -eq '.json' ? 'JSON' : 'YAML'). $($_.Exception.InnerException?.Message ?? $_.Exception.Message)")
            $script:unreadable = $true
            continue
        }
        $key = $Schema -eq 'solution.schema.json' ? $file.Directory.Name : $file.BaseName
        if (Test-Schema $data $Schema $name) { $result[$key] = $data } else { $script:unreadable = $true }
    }
    $result
}

# Reads a list that is in one file, in a folder with the same name, or in both.
function Read-List {
    param([string] $Path, [string] $Schema, [string] $Property)

    foreach ($pattern in "$Path.yaml", "$Path/*.yaml") { (Read-Configuration $pattern $Schema).Values.$Property }
}

function Add-DuplicateProblem {
    param([object[]] $Values, [string] $Message)

    $Values | Where-Object { $_ } | Group-Object | Where-Object Count -GT 1 | ForEach-Object { $problems.Add($Message -f $_.Name) }
}

# --- Read everything -------------------------------------------------------------------------------------------------
$unreadable = $false
$tenant = (Read-Configuration 'environments/_tenant.yaml' 'tenant.schema.json')['_tenant']
$environments = Read-Configuration 'environments/*.yaml' 'environment.schema.json'
$sandboxes = Read-Configuration 'environments/sandboxes/*.yaml' 'environment.schema.json'
$environmentGroups = @(Read-List 'configuration/environment-groups' 'environment-groups.schema.json' 'groups')
$profiles = Read-Configuration 'policies/managed-environment/*.yaml' 'managed-environment.schema.json'
$connectorPolicies = Read-Configuration 'policies/advanced-connector-policies/*.yaml' 'acp.schema.json'
$tenantSettings = (Read-Configuration 'configuration/tenant-settings.yaml' 'tenant-settings.schema.json')['tenant-settings']
$securityGroups = @(Read-List 'configuration/security/groups' 'security-groups.schema.json' 'groups')
$roleAssignments = @(Read-List 'configuration/security/role-assignments' 'role-assignments.schema.json' 'assignments')
$applicationUsers = @(Read-List 'configuration/security/app-users' 'app-users.schema.json' 'applicationUsers')
$connectorSets = Read-Configuration 'dlp/connector-groups/*.yaml' 'connector-group.schema.json'
$policies = Read-Configuration 'dlp/policies/*.yaml' 'dlp-policy.schema.json'
$exceptions = Read-Configuration 'dlp/exceptions/*.yaml' 'dlp-exception.schema.json'
$ruleChanges = @((Read-Configuration 'policies/compliance/rules.yaml' 'compliance-rules.schema.json').Values.rules)
$null = Read-Configuration 'configuration/blueprint.yaml' 'blueprint.schema.json'
$solutions = Read-Configuration 'solutions/*/solution.yaml' 'solution.schema.json'

if (-not (Test-Path (Join-Path $root 'environments/_tenant.yaml'))) { $problems.Add('environments/_tenant.yaml: file is missing.') }
foreach ($name in $sandboxes.Keys) {
    if ($environments.Contains($name)) { $problems.Add("environments/sandboxes/$name.yaml: environments/$name.yaml has the same name.") }
    $environments[$name] = $sandboxes[$name]
}
if (-not $environments.Count -and -not $unreadable) { $problems.Add('environments/: no environment files found.') }

# --- Compliance rules ------------------------------------------------------------------------------------------------
$severities = @{
    GAC001 = 'error'; GAC002 = 'error'; GAC003 = 'error'; GAC004 = 'error'; GAC005 = 'error'; GAC008 = 'error'; GAC010 = 'warning'
}
foreach ($change in $ruleChanges | Where-Object { $_ }) {
    if ($severities.ContainsKey($change.id)) { $severities[$change.id] = $change.severity }
    else { $problems.Add("policies/compliance/rules.yaml: rule '$($change.id)' does not exist.") }
}

function Add-RuleFinding {
    param([string] $Rule, [string] $Message)

    switch ($severities[$Rule]) {
        'error' { $problems.Add("$Rule $Message") }
        'warning' { $warnings.Add("$Rule $Message") }
    }
}

# --- Groups ----------------------------------------------------------------------------------------------------------
Add-DuplicateProblem $environmentGroups.key "configuration/environment-groups: key '{0}' is used more than once."
Add-DuplicateProblem $securityGroups.key "configuration/security/groups: key '{0}' is used more than once."
$groupProfiles = @{}
foreach ($group in $environmentGroups | Where-Object { $_ }) {
    $file = "configuration/environment-groups: group '$($group.key)'"
    $settings = $profiles[$group.managedEnvironment.profile]
    if (-not $settings) {
        $problems.Add("$file uses profile '$($group.managedEnvironment.profile)', which has no file in policies/managed-environment/.")
        continue
    }
    $merged = [ordered]@{}
    foreach ($source in $settings, $group.managedEnvironment.overrides) {
        foreach ($key in $source.Keys) { $merged[$key] = $source[$key] }
    }
    if (Test-Schema $merged 'managed-environment.schema.json' "$file with overrides") { $groupProfiles[$group.key] = $merged }
}

# --- Environments ----------------------------------------------------------------------------------------------------
foreach ($name in $environments.Keys) {
    $environment = $environments[$name]
    $file = $sandboxes.Contains($name) ? "environments/sandboxes/$name.yaml" : "environments/$name.yaml"

    if ($tenant) {
        $region = $environment.region ?? $tenant.tenant.defaultRegion
        if ($region -notin $tenant.tenant.allowedRegions) { $problems.Add("${file}: region '$region' is not in allowedRegions.") }
        if ($tenant.naming.environmentDisplayName -and $environment.displayName -cnotmatch $tenant.naming.environmentDisplayName) {
            Add-RuleFinding GAC001 "${file}: displayName '$($environment.displayName)' does not match the naming rule."
        }
        if ($tenant.naming.environmentDomain -and $environment.domain -cnotmatch $tenant.naming.environmentDomain) {
            Add-RuleFinding GAC001 "${file}: domain '$($environment.domain)' does not match the naming rule."
        }
    }
    if ($environment.environmentGroup -and $environment.environmentGroup -notin $environmentGroups.key) {
        $problems.Add("${file}: environmentGroup '$($environment.environmentGroup)' is not in configuration/environment-groups.")
    }
    if ($environment.securityGroup -like '@group:*' -and ($environment.securityGroup -replace '^@group:') -notin $securityGroups.key) {
        $problems.Add("${file}: securityGroup '$($environment.securityGroup)' is not in configuration/security/groups.")
    }
    if (-not $environment.securityGroup -and $environment.type -ne 'Developer') {
        Add-RuleFinding GAC010 "${file}: no securityGroup, so everyone in the tenant with a licence can open the environment."
    }
    if ($environment.stage -eq 'prod' -and $environment.type -ne 'Production') {
        $problems.Add("${file}: stage prod needs type Production, because Terraform only protects that type against deletion.")
    }
    if ($environment.stage -in $deployedStages -and -not $environment.environmentGroup) {
        Add-RuleFinding GAC002 "${file}: a $($environment.stage) environment must be a Managed Environment, so it needs an environmentGroup."
    }
    $group = $environmentGroups | Where-Object { $environment.environmentGroup -and $_.key -eq $environment.environmentGroup } | Select-Object -First 1
    # A group locks its rules for its environments. The names are the same, apart from capitals.
    $lockedByGroup = @{}
    foreach ($values in @($group.otherRules.Values) + $group.generativeAi | Where-Object { $_ }) {
        foreach ($key in $values.Keys) { $lockedByGroup[$key] = $values[$key] }
    }
    foreach ($section in 'generativeAi', 'organizationSettings') {
        foreach ($setting in $environment.$section.Keys | Where-Object { $_ -and $lockedByGroup.ContainsKey($_) }) {
            $message = "${file}: $section.$setting belongs to environment group '$($group.key)', which sets it for all its environments."
            if ("$($environment.$section[$setting])" -eq "$($lockedByGroup[$setting])") { $warnings.Add("$message Remove it here.") }
            else { $problems.Add("$message The values are different.") }
        }
    }
    if (-not $environment.environmentGroup -and ($environment.organizationSettings.Keys -match $managedEnvironmentSettings)) {
        $warnings.Add("${file}: the settings for the IP firewall and cookies only work in a Managed Environment, and there is no environmentGroup.")
    }
    $groupProfile = $groupProfiles["$($environment.environmentGroup)"]
    if ($environment.stage -eq 'prod' -and $groupProfile -and $groupProfile.solutionCheckerMode -ne 'block') {
        Add-RuleFinding GAC008 "${file}: the solution checker of its group must be on block."
    }
    if ($sandboxes.Contains($name) -and -not $environment.lifecycle.expiresOn) {
        $problems.Add("${file}: a sandbox needs lifecycle.expiresOn.")
    }
    if ($environment.lifecycle.expiresOn -and [datetime]$environment.lifecycle.expiresOn -lt $AsOf) {
        $warnings.Add("${file}: expired on $($environment.lifecycle.expiresOn). Remove the file to delete the environment, or extend the date.")
    }
}
Add-DuplicateProblem $environments.Values.displayName "environments/: displayName '{0}' is used by more than one environment."
Add-DuplicateProblem $environments.Values.domain "environments/: domain '{0}' is used by more than one environment."
Add-DuplicateProblem $environments.Values.environmentId "environments/: environmentId '{0}' is used by more than one environment."
# Somebody who had more of them before November 2026 keeps them. Those have an environmentId.
Add-DuplicateProblem ($environments.Values | Where-Object { $_.type -eq 'Developer' -and -not $_.environmentId } | ForEach-Object { $_.lifecycle.owner }) `
    "environments/: '{0}' owns more than one developer environment. Microsoft allows one for each person."

# --- Access ----------------------------------------------------------------------------------------------------------
$file = 'configuration/security/role-assignments'
foreach ($assignment in $roleAssignments | Where-Object { $_ }) {
    if (-not $environments.Contains($assignment.environment)) {
        $problems.Add("${file}: environment '$($assignment.environment)' has no file in environments/.")
    } elseif ($environments[$assignment.environment].stage -in $deployedStages) {
        foreach ($role in $assignment.roles | Where-Object { $_ -in $makerRoles }) {
            Add-RuleFinding GAC003 "${file}: maker role '$role' is not allowed in '$($assignment.environment)'."
        }
    }
    if (($assignment.group -replace '^@group:') -notin $securityGroups.key) {
        $problems.Add("${file}: group '$($assignment.group)' is not in configuration/security/groups.")
    }
}
Add-DuplicateProblem ($roleAssignments | Where-Object { $_ } | ForEach-Object { "$($_.environment) and $($_.group)" }) "${file}: there is more than one entry for {0}."

$file = 'configuration/security/app-users'
foreach ($user in $applicationUsers | Where-Object { $_ }) {
    foreach ($environment in $user.environments | Where-Object { -not $environments.Contains($_) }) {
        $problems.Add("${file}: environment '$environment' of '$($user.name)' has no file in environments/.")
    }
}
Add-DuplicateProblem $applicationUsers.name "${file}: name '{0}' is used more than once."
Add-DuplicateProblem $applicationUsers.applicationId "${file}: applicationId '{0}' is used more than once."

# --- Connector policies ----------------------------------------------------------------------------------------------
Add-DuplicateProblem $connectorPolicies.Values.environmentGroup "policies/advanced-connector-policies/: group '{0}' has more than one policy."
foreach ($name in $connectorPolicies.Keys) {
    if ($connectorPolicies[$name].environmentGroup -notin $environmentGroups.key) {
        $problems.Add("policies/advanced-connector-policies/$name.yaml: environmentGroup '$($connectorPolicies[$name].environmentGroup)' is not in configuration/environment-groups.")
    }
    Add-DuplicateProblem $connectorPolicies[$name].allowedConnectors.connector "policies/advanced-connector-policies/$name.yaml: connector '{0}' is listed more than once."
}

$maxExceptionDays = $tenant.dlp.maxExceptionDays ?? 180
foreach ($name in $exceptions.Keys) {
    $exception = $exceptions[$name]
    $file = "dlp/exceptions/$name.yaml"
    if (-not $policies.Contains($exception.policy)) { $problems.Add("${file}: policy '$($exception.policy)' has no file in dlp/policies/.") }
    elseif ($policies[$exception.policy].baseline) { Add-RuleFinding GAC005 "${file}: a baseline policy cannot have exceptions." }
    $expires = [datetime]$exception.expires
    if ($expires -lt $AsOf) { $warnings.Add("${file}: expired on $($exception.expires), so it no longer applies. Remove the file.") }
    elseif ($expires -gt $AsOf.AddDays($maxExceptionDays)) { Add-RuleFinding GAC005 "${file}: lasts longer than $maxExceptionDays days." }
}
Add-DuplicateProblem $exceptions.Values.id "dlp/exceptions/: id '{0}' is used more than once."
Add-DuplicateProblem ($exceptions.Values | Where-Object { [datetime]$_.expires -ge $AsOf } | ForEach-Object { "$($_.connector) in policy $($_.policy)" }) 'dlp/exceptions/: there is more than one active exception for {0}.'

foreach ($name in $policies.Keys) {
    $policy = $policies[$name]
    $file = "dlp/policies/$name.yaml"
    if ($tenant.naming.dlpPolicy -and $policy.name -cnotmatch $tenant.naming.dlpPolicy) {
        Add-RuleFinding GAC001 "${file}: name '$($policy.name)' does not match the naming rule."
    }
    foreach ($environment in $policy.scope.environments | Where-Object { $_ -and -not $environments.Contains($_) }) {
        $problems.Add("${file}: environment '$environment' has no file in environments/.")
    }
    foreach ($group in $policy.scope.environmentGroups | Where-Object { $_ -and $_ -notin $environmentGroups.key }) {
        $problems.Add("${file}: environment group '$group' is not in configuration/environment-groups.")
    }

    $listed = foreach ($group in 'business', 'nonBusiness', 'blocked') {
        $connectors = foreach ($item in $policy.connectorGroups[$group]) {
            if ($item -notlike '@set:*') { $item; continue }
            $set = $item -replace '^@set:'
            if ($connectorSets.Contains($set)) { $connectorSets[$set].connectors } else { $problems.Add("${file}: '$item' has no file in dlp/connector-groups/.") }
        }
        $connectors | Sort-Object -Unique | ForEach-Object { [pscustomobject]@{ Name = $_; Group = $group } }
    }
    Add-DuplicateProblem $listed.Name "${file}: connector '{0}' is in more than one group."
    foreach ($connector in $listed | Where-Object { $_.Group -eq 'blocked' -and $_.Name -in $unblockableConnectors }) {
        $problems.Add("${file}: connector '$($connector.Name)' cannot be blocked by a DLP policy. Use an advanced connector policy.")
    }
    $usable = @($listed | Where-Object Group -NE 'blocked' | ForEach-Object Name) + @($exceptions.Values | Where-Object { $_.policy -eq $name } | ForEach-Object connector)
    foreach ($connector in $policy.connectorRules.Keys | Where-Object { $_ -and $_ -notin $usable }) {
        $problems.Add("${file}: connectorRules for '$connector' have no effect, because it is not in the business or nonBusiness group.")
    }

    $patterns = @($policy.customConnectorPatterns)
    if (@($patterns.pattern).IndexOf('*') -ne $patterns.Count - 1) {
        $problems.Add("${file}: the last customConnectorPatterns entry must be '*', and only the last.")
    }
    if (@($patterns.classification | Select-Object -SkipLast 1) -contains 'ignore') {
        $problems.Add("${file}: ignore is only possible for the last customConnectorPatterns entry.")
    }
    if ($policy.baseline -and $policy.scope.type -ne 'AllEnvironments') { Add-RuleFinding GAC004 "${file}: a baseline policy must apply to AllEnvironments." }
    if ($policy.baseline -and $policy.defaultClassification -ne 'blocked') { Add-RuleFinding GAC004 "${file}: a baseline policy must block connectors that are not listed." }
}

# --- Solutions -------------------------------------------------------------------------------------------------------
foreach ($name in $solutions.Keys) {
    $file = "solutions/$name/solution.yaml"
    $manifest = Join-Path $root "solutions/$name/src/Other/Solution.xml"
    if (-not (Test-Path $manifest)) { $problems.Add("${file}: there is no solution in src/. Run the export-solutions pipeline.") }
    else {
        $uniqueName = ([xml](Get-Content $manifest -Raw)).ImportExportXml.SolutionManifest.UniqueName
        if ($uniqueName -cne $name) { $problems.Add("${file}: the folder must have the unique name of the solution, '$uniqueName'.") }
    }
    foreach ($dependency in $solutions[$name].dependsOn | Where-Object { $_ -and $_ -cnotin $solutions.Keys }) {
        $problems.Add("${file}: dependsOn '$dependency' has no folder in solutions/.")
    }
    foreach ($stage in $solutions[$name].environments.Keys) {
        $target = $solutions[$name].environments[$stage]
        if (-not $environments.Contains($target)) { $problems.Add("${file}: environment '$target' has no file in environments/."); continue }
        if ($environments[$target].stage -notin ($stage -eq 'dev' ? @('dev', 'sandbox') : $stage)) {
            $problems.Add("${file}: '$target' cannot be the $stage environment, because its stage is $($environments[$target].stage).")
        }
        if ($stage -eq 'dev') { continue }
        $settingsFile = "solutions/$name/settings/$target.json"
        if (-not (Test-Path (Join-Path $root $settingsFile))) { $warnings.Add("${settingsFile}: file is missing. Run the export-solutions pipeline to add it."); continue }
        $settings = (Read-Configuration $settingsFile 'solution-settings.schema.json')[$target]
        foreach ($variable in $settings.EnvironmentVariables | Where-Object { $_ -and -not $_.Value -and -not $_.DefaultValue }) {
            $warnings.Add("${settingsFile}: environment variable $($variable.SchemaName) has no value.")
        }
        foreach ($reference in $settings.ConnectionReferences | Where-Object { $_ -and -not $_.ConnectionId }) {
            $warnings.Add("${settingsFile}: connection reference $($reference.LogicalName) has no ConnectionId.")
        }
    }
}

# Skipped when a file could not be used, because the answer would be a guess.
if (-not $unreadable) {
    if (-not ($policies.Values | Where-Object { $_.baseline })) { Add-RuleFinding GAC004 'dlp/policies/: no policy has baseline: true.' }
    $covered = foreach ($name in $policies.Keys) {
        $scope = $policies[$name].scope
        $inScope = $environments.Keys | Where-Object {
            $group = $environments[$_].environmentGroup
            $listed = $_ -in $scope.environments -or ($group -and $group -in $scope.environmentGroups)
            $scope.type -eq 'AllEnvironments' -or ($scope.type -eq 'OnlyEnvironments') -eq $listed
        }
        if ($scope.type -eq 'OnlyEnvironments' -and -not $inScope) { $problems.Add("dlp/policies/$name.yaml: the policy applies to no environment.") }
        $inScope
    }
    foreach ($name in $environments.Keys) {
        if ($name -notin $covered) { $problems.Add("environments/$($sandboxes.Contains($name) ? 'sandboxes/' : '')$name.yaml: no DLP policy applies to this environment.") }
    }
}

# --- Result ----------------------------------------------------------------------------------------------------------
foreach ($setting in $tenantSettings.manualSettings) {
    Write-Host "  - Check by hand: $($setting.description) ($($setting.portal), $($setting.owner))"
}
$warnings | ForEach-Object { Write-Host "  ! $_" }
$problems | ForEach-Object { Write-Host "  x $_" }
if ($problems.Count) { throw "Configuration check failed with $($problems.Count) problem(s)." }
Write-Host "Configuration check passed: $($environments.Count) environment(s), $($policies.Count) DLP policy file(s), $($solutions.Count) solution(s), $($warnings.Count) warning(s)."
