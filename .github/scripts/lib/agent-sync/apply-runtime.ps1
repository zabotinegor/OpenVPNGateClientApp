<#
.SYNOPSIS
    Merges JSON settings, runs runtime post-sync adapters and untracks ignored files.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Assert-SynchronizedJsonReadable {
    # Runs before the first write: a sync that cannot merge one client file must change none.
    foreach ($mergeRelPath in $normalizedMergeJsonPaths) {
        if (-not (Test-MergePathInScope $mergeRelPath)) { continue }
        $path = Join-Path $targetRootResolved $mergeRelPath
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        try { $null = ConvertFrom-ClientJson -Text $text -Path $mergeRelPath }
        catch {
            if ($mergeRelPath -ieq '.copilottools/config.json') { throw 'product_profile: unreadable target configuration.' }
            throw
        }
    }
}

function Test-MergePathInScope([string]$MergePath) {
    return @($normalizedScope | Where-Object { $MergePath -ieq $_ -or $MergePath.StartsWith("$_/", [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
}

function Merge-SynchronizedJsonFiles {
    foreach ($mergeRelPath in $normalizedMergeJsonPaths) {
        if (-not (Test-MergePathInScope $mergeRelPath)) { continue }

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
        # The preview is what the scope guard above trusts; when it changes nothing there is nothing to apply,
        # and a second adapter process would only repeat it.
        if (-not $DryRun -and @($previewResult.changedPaths).Count -gt 0) {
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

function Get-LineEndingFreeContent([string]$Path) {
    # Latin-1 maps every byte to one character, so only CRLF against LF can compare equal.
    return [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Path)).Replace("`r`n", "`n")
}

function Get-SyncIndexRemovals {
    <#
        The tracked paths this sync will take out of the index, as the index spells them: synced, ignored files and
        nothing else. Files that are merged with the client's own content are never among them. Refuses, so before
        the first write, when the owner has uncommitted work on one of them that the sync would lose.
    #>
    if (-not $targetIsGitWorktree) { return }
    # Plain ls-files: untracked files yield empty output instead of stderr, which Windows PowerShell 5.1 would
    # turn into a terminating NativeCommandError under EAP=Stop. One call for the whole index, not one per file.
    # Path matching follows core.ignorecase like a pathspec; case-sensitive worktrees often leave it unset.
    $caseSetting = git -C $targetRootResolved config --bool --default=false --get core.ignorecase
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine Git index case sensitivity.' }
    $comparer = if ($caseSetting -eq 'true') { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    # --relative: paths as ls-files prints them, also when the target is a folder inside a repository.
    $listing = @{}
    foreach ($query in @(
            @{ name = 'tracked'; arguments = @('ls-files', '-z') },
            @{ name = 'staged'; arguments = @('diff', '--cached', '--name-only', '--no-renames', '--relative', '--ita-visible-in-index', '-z') },
            @{ name = 'edited'; arguments = @('diff', '--name-only', '--no-renames', '--relative', '-z') })) {
        $arguments = $query.arguments
        $output = git -C $targetRootResolved @arguments
        if ($LASTEXITCODE -ne 0) { throw "Cannot read the git index (git $($arguments[0]) failed); nothing was changed." }
        $listing[$query.name] = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
        foreach ($entry in ([string]::Join('', @($output)) -split "`0")) {
            if ($entry) { $listing[$query.name][$entry] = $entry }
        }
    }
    $ownerContent = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in (@($normalizedMergeJsonPaths) + @($distribution.configMerges | ForEach-Object { $_.path }) + @($protectedRootMdPaths))) {
        if ($path) { [void]$ownerContent.Add((Convert-ToRepoRelativePath -Path $path)) }
    }
    $edited = [System.Collections.Generic.List[string]]::new()
    $literalExcludes = @(foreach ($pattern in $ExcludeGitignorePattern) { [regex]::Escape($pattern) })
    $paths = @(foreach ($relativePath in ($sourceFiles.Keys | Sort-Object)) {
            if (Test-AnyPatternMatch -Value $relativePath -Patterns $literalExcludes) { continue }
            $repoPath = Convert-ToRepoRelativePath -Path $relativePath
            if ($ownerContent.Contains($repoPath) -or -not $listing.tracked.ContainsKey($repoPath)) { continue }
            $targetPath = Join-Path $targetRootResolved $relativePath
            # An edit that already equals the source loses nothing.
            if ($listing.edited.ContainsKey($repoPath) -and (Test-Path -LiteralPath $targetPath -PathType Leaf) -and
                (Get-LineEndingFreeContent $targetPath) -cne (Get-LineEndingFreeContent $sourceFiles[$relativePath])) { $edited.Add($repoPath) }
            $listing.tracked[$repoPath]
        })
    $staged = @($paths | Where-Object { $listing.staged.ContainsKey($_) })
    if ($staged.Count -gt 0) {
        throw "Staged changes on $($staged.Count) file(s) that sync would remove from the index: $(($staged | Select-Object -First 5) -join ', '). Commit or unstage them first; nothing was changed."
    }
    if ($edited.Count -gt 0) {
        throw "Uncommitted changes on $($edited.Count) file(s) that sync would overwrite: $(($edited | Select-Object -First 5) -join ', '). Commit or discard them first; nothing was changed."
    }
    return $paths
}

function Remove-IgnoredFilesFromIndex {
    # Untrack synced files that git still tracks despite being ignored. 'git rm --cached' removes from the index
    # only; the file stays on disk. This keeps synced scripts from showing as modified in git clients.
    if (-not $DryRun) {
        $untrackedCount = 0
        $pathsToUntrack = [System.Collections.Generic.List[string]]::new([string[]]@($indexRemovals))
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
