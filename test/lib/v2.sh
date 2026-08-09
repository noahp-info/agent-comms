# test/lib/v2.sh — shared helpers for the v2 scenarios (SPEC "# v2" section).
#
# Sourced by each v2 scenario file ON TOP of the harness API (harness.sh).
# Never sourced by v1 scenarios; defines functions only, safe to source twice.
#
# Adds:
#   * hook_stop            Stop-hook envelope sugar (stop_hook_active flag)
#   * op_steer             operator-shell steer producer (no CLAUDE_SESSION_ID)
#   * steer_inbox_file     path of steer/<sid|room>.jsonl in the room dir
#   * awaiting_count       count of a sid's awaiting-input status records
#   * assert_operator_banner   the SPEC's exact AUTHORITATIVE steer banner
#   * assert_before        ordering assert (steers prepend ahead of chatter)
#   * make_curl_shim       fake `curl` on PATH: records argv, then sleeps —
#                          proves fire-and-forget and blocks real network use
#   * make_tailscale_shim  fake `tailscale` on PATH (tailscale is NEVER
#                          installed on this machine; tests must not miss it)
#   * viewer_server_start/_stop + http_request/assert_http_2xx — run
#     viewer/server.py against the scenario's mktemp room on a free loopback
#     port and talk to it via a python3-stdlib client (no curl, no pipes)
#   * wait_for_contains / wait_for_count — bounded polls for async effects
#
# bash 3.2 / BSD userland compatible. All writes stay inside $SCEN_ROOT.

# ---------------------------------------------------------------- hooks/verbs

# hook_stop <sid> <cwd> [stop_hook_active: true|false (default false)]
hook_stop() {
  local act="${3:-false}"
  hook "$1" "$2" hook-stop "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":$act}"
}

# op_steer <cwd> <target-sid|--room> <text>
# The operator-shell producer: `comms.sh steer` run WITHOUT CLAUDE_SESSION_ID,
# exactly as the human operator would from their own shell. This is one of the
# only two legitimate steer producers (the other is the viewer server).
op_steer() {
  local cwd="$1"
  shift
  RUN_SID="" RUN_CWD="$cwd" run_comms - steer "$@"
}

# ------------------------------------------------------------------- state

# steer_inbox_file <sid|room> — SPEC: steer/<sid>.jsonl (steer/room.jsonl)
steer_inbox_file() {
  local d
  d=$(room_dir) || exit 1
  printf '%s/steer/%s.jsonl\n' "$d" "$1"
}

# awaiting_count <sid> — this sid's "at a stopping point — awaiting input"
# status records in the feed
awaiting_count() {
  feed_count ".kind == \"status\" and .session_id == \"$1\" and (.text | contains(\"awaiting input\"))"
}

room_key() {
  local d
  d=$(room_dir) || exit 1
  jq -r '.room_key // empty' "$d/room.json"
}

# --------------------------------------------------------------- assertions

# assert_operator_banner <text> <label> — SPEC's steer banner, which (unlike
# the v1 banner) IS authoritative operator guidance.
assert_operator_banner() {
  assert_contains "$1" "[agent-comms:operator]" "$2 (operator banner header)"
  assert_contains "$1" "Note from the human operator" "$2 (operator banner wording)"
  assert_contains "$1" "[agent-comms:operator end]" "$2 (operator banner footer)"
}

# assert_before <haystack> <first> <second> <label> — both substrings must be
# present and <first> must appear before <second> (prepend semantics).
assert_before() {
  assert_contains "$1" "$2" "$4 (first text present)"
  assert_contains "$1" "$3" "$4 (second text present)"
  local p1="${1%%"$2"*}" p2="${1%%"$3"*}"
  if [ "${#p1}" -ge "${#p2}" ]; then
    fail "$4: expected '$2' to appear BEFORE '$3'"
  fi
}

assert_http_2xx() { # <label> — asserts on the last http_request
  case "${HTTP_STATUS:-000}" in
    2*) : ;;
    *) fail "$1: expected HTTP 2xx, got ${HTTP_STATUS:-000} (body: $(printf '%s' "${HTTP_BODY:-}" | head -c 200 | tr '\n' ' '))" ;;
  esac
}

# ------------------------------------------------------------- PATH shims

# make_curl_shim [sleep-seconds] — put a fake `curl` first on PATH. It logs
# its full argv (one line per invocation) to $CURL_LOG, then sleeps, then
# exits 0. The sleep makes any implementation that WAITS for curl blow its
# wall-time budget, and no real network request can ever fire.
make_curl_shim() {
  local slp="${1:-0}"
  CURL_LOG="$SCEN_ROOT/curl-invocations.log"
  mkdir -p "$SCEN_ROOT/shim-curl"
  cat > "$SCEN_ROOT/shim-curl/curl" << EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CURL_LOG"
sleep $slp
exit 0
EOF
  chmod +x "$SCEN_ROOT/shim-curl/curl"
  PATH="$SCEN_ROOT/shim-curl:$PATH"
  export PATH
}

# make_tailscale_shim <logged-in|logged-out> [login]
# tailscale is NOT installed on this machine and must never be — this shim
# guarantees anything that shells out to `tailscale` gets a deterministic
# fake instead of a miss (or, worse, a real binary). Logs argv to
# $TAILSCALE_LOG.
make_tailscale_shim() {
  local mode="$1" login="${2:-operator@tail.example.com}"
  TAILSCALE_LOG="$SCEN_ROOT/tailscale-invocations.log"
  mkdir -p "$SCEN_ROOT/shim-ts"
  if [ "$mode" = "logged-in" ]; then
    cat > "$SCEN_ROOT/shim-ts/tailscale" << EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TAILSCALE_LOG"
case "\${1:-}" in
  status)
    printf '%s\n' '{"BackendState":"Running","Self":{"UserID":100,"HostName":"harness-fake"},"User":{"100":{"LoginName":"$login"}},"CurrentTailnet":{"Name":"example.ts.net"}}'
    exit 0
    ;;
  serve) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  else
    cat > "$SCEN_ROOT/shim-ts/tailscale" << EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TAILSCALE_LOG"
echo "Logged out." >&2
exit 1
EOF
  fi
  chmod +x "$SCEN_ROOT/shim-ts/tailscale"
  PATH="$SCEN_ROOT/shim-ts:$PATH"
  export PATH
}

# ------------------------------------------------------------ async polling

# wait_for_contains <file> <needle> <max-tenths-of-seconds> <label>
wait_for_contains() {
  local i=0
  while [ "$i" -lt "$3" ]; do
    if [ -f "$1" ] && grep -F -q -- "$2" "$1" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  fail "$4: '$2' never appeared in $1 within $(($3 / 10))s"
}

# wait_for_count <file> <needle> <count> <max-tenths> <label>
wait_for_count() {
  local i=0 c=0
  while [ "$i" -lt "$4" ]; do
    c=$(grep -c -F -- "$2" "$1" 2>/dev/null || true)
    case "$c" in '' | *[!0-9]*) c=0 ;; esac
    if [ "$c" -ge "$3" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  fail "$5: expected >=$3 occurrences of '$2' in $1, got $c"
}

# ------------------------------------------------------------ viewer server

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

# viewer_server_start <room-key> [port]
# Starts viewer/server.py (python3 stdlib HTTP server per SPEC v2) against
# the scenario's mktemp state on a free loopback port via the AC_* env
# contract serve.sh uses (server.py is env-driven, not flag-driven). Sets
# SERVER_PID/SERVER_PORT/SERVER_URL. Degrades to a clean FAIL (never a
# crash) when server.py is not built yet.
viewer_server_start() {
  local key="$1" sp="$ROOT_DIR/viewer/server.py" i=0
  if [ ! -f "$sp" ]; then
    fail "viewer/server.py does not exist yet (viewer v2 piece not landed) — cannot exercise the endpoint auth rule"
  fi
  SERVER_PORT="${2:-}"
  if [ -z "$SERVER_PORT" ]; then
    SERVER_PORT=$(free_port)
  fi
  (cd "$REPO" && AC_STATE_DIR="$COMMS_STATE_DIR" AC_ROOM="$key" \
    AC_SESSIONS_DIR="$COMMS_SESSIONS_DIR" AC_NAMES_FILE="$COMMS_NAMES_FILE" \
    AC_HTML="$ROOT_DIR/viewer/index.html" AC_PORT="$SERVER_PORT" \
    AC_NO_OPEN=1 AC_COMMS_SH="$COMMS_BIN" \
    exec python3 "$sp") > "$SCEN_ROOT/server.log" 2>&1 &
  SERVER_PID=$!
  printf '%s\n' "$SERVER_PID" >> "$SCEN_ROOT/pids"
  # Startup budget scales with HARNESS_TIMING_SLACK: python3 cold-start on a
  # shared CI runner can take several seconds (the process is alive but not yet
  # bound). Base 10s local, ×slack on CI. This bounds only startup, not the
  # per-hook wall-time assertions.
  local maxwait=$(( 100 * ${HARNESS_TIMING_SLACK:-1} ))
  case "$maxwait" in *[!0-9]*|''|0) maxwait=100 ;; esac
  while [ "$i" -lt "$maxwait" ]; do
    if python3 -c "import socket,sys
s=socket.socket(); s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1',$SERVER_PORT))==0 else 1)" 2>/dev/null; then
      SERVER_URL="http://127.0.0.1:$SERVER_PORT"
      return 0
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      fail "viewer/server.py exited during startup: $(tail -2 "$SCEN_ROOT/server.log" 2>/dev/null | tr '\n' ' ')"
    fi
    sleep 0.1
    i=$((i + 1))
  done
  fail "viewer/server.py never started listening on 127.0.0.1:$SERVER_PORT within $((maxwait / 10))s: $(tail -2 "$SCEN_ROOT/server.log" 2>/dev/null | tr '\n' ' ')"
}

viewer_server_stop() {
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}

# http_request <METHOD> <path> [--header 'K: V']... [--data '<json>']
# python3-stdlib client (test/lib/httpreq.py) — no curl, nothing piped.
# Sets HTTP_STATUS (000 on transport failure) and HTTP_BODY.
http_request() {
  local method="$1" path="$2" rc=0 out
  shift 2
  out=$(python3 "$HARNESS_DIR/lib/httpreq.py" "$method" "$SERVER_URL$path" "$@" 2> "$SCEN_ROOT/http.err") || rc=$?
  if [ "$rc" -ne 0 ]; then
    HTTP_STATUS="000"
    HTTP_BODY=$(cat "$SCEN_ROOT/http.err" 2>/dev/null || true)
    return 0
  fi
  HTTP_STATUS=$(printf '%s\n' "$out" | head -1 | tr -d '[:space:]')
  HTTP_BODY=$(printf '%s\n' "$out" | sed 1d)
}
