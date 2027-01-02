#Requires -Version 7.6
<#
.SYNOPSIS
    Prepares Terraform, or plans or applies a client's configuration, from Azure Pipelines.
.DESCRIPTION
    Runs inside an AzureCLI@2 task with addSpnToEnvironment, which supplies the identity of the service
    connection. That identity signs in to Power Platform and Microsoft Entra without a stored secret.
    templates/steps/terraform.yml has a step for each command, and gets and saves the state in between.

    Init downloads the providers and connects Terraform to the place where the state is kept.
    Plan writes these files to PlanDirectory, and sets the output variable hasChanges:
      tfplan    the saved plan, which is exactly what Apply carries out
      plan.md   the same plan as readable text, for the approver and as evidence
    Apply adds a folder evidence with:
      apply.log the output of Terraform
.PARAMETER ConfigurationRoot
    Only for Plan. Folder that Expand-BusinessLine.ps1 made, with environments/, configuration/, policies/ and dlp/. Apply needs
    it in the same place as Plan, because a saved plan refers to the files.
.PARAMETER PlanDirectory
    For Plan and Apply.
.PARAMETER PlanJsonPath
    Only for Plan. Gets the plan as JSON, for Test-TerraformPlan.ps1. Keep it out of PlanDirectory, because the JSON form can
    show values that Terraform hides, and that folder is published.
.PARAMETER StateStore
    Only for Init.
    Repository    keeps the state next to the code. Sync-TerraformState.ps1 moves it to and from the client's repository.
    AzureStorage  keeps it in the storage account of the three parameters that start with State.
.PARAMETER LockTimeoutSeconds
    How long to wait while another run uses the state in Azure Storage.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Init', 'Plan', 'Apply')] [string] $Command,
    [string] $ConfigurationRoot,
    [string] $PlanDirectory,
    [string] $PlanJsonPath,
    [ValidateSet('Repository', 'AzureStorage')] [string] $StateStore,
    [string] $StateStorageAccount,
    [string] $StateContainer,
    [string] $StateKey,
    [int] $LockTimeoutSeconds = 300
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($name in 'servicePrincipalId', 'tenantId', 'AZURESUBSCRIPTION_SERVICE_CONNECTION_ID', 'ARM_OIDC_REQUEST_TOKEN') {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        throw "Environment variable $name is missing. Run this script from templates/steps/terraform.yml."
    }
}
$needed = switch ($Command) { 'Init' { 'StateStore' } 'Plan' { 'ConfigurationRoot', 'PlanDirectory', 'PlanJsonPath' } 'Apply' { 'PlanDirectory' } }
foreach ($name in $needed) { if (-not $PSBoundParameters[$name]) { throw "$Command needs the parameter $name." } }

# Power Platform provider
$env:POWER_PLATFORM_USE_OIDC = 'true'
$env:POWER_PLATFORM_CLIENT_ID = $env:servicePrincipalId
$env:POWER_PLATFORM_TENANT_ID = $env:tenantId
$env:POWER_PLATFORM_AZDO_SERVICE_CONNECTION_ID = $env:AZURESUBSCRIPTION_SERVICE_CONNECTION_ID
# Microsoft Entra provider and Azure Storage
$env:ARM_USE_OIDC = 'true'
$env:ARM_USE_AZUREAD = 'true'
$env:ARM_CLIENT_ID = $env:servicePrincipalId
$env:ARM_TENANT_ID = $env:tenantId
$env:ARM_ADO_PIPELINE_SERVICE_CONNECTION_ID = $env:AZURESUBSCRIPTION_SERVICE_CONNECTION_ID
# Pipeline logs: no prompts, no colour codes
$env:TF_IN_AUTOMATION = 'true'
$env:TF_INPUT = 'false'
$env:TF_CLI_ARGS = '-no-color'

$terraformRoot = Resolve-Path (Join-Path $PSScriptRoot '../../terraform')
$terraform = "-chdir=$terraformRoot"
$lockTimeout = "-lock-timeout=${LockTimeoutSeconds}s"

if ($Command -eq 'Init') {
    if ($StateStore -eq 'AzureStorage') {
        terraform $terraform init `
            "-backend-config=storage_account_name=$StateStorageAccount" `
            "-backend-config=container_name=$StateContainer" `
            "-backend-config=key=$StateKey"
    } else {
        # Terraform lets a file with this name replace the backend of versions.tf. The local backend reads and writes
        # terraform.tfstate next to the code, and Sync-TerraformState.ps1 moves that file to and from the branch.
        'terraform {', '  backend "local" {}', '}' | Set-Content (Join-Path $terraformRoot 'backend_override.tf')
        terraform $terraform init
    }
    return
}

$null = New-Item $PlanDirectory -ItemType Directory -Force
$planFile = Join-Path (Resolve-Path $PlanDirectory) 'tfplan'

if ($Command -eq 'Apply') {
    $evidence = New-Item (Join-Path $PlanDirectory 'evidence') -ItemType Directory -Force
    terraform $terraform apply $lockTimeout $planFile 2>&1 | Tee-Object (Join-Path $evidence 'apply.log')
    return
}

terraform $terraform plan $lockTimeout "-out=$planFile" "-var=configuration_root=$(Resolve-Path $ConfigurationRoot)"
terraform $terraform show -json $planFile | Set-Content $PlanJsonPath
$hasChanges = (Get-Content $PlanJsonPath -Raw | ConvertFrom-Json -Depth 100).applyable
$text = terraform $terraform show $planFile
$summary = Join-Path $PlanDirectory 'plan.md'
@('```text') + $text + @('```') | Set-Content $summary
Write-Host "##vso[task.uploadsummary]$(Resolve-Path $summary)"
Write-Host "##vso[task.setvariable variable=hasChanges;isOutput=true]$("$hasChanges".ToLowerInvariant())"
