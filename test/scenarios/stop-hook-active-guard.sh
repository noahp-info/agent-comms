# stop-hook-active-guard — SPEC v2 hook-stop step 1: when the payload has
# stop_hook_active=true the hook exits 0 IMMEDIATELY — no decision:block
# even with a steer pending, no inbox consumption, no awaiting-input
# status (never loop). The very same steer then proves the engine is live
# by delivering on the next normal stop (positive control).
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"

  op_steer "$REPO" "$A" "guard-steer-note-555"
  expect_ok "operator steer"
  inbox=$(steer_inbox_file "$A")
  assert_file_exists "$inbox" "steer queued (positive control)"

  advance_ms 1000
  hook_stop "$A" "$REPO" true
  expect_ok "hook-stop with stop_hook_active=true"
  assert_empty "${HOOK_OUT:-}" "active guard: no output at all"
  assert_contains "$(cat "$inbox" 2>/dev/null)" "guard-steer-note-555" "inbox NOT consumed under the guard"
  assert_eq "$(awaiting_count "$A")" 0 "no awaiting-input status under the guard"

  # -- positive control: the guard cleared, the same steer delivers -------
  advance_ms 1000
  hook_stop "$A" "$REPO" false
  expect_ok "normal hook-stop"
  assert_json "$HOOK_OUT" '.decision == "block"' "steer delivered once the guard clears"
  assert_contains "$HOOK_OUT" "guard-steer-note-555" "the untouched steer is the one delivered"
}
