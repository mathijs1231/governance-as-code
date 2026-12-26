#Requires -Version 7.6
<#
.SYNOPSIS
    Plans or applies a client's configuration from Azure Pipelines.
.DESCRIPTION
    Runs inside an AzureCLI@2 task with addSpnToEnvironment, which supplies the identity of the service
    connection. That identity signs in to Power Platform and Microsoft Entra without a stored secret.

    Plan writes these files to PlanDirectory:
      tfplan    the saved plan, which is exactly what Apply carries out
      plan.md   the same plan as readable text, for the approver and as evidence
    Apply adds a folder evidence with:
      apply.log the output of Terraform
.PARAMETER StateStore
    Repository    keeps the state on the branch terraform-state of the client's repository, through Sync-TerraformState.ps1.
    AzureStorage  keeps it in the storage account of the three parameters that start with State.
.PARAMETER ConfigurationRoot
    Folder that Expand-BusinessLine.ps1 made, with environments/, configuration/, policies/ and dlp/. Apply needs it in the
    same place as Plan, because a saved plan refers to the files.
.PARAMETER RepositoryRoot
    Checkout of the client's repository, for the state. Not needed with AzureStorage.
.PARAMETER LockTimeoutSeconds
    How long to wait while another run uses the state.
.PARAMETER AllowDelete
    Lets a plan through that deletes resources. Terraform still refuses to delete production environments.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Plan', 'Apply')] [string] $Command,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [string] $RepositoryRoot,
    [Parameter(Mandatory)] [string] $PlanDirectory,
    [Parameter(Mandatory)] [ValidateSet('Repository', 'AzureStorage')] [string] $StateStore,
    [string] $StateStorageAccount,
    [string] $StateContainer,
    [string] $StateKey,
    [int] $LockTimeoutSeconds = 300,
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

$null = New-Item $PlanDirectory -ItemType Directory -Force
$planFile = Join-Path (Resolve-Path $PlanDirectory) 'tfplan'
$terraformRoot = Resolve-Path (Join-Path $PSScriptRoot '../../terraform')
$terraform = "-chdir=$terraformRoot"
$lockTimeout = "-lock-timeout=${LockTimeoutSeconds}s"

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
    $sync = Join-Path $PSScriptRoot 'Sync-TerraformState.ps1'
    $state = @{
        RepositoryRoot = $RepositoryRoot
        StatePath      = Join-Path $terraformRoot 'terraform.tfstate'
        TimeoutSeconds = $LockTimeoutSeconds
    }
    & $sync -Action ($Command -eq 'Apply' ? 'Lock' : 'Get') @state
}

if ($Command -eq 'Apply') {
    $evidence = New-Item (Join-Path $PlanDirectory 'evidence') -ItemType Directory -Force
    try {
        terraform $terraform apply $lockTimeout $planFile 2>&1 | Tee-Object (Join-Path $evidence 'apply.log')
    } finally {
        # Also after an error, because Terraform may have created part of the plan.
        if ($StateStore -eq 'Repository') {
            try {
                & $sync -Action Save @state
            } catch {
                Copy-Item $state.StatePath $evidence -ErrorAction SilentlyContinue
                throw "$_ It is in the artifact evidence instead. See `"Repair the state`" in docs/runbooks/state.md before you run this again."
            }
        }
    }
    return
}

terraform $terraform plan $lockTimeout "-out=$planFile" "-var=configuration_root=$(Resolve-Path $ConfigurationRoot)"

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
