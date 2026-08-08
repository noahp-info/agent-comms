# torn-line-tolerance — SPEC read discipline: readers parse with
# `fromjson? // empty`, so torn/corrupt lines in messages.jsonl are silently
# dropped — hook-inject and `log` keep working and deliver the valid lines.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" say "before-torn"
  expect_ok "say before-torn"

  feed=$(feed_file)
  # a torn write (truncated JSON) and a line of plain garbage
  printf '{"v":1,"ts":123,"kind":"say","tex\n' >> "$feed"
  printf 'this is not json at all\n' >> "$feed"

  verb "$A" "$REPO" say "clean-after-torn"
  expect_ok "say clean-after-torn"

  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject tolerates torn lines"
  ctx=$(ctx_of)
  assert_contains "$ctx" "before-torn" "valid line before the tear delivered"
  assert_contains "$ctx" "clean-after-torn" "valid line after the tear delivered"
  assert_not_contains "$ctx" "not json at all" "garbage lines never surface"

  verb "$A" "$REPO" log 10
  expect_ok "log verb tolerates torn lines"
  assert_contains "$HOOK_OUT" "clean-after-torn" "log shows the valid lines"
}
