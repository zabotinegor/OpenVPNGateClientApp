# -Shell is set by protect-agent-git-command.sh, the bash-matcher entrypoint, so
# the guard knows which shell will actually run the command line it is judging.
# It is a hint only: the PreToolUse payload's own tool_name is consulted too, and
# anything that is not a positive bash signal is treated as PowerShell - the
# stricter of the two grammars (see $bashSyntax below).
param([string]$Shell = '')

$ErrorActionPreference = 'Stop'

# A guard that cannot load its rules must deny: an unhandled error is not a
# blocking hook result, so the command would run unguarded.
try {
    foreach ($libraryPart in @(
            'git-patterns',
            'heredoc',
            'command-segments',
            'path-tokens',
            'working-directory',
            'repo-state',
            'rules-shell',
            'rules-refs',
            'rules-history'
        )) {
        . (Join-Path $PSScriptRoot "lib/protect-agent-git-command/$libraryPart.ps1")
    }
}
catch {
    [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName = 'PreToolUse'
            permissionDecision = 'deny'
            permissionDecisionReason = "protect-agent-git-command: guard modules are missing or unreadable ($($_.Exception.Message)). Restore .github/scripts/lib or run Agent Sync from a terminal."
        }
    } | ConvertTo-Json -Depth 5 -Compress
    exit 0
}

$protected = @('main', 'dev', 'master', 'develop')
$protectedPattern = '(?:main|dev|master|develop)'
$payloadText = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($payloadText)) {
    Write-Output '{}'
    exit 0
}

try { $payload = $payloadText | ConvertFrom-Json }
catch { $payload = $null }
if ($null -eq $payload) {
    Write-Output '{}'
    exit 0
}
$toolInput = if ($null -ne $payload.tool_input) { $payload.tool_input } else { $payload.toolArgs }
if ($toolInput -is [string]) {
    $rawString = $toolInput
    try { $toolInput = $toolInput | ConvertFrom-Json }
    catch { $toolInput = $rawString }
}
$command = if ($toolInput -is [string]) { $toolInput } elseif ($null -ne $toolInput -and $null -ne $toolInput.command) { [string]$toolInput.command } else { '' }
$cwd = if (-not [string]::IsNullOrWhiteSpace([string]$payload.cwd)) { [string]$payload.cwd } else { (Get-Location).Path }

. Set-ShellGrammar
. Set-GitCommandPatterns

$script:opaqueExpandingHeredoc = $false
$script:unsupportedBashHeredocDelimiter = $false
$command = Protect-HeredocBodies -Command $command -BashSyntax $bashSyntax
$normalized = ConvertTo-NormalizedCommand -Command $command -BashSyntax $bashSyntax

$switchPattern = "(?i)(?:^|[;&|]\s*)$gitPrefixPattern\s+(?:switch|checkout)\s+(?:-\S+\s+)*(?!--)([^\s;&|]+)"

# Repo state is resolved once per distinct target path and reused across the
# segments that share it (a chained command usually hits the same repo twice).
$stateCache = @{}

# Effective branch per resolved REPOSITORY. Seeded from the repo's real HEAD on
# first sight and updated by a 'git switch/checkout' segment, so a later segment
# in the SAME repository is judged against the branch the earlier segment moved
# to ('git switch main && git commit' stays denied) while a segment targeting a
# DIFFERENT repository keeps its own branch.
#
# The key is the CANONICAL repository root, not the raw path token: one physical
# repository is reachable through many aliases ('/repo', '/repo/subdir',
# '--git-dir=/repo/.git'). Keying by the raw token gave each alias its own entry,
# so 'git -C /repo switch main && git -C /repo/subdir commit' seeded the second
# segment from the pre-command HEAD (still the feature branch) and allowed a
# commit that the shell actually lands on main.
$branchByPath = @{}
$segmentWorkingDirectory = $cwd

$reason = $null
if ($bashSyntax -and $script:unsupportedBashHeredocDelimiter) {
    $reason = 'Unsupported Bash heredoc delimiter quoting is forbidden.'
}
elseif ($bashSyntax -and $script:opaqueExpandingHeredoc) {
    $reason = 'Unmodeled expansion in unquoted Bash heredoc is forbidden.'
}
elseif ($bashSyntax -and (Test-HasUnmodeledBashGrouping -Command $normalized)) {
    $reason = 'Unmodeled Bash command grouping or substitution is forbidden.'
}
foreach ($segment in (Split-CommandSegments -Command $normalized -BashSyntax $bashSyntax)) {
    if ($reason) { break }

    $text = $segment.Text.Trim()
    . Test-OpaqueShellSegment
    if ($reason) { break }
    $directoryChange = Get-ChangedWorkingDirectory -Segment $text -FallbackPath $segmentWorkingDirectory -CallOperator (-not $bashSyntax -and $segment.LeadingOperator -eq '&')
    if ($null -ne $directoryChange) {
        if (-not $directoryChange.Valid) {
            $reason = 'Unresolvable leading cd/chdir target or extra argument is forbidden.'
            break
        }
        # A preceding Bash && or || makes the cd conditional. Static segment
        # evaluation cannot know whether it ran; misattributing the later Git
        # command to the skipped directory is a protected-branch bypass.
        if ($bashSyntax -and $segment.LeadingOperator -in @('&&', '||')) {
            $reason = 'Conditionally reached Bash directory change is forbidden.'
            break
        }
        # A Bash 'cd' terminated by single '&' or a pipeline ('|'/'|&')
        # runs in a subshell. The parent shell keeps its original cwd, even
        # when a later segment performs a Git mutation. '&&' and '||' are
        # list operators, not pipeline/background boundaries.
        $terminatorIndex = $segment.Index + $segment.Text.Length
        $subshellCd = $false
        if ($bashSyntax -and $terminatorIndex -lt $normalized.Length) {
            $suffix = $normalized.Substring($terminatorIndex)
            $subshellCd = ($suffix.StartsWith('&') -and -not $suffix.StartsWith('&&')) -or
                          ($suffix.StartsWith('|') -and -not $suffix.StartsWith('||'))
        }
        if (-not $subshellCd) {
            $segmentWorkingDirectory = $directoryChange.Path
        }
        continue
    }
    # Shell environment wrappers can redirect Git to another checkout without
    # invoking a leading `git` command. Only small, side-effect-free forms are
    # modeled; all other environment-setting wrappers fail closed.
    if ($bashSyntax -and $text -match '^(?:builtin\s+|command\s+)?(?:env|export|declare|typeset|readonly)(?:\s|$)') {
        if ($text -match '^env\s+LANG=[A-Za-z0-9_.-]+\s+(?:git\s+status(?:\s|$)|echo\s+[^;&|]+$)') {
            continue
        }
        $reason = 'Unmodeled Bash environment wrapper or shell export is forbidden.'
        break
    }
    if ($text -notmatch '(?i)^git(\s|$)') { continue }

    # Native reference-transaction protection is an independent enforcement
    # layer. Do not let a Git invocation disable it via a one-shot hooksPath.
    if ($text -match '(?i)(?:^|\s)(?:-c\s+|--config-env(?:=|\s+))["'']?(?:core\.hooksPath|include\.path|includeIf\.[^\s=]+\.path)(?:=|\s|$)') {
        $reason = 'Disabling or overriding native Git hooks is forbidden.'
        break
    }

    # Git expands aliases before running a subcommand. An unrecognized verb can
    # be a repository/global alias or an external git-* helper that executes a
    # protected mutation; matching only literal reset/commit/push is insufficient.
    # Git built-ins cannot be overridden by aliases. Accept known built-ins
    # through the existing operation checks, but fail closed for other verbs.
    # Per-invocation alias definitions are unsafe even with a known verb:
    # shell aliases and config-env can change command behavior.
    if ($text -match '(?i)(?:^|\s)(?:-c\s+|--config-env(?:=|\s+))["'']?alias\.') {
        $reason = 'Git alias definition in command options is forbidden.'
        break
    }
    $gitInvocation = [regex]::Match($text, "(?i)^$gitPrefixPattern(?:\s+(?<gitVerb>[^\s]+))?")
    if (-not $gitInvocation.Success -or
        ($gitInvocation.Groups['gitVerb'].Success -and
         $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -notin $knownGitCommands)) {
        $reason = 'Unknown Git subcommand or unsupported global option may be an alias.'
        break
    }

    if ($gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant() -eq 'config' -and
        (Test-UnsafeHooksPathConfig -Arguments ($text.Substring($gitInvocation.Length).Trim()))) {
        $reason = 'Disabling or overriding native Git hooks is forbidden.'
        break
    }

    # Keep malformed/unresolvable long -C values fail-closed without sending
    # the general mutation regex through an expensive unsuccessful scan. This
    # is a bounded lexical guard; normal paths continue through full parsing.
    if ($text.Length -gt 300 -and $text -match '(?i)^git\s+-C\s+\S{256,}\s+(?:commit|push|reset|branch)\b') {
        $reason = 'Unresolvable long git -C target is forbidden.'
        continue
    }

    # Resolve and judge THIS segment against its own repository. Collapsing a
    # multi-target command line into one verdict let the wrong branch decide:
    # 'git -C <feature> status && git -C <main> commit' was judged entirely on
    # the feature repo and the protected-branch commit went through.
    $evalPath = Get-GitTargetPath -Segment $text -FallbackPath $segmentWorkingDirectory
    $state = Get-CachedRepoState -Path $evalPath

    # An unresolvable -C path must not become an escape hatch. Fall back to the
    # session repo and keep evaluating rather than sailing through with no branch.
    if ([string]::IsNullOrWhiteSpace($state.Root) -and $evalPath -ne $segmentWorkingDirectory) {
        $evalPath = $segmentWorkingDirectory
        $state = Get-CachedRepoState -Path $evalPath
    }

    # Canonical identity for the branch-state table. The ABSOLUTE GIT DIR is the
    # identity, not the work-tree root: git reports the same --absolute-git-dir
    # for every alias of one checkout ('/repo', '/repo/subdir',
    # '--git-dir=/repo/.git'), and - unlike the root - it is also the same for
    # the two ways a LINKED WORKTREE can be addressed. '-C /wt' resolves its root
    # to '/wt', while '--git-dir=/repo/.git/worktrees/wt --work-tree=/wt' has no
    # work tree to report and previously fell back to keying by the
    # administrative git dir, so the two forms seeded two independent branch
    # entries: 'git --git-dir=... switch main && git -C /wt commit' kept the
    # second segment on the pre-switch feature branch and allowed a commit the
    # shell really lands on main. Both forms report the same absolute git dir, so
    # keying by it collapses them onto one entry. Root, then the raw path, remain
    # as fallbacks for when nothing resolved (Root is still what the
    # '.agenttools-source' exemption probes, since that marker lives in the
    # work tree).
    $stateKey = if (-not [string]::IsNullOrWhiteSpace($state.GitDir)) { $state.GitDir }
                elseif (-not [string]::IsNullOrWhiteSpace($state.Root)) { $state.Root }
                else { $evalPath }

    if (-not $branchByPath.ContainsKey($stateKey)) {
        $branchByPath[$stateKey] = $state.Branch
    }
    $eff = $branchByPath[$stateKey]

    # Switch/checkout moves the effective branch for every LATER segment that
    # targets the same repository. Applied before the exemption check so a mixed
    # command line stays consistent.
    $sm = [regex]::Match($text, $switchPattern)
    if ($sm.Success) {
        # A switch may fail or be skipped by shell short-circuiting. Predicting
        # its success in a compound command can turn a real protected-branch
        # reset into an incorrectly allowed feature-branch reset. A standalone
        # switch is checked again from real Git state on the next hook call.
        if ($segment.Index + $segment.Text.Length -lt $normalized.Length) {
            $reason = 'Git switch/checkout in a compound command has unknown outcome.'
            break
        }
        $t = ($sm.Groups[1].Value -replace "^['`"]+|['`"]+$").ToLowerInvariant()
        if (-not $t.StartsWith('-')) { $branchByPath[$stateKey] = $t }
    }

    $repoRoot = $state.Root
    # The exemption is per target repository, not per command line: a segment
    # acting on a CopilotTools source checkout is exempt, while a sibling segment
    # in the same command line that targets a client repo is still checked.
    if ((-not [string]::IsNullOrWhiteSpace($repoRoot)) -and
            (Test-Path -LiteralPath (Join-Path $repoRoot '.agenttools-source'))) {
        continue
    }

    . Test-SymbolicRefWrite

    # Explicit fetch destinations and remote.*.fetch config can rewrite LOCAL
    # branch refs without triggering commit/push hooks. Remote-tracking refs
    # (refs/remotes/*) do not have this property. Fail closed on any explicit
    # refs/heads destination, abbreviated protected destination, opaque stdin
    # / refmap / update-head-ok, and configured mappings into local heads.
    $gitVerbForFetch = $gitInvocation.Groups['gitVerb'].Value.ToLowerInvariant()
    $fetchArgs = $text.Substring($gitInvocation.Length).Trim()
    $isRemoteUpdate = $gitVerbForFetch -eq 'remote' -and
        $fetchArgs -match '(?i)^update(?:\s|$)'
    . Test-FetchRefWrite

    . Test-WorktreeBranchWrite

    . Test-StashBranchWrite

    . Test-ProtectedHistoryChange

    . Test-RebaseRewrite

    . Test-CheckoutBranchCreation

    . Test-ProtectedCommit

    . Test-ProtectedPush

    . Test-UpdateRefWrite

    . Test-ProtectedReset

    . Test-BranchMutation
}

if ([string]::IsNullOrWhiteSpace($reason)) {
    Write-Output '{}'
    exit 0
}

[ordered]@{
    hookSpecificOutput = [ordered]@{
        hookEventName = 'PreToolUse'
        permissionDecision = 'deny'
        permissionDecisionReason = $reason
    }
} | ConvertTo-Json -Depth 5 -Compress
