# transcript-missing — SPEC v4 graceful degradation. A sid whose transcript
# file does not exist (same-machine but not yet written, or on another host and
# unreadable) must yield 200 with an EMPTY lines array — "not available", never
# a 404 and never a crash. Asserts 200 + empty lines + that the server is still
# alive and serving afterward (a subsequent request succeeds).
. "$HARNESS_DIR/lib/v4.sh"

scenario_run() {
  make_projects_dir
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  # Deliberately write NO transcript file for A.
  if [ -e "$(transcript_path "$A" "$REPO")" ]; then
    fail "internal: no transcript file should exist for this test"
  fi

  viewer_server_start_v4 "$key"
  mirror_on
  assert_http_2xx "enable mirror"

  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 200 "missing transcript file -> 200 (graceful), not 404"
  assert_json "$HTTP_BODY" '.lines | type == "array" and length == 0' "missing file -> empty lines array"

  # The server must not have crashed on the missing file — it still serves.
  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 200 "server still alive after a missing-file request"
  http_request GET /api/room
  assert_http_2xx "server still serving other endpoints after missing transcript"

  viewer_server_stop
}
