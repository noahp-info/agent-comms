# test/lib/v4.sh — shared helpers for the v4 transcript-mirror scenarios
# (SPEC "# v4 — Agent transcript mirror (IM window)").
#
# Sourced by each v4 scenario file ON TOP of the harness API (harness.sh) and
# lib/v2.sh (whose viewer_server_start pattern, http_request client, and
# assert_http_2xx this section reuses). Defines functions only; safe to source
# twice; never sourced by v1/v2/v3 scenarios. All writes stay inside $SCEN_ROOT
# — the fabricated projects dir is a throwaway mktemp path; the real
# ~/.claude/projects is NEVER read or written.
#
# Adds:
#   * make_projects_dir        export AC_PROJECTS_DIR to a fresh mktemp path —
#                              the fake `<projects>` root Claude Code would
#                              write session transcripts under
#   * slug_of_cwd <cwd>        SPEC slug: cwd with every non-[A-Za-z0-9] char
#                              replaced by '-' (e.g. /Users/NDP/temp/knowfirst
#                              -> -Users-NDP-temp-knowfirst)
#   * transcript_path <sid> <cwd>         <projects>/<slug>/<sid>.jsonl
#   * append_transcript <sid> <cwd> <json-line>   fabricate a transcript turn
#   * tx_user / tx_assistant_text / tx_assistant_tool / tx_tool_result /
#     tx_meta                  build one real-shape Claude Code JSONL record
#   * viewer_server_start_v4   viewer/server.py started EXACTLY like the v2
#                              helper, plus AC_PROJECTS_DIR in the env (the
#                              server is env-driven — serve.sh passes it the
#                              same way). Sets SERVER_PID/SERVER_PORT/SERVER_URL
#                              (stop via v2's viewer_server_stop)
#   * mirror_flag_file / mirror_on / mirror_off   the state-dir opt-in gate
#     ($COMMS_STATE_DIR/transcript-mirror.enabled) + its POST driver
#   * get_transcript <sid> [since]        GET /api/transcript sugar
#   * transcript_texts                    joined .lines[].text of the last body
#
# bash 3.2 / BSD userland compatible. python3 / jq stdlib only.

# v4 reuses v2's viewer-server launcher pattern, http client, and http asserts.
. "$HARNESS_DIR/lib/v2.sh"

# ---------------------------------------------------------------- projects dir

# make_projects_dir — a throwaway <projects> root for fabricated transcripts.
# Exported as AC_PROJECTS_DIR so viewer_server_start_v4 (and the server it
# launches) reads transcripts from HERE, never from the real ~/.claude/projects.
make_projects_dir() {
  AC_PROJECTS_DIR=$(mktemp -d "$SCEN_ROOT/projects.XXXXXX")
  # Resolve symlinks (macOS /var -> /private/var) so any path the server derives
  # matches what we compute in assertions.
  AC_PROJECTS_DIR=$(cd "$AC_PROJECTS_DIR" && pwd -P)
  export AC_PROJECTS_DIR
}

# slug_of_cwd <cwd> — SPEC: the session's cwd with every non-[A-Za-z0-9] char
# replaced by '-'. printf '%s' emits no trailing newline, so tr -c never sees
# one to translate.
slug_of_cwd() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9' '-'
}

# transcript_path <sid> <cwd> — <projects>/<slug>/<sid>.jsonl
transcript_path() {
  printf '%s/%s/%s.jsonl\n' "${AC_PROJECTS_DIR:?make_projects_dir first}" "$(slug_of_cwd "$2")" "$1"
}

# append_transcript <sid> <cwd> <json-line> — fabricate ONE transcript turn,
# creating the <slug> dir on demand. The JSON line is written verbatim.
append_transcript() {
  local p
  p=$(transcript_path "$1" "$2")
  mkdir -p "$(dirname "$p")"
  printf '%s\n' "$3" >> "$p"
}

# ---------------------------------------------------- Claude Code line shapes
# These mirror the real on-disk Claude Code session JSONL: a human prompt is a
# `user` record with STRING content; an assistant turn is an `assistant` record
# whose message.content is an array of text/tool_use blocks; a tool RESULT is a
# `user` record with a tool_result block; meta records use other top-level
# types (summary/system/…) and must be dropped by the parser.

tx_user() { # <text>
  jq -cn --arg t "$1" '{type:"user",message:{role:"user",content:$t},timestamp:"2026-08-09T10:00:00Z"}'
}

tx_assistant_text() { # <text>
  jq -cn --arg t "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$t}]},timestamp:"2026-08-09T10:00:01Z"}'
}

tx_assistant_tool() { # <tool-name> <raw-arg>
  jq -cn --arg n "$1" --arg a "$2" '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",id:"toolu_1",name:$n,input:{command:$a}}]},timestamp:"2026-08-09T10:00:02Z"}'
}

tx_tool_result() { # <raw-result-content>
  jq -cn --arg c "$1" '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:"toolu_1",content:$c}]},timestamp:"2026-08-09T10:00:03Z"}'
}

tx_meta() { # <marker> — a non-user/assistant record the parser must drop
  jq -cn --arg s "$1" '{type:"summary",summary:$s,leafUuid:"meta-leaf"}'
}

# ------------------------------------------------------------- viewer server

# viewer_server_start_v4 <room-key> [port]
# Same launch pattern as v2's viewer_server_start, with AC_PROJECTS_DIR added to
# the env (server.py is env-driven; serve.sh passes the projects root the same
# way). Sets SERVER_PID/SERVER_PORT/SERVER_URL; stop with viewer_server_stop.
# Degrades to a clean FAIL (never a crash) when server.py is not built yet.
viewer_server_start_v4() {
  # AC_SERVER_PY lets a stub-engine self-test point at a throwaway server; the
  # default is the real viewer/server.py, so normal runs are unaffected.
  local key="$1" sp="${AC_SERVER_PY:-$ROOT_DIR/viewer/server.py}" i=0
  if [ ! -f "$sp" ]; then
    fail "viewer/server.py does not exist yet — cannot exercise the transcript endpoints"
  fi
  SERVER_PORT="${2:-}"
  if [ -z "$SERVER_PORT" ]; then
    SERVER_PORT=$(free_port)
  fi
  (cd "$REPO" && AC_STATE_DIR="$COMMS_STATE_DIR" AC_ROOM="$key" \
    AC_SESSIONS_DIR="$COMMS_SESSIONS_DIR" AC_NAMES_FILE="$COMMS_NAMES_FILE" \
    AC_HTML="$ROOT_DIR/viewer/index.html" AC_PORT="$SERVER_PORT" \
    AC_PROJECTS_DIR="${AC_PROJECTS_DIR:-}" \
    AC_NO_OPEN=1 AC_COMMS_SH="$COMMS_BIN" \
    exec python3 "$sp") > "$SCEN_ROOT/server.log" 2>&1 &
  SERVER_PID=$!
  printf '%s\n' "$SERVER_PID" >> "$SCEN_ROOT/pids"
  # Startup budget scales with HARNESS_TIMING_SLACK (same as v2.sh): python3
  # cold-start on a shared CI runner can exceed a fixed 5s while the process is
  # alive but not yet bound. Base 10s local, ×slack on CI. Bounds only startup.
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

# ---------------------------------------------------------- mirror opt-in gate

# mirror_flag_file — SPEC gate: $COMMS_STATE_DIR/transcript-mirror.enabled
mirror_flag_file() {
  printf '%s/transcript-mirror.enabled\n' "$COMMS_STATE_DIR"
}

# mirror_on / mirror_off — drive POST /api/transcript-mirror {on:bool} (the
# Setup toggle). Server-enforced, same auth rule as other writes; a headerless
# loopback request is authorized.
mirror_on() {
  http_request POST /api/transcript-mirror --data '{"on":true}'
}
mirror_off() {
  http_request POST /api/transcript-mirror --data '{"on":false}'
}

# ------------------------------------------------------------ transcript reads

# get_transcript <sid> [since] — GET /api/transcript?sid=&since= sugar. Sets
# HTTP_STATUS / HTTP_BODY like every other http_request.
get_transcript() {
  http_request GET "/api/transcript?sid=$1&since=${2:-0}"
}

# transcript_texts — newline-joined .lines[].text of the last response body
# (empty string if the body has no lines / is not JSON).
transcript_texts() {
  printf '%s' "${HTTP_BODY:-}" | jq -r '[.lines[]?.text // empty] | join("\n")' 2>/dev/null || true
}

# transcript_next — .next byte offset of the last response body (0 if absent)
transcript_next() {
  printf '%s' "${HTTP_BODY:-}" | jq -r '.next // 0' 2>/dev/null || printf '0\n'
}
