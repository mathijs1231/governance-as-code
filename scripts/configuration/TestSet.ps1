# Reads and copies test sets of agents in the source of a solution, and finds the solutions with agents. Dot-source this file.
# Copilot Studio keeps a test set and each of its test cases as a component of type 19. A test case refers to its test set.

# Returns the names of the solutions that go through EVAL: the ones with an agent, and the ones that those need to be imported.
function Get-EvalSolution {
    param([string] $Root)

    $found = [System.Collections.Generic.List[string]]::new()
    $queue = [System.Collections.Generic.Queue[string]]::new()
    Get-ChildItem "$Root/solutions/*/src/bots/*" -Directory -ErrorAction Ignore | ForEach-Object { $queue.Enqueue($_.Parent.Parent.Parent.Name) }
    while ($queue.Count) {
        $name = $queue.Dequeue()
        if ($name -in $found) { continue }
        $found.Add($name)
        $file = "$Root/solutions/$name/solution.yaml"
        if (Test-Path $file) { (Get-Content $file -Raw | ConvertFrom-Yaml).dependsOn | Where-Object { $_ } | ForEach-Object { $queue.Enqueue($_) } }
    }
    $found
}

# Returns the test sets in the src folder of a solution, with the folders of all their components.
function Get-TestSet {
    param([string] $Source)

    $components = @(Get-ChildItem "$Source/botcomponents" -Directory -ErrorAction Ignore | ForEach-Object {
            $xml = [xml](Get-Content "$_/botcomponent.xml" -Raw)
            if ($xml.SelectSingleNode('/botcomponent/componenttype').InnerText -ne '19') { return }
            [pscustomobject]@{
                Folder = "$_"; Id = $xml.DocumentElement.GetAttribute('schemaname'); Name = $xml.SelectSingleNode('/botcomponent/name').InnerText
                Agent = $xml.SelectSingleNode('/botcomponent/parentbotid/schemaname').InnerText
                TestSet = $xml.SelectSingleNode('/botcomponent/parentbotcomponentid/schemaname').InnerText
            }
        })
    foreach ($set in $components | Where-Object { -not $_.TestSet }) {
        [pscustomobject]@{ Name = $set.Name; Agent = $set.Agent; Components = @($set) + @($components | Where-Object TestSet -EQ $set.Id) }
    }
}

# Copies a test set to an agent in another solution, instead of the one with the same name that it may have already.
function Copy-TestSet {
    param([pscustomobject] $TestSet, [string] $Agent, [string] $Source)

    Get-TestSet $Source | Where-Object { $_.Name -eq $TestSet.Name -and $_.Agent -eq $Agent } | ForEach-Object { Remove-Item $_.Components.Folder -Recurse }
    # An ID must be unique in the environment. It is the same in every run, so that an import updates the test set.
    $ids = @{}
    foreach ($component in $TestSet.Components) {
        $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$Agent $($component.Id)"))
        $ids[$component.Id] = "mspva_$([guid]::new([byte[]]$hash[0..15]))"
    }
    foreach ($component in $TestSet.Components) {
        $folder = "$Source/botcomponents/$($ids[$component.Id])"
        Copy-Item $component.Folder $folder -Recurse
        $xml = [xml](Get-Content "$folder/botcomponent.xml" -Raw)
        $xml.DocumentElement.SetAttribute('schemaname', $ids[$component.Id])
        $xml.SelectSingleNode('/botcomponent/parentbotid/schemaname').InnerText = $Agent
        if ($component.TestSet) { $xml.SelectSingleNode('/botcomponent/parentbotcomponentid/schemaname').InnerText = $ids[$component.TestSet] }
        $xml.Save("$folder/botcomponent.xml")
    }
}
