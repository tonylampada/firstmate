#!/usr/bin/env bash
# Generic, opt-in fleet-event emission. Any script that owns a fleet-state
# transition write (spawn, teardown, PR-state observation, a detected
# status/turn-end signal) can call fm_emit_event to notify an external
# consumer immediately instead of the consumer having to poll for the change.
#
# Inert unless configured: fm_emit_event does one cheap existence check
# (config/event-hook, or the FM_EVENT_HOOK env override) and returns
# immediately when neither is set - zero behavior change, no forked process,
# no output, for every home that never opts in. See docs/configuration.md
# "Event hooks (config/event-hook)".
#
# Enable by writing one line - a shell command - to config/event-hook (LOCAL,
# gitignored) in the firstmate home, or exporting FM_EVENT_HOOK. The command
# runs with the event's fields as environment variables:
#   FM_EVENT_TYPE      spawn | teardown | pr-check | status
#   FM_EVENT_TASK_ID   the task id
#   FM_EVENT_HOME      this firstmate home's absolute path
#   FM_EVENT_TS        epoch seconds
#   FM_EVENT_<KEY>      any extra key=value pairs the caller passed
# The command always runs fully detached and time-bounded; a slow or failing
# consumer never delays or breaks the caller. This library carries no
# knowledge of what a consumer does with an event - that is the consumer's
# business, not firstmate's.

FM_EVENT_HOOK_TIMEOUT=${FM_EVENT_HOOK_TIMEOUT:-5}

# fm_event_hook_cmd: echoes the configured hook command, or returns non-zero
# when none is configured. FM_EVENT_HOOK wins over the config file; the file's
# first non-blank, non-comment line is the command.
fm_event_hook_cmd() {
  if [ -n "${FM_EVENT_HOOK:-}" ]; then
    printf '%s' "$FM_EVENT_HOOK"
    return 0
  fi
  local f="${FM_CONFIG_OVERRIDE:-${FM_HOME:-$FM_ROOT}/config}/event-hook"
  [ -f "$f" ] || return 1
  local line
  line=$(grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | head -n1) || return 1
  [ -n "$line" ] || return 1
  printf '%s' "$line"
}

# fm_emit_event <event> <task-id> [key=value ...]
# Fire-and-forget. Always returns 0, so callers under `set -e` need no
# special handling. No-op (single stat, no fork) when no hook is configured.
fm_emit_event() {
  local event=$1 task=$2 cmd
  shift 2 2>/dev/null || shift "$#"
  cmd=$(fm_event_hook_cmd) || return 0
  [ -n "$cmd" ] || return 0
  (
    export FM_EVENT_TYPE="$event"
    export FM_EVENT_TASK_ID="$task"
    export FM_EVENT_HOME="${FM_HOME:-$FM_ROOT}"
    export FM_EVENT_TS
    FM_EVENT_TS=$(date +%s 2>/dev/null || true)
    local kv k v
    for kv in "$@"; do
      case "$kv" in
        *=*)
          k=${kv%%=*}
          v=${kv#*=}
          k=$(printf '%s' "$k" | tr '[:lower:]-' '[:upper:]_')
          export "FM_EVENT_$k=$v"
          ;;
      esac
    done
    if command -v timeout >/dev/null 2>&1; then
      timeout "$FM_EVENT_HOOK_TIMEOUT" bash -c "$cmd"
    elif command -v gtimeout >/dev/null 2>&1; then
      gtimeout "$FM_EVENT_HOOK_TIMEOUT" bash -c "$cmd"
    else
      bash -c "$cmd"
    fi
  ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
  return 0
}
