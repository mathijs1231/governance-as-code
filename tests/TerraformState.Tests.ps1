# Runs the pipeline scripts with the real Terraform, a small configuration without providers and a local Git repository.
BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:variables = @{
        servicePrincipalId = 'id'; tenantId = 'id'; AZURESUBSCRIPTION_SERVICE_CONNECTION_ID = 'id'; ARM_OIDC_REQUEST_TOKEN = 'token'
        SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'; SYSTEM_TEAMPROJECTID = 'project'; BUILD_BUILDID = '7'; BUILD_BUILDNUMBER = '20270104.1'
    }
    # Invoke-Terraform.ps1 sets these for the rest of the job.
    $script:touched = @($variables.Keys) + @(Get-Content (Join-Path $root 'scripts/pipeline/Invoke-Terraform.ps1') |
            Select-String '^\$env:(\w+) =' | ForEach-Object { $_.Matches[0].Groups[1].Value })
    $script:saved = @{}
    foreach ($name in $touched) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

    # Every pipeline job starts with a fresh checkout of both repositories.
    function Get-Checkout {
        $job = New-Item (Join-Path $TestDrive "$([guid]::NewGuid())") -ItemType Directory
        git clone --quiet $remote (Join-Path $job 'client') 2>$null
        $null = New-Item (Join-Path $job 'product/terraform'), (Join-Path $job 'product/scripts') -ItemType Directory -Force
        Copy-Item (Join-Path $root 'scripts/pipeline') (Join-Path $job 'product/scripts') -Recurse
        @'
terraform {
  backend "azurerm" {}
}
variable "configuration_root" {
  type = string
}
locals {
  names = toset(split(",", trimspace(file("${var.configuration_root}/names.txt"))))
}
resource "terraform_data" "good" {
  for_each = setsubtract(local.names, ["bad"])
  input    = each.key
}
resource "terraform_data" "bad" {
  for_each   = setintersection(local.names, ["bad"])
  depends_on = [terraform_data.good]
  provisioner "local-exec" {
    command = "exit 1"
  }
}
'@ | Set-Content (Join-Path $job 'product/terraform/main.tf')
        $job.FullName
    }

    # Runs the same steps as templates/steps/terraform.yml, each of them as a separate call.
    function Invoke-Job {
        param([string] $Command, [string] $PlanDirectory = (Join-Path $TestDrive "$([guid]::NewGuid())"), [string] $Names)

        $job = Get-Checkout
        # The plan remembers the path of the settings, which is the same in every job of Azure Pipelines.
        $configuration = New-Item (Join-Path $TestDrive 'client') -ItemType Directory -Force
        Remove-Item $configuration -Recurse -Force
        Move-Item (Join-Path $job 'client') $configuration
        if ($Names) { Set-Content (Join-Path $configuration 'names.txt') $Names }
        $plan = Join-Path $job 'plan.json'
        $state = @{ RepositoryRoot = $configuration; StatePath = Join-Path $job 'product/terraform/terraform.tfstate'; TimeoutSeconds = 0 }
        $steps = @(
            @{ Script = 'Invoke-Terraform'; With = @{ Command = 'Init'; StateStore = 'Repository' } }
            @{ Script = 'Sync-TerraformState'; With = @{ Action = $Command -eq 'Apply' ? 'Lock' : 'Get' } + $state }
            @{ Script = 'Invoke-Terraform'; With = @{ Command = $Command; ConfigurationRoot = $configuration; PlanDirectory = $PlanDirectory; PlanJsonPath = $plan; LockTimeoutSeconds = 0 } }
            if ($Command -eq 'Plan') { @{ Script = 'Test-TerraformPlan'; With = @{ PlanJsonPath = $plan } } }
            else { @{ Script = 'Sync-TerraformState'; With = @{ Action = 'Save'; EvidenceDirectory = Join-Path $PlanDirectory 'evidence' } + $state; AfterError = $true } }
        )
        $output = ''
        $problem = $null
        $problems = foreach ($step in $steps) {
            if ($problem -and -not ($step.AfterError -and $output -match 'variable=stateIsLocked\]true')) { continue }
            $with = $step.With
            try { $output += & (Join-Path $job "product/scripts/pipeline/$($step.Script).ps1") @with *>&1 | Out-String } catch { ($problem = "$_") }
        }
        if ($problems) { throw ($problems -join "`n") }
        [pscustomobject]@{ PlanDirectory = $PlanDirectory; Output = $output }
    }

    function Get-SavedState { git -C $remote show terraform-state:terraform.tfstate | ConvertFrom-Json -Depth 50 }
    function Get-BranchFile { git -C $remote ls-tree --name-only terraform-state }
    function Add-Lock {
        $blob = 'run 5' | git -C $remote hash-object -w --stdin
        $tree = "100644 blob $blob`tlocked-by.txt" | git -C $remote mktree
        git -C $remote update-ref refs/heads/terraform-state (git -C $remote -c user.name=test -c user.email=test@contoso.com commit-tree $tree -m 'Lock')
    }
}

AfterAll {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}

Describe 'State on a branch of the repository' {
    BeforeEach {
        foreach ($name in $variables.Keys) { [Environment]::SetEnvironmentVariable($name, $variables[$name]) }
        $script:remote = Join-Path $TestDrive "$([guid]::NewGuid()).git"
        git init --quiet --bare --initial-branch main $remote
        $start = Join-Path $TestDrive "$([guid]::NewGuid())"
        git clone --quiet $remote $start 2>$null
        Set-Content (Join-Path $start 'names.txt') 'one'
        git -C $start add --all
        git -C $start -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'Start'
        git -C $start push --quiet origin main 2>$null
    }

    It 'remembers between runs what Terraform created' {
        $first = Invoke-Job Plan
        $first.Output | Should -Match 'hasChanges;isOutput=true\]true'
        git -C $remote branch --list terraform-state | Should -BeNullOrEmpty -Because 'a plan writes nothing'
        $null = Invoke-Job Apply $first.PlanDirectory
        Join-Path $first.PlanDirectory 'evidence/apply.log' | Should -FileContentMatch '1 added'
        (Invoke-Job Plan).Output | Should -Match 'hasChanges;isOutput=true\]false'

        $second = Invoke-Job Plan -Names 'one,two'
        $null = Invoke-Job Apply $second.PlanDirectory -Names 'one,two'
        (Get-SavedState).resources.instances.index_key | Should -Be 'one', 'two'
        Get-BranchFile | Should -Be 'terraform.tfstate'
        git -C $remote log --format=%s terraform-state | Select-Object -First 1 |
            Should -Be 'Save the state of run 20270104.1, https://dev.azure.com/contoso/project/_build/results?buildId=7'
        git -C $remote ls-tree --name-only main | Should -Be 'names.txt'
    }

    It 'saves what was created when a run fails halfway' {
        $plan = Invoke-Job Plan -Names 'one,bad'
        { Invoke-Job Apply $plan.PlanDirectory -Names 'one,bad' } | Should -Throw
        (Get-SavedState).resources.instances.index_key | Should -Contain 'one'
        Get-BranchFile | Should -Be 'terraform.tfstate'
    }

    It 'refuses a plan that is older than the state' {
        $old = Invoke-Job Plan
        $new = Invoke-Job Plan
        $null = Invoke-Job Apply $new.PlanDirectory
        $state = Get-SavedState
        { Invoke-Job Apply $old.PlanDirectory } | Should -Throw
        Join-Path $old.PlanDirectory 'evidence/apply.log' | Should -FileContentMatch 'Saved plan is stale'
        (Get-SavedState).serial | Should -Be $state.serial
        Get-BranchFile | Should -Be 'terraform.tfstate'
    }

    It 'stops while another run has the lock' {
        $plan = Invoke-Job Plan
        Add-Lock
        $before = git -C $remote rev-parse terraform-state
        { Invoke-Job Plan } | Should -Throw '*locked by run 5*'
        { Invoke-Job Apply $plan.PlanDirectory } | Should -Throw '*locked by run 5*'
        git -C $remote rev-parse terraform-state | Should -Be $before
    }

    It 'changes nothing in the tenant when the branch cannot be written' {
        $plan = Invoke-Job Plan
        "#!/bin/sh`nexit 1" | Set-Content (Join-Path $remote 'hooks/pre-receive') -NoNewline
        if (-not $IsWindows) { chmod +x (Join-Path $remote 'hooks/pre-receive') }
        { Invoke-Job Apply $plan.PlanDirectory } | Should -Throw '*needs the permissions*'
        Join-Path $plan.PlanDirectory 'evidence/apply.log' | Should -Not -Exist
    }

    It 'keeps the lock and hands over the state when saving fails' {
        $plan = Invoke-Job Plan
        # Accepts the lock and refuses the commit that releases it.
        "#!/bin/sh`nread old new ref`ngit cat-file -e `$new:locked-by.txt" | Set-Content (Join-Path $remote 'hooks/pre-receive') -NoNewline
        if (-not $IsWindows) { chmod +x (Join-Path $remote 'hooks/pre-receive') }
        { Invoke-Job Apply $plan.PlanDirectory } | Should -Throw '*could not be saved*artifact evidence*'
        (Get-Content (Join-Path $plan.PlanDirectory 'evidence/terraform.tfstate') -Raw | ConvertFrom-Json -Depth 50).resources.instances.index_key | Should -Be 'one'
        { Invoke-Job Plan } | Should -Throw '*locked by run 20270104.1*'
    }

    It 'does not mistake a failed connection for a first run' {
        $job = Get-Checkout
        git -C (Join-Path $job 'client') remote set-url origin (Join-Path $TestDrive 'missing.git')
        $state = Join-Path $job 'terraform.tfstate'
        { & (Join-Path $root 'scripts/pipeline/Sync-TerraformState.ps1') -Action Get -RepositoryRoot (Join-Path $job 'client') -StatePath $state -TimeoutSeconds 0 2>$null } |
            Should -Throw
    }
}
