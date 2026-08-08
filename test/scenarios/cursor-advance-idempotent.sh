# cursor-advance-idempotent — SPEC "hook-inject": after a message is
# delivered the cursor advances to the feed size, and a second injection
# with nothing new is completely silent (no redelivery).
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" say "one-time-message"
  expect_ok "say"

  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "first hook-inject"
  ctx=$(ctx_of)
  assert_banner "$ctx" "first inject"
  assert_contains "$ctx" "one-time-message" "message delivered on first inject"

  sz=$(file_size "$(feed_file)")
  assert_eq "$(cursor_of "$B")" "$sz" "cursor advanced to feed size"

  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "second hook-inject"
  assert_empty "$HOOK_OUT" "second inject must not redeliver anything"
  assert_eq "$(cursor_of "$B")" "$sz" "cursor unchanged when feed unchanged"
}
