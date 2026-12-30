# What the scripts know about connectors. Dot-source this file.

# Returns true for a connector that belongs in a data policy, because an advanced connector policy does not cover it.
function Test-DataPolicyConnector {
    param([string] $Connector)

    $Connector -in 'Http', 'HttpRequestReceived', 'HttpWebhook'
}

# Returns the lists in dlp/connector-groups/ by the name that other files use for them, such as @set:high-risk.
function Read-ConnectorSet {
    param([string] $Root)

    $sets = @{}
    foreach ($file in Get-ChildItem (Join-Path $Root 'dlp/connector-groups/*.yaml') -File -ErrorAction Ignore) {
        # A file that cannot be read is for the check to report.
        try { $sets["@set:$($file.BaseName)"] = @((Get-Content $file -Raw | ConvertFrom-Yaml).connectors) } catch { continue }
    }
    $sets
}

# Replaces every reference to a list by its connectors. A reference without a file stays as it is.
function Resolve-ConnectorSet {
    param([object[]] $Connectors, [hashtable] $Sets)

    $Connectors | Where-Object { $_ } | ForEach-Object { $Sets.ContainsKey($_) ? $Sets[$_] : $_ } | Select-Object -Unique
}
