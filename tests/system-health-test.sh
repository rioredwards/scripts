#!/bin/bash
# system-health: overdue check silent at 0, one line at N > 0 (first 3 file:line), loud on failure,
# dry run writes nothing. Fake overdue and inbox commands; never the real PM inbox.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export SYSTEM_HEALTH_LOG="$tmp/log" SYSTEM_HEALTH_INBOX_CMD="$tmp/inbox"
printf '#!/bin/sh\necho "$@" >> "%s/inbox.out"\n' "$tmp" > "$tmp/inbox"; chmod +x "$tmp/inbox"
fake() { printf '#!/bin/sh\n%s\nexit %s\n' "$1" "${2:-0}" > "$tmp/overdue"; chmod +x "$tmp/overdue"; export SYSTEM_HEALTH_OVERDUE_CMD="$tmp/overdue"; }
fail() { echo "FAIL $*" >&2; exit 1; }

fake 'echo "overdue-review: 0 overdue"'
"$root/system-health" >/dev/null || fail "zero run exits 0"
[ ! -e "$tmp/inbox.out" ] || fail "zero must be silent"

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
echo ok
