#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Checks a client's settings offline: against the JSON schemas, against each other and against the compliance rules.
.DESCRIPTION
    Business lines are first combined with the standard by Expand-BusinessLine.ps1, so the files they stand for get the same
    checks as all others. So do the settings that environments get from their environment group.

    Prints one line per finding. Problems (x) make the script throw, so a pipeline step fails. Warnings (!) do not.
    docs/compliance-rules.md describes the rules, such as GAC001. Nothing is sent to a tenant.
.PARAMETER ConfigurationRoot
    Folder of the client's repository. Defaults to the client template.
.PARAMETER Part
    Only reports the problems and warnings of one part, so that each part can have its own step in a pipeline. Every part needs
    the other files too, so the check itself stays the same. Without this parameter, the script reports everything.
      Files         the business lines and the format of every file. Sets the variable settingsAreCombined when the other parts
                    can run.
      Environments  environments, environment groups, security groups and access
      Policies      connector policies, exceptions and data policies
      Solutions     solutions and their settings
.PARAMETER AsOf
    Date used to decide whether something has expired. Defaults to today (UTC), like the Terraform code.
.EXAMPLE
    ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot ../contoso-governance
#>
[CmdletBinding()]
param(
    [string] $ConfigurationRoot = (Join-Path $PSScriptRoot '../../client-template'),
    [ValidateSet('Files', 'Environments', 'Policies', 'Solutions')] [string[]] $Part = @('Files', 'Environments', 'Policies', 'Solutions'),
    [datetime] $AsOf = [datetime]::UtcNow.Date
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../configuration/Connector.ps1')
. (Join-Path $PSScriptRoot '../configuration/OtherSetting.ps1')
. (Join-Path $PSScriptRoot '../configuration/TestSet.ps1')
$repository = (Resolve-Path $ConfigurationRoot).Path
$schemas = (Resolve-Path (Join-Path $PSScriptRoot '../../configuration/schemas')).Path
# Everything below adds to these two lists. Enter-Part replaces them, and remembers the lists of the parts to report.
$problems = $warnings = $null
$reported = [System.Collections.Generic.List[object]]::new()

function Enter-Part {
    param([string] $Name)

    $script:problems = [System.Collections.Generic.List[string]]::new()
    $script:warnings = [System.Collections.Generic.List[string]]::new()
    if ($Name -in $Part) { $reported.Add(@{ Problems = $problems; Warnings = $warnings }) }
}

$makerRoles = 'Environment Maker', 'System Customizer', 'Bot Author'
# https://learn.microsoft.com/power-platform/admin/managed-environment-overview
$managedEnvironmentSettings = 'ipbased|firewall|^allowapplicationuseraccess$|^allowmicrosofttrustedservicetags$|^reverseproxyipaddresses$'
$deployedStages = 'test', 'acc', 'prod'

# One schema refers to another file. Newer versions of PowerShell 7.6 only follow that with this parameter, which older ones lack.
$followReference = (Get-Command Test-Json).Parameters.ContainsKey('FetchExternalReference') ? @{ FetchExternalReference = $true } : @{}

function Test-Schema {
    param($Data, [string] $Schema, [string] $Name)

    $schemaErrors = @()
    $json = ConvertTo-Json $Data -Depth 20
    $valid = Test-Json -Json $json -SchemaFile (Join-Path $schemas $Schema) @followReference -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    foreach ($schemaError in $schemaErrors) { $problems.Add("${Name}: $($schemaError.Exception.Message)") }
    $valid
}

# Reads the YAML and JSON files that match a path and returns the valid ones by file name without extension, or by folder
# name for solution.yaml.
# Sets $script:unreadable when a file is left out, because later checks could then draw wrong conclusions.
function Read-Configuration {
    param([string] $Path, [string] $Schema, [string] $Folder = $root)

    $result = [ordered]@{}
    foreach ($file in Get-ChildItem (Join-Path $Folder $Path) -File -ErrorAction Ignore) {
        if ($file.Name -eq '_tenant.yaml' -and $Schema -ne 'tenant.schema.json') { continue }
        $name = [System.IO.Path]::GetRelativePath($Folder, $file.FullName).Replace('\', '/')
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

# --- Business lines --------------------------------------------------------------------------------------------------
Enter-Part 'Files'
$combined = Join-Path ([System.IO.Path]::GetTempPath()) "settings-$([guid]::NewGuid())"
try {
    $businessLines = & (Join-Path $PSScriptRoot '../configuration/Expand-BusinessLine.ps1') -ConfigurationRoot $repository -Destination $combined -PassThru 6>$null
} catch {
    Remove-Item $combined -Recurse -Force -ErrorAction Ignore
    # Without these files, the other checks would report problems that are not there.
    $lineProblems = @("$_" -split '\r?\n' | Where-Object { $_ })
    $lineProblems | ForEach-Object { Write-Host "  x $_" }
    throw "Configuration check failed with $($lineProblems.Count) problem(s) in the business lines or their standard. The other files are checked after that."
}
$root = (Resolve-Path $combined).Path
if ($env:TF_BUILD) { Write-Host '##vso[task.setvariable variable=settingsAreCombined]true' }

# --- Read everything -------------------------------------------------------------------------------------------------
$unreadable = $false
try {
    $tenant = (Read-Configuration 'environments/_tenant.yaml' 'tenant.schema.json')['_tenant']
    $environments = Read-Configuration 'environments/*.yaml' 'environment.schema.json'
    $sandboxes = Read-Configuration 'environments/sandboxes/*.yaml' 'environment.schema.json'
    $environmentGroups = @(Read-List 'configuration/environment-groups' 'environment-groups.schema.json' 'groups')
    $profiles = Read-Configuration 'policies/managed-environment/*.yaml' 'managed-environment.schema.json'
    $settingsProfiles = Read-Configuration 'policies/environment-settings/*.yaml' 'environment-settings.schema.json'
    $connectorPolicies = Read-Configuration 'policies/advanced-connector-policies/*.yaml' 'acp.schema.json'
    $exceptions = Read-Configuration 'policies/connector-exceptions/*.yaml' 'connector-exception.schema.json'
    $tenantSettings = (Read-Configuration 'configuration/tenant-settings.yaml' 'tenant-settings.schema.json')['tenant-settings']
    $securityGroups = @(Read-List 'configuration/security/groups' 'security-groups.schema.json' 'groups')
    $roleAssignments = @(Read-List 'configuration/security/role-assignments' 'role-assignments.schema.json' 'assignments')
    $applicationUsers = @(Read-List 'configuration/security/app-users' 'app-users.schema.json' 'applicationUsers')
    $connectorSets = Read-Configuration 'dlp/connector-groups/*.yaml' 'connector-group.schema.json'
    $policies = Read-Configuration 'dlp/policies/*.yaml' 'dlp-policy.schema.json'
    $ruleChanges = @((Read-Configuration 'policies/compliance/rules.yaml' 'compliance-rules.schema.json').Values.rules)
    $blueprint = (Read-Configuration 'configuration/blueprint.yaml' 'blueprint.schema.json')['blueprint']
    $hasTenant = Test-Path (Join-Path $root 'environments/_tenant.yaml')
} finally {
    Remove-Item $combined -Recurse -Force -ErrorAction Ignore
}
# Solutions are not in the combined settings, because Terraform does not use them.
$solutions = Read-Configuration 'solutions/*/solution.yaml' 'solution.schema.json' $repository

if (-not $hasTenant) { $problems.Add('environments/_tenant.yaml: file is missing.') }
foreach ($name in $sandboxes.Keys) {
    if ($environments.Contains($name)) { $problems.Add("environments/sandboxes/$name.yaml: environments/$name.yaml has the same name.") }
    $environments[$name] = $sandboxes[$name]
}
# After the last environment is removed, the pipeline still has to run to delete it.
if (-not $environments.Count -and -not $unreadable) { $warnings.Add('environments/: no environment files found. Terraform deletes every environment that it still manages.') }

# --- Compliance rules ------------------------------------------------------------------------------------------------
$severities = @{
    GAC001 = 'error'; GAC002 = 'error'; GAC003 = 'error'; GAC005 = 'error'; GAC008 = 'error'; GAC010 = 'warning'; GAC011 = 'error'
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
Enter-Part 'Environments'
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

    $overrides = $group.environmentSettings.otherSettings.overrides
    $names = @($group.environmentSettings.organizationSettings.Keys) + @($overrides.dataverse.Keys) + @($overrides.dataverseSettingList.Keys)
    foreach ($setting in $names | Where-Object { $_ -and $_ -in $group.otherRules.Values.Keys }) {
        $problems.Add("$file has $setting in both otherRules and environmentSettings. Keep the one in otherRules, because it locks the setting.")
    }
}
foreach ($overlap in $businessLines.Overlaps) {
    $message = "$($overlap.File): $($overlap.Setting) belongs to environment group '$($overlap.Group)', which sets it for all its environments."
    if ($overlap.IsSame) { $warnings.Add("$message Remove it here.") } else { $problems.Add("$message The values are different.") }
}

# --- Profiles with other settings ------------------------------------------------------------------------------------
function Add-OtherSettingProblem {
    param([System.Collections.IDictionary] $Settings, [string] $Place)

    foreach ($part in 'dataverse', 'dataverseSettingList') {
        foreach ($setting in $Settings.$part.Keys) {
            $problem = Get-OtherSettingProblem $setting
            if ($problem) { $problems.Add("${Place}: $problem") }
        }
    }
}
foreach ($name in $settingsProfiles.Keys) { Add-OtherSettingProblem $settingsProfiles[$name] "policies/environment-settings/$name.yaml" }

# --- Environments ----------------------------------------------------------------------------------------------------
foreach ($name in $environments.Keys) {
    $environment = $environments[$name]
    $file = $sandboxes.Contains($name) ? "environments/sandboxes/$name.yaml" : "environments/$name.yaml"

    if (-not $environment.displayName) { $problems.Add("${file}: displayName is missing, and its environment group does not set it either.") }
    # Terraform only looks up the owner of a developer environment. Any other placeholder would end up in the name.
    if (($environment.type -eq 'Developer' ? "$($environment.displayName)".Replace('{ownerDisplayName}', '') : $environment.displayName) -match '\{\w*\}') {
        $problems.Add("${file}: displayName '$($environment.displayName)' cannot have $($Matches[0]). Only {ownerDisplayName} is possible, for a developer environment.")
    }
    if ($tenant) {
        $region = $environment.region ?? $tenant.tenant.defaultRegion
        if ($region -notin $tenant.tenant.allowedRegions) { $problems.Add("${file}: region '$region' is not in allowedRegions.") }
        if ($tenant.naming.environmentDisplayName -and $environment.displayName -and $environment.displayName -cnotmatch $tenant.naming.environmentDisplayName) {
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
    if (-not $environment.environmentGroup) {
        Add-RuleFinding GAC002 "${file}: no environmentGroup, so the environment has no rules and no advanced connector policy."
    }
    $group = $environmentGroups | Where-Object { $environment.environmentGroup -and $_.key -eq $environment.environmentGroup } | Select-Object -First 1
    # A group locks its rules for its environments. The names are the same, apart from capitals.
    $lockedByGroup = @{}
    foreach ($values in @($group.otherRules.Values) + $group.generativeAi | Where-Object { $_ }) {
        foreach ($key in $values.Keys) { $lockedByGroup[$key] = $values[$key] }
    }
    foreach ($section in 'generativeAi', 'organizationSettings') {
        # What comes from environmentSettings of the group is not in this file. That was checked with the groups.
        foreach ($setting in $environment.$section.Keys | Where-Object { $_ -and $lockedByGroup.ContainsKey($_) -and $_ -notin $group.environmentSettings.$section.Keys }) {
            $message = "${file}: $section.$setting belongs to environment group '$($group.key)', which sets it for all its environments."
            if ("$($environment.$section[$setting])" -eq "$($lockedByGroup[$setting])") { $warnings.Add("$message Remove it here.") }
            else { $problems.Add("$message The values are different.") }
        }
    }
    # With generativeAi in the group, the settings of the environment are not used.
    if (-not $group.generativeAi -and $environment.generativeAi.flexRouting -and -not $environment.generativeAi.moveDataAcrossRegions) {
        $problems.Add("${file}: generativeAi.flexRouting only works with moveDataAcrossRegions: true in the same file.")
    }
    if ($environment.otherSettings) {
        $settingsProfile = $environment.otherSettings.profile
        if (-not $settingsProfiles.Contains($settingsProfile)) { $problems.Add("${file}: profile '$settingsProfile' of otherSettings has no file in policies/environment-settings/.") }
        $overrides = $environment.otherSettings.overrides
        Add-OtherSettingProblem $overrides "${file}: otherSettings"
        # In a profile this is no problem: the environments of another group can still use the setting.
        $groupOverrides = $group.environmentSettings.otherSettings.overrides
        $fromGroup = @($groupOverrides.dataverse.Keys) + @($groupOverrides.dataverseSettingList.Keys)
        foreach ($setting in @($overrides.dataverse.Keys) + @($overrides.dataverseSettingList.Keys) | Where-Object { $_ -and $lockedByGroup.ContainsKey($_) -and $_ -notin $fromGroup }) {
            $problems.Add("${file}: $setting in otherSettings has no effect, because environment group '$($group.key)' sets it for all its environments.")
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
Add-DuplicateProblem ($environments.Values | ForEach-Object { "$($_.displayName)".Replace('{ownerDisplayName}', "$($_.lifecycle.owner)") }) "environments/: displayName '{0}' is used by more than one environment."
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
Enter-Part 'Policies'
function Test-PolicyScope {
    param([System.Collections.IDictionary] $Policy, [string] $Environment)

    $group = $environments[$Environment].environmentGroup
    $Environment -in $Policy.scope.environments -or ($group -and $group -in $Policy.scope.environmentGroups)
}

Add-DuplicateProblem $connectorPolicies.Values.environmentGroup "policies/advanced-connector-policies/: group '{0}' has more than one policy."
foreach ($name in $connectorPolicies.Keys) {
    if ($connectorPolicies[$name].environmentGroup -notin $environmentGroups.key) {
        $problems.Add("policies/advanced-connector-policies/$name.yaml: environmentGroup '$($connectorPolicies[$name].environmentGroup)' is not in configuration/environment-groups.")
    }
    Add-DuplicateProblem $connectorPolicies[$name].allowedConnectors.connector "policies/advanced-connector-policies/$name.yaml: connector '{0}' is listed more than once."
}

$connectorsBySet = @{}
foreach ($name in $connectorSets.Keys) { $connectorsBySet["@set:$name"] = @($connectorSets[$name].connectors) }
$neverAllowed = @(Resolve-ConnectorSet $blueprint.neverAllowConnectors $connectorsBySet)
$maxExceptionDays = $tenant.connectorExceptions.maxDays ?? 180
foreach ($name in $exceptions.Keys) {
    $exception = $exceptions[$name]
    $file = "policies/connector-exceptions/$name.yaml"
    $policy = $connectorPolicies.Values | Where-Object environmentGroup -EQ $exception.environmentGroup | Select-Object -First 1
    $expires = [datetime]$exception.expires
    if (-not $policy) { $problems.Add("${file}: environment group '$($exception.environmentGroup)' has no advanced connector policy.") }
    if ($exception.connector -in $neverAllowed) { Add-RuleFinding GAC005 "${file}: connector '$($exception.connector)' is in neverAllowConnectors of configuration/blueprint.yaml, so it cannot have an exception." }
    if ($expires -lt $AsOf) { $warnings.Add("${file}: expired on $($exception.expires), so it no longer applies. Remove the file.") }
    elseif ($expires -gt $AsOf.AddDays($maxExceptionDays)) { Add-RuleFinding GAC005 "${file}: lasts longer than $maxExceptionDays days." }
    elseif ($exception.connector -in $policy.allowedConnectors.connector) { $warnings.Add("${file}: connector '$($exception.connector)' is already in the advanced connector policy, so the exception has no effect. Remove the file.") }
}
Add-DuplicateProblem $exceptions.Values.id "policies/connector-exceptions/: id '{0}' is used more than once."
Add-DuplicateProblem ($exceptions.Values | Where-Object { [datetime]$_.expires -ge $AsOf } | ForEach-Object { "$($_.connector) in group $($_.environmentGroup)" }) 'policies/connector-exceptions/: there is more than one active exception for {0}.'

foreach ($set in $blueprint.neverAllowConnectors | Where-Object { $_ -like '@set:*' -and -not $connectorSets.Contains(($_ -replace '^@set:')) }) {
    $problems.Add("configuration/blueprint.yaml: '$set' in neverAllowConnectors has no file in dlp/connector-groups/.")
}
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
        foreach ($connector in $policy.connectorGroups[$group]) { [pscustomobject]@{ Name = $connector; Group = $group } }
    }
    Add-DuplicateProblem $listed.Name "${file}: connector '{0}' is in more than one group."
    foreach ($connector in $listed | Where-Object { $_.Group -eq 'blocked' -and -not (Test-DataPolicyConnector $_.Name) }) {
        $problems.Add("${file}: connector '$($connector.Name)' does not belong under blocked. An advanced connector policy blocks every connector that it does not list.")
    }
    $usable = @($listed | Where-Object Group -NE 'blocked' | ForEach-Object Name)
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
}

# Skipped when a file could not be used, because the answer would be a guess.
if (-not $unreadable) {
    foreach ($key in $environmentGroups.key | Where-Object { $_ -and $_ -notin $connectorPolicies.Values.environmentGroup }) {
        Add-RuleFinding GAC011 "configuration/environment-groups: group '$key' has no file in policies/advanced-connector-policies/, so nothing limits the connectors in its environments."
    }
    $covered = foreach ($name in $policies.Keys) {
        $inScope = $environments.Keys | Where-Object { Test-PolicyScope $policies[$name] $_ }
        if (-not $inScope) { $problems.Add("dlp/policies/$name.yaml: the policy applies to no environment.") }
        $inScope
    }
    foreach ($name in $environments.Keys) {
        if ($name -notin $covered) { $problems.Add("environments/$($sandboxes.Contains($name) ? 'sandboxes/' : '')$name.yaml: no data policy applies to this environment.") }
    }
}

# --- Solutions -------------------------------------------------------------------------------------------------------
Enter-Part 'Solutions'
$stageOf = @{ dev = 'dev', 'sandbox'; eval = 'test' }
$evalSolutions = @(Get-EvalSolution $repository)
$evaluated = @{}
foreach ($name in $solutions.Keys) { $evaluated[$name] = $solutions[$name].environments.eval ?? $solutions[$name].environments.test }
foreach ($name in $solutions.Keys) {
    $file = "solutions/$name/solution.yaml"
    $manifest = Join-Path $repository "solutions/$name/src/Other/Solution.xml"
    if (-not (Test-Path $manifest)) { $warnings.Add("${file}: there is no solution in src/ yet. Run its export pipeline.") }
    else {
        $uniqueName = ([xml](Get-Content $manifest -Raw)).ImportExportXml.SolutionManifest.UniqueName
        if ($uniqueName -cne $name) { $problems.Add("${file}: the folder must have the unique name of the solution, '$uniqueName'.") }
    }
    $evaluate = $name -in $evalSolutions
    if ($evaluate -and $environments.Contains('eval') -and -not $solutions[$name].environments.eval) {
        $problems.Add("${file}: add 'eval: eval' to its environments. A solution with an agent goes through EVAL first, and so does a solution that it needs.")
    }
    foreach ($dependency in $solutions[$name].dependsOn | Where-Object { $_ -and $_ -cnotin $solutions.Keys }) {
        $problems.Add("${file}: dependsOn '$dependency' has no folder in solutions/.")
    }
    foreach ($test in $solutions[$name].agentTests | Where-Object { $_ }) {
        if (-not (Test-Path (Join-Path $repository "solutions/$name/src/bots/$($test.agent)"))) { $problems.Add("${file}: agentTests has agent '$($test.agent)', which is not in src/bots/.") }
        if (-not $evaluated[$name]) { $problems.Add("${file}: agentTests needs an eval or test environment, because the tests run there.") }
    }
    # Copilot Studio shows the severity of content safety as 0 to 7, but saves it as a part of 1. From 1 on, every answer passes.
    foreach ($set in Get-TestSet (Join-Path $repository "solutions/$name/src")) {
        $data = "$($set.Components[0].Folder)/data"
        if (-not (Test-Path $data)) { continue }
        foreach ($grader in (Get-Content $data -Raw | ConvertFrom-Yaml).graders | Where-Object { $_.kind -eq 'ContentSafetyGrader' -and $_.threshold -ge 1 }) {
            $problems.Add("solutions/$name/src/botcomponents/$($set.Components[0].Id)/data: threshold $($grader.threshold) for $($grader.category) lets every answer pass. Divide the severity by 7, such as 0.143 for 1.")
        }
    }
    foreach ($test in $solutions[$name].sharedTests | Where-Object { $_ }) {
        $count = @(Get-TestSet (Join-Path $repository "solutions/$name/src") | Where-Object Name -EQ $test.testSet).Count
        if ($count -ne 1) { $problems.Add("${file}: src/ has $count test sets with the name '$($test.testSet)', instead of one.") }
        # Without EVAL or TEST, an agent would go to production without the test.
        foreach ($other in $solutions.Keys | Where-Object { -not $evaluated[$_] -and ($solutions[$_].environments.acc -or $solutions[$_].environments.prod) }) {
            Get-ChildItem (Join-Path $repository "solutions/$other/src/bots") -Directory -ErrorAction Ignore | Where-Object Name -NotIn $test.exclude | ForEach-Object {
                $problems.Add("solutions/$other/solution.yaml: $($_.Name) needs an eval or test environment, because every agent has to pass '$($test.testSet)'.")
            }
        }
    }
    foreach ($stage in $solutions[$name].environments.Keys) {
        $target = $solutions[$name].environments[$stage]
        if (-not $environments.Contains($target)) { $problems.Add("${file}: environment '$target' is not in environments/ or business-lines/."); continue }
        if ($environments[$target].stage -notin ($stageOf[$stage] ?? $stage)) {
            $problems.Add("${file}: '$target' cannot be the $stage environment, because its stage is $($environments[$target].stage).")
        }
        if ($stage -eq 'eval' -and $target -eq $solutions[$name].environments.test) { $problems.Add("${file}: '$target' is also the test environment. Use a separate one for eval, or leave eval out.") }
        if ($stage -eq 'dev' -or ($stage -eq 'eval' -and -not $evaluate)) { continue }
        $settingsFile = "solutions/$name/settings/$target.json"
        if (-not (Test-Path (Join-Path $repository $settingsFile))) { $warnings.Add("${settingsFile}: file is missing. Run the export pipeline of the solution to add it."); continue }
        $settings = (Read-Configuration $settingsFile 'solution-settings.schema.json' $repository)[$target]
        foreach ($variable in $settings.EnvironmentVariables | Where-Object { $_ -and -not $_.Value -and -not $_.DefaultValue }) {
            $warnings.Add("${settingsFile}: environment variable $($variable.SchemaName) has no value.")
        }
        foreach ($reference in $settings.ConnectionReferences | Where-Object { $_ -and -not $_.ConnectionId }) {
            $warnings.Add("${settingsFile}: connection reference $($reference.LogicalName) has no ConnectionId.")
        }
    }
}

# --- Result ----------------------------------------------------------------------------------------------------------
# A file that a business line stands for is not in the repository, so say where to change it.
function Add-Source {
    param([string] $Message)

    foreach ($path in $businessLines.Files.Keys) {
        $group = $path -match '^configuration/environment-groups/(.+)\.yaml$' ? $Matches[1] : $null
        if ($Message.Contains($path) -or ($group -and $Message.Contains("group '$group'"))) {
            return "$Message (from $($businessLines.Files[$path]) and configuration/blueprint.yaml)"
        }
    }
    $Message
}

foreach ($setting in $tenantSettings.manualSettings | Where-Object { 'Environments' -in $Part }) {
    Write-Host "  - Check by hand: $($setting.description) ($($setting.portal), $($setting.owner))"
}
$warnings = @($reported | ForEach-Object { $_.Warnings })
$problems = @($reported | ForEach-Object { $_.Problems })
$warnings | ForEach-Object { Write-Host "  ! $(Add-Source $_)" }
$problems | ForEach-Object { Write-Host "  x $(Add-Source $_)" }
if ($problems.Count) { throw "Configuration check failed with $($problems.Count) problem(s)." }
$counted = "$($environments.Count) environment(s), $($policies.Count) data policy file(s), $($solutions.Count) solution(s), $($warnings.Count) warning(s)"
$lineCount = @($businessLines.Files.Values | Select-Object -Unique).Count
if ($lineCount) { $counted = "$lineCount business line(s), $counted" }
Write-Host "Configuration check passed: $counted."
