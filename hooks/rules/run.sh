#!/bin/sh
# run.sh: one hook that enforces every rule in rules.json.
#
# PILOT. The bet: Rio's guard hooks (the retired rm-guard, issue-skill-guard, reply-cap,
# loop-reminder) are all the same 30 lines of jq plumbing with a different
# regex and a different sentence. If that is true, a new rule should be a
# JSON entry, not a new script.
#
#   usage:  run.sh <tool|response> [claude|codex]     payload on stdin
#
#   tool      -> Claude PreToolUse. Can remind or deny.
#   response  -> Claude/Codex Stop. Can remind (bounces the reply back).
#
# Tool `remind` rules fire once per context: a marker per (session, agent or main, rule)
# in lib/rule-markers.sh; compact-reanchor.sh clears them. `deny` always fires.
#
# Fails OPEN everywhere. A broken rules file must never wedge an agent: that
# is the one place Rio's fail-fast-and-loud rule is the wrong call, because the
# blast radius is every tool call on the machine. `validate.sh` is where a bad
# rule is supposed to fail loudly, before it ships.
set -u

KIND="${1:-}"
AGENT="${2:-claude}"
RULES="${AGENT_RULES_FILE:-$HOME/scripts/hooks/rules/rules.json}"
KNOBS="${AGENT_KNOBS_FILE:-$(dirname "$0")/../../agent-knobs.json}"

[ "$KIND" = "tool" ] || [ "$KIND" = "response" ] || exit 0
[ -r "$RULES" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

PAYLOAD="$(cat)"
[ -n "$PAYLOAD" ] || exit 0

# Patch helpers shared by the jq calls below. A Codex apply_patch carries its patch as a
# bare string or as .command, .input or .patch; only added lines are text being written.
JQ_PATCH='
  def patchstrip:
    if type == "string" then
      split("\n") | map(select(startswith("-") or startswith(" ") or startswith("*** ") or startswith("@@") | not)) | join("\n")
    elif type == "array" then map(patchstrip)
    else . end;
  def patchtext:
    if type == "string" then .
    elif type == "array" then map(select(type == "string")) | join("\n")
    elif type == "object" then (.command // .input // .patch // .cmd // "") | patchtext
    else "" end;
'

TOOL=""; INPUT=""; CONTENT=""; TEXT=""; LIMITED=false; PATHS='[]'
if [ "$KIND" = "tool" ]; then
  TOOL="$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // empty' 2>/dev/null)"
  # Preserve the legacy command/path projection for existing rules.
  INPUT="$(printf '%s' "$PAYLOAD" | jq -r --arg tool "$TOOL" "$JQ_PATCH"'
    .tool_input
    | if ($tool | test("(^|[._])apply_patch$")) then patchtext | patchstrip
      elif type == "object" then
        (.command // .cmd // (del(.file_path, .notebook_path) | tostring))
      else (. // "" | tostring) end
  ' 2>/dev/null)"
  # Whole input for content rules; only known existing-content fields are exempt.
  CONTENT="$(printf '%s' "$PAYLOAD" | jq -r --arg tool "$TOOL" "$JQ_PATCH"'
    .tool_input
    | if $tool == "Edit" and type == "object" then del(.old_string)
      elif $tool == "MultiEdit" and type == "object" then del(.edits[]?.old_string)
      elif ($tool | test("(^|[._])apply_patch$")) then
        if type == "object" then
          if has("input") then .input |= patchstrip
          elif has("patch") then .patch |= patchstrip
          elif has("command") then .command |= patchstrip else . end
        else patchstrip end
      else . end
    | if . == null then "" elif type == "string" then . else tostring end
  ' 2>/dev/null)"
  # The files this call writes, for `match.path`: file tools by their path key, apply_patch by
  # the file headers of its patch. The one definition of "a write tool" (shell writes: not yet).
  PATHS="$(printf '%s' "$PAYLOAD" | jq -c --arg tool "$TOOL" "$JQ_PATCH"'
    [ if ($tool | test("(^|[._])apply_patch$")) then
        (.tool_input | patchtext | split("\n")[]
         | capture("^\\*\\*\\* (?:Add File|Update File|Delete File|Move to): (?<p>.+?)\\s*$")? | .p)
      elif ($tool | test("^(Edit|Write|MultiEdit|NotebookEdit)$")) then
        (.tool_input | objects | (.file_path // .notebook_path) | strings | select(. != ""))
      else empty end ]
  ' 2>/dev/null)"
  [ -n "$PATHS" ] || PATHS='[]'
  [ -n "$TOOL" ] || exit 0
else
  # Ordinary response rules skip rewrites/delegates; scope=all rules still run.
  [ "$(printf '%s' "$PAYLOAD" | jq -r '.stop_hook_active // false' 2>/dev/null)" = "true" ] && LIMITED=true
  . "$HOME/scripts/hooks/lib/delegate.sh"
  hook_is_delegate "$PAYLOAD" && LIMITED=true
  TEXT="$(printf '%s' "$PAYLOAD" | jq -r '.last_assistant_message // empty' 2>/dev/null)"
  [ -n "$TEXT" ] || exit 0
  . "$HOME/scripts/hooks/lib/reply-cap-lib.sh"
  reply_is_suggestion "$TEXT" && exit 0
fi

# `when` gates read this session's knobs (agent-toggle --session), so load them.
IDS_TSV="$(printf '%s' "$PAYLOAD" | jq -r '[(.session_id // ""), (.agent_id // "")] | @tsv' 2>/dev/null)"
AGENT_SESSION_ID="$(printf '%s' "$IDS_TSV" | cut -f1)"
AGENT_SUB_ID="$(printf '%s' "$IDS_TSV" | cut -f2)"
export AGENT_SESSION_ID

# Tool reminders fire once per context: which reminders did this session+agent already show?
MARKDIR=""; SEEN=""
if [ "$KIND" = "tool" ]; then
  . "$HOME/scripts/hooks/lib/rule-markers.sh"
  if MARKDIR="$(rule_marker_dir "$AGENT_SESSION_ID" "${AGENT_SUB_ID:-main}")"; then
    SEEN="$(ls -1 "$MARKDIR" 2>/dev/null)"
  else
    MARKDIR=""
  fi
fi
[ -r "$HOME/scripts/agent-hooks-env.sh" ] && . "$HOME/scripts/agent-hooks-env.sh"
# A bad registry drops only `when`-gated rules; never-merge-pr and kin still fire.
KNOB_LIST="$(jq -cs '.[0].knobs | arrays' "$KNOBS" 2>/dev/null)"
[ -n "$KNOB_LIST" ] || KNOB_LIST='[]'

VERDICT="$(
  printf '%s' '{}' | jq -r \
    --slurpfile cfg "$RULES" --argjson knobs "$KNOB_LIST" \
    --argjson limited "$LIMITED" --arg kind "$KIND" --arg tool "$TOOL" --arg input "$INPUT" --arg content "$CONTENT" --arg text "$TEXT" \
    --argjson paths "$PATHS" --arg seen "$SEEN" '
  def m($re; $subject):
    if (($re // "") == "") then true else ($subject | test($re)) end;

  # `match.path` matches when any path this call writes matches.
  def mp($re): if (($re // "") == "") then true else any($paths[]; test($re)) end;

  def subject($r): if $kind != "tool" then $text
    elif $r.match.content != null then $content
    elif $r.match.path != null then ($paths | join("\n"))
    else $input end;

  def hit($r):
    (if $kind == "tool"
     then m($r.match.tool; $tool) and mp($r.match.path) and m($r.match.input; $input) and m($r.match.content; $content)
     else m($r.match.text; $text) end)
    and (($r.unless // "") == "" or (subject($r) | test($r.unless) | not));

  # a knob value as hooks see it: this session, else machine, else its default
  def knob($n): first($knobs[] | select(.name == $n)) as $k
    | (env[$k.key] // "") | if . == "" then ($k.default // "") else . end;

  [ (($cfg[0].rules) // [])[]
    | select(.on == $kind)
    | select(.when == null or (knob(.when.knob) as $v | .when.in | index($v)) != null)
    | select(($limited | not) or .scope == "all")
    | select(. as $r | $kind != "tool" or $r.do != "remind" or (($seen | split("\n") | index($r.id)) == null))
    | select(hit(.)) ]                      as $fired
  | ($fired | map(select(.do == "deny")))   as $denies
  | if ($fired | length) == 0 then "none\t\t"
    elif ($denies | length) > 0 and $kind == "tool"
      then "deny\t" + ($denies[0].id) + "\t" + ($denies[0].text)
    else "remind\t"
      + ($fired | map(.id) | join(","))  + "\t"
      + ($fired | map(.text) | join(" "))
    end
' 2>/dev/null
)" || exit 0

DECISION="$(printf '%s' "$VERDICT" | cut -f1)"
IDS="$(printf '%s' "$VERDICT" | cut -f2)"
MSG="$(printf '%s' "$VERDICT" | cut -f3-)"
[ "$DECISION" = "deny" ] || [ "$DECISION" = "remind" ] || exit 0
[ -n "$MSG" ] || exit 0

# Mark the reminders about to be shown. A failed marker just means they show again.
if [ "$KIND" = "tool" ] && [ "$DECISION" = "remind" ] && [ -n "$MARKDIR" ]; then
  if mkdir -p -m 700 "$MARKDIR" 2>/dev/null; then
    for _id in $(printf '%s' "$IDS" | tr ',' ' '); do : > "$MARKDIR/$_id" 2>/dev/null; done
  fi
fi

if [ "$KIND" = "tool" ]; then
  # Claude PreToolUse. `allow` on a remind is deliberate: it suppresses the
  # permission prompt so the nudge never turns into a question for Rio.
  if [ "$DECISION" = "deny" ]; then
    jq -n --arg r "[rule: $IDS] $MSG" '{hookSpecificOutput:{hookEventName:"PreToolUse",
      permissionDecision:"deny", permissionDecisionReason:$r}}'
  else
    jq -n --arg c "NUDGE (rule: $IDS; non-blocking, Rio was not asked): $MSG" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",
        permissionDecision:"allow", additionalContext:$c}}'
  fi
  exit 0
fi

# Stop. Exit 2 hands stderr back to the agent and makes it answer again.
# Verified on Claude and on Codex (Codex injects the stderr as a hook_prompt
# and continues the turn; seen in Codex sessions with reply-cap.sh, 2026-09-30).
printf 'Rule triggered (%s): %s\n' "$IDS" "$MSG" >&2
printf 'Open the retry with a `---` line and `\xf0\x9f\x94\x84 Revised reply:` so Rio can tell it apart from the bounced one, which the desktop app leaves on screen. Then stop again.\n' >&2
exit 2
