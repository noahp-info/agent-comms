# stop-status-dedup — SPEC v2: a quiet stop appends ONE
# "at a stopping point — awaiting input" status record; repeated stops are
# deduped (skip when THIS sid's latest feed record is already an
# awaiting-input status). Another session's traffic does not break the
# dedup; the sid's own new activity does.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  advance_ms 1000
  # hook-stop is a SYNC hook that fires on every stop: budget it like the
  # other sync hot hooks (<150ms normal-flow ceiling; hot-path-load asserts
  # the tighter loaded-rig budget).
  elapsed_ms 150 hook_stop "$A" "$REPO"
  expect_ok "first quiet stop"
  assert_empty "${HOOK_OUT:-}" "quiet stop must be silent on stdout"
  assert_eq "$(awaiting_count "$A")" 1 "first stop posts the awaiting-input status"
  n=$(feed_count ".kind == \"status\" and .session_id == \"$A\" and (.text | contains(\"at a stopping point\"))")
  if [ "$n" -lt 1 ]; then
    fail "status must use the SPEC wording 'at a stopping point — awaiting input'"
  fi

  advance_ms 5000
  hook_stop "$A" "$REPO"
  expect_ok "second quiet stop"
  assert_eq "$(awaiting_count "$A")" 1 "second stop deduped (no new status)"
  advance_ms 5000
  hook_stop "$A" "$REPO"
  expect_ok "third quiet stop"
  assert_eq "$(awaiting_count "$A")" 1 "third stop deduped"

  # -- ANOTHER session's record must not reset alice's dedup --------------
  verb "$B" "$REPO" say "bob-chatter-between-stops"
  expect_ok "bob say"
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "stop after another session's record"
  assert_eq "$(awaiting_count "$A")" 1 "dedup keys on THIS sid's latest record, not the room's"

  # -- alice's OWN new activity allows a fresh awaiting-input status ------
  verb "$A" "$REPO" say "alice-progress-update"
  expect_ok "alice say"
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "stop after own activity"
  assert_eq "$(awaiting_count "$A")" 2 "fresh awaiting-input status after intervening own activity"
}
