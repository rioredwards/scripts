#!/bin/sh
# sesh-first.sh: Rio's "sesh and explore first" rule, one copy for every hook that
# delivers it: task-start.sh (main agents, on Rio's prompts) and subagent-skill-note.sh
# (subagents, at spawn). Rio, 2026-10-21: "agents really need to just default to using
# sesh all the time. it's critical"; 2026-12-09: sesh and explore are "the first place any
# agent goes for almost any information" (L-0008).
#
# usage:  . "$HOME/scripts/hooks/lib/sesh-first.sh"; printf '%s' "$SESH_FIRST"
SESH_FIRST="Past sessions are the first stop for almost any information: how something works, why it broke, or what was asked, decided, or done before. Load the \`utils:sesh\` skill before reading code, logs, or docs cold or answering (its \`--topic <task>\` mode for a task; read at its depth), since how it was last done beats docs, defaults, and guesses. For non-trivial research or diagnosis, follow \`core:explore\`, which starts there. \`utils:sesh\` is a skill name, not a shell command; its CLI is \`session-handoff\`."
