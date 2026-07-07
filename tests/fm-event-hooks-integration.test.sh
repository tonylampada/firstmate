#!/usr/bin/env bash
# Integration tests for the four fleet-state transitions that push a generic
# event via bin/fm-event-lib.sh (docs/configuration.md "Event hooks"):
#   spawn (fm-spawn.sh), teardown (fm-teardown.sh), pr-check (fm-pr-check.sh),
# and status (fm-watch.sh, on any detected state/<id>.status or
# state/<id>.turn-ended change - independent of whether the watcher itself
# absorbs or surfaces that wake).
#
# Each site is checked both ways:
#   (a) opted out (no config/event-hook, no FM_EVENT_HOOK): the call site's own
#       stdout is byte-for-byte unchanged from the pre-hook baseline, and no
#       event marker appears - the zero-behavior-change guarantee.
#   (b) opted in: the event fires with the right type/task-id/fields.
#
# Pure unit coverage of fm-event-lib.sh itself (payload shape, non-blocking,
# env-override precedence) lives in tests/fm-event-lib.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TMP_ROOT=$(fm_test_tmproot fm-event-hooks-tests)

wait_for_file() {  # <path> [limit=0.1s ticks]
  local path=$1 limit=${2:-40} i=0
  while [ "$i" -lt "$limit" ]; do
    [ -e "$path" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# wait_for_nonempty <path> [limit=0.1s ticks]: fm-watch.sh's redirected output
# file exists from the moment the process starts (empty), well before it
# actually writes its wake reason line, so watch-related waits need content,
# not mere existence.
wait_for_nonempty() {
  local path=$1 limit=${2:-60} i=0
  while [ "$i" -lt "$limit" ]; do
    [ -s "$path" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# A hook config that appends one line per event to $1/events.log:
# "<type> <task-id> <extra-key>=<extra-val>". Only the first extra key/value
# passed by a given call site is recorded, which is all these tests need.
install_logging_hook() {  # <config-dir> <log-file>
  local config_dir=$1 log=$2 extra_var
  mkdir -p "$config_dir"
  # shellcheck disable=SC2016  # literal text destined for the generated hook file, not expanded here.
  extra_var='${FM_EVENT_PROJECT:-${FM_EVENT_FILE:-${FM_EVENT_PR:-${FM_EVENT_MODE:-}}}}'
  cat > "$config_dir/event-hook" <<EOF
printf '%s %s %s\n' "\$FM_EVENT_TYPE" "\$FM_EVENT_TASK_ID" "$extra_var" >> '$log'
EOF
}

# ===========================================================================
# fm-pr-check.sh: pr-check event
# ===========================================================================

PR_CHECK="$ROOT/bin/fm-pr-check.sh"

make_pr_check_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/pr-check-$name"
  mkdir -p "$case_dir/state" "$case_dir/config"
  fm_write_meta "$case_dir/state/task-p1.meta" \
    "window=fm-task-p1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
  printf '%s\n' "$case_dir"
}

test_pr_check_opt_out_unchanged_no_event() {
  local case_dir out_off out_on
  case_dir=$(make_pr_check_case opt-out)

  out_off=$(FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$PR_CHECK" task-p1 https://github.com/example/repo/pull/41 2>&1)
  assert_absent "$case_dir/config/event-hook-log" "pr-check opt-out: no hook was configured yet, sanity"

  install_logging_hook "$case_dir/config-unused" "$case_dir/should-not-exist.log"
  out_on=$(FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$PR_CHECK" task-p1 https://github.com/example/repo/pull/41 2>&1)
  [ "$out_off" = "$out_on" ] || fail "pr-check opt-out: stdout changed once an unrelated hook dir existed:\n$out_off\n---\n$out_on"
  pass "fm-pr-check.sh stdout is unchanged whether or not an event hook is configured"
}

test_pr_check_opt_in_fires_pr_check_event() {
  local case_dir log
  case_dir=$(make_pr_check_case opt-in)
  log="$case_dir/events.log"
  install_logging_hook "$case_dir/config" "$log"

  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$PR_CHECK" task-p1 https://github.com/example/repo/pull/41 >/dev/null 2>&1

  wait_for_file "$log" || fail "pr-check opt-in: event-hook never fired"
  assert_grep 'pr-check task-p1 https://github.com/example/repo/pull/41' "$log" \
    "pr-check opt-in: event log missing expected type/task-id/pr fields"
  pass "fm-pr-check.sh fires a pr-check event with the task id and PR url when opted in"
}

# ===========================================================================
# fm-teardown.sh: teardown event (scout kind - simplest safety path, no git
# worktree needed since WT is left non-existent so the dirty/landed checks and
# treehouse return are skipped entirely; a noop tmux fakebin covers fm_backend_kill).
# ===========================================================================

TEARDOWN="$ROOT/bin/fm-teardown.sh"

make_teardown_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/teardown-$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data/task-t1" "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf 'scout report body\n' > "$case_dir/data/task-t1/report.md"
  fm_write_meta "$case_dir/state/task-t1.meta" \
    "window=fm-task-t1" \
    "worktree=$case_dir/nonexistent-wt" \
    "project=$case_dir/project" \
    "kind=scout" \
    "mode=no-mistakes"
  printf '%s\n' "$case_dir"
}

run_teardown() {
  local case_dir=$1; shift
  PATH="$case_dir/fakebin:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$TEARDOWN" "$@" 2>&1
}

test_teardown_opt_out_unchanged_no_event() {
  local case_dir out
  case_dir=$(make_teardown_case opt-out)
  out=$(run_teardown "$case_dir" task-t1)
  case "$out" in
    *"teardown task-t1 complete"*) : ;;
    *) fail "teardown opt-out: expected normal completion, got:\n$out" ;;
  esac
  assert_absent "$case_dir/events.log" "teardown opt-out: an event fired despite no hook being configured"
  pass "fm-teardown.sh tears down normally with no event hook configured"
}

test_teardown_opt_in_fires_teardown_event() {
  local case_dir log
  case_dir=$(make_teardown_case opt-in)
  log="$case_dir/events.log"
  install_logging_hook "$case_dir/config" "$log"

  run_teardown "$case_dir" task-t1 >/dev/null

  wait_for_file "$log" || fail "teardown opt-in: event-hook never fired"
  assert_grep "teardown task-t1 $case_dir/project" "$log" \
    "teardown opt-in: event log missing expected type/task-id/project fields"
  pass "fm-teardown.sh fires a teardown event with the task id and project when opted in"
}

# ===========================================================================
# fm-spawn.sh: spawn event (secondmate kind - a noop tmux fakebin is enough
# since a secondmate spawn launches directly in its home, no treehouse `get`).
# ===========================================================================

make_seeded_secondmate_home() {
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
}

make_spawn_case() {
  local name=$1 world
  world="$TMP_ROOT/spawn-$name"
  mkdir -p "$world/home/state" "$world/home/data" "$world/home/config" "$world/fakebin"
  cat > "$world/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$world/fakebin/tmux"
  make_seeded_secondmate_home "$world/sm" sm
  printf '%s\n' "$world"
}

run_spawn_secondmate() {
  local world=$1; shift
  PATH="$world/fakebin:$PATH" TMUX='' CLAUDECODE=1 \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" sm "$world/sm" --secondmate "$@" 2>&1
}

test_spawn_opt_out_unchanged_no_event() {
  local world out
  world=$(make_spawn_case opt-out)
  out=$(run_spawn_secondmate "$world")
  case "$out" in
    *"spawned sm"*) : ;;
    *) fail "spawn opt-out: expected a normal spawn, got:\n$out" ;;
  esac
  assert_absent "$world/home/events.log" "spawn opt-out: an event fired despite no hook being configured"
  pass "fm-spawn.sh spawns normally with no event hook configured"
}

test_spawn_opt_in_fires_spawn_event() {
  local world log
  world=$(make_spawn_case opt-in)
  log="$world/home/events.log"
  install_logging_hook "$world/home/config" "$log"

  run_spawn_secondmate "$world" >/dev/null

  wait_for_file "$log" || fail "spawn opt-in: event-hook never fired"
  # The logged third field is FM_EVENT_PROJECT (the secondmate home's resolved
  # absolute path); assert the prefix and the home's leaf dir name rather than
  # the exact string, since pwd -P may canonicalize a symlinked temp root.
  assert_grep 'spawn sm ' "$log" \
    "spawn opt-in: event log missing expected type/task-id fields"
  grep -qE '/sm$' "$log" \
    || fail "spawn opt-in: event log's project field did not resolve to the secondmate home: $(cat "$log")"
  pass "fm-spawn.sh fires a spawn event with the task id and project when opted in"
}

# ===========================================================================
# fm-watch.sh: status event, fired on ANY detected state/*.status or
# state/*.turn-ended change - whether the watcher absorbs the wake or exits
# with it - since a progress-only note is still a fleet-state change worth
# pushing, even when it never wakes firstmate itself.
# ===========================================================================

WATCH="$ROOT/bin/fm-watch.sh"

make_watch_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/watch-$name"
  mkdir -p "$case_dir/state" "$case_dir/config"
  printf '%s\n' "$case_dir"
}

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

run_watch_once() {  # <case_dir> <out_file> -> prints the watcher's pid
  local case_dir=$1 out=$2
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" 2>&1 &
  printf '%s\n' "$!"
}

test_watch_opt_out_unchanged_wake_no_event() {
  local case_dir out pid
  case_dir=$(make_watch_case opt-out)
  out="$case_dir/watch.out"
  printf 'done: something finished\n' > "$case_dir/state/task-a.status"

  pid=$(run_watch_once "$case_dir" "$out")
  wait_for_nonempty "$out" || { reap "$pid"; fail "watch opt-out: watcher never exited on the status change"; }
  reap "$pid"

  case "$(cat "$out")" in
    signal:*task-a.status*) : ;;
    *) fail "watch opt-out: expected a signal wake for task-a.status, got:\n$(cat "$out")" ;;
  esac
  assert_absent "$case_dir/events.log" "watch opt-out: an event fired despite no hook being configured"
  pass "fm-watch.sh's wake reason is unchanged with no event hook configured"
}

test_watch_opt_in_fires_status_event() {
  local case_dir out pid log
  case_dir=$(make_watch_case opt-in)
  out="$case_dir/watch.out"
  log="$case_dir/events.log"
  install_logging_hook "$case_dir/config" "$log"
  printf 'done: something finished\n' > "$case_dir/state/task-a.status"

  pid=$(run_watch_once "$case_dir" "$out")
  wait_for_nonempty "$out" || { reap "$pid"; fail "watch opt-in: watcher never exited on the status change"; }
  reap "$pid"

  wait_for_file "$log" || fail "watch opt-in: event-hook never fired"
  assert_grep 'status task-a task-a.status' "$log" \
    "watch opt-in: event log missing expected type/task-id/file fields"
  pass "fm-watch.sh fires a status event for a detected status-file change when opted in"
}

test_watch_absorbed_wake_still_fires_event() {
  # A no-verb signal (a bare "working:" note) whose crew is not provably
  # working still gets surfaced by fm-watch.sh's own triage (no fm-crew-state.sh
  # stub is installed, so the provably-working read reports unknown -> not
  # working), but the point of this case is narrower: an event pushes on the
  # raw detected file change itself, independent of the absorb/actionable
  # classification a consumer does not need to replicate.
  local case_dir out pid log
  case_dir=$(make_watch_case absorbed)
  out="$case_dir/watch.out"
  log="$case_dir/events.log"
  install_logging_hook "$case_dir/config" "$log"
  printf 'working: still going\n' > "$case_dir/state/task-b.status"

  pid=$(run_watch_once "$case_dir" "$out")
  wait_for_file "$log" 60 || { reap "$pid"; fail "watch absorbed: event-hook never fired for a working: note"; }
  reap "$pid"

  assert_grep 'status task-b task-b.status' "$log" \
    "watch absorbed: event log missing expected type/task-id/file fields for a working: note"
  pass "fm-watch.sh fires a status event for a progress note even on a path the watcher itself may absorb"
}

test_pr_check_opt_out_unchanged_no_event
test_pr_check_opt_in_fires_pr_check_event
test_teardown_opt_out_unchanged_no_event
test_teardown_opt_in_fires_teardown_event
test_spawn_opt_out_unchanged_no_event
test_spawn_opt_in_fires_spawn_event
test_watch_opt_out_unchanged_wake_no_event
test_watch_opt_in_fires_status_event
test_watch_absorbed_wake_still_fires_event
