param(
    [string]$SourceRepo = 'https://github.com/zabotinegor/CopilotTools.git',
    [string]$SourceRef = 'main',
    [string]$TargetRoot = (Get-Location).Path,
    [string[]]$Scope = @(),
    [string[]]$PreservePattern = @('agent-sync', '.github/scripts/sync-agent-assets.ps1', 'asset-lock.json'),
    [string[]]$ExcludeGitignorePattern = @('agent-sync', '.github/scripts/sync-agent-assets.ps1', '.github/hooks/', '.githooks/', 'protect-agent-git-command', '.copilottools/config.json'),
    [string[]]$MergeJsonPaths = @(),
    [switch]$DryRun,
    [switch]$JsonOnly,
    [switch]$AllowRootMdSync,
    # Required only when the consumer defines a profile. Obtain independently
    # from the trusted caller, not from either config or checkout remote.
    [string]$ExpectedRepository
)

$ErrorActionPreference = 'Stop'
# Machine callers require exactly one JSON document. Route warning/host records
# to stderr by type, not by guessing where JSON starts; keep the real exit code.
if ($JsonOnly) {
    $null = $PSBoundParameters.Remove('JsonOnly')
    & $PSCommandPath @PSBoundParameters 3>&1 6>&1 | ForEach-Object {
        if ($_ -is [Management.Automation.WarningRecord] -or $_ -is [Management.Automation.InformationRecord]) {
            [Console]::Error.WriteLine([string]$_)
        } else { $_ }
    }
    exit $LASTEXITCODE
}
$ExcludeSyncPathPattern = @()
if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw "sync-agent-assets.ps1 requires PowerShell 7+ (pwsh); it uses APIs missing from Windows PowerShell $($PSVersionTable.PSVersion). Re-run with: pwsh -NoProfile -File .github/scripts/sync-agent-assets.ps1"
}
# A git hook hands its own repository to every child through GIT_DIR (and, in other cases, GIT_WORK_TREE, GIT_INDEX_FILE,
# GIT_COMMON_DIR, GIT_PREFIX). This script clones CopilotTools and runs git inside that clone, so an inherited GIT_DIR sent
# those calls to the client worktree and moved its HEAD, index and files. The target is always named by -TargetRoot, and
# git finds its repository from that path, so none of these variables may reach a git call here.
foreach ($repositoryVariable in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_PREFIX', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE', 'GIT_QUARANTINE_PATH') {
    Remove-Item -LiteralPath "Env:$repositoryVariable" -ErrorAction SilentlyContinue
}
# An older Agent Sync installs this entrypoint into trusted-runtime without its modules, and an interrupted install
# leaves only some of them. Every helper this entrypoint dot-sources is required: when any is missing, hand over
# to the complete copy in the source repository, the same trust root every sync applies from.
$requiredHelpers = @([regex]::Matches((Get-Content -LiteralPath $PSCommandPath -Raw), '(?m)^\.\s+\(Join-Path \$PSScriptRoot ''([^'']+\.ps1)''\)') | ForEach-Object { $_.Groups[1].Value })
$missingHelpers = @($requiredHelpers | Where-Object { -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $_) -PathType Leaf) })
if ($requiredHelpers.Count -eq 0 -or $missingHelpers.Count -gt 0) {
    # A copy that was itself handed over to must never hand over again, whatever its declarations look like.
    if ($env:COPILOTTOOLS_AGENT_SYNC_HANDOVER -eq '1') {
        throw "Agent Sync source is incomplete after one handover; missing: $(if ($missingHelpers.Count -gt 0) { $missingHelpers -join ', ' } else { 'no helper modules are declared' })."
    }
    $handoverRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('agenttools-handover-' + [guid]::NewGuid().ToString('N'))
    $handoverPassed = $false
    try {
        git clone --quiet --depth 1 --branch $SourceRef $SourceRepo $handoverRoot
        if ($LASTEXITCODE -ne 0) { throw "Agent Sync modules are missing and $SourceRepo@$SourceRef could not be cloned." }
        # One handover at most: when the fetched copy is itself incomplete, stop here with the missing names
        # instead of letting it clone again.
        $fetchedEntry = Join-Path $handoverRoot '.github/scripts/sync-agent-assets.ps1'
        $fetchedDeclared = if (Test-Path -LiteralPath $fetchedEntry -PathType Leaf) {
            @([regex]::Matches((Get-Content -LiteralPath $fetchedEntry -Raw), '(?m)^\.\s+\(Join-Path \$PSScriptRoot ''([^'']+\.ps1)''\)') | ForEach-Object { $_.Groups[1].Value })
        } else { @() }
        $fetchedMissing = @($fetchedDeclared | Where-Object { -not (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $fetchedEntry) $_) -PathType Leaf) })
        # A fetched entrypoint that declares no helper at all would clone again exactly like an incomplete one.
        if ($fetchedDeclared.Count -eq 0) { throw "Agent Sync source $SourceRepo@$SourceRef is incomplete; its entrypoint declares no helper modules." }
        if ($fetchedMissing.Count -gt 0) { throw "Agent Sync source $SourceRepo@$SourceRef is incomplete; missing: $($fetchedMissing -join ', ')." }
        $env:COPILOTTOOLS_AGENT_SYNC_HANDOVER = '1'
        & $fetchedEntry @PSBoundParameters
        $handoverPassed = $?
    }
    finally {
        Remove-Item Env:COPILOTTOOLS_AGENT_SYNC_HANDOVER -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $handoverRoot) { Remove-Item -LiteralPath $handoverRoot -Recurse -Force }
    }
    if ($handoverPassed) { exit 0 }
    exit 1
}
. (Join-Path $PSScriptRoot 'runtime-layer-hash.ps1')
. (Join-Path $PSScriptRoot 'runtime-distribution-lib.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/sync-io.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/managed-sections.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/managed-gitignore.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/product-profile.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/json-merge.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/sync-scope.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/repository-assets.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/trusted-hooks.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/apply-files.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/apply-runtime.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/verify-sync.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/bootstrap-paths.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/sync-target.ps1')

# runtime-distribution-lib.ps1 enables strict mode at dot-source time; this entrypoint is
# written for non-strict property access, so restore it for the caller scope.
Set-StrictMode -Off

# Every helper this entrypoint dot-sources is needed to run it at all, so it must stay
# trackable in client repos (a fresh clone cannot obtain it by syncing). Derive the list
# from this script's own dot-source statements and exempt it from the managed .gitignore block.
$bootstrapHelpers = $requiredHelpers
$ExcludeGitignorePattern = @($ExcludeGitignorePattern) + $bootstrapHelpers + $mergeGuardBootstrap + $hookBootstrap

. Resolve-SyncTarget

. Resolve-RequestedScope

$remoteRef = "refs/heads/$SourceRef"
$lsRemote = Invoke-ExternalCommand -FilePath 'git' -Arguments @('ls-remote', $SourceRepo, $remoteRef) -FailureMessage "Unable to resolve $SourceRepo $remoteRef."
if (-not $lsRemote) {
    throw "Unable to resolve $SourceRepo $remoteRef"
}

$sourceCommit = ($lsRemote -split "\s+")[0]
if (-not $sourceCommit -or $sourceCommit.Length -lt 40) {
    throw "Unable to parse source commit from git ls-remote output."
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("agenttools-sync-" + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot | Out-Null

try {
    Invoke-ExternalCommand -FilePath 'git' -Arguments @('clone', '--quiet', '--no-checkout', '--depth', '1', '--branch', $SourceRef, $SourceRepo, $tempRoot) -FailureMessage 'git clone failed.' | Out-Null
    Invoke-ExternalCommand -FilePath 'git' -Arguments @('-C', $tempRoot, 'checkout', '--quiet', $sourceCommit) -FailureMessage 'git checkout failed.' | Out-Null

    $distribution = Get-CopilotToolsDistribution -Root $tempRoot
    # A scoped sync verifies only the requested files. It must not advance the
    # global runtime-layer attestation: unsynchronized assets may still be stale
    # even if the scoped verification passes.
    $isFullManifestSync = ($normalizedScope.Count -eq 0)
    if ($isFullManifestSync) { $normalizedScope = @($distribution.allAssets) }
    # Manifest config adapters own their declared formats (including TOML).
    # They must not fall into the generic JSON merge/verification pipeline,
    # even when a runtime also advertises that path as mergeable JSON.
    $adapterOwnedPaths = @($distribution.configMerges | ForEach-Object { Convert-ToRepoRelativePath -Path ([string]$_.path) })
    $normalizedMergeJsonPaths = @(
        @($normalizedMergeJsonPaths) + @($distribution.mergeJsonPaths) |
            Where-Object { $_ -notin $adapterOwnedPaths } |
            Select-Object -Unique
    )
    $ExcludeSyncPathPattern = @($distribution.excludeSyncPathPatterns)

    $requestedProtectedRootMd = @(
        $normalizedScope |
            Where-Object {
                $scopePath = $_
                @($protectedRootMdPaths | Where-Object { $_ -ieq $scopePath }).Count -gt 0
            }
    )
    if ($requestedProtectedRootMd.Count -gt 0 -and -not $AllowRootMdSync) {
        $blocked = ($requestedProtectedRootMd | Sort-Object -Unique) -join ', '
        throw "Resolved sync scope contains protected root markdown path(s): $blocked. Re-run with -AllowRootMdSync only when explicitly approved."
    }

    # Validate product admission before creating, deleting or reformatting
    # any consumer file, including Git hook configuration and asset locks.
    $sourceConfig = Join-Path $tempRoot '.copilottools/config.json'
    if ((Test-Path -LiteralPath $sourceConfig -PathType Leaf) -and
        (Get-ProductProfileJson (Get-Content -LiteralPath $sourceConfig -Raw -Encoding UTF8) -DisplayName '.copilottools/config.json (source)')) {
        throw 'product_profile: must not be distributed from the tooling repository.'
    }
    $targetConfig = Join-Path $targetRootResolved '.copilottools/config.json'
    if (Test-Path -LiteralPath $targetConfig -PathType Leaf) {
        $configJson = Get-Content -LiteralPath $targetConfig -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($configJson)) {
            $profileJson = Get-ProductProfileJson $configJson -DisplayName '.copilottools/config.json'
            if ($profileJson) {
                $schema = Join-Path $tempRoot '.github/schemas/product-profile.schema.json'
                # Without an explicit identity (the post-checkout hook passes none) the profile is bound to the trusted
                # binding of this clone, resolved first; an explicit identity must still agree with it.
                $profileRepository = $ExpectedRepository
                if ($targetIsGitWorktree) { $profileRepository = Resolve-TrustedSyncRepository -Root $targetRootResolved -ExpectedRepository $ExpectedRepository }
                $null = Resolve-BoundProductProfile -ProfileJson $profileJson -ExpectedRepository $profileRepository -SchemaPath $schema
                $profileEnrolled = [bool]$ExpectedRepository
            }
        }
    }

    $ownershipRepository = $ExpectedRepository
    if ($targetIsGitWorktree -and (Test-Path -LiteralPath (Join-Path $targetRootResolved '.github/repository-assets.json'))) {
        $ownershipRepository = Resolve-TrustedSyncRepository -Root $targetRootResolved -ExpectedRepository $ExpectedRepository
    }
    $repositoryOwnedPaths = @(Get-RepositoryOwnedAssets -TargetRoot $targetRootResolved -SourceRoot $tempRoot -Distribution $distribution -ExpectedRepository $ownershipRepository)
    $sourceFiles = Get-RelativeFileMap -Root $tempRoot -ScopePaths $normalizedScope -ExcludePattern $ExcludeSyncPathPattern
    $targetFiles = Get-RelativeFileMap -Root $targetRootResolved -ScopePaths $normalizedScope
    foreach ($ownedPath in $repositoryOwnedPaths) {
        if ($ownedPath -in $normalizedMergeJsonPaths) { throw 'Repository-owned asset cannot be a synchronized merge target.' }
        [void]$sourceFiles.Remove($ownedPath)
        [void]$targetFiles.Remove($ownedPath)
    }

    if ($sourceFiles.Count -eq 0) {
        throw 'Source scope resolved to zero files. Aborting to prevent destructive deletions.'
    }

    $added = New-Object System.Collections.Generic.List[string]
    $changed = New-Object System.Collections.Generic.List[string]
    $deleted = New-Object System.Collections.Generic.List[string]
    $newMergeJsonPaths = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)

    . Assert-SynchronizedJsonReadable
    # Both refusals come before the first write.
    Assert-ManagedGitignoreMarkers -Root $targetRootResolved -BlockedPatterns @($distribution.config.blockedBroadGitignorePatterns)
    $indexRemovals = @(Get-SyncIndexRemovals)
    Assert-RetiredFilesRemovable

    $gitHooksConfiguration = $null
    # A file-scoped sync can update a hook or its trusted runtime dependencies.
    # Keep the installed immutable copy synchronized whenever ANY source it
    # contains intersects the requested scope (not only the .githooks folder).
    # The git guard goes in before the first asset is copied: the post-checkout hook stops this script at its deadline,
    # and a run stopped after the copy must never leave assets behind without the guard.
    if (Test-ScopeIntersectsPaths -Scope $normalizedScope -Paths $trustedSourcePaths) {
        $gitHooksConfiguration = Set-RepositoryGitHooksPath -Root $targetRootResolved -SourceRoot $tempRoot -DryRun:$DryRun
    }

    . Copy-ChangedSourceFiles

    . Remove-StaleTargetFiles

    . Remove-RetiredFiles
    . Remove-RetiredLegacyDirectories

    # Inject universal governance section into target AGENTS.md (marker-based; never overwrites)
    $targetAgentsMd = Join-Path $targetRootResolved 'AGENTS.md'
    $sourceAgentsCoreRules = Join-Path $tempRoot '.github/skills/shared/agents-core-rules.md'
    $agentsCoreRulesInjection = $null

    if ($AllowRootMdSync -and (Test-Path -LiteralPath $sourceAgentsCoreRules) -and (Test-Path -LiteralPath $targetAgentsMd)) {
        $agentsCoreRulesInjection = Set-FileSectionByMarkers `
            -TargetPath $targetAgentsMd `
            -SourceSectionPath $sourceAgentsCoreRules `
            -DryRun:$DryRun
        if ($agentsCoreRulesInjection.changed) {
            $changed.Add('AGENTS.md')
        }
    }

    $mergedJsonFiles = New-Object System.Collections.Generic.List[string]
    $removedDeadHooks = New-Object System.Collections.Generic.List[string]
    # Stale-file deletion above has already run on disk for a real apply but is
    # only planned during -DryRun. Hand the planned set to the merge so dead-hook
    # detection sees the same post-deletion world in both modes and the mandatory
    # dry-run JSON is a faithful preview of the apply.
    $pendingDeletions = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($deletedPath in $deleted) { $pendingDeletions.Add($deletedPath) | Out-Null }
    . Merge-SynchronizedJsonFiles

    # Runtime-owned post-sync migrations are declared by manifests.
    $runtimePostSyncResults = [ordered]@{}
    . Invoke-RuntimePostSyncAdapters

    $gitignoreEntryCount = Set-ExactGitignoreEntries `
        -Root $targetRootResolved `
        -RelativePaths @($sourceFiles.Keys) `
        -ExcludePattern $ExcludeGitignorePattern `
        -Scope $(if ($isFullManifestSync) { @() } else { $normalizedScope })

    $transientGitignoreEntryCount = Set-TransientCopilotArtifactGitignoreEntries -Root $targetRootResolved -AdditionalEntries @($distribution.transientIgnorePaths)

    . Remove-IgnoredFilesFromIndex

    # No session-tracking preflight here. Agent Sync is the one workflow exempt
    # from the session-limit stack: it delivers those scripts, it does not
    # depend on them, and running the preflight made a short, idempotent,
    # freely repeatable file sync trigger runtime-specific side effects or
    # block on runtime setup questions that have nothing to do with copying files.
    # Runtime-specific preflight tools are still shipped and run on demand
    # (see .github/skills/session-limit-tracking/SKILL.md) by the agents that
    # actually rely on it.

    $forbiddenArtifacts = Get-ForbiddenCopilotArtifacts -Root $targetRootResolved
    $nestedSdlcStatusFiles = Get-NestedSdlcStatusFiles -Root $targetRootResolved

    $mismatches = New-Object System.Collections.Generic.List[string]
    . Test-SynchronizedFiles

    if (-not $DryRun -and $agentsCoreRulesInjection -ne $null) {
        $check = Set-FileSectionByMarkers `
            -TargetPath $targetAgentsMd `
            -SourceSectionPath $sourceAgentsCoreRules `
            -DryRun
        if ($check.changed) {
            $mismatches.Add('AGENTS.md')
        }
    }

    . Save-AssetLock

    if ($isFullManifestSync -and -not $DryRun -and $mismatches.Count -eq 0 -and $ExpectedRepository -and
        ($repositoryOwnedPaths.Count -gt 0 -or $profileEnrolled) -and $gitHooksConfiguration.hooksPath) {
        Save-TrustedSyncRepository -Root $targetRootResolved -ExpectedRepository $ExpectedRepository
    }

    . Write-SyncReport

    if ($mismatches.Count -gt 0) {
        exit 1
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
exit 0
