<#
.SYNOPSIS
    Verifies the synchronized files, attests the asset lock and writes the JSON report.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Test-SynchronizedFiles {
    $canonicalSkillHashes = [ordered]@{}
    if (-not $DryRun) {
        $postTargetFiles = Get-RelativeFileMap -Root $targetRootResolved -ScopePaths $normalizedScope
        foreach ($relativePath in ($sourceFiles.Keys | Sort-Object)) {
            $isMergeJson = $normalizedMergeJsonPaths -contains $relativePath
            if ($isMergeJson) {
                $verifyResult = Merge-JsonSettings `
                    -SourcePath $sourceFiles[$relativePath] `
                    -TargetPath (Join-Path $targetRootResolved $relativePath) `
                    -RepoRoot $targetRootResolved `
                    -SeedOnlyKeys (Get-SeedOnlyConfigKeys -Distribution $distribution -RelativePath $relativePath) `
                    -DryRun
                if ($verifyResult.changed) { $mismatches.Add($relativePath) }
                continue
            }

            if (-not $postTargetFiles.ContainsKey($relativePath)) {
                $mismatches.Add($relativePath)
                continue
            }

            # Runtime config merges intentionally preserve target-only settings, so the target is
            # verified against the adapter's own expected merge result, not the raw source bytes.
            $verifyConfigMerge = if ($distribution.configMerges.Count -gt 0) { $distribution.configMerges | Where-Object { $_.path -ieq $relativePath } | Select-Object -First 1 }
            if ($null -ne $verifyConfigMerge) {
                $verifyAdapter = Resolve-SourceAdapterScript -SourceRoot $tempRoot -AdapterPath ([string]$verifyConfigMerge.adapterScript) -Label 'Config merge'
                $verifyOutput = Invoke-ExternalCommand -FilePath 'pwsh' -Arguments @('-NoProfile','-NonInteractive','-File',$verifyAdapter,'-SourcePath',$sourceFiles[$relativePath],'-TargetPath',$postTargetFiles[$relativePath]) -FailureMessage "Config merge adapter failed while verifying '$relativePath'."
                $verifyResultJson = ([string]::Join([Environment]::NewLine, @($verifyOutput))) | ConvertFrom-Json
                $actualConfig = Get-Content -LiteralPath $postTargetFiles[$relativePath] -Raw -Encoding UTF8
                if ($null -eq $verifyResultJson.PSObject.Properties['content'] -or [string]$verifyResultJson.content -ne $actualConfig) { $mismatches.Add($relativePath) }
                continue
            }

            $isRootMd = $protectedRootMdPaths -contains $relativePath
            if ($isRootMd -and $AllowRootMdSync) {
                $check = Set-FileSectionByMarkers -TargetPath $postTargetFiles[$relativePath] -SourceSectionPath $sourceFiles[$relativePath] -DryRun
                if ($check.changed) {
                    $mismatches.Add($relativePath)
                }
                continue
            }

            $sourceHash = Get-FileSha256 -Path $sourceFiles[$relativePath]
            $targetHash = Get-FileSha256 -Path $postTargetFiles[$relativePath]
            if ($sourceHash -ne $targetHash) {
                $mismatches.Add($relativePath)
            } elseif ($relativePath -cmatch '^\.github/skills/([a-z0-9][a-z0-9-]*)/SKILL\.md$') {
                $canonicalSkillHashes[$Matches[1]] = $sourceHash
            }
        }
    }
}

function Save-AssetLock {
    if (-not $DryRun -and $isFullManifestSync -and $mismatches.Count -eq 0) {
        $assetLockPath = Join-Path $targetRootResolved '.copilottools/asset-lock.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $assetLockPath) -Force | Out-Null
        $managedIgnoreHash = Get-ManagedAgentGitignoreHash -Root $targetRootResolved
        if ([string]::IsNullOrWhiteSpace($managedIgnoreHash)) {
            throw 'Managed .gitignore markers are missing or duplicated; refusing to attest sync.'
        }
        $assetLock = [ordered]@{
            schemaVersion = 2
            sourceRepo = $SourceRepo
            sourceRef = $SourceRef
            sourceRevision = $sourceCommit
            canonicalSkillHashes = $canonicalSkillHashes
            manifestHash = (Get-RuntimeLayerHash -Root $targetRootResolved)
            managedGitignoreHash = $managedIgnoreHash
            repositoryAssetsHash = (Get-RepositoryAssetsHash -Root $targetRootResolved)
        }
        $assetLock | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $assetLockPath -Encoding UTF8
    }
}

function Write-SyncReport {
    $categoryCounts = [ordered]@{}
    $categoryNames = @('shared') + @($distribution.categories | ForEach-Object { [string]$_.name })
    foreach ($categoryName in @($categoryNames | Select-Object -Unique)) {
        $categoryCounts[$categoryName] = [ordered]@{ added = 0; changed = 0; deleted = 0 }
    }
    foreach ($kind in @(@('added', $added), @('changed', $changed), @('deleted', $deleted))) {
        foreach ($path in $kind[1]) {
            $category = Resolve-CopilotToolsAssetCategory -Distribution $distribution -Path $path
            if (-not $categoryCounts.Contains($category)) { $categoryCounts[$category] = [ordered]@{ added = 0; changed = 0; deleted = 0 } }
            $categoryCounts[$category][$kind[0]]++
        }
    }

    $result = [ordered]@{
        sourceRepo = $SourceRepo
        sourceRef = $SourceRef
        sourceCommit = $sourceCommit
        targetRoot = $targetRootResolved
        targetBranch = $targetBranch
        scope = $normalizedScope
        dryRun = [bool]$DryRun
        addedCount = $added.Count
        changedCount = $changed.Count
        deletedCount = $deleted.Count
        added = @($added)
        changed = @($changed)
        deleted = @($deleted)
        categoryCounts = $categoryCounts
        mergedJsonFiles = @($mergedJsonFiles)
        removedDeadHooks = @($removedDeadHooks)
        agentsCoreRulesInjection = $agentsCoreRulesInjection
        gitignoreExactEntryCount = $gitignoreEntryCount
        transientGitignoreEntryCount = $transientGitignoreEntryCount
        gitHooksConfiguration = $gitHooksConfiguration
        indexRemovals = @($indexRemovals)
        forbiddenArtifacts = @($forbiddenArtifacts)
        nestedSdlcStatusFiles = @($nestedSdlcStatusFiles)
        verification = $(if ($mismatches.Count -eq 0) { 'passed' } else { 'failed' })
        mismatches = @($mismatches)
        runtimePostSync = $runtimePostSyncResults
        repositoryOwnedAssets = @($repositoryOwnedPaths)
    }

    $result | ConvertTo-Json -Depth 5
}
