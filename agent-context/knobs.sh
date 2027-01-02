#!/usr/bin/env bash
# Session knobs: what Rio set for this session (attention, quality, appetite,
# tokens, reply cap) and what each value means, so the agent acts on it.
#
#   knobs.sh               the knob lines (SessionStart, via providers/30-knobs.sh)
#   knobs.sh --hook        UserPromptSubmit hook JSON, only when they changed since
#                          last injected, so a mid-session dropdown change lands on
#                          the next prompt and an unchanged one costs nothing
#   knobs.sh --antigravity Antigravity PreInvocation JSON (invocationNum == 0),
#                          only when knobs changed since last injected
#
# Values come through the same loader the enforcing hooks use; AGENT_SESSION_ID
# (from the hook payload) selects this session's layer. Meanings come from
# agent-knobs.json, so the band, the CLI and the agent read one source.
# tokens=auto resolves from weekly Claude usage pace (usage-pace) to generous
# or normal, never frugal; Codex sessions keep plain auto, Claude's limits are not theirs.

set -euo pipefail

mode="${1:-}"
case "$mode" in ''|--hook|--antigravity) ;; *) echo "knobs.sh: unknown flag: $mode" >&2; exit 1 ;; esac
# Exit 2 would block Rio's prompt (jq exits 2 on a missing file): fail with 1.
if [ "$mode" = --hook ] || [ "$mode" = --antigravity ]; then trap 'exit 1' ERR; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
stamps="$HOME/.cache/agent-knobs"

is_antigravity=0
if [ "$mode" = --hook ] || [ "$mode" = --antigravity ]; then
  payload="$(cat)"
  if [ "$mode" = --antigravity ] || [ "$(printf '%s' "$payload" | jq -r 'has("conversationId")' 2>/dev/null || true)" = "true" ]; then
    is_antigravity=1
    inv_num="$(printf '%s' "$payload" | jq -r '.invocationNum // 0' 2>/dev/null || echo 0)"
    case "$inv_num" in ''|*[!0-9]*) inv_num=0 ;; esac
    [ "$inv_num" -gt 0 ] && exit 0
  fi
  AGENT_SESSION_ID="$(printf '%s' "$payload" | jq -r '.session_id // .conversationId // empty')"
  AGENT_TRANSCRIPT_PATH="$(printf '%s' "$payload" | jq -r '.transcript_path // .transcriptPath // empty')"
  export AGENT_SESSION_ID AGENT_TRANSCRIPT_PATH
fi

# shellcheck source=/dev/null
. "$root/hooks/lib/reply-cap-lib.sh"
if cap="$(reply_cap_value)" && spoken_cap="$(reply_spoken_cap)" && [ "$spoken_cap" -lt "$cap" ]; then
  echo_cap="Reply cap: $spoken_cap words for your answer. Rio is talking to you through Agent Bar, which reads your reply aloud word for word; he may be away from the screen. Three parts, with a blank line between them:
1. Anything critical, in a paragraph starting 🚨, and any decision only he can make, in a paragraph starting ❓ with its \`Why you:\`, your pick and the alternatives. Always say these; they do not count toward the cap. Critical means it can't wait until he is back at a screen; name other risks in part 3.
2. The answer, in plain spoken sentences. No code, tables or lists unless he asks.
3. Only if you left something out that he may want: a last line of 12 words or fewer naming it, like \`Also: two risks and the ticket list.\` Name real topics, never just \"more details\".
A hook bounces an answer over the cap, and any reply over $cap."
elif cap="$(reply_cap_value)"; then
  echo_cap="Reply cap: $cap prose words (fenced code excluded), $SHORT_ASK_CAP when Rio's prompt is $SHORT_ASK_WORDS words or fewer. A hook bounces anything over."
else
  echo_cap="Reply cap: off. No hook enforcement right now, stay brief anyway."
fi

# shellcheck source=/dev/null
. "$HOME/scripts/agent-hooks-env.sh"
pace="" pace_err=""
if [ "$is_antigravity" -eq 0 ] && [ "${AGENT_HOOK_CLIENT:-}" != "antigravity" ]; then
  case "${AGENT_TRANSCRIPT_PATH:-}" in
    */.codex/*|*/antigravity*|*/.gemini/*) ;;
    *) pace="$("$root/usage-pace" 2>&1)" || { pace_err="${pace#usage-pace: }"; pace=""; } ;;
  esac
fi
knobs="$(jq -r --arg pace "$pace" --arg err "$pace_err" '
  ($pace | split("\t")) as [$lvl, $why]
  | .knobs[] | select(.session and .name != "reply-cap")
  | ((env[.key] // "") | if . == "" then null else . end) as $set
  | ($set // .default) as $v
  | if .name == "tokens" and $v == "auto" and $lvl then "- tokens: auto → \($lvl) (\($why)). \(.options[$lvl])"
    elif .name == "tokens" and $v == "auto" and $err != "" then "- tokens: auto (no usage pace: \($err)). \(.options.auto)"
    else "- \(.name): \($v). \(.options[$v] // "Unknown value: agent-knobs.json gives it no meaning, ask Rio.")" end
' "$root/agent-knobs.json")"

out="$echo_cap
Session knobs (Rio's picks for this session; any value but auto settles that choice, never re-ask):
$knobs"

if [[ "${AGENT_CODEX_ONLY_UNTIL:-}" =~ ^[1-9][0-9]{0,9}$ ]] &&
  [ "$(date +%s)" -lt "$AGENT_CODEX_ONLY_UNTIL" ]; then
  cutoff="$(TZ=America/Los_Angeles date -r "$AGENT_CODEX_ONLY_UNTIL" '+%Y-%m-%d %H:%M %Z')"
  out="$out
Provider routing: Use Codex for all new agent work, including independent reviews, before $cutoff because Claude reached its usage limit. Resume normal routing at that time."
fi

# Remember what this session was last told, minus the pace numbers: a new
# level re-injects, a usage percent ticking up does not. No session id (a
# manual run) means nothing to remember.
key="$(printf '%s' "$out" | sed -E '/^- tokens: auto/ s/ \([^)]*\)//')"
stamp=""
case "${AGENT_SESSION_ID:-}" in
  ''|*[!A-Za-z0-9_-]*) ;;
  *) stamp="$stamps/$AGENT_SESSION_ID" ;;
esac

if [ "$mode" = --hook ] || [ "$mode" = --antigravity ]; then
  [ -n "$stamp" ] || exit 0
  [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$key" ] && exit 0
  mkdir -p "$stamps" && printf '%s' "$key" > "$stamp"
  find "$stamps" -type f -mtime +30 -delete 2>/dev/null || true
  if [ "$is_antigravity" -eq 1 ]; then
    jq -nc --arg c "Session settings changed (replaces earlier knobs and provider routing):
$out" '{injectSteps:[{systemMessage:{systemMessage:$c}}]}'
  else
    jq -nc --arg c "Session settings changed (replaces earlier knobs and provider routing):
$out" '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$c}}'
  fi
else
  [ -z "$stamp" ] || { mkdir -p "$stamps" && printf '%s' "$key" > "$stamp"; }
  echo "$out"
fi
