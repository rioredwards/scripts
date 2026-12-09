"""Report text and inbox line for smoke-alarm (imported by the runner)."""
import os

HOME = os.path.expanduser("~")
MAX_ROWS = 200


def tilde(path):
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + "/") else path


def cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ")


def show(value):
    if value is None:
        return "-"
    return str(int(value)) if float(value).is_integer() else str(value)


def item_rows(name, keys, state):
    rows = []
    for key in sorted(keys, key=lambda k: (-(state["open"][k]["value"] or 0), k))[:MAX_ROWS]:
        item = state["open"][key]
        was = "new" if item["was"] is None else f"{show(item['was'])} -> {show(item['value'])}"
        rows.append(f"| {name} | `{cell(key)}` | {show(item['value'])} | {was} | {item['since']} | {cell(item['detail'])} |")
    if len(keys) > MAX_ROWS:
        rows.append(f"| {name} | ...and {len(keys) - MAX_ROWS} more | | | | |")
    return rows


def report(date, repos, skipped, results, dry):
    lines = [f"# Smoke alarm {date}{' (dry run)' if dry else ''}", "",
             f"Scanned {len(repos)} repos. Report only: nothing was changed. "
             "Accept an open item with `smoke-alarm accept KEY`.", ""]
    if skipped:
        lines += ["Skipped extra clones: " + ", ".join(f"{tilde(c)} (same remote as {tilde(k)})" for c, k in skipped), ""]
    broken = [r for r in results if r["error"]]
    if broken:
        lines += ["## Broken sensors", ""]
        lines += [f"- **{r['name']}** BROKE: {cell(r['error'])}" for r in broken]
        lines.append("")
    for title, part in (("New tonight", "new"), ("Still open", "open")):
        rows = []
        for r in results:
            if not r["error"] and r["summary"][part]:
                rows += item_rows(r["name"], r["summary"][part], r["state"])
        count = sum(len(r["summary"][part]) for r in results if not r["error"])
        lines += [f"## {title} ({count})", ""]
        if rows:
            lines += ["| sensor | key | value | was | since | detail |", "| --- | --- | --- | --- | --- | --- |", *rows]
        else:
            lines.append("None.")
        lines.append("")
    lines += ["## Sensors", "", "| sensor | findings | baselined | new | open | fixed | baseline lowered | seconds |",
              "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    for r in results:
        if r["error"]:
            lines.append(f"| {r['name']} | BROKE | | | | | | {r['seconds']:.0f} |")
            continue
        s, st = r["summary"], r["state"]
        note = " (first run)" if s["first"] else ""
        lines.append(f"| {r['name']}{note} | {len(r['findings'])} | {len(st['baseline'])} | {len(s['new'])} | "
                     f"{len(st['open'])} | {len(s['fixed'])} | {s['lowered']} | {r['seconds']:.0f} |")
    lines.append("")
    return "\n".join(lines)


def inbox_line(results, logfile):
    broken = [r["name"] for r in results if r["error"]]
    new = {r["name"]: len(r["summary"]["new"]) for r in results if not r["error"] and r["summary"]["new"]}
    if not broken and not new:
        return None
    still = sum(len(r["state"]["open"]) for r in results if not r["error"])
    parts = []
    if broken:
        parts.append("BROKE: " + ", ".join(broken))
    if new:
        parts.append(f"{sum(new.values())} new tonight (" + ", ".join(f"{k} {v}" for k, v in new.items()) + ")")
    return f"Smoke alarm: {'; '.join(parts)}; {still} still open. Report: {tilde(logfile)}"
