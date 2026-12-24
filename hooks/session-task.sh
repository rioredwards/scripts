#!/usr/bin/env bash
# session-task.sh: UserPromptSubmit (Claude and Codex) / PreInvocation (Antigravity). Until the session has an Asana task tag (or `none`), it
# hands the agent Rio's open tasks once per context, then one line per prompt with the command to record one (issue #67; Antigravity gets the list every turn). Usage: session-task.sh [claude|codex|antigravity].
# Logic: ~/dev/project-manager/scripts/session_task.py.
set -uo pipefail
. "$HOME/scripts/hooks/lib/delegate.sh"

INPUT="$(cat)"
hook_is_delegate "$INPUT" && exit 0
printf '%s' "$INPUT" | python3 "$HOME/dev/project-manager/scripts/session_task.py" hook "${1:-}"
