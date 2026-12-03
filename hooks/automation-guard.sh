#!/usr/bin/env bash
# automation-guard.sh: put the fullscreen "hands off" cue up whenever an agent
# drives the GUI, and take it down when the agent is done.
#
# Rio can't tell, from across the room or from his phone, whether the mouse
# moving and windows opening is him or an agent. `~/scripts/automation-cue.sh`
# already draws that cue (Hammerspoon overlay), but until now every caller had
# to remember to wrap itself. This hook covers shell and native computer-control
# calls automatically.
#
# It only denies one thing: a session's own `screen-pass grant`, since a pass is
# Rio's yes to give (the hook's own grant after his yes is never judged here).
# Otherwise it makes GUI automation *visible*, and on the MacBook, while
# Rio is typing there, a Claude Bash command that drives the screen first gets a
# permission prompt (PreToolUse "ask", Rio 2026-11-30: "I never approved screen
# control"). His yes starts a 5-minute pass for that session (lib/screen-pass):
# no further prompts until the pass expires. The cue hides after at most 20
# seconds. The hotkey ends the pass. The Mac Mini never prompts.
#
# Wiring: same script on four events, dispatching on hook_event_name:
#   PreToolUse  (matcher *) → cue up   if the command drives the GUI
#   PostToolUse (matcher *) → cue down when the last such command finishes
#   Stop / SessionEnd          → cue down unconditionally (crash safety net)
#
# In-flight tracking: parallel tool calls mean pre/post can interleave, so each
# matched call drops a marker file (tool-use ID, or command hash without an ID).
# The cue only
# comes down when the marker dir is empty. Markers older than the stale window
# are swept on every event. The cue also expires without another hook event.
#
# Settings follow the agent-hooks convention (profile vars in
# ~/.dotfiles/zsh/profiles/agent-hooks.sh, env wins over profile):
#
#   AGENT_AUTOMATION_CUE        on | off   (default on)
#   AGENT_AUTOMATION_CUE_STALE  minutes before an in-flight marker is swept
#                               (default 5)
#
# Disable for one run:  AGENT_AUTOMATION_CUE=off claude ...

set -uo pipefail

[ -f "$HOME/scripts/agent-hooks-env.sh" ] && . "$HOME/scripts/agent-hooks-env.sh"

[ "${AGENT_AUTOMATION_CUE:-on}" = "on" ] || exit 0

cue="$HOME/scripts/automation-cue.sh"
[ -x "$cue" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

pass="$(cd "$(dirname "$0")" && pwd)/lib/screen-pass"
inflight="$HOME/.cache/automation-guard/inflight"
stale_min="${AGENT_AUTOMATION_CUE_STALE:-5}"

INPUT="$(cat)"
EVENT="$(printf '%s' "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null)"
CMD="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // .tool_input.cmd // empty' 2>/dev/null)"
TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"
SID="$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)"
CALL_ID="$(printf '%s' "$INPUT" | jq -r '.tool_use_id // .tool_call_id // empty' 2>/dev/null)"

# A stranded overlay is worse than a missing one, so sweep on every event.
mkdir -p "$inflight"
expired="$(find "$inflight" -type f -mmin "+$stale_min" -print -delete 2>/dev/null)"
if [ -n "$expired" ] && [ -z "$(ls -A "$inflight" 2>/dev/null)" ] && ! "$pass" any; then
  "$cue" stop >/dev/null 2>&1
fi

cue_down() {
  rm -f "$inflight"/* 2>/dev/null
  # Leave the cue under its own timer during a live pass.
  "$pass" live "$SID" >/dev/null && [ "$EVENT" != SessionEnd ] && exit 0
  [ "$EVENT" = SessionEnd ] && [ -n "$SID" ] && exec "$pass" end "$SID"
  "$cue" stop >/dev/null 2>&1
  exit 0
}

case "$EVENT" in
  Stop | SessionEnd | SubagentStop) cue_down ;;
esac

# Does this command move the pointer, press keys, read the screen, or bring an
# app forward? Biased to over-match: a spurious overlay flash is cheap, an
# invisible agent taking over the screen is not. Naming the cue script or
# screen-pass buys nothing: the same triggers judge every command, and the plain
# `automation-cue.sh` / `screen-pass` calls match none of them.
drives_gui() {
  WHY="uses the mouse, keyboard or screen"

  # Rio's tour CLI drives his live browser.
  printf '%s' "$1" | "$(dirname "$0")/lib/cmd-invokes" 'tour\s+(run|probe)' &&
    { WHY="runs a guided tour in his browser"; return 0; }

  invokes="$(dirname "$0")/lib/cmd-invokes"
  printf '%s' "$1" | "$invokes" \
    '(click-tool|cliclick|screencapture|ax-dialog|tbshot|sc)' && return 0

  # Shortcuts run headless-ish but can raise UI.
  printf '%s' "$1" | "$invokes" 'shortcuts\s+run' && return 0

  # Opening a file, app or deeplink can front another app. Arguments named
  # "open" are inert; the shared parser checks command position.
  printf '%s' "$1" | "$invokes" 'open' &&
    { WHY="opens an app or file, which can pull it forward"; return 0; }

  # AppleScript that types, clicks, fronts an app, or throws up a dialog.
  # `display notification` is deliberately excluded: it steals nothing.
  if printf '%s' "$1" | "$invokes" 'osascript'; then
    printf '%s' "$1" | grep -Eq 'System Events|keystroke|key code|display dialog|activate|click at|perform action' &&
      { WHY="runs AppleScript that brings an app forward or clicks"; return 0; }
    # `osascript script.applescript`: judge the file, not the command text. An
    # unreadable script cannot be judged, so it counts.
    f="$(printf '%s' "$1" | grep -Eo "[^[:space:]'\"]+\.(applescript|scpt|js)" | head -1)"
    f="${f/#\~/$HOME}"
    if [ -n "$f" ]; then
      if [ -r "$f" ]; then
        grep -Eaq 'System Events|keystroke|key code|display dialog|activate|click at|perform action|\.frontmost|\.focus\(' "$f" || return 1
      fi
      WHY="runs an AppleScript file that brings an app forward or clicks"
      return 0
    fi
  fi

  return 1
}

# On the MacBook with Rio typing there: stdout is the seat line, status 0. Any
# other Mac, or Rio elsewhere, is status 1. A broken probe is logged loudly and
# counts as "Rio may be here", so a screen command still asks.
rio_at_this_macbook() {
  local host seat
  host="$(scutil --get LocalHostName 2>/dev/null)"
  host="${SEAT_HOST:-$host}"
  case "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')" in
    *macbook*) ;;
    *) return 1 ;;
  esac
  if ! seat="$("$(dirname "$0")/../agent-context/seat.sh" 2>&1)"; then
    pass_error "seat probe failed: $seat"
    return 0
  fi
  case "$seat" in
    *"agent workstation"*) return 1 ;; # on both Macs: the MacBook can be taken over
    "Seat: MacBook Air. Rio is typing here"*) return 0 ;;
  esac
  return 1
}

pass_error() {
  mkdir -p "$HOME/.local/state/agent-hooks"
  printf '%s ERROR guard: %s\n' "$(date -u +%FT%TZ)" "$*" >>"$HOME/.local/state/agent-hooks/screen-pass.log"
  echo "automation-guard: $*" >&2
}

# Ask Rio before the command runs. The prompt shows the command with the grant
# in front, so a yes runs the grant first (overlay up, pass written) and a no
# runs nothing and leaves no pass.
ask_for_pass() {
  local grant out
  grant="\"$pass\" grant '$SID'; "
  out="$(printf '%s' "$INPUT" | jq -c --arg g "$grant" --arg why "$WHY" '{hookSpecificOutput: {
      hookEventName: "PreToolUse", permissionDecision: "ask",
      permissionDecisionReason: ("Rio is at this MacBook and this command " + $why + ". Yes gives this session 5 minutes of screen control. The blue cue lasts up to 20 seconds. End the pass early with Cmd+Opt+Ctrl+Shift+Delete."),
      updatedInput: (.tool_input | .command = ($g + .command))}}')" ||
    { pass_error "could not build the ask for $SID"; return 1; }
  printf '%s\n' "$out"
}

# A pass is Rio's yes, never a session's own doing. Denied on every machine,
# Rio at the keyboard or not. (The hook's grant is prepended after this check.)
if [ "$EVENT" = PreToolUse ] && [ "$TOOL" = Bash ] &&
  printf '%s' "$CMD" | "$(dirname "$0")/lib/cmd-invokes" '(?:(?:ba|z)?sh\s+)?(?:\S*/)?screen-pass\s+grant'; then
  jq -nc '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
    permissionDecisionReason: "A screen pass is Rio'"'"'s yes to give. Run the screen command itself; at his MacBook he will be asked, and a yes starts the pass."}}' ||
    pass_error "could not build the deny for $SID"
  exit 0
fi

# Native CUA input is JavaScript, not a shell command. Classify by the tool
# name so every native call raises the cue before the tool executes.
case "$TOOL" in
  mcp__cua_repl.js | mcp__cua_repl__js)
    CMD="$(printf '%s' "$INPUT" | jq -c '.tool_input // {}')"
    ;;
  *) [ -n "$CMD" ] && drives_gui "$CMD" || exit 0 ;;
esac

# Claude shell commands at Rio's MacBook need a pass. A live pass for this
# session lets the command through and limits the requested cue time to the pass's
# remaining time. The cue script enforces its own 20-second cap.
ttl="$((stale_min * 60))"
if [ "$EVENT" = PreToolUse ] && [ "$TOOL" = Bash ] && [ -n "$SID" ] && rio_at_this_macbook; then
  if left="$("$pass" live "$SID")"; then
    ttl="$left"
  else
    ask_for_pass && exit 0
  fi
fi

# IDs distinguish overlapping identical calls. Older hook payloads without an
# ID retain the command-based key used by the original guard.
key="${CALL_ID:+call:$CALL_ID}"
[ -n "$key" ] || key="command:$CMD"
marker="$inflight/$(printf '%s' "$key" | md5 -q 2>/dev/null || printf '%s' "$key" | md5sum | cut -d' ' -f1)"

case "$EVENT" in
  PreToolUse)
    : >"$marker"
    "$cue" start "$ttl" >/dev/null 2>&1
    ;;
  PostToolUse)
    rm -f "$marker" 2>/dev/null
    # Another GUI command may still be running in a parallel tool call.
    [ -z "$(ls -A "$inflight" 2>/dev/null)" ] && ! "$pass" any && "$cue" stop >/dev/null 2>&1
    ;;
esac

exit 0
