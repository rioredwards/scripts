#!/bin/sh
# run.sh: one hook that enforces every rule in rules.json.
#
# PILOT. The bet: Rio's guard hooks (the retired rm-guard, issue-skill-guard, reply-cap,
# loop-reminder) are all the same 30 lines of jq plumbing with a different
# regex and a different sentence. If that is true, a new rule should be a
# JSON entry, not a new script.
#
#   usage:  run.sh <tool|response> [claude|codex|antigravity]  payload on stdin
#
#   tool      -> Claude/Codex/Antigravity PreToolUse. Can remind or deny.
#   response  -> Claude/Codex/Antigravity Stop. Can remind (bounces the reply back).
#
# Tool `remind` rules fire once per context: a marker per (session, agent or main, rule)
# in lib/rule-markers.sh; compact-reanchor.sh clears them. `deny` always fires.
#
# Fails OPEN but never silently. A broken rules file must not wedge every tool call on the
# machine, so the call goes through; fail_open tells the session, hooklog and Rio's PM inbox.
# `validate.sh` is where a bad rule fails before it ships.
set -u

KIND="${1:-}"
AGENT="${2:-claude}"
RULES="${AGENT_RULES_FILE:-$HOME/scripts/hooks/rules/rules.json}"
KNOBS="${AGENT_KNOBS_FILE:-$(dirname "$0")/../../agent-knobs.json}"

[ "$KIND" = "tool" ] || [ "$KIND" = "response" ] || exit 0
MARKDIR=""

# One PM inbox line a day per problem and Mac. A test's own rules or knobs file is not Rio's problem.
tell_rio() {
  [ -z "${AGENT_RULES_FILE:-}${AGENT_KNOBS_FILE:-}" ] || return 0
  "$HOME/dev/project-manager/scripts/pm_inbox.py" add agent-rules status "$1" >/dev/null ||
    echo "rules/run.sh: could not write to the PM inbox: $1" >&2
}

# The check itself broke: let the call through, and say so once per context (every time without a
# session id). Antigravity has no reminder channel, so there only the inbox line is left.
fail_open() {
  if [ -n "$MARKDIR" ]; then
    [ -e "$MARKDIR/rules-check-broken" ] && exit 0
    # Only a tool call marks it: turn-end hooks also run `response` and discard its output.
    [ "$KIND" = "tool" ] && mkdir -p -m 700 "$MARKDIR" 2>/dev/null && : > "$MARKDIR/rules-check-broken"
  fi
  tell_rio "Guard rules are not being checked on $(hostname -s): agent commands go through unchecked, merges and secrets included. To find the broken rule, run ~/scripts/hooks/rules/validate.sh"
  [ "$AGENT" = "antigravity" ] && exit 0
  jq -nc --arg kind "$KIND" --arg why "$1" '
    ("GUARD RULES ARE OFF: the rule check failed, so nothing is being blocked until it is fixed. Keep to the rules yourself and tell Rio in your reply. `~/scripts/hooks/rules/validate.sh` names a bad rule. Error: "
      + ($why | gsub("\\s+"; " ") | .[0:300])) as $m
    | {systemMessage: $m}
      + (if $kind == "tool" then {hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $m}} else {} end)'
  exit 0
}

if ! command -v jq >/dev/null 2>&1; then
  tell_rio "Guard rules are not being checked on $(hostname -s): jq is missing. Agent commands go through unchecked, merges and secrets included."
  [ "$AGENT" = "antigravity" ] || echo '{"systemMessage":"GUARD RULES ARE OFF: jq is missing, so nothing is being blocked."}'
  exit 0
fi

PAYLOAD="$(cat)"
[ -n "$PAYLOAD" ] || exit 0

TOOL=""; TEXT=""; LIMITED=false; INPUT_OVERRIDE=""; PR_BODY=null
if [ "$KIND" = "tool" ] && [ "$AGENT" = "antigravity" ]; then
  PAYLOAD="$(printf '%s' "$PAYLOAD" | jq -c '
    . + {
      session_id: (.session_id // .conversationId // ""),
      transcript_path: (.transcript_path // .transcriptPath // "")
    }
    | if .tool_name != null then .
      elif (.toolCall | type) == "object" then
        (.toolCall.name // "") as $raw
        | (.toolCall.args | if type == "object" then . else {} end) as $a
        | if $raw == "run_command" then
            . + {tool_name: "Bash", tool_input: {command: ($a.CommandLine // "")}}
          elif ($raw == "write_file" or $raw == "write_to_file") then
            . + {tool_name: "Write", tool_input: {file_path: ($a.Path // $a.TargetFile // ""), content: ($a.Content // $a.CodeContent // "")}}
          elif $raw == "edit_file" then
            if ($a.Edits | type) == "array" then
              . + {tool_name: "MultiEdit", tool_input: {file_path: ($a.Path // ""), edits: [$a.Edits[] | {old_string: (.Target // ""), new_string: (.Replacement // "")}]}}
            else
              . + {tool_name: "Edit", tool_input: {file_path: ($a.Path // ""), old_string: ($a.Target // ""), new_string: ($a.Replacement // "")}}
            end
          elif $raw == "replace_file_content" then
            . + {tool_name: "Edit", tool_input: {file_path: ($a.TargetFile // ""), old_string: ($a.TargetContent // ""), new_string: ($a.ReplacementContent // "")}}
          elif $raw == "multi_replace_file_content" then
            . + {tool_name: "MultiEdit", tool_input: {file_path: ($a.TargetFile // ""), edits: [($a.ReplacementChunks // [])[] | {old_string: (.TargetContent // ""), new_string: (.ReplacementContent // "")}]}}
          elif ($raw == "read_file" or $raw == "view_file") then
            . + {tool_name: "Read", tool_input: {file_path: ($a.Path // $a.AbsolutePath // "")}}
          elif $raw == "call_mcp_tool" then
            . + {
              tool_name: (if ($a.ServerName // "") != "" and ($a.ToolName // "") != "" then "mcp__" + $a.ServerName + "__" + $a.ToolName else $raw end),
              tool_input: ($a.Arguments | if type == "string" then (try fromjson catch .) else (. // {}) end)
            }
          else
            . + {tool_name: $raw, tool_input: $a}
          end
      else . end' 2>&1)" || fail_open "$PAYLOAD"
fi
if [ "$KIND" = "tool" ]; then
  TOOL="$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // empty' 2>/dev/null)"
  [ -n "$TOOL" ] || exit 0
  # jq -r formats structured command values as indented JSON, not compact JSON.
  INPUT_OVERRIDE="$(printf '%s' "$PAYLOAD" | jq -r --arg tool "$TOOL" '
    .tool_input | if (($tool | test("(^|[._])apply_patch$")) | not) and type == "object" and ((.command // .cmd) | type | . == "object" or . == "array")
      then (.command // .cmd) else empty end' 2>/dev/null)"
  case "$TOOL" in
    Bash|exec_command|shell) case "$PAYLOAD" in
      *gh*pr*|*gh*api*pulls*) PR_BODY="$(printf '%s' "$PAYLOAD" | python3 "$(dirname "$0")/pr-body.py" 2>/dev/null)" || PR_BODY=null ;;
    esac ;;
    *pull_request_create|*create_pull_request|*pull_request_update|*pull_request_edit|*update_pull_request|*edit_pull_request)
      PR_BODY="$(printf '%s' "$PAYLOAD" | python3 "$(dirname "$0")/pr-body.py" 2>/dev/null)" || PR_BODY=null ;;
  esac
else
  if [ "$AGENT" = "antigravity" ]; then
    TERM_REASON="$(printf '%s' "$PAYLOAD" | jq -r '.terminationReason // empty' 2>/dev/null)"
    [ -z "$TERM_REASON" ] || [ "$TERM_REASON" = "NO_TOOL_CALL" ] || exit 0
  fi
  [ "$(printf '%s' "$PAYLOAD" | jq -r '.stop_hook_active // .continuationActive // false' 2>/dev/null)" = "true" ] && LIMITED=true
  . "$HOME/scripts/hooks/lib/delegate.sh"
  hook_is_delegate "$PAYLOAD" && LIMITED=true
  TEXT="$(printf '%s' "$PAYLOAD" | jq -r '.last_assistant_message // .prompt_response // empty' 2>/dev/null)"
  if [ -z "$TEXT" ] && [ "$AGENT" = "antigravity" ]; then
    TPATH="$(printf '%s' "$PAYLOAD" | jq -r '.transcriptPath // .transcript_path // empty' 2>/dev/null)"
    if [ -n "$TPATH" ] && [ -f "$TPATH" ]; then
      TEXT="$(jq -s -r '[.[] | select(.source == "MODEL" and .type == "PLANNER_RESPONSE" and has("content") and .content != "")] | last | .content // empty' "$TPATH" 2>/dev/null)"
    fi
  fi
  [ -n "$TEXT" ] || exit 0
  . "$HOME/scripts/hooks/lib/reply-cap-lib.sh"
  reply_is_suggestion "$TEXT" && exit 0
fi

# `when` gates read this session's knobs (agent-toggle --session), so load them.
IDS_TSV="$(printf '%s' "$PAYLOAD" | jq -r '[(.session_id // .conversationId // ""), (.agent_id // "")] | @tsv' 2>/dev/null)"
AGENT_SESSION_ID="$(printf '%s' "$IDS_TSV" | cut -f1)"
AGENT_SUB_ID="$(printf '%s' "$IDS_TSV" | cut -f2)"
export AGENT_SESSION_ID

# Tool reminders fire once per context: which reminders did this session+agent already show?
SEEN=""
. "$HOME/scripts/hooks/lib/rule-markers.sh"
if MARKDIR="$(rule_marker_dir "$AGENT_SESSION_ID" "${AGENT_SUB_ID:-main}")"; then
  SEEN="$(ls -1 "$MARKDIR" 2>/dev/null)"
else
  MARKDIR=""
fi
[ -r "$HOME/scripts/agent-hooks-env.sh" ] && . "$HOME/scripts/agent-hooks-env.sh"
# A bad registry drops only `when`-gated rules; never-merge-pr and kin still fire.
KNOB_LIST="$(jq -cs '.[0].knobs | arrays' "$KNOBS" 2>/dev/null)"
if [ -z "$KNOB_LIST" ]; then
  KNOB_LIST='[]'
  tell_rio "Some guard rules are off on $(hostname -s): ~/scripts/agent-knobs.json cannot be read, so the rules for unattended sessions do not apply."
fi

VERDICT="$(
  printf '%s' "$PAYLOAD" | jq -r \
    --slurpfile cfg "$RULES" --argjson knobs "$KNOB_LIST" \
    --argjson pr_body "$PR_BODY" \
    --arg input_override "$INPUT_OVERRIDE" --arg tool_override "$TOOL" --arg response_text "$TEXT" --argjson test_mode false --argjson limited "$LIMITED" --arg kind "$KIND" --arg seen "$SEEN" \
    -f "$(dirname "$0")/evaluate.jq" 2>&1
)" || fail_open "$VERDICT"
# Working again: a later break in this context is told again.
case "$SEEN" in *rules-check-broken*) rm -f "$MARKDIR/rules-check-broken" ;; esac

# Rule text may run over several lines; the decision and ids are on the first.
DECISION="$(printf '%s' "$VERDICT" | head -1 | cut -f1)"
IDS="$(printf '%s' "$VERDICT" | head -1 | cut -f2)"
MSG="$(printf '%s' "$VERDICT" | cut -f3-)"
case "$DECISION" in deny | remind) ;; none) exit 0 ;; *) fail_open "unreadable verdict: $VERDICT" ;; esac
[ -n "$MSG" ] || exit 0

# Mark the reminders about to be shown. A failed marker just means they show again.
# Antigravity PreToolUse has no non-permission reminder channel, so reminders are skipped there.
if [ "$KIND" = "tool" ] && [ "$DECISION" = "remind" ] && [ "$AGENT" != "antigravity" ] && [ -n "$MARKDIR" ]; then
  if mkdir -p -m 700 "$MARKDIR" 2>/dev/null; then
    for _id in $(printf '%s' "$IDS" | tr ',' ' '); do : > "$MARKDIR/$_id" 2>/dev/null; done
  fi
fi

if [ "$KIND" = "tool" ]; then
  if [ "$AGENT" = "antigravity" ]; then
    # Antigravity PreToolUse strict protojson: only decision/reason/permissionOverrides/overwrite.
    # Never emit decision="allow" for a soft remind: allow auto-grants tool permission.
    if [ "$DECISION" = "deny" ]; then
      jq -nc --arg r "[rule: $IDS] $MSG" '{decision:"deny", reason:$r}'
    fi
    exit 0
  fi
  # Claude/Codex PreToolUse. `allow` on a Claude remind is deliberate: it suppresses the
  # permission prompt so the nudge never turns into a question for Rio. Codex rejects
  # `allow` and drops the whole reminder, so it gets the text alone.
  if [ "$DECISION" = "deny" ]; then
    jq -n --arg r "[rule: $IDS] $MSG" '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny", permissionDecisionReason:$r}}'
  else
    jq -n --arg agent "$AGENT" --arg c "NUDGE (rule: $IDS; non-blocking, Rio was not asked): $MSG" \
      '{hookSpecificOutput:({hookEventName:"PreToolUse", additionalContext:$c}
        + if $agent == "codex" then {} else {permissionDecision:"allow"} end)}'
  fi
  exit 0
fi

if [ "$AGENT" = "antigravity" ]; then
  # Antigravity Stop strict protojson: exit 0 with decision="continue" to bounce.
  RETRY_NOTE="$(printf 'Open the retry with a `---` line and `\xf0\x9f\x94\x84 Revised reply:` so Rio can tell it apart from the bounced one, which the desktop app leaves on screen. Then stop again.')"
  jq -nc --arg r "Rule triggered ($IDS): $MSG
$RETRY_NOTE" '{decision:"continue", reason:$r}'
  exit 0
fi

# Stop. Exit 2 hands stderr back to the agent and makes it answer again.
# Verified on Claude and on Codex (Codex injects the stderr as a hook_prompt
# and continues the turn; seen in Codex sessions with reply-cap.sh, 2026-09-30).
printf 'Rule triggered (%s): %s\n' "$IDS" "$MSG" >&2
printf 'Open the retry with a `---` line and `\xf0\x9f\x94\x84 Revised reply:` so Rio can tell it apart from the bounced one, which the desktop app leaves on screen. Then stop again.\n' >&2
exit 2
