param(
    [string]$SourceRepo = 'https://github.com/zabotinegor/CopilotTools.git',
    [string]$SourceRef = 'main',
    [string]$TargetRoot = (Get-Location).Path,
    [string[]]$Scope = @(),
    [string[]]$PreservePattern = @('agent-sync', '.github/scripts/sync-agent-assets.ps1', 'asset-lock.json'),
    [string[]]$ExcludeGitignorePattern = @('agent-sync', '.github/scripts/sync-agent-assets.ps1', '.github/hooks/', '.githooks/', 'protect-agent-git-command', '.copilottools/config.json'),
    [string[]]$MergeJsonPaths = @(),
    [switch]$DryRun,
    [switch]$AllowRootMdSync,
    # Required only when the consumer defines a profile. Obtain independently
    # from the trusted caller, not from either config or checkout remote.
    [string]$ExpectedRepository
)

$ErrorActionPreference = 'Stop'
$ExcludeSyncPathPattern = @()
if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw "sync-agent-assets.ps1 requires PowerShell 7+ (pwsh); it uses APIs missing from Windows PowerShell $($PSVersionTable.PSVersion). Re-run with: pwsh -NoProfile -File .github/scripts/sync-agent-assets.ps1"
}
# An older Agent Sync installs this entrypoint into trusted-runtime without its modules. Hand over
# to the complete copy in the source repository, the same trust root every sync applies from.
if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'lib/agent-sync') -PathType Container)) {
    $handoverRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('agenttools-handover-' + [guid]::NewGuid().ToString('N'))
    $handoverPassed = $false
    try {
        git clone --quiet --depth 1 --branch $SourceRef $SourceRepo $handoverRoot
        if ($LASTEXITCODE -ne 0) { throw "Agent Sync modules are missing and $SourceRepo@$SourceRef could not be cloned." }
        & (Join-Path $handoverRoot '.github/scripts/sync-agent-assets.ps1') @PSBoundParameters
        $handoverPassed = $?
    }
    finally { if (Test-Path -LiteralPath $handoverRoot) { Remove-Item -LiteralPath $handoverRoot -Recurse -Force } }
    if ($handoverPassed) { exit 0 }
    exit 1
}
. (Join-Path $PSScriptRoot 'runtime-layer-hash.ps1')
. (Join-Path $PSScriptRoot 'runtime-distribution-lib.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/sync-io.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/managed-sections.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/managed-gitignore.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/json-merge.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/sync-scope.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/repository-assets.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/trusted-hooks.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/apply-files.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/apply-runtime.ps1')
. (Join-Path $PSScriptRoot 'lib/agent-sync/verify-sync.ps1')

# runtime-distribution-lib.ps1 enables strict mode at dot-source time; this entrypoint is
# written for non-strict property access, so restore it for the caller scope.
Set-StrictMode -Off

# Every helper this entrypoint dot-sources is needed to run it at all, so it must stay
# trackable in client repos (a fresh clone cannot obtain it by syncing). Derive the list
# from this script's own dot-source statements and exempt it from the managed .gitignore block.
$bootstrapHelpers = @([regex]::Matches((Get-Content -LiteralPath $PSCommandPath -Raw), '(?m)^\.\s+\(Join-Path \$PSScriptRoot ''([^'']+\.ps1)''\)') | ForEach-Object { $_.Groups[1].Value })
# Tracked merge hook is a pre-sync branch guard. Keep its complete runtime
# dependency closure trackable too, so a fresh checkout can enforce the gate.
$mergeGuardBootstrap = @(
    '.github/scripts/guard-pr-merge-ci-gate.ps1',
    '.github/scripts/assert-ci-gate.ps1',
    '.github/scripts/assert-review-certificate.ps1',
    '.github/scripts/review-carry-chain.ps1',
    '.github/scripts/gh-invoke-lib.ps1',
    '.github/scripts/github-utf8-api.ps1',
    # The guard routes enforced merges to the locked executor; keep it and its thread reader trackable too.
    '.github/scripts/merge-pr-locked.ps1',
    '.github/scripts/get-pr-review-threads.ps1',
    '.github/scripts/lib/merge-guard/',
    '.github/scripts/lib/merge-lock/'
)
# .github/hooks/ is trackable, so every script a tracked hook runs must be trackable too: a fresh checkout would
# otherwise carry an active hook whose executable is missing (it is only obtainable by syncing).
$hookBootstrap = @(
    '.github/scripts/guard-pr-description.ps1',
    '.github/scripts/lint-pr-description.ps1'
)
$ExcludeGitignorePattern = @($ExcludeGitignorePattern) + $bootstrapHelpers + $mergeGuardBootstrap + $hookBootstrap

$targetRootResolved = (Resolve-Path -LiteralPath $TargetRoot).Path
if (Test-Path -LiteralPath (Join-Path $targetRootResolved '.agenttools-source')) {
    throw "Target contains source-only marker '.agenttools-source'. Remove it before syncing client-repository guards."
}

$targetBranch = ''
$targetIsGitWorktree = $false
$previousEap = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    $targetIsGitWorktree = ((git -C $targetRootResolved rev-parse --is-inside-work-tree 2>$null) | Out-String).Trim() -eq 'true'
    if ($targetIsGitWorktree) {
        $targetBranch = ((git -C $targetRootResolved branch --show-current 2>$null) | Out-String).Trim()
    }
}
finally {
    $ErrorActionPreference = $previousEap
}

if (-not $DryRun) {
    if (-not $targetIsGitWorktree) {
        throw 'Target must be a Git worktree before applying synchronized agent assets.'
    }
    if ([string]::IsNullOrWhiteSpace($targetBranch)) {
        throw 'Target must have a checked-out branch before applying synchronized agent assets.'
    }
    # No branch-protection gate here on purpose: sync only writes gitignored
    # working-tree files and never commits, stages, or pushes (see agent-sync
    # SKILL.md), so it must apply on whatever branch is currently checked out
    # -- including main/dev -- rather than forcing a branch switch or creation.
}

$normalizedMergeJsonPaths = @(
    $MergeJsonPaths |
        ForEach-Object { $_ -split ',' } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { Convert-ToRepoRelativePath -Path $_.Trim() } |
        Select-Object -Unique
)
$normalizedScope = @(
    $Scope |
        ForEach-Object { $_ -split ',' } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { Convert-ToRepoRelativePath -Path $_.Trim() }
)
$protectedRootMdPaths = @(
    'AGENTS.md',
    'README.md',
    'AGENTS.local.md',
    'README.local.md'
)

$requestedProtectedRootMd = @(
    $normalizedScope |
        Where-Object {
            $scopePath = $_
            @($protectedRootMdPaths | Where-Object { $_ -ieq $scopePath }).Count -gt 0
        }
)

if ($requestedProtectedRootMd.Count -gt 0 -and -not $AllowRootMdSync) {
    $blocked = ($requestedProtectedRootMd | Sort-Object -Unique) -join ', '
    throw "Sync scope contains protected root markdown path(s): $blocked. Root markdown sync is blocked by default. Re-run with -AllowRootMdSync only when explicitly approved."
}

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
        (Get-ProductProfileJson (Get-Content -LiteralPath $sourceConfig -Raw -Encoding UTF8))) {
        throw 'product_profile: must not be distributed from the tooling repository.'
    }
    $targetConfig = Join-Path $targetRootResolved '.copilottools/config.json'
    if (Test-Path -LiteralPath $targetConfig -PathType Leaf) {
        $configJson = Get-Content -LiteralPath $targetConfig -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($configJson)) {
            $profileJson = Get-ProductProfileJson $configJson
            if ($profileJson) {
                $schema = Join-Path $tempRoot '.github/schemas/product-profile.schema.json'
                $null = Resolve-BoundProductProfile -ProfileJson $profileJson -ExpectedRepository $ExpectedRepository -SchemaPath $schema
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

    . Copy-ChangedSourceFiles

    . Remove-StaleTargetFiles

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
        -BlockedPatterns @($distribution.config.blockedBroadGitignorePatterns)

    $transientGitignoreEntryCount = Set-TransientCopilotArtifactGitignoreEntries -Root $targetRootResolved -AdditionalEntries @($distribution.transientIgnorePaths)

    . Remove-IgnoredFilesFromIndex

    $gitHooksConfiguration = $null
    # A file-scoped sync can update a hook or its trusted runtime dependencies.
    # Keep the installed immutable copy synchronized whenever ANY source it
    # contains intersects the requested scope (not only the .githooks folder).
    $trustedSourcePaths = @(
        '.githooks',
        '.github/scripts/sync-agent-assets.ps1',
        '.github/scripts/runtime-layer-hash.ps1',
        '.github/scripts/runtime-distribution-lib.ps1',
        '.github/scripts/lib/agent-sync'
    )
    if (Test-ScopeIntersectsPaths -Scope $normalizedScope -Paths $trustedSourcePaths) {
        $gitHooksConfiguration = Set-RepositoryGitHooksPath -Root $targetRootResolved -SourceRoot $tempRoot -DryRun:$DryRun
    }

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
        $repositoryOwnedPaths.Count -gt 0 -and $gitHooksConfiguration.hooksPath) {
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
