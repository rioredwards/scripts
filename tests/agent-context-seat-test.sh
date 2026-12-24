#!/bin/sh
# Behavioural tests for agent-context/seat.sh (agent-skills#47).
# Idle times and the host are stubbed through env, so no ioreg or SSH runs.
#   sh tests/agent-context-seat-test.sh
set -eu
here="$(cd "$(dirname "$0")/.." && pwd)"
seat="$here/agent-context/seat.sh"

fail=0
check() { # name, expected-substring-or-!substring, output
  case "$2" in
    !*) if printf '%s' "$3" | grep -qF -- "${2#!}"; then echo "FAIL $1: found '${2#!}'"; fail=1; else echo "ok   $1"; fi ;;
    *)  if printf '%s' "$3" | grep -qF -- "$2"; then echo "ok   $1"; else echo "FAIL $1: missing '$2'"; echo "$3" | sed 's/^/     /'; fail=1; fi ;;
  esac
}

export SEAT_HOST=rios-mac-mini

export SEAT_SCREEN_SHARED=0

out="$(SEAT_LOCAL_IDLE=4 "$seat")"
check "typing here: this Mac"        "Seat: Mac Mini. Rio is typing here" "$out"
check "typing here: no SSH needed"   "!MacBook" "$out"

out="$(SEAT_LOCAL_IDLE=600 SEAT_REMOTE_IDLE=3 "$seat")"
check "other Mac: named"             "Seat: MacBook Air" "$out"
check "other Mac: GUI warning"       "land on Mac Mini's screen" "$out"

out="$(SEAT_SCREEN_SHARED=1 SEAT_LOCAL_IDLE=2 SEAT_REMOTE_IDLE=0 "$seat")"
check "screen shared: other Mac"     "Seat: MacBook Air. Rio is typing on the MacBook Air, viewing Mac Mini over Screen Sharing" "$out"

out="$(SEAT_SCREEN_SHARED=1 SEAT_LOCAL_IDLE=2 SEAT_REMOTE_IDLE=500 "$seat")"
check "screen shared, other idle: here" "Seat: Mac Mini. Rio is typing here" "$out"

out="$(SEAT_SCREEN_SHARED=1 SEAT_LOCAL_IDLE=2 SEAT_REMOTE_ERR="ssh: timed out" SEAT_REMOTE_ONLINE=true "$seat")"
check "screen shared, other unreachable: here" "Seat: Mac Mini. Rio is typing here" "$out"

out="$(SEAT_LOCAL_IDLE=600 SEAT_REMOTE_IDLE=900 "$seat")"
check "both idle: phone"             "Seat: Phone (likely)" "$out"
check "both idle: minutes shown"     "for 10m" "$out"

out="$(SEAT_LOCAL_IDLE=600 SEAT_REMOTE_ERR="ssh: connect timed out" SEAT_REMOTE_ONLINE=true "$seat")"
check "unreachable: loud unknown"    "Seat: Unknown. Could not check MacBook Air (ssh: connect timed out)" "$out"

out="$(SEAT_LOCAL_IDLE=600 SEAT_REMOTE_ERR="ssh: connect timed out" SEAT_REMOTE_ONLINE=false "$seat")"
check "other Mac asleep: phone"      "Seat: Phone (likely). MacBook Air is asleep" "$out"

# Real SSH path with a stub ssh on PATH: ioreg parsing, error capture, no wake.
stub="$(mktemp -d)"
trap 'rm -rf "$stub"' EXIT
cat >"$stub/ssh" <<'EOF'
#!/bin/sh
[ "${MACBOOK_NO_WAKE:-}" = 1 ] || { echo "wake not disabled" >&2; exit 9; }
case "$STUB_SSH" in
  idle) printf '+-o IOHIDSystem  <class IOHIDSystem>\n  {\n    "HIDIdleTime" = 900000000000\n  }\n' ;;
  down) printf 'Warning: noise\nssh: connect to host macbook port 22: Operation timed out\n' >&2; exit 255 ;;
  silent) exit 1 ;;
esac
EOF
chmod +x "$stub/ssh"

out="$(PATH="$stub:$PATH" STUB_SSH=idle SEAT_LOCAL_IDLE=600 "$seat")"
check "ssh: ioreg parsed, phone"     "Seat: Phone (likely). Neither Mac has had keyboard or mouse input for 10m" "$out"

out="$(PATH="$stub:$PATH" STUB_SSH=down SEAT_REMOTE_ONLINE=true SEAT_LOCAL_IDLE=600 "$seat")"
check "ssh down: last error line"    "Could not check MacBook Air (ssh: connect to host macbook port 22: Operation timed out)" "$out"

out="$(PATH="$stub:$PATH" STUB_SSH=silent SEAT_REMOTE_ONLINE=true SEAT_LOCAL_IDLE=600 "$seat")"
check "ssh silent fail: not phone"   "Could not check MacBook Air (ssh exited 1 with no output)" "$out"

out="$(SEAT_HOST=rios-macbook-air SEAT_LOCAL_IDLE=4 SEAT_REMOTE_IDLE=90 "$seat")"
check "both Macs: MacBook takeable"  "Rio is typing here, but the Mac Mini, his main screen, is also in use (input 1m ago), so this MacBook is an agent workstation: open windows and drive the pointer here" "$out"

out="$(SEAT_HOST=rios-macbook-air SEAT_LOCAL_IDLE=4 SEAT_REMOTE_IDLE=3600 "$seat")"
check "MacBook only: here"           "Seat: MacBook Air. Rio is typing here, GUI side effects land on his screen." "$out"
check "MacBook only: no takeover"    "!workstation" "$out"

out="$(SEAT_HOST=rios-macbook-air SEAT_LOCAL_IDLE=4 SEAT_REMOTE_ERR="ssh: timed out" "$seat")"
check "Mini unreachable: loud, no takeover" "Could not check whether the Mac Mini (his main screen) is also in use (ssh: timed out), so do not take over" "$out"

out="$(SEAT_LOCAL_IDLE=4 SEAT_REMOTE_IDLE=3 "$seat")"
check "typing on Mini: no takeover"  "!workstation" "$out"

out="$(SEAT_HOST=rios-macbook-air SEAT_LOCAL_IDLE=600 SEAT_REMOTE_IDLE=2 "$seat")"
check "at Mini, MacBook beside: workstation" "Seat: Mac Mini. Rio is at the Mac Mini, his main screen; this MacBook beside it had input 10m ago, so this MacBook is an agent workstation" "$out"

out="$(SEAT_HOST=rios-macbook-air SEAT_LOCAL_IDLE=3600 SEAT_REMOTE_IDLE=2 "$seat")"
check "at Mini, MacBook unused: not him" "Seat: Mac Mini. Rio is typing on the Mac Mini, not this Mac" "$out"
check "at Mini, MacBook unused: no workstation" "!workstation" "$out"

out="$(SEAT_LOCAL_IDLE=4 "$seat" --machine)"
check "--machine: Machine line"      "Machine: Mac Mini" "$out"
check "--machine: Seat line"         "Seat: Mac Mini" "$out"

out="$(SEAT_LOCAL_IDLE=4 "$seat" --hook </dev/null)"
check "--hook: event name"           '"hookEventName":"UserPromptSubmit"' "$out"
check "--hook: context"              '"additionalContext":"Seat: Mac Mini' "$out"

# Speaks only when the seat changed since a line that arrived.
export SEAT_STATE_DIR="$stub"
hook() { printf '{"session_id":"%s"}' "$1" | "$seat" --hook; }
out="$(SEAT_LOCAL_IDLE=4 hook s1)"
check "first prompt: sent"           "Seat: Mac Mini" "$out"
out="$(SEAT_LOCAL_IDLE=9 hook s1)"
check "same seat: quiet"             "!Seat" "$out"
out="$(SEAT_LOCAL_IDLE=600 SEAT_REMOTE_IDLE=900 hook s1)"
check "moved: sent"                  "Seat: Phone" "$out"
out="$(SEAT_LOCAL_IDLE=900 SEAT_REMOTE_IDLE=1200 hook s1)"
check "only minutes changed: quiet"  "!Seat" "$out"
out="$(SEAT_LOCAL_IDLE=4 hook s2)"
check "another chat: sent"           "Seat: Mac Mini" "$out"
ctx="$stub/ctx"; mkdir -p "$ctx/providers"
cp "$here/agent-context/emit.sh" "$seat" "$ctx/"; cp "$here/agent-context/providers/10-machine.sh" "$ctx/providers/"
start() { printf '{"session_id":"%s"}' "$1" | "$ctx/emit.sh" 2>/dev/null; }
out="$(SEAT_LOCAL_IDLE=4 start s1)"
check "chat start: always sent"      "Seat: Mac Mini" "$out"
out="$(SEAT_LOCAL_IDLE=4 hook s1)"
check "after chat start: quiet"      "!Seat" "$out"
out="$(SEAT_LOCAL_IDLE=4 start s1)"
check "after compaction: sent again" "Seat: Mac Mini" "$out"
printf '#!/bin/sh\nexit 1\n' >"$ctx/providers/20-broken.sh"; chmod +x "$ctx/providers/20-broken.sh"
out="$(SEAT_LOCAL_IDLE=4 start s1 || true)"
check "broken start note: nothing"   "!Seat" "$out"
out="$(SEAT_LOCAL_IDLE=4 hook s1)"
check "then the next prompt sends"   "Seat: Mac Mini" "$out"
AGENT_SESSION_ID=s3 SEAT_LOCAL_IDLE=4 "$seat" >/dev/null
out="$(SEAT_LOCAL_IDLE=4 hook s3)"
check "a plain look-up saves nothing" "Seat: Mac Mini" "$out"

# A sleeping Mac: Tailscale's answer ends the SSH wait.
printf '#!/bin/sh\nexec sleep 5\n' >"$stub/ssh"
t0=$(date +%s)
out="$(PATH="$stub:$PATH" SEAT_REMOTE_ONLINE=false SEAT_LOCAL_IDLE=600 "$seat")"
check "asleep: phone"                "Seat: Phone (likely). MacBook Air is asleep" "$out"
[ $(($(date +%s) - t0)) -lt 3 ] && echo "ok   asleep: no SSH wait" || { echo "FAIL asleep: waited for SSH"; fail=1; }

if SEAT_HOST=raspberrypi SEAT_LOCAL_IDLE=4 "$seat" >/dev/null 2>&1; then
  echo "FAIL unknown host: should exit non-zero"; fail=1
else
  echo "ok   unknown host fails loud"
fi

exit $fail
