#!/usr/bin/env bash
# compact-reanchor.sh: re-add what compaction drops, right after it happens.
#
# SessionStart (matcher: compact). Compaction only happens deep into long work, so it is
# the trigger for Rio's scope checkpoint (agents can't sense elapsed time). Mid-core:loop
# (marker /tmp/claude-loop-phase-<session_id>, written by loop-phase-tracker.sh), it also
# restores the loop protocol the summary drops. SessionStart stdout is added to context.
# Delegates report to an agent, not Rio: no output.
# Also clears the session's once-per-context reminder markers (lib/rule-markers.sh), so tool
# reminders return after compaction; this runs before the delegate exit because markers are
# per context, not per audience.
#
# Fails open: no jq or malformed input → exit 0 with no output.
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0
. "$HOME/scripts/hooks/lib/delegate.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib/rule-markers.sh"

INPUT="$(cat)"
SID="$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)"
[ -n "$SID" ] || exit 0
reset_failed=""
rule_markers_clear "$SID" || reset_failed=1
hook_is_delegate "$INPUT" && exit 0
if [ -n "$reset_failed" ]; then
  cat <<'EOF'
Could not reset the context reminders. For a new task or a follow-up that needs past context,
start with utils:sesh, then core:explore for non-trivial research or diagnosis. Use core:captain
and core:loop for substantial work, and handle tiny tasks directly.
EOF
fi

cat <<'EOF'
📌 Context was just compacted, so this is long-running work. Rio's rule: big work needs his yes on
scope, size, and end point. If he hasn't okayed the current scope, or it grew past what he
approved, checkpoint with Rio now: what's done, what's left, how much more.
Under `attention: away` nobody answers: write the inbox `- ask:` line and stop at the approved scope.
EOF

MARKER="/tmp/claude-loop-phase-${SID}"
[ -r "$MARKER" ] || exit 0
PHASE="$(cat "$MARKER" 2>/dev/null)"
case "$PHASE" in
  ''|complete|retro) exit 0 ;;
esac

cat <<EOF
🚨 Context was just compacted mid-core:loop. Last phase skill loaded: ${PHASE}.
The loop protocol likely got lost in the summary, re-anchor before continuing:
1. Reload core:loop (Claude: Skill tool; Codex: read SKILL.md).
2. Load each phase's skill before phase work or delegation.
3. Reopen the plan of record per the loop's re-entry steps (issue or current chat).
   Recover and hold the agreed route, scope, and timebox.
EOF
exit 0
