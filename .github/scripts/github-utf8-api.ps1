#Requires -Version 7
<#
Decode native gh api stdout as UTF-8, independently of the machine's OEM
console code page. GitHub emits UTF-8 JSON; PowerShell can otherwise turn
the U+2014 in the strict host CLEAN title into mojibake (notably on cp866).

The encoding changes are scoped to one synchronous native call and restored
even after a failure. No CLI tokens, service credentials, or global startup
settings are modified. Dot-source from the calling script.
#>
# Read-only `repos/...` GETs run under the ReviewBot App installation token when one is available, with owner
# fallback (github-read-identity.ps1). Missing helper = owner only, as before.
$githubReadIdentityPath = Join-Path $PSScriptRoot 'github-read-identity.ps1'
if (Test-Path -LiteralPath $githubReadIdentityPath) { . $githubReadIdentityPath }

function Invoke-GitHubApiUtf8 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Path,
        [ValidateRange(1,100)][int]$Depth = 40
    )
    # A host without an attached console can refuse to read or set the console encoding; the native
    # stdout pipe is then decoded by $OutputEncoding alone, so tolerate that instead of failing.
    $savedConsoleEncoding = $null
    try { $savedConsoleEncoding = [Console]::OutputEncoding } catch { Write-Verbose "Ignored: $_" }
    $savedPipelineEncoding = $OutputEncoding
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        try { [Console]::OutputEncoding = $utf8 } catch { Write-Verbose "Ignored: $_" }
        $OutputEncoding = $utf8
        $read = {
            param([string[]]$GhArgs)
            $lines = @(& $Command @GhArgs 2>$null)
            [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0 -and $lines.Count -gt 0); Output = $lines }
        }
        # The real gh only: a test double passed as -Command keeps its own behaviour and never reaches the App.
        $result = if ($Command -eq 'gh' -and (Get-Command Invoke-GitHubReadWithFallback -ErrorAction SilentlyContinue)) {
            Invoke-GitHubReadWithFallback -Arguments @('api', $Path) -Invoke $read
        } else { & $read @('api', $Path) }
        if (-not $result.Ok) {
            throw "GitHub API read failed: $Path"
        }
        ($result.Output -join [Environment]::NewLine) | ConvertFrom-Json -Depth $Depth
    }
    finally {
        if ($null -ne $savedConsoleEncoding) { try { [Console]::OutputEncoding = $savedConsoleEncoding } catch { Write-Verbose "Ignored: $_" } }
        $OutputEncoding = $savedPipelineEncoding
    }
}
