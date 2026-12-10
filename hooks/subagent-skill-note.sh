#!/bin/sh
# SubagentStart (Claude and Codex): subagents get rules files and the skill list, but no
# prompt-hook output, so task-start.sh never reaches them. At spawn, tell the child to load the
# fitting skill itself (Codex briefs are encrypted, so no hook can check them for a `Skill:` line,
# L-0212), to start information work from past sessions (L-0008), and to size the models of
# the workers it launches itself (L-0123; the launcher's own nudge is
# rules.json#subagent-model-size). Claude's lookup-only
# helpers (same exemptions as rules.json#subagent-skill-line) get nothing.
set -eu
input=$(cat)
type=$(printf '%s' "$input" | jq -r '.agent_type // ""') || { echo "subagent-skill-note: could not parse hook input" >&2; exit 1; }
case "$type" in web-fetch|claude-code-guide|statusline-setup) exit 0 ;; esac
. "$HOME/scripts/hooks/lib/sesh-first.sh"
. "$HOME/scripts/hooks/lib/model-size.sh"
jq -nc --arg c "Before starting: if a skill in your skill list covers this task or part of it, load that skill first and follow it, even if your brief does not name it. A brief that summarizes a skill is no substitute for the skill itself. If the task needs information your brief doesn't supply: ${SESH_FIRST} Skip that when your brief says not to or already hands you the history. ${MODEL_SIZE}" \
  '{hookSpecificOutput:{hookEventName:"SubagentStart",additionalContext:$c}}'
