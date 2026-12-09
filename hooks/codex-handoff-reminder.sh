#!/bin/sh
# Trial review: 2026-12-11. Keep if one real handoff bounces, then starts
# with a brief Captain prompt after acknowledgment.
set -eu

payload="$(cat)"
tool="$(printf '%s' "$payload" | jq -r '.tool_name // empty')"
[ "$tool" = mcp__codex_app__create_thread ] || exit 0

turn="$(printf '%s' "$payload" | jq -r '.turn_id // empty')"
case "$turn" in
  ''|*[!a-zA-Z0-9-]*) echo "Codex handoff reminder needs a valid turn ID." >&2; exit 2 ;;
esac

ack="/tmp/codex-handoff-ack-$turn"
if rmdir "$ack" 2>/dev/null; then
  exit 0
fi

message="Keep the new chat's prompt brief. Name the goal, point to the issue or source, and ask it to use core:captain. Leave the plan and assumptions for the receiving agent to work out in Explore. If this conversation matters, point it to the chat so it can read the original context.

After reviewing the prompt, run: mkdir -m 700 $ack
Then retry the tool call. The acknowledgment is used once."
jq -n --arg message "$message" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "deny",
    permissionDecisionReason: $message
  }
}'
