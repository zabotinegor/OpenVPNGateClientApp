<#
.SYNOPSIS
    Finds valid, spoofed and malformed review certificates among the PR comments.

.DESCRIPTION
    Dot-sourced by assert-review-certificate.ps1. The phases here are invoked with '. Invoke-Name', so
    they run in the caller's scope and read and set that script's variables.
#>

function Read-ReviewCertificates {
    # The terminal v1 marker, not the human-readable Host headline, is the
    # protocol. Match exactly one complete marker with a bounded, unquoted
    # body and no extra HTML comment markers (same constraints as the watcher).
    $hostRx = [regex]'(?s)\A(?!\s*(?:>|\x60\x60\x60))(?:(?!<!--)[\s\S]){0,800}<!-- openvpngate-agent:v1 role=orchestrator-watch head=(?<head>[0-9a-f]{40}) status=clean reviews=clean ci=success required_checks=(?<rc>[1-9][0-9]*) conflicts=none(?: reviewed_head=(?<reviewed>[0-9a-f]{40}))? base=(?<base>[0-9a-f]{40}) generation=(?<gen>[1-9][0-9]*) -->\z'
    $spoofed = 0; $malformed = 0; $engaged = $false
    $certs = @()
    foreach ($c in $comments) {
        $body = [string]$c.body
        $login = [string]$c.user.login
        $trusted = $issuers | Where-Object { $_ -ieq $login }
        # The CLEAN Issuer App is trusted only with its exact login, Bot type and App id (the same three-way check as
        # the Host's CleanIssuerApp.IsAuthorOf); a matching login alone is not enough. Owner/other issuers stay login-based.
        if ($trusted -and $login -ieq $CleanIssuerLogin) {
            $uType = if ($null -ne $c.user.PSObject.Properties['type']) { [string]$c.user.type } else { '' }
            $app = if ($null -ne $c.PSObject.Properties['performed_via_github_app']) { $c.performed_via_github_app } else { $null }
            $appId = if ($null -ne $app -and $null -ne $app.PSObject.Properties['id']) { [string]$app.id } else { '' }
            if ($login -cne $CleanIssuerLogin -or $uType -cne 'Bot' -or $appId -ne [string]$CleanIssuerAppId) { $trusted = $null }
        }
        $looksLikeCert = $body.TrimStart().StartsWith($title, [StringComparison]::Ordinal) -or $body.Contains('openvpngate-review-pass:v1')
        $hostCleanLike = $body.Contains('role=orchestrator-watch ') -and $body.Contains('status=clean')
        # The Trusted Host publishes its intent comments as the ReviewBot App. Engagement only (it makes Enforcement=auto
        # stricter); that App is never a certificate issuer.
        if (-not $trusted -and $login -ceq 'openvpngate-reviewbot-chatgpt[bot]' -and $null -ne $c.user.PSObject.Properties['type'] -and [string]$c.user.type -ceq 'Bot' -and $body.Contains('openvpngate-agent:v1 role=orchestrator-action ') -and
            $null -ne $c.PSObject.Properties['performed_via_github_app'] -and $null -ne $c.performed_via_github_app -and
            [string]$c.performed_via_github_app.id -eq '5058418') { $engaged = $true }
        if (-not $trusted) { if ($looksLikeCert -or $hostCleanLike) { $spoofed++ }; continue }
        if ($body.Contains('openvpngate-agent:v1') -or $body.Contains('openvpngate-review-pass:v1') -or $body.Contains('openvpngate-reviewbot-review-')) { $engaged = $true }
        if ($hostCleanLike) {
            # Live production form: the trusted host's independently verified terminal CLEAN marker.
            $h = $hostRx.Match($body)
            $hok = $body.Length -le 1000 -and $h.Success -and
                ([string]$c.created_at -eq [string]$c.updated_at) -and
                ([int]$h.Groups['rc'].Value -gt 0)
            # A review carried across update-branch merges is never taken on the marker's word: the reviewed head
            # needs its own trusted review anchor and the chain to the live head is re-verified here.
            if ($hok -and $h.Groups['reviewed'].Success -and $h.Groups['head'].Value -eq $live.Head) {
                $reviewed = $h.Groups['reviewed'].Value
                $anchorRx = "(?s)\A[^<]{0,200}<!-- openvpngate-agent:v1 role=orchestrator-review-clean head=$reviewed status=review_clean reviews=clean version=2 -->\z"
                $anchored = @($comments | Where-Object {
                        if ([string]$_.body -cnotmatch $anchorRx -or [string]$_.created_at -ne [string]$_.updated_at) { return $false }
                        $who = [string]$_.user.login
                        if (@($issuers | Where-Object { $_ -ieq $who }).Count -eq 0) { return $false }
                        $type = if ($null -ne $_.user.PSObject.Properties['type']) { [string]$_.user.type } else { '' }
                        $via = if ($null -ne $_.PSObject.Properties['performed_via_github_app']) { $_.performed_via_github_app } else { $null }
                        # Same identities as the watcher: the CLEAN Issuer App, or a person writing without any App.
                        if ($who -ceq $CleanIssuerLogin) { return $type -ceq 'Bot' -and $null -ne $via -and [string]$via.id -eq [string]$CleanIssuerAppId }
                        return $type -ceq 'User' -and $null -eq $via
                    }).Count -gt 0
                $hok = $anchored -and (Test-ReviewCarryChain -Repo $Repo -ReviewedHead $reviewed -Head $live.Head -TargetSha $baseTip -RemoteUrl $CarryRemoteUrl)
            }
            if ($hok) {
                $certs += [pscustomobject]@{ Id = [string]$c.id; Created = [string]$c.created_at; Head = $h.Groups['head'].Value; Base = $h.Groups['base'].Value; Basis = 'host_clean'; Reviewed = $h.Groups['reviewed'].Value }
            } else { $malformed++ }
            continue
        }
        if (-not $looksLikeCert) { continue }
        $m = $markerRx.Match($body)
        $ok = $m.Success -and ($body.TrimStart().StartsWith($title, [StringComparison]::Ordinal))
        if ($ok) {
            $ok = ([string]$c.created_at -eq [string]$c.updated_at) -and
                ($m.Groups['repo'].Value -ieq $Repo) -and ([int]$m.Groups['pr'].Value -eq $PrNumber) -and
                $body.Contains("HEAD: ``$($m.Groups['head'].Value)``") -and
                $body.Contains("`` at ``$($m.Groups['base'].Value)``") -and
                $body.Contains("Basis: ``$($m.Groups['basis'].Value)``") -and
                $body.Contains('Merge conflicts: NONE') -and
                $body.Contains("Evidence SHA-256: ``$($m.Groups['ev'].Value)``") -and
                $body.Contains("Fingerprint SHA-256: ``$($m.Groups['fp'].Value)``")
        }
        if ($ok) {
            $canonical = '{"version":"openvpngate-review-pass:v1","repo":"' + $m.Groups['repo'].Value.ToLowerInvariant() +
                '","pr":' + $PrNumber + ',"head":"' + $m.Groups['head'].Value + '","baseSha":"' + $m.Groups['base'].Value +
                '","basis":"' + $m.Groups['basis'].Value + '","evidence_sha256":"' + $m.Groups['ev'].Value + '"}'
            $ok = (Get-Sha256Hex $canonical) -eq $m.Groups['fp'].Value
        }
        if (-not $ok) { $malformed++; continue }
        $certs += [pscustomobject]@{ Id = [string]$c.id; Created = [string]$c.created_at; Head = $m.Groups['head'].Value; Base = $m.Groups['base'].Value; Basis = $m.Groups['basis'].Value }
    }
}
