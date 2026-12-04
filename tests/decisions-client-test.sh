#!/bin/sh
set -eu

sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
mkdir "$sandbox/bin"
cat > "$sandbox/bin/keyfor" <<'EOF'
#!/bin/sh
printf '%s\n' fake-key
EOF
cat > "$sandbox/bin/curl" <<'EOF'
#!/bin/sh
cat > "$CLIENT_CAPTURE"
case "$CLIENT_REPLY" in
  choice) printf '%s\n200' '{"answers":[{"type":"choice","name":"target","choice":"Visible label","confidence":0.91}]}' ;;
  predicate) printf '%s\n200' '{"answers":[{"type":"predicate","name":"fit","probability":0.8}]}' ;;
  error) printf '%s\n400' '{"error":{"message":"Bad question"}}' ;;
esac
EOF
chmod +x "$sandbox/bin/keyfor" "$sandbox/bin/curl"
export OPENAI_CALL_COUNT_DIR="$sandbox/count" OPENAI_DAILY_CALL_CAP=10
export CLIENT_CAPTURE="$sandbox/captured" PATH="$sandbox/bin:$PATH"
. ./hooks/lib/decisions-lib.sh

export CLIENT_REPLY=choice
request='{"model":"gpt-6-luna","input":"sample","questions":[{"type":"choice","name":"target","choices":[{"value":"Visible label"}]}]}'
answer="$(printf '%s' "$request" | decisions_request 3)"
[ "$(cat "$CLIENT_CAPTURE")" = "$request" ]
printf '%s' "$answer" | jq -e '.answers[0].choice == "Visible label" and .answers[0].confidence == 0.91' >/dev/null

export CLIENT_REPLY=predicate
answer="$(decisions_ask sample '[{"name":"fit","instructions":"Does it fit?"}]' 3)"
jq -e '.questions[0].type == "predicate"' "$CLIENT_CAPTURE" >/dev/null
printf '%s' "$answer" | jq -e '.p.fit == 0.8 and .refused == []' >/dev/null

export CLIENT_REPLY=error
if printf '%s' "$request" | decisions_request 3 >"$sandbox/stdout" 2>"$sandbox/stderr"; then exit 1; fi
[ ! -s "$sandbox/stdout" ]
[ "$(cat "$sandbox/stderr")" = "HTTP 400 Bad question" ]
answer="$(decisions_ask sample '[]' 3)"
printf '%s' "$answer" | jq -e '.error == "HTTP 400 Bad question"' >/dev/null
