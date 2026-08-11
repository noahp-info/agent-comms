# test/lib/v5.sh — helpers for the operator-boundary + nudge scenarios.
#
# Sourced by a scenario ON TOP of harness.sh (and usually lib/v2.sh). Defines
# functions only; safe to source twice. bash 3.2 / BSD userland compatible.
#
# Adds:
#   * register_caller_session / clear_caller_session
#         make `caller_sid` resolve (or not), i.e. simulate the engine being
#         invoked from INSIDE a Claude Code session vs from an operator shell
#   * set_session_status    flip a fake session's registry status
#   * write_viewer_token / clear_viewer_token_file
#   * make_nudge_shim       fake terminal backend: logs every op, answers the
#                           tty/probe queries from variables the scenario sets

# ------------------------------------------------------- caller provenance

# register_caller_session <sid>
# caller_sid walks the real process ancestry looking for a pid registered in
# $COMMS_SESSIONS_DIR. The harness points that at a scenario-local temp dir, so
# by default NO real ancestor is registered and the engine correctly reads as an
# operator shell. Registering the harness's own pid ($$ — an ancestor of every
# engine invocation) is how a scenario says "now we are an agent session".
register_caller_session() {
  local sid="$1"
  jq -cn --arg pid "$$" --arg sid "$sid" --arg now "$COMMS_NOW_MS" \
    '{pid: ($pid | tonumber), sessionId: $sid, cwd: ".", name: "caller-session",
      status: "busy", updatedAt: ($now | tonumber)}' \
    > "$COMMS_SESSIONS_DIR/$$.json"
}

clear_caller_session() {
  rm -f "$COMMS_SESSIONS_DIR/$$.json" 2>/dev/null || true
}

# set_session_status <sid> <busy|shell|idle|waiting>
set_session_status() {
  local sid="$1" st="$2" pid f tmp
  pid=$(session_pid "$sid")
  [ -n "$pid" ] || fail "set_session_status: no pid for sid $sid"
  f="$COMMS_SESSIONS_DIR/$pid.json"
  [ -f "$f" ] || fail "set_session_status: no registry file $f"
  tmp="$SCEN_ROOT/regtmp.$$"
  jq -c --arg st "$st" --arg now "$COMMS_NOW_MS" \
    '.status = $st | .updatedAt = ($now | tonumber)' "$f" > "$tmp" \
    && mv -f "$tmp" "$f"
}

# ------------------------------------------------------------ viewer token

write_viewer_token() { # <token>
  printf '%s\n' "$1" > "$(room_dir)/viewer-token"
  chmod 600 "$(room_dir)/viewer-token" 2>/dev/null || true
}

clear_viewer_token_file() {
  rm -f "$(room_dir)/viewer-token" "$COMMS_STATE_DIR/viewer-token" 2>/dev/null || true
}

# -------------------------------------------------------------- nudge shim

# make_nudge_shim [tty] [probe-answer]
# Fake terminal backend. Logs every op to $NUDGE_LOG so a scenario can assert
# exactly which keystrokes were sent — and, more importantly, that NONE were
# sent when a gate should have refused. Answers `tty` and `probe` from the
# values baked in here, so the suite never depends on a real controlling
# terminal (CI runners have none) or on iTerm2 being installed.
make_nudge_shim() {
  local tty="${1:-/dev/ttys999}" probe="${2:-count=1 focused=no}"
  NUDGE_LOG="$SCEN_ROOT/nudge-invocations.log"
  : > "$NUDGE_LOG"
  mkdir -p "$SCEN_ROOT/shim-nudge"
  cat > "$SCEN_ROOT/shim-nudge/backend" << EOF
#!/bin/sh
# args: <op> <tty-or-pid> <payload>
printf '%s\t%s\t%s\n' "\$1" "\$2" "\$3" >> "$NUDGE_LOG"
case "\$1" in
  tty)   printf '%s\n' "$tty" ;;
  probe) printf '%s\n' "$probe" ;;
  type)  : ;;
  enter) : ;;
  *)     exit 1 ;;
esac
exit 0
EOF
  chmod +x "$SCEN_ROOT/shim-nudge/backend"
  COMMS_NUDGE_BACKEND="$SCEN_ROOT/shim-nudge/backend"
  export COMMS_NUDGE_BACKEND
}

nudge_ops() { # -> the op column, one per line, in order
  cut -f1 "$NUDGE_LOG" 2>/dev/null || true
}

nudge_op_count() { # <op> -> how many times that op was invoked
  local n
  n=$(cut -f1 "$NUDGE_LOG" 2>/dev/null | grep -c "^$1\$" 2>/dev/null) || n=0
  printf '%s\n' "$(printf '%s' "$n" | tr -d ' ')"
}

# payload the shim was asked to type (third column of the `type` row)
nudge_typed_payload() {
  awk -F '\t' '$1 == "type" { print $3; exit }' "$NUDGE_LOG" 2>/dev/null || true
}

enable_nudge()  { : > "$COMMS_STATE_DIR/nudge-enabled"; }
disable_nudge() { rm -f "$COMMS_STATE_DIR/nudge-enabled" 2>/dev/null || true; }

# --------------------------------------------- viewer fronting / console key

# write_viewer_config <allowed-login> — marks tailnet fronting as configured,
# which is what flips the server from "loopback is the whole perimeter" to
# "loopback is ambiguous, prove you are the browser".
write_viewer_config() {
  jq -cn --arg l "$1" '{allowed_login: $l, port: 7787}' \
    > "$COMMS_STATE_DIR/viewer-config.json"
}

clear_viewer_config() {
  rm -f "$COMMS_STATE_DIR/viewer-config.json" 2>/dev/null || true
}

# console_key_from_log — the key is minted per launch and lives only in the
# server's memory; the launch URL it prints is the one place a client can get it.
console_key_from_log() {
  sed -n 's|.*#k=\([A-Za-z0-9_-][A-Za-z0-9_-]*\).*|\1|p' \
    "$SCEN_ROOT/server.log" 2>/dev/null | head -1
}

# ------------------------------------------------------------ approval gate

# hook_approve <sid> <cwd> <command> — PreToolUse Bash envelope for hook-approve
hook_approve() {
  hook "$1" "$2" hook-approve \
    "$(jq -cn --arg c "$3" '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}}')"
}

enable_approval()  { : > "$COMMS_STATE_DIR/approval-required"; }
disable_approval() { rm -f "$COMMS_STATE_DIR/approval-required" 2>/dev/null || true; }

# assert_denied <label> — hook-approve refused the command
assert_denied() {
  assert_json "$HOOK_OUT" '.hookSpecificOutput.permissionDecision == "deny"' "$1"
}

# assert_allowed <label> — hook-approve stayed silent (silence == allow)
assert_allowed() {
  if printf '%s' "${HOOK_OUT:-}" | grep -q "permissionDecision"; then
    fail "$1: expected a silent allow, got: $HOOK_OUT"
  fi
}
