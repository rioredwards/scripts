#!/bin/sh
# Front-desk spike guard: a desk may only read/write inside its own state dir
# (its session folder: ~/.local/state/front-desk for Straightaway, front-desk-system for PM and
# system), holding reports + state.md. Keeps code, diffs and logs out of its context.
# Applies only to the desk's own calls: frontmatter hooks of a `--agent` main
# session also fire inside its subagents, so workers (payload has `agent_id`,
# with an `agent_type` other than front-desk) pass through.
# review: 2026-12-22, keep if the front-desk spike stays in use, else delete.
input=$(cat)
caller=$(printf '%s' "$input" | jq -r 'if (.agent_id // "") != "" and .agent_type != "front-desk" then "worker" else "desk" end') || { echo "front-desk-paths: could not parse hook input" >&2; exit 2; }
[ "$caller" = worker ] && exit 0
dir=$(printf '%s' "$input" | jq -r '.cwd // empty')
case "$dir" in
  "$HOME/.local/state/front-desk" | "$HOME/.local/state/front-desk-"*) ;;
  *) echo "front-desk-paths: desk session folder '$dir' is not a front-desk state dir" >&2; exit 2 ;;
esac
path=$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.path // empty')
case "$path" in
  "$dir"/*) exit 0 ;;
esac
echo "Front desk can only read or write files in $dir. Hand this to a worker instead: brief it and have it write a report there." >&2
exit 2
