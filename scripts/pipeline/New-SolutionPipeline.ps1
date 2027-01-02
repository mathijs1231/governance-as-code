#Requires -Version 7.6
<#
.SYNOPSIS
    Creates the variable groups and pipelines in Azure DevOps that the files in pipelines/solutions/ need. Runs from Azure Pipelines.
.DESCRIPTION
    For each solution: the variable group of its OTAP line, with the names of the service connections, and a pipeline for export.yml
    and one for deploy.yml. What is there already stays as it is, also when somebody gave it another name, folder or value. Nothing
    is deleted or started, and no pipeline gets permission to use a service connection.
    Signs in with the access token of the pipeline run. docs/runbooks/solutions.md says which permissions that needs.
.PARAMETER ConfigurationRoot
    Checkout of the client's repository.
.PARAMETER Folder
    Folder in Azure DevOps for the new pipelines, such as \Solutions.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigurationRoot,
    [Parameter(Mandatory)] [string] $Folder
)

$ErrorActionPreference = 'Stop'
foreach ($variable in 'SYSTEM_ACCESSTOKEN', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'SYSTEM_TEAMPROJECT', 'BUILD_REPOSITORY_ID') {
    if (-not [Environment]::GetEnvironmentVariable($variable)) { throw "Environment variable $variable is missing. Run this script from a pipeline." }
}
if ($env:BUILD_SOURCEBRANCH -ne 'refs/heads/main') { throw 'Run this pipeline from main. Other branches have files that nobody approved yet.' }
$root = (Resolve-Path $ConfigurationRoot).Path
$organization = $env:SYSTEM_COLLECTIONURI.TrimEnd('/')
$project = "$organization/$env:SYSTEM_TEAMPROJECTID"

function Invoke-AzureDevOps {
    param([string] $Uri, $Body, [string] $Permission)

    $request = @{ Uri = $Uri; Headers = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" } }
    if ($Body) { $request += @{ Method = 'Post'; ContentType = 'application/json; charset=utf-8'; Body = ConvertTo-Json $Body -Depth 5 } }
    try { Invoke-RestMethod @request } catch {
        if ([int]$_.Exception.Response.StatusCode -notin 401, 403) { throw }
        throw "The build service may not do this. Give it $Permission, see 'Let a pipeline create them' in docs/runbooks/solutions.md. $_"
    }
}

$files = @(Get-ChildItem "$root/pipelines/solutions/*/*.yml" | Where-Object Name -In 'export.yml', 'deploy.yml')

# --- Variable groups -------------------------------------------------------------------------------------------------
$names = $files | ForEach-Object { (Get-Content $_ -Raw | ConvertFrom-Yaml).variables.group } | Where-Object { $_ -clike 'otap-*' } | Sort-Object -Unique
$existing = (Invoke-AzureDevOps "$project/_apis/distributedtask/variablegroups?api-version=7.1" -Permission 'the role Reader in the Library').value.name
foreach ($name in $names | Where-Object { $_ -notin $existing }) {
    $connection = $name -replace '^otap-', 'sc-'
    $group = @{
        name                           = $name
        type                           = 'Vsts'
        description                    = 'The names of the service connections for the solutions of this OTAP line'
        variables                      = @{ serviceConnection = @{ value = $connection }; prodServiceConnection = @{ value = "$connection-prod" } }
        variableGroupProjectReferences = @(@{ name = $name; projectReference = @{ id = $env:SYSTEM_TEAMPROJECTID; name = $env:SYSTEM_TEAMPROJECT } })
    }
    try { $null = Invoke-AzureDevOps "$organization/_apis/distributedtask/variablegroups?api-version=7.1" $group 'the role Creator in the Library' } catch {
        # Somebody with the role Creator does not always see the groups of others.
        if ("$_" -notlike '*already exists*') { throw }
        Write-Host "The variable group $name is there already."
        continue
    }
    Write-Host "Created the variable group $name with the service connections $connection and $connection-prod. Change them in the Library if yours have other names."
}

# --- Pipelines -------------------------------------------------------------------------------------------------------
# Compares the files and not the names, because a pipeline can have any name.
$search = "repositoryId=$env:BUILD_REPOSITORY_ID&repositoryType=TfsGit&includeAllProperties=true&api-version=7.1"
$used = @((Invoke-AzureDevOps "$project/_apis/build/definitions?$search" -Permission 'View build pipeline').value.process.yamlFilename | ForEach-Object { "$_".TrimStart('/') })
foreach ($file in $files) {
    $path = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
    if ($path -in $used) { continue }
    $pipeline = @{
        name          = "$($file.Directory.Name) $($file.BaseName)"
        folder        = $Folder
        configuration = @{ type = 'yaml'; path = "/$path"; repository = @{ id = $env:BUILD_REPOSITORY_ID; type = 'azureReposGit' } }
    }
    $null = Invoke-AzureDevOps "$project/_apis/pipelines?api-version=7.1" $pipeline "Create build pipeline on the folder $Folder"
    Write-Host "Created the pipeline $($pipeline.name) in $Folder, from $path."
}
Write-Host 'Azure DevOps has everything that pipelines/solutions/ needs, except the service connections and the permission to use them.'
