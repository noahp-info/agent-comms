# transcript-tail — SPEC v4 incremental tail. The initial load (since absent/0)
# returns the transcript so far plus a `next` byte offset; a subsequent poll
# with since=<next> returns ONLY the turns appended after that offset (and a
# larger next). Mirrors the every-1-2s tailing the Terminal tab does.
# Asserts the new poll contains the appended turns and NOT the earlier ones,
# and that next advances — so a "return the whole file every time" stub fails.
. "$HARNESS_DIR/lib/v4.sh"

scenario_run() {
  make_projects_dir
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  append_transcript "$A" "$REPO" "$(tx_user "TAIL_FIRST_prompt")"
  append_transcript "$A" "$REPO" "$(tx_assistant_text "TAIL_FIRST_reply")"

  viewer_server_start_v4 "$key"
  mirror_on
  assert_http_2xx "enable mirror"

  # ---- initial load: everything so far + a next offset ----------------------
  get_transcript "$A" 0
  assert_eq "$HTTP_STATUS" 200 "initial GET /api/transcript 200"
  assert_contains "$HTTP_BODY" "TAIL_FIRST_prompt" "initial load returns the existing turns"
  next1=$(transcript_next)
  case "$next1" in
    ''|*[!0-9]*) fail "initial response has no numeric next offset (got '$next1')" ;;
  esac
  if [ "$next1" -le 0 ]; then
    fail "initial next offset must be > 0 for a non-empty transcript (got $next1)"
  fi

  # ---- append new turns, then poll from the saved offset --------------------
  append_transcript "$A" "$REPO" "$(tx_user "TAIL_SECOND_prompt")"
  append_transcript "$A" "$REPO" "$(tx_assistant_text "TAIL_SECOND_reply")"

  get_transcript "$A" "$next1"
  assert_eq "$HTTP_STATUS" 200 "incremental GET /api/transcript 200"
  assert_contains "$HTTP_BODY" "TAIL_SECOND_prompt" "since=<next> returns the newly appended turns"
  assert_contains "$HTTP_BODY" "TAIL_SECOND_reply" "since=<next> returns the new assistant reply"
  assert_not_contains "$HTTP_BODY" "TAIL_FIRST_prompt" "since=<next> must NOT re-return the earlier turns"
  assert_not_contains "$HTTP_BODY" "TAIL_FIRST_reply" "since=<next> must NOT re-return the earlier reply"

  next2=$(transcript_next)
  case "$next2" in
    ''|*[!0-9]*) fail "incremental response has no numeric next offset (got '$next2')" ;;
  esac
  if [ "$next2" -le "$next1" ]; then
    fail "next offset must advance past the appended bytes ($next2 <= $next1)"
  fi

  viewer_server_stop
}
