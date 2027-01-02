<#
.SYNOPSIS
    Normalises a command line and cuts it into the segments the shell would run.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1; not an entry point.
#>

function ConvertTo-NormalizedCommand {
    param([string]$Command, [bool]$BashSyntax)

    $sb = New-Object System.Text.StringBuilder
    $quote = $null
    # An opening single-quote immediately preceded by '$' is bash's ANSI-C
    # quoting ($'...'), NOT a plain single-quoted string. Inside $'...' a
    # backslash escapes the next character - including \' for a literal quote
    # that does not end the string - the same way a backslash does inside
    # double quotes. A plain '...' string has no escapes at all: a backslash
    # is ordinary data and the very next unescaped quote closes it. Losing this
    # distinction is what let 'printf '%s' $'x\'; y'; git reset --hard HEAD~1'
    # through - the \' inside the ANSI-C string was read as closing the quote,
    # the guard then saw the ';' as a real separator and 'y'' as a fresh
    # (unterminated) quote that swallowed the rest of the line up to the real
    # closing quote, at which point the actual 'git reset --hard' had already
    # been consumed as string content instead of judged as its own segment.
    $ansiQuote = $false
    $i = 0
    $text = $Command.Trim()

    function Test-IsNewline { param([char]$C) return ($C -eq "`n" -or $C -eq "`r") }

    while ($i -lt $text.Length) {
        $ch = $text[$i]

        if ($null -ne $quote) {
            # Inside quotes every character - whitespace included - is part of the
            # argument and is copied verbatim. In bash a backslash inside DOUBLE
            # quotes still escapes, so an escaped quote must not end the run -
            # and the same is true inside an ANSI-C ($'...') single-quoted run.
            if ($BashSyntax -and ($quote -eq '"' -or $ansiQuote) -and $ch -eq '\' -and ($i + 1) -lt $text.Length) {
                [void]$sb.Append($ch).Append($text[$i + 1]); $i += 2; continue
            }
            # In PowerShell, a backtick inside double quotes escapes the next
            # character (including a closing quote), so the escaped quote must
            # not end the run.
            if (-not $BashSyntax -and $quote -eq '"' -and $ch -eq '`' -and ($i + 1) -lt $text.Length) {
                [void]$sb.Append($ch).Append($text[$i + 1]); $i += 2; continue
            }
            if ($ch -eq $quote) { $quote = $null; $ansiQuote = $false }
            [void]$sb.Append($ch); $i++; continue
        }

        $continuation = $false
        if (($i + 1) -lt $text.Length -and (Test-IsNewline $text[$i + 1])) {
            if ($BashSyntax -and $ch -eq '\') { $continuation = $true }
            elseif (-not $BashSyntax -and $ch -eq '`') { $continuation = $true }
        }
        if ($continuation) {
            $i++
            while ($i -lt $text.Length -and [char]::IsWhiteSpace($text[$i])) { $i++ }
            if ($sb.Length -gt 0 -and $sb.Chars($sb.Length - 1) -ne ' ') { [void]$sb.Append(' ') }
            continue
        }

        # Outside quotes a bash backslash escapes the next character; carry both
        # through untouched so Split-CommandSegments can apply the same rule.
        if ($BashSyntax -and $ch -eq '\' -and ($i + 1) -lt $text.Length) {
            [void]$sb.Append($ch).Append($text[$i + 1]); $i += 2; continue
        }

        if ($ch -eq '"' -or $ch -eq "'") {
            $ansiQuote = ($BashSyntax -and $ch -eq "'" -and $i -gt 0 -and $text[$i - 1] -eq '$')
            $quote = $ch; [void]$sb.Append($ch); $i++; continue
        }

        if ([char]::IsWhiteSpace($ch)) {
            $hasNewline = $false
            while ($i -lt $text.Length -and [char]::IsWhiteSpace($text[$i])) {
                if (Test-IsNewline $text[$i]) { $hasNewline = $true }
                $i++
            }
            [void]$sb.Append($(if ($hasNewline) { ';' } else { ' ' }))
            continue
        }

        [void]$sb.Append($ch); $i++
    }

    return $sb.ToString().Trim()
}

# Bash groups, subshells, and command substitutions change execution scope
# without necessarily beginning a segment with 'cd' or 'git'. The segment
# walker below deliberately does not model nested shell grammars; reject those
# constructs before attributing a Git mutation to the wrong checkout.
# Ignore escaped punctuation, quoted literal arguments, and heredoc bodies
# (already neutralized as NULs), while retaining executable $(...) within
# double quotes. Standalone braces are Bash reserved words; brace expansion
# such as {one,two} is not a command group.
function Test-HasUnmodeledBashGrouping {
    param([string]$Command)

    $quote = $null
    $ansiQuote = $false
    for ($i = 0; $i -lt $Command.Length; $i++) {
        $ch = $Command[$i]
        if ($null -ne $quote) {
            if ($quote -eq '"' -and $ch -eq '$' -and $i + 1 -lt $Command.Length -and $Command[$i + 1] -eq '(') { return $true }
            if ($quote -eq '"' -and $ch -eq [char]96) { return $true }
            if (($quote -eq '"' -or $ansiQuote) -and $ch -eq '\' -and $i + 1 -lt $Command.Length) { $i++; continue }
            if ($ch -eq $quote) { $quote = $null; $ansiQuote = $false }
            continue
        }
        if ($ch -eq '\' -and $i + 1 -lt $Command.Length) { $i++; continue }
        if ($ch -eq [char]96) { return $true }
        if ($ch -eq '"' -or $ch -eq "'") {
            $ansiQuote = ($ch -eq "'" -and $i -gt 0 -and $Command[$i - 1] -eq '$')
            $quote = $ch
            continue
        }
        if ($ch -eq '(' -or $ch -eq ')') { return $true }
        if ($ch -eq '{' -or $ch -eq '}') {
            $leftBoundary = ($i -eq 0 -or [char]::IsWhiteSpace($Command[$i - 1]) -or ';|&()'.Contains($Command[$i - 1]))
            $rightBoundary = ($i + 1 -eq $Command.Length -or [char]::IsWhiteSpace($Command[$i + 1]) -or ';|&()'.Contains($Command[$i + 1]))
            if ($leftBoundary -and $rightBoundary) { return $true }
        }
    }
    return $false
}

# Shell separators only separate commands OUTSIDE quotes. A bare '[;&|]+' split
# truncates a legitimately quoted path that contains one of those characters
# ('git -C "/srv/prod&repo" commit'), so the guard would resolve - and judge - a
# repository other than the one the command actually mutates. Walk the string
# once, tracking quote state, and cut only on separators found outside quotes.
# Each segment carries its offset so callers can keep source order.
#
# A backslash outside quotes is the OTHER way a separator can be literal - but
# only under BASH: 'git -C /srv/prod\&repo commit' passes an unquoted path whose
# '&' bash consumes as an ordinary character. Splitting there truncated the
# segment before 'commit', and the remainder ('repo commit ...') no longer
# started with 'git', so the whole mutation was skipped without ever being
# evaluated - an allow verdict on a commit that really lands on the target repo's
# protected branch. Skip the character after an unquoted backslash so it can
# never be a cut point.
#
# Gated on $BashSyntax because PowerShell has no such rule: there '\' is an
# ordinary character and ';' separates statements regardless of what precedes
# it, so honouring the escape merged two PowerShell commands into one segment
# and left the second one unjudged.
function Split-CommandSegments {
    param([string]$Command, [bool]$BashSyntax)

    $segments = New-Object System.Collections.Generic.List[object]
    $separators = @(';', '&', '|')
    $start = 0
    $leadingOperator = ''
    $quote = $null
    # See ConvertTo-NormalizedCommand's matching $ansiQuote comment: an ANSI-C
    # ($'...') string's internal backslash-escapes (including \' for a literal
    # quote) must not be read as ending the quoted run here either, or the
    # ';'/'&'/'|' inside it get treated as real segment separators and the
    # string's own closing quote gets misread as a fresh opener that then
    # swallows whatever legitimately follows on the line.
    $ansiQuote = $false

    for ($i = 0; $i -lt $Command.Length; $i++) {
        $ch = $Command[$i]

        if ($null -ne $quote) {
            if ($BashSyntax -and ($quote -eq '"' -or $ansiQuote) -and $ch -eq '\' -and ($i + 1) -lt $Command.Length) { $i++; continue }
            # In PowerShell, a backtick inside double quotes escapes the next
            # character (including a closing quote), so the escaped quote must
            # not end the run.
            if (-not $BashSyntax -and $quote -eq '"' -and $ch -eq '`' -and ($i + 1) -lt $Command.Length) { $i++; continue }
            if ($ch -eq $quote) { $quote = $null; $ansiQuote = $false }
            continue
        }

        # Consume the escaped character with the backslash. '\\' therefore eats
        # both backslashes and leaves a following separator live, which is what
        # bash does. Only applied outside quotes, and only for bash command
        # lines: inside single quotes a backslash is literal, and under
        # PowerShell it is not an escape character at all.
        if ($BashSyntax -and $ch -eq '\') { $i++; continue }

        if ($ch -eq '"' -or $ch -eq "'") {
            $ansiQuote = ($BashSyntax -and $ch -eq "'" -and $i -gt 0 -and $Command[$i - 1] -eq '$')
            $quote = $ch; continue
        }

        if ($separators -contains $ch) {
            $segments.Add([pscustomobject]@{ Text = $Command.Substring($start, $i - $start); Index = $start; LeadingOperator = $leadingOperator })
            # Preserve the actual operator: a single PowerShell '&' invokes a
            # command, while '&&' chains commands. Discarding this distinction
            # let opaque call-operator expressions bypass cwd tracking.
            $operatorStart = $i
            while (($i + 1) -lt $Command.Length -and ($separators -contains $Command[$i + 1])) { $i++ }
            $leadingOperator = $Command.Substring($operatorStart, $i - $operatorStart + 1)
            $start = $i + 1
        }
    }

    $segments.Add([pscustomobject]@{ Text = $Command.Substring($start); Index = $start; LeadingOperator = $leadingOperator })

    # Comma-wrap: a List returned bare is unwrapped by the pipeline, and a
    # single-segment command would then arrive at the caller as a scalar.
    return , $segments
}
