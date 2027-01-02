#Requires -Version 7
<#
.SYNOPSIS
    PreToolUse guard: PR title/description writes must pass lint-pr-description.ps1 before they reach GitHub.

.DESCRIPTION
    github-create-pr step 9a makes lint-pr-description.ps1 a mandatory pre-publication gate, but only the skill text
    asked for it; an agent that ran `gh pr create` / `gh pr edit` directly published unchecked text. This hook closes
    that path for Bash/PowerShell commands. It adds no rules of its own: the verdict is the canonical linter's.

      * `gh pr create` and a `gh pr edit` that changes the title or body must be one literal command in its own tool
        call, with a literal `--title` and either a literal `--body` or `--body-file <path>`. Both are required on
        edit too, so the pair that ends up on GitHub is checked together.
      * `--fill*`, `--web`, `--editor`, `--template`, `--body-file -` and shell expansion are refused: their text is
        not known before it is published.
      * Writing a PR title/body through `gh api` (REST pulls, GraphQL createPullRequest/updatePullRequest) is refused;
        use gh pr create/edit so the text can be checked.
      * The linter runs with -FailOnFindings. Private identifiers: the head branch named by the command (or the
        current branch) plus the host-side PR_LINT_PRIVATE_IDENTIFIERS (comma/semicolon separated). A linter that
        cannot run denies the command.

    Output contract (PreToolUse): '{}' to allow, a permissionDecision=deny JSON otherwise. Never a write.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Allow { Write-Output '{}'; exit 0 }
$cloudWay = 'In a cloud session, where gh pr is refused, open the pull request with .github/scripts/create-pull-request.ps1 (-Repository, -Head, -Base, -Title, -BodyFile); it runs the same lint first.'
function Write-Deny([string]$Reason) {
    [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'deny'
            permissionDecisionReason = "guard-pr-description: $Reason $cloudWay"
        }
    } | ConvertTo-Json -Compress -Depth 6
    exit 0
}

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

# Literal subset shared with guard-pr-merge-ci-gate.ps1: bare words, '...' and "..." without expansion.
function Get-LiteralTokens([string]$Text) {
    $tokenRx = [regex]'\G(?:(?<bare>[A-Za-z0-9_./:@=,+%#~\\-]+)|''(?<single>[^'']*)''|"(?<double>[^"$\x60\\]*)")(?=[ \t]|\z)'
    $Text = $Text.Trim()
    $tokens = [System.Collections.Generic.List[string]]::new()
    $position = 0
    while ($position -lt $Text.Length) {
        $match = $tokenRx.Match($Text, $position)
        if (-not $match.Success -or $match.Index -ne $position) { return $null }
        if ($match.Groups['bare'].Success) { $tokens.Add($match.Groups['bare'].Value) }
        elseif ($match.Groups['single'].Success) { $tokens.Add($match.Groups['single'].Value) }
        else { $tokens.Add($match.Groups['double'].Value) }
        $position += $match.Length
        while ($position -lt $Text.Length -and $Text[$position] -in @([char]32, [char]9)) { $position++ }
    }
    return $tokens.ToArray()
}

# Anchored at a command position so prose that merely mentions the command (commit messages, searches) is ignored.
$intentPattern = '(?im)(?:^\s*|[;&|(]\s*)gh(?:\.exe)?\s+(?:(?:-R|--repo)(?:\s+|=)\S+\s+)?pr\s+(?:(?:-R|--repo)(?:\s+|=)\S+\s+)?(?<sub>create|edit|new)\b'
$apiWritePattern = '(?ims)(?:^\s*|[;&|(]\s*)gh(?:\.exe)?\s+api\b.*(?:\b(?:createPullRequest|updatePullRequest)\b|/pulls(?:/\d+)?\b.*(?:^|\s)-(?:f|F|-field|-raw-field)\s+[\x22\x27]?(?:title|body)=)'

try {
    if (-not [Console]::IsInputRedirected) { Write-Allow }
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Write-Allow }
    $payload = $raw | ConvertFrom-Json -Depth 30
    $command = Get-CommandText $payload.tool_input
    if ([string]::IsNullOrWhiteSpace($command)) { $command = Get-CommandText $payload.toolArgs }
    if ([string]::IsNullOrWhiteSpace($command)) { Write-Allow }
    $cwd = if ($payload.cwd) { [string]$payload.cwd } else { (Get-Location).Path }

    $projection = $command -replace '(?:\\|\x60)\r?\n', ' '
    if ([regex]::IsMatch($projection, $apiWritePattern)) {
        Write-Deny 'PR title/body writes through gh api cannot be checked. Use gh pr create/edit with a literal --title and --body-file so lint-pr-description.ps1 can run first.'
    }
    # Whole-command, fail-closed check. Shell splitting is not reproduced here (quotes may hide separators and line
    # breaks), so a command that runs gh api anywhere, names a pull request endpoint anywhere and carries a title/body
    # field or an --input payload anywhere is refused, whatever the argument order, quoting or option form. A rare
    # unrelated combination in one command is refused too; split it into separate tool calls.
    if ($projection -match '(?i)(?:^|[\s;&|(])gh(?:\.exe)?\s+api\b') {
        $prEndpoint = $projection -match '(?i)(?:^|[\s"''/=])(?:repos/[^/\s"'']+/[^/\s"'']+/)?pulls(?:/\d+)?(?=[\s"''?;&|)]|$)'
        $textField = $projection -match '(?i)(?:^|\s)(?:-f|-F|--field|--raw-field)(?:\s+|=)[\x22\x27]?(?:title|body)='
        $anyInput = $projection -match '(?:^|\s)--input(?:\s|=)'
        if ($prEndpoint -and $textField) {
            Write-Deny 'PR title/body writes through gh api cannot be checked. Use gh pr create/edit with a literal --title and --body-file so lint-pr-description.ps1 can run first.'
        }
        if ($prEndpoint -and $anyInput) {
            Write-Deny 'A pull request write through gh api --input cannot be inspected. Use gh pr create/edit with a literal --title and --body-file.'
        }
    }
    # GraphQL payload files are read; stdin cannot be read and is refused.
    foreach ($segment in ($projection -split '[;&|\r\n]')) {
        if ($segment -notmatch '(?i)^\s*\(?\s*gh(?:\.exe)?\s+api\b') { continue }
        $inputMatch = [regex]::Match($segment, '(?:^|\s)--input(?:\s+|=)(?<f>"[^"]*"|''[^'']*''|\S+)')
        if (-not $inputMatch.Success) { continue }
        $inputFile = $inputMatch.Groups['f'].Value.Trim('"', "'")
        if ($segment -match '(?i)/pulls(?:/\d+)?(?=[\s"''?]|$)') {
            Write-Deny 'A pull request write through gh api --input cannot be inspected. Use gh pr create/edit with a literal --title and --body-file.'
        }
        if ($segment -match '(?i)\bgraphql\b') {
            if ($inputFile -eq '-') { Write-Deny 'gh api graphql --input - (stdin) cannot be inspected for pull request writes; pass the query in a file or with -f.' }
            $inputPath = if ([IO.Path]::IsPathRooted($inputFile)) { $inputFile } else { Join-Path $cwd $inputFile }
            if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) { Write-Deny "gh api --input file not found, so it cannot be inspected: $inputFile" }
            if ((Get-Content -LiteralPath $inputPath -Raw) -match '\b(?:createPullRequest|updatePullRequest)\b') {
                Write-Deny 'PR title/body writes through gh api graphql cannot be checked. Use gh pr create/edit with a literal --title and --body-file.'
            }
        }
    }
    $intents = [regex]::Matches($projection, $intentPattern)
    if ($intents.Count -eq 0) { Write-Allow }

    $tokens = Get-LiteralTokens $projection
    if ($intents.Count -ne 1 -or $null -eq $tokens -or $tokens.Count -lt 3 -or $tokens[0] -notin @('gh', 'gh.exe')) {
        # A gh pr edit that touches neither title nor body is out of scope even when it is not literal.
        if ($intents.Count -eq 1 -and $intents[0].Groups['sub'].Value -ieq 'edit' -and
            $projection -notmatch '(?i)(?:^|\s)(?:--title|--body|--body-file)(?:\s|=|$)' -and
            $projection -cnotmatch '(?:^|\s)-[tbF]') { Write-Allow }
        Write-Deny 'Run gh pr create/edit as one literal command in its own tool call (no variables, pipes or chaining), with a literal --title and --body-file <path>, so lint-pr-description.ps1 can check the text.'
    }

    $sub = $intents[0].Groups['sub'].Value.ToLowerInvariant()
    $title = $null; $body = $null; $bodyFile = $null; $head = $null
    for ($i = 1; $i -lt $tokens.Count; $i++) {
        $t = $tokens[$i]; $value = $null; $name = $t
        if ($t -match '^(--[\w-]+)=(.*)$') { $name = $Matches[1]; $value = $Matches[2] }
        # Attached short-option values (-t=Title, -tTitle, -F=file, -Hbranch) are the same options as the spaced form.
        elseif ($t -cmatch '^(-[tbFH])=?(.+)$') { $name = $Matches[1]; $value = $Matches[2] }
        $needsValue = $name -cin @('--title', '-t', '--body', '-b', '--body-file', '-F', '--head', '-H')
        if ($needsValue -and $null -eq $value) {
            if ($i + 1 -ge $tokens.Count) { Write-Deny "Option $name has no value." }
            $i++; $value = $tokens[$i]
        }
        switch -CaseSensitive ($name) {
            { $_ -cin @('--title', '-t') } { $title = $value }
            { $_ -cin @('--body', '-b') } { $body = $value }
            { $_ -cin @('--body-file', '-F') } { $bodyFile = $value }
            { $_ -cin @('--head', '-H') } { $head = $value }
            { $_ -cin @('--fill', '--fill-first', '--fill-verbose', '-f', '--web', '-w', '--editor', '-e', '--template', '-T', '--recover') } {
                Write-Deny "$name publishes text that is not known before the command runs. Pass a literal --title and --body-file instead."
            }
        }
    }

    $changesText = $null -ne $title -or $null -ne $body -or $null -ne $bodyFile
    if ($sub -eq 'edit' -and -not $changesText) { Write-Allow }
    if ($null -ne $body -and $null -ne $bodyFile) { Write-Deny 'Pass either --body or --body-file, not both.' }
    if ([string]::IsNullOrWhiteSpace($title) -or ($null -eq $body -and $null -eq $bodyFile)) {
        Write-Deny "gh pr $sub must carry both a literal --title and --body/--body-file (on edit too), so the published pair is linted together."
    }
    if ($null -ne $bodyFile) {
        if ($bodyFile -eq '-') { Write-Deny '--body-file - (stdin) cannot be checked; write the body to a file.' }
        $path = if ([IO.Path]::IsPathRooted($bodyFile)) { $bodyFile } else { Join-Path $cwd $bodyFile }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Write-Deny "Body file not found: $bodyFile" }
        $body = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    }

    $ids = [System.Collections.Generic.List[string]]::new()
    $hostIds = [Environment]::GetEnvironmentVariable('PR_LINT_PRIVATE_IDENTIFIERS')
    if ($hostIds) { foreach ($id in ($hostIds -split '[,;]')) { if ($id.Trim()) { $ids.Add($id.Trim()) } } }
    if ([string]::IsNullOrWhiteSpace($head)) {
        $head = [string](git -C $cwd branch --show-current 2>$null)
    }
    if ($head -and $head.Trim() -notin @('main', 'master', 'dev', 'develop')) { $ids.Add($head.Trim()) }

    $linter = Join-Path $PSScriptRoot 'lint-pr-description.ps1'
    if (-not (Test-Path -LiteralPath $linter -PathType Leaf)) { Write-Deny 'lint-pr-description.ps1 is missing; PR text cannot be checked. Run Agent Sync: it installs this script.' }
    $output = & pwsh -NoProfile -NonInteractive -Command {
        param($l, $t, $b, $p) & $l -Title $t -Body $b -PrivateIdentifiers $p -FailOnFindings
    } -args $linter, $title, $body, $ids.ToArray() 2>&1
    $exit = $LASTEXITCODE
    $verdict = $null
    try { $verdict = ($output -join "`n") | ConvertFrom-Json -Depth 6 } catch { Write-Verbose "Ignored: $_" }
    if ($exit -eq 0 -and $null -ne $verdict -and $verdict.status -eq 'CLEAN') { Write-Allow }
    if ($null -eq $verdict) { Write-Deny 'lint-pr-description.ps1 produced no verdict; PR text was not published.' }
    $summary = (@($verdict.findings) | ForEach-Object { "$($_.rule)@$($_.location)" }) -join ', '
    Write-Deny "lint-pr-description.ps1 found $($verdict.findingCount) issue(s): $summary. Rewrite per github-create-pr/references/pr-style.md and retry."
}
catch {
    Write-Deny "PR description check could not run: $($_.Exception.Message)"
}
