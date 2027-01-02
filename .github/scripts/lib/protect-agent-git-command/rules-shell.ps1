<#
.SYNOPSIS
    Denies shell constructs whose effect on the working directory or on git cannot be modelled.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Test-OpaqueShellSegment {
    if ($bashSyntax -and $text.Length -gt 0) {
        # Bash assignment prefixes precede the executable, rather than being
        # executable names themselves: LC_ALL=C git -C /main reset --hard ...
        # Consume only a bounded literal subset before both cwd and Git checks.
        # Assignments that can change Git's repository resolution or Bash cd
        # behavior, and assignments requiring shell expansion/quoting, are
        # rejected instead of evaluating a mutation against the wrong checkout.
        while ($text -match '^(?<name>[A-Za-z_][A-Za-z0-9_]*)=(?<value>[A-Za-z0-9_.,:/+%-]*)(?:\s+|$)') {
            $assignmentName = $Matches['name']
            if ($assignmentName -match '^(?i:GIT_|HOME$|CDPATH$|PWD$|PATH$|IFS$|BASH_ENV$|ENV$)') {
                $reason = 'Git or shell location-changing Bash environment assignment is forbidden.'
                break
            }
            $text = $text.Substring($Matches[0].Length).TrimStart()
        }
        if ($reason) { return }
        if ($text -match '^[A-Za-z_][A-Za-z0-9_]*=') {
            $reason = 'Unsupported Bash environment assignment syntax is forbidden.'
            return
        }
    }
    if ($bashSyntax -and $text.Length -gt 0) {
        # Bash removes unquoted backslashes and quote delimiters from the
        # COMMAND NAME before lookup. Looking for literal "builtin", "cd" or
        # "git" in the raw text can silently skip a cwd change or mutation
        # (e.g. \builtin cd /protected && git reset --hard HEAD~1).
        # Only plain static command names are modeled. Fail closed on shell-
        # transformed or dynamically composed leading words rather than
        # making a repository/branch decision on the wrong command.
        $leadingWord = ($text -split '\s+', 2)[0]
        if ($leadingWord.IndexOfAny([char[]]@('\', "'", '"', '$', '`')) -ge 0) {
            $reason = 'Opaque Bash command name (escape, quote or expansion) is forbidden.'
            return
        }
    }
    # PowerShell dot-sourcing executes a script in the caller's scope and can
    # change the working directory before the next Git segment. Its effects
    # cannot be inferred from command text; fail closed instead of judging
    # following Git operations against the old checkout.
    if ($text -match '^\.(?:\s|$)' -or
        ($bashSyntax -and $text -match '^(?:source|eval)(?:\s|$)')) {
        $reason = 'Opaque shell script sourcing or evaluation is forbidden.'
        return
    }
    # Invoke-Expression and its iex alias execute expressions in the calling
    # PowerShell scope. The expression may change cwd before a later Git
    # mutation; reject it instead of inferring Git's checkout from stale state.
    if (-not $bashSyntax -and
        $text -match '(?i)^(?:Invoke-Expression|iex|Microsoft\.PowerShell\.Utility\\Invoke-Expression)(?:\s|$)') {
        $reason = 'Opaque PowerShell expression evaluation is forbidden.'
        return
    }
    # Structured PowerShell expressions run statement blocks in the caller's
    # scope. Their internal Set-Location/Git side effects cannot be modeled by
    # splitting at semicolons. Reject them before using a cached checkout.
    if (-not $bashSyntax -and $text -match '(?i)^(?:if|elseif|else|switch|foreach|for|while|do|try|catch|finally|function|filter|trap|class|data|workflow)(?:\s|\(|\{|$)') {
        $reason = 'Unmodeled PowerShell control flow is forbidden.'
        return
    }
}
