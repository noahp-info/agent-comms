#!/usr/bin/env bash
#
# agent-comms viewer -- serve.sh (v2 launcher)
#
#   serve.sh [--room <key>] [--fixture] [--port <n>] [--no-open] [--resident]
#
# Launcher for the viewer/operator-console server (viewer/server.py).
# - Resolves the comms room from the current directory (or --room <key>).
# - --fixture seeds a throwaway demo room in a mktemp state root and serves that.
# - Probes ports 7787-7796 (first free) unless --port is given.
# - Writes viewer.json into the room dir; serves in the foreground until killed.
# - --resident detaches the server so it survives this shell (on-the-go access);
#   it is still stopped by `comms.sh kill` via viewer.json.
# - python3 stdlib only; no third-party dependencies; no network fetches.
#
# bash 3.2 / BSD userland compatible.

set -uo pipefail

if [ -n "${COMMS_DISABLED:-}" ]; then
  exit 0
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
HTML_FILE="$SCRIPT_DIR/index.html"
SERVER_PY="$SCRIPT_DIR/server.py"

usage() {
  cat <<'USAGE'
usage: serve.sh [--room <key>] [--fixture] [--port <n>] [--no-open] [--resident]

  --room <key>   serve an explicit room key instead of resolving from cwd
  --fixture      seed a throwaway demo room (mktemp) and serve that instead
  --port <n>     bind this exact port instead of probing 7787-7796
  --no-open      do not open the page in a browser
  --resident     keep the server running after this shell exits
                 (stop it with: comms.sh kill)
USAGE
}

ROOM=""
FIXTURE=0
PORT=""
NO_OPEN=0
RESIDENT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --room)
      [ $# -ge 2 ] || { echo "serve.sh: --room needs a value" >&2; exit 1; }
      ROOM="$2"; shift 2 ;;
    --fixture)
      FIXTURE=1; shift ;;
    --port)
      [ $# -ge 2 ] || { echo "serve.sh: --port needs a value" >&2; exit 1; }
      PORT="$2"; shift 2 ;;
    --no-open)
      NO_OPEN=1; shift ;;
    --resident)
      RESIDENT=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "serve.sh: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "$PORT" in
  ''|[0-9]*) : ;;
  *) echo "serve.sh: --port must be a number" >&2; exit 1 ;;
esac

if [ "$FIXTURE" -eq 1 ] && [ "$RESIDENT" -eq 1 ]; then
  echo "serve.sh: --resident cannot be combined with --fixture (fixture state is torn down when serve.sh exits)" >&2
  exit 1
fi

[ -f "$HTML_FILE" ] || { echo "serve.sh: missing $HTML_FILE" >&2; exit 1; }
[ -f "$SERVER_PY" ] || { echo "serve.sh: missing $SERVER_PY" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "serve.sh: python3 is required" >&2; exit 1; }

# Engine location, for the operator write endpoints (POST /api/say etc.).
# Repo layout: viewer/../bin/comms.sh; installed: scripts/comms-viewer/../comms.sh.
COMMS_SH=""
for c in "$SCRIPT_DIR/../bin/comms.sh" "$SCRIPT_DIR/../comms.sh"; do
  if [ -f "$c" ]; then
    COMMS_SH="$(cd "$(dirname "$c")" && pwd)/$(basename "$c")"
    break
  fi
done

STATE_DIR="${COMMS_STATE_DIR:-$HOME/.claude/.state/comms}"
SESSIONS_DIR="${COMMS_SESSIONS_DIR:-$HOME/.claude/sessions}"
NAMES_FILE="${COMMS_NAMES_FILE:-$HOME/.claude/.state/session-names.jsonl}"
NOW_MS="${COMMS_NOW_MS:-$(date +%s000)}"
# Claude Code transcript store (v4 transcript mirror). Overridable for tests.
PROJECTS_DIR="${AC_PROJECTS_DIR:-$HOME/.claude/projects}"

slugify() {
  printf '%s' "$1" | tr -c 'a-zA-Z0-9' '-' | tr -s '-' | sed -e 's/^-*//' -e 's/-*$//'
}

hash8() {
  printf '%s' "$1" | shasum -a 256 | cut -c1-8
}

# Room identity per SPEC: git-common-dir -> strip trailing /.git -> main repo root.
resolve_room_from_cwd() {
  local gcd root sp
  gcd=$(GIT_OPTIONAL_LOCKS=0 git -C "$PWD" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ -n "$gcd" ] || return 1
  case "$gcd" in
    */.git) root="${gcd%/.git}" ;;
    *)      root="$gcd" ;;
  esac
  case "$root" in
    */.git/*)
      sp=$(GIT_OPTIONAL_LOCKS=0 git -C "$PWD" rev-parse --show-superproject-working-tree 2>/dev/null)
      [ -n "$sp" ] && root="$sp"
      ;;
  esac
  ROOM="$(slugify "$(basename "$root")")-$(hash8 "$root")"
}

# ---------------------------------------------------------------- fixture ----

FIX_ROOT=""
FIX_PIDS=""
CHATTER_PID=""
MSGS=""
REPO_ROOT=""
SRV_PID=""
GOT_SIG=0

cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  [ -n "$CHATTER_PID" ] && kill "$CHATTER_PID" 2>/dev/null
  for p in $FIX_PIDS; do kill "$p" 2>/dev/null; done
  [ -n "$FIX_ROOT" ] && rm -rf "$FIX_ROOT"
}

# bash defers traps while a foreground child runs, so the server MUST be a
# background child we `wait` on: a trapped SIGTERM/SIGINT to serve.sh's own
# pid then interrupts the wait, we forward the signal to server.py, and the
# EXIT trap tears down the fixture. (bash 3.2 compatible.)
forward_signal() {
  GOT_SIG=1
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
}

# fmsg <ts> <sid> <name> <pid> <branch> <kind> <files_json> <text> [to_sid]
fmsg() {
  local to=""
  if [ -n "${9:-}" ]; then to=",\"to\":\"$9\""; fi
  printf '{"v":1,"ts":%s,"room":"%s","session_id":"%s","name":"%s","pid":%s,"branch":"%s","worktree":"%s","kind":"%s","files":%s,"text":"%s"%s}\n' \
    "$1" "$ROOM" "$2" "$3" "$4" "$5" "$REPO_ROOT" "$6" "$7" "$8" "$to" >> "$MSGS"
}

ago() { echo $((NOW_MS - $1 * 60000)); }

seed_fixture() {
  FIX_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-comms-fixture.XXXXXX") || exit 1
  # Physical path (no symlinks / doubled slashes) so every consumer -- the
  # server, comms.sh's cwd-cache, and subprocess $PWD -- sees one spelling.
  FIX_ROOT=$(cd "$FIX_ROOT" && pwd -P) || exit 1
  STATE_DIR="$FIX_ROOT/state"
  SESSIONS_DIR="$FIX_ROOT/sessions"
  NAMES_FILE="$FIX_ROOT/session-names.jsonl"
  REPO_ROOT="$FIX_ROOT/demo-app"
  ROOM="$(slugify "demo-app")-$(hash8 "$REPO_ROOT")"
  local room_dir="$STATE_DIR/$ROOM"
  mkdir -p "$REPO_ROOT" "$SESSIONS_DIR" "$room_dir/touches" "$room_dir/cursors" "$room_dir/warned" "$room_dir/archive"
  MSGS="$room_dir/messages.jsonl"

  printf '{"repo_root":"%s","room_key":"%s","created_at_ms":%s}\n' \
    "$REPO_ROOT" "$ROOM" "$((NOW_MS - 86400000))" > "$room_dir/room.json"
  printf '%s\t%s\t%s\t%s\n' "$REPO_ROOT" "$ROOM" "$REPO_ROOT" "$NOW_MS" > "$STATE_DIR/cwd-cache.tsv"

  # Four "live" sessions: harmless sleeps so pid liveness checks pass.
  sleep 86400 & local p1=$!
  sleep 86400 & local p2=$!
  sleep 86400 & local p3=$!
  sleep 86400 & local p4=$!
  FIX_PIDS="$p1 $p2 $p3 $p4"

  S1="a0000001-1111-4111-8111-000000000001"; N1="CodeSlinger77"; B1="feat/checkout-retry"; P1=$p1
  S2="a0000002-2222-4222-8222-000000000002"; N2="NightShiftOwl"; B2="fix/login-css";       P2=$p2
  S3="a0000003-3333-4333-8333-000000000003"; N3="MergeMaven";    B3="chore/dep-bumps";     P3=$p3
  S4="a0000004-4444-4444-8444-000000000004"; N4="PixelWrangler"; B4="feat/avatar-upload";  P4=$p4

  reg() { # pid sid name status
    printf '{"pid":%s,"sessionId":"%s","cwd":"%s","name":"%s","status":"%s","updatedAt":%s}\n' \
      "$1" "$2" "$REPO_ROOT" "$3" "$4" "$NOW_MS" > "$SESSIONS_DIR/$1.json"
  }
  reg "$P1" "$S1" "$N1" busy
  reg "$P2" "$S2" "$N2" busy
  reg "$P3" "$S3" "$N3" idle
  reg "$P4" "$S4" "$N4" busy

  {
    printf '{"session_id":"%s","name":"%s"}\n' "$S1" "$N1"
    printf '{"session_id":"%s","name":"%s"}\n' "$S2" "$N2"
    printf '{"session_id":"%s","name":"%s"}\n' "$S3" "$N3"
    printf '{"session_id":"%s","name":"%s"}\n' "$S4" "$N4"
  } > "$NAMES_FILE"

  # --- seeded history (joins, chatter, touches, a dm pair, one overlap warning)
  fmsg "$(ago 28)" "$S1" "$N1" "$P1" "$B1" join '[]' "joined the room"
  fmsg "$(ago 26)" "$S2" "$N2" "$P2" "$B2" join '[]' "joined the room"
  fmsg "$(ago 25)" "$S1" "$N1" "$P1" "$B1" say '[]' "morning - picking the checkout retry work back up. shout if you are anywhere near payments today"
  fmsg "$(ago 24)" "$S1" "$N1" "$P1" "$B1" touch '["src/checkout/retry.ts"]' "editing src/checkout/retry.ts"
  fmsg "$(ago 21)" "$S4" "$N4" "$P4" "$B4" join '[]' "joined the room"
  fmsg "$(ago 20)" "$S2" "$N2" "$P2" "$B2" say '["src/ui/login.css"]' "login button was clipping at 320px - taking the css fix"
  fmsg "$(ago 18)" "$S4" "$N4" "$P4" "$B4" touch '["src/profile/avatar-upload.ts"]' "editing src/profile/avatar-upload.ts"
  fmsg "$(ago 15)" "$S3" "$N3" "$P3" "$B3" join '[]' "joined the room"
  fmsg "$(ago 14)" "$S3" "$N3" "$P3" "$B3" status '[]' "stepping away - dependency bumps are queued, back in 20"
  fmsg "$(ago 12)" "$S2" "$N2" "$P2" "$B2" touch '["src/ui/login.css"]' "editing src/ui/login.css"
  fmsg "$(ago 10)" "$S4" "$N4" "$P4" "$B4" say '[]' "anyone know why the fixtures job is slow today?"
  fmsg "$(ago 9)"  "$S1" "$N1" "$P1" "$B1" say '[]' "it re-downloads the seed db every run - there is a ticket to cache it"
  fmsg "$(ago 7)"  "$S2" "$N2" "$P2" "$B2" dm '["src/checkout/checkout.css"]' "heads up - the button fix also needs a one-line change in src/checkout/checkout.css. ok if I take it?" "$S1"
  fmsg "$(ago 6)"  "$S1" "$N1" "$P1" "$B1" dm '[]' "go ahead - I am only in retry.ts right now" "$S2"
  fmsg "$(ago 4)"  "$S4" "$N4" "$P4" "$B4" overlap '["src/checkout/retry.ts"]' "pre-edit warning shown: CodeSlinger77 (feat/checkout-retry) touched src/checkout/retry.ts 3 minutes ago - coordinate before editing"
  fmsg "$(ago 2)"  "$S1" "$N1" "$P1" "$B1" touch '["src/checkout/retry.ts"]' "editing src/checkout/retry.ts"
  fmsg "$(ago 1)"  "$S2" "$N2" "$P2" "$B2" say '["src/ui/login.css"]' "css fix is in - running the visual diff now"

  printf '%s\t%s\n' "$(ago 24)" "src/checkout/retry.ts"        >  "$room_dir/touches/$S1.tsv"
  printf '%s\t%s\n' "$(ago 2)"  "src/checkout/retry.ts"        >> "$room_dir/touches/$S1.tsv"
  printf '%s\t%s\n' "$(ago 12)" "src/ui/login.css"             >  "$room_dir/touches/$S2.tsv"
  printf '%s\t%s\n' "$(ago 18)" "src/profile/avatar-upload.ts" >  "$room_dir/touches/$S4.tsv"

  # --- ongoing chatter so the live poll has something to show
  chatter_loop() {
    local i=0 t
    while :; do
      sleep 9
      t=$(date +%s000)
      case $((i % 8)) in
        0) fmsg "$t" "$S1" "$N1" "$P1" "$B1" say '[]' "retry backoff is now capped at 30s, tests updated" ;;
        1) fmsg "$t" "$S4" "$N4" "$P4" "$B4" touch '["src/profile/avatar-upload.ts"]' "editing src/profile/avatar-upload.ts" ;;
        2) fmsg "$t" "$S2" "$N2" "$P2" "$B2" say '[]' "visual diff came back clean" ;;
        3) fmsg "$t" "$S4" "$N4" "$P4" "$B4" dm '[]' "did your retry work move the checkout fixtures? mine just went stale" "$S1" ;;
        4) fmsg "$t" "$S1" "$N1" "$P1" "$B1" say '["src/checkout/retry.ts"]' "yes - regenerate them, the seed changed in retry.ts" ;;
        5) fmsg "$t" "$S2" "$N2" "$P2" "$B2" overlap '["src/checkout/checkout.css"]' "pre-edit warning shown: CodeSlinger77 (feat/checkout-retry) touched src/checkout/checkout.css 12 minutes ago - coordinate before editing" ;;
        6) fmsg "$t" "$S1" "$N1" "$P1" "$B1" say '[]' "rebasing on the default branch before I forget" ;;
        7) fmsg "$t" "$S4" "$N4" "$P4" "$B4" say '[]' "fixtures job is fast again after clearing its cache" ;;
      esac
      i=$((i + 1))
    done
  }
  chatter_loop &
  CHATTER_PID=$!
}

# ------------------------------------------------------------------- main ----

if [ "$FIXTURE" -eq 1 ]; then
  trap forward_signal INT TERM
  trap cleanup EXIT
  seed_fixture
else
  if [ -z "$ROOM" ]; then
    resolve_room_from_cwd || { echo "serve.sh: not inside a git repository (use --room <key> or --fixture)" >&2; exit 1; }
  fi
  if [ ! -d "$STATE_DIR/$ROOM" ]; then
    echo "serve.sh: no comms state for room '$ROOM' under $STATE_DIR (has any session joined yet?)" >&2
    exit 1
  fi
fi

export AC_STATE_DIR="$STATE_DIR"
export AC_ROOM="$ROOM"
export AC_SESSIONS_DIR="$SESSIONS_DIR"
export AC_NAMES_FILE="$NAMES_FILE"
export AC_HTML="$HTML_FILE"
export AC_PORT="$PORT"
export AC_NO_OPEN="$NO_OPEN"
export AC_FIXTURE="$FIXTURE"
export AC_COMMS_SH="$COMMS_SH"
export AC_PROJECTS_DIR="$PROJECTS_DIR"

# Console key. Generated HERE rather than inside server.py because --resident
# detaches the server: serve.sh must know the key to print (and open) the keyed
# URL, and the server's stdout is gone by then. server.py mints its own if this
# is unset, so a directly-launched server still works.
#
# Passing it through the environment means a same-user process can read it out
# of the server's env. That is consistent with the rest of the model — same-user
# is already inside the trust boundary — and it does not weaken what this key is
# for: a funnel/TCP-fronted REMOTE request cannot read a local process's
# environment, so the fail-open it closes stays closed. Do not treat it as a
# barrier against local processes.
AC_CONSOLE_KEY=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))' 2>/dev/null) || AC_CONSOLE_KEY=""
export AC_CONSOLE_KEY

if [ "$RESIDENT" -eq 1 ]; then
  # Detached mode: the server outlives this shell. It writes viewer.json with
  # its own pid, so `comms.sh kill` still stops it. The server never opens the
  # browser itself (stdout is discarded); we open once it is up.
  export AC_NO_OPEN=1
  nohup python3 "$SERVER_PY" >/dev/null 2>&1 &
  SRV_PID=$!
  disown 2>/dev/null || true

  VJ="$STATE_DIR/$ROOM/viewer.json"
  PORT_FOUND=""
  i=0
  # 20s base. The old 10s cap declared a healthy server dead on slow or loaded
  # hardware: python3 cold-start plus the bind can take well over ten seconds,
  # and this poll spins only until the server writes viewer.json, so a generous
  # ceiling costs nothing in the normal case. AC_STARTUP_SLACK multiplies it for
  # shared CI runners.
  RESIDENT_TRIES=$(( 100 * ${AC_STARTUP_SLACK:-1} ))
  case "$RESIDENT_TRIES" in ''|*[!0-9]*|0) RESIDENT_TRIES=100 ;; esac
  while [ "$i" -lt "$RESIDENT_TRIES" ]; do
    PORT_FOUND=$(AC_VJ="$VJ" AC_SRV_PID="$SRV_PID" python3 -c 'import json,os
try:
    v = json.load(open(os.environ["AC_VJ"]))
    print(v["port"] if int(v.get("pid") or 0) == int(os.environ["AC_SRV_PID"]) else "")
except Exception:
    print("")' 2>/dev/null)
    [ -n "$PORT_FOUND" ] && break
    kill -0 "$SRV_PID" 2>/dev/null || break
    sleep 0.2
    i=$((i + 1))
  done

  if [ -z "$PORT_FOUND" ]; then
    echo "serve.sh: resident server failed to start (is the port range 7787-7796 free?)" >&2
    kill "$SRV_PID" 2>/dev/null
    exit 1
  fi

  URL="http://localhost:$PORT_FOUND"
  # The keyed URL is what a browser must open when tailnet fronting is
  # configured. Printed in full so a manually-opened tab has it too — a resident
  # server has no stdout left to ask.
  if [ -n "$AC_CONSOLE_KEY" ]; then
    URL="$URL/#k=$AC_CONSOLE_KEY"
  fi
  echo "[agent-comms] resident viewer for room $ROOM -> $URL  (pid $SRV_PID; stop with: comms.sh kill)"
  if [ "$NO_OPEN" -eq 0 ]; then
    if [ "$(uname)" = "Darwin" ]; then
      open "$URL" 2>/dev/null || true
    else
      python3 -c 'import sys, webbrowser; webbrowser.open(sys.argv[1])' "$URL" 2>/dev/null || true
    fi
  fi
  exit 0
fi

# Foreground: serve until killed (ctrl-c, SIGTERM/SIGINT to either pid, or
# `comms.sh kill` via viewer.json).
if [ "$FIXTURE" -eq 1 ]; then
  # Fixture teardown must run, so serve.sh stays alive: run the server as a
  # background child and wait. Signals to serve.sh's pid interrupt the wait,
  # forward_signal relays them to the child, and the loop re-waits until the
  # child has actually exited; then the EXIT trap removes the mktemp root.
  python3 "$SERVER_PY" &
  SRV_PID=$!
  # Close the race where a signal landed before the child pid was recorded.
  [ "$GOT_SIG" -eq 1 ] && kill "$SRV_PID" 2>/dev/null
  RC=0
  while :; do
    wait "$SRV_PID"
    RC=$?
    kill -0 "$SRV_PID" 2>/dev/null || break
  done
  SRV_PID=""
  exit "$RC"
else
  # No fixture state to tear down: exec so serve.sh's pid IS the server's pid
  # and every signal (ctrl-c, kill, comms.sh kill) reaches server.py directly;
  # server.py handles SIGINT/SIGTERM and removes viewer.json itself.
  exec python3 "$SERVER_PY"
fi
