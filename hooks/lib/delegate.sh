#!/bin/sh
# delegate.sh: one question, shared by every Rio-facing hook: is this hook
# firing inside a DELEGATE: an agent whose reply goes to another agent, not to
# Rio? Rio-facing behavior (reply cap, response rules, checkpoint nudges, retro
# check-ins) stands down for delegates: Rio never reads their replies, and
# capping or nudging them starves the orchestrator of the detailed report that
# is the delegate's whole job.
#
# Delegate signals, any one wins:
#   AGENT_DELEGATE=1  exported by whoever spawned the delegate
#                     (agent-router delegate)
#   agent_id          present in Claude Code hook payloads only when the tool
#                     call happened inside a native subagent (verified 2026-09-05)
#   transcript        Claude/Codex/Antigravity transcript signals:
#                     - Codex: originator == "Claude Code" or subagent thread_spawn
#                     - Antigravity: native subagent SYSTEM_MESSAGE with [Message] ... sender=
#   T3 delegate       Antigravity/Codex/Claude prompt prefixed with T3 Code's
#                     "[T3 Code: the agent in T3 thread ..." delegation banner
#
# usage:  . "$HOME/scripts/hooks/lib/delegate.sh"
#         hook_is_delegate "$PAYLOAD" && exit 0
hook_is_delegate() {
  [ -n "${AGENT_DELEGATE:-}" ] && return 0
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "${1:-}" | jq -e '
    ((.agent_id // "") != "") or
    ((.lastUserInput // .prompt // "")
      | gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; "")
      | test("(^|<user_request>)\\s*\\[T3 Code: the agent in T3 thread \""))
  ' >/dev/null 2>&1 && return 0
  _t="$(printf '%s' "${1:-}" | jq -r '.transcript_path // .transcriptPath // empty' 2>/dev/null)"
  case "$_t" in *.jsonl) ;; *) return 1 ;; esac
  [ -f "$_t" ] || return 1
  head -n 1 "$_t" | jq -e '
    .payload.originator == "Claude Code" or
    (.payload.source | if type == "object" then
      (.subagent.thread_spawn.parent_thread_id // "") != "" else false end) or
    (.source == "SYSTEM" and .type == "SYSTEM_MESSAGE" and
      ((.content // "") | test("<SYSTEM_MESSAGE>\\s*\\[Message\\][^\\n]*\\bsender=")))
  ' >/dev/null 2>&1
}
