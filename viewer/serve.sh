#!/usr/bin/env bash
#
# agent-comms viewer -- serve.sh
#
#   serve.sh [--room <key>] [--fixture] [--port <n>] [--no-open]
#
# Ephemeral HTTP server for the retro live-feed viewer (viewer/index.html).
# - Resolves the comms room from the current directory (or --room <key>).
# - --fixture seeds a throwaway demo room in a mktemp state root and serves that.
# - Probes ports 7787-7796 (first free) unless --port is given.
# - Writes viewer.json into the room dir; serves in the foreground until killed.
# - python3 stdlib only; no third-party dependencies; no network fetches.
#
# bash 3.2 / BSD userland compatible. Read-only against real room state
# (the only write is viewer.json inside the room's own state dir).

set -uo pipefail

if [ -n "${COMMS_DISABLED:-}" ]; then
  exit 0
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
HTML_FILE="$SCRIPT_DIR/index.html"

usage() {
  cat <<'USAGE'
usage: serve.sh [--room <key>] [--fixture] [--port <n>] [--no-open]

  --room <key>   serve an explicit room key instead of resolving from cwd
  --fixture      seed a throwaway demo room (mktemp) and serve that instead
  --port <n>     bind this exact port instead of probing 7787-7796
  --no-open      do not open the page in a browser
USAGE
}

ROOM=""
FIXTURE=0
PORT=""
NO_OPEN=0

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

[ -f "$HTML_FILE" ] || { echo "serve.sh: missing $HTML_FILE" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "serve.sh: python3 is required" >&2; exit 1; }

STATE_DIR="${COMMS_STATE_DIR:-$HOME/.claude/.state/comms}"
SESSIONS_DIR="${COMMS_SESSIONS_DIR:-$HOME/.claude/sessions}"
NAMES_FILE="${COMMS_NAMES_FILE:-$HOME/.claude/.state/session-names.jsonl}"
NOW_MS="${COMMS_NOW_MS:-$(date +%s000)}"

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

cleanup() {
  [ -n "$CHATTER_PID" ] && kill "$CHATTER_PID" 2>/dev/null
  for p in $FIX_PIDS; do kill "$p" 2>/dev/null; done
  [ -n "$FIX_ROOT" ] && rm -rf "$FIX_ROOT"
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
  trap cleanup EXIT INT TERM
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

python3 - <<'PYEOF'
import json
import os
import subprocess
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_DIR = os.environ["AC_STATE_DIR"]
ROOM = os.environ["AC_ROOM"]
SESSIONS_DIR = os.environ["AC_SESSIONS_DIR"]
NAMES_FILE = os.environ["AC_NAMES_FILE"]
HTML_FILE = os.environ["AC_HTML"]
REQ_PORT = os.environ.get("AC_PORT", "")
NO_OPEN = os.environ.get("AC_NO_OPEN") == "1"

ROOM_DIR = os.path.join(STATE_DIR, ROOM)
MSGS = os.path.join(ROOM_DIR, "messages.jsonl")
CACHE = os.path.join(STATE_DIR, "cwd-cache.tsv")


def read_json_file(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return json.load(f)
    except Exception:
        return None


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except Exception:
        return False


def load_names():
    names = {}
    try:
        with open(NAMES_FILE, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                sid = o.get("session_id") or o.get("sessionId")
                if sid and o.get("name"):
                    names[sid] = o["name"]
    except OSError:
        pass
    return names


def cwd_room(cwd, repo_root):
    """Resolve a session cwd to a room key: cwd-cache first, repo-root prefix second."""
    try:
        with open(CACHE, encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 2 and parts[0] == cwd:
                    return parts[1]
    except OSError:
        pass
    if repo_root:
        rr = repo_root.rstrip("/")
        if cwd == rr or cwd.startswith(rr + "/"):
            return ROOM
    return None


def branch_map():
    """sid -> last seen branch, from the tail of the feed (read-only, bounded)."""
    m = {}
    try:
        size = os.path.getsize(MSGS)
        with open(MSGS, "rb") as f:
            if size > 524288:
                f.seek(size - 524288)
                f.readline()  # drop partial line
            for raw in f:
                try:
                    o = json.loads(raw)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("session_id") and o.get("branch"):
                    m[o["session_id"]] = o["branch"]
    except OSError:
        pass
    return m


def roster():
    room = read_json_file(os.path.join(ROOM_DIR, "room.json")) or {}
    repo_root = room.get("repo_root", "")
    names = load_names()
    branches = branch_map()
    out = []
    try:
        entries = sorted(os.listdir(SESSIONS_DIR))
    except OSError:
        entries = []
    for fn in entries:
        if not fn.endswith(".json"):
            continue
        o = read_json_file(os.path.join(SESSIONS_DIR, fn))
        if not isinstance(o, dict):
            continue
        try:
            pid = int(o.get("pid") or fn[:-5])
        except (TypeError, ValueError):
            continue
        if not pid_alive(pid):
            continue
        cwd = o.get("cwd") or ""
        if cwd_room(cwd, repo_root) != ROOM:
            continue
        sid = o.get("sessionId") or o.get("session_id") or ""
        status = o.get("status") if o.get("status") in ("busy", "idle") else "busy"
        name = names.get(sid) or o.get("name") or ("sid:" + sid[:8] if sid else "pid:%d" % pid)
        out.append({
            "name": name,
            "branch": branches.get(sid, ""),
            "status": status,
            "session_id": sid,
            "pid": pid,
        })
    out.sort(key=lambda s: (s["status"] != "busy", s["name"].lower()))
    return out


def messages(since):
    resp = {"next": 0, "rotated": False, "lines": []}
    try:
        size = os.path.getsize(MSGS)
    except OSError:
        return resp
    if since < 0:
        since = 0
    if since > size:
        resp["rotated"] = True
        since = 0
    start = since
    CAP = 2 * 1024 * 1024
    skip_partial = False
    if size - start > CAP:
        start = size - CAP
        skip_partial = True
    try:
        with open(MSGS, "rb") as f:
            f.seek(start)
            if skip_partial:
                start += len(f.readline())
            buf = f.read(size - start)
    except OSError:
        resp["next"] = since
        return resp
    lines = []
    pos = 0
    while True:
        nl = buf.find(b"\n", pos)
        if nl == -1:
            break  # trailing partial (torn) line: leave for next poll
        raw = buf[pos:nl]
        pos = nl + 1
        try:
            o = json.loads(raw)
            if isinstance(o, dict):
                lines.append(o)
        except Exception:
            pass  # torn/corrupt line: silently dropped
    resp["next"] = start + pos
    resp["lines"] = lines
    return resp


class Handler(BaseHTTPRequestHandler):
    server_version = "agent-comms-viewer/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj):
        self._send(200, "application/json; charset=utf-8", json.dumps(obj).encode("utf-8"))

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        try:
            if url.path in ("/", "/index.html"):
                with open(HTML_FILE, "rb") as f:
                    self._send(200, "text/html; charset=utf-8", f.read())
            elif url.path == "/api/room":
                room = read_json_file(os.path.join(ROOM_DIR, "room.json")) or {"room_key": ROOM}
                flags = {
                    "paused": os.path.exists(os.path.join(ROOM_DIR, "paused")),
                    "paused_sids": [],
                    "muted_sids": [],
                }
                try:
                    fns = os.listdir(ROOM_DIR)
                except OSError:
                    fns = []
                for fn in fns:
                    if fn.startswith("pause-"):
                        flags["paused_sids"].append(fn[len("pause-"):])
                    elif fn.startswith("muted-"):
                        flags["muted_sids"].append(fn[len("muted-"):])
                out = dict(room)
                out["flags"] = flags
                self._json(out)
            elif url.path == "/api/roster":
                self._json(roster())
            elif url.path == "/api/messages":
                q = urllib.parse.parse_qs(url.query)
                try:
                    since = int(q.get("since", ["0"])[0])
                except ValueError:
                    since = 0
                self._json(messages(since))
            else:
                self._send(404, "text/plain; charset=utf-8", b"not found")
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # never crash the server on a bad request
            try:
                self._send(500, "text/plain; charset=utf-8", str(exc).encode("utf-8"))
            except Exception:
                pass


def bind():
    if REQ_PORT:
        candidates = [int(REQ_PORT)]
    else:
        candidates = list(range(7787, 7797))
    for port in candidates:
        try:
            return ThreadingHTTPServer(("127.0.0.1", port), Handler), port
        except OSError:
            continue
    if REQ_PORT:
        sys.stderr.write("serve.sh: port %s is busy\n" % REQ_PORT)
    else:
        sys.stderr.write("serve.sh: no free port in 7787-7796\n")
    sys.exit(1)


server, port = bind()
os.makedirs(ROOM_DIR, exist_ok=True)
viewer_json = os.path.join(ROOM_DIR, "viewer.json")
with open(viewer_json, "w", encoding="utf-8") as f:
    json.dump({"pid": os.getpid(), "port": port, "started_at_ms": int(time.time() * 1000)}, f)

url = "http://localhost:%d" % port
print("[agent-comms] viewer for room %s -> %s  (ctrl-c to stop)" % (ROOM, url))
sys.stdout.flush()

if not NO_OPEN:
    if sys.platform == "darwin":
        subprocess.Popen(["open", url])
    else:
        import webbrowser
        webbrowser.open(url)

try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
finally:
    v = read_json_file(viewer_json)
    if v and v.get("pid") == os.getpid():
        try:
            os.unlink(viewer_json)
        except OSError:
            pass
PYEOF
