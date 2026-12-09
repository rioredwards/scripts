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
python3 - "$tmp/a.out" <<'P'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
assert rows, "no findings"
for r in rows:
    assert set(r) == {"sensor", "key", "file", "value", "detail"}, r
    assert r["sensor"] == "lint" and isinstance(r["value"], int) and r["value"] >= 1, r
keys = {r["key"]: r for r in rows}
assert len(keys) == len(rows), "duplicate keys"
assert "fixture:m.py:F401" in keys and keys["fixture:m.py:F401"]["value"] == 2, keys.keys()
assert any(k.startswith("fixture:bad.sh:SC") for k in keys), keys.keys()
assert not any("skipped" in k for k in keys), "zsh file must be skipped"
P
# Adding lines above a finding must not change keys.
printf '# c\n# c\n' | cat - "$repo/m.py" > "$tmp/m.py" && cp "$tmp/m.py" "$repo/m.py"
"$root/smoke-alarm-sensors/lint" "$repo" > "$tmp/c.out"
cmp "$tmp/a.out" "$tmp/c.out"
[ -z "$("$root/smoke-alarm-sensors/fallow" "$repo")" ]
printf 'smoke-alarm-sensors: ok\n'
