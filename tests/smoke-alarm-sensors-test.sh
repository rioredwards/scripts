#!/bin/sh
# Smoke-alarm lint sensor: JSON shape and key stability on a tiny fixture repo.
# The fallow sensor must skip a non-JS repo silently.
set -eu
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
export PATH
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/fixture"
mkdir "$repo"
git -C "$repo" init -q
printf '#!/bin/bash\nfoo=$(ls)\nexport BAR=$(date)\nrm -rf $1\n' > "$repo/bad.sh"
printf '#!/bin/zsh\necho $((1+\n' > "$repo/skipped"
printf 'import os\nimport sys\n' > "$repo/m.py"
git -C "$repo" add -A
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t git -C "$repo" commit -q -m init

"$root/smoke-alarm-sensors/lint" "$repo" > "$tmp/a.out"
"$root/smoke-alarm-sensors/lint" "$repo" > "$tmp/b.out"
cmp "$tmp/a.out" "$tmp/b.out"
python3 - "$tmp/a.out" "$(cd "$repo" && pwd)" <<'P'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
prefix = sys.argv[2]  # outside ~, so keys carry the full repo path
assert rows, "no findings"
for r in rows:
    assert set(r) == {"sensor", "key", "file", "value", "detail"}, r
    assert r["sensor"] == "lint" and isinstance(r["value"], int) and r["value"] >= 1, r
keys = {r["key"]: r for r in rows}
assert len(keys) == len(rows), "duplicate keys"
assert f"{prefix}:m.py:F401" in keys and keys[f"{prefix}:m.py:F401"]["value"] == 2, keys.keys()
assert any(k.startswith(f"{prefix}:bad.sh:SC") for k in keys), keys.keys()
assert not any("skipped" in k for k in keys), "zsh file must be skipped"
P
# Adding lines above a finding must not change keys.
printf '# c\n# c\n' | cat - "$repo/m.py" > "$tmp/m.py" && cp "$tmp/m.py" "$repo/m.py"
"$root/smoke-alarm-sensors/lint" "$repo" > "$tmp/c.out"
cmp "$tmp/a.out" "$tmp/c.out"
[ -z "$("$root/smoke-alarm-sensors/fallow" "$repo")" ]

# fallow failing on a JS repo breaks the sensor (exit 1, no partial output), never a quiet finding.
js="$tmp/js"
mkdir -p "$js" "$tmp/bin"
printf '{}\n' > "$js/package.json"
printf 'export const a = 1;\n' > "$js/a.js"
git -C "$js" init -q && git -C "$js" add -A
printf '#!/bin/sh\necho "fake npx: offline" >&2\nexit 1\n' > "$tmp/bin/npx"
chmod +x "$tmp/bin/npx"
if PATH="$tmp/bin:$PATH" "$root/smoke-alarm-sensors/fallow" "$js" > "$tmp/f.out" 2> "$tmp/f.err"; then
  echo "fallow: expected exit 1 when fallow fails" >&2; exit 1
fi
[ ! -s "$tmp/f.out" ] && grep -q 'fake npx: offline' "$tmp/f.err"

# hygiene duplicate keys survive editing every copy alike.
dup="$tmp/dup"
mkdir "$dup"
head -c 600 /dev/zero | tr '\0' 'x' > "$dup/one.txt"
cp "$dup/one.txt" "$dup/two.txt"
git -C "$dup" init -q && git -C "$dup" add -A
key() { "$root/smoke-alarm-sensors/hygiene" "$dup" | python3 -c 'import json,sys; print(*[json.loads(l)["key"] for l in sys.stdin if l.startswith("{\"sensor\": \"hygiene\", \"key\": \"dup:")])'; }
before="$(key)"
printf 'y\n' >> "$dup/one.txt" && cp "$dup/one.txt" "$dup/two.txt" && git -C "$dup" add -A
[ -n "$before" ] && [ "$before" = "$(key)" ] || { echo "hygiene: dup key changed after editing both copies ($before)" >&2; exit 1; }
printf 'smoke-alarm-sensors: ok\n'
