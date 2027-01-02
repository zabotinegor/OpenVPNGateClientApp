<#
.SYNOPSIS
    Merges synchronized JSON settings while keeping client-owned keys and live hooks.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

# Product-profile and seed-only helpers live beside this file; loading them here keeps every consumer unchanged.
. (Join-Path $PSScriptRoot 'product-profile.ps1')

function Merge-PsObjects {
    param(
        [pscustomobject]$Source,
        [pscustomobject]$Target,
        # Top-level keys the target owns once it defines them: seeded when absent, never overwritten.
        [string[]]$SeedOnlyKeys = @()
    )
    $changed = $false
    foreach ($prop in $Source.PSObject.Properties) {
        $existing = $Target.PSObject.Properties[$prop.Name]
        if ($null -eq $existing) {
            $Target | Add-Member -MemberType NoteProperty -Name $prop.Name -Value $prop.Value
            $changed = $true
        } elseif ($prop.Name -in $SeedOnlyKeys) {
            continue
        } elseif ($prop.Value -is [pscustomobject] -and $existing.Value -is [pscustomobject]) {
            if (Merge-PsObjects -Source $prop.Value -Target $existing.Value) {
                $changed = $true
            }
        } elseif (
            $prop.Name -in @('PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'SessionStart', 'SessionEnd') -and
            $prop.Value -is [System.Collections.IEnumerable] -and
            $prop.Value -isnot [string] -and
            $existing.Value -is [System.Collections.IEnumerable] -and
            $existing.Value -isnot [string]
        ) {
            $combined = New-Object System.Collections.Generic.List[object]
            $seen = New-Object System.Collections.Generic.HashSet[string]
            foreach ($item in @($existing.Value) + @($prop.Value)) {
                if ($null -eq $item) { $key = 'null' } else { $key = ConvertTo-Json -InputObject $item -Depth 10 -Compress }
                if ($seen.Add($key)) {
                    $combined.Add($item)
                }
            }
            if ($combined.Count -ne @($existing.Value).Count) {
                $existing.Value = [object[]]$combined.ToArray()
                $changed = $true
            }
        } else {
            $existingJson = if ($null -eq $existing.Value) { 'null' } else { ConvertTo-Json -InputObject $existing.Value -Depth 10 -Compress }
            $propJson = if ($null -eq $prop.Value) { 'null' } else { ConvertTo-Json -InputObject $prop.Value -Depth 10 -Compress }
            if ($existingJson -ne $propJson) {
                $existing.Value = $prop.Value
                $changed = $true
            }
        }
    }
    return $changed
}

function Get-HookCommands {
    param([pscustomobject]$Settings)

    # Comma-wrap every return: a HashSet written bare to the output stream is
    # enumerated by the pipeline, so the caller gets loose strings instead of the
    # set. PowerShell's binder does coerce that array back into a
    # HashSet[string] for -SourceCommands, but an EMPTY set enumerates to nothing
    # and arrives as $null, and every non-empty case pays for a rebuilt copy.
    # Returning the set as a single object keeps the contract exact.
    $commands = New-Object System.Collections.Generic.HashSet[string]
    if ($null -eq $Settings -or $null -eq $Settings.hooks) { return , $commands }

    foreach ($event in @($Settings.hooks.PSObject.Properties)) {
        foreach ($entry in @($event.Value)) {
            if ($null -eq $entry -or $null -eq $entry.hooks) { continue }
            foreach ($hook in @($entry.hooks)) {
                $command = [string]$hook.command
                if (-not [string]::IsNullOrWhiteSpace($command)) { $commands.Add($command) | Out-Null }
            }
        }
    }

    return , $commands
}

function Remove-DeadHookEntries {
    param(
        [pscustomobject]$Settings,
        [string]$Root,
        [System.Collections.Generic.HashSet[string]]$SourceCommands,
        [System.Collections.Generic.HashSet[string]]$PendingDeletions
    )

    # Hook arrays are merged by union (see Merge-PsObjects) so client-added
    # hooks survive a sync. The cost is that a hook we RETIRE lives forever in
    # every repo that once synced it - and a hook whose script is gone still
    # runs, fails, and exits non-2, which the harness treats as a non-blocking
    # error. That is a hook which looks configured and guards nothing, the exact
    # failure mode that left the Bash-tool branch guard inert. A command naming
    # a '.github/scripts/' file that no longer exists is unambiguously dead:
    # that directory is mirror-synced with stale-file deletion, so the file was
    # either kept or deliberately removed.
    $removed = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Settings -or $null -eq $Settings.hooks) { return $removed }

    foreach ($event in @($Settings.hooks.PSObject.Properties)) {
        $entries = @($event.Value)
        if ($entries.Count -eq 0) { continue }

        $keptEntries = New-Object System.Collections.Generic.List[object]
        $entryChanged = $false

        foreach ($entry in $entries) {
            if ($null -eq $entry -or $null -eq $entry.hooks) {
                $keptEntries.Add($entry)
                continue
            }

            $keptHooks = New-Object System.Collections.Generic.List[object]
            foreach ($hook in @($entry.hooks)) {
                $command = [string]$hook.command
                # A hook the SOURCE still declares is never retired, whatever
                # the target looks like. Pruning one would fight the very merge
                # that just added it: apply removes, verify re-adds, and the run
                # reports a mismatch on every sync. A source hook whose script
                # is missing is a sync-scope problem, and the existing mismatch
                # machinery is what should say so.
                $declaredBySource = $null -ne $SourceCommands -and $SourceCommands.Contains($command)
                $scriptRef = [regex]::Match($command, '(?i)\.github[\\/]scripts[\\/]([A-Za-z0-9._-]+)')
                if ($scriptRef.Success -and -not $declaredBySource) {
                    $scriptRelPath = ".github/scripts/$($scriptRef.Groups[1].Value)"
                    $scriptPath = Join-Path $Root (Join-Path '.github/scripts' $scriptRef.Groups[1].Value)
                    # Stale-file deletion runs BEFORE this merge in a real apply,
                    # but a dry run leaves the file on disk. Testing only the disk
                    # made -DryRun report "no dead hooks" for a hook whose script
                    # the very next real apply deletes - and that apply then also
                    # rewrote settings.json, a change the mandatory dry-run preview
                    # never showed. Treat a script already scheduled for deletion
                    # as gone so preview and apply agree.
                    $scheduledForDeletion = $null -ne $PendingDeletions -and $PendingDeletions.Contains($scriptRelPath)
                    if ($scheduledForDeletion -or -not (Test-Path -LiteralPath $scriptPath)) {
                        $removed.Add($command)
                        $entryChanged = $true
                        continue
                    }
                }
                $keptHooks.Add($hook)
            }

            if ($keptHooks.Count -eq 0) { continue }
            if ($keptHooks.Count -ne @($entry.hooks).Count) {
                $entry.hooks = [object[]]$keptHooks.ToArray()
            }
            $keptEntries.Add($entry)
        }

        if ($entryChanged) {
            $event.Value = [object[]]$keptEntries.ToArray()
        }
    }

    return $removed
}

function ConvertFrom-ClientJson {
    <# A client file that is not one JSON object is refused: merging into an empty stand-in would discard it. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Path)
    # The file's content stays out of the messages: it may hold client secrets. Only the file, line and position are named.
    $repair = 'Repair it, then sync again; nothing was written for it.'
    $options = New-LenientJsonOptions
    $options.MaxDepth = 1000
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text, $options) }
    catch { throw "Client JSON '$Path' is not readable JSON$(Get-JsonFailureLocation $_.Exception). $repair" }
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw "Client JSON '$Path' is not a JSON object. $repair" }
        # Comments and trailing commas never reach ConvertFrom-Json: it gets the compact text of the root object.
        $clean = ConvertTo-CleanProfileJson $document.RootElement
    }
    finally { $document.Dispose() }
    try { return ($clean | ConvertFrom-Json) }
    catch { throw "Client JSON '$Path' is not a readable JSON object. $repair" }
}

function Merge-JsonSettings {
    param(
        [string]$SourcePath,
        [string]$TargetPath,
        [string]$RepoRoot,
        [System.Collections.Generic.HashSet[string]]$PendingDeletions,
        [string[]]$SeedOnlyKeys = @(),
        [switch]$DryRun
    )

    if (-not (Test-Path -LiteralPath $SourcePath)) {
        return [pscustomobject]@{ changed = $false; action = 'source-missing' }
    }

    $sourceRaw = Get-Content -LiteralPath $SourcePath -Raw -Encoding UTF8
    $isClientConfig = $TargetPath -match '(?:^|[\\/])\.copilottools[\\/]config\.json$'
    if ($isClientConfig -and (Get-ProductProfileJson $sourceRaw -DisplayName '.copilottools/config.json (source)')) {
        throw 'product_profile: must not be distributed from the tooling repository.'
    }
    try {
        $sourceObj = $sourceRaw | ConvertFrom-Json
    } catch {
        if ($isClientConfig) { throw 'product_profile: unreadable source configuration.' }
        Write-Warning "Failed to parse source JSON at '$SourcePath': $_"
        $sourceObj = [pscustomobject]@{}
    }
    if ($null -eq $sourceObj) { $sourceObj = [pscustomobject]@{} }

    $targetObj = [pscustomobject]@{}
    $ownedProfileJson = $null
    if (Test-Path -LiteralPath $TargetPath) {
        $targetContent = Get-Content -LiteralPath $TargetPath -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($targetContent)) {
            if ($isClientConfig) { $ownedProfileJson = Get-ProductProfileJson $targetContent -DisplayName '.copilottools/config.json' }
            if ($isClientConfig) {
                try { $targetObj = ConvertFrom-ClientJson -Text $targetContent -Path $TargetPath }
                catch { throw 'product_profile: unreadable target configuration.' }
            } else {
                $targetObj = ConvertFrom-ClientJson -Text $targetContent -Path $TargetPath
            }
        }
    }
    if ($null -eq $targetObj) {
        $targetObj = [pscustomobject]@{}
    }

    $changed = Merge-PsObjects -Source $sourceObj -Target $targetObj -SeedOnlyKeys $SeedOnlyKeys

    $removedHooks = @()
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $removedHooks = @(Remove-DeadHookEntries `
            -Settings $targetObj `
            -Root $RepoRoot `
            -SourceCommands (Get-HookCommands -Settings $sourceObj) `
            -PendingDeletions $PendingDeletions)
        if ($removedHooks.Count -gt 0) { $changed = $true }
    }

    if ($changed -and -not $DryRun) {
        $targetDir = Split-Path -Parent $TargetPath
        if (-not [string]::IsNullOrWhiteSpace($targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }
        $json = if ($ownedProfileJson) {
            ConvertTo-JsonWithOwnedProductProfile -Config $targetObj -OwnedProfileJson $ownedProfileJson
        } else {
            ConvertTo-Json -InputObject $targetObj -Depth 100
        }
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($TargetPath, ($json + "`r`n"), $encoding)
    }

    $actionValue = if ($changed) { 'merged' } else { 'no-change' }
    return [pscustomobject]@{
        changed = $changed
        action = $actionValue
        removedDeadHooks = $removedHooks
    }
}
