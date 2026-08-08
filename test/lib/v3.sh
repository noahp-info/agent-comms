# test/lib/v3.sh — shared helpers for the v3 deploy-coordination scenarios
# (SPEC "# v3 — Deploy/merge coordination + volume control", section (A)).
#
# Sourced by each v3 scenario file ON TOP of the harness API (harness.sh),
# exactly like lib/v2.sh. Defines functions only; safe to source twice; never
# sourced by v1/v2 scenarios. All writes stay inside $SCEN_ROOT.
#
# Adds:
#   * hook_bash_pre / hook_bash_post   Bash-hook envelope sugar. The command is
#                                      FABRICATED into .tool_input.command — the
#                                      engine only PARSES the string; a real
#                                      git/terraform/gh command is NEVER executed
#                                      by these tests.
#   * deploys_dir / deploy_marker_count / deploy_markers_cat / marker_count
#                                      inspect the per-target in-progress markers
#                                      (deploys/<target-hash>.jsonl)
#   * assert_feed_ge / assert_feed_eq  feed-record count assertions (the SPEC
#                                      read discipline: torn lines dropped)
#
# bash 3.2 / BSD userland compatible.

# ---------------------------------------------------------------- hooks

# hook_bash_pre <sid> <cwd> <command>
# PreToolUse Bash envelope. The command payload is fabricated text; the engine
# parses .tool_input.command and never runs it.
hook_bash_pre() {
  hook "$1" "$2" hook-bash-pre \
    "$(jq -cn --arg c "$3" '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}}')"
}

# hook_bash_post <sid> <cwd> <command>
# PostToolUse Bash envelope (the Bash tool has "finished"); closes the start.
hook_bash_post() {
  hook "$1" "$2" hook-bash-post \
    "$(jq -cn --arg c "$3" '{hook_event_name:"PostToolUse", tool_name:"Bash", tool_input:{command:$c}, tool_response:{success:true}}')"
}

# ---------------------------------------------------------------- markers

# deploys_dir — the room's in-progress marker directory (fails if no room yet)
deploys_dir() {
  local d
  d=$(room_dir) || exit 1
  printf '%s/deploys\n' "$d"
}

# deploy_marker_count — number of per-target marker FILES under deploys/
deploy_marker_count() {
  local dd f n=0
  dd=$(deploys_dir) || exit 1
  if [ -d "$dd" ]; then
    for f in "$dd"/*.jsonl; do
      [ -f "$f" ] && n=$((n + 1))
    done
  fi
  printf '%s\n' "$n"
}

# deploy_markers_cat — concatenate every marker's JSONL lines (empty if none)
deploy_markers_cat() {
  local dd f
  dd=$(deploys_dir) || return 0
  if [ -d "$dd" ]; then
    for f in "$dd"/*.jsonl; do
      [ -f "$f" ] && cat "$f"
    done
  fi
}

# marker_count <jq-select-body> — count marker records matching the filter,
# torn lines dropped (same discipline as feed_count).
marker_count() {
  local dd
  dd=$(deploys_dir) || exit 1
  if [ ! -d "$dd" ]; then
    printf '0\n'
    return 0
  fi
  cat "$dd"/*.jsonl 2>/dev/null \
    | jq -Rn "[inputs | fromjson? // empty | select($1)] | length"
}

# ---------------------------------------------------------------- assertions

# assert_feed_ge <jq-select-body> <min> <label>
assert_feed_ge() {
  local n
  n=$(feed_count "$1") || exit 1
  if [ "$n" -lt "$2" ]; then
    fail "$3: expected >=$2 feed record(s) matching [$1], found $n"
  fi
}

# assert_feed_eq <jq-select-body> <exact> <label>
assert_feed_eq() {
  local n
  n=$(feed_count "$1") || exit 1
  if [ "$n" -ne "$2" ]; then
    fail "$3: expected exactly $2 feed record(s) matching [$1], found $n"
  fi
}

# assert_marker_ge <jq-select-body> <min> <label>
assert_marker_ge() {
  local n
  n=$(marker_count "$1") || exit 1
  if [ "$n" -lt "$2" ]; then
    fail "$3: expected >=$2 marker record(s) matching [$1], found $n"
  fi
}

# assert_no_jq_fork <sid> <cwd> <command> <label>
# The fast-reject invariant: hook-bash-pre on a NON-deploy command must reject in
# the pure-bash screen and NEVER fork jq (parse_bash_payload is the first jq fork
# and lives PAST the screen). This is the mutation-proof guard the loose room-I/O
# and wall-time checks cannot provide: a redundant deploy_match gate keeps room
# I/O at zero even with the screen disabled, but disabling the screen still forks
# jq to parse the payload — which this catches. Prepends a counting jq shim to
# PATH and drives the engine directly (the envelope is built with the real jq
# BEFORE the shim is in scope, so only the engine's own forks are counted).
assert_no_jq_fork() {
  local sid="$1" cwd="$2" cmd="$3" label="$4"
  local real payload shim log
  real=$(command -v jq) || fail "$label: jq not found for fork-count guard"
  payload=$(jq -cn --arg c "$cmd" --arg sid "$sid" --arg cwd "$cwd" \
    '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},session_id:$sid,cwd:$cwd}') \
    || fail "$label: could not build fork-count payload"
  shim="$SCEN_ROOT/jqshim"
  log="$SCEN_ROOT/jqforks.log"
  mkdir -p "$shim"
  { printf '#!/bin/sh\n'; printf 'printf x >> "%s"\n' "$log"; printf 'exec "%s" "$@"\n' "$real"; } > "$shim/jq"
  chmod +x "$shim/jq"
  : > "$log"
  ( cd "$cwd" && printf '%s' "$payload" | PATH="$shim:$PATH" bash "$COMMS_BIN" hook-bash-pre >/dev/null 2>&1 ) || true
  local n
  n=$(wc -c < "$log" 2>/dev/null | tr -d ' '); n=${n:-0}
  if [ "$n" -ne 0 ]; then
    fail "$label: fast-reject forked jq $n time(s) on a non-deploy command — the pure-bash screen must gate before any jq parse (hottest-hook invariant)"
  fi
}
