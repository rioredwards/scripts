#!/bin/sh
# reply-cap-lib.sh: shared brains for the reply-length cap, and the Stop
# plumbing every reply reviewer shares (reply_for_review, reply_once).
#
# Two hooks need the same answer to one question: "is this reply about to be
# bounced for length?" reply-cap.sh asks so it can block. The turn-end
# adapter asks so it can skip a turn that is about to be rewritten: otherwise
# a bounced reply costs Rio two phone texts, two audio clips and two summarizer
# runs, which is exactly why the cap got removed the first time.
#
# Stateless on purpose. Both hooks compute the same predicate from the same
# payload, so there is no marker file to coordinate, no ordering requirement,
# and nothing to clean up when a turn dies mid-flight.
#
#   AGENT_REPLY_MAX_WORDS   word cap, or `off` to disable (default 200)
#
# Short asks get a tighter cap: a prompt of SHORT_ASK_WORDS or fewer caps the
# reply at SHORT_ASK_CAP (A11, 2026-10-13), because near-200-word answers to
# one-line questions kept overwhelming Rio (L-0033 audit, 10-09).
set -u

SHORT_ASK_WORDS=8
SHORT_ASK_CAP=80

_reply_is_antigravity() {
  printf '%s' "$1" | jq -e 'has("conversationId") or has("continuationActive") or has("terminationReason")' >/dev/null 2>&1
}

_reply_antigravity_text() {
  _rt_path="$(printf '%s' "$1" | jq -r '.transcriptPath // .transcript_path // empty' 2>/dev/null)"
  if [ -n "$_rt_path" ] && [ -f "$_rt_path" ]; then
    jq -sr '[.[] | select(.source == "MODEL" and .type == "PLANNER_RESPONSE" and has("content") and .content != "")] | last | .content // empty' "$_rt_path" 2>/dev/null
  else
    printf '%s' "$1" | jq -r '.last_assistant_message // .prompt_response // empty' 2>/dev/null
  fi
}

# Rio's latest prompt from a Claude, Codex, or Antigravity transcript, newest first. Prints
# nothing when the newest prompt is wrapper text (skill/command invocations,
# injected context), so those never count as short asks. Pass `commands` as $2
# to get a slash command as `/name args` instead (the attention judge needs
# what Rio asked for, and most of his asks are commands).
reply_last_prompt() {
  if _reply_is_antigravity "$1"; then
    printf '%s' "$1" | jq -r '
      (.lastUserInput // empty)
      | gsub("<(t3_code_instructions|runtime_info|ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>[\\s\\S]*?</(t3_code_instructions|runtime_info|ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>"; "")
      | gsub("</?(USER_REQUEST|user_request)>"; "")
      | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")
    ' 2>/dev/null | awk '/^[[:space:]]*</{next} 1'
    return 0
  fi
  _t="$(printf '%s' "$1" | jq -r '.transcript_path // empty' 2>/dev/null)"
  [ -f "$_t" ] || return 0
  tail -r "$_t" 2>/dev/null | jq -rc --arg cmds "${2:-}" '
    if .type=="response_item" and .payload.type=="message" and .payload.role=="user" then
      (.payload.content // [] | map(select(.type=="input_text") | .text) | join(" "))
      | select(test("^\\s*(<|# AGENTS\\.md instructions)") | not)
      | "U\t" + gsub("\\s+"; " ")
    elif .type=="user" and (.isMeta // false | not) and (.isCompactSummary // false | not) then
      (.message.content // empty)
      | (if type=="string" then . else (map(select(.type=="text") | .text) | join(" ")) end)
      | select(. != "")
      | sub("^\\s*<!-- reply -->"; "")
      | select(test("^\\s*\\[Request interrupted") | not)
      | if $cmds == "commands" and test("<command-name>") then
          (capture("<command-name>(?<n>[^<]*)</command-name>").n) + " "
          + (try capture("<command-args>(?<a>[\\s\\S]*?)</command-args>").a catch "")
        else . end
      | "U\t" + gsub("\\s+"; " ")
    else empty end
  ' 2>/dev/null | head -n 1 | cut -f2- | awk '/^[[:space:]]*</{next} 1'
}

# Codex fires Stop for its prompt-suggestion pass too; the "reply" is a JSON
# suggestion Rio never reads as a message.
reply_is_suggestion() {
  printf '%s' "$1" | grep -Eq '^[[:space:]]*\{"suggestion":'
}

# Shared plumbing for Stop-time reviewers (attention-judge). Each
# keeps its own question, verdict and log; these two answer "should a reviewer
# look at this reply at all?" and "has another caller already asked?".

# Prints the final reply a reviewer should judge, or fails to mean skip: a
# delegate (Rio never reads it), the retry after any bounce (stop_hook_active,
# so a reviewer never loops), an empty reply, or a Codex prompt suggestion.
reply_for_review() {
  . "$HOME/scripts/hooks/lib/delegate.sh"
  hook_is_delegate "$1" && return 1
  [ "$(printf '%s' "$1" | jq -r '.stop_hook_active // false')" = true ] && return 1
  _rr="$(printf '%s' "$1" | jq -r '.last_assistant_message // empty')"
  [ -n "$_rr" ] || return 1
  reply_is_suggestion "$_rr" && return 1
  printf '%s' "$_rr"
}

# reply_once NAME SESSION REPLY WAIT_SECS CMD...: run CMD once per reply and
# print its output to every caller. A model verdict is not repeatable, so the
# first caller stores it and the rest (the turn-end probe, the real Stop run)
# wait up to WAIT_SECS and read it: one model call, one answer. Fails when
# the answer never arrived. State lives in $TMPDIR/NAME, cleared after a day.
reply_once() {
  _ro_dir="${TMPDIR:-/tmp}/$1"; _ro_wait="$4"
  mkdir -p "$_ro_dir"
  find "$_ro_dir" -mindepth 1 -mtime +1 -delete 2>/dev/null
  _ro_out="$_ro_dir/$(printf '%s\n%s' "$2" "$3" | shasum -a 256 | cut -c1-32)"
  shift 4
  if mkdir "$_ro_out.lock" 2>/dev/null; then
    "$@" > "$_ro_out.tmp"
    mv "$_ro_out.tmp" "$_ro_out"
  else
    _ro_n=0
    while [ ! -f "$_ro_out" ] && [ "$_ro_n" -lt $((_ro_wait * 10)) ]; do sleep 0.1; _ro_n=$((_ro_n + 1)); done
  fi
  [ -f "$_ro_out" ] && cat "$_ro_out"
}

# The cap, or empty when disabled / nonsense / jq missing.
reply_cap_value() {
  [ -f "$HOME/scripts/agent-hooks-env.sh" ] && . "$HOME/scripts/agent-hooks-env.sh"
  cap="${AGENT_REPLY_MAX_WORDS:-200}"
  [ "$cap" = "off" ] && return 1
  case "$cap" in ''|*[!0-9]*) return 1 ;; esac
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$cap"
}

# The cap for a reply Rio will hear through Agent Bar, which reads it aloud word for
# word: one word under the limit where turn-end/dispatch skips the summarizer, so change
# both together. Fails when his latest message came from anywhere else, or the narration
# length has no word limit. An agent's message is not his, so a worker reporting back keeps
# the channel he last used.
#
# The transcript looks the same either way; only T3's database tells them apart, by the
# `agent-bar:` message id that agent-bar's server/lib/desks.js sends. No database, or a
# session T3 does not run, means not Agent Bar.
reply_spoken_cap() {
  . "$HOME/scripts/agent-hooks-env.sh"
  case "${AGENT_NARRATE_DEPTH:-}" in
    tiny) _sc_cap=19 ;;
    brief) _sc_cap=49 ;;
    *) return 1 ;;
  esac
  case "${AGENT_SESSION_ID:-}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  _sc_db="$HOME/.t3/userdata/statev2.sqlite"
  [ -f "$_sc_db" ] || return 1
  _sc_hit="$(sqlite3 -readonly -cmd '.timeout 1000' "$_sc_db" "
    SELECT message_id LIKE 'agent-bar:%'
      FROM orchestration_v2_projection_messages
     WHERE thread_id IN (
             SELECT thread_id FROM orchestration_v2_projection_provider_threads
              WHERE json_extract(payload_json, '\$.nativeThreadRef.nativeId') = '$AGENT_SESSION_ID')
       AND role = 'user'
       AND json_extract(payload_json, '\$.createdBy') = 'user'
       AND json_extract(payload_json, '\$.scheduledTaskId') IS NULL
     ORDER BY created_at DESC LIMIT 1")" || {
    echo "reply-cap: T3's database did not say where Rio's message came from" >&2
    return 1
  }
  [ "$_sc_hit" = 1 ] || return 1
  printf '%s' "$_sc_cap"
}

# Prose words in a reply. Fenced code blocks and markdown table rows are
# excluded: Rio wants structured output, and the cap prices prose only (L-0063).
reply_prose_words() {
  printf '%s\n' "$1" | awk '/^[[:space:]]*```/{f=!f; next} f{next} /^[[:space:]]*\|/{next} 1' | wc -w | tr -d ' '
}

# True when this reply will be bounced: over cap, and not already the rewrite.
# stdin-free: pass the raw hook payload as $1.
reply_will_bounce() {
  payload="$1"

  # The cap prices Rio's reading time. A delegate's reply is another agent's
  # input, not Rio's reading: it must arrive whole.
  . "$HOME/scripts/hooks/lib/delegate.sh"
  hook_is_delegate "$payload" && return 1

  # This session's cap, when Rio set one for it (agent-toggle --session).
  AGENT_SESSION_ID="$(printf '%s' "$payload" | jq -r '.session_id // .conversationId // empty' 2>/dev/null)"
  export AGENT_SESSION_ID
  cap="$(reply_cap_value)" || return 1
  REPLY_SHORT_ASK=0
  full_cap="$cap"
  prompt="$(reply_last_prompt "$payload")"
  if [ -n "$prompt" ] && [ "$SHORT_ASK_CAP" -lt "$cap" ] \
     && [ "$(printf '%s' "$prompt" | wc -w | tr -d ' ')" -le "$SHORT_ASK_WORDS" ]; then
    cap="$SHORT_ASK_CAP"
    REPLY_SHORT_ASK=1
  fi

  # No cap hook registered means nobody will ask for a rewrite, so callers must
  # not skip work waiting on one that never comes.
  if _reply_is_antigravity "$payload"; then
    grep -q 'reply-cap' "$HOME/.gemini/config/hooks.json" 2>/dev/null || return 1
    _term="$(printf '%s' "$payload" | jq -r '.terminationReason // "NO_TOOL_CALL"' 2>/dev/null)"
    [ "$_term" = "NO_TOOL_CALL" ] || return 1
    [ "$(printf '%s' "$payload" | jq -r '.continuationActive // false')" = "true" ] && return 1
    reply="$(_reply_antigravity_text "$payload")"
  else
    grep -q 'reply-cap' "$HOME/.claude/settings.json" "$HOME/.codex/hooks.json" 2>/dev/null || return 1
    # Already bounced once this turn: the cap lets it through, so does everyone.
    [ "$(printf '%s' "$payload" | jq -r '.stop_hook_active // false')" = "true" ] && return 1
    reply="$(printf '%s' "$payload" | jq -r '.last_assistant_message // empty')"
  fi
  [ -n "$reply" ] || return 1

  words="$(reply_prose_words "$reply")"
  REPLY_SPOKEN=0
  # The spoken cap prices only the answer. The whole reply keeps the normal cap, even on a
  # short ask, so there is always room for what Rio must hear.
  if spoken_cap="$(reply_spoken_cap)" && [ "$spoken_cap" -lt "$full_cap" ]; then
    REPLY_SHORT_ASK=0
    cap="$full_cap"
    answer="$(reply_prose_words "$(printf '%s' "$reply" | "$HOME/scripts/narration-answer")")"
    if [ "$answer" -gt "$spoken_cap" ]; then
      cap="$spoken_cap"
      words="$answer"
      REPLY_SPOKEN=1
    fi
  fi
  [ "$words" -gt "$cap" ] || return 1

  REPLY_WORDS="$words"
  REPLY_CAP="$cap"
  return 0
}

# --- rules.json response rules -----------------------------------------------
#
# `hooks/rules/run.sh response` bounces a reply that trips an `on: response`
# rule. It is a second reason a turn gets rewritten, so it needs the same
# skip-this-pass treatment the length cap gets.

# True when a response rule will bounce this reply. Delegates to run.sh instead
# of re-reading rules.json, so the matching logic lives in exactly one place and
# cannot drift from what actually fires.
reply_rules_will_bounce() {
  payload="$1"
  runner="${AGENT_RULES_RUNNER:-$HOME/scripts/hooks/rules/run.sh}"
  [ -r "$runner" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1

  # Not registered on Stop means nobody will ask for a rewrite, so callers must
  # not skip work waiting on one that never comes. Same guard as the cap's.
  if _reply_is_antigravity "$payload"; then
    grep -qE 'rules/run\.sh.*response' "$HOME/.gemini/config/hooks.json" 2>/dev/null || return 1
    _out="$(printf '%s' "$payload" | sh "$runner" response antigravity 2>/dev/null)"
    printf '%s' "$_out" | jq -e '.decision == "continue"' >/dev/null 2>&1
    return $?
  fi

  registered=1
  for f in "$HOME/.claude/settings.json" "$HOME/.codex/hooks.json"; do
    jq -e '[.hooks.Stop[]?.hooks[]?.command] | any(test("rules/run\\.sh.*response"))' \
      "$f" >/dev/null 2>&1 && { registered=0; break; }
  done
  [ "$registered" -eq 0 ] || return 1

  # run.sh exits 2 exactly when it bounces, and already returns 0 on the
  # rewrite pass (stop_hook_active), so no second guard is needed here.
  printf '%s' "$payload" | sh "$runner" response >/dev/null 2>&1
  [ "$?" -eq 2 ]
}

# True when this reply is about to be rewritten for ANY reason: over the length
# cap or tripping a response rule.
# This is the predicate a hook with real side effects wants; `reply_will_bounce`
# alone covers only one of the reasons.
reply_will_be_rewritten() {
  reply_will_bounce "$1" && return 0
  reply_rules_will_bounce "$1"
}
