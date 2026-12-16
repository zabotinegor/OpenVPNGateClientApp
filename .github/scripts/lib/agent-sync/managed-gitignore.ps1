<#
.SYNOPSIS
    Managed .gitignore blocks and forbidden local artifacts in a client repository.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

function Update-ManagedGitignoreBlock {
    <#
        Replaces the managed block with $Entries; nothing is written with -DryRun. The first marker of each
        list is written, the others are older spellings that are recognised and replaced.
    #>
    param([string]$Path, [string[]]$Existing, [string[]]$BeginMarkers, [string[]]$EndMarkers, [string[]]$Entries)

    $next = New-Object System.Collections.Generic.List[string]
    $insideManagedBlock = $false
    foreach ($line in $Existing) {
        if ($line -in $BeginMarkers) {
            $insideManagedBlock = $true
            # Drop the separator blank line(s) a previous sync added before the
            # block, so re-syncs do not accumulate blank lines mid-file.
            while ($next.Count -gt 0 -and $next[$next.Count - 1] -eq '') {
                $next.RemoveAt($next.Count - 1)
            }
            continue
        }

        if ($insideManagedBlock) {
            if ($line -in $EndMarkers) {
                $insideManagedBlock = $false
            }
            continue
        }

        $next.Add($line)
    }

    if (-not $DryRun) {
        while ($next.Count -gt 0 -and $next[$next.Count - 1] -eq '') {
            $next.RemoveAt($next.Count - 1)
        }

        $next.Add('')
        $next.Add($BeginMarkers[0])
        foreach ($entry in $Entries) {
            $next.Add($entry)
        }
        $next.Add($EndMarkers[0])

        Write-AllLinesUtf8WithRetry -Path $Path -Lines @($next)
    }
}

function Set-ExactGitignoreEntries {
    param(
        [string]$Root,
        [string[]]$RelativePaths,
        [string[]]$ExcludePattern,
        [string[]]$BlockedPatterns = @()
    )

    $gitignorePath = Join-Path $Root '.gitignore'
    $beginMarkers = @('# BEGIN synced-agent-assets', '# BEGIN synced-copilot-assets')
    $endMarkers = @('# END synced-agent-assets', '# END synced-copilot-assets')
    $existing = @()
    if (Test-Path -LiteralPath $gitignorePath) {
        $existing = @(Get-Content -LiteralPath $gitignorePath -Encoding UTF8)
    }

    foreach ($blockedPattern in $BlockedPatterns) {
        if ($existing -contains $blockedPattern) {
            throw ".gitignore contains blocked broad pattern '$blockedPattern'. Use exact synced file paths only."
        }
    }

    $entries = $RelativePaths |
        Where-Object {
            $relativePath = $_
            (@($ExcludePattern | Where-Object { $relativePath -match [regex]::Escape($_) }).Count -eq 0)
        } |
        ForEach-Object { '/' + (Convert-ToRepoRelativePath -Path $_) } |
        Sort-Object -Unique

    Update-ManagedGitignoreBlock -Path $gitignorePath -Existing $existing -BeginMarkers $beginMarkers -EndMarkers $endMarkers -Entries $entries

    return $entries.Count
}

function Set-TransientCopilotArtifactGitignoreEntries {
    param([string]$Root, [string[]]$AdditionalEntries = @())

    $gitignorePath = Join-Path $Root '.gitignore'
    $beginMarkers = @('# BEGIN transient-agent-artifacts', '# BEGIN transient-copilot-artifacts')
    $endMarkers = @('# END transient-agent-artifacts', '# END transient-copilot-artifacts')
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

    Update-ManagedGitignoreBlock -Path $gitignorePath -Existing $existing -BeginMarkers $beginMarkers -EndMarkers $endMarkers -Entries $entries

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
