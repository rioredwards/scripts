#!/bin/sh
# run-all.sh: run every test in ~/scripts. Exits non-zero if any fails.
#   sh tests/run-all.sh
# Shell tests run via their own shebang (keyfor-test.sh needs zsh).
# Tests are hermetic (own temp dirs), so they run in parallel (JOBS, default: CPU count) and
# print in list order. Serial, the suite outgrew the nightly tool-check 300 s timeout.
set -u
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
cd "$root" || exit 1

JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN)}"
work="$(mktemp -d)" || exit 1
export RUN_ALL_WORK="$work"

# One command per line, in the order results print. No quoting: args are split on spaces.
{
  for t in tests/*-test.sh; do echo "./$t"; done
  echo "python3 tests/dev-lease-test.py"
  echo "python3 tests/tool-check-test.py"
  echo "python3 hooks/tests/test_shared_hooks.py"
  echo "python3 hooks/rules/test_rules.py"
  echo "sh hooks/rules/validate.sh"
} >"$work/list"
n=$(wc -l <"$work/list" | tr -d ' ')
awk '{print NR, $0}' "$work/list" >"$work/jobs"

xargs -P "$JOBS" -L1 sh -c '
  i=$1; shift
  s=$(date +%s)
  "$@" >"$RUN_ALL_WORK/$i.log" 2>&1 </dev/null
  echo "$? $(( $(date +%s) - s ))" >"$RUN_ALL_WORK/$i.rc"
' _ <"$work/jobs"

failed=""
i=0
while IFS= read -r cmd; do
  i=$((i + 1))
  printf '== %s\n' "$cmd"
  if [ ! -f "$work/$i.rc" ]; then
    echo "   FAIL (did not finish)"
    failed="$failed $cmd"
    continue
  fi
  read -r rc secs <"$work/$i.rc"
  if [ "$rc" = 0 ]; then
    echo "   ok (${secs}s)"
  else
    echo "   FAIL (exit $rc, ${secs}s)"
    sed 's/^/   | /' "$work/$i.log"
    failed="$failed $cmd"
  fi
done <"$work/list"

rm -rf "$work"
if [ -n "$failed" ]; then
  printf '\nFAILED:%s\n' "$failed"
  exit 1
fi
printf '\nall %s passed\n' "$n"
