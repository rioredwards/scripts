"""State file and ratchet logic for smoke-alarm (imported by the runner)."""
import json
import os


def load_state(path):
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as handle:
        state = json.load(handle)  # corrupt state raises: fail loud, never guess
    if not isinstance(state, dict) or not isinstance(state.get("baseline"), dict) or not isinstance(state.get("open"), dict):
        raise SystemExit(f"smoke-alarm: {path} is not a smoke-alarm state file")
    return state


def save_state(path, state):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(state, handle, indent=1, sort_keys=True)
    os.replace(tmp, path)


def grew(value, base):
    return value is not None and base is not None and value > base


def ratchet(state, findings, today):
    """Apply one run. Returns (new state, summary). state None = first run: baseline everything."""
    if state is None:
        baseline = {k: f["value"] for k, f in findings.items()}
        return {"baseline": baseline, "open": {}}, {"first": True, "new": [], "open": [], "fixed": [], "lowered": 0}
    baseline, still_open = dict(state["baseline"]), {}
    new, fixed, lowered = [], [], 0
    for key, item in state["open"].items():
        cur = findings.get(key)
        was = item.get("was")
        if cur is None or (was is not None and not grew(cur["value"], was)):
            fixed.append(key)
            continue
        still_open[key] = dict(item, value=cur["value"], file=cur["file"], detail=cur["detail"])
    for key, cur in findings.items():
        if key in still_open or key in fixed:
            continue
        if key not in baseline or grew(cur["value"], baseline[key]):
            was = baseline.get(key)
            still_open[key] = {"value": cur["value"], "was": was, "since": today, "file": cur["file"], "detail": cur["detail"]}
            new.append(key)
    for key in list(baseline):
        cur = findings.get(key)
        if cur is None:
            del baseline[key]
            lowered += 1
        elif key not in still_open and cur["value"] is not None and baseline[key] is not None and cur["value"] < baseline[key]:
            baseline[key] = cur["value"]
            lowered += 1
    summary = {"first": False, "new": new, "open": sorted(k for k in still_open if k not in new), "fixed": fixed, "lowered": lowered}
    return {"baseline": baseline, "open": still_open}, summary
