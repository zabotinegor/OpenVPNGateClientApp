<#
.SYNOPSIS
    Resolves quoted or escaped shell tokens to the repository path a git command targets.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1; not an entry point.
#>

# Reduce a PowerShell -C/--git-dir path token to the literal path the shell
# would pass: drop the wrapping quote delimiters and apply the backtick escapes,
# in a SINGLE quote-aware pass. PowerShell treats the backtick as an escape only
# OUTSIDE quotes and INSIDE a double-quoted run; inside a SINGLE-quoted run the
# backtick (and every character bar the '' pair) is an ordinary literal. A
# blanket 'collapse every `x' turned a single-quoted 'C:\repo`x' into the
# nonexistent 'C:\repox', so resolution failed and the guard fell back to the
# session repo. An unterminated quote leaves the rest of the token literal - a
# malformed path that fails closed, not one silently resolved to another repo.
function ConvertFrom-PowerShellPathToken {
    param([string]$Value)

    $sb = New-Object System.Text.StringBuilder
    $quote = $null   # $null (outside) | "'" (single) | '"' (double)
    $i = 0
    $len = $Value.Length

    while ($i -lt $len) {
        $ch = $Value[$i]

        if ($quote -eq "'") {
            # Single-quoted: nothing escapes; a doubled '' is one literal quote.
            if ($ch -eq "'") {
                if (($i + 1) -lt $len -and $Value[$i + 1] -eq "'") {
                    [void]$sb.Append("'"); $i += 2; continue
                }
                $quote = $null; $i++; continue
            }
            [void]$sb.Append($ch); $i++; continue
        }

        if ($quote -eq '"') {
            # Double-quoted: backtick escapes the next character; a doubled ""
            # is one literal quote.
            if ($ch -eq '`' -and ($i + 1) -lt $len) {
                [void]$sb.Append($Value[$i + 1]); $i += 2; continue
            }
            if ($ch -eq '"') {
                if (($i + 1) -lt $len -and $Value[$i + 1] -eq '"') {
                    [void]$sb.Append('"'); $i += 2; continue
                }
                $quote = $null; $i++; continue
            }
            [void]$sb.Append($ch); $i++; continue
        }

        # Outside quotes: backtick escapes the next character.
        if ($ch -eq '`' -and ($i + 1) -lt $len) {
            [void]$sb.Append($Value[$i + 1]); $i += 2; continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; $i++; continue }
        [void]$sb.Append($ch); $i++; continue
    }

    return $sb.ToString()
}

# Decode one Bash path token using shell quote rules, without executing shell
# expansions. Unquoted backslash escapes any next character (including a space);
# in double quotes it escapes only $, backtick, double quote and backslash.
# Inside single quotes a backslash is literal. This must be quote-aware:
# blanket removal would alter legitimate quoted paths and Windows separators.
function ConvertFrom-BashPathToken {
    param([string]$Value)

    $sb = [System.Text.StringBuilder]::new()
    $quote = $null
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $ch = $Value[$i]
        if ($quote -eq "'") {
            if ($ch -eq "'") { $quote = $null }
            else { [void]$sb.Append($ch) }
            continue
        }
        if ($quote -eq '"') {
            if ($ch -eq '"') { $quote = $null; continue }
            if ($ch -eq '\' -and $i + 1 -lt $Value.Length) {
                $next = $Value[$i + 1]
                if ($next -eq '\' -or $next -eq '"' -or $next -eq '$' -or
                    $next -eq '`') {
                    [void]$sb.Append($next); $i++; continue
                }
            }
            [void]$sb.Append($ch); continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; continue }
        if ($ch -eq '\' -and $i + 1 -lt $Value.Length) {
            [void]$sb.Append($Value[$i + 1]); $i++; continue
        }
        [void]$sb.Append($ch)
    }
    return $sb.ToString()
}

# A -C/--git-dir value may be POSIX-absolute ('/d/Apps/CopilotTools', which a
# Git-Bash-issued command produces naturally) or relative. This guard always
# resolves the target through pwsh's own git.exe (see protect-agent-git-command.sh,
# which execs pwsh for both the bash and powershell matchers), so no MSYS path
# translation happens and a POSIX form would silently fail to resolve; and a
# relative target is relative to the command's own cwd, not to this hook
# subprocess's cwd (fixed to the repo root by protected-branches.json's
# "cwd": "."). Normalize both here so resolution is shell- and cwd-independent.
function Resolve-TargetToken {
    param([string]$Value, [string]$BaseDir)

    # The token still carries its shell quoting when it reaches here
    # (Get-GitTargetPath's tokenizer keeps a quoted run glued to its token).
    # Reduce it to the literal path the shell would pass. Under PowerShell the
    # collapse is QUOTE-AWARE: '`"' is a literal quote, '`  ' a literal space,
    # '``' a literal backtick - but ONLY outside quotes and inside a
    # double-quoted run. Inside a single-quoted run the backtick is literal, so
    # 'git -C ''C:\repo`x'' commit' targets the real directory 'C:\repo`x';
    # collapsing that backtick truncated the path to a nonexistent one,
    # resolution failed, and the guard fell back to the SESSION repo - judging a
    # mutation on the target repo's protected branch against the session's own
    # branch. Bash instead needs quote-aware decoding of backslash escapes,
    # including escaped whitespace in unquoted paths.
    if ($script:bashSyntax) {
        $clean = ConvertFrom-BashPathToken -Value $Value
    }
    else {
        $clean = ConvertFrom-PowerShellPathToken -Value $Value
    }
    if ($clean -match '^/([A-Za-z])(/.*)?$') {
        $clean = "$($Matches[1]):$($Matches[2])"
    }
    if (-not [System.IO.Path]::IsPathRooted($clean) -and -not [string]::IsNullOrWhiteSpace($BaseDir)) {
        $clean = [System.IO.Path]::GetFullPath((Join-Path $BaseDir $clean))
    }
    return $clean
}

function Get-GitTargetPath {
    param([string]$Segment, [string]$FallbackPath)

    # Only the options between 'git' and its subcommand redirect the repository.
    # A plain search would also hit subcommand flags that reuse the letter -
    # 'git commit -C HEAD~1' reuses a commit message, it does not change repo.
    # Comparisons are case-sensitive on purpose: -c (config) is not -C (path).
    $valueFlags = @('-c', '-C', '--git-dir', '--work-tree', '--namespace', '--exec-path', '--super-prefix', '--config-env')

    # Token pattern keeps a quoted run glued to its token, so both
    # '-C "C:/Copilot Tools"' and '--git-dir="C:/a b/.git"' survive. The
    # PowerShell backtick escape ('`.') is its own alternative and is listed
    # FIRST, with the backtick removed from the unquoted and double-quoted
    # character classes, so it always claims the backtick and its escaped
    # character together: a plain '[^\s"'']+' or '"[^"]*"' otherwise swallowed
    # a lone backtick and let the following '`"' act as a real quote - closing
    # the run early and truncating the path ('git -C "C:\a`"b"' -> 'C:\a'),
    # after which the guard resolves the wrong repository and judges it against
    # the fallback branch. It also keeps a backtick-escaped space ('`  ') glued.
    # Resolve-TargetToken then collapses the escapes to the true path.
    $tokenPattern = if ($script:bashSyntax) {
        # A backslash-escaped space remains inside one Bash argument.
        '(?>(?:\\.|"(?:\\.|[^"\\])*"|''[^'']*''|[^\s"''\\]+)+)'
    } else {
        '(?>(?:`.|"(?:`.|[^"])*"|''[^'']*''|[^\s"''`]+)+)'
    }
    $tokens = @([regex]::Matches($Segment.Trim(), $tokenPattern) | ForEach-Object { $_.Value })
    if ($tokens.Count -eq 0 -or $tokens[0] -ne 'git') { return $FallbackPath }

    $dir = $FallbackPath
    $gitDir = $null

    for ($i = 1; $i -lt $tokens.Count; $i++) {
        $token = $tokens[$i]
        if (-not $token.StartsWith('-')) { break }

        $name = $token
        $inlineValue = $null
        $eq = $token.IndexOf('=')
        if ($eq -gt 0) {
            $name = $token.Substring(0, $eq)
            $inlineValue = $token.Substring($eq + 1)
        }

        if (-not ($valueFlags -ccontains $name)) { continue }

        $value = if ($null -ne $inlineValue) { $inlineValue }
                 elseif ($i + 1 -lt $tokens.Count) { $tokens[++$i] }
                 else { $null }
        if ([string]::IsNullOrWhiteSpace($value)) { continue }

        # git resolves --git-dir/--work-tree paths relative to the directory a
        # preceding -C selected, so -C is applied to $dir first and later path
        # options are resolved against the updated $dir.
        if ($name -ceq '-C') {
            $dir = Resolve-TargetToken -Value $value -BaseDir $dir
        }
        elseif ($name -ceq '--git-dir') {
            $gitDir = Resolve-TargetToken -Value $value -BaseDir $dir
        }
        # --work-tree is deliberately NOT treated as a repository redirect. It
        # overrides only the WORK TREE; without --git-dir the repository is still
        # discovered from the current directory, so
        # 'git --work-tree=<feature-repo> commit' run inside a repo on main still
        # commits to main. Reading the branch at the --work-tree path would report
        # the feature repo's branch and let that protected-branch commit through.
        # Its value is still consumed above so it cannot be mistaken for the
        # subcommand.
    }

    if ($gitDir) { return $gitDir }
    return $dir
}
