BeforeAll {
    $script:check = Join-Path $PSScriptRoot '../scripts/validation/Test-Configuration.ps1'
    $script:example = Join-Path $PSScriptRoot '../client-template'

    # Runs the check on a copy of the example client after applying one change to it.
    function Invoke-CheckWithChange {
        param([scriptblock] $Change)

        $copy = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item $script:example $copy -Recurse
        Push-Location $copy
        try { & $Change } finally { Pop-Location }
        $output = [System.Collections.Generic.List[string]]::new()
        $failed = $false
        try { & $script:check -ConfigurationRoot $copy 6>&1 | ForEach-Object { $output.Add("$_") } } catch { $failed = $true }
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
    It 'accepts the example client' {
        { & $script:check 6>$null } | Should -Not -Throw
    }

    It 'rejects <Name>' -ForEach @(
        @{
            Name = 'a property that is not in the schema'; Expected = 'environments/dev.yaml*colour*'
            Change = { Add-Content environments/dev.yaml 'colour: blue' }
        }
        @{
            Name = 'an environment type that is not supported'; Expected = 'environments/dev.yaml*'
            Change = { Edit-File environments/dev.yaml 'type: Sandbox' 'type: Developer' }
        }
        @{
            Name = 'a file that is not valid YAML'; Expected = 'environments/dev.yaml: not valid YAML*'
            Change = { Add-Content environments/dev.yaml 'broken: [' }
        }
        @{
            Name = 'an empty file'; Expected = 'environments/dev.yaml*'
            Change = { Set-Content environments/dev.yaml '' }
        }
        @{
            Name = 'a missing tenant file'; Expected = 'environments/_tenant.yaml: file is missing.*'
            Change = { Remove-Item environments/_tenant.yaml }
        }
        @{
            Name = 'a location that is not allowed'; Expected = "*location 'asia' is not in allowedLocations*"
            Change = { Add-Content environments/dev.yaml 'location: asia' }
        }
        @{
            Name = 'two environments with the same URL'; Expected = "*domain 'contoso-gac-dev' is used by more than one*"
            Change = { Copy-Item environments/dev.yaml environments/copy.yaml }
        }
        @{
            Name = 'an environment without a DLP policy'; Expected = '*dev.yaml: no DLP policy applies*'
            Change = { Remove-Item dlp/sandbox-baseline.yaml }
        }
        @{
            Name = 'a policy for an unknown environment'; Expected = "*environment 'prod' has no file*"
            Change = { Edit-File dlp/sandbox-baseline.yaml '- dev' "- dev`n  - prod" }
        }
        @{
            Name = 'a connector in two groups'; Expected = "*connector 'shared_teams' is in more than one group*"
            Change = { Edit-File dlp/sandbox-baseline.yaml '- shared_dropbox' '- shared_teams' }
        }
        @{
            Name = 'custom connector patterns without a final catch-all'; Expected = "*last customConnectors pattern must be*"
            Change = { Edit-File dlp/sandbox-baseline.yaml '"*"' 'https://*.example.com' }
        }
    ) {
        $result = Invoke-CheckWithChange $Change
        $result.Failed | Should -BeTrue
        $result.Output | Should -BeLike "*$Expected"
    }
}
