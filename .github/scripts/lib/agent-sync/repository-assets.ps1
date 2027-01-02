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

function Get-SourceEntryRealPath {
    # Final path of an existing entry with every link resolved, or $null when it cannot be opened.
    param([string]$Path)
    if (-not $IsWindows) { return $null }
    if (-not ('AgentSyncSourceScan.NativePath' -as [type])) {
        Add-Type -Namespace AgentSyncSourceScan -Name NativePath -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, System.IntPtr security, uint disposition, uint flags, System.IntPtr template);
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
public static extern uint GetFinalPathNameByHandleW(Microsoft.Win32.SafeHandles.SafeFileHandle handle, System.Text.StringBuilder buffer, uint length, uint flags);
'@
    }
    # Query-only access, all sharing, open existing, backup semantics (also opens directories); the entry is followed.
    $handle = [AgentSyncSourceScan.NativePath]::CreateFileW($Path, 0, 7, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
    try {
        if ($handle.IsInvalid) { return $null }
        $buffer = [Text.StringBuilder]::new(32768)
        if ([AgentSyncSourceScan.NativePath]::GetFinalPathNameByHandleW($handle, $buffer, [uint32]$buffer.Capacity, 0) -eq 0) { return $null }
    } finally { $handle.Dispose() }
    $final = $buffer.ToString()
    if ($final.StartsWith('\\?\UNC\', [StringComparison]::Ordinal)) { return '\\' + $final.Substring(8) }
    if ($final.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $final.Substring(4) }
    $final
}

function Test-PathIsUnderRoot {
    param([string]$Path, [string]$Root)
    $base = $Root.Replace('/', '\').TrimEnd('\')
    $candidate = $Path.Replace('/', '\').TrimEnd('\')
    $candidate.Equals($base, [StringComparison]::OrdinalIgnoreCase) -or
        $candidate.StartsWith($base + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Test-SourceEntryIsLink {
    # True when the scan must refuse the entry. Symbolic links and junctions are always refused. Any other
    # reparse entry (cloud-files placeholder, deduplicated file, ...) is read only when its real path stays
    # inside the scan root; an unresolvable path or one that leaves the root is refused.
    param($Item, [string]$Root, [scriptblock]$ResolvePath = { param($Path) Get-SourceEntryRealPath -Path $Path })
    if (-not ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    if ([string]$Item.LinkType -in @('SymbolicLink', 'Junction')) { return $true }
    try {
        $target = [string](& $ResolvePath $Item.FullName)
        $realRoot = [string](& $ResolvePath $Root)
    } catch { return $true }
    if ([string]::IsNullOrWhiteSpace($target) -or [string]::IsNullOrWhiteSpace($realRoot)) { return $true }
    -not (Test-PathIsUnderRoot -Path $target -Root $realRoot)
}

function Get-SourceSpellings {
    # The source tree is the truth: no manifest, scope or folder list may hide a file that is still there.
    param([string]$Root, [string]$Path)
    $items = @(Get-Item -LiteralPath $Root -Force -ErrorAction Stop)
    $rootPath = $items[0].FullName
    $rootLength = $rootPath.TrimEnd('\', '/').Length + 1
    # A link can lead out of the checkout or hide a file, so none is followed or believed. An entry whose
    # link state cannot be read is refused with the same message instead of surfacing a raw exception.
    $rejectLinks = {
        $refused = try { @($items | Where-Object { Test-SourceEntryIsLink -Item $_ -Root $rootPath }).Count -gt 0 } catch { $true }
        if ($refused) {
            throw "Canonical source ownership path must not traverse a link: $Path"
        }
    }
    . $rejectLinks
    foreach ($segment in $Path.Split('/')) {
        $items = @($items | Where-Object PSIsContainer |
            ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction Stop } |
            Where-Object Name -ieq $segment)
        . $rejectLinks
    }
    $items | Where-Object { -not $_.PSIsContainer } |
        ForEach-Object { $_.FullName.Substring($rootLength).Replace('\', '/') }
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
    # Check case-insensitive collisions against the source; the authorized
    # spelling must match both the source and the declaration.
    foreach ($path in $paths) {
        $found = @(Get-SourceSpellings -Root $SourceRoot -Path $path)
        if ($found.Count -gt 0 -and ($path -cnotin $transferable -or ($found -join "`n") -cne $path)) {
            throw "Repository-owned asset conflicts with canonical source without transfer authorization: $path"
        }
    }
    return $paths
}
