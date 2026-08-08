#!/usr/bin/env bash
#
# agent-comms viewer -- remote.sh
#
#   remote.sh enable  [--room <key>]
#   remote.sh disable [--room <key>]
#   remote.sh status  [--room <key>]
#
# Fronts the RUNNING local viewer server with `tailscale serve` so the human
# operator can reach the console from other devices on their own tailnet
# (phone, laptop) over TLS, with identity provided by Tailscale.
#
#   enable   read the room's viewer.json (the server must already be running,
#            e.g. `comms.sh watch --resident`), read the operator's tailnet
#            login from `tailscale status --json`, write viewer-config.json
#            ({"allowed_login": "<login>", "port": N}) into the room dir, then
#            run `tailscale serve` to proxy HTTPS on the tailnet to the
#            loopback port. Refuses (clear message, exit 1) if tailscale is
#            absent or logged out, or if no viewer is running.
#   disable  clear the `tailscale serve` proxy and remove viewer-config.json
#            (the server drops back to loopback-only).
#   status   report tailscale state, the running viewer, the fronting config,
#            and the current `tailscale serve status`.
#
# Security model:
#   - The viewer server itself ALWAYS binds 127.0.0.1 only. `tailscale serve`
#     terminates TLS on the tailnet and proxies to loopback, attaching the
#     verified Tailscale identity headers (Tailscale-User-Login) to each
#     request.
#   - Enabling remote changes NOTHING for local access: a loopback request
#     that carries no Tailscale identity headers is always authorized,
#     fronting or not. Any local process already has direct comms.sh access,
#     so loopback adds no privilege — the operator's own desktop browser
#     keeps working before, during, and after `enable`.
#   - A request that DOES carry a Tailscale-User-Login header (i.e. one that
#     came through the proxy) is accepted only when fronting is configured
#     (viewer-config.json exists) AND the header equals its allowed_login.
#     Any other identity — another member of a shared tailnet, a device on a
#     different account — gets 403 with zero state change.
#   - This script NEVER uses `tailscale funnel`. Funnel exposes a port to the
#     public internet; agent-comms remote access is tailnet-only, by design.
#
# bash 3.2 / BSD userland compatible. jq required. Honors COMMS_STATE_DIR /
# COMMS_DISABLED like every other entry point. The only writes are
# viewer-config.json inside the room's own state dir (mktemp+mv).

set -uo pipefail

if [ -n "${COMMS_DISABLED:-}" ]; then
  exit 0
fi

STATE_DIR="${COMMS_STATE_DIR:-$HOME/.claude/.state/comms}"

usage() {
  cat <<'USAGE'
usage: remote.sh enable|disable|status [--room <key>]

  enable    front the running viewer with `tailscale serve` (tailnet-only TLS)
  disable   stop fronting and remove viewer-config.json (back to loopback-only)
  status    report tailscale + fronting state for the room

  --room <key>   target an explicit room key instead of resolving from cwd
USAGE
}

die() {
  echo "remote.sh: $*" >&2
  exit 1
}

ACTION="${1:-}"
case "$ACTION" in
  enable|disable|status) shift ;;
  -h|--help|'') usage; [ -n "$ACTION" ] && exit 0; exit 1 ;;
  *) echo "remote.sh: unknown action: $ACTION" >&2; usage >&2; exit 1 ;;
esac

ROOM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --room)
      [ $# -ge 2 ] || die "--room needs a value"
      ROOM="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "remote.sh: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required but not found on PATH"

# ------------------------------------------------------------ room resolve --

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

pid_alive() {
  kill -0 "$1" 2>/dev/null
}

viewer_pid_of() { # <room-dir> -> echoes pid if viewer.json parses and pid is alive
  local vj="$1/viewer.json" pid
  [ -f "$vj" ] || return 1
  pid=$(jq -r '.pid // empty' "$vj" 2>/dev/null)
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  pid_alive "$pid" || return 1
  printf '%s\n' "$pid"
}

# When cwd is not a git repo and --room was not given, fall back to the one
# room (if exactly one) that has a live viewer running.
scan_for_live_viewer_room() {
  local d found="" count=0
  for d in "$STATE_DIR"/*/; do
    [ -d "$d" ] || continue
    if viewer_pid_of "${d%/}" >/dev/null; then
      found="$(basename "${d%/}")"
      count=$((count + 1))
    fi
  done
  if [ "$count" -eq 1 ]; then
    ROOM="$found"
    return 0
  fi
  if [ "$count" -gt 1 ]; then
    echo "remote.sh: multiple rooms have a running viewer — pick one with --room <key>:" >&2
    for d in "$STATE_DIR"/*/; do
      [ -d "$d" ] || continue
      viewer_pid_of "${d%/}" >/dev/null && echo "  $(basename "${d%/}")" >&2
    done
    exit 1
  fi
  return 1
}

if [ -z "$ROOM" ]; then
  resolve_room_from_cwd || scan_for_live_viewer_room \
    || die "cannot resolve a room: not inside a git repository and no room has a running viewer (use --room <key>)"
fi

ROOM_DIR="$STATE_DIR/$ROOM"
CONFIG="$ROOM_DIR/viewer-config.json"

# -------------------------------------------------------- tailscale helpers --

TS_JSON=""

require_tailscale_binary() {
  command -v tailscale >/dev/null 2>&1 || die "tailscale is not installed (or not on PATH).
Remote access needs Tailscale on this machine AND on the device you'll connect from.
Install it from https://tailscale.com/download, run \`tailscale up\`, then retry.
Nothing was changed; the viewer stays loopback-only."
}

load_tailscale_status() {
  TS_JSON=$(tailscale status --json 2>/dev/null) \
    || die "\`tailscale status --json\` failed — is the tailscale daemon running?
Start Tailscale and log in (\`tailscale up\`), then retry. Nothing was changed."
  printf '%s' "$TS_JSON" | jq empty 2>/dev/null \
    || die "\`tailscale status --json\` did not return valid JSON. Nothing was changed."
}

ts_field() { # <jq expr> -> value or empty
  printf '%s' "$TS_JSON" | jq -r "$1 // empty" 2>/dev/null
}

require_logged_in() {
  local state
  state=$(ts_field '.BackendState')
  if [ "$state" != "Running" ]; then
    die "tailscale is not logged in / not running (BackendState: ${state:-unknown}).
Run \`tailscale up\` and finish login, then retry. Nothing was changed."
  fi
}

tailnet_login() { # the operator's tailnet login (matches the Tailscale-User-Login header)
  local uid login
  uid=$(ts_field '.Self.UserID')
  login=""
  if [ -n "$uid" ]; then
    login=$(ts_field ".User[\"$uid\"].LoginName")
  fi
  [ -n "$login" ] || login=$(ts_field '.CurrentTailnet.Name')
  printf '%s\n' "$login"
}

machine_dns_name() { # e.g. mymachine.my-tailnet.ts.net (no trailing dot)
  local dns
  dns=$(ts_field '.Self.DNSName')
  printf '%s\n' "${dns%.}"
}

# ------------------------------------------------------------------ actions --

do_enable() {
  require_tailscale_binary
  load_tailscale_status
  require_logged_in

  local login dns pid port
  login=$(tailnet_login)
  [ -n "$login" ] || die "could not determine the tailnet login from \`tailscale status --json\`.
Nothing was changed."
  dns=$(machine_dns_name)

  [ -d "$ROOM_DIR" ] || die "no comms state for room '$ROOM' under $STATE_DIR"
  pid=$(viewer_pid_of "$ROOM_DIR") \
    || die "no running viewer for room '$ROOM'.
Start one that survives the page closing, then retry:
  ~/.claude/scripts/comms.sh watch --resident"
  port=$(jq -r '.port // empty' "$ROOM_DIR/viewer.json" 2>/dev/null)
  case "$port" in
    ''|*[!0-9]*) die "viewer.json for room '$ROOM' has no valid port" ;;
  esac

  # Write viewer-config.json (atomic) BEFORE fronting: from the moment the
  # proxy is up, the server must already be enforcing the identity check.
  local tmp
  tmp=$(mktemp "$ROOM_DIR/.viewer-config.XXXXXX") || die "mktemp failed in $ROOM_DIR"
  if ! jq -n --arg login "$login" --argjson port "$port" \
       '{allowed_login: $login, port: $port}' > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    die "failed to write viewer-config.json"
  fi
  mv "$tmp" "$CONFIG" || { rm -f "$tmp"; die "failed to move viewer-config.json into place"; }

  # Tailnet-only fronting. NEVER `tailscale funnel` — that would be public.
  if ! tailscale serve --bg --https=443 "http://127.0.0.1:$port"; then
    rm -f "$CONFIG"
    die "\`tailscale serve\` failed — fronting is NOT enabled and viewer-config.json was removed."
  fi

  echo "remote access enabled for room '$ROOM'"
  echo "  local server : http://127.0.0.1:$port (loopback bind, unchanged —"
  echo "                 local requests without Tailscale identity headers stay"
  echo "                 authorized, so browsing on this machine keeps working)"
  if [ -n "$dns" ]; then
    echo "  tailnet URL  : https://$dns/"
  else
    echo "  tailnet URL  : https://<this-machine's tailscale DNS name>/"
  fi
  echo "  allowed login: $login — tailnet requests are accepted only as this"
  echo "                 login; any other Tailscale identity gets 403"
  echo "  exposure     : your tailnet only — tailscale serve, never funnel"
  echo
  echo "Tip: keep the server alive without a page open via \`comms.sh watch --resident\`;"
  echo "stop everything with \`comms.sh kill\` and \`remote.sh disable\`."
}

do_disable() {
  local had_config=0 rc=0
  [ -f "$CONFIG" ] && had_config=1

  # Remove the fronting config first: a lingering viewer-config.json would
  # keep the recorded tailnet login authorized even though the operator asked
  # to turn remote off. (Local loopback access is unaffected either way —
  # requests without identity headers are always authorized.)
  rm -f "$CONFIG"

  if command -v tailscale >/dev/null 2>&1; then
    if ! tailscale serve --https=443 off 2>/dev/null; then
      # Older/newer CLI variants: fall back to a full reset of serve config.
      tailscale serve reset 2>/dev/null || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
      echo "remote.sh: warning: could not clear the tailscale serve proxy — run \`tailscale serve reset\` manually." >&2
      echo "remote.sh: warning: until it is cleared, tailnet requests will still reach the server but get 403 (fronting config removed)." >&2
      echo "remote access PARTIALLY disabled for room '$ROOM' — the serve proxy is still up; tailnet requests now get 403 (fronting config removed). Local access on this machine is unchanged."
      exit 1
    fi
    echo "remote access disabled for room '$ROOM' — the tailnet can no longer reach the viewer; local access on this machine is unchanged."
  else
    echo "remote.sh: tailscale is not installed — no proxy to clear." >&2
    if [ "$had_config" -eq 1 ]; then
      echo "remote access disabled for room '$ROOM': stale viewer-config.json removed; local access on this machine is unchanged."
    else
      echo "remote access was not enabled for room '$ROOM'; nothing to do."
    fi
  fi
}

do_status() {
  echo "room        : $ROOM"
  echo "state dir   : $ROOM_DIR"

  local pid port
  if pid=$(viewer_pid_of "$ROOM_DIR"); then
    port=$(jq -r '.port // "?"' "$ROOM_DIR/viewer.json" 2>/dev/null)
    echo "viewer      : running (pid $pid, http://127.0.0.1:$port)"
  else
    echo "viewer      : not running (start with \`comms.sh watch --resident\`)"
  fi

  if [ -f "$CONFIG" ]; then
    local login cport
    login=$(jq -r '.allowed_login // "?"' "$CONFIG" 2>/dev/null)
    cport=$(jq -r '.port // "?"' "$CONFIG" 2>/dev/null)
    echo "fronting    : configured (allowed_login: $login, port: $cport)"
    echo "              tailnet requests must present this login (else 403);"
    echo "              local requests without identity headers are unaffected"
  else
    echo "fronting    : not configured — reachable from this machine only;"
    echo "              a request carrying a Tailscale identity header is refused (403)"
  fi

  if ! command -v tailscale >/dev/null 2>&1; then
    echo "tailscale   : NOT INSTALLED — remote access unavailable on this machine"
    return 0
  fi

  local state dns login2
  if TS_JSON=$(tailscale status --json 2>/dev/null) && printf '%s' "$TS_JSON" | jq empty 2>/dev/null; then
    state=$(ts_field '.BackendState')
    echo "tailscale   : installed (BackendState: ${state:-unknown})"
    if [ "$state" = "Running" ]; then
      login2=$(tailnet_login)
      dns=$(machine_dns_name)
      [ -n "$login2" ] && echo "login       : $login2"
      [ -n "$dns" ]    && echo "tailnet URL : https://$dns/ (when fronting is enabled)"
    fi
  else
    echo "tailscale   : installed, but \`tailscale status --json\` failed (daemon not running?)"
  fi

  echo "serve state :"
  tailscale serve status 2>/dev/null | sed 's/^/  /' || echo "  (unavailable)"
}

case "$ACTION" in
  enable)  do_enable ;;
  disable) do_disable ;;
  status)  do_status ;;
esac
