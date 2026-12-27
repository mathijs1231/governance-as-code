# Runs the plan and the apply of the settings that Terraform leaves out or does not know, against a simulated tenant that
# remembers what is written and refuses the settings that the environment group locks.
BeforeAll {
    Import-Module powershell-yaml
    $script:script = Join-Path $PSScriptRoot '../scripts/pipeline/Invoke-EnvironmentSetting.ps1'

    # Stands in for the Azure CLI, which is not on every computer.
    function az { "token for $($args[$args.IndexOf('--resource') + 1])" }

    function Set-Client {
        param([string] $OrganizationSettings, [string] $OtherRules = 'CopilotEnablePrompts: { AiPromptsEnabled: false }', [string] $More, [string] $GroupMore)

        $null = New-Item (Join-Path $client 'configuration/environment-groups.yaml') -Force -Value "groups:`n  - key: dev`n    displayName: GaC Dev`n    otherRules: { $OtherRules }`n$GroupMore"
        $null = New-Item (Join-Path $client 'environments/_tenant.yaml') -Force -Value "tenant: { defaultRegion: europe }`n"
        $null = New-Item (Join-Path $client 'environments/dev.yaml') -Force -Value "displayName: Contoso Dev`ndomain: contoso-dev`nenvironmentGroup: dev`n$More`norganizationSettings: { $OrganizationSettings }`n"
    }

    function Set-Profile {
        param([string] $Dataverse, [string] $SettingList)

        $null = New-Item (Join-Path $client 'policies/environment-settings/standard.yaml') -Force -Value "description: Test`
dataverse: { $Dataverse }`
dataverseSettingList: { $SettingList }`
"
    }

    # Returns whether there is something to approve.
    function Invoke-Plan {
        $output = & $script -Command Plan -ConfigurationRoot $client -PlanDirectory $plan 6>&1 | Out-String
        $output -match 'variable=hasChanges;isOutput=true\]true'
    }

    function Invoke-Apply {
        & $script -Command Apply -ConfigurationRoot $client -PlanDirectory $plan 6>&1 | Out-String
    }

    function Get-Change {
        Get-Content (Join-Path $plan 'environment-settings.md') | Where-Object { $_ -like '| Contoso Dev*' }
    }
}

Describe 'Invoke-EnvironmentSetting.ps1' {
    BeforeEach {
        $script:client = Join-Path $TestDrive "$([guid]::NewGuid())"
        $script:plan = Join-Path $client 'plan'
        # One name, because the script under test has variables with the names of the parts.
        $script:server = @{
            hasAccess    = $true
            environments = @(
                @{ name = 'e1'; properties = @{ displayName = 'Contoso Dev'; m365Enabled = $false; copilotPolicies = @{ crossGeoCopilotDataMovementEnabled = $true }; linkedEnvironmentMetadata = @{ instanceUrl = 'https://contoso-dev.crm4.dynamics.com/'; domainName = 'contoso-dev' } } }
                @{ name = 'e2'; properties = @{ displayName = 'Without Dataverse' } }
            )
            organization = @{ organizationid = 'o1'; aipromptsenabled = $false; powerappsmakerbotenabled = $true; paipreviewscenarioenabled = $null; appcopilotenabled = 2 }
            settingList  = @{ EnableCopilotAnswerControl = 'true'; appcopilotenabled = '0'; NLGridSearchSetting = '1' }
        }
        $script:writes = [System.Collections.Generic.List[string]]::new()

        Mock Start-Sleep {}
        Mock Invoke-RestMethod {
            $address = [uri]$Uri
            $audience = $address.Host -eq 'api.bap.microsoft.com' ? 'https://service.powerapps.com' : $address.GetLeftPart('Authority')
            if ($Headers.Authorization -ne "Bearer token for $audience") { throw "Wrong token for $Uri" }
            if ($address.Host -eq 'contoso-dev.crm4.dynamics.com' -and -not $server.hasAccess) {
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', [System.Net.Http.HttpResponseMessage]::new('Forbidden'))
            }
            $request = $Body ? ($Body | ConvertFrom-Json -AsHashtable) : $null
            if ($request) { $writes.Add("$Method $($address.AbsolutePath) $($request.Keys | Sort-Object)") }
            $response = switch ("$Method $($address.AbsolutePath)") {
                'Get /providers/Microsoft.BusinessAppPlatform/scopes/admin/environments' { @{ value = $server.environments } }
                'Get /providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/e1' {
                    $server.environments[0]
                }
                'Patch /providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/e1' {
                    $properties = $server.environments[0].properties
                    $status = if ($server.busyFor-- -gt 0) { 'Conflict' }
                    elseif ($server.refusesFlexRouting -and $request.properties.copilotPolicies) { 'BadRequest' }
                    # The service looks at the request, and not at what the environment already has.
                    elseif ($request.properties.copilotPolicies.crossBoundaryCopilotDataMovementEnabled -and -not $request.properties.copilotPolicies.crossGeoCopilotDataMovementEnabled) { 'BadRequest' }
                    if ($status) { throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Status $status", [System.Net.Http.HttpResponseMessage]::new($status)) }
                    if ($request.properties.ContainsKey('m365Enabled')) { $properties.m365Enabled = $request.properties.m365Enabled }
                    foreach ($name in $request.properties.copilotPolicies.Keys) { $properties.copilotPolicies[$name] = $request.properties.copilotPolicies[$name] }
                }
                'Get /api/data/v9.2/organizations' { @{ value = @($server.organization) } }
                'Get /api/data/v9.2/RetrieveSettingList()' {
                    @{ SettingDetailCollection = @($server.settingList.Keys | ForEach-Object { @{ Name = $_; Value = $server.settingList[$_] } }) }
                }
                'Patch /api/data/v9.2/organizations(o1)' {
                    if ('aipromptsenabled' -in $request.Keys -or 'isrefused' -in $request.Keys) {
                        throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("You can't change this.", [System.Net.Http.HttpResponseMessage]::new('BadRequest'))
                    }
                    foreach ($name in $request.Keys) { $server.organization[$name] = $request[$name] }
                }
                'Post /api/data/v9.2/SaveSettingValue' {
                    if ($request.Value -isnot [string]) { throw 'The service only accepts text.' }
                    $server.settingList[$request.SettingName] = $request.Value
                }
                default { throw "Unexpected request: $Method $Uri" }
            }
            # The same conversion as for a real response.
            if ($response) { ConvertTo-Json $response -Depth 20 | ConvertFrom-Json }
        }
    }

    It 'does nothing when <Name>' -ForEach @(
        @{ Name = 'the group locks none of the settings'; Rules = 'Copilot: { CopilotStudio_ExternalModels: true }'; Settings = 'EnableCopilotAnswerControl: false' }
        @{ Name = 'the locked setting belongs to another list'; Rules = 'IPFirewall: { EnableIpBasedFirewallRule: true }'; Settings = 'EnableCopilotAnswerControl: false' }
        @{ Name = 'the file only has settings that Terraform sends'; Rules = 'CopilotEnablePrompts: { AiPromptsEnabled: false }'; Settings = 'isauditenabled: true' }
        @{ Name = 'the file only has the locked setting'; Rules = 'CopilotEnablePrompts: { AiPromptsEnabled: false }'; Settings = 'aipromptsenabled: false' }
    ) {
        Set-Client $Settings $Rules
        Invoke-Plan | Should -BeFalse
        Invoke-Apply | Should -BeLike '*no other environment settings*'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }

    It 'plans only what is different, applies it, and then plans nothing' {
        Set-Client 'EnableCopilotAnswerControl: false, appcopilotenabled: 0, NLGridSearchSetting: 2, FormPredictEnabled: 0, powerappsmakerbotenabled: false, paipreviewscenarioenabled: false, aipromptsenabled: false, isauditenabled: true'
        Invoke-Plan | Should -BeTrue
        $writes | Should -BeNullOrEmpty
        Get-Change | Should -Be @(
            '| Contoso Dev | EnableCopilotAnswerControl | true | false |'
            '| Contoso Dev | NLGridSearchSetting | 1 | 2 |'
            '| Contoso Dev | FormPredictEnabled | not set | 0 |'
            '| Contoso Dev | powerappsmakerbotenabled | true | false |'
            '| Contoso Dev | paipreviewscenarioenabled | not set | false |'
        )

        $null = Invoke-Apply
        $writes[0] | Should -Be 'Patch /api/data/v9.2/organizations(o1) paipreviewscenarioenabled powerappsmakerbotenabled'
        $writes | Should -HaveCount 4
        $server.organization.powerappsmakerbotenabled | Should -BeOfType [bool]
        $server.organization.appcopilotenabled | Should -Be 2 -Because 'Dataverse keeps the setting with this name outside the organization table'
        $server.settingList.EnableCopilotAnswerControl | Should -BeExactly 'false'
        $server.settingList.NLGridSearchSetting | Should -BeExactly '2'
        Get-Content (Join-Path $plan 'evidence/environment-settings.log') | Should -HaveCount 5

        $script:plan = Join-Path $client 'plan2'
        Invoke-Plan | Should -BeFalse
        Join-Path $plan 'environment-settings.json' | Should -Not -Exist
    }

    It 'plans the settings of an environment that Terraform creates in the same run' {
        $tenant = $server.environments
        $server.environments = @($tenant[1])
        Set-Client 'EnableCopilotAnswerControl: false'
        Invoke-Plan | Should -BeTrue
        Get-Change | Should -Be '| Contoso Dev | EnableCopilotAnswerControl | not known yet | false |'
        { Invoke-Apply } | Should -Throw "*'Contoso Dev' does not exist*"
        $server.environments = $tenant
        $null = Invoke-Apply
        $server.settingList.EnableCopilotAnswerControl | Should -BeExactly 'false'
    }

    It 'plans the settings of an existing environment before the pipeline has access to it' {
        $server.hasAccess = $false
        Set-Client 'EnableCopilotAnswerControl: false' -More 'environmentId: e1'
        Invoke-Plan | Should -BeTrue
        Get-Change | Should -Be '| Contoso Dev | EnableCopilotAnswerControl | not known yet | false |'
        $server.hasAccess = $true
        $null = Invoke-Apply
        $server.settingList.EnableCopilotAnswerControl | Should -BeExactly 'false'
    }

    It 'stops when the tenant changed after the plan' {
        Set-Client 'EnableCopilotAnswerControl: false, NLGridSearchSetting: 2'
        $null = Invoke-Plan
        $server.settingList.NLGridSearchSetting = '0'
        { Invoke-Apply } | Should -Throw "NLGridSearchSetting of 'Contoso Dev' changed after the plan was made*"
        $writes | Should -BeNullOrEmpty
    }

    It 'goes on when a group rule already set the new value after the plan' {
        Set-Client 'EnableCopilotAnswerControl: false, NLGridSearchSetting: 2'
        $null = Invoke-Plan
        $server.settingList.NLGridSearchSetting = '2'
        Invoke-Apply | Should -BeLike '*Contoso Dev: NLGridSearchSetting was already 2*'
        $server.settingList.EnableCopilotAnswerControl | Should -BeExactly 'false'
        $writes | Should -HaveCount 1
    }

    It 'writes nothing when every setting already has its new value' {
        Set-Client 'NLGridSearchSetting: 2'
        $null = Invoke-Plan
        $server.settingList.NLGridSearchSetting = '2'
        $null = Invoke-Apply
        $writes | Should -BeNullOrEmpty
    }

    Context 'With generative AI settings next to the ones of the group' {
        BeforeEach {
            $script:generativeAi = @{
                More      = 'generativeAi: { microsoft365Services: true, flexRouting: true }'
                GroupMore = '    generativeAi: { bingSearch: true, moveDataAcrossRegions: true }'
            }
        }

        It 'plans what differs, applies it, and then plans nothing' {
            Set-Client 'isauditenabled: true' @generativeAi
            Invoke-Plan | Should -BeTrue
            Get-Change | Should -Be '| Contoso Dev | microsoft365Services | false | true |', '| Contoso Dev | flexRouting | false | true |'
            $server.busyFor = 2
            Invoke-Apply | Should -BeLike '*Contoso Dev: flexRouting is now true*'
            $writes | Should -HaveCount 3 -Because 'it tries again while the service is busy'

            $script:plan = Join-Path $client 'plan2'
            Invoke-Plan | Should -BeFalse
        }

        It 'sends nothing to a new environment that already has them' {
            Set-Client 'EnableCopilotAnswerControl: false' @generativeAi
            $tenant = $server.environments
            $server.environments = @($tenant[1])
            Invoke-Plan | Should -BeTrue
            Get-Change | Should -Contain '| Contoso Dev | flexRouting | not known yet | true |'

            $server.environments = $tenant
            $tenant[0].properties.m365Enabled = $true
            $tenant[0].properties.copilotPolicies.crossBoundaryCopilotDataMovementEnabled = $true
            $null = Invoke-Apply
            $writes | Should -Be 'Post /api/data/v9.2/SaveSettingValue SettingName Value'
        }

        It 'sets the others when the service refuses one, and then fails with its name' {
            $server.refusesFlexRouting = $true
            Set-Client 'EnableCopilotAnswerControl: false' @generativeAi
            $null = Invoke-Plan
            { Invoke-Apply } | Should -Throw '1 setting(s) could not be set*Contoso Dev: flexRouting (*'
            $server.settingList.EnableCopilotAnswerControl | Should -BeExactly 'false'
            $server.environments[0].properties.m365Enabled | Should -BeTrue
        }

        It 'leaves them to Terraform when the group does not decide about them' {
            Set-Client 'isauditenabled: true' -More $generativeAi.More
            Invoke-Plan | Should -BeFalse
        }
    }

    Context 'With otherSettings' {
        BeforeEach {
            $server.organization += @{ isautosaveenabled = $true; maxrecordsforexporttoexcel = 100000; numbergroupformat = '3' }
            $server.settingList += @{ NewLookOptOut = 'true'; DisplayDensity = '1' }
        }

        It 'plans what differs from the profile, applies it, and then plans nothing' {
            Set-Profile 'isautosaveenabled: false, maxrecordsforexporttoexcel: 100000, numbergroupformat: "3", AiPromptsEnabled: true' 'NewLookOptOut: "false", DisplayDensity: "1"'
            Set-Client 'isauditenabled: true' -More 'otherSettings: { profile: standard, overrides: { dataverse: { maxrecordsforexporttoexcel: 5000 } } }'
            Invoke-Plan | Should -BeTrue
            Get-Change | Should -Be @(
                '| Contoso Dev | isautosaveenabled | true | false |'
                '| Contoso Dev | maxrecordsforexporttoexcel | 100000 | 5000 |'
                '| Contoso Dev | NewLookOptOut | true | false |'
            ) -Because 'the group decides about aipromptsenabled, and the others are the same'

            $null = Invoke-Apply
            $writes | Should -Be @(
                'Patch /api/data/v9.2/organizations(o1) isautosaveenabled maxrecordsforexporttoexcel'
                'Post /api/data/v9.2/SaveSettingValue SettingName Value'
            )
            $server.settingList.NewLookOptOut | Should -BeExactly 'false'

            $script:plan = Join-Path $client 'plan2'
            Invoke-Plan | Should -BeFalse
        }

        It 'works for an environment without a group' {
            Set-Profile 'isautosaveenabled: false' 'DisplayDensity: "1"'
            Set-Client 'isauditenabled: true' -More 'otherSettings: { profile: standard }'
            (Get-Content (Join-Path $client 'environments/dev.yaml')) -notlike 'environmentGroup:*' | Set-Content (Join-Path $client 'environments/dev.yaml')
            Invoke-Plan | Should -BeTrue
            Get-Change | Should -Be '| Contoso Dev | isautosaveenabled | true | false |'
        }

        It 'only sends what is different to an environment that Terraform creates in the same run' {
            $tenant = $server.environments
            $server.environments = @($tenant[1])
            Set-Profile 'isautosaveenabled: true, maxrecordsforexporttoexcel: 5000' 'NewLookOptOut: "true"'
            Set-Client 'EnableCopilotAnswerControl: false' -More 'otherSettings: { profile: standard }'
            Invoke-Plan | Should -BeTrue
            Get-Change | Should -Be @(
                '| Contoso Dev | the 3 settings of otherSettings | not known yet | as in the files |'
                '| Contoso Dev | EnableCopilotAnswerControl | not known yet | false |'
            )
            $server.environments = $tenant
            $null = Invoke-Apply
            $writes | Should -Be @(
                'Patch /api/data/v9.2/organizations(o1) maxrecordsforexporttoexcel'
                'Post /api/data/v9.2/SaveSettingValue SettingName Value'
            )
            Get-Content (Join-Path $plan 'evidence/environment-settings.log') | Should -Be @(
                'Contoso Dev: maxrecordsforexporttoexcel is now 5000'
                'Contoso Dev: EnableCopilotAnswerControl is now false'
            )
        }

        It 'sets the others when the service refuses a setting, and then fails with its name' {
            Set-Profile 'isautosaveenabled: false, isrefused: true, maxrecordsforexporttoexcel: 5000' 'NewLookOptOut: "false"'
            Set-Client 'isauditenabled: true' -More 'otherSettings: { profile: standard }'
            $null = Invoke-Plan
            { Invoke-Apply } | Should -Throw "1 setting(s) could not be set*Contoso Dev: isrefused (*can't change this*"
            $server.organization.isautosaveenabled | Should -BeFalse
            $server.organization.maxrecordsforexporttoexcel | Should -Be 5000
            $server.settingList.NewLookOptOut | Should -BeExactly 'false'
            Get-Content (Join-Path $plan 'evidence/environment-settings.log') | Should -HaveCount 4
        }
    }
}
