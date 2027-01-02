#Requires -Version 7
<#
.SYNOPSIS
    The single guarded merge executor for gate-enforced repositories. It takes a repository-wide merge lock,
    re-validates every merge precondition inside the lock, records the validated evidence durably, merges bound
    to the verified head, reconciles an uncertain outcome without re-sending, and verifies the merge commit.

.DESCRIPTION
    The merge serialization ADR of the gate-enforced product repository defines this contract.

    LOCK (compare-and-swap on one ref)
      * The lock is one fixed ref, refs/tags/merge-lock. It points to an unreferenced root commit object (a "lock
        record", created with the git data API) whose message is "merge-lock v2 phase=<held|submit> ...". A commit
        is used because GraphQL updateRefs accepts only commit objects as targets ("Invalid object type tag").
      * Every change of the ref is an atomic compare-and-swap (GraphQL updateRefs with beforeOid): acquire is
        zero -> ours, release is ours -> zero, takeover of a stale lock is stale -> ours. A swap whose expected
        value no longer matches changes nothing, so two participants can never both win, and a participant can
        never delete or replace a lock it does not hold. GitHub reports a rejected swap only as a generic error,
        so every outcome is decided by reading the ref back, never by the response alone.
      * If the compare-and-swap is unavailable (permission, API change), the run fails closed: ERROR, and no
        lock is ever removed by a plain delete.

    FENCING THE HOLDER
      * phase=held: the holder validates. It can send the merge only after it swaps its own held record for a
        submit record (held -> submit). That swap succeeds only while the ref still points to its held record.
        A holder that was superseded (lease expired, lock taken over) loses that swap and never sends:
        LOST_LOCK. This covers slow helpers, suspension, standby and network delays in the validation phase.
      * phase=submit: the record carries the validated in-lock base B, the head H, GitHub's test merge S and
        its tree T. It is written BEFORE the merge request, so it survives a crash and lets any participant
        verify the merge later, even after GitHub's test merge is gone.

    STALE-LOCK RECOVERY
      * held record, lease expired: takeover by compare-and-swap. No fencing is needed (see above).
      * submit record whose PR is merged: the guarded merge is settled. Its verdict is computed from the submit
        record and PERSISTED (comment posted and read back) BEFORE the takeover; if that fails, no takeover.
      * submit record whose PR is not merged: the submitted request may still be in flight (a suspended or
        partitioned holder; process termination does not prove a sent request has settled). This is never
        recovered automatically. After the lease, the open PR is fenced to draft (GitHub refuses to merge a
        draft) and the lock is KEPT: LOCK_STALE_MANUAL. Re-opening the PR does not release anything; the next
        run fences it again. Only the controlled release below removes such a record.
      * A record that cannot be read is never removed automatically (LOCK_BUSY, for an operator).
      * "merge-lock cd-approval v1 repo= sha= run= started= expires_at=" is held by the production CD approval chain
        (it installs and deploys an approved main tip; it never merges). Before expires_at it is LOCK_BUSY with
        "production CD approval chain in progress (run <id>)"; after it, it is taken over by one compare-and-swap
        (no verdict to persist, never a delete). A record for another repository or with a malformed field is
        unreadable. It is never a submit record, so a controlled release refuses it.

    CONTROLLED RELEASE OF AN UNRESOLVED SUBMIT RECORD
      -ReleaseSubmitRecord <record sha> -ConfirmNoPendingRequest, run for the record's own PR and head, after
      the operator has established that the old request can no longer arrive (the executor process is gone and
      the PR stayed unmerged well past its submit time plus the merge timeout and reconciliation window). It
      requires an expired lease and a still-unmerged PR, fences the PR to draft, persists a recovery record,
      and then releases the lock by compare-and-swap. Marking the PR ready again is a separate, later step.

    IN-LOCK CHECK (all of it runs after the lock is acquired)
      * B, the live tip of main, is read. The PR must be open, not a draft, based on main, not merged, and its
        head must equal -HeadSha (H).
      * Normally S is GitHub's test merge with exact parents [B, H] and its tree is T.
        For an otherwise mergeable same-repo PR to main whose cached S has parents [ancestor, H],
        compute T independently by merging exact authenticated Git refs in a clean object store.
        The independent route is limited to disjoint additions and modifications from one common ancestor.
        This path requires the exact trusted Integration CI Gate for T; ordinary CI cannot substitute.
      * The trusted "CI Gate" on H must be GREEN (assert-ci-gate.ps1 -Force). There must also be evidence that
        H was tested against B, from either of these:
          - an "Integration CI Gate" status on H, from a trusted publisher, with the description
            "pr=<n> base=<B> tree=<T>";
          - the newest CI Gate's ghrun:<run>-<attempt> run, whose title names "pr=<n> head=<H> base=<B>".
      * The certificate must be CLEAN_CURRENT (assert-review-certificate.ps1 -Enforcement required).
      * There must be 0 unresolved review threads (get-pr-review-threads.ps1 -UnresolvedOnly).
      * main and the PR are read again. If either moved, the result is BLOCKED.
      * The local lease budget must still cover the merge timeout and the reconciliation window.
      * The submit record (B, H, S, T) is swapped in; only then is the merge sent.

    MERGE AND RECONCILIATION
      * The merge runs once: gh pr merge <n> --squash --match-head-commit <H>.
      * If the outcome is uncertain, the request is never sent again. The live PR is polled:
          - merged: verification continues;
          - a definitive refusal, with the PR still open: MERGE_REFUSED, and the lock is released;
          - no answer within the window: UNCERTAIN, and the submit record stays HELD for reconciliation.

    POST-MERGE VERIFICATION AND DURABLE EVIDENCE
      * verified: parents(M) == [B] and tree(M) == T (the submit record's values).
      * untested_tree: the merged tree is not the tested tree. Exit code 4 is the owner alert.
      * untested_tree_head_equal: the same, but tree(M) equals tree(H).
      * The verdict is durable only when its PR comment (marker "merge-lock:v2 verdict=...") has been posted AND
        read back. The lock is released only after that. If it cannot be persisted, the submit record is kept,
        so any participant re-derives the same verdict from the record and the merge commit and persists it:
        MERGED_EVIDENCE_PENDING. A merge is never reported as MERGED_VERIFIED without persisted evidence.

    WHAT THIS DOES NOT GUARANTEE (do not claim more than GitHub provides)
      * A GitHub merge binds only the head (sha=H). It has NO compare-and-swap on the base. Main can still move
        between the last re-read and the merge.
      * Merges that do not participate in the lock bypass it entirely: the GitHub UI, another token, or an agent
        without the PreToolUse hook. Neither the lock nor the draft fence stops them. These cases are DETECTED
        afterwards (the verdict, plus the post-merge Main CI on main), not prevented.

    Exit codes:
      0  MERGED_VERIFIED (verdict persisted)
      1  BLOCKED (a precondition failed; nothing merged; lock released)
      2  ERROR (could not evaluate; nothing sent by this run)
      3  LOCK_BUSY (a live lease, an unreadable record, or another PR's evidence still pending)
      4  MERGED_UNTESTED_TREE (owner alert; verdict persisted)
      5  UNCERTAIN (outcome unknown; submit record deliberately held)
      6  MERGE_REFUSED (GitHub refused; PR not merged)
      7  ALREADY_MERGED (reconciled, never re-sent)
      8  LOST_LOCK (this run was superseded before sending; nothing sent)
      9  LOCK_STALE_MANUAL (an unresolved submit record; PR fenced, lock kept for controlled release)
      10 MERGED_EVIDENCE_PENDING (merged; the verdict could not be persisted; submit record kept)
      11 SUBMIT_RECORD_RELEASED (controlled release done; PR left as draft)

.EXAMPLE
    pwsh -NoProfile -File .github/scripts/merge-pr-locked.ps1 -Repo zabotinegor/OpenVPNGateClientServer `
        -PrNumber 432 -HeadSha <sha> -Subject "Title (#432)" -Body "Body"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repo,
    [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$PrNumber,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$HeadSha,
    [string]$Subject = '',
    [string]$Body = '',
    [string]$BaseBranch = 'main',
    [ValidateRange(1, 1440)][int]$LeaseMinutes = 15,
    [ValidateRange(0, 3600)][int]$WaitSeconds = 300,
    [ValidateRange(1, 600)][int]$MergeTimeoutSeconds = 120,
    [ValidateRange(0, 3600)][int]$ReconcileSeconds = 180,
    [ValidateRange(0, 60)][int]$PollSeconds = 5,
    # Controlled release of an unresolved submit record (see the help). Never used by the normal merge path.
    [ValidatePattern('^([0-9a-f]{40})?$')][string]$ReleaseSubmitRecord = '',
    [switch]$ConfirmNoPendingRequest,
    # Test seams: the helper scripts are verified by their own suites.
    [string]$CiGateScript = (Join-Path $PSScriptRoot 'assert-ci-gate.ps1'),
    [string]$CertificateScript = (Join-Path $PSScriptRoot 'assert-review-certificate.ps1'),
    [string]$ThreadsScript = (Join-Path $PSScriptRoot 'get-pr-review-threads.ps1'),
    [string]$TreeProofScript = '',
    # Optional strict contract. It must not be silently reduced to a head-only merge.
    [ValidatePattern('^[0-9a-f]{40}$')][string]$ExpectedBaseSha
)

$ErrorActionPreference = 'Stop'
$LockRef = 'tags/merge-lock'
$Zero = '0' * 40
$sha40 = '^[0-9a-f]{40}$'
$script:OurTag = $null
$script:AcquiredAt = $null
$script:MergeSent = $false
$script:Released = $false
$script:RepoId = $null
$script:RecordTree = $null
$script:BusyReason = ''
$script:FenceConfirmed = $false
$script:Log = [System.Collections.Generic.List[string]]::new()

function Note([string]$Text) { $script:Log.Add("$((Get-Date).ToUniversalTime().ToString('s'))Z $Text"); Write-Verbose $Text }

. (Join-Path $PSScriptRoot 'bounded-process-lib.ps1')
foreach ($libraryPart in @(
        'merge-github',
        'merge-lock',
        'merge-gates',
        'merge-tree-proof'
    )) {
    . (Join-Path $PSScriptRoot "lib/merge-lock/$libraryPart.ps1")
}

# ---------------- main ----------------
# The helper-script parameters are test seams. A caller-supplied helper replaces the CI Gate, certificate or thread
# check wholesale (a stub that exits 0 with CLEAN_CURRENT), so production runs refuse them: fail closed. Only the
# executor's own test suite opts in through MERGE_PR_LOCKED_TEST_SEAMS=1.
$seamsUsed = @('CiGateScript', 'CertificateScript', 'ThreadsScript', 'TreeProofScript') | Where-Object { $PSBoundParameters.ContainsKey($_) }
if ($seamsUsed -and $env:MERGE_PR_LOCKED_TEST_SEAMS -ne '1') {
    Finish 'ERROR' 2 "the test-seam parameter(s) $($seamsUsed -join ', ') replace a merge gate and are refused outside the executor's test suite; nothing was sent"
}

# GitHub's PR merge binds HEAD only. Even a matching live base under the cooperative lock is
# not an atomic base precondition. Do not read, acquire, release, write intent, or submit.
if ($PSBoundParameters.ContainsKey('ExpectedBaseSha')) {
    Finish 'BLOCKED' 1 'The GitHub PR merge cannot enforce an expected base tip in the merge transaction; nothing sent.' @{
        cause = 'ATOMIC_BASE_PIN_UNSUPPORTED'; expected_base = $ExpectedBaseSha; base_ref = $BaseBranch
    }
}

$reserve = $MergeTimeoutSeconds + $ReconcileSeconds + 30
if ($LeaseMinutes * 60 -le $reserve) {
    Finish 'ERROR' 2 "the lease ($LeaseMinutes min) must exceed the merge timeout plus the reconciliation window plus 30 s ($reserve s)"
}
try {
    if ($ReleaseSubmitRecord) { Invoke-ControlledRelease }

    $pr0 = Get-Pr $PrNumber
    . Complete-AlreadyMergedPr
    Enter-Lock
    $heldTag = $script:OurTag

    # --- everything below runs inside the lock ---
    $B = Get-MainSha
    $pr = Get-Pr $PrNumber
    if ($pr.merged -eq $true) { Remove-OwnLock; Finish 'ALREADY_MERGED' 7 'merged by someone else while waiting for the lock' @{ merge = [string]$pr.merge_commit_sha } }
    if ([string]$pr.state -ne 'open') { Block "PR is $($pr.state)" }
    if ($pr.draft -eq $true) { Block 'PR is a draft' }
    if ([string]$pr.base.ref -ne $BaseBranch) { Block "PR base is $($pr.base.ref), not $BaseBranch" }
    if ([string]$pr.head.sha -ne $HeadSha) { Block "PR head is $($pr.head.sha), not the verified $HeadSha" }
    if ($pr.mergeable -ne $true -or [string]$pr.merge_commit_sha -notmatch $sha40) { Block 'GitHub has not computed a clean test merge for the live head/base (mergeable is not true); retry later' }

    $S = Get-Commit ([string]$pr.merge_commit_sha)
    $proof = 'github'
    if ($S.Parents.Count -ne 2 -or $S.Parents[1] -cne $HeadSha -or $S.Parents[0] -cnotmatch $sha40) {
        Block "GitHub test merge does not bind to the exact PR head ($HeadSha); nothing sent"
    }
    if ($S.Parents[0] -cne $B) {
        if ($BaseBranch -cne 'main' -or [string]$pr.head.repo.full_name -ine $Repo -or
            [string]$pr.base.repo.full_name -ine $Repo) {
            Block 'stale GitHub merge cannot be reconstructed for a fork, unverified repository, or non-main target'
        }
        $proof = 'independent-git-v1'
    }

    $gate = Invoke-Helper $CiGateScript @('-Repo', $Repo, '-HeadSha', $HeadSha, '-Force')
    if ($gate.Exit -ne 0) { Block "trusted CI Gate is not GREEN on $HeadSha ($(if ($gate.Json) { $gate.Json.reason } else { $gate.Raw }))" }
    if ($proof -eq 'independent-git-v1') {
        $trainTree = Get-TrustedTrainTree $B
        if (-not $trainTree) {
            $ordinary = Get-TrustedOrdinaryMergeReceipt $B
            if ($ordinary) {
                $proof = 'independent-ordinary-git-v1'
            } else {
                $azureReceipt = Get-TrustedOrdinaryAzureTree $B
                if (-not $azureReceipt) {
                    $readiness = Get-BlockedMergeReadiness -Base $B -PreviewBase $S.Parents[0]
                    Publish-BlockedMergeReadiness $readiness
                    Block 'stale synthetic merge without an exact trusted Merge Train rebind receipt or supported ordinary merge-mode CI' @{
                        reasonCode = $readiness.code; mergeReadiness = $readiness; base = $B
                    }
                }
                $proof = 'independent-ordinary-azure-v1'
            }
        }
        if ($TreeProofScript) {
            $testProof = Invoke-Helper $TreeProofScript @('-Base', $B, '-Head', $HeadSha, '-CachedBase', $S.Parents[0])
            if ($testProof.Exit -ne 0) { Block 'independent Git merge did not produce a clean, unambiguous tree' }
            $T = [string]$testProof.Json.tree
        } else {
            try { $T = Resolve-IndependentMergeTree -Base $B -Head $HeadSha -CachedBase $S.Parents[0] }
            catch { Block "independent Git tree proof failed: $($_.Exception.Message)" }
        }
        if ($T -cnotmatch $sha40) { Block 'independent Git did not return an exact tree' }
        if ($proof -eq 'independent-git-v1' -and $T -cne $trainTree) {
            Block 'independent Git tree differs from the trusted Merge Train evidence'
        }
        if ($proof -eq 'independent-ordinary-azure-v1' -and (Get-TrustedOrdinaryAzureTree $B $T) -cne $azureReceipt) {
            Block 'independent Git tree differs from the trusted ordinary Azure receipt'
        }
    } else {
        $T = $S.Tree
    }
    Note "in-lock: B=$B H=$HeadSha S=$($S.Sha) T=$T proof=$proof"
    $ev = if ($proof -eq 'independent-ordinary-git-v1') {
        [pscustomobject]@{ Ok = $true; Kind = 'ordinary-merge-ci'; Detail = $ordinary }
    } elseif ($proof -eq 'independent-ordinary-azure-v1') {
        [pscustomobject]@{ Ok = $true; Kind = 'ordinary-azure-tree'; Detail = $azureReceipt }
    } else { Test-BaseEvidence $B $T }
    if (-not $ev.Ok -or ($proof -eq 'independent-git-v1' -and $ev.Kind -ne 'integration-ci-gate')) {
        Block "no exact tested-tree evidence ($proof): $($ev.Detail)" @{ base = $B; tree = $T }
    }
    Note "base evidence: $($ev.Kind) $($ev.Detail)"

    $cert = Invoke-Helper $CertificateScript @('-Repo', $Repo, '-PrNumber', "$PrNumber", '-ExpectedHeadSha', $HeadSha, '-Enforcement', 'required')
    if ($cert.Exit -ne 0 -or -not $cert.Json -or [string]$cert.Json.result -ne 'CLEAN_CURRENT' -or [string]$cert.Json.headSha -ne $HeadSha) {
        Block "no CLEAN_CURRENT certificate on $HeadSha ($(if ($cert.Json) { $cert.Json.reason } else { $cert.Raw }))"
    }
    # A certificate that names its base must name the validated branch and base: a certificate for another target is not this merge's.
    $certBaseRef = [string]$cert.Json.PSObject.Properties['baseRef']?.Value
    $certBaseSha = [string]$cert.Json.PSObject.Properties['baseSha']?.Value
    if (($certBaseRef -and $certBaseRef -ne $BaseBranch) -or ($certBaseSha -and $certBaseSha -ne $B) -or
        ($proof -ne 'github' -and ($certBaseRef -cne $BaseBranch -or $certBaseSha -cne $B))) {
        Block "the certificate covers base $certBaseRef@$certBaseSha, not the validated $BaseBranch@$B"
    }
    $thr = Invoke-Helper $ThreadsScript @('-Repo', $Repo, '-PrNumber', "$PrNumber", '-UnresolvedOnly')
    if ($thr.Exit -ne 0 -or -not $thr.Json -or [string]$thr.Json.status -ne 'OK' -or $thr.Json.truncated -eq $true) { Block "review threads could not be read completely ($($thr.Raw))" }
    if ([int]$thr.Json.total -ne 0) { Block "$($thr.Json.total) unresolved review thread(s)" }

    if ($proof -eq 'independent-ordinary-git-v1' -and (Get-TrustedOrdinaryMergeReceipt $B) -cne $ordinary) {
        Block 'the independent path lost its exact ordinary CI evidence inside the lock'
    }
    if ($proof -eq 'independent-git-v1' -and (Get-TrustedTrainTree $B) -cne $T) {
        Block 'the independent path lost its exact train rebind evidence inside the lock'
    }

    if ($proof -eq 'independent-ordinary-azure-v1' -and (Get-TrustedOrdinaryAzureTree $B $T) -cne $azureReceipt) {
        Block 'the independent path lost its exact ordinary Azure receipt inside the lock'
    }

    # Last re-read: the only base guard GitHub leaves us (a merge has no compare-and-swap on the base).
    $B2 = Get-MainSha
    $prLast = Get-Pr $PrNumber
    if ($B2 -ne $B) { Block "main moved inside the lock ($B -> $B2): a merge outside the lock happened; re-run for the new base" @{ base = $B; liveBase = $B2 } }
    if ([string]$prLast.head.sha -ne $HeadSha -or [string]$prLast.state -ne 'open' -or $prLast.draft -eq $true) { Block 'the PR changed inside the lock' }
    # --match-head-commit binds the head only: a retarget keeps head and main, so the target branch and the test merge
    # are re-checked here, last, before anything is sent.
    if ([string]$prLast.base.ref -ne $BaseBranch) { Block "the PR was retargeted inside the lock ($BaseBranch -> $($prLast.base.ref)); nothing sent" }
    if ($proof -ne 'github' -and ($prLast.mergeable -ne $true -or
        [string]$prLast.head.repo.full_name -ine $Repo -or [string]$prLast.base.repo.full_name -ine $Repo)) {
        Block 'the PR lost the native mergeable/same-repository signal during independent tree proof'
    }
    if ([string]$prLast.merge_commit_sha -ne $S.Sha) { Block "GitHub's test merge changed inside the lock ($($S.Sha) -> $($prLast.merge_commit_sha)); nothing sent, re-run" }
    $elapsed = ((Get-Date).ToUniversalTime() - $script:AcquiredAt).TotalSeconds
    if ($elapsed -gt ($LeaseMinutes * 60 - $reserve)) { Block "the lease budget is exhausted ($([int]$elapsed) s used); nothing sent, re-run" }

    # --- fence: swap held -> submit. Only the current holder can; a superseded run stops here. ---
    $intent = New-LockRecord 'submit' ([ordered]@{ base = $B; tree = $T; testmerge = $S.Sha; treeproof = $proof; submitted = "$((Get-Date).ToUniversalTime().ToString('s'))Z" })
    $now = Set-LockRef $heldTag $intent
    if ($now -eq $heldTag) { Block 'the submit record could not be written (compare-and-swap not applied); nothing sent' }
    if ($now -ne $intent) {
        $script:OurTag = $null
        Finish 'LOST_LOCK' 8 'this run no longer holds the merge lock (its lease expired and another participant took over); nothing was sent' @{ lockNow = $now }
    }
    $script:OurTag = $intent
    Note "submit record $intent written (base=$B tree=$T)"

    if ($proof -ne 'github') {
        # The independent path can be slower, and the submit CAS itself is another
        # network round trip. Re-read after the fence while we know we have not sent.
        $submitBase = Get-MainSha
        $submitPr = Get-Pr $PrNumber
        if ($submitBase -cne $B -or [string]$submitPr.head.sha -cne $HeadSha -or
            [string]$submitPr.state -cne 'open' -or $submitPr.draft -eq $true -or $submitPr.merged -eq $true -or
            [string]$submitPr.base.ref -cne $BaseBranch -or [string]$submitPr.merge_commit_sha -cne $S.Sha -or
            $submitPr.mergeable -ne $true -or [string]$submitPr.head.repo.full_name -ine $Repo -or
            [string]$submitPr.base.repo.full_name -ine $Repo) {
            Block 'the PR/base changed after the submit record; no merge was sent'
        }
        if ((Get-LockSha) -cne $intent) {
            $script:OurTag = $null
            Finish 'LOST_LOCK' 8 'the submit record no longer owns the merge lock; nothing was sent'
        }
        if (((Get-Date).ToUniversalTime() - $script:AcquiredAt).TotalSeconds -gt ($LeaseMinutes * 60 - $reserve)) {
            Block 'the lease budget was exhausted after writing the submit record; no merge was sent'
        }
    }

    # --- merge exactly once ---
    $mergeArgs = @('pr', 'merge', "$PrNumber", '--repo', $Repo, '--squash', '--match-head-commit', $HeadSha)
    if ($Subject) { $mergeArgs += @('--subject', $Subject) }
    if ($Body) { $mergeArgs += @('--body', $Body) }
    $script:MergeSent = $true
    Note 'merge request sent (once)'
    $mr = Invoke-Gh $mergeArgs $MergeTimeoutSeconds
    $definitiveRefusal = (-not $mr.Ok) -and (-not $mr.TimedOut) -and ($mr.Out -match 'not mergeable|draft|HTTP 405|HTTP 409|Head branch was modified|Base branch was modified|Required status check|review is required')
    if (-not $mr.Ok) { Note "merge outcome uncertain: $(if ($mr.TimedOut) { 'timeout' } else { $mr.Out })" }

    # --- reconcile from live state; never re-send ---
    $M = $null
    $deadline = (Get-Date).AddSeconds($(if ($mr.Ok) { [Math]::Max(30, $ReconcileSeconds) } else { $ReconcileSeconds }))
    $openPolls = 0
    while ($true) {
        $p = $null; try { $p = Get-Pr $PrNumber } catch { Note "reconcile read failed: $($_.Exception.Message)" }
        if ($p -and $p.merged -eq $true -and [string]$p.merge_commit_sha -match $sha40) { $M = [string]$p.merge_commit_sha; break }
        if ($p -and $p.merged -ne $true) {
            $openPolls++
            if ($definitiveRefusal -and $openPolls -ge 3) { Remove-OwnLock; Finish 'MERGE_REFUSED' 6 "GitHub refused the merge and the PR is still unmerged: $($mr.Out)" @{ lockReleased = $script:Released } }
        }
        if ((Get-Date) -ge $deadline) {
            Finish 'UNCERTAIN' 5 'the merge outcome could not be confirmed; the submit record is deliberately HELD and is reconciled by the next participant. Do not re-send.' @{ base = $B; tree = $T; lockTag = $script:OurTag }
        }
        Start-Sleep -Seconds $PollSeconds
    }
    if (-not $mr.Ok) { Note "reconciled: PR merged as $M (no duplicate request sent)" }

    # --- post-merge verification against the submit record values ---
    $mc = Get-Commit $M
    $parentsOk = ($mc.Parents.Count -eq 1 -and $mc.Parents[0] -eq $B)
    $treeOk = ($mc.Tree -eq $T)
    $verdict = if ($parentsOk -and $treeOk) { 'verified' } else {
        $hc = Get-Commit $HeadSha
        if ($mc.Tree -eq $hc.Tree) { 'untested_tree_head_equal' } else { 'untested_tree' }
    }
    $alert = if ($verdict -eq 'verified') { '' } else { "`nOWNER ALERT: the merged tree is not the tree CI tested (main moved or a merge bypassed the lock). Detection only: the merge already happened." }
    $cid = Publish-Evidence "$PrNumber" "Post-merge verification: **$verdict**. merge=$M parents=[$($mc.Parents -join ',')] expected_base=$B tree=$($mc.Tree) tested_tree=$T evidence=$($ev.Kind) tree_proof=$proof record=$intent.$alert" "merge-lock:v2 verdict=$verdict pr=$PrNumber head=$HeadSha base=$B tree=$T merge=$M record=$intent source=executor"
    $extra = @{ verdict = $verdict; merge = $M; base = $B; tree = $T; mergeTree = $mc.Tree; mergeParents = $mc.Parents; evidence = $ev.Kind; treeProof = $proof; record = $intent; evidenceComment = $cid; evidencePersisted = [bool]$cid }
    if (-not $cid) {
        # Keep the submit record: it lets any participant re-derive and persist this verdict.
        $extra.lockReleased = $false
        Finish 'MERGED_EVIDENCE_PENDING' 10 "merged as $M ($verdict), but the verdict could not be persisted; the submit record is kept for reconciliation" $extra
    }
    Remove-OwnLock
    $extra.lockReleased = $script:Released
    if ($verdict -eq 'verified') { Finish 'MERGED_VERIFIED' 0 "merged as $M; parents=[$B] and tree=$T verified; evidence comment $cid" $extra }
    Finish 'MERGED_UNTESTED_TREE' 4 "merged as $M but verdict is $verdict (owner alert); evidence comment $cid" $extra
} catch {
    $msg = $_.Exception.Message
    if ($script:MergeSent) {
        # The merge request already went out: keep the submit record so the next participant verifies it.
        Finish 'UNCERTAIN' 5 "failed after the merge request was sent ($msg); the submit record is deliberately HELD. Do not re-send." @{ lockTag = $script:OurTag }
    }
    try { Remove-OwnLock } catch { Note "lock release failed: $($_.Exception.Message)" }
    Finish 'ERROR' 2 "could not complete ($msg); no merge request was sent by this run"
}
