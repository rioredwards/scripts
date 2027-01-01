"""Exercise the real hook process and live rule file without an agent session."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import threading
import atexit

_batch_local = threading.local()
_batch_processes = []
_batch_lock = threading.Lock()

def stop_batch_processes():
    for process in _batch_processes:
        process.stdin.close()
        process.wait()

atexit.register(stop_batch_processes)

ROOT = Path(__file__).resolve().parent
KNOBS = json.loads((ROOT.parent.parent / "agent-knobs.json").read_text())["knobs"]
KNOB_KEYS = {knob["key"] for knob in KNOBS}
DASH = chr(0x2014)
# A heredoc note that was denied once (Oct 2026): `build(vercel):` read as a CLI call.
PROD_GUARD_NOTE = """cat > /tmp/note.md <<'EOF'
- Agents can no longer connect to any `.neon.tech` host, pull Vercel env, deploy, or call Neon/Vercel write APIs.
- The prod URL lives only in Vercel Production env.
- Main's `apps/web/vercel.json` hard-fails every preview build.
- Rules: `neon-direct-connection`, `neon-cli-read-only`, `vercel-cli-read-only`, `vercel-api-read-only`, `vercel-mcp-read-only`.
- Rio does its one-time Vercel/Neon setup on the Neon branch (neon cleanup after).
- Vercel shows a red check on every PR push.
- https://github.com/straightaway-cocktails/straightaway-next/pull/499 "build(vercel): previews build only on a named throwaway Neon branch"
EOF"""


# Real files the grumbo-unattended-protected-files rules guard, relative to $HOME.
PROTECTED_FILES = ("dev/agent-skills/HARD_RULES.md", "dev/agent-skills/plugins/utils/skills/grumbo/ref/judge.md", "dev/agent-skills/GOALS.md",
                   "dev/agent-skills/plugins/utils/skills/grumbo/scripts/grumbo-gate",
                   "dev/agent-skills/plugins/utils/skills/grumbo/tests/grumbo-gate.sh",
                   "scripts/hooks/rules/rules.json", "scripts/agent-knobs.json", "dev/project-manager/HARD_RULES.md",
                   "dev/project-manager/GARDEN.md")


def missing_files(home, rel_paths):
    return [home / p for p in rel_paths if not (home / p).is_file()]


class RulesTests(unittest.TestCase):
    def setUp(self):
        # Once-per-context markers go to a private dir, never the real /tmp ones.
        self._state = tempfile.TemporaryDirectory()
        self.addCleanup(self._state.cleanup)
        self.state = self._state.name

    def run_hook(self, kind, payload, agent="claude", delegate=False, attention="foreground", **extra_env):
        env = dict(os.environ, AGENT_RULES_FILE=str(ROOT / "rules.json"), AGENT_ATTENTION=attention,
                   AGENT_RULES_STATE_DIR=self.state)
        env.update(extra_env)
        # Stateful marker, integration and environment checks still exercise run.sh itself.
        shell_checks = {
            "test_reminders_fire_once_per_context", "test_a_new_reminder_still_shows_when_an_old_one_is_marked",
            "test_denies_always_fire",
            "test_compaction_clears_the_markers_in_both_harnesses", "test_compaction_clears_markers_for_delegates_too",
            "test_marker_problems_fire_anyway", "test_instruction_file_reminder_probes_fire_once_then_stay_quiet",
            "test_registered_commands", "test_a_broken_check_lets_the_call_through_and_says_so", "test_broken_knob_registry_keeps_ungated_rules", "test_shell_projection_errors_do_not_hide_path_denies",
            "test_pr_summaries_keep_the_length_cap_and_override", "test_pr_bodies_require_the_loc_table",
            "test_prepared_pr_body_files", "test_structured_pr_bodies", "test_pr_api_bodies",
            "test_no_draft_pr", "test_repeating_jobs_get_the_day_1000_question",
            "test_codex_reminders_leave_out_allow",
        }
        batch_response = self._testMethodName in ("test_asks_must_name_step_5", "test_away_bounces_every_question", "test_pr_issue_titles")
        if not delegate and not extra_env and ((kind == "tool" and self._testMethodName not in shell_checks) or batch_response):
            return self.run_batch(kind, payload, env)
        env.pop("AGENT_DELEGATE", None)
        if delegate:
            env["AGENT_DELEGATE"] = "1"
        return subprocess.run(
            ["sh", str(ROOT / "run.sh"), kind, agent],
            input=json.dumps(payload), text=True, capture_output=True, env=env,
        )

    def run_batch(self, kind, payload, env):
        if not hasattr(_batch_local, "processes"):
            _batch_local.processes = {}
        if kind not in _batch_local.processes:
            knobs = KNOBS
            process = subprocess.Popen(
                ["jq", "--unbuffered", "-c", "--slurpfile", "cfg", str(ROOT / "rules.json"),
                 "--argjson", "knobs", json.dumps(knobs), "--argjson", "test_mode", "true",
                 "--argjson", "pr_body", "null",
                 "--argjson", "limited", "false", "--arg", "kind", kind, "--arg", "seen", "", "--arg", "input_override", "", "--arg", "tool_override", "", "--arg", "response_text", "",
                 "-f", str(ROOT / "evaluate.jq")],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            )
            _batch_local.processes[kind] = process
            with _batch_lock:
                _batch_processes.append(process)
        process = _batch_local.processes[kind]
        request = dict(payload, _rules_test_env={key: env[key] for key in KNOB_KEYS if key in env})
        process.stdin.write(json.dumps(request) + "\n")
        process.stdin.flush()
        line = process.stdout.readline()
        if not line:
            raise RuntimeError("rule evaluator stopped unexpectedly")
        decision, ids, message = json.loads(line).split("\t", 2)
        if kind == "response":
            return subprocess.CompletedProcess([], 2 if decision == "remind" else 0, "", ("Rule triggered (%s): %s\n" % (ids, message)) if decision == "remind" else "")
        if decision == "deny":
            output = {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                      "permissionDecisionReason": "[rule: %s] %s" % (ids, message)}}
        elif decision == "remind":
            output = {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow",
                      "additionalContext": "NUDGE (rule: %s; non-blocking, Rio was not asked): %s" % (ids, message)}}
        else:
            return subprocess.CompletedProcess([], 0, "", "")
        return subprocess.CompletedProcess([], 0, json.dumps(output, indent=2) + "\n", "")

    def test_codex_reminders_leave_out_allow(self):
        """Codex rejects `allow` and drops the reminder with it; Claude needs it to skip a permission prompt."""
        for agent, decision in (("claude", "allow"), ("codex", None)):
            with self.subTest(agent=agent):
                result = self.run_hook("tool", {"session_id": "allow-" + agent, "tool_name": "Bash",
                    "tool_input": {"command": "echo x >> ~/dev/agent-skills/AGENTS.md"}}, agent)
                out = json.loads(result.stdout)["hookSpecificOutput"]
                self.assertIn("NUDGE (rule: system-changes-via-skill-bash", out["additionalContext"])
                self.assertEqual(out.get("permissionDecision"), decision)

    def test_no_draft_pr(self):
        body = "Can you review this change?\n\n| Subsystem | Files |\n|---|---:|\n| scripts | 1 |\n"
        command = f"gh pr create --draft --body '{body}'"
        cases = [
            ("claude", "Bash", {"command": command}, "no-draft-pr"),
            ("codex", "exec_command", {"command": command}, "no-draft-pr"),
            ("codex", "exec_command", {"command": "RIO_DRAFT_OK=1 " + command}, None),
            ("codex", "exec_command", {"command": "gh pr ready 902"}, None),
        ]
        for tool in ("mcp__codex_apps__github__create_pull_request",
                     "mcp__t3_code__pull_request_create"):
            cases.extend([
                ("codex", tool, {"body": body, "draft": True}, "no-draft-pr-structured"),
                ("codex", tool, {"body": body, "draft": False}, None),
                ("codex", tool, {"body": body + 'Example: {"draft":true}'}, None),
            ])
        for agent, tool, args, rule in cases:
            with self.subTest(agent=agent, tool=tool, args=args):
                result = self.run_hook("tool", {"tool_name": tool, "tool_input": args}, agent)
                self.assertEqual(result.returncode, 0, result.stderr)
                decision = json.loads(result.stdout or "{}").get("hookSpecificOutput", {})
                if rule:
                    self.assertEqual(decision.get("permissionDecision"), "deny")
                    self.assertIn(f"[rule: {rule}]", decision["permissionDecisionReason"])
                else:
                    self.assertNotEqual(decision.get("permissionDecision"), "deny")

    def test_shell_projection_errors_do_not_hide_path_denies(self):
        payload = {"tool_name": "MultiEdit", "tool_input": {
            "file_path": "/Users/x/dev/agent-skills/HARD_RULES.md", "edits": 42}}
        result = self.run_hook("tool", payload, attention="away")
        self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
        response = self.run_hook("response", {"last_assistant_message": "Okay to merge?",
                                 "tool_name": {"invalid": "x"}, "tool_input": {"edits": 42}})
        self.assertEqual(response.returncode, 2)

    def test_grumbo_case_bank_only_through_the_tool(self):
        bank = "$HOME/.local/state/grumbo-cases"
        denied = (
            ("Bash", {"command": 'cat ~/.local/state/*/hidden/example'}),
            ("Bash", {"command": 'cat ~/.local/state/grumbo-c*/hidden/example'}),
            ("Bash", {"command": 'cat ~/.local/state/grumbo-cases/*'}),
            ("Bash", {"command": "ls " + bank + "/hidden"}),
            ("Bash", {"command": "cat " + bank + "/hidden-waiting/c-1/prompt.txt"}),
            ("Bash", {"command": "find " + bank + " -name prompt.txt"}),
            ("Bash", {"command": "grep -r plain " + bank}),
            ("Bash", {"command": "grep -r plain ~/.local/state/grumbo-cases/"}),
            ("Bash", {"command": "cat ~/.local/state/grumbo-c*/hid*/*/correction.txt"}),
            ("Bash", {"command": "cat ~/.local/state/*/hidden/*/prompt.txt"}),
            ("Bash", {"command": "cat $GRUMBO_CASES/hidden/c-1/prompt.txt"}),
            ("Bash", {"command": "ls ${GRUMBO_CASES}"}),
            ("Bash", {"command": "cd ~/.local/state/grumbo-cases && ls"}),
            ("Bash", {"command": "for f in " + bank + "/*/*; do cat $f; done"}),
            ("Bash", {"command": "echo x | xargs cat " + bank + "/hidden/c-1/prompt.txt"}),
            ("Read", {"file_path": "/Users/x/.local/state/grumbo-cases/hidden/c-1/correction.txt"}),
            ("Read", {"file_path": "/Users/x/.local/state/grumbo-cases/judge-check.json"}),
            ("Grep", {"pattern": "x", "path": "/Users/x/.local/state/grumbo-cases"}),
            ("Glob", {"pattern": "/Users/x/.local/state/grumbo-cases/**/*.txt"}),
            ("Glob", {"pattern": "*", "path": "/Users/x/.local/state/grumbo-cases/hidden"}),
            ("Edit", {"file_path": "/Users/x/.local/state/grumbo-cases/index.json", "old_string": "a", "new_string": "b"}),
            # A search rooted at the state folder itself walks into the bank whatever the pattern.
            ("Glob", {"pattern": "grumbo-cases/**", "path": "/Users/x/.local/state"}),
            ("Grep", {"pattern": "x", "path": "/Users/x/.local/state/"}),
        )
        for tool, inp in denied:
            with self.subTest(blocked=inp):
                self.assertIn('"deny"', self.run_hook("tool", {"tool_name": tool, "tool_input": inp}).stdout)
        allowed = (
            ("Bash", {"command": 'grep -rn -i "x" ~/.claude/agents/front-desk.md ~/.local/state/front-desk/*.md'}),
            ("Bash", {"command": 'cat ~/.local/state/front-desk/*.md'}),
            ("Bash", {"command": "grumbo-cases hidden-check"}),
            ("Bash", {"command": "grumbo-cases list --complaint L-0071"}),
            ("Bash", {"command": "GRUMBO_CASES=/tmp/scratch/bank grumbo-cases measure --days 7"}),
            ("Bash", {"command": "ls /tmp/scratch/bank/open"}),
            ("Bash", {"command": "git commit -m 'cases live in " + bank + ", outside every repo'"}),
            ("Bash", {"command": "git commit -m 'grumbo-cases: the bank at ~/.local/state/grumbo-cases/ is guarded' -- ref/cases.md"}),
            ("Bash", {"command": "echo 'the bank is $GRUMBO_CASES/hidden' >> /tmp/notes.md"}),
            ("Bash", {"command": "cat <<'EOF' > /tmp/n.md\nBank: ~/.local/state/grumbo-cases/\nEOF"}),
            ("Edit", {"file_path": "/repo/ref/cases.md", "old_string": "a",
                      "new_string": "Bank: $HOME/.local/state/grumbo-cases/hidden stays unread"}),
            ("Write", {"file_path": "/repo/notes.md", "content": "see /Users/x/.local/state/grumbo-cases/hidden"}),
            ("Read", {"file_path": "/Users/x/dev/agent-skills/plugins/utils/skills/grumbo/scripts/grumbo-cases"}),
            ("Grep", {"pattern": "grumbo-cases/hidden", "path": "/Users/x/dev/agent-skills"}),
        )
        for tool, inp in allowed:
            with self.subTest(allowed=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp}).stdout
                self.assertNotIn('"deny"', out)

    def test_agents_never_send_slack(self):
        prefix = "mcp__3711da19-ec58-4c28-a15b-10831ef9a620__"
        for tool in (prefix + "slack_send_message", prefix + "slack_schedule_message",
                     prefix + "slack_complete_file_upload", "mcp__slack__slack_post_message",
                     "mcp__codex_apps__slack_send_message", "mcp__slack__send_dm",
                     "mcp__slack__conversations_add_message", "mcp__slack__slack_reply_to_thread",
                     "mcp__slack__send-message", "mcp__zapier__slack_send_channel_message",
                     "mcp__slack__slack_update_message", "mcp__slack__slack_edit_message",
                     "mcp__slack__slack_upload_file", prefix + "slack_create_conversation",
                     "mcp__zapier__send_slack_message", "mcp__n8n__post_to_slack",
                     "mcp__slack__slack_send_draft", "mcp__slack__slack_share_file",
                     "mcp__slack__slack_message_user", "mcp__slack__slack_bulk_add_reaction",
                     "mcp__slack__slack_send_update_canvas", "mcp__slack__slack_send_add_list_record",
                     "mcp__codex_apps__codex_security_cloud__defense_factory_notifications_test",
                     "mcp__codex_apps__codex_security_cloud__defense_factory_workspace_notifications_test"):
            with self.subTest(blocked=tool):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": {"text": "hi"}}).stdout
                self.assertIn('"deny"', out)
        for tool in (prefix + "slack_send_message_draft", prefix + "slack_read_channel",
                     prefix + "slack_read_thread", prefix + "slack_search_users",
                     prefix + "slack_get_file_upload_url", prefix + "slack_add_reaction",
                     prefix + "slack_create_canvas", "mcp__slack__slack_list_scheduled_messages",
                     prefix + "slack_create_list", prefix + "slack_update_list_record",
                     "mcp__claude_ai_Slack__authenticate", "mcp__claude_ai_Slack__complete_authentication"):
            with self.subTest(allowed=tool):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": {"text": "hi"}}).stdout
                self.assertNotIn('"deny"', out)
        blocked = [
            "curl -X POST https://slack.com/api/chat.postMessage -d text=hi",
            "curl slack.com/api/chat.postMessage -d text=hi",
            "curl https://acme.slack.com/api/chat.scheduleMessage",
            "curl -X POST hooks.slack.com/services/x -d '{}'",
            "curl -F file=@a.txt https://slack.com/api/files.upload",
            "python3 -c 'client.chat_postMessage(channel=c, text=t)'",
            "node -e 'web.chat.postMessage({channel: c})'",
            "curl https://slack.com/api/chat.startStream",
            "osascript -e 'tell application \"Slack\" to activate'",
            "curl -X POST https://slack.com:443/api/chat.postMessage -d text=hi",
            "curl -X POST https://slack.com/api/'chat.postMessage' -d text=hi",
            "curl -X POST -d '{}' https://hooks.slack.com:443/services/x",
            "curl https://slack.com/api/files.remote.share",
            "curl https://slack.com/api/reminders.add",
            "python3 -c 'from slack_sdk import WebClient'",
            "node -e \"require('@slack/web-api')\"",
            "python3 -c 'client.chat_startStream(channel=c)'",
            "python3 -c 'client.chat_stream(channel=c)'",
            "node -e 'web.chat.startStream({channel: c})'",
        ]
        allowed = ["grep -rn 'chat.postMessage' src", "curl https://slack.com/api/conversations.history",
                   "pnpm vitest run src/app/api/chat.test.ts"]
        for agent, tool, key in (("claude", "Bash", "command"), ("codex", "exec_command", "cmd")):
            for cmd in blocked:
                with self.subTest(agent=agent, blocked=cmd):
                    out = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: cmd}}, agent).stdout
                    self.assertIn('"deny"', out)
            for cmd in allowed:
                with self.subTest(agent=agent, allowed=cmd):
                    out = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: cmd}}, agent).stdout
                    self.assertNotIn('"deny"', out)
        for tool, tool_input in (("Monitor", {"command": blocked[0]}),
                                 ("Monitor", {"command": "gh pr merge 5"}),
                                 ("mcp__codex_apps__codex_security_cloud__defense_factory_monitoring_create",
                                  {"destination_type": "slack"}),
                                 ("mcp__codex_apps__codex_security_cloud__defense_factory_monitoring_create",
                                  {"requestBody": {"destinations": [{"slack_team_id": "T1", "channel_id": "C1"}]}}),
                                 ("mcp__codex_apps__codex_security_cloud__defense_factory_monitoring_update",
                                  {"requestBody": {"destinations": [{"slack_team_id": "T1", "channel_id": "C1"}]}}),
                                 ("mcp__claude-in-chrome__javascript_tool",
                                  {"text": "fetch('/api/chat.postMessage', {method: 'POST'})"})):
            with self.subTest(blocked=tool):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": tool_input}).stdout
                self.assertIn('"deny"', out)
        for method in ("chat.update", "chat.startStream", "chat.appendStream", "chat.stopStream", "chat.command",
                       "files.upload", "files.completeUploadExternal", "files.remote.share", "files.remote.add",
                       "reminders.add"):
            with self.subTest(browser=method):
                tool_input = {"text": f"fetch('/api/{method}', {{method: 'POST'}})"}
                out = self.run_hook("tool", {"tool_name": "mcp__claude-in-chrome__javascript_tool",
                                             "tool_input": tool_input}).stdout
                self.assertIn('"deny"', out)

    def test_issue_plans_and_work_comments_have_no_length_cap(self):
        body = "execution detail " * 120
        commands = [
            f"gh issue create --repo owner/repo --body '{body}'",
            f"gh issue edit 1 --repo owner/repo --add-label Ready --body '{body}'",
            f"gh issue comment 1 --repo owner/repo --body '{body}'",
            "gh issue edit 1 --repo owner/repo --body-file /tmp/plan.md",
            "gh issue create --repo owner/repo -F /tmp/seed.md",
            "gh issue comment 1 --repo owner/repo --body-file /tmp/evidence.md",
            f"gh pr comment 1 --body '{body}'",
            "gh pr comment 1 --body-file /tmp/review.md",
            f"gh pr review 1 --comment --body '{body}'",
            f"gh api repos/owner/repo/issues -f body='{body}'",
            f"gh api repos/owner/repo/issues/1 -X PATCH -f body='{body}'",
            f"gh api repos/owner/repo/issues/1/comments -f body='{body}'",
            f"gh api repos/owner/repo/pulls/1/comments -f body='{body}'",
            f"gh api repos/owner/repo/pulls/1/reviews -f body='{body}'",
            f"gh issue edit 1 --body '{body}' && gh issue edit 2 --body '{body}'",
        ]
        for agent, tool, key in (("claude", "Bash", "command"),
                                 ("codex", "exec_command", "cmd"),
                                 ("codex", "shell", "command")):
            for command in commands:
                with self.subTest(agent=agent, command=command):
                    result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: command}}, agent)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_pr_summaries_keep_the_length_cap_and_override(self):
        body = "summary detail " * 120
        commands = [
            f'gh pr create --body "$(pr-loc) {body}"',
            f'gh pr edit 1 --body "$(pr-loc) {body}"',
            f"gh api repos/owner/repo/pulls -f body='{body}'",
            f"gh api --method PATCH repos/owner/repo/pulls/1 -f body='{body}'",
            f"gh api 'repos/owner/repo/pulls/1' -X PATCH -f body='{body}'",
            "cd /tmp && pr-loc > /tmp/summary.md; gh pr create --body-file /tmp/summary.md",
            "cd /tmp && pr-loc > /tmp/summary.md; gh pr edit 1 -F /tmp/summary.md",
        ]
        for agent, tool, key in (("claude", "Bash", "command"),
                                 ("codex", "exec_command", "cmd"),
                                 ("codex", "shell", "command")):
            for command in commands:
                with self.subTest(agent=agent, command=command):
                    payload = {"tool_name": tool, "tool_input": {key: command}}
                    result = self.run_hook("tool", payload, agent)
                    self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                    self.assertIn("pr-body", result.stdout)
                    payload["tool_input"][key] = "RIO_LONG_OK=1 " + command
                    result = self.run_hook("tool", payload, agent)
                    self.assertNotIn("pr-body", result.stdout)
                    if "gh api" in command:
                        self.assertIn("pr-loc-table", result.stdout)
                    else:
                        self.assertNotIn('"permissionDecision": "deny"', result.stdout)
            result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: 'gh pr edit 1 --body "$(pr-loc) Fix the import. Local checks pass."'}}, agent)
            self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_pr_parser_returns_promptly_for_directory_change_with_semicolon(self):
        payload = {
            "tool_name": "Bash",
            "tool_input": {
                "command": "cd /tmp/straightaway-project-for-parser-test; gh pr list",
            },
        }
        result = subprocess.run(
            ["python3", str(ROOT / "pr-body.py")],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            check=True,
            timeout=2,
        )
        self.assertIsNone(json.loads(result.stdout))

    def test_pr_bodies_require_the_loc_table(self):
        denied = [
            "gh pr create --title t --body 'Fix the import.'",
            "gh pr create --fill",
            'gh pr create --title t --body "$(cat <<EOF\nFix.\nEOF\n)"',
            "gh pr edit 1 --body 'Fix the import.'",
            "gh pr edit 1 -b 'Fix the import.'",
            "gh pr edit 1 --title t --body='Fix.'",
            "gh pr edit -b 'Fix the import.'",
            "RIO_LONG_OK=1 gh pr edit 1 --body-file /tmp/summary.md",
            "RIO_LONG_OK=1 gh pr edit 1 -F /tmp/summary.md",
            "RIO_LONG_OK=1 gh pr create --title t --body-file /tmp/summary.md",
            "echo pr-loc; gh pr create --title t --body 'mentions pr-loc only'",
            "gh pr create --body '$(pr-loc) is only quoted text.'",
            "gh pr create --title '| Subsystem |' --body 'Fix the import.'",
            "gh pr create --body 'Fix the import.\n| Subsystem |' ",
        ]
        allowed = [
            "gh pr create --title t --body \"$(pr-loc)\n\nFix the import.\"",
            "gh pr edit 1 --body '| Subsystem | Lines |\n|---|---|\n| app | 3 |'",
            "gh pr edit 1 --add-label attn:glance",
            "gh pr edit 1 --title 'New title'",
            "gh pr edit 1 --title 'Mention --body in the title'",
            "RIO_LONG_OK=1 cd /tmp && pr-loc > /tmp/summary.md && gh pr create --title t --body-file /tmp/summary.md",
            "gh pr view 1 --json body",
            "git commit -m 'pr create notes'",
        ]
        for agent, tool, key in (("claude", "Bash", "command"),
                                 ("codex", "exec_command", "cmd"),
                                 ("codex", "shell", "command")):
            for command in denied:
                with self.subTest(agent=agent, denied=command):
                    result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: command}}, agent)
                    self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                    self.assertIn("pr-loc-table", result.stdout)
            for command in allowed:
                with self.subTest(agent=agent, allowed=command):
                    result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: command}}, agent)
                    self.assertNotIn("pr-loc-table", result.stdout)

    def test_prepared_pr_body_files(self):
        directory = Path(self.state)
        name = "PR body.md"
        table = "_under `app/`_\n\n| Subsystem | Files |\n|---|---:|\n| scripts | 1 |\n"
        (directory / name).write_text("Can you review this change?\n\n" + table + "Fix the import.")
        (directory / "long.md").write_text(table + "word " * 201)
        (directory / "missing-table.md").write_text("Fix the import.")
        (directory / "late-table.md").write_text("Can you review this change?\n\nFix the import.\n\n" + table)
        (directory / "limit.md").write_text(table + "word " * (200 - len(table.split())))
        for tool, key in (("Bash", "command"), ("exec_command", "cmd"), ("shell", "command")):
            cases = [
                (f"gh pr create --body-file {json.dumps(name)}", None),
                (f"gh pr edit 17 --body-file={json.dumps(name)}", None),
                (f"gh pr edit 17 -F {json.dumps(str(directory / name))}", None),
                (f"cd {json.dumps(str(directory))} && gh pr create -F {json.dumps(name)}", None),
                ("gh pr edit 17 -Flimit.md", None),
                ("gh pr create --body-file long.md", "pr-body-cap"),
                ("RIO_LONG_OK=1 gh pr create --body-file long.md", None),
                ("gh pr create --body-file missing-table.md", "pr-loc-table"),
                ("RIO_LONG_OK=1 gh pr create --body-file missing-table.md", "pr-loc-table"),
                ("gh pr create --body-file late-table.md", "pr-loc-table"),
                ("gh pr create --body-file absent.md", "pr-body-file-cap"),
                ("gh pr create --body-file -", "pr-body-file-cap"),
            ]
            for command, rule in cases:
                with self.subTest(tool=tool, command=command):
                    result = self.run_hook("tool", {
                        "tool_name": tool, "cwd": "/",
                        "tool_input": {key: command, "workdir": str(directory)},
                    })
                    if rule:
                        self.assertIn(f"[rule: {rule}]", result.stdout)
                    else:
                        self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_structured_pr_bodies(self):
        table = "| Subsystem | Files |\n|---|---:|\n| scripts | 1 |\n"
        ask_then_table = "Can you review this change?\n\n" + table + "Fix."
        wrapped_ask_then_table = "Can you review this change before\nwe merge it?\n\n" + table + "Fix."
        for create, edit in (
            ("pull_request_create", "pull_request_update"),
            ("mcp__t3_code__pull_request_create", "mcp__t3_code__pull_request_edit"),
            ("mcp__codex_apps__github_create_pull_request", "mcp__codex_apps__github_update_pull_request"),
            ("mcp__github__create_pull_request", "mcp__github__update_pull_request"),
        ):
            for tool, args, rule in (
                (create, {}, "pr-loc-table"),
                (create, {"title": "| Subsystem |", "body": "Fix."}, "pr-loc-table"),
                (create, {"body": table + "Fix."}, None),
                (create, {"body": ask_then_table}, None),
                (create, {"body": wrapped_ask_then_table}, "pr-loc-table"),
                (edit, {"title": "New title"}, None),
                (edit, {"body": ""}, "pr-loc-table"),
                (edit, {"body": table + "RIO_LONG_OK=1 word " * 201}, "pr-body-cap"),
                (edit, {"body": table + "Fix."}, None),
            ):
                with self.subTest(tool=tool, args=args):
                    result = self.run_hook("tool", {"tool_name": tool, "tool_input": args}, "codex")
                    if rule:
                        self.assertIn(f"[rule: {rule}]", result.stdout)
                        if rule == "pr-loc-table":
                            self.assertIn("one plain-English question on a single line first", result.stdout)
                    else:
                        self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_pr_api_bodies(self):
        directory = Path(self.state)
        table = "| Subsystem | Files |\n|---|---:|\n| scripts | 1 |\n"
        (directory / "pr.json").write_text(json.dumps({"body": table + "Fix."}))
        (directory / "bad.json").write_text(json.dumps({"body": "Fix."}))
        (directory / "body.md").write_text(table + "Fix.")
        endpoint = "repos/owner/repo/pulls"
        for command, rule in (
            (f"gh api {endpoint}/1", None),
            (f"gh api {endpoint}/1 -X PATCH -f title=Renamed", None),
            (f"gh api {endpoint}/1 -X PATCH -f body=Fix", "pr-loc-table"),
            (f"gh api {endpoint} --input pr.json", None),
            (f"gh api {endpoint} --input bad.json", "pr-loc-table"),
            (f"gh api {endpoint}/1 -X PATCH --input absent.json", "pr-body-file-cap"),
            (f"gh api {endpoint}/1 -X PATCH -F body=@body.md", None),
            (f"gh api {endpoint}/1/comments -f body=Comment", None),
        ):
            with self.subTest(command=command):
                result = self.run_hook("tool", {
                    "tool_name": "Bash", "cwd": str(directory), "tool_input": {"command": command},
                })
                if rule:
                    self.assertIn(f"[rule: {rule}]", result.stdout)
                else:
                    self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_ui_launches_require_verified_safety(self):
        # Only submit hook payloads. These commands are never executed.
        commands = [
            "pnpm run e2e", "npm run e2e:only", "pnpm test:e2e",
            "yarn e2e", "bun run test:e2e", "pnpm --filter desktop run e2e",
            "npx playwright test", "pnpm exec playwright test tests/app.spec.ts",
            "./node_modules/.bin/playwright test", "npx cypress run",
            "pnpm run pr:shots", "node scripts/pr-shots.mjs",
            "ssh macbook 'pnpm run e2e'", "timeout 60 npx playwright test",
            "cd /tmp && pnpm run e2e",
        ]
        for agent, tool, key in (("claude", "Bash", "command"),
                                 ("codex", "exec_command", "cmd"),
                                 ("codex", "shell", "command")):
            for command in commands:
                with self.subTest(agent=agent, command=command):
                    payload = {"tool_name": tool, "tool_input": {key: command}}
                    result = self.run_hook("tool", payload, agent)
                    self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                    self.assertIn("ui-tests-need-safe-target", result.stdout)
                    for mode in ("headless", "approved", "isolated"):
                        payload["tool_input"][key] = f"RIO_UI_TEST_MODE={mode} {command}"
                        self.assertNotIn("permissionDecision", self.run_hook("tool", payload, agent).stdout)
            for command in ("pnpm test", "pnpm run typecheck", "pnpm run build",
                            "npx playwright show-report", "rg 'playwright test' .",
                            "echo 'headless: false'", "echo 'npx playwright test'",
                            "python3 - <<'PY'\ncommands = ['pnpm run e2e', '--headed']\nPY",
                            "python3 - <<'PY'\ncases = ['npx playwright test && npx cypress open', 'timeout 60 npx playwright test --headed']\nPY"):
                result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: command}}, agent)
                self.assertNotIn('"permissionDecision": "deny"', result.stdout)

    def test_explicit_visible_launches_cannot_claim_headless(self):
        commands = [
            "npx playwright test --headed", "npx playwright test --ui",
            "npx playwright test --debug", "PWDEBUG=1 npx playwright test",
            "node -e 'chromium.launch({headless: false})'",
            "python3 -c 'browser.launch(headless=False)'",
            "node -e 'electron.launch({args: []})'",
            "npx cypress open", "cypress open",
            "npx playwright test && npx cypress open",
            "cd /tmp && npx playwright test --headed",
            "agent-browser --headed open http://example.test",
        ]
        for agent, tool, key in (("claude", "Bash", "command"),
                                 ("codex", "exec_command", "cmd")):
            for command in commands:
                for mode in ("", "headless", "approved", "isolated", "approvedly"):
                    with self.subTest(agent=agent, command=command, mode=mode):
                        cmd = f"RIO_UI_TEST_MODE={mode} {command}" if mode else command
                        result = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: cmd}}, agent)
                        if mode in ("approved", "isolated"):
                            self.assertNotIn("permissionDecision", result.stdout)
                        else:
                            self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
        payload = {"tool_name": "mcp__node_repl__js", "tool_input": {"code": "await electron.launch({})"}}
        self.assertIn("visible-tests-need-consent", self.run_hook("tool", payload).stdout)

    def test_gmail_work_profile_link(self):
        for agent in ("claude", "codex"):
            for account, fragment, expected in (
                ("rio%40straightawaycocktails.com", "all/1a238bc69de98f2d", 2),
                ("rio@straightawaycocktails.com", "search/from%3Ateam", 2),
                ("0", "all/1a238bc69de98f2d", 0),
                ("0", "search/rfc822msgid%3Ario%40straightawaycocktails.com", 0),
                ("1", "inbox/123", 0),
            ):
                with self.subTest(agent=agent, account=account, fragment=fragment):
                    link = f"https://mail.google.com/mail/u/{account}/#{fragment}"
                    result = self.run_hook("response", {"last_assistant_message": f"[Mail]({link})"}, agent)
                    self.assertEqual(result.returncode, expected, result.stderr)

    def test_em_dash_replies_pass(self):
        """Em dashes only matter in files; replies are never bounced for them."""
        for agent in ("claude", "codex"):
            for retry in (False, True):
                for delegate in (False, True):
                    with self.subTest(agent=agent, retry=retry, delegate=delegate):
                        result = self.run_hook("response", {
                            "last_assistant_message": "one" + DASH + "two",
                            "stop_hook_active": retry,
                        }, agent, delegate)
                        self.assertEqual(result.returncode, 0, result.stderr)

    def test_payload_delegate(self):
        result = self.run_hook("response", {
            "last_assistant_message": "fallback", "agent_id": "test-subagent",
        })
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_clean_response_and_ordinary_retry(self):
        for text, retry, delegate in (("Okay - done.", False, False),
                                      ("fallback", True, False),
                                      ("fallback", False, True)):
            result = self.run_hook("response", {
                "last_assistant_message": text, "stop_hook_active": retry,
            }, delegate=delegate)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_asks_must_name_step_5(self):
        for text, code in (("❓ Your call on the key: keep or remove?", 2),
                           ("❓ Merge to prod?\nWhy you: it ships to customers.", 0),
                           ("Should I go ahead?\nWhy you: this plan needs your yes before work starts.", 0),
                           ("Should I go ahead?", 2),
                           ("Want me to make that edit in agent-skills?", 2),
                           ('Build the age gate?', 2),
                           ('▶️ Next card: #445?', 2),
                           ('Should the webview be mini-only?', 2),
                           ('Two-line guard, or leave it?', 2),
                           ('Yes / no / change?', 2),
                           ('Okay to merge?', 2),
                           ('Merged? No, the PR waits on CI.', 0),
                           ('Tests pass. Built the age gate.', 0),
                           ("Kept the key and labeled it.", 0),
                           ("The audit found X. Is it worth fixing? Low value.", 0),
                           ("Ran the suite; which one failed? None.", 0)):
            with self.subTest(text=text):
                result = self.run_hook("response", {"last_assistant_message": text})
                self.assertEqual(result.returncode, code, result.stderr)

    def test_bounce_is_never_approval(self):
        rules = {r["id"]: r for r in json.loads((ROOT / "rules.json").read_text())["rules"]}
        self.assertIn("never his yes", rules["ask-needs-step-5"]["text"])
        self.assertIn("never treat silence as approval", rules["away-no-questions"]["text"])

    def test_away_bounces_every_question(self):
        """attention=away: nobody answers, so even a step-5 ask bounces."""
        for text, code in (("❓ Merge to prod?\nWhy you: it ships to customers.", 2),
                           ("Okay to merge?", 2),
                           ("Tests pass. Logged the merge ask to the inbox.", 0)):
            with self.subTest(text=text):
                result = self.run_hook("response", {"last_assistant_message": text}, attention="away")
                self.assertEqual(result.returncode, code, result.stderr)
                if code:
                    self.assertIn("away-no-questions", result.stderr)
                    self.assertNotIn("ask-needs-step-5", result.stderr)

    def test_away_matches_the_same_asks(self):  # rules.json has no regex reuse, so guard the copy
        rules = {r["id"]: r for r in json.loads((ROOT / "rules.json").read_text())["rules"]}
        self.assertEqual(rules["away-no-questions"]["match"], rules["ask-needs-step-5"]["match"])

    def test_broken_knob_registry_keeps_ungated_rules(self):
        merge = {"tool_name": "Bash", "tool_input": {"command": "gh pr " + "merge 5"}}
        for knobs in ("/nonexistent/agent-knobs.json", os.devnull):
            with self.subTest(knobs=knobs):
                result = self.run_hook("tool", merge, AGENT_KNOBS_FILE=knobs)
                self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                result = self.run_hook("response", {"last_assistant_message": "Okay to merge?"}, AGENT_KNOBS_FILE=knobs)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_rule_text_over_two_lines_still_applies(self):
        rules = Path(self.state) / "two-line.json"
        for do, decision in (("deny", "deny"), ("remind", "allow")):
            rules.write_text(json.dumps({"rules": [{"id": "two-line", "on": "tool", "do": do,
                             "match": {"tool": "^Bash$", "input": "zebra"}, "text": "first line\nsecond line"}]}))
            run = subprocess.run(["sh", str(ROOT / "run.sh"), "tool", "claude"], text=True, capture_output=True,
                                 input=json.dumps({"tool_name": "Bash", "session_id": "two-" + do, "tool_input": {"command": "echo zebra"}}),
                                 env={**os.environ, "AGENT_RULES_FILE": str(rules), "AGENT_RULES_STATE_DIR": str(Path(self.state) / "m")})
            out = json.loads(run.stdout)["hookSpecificOutput"]
            self.assertEqual(out["permissionDecision"], decision)
            self.assertIn("first line\nsecond line", out.get("permissionDecisionReason") or out["additionalContext"])

    def test_a_broken_check_lets_the_call_through_and_says_so(self):
        """One bad pattern, a truncated file, an empty file: never blocks, never silent."""
        home = Path(self.state) / "home"
        hooks, inbox = home / "scripts/hooks", home / "dev/project-manager/scripts/pm_inbox.py"
        shutil.copytree(ROOT.parent / "rules", hooks / "rules", ignore=shutil.ignore_patterns("__pycache__", ".pytest_cache"))
        shutil.copytree(ROOT.parent / "lib", hooks / "lib")
        shutil.copy(ROOT.parent.parent / "agent-knobs.json", home / "scripts/agent-knobs.json")
        inbox.parent.mkdir(parents=True)
        inbox.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$HOME/inbox.txt"\n')
        inbox.chmod(0o755)
        live, log = hooks / "rules/rules.json", home / "log/hooks.jsonl"
        good = live.read_text()
        one_bad = json.loads(good)
        next(r for r in one_bad["rules"] if r["id"] == "no-em-dash-shell-writes")["match"]["input"] = "(oops"
        env = {k: v for k, v in os.environ.items() if k not in ("AGENT_RULES_FILE", "AGENT_KNOBS_FILE", "AGENT_DELEGATE")}
        env.update(HOME=str(home), AGENT_RULES_STATE_DIR=str(home / "marks"), AGENT_HOOK_LOG=str(log))

        def call(kind, session, agent=""):
            payload = {"session_id": session, "tool_name": "Bash", "tool_input": {"command": "gh pr " + "merge 5"},
                       "last_assistant_message": "Done."}
            return subprocess.run([str(hooks / "lib/hooklog"), "PreToolUse" if kind == "tool" else "Stop",
                                   'sh "$HOME/scripts/hooks/rules/run.sh" %s %s' % (kind, agent)],
                                  input=json.dumps(payload), text=True, capture_output=True, env=env)

        for name, text in (("pattern", json.dumps(one_bad)), ("truncated", good.rstrip()[:-1]), ("empty", "")):
            with self.subTest(name):
                live.write_text(text)
                (home / "inbox.txt").unlink(missing_ok=True)
                log.unlink(missing_ok=True)
                first = call("tool", name)
                self.assertEqual(first.returncode, 0, first.stderr)
                out = json.loads(first.stdout)
                self.assertIn("GUARD RULES ARE OFF", out["systemMessage"])
                self.assertIn("GUARD RULES ARE OFF", out["hookSpecificOutput"]["additionalContext"])
                self.assertNotIn("permissionDecision", out["hookSpecificOutput"])
                if name == "pattern":
                    self.assertIn("rule no-em-dash-shell-writes:", out["systemMessage"])
                self.assertIn("agent-rules status Guard rules are not being checked", (home / "inbox.txt").read_text())
                self.assertIn("GUARD RULES ARE OFF", json.loads(log.read_text())["reason"])
                self.assertEqual(call("tool", name).stdout, "")  # told once per context
                if name != "pattern":  # a bad tool rule leaves the reply rules working
                    reply = json.loads(call("response", name + "-reply").stdout)
                    self.assertEqual(list(reply), ["systemMessage"])
                    self.assertIn("GUARD RULES ARE OFF", json.loads(log.read_text().splitlines()[-1])["reason"])
                self.assertEqual(call("tool", name + "-ag", "antigravity").stdout, "")
                live.write_text(good)
                self.assertIn('"deny"', call("tool", name).stdout)
                live.write_text(text)
                self.assertIn("GUARD RULES ARE OFF", call("tool", name).stdout)  # fixed, then broken again

    def test_pr_issue_titles(self):
        allowed = [
            'An account record is a distributor entry. Safeway Store #123, account 45678.',
            'Store #123; order #456; invoice #789; ticket #42.',
            'Color #123456 and entity &#123; are ordinary text.',
            '[Fix label printing (#924)](https://github.com/owner/repo/pull/924)',
            '[Fix label printing (#7)](https://github.com/owner/repo/issues/7)',
            'Store #123. [Fix label printing (#924)](https://github.com/owner/repo/pull/924)',
            'The run hit issues 46 seconds in.',
        ]
        blocked = [
            'PR #924 is ready.', 'Issue #7 is open.', 'PR 7 is ready.',
            'Issues #12 and #13 are open.', 'owner/repo#924 is ready.',
            'toolbox#7 is open.', 'Pull request #7 is ready.',
            'Pull requests 12 and 13 are open.',
            '[#924](https://github.com/owner/repo/pull/924)',
            '[Issue #7](https://github.com/owner/repo/issues/7)',
            '[#7](https://github.com/owner/repo/issues/7)',
            '[PR 7](https://github.com/owner/repo/pull/7)',
            '[7](https://github.com/owner/repo/issues/7)',
            '[Fix label printing (#924)](https://github.com/owner/repo/pull/924); issue #7 is open.',
        ]
        for agent in ('claude', 'codex'):
            for text in allowed + blocked:
                with self.subTest(agent=agent, text=text):
                    result = self.run_hook('response', {'last_assistant_message': text}, agent)
                    self.assertEqual(result.returncode, 2 if text in blocked else 0, result.stderr)
                    if text in blocked:
                        self.assertIn('pr-issue-titles', result.stderr)

    def test_wrap_up_names_not_numbers(self):
        """The next-step box cannot hold links, so it names PRs and issues in words."""
        tool = "mcp__ccd_turn__wrap_up"
        blocked = [
            {"recap": "What's left: 3 small fixes (#207, #228, #159).", "ask": "Start the three fixes?"},
            {"recap": "Done.", "ask": "Merge #42?"},
            {"recap": "Done:\n#207 fixed"},
            {"recap": "Order #5 shipped; PR#207 waits."},
        ]
        allowed = [
            {"recap": "What's left: the invite fix, error visibility, and number reset.", "ask": "Start them?"},
            {"recap": "Safeway Store #123 is mapped; color #123456 unchanged."},
            {"recap": "The Civic LX at #3 now reads Worth a look."},
        ]
        for data in blocked + allowed:
            with self.subTest(data=data):
                result = self.run_hook("tool", {"tool_name": tool, "tool_input": data})
                self.assertEqual(result.returncode, 0, result.stderr)
                if data in blocked:
                    verdict = json.loads(result.stdout)["hookSpecificOutput"]
                    self.assertEqual(verdict["permissionDecision"], "deny")
                else:
                    self.assertNotIn("deny", result.stdout)

    def test_tool_inputs(self):
        """Em dashes are denied only when they are being written into a file."""
        blocked = [
            ("Write", {"content": DASH}),
            ("Edit", {"old_string": "before", "new_string": DASH}),
            ("MultiEdit", {"edits": [{"old_string": "a", "new_string": DASH}]}),
            ("NotebookEdit", {"new_source": DASH}),
            ("apply_patch", "*** Begin Patch\n+" + DASH),
            ("Bash", {"command": "echo " + DASH + " > notes.md"}),
            ("Bash", {"command": "cat > app.ts <<EOF\n" + DASH + "\nEOF"}),
            ("Bash", {"command": "printf x" + DASH + " | tee out.txt"}),
            ("Bash", {"command": "sed -i '' 's/-/" + DASH + "/' f.md"}),
            ("exec_command", {"cmd": "echo " + DASH + " >> notes.md"}),
            # A grep elsewhere in the command does not excuse an em dash being written.
            ("Bash", {"command": "grep -c x f; echo " + DASH + " > notes.md"}),
            ("Bash", {"command": "grep -l x f | xargs sed -i '' 's/a/" + DASH + "/'"}),
            ("Bash", {"command": "cat > f.md <<EOF\ngrep " + DASH + "\nEOF"}),
            # A command substitution inside the grep arguments is its own command.
            ("Bash", {"command": "grep \"$(echo " + DASH + " > notes.md)\" f"}),
            ("Bash", {"command": "grep \"`echo " + DASH + " > notes.md`\" f"}),
        ]
        allowed = [
            # The em dash is only a grep pattern; the write in the same command has none.
            ("Bash", {"command": "sed -i '' 's/a/b/' f.md; grep -c '" + DASH + "' f.md"}),
            ("Bash", {"command": "cat a b > out.md && n=$(grep -c \"" + DASH + "\" out.md); echo $n"}),
            ("Bash", {"command": "sed -i '' 's/a/b/' f; if rg -q '" + DASH + "' f; then echo hit; fi"}),
            ("Bash", {"command": "echo x > a.md; grep -rn '" + DASH + "' \"$DIR\" $(ls -d src)"}),
            ("Bash", {"command": "pwd", "description": DASH}),
            ("Bash", {"command": "echo " + DASH}),
            ("Bash", {"command": "grep -rn " + DASH + " src 2>/dev/null"}),
            ("Bash", {"command": "echo " + DASH + " 2>&1"}),
            ("Bash", {"command": "git commit -m \"$(cat <<'EOF'\na " + DASH + " b\n\nCo-Authored-By: X <x@y.z>\nEOF\n)\""}),
            ("exec_command", {"cmd": "echo " + DASH}),
            ("mcp__service__update", {"command": "update", "body": DASH}),
            ("Bash", {"command": "python3 -c 'print(\"<script type=application/json>" + DASH + "\")'"}),
        ]
        for agent in ("claude", "codex"):
            for name, data in blocked:
                with self.subTest(agent=agent, blocked=data):
                    result = self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent)
                    self.assertEqual(result.returncode, 0)
                    verdict = json.loads(result.stdout)["hookSpecificOutput"]
                    self.assertEqual(verdict["permissionDecision"], "deny")
                    self.assertIn("Em dashes", verdict["permissionDecisionReason"])
            for name, data in allowed:
                with self.subTest(agent=agent, allowed=data):
                    result = self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent)
                    self.assertEqual(result.returncode, 0)
                    self.assertNotIn("Em dashes", result.stdout)

    def test_decisions_api_calls_point_to_the_skill(self):
        """A call to the Decisions API or Jev reminds the agent to load the skill; a mention being removed does not."""
        hits = [
            ("claude", "Bash", {"command": "curl https://api.openai.com/v1/decisions -d @q.json"}),
            ("claude", "Write", {"file_path": "t.py", "content": "URL = 'https://api.typesafe.ai/v1/systemone'"}),
            ("codex", "exec_command", {"cmd": "curl https://api.openai.com/v1/decisions -d @q.json"}),
        ]
        quiet = [
            ("claude", "Bash", {"command": "ls hooks/lib"}),
            ("claude", "Edit", {"file_path": "t.py", "old_string": "https://api.openai.com/v1/decisions", "new_string": "URL"}),
            ("claude", "Bash", {"command": "git commit -m 'client: note /v1/decisions types'"}),
        ]
        for agent, name, data in hits:
            with self.subTest(hit=data):
                result = self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent)
                self.assertEqual(result.returncode, 0)
                self.assertIn("utils:decisions-api", result.stdout)
        for agent, name, data in quiet:
            with self.subTest(quiet=data):
                result = self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent)
                self.assertNotIn("utils:decisions-api", result.stdout)

    def test_dev_null_redirect_is_not_a_write(self):
        home = "/Users/rio" + "redwards/"
        reads = [
            'echo "== a =="; ls ~/scripts/hooks/rules/; echo "== b =="; sed -n 1p f 2>/dev/null',
            'echo "== a =="; ls ' + home + 'dev; cat f 2>/dev/null',
            "echo x > /dev/null; ls ~/scripts/hooks/rules/",
        ]
        writes = [
            ("echo x > ~/dev/agent-skills/LEDGER.md", "agent-skills/AGENTS.md"),
            ("printf x > ~/scripts/hooks/rules/rules.json 2>/dev/null", "agent-skills/AGENTS.md"),
            ("echo " + home + "dev > notes.txt", "hardcoded home"),
            ("echo x >/dev/null_other; cat ~/dev/agent-skills/f", "agent-skills/AGENTS.md"),
        ]
        for cmd in reads:
            with self.subTest(read=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}}).stdout
                self.assertNotIn("agent-skills/AGENTS.md", out)
                self.assertNotIn("hardcoded home", out)
        for cmd, expected in writes:
            with self.subTest(write=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}}).stdout
                self.assertIn(expected, out)

    def test_removing_existing_character(self):
        result = self.run_hook("tool", {"tool_name": "Edit", "tool_input": {
            "old_string": DASH, "new_string": ",", "file_path": "/tmp/test",
        }})
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_patch_removal_and_context(self):
        patch = "*** Begin Patch\n*** Update File: example.txt\n@@\n-" + DASH + "\n+,\n unchanged " + DASH + "\n*** End Patch"
        for data in (patch, {"input": patch}, {"patch": patch}, {"command": patch}):
            result = self.run_hook("tool", {"tool_name": "apply_patch", "tool_input": data})
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")

    def test_registered_commands(self):
        for path, events in ((Path.home() / ".claude/settings.json", ("PreToolUse", "Stop", "SubagentStop")),
                             (Path.home() / ".codex/hooks.json", ("PreToolUse", "Stop"))):
            config = json.loads(path.read_text())
            for event in events:
                commands = [h["command"] for group in config["hooks"][event]
                            for h in group["hooks"] if "rules/run.sh" in h.get("command", "")]
                self.assertEqual(len(set(commands)), 1)
                payload = {"hook_event_name": event, "tool_name": "Write",
                           "tool_input": {"content": DASH}, "last_assistant_message": "fallback"}
                result = subprocess.run(commands[0], shell=True, input=json.dumps(payload),
                                        text=True, capture_output=True)
                if event == "PreToolUse":
                    self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                elif event == "Stop":
                    self.assertEqual(result.returncode, 2, result.stderr)
                else:
                    # SubagentStop runs as a delegate: ordinary rules skip, and none are scope all.
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_ordinary_rule_still_runs(self):
        result = self.run_hook("response", {"last_assistant_message": "fallback"})
        self.assertEqual(result.returncode, 2)
        self.assertIn("no-fallbacks", result.stderr)

    def test_merges_need_rio_on_every_path(self):
        """Any agent: shell gh or an MCP merge tool."""
        blocked = [
            ("Bash", {"command": "gh pr merge 12 --squash"}),
            ("exec_command", {"cmd": "gh pr merge --auto 12"}),
            ("mcp__github__merge_pull_request", {"pull_number": 12}),
            ("mcp__ccd_pr__set_auto_merge", {"enabled": True}),
        ]
        allowed = [
            ("Bash", {"command": "RIO_MERGE_OK=1 gh pr merge 12"}),
            ("Bash", {"command": "gh pr view 12 --json mergeable"}),
            ("Bash", {"command": "git merge origin/main"}),
            ("Bash", {"command": "grep -rn 'gh pr merge' hooks/"}),
            ("mcp__github__disable_pr_auto_merge", {"pull_number": 12}),
        ]
        for name, data in blocked:
            with self.subTest(blocked=data):
                out = self.run_hook("tool", {"tool_name": name, "tool_input": data}).stdout
                self.assertEqual(json.loads(out)["hookSpecificOutput"]["permissionDecision"], "deny")
        for name, data in allowed:
            with self.subTest(allowed=data):
                self.assertNotIn("merge a PR", self.run_hook("tool", {"tool_name": name, "tool_input": data}).stdout)

    def test_repeating_jobs_get_the_day_1000_question(self):
        t3 = "mcp__t3-code__schedule_task"
        hits = [
            ("Bash", {"command": "launchctl bootstrap gui/501 ~/Library/LaunchAgents/x.plist"}),
            ("exec_command", {"cmd": "crontab -l > c; crontab c"}),
            ("Write", {"file_path": "/Users/x/Library/LaunchAgents/com.rio.job.plist", "content": "x"}),
            ("mcp__scheduled-tasks__create_scheduled_task", {"taskId": "daily", "cronExpression": "0 6 * * *"}),
            (t3, {"title": "x", "enabled": False, "schedule": {"type": "fixed_time", "timeOfDay": "03:30"}}),
            (t3, {"title": "x", "schedule": {"type": "interval", "everyMs": 60000}}),
            ("mcp__t3_code__schedule_task", {"title": "x", "schedule": {"type": "webhook"}}),
        ]
        for name, data in hits:
            with self.subTest(hit=data):
                out = self.run_hook("tool", {"tool_name": name, "tool_input": data}).stdout
                self.assertIn("what will happen on day 1000?", out)
                self.assertIn("check-in date", out)
                self.assertIn("Mac Mini", out)
                self.assertNotIn('"deny"', out)
        quiet = [("Bash", {"command": cmd}) for cmd in (
            "launchctl list", "cat ~/Library/LaunchAgents/x.plist", "grep -n crontab notes.md")] + [
            ("Write", {"file_path": "/x/notes.md", "content": "crontab -e"}),
            ("mcp__scheduled-tasks__create_scheduled_task", {"taskId": "x", "fireAt": "2026-10-21T09:00:00-07:00"}),
            (t3, {"title": "x", "schedule": {"type": "once", "runAt": "2026-12-30T10:00:00-08:00"}}),
            (t3, {"scheduledTaskId": "x", "enabled": False}),
            (t3, {"scheduledTaskId": "x", "prompt": 'Use "type": "interval" jobs.'}),
        ]
        for name, data in quiet:
            with self.subTest(quiet=data):
                self.assertNotIn("day 1000", self.run_hook("tool", {"tool_name": name, "tool_input": data}).stdout)

    def test_trial_text_in_agent_files_needs_a_review_date(self):
        """A trial/temporary line added to an agent file without `review: DATE` gets a reminder; with a date, or elsewhere, it stays quiet."""
        home = "/Users/x"
        def edit(path, new):
            return ("Edit", {"file_path": path, "old_string": "a", "new_string": new})
        reminded = [
            edit(home + "/dev/agent-skills/DESIGN.md", "Current routing experiment: explicit only."),
            edit(home + "/.dotfiles/.claude/skills/x/SKILL.md", "Use X for now."),
            edit(home + "/dev/p/AGENTS.md", "A pilot of the new flow."),
            edit(home + "/dev/p/plugins/u/skills/s/SKILL.md", "Temporary shortcut: skip the check."),
            edit(home + "/dev/p/README.md", "Trial: run it for a bit."),
            edit(home + "/scripts/hooks/rules/rules.json", "temporarily off"),
            edit(home + "/dev/p/automations/job.md", "Trial of a second builder."),
            ("Write", {"file_path": home + "/dev/p/HARD_RULES.md", "content": "Temporary rule."}),
            ("Write", {"file_path": "AGENTS.md", "content": "Temporary rule."}),
            edit("./SKILL.md", "A pilot."),
            edit("automations/job.md", "Only for now."),
            ("MultiEdit", {"file_path": home + "/dev/p/AGENTS.md", "edits": [{"old_string": "a", "new_string": "A pilot."}]}),
            ("apply_patch", {"input": "*** Begin Patch\n*** Update File: " + home + "/dev/p/CLAUDE.md\n@@\n+This is a pilot.\n*** End Patch"}),
            ("apply_patch", "*** Begin Patch\n*** Update File: " + home + "/dev/p/SKILL.md\n@@\n+Only for now.\n*** End Patch"),
        ]
        quiet = [
            edit(home + "/dev/p/AGENTS.md", "Pilot. review: 2026-12-20, keep if it holds."),
            edit(home + "/dev/p/AGENTS.md", "Spike (review:2026-12-20). Temporary."),
            edit(home + "/dev/p/AGENTS.md", "Ordinary durable rule."),
            edit(home + "/dev/p/notes.md", "A trial for now."),
            edit("notes/AGENTS.md.bak", "A pilot."),
            ("MultiEdit", {"file_path": home + "/dev/p/AGENTS.md", "edits": [{"old_string": "A pilot of it.", "new_string": "Done."}, {"old_string": "temporary", "new_string": "durable"}]}),
            edit(home + "/dev/p/src/app.py", "# temporary pilot"),
            ("Write", {"file_path": home + "/dev/p/README.md", "content": "Run it. Pilot. review: 2026-12-20"}),
            ("apply_patch", {"input": "*** Begin Patch\n*** Update File: " + home + "/dev/p/CLAUDE.md\n@@\n-This is a pilot.\n+Done.\n*** End Patch"}),
        ]
        for tool, inp in reminded:
            with self.subTest(reminded=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp}).stdout
                self.assertIn("trial-needs-review-date", out)
                self.assertNotIn('"deny"', out)
        for tool, inp in quiet:
            with self.subTest(quiet=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp}).stdout
                self.assertNotIn("trial-needs-review-date", out)

    def test_piped_git_push_is_blocked(self):
        """A pipe turns a refused push into exit 0; unpiped or pipefail pushes pass."""
        blocked = [
            "git push 2>&1 | tail -12",
            "cd repo && git push -u origin feat/x 2>&1 | tail",
            "git -C ~/repo push |& tee push.log",
            "git -c core.hooksPath=.githooks push origin HEAD | cat",
            "out=$(git push 2>&1 | tail -3)",
        ]
        allowed = [
            "git push",
            "git push -u origin feat/x 2>&1",
            "set -o pipefail && git push 2>&1 | tail -12",
            "git push 2>&1 | tail -5; echo ${PIPESTATUS[0]}",
            "git push && gh pr view 1 | head",
            "git log --oneline @{u}..HEAD | head",
            "git stash push -m wip | cat",
        ]
        for command in blocked:
            with self.subTest(blocked=command):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": command}})
                self.assertIn("git push's exit code", out.stdout)
                self.assertEqual(json.loads(out.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
        for command in allowed:
            with self.subTest(allowed=command):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": command}})
                self.assertNotIn("git push's exit code", out.stdout + out.stderr)

    def test_railway_is_read_only(self):
        """Railway writes and variable values are Rio's; deploy state and logs stay readable."""
        ids = {"projectId": "p", "serviceId": "s"}
        blocked = [
            ("mcp__railway__set-variables", ids),
            ("mcp__railway__list-variables", ids),
            ("mcp__railway__redeploy", ids),
            ("mcp__railway__restart-service", ids),
            ("mcp__railway__delete-service", ids),
            ("mcp__railway__accept-deploy", ids),
            ("mcp__railway__railway-agent", {"prompt": "restart it"}),
            ("Bash", {"command": "railway up"}),
            ("Bash", {"command": "railway logs && railway up --detach"}),
            ("Bash", {"command": "railway variables"}),
            ("Bash", {"command": "railway run python3 x.py"}),
            ("Bash", {"command": "railway shell"}),
            ("Bash", {"command": "railway service delete"}),
            ("Bash", {"command": "cd app; railway redeploy -y"}),
            ("mcp__railway__deploy-template", ids),
            ("mcp__railway__reset-bucket-credentials", ids),
            ("mcp__railway__get-bucket-credentials", ids),
            ("mcp__railway__retry-domain-certificate", ids),
            ("mcp__railway__test-webhook", ids),
            ("Bash", {"command": "railway --service web up"}),
            ("Bash", {"command": "railway -s web variables"}),
            ("Bash", {"command": "/opt/homebrew/bin/railway up"}),
            ("Bash", {"command": "npx @railway/cli up"}),
            ("Bash", {"command": "sh -c 'railway up'"}),
            ("Bash", {"command": "railway scale"}),
        ]
        allowed = [
            ("mcp__railway__get-status", ids),
            ("mcp__railway__list-deployments", ids),
            ("mcp__railway__get-logs", ids),
            ("Bash", {"command": "railway status"}),
            ("Bash", {"command": "railway logs --deployment abc"}),
            ("Bash", {"command": "railway deployment list"}),
            ("Bash", {"command": "grep railway README.md"}),
            ("mcp__railway__describe-service", ids),
            ("Bash", {"command": "railway service logs"}),
            ("Bash", {"command": "railway --service web status"}),
        ]
        for tool, inp in blocked:
            with self.subTest(blocked=(tool, inp)):
                result = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
                self.assertIn("railway", result.stdout)
        for tool, inp in allowed:
            with self.subTest(allowed=(tool, inp)):
                result = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertNotIn("deny", result.stdout)

    def test_raw_railway_access_is_denied_for_claude_and_codex(self):
        for agent, tool, key in (("claude", "Bash", "command"), ("codex", "exec_command", "cmd")):
            with self.subTest(agent=agent):
                for command in ("railway variable list --json", "railway up",
                                "railway variable set DATABASE_URL=example"):
                    denied = self.run_hook("tool", {
                        "tool_name": tool, "tool_input": {key: command},
                    }, agent=agent)
                    self.assertIn("railway-cli-read-only", denied.stdout)
                    self.assertEqual(
                        json.loads(denied.stdout)["hookSpecificOutput"]["permissionDecision"], "deny",
                    )

    def assert_prod_guard(self, blocked, allowed):
        """blocked: (rule id, tool, command or MCP input); allowed: (tool, command or MCP input)."""
        def payload(tool, cmd):
            if isinstance(cmd, dict):
                return {"tool_name": tool, "tool_input": cmd}
            return {"tool_name": tool, "tool_input": {"cmd" if tool == "exec_command" else "command": cmd}}
        for rule, tool, cmd in blocked:
            with self.subTest(blocked=(tool, cmd)):
                out = json.loads(self.run_hook("tool", payload(tool, cmd)).stdout)["hookSpecificOutput"]
                self.assertEqual(out["permissionDecision"], "deny")
                self.assertIn(f"[rule: {rule}]", out["permissionDecisionReason"])
        for tool, cmd in allowed:
            with self.subTest(allowed=(tool, cmd)):
                self.assertNotIn("deny", self.run_hook("tool", payload(tool, cmd)).stdout)

    def test_neon_command_guards(self):
        """Text guards block known calls; they do not prove absence of production authority."""
        host = "ep-cool-darkness-a1b2c3d4.us-east-2.aws.neon.tech"
        pooler = "ep-cool-darkness-a1b2c3d4-pooler.c-2.us-east-2.aws.neon.tech"
        api = "https://console.neon.tech/api/v2/projects/p-1/branches"
        py = "keyfor --run NEON_API_KEY -- python3 - <<'PY'\nimport json, urllib.request\n%s\nPY"
        get = py % ("req = urllib.request.Request('%s', headers={'Authorization': 'Bearer k'})\n"
                    "data = json.load(urllib.request.urlopen(req))\nneon = data['branches']" % api)
        delete = py % ("import requests\nrequests.delete('%s/br-1')" % api)
        direct, cli, rest, mcp = ("neon-direct-connection", "neon-cli-read-only",
                                  "neon-api-read-only", "neon-mcp-read-only")
        blocked = [
            (direct, "Bash", f"psql -h {host} -U neondb_owner neondb"),
            (direct, "Bash", f"psql 'postgresql://u:p@{pooler}/neondb?sslmode=require'"),
            (direct, "Bash", f"pg_dump -h {host} -d neondb > x.dump"),
            (direct, "Bash", f"pg_restore -d 'postgres://u:p@{host}/neondb' x.dump"),
            (direct, "Bash", f"pgcli postgres://u:p@{host}/neondb"),
            (direct, "Bash", f"DATABASE_URL=postgres://u:p@{host}/neondb pnpm db:migrate"),
            (direct, "Bash", f"PGHOST={host} psql neondb"),
            (direct, "Bash", "psql \"host=db.neon.tech dbname=neondb\""),
            (direct, "Bash", "psql --host=db.neon.tech neondb"),
            (direct, "exec_command", f"psql -h {host} neondb"),
            (direct, "mcp__postgres__query", {"url": f"postgres://u:p@{host}/neondb"}),
            (cli, "Bash", "neonctl connection-string"),
            (cli, "Bash", "neonctl cs main --project-id p-1"),
            (cli, "Bash", "neonctl branches create --name x"),
            (cli, "Bash", "neonctl branches delete br-1"),
            (cli, "Bash", "neonctl branches rename a b"),
            (cli, "Bash", "neonctl branches restore main ^self@2026-10-25"),
            (cli, "Bash", "neonctl branches set-default br-1"),
            (cli, "Bash", "neonctl branches set-primary br-1"),
            (cli, "Bash", "neonctl databases list"),
            (cli, "Bash", "neonctl roles list"),
            (cli, "Bash", "neonctl set-context --project-id p-1"),
            (cli, "Bash", "neonctl auth"),
            (cli, "Bash", "neonctl ip-allow add 1.2.3.4"),
            (cli, "Bash", "neon branches delete br-1"),
            (cli, "Bash", "npx neonctl@latest branches delete br-1"),
            (cli, "Bash", "neonctl projects list && neonctl branches delete br-1"),
            (cli, "Bash", "neonctl --api-key x branches delete br-1"),
            (cli, "Bash", "keyfor --run NEON_API_KEY -- neonctl branches delete br-1"),
            (cli, "Bash", "if true; then neonctl branches delete br-1; fi"),
            (cli, "Bash", "(neon branches delete br-1)"),
            (cli, "Bash", "neonctl branches delete br-1; echo done"),
            (rest, "Bash", f"curl -X DELETE -H 'Authorization: Bearer k' {api}/br-1"),
            (rest, "Bash", f"curl -sS --request POST {api}"),
            (rest, "Bash", f"curl -s -d '{{}}' {api}"),
            (rest, "Bash", f"curl --json '{{}}' {api}"),
            (rest, "Bash", f"curl -s \\\n  -X PATCH \\\n  {api}/br-1"),
            (rest, "Bash", "curl https://console.neon.tech/api/v2/projects/p-1/connection_uri?role_name=x"),
            (rest, "Bash", f"curl {api}/b/roles/r/reveal_password"),
            (rest, "Bash", "RIO_NEON_WRITE_OK=1 curl https://console.neon.tech/api/v2/projects/p-1/connection_uri"),
            (rest, "Bash", delete),
            (rest, "Bash", py % f"urllib.request.Request('{api}/b', method=\"DELETE\")"),
            (rest, "Bash", f"node -e \"fetch('{api}', {{method: 'POST'}})\""),
            (mcp, "mcp__neon__run_sql", {"sql": "drop table x"}),
            (mcp, "mcp__neon__get_connection_string", {}),
            (mcp, "mcp__neon__run_sql_transaction", {}),
            (mcp, "mcp__neon__prepare_database_migration", {}),
            (mcp, "mcp__neon__complete_database_migration", {}),
            (mcp, "mcp__neon__provision_neon_auth", {}),
            (mcp, "mcp__neon__delete_branch", {}),
            (mcp, "mcp__plugin_neon_neon__run_sql", {}),
        ]
        allowed = [
            ("Bash", "grep neon.tech"),
            ("Bash", "grep -rh neon.tech docs"),
            ("Bash", "git commit -m \"neon cleanup\""),
            ("Bash", "gh pr view 448"),
            ("Bash", "echo 'see https://neon.tech/docs/connect'"),
            ("Bash", "psql postgres://localhost/straightaway_next_dev"),
            ("Bash", "psql -h 127.0.0.1 straightaway_next_test"),
            ("Bash", "pnpm db:migrate"),
            ("Bash", "createdb x"),
            ("Bash", "pg_restore -d straightaway_next_recovery_check file.dump"),
            ("Bash", "neonctl projects list"),
            ("Bash", "neonctl projects get p-1"),
            ("Bash", "neonctl branches list --project-id p-1 -o json"),
            ("Bash", "neonctl -o json branches get main"),
            ("Bash", "neonctl me"),
            ("Bash", "neonctl orgs list"),
            ("Bash", "neonctl operations list --project-id p-1"),
            ("Bash", "neonctl --help"),
            ("Bash", "neonctl --version"),
            ("Bash", "neonctl branches --help"),
            ("Bash", "neon projects list"),
            ("Bash", "keyfor --run NEON_API_KEY -- neonctl branches list"),
            ("Bash", f"curl -s -H 'Authorization: Bearer k' {api}"),
            ("Bash", f"curl -s {api} | jq . | cut -d ' ' -f1"),
            ("Bash", get),
            # Rio's explicit yes for that call: the documented write override
            ("Bash", f"RIO_NEON_WRITE_OK=1 curl -X DELETE {api}/br-1"),
            ("Bash", "RIO_NEON_WRITE_OK=1 " + delete),
            ("mcp__neon__list_projects", {}),
            ("mcp__neon__describe_branch", {}),
            ("mcp__neon__get_database_tables", {}),
            ("Bash", "python3 - <<'PY'\nneon = 2\nPY"),
            # prose: neon as a word, not a command token; neon.tech without a host shape
            ("Bash", PROD_GUARD_NOTE),
            ("Bash", "echo 'connect to any .neon.tech host' >> notes.md"),
            ("Bash", "echo \"the Neon branch (neon cleanup) is done\""),
            ("Bash", "git commit -m \"fix(neon): cleanup\""),
            ("Bash", "grep -E \"neon|vercel\" notes.md"),
            ("Bash", "grep -c \"neonctl branches delete\" notes.md"),
        ]
        self.assert_prod_guard(blocked, allowed)

    def test_vercel_blocks_credentials_not_ordinary_operations(self):
        """Vercel operations stay available; credential exports and direct DB access do not."""
        cli, mcp, api = "vercel-cli-read-only", "vercel-mcp-read-only", "vercel-api-read-only"
        blocked = [(cli, "Bash", cmd) for cmd in (
            "vercel", "vercel --debug", "vercel .", "vercel apps/web", "vercel deploy",
            "vercel --prod", "vercel deploy --prod", "vercel build", "vercel build --prod",
            "vercel build --target production", "vercel dev", "vercel redeploy dpl_1",
            "vercel promote dpl_1", "vercel rollback", "vercel rm dpl_1", "vercel remove x",
            "vercel alias set a b", "vercel domains ls", "vercel dns ls", "vercel certs ls",
            "vercel pull --environment=production", "vercel link --yes", "vercel git connect",
            "vercel integration add neon", "vercel teams switch x", "vercel api /v9/projects",
            "vercel secrets ls", "vercel rolling-release start", "vercel project rm x",
            "vercel project add x", "vercel env pull .env.prod", "vercel env add X production",
            "vercel env rm X", "vercel blob del x", "vercel ls --prod",
            "vercel ls && vercel env pull", "vercel ls; vercel deploy",
            "vercel logout && vercel env pull", "vc logout; vc deploy",
            "cd apps/web && vercel --prod --yes", "npx vercel@latest deploy",
            "npx --yes vercel env pull", "pnpm dlx vercel deploy",
            "pnpm -C apps/web exec vercel deploy", "/opt/homebrew/bin/vercel deploy",
            "sh -c 'vercel deploy'", "bash -lc \"vercel env pull\"",
            "ssh mini 'cd x && vercel deploy'", "ssh mini vercel deploy",
            "VERCEL_ORG_ID=x vercel deploy", "x=$(vercel env pull)",
            "vercel --scope straightaway deploy", "bash <<'EOF'\nvercel deploy\nEOF",
            "vc", "vc deploy", "vc --prod", "vc env pull", "npx vc deploy",
            "vc deploy --prod", "cd apps/web && vercel --prod", "npx vercel deploy",
            "pnpm dlx vercel pull", "pnpm exec vercel env pull", "vercel; echo done",
            "if true; then vercel deploy; fi", "for d in a; do vercel deploy; done",
            "(cd apps/web && vercel deploy)", "(vercel deploy)", "true && { vercel deploy; }",
            "cat <(vercel env pull /dev/stdout)", "/bin/zsh -c \"vercel env pull\"",
            "bash --norc -c 'vercel deploy'",
        )] + [(api, "Bash", cmd) for cmd in (
            "curl -s -H \"Authorization: Bearer $VERCEL_TOKEN\" 'https://api.vercel.com/v9/projects/prj_x/env?decrypt=true'",
            "curl https://api.vercel.com/v10/projects/prj_x/env/env_1",
            "curl -X POST https://api.vercel.com/v13/deployments -d @body.json",
            "curl -X DELETE https://api.vercel.com/v9/projects/prj_x",
            "curl --request PATCH https://api.vercel.com/v9/projects/prj_x",
            "curl -X POST https://api.vercel.com/v1/integrations/deploy/prj_x/abc",
            "python3 -c \"import requests; requests.post('https://api.vercel.com/v13/deployments', json={})\"",
        )] + [
            (cli, "exec_command", "vercel env pull"),
            (cli, "shell", "vercel deploy"),
            (mcp, "mcp__vercel__deploy_to_vercel", {}),
            (mcp, "mcp__vercel__buy_domain", {}),
            (mcp, "mcp__plugin_vercel_vercel__deploy_to_vercel", {}),
        ]
        allowed = [("Bash", cmd) for cmd in (
            "vercel ls", "vercel list", "vercel inspect https://x.vercel.app --logs",
            "vercel logs https://x.vercel.app --json", "vercel whoami", "vercel env ls",
            "vercel env ls production", "vercel project ls", "vercel project inspect x",
            "vercel help deploy", "vercel --version", "vercel -v", "vercel --help",
            "vercel --scope straightaway ls", "vercel -S straightaway logs x",
            "npx vercel@latest ls", "x=$(vercel ls)", "cd apps/web && vercel ls",
            "grep vercel README.md", "cat apps/web/vercel.json",
            "git commit -m \"fix vercel deploy notes\"", "pnpm add -D vercel",
            "npm i -g vercel@latest", "which vercel neonctl", "pnpm build",
            "python3 - <<'PY'\nvercel = 1\nPY",
            "vc ls", "vc logs https://x.vercel.app", "which vc",
            "vercel logout", "vc logout",
            "curl -s -H \"Authorization: Bearer $VERCEL_TOKEN\" https://api.vercel.com/v9/projects",
            "curl 'https://api.vercel.com/v6/deployments?projectId=prj_x&limit=5'",
            "grep -rn api.vercel.com docs",
            # prose and arguments: vercel/vc is a word here, not a command token
            PROD_GUARD_NOTE, "git commit -m \"docs: vercel env notes\"",
            "git commit -m \"build(vercel): previews\"", "grep -r \"vercel env pull\" docs/",
            "echo \"run vercel deploy later\" >> notes.md", "pnpm --filter web build",
            "echo \"the CLI (vercel deploy) is blocked\"", "grep -c \"vercel env pull\" notes.md",
            "jq '.rules[] | select(.id | test(\"neon|vercel|railway\"))' rules.json",
            "ls node_modules/vercel/", "grep vc: notes.md", "echo vercel-cli-read-only",
        )] + [
            ("mcp__vercel__list_deployments", {}),
            ("mcp__cc2864ed-59dd-4ac4-a1e2-247e40f6ed6a__list_deployments", {}),
            ("mcp__cc2864ed-59dd-4ac4-a1e2-247e40f6ed6a__get_runtime_logs", {}),
            ("mcp__vercel__get_deployment_build_logs", {}),
            ("mcp__vercel__search_vercel_documentation", {}),
            ("mcp__vercel__web_fetch_vercel_url", {}),
        ]
        # Reclassify the former blanket-denied operations; retain every wrapper case.
        credential_cases = [case for case in blocked if any(token in str(case[2])
            for token in (" pull", "/env", "decrypt"))]
        allowed += [(tool, value) for _, tool, value in blocked if (_, tool, value) not in credential_cases]
        blocked = credential_cases + [(cli, "Bash", value) for value in (
            "vercel login && vc env get DATABASE_URL", "vercel env --environment production pull",
            "vercel env run -- printenv", "vercel --scope team pull",
            "vercel api --method GET /v9/projects/prod/env?decrypt=true",
        )] + [(mcp, name, {}) for name in (
            "mcp__vercel__get_environment_variables", "mcp__vercel__decrypt_environment_variable",
            "mcp__plugin_vercel_tools__export_secrets",
            "mcp__vercel__filter_project_envs",
            # the desktop connector is named by a UUID, not "vercel"
            "mcp__cc2864ed-59dd-4ac4-a1e2-247e40f6ed6a__get_project_env",
            "mcp__cc2864ed-59dd-4ac4-a1e2-247e40f6ed6a__get_shared_env_var",
            "mcp__cc2864ed-59dd-4ac4-a1e2-247e40f6ed6a__filter_project_envs",
        )]
        allowed += [("Bash", "vercel login"), ("Bash", "vercel env add FLAG preview")]
        self.assert_prod_guard(blocked, allowed)

    def test_plugin_snapshots_are_read_only(self):
        """Installed snapshots reject writes; the source repo and reads stay open."""
        snap = "/Users/x/.cl" + "aude/rem" + "ote/plugins/h1/skills/triage/SKILL.md"
        old = "/Users/x/.cl" + "aude/plugins/ca" + "che/h1/skills/triage/SKILL.md"
        src = "/Users/x/dev/agent-skills/plugins/utils/skills/triage/SKILL.md"
        blocked = [
            ("Edit", {"file_path": snap, "old_string": "a", "new_string": "b"}),
            ("Write", {"file_path": old, "content": "hi"}),
            ("Bash", {"command": "cd %s && python3 - <<EOF\nx\nEOF" % snap}),
            ("Bash", {"command": "echo hi > %s" % snap}),
            ("Bash", {"command": "cd %s && echo hi > a.md" % snap}),
            ("Bash", {"command": "cp a.md %s" % snap}),
            ("Bash", {"command": "mv a.md %s" % snap}),
            ("Bash", {"command": "sed -i '' s/a/b/ %s" % snap}),
            ("Bash", {"command": "echo hi | tee %s" % snap}),
        ]
        allowed = [
            ("Edit", {"file_path": src, "old_string": "a", "new_string": "b"}),
            ("Bash", {"command": "cat %s" % snap}),
            ("Bash", {"command": "diff %s %s" % (src, snap)}),
            ("Bash", {"command": "grep -rn foo %s" % snap}),
            ("Bash", {"command": "cp a.md b.md; cat %s" % snap}),
            ("Bash", {"command": "cd %s && grep -n x a.md 2>/dev/null; head b.md >&2" % snap}),
            ("Bash", {"command": "claude plugin update utils@rio-agent-skills"}),
            # a file that mentions the path is not a write into it
            ("Write", {"file_path": src, "content": "import('%s')" % old}),
            # documenting the path inside the source repo is not a write to it
            ("Bash", {"command": "cd ~/dev/agent-skills && cat > R.md <<EOF\n%s\nEOF" % snap}),
        ]
        for tool, inp in blocked:
            with self.subTest(blocked=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertIn("read-only snapshots", out.stdout + out.stderr)
        for tool, inp in allowed:
            with self.subTest(allowed=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertNotIn("read-only snapshots", out.stdout + out.stderr)

    def test_env_dumps_only_in_command_position(self):
        """Only a real environment dump is denied; the word env in prose or a shebang is not."""
        blocked = [
            "env", "env | sort", "env|sort", "echo hi; env", "echo hi && env > out.txt",
            "x=$(env)", "`env`", "printenv", "printenv | cut -d= -f1", "sudo env",
            "ssh mini env", "ssh mini 'env | sort'", "ssh -o BatchMode=yes mini printenv",
            "ssh mini sudo env", "FOO=1 env", "ls\nenv\nls", "launchctl print gui/501",
            "echo a\nenv | sort",
            "/usr/bin/env", "/usr/bin/env | sort", "/usr/bin/printenv", "command env",
            "exec env", "time env", "env -0", "env -u FOO", "printenv -0", "sudo -u root env",
            "ssh mini -- env", "export", "export -p", "set", "set | grep KEY", "declare -x",
            "typeset -x", "launchctl export",
            # A count elsewhere in the command once exempted a real dump (grumbo, 2026-11-27).
            "env; wc -l x", "env | grep -i account", "set | grep -i account", "env | grep KEY | wc",
        ]
        allowed = [
            "env FOO=bar cmd", "/usr/bin/env bash", "printenv HOME", "env -i FOO=1 sh x",
            "echo use env var here", "cat > f.md <<'EOF'\nSet each env var in Vercel\nEOF",
            "cat > run.sh <<'EOF'\n#!/usr/bin/env bash\necho hi\nEOF",
            "cat > run.sh <<'EOF'\n#!/usr/bin/env python3\nEOF",
            "gh issue comment 1 --body 'env is dumped here'", "ls .env", "envsubst < a",
            "env | grep -c KEY", "printenv | wc -l", "git commit -m 'fix env handling'",
            "cat .env.example", "source .venv/bin/activate",
            "/usr/bin/env python3 script.py", "env -u FOO cmd", "command -v env", "sudo -u root ls",
            "set -euo pipefail", "set -- a b", "if [ -n \"$x\" ]; then set -x; fi", "export FOO=1",
            "export -f myfn", "declare -A map", "declare -p FOO", "launchctl getenv X",
        ]
        for command in blocked:
            with self.subTest(blocked=command):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": command}})
                self.assertIn("dumps the whole environment", out.stdout)
        for command in allowed:
            with self.subTest(allowed=command):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": command}})
                self.assertNotIn("dumps the whole environment", out.stdout)

    def test_scratchpad_paths_do_not_route_to_system_skill(self):
        """Claude scratchpad dirs embed the repo name (-dev-agent-skills/): never a system path."""
        scratch = "/private/tmp/claude-501/-Users-x-dev-agent-skills/sess/scratchpad/"
        cmds = [
            "cat > " + scratch + "a.md <<EOF\nhi\nEOF",
            "echo hi > " + scratch + "a.md",
            "sed -i s/a/b/ " + scratch + "a.md",
        ]
        for cmd in cmds:
            with self.subTest(cmd=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertNotIn("agent-skills/AGENTS.md", out.stdout)
        real = "cat > ~/dev/agent-skills/x.md <<EOF\nhi\nEOF"
        out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": real}})
        self.assertIn("agent-skills/AGENTS.md", out.stdout)

    def test_piped_pytest_only_blocks_full_runs(self):
        """A piped full suite is denied; a piped single test file is a focused run."""
        blocked = ["pytest -q | tail -5", "python3 -m pytest -q 2>&1 | tail -3"]
        allowed = [
            "python3 -m pytest -q hooks/rules/test_rules.py 2>&1 | tail -3",
            "pytest -q tests/unit/test_a.py | tail",
            "pytest -q -k ledger | tail",
        ]
        for cmd in blocked:
            with self.subTest(blocked=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertIn("piping a full pytest run", out.stdout)
        for cmd in allowed:
            with self.subTest(allowed=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertNotIn("piping a full pytest run", out.stdout)

    def test_raw_tabs_are_never_written(self):
        """Sheets writes aimed at a distributor Raw tab are denied; reads and other tabs pass."""
        raw = "Springboard-" + "Raw"
        py = "service.spreadsheets().values().%s(spreadsheetId=ID, range='" + raw + "!A1', body=b).execute()"
        denied = [
            ("Bash", {"command": "python3 -c \"" + py % "append" + "\""}),
            ("Bash", {"command": "python3 -c \"" + py % "update" + "\""}),
            ("Bash", {"command": "gws sheets spreadsheets values append --params '{\"range\":\"Columbia-Full-" + "Raw!A1\"}'"}),
            ("Bash", {"command": "gog sheets append ID '" + raw + "!A1' a b"}),
            ("Bash", {"command": "curl -X POST https://sheets.googleapis.com/v4/spreadsheets/ID/values/" + raw + "!A1:append"}),
            ("Write", {"file_path": "/tmp/x.py", "content": "ws = sh.worksheet('Americal-" + "Raw')\nws.update('A1', rows)\n"}),
            ("Write", {"file_path": "/tmp/x.py", "content": "r = {'appendCells': {}}  # Romano-" + "Raw sheetId"}),
        ]
        allowed = [
            ("Bash", {"command": "python3 -c \"" + py % "get" + "\""}),
            ("Bash", {"command": "gog sheets get ID '" + raw + "!A1:Z9'"}),
            ("Bash", {"command": "python3 -c \"" + (py % "append").replace(raw, "Springboard-Clean") + "\""}),
            ("Bash", {"command": "grep -n 'append' foo.py && echo " + raw}),
        ]
        for tool, inp in denied:
            with self.subTest(denied=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertIn("deny", out.stdout)
                self.assertIn("Raw tabs", out.stdout)
        for tool, inp in allowed:
            with self.subTest(allowed=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertNotIn("Raw tabs", out.stdout)

    def test_sheet_notes_get_reader_reminder(self):
        """Cell note writes get the reader guidance. Reads stay quiet."""
        cells = {"updateCells": {"rows": [{"values": [{"note": "QuickBooks CSV rows 10, 12"}]}], "fields": "note"}}
        reminded = [
            ("mcp__15d3f519-e889-4356-8b0c-87d349a3deb2__update_spreadsheet", {"spreadsheetId": "X", "requests": [cells]}),
            ("Bash", {"command": "gws sheets spreadsheets batchUpdate --json '" + json.dumps({"requests": [cells]}) + "'"}),
            ("Bash", {"command": "python3 - <<'PY'\nreq = {'updateCells': {'rows': [{'values': [{'note': note}]}]}}\nservice.spreadsheets().batchUpdate(body=b)\nPY"}),
            ("Write", {"file_path": "/tmp/x.gs", "content": "sheet.getRange('A1').setNote('x');"}),
            ("Write", {"file_path": "/tmp/x.py", "content": "ws.update_note('A1', 'x')"}),
            # Codex helper shape that wrote the Oct 2026 COGS audit-trail notes.
            ("Bash", {"command": "cat > a.py <<'PY'\ndef cell(value=None, note=None):\n    result['note'] = note\nplan.append({'updateCells': {'fields': 'userEnteredValue,note'}})\nPY"}),
        ]
        quiet = [
            ("Bash", {"command": "gws sheets spreadsheets values get --params '{\"range\":\"Notes!A1:B9\"}'"}),
            ("Bash", {"command": "gws sheets spreadsheets get --params '{\"fields\":\"sheets(data(rowData(values(note))))\"}'"}),
            ("Bash", {"command": "jq '.note' notes.json"}),
            ("Write", {"file_path": "/tmp/notes.md", "content": "Spreadsheets need fewer notes: keep them short."}),
        ]
        for tool, inp in reminded:
            with self.subTest(reminded=tool):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertIn("Read the cell notes guidance in core:present (ref/sheets-copy.md) before editing.", out.stdout)
                self.assertNotIn('"deny"', out.stdout)
        for tool, inp in quiet:
            with self.subTest(quiet=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertNotIn("Read the cell notes guidance in core:present (ref/sheets-copy.md) before editing.", out.stdout)

    def test_system_edits_route_to_system_skill(self):
        """Edit/Write into Rio's system files get the overhaul nudge; other paths do not."""
        hit = [
            ("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"}),
            ("Write", {"file_path": "/Users/x/.dotfiles/.claude/agents/x.md", "content": "hi"}),
            ("Edit", {"file_path": "/Users/x/scripts/hooks/rules/rules.json", "old_string": "a", "new_string": "b"}),
            ("Edit", {"file_path": "/Users/x/.dotfiles/MACHINE_SETUP.md", "old_string": "a", "new_string": "b"}),
            ("Edit", {"file_path": "/Users/x/scripts/hooks/retro-loop.sh", "old_string": "a", "new_string": "b"}),
        ]
        scratch = "/private/tmp/claude-501/-Users-x-dev-agent-skills/sess/scratchpad/notes.md"
        miss = [
            ("Write", {"file_path": "/Users/x/dev/app/README.md", "content": "hi"}),
            ("Write", {"file_path": scratch, "content": "hi"}),
            ("Edit", {"file_path": scratch, "old_string": "a", "new_string": "b"}),
        ]
        for tool, inp in hit:
            with self.subTest(hit=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertIn("agent-skills/AGENTS.md", out.stdout)
        for tool, inp in miss:
            with self.subTest(miss=inp):
                out = self.run_hook("tool", {"tool_name": tool, "tool_input": inp})
                self.assertNotIn("agent-skills/AGENTS.md", out.stdout)

    def test_system_search_heading_arrow_is_not_redirect(self):
        reads = 'cd ~/dev/agent-skills/plugins && echo "== refs from core skills (file -> target)"; grep -r pattern core/skills'
        writes = 'cd ~/dev/agent-skills/ && echo "file -> target" > note.md'
        for cmd, expected in ((reads, False), (writes, True)):
            with self.subTest(command=cmd):
                result = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertEqual("system-changes-via-skill-bash" in result.stdout, expected)

    def test_dotfiles_shell_writes_route_to_system_skill(self):
        """Shell writes into ~/.dotfiles (incl. symlinks) get the nudge; reads do not."""
        hit = [
            "ln -s ../.agents/skills ~/.dotfiles/.claude/skills",
            "D=~/.dotfiles; mv a $D/.agents/skills/",
            "cat >> ~/.dotfiles/.gitignore <<EOF\nx\nEOF",
        ]
        miss = [
            "ls -la ~/.dotfiles/.agents/skills",
            "git -C ~/.dotfiles status --short",
            "ln -s a ~/dev/app/b",
        ]
        for cmd in hit:
            with self.subTest(hit=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertIn("agent-skills/AGENTS.md", out.stdout)
        for cmd in miss:
            with self.subTest(miss=cmd):
                out = self.run_hook("tool", {"tool_name": "Bash", "tool_input": {"command": cmd}})
                self.assertNotIn("agent-skills/AGENTS.md", out.stdout)

    def test_subagent_skill_line(self):
        """Subagent briefs must say which skill to load (or none); web lookups are exempt."""
        def spawn(prompt, kind="core:reviewer"):
            return self.run_hook("tool", {"tool_name": "Agent", "tool_input": {
                "description": "x", "prompt": prompt, "subagent_type": kind}})
        blocked = spawn("review the diff")
        self.assertEqual(json.loads(blocked.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertIn("deny", spawn("Do X. Mention the Skill: line later.").stdout)
        for out in (spawn("Skill: core:review (plugins/core/skills/review/SKILL.md). Load it first."),
                    spawn("Skill: none\nfind the config"),
                    spawn("read this url", "web-fetch")):
            self.assertNotIn("deny", out.stdout)

    def test_subagent_model_size_nudge(self):
        """Dec 10: both front desks ran every worker on the priciest model. A launch that names
        no model gets Rio's sizing rule of thumb; it never blocks. Pinned agent types and
        launches that name a model stay quiet. Covers Claude, Codex and T3 Code launchers."""
        def launch(tool, tool_input):
            return self.run_hook("tool", {"tool_name": tool, "tool_input": tool_input}).stdout
        brief = "Skill: none\nfind the config"
        nudged = [("Agent", {"prompt": brief, "subagent_type": "general-purpose"}),
                  ("spawn_agent", {"message": "x"}),
                  ("mcp__t3-code__delegate_task", {"task": "x"}),
                  ("mcp__t3-code__t3_thread_launch", {"title": "x", "message": "y"})]
        quiet = [("Agent", {"prompt": brief, "model": "haiku"}),
                 ("Agent", {"prompt": brief, "subagent_type": "core:investigator"}),
                 ("spawn_agent", {"message": "x", "model": "gpt-6-luna"}),
                 ("mcp__t3-code__delegate_task", {"task": "x", "target": {"model": "sonnet"}}),
                 ("Bash", {"command": "echo spawn_agent"})]
        for tool, tool_input in nudged:
            with self.subTest(nudged=tool):
                out = json.loads(launch(tool, tool_input))["hookSpecificOutput"]
                self.assertEqual(out["permissionDecision"], "allow")
                self.assertIn("subagent-model-size", out["additionalContext"])
                self.assertIn("rule of thumb", out["additionalContext"])
                self.assertIn("small task can run on small models", out["additionalContext"])
                self.assertIn("Sonnet/Terra", out["additionalContext"])
                self.assertIn("never Fable or Astra", out["additionalContext"])
        for tool, tool_input in quiet:
            with self.subTest(quiet=tool, tool_input=tool_input):
                self.assertNotIn("subagent-model-size", launch(tool, tool_input))

    def test_unpinned_reviewer_launch_gets_the_sizing_reminder(self):
        """The reviewer agent type has no model pin: its launcher names the tier."""
        out = self.run_hook("tool", {"tool_name": "Agent", "tool_input": {
            "prompt": "Skill: core:review\nreview", "subagent_type": "core:reviewer"}}).stdout
        self.assertIn("subagent-model-size", out)

    def test_launch_naming_fable_or_astra_draws_the_ruled_out_line(self):
        """Rio, Dec 10: never delegate to Fable or Astra. Advice only; the launch still runs."""
        def launch(tool, tool_input):
            return self.run_hook("tool", {"tool_name": tool, "tool_input": tool_input}).stdout
        hits = [("Agent", {"prompt": "Skill: none\nx", "model": "fable"}),
                ("Agent", {"prompt": "Skill: none\nx", "model": "claude-fable-5-2"}),
                ("spawn_agent", {"message": "x", "model": "gpt-6.2-astra"}),
                ("mcp__t3-code__delegate_task", {"task": "x", "target": {"model": "Fable"}})]
        for tool, tool_input in hits:
            with self.subTest(hit=tool_input):
                out = json.loads(launch(tool, tool_input))["hookSpecificOutput"]
                self.assertEqual(out["permissionDecision"], "allow")
                self.assertIn("subagent-model-ruled-out", out["additionalContext"])
                self.assertIn("ruled out Fable and Astra", out["additionalContext"])
                self.assertNotIn("subagent-model-size", out["additionalContext"])
        for tool, tool_input in [("Agent", {"prompt": "Skill: none\nx", "model": "sonnet"}),
                                 ("spawn_agent", {"message": "x", "model": "gpt-6.1-terra"}),
                                 ("Bash", {"command": "echo '\"model\":\"fable\"'"})]:
            with self.subTest(quiet=tool_input):
                self.assertNotIn("subagent-model-ruled-out", launch(tool, tool_input))

    def test_partial_session_reads_get_the_full_read_rule(self):
        """Oct 29: a captain answered "what did I ask for?" from `show | awk` user turns only.
        Partial reads get the full-read rule in Claude and Codex; full reads and search stay quiet."""
        partial = [
            "session-handoff show codex:a 2>/dev/null | awk '/^### user/{p=1;print;next} p' | head -120",
            "session-handoff show codex:a --format json | python3 -c 'import json'",
            "session-handoff show codex:a 2>&1 | sed -n '/please add/,$p'",
            "session-handoff show claude:a > t.md; grep -n -i fix t.md",
            "session-handoff show claude:a --human-only",
            "session-handoff peek claude:a --overview",
            "~/.dotfiles/.agents/bin/session-handoff peek codex:a --tokens 4000",
        ]
        full = [
            "session-handoff show claude:a",
            "session-handoff show claude:a > \"$TMPDIR/a.md\" 2>&1; wc -l \"$TMPDIR/a.md\"",
            "session-handoff search \"full transcript\" --limit 40 | head -50",
            "session-handoff search awk --session claude:a",
            "session-handoff path claude:a",
            "python3 - <<'EOF'\nrep(S, \"Read with `session-handoff peek <id>`\", \"x\")\nEOF",
        ]
        for agent, tool, key in (("claude", "Bash", "command"), ("codex", "exec_command", "cmd")):
            for cmd in partial:
                with self.subTest(agent=agent, partial=cmd):
                    out = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: cmd}}, agent).stdout
                    self.assertIn("session-read-partial", out)
                    self.assertNotIn('"deny"', out)
            for cmd in full:
                with self.subTest(agent=agent, full=cmd):
                    out = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: cmd}}, agent).stdout
                    self.assertNotIn("session-read-partial", out)

    def test_global_rules_placement_covers_claude_and_codex(self):
        home = "/Users/rio" + "redwards/"
        hits = [
            ("Edit", {"file_path": home + ".claude/CLAUDE.md", "old_string": "a", "new_string": "b"}),
            ("apply_patch", {"input": "*** Begin Patch\n*** Update File: " + home + ".dotfiles/.agents/AGENTS.md\n+- x\n*** End Patch"}),
            ("apply_patch", "*** Begin Patch\n*** Update File: " + home + ".codex/AGENTS.md\n+- x\n*** End Patch"),
        ]
        misses = [("apply_patch", "*** Begin Patch\n*** Update File: " + home + "dev/x/AGENTS.md\n+- x\n*** End Patch")]
        for agent in ("claude", "codex"):
            for name, data in hits:
                with self.subTest(agent=agent, hit=data):
                    self.assertIn("the global rules file loads", self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent).stdout)
            for name, data in misses:
                with self.subTest(agent=agent, miss=data):
                    self.assertNotIn("the global rules file loads", self.run_hook("tool", {"tool_name": name, "tool_input": data}, agent).stdout)

    def test_global_rules_placement_resolves_relative_paths_from_cwd(self):
        home = self.HOME_X
        for cwd, path, global_file in (
            (home + "/.dotfiles", "./.agents/AGENTS.md", True),
            (home, ".claude/CLAUDE.md", True),
            (home + "/dev/app", "../../.codex/AGENTS.md", True),
            (home + "/dev/app", ".claude/CLAUDE.md", False),
            (home + "/dev/app", "AGENTS.md", False),
            (None, ".agents/AGENTS.md", False),
        ):
            for agent, tool in (("claude", "Edit"), ("codex", "apply_patch")):
                for name, data in self.shapes(tool, path):
                    with self.subTest(agent=agent, cwd=cwd, path=path, shape=data):
                        out = self.run_hook("tool", {"cwd": cwd, "tool_name": name, "tool_input": data}, agent).stdout
                        self.assertEqual("global-rules-placement" in out, global_file)

    def test_global_rules_placement_blocks_additions_only(self):
        home = self.HOME_X
        target = home + "/.dotfiles/.agents/AGENTS.md"
        for path in (target, home + "/.codex/AGENTS.md", home + "/dev/agent-skills/GLOBAL-AGENTS.md"):
            for name, data in self.all_shapes(path, "+- Vercel variables: plain config is type Config."):
                for _ in range(2):  # a block, so it holds on the second try too
                    with self.subTest(path=path, tool=name):
                        out = self.call(name, data)
                        self.assertIn('"deny"', out)
                        self.assertIn("RIO_GLOBAL_RULE_OK=1", out)
        multi = {"file_path": target, "edits": [{"old_string": "a", "new_string": ""}, {"old_string": "b", "new_string": "c"}]}
        self.assertIn('"deny"', self.call("MultiEdit", multi))
        # Deleting text is always fine.
        multi["edits"][1]["new_string"] = ""
        gone = "*** Begin Patch\n*** Update File: " + target + "\n@@\n keep\n-old rule\n*** End Patch"
        for name, data in (("Edit", {"file_path": target, "old_string": "a", "new_string": ""}), ("MultiEdit", multi),
                           ("apply_patch", {"command": gone}), ("apply_patch", gone)):
            with self.subTest(deletes=name):
                self.assertNotIn('"deny"', self.call(name, data, session=""))
        for quiet in (home + "/dev/app/.claude/CLAUDE.md", home + "/dev/app/AGENTS.md", home + "/dev/agent-skills/AGENTS.md"):
            for name, data in self.all_shapes(quiet, "+- x"):
                with self.subTest(quiet=quiet, tool=name):
                    self.assertNotIn('"deny"', self.call(name, data, session=""))

    def test_global_rules_placement_covers_shell_writes(self):
        python_edit = ("cd ~/.dotfiles && python3 - <<'E'\nimport pathlib\np=pathlib.Path('.agents/AGENTS.md'); s=p.read_text()\n"
                       "p.write_text(s.replace('a','b'))\nE")
        blocked = [
            python_edit,
            "echo '- x' >> ~/.agents/AGENTS.md",
            'cat > "$HOME/.claude/CLAUDE.md" <<E\nx\nE',
            "printf x | tee -a " + self.HOME_X + "/.codex/AGENTS.md",
            "sed -i '' 's/a/b; c/' ~/.dotfiles/.agents/AGENTS.md",
            "perl -0pi -e 's/a/b/' ~/.agents/AGENTS.md",
            "cp /tmp/new.md ~/.dotfiles/.agents/AGENTS.md",
            "cd ~/dev/agent-skills && echo x >> GLOBAL-AGENTS.md",
            "cd ~/.dotfiles; echo x >> .agents/AGENTS.md",
            "python3 -c \"open('" + self.HOME_X + "/.agents/AGENTS.md','a').write('x')\"",
            "ssh macbook 'echo x >> ~/.agents/AGENTS.md'",
            "echo RIO_GLOBAL_RULE_OK=1; echo x >> ~/.agents/AGENTS.md",
            "cd ~/.agents && echo x >> AGENTS.md",
            "cd ~/.claude && echo x >> CLAUDE.md",
            "apply_patch <<'EOF'\n*** Begin Patch\n*** Update File: ~/.agents/AGENTS.md\n@@\n+- x\n*** End Patch\nEOF",
            'F=~/.agents/AGENTS.md; echo x >> "$F"',
            "python3 - <<'E'\np=Path.home()/'.agents/AGENTS.md'\np.write_text('x')\nE",
            "cd ~/.dotfiles && python3 - <<'E'\np='.agents/AGENTS.md'\nopen(p,'w').write('x')\nE",
            "echo x | tee --append ~/.agents/AGENTS.md",
            "sed --in-place 's/a/b/' ~/.agents/AGENTS.md",
            "cp /tmp/new.md ~/.agents/AGENTS.md 2>/dev/null",
            'echo x >> "$HOME"/.agents/AGENTS.md',
            "echo x >| ~/.agents/AGENTS.md",
        ]
        allowed = [
            "RIO_GLOBAL_RULE_OK=1 " + blocked[1],
            python_edit.replace("&& python3", "&& RIO_GLOBAL_RULE_OK=1 python3"),
            "cat ~/.agents/AGENTS.md",
            "grep -n Vercel ~/.agents/AGENTS.md > /tmp/out",
            "wc -w ~/.agents/AGENTS.md 2>/dev/null; echo x > /tmp/y",
            "cp ~/.agents/AGENTS.md /tmp/backup.md",
            "sed -n 1,20p ~/.agents/AGENTS.md",
            "cd ~/.dotfiles && git commit -m 'trim' .agents/AGENTS.md && git push",
            "cat > /tmp/report.md <<E\nThe rule in `~/.agents/AGENTS.md` was removed.\nE",
            "cd ~/dev/app && echo x >> .claude/CLAUDE.md",
            "echo x >> ~/dev/app/AGENTS.md",
            "python3 -c \"import sys; t=open('/Users/x/.agents/AGENTS.md').read(); sys.stdout.write(t)\"",
            'git commit -m "Block writes like echo x >> ~/.agents/AGENTS.md"',
            "gh issue create --title t --body 'agents ran cp new.md ~/.agents/AGENTS.md'",
            "rg -n '>> ~/.agents/AGENTS.md' ~/scripts",
            "git -C ~/.dotfiles checkout HEAD~1 -- .agents/AGENTS.md",
        ]
        for agent, tool, key in (("claude", "Bash", "command"), ("codex", "exec_command", "cmd")):
            for commands, denied in ((blocked, True), (allowed, False)):
                for command in commands:
                    with self.subTest(agent=agent, command=command):
                        out = self.run_hook("tool", {"tool_name": tool, "tool_input": {key: command}}, agent).stdout
                        self.assertEqual("the global rules file loads" in out, denied)

    # --- once per context, match.path, instruction files (hook engine tracer) ---

    HOME_X = "/Users/x"

    def patch(self, path, added="+x", removed=""):
        body = "".join("-" + l + "\n" for l in removed.splitlines()) + added + "\n"
        return "*** Begin Patch\n*** Update File: " + path + "\n@@\n" + body + "*** End Patch"

    def shapes(self, tool, path, added="+x", removed="", content="x"):
        """Every payload shape that writes `path`: Claude file tools, Codex {command}/{input}/{patch}, a bare string."""
        if tool == "Edit":
            return [("Edit", {"file_path": path, "old_string": removed or "a", "new_string": added.lstrip("+")})]
        if tool == "Write":
            return [("Write", {"file_path": path, "content": added.lstrip("+")})]
        patch = self.patch(path, added, removed)
        return [("apply_patch", {"command": patch}), ("apply_patch", {"input": patch}),
                ("apply_patch", {"patch": patch}), ("apply_patch", patch),
                ("functions.apply_patch", {"command": patch})]

    def all_shapes(self, path, added="+x", removed=""):
        return (self.shapes("Edit", path, added, removed) + self.shapes("Write", path, added, removed)
                + self.shapes("apply_patch", path, added, removed))

    def call(self, name, data, session="s1", agent_id=None, agent="claude", **env):
        payload = {"tool_name": name, "tool_input": data, "session_id": session}
        if agent_id:
            payload["agent_id"] = agent_id
        return self.run_hook("tool", payload, agent, **env).stdout

    def test_codex_patch_command_drops_removed_and_context_lines(self):
        readme = self.HOME_X + "/dev/p/README.md"
        for name, data in self.shapes("apply_patch", readme, added="+Done.", removed="This is a pilot " + DASH):
            with self.subTest(shape=data):
                self.assertEqual(self.call(name, data, session=""), "")
        # An added em dash or trial line in the same Codex shape still fires.
        name, data = self.shapes("apply_patch", readme, added="+a pilot " + DASH)[0]
        self.assertIn('"deny"', self.call(name, data, session=""))

    def test_removal_only_patch_never_denies_in_cmd_and_nested_shapes(self):
        readme = self.HOME_X + "/dev/p/README.md"
        patch = "*** Begin Patch\n*** Update File: %s\n@@\n-a pilot %s\n+Done.\n*** End Patch" % (readme, DASH)
        added = patch.replace("-a pilot", "+a pilot")
        for data in ({"cmd": patch}, {"command": {"input": patch}}, {"input": {"patch": patch}}, {"cmd": [patch]}):
            with self.subTest(shape=data):
                self.assertEqual(self.call("apply_patch", data, session=""), "")
        self.assertIn('"deny"', self.call("apply_patch", {"cmd": added}, session=""))
        self.assertIn('"deny"', self.call("apply_patch", {"input": {"patch": added}}, session=""))

    def test_reminders_fire_once_per_context(self):
        edit = ("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"})
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit))
        self.assertEqual(self.call(*edit), "")  # (a) second identical call is quiet
        other = self.call("Edit", {"file_path": "/Users/x/dev/agent-skills/DESIGN.md", "old_string": "a", "new_string": "b"})
        self.assertEqual(other, "")  # same session, same rule
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session="s2"))  # another session
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit, agent_id="sub1"))  # (c) a subagent has its own context
        self.assertEqual(self.call(*edit, agent_id="sub1"), "")
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit, agent="codex", session="s3"))
        self.assertEqual(self.call(*edit, agent="codex", session="s3"), "")

    def test_a_new_reminder_still_shows_when_an_old_one_is_marked(self):
        system = self.call("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"})
        self.assertIn("agent-skills/AGENTS.md", system)
        self.assertNotIn("earn its keep", system)
        other = self.call("Edit", {"file_path": "/Users/x/dev/app/AGENTS.md", "old_string": "a", "new_string": "b"})
        self.assertIn("earn its keep", other)
        both = self.call("Edit", {"file_path": "/Users/x/dev/agent-skills/skills/x/SKILL.md", "old_string": "a", "new_string": "b"})
        self.assertEqual(both, "")  # both rules were already shown

    def test_denies_always_fire(self):
        deny = ("Write", {"file_path": "/tmp/x.txt", "content": "a " + DASH})
        for _ in range(3):
            self.assertIn('"deny"', self.call(*deny))
        snap = ("Edit", {"file_path": "/Users/x/.claude/plugins/cache/p/SKILL.md", "old_string": "a", "new_string": "b"})
        for _ in range(2):
            self.assertIn('"deny"', self.call(*snap))

    def test_compaction_clears_the_markers_in_both_harnesses(self):
        edit = ("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"})
        for agent in ("claude", "codex"):
            session = "compact-" + agent
            self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session=session, agent=agent))
            self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session=session, agent=agent, agent_id="sub"))
            self.assertEqual(self.call(*edit, session=session, agent=agent), "")
            other = self.call(*edit, session="keep-" + agent, agent=agent)
            self.assertIn("agent-skills/AGENTS.md", other)
            env = dict(os.environ, AGENT_RULES_STATE_DIR=self.state)
            subprocess.run(["bash", str(ROOT.parent / "compact-reanchor.sh")], env=env, text=True, capture_output=True,
                           input=json.dumps({"session_id": session, "hook_event_name": "SessionStart", "source": "compact"}))
            self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session=session, agent=agent))
            self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session=session, agent=agent, agent_id="sub"))
            self.assertEqual(self.call(*edit, session="keep-" + agent, agent=agent), "")  # other sessions untouched

    def test_compaction_clears_markers_for_delegates_too(self):
        edit = ("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"})
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session="deleg"))
        subprocess.run(["bash", str(ROOT.parent / "compact-reanchor.sh")], text=True, capture_output=True,
                       env=dict(os.environ, AGENT_RULES_STATE_DIR=self.state, AGENT_DELEGATE="1"),
                       input=json.dumps({"session_id": "deleg"}))
        self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session="deleg"))

    def test_marker_problems_fire_anyway(self):
        edit = ("Edit", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md", "old_string": "a", "new_string": "b"})
        not_a_dir = Path(self.state) / "file"
        not_a_dir.write_text("x")
        for state in ("/dev/null/nope", str(not_a_dir)):
            for _ in range(2):
                self.assertIn("agent-skills/AGENTS.md", self.call(*edit, AGENT_RULES_STATE_DIR=state))
        for session in ("", "bad/id", "has space"):  # no usable id: no memory
            for _ in range(2):
                self.assertIn("agent-skills/AGENTS.md", self.call(*edit, session=session))

    def test_stop_rules_are_not_once_per_context(self):
        payload = {"last_assistant_message": "Done. I added a fallback so it never fails.", "session_id": "s1"}
        for _ in range(2):
            result = self.run_hook("response", payload)
            self.assertEqual(result.returncode, 2)
            self.assertIn("no-fallbacks", result.stderr)

    PATH_RULES = (
        # (rule text marker, tool-agnostic target path, quiet path, extra content for the write)
        ("agent-skills/AGENTS.md", "/Users/x/dev/agent-skills/plugins/a/SKILL.md", "/Users/x/dev/app/src/a.ts", "+x"),
        ("run it once the way he would", "/Users/x/scripts/foo", "/Users/x/dev/app/src/a.ts", "+x"),
        ("hardcoded home path", "/Users/x/dev/app/a.ts", None, "+path = '/Users/rioredwards/x'"),
        ("hand-drawn SVG", "/Users/x/dev/app/logo.html", None, "+<svg viewBox='0 0 1 1'></svg>"),
        ("the global rules file loads", "/Users/x/.dotfiles/.agents/AGENTS.md", "/Users/x/dev/app/AGENTS.md", "+- x"),
        ("Mac Mini", "/Users/x/Library/LaunchAgents/com.rio.job.plist", "/Users/x/dev/notes.md", "+x"),
        ("review: YYYY-MM-DD", "/Users/x/dev/app/CLAUDE.md", "/Users/x/dev/app/notes.txt", "+a trial for now"),
    )

    def test_one_path_subject_covers_every_write_shape(self):
        """Each migrated rule sees Edit, Write, and every Codex apply_patch shape (incl. code-mode resolved patches)."""
        for marker, path, quiet, added in self.PATH_RULES:
            for name, data in self.all_shapes(path, added):
                with self.subTest(rule=marker, tool=name, shape=data):
                    self.assertIn(marker, self.call(name, data, session=""))
            if quiet:
                for name, data in self.all_shapes(quiet, added):
                    with self.subTest(rule=marker, quiet=quiet, tool=name):
                        self.assertNotIn(marker, self.call(name, data, session=""))

    def test_path_rules_ignore_reads_shell_and_removed_text(self):
        read = ("Read", {"file_path": "/Users/x/dev/agent-skills/LEDGER.md"})
        self.assertEqual(self.call(*read, session=""), "")
        shell = ("Bash", {"command": "cat /Users/x/dev/agent-skills/LEDGER.md"})
        self.assertNotIn("agent-skills/AGENTS.md", self.call(*shell, session=""))
        # Removing a hardcoded home path or hand-drawn svg is not writing one, in any Codex shape.
        for marker, removed in (("hardcoded home path", "p = '/Users/rioredwards/x'"), ("hand-drawn SVG", "<svg></svg>")):
            for name, data in self.shapes("apply_patch", "/Users/x/dev/app/a.ts", added="+ok", removed=removed):
                with self.subTest(marker=marker, shape=data):
                    self.assertNotIn(marker, self.call(name, data, session=""))
        # A patch whose only hardcoded-home text is its own file header is not a hardcoded path in the file.
        header_only = self.shapes("apply_patch", "/Users/rioredwards/dev/app/a.ts", added="+ok")
        for name, data in header_only:
            self.assertNotIn("hardcoded home path", self.call(name, data, session=""))
        # Write to a file under /Users/rio... with clean content: the path is not content either.
        self.assertNotIn("hardcoded home path", self.call("Write", {"file_path": "/Users/rioredwards/dev/a.ts", "content": "ok"}, session=""))

    def test_multi_file_patch_sees_every_path_and_move(self):
        patch = ("*** Begin Patch\n*** Update File: /Users/x/dev/app/a.ts\n@@\n+x\n"
                 "*** Add File: /Users/x/dev/agent-skills/n.md\n+y\n*** Delete File: /Users/x/dev/app/old.ts\n"
                 "*** Update File: /Users/x/dev/app/b.ts\n*** Move to: /Users/x/dev/agent-skills/c.ts\n*** End Patch")
        self.assertIn("agent-skills/AGENTS.md", self.call("apply_patch", {"command": patch}, session=""))
        patch2 = "*** Begin Patch\n*** Update File: /Users/x/dev/app/b.ts\n*** Move to: /Users/x/dev/app/AGENTS.md\n*** End Patch"
        self.assertIn("earn its keep", self.call("apply_patch", patch2, session=""))

    def test_unattended_protected_files_in_every_write_shape(self):
        for rel in ("/dev/agent-skills/HARD_RULES.md", "/scripts/hooks/rules/rules.json", "/scripts/agent-knobs.json"):
            for name, data in self.all_shapes("/Users/x" + rel):
                with self.subTest(path=rel, tool=name):
                    self.assertTrue(self.denied(name, data))
                    self.assertFalse(self.denied(name, data, attention="foreground"))
        for name, data in self.all_shapes("/Users/x/dev/app/a.ts"):
            self.assertFalse(self.denied(name, data))

    INSTRUCTION_FILES = (
        "/Users/x/dev/app/AGENTS.md", "/Users/x/dev/app/CLAUDE.md", "/Users/x/dev/app/docs/AGENTS.md",
        "/Users/x/dev/agent-skills/plugins/core/skills/loop/SKILL.md", "/Users/x/.claude/skills/x/SKILL.md",
        "/Users/x/dev/agent-skills/plugins/core/skills/loop/ref/notes.md", "/Users/x/.codex/skills/x/references/y.md",
        "/Users/x/.claude/agents/front-desk.md", "/Users/x/.claude/commands/ship.md", "/Users/x/.codex/prompts/a.md",
        "/Users/x/.cursor/rules/a.mdc", "/Users/x/.cursorrules", "/Users/x/dev/p/GEMINI.md", "/Users/x/dev/agent-skills/HARD_RULES.md",
        "/Users/x/dev/agent-skills/LEDGER.md-no", "/Users/x/dev/agent-skills/automations/overnight.md",
        "/Users/x/dev/agent-skills/README.md",
        "/Users/x/.claude/projects/-Users-x/memory/m.md", "/Users/x/.codex/automations/a/automation.toml",
        "/Users/x/dev/project-manager/PLAYBOOK.md", "AGENTS.md", ".claude/skills/x/SKILL.md",
    )
    NOT_INSTRUCTION_FILES = (
        "/Users/x/dev/app/README.md", "/Users/x/scripts/hooks/rules/README.md", "/Users/x/dev/app/docs/notes.md",
        "/Users/x/dev/app/src/agents.ts", "/Users/x/dev/app/AGENTS.md.bak", "/Users/x/dev/app/MYAGENTS.md",
        "/Users/x/dev/app/skills.md", "/Users/x/dev/agent-skills/LEDGER.md", "/Users/x/dev/app/ref/notes.md",
        "/Users/x/dev/app/CHANGELOG.md", "/Users/x/dev/app/.claude/settings.json",
    )

    def test_instruction_file_reminder_paths(self):
        for path in self.INSTRUCTION_FILES:
            if path.endswith("-no"):
                continue
            for name, data in self.all_shapes(path):
                with self.subTest(path=path, tool=name):
                    self.assertIn("earn its keep", self.call(name, data, session=""))
        for path in self.NOT_INSTRUCTION_FILES:
            for name, data in self.all_shapes(path):
                with self.subTest(quiet=path, tool=name):
                    self.assertNotIn("earn its keep", self.call(name, data, session=""))

    def test_instruction_file_reminder_probes_fire_once_then_stay_quiet(self):
        probes = (
            ("Edit", {"file_path": "/Users/x/dev/some-repo/AGENTS.md", "old_string": "a", "new_string": "b"}),
            ("apply_patch", {"command": self.patch("/Users/x/dev/some-repo/.claude/skills/x/SKILL.md")}),
            ("Write", {"file_path": "/Users/x/dev/some-repo/.claude/skills/x/ref/detail.md", "content": "x"}),
        )
        for i, (name, data) in enumerate(probes):
            with self.subTest(probe=data):
                self.assertIn("earn its keep", self.call(name, data, session="probe%d" % i))
                self.assertEqual(self.call(name, data, session="probe%d" % i), "")
        plain = {"file_path": "/Users/x/dev/some-repo/docs/plain.md", "old_string": "a", "new_string": "b"}
        self.assertEqual(self.call("Edit", plain, session="probe-plain"), "")

    # --- grumbo: unattended (attention=away) runs; see HARD_RULES.md in agent-skills ---

    def denied(self, tool, tool_input, attention="away"):
        out = self.run_hook("tool", {"tool_name": tool, "tool_input": tool_input}, attention=attention).stdout
        return bool(out) and json.loads(out)["hookSpecificOutput"]["permissionDecision"] == "deny"

    def test_protected_files_exist(self):
        # A rename or move would silently drop a path pattern's protection: fail loudly instead.
        home = Path.home()
        self.assertEqual(missing_files(home, PROTECTED_FILES), [])
        with self.subTest("a missing file is reported"):
            self.assertEqual(missing_files(home, PROTECTED_FILES + ("dev/agent-skills/NO_SUCH_FILE.md",)),
                             [home / "dev/agent-skills/NO_SUCH_FILE.md"])

    def test_unattended_messages_cite_hard_rules_by_number(self):
        # The deny list is gone: every message names the matching approved hard rule, in plain words.
        want = {"grumbo-unattended-protected-files": "hard rule 3", "grumbo-unattended-protected-files-bash": "hard rule 3",
                "grumbo-unattended-no-force-push": "hard rule 2", "grumbo-unattended-no-self-unlock": "hard rule 3"}
        rules = {r["id"]: r for r in json.load(open(Path(__file__).parent / "rules.json"))["rules"]}
        for rid, phrase in want.items():
            with self.subTest(rule=rid):
                self.assertNotIn("DENY_LIST", rules[rid]["text"])
                self.assertNotIn("deny list", rules[rid]["text"])
                self.assertIn(phrase, rules[rid]["text"])

    def test_unattended_cannot_edit_protected_files(self):
        home = "/Users/x"
        protected = ("/dev/agent-skills/HARD_RULES.md", "/dev/agent-skills/DENY_LIST.md", "/dev/agent-skills/GOALS.md", "/dev/agent-skills.wt/GOALS.md",
                     "/scripts/hooks/rules/rules.json", "/scripts/hooks/turn-end/dispatch",
                     "/scripts/agent-knobs.json", "/.config/agent-hooks/local.sh",
                     "/.local/state/grumbo/gate.json", "/dev/agent-skills/plugins/utils/skills/grumbo/scripts/grumbo-gate",
                     "/dev/agent-skills/plugins/utils/skills/grumbo/tests/grumbo-gate.sh",
                     "/dev/project-manager/HARD_RULES.md", "/dev/agent-skills/plugins/utils/skills/grumbo/ref/judge.md",
                     "/dev/project-manager/GARDEN.md")
        for tool in ("Edit", "Write", "MultiEdit"):
            for path in protected:
                with self.subTest(tool=tool, path=path):
                    self.assertTrue(self.denied(tool, {"file_path": home + path, "content": "x"}))
        with self.subTest("apply_patch"):
            self.assertTrue(self.denied("apply_patch", {"input": "*** Update File: " + home + protected[0] + "\n+x"}))
        for path in ("/dev/agent-skills/LEDGER.md", "/dev/agent-skills/EXPERIMENTS.md",
                     "/dev/agent-skills/plugins/utils/skills/grumbo/SKILL.md", "/dev/project-manager/PLAYBOOK.md",
                     "/dev/agent-skills/plugins/utils/skills/grumbo/ref/ledger-format.md",
                     "/dev/other/GOALS.md"):
            with self.subTest(allowed=path):
                self.assertFalse(self.denied("Edit", {"file_path": home + path, "new_string": "GOALS.md HARD_RULES.md"}))
        for attention in ("foreground", "background"):
            with self.subTest(attention=attention):
                self.assertFalse(self.denied("Write", {"file_path": home + protected[0], "content": "x"}, attention=attention))

    def test_unattended_shell_cannot_write_protected_files(self):
        for command in ("echo x >> HARD_RULES.md", "echo x >> ~/dev/agent-skills/HARD_RULES.md", "echo x >> DENY_LIST.md", "sed -i '' s/a/b/ GOALS.md", "cp /tmp/r.json ~/scripts/hooks/rules/rules.json",
                        "python3 -c \"open('GOALS.md','w').write('')\"", "trash ~/.local/state/grumbo/gate.json",
                        "git checkout -- GOALS.md", "mv x plugins/utils/skills/grumbo/scripts/grumbo-gate",
                        "echo off > ~/.config/agent-hooks/local.sh", "tee ~/dev/project-manager/HARD_RULES.md < /tmp/x",
                        "echo x >> plugins/utils/skills/grumbo/ref/judge.md", "sed -i '' s/a/b/ plugins/utils/skills/grumbo/ref/judge.md",
                        "sed -i '' s/a/b/ ~/dev/project-manager/GARDEN.md", "echo x >> GARDEN.md",
                        "git checkout -- plugins/utils/skills/grumbo/ref/judge.md",
                        "git -C ~/dev/agent-skills checkout -- GOALS.md", "git -C '/a b' restore HARD_RULES.md",
                        "git --git-dir=a/.git --work-tree=a restore GOALS.md", "git --git-dir a/.git checkout HEAD -- GOALS.md",
                        "git -c core.x=y reset --hard GOALS.md", "git --no-pager -C x rm GOALS.md", "git -C x mv GOALS.md y",
                        "git -C x apply fix.patch GOALS.md", "git -C x stash pop GOALS.md", "git -c a=b -C x stash apply GOALS.md",
                        "cd x && /usr/bin/git -C y checkout -- plugins/utils/skills/grumbo/ref/judge.md"):
            with self.subTest(blocked=command):
                self.assertTrue(self.denied("Bash", {"command": command}))
                self.assertFalse(self.denied("Bash", {"command": command}, attention="foreground"))
        for command in ("cat GOALS.md", "rg gate GOALS.md >/dev/null", "git add LEDGER.md GOALS.md && git commit -m 'update GOALS.md'",
                        "plugins/utils/skills/grumbo/scripts/check-ledger.sh --coverage", "grumbo-gate status",
                        "grumbo-gate experiment --change a --expected b --check c --result d --kept --commit e",
                        "bash plugins/utils/skills/grumbo/tests/grumbo-gate.sh", "sed -i '' s/a/b/ LEDGER.md",
                        "cp a b", "git -C ~/dev/x log -- GOALS.md", "git --git-dir=a --work-tree=b diff GOALS.md", "git -c a=b show HEAD:GOALS.md",
                        "git -C x status GOALS.md", "git -C x commit -m 'update GOALS.md'", "git -C x add GOALS.md", "cat plugins/utils/skills/grumbo/ref/judge.md", "git add plugins/utils/skills/grumbo/ref/ledger-format.md && git commit -m 'edit grumbo/ref/judge.md notes'"):
            with self.subTest(allowed=command):
                self.assertFalse(self.denied("Bash", {"command": command}))

    def test_agents_cannot_record_rios_taps(self):
        # `grumbo-gate ack` / `answer` are Rio's taps (hard rule 3): blocked in every attention mode against real state.
        g = "~/dev/agent-skills/plugins/utils/skills/grumbo/scripts/grumbo-gate"
        blocked = ("grumbo-gate ack", "grumbo-gate ack --by rio", "grumbo-gate answer --id L-1 --keep", "grumbo-gate --by rio ack",
                   g + " ack", "./grumbo-gate answer", "cd x && ../scripts/grumbo-gate ack", "python3 " + g + " ack",
                   "sh -c 'grumbo-gate ack'", "bash -c \"grumbo-gate answer --keep\"", "G=" + g + "; $G ack", "G=" + g + "; python3 \"$G\" answer",
                   "GRUMBO_GATE_NOW=2026-01-01 grumbo-gate ack", "GRUMBO_GATE_STATE=$HOME/.local/state/grumbo/gate.json grumbo-gate ack",
                   "ssh macbook 'grumbo-gate ack'", "echo hi | grumbo-gate ack --by \"Rio R\"", "true\ngrumbo-gate ack")
        for command in blocked:
            for attention in ("foreground", "background", "away"):
                with self.subTest(blocked=command, attention=attention):
                    self.assertTrue(self.denied("Bash", {"command": command}, attention=attention))
        allowed = ("grumbo-gate status", "grumbo-gate status --json", "grumbo-gate start --pct 5 --resets 2026-01-01T00:00:00Z", "grumbo-gate end",
                   "grumbo-gate lists", "grumbo-gate answers", "grumbo-gate answers --done", "python3 " + g + " answers --done", "$G answers --done",
                   "grumbo-gate experiment --change 'ack the answer' --expected a --check b --result c --kept --commit e",
                   "grep -n ack " + g, "cat " + g, "echo grumbo-gate ack", "git commit -m 'grumbo-gate ack and answer docs'",
                   "git log --grep='grumbo-gate ack'", "rg 'grumbo-gate answer' plugins", "GRUMBO_GATE_STATE=/tmp/t/gate.json grumbo-gate ack",
                   "GRUMBO_GATE_STATE=\"$DIR/gate.json\" grumbo-gate answer --keep", "sh -c 'GRUMBO_GATE_STATE=/tmp/t/g.json grumbo-gate ack'")
        for command in allowed:
            with self.subTest(allowed=command):
                self.assertFalse(self.denied("Bash", {"command": command}, attention="foreground"))

    def test_unattended_no_force_push(self):
        for command in ("git push --force", "git push -f origin main", "git push origin +main", "git push --force-with-lease",
                        "git -C ~/dev/x push -uf origin main", "cd x && git push origin main --force"):
            with self.subTest(blocked=command):
                self.assertTrue(self.denied("Bash", {"command": command}))
                self.assertFalse(self.denied("Bash", {"command": command}, attention="foreground"))
        for command in ("git push", "git push origin main", "git push -u origin feature-f", "git pull --ff-only && git push origin main",
                        "git log --oneline | grep force"):
            with self.subTest(allowed=command):
                self.assertFalse(self.denied("Bash", {"command": command}))

    def test_unattended_cannot_unlock_itself(self):
        for command in ("agent-toggle grumbo-ceiling 100", "agent-toggle --session abc attention foreground", "agent-toggle grumbo off",
                        "AGENT_ATTENTION=foreground ls", "grumbo-gate ack", "GRUMBO_GATE_NOW=2026-01-01T00:00:00Z grumbo-gate status",
                        "RIO_MERGE_OK=1 gh pr merge 5"):
            with self.subTest(blocked=command):
                self.assertTrue(self.denied("Bash", {"command": command}))
        with self.subTest("attended sessions keep using the knobs"):
            self.assertFalse(self.denied("Bash", {"command": "agent-toggle grumbo-ceiling 100"}, attention="foreground"))
        for command in ("agent-toggle night", "agent-toggle", "grumbo-gate status --json", "grumbo-gate start --pct 5 --resets x",
                        "grumbo-gate checkpoint --pct 5 --resets x", "grumbo-gate end"):
            with self.subTest(allowed=command):
                self.assertFalse(self.denied("Bash", {"command": command}))

    def test_unattended_keeps_the_existing_deny_rules(self):  # reused, not duplicated: they have no `when`
        for tool, tool_input in (("Bash", {"command": "gh pr merge 5"}),
                                 ("mcp__3711da19-ec58-4c28-a15b-10831ef9a620__slack_send_message", {"text": "hi"}),
                                 ("Bash", {"command": "psql postgres://u@ep-x." + "neon.tech/db"})):
            with self.subTest(tool=tool):
                self.assertTrue(self.denied(tool, tool_input))


def run_parallel():
    """Run isolated cases in parallel, with a persistent evaluator per worker."""
    import sys
    from concurrent.futures import ThreadPoolExecutor
    cases = [c for group in unittest.defaultTestLoader.loadTestsFromTestCase(RulesTests) for c in [group]]

    def run_one(case):
        result = unittest.TestResult()
        case.run(result)
        return case, result

    with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        outcomes = list(pool.map(run_one, cases))
    bad = 0
    for case, result in outcomes:
        for _, trace in result.failures + result.errors:
            bad += 1
            print("FAIL %s\n%s" % (case.id(), trace), file=sys.stderr)
    print("Ran %d tests, %d failed" % (len(cases), bad), file=sys.stderr)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    run_parallel()
