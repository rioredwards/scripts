# Agent rules: pilot

Prose in `AGENTS.md` is advisory; a hook is not. This turns "write another guard
script" into "add a JSON entry".

Add a rule → edit `rules.json` → run `./validate.sh`. No restart needed for
`tool` rules; Claude re-reads the file every call.

## Schema

Every field. There is nothing else.

| Field | Values | Notes |
|---|---|---|
| `id` | string | Unique. Shown to the agent when a `response` rule fires. |
| `on` | `tool` \| `response` | When it is checked. |
| `match.tool` | regex | `on: tool` only. Matches the tool name (`Bash`, `Edit`, …). |
| `match.input` | regex | `on: tool` only. Matches `tool_input.command`, else the whole input as JSON. |
| `match.path` | regex | `on: tool` only. Matches each file path a write touches (Edit/Write/MultiEdit/NotebookEdit `file_path`/`notebook_path`; apply_patch `*** Add/Update/Delete File:` and `*** Move to:` headers). For a relative path with an absolute payload `cwd`, also matches its absolute spelling, resolved without consulting the filesystem. Reads and shell commands have no path. |
| `match.content` | regex | Tool only. Whole input, excluding Edit/MultiEdit old_string and patch removal/context lines. |
| `match.text` | regex | `on: response` only. Matches the final reply. |
| `pr_body` | `over_cap`, `unreadable`, `missing_table` | Tool only. Checks the inspected body when available. Uses the rule's regex match if the command cannot be projected. |
| `scope` | `all` | Optional, response-only. Also enforce on retries and delegates. |
| `unless` | regex | Optional escape hatch. Matches the same subject → rule skipped. |
| `when` | `{knob, in}` | Optional. Rule applies only while session knob `knob` (`agent-knobs.json`) is one of `in`. |
| `do` | `remind` \| `deny` | `deny` is `on: tool` only. |
| `text` | string | What the agent is told. State the rule **and** what to do instead. |

Omitted `match` keys match anything; all present keys must match (AND).

- **`remind`** on a tool → runs anyway, nudge lands in the agent's context. Rio is
  never prompted.
- **`deny`** on a tool → blocked, agent sees `text` as the reason.
- **`remind`** on a response → the reply is bounced and rewritten. One retry only, unless `scope: all`.

Regexes are Oniguruma (jq): `(?i)` for case-insensitive, `[[:space:]]` classes work.

## Pull request bodies

Use `writing:pr-description` for the writing rules. The interpreter in
`pr-body.py` reads literal shell arguments and existing `--body-file` paths on
standalone `gh pr create/edit` calls. Structured GitHub and T3 create/update
tool events use `tool_input.body` when the harness emits them. Title-only edits
pass through. Standalone `gh api` writes to the pulls endpoint also inspect
literal body fields and existing JSON input files. Compound and otherwise
unrecognized shell calls retain the existing regex checks.
The hook never runs the submitted command or reads stdin as PR body text.

## Wiring

`run.sh <tool|response>`, hook payload on stdin.

| Rule kind | Claude event | Registered |
|---|---|---|
| `tool` | `PreToolUse`, matcher `*` | Claude settings and Codex hooks.json (`run.sh tool codex`) |
| `response` | `Stop` | Claude settings and Codex hooks.json |
| `response`, scope all | `SubagentStop` | Claude settings |

A bounced reply re-fires the whole `Stop` chain, so a hook with real side
effects must skip the pass that is about to be rewritten, otherwise one
`fallback` costs Rio two phone texts. `hooks/lib/reply-cap-lib.sh` owns that
predicate: `reply_will_be_rewritten` is true for a reply over the length cap
**or** one tripping a `response` rule. Side-effect hooks call it, not
`reply_will_bounce`. The rules half delegates to `run.sh response` and checks
for exit 2, so there is no copy of the matching logic to drift.

⚠️ Never register the `response` hook `async`, an async `Stop` hook cannot
block a stop, so it would match rules and let the reply through anyway.

## Design notes

- **Fails open, loudly.** A broken rule or rules file must never wedge every tool call on the
  machine, so the call goes through. The session gets a `GUARD RULES ARE OFF` warning once per
  context (Rio sees it, the agent is told to pass it on), `hooklog` records it, and Rio's PM inbox
  gets one line a day per Mac. On Claude, a check that times out or crashes blocks the call
  (`onFailure: "block"`), except for Read, Edit and Write, so the checker can be repaired.
  One broken pattern stops the whole check, so run `validate.sh` before saving a rule.
- **No Node.** A `PreToolUse` hook runs on every tool call; a Node cold start is
  ~50ms of that, every time. `sh` + `jq` is ~5ms. The typed-schema benefit Rio
  wanted from zod is delivered by `validate.sh` + this table instead.
- **Replaced:** `rm-guard.sh` (now in `archive/`).
- **Once per context.** A `remind` on a tool fires once per session, per agent
  (main or subagent id), per rule, then stays quiet. Markers are files at
  `$AGENT_RULES_STATE_DIR` (default `/tmp`)`/agent-rules-<session>-<agent|main>/<rule-id>`.
  `compact-reanchor.sh` clears the session's markers on compaction (Claude and Codex),
  so reminders return. `deny` always fires. A missing or odd session id, or a marker
  write failure, means the rule fires every time. Parallel calls may both fire.
  The standalone task-start advisory uses the same main-agent directory and
  compaction reset, with `task-start-note` reserved for its marker.
- **Not replaced:** `issue-skill-guard.sh` and `loop-reminder.sh` have their own
  gating logic.

## Em dashes

File writes only (Rio, 2026-09-10: replies and other tool text are fine).
`no-em-dash-files` denies literal U+2014 in Write/Edit/MultiEdit/NotebookEdit and
apply_patch input. Edit `old_string` and patch removal/context lines are excluded so
existing characters can be removed. `no-em-dash-shell-writes` denies it in shell
commands that write a file (`cat`/`echo`/`printf` redirect, `tee`, `sed -i`,
`perl -i`); `git commit` and `gh pr/issue/api/release` are exempt.

Coverage is hook-visible text, not tool results, streamed commentary, or text
constructed by executed code. These rules do not scan or rewrite existing files.

Claude subagent registration follows [the hook reference](https://code.claude.com/docs/en/hooks#subagentstop). New registrations require a fresh Claude session.

## Global rules file

`global-rules-placement` denies any edit-tool call that adds text to the global `AGENTS.md` (all its
installed paths and the `GLOBAL-AGENTS.md` link). A deletion passes as an Edit with an empty
`new_string` or a patch with no added lines. When Rio asked for the rule, or the edit only shortens,
corrects or moves out text, write it from the shell with `RIO_GLOBAL_RULE_OK=1 ` before the command;
his words go in the commit message. The prefix is the agent's own claim, not proof.

`../global-rules-changed.sh` covers the shell. After each shell command it compares the file with the
copy this Mac saw last, and shows the agent any new lines unless the command carries the prefix. It
reports after the write and cannot prevent it. It cannot tell which session wrote a line, so the notice
says to leave the file alone if it was not yours. An approved edit on one Mac gives one such notice on
the other. Not seen: a write that replaces an installed link, such as `~/.claude/CLAUDE.md`, with its own file.
Ledger: L-0002.

## Subagent models

`subagent-model-size` reminds, never blocks: a Claude `Agent`, Codex `spawn_agent` or T3 Code
`delegate_task`/`t3_thread_launch`/`create_threads` call that names no model gets Rio's sizing
rule of thumb (the global rule's Tooling line: tiers, effort, never Fable or Astra). Agent types
with a pinned model (investigator, verifier) are exempt; the reviewer has no pin, so its launcher
names the tier. `subagent-model-ruled-out` adds a one-line reminder when a launch names `fable`
or `astra`; advice, nothing is blocked. The
rule's `text` is the one copy: `lib/model-size.sh` reads it for `subagent-skill-note.sh`, which
gives every new subagent the same words. Codex's native `spawn_agent` skips PreToolUse (checked
2026-12-10, codex-cli 0.176), so a Codex launcher has the global rule only; its subagents still
get the words at start. Ledger: L-0123.

## Railway

Agents never change prod. `railway-mcp-read-only` denies every Railway MCP write tool
(set/create/delete/update/connect/generate, redeploy, restart, accept-deploy, railway-agent)
plus `list-variables`, so values never reach a transcript. `railway-cli-read-only` denies the
`railway` CLI subcommands that write, deploy, or expose variables (`up`, `down`, `variables`,
`run`, `shell`, `ssh`, `connect`, `api`, and the rest); `status`, `logs`, `metrics`, `list`,
`deployment list`, `service list`, `domain list`, `docs` stay open. Deny list, not allow
list, so `railway logs && railway up` cannot slip through. Ledger: L-0114.

For a Rio-approved Straightaway Legacy migration export, follow the Legacy
RUNBOOK. Use a verified read-only transaction, keep source credentials inside
the process, and keep one-off export scripts outside the repositories.
The raw CLI and MCP restrictions still apply.

## Slack

Agents draft, Rio sends (Rio, 2026-11-02). No exception and no approval path.
`no-slack-send-mcp` denies every Slack connector tool except reads, the message draft tool,
reactions, canvases, lists and sign-in, so a new Slack tool is blocked unless its name starts with
get, list, read or search. It also denies Codex's security alert test tools, which post to Slack.
`no-slack-send-shell` denies shell, `Monitor` or MCP input naming an `/api/` path for Slack's
message, file or reminder methods on any host, webhooks, its SDK packages, the SDK's `chat` calls,
or a Codex monitor with a Slack destination. A grep, commit message or draft holding one of those
is denied too; a bare method name passes.

These rules run only inside Claude Code and Codex, and read tool input only. They miss desktop
chat, cloud routines, script files run later, URLs built at runtime, text typed into the Slack app
or a browser, a nested agent run with hooks off, and input too large for the runner (about 500 KB,
every rule). The global rule covers agents that load it. No Slack CLI or token exists in this setup (checked 2026-11-02), so
the connector is the real route. Ledger: L-0114.

## Neon and Vercel

Agents must not touch the production database (Oct 2026: a preview build seeded production Neon).
These hooks inspect tool input text, not the authority held by the OS user. They do not
inspect executed script files, resolve runtime-built hosts, isolate browser sessions, or
stop an unrestricted user from changing the hooks. The runner also fails open on missing
dependencies or invalid configuration. Passing hook tests proves matching,
not absence of production access. Revoke production-capable credentials at the provider;
removing a local file alone leaves its other copies valid. Vercel access remains available for normal app operations. A production deployment can run
code with database authority even when its credentials are hidden; these hooks do not
claim to isolate that authority.

Production DB credential protection is tracked in
[keep production DB credentials restricted while allowing Vercel operations](https://github.com/rioredwards/scripts/issues/36).

`neon-direct-connection` denies any shell or MCP call carrying a Neon endpoint host or connection
string (`ep-*.neon.tech`, `postgres://...neon.tech`, `-h`/`PGHOST=`/`host=` with a `.neon.tech`
host); no read exception. `neon-cli-read-only` allows only `neonctl` projects/branches list|get,
`me`, orgs list, operations list, help, version. `neon-api-read-only` keeps `console.neon.tech/api`
GET-only and never fetches `connection_uri` or `reveal_password`; a write Rio approved in chat for
that exact call passes with a `RIO_NEON_WRITE_OK=1 ` prefix, credential paths still blocked.
The three Vercel rules retain their historical `read-only` IDs but now guard credential
retrieval: CLI `pull`, `env pull|get|run`, and API environment/decrypt/connection paths; MCP
environment, secret and connection retrieval tools. Ordinary CLI/API/MCP operations, including
login, build, dev, preview deploys and project changes, are permitted. Existing global approval
rules still apply to production deployment, production configuration, merging, spending and destructive actions.
Production DB command/API access and credential retrieval remain prohibited. On 2026-10-29,
all 18 Neon variables in the existing Vercel console were verified Secret and Production-only,
with no Shared variables linked. This snapshot does not prove every credential location is protected.
Browser access is outside this guard scope; no browser isolation, separate Mac login/VM, or
new-token experiment is required.

CLI checks match an invocation, not a word: the lowercase token must sit at a command position
(start, after `;`, `&&`, `|`, newline, backtick, `$(`/`<(`, a subshell `(` or `{`, `then`/`do`,
a shell's `-c '`, `ssh host`, through npx/pnpm/env/keyfor wrappers) and end at whitespace, `;`,
`&` or the end. So `grep vercel`, `build(vercel):`, `"neon|vercel"` and commit messages pass
while `vercel ls && vercel env pull` denies. Misses: hosts or methods built at runtime, a script
file run later. False denies: heredoc prose that holds a CLI call at a command position (a line
starting with lowercase `vercel`, `vc` or `neon` plus a word, a backticked call, a markdown table
cell), and a shell command that merely mentions an API host with a credential path (`connection_uri`,
`/env`, `decrypt`). Edit such docs with the file tools.
Ledger: L-0114.

## UI tests

Common test launchers require `RIO_UI_TEST_MODE=headless` (inspect the config and
launch helper first), `approved` (explicit consent for this run), or `isolated`
(verified unused target that cannot steal active-desktop focus/input). Visible
launches reject the headless declaration. Have a timeout and independent stop
command ready before visible tests. Another monitor or Space alone is not isolation.

These Claude/Codex gates match direct launches, common SSH/timeout wrappers, and
explicit visible JS launches. They rely on agent verification, not OS enforcement;
indirect scripts and unusual command chains still follow the shared global rule.

## Raw tabs

`no-writing-raw-tabs` denies a Bash command or file write that has a Sheets write verb
(API, gws, gog, gspread) plus a `<Name>-Raw` tab name. Rio pastes those tabs from the
distributor exports. Misses: tab name built without a literal `-Raw`, a script file run
later, MCP sheet tools. Also blocks a call that reads a Raw tab and writes another tab in one script.

## Unattended grumbo runs

Four `grumbo-unattended-*` deny rules apply only while the session knob `attention` is `away`
(the grumbo gate sets it on `grumbo-gate start`). They enforce the gaps in
`HARD_RULES.md` (agent-skills root; hard rules 2, 3 and 4): force-push; edits by file tools or shell to it, the judging rules (`grumbo/ref/judge.md` and project-manager `GARDEN.md`, whose Trials section is the trial rules), `GOALS.md`, this
directory and `hooks/`, the knob files, the gate script and its state, project-manager
`HARD_RULES.md`; and changing the grumbo or attention knobs, `grumbo-gate ack`, `GRUMBO_GATE_*`
overrides or a `RIO_*_OK=` prefix. Merge, Slack and production rules above apply always and are
reused. Shell matching is a write verb plus a protected path in one command; misses: a script file
run later, a heredoc-fed interpreter, paths built at runtime. Rio's own sessions are unaffected.
