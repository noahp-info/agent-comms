# concurrent-deploy-warn — SPEC v3 (A) "hook-bash-pre": when another LIVE
# session has an OPEN deploy (a start with no matching end, age < 30 min) on the
# SAME target, a session about to deploy to that target gets a just-in-time
# warning — wrapped in the v1 not-authorization banner, naming the other
# session, the target and the action — and it NEVER denies.
#
# Negatives (each on a distinct target so open-start state stays isolated):
#   * targets differ            -> silent
#   * the other session is DEAD -> silent (liveness filter)
#   * the other session ENDED   -> silent (post closed the open start)
. "$HARNESS_DIR/lib/v3.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"; expect_ok "hook-join alice"
  hook_join "$B" "$REPO"; expect_ok "hook-join bob"

  # -- alice opens a deploy on dev (seed a live open start) -----------------
  hook_bash_pre "$A" "$REPO" "git push origin dev"
  expect_ok "alice opens deploy on dev"
  assert_feed_ge ".kind==\"deploy\" and .phase==\"start\" and .target==\"dev\" and .session_id==\"$A\"" 1 "alice's open start recorded"

  # -- bob drives the SAME target while alice is mid-deploy -> WARN ---------
  advance_ms 30000
  hook_bash_pre "$B" "$REPO" "git push origin dev"
  expect_ok "bob deploys the same target"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "PreToolUse"' "warn is a PreToolUse hook output"
  ctx=$(ctx_of)
  assert_banner "$ctx" "concurrent-deploy warning"
  assert_contains "$ctx" "alice" "warning names the mid-deploy session"
  assert_contains "$ctx" "dev" "warning names the contended target"
  assert_contains "$ctx" "push" "warning names the action"
  assert_not_contains "$HOOK_OUT" "deny" "advisory warning must never deny"
  assert_not_contains "$HOOK_OUT" "\"permissionDecision\"" "advisory warning must never emit a permission decision"

  # -- NEGATIVE: different target -> silent (alice still open on dev) -------
  advance_ms 5000
  hook_bash_pre "$B" "$REPO" "git push origin release-9"
  expect_ok "bob deploys a different target"
  assert_empty "$(ctx_of)" "no warning when the target differs"

  # -- NEGATIVE: the mid-deploy session is DEAD -> silent ------------------
  C=$(spawn_session carol "$REPO")
  hook_join "$C" "$REPO"; expect_ok "hook-join carol"
  hook_bash_pre "$C" "$REPO" "git push origin hotfix"
  expect_ok "carol opens deploy on hotfix"
  kill -9 "$(session_pid "$C")" > /dev/null 2>&1 || true
  advance_ms 5000
  hook_bash_pre "$B" "$REPO" "git push origin hotfix"
  expect_ok "bob deploys hotfix after carol died"
  assert_empty "$(ctx_of)" "no warning when the mid-deploy session is no longer live"

  # -- NEGATIVE: the mid-deploy session ENDED its deploy -> silent ---------
  D=$(spawn_session dave "$REPO")
  hook_join "$D" "$REPO"; expect_ok "hook-join dave"
  hook_bash_pre "$D" "$REPO" "git push origin patch"
  expect_ok "dave opens deploy on patch"
  hook_bash_post "$D" "$REPO" "git push origin patch"
  expect_ok "dave ends deploy on patch"
  advance_ms 5000
  hook_bash_pre "$B" "$REPO" "git push origin patch"
  expect_ok "bob deploys patch after dave ended"
  assert_empty "$(ctx_of)" "no warning once the other session's deploy has ended"
}
