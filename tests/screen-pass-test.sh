#!/bin/bash
# The MacBook asks before a Claude shell command drives the screen; a yes is a 5-minute pass.
# Offline: seat.sh test seams, stub overlay, temp HOME.
set -eu
cd "$(dirname "$0")/.."
guard="${AUTOMATION_GUARD:-hooks/automation-guard.sh}"
home="$(mktemp -d)"; trap 'rm -rf "$home"' EXIT
mkdir -p "$home/scripts" "$home/dev"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$HOME/calls"\n' >"$home/scripts/automation-cue.sh"
chmod +x "$home/scripts/automation-cue.sh"
printf 'tell application "Google Chrome"\n  activate\nend tell\n' >"$home/focus.applescript"
printf 'return 1\n' >"$home/quiet.applescript"
pass="$PWD/hooks/lib/screen-pass"
export HOME="$home" AGENT_AUTOMATION_CUE=on SEAT_SCREEN_SHARED=0
at_macbook() { export SEAT_HOST=Rios-MacBook-Air SEAT_LOCAL_IDLE=5 SEAT_REMOTE_IDLE=99999; }
fail() { echo "FAIL: $*" >&2; exit 1; }

run() { # event session command -> hook stdout
  jq -nc --arg e "$1" --arg s "$2" --arg c "$3" \
    '{hook_event_name:$e,session_id:$s,tool_name:"Bash",tool_use_id:"t",tool_input:{command:$c}}' |
    bash "$guard"
}
asks() { run PreToolUse "$1" "$2" | jq -e '.hookSpecificOutput.permissionDecision=="ask"' >/dev/null; }
reset() { rm -rf "$home/.cache" "$home/calls" "$home/.local"; }

at_macbook
# The three 11-30 commands, and a plain open, ask with no pass and no overlay.
for c in "osascript $home/focus.applescript" "$HOME/dev/tour-hud/tour run x.json" "tour probe" "open -a Safari"; do
  reset
  out="$(run PreToolUse A "$c")"
  [ "$(echo "$out" | jq -r .hookSpecificOutput.permissionDecision)" = ask ] || fail "no ask: $c"
  echo "$out" | jq -e --arg c "$c" '.hookSpecificOutput.updatedInput.command | endswith($c)' >/dev/null || fail "command changed: $c"
  [ ! -e "$home/calls" ] && [ -z "$(ls "$home/.cache/automation-guard/pass" 2>/dev/null)" ] || fail "overlay or pass before yes: $c"
done
# Not screen commands: never ask.
for c in "osascript -e 'return 1'" "osascript $home/quiet.applescript" "ls" "git commit -m 'tour run'"; do
  asks A "$c" && fail "asked: $c"
done
# Yes: running the prompt's command text grants the pass and raises the overlay.
reset
cmd="$(run PreToolUse A 'tour run' | jq -r .hookSpecificOutput.updatedInput.command)"
sh -c "${cmd%tour run}true"
grep -q 'start 300' "$home/calls" || fail "no overlay on yes"
[ "$(($(wc -l <"$home/.local/state/agent-hooks/screen-pass.log")))" = 1 ] || fail "want one log line per pass"
# Same session runs on without asking, overlay held; Post does not drop it.
asks A 'tour probe' && fail "asked during a live pass"
run PostToolUse A 'tour probe' >/dev/null; run Stop A '' >/dev/null
grep -q '^stop' "$home/calls" && fail "overlay dropped during a live pass"
# A second session does not inherit it.
asks B 'tour probe' || fail "session B inherited the pass"
# Expiry: asks again.
echo 1 >"$home/.cache/automation-guard/pass/A"
asks A 'tour probe' || fail "no ask after expiry"
# Hotkey: ends every pass and hides the overlay.
sh -c "${cmd%tour run}true"
sh "$pass" end
sh "$pass" any && fail "pass survived the hotkey"
[ "$(tail -1 "$home/calls")" = stop ] || fail "hotkey left the overlay up"
asks A 'tour probe' || fail "no ask after the hotkey"
# Log stays bounded.
for i in $(seq 1100); do echo x >>"$home/.local/state/agent-hooks/screen-pass.log"; done
sh "$pass" grant A
[ "$(wc -l <"$home/.local/state/agent-hooks/screen-pass.log")" -le 1000 ] || fail "log unbounded"

# Rio elsewhere, or on both Macs (the MacBook is then a workstation): no ask.
export SEAT_LOCAL_IDLE=500; asks A 'tour run' && fail "asked with Rio away"
export SEAT_LOCAL_IDLE=5 SEAT_REMOTE_IDLE=30; asks A 'tour run' && fail "asked with Rio on both Macs"
# A broken probe still asks (and says so in the log).
reset; export SEAT_REMOTE_IDLE= SEAT_REMOTE_ERR=ssh-down; asks A 'tour run' || fail "no ask when the other Mac is unreachable"
# The Mac Mini: unchanged, overlay as before, never an ask.
reset; export SEAT_HOST=Rios-Mac-Mini SEAT_REMOTE_ERR=; asks A 'tour run' && fail "Mini asked"
grep -q 'start 300' "$home/calls" || fail "Mini lost its overlay"
echo "screen-pass-test: ok"
