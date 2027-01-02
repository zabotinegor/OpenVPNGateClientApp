# Claude adapter: agent-sync

Bootstrap exception: use only the tracked, unmodified bootstrap in the current worktree. Require a regular, non-linked file, `git cat-file -e HEAD:.github/skills/agent-sync/SKILL.md` and `git diff --quiet HEAD -- .github/skills/agent-sync/SKILL.md`; on failure report BLOCKED, never borrow another checkout.

The canonical workflow is .github/skills/agent-sync/SKILL.md.
Load that skill and follow it as the sole semantic authority. This file only provides the Claude command entrypoint; runtime-native permissions and invocation remain outside the canonical workflow.

Load AGENTS.md first.
