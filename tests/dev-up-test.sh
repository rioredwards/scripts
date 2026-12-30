#!/bin/bash
# dev-up reuse path: a server already running for this checkout is probed before
# dev-up reports success (broken one -> exit 1, never auto-restarted), and a failing
# `portless list` is a loud error, not "nothing running". Stubbed portless/tailscale,
# a real local HTTP server whose cwd is the temp checkout.
set -eu

dev_up="$(cd "$(dirname "$0")/.." && pwd)/dev-up"
tmp="$(mktemp -d)"
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"; }
trap cleanup EXIT

fail() { echo "FAIL: $1"; exit 1; }

repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q
printf '#!/bin/sh\n' > "$repo/start_dev.sh"; chmod +x "$repo/start_dev.sh"
cat > "$tmp/server.py" <<'PY'
import http.server, sys
status, portfile = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(status); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write("%s %s" % (srv.server_port, __import__("os").getpid()))
srv.serve_forever()
PY
# tailscale/dev-url are only checked for existence; portless list is driven by files.
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/tailscale"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/dev-url"
cat > "$tmp/bin/portless" <<'STUB'
#!/bin/sh
[ "$1" = list ] || exit 0
[ -e "$PORTLESS_FAIL" ] && { echo "portless: proxy unreachable" >&2; exit 1; }
[ -r "$PORTLESS_ROUTE" ] && cat "$PORTLESS_ROUTE"
exit 0
STUB
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" DEV_LEASE_DIR="$tmp/leases" DEV_UP_REUSE_TIMEOUT=2
export PORTLESS_FAIL="$tmp/portless-fail" PORTLESS_ROUTE="$tmp/route"

serve() {  # serve <status>: server with cwd = repo, writes route file for portless list
  rm -f "$tmp/port"
  (cd "$repo" && exec python3 "$tmp/server.py" "$1" "$tmp/port") >/dev/null 2>&1 &
  i=0; while [ ! -s "$tmp/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  read -r port pid < "$tmp/port" || true; pids="$pids $pid"
  printf 'app (pid %s)\n  tailscale: http://127.0.0.1:%s\n' "$pid" "$port" > "$PORTLESS_ROUTE"
}
run() { out="$(cd "$repo" && "$dev_up" 2>&1)" && rc=0 || rc=$?; }

# Unknown arguments fail before anything is listed, started or stopped; --help prints usage.
cp "$tmp/bin/portless" "$tmp/portless.saved"
for t in portless pm2; do
  printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 1\n' "$t" "$tmp/arg-calls" > "$tmp/bin/$t"; chmod +x "$tmp/bin/$t"
done
for arg in --list --bogus list ""; do
  out="$(cd "$repo" && "$dev_up" "$arg" 2>&1)" && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "argument '$arg': exit $rc, want 2 ($out)"
  case "$out" in *"unknown argument"*) ;; *) fail "argument '$arg': unclear message ($out)" ;; esac
done
out="$(cd "$repo" && "$dev_up" --help 2>&1)" && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "--help: exit $rc ($out)"
case "$out" in *"dev-up -- <command...>"*) ;; *) fail "--help: no usage ($out)" ;; esac
[ ! -e "$tmp/arg-calls" ] || fail "arguments reached: $(cat "$tmp/arg-calls")"
mv "$tmp/portless.saved" "$tmp/bin/portless"; rm "$tmp/bin/pm2"
dev_ls="$(dirname "$dev_up")/dev-ls"
for args in "prune extra" "kill 1 2" "one two"; do
  out="$("$dev_ls" $args 2>&1)" && rc=0 || rc=$?
  case "$rc $out" in "2 "*"unexpected argument"*) ;; *) fail "dev-ls $args: exit $rc ($out)" ;; esac
done

serve 200
run
[ "$rc" -eq 0 ] || fail "healthy reuse: exit $rc ($out)"
case "$out" in *reused*) ;; *) fail "healthy reuse: no 'reused' ($out)" ;; esac
kill "$pid"

serve 500
run
[ "$rc" -eq 1 ] || fail "HTTP 500 reuse: exit $rc, want 1 ($out)"
case "$out" in *"answers HTTP 500"*"Not restarting"*) ;; *) fail "HTTP 500 reuse: unclear message ($out)" ;; esac
case "$out" in *reused*) fail "HTTP 500 reuse reported success ($out)" ;; esac
kill "$pid"

: > "$PORTLESS_FAIL"
run
[ "$rc" -eq 2 ] || fail "portless list failure: exit $rc, want 2 ($out)"
case "$out" in *"portless list failed"*) ;; *) fail "portless list failure: unclear message ($out)" ;; esac

# Resident Electron app has its own pm2 owner and readiness channel, no web route.
printf '{"name":"my-controls","scripts":{"dev":"electron-vite dev"}}' > "$repo/package.json"
cat > "$tmp/bin/pm2" <<'STUB'
#!/bin/sh
[ "$1" = jlist ] || exit 99
printf '[{"name":"my-controls","pm2_env":{"pm_cwd":"%s","status":"online"}}]' "$DESKTOP_CWD"
STUB
cat > "$tmp/bin/curl" <<'STUB'
#!/bin/sh
printf '%s' "$DESKTOP_HEALTH"
STUB
chmod +x "$tmp/bin/pm2" "$tmp/bin/curl"
export DESKTOP_CWD="$repo" DESKTOP_HEALTH='{"ok":true}'
run
[ "$rc" -eq 0 ] || fail "desktop reuse: exit $rc ($out)"
case "$out" in *"mycontrols-dev://tools/rios-day pm2=my-controls lease=untracked reused"*) ;; *) fail "desktop reuse: missing desktop link ($out)" ;; esac
export DESKTOP_HEALTH='{"ok":false}'
run
[ "$rc" -eq 1 ] || fail "unhealthy desktop: exit $rc ($out)"
export DESKTOP_HEALTH='{"ok":true}' DESKTOP_CWD="$tmp/other-checkout"
run
[ "$rc" -eq 1 ] || fail "different desktop checkout: exit $rc ($out)"

# Worktree naming: a detached or main worktree gets PORTLESS_PREFIX from its dir
# name (portless would give it the primary's bare name); a branch worktree and
# the primary checkout get none; a caller's PORTLESS_PREFIX wins. The pm2 stub
# records the prefix it was started with, then fails so nothing else runs.
wt_repo="$tmp/wt-repo"; mkdir -p "$wt_repo"
git -C "$wt_repo" init -q -b main
printf '#!/bin/sh\n' > "$wt_repo/start_dev.sh"; chmod +x "$wt_repo/start_dev.sh"
git -C "$wt_repo" add start_dev.sh
git -C "$wt_repo" -c user.name=t -c user.email=t@t commit -qm init
git -C "$wt_repo" worktree add -q --detach "$tmp/pr-661-before"
git -C "$wt_repo" worktree add -q -b feature/x "$tmp/branch-wt"
cat > "$tmp/bin/pm2" <<'STUB'
#!/bin/sh
case "$1" in
  start) printf '%s' "${PORTLESS_PREFIX-unset}" > "$PREFIX_SEEN"; exit 1 ;;
  jlist) echo '[]' ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$tmp/bin/pm2"
rm -f "$PORTLESS_ROUTE" "$PORTLESS_FAIL"
export PREFIX_SEEN="$tmp/prefix-seen" DEV_UP_LOG_DIR="$tmp/logs"
prefix_for() {  # prefix_for <dir> [prefix]: PORTLESS_PREFIX pm2 saw when dev-up started there
  rm -f "$PREFIX_SEEN"
  if [ $# -gt 1 ]; then
    (cd "$1" && PORTLESS_PREFIX="$2" "$dev_up" >"$tmp/prefix-out" 2>&1) || true
  else
    (cd "$1" && unset PORTLESS_PREFIX && "$dev_up" >"$tmp/prefix-out" 2>&1) || true
  fi
  cat "$PREFIX_SEEN" 2>/dev/null || echo "pm2 start not reached: $(tail -3 "$tmp/prefix-out")"
}
got="$(prefix_for "$tmp/pr-661-before")"
[ "$got" = pr-661-before ] || fail "detached worktree prefix: got '$got'"
got="$(prefix_for "$tmp/branch-wt")"
[ "$got" = unset ] || fail "branch worktree should keep portless naming: got '$got'"
got="$(prefix_for "$wt_repo")"
[ "$got" = unset ] || fail "primary checkout should have no prefix: got '$got'"
git -C "$wt_repo" worktree add -q --detach "$tmp/codex/a6bc/wt-repo"
got="$(prefix_for "$tmp/codex/a6bc/wt-repo")"
[ "$got" = a6bc ] || fail "Codex-layout worktree should use its parent dir: got '$got'"
got="$(prefix_for "$tmp/pr-661-before" mine)"
[ "$got" = mine ] || fail "caller PORTLESS_PREFIX should win: got '$got'"

# Agent session env never reaches the server: T3 Code kills processes that carry a
# finished session's tag, so pm2 must start without them.
cat > "$tmp/bin/pm2" <<'STUB'
#!/bin/sh
case "$1" in
  start) env > "$ENV_SEEN"; exit 1 ;;
  jlist) echo '[]' ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$tmp/bin/pm2"
export ENV_SEEN="$tmp/env-seen"
(cd "$wt_repo" && T3CODE_CLAUDE_CLI=u T3CODE_THREAD_ID=mcp:x CLAUDE_PID=1 CLAUDE_CODE_SESSION_ID=s CLAUDECODE=1 \
  KEEP_ME=1 "$dev_up" >"$tmp/env-out" 2>&1) || true
[ -s "$ENV_SEEN" ] || fail "session env: pm2 start not reached: $(tail -3 "$tmp/env-out")"
leaked="$(sed -nE 's/^(T3CODE_[A-Z_]*|CLAUDE_PID|CLAUDE_CODE_[A-Z_]*|CLAUDECODE)=.*/\1/p' "$ENV_SEEN" | tr '\n' ' ')"
[ -z "$leaked" ] || fail "session env leaked into pm2 start: $leaked"
grep -q '^KEEP_ME=1$' "$ENV_SEEN" || fail "session env scrub dropped an unrelated var"

# With 3 servers that may not be stopped, a fourth does not start: exit 3, all listed, no pm2 call.
cat > "$tmp/bin/pm2" <<'STUB'
#!/bin/sh
[ "$1" = jlist ] || { echo "$*" >> "$PM2_CALLS"; exit 0; }
printf '['
for i in 1 2 3; do
  [ "$i" = 1 ] || printf ','
  printf '{"pm_id":%s,"name":"dev-other-%s","pid":9999%s,"pm2_env":{"created_at":1000,"pm_cwd":"/w","pm_exec_path":"/x/portless","pm_out_log_path":"/nope"}}' "$i" "$i" "$i"
done
printf ']'
STUB
chmod +x "$tmp/bin/pm2"
mkdir -p "$tmp/pm2-home"; echo $$ > "$tmp/pm2-home/pm2.pid"
export PM2_CALLS="$tmp/pm2-calls"
out="$(cd "$wt_repo" && PM2_HOME="$tmp/pm2-home" "$dev_up" 2>&1)" && rc=0 || rc=$?
[ "$rc" -eq 3 ] || fail "limit: exit $rc, want 3 ($out)"
for want in "NOT STARTED" dev-other-1 dev-other-2 dev-other-3; do
  case "$out" in *"$want"*) ;; *) fail "limit: '$want' missing ($out)" ;; esac
done
[ ! -e "$PM2_CALLS" ] || fail "limit: refusal still ran pm2 $(cat "$PM2_CALLS")"

# Reclaim leaves a mid-boot app's mapping alone: backend not listening yet, but a live
# portless supervisor's route proxies to that port (tailscaleHttpsPort unset, as
# portless writes it). A mapping with no live owner is still reclaimed.
dead_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
orphan_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
mkdir -p "$tmp/portless-state"
printf '[{"hostname":"booting.localhost","port":%s,"pid":%s,"tailscaleHttpsPort":null},{"hostname":"gone.localhost","port":%s,"pid":999999,"tailscaleHttpsPort":null}]' \
  "$dead_port" "$$" "$orphan_port" > "$tmp/portless-state/routes.json"
cat > "$tmp/bin/tailscale" <<STUB
#!/bin/sh
if [ "\$1 \$2" = "serve status" ]; then
  printf '{"Web":{"host:8449":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:$dead_port"}}},"host:8451":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:$orphan_port"}}}}}'
  exit 0
fi
echo "\$*" >> "$tmp/serve-calls"; exit 0
STUB
chmod +x "$tmp/bin/tailscale"
rm -f "$tmp/serve-calls"
(cd "$wt_repo" && PORTLESS_STATE_DIR="$tmp/portless-state" "$dev_up" >"$tmp/reclaim-out" 2>&1) || true
grep -q -- '--https=8449 off' "$tmp/serve-calls" 2>/dev/null \
  && fail "reclaim removed a mid-boot app's mapping: $(cat "$tmp/reclaim-out")"
grep -q -- '--https=8451 off' "$tmp/serve-calls" 2>/dev/null \
  || fail "reclaim kept a mapping with no live owner: $(cat "$tmp/reclaim-out")"

echo "dev-up tests: ok"
