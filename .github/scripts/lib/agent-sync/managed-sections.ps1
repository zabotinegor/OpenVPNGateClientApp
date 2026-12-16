<#
.SYNOPSIS
    Marker-delimited governance sections in client markdown files.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

function Get-SectionFromSourceFile {
    param(
        [string]$SourcePath,
        [string]$BeginMarker = '<!-- BEGIN AGENT SYNC -->',
        [string]$EndMarker = '<!-- END AGENT SYNC -->'
    )

    if (-not (Test-Path -LiteralPath $SourcePath)) {
        throw "Source section file '$SourcePath' does not exist."
    }

    # Explicit UTF-8: under Windows PowerShell 5.1 the default is ANSI, which
    # mangles non-ASCII content (em-dashes) in BOM-less UTF-8 markdown and made
    # the marker-injection verify fail with mojibake in the target file.
    $sourceLines = @(Get-Content -LiteralPath $SourcePath -Encoding UTF8)
    $beginIdx = $sourceLines.IndexOf($BeginMarker)
    $endIdx = $sourceLines.IndexOf($EndMarker)
    if ($beginIdx -ge 0 -and $endIdx -gt $beginIdx) {
        if ($endIdx -eq $beginIdx + 1) {
            return @()
        }

        return @($sourceLines[($beginIdx + 1)..($endIdx - 1)])
    }

    return $sourceLines
}

function Set-FileSectionByMarkers {
    param(
        [string]$TargetPath,
        [string]$SourceSectionPath,
        [string]$BeginMarker = '<!-- BEGIN AGENT SYNC -->',
        [string]$EndMarker = '<!-- END AGENT SYNC -->',
        [switch]$DryRun
    )

    $sourceSection = @(Get-SectionFromSourceFile -SourcePath $SourceSectionPath -BeginMarker $BeginMarker -EndMarker $EndMarker)

    if (-not (Test-Path -LiteralPath $TargetPath)) {
        $newLines = @($BeginMarker)
        $newLines += $sourceSection
        $newLines += $EndMarker
        if (-not $DryRun) {
            Write-AllLinesUtf8WithRetry -Path $TargetPath -Lines $newLines
        }

        return [pscustomobject]@{
            changed = $true
            action = 'created-file'
        }
    }

    $targetLines = @(Get-Content -LiteralPath $TargetPath -Encoding UTF8)
    $beginIdx = $targetLines.IndexOf($BeginMarker)
    $endIdx = $targetLines.IndexOf($EndMarker)

    # Migration: a target last synced before the runtime-agnostic marker
    # rename ('<!-- BEGIN/END COPILOT SYNC -->' -> '.../AGENT SYNC
    # -->') still carries the OLD marker pair and no new one. Searching only
    # for the new markers found nothing, treated the file as unmarked, and hit
    # the 'added-markers' branch below - appending a SECOND, complete
    # governance section while the legacy-marked one stayed in place untouched
    # and increasingly stale on every subsequent sync. Fall back to the legacy
    # markers as the existing section to replace when the new ones are not
    # present; using them as $beginIdx/$endIdx here means the 'replaced-section'
    # branch below writes the section back out under the NEW marker names, so
    # migration happens in this same pass.
    if ($beginIdx -lt 0 -or $endIdx -lt 0 -or $endIdx -le $beginIdx) {
        $legacyBeginMarker = '<!-- BEGIN COPILOT SYNC -->'
        $legacyEndMarker = '<!-- END COPILOT SYNC -->'
        $legacyBeginIdx = $targetLines.IndexOf($legacyBeginMarker)
        $legacyEndIdx = $targetLines.IndexOf($legacyEndMarker)
        if ($legacyBeginIdx -ge 0 -and $legacyEndIdx -gt $legacyBeginIdx) {
            $beginIdx = $legacyBeginIdx
            $endIdx = $legacyEndIdx
        }
    }

    if ($beginIdx -lt 0 -or $endIdx -lt 0 -or $endIdx -le $beginIdx) {
        $newLines = @($targetLines)
        if ($newLines.Count -gt 0 -and $newLines[$newLines.Count - 1] -ne '') {
            $newLines += ''
        }
        $newLines += $BeginMarker
        $newLines += $sourceSection
        $newLines += $EndMarker
        $action = 'added-markers'
    }
    else {
        $prefix = @($targetLines[0..$beginIdx])
        $suffix = @($targetLines[$endIdx..($targetLines.Count - 1)])
        # Normalize the marker lines themselves to the canonical (new) names -
        # a no-op when $beginIdx/$endIdx already pointed at $BeginMarker/
        # $EndMarker, and the migration step when they came from the legacy
        # fallback above. Doing it here, in the same write, means a
        # legacy-marked file only ever needs migrating once.
        $prefix[$prefix.Count - 1] = $BeginMarker
        $suffix[0] = $EndMarker
        $newLines = @()
        $newLines += $prefix
        $newLines += $sourceSection
        $newLines += $suffix
        $action = 'replaced-section'
    }

    $before = [string]::Join("`n", $targetLines)
    $after = [string]::Join("`n", $newLines)
    $changed = $before -ne $after

    if ($changed -and -not $DryRun) {
        Write-AllLinesUtf8WithRetry -Path $TargetPath -Lines $newLines
    }

    $actionValue = if ($changed) { $action } else { 'no-change' }
    return [pscustomobject]@{
        changed = $changed
        action = $actionValue
    }
}
