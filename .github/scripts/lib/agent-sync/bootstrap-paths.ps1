# Fixed path lists of the Agent Sync entrypoint (moved out of sync-agent-assets.ps1, content unchanged).
# Dot-sourced by the entrypoint; the variables belong to its script scope.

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

$protectedRootMdPaths = @(
    'AGENTS.md',
    'README.md',
    'AGENTS.local.md',
    'README.local.md'
)

$trustedSourcePaths = @(
    '.githooks',
    '.github/scripts/sync-agent-assets.ps1',
    '.github/scripts/runtime-layer-hash.ps1',
    '.github/scripts/runtime-distribution-lib.ps1',
    '.github/scripts/lib/agent-sync'
)
