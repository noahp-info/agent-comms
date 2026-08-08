# broadcast-say-no-files — SPEC "hook-inject" filter: a `say` with NO files
# is a broadcast delivered to everyone; a `say` WITH files reaches only
# sessions whose own recent touches overlap those files.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" say "broadcast-hello-everyone"
  expect_ok "say broadcast"
  verb "$A" "$REPO" say "targeted-not-for-bob" --files backend/deep/zone.ts
  expect_ok "say with files"

  n=$(feed_count '.kind == "say"')
  assert_eq "$n" "2" "two say records in the feed"

  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob"
  ctx=$(ctx_of)
  assert_banner "$ctx" "inject context"
  assert_contains "$ctx" "broadcast-hello-everyone" "file-less say is a broadcast"
  # bob has no touches overlapping backend/deep/zone.ts
  assert_not_contains "$ctx" "targeted-not-for-bob" "targeted say must not reach non-overlapping session"
}
