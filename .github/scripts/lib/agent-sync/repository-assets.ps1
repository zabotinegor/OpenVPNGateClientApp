# Repository-owned skill/agent paths are explicit, tracked and narrowly scoped.
# A collision with canonical source requires source-side transfer authorization.
function Get-TrackedRegularAssets {
    param([string]$Root, [string[]]$Paths)
    $tracked = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $rows = & git -C $Root ls-files --stage -z -- @Paths
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect repository asset ownership in the Git index.' }
    foreach ($row in ([string]::Join('', @($rows)) -split "`0")) {
        if ($row -cmatch '^100(?:644|755) [0-9a-f]{40,64} 0\t(.+)$') {
            [void]$tracked.Add($Matches[1])
        }
    }
    return ,$tracked
}

function Get-PlainRepositoryAsset {
    param([string]$Root, [string]$Path)
    $segments = $Path.Split('/')
    $current = $Root
    $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
    for ($i = 0; $i -lt $segments.Count; $i++) {
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Repository asset path must not traverse a linked or non-directory component: $Path"
        }
        $current = Join-Path $current $segments[$i]
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) { return }
    }
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Repository-owned asset must be a regular file: $Path"
    }
    return $item
}

function Get-ValidatedRepositoryAssetPaths {
    param([string]$TargetRoot, [string]$SchemaPath)
    $manifestPath = '.github/repository-assets.json'
    $file = Get-PlainRepositoryAsset -Root $TargetRoot -Path $manifestPath
    $inside = & git -C $TargetRoot rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -ne 0 -or $inside -cne 'true') {
        if ($file) { throw 'Repository asset ownership requires a Git worktree.' }
        return
    }
    $trackedManifest = Get-TrackedRegularAssets -Root $TargetRoot -Paths @($manifestPath)
    if (-not $file) {
        if ($trackedManifest.Contains($manifestPath)) { throw 'Tracked repository asset declaration is missing.' }
        return
    }
    if (-not $trackedManifest.Contains($manifestPath)) { throw 'Repository asset declaration must be Git-tracked.' }
    $raw = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
    try {
        $document = [System.Text.Json.JsonDocument]::Parse($raw)
        try {
            $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($entry in $document.RootElement.EnumerateObject()) {
                if (-not $keys.Add($entry.Name)) { throw 'Duplicate repository asset declaration key.' }
            }
        } finally { $document.Dispose() }
        $schema = Get-Content -LiteralPath $SchemaPath -Raw
        if (-not (Test-Json -Json $raw -Schema $schema -ErrorAction Stop)) { throw 'Invalid repository assets schema.' }
        $declaration = ConvertFrom-Json -InputObject $raw
    } catch { throw 'Invalid repository asset declaration.' }
    $paths = [string[]]@($declaration.paths)
    if ($paths.Count -eq 0) { return }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $tracked = Get-TrackedRegularAssets -Root $TargetRoot -Paths $paths
    foreach ($path in $paths) {
        if (-not $seen.Add($path)) { throw 'Duplicate repository-owned asset path.' }
        if (-not $tracked.Contains($path)) { throw "Repository-owned asset is not Git-tracked: $path" }
        if (-not (Get-PlainRepositoryAsset -Root $TargetRoot -Path $path)) {
            throw "Repository-owned asset must exist as a regular file: $path"
        }
    }
    return $paths
}

function Get-RepositoryOwnedAssets {
    param([string]$TargetRoot, [string]$SourceRoot, $Distribution, [string]$ExpectedRepository)
    if (Test-Path -LiteralPath (Join-Path $SourceRoot '.github/repository-assets.json')) {
        throw 'Repository asset ownership must not be distributed from the tooling source.'
    }
    $paths = @(Get-ValidatedRepositoryAssetPaths -TargetRoot $TargetRoot -SchemaPath (Join-Path $SourceRoot '.github/schemas/repository-assets.schema.json'))
    if ($paths.Count -eq 0) { return }
    $transferable = @()
    if ($ExpectedRepository -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        $transferable = @($Distribution.config.transferableAssets | Where-Object {
            $_ -is [pscustomobject] -and $_.PSObject.Properties['repository'] -and
                $_.PSObject.Properties['paths'] -and $_.repository -ieq $ExpectedRepository
        } | ForEach-Object { $_.paths })
    }
    # Check case-insensitive collisions across the complete source; the
    # authorized spelling must match both the source and the declaration.
    $canonical = Get-RelativeFileMap -Root $SourceRoot -ScopePaths @(
        '.github/skills', '.github/agents', '.claude/agents', '.claude/commands',
        '.agents/skills', '.codex/agents'
    )
    foreach ($path in $paths) {
        if ($canonical.ContainsKey($path) -and
            ($path -cnotin $canonical.Keys -or $path -cnotin $transferable)) {
            throw "Repository-owned asset conflicts with canonical source without transfer authorization: $path"
        }
    }
    return $paths
}
