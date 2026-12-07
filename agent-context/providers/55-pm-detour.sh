#!/usr/bin/env bash
# During a planned focus block, give new sessions outside Straightaway
# the block name so the agent can offer a seed for a detour.
# Test overrides: PM_DETOUR_NOW (HH:MM), PM_DETOUR_JOURNAL (path).

set -euo pipefail

# The session's directory comes from the SessionStart payload (emit.sh exports it).
cwd="${AGENT_SESSION_CWD:-}"
[ -n "$cwd" ] || exit 0

# Check the main checkout too so Straightaway worktrees are exempt.
straightaway="$HOME/dev/straightaway"
case "$cwd" in "$straightaway"|"$straightaway"/*) exit 0 ;; esac
if common="$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
  case "$common" in "$straightaway"|"$straightaway"/*) exit 0 ;; esac
fi

journal="${PM_DETOUR_JOURNAL:-$HOME/dev/project-manager/journal/$(date +%F).md}"
[ -f "$journal" ] || exit 0
now="${PM_DETOUR_NOW:-$(date +%H:%M)}"

# Plan lines look like "- 07:45-09:15  Title  ·  why: ...".
block=$(awk -v now="$now" '
  /^## plan for /{on=1; next} /^## /{on=0}
  on && /^- [0-9][0-9]:[0-9][0-9]-[0-9][0-9]:[0-9][0-9]/ {
    win=substr($2,1,11); s=substr(win,1,5); e=substr(win,7,5)
    if (now >= s && now < e) {
      t=$0; sub(/^- [0-9:-]+ +/,"",t); sub(/ +·.*/,"",t)
      print win "  " t; exit
    }
  }' "$journal") || true
[ -n "$block" ] || exit 0

echo "Detour check: Rio's planned focus block is running now (${block%%  *}): ${block#*  }. If this session's work is a detour from it, open your next reply with one line that names the block and offers to file the detour as a one-line seed issue, then carry on with whatever Rio chooses."
