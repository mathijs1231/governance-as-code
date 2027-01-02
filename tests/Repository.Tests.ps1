BeforeDiscovery {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $documents = Get-ChildItem $root -Recurse -Filter '*.md' | ForEach-Object {
        @{ Name = [System.IO.Path]::GetRelativePath($root, $_.FullName); Path = $_.FullName }
    }
    $pipelines = Get-ChildItem (Join-Path $root 'client-template/pipelines') -Recurse -Filter '*.yml' | ForEach-Object {
        @{ Name = $_.Name; Path = $_.FullName }
    }
    $yamlFiles = Get-ChildItem (Join-Path $root 'client-template'), (Join-Path $root 'templates') -Recurse -Filter '*.yml' |
        ForEach-Object { @{ Name = [System.IO.Path]::GetRelativePath($root, $_.FullName); Path = $_.FullName } }
}

BeforeAll {
    Import-Module powershell-yaml
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

    # Returns every template reference in a pipeline file, with the parameters it passes.
    function Get-TemplateReference {
        param($Node)

        if ($Node -is [System.Collections.IDictionary]) {
            if ($Node.Contains('template')) { [pscustomobject]@{ Template = $Node['template']; Parameters = $Node['parameters'] } }
            foreach ($value in $Node.Values) { Get-TemplateReference $value }
        } elseif ($Node -is [System.Collections.IList]) {
            foreach ($item in $Node) { Get-TemplateReference $item }
        }
    }

    # Returns the steps of a template, also the ones that depend on a parameter.
    function Get-Step {
        param($Steps)

        foreach ($step in $Steps) {
            if ($step.Count -eq 1 -and "$($step.Keys)" -like '${{*}}') { $step.Values | ForEach-Object { Get-Step $_ } } else { $step }
        }
    }

    # Returns the stages, jobs and steps without a name. The name of a step can depend on a parameter.
    function Get-Unnamed {
        param($Node)

        if ($Node -is [System.Collections.IDictionary]) {
            $kind = $Node.Keys | Where-Object { $_ -in 'stage', 'job', 'deployment', 'task', 'pwsh', 'bash', 'checkout', 'download', 'publish' } | Select-Object -First 1
            $keys = @($Node.Keys) + @($Node.Keys | Where-Object { $_ -like '${{*' -and $Node[$_] -is [System.Collections.IDictionary] } | ForEach-Object { $Node[$_].Keys })
            if ($kind -and 'displayName' -notin $keys) { "${kind}: $($Node[$kind])" }
            foreach ($key in $Node.Keys | Where-Object { $_ -notin 'parameters', 'inputs' }) { Get-Unnamed $Node[$key] }
        } elseif ($Node -is [System.Collections.IList]) {
            foreach ($item in $Node) { Get-Unnamed $item }
        }
    }

    function Resolve-Template {
        param([string] $Template, [string] $From)

        if ($Template.StartsWith('/')) { Join-Path $script:root "client-template$Template" }
        elseif ($Template.EndsWith('@product')) { Join-Path $script:root ($Template -replace '@product$') }
        else { Join-Path (Split-Path $From) $Template }
    }
}

Describe 'Documentation' {
    It 'has no broken links in <Name>' -ForEach $documents {
        $folder = Split-Path $Path
        $links = [regex]::Matches((Get-Content $Path -Raw), '\]\((?!https?://|#)([^)#]+)') | ForEach-Object { $_.Groups[1].Value }
        $broken = $links | Where-Object { -not (Test-Path (Join-Path $folder $_)) }
        $broken | Should -BeNullOrEmpty
    }
}

Describe 'Pipeline files' {
    It 'passes every template in <Name> the parameters it declares' -ForEach $yamlFiles {
        foreach ($reference in Get-TemplateReference (Get-Content $Path -Raw | ConvertFrom-Yaml)) {
            $file = Resolve-Template $reference.Template $Path
            $file | Should -Exist
            $declared = @((Get-Content $file -Raw | ConvertFrom-Yaml)['parameters'])
            $passed = @(if ($reference.Parameters) { $reference.Parameters.Keys })
            $required = @($declared | Where-Object { $_ -and -not $_.Contains('default') } | ForEach-Object { $_['name'] })
            $passed | Where-Object { $_ -notin $declared.name } | Should -BeNullOrEmpty -Because "$($reference.Template) does not declare them"
            $required | Where-Object { $_ -notin $passed } | Should -BeNullOrEmpty -Because "$($reference.Template) requires them"
        }
    }

    It 'calls only scripts that exist in <Name>' -ForEach $yamlFiles {
        $scripts = [regex]::Matches((Get-Content $Path -Raw), 's/product/(\S+\.ps1)') | ForEach-Object { $_.Groups[1].Value }
        $scripts | Where-Object { -not (Test-Path (Join-Path $script:root $_)) } | Should -BeNullOrEmpty
    }

    It 'gives every stage, job and step in <Name> a name that says what it does' -ForEach $yamlFiles {
        Get-Unnamed (Get-Content $Path -Raw | ConvertFrom-Yaml) | Should -BeNullOrEmpty
    }

    It 'pins the product version in <Name>' -ForEach $pipelines {
        $product = (Get-Content $Path -Raw | ConvertFrom-Yaml)['resources']['repositories'] | Where-Object { $_['repository'] -eq 'product' }
        $product['ref'] | Should -Match '^refs/tags/v\d+\.\d+\.\d+$'
    }

    It 'starts one pipeline for a change in any settings folder' {
        $folders = (Get-ChildItem (Join-Path $script:root 'examples/contoso') -Directory).Name | Sort-Object
        $paths = foreach ($name in 'platform-provision', 'new-solution/deploy') {
            (Get-Content (Join-Path $script:root "client-template/pipelines/$name.yml") -Raw | ConvertFrom-Yaml)['trigger']['paths']['include']
        }
        $paths -replace '/SolutionName/\*$' | Sort-Object | Should -Be $folders
    }

    It 'never applies or deploys from a pull request' {
        $path = Join-Path $script:root 'client-template/pipelines/pr-validate.yml'
        (Get-TemplateReference (Get-Content $path -Raw | ConvertFrom-Yaml)).Template | Sort-Object |
            Should -Be '../variables.yml', 'templates/stages/check-solutions.yml@product', 'templates/stages/plan.yml@product', 'templates/stages/validate.yml@product'
    }

    It 'stops at deletions after the merge, and only shows them in a pull request' {
        $allowed = foreach ($name in 'platform-provision.yml', 'pr-validate.yml') {
            $pipeline = Get-Content (Join-Path $script:root "client-template/pipelines/$name") -Raw | ConvertFrom-Yaml
            (Get-TemplateReference $pipeline | Where-Object Template -EQ 'templates/stages/plan.yml@product').Parameters['allowDelete']
        }
        $allowed | Should -Be '${{ parameters.allowDelete }}', $true
        $form = (Get-Content (Join-Path $script:root 'client-template/pipelines/platform-provision.yml') -Raw | ConvertFrom-Yaml)['parameters']
        ($form | Where-Object { $_['name'] -eq 'allowDelete' })['default'] | Should -BeFalse
    }

    It 'saves the state after an error too, but only with the lock' {
        $steps = @(Get-Step (Get-Content (Join-Path $script:root 'templates/steps/terraform.yml') -Raw | ConvertFrom-Yaml)['steps'])
        $actions = $steps | ForEach-Object { "$($_['inputs'].arguments)" -match '-(Action|Command) (\S+)' ? $Matches[2] : $null }
        $actions | Where-Object { $_ } | Should -Be 'Init', 'Get', 'Lock', '${{', 'Save', '${{', '${{'
        ($steps | Where-Object { $_['inputs'].arguments -match '-Action Save' })['condition'] | Should -Be "and(succeededOrFailed(), eq(variables.stateIsLocked, 'true'))"
    }

    It 'applies only through an environment that can require approval' {
        $stage = (Get-Content (Join-Path $script:root 'templates/stages/apply.yml') -Raw | ConvertFrom-Yaml)['stages'][0]
        $stage['dependsOn'] | Should -Be 'Plan'
        foreach ($job in $stage['jobs']) {
            $job.Contains('deployment') | Should -BeTrue
            $job['environment'] | Should -Be '${{ parameters.approvalEnvironment }}'
        }
    }
}

Describe 'Terraform code' {
    BeforeAll {
        $schema = Get-Content (Join-Path $PSScriptRoot '../configuration/schemas/environment.schema.json') -Raw | ConvertFrom-Json -AsHashtable
        $settings = $schema.properties.organizationSettings.properties.Keys.ToLowerInvariant() | Sort-Object
        $code = Get-Content (Join-Path $PSScriptRoot '../terraform/environments.tf') -Raw
    }

    It 'sends every setting of an environment that the schema allows' {
        [regex]::Matches($code, '(?<!\w)settings\.([a-z0-9]+)\b') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique | Should -Be $settings
    }

    It 'has the same settings in the block <Block> as the script for what Terraform leaves out' -ForEach @(
        @{ Block = 'features'; Variable = 'featureNames' }
        @{ Block = 'security'; Variable = 'managedEnvironmentNames' }
    ) {
        . (Join-Path $PSScriptRoot '../scripts/pipeline/PowerPlatformApi.ps1')
        $list = [regex]::Match($code, "(?s)$Block\s+= \[.*?\]").Value
        [regex]::Matches($list, '"(\w+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object |
            Should -Be ((Get-Variable $Variable -ValueOnly).ToLowerInvariant() | Sort-Object)
    }
}
