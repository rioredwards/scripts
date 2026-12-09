#!/bin/sh
set -eu

hook="$(cd "$(dirname "$0")/.." && pwd)/hooks/codex-handoff-reminder.sh"
turn="test-$$-$(date +%s)"
ack="/tmp/codex-handoff-ack-$turn"
trap 'rmdir "$ack" 2>/dev/null || true' EXIT

run() {
  jq -n --arg tool "$1" --arg turn "$2" '{
    tool_name: $tool, turn_id: $turn, tool_input: {prompt: "Review the issue."}
  }' | sh "$hook"
}

create=mcp__codex_app__create_thread
output="$(run mcp__codex_app__read_thread "$turn")"
[ -z "$output" ]
output="$(run spawn_agent "$turn")"
[ -z "$output" ]

run "$create" "$turn" | jq -e --arg ack "$ack" '
  .hookSpecificOutput
  | .permissionDecision == "deny"
    and (.permissionDecisionReason | contains("core:captain"))
    and (.permissionDecisionReason | contains($ack))
' >/dev/null

mkdir -m 700 "$ack"
run "$create" "$turn-other" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null
output="$(run "$create" "$turn")"
[ -z "$output" ]
[ ! -d "$ack" ]
run "$create" "$turn" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null
if run "$create" '../bad-id' 2>/dev/null; then
  echo "Expected an error for an invalid turn ID" >&2
  exit 1
fi
echo "codex-handoff-reminder: pass"
