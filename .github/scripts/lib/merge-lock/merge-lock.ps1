<#
.SYNOPSIS
    The merge lock ref: reading, taking, fencing, recovering and releasing it.

.DESCRIPTION
    Dot-sourced by merge-pr-locked.ps1; not an entry point.
#>

# ---------------- lock primitives ----------------
function Get-LockSha {
    <# The current target of the lock ref, or $Zero when absent. Throws when it cannot be read. #>
    $ref = Get-Json "repos/$Repo/git/ref/$LockRef"
    if (-not $ref) { return $Zero }
    $s = [string]$ref.object.sha
    if ($s -notmatch $sha40) { throw 'lock ref unreadable' }
    $s
}

function Read-Lock {
    $sha = Get-LockSha
    if ($sha -eq $Zero) { return $null }
    $holder = $null
    $rec = Get-Json "repos/$Repo/git/commits/$sha"
    if ($rec -and [string]$rec.message -match '^merge-lock v2 (.+?)\s*$') {
        $h = @{}
        foreach ($kv in ($Matches[1].Trim() -split ' ')) { if ($kv -match '^([a-z]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } }
        $okSubmit = $h.phase -ne 'submit' -or ($h.base -match $sha40 -and $h.tree -match $sha40)
        if ($h.pr -match '^\d+$' -and $h.started -and $h.phase -in @('held', 'submit') -and $okSubmit) { $holder = $h }
    } elseif ($rec -and [string]$rec.message -match '^merge-lock cd-approval v1 (.+?)\s*$') {
        # The production CD approval chain holds the lock while it installs and deploys an approved main tip. It
        # never merges, so its record carries no PR verdict; it is busy until its own expires_at, then stale.
        # Any field that does not parse leaves the holder unreadable (LOCK_BUSY, never removed automatically).
        $h = @{}
        foreach ($kv in ($Matches[1].Trim() -split ' ')) { if ($kv -match '^([a-z_]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } }
        $stamp = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
        if ($h.repo -eq $Repo -and $h.sha -match $sha40 -and $h.run -match '^\d+$' -and $h.started -match $stamp -and $h.expires_at -match $stamp) {
            $h.kind = 'cd-approval'; $holder = $h
        }
    }
    [pscustomobject]@{ TagSha = $sha; Holder = $holder }
}

function New-LockRecord([string]$Phase, [System.Collections.IDictionary]$Fields = @{}) {
    <# Creates an unreferenced root commit (updateRefs targets must be commits). It means nothing until a
       compare-and-swap points the lock at it. Its tree is the head's tree, so it adds no new content. #>
    if (-not $script:RecordTree) { $script:RecordTree = (Get-Commit $HeadSha).Tree }
    $started = if ($script:AcquiredAt) { $script:AcquiredAt } else { (Get-Date).ToUniversalTime() }
    $msg = "merge-lock v2 phase=$Phase repo=$Repo pr=$PrNumber head=$HeadSha host=$([Environment]::MachineName) pid=$PID started=$($started.ToString('s'))Z lease=$LeaseMinutes nonce=$([guid]::NewGuid().ToString('N'))"
    foreach ($k in $Fields.Keys) { $msg += " $k=$($Fields[$k])" }
    $t = Invoke-Gh @('api', '-X', 'POST', "repos/$Repo/git/commits", '-f', "message=$msg", '-f', "tree=$($script:RecordTree)")
    if (-not $t.Ok) { throw "could not create a lock record: $(if ($t.TimedOut) { 'timeout' } else { $t.Out })" }
    $sha = [string](($t.Out | ConvertFrom-Json).sha)
    if ($sha -notmatch $sha40) { throw 'lock record has no sha' }
    $sha
}

function Set-LockRef([string]$Before, [string]$After) {
    <#
      One atomic compare-and-swap of the lock ref. Returns the ref's value read back afterwards; the caller
      decides from that value alone. Throws when the ref cannot be read back (outcome unknown).
    #>
    if (-not $script:RepoId) {
        $id = Invoke-Graphql 'query($o:String!,$n:String!){repository(owner:$o,name:$n){id}}' @{ o = $Repo.Split('/')[0]; n = $Repo.Split('/')[1] }
        if (-not $id.Ok -or -not $id.Json.data.repository.id) { throw "could not read the repository id: $($id.Out)" }
        $script:RepoId = [string]$id.Json.data.repository.id
    }
    $q = 'mutation($r:ID!,$u:[RefUpdate!]!){updateRefs(input:{repositoryId:$r,refUpdates:$u}){clientMutationId}}'
    $g = Invoke-Graphql $q @{ r = $script:RepoId; u = @(@{ name = "refs/$LockRef"; beforeOid = $Before; afterOid = $After; force = $true }) }
    if (-not $g.Ok) {
        $why = if ($g.Json -and $g.Json.errors) { (@($g.Json.errors | ForEach-Object { [string]$_.message }) -join '; ') } elseif ($g.TimedOut) { 'timeout' } else { ([string]$g.Out -replace '\s+', ' ') }
        if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
        Note "compare-and-swap $($Before.Substring(0,8))->$($After.Substring(0,8)) answered an error ($why); deciding by read-back"
    }
    try { return Get-LockSha } catch { throw "lock state unknown after compare-and-swap: $($_.Exception.Message)" }
}

function Remove-OwnLock {
    <# Release by compare-and-swap ours -> zero. It can never remove a lock someone else holds. #>
    if (-not $script:OurTag) { return }
    $now = $null
    try { $now = Set-LockRef $script:OurTag $Zero } catch { Note "lock release outcome unknown: $($_.Exception.Message)" }
    if ($now -eq $Zero) { Note 'lock released'; $script:Released = $true }
    elseif ($now -eq $script:OurTag) { Note 'lock release was not applied; the record stays for reconciliation' }
    elseif ($null -ne $now) { Note "the lock is no longer ours (now $now); nothing removed" }
    $script:OurTag = $null
}

function Test-Expired($H) {
    if ($H.kind -eq 'cd-approval') {
        $until = [datetime]::Parse($H.expires_at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        return ((Get-Date).ToUniversalTime() -ge $until)
    }
    $started = [datetime]::Parse($H.started, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
    $lease = if ($H.lease -match '^\d+$') { [int]$H.lease } else { $LeaseMinutes }
    (Get-Date).ToUniversalTime() -ge $started.AddMinutes($lease)
}

function Get-IntentVerdict($H, [string]$MergeSha) {
    <# Verifies a merge against a submit record only. Anything less is never "verified". #>
    $m = Get-Commit $MergeSha
    if ($H.phase -ne 'submit') { return [pscustomobject]@{ Verdict = 'merged_without_intent_record'; Parents = $m.Parents; Tree = $m.Tree } }
    $v = if ($m.Parents.Count -eq 1 -and $m.Parents[0] -eq $H.base -and $m.Tree -eq $H.tree) { 'verified' }
         elseif ($m.Tree -eq (Get-Commit $H.head).Tree) { 'untested_tree_head_equal' } else { 'untested_tree' }
    [pscustomobject]@{ Verdict = $v; Parents = $m.Parents; Tree = $m.Tree }
}

function Invoke-Fence($Pr) {
    <# Converts an open, non-draft PR to draft and re-reads it. Returns the fresh PR object. #>
    if ([string]$Pr.state -eq 'open' -and $Pr.draft -ne $true -and $Pr.merged -ne $true) {
        $c = Invoke-Graphql 'mutation($id:ID!){convertPullRequestToDraft(input:{pullRequestId:$id}){pullRequest{isDraft}}}' @{ id = [string]$Pr.node_id }
        if (-not $c.Ok) { Note "could not fence PR #$($Pr.number) to draft: $($c.Out)" } else { Note "PR #$($Pr.number) fenced to draft" }
    }
    Get-Pr ([int]$Pr.number)
}

function Invoke-StaleRecovery($Lock) {
    <#
      Returns 'acquired' (we now hold the lock), 'busy' or 'manual'. Never deletes; only swaps from the record it
      read, and only after any merge verdict of the holder is durably persisted.
    #>
    $h = $Lock.Holder
    if (-not $h) { $script:BusyReason = 'the lock record is unreadable'; Note 'lock record unreadable; refusing automatic recovery'; return 'busy' }
    if ($h.kind -eq 'cd-approval') {
        if (-not (Test-Expired $h)) { $script:BusyReason = "production CD approval chain in progress (run $($h.run))"; return 'busy' }
        # Past its own expires_at (the job timeout) the chain can no longer act. It never merges, so there is no
        # verdict to persist: take it over by one compare-and-swap from the record read, never by a delete.
        $mine = New-LockRecord 'held'
        $now = Set-LockRef $Lock.TagSha $mine
        if ($now -ne $mine) { $script:BusyReason = 'another participant took the lock over first'; Note "takeover of the expired CD approval record (run $($h.run)) lost to another participant"; return 'busy' }
        $script:OurTag = $mine; $script:AcquiredAt = (Get-Date).ToUniversalTime()
        Note "took over the expired CD approval record (run $($h.run), sha $($h.sha), expired $($h.expires_at))"
        return 'acquired'
    }
    $hp = Get-Pr ([int]$h.pr)
    $holderMerged = ($hp.merged -eq $true -and [string]$hp.merge_commit_sha -match $sha40)

    if ($h.phase -eq 'submit' -and -not $holderMerged) {
        if (-not (Test-Expired $h)) { $script:BusyReason = "PR #$($h.pr) is submitting"; return 'busy' }
        # The submitted request may still arrive: fence, keep the lock, never take over automatically.
        $wasOpen = ([string]$hp.state -eq 'open' -and $hp.draft -ne $true)
        $hp = Invoke-Fence $hp
        $holderMerged = ($hp.merged -eq $true -and [string]$hp.merge_commit_sha -match $sha40)
        if (-not $holderMerged) {
            # The fence is confirmed only by the PR re-read after the conversion: a denied conversion leaves it open.
            $script:FenceConfirmed = ($hp.draft -eq $true -or [string]$hp.state -ne 'open')
            if ($wasOpen) {
                $fenceText = if ($script:FenceConfirmed) {
                    'The PR was converted to draft so a delayed request is refused.'
                } else {
                    'The PR could NOT be converted to draft (the conversion was refused or did not take effect): a delayed request is NOT blocked by a fence. Convert it to draft manually.'
                }
                Publish-Evidence $h.pr "Merge lock: an unresolved merge submission of this PR (record $($Lock.TagSha), submitted $($h.submitted)) is still held. $fenceText The lock is kept; do not mark this PR ready until a controlled release (-ReleaseSubmitRecord) has removed the record." "merge-lock:v2 fence pr=$($h.pr) record=$($Lock.TagSha) draft=$($hp.draft -eq $true) confirmed=$($script:FenceConfirmed)" | Out-Null
            }
            return 'manual'
        }
    } elseif (-not $holderMerged -and -not (Test-Expired $h)) {
        $script:BusyReason = "PR #$($h.pr) holds a live lease"; return 'busy'
    } elseif ($holderMerged -and $h.phase -ne 'submit' -and -not (Test-Expired $h)) {
        $script:BusyReason = "PR #$($h.pr) holds a live lease"; return 'busy'
    }

    $mergeSha = if ($holderMerged) { [string]$hp.merge_commit_sha } else { '' }
    $verdict = if ($holderMerged) { (Get-IntentVerdict $h $mergeSha).Verdict } else { 'not_merged' }
    $marker = "merge-lock:v2 recovery verdict=$verdict pr=$($h.pr) phase=$($h.phase) head=$($h.head) base=$($h.base) tree=$($h.tree) merge=$mergeSha record=$($Lock.TagSha)"
    $text = "Merge lock recovery of the record of PR #$($h.pr) (phase=$($h.phase), started $($h.started)): verdict **$verdict**$(if ($mergeSha) { " for merge $mergeSha" })."
    if ($holderMerged) {
        # Persist before the takeover, so neither a failed comment nor a crash right after the swap loses it.
        if (-not (Publish-Evidence $h.pr $text $marker)) {
            $script:BusyReason = "the verdict of PR #$($h.pr) could not be persisted yet"; return 'busy'
        }
    }
    $mine = New-LockRecord 'held'
    $now = Set-LockRef $Lock.TagSha $mine
    if ($now -ne $mine) { $script:BusyReason = 'another participant took the lock over first'; Note "takeover of the record for PR #$($h.pr) lost to another participant"; return 'busy' }
    $script:OurTag = $mine; $script:AcquiredAt = (Get-Date).ToUniversalTime()
    Note "took over the record of PR #$($h.pr): verdict=$verdict merge=$mergeSha"
    if (-not $holderMerged) { Publish-Evidence $h.pr $text $marker | Out-Null }   # informational only
    'acquired'
}

function Enter-Lock {
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        $lock = Read-Lock
        if (-not $lock) {
            $mine = New-LockRecord 'held'
            $now = Set-LockRef $Zero $mine
            if ($now -eq $mine) { $script:OurTag = $mine; $script:AcquiredAt = (Get-Date).ToUniversalTime(); Note "lock acquired record=$mine"; return }
            if ($now -eq $Zero) { throw 'the lock compare-and-swap is not available (the ref stayed absent; see the logged GitHub error); failing closed' }
            continue
        }
        $rec = Invoke-StaleRecovery $lock
        if ($rec -eq 'acquired') { return }
        if ($rec -eq 'manual') {
            $fence = if ($script:FenceConfirmed) { 'its PR is fenced to draft' } else { 'its PR could NOT be fenced to draft (fence unconfirmed; a delayed request is not blocked)' }
            Finish 'LOCK_STALE_MANUAL' 9 "the merge submission of PR #$($lock.Holder.pr) is unresolved; $fence; the lock is kept for a controlled release" @{ lockTag = $lock.TagSha; fenceConfirmed = [bool]$script:FenceConfirmed }
        }
        if ((Get-Date) -ge $deadline) {
            $who = if ($lock.Holder -and $lock.Holder.kind -eq 'cd-approval') { "the production CD approval chain (run $($lock.Holder.run), sha $($lock.Holder.sha)) until $($lock.Holder.expires_at)" }
                   elseif ($lock.Holder) { "PR #$($lock.Holder.pr) ($($lock.Holder.phase)) since $($lock.Holder.started) on $($lock.Holder.host)" } else { 'an unreadable record' }
            Finish 'LOCK_BUSY' 3 "the merge lock is held by $who ($($script:BusyReason))" @{ lockTag = $lock.TagSha }
        }
        Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
    }
}
