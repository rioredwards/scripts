#!/usr/bin/env bash
# pr-body-file-cap.sh: PreToolUse for shell calls. The 200-word PR summary cap
# (rule pr-body-cap) can only count a summary typed inline. This counts one
# passed as a file (`gh pr create|edit --body-file PATH` or `-F PATH`), so a
# short summary file goes through and only a long or unreadable one is blocked.
# It replaced rule pr-body-file-cap, which blocked every summary file unread.
#
# Escape hatch, same as the inline rule: prefix the command with RIO_LONG_OK=1.
# Fails open if jq is missing or the payload is malformed, like its siblings.
set -uo pipefail

CAP=200
command -v jq >/dev/null 2>&1 || exit 0
INPUT="$(cat)"
CMD="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // .tool_input.cmd // empty' 2>/dev/null)"
[ -n "$CMD" ] || exit 0
printf '%s' "$CMD" | grep -Eq 'gh[[:space:]]+pr[[:space:]]+(create|edit)([[:space:]].*)?[[:space:]](--body-file|-F)[=[:space:]]' || exit 0
printf '%s' "$CMD" | grep -q 'RIO_LONG_OK=1' && exit 0

deny() {
  jq -n --arg r "[hook: pr-body-file-cap] $1" '{hookSpecificOutput:{hookEventName:"PreToolUse",
    permissionDecision:"deny", permissionDecisionReason:$r}}'
  exit 0
}

# The path is the word after the flag, quotes dropped, ~ and a relative path resolved from the call's folder.
FILE="$(printf '%s' "$CMD" | sed -nE "s/.*(--body-file[=[:space:]]+|[[:space:]]-F[[:space:]]+)[\"']?([^\"'[:space:]]+).*/\2/p" | head -n 1)"
case "$FILE" in
  "~/"*) FILE="$HOME/${FILE#\~/}" ;;
  /*) ;;
  *) FILE="$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)/$FILE" ;;
esac
[ -f "$FILE" ] && [ -r "$FILE" ] || deny "BLOCKED: the PR summary file could not be read, so the $CAP-word PR cap cannot count it. Pass a plain path that exists (not stdin, a variable or a path after cd), or re-run prefixed with \`RIO_LONG_OK=1 \` and explain why in your reply."

WORDS="$(wc -w < "$FILE" | tr -d ' ')"
[ "$WORDS" -le "$CAP" ] && exit 0
deny "BLOCKED: this PR summary file is $WORDS words; the cap is $CAP. Keep what changed, why, and any decision in plain English; put execution detail in the issue. Cut repetition instead of compressing sentences into jargon. If a longer PR summary is justified, re-run prefixed with \`RIO_LONG_OK=1 \` and explain why in your reply."
