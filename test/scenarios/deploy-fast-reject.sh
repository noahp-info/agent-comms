# deploy-fast-reject — SPEC v3 (A): "Both must fast-reject non-deploy commands
# in a few string tests with ZERO room I/O — PreToolUse Bash fires on *every*
# shell command and is the hottest hook in the system."
#
# A non-deploy command must create NO room directory and NO deploys marker, and
# return well under the hot-path wall-time ceiling. A positive control (a real
# deploy command DOES create the room + marker) proves the hook is actually
# wired — so a stub that no-ops hook-bash-pre entirely FAILS this scenario
# rather than passing the all-negative assertions vacuously.
. "$HARNESS_DIR/lib/v3.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  # NOTE: intentionally NO hook-join — a fast-rejected command must not even
  # resolve/create the room, so nothing should exist under COMMS_STATE_DIR yet.

  # -- non-deploy command: zero room I/O, tiny wall time --------------------
  elapsed_ms 150 hook_bash_pre "$A" "$REPO" "ls -la /var/tmp && cat README.md"
  expect_ok "hook-bash-pre non-deploy command"
  assert_empty "$HOOK_OUT" "a non-deploy command emits nothing"
  if [ "$(room_count)" -ne 0 ]; then
    fail "fast-reject must do ZERO room I/O: a room directory was created for a non-deploy command"
  fi
  # No room means no deploys/ marker anywhere under the state dir.
  if [ -n "$(find "$COMMS_STATE_DIR" -type d -name deploys 2>/dev/null)" ]; then
    fail "fast-reject must create NO deploys marker directory for a non-deploy command"
  fi
  # Mutation-proof core: a non-deploy command must reject in the pure-bash screen
  # and fork jq ZERO times. Room-I/O and wall-time checks above cannot catch a
  # disabled screen (a redundant match-gate keeps room I/O at zero and the extra
  # jq parse only costs ~10ms), but this trips the moment the screen stops gating.
  assert_no_jq_fork "$A" "$REPO" "ls -la /var/tmp && cat README.md" "fast-reject zero-fork"

  # -- positive control: a real deploy command DOES create room + marker ----
  advance_ms 1000
  hook_bash_pre "$A" "$REPO" "git push origin main"
  expect_ok "hook-bash-pre deploy command"
  if [ "$(room_count)" -ne 1 ]; then
    fail "positive control: a matched deploy command must create the room (hook not wired?)"
  fi
  assert_file_exists "$(deploys_dir)" "positive control: deploys marker directory created for a real deploy"
  assert_feed_ge ".kind==\"deploy\" and .phase==\"start\" and .action==\"push\" and .target==\"main\" and .session_id==\"$A\"" 1 "positive control: deploy start recorded"
}
