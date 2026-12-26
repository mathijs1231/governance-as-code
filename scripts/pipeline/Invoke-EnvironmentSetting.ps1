#Requires -Version 7.6
<#
.SYNOPSIS
    Plans or applies the settings of environments that Terraform leaves out.
.DESCRIPTION
    Runs inside an AzureCLI@2 task, after Invoke-Terraform.ps1 with the same command. Microsoft's Terraform provider sends
    some settings together, and the service refuses all of them when a rule of the environment group locks one. Terraform then
    leaves them out. This script sends the ones that are in the file of the environment and that the group does not lock.

    Plan writes these files to PlanDirectory when something differs, and sets the output variable hasChanges:
      environment-settings.json  the changes that Apply carries out
      environment-settings.md    the same changes as readable text, for the approver and as evidence
    Apply stops when a value in the tenant is no longer what the plan showed. It adds to the folder evidence:
      environment-settings.log   what it changed
.PARAMETER ConfigurationRoot
    Folder of the client repository that contains environments/ and configuration/.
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
$planFile = Join-Path $PlanDirectory 'environment-settings.json'

function Get-DataverseUrl {
    param([object[]] $Environments, [string] $Domain, [string] $EnvironmentId)

    $found = $Environments | Where-Object { $EnvironmentId ? $_.name -eq $EnvironmentId : $_.properties.linkedEnvironmentMetadata.domainName -eq $Domain } |
        Select-Object -First 1
    "$($found.properties.linkedEnvironmentMetadata.instanceUrl)".TrimEnd('/')
}

function Get-CurrentValue {
    param($Current, [string] $Setting)

    $Setting -in $settingListNames ? $Current.SettingList[$Setting] : $Current.Organization.$Setting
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

if ($Command -eq 'Plan') {
    $lockedByGroup = @{}
    foreach ($file in Get-ChildItem (Join-Path $ConfigurationRoot 'configuration/environment-groups.yaml'), (Join-Path $ConfigurationRoot 'configuration/environment-groups/*.yaml') -ErrorAction Ignore) {
        foreach ($group in (Get-Content $file -Raw | ConvertFrom-Yaml -Ordered)['groups']) { $lockedByGroup[$group['key']] = @($group['otherRules'].Values.Keys) }
    }
    $desired = foreach ($file in Get-ChildItem (Join-Path $ConfigurationRoot 'environments/*.yaml'), (Join-Path $ConfigurationRoot 'environments/sandboxes/*.yaml') -Exclude '_tenant.yaml' -ErrorAction Ignore) {
        $environment = Get-Content $file -Raw | ConvertFrom-Yaml -Ordered
        if (-not $environment['environmentGroup'] -or -not $environment['organizationSettings']) { continue }
        $locked = $lockedByGroup[$environment['environmentGroup']]
        $leftOut = foreach ($names in $featureNames, $managedEnvironmentNames) {
            if ($locked | Where-Object { $_ -in $names }) { $environment['organizationSettings'].Keys | Where-Object { $_ -in $names -and $_ -notin $locked } }
        }
        if ($leftOut) { @{ Environment = $environment; Settings = $leftOut } }
    }

    $changes = @(
        if ($desired) {
            $environments = @(Get-Environment)
            foreach ($item in $desired) {
                $environment = $item.Environment
                $url = Get-DataverseUrl $environments $environment['domain'] $environment['environmentId']
                $current = $null
                # Terraform still has to create the environment, or to give the pipeline access to it.
                if ($url) {
                    try { $current = Get-DataverseSetting $url } catch {
                        if ([int]$_.Exception.Response.StatusCode -notin 401, 403) { throw }
                        Write-Host "No access to '$($environment['displayName'])' yet, so the plan cannot show its current settings."
                    }
                }
                foreach ($setting in $item.Settings) {
                    $now = $current ? (Get-CurrentValue $current $setting) : $null
                    $value = $environment['organizationSettings'][$setting]
                    if (Test-SameValue $now $value) { continue }
                    [ordered]@{
                        environment = $environment['displayName']; domain = $environment['domain']; environmentId = $environment['environmentId']
                        setting = $setting; isKnown = [bool]$current; now = $now; value = $value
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
        foreach ($change in $changes) {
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
foreach ($planned in Get-Content $planFile -Raw | ConvertFrom-Json | Group-Object environment) {
    $url = Get-DataverseUrl $environments $planned.Group[0].domain $planned.Group[0].environmentId
    if (-not $url) { throw "Environment '$($planned.Name)' does not exist or has no Dataverse." }
    $current = Get-DataverseSetting $url

    # Everything is checked before the first change.
    foreach ($change in $planned.Group | Where-Object isKnown) {
        if (-not (Test-SameValue (Get-CurrentValue $current $change.setting) $change.now)) {
            throw "$($change.setting) of '$($planned.Name)' changed after the plan was made. Run the pipeline again for a new plan."
        }
    }

    $inList, $inOrganization = $planned.Group.Where({ $_.setting -in $settingListNames }, 'Split')
    if ($inOrganization) {
        $body = @{}
        foreach ($change in $inOrganization) { $body[$change.setting] = $change.value }
        $null = Invoke-Api "$url/api/data/v9.2/organizations($($current.Organization.organizationid))" $url Patch $body
        $inOrganization | ForEach-Object { "$($planned.Name): $($_.setting) is now $(Format-Value $_.value)" } | Tee-Object $log -Append | Write-Host
    }
    foreach ($change in $inList) {
        $null = Invoke-Api "$url/api/data/v9.2/SaveSettingValue" $url Post @{ SettingName = $change.setting; Value = Format-Value $change.value }
        "$($planned.Name): $($change.setting) is now $(Format-Value $change.value)" | Tee-Object $log -Append | Write-Host
    }
}
