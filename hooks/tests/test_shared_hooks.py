import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SessionFooter(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.td = Path(self.temp.name)
        gh = self.td / 'gh'
        gh.write_text('''#!/bin/sh
set -eu
case "$3" in
  https://github.com/acme/app/issues/12) file="$FOOTER_TEST_DIR/issue" ;;
  https://github.com/acme/app/pull/34) file="$FOOTER_TEST_DIR/pr" ;;
  *) exit 1 ;;
esac
case "$2" in
  view) cat "$file" ;;
  edit) cat > "$file"; printf '%s\\n' "$1 $3" >> "$FOOTER_TEST_DIR/edits" ;;
  *) exit 1 ;;
esac
''')
        gh.chmod(0o755)
        for kind in ('issue', 'pr'):
            (self.td / kind).write_text('Original body\n\nSession: prior-session\n')

    def run_hook(self, command, response, sid='new-session', key='command'):
        payload = {'session_id': sid, 'tool_input': {key: command}, 'tool_response': response}
        r = subprocess.run(['bash', str(ROOT / 'hooks/issue-session-footer.sh')],
                           input=json.dumps(payload), text=True, capture_output=True,
                           env={**os.environ, 'PATH': f'{self.td}:{os.environ["PATH"]}',
                                'FOOTER_TEST_DIR': str(self.td)}, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def test_create_and_edit_both_kinds(self):
        for kind, segment, number in [('issue', 'issues', 12), ('pr', 'pull', 34)]:
            url = f'https://github.com/acme/app/{segment}/{number}'
            self.run_hook(f'gh {kind} create --title x --body y', url)
            self.run_hook(f'gh {kind} edit {number} --title z', {'stdout': url})
            body = (self.td / kind).read_text()
            self.assertEqual(body, 'Original body\n\nSession: prior-session\n\nSession: new-session\n')
        self.assertEqual(len((self.td / 'edits').read_text().splitlines()), 2)

    def test_codex_cmd_payload(self):
        self.run_hook('gh pr create --title x --body y',
                      {'output': 'https://github.com/acme/app/pull/34'}, key='cmd')
        self.assertIn('Session: new-session', (self.td / 'pr').read_text())

    def test_quoted_mentions_and_reads_do_nothing(self):
        for command in ['echo "gh pr create"', "rg 'gh issue edit' .", 'gh pr view 34']:
            self.run_hook(command, 'https://github.com/acme/app/pull/34')
        self.assertFalse((self.td / 'edits').exists())

    def test_url_only_in_command_does_nothing(self):
        self.run_hook('gh pr create --body https://github.com/acme/app/pull/34', 'failed')
        self.assertFalse((self.td / 'edits').exists())

    def test_only_matching_kind_is_stamped(self):
        self.run_hook('gh pr create --title x',
                      'https://github.com/acme/app/issues/12\nhttps://github.com/acme/app/pull/34')
        self.assertNotIn('new-session', (self.td / 'issue').read_text())
        self.assertIn('Session: new-session', (self.td / 'pr').read_text())

    def test_footer_is_a_complete_line(self):
        (self.td / 'pr').write_text('Session: new-session-longer\n')
        self.run_hook('gh pr edit 34 --title x', 'https://github.com/acme/app/pull/34')
        self.assertIn('\nSession: new-session\n', (self.td / 'pr').read_text())

    def test_missing_session_does_nothing(self):
        self.run_hook('gh pr create --title x', 'https://github.com/acme/app/pull/34', sid='')
        self.assertFalse((self.td / 'edits').exists())


class SharedHooks(unittest.TestCase):
    def setUp(self):
        state = tempfile.TemporaryDirectory()
        self.addCleanup(state.cleanup)
        self.marker_state = Path(state.name)

    def run_hook(self, name, payload, **env):
        return subprocess.run(['bash', str(ROOT / 'hooks' / name)],
                              input=json.dumps(payload), text=True, capture_output=True,
                              env={**os.environ, 'AGENT_RULES_STATE_DIR': str(self.marker_state), **env},
                              timeout=15)

    def test_phase_read_and_reminder(self):
        sid = f'shared-hook-test-{os.getpid()}'
        marker = Path('/tmp') / f'claude-loop-phase-{sid}'
        stamp = Path('/tmp') / f'claude-loop-remind-{sid}'
        try:
            # A phase skill used standalone (no core:loop) must not create the marker.
            for tool_input in [{'skill': 'core:explore'},
                               {'command': 'cat ~/dev/agent-skills/plugins/core/skills/explore/SKILL.md'}]:
                self.run_hook('loop-phase-tracker.sh', {'session_id': sid, 'tool_input': tool_input})
                self.assertFalse(marker.exists())
            self.run_hook('loop-phase-tracker.sh', {'session_id': sid, 'tool_input': {'skill': 'core:loop'}})
            self.assertEqual(marker.read_text(), 'loop')
            for tool_input in [{'skill': 'core:plan'},
                               {'command': 'cat ~/dev/agent-skills/plugins/core/skills/plan/SKILL.md'}]:
                self.run_hook('loop-phase-tracker.sh', {'session_id': sid, 'tool_input': tool_input})
                self.assertEqual(marker.read_text(), 'plan')
            r = self.run_hook('loop-reminder.sh', {'session_id': sid}, LOOP_REMINDER_INTERVAL_SECS='0')
            self.assertIn('last phase skill loaded: plan', json.loads(r.stdout)['hookSpecificOutput']['additionalContext'])
            r = self.run_hook('compact-reanchor.sh', {'session_id': sid})
            self.assertIn('Last phase skill loaded: plan', r.stdout)
            self.assertIn('checkpoint with Rio', r.stdout)
        finally:
            marker.unlink(missing_ok=True)
            stamp.unlink(missing_ok=True)

    def test_loop_reminders_isolate_sessions_in_one_checkout(self):
        with tempfile.TemporaryDirectory() as checkout:
            subprocess.run(['git', 'init', '-q', checkout], check=True, timeout=15)
            stale = 'unrelated:prototype'
            (Path(checkout) / '.git' / 'claude-loop-plan').write_text(stale)
            sessions = {phase: f'loop-isolation-{os.getpid()}-{phase}'
                        for phase in ('plan', 'validate')}
            for phase, sid in sessions.items():
                marker = Path('/tmp') / f'claude-loop-phase-{sid}'
                stamp = Path('/tmp') / f'claude-loop-remind-{sid}'
                self.addCleanup(marker.unlink, missing_ok=True)
                self.addCleanup(stamp.unlink, missing_ok=True)
                marker.write_text(phase)

            for phase, sid in sessions.items():
                with self.subTest(phase=phase):
                    payload = {'session_id': sid, 'cwd': checkout}

                    r = self.run_hook('loop-reminder.sh', payload, LOOP_REMINDER_INTERVAL_SECS='300')
                    self.assertEqual(r.returncode, 0, r.stderr)
                    context = json.loads(r.stdout)['hookSpecificOutput']['additionalContext']
                    self.assertIn(f'last phase skill loaded: {phase}.', context)
                    self.assertNotIn(stale, context)
                    r = self.run_hook('loop-reminder.sh', payload, LOOP_REMINDER_INTERVAL_SECS='300')
                    self.assertEqual(r.stdout, '')

                    r = self.run_hook('compact-reanchor.sh', payload)
                    self.assertEqual(r.returncode, 0, r.stderr)
                    self.assertIn(f'Last phase skill loaded: {phase}.', r.stdout)
                    self.assertNotIn(stale, r.stdout)
                    for phrase in ('checkpoint with Rio', 'attention: away', 'plan of record',
                                   'current chat', 'route, scope, and timebox'):
                        self.assertIn(phrase, r.stdout)

    def test_compaction_asks_for_a_scope_checkpoint(self):
        """Compaction only happens deep into long work, so it is the trigger for Rio's
        scope check-in. Delegates report to an agent, not Rio, so they stay quiet."""
        r = self.run_hook('compact-reanchor.sh', {'session_id': f'no-loop-{os.getpid()}'})
        self.assertIn('checkpoint with Rio', r.stdout)
        self.assertIn('attention: away', r.stdout)
        self.assertNotIn('core:loop', r.stdout)
        r = self.run_hook('compact-reanchor.sh', {'session_id': 'x', 'agent_id': 'sub'})
        self.assertEqual(r.stdout, '')

    def test_task_start_nudge_reaches_main_agent_only(self):
        """Each prompt from Rio may start a task: the main agent is told to check past
        sessions first and offer core:loop. Delegates get their task from an agent."""
        r = self.run_hook('task-start.sh', {'session_id': 's', 'prompt': 'fix the header'})
        c = json.loads(r.stdout)['hookSpecificOutput']['additionalContext']
        self.assertIn('Load the `utils:sesh` skill', c)
        self.assertIn('`--topic <task>` mode', c)
        # Oct 29: a mid-conversation "what did I ask for?" skipped sesh; questions count too.
        # Dec 9: sesh and explore are the first stop for almost any information (L-0008).
        self.assertIn('first stop for almost any information', c)
        self.assertIn('`core:explore`', c)
        self.assertIn('follow-ups too', c)
        self.assertNotIn('--light', c)
        self.assertIn('skill name, not a shell command', c)
        self.assertIn('`session-handoff`', c)
        # Rio's global rule: substantial work goes to the captain, who runs core:loop.
        self.assertIn('/core:captain', c)
        self.assertIn('`core:loop`', c)
        r = self.run_hook('task-start.sh', {'session_id': 's', 'prompt': 'x', 'agent_id': 'sub'})
        self.assertEqual(r.stdout, '')
        r = self.run_hook('task-start.sh', {'session_id': 's', 'prompt': '<task-notification>done</task-notification>'})
        self.assertEqual(r.stdout, '')

    def test_task_start_sends_once_per_context(self):
        with tempfile.TemporaryDirectory() as td:
            for agent in ('claude', 'codex'):
                with self.subTest(agent=agent):
                    transcript = Path(td) / f'{agent}.jsonl'
                    transcript.write_text(json.dumps(
                        {'payload': {'source': 'vscode'}} if agent == 'codex' else {'type': 'user'}
                    ) + '\n')
                    payload = {'session_id': f'{agent}-main', 'transcript_path': str(transcript)}

                    def submit(prompt, **fields):
                        r = self.run_hook('task-start.sh', {**payload, 'prompt': prompt, **fields})
                        self.assertEqual((r.returncode, r.stderr), (0, ''))
                        return r.stdout

                    self.assertEqual(submit('a delegate prompt', agent_id='worker'), '')
                    self.assertEqual(submit('<system-reminder>background</system-reminder>'), '')
                    self.assertIn('utils:sesh', submit('fix the header'))
                    self.assertEqual(submit('thanks'), '')
                    self.assertEqual(submit('What did we learn about the new task?'), '')
                    self.assertEqual(submit('New task: check the footer'), '')
                    mail = submit('Can you check the work inbox?')
                    self.assertIn('gws gmail', mail)
                    self.assertNotIn('utils:sesh', mail)
                    self.assertIn('utils:sesh', submit('fix the header', session_id=f'{agent}-fresh'))

                    self.run_hook('compact-reanchor.sh', payload)
                    self.assertIn('utils:sesh', submit('continue after compaction'))
                    self.assertEqual(submit('thanks'), '')
                    self.assertEqual(submit('thanks', session_id=f'{agent}-fresh'), '')

    def test_task_start_marker_failures_deliver_visible_guidance(self):
        payload = {'session_id': 'broken', 'prompt': 'fix the header'}
        bad_parent = self.marker_state / 'not-a-directory'
        bad_parent.touch()
        r = self.run_hook('task-start.sh', payload, AGENT_RULES_STATE_DIR=str(bad_parent))
        self.assertEqual(r.returncode, 0)
        self.assertIn('marker directory unavailable', r.stdout)
        self.assertIn('utils:sesh', r.stdout)

        marker_dir = self.marker_state / 'agent-rules-broken-main'
        marker_dir.mkdir()
        (marker_dir / 'task-start-note').touch()
        r = self.run_hook('task-start.sh', payload)
        self.assertEqual(r.returncode, 0)
        self.assertIn('marker unavailable', r.stdout)
        self.assertIn('utils:sesh', r.stdout)

        rm = self.marker_state / 'rm'
        rm.write_text('#!/bin/sh\necho "test reset failure" >&2\nexit 1\n')
        rm.chmod(0o755)
        r = self.run_hook('compact-reanchor.sh', payload,
                          PATH=f'{self.marker_state}:{os.environ["PATH"]}')
        self.assertEqual(r.returncode, 0)
        self.assertIn('test reset failure', r.stderr)
        self.assertIn('Could not reset the context reminders', r.stdout)
        self.assertIn('utils:sesh', r.stdout)

    def test_subagent_start_gives_skill_and_sesh_rule(self):
        """Subagents never see Rio's prompts, so SubagentStart carries the same sesh-first rule
        (Dec 9: a subagent diagnosed a 502 cold). Lookup-only helpers stay quiet."""
        for payload in ({'session_id': 's', 'agent_id': 'a', 'agent_type': 'general-purpose'},
                        {'session_id': 's', 'turn_id': 't'}):
            r = self.run_hook('subagent-skill-note.sh', payload)
            self.assertEqual(r.returncode, 0, r.stderr)
            out = json.loads(r.stdout)['hookSpecificOutput']
            self.assertEqual(out['hookEventName'], 'SubagentStart')
            c = out['additionalContext']
            self.assertIn('load that skill first', c)
            self.assertIn('first stop for almost any information', c)
            self.assertIn('`utils:sesh`', c)
            self.assertIn('`core:explore`', c)
            # Same words the launcher gets from rules.json#subagent-model-size (one source).
            self.assertIn('Model sizing, Rio\'s rule of thumb', c)
            self.assertIn('small task can run on small models', c)
        r = self.run_hook('subagent-skill-note.sh', {'session_id': 's', 'agent_type': 'web-fetch'})
        self.assertEqual((r.returncode, r.stdout), (0, ''))

    def test_task_start_skips_headless_codex_runs(self):
        """Scheduled automations and `codex exec` follow their prompt: sesh made the nightly
        janitor copy its previous run. Interactive Codex sessions still get the nudge."""
        with tempfile.TemporaryDirectory() as td:
            for meta, quiet in (({'thread_source': 'automation', 'source': 'vscode'}, True),
                                ({'source': 'exec'}, True),
                                ({'source': 'vscode'}, False)):
                with self.subTest(meta=meta):
                    t = Path(td) / 'rollout.jsonl'
                    t.write_text(json.dumps({'type': 'session_meta', 'payload': meta}) + '\n')
                    r = self.run_hook('task-start.sh', {'prompt': 'run the janitor', 'transcript_path': str(t)})
                    self.assertEqual(r.returncode, 0, r.stderr)
                    self.assertEqual(r.stdout == '', quiet, r.stdout)

    def test_work_email_prompt_routes_to_work_account(self):
        for prompt in (
            'can you access my work email?',
            'Search my Straightaway inbox for Carla’s reply',
            'Can you read email for rio@straightawaycocktails.com?',
        ):
            with self.subTest(prompt=prompt):
                r = self.run_hook('task-start.sh', {'prompt': prompt})
                context = json.loads(r.stdout)['hookSpecificOutput']['additionalContext']
                self.assertIn('gws gmail users getProfile', context)
                self.assertIn('rio@straightawaycocktails.com', context)

        r = self.run_hook('task-start.sh', {'prompt': 'Can you check my personal Gmail?'})
        self.assertNotIn('gws gmail', r.stdout)

    def test_daily_call_cap_stops_calls_loudly(self):
        """A runaway replay cannot spend the month: past the per-day cap the lib refuses and
        says why, and the cap is raised on purpose with one env var."""
        with tempfile.TemporaryDirectory() as td:
            lib = ROOT / 'hooks/lib/call-budget-lib.sh'
            def take(cap):
                return subprocess.run(['sh', '-c', f'. "{lib}"; call_budget_take decisions'], text=True,
                                      capture_output=True, env={**os.environ, 'OPENAI_CALL_COUNT_DIR': td,
                                                                'OPENAI_DAILY_CALL_CAP': cap})
            self.assertEqual(take('1').returncode, 0)
            r = take('1')
            self.assertEqual(r.returncode, 1)
            self.assertIn('decisions daily cap: 2 calls today, cap 1', r.stdout)
            self.assertIn('OPENAI_DAILY_CALL_CAP', r.stdout)
            self.assertEqual(take('100').returncode, 0)

    def test_reply_cap_tightens_for_short_asks(self):
        words = lambda n: ' '.join(['word'] * n)
        claude = lambda prompt: [{'type': 'user', 'message': {'content': prompt}},
                                 {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'content': 'x'}]}}]
        codex_user = lambda text: {'type': 'response_item', 'payload': {'type': 'message', 'role': 'user',
                                   'content': [{'type': 'input_text', 'text': text}]}}
        codex = lambda prompt: [codex_user('# AGENTS.md instructions for /x\n\nrules'), codex_user(prompt),
                                codex_user('<environment_context/>')]
        cases = [(claude('what is up'), 100, 2), (claude(words(9)), 100, 0),
                 (codex('how did yesterday go'), 100, 2), (codex(words(9)), 100, 0),
                 (claude('<command-message>pm:talk</command-message>'), 100, 0),
                 (claude('short ask'), 60, 0)]
        for events, reply_words, code in cases:
            with tempfile.TemporaryDirectory() as td:
                t = Path(td) / 't.jsonl'
                t.write_text(''.join(json.dumps(e) + '\n' for e in events))
                r = self.run_hook('reply-cap.sh', {'transcript_path': str(t), 'stop_hook_active': False,
                                                   'last_assistant_message': words(reply_words)},
                                  AGENT_DELEGATE='')
                self.assertEqual(r.returncode, code, (events, r.stderr))

    def test_reply_cap_skips_workers_an_agent_started(self):
        """Dec 24: Claude's Stop payload has no prompt, so workers' reports were cut off. The chat log
        decides. A desk Rio started also gets worker messages, and he reads those replies."""
        user = lambda text: {'type': 'user', 'message': {'content': text}}
        agent = user('[T3 Code: the agent in T3 thread "abc" sent this message, not the user.]\n\nDo it')
        rio = user('please look at this long question for me today thanks a lot')
        tool = {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'content': 'ok'}]}}
        note = user('<task-notification>done</task-notification>')
        child = user('Delegated task node:delegated-task:abc [completed]:\n\nAll done')
        pr = user('Update on pull request #9 (https://github.com/a/b/pull/9), which T3 Code is watching for you: merged')
        queued = lambda e: {'type': 'attachment', 'attachment': {
            'type': 'queued_command', 'commandMode': 'prompt', 'prompt': e['message']['content']}}
        cases = [([agent, tool, note], 0), ([rio, tool, agent], 2), ([agent, rio], 2), ([rio], 2),
                 ([agent, child], 0), ([agent, pr], 0), ([rio, child], 2), ([agent, queued(rio)], 2),
                 ([agent, rio, queued(agent)], 0)]
        for events, code in cases:
            with tempfile.TemporaryDirectory() as td:
                t = Path(td) / 't.jsonl'
                t.write_text(''.join(json.dumps(e) + '\n' for e in events) + '{"type": "assist')
                r = self.run_hook('reply-cap.sh', {'transcript_path': str(t), 'stop_hook_active': False,
                                                   'last_assistant_message': 'word ' * 400}, AGENT_DELEGATE='')
                self.assertEqual(r.returncode, code, (events, r.stderr))

    def test_claude_and_codex_register_same_hooks(self):
        """A guard hook added for one agent must reach the other (ledger: Codex runs the same guard hooks)."""
        def hooks(path):
            text = (Path.home() / path).read_text()
            return set(re.findall(r'scripts/hooks/([\w./-]+?)\\?"(?: (tool|response)\b)?', text))
        claude, codex = hooks('.dotfiles/.claude/settings.json'), hooks('.dotfiles/.codex/hooks.json')
        claude_only = {h for h in claude if h[0].startswith('turn-end/claude-')}
        # Scope-guard tracer, Claude only until it widens (L-0053; review: 2026-12-23).
        claude_only.add(('task-budget.sh', ''))
        codex_only = {h for h in codex if h[0].startswith('turn-end/codex-')}
        # The handoff reminder guards the Codex desktop create_thread tool.
        codex_only.add(('codex-handoff-reminder.sh', ''))
        self.assertEqual(claude - claude_only, codex - codex_only)


class GlobalRulesChanged(unittest.TestCase):
    """The real hook against a throwaway rules file; the writes really run."""
    OLD = '# Rules\n- keep this\n- and this\n'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.file = self.home / '.dotfiles/.agents/AGENTS.md'
        self.file.parent.mkdir(parents=True)
        self.file.write_text(self.OLD)
        (self.home / '.agents').symlink_to('.dotfiles/.agents')
        self.hook('true')  # first run only records the file

    def hook(self, command, tool='Bash', key='command'):
        r = subprocess.run(['sh', str(ROOT / 'hooks/global-rules-changed.sh')], text=True, capture_output=True, timeout=15,
                           input=json.dumps({'tool_name': tool, 'tool_input': {key: command}}),
                           env={**os.environ, 'HOME': str(self.home)})
        self.assertEqual((r.returncode, r.stderr), (0, ''))
        return json.loads(r.stdout)['hookSpecificOutput']['additionalContext'] if r.stdout else ''

    def run_then_hook(self, command, **kw):
        subprocess.run(['bash', '-c', command], check=True, cwd=self.home, env={**os.environ, 'HOME': str(self.home)})
        return self.hook(command, **kw)

    def test_any_shell_write_that_adds_a_line_is_reported_once(self):
        (self.home / 'job.py').write_text("import os\nopen(os.path.expanduser('~/.agents/') + 'AGENTS' + '.md', 'a').write('- new\\n')\n")
        writes = [
            "echo '- new' >> ~/.agents/AGENTS.md",
            'cat >> "$HOME/.dotfiles/.agents/AGENTS.md" <<E\n- new\nE',
            "echo '- new' | tee -a ~/.agents/AGENTS.md",
            "perl -0pi -e 's/- and/- new\\n- and/' ~/.dotfiles/.agents/AGENTS.md",
            "{ cat ~/.agents/AGENTS.md; echo '- new'; } > n && mv n ~/.agents/AGENTS.md",
            "cd ~/.agents && D=AGENTS && echo '- new' >> $D.md",
            "python3 job.py",  # a script file with a path built at run time
        ]
        for tool, key in (('Bash', 'command'), ('exec_command', 'cmd')):
            for command in writes:
                with self.subTest(tool=tool, command=command):
                    self.file.write_text(self.OLD)
                    self.hook('true')
                    out = self.run_then_hook(command, tool=tool, key=key)
                    self.assertIn('just gained these lines:\n- new\n\n', out)
                    self.assertEqual(self.hook('ls'), '')

    def test_quiet_when_nothing_was_added_or_rio_asked(self):
        for command in ("RIO_GLOBAL_RULE_OK=1 sh -c 'echo \"- asked\" >> ~/.agents/AGENTS.md'",
                        "sed -i.bak '/and this/d' ~/.dotfiles/.agents/AGENTS.md",
                        "echo 'echo x >> ~/.agents/AGENTS.md' > note.md",
                        "cp ~/.agents/AGENTS.md draft.md && echo '- new' >> draft.md"):
            with self.subTest(command=command):
                self.assertEqual(self.run_then_hook(command), '')
                self.assertEqual(self.hook('ls'), '')

    def test_a_missing_file_keeps_the_last_copy(self):
        self.file.unlink()
        self.assertEqual(self.hook('ls'), '')
        self.file.write_text(self.OLD + '- new\n')
        self.assertIn('- new', self.hook('ls'))


class HookLog(unittest.TestCase):
    def test_stats_skip_sessionless_rows_and_the_log_records_the_agent(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'hooks.jsonl'
            env = dict(os.environ, AGENT_HOOK_LOG=str(log))
            for payload in ({'session_id': 's1', 'agent_id': 'sub1'}, {'session_id': 's1'}, {}):
                subprocess.run(['bash', str(ROOT / 'hooks/lib/hooklog'), 'PreToolUse', "cat >/dev/null; echo not-json"],
                               input=json.dumps(payload), text=True, capture_output=True, env=env)
            rows = [json.loads(l) for l in log.read_text().splitlines()]
            self.assertEqual([(r['session'], r['agent']) for r in rows], [('s1', 'sub1'), ('s1', None), (None, None)])
            out = subprocess.run(['bash', str(ROOT / 'hooks/lib/hooklog-stats')], text=True, capture_output=True, env=env).stdout
            self.assertIn('Total: 2 events', out)


if __name__ == '__main__':
    unittest.main()
