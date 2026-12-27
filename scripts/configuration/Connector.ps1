# What the scripts know about connectors. Dot-source this file.

# Returns true for a connector that a data policy cannot block.
# https://learn.microsoft.com/power-platform/admin/dlp-connector-classification#list-of-connectors-that-you-cant-block
function Test-UnblockableConnector {
    param([string] $Connector)

    $Connector -in @(
        'shared_approvals', 'shared_commondataservice', 'shared_commondataserviceforapps', 'shared_conversionservice'
        'shared_excelonlinebusiness', 'shared_flowpush', 'shared_kaizala', 'shared_office365', 'shared_office365groups'
        'shared_office365groupsmail', 'shared_office365users', 'shared_onedriveforbusiness', 'shared_onenote'
        'shared_planner', 'shared_powerappsnotification', 'shared_powerappsnotificationv2', 'shared_powerbi'
        'shared_powervirtualagents', 'shared_sharepointonline', 'shared_shifts', 'shared_skypeforbiz', 'shared_teams'
        'shared_todo', 'shared_yammer'
    )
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
