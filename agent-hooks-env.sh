#!/bin/sh
# Shared agent-hooks profile loader for hook scripts.
#
# Precedence, highest first:
#   1. env vars already set when this file is sourced  (per-run override:
#      `AGENT_SPEAK=on claude ...`)
#   2. ~/.config/agent-hooks/sessions/$AGENT_SESSION_ID.sh: one session's
#      knobs (`agent-toggle --session`). Only when AGENT_SESSION_ID is set;
#      hooks set it from their payload's session_id.
#   3. ~/.config/agent-hooks/local.sh  : machine-local, untracked. Written by
#      `agent-toggle`; wins over the synced profile so a remote flip can't be
#      reverted by a dotfiles auto-sync race. Absent on a fresh machine.
#   4. ~/.dotfiles/zsh/profiles/agent-hooks.sh: tracked, synced defaults.
#
# Implemented by loading session, then local, then the profile, with none ever
# overwriting a value that is already set. Env beats them all because env is
# set before we run; each file beats the ones parsed after it.
#
# Override paths: AGENT_HOOKS_PROFILE, AGENT_HOOKS_LOCAL

AGENT_HOOKS_PROFILE="${AGENT_HOOKS_PROFILE:-${HOME}/.dotfiles/zsh/profiles/agent-hooks.sh}"
AGENT_HOOKS_LOCAL="${AGENT_HOOKS_LOCAL:-${HOME}/.config/agent-hooks/local.sh}"
AGENT_HOOKS_SESSION=""
case "${AGENT_SESSION_ID:-}" in
  ''|*[!A-Za-z0-9_-]*) ;;
  *) AGENT_HOOKS_SESSION="${HOME}/.config/agent-hooks/sessions/${AGENT_SESSION_ID}.sh" ;;
esac
# _ah_load FILE: parse assignments, skipping keys that already hold a value.
_ah_load() {
  [ -f "$1" ] || return 0
  while IFS= read -r _ah_line || [ -n "$_ah_line" ]; do
    case "$_ah_line" in
      ''|\#*) continue ;;
      export\ *) _ah_line="${_ah_line#export }" ;;
    esac
    case "$_ah_line" in *=*) ;; *) continue ;; esac
    _ah_key="${_ah_line%%=*}"
    _ah_val="${_ah_line#*=}"
    # Skip anything that isn't a plain shell name: it would break the eval.
    case "$_ah_key" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    if eval "[ -z \"\${${_ah_key}+x}\" ]"; then
      # shellcheck disable=SC2086
      eval "export ${_ah_key}=\"${_ah_val}\""
    fi
  done < "$1"
}

if [ -n "$AGENT_HOOKS_SESSION" ]; then _ah_load "$AGENT_HOOKS_SESSION"; fi
_ah_load "$AGENT_HOOKS_LOCAL"
_ah_load "$AGENT_HOOKS_PROFILE"

unset _ah_line _ah_key _ah_val
