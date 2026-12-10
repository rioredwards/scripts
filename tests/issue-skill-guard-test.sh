#!/bin/sh
# issue-skill-guard: real `gh issue create/edit` runs are gated; quoted
# mentions (jq/grep patterns, messages) pass. Runs the real hook, no agent.
set -u

hook="$(cd "$(dirname "$0")/.." && pwd)/hooks/issue-skill-guard.sh"
sid="test-$$-$(date +%s)"
pass=0 fail=0

run() { jq -n --arg c "$1" --arg s "$sid" '{session_id: $s, tool_input: {command: $c}}' | bash "$hook"; }
check() {
  if run "$2" | grep -q '"deny"'; then got=blocked; else got=allowed; fi
  if [ "$got" = "$1" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL: want $1, got $got: $2" >&2; fi
}

check blocked 'gh issue create --title x --body y'
check blocked 'gh issue edit 12 --add-label bug'
check blocked 'cd ~/dev/app && gh issue create -t x -b y'
check blocked 'URL=$(gh issue create -t x -b y)'
check blocked 'echo "$(gh issue create -t x -b y)"'
check blocked 'RIO_X=1 gh issue edit 3 --body-file -'
check blocked "bash -c 'gh issue create -t x'"
check blocked "ssh mini 'cd app && gh issue edit 4 -b y'"
check blocked 'if true; then gh issue create -t x; fi'

check allowed "jq -r 'select(.command | test(\"gh issue create\"))' log.jsonl"
check allowed "jq 'select(.cmd | test(\"(gh issue create|gh issue edit)\"))' f"
check allowed 'grep -n "gh issue create" hooks/*.sh'
check allowed "rg 'x; gh issue edit' ."
check allowed 'git commit -m "guard: ignore quoted gh issue create mentions"'
check allowed 'gh api repos/o/r/issues/5/issue-field-values'
check allowed "gh api repos/o/r/issues --jq '.[].issue-field-values'"
check blocked 'gh api -X PATCH repos/o/r/issues/5 -f title=x'
check blocked 'gh api repos/o/r/issues/5 -F body=@file'
check allowed 'gh issue view 12'

# Help right after the subcommand prints usage and writes nothing, with or without the marker.
help_cases() {
  check allowed 'gh issue create --help'
  check allowed 'gh issue create --help | grep -i -- "--type\|--label"; gh --version'
  check allowed 'gh issue edit --help | grep -i parent; gh issue create -h | grep type'
  check blocked 'gh issue create --help; gh issue create -t x -b y'
  check blocked 'gh issue create --title x --help'
}
help_cases

touch "/tmp/claude-issue-skill-$sid"
help_cases
check allowed "gh issue create -R owner/repo --title x --label P2 --body 'y
Priority source: agent (P2). Session: $sid'"
rm -f "/tmp/claude-issue-skill-$sid"

echo "issue-skill-guard: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
