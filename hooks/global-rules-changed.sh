#!/bin/sh
# global-rules-changed.sh: after a shell command, say so if the global rules file gained lines.
#
# It compares the file with the copy this Mac saw last, so it does not matter how the write was made.
# It reports after the write and cannot prevent it; rules.json#global-rules-placement blocks the edit tools.
# RIO_GLOBAL_RULE_OK=1 in the command keeps it quiet: the agent is saying Rio asked for the change.
#
# PostToolUse, shell commands, Claude and Codex.
set -u
FILE="${GLOBAL_RULES_FILE:-$HOME/.dotfiles/.agents/AGENTS.md}"
SEEN="${GLOBAL_RULES_SEEN:-$HOME/.local/state/agent-hooks/global-rules-seen.md}"

cmp -s "$FILE" "$SEEN" && exit 0
# Mid-sync, git can take the file away for a moment.
[ -f "$FILE" ] || exit 0

ADDED=""
[ -f "$SEEN" ] && ADDED="$(diff "$SEEN" "$FILE" | sed -n 's/^> //p' | head -c 1500)"
mkdir -p "$(dirname "$SEEN")" && cp "$FILE" "$SEEN.$$" && mv -f "$SEEN.$$" "$SEEN" || exit 1
[ -n "$ADDED" ] || exit 0
case "$(cat)" in *"RIO_GLOBAL_RULE_OK=1 "*) exit 0 ;; esac

jq -nc --arg added "$ADDED" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext:
("The global rules file (~/.dotfiles/.agents/AGENTS.md) just gained these lines:\n" + $added + "\n\n" +
"If your command did not write them, leave the file alone: another session or the other Mac did. " +
"If it did, this file loads into every session, so they stay only if Rio'"'"'s own words ask for a global rule, or they only shorten, correct or move existing text. A remark, a correction or \"for future reference\" is not that. " +
"Otherwise take out just your lines now, commit that, and use the narrowest home that fits: ~/dev/agent-skills/AGENTS.md, \"Where a change belongs\". " +
"If they stay, quote his words and their session in the commit message.")}}'
