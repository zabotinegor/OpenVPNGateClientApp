<#
.SYNOPSIS
    Models the directory changes that decide which repository later segments act on.

.DESCRIPTION
    Dot-sourced by protect-agent-git-command.ps1; not an entry point.
#>

function Get-ChangedWorkingDirectory {
    param([string]$Segment, [string]$FallbackPath, [bool]$CallOperator = $false)

    # Track every supported literal PowerShell location command, not just
    # cd/chdir: Set-Location and sl are equivalent ways to change the directory.
    # Push/Pop-Location (including pushd/popd) change location stack state that
    # is not modeled here; explicitly reject them instead of checking later git
    # mutations against the wrong checkout.
    # Parse only one static path token. This is deliberately a small
    # character scanner rather than a backtracking regex: the guard must stay
    # bounded even when it receives hostile input. Path expansion is intentionally
    # not performed: ~ and environment-variable forms ($HOME, $env:USERPROFILE,
    # etc.) are never evaluated, so attacker-controlled shell state is not
    # consulted. They are not rejected by an explicit check either: they are
    # treated as literal names, which normally do not exist as directories, so
    # the fallback path below is kept. Callers must provide a literal,
    # already-resolved directory.
    $trimmed = $Segment.Trim()
    $length = $trimmed.Length
    $i = 0
    while ($i -lt $length -and [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
    # The command's spelling is not its identity in PowerShell. A single '&'
    # invokes static quoted names and parenthesized literal strings; a module
    # qualification can also select the built-in location cmdlet. Parse the
    # bounded, purely literal subset without evaluating PowerShell expressions.
    # Everything else after '&' is opaque and must fail closed: it could invoke
    # Set-Location, a script that changes location, or Git itself.
    $verb = $null
    if ($CallOperator -and -not $script:bashSyntax) {
        $remainder = $trimmed.Substring($i)
        $literal = [regex]::Match($remainder, '^\(\s*(["''])([A-Za-z][A-Za-z0-9_.\\-]*)\1\s*\)(?=\s|$)')
        if (-not $literal.Success) {
            $literal = [regex]::Match($remainder, '^(["''])([A-Za-z][A-Za-z0-9_.\\-]*)\1(?=\s|$)')
        }
        if ($literal.Success) {
            $verb = $literal.Groups[2].Value
            $i += $literal.Length
        }
    }
    if ($null -eq $verb) {
        $verbStart = $i
        while ($i -lt $length -and -not [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
        $verb = $trimmed.Substring($verbStart, $i - $verbStart)
    }
    $verb = $verb.ToLowerInvariant()
    if ($script:bashSyntax -and $verb -in @('builtin', 'command')) {
        # Bash executes cd in the CURRENT shell through these static wrappers.
        # Treating "builtin" or "command" as an unrelated command allowed the
        # following git mutation to run in a different, protected checkout.
        # Unmodeled wrapper targets and options fail closed; they may execute
        # other cwd-changing builtins, source/eval, or Git with unknown effects.
        while ($i -lt $length -and [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
        if ($i -ge $length) {
            return [pscustomobject]@{ Matched = $true; Valid = $false; Path = $null }
        }
        $wrappedStart = $i
        while ($i -lt $length -and -not [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
        $verb = $trimmed.Substring($wrappedStart, $i - $wrappedStart).ToLowerInvariant()
        if ($verb -notin @('cd', 'chdir')) {
            return [pscustomobject]@{ Matched = $true; Valid = $false; Path = $null }
        }
    }
    $locationVerbs = if ($script:bashSyntax) {
        @('cd', 'chdir', 'pushd', 'popd')
    } else {
        @('cd', 'chdir', 'sl', 'set-location', 'pushd', 'push-location', 'popd', 'pop-location')
    }
    # Unqualified aliases and the actual built-in Management module have
    # deterministic location behavior. An unfamiliar module defining a command
    # with the same basename is opaque, so block rather than guess.
    if (-not $script:bashSyntax -and $verb -match '^(?<module>[a-z][a-z0-9_.-]*)\\(?<name>set-location|push-location|pop-location)$') {
        if ($Matches['module'] -ne 'microsoft.powershell.management') {
            return [pscustomobject]@{ Matched = $true; Valid = $false; Path = $null }
        }
        $verb = $Matches['name']
    }
    if ($verb -notin $locationVerbs) {
        if ($CallOperator) {
            return [pscustomobject]@{ Matched = $true; Valid = $false; Path = $null }
        }
        return $null
    }

    $result = [pscustomobject]@{ Matched = $true; Valid = $false; Path = $null }
    $literalLocationPath = $false
    # A directory stack requires tracking nested pushes and pops across segments.
    # Reject unmodeled stack operations fail-closed in both shell modes.
    if ($verb -in @('pushd', 'push-location', 'popd', 'pop-location')) { return $result }

    while ($i -lt $length -and [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
    # Allow the two unambiguous named parameters for PowerShell location changes.
    # Other switches (e.g. -StackName) could change location without a literal
    # path and must be rejected rather than treated as a directory name.
    if (-not $script:bashSyntax -and $i -lt $length -and $trimmed[$i] -eq '-') {
        $parameterStart = $i
        while ($i -lt $length -and -not [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
        $parameter = $trimmed.Substring($parameterStart, $i - $parameterStart)
        if ($parameter -notin @('-Path', '-LiteralPath')) { return $result }
        $literalLocationPath = ($parameter -eq '-LiteralPath')
        while ($i -lt $length -and [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
        if ($i -ge $length) { return $result }
    }
    if ($i -ge $length) {
        # A bare cd/chdir has one fixed meaning in bash and PowerShell 7: go to the user's home
        # directory. Resolve it from the account profile (never from a path the command could
        # have shaped) and refuse the shortcut whenever the command text touches a home-defining
        # variable, because then the real destination could differ from the one judged here.
        # Only actual variable references/assignments can alter bare cd's home resolution.
        # Ordinary paths (/home/...), prose, and commit messages containing "home" must not match.
        if ($normalized -match '(?i)(?:\$(?:env:)?(?:HOME|USERPROFILE|HOMEDRIVE|HOMEPATH)\b|\$\{(?:env:)?(?:HOME|USERPROFILE|HOMEDRIVE|HOMEPATH)\}|%(?:HOME|USERPROFILE|HOMEDRIVE|HOMEPATH)%|\b(?:HOME|USERPROFILE|HOMEDRIVE|HOMEPATH)\s*=)') { return $result }
        $homePath = [Environment]::GetFolderPath('UserProfile')
        $result.Valid = $true
        $result.Path = if (-not [string]::IsNullOrWhiteSpace($homePath) -and (Test-Path -LiteralPath $homePath -PathType Container)) { $homePath } else { $FallbackPath }
        return $result
    }

    $tokenStart = $i
    $quote = $null
    $hasTokenText = $false
    $maxTokenLength = 4096
    while ($i -lt $length) {
        if (($i - $tokenStart) -ge $maxTokenLength) { return $result }
        $ch = $trimmed[$i]

        if ($null -eq $quote) {
            if ([char]::IsWhiteSpace($ch)) { break }
            if (($ch -eq '`' -and -not $script:bashSyntax) -or ($ch -eq '\' -and $script:bashSyntax)) {
                if (($i + 1) -ge $length) { return $result }
                $hasTokenText = $true
                $i += 2
                continue
            }
            if ($ch -eq '`' -and $script:bashSyntax) { return $result }
            if ($ch -eq "'" -or $ch -eq '"') {
                $quote = $ch
                $hasTokenText = $true
                $i++
                continue
            }
            $hasTokenText = $true
            $i++
            continue
        }

        if ($quote -eq "'") {
            if ($ch -eq "'") { $quote = $null }
            $hasTokenText = $true
            $i++
            continue
        }

        if (($ch -eq '`' -and -not $script:bashSyntax) -or ($ch -eq '\' -and $script:bashSyntax)) {
            if (($i + 1) -ge $length) { return $result }
            $hasTokenText = $true
            $i += 2
            continue
        }
        if ($ch -eq '"') { $quote = $null }
        $hasTokenText = $true
        $i++

        if (($i - $tokenStart) -gt $maxTokenLength) { return $result }
    }

    if ($null -ne $quote -or -not $hasTokenText -or ($i - $tokenStart) -gt $maxTokenLength) {
        return $result
    }

    # Anything after the one path token is an ambiguity, including a second
    # argument. Reject it instead of letting the later git segment inherit an
    # accidentally guessed directory.
    while ($i -lt $length -and [char]::IsWhiteSpace($trimmed[$i])) { $i++ }
    if ($i -lt $length) { return $result }

    $rawToken = $trimmed.Substring($tokenStart, $i - $tokenStart)
    # Bash 'cd -' means OLDPWD, not a literal directory named '-'. Without
    # tracking OLDPWD across segments, a subsequent Git mutation could be
    # checked against the wrong checkout. Reject this special form fail-closed.
    if ($script:bashSyntax -and (ConvertFrom-BashPathToken -Value $rawToken) -eq '-') {
        return $result
    }
    if ($rawToken -match '^\s*["'']?~' -or $rawToken.Contains('$')) {
        return $result
    }
    $candidate = Resolve-TargetToken -Value $rawToken -BaseDir $FallbackPath
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        return $result
    }
    # Set-Location -Path, cd and sl expand wildcard paths before changing cwd.
    # Literal Test-Path would miss the expanded checkout and incorrectly judge
    # later git commands against the previous feature branch. Conservatively
    # reject unmodeled wildcard expansion, including Bash globs. -LiteralPath
    # has no wildcard expansion, so valid literal bracket paths still work.
    if (-not $literalLocationPath -and $candidate.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
        return $result
    }

    # A literal directory that does not exist is a runtime failure of cd, not
    # malformed guard input. The shell keeps the current directory, so retain
    # the fallback path and let later git segments be judged there. Expansion
    # forms such as ~ and $HOME are never expanded; as literal names they
    # normally fail this same existence check and take the fallback path too.
    if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
        $result.Valid = $true
        $result.Path = $FallbackPath
        return $result
    }

    $result.Valid = $true
    $result.Path = $candidate
    return $result
}
