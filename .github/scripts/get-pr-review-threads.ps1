#Requires -Version 7
<#
.SYNOPSIS
    Collect every PR review thread in ONE GraphQL query: node IDs, resolution
    state, file/line, and each comment's numeric REST id, author and body.

.DESCRIPTION
    This is the whole of "fetch review feedback" for github-review-comments
    (SKILL.md step 5). One call returns both IDs a thread needs, which is what
    makes a second fetch pointless:

      * the GraphQL thread node id (PRRT_...) -- the ONLY id that can resolve a
        thread, since REST has no resolve endpoint;
      * each comment's REST databaseId -- the ONLY id that can reply in-thread,
        via the REST 'in_reply_to' field.

    Before this, collecting threads meant a REST pass for bodies and numeric ids
    plus a GraphQL pass for node ids, and when the bot-review loop had already
    fetched the same bodies during its poll, a third copy of the same data. The
    loop handing its bodies over as a payload was the earlier attempt at that,
    and it was strictly worse: it depended on the specialist remembering to use
    it, it carried no PRRT_ ids, and it went stale while the round waited.
    One live call costs less than a stale payload plus the query it cannot avoid.

    GraphQL logins keep the '[bot]' suffix off, unlike REST -- 'chatgpt-codex-
    connector' here vs 'chatgpt-codex-connector[bot]' there. Both spellings are
    matched, because a filter built from one and applied to the other silently
    returns nothing and reads as "no bot feedback".

.PARAMETER Repo
    Owner/repo string, e.g. "org/repo".

.PARAMETER PrNumber
    Pull request number.

.PARAMETER UnresolvedOnly
    Return only threads with isResolved = false. This is the normal review-queue
    case: a resolved thread has been dealt with and must not be re-processed.

.PARAMETER BotsOnly
    Return only known-bot threads for a deliberately bot-scoped diagnostic.
    Never use this filter in the orchestrated review-comments workflow: it
    must process every unresolved thread, including those from human accounts.

.PARAMETER First
    Threads to request. Default 100 (GitHub's page maximum). A PR with more
    review threads than this reports truncated = true rather than silently
    returning a partial queue.

.EXAMPLE
    .\.github\scripts\get-pr-review-threads.ps1 -Repo "org/repo" -PrNumber 126 -UnresolvedOnly

.EXAMPLE
    .\.github\scripts\get-pr-review-threads.ps1 -Repo "org/repo" -PrNumber 126 -UnresolvedOnly -BotsOnly
#>
param(
    [string]$Repo,
    [int]$PrNumber,
    [switch]$UnresolvedOnly,
    [switch]$BotsOnly,
    [int]$First = 100,
    # Pagination ceiling; a walk that reaches it reports an incomplete inventory (status INCOMPLETE), never OK.
    [int]$MaxPages = 50
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Fail fast on missing required parameters. These used to be [Parameter(Mandatory)],
# but a missing mandatory parameter makes PowerShell prompt interactively - in a
# non-interactive agent run that prompt blocks forever (observed: 42-minute hang).
$missingParams = @()
if (-not $PSBoundParameters.ContainsKey('Repo')) { $missingParams += '-Repo' }
if (-not $PSBoundParameters.ContainsKey('PrNumber')) { $missingParams += '-PrNumber' }
if ($missingParams.Count -gt 0) {
    @{ status = "ERROR"; detail = "Missing required parameter(s): $($missingParams -join ', '). Never rely on PowerShell prompting - it hangs non-interactive agent runs." } | ConvertTo-Json -Compress
    exit 1
}

. (Join-Path $PSScriptRoot 'gh-invoke-lib.ps1')

# Both spellings of every known review bot: GraphQL strips the '[bot]' suffix
# that REST keeps.
$script:BotLogins = @(
    'chatgpt-codex-connector', 'chatgpt-codex-connector[bot]',
    'codex',
    # ReviewBot GitHub App: ChatGPT Reviewer findings published by the review contour.
    'openvpngate-reviewbot-chatgpt', 'openvpngate-reviewbot-chatgpt[bot]'
)

$ownerName, $repoName = $Repo -split '/', 2
if ([string]::IsNullOrWhiteSpace($ownerName) -or [string]::IsNullOrWhiteSpace($repoName)) {
    @{ status = 'ERROR'; detail = "-Repo must be 'owner/repo', got '$Repo'." } | ConvertTo-Json -Compress
    exit 1
}

$query = @'
query($owner:String!, $name:String!, $pr:Int!, $first:Int!, $after:String) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$pr) {
      reviewThreads(first:$first, after:$after) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          isOutdated
          path
          line
          originalLine
          comments(first:100) {
            totalCount
            nodes {
              databaseId
              body
              author { login __typename }
            }
          }
        }
      }
    }
  }
}
'@

# Cursor pagination: one page of threads used to be fetched and the rest
# silently dropped (a PR with more than -First threads reported truncated=true
# and everyone moved on with a partial queue — unresolved bot threads past the
# first page were never processed). Walk every page until hasNextPage is false.
# comments(first:100) is raised from 50 so long threads do not lose their tail
# silently either.
$allThreadNodes = [System.Collections.Generic.List[object]]::new()
$totalCountOnPr = 0
$hasNextPage = $true
$cursor = $null
$pageCount = 0
# Completeness is tracked on its own: the loop variable says "fetch another page", not "the inventory is whole".
# Any reason here makes the result INCOMPLETE (truncated = true), so no consumer can read a partial queue as complete.
$incompleteReasons = [System.Collections.Generic.List[string]]::new()
while ($hasNextPage) {
    $pageCount++
    if ($pageCount -gt $MaxPages) {
        $incompleteReasons.Add("pagination limit of $MaxPages pages reached with more pages remaining")
        break
    }
    $arguments = @('api', 'graphql', '-f', "query=$query", '-F', "owner=$ownerName", '-F', "name=$repoName", '-F', "pr=$PrNumber", '-F', "first=$First")
    if (-not [string]::IsNullOrWhiteSpace($cursor)) { $arguments += @('-f', "after=$cursor") }

    $raw = Invoke-GhWithTimeout -JoinOutput -IncludeStderr -Arguments $arguments

    if ($null -eq $raw) {
        @{ status = 'ERROR'; detail = 'gh api graphql timed out reading review threads.' } | ConvertTo-Json -Compress
        exit 1
    }

    $parsed = $raw | ConvertFrom-Json -ErrorAction SilentlyContinue
    if ($null -eq $parsed -or $null -eq $parsed.PSObject.Properties['data'] -or $null -eq $parsed.data) {
        @{ status = 'ERROR'; detail = "Could not read review threads: $raw" } | ConvertTo-Json -Compress
        exit 1
    }

    $threadsNode = $parsed.data.repository.pullRequest.reviewThreads
    if ($pageCount -eq 1) {
        $totalProperty = $threadsNode.PSObject.Properties['totalCount']
        if ($null -eq $totalProperty -or $null -eq $totalProperty.Value) { $incompleteReasons.Add('totalCount is missing') }
        else { $totalCountOnPr = [int]$totalProperty.Value }
    }
    foreach ($node in @($threadsNode.nodes)) { $allThreadNodes.Add($node) }
    # Property-safe reads under Set-StrictMode. Missing pagination metadata stops the walk AND marks the inventory
    # incomplete: it can no longer be shown that no further page exists.
    $pageInfoProperty = $threadsNode.PSObject.Properties['pageInfo']
    $hasNextProperty = if ($null -ne $pageInfoProperty -and $null -ne $pageInfoProperty.Value) { $pageInfoProperty.Value.PSObject.Properties['hasNextPage'] } else { $null }
    if ($null -eq $hasNextProperty -or $null -eq $hasNextProperty.Value) {
        $incompleteReasons.Add("pagination metadata missing on page $pageCount")
        $hasNextPage = $false
        $cursor = $null
    } else {
        $hasNextPage = [bool]$hasNextProperty.Value
        $cursor = [string]$pageInfoProperty.Value.PSObject.Properties['endCursor']?.Value
        if ($hasNextPage -and [string]::IsNullOrWhiteSpace($cursor)) {
            $incompleteReasons.Add("page $pageCount reports more pages but no cursor")
            $hasNextPage = $false
        }
    }
}

# Reconcile before any filtering: every thread GitHub counts must have been collected.
if ($incompleteReasons.Count -eq 0 -and $allThreadNodes.Count -ne $totalCountOnPr) {
    $incompleteReasons.Add("collected $($allThreadNodes.Count) threads but the PR reports $totalCountOnPr")
}
# Comments are read in one page of 100 per thread: a longer thread would lose its latest replies, so it makes the
# inventory incomplete instead of reporting a partial thread as whole.
foreach ($node in $allThreadNodes) {
    $commentTotal = $node.comments.PSObject.Properties['totalCount']?.Value
    if ($null -ne $commentTotal -and [int]$commentTotal -gt @($node.comments.nodes).Count) {
        $incompleteReasons.Add("thread $($node.id) has $commentTotal comments but only $(@($node.comments.nodes).Count) were read")
    }
}
$complete = $incompleteReasons.Count -eq 0

$nodes = @($allThreadNodes)

$threads = [System.Collections.Generic.List[object]]::new()
foreach ($node in $nodes) {
    $comments = @($node.comments.nodes)
    if ($comments.Count -eq 0) { continue }

    $firstAuthor = $comments[0].author
    $firstLogin = if ($null -ne $firstAuthor) { [string]$firstAuthor.login } else { '' }
    $isBot = ($firstLogin -in $script:BotLogins) -or
             ($null -ne $firstAuthor -and [string]$firstAuthor.__typename -eq 'Bot')

    if ($UnresolvedOnly -and [bool]$node.isResolved) { continue }
    if ($BotsOnly -and -not $isBot) { continue }

    # The reply target is the thread's FIRST comment: REST 'in_reply_to' wants
    # the comment being replied to, and replying to your own earlier reply
    # nests under the wrong item.
    $threads.Add([pscustomobject]@{
        threadId     = [string]$node.id
        isResolved   = [bool]$node.isResolved
        isOutdated   = [bool]$node.isOutdated
        path         = [string]$node.path
        line         = if ($null -ne $node.line) { $node.line } else { $node.originalLine }
        author       = $firstLogin
        isBot        = $isBot
        replyToId    = $comments[0].databaseId
        commentCount = $comments.Count
        comments     = @($comments | ForEach-Object {
            $author = $_.author
            [pscustomobject]@{
                id     = $_.databaseId
                author = if ($null -ne $author) { [string]$author.login } else { '' }
                body   = [string]$_.body
            }
        })
    })
}

[pscustomobject]@{
    status    = $(if ($complete) { 'OK' } else { 'INCOMPLETE' })
    repo      = $Repo
    prNumber  = $PrNumber
    total     = $threads.Count
    totalOnPr = $totalCountOnPr
    truncated = -not $complete
    detail    = $(if ($complete) { '' } else { 'review-thread inventory is incomplete: ' + ($incompleteReasons -join '; ') })
    filters   = [pscustomobject]@{ unresolvedOnly = [bool]$UnresolvedOnly; botsOnly = [bool]$BotsOnly }
    threads   = @($threads)
} | ConvertTo-Json -Depth 8 -Compress
if (-not $complete) { exit 1 }
