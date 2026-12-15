#!/usr/bin/env bash
# Behavioural tests for Antigravity hook adapters:
#   - hooks/rules/run.sh <tool|response> antigravity
#   - hooks/lib/hooklog (camelCase payload + Antigravity outputs)
#   - hooks/lib/delegate.sh (transcriptPath + Antigravity subagent / T3 delegate)
#   - agent-context/emit.sh, seat.sh, knobs.sh (--antigravity & auto-detect)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

HOME="$tmp"; export HOME
TMPDIR="$tmp"; export TMPDIR
AGENT_RULES_STATE_DIR="$tmp/markers"; export AGENT_RULES_STATE_DIR
ln -s "$root" "$tmp/scripts"
mkdir -p "$tmp/.gemini/config" "$tmp/.local/state/agent-hooks"
cat > "$tmp/.gemini/config/hooks.json" <<'EOF'
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"reply-cap.sh --antigravity"},{"type":"command","command":"rules/run.sh response antigravity"}]}]}}
EOF
AGENT_HOOKS_PROFILE="$tmp/profile.sh"; export AGENT_HOOKS_PROFILE
echo 'export AGENT_REPLY_MAX_WORDS=200' > "$AGENT_HOOKS_PROFILE"
unset AGENT_SESSION_ID AGENT_REPLY_MAX_WORDS AGENT_ATTENTION AGENT_DELEGATE AGENT_HOOK_CLIENT 2>/dev/null || true

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', want '$3'"; fi
}

assert_has() {
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing '$3' in '$2'" ;;
  esac
}

assert_empty() {
  if [ -z "$2" ]; then ok "$1"; else bad "$1" "expected empty, got '$2'"; fi
}

RUN="$root/hooks/rules/run.sh"
HOOKLOG="$root/hooks/lib/hooklog"
EMIT="$root/agent-context/emit.sh"
SEAT="$root/agent-context/seat.sh"
KNOBS="$root/agent-context/knobs.sh"

# --- 1. rules/run.sh tool antigravity ---

# Deny on run_command (gh pr merge)
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t1","name":"run_command","args":{"CommandLine":"gh pr merge 123"}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh tool deny decision" "$(printf '%s' "$out" | jq -r '.decision')" "deny"
assert_has "run.sh tool deny reason" "$(printf '%s' "$out" | jq -r '.reason')" "[rule: never-merge-pr]"
assert_eq "run.sh tool deny strict keys" "$(printf '%s' "$out" | jq -c 'keys | sort')" '["decision","reason"]'

# Remind on run_command (rm -> prefer-trash) must NOT emit decision="allow" (would grant permission)
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t2","name":"run_command","args":{"CommandLine":"rm /tmp/foo"}}}' \
  | sh "$RUN" tool antigravity)"
assert_empty "run.sh tool remind does not emit allow" "$out"

# Clean allow on run_command
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t4","name":"run_command","args":{"CommandLine":"ls -la"}}}' \
  | sh "$RUN" tool antigravity)"
assert_empty "run.sh tool clean allow" "$out"

# write_file deny (em dash)
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t5","name":"write_file","args":{"Path":"/tmp/a.md","Content":"hello — world"}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh write_file em-dash deny" "$(printf '%s' "$out" | jq -r '.decision')" "deny"
assert_has "run.sh write_file em-dash rule" "$(printf '%s' "$out" | jq -r '.reason')" "[rule: no-em-dash-files]"

# edit_file: removing em-dash (only in Target) allowed; adding em-dash (in Replacement) denied
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t6","name":"edit_file","args":{"Path":"/tmp/a.md","Target":"hello — world","Replacement":"hello - world"}}}' \
  | sh "$RUN" tool antigravity)"
assert_empty "run.sh edit_file remove em-dash allowed" "$out"

out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t7","name":"edit_file","args":{"Path":"/tmp/a.md","Target":"hello - world","Replacement":"hello — world"}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh edit_file add em-dash denied" "$(printf '%s' "$out" | jq -r '.decision')" "deny"

# edit_file with Edits array (MultiEdit normalization)
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t8","name":"edit_file","args":{"Path":"/tmp/a.md","Edits":[{"Target":"old — text","Replacement":"new - text"}]}}}' \
  | sh "$RUN" tool antigravity)"
assert_empty "run.sh edit_file Edits remove em-dash allowed" "$out"

out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t9","name":"edit_file","args":{"Path":"/tmp/a.md","Edits":[{"Target":"old","Replacement":"new — text"}]}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh edit_file Edits add em-dash denied" "$(printf '%s' "$out" | jq -r '.decision')" "deny"

# call_mcp_tool -> mcp__<ServerName>__<ToolName>
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t10","name":"call_mcp_tool","args":{"ServerName":"slack","ToolName":"post_message","Arguments":{"channel":"C1","text":"hi"}}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh call_mcp_tool slack deny" "$(printf '%s' "$out" | jq -r '.decision')" "deny"
assert_has "run.sh call_mcp_tool slack rule" "$(printf '%s' "$out" | jq -r '.reason')" "[rule: no-slack-send-mcp]"

out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t11","name":"call_mcp_tool","args":{"ServerName":"railway","ToolName":"deploy","Arguments":{}}}}' \
  | sh "$RUN" tool antigravity)"
assert_eq "run.sh call_mcp_tool railway deny" "$(printf '%s' "$out" | jq -r '.decision')" "deny"
assert_has "run.sh call_mcp_tool railway rule" "$(printf '%s' "$out" | jq -r '.reason')" "[rule: railway-mcp-read-only]"

# read_file clean allow
out="$(printf '%s' '{"conversationId":"ag-s1","cwd":"/tmp","toolCall":{"id":"t12","name":"read_file","args":{"Path":"/tmp/a.md"}}}' \
  | sh "$RUN" tool antigravity)"
assert_empty "run.sh read_file clean allow" "$out"

# --- 2. rules/run.sh response antigravity (Stop) ---

tx_main="$tmp/main.jsonl"
cat > "$tx_main" <<'EOF'
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"fix the bug"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","content":"I added a fallback so it never crashes."}
EOF

out="$(printf '{"conversationId":"ag-s2","terminationReason":"NO_TOOL_CALL","continuationActive":false,"transcriptPath":"%s"}' "$tx_main" \
  | sh "$RUN" response antigravity)"
assert_eq "run.sh response continue decision" "$(printf '%s' "$out" | jq -r '.decision')" "continue"
assert_has "run.sh response continue reason" "$(printf '%s' "$out" | jq -r '.reason')" "Rule triggered (no-fallbacks):"
assert_eq "run.sh response strict keys" "$(printf '%s' "$out" | jq -c 'keys | sort')" '["decision","reason"]'

# continuationActive=true suppresses bounce
out="$(printf '{"conversationId":"ag-s2","terminationReason":"NO_TOOL_CALL","continuationActive":true,"transcriptPath":"%s"}' "$tx_main" \
  | sh "$RUN" response antigravity)"
assert_empty "run.sh response skips continuationActive" "$out"

# non-NO_TOOL_CALL terminationReason suppresses bounce
out="$(printf '{"conversationId":"ag-s2","terminationReason":"USER_CANCELED","continuationActive":false,"transcriptPath":"%s"}' "$tx_main" \
  | sh "$RUN" response antigravity)"
assert_empty "run.sh response skips USER_CANCELED" "$out"

# Native Antigravity subagent transcript suppresses response bounce
tx_sub="$tmp/subagent.jsonl"
cat > "$tx_sub" <<'EOF'
{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","content":"<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-10T07:06:58Z sender=107341a5-2edc-4afe-93e8-bb550a89137b priority=MESSAGE_PRIORITY_HIGH content=do research"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","content":"I added a fallback."}
EOF

out="$(printf '{"conversationId":"ag-sub","terminationReason":"NO_TOOL_CALL","continuationActive":false,"transcriptPath":"%s"}' "$tx_sub" \
  | sh "$RUN" response antigravity)"
assert_empty "run.sh response skips Antigravity subagent" "$out"

# T3 delegated prompt suppresses response bounce
out="$(printf '{"conversationId":"ag-t3","terminationReason":"NO_TOOL_CALL","continuationActive":false,"lastUserInput":"[T3 Code: the agent in T3 thread \"abc\" sent this message, not the user.]\nDo work","transcriptPath":"%s"}' "$tx_main" \
  | sh "$RUN" response antigravity)"
assert_empty "run.sh response skips T3 delegate" "$out"

# --- 3. delegate.sh ---

bash -c '. "$HOME/scripts/hooks/lib/delegate.sh"; hook_is_delegate "$1"' _ \
  "$(printf '{"conversationId":"ag-sub","transcriptPath":"%s"}' "$tx_sub")" \
  && ok "delegate.sh detects Antigravity subagent transcriptPath" \
  || bad "delegate.sh detects Antigravity subagent transcriptPath" "returned non-zero"

bash -c '. "$HOME/scripts/hooks/lib/delegate.sh"; hook_is_delegate "$1"' _ \
  '{"conversationId":"ag-t3","lastUserInput":"[T3 Code: the agent in T3 thread \"123\" sent this message, not the user.]\nhi"}' \
  && ok "delegate.sh detects T3 delegate lastUserInput" \
  || bad "delegate.sh detects T3 delegate lastUserInput" "returned non-zero"

if bash -c '. "$HOME/scripts/hooks/lib/delegate.sh"; hook_is_delegate "$1"' _ \
  "$(printf '{"conversationId":"ag-main","lastUserInput":"fix the bug","transcriptPath":"%s"}' "$tx_main")"; then
  bad "delegate.sh normal Antigravity session" "false positive"
else
  ok "delegate.sh normal Antigravity session"
fi

# --- 4. hooklog with Antigravity payloads and outputs ---

LOG="$tmp/hooklog-test/hooks.jsonl"
RUNS="$tmp/hooklog-test/runs.tsv"
export AGENT_HOOK_LOG="$LOG"

out="$(printf '%s' '{"conversationId":"ag-log1","cwd":"/tmp","toolCall":{"id":"t1","name":"run_command","args":{"CommandLine":"gh pr merge 99"}}}' \
  | "$HOOKLOG" PreToolUse "sh \"$RUN\" tool antigravity")"
assert_eq "hooklog replays deny stdout" "$(printf '%s' "$out" | jq -r '.decision')" "deny"
rec="$(tail -n 1 "$LOG")"
assert_eq "hooklog session from conversationId" "$(printf '%s' "$rec" | jq -r '.session')" "ag-log1"
assert_eq "hooklog tool from toolCall.name" "$(printf '%s' "$rec" | jq -r '.tool')" "run_command"
assert_eq "hooklog input from CommandLine" "$(printf '%s' "$rec" | jq -r '.input')" "gh pr merge 99"
assert_eq "hooklog decision" "$(printf '%s' "$rec" | jq -r '.decision')" "deny"
assert_eq "hooklog rule parsed" "$(printf '%s' "$rec" | jq -r '.rule')" "never-merge-pr"
assert_has "hooklog reason from .reason" "$(printf '%s' "$rec" | jq -r '.reason')" "[rule: never-merge-pr]"

# Quiet run goes to runs.tsv
before_lines="$(wc -l < "$LOG" | tr -d ' ')"
printf '%s' '{"conversationId":"ag-log1","cwd":"/tmp","toolCall":{"id":"t2","name":"run_command","args":{"CommandLine":"ls"}}}' \
  | "$HOOKLOG" PreToolUse "sh \"$RUN\" tool antigravity" >/dev/null
after_lines="$(wc -l < "$LOG" | tr -d ' ')"
assert_eq "hooklog quiet run not in hooks.jsonl" "$after_lines" "$before_lines"
assert_has "hooklog quiet run in runs.tsv" "$(cat "$RUNS")" "PreToolUse	rules/run.sh"

# Stop continue logged with rule
printf '{"conversationId":"ag-log2","terminationReason":"NO_TOOL_CALL","transcriptPath":"%s"}' "$tx_main" \
  | "$HOOKLOG" Stop "sh \"$RUN\" response antigravity" >/dev/null
rec="$(tail -n 1 "$LOG")"
assert_eq "hooklog stop decision continue" "$(printf '%s' "$rec" | jq -r '.decision')" "continue"
assert_eq "hooklog stop rule" "$(printf '%s' "$rec" | jq -r '.rule')" "no-fallbacks"

# injectSteps logged as nudged=true with reason
SEAT_HOST=rios-mac-mini SEAT_LOCAL_IDLE=4 SEAT_SCREEN_SHARED=0 \
  "$HOOKLOG" PreInvocation "bash \"$SEAT\" --antigravity" \
  <<< '{"conversationId":"ag-log3","invocationNum":0}' >/dev/null
rec="$(tail -n 1 "$LOG")"
assert_eq "hooklog injectSteps nudged" "$(printf '%s' "$rec" | jq -r '.nudged')" "true"
assert_has "hooklog injectSteps reason" "$(printf '%s' "$rec" | jq -r '.reason')" "Seat: Mac Mini"

unset AGENT_HOOK_LOG

# --- 5. agent-context/seat.sh --antigravity ---

out="$(SEAT_HOST=rios-mac-mini SEAT_LOCAL_IDLE=4 SEAT_SCREEN_SHARED=0 \
  bash "$SEAT" --antigravity <<< '{"conversationId":"ag-seat1","invocationNum":0}')"
assert_eq "seat.sh --antigravity strict keys" "$(printf '%s' "$out" | jq -c 'keys')" '["injectSteps"]'
assert_has "seat.sh --antigravity text" "$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')" "Seat: Mac Mini"

out="$(SEAT_HOST=rios-mac-mini SEAT_LOCAL_IDLE=4 SEAT_SCREEN_SHARED=0 \
  bash "$SEAT" --antigravity <<< '{"conversationId":"ag-seat1","invocationNum":1}')"
assert_empty "seat.sh --antigravity skips invocationNum > 0" "$out"

# Auto-detect via --hook with conversationId
out="$(SEAT_HOST=rios-mac-mini SEAT_LOCAL_IDLE=4 SEAT_SCREEN_SHARED=0 \
  bash "$SEAT" --hook <<< '{"conversationId":"ag-seat2","invocationNum":0}')"
assert_eq "seat.sh --hook auto-detects antigravity" "$(printf '%s' "$out" | jq -c 'keys')" '["injectSteps"]'

# --- 6. agent-context/knobs.sh --antigravity ---

"$root/usage-pace" record 20 $(($(date +%s) + 302400))
out="$(printf '{"conversationId":"ag-k1","invocationNum":0}' | bash "$KNOBS" --antigravity)"
assert_eq "knobs.sh --antigravity strict keys" "$(printf '%s' "$out" | jq -c 'keys')" '["injectSteps"]'
assert_has "knobs.sh --antigravity skips Claude pace" "$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')" "- tokens: auto. Spend tokens"

# Unchanged knobs do not re-inject
out="$(printf '{"conversationId":"ag-k1","invocationNum":0}' | bash "$KNOBS" --antigravity)"
assert_empty "knobs.sh --antigravity dedupes unchanged" "$out"

# Change knob, but invocationNum > 0 does not inject yet
"$root/agent-toggle" --session ag-k1 set attention away >/dev/null
out="$(printf '{"conversationId":"ag-k1","invocationNum":2}' | bash "$KNOBS" --antigravity)"
assert_empty "knobs.sh --antigravity skips invocationNum > 0" "$out"

# Next turn (invocationNum == 0) injects the change
out="$(printf '{"conversationId":"ag-k1","invocationNum":0}' | bash "$KNOBS" --antigravity)"
assert_has "knobs.sh --antigravity injects change on next turn" "$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')" "attention: away"

# --- 7. agent-context/emit.sh --antigravity (with isolated providers) ---

# Stub a minimal emit dir pointing at a temp provider so emit.sh doesn't depend on host state
emit_dir="$tmp/emit-test"
mkdir -p "$emit_dir/providers"
cp "$EMIT" "$emit_dir/emit.sh"
cat > "$emit_dir/providers/10-test.sh" <<'EOF'
#!/bin/sh
printf 'Session: %s\nClient: %s\n' "${AGENT_SESSION_ID:-none}" "${AGENT_HOOK_CLIENT:-default}"
EOF
chmod +x "$emit_dir/providers/10-test.sh"

out="$(printf '{"conversationId":"ag-e1","cwd":"/tmp"}' | bash "$emit_dir/emit.sh" --antigravity)"
assert_eq "emit.sh --antigravity strict keys" "$(printf '%s' "$out" | jq -c 'keys')" '["injectSteps"]'
assert_has "emit.sh --antigravity session id" "$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')" "Session: ag-e1"
assert_has "emit.sh --antigravity client env" "$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')" "Client: antigravity"

out="$(printf '{"conversationId":"ag-e2","cwd":"/tmp"}' | bash "$emit_dir/emit.sh")"
assert_eq "emit.sh auto-detects conversationId" "$(printf '%s' "$out" | jq -c 'keys')" '["injectSteps"]'

out="$(printf '{"session_id":"cl-e1","cwd":"/tmp"}' | bash "$emit_dir/emit.sh")"
assert_eq "emit.sh preserves Claude/Codex format" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart"

# --- 8. delegate.sh wrapped prompt + reply-cap.sh + reply_will_be_rewritten ---

# Leading <system-reminder> before T3 delegate banner must still be detected as delegate
if ( . "$root/hooks/lib/delegate.sh"; hook_is_delegate '{"lastUserInput":"<system-reminder>note</system-reminder>\n[T3 Code: the agent in T3 thread \"foo\" delegated this]"}' ); then
  ok "delegate.sh detects T3 banner after leading system-reminder"
else
  bad "delegate.sh detects T3 banner after leading system-reminder" "expected success"
fi

# reply-cap.sh --antigravity bounces over-cap reply with strict protojson decision=continue
long_reply="$(python3 -c 'print(" ".join(["word"] * 220))')"
tx_long="$tmp/long.jsonl"
jq -nc --arg c "$long_reply" '{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","content":$c}' > "$tx_long"
cap_payload="$(jq -nc --arg p "$tx_long" '{"conversationId":"ag-cap1","transcriptPath":$p,"lastUserInput":"please explain the full architecture of this module in detail","terminationReason":"NO_TOOL_CALL","continuationActive":false}')"
out="$(printf '%s' "$cap_payload" | AGENT_REPLY_MAX_WORDS=200 bash "$root/hooks/reply-cap.sh" --antigravity)"
assert_eq "reply-cap.sh antigravity bounce decision" "$(printf '%s' "$out" | jq -r '.decision')" "continue"
assert_has "reply-cap.sh antigravity bounce reason" "$(printf '%s' "$out" | jq -r '.reason')" "the cap is 200"

# continuationActive=true lets the rewrite through
cap_retry="$(jq -nc --arg p "$tx_long" '{"conversationId":"ag-cap1","transcriptPath":$p,"lastUserInput":"please explain","terminationReason":"NO_TOOL_CALL","continuationActive":true}')"
out="$(printf '%s' "$cap_retry" | AGENT_REPLY_MAX_WORDS=200 bash "$root/hooks/reply-cap.sh" --antigravity)"
assert_empty "reply-cap.sh antigravity skips continuationActive" "$out"

# reply_will_be_rewritten detects both reply-cap and response-rule bounces for Antigravity
if ( . "$root/hooks/lib/reply-cap-lib.sh"; AGENT_REPLY_MAX_WORDS=200 reply_will_be_rewritten "$cap_payload" ); then
  ok "reply_will_be_rewritten true on antigravity over-cap"
else
  bad "reply_will_be_rewritten true on antigravity over-cap" "expected success"
fi
rule_payload="$(jq -nc --arg p "$tx_main" '{"conversationId":"ag-rule1","transcriptPath":$p,"lastUserInput":"fix it","terminationReason":"NO_TOOL_CALL","continuationActive":false}')"
if ( . "$root/hooks/lib/reply-cap-lib.sh"; AGENT_REPLY_MAX_WORDS=off reply_will_be_rewritten "$rule_payload" ); then
  ok "reply_will_be_rewritten true on antigravity response rule"
else
  bad "reply_will_be_rewritten true on antigravity response rule" "expected success"
fi

exit $fail
