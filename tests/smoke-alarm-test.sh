#!/bin/bash
# smoke-alarm: the ratchet (first run baselines; new and grown keys flag and stay open; shrunk lowers;
# fixed closes; accept), quiet nights, broken sensors, dry run. Fake sensors and a COPY of
# pm_inbox.py in a throwaway dir: never the real inbox or state.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
real_inbox="$HOME/dev/project-manager/scripts/pm_inbox.py"
[ -f "$real_inbox" ] || { echo "smoke-alarm-test: $real_inbox missing" >&2; exit 1; }
python3 - "$root/smoke-alarm" "$real_inbox" <<'PY'
import glob, json, os, pathlib, shutil, subprocess, sys, tempfile

runner, real_inbox = sys.argv[1], sys.argv[2]
passed, failures = 0, []


def check(name, condition, detail=""):
    global passed
    if condition:
        passed += 1
    else:
        failures.append(f"{name}: {detail}")


FAKE = '''#!/usr/bin/env python3
import json, os, sys
name = os.path.basename(sys.argv[0])
if name in os.environ.get("FAKE_BREAK", "").split(","):
    print("fake: boom", file=sys.stderr); sys.exit(3)
for key, value in json.loads(open(os.environ["FAKE_FINDINGS"]).read()).get(name, {}).items():
    print(json.dumps({"sensor": name, "key": key, "file": key, "value": value, "detail": f"{key} is {value}"}))
'''

tmp = pathlib.Path(tempfile.mkdtemp()).resolve()
repo = tmp / "repo"
subprocess.run(["git", "init", "-q", str(repo)], check=True)
sensors = tmp / "sensors"
sensors.mkdir()
for name in ("alpha", "beta"):
    (sensors / name).write_text(FAKE)
    (sensors / name).chmod(0o755)
pm = tmp / "pm" / "scripts"
pm.mkdir(parents=True)
shutil.copy(real_inbox, pm / "pm_inbox.py")
inbox_dir = tmp / "pm" / "inbox"
state, logs, findings = tmp / "state", tmp / "logs", tmp / "findings.json"
marker = tmp / "enabled"
marker.write_text("")
env = dict(os.environ, SMOKE_ALARM_REPOS=str(repo), SMOKE_ALARM_SENSORS=str(sensors), SMOKE_ALARM_STATE=str(state),
           SMOKE_ALARM_LOG_DIR=str(logs), SMOKE_ALARM_PM_INBOX=str(pm / "pm_inbox.py"), SMOKE_ALARM_MARKER=str(marker),
           SMOKE_ALARM_DATE="2026-01-01", FAKE_FINDINGS=str(findings))
env.pop("FAKE_BREAK", None)


def run(found, *args, **extra):
    findings.write_text(json.dumps(found))
    return subprocess.run([runner, *args], capture_output=True, text=True, env=dict(env, **extra))


def st(name="alpha"):
    return json.loads((state / f"{name}.json").read_text())


def inbox_lines():
    return [l for f in sorted(glob.glob(str(inbox_dir / "*.md"))) for l in open(f).read().splitlines()]


# 1. first run baselines everything, flags nothing
out = run({"alpha": {"a": 10, "b": 5}, "beta": {"x": 1}})
check("first run exit", out.returncode == 0, out.stderr)
check("first run baseline", st()["baseline"] == {"a": 10, "b": 5} and st()["open"] == {}, st())
check("first run no inbox", inbox_lines() == [], inbox_lines())
check("first run report", (logs / "2026-01-01.md").exists(), list(logs.iterdir()) if logs.exists() else "no logs")

# 2. nothing changed: quiet
out = run({"alpha": {"a": 10, "b": 5}, "beta": {"x": 1}})
check("quiet exit", out.returncode == 0, out.stderr)
check("quiet no inbox", inbox_lines() == [], inbox_lines())

# 3. new key and grown value flag
out = run({"alpha": {"a": 12, "b": 5, "c": 1}, "beta": {"x": 1}})
check("flag exit", out.returncode == 0, out.stderr)
check("flag open", set(st()["open"]) == {"a", "c"}, st()["open"])
check("flag grown keeps baseline", st()["baseline"].get("a") == 10, st()["baseline"])
lines = inbox_lines()
check("flag one inbox line", len(lines) == 1 and "2 new tonight (alpha 2)" in lines[0] and "2 still open" in lines[0], lines)
report = (logs / "2026-01-01.md").read_text()
check("flag report lists", "`a`" in report and "10 -> 12" in report and "`c`" in report, report)

# 4. shrunk value lowers the baseline; open items stay open but are not new again
out = run({"alpha": {"a": 12, "b": 3, "c": 1}, "beta": {"x": 1}})
check("shrink baseline", st()["baseline"].get("b") == 3, st()["baseline"])
check("shrink still open", set(st()["open"]) == {"a", "c"}, st()["open"])
check("shrink no new inbox line", len(inbox_lines()) == 1, inbox_lines())
check("shrink report still open", "## Still open (2)" in (logs / "2026-01-01.md").read_text(), "")

# 5. fixed: back to baseline, or gone
out = run({"alpha": {"a": 9, "b": 3}, "beta": {"x": 1}})
check("fixed closes", st()["open"] == {}, st()["open"])
check("fixed lowers to new value", st()["baseline"] == {"a": 9, "b": 3}, st()["baseline"])

# 6. accept
out = run({"alpha": {"a": 9, "b": 3, "d": 7}, "beta": {"x": 1}})
check("accept setup", "d" in st()["open"], st()["open"])
out = subprocess.run([runner, "accept", "d"], capture_output=True, text=True, env=env)
check("accept exit", out.returncode == 0, out.stderr)
check("accept baselines", st()["baseline"].get("d") == 7 and st()["open"] == {}, st())
out = subprocess.run([runner, "accept", "nope"], capture_output=True, text=True, env=env)
check("accept unknown fails", out.returncode == 1, out.returncode)

# 7. a broken sensor is loud and its baseline is untouched
before = st("beta")
out = run({"alpha": {"a": 9, "b": 3, "d": 7}}, FAKE_BREAK="beta")
check("broken exit 1", out.returncode == 1, out.returncode)
check("broken beta state untouched", st("beta") == before, st("beta"))
check("broken inbox line", any("BROKE: beta" in line and "0 still open from successful sensors" in line
                               for line in inbox_lines()), inbox_lines())
report = (logs / "2026-01-01.md").read_text()
check("broken report", "**beta** BROKE" in report and "Scan incomplete (1/2 sensors succeeded)" in report
      and "## Still open (0 from successful sensors)" in report, report)

before = (st(), st("beta"))
out = run({}, FAKE_BREAK="alpha,beta")
check("total failure exit and state", out.returncode == 1 and (st(), st("beta")) == before, out.stdout)
report = (logs / "2026-01-01.md").read_text()
check("total failure report", "Scan incomplete (0/2 sensors succeeded)" in report
      and "## Still open (unavailable)" in report and "## New tonight (unavailable)" in report, report)
check("total failure inbox", any("BROKE: alpha, beta" in line and "findings unavailable" in line
                                and "0 still open" not in line for line in inbox_lines()), inbox_lines())

# 8. malformed output counts as broken
(sensors / "gamma").write_text("#!/bin/sh\necho 'not json'\n")
(sensors / "gamma").chmod(0o755)
out = run({"alpha": {"a": 9, "b": 3, "d": 7}, "beta": {"x": 1}})
check("malformed exit 1", out.returncode == 1 and not (state / "gamma.json").exists(), out.stdout)
(sensors / "gamma").unlink()

# 9. dry run writes nothing
before, count = st(), len(inbox_lines())
out = run({"alpha": {"a": 9, "b": 3, "d": 7, "e": 2}, "beta": {"x": 1}}, "--dry-run")
check("dry exit", out.returncode == 0, out.stderr)
check("dry no state", st() == before, st())
check("dry no inbox", len(inbox_lines()) == count, inbox_lines())
check("dry prints", "1 new tonight (alpha 1)" in out.stdout, out.stdout[-400:])

# 10. no marker: a real run does nothing
out = run({"alpha": {"z": 1}}, SMOKE_ALARM_MARKER=str(tmp / "missing"))
check("no marker", out.returncode == 0 and "not enabled" in out.stdout and "z" not in st()["open"], out.stdout)

shutil.rmtree(tmp)
print(f"smoke-alarm-test: {passed} passed, {len(failures)} failed")
for f in failures:
    print("  FAIL", f)
sys.exit(1 if failures else 0)
PY
