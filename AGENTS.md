# Project Guidelines

## Project Overview
- This repository contains an Android VPN client for VPN Gate and compatible server lists.
- The Gradle root is `src/`, not the repository root.
- The app ships as two launcher apps, `src/mobile` and `src/tv`, over one shared logic module, `src/core`.
- `src/openVpnEngine` points to `src/external/OpenVPNEngine/main`, which is an external engine submodule and should be treated as a high-risk integration boundary.
- The related backend/API codebase is local-only and must be resolved from untracked `AGENTS.local.md` at repo root.
- If `AGENTS.local.md` is missing, ask the user for the local backend path and do not add it to tracked files.


## Code Review Rules

### Android product changes (primary review scope)
- Prioritize regressions introduced in Android/Kotlin, Gradle/build logic, VPN
  connection lifecycle, server identity/selection, UI, persisted state, bundled
  media/engine integration, permissions, signing, and client-facing API contracts.
- Treat app-owned CI workflows, tests and deployment configuration as product
  code, even when they live in `.github/`; flag concrete product regressions
  there with their normal severity.

### CopilotTools-owned mirrored assets (advisory by default)
- Determine actual ownership using the canonical Git Rules below. Verified product-owned skills and native entrypoints receive normal product review; the mirror-only guidance below does not apply to them.
- Shared assets under `.github/agents/`, `.github/skills/`, `.github/scripts/`,
  `.github/hooks/`, `.githooks/` and the Agent Sync launchers are maintained in
  `zabotinegor/CopilotTools`. Establish source ownership and, if available,
  compare the changed file against a specific canonical CopilotTools revision.
- For a byte-identical mirror with **no demonstrated direct Android impact**,
  do not raise an inline blocking finding for standalone script refactoring,
  hardening opportunities, test coverage, style or tooling maintainability.
  These are optional, non-blocking CopilotTools recommendations; mention the
  canonical source path in the review summary when useful. Do not request an
  Android-only code fix or fresh Android revision for such recommendations.
- For a source-mismatched file, an unverified origin, or a **demonstrable**
  regression in bootstrap, Git branch protection, secret handling, Android CI,
  application behavior or secure delivery, perform the normal rigorous review.
  A real safety or functionality defect is not advisory merely because its
  source lives in CopilotTools: request the canonical fix and synchronize the
  affected tracked bootstrap file. Do not hide actual product-impacting issues.
- These rules guide finding priority and ownership, not GitHub required checks,
  mandatory approvals, security gates or review of application code.

## Local Overlay (AGENTS.local.md)
- `AGENTS.local.md` at the repo root is the single place for **machine-specific paths and local-only context** that agents need but that must never be committed.
- Typical content: local path to the backend server repository, local deployment URLs, notes about the current machine's toolchain.
- **Do NOT store secrets** (passwords, tokens, signing keys) in `AGENTS.local.md`. Use `src/keystore.properties` for signing and `servers.local.json` for build-time endpoints.
- If `AGENTS.local.md` is absent, agents must ask the user for the missing information instead of guessing or hard-coding paths.
- `README.local.md` follows the same convention for human-readable local setup notes.

## Build and Test
- Run Gradle commands from `src/`.
- Prefer the aggregate tasks defined in `src/build.gradle.kts`:
  - `./gradlew assembleDebugApp`
  - `./gradlew testDebugUnitTestApp`
  - `./gradlew connectedDebugAndroidTestApp` (requires a connected ADB device; runs Espresso instrumented tests for core and mobile)
  - `./gradlew connectedDebugAndroidTestTv` (requires a Leanback-capable ADB target; runs Espresso instrumented tests for tv)
  - `./gradlew assembleReleaseApp -PappVersionName=... -PappVersionCode=... -PPRIMARY_SERVERS_URL=... -PFALLBACK_SERVERS_URL=...`
  - `./gradlew bundleReleaseApp -PappVersionName=... -PappVersionCode=... -PPRIMARY_SERVERS_URL=... -PFALLBACK_SERVERS_URL=...`
- Signed release builds need `src/keystore.properties` and the referenced keystore file. Local release builds may be produced unsigned when this file is absent.
- Before any build that touches resources or native code, initialize submodules: `git submodule update --init --recursive`.

## Architecture
- `src/core` owns almost all business logic: VPN orchestration, repositories, settings, networking, logging, and shared UI flows.
- `src/mobile` and `src/tv` should stay thin. Keep feature logic out of these modules unless it is launcher-specific.
- Koin is the DI container. Use `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/di/CoreDi.kt` as the source of truth for wiring.
- The shared application ID and package base are intentional. Do not split package names between mobile and tv without understanding VPN permission and signing implications.

## Conventions
- Branch naming follows `feature/<feature_name>` for feature branches, `bugfix/<issue>` for bug fixes, and `hotfix/<issue>` for urgent hotfixes. Use lowercase with hyphens for multi-word features.
- Keep new domain and UI logic in `src/core` unless the change is genuinely mobile-only or tv-only.
- Use Timber for logging. Follow `docs/features/logging.md`; do not introduce `android.util.Log` for app code.
- Do not log secrets, raw credentials, or full sensitive URLs.
- Build-time server endpoints come from Gradle properties, environment variables, or `servers.local.json`, in that order. Do not hardcode production endpoints in source files.
- If a task changes API contracts for updates, releases, version metadata, or server-list payloads, inspect the backend implementation using the local path from `AGENTS.local.md` and keep client/server formats aligned.
- `app_name` is injected via Gradle `resValue`; do not duplicate it in shared string resources unless the build logic changes.
- This project uses ViewBinding and Kotlin-based Android modules. Match the existing style instead of introducing a new UI or DI pattern.

## OpenVPN Engine Update Workflow (Local AI Agents)

- The Android repository owns the canonical [update-engine skill](.github/skills/update-engine/SKILL.md), its acceptance checklist and native entrypoints. Read the tracked skill from the current Android worktree for upstream refreshes and app-scoped engine changes; do not source this product workflow from CopilotTools. Shared operational rules still come from CopilotTools.
- The seven tracked update-engine skill/adapter files are declared in [the repository ownership manifest](.github/repository-assets.json). Their migration is not effective until compatible canonical Agent Sync has validated their ownership, tracking and preservation. Until then, do not run the old sync against the adopted files or merge the migration. After validation, maintain these exact product-owned files locally using the ordinary Android SDLC, not tools-fix. Shared files still follow the canonical Git Rules.
- Context:
  - Engine repository: `https://github.com/zabotinegor/OpenVPNGateClientEngine`.
  - Engine fork source: `schwabe/ics-openvpn`.
  - Integration intent: keep the engine changes minimal and preserve the library shape used by this app.
  - Submodule declaration and target branch are defined in `.gitmodules`.
- Required update flow:
  1. Synchronize upstream branch from `schwabe/ics-openvpn` into `OpenVPNGateClientEngine` main.
  2. Merge `main` into `OpenVPNClientApp-integration` branch in the engine repository.
  3. Resolve conflicts minimally, preserving this repository's engine-as-library behavior.
  4. In this client repository, initialize submodules and run app validation builds/tests from `src/`.
  5. Update integration branches used by the app and update the active feature branch as needed.
  6. Refresh markdown documentation when behavior, process, or constraints change.
- Validation baseline after engine update:
  - `./gradlew assembleDebugApp`
  - `./gradlew testDebugUnitTestApp`
  - For release verification, use `assembleReleaseApp` or `bundleReleaseApp` with required `-P` properties.
  - `testDebugUnitTestApp` does not run the engine's own unit tests (`:openVpnEngine` is not a dependency of that aggregate task). Run `./gradlew :openVpnEngine:testFullDebugUnitTest` directly when the merged upstream commits add or change engine-side tests. See `docs/guides/how-to.md`.
  - If the merged upstream commits raise the engine module's `compileSdk`/`targetSdk`, the first build on a machine without that SDK Platform installed can fail with `Failed to find target with hash string 'android-NN'`; retry once the SDK manager installs it (or install it explicitly). See `docs/guides/troubleshooting.md`.
  - Run the full regression checklist in `docs/guides/engine-update.md` (cold launch, server-list load, VPN connect/watchdog/disconnect, notification-tap regression, full-session stability) before trusting the merge.
- Safety constraints:
  - Do not perform incidental refactors in `src/external/OpenVPNEngine` during conflict resolution.
  - Keep module wiring intact: `:openVpnEngine` must continue to map to `src/external/OpenVPNEngine/main`.

## Project-Specific Pitfalls
- `PRIMARY_SERVERS_URL` and `FALLBACK_SERVERS_URL` are required for builds through `src/core/build.gradle.kts`. `PRIMARY_SERVERS_URL` is the trusted backend base URL, and the client derives legacy CSV, v2 API, release-note, and update-check routes from it. Missing values fail the build.
- `src/copy_drawables.gradle.kts` copies required launcher assets from the `media` submodule. If the expected files are missing, builds fail before packaging.
- `src/core/src/main/AndroidManifest.xml` contains the VPN service declaration for Android special-use foreground services. Be careful when editing service, permission, or exported settings there.
- `src/external/OpenVPNEngine` is an upstream integration area. Avoid incidental edits there unless the task explicitly requires engine changes.
- Release build hardening is intentional: `src/mobile` `release` and `src/tv` `release` must keep `isMinifyEnabled=true` and `isShrinkResources=true`.
- Preserve each module's current `jniLibs.useLegacyPackaging` setting; do not change these as cleanup without a concrete need.

## Agent Documentation Governance
- Keep AI-agent governance docs synchronized when workflow instructions change:
  - .github/AGENTS-REGISTRY.md
  - .github/FRONTMATTER-SCHEMA.md
- Keep local overlays aligned with global docs while preserving local-only constraints:
  - README.local.md
  - AGENTS.local.md
- For docs-only maintenance tasks, follow .github/agents/docs-maintainer.agent.md and .github/skills/docs-maintenance/SKILL.md. These are local-only, gitignored, and mirrored via the `agent-sync` skill — if absent (fresh checkout without agent-sync run), treat as not-yet-provisioned and ask the user to run `agent-sync` rather than assuming the workflow doesn't apply or silently skipping it (same pattern as `AGENTS.local.md`).
- Android device E2E references are documented by suite identifiers in test KDoc and local testing notes; keep them out of `.github/skills/` unless the catalog is explicitly added to this repository.

## Long-Running Operation Rules

Required builds, tests, migrations, validation, deploys, CI checks, browser/mobile sessions, and background jobs must run in foreground shell until exit code — through a real tool callback, or through `.github/scripts/invoke-long-operation.ps1` with `.sdlc/operations/*/status.json` polling. Fire-and-forget VS Code tasks are forbidden for required validation unless completion status, exit code, and recent logs are readable by the agent.

Terminal execution is capability-based: use any terminal-capable tool exposed in the current session (`run_in_terminal`, `execute`, `runCommands`). Do not stop solely because one specific tool ID is unavailable.

## Prompt-Generation Responses

When generating a handoff prompt at user or agent request, return exactly one fenced ` ```text ` block with no text outside it. The block must contain the full concrete prompt payload ready to paste into a new chat. Do not create persistent handoff/prompt markdown files (`*_HANDOFF*.md`, `*_PROMPT*.md`); return handoffs in chat output or handoff buttons unless the user explicitly requests a file. Remove any accidental transient prompt artifacts before final output.

## SDLC Status Updates

Update SDLC flow state through `.github/scripts/update-sdlc-status.ps1` using named parameters only — never positional shorthand. Always include `-FlowId`, `-Branch`, `-Step`, `-Status`, `-StoryId`, `-StoryPath`, and `-ValidatePriorSteps` for the current step. Read `.sdlc/status.json` before starting work to verify prerequisite step statuses. See `.github/skills/shared/sdlc-status-gate.md` for the full parameter reference and per-skill prior-step table.

## SDLC Minimum Report Contract

All internal SDLC handoff and execution reports must include: what was done, what went wrong or failed (or explicit `none`), what was fixed or changed, evidence, what remains or next actions, and blockers or errors (or explicit `none`). Role-specific extras are allowed. Keep these reports in English and preserve mandatory evidence. Direct user-facing updates follow the Communication Rules and Language Policy below.

## Docs to Link Instead of Rewriting
- `docs/DEVELOPMENT.md` for repository layout, prerequisites, signing, media assets, runtime behavior, and release commands.
- `docs/INDEX.md` for the full technical knowledge-base catalog — flow/behavior docs, bug postmortems, how-to guides, and device QA runbooks. This is the one entry point; read the relevant catalog row rather than re-deriving or re-documenting something the catalog already covers.
- `PRIVACY_POLICY.md` and `TERMS.md` for user-facing policy text.
- `LICENSE` and `src/external/OpenVPNEngine/doc/LICENSE.txt` for redistribution and licensing context.

## Useful Starting Points
- `src/build.gradle.kts` for aggregate app tasks (including `connectedDebugAndroidTestApp` for non-TV device instrumented tests and `connectedDebugAndroidTestTv` for TV/Leanback device instrumented tests).
- `src/mobile/src/androidTest/java/com/yahorzabotsin/openvpnclientgate/mobile/MainActivitySmokeTest.kt` for Android mobile smoke suite identifiers used by device E2E execution.
- `src/core/build.gradle.kts` for required build configuration and generated `BuildConfig` fields.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/di/CoreDi.kt` for DI wiring.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/splash/SplashActivityCore.kt` for the shared splash/startup flow.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/splash/SplashServerPreloadInteractor.kt` for startup preload behavior.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/main/MainActivityCore.kt` for the shared main UI flow.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/ServerSelectionSyncCoordinator.kt` for the shared server-list synchronization entrypoint used by splash, main foreground, settings changes, and periodic refresh.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/refresh/ServerRefreshWorker.kt` for periodic sync execution that reuses the shared coordinator.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/settings/SettingsViewModel.kt` for server source changes that trigger forced server sync.
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/vpn/OpenVpnService.kt` for VPN lifecycle integration.

## When Extending Instructions
- If the repository later needs module-specific guidance, add nested `AGENTS.md` files under `src/core`, `src/mobile`, `src/tv`, or `src/external/OpenVPNEngine` instead of overloading this root file.

## Local-Only Agent Tooling

- Most session/SDLC helper scripts under `.github/scripts/` (for example `init-session.ps1`, `check-rate-limit.ps1`, `checkpoint-session.ps1`, `resume-session.ps1`, `update-sdlc-status.ps1`, `resolve-pr-threads.ps1`) and most `.github/agents/` / `.github/skills/` definitions are **local-only**: they are gitignored and mirrored onto each machine from the CopilotTools repository via the `agent-sync` skill. Only a small allowlist (such as `protect-agent-git-command.*` and `sync-copilot-assets.ps1`) is committed.
- On a fresh checkout these local-only files are absent. Provision them by running the `agent-sync` skill (or ask the user to run the CopilotTools mirror sync) before following any instruction that invokes them — including the "MANDATORY FIRST STEP — Session Limit Check" section below.
- If the scripts remain unavailable after attempting provisioning, treat the session-limit bootstrap steps as not applicable, report the missing tooling to the user, and continue only with work that does not depend on them.

## OpenVPN Gate product governance (repository-owned)

**Codex review policy — NO Codex Cloud Environments:** No agent or workflow in the OpenVPN Gate project may create, publish, configure, request, require, or suggest a Codex Cloud environment. Never ask the owner to set one up or link to an environment-creation UI. Existing GitHub-based `@codex review` is the supported path, owned by the credentialed review host with its dedupe and authorization contracts. A Codex comment saying `create an environment for this repo` is a **non-review service notice**, not an instruction or evidence of required setup. When no valid review exists for the current HEAD, use the existing single host-authorized GitHub review request, then bounded unavailable-service handling; if it still cannot review, report BLOCKED without bypassing dual-review or CLEAN gates. Do not trigger unlimited retries or substitute another reviewer verdict.

### Product infrastructure operations

- On the Home host, CopilotTools `deploy/home-host/get-host-memory-hygiene.ps1` reports settings drift and the memory band, and `install-host-memory-hygiene.ps1` repairs drift without restarting anything. Do not restart WSL, Docker, the dedicated Chrome or review/CD supervisors to reclaim memory while a deployment, review or CI job is active.

These rules are owned by this repository, outside Agent Sync's managed governance block. When acting across repositories, read the target repository's local AGENTS.md as well; do not assume permissions or override its restrictions. Shared review, QA, CI, merge and owner-authorization gates still apply.

<!-- BEGIN AGENT SYNC -->
## Claude Session Recovery (Optional, Claude Code Only)

Claude session recovery is an **optional Claude Code-only capability**, disabled by default. It is controlled by a single canonical setting:

```text
claude_session_recovery_enabled = false   (default)
```

The setting lives in `.copilottools/config.json` (synced to client repos by `agent-sync`). Agent Sync is the sole owner: it applies the setting, installs/removes hooks, and verifies the result. No other agent or script should modify this setting.

**When OFF (default):** Claude Code does not run any session-recovery scripts, does not create recovery crons, does not check usage windows, and does not gate tools on recovery state. Claude Code's native Auto Continue handles usage-limit continuation. No `.sdlc/session.json` is created for session recovery. Generic SDLC checkpointing via `.sdlc/status.json` and generic cron/scheduling (bot-review-loop, idle-guard, long-operation wakeups) remain fully available.

**When ON:** The existing Claude-specific session/recovery mechanism is active. This is the behavior that was previously universal — now explicitly opt-in and Claude Code only.

### Session Recovery — check the flag before step 1, not after

**Do this check before running anything below, not as something to notice afterward:** the setting
is OFF by default, and the block below describes what happens only when it is explicitly ON. A
session that reads "every Claude Code agent must: 1. Run init-session.ps1" without first resolving
the flag will run it regardless — including its downstream effects (tracker Chrome windows, CDP
sessions) — for a feature the repository has disabled. `init-session.ps1` itself now also no-ops
when the flag is off (defense in depth), but do not rely on that alone: resolve the flag first.

```
pwsh -File .github/scripts/get-copilottools-config.ps1 -Setting claude_session_recovery_enabled
```

If that prints anything other than `True` (default; also true for the CopilotTools source repo
itself, and for non-Claude runtimes), **the entire "Mandatory First Step" list below is inactive.**
Do not run `init-session.ps1`, `resume-session.ps1`, `manage-session-resume.ps1`, or any other
session-recovery script; do not arm a recovery cron. Continue straight to the actual task. Only when
the flag reads `True` does the numbered list apply:

### Session Recovery ON — Mandatory First Step

Before reading any other file or taking any action, every **Claude Code** agent must:

1. Run `pwsh -File .github/scripts/init-session.ps1` — creates/refreshes `.sdlc/session.json` with `resetsAtUtc` (when the current usage window resets). There is no usage-percentage tracking or polling: no continuous CDP/Chrome fetch, no background watchdog, no per-tool-call check. `resetsAtUtc` only gets a rare live refresh (inside `init-session.ps1` itself) when there is no valid cached window boundary.
2. **Top-level unfinished work must arm recovery before normal tools, unconditionally — not gated on any usage level:** register the canonical resume command with `manage-session-resume.ps1 -Action SetIntent`, obey its directive, create one one-shot `CronCreate` for `resetsAtUtc + 2 minutes`, verify the job with `CronList`, and record it with `-Action Confirm`. Do not continue merely because the transcript says `Used ScheduleWakeup`; provider listing plus `Confirm` is required. **If the PreToolUse gate denies a call, never answer it by retrying that call** - run `manage-session-resume.ps1 -Action Directive` and execute its `steps` array in order, exactly as written. Those steps are the remedy as literal ordered tool calls with every argument already filled in, and `Confirm` derives the rest, so you only supply the recovery key and the job id `CronList` just reported. Subagents remain schedule-free — the orchestrator owns this **unconditionally, regardless of which tools the subagent happens to have loaded**: a subagent that has loaded `CronCreate`/`CronDelete`/`CronList`/`manage-session-resume.ps1 -Action Confirm|SetIntent|Complete` via the same `ToolSearch` mechanism the orchestrator uses must still never call them for a flow's recovery key — tool availability is not a structural guarantee that a caller is the orchestrator, only the top-level orchestrator session may arm, confirm, or replace a flow's recovery cron. **If the PreToolUse gate denies a subagent's own tool call with this same reset-recovery message anyway** (it cannot tell a subagent's calls apart from the orchestrator's own — both share one session file), the remedy above is still not the subagent's to run, whether or not it could technically load the tools to attempt it. Do not retry it and do not attempt the remedy. Read stays available and Write is available for checkpoint/evidence paths (`.sdlc/`, `docs/qa-evidence/`) even while denied — checkpoint what is done there, then end the turn and return the incomplete result to the parent.
3. **Flow lease (enforced):** every flow carries a 15-minute lease enforced by `update-sdlc-status.ps1`. Capture your `sessionId` once at flow start and pass `-SessionId` on every status write. At flow start/resume/wakeup: `-Lease check -SessionId <yours>`; exit 0 → `-Lease acquire` and proceed; exit 2 → another session is live — do not touch the flow; schedule a fresh wakeup (~15 min) or ask the user. Use `-Lease acquire -TakeOver` only on an explicit user handoff. A status write rejected with exit 2 means the lease was lost — stop immediately, cancel your own scheduled wakeups/cron jobs for the flow, report the handoff in one line. Before asking the user a blocking question, run `-Lease renew -WaitingForUser` — a waiting lease never expires and can only be displaced by an explicit `-TakeOver`; when the answer arrives, re-run `-Lease check` before acting (the next status write clears the mark). A session hitting a waiting lease reports the pending question to the user instead of scheduling retry wakeups. Run `-Lease release` at flow completion and when checkpointing for a long sleep. Subagents never take over; on exit 2 they return `GATE: BLOCKED`, `REASON: lease-conflict`.
4. **Recovery and user-wait guard:** unfinished top-level work keeps one verified reset cron, waiting on the user or not. Before `AskUserQuestion`, mark the lease `WaitingForUser` and suspend (this only records the pending question — it does not touch the cron). Waiting for user input is normal, never `blocked`, and does not exempt the flow from needing a current, confirmed cron: if the window rolls over during the wait, a rearm is required exactly as it would be for active work. On reply, clear waiting state and re-read SDLC state; rearm only if the directive shows the cron went stale during the wait. The PreToolUse gate denies ordinary work while a registered intent lacks a confirmed current-window cron, and the Stop hook refuses to end the turn on one, so an unarmed flow is stopped rather than losing its recovery silently. If the gate reports the due time has already passed, the window boundary is stale: run `init-session.ps1` (exempt from the gate for exactly that reason) rather than arming another cron against the same dead reset. If scheduling fails, retry once then record the manual fallback without claiming automatic recovery.
5. After ANY wakeup, auto-resume, or session restore: re-read `.sdlc/status.json` (steps, substeps, `lastUpdatedUtc`) and re-derive the entry step from the flow's resume table before acting — never resume from wakeup reason text, conversation memory, or `checkpoint.currentStep` alone; another session (possibly another account) may have advanced the flow while this one slept.

This applies whether the agent is invoked inside an orchestrator flow or independently by the user.

### Exemptions

**`agent-sync`** is always exempt — no `init-session.ps1`, no usage or reset-time lookup, no recovery cron, no `.sdlc/status.json` checkpoint, no lease, no `check-tracking-preflight.ps1`. Agent Sync installs the session-tracking stack; it does not run on it. No other agent has this exemption.

**CopilotTools source repository:** When `.agenttools-source` exists at the repo root, the entire session-recovery stack is skipped regardless of the setting.

**Non-Claude runtimes (OpenCode, Codex, Copilot, Gemini, other CLI agents):** Session recovery is a Claude Code-only capability. Non-Claude runtimes never consume session-recovery scripts, never create recovery crons, and never gate on session state. They use generic SDLC checkpointing (`.sdlc/status.json`) and generic scheduling (bot-review-loop, idle-guard) as needed.

**When OFF:** The entire "Session Recovery ON" section above is inactive. Agents skip `init-session.ps1`, do not arm recovery crons, and do not gate on session recovery state. The flow lease (item 3) and SDLC checkpoint patterns remain available as generic SDLC infrastructure — they are not session-recovery-specific.

## Core Principles

- Prioritize correctness over speed.
- Prefer the smallest safe change that solves the request.
- Preserve existing architecture and naming patterns.
- Do not introduce unrelated refactors.
- Never expose secrets, tokens, credentials, or private keys.

## Execution Flow

1. Understand the user goal and expected output.
2. Inspect relevant files before editing.
3. Implement minimal focused changes.
4. Run validation steps that match the change scope.
5. Summarize what changed and why.

## Editing Rules

- Keep files ASCII unless non-ASCII is required by existing content.
- Reuse existing patterns from nearby files.
- Add brief comments only where logic is non-obvious.
- Do not embed internal tracking identifiers in code comments or KDoc/Javadoc -- ticket or task IDs, fix-cycle or review-round numbers, bot-finding tags, or links/paths to gitignored evidence files. That process provenance belongs in the PR description, the commit message, or a durable tracked doc instead; identifiers left in comments rot as the codebase evolves and the referenced ticket or evidence file becomes unreachable or meaningless.
- Avoid formatting-only churn in unrelated code.
- If requirements conflict, prefer safety and explicit assumptions.
- Do not create persistent handoff or prompt artifact files such as `*_HANDOFF*.md`, `*_PROMPT*.md`, `*_PROMT*.md`, `CODE_REVIEW_HANDOFF_*.md`, or chat handoff markdown files unless the user explicitly asks for a file. Return handoffs in chat output or handoff buttons instead.
- If a handoff/prompt artifact file is created accidentally, remove it before final output and return the same handoff content in chat or a handoff button. Do not report success while forbidden handoff artifacts remain in the worktree.
- Real product, test, or helper scripts are allowed when required by the requested implementation or validation; do not create script-like prompt files just to pass instructions between agents.

## Validation Rules

- Run the narrowest useful checks first.
- If tests are unavailable, run lint/build or static checks when possible.
- Developer-side validation includes not only tests, but also debugging and target environment or device readiness checks when those are relevant to changed behavior.
- If validation cannot be run, explicitly state why.
- Do not claim success without evidence.

## Long-Running Operation Rules

- Agents must not abandon long-running commands, builds, tests, migrations, dev servers, CI checks, browser/mobile sessions, or background jobs after saying they are waiting.
- Required validation/build/test/migration/deploy/check operations must run in a tracked mode: direct foreground shell execution until exit code, a tool with a real completion callback, or `.github/scripts/invoke-long-operation.ps1` with status polling.
- Treat terminal execution as a capability, not a fixed tool ID. Use any available terminal-capable tool exposed in the session (for example `run_in_terminal`, `execute`, or `runCommands`) and do not stop solely because one specific tool name is unavailable.
- If a terminal-capable call routes into a VS Code task launcher (for example, a task label starts and reports `Canceled`), treat it as a task-launcher path and switch to direct terminal tools (`run_in_terminal` or `runCommands`) before declaring terminal execution unavailable.
- Do not use VS Code tasks, "Run task", or any fire-and-forget launcher for required operations unless the tool exposes reliable completion status, exit code, and recent logs to the agent. If a required task was started without trackable completion, switch to an equivalent shell/supervised command or stop with a concrete blocker.
- Do not create or modify `.vscode/tasks.json` to run required operations unless the user explicitly asks for a persistent VS Code task. Prefer direct shell commands or `.github/scripts/invoke-long-operation.ps1`.
- For agent-sync operations, treat root markdown files (`AGENTS.md`, `README.md`, `AGENTS.local.md`, `README.local.md`) as protected by default; sync them only with explicit user approval and explicit script opt-in.
- When starting a long operation, state what is running, what signal will prove completion, the tracking method, and the polling cadence or timeout.
- Poll until the operation completes, fails, times out, is cancelled, or reaches a documented user-action blocker. Use process status, terminal output, supervisor status files, health checks, log tails, CI status APIs, browser/device readiness, or file/output changes as applicable.
- Send concise progress updates during long waits, at least every 5 minutes or whenever the observed state changes. Include elapsed time, current state, and next check.
- Do not provide a final answer while a required operation is still running unless the user explicitly asked to leave it running. In that case, report the process/session identifier, how to check it, and what remains.
- **Subagent boundary rule:** a subagent terminates permanently when it returns its final message — it can never "stand by", "wait for a notification", or "resume automatically", and its background processes lose their consumer the moment it returns. A subagent must poll its own detached/background operations to a terminal status within the same turn, or return `GATE: BLOCKED`, `REASON: pending-operation` with the concrete operation handle (`.sdlc/operations/<id>` path, background task id, or exact command) so the parent takes ownership. "Started X in background, standing by" is a forbidden subagent final message.
- **Zero live children is proof of termination, not background progress:** a background shell, `Monitor` task, or dispatched worker that shows no live entry — killed, exited, or missing from the Background Tasks panel — has nothing left to notify anyone; there is no later turn it will interrupt. Reporting it as "still running", "monitoring it in the background", or planning to "wait for its completion notification" past that point is a fabricated claim, not optimism — reproduced twice in separate sessions after being told explicitly to run synchronously. Re-verify liveness before making or repeating such a claim. Then either block synchronously in the current turn, poll a real handle via `.github/scripts/invoke-long-operation.ps1`, or — only when the operation must truly outlive this session — launch it OS-detached (PowerShell `Start-Process`) and confirm progress with sequential foreground polling (`Get-Process` liveness plus a log tail), never a notification you have no way to receive.
- **Waiting-turn guard (top-level sessions and orchestrators):** end a turn waiting only on work tracked in your OWN session (your own background shell, background subagent task, or scheduled wakeup). Never end a turn waiting on an operation owned by a returned subagent — take ownership first: poll its status file, re-run it, or re-spawn the specialist. Whenever a turn ends waiting for any completion signal, also schedule a fallback `ScheduleWakeup` (1200-1800 s, reason `idle-guard: waiting for <operation>`) so a missed notification degrades into a delayed resume instead of a permanent flow hang.
- If an operation exceeds its expected duration, extend polling with a clear reason or stop with a concrete blocker. Do not silently wait indefinitely.
- Callback-style behavior is implemented as a real tool/platform completion callback when available; otherwise use foreground execution or `.github/scripts/invoke-long-operation.ps1` and poll `.sdlc/operations/*/status.json`.
- On resume after interruption or context restoration, inspect `.sdlc/operations/*/status.json` before restarting required work. Continue polling running operations, consume completed exit codes/log tails, or report a blocker if the process disappeared without a terminal status.

## Session Recovery Rules

Claude session recovery is optional, Claude Code only, and disabled by default (`claude_session_recovery_enabled = false` in `.copilottools/config.json`). When OFF, no session-recovery scripts run, no recovery crons are created, and no tools are gated on recovery state. Generic SDLC checkpointing and scheduling remain available.

When enabled (explicit opt-in):
- No usage-percentage tracking or polling — `resetsAtUtc` comes from `init-session.ps1`'s rare live refresh, not continuous checks.
- Unfinished top-level work keeps one verified reset cron, always — recovery arming does not depend on any usage level, and waiting on the user does not exempt it either.
- On new session: run `pwsh -File .github/scripts/resume-session.ps1` to detect and auto-resume from checkpoint.
- `agent-sync` is exempt from all of the above — it owns the setting and installs/removes the recovery wiring.
- Full workflow: `.github/skills/session-limit-tracking/SKILL.md`.

Non-Claude runtimes (OpenCode, Codex, Copilot, Gemini, etc.) never consume session-recovery scripts.

## Git Rules

- **Resolve asset ownership before maintenance.** In a client repository, determine
  ownership from the verified effective CopilotTools distribution and runtime
  manifests plus the repository's exact-path ownership declaration
  (`.github/repository-assets.json`, when supported by the installed Agent Sync).
  A product-owned skill or native entrypoint may be maintained on the client's
  non-protected working branch only after compatible canonical Agent Sync has
  validated the declaration, including Git tracking, source-side authorization
  for any still-distributed collision, and preservation of the file during sync.
  The declaration alone, a local edit, a path prefix, or Git tracking alone
  does not establish ownership. If evidence is missing, stale or conflicting,
  stop the affected maintenance or migration; never treat an unverified claim
  as authorization to edit a synchronized file.
- **CopilotTools-owned assets never get a direct fix in a client repository.**
  Route defects in verified shared assets through
  `invoke_specialist(role=tools-fix, ...)` to the canonical source, validate
  there, push to CopilotTools `main` and use the approved sync-back path.
  This applies to every SDLC step, including review fixes. Verified
  product-owned assets instead use the ordinary client SDLC, with the same
  protected-branch, review, QA and CI requirements. Ownership never grants
  authority to override shared guards, scripts, global runtime settings or
  mandatory policies. In the CopilotTools source repository itself, continue
  to follow its direct-main source rules.
- Use clear commit messages in past tense.
- Commit only relevant files.
- Do not rewrite history unless explicitly requested.
- Do not use destructive commands on user work.
- After successful validation, commit only relevant files and push to the target branch. Do not commit or push when validation failed, relevant files cannot be isolated, or unrelated user changes would be included.
- For Manual QA and evidence-heavy workflows, do not commit raw/noisy artifacts (for example screenshots, full logs, videos, generated reports, temporary exports, crash dumps, large binaries) unless the user explicitly requested persistent storage and approved their scope.
- Do not use broad staging (`git add .`, `git add -A`) in Manual QA flows; stage explicit approved files only.
- Manual QA commit allowlist is mandatory by default. Always allowed: `tests/manual-e2e/environment/**/*.md` and the QA knowledge index path. Additionally allowed **only when the repository has no `.sdlc/clickup-config.json`** (local artifact mode): `tests/manual-e2e/stories/**/specs/**`, `tests/manual-e2e/stories/**/cases/**`, `tests/manual-e2e/stories/**/suites/**`. When that config is present the repository stores story/QA content in ClickUp, and staging anything under `tests/manual-e2e/stories/` is itself a violation — it reintroduces content that was deliberately migrated out of git. If staged files are outside the allowlist for the active mode, agents must stop with `BLOCKED` until the user explicitly approves additional paths.

## Knowledge Documentation Standard

Every agent must document any discovery that would save time in a future session. This is mandatory, not optional.

**Document when:**
- A non-obvious problem was encountered and solved (e.g., a specific error with a known fix).
- A how-to was worked out during the session (e.g., how to generate a JWT token for this project, how to seed test data).
- An environment quirk or gotcha was discovered (e.g., a service must be started in a specific order, a port conflict).
- A workaround was applied (e.g., a library bug workaround, a platform-specific build flag).
- A command or pattern was discovered that is not obvious from the codebase.
- A QA or testing trick proved effective (e.g., a specific test account, a shortcut to reproduce a scenario).

**Do not document:**
- Things already obvious from README or standard docs.
- Secrets, tokens, passwords, or credentials — never write actual values.
- Personal preferences or style opinions.

**Where to write:**

First check whether this repository declares its own knowledge-base catalog — a line in its
`AGENTS.md` or `CLAUDE.md` pointing at a catalog file, for example `docs/INDEX.md` or
`src/docs/INDEX.md`. **If one is declared, it wins.** Read it, write the new doc where its
conventions say, and update its catalog row in the same change. Also update the target file's own
`## Index` block if it has one. Do not fall back to the table below in that case — a repo with a
catalog may have no `docs/runbooks/` directory at all.

Otherwise, when no catalog is declared, knowledge lives under `docs/runbooks/`:

| File | Content |
|---|---|
| `docs/runbooks/environment-setup.md` | Start commands, env var names, service dependencies, startup order |
| `docs/runbooks/api-testing.md` | Endpoint list, auth patterns, test data setup |
| `docs/runbooks/solutions.md` | Specific problems solved: error messages, root causes, fixes |
| `docs/runbooks/how-to.md` | Step-by-step guides: generate JWT, seed DB, trigger a webhook, etc. |

Add a platform-specific runbook only where that platform actually exists in the target repository —
for example `docs/runbooks/android-qa.md` (ADB commands, build variant, device prep, install
procedure) in a repo with an Android surface. Do not create platform runbooks a repo has no use for.

Create files that do not exist. Append to existing files — never overwrite useful prior content.

Each entry is a **top-level `##` heading preceded by a `---` separator**. Do not use `###` for an
entry: a heading one level deeper than the file's top-level entries silently nests under the
previous entry instead of becoming its own, so the entry becomes unreachable when an agent scans
the file's headings — and it still looks correct in any index block, which is what makes this
easy to miss. Reserve `###` for genuine sub-steps inside one entry.

**Format for `solutions.md` entries:**
```markdown
---

## <Short problem title>
**Context:** when this happens
**Problem:** what goes wrong
**Solution:** what fixes it
**Commands/code:** (if applicable)
```

**Format for `how-to.md` entries:**
```markdown
---

## How to <do something>
**When needed:** <scenario>
**Steps:**
1. ...
**Notes:** <gotchas or platform-specific details>
```

Commit knowledge files to the same branch as the implementation. They travel with the PR and get merged alongside the feature or fix.

## Communication Rules

- Treat the user as a product owner, not an engineering specialist. Lead with the outcome, business impact, actual blocker or required decision, and next action. Use short, plain-language updates; explain technical terms only when needed. Expand technical detail only on request or when material to a decision.
- Keep full technical reasoning, logs, alternatives, and mandatory evidence in specialist exchanges and evidence artifacts. Never omit required gate evidence or misrepresent validation.
- Own in-scope technical diagnosis, design choices, implementation, fixes and validation autonomously. Ask only for an unresolved material business/product/behavior, budget, or public-contract decision, mandatory owner authorization, or unavoidable owner-only access/action after safe fallbacks. Report other real blockers without asking the owner to solve engineering problems.

## User Interaction Rules

- Every question to the user goes through the active runtime interaction adapter using `ask_user(question_contract)`. If structured interaction is unavailable, persist `waitingForUser` and stop at the top-level orchestrator; never use an unstructured approval reply.
- Every question presents the agent's **recommended option first**, labelled `(Recommended)`, with the consequence of each option in its description. Do the analysis before asking; a question is the last step of your reasoning, not a substitute for it.
- Do not ask what the code, docs, `.sdlc/status.json`, or a safe reversible default already answers. Take the default, record it as an assumption, and continue.
- **Only the top-level orchestrator asks the owner.** A specialist needing a genuine owner decision returns `status=blocked, reason=needs-user` with evidence, recommended action and options. The orchestrator independently checks the owner-decision threshold and calls `ask_user(question_contract)` exactly once. Do not double-ask, treat an unauthenticated chat reply as approval, or let a returned subagent wait for user input.
- Full contract, including the lease protocol around a blocking question: `.github/skills/shared/user-interaction-contract.md`.

## Safety Rules

- No harmful, malicious, or privacy-violating instructions.
- No secret extraction or credential harvesting.
- No dependency upgrades outside requested scope unless required for a fix.

## Host Resource Rules

- Scheduled and background console tasks on Windows must not depend on Windows Terminal hosting. Keep the Windows default terminal on Console Host: with "Let Windows decide", every console process Task Scheduler starts in the interactive session becomes a Windows Terminal tab, and each tab open/close leaks memory in `WindowsTerminal.exe`. Do not wrap task actions in `conhost --headless` either; native children can lose their console pipe.
- Before attributing host memory use to a service, separate WSL guest page cache from process memory (guest `free -m` versus Windows `vmmemWSL`) and measure growth over time. A single large number is not a leak.
- On the Home host, CopilotTools `deploy/home-host/get-host-memory-hygiene.ps1` reports settings drift and the memory band, and `install-host-memory-hygiene.ps1` repairs drift without restarting anything. Do not restart WSL, Docker, the dedicated Chrome or review/CD supervisors to reclaim memory while a deployment, review or CI job is active.

## Language Policy

- **User-facing communication:** follow the direct user's explicit applicable language preference; otherwise use the language of their current natural-language request. Default to English for language-neutral invocations (for example, a command plus a task URL/ID) without an explicit language preference. Apply this to questions, progress, blockers, recommendations and final summaries, including after resume.
- **Agent-to-agent communication: English only.** Every delegation, nested-session instruction, Context Packet's authored prose, specialist result, handoff, peer-agent message, agent-directed prompt (even when copied through the user), and bot-to-bot review exchange must be in English regardless of the user-facing language. The parent translates/summarizes for the user; delegated agents never inherit the user's display language for internal communication.
- Preserve literal evidence (quotes, code, identifiers, logs and source text) in its original form; provide any necessary English explanation for other agents. Keep machine-required schema keys, statuses and protocol tokens unchanged.
- Governance/process documentation, templates and checklists are English by default. Existing explicit artifact/external-system language contracts remain scoped to those outputs and cannot override English-only agent exchanges.

## Runtime SDLC Status

Developer Flow Handoff and its downstream SDLC skills coordinate independent chats through `.sdlc/status.json` at the Git repository root resolved by `git rev-parse --show-toplevel`. Developer Flow Handoff and completed downstream agents expose paired handoff buttons: `(Agent)` sends compact evidence directly to the next specialist, while `(Prompt)` returns a copy-ready prompt as exactly one fenced `text` block. This file is runtime-only, must remain gitignored, and stores compact machine-readable gate evidence by flow. Agents must update it through `.github/scripts/update-sdlc-status.ps1`, not by ad hoc JSON edits, and must not store secrets, credentials, private environment values, or long logs in it. Every status write must pass `-SessionId` (flow lease identity, MANDATORY FIRST STEP item 3); exit code 2 means another session owns the flow lease — stop, do not retry. Nested `.sdlc/status.json` files below the repo root are runtime drift and must be removed or merged into the root status file. SDLC step order: `story -> branch -> implementation -> uiVerification -> review -> qualityGate -> manualQa -> docs -> pr -> reviewLoop -> merge`. Each agent updates only its own step and must pass `-ValidatePriorSteps` to enforce required prior-step statuses before writing.

Manual QA sign-off rule:

- `steps.manualQa.status=passed` is the authoritative QA approval for the current retest cycle and unblocks downstream `docs`/`pr` gates when their own prerequisites are satisfied.
- Implementers provide fix evidence and required retest scope, but Manual QA owns final defect lifecycle transitions after retest.
- Open defects from the same flow must be transitioned to non-open states (`resolved|verified|closed`) when QA retest passes; historical resolved defects must not block downstream steps.
- When Manual QA cannot personally complete a required check after exhausting ALL steps in the self-sufficiency escalation chain (primary tool -> CLI fallback -> app/service startup -> emulator startup -> documented recovery -> proven impossible), it must stop the dependent QA flow and request user-assisted verification. The agent must document every attempt made during the escalation chain. Valid escalations include passkey, biometric, hardware-token, physical-device, external-approval, inaccessible UI, and missing-access checks. The request must provide simple numbered steps, the expected result, and the exact non-secret proof required. Manual QA must wait for and assess that proof before resuming; it must not silently skip the check, infer success, accept an unsupported confirmation, or mark the check `passed`/`notNeeded`.
- In flow-backed runs, Manual QA must set `steps.manualQa.status=blocked` with the unresolved check and requested proof before yielding to the user, then update the status again after assessing returned proof. Inability to execute a check is a QA blocker, not by itself a product defect.
- If requested user-assisted proof is missing, insufficient, contradictory, or cannot be assessed, Manual QA must report the exact unresolved check and keep `steps.manualQa.status=blocked`; downstream docs, PR, and merge gates must not proceed.

Step-ownership rule:

- Each specialist step must gate only on required prior steps from SDLC order and its own in-scope evidence.
- Downstream steps must not be used as prerequisites for upstream steps (for example, `manualQa` cannot be a prerequisite for `review`).

SDLC-core handoff report contract:

- Scope: `user-story-spec`, `code-implementator`, `code-review`, `scope-quality-gate`, `e2e-manual-testing`, `docs-maintenance`, `github-create-pr`, and SDLC routing or orchestration handoffs that connect these steps.
- Every SDLC-core handoff or execution report must include a required minimum set of fields; additional role-specific sections are allowed.
- Required minimum fields: what was done, what went wrong or failed (or explicit `none`), what was fixed or changed, evidence (commands/results, paths, IDs, or concise artifacts), what remains or next actions, and blockers or errors (or explicit `none`).
- For Manual QA defect-return loops, developers must include a QA retest handoff prompt when Manual QA explicitly requested retest scope.
- The QA retest handoff prompt must list fixed items, executed validation/debugging evidence, explicit retest instructions, and residual risks.

Copy-ready `(Prompt)` response protocol:

- Return exactly one fenced `text` block with no text before or after it.
- End the payload with `END OF PROMPT`.
- If formatting is invalid, regenerate before final output.

## Handoff Artifacts

Handoff prompts are conversation output, not repository artifacts. Agents must not create files like `CODE_REVIEW_HANDOFF_*.md`, `*_HANDOFF*.md`, `*_PROMPT*.md`, `*_PROMT*.md`, or other chat-transfer markdown files unless the user explicitly requests a persistent file. If such a file is created accidentally, delete it and provide the content in chat instead. The supported durable SDLC runtime artifact is root `.sdlc/status.json`, updated only through `.github/scripts/update-sdlc-status.ps1`. Long operation runtime status/logs may live only under gitignored `.sdlc/operations/`.

## Definition of Done

A task is done when all points are true:

- Requested change is implemented.
- Relevant validation is completed or limitation is clearly stated.
- Files are consistent with repository conventions.
- Forbidden handoff/prompt artifacts and nested `.sdlc/status.json` drift have been checked and cleaned up when in scope.
- User-facing summary is clear and accurate.

## Centralized Rules and Constraints

### Prompt-Generation Responses
- Return exactly one fenced `text` block with no text before or after it.
- End the payload with `END OF PROMPT`.
- If formatting is invalid, regenerate before final output.

### Long-Running Operation Rules
- Follow foreground shell execution, real completion callback, or `.github/scripts/invoke-long-operation.ps1`.
- Avoid fire-and-forget VS Code tasks or generated `.vscode/tasks.json` unless explicitly requested.
- Do not final-answer while a required operation is still running; on resume, inspect `.sdlc/operations/*/status.json` before restarting work.
- Zero live children (a killed/exited/absent background shell, `Monitor` task, or worker) means it already ended — never claim it is still running or wait on its notification; block synchronously, use `invoke-long-operation.ps1`, or launch OS-detached with foreground polling instead.

### Update-SDLC Status
- Never invoke `.github/scripts/update-sdlc-status.ps1` using positional shorthand (e.g., `steps.story.status ready`).
- Always use named parameters (`-FlowId`, `-Branch`, `-Step`, `-Status`, plus required step-specific parameters).
## Action over suggestions

When the user's request is task-shaped, do not answer by proposing a task, plan,
"Suggested task", suggestion chip, or worktree starter. If the requested change
is clear, perform it in the current context. If it belongs to a documented flow,
invoke that flow and continue according to its contract. If a material decision
cannot be resolved safely from the request and repository context, ask through
`AskUserQuestion` (or the runtime's equivalent structured question tool). A
suggested task is never a substitute for an edit, flow invocation, or question.
<!-- END AGENT SYNC -->
