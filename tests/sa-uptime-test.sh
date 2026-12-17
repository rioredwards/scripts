#!/bin/bash
# sa-uptime: up, down, flaky-then-up, still-down, recovery, alert-route failure, dry run.
# A local HTTP server plays production; fake text/inbox commands log their args. Never the real
# network, phone or PM inbox.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$root/sa-uptime" <<'PY'
import json, os, pathlib, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

script = sys.argv[1]
passed, failures = 0, []
def check(name, cond, detail=""):
    global passed
    if cond: passed += 1
    else: failures.append(f"{name}: {detail}")

responses = []   # queue of (code, body) served in order; last one repeats
hits = []
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        hits.append(self.path)
        code, body = responses.pop(0) if len(responses) > 1 else responses[0]
        self.send_response(code); self.end_headers(); self.wfile.write(body.encode())
    def log_message(self, *a): pass
srv = HTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{srv.server_port}/api/health"

tmp = pathlib.Path(tempfile.mkdtemp())
sent = tmp / "sent.log"
fake = tmp / "fake"
fake.write_text('#!/bin/sh\nroute="$1"; shift\n[ -f "$FAKE_FAIL" ] && grep -qx "$route" "$FAKE_FAIL" && { echo "boom" >&2; exit 3; }\necho "$route: $*" >> "$FAKE_SENT"\n')
fake.chmod(0o755)
failfile = tmp / "fail"

def run(*args):
    env = dict(os.environ, SA_UPTIME_URL=url, SA_UPTIME_STATE_DIR=str(tmp / "state"),
               SA_UPTIME_LOG=str(tmp / "log"), SA_UPTIME_RETRY_DELAY="0",
               SA_UPTIME_TEXT_CMD=f"{fake} text", SA_UPTIME_INBOX_CMD=f"{fake} inbox",
               FAKE_SENT=str(sent), FAKE_FAIL=str(failfile))
    return subprocess.run([script, *args], env=env, capture_output=True, text=True, timeout=60)
def out(): return sent.read_text() if sent.exists() else ""
def reset(): sent.unlink(missing_ok=True); hits.clear()
def state(): return json.loads((tmp / "state/state.json").read_text())

OK = (200, '{"ok":true}')
# up: exit 0, no alert
responses[:] = [OK]; r = run()
check("up exit", r.returncode == 0, r.stderr); check("up silent", out() == "")
# down (503 x3): retries then one text + one inbox line
reset(); responses[:] = [(503, "no")]; r = run()
check("down exit 0", r.returncode == 0, r.stdout + r.stderr)
check("down retried 3 times", len(hits) == 3, str(hits))
check("down text", "text: URGENT: SA Next production DOWN: HTTP 503" in out(), out())
check("down inbox", "inbox: SA Next production health check failed" in out(), out())
# still down: no second alert
reset(); r = run()
check("still-down exit 0", r.returncode == 0); check("still-down silent", out() == "", out())
# recovery: one text + inbox
reset(); responses[:] = [OK]; r = run()
check("recovery text", "text: SA Next production RECOVERED" in out(), out())
check("recovery inbox", "inbox: SA Next production health check recovered" in out(), out())
reset(); r = run(); check("up again silent", out() == "")
# flaky then up: 503, 503, ok -> healthy, no alert
reset(); responses[:] = [(503, "x"), (503, "x"), OK]; r = run()
check("flaky exit", r.returncode == 0); check("flaky silent", out() == "", out()); check("flaky 3 hits", len(hits) == 3)
# 200 but bad body: down at once, no retry
reset(); responses[:] = [(200, '{"ok":false}')]; r = run()
check("bad body no retry", len(hits) == 1, str(hits)); check("bad body alert", "lacks" in out(), out())
# 404 is final, no retry; still down so silent
reset(); responses[:] = [(404, "x")]; r = run()
check("404 no retry", len(hits) == 1); check("404 silent (still down)", out() == "")
# recover, then connection refused (retryable) -> alert
responses[:] = [OK]; run(); reset()
srv_port = srv.server_port; srv.shutdown(); srv.server_close()
r = run()
check("refused alert", "text: URGENT" in out() and "inbox:" in out(), out() + r.stderr)
# alert route failure: exit 1, failed route retried next run, sent route not repeated
srv = HTTPServer(("127.0.0.1", srv_port), H); threading.Thread(target=srv.serve_forever, daemon=True).start()
responses[:] = [OK]; run(); reset()
srv.shutdown(); srv.server_close()
failfile.write_text("text\n")
r = run()
check("route fail exit 1", r.returncode == 1, str(r.returncode))
check("inbox still sent", "inbox:" in out() and "text:" not in out(), out())
check("pending kept", state()["pending"] is True)
failfile.unlink(); reset()
r = run()
check("retry exit 0", r.returncode == 0, r.stdout)
check("retry only text", out().startswith("text: URGENT") and "inbox" not in out(), out())
reset(); r = run(); check("then silent", out() == "")
# dry run: prints, sends nothing, writes nothing
(tmp / "state/state.json").unlink()
log_file = tmp / "log"
log_before = b"x\n" * 5000
log_file.write_bytes(log_before)
log_mtime = log_file.stat().st_mtime_ns
r = run("--dry-run")
check("dry exit 0", r.returncode == 0, r.stderr)
check("dry prints", all(s in r.stdout for s in ("attempt 1 failed", "DOWN:", "would send text: URGENT", "would send inbox")), r.stdout)
check("dry sends nothing", out() == "" and not (tmp / "state/state.json").exists())
check("dry leaves log untouched", log_file.read_bytes() == log_before and log_file.stat().st_mtime_ns == log_mtime)
# corrupt state fails loud
(tmp / "state").mkdir(exist_ok=True); (tmp / "state/state.json").write_text("{nope")
r = run("--dry-run")
check("dry corrupt state prints error", r.returncode == 1 and "ERROR:" in r.stdout, r.stdout)
check("dry error leaves log untouched", log_file.read_bytes() == log_before and log_file.stat().st_mtime_ns == log_mtime)
r = run(); check("corrupt state exit 1", r.returncode == 1)
check("normal error persisted and trimmed the log", "ERROR:" in log_file.read_text() and len(log_file.read_text().splitlines()) <= 520)

print(f"sa-uptime-test: {passed} passed, {len(failures)} failed")
for f in failures: print("FAIL", f)
sys.exit(1 if failures else 0)
PY
