# Runs the plan and the apply of the other group rules against a simulated tenant that remembers what is written.
BeforeAll {
    Import-Module powershell-yaml
    $script:script = Join-Path $PSScriptRoot '../scripts/pipeline/Invoke-GroupRule.ps1'

    # Stands in for the Azure CLI, which is not on every computer.
    function az { 'token' }

    function Set-Rule {
        param([string] $Rules, [string] $DisplayName = 'GaC Dev')

        $text = "groups:`n  - key: dev`n    displayName: $DisplayName`n    description: Tests`n    managedEnvironment: { profile: standard }`n"
        if ($Rules) { $text += "    otherRules:`n$(($Rules.Trim() -split "`r?`n" | ForEach-Object { "      $_" }) -join "`n")`n" }
        $null = New-Item (Join-Path $client 'configuration/environment-groups.yaml') -Force -Value $text
    }

    # Returns whether there is something to approve.
    function Invoke-Plan {
        $output = & $script -Command Plan -ConfigurationRoot $client -PlanDirectory $plan 6>&1 | Out-String
        $output -match 'variable=hasChanges;isOutput=true\]true'
    }

    function Invoke-Apply {
        & $script -Command Apply -ConfigurationRoot $client -PlanDirectory $plan 6>&1 | Out-String
    }
}

Describe 'Invoke-GroupRule.ps1' {
    BeforeEach {
        $script:client = Join-Path $TestDrive "$([guid]::NewGuid())"
        $script:plan = Join-Path $client 'plan'
        # One name, because the script under test has variables with the names of the parts.
        $script:server = @{}
        $script:writes = [System.Collections.Generic.List[string]]::new()
        $server.groups = @(@{ id = 'g1'; displayName = 'GaC Dev' })
        $server.ruleSet = @{
            id = 'r1'; lastModified = '2026-12-01T12:00:00Z'; environmentFilter = @{ type = 'Include'; values = @(@{ id = 'g1'; type = 'EnvironmentGroup' }) }
            parameters = @(
                @{ type = 'Sharing'; resourceType = 'App'; lastModifiedDate = '2026-12-01T12:00:00Z'; value = @(@{ id = 'MaximumShareLimit'; value = '20' }) }
                @{ type = 'Sharing'; resourceType = 'UsersBot'; value = @(@{ id = 'CanShareWithSecurityGroups'; value = 'noLimit' }, @{ id = 'MaximumShareLimit'; value = '-1' }) }
            )
        }
        $server.policy = @{
            id = 'p1'; name = 'terraform-managed-g1'
            ruleSets = @(
                @{ id = 'MakerOnboardingContent'; version = '1.0'; inputs = @{ Url = 'https://contoso.com' } }
                @{ id = 'CopilotTranscripts'; version = '2.0'; inputs = @{ BlockTranscriptRecordingForCopilotStudio = $false; BlockAccessToSessionTranscriptsForCopilotStudio = $false } }
            )
        }

        Mock Start-Sleep {}
        Mock Invoke-RestMethod {
            $path = ([uri]$Uri).AbsolutePath
            if ($Method -eq 'Get') {
                $response = switch ($path) {
                    '/providers/Microsoft.BusinessAppPlatform/environmentGroups' { @{ value = $server.groups } }
                    '/governance/environmentGroups/g1/ruleSets' { @{ value = @($server.ruleSet) } }
                    '/governance/ruleBasedPolicies/environmentGroups/g1/assignments' { @{ value = @(@{ policyId = 'p1' }) } }
                    '/governance/ruleBasedPolicies/p1' { $server.policy }
                    default { throw "Unexpected request: $Uri" }
                }
            } else {
                $writes.Add("$Method $path")
                $request = $Body | ConvertFrom-Json -AsHashtable
                if ($path -eq '/governance/ruleSets/r1' -and $Method -eq 'Put') {
                    $server.ruleSet = $request
                } elseif ($path -eq '/governance/ruleBasedPolicies/p1' -and $Method -eq 'Patch') {
                    $server.policy.ruleSets = @($server.policy.ruleSets | Where-Object { $_.id -notin $request.ruleSets.id }) + $request.ruleSets
                } else { throw "Unexpected request: $Method $Uri" }
                $response = $path -like '*ruleSets*' ? $server.ruleSet : $server.policy
            }
            # The same conversion as for a real response.
            ConvertTo-Json $response -Depth 20 | ConvertFrom-Json
        }
    }

    It 'does nothing for a client without other rules' {
        Set-Rule ''
        Invoke-Plan | Should -BeFalse
        Invoke-Apply | Should -BeLike '*no other group rules*'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }

    It 'plans only what is different, applies it, and then plans nothing' {
        Set-Rule @'
CopilotTranscripts:
  BlockTranscriptRecordingForCopilotStudio: true
BlockUnmanagedCustomization: { IsLockdownOfUnmanagedCustomizationEnabled: true }
Knowledge: { Sites: [{ Url: https://contoso.com, Access: Allow }] }
Sharing (UsersBot): { CanShareWithSecurityGroups: noLimit, MaximumShareLimit: 10 }
'@
        Invoke-Plan | Should -BeTrue
        $writes | Should -BeNullOrEmpty
        $table = Get-Content (Join-Path $plan 'group-rules.md')
        ($table | Where-Object { $_ -like '| GaC Dev*' }).Count | Should -Be 4
        $table | Should -Contain '| GaC Dev | CopilotTranscripts | BlockTranscriptRecordingForCopilotStudio | false | true |'
        $table | Should -Contain '| GaC Dev | BlockUnmanagedCustomization | IsLockdownOfUnmanagedCustomizationEnabled | not set | true |'
        $table | Should -Contain '| GaC Dev | Sharing (UsersBot) | MaximumShareLimit | "-1" | 10 |'

        Invoke-Apply | Should -Not -BeLike '*type=warning*'
        $writes | Should -Be 'Put /governance/ruleSets/r1', 'Patch /governance/ruleBasedPolicies/p1'
        $rules = @{}
        foreach ($rule in $server.policy.ruleSets) { $rules[$rule.id] = $rule }
        $rules.Keys | Sort-Object | Should -Be 'BlockUnmanagedCustomization', 'CopilotTranscripts', 'Knowledge', 'MakerOnboardingContent'
        $rules['CopilotTranscripts'].version | Should -Be '2.0'
        $rules['CopilotTranscripts'].inputs.BlockTranscriptRecordingForCopilotStudio | Should -BeOfType [bool]
        $rules['CopilotTranscripts'].inputs.BlockAccessToSessionTranscriptsForCopilotStudio | Should -BeFalse -Because 'a setting that is not in the file stays'
        $rules['Knowledge'].inputs.Sites[0].Access | Should -Be 'Allow'
        $server.ruleSet.parameters.Count | Should -Be 2
        foreach ($parameter in $server.ruleSet.parameters) { $parameter.value -is [array] | Should -BeTrue -Because 'the service expects a list' }
        ($server.ruleSet.parameters | Where-Object resourceType -EQ 'App').value[0].value | Should -Be '20' -Because 'Terraform manages that rule'
        $viewers = $server.ruleSet.parameters | Where-Object resourceType -EQ 'UsersBot'
        ($viewers.value | Where-Object id -EQ 'MaximumShareLimit').value | Should -BeOfType [string]
        Get-Content (Join-Path $plan 'evidence/group-rules.log') | Should -HaveCount 4

        $script:plan = Join-Path $client 'plan2'
        Invoke-Plan | Should -BeFalse
        Join-Path $plan 'group-rules.json' | Should -Not -Exist
    }

    It 'plans the rules of a group that Terraform creates in the same run' {
        $server.groups = @()
        Set-Rule 'CopilotTranscripts: { BlockTranscriptRecordingForCopilotStudio: true }'
        Invoke-Plan | Should -BeTrue
        $server.groups = @(@{ id = 'g1'; displayName = 'GaC Dev' })
        $null = Invoke-Apply
        $writes | Should -Be 'Patch /governance/ruleBasedPolicies/p1'
    }

    It 'stops when the tenant changed after the plan' {
        Set-Rule @'
CopilotTranscripts: { BlockTranscriptRecordingForCopilotStudio: true }
Sharing (UsersBot): { MaximumShareLimit: 10 }
'@
        $null = Invoke-Plan
        $server.ruleSet.parameters[1].value[1].value = '50'
        { Invoke-Apply } | Should -Throw '*changed after the plan was made*'
        $writes | Should -BeNullOrEmpty
    }

    It 'goes on when a setting already has the new value after the plan' {
        Set-Rule @'
CopilotTranscripts: { BlockTranscriptRecordingForCopilotStudio: true }
Sharing (UsersBot): { MaximumShareLimit: 10 }
'@
        $null = Invoke-Plan
        $server.ruleSet.parameters[1].value[1].value = '10'
        $null = Invoke-Apply
        $script:plan = Join-Path $client 'plan2'
        Invoke-Plan | Should -BeFalse
    }

    It 'warns about a setting that the service leaves out' {
        Set-Rule 'CopilotTranscripts: { BlockTranscriptRecording: true }'
        $null = Invoke-Plan
        Mock Invoke-RestMethod { ConvertTo-Json $server.policy -Depth 20 | ConvertFrom-Json } -ParameterFilter { $Method -eq 'Patch' }
        Invoke-Apply | Should -BeLike '*type=warning*CopilotTranscripts, BlockTranscriptRecording*'
    }

    It 'refuses to choose between two groups with the same name' {
        $server.groups = @(@{ id = 'g1'; displayName = 'GaC Dev' }, @{ id = 'g2'; displayName = 'GaC Dev' })
        Set-Rule 'CopilotTranscripts: { BlockTranscriptRecordingForCopilotStudio: true }'
        { Invoke-Plan } | Should -Throw "*2 environment groups called 'GaC Dev'*"
    }
}
