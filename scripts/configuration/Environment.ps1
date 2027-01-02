# Reads the environments of a client for scripts that do not use Terraform. Dot-source this file.

# Returns the settings of each environment by its name: the files in environments/, and the ones that business lines stand for.
function Read-EnvironmentFile {
    param([string] $Root)

    $combined = Join-Path ([System.IO.Path]::GetTempPath()) "settings-$([guid]::NewGuid())"
    $environments = @{}
    try {
        $null = & (Join-Path $PSScriptRoot 'Expand-BusinessLine.ps1') -ConfigurationRoot $Root -Destination $combined 6>$null
        foreach ($file in Get-ChildItem "$combined/environments/*.yaml", "$combined/environments/sandboxes/*.yaml" -Exclude _tenant.yaml -ErrorAction Ignore) {
            $environments[$file.BaseName] = Get-Content $file -Raw | ConvertFrom-Yaml
        }
    } finally {
        Remove-Item $combined -Recurse -Force -ErrorAction Ignore
    }
    $environments
}
