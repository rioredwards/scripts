#!/bin/sh
# front-desk-paths: each desk writes only in its session folder and reads its own or the sibling desk's; its
# workers (subagent payloads carry agent_id) are not limited. Payload shapes are
# from real captures on 2026-12-08 (desk via `claude --agent front-desk`).
set -eu

hook="$(cd "$(dirname "$0")/.." && pwd)/hooks/front-desk-paths.sh"
dir="$HOME/.local/state/front-desk"
sys="$HOME/.local/state/front-desk-system"
fail() { echo "FAIL: $1"; exit 1; }
# check <name> <want-exit> <payload>
check() {
  rc=0; printf '%s' "$3" | sh "$hook" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$2" ] || fail "$1: exit $rc, want $2"
}

check "desk read outside" 2 '{"cwd":"'"$dir"'","agent_type":"front-desk","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "desk write outside" 2 '{"cwd":"'"$dir"'","agent_type":"front-desk","tool_name":"Write","tool_input":{"file_path":"/tmp/x"}}'
check "desk read inside" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/state.md\"}}"
check "system desk reads its own" 0 "{\"cwd\":\"$sys\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$sys/state.md\"}}"
check "system desk reads SA desk" 0 "{\"cwd\":\"$sys\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/state.md\"}}"
check "SA desk reads system desk" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$sys/state.md\"}}"
check "system desk writes SA desk" 2 "{\"cwd\":\"$sys\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/state.md\"}}"
check "dotdot escape" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/../../../../etc/hosts\"}}"
check "desk outside a desk folder" 2 "{\"cwd\":\"$HOME/dev\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$HOME/dev/x\"}}"
check "desk as subagent outside" 2 '{"agent_id":"a1","agent_type":"front-desk","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "worker read outside" 0 '{"agent_id":"a2","agent_type":"general-purpose","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "worker write outside" 0 '{"agent_id":"a3","agent_type":"core:investigator","tool_name":"Write","tool_input":{"file_path":"/tmp/x"}}'
check "empty agent_id is the desk" 2 '{"agent_id":"","agent_type":"front-desk","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "bad payload blocks" 2 '{bad'
# symlinks and lookalike cwd (scratch dir; links removed after)
tmp=$(mktemp -d); ln -s /etc/hosts "$dir/.tl-out"; ln -s /tmp "$dir/.tl-dir"; touch "$sys/.tl-target"; ln -s "$sys/.tl-target" "$dir/.tl-sib"
ln -s "$tmp/nope" "$dir/.tl-dangle"; ln -s "$sys/nope-xyz" "$dir/.tl-dangle-sib"
trap 'rm -f "$dir/.tl-dir" "$sys/.tl-target" "$dir/.tl-out" "$dir/.tl-sib" "$dir/.tl-dangle" "$dir/.tl-dangle-sib"; rm -rf "$tmp"' EXIT
check "symlink out of desk read" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/.tl-out\"}}"
check "symlink to sibling write" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/.tl-sib\"}}"
check "dangling symlink write" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/.tl-dangle\"}}"
check "dangling symlink to sibling write" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/.tl-dangle-sib\"}}"
check "new subfolder write" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/nodir/x.md\"}}"
check "symlink to sibling read" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/.tl-sib\"}}"
check "lookalike cwd" 2 "{\"cwd\":\"$sys-extra\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$sys-extra/x\"}}"
check "write new file in own folder" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/reports/new-file-xyz.md\"}}"
check "new nested subfolder write" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/a-new/b-new/x.md\"}}"
check "new subfolder in sibling write" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$sys/a-new/x.md\"}}"
check "new subfolder outside" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/tmp/a-new/x.md\"}}"
check "new path via dotdot" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/a-new/../../x.md\"}}"
check "new path under outside symlink" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/.tl-dir/new/x.md\"}}"
check "new path under dangling symlink" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/.tl-dangle/new/x.md\"}}"
check "new path with dots in name" 0 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$dir/new..name/file..md\"}}"
echo "front-desk-paths: ok"
