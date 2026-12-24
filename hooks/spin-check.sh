#!/bin/bash
# Advisory direction check, switched by `agent-toggle spin-check`. Context gathering and review stay with native agents.
set -eu
umask 077
INPUT='{}'
if [ "$#" -eq 0 ]; then
  # Off exits before reading the input or starting Python.
  . "$HOME/scripts/agent-hooks-env.sh"
  case "${AGENT_SPIN_CHECK:-off}" in on|1|true|yes) ;; *) exit 0 ;; esac
  # Self-expiring like the audio and webview toggles, so `agent-toggle` always shows the real state.
  TTL="${AGENT_SPIN_CHECK_TTL_MIN:-4320}"
  case "$TTL" in *[!0-9]*) TTL=4320 ;; esac
  SINCE="${AGENT_SPIN_CHECK_SINCE:-}"
  case "$SINCE" in *[!0-9]*) SINCE='' ;; esac
  if [ "$TTL" -ne 0 ]; then
    if [ -z "$SINCE" ]; then
      "$HOME/scripts/agent-toggle" spin-check on >/dev/null
    elif [ "$(( $(date +%s) - SINCE ))" -ge "$(( TTL * 60 ))" ]; then
      "$HOME/scripts/agent-toggle" spin-check off >/dev/null
      exit 0
    fi
  fi
  INPUT=$(cat)
  . "$HOME/scripts/hooks/lib/delegate.sh"
  hook_is_delegate "$INPUT" && exit 0
fi
python3 - "$@" 3<<<"$INPUT" <<'PY'
import fcntl, json, os, pathlib, sys, time, uuid
root = pathlib.Path.home()/'.local/state'
path = root/'spin-check-trial.json'
args = sys.argv[1:]
now = int(time.time())

def reverse_lines(file, limit=64<<20):
    # Newest lines first, reading blocks from the end so long transcripts stay cheap.
    with open(file,'rb') as f:
        pos = f.seek(0,2); tail = b''; read = 0
        while pos > 0 and read < limit:
            step = min(1<<18,pos); pos -= step; read += step
            f.seek(pos)
            parts = (f.read(step)+tail).split(b'\n')
            tail = parts[0]
            for line in reversed(parts[1:]):
                if line.strip(): yield line
        if pos == 0 and tail.strip(): yield tail
def is_automated(payload):
    # Scheduled tasks, Codex automations and Codex memory jobs are not Rio's turns. Judged per turn.
    cwd = os.path.realpath(payload.get('cwd') or '')
    memories = os.path.realpath(str(pathlib.Path.home()/'.codex/memories'))
    if cwd == memories or cwd.startswith(memories+os.sep):
        return True
    prompt = (payload.get('prompt') or '').lstrip()
    if prompt.startswith(('<scheduled-task','<heartbeat>','Automation:')):
        return True
    tp = payload.get('transcript_path')
    if not tp or not os.path.isfile(tp):
        return False
    for raw in reverse_lines(tp):
        if b'task_started' not in raw and b'"user"' not in raw:
            continue  # cheap prefilter: most lines are neither
        d = json.loads(raw)
        body = d.get('payload') if isinstance(d.get('payload'),dict) else {}
        if body.get('type') == 'task_started':
            # Codex: the newest turn's trigger says who started it (composer = Rio).
            return str((body.get('turn_attribution') or {}).get('turn_trigger','')).startswith('automation')
        if d.get('type') == 'user' and isinstance(d.get('message'),dict):
            content = d['message'].get('content')
            if isinstance(content,list):
                content = ''.join(b.get('text','') for b in content if isinstance(b,dict) and b.get('type')=='text')
            if not isinstance(content,str) or not content.strip():
                continue  # tool results
            content = content.lstrip()
            if d.get('isMeta') or content.startswith(('<task-notification','<system-reminder','This session is being continued')):
                continue
            return content.startswith('<scheduled-task')
    return False
root.mkdir(parents=True, exist_ok=True)
with (root/'spin-check-trial.lock').open('a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        state = json.loads(path.read_text()) if path.exists() else dict(sessions={}, records=[])
        if not isinstance(state.get('sessions'),dict) or not isinstance(state.get('records'),list):
            raise ValueError('invalid state structure')
        command = args[0] if args else 'hook'
        output = None
        def record(kind, sid, fire=None, note=''):
            state['records'].append(dict(at=now, kind=kind, session=sid, fire=fire, note=note[:1000]))
            state['records'] = state['records'][-120:]
        if command == 'status':
            output = state
        elif command == 'result':
            sid, fire, outcome, note = args[1:]
            if outcome not in ('pass','corrected','disagreed','context-gap'):
                raise ValueError('outcome: pass, corrected, disagreed, context-gap')
            session = state['sessions'].get(sid,{})
            if session.get('pending') != fire:
                raise ValueError('receipt does not match the pending checkpoint')
            record(outcome, sid, fire, note)
            session['pending'] = None
        elif command == 'hook':
            try:
                payload = json.load(os.fdopen(3))
            except (ValueError, OSError):
                sys.exit(0)
            if not isinstance(payload,dict):
                sys.exit(0)
            sid = payload.get('session_id')
            event = payload.get('hook_event_name')
            if not sid or event not in ('PostToolUse','UserPromptSubmit'):
                sys.exit(0)
            if is_automated(payload):
                sys.exit(0)
            session = state['sessions'].setdefault(sid,dict(count=0,last_fire=0,pending=None))
            session['touched'] = now
            if event == 'UserPromptSubmit':
                session['count'] = 0
                # Native task notifications also submit prompts; keep the review receipt valid.
            else:
                session['count'] += 1
                if session['count'] >= 20 and now-session['last_fire'] >= 1800:
                    if session['pending']:
                        record('unacknowledged',sid,session['pending'])
                    fire = uuid.uuid4().hex[:12]
                    session.update(count=0,last_fire=now,pending=fire)
                    pointers = dict(session_id=sid, transcript_path=payload.get('transcript_path'), cwd=payload.get('cwd'), checkpoint=fire)
                    record('prompted',sid,fire,json.dumps(pointers))
                    brief = pathlib.Path.home()/'scripts/hooks/spin-check-review.md'
                    message = (
                        f'SpinCheck live trial checkpoint. Shared review brief: {brief}. '
                        f'Current evidence pointers: {json.dumps(pointers)}. '
                        'This approved trial calls for a fresh native read-only reviewer using that brief, '
                        'with no inherited parent conclusions. On Codex use Sol, fork_turns=none. '
                        'Receive its result before more consequential work; act on concrete findings or explain disagreement with evidence. '
                        f'Record the result: bash "$HOME/scripts/hooks/spin-check.sh" result {json.dumps(sid)} {fire} '
                        '<pass|corrected|disagreed|context-gap> "reviewer ID, evidence and action". '
                        'Do not ask Rio to supervise the review. This prompt establishes attempted delivery, not completed review.'
                    )
                    output = dict(hookSpecificOutput=dict(hookEventName='PostToolUse',additionalContext=message))
            ordered = sorted(state['sessions'],key=lambda s: state['sessions'][s].get('touched',0))
            for old in ordered[:-64]:
                if state['sessions'][old].get('pending'):
                    record('evicted-unacknowledged',old,state['sessions'][old]['pending'])
                del state['sessions'][old]
        else:
            raise ValueError('usage: status | result SESSION CHECKPOINT OUTCOME NOTE')
        if command != 'status':
            temp = path.with_suffix('.tmp')
            with temp.open('w') as handle:
                json.dump(state,handle,ensure_ascii=False)
            os.replace(temp,path)
        if output is not None:
            print(json.dumps(output,ensure_ascii=False))
    except (ValueError, KeyError, TypeError, OSError) as exc:
        print(f'SpinCheck trial infrastructure error: {exc}',file=sys.stderr)
        sys.exit(1)
PY
