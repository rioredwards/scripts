# Rio's Scripts

Small personal command wrappers and automation helpers. App-sized tools live in `~/dev`; this repo keeps script-sized glue plus compatibility shims.

## Common Commands

- `agent-router` - wrapper for `~/dev/agent-router/agent-router`. Examples: `agent-router guide`, `agent-router providers --verbose`, `agent-router delegate "prompt"`.
- `aitt` - compatibility shim for `~/dev/ai-text-transform/aitt`.
- `sc` - text-only proxy for Apple Shortcuts registered in `sc-helpers/`. Run `sc` to list aliases.
- `annotate` - draw arrows, callout labels, boxes, circles and blur redactions on an image. `annotate shot.png --callout 600,400:340,306:"this chip"`. Run `annotate shot.png --grid` first to read coordinates off a labelled overlay, and `--info` for dimensions. Agents use it to point Rio at a spot instead of describing it.
- `cal-add` - create an Apple Calendar event (defaults to "Work Time Tracking"). `cal-add "Title" --start "YYYY-MM-DD HH:MM" --duration 20 [--notes ...]`; `cal-add --list` for calendar names. Needs an unlocked GUI session on the running Mac.
- `cleanshot` - minimal CleanShot X CLI firing `cleanshot://` URL commands. Run `cleanshot` to list aliases; `--dry-run` prints the URL.
- `screenshot-enrich` - Mini-only background OCR and category tags for new CleanShot exports. See [Screenshot enrichment](#screenshot-enrichment).
- `dev-up` - start the current repo's dev server the sanctioned way in one command: finds the start script, runs it through portless as a named pm2 process, waits until it answers, sets `dev-url`, prints the tailnet URL. Agents run this instead of guessing. `dev-up -- <cmd>` for an explicit command. At most 3 dev servers run at once on each Mac; another start stops the one unused longest (no page open, no log output for 30 minutes) and prints the link that died. If all 3 are in use it starts nothing and lists them (exit 3).
- `dev-ls` - what dev servers are running on this Mac, with health, URL and uptime. `dev-ls --json` for tools.
- `dev-lease` - servers `dev-up` started (pm2 processes) expire 12 hours after launch or reuse. `release TOKEN` cleans task-owned servers unless reused; `stop TOKEN` explicitly stops one. `dev-ls kill` requires one owned target. Untracked servers remain untouched. `dev-lease install` installs the Mini-only hourly sweep across both Macs; an offline MacBook is skipped, not woken. Browser activity does not renew leases. Logs: `~/Library/Logs/dev-lease.log`.
- `dev-scan` - what this Mac has to run, as JSON, for tools: `dev-scan apps`, `dev-scan worktrees <dir>`, `dev-scan scripts <dir>`. Start-script detection mirrors `dev-up`. Meant to be run over ssh too: the answers describe the machine it ran on. Worktree rows include HEAD/common Git directory, lock state, and ignored paths alongside graph/working-file counts. These are review facts; ownership, activity, unique ignored content, and fetched refs still need checking.
- `dev-sweep` - remove one repo's finished git worktrees (clean, on GitHub, idle a day, nothing running, only generated ignored files); regular .env files are copied to `$HOME/Backups/<repo>/worktree-env/` first. `dev-sweep <primary-checkout>` is a dry run; `--apply` removes (pushing the branch first when needed, never forced); `git worktree lock` keeps a tree. A repo can opt in per path with `git config --add devsweep.generated <dir>` (extra generated dir) and `devsweep.preserve <file>` (small local config handled like an env file). Facts come from `dev-scan worktrees`.
- `dev-sweep-all` - nightly wrapper: runs `dev-sweep --apply` on every repo under `$DEV_ROOT` (two levels), `$SCRIPTS` and the dotfiles repo that has more than one worktree. Posts a PM inbox status line when a repo still has more than 15 worktrees or a sweep fails; logs to `$HOME/Library/Logs/dev-sweep/` (newest 14). `--dry-run` applies nothing and writes no inbox line. A real run needs the opt-in marker `$HOME/.local/state/dev-sweep/enabled` (Mac Mini only).
- `hooks/turn-end/` - end-of-turn hooks: per-agent adapters feed `dispatch`, which summarizes, speaks, texts, publishes, and indexes each reply.
- `pm` - the one door to the project manager (`~/dev/project-manager`): `pm` talks to it, `pm daily` runs today's routine (`--headless` for no prompts), `pm last` prints the newest journal entry. `pm-daily` is a shim for `pm daily`. The desktop app runs the routine on its own at 06:30 weekdays.
- `pr-for-branch` - PR URL for the current branch from a per-branch TTL cache (empty when none); `--json` for the full object, `--async` to serve the cache and refresh in the background. Shared by the Claude statusline and the system-band mod. `pr-for-branch [--json] [--async] [DIR]`.
- `pr-loc` - markdown LOC breakdown of the current branch's diff by kind (logic/tests/docs/config/generated) and subsystem, for PR bodies. `pr-loc [base]`.
- `smoke-alarm` - nightly report-only checks (02:45, Mini) over every repo under `$DEV_ROOT` (two levels), `~/scripts`, `~/.dotfiles` and `~/tools`: each executable in `smoke-alarm-sensors/` (`size`: line budgets per file type in `smoke-alarm-sensors/size.budgets`; `hygiene`: duplicate files, dead symlinks, orphan scripts and docs; plus `fallow` and `lint`) prints JSON findings. A ratchet in `~/.local/state/smoke-alarm/` flags only keys that are new or grew; `smoke-alarm accept KEY` accepts one. Report in `~/Library/Logs/smoke-alarm/` (newest 14), one PM inbox status line when something is new or a sensor broke. `--dry-run` writes nothing. Real runs need `~/.local/state/smoke-alarm/enabled`.
- `sa-uptime` - hourly (06:00-20:00 Pacific, Mini) health check of Straightaway Next production, no model call; replaces the Claude task sa-next-uptime. Texts Rio and adds a PM inbox line when it goes DOWN and again when it recovers, not every hour. State in `~/.local/state/sa-uptime/`, log in `~/Library/Logs/sa-uptime/`. `--dry-run` prints what it would send. Test: `tests/sa-uptime-test.sh`.
- `system-health` - daily machine check (03:05 Pacific on the Mini). Records free space on the Data volume in the bounded log at `~/Library/Logs/system-health/`. Reports overdue review dates, a shared vocabulary list past its size limit, and weekly hook noise to the PM inbox when there is something to report. `--dry-run` prints without writing. Test: `tests/system-health-test.sh`.
- `text-phone-summary` - source-agnostic note pipeline helper for a file path, literal text, or stdin.
- `process-text-for-speech` - prepares text for speech via `aitt`.
- `summarize-for-note` - summarizes text for the note pipeline via `aitt`.
- `grok-stt`, `grok-tts` - Grok speech helpers.
- `agent-audio-prune` - signed Swift binary that caps disposable iCloud audio; source and tests live in `agent-audio-pruner/`. It moves files into `~/.Trash` itself because, since macOS 26.6.2, `trash` on iCloud Drive files fails under launchd (error 513). Full Disk Access is granted to `~/scripts/agent-audio-prune` itself, not the `build` script.
- `run-todaybar.sh` - local daily-driver status helper.
- `keyfor` - the one way to read an API key: `keyfor NAME` or `keyfor --run NAME -- cmd`. Keys live in an age-encrypted store in `~/.dotfiles`.
- `agent-budget` - LOC appetite for the work in a repo: `set <loc>`, `status` (exit 1 when over), `clear`. Enforced by `hooks/loc-budget.sh`.
- `hooks/attention-judge.sh` - Stop hook: OpenAI's Decisions API rates each final reply (needless ask, unclear, noise). `agent-toggle attention-judge watch|bounce|off`; watch (default) only logs to `~/.cache/attention-judge/verdicts.jsonl`.
- `reply-options` - 2-4 categorized replies Rio could send back to a Claude or Codex turn, generated by the turn-end hook for the Raycast picker. `reply-options get --recent`. See [reply-options.md](reply-options.md).
- `hooks/lib/decisions-lib.sh` - shared client for OpenAI's Decisions API (<1s); used by attention-judge. It sends yes/no questions only; the API also picks one of many options and scores (`screenshot-enrich` sends `choice` itself). Agents: load `utils:decisions-api` before judging what the API can do.
- `agent-toggle` - flip agent-hook knobs (speak, audio, text, ...) from anywhere, including over SSH; `--session ID` sets one session's knobs (attention, quality, appetite, tokens, reply cap). Every knob lives in `agent-knobs.json`; `agent-toggle` lists them.
- `agent-hooks-env.sh` - shared profile loader sourced by hook scripts (env, then session, then local, then synced profile).
- `automation-cue.sh` - show or hide a fullscreen automation cue via Hammerspoon: `start` | `stop`.
- `send-to-claude` - send a message to the Claude desktop app and print its reply.
- `send-to-chatgpt` - drive the ChatGPT web app in a dedicated logged-in Chrome and return its reply.
- `web-research` - multi-pass Brave search, extract sources, optional `aitt` synthesis. `web-research <topic> [--raw]`.
- `content-pipeline` - source (stdin, clipboard, text) through an `aitt` transform to output routes.
- `click-tool` - let an agent see on-screen text with coordinates and click it (OCR plus cliclick).
- `ax-dialog` - read and click native macOS permission dialogs through the Accessibility tree.
- `pr-review` - review a GitHub PR locally with Claude Code. `pr-review [--model ID] [PR_NUMBER]`.
- `install-pr-review` - drop the Claude auto PR-review workflow into a repo. `install-pr-review [REPO_PATH]`.
- `recap-repo-audio` - spoken re-entry recap for a repo, cached (recon bundle, `aitt`, `grok-tts`).
- `claude-token-audit.sh` - where Claude Code token and quota burn went, per session, cost-weighted.
- `icloud-wait-uploaded` - block until iCloud Drive reports a file uploaded; the turn-end phone text waits on it so the clip it names is ready on the phone.
- `narration-context`, `narration-body`, `narration-plain`, `narration-title`, `narration-render`, `narration-spoken` - stages of the turn-narration pipeline used by `hooks/turn-end/`.
- `git-commit-selector.sh` - pick a previous commit message with fzf, ready for `git commit -m`.
- `git-quicklog.sh` - last two commits with short stats.
- `tool-check` - daily check (03:20, Mini) that every tool in `tool-inventory` still starts, every test suite passes (~/tools, ~/scripts, and the offline suites of agent-skills, project-manager and app repos listed in `tool-inventory`), every `com.rio*` launchd job last ran fine, and every Desktop scheduled task hit its latest slot with no failed run (its latest, or any in the last 24h). `--inbox` reports to Rio's Day; log in `~/Library/Logs/tool-check/`. A new executable in `~/scripts` or `~/tools/*/` needs a `tool-inventory` line (`name | check command`, `name | syntax`, or `name | skip: reason`) or the check flags it.
- `tests/run-all.sh` - run every test; non-zero exit if any fails.

## Dotfiles Script Links

Several commands here are symlinks into `~/.dotfiles/scripts/` so they stay on PATH:

- `brew-add.sh`
- `brew-install-layered.sh`
- `check-brew-sync.sh`
- `check-home-paths.sh`
- `dirs-to-launchd-env.sh`
- `dotfiles-autosync`
- `dotfiles-autosync.plist`
- `drift-check.sh`
- `git-sync`
- `install-git-hooks.sh`
- `maintenance-doctor.sh`
- `path_drift_audit.py`
- `re-sync-codex-skills.sh`
- `recent-projects-refresh.sh`
- `refresh-recent-projects.py`
- `setup-hammerspoon-cli.sh`
- `tmux-layout.sh`
- `tmux-new-pane.sh`
- `tmux-new-session.sh`
- `tmux-start.sh`
- `validate-recent-projects.sh`

These are created by `stow .` in `~/.dotfiles`, which can only partly unfold into this real directory. They are tracked as relative links so both Macs see the same set; after adding a script under `~/.dotfiles/scripts/`, run `stow .` there and commit the new link here.

Archived or old one-off scripts live in `archive/`.

## MacBook wake

The Mini's SSH config runs `macbook-wake HOST PORT` before connecting to `macbook`
or its MagicDNS name. Unreachable hosts get the tested home-LAN wake packet and
up to 90 seconds to respond (deep-idle wake plus Tailscale takes 30-60 s); authentication
and commands still run once in SSH.
`ssh -G` and control requests do not wake it. Python 3, nc, route, arp and ifconfig
are macOS dependencies, verified on both Macs.

`macbook-wake --check HOST PORT` only checks reachability. Background callers also
set `MACBOOK_NO_WAKE=1` for SSH to prevent a wake if it sleeps between checks.
The five-minute session summarizer uses both and opens no persistent connection.

Home router and MacBook MAC addresses live in `~/.config/macbook-wake.json`.
The Mini's current address and broadcast are discovered, not fixed. A different
router fails explicitly. If the MacBook changes its private Wi-Fi address, update
the configured address and retest. SSH's `~/.ssh/rc` holds idle sleep on MacBooks
only for the command's lifetime; it releases the hold on exit.

Closed-lid battery wake remains experimental: a live one-minute SSH task lost
connectivity despite its idle-sleep assertion. Reliable task completion is unverified.

## Screenshot enrichment

`screenshot-enrich install` baselines the current CleanShot export folder, then installs a Mini-only
LaunchAgent checking every 30 seconds. Only new top-level PNG/JPEG files are processed, after two
stable observations. Existing images are excluded. Reinstalling preserves that baseline.

Apple Vision (`~/dev/click-tool/ocr-json`) coordinates reads to download iCloud placeholders,
then writes UTF-8 OCR beside each image as `image.jpg.txt`,
including an empty file when no text is detected. User-written sidecars are never overwritten.
If an image changes before processing finishes, only the worker's unchanged prior OCR is replaced.
Decisions (`gpt-6-luna`) chooses a category and whether it needs image evidence. It gets at most
one additional image pass. OCR text and the filename are sent to OpenAI; the image is sent only
when the first pass requests it. Category labels become native Finder tags prefixed `Screenshot: `:
Development, Business Data, Communication, Reference, Media, Interface Design, or Unclear.
Unrelated tags, image contents, filenames and directories are preserved.

State and successful responses live in `~/Library/Application Support/screenshot-enrich/state.sqlite`.
Keep this state: it prevents archive backfill and repeat paid calls. OCR persists through API failures;
completed stages resume on retry. Failures retry after five minutes and log to
`~/Library/Logs/screenshot-enrich.log`. Each run processes at most eight files; API calls use
`keyfor OPENAI_API_KEY` and the shared daily call guard. A refused response logs an error, not a tag.
Processed filenames are treated as complete; later edits to completed images do not refresh OCR.

- `screenshot-enrich status`: counts, API input usage and outstanding errors.
- `screenshot-enrich scan`: one scan, nonzero while pending processing failures remain, including retry cooldowns.
- `screenshot-enrich initialize`: exclude existing images without installing the job.
- `--folder PATH --state PATH`: isolated validation or a deliberately separate archive.
- Pause: `launchctl bootout gui/$(id -u)/com.rioredwards.screenshot-enrich`.
- Resume: `screenshot-enrich install`.

The single Mini job handles MacBook captures after iCloud sync. No MacBook worker is needed.
Spotlight/Finder tag visibility and iCloud propagation can lag behind the completed local write.

Installation builds `~/Applications/Screenshot Enrich.app` as the background worker's macOS identity.
If the scheduled job logs an iCloud permission error, enable this app in System Settings >
Privacy & Security > Full Disk Access. Foreground success does not prove background access. The installer verifies
the app signature and reuses its binary when unchanged; rebuilding can require granting access again.
