<#
.SYNOPSIS
    GitHub access, evidence publishing and the final result of merge-pr-locked.ps1.

.DESCRIPTION
    Dot-sourced by merge-pr-locked.ps1; not an entry point.
#>

function Finish {
    param([string]$Result, [int]$Code, [string]$Reason, [hashtable]$Extra = @{})
    $out = [ordered]@{ result = $Result; reason = $Reason; repo = $Repo; pr = $PrNumber; head = $HeadSha }
    foreach ($k in $Extra.Keys) { $out[$k] = $Extra[$k] }
    $out['log'] = @($script:Log)
    [pscustomobject]$out | ConvertTo-Json -Depth 6 -Compress
    exit $Code
}

function Invoke-Gh {
    <# Runs gh once with a wall-clock limit. Returns Ok/Out/TimedOut/Exit. Never retries. #>
    param([string[]]$GhArgs, [int]$TimeoutSeconds = 30)
    $job = Start-ThreadJob -ScriptBlock {
        param($a)
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        $o = & gh @a 2>&1 | ForEach-Object { "$_" }
        [pscustomobject]@{ Out = ($o -join "`n"); Exit = $LASTEXITCODE }
    } -ArgumentList (, $GhArgs)
    if (-not (Wait-Job $job -Timeout $TimeoutSeconds)) {
        Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Ok = $false; Out = ''; TimedOut = $true; Exit = -1 }
    }
    $r = Receive-Job $job; Remove-Job $job -Force
    [pscustomobject]@{ Ok = ($r.Exit -eq 0); Out = [string]$r.Out; TimedOut = $false; Exit = $r.Exit }
}

function Invoke-Graphql([string]$Query, [hashtable]$Variables) {
    $f = [IO.Path]::Combine([IO.Path]::GetTempPath(), "merge-lock-$([guid]::NewGuid().ToString('N')).json")
    try {
        [IO.File]::WriteAllText($f, (@{ query = $Query; variables = $Variables } | ConvertTo-Json -Depth 8 -Compress))
        $r = Invoke-Gh @('api', 'graphql', '--input', $f)
    } finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { $j = $null }
    $ok = $r.Ok -and $j -and -not $j.errors
    [pscustomobject]@{ Ok = [bool]$ok; Json = $j; Out = $r.Out; TimedOut = $r.TimedOut }
}

function Get-Json([string]$Endpoint, [switch]$Utf8Envelope) {
    $ghArgs = @('api', $Endpoint)
    # ASCII envelope avoids console-dependent decoding of exact Unicode GitHub metadata.
    if ($Utf8Envelope) { $ghArgs += @('--jq', '@base64') }
    $r = Invoke-Gh $ghArgs
    if (-not $r.Ok) {
        if ($r.Out -match 'HTTP 404|Not Found') { return $null }
        throw "GET $Endpoint failed: $(if ($r.TimedOut) { 'timeout' } else { $r.Out })"
    }
    $json = [string]$r.Out
    if ($Utf8Envelope) {
        $json = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($json.Trim()))
    }
    $json | ConvertFrom-Json
}

function Get-MainSha {
    $ref = Get-Json "repos/$Repo/git/ref/heads/$BaseBranch"
    $s = if ($ref) { [string]$ref.object.sha } else { '' }
    if ($s -notmatch $sha40) { throw "could not read $BaseBranch" }
    $s
}

function Get-Pr([int]$N) {
    $p = Get-Json "repos/$Repo/pulls/$N"
    if (-not $p) { throw "could not read PR #$N" }
    $p
}

function Get-Commit([string]$Sha) {
    $c = Get-Json "repos/$Repo/commits/$Sha"
    if (-not $c) { throw "could not read commit $Sha" }
    [pscustomobject]@{ Sha = $Sha; Tree = [string]$c.commit.tree.sha; Parents = @($c.parents | ForEach-Object { [string]$_.sha }) }
}

function Get-TrustedCreators {
    $raw = [Environment]::GetEnvironmentVariable('CI_GATE_TRUSTED_CREATORS')
    if ([string]::IsNullOrWhiteSpace($raw)) { return @('zabotinegor', 'openvpngate-ci-gate[bot]', 'github-actions[bot]') }
    @($raw -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Publish-Evidence([string]$Pr, [string]$Text, [string]$Marker) {
    <#
      Posts a PR comment and reads it back. Returns the comment id only when GitHub returns the stored body with
      the exact marker; otherwise $null. Only a returned id counts as persisted evidence.
    #>
    $c = Invoke-Gh @('api', '-X', 'POST', "repos/$Repo/issues/$Pr/comments", '-f', "body=$Text`n<!-- $Marker -->")
    $id = $null
    if ($c.Ok) { try { $id = [string](($c.Out | ConvertFrom-Json).id) } catch { $id = $null } }
    if (-not ($id -match '^\d+$')) { Note "evidence comment on #$Pr not confirmed: $(if ($c.TimedOut) { 'timeout' } else { $c.Out })"; return $null }
    $back = $null; try { $back = Get-Json "repos/$Repo/issues/comments/$id" } catch { Note "evidence read-back failed: $($_.Exception.Message)" }
    if ($back -and ([string]$back.body).Contains("<!-- $Marker -->")) { Note "evidence persisted on #$Pr (comment $id)"; return $id }
    Note "evidence comment $id on #$Pr could not be read back"
    $null
}
