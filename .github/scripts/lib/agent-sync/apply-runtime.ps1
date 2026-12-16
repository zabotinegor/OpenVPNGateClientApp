<#
.SYNOPSIS
    Merges JSON settings, runs runtime post-sync adapters and untracks ignored files.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Merge-SynchronizedJsonFiles {
    foreach ($mergeRelPath in $normalizedMergeJsonPaths) {
        $inScope = @($normalizedScope | Where-Object {
            $mergeRelPath -ieq $_ -or
            $mergeRelPath.StartsWith("$_/", [System.StringComparison]::OrdinalIgnoreCase)
        }).Count -gt 0
        if (-not $inScope) { continue }

        $sourceMergePath = Join-Path $tempRoot $mergeRelPath
        $targetMergePath = Join-Path $targetRootResolved $mergeRelPath
        $mergeResult = Merge-JsonSettings `
            -SourcePath $sourceMergePath `
            -TargetPath $targetMergePath `
            -RepoRoot $targetRootResolved `
            -PendingDeletions $pendingDeletions `
            -SeedOnlyKeys (Get-SeedOnlyConfigKeys -Distribution $distribution -RelativePath $mergeRelPath) `
            -DryRun:$DryRun
        if ($mergeResult.changed) {
            $mergedJsonFiles.Add($mergeRelPath)
            if ($newMergeJsonPaths.Contains($mergeRelPath)) {
                $added.Add($mergeRelPath)
            }
        }
        foreach ($deadHook in @($mergeResult.removedDeadHooks)) {
            $removedDeadHooks.Add("${mergeRelPath}: $deadHook")
        }
    }
}

function Invoke-RuntimePostSyncAdapters {
    foreach ($postSync in @($distribution.postSyncAdapters)) {
        # A narrow -Scope must not trigger runtime migrations for assets it does not cover.
        if (-not (Test-ScopeIntersectsPaths -Scope $normalizedScope -Paths @($postSync.ownedPaths))) {
            $runtimePostSyncResults[[string]$postSync.runtime] = [ordered]@{ skipped = $true; reason = 'runtime assets are outside the requested scope' }
            continue
        }
        $adapterPath = Resolve-SourceAdapterScript -SourceRoot $tempRoot -AdapterPath ([string]$postSync.adapterScript) -Label "Runtime post-sync ($($postSync.runtime))"
        $adapterArguments = @('-NoProfile','-NonInteractive','-File',$adapterPath,'-SourceRoot',$tempRoot,'-TargetRoot',$targetRootResolved)
        # Preview first: an adapter whose changes would escape the requested scope is skipped, not applied.
        $previewOutput = Invoke-ExternalCommand -FilePath 'pwsh' -Arguments ($adapterArguments + '-DryRun') -FailureMessage "Runtime post-sync adapter preview failed for '$($postSync.runtime)'."
        $previewResult = ([string]::Join([Environment]::NewLine, @($previewOutput))) | ConvertFrom-Json
        if (@($previewResult.changedPaths).Count -gt 0 -and $repositoryOwnedPaths.Count -gt 0 -and
            (Test-ScopeIntersectsPaths -Scope @($previewResult.changedPaths) -Paths $repositoryOwnedPaths)) {
            throw "Runtime post-sync adapter '$($postSync.runtime)' would modify a repository-owned asset."
        }
        $effectiveScope = @($normalizedScope)
        foreach ($legacy in @($postSync.legacyPaths)) {
            if ($legacy -and (Test-PathInSyncScope -Path ([string]$legacy.replacedBy) -Scope $normalizedScope)) { $effectiveScope += [string]$legacy.path }
        }
        $escaping = @(@($previewResult.changedPaths) | Where-Object { $_ -and -not (Test-PathInSyncScope -Path ([string]$_) -Scope $effectiveScope) })
        if ($escaping.Count -gt 0) {
            Write-Warning "Runtime post-sync adapter '$($postSync.runtime)' skipped: it would change path(s) outside the requested scope: $($escaping -join ', ')"
            $runtimePostSyncResults[[string]$postSync.runtime] = [ordered]@{ skipped = $true; reason = 'adapter changes would escape the requested scope'; outOfScopePaths = @($escaping) }
            continue
        }
        $adapterResult = $previewResult
        if (-not $DryRun) {
            $adapterOutput = Invoke-ExternalCommand -FilePath 'pwsh' -Arguments $adapterArguments -FailureMessage "Runtime post-sync adapter failed for '$($postSync.runtime)'."
            $adapterResult = ([string]::Join([Environment]::NewLine, @($adapterOutput))) | ConvertFrom-Json
        }
        $runtimePostSyncResults[[string]$postSync.runtime] = $adapterResult
        foreach ($changedPath in @($adapterResult.changedPaths)) {
            if ($changedPath -and $changedPath -notin $added -and $changedPath -notin $changed) { $changed.Add([string]$changedPath) }
        }
        foreach ($warning in @($adapterResult.warnings)) { if ($warning) { Write-Warning ([string]$warning) } }
        foreach ($removedHook in @($adapterResult.removed)) { if ($removedHook) { $removedDeadHooks.Add("$($postSync.runtime): $removedHook") } }
    }
}

function Remove-IgnoredFilesFromIndex {
    # Untrack any synced files that git is still tracking despite being gitignored.
    # git rm --cached removes from the index only; the file stays on disk.
    # This prevents synced scripts from appearing as modified in git clients (Fork, VS Code).
    if (-not $DryRun) {
        $untrackedCount = 0
        # One ls-files call for the whole index instead of one git process per
        # synced file (hundreds of spawns dominated sync time on Windows). Plain
        # ls-files: untracked files yield empty output instead of stderr, which
        # Windows PowerShell 5.1 would turn into a terminating NativeCommandError
        # under EAP=Stop. Path matching follows core.ignorecase like a pathspec.
        # Case-sensitive worktrees commonly have no core.ignorecase setting.
        $caseSetting = git -C $targetRootResolved config --bool --default=false --get core.ignorecase
        if ($LASTEXITCODE -ne 0) { throw 'Cannot determine Git index case sensitivity.' }
        $ignoreCase = $caseSetting -eq 'true'
        $trackedComparer = if ($ignoreCase) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
        $trackedPaths = [System.Collections.Generic.HashSet[string]]::new($trackedComparer)
        $indexListing = git -C $targetRootResolved ls-files -z
        if ($LASTEXITCODE -eq 0) {
            foreach ($entry in ([string]::Join('', @($indexListing)) -split "`0")) {
                if ($entry) { [void]$trackedPaths.Add($entry) }
            }
        }
        $pathsToUntrack = [System.Collections.Generic.List[string]]::new()
        foreach ($relativePath in $sourceFiles.Keys) {
            $isExcluded = (@($ExcludeGitignorePattern | Where-Object { $relativePath -match [regex]::Escape($_) }).Count -gt 0)
            if ($isExcluded) { continue }
            $repoPath = Convert-ToRepoRelativePath -Path $relativePath
            if ($trackedPaths.Contains($repoPath)) { $pathsToUntrack.Add($repoPath) }
        }
        for ($offset = 0; $offset -lt $pathsToUntrack.Count; $offset += 50) {
            $batch = @($pathsToUntrack.GetRange($offset, [Math]::Min(50, $pathsToUntrack.Count - $offset)))
            # Native commands do not automatically honor ErrorActionPreference.
            # A failed batched rm was previously ignored and every path was
            # reported as untracked even though it remained in the git index.
            git -C $targetRootResolved rm --cached --quiet -- @batch 2>$null | Out-Null
            $removeExit = $LASTEXITCODE
            if ($removeExit -ne 0) {
                throw "Failed to remove $($batch.Count) synchronized file(s) from the git index (git rm --cached exit $removeExit); sync is incomplete."
            }
            $stillTracked = @(git -C $targetRootResolved ls-files --cached -- @batch)
            $verifyExit = $LASTEXITCODE
            if ($verifyExit -ne 0 -or $stillTracked.Count -gt 0) {
                throw "Git index verification failed after synchronized-file cleanup (exit $verifyExit, $($stillTracked.Count) tracked path(s) remain); sync is incomplete."
            }
            $untrackedCount += $batch.Count
        }
        if ($untrackedCount -gt 0) {
            Write-Host "  Untracked $untrackedCount gitignored file(s) from git index"
        }
    }
}
