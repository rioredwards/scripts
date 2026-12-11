#!/bin/sh
# Regression coverage for command detection, missing completion and cue expiry.
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

root = Path.cwd()
with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    scripts = home / 'scripts'
    scripts.mkdir()
    cue = scripts / 'automation-cue.sh'
    cue.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$HOME/calls"\n')
    cue.chmod(0o755)
    env = {**os.environ, 'HOME': str(home), 'AGENT_AUTOMATION_CUE': 'on',
           'AGENT_AUTOMATION_CUE_STALE': '5'}
    calls = home / 'calls'
    markers = home / '.cache/automation-guard/inflight'

    def hook(event, command='', *, tool='Bash', field='command', call_id=None):
        subprocess.run(['bash', str(root / 'hooks/automation-guard.sh')],
                       input=json.dumps({'hook_event_name': event, 'tool_name': tool,
                                         'tool_use_id': call_id,
                                         'tool_input': {field: command}}),
                       text=True, env=env, check=True)

    for command in [
        "gh issue list --state open --search 'AlcoDens' && rg -n 'onPaste' apps/web",
        "echo open -a Safari", "git commit -m 'open -a Safari'",
        "rg screencapture file", "echo osascript System Events",
        "gh issue list --state open && echo '/Applications/Safari.app'",
    ]:
        hook('PreToolUse', command)
        assert not list(markers.iterdir()), command
        assert not calls.exists(), command

    # Exercise command-keyed completion once. The other commands test classification.
    hook('PreToolUse', 'open -a Safari')
    assert len(list(markers.iterdir())) == 1
    assert calls.read_text().splitlines()[-1] == 'start 300'
    hook('PostToolUse', 'open -a Safari')
    assert not list(markers.iterdir())
    assert calls.read_text().splitlines()[-1] == 'stop'

    for count, command in enumerate([
        'env FOO=1 /usr/bin/open -a Safari',
        'open file.txt && rg -n pattern file',
        "echo 'open -a Safari'; open file.txt",
        'echo hi && open "hammerspoon://test"', 'open "/Applications/Safari.app"',
        'screencapture /tmp/shot.png', 'shortcuts run Test',
        'if screencapture /tmp/shot.png; then echo ok; fi',
        'while cliclick p; do sleep 1; done', 'sudo -u rio cliclick p',
        'sudo -n -u rio /usr/bin/open -a Safari',
        'osascript -e \'tell application "System Events" to keystroke "a"\'',
    ], start=1):
        hook('PreToolUse', command)
        assert len(list(markers.iterdir())) == count, command
        assert calls.read_text().splitlines()[-1] == 'start 300'
    hook('Stop')
    assert not list(markers.iterdir())
    assert calls.read_text().splitlines()[-1] == 'stop'

    # Native CUA calls are GUI automation even without shell-like code.
    for tool in ['mcp__cua_repl.js', 'mcp__cua_repl__js']:
        hook('PreToolUse', 'await cua.getState();', tool=tool, field='code')
        assert len(list(markers.iterdir())) == 1
        assert calls.read_text().splitlines()[-1] == 'start 300'
        hook('PostToolUse', 'await cua.getState();', tool=tool, field='code')
        assert not list(markers.iterdir())
        assert calls.read_text().splitlines()[-1] == 'stop'

    # Codex shell payloads use cmd, and identical overlapping calls stay separate.
    for call_id in ['first', 'second']:
        hook('PreToolUse', 'open -a Safari', tool='exec_command', field='cmd', call_id=call_id)
    assert len(list(markers.iterdir())) == 2
    before = calls.read_text()
    hook('PostToolUse', 'open -a Safari', tool='exec_command', field='cmd', call_id='first')
    assert len(list(markers.iterdir())) == 1
    assert calls.read_text() == before
    hook('PostToolUse', 'open -a Safari', tool='exec_command', field='cmd', call_id='second')
    assert not list(markers.iterdir())
    assert calls.read_text().splitlines()[-1] == 'stop'

    # Arbitrary code is not treated as a shell command or a native CUA call.
    before = calls.read_text()
    hook('PreToolUse', 'open -a Safari', tool='other_tool', field='code')
    assert calls.read_text() == before
    for event in ['SessionEnd', 'SubagentStop']:
        hook('PreToolUse', 'open -a Safari')
        hook(event)
        assert not list(markers.iterdir())
        assert calls.read_text().splitlines()[-1] == 'stop'

    # A denied command has no PostToolUse. Any later event sweeps and hides it.
    hook('PreToolUse', 'open -a Safari')
    marker = next(markers.iterdir())
    os.utime(marker, (time.time() - 420, time.time() - 420))
    hook('PreToolUse', 'git status')
    assert not list(markers.iterdir())
    assert calls.read_text().splitlines()[-1] == 'stop'

    # An expired marker must not hide another command's active cue.
    hook('PreToolUse', 'open -a Safari')
    old = next(markers.iterdir())
    hook('PreToolUse', 'screencapture /tmp/shot.png')
    os.utime(old, (time.time() - 420, time.time() - 420))
    hook('PreToolUse', 'git status')
    assert len(list(markers.iterdir())) == 1
    assert calls.read_text().splitlines()[-1] == 'start 300'
    hook('Stop')
    assert not list(markers.iterdir())

    # Capture the actual Lua sent by the cue wrapper and exercise its timer.
    bin_dir = home / 'bin'
    bin_dir.mkdir()
    # Simulate Hammerspoon being an ancestor of this process.
    (bin_dir / 'pgrep').write_text('#!/bin/sh\n[ "$*" = "-ax Hammerspoon" ]\n')
    (bin_dir / 'osascript').write_text('#!/bin/sh\nprintf "%s" "$2" > "$HOME/apple"\n')
    for file in bin_dir.iterdir():
        file.chmod(0o755)
    env['PATH'] = str(bin_dir) + ':' + os.environ['PATH']

    def lua_for(*args):
        subprocess.run(['bash', str(root / 'automation-cue.sh'), *args], env=env, check=True)
        apple = (home / 'apple').read_text()
        return apple.split('execute lua code "', 1)[1][:-1]

    start = lua_for('start')
    oversized = lua_for('start', '9999999999999999999999999999999999999')
    short = lua_for('start', '002')
    stop = lua_for('stop')
    lua = '''
local visible, shows = false, 0
function G_automationCueShow()
  visible = true
  shows = shows + 1
end
function G_automationCueHide() visible = false end
hs = {timer = {doAfter = function(seconds, callback)
  return {seconds = seconds, callback = callback, stop = function(self) self.stopped = true end}
end}}
'''
    lua += start + '\nassert(visible and shows == 1)\nlocal first = G_automationCueExpiry\n'
    lua += 'assert(first.seconds == 20, "default timeout must be 20 seconds")\n'
    lua += oversized + '\nassert(shows == 1 and G_automationCueExpiry == first and not first.stopped)\n'
    # No PostToolUse, Stop or SessionEnd event is needed to hide the cue.
    lua += 'first.callback()\nassert(not visible and G_automationCueExpiry == nil)\n'
    lua += oversized + '\nassert(visible and G_automationCueExpiry.seconds == 20)\n'
    lua += 'G_automationCueExpiry.callback()\n'
    lua += short + '\nlocal last = G_automationCueExpiry\nassert(visible and last.seconds == 2)\n'
    lua += start + '\nassert(G_automationCueExpiry == last and not last.stopped)\n' + stop
    lua += '\nassert(last.stopped and G_automationCueExpiry == nil and not visible)\n'
    subprocess.run(['luajit', '-e', lua], check=True)
print('automation guard regressions passed')
PY
