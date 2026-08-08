# dead-session-gc — SPEC "gc" verb: a session whose pid is gone gets a
# synthetic leave record and all of its per-session state (cursors, touches,
# flags) is pruned; live sessions' state and the read-only registry files
# are left untouched.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  C=$(spawn_session carol "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$C" "$REPO"
  expect_ok "hook-join carol"

  hook_inject "$A" "$REPO"
  expect_ok "hook-inject alice (creates cursor)"
  hook_touch "$C" "$REPO" "$REPO/backend/gc/target.ts"
  expect_ok "hook-touch carol"
  hook_inject "$C" "$REPO"
  expect_ok "hook-inject carol (creates cursor)"

  rd=$(room_dir)
  assert_file_exists "$rd/touches/$C.tsv" "carol touches tsv exists before gc"
  assert_file_exists "$rd/cursors/$C" "carol cursor exists before gc"
  # a stray per-session flag that gc must also sweep
  : > "$rd/pause-$C"

  cpid=$(session_pid "$C")
  kill -9 "$cpid" 2>/dev/null || true
  sleep 0.3

  advance_ms 5000
  verb "$A" "$REPO" gc
  expect_ok "gc verb"

  assert_file_absent "$rd/touches/$C.tsv" "dead session touches pruned"
  assert_file_absent "$rd/cursors/$C" "dead session cursor pruned"
  assert_file_absent "$rd/pause-$C" "dead session pause flag pruned"

  n=$(feed_count ".kind == \"leave\" and .session_id == \"$C\"")
  if [ "$n" -lt 1 ]; then
    fail "expected a synthetic leave record for the dead session, found $n"
  fi

  # the live session's state survives, and registry files are never deleted
  assert_file_exists "$rd/cursors/$A" "live session cursor untouched by gc"
  assert_file_exists "$COMMS_SESSIONS_DIR/$cpid.json" "registry files are read-only to comms (never deleted)"
}
