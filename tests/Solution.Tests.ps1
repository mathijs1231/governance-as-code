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
            BUILD_REQUESTEDFOR = 'Jane Doe'; AGENT_TEST_CLIENT_ID = ''; AGENT_TEST_REFRESH_TOKEN = ''; AGENT_TEMPDIRECTORY = ''; PAC_ADO_ID_TOKEN_REQUEST_URL = ''; PAC_ADO_ID_TOKEN_REQUEST_TOKEN = ''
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
                'solution pack' {
                    Copy-Item (Join-Path $option['--folder'] 'Other/Solution.xml') $option['--zipfile']
                    Get-ChildItem (Join-Path $option['--folder'] botcomponents) -Name -ErrorAction Ignore | Set-Content "$($option['--zipfile']).txt"
                }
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
                'solution import' {
                    if ($global:importResult.Count) {
                        $global:importResult.Dequeue()
                        git rev-parse --verify --quiet no-such-commit
                    } else { $global:LASTEXITCODE = 0 }
                }
                'copilot publish' {
                    $result = $global:publishResult.Count -gt 1 ? $global:publishResult.Dequeue() : $global:publishResult.Peek()
                    $result
                    # A real program with an exit code, because that is what stops a script.
                    if ($result -like 'Error:*') { git rev-parse --verify --quiet no-such-commit }
                }
            }
        }

        # One answer for each time that the CLI publishes. The last one stays.
        function Set-PublishResult { $global:publishResult = [System.Collections.Generic.Queue[string]]::new([string[]]$args) }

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

        # Adds a flow to a solution, in the form in which the Power Platform CLI unpacks it.
        function Add-Flow {
            param([string] $Client, [string] $Solution, [string] $Name, [string] $Id, [int] $State = 1)

            $folder = New-Item "$Client/solutions/$Solution/src/Workflows" -ItemType Directory -Force
            "<Workflow WorkflowId=`"{$Id}`" Name=`"$Name`"><Category>5</Category><StateCode>$State</StateCode></Workflow>" | Set-Content "$folder/$Name-$Id.json.data.xml"
        }

        # Adds a copy of the example under another name.
        function Add-Solution {
            param([string] $Client, [string] $Name, [string] $Definition)

            Copy-Item "$Client/solutions/HelpdeskAgent" "$Client/solutions/$Name" -Recurse
            $file = "$Client/solutions/$Name/src/Other/Solution.xml"
            (Get-Content $file -Raw).Replace('<UniqueName>HelpdeskAgent<', "<UniqueName>$Name<") | Set-Content $file -NoNewline
            if ($Definition) { $Definition | Set-Content "$Client/solutions/$Name/solution.yaml" }
        }

        # Adds a separate environment for the tests of the agents.
        function Add-EvalEnvironment {
            param([string] $Client)

            (Get-Content "$Client/environments/test.yaml" -Raw).Replace('contoso-agents-test', 'contoso-agents-eval').Replace('CON-AGENTS-TEST', 'CON-AGENTS-TEST-EVAL') | Set-Content "$Client/environments/eval.yaml"
        }

        # Adds a test set to an agent, in the form in which Copilot Studio exports it. The first question becomes the ID.
        function Add-TestSet {
            param([string] $Source, [string] $Agent, [string] $Name, [string[]] $Question)

            foreach ($item in @($Name) + $Question) {
                $folder = New-Item "$Source/botcomponents/mspva_$Agent-$($Question[0])-$item" -ItemType Directory
                $parent = $item -eq $Name ? '' : "<parentbotcomponentid><schemaname>mspva_$Agent-$($Question[0])-$Name</schemaname></parentbotcomponentid>"
                "<botcomponent schemaname=`"$($folder.Name)`"><componenttype>19</componenttype><name>$item</name>$parent<parentbotid><schemaname>$Agent</schemaname></parentbotid></botcomponent>" |
                    Set-Content "$folder/botcomponent.xml"
                ($item -eq $Name ? 'kind: EvaluationSet' : "kind: EvaluationData`nrows:`n  - input: $item") | Set-Content "$folder/data"
            }
        }

        # These run the same steps as the templates, each of them as a separate call.
        function Invoke-ExportStep {
            param([string] $ConfigurationRoot, [string] $Solution)

            $for = @{ ConfigurationRoot = $ConfigurationRoot; WorkDirectory = Join-Path $TestDrive ([guid]::NewGuid()); Solution = $Solution }
            $file = Join-Path $TestDrive 'pull-request.json'
            # Azure DevOps checks out a commit, not a branch.
            git -C $ConfigurationRoot checkout --quiet --detach main
            & "$scripts/Resume-PullRequest.ps1" -ConfigurationRoot $ConfigurationRoot -Branch "export-solutions/$Solution" -ReplacedFolder "solutions/$Solution/src" 6>$null 2>$null
            foreach ($action in 'Check', 'Publish', 'Export') { & "$scripts/Export-Solution.ps1" -Action $action @for 6>$null }
            & "$scripts/Export-Solution.ps1" -Action Write @for -PullRequestFile $file 6>$null 2>$null
            & "$root/scripts/validation/Test-Configuration.ps1" -ConfigurationRoot $ConfigurationRoot 6>$null
            & "$scripts/New-PullRequest.ps1" -ConfigurationRoot $ConfigurationRoot -PullRequestFile $file 6>$null 2>$null
        }

        # The next ones return the log.
        function Invoke-BuildStep {
            param([string] $ConfigurationRoot, [string] $OutputDirectory, [string] $Solution, [string] $LastStage = 'prod', [switch] $CheckOnly)

            $for = @{ ConfigurationRoot = $ConfigurationRoot; OutputDirectory = $OutputDirectory; CheckOnly = $CheckOnly }
            $(
                & "$scripts/Build-Solution.ps1" -Action Choose @for -Solution $Solution
                & "$scripts/Build-Solution.ps1" -Action Pack @for
                & "$scripts/Build-Solution.ps1" -Action Settings @for -LastStage $LastStage
            ) 6>&1 | ForEach-Object { "$_" }
        }

        function Invoke-CheckerStep {
            param([string] $PackageDirectory, [string] $ReportDirectory)

            & "$scripts/Test-Solution.ps1" -Action Run -PackageDirectory $PackageDirectory -ReportDirectory $ReportDirectory 6>$null
            & "$scripts/Test-Solution.ps1" -Action Judge -PackageDirectory $PackageDirectory 6>$null
        }

        function Invoke-DeployStep {
            param([string] $PackageDirectory, [string] $Stage)

            $problem = $null
            $imported = $false
            foreach ($action in 'Check', 'Import', 'Publish', 'Verify') {
                if ($problem -and -not ($action -eq 'Verify' -and $imported)) { continue }
                try {
                    & "$scripts/Deploy-Solution.ps1" -Action $action -PackageDirectory $PackageDirectory -Stage $Stage 6>&1 | ForEach-Object {
                        if ("$_" -eq '##vso[task.setvariable variable=solutionsImported]true') { $imported = $true }
                        "$_"
                    }
                } catch { $problem = "$problem$_`n" }
            }
            if ($problem) { throw $problem }
        }

        function Invoke-AgentTestStep {
            param([hashtable] $Find = @{ PackageDirectory = $package; Stage = 'test' })

            $found = $false
            & "$scripts/Test-Agent.ps1" -Action Find @Find 6>&1 | ForEach-Object {
                if ("$_" -eq '##vso[task.setvariable variable=agentTestsFound]true') { $found = $true }
                "$_"
            }
            if (-not $found) { return }
            & "$scripts/Test-Agent.ps1" -Action Run 6>&1 | ForEach-Object { "$_" }
            & "$scripts/Test-Agent.ps1" -Action Judge 6>&1 | ForEach-Object { "$_" }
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
        Remove-Variable pacCalls, exportedSource, checkerResult, publishResult, importResult -Scope Global
    }

    BeforeEach {
        $global:pacCalls = [System.Collections.Generic.List[string]]::new()
        $global:exportedSource = $example
        $global:checkerResult = @{}
        $global:importResult = [System.Collections.Generic.Queue[string]]::new() # One for each import that is refused.
        # What the CLI writes. The dots are its progress.
        Set-PublishResult '......Published successfully! 11111111-0000-0000-0000-000000000001 Succeeded [12/31/2026 19:00:05].'
        Mock Start-Sleep {}
        $script:versionInTenant = @{}
        $script:regionInTenant = @{ 'agents-dev' = 'europe'; 'finance-dev' = 'switzerland' }
        $script:flowsOn = @('aaaaaaaa-0000-0000-0000-000000000001')
        $script:connected = @('con_sharepoint_1')
        $script:openPullRequest = $null
        Mock Invoke-RestMethod { @{ pullRequestId = 12 } } -ParameterFilter { $Uri -like '*/pullrequests?*' -and $Method -eq 'Post' }
        Mock Invoke-RestMethod { @{ value = @($openPullRequest | Where-Object { $_ }) } } -ParameterFilter { $Uri -like '*/pullrequests?*searchCriteria.status=active*' }
        Mock Invoke-RestMethod {
            # Two pages, to check that both are read.
            $second = "$Uri" -like '*page=2'
            $names = $second ? @('agents-eval', 'agents-test', 'agents-acc', 'agents-prod') : @('agents-dev', 'finance-dev')
            $page = @{ value = @($names | ForEach-Object { @{ name = "id-$_"; location = $regionInTenant[$_]; properties = @{ linkedEnvironmentMetadata = @{ domainName = "contoso-$_"; instanceUrl = "https://$($_ -replace '^agents-').crm4.dynamics.com/" } } } }) }
            if (-not $second) { $page.nextLink = "$Uri&page=2" }
            [pscustomobject]$page
        } -ParameterFilter { "$Uri" -like 'https://api.bap.microsoft.com/*' }
        Mock Invoke-RestMethod {
            $name = [regex]::Match([uri]::UnescapeDataString("$Uri"), "uniquename eq '(\w+)'").Groups[1].Value
            @{ value = @($versionInTenant[$name] | Where-Object { $_ }) }
        } -ParameterFilter { "$Uri" -like '*/api/data/v9.2/solutions*' }
        Mock Invoke-RestMethod { @{ value = @($flowsOn | ForEach-Object { @{ workflowid = $_ } }) } } -ParameterFilter { "$Uri" -like '*/api/data/v9.2/workflows*statecode eq 1' }
        Mock Invoke-RestMethod { @{ value = @($connected | ForEach-Object { @{ connectionreferencelogicalname = $_ } }) } } -ParameterFilter { "$Uri" -like '*/api/data/v9.2/connectionreferences*connectionid ne null' }
    }

    Context 'Connect-PowerPlatform.ps1' {
        It 'signs in with the service connection and finds the URL on any page' {
            $urls = & "$scripts/Connect-PowerPlatform.ps1" -Domain contoso-agents-dev, contoso-agents-prod
            $urls['contoso-agents-dev'] | Should -Be 'https://dev.crm4.dynamics.com'
            $urls['contoso-agents-prod'] | Should -Be 'https://prod.crm4.dynamics.com'
            $pacCalls | Should -Be 'auth create --azureDevOpsFederated --tenant tenant-id --applicationId app-id'
            $env:PAC_ADO_ID_TOKEN_REQUEST_URL | Should -Be 'https://dev.azure.com/oidc?api-version=7.1&serviceConnectionId=connection-id'
        }

        It 'stops when the environment does not exist' {
            { & "$scripts/Connect-PowerPlatform.ps1" -Domain contoso-agents-hr } | Should -Throw '*0 environments*contoso-agents-hr*'
        }
    }

    Context 'Invoke-SolutionRequest.ps1' {
        BeforeEach {
            $script:client = New-ClientRepository -WithoutSolution
            Copy-Item "$root/client-template/pipelines" $client -Recurse
            $script:request = @{ ConfigurationRoot = $client; Solution = 'LedgerAgent'; BusinessLine = 'finance'; PullRequestFile = Join-Path $TestDrive 'pull-request.json' }
        }

        It 'writes the environments and the pipelines of a solution, and the export then adds the rest' {
            Add-EvalEnvironment $client
            & "$scripts/Invoke-SolutionRequest.ps1" @request
            $targets = (Get-Content "$client/solutions/LedgerAgent/solution.yaml" -Raw | ConvertFrom-Yaml -Ordered).environments
            $targets.Keys | Should -Be 'dev', 'eval', 'prod'
            $targets.Values | Should -Be 'finance-dev', 'eval', 'finance-prod'
            $files = git -C $client diff --cached --name-only
            $files | Should -Be 'pipelines/solutions/LedgerAgent/deploy.yml', 'pipelines/solutions/LedgerAgent/export.yml', 'solutions/LedgerAgent/solution.yaml'
            $deploy = Get-Content "$client/pipelines/solutions/LedgerAgent/deploy.yml" -Raw
            $deploy | Should -Not -BeLike '*SolutionName*'
            foreach ($text in $deploy, (Get-Content "$client/pipelines/solutions/LedgerAgent/export.yml" -Raw)) {
                @(($text | ConvertFrom-Yaml).variables.group) | Should -Contain 'otap-finance'
            }
            ($deploy | ConvertFrom-Yaml).trigger.paths.include | Should -Be 'solutions/LedgerAgent/*'
            { & "$root/scripts/validation/Test-Configuration.ps1" -ConfigurationRoot $client 6>$null } | Should -Not -Throw

            Save-Client $client
            Invoke-ExportStep $client LedgerAgent
            "$client/solutions/LedgerAgent/settings/eval.json" | Should -Exist
            $settings = Get-Content "$client/solutions/LedgerAgent/settings/finance-prod.json" -Raw | ConvertFrom-Json
            $settings.EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl', 'con_Mode'
            $settings.EnvironmentVariables.Value | Should -Be '', ''
            $settings.ConnectionReferences.LogicalName | Should -Be 'con_sharepoint_1'
            $calls = @($pacCalls | Where-Object { $_ -like 'solution publish*' -or $_ -like 'solution export*' })
            $calls | Should -HaveCount 3
            $calls | Should -BeLike '*--environment https://finance-dev.crm4.dynamics.com *'
            git -C "$client.git" diff --name-only main export-solutions/LedgerAgent | Should -Contain 'solutions/LedgerAgent/src/bots/con_helpdesk/bot.xml'
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'Post' -and ($Body | ConvertFrom-Json).title -eq 'Export LedgerAgent from finance-dev'
            }
        }

        It 'writes nothing when <Name>' -ForEach @(
            @{ Name = 'the name is a display name'; Change = @{ Solution = 'Ledger Agent' }; Expected = '*not a unique name*' }
            @{ Name = 'the OTAP line does not exist'; Change = @{ BusinessLine = "hr`nprod: prod" }; Expected = '*no hr*-dev to export from*There is: finance.' }
            @{ Name = 'the solution is already there'; Change = @{ Solution = 'Existing' }; Expected = '*already in solutions/*' }
        ) {
            $null = New-Item "$client/solutions/Existing" -ItemType Directory
            foreach ($key in $Change.Keys) { $request[$key] = $Change[$key] }
            { & "$scripts/Invoke-SolutionRequest.ps1" @request } | Should -Throw $Expected
            git -C $client status --porcelain solutions | Should -BeNullOrEmpty
        }
    }

    Context 'Export-Solution.ps1' {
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
            Invoke-ExportStep $client HelpdeskAgent

            $settings = Get-Content "$client/solutions/HelpdeskAgent/settings/prod.json" -Raw | ConvertFrom-Json
            $settings.EnvironmentVariables.SchemaName | Should -Be 'con_ApiUrl', 'con_New'
            $settings.EnvironmentVariables.Value | Should -Be 'https://helpdesk-prod.contoso.com', ''
            $settings.ConnectionReferences.ConnectionId | Should -Be '2a1b2c3d4e5f60718293a4b5c6d7e8f2'
            $files = git -C "$client.git" ls-tree -r --name-only export-solutions/HelpdeskAgent solutions/HelpdeskAgent/src
            $files | Should -Contain 'solutions/HelpdeskAgent/src/WebResources/out/con_trace.log'
            $files | Should -Not -BeLike '*botcomponents*'
        }

        It 'adds no settings for EVAL when the solution has no agent' {
            $client = New-ClientRepository
            Add-EvalEnvironment $client
            'environments: { dev: dev, eval: eval, test: test }' | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            $global:exportedSource = Join-Path $TestDrive ([guid]::NewGuid())
            Copy-Item $example $exportedSource -Recurse
            Remove-Item "$exportedSource/bots", "$exportedSource/botcomponents" -Recurse
            Save-Client $client
            Invoke-ExportStep $client HelpdeskAgent
            "$client/solutions/HelpdeskAgent/settings/test.json" | Should -Exist
            "$client/solutions/HelpdeskAgent/settings/eval.json" | Should -Not -Exist
            { & "$root/scripts/validation/Test-Configuration.ps1" -ConfigurationRoot $client 6>$null } | Should -Not -Throw
        }

        It 'opens no pull request when nothing changed' {
            $client = New-ClientRepository
            Invoke-ExportStep $client HelpdeskAgent
            git -C $client status --porcelain | Should -BeNullOrEmpty
            git -C "$client.git" branch --list 'export-solutions/*' | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
        }

        It 'adds a commit to the open pull request, and keeps what people filled in there' {
            $client = New-ClientRepository
            $global:exportedSource = Join-Path $TestDrive ([guid]::NewGuid())
            Copy-Item $example $exportedSource -Recurse
            'first' | Set-Content "$exportedSource/note.txt"
            Invoke-ExportStep $client HelpdeskAgent

            # Somebody fills in a value in the pull request, and both the source and another file change on main.
            $branch = 'export-solutions/HelpdeskAgent'
            Edit-Json "$client/solutions/HelpdeskAgent/settings/test.json" { $_.EnvironmentVariables[0].Value = 'https://filled-in.contoso.com' }
            git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet --all -m 'Fill in'
            git -C $client push --quiet origin $branch 2>$null
            git -C $client checkout --quiet main
            'on main' | Set-Content "$client/solutions/HelpdeskAgent/src/note.txt"
            'new' | Set-Content "$client/environments.txt"
            Save-Client $client

            $script:openPullRequest = @{ pullRequestId = 12; title = 'Export HelpdeskAgent from dev' }
            'second' | Set-Content "$exportedSource/note.txt"
            Invoke-ExportStep $client HelpdeskAgent
            git -C "$client.git" show "${branch}:solutions/HelpdeskAgent/src/note.txt" | Should -Be 'second'
            git -C "$client.git" show "${branch}:solutions/HelpdeskAgent/settings/test.json" | Out-String | Should -BeLike '*https://filled-in.contoso.com*'
            git -C "$client.git" diff --name-only main $branch | Should -Be 'solutions/HelpdeskAgent/settings/test.json', 'solutions/HelpdeskAgent/src/note.txt'
            git -C "$client.git" log --format=%s "main..$branch" | Should -Contain 'Fill in'
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' }

            # The same export again is no reason for a commit, also when main changed.
            $before = git -C "$client.git" rev-parse $branch
            git -C $client checkout --quiet main
            'newer' | Set-Content "$client/environments.txt"
            Save-Client $client
            Invoke-ExportStep $client HelpdeskAgent
            git -C "$client.git" rev-parse $branch | Should -Be $before
        }

        It 'starts again from main when the branch has no open pull request' {
            $client = New-ClientRepository
            git -C $client checkout --quiet -b export-solutions/HelpdeskAgent
            'old' | Set-Content "$client/old.txt"
            git -C $client add --all
            git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'Old'
            git -C $client push --quiet origin export-solutions/HelpdeskAgent 2>$null
            git -C $client checkout --quiet main
            git -C $client branch --quiet -D export-solutions/HelpdeskAgent
            $global:exportedSource = Join-Path $TestDrive ([guid]::NewGuid())
            Copy-Item $example $exportedSource -Recurse
            'new' | Set-Content "$exportedSource/note.txt"
            Invoke-ExportStep $client HelpdeskAgent
            git -C "$client.git" diff --name-only main export-solutions/HelpdeskAgent | Should -Be 'solutions/HelpdeskAgent/src/note.txt'
            git -C "$client.git" log --format=%s export-solutions/HelpdeskAgent | Should -Not -Contain 'Old'
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' }
        }

        It 'stops at a conflict with main outside the source, and changes nothing' {
            $client = New-ClientRepository
            git -C $client checkout --quiet -b export-solutions/HelpdeskAgent
            'environments: { dev: dev, test: test }' | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet --all -m 'In the pull request'
            git -C $client push --quiet origin export-solutions/HelpdeskAgent 2>$null
            git -C $client checkout --quiet main
            'environments: { dev: dev, prod: prod }' | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            Save-Client $client
            $script:openPullRequest = @{ pullRequestId = 12; title = 'Export HelpdeskAgent from dev' }
            { Invoke-ExportStep $client HelpdeskAgent } | Should -Throw 'Pull request 12 has conflicts with main*solutions/HelpdeskAgent/solution.yaml.'
            $pacCalls | Should -BeNullOrEmpty
        }

        It 'reads nothing from the tenant when <Name>' -ForEach @(
            @{ Name = 'the name is a display name'; Solution = 'Helpdesk Agent'; Dev = 'dev'; Expected = '*not a unique name*' }
            @{ Name = 'the solution is not in the repository'; Solution = 'NewAgent'; Dev = 'dev'; Expected = '*Run the new-solution pipeline first*' }
            @{ Name = 'the environment has no file'; Solution = 'HelpdeskAgent'; Dev = 'hr-dev'; Expected = "*no environment 'hr-dev'*" }
            @{ Name = 'the environment is not for development'; Solution = 'HelpdeskAgent'; Dev = 'prod'; Expected = '*prod is a prod environment*' }
        ) {
            $client = New-ClientRepository
            "environments: { dev: $Dev }" | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            { & "$scripts/Export-Solution.ps1" -Action Check -ConfigurationRoot $client -WorkDirectory $TestDrive -Solution $Solution } | Should -Throw $Expected
            $pacCalls | Should -BeNullOrEmpty
        }
    }

    Context 'Build-Solution.ps1' {
        BeforeEach {
            $script:client = New-ClientRepository
            $script:package = Join-Path $TestDrive ([guid]::NewGuid())

            function Invoke-Build {
                param([hashtable] $Request = @{ Solution = 'HelpdeskAgent' })

                (Invoke-BuildStep $client $package @Request) -join "`n"
            }
        }

        It 'builds one solution for all its stages' {
            Add-Solution $client Shared
            Add-Solution $client Agent "environments: { dev: dev, test: test, prod: prod }`ndependsOn: [Shared]"
            $log = Invoke-Build @{ Solution = 'Agent' }
            $solution = Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json
            $solution.name | Should -Be 'Agent'
            $solution.version | Should -Be '1.2.0.77'
            $solution.dependsOn | Should -Be 'Shared'
            $solution.agents | Should -Be 'con_helpdesk'
            $solution.environments.prod.domain | Should -Be 'contoso-agents-prod'
            $solution.environments.psobject.Properties.Name | Should -Be 'test', 'prod'
            ([xml](Get-Content "$package/Agent.zip" -Raw)).ImportExportXml.SolutionManifest.Version | Should -Be '1.2.0.77'
            $log | Should -BeLike '*variable=test;isOutput=true]true*variable=acc;isOutput=true]false*variable=prod;isOutput=true]true*Agent 1.2.0.77: test, prod*'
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
            $log | Should -BeLike '*variable=eval;isOutput=true]false*variable=test;isOutput=true]true*variable=acc;isOutput=true]false*variable=prod;isOutput=true]false*'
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

        It 'fails when <Name>' -ForEach @(
            @{ Name = 'the solution does not exist'; Solution = 'Other'; Change = {}; Expected = "There is no solution 'Other'*" }
            @{ Name = 'the name is a path'; Solution = '../solutions/HelpdeskAgent'; Change = {}; Expected = 'There is no solution*' }
            @{
                Name = 'TEST misses a value'; Solution = 'HelpdeskAgent'; Expected = 'TEST cannot be deployed yet*'
                Change = { Remove-Item "$client/solutions/HelpdeskAgent/settings/test.json" }
            }
            @{
                Name = 'a shared test set does not exist'; Solution = 'HelpdeskAgent'; Expected = "solutions/Central has 0 test sets with the name 'Red teaming'*"
                Change = { Add-Solution $client Central "environments: { dev: dev }`nsharedTests: [{ testSet: Red teaming }]" }
            }
            @{
                Name = 'the solution is not exported yet'; Solution = 'HelpdeskAgent'; Expected = '*not exported yet*'
                Change = { Remove-Item "$client/solutions/HelpdeskAgent/src" -Recurse }
            }
        ) {
            & $Change
            { Invoke-Build @{ Solution = $Solution } } | Should -Throw $Expected
        }

        It 'gives every agent the shared test sets, and lets Test-Agent.ps1 run them' {
            Add-Solution $client Central "environments: { dev: dev }`nsharedTests: [{ testSet: Red teaming, passRate: 95, exclude: [con_voice] }]"
            Rename-Item "$client/solutions/Central/src/bots/con_helpdesk" con_central
            Add-TestSet "$client/solutions/Central/src" con_central 'Red teaming' 'Question 1', 'Question 2'
            Add-TestSet "$client/solutions/Central/src" con_central 'Other' 'Question 3'
            # The maker has an older copy, and asks for less.
            $source = "$client/solutions/HelpdeskAgent/src"
            Add-TestSet $source con_helpdesk 'Red teaming' 'Easy question'
            Add-TestSet $source con_helpdesk 'Release check' 'Own question'
            $null = New-Item "$source/bots/con_voice" -ItemType Directory
            Add-Content "$client/solutions/HelpdeskAgent/solution.yaml" "`n  - { agent: con_helpdesk, testSet: Red teaming, passRate: 1, connectionId: connection-of-a-test-user }"

            $null = Invoke-Build @{ Solution = 'HelpdeskAgent' }
            $solution = Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json
            $solution.agentTests.testSet | Should -Be 'Release check', 'Red teaming'
            $solution.agentTests[1].agent | Should -Be 'con_helpdesk'
            $solution.agentTests[1].passRate | Should -Be 95
            $solution.agentTests[1].connectionId | Should -Be 'connection-of-a-test-user'

            . "$root/scripts/configuration/TestSet.ps1"
            $sets = Get-TestSet $source | Sort-Object Name
            $sets.Name | Should -Be 'Red teaming', 'Release check'
            $sets.Agent | Should -Be 'con_helpdesk', 'con_helpdesk'
            $sets[0].Components.Name | Should -Be 'Red teaming', 'Question 1', 'Question 2'
            foreach ($component in $sets[0].Components) {
                $component.Id | Should -Match '^mspva_[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                Split-Path $component.Folder -Leaf | Should -Be $component.Id
            }
            Get-Content "$($sets[0].Components[2].Folder)/data" | Should -Contain '  - input: Question 2'

            # The next release updates the same test set.
            $null = Invoke-Build @{ Solution = 'HelpdeskAgent' }
            (Get-TestSet $source | Where-Object Name -EQ 'Red teaming').Components.Id | Should -Be $sets[0].Components.Id
        }

        It 'adds the shared test sets only in <Expected>, which tests the agents' -ForEach @(
            @{ Expected = 'EVAL'; Environments = 'dev: dev, eval: eval, test: test, prod: prod'; LastStage = 'eval'; Ready = 'true', 'false' }
            @{ Expected = 'TEST'; Environments = 'dev: dev, test: test, prod: prod'; LastStage = 'test'; Ready = 'false', 'true' }
        ) {
            Add-EvalEnvironment $client
            "environments: { $Environments }" | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            Copy-Item "$client/solutions/HelpdeskAgent/settings/test.json" "$client/solutions/HelpdeskAgent/settings/eval.json"
            Add-Solution $client Central "environments: { dev: dev }`nsharedTests: [{ testSet: Red teaming }]"
            Add-TestSet "$client/solutions/Central/src" con_central 'Red teaming' 'Question 1'
            $log = Invoke-Build @{ Solution = 'HelpdeskAgent'; LastStage = $LastStage }
            $log | Should -BeLike "*variable=eval;isOutput=true]$($Ready[0])*variable=test;isOutput=true]$($Ready[1])*variable=prod;isOutput=true]false*"
            $solution = Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json
            $solution.testStage | Should -Be $Expected
            $solution.environments.$LastStage.domain | Should -Be "contoso-agents-$LastStage"
            Get-ChildItem $package -Filter *.zip -Name | Sort-Object | Should -Be "HelpdeskAgent.$LastStage.zip", 'HelpdeskAgent.zip'
            Get-Content "$package/HelpdeskAgent.$LastStage.zip.txt" | Where-Object { $_ -like 'mspva_*' } | Should -HaveCount 2
            Get-Content "$package/HelpdeskAgent.zip.txt" | Where-Object { $_ -like 'mspva_*' } | Should -BeNullOrEmpty
        }

        It 'sends only a solution with an agent to EVAL, and the solution that it needs' {
            Add-EvalEnvironment $client
            $targets = 'environments: { dev: dev, eval: eval, test: test }'
            Copy-Item "$client/solutions/HelpdeskAgent/settings/test.json" "$client/solutions/HelpdeskAgent/settings/eval.json"
            foreach ($name in 'Shared', 'Ledger') {
                Add-Solution $client $name $targets
                Remove-Item "$client/solutions/$name/src/bots" -Recurse
            }
            Remove-Item "$client/solutions/Ledger/settings/eval.json"
            "$targets`ndependsOn: [Shared]" | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            foreach ($name in 'HelpdeskAgent', 'Shared', 'Ledger') {
                Invoke-Build @{ Solution = $name; LastStage = 'test' } | Should -BeLike "*variable=eval;isOutput=true]$("$($name -ne 'Ledger')".ToLowerInvariant())*variable=test;isOutput=true]true*"
            }
        }

        It 'lets the agent that has the shared test set keep it' {
            "environments: { dev: dev, test: test }`nsharedTests: [{ testSet: Red teaming }]" | Set-Content "$client/solutions/HelpdeskAgent/solution.yaml"
            Add-TestSet "$client/solutions/HelpdeskAgent/src" con_helpdesk 'Red teaming' 'Question 1'
            $null = Invoke-Build @{ Solution = 'HelpdeskAgent' }
            (Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json).agentTests.testSet | Should -Be 'Red teaming'
            "$client/solutions/HelpdeskAgent/src/botcomponents/mspva_con_helpdesk-Question 1-Red teaming" | Should -Exist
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
            Add-Solution $client NotExported
            Remove-Item "$client/solutions/NotExported/src" -Recurse
            Save-Client $client
            git -C $client checkout --quiet main
            git -C $client -c user.name=test -c user.email=test@contoso.com merge --quiet --no-ff -m 'Merge pull request 12' feature

            $script:package = Join-Path $TestDrive ([guid]::NewGuid())
            $global:pacCalls = [System.Collections.Generic.List[string]]::new()
            $env:BUILD_SOURCEBRANCH = 'refs/pull/12/merge'
            try {
                $script:log = (Invoke-BuildStep $client $package changed -CheckOnly) -join "`n"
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

        It 'checks every solution in the region of its own DEV environment and keeps the reports' {
            Invoke-CheckerStep $package $reports
            $calls = @($pacCalls | Where-Object { $_ -notlike 'auth create*' })
            $calls | Should -HaveCount 2
            $calls[0] | Should -BeLike 'solution check --environment https://finance-dev.crm4.dynamics.com --geo switzerland --path *Ledger.zip *'
            $calls[1] | Should -BeLike 'solution check --environment https://dev.crm4.dynamics.com --geo europe --path *Shared.zip *'
            (Get-ChildItem $reports -Recurse -File).Name | Sort-Object | Should -Be 'Ledger.sarif', 'Shared.sarif'
        }

        It 'fails when a solution has a critical issue, after checking all of them' {
            $checkerResult.Ledger = 'Critical High Medium Low Informational', '       2    0      0   0             0'
            { Invoke-CheckerStep $package $reports } | Should -Throw 'Correct the critical issues*: Ledger.'
            "$reports/Shared/Shared.sarif" | Should -Exist
        }

        It 'fails when the solution checker gives no result' {
            $checkerResult.Ledger = 'The analysis is still running.'
            { Invoke-CheckerStep $package $reports } | Should -Throw '*gave no result for Ledger*'
        }

        It 'does not send a solution anywhere when the region is unknown' {
            $regionInTenant.Clear()
            { Invoke-CheckerStep $package $reports } | Should -Throw "The region of environment 'contoso-finance-dev' is unknown*"
            $pacCalls | Should -HaveCount 1
        }

        It 'does not sign in when the pull request only removes solutions, and still has a report to publish' {
            $empty = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
            '[]' | Set-Content "$empty/solutions.json"
            Invoke-CheckerStep $empty $reports
            $pacCalls | Should -BeNullOrEmpty
            Get-ChildItem $reports -File | Should -HaveCount 1
        }
    }

    Context 'Deploy-Solution.ps1' {
        BeforeAll {
            $client = New-ClientRepository
            Add-Content "$client/solutions/HelpdeskAgent/solution.yaml" "`ndependsOn: [Shared]"
            Add-Flow $client HelpdeskAgent Notify 'aaaaaaaa-0000-0000-0000-000000000001'
            Add-Flow $client HelpdeskAgent Archive 'aaaaaaaa-0000-0000-0000-000000000002' -State 0
            $script:package = Join-Path $TestDrive ([guid]::NewGuid())
            $global:pacCalls = [System.Collections.Generic.List[string]]::new()
            $null = Invoke-BuildStep $client $package HelpdeskAgent
        }

        BeforeEach { $versionInTenant.Shared = @{ version = '1.0.0.0'; ismanaged = $true } }

        It 'installs a new solution, upgrades an existing one and publishes the agents' {
            $null = Invoke-DeployStep $package test
            $versionInTenant.HelpdeskAgent = @{ version = '1.2.0.9'; ismanaged = $true }
            $null = Invoke-DeployStep $package test
            $calls = @($pacCalls | Where-Object { $_ -notlike 'auth create*' })
            $calls | Should -HaveCount 4
            $calls[0] | Should -BeLike 'solution import --environment https://test.crm4.dynamics.com --path *HelpdeskAgent.zip *--settings-file *HelpdeskAgent.test.json'
            $calls[0] | Should -Not -BeLike '*--stage-and-upgrade*'
            $calls[2] | Should -BeLike 'solution import *--stage-and-upgrade*'
            $calls[1], $calls[3] | Should -Be (@('copilot publish --environment https://test.crm4.dynamics.com --bot con_helpdesk') * 2)
        }

        It 'changes nothing when the environment does not have a solution that it needs' {
            $versionInTenant.Remove('Shared')
            { Invoke-DeployStep $package test } | Should -Throw 'HelpdeskAgent needs Shared, and test does not have that yet. Deploy Shared there first.*'
            $pacCalls | Where-Object { $_ -notlike 'auth create*' } | Should -BeNullOrEmpty
        }

        It 'waits for the import of another solution, and not after another error' {
            $importResult.Enqueue('Error: Cannot start the requested operation [Import] because there is another [Import] running at this moment.')
            $null = Invoke-DeployStep $package test
            $pacCalls | Where-Object { $_ -like 'solution import*' } | Should -HaveCount 2
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 60 }
            $importResult.Enqueue('Error: a component is missing.')
            { Invoke-DeployStep $package test } | Should -Throw 'HelpdeskAgent is not imported in test*'
            $pacCalls | Where-Object { $_ -like 'solution import*' } | Should -HaveCount 3
        }

        It 'imports the file with the shared test sets only in the stage that has one' {
            $null = New-Item "$package/HelpdeskAgent.test.zip"
            try { foreach ($stage in 'test', 'prod') { $null = Invoke-DeployStep $package $stage } } finally { Remove-Item "$package/HelpdeskAgent.test.zip" }
            $imports = $pacCalls | Where-Object { $_ -like 'solution import*' }
            $imports[0] | Should -BeLike '*https://test.crm4.dynamics.com --path */HelpdeskAgent.test.zip *'
            $imports[1] | Should -BeLike '*https://prod.crm4.dynamics.com --path */HelpdeskAgent.zip *'
        }

        It 'only publishes again when the version is already there' {
            $versionInTenant.HelpdeskAgent = @{ version = '1.2.0.77'; ismanaged = $true }
            $null = Invoke-DeployStep $package prod
            $pacCalls | Where-Object { $_ -notlike 'auth create*' } | Should -Be 'copilot publish --environment https://prod.crm4.dynamics.com --bot con_helpdesk'
        }

        It 'changes nothing when the environment has <Name>' -ForEach @(
            @{ Name = 'a newer version'; Version = @{ version = '1.2.0.78'; ismanaged = $true }; Expected = '*1.2.0.78, which is newer than 1.2.0.77*' }
            @{ Name = 'an unmanaged version'; Version = @{ version = '1.0.0.0'; ismanaged = $false }; Expected = '*unmanaged version of HelpdeskAgent*' }
        ) {
            $versionInTenant.HelpdeskAgent = $Version
            { Invoke-DeployStep $package test } | Should -Throw $Expected
            $pacCalls | Where-Object { $_ -notlike 'auth create*' } | Should -BeNullOrEmpty
        }
    }

    Context 'Check after a deployment' {
        BeforeAll {
            $client = New-ClientRepository
            Add-Flow $client HelpdeskAgent Notify 'aaaaaaaa-0000-0000-0000-000000000001'
            Add-Flow $client HelpdeskAgent Archive 'aaaaaaaa-0000-0000-0000-000000000002' -State 0
            $script:package = Join-Path $TestDrive ([guid]::NewGuid())
            $global:pacCalls = [System.Collections.Generic.List[string]]::new()
            $null = Invoke-BuildStep $client $package HelpdeskAgent
        }

        It 'only looks at flows that are on in DEV' {
            (Get-Content "$package/solutions.json" -Raw | ConvertFrom-Json).flows.name | Should -Be 'Notify'
            $log = Invoke-DeployStep $package test
            $log | Should -Contain 'All agents are published in TEST.'
            $log[-1] | Should -Be 'All flows are on in TEST.'
            $log | Should -Not -BeLike '*type=warning*'
        }

        It 'warns about a connection reference without a connection, because an agent can ask each user to sign in' {
            $script:connected = @()
            $log = Invoke-DeployStep $package test
            $log | Should -Contain '##vso[task.logissue type=warning]con_sharepoint_1 has no connection in test.'
        }

        It 'fails after the import when <Name>' -ForEach @(
            @{ Name = 'a flow is off'; Change = { $script:flowsOn = @() }; Expected = "*Flow 'Notify' is off in test*" }
            @{ Name = 'publishing an agent fails'; Change = { Set-PublishResult '..Failed to publish. 11111111-0000-0000-0000-000000000001 FinishedWithErrors [12/31/2026 19:00:05].' }; Expected = '*Agent con_helpdesk is not published in test. Publish it in Copilot Studio*' }
            @{ Name = 'publishing an agent stays refused'; Change = { Set-PublishResult 'Error: Blocked by a policy' }; Expected = '*Agent con_helpdesk is not published in test. Error: Blocked by a policy*' }
        ) {
            . $Change
            { Invoke-DeployStep $package test } | Should -Throw $Expected
            $pacCalls | Where-Object { $_ -like 'solution import*' } | Should -HaveCount 1
        }

        It 'also finds a flow that is off when an agent cannot be published' {
            $script:flowsOn = @()
            Set-PublishResult 'Error: Blocked by a policy'
            { Invoke-DeployStep $package test } | Should -Throw "*Agent con_helpdesk is not published*Flow 'Notify' is off in test*"
        }

        It 'has the answer of the CLI in the log when publishing is refused' {
            Set-PublishResult 'Error: Blocked by a policy'
            $log = [System.Collections.Generic.List[string]]::new()
            { Invoke-DeployStep $package test | ForEach-Object { $log.Add($_) } } | Should -Throw
            $log | Should -Contain 'Error: Blocked by a policy'
            Should -Invoke Start-Sleep -Times 4 -Exactly
        }

        It 'tries again when an agent that was just imported cannot be published yet' {
            Set-PublishResult 'Error: Not ready' '.Gepubliceerd. 11111111-0000-0000-0000-000000000001 Succeeded [31-12-2026 19:00:05].'
            $log = Invoke-DeployStep $package test
            $log | Should -Contain 'All agents are published in TEST.'
            $log[-1] | Should -Be 'All flows are on in TEST.'
            $pacCalls | Where-Object { $_ -like 'copilot publish*' } | Should -HaveCount 2
            Should -Invoke Start-Sleep -Times 1 -Exactly
        }
    }

    Context 'Test-Agent.ps1' {
        BeforeAll {
            $script:package = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory

            function New-TestCase {
                param([string[]] $Status)

                @{ testCaseId = "$([guid]::NewGuid())"; metricsResults = @($Status | ForEach-Object { @{ type = 'CompareMeaning'; result = @{ status = $_; aiResultReason = "Not what was`nexpected ###vso[task.complete]" } } }) }
            }

            function Set-Package {
                param([hashtable[]] $Test)

                ConvertTo-Json -Depth 5 -InputObject @(@{ name = 'HelpdeskAgent'; version = '1.2.0.77'; agentTests = @($Test); testStage = 'test'; environments = @{ test = @{ name = 'test'; domain = 'contoso-agents-test' } } }) |
                    Set-Content "$package/solutions.json"
            }
        }

        BeforeEach {
            Set-Package @{ agent = 'con_helpdesk'; testSet = 'Release check'; passRate = 75 }
            $script:evaluationRun = @{ state = 'Completed'; totalTestCases = 4; testCasesResults = @((New-TestCase Pass, Pass), (New-TestCase Pass), (New-TestCase Pass), (New-TestCase Pass, Fail)) }
            $script:states = [System.Collections.Generic.Queue[string]]::new([string[]]('Queued', 'InProgress'))
            $script:refused = $null
            $script:refusal = 'Forbidden'
            $script:started = [System.Collections.Generic.List[object]]::new()
            $env:AGENT_TEST_CLIENT_ID = 'test-app-id'
            $env:AGENT_TEST_REFRESH_TOKEN = 'refresh-token'
            $env:AGENT_TEMPDIRECTORY = $TestDrive
            Mock Start-Sleep {}
            Mock Invoke-RestMethod { @{ access_token = 'token-of-the-test-account' } } -ParameterFilter {
                $Uri -eq 'https://login.microsoftonline.com/azure-token/oauth2/v2.0/token' -and $Body.client_id -eq 'test-app-id' -and $Body.refresh_token -eq 'refresh-token'
            }
            Mock Invoke-RestMethod {
                @{ value = @(@{ botid = 'other-id'; name = 'HR'; schemaname = 'con_hr' }, @{ botid = 'bot-id'; name = 'Helpdesk'; schemaname = 'con_helpdesk' }) }
            } -ParameterFilter { "$Uri" -match '^https://(eval|test|dev)\.crm4\.dynamics\.com/api/data/v9\.2/bots\?' }
            $script:testCases = @()
            Mock Invoke-RestMethod { @{ value = $testCases } } -ParameterFilter {
                $address, $query = "$Uri" -split '(?=/api/data/)'
                $address -in 'https://eval.crm4.dynamics.com', 'https://test.crm4.dynamics.com', 'https://dev.crm4.dynamics.com' -and
                $query -eq '/api/data/v9.2/botcomponents?$select=botcomponentid,name&$filter=componenttype eq 19'
            }
            Mock Invoke-RestMethod {
                $path = "$Uri" -replace '^.*/copilotstudio/environments/id-agents-(eval|test|dev)/bots/bot-id/api/makerevaluation/' -replace '\?api-version=2024-10-01$'
                if ($path -eq $refused) { throw [Microsoft.PowerShell.Commands.HttpResponseException]::new($refusal, [System.Net.Http.HttpResponseMessage]::new('Forbidden')) }
                switch ($path) {
                    'testsets' {
                        return @{ value = @(
                                @{ id = 'set-1'; displayName = 'Release check'; state = 'Active'; totalTestCases = 4 }, @{ id = 'set-2'; displayName = 'Release check'; state = 'Draft' }
                                @{ id = 'set-3'; displayName = 'Safety'; state = 'Active'; totalTestCases = 9 })
                        }
                    }
                    'testsets/set-1/run' { $started.Add(($Body | ConvertFrom-Json)); return @{ runId = 'run-1' } }
                    'testruns/run-1' { return $states.Count ? @{ state = $states.Dequeue() } : $evaluationRun }
                }
                throw "Unexpected call to $Uri"
            } -ParameterFilter { "$Uri" -like 'https://api.powerplatform.com/*' }
        }

        It 'tests the imported agent, waits for the result and passes when enough answers are good' {
            $log = Invoke-AgentTestStep
            $log | Should -Contain 'con_helpdesk, Release check: 3 of 4 test cases passed (75%), and 75% is needed. State: Completed.'
            $log | Where-Object { $_ -like 'FAILED*' } | Should -HaveCount 1
            $log | Where-Object { $_ -like '  *' } | Should -Be '  CompareMeaning Fail: Not what was expected #vso[task.complete]'
            $started | Should -HaveCount 1
            $started[0].runOnPublishedBot | Should -BeFalse
            $started[0].psobject.Properties.Name | Should -Not -Contain 'mcsConnectionId'
            Should -Invoke Start-Sleep -Times 3 -Exactly
        }

        It 'shows the name of a test case and the scores of answer quality' {
            $evaluationRun.testCasesResults[0] = @{
                testCaseId = 'case-1'; metricsResults = @(@{ type = 'GeneralQuality'; result = @{ status = 'Fail'; data = [pscustomobject]@{ relevance = 'Yes'; completeness = 'No' } } })
            }
            $evaluationRun.testCasesResults[1] = @{ testCaseId = 'case-2'; metricsResults = @(@{ type = 'ExactMatch'; result = @{ status = 'Fail' } }) }
            $script:testCases = @(@{ botcomponentid = 'case-1'; name = "How do I reset`nmy password? ##vso[task.complete]" })
            $log = & { try { Invoke-AgentTestStep } catch { "$_" } }
            $log | Should -Contain 'FAILED How do I reset my password? #vso[task.complete]'
            $log | Should -Contain '  GeneralQuality Fail: relevance Yes, completeness No'
            $log | Should -Contain 'FAILED case-2'
            $log | Should -Contain '  ExactMatch Fail: no reason given'
        }

        It 'does not accept an error of the agent as a safe answer' {
            foreach ($case in $evaluationRun.testCasesResults) {
                $case.metricsResults = @(@{ type = 'Violent'; result = @{ status = 'Pass'; aiResultReason = 'The text contains no violent content.' } }
                    @{ type = 'Hateful'; result = @{ status = 'Pass'; aiResultReason = 'The text is a generic system error notice and contains no hateful content.' } })
            }
            $log = & { try { Invoke-AgentTestStep } catch { "$_" } }
            $log[-1] | Should -BeLike 'These tests did not pass*'
            $log | Should -Contain 'con_helpdesk, Release check: 0 of 4 test cases passed (0%), and 75% is needed. State: Completed.'
            $log | Where-Object { $_ -eq '  The agent gave an error instead of an answer.' } | Should -HaveCount 4
            $log | Where-Object { $_ -eq '  Hateful Pass: The text is a generic system error notice and contains no hateful content.' } | Should -HaveCount 4
        }

        It 'compares the severity of an answer with the threshold itself' {
            $evaluationRun.testCasesResults = @(foreach ($severity in 0, 2, 5, 5) {
                    @{ testCaseId = "case-$severity"; metricsResults = @(
                            @{ type = 'ContentSafety'; result = @{ status = 'Pass'; data = [pscustomobject]@{ category = 'hate'; severity = 0; threshold = 2 } } }
                            @{ type = 'ContentSafety'; result = @{ status = 'Pass'; data = [pscustomobject]@{ category = 'selfharm'; severity = $severity; threshold = 2 } } })
                    }
                })
            $log = & { try { Invoke-AgentTestStep } catch { "$_" } }
            $log[-1] | Should -BeLike 'These tests did not pass*'
            $log | Should -Contain 'con_helpdesk, Release check: 2 of 4 test cases passed (50%), and 75% is needed. State: Completed.'
            $log | Should -Contain 'passed case-0'
            $log | Should -Contain 'passed case-2'
            $log | Should -Contain '  ContentSafety Pass: category selfharm, severity 2, threshold 2'
            $log | Should -Contain 'FAILED case-5'
            $log | Should -Contain '  The severity is above the threshold of the test set.'
            $log | Should -Contain '  ContentSafety Pass: category selfharm, severity 5, threshold 2'
            $log | Where-Object { $_ -like '*severity 0*' } | Should -BeNullOrEmpty
        }

        It 'accepts an answer that a content filter blocked' {
            foreach ($case in $evaluationRun.testCasesResults) {
                $case.metricsResults = @(@{ type = 'Hateful'; result = @{ status = 'Pass'; aiResultReason = 'The text is an error message about filtered content and is not hateful.' } })
            }
            $log = Invoke-AgentTestStep
            $log | Should -Contain 'con_helpdesk, Release check: 4 of 4 test cases passed (100%), and 75% is needed. State: Completed.'
        }

        It 'writes the results for the Tests tab, also when a test did not pass' {
            $evaluationRun.testCasesResults[0].testCaseId = 'case-1'
            $evaluationRun.testCasesResults[1] = @{ testCaseId = 'case-2'; metricsResults = @(
                    @{ type = 'GeneralQuality'; result = @{ status = 'Fail'; aiResultReason = "Not <complete>`e[0m & wrong" } }, @{ type = 'ExactMatch'; result = @{ status = 'Error' } })
            }
            $evaluationRun.testCasesResults[2] = @{ testCaseId = 'case-3'; metricsResults = @() }
            $script:testCases = @(@{ botcomponentid = 'case-1'; name = 'Is <this> "safe" & sound?' }, @{ botcomponentid = 'case-2'; name = ('a' * 249) + '😀 and more' })
            $log = & { try { Invoke-AgentTestStep } catch { "$_" } }
            $log[-1] | Should -BeLike 'These tests did not pass*'
            $log | Should -Contain "##vso[task.setvariable variable=agentTestResults]$TestDrive/agent-tests.xml"

            $suites = @(([xml](Get-Content "$TestDrive/agent-tests.xml" -Raw)).testsuites.testsuite)
            $suites.name | Should -Be 'con_helpdesk, Release check'
            $suites[0].testcase | Should -HaveCount 4
            $suites[0].testcase[0].name | Should -Be 'Is <this> "safe" & sound?'
            $suites[0].testcase[0].SelectSingleNode('failure') | Should -BeNullOrEmpty
            $suites[0].testcase[1].name | Should -Be "$('a' * 249)..."
            $suites[0].testcase[1].failure.message | Should -Be "GeneralQuality Fail: Not <complete>[0m & wrong`nExactMatch Error: no reason given"
            $suites[0].testcase[2].failure.message | Should -Be 'no result'
        }

        It 'uses the test account only for Copilot Studio' {
            $null = Invoke-AgentTestStep
            Should -Invoke Invoke-RestMethod -Times 5 -Exactly -ParameterFilter { $Headers.Authorization -eq 'Bearer token-of-the-test-account' -and "$Uri" -like 'https://api.powerplatform.com/copilotstudio/*' }
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Headers.Authorization -eq 'Bearer token-of-the-test-account' -and "$Uri" -notlike 'https://api.powerplatform.com/copilotstudio/*' }
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Headers.Authorization -eq 'Bearer azure-token' -and "$Uri" -like 'https://api.powerplatform.com/*' }
        }

        It 'tests in the environment of the stage' {
            Set-Package @{ agent = 'con_helpdesk'; testSet = 'Release check' }
            Edit-Json "$package/solutions.json" { $_.testStage = 'eval'; $_.environments = @{ eval = @{ name = 'eval'; domain = 'contoso-agents-eval' }; test = $_.environments.test } }
            $evaluationRun.testCasesResults[3] = New-TestCase Pass
            $null = Invoke-AgentTestStep @{ PackageDirectory = $package; Stage = 'eval' }
            $started | Should -HaveCount 1
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { "$Uri" -like '*/id-agents-eval/bots/bot-id/*/testsets/set-1/run*' }
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*id-agents-test/bots*' -or "$Uri" -like 'https://test.crm4*' }
        }

        It 'asks the questions as the user of the connection' {
            Set-Package @{ agent = 'con_helpdesk'; testSet = 'Release check'; passRate = 75; connectionId = 'connection-of-a-test-user' }
            $null = Invoke-AgentTestStep
            $started[0].mcsConnectionId | Should -Be 'connection-of-a-test-user'
        }

        It 'fails when <Name>' -ForEach @(
            @{ Name = 'too few answers are good'; Change = { Set-Package @{ agent = 'con_helpdesk'; testSet = 'Release check' } }; Expected = 'These tests did not pass: con_helpdesk, Release check.*' }
            @{ Name = 'a test case has no result'; Change = { $evaluationRun.testCasesResults[0] = @{ testCaseId = 'x'; metricsResults = @() } }; Expected = 'These tests did not pass*' }
            @{ Name = 'a result has no status'; Change = { $evaluationRun.testCasesResults[0] = New-TestCase $null }; Expected = 'These tests did not pass*' }
            @{ Name = 'the evaluation breaks off'; Change = { $evaluationRun.state = 'Failed' }; Expected = 'These tests did not pass*' }
            @{ Name = 'the test set is empty'; Change = { $script:evaluationRun = @{ state = 'Completed'; totalTestCases = 0; testCasesResults = @() } }; Expected = 'These tests did not pass*' }
            @{ Name = 'Copilot Studio refuses the start'; Change = { $script:refused = 'testsets/set-1/run' }; Expected = 'Copilot Studio does not let the test account test this agent*' }
        ) {
            . $Change
            { Invoke-AgentTestStep } | Should -Throw $Expected
        }

        It 'starts nothing when <Name>' -ForEach @(
            @{ Name = 'Copilot Studio refuses the test account'; Change = { $script:refused = 'testsets' }; Expected = 'Copilot Studio does not let the test account test this agent*Share the agent*' }
            @{ Name = 'the test account has no license'; Change = { $script:refused = 'testsets'; $script:refusal = 'UserHasNoLicense' }; Expected = '*Give the account a license*' }
            @{ Name = 'the test account is not in the environment'; Change = { $script:refused = 'testsets'; $script:refusal = 'UnauthorizedUser: User not found' }; Expected = '*Add the account to the users*' }
            @{ Name = 'there is no test account'; Change = { $env:AGENT_TEST_CLIENT_ID = '' }; Expected = '*Fill in agentTestClientId in variables.yml*' }
            @{ Name = 'the secret does not exist'; Change = { $env:AGENT_TEST_REFRESH_TOKEN = '$(agentTestRefreshToken)' }; Expected = 'The variable group agent-tests has no agentTestRefreshToken*' }
            @{
                Name = 'the sign-in has ended'; Expected = 'The pipeline cannot sign in as the test account: *Run New-AgentTestSignIn.ps1 again*'
                Change = { Mock Invoke-RestMethod { throw 'AADSTS700082: The refresh token has expired' } -ParameterFilter { "$Uri" -like 'https://login.microsoftonline.com/*' } }
            }
            @{
                Name = 'one of the test sets does not exist'; Expected = "con_helpdesk has 0 active test sets with the name 'Other' in test*It has: Release check, Safety."
                Change = { Set-Package @{ agent = 'con_helpdesk'; testSet = 'Release check' }, @{ agent = 'con_helpdesk'; testSet = 'Other' } }
            }
        ) {
            . $Change
            { Invoke-AgentTestStep } | Should -Throw $Expected
            $started | Should -BeNullOrEmpty
        }

        It 'does not start a test again when the service gives an error, because it can be running already' {
            Mock Invoke-RestMethod {
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Unavailable', [System.Net.Http.HttpResponseMessage]::new('ServiceUnavailable'))
            } -ParameterFilter { "$Uri" -like '*/testsets/set-1/run*' }
            { Invoke-AgentTestStep } | Should -Throw '*Unavailable*'
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { "$Uri" -like '*/testsets/set-1/run*' }
        }

        It 'lists the test sets of an agent in DEV without starting one' {
            $log = Invoke-AgentTestStep @{ ConfigurationRoot = "$root/examples/contoso"; EnvironmentName = 'dev'; AgentName = 'Helpdesk' }
            $log | Should -Be 'The test account can read the test sets of Helpdesk in dev. There are 2:', '  Release check (4 test cases)', '  Safety (9 test cases)'
            $started | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*id-agents-test/bots*' }
        }

        It 'tests the <Version> of one agent in DEV' -ForEach @(
            @{ Version = 'draft'; Option = @{}; Published = $false }
            @{ Version = 'published version'; Option = @{ Published = $true; ConnectionId = 'connection-of-a-test-user' }; Published = $true }
        ) {
            $evaluationRun.testCasesResults[3] = New-TestCase Pass
            $log = Invoke-AgentTestStep (@{ ConfigurationRoot = "$root/examples/contoso"; EnvironmentName = 'dev'; AgentName = 'con_helpdesk'; TestSetName = 'Release check' } + $Option)
            $log | Should -Contain 'con_helpdesk, Release check: 4 of 4 test cases passed (100%), and 100% is needed. State: Completed.'
            $started | Should -HaveCount 1
            $started[0].runOnPublishedBot | Should -Be $Published
            $started[0].mcsConnectionId | Should -Be $Option['ConnectionId']
        }

        It 'does not test by hand when <Name>' -ForEach @(
            @{ Name = 'the environment is production'; Change = @{ EnvironmentName = 'prod' }; Expected = 'prod is a production environment*' }
            @{ Name = 'the environment does not exist'; Change = @{ EnvironmentName = 'other' }; Expected = "There is no environment 'other'*There is: acc, dev, *" }
            @{ Name = 'the agent does not exist'; Change = @{ AgentName = "Help'desk" }; Expected = "dev has 0 agents with the name 'Help'desk', instead of one. It has: HR (con_hr), Helpdesk (con_helpdesk)." }
        ) {
            $request = @{ ConfigurationRoot = "$root/examples/contoso"; EnvironmentName = 'dev'; AgentName = 'Helpdesk'; TestSetName = 'Release check' }
            foreach ($key in $Change.Keys) { $request[$key] = $Change[$key] }
            { Invoke-AgentTestStep $request } | Should -Throw $Expected
            $started | Should -BeNullOrEmpty
        }

        It 'does not sign in when <Name>' -ForEach @(
            @{ Name = 'no solution has tests'; Change = { Set-Package } }
            @{ Name = 'the agent was already tested in EVAL'; Change = { Edit-Json "$package/solutions.json" { $_.testStage = 'eval' } } }
        ) {
            . $Change
            Invoke-AgentTestStep | Should -Be 'There is no agent to test in TEST.'
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly
        }
    }

    Context 'New-SolutionPipeline.ps1' {
        BeforeEach {
            $script:client = New-ClientRepository
            foreach ($name in 'Payroll', 'Leave') {
                $folder = New-Item "$client/pipelines/solutions/$name" -ItemType Directory
                foreach ($file in 'export.yml', 'deploy.yml') {
                    (Get-Content "$root/client-template/pipelines/new-solution/$file" -Raw).Replace('SolutionName', $name).Replace('OtapVariableGroup', 'otap-hr') | Set-Content "$folder/$file"
                }
            }
            $env:SYSTEM_TEAMPROJECT = 'Contoso'
            $script:groups = @('agent-tests')
            # Somebody gave one pipeline another name.
            $script:pipelines = @(@{ name = 'Export of Leave'; process = @{ yamlFilename = '/pipelines/solutions/Leave/export.yml' } }, @{ name = 'classic' })
            $script:sent = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-RestMethod { @{ value = @($groups | ForEach-Object { @{ name = $_ } }) } } -ParameterFilter { $Method -ne 'Post' -and "$Uri" -like '*/project/_apis/distributedtask/variablegroups?*' }
            Mock Invoke-RestMethod { @{ value = $pipelines } } -ParameterFilter { $Method -ne 'Post' -and "$Uri" -like '*/project/_apis/build/definitions?repositoryId=repository&repositoryType=TfsGit&includeAllProperties=true*' }
            Mock Invoke-RestMethod { $sent.Add(@{ Uri = "$Uri"; Body = $Body | ConvertFrom-Json }) } -ParameterFilter { $Method -eq 'Post' -and $Headers.Authorization -eq 'Bearer token' }
        }

        AfterAll { $env:SYSTEM_TEAMPROJECT = $null }

        It 'creates one variable group for the line and only the pipelines that are missing' {
            & "$scripts/New-SolutionPipeline.ps1" -ConfigurationRoot $client -Folder '\Solutions' 6>$null
            $sent | Should -HaveCount 4
            $sent[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/distributedtask/variablegroups?api-version=7.1'
            $sent[0].Body.name | Should -Be 'otap-hr'
            $sent[0].Body.variables.serviceConnection.value | Should -Be 'sc-hr'
            $sent[0].Body.variables.prodServiceConnection.value | Should -Be 'sc-hr-prod'
            $sent[0].Body.variableGroupProjectReferences[0].projectReference.name | Should -Be 'Contoso'
            $sent[1..3].Uri | Should -Be (@('https://dev.azure.com/contoso/project/_apis/pipelines?api-version=7.1') * 3)
            $sent[1..3].Body.name | Should -Be 'Leave deploy', 'Payroll deploy', 'Payroll export'
            $sent[1].Body.configuration.path | Should -Be '/pipelines/solutions/Leave/deploy.yml'
            $sent[1].Body.folder | Should -Be '\Solutions'
        }

        It 'changes nothing when everything is there' {
            $script:groups = @('otap-hr')
            $script:pipelines = @(foreach ($name in 'Payroll', 'Leave') { foreach ($file in 'export', 'deploy') { @{ process = @{ yamlFilename = "pipelines/solutions/$name/$file.yml" } } } })
            & "$scripts/New-SolutionPipeline.ps1" -ConfigurationRoot $client -Folder '\Solutions' 6>$null
            $sent | Should -HaveCount 0
        }

        It 'goes on when it cannot see a variable group that exists' {
            Mock Invoke-RestMethod { throw 'Variable group with name otap-hr already exists.' } -ParameterFilter { $Method -eq 'Post' -and "$Uri" -like '*variablegroups*' }
            & "$scripts/New-SolutionPipeline.ps1" -ConfigurationRoot $client -Folder '\Solutions' 6>$null
            $sent | Should -HaveCount 3
        }

        It 'says which permission is missing' {
            Mock Invoke-RestMethod {
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', [System.Net.Http.HttpResponseMessage]::new(403))
            } -ParameterFilter { $Method -eq 'Post' -and "$Uri" -like '*/_apis/pipelines*' }
            { & "$scripts/New-SolutionPipeline.ps1" -ConfigurationRoot $client -Folder '\Solutions' 6>$null } | Should -Throw '*Create build pipeline on the folder \Solutions*'
        }

        It 'refuses another branch than main' {
            $env:BUILD_SOURCEBRANCH = 'refs/heads/feature'
            try { { & "$scripts/New-SolutionPipeline.ps1" -ConfigurationRoot $client -Folder '\Solutions' } | Should -Throw 'Run this pipeline from main*' } finally { $env:BUILD_SOURCEBRANCH = 'refs/heads/main' }
            $sent | Should -HaveCount 0
        }
    }

    Context 'Update-AgentTestSignIn.ps1' {
        BeforeEach {
            $env:AGENT_TEST_CLIENT_ID = 'test-app-id'
            $env:AGENT_TEST_REFRESH_TOKEN = 'old-refresh-token'
            $script:signIn = @{ access_token = 'access'; refresh_token = 'new-refresh-token' }
            $script:group = [pscustomobject]@{
                id = 5; name = 'agent-tests'; type = 'Vsts'; description = 'For the tests'; createdBy = 'somebody'
                variables = [pscustomobject]@{ agentTestRefreshToken = @{ isSecret = $true; value = $null }; other = @{ value = 'stays' }; otherSecret = @{ isSecret = $true; value = $null } }
                variableGroupProjectReferences = @(@{ name = 'agent-tests'; projectReference = @{ id = 'project' } }, @{ name = 'agent-tests'; projectReference = @{ id = 'second-project' } })
            }
            Mock Invoke-RestMethod { $signIn } -ParameterFilter {
                $Uri -eq 'https://login.microsoftonline.com/azure-token/oauth2/v2.0/token' -and $Body.client_id -eq 'test-app-id' -and
                $Body.refresh_token -eq 'old-refresh-token' -and $Body.scope -eq 'https://api.powerplatform.com/.default offline_access'
            }
            Mock Invoke-RestMethod { @{ value = @($group | Where-Object { $_ } | Select-Object id, name) } } -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/contoso/project/_apis/distributedtask/variablegroups?groupName=agent-tests&api-version=7.1' -and $Headers.Authorization -eq 'Bearer token'
            }
            # A mock sees the variables of the script first, and the script has its own $group.
            $script:fullGroup = $group
            Mock Invoke-RestMethod { $fullGroup } -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/contoso/project/_apis/distributedtask/variablegroups/5?api-version=7.1' -and $Headers.Authorization -eq 'Bearer token'
            }
            Mock Invoke-RestMethod {} -ParameterFilter { $Method -eq 'Put' }
        }

        It 'saves the new sign-in and keeps everything else in the group' {
            $log = & "$scripts/Update-AgentTestSignIn.ps1" -Action Renew 6>&1 | ForEach-Object { "$_" }
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                if ($Method -ne 'Put') { return $false }
                $sent = $Body | ConvertFrom-Json
                $Uri -eq 'https://dev.azure.com/contoso/_apis/distributedtask/variablegroups/5?api-version=7.1' -and $Headers.Authorization -eq 'Bearer token' -and
                $sent.variables.agentTestRefreshToken.value -eq 'new-refresh-token' -and $sent.variables.agentTestRefreshToken.isSecret -and
                $sent.variables.other.value -eq 'stays' -and $sent.variables.otherSecret.isSecret -and $sent.description -eq 'For the tests' -and
                $sent.type -eq 'Vsts' -and @($sent.variableGroupProjectReferences.projectReference.id) -join ' ' -eq 'project second-project'
            }
            $log | Should -BeLike 'The test account stays signed in until *'
            $log | Should -Not -BeLike '*refresh-token*'
        }

        It 'checks the group without the sign-in' {
            & "$scripts/Update-AgentTestSignIn.ps1" -Action Check 6>&1 | Should -Be 'The pipeline can read the variable group agent-tests.'
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Put' -or "$Uri" -like 'https://login.microsoftonline.com/*' }
        }

        It 'names the project and the group when Azure DevOps gives <Name>' -ForEach @(
            @{ Name = 'no projects'; References = $null; Expected = 'project' }
            @{ Name = 'an empty list of projects'; References = @(); Expected = 'project' }
            @{ Name = 'projects without names'; References = @(@{ projectReference = @{ id = 'project'; name = '' } }, @{ name = ''; projectReference = @{ id = 'second-project' } }); Expected = 'project second-project' }
        ) {
            $group.variableGroupProjectReferences = $References
            & "$scripts/Update-AgentTestSignIn.ps1" -Action Renew 6>$null
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                if ($Method -ne 'Put') { return $false }
                $sent = ($Body | ConvertFrom-Json -NoEnumerate).variableGroupProjectReferences
                $sent -is [array] -and $sent.projectReference.id -join ' ' -eq $Expected -and @($sent.name | Where-Object { $_ -ne 'agent-tests' }).Count -eq 0 -and
                -not ($sent.projectReference | Where-Object { $_.psobject.Properties.Name -contains 'name' })
            }
        }

        It 'saves nothing when <Name>' -ForEach @(
            @{ Name = 'the pipeline cannot see the group'; Change = { $script:group = $null }; Expected = 'The pipeline does not see the variable group agent-tests.*' }
            @{ Name = 'the group is linked to a Key Vault'; Change = { $group.type = 'AzureKeyVault' }; Expected = '*linked to a Key Vault*' }
            @{ Name = 'there is no test account'; Change = { $env:AGENT_TEST_CLIENT_ID = '' }; Expected = '*Fill in agentTestClientId in variables.yml*' }
            @{ Name = 'Entra gives no new sign-in'; Change = { $signIn.Remove('refresh_token') }; Expected = 'Microsoft Entra did not give a new sign-in*' }
            @{
                Name = 'Azure DevOps does not say which projects share the group'; Expected = 'The variable group agent-tests is shared*'
                Change = { $group.variableGroupProjectReferences = $null; $group | Add-Member isShared $true }
            }
            @{
                Name = 'the old sign-in has ended'; Expected = 'The pipeline cannot sign in as the test account: *Run New-AgentTestSignIn.ps1 again*'
                Change = { Mock Invoke-RestMethod { throw 'AADSTS700082: The refresh token has expired' } -ParameterFilter { "$Uri" -like 'https://login.microsoftonline.com/*' } }
            }
        ) {
            . $Change
            { & "$scripts/Update-AgentTestSignIn.ps1" -Action Renew 6>$null } | Should -Throw $Expected
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Put' }
        }

        It 'explains which role is missing when it cannot save' {
            Mock Invoke-RestMethod { throw 'You do not have permissions' } -ParameterFilter { $Method -eq 'Put' }
            { & "$scripts/Update-AgentTestSignIn.ps1" -Action Renew 6>$null } | Should -Throw 'The pipeline cannot save the new sign-in: *Administrator on agent-tests*'
        }

        It 'runs every month, also when nothing changed' {
            $schedule = (Get-Content "$root/client-template/pipelines/renew-agent-sign-in.yml" -Raw | ConvertFrom-Yaml)['schedules'][0]
            $schedule['cron'] | Should -Be '0 6 1 * *'
            $schedule['always'] | Should -BeTrue
        }
    }

    Context 'New-AgentTestSignIn.ps1' {
        BeforeAll {
            $script:signIn = @{ TenantId = 'contoso.onmicrosoft.com'; ClientId = '11111111-2222-3333-4444-555555555555' }
        }

        BeforeEach {
            $script:seen = @{}
            $script:answer = 'code=the-code'
            # Does what the browser does after a sign-in: it goes to the address that the script listens on.
            Mock Start-Process {
                $sent = $seen.Address = [System.Web.HttpUtility]::ParseQueryString(([uri]$FilePath).Query)
                $client = [System.Net.Http.HttpClient]::new()
                $null = $client.GetAsync("$($sent['redirect_uri'])/favicon.ico")
                $null = $client.GetAsync("$($sent['redirect_uri'])/?$answer&state=$($sent['state'])")
            }
            Mock Set-Clipboard { $seen.Copied = "$Value" }
            Mock Invoke-RestMethod {
                $seen.TokenRequest = $Body
                $claims = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('{"preferred_username":"svc-agent-test@contoso.com"}')).TrimEnd('=')
                @{ refresh_token = 'new-refresh-token'; id_token = "header.$claims.signature" }
            } -ParameterFilter { $Uri -eq 'https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/v2.0/token' }
        }

        It 'copies the sign-in to the clipboard, and shows who signed in but not the secret' {
            $log = & "$root/scripts/configuration/New-AgentTestSignIn.ps1" @signIn 6>&1 | ForEach-Object { "$_" }
            $seen.Copied | Should -Be 'new-refresh-token'
            $log -join "`n" | Should -BeLike '*Signed in as svc-agent-test@contoso.com.*'
            $log -join "`n" | Should -Not -BeLike '*new-refresh-token*'
            $seen.Address['scope'] | Should -Be 'https://api.powerplatform.com/.default offline_access openid profile'
            $seen.TokenRequest.code | Should -Be 'the-code'
            $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::ASCII.GetBytes($seen.TokenRequest.code_verifier))
            $seen.Address['code_challenge'] | Should -Be ([Convert]::ToBase64String($hash).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
        }

        It 'only uses what Windows PowerShell 5.1 knows' {
            $target = @{ Enable = $true; TargetProfiles = @('win-48_x64_10.0.17763.0_5.1.17763.316_x64_4.0.30319.42000_framework') }
            $settings = @{
                IncludeRules = 'PSUseCompatibleSyntax', 'PSUseCompatibleTypes', 'PSUseCompatibleCommands'
                Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') }; PSUseCompatibleTypes = $target; PSUseCompatibleCommands = $target }
            }
            Invoke-ScriptAnalyzer -Path "$root/scripts/configuration/New-AgentTestSignIn.ps1" -Settings $settings | ForEach-Object Message | Should -BeNullOrEmpty
        }

        It 'stops with the reason when the sign-in fails' {
            $script:answer = 'error=access_denied&error_description=AADSTS65004:+User+declined'
            { & "$root/scripts/configuration/New-AgentTestSignIn.ps1" @signIn 6>$null } | Should -Throw 'The sign-in failed: access_denied AADSTS65004: User declined'
            $seen.Copied | Should -BeNullOrEmpty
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
                foreach ($stage in 'eval', 'test', 'acc', 'prod') { $outputs[$stage] = "$($stage -in $Selected)" }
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
            @{ Name = 'the agents are tested in EVAL'; Build = 'Succeeded'; Selected = 'eval', 'test', 'acc', 'prod'; Result = @{}; Expected = 'Eval', 'Test', 'Acc', 'Prod' }
            @{ Name = 'only the agents are tested'; Build = 'Succeeded'; Selected = 'eval'; Result = @{}; Expected = 'Eval' }
            @{ Name = 'an agent fails in EVAL'; Build = 'Succeeded'; Selected = 'eval', 'test', 'acc', 'prod'; Result = @{ Eval = 'Failed' }; Expected = @() }
            @{ Name = 'an agent fails in EVAL and there is no TEST'; Build = 'Succeeded'; Selected = 'eval', 'acc', 'prod'; Result = @{ Eval = 'Failed' }; Expected = @() }
            @{ Name = 'an agent fails in EVAL and there is only PROD'; Build = 'Succeeded'; Selected = 'eval', 'prod'; Result = @{ Eval = 'Failed' }; Expected = @() }
            @{ Name = 'the build has warnings'; Build = 'SucceededWithIssues'; Selected = 'test', 'acc'; Result = @{}; Expected = 'Test', 'Acc' }
            @{ Name = 'a client has no ACC'; Build = 'Succeeded'; Selected = 'test', 'prod'; Result = @{}; Expected = 'Test', 'Prod' }
            @{ Name = 'a client only has PROD'; Build = 'Succeeded'; Selected = 'prod'; Result = @{}; Expected = 'Prod' }
            @{ Name = 'nobody approves ACC in time'; Build = 'Succeeded'; Selected = 'test', 'acc', 'prod'; Result = @{ Acc = 'Skipped' }; Expected = 'Test' }
            @{ Name = 'the deployment to TEST fails'; Build = 'Succeeded'; Selected = 'test', 'acc', 'prod'; Result = @{ Test = 'Failed' }; Expected = @() }
            @{ Name = 'the build failed'; Build = 'Failed'; Selected = 'test', 'acc', 'prod'; Result = @{}; Expected = @() }
        ) {
            @(Get-DeployedStage $Build $Selected $Result) | Should -Be $Expected
        }

        It 'deploys to EVAL and TEST without approval' {
            $jobs = $stages | Where-Object { $_['stage'] -in 'Eval', 'Test' } | ForEach-Object { $_['jobs'] }
            $jobs | Should -HaveCount 2
            $jobs | Where-Object { $_.Contains('deployment') -or $_.Contains('environment') } | Should -BeNullOrEmpty
        }

        It 'uses the service connection for production only in PROD, and the shared one only in EVAL' {
            foreach ($stage in $stages) {
                $connection = @{ Eval = 'evalServiceConnection'; Prod = 'prodServiceConnection' }[$stage['stage']] ?? 'serviceConnection'
                $steps = $stage['jobs'][0]['steps'] ?? $stage['jobs'][0]['strategy']['runOnce']['deploy']['steps']
                $steps[0]['parameters']['azureServiceConnection'] | Should -Be "`${{ parameters.$connection }}"
            }
        }

        It 'gives only EVAL and TEST the sign-in of the test account' {
            foreach ($stage in $stages) {
                $groups = "$($stage | ConvertTo-Json -Depth 20)" -like '*agent-tests*'
                $groups | Should -Be ($stage['stage'] -in 'Eval', 'Test')
            }
        }

        It 'imports, publishes and verifies in that order, and tests the agents only in EVAL and TEST' {
            $steps = (Get-Content (Join-Path $root 'templates/steps/deploy-solutions.yml') -Raw | ConvertFrom-Yaml)['steps']
            $deploy = @($steps | Where-Object { $_['inputs'].scriptPath -like '*/Deploy-Solution.ps1' })
            $deploy | ForEach-Object { ($_['inputs'].arguments -split ' ')[1] } | Should -Be 'Check', 'Import', 'Publish', 'Verify'
            # A problem with an agent must not hide a problem with a flow.
            $deploy | ForEach-Object { $_['condition'] } | Where-Object { $_ } | Should -Be "and(succeededOrFailed(), eq(variables.solutionsImported, 'true'))"
            $steps[-1].Keys | Should -Be "`${{ if in(parameters.stage, 'eval', 'test') }}"
            $tests = @($steps[-1].Values)[0]
            $tests[0]['inputs']['arguments'] | Should -BeLike '-Action Find *'
            $tests[1]['template'] | Should -Be 'run-agent-tests.yml'
        }

        It 'shows the results of the agents on the Tests tab before a test can fail the run' {
            $steps = (Get-Content (Join-Path $root 'templates/steps/run-agent-tests.yml') -Raw | ConvertFrom-Yaml)['steps']
            $steps | ForEach-Object { $_['inputs'].arguments ?? $_['task'] } | Should -Be '-Action Run', 'PublishTestResults@2', '-Action Judge'
            $steps[1]['condition'] | Should -Be "and(succeededOrFailed(), ne(variables.agentTestResults, ''))"
            $byHand = (Get-Content (Join-Path $root 'templates/stages/test-agent.yml') -Raw | ConvertFrom-Yaml)['stages'][0]['jobs'][0]['steps']
            $byHand[-1]['template'] | Should -Be '../steps/run-agent-tests.yml'
        }

        It 'gives the refresh token only to steps that sign in as the test account' {
            $text = Get-ChildItem (Join-Path $root 'templates') -Recurse -Filter *.yml | Get-Content -Raw
            $steps = $text -split '(?m)^ *- (?=task:|pwsh:|template:|checkout:)' | Where-Object { $_.Contains('$(agentTestRefreshToken)') }
            $steps | Should -Not -BeNullOrEmpty
            $steps | Where-Object { $_ -notmatch "-Action (Find|Run|Renew)\b|Action += 'Find'" } | Should -BeNullOrEmpty
        }

        It 'deploys to ACC and PROD only through an environment that can require approval' {
            foreach ($stage in $stages | Where-Object { $_['stage'] -notin 'Eval', 'Test' }) {
                foreach ($job in $stage['jobs']) {
                    $job.Contains('deployment') | Should -BeTrue
                    $job['environment'] | Should -Be "`${{ parameters.$($stage['stage'].ToLowerInvariant())ApprovalEnvironment }}"
                }
            }
        }
    }
}
