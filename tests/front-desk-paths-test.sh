#!/bin/sh
# front-desk-paths: each desk's own Read/Write stays inside its session folder; its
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
check "system desk reads SA desk" 2 "{\"cwd\":\"$sys\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$dir/state.md\"}}"
check "SA desk reads system desk" 2 "{\"cwd\":\"$dir\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$sys/state.md\"}}"
check "desk outside a desk folder" 2 "{\"cwd\":\"$HOME/dev\",\"agent_type\":\"front-desk\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$HOME/dev/x\"}}"
check "desk as subagent outside" 2 '{"agent_id":"a1","agent_type":"front-desk","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "worker read outside" 0 '{"agent_id":"a2","agent_type":"general-purpose","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "worker write outside" 0 '{"agent_id":"a3","agent_type":"core:investigator","tool_name":"Write","tool_input":{"file_path":"/tmp/x"}}'
check "empty agent_id is the desk" 2 '{"agent_id":"","agent_type":"front-desk","tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}'
check "bad payload blocks" 2 '{bad'
echo "front-desk-paths: ok"
