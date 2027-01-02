#Requires -Version 7.6
<#
.SYNOPSIS
    Keeps the Terraform state on a separate branch of the client's repository. Runs before and after Invoke-Terraform.ps1.
.DESCRIPTION
    The branch holds terraform.tfstate and, while a run changes the tenant, locked-by.txt. Each change is a new commit, so
    older versions of the state stay available. Git refuses a commit that is not based on the latest one, so two runs cannot
    overwrite each other. The checkout itself is not touched.

    Get   Copies the latest state to StatePath. Waits while another run has the lock.
    Lock  Does the same, and then takes the lock. Sets the variable stateIsLocked, so that the pipeline only saves after that.
    Save  Stores StatePath on the branch and releases the lock. Also needed after an error, because Terraform may have created
          part of the plan.

    A run that stops before Save leaves the lock behind on purpose, because the stored state then misses what that run did.
.PARAMETER RepositoryRoot
    Checkout of the client's repository, with persistCredentials.
.PARAMETER EvidenceDirectory
    Only for Save. Gets the state when it cannot be saved on the branch.
.PARAMETER TimeoutSeconds
    How long to keep trying when the state is locked or a push fails.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Get', 'Lock', 'Save')] [string] $Action,
    [Parameter(Mandatory)] [string] $RepositoryRoot,
    [Parameter(Mandatory)] [string] $StatePath,
    [string] $EvidenceDirectory,
    [int] $TimeoutSeconds = 300
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$branch = 'terraform-state'
$stateFile = 'terraform.tfstate'
$lockFile = 'locked-by.txt'
# The commit that the local copy of the state comes from
$base = 'refs/governance-as-code/state'
$run = "run $env:BUILD_BUILDNUMBER, $env:SYSTEM_COLLECTIONURI$env:SYSTEM_TEAMPROJECTID/_build/results?buildId=$env:BUILD_BUILDID"

function Get-Blob {
    param([string] $Name)

    if (git -C $RepositoryRoot for-each-ref $base) { git -C $RepositoryRoot ls-tree --format='%(objectname)' $base $Name }
}

function Push-Commit {
    param([string] $Message, [System.Collections.IDictionary] $Blob)

    $tree = @($Blob.Keys | Where-Object { $Blob[$_] } | ForEach-Object { "100644 blob $($Blob[$_])`t$_" }) | git -C $RepositoryRoot mktree
    $parent = git -C $RepositoryRoot for-each-ref '--format=%(objectname)' $base | ForEach-Object { '-p', $_ }
    $commit = git -C $RepositoryRoot -c user.name='platform-provision pipeline' -c user.email='pipeline@localhost' commit-tree $tree @parent -m $Message

    $PSNativeCommandUseErrorActionPreference = $false
    git -C $RepositoryRoot push --quiet origin "${commit}:refs/heads/$branch" | Out-Host
    $pushed = $LASTEXITCODE -eq 0
    if ($pushed) { git -C $RepositoryRoot update-ref $base $commit }
    $pushed
}

$deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
try {
    while ($true) {
        if ($Action -eq 'Save') {
            $state = if (Test-Path $StatePath) { git -C $RepositoryRoot hash-object -w --no-filters (Resolve-Path $StatePath) }
            if (Push-Commit "Save the state of $run" @{ $stateFile = $state }) { return }
            $problem = "The new state could not be saved on the branch $branch."
        } else {
            # No answer means that the branch does not exist yet. A failed connection stops the script here, so it never looks like a
            # first run in which Terraform would create everything again.
            if (git -C $RepositoryRoot ls-remote origin "refs/heads/$branch") {
                git -C $RepositoryRoot fetch --quiet --no-tags origin "+refs/heads/${branch}:$base"
            }
            $lock = Get-Blob $lockFile
            if ($lock) {
                $problem = "The state is locked by $(git -C $RepositoryRoot cat-file blob $lock). If that run is still busy, try again later. " +
                'If it stopped halfway, see "Repair the state" in docs/runbooks/state.md.'
            } else {
                $state = Get-Blob $stateFile
                if ($state) { git -C $RepositoryRoot cat-file blob $state > $StatePath }
                if ($Action -eq 'Get') { return }
                if (Push-Commit "Lock the state for $run" @{ $stateFile = $state; $lockFile = $run | git -C $RepositoryRoot hash-object -w --stdin }) {
                    Write-Host '##vso[task.setvariable variable=stateIsLocked]true'
                    return
                }
                $problem = "The branch $branch could not be changed. The build service needs the permissions Contribute and Create branch on this repository."
            }
        }
        if ([datetime]::UtcNow -ge $deadline) { throw $problem }
        Write-Host "$problem Trying again in 15 seconds."
        Start-Sleep -Seconds 15
    }
} catch {
    if ($Action -ne 'Save' -or -not $EvidenceDirectory) { throw }
    $null = New-Item $EvidenceDirectory -ItemType Directory -Force
    Copy-Item $StatePath $EvidenceDirectory -ErrorAction SilentlyContinue
    throw "$_ It is in the artifact evidence instead. See `"Repair the state`" in docs/runbooks/state.md before you run this again."
}
