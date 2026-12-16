<#
.SYNOPSIS
    Copies changed source files, removes stale ones and retires legacy directories.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Copy-ChangedSourceFiles {
    foreach ($relativePath in ($sourceFiles.Keys | Sort-Object)) {
        $isRootMd = @($protectedRootMdPaths | Where-Object { $_ -ieq $relativePath }).Count -gt 0
        if ($isRootMd -and -not $AllowRootMdSync) {
            throw "Protected root markdown path '$relativePath' cannot be synced without -AllowRootMdSync."
        }

        $sourcePath = $sourceFiles[$relativePath]
        $targetPath = Join-Path $targetRootResolved $relativePath
        $targetDirectory = Split-Path -Parent $targetPath
        $isMergeJson = @($normalizedMergeJsonPaths | Where-Object { $_ -ieq $relativePath }).Count -gt 0
        $configMergeEntry = $distribution.configMerges | Where-Object { $_.path -ieq $relativePath } | Select-Object -First 1

        if (-not $targetFiles.ContainsKey($relativePath)) {
            if ($isMergeJson -and $null -eq $configMergeEntry) {
                $newMergeJsonPaths.Add($relativePath) | Out-Null
            } else {
                $added.Add($relativePath)
            }
            if (-not $DryRun) {
                New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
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
            $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
            $targetHash = (Get-FileHash -LiteralPath $targetFiles[$relativePath] -Algorithm SHA256).Hash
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

        $isMergeJson = @($normalizedMergeJsonPaths | Where-Object { $_ -ieq $relativePath }).Count -gt 0
        if ($isMergeJson) {
            continue
        }

        $deleted.Add($relativePath)
        if (-not $DryRun) {
            Remove-Item -LiteralPath $targetFiles[$relativePath] -Force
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
