#!/bin/sh
# Claude's turn-end does not build the terminal statusline's link list, and
# link-tracker.sh still builds one when it is run directly.
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
sid="linktest-$$"
trap 'rm -rf "$tmp" "/tmp/claude-links-$sid"' EXIT

HOME="$tmp/home"; export HOME
mkdir -p "$HOME/dev/agent-sessions/bin"
printf '#!/bin/sh\n' > "$HOME/dev/agent-sessions/bin/index-session"
sr="$tmp/scripts"; export SCRIPTS="$sr"
mkdir -p "$sr/hooks/turn-end" "$sr/hooks/lib"
cp "$repo/hooks/turn-end/dispatch" "$repo/hooks/turn-end/claude-turn-end" "$sr/hooks/turn-end/"
cp "$repo/hooks/link-tracker.sh" "$sr/hooks/"
printf '#!/bin/sh\n' > "$sr/agent-hooks-env.sh"
chmod +x "$HOME/dev/agent-sessions/bin/index-session"

fail() { echo "FAIL: $1"; exit 1; }
payload="$(printf '{"session_id":"%s","cwd":"%s","last_assistant_message":"See [the PR](https://github.com/o/r/pull/7)."}' "$sid" "$tmp")"

printf '%s' "$payload" | sh "$sr/hooks/turn-end/claude-turn-end" >/dev/null 2>&1 || true
[ ! -e "/tmp/claude-links-$sid" ] || fail "turn-end wrote a link list"
printf '%s' "$payload" | bash "$sr/hooks/link-tracker.sh"
grep -q 'https://github.com/o/r/pull/7' "/tmp/claude-links-$sid" || fail "link-tracker lacks the link"
echo PASS
