#!/bin/sh
# model-size.sh: Rio's model-sizing rule of thumb, one copy for every hook that delivers it.
# The text lives in rules.json#subagent-model-size (the launcher gets it when a launch names
# no model); subagent-skill-note.sh sources this so each new subagent gets the same words for
# the workers it launches. Rio, 2026-12-10: "those aren't hard rules... size the task to the
# model also. So you can have only cheap models for a small task" (L-0123).
#
# usage:  . "$HOME/scripts/hooks/lib/model-size.sh"; printf '%s' "$MODEL_SIZE"
MODEL_SIZE=$(jq -er '.rules[] | select(.id == "subagent-model-size") | .text' "${AGENT_RULES_FILE:-$HOME/scripts/hooks/rules/rules.json}") || {
  echo "model-size: rules.json has no subagent-model-size rule" >&2; exit 1; }
