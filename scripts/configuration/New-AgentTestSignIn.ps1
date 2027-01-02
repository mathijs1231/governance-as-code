#Requires -Version 5.1
<#
.SYNOPSIS
    Signs in as the account that tests agents, and copies the sign-in to the clipboard, as a secret for the pipelines.
.DESCRIPTION
    Run this yourself, on your own computer. Unlike the other scripts, it also works in Windows PowerShell 5.1, which every Windows
    computer has. It opens the browser. Sign in there as the test account, not as yourself.
    Copilot Studio only lets a signed-in user test an agent. The secret on the clipboard is a refresh token, with which
    Test-Agent.ps1 signs in as that user. It works for 90 days. "Test the agents" in docs/runbooks/solutions.md explains where to
    put it.
.PARAMETER TenantId
    Directory (tenant) ID, or a domain such as contoso.onmicrosoft.com.
.PARAMETER ClientId
    Application (client) ID of the app registration for the tests.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [guid] $ClientId
)

$ErrorActionPreference = 'Stop'
$login = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0"

function ConvertTo-Base64Url {
    param([byte[]] $Bytes)

    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# --- Sign in with the browser ----------------------------------------------------------------------------------------
# Not with a code on another device, because many organizations block that.
$random = [byte[]]::new(32)
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($random)
$verifier = ConvertTo-Base64Url $random
$state = "$([guid]::NewGuid())"
$port = Get-Random -Minimum 49152 -Maximum 65535
$request = [ordered]@{
    client_id = "$ClientId"; response_type = 'code'; redirect_uri = "http://localhost:$port"; state = $state; prompt = 'select_account'
    scope = 'https://api.powerplatform.com/.default offline_access openid profile'
    code_challenge = ConvertTo-Base64Url ([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::ASCII.GetBytes($verifier)))
    code_challenge_method = 'S256'
}
$address = "$login/authorize?" + (($request.Keys | ForEach-Object { "$_=$([uri]::EscapeDataString($request[$_]))" }) -join '&')

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$port/")
$listener.Start()
try {
    Write-Host "Sign in as the test account in the browser. If it does not open, or signs you in as yourself, open this address in a private window:`n$address"
    Start-Process $address
    $deadline = [datetime]::UtcNow.AddMinutes(10)
    do {
        $waiting = $listener.GetContextAsync()
        while (-not $waiting.AsyncWaitHandle.WaitOne(500)) { if ([datetime]::UtcNow -gt $deadline) { throw 'Nobody signed in within 10 minutes.' } }
        $context = $waiting.Result
        $answer = $context.Request.QueryString
        $page = [System.Text.Encoding]::UTF8.GetBytes('You can close this window and go back to PowerShell.')
        $context.Response.ContentType = 'text/plain'
        $context.Response.Close($page, $true)
        # A browser can also ask for other things here, such as an icon.
    } until ($answer['state'] -ceq $state)
} finally {
    $listener.Close()
}
if (-not $answer['code']) { throw "The sign-in failed: $($answer['error']) $($answer['error_description'])" }

$tokens = Invoke-RestMethod "$login/token" -Method Post -Body @{
    client_id = "$ClientId"; grant_type = 'authorization_code'; code = $answer['code']; redirect_uri = $request.redirect_uri; code_verifier = $verifier
    scope = $request.scope
}

# --- Show who signed in, because the browser can choose the wrong account ---------------------------------------------
$claims = $tokens.id_token.Split('.')[1].Replace('-', '+').Replace('_', '/')
while ($claims.Length % 4) { $claims += '=' }
$claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($claims)) | ConvertFrom-Json
Set-Clipboard $tokens.refresh_token
Write-Host "Signed in as $($claims.preferred_username). Is that not the test account? Then run this again."
Write-Host 'The secret is on the clipboard. Paste it in Azure DevOps, in agentTestRefreshToken of the variable group agent-tests, and then copy something else.'
Write-Host "Run this again before $([datetime]::Today.AddDays(85).ToString('d MMMM yyyy', [cultureinfo]::InvariantCulture)), because the sign-in ends after 90 days. That is not needed when the pipeline renew-agent-sign-in renews it."
