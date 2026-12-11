# scripts

**Class:** `personal`

## Stage & appetite

- **Stage: live, daily-use personal tooling.** Hooks and scripts here run on every agent turn on both Macs.
- **P1** a hook or script breaks the day-to-day. **P2** friction hit daily. **P3** nice-to-have.
- Appetite per issue: one session. Bigger than that gets split.

## Tests

Match the number and rigor of tests to the consequences of a failure. Aim for the full suite (`sh tests/run-all.sh`) to finish within 30 seconds on the Mac Mini, 45 seconds on the MacBook, and three minutes under scheduled Tool Check. Keep real Git coverage for worktree removal, ignored data, backups and races. Trim repeated setup and overlapping checks when the suite grows.

For a small change, run the matching test or a smoke check of the changed behavior. Run the full suite for changes to the shared hook runner or behavior spanning several tools. The nightly `tool-check` also runs it. Add shell tests as `tests/<name>-test.sh`.

A new executable in `~/scripts` or `~/tools` needs a `tool-inventory` line (check command or `skip: reason`), or the daily `tool-check` reports it.

## Routing

| Task | Read first |
| --- | --- |
| Editing a hook or hook rule | `hooks/rules/README.md` |
