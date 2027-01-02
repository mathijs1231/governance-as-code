# Functions for the scripts that call Microsoft's APIs directly. Load it with a dot inside an AzureCLI@2 task, which
# supplies the identity of the service connection.

$tokens = @{}
function Get-Header {
    param([string] $Resource)

    if (-not $tokens[$Resource]) {
        $tokens[$Resource] = az account get-access-token --resource $Resource --query accessToken --output tsv
    }
    @{ Authorization = "Bearer $($tokens[$Resource])" }
}

function Invoke-Api {
    param([string] $Uri, [string] $Resource, [string] $Method = 'Get', $Body, [int] $MaxAttempts = 4)

    $request = @{ Uri = $Uri; Method = $Method; Headers = Get-Header $Resource }
    if ($Body) {
        $request.Body = ConvertTo-Json $Body -Depth 20
        $request.ContentType = 'application/json; charset=utf-8'
    }
    for ($attempt = 1; ; $attempt++) {
        try { return Invoke-RestMethod @request } catch {
            # Trying again only helps when the service is busy or cannot be reached, not when it refuses.
            $status = [int]$_.Exception.Response.StatusCode
            if ($attempt -ge $MaxAttempts -or $status -in 400..428 -or $status -in 430..499) { throw }
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Read-ApiList {
    param([string] $Uri, [string] $Resource)

    while ($Uri) {
        $page = Invoke-Api $Uri $Resource
        $page.value | Where-Object { $_ }
        $Uri = $page.nextLink ?? $page.'@odata.nextLink'
    }
}

# --- Environments and their settings ---------------------------------------------------------------------------------
$environmentsUri = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments'

# Dataverse keeps these outside the organization table.
$settingListNames = @(
    'EnableCopilotAnswerControl', 'appcopilotenabled', 'FormPredictEnabled', 'FormPredictSmartPasteEnabledOnByDefault'
    'FormFillBarUXEnabled', 'NLGridSearchSetting', 'NLChartDataVisualizationSetting'
)
# Microsoft's Terraform provider sends the settings of each of these lists together, see setting_blocks in
# terraform/environments.tf. The service refuses the second list for an environment that is not managed.
$featureNames = $settingListNames + @(
    'blockaccesstosessiontranscriptsforcopilotstudio', 'blocktranscriptrecordingforcopilotstudio'
    'enablecopilotstudiosharedatawithvivainsights', 'enablecopilotstudiocrossgeosharedatawithvivainsights'
    'paipreviewscenarioenabled', 'aipromptsenabled', 'powerappsmakerbotenabled', 'iscustomcontrolsincanvasappsenabled'
)
$managedEnvironmentNames = @(
    'enableipbasedcookiebinding', 'enableipbasedfirewallrule', 'enableipbasedfirewallruleinauditmode', 'allowapplicationuseraccess'
    'allowmicrosofttrustedservicetags', 'allowediprangeforfirewall', 'allowedservicetagsforfirewall', 'reverseproxyipaddresses'
)

function Get-Environment {
    Read-ApiList "${environmentsUri}?api-version=2023-06-01" 'https://service.powerapps.com' | Sort-Object { $_.properties.displayName }, name
}

# Returns the row of the organization table and the settings that Dataverse keeps outside it, by name.
function Get-DataverseSetting {
    param([string] $Url)

    $organization = (Invoke-Api "$Url/api/data/v9.2/organizations" $Url).value | Select-Object -First 1
    $settingList = @{}
    foreach ($setting in (Invoke-Api "$Url/api/data/v9.2/RetrieveSettingList()" $Url).SettingDetailCollection) { $settingList[$setting.Name] = $setting.Value }
    [pscustomobject]@{ Organization = $organization; SettingList = $settingList }
}

# --- Environment groups and their rules ------------------------------------------------------------------------------
# Microsoft keeps the rules of a group in two places: the older ones in a rule set and the newer ones in a policy.
# In the files, a rule of a rule set is called "Type" or "Type (ResourceType)", and a rule of a policy has its own ID.
$governance = 'https://api.powerplatform.com/governance'
$ruleSetTypes = @(
    'Sharing', 'AdminDigest', 'SolutionChecker', 'MakerOnboarding', 'Lifecycle', 'Copilot', 'CrossGeoCopilotDataMovement'
    'GenerativeAISettings', 'CopilotAuth', 'FlowAutomationRestrictions'
)

function Get-EnvironmentGroup {
    Read-ApiList 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/environmentGroups?api-version=2021-04-01' 'https://service.powerapps.com' |
        Sort-Object displayName, id
}

function Get-GroupRuleSet {
    param([string] $GroupId)

    Read-ApiList "$governance/environmentGroups/$GroupId/ruleSets?api-version=2024-10-01" 'https://api.powerplatform.com' | Select-Object -First 1
}

function Get-GroupPolicy {
    param([string] $GroupId)

    $policies = "$governance/ruleBasedPolicies"
    $assignment = Read-ApiList "$policies/environmentGroups/$GroupId/assignments?includeRuleSetCounts=true&api-version=2024-10-01" 'https://api.powerplatform.com' |
        Select-Object -First 1
    if ($assignment) { Invoke-Api "$policies/$($assignment.policyId)?api-version=2024-10-01" 'https://api.powerplatform.com' }
}

function Get-RuleName {
    param($Parameter)

    $Parameter.resourceType -in $null, 'NotSpecified' ? $Parameter.type : "$($Parameter.type) ($($Parameter.resourceType))"
}

# Returns the rules in a rule set and a policy by name, each with its values by name.
function Get-RuleValue {
    param($RuleSet, $Policy)

    $rules = [ordered]@{}
    foreach ($parameter in $RuleSet.parameters | Where-Object { $_ }) {
        $values = [ordered]@{}
        foreach ($value in $parameter.value) { $values[$value.id] = $value.value }
        $rules[(Get-RuleName $parameter)] = $values
    }
    foreach ($rule in $Policy.ruleSets | Where-Object { $_ }) {
        $values = [ordered]@{}
        foreach ($property in $rule.inputs.PSObject.Properties) { $values[$property.Name] = $property.Value }
        $rules[$rule.id] = $values
    }
    $rules
}
