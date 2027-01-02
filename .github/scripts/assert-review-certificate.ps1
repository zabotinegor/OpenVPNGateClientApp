#Requires -Version 7
<#
.SYNOPSIS
    Merge-time gate: an "Automated Code Review Passed" certificate may authorize a merge only
    when it is certified for exactly the CURRENT live PR HEAD and base tip.

.DESCRIPTION
    Invariant: PR HEAD != Certified HEAD -> MERGE BLOCKED.

    Everything is read from live GitHub, never from cached orchestration state:
      - the PR head SHA and state, and the live base-branch tip;
      - certificate comments (paginated), accepted only from trusted issuer logins;
      - mergeability and the current-HEAD check-run / status inventory.

    Certificate acceptance (all required):
      - comment author is a trusted issuer (default: the repository owner login, or the
        comma separated REVIEW_CERT_TRUSTED_ISSUERS); look-alike comments from anyone else are
        ignored and counted as 'spoofedCertificates';
      - never edited after creation;
      - versioned marker parses, matches the visible fields, repo and PR, and the
        fingerprint recomputes from the marker fields (integrity digest, not a signature);
      - head == live PR head and base == live base-branch tip (AUTO_PR_BASE_SYNC_ENABLED=false: a certified
        base that is a verified ANCESTOR of the live tip is accepted; a pure base advance never stales it;
        enabled/unresolved policy stays strict, and a real conflict still blocks via the live mergeable check);
      - live mergeable == true, live current-HEAD CI complete, non-empty and all success;
      - the PR head is read again after the evidence reads and must not have moved.

    Enforcement boundary (-Enforcement):
      auto     (default) NOT_APPLICABLE (exit 0) when the PR carries no autonomous-review
               artefact from a trusted issuer (the certificate service never engaged, so
               non-certificate SDLC flows are not blocked). As soon as ANY trusted
               orchestrator/reviewer/certificate artefact exists, a CURRENT certificate is required.
      required a CURRENT certificate is always required.

    Results (one JSON line on stdout) and exit codes:
      CLEAN_CURRENT  (0) certificate is valid for the live HEAD/base; merge may proceed with
                         `gh pr merge --match-head-commit <headSha>`.
      NOT_APPLICABLE (0) auto mode, certificate service never engaged for this PR.
      CLEAN_STALE    (1) a valid certificate exists but for another HEAD or base ->
                         BLOCKED: stale-review-certificate; re-enter the review lifecycle.
      BLOCKED        (1) certificate missing/malformed/spoofed, CI not green, not MERGEABLE,
                         expected head differs, or head moved while verifying.
      UNVERIFIED     (2) GitHub unreadable. Callers treat every non-zero exit as a block.

    'lifecycle' mirrors the canonical states: CLEAN_CURRENT, CLEAN_STALE, WAITING_REVIEWERS,
    WAITING_CI, BLOCKED. ACTION_NEEDED is published by the orchestrator watch, not here.
    An owner approval or a base-only waiver NEVER converts a non-zero result into a pass.

.PARAMETER ExpectedHeadSha
    Optional full 40-char SHA the caller verified earlier; a different live head blocks.

.PARAMETER GhCommand
    Test seam: replaces the GitHub CLI. Leave at the default.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repo,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$PrNumber,
    [string]$ExpectedHeadSha = '',
    [string[]]$TrustedIssuers = @(),
    [ValidateSet('auto','required')][string]$Enforcement = 'auto',
    [ValidateSet('auto','enabled','disabled')][string]$BaseSyncPolicy = 'auto',
    [string]$GhCommand = 'gh',
    # Test seam for the carried-review chain check: replaces the GitHub git remote. Refused unless the test suite opts in.
    [string]$CarryRemoteUrl = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'github-utf8-api.ps1')
. (Join-Path $PSScriptRoot 'review-carry-chain.ps1')
if ($CarryRemoteUrl -and $env:REVIEW_CARRY_TEST_SEAMS -ne '1') {
    [pscustomobject]@{ result = 'UNVERIFIED'; lifecycle = 'BLOCKED'; reason = '-CarryRemoteUrl is a test seam and is refused'; repository = $Repo; prNumber = $PrNumber } | ConvertTo-Json -Compress
    exit 2
}

function Write-Result {
    param([string]$Result, [string]$Lifecycle, [string]$Reason, [hashtable]$Extra = @{})
    $out = [ordered]@{ result = $Result; lifecycle = $Lifecycle; reason = $Reason; repository = $Repo; prNumber = $PrNumber }
    foreach ($k in $Extra.Keys) { $out[$k] = $Extra[$k] }
    [pscustomobject]$out | ConvertTo-Json -Depth 6 -Compress
}

. (Join-Path $PSScriptRoot 'lib/merge-guard/certificate-github.ps1')
. (Join-Path $PSScriptRoot 'lib/merge-guard/certificate-comments.ps1')

$CleanIssuerLogin = 'openvpngate-clean-issuer[bot]'
$CleanIssuerAppId = 6070061

$extra = @{}
try {
    $live = Get-LivePr
    $extra['headSha'] = $live.Head
    if ($live.State -ne 'open') {
        Write-Result 'BLOCKED' 'BLOCKED' "PR is $($live.State), not open" $extra; exit 1
    }
    if ($ExpectedHeadSha) {
        if ($ExpectedHeadSha -notmatch '^[0-9a-fA-F]{40}$') { throw '-ExpectedHeadSha must be a full 40-char SHA' }
        if ($ExpectedHeadSha.ToLowerInvariant() -ne $live.Head) {
            $extra['expectedHeadSha'] = $ExpectedHeadSha.ToLowerInvariant()
            Write-Result 'BLOCKED' 'CLEAN_STALE' 'stale-review-certificate: live PR head differs from the head verified earlier' $extra; exit 1
        }
    }
    # The PR's own base.sha is stale; the live base-branch tip is authoritative.
    $baseTip = (Invoke-Gh "repos/$Repo/git/ref/heads/$($live.BaseRef)").object.sha
    $baseTip = ([string]$baseTip).ToLowerInvariant()
    if ($baseTip -notmatch '^[0-9a-f]{40}$') { throw 'Live base tip is not a full SHA' }
    $extra['baseRef'] = $live.BaseRef
    $extra['baseSha'] = $baseTip

    $issuers = @($TrustedIssuers | Where-Object { $_ })
    if ($issuers.Count -eq 0 -and $env:REVIEW_CERT_TRUSTED_ISSUERS) {
        $issuers = @($env:REVIEW_CERT_TRUSTED_ISSUERS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    # GitHub reserves "[bot]" logins for Apps, so the issuer login cannot be registered by a user.
    if ($issuers.Count -eq 0) { $issuers = @($Repo.Split('/')[0], $CleanIssuerLogin) }

    $comments = @()
    for ($page = 1; $page -le 30; $page++) {
        $chunk = @(Invoke-Gh "repos/$Repo/issues/$PrNumber/comments?per_page=100&page=$page")
        $comments += $chunk
        if ($chunk.Count -lt 100) { break }
        if ($page -eq 30) { throw 'Certificate comment inventory may be truncated' }
    }

    $title = 'Automated Code Review Passed'
    $markerRx = [regex]'<!-- openvpngate-review-pass:v1 repo=(?<repo>\S+) pr=(?<pr>\d+) head=(?<head>[0-9a-f]{40}) base=(?<base>[0-9a-f]{40}) basis=(?<basis>dual_clean|all_rejected) evidence_sha256=(?<ev>[0-9a-f]{64}) fingerprint_sha256=(?<fp>[0-9a-f]{64}) -->'
    . Read-ReviewCertificates
    $extra['certificatesFound'] = $certs.Count
    $extra['spoofedCertificates'] = $spoofed
    $extra['malformedCertificates'] = $malformed

    if ($certs.Count -eq 0 -and $malformed -eq 0 -and $Enforcement -eq 'auto' -and -not $engaged) {
        Write-Result 'NOT_APPLICABLE' 'NOT_APPLICABLE' 'No autonomous-review artefact from a trusted issuer; certificate gate does not apply (Enforcement=auto)' $extra
        exit 0
    }

    $atHead = @($certs | Where-Object { $_.Head -eq $live.Head })
    if ($certs.Count -eq 0) {
        $reason = if ($malformed -gt 0) { 'certificate-malformed: trusted certificate comment failed validation' } else { 'certificate-missing: no valid Automated Code Review Passed certificate' }
        Write-Result 'BLOCKED' 'WAITING_REVIEWERS' $reason $extra; exit 1
    }
    if ($atHead.Count -eq 0) {
        $extra['certifiedHeads'] = @($certs | ForEach-Object { $_.Head } | Select-Object -Unique)
        Write-Result 'CLEAN_STALE' 'CLEAN_STALE' 'BLOCKED: stale-review-certificate - no certificate covers the current PR head' $extra; exit 1
    }
    $current = @($atHead | Where-Object { $_.Base -eq $baseTip } | Sort-Object Created | Select-Object -Last 1)
    if ($current.Count -eq 0 -and (Test-BaseSyncDisabled)) {
        # Disabled mode: the certificate for this exact HEAD stays current when its base is an ancestor of the
        # live base tip (a pure base advance). Real conflicts are still caught by the live mergeable check, CI by
        # the live current-HEAD inventory, and the certificate itself by the trusted/unedited/marker checks.
        foreach ($cand in @($atHead | Sort-Object Created -Descending)) {
            $cmp = Invoke-Gh "repos/$Repo/compare/$($cand.Base)...$baseTip"
            if ([string]$cmp.status -in @('ahead','identical') -and [int]$cmp.behind_by -eq 0) {
                $current = @($cand)
                $extra['baseAdvancedSinceCertificate'] = $true
                $extra['certifiedBaseSha'] = $cand.Base
                break
            }
        }
    }
    if ($current.Count -eq 0) {
        $extra['certifiedBaseShas'] = @($atHead | ForEach-Object { $_.Base } | Select-Object -Unique)
        Write-Result 'CLEAN_STALE' 'CLEAN_STALE' 'BLOCKED: stale-review-certificate - base branch moved since the certificate; fresh mergeability required' $extra; exit 1
    }
    $cert = $current[0]
    $extra['certificateCommentId'] = $cert.Id
    $extra['basis'] = $cert.Basis
    if ($null -ne $cert.PSObject.Properties['Reviewed'] -and $cert.Reviewed) { $extra['reviewCarriedFrom'] = $cert.Reviewed }

    # Live evidence for the current head/base, never the certificate's own claims.
    if ($live.Mergeable -ne $true) {
        Write-Result 'BLOCKED' 'BLOCKED' 'mergeable-not-confirmed: GitHub does not report the PR as MERGEABLE for this head/base' $extra; exit 1
    }
    $runList = @(Get-CompleteCiInventory -Path "repos/$Repo/commits/$($live.Head)/check-runs" -ItemsKey 'check_runs' -IdentityKey 'id')
    $statList = @(Get-CompleteCiInventory -Path "repos/$Repo/commits/$($live.Head)/status" -ItemsKey 'statuses' -IdentityKey 'context' -ExpectedSha $live.Head)
    # 'Review Gate' is the host's CI admission signal, never CI evidence.
    $statList = @($statList | Where-Object { $_.context -ne 'Review Gate' })
    if ($runList.Count -eq 0 -and $statList.Count -eq 0) {
        Write-Result 'BLOCKED' 'WAITING_CI' 'ci-missing: no current-HEAD check evidence' $extra; exit 1
    }
    if (@($runList | Where-Object { $_.status -ne 'completed' }).Count -gt 0 -or
        @($statList | Where-Object { $_.state -eq 'pending' }).Count -gt 0) {
        Write-Result 'BLOCKED' 'WAITING_CI' 'ci-pending: current-HEAD checks have not completed' $extra; exit 1
    }
    # Same semantics as the host CLEAN verifier: skipped/neutral checks (e.g. an external reviewer app
    # that opts out) neither pass nor fail; every other non-success blocks, and at least one real success
    # is still required so a skipped-only head can never certify.
    $okRuns = @($runList | Where-Object { $_.conclusion -eq 'success' })
    $badRuns = @($runList | Where-Object { $_.conclusion -notin @('success', 'skipped', 'neutral') -or ([string]$_.head_sha).ToLowerInvariant() -ne $live.Head })
    $badStat = @($statList | Where-Object { $_.state -ne 'success' })
    if ($badRuns.Count -gt 0 -or $badStat.Count -gt 0) {
        Write-Result 'BLOCKED' 'BLOCKED' 'ci-not-green: a current-HEAD check is not success' $extra; exit 1
    }
    if (($okRuns.Count + @($statList).Count) -eq 0) {
        Write-Result 'BLOCKED' 'WAITING_CI' 'ci-missing: only skipped or neutral checks, no successful check' $extra; exit 1
    }

    # TOCTOU window: nothing may have moved while the evidence was read.
    $again = Get-LivePr
    $tipAgain = ([string](Invoke-Gh "repos/$Repo/git/ref/heads/$($again.BaseRef)").object.sha).ToLowerInvariant()
    if ($again.Head -ne $live.Head -or $tipAgain -ne $baseTip -or $again.State -ne 'open') {
        Write-Result 'BLOCKED' 'CLEAN_STALE' 'stale-review-certificate: head or base moved while verifying' $extra; exit 1
    }
    # The first snapshot's mergeable value may predate the base-tip read (a base advance in between would pair a
    # certificate for base A with mergeability computed at A). The final snapshot is read after the tip was first
    # observed and before it was confirmed unchanged, so its mergeable value is bound to the accepted base. Fail
    # closed on false, null (GitHub still computing) or anything else.
    if ($again.Mergeable -ne $true) {
        Write-Result 'BLOCKED' 'BLOCKED' 'mergeable-not-confirmed: the final live read does not report the PR as MERGEABLE for the accepted base' $extra; exit 1
    }
    $extra['mergeMatchHeadCommit'] = $live.Head
    Write-Result 'CLEAN_CURRENT' 'CLEAN_CURRENT' "Certificate $($cert.Id) covers live head $($live.Head) and base $baseTip; merge with --match-head-commit" $extra
    exit 0
} catch {
    Write-Result 'UNVERIFIED' 'BLOCKED' "GitHub state could not be verified: $($_.Exception.Message)" $extra
    exit 2
}
