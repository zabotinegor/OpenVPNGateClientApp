<#
.SYNOPSIS
    Resolves the target worktree and the requested sync scope before anything is fetched.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point. The phases are invoked with '. Resolve-Name', so they run in the
    caller's scope and read and set that script's variables.
#>

function Resolve-SyncTarget {
    # Sets $targetRootResolved, $targetBranch, $targetIsGitWorktree and $profileEnrolled; refuses a source-only marker and, on a
    # real apply, a target that is not a Git worktree with a checked-out branch.
    $targetRootResolved = (Resolve-Path -LiteralPath $TargetRoot).Path
    if (Test-Path -LiteralPath (Join-Path $targetRootResolved '.agenttools-source')) {
        throw "Target contains source-only marker '.agenttools-source'. Remove it before syncing client-repository guards."
    }

    $targetBranch = ''
    $targetIsGitWorktree = $false
    $profileEnrolled = $false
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
        # No branch-protection gate here on purpose: sync writes synchronized
        # working-tree files, stages only the removal of synced files that are now
        # ignored, and never commits or pushes (see agent-sync SKILL.md), so it must
        # apply on whatever branch is currently checked out -- including main/dev --
        # rather than forcing a branch switch or creation.
    }
}

function Resolve-RequestedScope {
    # Sets $normalizedMergeJsonPaths, $normalizedScope and $requestedProtectedRootMd; refuses a protected root markdown path unless
    # -AllowRootMdSync was passed.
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
}
