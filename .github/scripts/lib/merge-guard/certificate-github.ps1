<#
.SYNOPSIS
    Complete, HEAD-bound GitHub reads behind the review certificate gate.

.DESCRIPTION
    Dot-sourced by assert-review-certificate.ps1; not an entry point.
#>

function Invoke-Gh {
    param([string]$Path)
    Invoke-GitHubApiUtf8 -Command $GhCommand -Path $Path -Depth 30
}

# Require consistent totals, complete pages and distinct identities before
# evaluating any check-run or combined-status inventory.
function Get-CompleteCiInventory {
    param([string]$Path, [string]$ItemsKey, [string]$IdentityKey, [string]$ExpectedSha = '')
    $pageSize = 100; $maxPages = 30; $total = -1
    $all = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($page = 1; $page -le $maxPages; $page++) {
        $response = Invoke-Gh ($Path + "?per_page=$pageSize&page=$page")
        if ($null -eq $response -or $null -eq $response.PSObject.Properties['total_count'] -or
            $null -eq $response.PSObject.Properties[$ItemsKey]) {
            throw "Incomplete $ItemsKey inventory metadata"
        }
        $count = $response.total_count
        if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 0 -or $count -gt ($maxPages * $pageSize)) {
            throw "Invalid or excessive $ItemsKey inventory total"
        }
        if ($page -eq 1) { $total = $count }
        elseif ($count -ne $total) { throw "Inconsistent $ItemsKey inventory total across pages" }
        if ($ExpectedSha -and ($null -eq $response.PSObject.Properties['sha'] -or [string]$response.sha -ine $ExpectedSha)) {
            throw "$ItemsKey inventory is not bound to the expected HEAD"
        }
        $chunk = $response.PSObject.Properties[$ItemsKey].Value
        if ($chunk -isnot [System.Array] -or $chunk.Count -ne [Math]::Min($pageSize, ($total - $all.Count))) {
            throw "Incomplete or inconsistent $ItemsKey page $page"
        }
        foreach ($item in $chunk) {
            if ($null -eq $item -or $null -eq $item.PSObject.Properties[$IdentityKey]) { throw "Missing $ItemsKey identity" }
            $identity = [string]$item.PSObject.Properties[$IdentityKey].Value
            if ([string]::IsNullOrWhiteSpace($identity) -or -not $seen.Add($identity)) { throw "Missing or duplicate $ItemsKey identity" }
            $all.Add($item)
        }
        if ($all.Count -eq $total) { return $all.ToArray() }
    }
    throw "Incomplete $ItemsKey inventory: pagination bound exceeded"
}

# AUTO_PR_BASE_SYNC_ENABLED=false (conflict-only base policy): a base move alone must not invalidate a certificate.
# Resolution order: explicit -BaseSyncPolicy, the AUTO_PR_BASE_SYNC_ENABLED environment variable, then the
# mutation policy recorded by the last deliberate Host deploy. Anything unresolved or not an explicit
# false is STRICT (enabled mode semantics).
function Test-BaseSyncDisabled {
    if ($BaseSyncPolicy -eq 'disabled') { return $true }
    if ($BaseSyncPolicy -eq 'enabled') { return $false }
    $v = [string]$env:AUTO_PR_BASE_SYNC_ENABLED
    if ([string]::IsNullOrWhiteSpace($v) -and $env:LOCALAPPDATA) {
        $fp = Join-Path $env:LOCALAPPDATA 'ChatGPTReviewBot\env-policy-fingerprint.json'
        try { if (Test-Path -LiteralPath $fp) { $v = [string](Get-Content -LiteralPath $fp -Raw | ConvertFrom-Json).AUTO_PR_BASE_SYNC_ENABLED } } catch { $v = '' }
    }
    return ($v.Trim().ToLowerInvariant() -in @('false','0','off','no'))
}

function Get-Sha256Hex {
    param([string]$Value)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Value))).ToLowerInvariant()
}

function Get-LivePr {
    $pr = Invoke-Gh "repos/$Repo/pulls/$PrNumber"
    $head = [string]$pr.head.sha
    $baseRef = [string]$pr.base.ref
    if ($head -notmatch '^[0-9a-fA-F]{40}$') { throw 'Live PR head SHA is not a full SHA' }
    if (-not $baseRef -or $baseRef -match '(^|/)\.\.?(/|$)') { throw 'Invalid live base branch' }
    [pscustomobject]@{ State = [string]$pr.state; Head = $head.ToLowerInvariant(); BaseRef = $baseRef; Mergeable = $pr.mergeable; Raw = $pr }
}
