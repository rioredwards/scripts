#!/bin/sh
# Session knobs reach the agent: at SessionStart, again when they change
# mid-session, and the reply cap enforces per session (agent-skills#46).
# Throwaway HOME so no real knob is touched.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
HOME="$tmp"; export HOME
ln -s "$root" "$tmp/scripts"
mkdir -p "$tmp/.claude" && echo '"reply-cap"' > "$tmp/.claude/settings.json"
AGENT_HOOKS_PROFILE="$tmp/profile.sh"; export AGENT_HOOKS_PROFILE
echo 'export AGENT_REPLY_MAX_WORDS=200' > "$AGENT_HOOKS_PROFILE"
unset AGENT_SESSION_ID AGENT_REPLY_MAX_WORDS AGENT_ATTENTION AGENT_DELEGATE 2>/dev/null || true
t="$root/agent-toggle"
k="$root/agent-context/knobs.sh"

fail() { echo "FAIL: $1"; exit 1; }
want() { case "$2" in *"$3"*) ;; *) fail "$1: got '$2', want '$3'" ;; esac; }
hook() { printf '{"session_id":"%s"}' "$1" | bash "$k" --hook; }

# SessionStart provider: cap line plus every session knob with its meaning
out="$(bash "$root/agent-context/providers/30-knobs.sh")"
want "cap line" "$out" "Reply cap: 200 prose words"
want "knob line" "$out" "- attention: foreground. Rio is here"
want "no pace" "$out" "- tokens: auto (no usage pace: no weekly usage reading yet"

# tokens=auto resolves from the weekly pace; Codex sessions keep plain auto
"$root/usage-pace" record 20 $(($(date +%s) + 302400))
out="$(bash "$root/agent-context/providers/30-knobs.sh")"
want "auto resolved" "$out" "- tokens: auto → generous (week 20% used, 3.5 days to reset, on pace for 40%). Rio has spare tokens"
out="$(AGENT_TRANSCRIPT_PATH="$tmp/.codex/sessions/x.jsonl" bash "$root/agent-context/providers/30-knobs.sh")"
want "codex auto" "$out" "- tokens: auto. Spend tokens"
out="$(printf '{"session_id":"c1","transcript_path":"%s"}' "$tmp/.codex/sessions/x.jsonl" | bash "$k" --hook)"
want "codex hook auto" "$out" "- tokens: auto. Spend tokens"

# provider stamps the session, so its first prompt does not repeat the block
AGENT_SESSION_ID=s1 bash "$root/agent-context/providers/30-knobs.sh" >/dev/null
[ -z "$(hook s1)" ] || fail "unchanged knobs re-injected"

# a mid-session change is injected once, on the next prompt
"$t" --session s1 set attention away >/dev/null
"$t" --session s1 set reply-cap 100 >/dev/null
out="$(hook s1)"
want "hook event" "$out" '"hookEventName":"UserPromptSubmit"'
want "changed knob" "$out" "attention: away. Rio is away"
want "session cap" "$out" "Reply cap: 100"
[ -z "$(hook s1)" ] || fail "same change injected twice"

# the pace moving within a level is not a change; a new level is
"$root/usage-pace" record 25 $(($(date +%s) + 302400))
[ -z "$(hook s1)" ] || fail "pace numbers alone re-injected"
"$root/usage-pace" record 60 $(($(date +%s) + 302400))
want "new level" "$(hook s1)" "tokens: auto → normal"

# another session keeps the machine values
want "other session" "$(hook s2)" "attention: foreground"

# reply cap enforces the session's value, not the machine's
words="$(yes word | head -150 | tr '\n' ' ')"
bounce() {
  printf '{"session_id":"%s","last_assistant_message":"%s"}' "$1" "$words" > "$tmp/p.json"
  bash -c '. "$HOME/scripts/hooks/lib/reply-cap-lib.sh"; reply_will_bounce "$(cat "$1")" && echo "bounce $REPLY_CAP"' _ "$tmp/p.json" || true
}
want "session cap bounces" "$(bounce s1)" "bounce 100"
[ -z "$(bounce s2)" ] || fail "machine cap 200 bounced a 150-word reply"

# A message from Agent Bar caps the reply at what gets read aloud as written; an agent's
# message after it changes nothing, and a typed one puts the normal cap back.
mkdir -p "$tmp/.t3/userdata"
t3() { sqlite3 "$tmp/.t3/userdata/statev2.sqlite" "$1"; }
t3 "CREATE TABLE orchestration_v2_projection_provider_threads (thread_id, payload_json);
  CREATE TABLE orchestration_v2_projection_messages (message_id, thread_id, role, created_at, payload_json);
  INSERT INTO orchestration_v2_projection_provider_threads VALUES ('t', '{\"nativeThreadRef\":{\"nativeId\":\"s3\"}}')"
say() { t3 "INSERT INTO orchestration_v2_projection_messages VALUES ('$1', 't', 'user', '$2', '{\"createdBy\":\"$3\"}')"; }
echo 'export AGENT_NARRATE_DEPTH=tiny' >> "$AGENT_HOOKS_PROFILE"
say agent-bar:1 1 user
want "spoken cap told" "$(hook s3)" "Reply cap: 19 words for your answer. Rio is talking to you through Agent Bar"
want "spoken cap bounces" "$(bounce s3)" "bounce 19"
[ -z "$(bounce s2)" ] || fail "spoken cap reached another session"
say message:2 2 agent
want "an agent's message keeps the spoken cap" "$(bounce s3)" "bounce 19"
long="$words"
words="🚨 $(yes word | head -60 | tr '\n' ' ')\n\nDone.\n\n❓ Which one? Why you: $(yes word | head -40 | tr '\n' ' ')\n\nAlso: two risks and the ticket list."
[ -z "$(bounce s3)" ] || fail "critical, decision or Also counted"
words="$(yes word | head -19 | tr '\n' ' ')\n\nAlso: two risks and the ticket list."
[ -z "$(bounce s3)" ] || fail "a 19-word answer with an Also line bounced"
words="Done.\n\nAlso: $(yes word | head -30 | tr '\n' ' ')"
want "a long Also line counts" "$(bounce s3)" "bounce 19"
words="$long"
say web-3 3 user
[ -z "$(bounce s3)" ] || fail "a typed message kept the spoken cap"
want "normal cap told" "$(hook s3)" "Reply cap: 200 prose words"

echo "agent-context-knobs: ok"
