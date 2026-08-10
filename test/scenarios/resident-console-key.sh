# resident-console-key — `serve.sh --resident` must surface the console key.
#
# Regression guard for a bug that shipped and immediately broke a live viewer.
# The key was minted inside server.py and printed on ITS stdout — but --resident
# detaches the server, so serve.sh prints the launch line itself and the key was
# never reachable. With tailnet fronting configured that is fatal: the browser
# cannot authenticate, and every API call 403s, while the bare URL looks fine.
#
# The key is now generated in serve.sh and exported, so the printed (and opened)
# URL carries it. server.py still mints its own when launched directly.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)
  write_viewer_config "op@example.com"

  local sh="$ROOT_DIR/viewer/serve.sh" out port url ck
  [ -f "$sh" ] || fail "viewer/serve.sh is missing"

  port=$(free_port)
  # Shared CI runners cold-start python3 slowly; scale the launcher's own
  # startup poll the same way the harness scales its wall-time budgets.
  out=$(cd "$REPO" && COMMS_STATE_DIR="$COMMS_STATE_DIR" \
        COMMS_SESSIONS_DIR="$COMMS_SESSIONS_DIR" \
        COMMS_NAMES_FILE="$COMMS_NAMES_FILE" \
        AC_STARTUP_SLACK="${HARNESS_TIMING_SLACK:-1}" \
        /bin/bash "$sh" --room "$key" --port "$port" --no-open --resident 2>&1) || true

  case "$out" in
    *"resident viewer"*) : ;;
    *) fail "serve.sh --resident did not report a running viewer (got: $out)" ;;
  esac

  # record the pid for teardown before asserting anything that can fail
  vpid=$(jq -r '.pid // empty' "$(room_dir)/viewer.json" 2>/dev/null) || vpid=""
  [ -n "$vpid" ] && printf '%s\n' "$vpid" >> "$SCEN_ROOT/pids"

  assert_contains "$out" "#k=" "the resident launch line must carry the console key"

  ck=$(printf '%s\n' "$out" | sed -n 's|.*#k=\([A-Za-z0-9_-][A-Za-z0-9_-]*\).*|\1|p' | head -1)
  if [ -z "$ck" ]; then
    fail "could not parse a console key out of: $out"
  fi

  # and it must actually authorize against the detached server
  SERVER_URL="http://127.0.0.1:$port"
  http_request GET /api/roster
  assert_eq "$HTTP_STATUS" "403" "fronted resident server refuses a keyless read"
  http_request GET /api/roster --header "X-AC-Console-Key: $ck"
  assert_eq "$HTTP_STATUS" "200" "the printed console key authorizes against the resident server"

  [ -n "$vpid" ] && kill "$vpid" 2>/dev/null
  return 0
}
