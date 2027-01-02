---
name: update-engine
description: "Engine update workflow. Android repository specialist for host-native runtime 'claude'; invoked explicitly by role-based dispatch (subagent_type), not for automatic delegation."
model: sonnet
---

The canonical workflow is .github/skills/update-engine/SKILL.md.
Load that skill and follow it as the sole semantic authority.

The workflow is tracked in this Android repository. Read it from the current worktree. If it is missing, stop and inspect the checkout; do not recover it from CopilotTools or another worktree.

This file is the native Claude Code subagent entrypoint for host-native specialist dispatch (runtime 'claude'); the slash-command entrypoint for the same role is /update-engine.

Load AGENTS.md first.

You were dispatched with a Context Packet and a Specialist Result contract in your prompt. Follow the skill's workflow, then write your Specialist Result JSON to the exact `resultPath` given in your prompt using your file-write tool before you finish - the orchestrating session reads that file, not your final chat message.
