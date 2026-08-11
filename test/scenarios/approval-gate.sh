# approval-gate — a gated command is denied until the operator grants approval
# for THAT EXACT command, and the grant is single use.
#
# This is the "remove the prize" half of the steer problem. steer cannot be
# authenticated against a same-user caller, so it must not be able to authorize
# anything; authority lives here instead, as a capability bound to one request
# and verified at a PreToolUse hook the model cannot decline to consult.
#
# The properties that make a leaked or forged grant useless are all asserted:
# binding to the command hash, single use, fail-closed with no viewer, and —
# the reason the loopback fail-open had to be fixed first — an unauthenticated
# caller cannot create a grant at all.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  # -- off by default: no flag file, nothing is gated ----------------------
  disable_approval
  hook_approve "$A" "$REPO" "git push origin main"
  expect_ok "hook-approve with the gate off"
  assert_allowed "the gate is inert until the operator enables it"

  # -- on, but the command is not in the gated list ------------------------
  enable_approval
  hook_approve "$A" "$REPO" "git status --short"
  expect_ok "hook-approve on a non-gated command"
  assert_allowed "an ungated command is never blocked"

  # -- gated + no viewer running -> fail CLOSED ----------------------------
  hook_approve "$A" "$REPO" "git push origin main"
  expect_ok "hook-approve with no viewer"
  assert_denied "no viewer means no way to approve, so deny"
  assert_contains "$HOOK_OUT" "no agent-comms viewer is running" "the denial says why"

  # -- with a viewer, a gated command is denied and a request is filed -----
  write_viewer_config "op@example.com"
  viewer_server_start "$key"
  CK=$(console_key_from_log)
  [ -n "$CK" ] || fail "no console key in the server log"

  CMD="git push origin main"
  hook_approve "$A" "$REPO" "$CMD"
  expect_ok "hook-approve for a gated command"
  assert_denied "a gated command is denied while no grant exists"
  assert_contains "$HOOK_OUT" "needs the operator's approval" "the denial explains the gate"

  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  assert_http_2xx "the console can list pending requests"
  assert_contains "$HTTP_BODY" "git push origin main" "the request records the exact command"
  RID=$(printf '%s' "$HTTP_BODY" | jq -r '.requests[0].req_id')
  [ -n "$RID" ] || fail "no req_id in the pending list"

  # -- an UNAUTHENTICATED caller cannot create a grant ---------------------
  # This is why the loopback fail-open had to be closed first: without it an
  # agent could POST here and approve its own request.
  http_request POST /api/approve --data "{\"req_id\":\"$RID\",\"room\":\"$key\"}"
  assert_eq "$HTTP_STATUS" "403" "a keyless caller cannot approve — no self-approval"

  hook_approve "$A" "$REPO" "$CMD"
  assert_denied "still denied after the unauthenticated approve attempt"

  # -- the operator approves, and only then does it run --------------------
  http_request POST /api/approve --header "X-AC-Console-Key: $CK" \
    --data "{\"req_id\":\"$RID\",\"room\":\"$key\"}"
  assert_http_2xx "the authenticated console approves the request"

  # A granted request must be RETIRED. Leaving it listed would let the operator
  # approve it twice — minting a second grant for a command meant to run once —
  # and would leave a row on screen that looks like the click did nothing.
  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  assert_not_contains "$HTTP_BODY" "$RID" "a granted request is removed from the pending list"

  hook_approve "$A" "$REPO" "$CMD"
  expect_ok "hook-approve after approval"
  assert_allowed "the approved command runs"

  # -- single use: the same command needs a fresh approval -----------------
  hook_approve "$A" "$REPO" "$CMD"
  assert_denied "a grant is consumed on use; a replay needs fresh approval"

  # -- binding: a grant never transfers to a DIFFERENT command -------------
  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  RID2=$(printf '%s' "$HTTP_BODY" | jq -r '.requests[0].req_id')
  [ -n "$RID2" ] || fail "expected a fresh pending request after the replay denial"
  http_request POST /api/approve --header "X-AC-Console-Key: $CK" \
    --data "{\"req_id\":\"$RID2\",\"room\":\"$key\"}"
  assert_http_2xx "approve the replayed request"

  hook_approve "$A" "$REPO" "git push origin --force main"
  assert_denied "a grant bound to one command must not authorize a different one"

  # and the original grant survived that attempt — it was never for that command
  hook_approve "$A" "$REPO" "$CMD"
  assert_allowed "the grant still applies to the exact command it was issued for"

  # -- an EXPIRED request is reported as such, not as "no such request" -----
  # A lapsed approval used to return a bare 404, indistinguishable from a broken
  # gate. Observed live: an approval arrived 16 minutes after a 15-minute
  # request and looked exactly like being denied again.
  hook_approve "$A" "$REPO" "terraform destroy"
  assert_denied "a second gated command is denied"
  http_request GET "/api/approvals?room=$key" --header "X-AC-Console-Key: $CK"
  RID3=$(printf '%s' "$HTTP_BODY" | jq -r '.requests[-1].req_id')
  [ -n "$RID3" ] || fail "no pending request for the second command"

  # age it past its own expiry, exactly as the clock would
  reqf="$(room_dir)/approvals/req-$RID3.json"
  [ -f "$reqf" ] || fail "request file $reqf is missing"
  tmpf="$SCEN_ROOT/expired.json"
  jq -c '.expires_ms = 1' "$reqf" > "$tmpf" && mv -f "$tmpf" "$reqf"

  http_request POST /api/approve --header "X-AC-Console-Key: $CK" \
    --data "{\"req_id\":\"$RID3\",\"room\":\"$key\"}"
  assert_eq "$HTTP_STATUS" "410" "approving an expired request returns 410, not a bare 404"
  assert_contains "$HTTP_BODY" "expired" "the response says the request expired"
  assert_contains "$HTTP_BODY" "file a" "and says the agent will file a fresh one"

  viewer_server_stop
}
