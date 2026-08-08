# steer-delivered-on-prompt — SPEC v2: hook-inject consumes pending steers
# FIRST and prepends them (operator banner) AHEAD of ordinary agent traffic
# (which keeps the v1 not-authorization banner); the steer is consumed, so
# the next inject does not repeat it. Inject stays inside its wall budget.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$B" "$REPO" say "ordinary-chatter-from-bob"
  expect_ok "bob broadcast (ordinary traffic)"
  op_steer "$REPO" "$A" "operator-steer-check-in-now"
  expect_ok "operator-shell steer"
  assert_file_exists "$(steer_inbox_file "$A")" "steer inbox seeded (positive control)"

  advance_ms 1000
  elapsed_ms 150 hook_inject "$A" "$REPO"
  expect_ok "hook-inject alice"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "UserPromptSubmit"' "inject output shape"
  ctx=$(ctx_of)
  assert_operator_banner "$ctx" "steer delivery via inject"
  assert_contains "$ctx" "operator-steer-check-in-now" "steer text delivered"
  assert_contains "$ctx" "ordinary-chatter-from-bob" "ordinary chatter still delivered alongside"
  assert_banner "$ctx" "agent traffic keeps the v1 not-authorization banner"
  assert_before "$ctx" "operator-steer-check-in-now" "ordinary-chatter-from-bob" "steer PREPENDED ahead of ordinary traffic"

  # -- consumed: the next inject must not repeat the steer ----------------
  verb "$B" "$REPO" say "second-round-chatter"
  expect_ok "bob second broadcast"
  advance_ms 1000
  hook_inject "$A" "$REPO"
  expect_ok "second hook-inject alice"
  ctx=$(ctx_of)
  assert_contains "$ctx" "second-round-chatter" "later chatter still flows (positive control)"
  assert_not_contains "$ctx" "operator-steer-check-in-now" "steer delivered at most once via inject"
}
