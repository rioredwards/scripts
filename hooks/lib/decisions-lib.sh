#!/bin/sh
# decisions-lib.sh: the shared client for OpenAI's Decisions API (/v1/decisions).
# decisions_ask is the predicate convenience wrapper. For choices and scores,
# pass the complete JSON request on stdin to decisions_request [MAX_SECS].
# It returns the original response on stdout or an error on stderr (exit 1).
# Agents: load the utils:decisions-api skill before judging what the API can do.
# Typical latency well under 1s. Shared by every hook that judges with
# it (attention-judge), so the key, endpoint, timeout and error
# handling live here once.
#
#   DECISIONS_URL   endpoint (default OpenAI; tests point it at a stub)
#   Every call counts against the daily cap in call-budget-lib.sh; past it the
#   call is not made and the result is an error naming the cap.
#
# decisions_ask INPUT QUESTIONS_JSON [MAX_SECS]
#   QUESTIONS_JSON: [{name, instructions}, ...] (sent as predicates)
#   Prints one JSON line: {"ms":N,"p":{name:probability,...},"refused":[name,...]}
#   or {"ms":N,"error":"why"}. A refused question has no probability; the
#   model declines a few inputs (about 1 in 25 in replays), so a
#   refusal is per input, not a broken API. A missing answer is an error.
# decisions_over RESULT THRESHOLDS_JSON
#   Prints `over <name,name>` (any answered question at or over its threshold),
#   else `refused <name,name>`, else `pass`; or `error <why>`. Each caller
#   decides what a refusal means.
set -u

. "$HOME/scripts/hooks/lib/call-budget-lib.sh"

DECISIONS_MODEL=gpt-6-luna
DECISIONS_URL="${DECISIONS_URL:-https://api.openai.com/v1/decisions}"

_decisions_ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }

decisions_request() {
  _d_over="$(call_budget_take decisions)" || { printf '%s\n' "$_d_over" >&2; return 1; }
  _d_key="$(keyfor OPENAI_API_KEY 2>/dev/null)" || { echo "keyfor OPENAI_API_KEY failed" >&2; return 1; }
  _d_resp="$(curl -sS --max-time "${1:-4}" -w '\n%{http_code}' "$DECISIONS_URL" \
    -H "Authorization: Bearer $_d_key" -H 'Content-Type: application/json' -d @- 2>&1)" || {
    printf '%s\n' "$_d_resp" | head -n 1 | cut -c1-120 >&2; return 1; }
  _d_code="$(printf '%s' "$_d_resp" | tail -n 1)"
  _d_json="$(printf '%s' "$_d_resp" | sed '$d')"
  if [ "$_d_code" != 200 ]; then
    printf 'HTTP %s %s\n' "$_d_code" "$(printf '%s' "$_d_json" | jq -r '.error.message // empty' 2>/dev/null | cut -c1-120)" >&2
    return 1
  fi
  printf '%s\n' "$_d_json"
}

decisions_ask() {
  _d_start="$(_decisions_ms)"
  _d_err() { jq -nc --arg e "$1" --argjson ms "$(( $(_decisions_ms) - _d_start ))" '{ms:$ms, error:$e}'; }
  _d_body="$(jq -n --arg m "$DECISIONS_MODEL" --arg i "$1" --argjson q "$2" \
    '{model:$m, input:$i, questions:($q | map({type:"predicate"} + .))}')"
  _d_json="$(printf '%s' "$_d_body" | decisions_request "${3:-4}" 2>&1)" || { _d_err "$_d_json"; return; }
  _d_ms=$(( $(_decisions_ms) - _d_start ))
  printf '%s' "$_d_json" | jq -c --argjson ms "$_d_ms" --argjson q "$2" '
    (.answers // []) as $a
    | if ($a | length) != ($q | length) then {ms:$ms, error:"expected \($q | length) answers, got \($a | length)"}
      else {ms:$ms, p:($a | map(select(.type == "predicate") | {(.name):.probability}) | add // {}),
            refused:($a | map(select(.type != "predicate") | .name))} end' 2>/dev/null \
    || _d_err "unreadable response"
}

decisions_over() {
  printf '%s' "$1" | jq -r --argjson t "$2" '
    if .error then "error " + .error
    else [.p | to_entries[] | select(.value >= $t[.key]) | .key] as $hit
      | if ($hit | length) > 0 then "over " + ($hit | join(","))
        elif ((.refused // []) | length) > 0 then "refused " + (.refused | join(","))
        else "pass" end
    end' 2>/dev/null || echo "error unreadable result"
}
