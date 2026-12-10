#!/bin/sh
# rule-markers.sh: once-per-context memory for tool reminders (rules/run.sh).
#
# A reminder already sits in the agent's context until compaction, so showing it again adds
# nothing. One marker file per (session, agent or main, rule id) says "already shown"; denies
# never use markers. compact-reanchor.sh clears a session's markers when its context is
# compacted, so reminders return. Any failure here means "fire anyway".
#
#   AGENT_RULES_STATE_DIR   parent of the marker dirs (default /tmp; tests override)
#
# usage:  . "$HOME/scripts/hooks/lib/rule-markers.sh"
#         dir="$(rule_marker_dir "$session_id" "$agent_id")" || no-markers
#         rule_markers_clear "$session_id"
rule_marker_dir() {
  case "${1:-}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  case "${2:-main}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/agent-rules-%s-%s' "${AGENT_RULES_STATE_DIR:-/tmp}" "$1" "${2:-main}"
}

rule_markers_clear() {
  case "${1:-}" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  rm -rf "${AGENT_RULES_STATE_DIR:-/tmp}"/agent-rules-"$1"-* 2>/dev/null
  return 0
}
