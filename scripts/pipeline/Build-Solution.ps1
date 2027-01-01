#Requires -Version 7.6
<#
.SYNOPSIS
    Packs solutions from the client's repository as managed solutions, ready for every stage.
.DESCRIPTION
    Has no access to the tenant. templates/steps/build-solutions.yml has a step for each action:
      Choose     finds the solutions and the order to import them
      Pack       makes the packages
      Settings   makes the settings for each stage, and decides which stages can be deployed
    They write to OutputDirectory:
      <name>.zip            the managed solution, with the number of the run as the last part of its version
      <name>.<stage>.zip    the same with the shared test sets, for the stage that tests the agents: EVAL, or TEST without EVAL
      <name>.<stage>.json   deployment settings for that stage, without the entries that have no value
      solutions.json        the solutions in the order to import them, with their environments and what to check after the import.
                            Every action adds its part.
    A stage can only be deployed when every environment variable has a value or a default value. The run stops before the
    first stage where one is missing, with a warning for each. Settings sets the output variables eval, test, acc and prod to
    true or false. Pack adds the test sets in sharedTests of any solution.yaml to every agent, and lets Test-Agent.ps1 run them.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository. For 'changed' it needs the last two commits.
.PARAMETER Solution
    Only for Choose. Unique names, or 'changed' for the solutions that the last commit on main changed. In a pull request, that
    commit is the merge that Azure DevOps prepares.
.PARAMETER LastStage
    Only for Settings. Stages after this one are left out.
.PARAMETER CheckOnly
    For a pull request: also builds another branch than main, and only warns about missing values.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Choose', 'Pack', 'Settings')] [string] $Action,
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $OutputDirectory,
    [string[]] $Solution,
    [ValidateSet('eval', 'test', 'acc', 'prod')] [string] $LastStage = 'prod',
    [switch] $CheckOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot '../configuration/Environment.ps1')
. (Join-Path $PSScriptRoot '../configuration/TestSet.ps1')
$root = (Resolve-Path $ConfigurationRoot).Path
$output = (New-Item $OutputDirectory -ItemType Directory -Force).FullName

if (-not $CheckOnly -and $env:BUILD_SOURCEBRANCH -ne 'refs/heads/main') { throw 'Only the branch main can be deployed. Merge the change first.' }
if (-not $env:BUILD_BUILDID) { throw 'Environment variable BUILD_BUILDID is missing. Run this script from templates/steps/build-solutions.yml.' }

function Write-PipelineWarning {
    param([string] $Message)

    Write-Host "##vso[task.logissue type=warning]$Message"
}

# --- Which solutions, and in which order -----------------------------------------------------------------------------
function Read-Definition {
    param([string[]] $Name)

    $definitions = @{}
    foreach ($item in $Name) { $definitions[$item] = Get-Content "$root/solutions/$item/solution.yaml" -Raw | ConvertFrom-Yaml }
    $definitions
}

if ($Action -eq 'Choose') {
    if (-not $Solution) { throw "Choose needs the names of the solutions, or 'changed'." }
    if ("$Solution" -eq 'changed') {
        $Solution = git -C $root diff --name-only 'HEAD^1' HEAD -- solutions | ForEach-Object { ($_ -split '/')[1] } |
            Select-Object -Unique | Where-Object { Test-Path "$root/solutions/$_/solution.yaml" }
    }
    foreach ($name in $Solution) {
        if ($name -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$' -or -not (Test-Path "$root/solutions/$name/solution.yaml")) { throw "There is no solution '$name' in solutions/." }
    }
    $definitions = Read-Definition $Solution
    $remaining = [System.Collections.Generic.List[string]]@($definitions.Keys | Sort-Object)
    $ordered = @(while ($remaining.Count) {
            $next = $remaining | Where-Object { -not ($definitions[$_].dependsOn | Where-Object { $_ -in $remaining }) } | Select-Object -First 1
            if (-not $next) { throw "These solutions depend on each other in a circle: $($remaining -join ', '). Correct dependsOn." }
            $null = $remaining.Remove($next)
            $next
        })
    ConvertTo-Json @($ordered | ForEach-Object { [ordered]@{ name = $_ } }) | Set-Content "$output/solutions.json"
    Write-Host ($ordered ? "Solutions in the order to import them: $($ordered -join ', ')." : 'There is no solution to build.')
    return
}

$built = @(Get-Content "$output/solutions.json" -Raw | ConvertFrom-Json -AsHashtable)
$definitions = Read-Definition $built.name

# --- Pack ------------------------------------------------------------------------------------------------------------
if ($Action -eq 'Pack') {
    # Test sets for every agent
    $sharedTests = @(foreach ($file in Get-ChildItem "$root/solutions/*/solution.yaml") {
            foreach ($test in (Get-Content $file -Raw | ConvertFrom-Yaml).sharedTests | Where-Object { $_ }) {
                $set = @(Get-TestSet "$($file.Directory)/src" | Where-Object Name -EQ $test.testSet)
                if ($set.Count -ne 1) { throw "solutions/$($file.Directory.Name) has $($set.Count) test sets with the name '$($test.testSet)', instead of one." }
                @{ Owner = $file.Directory.Name; TestSet = $set[0]; PassRate = $test.passRate; Exclude = $test.exclude }
            }
        })

    foreach ($item in $built) {
        $name = $item.name
        $folder = "$root/solutions/$name"
        $manifest = "$folder/src/Other/Solution.xml"
        $xml = [xml]::new()
        $xml.PreserveWhitespace = $true
        $xml.Load($manifest)
        $version = [version]$xml.ImportExportXml.SolutionManifest.Version
        $item.version = '{0}.{1}.{2}.{3}' -f $version.Major, $version.Minor, [Math]::Max(0, $version.Build), $env:BUILD_BUILDID
        $xml.ImportExportXml.SolutionManifest.Version = $item.version
        $xml.Save($manifest)
        pac solution pack --zipfile "$output/$name.zip" --folder "$folder/src" --packagetype Managed | Write-Host

        $agents = @(Get-ChildItem "$folder/src/bots" -Directory -ErrorAction Ignore | ForEach-Object Name)
        $tests = @($definitions[$name].agentTests | Where-Object { $_ })
        $testStage = 'eval', 'test' | Where-Object { $definitions[$name].environments[$_] } | Select-Object -First 1
        foreach ($shared in $testStage ? $sharedTests : @()) {
            foreach ($agent in $agents | Where-Object { $_ -notin $shared.Exclude }) {
                $set = $shared.TestSet
                if ($name -ne $shared.Owner -or $agent -ne $set.Agent) { Copy-TestSet $set $agent "$folder/src" }
                # The solution can only choose who asks the questions.
                $own = $tests | Where-Object { $_.agent -eq $agent -and $_.testSet -eq $set.Name }
                $tests = @($tests | Where-Object { $_ -notin $own }) + @{ agent = $agent; testSet = $set.Name; passRate = $shared.PassRate; connectionId = $own.connectionId }
            }
        }
        # Later stages do not need the shared test sets, so only the stage that runs them gets this file.
        if ($agents -and $sharedTests -and $testStage) { pac solution pack --zipfile "$output/$name.$testStage.zip" --folder "$folder/src" --packagetype Managed | Write-Host }

        # Category 5 is a cloud flow. One that is off in DEV may stay off.
        $flows = Get-ChildItem "$folder/src/Workflows" -Filter *.data.xml -File -ErrorAction Ignore | ForEach-Object {
            $flow = ([xml](Get-Content $_ -Raw)).Workflow
            if ($flow.Category -eq '5' -and $flow.StateCode -eq '1') { [ordered]@{ id = $flow.WorkflowId.Trim('{}'); name = $flow.GetAttribute('Name') } }
        }
        $item.agents = $agents
        $item.flows = @($flows)
        $item.agentTests = $tests
        $item.testStage = $testStage
        Write-Host "Packed $name $($item.version)."
    }
    ConvertTo-Json $built -Depth 5 | Set-Content "$output/solutions.json"
    return
}

# --- Settings --------------------------------------------------------------------------------------------------------
$environmentFiles = Read-EnvironmentFile $root
$allStages = 'eval', 'test', 'acc', 'prod'
$stages = $allStages[0..$allStages.IndexOf($LastStage)]
$missing = @{}
foreach ($item in $built) {
    $name = $item.name
    $generated = Join-Path ([System.IO.Path]::GetTempPath()) "$([guid]::NewGuid()).json"
    pac solution create-settings --solution-folder "$root/solutions/$name/src" --settings-file $generated | Write-Host
    $required = Get-Content $generated -Raw | ConvertFrom-Json
    Remove-Item $generated

    $item.source = [ordered]@{ name = $definitions[$name].environments.dev; domain = $environmentFiles[$definitions[$name].environments.dev].domain }
    $item.connectionReferences = @($required.ConnectionReferences | ForEach-Object LogicalName)
    $item.environments = [ordered]@{}
    foreach ($stage in $stages | Where-Object { $definitions[$name].environments[$_] }) {
        $environment = $definitions[$name].environments[$stage]
        $file = "solutions/$name/settings/$environment.json"
        $settings = (Test-Path "$root/$file") ? (Get-Content "$root/$file" -Raw | ConvertFrom-Json) : $null
        $variables = @($settings.EnvironmentVariables | Where-Object { $_.Value -and $_.SchemaName -in $required.EnvironmentVariables.SchemaName } |
                Select-Object SchemaName, Value)
        $connections = @($settings.ConnectionReferences | Where-Object { $_.ConnectionId -and $_.LogicalName -in $required.ConnectionReferences.LogicalName } |
                Select-Object LogicalName, ConnectionId, ConnectorId)

        foreach ($variable in $required.EnvironmentVariables | Where-Object { -not $_.DefaultValue -and $_.SchemaName -notin $variables.SchemaName }) {
            $missing[$stage] += @("${file}: environment variable $($variable.SchemaName) has no value.")
        }
        foreach ($reference in $required.ConnectionReferences | Where-Object LogicalName -NotIn $connections.LogicalName) {
            Write-PipelineWarning "${file}: $($reference.LogicalName) has no connection. Flows that use it stay off, and the run stops there, until someone chooses one in the environment."
        }
        [ordered]@{ EnvironmentVariables = $variables; ConnectionReferences = $connections } | ConvertTo-Json -Depth 5 | Set-Content "$output/$name.$stage.json"
        $item.environments[$stage] = [ordered]@{ name = $environment; domain = $environmentFiles[$environment].domain }
    }
}
ConvertTo-Json $built -Depth 5 | Set-Content "$output/solutions.json"

# --- Which stages can go on ------------------------------------------------------------------------------------------
$used = @($stages | Where-Object { $_ -in $built.environments.Keys })
foreach ($stage in $used) { $missing[$stage] | Where-Object { $_ } | ForEach-Object { Write-PipelineWarning $_ } }
if ($CheckOnly) { return }
$ready = @(foreach ($stage in $used) {
        if ($missing[$stage]) { break }
        $stage
    })
if ($ready.Count -lt $used.Count) {
    if (-not $ready) { throw "$($used[0].ToUpperInvariant()) cannot be deployed yet. Fill in the values in the warnings above." }
    Write-PipelineWarning "The run stops after $($ready[-1].ToUpperInvariant()), because later stages miss a value."
    Write-Host '##vso[task.complete result=SucceededWithIssues]'
} elseif (-not $used) {
    Write-PipelineWarning 'There is nothing to deploy. Start the pipeline with the name of a solution, and check environments in its solution.yaml.'
    Write-Host '##vso[task.complete result=SucceededWithIssues]'
}
foreach ($stage in $allStages) { Write-Host "##vso[task.setvariable variable=$stage;isOutput=true]$("$($stage -in $ready)".ToLowerInvariant())" }
foreach ($item in $built) { Write-Host "$($item.name) $($item.version): $($ready.Where({ $_ -in $item.environments.Keys }) -join ', ')" }
