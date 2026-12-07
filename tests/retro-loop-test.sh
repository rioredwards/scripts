#!/bin/sh
# Real hook calls in two worktrees share one repo clock; other repos do not.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp/repo"
git -C "$tmp/repo" -c user.name=Test -c user.email=test@example.com commit -qm initial --allow-empty
git -C "$tmp/repo" worktree add -q -b sibling "$tmp/worktree"
git init -q "$tmp/other"

hook() {
  jq -nc --arg cwd "$1" '{cwd:$cwd}' | AGENT_RETRO_LOOP=on AGENT_RETRO_LOOP_EVERY=3 AGENT_DELEGATE='' \
    bash "$root/hooks/retro-loop.sh"
}
fail() { echo "FAIL: $1"; exit 1; }
[ -z "$(hook "$tmp/repo")" ] || fail "first call fired"
[ -z "$(hook "$tmp/worktree")" ] || fail "second call fired"
[ "$(cat "$tmp/repo/.git/retro-loop-count")" = 2 ] || fail "worktree did not share count"
[ -z "$(hook "$tmp/other")" ] || fail "other repo fired"
hook "$tmp/repo" | jq -e '.hookSpecificOutput.additionalContext | contains("[retro-loop]")' >/dev/null || fail "third call did not fire"
[ "$(cat "$tmp/repo/.git/retro-loop-count")" = 0 ] || fail "shared clock did not reset"
[ "$(cat "$tmp/other/.git/retro-loop-count")" = 1 ] || fail "other repo count changed"
echo "retro-loop: ok"
