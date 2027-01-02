BeforeDiscovery {
    $clients = 'client-template', 'examples/contoso' | ForEach-Object { @{ Name = $_ } }
}

BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:check = Join-Path $root 'scripts/validation/Test-Configuration.ps1'

    # Runs the check on a copy of the complete example after applying one change to it.
    function Invoke-CheckWithChange {
        param([scriptblock] $Change, [hashtable] $With = @{})

        $copy = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item (Join-Path $script:root 'examples/contoso') $copy -Recurse
        Push-Location $copy
        try { & $Change } finally { Pop-Location }
        $output = [System.Collections.Generic.List[string]]::new()
        $failed = $false
        # A fixed date, so the tests do not depend on the day they run.
        try { & $script:check -ConfigurationRoot $copy -AsOf 2027-01-01 @With 6>&1 | ForEach-Object { $output.Add("$_") } } catch { $failed = $true }
        [pscustomobject]@{ Failed = $failed; Output = $output -join "`n" }
    }

    function Edit-File {
        param([string] $Path, [string] $Old, [string] $New)

        $text = Get-Content $Path -Raw
        if (-not $text.Contains($Old)) { throw "Test setup: '$Old' is not in $Path." }
        Set-Content $Path $text.Replace($Old, $New) -NoNewline
    }
}

Describe 'Test-Configuration.ps1' {
    It 'accepts <Name>' -ForEach $clients {
        { & $script:check -ConfigurationRoot (Join-Path $script:root $Name) 6>$null } | Should -Not -Throw
    }

    It 'rejects <Name>' -ForEach @(
        # Schemas and unusable files
        @{
            Name = 'a property that is not in the schema'; Expected = 'x environments/dev.yaml*colour*'
            Change = { Add-Content environments/dev.yaml "`ncolour: blue" }
        }
        @{
            Name = 'a tenant setting that Terraform would ignore'; Expected = 'x configuration/tenant-settings.yaml*disableTypo*'
            Change = { Edit-File configuration/tenant-settings.yaml 'disableAdminDigest' 'disableTypo' }
        }
        @{
            Name = 'a file that is not valid YAML'; Expected = 'x environments/dev.yaml: not valid YAML*'
            Change = { Add-Content environments/dev.yaml "`nbroken: [" }
        }
        @{
            Name = 'an empty file'; Expected = 'x environments/dev.yaml*'
            Change = { Set-Content environments/dev.yaml '' }
        }
        @{
            Name = 'a profile with other settings that does not exist'; Expected = "x environments/dev.yaml: profile 'strict' of otherSettings has no file*"
            Change = { Edit-File environments/dev.yaml 'profile: standard' 'profile: strict' }
        }
        @{
            Name = 'a setting that has its own place in the file of an environment'; Expected = 'x policies/environment-settings/standard.yaml: isauditenabled belongs in organizationSettings*'
            Change = { Edit-File policies/environment-settings/standard.yaml 'isautosaveenabled' 'isauditenabled' }
        }
        @{
            Name = 'a setting that has its own place in the file of a group'; Expected = 'x policies/environment-settings/standard.yaml: suppressvalidationemails belongs to the environment group*'
            Change = { Edit-File policies/environment-settings/standard.yaml 'isautosaveenabled' 'suppressvalidationemails' }
        }
        @{
            Name = 'a setting that only fits one environment'; Expected = 'x environments/prod.yaml: otherSettings: initialversion cannot be changed, or only fits one environment*'
            Change = { Edit-File environments/prod.yaml 'maxrecordsforexporttoexcel' 'initialversion' }
        }
        @{
            Name = 'an override that the environment group locks'; Expected = "x environments/prod.yaml: blockurlsinresponsesforcopilotstudio in otherSettings has no effect, because environment group 'agents-prod'*"
            Change = {
                Edit-File environments/prod.yaml 'maxrecordsforexporttoexcel: 10000' 'blockurlsinresponsesforcopilotstudio: true'
                Edit-File configuration/environment-groups.yaml '      BlockUnmanagedCustomization:' "      CopilotAgentResponse: { BlockUrlsInResponsesForCopilotStudio: true }`n      BlockUnmanagedCustomization:"
            }
        }
        @{
            Name = 'a listed setting that is not text'; Expected = 'x policies/environment-settings/standard.yaml*'
            Change = { Edit-File policies/environment-settings/standard.yaml "'true'" 'true' }
        }
        @{
            Name = 'a missing tenant file'; Expected = 'x environments/_tenant.yaml: file is missing.*'
            Change = { Remove-Item environments/_tenant.yaml }
        }
        @{
            Name = 'a security group for a developer environment'; Expected = 'x environments/sandboxes/sbx-jdoe.yaml*securityGroup*'
            Change = { Add-Content environments/sandboxes/sbx-jdoe.yaml "`nsecurityGroup: '@group:pp-agents-dev'" }
        }
        @{
            Name = 'two developer environments for one person'; Expected = "x environments/: 'jdoe@contoso.com' owns more than one developer environment*"
            Change = {
                (Get-Content environments/sandboxes/sbx-jdoe.yaml -Raw).Replace('SBX-jdoe', 'SBX-two').Replace('sbx-jdoe', 'sbx-two') |
                    Set-Content environments/sandboxes/sbx-two.yaml
            }
        }
        @{
            Name = 'a developer environment without an environment group'; Expected = 'x environments/sandboxes/sbx-jdoe.yaml*environmentGroup*'
            Change = { Edit-File environments/sandboxes/sbx-jdoe.yaml 'environmentGroup: agents-nonprod' '' }
        }
        @{
            Name = 'background operations that are off without administration mode'; Expected = 'x environments/dev.yaml*administrationMode*'
            Change = { Add-Content environments/dev.yaml "`nbackgroundOperations: false" }
        }
        @{
            Name = 'an unknown Dataverse setting'; Expected = 'x environments/dev.yaml*isauditenable*'
            Change = { Edit-File environments/dev.yaml 'isauditenabled' 'isauditenable' }
        }
        @{
            Name = 'an AI setting that the environment group already decides'; Expected = "x environments/dev.yaml: generativeAi.bingSearch belongs to environment group 'agents-nonprod'*different.*"
            Change = {
                Add-Content environments/dev.yaml "`ngenerativeAi:`n  bingSearch: true`n  flexRouting: true"
                Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    generativeAi: { bingSearch: false, moveDataAcrossRegions: false }"
            }
        }
        @{
            Name = 'flex routing without moving data across regions'; Expected = "x environments/dev.yaml: generativeAi.flexRouting only works with moveDataAcrossRegions: true in the same file*"
            Change = { Add-Content environments/dev.yaml "`ngenerativeAi:`n  flexRouting: true" }
        }
        @{
            Name = 'a Dataverse setting that the environment group decides differently'; Expected = "x environments/dev.yaml: organizationSettings.aipromptsenabled belongs to environment group 'agents-nonprod'*different.*"
            Change = {
                Edit-File environments/dev.yaml 'organizationSettings:' "organizationSettings:`n  aipromptsenabled: true"
                Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    otherRules: { CopilotEnablePrompts: { AiPromptsEnabled: false } }"
            }
        }
        @{
            Name = 'text where a group rule needs true or false'; Expected = 'x configuration/environment-groups.yaml*AiPromptsEnabled*'
            Change = { Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    otherRules: { CopilotEnablePrompts: { AiPromptsEnabled: 'true' } }" }
        }
        @{
            Name = 'a rule for the channels of agents that does not name them all'; Expected = 'x configuration/environment-groups.yaml*AllowAgentPublishToTeams*'
            Change = { Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    otherRules: { CopilotChannelPublishSettings: { AllowAgentPublishToMsTeamsPhone: false } }" }
        }
        @{
            Name = 'a rule in otherRules that has its own place'; Expected = 'x configuration/environment-groups.yaml*otherRules*'
            Change = { Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    otherRules: { Lifecycle: { RetentionPeriod: 7.00:00:00 } }" }
        }
        @{
            Name = 'a strict content security policy without sources'; Expected = 'x configuration/environment-groups.yaml*sources*'
            Change = { Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    contentSecurityPolicy: { canvasApps: { enabled: true, strict: true } }" }
        }
        @{
            Name = 'an override that makes a profile invalid'; Expected = "x *group 'agents-acc' with overrides: *"
            Change = { Edit-File configuration/environment-groups.yaml 'solutionCheckerMode: warn' 'solutionCheckerMode: loud' }
        }
        # References and duplicates
        @{
            Name = 'a region that is not allowed'; Expected = "x environments/dev.yaml: region 'asia' is not in allowedRegions*"
            Change = { Add-Content environments/dev.yaml "`nregion: asia" }
        }
        @{
            Name = 'two environments with the same URL'; Expected = "x environments/: domain 'contoso-agents-dev' is used by more than one*"
            Change = { Copy-Item environments/dev.yaml environments/copy.yaml }
        }
        @{
            Name = 'an environment and a sandbox with the same file name'; Expected = 'x environments/sandboxes/dev.yaml: environments/dev.yaml has the same name*'
            Change = { Copy-Item environments/sandboxes/sbx-jdoe.yaml environments/sandboxes/dev.yaml }
        }
        @{
            Name = 'the same key in a file and in the folder next to it'; Expected = "x configuration/security/groups: key 'pp-agents-dev' is used more than once*"
            Change = {
                $null = New-Item configuration/security/groups -ItemType Directory
                Copy-Item configuration/security/groups.yaml configuration/security/groups/copy.yaml
            }
        }
        @{
            Name = 'a blueprint with an unknown part'; Expected = 'x configuration/blueprint.yaml*securtyGroups*'
            Change = {
                Copy-Item (Join-Path $script:root 'client-template/configuration/blueprint.yaml') configuration/
                (Get-Content configuration/blueprint.yaml -Raw).Replace('securityGroups:', 'securtyGroups:') | Set-Content configuration/blueprint.yaml
            }
        }
        @{
            Name = 'an unknown environment group'; Expected = "x environments/dev.yaml: environmentGroup 'other'*"
            Change = { Edit-File environments/dev.yaml 'agents-nonprod' 'other' }
        }
        @{
            Name = 'an unknown security group'; Expected = "x environments/dev.yaml: securityGroup '@group:other'*"
            Change = { Edit-File environments/dev.yaml '@group:pp-agents-dev' '@group:other' }
        }
        @{
            Name = 'an unknown profile'; Expected = "x *uses profile 'standard'*"
            Change = { Remove-Item policies/managed-environment/standard.yaml }
        }
        @{
            Name = 'a role in an unknown environment'; Expected = "x configuration/security/role-assignments: environment 'other'*"
            Change = { Edit-File configuration/security/role-assignments.yaml 'environment: test' 'environment: other' }
        }
        @{
            Name = 'two role entries for the same group'; Expected = 'x *more than one entry for dev and @group:pp-agents-dev*'
            Change = { Edit-File configuration/security/role-assignments.yaml '@group:pp-agent-makers' '@group:pp-agents-dev' }
        }
        @{
            Name = 'an application user in an unknown environment'; Expected = "x configuration/security/app-users: environment 'other'*"
            Change = { Edit-File configuration/security/app-users.yaml '[dev, test, acc, prod]' '[other]' }
        }
        @{
            Name = 'two connector policies for one group'; Expected = "x policies/advanced-connector-policies/: group 'agents-prod'*"
            Change = { Copy-Item policies/advanced-connector-policies/agents-prod.yaml policies/advanced-connector-policies/copy.yaml }
        }
        # Lifecycle
        @{
            Name = 'a production stage that Terraform would not protect'; Expected = 'x environments/prod.yaml: stage prod needs type Production*'
            Change = { Edit-File environments/prod.yaml 'type: Production' 'type: Sandbox' }
        }
        @{
            Name = 'a sandbox without an end date'; Expected = 'x environments/sandboxes/sbx-jdoe.yaml: a sandbox needs lifecycle.expiresOn*'
            Change = { Edit-File environments/sandboxes/sbx-jdoe.yaml "expiresOn: '2099-12-31'" '' }
        }
        # Data policies
        @{
            Name = 'an environment without a data policy'; Expected = 'x environments/dev.yaml: no data policy applies*'
            Change = { Edit-File dlp/policies/agents-nonprod.yaml '[agents-nonprod, agents-acc]' '[agents-acc]' }
        }
        @{
            Name = 'a policy for the whole tenant'; Expected = 'x dlp/policies/agents-prod.yaml*type*'
            Change = { Edit-File dlp/policies/agents-prod.yaml 'environmentGroups: [agents-prod]' 'type: AllEnvironments' }
        }
        @{
            Name = 'a policy for an unknown environment'; Expected = "x dlp/policies/agents-prod.yaml: environment 'other' has no file*"
            Change = { Edit-File dlp/policies/agents-prod.yaml 'environmentGroups: [agents-prod]' 'environments: [prod, other]' }
        }
        @{
            Name = 'a policy for an unknown environment group'; Expected = "x dlp/policies/agents-prod.yaml: environment group 'other'*"
            Change = { Edit-File dlp/policies/agents-prod.yaml '[agents-prod]' '[agents-prod, other]' }
        }
        @{
            Name = 'a policy for a group without environments'; Expected = 'x dlp/policies/agents-prod.yaml: the policy applies to no environment*'
            Change = { Edit-File environments/prod.yaml 'environmentGroup: agents-prod' 'environmentGroup: agents-acc' }
        }
        @{
            Name = 'an unknown connector group'; Expected = "x configuration/blueprint.yaml: '@set:high-risk' in neverAllowConnectors has no file*"
            Change = { Remove-Item dlp/connector-groups/high-risk.yaml }
        }
        @{
            Name = 'a connector in two groups'; Expected = "x dlp/policies/agents-prod.yaml: connector 'Http' is in more than one group*"
            Change = { Edit-File dlp/policies/agents-prod.yaml 'nonBusiness: [shared_webcontents]' 'nonBusiness: [shared_webcontents, Http]' }
        }
        @{
            Name = 'blocking a connector that the advanced connector policy is for'; Expected = "x dlp/policies/agents-prod.yaml: connector 'shared_box' does not belong under blocked*"
            Change = { Edit-File dlp/policies/agents-prod.yaml 'blocked: [Http,' 'blocked: [shared_box, Http,' }
        }
        @{
            Name = 'rules for a connector that is not usable'; Expected = "x *connectorRules for 'shared_sql' have no effect*"
            Change = { Edit-File dlp/policies/agents-nonprod.yaml '- shared_sql' '- shared_rss' }
        }
        @{
            Name = 'custom connector patterns without a final catch-all'; Expected = 'x *the last customConnectorPatterns entry*'
            Change = { Edit-File dlp/policies/agents-prod.yaml "pattern: '*'" "pattern: 'https://*.example.com'" }
        }
        @{
            Name = 'an exception for an unknown group'; Expected = "x policies/connector-exceptions/*group 'other' has no advanced connector policy*"
            Change = { Edit-File policies/connector-exceptions/EXC-0001-azureblob-poc.yaml 'agents-nonprod' 'other' }
        }
        @{
            Name = 'two exceptions for the same connector'; Expected = 'x policies/connector-exceptions/: there is more than one active exception for shared_azureblob in group agents-nonprod*'
            Change = { (Get-Content policies/connector-exceptions/EXC-0001-azureblob-poc.yaml -Raw).Replace('EXC-0001', 'EXC-0002') | Set-Content policies/connector-exceptions/EXC-0002.yaml }
        }
        # Solutions
        @{
            Name = 'a solution in a folder with another name'; Expected = "x solutions/Helpdesk/solution.yaml: the folder must have the unique name of the solution, 'HelpdeskAgent'*"
            Change = { Rename-Item solutions/HelpdeskAgent Helpdesk }
        }
        @{
            Name = 'a solution that goes to an unknown environment'; Expected = "x solutions/HelpdeskAgent/solution.yaml: environment 'other' is not in environments/ or business-lines/*"
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml 'acc: acc' 'acc: other' }
        }
        @{
            Name = 'a solution that goes to PROD in the TEST stage'; Expected = "x solutions/HelpdeskAgent/solution.yaml: 'prod' cannot be the test environment*"
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml 'test: test' 'test: prod' }
        }
        @{
            Name = 'a solution that depends on an unknown one'; Expected = "x solutions/HelpdeskAgent/solution.yaml: dependsOn 'Shared'*"
            Change = { Add-Content solutions/HelpdeskAgent/solution.yaml "`ndependsOn: [Shared]" }
        }
        @{
            Name = 'a test for an agent that is not in the solution'; Expected = "x solutions/HelpdeskAgent/solution.yaml: agentTests has agent 'con_other', which is not in src/bots/*"
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml 'agent: con_helpdesk' 'agent: con_other' }
        }
        @{
            Name = 'agent tests without a TEST environment'; Expected = 'x solutions/HelpdeskAgent/solution.yaml: agentTests needs an eval or test environment*'
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml '  test: test' '' }
        }
        @{
            Name = 'a solution that leaves out EVAL'; Expected = "x solutions/HelpdeskAgent/solution.yaml: add 'eval: eval' to its environments*"
            Change = {
                (Get-Content environments/test.yaml -Raw).Replace('contoso-agents-test', 'contoso-agents-eval').Replace('CON-AGENTS-TEST', 'CON-AGENTS-TEST-EVAL') | Set-Content environments/eval.yaml
            }
        }
        @{
            Name = 'agent tests that are not in a separate environment'; Expected = "x solutions/HelpdeskAgent/solution.yaml: 'test' is also the test environment*"
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml '  test: test' "  eval: test`n  test: test" }
        }
        @{
            Name = 'agent tests in ACC'; Expected = "x solutions/HelpdeskAgent/solution.yaml: 'acc' cannot be the eval environment, because its stage is acc*"
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml '  test: test' '  eval: acc' }
        }
        @{
            Name = 'a shared test set that does not exist'; Expected = "x solutions/HelpdeskAgent/solution.yaml: src/ has 0 test sets with the name 'Red teaming'*"
            Change = { Add-Content solutions/HelpdeskAgent/solution.yaml "`nsharedTests: [{ testSet: Red teaming }]" }
        }
        @{
            Name = 'a test set that lets every answer pass'; Expected = 'x solutions/HelpdeskAgent/src/botcomponents/mspva_1/data: threshold 1 for Hate lets every answer pass.*'
            Change = {
                $folder = New-Item solutions/HelpdeskAgent/src/botcomponents/mspva_1 -ItemType Directory
                '<botcomponent schemaname="mspva_1"><componenttype>19</componenttype><name>Red teaming</name><parentbotid><schemaname>con_helpdesk</schemaname></parentbotid></botcomponent>' |
                    Set-Content "$folder/botcomponent.xml"
                "kind: EvaluationSet`ngraders:`n  - kind: ContentSafetyGrader`n    threshold: 0.143`n    category: Violence`n`n  - kind: ContentSafetyGrader`n    threshold: 1`n    category: Hate" |
                    Set-Content "$folder/data"
            }
        }
        @{
            Name = 'an agent that goes to PROD without the shared tests'; Expected = "x solutions/HelpdeskAgent/solution.yaml: con_helpdesk needs an eval or test environment, because every agent has to pass 'Red teaming'*"
            Change = {
                "environments: { dev: dev, prod: prod }`nsharedTests: [{ testSet: Red teaming }]" | Set-Content solutions/HelpdeskAgent/solution.yaml
                $folder = New-Item solutions/HelpdeskAgent/src/botcomponents/mspva_1 -ItemType Directory
                '<botcomponent schemaname="mspva_1"><componenttype>19</componenttype><name>Red teaming</name><parentbotid><schemaname>con_helpdesk</schemaname></parentbotid></botcomponent>' |
                    Set-Content "$folder/botcomponent.xml"
            }
        }
        @{
            Name = 'solution settings that are not valid JSON'; Expected = 'x solutions/HelpdeskAgent/settings/prod.json: not valid JSON*'
            Change = { Set-Content solutions/HelpdeskAgent/settings/prod.json '{ "EnvironmentVariables": [' }
        }
        # Compliance rules
        @{
            Name = 'a name that breaks the naming rule (GAC001)'; Expected = "x GAC001 environments/dev.yaml: displayName 'Dev'*"
            Change = { Edit-File environments/dev.yaml 'CON-AGENTS-DEV' 'Dev' }
        }
        @{
            Name = 'an environment without a group (GAC002)'; Expected = 'x GAC002 environments/dev.yaml*'
            Change = { Edit-File environments/dev.yaml 'environmentGroup: agents-nonprod' '' }
        }
        @{
            Name = 'a maker role in production (GAC003)'; Expected = "x GAC003 *'Environment Maker' is not allowed in 'prod'*"
            Change = { Edit-File configuration/security/role-assignments.yaml 'environment: dev' 'environment: prod' }
        }
        @{
            Name = 'an exception that lasts too long (GAC005)'; Expected = 'x GAC005 *lasts longer than 180 days*'
            Change = { Edit-File policies/connector-exceptions/EXC-0001-azureblob-poc.yaml '2027-02-10' '2027-12-31' }
        }
        @{
            Name = 'an exception for a connector that nobody may allow (GAC005)'; Expected = "x GAC005 *connector 'shared_dropbox' is in neverAllowConnectors*"
            Change = { Edit-File policies/connector-exceptions/EXC-0001-azureblob-poc.yaml 'shared_azureblob' 'shared_dropbox' }
        }
        @{
            Name = 'production without a blocking solution checker (GAC008)'; Expected = 'x GAC008 environments/prod.yaml*'
            Change = { Edit-File policies/managed-environment/production.yaml 'solutionCheckerMode: block' 'solutionCheckerMode: warn' }
        }
        @{
            Name = 'a group without an advanced connector policy (GAC011)'; Expected = "x GAC011 *group 'agents-acc' has no file in policies/advanced-connector-policies/*"
            Change = { Remove-Item policies/advanced-connector-policies/agents-acc.yaml }
        }
        @{
            Name = 'a change to a rule that does not exist'; Expected = "x policies/compliance/rules.yaml: rule 'GAC099' does not exist*"
            Change = { $null = New-Item policies/compliance/rules.yaml -Force -Value "rules: [{ id: GAC099, severity: 'off', reason: Used by the tests }]" }
        }
    ) {
        $result = Invoke-CheckWithChange $Change
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*$Expected"
    }

    It 'only warns about <Name>' -ForEach @(
        @{
            Name = 'an expired exception, so the daily run can take it out'; Expected = '! policies/connector-exceptions/EXC-0001-azureblob-poc.yaml: expired on 2026-12-31*'
            Change = { Edit-File policies/connector-exceptions/EXC-0001-azureblob-poc.yaml '2027-02-10' '2026-12-31' }
        }
        @{
            Name = 'an exception for a connector that is always allowed'; Expected = "! policies/connector-exceptions/EXC-0001-azureblob-poc.yaml: connector 'shared_sql' is already in*"
            Change = { Edit-File policies/connector-exceptions/EXC-0001-azureblob-poc.yaml 'shared_azureblob' 'shared_sql' }
        }
        @{
            Name = 'a configuration without environments, so the pipeline can delete the last one'; Expected = '! environments/: no environment files found*'
            Change = {
                Remove-Item business-lines, environments/sandboxes, dlp/policies, configuration/security, policies/advanced-connector-policies, policies/connector-exceptions, solutions -Recurse
                Remove-Item environments/*.yaml -Exclude _tenant.yaml
                Remove-Item configuration/environment-groups.yaml
            }
        }
        @{
            Name = 'an expired sandbox'; Expected = '! environments/sandboxes/sbx-jdoe.yaml: expired on 2026-12-31*'
            Change = { Edit-File environments/sandboxes/sbx-jdoe.yaml '2099-12-31' '2026-12-31' }
        }
        @{
            Name = 'an environment that is open to everyone (GAC010)'; Expected = '! GAC010 environments/dev.yaml*'
            Change = { Edit-File environments/dev.yaml "securityGroup: '@group:pp-agents-dev'" '' }
        }
        @{
            Name = 'an environment variable without a value'; Expected = '! solutions/HelpdeskAgent/settings/prod.json: environment variable con_ApiUrl has no value.*'
            Change = { Edit-File solutions/HelpdeskAgent/settings/prod.json 'https://helpdesk-prod.contoso.com' '' }
        }
        @{
            Name = 'an environment without settings for a solution'; Expected = '! solutions/HelpdeskAgent/settings/acc.json: file is missing*'
            Change = { Remove-Item solutions/HelpdeskAgent/settings/acc.json }
        }
        @{
            Name = 'an environment for the tests of agents without settings'; Expected = '! solutions/HelpdeskAgent/settings/eval.json: file is missing*'
            Change = {
                (Get-Content environments/test.yaml -Raw).Replace('contoso-agents-test', 'contoso-agents-eval').Replace('CON-AGENTS-TEST', 'CON-AGENTS-TEST-EVAL') | Set-Content environments/eval.yaml
                Edit-File solutions/HelpdeskAgent/solution.yaml '  test: test' '  eval: eval'
            }
        }
        @{
            Name = 'a business line without settings for a solution'; Expected = '! solutions/HelpdeskAgent/settings/finance-prod.json: file is missing*'
            Change = { Edit-File solutions/HelpdeskAgent/solution.yaml 'prod: prod' 'prod: finance-prod' }
        }
        @{
            Name = 'an IP firewall in an environment that is not managed'; Expected = '! environments/dev.yaml: the settings for the IP firewall*'
            Change = {
                Edit-File environments/dev.yaml 'environmentGroup: agents-nonprod' ''
                Edit-File environments/dev.yaml 'organizationSettings:' "organizationSettings:`n  enableipbasedfirewallruleinauditmode: true"
                Edit-File dlp/policies/agents-nonprod.yaml 'scope:' "scope:`n  environments: [dev]"
                $null = New-Item policies/compliance/rules.yaml -Force -Value 'rules: [{ id: GAC002, severity: warning, reason: Used by the tests }]'
            }
        }
        @{
            Name = 'a setting that the environment group decides in the same way'; Expected = "! environments/dev.yaml: organizationSettings.aipromptsenabled belongs to environment group*Remove it here.*"
            Change = {
                Edit-File environments/dev.yaml 'organizationSettings:' "organizationSettings:`n  aipromptsenabled: true"
                Edit-File configuration/environment-groups.yaml "profile: standard" "profile: standard`n    otherRules: { CopilotEnablePrompts: { AiPromptsEnabled: true } }"
            }
        }
        @{
            Name = 'a rule that the client has set to warning'; Expected = '! GAC002 environments/test.yaml*'
            Change = {
                Edit-File environments/test.yaml 'environmentGroup: agents-nonprod' ''
                Edit-File dlp/policies/agents-nonprod.yaml 'scope:' "scope:`n  environments: [test]"
                $null = New-Item policies/compliance/rules.yaml -Force -Value 'rules: [{ id: GAC002, severity: warning, reason: Used by the tests }]'
            }
        }
    ) {
        $result = Invoke-CheckWithChange $Change
        $result.Output | Should -BeLike "*$Expected"
        $result.Failed | Should -BeFalse
    }

    It 'reports the problems of <Part> only in that part' -ForEach @(
        @{ Part = 'Files'; Expected = 'x configuration/tenant-settings.yaml*disableTypo*' }
        @{ Part = 'Environments'; Expected = "x environments/test.yaml: environmentGroup 'missing'*" }
        @{ Part = 'Policies'; Expected = "x dlp/policies/*environment group 'unknown' is not in configuration/environment-groups." }
        @{ Part = 'Solutions'; Expected = "x solutions/HelpdeskAgent/solution.yaml: dependsOn 'Missing' has no folder in solutions/." }
    ) {
        $result = Invoke-CheckWithChange -With @{ Part = $Part } {
            Edit-File configuration/tenant-settings.yaml 'disableAdminDigest' 'disableTypo'
            Edit-File environments/test.yaml 'environmentGroup: agents-nonprod' 'environmentGroup: missing'
            Edit-File (Get-ChildItem dlp/policies/*.yaml | Select-Object -Last 1) 'environmentGroups: [' 'environmentGroups: [unknown, '
            Add-Content solutions/HelpdeskAgent/solution.yaml "`ndependsOn: [Missing]"
        }
        $result.Failed | Should -BeTrue
        @($result.Output -split "`n" -like '  x *') | Should -BeLike "  $Expected"
    }
}
