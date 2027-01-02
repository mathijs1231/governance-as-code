#Requires -Version 7.6
<#
.SYNOPSIS
    Creates the settings for new environments, from Azure Pipelines.
.DESCRIPTION
    DEV, TEST, ACC and PROD become a business line, or are added to one that exists (New-BusinessLine.ps1). A developer
    environment and environments that join the groups of another business line get their own files (New-EnvironmentSet.ps1).
    Stages the files. After this, templates/steps/open-pull-request.yml checks them and opens the pull request.
    Nothing changes in the tenant.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER SharedGroup
    'new' makes a business line with its own environment group and policies. Any other value is the name of the business
    line, or of an existing set, whose group the environments join.
.PARAMETER PullRequestFile
    Gets the branch, title and description for New-PullRequest.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [string] $Purpose,
    [Parameter(Mandatory)] [string] $Owner,
    [string[]] $Stage,
    [string] $SharedGroup = 'new',
    [Parameter(Mandatory)] [string] $PullRequestFile
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

if (-not $Stage) { throw 'Choose at least one environment.' }

$request = @{ ConfigurationRoot = $ConfigurationRoot; Name = $Name; Purpose = $Purpose; Owner = $Owner }
$ownFiles = @($Stage)
if ($SharedGroup -eq 'new') {
    $ownFiles = @($Stage | Where-Object { $_ -eq 'developer' })
    $lineStages = @($Stage | Where-Object { $_ -ne 'developer' })
    if ($lineStages) { & (Join-Path $PSScriptRoot '../configuration/New-BusinessLine.ps1') @request -Stage $lineStages }
} else {
    $request.SharedGroup = $SharedGroup
}
if ($ownFiles) { & (Join-Path $PSScriptRoot '../configuration/New-EnvironmentSet.ps1') @request -Stage $ownFiles }
git -C $ConfigurationRoot add --all

# A developer environment has no solutions of its own to deploy.
$connections = ($Stage | Where-Object { $_ -ne 'developer' }) ? "`n`nTo deploy solutions here, also prepare this in Azure DevOps, if it is not there yet: a service connection for $Name, and the variable group " +
"otap-$Name in the Library with its name as serviceConnection and prodServiceConnection. See 'A service connection for each OTAP line' in docs/runbooks/solutions.md of the product. " +
'After the merge, make the solution in DEV and run new-solution.' : ''
[ordered]@{
    Branch      = "new-environments/$Name-$env:BUILD_BUILDID"
    Title       = "Add $($Stage.ToUpperInvariant() -join ', ') for $Name"
    Description = "$Purpose`n`nRequested by $env:BUILD_REQUESTEDFOR with the $env:BUILD_DEFINITIONNAME pipeline.`n`n" +
    'Change the files in this branch if something has to be different. For a business line, that is one file in business-lines/. After the merge, platform-provision makes a plan and waits for approval.' + $connections
} | ConvertTo-Json | Set-Content $PullRequestFile
