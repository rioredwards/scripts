#!/bin/sh
# A desk reply under the depth's word limit skips the narrate-turn rewrite; everything else keeps it.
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
# Rio's profile sets a depth on every turn, so a depth alone must not force the rewrite.
printf 'AGENT_NARRATE_DEPTH=brief\n' > "$sr/agent-hooks-env.sh"
printf '#!/bin/sh\necho "Project: x"\n' > "$sr/narration-context"
printf '#!/bin/sh\ncat >/dev/null; printf "TITLE: t\\n\\nrewritten\\n"\n' > "$sr/aitt"
printf '#!/bin/sh\ncat > "%s/spoken"\n' "$tmp" > "$sr/hooks/turn-end/speak-note"
chmod +x "$sr"/* "$sr"/hooks/turn-end/*

printf '{"type":"custom-title","customTitle":"[Test Desk]"}\n' > "$tmp/desk.jsonl"
printf '{"type":"custom-title","customTitle":"Some worker"}\n' > "$tmp/worker.jsonl"

expect() { # transcript, reply, spoken text
  rm -f "$tmp/spoken"
  printf '%s' "$2" | HOOK_AGENT=claude HOOK_TRANSCRIPT_PATH="$tmp/$1.jsonl" AGENT_DELEGATE='' \
    AGENT_REPLY_OPTIONS=off AGENT_SPEAK=on AGENT_AUDIO_FILE=off AGENT_WEBVIEW=off AGENT_TEXT=off \
    sh "$sr/hooks/turn-end/dispatch"
  [ "$(cat "$tmp/spoken")" = "$3" ] || { echo "FAIL: $1: $2"; cat "$tmp/spoken"; exit 1; }
}

words() { awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) printf "w " }'; }

expect desk '🎉 **Done:** see [the doc](t3-thread://a/b) at ~/dev/x/NOTES.md' 'Done: see the doc at NOTES.md.'
expect desk "$(printf -- '---\n🔄 Trimmed reply:\n\n- one\n- two')" "$(printf 'one.\ntwo.')"
for limit in tiny:20 brief:50 balanced:100 deep:100; do
  printf 'AGENT_NARRATE_DEPTH=%s\n' "${limit%:*}" > "$sr/agent-hooks-env.sh"
  expect desk "$(words $((${limit#*:} - 1)))" "$(words $((${limit#*:} - 1)) | sed 's/ $/./')"
  expect desk "$(printf -- '---\n🔄 Trimmed reply:\n\n'; words $((${limit#*:} - 1)))" "$(words $((${limit#*:} - 1)) | sed 's/ $/./')"
  expect desk "$(words "${limit#*:}")" rewritten
done
printf 'AGENT_NARRATE_DEPTH=tiny\n' > "$sr/agent-hooks-env.sh"
expect desk "$(printf '🚨 %s\n\nDone.\n\nAlso: two risks.' "$(words 60)")" "$(printf '%s\n\nDone.\n\nAlso: two risks.' "$(words 60 | sed 's/ $/./')")"
expect desk "$(printf 'Run this:\n```\nls\n```')" rewritten
expect worker 'Done.' rewritten
AGENT_NARRATE_EXTRA_FACT='Type: a plan'; export AGENT_NARRATE_EXTRA_FACT
expect desk 'Short plan.' rewritten
unset AGENT_NARRATE_EXTRA_FACT
[ "$(grep -c read-as-written "$HOME/.cache/note-on-turn/perf.log")" -eq 11 ] || { echo "FAIL: marks"; exit 1; }
echo PASS
