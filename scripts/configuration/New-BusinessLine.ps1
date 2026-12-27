#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Writes business-lines/<name>.yaml for a new business line, or adds environments to a business line that exists.
.DESCRIPTION
    The file only says what is different from the standard in configuration/blueprint.yaml. A new file has no differences yet.
    Of a business line that exists, only the list of stages changes. Its purpose, owner and differences stay as they are.

    Nothing is sent to a tenant. Run Test-Configuration.ps1 afterwards, and open a pull request with the file.
.PARAMETER Name
    Short name of the business line, such as finance. Environments are called finance-dev, finance-test, finance-acc and
    finance-prod.
.EXAMPLE
    ./scripts/configuration/New-BusinessLine.ps1 -ConfigurationRoot ../contoso-governance -Name finance `
        -Purpose 'Apps and agents for Finance' -Owner jdoe@contoso.com -Stage dev, prod
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [string] $Purpose,
    [Parameter(Mandatory)] [string] $Owner,
    [ValidateSet('dev', 'test', 'acc', 'prod')] [string[]] $Stage = @('dev', 'test', 'acc', 'prod')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Blueprint.ps1')
Assert-SetInput -Name $Name -Purpose $Purpose -Owner $Owner
$folder = Join-Path (Resolve-Path $ConfigurationRoot).Path 'business-lines'
$file = Join-Path $folder "$Name.yaml"
$path = "business-lines/$Name.yaml"
$Stage = @('dev', 'test', 'acc', 'prod' | Where-Object { $_ -in $Stage })

if (-not (Test-Path $file)) {
    $null = New-Item $folder -ItemType Directory -Force
    $content = @(
        "# yaml-language-server: `$schema=$schemaUri/business-line.schema.json"
        '# What this business line needs on top of the standard in configuration/blueprint.yaml.'
        '# Add connectors, groupRules or environmentSettings here when it has to differ from that standard.'
        (ConvertTo-Yaml ([ordered]@{ purpose = $Purpose.Trim(); owner = $Owner })).TrimEnd()
        "stages: [$($Stage -join ', ')]"
    )
    Set-Content $file (($content -join "`n") + "`n") -NoNewline
    Write-Host "  + $path"
    return
}

# Only the lines with the stages change, so that comments and the order of the file stay as they are.
$text = Get-Content $file -Raw
$existing = @(($text | ConvertFrom-Yaml).stages)
$new = @($Stage | Where-Object { $_ -notin $existing })
if (-not $new) { throw "$path already has $($Stage -join ', '), so nothing was written. Edit the file to change the business line." }
$all = @('dev', 'test', 'acc', 'prod' | Where-Object { $_ -in $existing -or $_ -in $new })
$changed = [regex]::Replace($text, '(?m)^stages:\s*\[[^\]]*\]', "stages: [$($all -join ', ')]")
if ($changed -eq $text) {
    $changed = [regex]::Replace($text, '(?m)^(stages:[^\S\n]*(?:#.*)?\n)([^\S\n]*- )', { param($match) $match.Groups[1].Value + -join ($new | ForEach-Object { "$($match.Groups[2].Value)$_`n" }) + $match.Groups[2].Value })
}
if (Compare-Object @(($changed | ConvertFrom-Yaml).stages) $all) { throw "Add $($new -join ', ') to the stages in $path by hand. This script does not understand how the list is written." }
Set-Content $file $changed -NoNewline
Write-Host "  ~ $path now also has $($new -join ', ')"
