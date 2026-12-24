#!/usr/bin/env bash
# Dynamic agent context: emitted at SessionStart for Claude Code, Codex, and Antigravity.
#
# One rule: a fact is a provider script in providers/ that prints "Name: value"
# lines on stdout. How it gets that value: computing it, reading a file an
# Apple Shortcut wrote, calling an API: is that provider's own business.
# There is no "derived" vs "declared" split to reason about.
#
#   Add a fact       drop an executable in providers/. Nothing else changes.
#   Nothing to say   print nothing, exit 0. Normal (e.g. Shortcut hasn't run).
#   Broken           exit non-zero. Fails the whole emit, loudly, by name.
#
# Providers run in filename order, hence the numeric prefixes.

set -euo pipefail
shopt -s nullglob

mode="${1:-}"
case "$mode" in ''|--antigravity) ;; *) echo "emit.sh: unknown flag: $mode" >&2; exit 1 ;; esac

# The hook payload names the session, so providers read its knob layer
# (agent-hooks-env.sh) instead of only the machine's, and its transcript, so
# they can tell a Codex/Antigravity session from a Claude one, its cwd (the session's directory),
# and its source (startup, resume, clear or compact), so a provider can skip what a resumed chat still holds.
payload=""
[ -t 0 ] || payload="$(cat)"
AGENT_SESSION_ID="$(printf '%s' "$payload" | jq -r '.session_id // .conversationId // empty' 2>/dev/null || true)"
AGENT_TRANSCRIPT_PATH="$(printf '%s' "$payload" | jq -r '.transcript_path // .transcriptPath // empty' 2>/dev/null || true)"
AGENT_SESSION_CWD="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)"
AGENT_SESSION_SOURCE="$(printf '%s' "$payload" | jq -r '.source // empty' 2>/dev/null || true)"
is_antigravity=0
if [ "$mode" = --antigravity ] || [ "$(printf '%s' "$payload" | jq -r 'has("conversationId")' 2>/dev/null || true)" = "true" ]; then
  is_antigravity=1
  AGENT_HOOK_CLIENT=antigravity
  export AGENT_HOOK_CLIENT
fi
export AGENT_SESSION_ID AGENT_TRANSCRIPT_PATH AGENT_SESSION_CWD AGENT_SESSION_SOURCE

providers="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/providers"

facts=""
for p in "$providers"/*; do
  if [ ! -x "$p" ]; then
    echo "agent-context: provider not executable: $p" >&2
    exit 1
  fi
  if ! out=$("$p"); then
    echo "agent-context: provider failed: $p" >&2
    exit 1
  fi
  if [ -n "$out" ]; then
    facts+="$out"$'\n'
  fi
done

[ -n "$facts" ] || exit 0

if [ "$is_antigravity" -eq 1 ]; then
  jq -nc --arg c "${facts%$'\n'}" '{injectSteps:[{systemMessage:{systemMessage:$c}}]}'
else
  jq -nc --arg c "${facts%$'\n'}" \
    '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
fi

# The note is out, so seat.sh can stay quiet until Rio moves (see its header).
seat_sent="${SEAT_STATE_DIR:-/tmp}/agent-seat-$AGENT_SESSION_ID"
if [ -f "$seat_sent.pending" ]; then mv -f "$seat_sent.pending" "$seat_sent"; fi
