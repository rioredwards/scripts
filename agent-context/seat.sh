#!/usr/bin/env bash
# Where Rio is replying from: this Mac, the other Mac, or his phone.
# Runs at SessionStart (via providers/10-machine.sh) and on every prompt
# (UserPromptSubmit), because he moves between devices mid-session.
#
#   seat.sh               one "Seat:" line
#   seat.sh --machine     "Machine:" line first (the SessionStart provider)
#   seat.sh --hook        the Seat line as UserPromptSubmit hook JSON, only when it
#                         differs from the last one this session got
#   seat.sh --antigravity the Seat line as Antigravity PreInvocation JSON (invocationNum == 0)
#
# Signal: keyboard/mouse idle time per Mac. Typing or clicking the prompt
# resets it to ~0 on the Mac he is at, so it answers "who just sent this"
# directly. Neither Mac touched recently while a prompt arrived = phone.
# Nothing else carries the device: transcripts and the desktop app stamp a
# phone prompt exactly like a desktop one (checked 10k+ entries, agent-skills#47).
#
# Replaced the old screen-lock + `who` check: an unlocked Mac said "Rio is
# here" for hours after he left, and it never saw the phone.
#
# Other Mac unreachable and offline on Tailscale = asleep, so not him either.
#
# Both Macs in use (one now, the other within BOTH_WINDOW): the Mini is his
# main screen and the MacBook is an agent workstation, to spread RAM and give
# agents a screen he can watch (Rio, 2026-11-26). Typing on the MacBook
# therefore also asks the Mini; typing on the Mini needs no SSH.
#
# --hook saves the line it sends to $SEAT_STATE_DIR/agent-seat-<session> and compares with it.
# SessionStart always sends (compaction drops the old line): --machine forgets the saved line and
# leaves the new one as .pending, which emit.sh confirms once the whole note is out. A note that
# never arrived therefore leaves nothing saved, and the next prompt sends the line.
#
# Test seams: SEAT_STATE_DIR, SEAT_HOST, SEAT_LOCAL_IDLE, SEAT_REMOTE_IDLE, SEAT_REMOTE_ERR,
# SEAT_REMOTE_ONLINE.

set -euo pipefail

THRESHOLD=60 # seconds of idle after which Rio is not at that Mac
BOTH_WINDOW=1200 # the other Mac used within this (its display-sleep time) = on both Macs

mode="${1:-}"
case "$mode" in ''|--machine|--hook|--antigravity) ;; *) echo "seat.sh: unknown flag: $mode" >&2; exit 1 ;; esac

is_antigravity=0
sid="${AGENT_SESSION_ID:-}" # set by emit.sh for --machine
if [ "$mode" = --antigravity ] || [ "$mode" = --hook ]; then
  payload=""
  [ -t 0 ] || payload="$(cat)"
  if [ "$mode" = --antigravity ] || [ "$(printf '%s' "$payload" | jq -r 'has("conversationId")' 2>/dev/null || true)" = "true" ]; then
    is_antigravity=1
    inv_num="$(printf '%s' "$payload" | jq -r '.invocationNum // 0' 2>/dev/null || echo 0)"
    case "$inv_num" in ''|*[!0-9]*) inv_num=0 ;; esac
    [ "$inv_num" -gt 0 ] && exit 0
  fi
  sid="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null || true)"
fi

host=${SEAT_HOST:-$(scutil --get LocalHostName)}
host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
case "$host" in
  *mac-mini*) machine="Mac Mini";    other="MacBook Air"; other_ssh=macbook other_ts=rios-macbook-air ;;
  *macbook*)  machine="MacBook Air"; other="Mac Mini";    other_ssh=mini    other_ts=rios-mac-mini ;;
  *) echo "seat.sh: unrecognized LocalHostName: $host" >&2; exit 1 ;;
esac

# Captured whole, then matched in-shell: piping ioreg into grep/awk under
# pipefail turns grep's early exit into SIGPIPE and a failed pipeline.
idle_from_ioreg() {
  local line=${1#*'"HIDIdleTime" = '}
  line=${line%%$'\n'*}
  [[ "$line" =~ ^[0-9]+$ ]] || { echo "no HIDIdleTime in ioreg output" >&2; return 1; }
  echo $((line / 1000000000))
}

ioreg_cmd="/usr/sbin/ioreg -r -c IOHIDSystem -k HIDIdleTime -d1"
local_idle=${SEAT_LOCAL_IDLE:-$(idle_from_ioreg "$($ioreg_cmd)")}

gui_warning="GUI side effects (open, screenshots, notifications, Reminders, \
Shortcuts) land on $machine's screen where he cannot see them. Route anything \
visual to his device. A macOS permission prompt (TCC) blocking a command on \
this Mac is not a serious blocker: tell Rio and wait, he approves it via \
Screen Sharing. Do not hang silently or build workarounds."

# Screen Sharing from the other Mac injects its mouse and keys here, so this
# Mac reads as active while Rio sits at the other one. While a session is
# open, ask the other Mac too and credit whichever saw input more recently
# (a tie goes to the other Mac, where the input started).
shared=${SEAT_SCREEN_SHARED:-$(netstat -an -p tcp | awk '$4 ~ /[.]5900$/ && $6 == "ESTABLISHED" { f = 1 } END { print f ? 1 : 0 }')}

tailscale_online() {
  /Applications/Tailscale.app/Contents/MacOS/Tailscale status --json \
    | jq -r --arg h "$other_ts." '.Peer[] | select(.DNSName | startswith($h)) | .Online'
}

# Sets remote_idle (seconds) or remote_err for the other Mac, and online when SSH failed.
# SSH to a sleeping Mac only fails after ConnectTimeout, and Tailscale knows sooner that it
# is offline. Ask both at once and drop the SSH attempt as soon as Tailscale says offline.
query_other() {
  remote_idle=${SEAT_REMOTE_IDLE:-}
  remote_err=${SEAT_REMOTE_ERR:-}
  [ -z "$remote_idle$remote_err" ] || return 0
  local out rc tmp ssh_pid ts_pid
  # MACBOOK_NO_WAKE: the Mini's ssh config runs macbook-wake before connecting,
  # which probes for 5s and waits up to 30s on a sleeping MacBook (past the hook
  # timeout). A sleeping MacBook should read as Unknown, not be woken per prompt.
  tmp=$(mktemp -d)
  MACBOOK_NO_WAKE=1 ssh -n -o BatchMode=yes -o ConnectTimeout=2 "$other_ssh" "$ioreg_cmd" >"$tmp/ssh" 2>&1 &
  ssh_pid=$!
  {
    echo "${SEAT_REMOTE_ONLINE:-$(tailscale_online)}" >"$tmp/online"
    [ "$(cat "$tmp/online")" != false ] || kill "$ssh_pid"
  } </dev/null >/dev/null 2>&1 &
  ts_pid=$!
  if wait "$ssh_pid" 2>/dev/null; then
    out=$(cat "$tmp/ssh")
    kill "$ts_pid" 2>/dev/null || true
    remote_idle=$(idle_from_ioreg "$out" 2>&1) || { remote_err=$remote_idle; remote_idle=""; }
  else
    rc=$?
    wait "$ts_pid" 2>/dev/null || true
    online=$(cat "$tmp/online")
    out=$(cat "$tmp/ssh")
    remote_err=${out##*$'\n'}
    remote_err=${remote_err:-ssh exited $rc with no output}
  fi
  rm -rf "$tmp"
}

here="Seat: $machine. Rio is typing here, GUI side effects land on his screen."
workstation="so this MacBook is an agent workstation: open windows and drive the pointer here."
if [ "$local_idle" -lt "$THRESHOLD" ] && [ "$shared" = 0 ]; then
  seat=$here
  if [ "$machine" = "MacBook Air" ]; then
    query_other
    if [ -n "$remote_err" ]; then
      seat="$here Could not check whether the Mac Mini (his main screen) is also in use ($remote_err), so do not take over this screen."
    elif [ "$remote_idle" -lt "$BOTH_WINDOW" ]; then
      seat="Seat: MacBook Air. Rio is typing here, but the Mac Mini, his main screen, is also in use (input $((remote_idle / 60))m ago), $workstation"
    fi
  fi
else
  query_other
  if [ -n "$remote_err" ] && [ -z "${online:-}" ]; then
    online=${SEAT_REMOTE_ONLINE:-$(tailscale_online)}
  fi
  if [ "$local_idle" -lt "$THRESHOLD" ]; then
    if [ -z "$remote_err" ] && [ "$remote_idle" -le "$local_idle" ]; then
      seat="Seat: $other. Rio is typing on the $other, viewing $machine over Screen Sharing. $gui_warning"
    else
      seat=$here
    fi
  elif [ -n "$remote_err" ] && [ "$online" = false ]; then
    seat="Seat: Phone (likely). $other is asleep (offline on Tailscale) and \
$machine has had no input for $((local_idle / 60))m. Keep replies short and \
skimmable, links tappable. $gui_warning"
  elif [ -n "$remote_err" ]; then
    seat="Seat: Unknown. Could not check $other ($remote_err), so Rio may be \
there or on his phone. $machine has had no input for $((local_idle / 60))m. $gui_warning"
  elif [ "$remote_idle" -lt "$THRESHOLD" ] && [ "$machine" = "MacBook Air" ] && [ "$local_idle" -lt "$BOTH_WINDOW" ]; then
    seat="Seat: Mac Mini. Rio is at the Mac Mini, his main screen; this MacBook beside it had input $((local_idle / 60))m ago, $workstation"
  elif [ "$remote_idle" -lt "$THRESHOLD" ]; then
    seat="Seat: $other. Rio is typing on the $other, not this Mac. $gui_warning"
  else
    away=$(( (local_idle < remote_idle ? local_idle : remote_idle) / 60 ))
    seat="Seat: Phone (likely). Neither Mac has had keyboard or mouse input \
for ${away}m. Keep replies short and skimmable, links tappable. $gui_warning"
  fi
fi

# The idle minutes tick up on every prompt without him moving, so they don't count as a change.
if [ "$is_antigravity" = 0 ] && [ -n "$mode" ] && [[ "$sid" =~ ^[A-Za-z0-9_-]+$ ]]; then
  sent="${SEAT_STATE_DIR:-/tmp}/agent-seat-$sid"
  key=$(printf '%s' "$seat" | sed -E 's/[0-9]+m/Nm/g')
  if [ "$mode" = --machine ]; then
    rm -f "$sent"
    sent+=.pending
  elif [ "$(cat "$sent" 2>/dev/null)" = "$key" ]; then
    exit 0
  fi
  (umask 077; printf '%s\n' "$key" >"$sent")
fi

case "$mode" in
  --machine) printf 'Machine: %s\n%s\n' "$machine" "$seat" ;;
  --hook|--antigravity)
    if [ "$is_antigravity" -eq 1 ]; then
      jq -nc --arg c "$seat" '{injectSteps:[{systemMessage:{systemMessage:$c}}]}'
    else
      jq -nc --arg c "$seat" '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$c}}'
    fi
    ;;
  *) echo "$seat" ;;
esac
