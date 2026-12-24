#Requires -Version 7.6
<#
.SYNOPSIS
    Downloads one Terraform version, checks its SHA-256 checksum and adds it to the PATH of the pipeline job.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [version] $Version,
    [Parameter(Mandatory)] [string] $Destination
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$system = $IsWindows ? 'windows' : $IsMacOS ? 'darwin' : 'linux'
$architecture = "$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" -eq 'Arm64' ? 'arm64' : 'amd64'
$file = "terraform_${Version}_${system}_${architecture}.zip"
$source = "https://releases.hashicorp.com/terraform/$Version"

$null = New-Item $Destination -ItemType Directory -Force
$zip = Join-Path $Destination $file
Invoke-WebRequest "$source/$file" -OutFile $zip
$checksums = (Invoke-RestMethod "$source/terraform_${Version}_SHA256SUMS") -split "`n"
$expected = ($checksums | Where-Object { $_ -like "*  $file" }) -split ' ' | Select-Object -First 1
if (-not $expected -or (Get-FileHash $zip -Algorithm SHA256).Hash -ne $expected) {
    throw "The checksum of $file does not match the published one."
}

Expand-Archive $zip $Destination -Force
Remove-Item $zip
Write-Host "Installed Terraform $Version."
Write-Host "##vso[task.prependpath]$Destination"
