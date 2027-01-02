BeforeAll {
    Import-Module powershell-yaml
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:new = Join-Path $root 'scripts/configuration/New-EnvironmentSet.ps1'
    $script:check = Join-Path $root 'scripts/validation/Test-Configuration.ps1'

    function New-ClientCopy {
        $copy = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item (Join-Path $script:root 'client-template') $copy -Recurse
        $copy
    }

    function New-Set {
        param([string] $Client, [string] $Name, [hashtable] $With = @{})

        $set = @{ ConfigurationRoot = $Client; Name = $Name; Purpose = 'Test apps'; Owner = 'jdoe@contoso.com' }
        foreach ($key in $With.Keys) { $set[$key] = $With[$key] }
        & $script:new @set 6>$null
    }

    function Get-FileList {
        param([string] $Client)

        Get-ChildItem $Client -Recurse -File | ForEach-Object { [System.IO.Path]::GetRelativePath($Client, $_.FullName).Replace('\', '/') } | Sort-Object
    }

    function Read-Yaml {
        param([string] $Client, [string] $Path)

        Get-Content (Join-Path $Client $Path) -Raw | ConvertFrom-Yaml
    }
}

Describe 'New-EnvironmentSet.ps1' {
    BeforeEach { $script:client = New-ClientCopy }

    It 'creates a complete set with its own groups and policies' {
        New-Set $client hr
        (Get-ChildItem (Join-Path $client 'environments') -Filter 'hr-*').BaseName | Should -Be 'hr-acc', 'hr-dev', 'hr-prod', 'hr-test'
        foreach ($folder in 'configuration/environment-groups', 'dlp/policies', 'policies/advanced-connector-policies') {
            (Get-ChildItem (Join-Path $client $folder) -Filter 'hr*').BaseName | Should -Be 'hr'
        }
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'creates one environment with only what it needs' {
        $before = Get-FileList $client
        New-Set $client hr @{ Stage = 'prod' }
        Get-FileList $client | Where-Object { $_ -notin $before } | Should -Be @(
            'configuration/environment-groups/hr.yaml'
            'configuration/security/groups/hr-prod.yaml'
            'configuration/security/role-assignments/hr-prod.yaml'
            'dlp/policies/hr.yaml'
            'environments/hr-prod.yaml'
            'policies/advanced-connector-policies/hr.yaml'
        )
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'adds an environment to a set without touching existing files' {
        New-Set $client hr @{ Stage = 'dev' }
        $before = Get-FileList $client | ForEach-Object { "$_ $((Get-FileHash (Join-Path $client $_)).Hash)" }
        New-Set $client hr @{ Stage = 'test' }
        $after = Get-FileList $client | ForEach-Object { "$_ $((Get-FileHash (Join-Path $client $_)).Hash)" }
        $before | Where-Object { $_ -notin $after } | Should -BeNullOrEmpty
        (Read-Yaml $client 'environments/hr-test.yaml').environmentGroup | Should -Be 'hr'
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'lets a set share the groups and policies of another set' {
        New-Set $client hr
        New-Set $client finance @{ Stage = 'dev', 'prod'; SharedGroup = 'hr' }
        (Read-Yaml $client 'environments/finance-prod.yaml').environmentGroup | Should -Be 'hr'
        Join-Path $client 'dlp/policies/finance.yaml' | Should -Not -Exist
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'creates a developer environment for the owner, in a group that all of them share' {
        $before = Get-FileList $client
        New-Set $client jdoe @{ Stage = 'developer' }
        Get-FileList $client | Where-Object { $_ -notin $before } | Should -Be @(
            'configuration/environment-groups/developers.yaml'
            'dlp/policies/developers.yaml'
            'environments/jdoe-developer.yaml'
            'policies/advanced-connector-policies/developers.yaml'
        )
        $environment = Read-Yaml $client 'environments/jdoe-developer.yaml'
        $environment.lifecycle.owner | Should -Be 'jdoe@contoso.com'
        $environment.Keys | Should -Not -Contain 'displayName' -Because 'the group decides the name'

        New-Set $client asmith @{ Stage = 'developer'; Owner = 'asmith@contoso.com' }
        (Read-Yaml $client 'environments/asmith-developer.yaml').environmentGroup | Should -Be 'developers'
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'adds the group for developer environments to a set that shares another group' {
        New-Set $client hr @{ Stage = 'dev' }
        New-Set $client finance @{ Stage = 'dev', 'developer'; SharedGroup = 'hr' }
        Join-Path $client 'configuration/environment-groups/developers.yaml' | Should -Exist
        { & $check -ConfigurationRoot $client 6>$null } | Should -Not -Throw
    }

    It 'shares groups that are listed in one file' {
        $example = Join-Path $TestDrive 'example'
        Copy-Item (Join-Path $root 'examples/contoso') $example -Recurse
        Copy-Item (Join-Path $root 'client-template/configuration/blueprint.yaml') (Join-Path $example 'configuration')
        New-Set $example hr @{ Stage = 'dev', 'test'; SharedGroup = 'agents-nonprod' }
        { & $check -ConfigurationRoot $example -AsOf 2027-01-01 6>$null } | Should -Not -Throw
    }

    It 'keeps text that looks like YAML or a placeholder as plain text' {
        $purpose = "HR: 'a' ""b"" # c, __owner__ {d} & *e"
        New-Set $client hr @{ Stage = 'dev'; Purpose = $purpose }
        (Read-Yaml $client 'environments/hr-dev.yaml').description | Should -Be "$purpose (development)"
    }

    It 'refuses <Name> and writes nothing' -ForEach @(
        @{ Name = 'an environment that exists'; Set = 'hr'; With = @{ Stage = 'dev', 'test' }; Expected = 'These files already exist*environments/hr-dev.yaml*' }
        @{ Name = 'a name that does not fit in a URL'; Set = 'HR_1'; With = @{}; Expected = "Name 'HR_1'*" }
        @{ Name = 'an owner without an address'; Set = 'ops'; With = @{ Owner = 'jdoe' }; Expected = "Owner 'jdoe'*" }
        @{ Name = 'a purpose of more than one line'; Set = 'ops'; With = @{ Purpose = "a`nb" }; Expected = 'The purpose*' }
        @{ Name = 'a shared set that does not exist'; Set = 'ops'; With = @{ SharedGroup = 'nope' }; Expected = "Set 'nope'*" }
    ) {
        New-Set $client hr @{ Stage = 'dev' }
        $before = Get-FileList $client
        { New-Set $client $Set $With } | Should -Throw $Expected
        Get-FileList $client | Should -Be $before
    }

    It 'refuses an environment of a business line, and says which file to edit' {
        & (Join-Path $root 'scripts/configuration/New-BusinessLine.ps1') -ConfigurationRoot $client -Name hr -Purpose 'HR apps' -Owner 'jdoe@contoso.com' 6>$null
        { New-Set $client hr @{ Stage = 'dev' } } | Should -Throw '*environments/hr-dev.yaml*Edit business-lines/hr.yaml*'
    }
}

Describe 'Invoke-EnvironmentRequest.ps1' {
    BeforeAll {
        # Runs the same steps as templates/stages/new-environments.yml, each of them as a separate call.
        function Invoke-Request {
            param([string[]] $Stage, [string] $SharedGroup = 'new')

            $file = Join-Path $TestDrive 'pull-request.json'
            & (Join-Path $root 'scripts/pipeline/Invoke-EnvironmentRequest.ps1') @set -Stage $Stage -SharedGroup $SharedGroup -PullRequestFile $file 6>$null
            & $check -ConfigurationRoot $client 6>$null
            & (Join-Path $root 'scripts/pipeline/New-PullRequest.ps1') -ConfigurationRoot $client -PullRequestFile $file 6>$null 2>$null
        }

        $script:variables = @{
            SYSTEM_ACCESSTOKEN = 'token'; SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'; SYSTEM_TEAMPROJECTID = 'project'
            BUILD_REPOSITORY_ID = 'repository'; BUILD_SOURCEBRANCH = 'refs/heads/main'; BUILD_BUILDID = '7'; BUILD_REQUESTEDFOR = 'Jane Doe'; BUILD_DEFINITIONNAME = 'new-environments'
        }
        $script:saved = @{}
        foreach ($name in $variables.Keys) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $variables[$name])
        }
    }

    AfterAll {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }

    BeforeEach {
        $script:client = New-ClientCopy
        $script:remote = "$client.git"
        git init --quiet --bare $remote
        git -C $client init --quiet --initial-branch main
        git -C $client remote add origin $remote
        git -C $client add --all
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'Start'
        git -C $client push --quiet origin main 2>$null
        Mock Invoke-RestMethod { @{ pullRequestId = 12 } }
        $script:set = @{ ConfigurationRoot = $client; Name = 'hr'; Purpose = 'HR apps'; Owner = 'jdoe@contoso.com' }
    }

    It 'opens a pull request with a business line and leaves main alone' {
        $main = git -C $remote rev-parse main
        Invoke-Request dev, prod
        git -C $remote rev-parse main | Should -Be $main
        git -C $remote diff --name-only main new-environments/hr-7 | Should -Be 'business-lines/hr.yaml'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $sent = $Body | ConvertFrom-Json
            $Uri -eq 'https://dev.azure.com/contoso/project/_apis/git/repositories/repository/pullrequests?api-version=7.1' -and
            $sent.sourceRefName -eq 'refs/heads/new-environments/hr-7' -and $sent.targetRefName -eq 'refs/heads/main' -and
            $sent.title -eq 'Add DEV, PROD for hr' -and $sent.description -like 'HR apps*Jane Doe with the new-environments pipeline*service connections sc-hr and sc-hr-prod*variable group otap-hr*'
        }
    }

    It 'gives <Name> their own files' -ForEach @(
        @{ Name = 'a developer environment'; Stage = 'DEVELOPER'; SharedGroup = 'new'; Expected = 'environments/hr-developer.yaml' }
        @{ Name = 'environments that join a business line'; Stage = 'DEV', 'PROD'; SharedGroup = 'finance'; Expected = 'environments/hr-prod.yaml' }
    ) {
        $line = Join-Path $root 'scripts/configuration/New-BusinessLine.ps1'
        & $line -ConfigurationRoot $client -Name finance -Purpose 'Finance apps' -Owner 'jdoe@contoso.com' 6>$null
        git -C $client add --all
        git -C $client -c user.name=test -c user.email=test@contoso.com commit --quiet -m 'Finance'
        git -C $client push --quiet origin main 2>$null
        Invoke-Request $Stage $SharedGroup
        $changed = git -C $remote diff --name-only main new-environments/hr-7
        $changed | Should -Contain $Expected
        $changed -like 'business-lines/*' | Should -BeNullOrEmpty
    }

    It 'pushes nothing when <Name>' -ForEach @(
        @{ Name = 'no environment is chosen'; Stage = @(); Change = {}; Expected = 'Choose at least one environment.' }
        @{
            Name = 'the check fails'; Stage = 'dev'; Expected = 'Configuration check failed*'
            Change = { (Get-Content configuration/blueprint.yaml -Raw).Replace('CON-', '').Replace('contoso-__', 'other-__') | Set-Content configuration/blueprint.yaml }
        }
    ) {
        Push-Location $client
        try { & $Change } finally { Pop-Location }
        { Invoke-Request $Stage } | Should -Throw $Expected
        git -C $remote branch --list 'new-environments/*' | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }
}
