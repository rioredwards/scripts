#!/bin/sh
# Front-desk spike guard: a desk may write only inside its own state dir (its session folder:
# ~/.local/state/front-desk for Straightaway, front-desk-system for PM and system) and may read
# its own and the sibling desk's, holding reports + state.md + handoffs. Keeps code, diffs and
# logs out of its context.
# Applies only to the desk's own calls: frontmatter hooks of a `--agent` main
# session also fire inside its subagents, so workers (payload has `agent_id`,
# with an `agent_type` other than front-desk) pass through.
# review: 2026-12-22, keep if the front-desk spike stays in use, else delete.
input=$(cat)
caller=$(printf '%s' "$input" | jq -r 'if (.agent_id // "") != "" and .agent_type != "front-desk" then "worker" else "desk" end') || { echo "front-desk-paths: could not parse hook input" >&2; exit 2; }
[ "$caller" = worker ] && exit 0
dir=$(printf '%s' "$input" | jq -r '.cwd // empty')
case "$dir" in
  "$HOME/.local/state/front-desk" | "$HOME/.local/state/front-desk-system") ;;
  *) echo "front-desk-paths: desk session folder '$dir' is not a front-desk state dir" >&2; exit 2 ;;
esac
tool=$(printf '%s' "$input" | jq -r '.tool_name // empty')
path=$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.path // empty')
# Resolve symlinks so a link cannot leave the desk folders.
case "$path" in /*) ;; *) echo "front-desk-paths: path '$path' is not absolute" >&2; exit 2 ;; esac
# Walk up to the nearest existing ancestor (a new subfolder is fine); a dangling link on the way is not.
anc=$path; rest=
while [ ! -e "$anc" ]; do
  [ ! -L "$anc" ] || { echo "front-desk-paths: dangling symlink '$anc'" >&2; exit 2; }
  rest=/$(basename "$anc")$rest; anc=$(dirname "$anc")
done
case "$rest/" in */../*) echo "front-desk-paths: '..' in new path '$path'" >&2; exit 2 ;; esac
anc=$(realpath "$anc") || { echo "front-desk-paths: cannot resolve '$path'" >&2; exit 2; }
path=$anc$rest
dir=$(realpath "$dir")
case "$path" in
  "$dir"/*) exit 0 ;;
esac
if [ "$tool" = Read ]; then
  case "$path" in
    "$(realpath "$HOME/.local/state/front-desk")"/* | "$(realpath "$HOME/.local/state/front-desk-system")"/*) exit 0 ;;
  esac
fi
echo "Front desk can write only in $dir, and read there or in the other desk's folder (~/.local/state/front-desk or front-desk-system). Hand anything else to a worker: brief it and have it write a report there." >&2
exit 2
