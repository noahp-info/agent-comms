# subagent-burst-dedup — SPEC "hook-touch": a burst of edits to the same
# path from one session (the subagent pattern) produces exactly ONE `touch`
# feed record inside the 10-minute dedup window; after the window expires a
# new touch produces a second record.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"

  i=1
  while [ "$i" -le 5 ]; do
    hook_touch "$A" "$REPO" "$REPO/backend/burst/hot.ts"
    expect_ok "hook-touch burst #$i"
    advance_ms 500
    i=$((i + 1))
  done

  n=$(feed_count '.kind == "touch" and ((.files // []) | index("backend/burst/hot.ts") != null)')
  assert_eq "$n" "1" "burst of 5 touches within 10 min yields one feed record"

  assert_contains "$(cat "$(room_dir)/touches/$A.tsv")" "backend/burst/hot.ts" "touches tsv keeps the overlap fact"

  # past the 10-minute dedup window a fresh feed record is appended
  advance_ms 660000
  hook_touch "$A" "$REPO" "$REPO/backend/burst/hot.ts"
  expect_ok "hook-touch after window"
  n=$(feed_count '.kind == "touch" and ((.files // []) | index("backend/burst/hot.ts") != null)')
  assert_eq "$n" "2" "touch after the 10-min window yields a second feed record"
}
