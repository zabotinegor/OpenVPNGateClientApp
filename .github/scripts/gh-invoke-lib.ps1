#Requires -Version 7
<#
.SYNOPSIS
    Shared timeout wrapper for `gh` calls. Dot-source it; do not run it.

.DESCRIPTION
    Every script that talks to GitHub needs the same thing: run one `gh` command,
    give up after N seconds, and never let a hung process block the caller
    forever (the original cause of "a single-shot poll spun for 19 minutes").

    That wrapper used to be copy-pasted into six scripts, each spawning
    `Start-Job` — a **full PowerShell process** per `gh` call. Measured on the
    development machine: 7.4s per Start-Job versus 2.0s per Start-ThreadJob, for
    work that does nothing but wait on a child process. A single
    start-review-round run pays it a dozen times over.

    So the wrapper lives here once and uses a thread job: same API, same timeout
    semantics, a runspace instead of a process. Start-Job remains the fallback on
    a host without the ThreadJob module.

.EXAMPLE
    . (Join-Path $PSScriptRoot 'gh-invoke-lib.ps1')
    $raw = Invoke-GhApiSafe "repos/$Repo/pulls/$PrNumber/comments"

.EXAMPLE
    $out = Invoke-GhWithTimeout -Arguments @('pr', 'edit', "$PrNumber", '--repo', $Repo, '--add-reviewer', '@codex') -JoinOutput
#>

# Read-only repos/... reads in Invoke-GhApiSafe use the ReviewBot App read token when available.
$ghInvokeReadIdentityPath = Join-Path $PSScriptRoot 'github-read-identity.ps1'
if (Test-Path -LiteralPath $ghInvokeReadIdentityPath) { . $ghInvokeReadIdentityPath }

# Resolved once per session: a host without the ThreadJob module still works,
# just at the old speed.
$script:GhInvokeUseThreadJob = [bool](Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)

function Invoke-GhWithTimeout {
    <#
        Runs `gh` with the given arguments under a wall-clock budget.
        Returns the command's output, or $null when it timed out — callers treat
        a $null exactly as they treated a timed-out job before.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [int]$TimeoutSeconds = 30,
        # Return one trimmed string instead of the raw output lines.
        [switch]$JoinOutput,
        # Merge stderr into the result (callers that classify gh's error text).
        [switch]$IncludeStderr,
        # Append one trailing "__GH_EXIT__=<code>" line so the caller can tell a failed call from output.
        [switch]$ReportExitCode
    )

    $body = {
        param($ghArgs, $withStderr, $reportExit)
        # A non-zero gh exit and anything it writes to stderr are data here, not
        # failures: the caller classifies the text. Without this, a strict host
        # turns "quota exhausted" into a terminating error and the classification
        # never happens.
        $ErrorActionPreference = 'Continue'
        if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
            $PSNativeCommandUseErrorActionPreference = $false
        }
        # gh writes UTF-8. PowerShell decodes native stdout with [Console]::OutputEncoding, which on
        # Windows is the OEM code page (cp866, cp437, cp932, ...), so decode explicitly as UTF-8 for
        # this one call and restore both settings afterwards, even on failure.
        $savedConsole = $null; $savedPipeline = $OutputEncoding
        try { $savedConsole = [Console]::OutputEncoding } catch { Write-Verbose "Ignored: $_" }
        try {
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            try { [Console]::OutputEncoding = $utf8 } catch { Write-Verbose "Ignored: $_" }
            $OutputEncoding = $utf8
            if ($withStderr) { & gh @ghArgs 2>&1 } else { & gh @ghArgs 2>$null }
            if ($reportExit) { "__GH_EXIT__=$LASTEXITCODE" }
        } finally {
            if ($null -ne $savedConsole) { try { [Console]::OutputEncoding = $savedConsole } catch { Write-Verbose "Ignored: $_" } }
            $OutputEncoding = $savedPipeline
        }
    }

    $job = if ($script:GhInvokeUseThreadJob) {
        Start-ThreadJob -ScriptBlock $body -ArgumentList $Arguments, ([bool]$IncludeStderr), ([bool]$ReportExitCode)
    } else {
        Start-Job -ScriptBlock $body -ArgumentList $Arguments, ([bool]$IncludeStderr), ([bool]$ReportExitCode)
    }

    $completed = Wait-Job $job -Timeout $TimeoutSeconds
    if (-not $completed) {
        Stop-Job $job -ErrorAction SilentlyContinue
        Remove-Job $job -Force -ErrorAction SilentlyContinue
        return $null
    }

    $output = Receive-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    if ($JoinOutput) { return (($output | Out-String).Trim()) }
    return $output
}

function Invoke-GhApiSafe {
    <#
        `gh api <endpoint> --paginate` under a timeout. The name and positional
        signature match the per-script copies this replaced, so call sites did
        not have to change.
    #>
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$ArgsString,
        [int]$TimeoutSeconds = 30
    )
    $ghArguments = @('api', $ArgsString, '--paginate')
    if (-not (Get-Command Invoke-GitHubReadWithFallback -ErrorAction SilentlyContinue)) {
        return Invoke-GhWithTimeout -Arguments $ghArguments -TimeoutSeconds $TimeoutSeconds
    }
    # Read-only repos/... GET: ReviewBot App read token first, owner fallback (github-read-identity.ps1). The output
    # contract is unchanged: gh's stdout lines, or $null after a timeout.
    $read = {
        param([string[]]$GhArgs)
        $raw = Invoke-GhWithTimeout -Arguments $GhArgs -TimeoutSeconds $TimeoutSeconds -ReportExitCode
        if ($null -eq $raw) { return [pscustomobject]@{ Ok = $false; Output = $null; TimedOut = $true } }
        $lines = @($raw)
        $exit = -1
        # Always strip the marker; an empty code (gh never ran, $LASTEXITCODE unset) counts as a failure.
        if ($lines.Count -gt 0 -and ([string]$lines[-1]).StartsWith('__GH_EXIT__=')) {
            if ([string]$lines[-1] -match '^__GH_EXIT__=(-?\d+)$') { $exit = [int]$Matches[1] }
            $lines = if ($lines.Count -gt 1) { @($lines[0..($lines.Count - 2)]) } else { @() }
        }
        [pscustomobject]@{ Ok = ($exit -eq 0); Output = $lines }
    }
    $result = Invoke-GitHubReadWithFallback -Arguments $ghArguments -Invoke $read
    return $result.Output
}
