# rotation-cursor-reset — SPEC "Rotation": a >5MB feed is archived by
# hook-join (never by warn/inject), and a reader whose cursor now exceeds
# the (smaller) feed size resets to 0, still delivers the newest messages
# (64KB tail bound), and re-anchors the cursor to the real size.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" say "pre-rotation"
  expect_ok "say pre-rotation"
  advance_ms 500
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob (pre-rotation)"

  rd=$(room_dir)
  feed=$(feed_file)
  inflate_feed "$feed" 5400000
  sz=$(file_size "$feed")
  if [ "$sz" -le 5242880 ]; then
    fail "test setup: feed inflation failed (size $sz)"
  fi

  advance_ms 5000
  hook_join "$A" "$REPO"
  expect_ok "hook-join triggers rotation"
  if [ ! -d "$rd/archive" ]; then
    fail "archive/ directory missing after rotation"
  fi
  arch_n=$(ls "$rd/archive" | wc -l | tr -d ' ')
  assert_eq "$arch_n" "1" "exactly one archive file after rotation"
  sz_after=$(file_size "$feed")
  if [ "$sz_after" -ge 1048576 ]; then
    fail "messages.jsonl was not rotated (still $sz_after bytes)"
  fi

  # simulate a reader whose cursor points past the end of the rotated feed
  mkdir -p "$rd/cursors"
  printf '999999999' > "$rd/cursors/$B"

  verb "$A" "$REPO" say "after-rotation"
  expect_ok "say after-rotation"
  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob (post-rotation)"
  assert_contains "$(ctx_of)" "after-rotation" "message delivered after cursor reset"
  assert_eq "$(cursor_of "$B")" "$(file_size "$feed")" "cursor re-anchored to new feed size"
}
