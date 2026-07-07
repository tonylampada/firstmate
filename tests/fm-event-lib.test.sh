#!/usr/bin/env bash
# Tests for bin/fm-event-lib.sh: the generic, opt-in fleet-event hook that lets
# a consumer react immediately to a fleet-state transition instead of polling
# for it. Covers the two things that make it safe to ship upstream:
#   (a) opted-out (no config/event-hook, no FM_EVENT_HOOK) is a true no-op -
#       no forked process, no marker, instant return.
#   (b) opted-in fires the configured command with the right payload, via
#       either the config file or the FM_EVENT_HOOK env override (which wins),
#       and never blocks the caller even when the hook is slow.
# Call-site wiring (fm-spawn.sh, fm-teardown.sh, fm-pr-check.sh, fm-watch.sh)
# is covered in tests/fm-event-hooks-integration.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-event-lib-tests)

# wait_for_file <path> [limit=0.1s ticks]: 0 once <path> exists, 1 on timeout.
wait_for_file() {
  local path=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    [ -e "$path" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# A fresh sandbox: FM_HOME with an empty config/ dir. Echoes the dir.
make_case() {
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/config"
  printf '%s\n' "$dir"
}

test_no_hook_configured_is_a_noop() {
  local home marker
  home=$(make_case no-hook)
  marker="$home/marker"

  (
    export FM_HOME="$home" FM_ROOT="$home"
    # shellcheck source=bin/fm-event-lib.sh
    . "$ROOT/bin/fm-event-lib.sh"
    fm_emit_event spawn task-x1
    printf '%s\n' "$?" > "$home/rc"
  )
  [ "$(cat "$home/rc")" = 0 ] || fail "no-hook: fm_emit_event must return 0 even when nothing is configured"

  sleep 0.3
  assert_absent "$marker" "no-hook: fm_emit_event fired a command when none was configured"
  pass "fm_emit_event is an inert no-op when no hook is configured"
}

test_blank_and_comment_only_config_treated_as_absent() {
  local home marker
  home=$(make_case blank-config)
  marker="$home/marker"
  printf '# just a comment\n\n' > "$home/config/event-hook"

  (
    export FM_HOME="$home" FM_ROOT="$home"
    # shellcheck source=bin/fm-event-lib.sh
    . "$ROOT/bin/fm-event-lib.sh"
    fm_emit_event spawn task-x1
  )
  sleep 0.3
  assert_absent "$marker" "blank-config: a comment-only config/event-hook must not fire"
  pass "a comment-only or blank config/event-hook is treated as not configured"
}

test_config_file_hook_fires_with_payload() {
  local home marker
  home=$(make_case config-file)
  marker="$home/marker"
  # shellcheck disable=SC2016  # single-quoted: $FM_EVENT_* must stay literal until the hook itself runs.
  printf 'printf "%%s|%%s|%%s|%%s|%%s\\n" "$FM_EVENT_TYPE" "$FM_EVENT_TASK_ID" "$FM_EVENT_HOME" "$FM_EVENT_PR" "$FM_EVENT_TS" > %s\n' "$marker" \
    > "$home/config/event-hook"

  (
    export FM_HOME="$home" FM_ROOT="$home"
    # shellcheck source=bin/fm-event-lib.sh
    . "$ROOT/bin/fm-event-lib.sh"
    fm_emit_event pr-check task-y2 pr=https://github.com/example/repo/pull/9
  )
  wait_for_file "$marker" || fail "config-file: hook never fired"
  read -r line < "$marker"
  case "$line" in
    "pr-check|task-y2|$home|https://github.com/example/repo/pull/9|"[0-9]*) : ;;
    *) fail "config-file: unexpected payload: $line" ;;
  esac
  pass "a config/event-hook command fires with FM_EVENT_TYPE/TASK_ID/HOME/extras and a timestamp"
}

test_env_override_wins_over_config_file() {
  local home marker_file marker_env
  home=$(make_case env-override)
  marker_file="$home/from-file"
  marker_env="$home/from-env"
  printf 'touch %s\n' "$marker_file" > "$home/config/event-hook"

  (
    export FM_HOME="$home" FM_ROOT="$home" FM_EVENT_HOOK="touch $marker_env"
    # shellcheck source=bin/fm-event-lib.sh
    . "$ROOT/bin/fm-event-lib.sh"
    fm_emit_event spawn task-z3
  )
  wait_for_file "$marker_env" || fail "env-override: FM_EVENT_HOOK command never fired"
  sleep 0.3
  assert_absent "$marker_file" "env-override: the config file hook fired even though FM_EVENT_HOOK was set"
  pass "FM_EVENT_HOOK overrides config/event-hook when both are present"
}

test_emit_never_blocks_the_caller() {
  local home marker start_s end_s elapsed
  home=$(make_case non-blocking)
  marker="$home/marker"
  printf 'sleep 2; touch %s\n' "$marker" > "$home/config/event-hook"

  start_s=$(date +%s)
  (
    export FM_HOME="$home" FM_ROOT="$home"
    # shellcheck source=bin/fm-event-lib.sh
    . "$ROOT/bin/fm-event-lib.sh"
    fm_emit_event teardown task-w4
  )
  end_s=$(date +%s)
  elapsed=$(( end_s - start_s ))
  [ "$elapsed" -le 1 ] || fail "non-blocking: fm_emit_event took ${elapsed}s to return with a 2s hook; caller was blocked"
  assert_absent "$marker" "non-blocking: the slow hook's marker appeared before the sleep should have elapsed"
  wait_for_file "$marker" 40 || fail "non-blocking: the slow hook never completed in the background"
  pass "fm_emit_event returns immediately regardless of how long the configured hook takes"
}

test_no_hook_configured_is_a_noop
test_blank_and_comment_only_config_treated_as_absent
test_config_file_hook_fires_with_payload
test_env_override_wins_over_config_file
test_emit_never_blocks_the_caller
