# Independent tree proof for an old same-head GitHub test merge. Call only while holding the merge lock.

function Resolve-IndependentMergeTree {
    param([string]$Base, [string]$Head, [string]$CachedBase)
    if ($BaseBranch -cne 'main' -or
        @($Base, $Head, $CachedBase).Where({ $_ -cnotmatch '^[0-9a-f]{40}$' }).Count -ne 0) {
        throw 'independent tree proof requires the exact main and PR commit IDs'
    }
    $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $tempRoot = [IO.DirectoryInfo]::new([IO.Path]::GetTempPath()).FullName
    $work = Join-Path $tempRoot ('merge-tree-proof-' + [guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $work) { throw 'independent tree proof scratch path already exists' }
    $null = [IO.Directory]::CreateDirectory($work)
    try {
        $database = Join-Path $work 'proof.git'
        $emptyConfig = Join-Path $work 'empty.gitconfig'
        [IO.File]::WriteAllText($emptyConfig, '')
        $envProof = @{
            GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_GLOBAL = $emptyConfig
            GIT_TERMINAL_PROMPT = '0'; GIT_NO_REPLACE_OBJECTS = '1'
            GIT_ATTR_NOSYSTEM = '1'; GCM_INTERACTIVE = 'Never'; GH_PROMPT_DISABLED = '1'
        }
        $runner = @{ FilePath = $git; EnvironmentOverrides = $envProof; RemoveEnvironmentPrefix = 'GIT_' }
        $init = Invoke-BoundedCommand @runner -Arguments @(
            'init', '--bare', '--template=', '--object-format=sha1', $database
        ) -TimeoutSeconds 10
        if ($init.exitCode -ne 0) { throw 'could not initialize isolated Git object store' }

        # Only the existing gh auth helper may authenticate to the fixed GitHub HTTPS origin.
        # Fetch exactly the advertised base and PR HEAD refs, then pin them independently.
        $repoUrl = "https://github.com/$Repo.git"
        $prefix = @("--git-dir=$database", '-c', 'core.hooksPath=', '-c', 'protocol.allow=never',
            '-c', 'protocol.https.allow=always', '-c', 'http.followRedirects=false',
            '-c', 'credential.helper=', '-c', 'credential.helper=!gh auth git-credential',
            '-c', "remote.origin.url=$repoUrl", '-c', 'remote.origin.promisor=true',
            '-c', 'remote.origin.partialCloneFilter=blob:none')
        $fetch = Invoke-BoundedCommand @runner -Arguments ($prefix + @(
            'fetch', '--no-tags', '--no-recurse-submodules', '--no-write-fetch-head', '--filter=blob:none',
            '--', 'origin', 'refs/heads/main:refs/merge-proof/base', "refs/pull/$PrNumber/head:refs/merge-proof/head"
        )) -TimeoutSeconds 120
        if ($fetch.exitCode -ne 0) { throw 'could not fetch the exact base and PR refs into the isolated Git store' }
        $pinB = Invoke-BoundedCommand @runner -Arguments ($prefix + @(
            'rev-parse', '--verify', 'refs/merge-proof/base^{commit}'
        )) -TimeoutSeconds 10
        $pinH = Invoke-BoundedCommand @runner -Arguments ($prefix + @(
            'rev-parse', '--verify', 'refs/merge-proof/head^{commit}'
        )) -TimeoutSeconds 10
        if ($pinB.exitCode -ne 0 -or $pinH.exitCode -ne 0 -or
            $pinB.stdout.Trim() -cne $Base -or $pinH.stdout.Trim() -cne $Head) {
            throw 'live base or PR HEAD moved during the independent fetch'
        }
        return Get-IsolatedMergeTree -Git $git -Prefix $prefix -Environment $envProof -Base $Base -Head $Head -CachedBase $CachedBase
    } finally {
        $entry = Get-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
        if ($entry -and $entry.PSIsContainer -and
            [IO.Path]::TrimEndingDirectorySeparator($entry.Parent.FullName) -eq [IO.Path]::TrimEndingDirectorySeparator($tempRoot) -and
            $entry.Name -cmatch '^merge-tree-proof-[0-9a-f]{32}$' -and
            -not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $entry.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# Pure Git phase; offline tests exercise this with real commit DAGs in temporary repositories.
function Get-IsolatedMergeTree {
    param([string]$Git, [string[]]$Prefix, [hashtable]$Environment,
        [string]$Base, [string]$Head, [string]$CachedBase)
    if (@($Base, $Head, $CachedBase).Where({ $_ -cnotmatch '^[0-9a-f]{40}$' }).Count -ne 0) {
        throw 'invalid Git object IDs for the isolated merge'
    }
    $runner = @{ FilePath = $Git; EnvironmentOverrides = $Environment; RemoveEnvironmentPrefix = 'GIT_' }
    $old = Invoke-BoundedCommand @runner -Arguments ($Prefix + @('merge-base', '--is-ancestor', $CachedBase, $Base)) -TimeoutSeconds 20
    if ($old.exitCode -ne 0) { throw 'the cached test merge is not proven to use an ancestor of current main' }
    $merge = Invoke-BoundedCommand @runner -Arguments ($Prefix + @(
        'merge-tree', '--write-tree', '--no-messages', $Base, $Head
    )) -TimeoutSeconds 45
    $tree = $merge.stdout.Trim()
    # Git emits a tree even on a conflicted merge. Never interpret any nonzero exit as a proof.
    if ($merge.exitCode -ne 0 -or $tree -cnotmatch '^[0-9a-f]{40}$') {
        throw 'independent Git merge did not produce a clean, unambiguous tree'
    }
    # The GitHub implementation can make different heuristic choices on renames or overlaps.
    # Limit the exceptional path to one common ancestor and disjoint additions/modifications.
    $common = Invoke-BoundedCommand @runner -Arguments ($Prefix + @('merge-base', '--all', $Base, $Head)) -TimeoutSeconds 20
    $ancestor = $common.stdout.Trim()
    if ($common.exitCode -ne 0 -or $ancestor -cnotmatch '^[0-9a-f]{40}$') {
        throw 'cannot independently prove a unique merge base'
    }
    $left = Get-IndependentTouchedPaths -Runner $runner -Prefix $Prefix -Ancestor $ancestor -Tip $Base
    $right = Get-IndependentTouchedPaths -Runner $runner -Prefix $Prefix -Ancestor $ancestor -Tip $Head
    foreach ($a in $left) {
        foreach ($b in $right) {
            if ($a.Equals($b, [StringComparison]::OrdinalIgnoreCase) -or
                $a.StartsWith("$b/", [StringComparison]::OrdinalIgnoreCase) -or
                $b.StartsWith("$a/", [StringComparison]::OrdinalIgnoreCase)) {
                throw 'GitHub must supply a current test merge for overlapping changes'
            }
        }
    }
    return $tree
}

function Get-IndependentTouchedPaths {
    param([hashtable]$Runner, [string[]]$Prefix, [string]$Ancestor, [string]$Tip)
    # --no-renames exposes each rename as D+A and the D is refused. NUL separates exact paths.
    $diff = Invoke-BoundedCommand @Runner -Arguments ($Prefix + @(
        'diff', '--name-status', '--no-renames', '--no-ext-diff', '-z', $Ancestor, $Tip, '--'
    )) -TimeoutSeconds 20
    if ($diff.exitCode -ne 0) { throw 'cannot verify independently changed paths' }
    if ($diff.stdout.Length -eq 0) { return @() }
    $parts = $diff.stdout.Split([char]0)
    if ($parts.Length % 2 -ne 1 -or $parts[-1].Length -ne 0 -or $parts.Length -gt 1001) {
        throw 'changed-path inventory is malformed or too large for the independent proof'
    }
    for ($i = 0; $i -lt $parts.Length - 1; $i += 2) {
        $path = $parts[$i + 1]
        if ($parts[$i] -cnotin @('A', 'M') -or $path -cnotmatch '^[ -~]+$' -or
            $path -match '(^|/)\.(gitattributes|gitmodules)$') {
            throw 'GitHub must supply a current test merge for deletions, renames, or ambiguous merge attributes'
        }
        $path
    }
}
