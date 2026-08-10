# approve-wakes-session — approving a request wakes the blocked session (A3).
#
# Without this the remote workflow is broken in the middle: the operator approves
# from a phone, and the grant then sits unused until a human walks back to the
# keyboard and presses enter — which is exactly the wait remote approval exists
# to remove. This is what the nudge was built for; the pieces only compose if
# approving actually triggers it.
#
# Also pins the inverse: with nudge OFF, approving still succeeds and simply
# reports that nothing was woken. Approval must never depend on the nudge.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  enable_approval
  make_nudge_shim "/dev/ttys999" "count=1 focused=no"
  set_session_status "$A" idle
  write_viewer_config "op@example.com"
  viewer_server_start "$key"
  CK=$(console_key_from_log)
  [ -n "$CK" ] || fail "no console key in the server log"

  CMD="terraform apply -auto-approve"

  # -- nudge OFF: approval still works, it just wakes nobody ---------------
  disable_nudge
  hook_approve "$A" "$REPO" "$CMD"
  assert_denied "gated command denied while unapproved"
  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  RID=$(printf '%s' "$HTTP_BODY" | jq -r '.requests[0].req_id')
  [ -n "$RID" ] || fail "no pending request filed"

  http_request POST /api/approve --header "X-AC-Console-Key: $CK" \
    --data "{\"req_id\":\"$RID\",\"room\":\"$key\"}"
  assert_http_2xx "approve succeeds with the nudge disabled"
  assert_contains "$HTTP_BODY" '"nudged": false' "and reports that nothing was woken"
  assert_eq "$(nudge_op_count type)" "0" "no keystrokes while the nudge is off"

  hook_approve "$A" "$REPO" "$CMD"
  assert_allowed "the approval itself still worked"

  # -- nudge ON: approving wakes the blocked session -----------------------
  enable_nudge
  make_nudge_shim "/dev/ttys999" "count=1 focused=no"
  advance_ms 600000
  set_session_status "$A" idle

  hook_approve "$A" "$REPO" "$CMD"
  assert_denied "single use: the next run needs a fresh approval"
  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  RID2=$(printf '%s' "$HTTP_BODY" | jq -r '.requests[0].req_id')
  [ -n "$RID2" ] || fail "no fresh pending request"

  http_request POST /api/approve --header "X-AC-Console-Key: $CK" \
    --data "{\"req_id\":\"$RID2\",\"room\":\"$key\"}"
  assert_http_2xx "approve with the nudge enabled"
  wait_for_contains "$NUDGE_LOG" "type" 50 "approving an idle session types at its prompt"
  assert_eq "$(nudge_typed_payload)" "/comms log" "the wake payload is still the fixed read-only verb"

  viewer_server_stop
}
