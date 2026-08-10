# remote-wake-and-scope — waking a session on demand from the console, and the
# room scoping that keeps one fronted viewer from reaching every project.
#
# Why the endpoint exists: waking previously happened ONLY as a side effect of
# approving a pending request, so an idle session holding unread DMs could not
# be reached from a phone at all — which is most of the point of remote access.
#
# Why scoping exists (audit F4): one authenticated session used to reach every
# room in the state dir, reading any project's feed and posting into it. That is
# broader than "the room you fronted" and surprising for anyone who fronts a
# single project on a tailnet.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  make_nudge_shim "/dev/ttys999" "count=1 focused=no"
  enable_nudge
  set_session_status "$A" idle
  write_viewer_config "op@example.com"
  viewer_server_start "$key"
  CK=$(console_key_from_log)
  [ -n "$CK" ] || fail "no console key in the server log"

  # -- waking requires full auth: it ends in keystrokes ---------------------
  http_request POST /api/nudge --data "{\"sid\":\"$A\"}"
  assert_eq "$HTTP_STATUS" "403" "an unauthenticated caller cannot wake a session"
  assert_eq "$(nudge_op_count type)" "0" "no keystrokes from a refused request"

  # -- the operator wakes an idle session on demand -------------------------
  http_request POST /api/nudge --header "X-AC-Console-Key: $CK" --data "{\"sid\":\"$A\"}"
  assert_http_2xx "the authenticated console wakes an idle session"
  assert_contains "$HTTP_BODY" '"nudged": true' "and reports that it worked"
  wait_for_contains "$NUDGE_LOG" "type" 50 "the wake types at the session's prompt"
  assert_eq "$(nudge_typed_payload)" "/comms log" "the payload is the fixed read-only verb"

  # -- a refusal is reported honestly, not as success ----------------------
  set_session_status "$A" busy
  http_request POST /api/nudge --header "X-AC-Console-Key: $CK" --data "{\"sid\":\"$A\"}"
  assert_contains "$HTTP_BODY" '"nudged": false' "a busy target is reported as not woken"
  assert_contains "$HTTP_BODY" "not idle" "with the engine's own reason"

  # -- a malformed sid never reaches the engine ----------------------------
  http_request POST /api/nudge --header "X-AC-Console-Key: $CK" --data '{"sid":"../../etc/passwd"}'
  assert_eq "$HTTP_STATUS" "400" "a malformed sid is rejected before shelling out"

  # -- room scoping (F4): another room is refused --------------------------
  other="$COMMS_STATE_DIR/other-room-abcd1234"
  mkdir -p "$other"
  printf '{"repo_root":"/tmp/other","room_key":"other-room-abcd1234","created_at_ms":1}\n' > "$other/room.json"
  : > "$other/messages.jsonl"

  http_request GET "/api/messages?since=0&room=other-room-abcd1234" --header "X-AC-Console-Key: $CK"
  assert_eq "$HTTP_STATUS" "403" "reads are scoped to the fronted room"
  http_request POST /api/say --header "X-AC-Console-Key: $CK" \
    --data '{"text":"cross-room-write","room":"other-room-abcd1234"}'
  assert_eq "$HTTP_STATUS" "403" "writes are scoped to the fronted room"
  if [ -s "$other/messages.jsonl" ]; then
    fail "a refused cross-room write must leave the other room untouched"
  fi

  http_request GET "/api/rooms" --header "X-AC-Console-Key: $CK"
  assert_http_2xx "room list still works"
  assert_not_contains "$HTTP_BODY" "other-room-abcd1234" \
    "the room list must not disclose other projects' rooms (or their repo paths)"

  # -- the escape hatch restores the old behaviour -------------------------
  : > "$COMMS_STATE_DIR/allow-cross-room"
  http_request GET "/api/messages?since=0&room=other-room-abcd1234" --header "X-AC-Console-Key: $CK"
  assert_http_2xx "allow-cross-room re-enables cross-room reads"
  rm -f "$COMMS_STATE_DIR/allow-cross-room"

  viewer_server_stop
}
