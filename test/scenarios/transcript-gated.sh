# transcript-gated — SPEC v4 opt-in gate. Mirroring widens what the
# tailnet-exposed viewer discloses (full transcripts), so it is OFF by default
# and gated by a STATE-DIR flag, not merely hidden in the UI:
#   * with the flag absent, GET /api/transcript -> 403 (server-enforced, so a
#     stale client cannot pull transcripts);
#   * POST /api/transcript-mirror {on:true} (operator-authenticated, same auth
#     rule as other writes) CREATES the flag file and the GET now returns 200;
#   * {on:false} REMOVES the flag and the GET is 403 again.
# Asserts on HTTP status AND the flag file's presence (the durable state the
# gate turns on), so a UI-only or no-op stub fails on precise reasons.
#
# Runs viewer/server.py against this scenario's mktemp room + a fabricated
# AC_PROJECTS_DIR (never ~/.claude/projects).
. "$HARNESS_DIR/lib/v4.sh"

scenario_run() {
  make_projects_dir
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)
  if [ -z "$key" ]; then
    fail "room.json has no room_key"
  fi

  # A real transcript exists on disk — proving the 403 is the GATE talking,
  # not merely a missing file.
  append_transcript "$A" "$REPO" "$(tx_user "gated-hidden-prompt-xyz")"

  viewer_server_start_v4 "$key"

  flag=$(mirror_flag_file)

  # ---- default: flag absent -> 403, and NOT because the file is missing -----
  assert_file_absent "$flag" "mirror gate must default OFF (no flag file)"
  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 403 "flag absent -> GET /api/transcript is 403 (server-enforced gate)"
  assert_not_contains "$HTTP_BODY" "gated-hidden-prompt-xyz" "a 403 must not leak any transcript text"

  # ---- POST mirror on -> flag created, GET now authorized -------------------
  mirror_on
  assert_http_2xx "POST /api/transcript-mirror {on:true}"
  assert_file_exists "$flag" "enabling the mirror creates the state-dir flag file"
  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 200 "flag present -> GET /api/transcript is 200"
  assert_contains "$HTTP_BODY" "gated-hidden-prompt-xyz" "authorized read returns the transcript text"

  # ---- POST mirror off -> flag removed, GET 403 again ----------------------
  mirror_off
  assert_http_2xx "POST /api/transcript-mirror {on:false}"
  assert_file_absent "$flag" "disabling the mirror removes the flag file"
  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 403 "flag removed -> GET /api/transcript is 403 again"

  viewer_server_stop
}
