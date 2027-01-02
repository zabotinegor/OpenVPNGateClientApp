<#
.SYNOPSIS
    External commands, resilient file writes and repository-relative file maps of Agent Sync.

.DESCRIPTION
    Dot-sourced by sync-agent-assets.ps1; not an entry point.
#>

function ConvertTo-QuotedProcessArgument {
    # Quotes a single argument per the CommandLineToArgvW escaping rules so it
    # survives being joined into ONE pre-built command-line string. Needed
    # because Start-Process -ArgumentList <string[]> does NOT auto-quote array
    # elements containing spaces - it joins them with plain spaces, silently
    # splitting a spaced path (e.g. 'C:\Users\Jane Doe\...') into separate
    # argv entries on the receiving side (unlike ProcessStartInfo.ArgumentList,
    # which quotes each element correctly, or a normal '&' call).
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    if ($Value.Length -gt 0 -and $Value.IndexOfAny([char[]]@(' ', "`t", '"')) -lt 0) {
        return $Value
    }

    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $index = 0
    while ($index -lt $Value.Length) {
        if ($Value[$index] -eq '\') {
            $backslashCount = 0
            while ($index -lt $Value.Length -and $Value[$index] -eq '\') { $backslashCount++; $index++ }
            if ($index -eq $Value.Length) { [void]$builder.Append([char]'\', $backslashCount * 2) }
            elseif ($Value[$index] -eq '"') {
                [void]$builder.Append([char]'\', $backslashCount * 2 + 1)
                [void]$builder.Append('"')
                $index++
            }
            else { [void]$builder.Append([char]'\', $backslashCount) }
        }
        elseif ($Value[$index] -eq '"') {
            [void]$builder.Append('\"')
            $index++
        }
        else {
            [void]$builder.Append($Value[$index])
            $index++
        }
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Invoke-ExternalCommand {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$FailureMessage
    )

    # Redirect stdout/stderr to temp files instead of merging them into
    # PowerShell's pipeline via '2>&1'. A shallow clone ('git clone --depth')
    # of a LOCAL repository path still goes through the smart pack-negotiation
    # protocol - git spawns a 'git-upload-pack' grandchild that inherits the
    # stdout/stderr pipe handles. Windows only signals EOF on an anonymous
    # pipe once every handle to its write end closes, including ones
    # inherited by that grandchild; PowerShell's native-command '2>&1' capture
    # can then hang indefinitely waiting for EOF that the already-exited
    # direct child will never provide by itself. This was reproduced directly
    # (git.exe clone plus a still-running git-upload-pack.exe blocked the
    # whole call). File redirection has no such handle-coupling: the OS
    # signals process exit independently of who still holds the file open.
    #
    # The array elements are pre-quoted and joined into a single command-line
    # string (rather than passed as -ArgumentList $Arguments directly) because
    # Start-Process -ArgumentList <string[]> joins array elements with plain
    # spaces and does not quote ones containing spaces - a path argument with
    # a space (e.g. under a Windows user profile like 'C:\Users\Jane Doe\...')
    # would otherwise be split into multiple separate argv entries.
    $stdoutPath = [System.IO.Path]::GetTempFileName()
    $stderrPath = [System.IO.Path]::GetTempFileName()
    try {
        $argumentLine = (@($Arguments) | ForEach-Object { ConvertTo-QuotedProcessArgument -Value $_ }) -join ' '
        $process = Start-Process -FilePath $FilePath -ArgumentList $argumentLine -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        $exitCode = $process.ExitCode
        $output = @()
        if (Test-Path -LiteralPath $stdoutPath) { $output += @(Get-Content -LiteralPath $stdoutPath -Encoding UTF8 -ErrorAction SilentlyContinue) }
        if (Test-Path -LiteralPath $stderrPath) { $output += @(Get-Content -LiteralPath $stderrPath -Encoding UTF8 -ErrorAction SilentlyContinue) }
    }
    finally {
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    if ($exitCode -ne 0) {
        $details = (($output | Out-String).Trim())
        if ([string]::IsNullOrWhiteSpace($details)) {
            throw "$FailureMessage ExitCode=$exitCode."
        }

        throw "$FailureMessage ExitCode=$exitCode. Output: $details"
    }

    return @($output)
}

function Write-AllLinesUtf8WithRetry {
    param(
        [string]$Path,
        [string[]]$Lines,
        [int]$MaxAttempts = 5,
        [int]$DelayMs = 150,
        [string]$NewLine = "`r`n"
    )

    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $content = [string]::Join($NewLine, $Lines)
    if ($Lines.Count -gt 0) {
        $content += $NewLine
    }

    $attempt = 0
    while ($attempt -lt $MaxAttempts) {
        try {
            $encoding = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($Path, $content, $encoding)
            return
        }
        catch [System.IO.IOException] {
            $attempt++
            if ($attempt -ge $MaxAttempts) {
                throw
            }
            Start-Sleep -Milliseconds $DelayMs
        }
    }
}

function Convert-ToRepoRelativePath {
    param([string]$Path)
    return ($Path -replace '\\', '/').TrimStart('/')
}

function Get-RelativePath {
    param(
        [string]$Root,
        [string]$Path
    )

    $rootFullPath = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $pathFullPath = [System.IO.Path]::GetFullPath($Path)

    if (-not $pathFullPath.StartsWith($rootFullPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Path '$Path' is outside root '$Root'."
    }

    return $pathFullPath.Substring($rootFullPath.Length)
}

# The per-file tests below run for every synchronized file, several times in one sync: a pipeline and a cmdlet
# call per file and pattern cost seconds on a slow computer.
function Test-AnyPatternMatch {
    param([string]$Value, [string[]]$Patterns)
    foreach ($pattern in $Patterns) { if ($Value -match $pattern) { return $true } }
    return $false
}

function Get-FileSha256 {
    # Same text as (Get-FileHash -Algorithm SHA256).Hash.
    param([Parameter(Mandatory)][string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
        finally { $sha.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-RelativeFileMap {
    param(
        [string]$Root,
        [string[]]$ScopePaths,
        [string[]]$ExcludePattern = @()
    )

    $map = @{}
    foreach ($scopePath in $ScopePaths) {
        $absoluteScope = Join-Path $Root $scopePath
        if (-not (Test-Path -LiteralPath $absoluteScope)) {
            continue
        }

        if (Test-Path -LiteralPath $absoluteScope -PathType Leaf) {
            $relative = Convert-ToRepoRelativePath -Path (Get-RelativePath -Root $Root -Path $absoluteScope)
            if (-not (Test-AnyPatternMatch -Value $relative -Patterns $ExcludePattern)) {
                $map[$relative] = $absoluteScope
            }
        } else {
            foreach ($file in @(Get-ChildItem -LiteralPath $absoluteScope -File -Recurse)) {
                $relative = Convert-ToRepoRelativePath -Path (Get-RelativePath -Root $Root -Path $file.FullName)
                if (-not (Test-AnyPatternMatch -Value $relative -Patterns $ExcludePattern)) {
                    $map[$relative] = $file.FullName
                }
            }
        }
    }

    return $map
}
