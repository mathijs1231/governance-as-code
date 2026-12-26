BeforeDiscovery {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $documents = Get-ChildItem $root -Recurse -Filter '*.md' | ForEach-Object {
        @{ Name = [System.IO.Path]::GetRelativePath($root, $_.FullName); Path = $_.FullName }
    }
    $pipelines = Get-ChildItem (Join-Path $root 'client-template/pipelines') -Filter '*.yml' | ForEach-Object {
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

    function Resolve-Template {
        param([string] $Template, [string] $From)

        if ($Template.EndsWith('@product')) { Join-Path $script:root ($Template -replace '@product$') }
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

    It 'pins the product version in <Name>' -ForEach $pipelines {
        $product = (Get-Content $Path -Raw | ConvertFrom-Yaml)['resources']['repositories'] | Where-Object { $_['repository'] -eq 'product' }
        $product['ref'] | Should -Match '^refs/tags/v\d+\.\d+\.\d+$'
    }

    It 'starts the pipeline for a change in any settings folder' {
        $pipeline = Get-Content (Join-Path $script:root 'client-template/pipelines/platform-provision.yml') -Raw | ConvertFrom-Yaml
        $folders = (Get-ChildItem (Join-Path $script:root 'examples/contoso') -Directory).Name | Sort-Object
        $pipeline['trigger']['paths']['include'] | Sort-Object | Should -Be $folders
    }

    It 'never applies from a pull request' {
        $path = Join-Path $script:root 'client-template/pipelines/pr-validate.yml'
        (Get-TemplateReference (Get-Content $path -Raw | ConvertFrom-Yaml)).Template | Should -Not -Contain 'templates/stages/apply.yml@product'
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
    It 'has a block for every setting of an environment that the schema allows' {
        $schema = Get-Content (Join-Path $PSScriptRoot '../configuration/schemas/environment.schema.json') -Raw | ConvertFrom-Json -AsHashtable
        $code = Get-Content (Join-Path $PSScriptRoot '../terraform/environments.tf') -Raw
        $blocks = [regex]::Match($code, '(?s)setting_blocks = \{.*?settings_of_group').Value
        [regex]::Matches($blocks, '"(\w+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object |
            Should -Be @($schema.properties.organizationSettings.properties.Keys.ToLowerInvariant() | Sort-Object)

        $check = Get-Content (Join-Path $PSScriptRoot '../scripts/validation/Test-Configuration.ps1') -Raw
        foreach ($block in @{ features = 'featureSettings'; security = 'managedEnvironmentSettings' }.GetEnumerator()) {
            $pattern = [regex]::Match($check, "(?m)^\`$$($block.Value) = '(.+)'").Groups[1].Value
            $names = [regex]::Matches([regex]::Match($blocks, "(?s)$($block.Key)\s+= \[.*?\]").Value, '"(\w+)"') | ForEach-Object { $_.Groups[1].Value }
            $schema.properties.organizationSettings.properties.Keys.ToLowerInvariant() -match $pattern | Sort-Object |
                Should -Be @($names | Sort-Object) -Because "the check must know the settings of the block $($block.Key)"
        }
    }
}
