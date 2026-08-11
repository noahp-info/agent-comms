#!/usr/bin/env bash
# agent-comms test harness — runs the 32 SPEC scenarios (13 v1 + 8 v2 + 6 v3
# + 5 v4) against bin/comms.sh.
#
#   bash test/harness.sh              run every scenario
#   bash test/harness.sh <name>       run one scenario
#   bash test/harness.sh --list       print scenario names
#
# Guarantees:
#   * Full isolation: every scenario gets a fresh mktemp root and every
#     COMMS_* override (plus HOME and CLAUDE_DIR) points inside it. Nothing
#     under the real ~/.claude is ever read or written.
#   * Fake sessions are REAL processes (sleep 3600) with registry JSON and
#     names-file lines, so kill -0 liveness checks behave exactly as in prod.
#   * Time travel via set_now/advance_ms driving COMMS_NOW_MS.
#   * Hang-proof: every engine invocation runs under a 10s process-group
#     timeout (test/lib/runner.py). A missing or broken bin/comms.sh produces
#     clean per-scenario FAIL lines with a reason — never a crash or hang.
#   * Teardown always kills spawned pids and removes the mktemp root, even
#     on failure or Ctrl-C.
#
# Output: one "PASS <name>" / "FAIL <name>: <reason>" line per scenario, a
# summary line, and a nonzero exit if anything failed.
#
# Env knobs: HARNESS_VERBOSE=1 dumps scenario stderr on failure;
#            HARNESS_COMMS_BIN overrides the engine path (harness self-tests).
#
# bash 3.2 / BSD userland compatible. No third-party dependencies.

set -u

HARNESS_DIR=$(cd "$(dirname "$0")" && pwd -P)
ROOT_DIR=$(cd "$HARNESS_DIR/.." && pwd -P)
COMMS_BIN="${HARNESS_COMMS_BIN:-$ROOT_DIR/bin/comms.sh}"
SCENARIO_DIR="$HARNESS_DIR/scenarios"
RUNNER="$HARNESS_DIR/lib/runner.py"
ORIG_HOME="${HOME:-}"

SCENARIOS="overlap-warn no-overlap-silence dm-delivery broadcast-say-no-files cursor-advance-idempotent mute-pause-semantics rotation-cursor-reset dead-session-gc subagent-burst-dedup torn-line-tolerance non-git-noop worktree-same-room hot-path-load steer-delivered-at-stop steer-delivered-on-prompt steer-once-only steer-producer-guard stop-status-dedup stop-hook-active-guard dm-delivered-at-stop say-relevant-delivered-at-stop stop-drain-no-cascade steer-guard-blocks-agent-caller my-sid-no-guess nudge-gates viewer-front-fail-closed resident-console-key steer-echo-out-of-band approval-gate install-idempotent approve-wakes-session gated-command-matching remote-wake-and-scope viewer-token-per-room post-endpoint-auth notify-optional deploy-announce deploy-fast-reject concurrent-deploy-warn deploy-end-clears deploy-warn-dedup deploy-target-extraction transcript-gated transcript-parse transcript-tail transcript-sid-resolve transcript-missing"

PASSED=0
FAILED=0
CURRENT_ROOT=""

# ---------------------------------------------------------------- utilities

now_wall_ms() {
  python3 -c 'import time; print(int(time.time() * 1000))'
}

set_now() {
  COMMS_NOW_MS="$1"
  export COMMS_NOW_MS
}

advance_ms() {
  set_now $((COMMS_NOW_MS + $1))
}

file_size() {
  if [ -f "$1" ]; then
    stat -f%z "$1"
  else
    printf '0\n'
  fi
}

# ------------------------------------------------------- scenario lifecycle

scenario_setup() {
  SCEN_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-comms-test.XXXXXX")
  # Resolve symlinks (macOS /var -> /private/var) so paths the engine derives
  # from git match the paths we compute in assertions.
  SCEN_ROOT=$(cd "$SCEN_ROOT" && pwd -P)
  CURRENT_ROOT="$SCEN_ROOT"
  mkdir -p "$SCEN_ROOT/state" "$SCEN_ROOT/sessions" "$SCEN_ROOT/home" "$SCEN_ROOT/claude"
  export COMMS_STATE_DIR="$SCEN_ROOT/state"
  export COMMS_SESSIONS_DIR="$SCEN_ROOT/sessions"
  export COMMS_NAMES_FILE="$SCEN_ROOT/session-names.jsonl"
  export CLAUDE_DIR="$SCEN_ROOT/claude"
  export HOME="$SCEN_ROOT/home"
  unset COMMS_DISABLED 2>/dev/null || true
  unset CLAUDE_SESSION_ID 2>/dev/null || true
  : > "$COMMS_NAMES_FILE"
  : > "$SCEN_ROOT/pids"
  : > "$SCEN_ROOT/sids.tsv"
  BASE_MS=$(now_wall_ms)
  set_now "$BASE_MS"
  REPO="$SCEN_ROOT/repo"
}

scenario_teardown() {
  if [ -z "${CURRENT_ROOT:-}" ]; then
    return 0
  fi
  if [ -f "$CURRENT_ROOT/pids" ]; then
    while read -r p; do
      if [ -n "$p" ]; then
        kill -9 "$p" > /dev/null 2>&1 || true
      fi
    done < "$CURRENT_ROOT/pids"
  fi
  rm -rf "$CURRENT_ROOT" 2>/dev/null || true
  CURRENT_ROOT=""
  if [ -n "$ORIG_HOME" ]; then
    export HOME="$ORIG_HOME"
  fi
}

trap scenario_teardown EXIT INT TERM

# ------------------------------------------------------------ fake sessions

# spawn_session <name> <cwd>  -> prints the new session's sid
# A fake session is a real `sleep 3600` pid plus a registry JSON file and a
# names-file line, exactly the shape SPEC's liveness check consumes.
spawn_session() {
  local name="$1" cwd="$2" pid sid
  # Redirections matter: without them the background sleep would hold the
  # command-substitution pipe open and hang the caller.
  sleep 3600 < /dev/null > /dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >> "$SCEN_ROOT/pids"
  sid=$(uuidgen | tr 'A-Z' 'a-z')
  jq -cn --arg pid "$pid" --arg sid "$sid" --arg cwd "$cwd" --arg name "$name" --arg now "$COMMS_NOW_MS" \
    '{pid: ($pid | tonumber), sessionId: $sid, cwd: $cwd, name: $name, status: "busy", updatedAt: ($now | tonumber)}' \
    > "$COMMS_SESSIONS_DIR/$pid.json"
  jq -cn --arg sid "$sid" --arg name "$name" '{session_id: $sid, name: $name}' >> "$COMMS_NAMES_FILE"
  printf '%s\t%s\t%s\n' "$name" "$sid" "$pid" >> "$SCEN_ROOT/sids.tsv"
  printf '%s\n' "$sid"
}

session_pid() {
  awk -F '\t' -v s="$1" '$2 == s { print $3 }' "$SCEN_ROOT/sids.tsv" | head -1
}

# --------------------------------------------------------- engine invocation

# run_comms <stdin-file|-> <arg...>
# Runs bin/comms.sh under the process-group timeout runner. Results land in:
#   HOOK_RC (exit code), HOOK_OUT (stdout), HOOK_ERR (stderr),
#   HOOK_MS (wall milliseconds, measured tightly around the engine).
# Uses RUN_CWD as the working directory and RUN_SID (optional) as
# CLAUDE_SESSION_ID for user verbs.
run_comms() {
  local stdin_file="$1"
  shift
  local prefix="$SCEN_ROOT/run"
  rm -f "$prefix.out" "$prefix.err" "$prefix.ms"
  if [ ! -f "$COMMS_BIN" ]; then
    fail "bin/comms.sh not found at $COMMS_BIN (engine not built yet)"
  fi
  local rc=0
  if [ -n "${RUN_SID:-}" ]; then
    (cd "$RUN_CWD" && CLAUDE_SESSION_ID="$RUN_SID" python3 "$RUNNER" 10 "$stdin_file" "$prefix" bash "$COMMS_BIN" "$@") || rc=$?
  else
    (cd "$RUN_CWD" && python3 "$RUNNER" 10 "$stdin_file" "$prefix" bash "$COMMS_BIN" "$@") || rc=$?
  fi
  HOOK_RC=$rc
  HOOK_OUT=$(cat "$prefix.out" 2>/dev/null || true)
  HOOK_ERR=$(cat "$prefix.err" 2>/dev/null || true)
  HOOK_MS=$(cat "$prefix.ms" 2>/dev/null || echo 999999)
  if [ "$HOOK_RC" -eq 124 ]; then
    fail "comms.sh $* timed out after 10s (possible hang in the engine)"
  fi
}

# hook <sid> <cwd> <subcommand> <payload-json>
# Builds the hook stdin envelope (payload + session_id + cwd) and pipes it to
# the engine, mimicking how Claude Code delivers hook events.
hook() {
  local sid="$1" cwd="$2" sub="$3" payload="$4"
  if ! printf '%s' "$payload" | jq -c --arg sid "$sid" --arg cwd "$cwd" '. + {session_id: $sid, cwd: $cwd}' > "$SCEN_ROOT/stdin.json" 2>/dev/null; then
    fail "internal harness error: invalid payload JSON for $sub"
  fi
  RUN_SID="" RUN_CWD="$cwd" run_comms "$SCEN_ROOT/stdin.json" "$sub"
}

hook_touch() { # <sid> <cwd> <abs-file-path>
  hook "$1" "$2" hook-touch "$(jq -cn --arg f "$3" '{hook_event_name: "PostToolUse", tool_name: "Edit", tool_input: {file_path: $f}, tool_response: {success: true}}')"
}

hook_warn() { # <sid> <cwd> <abs-file-path>
  hook "$1" "$2" hook-warn "$(jq -cn --arg f "$3" '{hook_event_name: "PreToolUse", tool_name: "Edit", tool_input: {file_path: $f}}')"
}

hook_inject() { # <sid> <cwd>
  hook "$1" "$2" hook-inject '{"hook_event_name":"UserPromptSubmit","prompt":"continue with the task"}'
}

hook_join() { # <sid> <cwd>
  hook "$1" "$2" hook-join '{"hook_event_name":"SessionStart","source":"startup"}'
}

hook_leave() { # <sid> <cwd>
  hook "$1" "$2" hook-leave '{"hook_event_name":"SessionEnd","reason":"exit"}'
}

# verb <sid> <cwd> <verb> [args...] — user verb with CLAUDE_SESSION_ID set
verb() {
  local sid="$1" cwd="$2"
  shift 2
  RUN_SID="$sid" RUN_CWD="$cwd" run_comms - "$@"
}

# elapsed_ms <budget-ms> <command...> — run and assert wall time under budget.
# HARNESS_TIMING=1 prints each measurement (headroom visibility on slow runs).
# HARNESS_TIMING_SLACK=<n> multiplies the budget for variable/shared runners
# (e.g. CI sets 4): the wall-time assertion still catches a real regression
# (a 500ms hot path fails even at 4x) without flaking on a loaded machine.
elapsed_ms() {
  local max="$1" slack="${HARNESS_TIMING_SLACK:-1}"
  shift
  case "$slack" in *[!0-9]*|'') slack=1 ;; esac
  max=$((max * slack))
  "$@"
  case "${HOOK_MS:-x}" in
    *[!0-9]*|'') fail "no wall-time measurement recorded for: $*" ;;
  esac
  if [ -n "${HARNESS_TIMING:-}" ]; then
    printf '  timing: %sms (budget %sms) %s\n' "$HOOK_MS" "$max" "$*"
  fi
  if [ "$HOOK_MS" -ge "$max" ]; then
    fail "wall time ${HOOK_MS}ms exceeded ${max}ms budget for: $*"
  fi
}

# ctx_of — extract .hookSpecificOutput.additionalContext from the last output
ctx_of() {
  printf '%s' "${HOOK_OUT:-}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true
}

# ------------------------------------------------------------ state helpers

standard_repo() {
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  git -C "$REPO" -c user.name=harness -c user.email=harness@localhost commit -q --allow-empty -m init
}

room_count() {
  local d n=0
  for d in "$COMMS_STATE_DIR"/*; do
    if [ -d "$d" ] && [ -f "$d/room.json" ]; then
      n=$((n + 1))
    fi
  done
  printf '%s\n' "$n"
}

room_dir() {
  local d
  for d in "$COMMS_STATE_DIR"/*; do
    if [ -d "$d" ] && [ -f "$d/room.json" ]; then
      printf '%s\n' "$d"
      return 0
    fi
  done
  fail "no room directory exists under COMMS_STATE_DIR"
}

# NOTE: room_dir's fail() must PROPAGATE even when these helpers are nested
# inside command substitutions used as printf/assert arguments — hence every
# `|| exit 1` below. Without it, a missing room silently reads as an empty
# feed and all-negative scenarios pass against a do-nothing engine.
feed_file() {
  local d
  d=$(room_dir) || exit 1
  printf '%s/messages.jsonl\n' "$d"
}

# feed_count <jq-filter> — count feed records matching the filter, torn lines
# silently dropped (same read discipline the SPEC mandates for the engine).
feed_count() {
  local f
  f=$(feed_file) || exit 1
  if [ ! -f "$f" ]; then
    printf '0\n'
    return 0
  fi
  jq -Rn "[inputs | fromjson? // empty | select($1)] | length" < "$f"
}

cursor_of() {
  local d f
  d=$(room_dir) || exit 1
  f="$d/cursors/$1"
  if [ ! -f "$f" ]; then
    fail "cursor file missing for sid $1"
  fi
  tr -d '[:space:]' < "$f"
}

# --------------------------------------------------------------- assertions

fail() {
  printf '%s\n' "$*" >> "$SCEN_ROOT/fail-reason"
  exit 1
}

expect_ok() { # <label> — assert the last engine invocation exited 0
  if [ "${HOOK_RC:-1}" -ne 0 ]; then
    local err=""
    if [ -n "${HOOK_ERR:-}" ]; then
      err=" — stderr: $(printf '%s' "$HOOK_ERR" | tail -2 | tr '\n' ' ')"
    fi
    fail "$1: comms.sh exited rc=$HOOK_RC$err"
  fi
}

assert_contains() { # <haystack> <needle> <label>
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3: expected output to contain '$2' (got: $(printf '%s' "$1" | head -c 200 | tr '\n' ' '))" ;;
  esac
}

assert_not_contains() { # <haystack> <needle> <label>
  case "$1" in
    *"$2"*) fail "$3: output must NOT contain '$2' (got: $(printf '%s' "$1" | head -c 200 | tr '\n' ' '))" ;;
    *) : ;;
  esac
}

assert_empty() { # <value> <label>
  if [ -n "$1" ]; then
    fail "$2: expected no output (got: $(printf '%s' "$1" | head -c 200 | tr '\n' ' '))"
  fi
}

assert_eq() { # <actual> <expected> <label>
  if [ "$1" != "$2" ]; then
    fail "$3: expected '$2', got '$1'"
  fi
}

assert_json() { # <json-string> <jq-expr> <label>
  if ! printf '%s' "$1" | jq -e "$2" > /dev/null 2>&1; then
    fail "$3: JSON assertion failed: $2 (input: $(printf '%s' "$1" | head -c 200 | tr '\n' ' '))"
  fi
}

assert_file_exists() { # <path> <label>
  if [ ! -e "$1" ]; then
    fail "$2: expected file to exist: $1"
  fi
}

assert_file_absent() { # <path> <label>
  if [ -e "$1" ]; then
    fail "$2: expected file to be absent: $1"
  fi
}

# assert_banner <text> <label> — the SPEC's exact protective banner wording
assert_banner() {
  assert_contains "$1" "[agent-comms]" "$2 (banner header)"
  assert_contains "$1" "NOT from the human operator" "$2 (banner disclaimer)"
  assert_contains "$1" "[agent-comms end]" "$2 (banner footer)"
}

# inflate_feed <file> <target-bytes> — append valid filler lines (rotation test)
inflate_feed() {
  python3 - "$1" "$2" << 'PY'
import sys
path, target = sys.argv[1], int(sys.argv[2])
line = ('{"v":1,"ts":1,"room":"filler","session_id":"filler","name":"filler",'
        '"pid":1,"branch":"x","worktree":"/x","kind":"overlap","files":[],"text":"filler"}\n')
with open(path, "a") as f:
    f.write(line * (target // len(line) + 1))
PY
}

# -------------------------------------------------------------- test driver

run_one() {
  local name="$1" rc t0 t1 reason
  if [ ! -f "$COMMS_BIN" ]; then
    echo "FAIL $name: bin/comms.sh not found at $COMMS_BIN (engine not built yet)"
    FAILED=$((FAILED + 1))
    return 0
  fi
  if [ ! -f "$SCENARIO_DIR/$name.sh" ]; then
    echo "FAIL $name: scenario file missing: test/scenarios/$name.sh"
    FAILED=$((FAILED + 1))
    return 0
  fi
  scenario_setup
  t0=$(now_wall_ms)
  (
    set -e
    . "$SCENARIO_DIR/$name.sh"
    scenario_run
  ) 2> "$SCEN_ROOT/scenario.err"
  rc=$?
  t1=$(now_wall_ms)
  if [ "$rc" -eq 0 ]; then
    echo "PASS $name ($((t1 - t0))ms)"
    PASSED=$((PASSED + 1))
  else
    reason=""
    if [ -f "$SCEN_ROOT/fail-reason" ]; then
      reason=$(head -1 "$SCEN_ROOT/fail-reason")
    fi
    if [ -z "$reason" ]; then
      reason="unexpected error (rc=$rc)"
      if [ -s "$SCEN_ROOT/scenario.err" ]; then
        reason="$reason: $(tail -1 "$SCEN_ROOT/scenario.err")"
      fi
    fi
    echo "FAIL $name: $reason"
    if [ -n "${HARNESS_VERBOSE:-}" ] && [ -s "$SCEN_ROOT/scenario.err" ]; then
      sed 's/^/    | /' "$SCEN_ROOT/scenario.err"
    fi
    FAILED=$((FAILED + 1))
  fi
  scenario_teardown
  return 0
}

main() {
  local to_run="$SCENARIOS" name found total

  if [ "$#" -gt 0 ]; then
    case "$1" in
      --list)
        for name in $SCENARIOS; do
          echo "$name"
        done
        exit 0
        ;;
      -h|--help)
        sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
      *)
        found=""
        for name in $SCENARIOS; do
          if [ "$name" = "$1" ]; then
            found=1
          fi
        done
        if [ -z "$found" ]; then
          echo "unknown scenario '$1'" >&2
          echo "available: $SCENARIOS" >&2
          exit 2
        fi
        to_run="$1"
        ;;
    esac
  fi

  local t missing=""
  for t in jq python3 uuidgen git awk; do
    if ! command -v "$t" > /dev/null 2>&1; then
      missing="$missing $t"
    fi
  done
  if [ -n "$missing" ]; then
    for name in $to_run; do
      echo "FAIL $name: required tool(s) missing:$missing"
    done
    echo "0 passed, harness prerequisites missing"
    exit 1
  fi

  if [ -f "$COMMS_BIN" ]; then
    echo "agent-comms harness — engine: $COMMS_BIN"
  else
    echo "agent-comms harness — engine: $COMMS_BIN (MISSING)"
  fi

  for name in $to_run; do
    run_one "$name"
  done

  total=$((PASSED + FAILED))
  echo "$total scenario(s): $PASSED passed, $FAILED failed"
  if [ "$FAILED" -ne 0 ]; then
    exit 1
  fi
  exit 0
}

main "$@"
