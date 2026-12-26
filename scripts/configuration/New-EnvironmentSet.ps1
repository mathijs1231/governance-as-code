#Requires -Version 7.6
#Requires -Modules powershell-yaml
<#
.SYNOPSIS
    Writes separate files for one environment or a set of environments (DEV, TEST, ACC, PROD) from the client's blueprint.
    The stage developer is a developer environment for one person, the owner.
.DESCRIPTION
    Reads configuration/blueprint.yaml in the client's repository. For every stage it writes the environment, its
    Entra group and its roles. It also writes the environment groups that do not exist yet, with their policies.
    Everything for one environment is in files with the same name, such as hr-test.yaml. Existing files never change, and
    these files do not follow later changes to the blueprint. For that, make a business line with New-BusinessLine.ps1.

    Nothing is sent to a tenant. Run Test-Configuration.ps1 afterwards, and open a pull request with the new files.
.PARAMETER Name
    Short name of the set, such as hr. Environments are called hr-dev, hr-test, hr-acc and hr-prod.
.PARAMETER SharedGroup
    Name of a business line or an existing set. The new environments join its environment groups, with the same settings and
    policies. Leave it out to give this set its own groups.
.EXAMPLE
    ./scripts/configuration/New-EnvironmentSet.ps1 -ConfigurationRoot ../contoso-governance -Name invoices `
        -Purpose 'Invoice apps' -Owner jdoe@contoso.com -Stage dev, prod -SharedGroup finance
.EXAMPLE
    ./scripts/configuration/New-EnvironmentSet.ps1 -ConfigurationRoot ../contoso-governance -Name jdoe `
        -Purpose 'Personal' -Owner jdoe@contoso.com -Stage developer
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [string] $Purpose,
    [Parameter(Mandatory)] [string] $Owner,
    [ValidateSet('dev', 'test', 'acc', 'prod', 'developer')] [string[]] $Stage = @('dev', 'test', 'acc', 'prod'),
    [string] $SharedGroup
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Blueprint.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path

# With the files of the business lines, so that their groups can be shared and their names are taken.
$combined = Join-Path ([System.IO.Path]::GetTempPath()) "settings-$([guid]::NewGuid())"
try {
    & (Join-Path $PSScriptRoot 'Expand-BusinessLine.ps1') -ConfigurationRoot $root -Destination $combined 6>$null
    $set = Get-BlueprintFile -Root $combined -Name $Name -Purpose $Purpose -Owner $Owner -Stage $Stage -SharedGroup $SharedGroup
    $existingFiles = @($set.Files.Path | Where-Object { Test-Path (Join-Path $combined $_) })
} finally {
    Remove-Item $combined -Recurse -Force -ErrorAction Ignore
}

$notShared = @($set.Groups | Where-Object { $_.OfSet -and -not $_.Exists })
if ($SharedGroup -and $notShared) { throw "Set '$SharedGroup' has no environment group '$($notShared.Key -join "' or '")', so it cannot be shared." }
if ($existingFiles) {
    $edit = (Test-Path (Join-Path $root "business-lines/$Name.yaml")) ? "business-lines/$Name.yaml" : 'them'
    throw "These files already exist, so nothing was written: $($existingFiles -join ', '). Edit $edit to change the environment."
}

foreach ($file in $set.Files) {
    Write-SettingsFile $root $file.Path $file.Schema $file.Content
    Write-Host "  + $($file.Path)"
}
foreach ($group in $set.Groups | Where-Object Exists) { Write-Host "  = existing environment group $($group.Key)" }
