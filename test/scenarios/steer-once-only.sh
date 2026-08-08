# steer-once-only — SPEC v2: each steer is delivered AT MOST ONCE per
# session across BOTH delivery paths (hook-stop and hook-inject), in either
# order — while a room-wide steer still reaches every OTHER session that
# has not yet seen it (per-sid consumption of steer/room.jsonl).
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  # -- room-wide steer from the operator shell ----------------------------
  op_steer "$REPO" --room "room-wide-steer-note-777"
  expect_ok "operator steer --room"
  assert_file_exists "$(steer_inbox_file room)" "room-wide inbox (steer/room.jsonl) created"

  # alice consumes it at a stop...
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop alice"
  assert_json "$HOOK_OUT" '.decision == "block"' "alice receives the room steer at stop"
  assert_contains "$HOOK_OUT" "room-wide-steer-note-777" "room steer text in the block reason"

  # ...and never again: not via inject, not via a second stop
  advance_ms 1000
  hook_inject "$A" "$REPO"
  expect_ok "hook-inject alice after stop delivery"
  assert_not_contains "$(ctx_of)" "room-wide-steer-note-777" "no redelivery via inject after stop"
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "second hook-stop alice"
  assert_not_contains "${HOOK_OUT:-}" "room-wide-steer-note-777" "no redelivery via a second stop"

  # bob has NOT seen it — his inject still delivers it, exactly once
  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob"
  ctx=$(ctx_of)
  assert_contains "$ctx" "room-wide-steer-note-777" "room steer reaches bob independently of alice's consumption"
  assert_operator_banner "$ctx" "bob's steer delivery"
  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob after inject delivery"
  assert_not_contains "${HOOK_OUT:-}" "room-wide-steer-note-777" "bob never receives it twice (stop after inject)"

  # -- targeted steer, opposite path order: inject first, then stop -------
  op_steer "$REPO" "$A" "targeted-steer-note-888"
  expect_ok "operator targeted steer"
  advance_ms 1000
  hook_inject "$A" "$REPO"
  expect_ok "hook-inject alice (targeted)"
  assert_contains "$(ctx_of)" "targeted-steer-note-888" "targeted steer delivered via inject"
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop alice (targeted)"
  assert_not_contains "${HOOK_OUT:-}" "targeted-steer-note-888" "targeted steer not redelivered at stop"
}
