# Signs in as the account that tests agents, with the secret that New-AgentTestSignIn.ps1 made. Dot-source this file.

# Returns an access token that works for about an hour, and a new refresh token that works for 90 days. The old one stays valid.
function Get-AgentTestSignIn {
    $help = "See 'Test the agents' in docs/runbooks/solutions.md."
    if (-not $env:AGENT_TEST_CLIENT_ID) { throw "Testing an agent needs a test account. Fill in agentTestClientId in variables.yml. $help" }
    # Azure Pipelines leaves $(name) as it is when the variable does not exist.
    if (-not $env:AGENT_TEST_REFRESH_TOKEN -or $env:AGENT_TEST_REFRESH_TOKEN.StartsWith('$(')) {
        throw "The variable group agent-tests has no agentTestRefreshToken. $help"
    }
    $tenant = az account get-access-token --resource https://service.powerapps.com --query tenant --output tsv
    try {
        Invoke-RestMethod "https://login.microsoftonline.com/$tenant/oauth2/v2.0/token" -Method Post -Body @{
            client_id = $env:AGENT_TEST_CLIENT_ID; grant_type = 'refresh_token'; refresh_token = $env:AGENT_TEST_REFRESH_TOKEN
            scope = 'https://api.powerplatform.com/.default offline_access'
        }
    } catch { throw "The pipeline cannot sign in as the test account: $_`nRun New-AgentTestSignIn.ps1 again and replace agentTestRefreshToken. $help" }
}
