#Requires -Version 7
<#
.SYNOPSIS
    PreToolUse guard: an agent may not merge a pull request of a gate-enforced repository unless the exact
    current head carries a successful trusted "CI Gate" AND a canonical CLEAN_CURRENT certificate.

.DESCRIPTION
    OWNER POLICY: NO SUCCESSFUL TRUSTED CI GATE = NO MERGE. assert-ci-gate.ps1 already implements the check, but it is
    only called by the github-pr-merger skill; an agent that runs `gh pr merge` directly never reached it. This hook
    closes that path: it inspects every Bash/PowerShell command and, for a merge of an enforced repository, denies the
    command unless ALL of the following hold for the PR's CURRENT head, read from GitHub at the moment of the command:

      * the PR is open and not a draft;
      * the command is bound to that head (`--match-head-commit <sha>`, or `sha=<sha>` for the REST merge call), so a
        head that moves between verification and merge cannot be merged;
      * assert-ci-gate.ps1 -Force answers GREEN (newest "CI Gate" status is success and was created by an allowlisted
        publisher; a missing, pending, failed, stale-head or untrusted status is not GREEN);
      * assert-review-certificate.ps1 -Enforcement required verifies CLEAN_CURRENT on the exact live HEAD/base, with a trusted immutable Host marker and fresh CI/mergeability.

    Even when all of that holds, a direct merge of an enforced repository is denied: it must run through
    merge-pr-locked.ps1 (repository-wide merge lock, in-lock re-check, post-merge verification).
    The executor is a script invocation, not a gh merge command, so this hook does not intercept it. This is a
    cooperative control: merges outside agent tool calls (GitHub UI, other tokens) are detected afterwards only.

    `--admin` (bypass of branch protection) and `--auto` (merge later, without re-checking the gate) are always denied.
    A merge whose repository, PR number or head cannot be determined is denied: a check that could not run is not
    evidence. Single literal merges of other repositories are untouched. Submit merges in their own tool call; compound/ambiguous merges are refused.

    Enforced repositories: environment variable CI_GATE_ENFORCED_REPOS (comma or semicolon separated owner/repo);
    default 'zabotinegor/OpenVPNGateClientServer'. Trusted publishers: CI_GATE_TRUSTED_CREATORS, as for
    assert-ci-gate.ps1. Both are read from the host process environment only, never from the repository or the command.

    Output contract (PreToolUse): '{}' to allow, a permissionDecision=deny JSON otherwise. Never a write, never a merge.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Allow { Write-Output '{}'; exit 0 }
function Write-Deny([string]$Reason) {
    [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'deny'
            permissionDecisionReason = "guard-pr-merge-ci-gate: $Reason"
        }
    } | ConvertTo-Json -Compress -Depth 6
    exit 0
}

# Fail closed without the rules, but only for commands that could be a merge: an
# agent in a half-synced checkout must still be able to repair it.
try { . (Join-Path $PSScriptRoot 'lib/merge-guard/merge-intent.ps1') }
catch {
    $unparsed = if ([Console]::IsInputRedirected) { [Console]::In.ReadToEnd() } else { '' }
    if ($unparsed -notmatch '(?i)merge') { Write-Allow }
    Write-Deny "guard modules are missing or unreadable ($($_.Exception.Message)); restore .github/scripts/lib or run Agent Sync."
}

try {
    if (-not [Console]::IsInputRedirected) { Write-Allow }
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Write-Allow }
    $payload = $raw | ConvertFrom-Json -Depth 30
    $command = Get-CommandText $payload.tool_input
    $alternate = Get-CommandText $payload.toolArgs
    if (-not [string]::IsNullOrWhiteSpace($command) -and
        -not [string]::IsNullOrWhiteSpace($alternate) -and $command -cne $alternate) {
        Write-Deny 'Conflicting tool_input and toolArgs commands.'
    }
    if ([string]::IsNullOrWhiteSpace($command)) { $command = $alternate }
    if ([string]::IsNullOrWhiteSpace($command)) { Write-Allow }

    # Base sync (gh pr update-branch, a base-into-head merge) is ADVISORY, not enforced (owner decision): merging main
    # into a PR only because it is behind is not recommended, but it is allowed. The guard does not intercept it.
    $intent = Get-MergeIntent $command
    $cliCount = $intent.CliCount
    $rawMerges = @($intent.Raw)
    $intentCount = $cliCount + $rawMerges.Count + $intent.GraphCount
    if ($intentCount -eq 0) { Write-Allow }
    if ($intentCount -ne 1 -or $intent.Compound) { Write-Deny 'Compound or ambiguous merge command; use separate tool calls.' }
    if ($rawMerges.Count -and ($rawMerges[0].Groups['repo'].Value -notmatch '^[\w.-]+/[\w.-]+$' -or
            $rawMerges[0].Groups['pr'].Value -notmatch '^\d+$')) {
        Write-Deny 'REST merge endpoint contains an unresolved repository or PR placeholder; use a literal endpoint.'
    }

    . (Join-Path $PSScriptRoot 'gh-invoke-lib.ps1')
    $enforcedRaw = [Environment]::GetEnvironmentVariable('CI_GATE_ENFORCED_REPOS')
    if ([string]::IsNullOrWhiteSpace($enforcedRaw)) { $enforcedRaw = 'zabotinegor/OpenVPNGateClientServer' }
    $enforced = @($enforcedRaw -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($intent.GraphCount -gt 0) {
        Write-Deny 'GraphQL merge / auto-merge mutation cannot be bound to a verified repository and head.'
    }
    $isApi = $rawMerges.Count -eq 1 -and $intent.IsApi
    if ($cliCount -eq 0 -and -not $isApi) {
        $rawRepo = $rawMerges[0].Groups['repo'].Value
        if ($enforced | Where-Object { $_ -ieq $rawRepo }) {
            Write-Deny "a raw REST merge of $rawRepo is not allowed: use a bound gh pr merge or gh api merge."
        }
        Write-Allow
    }

    $tokens = @(Get-LiteralMergeTokens $command)
    if ($tokens.Count -lt 3 -or $tokens[0] -notin @('gh','gh.exe')) {
        Write-Deny 'Merge must be a single standalone gh command.'
    }
    $repo = ''; $prNumber = 0; $boundHead = ''; $admin = $false; $auto = $false
    if ($cliCount -eq 1) {
        if ($tokens[1] -cne 'pr' -or $tokens[2] -cne 'merge') { Write-Deny 'Expected gh pr merge.' }
        $identifier = ''
        $valueFlags = @('-R','--repo','-b','--body','-F','--body-file','-t','--subject','-A','--author-email','--match-head-commit')
        $switchFlags = @('--admin','--auto','--delete-branch','-d','--disable-auto','--merge','-m','--rebase','-r','--squash','-s')
        $repoSeen = $false; $headSeen = $false
        for ($i = 3; $i -lt $tokens.Count; $i++) {
            $arg = $tokens[$i]; $flag = $arg; $value = $null
            if ($arg -match '^(--[\w-]+)=(.*)$') { $flag = $Matches[1]; $value = $Matches[2] }
            if ($flag -cin $valueFlags) {
                if ($null -eq $value) {
                    $i++
                    if ($i -ge $tokens.Count) { Write-Deny "Missing argument for $flag." }
                    $value = $tokens[$i]
                }
                if ($flag -cin @('-R','--repo')) {
                    if ($repoSeen) { Write-Deny 'Multiple repository arguments are ambiguous.' }
                    $repoSeen = $true; $repo = $value
                    if ($repo -notmatch '^[\w.-]+/[\w.-]+$') { Write-Deny 'Invalid repository argument.' }
                } elseif ($flag -ceq '--match-head-commit') {
                    if ($headSeen) { Write-Deny 'Multiple head bindings are ambiguous.' }
                    $headSeen = $true; $boundHead = $value
                }
                if ($value.StartsWith('-')) { Write-Deny "Ambiguous argument for $flag." }
                continue
            }
            if ($flag -cin $switchFlags -and $null -eq $value) {
                if ($flag -ceq '--admin') { $admin = $true }
                if ($flag -ceq '--auto') { $auto = $true }
                continue
            }
            if ($arg.StartsWith('-') -or $identifier) { Write-Deny 'Unknown flag or multiple PR identifiers.' }
            $identifier = $arg
        }
        if ($identifier -match '^https://github\.com/([^/\s]+/[^/\s]+)/pull/(\d+)$') {
            $urlRepo = $Matches[1]; $prNumber = [int]$Matches[2]
            if ($repoSeen -and $repo -ine $urlRepo) { Write-Deny 'PR URL and --repo identify different repositories.' }
            $repo = $urlRepo
        } elseif ($identifier -match '^#?(\d+)$') { $prNumber = [int]$Matches[1] }
        elseif ($identifier) { Write-Deny 'PR identifier is not a literal number or GitHub PR URL.' }
    } else {
        if ($tokens[1] -cne 'api') { Write-Deny 'Expected gh api.' }
        $method = ''; $endpoint = ''; $fields = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        for ($i = 2; $i -lt $tokens.Count; $i++) {
            $arg = $tokens[$i]
            if ($arg -cin @('-X','--method')) {
                $i++
                if ($method -or $i -ge $tokens.Count) { Write-Deny 'Ambiguous REST method.' }
                $method = $tokens[$i]; continue
            }
            if ($arg -cin @('-f','-F','--raw-field','--field')) {
                $i++
                if ($i -ge $tokens.Count -or $tokens[$i] -cnotmatch '^(sha|merge_method|commit_title|commit_message)=(.*)$') {
                    Write-Deny 'Unsupported or missing REST merge field.'
                }
                $key = $Matches[1]; $value = $Matches[2]
                if (-not $fields.Add($key)) { Write-Deny 'Repeated REST merge field is ambiguous.' }
                if ($key -ceq 'sha') { $boundHead = $value }
                continue
            }
            if ($arg.StartsWith('-') -or $endpoint) { Write-Deny 'Unsupported REST merge syntax.' }
            $endpoint = $arg
        }
        if ($method -cne 'PUT' -or $endpoint -notmatch '^/?repos/([\w.-]+/[\w.-]+)/pulls/(\d+)/merge$') {
            Write-Deny 'REST merge must use a literal PUT method and PR merge endpoint.'
        }
        $repo = $Matches[1]; $prNumber = [int]$Matches[2]
    }
    if ([string]::IsNullOrWhiteSpace($repo)) {
        $resolved = Invoke-GhWithTimeout -JoinOutput -Arguments @('repo', 'view', '--json', 'nameWithOwner', '-q', '.nameWithOwner')
        if (-not [string]::IsNullOrWhiteSpace($resolved)) { $repo = $resolved.Trim() }
    }

    if ([string]::IsNullOrWhiteSpace($repo)) {
        Write-Deny 'a pull request merge was requested but the repository could not be determined; pass --repo owner/repo so the CI Gate can be verified. A check that could not run is not evidence that CI passed.'
    }
    if ($repo -notmatch '^[\w.-]+/[\w.-]+$') { Write-Deny "repository '$repo' is not a plain owner/repo value; refusing to evaluate it." }
    if (-not ($enforced | Where-Object { $_ -ieq $repo })) { Write-Allow }

    # --- Enforced repository: never bypass --------------------------------------------------------------
    if ($admin) { Write-Deny 'an --admin merge bypasses branch protection and the CI Gate and is never allowed.' }
    if ($auto) { Write-Deny '--auto merges later without re-checking the CI Gate on the final head and is never allowed; merge only after the gate is verified.' }
    if ($prNumber -le 0) { Write-Deny 'the pull request number could not be determined; pass it explicitly as a number so its CI Gate can be verified.' }

    $prJson = Invoke-GhWithTimeout -JoinOutput -Arguments @('api', "repos/$repo/pulls/$prNumber")
    if ([string]::IsNullOrWhiteSpace($prJson)) { Write-Deny "pull request $repo#$prNumber could not be read from GitHub; refusing to merge unverified." }
    $pr = $prJson | ConvertFrom-Json
    $head = ([string]$pr.head.sha).Trim().ToLowerInvariant()
    if ($head -notmatch '^[0-9a-f]{40}$') { Write-Deny "the current head of $repo#$prNumber could not be read; refusing to merge unverified." }
    if ([string]$pr.state -ne 'open') { Write-Deny "$repo#$prNumber is not open." }
    if ($pr.draft -eq $true) { Write-Deny "$repo#$prNumber is a draft." }
    if ([string]::IsNullOrWhiteSpace($boundHead)) {
        Write-Deny "the merge is not bound to a verified head: pass --match-head-commit $head (or sha=$head for the REST call) so a head that moves after verification cannot be merged."
    }
    if ($boundHead.Trim().ToLowerInvariant() -ne $head) {
        Write-Deny "the merge is bound to $boundHead but the current head of $repo#$prNumber is $head; validation of another head is never reused."
    }

    # --- CI Gate on the exact head (same publisher allowlist and rules as the merger skill) ---------------
    $assert = Join-Path $PSScriptRoot 'assert-ci-gate.ps1'
    $gateOut = & pwsh -NoProfile -NonInteractive -File $assert -Repo $repo -HeadSha $head -Force 2>&1 | Out-String
    $gateExit = $LASTEXITCODE
    $gateReason = ''
    try { $gateReason = [string](($gateOut.Trim() | ConvertFrom-Json).reason) } catch { $gateReason = $gateOut.Trim() }
    if ($gateExit -ne 0) { Write-Deny "the trusted CI Gate is not GREEN on the current head $head ($gateReason). NO SUCCESSFUL TRUSTED CI GATE = NO MERGE." }

    # --- Canonical exact-HEAD/base CLEAN certificate -----------------------------------------------
    # Do not grep human-readable REVIEW_CLEAN comments or accept a substring.
    # This shared gate validates the complete versioned orchestrator-watch
    # marker, trusted unedited issuer, live base, mergeability and live CI.
    # It is deliberately required, not auto/NOT_APPLICABLE, for enforced repos.
    $certScript = Join-Path $PSScriptRoot 'assert-review-certificate.ps1'
    $certOut = & pwsh -NoProfile -NonInteractive -File $certScript -Repo $repo -PrNumber $prNumber -ExpectedHeadSha $head -Enforcement required 2>&1 | Out-String
    $certExit = $LASTEXITCODE
    $cert = $null
    try { $cert = $certOut.Trim() | ConvertFrom-Json } catch { Write-Verbose "Ignored: $_" }
    if ($certExit -ne 0 -or $null -eq $cert -or [string]$cert.result -ne 'CLEAN_CURRENT' -or
        [string]$cert.headSha -cne $head -or -not $cert.certificateCommentId) {
        $reason = if ($cert -and $cert.reason) { [string]$cert.reason } else { $certOut.Trim() }
        Write-Deny "no trusted CLEAN_CURRENT certificate on the current HEAD/base for $repo#$prNumber ($reason). CI Gate and current CLEAN are both required."
    }

    # --- Repository-wide merge lock --------------------------------------------------------
    # Every precondition holds, but a direct merge would skip the repository-wide lock, the in-lock re-check
    # of the tested base and the post-merge verification. Enforced repositories merge only through the
    # locked executor, which sends the merge itself from its own process.
    Write-Deny "all merge preconditions hold for $repo#$prNumber, but enforced repositories merge only through the locked executor: pwsh -NoProfile -File .github/scripts/merge-pr-locked.ps1 -Repo $repo -PrNumber $prNumber -HeadSha $head -Subject '<title>' -Body '<body>'. It takes the repository-wide merge lock, re-checks inside it and verifies the merge commit."
} catch {
    Write-Deny "the merge guard could not complete ($($_.Exception.Message)); refusing to allow an unverified merge."
}
