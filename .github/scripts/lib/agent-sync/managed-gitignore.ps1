<#
.SYNOPSIS
    Managed .gitignore blocks and forbidden local artifacts in a client repository.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

# The first marker of each list is written; the others are older spellings that are recognised and replaced.
$syncedIgnoreBegin = @('# BEGIN synced-agent-assets', '# BEGIN synced-copilot-assets')
$syncedIgnoreEnd = @('# END synced-agent-assets', '# END synced-copilot-assets')
$transientIgnoreBegin = @('# BEGIN transient-agent-artifacts', '# BEGIN transient-copilot-artifacts')
$transientIgnoreEnd = @('# END transient-agent-artifacts', '# END transient-copilot-artifacts')

function Get-ManagedGitignoreSpans {
    <#
        Line ranges of the managed blocks of one kind. A marker without its partner, or a block inside a block,
        leaves no way to tell sync's lines from the owner's, so it is an error.
    #>
    param([string[]]$Lines, [string[]]$BeginMarkers, [string[]]$EndMarkers)

    $start = -1
    for ($index = 0; $index -lt $Lines.Count; $index++) {
        if ($Lines[$index] -in $BeginMarkers) {
            if ($start -ge 0) { throw ".gitignore line $($index + 1): a second '$($Lines[$index])' before the block closed. Nothing was changed; repair the markers." }
            $start = $index
        } elseif ($Lines[$index] -in $EndMarkers) {
            if ($start -lt 0) { throw ".gitignore line $($index + 1): '$($Lines[$index])' without its begin marker. Nothing was changed; repair the markers." }
            [pscustomobject]@{ Start = $start; End = $index }
            $start = -1
        }
    }
    if ($start -ge 0) { throw ".gitignore line $($start + 1): '$($Lines[$start])' is never closed. Nothing was changed; repair the markers." }
}

function Assert-ManagedGitignoreMarkers {
    <# Run before the first write of a sync. #>
    param([string]$Root, [string[]]$BlockedPatterns = @())

    $path = Join-Path $Root '.gitignore'
    if (-not (Test-Path -LiteralPath $path)) { return }
    $lines = @(Get-Content -LiteralPath $path -Encoding UTF8)
    foreach ($blockedPattern in $BlockedPatterns) {
        if ($lines -contains $blockedPattern) {
            throw ".gitignore contains blocked broad pattern '$blockedPattern'. Use exact synced file paths only."
        }
    }
    $spans = @(Get-ManagedGitignoreSpans -Lines $lines -BeginMarkers $syncedIgnoreBegin -EndMarkers $syncedIgnoreEnd) +
        @(Get-ManagedGitignoreSpans -Lines $lines -BeginMarkers $transientIgnoreBegin -EndMarkers $transientIgnoreEnd)
    $closedAt = -1
    foreach ($span in ($spans | Sort-Object Start)) {
        if ($span.Start -le $closedAt) { throw ".gitignore line $($span.Start + 1): this managed block overlaps another one. Nothing was changed; repair the markers." }
        $closedAt = $span.End
    }
}

function Update-ManagedGitignoreBlock {
    <#
        Puts $Entries where the managed block already is, or appends it; every other line keeps its place and the
        file keeps its line ending. Nothing is written with -DryRun.
    #>
    param([string]$Path, [string[]]$Existing, [string[]]$BeginMarkers, [string[]]$EndMarkers, [string[]]$Entries)

    $spans = @(Get-ManagedGitignoreSpans -Lines $Existing -BeginMarkers $BeginMarkers -EndMarkers $EndMarkers)
    $managed = @($BeginMarkers[0]) + @($Entries) + @($EndMarkers[0])
    $next = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $Existing.Count; $index++) {
        $span = $spans | Where-Object { $index -ge $_.Start -and $index -le $_.End } | Select-Object -First 1
        if (-not $span) { $next.Add($Existing[$index]); continue }
        if ($span.Start -eq $spans[0].Start -and $index -eq $span.Start) { $next.AddRange([string[]]$managed) }
    }
    if ($spans.Count -eq 0) {
        if ($next.Count -gt 0 -and $next[$next.Count - 1] -ne '') { $next.Add('') }
        $next.AddRange([string[]]$managed)
    }

    if (-not $DryRun) {
        $newLine = "`r`n"
        if (Test-Path -LiteralPath $Path) {
            $text = [IO.File]::ReadAllText($Path)
            if ($text.Contains("`n") -and -not $text.Contains("`r`n")) { $newLine = "`n" }
        }
        Write-AllLinesUtf8WithRetry -Path $Path -Lines @($next) -NewLine $newLine
    }
}

function Set-ExactGitignoreEntries {
    param(
        [string]$Root,
        [string[]]$RelativePaths,
        [string[]]$ExcludePattern,
        # A scoped sync owns only the entries inside its scope. Empty means a full sync.
        [string[]]$Scope = @()
    )

    $gitignorePath = Join-Path $Root '.gitignore'
    $existing = @()
    if (Test-Path -LiteralPath $gitignorePath) {
        $existing = @(Get-Content -LiteralPath $gitignorePath -Encoding UTF8)
    }

    $literalExcludes = @(foreach ($pattern in $ExcludePattern) { [regex]::Escape($pattern) })
    $entries = @(foreach ($relativePath in $RelativePaths) {
        if (-not (Test-AnyPatternMatch -Value $relativePath -Patterns $literalExcludes)) { '/' + (Convert-ToRepoRelativePath -Path $relativePath) }
    })

    if ($Scope.Count -gt 0) {
        $kept = foreach ($span in @(Get-ManagedGitignoreSpans -Lines $existing -BeginMarkers $syncedIgnoreBegin -EndMarkers $syncedIgnoreEnd)) {
            for ($index = $span.Start + 1; $index -lt $span.End; $index++) {
                if ($existing[$index] -and -not (Test-PathInSyncScope -Path $existing[$index].TrimStart('/') -Scope $Scope)) { $existing[$index] }
            }
        }
        $entries = @($entries) + @($kept)
    }
    $entries = @($entries | Sort-Object -Unique)

    Update-ManagedGitignoreBlock -Path $gitignorePath -Existing $existing -BeginMarkers $syncedIgnoreBegin -EndMarkers $syncedIgnoreEnd -Entries $entries

    return $entries.Count
}

function Set-TransientCopilotArtifactGitignoreEntries {
    param([string]$Root, [string[]]$AdditionalEntries = @())

    $gitignorePath = Join-Path $Root '.gitignore'
    $entries = @(
        '*_HANDOFF*.md',
        '*_PROMPT*.md',
        '*_PROMT*.md',
        'CODE_REVIEW_HANDOFF_*.md',
        '/.sdlc/status.json',
        '**/.sdlc/status.json',
        '/.sdlc/operations/',
        '/.sdlc/operations/**',
        '**/.sdlc/operations/**',
        '/.sdlc/logs/',
        '/.sdlc/logs/**',
        '**/.sdlc/logs/**',
        '/.sdlc.lock',
        '**/.sdlc.lock',
        # ClickUp runtime state. The token especially: it is a workspace-wide
        # personal credential, and a repo that ignores status.json but not this
        # commits it on the first 'git add .sdlc'.
        '/.sdlc/clickup-config.json',
        '**/.sdlc/clickup-config.json',
        '/.sdlc/clickup-config.template.json',
        '**/.sdlc/clickup-config.template.json',
        '/.sdlc/clickup-token',
        '**/.sdlc/clickup-token',
        '/.sdlc/clickup-migration-map.json',
        '**/.sdlc/clickup-migration-map.json',
        # tools-fix runtime state: where this machine's CopilotTools checkout
        # lives, and the resume records for in-flight fixes. Both are per-machine
        # and per-session, so they are noise in every client repo that syncs.
        # The directory form is what background dispatch writes (one file per
        # issue, since two open repairs in one session is ordinary now); the flat
        # file is the pre-dispatch layout, kept so a repo synced before the change
        # does not start tracking a leftover.
        '/.sdlc/agenttools-source.json',
        '**/.sdlc/agenttools-source.json',
        # Legacy pre-rename filename. Kept alongside the renamed pattern above so
        # a target still holding the old marker file from before the rename does
        # not have it surface to Git after a sync during the migration window.
        '/.sdlc/copilottools-source.json',
        '**/.sdlc/copilottools-source.json',
        '/.sdlc/tools-fix/',
        '**/.sdlc/tools-fix/',
        '/.sdlc/tools-fix.json',
        '**/.sdlc/tools-fix.json',
        # The lock every non-dry-run sync writes (revision + runtime-layer hash).
        # It is generated per machine and PreservePattern keeps later syncs from
        # deleting it, so without an ignore rule it is a permanent untracked file.
        # Only the lock is ignored: .copilottools/config.json is a hand-authored
        # hand-authored runtime configuration stays trackable.
        '/.copilottools/asset-lock.json'
    )
    # Built-in and source/runtime-manifest patterns overlap. Emit each once.
    $seenIgnoreEntries = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $entries = @((@($entries) + @($AdditionalEntries | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    })) | Where-Object { $seenIgnoreEntries.Add([string]$_) })

    $existing = @()
    if (Test-Path -LiteralPath $gitignorePath) {
        $existing = @(Get-Content -LiteralPath $gitignorePath -Encoding UTF8)
    }

    Update-ManagedGitignoreBlock -Path $gitignorePath -Existing $existing -BeginMarkers $transientIgnoreBegin -EndMarkers $transientIgnoreEnd -Entries $entries

    return $entries.Count
}

function Get-ForbiddenCopilotArtifacts {
    param([string]$Root)

    $patterns = @(
        '*_HANDOFF*.md',
        '*_PROMPT*.md',
        '*_PROMT*.md',
        'CODE_REVIEW_HANDOFF_*.md'
    )

    $files = New-Object System.Collections.Generic.List[string]
    foreach ($pattern in $patterns) {
        Get-ChildItem -LiteralPath $Root -File -Recurse -Filter $pattern -ErrorAction SilentlyContinue |
            Where-Object {
                $_.FullName -notmatch '\\\.git\\' -and $_.FullName -notmatch '\\node_modules\\'
            } |
            ForEach-Object {
                $relative = Get-RelativePath -Root $Root -Path $_.FullName
                $files.Add((Convert-ToRepoRelativePath -Path $relative))
            }
    }

    return @($files | Sort-Object -Unique)
}

function Get-NestedSdlcStatusFiles {
    param([string]$Root)

    $rootStatus = [System.IO.Path]::GetFullPath((Join-Path $Root '.sdlc/status.json'))
    $files = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $Root -File -Recurse -Filter 'status.json' -ErrorAction SilentlyContinue |
        Where-Object {
            $_.FullName -notmatch '\\\.git\\' -and
            $_.FullName -notmatch '\\node_modules\\' -and
            ($_.FullName -replace '/', '\') -match '\\\.sdlc\\status\.json$' -and
            ([System.IO.Path]::GetFullPath($_.FullName) -ne $rootStatus)
        } |
        ForEach-Object {
            $relative = Get-RelativePath -Root $Root -Path $_.FullName
            $files.Add((Convert-ToRepoRelativePath -Path $relative))
        }

    return @($files | Sort-Object -Unique)
}
