BeforeAll {
    $script:check = Join-Path $PSScriptRoot '../scripts/pipeline/Test-TerraformPlan.ps1'

    function New-PlanFile {
        param([string[][]] $Actions)

        $path = Join-Path $TestDrive "$([guid]::NewGuid()).json"
        $changes = foreach ($action in $Actions) {
            @{ address = 'powerplatform_environment.sandbox["dev"]'; mode = 'managed'; change = @{ actions = $action } }
        }
        @{ format_version = '1.2'; resource_changes = @($changes) } | ConvertTo-Json -Depth 10 | Set-Content $path
        $path
    }
}

Describe 'Test-TerraformPlan.ps1' {
    It 'accepts a plan that only <Name>' -ForEach @(
        @{ Name = 'creates'; Actions = , @('create') }
        @{ Name = 'updates'; Actions = , @('update') }
        @{ Name = 'changes nothing'; Actions = , @('no-op') }
    ) {
        { & $script:check -PlanJsonPath (New-PlanFile $Actions) 6>$null } | Should -Not -Throw
    }

    It 'rejects a plan that would <Name>' -ForEach @(
        @{ Name = 'delete'; Actions = , @('delete') }
        @{ Name = 'delete, then create'; Actions = , @('delete', 'create') }
        @{ Name = 'create, then delete'; Actions = , @('create', 'delete') }
    ) {
        { & $script:check -PlanJsonPath (New-PlanFile $Actions) 6>$null } | Should -Throw '*deletes 1 resource*'
    }

    It 'accepts a deletion when that is allowed, with a warning' {
        $output = & $script:check -PlanJsonPath (New-PlanFile (, @('delete'))) -AllowDelete 6>&1
        "$output" | Should -Match 'type=warning\]The plan will delete '
    }

    It 'accepts a plan without any resources' {
        $path = Join-Path $TestDrive 'empty.json'
        Set-Content $path '{ "format_version": "1.2" }'
        { & $script:check -PlanJsonPath $path 6>$null } | Should -Not -Throw
    }

    It 'rejects a file that is not a plan' {
        $path = Join-Path $TestDrive 'other.json'
        Set-Content $path '{}'
        { & $script:check -PlanJsonPath $path 6>$null } | Should -Throw '*not a Terraform plan*'
    }
}
