#!/usr/bin/env python3
"""agent-comms viewer -- server.py (v2)

HTTP server for the retro live-feed viewer / operator console. python3 stdlib
only; no third-party dependencies; no network fetches. Launched by serve.sh,
which resolves the room (or seeds a fixture) and passes everything via env:

  AC_STATE_DIR     comms state root (real or fixture mktemp)
  AC_ROOM          room key to serve
  AC_SESSIONS_DIR  live-session registry dir
  AC_NAMES_FILE    session display-names jsonl
  AC_HTML          path to index.html
  AC_PORT          explicit port ("" = probe 7787-7796)
  AC_NO_OPEN       "1" = do not open a browser
  AC_FIXTURE       "1" = fixture mode (informational)
  AC_COMMS_SH      path to bin/comms.sh ("" = write endpoints unavailable)

Read endpoints (v1-compatible shapes, plus optional ?room=<key> override):
  GET /                     the page (index.html)
  GET /api/room             room.json + flags
  GET /api/roster           live sessions (name, branch, status, session_id, pid)
  GET /api/messages?since=  {"next":N,"rotated":bool,"lines":[...]}
  GET /api/rooms            every room in the state dir (key, repo_root, live count)
  GET /api/export?room=     feed download (messages.jsonl)

Write endpoints (JSON bodies; each shells to the matching comms.sh verb with
the operator identity -- session_id "operator", name "operator (viewer)"):
  POST /api/say    {text, files?}
  POST /api/dm     {to, text}
  POST /api/steer  {to?, text}        (comms.sh steer; room-wide without "to")
  POST /api/mute   {sid, on}
  POST /api/pause  {sid?|room, on}
  POST /api/approve {req_id}          record a grant for one pending request
  POST /api/nudge   {sid}             wake an idle session on demand

Transcript mirror (v4 -- OFF by default, server-enforced opt-in):
  POST /api/transcript-mirror {on}   operator-authed; creates/removes the
                                     $COMMS_STATE_DIR/transcript-mirror.enabled flag
  GET  /api/transcript?sid=&since=   403 unless the flag file exists; otherwise
                                     mirrors that agent's Claude Code transcript
                                     (user prompts + assistant replies, tool
                                     calls collapsed) as {next, lines, rotated}.

Auth rule (reads AND writes; the socket always binds loopback only):
  0. Tailscale-Funnel-Request present -> 403 always. Funnel is public and
     anonymous; remote.sh only ever uses `serve`, and this must fail CLOSED
     if anything else fronts it.
  1. Tailscale-User-Login present -> authorized iff fronting is configured
     (viewer-config.json exists -- room dir first, then the state-dir root)
     AND the header equals its allowed_login; otherwise 403, zero state change.
  2. No identity header:
       * fronting NOT configured -> authorized. Loopback really is the whole
         perimeter, and any local process already has direct comms.sh access.
       * fronting configured -> requires the console key (X-AC-Console-Key).
         Without it the request may fetch the static shell and nothing else.
     Header ABSENCE is not evidence of locality: every `tailscale serve`
     request also arrives from 127.0.0.1, because the proxy connects to
     loopback. Trusting absence made auth fail OPEN under any front that does
     not inject identity headers.
  3. Non-loopback client address -> 403.
Rooms are scoped: a viewer serves the room it was started for, and a request
naming another room is refused unless $COMMS_STATE_DIR/allow-cross-room exists.
`tailscale serve` fronting is the only supported remote path (see remote.sh).
"""

import json
import os
import re
import secrets
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_DIR = os.environ["AC_STATE_DIR"]
ROOM = os.environ["AC_ROOM"]
SESSIONS_DIR = os.environ["AC_SESSIONS_DIR"]
NAMES_FILE = os.environ["AC_NAMES_FILE"]
HTML_FILE = os.environ["AC_HTML"]
REQ_PORT = os.environ.get("AC_PORT", "")
FIXTURE = os.environ.get("AC_FIXTURE") == "1"
NO_OPEN = os.environ.get("AC_NO_OPEN") == "1"
COMMS_SH = os.environ.get("AC_COMMS_SH", "")
# Claude Code transcript store: <projects>/<slug>/<sid>.jsonl. Overridable for
# tests (never point at the real ~/.claude/projects in a test).
PROJECTS_DIR = os.environ.get("AC_PROJECTS_DIR") or os.path.expanduser("~/.claude/projects")

CACHE = os.path.join(STATE_DIR, "cwd-cache.tsv")

OPERATOR_SID = "operator"
OPERATOR_NAME = "operator (viewer)"

ROOM_KEY_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]*$")
# Session ids are UUID-shaped; the strict charset (no '.', no '/') makes path
# traversal via ../ impossible when composing the transcript path.
SID_RE = re.compile(r"^[A-Za-z0-9_-]+$")
MAX_BODY = 256 * 1024
COMMS_TIMEOUT_S = 15
TRANSCRIPT_TAIL = 256 * 1024       # initial-load bounded tail (never load a 20MB file whole)
TRANSCRIPT_MSG_CAP = 2000          # per-message text cap
MIRROR_FLAG = "transcript-mirror.enabled"


# ---------------------------------------------------------------- helpers ----

def room_dir(key):
    return os.path.join(STATE_DIR, key)


def msgs_path(key):
    return os.path.join(room_dir(key), "messages.jsonl")


def valid_room(key):
    """A safe, existing room key (no traversal: strict charset + isdir)."""
    return bool(key) and bool(ROOM_KEY_RE.match(key)) and os.path.isdir(room_dir(key))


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


def load_cache():
    """cwd -> room_key from cwd-cache.tsv (negative '-' entries skipped)."""
    m = {}
    try:
        with open(CACHE, encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 2 and parts[0] and parts[1] != "-":
                    m[parts[0]] = parts[1]
    except OSError:
        pass
    return m


def cwd_room(cwd, repo_root, key):
    """Resolve a session cwd to a room key: cwd-cache first, repo-root prefix second."""
    hit = load_cache().get(cwd)
    if hit:
        return hit
    if repo_root:
        rr = repo_root.rstrip("/")
        if cwd == rr or cwd.startswith(rr + "/"):
            return key
    return None


def branch_map(key):
    """sid -> last seen branch, from the tail of the feed (read-only, bounded)."""
    m = {}
    mf = msgs_path(key)
    try:
        size = os.path.getsize(mf)
        with open(mf, "rb") as f:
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


def session_entries():
    """Parsed live registry entries: [(pid, obj)]. Registry is read-only to us."""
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
        out.append((pid, o))
    return out


def roster(key):
    room = read_json_file(os.path.join(room_dir(key), "room.json")) or {}
    repo_root = room.get("repo_root", "")
    names = load_names()
    branches = branch_map(key)
    out = []
    for pid, o in session_entries():
        cwd = o.get("cwd") or ""
        if cwd_room(cwd, repo_root, key) != key:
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


def messages(key, since):
    resp = {"next": 0, "rotated": False, "lines": []}
    mf = msgs_path(key)
    try:
        size = os.path.getsize(mf)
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
        with open(mf, "rb") as f:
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


# ------------------------------------------------------- transcript mirror ---

def mirror_flag_path():
    return os.path.join(STATE_DIR, MIRROR_FLAG)


def mirror_enabled():
    return os.path.exists(mirror_flag_path())


def sid_cwd(sid):
    """Resolve a session id to its cwd via the live roster/registry. Empty
    string if the sid has no live registry entry (transcript then degrades to
    an empty state -- same-machine only)."""
    for _pid, o in session_entries():
        s = o.get("sessionId") or o.get("session_id") or ""
        if s == sid:
            return o.get("cwd") or ""
    return ""


def transcript_path(sid):
    """<projects>/<slug>/<sid>.jsonl, where slug = the session cwd with every
    non-[A-Za-z0-9] char replaced by '-'. None if the cwd is unresolvable."""
    cwd = sid_cwd(sid)
    if not cwd:
        return None
    slug = re.sub(r"[^A-Za-z0-9]", "-", cwd)
    return os.path.join(PROJECTS_DIR, slug, sid + ".jsonl")


def _clean_message(obj):
    """Render ONE Claude Code transcript record to {role, text, ts?}, or None
    to drop it. Keeps type user/assistant only (meta types dropped). Assistant
    text blocks are concatenated; tool_use/tool_result collapse to a compact
    '⚙ <tool>' marker -- never raw args/results. Text capped ~2000 chars."""
    if not isinstance(obj, dict):
        return None
    role = obj.get("type")
    if role not in ("user", "assistant"):
        return None
    msg = obj.get("message")
    if not isinstance(msg, dict):
        msg = obj
    content = msg.get("content")
    parts = []
    if isinstance(content, str):
        if content:
            parts.append(content)
    elif isinstance(content, list):
        for block in content:
            if isinstance(block, str):
                if block:
                    parts.append(block)
                continue
            if not isinstance(block, dict):
                continue
            btype = block.get("type")
            if btype == "text":
                t = block.get("text")
                if isinstance(t, str) and t:
                    parts.append(t)
            elif btype == "tool_use":
                name = block.get("name")
                parts.append("⚙ %s" % (name if isinstance(name, str) and name else "tool"))
            elif btype == "tool_result":
                parts.append("⚙ result")
            # thinking / image / other blocks: dropped (not part of the CLI text flow)
    text = "\n".join(parts).strip()
    if not text:
        return None
    if len(text) > TRANSCRIPT_MSG_CAP:
        text = text[:TRANSCRIPT_MSG_CAP]
    line = {"role": role, "text": text}
    ts = obj.get("timestamp")
    if ts is not None:
        line["ts"] = ts
    return line


def transcript(sid, since):
    """Mirror the sid's Claude Code transcript. Bounded tail on initial load
    (since 0/absent), byte-offset resume otherwise. Missing file -> empty (never
    404). Tolerant JSONL parse (bad lines skipped)."""
    resp = {"next": 0, "rotated": False, "lines": []}
    path = transcript_path(sid)
    if not path or not os.path.isfile(path):
        return resp
    try:
        size = os.path.getsize(path)
    except OSError:
        return resp
    if since < 0:
        since = 0
    if since > size:
        resp["rotated"] = True
        since = 0
    start = since
    skip_partial = False
    if start == 0 and size > TRANSCRIPT_TAIL:
        start = size - TRANSCRIPT_TAIL
        skip_partial = True
    try:
        with open(path, "rb") as f:
            f.seek(start)
            if skip_partial:
                start += len(f.readline())  # drop the partial first line
            buf = f.read(size - start)
    except OSError:
        resp["next"] = since
        return resp
    lines = []
    pos = 0
    parsed_any = False        # at least one JSON line parsed
    kept_any = False          # at least one user/assistant turn extracted
    while True:
        nl = buf.find(b"\n", pos)
        if nl == -1:
            break  # trailing partial line: leave for the next poll
        raw = buf[pos:nl]
        pos = nl + 1
        try:
            o = json.loads(raw)
        except Exception:
            continue  # tolerant: skip bad/torn lines
        parsed_any = True
        clean = _clean_message(o)
        if clean is not None:
            kept_any = True
            lines.append(clean)
    resp["next"] = start + pos
    resp["lines"] = lines
    # Format-drift signal: the file had complete JSON lines but none looked like
    # a user/assistant turn -> the host agent's transcript schema likely changed.
    # Tell the client so it can say so instead of showing a blank pane. Only on
    # the initial load (since 0) and only when we genuinely read content.
    if since == 0 and pos > 0 and parsed_any and not kept_any:
        resp["format_unrecognized"] = True
    return resp


def room_info(key):
    room = read_json_file(os.path.join(room_dir(key), "room.json")) or {"room_key": key}
    flags = {
        "paused": os.path.exists(os.path.join(room_dir(key), "paused")),
        "paused_sids": [],
        "muted_sids": [],
        # v4: surface the transcript-mirror opt-in here (an always-200 endpoint)
        # so the client never has to probe the 403-gated /api/transcript just to
        # learn whether mirroring is on — probing it logged a console error on
        # every default (mirror-off) page load.
        "transcript_mirror": mirror_enabled(),
    }
    try:
        fns = os.listdir(room_dir(key))
    except OSError:
        fns = []
    for fn in fns:
        if fn.startswith("pause-"):
            flags["paused_sids"].append(fn[len("pause-"):])
        elif fn.startswith("muted-"):
            flags["muted_sids"].append(fn[len("muted-"):])
    out = dict(room)
    out["flags"] = flags
    return out


def list_rooms():
    """Every room under the state dir: key, repo_root, live-session count."""
    rooms = []
    try:
        entries = sorted(os.listdir(STATE_DIR))
    except OSError:
        entries = []
    for fn in entries:
        if not ROOM_KEY_RE.match(fn):
            continue
        rj = read_json_file(os.path.join(STATE_DIR, fn, "room.json"))
        if isinstance(rj, dict):
            rooms.append((fn, rj.get("repo_root", "") or ""))
    counts = dict((k, 0) for k, _ in rooms)
    cache = load_cache()
    for _pid, o in session_entries():
        cwd = o.get("cwd") or ""
        key = cache.get(cwd)
        if key is None and cwd:
            # longest repo_root prefix match (nested checkouts pick the deepest)
            best = ""
            for k, rr in rooms:
                r = rr.rstrip("/")
                if r and (cwd == r or cwd.startswith(r + "/")) and len(r) > len(best):
                    best, key = r, k
        if key in counts:
            counts[key] += 1
    return [{"key": k, "room_key": k, "repo_root": rr,
             "live_sessions": counts.get(k, 0), "current": k == ROOM}
            for k, rr in rooms]


# ------------------------------------------------------- operator writes ----

# PER ROOM, not per state dir. A state-dir-global path meant two viewers for
# two different repos clobbered each other's token: the second to start
# overwrote the file, and the first then rejected its OWN token forever — so
# every approval silently failed to verify, with the operator seeing a
# successful "Approve" click and the agent still denied. Rooms are per-repo and
# running several at once is normal usage, not an edge case.
VIEWER_TOKEN_PATH = os.path.join(room_dir(ROOM), "viewer-token")
_VIEWER_TOKEN = None

# Console key: minted per launch, kept ONLY in this process's memory and handed
# to the browser once, in the URL fragment. Fragments are never sent to a server
# and sessionStorage is not on disk, so no local process can read it -- which is
# the entire point. It is what distinguishes "the operator's browser" from "any
# process that can reach loopback", and it is deliberately NOT written to a file
# (a file would be same-user readable and prove nothing).
CONSOLE_KEY_HEADER = "X-AC-Console-Key"
# serve.sh generates and exports this so it can print the keyed URL after
# detaching a --resident server; we mint our own when launched directly.
CONSOLE_KEY = os.environ.get("AC_CONSOLE_KEY") or secrets.token_urlsafe(32)
# tailscale funnel = public internet, anonymous: it adds this header and does NOT
# add user identity. Presence is an instant refusal.
FUNNEL_HEADERS = ("Tailscale-Funnel-Request",)


def mint_viewer_token():
    """Write a fresh random token to $COMMS_STATE_DIR/viewer-token, mode 600.

    comms.sh checks `--as-viewer <token>` against this file, so viewer authority
    is held rather than merely asserted. Same-user processes can still read the
    file -- see SECURITY.md "Same-user processes"; this closes the trivial
    "just type the flag" path, not the same-user trust boundary."""
    global _VIEWER_TOKEN
    _VIEWER_TOKEN = secrets.token_hex(32)
    os.makedirs(room_dir(ROOM), exist_ok=True)
    fd = os.open(VIEWER_TOKEN_PATH, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(_VIEWER_TOKEN + "\n")
    return _VIEWER_TOKEN


def viewer_token():
    return _VIEWER_TOKEN or ""


def clear_viewer_token():
    """Remove the token on shutdown so viewer authority does not outlive the
    viewer. Only unlink our own token -- a newer server may have replaced it."""
    try:
        with open(VIEWER_TOKEN_PATH, encoding="utf-8") as f:
            if f.read().strip() != (_VIEWER_TOKEN or ""):
                return
    except OSError:
        return
    try:
        os.unlink(VIEWER_TOKEN_PATH)
    except OSError:
        pass


# --------------------------------------------------------------- approvals ---
#
# Grants live HERE, in this process's memory, and nowhere else. Never a file: a
# same-user-readable file would be forgeable, which is the failure mode the whole
# approval design exists to avoid. A restart drops every grant, which is correct
# — an approval should not outlive the console that issued it.
_GRANTS = {}            # target_hash -> {"req_id":…, "expires_ms":…, "sid":…}
_GRANTS_LOCK = threading.Lock()


def grant_record(target_hash, req_id, sid, ttl_ms):
    with _GRANTS_LOCK:
        _GRANTS[target_hash] = {
            "req_id": req_id,
            "sid": sid,
            "expires_ms": int(time.time() * 1000) + int(ttl_ms),
        }


def grant_take(target_hash):
    """Single use: a grant is removed the moment it is honored, so a replay of
    the same command needs a fresh approval. Expired grants are dropped."""
    now = int(time.time() * 1000)
    with _GRANTS_LOCK:
        g = _GRANTS.get(target_hash)
        if not g:
            return None
        del _GRANTS[target_hash]
        if g["expires_ms"] < now:
            return None
        return g


def cross_room_allowed():
    return os.path.exists(os.path.join(STATE_DIR, "allow-cross-room"))


def approvals_dir(key):
    return os.path.join(room_dir(key), "approvals")


def request_path(key, req_id):
    """Requests are named by the server, never by the request body, so a crafted
    req_id cannot escape the approvals directory."""
    safe = "".join(c for c in str(req_id) if c.isalnum() or c in "-_")
    if not safe:
        return None
    return os.path.join(approvals_dir(key), "req-%s.json" % safe)


def drop_request(key, req_id):
    p = request_path(key, req_id)
    if not p:
        return
    try:
        os.unlink(p)
    except OSError:
        pass


def request_state(key, req_id):
    """-> ("ok"|"expired"|"missing", record|None) for ONE request, WITHOUT the
    pruning pending_requests does. Telling expired apart from missing is the
    difference between a clear dead end and a confusing one."""
    p = request_path(key, req_id)
    if not p:
        return ("missing", None)
    r = read_json_file(p)
    if not isinstance(r, dict) or not isinstance(r.get("target_hash"), str):
        return ("missing", None)
    try:
        expires = int(r.get("expires_ms") or 0)
    except (TypeError, ValueError):
        return ("missing", None)
    if expires < int(time.time() * 1000):
        try:
            os.unlink(p)
        except OSError:
            pass
        return ("expired", r)
    return ("ok", r)


def pending_requests(key):
    """Requests are agent-written, so treat every field as untrusted input; the
    only thing that matters is that a grant binds to target_hash.

    Expired files are unlinked as we scan. Nothing else prunes them, and a
    request the operator never got to is exactly the kind of stale prompt that
    should not still be sitting in the console tomorrow."""
    out, now = [], int(time.time() * 1000)
    d = approvals_dir(key)
    try:
        names = os.listdir(d)
    except OSError:
        return out
    for n in sorted(names):
        if not n.startswith("req-") or not n.endswith(".json"):
            continue
        full = os.path.join(d, n)
        r = read_json_file(full)
        if not isinstance(r, dict) or not isinstance(r.get("target_hash"), str):
            continue
        try:
            expires = int(r.get("expires_ms") or 0)
        except (TypeError, ValueError):
            continue
        if expires < now:
            try:
                os.unlink(full)
            except OSError:
                pass
            continue
        out.append(r)
    return out


def operator_names_overlay():
    """Temp copy of the names file plus the operator identity line, so
    comms.sh resolves session "operator" to "operator (viewer)" without the
    server ever writing to the real names file. Caller deletes it."""
    fd, path = tempfile.mkstemp(prefix="agent-comms-names.", suffix=".jsonl")
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        try:
            with open(NAMES_FILE, encoding="utf-8", errors="replace") as f:
                content = f.read()
            if content and not content.endswith("\n"):
                content += "\n"
            out.write(content)
        except OSError:
            pass
        out.write(json.dumps({"session_id": OPERATOR_SID, "name": OPERATOR_NAME}) + "\n")
    return path


def run_comms(args, key, sid=OPERATOR_SID):
    """Shell to comms.sh <verb> inside the room's repo root, attributed to
    `sid` (default: the operator identity). Returns (rc, stdout, stderr)."""
    if not COMMS_SH:
        return (127, "", "comms.sh was not found next to the viewer; write endpoints are unavailable")
    room = read_json_file(os.path.join(room_dir(key), "room.json")) or {}
    cwd = room.get("repo_root") or ""
    if not cwd or not os.path.isdir(cwd):
        return (1, "", "repo root for room %s is missing (%s)" % (key, cwd or "unset"))
    overlay = operator_names_overlay()
    env = dict(os.environ)
    env["COMMS_STATE_DIR"] = STATE_DIR
    env["COMMS_SESSIONS_DIR"] = SESSIONS_DIR
    env["COMMS_NAMES_FILE"] = overlay
    env["CLAUDE_SESSION_ID"] = sid
    env["COMMS_STEER_SOURCE"] = "viewer"  # hint for comms.sh steer attribution
    # bash keeps an inherited $PWD that names the cwd, so comms.sh sees the
    # room's recorded repo_root spelling (symlinked temp dirs would otherwise
    # resolve to the physical path and miss the cwd-cache).
    env["PWD"] = cwd
    env.pop("COMMS_DISABLED", None)
    try:
        p = subprocess.run(["bash", COMMS_SH] + args, cwd=cwd, env=env,
                           capture_output=True, text=True, timeout=COMMS_TIMEOUT_S)
        return (p.returncode, p.stdout, p.stderr)
    except subprocess.TimeoutExpired:
        return (124, "", "comms.sh timed out")
    except Exception as exc:
        return (1, "", str(exc))
    finally:
        try:
            os.unlink(overlay)
        except OSError:
            pass


def steer_fallback(key, to, text):
    """Compatibility shim ONLY for engines that predate the v2 `steer` verb
    (comms.sh reports "unknown command"). Writes the SPEC-shaped steer record
    itself: feed append + inbox copy (steer/<sid>.jsonl or steer/room.jsonl).
    The viewer server is one of the two producers allowed to create steer
    records, so this stays inside the contract."""
    rd = room_dir(key)
    room = read_json_file(os.path.join(rd, "room.json")) or {}
    rec = {
        "v": 1,
        "ts": int(time.time() * 1000),
        "room": key,
        "session_id": OPERATOR_SID,
        "name": OPERATOR_NAME,
        "pid": os.getpid(),
        "branch": "operator",
        "worktree": room.get("repo_root", ""),
        "kind": "steer",
    }
    if to:
        rec["to"] = to
    rec["text"] = text[:1000]
    line = json.dumps(rec, separators=(",", ":")) + "\n"
    try:
        with open(msgs_path(key), "a", encoding="utf-8") as f:
            f.write(line)  # single-line append only
        steer_d = os.path.join(rd, "steer")
        os.makedirs(steer_d, exist_ok=True)
        inbox = os.path.join(steer_d, ("%s.jsonl" % to) if to else "room.jsonl")
        with open(inbox, "a", encoding="utf-8") as f:
            f.write(line)
        return True, "steer recorded for %s." % (to or "the room")
    except OSError as exc:
        return False, str(exc)


# ---------------------------------------------------------------- handler ----

class Handler(BaseHTTPRequestHandler):
    server_version = "agent-comms-viewer/2.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, ctype, body, extra_headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj, code=200):
        self._send(code, "application/json; charset=utf-8", json.dumps(obj).encode("utf-8"))

    # ------------------------------------------------------------- auth ----

    def _viewer_config(self):
        """viewer-config.json marks tailnet fronting. Room dir first, then the
        state-dir root. Present-but-unparseable counts as configured but can
        match no login (identity-bearing requests fail CLOSED -> 403)."""
        for p in (os.path.join(room_dir(ROOM), "viewer-config.json"),
                  os.path.join(STATE_DIR, "viewer-config.json")):
            if os.path.exists(p):
                cfg = read_json_file(p)
                return cfg if isinstance(cfg, dict) else {}
        return None

    def _console_key_ok(self):
        got = self.headers.get(CONSOLE_KEY_HEADER) or ""
        return bool(CONSOLE_KEY) and secrets.compare_digest(got, CONSOLE_KEY)

    def _auth_state(self):
        """-> "full" (reads + writes) | "shell" (static page only) | "deny".

        The old rule treated the ABSENCE of a Tailscale identity header as proof
        of locality. It is not: every `tailscale serve` request also arrives from
        127.0.0.1, because the proxy connects to loopback. So the address check
        separated nothing, and the only discriminator was header presence --
        which meant any front that does NOT inject identity headers (funnel, or
        a plain TCP serve) turned this into an unauthenticated public read/write
        service. Auth failed OPEN exactly where it mattered.

        Now, with no identity header:
          * fronting NOT configured -> loopback really is the whole perimeter,
            behavior unchanged (this is the common local-only case).
          * fronting configured -> ambiguous, so require the console key, which
            only the browser this server launched can present.
        """
        host = self.client_address[0]
        if not (host == "::1" or host.startswith("127.")):
            return "deny"
        # Funnel is public internet and anonymous. remote.sh only ever uses
        # `serve`, but the server must fail CLOSED if anything else fronts it.
        for h in FUNNEL_HEADERS:
            if self.headers.get(h) is not None:
                return "deny"
        cfg = self._viewer_config()
        login = self.headers.get("Tailscale-User-Login")
        if login is not None:
            if cfg is None:
                return "deny"          # identity header but no fronting configured
            allowed = cfg.get("allowed_login") or ""
            return "full" if (allowed and login == allowed) else "deny"
        if cfg is None:
            return "full"              # local-only install: unchanged
        if self._console_key_ok():
            return "full"
        # Serve the static shell so a keyless tab renders and can say so; it
        # carries no room data.
        return "shell"

    def _forbid(self):
        self._json({"ok": False, "error": "forbidden"}, code=403)

    # ------------------------------------------------------------- GET -----

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        try:
            st = self._auth_state()
            if st == "deny":
                self._forbid()
                return
            q = urllib.parse.parse_qs(url.query)
            key = q.get("room", [ROOM])[0]
            # Reads are scoped to the fronted room for the same reason writes
            # are; see _target_room.
            if key != ROOM and not cross_room_allowed():
                self._json({"ok": False,
                            "error": "this viewer is scoped to room %s" % ROOM}, code=403)
                return
            if url.path == "/api/approval":
                # The enforcement hook's grant check. Authenticated with the
                # VIEWER TOKEN, not the console key: the hook is a local process
                # and cannot hold a browser secret. Sound because this endpoint
                # can only BURN a grant, never create one — the worst a caller
                # who reaches it achieves is denying the operator. Creating a
                # grant is POST /api/approve and needs full auth.
                tok = self.headers.get("X-AC-Viewer-Token") or ""
                if not (_VIEWER_TOKEN and secrets.compare_digest(tok, _VIEWER_TOKEN)):
                    self._forbid()
                    return
                h = q.get("hash", [""])[0]
                self._json({"granted": bool(h) and grant_take(h) is not None})
                return
            if url.path in ("/", "/index.html"):
                # The shell is static and carries no room data, so it loads
                # without the console key -- otherwise a keyless tab could never
                # bootstrap enough UI to explain itself.
                with open(HTML_FILE, "rb") as f:
                    self._send(200, "text/html; charset=utf-8", f.read())
            elif st != "full":
                self._forbid()
            elif url.path == "/api/room":
                if not valid_room(key):
                    self._json({"ok": False, "error": "unknown room"}, code=404)
                    return
                self._json(room_info(key))
            elif url.path == "/api/roster":
                if not valid_room(key):
                    self._json({"ok": False, "error": "unknown room"}, code=404)
                    return
                self._json(roster(key))
            elif url.path == "/api/messages":
                if not valid_room(key):
                    self._json({"ok": False, "error": "unknown room"}, code=404)
                    return
                try:
                    since = int(q.get("since", ["0"])[0])
                except ValueError:
                    since = 0
                self._json(messages(key, since))
            elif url.path == "/api/transcript":
                # Server-enforced gate: no flag file -> 403, even for a stale
                # client. (Auth already passed above; this is the opt-in gate.)
                if not mirror_enabled():
                    self._json({"ok": False, "error": "transcript mirror disabled"}, code=403)
                    return
                sid = q.get("sid", [""])[0]
                if not sid or not SID_RE.match(sid):
                    self._json({"ok": False, "error": "invalid sid"}, code=400)
                    return
                try:
                    since = int(q.get("since", ["0"])[0])
                except ValueError:
                    since = 0
                self._json(transcript(sid, since))
            elif url.path == "/api/rooms":
                # Listing every room also discloses every repo_root on the
                # machine, so it follows the same scope as reads and writes.
                rooms = list_rooms()
                if not cross_room_allowed():
                    rooms = [r for r in rooms if r.get("room_key") == ROOM]
                self._json(rooms)
            elif url.path == "/api/approvals":
                self._json({"requests": pending_requests(key)})
            elif url.path == "/api/export":
                if not valid_room(key):
                    self._json({"ok": False, "error": "unknown room"}, code=404)
                    return
                try:
                    with open(msgs_path(key), "rb") as f:
                        data = f.read()
                except OSError:
                    data = b""
                self._send(200, "application/x-ndjson; charset=utf-8", data, {
                    "Content-Disposition": 'attachment; filename="%s-messages.jsonl"' % key,
                })
            else:
                self._send(404, "text/plain; charset=utf-8", b"not found")
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # never crash the server on a bad request
            try:
                self._send(500, "text/plain; charset=utf-8", str(exc).encode("utf-8"))
            except Exception:
                pass

    # ------------------------------------------------------------- POST ----

    def _read_body(self):
        """Read the request body (bounded). Returns bytes, or None if too large."""
        try:
            n = int(self.headers.get("Content-Length", "0") or "0")
        except ValueError:
            n = 0
        if n < 0:
            n = 0
        if n > MAX_BODY:
            self.close_connection = True
            return None
        return self.rfile.read(n) if n else b""

    def do_POST(self):
        url = urllib.parse.urlsplit(self.path)
        try:
            body = self._read_body()  # drain first so keep-alive stays sane
            # Writes always need "full" -- the static-shell allowance is a GET
            # concession for the page itself and must never reach a write.
            if self._auth_state() != "full":
                self._forbid()  # zero state change: nothing parsed, nothing run
                return
            if body is None:
                self._json({"ok": False, "error": "body too large"}, code=413)
                return
            try:
                req = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                req = None
            if not isinstance(req, dict):
                self._json({"ok": False, "error": "body must be a JSON object"}, code=400)
                return
            route = {
                "/api/say": self._post_say,
                "/api/dm": self._post_dm,
                "/api/steer": self._post_steer,
                "/api/mute": self._post_mute,
                "/api/pause": self._post_pause,
                "/api/transcript-mirror": self._post_transcript_mirror,
                "/api/approve": self._post_approve,
                "/api/nudge": self._post_nudge,
            }.get(url.path)
            if route is None:
                self._send(404, "text/plain; charset=utf-8", b"not found")
                return
            route(req)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            try:
                self._send(500, "text/plain; charset=utf-8", str(exc).encode("utf-8"))
            except Exception:
                pass

    def _bad(self, msg):
        self._json({"ok": False, "error": msg}, code=400)

    def _target_room(self, req, allow_bool_room=False):
        """Optional "room": "<key>" in a POST body targets another room.
        Returns a valid key or None (after sending the error response).

        Scoped by default: a viewer serves the room it was started for. One
        authenticated session used to reach EVERY room on the machine — reading
        any project's feed and posting into it — which is broader than "the room
        you fronted" and surprising for anyone who fronts one project on a
        tailnet. Set $COMMS_STATE_DIR/allow-cross-room to restore it."""
        key = req.get("room", ROOM)
        if allow_bool_room and isinstance(key, bool):
            key = ROOM
        if not isinstance(key, str) or not valid_room(key):
            self._bad("unknown room")
            return None
        if key != ROOM and not cross_room_allowed():
            self._json({"ok": False,
                        "error": "this viewer is scoped to room %s" % ROOM}, code=403)
            return None
        return key

    def _finish(self, rc, out, err):
        if rc == 0:
            self._json({"ok": True, "result": (out or "").strip()})
        else:
            self._json({"ok": False, "error": (err or out or "comms.sh failed").strip()},
                       code=502)

    def _post_say(self, req):
        text = req.get("text")
        if not isinstance(text, str) or not text.strip():
            return self._bad('"text" is required')
        key = self._target_room(req)
        if key is None:
            return
        args = ["say", text]
        files = req.get("files")
        if isinstance(files, list):
            joined = ",".join(f for f in files if isinstance(f, str) and f)
            if joined:
                args += ["--files", joined]
        rc, out, err = run_comms(args, key)
        self._finish(rc, out, err)

    def _post_dm(self, req):
        to = req.get("to")
        text = req.get("text")
        if not isinstance(to, str) or not to.strip():
            return self._bad('"to" is required (session name or sid prefix)')
        if not isinstance(text, str) or not text.strip():
            return self._bad('"text" is required')
        key = self._target_room(req)
        if key is None:
            return
        rc, out, err = run_comms(["dm", to, text], key)
        self._finish(rc, out, err)

    def _post_approve(self, req):
        """Record a grant for one pending request. This is the ONLY way authority
        is created, and it requires full auth (console key or matching tailnet
        identity) — which is why the loopback fail-open had to be closed first:
        an agent that could POST here unauthenticated would approve itself."""
        rid = req.get("req_id")
        if not isinstance(rid, str) or not rid.strip():
            return self._bad('"req_id" is required')
        key = self._target_room(req)
        if key is None:
            return
        # Read the file directly rather than scanning pending_requests, which
        # PRUNES expired entries — that made "expired" and "never existed"
        # indistinguishable, so a lapsed approval returned a bare 404 and the
        # operator could not tell a stale click from a broken gate. Observed
        # live: an approval arrived 16 minutes after a 15-minute request and
        # looked exactly like being denied again.
        state, match = request_state(key, rid)
        if state == "expired":
            return self._json({"ok": False, "expired": True, "error":
                               "that request expired — the agent will file a "
                               "fresh one the next time it tries the command"},
                              code=410)
        if state != "ok":
            return self._json({"ok": False, "error": "no such pending request"}, code=404)
        ttl = max(0, int(match.get("expires_ms") or 0) - int(time.time() * 1000))
        grant_record(match["target_hash"], rid, match.get("session_id") or "", ttl)
        # Retire the request the moment it is granted. Leaving it listed would
        # let the operator approve the same request twice — minting a second
        # grant for a command that is only meant to run once — and would leave a
        # row on screen that looks like the click did nothing. If the grant
        # expires unused, the agent's retry simply files a fresh request.
        drop_request(key, rid)
        # SPEC A3: wake the session so a phone approval does not wait for someone
        # at the keyboard. Best effort — nudge is off by default and refuses a
        # target that is not idle.
        nudged = False
        sid = match.get("session_id") or ""
        if sid:
            rc, _out, _err = run_comms(["nudge", "--as-viewer", viewer_token(), sid], key)
            nudged = (rc == 0)
        self._json({"ok": True, "req_id": rid, "nudged": nudged})

    def _post_steer(self, req):
        text = req.get("text")
        if not isinstance(text, str) or not text.strip():
            return self._bad('"text" is required')
        to = req.get("to")
        if to is not None and (not isinstance(to, str) or not to.strip()):
            return self._bad('"to" must be a session id when present')
        key = self._target_room(req)
        if key is None:
            return
        # --as-viewer <token>: this server IS the authenticated viewer producer,
        # and proves it with the token it minted at startup. A bare flag would
        # let any local caller assert the same authority just by typing it.
        tok = viewer_token()
        args = (["steer", "--as-viewer", tok, to, text] if to
                else ["steer", "--as-viewer", tok, "--room", text])
        rc, out, err = run_comms(args, key)
        if rc != 0 and "unknown command" in (err or ""):
            # engine predates the v2 steer verb -- the server (an allowed
            # steer producer) writes the record itself
            ok, msg = steer_fallback(key, to, text)
            if ok:
                self._json({"ok": True, "result": msg})
            else:
                self._json({"ok": False, "error": msg}, code=502)
            return
        self._finish(rc, out, err)

    def _post_mute(self, req):
        sid = req.get("sid")
        on = req.get("on", True)
        # Charset-validated, not just non-empty: this sid becomes part of a
        # filename (muted-<sid> / pause-<sid>) in the engine. The fixed prefix
        # already binds the first path component, so no traversal was
        # constructible — this keeps it that way by construction.
        if not isinstance(sid, str) or not SID_RE.match(sid or ""):
            return self._bad('"sid" is required')
        if not isinstance(on, bool):
            return self._bad('"on" must be true or false')
        key = self._target_room(req)
        if key is None:
            return
        # comms.sh mute/unmute acts on "my sid" -- target it at the chosen
        # session; the operator's authenticated console is the actor.
        rc, out, err = run_comms(["mute" if on else "unmute"], key, sid=sid)
        self._finish(rc, out, err)

    def _post_nudge(self, req):
        """Wake an idle session on demand. Without this, a session could only be
        woken as a side effect of approving a pending request — so an idle
        session holding unread DMs was unreachable from a phone, which is most of
        the point of remote access.

        Full auth, like every other write: it ultimately types into a terminal.
        All the gates live in the engine (off by default, idle-only, fixed
        payload, rate limit); this just carries the operator's intent to it."""
        sid = req.get("sid")
        if not isinstance(sid, str) or not SID_RE.match(sid):
            return self._bad('"sid" must be a session id')
        key = self._target_room(req)
        if key is None:
            return
        rc, out, err = run_comms(["nudge", "--as-viewer", viewer_token(), sid], key)
        # rc != 0 means refused, not broken — surface the engine's reason as-is
        # rather than inventing one.
        self._json({"ok": rc == 0, "nudged": rc == 0,
                    "detail": (out or err or "").strip()[:400]})

    def _post_transcript_mirror(self, req):
        """Toggle the server-enforced transcript-mirror gate. on:true creates
        $COMMS_STATE_DIR/transcript-mirror.enabled (empty); on:false removes
        it. Operator-authenticated via the shared do_POST auth check."""
        on = req.get("on")
        if not isinstance(on, bool):
            return self._bad('"on" must be true or false')
        flag = mirror_flag_path()
        try:
            if on:
                os.makedirs(STATE_DIR, exist_ok=True)
                open(flag, "a", encoding="utf-8").close()  # touch empty file
            else:
                try:
                    os.remove(flag)
                except FileNotFoundError:
                    pass
            self._json({"ok": True, "result": "on" if on else "off"})
        except OSError as exc:
            self._json({"ok": False, "error": str(exc)}, code=502)

    def _post_pause(self, req):
        on = req.get("on", True)
        if not isinstance(on, bool):
            return self._bad('"on" must be true or false')
        sid = req.get("sid")
        if sid is not None and (not isinstance(sid, str) or not SID_RE.match(sid or "")):
            return self._bad('"sid" must be a session id when present')
        key = self._target_room(req, allow_bool_room=True)
        if key is None:
            return
        verb = "pause" if on else "resume"
        if sid:
            rc, out, err = run_comms([verb], key, sid=sid)
        else:
            # room-wide, attributed to the operator identity
            rc, out, err = run_comms([verb, "--room"], key)
        self._finish(rc, out, err)


# ------------------------------------------------------------------- main ----

def bind():
    # Fixture servers (tests, judges) probe a HIGH range so they never collide
    # with or get pkill'd alongside a live resident viewer on 7787-7796 (a
    # concurrent build wave once briefly 502'd the operator's phone this way).
    lo, hi = (8790, 8890) if FIXTURE else (7787, 7797)
    if REQ_PORT:
        candidates = [int(REQ_PORT)]
    else:
        candidates = list(range(lo, hi))
    for port in candidates:
        try:
            return ThreadingHTTPServer(("127.0.0.1", port), Handler), port
        except OSError:
            continue
    if REQ_PORT:
        sys.stderr.write("serve.sh: port %s is busy\n" % REQ_PORT)
    else:
        sys.stderr.write("serve.sh: no free port in %d-%d\n" % (lo, hi - 1))
    sys.exit(1)


def main():
    # SIGTERM (serve.sh signal forwarding, comms.sh kill, plain `kill <pid>`)
    # must tear down as cleanly as ctrl-c: unwind serve_forever via the same
    # KeyboardInterrupt path so the finally block removes viewer.json and the
    # port is freed immediately.
    def _term(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _term)

    server, port = bind()
    os.makedirs(room_dir(ROOM), exist_ok=True)
    mint_viewer_token()
    viewer_json = os.path.join(room_dir(ROOM), "viewer.json")
    with open(viewer_json, "w", encoding="utf-8") as f:
        json.dump({"pid": os.getpid(), "port": port,
                   "started_at_ms": int(time.time() * 1000)}, f)

    url = "http://localhost:%d" % port
    # The keyed URL is what a browser must open when tailnet fronting is
    # configured; without fronting the key is not required and the bare URL is
    # equivalent. Printed either way so a manually-opened tab has it available.
    keyed = "%s/#k=%s" % (url, CONSOLE_KEY)
    print("[agent-comms] viewer for room %s -> %s  (ctrl-c to stop)" % (ROOM, keyed))
    sys.stdout.flush()

    if not NO_OPEN:
        if sys.platform == "darwin":
            subprocess.Popen(["open", keyed])
        else:
            import webbrowser
            webbrowser.open(keyed)

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        try:
            server.server_close()
        except Exception:
            pass
        clear_viewer_token()
        v = read_json_file(viewer_json)
        if v and v.get("pid") == os.getpid():
            try:
                os.unlink(viewer_json)
            except OSError:
                pass


if __name__ == "__main__":
    main()
