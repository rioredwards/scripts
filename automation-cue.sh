#!/usr/bin/env bash
# Show/hide a fullscreen automation cue via Hammerspoon.
# Usage: automation-cue.sh start [timeout-seconds, max 20] | stop

set -euo pipefail

cmd="${1:-}"
ttl="${2:-20}"
if [[ ! "$ttl" =~ ^[0-9]*[1-9][0-9]*$ ]]; then
  echo "Timeout must be a positive number of seconds" >&2
  exit 1
fi

# macOS pgrep skips ancestors by default. Hammerspoon can launch this script.
if ! pgrep -ax Hammerspoon >/dev/null 2>&1; then
  if [[ "$cmd" == "start" ]]; then
    osascript -e 'display notification "Automation running, hands off" with title "Automation"'
  fi
  exit 0
fi

case "$cmd" in
  start)
    # Hammerspoon owns the deadline. Overlapping starts leave the visible cue's timer alone.
    lua="if not G_automationCueExpiry then "
    lua+="G_automationCueExpiry = hs.timer.doAfter(math.min($ttl, 20), function() "
    lua+="G_automationCueExpiry = nil; G_automationCueHide() end); G_automationCueShow() end"
    osascript -e "tell application \"Hammerspoon\" to execute lua code \"$lua\"" >/dev/null
    ;;
  stop)
    osascript -e 'tell application "Hammerspoon" to execute lua code "if G_automationCueExpiry then G_automationCueExpiry:stop(); G_automationCueExpiry = nil end; G_automationCueHide()"' >/dev/null
    ;;
  tune)
    osascript -e 'tell application "Hammerspoon" to execute lua code "G_automationCueTune()"' >/dev/null
    ;;
  *)
    echo "Usage: automation-cue.sh {start|stop|tune}" >&2
    exit 1
    ;;
esac
