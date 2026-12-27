# What the scripts know about otherSettings of an environment: the Dataverse settings that Microsoft's Terraform provider does
# not support. Dot-source this file.

# Columns of the organization table that Microsoft lists as read-only, or that only fit one environment.
# https://learn.microsoft.com/power-apps/developer/data-platform/reference/entities/organization
$fixedSettings = @(
    'basecurrencyprecision', 'basecurrencysymbol', 'baseisocurrencycode', 'dayssincerecordlastmodifiedmaxvalue', 'disabledreason'
    'isallmoneydecimal', 'isclusteringenabled', 'isdisabled', 'maxsupportedinternetexplorerversion', 'maxverboseloggingmailbox'
    'maxverboseloggingsynccycles', 'mobileofflineminlicenseprod', 'mobileofflineminlicensetrial', 'organizationid'
    'organizationstate', 'parsedtablecolumnprefix', 'parsedtableprefix'
    'currencysymbol', 'initialversion', 'ismsteamssettingchangedbyuser', 'languagecode', 'localeid', 'name', 'orgdborgsettings'
    'rierrorstatus', 'signupoutlookdownloadfwlink', 'socialinsightstermsaccepted', 'trackingtokenidbase', 'webresourcehash'
)
# These have a place of their own in the file of a group.
$groupSettings = @(
    'contentsecuritypolicyconfiguration', 'contentsecuritypolicyconfigurationforcanvas', 'contentsecuritypolicyoptions'
    'iscontentsecuritypolicyenabled', 'iscontentsecuritypolicyenabledforcanvas', 'suppressvalidationemails'
)
$environmentSchema = Get-Content (Join-Path $PSScriptRoot '../../configuration/schemas/environment.schema.json') -Raw | ConvertFrom-Json -AsHashtable
$organizationSettingNames = @($environmentSchema.properties.organizationSettings.properties.Keys)

# Returns why a setting cannot be in otherSettings, or nothing when it can.
function Get-OtherSettingProblem {
    param([string] $Name)

    if ($Name -in $organizationSettingNames) { "$Name belongs in organizationSettings of the environment." }
    elseif ($Name -in $groupSettings) { "$Name belongs to the environment group: see managedEnvironment and contentSecurityPolicy there." }
    elseif ($Name -eq 'auditretentionperiod') { "$Name is replaced by auditretentionperiodv2, which belongs in organizationSettings of the environment." }
    elseif ($Name -in $fixedSettings) { "$Name cannot be changed, or only fits one environment. Leave it out." }
}

# Returns the settings of an environment: its profile in policies/environment-settings/, with the overrides on top.
#   Name, Value and InList (Dataverse keeps it in the list of settings, not in the organization table)
function Get-OtherSetting {
    param([string] $Root, [System.Collections.IDictionary] $Environment)

    $other = $Environment['otherSettings']
    if (-not $other) { return }
    $settingsProfile = Get-Content (Join-Path $Root "policies/environment-settings/$($other['profile']).yaml") -Raw | ConvertFrom-Yaml -Ordered
    foreach ($part in 'dataverse', 'dataverseSettingList') {
        $values = [ordered]@{}
        foreach ($source in $settingsProfile, $other['overrides']) {
            foreach ($name in $source.$part.Keys) { $values[$name] = $source.$part[$name] }
        }
        foreach ($name in $values.Keys) { [pscustomobject]@{ Name = $name; Value = $values[$name]; InList = $part -eq 'dataverseSettingList' } }
    }
}
