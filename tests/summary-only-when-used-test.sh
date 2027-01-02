#!/bin/sh
# The paid summary runs only when a text, reading aloud, the web window or a desk's clip will use it.
# Runs the real turn-end/dispatch against a stubbed scripts_root and a fake HOME.
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
HOME="$tmp/home"; export HOME
mkdir -p "$HOME"

sr="$tmp/scripts"; export SCRIPTS="$sr"
mkdir -p "$sr/hooks/turn-end"
cp "$repo/hooks/turn-end/dispatch" "$sr/hooks/turn-end/"
cp "$repo"/narration-* "$sr/"
printf '#!/bin/sh\n' > "$sr/agent-hooks-env.sh"
printf '#!/bin/sh\necho "Project: x"\n' > "$sr/narration-context"
printf '#!/bin/sh\ncat >/dev/null; echo x >> "%s/summaries"; printf "TITLE: t\\n\\nrewritten\\n"\n' "$tmp" > "$sr/aitt"
printf '#!/bin/sh\necho "$*" >> "%s/toggles"\n' "$tmp" > "$sr/agent-toggle"
for stub in sc hooks/turn-end/speak-note hooks/turn-end/webview-note hooks/turn-end/audio-note-to-file; do
  printf '#!/bin/sh\ncat >/dev/null\n' > "$sr/$stub"
done
chmod +x "$sr"/* "$sr"/hooks/turn-end/*

printf '{"type":"custom-title","customTitle":"[Test Desk]"}\n' > "$tmp/desk.jsonl"
printf '{"type":"custom-title","customTitle":"Some worker"}\n' > "$tmp/worker.jsonl"
long="$(awk 'BEGIN { for (i = 1; i <= 150; i++) printf "w " }')"

expect() { # summaries, transcript, text, audio, speak, webview
  rm -f "$tmp/summaries"
  printf '%s' "$long" | HOOK_AGENT=claude HOOK_TRANSCRIPT_PATH="$tmp/$2.jsonl" AGENT_DELEGATE='' \
    AGENT_REPLY_OPTIONS=off AGENT_TEXT="$3" AGENT_AUDIO_FILE="$4" AGENT_AUDIO_FILE_TTL_MIN=0 \
    AGENT_SPEAK="$5" AGENT_WEBVIEW="$6" AGENT_WEBVIEW_TTL_MIN=0 \
    sh "$sr/hooks/turn-end/dispatch"
  got=0; [ ! -f "$tmp/summaries" ] || got="$(wc -l < "$tmp/summaries" | tr -d ' ')"
  [ "$got" -eq "$1" ] || { echo "FAIL: $2 text=$3 audio=$4 speak=$5 webview=$6: $got summaries, want $1"; exit 1; }
}

expect 0 desk off off off off
expect 0 worker off off off off
expect 1 desk off on off off
expect 0 worker off on off off
for thread in desk worker; do
  expect 1 "$thread" on off off off
  expect 1 "$thread" '' off off off
  expect 1 "$thread" off off on off
  expect 1 "$thread" off off off on
done

# A timer that has run out counts as off, and still switches its dial off on any thread.
expired() { # transcript, dial, env...
  rm -f "$tmp/summaries" "$tmp/toggles"
  thread="$1" dial="$2"; shift 2
  printf '%s' "$long" | env HOOK_AGENT=claude HOOK_TRANSCRIPT_PATH="$tmp/$thread.jsonl" AGENT_DELEGATE='' \
    AGENT_REPLY_OPTIONS=off AGENT_TEXT=off "$@" sh "$sr/hooks/turn-end/dispatch"
  [ ! -f "$tmp/summaries" ] || { echo "FAIL: expired $dial on $thread made a summary"; exit 1; }
  [ "$(cat "$tmp/toggles")" = "$dial off" ] || { echo "FAIL: expired $dial on $thread stayed on"; exit 1; }
}
for thread in desk worker; do
  expired "$thread" audio AGENT_AUDIO_FILE=on AGENT_AUDIO_FILE_SINCE=1
  expired "$thread" webview AGENT_WEBVIEW=on AGENT_WEBVIEW_SINCE=1
done

# A failed summary is never spoken or made into a clip.
printf '#!/bin/sh\nexit 1\n' > "$sr/aitt"
for stub in speak-note audio-note-to-file; do
  printf '#!/bin/sh\ncat > "%s/voiced"\n' "$tmp" > "$sr/hooks/turn-end/$stub"
done
printf '%s' "$long" | HOOK_AGENT=claude HOOK_TRANSCRIPT_PATH="$tmp/desk.jsonl" AGENT_DELEGATE='' \
  AGENT_REPLY_OPTIONS=off AGENT_TEXT=off AGENT_AUDIO_FILE=on AGENT_AUDIO_FILE_TTL_MIN=0 AGENT_SPEAK=on \
  sh "$sr/hooks/turn-end/dispatch"
sleep 1
[ ! -f "$tmp/voiced" ] || { echo "FAIL: a failed summary was voiced"; exit 1; }
echo PASS
