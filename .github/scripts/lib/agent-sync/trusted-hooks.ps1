<#
.SYNOPSIS
    Installs the trusted hook copies and their runtime into the shared git metadata directory.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

# Independently supplied at successful install, shared by this clone's linked
# worktrees. Never read the worktree manifest, URL, includes or global config as authority.
function Get-TrustedSyncRepository {
    param([string]$Root)
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $values = @(git -C $Root config --local --no-includes --get-all copilottools.expectedRepository 2>$null)
        $rc = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($rc -eq 1 -and $values.Count -eq 0) { return '' }
    # Two first syncs of linked worktrees can both add the same binding; identical rows are one binding,
    # any differing or invalid row still fails closed.
    $distinct = @($values | Sort-Object -Unique -CaseSensitive)
    if ($rc -ne 0 -or $distinct.Count -ne 1 -or $distinct[0] -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'Trusted repository binding is invalid or ambiguous. Reconcile this clone before syncing.'
    }
    return $distinct[0]
}

function Resolve-TrustedSyncRepository {
    param([string]$Root, [string]$ExpectedRepository)
    $installed = Get-TrustedSyncRepository -Root $Root
    if ($ExpectedRepository -and ($ExpectedRepository -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
        ($installed -and $installed -ine $ExpectedRepository))) {
        throw 'Explicit repository identity conflicts with the trusted binding.'
    }
    if ($ExpectedRepository) { return $ExpectedRepository }
    return $installed
}

function Save-TrustedSyncRepository {
    param([string]$Root, [string]$ExpectedRepository)
    if ($ExpectedRepository -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'Cannot install an invalid repository binding.'
    }
    $installed = Get-TrustedSyncRepository -Root $Root
    if ($installed) {
        if ($installed -ine $ExpectedRepository) { throw 'Trusted repository changed before binding installation.' }
        return
    }
    # Git locks the local config. A concurrent conflicting writer must leave an
    # ambiguous allocation rejected on readback, not silently replace a grant.
    Invoke-ExternalCommand -FilePath 'git' -Arguments @(
        '-C', $Root, 'config', '--local', '--no-includes', '--add', 'copilottools.expectedRepository', $ExpectedRepository
    ) -FailureMessage 'Cannot install trusted repository binding.' | Out-Null
    if ((Get-TrustedSyncRepository -Root $Root) -ine $ExpectedRepository) {
        throw 'Trusted repository binding was not confirmed after installation.'
    }
}

function Set-RepositoryGitHooksPath {
    param([string]$Root, [string]$SourceRoot, [switch]$DryRun)
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # --git-path hooks follows core.hooksPath: a legacy relative value such as
        # .githooks resolves inside the checkout. Use the real shared Git
        # metadata directory instead, including for linked worktrees.
        $gitCommonDir = ((git -C $Root rev-parse --path-format=absolute --git-common-dir 2>$null) | Out-String).Trim()
    } finally { $ErrorActionPreference = $previousEap }
    if (-not $gitCommonDir) {
        return [pscustomobject]@{ changed = $false; status = 'not-a-git-worktree'; hooksPath = $null }
    }
    # Never trust a core.hooksPath derived location or versioned checkout file.
    # All worktrees of this repository share the same stable Git common directory.
    $trusted = Join-Path $gitCommonDir 'copilottools-trusted-hooks'
    $files = [ordered]@{
        'post-checkout' = '.githooks/post-checkout'
        'pre-commit' = '.githooks/pre-commit'
        'pre-push' = '.githooks/pre-push'
        'reference-transaction' = '.githooks/reference-transaction'
        'trusted-runtime/sync-agent-assets.ps1' = '.github/scripts/sync-agent-assets.ps1'
        'trusted-runtime/runtime-layer-hash.ps1' = '.github/scripts/runtime-layer-hash.ps1'
        'trusted-runtime/runtime-distribution-lib.ps1' = '.github/scripts/runtime-distribution-lib.ps1'
    }
    $moduleRoot = Join-Path $SourceRoot '.github/scripts/lib/agent-sync'
    foreach ($module in @(Get-ChildItem -LiteralPath $moduleRoot -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $files["trusted-runtime/lib/agent-sync/$($module.Name)"] = ".github/scripts/lib/agent-sync/$($module.Name)"
    }
    $fileChanged = $false
    foreach ($item in $files.GetEnumerator()) {
        $src = Join-Path $SourceRoot $item.Value
        $dst = Join-Path $trusted $item.Key
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "Missing trusted hook source: $($item.Value)" }
        $different = (-not (Test-Path -LiteralPath $dst -PathType Leaf)) -or
            ((Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash)
        $isExecutableHook = $item.Key -in @('post-checkout', 'pre-commit', 'pre-push', 'reference-transaction')
        $needsExecuteRepair = $false
        if (-not $IsWindows -and $isExecutableHook -and (Test-Path -LiteralPath $dst -PathType Leaf)) {
            # Trusted hook contents and Unix execution permissions are separate
            # invariants. A restored but non-executable hook is silently ignored
            # by Git even when the hashes match, so repair metadata independently.
            # POSIX test -x is available on supported Unix hosts even with
            # PowerShell 7.0/7.2 (.NET Core 3.1/.NET 6). The .NET 7-only
            # File.GetUnixFileMode/UnixFileMode APIs would crash routine sync.
            & test -x $dst
            $testExit = $LASTEXITCODE
            if ($testExit -notin @(0, 1)) {
                throw "Cannot verify trusted hook execution permission: $dst (test exit $testExit)"
            }
            $needsExecuteRepair = $testExit -eq 1
        }
        if ($different -or $needsExecuteRepair) {
            $fileChanged = $true
            if (-not $DryRun) {
                if ($different) {
                    New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
                    Copy-Item -LiteralPath $src -Destination $dst -Force
                }
                if (-not $IsWindows -and $isExecutableHook) {
                    & chmod +x $dst
                    if ($LASTEXITCODE -ne 0) { throw 'Cannot chmod trusted hook' }
                }
            }
        }
    }
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $current = ((git -C $Root config --local --get core.hooksPath 2>$null) | Out-String).Trim()
    } finally { $ErrorActionPreference = $previousEap }
    $needsConfig = $current -ne $trusted
    if ($needsConfig -and -not $DryRun) {
        Invoke-ExternalCommand -FilePath 'git' -Arguments @('-C', $Root, 'config', '--local', 'core.hooksPath', $trusted) -FailureMessage 'Cannot configure trusted hooks path.' | Out-Null
    }
    $changed = $fileChanged -or $needsConfig
    if ($DryRun -and $changed) { $status = 'would-configure' }
    elseif ($changed) { $status = 'configured' }
    else { $status = 'already-configured' }
    return [pscustomobject]@{ changed = $changed; status = $status; hooksPath = $trusted }
}
