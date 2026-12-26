#Requires -Version 7.6
<#
.SYNOPSIS
    Plans or applies the rules of environment groups that Terraform cannot manage.
.DESCRIPTION
    Runs inside an AzureCLI@2 task, after Invoke-Terraform.ps1 with the same command. Reads otherRules from the files of the
    environment groups and compares them with the tenant. Rules and settings that are not in the files stay as they are.
    Refuses a rule that Terraform manages.

    Plan writes these files to PlanDirectory when something differs, and sets the output variable hasChanges:
      group-rules.json  the changes that Apply carries out
      group-rules.md    the same changes as readable text, for the approver and as evidence
    Apply stops when a value in the tenant is no longer what the plan showed. It adds to the folder evidence:
      group-rules.log   what it changed
.PARAMETER ConfigurationRoot
    Folder of the client repository that contains configuration/.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Plan', 'Apply')] [string] $Command,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $PlanDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'PowerPlatformApi.ps1')
$planFile = Join-Path $PlanDirectory 'group-rules.json'
# The types of the rules in a rule set, without the ones that Terraform manages.
$ruleSetTypes = 'Sharing', 'Copilot', 'CopilotAuth', 'FlowAutomationRestrictions'

function Test-RuleSetRule {
    param([string] $Rule)

    ($Rule -replace ' \(\w+\)$') -in $ruleSetTypes
}

# Returns the same text for the same value, whatever the order of the names in it.
function Format-RuleValue {
    param($Value)

    if ($Value -is [System.Management.Automation.PSCustomObject]) { $Value = ConvertTo-Json $Value -Depth 20 | ConvertFrom-Json -AsHashtable }
    if ($Value -is [System.Collections.IDictionary]) {
        return "{$(@($Value.Keys | Sort-Object | ForEach-Object { "$(ConvertTo-Json $_): $(Format-RuleValue $Value[$_])" }) -join ', ')}"
    }
    if ($Value -is [System.Collections.IList]) { return "[$(@($Value | ForEach-Object { Format-RuleValue $_ }) -join ', ')]" }
    ConvertTo-Json $Value -Compress
}

# Rule sets only hold text, so there true and "true" are the same.
function Test-SameValue {
    param([string] $Rule, $Left, $Right)

    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if (Test-RuleSetRule $Rule) { return "$Left" -eq "$Right" }
    (Format-RuleValue $Left) -ceq (Format-RuleValue $Right)
}

function Get-GroupByName {
    param([object[]] $Groups, [string] $DisplayName)

    $found = @($Groups | Where-Object displayName -EQ $DisplayName)
    if ($found.Count -gt 1) { throw "The tenant has $($found.Count) environment groups called '$DisplayName'. Give them different names." }
    $found
}

if ($Command -eq 'Plan') {
    $desired = foreach ($file in Get-ChildItem (Join-Path $ConfigurationRoot 'configuration/environment-groups.yaml'), (Join-Path $ConfigurationRoot 'configuration/environment-groups/*.yaml') -ErrorAction Ignore) {
        (Get-Content $file -Raw | ConvertFrom-Yaml -Ordered)['groups'] | Where-Object { $_['otherRules'] }
    }

    foreach ($item in $desired) {
        $refused = @($item['otherRules'].Keys | Where-Object { $_ -in $terraformRules })
        if ($refused) { throw "Terraform manages $($refused -join ', '), so remove it from otherRules of '$($item['displayName'])'." }
    }

    $changes = @(
        if ($desired) {
            $groups = @(Get-EnvironmentGroup)
            foreach ($item in $desired) {
                $group = Get-GroupByName $groups $item['displayName']
                $current = $group ? (Get-RuleValue (Get-GroupRuleSet $group.id) (Get-GroupPolicy $group.id)) : @{}
                foreach ($rule in $item['otherRules'].Keys) {
                    foreach ($setting in $item['otherRules'][$rule].Keys) {
                        $now = $current[$rule] ? $current[$rule][$setting] : $null
                        $value = $item['otherRules'][$rule][$setting]
                        if (Test-SameValue $rule $now $value) { continue }
                        [ordered]@{ group = $item['displayName']; isNewGroup = -not $group; rule = $rule; setting = $setting; now = $now; value = $value }
                    }
                }
            }
        }
    )

    Write-Host "##vso[task.setvariable variable=hasChanges;isOutput=true]$($changes.Count ? 'true' : 'false')"
    if (-not $changes) {
        Write-Host $($desired ? 'The other group rules are the same as in the files.' : 'No environment group has otherRules.')
        return
    }
    $null = New-Item $PlanDirectory -ItemType Directory -Force
    ConvertTo-Json $changes -Depth 20 | Set-Content $planFile
    $summary = Join-Path $PlanDirectory 'group-rules.md'
    @(
        '### Other group rules to change'
        ''
        '| Environment group | Rule | Setting | Now | New |'
        '|---|---|---|---|---|'
        foreach ($change in $changes) {
            $now = $null -eq $change.now ? 'not set' : (Format-RuleValue $change.now)
            $cells = $change.group, $change.rule, $change.setting, $now, (Format-RuleValue $change.value)
            "| $(($cells | ForEach-Object { $_.Replace('|', '\|') }) -join ' | ') |"
        }
    ) | Set-Content $summary
    Get-Content $summary | Write-Host
    Write-Host "##vso[task.uploadsummary]$(Resolve-Path $summary)"
    return
}

if (-not (Test-Path $planFile)) {
    Write-Host 'The plan has no other group rules to change.'
    return
}
$log = Join-Path (New-Item (Join-Path $PlanDirectory 'evidence') -ItemType Directory -Force) 'group-rules.log'
$groups = @(Get-EnvironmentGroup)
foreach ($planned in Get-Content $planFile -Raw | ConvertFrom-Json | Group-Object group) {
    $group = Get-GroupByName $groups $planned.Name
    if (-not $group) { throw "Environment group '$($planned.Name)' does not exist." }
    $ruleSet = Get-GroupRuleSet $group.id
    $policy = Get-GroupPolicy $group.id
    $current = Get-RuleValue $ruleSet $policy

    # Everything is checked before the first change.
    foreach ($change in $planned.Group) {
        $now = $current[$change.rule] ? $current[$change.rule][$change.setting] : $null
        if (-not $change.isNewGroup -and -not (Test-SameValue $change.rule $now $change.now)) {
            throw "$($change.rule), $($change.setting) of '$($planned.Name)' changed after the plan was made. Run the pipeline again for a new plan."
        }
        $isInRuleSet = Test-RuleSetRule $change.rule
        if ($isInRuleSet -and -not $ruleSet -or -not $isInRuleSet -and -not $policy) {
            throw "Environment group '$($planned.Name)' has no rules yet, although Terraform creates them. Run the pipeline again."
        }
    }

    $rules = @($planned.Group | Group-Object rule | ForEach-Object {
            $values = $current[$_.Name] ?? [ordered]@{}
            foreach ($change in $_.Group) { $values[$change.setting] = $change.value }
            [pscustomobject]@{ Name = $_.Name; Values = $values }
        })
    $saved = [ordered]@{}

    $inRuleSet = @($rules | Where-Object { Test-RuleSetRule $_.Name })
    if ($inRuleSet) {
        # This request replaces the whole rule set, so it also carries the rules that do not change.
        $parameters = @(
            $ruleSet.parameters | Where-Object { (Get-RuleName $_) -notin $inRuleSet.Name } | Select-Object type, resourceType, value
            foreach ($rule in $inRuleSet) {
                $null = $rule.Name -match '^(?<type>\w+)( \((?<resourceType>\w+)\))?$'
                @{
                    type             = $Matches['type']
                    resourceType     = $Matches['resourceType'] ?? 'NotSpecified'
                    hasStagedChanges = $true
                    value            = @($rule.Values.Keys | ForEach-Object {
                            $value = $rule.Values[$_]
                            @{ id = $_; value = $value -is [bool] ? "$value".ToLowerInvariant() : "$value" }
                        })
                }
            }
        )
        $body = @{
            id                = $ruleSet.id
            lastModified      = [datetime]::UtcNow.ToString('o')
            environmentFilter = @{ type = 'Include'; values = @(@{ id = $group.id; type = 'EnvironmentGroup' }) }
            parameters        = $parameters
        }
        $response = Invoke-Api "$governance/ruleSets/$($ruleSet.id)?api-version=2024-10-01" 'https://api.powerplatform.com' Put $body
        $saved = Get-RuleValue $response $null
    }

    $inPolicy = @($rules | Where-Object { -not (Test-RuleSetRule $_.Name) })
    if ($inPolicy) {
        # This request leaves the rules alone that are not in it.
        $body = @{
            name     = $policy.name
            ruleSets = @($inPolicy | ForEach-Object {
                    $rule = $_
                    $existing = $policy.ruleSets | Where-Object id -EQ $rule.Name
                    @{ id = $rule.Name; version = $existing.version ?? '1.0'; inputs = $rule.Values }
                })
        }
        $response = Invoke-Api "$governance/ruleBasedPolicies/$($policy.id)?api-version=2024-10-01" 'https://api.powerplatform.com' Patch $body
        $changed = Get-RuleValue $null $response
        foreach ($name in $changed.Keys) { $saved[$name] = $changed[$name] }
    }

    foreach ($change in $planned.Group) {
        "$($planned.Name): $($change.rule), $($change.setting) is now $(Format-RuleValue $change.value)" | Tee-Object $log -Append | Write-Host
        # The service can leave out a setting that it does not know, without an error.
        if ($saved[$change.rule] -and -not (Test-SameValue $change.rule $saved[$change.rule][$change.setting] $change.value)) {
            Write-Host "##vso[task.logissue type=warning]Microsoft's answer has another value for $($change.rule), $($change.setting) of '$($planned.Name)'. Check the name and the value."
        }
    }
}
