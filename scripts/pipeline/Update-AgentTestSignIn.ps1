#Requires -Version 7.6
<#
.SYNOPSIS
    Replaces the sign-in of the account that tests agents with a new one, in the variable group agent-tests.
.DESCRIPTION
    A sign-in stops working after 90 days. Microsoft Entra gives a new one every time it is used, so a run every month keeps the
    account signed in. When a run fails, the old sign-in stays in the variable group.
    Check only looks at the variable group, so it needs no sign-in. Renew does the same and then replaces the sign-in. That stays
    one step, so that the new sign-in never leaves it.
    Saves it with the access token of the pipeline run. For that, the build service needs the role Administrator on the group.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Check', 'Renew')] [string] $Action
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'AgentTestSignIn.ps1')
$help = "See 'Keep the test account signed in' in docs/runbooks/solutions.md."

$collection = "$env:SYSTEM_COLLECTIONURI".TrimEnd('/')
$headers = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
$groups = "$collection/$env:SYSTEM_TEAMPROJECTID/_apis/distributedtask/variablegroups"
$group = @((Invoke-RestMethod "${groups}?groupName=agent-tests&api-version=7.1" -Headers $headers).value)
if ($group.Count -ne 1) { throw "The pipeline does not see the variable group agent-tests. $help" }
# The list can leave out the projects that share the group. Saving without them would end the sharing.
$group = Invoke-RestMethod "$groups/$($group[0].id)?api-version=7.1" -Headers $headers
if ($group.isShared -and -not $group.variableGroupProjectReferences) { throw 'The variable group agent-tests is shared, but Azure DevOps does not say with which projects. Use a group that only this project has.' }
if ($group.type -eq 'AzureKeyVault') { throw 'The variable group agent-tests is linked to a Key Vault. This pipeline can only save the sign-in in the group itself.' }
if ($Action -eq 'Check') {
    Write-Host 'The pipeline can read the variable group agent-tests.'
    return
}

$refreshToken = (Get-AgentTestSignIn).refresh_token
if (-not $refreshToken) { throw 'Microsoft Entra did not give a new sign-in. The old one is still in the variable group.' }

# Azure DevOps replaces the whole group, so send back everything it had. It keeps a secret that has no value here.
$group.variables.agentTestRefreshToken = @{ isSecret = $true; value = $refreshToken }
$body = $group | Select-Object name, description, type, variables, @{
    # It refuses a project without the name of the group, and does not always give that name, or any project, itself.
    Name = 'variableGroupProjectReferences'; Expression = {
        $projects = @($group.variableGroupProjectReferences | Where-Object { $_.projectReference.id })
        if (-not $projects) { $projects = @(@{ projectReference = @{ id = $env:SYSTEM_TEAMPROJECTID } }) }
        , @($projects | ForEach-Object {
                @{ name = $_.name ? $_.name : $group.name; description = "$($_.description ?? $group.description)"; projectReference = @{ id = $_.projectReference.id } }
            })
    }
} | ConvertTo-Json -Depth 10
try {
    $null = Invoke-RestMethod "$collection/_apis/distributedtask/variablegroups/$($group.id)?api-version=7.1" -Method Put -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $body
} catch { throw "The pipeline cannot save the new sign-in: $_`nThe old one is still in the variable group. If this is about permissions, give the build service the role Administrator on agent-tests. $help" }
Write-Host "The test account stays signed in until $([datetime]::UtcNow.AddDays(90).ToString('d MMMM yyyy', [cultureinfo]::InvariantCulture)), unless its password changes or somebody ends its sessions."
