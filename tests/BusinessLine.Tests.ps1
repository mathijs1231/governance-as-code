# Business lines: the file, how it is combined with the blueprint, and the checks on the result.
BeforeAll {
    Import-Module powershell-yaml
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:expand = Join-Path $root 'scripts/configuration/Expand-BusinessLine.ps1'
    $script:newLine = Join-Path $root 'scripts/configuration/New-BusinessLine.ps1'
    $script:newSet = Join-Path $root 'scripts/configuration/New-EnvironmentSet.ps1'
    $script:check = Join-Path $root 'scripts/validation/Test-Configuration.ps1'

    # A copy of the client template with one business line. Change is YAML that is added to its file.
    function New-Client {
        param([string] $Change, [string] $Stages = 'dev, test, prod')

        $copy = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item (Join-Path $script:root 'client-template') $copy -Recurse
        $null = New-Item (Join-Path $copy 'business-lines') -ItemType Directory
        Set-Line $copy finance "purpose: Finance apps`nowner: jdoe@contoso.com`nstages: [$Stages]`n$Change"
        $copy
    }

    function Set-Line {
        param([string] $Client, [string] $Name, [string] $Text)

        Set-Content (Join-Path $Client "business-lines/$Name.yaml") $Text
    }

    function Edit-File {
        param([string] $Path, [string] $Old, [string] $New)

        $text = Get-Content $Path -Raw
        if (-not $text.Contains($Old)) { throw "Test setup: '$Old' is not in $Path." }
        Set-Content $Path $text.Replace($Old, $New) -NoNewline
    }

    function Remove-ConnectorPolicy {
        param([string] $Client)

        $blueprint = Join-Path $Client 'configuration/blueprint.yaml'
        (Get-Content $blueprint -Raw) -replace '(?m)^    advancedConnectorPolicy:\n(      .*\n?)+' | Set-Content $blueprint -NoNewline
    }

    # Returns the folder with the combined settings.
    function Get-Combined {
        param([string] $Client)

        $result = Join-Path $TestDrive ([guid]::NewGuid())
        & $script:expand -ConfigurationRoot $Client -Destination $result 6>$null
        $result
    }

    function Read-Yaml {
        param([string] $Folder, [string] $Path)

        Get-Content (Join-Path $Folder $Path) -Raw | ConvertFrom-Yaml
    }

    # Returns each file with a hash of its content.
    function Get-Hash {
        param([string] $Folder)

        Get-ChildItem $Folder -Recurse -File | ForEach-Object { "$([System.IO.Path]::GetRelativePath($Folder, $_.FullName).Replace('\', '/')) $((Get-FileHash $_).Hash)" } | Sort-Object
    }

    function Invoke-Check {
        param([string] $Client)

        $output = [System.Collections.Generic.List[string]]::new()
        $failed = $false
        try { & $script:check -ConfigurationRoot $Client -AsOf 2027-01-01 6>&1 | ForEach-Object { $output.Add("$_") } } catch { $failed = $true; $output.Add("$_") }
        [pscustomobject]@{ Failed = $failed; Output = $output -join "`n" }
    }

    $script:tenantPolicy = @(
        'name: GaC-Tenant', 'baseline: true', 'defaultClassification: blocked', 'scope:', '  type: AllEnvironments'
        'connectorGroups:', '  business: [shared_office365]', 'customConnectorPatterns:', "  - pattern: '*'", '    classification: blocked'
    ) -join "`n"
}

Describe 'Expand-BusinessLine.ps1' {
    It 'gives the same files as New-EnvironmentSet.ps1, so an existing set can become a business line' {
        $client = New-Client
        $byHand = New-Client
        Remove-Item (Join-Path $byHand 'business-lines') -Recurse
        & $newSet -ConfigurationRoot $byHand -Name finance -Purpose 'Finance apps' -Owner jdoe@contoso.com -Stage dev, test, prod 6>$null
        Get-Hash (Get-Combined $client) | Should -Be (Get-Hash (Get-Combined $byHand))
    }

    It 'changes nothing in the repository, and gives the same result every time' {
        $client = New-Client
        $before = Get-Hash $client
        Get-Hash (Get-Combined $client) | Should -Be (Get-Hash (Get-Combined $client))
        Get-Hash $client | Should -Be $before
    }

    It 'only copies the settings when there are no business lines' {
        $template = Join-Path $root 'client-template'
        $expected = Get-Hash $template | Where-Object { $_ -match '^(configuration|dlp|environments|policies)/' }
        Get-Hash (Get-Combined $template) | Should -Be $expected
    }

    It 'follows a change of the blueprint' {
        $client = New-Client
        Edit-File (Join-Path $client 'configuration/blueprint.yaml') 'auditretentionperiodv2: 365' 'auditretentionperiodv2: 400'
        (Read-Yaml (Get-Combined $client) 'environments/finance-prod.yaml').organizationSettings.auditretentionperiodv2 | Should -Be 400
    }

    It 'puts the settings of the business line on top of the standard' {
        $client = New-Client @'
groupRules:
  nonprod:
    managedEnvironment:
      overrides:
        maxLimitUserSharing: 5
    backupRetentionDays: 21
environmentSettings:
  prod:
    organizationSettings:
      auditretentionperiodv2: 2555
'@
        $combined = Get-Combined $client
        $group = (Read-Yaml $combined 'configuration/environment-groups/finance-nonprod.yaml').groups[0]
        $group.managedEnvironment.overrides.maxLimitUserSharing | Should -Be 5
        $group.managedEnvironment.profile | Should -Be 'standard' -Because 'the business line does not change it'
        $group.backupRetentionDays | Should -Be 21
        (Read-Yaml $combined 'configuration/environment-groups/finance-prod.yaml').groups[0].backupRetentionDays | Should -Be 28
        $settings = (Read-Yaml $combined 'environments/finance-prod.yaml').organizationSettings
        $settings.auditretentionperiodv2 | Should -Be 2555
        $settings.isauditenabled | Should -BeTrue
        (Read-Yaml $combined 'environments/finance-dev.yaml').organizationSettings.auditretentionperiodv2 | Should -Be 90
    }

    It 'allows and blocks connectors for one business line only' {
        $client = New-Client "connectors:`n  allow: [shared_sql, '@set:files']`n  block: [shared_rss]"
        Set-Line $client hr "purpose: HR apps`nowner: jdoe@contoso.com`nstages: [dev, prod]"
        $null = New-Item (Join-Path $client 'dlp/connector-groups') -ItemType Directory
        Set-Content (Join-Path $client 'dlp/connector-groups/files.yaml') "description: Files`nconnectors: [shared_sql, shared_azureblob]"

        $combined = Get-Combined $client
        foreach ($group in 'nonprod', 'prod') {
            (Read-Yaml $combined "policies/advanced-connector-policies/finance-$group.yaml").allowedConnectors.connector | Should -Contain 'shared_azureblob'
            (Read-Yaml $combined "policies/advanced-connector-policies/hr-$group.yaml").allowedConnectors.connector | Should -Not -Contain 'shared_azureblob'
            $connectors = (Read-Yaml $combined "dlp/policies/finance-$group.yaml").connectorGroups
            $connectors.Keys | Should -Be 'blocked' -Because 'one connector in business could not be used together with the others'
            $connectors.blocked | Should -Be 'Http', 'HttpRequestReceived', 'HttpWebhook' -Because 'the advanced connector policy blocks shared_rss'
        }
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'moves connectors in a data policy that lists them' {
        $client = New-Client "connectors:`n  allow: [shared_sql, shared_azureblob]`n  block: [shared_rss]"
        Set-Line $client hr "purpose: HR apps`nowner: jdoe@contoso.com`nstages: [dev, prod]"
        $blueprint = Join-Path $client 'configuration/blueprint.yaml'
        Edit-File $blueprint 'defaultClassification: nonBusiness' 'defaultClassification: blocked'
        Edit-File $blueprint 'blocked: [Http, HttpRequestReceived, HttpWebhook]' "nonBusiness: [shared_rss, shared_azureblob]`n        business: [shared_teams]"
        Remove-ConnectorPolicy $client

        $combined = Get-Combined $client
        foreach ($group in 'nonprod', 'prod') {
            $connectors = (Read-Yaml $combined "dlp/policies/finance-$group.yaml").connectorGroups
            $connectors.business | Where-Object { $_ -in 'shared_sql', 'shared_azureblob' } | Should -Be 'shared_sql', 'shared_azureblob'
            $connectors.Keys | Should -Not -Contain 'nonBusiness' -Because 'one connector is now business and the other blocked'
            $connectors.blocked | Should -Be 'shared_rss'
            (Read-Yaml $combined "dlp/policies/hr-$group.yaml").connectorGroups.business | Should -Not -Contain 'shared_sql'
        }
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'blocks a connector of Microsoft 365 with the connector policy of the group' {
        $client = New-Client "connectors:`n  block: [shared_teams]" -Stages prod
        $combined = Get-Combined $client
        (Read-Yaml $combined 'policies/advanced-connector-policies/finance-prod.yaml').allowedConnectors.connector | Should -Not -Contain 'shared_teams'
        (Read-Yaml $combined 'dlp/policies/finance-prod.yaml').connectorGroups.blocked | Should -Not -Contain 'shared_teams' -Because 'a data policy cannot block it'
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'leaves all business lines out of a policy with exceptBusinessLines' {
        $client = New-Client "connectors:`n  allow: [shared_sql]" -Stages dev
        Set-Line $client hr "purpose: HR apps`nowner: jdoe@contoso.com`nstages: [prod]"
        $file = Join-Path $client 'dlp/policies/tenant.yaml'
        Set-Content $file $tenantPolicy.Replace('AllEnvironments', "AllEnvironments`n  exceptBusinessLines: true")
        $scope = (Read-Yaml (Get-Combined $client) 'dlp/policies/tenant.yaml').scope
        $scope.type | Should -Be 'ExceptEnvironments'
        $scope.environmentGroups | Should -Be 'finance-nonprod', 'hr-prod'
        $result = Invoke-Check $client
        $result.Failed | Should -BeFalse -Because $result.Output
        $result.Output | Should -Not -Match 'GAC004'

        Remove-Item (Join-Path $client 'business-lines') -Recurse
        (Read-Yaml (Get-Combined $client) 'dlp/policies/tenant.yaml').scope.type | Should -Be 'AllEnvironments'
    }
}

Describe 'Test-Configuration.ps1 with a business line' {
    It 'names the file to change when a combined setting is wrong' {
        $client = New-Client "groupRules:`n  prod:`n    managedEnvironment:`n      profile: nope"
        $result = Invoke-Check $client
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*group 'finance-prod' uses profile 'nope'*(from business-lines/finance.yaml and configuration/blueprint.yaml)*"
    }

    It 'lets an extra environment join the groups of a business line' {
        $client = New-Client "connectors:`n  allow: [shared_sql]"
        & $newSet -ConfigurationRoot $client -Name lab -Purpose 'Tests' -Owner jdoe@contoso.com -Stage dev -SharedGroup finance 6>$null
        (Read-Yaml $client 'environments/lab-dev.yaml').environmentGroup | Should -Be 'finance-nonprod'
        Join-Path $client 'dlp/policies' | Get-ChildItem | Select-Object -ExpandProperty Name | Should -Be 'sandbox-baseline.yaml'
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'uses the environment group that is already there, and does not change its connectors' {
        $client = New-Client -Stages 'test, prod'
        & $newSet -ConfigurationRoot $client -Name tmp -Purpose 'Tests' -Owner jdoe@contoso.com -Stage dev 6>$null
        foreach ($file in Get-ChildItem $client -Recurse -Filter 'tmp-*.yaml') {
            (Get-Content $file -Raw).Replace('tmp', 'finance').Replace('TMP', 'FINANCE') | Set-Content (Join-Path $file.DirectoryName $file.Name.Replace('tmp', 'finance')) -NoNewline
            Remove-Item $file
        }
        $before = Get-Hash (Join-Path $client 'dlp')
        (Invoke-Check $client).Failed | Should -BeFalse
        (Get-Hash (Join-Path (Get-Combined $client) 'dlp')) | Where-Object { $_ -notlike 'policies/finance-prod.yaml*' } | Should -Be $before

        Add-Content (Join-Path $client 'business-lines/finance.yaml') 'connectors: {allow: [shared_sql]}'
        (Invoke-Check $client).Output | Should -BeLike '*x business-lines/finance.yaml: connectors has no effect in test, because*'
    }

    It 'reports a policy for more environments that blocks an allowed connector' {
        $client = New-Client "connectors:`n  allow: [shared_sql]"
        Set-Content (Join-Path $client 'dlp/policies/tenant.yaml') $tenantPolicy
        $result = Invoke-Check $client
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*x business-lines/finance.yaml: connector 'shared_sql' stays blocked, because dlp/policies/tenant.yaml*"
    }

    It 'does not let business lines out of the baseline without a policy that blocks the rest' {
        $client = New-Client
        Set-Content (Join-Path $client 'dlp/policies/tenant.yaml') $tenantPolicy.Replace('AllEnvironments', "AllEnvironments`n  exceptBusinessLines: true")
        (Invoke-Check $client).Output | Should -Not -Match 'GAC004' -Because 'the advanced connector policies block the rest'

        Remove-ConnectorPolicy $client
        (Invoke-Check $client).Output | Should -BeLike '*GAC004 dlp/policies/finance-prod.yaml: the baseline leaves out the business lines*'
    }

    It 'rejects a connector that a data policy cannot block, in a group without an advanced connector policy' {
        $client = New-Client 'connectors: {block: [shared_teams]}'
        Remove-ConnectorPolicy $client
        (Invoke-Check $client).Output | Should -BeLike "*x business-lines/finance.yaml: connector 'shared_teams' cannot be blocked*group nonprod and prod*"
    }

    It 'rejects <Name>' -ForEach @(
        @{ Name = 'a connector that no business line may allow'; Change = 'connectors: {allow: [shared_gmail]}'; Expected = "connector 'shared_gmail' is in neverAllowConnectors*" }
        @{ Name = 'a connector that is allowed and blocked'; Change = 'connectors: {allow: [shared_sql], block: [shared_sql]}'; Expected = "connector 'shared_sql' is in both*" }
        @{ Name = 'a list of connectors without a file'; Change = "connectors: {allow: ['@set:nope']}"; Expected = "'@set:nope' has no file*" }
        @{ Name = 'rules for a group it does not have'; Change = 'groupRules: {acc: {backupRetentionDays: 7}}'; Expected = 'groupRules.acc has no effect*nonprod, prod.*' }
        @{ Name = 'another key for a group'; Change = 'groupRules: {prod: {key: other}}'; Expected = '*key*' }
        @{ Name = 'settings for a stage it does not have'; Change = 'environmentSettings: {acc: {administrationMode: true}}'; Expected = 'environmentSettings.acc has no effect*' }
        @{ Name = 'another group for an environment'; Change = 'environmentSettings: {dev: {environmentGroup: developers}}'; Expected = '*environmentGroup*' }
        @{ Name = 'a property that does not exist'; Change = 'colour: blue'; Expected = '*colour*' }
        @{ Name = 'a file that is not valid YAML'; Change = 'broken: ['; Expected = 'not valid YAML*' }
    ) {
        $result = Invoke-Check (New-Client $Change)
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*x business-lines/finance.yaml: $Expected"
        $result.Output | Should -BeLike '*problem(s) in the business lines or their standard.*'
    }

    It 'rejects a name that does not fit in a URL, and environments that already have a file' {
        $client = New-Client
        Set-Line $client HR_1 "purpose: x`nowner: jdoe@contoso.com`nstages: [dev]"
        Set-Content (Join-Path $client 'environments/finance-dev.yaml') 'displayName: x'
        $output = (Invoke-Check $client).Output
        $output | Should -BeLike "*x business-lines/HR_1.yaml: Name 'HR_1'*"
        $output | Should -BeLike '*x business-lines/finance.yaml: environments/finance-dev.yaml already exists*'
    }

    It 'reports a blueprint that is <Name>' -ForEach @(
        @{ Name = 'missing'; Change = { Remove-Item $args[0] }; Expected = 'x configuration/blueprint.yaml is missing*' }
        @{ Name = 'not valid'; Change = { Add-Content $args[0] 'colour: blue' }; Expected = 'x configuration/blueprint.yaml: *colour*' }
    ) {
        $client = New-Client
        & $Change (Join-Path $client 'configuration/blueprint.yaml')
        (Invoke-Check $client).Output | Should -BeLike "*$Expected"
    }

    It 'leaves no temporary files behind' {
        $client, $broken = (New-Client), (New-Client 'colour: blue')
        $name = $IsWindows ? 'TMP' : 'TMPDIR'
        $saved = [Environment]::GetEnvironmentVariable($name)
        $temporary = New-Item (Join-Path $TestDrive 'temporary') -ItemType Directory
        [Environment]::SetEnvironmentVariable($name, $temporary.FullName)
        try { foreach ($folder in $client, $broken) { $null = Invoke-Check $folder } }
        finally { [Environment]::SetEnvironmentVariable($name, $saved) }
        Get-ChildItem $temporary -Filter 'settings-*' | Should -BeNullOrEmpty
    }
}

Describe 'Settings of a group for all its environments' {
    BeforeEach {
        $script:client = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item (Join-Path $root 'examples/contoso') $client -Recurse

        # Adds environmentSettings to the first group, which has DEV, TEST and a sandbox.
        function Set-GroupSetting {
            param([string] $Yaml)

            Edit-File (Join-Path $client 'configuration/environment-groups.yaml') "      profile: standard`n" "      profile: standard`n    environmentSettings: $Yaml`n"
        }
    }

    It 'gives them to every environment in the group, and to no other' {
        Set-GroupSetting '{ updateCadence: Frequent, organizationSettings: { maxuploadfilesize: 1048576, blockedattachments: exe;dll }, otherSettings: { profile: standard, overrides: { dataverse: { numbergroupformat: "3" } } } }'
        $combined = Get-Combined $client
        foreach ($path in 'environments/dev.yaml', 'environments/test.yaml', 'environments/sandboxes/sbx-jdoe.yaml') {
            $data = Read-Yaml $combined $path
            $data.updateCadence | Should -Be 'Frequent'
            $data.organizationSettings.maxuploadfilesize | Should -Be 1048576
            $data.otherSettings.profile | Should -Be 'standard'
            $data.otherSettings.overrides.dataverse.numbergroupformat | Should -BeOfType [string]
        }
        (Read-Yaml $combined 'environments/dev.yaml').organizationSettings.auditretentionperiodv2 | Should -Be 90 -Because 'the group does not set it'
        (Read-Yaml $combined 'environments/sandboxes/sbx-jdoe.yaml').lifecycle.expiresOn | Should -Be '2099-12-31'
        foreach ($path in 'environments/acc.yaml', 'environments/prod.yaml', 'environments/_tenant.yaml') {
            Get-Content (Join-Path $combined $path) -Raw | Should -BeExactly (Get-Content (Join-Path $client $path) -Raw)
        }
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'lets the group decide, and refuses another value in the file of an environment' {
        Set-GroupSetting '{ organizationSettings: { isauditenabled: true, auditretentionperiodv2: 30 } }'
        (Read-Yaml (Get-Combined $client) 'environments/dev.yaml').organizationSettings.auditretentionperiodv2 | Should -Be 30
        $result = Invoke-Check $client
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*x environments/dev.yaml: organizationSettings.auditretentionperiodv2 belongs to environment group 'agents-nonprod'*different.*"
        $result.Output | Should -BeLike "*! environments/dev.yaml: organizationSettings.isauditenabled belongs to environment group 'agents-nonprod'*Remove it here.*"
    }

    It 'refuses a setting that the group already has as a rule, and one that does not exist' {
        Set-GroupSetting "{ organizationSettings: { aipromptsenabled: true } }`n    otherRules: { CopilotEnablePrompts: { AiPromptsEnabled: true } }"
        $output = (Invoke-Check $client).Output
        $output | Should -BeLike "*x configuration/environment-groups: group 'agents-nonprod' has aipromptsenabled in both otherRules and environmentSettings.*"
        $output | Should -Not -BeLike '*environments/dev.yaml: organizationSettings.aipromptsenabled*'

        Edit-File (Join-Path $client 'configuration/environment-groups.yaml') '{ aipromptsenabled: true }' '{ isauditenable: true }'
        (Invoke-Check $client).Output | Should -BeLike '*x configuration/environment-groups.yaml:*isauditenable*'
    }

    It 'can name developer environments after their owners, and refuses <Name>' -ForEach @(
        @{ Name = 'another name'; Change = "`ndisplayName: Mine"; Expected = "displayName belongs to environment group 'developers'*different.*" }
        @{ Name = 'an environment without an owner in Entra'; Change = "`ntype: Sandbox"; Expected = 'displayName*cannot have {ownerDisplayName}*' }
        @{ Name = 'a group that does not set the name'; Change = "`nenvironmentGroup: agents-nonprod"; Expected = 'displayName is missing*' }
    ) {
        $groups = Join-Path $client 'configuration/environment-groups'
        $null = New-Item $groups -ItemType Directory
        Set-Content (Join-Path $groups 'developers.yaml') @'
groups:
  - key: developers
    displayName: Developers
    description: Used by the tests
    managedEnvironment: { profile: standard }
    environmentSettings: { displayName: 'DEV-{ownerDisplayName}' }
'@
        foreach ($person in 'jdoe', 'asmith') {
            Set-Content (Join-Path $client "environments/$person.yaml") @"
description: Used by the tests
stage: dev
type: Developer
domain: contoso-$person
environmentGroup: developers
lifecycle: { owner: $person@contoso.com }
"@
        }
        # The example already has a developer environment of this person.
        Remove-Item (Join-Path $client 'environments/sandboxes/sbx-jdoe.yaml')
        (Read-Yaml (Get-Combined $client) 'environments/jdoe.yaml').displayName | Should -Be 'DEV-{ownerDisplayName}'
        $result = Invoke-Check $client
        $result.Output | Should -Not -BeLike '*x environments/*displayName*'

        $file = Join-Path $client 'environments/jdoe.yaml'
        $key = ($Change -split ':')[0].Trim()
        Set-Content $file (@(Get-Content $file | Where-Object { $_ -notlike "${key}:*" }) + $Change.Trim())
        $result = Invoke-Check $client
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*x environments/jdoe.yaml: $Expected"
    }

    It 'works for the group of a business line' {
        $client = New-Client 'groupRules: { prod: { environmentSettings: { organizationSettings: { maxuploadfilesize: 1048576 } } } }'
        $combined = Get-Combined $client
        (Read-Yaml $combined 'environments/finance-prod.yaml').organizationSettings.maxuploadfilesize | Should -Be 1048576
        (Read-Yaml $combined 'environments/finance-dev.yaml').organizationSettings.Keys | Should -Not -Contain 'maxuploadfilesize'
        (Invoke-Check $client).Failed | Should -BeFalse
    }
}

Describe 'New-BusinessLine.ps1' {
    BeforeEach {
        $script:client = New-Client
        $script:line = @{ ConfigurationRoot = $client; Name = 'hr'; Purpose = "HR: 'a' # b"; Owner = 'jdoe@contoso.com' }
    }

    It 'writes one file that the check accepts' {
        $before = Get-Hash $client
        & $newLine @line -Stage prod, dev 6>$null
        $added = Get-Hash $client | Where-Object { $_ -notin $before }
        $added | Should -HaveCount 1
        $added | Should -BeLike 'business-lines/hr.yaml *'
        $data = Read-Yaml $client 'business-lines/hr.yaml'
        $data.purpose | Should -Be "HR: 'a' # b"
        $data.stages | Should -Be 'dev', 'prod'
        (Invoke-Check $client).Failed | Should -BeFalse
    }

    It 'adds stages to <Name>, and leaves the rest as it is' -ForEach @(
        @{ Name = 'a list on one line'; Stages = 'stages: [dev, prod] # agreed'; Expected = 'stages: [dev, test, prod] # agreed' }
        @{ Name = 'a list with one item on each line'; Stages = "stages:`n  - dev # first`n  - prod"; Expected = "stages:`n  - test`n  - dev # first`n  - prod" }
    ) {
        $text = "# About HR`npurpose: HR apps`n$Stages`nowner: asmith@contoso.com # since May"
        Set-Line $client hr $text
        & $newLine @line -Stage dev, test 6>$null
        (Get-Content (Join-Path $client 'business-lines/hr.yaml') -Raw).TrimEnd() | Should -Be $text.Replace($Stages, $Expected)
    }

    It 'refuses <Name> and writes nothing' -ForEach @(
        @{ Name = 'stages that are there'; With = @{ Name = 'finance'; Stage = 'dev', 'prod' }; Expected = 'business-lines/finance.yaml already has dev, prod*' }
        @{ Name = 'a name that does not fit in a URL'; With = @{ Name = 'HR_1' }; Expected = "Name 'HR_1'*" }
        @{ Name = 'an owner without an address'; With = @{ Owner = 'jdoe' }; Expected = "Owner 'jdoe'*" }
    ) {
        $before = Get-Hash $client
        foreach ($key in $With.Keys) { $line[$key] = $With[$key] }
        { & $newLine @line 6>$null } | Should -Throw $Expected
        Get-Hash $client | Should -Be $before
    }
}
