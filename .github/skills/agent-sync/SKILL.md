---
name: agent-sync
description: "Mirror-sync manifest-declared CopilotTools agent, skill, script and runtime assets into the current client branch, with safe stale-file deletion, exact gitignore policy and verification."
argument-hint: "what should be synced from CopilotTools and to which target paths"
---

# Agent Sync

## Summary

Use the deterministic `.github/scripts/sync-agent-assets.ps1` to reconcile
client-facing shared/platform assets from
`.github/copilottools/distribution.json` and runtime-owned assets from
`.github/copilottools/runtimes/*.json`. Shared orchestration must not
special-case runtime IDs or duplicate native runtime paths. Source-only
ReviewBot service assets are excluded; generic external PR review tooling
in distribution scope is not.

This workflow installs the SDLC/session machinery; it must not invoke it.
It is a **bootstrap-only** agent for a fresh clone, unprovisioned worktree,
or cleanup that removed operational tooling. Once scripts are available,
Developer Flow and Release Flow must run `refresh-agent-assets.ps1` directly;
that invokes `sync-agent-assets.ps1` for stale assets, repairable breakage,
hooks and managed `.gitignore`, without a sync subagent.

## Ownership and client Git-tracking policy

CopilotTools owns the source and tests for all shared agent infrastructure.
A client repository tracks the **pre-sync bootstrap** and explicitly declared product-owned skills and native entrypoints. The bootstrap includes the `agent-sync`
skill and platform launchers, the sync script and its dot-sourced helpers,
and native Git hooks/branch guards. Never commit copied infrastructure tests.

Operational SDLC skills, agents, scripts and runtime manifests are copied to
the local client worktree but individually **gitignored**; existing runtime
entrypoints expect those local paths. Changing to an external runtime cache
requires a separate coordinated migration.

Repository-owned skills and entrypoints are declared in the tracked
`.github/repository-assets.json` (`schemaVersion: 1`, `paths`: exact
repo-relative file names). Every declared file must be present and Git-tracked.
The declaration cannot cover scripts, hooks, global settings or runtime registries.
A path still present in the canonical source requires a temporary, source-owned
`transferableAssets` grant for that exact repository and path in the distribution
manifest. While a canonical copy still overlaps, the trusted caller supplies the independently
verified `-ExpectedRepository` on the first preview and full apply. A successful
full apply records the binding in this clone’s Git metadata, not in product
files. Linked worktrees and refresh reuse it; a missing or foreign binding
stops before writes. A consumer cannot
unilaterally override a shared asset. Agent Sync excludes admitted files from
copy, deletion, managed ignores, index cleanup and source-byte verification.
The ownership manifest invalidates the freshness lock when changed. Run a
compatible bootstrap before checking out or syncing an ownership-transfer PR;
merge and distribute the consumer-owned assets before retiring the shared copies.
Remove the temporary transfer entries with the shared assets. Scope requests
containing only consumer-owned files are not managed sync requests. Retired, non-overlapping assets do not themselves require an identity binding; any independent product-profile identity requirements still apply.

CopilotTools test assets are **source-only, not copied at all**:
`.github/scripts/test-*`, `.github/scripts/run-all-tests.ps1`, and
`.github/tests/`. Client-owned application tests are independent and must
not be removed merely because they are named `test`.

Agent Sync owns the exact `.gitignore` projections: the synced-assets block
covers all non-bootstrap files from the effective source/runtime manifest,
with obsolete entries pruned; the transient block contains unique per-machine
state patterns. Preserve client-specific ignore rules outside these blocks.
What a sync may change in `.gitignore` and the index, and nothing more:
- the lines between its own paired markers, rewritten where the block already is (appended when absent), keeping the
  file's line ending; a scoped sync replaces only the entries inside its scope;
- `git rm --cached` on synced, ignored files that are still tracked (listed as `indexRemovals`, also by `-DryRun`);
  the files stay on disk, and the staged removal is left for the owner to commit. Merged JSON and config files and
  root markdown are never untracked.
It refuses before writing anything when a marker is unpaired, nested or overlapping, a blocked broad pattern is
present, or a file it would untrack has staged changes or edits that differ from the source.
Never broad-ignore agent directories or native branch protection. A formerly
tracked infrastructure test needs an explicit client commit to remove it
from the Git index: an ignore rule alone cannot untrack an indexed file.
For excluded legacy test files already outside the managed ignore block, the
sync script may clean them only when their bytes match the canonical source.
Locally edited, unproven files remain untouched and require owner review.

Canonical standalone guard regressions can be run from CopilotTools with:
`sh .github/tests/test-pre-push-dev-archive-guard.sh` and
`pwsh -NoProfile -File .github/tests/test-protect-agent-git-command-decisions.ps1`.


## When to use

- First provision a fresh clone/worktree without operational tools.
- Re-provision after cleanup removed the scripts/helpers needed for normal
  orchestrator refresh.
- Verify artifact-mode onboarding during initial provisioning.

For an already provisioned client, Developer Flow and Release Flow perform
deterministic refresh, repair and managed ignore reconciliation themselves.

## Expected input

Target repository and current worktree, requested scope or default manifest
scope, explicit exclusions, and any **explicit** permission to modify protected
root Markdown. Otherwise leave protected root Markdown unchanged.

## Blocking gates

- **Session exemption:** Never call `init-session.ps1`, usage/reset tracking,
  `check-tracking-preflight.ps1`, recovery cron, leases or
  `.sdlc/status.json` checkpoints. Existing flows, stale recovery state or
  lease holders cannot block a sync. An interruption is recovered by rerunning
  the sync. See [agents-core-rules](../shared/agents-core-rules.md).
- **Current branch only:** Inspect target branch and worktree. Never create,
  switch, check out or reset a branch; never commit or push target changes,
  and stage nothing by hand (the sync script itself stages only the removal of
  synced files that are now ignored). This holds even if sync fails.
- **Source attestation:** Resolve configured `SourceRepo`/`SourceRef` to an
  exact CopilotTools Git source commit before touching files. Without a
  verifiable revision and source content, stop.
- **Root protection:** `AGENTS.md`, `README.md`, `AGENTS.local.md` and
  `README.local.md` require explicit permission **and** `-AllowRootMdSync`.
  That includes writing the marked universal governance section to AGENTS.
  Without both, plain sync must leave those files untouched.
- **Installer survival:** Never delete `agent-sync` or `sync-agent-assets`
  files or sync the source-only `.agenttools-source` marker. Never broad-ignore
  agents, skills, scripts, hooks or protected branch guards.
- **Script and tool discipline:** Prefer direct foreground `pwsh 7+`
  with `run_in_terminal`, falling back to `runCommands`. Do not use VS Code
  task launchers or delegate sync to a subagent. Do not claim a terminal is
  unavailable without real failed terminal-capable attempts; an error from
  a working sync script must be reported, not bypassed. If both direct tools
  are genuinely unavailable, load
  [manual-fallback.md](references/manual-fallback.md) and use authenticated
  GitHub connector/API tooling only, no standalone Git commands.
- **No hidden failure:** A mismatch, unsafe deletion, incomplete hooks,
  misconfigured ignore list or a failing ClickUp setup check must be
  reported; do not report completion before verification.

## Workflow

1. **Resolve authoritative scope.** Read target `AGENTS.md`, any explicitly
   declared cross-repository sync convention, and the current worktree
   state. Read agent registry **only if** required to classify a changed
   agent/skill or resolve an affected mapping; no cold full registry read.
   Identify the configured source ref and resolve its latest commit SHA.
2. **Run deterministic preview:** use a direct foreground tool to run
   `pwsh -NoProfile -File .github/scripts/sync-agent-assets.ps1 -DryRun`.
   Inspect source SHA and add/update/delete categories from its JSON.
   Where tool availability is established, use the same script without
   `-DryRun` for apply. Add `-AllowRootMdSync` only with express approval.
   If the consumer declares `product_profile`, pass the independently
   authorized `-ExpectedRepository owner/name` to **both** commands. Never
   take this identity from the profile or a mutable checkout remote. Missing
   or mismatched identity and malformed profiles stop the sync before writes.
   The profile value remains client-owned and its raw JSON is preserved when
   the config is strict JSON; the surrounding config may still receive
   synchronized defaults. Consumers without a profile keep the existing
   behavior. Client JSON may hold comments and trailing commas: they are read,
   but a file the sync has to rewrite loses them, and the profile is then
   written with the same values as compact JSON. An unreadable config stops
   the sync naming the file, line and position, never a value of the file. A config whose root is
   not one JSON object (an array, a scalar, null) stops the sync naming the
   file and saying so.
   A trusted caller may pass the same explicit identity to
   `refresh-agent-assets.ps1`; its child refresh and bounded repair carry
   that argument, never deriving it from the sync result.
3. **Reconcile safely:** Script-owned asset enumeration, runtime manifests,
   source SHA verification, safe stale deletion, config merges, managed
   ignore generation and post-sync adapters remain authoritative. Never
   replace them with ad hoc LLM file-by-file editing when the script works.
   The managed ignore block must cover all in-scope synced files, not just
   changed files, while leaving `agent-sync`, sync scripts, Git hooks and
   protected branch guards trackable. Runtime transient paths are declared
   by manifests. Do not copy the source-only marker.
4. **Verify the result:** Verify source-only test scripts and runners are
   absent from the client copy; managed ignored paths match the effective
   source/runtime inventory minus bootstrap, and transient patterns are unique.
   Compare against the resolved source revision,
   including unchanged assets, stale-file deletion, `.gitignore` entries,
   runtime post-sync checks, trusted hook installation outside the worktree
   and configured Git hooks path. Report prohibited prompt/handoff artifacts
   and nested `.sdlc/status.json` paths; do not silently remove user files.
   A sync result with unmatched files or unexpected untracked synced paths
   is not complete.
5. **Check artifact mode:** Run read-only
   `pwsh -NoProfile -File .github/scripts/setup-clickup.ps1` once after sync.
   A valid ClickUp config must have REST fallback, correct statuses,
   ignores, and QA List probes when configured or changed. A missing
   ClickUp config is supported `artifactMode: local`, **not** an error.
   Run `-Probe` when config changed or QA lists are unverified. Read the
   detailed [ClickUp setup playbook](references/clickup-setup.md) **only**
   when a check needs remediation, the user requests onboarding, or
   consent/credentials or list recovery need user actions. Never request,
   handle, expose or invent a token, ClickUp ID or status.
6. **Report verified outcome.** Follow the [output contract](#output-format).

For the first ownership-transfer sync in a new clone, add
`-ExpectedRepository <independently verified owner/repo>` to both dry-run and
apply. Dry-run never saves it. Never take it from the consumer manifest or
its remote URL. Never run an older installed bootstrap against ownership
declarations before the compatible bound installation.

## Output format

Use the structured JSON result as the source
for counts and runtime categories. Include source repo/commit SHA, current
target branch, manifest-driven scope, add/update/delete counts and paths,
stale-file reconciliation, removed dead hooks, governance marker action
(null without `-AllowRootMdSync`), ignore and runtime verification,
trusted hooks configuration, source marker absence, untracked file state,
forbidden artifacts, nested statuses, and blockers. Report
`artifactMode`, setup status and non-OK ClickUp checks with remediation;
clearly state any user action still required. A fallback must identify
every verification it could not perform.

## Constraints or rules

- Never weaken branch protection, session exemption, scope boundaries,
  private config handling, safe deletion or post-sync verification.
- Never add broad ignore patterns such as `/.github/scripts/**`,
  `/.github/skills/**` or `/.github/agents/**`.
- Never create handoff/prompt Markdown artifacts, and do not bypass a failed
  deterministic sync by committing, switching branch or inventing a workaround.
- Keep client-specific README/AGENTS text outside approved governance markers.
- ClickUp setup is owned by Agent Sync. Never fabricate a working ClickUp
  result while any mandatory setup check is FAIL; never write config/token
  without explicit consent. Credential creation and OAuth belong to the user.
- Use only observed runtime metadata in reports; never invent a check result.

## References and related skills

- [Manual fallback — load only if direct terminal tools are unavailable](references/manual-fallback.md)
- [ClickUp setup — load only for onboarding/remediation](references/clickup-setup.md)
- [Runtime distribution manifest](../../copilottools/distribution.json)
- [Shared operational rules](../shared/operational-rules.md)
