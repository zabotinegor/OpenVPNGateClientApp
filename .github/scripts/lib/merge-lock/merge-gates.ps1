<#
.SYNOPSIS
    Base evidence, helper gates and the controlled lock release around the merge.

.DESCRIPTION
    Dot-sourced by merge-pr-locked.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

# ---------------- in-lock evidence ----------------
# The exceptional route accepts only a paired scheduler rebind receipt, never the older
# ordinary ghrun, an owner-written marker, or the speculative run's title by itself.
function Get-TrustedTrainTree([string]$Base) {
    $statuses = @(Get-Json "repos/$Repo/commits/$HeadSha/statuses?per_page=100")
    if ($statuses.Count -ge 100) { return $null }
    $gate = $statuses | Where-Object { $_.context -ceq 'CI Gate' } | Select-Object -First 1
    $integ = $statuses | Where-Object { $_.context -ceq 'Integration CI Gate' } | Select-Object -First 1
    # Match the shipped CI Gate App's numeric bot user identity as well as its reserved login.
    foreach ($status in @($gate, $integ)) {
        if (-not $status -or $status.state -cne 'success' -or
            $status.creator.login -cne 'openvpngate-ci-gate[bot]' -or
            $status.creator.type -cne 'Bot' -or $status.creator.id -ne 365122605) { return $null }
    }
    if ([string]$gate.description -cnotmatch "^Emergency self-hosted CI passed \(train:([1-9][0-9]{0,14})-$Base\)$") {
        return $null
    }
    $run = $Matches[1]
    $url = "https://github.com/$Repo/actions/runs/$run"
    if ([string]$gate.target_url -cne $url -or [string]$integ.target_url -cne $url -or
        [string]$integ.description -cnotmatch "^pr=$PrNumber base=$Base tree=([0-9a-f]{40})$") {
        return $null
    }
    return $Matches[1]
}



# Strict ordinary first-attempt receipt for the exceptional independent merge route.
# Only the pinned reviewed producer can imply the deterministic merge tree from the immutable inputs.
function Get-TrustedOrdinaryMergeReceipt([string]$Base) {
    if ($Repo -cne 'zabotinegor/OpenVPNGateClientServer' -or $BaseBranch -cne 'main' -or
        $Base -cnotmatch '^[a-f0-9]{40}$' -or $HeadSha -cnotmatch '^[a-f0-9]{40}$') { return $null }
    $statuses = @(Get-Json "repos/$Repo/commits/$HeadSha/statuses?per_page=100")
    if ($statuses.Count -ge 100) { return $null }
    $gate = $statuses | Where-Object { $_.context -eq 'CI Gate' } | Select-Object -First 1
    if (-not $gate -or $gate.context -cne 'CI Gate' -or $gate.state -cne 'success' -or
        $gate.creator.id -ne 365122605 -or $gate.creator.type -cne 'Bot' -or
        $gate.creator.login -cne 'openvpngate-ci-gate[bot]' -or [string]$gate.id -cnotmatch '^[1-9][0-9]{0,18}$' -or
        $gate.description -cnotmatch '^Emergency self-hosted CI passed \(ghrun:([1-9][0-9]{0,14})-1\)$') { return $null }
    $runId = $Matches[1]
    if ($gate.target_url -cne "https://github.com/$Repo/actions/runs/$runId/attempts/1") { return $null }
    $run = Get-Json "repos/$Repo/actions/runs/$runId" -Utf8Envelope
    if (-not $run -or [string]$run.id -cne $runId -or $run.run_attempt -ne 1 -or $run.workflow_id -ne 415885948 -or
        $run.event -cne 'workflow_dispatch' -or $run.path -cne '.github/workflows/ci-emergency-self-hosted.yml' -or
        $run.status -cne 'completed' -or $run.conclusion -cne 'success' -or $run.head_branch -cne 'main' -or
        $run.head_sha -cne $Base) { return $null }
    foreach ($repository in @($run.repository, $run.head_repository)) {
        if (-not $repository -or $repository.id -ne 1084352586 -or $repository.full_name -cne $Repo) { return $null }
    }
    foreach ($actor in @($run.actor, $run.triggering_actor)) {
        if (-not $actor -or $actor.id -ne 56268079 -or $actor.login -cne 'zabotinegor') { return $null }
    }
    $prefix = [regex]::Escape("PR CI #$PrNumber · SECONDARY · Emergency PR CI pr=$PrNumber head=$HeadSha base=$Base attempt=")
    if ($run.display_title -cnotmatch "^$($prefix)[0-9a-f]{32}$") { return $null }
    $jobs = Get-Json "repos/$Repo/actions/runs/$runId/attempts/1/jobs?per_page=100"
    if (-not $jobs -or $jobs.total_count -ne 1 -or @($jobs.jobs).Count -ne 1) { return $null }
    $job = $jobs.jobs[0]
    if (-not $job -or [string]$job.run_id -cne $runId -or $job.run_attempt -ne 1 -or
        [string]$job.id -cnotmatch '^[1-9][0-9]{0,18}$' -or $job.status -cne 'completed' -or
        $job.conclusion -cne 'success' -or $job.name -cne 'Full emergency PR tests (read-only)') { return $null }
    $steps = @{}
    foreach ($step in @($job.steps)) {
        if (-not $step.name -or $steps.ContainsKey($step.name) -or $step.conclusion -cnotin @('success', 'skipped')) { return $null }
        $steps[$step.name] = $step.conclusion
    }
    foreach ($name in @('Record execution node', 'Reject unsafe runner sandbox', 'Verify live PR identity and immutable SHA',
            'Checkout trusted main control scripts', 'Checkout exact PR HEAD with no persisted token',
            'Infrastructure preflight: trusted sidecar broker control', 'Compute merge test source', 'Verify merge test source',
            'Run full mandatory API, migrations, messaging and tooling CI')) {
        if ($steps[$name] -cne 'success') { return $null }
    }
    $inventory = Get-Json "repos/$Repo/git/trees/$($Base)?recursive=1"
    if (-not $inventory -or $inventory.truncated -ne $false) { return $null }
    $contract = [ordered]@{
        '.github/workflows/ci-emergency-self-hosted.yml' = '94745db6b3d7b7a714b3a1b97cf154abae196b1a'
        'scripts/ci/ci_execution_identity.py' = '0b7334868dcf127983e82b4c31abafbe57b8a814'
        'scripts/ci/prepare_merge_source.py' = 'bc1b7fca73a573ac16f052617552a8e900d21bc0'
        'scripts/ci/run_planned_ci.sh' = 'dde2c467dcd3cd88639196be977326e7b79e3337'
    }
    foreach ($path in $contract.Keys) {
        $entry = @($inventory.tree | Where-Object { $_.path -ceq $path })
        if ($entry.Count -ne 1 -or $entry[0].type -cne 'blob' -or $entry[0].sha -cne $contract[$path]) { return $null }
    }
    return "status=$($gate.id) run=$runId attempt=1 job=$($job.id)"
}

# Exact-tree receipt emitted only by the owning CI publisher, after provider verification.
# This intentionally does not accept a guessed tree, a plain Azure CI Gate, or PR job logs.
function Get-TrustedOrdinaryAzureTree([string]$Base, [string]$Tree = "") {
    if ($Repo -cne 'zabotinegor/OpenVPNGateClientServer' -or $BaseBranch -cne 'main' -or
        $Base -cnotmatch '^[a-f0-9]{40}$' -or ($Tree -and $Tree -cnotmatch '^[a-f0-9]{40}$') -or
        $HeadSha -cnotmatch '^[a-f0-9]{40}$' -or [string]$PrNumber -cnotmatch '^[1-9][0-9]{0,9}$') { return $null }
    $statuses = @(Get-Json "repos/$Repo/commits/$HeadSha/statuses?per_page=100")
    if ($statuses.Count -ge 100) { return $null }
    $gate = $statuses | Where-Object { $_.context -ceq 'CI Gate' } | Select-Object -First 1
    $receipt = $statuses | Where-Object { $_.context -ceq 'Ordinary Azure Tree' } | Select-Object -First 1
    foreach ($status in @($gate, $receipt)) {
        if (-not $status -or $status.state -cne 'success' -or
            $status.creator.login -cne 'openvpngate-ci-gate[bot]' -or
            $status.creator.id -ne 365122605 -or $status.creator.type -cne 'Bot' -or
            [string]$status.id -cnotmatch '^[1-9][0-9]{0,18}$') { return $null }
    }
    if ($gate.description -cnotmatch "^Emergency self-hosted CI passed \(azbuild:([0-9]{8})-$Base\)$") { return $null }
    $build = [long]$Matches[1]
    if ($build -lt 1 -or $receipt.target_url -cne "https://dev.azure.com/YahorZabotsin/OpenVPNGate%20CI/_build/results?buildId=$build") { return $null }
    $expectedReceipt = "^v1 pr=$PrNumber gate=$($gate.id) base=$Base tree=([a-f0-9]{40})$"
    if ($receipt.description -cnotmatch $expectedReceipt -or ($Tree -and $Matches[1] -cne $Tree)) { return $null }
    return "status=$($gate.id) receipt=$($receipt.id) azbuild=$build"
}


function Test-BaseEvidence([string]$B, [string]$T) {
    $statuses = @(Get-Json "repos/$Repo/commits/$HeadSha/statuses?per_page=100")
    $trusted = Get-TrustedCreators
    $integ = $statuses | Where-Object { $_.context -eq 'Integration CI Gate' } | Select-Object -First 1
    if ($integ -and $integ.state -eq 'success' -and ($trusted -contains [string]$integ.creator.login) -and
        [string]$integ.description -ceq "pr=$PrNumber base=$B tree=$T") {
        return [pscustomobject]@{ Ok = $true; Kind = 'integration-ci-gate'; Detail = [string]$integ.description }
    }
    $gate = $statuses | Where-Object { $_.context -eq 'CI Gate' } | Select-Object -First 1
    # A merge-train speculative stack (ADR 0009 v4) is never merge evidence: only the trusted rebind turns its result into
    # an Integration CI Gate. Refuse a gate that names a stack, whatever else it carries.
    if ($gate -and [string]$gate.description -match 'stack=') {
        return [pscustomobject]@{ Ok = $false; Kind = 'pr-ci-gate'; Detail = 'a merge-train stack run is never merge evidence' }
    }
    # A cloud node whose provider this script cannot read (Azure DevOps, CircleCI) publishes self-describing evidence: the
    # trusted controller verified build <id> (Azure) or pipeline <uuid> (CircleCI) of this head on the named base and wrote
    # `azbuild:<id>-<base>` / `ccbuild:<uuid>-<base>` into the CI Gate. Only a CI Gate from a trusted creator counts, and
    # only for the live base.
    if ($gate -and $gate.state -eq 'success' -and ($trusted -contains [string]$gate.creator.login) -and
        [string]$gate.description -match '\((?:azbuild:[0-9]{8,}|ccbuild:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})-([0-9a-f]{40})\)$') {
        if ($Matches[1] -eq $B) { return [pscustomobject]@{ Ok = $true; Kind = 'pr-ci-gate'; Detail = [string]$gate.description } }
        return [pscustomobject]@{ Ok = $false; Kind = 'pr-ci-gate'; Detail = "CI Gate tested base $($Matches[1]), live base is $B" }
    }
    if ($gate -and $gate.state -eq 'success' -and [string]$gate.description -match 'ghrun:(\d+)-(\d+)') {
        $run = Get-Json "repos/$Repo/actions/runs/$($Matches[1])"
        $title = if ($run) { [string]$run.display_title } else { '' }
        if ($title -like 'PR CI train *' -or $title -match '(?:^|\s)stack=') {
            return [pscustomobject]@{ Ok = $false; Kind = 'pr-ci-gate'; Detail = 'a merge-train stack run is never merge evidence' }
        }
        if ($title -match "(?:^|\s)pr=$PrNumber head=$HeadSha base=([0-9a-f]{40})(?:\s|$)") {
            if ($Matches[1] -eq $B) { return [pscustomobject]@{ Ok = $true; Kind = 'pr-ci-gate'; Detail = $title } }
            return [pscustomobject]@{ Ok = $false; Kind = 'pr-ci-gate'; Detail = "CI Gate tested base $($Matches[1]), live base is $B" }
        }
    }
    [pscustomobject]@{ Ok = $false; Kind = 'none'; Detail = "no CI evidence of head $HeadSha on base $B (request Integration CI for pr=$PrNumber base=$B)" }
}

function Invoke-Helper([string]$Script, [string[]]$HelperArgs) {
    $o = & pwsh -NoProfile -NonInteractive -File $Script @HelperArgs 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $null; try { $j = $o.Trim() | ConvertFrom-Json } catch { $j = $null }
    [pscustomobject]@{ Exit = $code; Json = $j; Raw = $o.Trim() }
}

# Observability only: reporting a valid CLEAN never changes the BLOCKED outcome.
function Get-BlockedMergeReadiness([string]$Base, [string]$PreviewBase) {
    $outcome = [ordered]@{
        code = 'stale-github-preview'
        state = 'blocked'
        clean = 'unverified'
        headline = 'Merge blocked'
        detail = 'GitHub supplied a merge preview for an older base, and no supported exact tree receipt is available.'
        head = $HeadSha
        base = $Base
        previewBase = $PreviewBase
    }
    try {
        $cert = Invoke-Helper $CertificateScript @('-Repo', $Repo, '-PrNumber', "$PrNumber",
            '-ExpectedHeadSha', $HeadSha, '-Enforcement', 'required')
        if ($cert.Exit -eq 0 -and $cert.Json -and [string]$cert.Json.result -ceq 'CLEAN_CURRENT' -and
            [string]$cert.Json.headSha -ceq $HeadSha -and
            [string]$cert.Json.PSObject.Properties['baseRef']?.Value -ceq $BaseBranch -and
            [string]$cert.Json.PSObject.Properties['baseSha']?.Value -ceq $Base) {
            $outcome.clean = 'current'
            $outcome.headline = 'CLEAN present — merge blocked'
        }
    } catch {
        # An unreadable certificate affects only the display, not locking or the merge decision.
        Note 'unable to confirm current CLEAN for blocked-merge readiness'
    }
    return $outcome
}

# Informational comment only, never a check, replacement certificate or source of merge authority.
# Called while the merge lock is held, so another conforming guard cannot create a competing copy.
function Publish-BlockedMergeReadiness([System.Collections.IDictionary]$Readiness) {
    if ($Readiness.clean -cne 'current' -or $Readiness.state -cne 'blocked' -or
        $Readiness.code -cne 'stale-github-preview' -or $Readiness.head -cne $HeadSha -or
        $Readiness.base -cnotmatch '^[a-f0-9]{40}$' -or $Readiness.previewBase -cnotmatch '^[a-f0-9]{40}$') { return }
    try {
        $current = Get-Pr $PrNumber
        if ([string]$current.state -cne 'open' -or $current.draft -ne $false -or
            [string]$current.head.sha -cne $HeadSha -or [string]$current.base.ref -cne $BaseBranch -or
            (Get-MainSha) -cne $Readiness.base) { return }
        $actor = Get-Json 'user'
        if (-not $actor -or [string]$actor.id -cnotmatch '^[1-9][0-9]{0,18}$') { return }
        $comments = @(Get-Json "repos/$Repo/issues/$PrNumber/comments?per_page=100")
        if ($comments.Count -ge 100) { return }  # cannot prove uniqueness from truncated history
        $marker = "merge-readiness-observation:v1 pr=$PrNumber"
        $prefix = "<!-- $marker "
        $owned = @($comments | Where-Object { [string]$_.user.id -ceq [string]$actor.id -and
            ([string]$_.body).Contains($prefix, [StringComparison]::Ordinal) })
        if ($owned.Count -gt 1) { return }
        $snapshot = "$marker head=$HeadSha base=$($Readiness.base) blocker=$($Readiness.code)"
        if ($owned.Count -eq 1 -and ([string]$owned[0].body).Contains("<!-- $snapshot -->", [StringComparison]::Ordinal)) { return }
        $body = @(
            '**CLEAN present · merge blocked**'
            ''
            $Readiness.detail
            ''
            "Snapshot: PR head $HeadSha; current base $($Readiness.base); GitHub preview base $($Readiness.previewBase)."
            'This is informational; the CLEAN certificate and required checks are unchanged.'
            ''
            "<!-- $snapshot -->"
        ) -join [Environment]::NewLine
        $args = if ($owned.Count -eq 0) { @('api','-X','POST',"repos/$Repo/issues/$PrNumber/comments") }
                else {
                    if ([string]$owned[0].id -cnotmatch '^[1-9][0-9]{0,18}$') { return }
                    @('api','-X','PATCH',"repos/$Repo/issues/comments/$($owned[0].id)")
                }
        $sent = Invoke-Gh ($args + @('-f', "body=$body")) -TimeoutSeconds 10
        $id = if ($sent.Ok) { try { ($sent.Out | ConvertFrom-Json).id } catch { $null } } else { $null }
        if ([string]$id -cnotmatch '^[1-9][0-9]{0,18}$') { return }
        $back = Get-Json "repos/$Repo/issues/comments/$id"
        if ($back -and [string]$back.user.id -ceq [string]$actor.id -and
            ([string]$back.body).Contains("<!-- $snapshot -->", [StringComparison]::Ordinal)) {
            Note "informational blocked-merge readiness persisted (comment $id)"
        }
    } catch {
        # A comment failure cannot change the gate decision, lock release or block reason.
        Note 'informational blocked-merge readiness could not be confirmed'
    }
}

function Block([string]$Reason, [hashtable]$Extra = @{}) { Remove-OwnLock; Finish 'BLOCKED' 1 $Reason $Extra }

# ---------------- controlled release ----------------
function Invoke-ControlledRelease {
    if (-not $ConfirmNoPendingRequest) { Finish 'ERROR' 2 '-ReleaseSubmitRecord requires -ConfirmNoPendingRequest, given only after establishing that the old merge request can no longer arrive' }
    $lock = Read-Lock
    if (-not $lock -or $lock.TagSha -ne $ReleaseSubmitRecord) { Finish 'ERROR' 2 "the lock does not point to record $ReleaseSubmitRecord (now $(if ($lock) { $lock.TagSha } else { 'absent' })); nothing changed" }
    $h = $lock.Holder
    if (-not $h -or $h.phase -ne 'submit' -or $h.pr -ne "$PrNumber" -or $h.head -ne $HeadSha) { Finish 'ERROR' 2 'the record is not a submit record of this PR and head; nothing changed' }
    if (-not (Test-Expired $h)) { Finish 'ERROR' 2 'the record lease has not expired; nothing changed' }
    $pr = Invoke-Fence (Get-Pr $PrNumber)
    if ($pr.merged -eq $true) {
        # The submission settled as a merge: normal recovery verifies and persists it.
        $rec = Invoke-StaleRecovery $lock
        if ($rec -eq 'acquired') { Remove-OwnLock }
        Finish 'ALREADY_MERGED' 7 'the submission settled as a merge; reconciled instead of released' @{ merge = [string]$pr.merge_commit_sha; lockReleased = $script:Released; busy = $script:BusyReason }
    }
    if ([string]$pr.state -eq 'open' -and $pr.draft -ne $true) { Finish 'ERROR' 2 'the PR could not be fenced to draft; nothing released' }
    $marker = "merge-lock:v2 controlled-release pr=$PrNumber head=$HeadSha record=$ReleaseSubmitRecord base=$($h.base) tree=$($h.tree)"
    if (-not (Publish-Evidence "$PrNumber" "Merge lock: controlled release of the unresolved submission record $ReleaseSubmitRecord (submitted $($h.submitted)). The PR is unmerged and stays draft; mark it ready only for a new merge run." $marker)) {
        Finish 'ERROR' 2 'the controlled-release record could not be persisted; nothing released'
    }
    $now = Set-LockRef $ReleaseSubmitRecord $Zero
    if ($now -ne $Zero) { Finish 'ERROR' 2 "the release swap was not applied (lock now $now)" }
    Finish 'SUBMIT_RECORD_RELEASED' 11 "record $ReleaseSubmitRecord released; PR #$PrNumber left as draft" @{ lockReleased = $true }
}

function Complete-AlreadyMergedPr {
    if ($pr0.merged -eq $true) {
        # A crash after submit leaves this PR's submit record: verify against it, persist, then release (CAS).
        $extra = @{ merge = [string]$pr0.merge_commit_sha }
        $lock = Read-Lock
        if ($lock -and $lock.Holder -and $lock.Holder.phase -eq 'submit' -and $lock.Holder.pr -eq "$PrNumber" -and $lock.Holder.head -eq $HeadSha) {
            $rec = Invoke-StaleRecovery $lock
            if ($rec -eq 'acquired') { Remove-OwnLock }
            $v = Get-IntentVerdict $lock.Holder ([string]$pr0.merge_commit_sha)
            $extra.verdict = $v.Verdict; $extra.base = $lock.Holder.base; $extra.tree = $lock.Holder.tree; $extra.mergeTree = $v.Tree
            $extra.evidencePersisted = ($rec -eq 'acquired'); $extra.lockReleased = $script:Released
            if ($rec -ne 'acquired') {
                Finish 'MERGED_EVIDENCE_PENDING' 10 "PR #$PrNumber is merged ($($v.Verdict)), but its verdict could not be persisted yet ($($script:BusyReason)); the submit record is kept" $extra
            }
        }
        Finish 'ALREADY_MERGED' 7 "PR #$PrNumber is already merged as $($pr0.merge_commit_sha); never re-sent" $extra
    }
}
