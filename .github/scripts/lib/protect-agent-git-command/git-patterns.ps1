<#
.SYNOPSIS
    Regular expressions that recognise a git invocation and its global options in either shell.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

# Value flags (-C, --git-dir, --work-tree, -c, --exec-path, --namespace) take a
# token that may be a quoted, space-containing path. \S+ stops at the first
# embedded space even inside quotes, which truncates the match and stops the
# whole $gitPrefixPattern from consuming the flag - so the mutation matchers
# below never reach the subcommand (commit/push/reset/branch) that follows a
# quoted path with a space, and no matcher sets $reason: a protected-branch
# mutation silently gets '{}' (allow). Match the token the same way
# Get-GitTargetPath's tokenizer does (below) so a quoted value with a space
# does not break mutation detection.
#
# The token allows a run of concatenated quoted/unquoted/escaped fragments -
# bash glues 'a'"b" or 'a'\''b' into ONE word with no separator between the
# pieces - wrapped in an ATOMIC group (?>...) rather than left as a bare
# trailing '+'. A bare trailing '+' here let a long bare run split between the
# outer '+' and the inner '+' of '[^\s"']+' in exponentially many ways; with
# no upstream anchor forcing an early success, every mutation matcher below
# that legitimately fails to match (e.g. the commit matcher against a push
# command) forced the engine through that whole exponential space before it
# could conclude failure - a multi-minute hang (ReDoS) on any ordinary -C path
# once it was a few dozen characters long. An atomic group commits to the
# single greedy parse it finds and never backtracks INTO it to try an
# alternate split, which is what actually removes the exponential blowup -
# not dropping the repetition. Dropping the repetition instead (a single,
# non-repeating alternative) fixed the ReDoS but reopened exactly the
# concatenated-quote and escaped-quote gaps this atomic form closes:
# 'git -C '\''foo'\''"bar" commit' resolved its true target fine in
# Get-GitTargetPath (whose own tokenizer already used this atomic-style
# repeated form), but the separate, weaker mutation-matcher pattern below
# stopped at the first quoted fragment, could not match through to '\s+commit',
# and silently allowed the commit. '\\.' as its own alternative (outside a
# quoted run) covers both an escaped character in general and bash's
# single-quote-escape trick ('\'' inserts a literal quote between two
# single-quoted runs); '"[^"\\]*"'-with-escape covers a backslash-escaped
# quote surviving inside a double-quoted run the way ConvertTo-NormalizedCommand
# already preserves it.
#
# '`["'']' is the PowerShell counterpart: a backtick-escaped quote ('`"') inside
# a double-quoted run - or standing between two unquoted fragments - is a
# literal quote that neither opens nor closes the argument. It is its own
# alternative, listed before the negated character classes (which still admit a
# lone backtick, so a bash command-substitution path stays untouched), so that
# 'git -C "C:\a`"b" commit' keeps the whole '"C:\a`"b"' glued to -C and the
# mutation matchers still reach '\s+commit'. Without it the run closed at the
# escaped quote and the commit went unjudged.

function Set-ShellGrammar {
    # Which shell will actually execute this command line decides its grammar, and
    # the two grammars disagree on the one character that decides where a command
    # ends. In bash '\;' is a literal semicolon (one command); in PowerShell '\' is
    # an ordinary argument character and ';' still ends the statement (two commands).
    # Applying bash's escaping to a PowerShell command line merged
    # 'git -C <feature> status \; git commit' into a single segment, so the guard
    # judged the whole line against the feature repo named by -C and let the second
    # command - a real commit into the session repo, which may sit on main - through
    # unevaluated.
    #
    # The hook is registered for BOTH matchers (.github/hooks/protected-branches.json:
    # "matcher": "bash|powershell"), so neither grammar can simply be assumed. Take
    # the shell from a positive signal only - the -Shell hint passed by the bash
    # entrypoint, or the payload's own tool_name - and default to PowerShell
    # otherwise, because PowerShell's rules cut MORE separators and therefore
    # evaluate more segments: an unknown shell fails toward more checking, not less.
    $bashSyntax = $Shell -match '(?i)^(?:bash|sh)$'
    if (-not $bashSyntax) { $bashSyntax = ([string]$payload.tool_name) -match '(?i)bash' }
}

function Set-GitCommandPatterns {
    # These patterns depend on the shell grammar, so they are built after $bashSyntax is known.
    # PowerShell's backtick-escaped space ('`  ') is how an unquoted path with a space is passed
    # ('git -C C:\Copilot` Tools push'); it stays glued to the -C value so the subcommand is
    # still found. Bash has no such escape: there the backtick is command substitution and the
    # space must still end the value, so the extra alternative is PowerShell-only.
    if ($bashSyntax) {
        $gitValuePattern = '(?>(?:"(?:\\.|`["'']|[^"\\])*"|''[^'']*''|\\.|`["'']|[^\s"''\\]+)+)'
    } else {
        $gitValuePattern = '(?>(?:"(?:\\.|`.|[^"\\`])*"|''[^'']*''|\\.|`.|[^\s"''\\`]+|`)+)'
    }
    $gitPrefixPattern = "\bgit(?:\s+-C\s+$gitValuePattern|\s+--git-dir(?:=$gitValuePattern|\s+$gitValuePattern)|\s+--work-tree(?:=$gitValuePattern|\s+$gitValuePattern)|\s+--no-pager|\s+--paginate|\s+--bare|\s+-c\s+$gitValuePattern|\s+--exec-path(?:=$gitValuePattern|\s+$gitValuePattern)|\s+--namespace=$gitValuePattern|\s+--no-replace-objects|\s+--no-optional-locks|\s+--literal-pathspecs|\s+--no-literal-pathspecs|\s+--glob-pathspecs|\s+--noglob-pathspecs|\s+--icase-pathspecs)*"
}

$knownGitCommands = @(
    'add', 'am', 'apply', 'archive', 'bisect', 'blame', 'branch',
    'bundle', 'cat-file', 'check-attr', 'check-ignore', 'check-mailmap',
    'checkout', 'checkout-index', 'cherry', 'cherry-pick', 'clean', 'clone',
    'commit', 'config', 'count-objects', 'credential', 'describe', 'diff',
    'diff-files', 'diff-index', 'diff-tree', 'fetch', 'filter-branch',
    'for-each-ref', 'format-patch', 'fsck', 'gc', 'grep', 'hash-object',
    'help', 'index-pack', 'init', 'interpret-trailers', 'log', 'ls-files',
    'ls-remote', 'ls-tree', 'merge', 'merge-base', 'merge-file', 'merge-tree',
    'mergetool', 'mv', 'name-rev', 'notes', 'pack-objects', 'prune', 'pull',
    'push', 'range-diff', 'read-tree', 'rebase', 'reflog', 'remote', 'repack',
    'replace', 'reset', 'restore', 'rev-list', 'rev-parse', 'revert', 'rm',
    'shortlog', 'show', 'show-branch', 'show-index', 'show-ref',
    'sparse-checkout', 'stash', 'status', 'submodule', 'switch',
    'symbolic-ref', 'tag', 'update-index', 'update-ref', 'var',
    'verify-commit', 'verify-pack', 'verify-tag', 'version', 'whatchanged',
    'worktree', 'write-tree', '--version'
)
