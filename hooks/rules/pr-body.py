"""Project inspectable PR body writes for the shared rules runner. Never execute the command."""
import json
from pathlib import Path
import re
import shlex
import sys


STRUCTURED = re.compile(
    r"(?:^|[._])(?P<op>pull_request_create|create_pull_request|"
    r"pull_request_(?:update|edit)|(?:update|edit)_pull_request)$"
)
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=.*", re.S)
# A flat shell word may contain adjacent quoted and unquoted pieces. Operators and
# unquoted newlines end this limited grammar. The existing rules handle compound calls.
# Consume an unquoted run as a whole. If a following delimiter is missing,
# backtracking cannot partition the same run into shorter adjacent pieces.
PLAIN_WORD = r"""[^\s'"\\;&|<>()]"""
WORD = re.compile(rf"""(?:{PLAIN_WORD}+(?!{PLAIN_WORD})|\\[^\n]|'[^']*'|"(?:[^"\\]|\\.)*")+""")
CHANGE_DIRECTORY = re.compile(r"^cd[ \t]+(" + WORD.pattern + r")[ \t]*&&[ \t]*")
LOC_SUBSTITUTION = re.compile(r"""^"\$\(pr-loc(?: [\w./~^:@{}+-]+)?\)""")
FLAGS_WITH_VALUES = {
    "--title", "-t", "--base", "-B", "--head", "-H", "--repo", "-R",
    "--label", "-l", "--add-label", "--remove-label", "--assignee", "-a",
    "--add-assignee", "--remove-assignee", "--reviewer", "-r", "--add-reviewer",
    "--remove-reviewer", "--milestone", "-m", "--project", "-p",
    "--add-project", "--remove-project", "--template", "-T",
    "--body", "-b", "--body-file", "-F",
}
SWITCHES = {
    "--draft", "-d", "--fill", "-f", "--fill-first", "--fill-verbose",
    "--no-maintainer-edit", "--remove-milestone", "--web", "-w",
}
PULLS_ENDPOINT = re.compile(r"/?repos/[^/\s]+/[^/\s]+/pulls(?:/\d+)?$")
API_VALUE_FLAGS = {
    "--method", "-X", "--header", "-H", "--hostname", "--jq", "-q",
    "--template", "-t", "--cache", "--input", "--raw-field", "-f", "--field", "-F",
}
API_SWITCHES = {"--include", "-i", "--paginate", "--slurp", "--silent", "--verbose"}


def words(command):
    fields = []
    offset = 0
    while offset < len(command):
        match = WORD.match(command, offset)
        if not match:
            return None
        raw = match[0]
        fields.append((shlex.split(raw)[0], raw))
        offset = match.end()
        if offset < len(command) and command[offset] not in " \t":
            return None
        offset += len(command[offset:]) - len(command[offset:].lstrip(" \t"))
    return fields


def completed_body(args, input_data, payload):
    result = {"body": "", "file_missing": False, "live_table": False, "long_ok": False}
    while args and ASSIGNMENT.fullmatch(args[0][0]):
        result["long_ok"] |= args.pop(0) == ("RIO_LONG_OK=1", "RIO_LONG_OK=1")
    if len(args) < 3 or Path(args[0][0]).name != "gh":
        return None
    if args[1][0] == "api":
        return api_body(args[2:], result, input_data, payload)
    if args[1][0] != "pr":
        return None
    operation = args[2][0]
    if operation not in {"create", "edit"}:
        return None
    args = iter(args[3:])
    has_body = False
    for value, raw in args:
        flag, eq, arg = value.partition("=")
        if flag in {"--help", "-h"}:
            return {}
        if flag in SWITCHES or not flag.startswith("-"):
            continue
        if flag not in FLAGS_WITH_VALUES and flag[:2] in {"-b", "-F"}:
            flag, eq, arg = flag[:2], "=", value[2:]
            raw = raw[2:]
        elif eq:
            raw = raw.partition("=")[2]
        if flag not in FLAGS_WITH_VALUES:
            return None
        if not eq:
            arg, raw = next(args, (None, ""))
        if flag in {"--body", "-b", "--body-file", "-F"}:
            has_body = True
            result.update(body=arg, live_table=False, file_missing=False)
            if flag in {"--body", "-b"}:
                # Preserve the established direct inline form when the shell will expand it.
                live = LOC_SUBSTITUTION.match(raw)
                if live:
                    result.update(body=arg[len(live[0]) - 1:], live_table=True)
            else:
                result["body"] = read_body_file(arg, raw, input_data, payload)
                result["file_missing"] = result["body"] is None
    return result if operation == "create" or has_body else {}


def api_body(args, result, input_data, payload):
    endpoint = method = input_file = None
    has_body = has_fields = False
    args = iter(args)
    for value, raw in args:
        flag, eq, arg = value.partition("=")
        if flag in API_SWITCHES:
            continue
        if not flag.startswith("-"):
            if endpoint is not None:
                return None
            endpoint = value
            continue
        if flag not in API_VALUE_FLAGS:
            return None
        if eq:
            raw = raw.partition("=")[2]
        else:
            arg, raw = next(args, ("", ""))
        if flag in {"--method", "-X"}:
            method = arg.upper()
        if flag == "--input":
            input_file = (arg, raw)
        if flag in {"--raw-field", "-f", "--field", "-F"}:
            has_fields = True
            if arg.startswith("body="):
                has_body = True
                body = arg[5:]
                if flag in {"--field", "-F"} and body.startswith("@"):
                    body = read_body_file(body[1:], "", input_data, payload)
                result.update(body=body, file_missing=body is None)
    if not endpoint or not PULLS_ENDPOINT.fullmatch(endpoint):
        return None
    method = method or ("POST" if input_file or has_fields else "GET")
    if method not in {"POST", "PATCH", "PUT"}:
        return {}
    if input_file:
        document = read_body_file(*input_file, input_data, payload)
        try:
            fields = json.loads(document or "")
        except ValueError:
            fields = None
        if not isinstance(fields, dict):
            return dict(result, body=None, file_missing=True)
        has_body = "body" in fields
        result.update(body=fields.get("body"), file_missing=False)
        if not isinstance(result["body"], str):
            result["body"] = ""
    return result if has_body or method == "POST" else {}


def literal_path(value, raw, input_data, payload):
    if not value or value == "-" or re.search(r"[$`*?\[\]{}]", value):
        return None
    path = Path(value)
    if raw.startswith("~/"):
        path = path.expanduser()
    if not path.is_absolute():
        path = Path(input_data.get("workdir") or input_data.get("cwd") or payload.get("cwd") or ".") / path
    return path


def read_body_file(value, raw, input_data, payload):
    path = literal_path(value, raw, input_data, payload)
    try:
        if path is not None and path.is_file():
            with path.open("rb") as stream:
                body = stream.read(1_048_577)
            if len(body) <= 1_048_576:
                return body.decode("utf-8")
    except (OSError, ValueError):
        pass
    return None


def inspect(payload):
    tool = payload.get("tool_name", "")
    input_data = payload.get("tool_input") or {}
    if not isinstance(input_data, dict):
        return None
    structured = STRUCTURED.search(tool)
    if structured:
        body = input_data.get("body")
        if body is None and "create" not in structured["op"]:
            return {}
        return {"body": body if isinstance(body, str) else ""}
    command = input_data.get("command", input_data.get("cmd", ""))
    if not isinstance(command, str):
        return None
    command = command.strip()
    cd = CHANGE_DIRECTORY.match(command)
    if cd:
        workdir = literal_path(shlex.split(cd[1])[0], cd[1], input_data, payload)
        if workdir is None:
            return None
        input_data = dict(input_data, workdir=str(workdir))
        command = command[cd.end():]
    args = words(command)
    if args is not None:
        return completed_body(args, input_data, payload)
    return None


if __name__ == "__main__":
    print(json.dumps(inspect(json.load(sys.stdin))))
