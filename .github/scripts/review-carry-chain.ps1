#Requires -Version 7
<#
.SYNOPSIS
    Independent re-check of a carried review: is the PR head only the reviewed head plus clean merges of the target?

.DESCRIPTION
    Dot-source and call Test-ReviewCarryChain. A CLEAN marker naming reviewed_head=R is never trusted on its own.
    Every commit from the head back to R along first parents must have exactly two parents (the previous head and a
    commit reachable from the live target commit the caller verified) and a tree identical to
    `git merge-tree --write-tree` of the two. Conflict resolution, manual edits, extra commits, squashes and rebases
    therefore fail. The walk is bounded in length and total time, every git call has a timeout, the scratch
    repository is removed (stale ones too), and anything unproven returns $false.
    Same rule as the Trusted Host's ReviewCarryChain.
#>

$script:ReviewCarryMaxMerges = 10
$script:ReviewCarryTotalSeconds = 300

function Invoke-ReviewCarryGit {
    param([string]$WorkDir, [string[]]$GitArgs, [int]$TimeoutSeconds)
    $info = [Diagnostics.ProcessStartInfo]::new('git')
    $info.WorkingDirectory = $WorkDir
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.ArgumentList.Add("--git-dir=$WorkDir")
    foreach ($a in $GitArgs) { $info.ArgumentList.Add($a) }
    # Nothing inherited from a surrounding git process (hooks set GIT_DIR and friends) may reach this one.
    foreach ($name in @($info.Environment.Keys | Where-Object { $_ -like 'GIT_*' })) { [void]$info.Environment.Remove($name) }
    $info.Environment['GIT_NO_REPLACE_OBJECTS'] = '1'
    $info.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $info.Environment['GCM_INTERACTIVE'] = 'never'
    # No ambient configuration: merge drivers, renormalization or attributes must not change the merge result.
    $info.Environment['GIT_CONFIG_NOSYSTEM'] = '1'
    $info.Environment['GIT_CONFIG_GLOBAL'] = $(if ($IsWindows) { 'NUL' } else { '/dev/null' })
    $info.Environment['GIT_ATTR_NOSYSTEM'] = '1'
    $info.Environment['GIT_CONFIG_COUNT'] = '4'
    $info.Environment['GIT_CONFIG_KEY_0'] = 'credential.helper'
    $info.Environment['GIT_CONFIG_VALUE_0'] = ''
    $info.Environment['GIT_CONFIG_KEY_1'] = 'credential.helper'
    $info.Environment['GIT_CONFIG_VALUE_1'] = '!gh auth git-credential'
    # No attributes from anywhere (a user-level 'merge=union' would hide a conflict).
    $info.Environment['GIT_CONFIG_KEY_2'] = 'core.attributesFile'
    $info.Environment['GIT_CONFIG_VALUE_2'] = $(if ($IsWindows) { 'NUL' } else { '/dev/null' })
    $info.Environment['GIT_CONFIG_KEY_3'] = 'attr.tree'
    $info.Environment['GIT_CONFIG_VALUE_3'] = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
    $process = [Diagnostics.Process]::Start($info)
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill($true) } catch { Write-Verbose "Ignored: $_" }
            throw 'git timed out'
        }
        [void]$err.GetAwaiter().GetResult()
        [pscustomobject]@{ Exit = $process.ExitCode; Out = $out.GetAwaiter().GetResult().Trim() }
    }
    finally { $process.Dispose() }
}

function Test-ReviewCarryChain {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repo,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$ReviewedHead,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Head,
        # The live target-branch commit the caller verified, never just a branch name.
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$TargetSha,
        # Test seam; leave empty to read GitHub.
        [string]$RemoteUrl = '',
        [int]$MaxMerges = $script:ReviewCarryMaxMerges,
        [int]$TimeoutSeconds = 120,
        [int]$TotalSeconds = $script:ReviewCarryTotalSeconds
    )
    if ($ReviewedHead -ceq $Head) { return $false }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'review-carry-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.CreationTimeUtc -lt [DateTime]::UtcNow.AddHours(-1) } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    $remote = if ($RemoteUrl) { $RemoteUrl } else { "https://github.com/$Repo.git" }
    $work = Join-Path ([IO.Path]::GetTempPath()) ('review-carry-' + [Guid]::NewGuid().ToString('N'))
    # One budget for everything: each git call gets at most what is left of it, and nothing succeeds after it.
    $git = {
        param([string[]]$GitArgs)
        $left = $TotalSeconds - $clock.Elapsed.TotalSeconds
        if ($left -le 0) { throw 'carry verification deadline exhausted' }
        Invoke-ReviewCarryGit $work $GitArgs ([int][Math]::Max(1, [Math]::Min($TimeoutSeconds, [Math]::Ceiling($left))))
    }
    try {
        [void](New-Item -ItemType Directory -Path $work)
        foreach ($step in @(
                @('init', '--quiet', '--bare'),
                @('remote', 'add', 'origin', $remote),
                @('fetch', '--quiet', '--no-tags', '--filter=blob:none', 'origin', $TargetSha, $Head))) {
            if ((& $git $step).Exit -ne 0) { return $false }
        }
        $current = $Head
        $merges = 0
        while ($current -cne $ReviewedHead) {
            if (++$merges -gt $MaxMerges) { return $false }
            $line = & $git @('rev-list', '--parents', '-n', '1', $current)
            $ids = @($line.Out -split ' ' | Where-Object { $_ })
            if ($line.Exit -ne 0 -or $ids.Count -ne 3) { return $false }
            if ((& $git @('merge-base', '--is-ancestor', $ids[2], $TargetSha)).Exit -ne 0) { return $false }
            $merged = & $git @('merge-tree', '--write-tree', '--no-messages', $ids[1], $ids[2])
            $tree = & $git @('rev-parse', "$current^{tree}")
            if ($merged.Exit -ne 0 -or $tree.Exit -ne 0 -or $merged.Out -cne $tree.Out) { return $false }
            $current = $ids[1]
        }
        return $clock.Elapsed.TotalSeconds -lt $TotalSeconds
    }
    catch { return $false }
    finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
