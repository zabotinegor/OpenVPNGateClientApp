<#
.SYNOPSIS
    Rules for commands that create, move or delete local branch refs without hooks.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Test-SymbolicRefWrite {
    # symbolic-ref is read-only with a single ref argument, but its write
    # form can replace refs/heads/main with a symbolic reference even from a
    # feature checkout. Only statically known read-only query forms are safe;
    # deletion and multi-argument forms fail closed regardless of checkout.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'symbolic-ref') {
        $symbolicArgs = $text.Substring($gitInvocation.Length).Trim()
        if ($symbolicArgs -notmatch '^(?:(?:-q|--quiet|--short)\s+)*(?:HEAD|refs/heads/[A-Za-z0-9._/-]+)$') {
            $reason = 'Writing, deleting or opaque symbolic-ref arguments are forbidden.'
        }
    }

    # filter-branch can rewrite named protected refs or all branches even when
    # the current checkout is a feature branch; arbitrary revision expressions
    # and filter shell snippets cannot be safely analyzed by this lexical hook.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'filter-branch') {
        $reason = 'Git filter-branch history rewriting is forbidden in client repositories.'
    }
}

function Test-FetchRefWrite {
    # Pull performs a fetch phase before merging/rebasing. Its explicit refspecs
    # and configured remote mappings can write local protected heads, even when
    # the calling checkout is an unprotected feature branch.
    if (-not $reason -and ($gitVerbForFetch -in @('fetch', 'pull') -or $isRemoteUpdate)) {
        if ($fetchArgs -match '(?i)(?:^|\s)--(?:stdin|update-head-ok)(?=\s|$)' -or
            $fetchArgs -match '(?i)(?:^|\s)--refmap(?:=|\s|$)' -or
            $fetchArgs -match '(?i):refs/heads/' -or
            $fetchArgs -match "(?i):(?:refs/heads/)?$protectedPattern(?=\s|$|[\x22\x27])" -or
            $text -match '(?i)(?:^|\s)-c\s+[\x22\x27]?remote\.[^=\s]+\.fetch=') {
            $reason = 'Fetch into local/protected branch refs or opaque fetch mapping is forbidden.'
        }
        else {
            # A plain "git fetch origin" still consumes remote.origin.fetch.
            # Reject a configured mapping into any local refs/heads/*, including
            # wildcard destinations that may later include protected names.
            $priorFetchEap = $ErrorActionPreference
            $fetchConfigLines = @()
            $fetchConfigExit = 1
            try {
                $ErrorActionPreference = 'Continue'
                $fetchConfigLines = @(git -C $evalPath config --get-regexp '^remote\..*\.fetch$' 2>$null)
                $fetchConfigExit = $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $priorFetchEap }
            if ($fetchConfigExit -notin @(0, 1) -or
                @($fetchConfigLines | Where-Object { $_ -match '(?i):refs/heads/' }).Count -gt 0) {
                $reason = 'Configured fetch may write local branch refs.'
            }
        }
    }
}

function Test-WorktreeBranchWrite {
    # worktree add -B forcibly resets an existing branch ref, even when that
    # branch is not checked out by any worktree. -b creates a named branch.
    # Check their named target independently of the current effective branch.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'worktree') {
        $worktreeArgs = $text.Substring($gitInvocation.Length).Trim()
        if ($worktreeArgs -match '(?i)^add(?:\s|$)') {
            # With no branch flag or explicit commit-ish, worktree add <path>
            # creates a local branch from the path basename. Classify that
            # implicit write here, not only explicit -b/-B mutations.
            if ($worktreeArgs -notmatch '(?i)(?:^|\s)-[bB](?=\s|[A-Za-z0-9._/-]|$)' -and
                $worktreeArgs -notmatch '(?i)(?:^|\s)(?:--detach|-d)(?=\s|$)') {
                $worktreeTokens = @(($worktreeArgs -replace '(?i)^add\s*', '') -split '\s+' | Where-Object { $_ })
                if ($worktreeTokens.Count -eq 1 -and $worktreeTokens[0] -match '^[A-Za-z0-9._/\\:-]+$') {
                    $impliedBranch = @($worktreeTokens[0] -split '[/\\]')[-1].ToLowerInvariant()
                    if ($protected -contains $impliedBranch) {
                        $reason = 'Implicit worktree branch creation targets a protected ref.'
                    }
                }
                elseif ($worktreeTokens.Count -ne 2 -or
                        $worktreeTokens[0] -notmatch '^[A-Za-z0-9._/\\:-]+$' -or
                        $worktreeTokens[1] -notmatch '^[A-Za-z0-9._/\\:-]+$') {
                    $reason = 'Opaque worktree branch creation is forbidden.'
                }
            }
            $branchOption = [regex]::Match($worktreeArgs, '(?i)(?:^|\s)-[bB]\s*(?<branch>[A-Za-z0-9._/-]+)(?=\s|$)')
            if ($worktreeArgs -match '(?i)(?:^|\s)-[bB](?=\s|[A-Za-z0-9._/-]|$)') {
                if (-not $branchOption.Success) {
                    $reason = 'Ambiguous worktree branch creation/replacement is forbidden.'
                }
                elseif ($protected -contains $branchOption.Groups['branch'].Value.ToLowerInvariant()) {
                    $reason = 'Creating or replacing a protected branch through worktree add is forbidden.'
                }
            }
        }
    }
}

function Test-StashBranchWrite {
    # 'git stash branch <name>' creates a branch at the stashed base commit.
    # The ref is written without commit/push hooks and must obey the same
    # protected branch policy as ordinary git branch/worktree creation.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'stash') {
        $stashArgs = $text.Substring($gitInvocation.Length).Trim()
        if ($stashArgs -match '(?i)^branch(?:\s|$)') {
            if ($stashArgs -notmatch '^(?i:branch)\s+(?<target>[A-Za-z0-9._/-]+)(?:\s+(?<stash>[A-Za-z0-9._/@{}-]+))?$') {
                $reason = 'Opaque stash branch creation is forbidden.'
            }
            elseif ($protected -contains ($Matches['target'].ToLowerInvariant() -replace '^refs/heads/', '')) {
                $reason = 'Stash branch creation of a protected ref is forbidden.'
            }
        }
    }
}

function Test-CheckoutBranchCreation {
    # git checkout -B / switch -C can force-create or reset a protected branch
    # even when the currently checked-out branch is an unprotected feature.
    if (-not $reason -and
        $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -in @('checkout', 'switch')) {
        $changeArgs = $text.Substring($gitInvocation.Length).Trim()
        $createFlags = [regex]::Matches(
            $changeArgs,
            '(?i)(?:^|\s)(?:-[bBcC](?=\S|\s|$)|--(?:force-create|create)(?==|\s|$))'
        )
        $createTargets = [regex]::Matches(
            $changeArgs,
            '(?i)(?:^|\s)(?:-[bBcC]\s*|--(?:force-create|create)(?:=|\s+))(?<branch>[A-Za-z0-9._/-]+)(?=\s|$)'
        )
        if ($createFlags.Count -gt 0 -and $createTargets.Count -ne $createFlags.Count) {
            $reason = 'Ambiguous branch-creation arguments to checkout/switch are forbidden.'
        }
        elseif (@($createTargets | Where-Object {
            $target = $_.Groups['branch'].Value.ToLowerInvariant() -replace '^refs/heads/', ''
            $protected -contains $target
        }).Count -gt 0) {
            $reason = 'Creating or replacing a protected branch through checkout/switch is forbidden.'
        }
    }
}

function Test-UpdateRefWrite {
    # update-ref can mutate the symbolic HEAD of a protected branch without
    # spelling refs/heads/main. --stdin can send arbitrarily many hidden ref
    # updates; --no-deref changes symbolic-ref semantics. Reject both globally.
    # Accept only statically identifiable single-ref writes on feature branches.
    if (-not $reason -and $text -match "(?i)$gitPrefixPattern\s+update-ref(?:\s|$)") {
        $refMatch = [regex]::Match($text, "(?i)$gitPrefixPattern\s+update-ref\b")
        $refArgs = $text.Substring($refMatch.Index + $refMatch.Length).Trim()
        if ($refArgs -match '(?i)(?:^|\s)--(?:stdin|no-deref)(?:\s|$)') {
            $reason = 'Opaque update-ref stdin or no-deref mode is forbidden.'
        }
        elseif ($refArgs -match "(?i)(?:^|\s)refs/heads/$protectedPattern(?=\s|$)") {
            $reason = 'Direct protected branch ref mutation is forbidden.'
        }
        elseif ($refArgs -match '(?i)^(?:-d|--delete)\s+HEAD(?:\s|$)' -and $protected -contains $eff) {
            $reason = "Deleting symbolic HEAD on protected branch '$eff' is forbidden."
        }
        elseif ($refArgs -match '(?i)^HEAD(?:\s|$)' -and $protected -contains $eff) {
            $reason = "Updating symbolic HEAD on protected branch '$eff' is forbidden."
        }
        elseif ($refArgs -notmatch '^(?:HEAD|refs/heads/[A-Za-z0-9._/-]+)\s+[^\s;&|]+(?:\s+[^\s;&|]+)?$') {
            $reason = 'Unmodeled update-ref target or arguments are forbidden.'
        }
    }
}

function Test-BranchMutation {
    # git branch -D is --delete --force; -d and --delete also remove a
    # protected ref without running Git hooks. -m/-M/-c/-C can rename/copy
    # over a protected name, or rename the currently checked-out protected
    # branch without spelling its name. Inspect all mutation arguments, not
    # only the first positional token or the current checkout's branch.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'branch') {
        $branchArgs = $text.Substring($gitInvocation.Length).Trim()
        $branchMutates = $branchArgs -match '(?i)(?:^|\s)(?:-[a-z]*[dDmMcCf][a-z]*|--(?:delete|move|copy|force))(?:\s|$)'
        $branchNamesProtected = $branchArgs -match "(?i)(?:^|\s)[\x22\x27]?(?:refs/heads/)?$protectedPattern[\x22\x27]?(?=\s|$)"
        $renamesCurrentProtected = ($protected -contains $eff -and
            $branchArgs -match '(?i)(?:^|\s)(?:-[a-z]*[mMcC][a-z]*|--(?:move|copy))(?:\s|$)')
        if ($branchMutates -and ($branchNamesProtected -or $renamesCurrentProtected)) {
            $reason = 'Deleting, renaming, copying or force-moving a protected branch is forbidden.'
        }
        # A plain "git branch main feature/next" creates refs/heads/main when
        # absent, without -f/-m/-d and without invoking commit/push hooks.
        # Explicit read-only branch listings may name a protected branch.
        # Track/reflog/recurse options are creation-capable, not read-only.
        $branchReadOnly = $branchArgs -match '(?i)(?:^|\s)(?:--list|--show-current|--all|--remotes|--contains|--no-contains|--merged|--no-merged|--points-at|--sort|--format|--column|--verbose|-a|-r|-v+)(?=\s|=|$)'
        $branchCreationOption = $branchArgs -match '(?i)(?:^|\s)(?:--track|--no-track|--recurse-submodules|--create-reflog|-t|-l)(?=\s|=|$)'
        if (-not $reason -and $branchNamesProtected -and
            ($branchCreationOption -or -not $branchReadOnly)) {
            $reason = 'Creating a protected local branch is forbidden.'
        }
    }
}
