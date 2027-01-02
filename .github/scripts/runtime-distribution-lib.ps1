Set-StrictMode -Version Latest

function ConvertTo-CopilotToolsRepoPath {
    param([Parameter(Mandatory)][string]$Path)
    $value = $Path.Replace('\\', '/').Trim()
    while ($value.StartsWith('./')) { $value = $value.Substring(2) }
    return $value.TrimEnd('/')
}

function Test-CopilotToolsPathWithinAsset {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Asset)
    $normalizedPath = ConvertTo-CopilotToolsRepoPath $Path
    $normalizedAsset = ConvertTo-CopilotToolsRepoPath $Asset
    return $normalizedPath -ieq $normalizedAsset -or $normalizedPath.StartsWith("$normalizedAsset/", [StringComparison]::OrdinalIgnoreCase)
}

function Get-CopilotToolsRuntimeManifests {
    param([Parameter(Mandatory)][string]$Root)
    $runtimeRoot = Join-Path $Root '.github/copilottools/runtimes'
    if (-not (Test-Path -LiteralPath $runtimeRoot)) { return @() }
    return @(Get-ChildItem -LiteralPath $runtimeRoot -Filter '*.json' -File | Sort-Object Name | ForEach-Object {
        Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    })
}

function Get-CopilotToolsDistribution {
    param([Parameter(Mandatory)][string]$Root)

    $configPath = Join-Path $Root '.github/copilottools/distribution.json'
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Distribution manifest is missing: $configPath" }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int]$config.schemaVersion -ne 1) { throw "Unsupported distribution schema version '$($config.schemaVersion)'." }

    $allAssets = [System.Collections.Generic.List[string]]::new()
    $mergeJsonPaths = [System.Collections.Generic.List[string]]::new()
    $transientIgnorePaths = [System.Collections.Generic.List[string]]::new()
    $categories = [System.Collections.Generic.List[object]]::new()
    $configMerges = [System.Collections.Generic.List[object]]::new()
    $postSyncAdapters = [System.Collections.Generic.List[object]]::new()
    $seedOnlyConfigKeys = [System.Collections.Generic.List[object]]::new()
    $runtimeEntries = [System.Collections.Generic.List[object]]::new()

    foreach ($asset in @($config.sharedAssets)) { if ($asset) { $allAssets.Add((ConvertTo-CopilotToolsRepoPath ([string]$asset))) } }
    foreach ($path in @($config.sharedMergeJsonPaths)) { if ($path) { $mergeJsonPaths.Add((ConvertTo-CopilotToolsRepoPath ([string]$path))) } }
    foreach ($path in @($config.sharedTransientIgnorePaths)) { if ($path) { $transientIgnorePaths.Add([string]$path) } }
    # Target-owned keys: seeded from the source when absent, never overwritten once the target defines them
    # (an explicit client choice such as a telemetry opt-out must survive every later sync).
    if ($config.PSObject.Properties['seedOnlyConfigKeys']) {
        foreach ($entry in @($config.seedOnlyConfigKeys)) {
            $seedOnlyConfigKeys.Add([pscustomobject]@{
                path=ConvertTo-CopilotToolsRepoPath ([string]$entry.path)
                keys=@($entry.keys | ForEach-Object { [string]$_ } | Where-Object { $_ })
            })
        }
    }

    if ($config.PSObject.Properties['platformAssets']) {
        foreach ($property in $config.platformAssets.PSObject.Properties) {
            $assets = @($property.Value | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) })
            foreach ($asset in $assets) { $allAssets.Add($asset) }
            $categories.Add([pscustomobject]@{ name=[string]$property.Name; assets=$assets })
        }
    }
    if ($config.PSObject.Properties['assetCategories']) {
        foreach ($property in $config.assetCategories.PSObject.Properties) {
            $categories.Add([pscustomobject]@{ name=[string]$property.Name; assets=@($property.Value | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) }) })
        }
    }

    foreach ($manifest in @(Get-CopilotToolsRuntimeManifests -Root $Root)) {
        $runtimeId = [string]$manifest.id
        $dist = if ($manifest.PSObject.Properties['distribution']) { $manifest.distribution } else { [pscustomobject]@{} }
        $assets = @()
        if ($dist.PSObject.Properties['assets']) { $assets = @($dist.assets | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) }) }
        foreach ($asset in $assets) { $allAssets.Add($asset) }
        if ($dist.PSObject.Properties['mergeJsonPaths']) {
            foreach ($path in @($dist.mergeJsonPaths)) { $mergeJsonPaths.Add((ConvertTo-CopilotToolsRepoPath ([string]$path))) }
        }
        if ($dist.PSObject.Properties['transientIgnorePaths']) {
            foreach ($path in @($dist.transientIgnorePaths)) { $transientIgnorePaths.Add([string]$path) }
        }
        if ($dist.PSObject.Properties['configMerges']) {
            foreach ($entry in @($dist.configMerges)) {
                $configMerges.Add([pscustomobject]@{
                    runtime=$runtimeId
                    path=ConvertTo-CopilotToolsRepoPath ([string]$entry.path)
                    adapterScript=ConvertTo-CopilotToolsRepoPath ([string]$entry.adapterScript)
                })
            }
        }
        if ($dist.PSObject.Properties['postSyncAdapter'] -and -not [string]::IsNullOrWhiteSpace([string]$dist.postSyncAdapter)) {
            $adapterOwnedPaths = @($assets)
            if ($dist.PSObject.Properties['mergeJsonPaths']) { $adapterOwnedPaths += @($dist.mergeJsonPaths | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) }) }
            # A legacy path is retired by this runtime's adapter; it counts as in scope only when the
            # path that replaced it is in scope.
            $adapterLegacyPaths = @()
            if ($dist.PSObject.Properties['legacyPaths']) {
                $adapterLegacyPaths = @($dist.legacyPaths | ForEach-Object {
                    [pscustomobject]@{ path=ConvertTo-CopilotToolsRepoPath ([string]$_.path); replacedBy=ConvertTo-CopilotToolsRepoPath ([string]$_.replacedBy) }
                })
            }
            $postSyncAdapters.Add([pscustomobject]@{
                runtime=$runtimeId
                adapterScript=ConvertTo-CopilotToolsRepoPath ([string]$dist.postSyncAdapter)
                ownedPaths=@($adapterOwnedPaths)
                legacyPaths=@($adapterLegacyPaths)
            })
        }
        $category = if ($dist.PSObject.Properties['reportCategory'] -and $dist.reportCategory) { [string]$dist.reportCategory } else { $runtimeId }
        if ($assets.Count -gt 0) { $categories.Add([pscustomobject]@{ name=$category; assets=$assets }) }
        $includeInParity = -not ($dist.PSObject.Properties['includeInParity'] -and $dist.includeInParity -eq $false)
        $runtimeEntries.Add([pscustomobject]@{
            id=$runtimeId
            manifest=$manifest
            assets=$assets
            category=$category
            includeInParity=$includeInParity
            commandSurface=if($dist.PSObject.Properties['commandSurface']){$dist.commandSurface}else{$null}
            requiredConfigProperties=if($dist.PSObject.Properties['requiredConfigProperties']){@($dist.requiredConfigProperties)}else{@()}
        })
    }

    # Files Agent Sync itself shipped in an earlier version and no longer ships. Only these exact files are removed from a
    # client; unmanaged files are never touched, only reported while they exist.
    # Both keys are optional: a worktree can hold this library with an older local manifest until its next sync.
    $retired = @{}
    foreach ($key in 'retiredFiles', 'retiredUnmanagedFiles') {
        $retired[$key] = @(if ($config.PSObject.Properties[$key]) { $config.$key })
    }
    $retiredFiles = @($retired.retiredFiles | Where-Object { $_ } | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) })
    $retiredUnmanagedFiles = @($retired.retiredUnmanagedFiles | Where-Object { $_ } | ForEach-Object { ConvertTo-CopilotToolsRepoPath ([string]$_) })

    return [pscustomobject]@{
        config=$config
        retiredFiles=@($retiredFiles)
        retiredUnmanagedFiles=@($retiredUnmanagedFiles)
        runtimes=@($runtimeEntries)
        allAssets=@($allAssets | Where-Object { $_ } | Select-Object -Unique)
        mergeJsonPaths=@($mergeJsonPaths | Where-Object { $_ } | Select-Object -Unique)
        transientIgnorePaths=@($transientIgnorePaths | Where-Object { $_ } | Select-Object -Unique)
        excludeSyncPathPatterns=@($config.excludeSyncPathPatterns)
        categories=@($categories)
        configMerges=@($configMerges)
        postSyncAdapters=@($postSyncAdapters)
        seedOnlyConfigKeys=@($seedOnlyConfigKeys)
    }
}

function Resolve-CopilotToolsAssetCategory {
    param([Parameter(Mandatory)][object]$Distribution, [Parameter(Mandatory)][string]$Path)
    $bestName = 'shared'
    $bestLength = -1
    # Called once for every reported file: compared here directly, because the category assets are already
    # normalized and three function calls per file and asset cost seconds in a first install.
    $normalizedPath = ConvertTo-CopilotToolsRepoPath $Path
    foreach ($category in @($Distribution.categories)) {
        foreach ($asset in @($category.assets)) {
            $candidate = [string]$asset
            if ($candidate.Length -gt $bestLength -and
                ($normalizedPath -ieq $candidate -or $normalizedPath.StartsWith("$candidate/", [StringComparison]::OrdinalIgnoreCase))) {
                $bestName = [string]$category.name
                $bestLength = $candidate.Length
            }
        }
    }
    return $bestName
}
