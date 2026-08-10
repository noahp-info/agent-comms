# say-relevant-delivered-at-stop — SPEC v2 "Stopping points" step 2: hook-stop
# drains ordinary traffic through the SAME relevance filter hook-inject uses,
# never a second, weaker one.
#
# Positive: a FILE-LESS `say` is a broadcast and blocks the stop.
# Negative:  a `say` carrying files the reader never touched must NOT block —
#            if it did, the stop path would be running a looser filter than the
#            prompt path, and every broadcast-with-files would burn a turn in
#            every idle session in the room.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  # -- file-less broadcast reaches a stopping session ---------------------
  verb "$A" "$REPO" say "deploying dev in five minutes"
  expect_ok "say broadcast"

  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob with a pending broadcast"
  assert_json "$HOOK_OUT" '.decision == "block"' "file-less say must block the stop"
  reason=$(printf '%s' "$HOOK_OUT" | jq -r '.reason // empty')
  assert_banner "$reason" "stop block reason"
  assert_contains "$reason" "deploying dev in five minutes" "broadcast text delivered at the stopping point"
  assert_eq "$(awaiting_count "$B")" 0 "a delivering stop must NOT post an awaiting-input status"

  # -- a targeted say bob has no overlap with must stay silent ------------
  advance_ms 1000
  verb "$A" "$REPO" say "targeted-not-for-bob" --files backend/deep/zone.ts
  expect_ok "say with files"

  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob with a non-overlapping say"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "non-overlapping say must NOT block the stop"
  assert_not_contains "${HOOK_OUT:-}" "targeted-not-for-bob" "non-overlapping say must not be delivered"
  assert_eq "$(awaiting_count "$B")" 1 "a silent stop still posts its awaiting-input status"
}
