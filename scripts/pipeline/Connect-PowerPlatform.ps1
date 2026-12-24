#Requires -Version 7.6
<#
.SYNOPSIS
    Signs the Power Platform CLI in from Azure Pipelines and returns the URLs of environments.
.DESCRIPTION
    Runs inside an AzureCLI@2 task with addSpnToEnvironment, which supplies the identity of the service connection.
    There is no stored secret.
.PARAMETER Domain
    First part of the URL of each environment, which is domain in its file in environments/.
.OUTPUTS
    A hashtable with the URL for each domain.
#>
[CmdletBinding()]
[OutputType([hashtable])]
param(
    [Parameter(Mandatory)] [string[]] $Domain
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($name in 'servicePrincipalId', 'tenantId', 'AZURESUBSCRIPTION_SERVICE_CONNECTION_ID', 'SYSTEM_OIDCREQUESTURI', 'SYSTEM_ACCESSTOKEN') {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        throw "Environment variable $name is missing. Run this script inside an AzureCLI@2 task with addSpnToEnvironment."
    }
}

# The CLI asks Azure DevOps for a token of the service connection, and does that again when the old one has expired.
$env:PAC_ADO_ID_TOKEN_REQUEST_URL = "$env:SYSTEM_OIDCREQUESTURI`?api-version=7.1&serviceConnectionId=$env:AZURESUBSCRIPTION_SERVICE_CONNECTION_ID"
$env:PAC_ADO_ID_TOKEN_REQUEST_TOKEN = $env:SYSTEM_ACCESSTOKEN
pac auth create --name governance-as-code --azureDevOpsFederated --tenant $env:tenantId --applicationId $env:servicePrincipalId | Write-Host

# The region is not in the URL of every environment in the same way, so the URL comes from the service.
$headers = @{ Authorization = "Bearer $(az account get-access-token --resource https://service.powerapps.com/ --query accessToken --output tsv)" }
$page = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments?api-version=2020-10-01'
$environments = while ($page) {
    $result = Invoke-RestMethod $page -Headers $headers
    $result.value.properties.linkedEnvironmentMetadata
    $page = $result.nextLink
}

$urls = @{}
foreach ($name in $Domain | Select-Object -Unique) {
    $found = @($environments | Where-Object domainName -EQ $name)
    if ($found.Count -ne 1) {
        throw "The pipeline identity sees $($found.Count) environments with the domain '$name' in this tenant, instead of one."
    }
    $urls[$name] = $found[0].instanceUrl.TrimEnd('/')
}
$urls
