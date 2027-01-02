<#
.SYNOPSIS
    Repository identity, current branch and unsafe hook configuration checks.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1; not an entry point.
#>

# A command can act on a repository other than the session's own via
# 'git -C <path>' / 'git --git-dir=<path>'. Judging it by the session cwd is
# wrong in both directions: it reads the wrong branch, and it never applies the
# target repo's '.agenttools-source' exemption - which is what denied a
# CopilotTools push issued from a client-repo session. Resolve the repository a
# SINGLE git segment actually targets (chained segments are resolved and judged
# one by one by the caller, so two different -C targets on one command line can
# never collapse into one branch verdict).
# Consume git config option values before identifying the key. Persistently
# overriding core.hooksPath would disable the trusted native hooks.
function Test-UnsafeHooksPathConfig {
    param([string]$Arguments)
    $tokens = @([regex]::Matches($Arguments, $gitValuePattern) | ForEach-Object { $_.Value })
    $positionals = [System.Collections.Generic.List[string]]::new()
    $readMode = $false
    $writeMode = $false
    $unknownOption = $false
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $word = if ($script:bashSyntax) {
            ConvertFrom-BashPathToken -Value $tokens[$i]
        } else {
            ConvertFrom-PowerShellPathToken -Value $tokens[$i]
        }
        if ($word -in @('--file', '-f', '--default', '--type', '--blob')) {
            if ($i + 1 -lt $tokens.Count) { $i++ } else { $unknownOption = $true }
            continue
        }
        if ($word -match '^(?:--file|--default|--type|--blob)=' -or $word -match '^-f.+') { continue }
        if ($word -in @('--get', '--get-all', '--get-regexp', '--get-urlmatch', '--list', '-l',
                        'get', 'get-all', 'get-regexp', 'list')) {
            $readMode = $true
            continue
        }
        if ($word -in @('--unset', '--unset-all', '--add', '--replace-all', '--rename-section',
                        '--remove-section', 'set', 'unset', 'unset-all', 'rename-section',
                        'remove-section')) {
            $writeMode = $true
            continue
        }
        if ($word -in @('--edit', '-e', 'edit')) { return $true }
        if ($word.StartsWith('-')) {
            if ($word -notin @('--local', '--global', '--system', '--worktree', '--includes',
                               '--no-includes', '--fixed-value', '--name-only',
                               '--show-origin', '--show-scope', '--null', '-z')) {
                $unknownOption = $true
            }
            continue
        }
        $positionals.Add($word)
    }
    $keyNamed = @($positionals | Where-Object {
        $_ -match '^(?i:core\.hookspath|include\.path|includeif\..+\.path)$'
    }).Count -gt 0
    $sectionNamed = @($positionals | Where-Object {
        $_ -match '^(?i:core|include|includeif\..+)$'
    }).Count -gt 0
    # A config include can override the trusted hooksPath indirectly.
    # Changes to include sections are sensitive for the same reason.
    if ($writeMode -and ($keyNamed -or $sectionNamed)) { return $true }
    if (-not $keyNamed) {
        return $Arguments -match '(?i)core\s*\.\s*["'']?hookspath' -or
            $Arguments -match '(?i)(?:include\.path|includeif\.[^\s"''=]+\.path)'
    }
    if ($unknownOption -or $writeMode) { return $true }
    if ($readMode) { return $false }
    return $positionals.Count -ne 1
}

function Resolve-GitRepoState {
    param([string]$Path)

    $root = ''
    $head = ''
    $gitDir = ''
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $root = ((git -C $Path rev-parse --show-toplevel 2>$null) | Out-String).Trim()
        # --show-toplevel needs a WORK TREE. A path that is itself a git dir
        # ('git --git-dir=<repo>/.git commit') or a bare repo has none, so
        # --show-toplevel fails and leaves Root empty even though the repository -
        # and the branch that commit would land on - resolves perfectly well.
        # An empty Root then tripped the "unresolvable path" fallback below and
        # re-judged the command against the SESSION repo's feature branch, letting
        # a commit onto a protected branch of the --git-dir target through.
        # --absolute-git-dir succeeds in exactly the cases --show-toplevel cannot,
        # so it gives the repository an identity without requiring a work tree.
        $gitDir = ((git -C $Path rev-parse --absolute-git-dir 2>$null) | Out-String).Trim()
        $head = ((git -C $Path branch --show-current 2>$null) | Out-String).Trim().ToLowerInvariant()
    }
    finally {
        $ErrorActionPreference = $previousEap
    }

    $root = ($root -replace '\\', '/').TrimEnd('/')
    $gitDir = ($gitDir -replace '\\', '/').TrimEnd('/')

    if ([string]::IsNullOrWhiteSpace($root) -and -not [string]::IsNullOrWhiteSpace($gitDir)) {
        # '<root>/.git' -> '<root>' so the '.agenttools-source' exemption probe
        # still lands on the work-tree root and so this path shares one canonical
        # key with the same repository addressed via -C. Any other layout (bare
        # repo, linked-worktree git dir) keeps the git dir itself as identity:
        # still a stable key, and the exemption simply does not apply - the
        # fail-safe direction.
        if ($gitDir -match '(?i)^(.+)/\.git$') { $root = $Matches[1] } else { $root = $gitDir }
    }

    return [pscustomobject]@{ Root = $root; Branch = $head; GitDir = $gitDir }
}

function Get-CachedRepoState {
    param([string]$Path)
    if (-not $script:stateCache.ContainsKey($Path)) {
        $script:stateCache[$Path] = Resolve-GitRepoState -Path $Path
    }
    return $script:stateCache[$Path]
}
