<#
.SYNOPSIS
    Rules for rebase and push, which can rewrite protected history.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Test-ProtectedHistoryChange {
    # merge/pull/rebase and sequencer operations can advance a checked-out
    # branch without calling a pre-commit or pre-push hook (fast-forward,
    # --ff-only, rebases and cherry-picks). The protected HEAD must never be
    # modified directly by these commands. Read-only merge-base is unaffected.
    if (-not $reason -and $protected -contains $eff -and
        $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -in
            @('merge', 'pull', 'rebase', 'cherry-pick', 'revert', 'am')) {
        $reason = "History-changing Git operation on protected branch '$eff' is forbidden."
    }
}

function Test-RebaseRewrite {
    # Explicit target branches in rebase can rewrite protected refs from a
    # feature checkout; --update-refs may also rewrite other branches.
    if (-not $reason -and $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'rebase') {
        $rebaseArgs = $text.Substring($gitInvocation.Length).Trim()
        # rebase.updateRefs also enables cross-branch rewriting without the
        # --update-refs CLI flag. Check caller -c options AND effective Git
        # config (local/global/environment). Reject opaque inline values rather
        # than assuming a false setting. config --bool canonicalizes booleans.
        $rebasePrefix = $text.Substring(0, $gitInvocation.Groups['gitVerb'].Index)
        $rebaseInlineSettings = [regex]::Matches(
            $rebasePrefix,
            '(?i)(?:^|\s)-c\s+["'']?rebase\.updateRefs(?:=(?<value>[^\s"''`]+))?["'']?(?=\s|$)'
        )
        foreach ($setting in $rebaseInlineSettings) {
            if ($setting.Groups['value'].Value.ToLowerInvariant() -notin @('false', 'no', 'off', '0')) {
                $reason = 'Rebase rebase.updateRefs override may rewrite protected refs.'
                break
            }
        }
        if (-not $reason) {
            $priorRebaseEap = $ErrorActionPreference
            $configuredUpdateRefs = ''
            $rebaseConfigStatus = 1
            try {
                $ErrorActionPreference = 'Continue'
                $configuredUpdateRefs = ((git -C $evalPath config --bool --get rebase.updateRefs 2>$null) | Out-String).Trim()
                $rebaseConfigStatus = $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $priorRebaseEap }
            if ($rebaseConfigStatus -notin @(0, 1) -or
                ($rebaseConfigStatus -eq 0 -and $configuredUpdateRefs -ne 'false')) {
                $reason = 'Effective rebase.updateRefs configuration is enabled or cannot be verified.'
            }
        }
        if (-not $reason -and $rebaseArgs -match '(?i)(?:^|\s)--update-refs(?:\s|$)') {
            $reason = 'Rebase --update-refs may rewrite protected refs.'
        }
        elseif ($rebaseArgs -match '[;&|]' -or $rebaseArgs -match '[\x22\x27$]') {
            $reason = 'Opaque rebase arguments cannot prove protected ref safety.'
        }
        else {
            $rebaseOperands = [System.Collections.Generic.List[string]]::new()
            $skipNext = $false
            foreach ($arg in ($rebaseArgs -split '\s+')) {
                if (-not $arg) { continue }
                if ($skipNext) { $skipNext = $false; continue }
                if ($arg -in @('--onto', '--exec', '-X', '--strategy-option')) {
                    $skipNext = $true
                    continue
                }
                if ($arg.StartsWith('-')) { continue }
                $rebaseOperands.Add($arg)
            }
            if ($skipNext) {
                $reason = 'Incomplete rebase option is forbidden.'
            }
            elseif ($rebaseOperands.Count -ge 1 -and
                    ($rebaseOperands.Count -ge 2 -or
                     $rebaseArgs -match '(?i)(?:^|\s)--root(?:\s|$)') -and
                    $protected -contains (
                        $rebaseOperands[$rebaseOperands.Count - 1].ToLowerInvariant() -replace '^refs/heads/', ''
                    )) {
                $reason = 'Rebasing an explicit protected branch target is forbidden.'
            }
        }
    }
}

function Test-ProtectedCommit {
    if ($text -match "(?i)(?:^|[;&|]\s*)$gitPrefixPattern\s+commit\b") {
        if ($protected -contains $eff) {
            $reason = "Direct commit on protected branch '$eff' is forbidden."
        }
    }
}

function Test-ProtectedPush {
    if (-not $reason -and $text -match "(?i)$gitPrefixPattern\s+push\b") {
        $pushMatch = [regex]::Match($text, "(?i)(?:^|[;&|]\s*)$gitPrefixPattern\s+push\b")
        # The segment may contain a preceding read-only git command when the
        # shell syntax did not split it cleanly. Once the actual push is found,
        # all ref and option checks must be scoped to that push only; otherwise
        # `git ls-remote --heads origin dev && git push origin feature/x` can be
        # denied because the read-only lookup mentions a protected branch.
        $pushText = if ($pushMatch.Success) { $text.Substring($pushMatch.Index) } else { $text }
        # Scope the force-flag scan to this push's own argument slice, not the
        # whole command line - otherwise an earlier segment's unrelated flag
        # (most notably `git commit -F file.txt`, read-message-from-file) is
        # matched by the case-insensitive -f alternative and produces a false
        # 'force-push forbidden' block on a command that pushes nothing by
        # force at all (e.g. `git commit -q -F msg.txt && git push -q origin
        # br`). Segment splitting already did the coarse scoping; the tail of
        # this segment is this push's own argument list.
        #
        # The long '--force...' forms stay case-insensitive (git recognizes
        # only the canonical lowercase spelling, so there is no colliding flag
        # to protect against, and matching a stray '--FORCE' typo is still the
        # safe/desired outcome). The short '-f' form is matched case-sensitively
        # on its own so it cannot match '-F', which is a different, unrelated
        # git flag on several subcommands (e.g. commit's read-message-from-file).
        $pushArgSeg = if ($pushMatch.Success) { $text.Substring($pushMatch.Index + $pushMatch.Length) } else { '' }
        if (($pushArgSeg -match '(?i)(?:^|\s)--force(?:-with-lease(?:=\S*)?|-if-includes)?(?:\s|$|[;&|])') -or
                ($pushArgSeg -cmatch '(?:^|\s)-f(?:\s|$|[;&|])')) {
            $reason = 'Force-push is forbidden in client repositories.'
        }
        elseif ($pushText -match '(?i)(?:^|\s)(?:--all|--branches|--mirror)(?:\s|$|[;&|])') {
            $reason = 'Bulk push (--all/--branches/--mirror) may update protected refs and is forbidden.'
        }
        else {
            # Release-flow archive exception: permit the two dev-branch mutations that occur in
            # the archive step after a release squash merge (step 5 of release-flow-orchestrator).
            #   1. git push origin --delete dev   (remove old dev after pushing the archive branch)
            #   2. git push [-u] origin dev        (push new dev recreated from merged main)
            # Authorization condition for (1): origin/archive/archive-dev-* exists (archive was pushed).
            # Authorization condition for (2): same + local dev SHA == origin/main SHA.
            $allowReleaseArchivePush = $false
            # Use only explicit remote-target patterns — NOT $eff -eq 'dev'. When the caller
            # is checked out on dev, $eff -eq 'dev' would set $isDevPush for ANY push command
            # (e.g. `git push origin HEAD:main`), letting archive+SHA grant $allowReleaseArchivePush
            # and skip all protected-branch checks.
            $isDevPush   = $pushText -match "(?i)\b(?:origin|upstream)\s+(?:-u\s+)?dev(?![-\w/.])"
            $isDevDelete = $pushText -match "(?i)(?:^|\s)(?:--delete|-d)\s+dev(?![-\w/.])"
            # Guard: if the same command mentions any other protected branch name anywhere
            # (bare token, +token, :token, or refs/heads/ form), the exception does not
            # apply — e.g. `git push origin dev main` or `git push origin --delete dev main`
            # pass extra refspecs positionally, so position-anchored patterns are not enough.
            # False positives only deny the narrow exception (fail-safe: push stays blocked).
            if (($isDevPush -or $isDevDelete) -and
                $pushText -match '(?i)(?:^|[\s+:])(?:refs/heads/)?(?:main|master|develop)(?![-\w/.])') {
                $isDevPush = $false; $isDevDelete = $false
            }
            if ($isDevPush -or $isDevDelete) {
                $previousEap2 = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'Continue'
                    $remotes = (git -C $evalPath branch -r 2>$null) -join "`n"
                    if ($remotes -match 'archive/archive-dev-') {
                        if ($isDevDelete) {
                            $allowReleaseArchivePush = $true
                        } elseif ($isDevPush) {
                            $devSha  = ((git -C $evalPath rev-parse dev        2>$null) | Out-String).Trim()
                            $mainSha = ((git -C $evalPath rev-parse origin/main 2>$null) | Out-String).Trim()
                            if ($devSha -and $mainSha -and $devSha -eq $mainSha) { $allowReleaseArchivePush = $true }
                        }
                    }
                }
                finally { $ErrorActionPreference = $previousEap2 }
            }
            if (-not $allowReleaseArchivePush) {
                if ($protected -contains $eff -and $pushText -notmatch '(?i)\bHEAD:') {
                    $reason = "Direct push from protected branch '$eff' is forbidden."
                }
                elseif (
                    $pushText -match "(?i)\b(?:origin|upstream)\s+$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)\b(?:origin|upstream)\s+\+$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)\b[a-zA-Z0-9_/\-]+:(?:refs/heads/)?$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)(?:^|\s)\+(?:refs/heads/)?$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)\brefs/heads/$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)(?:^|\s)(?:--delete|-d)\s+$protectedPattern(?![-\w/.])" -or
                    $pushText -match "(?i)(?:^|\s):$protectedPattern(?![-\w/.])"
                ) {
                    $reason = 'Direct push, deletion, or recreation of a protected branch is forbidden.'
                }
            }
        }
    }
}

function Test-ProtectedReset {
    # Every revision-form reset may move the current branch ref: --soft,
    # --mixed, and the default mode can rewind protected HEAD just as --hard
    # does. Only the unambiguous 'reset -- <literal-path>' form updates the
    # index without moving HEAD. All other protected reset shapes fail closed.
    if (-not $reason -and $text -match "(?i)(?:^|[;&|]\s*)$gitPrefixPattern\s+reset\b") {
        $rm = [regex]::Match($text, "(?i)(?:^|[;&|]\s*)$gitPrefixPattern\s+reset\b")
        $argSeg = $text.Substring($rm.Index + $rm.Length)
        if ($protected -contains $eff -and
            $argSeg -notmatch '^\s+--\s+[A-Za-z0-9_./\\-]+\s*$') {
            $reason = "Branch-moving or ambiguous reset on protected branch '$eff' is forbidden."
        }
    }
}
