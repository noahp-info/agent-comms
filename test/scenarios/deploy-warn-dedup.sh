# deploy-warn-dedup — SPEC v3 (A) "hook-bash-pre": "Dedup: one warning per
# (target, other-sid) per 5 min." A repeat within the window is silent; once the
# window expires the warning fires again.
#
# Three-shot timeline against a single open start (alice on dev):
#   t0+30s  bob push dev  -> WARN  (first)
#   t0+90s  bob push dev  -> SILENT (within 5-min dedup window)
#   t0+390s bob push dev  -> WARN  (dedup window expired; start still < 30 min)
# The first silence is therefore provably dedup, not a broken warn path, and the
# third warn proves the dedup is a WINDOW, not a permanent mute.
. "$HARNESS_DIR/lib/v3.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"; expect_ok "hook-join alice"
  hook_join "$B" "$REPO"; expect_ok "hook-join bob"

  # alice opens a long-running deploy on dev (t0)
  hook_bash_pre "$A" "$REPO" "git push origin dev"
  expect_ok "alice opens deploy on dev"

  # first same-target push -> WARN
  advance_ms 30000
  hook_bash_pre "$B" "$REPO" "git push origin dev"
  expect_ok "bob first deploy on dev"
  assert_banner "$(ctx_of)" "first warning"
  assert_contains "$(ctx_of)" "alice" "first warning names alice"

  # repeat within 5 min -> SILENT (deduped)
  advance_ms 60000
  hook_bash_pre "$B" "$REPO" "git push origin dev"
  expect_ok "bob repeat deploy on dev within dedup window"
  assert_empty "$(ctx_of)" "repeat within 5 min is deduped (silent)"

  # after the 5-min window (start still < 30 min) -> WARN again
  advance_ms 300000
  hook_bash_pre "$B" "$REPO" "git push origin dev"
  expect_ok "bob deploy on dev after dedup window"
  assert_banner "$(ctx_of)" "warning fires again after the dedup window"
  assert_contains "$(ctx_of)" "alice" "post-window warning names alice"
}
