<#
.SYNOPSIS
    Copies changed source files, removes stale ones and retires legacy directories.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Copy-ChangedSourceFiles {
    foreach ($relativePath in ($sourceFiles.Keys | Sort-Object)) {
        $isRootMd = $protectedRootMdPaths -contains $relativePath
        if ($isRootMd -and -not $AllowRootMdSync) {
            throw "Protected root markdown path '$relativePath' cannot be synced without -AllowRootMdSync."
        }

        $sourcePath = $sourceFiles[$relativePath]
        $targetPath = Join-Path $targetRootResolved $relativePath
        $targetDirectory = Split-Path -Parent $targetPath
        $isMergeJson = $normalizedMergeJsonPaths -contains $relativePath
        $configMergeEntry = if ($distribution.configMerges.Count -gt 0) { $distribution.configMerges | Where-Object { $_.path -ieq $relativePath } | Select-Object -First 1 }

        if (-not $targetFiles.ContainsKey($relativePath)) {
            if ($isMergeJson -and $null -eq $configMergeEntry) {
                $newMergeJsonPaths.Add($relativePath) | Out-Null
            } else {
                $added.Add($relativePath)
            }
            if (-not $DryRun) {
                if (-not [IO.Directory]::Exists($targetDirectory)) { New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null }
                if ($isRootMd) {
                    # Create root markdown with managed sync markers
                    Set-FileSectionByMarkers -TargetPath $targetPath -SourceSectionPath $sourcePath -DryRun:$DryRun
                } elseif (-not $isMergeJson -or $null -ne $configMergeEntry) {
                    # Initialize adapter-managed files with their source-format
                    # bytes; the adapter below then computes canonical content.
                    Copy-Item -LiteralPath $sourcePath -Destination $targetPath -Force
                }
            }
            if ($null -eq $configMergeEntry -or $DryRun) { continue }
        }

        if ($null -ne $configMergeEntry) {
            $adapterPath = Resolve-SourceAdapterScript -SourceRoot $tempRoot -AdapterPath ([string]$configMergeEntry.adapterScript) -Label 'Config merge'
            $adapterOutput = Invoke-ExternalCommand -FilePath 'pwsh' -Arguments @('-NoProfile','-NonInteractive','-File',$adapterPath,'-SourcePath',$sourcePath,'-TargetPath',$targetPath) -FailureMessage "Config merge adapter failed for '$relativePath'."
            $adapterResult = ([string]::Join([Environment]::NewLine, @($adapterOutput))) | ConvertFrom-Json
            if ($null -eq $adapterResult.PSObject.Properties['content']) { throw "Config merge adapter for '$relativePath' returned no content." }
            $before = Get-Content -LiteralPath $targetPath -Raw -Encoding UTF8
            $after = [string]$adapterResult.content
            if ($before -ne $after) {
                $changed.Add($relativePath)
                if (-not $DryRun) { [IO.File]::WriteAllText($targetPath, $after, [Text.UTF8Encoding]::new($false)) }
            }
        } elseif ($isRootMd) {
            # Update only the section between sync markers
            $result = Set-FileSectionByMarkers -TargetPath $targetPath -SourceSectionPath $sourcePath -DryRun:$DryRun
            if ($result.changed) {
                $changed.Add($relativePath)
            }
        } elseif ($isMergeJson) {
            # Skip plain copy — the merge step below will handle this file, preserving target-only keys
        } else {
            $sourceHash = Get-FileSha256 -Path $sourcePath
            $targetHash = Get-FileSha256 -Path $targetFiles[$relativePath]
            if ($sourceHash -ne $targetHash) {
                $changed.Add($relativePath)
                if (-not $DryRun) {
                    Copy-Item -LiteralPath $sourcePath -Destination $targetPath -Force
                }
            }
        }
    }
}

function Remove-StaleTargetFiles {
    foreach ($relativePath in ($targetFiles.Keys | Sort-Object)) {
        if (-not $AllowRootMdSync -and @($protectedRootMdPaths | Where-Object { $_ -ieq $relativePath }).Count -gt 0) {
            continue
        }

        if ($sourceFiles.ContainsKey($relativePath)) {
            continue
        }

        # Old scoped invocations can name retired roots alongside current assets.
        # Neither the request nor an old ignore entry proves ownership of those files.
        if (-not (Test-PathInSyncScope -Path $relativePath -Scope $distribution.allAssets)) {
            continue
        }

        $isPreserved = @($PreservePattern | Where-Object { $relativePath -match [regex]::Escape($_) }).Count -gt 0
        if ($isPreserved) {
            continue
        }

        # An explicitly excluded service path may already exist in a client
        # from an older sync. Only remove it when the managed ignore block
        # proves Agent Sync previously owned the path; never delete a
        # client-owned file merely because its name matches the boundary.
        $isExcludedServicePath = @($ExcludeSyncPathPattern | Where-Object { $relativePath -match $_ }).Count -gt 0
        if ($isExcludedServicePath) {
            $managedIgnorePath = "/$relativePath"
            $managedIgnoreOwned = $false
            $targetGitignorePath = Join-Path $targetRootResolved '.gitignore'
            if (Test-Path -LiteralPath $targetGitignorePath) {
                $gitignoreLines = @(Get-Content -LiteralPath $targetGitignorePath -Encoding UTF8)
                foreach ($markerPair in @(
                    @('# BEGIN synced-agent-assets', '# END synced-agent-assets'),
                    @('# BEGIN synced-copilot-assets', '# END synced-copilot-assets')
                )) {
                    $beginManaged = [array]::IndexOf($gitignoreLines, $markerPair[0])
                    $endManaged = [array]::IndexOf($gitignoreLines, $markerPair[1])
                    if ($beginManaged -ge 0 -and $endManaged -gt $beginManaged) {
                        $managedIgnoreOwned = @($gitignoreLines[($beginManaged + 1)..($endManaged - 1)] | Where-Object { $_ -eq $managedIgnorePath }).Count -gt 0
                        if ($managedIgnoreOwned) { break }
                    }
                }
            }
            # Once a previous full sync has pruned the legacy ignore entry,
            # only a byte-identical, source-owned excluded test is safe to
            # remove. Never delete locally edited or unrelated client files.
            if (-not $managedIgnoreOwned -and
                $relativePath -match '^\.github/scripts/(?:test-[^/]+|run-all-tests\.ps1)$') {
                $sourceOnlyFile = Join-Path $tempRoot $relativePath
                if ((Test-Path -LiteralPath $sourceOnlyFile -PathType Leaf) -and
                    (Get-FileHash -LiteralPath $sourceOnlyFile -Algorithm SHA256).Hash -eq
                    (Get-FileHash -LiteralPath $targetFiles[$relativePath] -Algorithm SHA256).Hash) {
                    $managedIgnoreOwned = $true
                }
            }
            if (-not $managedIgnoreOwned) {
                continue
            }
        }

        $isMergeJson = $normalizedMergeJsonPaths -contains $relativePath
        if ($isMergeJson) {
            continue
        }

        $deleted.Add($relativePath)
        if (-not $DryRun) {
            Remove-Item -LiteralPath $targetFiles[$relativePath] -Force
        }
    }
}

function Get-RetiredFilePlan {
    # The retired files this sync would delete: validated, in scope, still on disk, and never a file the repository
    # declares as its own product asset, whatever the manifest also lists as retired.
    $ownedByRepository = @($repositoryOwnedPaths | ForEach-Object { Convert-ToRepoRelativePath -Path ([string]$_) })
    $plan = [System.Collections.Generic.List[string]]::new()
    foreach ($retired in @($distribution.retiredFiles)) {
        $retiredPath = Convert-ToRepoRelativePath -Path ([string]$retired)
        if ([string]::IsNullOrWhiteSpace($retiredPath) -or $retiredPath -match '(^|/)\.\.(/|$)' -or $retiredPath -match '[*?\[\]]' -or
            [IO.Path]::IsPathRooted($retiredPath)) {
            throw "Unsafe retired file path in distribution manifest: '$retiredPath'."
        }
        if ($Scope.Count -gt 0 -and -not (Test-PathInSyncScope -Path $retiredPath -Scope $normalizedScope)) { continue }
        if (@($ownedByRepository | Where-Object { $_ -ieq $retiredPath }).Count -gt 0) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $targetRootResolved $retiredPath) -PathType Leaf)) { continue }
        $plan.Add($retiredPath)
    }
    return $plan.ToArray()
}

function Assert-RetiredFilesRemovable {
    # Before the first write, also in a dry run: a tracked retired file with uncommitted edits would lose them.
    if (-not $targetIsGitWorktree) { return }
    $plan = @(Get-RetiredFilePlan)
    if ($plan.Count -eq 0) { return }
    $edited = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($query in @(@('diff', '--cached'), @('diff'))) {
        $output = git -C $targetRootResolved --literal-pathspecs @query --name-only --no-renames --relative -z -- @plan
        if ($LASTEXITCODE -ne 0) { throw "Cannot read the git index (git $($query[0]) failed); nothing was written." }
        foreach ($entry in ([string]::Join('', @($output)) -split "`0")) { if ($entry) { [void]$edited.Add($entry) } }
    }
    if ($edited.Count -gt 0) {
        throw "Uncommitted changes on $($edited.Count) retired file(s) that sync would remove: $((@($edited | Sort-Object) | Select-Object -First 5) -join ', '). Commit or discard your edits, then sync again; nothing was written."
    }
}

function Remove-RetiredFiles {
    # Retired files are data-driven: the manifest names exactly the files an older Agent Sync installed. Only those files go.
    # A client's own file in the same folder stays, and a folder is removed only once it is empty.
    $retiredFolders = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($retiredPath in @(Get-RetiredFilePlan)) {
        $staleFile = Join-Path $targetRootResolved $retiredPath
        # A dry run leaves the file on disk, so the stale pass may already have listed it: list each path once.
        if (-not ($deleted | Where-Object { $_ -ieq $retiredPath })) { $deleted.Add($retiredPath) }
        if (-not $DryRun) { Remove-Item -LiteralPath $staleFile -Force }
        $folder = Split-Path -Parent $retiredPath
        while (-not [string]::IsNullOrEmpty($folder)) { [void]$retiredFolders.Add($folder.Replace('\', '/')); $folder = Split-Path -Parent $folder }
    }
    # Files this run installs or keeps: a folder holding one is in use and is neither removed nor warned about.
    $managed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in (@($sourceFiles.Keys) + @($normalizedMergeJsonPaths))) { if ($path) { [void]$managed.Add((Convert-ToRepoRelativePath -Path ([string]$path))) } }
    # In a dry run the planned deletions (and the folders they would empty) are still on disk.
    $plannedGone = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($DryRun) { foreach ($path in $deleted) { [void]$plannedGone.Add($path) } }
    # Deepest folders first; Remove-Item without -Recurse so a folder that still holds a client file is never removed.
    foreach ($folder in @($retiredFolders | Sort-Object { $_.Length } -Descending)) {
        $absolute = Join-Path $targetRootResolved $folder
        if (-not (Test-Path -LiteralPath $absolute -PathType Container)) { continue }
        $inUse = $false
        $leftovers = 0
        foreach ($child in @(Get-ChildItem -LiteralPath $absolute -Force)) {
            $childPath = "$folder/$($child.Name)"
            if ($plannedGone.Contains($childPath)) { continue }
            if ($managed.Contains($childPath) -or @($managed | Where-Object { $_.StartsWith("$childPath/", [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { $inUse = $true; continue }
            $leftovers++
        }
        if ($inUse) { continue }
        if ($leftovers -gt 0) {
            Write-Warning "Retired folder '$folder' still holds files Agent Sync did not install; they were left in place."
            continue
        }
        if ($DryRun) { [void]$plannedGone.Add($folder) } else { Remove-Item -LiteralPath $absolute -Force }
    }
    foreach ($unmanaged in @($distribution.retiredUnmanagedFiles)) {
        $unmanagedPath = Convert-ToRepoRelativePath -Path ([string]$unmanaged)
        if (Test-Path -LiteralPath (Join-Path $targetRootResolved $unmanagedPath) -PathType Leaf) {
            Write-Warning "'$unmanagedPath' is no longer managed by Agent Sync; it was left as it is."
        }
    }
}

function Remove-RetiredLegacyDirectories {
    # Retired legacy directories are data-driven, not hard-coded per runtime.
    # A hidden file or even an empty subdirectory counts as user-owned content.
    foreach ($legacy in @($distribution.config.retiredLegacyDirectories)) {
        if ($null -eq $legacy) { continue }
        $legacyPath = Convert-ToRepoRelativePath -Path ([string]$legacy.path)
        $replacementPath = Convert-ToRepoRelativePath -Path ([string]$legacy.replacedBy)
        if ([string]::IsNullOrWhiteSpace($legacyPath) -or
            $legacyPath -match '(^|/)\.\.(/|$)' -or
            [IO.Path]::IsPathRooted($legacyPath)) {
            throw "Unsafe retired legacy directory path in distribution manifest: '$legacyPath'."
        }
        if ($Scope.Count -gt 0 -and
            -not (Test-PathInSyncScope -Path $legacyPath -Scope $normalizedScope) -and
            -not (Test-PathInSyncScope -Path $replacementPath -Scope $normalizedScope)) {
            continue
        }

        $staleDirectory = Join-Path $targetRootResolved $legacyPath
        if (-not (Test-Path -LiteralPath $staleDirectory -PathType Container)) {
            if (Test-Path -LiteralPath $staleDirectory) {
                Write-Warning "Stale '$legacyPath' is not a directory. Manually migrate to '$replacementPath'."
            }
            continue
        }

        $children = @(Get-ChildItem -LiteralPath $staleDirectory -Force -ErrorAction Stop)
        if ($children.Count -gt 0) {
            Write-Warning "Stale '$legacyPath' contains $($children.Count) item(s). Manually migrate to '$replacementPath'; nothing was removed."
            continue
        }

        if (-not $DryRun) {
            # Do not recurse: content created after enumeration must not be deleted.
            Remove-Item -LiteralPath $staleDirectory -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $staleDirectory) {
                throw "Failed to remove stale directory '$legacyPath': path still exists."
            }
        }
        $changed.Add($legacyPath)
    }
}
