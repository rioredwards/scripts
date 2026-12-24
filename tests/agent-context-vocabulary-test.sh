#!/usr/bin/env bash
# Vocabulary reaches every session at start; Straightaway's only inside that repo.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
p="$root/agent-context/providers/60-vocabulary.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/.agents" "$tmp/dev/straightaway/straightaway-next/app"
echo "glance: quick look" > "$tmp/.agents/VOCABULARY.md"
echo "SKU: product code" > "$tmp/dev/straightaway/straightaway-next/VOCABULARY.md"
out="$(cd "$tmp" && HOME="$tmp" bash "$p")"
grep -q 'glance: quick look' <<<"$out"
! grep -q SKU <<<"$out"
out="$(cd "$tmp/dev/straightaway/straightaway-next/app" && HOME="$tmp" bash "$p")"
grep -q 'SKU: product code' <<<"$out"

# Through the real chat-start note: sent on start, clear and compaction, left out on resume.
mkdir -p "$tmp/ctx/providers"
cp "$root/agent-context/emit.sh" "$tmp/ctx/"; cp "$p" "$tmp/ctx/providers/"
printf '#!/bin/sh\necho "Machine: test"\n' > "$tmp/ctx/providers/10-machine.sh"; chmod +x "$tmp/ctx/providers/10-machine.sh"
note() { (cd "$tmp/dev/straightaway/straightaway-next/app" && printf '{"session_id":"s","source":"%s"}' "$1" | HOME="$tmp" SEAT_STATE_DIR="$tmp" bash "$tmp/ctx/emit.sh"); }
for source in startup clear compact; do
  out="$(note "$source")"
  grep -q 'glance: quick look' <<<"$out" && grep -q 'SKU: product code' <<<"$out" || { echo "FAIL $source: list missing"; exit 1; }
done
out="$(note resume)"
grep -q 'Machine: test' <<<"$out" || { echo "FAIL resume: rest of the note missing"; exit 1; }
! grep -qE 'glance|SKU' <<<"$out" || { echo "FAIL resume: list sent again"; exit 1; }
echo "PASS agent-context-vocabulary"
