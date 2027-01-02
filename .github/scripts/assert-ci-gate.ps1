#Requires -Version 7
<#
.SYNOPSIS
    Refuse a merge unless the PR head commit carries a green "CI Gate" commit status.

.DESCRIPTION
    Some client repositories run CI on more than one provider and publish one
    commit status, named "CI Gate", from whichever provider ran. On a plan where
    GitHub cannot enforce required status checks (private repository, free plan:
    rulesets and branch protection answer 403), nothing else stops a merge while
    that status is missing or red. This script is the enforcement: the merger
    calls it before it asks anyone to approve.

    The answer comes only from the commit status API for the exact PR head SHA.
    It is never inferred from GitHub Actions job conclusions or check runs - a
    green job is not the gate, and a provider that never ran leaves no job to
    look at.

    Who published the status matters as much as its state. Any GitHub App with
    commit-status write permission (a CI provider's GitHub App, for example) could
    otherwise post a green "CI Gate". The newest status for the context must
    therefore have been created by an allowlisted login (the status 'creator').
    Allowlist, host-side only:
      * environment variable CI_GATE_TRUSTED_CREATORS (comma or semicolon
        separated logins), read from the environment of the process that runs the
        merge guard;
      * when unset: 'zabotinegor' (the controller PAT that publishes the Azure
        provider's gate), 'openvpngate-ci-gate[bot]' (the trusted host's own GitHub App) and
        'github-actions[bot]' (the GitHub Actions provider).
    The allowlist is never read from the repository, the PR, a parameter or any
    other PR-controlled input. Matching is exact and case-sensitive: the API
    returns canonical logins, so a case variant is a different (untrusted) value.
    A third provider's evidence (for example CircleCI) is accepted only because
    the controller re-publishes it under the controller identity after verifying
    it (scripts/ci/circleci_evidence.py in the client repository); the provider's
    own GitHub App is deliberately not on the allowlist.

    Opt-in. The guard is active only when the repository contains
    'scripts/ci/ci-mode.ps1' (the marker for hybrid CI switching) or when
    -Force is passed. Any other checkout of -Repo gets SKIPPED and exit 0, so clients
    that publish no such status are unaffected. A directory that is not a
    checkout of -Repo and lacks the marker is UNVERIFIED.

    Results and exit codes:
      GREEN       (0) - latest "CI Gate" status on the head commit is success
                        and was created by an allowlisted login.
      SKIPPED     (0) - the repository has not opted in.
      NOT_GREEN   (1) - status missing, or pending / error / failure, or a
                        success published by a login that is not allowlisted.
      UNVERIFIED  (2) - GitHub could not be read (gh failed, no head SHA,
                        unparseable payload, status inventory possibly
                        truncated), the status carries no creator, the allowlist
                        is configured but empty, or parameters are missing.

    Callers treat ANY non-zero exit as "do not merge": a check that could not
    run is not evidence that CI passed. The merger reports the blocker with
    reason ci-gate-not-green.

.PARAMETER Repo
    Owner/repo string.

.PARAMETER PrNumber
    Pull request number. The head SHA is read from it unless -HeadSha is given.

.PARAMETER HeadSha
    Commit to check instead of resolving it from the PR.

.PARAMETER Context
    Commit status context to require. Default "CI Gate".

.PARAMETER RepoRoot
    Client repository root used for the opt-in marker. Defaults to the git root
    of the current directory.

.PARAMETER Force
    Apply the guard even when the marker is absent.

.EXAMPLE
    .\.github\scripts\assert-ci-gate.ps1 -Repo "org/repo" -PrNumber 12
#>
[CmdletBinding()]
param(
    [string]$Repo,
    [int]$PrNumber,
    [string]$HeadSha = '',
    [string]$Context = 'CI Gate',
    [string]$RepoRoot = '',
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Result {
    param([string]$Result, [string]$Reason, [hashtable]$Extra = @{})
    $out = [ordered]@{ result = $Result; reason = $Reason; context = $Context }
    foreach ($k in $Extra.Keys) { $out[$k] = $Extra[$k] }
    [pscustomobject]$out | ConvertTo-Json -Depth 6 -Compress
}

# Missing parameters are reported, never prompted for (non-interactive runs).
$missing = @()
if (-not $PSBoundParameters.ContainsKey('Repo')) { $missing += '-Repo' }
if (-not $PSBoundParameters.ContainsKey('PrNumber') -and [string]::IsNullOrWhiteSpace($HeadSha)) { $missing += '-PrNumber (or -HeadSha)' }
if ($missing.Count -gt 0) {
    Write-Result -Result 'UNVERIFIED' -Reason "Missing required parameter(s): $($missing -join ', ')."
    exit 2
}

# --- Opt-in ------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $start = (Get-Location).Path
    $top = git -C $start rev-parse --show-toplevel 2>$null
    $RepoRoot = if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($top)) { $top.Trim() } else { $start }
}
# A subdirectory of a checkout is judged by that checkout's root, where the marker lives.
$top = [string](git -C $RepoRoot rev-parse --show-toplevel 2>$null)
$hasWorktree = $LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($top)
if ($hasWorktree) { $RepoRoot = $top.Trim() }
$marker = Join-Path (Join-Path (Join-Path $RepoRoot 'scripts') 'ci') 'ci-mode.ps1'
if (-not $Force -and -not (Test-Path -LiteralPath $marker)) {
    # A missing marker only means "not opted in" when RepoRoot really is a checkout of -Repo.
    # Otherwise the wrong directory was inspected, and that must not open the gate.
    $origin = [string](git -C $RepoRoot remote get-url origin 2>$null)
    $identity = '^(https://([^/@]+@)?github\.com/|git@github\.com:|ssh://git@github\.com/)' + [regex]::Escape($Repo) + '(\.git)?/?$'
    # A bare clone or a .git directory has the right origin but no files, so the marker proves nothing.
    if (-not $hasWorktree -or $LASTEXITCODE -ne 0 -or $origin.Trim() -notmatch $identity) {
        Write-Result -Result 'UNVERIFIED' -Reason "cannot decide opt-in: '$RepoRoot' is not a checkout of $Repo"
        exit 2
    }
    Write-Result -Result 'SKIPPED' -Reason "repository has not opted in to the CI gate guard ('scripts/ci/ci-mode.ps1' not found)"
    exit 0
}

. (Join-Path $PSScriptRoot 'gh-invoke-lib.ps1')

# --- Head commit -------------------------------------------------------------
$sha = $HeadSha.Trim()
if ([string]::IsNullOrWhiteSpace($sha)) {
    try {
        $prJson = Invoke-GhWithTimeout -JoinOutput -Arguments @('api', "repos/$Repo/pulls/$PrNumber")
        if (-not [string]::IsNullOrWhiteSpace($prJson)) { $sha = [string](($prJson | ConvertFrom-Json).head.sha) }
    } catch { $sha = '' }
    if ([string]::IsNullOrWhiteSpace($sha)) {
        Write-Result -Result 'UNVERIFIED' -Reason 'could not read the PR head SHA from GitHub'
        exit 2
    }
}

# --- Trusted publishers ------------------------------------------------------
# Host-side only: the process environment of whoever runs the guard. Never a
# parameter, never the repository, never PR content.
$defaultCreators = @('zabotinegor', 'openvpngate-ci-gate[bot]', 'github-actions[bot]')
$rawCreators = [Environment]::GetEnvironmentVariable('CI_GATE_TRUSTED_CREATORS')
if ($null -eq $rawCreators) {
    $trustedCreators = $defaultCreators
} else {
    $trustedCreators = @($rawCreators -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($trustedCreators.Count -eq 0) {
        Write-Result -Result 'UNVERIFIED' -Reason 'CI_GATE_TRUSTED_CREATORS is set but lists no login - refusing to guess a publisher allowlist'
        exit 2
    }
}

# --- Commit statuses for that exact commit -----------------------------------
# The list endpoint, newest first, because only it carries the status 'creator'
# (the combined-status endpoint omits it). The newest status per context is the
# one that counts. Deliberately not the check-runs API.
$statusJson = $null
try {
    $statusJson = Invoke-GhWithTimeout -JoinOutput -Arguments @('api', "repos/$Repo/commits/$sha/statuses?per_page=100")
} catch { $statusJson = $null }
if ([string]::IsNullOrWhiteSpace($statusJson)) {
    Write-Result -Result 'UNVERIFIED' -Reason "could not read commit statuses for $sha from GitHub" -Extra @{ headSha = $sha }
    exit 2
}
$statuses = @()
try {
    $parsed = $statusJson | ConvertFrom-Json -NoEnumerate
    if ($parsed -isnot [System.Array]) { throw 'statuses payload is not an array' }
    $statuses = @($parsed)
} catch {
    Write-Result -Result 'UNVERIFIED' -Reason "commit status payload for $sha could not be parsed" -Extra @{ headSha = $sha }
    exit 2
}
# One page only: a full page may hide another status for the context.
if ($statuses.Count -ge 100) {
    Write-Result -Result 'UNVERIFIED' -Reason "commit status inventory for $sha may be truncated (100 or more statuses)" -Extra @{ headSha = $sha }
    exit 2
}

# Newest status for the context. The API lists newest first, so an equal or
# unparseable timestamp keeps the earlier (newer) list entry.
$match = $null
$matchAt = [DateTimeOffset]::MinValue
foreach ($candidate in $statuses) {
    if ([string]$candidate.context -cne $Context) { continue }
    $at = [DateTimeOffset]::MinValue
    $createdProp = $candidate.PSObject.Properties['created_at']
    if ($null -ne $createdProp) { [void][DateTimeOffset]::TryParse([string]$createdProp.Value, [ref]$at) }
    if ($null -eq $match -or $at -gt $matchAt) { $match = $candidate; $matchAt = $at }
}
if ($null -eq $match) {
    Write-Result -Result 'NOT_GREEN' -Reason "no '$Context' commit status on $sha - CI has not published the gate for this commit" -Extra @{ headSha = $sha; state = 'missing' }
    exit 1
}
$state = [string]$match.state
if ($state -ne 'success') {
    $desc = [string]$match.PSObject.Properties['description']?.Value
    Write-Result -Result 'NOT_GREEN' -Reason "'$Context' on $sha is '$state', not 'success'" -Extra @{ headSha = $sha; state = $state; description = $desc }
    exit 1
}

# A green status only counts when an allowlisted login published it.
$creatorLogin = ''
$creatorProp = $match.PSObject.Properties['creator']
if ($null -ne $creatorProp -and $null -ne $creatorProp.Value) {
    $loginProp = $creatorProp.Value.PSObject.Properties['login']
    if ($null -ne $loginProp -and $null -ne $loginProp.Value) { $creatorLogin = [string]$loginProp.Value }
}
if ([string]::IsNullOrWhiteSpace($creatorLogin)) {
    Write-Result -Result 'UNVERIFIED' -Reason "'$Context' on $sha is success but carries no creator login - the publisher cannot be verified" -Extra @{ headSha = $sha; state = $state }
    exit 2
}
if (-not ($trustedCreators | Where-Object { $_ -ceq $creatorLogin })) {
    Write-Result -Result 'NOT_GREEN' -Reason "'$Context' on $sha is success but was published by '$creatorLogin', which is not an allowlisted publisher" -Extra @{ headSha = $sha; state = $state; creator = $creatorLogin; untrustedCreator = $true }
    exit 1
}
Write-Result -Result 'GREEN' -Reason "'$Context' is success on $sha (published by $creatorLogin)" -Extra @{ headSha = $sha; state = $state; creator = $creatorLogin }
exit 0
