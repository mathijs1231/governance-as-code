# Runs the export against a local Git repository, a simulated tenant and a simulated Azure DevOps.
BeforeAll {
    Import-Module powershell-yaml
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:variables = @{
        SYSTEM_ACCESSTOKEN = 'token'; SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'; SYSTEM_TEAMPROJECTID = 'project'
        BUILD_REPOSITORY_ID = 'repository'; BUILD_SOURCEBRANCH = 'refs/heads/main'; BUILD_BUILDID = '7'; BUILD_REQUESTEDFOR = 'Jane Doe'
    }
    $script:saved = @{}
    foreach ($name in $variables.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $variables[$name])
    }

    # Stands in for the Azure CLI, which is not on every computer.
    function az { "token for $($args[$args.IndexOf('--resource') + 1])" }

    function Get-Response {
        param([string] $Uri)

        $path = $Uri -replace '\?.*$'
        if ($path -in $refused) {
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', [System.Net.Http.HttpResponseMessage]::new('Forbidden'))
        }
        if (-not $tenant.Contains($path)) { throw "Unexpected request: $Uri" }
        # The same conversion as for a real response.
        ConvertTo-Json $tenant[$path] -Depth 20 | ConvertFrom-Json
    }

    # Runs the same steps as templates/stages/export-settings.yml, each of them as a separate call.
    function Invoke-Export {
        param([switch] $AddToFiles)

        $export = Join-Path $root 'scripts/pipeline/Export-Settings.ps1'
        $for = @{ ConfigurationRoot = $client; WorkDirectory = Join-Path $TestDrive "$([guid]::NewGuid())" }
        $file = "$($for.WorkDirectory)/pull-request.json"
        & $export -Action Groups @for 6>$null
        & $export -Action Environments @for 6>$null
        git -C $client status --porcelain | Should -BeNullOrEmpty -Because 'everything is read before the first file changes'
        $log = & $export -Action Write @for -PullRequestFile $file -AddToFiles:$AddToFiles 6>&1
        if ("$log" -match 'variable=settingsAdded\]true') { & (Join-Path $root 'scripts/validation/Test-Configuration.ps1') -ConfigurationRoot $client 6>$null }
        & (Join-Path $root 'scripts/pipeline/New-PullRequest.ps1') -ConfigurationRoot $client -PullRequestFile $file 6>$null 2>$null
    }

    function Get-Exported {
        param([string] $Path)

        git -C $remote show "export-settings/7:$Path" | Out-String | ConvertFrom-Yaml
    }

    function Get-ExportedText {
        param([string] $Path)

        (git -C $remote show "export-settings/7:$Path") -join "`n"
    }
}

AfterAll {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}

Describe 'Export-Settings.ps1' {
    BeforeEach {
        $script:client = Join-Path $TestDrive "$([guid]::NewGuid())"
        Copy-Item (Join-Path $root 'examples/contoso') $client -Recurse
        $script:remote = "$client.git"
        git init --quiet --bare $remote
        git -C $client init --quiet --initial-branch main
        git -C $client remote add origin $remote
        git -C $client add --all
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'Start'
        git -C $client push --quiet origin main 2>$null

        $bap = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform'
        $api = 'https://api.powerplatform.com'
        $prodGroup = '10000000-0000-0000-0000-000000000001'
        $handMadeGroup = '20000000-0000-0000-0000-000000000002'
        $dev = 'aaaaaaaa-0000-0000-0000-000000000001'
        $prod = 'bbbbbbbb-0000-0000-0000-000000000002'
        $other = 'cccccccc-0000-0000-0000-000000000003'
        $script:refused = @()

        $environments = @(
            @{
                name = $dev; location = 'europe'
                properties = @{
                    displayName = 'CON-AGENTS-DEV'; description = 'Development'; environmentSku = 'Sandbox'; bingChatEnabled = $false; m365Enabled = $false
                    copilotPolicies = @{ crossGeoCopilotDataMovementEnabled = $true }; updateCadence = @{ id = 'Frequent' }
                    governanceConfiguration = @{ protectionLevel = 'Basic' }; states = @{ runtime = @{ id = 'Enabled' } }
                    linkedEnvironmentMetadata = @{ instanceUrl = 'https://contoso-agents-dev.crm4.dynamics.com/'; domainName = 'contoso-agents-dev'; baseLanguage = 1033; backgroundOperationsState = 'Enabled' }
                }
            }
            @{
                name = $prod; location = 'europe'
                properties = @{
                    displayName = 'CON-AGENTS-PROD'; environmentSku = 'Production'; bingChatEnabled = $true; m365Enabled = $true
                    copilotPolicies = @{ crossGeoCopilotDataMovementEnabled = $true }; updateCadence = @{ id = 'Moderate' }
                    parentEnvironmentGroup = @{ id = $prodGroup }; states = @{ runtime = @{ id = 'AdminMode' } }
                    governanceConfiguration = @{ protectionLevel = 'Standard'; settings = @{ extendedSettings = @{ 'bot-limitSharingMode' = 'noLimit'; maxLimitUserSharing = '0' } } }
                    linkedEnvironmentMetadata = @{ instanceUrl = 'https://contoso-agents-prod.crm4.dynamics.com/'; domainName = 'contoso-agents-prod'; baseLanguage = 1033; backgroundOperationsState = 'Disabled' }
                }
            }
            # Two environments that are not in the files, with the same name. One has no Dataverse.
            @{ name = $other; location = 'europe'; properties = @{ displayName = 'Team site'; environmentSku = 'Trial' } }
            @{ name = "Default-$other"; location = 'europe'; properties = @{ displayName = 'Team site'; environmentSku = 'Default' } }
        )
        $organization = @{
            '@odata.etag' = 'W/"1"'; organizationid = $dev; versionnumber = 123456; _basecurrencyid_value = $dev; modifiedon = '2026-12-01T12:00:00Z'
            bingmapsapikey = 'not for the files'; name = 'contoso'; tokenexpiry = 3600; isauditenabled = $false; isreadauditenabled = $true
            auditretentionperiodv2 = 30; maxuploadfilesize = 5242880; plugintracelogsetting = 1; blockedattachments = "exe;dll;it's"; aipromptsenabled = $true
            enableipbasedfirewallrule = $false; isautosaveenabled = $true; allowediprangeforfirewall = $null
        }
        $settingList = @{
            SettingDetailCollection = @(
                @{ Name = 'appcopilotenabled'; Value = '2'; DataType = 0 }
                @{ Name = 'EnableCopilotAnswerControl'; Value = 'false'; DataType = 2 }
                @{ Name = 'NLGridSearchSetting'; Value = ''; DataType = 0 }
                @{ Name = 'SomethingNew'; Value = 'true'; DataType = 2 }
            )
        }
        $script:tenant = @{
            "$bap/environmentGroups"                                                       = @{
                value = @(
                    @{ id = $prodGroup; displayName = 'GaC Agents Production'; description = 'Production' }
                    @{ id = $handMadeGroup; displayName = 'Made by hand!'; description = '' }
                )
            }
            "$api/governance/environmentGroups/$prodGroup/ruleSets"                        = @{
                value = @(@{
                        parameters = @(
                            @{ type = 'Sharing'; resourceType = 'App'; value = @(@{ id = 'MaximumShareLimit'; value = '0' }) }
                            @{ type = 'Sharing'; resourceType = 'UsersBot'; value = @(@{ id = 'MaximumShareLimit'; value = '10' }) }
                            @{ type = 'GenerativeAISettings'; resourceType = 'NotSpecified'; value = @(@{ id = 'bingChatEnabled'; value = 'true' }, @{ id = 'crossGeoCopilotDataMovementEnabled'; value = 'true' }) }
                        )
                    })
            }
            "$api/governance/environmentGroups/$handMadeGroup/ruleSets"                    = ''
            "$api/governance/ruleBasedPolicies/environmentGroups/$prodGroup/assignments"     = @{ value = @(@{ policyId = 'p1' }) }
            "$api/governance/ruleBasedPolicies/environmentGroups/$handMadeGroup/assignments" = @{ value = @() }
            "$api/governance/ruleBasedPolicies/p1"                                         = @{
                ruleSets = @(
                    @{ id = 'ConnectorManagement'; version = '1.0'; inputs = @{
                            AllowedConnectorList = @(
                                @{ AllowedConnector = '/providers/Microsoft.PowerApps/apis/shared_teams'; AllowedActionsMode = 'AllAllowed'; AllowedConnectionTypesMode = 'AllAllowed' }
                                @{ AllowedConnector = '/providers/Microsoft.PowerApps/apis/shared_sharepointonline'; AllowedActionsMode = 'SomeAllowed'; AllowedActions = @('GetItems', 'GetItem') }
                            )
                        }
                    }
                    @{ id = 'CopilotEnablePrompts'; version = '1.0'; inputs = @{ AiPromptsEnabled = $true } }
                    @{ id = 'BlockUnmanagedCustomization'; version = '1.0'; inputs = @{ IsLockdownOfUnmanagedCustomizationEnabled = 'yes' } }
                    @{ id = 'NothingInHere'; version = '1.0'; inputs = @{ Value = $null } }
                    @{ id = 'Knowledge'; version = '1.0'; inputs = @{ Sites = @(@{ Url = 'https://contoso.com'; Access = 'Allow' }) } }
                )
            }
            "$bap/scopes/admin/environments"                                               = @{ value = $environments }
        }
        foreach ($environment in $environments) {
            $tenant["$bap/scopes/admin/environments/$($environment.name)"] = $environment
            $tenant["$api/environmentmanagement/environments/$($environment.name)/settings"] = @{ objectResult = @(@{ id = 'x'; tenantId = $dev; copilotStudio_ConnectedAgents = $true; powerApps_AllowCodeApps = $null }) }
        }
        foreach ($name in 'dev', 'prod') {
            $tenant["https://contoso-agents-$name.crm4.dynamics.com/api/data/v9.2/organizations"] = @{ value = @($organization) }
            $tenant["https://contoso-agents-$name.crm4.dynamics.com/api/data/v9.2/RetrieveSettingList()"] = $settingList
        }

        Mock Start-Sleep {}
        Mock Invoke-RestMethod { @{ pullRequestId = 12 } } -ParameterFilter { $Method -eq 'Post' }
        Mock Invoke-RestMethod {
            $host_ = ([uri]$Uri).GetLeftPart('Authority') -replace 'https://api.bap.microsoft.com', 'https://service.powerapps.com'
            if ($Headers.Authorization -ne "Bearer token for $host_") { throw "Wrong token for $Uri" }
            Get-Response $Uri
        } -ParameterFilter { $Method -ne 'Post' }
    }

    It 'opens a pull request with an overview and leaves main and the other files alone' {
        $main = git -C $remote rev-parse main
        Invoke-Export
        git -C $remote rev-parse main | Should -Be $main
        git -C $remote diff --name-only main export-settings/7 | Should -Be @(
            'inventory/environment-groups/agents-prod.yaml', 'inventory/environment-groups/made-by-hand.yaml'
            'inventory/environments/dev.yaml', 'inventory/environments/prod.yaml'
            'inventory/environments/team-site-default.yaml', 'inventory/environments/team-site.yaml'
        )
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and ($Body | ConvertFrom-Json).title -eq 'Save the current settings of the tenant' -and $Body -like '*Jane Doe*' -and $Body -notlike '*could not read*'
        }
    }

    It 'separates what the files can contain from the rest' {
        Invoke-Export
        $overview = Get-Exported 'inventory/environments/prod.yaml'
        $overview['file'] | Should -Be 'environments/prod.yaml'
        $overview['environmentGroup'] | Should -Be 'agents-prod'
        $overview['administrationMode'] | Should -BeTrue
        $overview['backgroundOperations'] | Should -BeFalse
        $overview['generativeAi']['bingSearch'] | Should -BeTrue
        $overview['organizationSettings']['appcopilotenabled'] | Should -Be 2
        $overview['organizationSettings']['EnableCopilotAnswerControl'] | Should -BeOfType [bool]
        $overview['organizationSettings'].Keys | Should -Not -Contain 'NLGridSearchSetting' -Because 'it has no value'
        $overview['otherSettings']['managedEnvironment']['bot-limitSharingMode'] | Should -Be 'noLimit'
        $overview['otherSettings']['powerPlatform'].Keys | Should -Be 'copilotStudio_ConnectedAgents'
        $overview['otherSettings']['dataverse'].Keys | Sort-Object | Should -Be 'auditretentionperiodv2', 'isautosaveenabled', 'name', 'tokenexpiry'
        $overview['otherSettings']['dataverseSettingList'].Keys | Should -Be 'SomethingNew'

        $group = Get-Exported 'inventory/environment-groups/agents-prod.yaml'
        $group['environments'] | Should -Be 'CON-AGENTS-PROD'
        $group['rules'].Keys | Sort-Object | Should -Be 'ConnectorManagement', 'GenerativeAISettings', 'Sharing (App)'
        $group['otherRules'].Keys | Sort-Object | Should -Be 'BlockUnmanagedCustomization', 'CopilotEnablePrompts', 'Knowledge', 'NothingInHere', 'Sharing (UsersBot)'
        $group['otherRules']['Sharing (UsersBot)']['MaximumShareLimit'] | Should -Be 10
    }

    It 'adds only what is missing to the files, and keeps their values and comments' {
        $file = Join-Path $client 'environments/dev.yaml'
        (Get-Content $file -Raw).Replace("  auditretentionperiodv2: 90`n", "  auditretentionperiodv2: 90 # required by audit`n`n# The rest`n") | Set-Content $file -NoNewline
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet --all -m 'Comments'
        Invoke-Export -AddToFiles

        $text = Get-ExportedText 'environments/dev.yaml'
        $text | Should -Match "auditretentionperiodv2: 90 # required by audit\n  isreadauditenabled: true\n"
        $text | Should -Match "\n\n# The rest\notherSettings:"
        $text | Should -Match "blockedattachments: 'exe;dll;it''s'"
        $data = Get-Exported 'environments/dev.yaml'
        $data['organizationSettings']['isauditenabled'] | Should -BeTrue -Because 'the file wins from the tenant'
        $data['organizationSettings'].Keys | Should -Not -Contain 'enableipbasedfirewallrule' -Because 'the environment is not managed'
        $data['updateCadence'] | Should -Be 'Frequent'
        $data['generativeAi'].Keys | Sort-Object | Should -Be 'bingSearch', 'microsoft365Services', 'moveDataAcrossRegions'

        $data = Get-Exported 'environments/prod.yaml'
        $data['organizationSettings']['enableipbasedfirewallrule'] | Should -BeFalse
        $data['generativeAi'].Keys | Should -Be 'microsoft365Services' -Because 'the group decides the other two'
        $data['organizationSettings'].Keys | Should -Contain 'plugintracelogsetting'
        $data['organizationSettings'].Keys | Should -Not -Contain 'aipromptsenabled' -Because 'the group decides that too'
    }

    It 'adds the rules of a group to that group only' {
        $file = Join-Path $client 'configuration/environment-groups.yaml'
        (Get-Content $file -Raw).TrimEnd() + "`n      Sharing (UsersBot):`n        MaximumShareLimit: 5 # agreed with HR`n`n# The end`n" | Set-Content $file -NoNewline
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet --all -m 'Rules'
        Invoke-Export -AddToFiles

        $before = (Get-Content (Join-Path $root 'examples/contoso/configuration/environment-groups.yaml') -Raw).TrimEnd()
        $text = Get-ExportedText 'configuration/environment-groups.yaml'
        $text.StartsWith($before) | Should -BeTrue -Because 'nothing that was there changes'
        $text | Should -Match "MaximumShareLimit: 5 # agreed with HR\n      CopilotEnablePrompts:\n"
        $text | Should -Match '\n\n# The end'
        $groups = (Get-Exported 'configuration/environment-groups.yaml')['groups']
        $groups[0].Keys | Should -Not -Contain 'otherRules'
        $groups[2]['generativeAi']['bingSearch'] | Should -BeTrue
        $groups[2]['backupRetentionDays'] | Should -Be 28
        $groups[2]['otherRules'].Keys | Sort-Object | Should -Be 'BlockUnmanagedCustomization', 'CopilotEnablePrompts', 'Knowledge', 'Sharing (AuthoringBot)', 'Sharing (UsersBot)'
        $groups[2]['otherRules']['BlockUnmanagedCustomization']['IsLockdownOfUnmanagedCustomizationEnabled'] | Should -BeFalse -Because 'the file wins from the tenant'
        $groups[2]['otherRules']['CopilotEnablePrompts']['AiPromptsEnabled'] | Should -BeOfType [bool]
        $groups[2]['otherRules']['Knowledge']['Sites'][0]['Access'] | Should -Be 'Allow'
        $groups[2]['otherRules']['Sharing (UsersBot)']['MaximumShareLimit'] | Should -Be 5 -Because 'the file wins from the tenant'
    }

    It 'adds rules to a group in the middle of a list, and names what it leaves out' {
        $tenant['https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/environmentGroups'].value[0].displayName = 'GaC Agents Acceptance'
        # Strict mode without sources is something that the provider does not see.
        $tenant['https://api.powerplatform.com/governance/ruleBasedPolicies/p1'].ruleSets += @{ id = 'PowerAppsContentSecurityPolicy'; version = '1.0'; inputs = @{ IsContentSecurityPolicyEnabled = $true; ContentSecurityPolicyOptions = 1 } }
        $tenant['https://api.powerplatform.com/governance/ruleBasedPolicies/p1'].ruleSets[0].inputs.AllowedConnectorList = @()
        git -C $client rm --quiet policies/advanced-connector-policies/agents-acc.yaml
        $null = New-Item (Join-Path $client 'policies/compliance/rules.yaml') -Force -Value 'rules: [{ id: GAC011, severity: warning, reason: Used by the tests }]'
        git -C $client add --all
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'No connector policy'
        Invoke-Export -AddToFiles
        $groups = (Get-Exported 'configuration/environment-groups.yaml')['groups']
        $groups.Count | Should -Be 3
        $groups[1]['otherRules'].Count | Should -Be 3
        $groups[2]['otherRules'].Count | Should -Be 2 -Because 'only the group in the middle changes'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and $Body -like '*GaC Agents Acceptance: the content security policy*' -and $Body -like '*GaC Agents Acceptance: the advanced connector policy*' -and
             $Body -like '*GaC Agents Acceptance: the rule BlockUnmanagedCustomization*' -and $Body -like '*configuration/environment-groups.yaml*'
        }
    }

    It 'adds the connector policy and the content security policy that Terraform would remove otherwise' {
        $tenant['https://api.powerplatform.com/governance/ruleBasedPolicies/p1'].ruleSets += @(
            @{ id = 'AdvancedConnectorPoliciesOnly'; version = '1.0'; inputs = @{ EnableAdvancedConnectorPoliciesOnly = $true } }
            @{ id = 'PowerAppsContentSecurityPolicy'; version = '1.0'; inputs = @{
                    IsContentSecurityPolicyEnabled = $false; IsContentSecurityPolicyEnabledForCanvas = $true; IsContentSecurityPolicyEnabledForCodeApps = $true
                    ContentSecurityPolicyConfiguration = '{}'; ContentSecurityPolicyConfigurationForCodeApps = ''; ContentSecurityPolicyOptions = 8
                    ContentSecurityPolicyConfigurationForCanvas = '{"Img-Src":{"sources":[{"source":"https://contoso.com"}]},"Frame-Ancestor":{"sources":[{"source":"''self''"},{"source":"https://*.contoso.com"}]}}'
                    ContentSecurityPolicyReportUri = 'https://contoso.com/csp'; ContentSecurityPolicyReportingEndpoint = $null
                }
            }
        )
        git -C $client rm --quiet policies/advanced-connector-policies/agents-prod.yaml
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'No connector policy'
        Invoke-Export -AddToFiles

        $policy = Get-Exported 'policies/advanced-connector-policies/agents-prod.yaml'
        $policy['environmentGroup'] | Should -Be 'agents-prod'
        $policy['enforceAdvancedConnectorPoliciesOnly'] | Should -BeTrue
        $policy['allowedConnectors'].connector | Should -Be 'shared_teams', 'shared_sharepointonline' -Because 'Terraform compares the order too'
        $policy['allowedConnectors'][0].Keys | Should -Not -Contain 'actions'
        $policy['allowedConnectors'][1].actions | Should -Be 'GetItems', 'GetItem'

        $security = (Get-Exported 'configuration/environment-groups.yaml')['groups'][2]['contentSecurityPolicy']
        ConvertTo-Json $security -Depth 5 -Compress | ConvertFrom-Json -AsHashtable | ForEach-Object {
            $_.modelDrivenApps.Keys | Should -Be 'enabled'
            $_.modelDrivenApps.enabled | Should -BeFalse
            $_.canvasApps.strict | Should -BeTrue
            $_.canvasApps.sources.imgSrc | Should -Be 'https://contoso.com'
            $_.canvasApps.sources.frameAncestor | Should -Be "'self'", 'https://*.contoso.com'
            $_.codeApps.Keys | Should -Be 'enabled'
            $_.codeApps.enabled | Should -BeTrue
            $_.reportUri | Should -Be 'https://contoso.com/csp'
            $_.Keys | Should -Not -Contain 'reportingEndpoint'
        }
    }

    It 'keeps the connector policy that is already in the files' {
        Invoke-Export -AddToFiles
        git -C $remote diff --name-only main export-settings/7 | Should -Not -Contain 'policies/advanced-connector-policies/agents-prod.yaml'
    }

    It 'does not add to an environment what its group sets for all its environments' {
        $file = Join-Path $client 'configuration/environment-groups.yaml'
        $text = (Get-Content $file -Raw) -replace '(?m)^    backupRetentionDays: 28$', "    backupRetentionDays: 28`n    environmentSettings: { updateCadence: Moderate, organizationSettings: { maxuploadfilesize: 1048576 } }"
        Set-Content $file $text -NoNewline
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -am 'Group'
        git -C $client push --quiet origin main 2>$null
        Invoke-Export -AddToFiles
        $added = git -C $remote diff main export-settings/7 -- environments/prod.yaml | Where-Object { $_ -match '^\+[^+]' }
        $added | Should -Not -BeNullOrEmpty
        $added | Should -Not -Match 'updateCadence|maxuploadfilesize'
        (Get-Exported 'inventory/environments/prod.yaml')['updateCadence'] | Should -Not -BeNullOrEmpty -Because 'the overview has everything'
    }

    It 'recognises the environments and groups of a business line, and adds nothing to its file' {
        $bap = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform'
        $tenant["$bap/environmentGroups"].value[0].displayName = 'GaC FINANCE'
        $tenant["$bap/scopes/admin/environments"].value[1].properties.linkedEnvironmentMetadata.domainName = 'contoso-finance-prod'
        Invoke-Export -AddToFiles
        (Get-Exported 'inventory/environments/finance-prod.yaml')['file'] | Should -Be 'business-lines/finance.yaml'
        (Get-Exported 'inventory/environments/finance-prod.yaml')['environmentGroup'] | Should -Be 'finance'
        (Get-Exported 'inventory/environment-groups/finance.yaml')['key'] | Should -Be 'finance'
        git -C $remote diff --name-only main export-settings/7 | Where-Object { $_ -notlike 'inventory/*' } | Should -Be 'environments/dev.yaml'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' -and $Body -like '*Nothing was added to*business-lines/*' }
    }

    It 'never writes keys, IDs of rows or dates' {
        Invoke-Export -AddToFiles
        git -C $remote grep -E 'not for the files|modifiedon|versionnumber|organizationid|Bearer|token for' export-settings/7 -- inventory environments | Should -BeNullOrEmpty
    }

    It 'opens no second pull request when nothing changed' {
        Invoke-Export -AddToFiles
        $env:BUILD_BUILDID = '8'
        try { Invoke-Export -AddToFiles } finally { $env:BUILD_BUILDID = '7' }
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' }
        git -C $remote branch --list 'export-settings/8' | Should -BeNullOrEmpty
    }

    It 'names what it could not read and continues with the rest' {
        $script:refused = @(
            'https://contoso-agents-dev.crm4.dynamics.com/api/data/v9.2/organizations'
            'https://api.powerplatform.com/governance/environmentGroups/10000000-0000-0000-0000-000000000001/ruleSets'
        )
        Invoke-Export -AddToFiles
        (Get-Exported 'inventory/environments/dev.yaml')['notRead'] | Should -Be 'settings in Dataverse (HTTP 403)'
        (Get-Exported 'inventory/environments/prod.yaml')['notRead'] | Should -BeNullOrEmpty
        (Get-Exported 'environments/dev.yaml')['organizationSettings'].Count | Should -Be 3
        (Get-Exported 'environments/prod.yaml')['generativeAi'].Keys | Should -Be 'microsoft365Services' -Because 'the rules of the group are unknown'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and $Body -like '*CON-AGENTS-DEV: settings in Dataverse (HTTP 403)*GaC*' -or $Method -eq 'Post' -and $Body -like '*GaC Agents Production: rules (HTTP 403)*'
        }
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'changes nothing when the tenant cannot be read at all' {
        $script:refused = @('https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments')
        { Invoke-Export -AddToFiles } | Should -Throw 'Forbidden'
        git -C $client status --porcelain | Should -BeNullOrEmpty
    }
}
