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
#                     "[T3 Code: the agent in T3 thread ..." delegation banner. When the
#                     payload has no prompt (Claude Stop), the chat log is read instead.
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
  ' >/dev/null 2>&1 && return 0
  # Claude's end-of-reply payload has no prompt, so read the chat log. A worker's chat was started by an
  # agent AND its newest message is from one. Both, because Rio's desks also get messages from their
  # workers, and Rio sometimes types in a worker's chat; he reads those replies. Automatic "task done"
  # and pull request notes are nobody's message. A message sent mid-turn is logged as a queued_command. The added newline
  # keeps a half-written last line from sticking to the one before it.
  printf '%s' "${1:-}" | jq -e 'has("last_assistant_message") and (.lastUserInput // .prompt // "") == ""' >/dev/null 2>&1 || return 1
  head -n 1 "$_t" | jq -e 'has("payload")' >/dev/null 2>&1 && return 1  # Codex log
  _worker='first(inputs | fromjson?
    | if .type == "user" and (.isMeta // .isCompactSummary // false | not) then .message.content
      elif .attachment.type? == "queued_command" and .attachment.commandMode != "task-notification" then .attachment.prompt
      else empty end
    | if type == "string" then . else (map(select(.type == "text") | .text) | join(" ")) end
    | gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; "")
    | select(test("\\S") and (test("^\\s*(<task-notification|Delegated task node:|Update on pull request #\\d+ \\([^)]*\\), which T3 Code is watching)") | not)))
    | test("^\\s*\\[T3 Code: the agent in T3 thread \"")'
  [ "$(jq -nR "$_worker" "$_t" 2>/dev/null)" = true ] && [ "$({ cat "$_t"; echo; } | tail -r | jq -nR "$_worker" 2>/dev/null)" = true ]
}
