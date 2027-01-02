<#
.SYNOPSIS
    Scope tests and the safe resolution of manifest-declared adapter scripts.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

function Resolve-SourceAdapterScript {
    # Manifest-declared adapters are executed from the fetched source. -SourceRepo is trusted
    # caller input (the canonical default, or an explicit mirror/fixture the caller chose), so
    # execution is intentional, but a manifest must never point outside the fetched checkout:
    # only a relative, traversal-free path to an existing .github/scripts/** file is accepted.
    param([string]$SourceRoot, [string]$AdapterPath, [string]$Label)
    $normalized = Convert-ToRepoRelativePath -Path ([string]$AdapterPath)
    if ([string]::IsNullOrWhiteSpace($normalized) -or [IO.Path]::IsPathRooted([string]$AdapterPath) -or $normalized -match '^[A-Za-z]:' -or ($normalized -split '/') -contains '..') {
        throw "$Label adapter path '$AdapterPath' must be a relative path without '..' segments."
    }
    if ($normalized -notmatch '^\.github/scripts/') {
        throw "$Label adapter path '$AdapterPath' must live under .github/scripts/."
    }
    $full = [IO.Path]::GetFullPath((Join-Path $SourceRoot $normalized))
    $rootFull = [IO.Path]::GetFullPath($SourceRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label adapter path '$AdapterPath' resolves outside the source checkout."
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "$Label adapter is missing: $full" }
    return $full
}

function Test-PathInSyncScope {
    param([string]$Path, [string[]]$Scope)
    $candidate = Convert-ToRepoRelativePath -Path $Path
    foreach ($scopePath in @($Scope)) {
        $normalizedScopePath = (Convert-ToRepoRelativePath -Path $scopePath).TrimEnd('/')
        if ($candidate -ieq $normalizedScopePath -or $candidate.StartsWith("$normalizedScopePath/", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-ScopeIntersectsPaths {
    param([string[]]$Scope, [string[]]$Paths)
    foreach ($owned in @($Paths)) {
        foreach ($scopePath in @($Scope)) {
            if ((Test-PathInSyncScope -Path $owned -Scope @($scopePath)) -or (Test-PathInSyncScope -Path $scopePath -Scope @($owned))) { return $true }
        }
    }
    return $false
}
