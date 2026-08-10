# stop-drain-no-cascade — draining ordinary traffic at a stopping point must not
# make stops self-exciting.
#
# The hazard: hook-stop appends an awaiting-input `status` on every quiet stop.
# If that record were deliverable, each stop would block every OTHER idle
# session, whose stops would post more statuses, forever — N idle sessions
# waking each other with no human in the loop, burning a model turn each time.
#
# The property that prevents it: the awaiting-input status is FILE-LESS, and
# INJECT_FILTER_JQ passes `status` ONLY when it carries files overlapping the
# reader's own recent touches. So a quiet stop is structurally undeliverable.
# This scenario pins that invariant — it fails the moment someone "helpfully"
# relaxes the status rule or gives the awaiting-input record a files array.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  C=$(spawn_session carol "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"
  hook_join "$C" "$REPO"
  expect_ok "hook-join carol"

  # -- alice stops quietly: posts her awaiting-input status ---------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop alice"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "a quiet stop must not block"
  assert_eq "$(awaiting_count "$A")" 1 "alice posts one awaiting-input status"

  # -- bob stops: alice's status must NOT wake him ------------------------
  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "another session's awaiting-input status must never block a stop"
  assert_not_contains "${HOOK_OUT:-}" "at a stopping point" "awaiting-input status must never be delivered as chatter"
  assert_eq "$(awaiting_count "$B")" 1 "bob posts his own awaiting-input status"

  # -- carol likewise, now with TWO pending statuses in the feed ----------
  advance_ms 1000
  hook_stop "$C" "$REPO"
  expect_ok "hook-stop carol"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "two pending statuses still must not block a stop"
  assert_eq "$(awaiting_count "$C")" 1 "carol posts her own awaiting-input status"

  # -- alice stops again: dedup holds, still no block ---------------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop alice again"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "round two must not block either"
  assert_eq "$(awaiting_count "$A")" 1 "dedup: alice still has exactly one awaiting-input status"

  # -- the room converged: three statuses total, zero blocks --------------
  n=$(feed_count '.kind == "status" and (.text | contains("at a stopping point"))')
  assert_eq "$n" "3" "exactly one awaiting-input status per session — no cascade"
}
