#!/usr/bin/env bash
# Prints the release notes for users: the message of the released commit (default HEAD) without the signature lines
# that tools append to commits. Used by every release workflow.
set -euo pipefail

git log -1 --pretty=%B "${1:-HEAD}" | sed -E \
  -e '/^[[:space:]]*([a-z]+(-[a-z]+)*-by|claude-session):[[:space:]]/Id' \
  -e '/^[[:space:]_]*(🤖[[:space:]]*)?generated (with|by) \[claude code\]/Id' \
  -e '/^[[:space:]]*\[(skip ci|ci skip)\][[:space:]]*$/Id' \
  -e 's/[[:space:]]+$//' | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}'
