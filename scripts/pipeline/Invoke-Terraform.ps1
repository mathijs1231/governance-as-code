#Requires -Version 7.6
<#
.SYNOPSIS
    Plans or applies a client's configuration from Azure Pipelines.
.DESCRIPTION
    Runs inside an AzureCLI@2 task with addSpnToEnvironment, which supplies the identity of the service
    connection. That identity signs in to Power Platform, Microsoft Entra and the state storage without a stored secret.

    Plan writes these files to PlanDirectory:
      tfplan    the saved plan, which is exactly what Apply carries out
      plan.md   the same plan as readable text, for the approver and as evidence
    Apply adds:
      apply.log the output of Terraform, as evidence
.PARAMETER ConfigurationRoot
    Folder of the client repository that contains environments/, configuration/, policies/ and dlp/.
.PARAMETER AllowDelete
    Lets a plan through that deletes resources. Terraform still refuses to delete production environments.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Plan', 'Apply')] [string] $Command,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $PlanDirectory,
    [Parameter(Mandatory)] [string] $StateStorageAccount,
    [Parameter(Mandatory)] [string] $StateContainer,
    [Parameter(Mandatory)] [string] $StateKey,
    [switch] $AllowDelete
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($name in 'servicePrincipalId', 'tenantId', 'AZURESUBSCRIPTION_SERVICE_CONNECTION_ID', 'ARM_OIDC_REQUEST_TOKEN') {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        throw "Environment variable $name is missing. Run this script from templates/steps/terraform.yml."
    }
}
# Power Platform provider
$env:POWER_PLATFORM_USE_OIDC = 'true'
$env:POWER_PLATFORM_CLIENT_ID = $env:servicePrincipalId
$env:POWER_PLATFORM_TENANT_ID = $env:tenantId
$env:POWER_PLATFORM_AZDO_SERVICE_CONNECTION_ID = $env:AZURESUBSCRIPTION_SERVICE_CONNECTION_ID
# State storage and Microsoft Entra provider
$env:ARM_USE_OIDC = 'true'
$env:ARM_USE_AZUREAD = 'true'
$env:ARM_CLIENT_ID = $env:servicePrincipalId
$env:ARM_TENANT_ID = $env:tenantId
$env:ARM_ADO_PIPELINE_SERVICE_CONNECTION_ID = $env:AZURESUBSCRIPTION_SERVICE_CONNECTION_ID
# Pipeline logs: no prompts, no colour codes
$env:TF_IN_AUTOMATION = 'true'
$env:TF_INPUT = 'false'
$env:TF_CLI_ARGS = '-no-color'

$null = New-Item $PlanDirectory -ItemType Directory -Force
$planFile = Join-Path (Resolve-Path $PlanDirectory) 'tfplan'
$terraform = "-chdir=$(Resolve-Path (Join-Path $PSScriptRoot '../../terraform'))"

terraform $terraform init `
    "-backend-config=storage_account_name=$StateStorageAccount" `
    "-backend-config=container_name=$StateContainer" `
    "-backend-config=key=$StateKey"

if ($Command -eq 'Apply') {
    terraform $terraform apply -lock-timeout=5m $planFile 2>&1 | Tee-Object (Join-Path $PlanDirectory 'apply.log')
    return
}

terraform $terraform plan -lock-timeout=5m "-out=$planFile" "-var=configuration_root=$(Resolve-Path $ConfigurationRoot)"

# The JSON form can show values that Terraform hides, so it stays out of the published folder.
$json = New-TemporaryFile
try {
    terraform $terraform show -json $planFile | Set-Content $json
    $hasChanges = (Get-Content $json -Raw | ConvertFrom-Json -Depth 100).applyable
    $text = terraform $terraform show $planFile
    $summary = Join-Path $PlanDirectory 'plan.md'
    @('```text') + $text + @('```') | Set-Content $summary
    Write-Host "##vso[task.uploadsummary]$(Resolve-Path $summary)"
    & (Join-Path $PSScriptRoot 'Test-TerraformPlan.ps1') -PlanJsonPath $json -AllowDelete:$AllowDelete
} finally {
    Remove-Item $json
}
Write-Host "##vso[task.setvariable variable=hasChanges;isOutput=true]$("$hasChanges".ToLowerInvariant())"
