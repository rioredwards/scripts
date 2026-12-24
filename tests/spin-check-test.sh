#!/bin/sh
set -eu
export SPIN_TEST_SCRIPT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)/hooks/spin-check.sh"
python3 - <<'PY'
import json, os, pathlib, re, subprocess, tempfile, time, unittest
SCRIPT = pathlib.Path(os.environ['SPIN_TEST_SCRIPT'])
class Trial(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = pathlib.Path(self.tmp.name)
        lib = self.home / 'scripts/hooks/lib'
        lib.mkdir(parents=True)
        (lib/'delegate.sh').symlink_to(SCRIPT.parent/'lib/delegate.sh')
        for name in ('agent-hooks-env.sh','agent-toggle','agent-knobs.json'):
            (self.home/'scripts'/name).symlink_to(SCRIPT.parent.parent/name)
        self.env = {k:v for k,v in os.environ.items() if not k.startswith(('AGENT_SPIN_CHECK','AGENT_HOOKS_'))}
        self.env['HOME'] = str(self.home)
        self.env.pop('AGENT_DELEGATE', None)
        self.payload = dict(session_id='root', cwd=str(self.home), hook_event_name='PostToolUse')
    def tearDown(self): self.tmp.cleanup()
    def call(self, *args, payload=None):
        p = subprocess.run(['bash',str(SCRIPT),*map(str,args)], input=json.dumps(payload or self.payload), text=True, capture_output=True, env=self.env)
        self.assertEqual(p.returncode,0,p.stderr)
        return json.loads(p.stdout) if p.stdout.strip() else None
    def toggle(self, *args):
        return subprocess.run([str(self.home/'scripts/agent-toggle'),*args], text=True, capture_output=True, env=self.env, check=True).stdout.strip()
    def shown(self):
        return next(k['value'] for k in json.loads(self.toggle('--json')) if k['name']=='spin-check')
    def enable(self): self.toggle('spin-check','on')
    def backdate(self, minutes):
        local = self.home/'.config/agent-hooks/local.sh'
        local.write_text(re.sub(r'(SPIN_CHECK_SINCE=)\d+', lambda m: m[1]+str(int(time.time())-minutes*60), local.read_text()))
    def status(self):
        return json.loads((self.home/'.local/state/spin-check-trial.json').read_text())
    def seed(self, sessions):
        state = self.home/'.local/state/spin-check-trial.json'
        data = json.loads(state.read_text()) if state.exists() else dict(records=[])
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps(dict(data,sessions=sessions)))
    def session(self, count=19, touched=0):
        return dict(count=count, last_fire=0, pending=None, touched=touched)
    def fire(self):
        self.seed({'root': self.session()})
        return self.call()
    def test_toggle_is_the_switch(self):
        self.assertEqual(self.shown() or 'off','off')
        self.assertIsNone(self.fire())
        self.enable()
        self.assertEqual(self.shown(),'on')
        self.assertIsNotNone(self.fire())
        self.toggle('spin-check','off')
        self.assertIsNone(self.fire())
    def test_auto_off_shows_in_the_toggle(self):
        self.enable(); self.backdate(4319)
        self.assertIsNotNone(self.fire())
        self.backdate(4321)
        self.assertIsNone(self.fire())
        self.assertEqual(self.shown(),'off')
        self.toggle('spin-check-ttl','0'); self.enable(); self.backdate(9999)
        self.assertIsNotNone(self.fire())
        self.assertEqual(self.shown(),'on')
    def test_off_stops_before_python_and_broken_state_is_loud(self):
        # A python3 that always fails proves off never reaches it.
        bin = self.home/'bin'; bin.mkdir()
        (bin/'python3').write_text('#!/bin/sh\nexit 9\n'); (bin/'python3').chmod(0o755)
        def hook(**env):
            return subprocess.run(['bash',str(SCRIPT)], input=json.dumps(self.payload), text=True, capture_output=True, env=dict(self.env,**env))
        broken = dict(PATH=f"{bin}:{self.env['PATH']}")
        self.assertEqual(hook(**broken).returncode,0)
        self.enable()
        self.assertEqual(hook(**broken).returncode,9)
        self.seed({}); (self.home/'.local/state/spin-check-trial.json').write_text('{broken')
        real = hook()
        self.assertEqual(real.returncode,1); self.assertIn('infrastructure error',real.stderr)
    def test_checkpoint_reset_cooldown_and_receipt(self):
        self.enable()
        self.seed({'root': self.session()})
        self.call(payload=dict(self.payload,hook_event_name='UserPromptSubmit'))
        self.assertEqual(self.call('status')['sessions']['root']['count'],0)
        self.seed({'root': self.session(count=18)})
        self.assertIsNone(self.call())
        result=self.call()
        self.assertIn('spin-check-review.md',result['hookSpecificOutput']['additionalContext'])
        status=self.status(); pending=status['sessions']['root']['pending']
        self.seed({'root': dict(self.session(), last_fire=int(time.time()), pending=pending)})
        self.assertIsNone(self.call())
        self.call(payload=dict(self.payload,hook_event_name='UserPromptSubmit'))
        self.assertEqual(self.status()['sessions']['root']['pending'],pending)
        self.call('result','root',pending,'pass','native reviewer transcript: test')
        self.assertIsNone(self.status()['sessions']['root']['pending'])
    def test_delegates_do_not_start_reviews(self):
        self.enable()
        self.seed({'root': self.session()})
        self.assertIsNone(self.call(payload=dict(self.payload,agent_id='child')))
        transcript=self.home/'child.jsonl'
        transcript.write_text(json.dumps({'type':'session_meta','payload':{'source':{'subagent':{'thread_spawn':{'parent_thread_id':'root'}}}}})+'\n')
        self.assertIsNone(self.call(payload=dict(self.payload,transcript_path=str(transcript))))
        self.assertEqual(self.status()['sessions']['root']['count'],19)
    def fire_with(self, extra):
        self.seed({extra['session_id']: self.session()})
        return self.call(payload=dict(self.payload,**extra))
    def test_automated_turns_are_skipped_but_rio_turns_count(self):
        self.enable()
        def lines(*rows): return ''.join(json.dumps(r)+'\n' for r in rows)
        def claude(text): return {'type':'user','message':{'role':'user','content':text}}
        def codex(trigger): return {'type':'event_msg','payload':{'type':'task_started','turn_attribution':{'turn_trigger':trigger}}}
        tool = {'type':'user','message':{'role':'user','content':[{'type':'tool_result','content':'x'}]}}
        def transcript(name, *rows):
            t = self.home/name; t.write_text(lines(*rows)); return str(t)
        mem = self.home/'.codex/memories'; mem.mkdir(parents=True)
        skipped = {
            'claude scheduled': dict(transcript_path=transcript('a.jsonl', claude('<scheduled-task name="x">\nrun'), tool, claude('This session is being continued from a previous conversation'), tool)),
            'claude scheduled prompt': dict(prompt='<scheduled-task name="x">'),
            'codex automation': dict(transcript_path=transcript('b.jsonl', codex('composer'), codex('automation_cron_scheduled'))),
            'codex heartbeat': dict(transcript_path=transcript('c.jsonl', codex('automation_heartbeat_scheduled'))),
            'codex automation prompt': dict(prompt='Automation: nightly\nAutomation ID: x'),
            'memory job': dict(cwd=str(mem)),
        }
        self.seed({'root': self.session()})
        for name, extra in skipped.items():
            self.assertIsNone(self.call(payload=dict(self.payload,**extra)), name)
            self.assertEqual(self.status()['sessions']['root']['count'],19, name)
        counted = dict(transcript_path=transcript('d.jsonl', claude('<scheduled-task name="x">'), claude('fix the bug please'), tool))
        counted2 = dict(transcript_path=transcript('e.jsonl', codex('automation_heartbeat_scheduled'), codex('composer')))
        for sid, extra in (('r1',counted), ('r2',counted2)):
            self.assertIsNotNone(self.fire_with(dict(extra,session_id=sid)))
    def test_bound(self):
        self.enable()
        self.seed({str(i): self.session(count=0, touched=i) for i in range(64)})
        self.call(payload=dict(self.payload,session_id='new'))
        self.assertLessEqual(len(self.status()['sessions']),64)
unittest.main()
PY
