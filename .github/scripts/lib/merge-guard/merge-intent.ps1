<#
.SYNOPSIS
    Recognises literal pull request merge commands in a shell command line.

.DESCRIPTION
    Dot-sourced by guard-pr-merge-ci-gate.ps1; not an entry point.
#>

# Normalize both registered hook payload formats before classifying commands.
function Get-CommandText($InputValue) {
    if ($null -eq $InputValue) { return '' }
    if ($InputValue -is [string]) {
        $original = $InputValue
        try { $InputValue = $InputValue | ConvertFrom-Json -Depth 30 }
        catch { return $original }
    }
    if ($InputValue -is [string]) { return $InputValue }
    if ($null -ne $InputValue.command) { return [string]$InputValue.command }
    return ''
}

# Authorize only the common literal subset of Bash and PowerShell syntax.
# Reject compound or ambiguous merge commands instead of guessing.
function Get-LiteralMergeTokens([string]$Text) {
    $tokenRx = [regex]'\G(?:(?<bare>[A-Za-z0-9_./:@=,+%-]+)|''(?<single>[^'']*)''|"(?<double>[^"$\x60\\]*)")(?=[ \t]|\z)'
    $Text = $Text.Trim()
    $tokens = [System.Collections.Generic.List[string]]::new()
    $position = 0
    while ($position -lt $Text.Length) {
        $match = $tokenRx.Match($Text, $position)
        if (-not $match.Success -or $match.Index -ne $position) {
            throw 'Compound or ambiguous merge command; submit one literal gh merge operation in its own tool call.'
        }
        if ($match.Groups['bare'].Success) { $tokens.Add($match.Groups['bare'].Value) }
        elseif ($match.Groups['single'].Success) { $tokens.Add($match.Groups['single'].Value) }
        else { $tokens.Add($match.Groups['double'].Value) }
        $position += $match.Length
        while ($position -lt $Text.Length -and $Text[$position] -in @([char]32,[char]9)) { $position++ }
    }
    return $tokens.ToArray()
}

# Intent classification is deliberately separate from authorization. Only
# suppress data-argument matches when an entire literal segment is understood.
# Shell expansion, escaping and other unsupported syntax use the conservative
# fallback; the literal authorization grammar below is never widened.
function Get-LiteralIntentSegments([string]$Text) {
    $rx = [regex]'\G(?:(?<space>[ \t]+)|(?<separator>[;|&\r\n]+)|(?:(?<bare>[A-Za-z0-9_./:@=,+%-]+)|''(?<single>[^'']*)''|"(?<double>[^"$\x60\\]*)")(?=[ \t;|&\r\n]|\z))'
    $segments = [System.Collections.Generic.List[object]]::new()
    $tokens = [System.Collections.Generic.List[string]]::new()
    $raw = [System.Collections.Generic.List[string]]::new()
    $position = 0
    while ($position -lt $Text.Length) {
        $m = $rx.Match($Text, $position)
        if (-not $m.Success -or $m.Index -ne $position) { return $null }
        $position += $m.Length
        if ($m.Groups['space'].Success) { continue }
        if ($m.Groups['separator'].Success) {
            if ($tokens.Count) {
                $segments.Add([pscustomobject]@{ Tokens = $tokens.ToArray(); Text = $raw -join ' ' })
                $tokens.Clear(); $raw.Clear()
            }
            continue
        }
        $raw.Add($m.Value)
        if ($m.Groups['bare'].Success) { $tokens.Add($m.Groups['bare'].Value) }
        elseif ($m.Groups['single'].Success) { $tokens.Add($m.Groups['single'].Value) }
        else { $tokens.Add($m.Groups['double'].Value) }
    }
    if ($tokens.Count) {
        $segments.Add([pscustomobject]@{ Tokens = $tokens.ToArray(); Text = $raw -join ' ' })
    }
    return [pscustomobject]@{ Segments = $segments.ToArray() }
}

# Read only the command path, not positional data after a known subcommand.
# A repository option consumes exactly one argument, or its attached value.
# Unknown option/subcommand paths remain subject to conservative detection.
function Get-LiteralGhPrKind([string[]]$Tokens) {
    if ($Tokens.Count -lt 3 -or $Tokens[0] -notin @('gh','gh.exe')) { return 'unknown' }
    $i = 1
    foreach ($expected in @('pr','subcommand')) {
        while ($i -lt $Tokens.Count -and $Tokens[$i].StartsWith('-')) {
            $flag = $Tokens[$i]
            if ($flag -cin @('-R','--repo')) {
                $i++
                if ($i -ge $Tokens.Count -or $Tokens[$i].StartsWith('-')) { return 'unknown' }
                $i++
            } elseif ($flag -cmatch '^(?:--repo=.+|-R.+)$') { $i++ }
            else { return 'unknown' }
        }
        if ($i -ge $Tokens.Count) { return 'unknown' }
        if ($expected -eq 'pr') {
            if ($Tokens[$i] -cne 'pr') { return 'unknown' }
            $i++
            continue
        }
        if ($Tokens[$i] -ceq 'merge') { return 'merge' }
        if ($Tokens[$i] -cin @('comment','edit','view','list','diff','checks','review','status','create','close','reopen','ready','lock','unlock','checkout','update-branch')) {
            return 'nonmerge'
        }
    }
    return 'unknown'
}

function Get-MergeIntent([string]$Text) {
    $projection = $Text -replace '(?:\\|\x60)\r?\n', ''
    $literal = Get-LiteralIntentSegments $projection
    $segments = if ($null -ne $literal) { $literal.Segments } else { @([pscustomobject]@{ Tokens = @(); Text = $projection }) }
    $cliCount = 0; $graphCount = 0; $api = $false
    $raw = [System.Collections.Generic.List[System.Text.RegularExpressions.Match]]::new()
    $limit = [TimeSpan]::FromSeconds(2)
    # The fallback is a bounded flag/value grammar, not arbitrary prose
    # between subcommands. Its matches are only evidence of possible intent.
    $cliPattern = '(?i)(?<![\w.-])gh(?:\.exe)?[ \t]+(?:-[^\s;|&]+(?:[ \t]+(?!pr\b)[^\s;|&]+)?[ \t]+)*pr[ \t]+(?:-[^\s;|&]+(?:[ \t]+(?!merge\b)[^\s;|&]+)?[ \t]+)*merge\b'
    # Placeholder segments are executable gh API syntax but are not literal
    # repository identities and must never authorize a merge.
    $restPattern = '(?i)repos/(?<repo>[\w.{}-]+/[\w.{}-]+)/pulls/(?<pr>\d+|[{][^}/]+[}])/merge\b'
    foreach ($segment in $segments) {
        $kind = Get-LiteralGhPrKind $segment.Tokens
        if ($kind -eq 'merge') { $cliCount++; continue }
        if ($kind -eq 'nonmerge') { continue }
        $probe = $segment.Text -replace '[\x22\x27]', ''
        $cliCount += [regex]::Matches($probe, $cliPattern, [Text.RegularExpressions.RegexOptions]::None, $limit).Count
        $matches = [regex]::Matches($probe, $restPattern, [Text.RegularExpressions.RegexOptions]::None, $limit)
        foreach ($match in $matches) { $raw.Add($match) }
        if ($matches.Count -and $probe -match '(?i)(?<![\w.-])gh(?:\.exe)?\s+api\b') { $api = $true }
        $graphCount += [regex]::Matches($probe, '(?i)\b(?:mergePullRequest|enablePullRequestAutoMerge|enableAutoMerge)\b').Count
    }
    return [pscustomobject]@{
        CliCount = $cliCount; Raw = $raw.ToArray(); GraphCount = $graphCount
        IsApi = $api; Compound = ($null -ne $literal -and @($literal.Segments).Count -gt 1)
    }
}
