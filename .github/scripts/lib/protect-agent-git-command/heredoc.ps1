<#
.SYNOPSIS
    Keeps Bash heredoc bodies glued to the one command they belong to.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1; not an entry point.
#>

# Whitespace is collapsed so the mutation matchers below can rely on single
# spaces - but ONLY outside quotes. A blanket '\s+' -> ' ' rewrote the actual
# argument of 'git -C "/srv/main  repo" commit' to '/srv/main repo'; that path
# does not exist, resolution failed, and the guard fell back to judging the
# command against the caller's own (feature-branch) checkout instead of the
# repository on main that the command really mutates.
#
# A whitespace run that contains a NEWLINE is not collapsed to a space either.
# A newline terminates a command in both shells, so 'git -C <feature> status'
# and a following 'git commit' on the next line are two commands; flattening the
# newline to a space merged them into one segment and produced the same
# skip-the-second-command bypass. Emit an explicit ';' so segmentation cuts
# there. Line continuations ('\' in bash, '`' in PowerShell) are the deliberate
# exception - they join two physical lines into ONE command, so they collapse to
# a plain space; turning one into a cut would split 'git `<newline> commit' and
# leave the commit in a segment that no longer starts with 'git' - unevaluated.
#
# A bash heredoc ('<<EOF' / '<<-EOF' / '<<~EOF', delimiter optionally quoted)
# is the one construct where that same newline-terminates-a-command rule is
# WRONG: everything between the operator and a line matching the delimiter is
# stdin for the single command the heredoc is attached to, not a run of new
# commands. Left unrecognized, the newline rule above fires on every line
# inside the body too - severing 'git -C <target>' on the heredoc's own
# opening line from the 'commit'/'push' that follows it whenever a body line
# lands between them in the physical text ('git -C <target> commit -F -
# <<EOF' ... body ... 'EOF'), or turning body text that happens to start with
# a word like a git command's own into a spurious extra segment. Either way
# the guard evaluates a fragment that never matches $gitPrefixPattern in the
# form the real command took, judges the wrong (or no) repository, and
# silently allows a mutation that really lands on the heredoc's target.
# Replace each newline strictly inside a heredoc body with NUL - a character
# no real command line contains and not whitespace, so neither this function's
# own newline rule nor Split-CommandSegments' separator scan reacts to it -
# so the whole heredoc (opening line, body, terminator line) stays one
# unbroken run. The newline that ends the TERMINATOR line itself is left
# alone, so whatever genuinely follows the heredoc on the next real line still
# starts a new segment as usual. Bash-only: PowerShell's '<' is an ordinary
# redirection operator with no heredoc form, so this is a no-op there.
function Protect-HeredocBodies {
    param([string]$Command, [bool]$BashSyntax)

    if (-not $BashSyntax -or $Command.IndexOf('<<') -lt 0) { return $Command }

    $sb = New-Object System.Text.StringBuilder
    $quote = $null
    $i = 0
    $len = $Command.Length

    while ($i -lt $len) {
        $ch = $Command[$i]

        if ($null -ne $quote) {
            if ($quote -eq '"' -and $ch -eq '\' -and ($i + 1) -lt $len) {
                [void]$sb.Append($ch).Append($Command[$i + 1]); $i += 2; continue
            }
            if ($ch -eq $quote) { $quote = $null }
            [void]$sb.Append($ch); $i++; continue
        }

        if ($ch -eq '\' -and ($i + 1) -lt $len) {
            [void]$sb.Append($ch).Append($Command[$i + 1]); $i += 2; continue
        }

        if ($ch -eq '"' -or $ch -eq "'") { $quote = $ch; [void]$sb.Append($ch); $i++; continue }

        if ($ch -eq '<' -and ($i + 1) -lt $len -and $Command[$i + 1] -eq '<') {
            # A THIRD immediately-following '<' makes this bash's here-string
            # operator ('<<<'), not a heredoc ('<<'). A here-string's argument
            # is a single same-line word/quoted string - there is no multi-line
            # body to protect, and whatever follows (a newline, ';', etc.) starts
            # a normal new command exactly as it would after any other word.
            # Accepting the first two '<' characters and mis-parsing the third
            # '<' plus its argument as a heredoc delimiter left no line in the
            # rest of the command ever matching that bogus "delimiter", so
            # heredoc-body consumption ran to end-of-string and swallowed
            # whatever real command followed on the next line as inert body
            # text. Copy the three characters through unexamined; the normal
            # scan (including quote tracking a few lines below) picks up right
            # after them and handles the rest exactly as it would any other text.
            if (($i + 2) -lt $len -and $Command[$i + 2] -eq '<') {
                [void]$sb.Append($Command[$i]).Append($Command[$i + 1]).Append($Command[$i + 2])
                $i += 3
                continue
            }

            $opStart = $i
            $j = $i + 2
            if ($j -lt $len -and ($Command[$j] -eq '-' -or $Command[$j] -eq '~')) { $j++ }
            while ($j -lt $len -and ($Command[$j] -eq ' ' -or $Command[$j] -eq "`t")) { $j++ }

            # The delimiter may be quoted (quoting only affects body variable
            # expansion in real bash, irrelevant here - only the literal text
            # is needed to recognize the terminator line) or bare.
            $delim = $null
            $quotedDelim = $false
            if ($j -lt $len -and ($Command[$j] -eq '"' -or $Command[$j] -eq "'")) {
                $q = $Command[$j]
                $quotedDelim = $true
                $k = $j + 1
                while ($k -lt $len -and $Command[$k] -ne $q) { $k++ }
                if ($k -lt $len) {
                    $delim = $Command.Substring($j + 1, $k - $j - 1)
                    $j = $k + 1
                }
            } else {
                $k = $j
                while ($k -lt $len -and $Command[$k] -notmatch '[\s;&|]') { $k++ }
                if ($k -gt $j) {
                    $delim = $Command.Substring($j, $k - $j)
                    $j = $k
                }
            }

            # Bash performs quote removal on heredoc delimiter words, including
            # backslash and concatenated quoted fragments. This parser models
            # only wholly unquoted or wholly single/double-quoted literals.
            # Reject unmodeled delimiters BEFORE their bogus terminator could
            # consume all later commands as inert heredoc text.
            if (-not [string]::IsNullOrEmpty($delim) -and
                $delim.IndexOfAny([char[]]@('\', "'", '"')) -ge 0) {
                $script:unsupportedBashHeredocDelimiter = $true
                return $Command
            }
            if ([string]::IsNullOrEmpty($delim)) {
                # Not a recognizable heredoc operator (bare '<<' with nothing
                # after it) - copy the two characters through unexamined
                # rather than guess at intent.
                [void]$sb.Append($Command[$i]).Append($Command[$i + 1]); $i += 2; continue
            }

            # Copy the operator and delimiter through verbatim, then the rest
            # of THIS physical line unchanged - a real command can still
            # follow the heredoc operator on the same line under bash.
            [void]$sb.Append($Command.Substring($opStart, $j - $opStart))
            $i = $j
            while ($i -lt $len -and $Command[$i] -ne "`n") {
                [void]$sb.Append($Command[$i]); $i++
            }

            # Consume line by line: each line's own LEADING newline becomes a
            # placeholder, until a line's text (leading tabs stripped, as a
            # '<<-' terminator tolerates and a plain '<<' match still accepts
            # since that only closes the body EARLIER - the fail-safe
            # direction, never later) equals the delimiter exactly. That
            # terminator line's own TRAILING newline is left as a real
            # separator. Reaching end-of-string without a matching line - a
            # heredoc a real shell would treat as implicitly closed by input
            # end - places everything remaining inside the body too, which is
            # what real bash does with it.
            #
            # Quote characters and backslashes are also placeholder-neutralized
            # in what gets APPENDED (never in $line, which still holds the raw
            # text the terminator comparison needs). Inside a heredoc body
            # neither character is shell syntax at all - a body is free-form
            # text, most often a commit message, and one stray unmatched
            # apostrophe ("don't") read by ConvertTo-NormalizedCommand's own
            # quote-tracking as an OPENING quote would make it treat every
            # separator in whatever genuinely follows the heredoc - a real
            # '&&', a real newline - as still "inside a string" and never cut
            # there, hiding a later mutating command inside what the guard
            # then treats as one inert blob.
            while ($i -lt $len) {
                [void]$sb.Append([char]0)
                $i++
                $lineStart = $i
                while ($i -lt $len -and $Command[$i] -ne "`n") { $i++ }
                $line = $Command.Substring($lineStart, $i - $lineStart).TrimEnd("`r")
                $lineForCompare = if ($line -match '^\t*(.*)$') { $Matches[1] } else { $line }
                # An unquoted Bash heredoc expands parameters and executes command
                # substitutions before handing input to its command. Do not erase
                # potentially executable '$' or backticks and then approve the
                # outer command as harmless; reject unsupported expansion.
                if (-not $quotedDelim -and ($line.Contains('$') -or $line.Contains([char]96))) {
                    $script:opaqueExpandingHeredoc = $true
                }
                # Heredoc body text is stdin, not shell syntax. Neutralize the
                # entire body line in the normalized copy so quotes, separators,
                # and words such as "git" cannot affect later command parsing.
                $safeLine = ([string][char]0) * ($i - $lineStart)
                [void]$sb.Append($safeLine)
                if ($lineForCompare -eq $delim) { break }
                if ($i -ge $len) { break }
            }
            continue
        }

        [void]$sb.Append($ch); $i++
    }

    return $sb.ToString()
}
