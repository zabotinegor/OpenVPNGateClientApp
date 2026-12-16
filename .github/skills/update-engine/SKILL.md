---
name: update-engine
description: "Update the external OpenVPN engine fork and keep this app integration branch aligned with minimal conflicts and validated builds."
argument-hint: "Example: sync upstream ics-openvpn to engine main and merge into OpenVPNClientApp-integration"
user-invocable: true
---

# Update Engine

This skill defines a strict workflow for updating the OpenVPN engine used by this app.

## Summary

Synchronize the external engine fork with minimal conflicts and validated compatibility.

## When to use
- Syncing `schwabe/ics-openvpn` updates into `zabotinegor/OpenVPNGateClientEngine`.
- Updating `OpenVPNClientApp-integration` branch and validating client compatibility.
- Preparing a repeatable and auditable engine refresh process.

## Expected input

Provide when available:

- local path to the engine repository
- upstream remote and branch
- fork remotes/branch targets
- expected validation depth

## App-scoped engine fixes (default for Android App stories/bugs)

An Android App story that requires an engine change is **not** an upstream synchronization. The App's `.gitmodules` declares the single engine delivery branch: `OpenVPNClientApp-integration`. Use that branch directly for scoped engine fixes. Do **not** create an engine story/bugfix branch, engine PR, or perform an unrelated upstream `main` sync. The owning Android App story branch and its existing PR remain the only product PR in this flow.

1. Inspect the App `.gitmodules`, engine fork instructions, both repositories' actual HEAD/branch and worktree status, and remote integration ref. Preserve dirty or previously committed work.
2. Implement and test on `OpenVPNClientApp-integration`. If an earlier attempt already committed valid work to a temporary engine branch, compare ancestry. When the integration branch is an ancestor, fast-forward the integration branch to the **tested commit** (without a new merge commit); otherwise inspect and reconcile divergence non-destructively. Do not rebase published work, reset user changes, or force-push.
3. Complete relevant engine tests (including `:openVpnEngine:testFullDebugUnitTest` when engine-side tests changed) and the App's `testDebugUnitTestApp` / `assembleDebugApp` from `src/`. A launcher exiting is not test completion: supervise the actual process and verify **each** terminal exit code, including every entry in a custom chain such as `v_done.txt`, before reporting PASS.
4. Push the validated `OpenVPNClientApp-integration` branch; update the App gitlink to that **same published SHA**. Reuse an existing correct App pointer commit rather than creating a duplicate. Validate relevant device regressions before considering the App change merge-ready.
5. Push/update the App story branch and existing App PR. Continue its developer-flow review, quality, docs, bot-review, final Manual QA and mandatory merge approval autonomously; do not pause simply because a test/build is running.

The upstream-refresh blocking gates and workflow **below apply only when the user explicitly requests upstream synchronization**; never apply them to routine App-scoped engine fixes.

## Blocking gates
Ask the user before execution when any of these are not explicit:
- Engine repository local path (if not already available in local environment).
- Upstream remote name and branch (default: `upstream/main`).
- Fork remote name and branch targets (default: `origin/main` and `origin/OpenVPNClientApp-integration`).
- Whether to run quick validation (`assembleDebugApp`) or full validation (`assembleDebugApp` + `testDebugUnitTestApp`).

Default only when the user clearly allows defaults:
- Upstream branch: `main`
- Integration branch: `OpenVPNClientApp-integration`
- Validation depth: `full`

## Workflow
1. Read `.github/skills/shared/operational-rules.md` and `AGENTS.md` and confirm engine update constraints.
2. Verify submodule mapping and branch intent from `.gitmodules` and `src/settings.gradle.kts`.
3. In engine repository:
   - Fetch all remotes.
   - Checkout/update fork `main` from upstream.
   - Merge or rebase upstream `main` into fork `main` as requested.
4. In engine repository:
   - Checkout `OpenVPNClientApp-integration`.
   - Merge updated `main` into `OpenVPNClientApp-integration`.
   - Resolve conflicts minimally while preserving library integration behavior.
5. In client repository:
   - Update submodule pointer if engine commit changed.
   - Ensure submodules are initialized (`git submodule update --init --recursive`).
6. Validate client from `src/`:
   - `./gradlew assembleDebugApp`
   - `./gradlew testDebugUnitTestApp`
   - Run release task only when requested and required properties are available.
7. Update branches and push:
   - Push engine branches.
   - Push client branch with updated submodule pointer/docs changes.
8. Update markdown docs if workflow, constraints, or required checks changed.
9. Return structured results using the output format below.

## Output format
- Inputs and assumptions
- Engine sync commands and result
- Integration merge commands and result
- Conflict list and resolutions
- Client validation commands and result
- Branch push status
- Documentation changes
- Next action if blocked

## Constraints or rules

Keep the engine update scoped, auditable, and validated without unrelated dependency changes.
- Keep engine changes minimal and targeted.
- Preserve `:openVpnEngine -> external/OpenVPNEngine/main` wiring.
- Do not alter release packaging defaults unless explicitly requested.
- Do not rewrite unrelated engine modules during merge cleanup.
- Follow Long-Running Operation Rules from `.github/skills/shared/operational-rules.md`.

## Reference links

## References and related skills

Use the repository's engine integration and release validation guidance.
- [Engine update acceptance checklist](./references/engine-update-checklist.md)
