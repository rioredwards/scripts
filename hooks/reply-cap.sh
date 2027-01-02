#!/usr/bin/env bash
# reply-cap.sh: Stop hook. Bounces a final reply that runs long.
#
# One rule, checked on every turn: prose word count, with fenced code blocks
# excluded so a legitimate snippet never trips it. No schema, no vocabulary
# files, nothing that can drift out of sync.
#
# Removed once (2026-08-06) because a bounce re-runs the whole Stop chain, so
# every long reply cost Rio two phone texts and two audio clips. That is fixed
# on the other side now: hooks with real side effects share the predicate in
# lib/reply-cap-lib.sh and skip the pass that is about to be rewritten. The
# chain still fires twice; each side effect happens once.
#
#   AGENT_REPLY_MAX_WORDS   word cap, or `off` to disable (default 200)
#
# Register in the Stop array of ~/.dotfiles/.claude/settings.json:
#   { "hooks": [ { "type": "command",
#                  "command": "bash \"$HOME/scripts/hooks/reply-cap.sh\"",
#                  "timeout": 5 } ] }
# ⚠️ Never "async": an async Stop hook cannot block a stop, so it would find
# long replies, print that nowhere, and let them through.
set -uo pipefail

. "$HOME/scripts/hooks/lib/reply-cap-lib.sh"

PAYLOAD="$(cat)"
reply_will_bounce "$PAYLOAD" || exit 0

if [ "$REPLY_SPOKEN" = 1 ]; then
  HEADER="$(printf 'Your answer is %s words; Rio is talking to you through Agent Bar, so the cap is %s.' "$REPLY_WORDS" "$REPLY_CAP")"
elif [ "${REPLY_SHORT_ASK:-0}" = 1 ]; then
  HEADER="$(printf 'Reply is %s words of prose; Rio asked in %s words or fewer, so the cap is %s.' "$REPLY_WORDS" "$SHORT_ASK_WORDS" "$REPLY_CAP")"
else
  HEADER="$(printf 'Reply is %s words of prose; the cap is %s.' "$REPLY_WORDS" "$REPLY_CAP")"
fi
BODY='Rio reads all of it, so length is his cost, not yours. Keep the outcome, what he would notice, any decision that needs him, and one line on any bug, risk, or design problem you noticed. Cut everything else, offers and next-task pitches, options not taken, reasoning he did not ask for, restatements of what he just said. Cut whole items, in plain English; never squeeze under the cap by compressing sentences into dense jargon fragments, a short reply Rio cannot read is worse than a long one. Open the retry with a `---` line and `🔄 Trimmed reply:` so Rio can tell the two apart. Then stop again.'
if [ "$REPLY_SPOKEN" = 1 ]; then
  BODY='He hears it read aloud, word for word, and may be away from the screen. Write it in this order, with a blank line between parts. 1) Anything critical, in a paragraph starting 🚨, and any decision only he can make, in a paragraph starting ❓ with its `Why you:`, your pick and the alternatives. These do not count toward the cap, so never cut or shrink them to fit. 2) The answer, in a plain spoken sentence or two. 3) If you left out anything he may want, a last line of 12 words or fewer that names it, like `Also: two risks and the ticket list.` Name real topics, never just "more details". Open the retry with a `---` line and `🔄 Trimmed reply:`, which are not read aloud. Then stop again.'
fi

if [ "${1:-}" = "--antigravity" ] || _reply_is_antigravity "$PAYLOAD"; then
  jq -nc --arg r "$HEADER
$BODY" '{decision:"continue", reason:$r}'
  exit 0
fi

printf '%s\n%s\n' "$HEADER" "$BODY" >&2
exit 2
