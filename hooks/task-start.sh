#!/usr/bin/env bash
# task-start.sh: UserPromptSubmit. Give the main agent task-start guidance once at the start of
# a chat and once after each compaction (Rio, 2026-12-23: "It's plenty").
# Delegates get the sesh rule from subagent-skill-note.sh at spawn.
#
# Fails open: no jq → exit 0 with no output.
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0
. "$HOME/scripts/hooks/lib/delegate.sh"

INPUT="$(cat)"
hook_is_delegate "$INPUT" && exit 0
# Background events (task notifications, reminders) arrive as prompts too; they start nothing.
PROMPT="$(printf '%s' "$INPUT" | jq -r '.prompt // ""' 2>/dev/null)"
case "$PROMPT" in '<task-notification'*|'<system-reminder'*) exit 0 ;; esac

# A healthy personal connection says nothing about work inbox access.
MAIL_CONTEXT=""
if printf '%s\n' "$PROMPT" | grep -Eiq '(^|[^[:alnum:]_])(work|straightaway( cocktails)?|SA)[[:space:]-]+(e-?mails?|mail(box)?|gmail|inbox)([^[:alnum:]_]|$)|rio@straightawaycocktails\.com([^[:alnum:]_.-]|$)'; then
  MAIL_CONTEXT='For access to Rio’s work email, check the work account with `gws gmail` first. For an access question, use `gws gmail users getProfile --params '\''{"userId":"me"}'\''` and verify `rio@straightawaycocktails.com`. The Gmail connector can be signed into either account, and `gog` uses personal Gmail. '
fi

# Detached HEAD: work built here lands on no branch (I-167). One loud line, once per session;
# silent on a branch, outside a git repo, or after the first warning.
WARN=""
CWD="$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null)"
SID="$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null)"
if [ -n "$CWD" ] && [ -d "$CWD" ] && git -C "$CWD" rev-parse --git-dir >/dev/null 2>&1 \
  && ! git -C "$CWD" symbolic-ref -q HEAD >/dev/null 2>&1; then
  M="${TMPDIR:-/tmp}/detached-head-warned-${SID:-nosession}"
  if [ ! -e "$M" ]; then
    : >"$M"
    WARN="WARNING: this session is on a DETACHED HEAD (no branch) at $(git -C "$CWD" rev-parse --short HEAD 2>/dev/null). Tell Rio in your first reply, and do not build or commit work on it until he picks a base branch. "
  fi
fi

. "$HOME/scripts/hooks/lib/sesh-first.sh"
TASK="If this message starts a task or needs information you don't have (follow-ups too): ${SESH_FIRST} Not for replies or questions about this session alone. Substantial task: use \`/core:captain\` by default; the captain coordinates workers through \`core:loop\`. Tiny, specific task: handle it directly."
# Headless Codex runs (scheduled automations, `codex exec`): the prompt is the whole spec, and
# sesh made nightly jobs copy their previous run instead of judging fresh (janitor, 2026-12-08).
TRANSCRIPT="$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)"
if [ -f "$TRANSCRIPT" ] && head -n 1 "$TRANSCRIPT" \
  | jq -e '.payload.thread_source == "automation" or .payload.source == "exec"' >/dev/null 2>&1; then
  TASK=""
fi
# Use the rule runner's directory so its existing compaction reset also rearms this
# note. The marker is a directory: mkdir claims it atomically on concurrent prompts.
if [ -n "$TASK" ]; then
  . "$(dirname "${BASH_SOURCE[0]}")/lib/rule-markers.sh"
  umask 077
  if MARKDIR="$(rule_marker_dir "$SID" main)" && mkdir -p "$MARKDIR" \
    && [ -r "$MARKDIR" ] && [ -w "$MARKDIR" ] && [ -x "$MARKDIR" ]; then
    MARKER="$MARKDIR/task-start-note"
    if ! mkdir -m 700 "$MARKER" 2>/dev/null; then
      if [ -d "$MARKER" ] && [ -r "$MARKER" ] && [ -w "$MARKER" ] && [ -x "$MARKER" ]; then
        TASK=""
      else
        WARN+="task-start: reminder marker unavailable. "
      fi
    fi
  else
    WARN+="task-start: reminder marker directory unavailable. "
  fi
fi
[ -n "${WARN}${MAIL_CONTEXT}${TASK}" ] || exit 0
jq -nc --arg c "${WARN}${MAIL_CONTEXT}${TASK}" \
  '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$c}}'
