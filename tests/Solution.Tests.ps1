# Runs the scripts for solutions with a simulated Power Platform CLI, tenant and Azure DevOps, and a local Git repository.
Describe 'Solutions' {
    BeforeAll {
        $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $script:scripts = Join-Path $root 'scripts/pipeline'
        $script:example = Join-Path $root 'examples/contoso/solutions/HelpdeskAgent/src'
        $script:variables = @{
            servicePrincipalId = 'app-id'; tenantId = 'tenant-id'; AZURESUBSCRIPTION_SERVICE_CONNECTION_ID = 'connection-id'
            SYSTEM_OIDCREQUESTURI = 'https://dev.azure.com/oidc'; SYSTEM_ACCESSTOKEN = 'token'; SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'
            SYSTEM_TEAMPROJECTID = 'project'; BUILD_REPOSITORY_ID = 'repository'; BUILD_SOURCEBRANCH = 'refs/heads/main'; BUILD_BUILDID = '77'
            BUILD_REQUESTEDFOR = 'Jane Doe'; PAC_ADO_ID_TOKEN_REQUEST_URL = ''; PAC_ADO_ID_TOKEN_REQUEST_TOKEN = ''
        }
        $script:saved = @{}
        foreach ($name in $variables.Keys) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $variables[$name])
        }

        function global:az { 'azure-token' }

        # Records every call. unpack, pack and create-settings do in a simple way what the real commands do.
        function global:pac {
            $global:pacCalls.Add($args -join ' ')
            $option = @{}
            for ($i = 0; $i -lt $args.Count - 1; $i++) { if ("$($args[$i])" -like '--*') { $option[$args[$i]] = $args[$i + 1] } }
            switch ("$($args[0]) $($args[1])") {
                'solution unpack' {
                    Copy-Item $global:exportedSource $option['--folder'] -Recurse
                    $file = Join-Path $option['--folder'] 'Other/Solution.xml'
                    $name = [System.IO.Path]::GetFileNameWithoutExtension($option['--zipfile'])
                    (Get-Content $file -Raw).Replace('<UniqueName>HelpdeskAgent<', "<UniqueName>$name<") | Set-Content $file -NoNewline -Encoding utf8BOM
                }
                'solution pack' { Copy-Item (Join-Path $option['--folder'] 'Other/Solution.xml') $option['--zipfile'] }
                'solution create-settings' {
                    $folder = $option['--solution-folder']
                    @{
                        EnvironmentVariables = @(Get-ChildItem "$folder/environmentvariabledefinitions" -Recurse -File | ForEach-Object {
                                $definition = ([xml](Get-Content $_ -Raw)).environmentvariabledefinition
                                $entry = @{ SchemaName = $definition.schemaname; Value = ''; IsRequired = $false }
                                if ($definition.defaultvalue) { $entry.DefaultValue = $definition.defaultvalue }
                                $entry
                            })
                        ConnectionReferences = @(([xml](Get-Content "$folder/Other/Customizations.xml" -Raw)).ImportExportXml.connectionreferences.connectionreference |
                                ForEach-Object { @{ LogicalName = $_.connectionreferencelogicalname; ConnectionId = ''; ConnectorId = $_.connectorid } })
                    } | ConvertTo-Json -Depth 5 | Set-Content $option['--settings-file']
                }
                'solution check' {
                    $name = [System.IO.Path]::GetFileNameWithoutExtension($option['--path'])
                    '{ "runs": [] }' | Set-Content "TestDrive:/$name.sarif"
                    Compress-Archive "TestDrive:/$name.sarif" (Join-Path $option['--outputDirectory'] "$name.zip")
                    $global:checkerResult[$name] ?? @('Critical High Medium Low Informational', '       0    3     12   0             1')
                }
            }
        }

        function New-ClientRepository {
            param([switch] $WithoutSolution)

            $client = Join-Path $TestDrive ([guid]::NewGuid())
            Copy-Item (Join-Path $root 'examples/contoso') $client -Recurse
            if ($WithoutSolution) { Remove-Item "$client/solutions" -Recurse }
            "out/`n*.log" | Set-Content "$client/.gitignore"
            git init --quiet --bare "$client.git"
            git -C $client init --quiet --initial-branch main
            git -C $client remote add origin "$client.git"
            Save-Client $client
            $client
        }

        function Save-Client {
            param([string] $Client)

            git -C $Client add --all
            git -C $Client -c user.name=test -c user.email=test@contoso.com commit --quiet --allow-empty -m 'Change'
            git -C $Client push --quiet origin main 2>$null
        }

        # Adds a copy of the example under another name.
        function Add-Solution {
            param([string] $Client, [string] $Name, [string] $Definition)

            Copy-Item "$Client/solutions/HelpdeskAgent" "$Client/solutions/$Name" -Recurse
            $file = "$Client/solutions/$Name/src/Other/Solution.xml"
            (Get-Content $file -Raw).Replace('<UniqueName>HelpdeskAgent<', "<UniqueName>$Name<") | Set-Content $file -NoNewline
            if ($Definition) { $Definition | Set-Content "$Client/solutions/$Name/solution.yaml" }
        }

        function Edit-Json {
            param([string] $Path, [scriptblock] $Change)

            $data = Get-Content $Path -Raw | ConvertFrom-Json
            $data | ForEach-Object $Change
            $data | ConvertTo-Json -Depth 5 | Set-Content $Path
        }
    }

    AfterAll {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        Remove-Item function:global:az, function:global:pac
        Remove-Variable pacCalls, exportedSource, checkerResult -Scope Global
    }

    BeforeEach {
        $global:pacCalls = [System.Collections.Generic.List[string]]::new()
        $global:exportedSource = $example
        $global:checkerResult = @{}
        $script:versionInTenant = @{}
        Mock Invoke-RestMethod { @{ pullRequestId = 12 } } -ParameterFilter { $Uri -like '*/pullrequests?*' }
        Mock Invoke-RestMethod {
            # Two pages, to check that both are read.
            $second = "$Uri" -like '*page=2'
            $names = $second ? @('agents-test', 'agents-acc', 'agents-prod') : @('agents-dev', 'finance-dev')
            $page = @{ value = @($names | ForEach-Object { @{ properties = @{ linkedEnvironmentMetadata = @{ domainName = "contoso-$_"; instanceUrl = "https://$($_ -replace '^agents-').crm4.dynamics.com/" } } } }) }
            if (-not $second) { $page.nextLink = "$Uri&page=2" }
            [pscustomobject]$page
        } -ParameterFilter { "$Uri" -like 'https://api.bap.microsoft.com/*' }
        Mock Invoke-RestMethod {
            $name = [regex]::Match([uri]::UnescapeDataString("$Uri"), "uniquename eq '(\w+)'").Groups[1].Value
            @{ value = @($versionInTenant[$name] | Where-Object { $_ }) }
        } -ParameterFilter { "$Uri" -like '*/api/data/v9.2/solutions*' }
    }

    Context 'Connect-PowerPlatform.ps1' {
        It 'signs in with the service connection and finds the URL on any page' {
            $urls = & "$scripts/Connect-PowerPlatform.ps1" -Domain contoso-agents-dev, contoso-agents-prod
            $urls['contoso-agents-dev'] | Should -Be 'https://dev.crm4.dynamics.com'
            $urls['contoso-agents-prod'] | Should -Be 'https://prod.crm4.dynamics.com'
            $pacCalls | Should -Be 'auth create --name governance-as-code --azureDevOpsFederated --tenant tenant-id --applicationId app-id'
            $env:PAC_ADO_ID_TOKEN_REQUEST_URL | Should -Be 'https://dev.azure.com/oidc?api-version=7.1&serviceConnectionId=connection-id'
        }

        It 'stops when the environment does not exist' {
            { & "$scripts/Connect-PowerPlatform.ps1" -Domain contoso-agents-hr } | Should -Throw '*0 environments*contoso-agents-hr*'
        }
    }

    Context 'Export-Solution.ps1' {
        It 'adds a new solution with its environments and empty settings, and opens a pull request' {
            $client = New-ClientRepository -WithoutSolution
            & "$scripts/Export-Solution.ps1" -ConfigurationRoot $client -Solution HelpdeskAgent -Environment dev 6>$null 2>$null

            $files = git -C "$client.git" diff --name-only main export-solutions/77
            $files | Should -Contain 'solutions/HelpdeskAgent/src/bots/con_helpdesk/bot.xml'
            (Get-Content "$client/solutions/HelpdeskAgent/solution.yaml" -Raw | ConvertFrom-Yaml).environments.Values | Sort-Object | Should -Be 'acc', 'dev', 'prod', 'test'
            $settings = Get-Content "$client/solutions/HelpdeskAgent/settings/prod.json" -Raw | ConvertFrom-Json
            $settings.EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl', 'con_Mode'
            $settings.EnvironmentVariables.Value | Should -Be '', ''
            $settings.ConnectionReferences.LogicalName | Should -Be 'con_sharepoint_1'
            $pacCalls | Where-Object { $_ -like 'solution publish*' -or $_ -like 'solution export*' } | Should -HaveCount 3
            $pacCalls | Where-Object { $_ -like '*--environment*' -and $_ -notlike '*https://dev.crm4.dynamics.com *' } | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'Post' -and ($Body | ConvertFrom-Json).title -eq 'Export HelpdeskAgent from dev'
            }
        }

        It 'exports from a business line and adds the stages it has' {
            $client = New-ClientRepository -WithoutSolution
            & "$scripts/Export-Solution.ps1" -ConfigurationRoot $client -Solution LedgerAgent -Environment finance-dev 6>$null 2>$null
            $targets = (Get-Content "$client/solutions/LedgerAgent/solution.yaml" -Raw | ConvertFrom-Yaml -Ordered).environments
            $targets.Keys | Should -Be 'dev', 'prod'
            $targets.Values | Should -Be 'finance-dev', 'finance-prod'
            "$client/solutions/LedgerAgent/settings/finance-prod.json" | Should -Exist
            $pacCalls | Where-Object { $_ -like 'solution export*' } | Should -BeLike '*--environment https://finance-dev.crm4.dynamics.com *'
            git -C "$client.git" diff --name-only main export-solutions/77 | Should -Not -BeLike 'environments/*'
        }

        It 'keeps values, adds new settings and removes old source and settings' {
            $client = New-ClientRepository
            $global:exportedSource = Join-Path $TestDrive ([guid]::NewGuid())
            Copy-Item $example $exportedSource -Recurse
            $definitions = "$exportedSource/environmentvariabledefinitions"
            (Get-Content "$definitions/con_ApiUrl/environmentvariabledefinition.xml" -Raw).Replace('con_ApiUrl', 'con_New') |
                Set-Content (Join-Path (New-Item "$definitions/con_New" -ItemType Directory) 'environmentvariabledefinition.xml')
            Remove-Item "$definitions/con_Mode", "$exportedSource/botcomponents" -Recurse
            # .gitignore must not leave out a part of a solution.
            'text' | Set-Content (Join-Path (New-Item "$exportedSource/WebResources/out" -ItemType Directory) 'con_trace.log')
            & "$scripts/Export-Solution.ps1" -ConfigurationRoot $client -Solution HelpdeskAgent 6>$null 2>$null

            $settings = Get-Content "$client/solutions/HelpdeskAgent/settings/prod.json" -Raw | ConvertFrom-Json
            $settings.EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl', 'con_New'
            $settings.EnvironmentVariables.Value | Should -Be 'https://helpdesk-prod.contoso.com', ''
            $settings.ConnectionReferences.ConnectionId | Should -Be '2a1b2c3d4e5f60718293a4b5c6d7e8f2'
            $files = git -C "$client.git" ls-tree -r --name-only export-solutions/77 solutions/HelpdeskAgent/src
            $files | Should -Contain 'solutions/HelpdeskAgent/src/WebResources/out/con_trace.log'
            $files | Should -Not -BeLike '*botcomponents*'
        }

        It 'opens no pull request when nothing changed' {
            $client = New-ClientRepository
            & "$scripts/Export-Solution.ps1" -ConfigurationRoot $client -Solution HelpdeskAgent 6>$null
            git -C $client status --porcelain | Should -BeNullOrEmpty
            git -C "$client.git" branch --list 'export-solutions/*' | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
        }

        It 'reads nothing from the tenant when <Name>' -ForEach @(
            @{ Name = 'the name is a display name'; Request = @{ Solution = 'Helpdesk Agent'; Environment = 'dev' }; Expected = '*not a unique name*' }
            @{ Name = 'a new solution has no environment'; Request = @{ Solution = 'NewAgent' }; Expected = '*Fill in the environment*' }
            @{ Name = 'the solution comes from another environment'; Request = @{ Solution = 'HelpdeskAgent'; Environment = 'hr-dev' }; Expected = '*comes from dev, not from hr-dev*' }
            @{ Name = 'the environment has no file'; Request = @{ Solution = 'NewAgent'; Environment = 'hr-dev' }; Expected = "*no environment 'hr-dev'*" }
            @{ Name = 'the environment is a path'; Request = @{ Solution = 'NewAgent'; Environment = '../dev' }; Expected = "*no environment '../dev'*" }
            @{ Name = 'the environment is not for development'; Request = @{ Solution = 'NewAgent'; Environment = 'prod' }; Expected = '*prod is a prod environment*' }
        ) {
            $client = New-ClientRepository
            { & "$scripts/Export-Solution.ps1" -ConfigurationRoot $client @Request 6>$null } | Should -Throw $Expected
            $pacCalls | Should -BeNullOrEmpty
        }
    }

    Context 'Build-Solution.ps1' {
        BeforeEach {
            $script:client = New-ClientRepository
            $script:package = Join-Path $TestDrive ([guid]::NewGuid())

            function Invoke-Build {
                param([hashtable] $Request = @{ Solution = 'changed' })

                (& "$scripts/Build-Solution.ps1" -ConfigurationRoot $client -OutputDirectory $package @Request 6>&1 | ForEach-Object { "$_" }) -join "`n"
            }
        }

        It 'builds only what the last commit changed, in the order of dependsOn' {
            Add-Solution $client Shared
            Add-Solution $client Agent "environments: { dev: dev, test: test, prod: prod }`ndependsOn: [Shared]"
            Save-Client $client
            $log = Invoke-Build
            $solutions = Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json
            $solutions.name | Should -Be 'Shared', 'Agent'
            $solutions.version | Should -Be '1.2.0.77', '1.2.0.77'
            $solutions[0].agents | Should -Be 'con_helpdesk'
            $solutions[0].environments.acc.domain | Should -Be 'contoso-agents-acc'
            $solutions[1].environments.psobject.Properties.Name | Should -Be 'test', 'prod'
            ([xml](Get-Content "$package/Agent.zip" -Raw)).ImportExportXml.SolutionManifest.Version | Should -Be '1.2.0.77'
            foreach ($stage in 'test', 'acc', 'prod') { $log | Should -BeLike "*variable=$stage;isOutput=true]true*" }
            $log | Should -BeLike '*Shared 1.2.0.77: test, acc, prod*Agent 1.2.0.77: test, prod*'
            $pacCalls | Where-Object { $_ -like 'solution pack*' -and $_ -notlike '*--packagetype Managed' } | Should -BeNullOrEmpty
        }

        It 'builds for the environments of a business line' {
            Add-Solution $client Ledger 'environments: { dev: finance-dev, prod: finance-prod }'
            Copy-Item "$client/solutions/Ledger/settings/prod.json" "$client/solutions/Ledger/settings/finance-prod.json"
            Invoke-Build @{ Solution = 'Ledger' } | Should -BeLike '*Ledger 1.2.0.77: prod*'
            (Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json).environments.prod.domain | Should -Be 'contoso-finance-prod'
        }

        It 'leaves out settings that have no value' {
            $null = Invoke-Build @{ Solution = 'HelpdeskAgent' }
            $settings = Get-Content "$package/HelpdeskAgent.test.json" -Raw | ConvertFrom-Json
            $settings.EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl'
            $settings.EnvironmentVariables[0].psobject.Properties.Name | Should -Be 'SchemaName', 'Value'
            (Get-Content "$package/HelpdeskAgent.prod.json" -Raw | ConvertFrom-Json).EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl', 'con_Mode'
        }

        It 'stops at the last stage that is asked for' {
            $log = Invoke-Build @{ Solution = 'HelpdeskAgent'; LastStage = 'test' }
            $log | Should -BeLike '*variable=test;isOutput=true]true*variable=acc;isOutput=true]false*variable=prod;isOutput=true]false*'
        }

        It 'stops before the stage that misses a value, and warns' {
            Edit-Json "$client/solutions/HelpdeskAgent/settings/acc.json" { $_.EnvironmentVariables[0].Value = '' }
            $log = Invoke-Build @{ Solution = 'HelpdeskAgent' }
            $log | Should -BeLike '*type=warning]solutions/HelpdeskAgent/settings/acc.json: environment variable con_ApiUrl has no value.*'
            $log | Should -BeLike '*variable=test;isOutput=true]true*variable=acc;isOutput=true]false*variable=prod;isOutput=true]false*'
        }

        It 'warns about a connection reference without a connection, and goes on' {
            Edit-Json "$client/solutions/HelpdeskAgent/settings/prod.json" { $_.ConnectionReferences[0].ConnectionId = '' }
            Invoke-Build @{ Solution = 'HelpdeskAgent' } | Should -BeLike '*type=warning]*prod.json: con_sharepoint_1 has no connection*variable=prod;isOutput=true]true*'
            (Get-Content "$package/HelpdeskAgent.prod.json" -Raw | ConvertFrom-Json).ConnectionReferences | Should -BeNullOrEmpty
        }

        It 'deploys nothing when the last commit removed the solution' {
            Remove-Item "$client/solutions/HelpdeskAgent" -Recurse
            Save-Client $client
            $log = Invoke-Build
            $log | Should -BeLike '*There is nothing to deploy*'
            $log | Should -Not -BeLike '*isOutput=true]true*'
        }

        It 'fails when <Name>' -ForEach @(
            @{ Name = 'the solution does not exist'; Solution = 'Other'; Change = {}; Expected = "There is no solution 'Other'*" }
            @{ Name = 'the name is a path'; Solution = '../solutions/HelpdeskAgent'; Change = {}; Expected = 'There is no solution*' }
            @{
                Name = 'TEST misses a value'; Solution = 'HelpdeskAgent'; Expected = 'TEST cannot be deployed yet*'
                Change = { Remove-Item "$client/solutions/HelpdeskAgent/settings/test.json" }
            }
            @{
                Name = 'solutions depend on each other'; Solution = 'One', 'Two'; Expected = '*in a circle: One, Two*'
                Change = {
                    Add-Solution $client One "environments: { dev: dev }`ndependsOn: [Two]"
                    Add-Solution $client Two "environments: { dev: dev }`ndependsOn: [One]"
                }
            }
        ) {
            & $Change
            { Invoke-Build @{ Solution = $Solution } } | Should -Throw $Expected
        }

        It 'refuses another branch than main' {
            $env:BUILD_SOURCEBRANCH = 'refs/heads/feature'
            try { { Invoke-Build } | Should -Throw 'Only the branch main*' } finally { $env:BUILD_SOURCEBRANCH = 'refs/heads/main' }
        }
    }

    Context 'Check of a pull request' {
        BeforeAll {
            # A pull request with two commits, merged into main the way Azure DevOps does it for the check.
            $script:client = New-ClientRepository
            git -C $client checkout --quiet -b feature
            Add-Solution $client Shared
            Save-Client $client
            Add-Solution $client Ledger 'environments: { dev: finance-dev, prod: finance-prod }'
            Save-Client $client
            git -C $client checkout --quiet main
            git -C $client -c user.name=test -c user.email=test@contoso.com merge --quiet --no-ff -m 'Merge pull request 12' feature

            $script:package = Join-Path $TestDrive ([guid]::NewGuid())
            $global:pacCalls = [System.Collections.Generic.List[string]]::new()
            $env:BUILD_SOURCEBRANCH = 'refs/pull/12/merge'
            try {
                $script:log = (& "$scripts/Build-Solution.ps1" -ConfigurationRoot $client -OutputDirectory $package -Solution changed -CheckOnly 6>&1 | ForEach-Object { "$_" }) -join "`n"
            } finally { $env:BUILD_SOURCEBRANCH = 'refs/heads/main' }
        }

        BeforeEach { $script:reports = Join-Path $TestDrive ([guid]::NewGuid()) }

        It 'only runs when the pull request changes a solution' {
            $validate = (Get-Content "$root/templates/stages/validate.yml" -Raw | ConvertFrom-Yaml)['stages'][0]
            $check = (Get-Content "$root/templates/stages/check-solutions.yml" -Raw | ConvertFrom-Yaml)['stages'][0]
            $step = $validate['jobs'][0]['steps'] | Where-Object { $_['name'] -eq 'solutions' }
            $check['condition'].Contains("dependencies.$($validate['stage']).outputs['$($validate['jobs'][0]['job']).$($step['name']).changed']") | Should -BeTrue

            Push-Location $client
            try {
                & ([scriptblock]::Create($step['pwsh'])) 6>&1 | Should -Be '##vso[task.setvariable variable=changed;isOutput=true]true'
                git -C $client reset --quiet --hard 'HEAD^1'
                Save-Client $client
                & ([scriptblock]::Create($step['pwsh'])) 6>&1 | Should -Be '##vso[task.setvariable variable=changed;isOutput=true]false'
            } finally { Pop-Location }
        }

        It 'builds what all commits of the pull request changed, and only warns about missing values' {
            (Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json).name | Should -Be 'Ledger', 'Shared'
            $log | Should -BeLike '*type=warning]solutions/Ledger/settings/finance-prod.json: environment variable con_ApiUrl has no value.*'
            $log | Should -Not -BeLike '*isOutput=true*'
        }

        It 'checks every solution in its own DEV environment and keeps the reports' {
            & "$scripts/Test-Solution.ps1" -PackageDirectory $package -ReportDirectory $reports 6>$null
            $calls = $pacCalls | Select-Object -Skip 1
            $calls | Should -HaveCount 2
            $calls[0] | Should -BeLike 'solution check --environment https://finance-dev.crm4.dynamics.com --path *Ledger.zip *'
            $calls[1] | Should -BeLike 'solution check --environment https://dev.crm4.dynamics.com --path *Shared.zip *'
            (Get-ChildItem $reports -Recurse -File).Name | Sort-Object | Should -Be 'Ledger.sarif', 'Shared.sarif'
        }

        It 'fails when a solution has a critical issue, after checking all of them' {
            $checkerResult.Ledger = 'Critical High Medium Low Informational', '       2    0      0   0             0'
            { & "$scripts/Test-Solution.ps1" -PackageDirectory $package -ReportDirectory $reports 6>$null } | Should -Throw 'Correct the critical issues*: Ledger.'
            "$reports/Shared/Shared.sarif" | Should -Exist
        }

        It 'fails when the solution checker gives no result' {
            $checkerResult.Ledger = 'The analysis is still running.'
            { & "$scripts/Test-Solution.ps1" -PackageDirectory $package -ReportDirectory $reports 6>$null } | Should -Throw '*gave no result for Ledger*'
        }

        It 'does not sign in when the pull request only removes solutions, and still has a report to publish' {
            $empty = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
            '[]' | Set-Content "$empty/solutions.json"
            & "$scripts/Test-Solution.ps1" -PackageDirectory $empty -ReportDirectory $reports 6>$null
            $pacCalls | Should -BeNullOrEmpty
            Get-ChildItem $reports -File | Should -HaveCount 1
        }
    }

    Context 'Deploy-Solution.ps1' {
        BeforeAll {
            $client = New-ClientRepository
            Add-Solution $client Agent "environments: { dev: dev, test: test }`ndependsOn: [HelpdeskAgent]"
            $script:package = Join-Path $TestDrive ([guid]::NewGuid())
            $global:pacCalls = [System.Collections.Generic.List[string]]::new()
            & "$scripts/Build-Solution.ps1" -ConfigurationRoot $client -OutputDirectory $package -Solution Agent, HelpdeskAgent 6>$null
        }

        It 'installs new solutions, upgrades existing ones and publishes the agents' {
            $versionInTenant.HelpdeskAgent = @{ version = '1.2.0.9'; ismanaged = $true }
            & "$scripts/Deploy-Solution.ps1" -PackageDirectory $package -Stage test 6>$null
            $calls = $pacCalls | Select-Object -Skip 1
            $calls | Should -HaveCount 4
            $calls[0] | Should -BeLike "solution import --environment https://test.crm4.dynamics.com --path *HelpdeskAgent.zip *--stage-and-upgrade --settings-file *HelpdeskAgent.test.json"
            $calls[1] | Should -Be 'copilot publish --environment https://test.crm4.dynamics.com --bot con_helpdesk'
            $calls[2] | Should -BeLike 'solution import *Agent.zip*'
            $calls[2] | Should -Not -BeLike '*--stage-and-upgrade*'
        }

        It 'deploys only the solutions that have this stage' {
            & "$scripts/Deploy-Solution.ps1" -PackageDirectory $package -Stage prod 6>$null
            $pacCalls | Where-Object { $_ -like 'solution import*' } | Should -BeLike '*https://prod.crm4.dynamics.com*HelpdeskAgent.zip*'
        }

        It 'only publishes again when the version is already there' {
            $versionInTenant.HelpdeskAgent = @{ version = '1.2.0.77'; ismanaged = $true }
            & "$scripts/Deploy-Solution.ps1" -PackageDirectory $package -Stage prod 6>$null
            $pacCalls | Select-Object -Skip 1 | Should -Be 'copilot publish --environment https://prod.crm4.dynamics.com --bot con_helpdesk'
        }

        It 'changes nothing when one solution is <Name>' -ForEach @(
            @{ Name = 'newer'; Version = @{ version = '1.2.0.78'; ismanaged = $true }; Expected = '*1.2.0.78, which is newer than 1.2.0.77*' }
            @{ Name = 'unmanaged'; Version = @{ version = '1.0.0.0'; ismanaged = $false }; Expected = '*unmanaged version of Agent*' }
        ) {
            $versionInTenant.Agent = $Version
            { & "$scripts/Deploy-Solution.ps1" -PackageDirectory $package -Stage test 6>$null } | Should -Throw $Expected
            $pacCalls | Where-Object { $_ -notlike 'auth create*' } | Should -BeNullOrEmpty
        }
    }

    Context 'Stages of deploy-solutions' {
        BeforeAll {
            $script:stages = (Get-Content (Join-Path $root 'templates/stages/deploy-solutions.yml') -Raw | ConvertFrom-Yaml)['stages']

            function Test-and { param($Values) $Values -notcontains $false }
            function Test-or { param($Values) $Values -contains $true }
            function Test-eq { param($Values) $Values[0] -eq $Values[1] }
            function Test-ne { param($Values) $Values[0] -ne $Values[1] }
            function Test-in { param($Values) $Values[0] -in $Values[1..9] }

            # Works out the conditions like Azure DevOps does, and returns the stages that deploy something.
            function Get-DeployedStage {
                param([string] $Build, [string[]] $Selected, [hashtable] $Result)

                $results = @{ Build = $Build }
                $outputs = @{}
                foreach ($stage in 'test', 'acc', 'prod') { $outputs[$stage] = "$($stage -in $Selected)" }
                foreach ($stage in $stages) {
                    $condition = $stage['condition'] -replace "dependencies\.Build\.outputs\['Build\.solutions\.(\w+)'\]", '$outputs["$1"]' `
                        -replace 'dependencies\.(\w+)\.result', '$results["$1"]' -replace '\)', '))' -replace '\b(and|or|eq|ne|in)\(', '(Test-$1 @('
                    $name = $stage['stage']
                    $results[$name] = (& ([scriptblock]::Create($condition))) ? ($Result[$name] ?? 'Succeeded') : 'Skipped'
                    if ($results[$name] -like 'Succeeded*') { $name }
                }
            }
        }

        It 'deploys <Expected> when <Name>' -ForEach @(
            @{ Name = 'everything goes well'; Build = 'Succeeded'; Selected = 'test', 'acc', 'prod'; Result = @{}; Expected = 'Test', 'Acc', 'Prod' }
            @{ Name = 'the build has warnings'; Build = 'SucceededWithIssues'; Selected = 'test', 'acc'; Result = @{}; Expected = 'Test', 'Acc' }
            @{ Name = 'a client has no ACC'; Build = 'Succeeded'; Selected = 'test', 'prod'; Result = @{}; Expected = 'Test', 'Prod' }
            @{ Name = 'a client only has PROD'; Build = 'Succeeded'; Selected = 'prod'; Result = @{}; Expected = 'Prod' }
            @{ Name = 'nobody approves ACC in time'; Build = 'Succeeded'; Selected = 'test', 'acc', 'prod'; Result = @{ Acc = 'Skipped' }; Expected = 'Test' }
            @{ Name = 'the deployment to TEST fails'; Build = 'Succeeded'; Selected = 'test', 'acc', 'prod'; Result = @{ Test = 'Failed' }; Expected = @() }
            @{ Name = 'the build failed'; Build = 'Failed'; Selected = 'test', 'acc', 'prod'; Result = @{}; Expected = @() }
        ) {
            @(Get-DeployedStage $Build $Selected $Result) | Should -Be $Expected
        }

        It 'deploys to TEST without approval' {
            $jobs = ($stages | Where-Object { $_['stage'] -eq 'Test' })['jobs']
            $jobs | Where-Object { $_.Contains('deployment') -or $_.Contains('environment') } | Should -BeNullOrEmpty
        }

        It 'deploys to ACC and PROD only through an environment that can require approval' {
            foreach ($stage in $stages | Where-Object { $_['stage'] -ne 'Test' }) {
                foreach ($job in $stage['jobs']) {
                    $job.Contains('deployment') | Should -BeTrue
                    $job['environment'] | Should -Be "`${{ parameters.$($stage['stage'].ToLowerInvariant())ApprovalEnvironment }}"
                }
            }
        }
    }
}
