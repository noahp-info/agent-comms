# deploy-end-clears — SPEC v3 (A) "hook-bash-post": the post hook appends a
# `deploy` phase:"end" record closing this session's open start for the target,
# so a later same-target deploy by another live session does NOT warn.
#
# Tightest possible contrast (same sessions, same target, only the end + the
# passage of time differ): while alice's start is OPEN, bob's push WARNS
# (positive control that the warn path works); after alice's post closes it —
# and after the 5-min warn-dedup window has fully expired — bob's push to the
# same target is SILENT. Silence therefore can only come from the cleared start,
# not from dedup and not from a broken warn path.
. "$HARNESS_DIR/lib/v3.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"; expect_ok "hook-join alice"
  hook_join "$B" "$REPO"; expect_ok "hook-join bob"

  # -- alice opens a deploy on main ----------------------------------------
  hook_bash_pre "$A" "$REPO" "git push origin main"
  expect_ok "alice opens deploy on main"

  # -- control: while OPEN, bob's same-target push WARNS -------------------
  advance_ms 30000
  hook_bash_pre "$B" "$REPO" "git push origin main"
  expect_ok "bob deploys main while alice is open"
  ctx=$(ctx_of)
  assert_banner "$ctx" "control warning while start is open"
  assert_contains "$ctx" "alice" "control warning names alice"

  # -- alice's post closes the open start ----------------------------------
  # Advance PAST the 5-min warn-dedup window first, so the later silence
  # cannot be attributed to dedup.
  advance_ms 360000
  hook_bash_post "$A" "$REPO" "git push origin main"
  expect_ok "alice's post closes the deploy"
  assert_feed_ge ".kind==\"deploy\" and .phase==\"end\" and .target==\"main\" and .session_id==\"$A\"" 1 "post writes an end record closing alice's start"
  assert_marker_ge '.kind=="deploy" and .phase=="end" and .target=="main"' 1 "the end is recorded in the per-target marker"

  # -- now bob's same-target push is SILENT (start was cleared) ------------
  hook_bash_pre "$B" "$REPO" "git push origin main"
  expect_ok "bob deploys main after alice's deploy ended"
  assert_empty "$(ctx_of)" "a closed (ended) start must not warn a later same-target deploy"
}
