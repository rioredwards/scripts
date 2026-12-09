#!/bin/sh
# Front-desk spike guard: the desk may only read/write inside its own state dir
# (reports + state.md). Keeps code, diffs and logs out of its context.
# review: 2026-12-22, keep if the front-desk spike stays in use, else delete.
dir="$HOME/.local/state/front-desk"
path=$(jq -r '.tool_input.file_path // .tool_input.path // empty')
case "$path" in
  "$dir"/*) exit 0 ;;
esac
echo "Front desk can only read or write files in $dir. Hand this to a worker instead: brief it and have it write a report there." >&2
exit 2
