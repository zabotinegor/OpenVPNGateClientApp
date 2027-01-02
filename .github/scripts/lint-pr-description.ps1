#Requires -Version 7
<#
.SYNOPSIS
    Validate public pull request title/body without exposing private SDLC data.
.DESCRIPTION
    Lightweight deterministic gate for developer/release PRs and draft bootstraps.
    A public PR describes code changes, not internal work tracking. Unlike
    lint-release-notes.ps1, this linter allows technical explanations.
    Supply exact private identifiers from the local flow so opaque task IDs
    are rejected even when they have no recognizable prefix.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$Body,
    [string[]]$PrivateIdentifiers = @(),
    [switch]$FailOnFindings
)
$ErrorActionPreference = 'Stop'
$findings = [System.Collections.Generic.List[object]]::new()
function Add-Finding {
    param([string]$Rule, [string]$Location, [string]$Detail)
    $findings.Add([pscustomobject]@{ rule = $Rule; location = $Location; detail = $Detail })
}
$titleText = $Title.Trim()
if (-not $titleText) { Add-Finding 'title' 'title' 'Title is empty.' }
if ($titleText.Length -gt 80) { Add-Finding 'title' 'title' 'Keep the title at or below 80 characters.' }
if ($titleText -match '(?i)^\s*(?:\[(?:WIP|Draft|Bootstrap|Story|Bug|Task|Chore|Fix)[^\]]*\]\s*)+|^\s*(?:feat|fix|bug|bugfix|story|task|chore|wip|draft|bootstrap|sdlc)\s*(?:\([^)]+\))?\s*:') {
    Add-Finding 'internal-label' 'title' 'Remove internal workflow or type prefixes.'
}

# Public identifiers are forbidden even when technically valid Markdown.
$patterns = @(
    @{ Name = 'task-url'; Regex = '(?i)(?:https?://)?(?:app\.)?clickup\.com/\S*' },
    @{ Name = 'tracking-id'; Regex = '(?i)\b(?:US|BUG|MP|SUB|TASK|STORY|TICKET|AC|TC)-\d+[a-z0-9-]*\b' },
    @{ Name = 'issue-number'; Regex = '(?<!\w)#\d+\b' },
    @{ Name = 'branch'; Regex = '(?i)\b(?:feature|fix|bugfix|hotfix|chore|release)/[\w./-]+' },
    @{ Name = 'flow-id'; Regex = '\S+::\S+' },
    @{ Name = 'commit-sha'; Regex = '(?i)\b[0-9a-f]{12,40}\b' },
    @{ Name = 'internal-process'; Regex = '(?i)\b(?:acceptance\s+criteria|definition\s+of\s+done|clickup|sdlc|flow\s+id|story\s+(?:id|url)|task\s+(?:id|url)|bug\s+id|review\s+round|fix\s+cycle|handoff|bootstrap)\b' },
    @{ Name = 'hidden-markup'; Regex = '<!--|-->' },
    # Automated agent/provider attribution (runtime footers such as "Generated with Claude Code", co-author trailers,
    # the robot emoji) is orchestration metadata, not a description of the change.
    @{ Name = 'agent-attribution'; Regex = '(?i)\b(?:generated|created|written|authored)\s+(?:with|by|using)\s+\[?\s*(?:claude|anthropic|github\s+copilot|copilot|codex|chatgpt|openai|gpt-?\d|cursor|gemini|devin|an?\s+(?:ai|llm|agent)\b)|\bco-authored-by\s*:|claude\.com/claude-code|🤖' }
)
$bodyText = $Body.Trim()
if (-not $bodyText) { Add-Finding 'body' 'body' 'Description is empty.' }
foreach ($area in @(@{ Location = 'title'; Value = $titleText }, @{ Location = 'body'; Value = $bodyText })) {
    foreach ($item in $patterns) {
        if ([regex]::IsMatch($area.Value, $item.Regex)) {
            Add-Finding $item.Name $area.Location 'Remove private tracking details or machine metadata.'
        }
    }
    foreach ($privateId in @($PrivateIdentifiers)) {
        if (-not [string]::IsNullOrWhiteSpace($privateId) -and
            $area.Value.IndexOf($privateId, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Add-Finding 'private-identifier' $area.Location 'Remove the explicitly supplied private identifier.'
        }
    }
}
$lines = @($Body -split "\r?\n")
$allowedCategories = @('Fixed','Added','Improved','Updated','Removed','Notes')
$categories = [System.Collections.Generic.List[string]]::new()
$current = ''
$bulletCount = 0
$categoryBullets = @{}
for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i].Trim()
    if ($line -match '^###\s+(.+)$') {
        $current = $Matches[1].Trim()
        if ($current -cnotin $allowedCategories) {
            Add-Finding 'category' "body:line $($i+1)" 'Only public change categories are allowed.'
        }
        if ($categories.Contains($current)) {
            Add-Finding 'category' "body:line $($i+1)" 'Duplicate change category.'
        }
        $categories.Add($current)
        $categoryBullets[$current] = 0
    }
    elseif ($line -match '^#{1,2}\s+(.+)$') {
        if ($Matches[1].Trim() -ne 'Changes') {
            Add-Finding 'section' "body:line $($i+1)" 'Use an optional Changes heading and public change categories only.'
        }
    }
    elseif ($line -match '^[-*]\s+\S') {
        $bulletCount++
        if (-not $current) {
            Add-Finding 'structure' "body:line $($i+1)" 'Put every change bullet under a category.'
        }
        else { $categoryBullets[$current]++ }
    }
}
if ($categories.Count -eq 0) { Add-Finding 'structure' 'body' 'Use ### Fixed / Added / Improved / Updated / Removed sections.' }
if ($bulletCount -eq 0) { Add-Finding 'structure' 'body' 'Describe at least one actual change in a bullet.' }
if ($bulletCount -gt 12) { Add-Finding 'structure' 'body' 'Condense the description to at most 12 bullets.' }
foreach ($category in $categories) {
    if ($categoryBullets[$category] -eq 0) { Add-Finding 'structure' 'body' 'Remove empty categories.' }
}
[pscustomobject]@{
    status = if ($findings.Count) { 'FINDINGS' } else { 'CLEAN' }
    findingCount = $findings.Count
    titleLength = $titleText.Length
    bulletCount = $bulletCount
    categories = @($categories.ToArray())
    findings = @($findings)
} | ConvertTo-Json -Depth 5
if ($FailOnFindings -and $findings.Count) { exit 1 }
exit 0
