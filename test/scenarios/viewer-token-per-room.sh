# viewer-token-per-room — two viewers for two different repos must not clobber
# each other's token.
#
# Regression guard for a failure that cost a live approval. The token lived at
# $COMMS_STATE_DIR/viewer-token — one path for the whole machine. Starting a
# second viewer for another repo overwrote it, and the FIRST viewer then
# rejected its own token forever. Consequences, all silent:
#
#   * grant_ok got 403 from /api/approval, indistinguishable from "no grant"
#   * the operator clicked Approve, saw success, and the agent stayed denied
#   * nothing in any log said why
#
# Rooms are per-repo and running several at once is ordinary usage, so this was
# not an edge case. The token is now per-room, and a failure to CONSULT the
# viewer is reported differently from a genuine "not approved".
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  # a second room in the SAME state dir, as a second repo would create.
  # NOTE: explicit paths throughout — the harness's room_dir() returns the first
  # room dir it globs, which is not necessarily the one under test once a second
  # room exists.
  other="$COMMS_STATE_DIR/other-repo-99887766"
  mkdir -p "$other"
  printf '{"repo_root":"/tmp/other","room_key":"other-repo-99887766","created_at_ms":1}\n' > "$other/room.json"
  : > "$other/messages.jsonl"

  viewer_server_start "$key"
  FIRST_TOKEN=$(cat "$COMMS_STATE_DIR/$key/viewer-token" 2>/dev/null || true)
  if [ -z "$FIRST_TOKEN" ]; then
    fail "the viewer must write its token into the ROOM dir, not the state-dir root"
  fi

  # start a second viewer for the other room, then confirm the first token stands
  SERVER_PID_1=$SERVER_PID
  SERVER_URL_1=$SERVER_URL
  viewer_server_start "other-repo-99887766"
  SECOND_TOKEN=$(cat "$other/viewer-token" 2>/dev/null || true)
  if [ -z "$SECOND_TOKEN" ]; then
    fail "the second viewer wrote no token into its own room dir"
  fi
  if [ "$FIRST_TOKEN" = "$SECOND_TOKEN" ]; then
    fail "two viewers minted the same token — they are sharing one file again"
  fi
  STILL=$(cat "$COMMS_STATE_DIR/$key/viewer-token" 2>/dev/null || true)
  assert_eq "$STILL" "$FIRST_TOKEN" \
    "starting a second viewer must NOT overwrite the first room's token"

  # and the first viewer still honours its own token
  SERVER_URL=$SERVER_URL_1
  http_request GET "/api/approval?hash=deadbeef" --header "X-AC-Viewer-Token: $FIRST_TOKEN"
  assert_http_2xx "the first viewer still accepts its own token after a second one starts"
  assert_contains "$HTTP_BODY" '"granted": false' "no grant exists for an unapproved hash"

  http_request GET "/api/approval?hash=deadbeef" --header "X-AC-Viewer-Token: $SECOND_TOKEN"
  assert_eq "$HTTP_STATUS" "403" "the other room's token must not authenticate here"

  viewer_server_stop
}
