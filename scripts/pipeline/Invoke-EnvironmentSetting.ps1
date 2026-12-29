#Requires -Version 7.6
<#
.SYNOPSIS
    Plans or applies the settings of environments that Terraform leaves out or does not know.
.DESCRIPTION
    Runs inside an AzureCLI@2 task, after Invoke-Terraform.ps1 with the same command. It takes care of two kinds of settings:
      organizationSettings  Microsoft's Terraform provider sends some settings together, and the service refuses all of them
                            when a rule of the environment group locks one. Terraform then leaves them out.
      otherSettings         Dataverse settings that the provider does not support, from a profile in
                            policies/environment-settings/ and the overrides in the file of the environment
    A setting that the group locks is left to the group.

    Plan writes these files to PlanDirectory when something differs, and sets the output variable hasChanges:
      environment-settings.json  the changes that Apply carries out
      environment-settings.md    the same changes as readable text, for the approver and as evidence
    Apply stops when a value in the tenant is no longer what the plan showed. For an environment that did not exist yet, it
    only sends the settings that turn out to be different. When the service refuses a setting, the others are still set, and the
    script fails at the end with the names. It adds to the folder evidence:
      environment-settings.log   what it changed
.PARAMETER ConfigurationRoot
    Folder of the client repository that contains environments/, configuration/ and policies/.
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
. (Join-Path $PSScriptRoot '../configuration/OtherSetting.ps1')
$planFile = Join-Path $PlanDirectory 'environment-settings.json'

function Find-Environment {
    param([object[]] $Environments, [string] $Domain, [string] $EnvironmentId)

    $Environments | Where-Object { $EnvironmentId ? $_.name -eq $EnvironmentId : $_.properties.linkedEnvironmentMetadata.domainName -eq $Domain } |
        Select-Object -First 1
}

function Get-DataverseUrl {
    param($Environment)

    "$($Environment.properties.linkedEnvironmentMetadata.instanceUrl)".TrimEnd('/')
}

function Get-CurrentValue {
    param($Current, [string] $Setting, [string] $Place)

    switch ($Place) {
        'dataverseSettingList' { $Current.SettingList[$Setting] }
        default { $Current.Organization.$Setting }
    }
}

function Format-Value {
    param($Value)

    $Value -is [bool] ? "$Value".ToLowerInvariant() : "$Value"
}

# Part of the settings only holds text, so there true is "true" or "1".
function Test-SameValue {
    param($Left, $Right)

    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if ($Left -is [bool] -or $Right -is [bool]) { return ("$Left" -in 'true', '1') -eq ("$Right" -in 'true', '1') }
    "$Left" -eq "$Right"
}

function Write-DataverseSetting {
    param([string] $Url, [string] $OrganizationId, [object[]] $Changes)

    if ($Changes[0].place -eq 'dataverseSettingList') {
        foreach ($change in $Changes) { Invoke-Api "$Url/api/data/v9.2/SaveSettingValue" $Url Post @{ SettingName = $change.setting; Value = Format-Value $change.value } }
        return
    }
    $body = @{}
    foreach ($change in $Changes) { $body[$change.setting] = $change.value }
    Invoke-Api "$Url/api/data/v9.2/organizations($OrganizationId)" $Url Patch $body
}

# Returns the changes that the service accepts, and adds the others to $refused.
function Send-DataverseSetting {
    param([string] $Url, [string] $OrganizationId, [object[]] $Changes)

    try {
        $null = Write-DataverseSetting $Url $OrganizationId $Changes
        $Changes
    } catch {
        # Without access, or when the service has a problem, no setting can be set.
        $status = [int]$_.Exception.Response.StatusCode
        if ($status -notin 400..499 -or $status -in 401, 403, 429) { throw }
        if ($Changes.Count -eq 1) {
            $refused.Add("$($Changes[0].setting) ($($_.ErrorDetails.Message ?? $_.Exception.Message))")
            return
        }
        # One refused setting stops the ones that go with it.
        foreach ($change in $Changes) { Send-DataverseSetting $Url $OrganizationId $change }
    }
}

if ($Command -eq 'Plan') {
    $lockedByGroup = @{}
    foreach ($file in Get-ChildItem (Join-Path $ConfigurationRoot 'configuration/environment-groups.yaml'), (Join-Path $ConfigurationRoot 'configuration/environment-groups/*.yaml') -ErrorAction Ignore) {
        foreach ($group in (Get-Content $file -Raw | ConvertFrom-Yaml -Ordered)['groups']) {
            $lockedByGroup[$group['key']] = @($group['otherRules'].Values.Keys)
        }
    }
    $desired = foreach ($file in Get-ChildItem (Join-Path $ConfigurationRoot 'environments/*.yaml'), (Join-Path $ConfigurationRoot 'environments/sandboxes/*.yaml') -Exclude '_tenant.yaml' -ErrorAction Ignore) {
        $environment = Get-Content $file -Raw | ConvertFrom-Yaml -Ordered
        $locked = $lockedByGroup["$($environment['environmentGroup'])"]
        $settings = @(
            foreach ($names in $featureNames, $managedEnvironmentNames) {
                if (-not ($locked | Where-Object { $_ -in $names })) { continue }
                foreach ($name in $environment['organizationSettings'].Keys | Where-Object { $_ -in $names -and $_ -notin $locked }) {
                    [pscustomobject]@{ Name = $name; Value = $environment['organizationSettings'][$name]; Place = $name -in $settingListNames ? 'dataverseSettingList' : 'dataverse'; IsOther = $false }
                }
            }
            Get-OtherSetting $ConfigurationRoot $environment | Where-Object Name -NotIn $locked |
                Select-Object Name, Value, Place, @{ Name = 'IsOther'; Expression = { $true } }
        )
        if ($settings) { @{ Environment = $environment; Settings = $settings } }
    }

    $changes = @(
        if ($desired) {
            $environments = @(Get-Environment)
            foreach ($item in $desired) {
                $environment = $item.Environment
                # Only Terraform knows the name of the owner in Entra. The sign-in name also tells the environments apart.
                $displayName = $environment['displayName'].Replace('{ownerDisplayName}', "$($environment.lifecycle.owner)")
                $found = Find-Environment $environments $environment['domain'] $environment['environmentId']
                $url = Get-DataverseUrl $found
                $current = $null
                # Terraform still has to create the environment, or to give the pipeline access to it.
                if ($url) {
                    try { $current = Get-DataverseSetting $url } catch {
                        if ([int]$_.Exception.Response.StatusCode -notin 401, 403) { throw }
                        Write-Host "No access to '$displayName' yet, so the plan cannot show its current settings."
                    }
                }
                foreach ($setting in $item.Settings) {
                    $isKnown = [bool]$current
                    $now = $isKnown ? (Get-CurrentValue $current $setting.Name $setting.Place) : $null
                    if ($isKnown -and (Test-SameValue $now $setting.Value)) { continue }
                    [ordered]@{
                        environment = $displayName; domain = $environment['domain']; environmentId = $environment['environmentId']
                        setting = $setting.Name; place = $setting.Place; isOther = $setting.IsOther; isKnown = $isKnown; now = $now; value = $setting.Value
                    }
                }
            }
        }
    )

    Write-Host "##vso[task.setvariable variable=hasChanges;isOutput=true]$($changes.Count ? 'true' : 'false')"
    if (-not $changes) {
        Write-Host $($desired ? 'The settings that Terraform leaves out are the same as in the files.' : 'Terraform does not leave out any settings.')
        return
    }
    $null = New-Item $PlanDirectory -ItemType Directory -Force
    ConvertTo-Json $changes | Set-Content $planFile
    $summary = Join-Path $PlanDirectory 'environment-settings.md'
    @(
        '### Other environment settings to change'
        ''
        '| Environment | Setting | Now | New |'
        '|---|---|---|---|'
        foreach ($group in $changes | Where-Object { $_.isOther -and -not $_.isKnown } | Group-Object { $_.environment }) {
            "| $($group.Name.Replace('|', '\|')) | the $($group.Count) settings of otherSettings | not known yet | as in the files |"
        }
        foreach ($change in $changes | Where-Object { $_.isKnown -or -not $_.isOther }) {
            $now = -not $change.isKnown ? 'not known yet' : $null -eq $change.now ? 'not set' : (Format-Value $change.now)
            "| $($change.environment.Replace('|', '\|')) | $($change.setting) | $now | $(Format-Value $change.value) |"
        }
    ) | Set-Content $summary
    Get-Content $summary | Write-Host
    Write-Host "##vso[task.uploadsummary]$(Resolve-Path $summary)"
    return
}

if (-not (Test-Path $planFile)) {
    Write-Host 'The plan has no other environment settings to change.'
    return
}
$log = Join-Path (New-Item (Join-Path $PlanDirectory 'evidence') -ItemType Directory -Force) 'environment-settings.log'
$environments = @(Get-Environment)
$allRefused = [System.Collections.Generic.List[string]]::new()
foreach ($planned in Get-Content $planFile -Raw | ConvertFrom-Json | Group-Object environment) {
    $environment = Find-Environment $environments $planned.Group[0].domain $planned.Group[0].environmentId
    $url = Get-DataverseUrl $environment
    if (-not $url) { throw "Environment '$($planned.Name)' does not exist or has no Dataverse." }
    $current = Get-DataverseSetting $url

    # A new group rule can already have changed a setting of the environment, so a setting can have its new value here.
    $different = @($planned.Group | Where-Object { -not (Test-SameValue (Get-CurrentValue $current $_.setting $_.place) $_.value) })
    foreach ($change in $planned.Group | Where-Object { $_.isKnown -and $_ -notin $different }) {
        "$($planned.Name): $($change.setting) was already $(Format-Value $change.value)" | Tee-Object $log -Append | Write-Host
    }

    # Everything is checked before the first change.
    foreach ($change in $different | Where-Object isKnown) {
        if (-not (Test-SameValue (Get-CurrentValue $current $change.setting $change.place) $change.now)) {
            throw "$($change.setting) of '$($planned.Name)' changed after the plan was made. Run the pipeline again for a new plan."
        }
    }

    $byPlace = $different | Group-Object place -AsHashTable
    $refused = [System.Collections.Generic.List[string]]::new()
    @(
        if ($byPlace.dataverse) { Send-DataverseSetting $url $current.Organization.organizationid $byPlace.dataverse }
        foreach ($change in $byPlace.dataverseSettingList) { Send-DataverseSetting $url $current.Organization.organizationid $change }
    ) | ForEach-Object { "$($planned.Name): $($_.setting) is now $(Format-Value $_.value)" } | Tee-Object $log -Append | Write-Host
    foreach ($setting in $refused) {
        "$($planned.Name): not set: $setting" | Tee-Object $log -Append | Write-Host
        $allRefused.Add("$($planned.Name): $setting")
    }
}
if ($allRefused) {
    throw "$($allRefused.Count) setting(s) could not be set. All others are set. When the service refuses a setting, take it out of the files or change it in the admin center:`n$($allRefused -join "`n")"
}
