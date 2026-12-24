#!/bin/bash
# system-health: overdue check silent at 0, one line at N > 0 (first 3 file:line), loud on failure,
# dry run writes nothing. Fake overdue and inbox commands; never the real PM inbox.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export SYSTEM_HEALTH_LOG="$tmp/log" SYSTEM_HEALTH_INBOX_CMD="$tmp/inbox"
printf '#!/bin/sh\necho "$@" >> "%s/inbox.out"\n' "$tmp" > "$tmp/inbox"; chmod +x "$tmp/inbox"
fake() { printf '#!/bin/sh\n%s\nexit %s\n' "$1" "${2:-0}" > "$tmp/overdue"; chmod +x "$tmp/overdue"; export SYSTEM_HEALTH_OVERDUE_CMD="$tmp/overdue"; }
export SYSTEM_HEALTH_STATE_DIR="$tmp/state" SYSTEM_HEALTH_HOOKLOG_DIR="$tmp/hooklog" SYSTEM_HEALTH_RULES="$tmp/rules.json"
export SYSTEM_HEALTH_NOW="2026-12-10T12:00:00Z"
export SYSTEM_HEALTH_VOCABULARY="$tmp/vocabulary.md"; echo "glance: quick look" > "$tmp/vocabulary.md"
mkdir -p "$tmp/state" "$tmp/hooklog"; echo "2026-12-09T12:00:00Z" > "$tmp/state/hook-noise.last"  # overdue tests: noise check not due
fail() { echo "FAIL $*" >&2; exit 1; }

fake 'echo "overdue-review: 0 overdue"'
"$root/system-health" >/dev/null || fail "zero run exits 0"
[ ! -e "$tmp/inbox.out" ] || fail "zero must be silent"
grep -Eq 'disk-space: Data volume has [0-9]+\.[0-9] GiB free$' "$SYSTEM_HEALTH_LOG" || fail "disk space not recorded"

fake 'printf "%s\n" "~/a.md:3: 2026-12-01 | x" "~/b/c.md:10: 2026-12-02 | y" "~/d:7: 2026-12-03 | z" "~/e:1: 2026-12-04 | w" "overdue-review: 4 overdue"'
rm -f "$SYSTEM_HEALTH_LOG"
"$root/system-health" --dry-run >/dev/null || fail "dry run exits 0"
[ ! -e "$SYSTEM_HEALTH_LOG" ] || fail "dry run must not write the log"
[ ! -e "$tmp/inbox.out" ] || fail "dry run must write nothing"
"$root/system-health" >/dev/null || fail "N>0 run exits 0"
[ "$(cat "$tmp/inbox.out")" = "overdue-review status 4 notes past their review date: ~/a.md:3, ~/b/c.md:10, ~/d:7" ] || fail "inbox line wrong: $(cat "$tmp/inbox.out")"

rm "$tmp/inbox.out"
fake 'echo "FAIL rg exited 3" >&2' 2
if "$root/system-health" >/dev/null 2>&1; then fail "script failure must exit 1"; fi
fake 'echo garbage'
if "$root/system-health" >/dev/null 2>&1; then fail "missing count line must exit 1"; fi
fake 'printf "%s\n" "~/a.md:3: 2026-12-01 | x" "overdue-review: 2 overdue"'
if "$root/system-health" >/dev/null 2>&1; then fail "count mismatch must exit 1"; fi
[ ! -e "$tmp/inbox.out" ] || fail "failures must not write"
printf '#!/bin/sh\nexit 1\n' > "$tmp/inbox"
fake 'printf "%s\n" "~/a.md:3: 2026-12-01 | x" "overdue-review: 1 overdue"'
if "$root/system-health" >/dev/null 2>&1; then fail "inbox failure must exit 1"; fi
export SYSTEM_HEALTH_OVERDUE_CMD="$tmp/missing-script"
printf '#!/bin/sh\nexit 0\n' > "$tmp/inbox"
if "$root/system-health" >/dev/null 2>"$tmp/err"; then fail "unrunnable overdue script must exit 1"; fi
grep -q "FAIL overdue-review" "$SYSTEM_HEALTH_LOG" || fail "failure not in log"

# vocabulary-size: silent at the limit, one line past it, loud when the file is missing.
printf '#!/bin/sh\necho "$@" >> "%s/inbox.out"\n' "$tmp" > "$tmp/inbox"; rm -f "$tmp/inbox.out"
fake 'echo "overdue-review: 0 overdue"'
head -c 6000 /dev/zero | tr '\0' x > "$tmp/vocabulary.md"
"$root/system-health" >/dev/null || fail "list at the limit exits 0"
[ ! -e "$tmp/inbox.out" ] || fail "list at the limit must be silent"
printf x >> "$tmp/vocabulary.md"
"$root/system-health" >/dev/null || fail "list over the limit exits 0"
grep -q "^vocabulary-size status Vocabulary list is 6,001 characters" "$tmp/inbox.out" || fail "vocabulary line wrong: $(cat "$tmp/inbox.out")"
rm "$tmp/vocabulary.md"
if "$root/system-health" >/dev/null 2>&1; then fail "missing vocabulary must exit 1"; fi
echo "glance: quick look" > "$tmp/vocabulary.md"

# hook-noise: weekly gate, thresholds, state advance, dry run.
rm -f "$tmp/state/hook-noise.last" "$tmp/inbox.out"
printf '#!/bin/sh\necho "$@" >> "%s/inbox.out"\n' "$tmp" > "$tmp/inbox"
fake 'echo "overdue-review: 0 overdue"'
python3 - "$tmp" <<'PY'
import json, sys
tmp = sys.argv[1]
def row(ts, sess, agent, rule, **kw):
    d = {"ts": ts, "hook": "rules/run.sh", "event": "PreToolUse", "session": sess, "rule": rule, "decision": "allow", "nudged": True}
    if agent is not None: d["agent"] = agent
    d.update(kw); return json.dumps(d)
out = [row("2026-11-05T00:00:00Z", "old", None, "loud-old")]  # makes the log span 35 days
for i in range(3):  # three groups, each repeating 3 times -> repeats flagged
    out += [row("2026-12-08T10:00:00Z", f"s{i}", "main", "rep") for _ in range(3)]
for i in range(3):  # 6 fires per session over 3 sessions -> high rate (no agent key, so not a repeat)
    out += [row("2026-12-09T10:00:00Z", f"r{i}", None, "loud") for _ in range(6)]
out += [row("2026-12-09T10:00:00Z", "", "main", "sessionless")] * 20  # no session: ignored
out.append("{torn line")
open(tmp + "/hooklog/hooks.jsonl", "w").write("\n".join(out) + "\n")
json.dump({"rules": [{"id": i, "do": d} for i, d in
    [("rep", "remind"), ("loud", "remind"), ("loud-old", "remind"), ("sessionless", "remind"), ("idle", "remind"), ("guard", "deny")]]},
    open(tmp + "/rules.json", "w"))
PY
"$root/system-health" --dry-run >/dev/null || fail "noise dry run exits 0"
[ ! -e "$tmp/state/hook-noise.last" ] || fail "dry run must not advance the weekly state"
"$root/system-health" >/dev/null || fail "noise run exits 0"
line="$(cat "$tmp/inbox.out")"
printf '%s' "$line" | grep -q "^hook-noise status Hook noise this week: 3 reminders repeating within a session (rep x3)" || fail "repeat part wrong: $line"
printf '%s' "$line" | grep -q "high fire rate: loud 6/session" || fail "rate part wrong: $line"
printf '%s' "$line" | grep -q "3 rules never fired in 30 days on this Mac, delete candidates (loud-old, sessionless, idle)" || fail "never-fired part wrong (sessionless rows ignored, deny excluded): $line"
[ -s "$tmp/state/hook-noise.last" ] || fail "state advances after a successful write"
rm "$tmp/inbox.out"
"$root/system-health" >/dev/null || fail "gated run exits 0"
[ ! -e "$tmp/inbox.out" ] || fail "second run inside 7 days must be silent"
echo "2026-12-02T11:00:00Z" > "$tmp/state/hook-noise.last"  # 8 days ago: due again
"$root/system-health" >/dev/null || fail "due run exits 0"
[ -s "$tmp/inbox.out" ] || fail "due again after 7 days"
# compaction boundaries: 3 fires split by compactions is normal, not a repeat
python3 - "$tmp" <<'PY'
import json, sys
tmp = sys.argv[1]
out = [json.dumps({"ts": "2026-11-05T00:00:00Z", "hook": "x", "session": "o"})]
for i in range(3):
    out += [json.dumps({"ts": t, "hook": "rules/run.sh", "session": f"c{i}", "agent": "main", "rule": "rep", "decision": "allow", "nudged": True}) for t in ("2026-12-08T10:00:00Z", "2026-12-08T12:00:00Z", "2026-12-08T14:00:00Z")]
    out += [json.dumps({"ts": t, "hook": "compact-reanchor.sh", "session": f"c{i}"}) for t in ("2026-12-08T11:00:00Z", "2026-12-08T13:00:00Z")]
open(tmp + "/hooklog/hooks.jsonl", "w").write("\n".join(out) + "\n")
PY
rm -f "$tmp/inbox.out" "$tmp/state/hook-noise.last"
"$root/system-health" >/dev/null || fail "compaction run exits 0"
grep -q "repeating" "$tmp/inbox.out" 2>/dev/null && fail "compaction-split fires must not count as repeats: $(cat "$tmp/inbox.out")"
# quiet log: nothing crosses a threshold, silent, state advances
printf '{"ts":"2026-12-09T10:00:00Z","hook":"rules/run.sh","session":"a","rule":"rep","decision":"allow","nudged":true,"agent":"main"}\n' > "$tmp/hooklog/hooks.jsonl"
rm -f "$tmp/inbox.out" "$tmp/state/hook-noise.last"
"$root/system-health" >/dev/null || fail "quiet run exits 0"
[ ! -e "$tmp/inbox.out" ] || fail "quiet log must be silent"
[ -s "$tmp/state/hook-noise.last" ] || fail "quiet run still advances the state"
# a missing log is loud
rm -f "$tmp/hooklog/hooks.jsonl" "$tmp/state/hook-noise.last"
if "$root/system-health" >/dev/null 2>&1; then fail "missing hook log must exit 1"; fi
echo ok
