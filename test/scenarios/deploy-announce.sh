# deploy-announce — SPEC v3 (A) "hook-bash-pre": a matched deploy command
# (push / merge / apply …) appends a `deploy` record with phase:"start", the
# right action + target, the full v3 schema, and a per-target in-progress
# marker; a plain (non-deploy) command writes NOTHING to the feed or markers.
#
# Positive controls (so the scenario FAILS against a do-nothing stub): the
# matched push AND the matched merge must each produce a start record with the
# documented action/target before the plain-command negative is checked.
. "$HARNESS_DIR/lib/v3.sh"

scenario_run() {
  standard_repo
  # A known current branch makes the merge target ("branch merged INTO")
  # deterministic regardless of the host git's default-branch name.
  git -C "$REPO" checkout -q -b dev
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"

  # -- matched push: full v3 deploy-start record + marker --------------------
  hook_bash_pre "$A" "$REPO" "git push origin dev"
  expect_ok "hook-bash-pre git push"
  filt=".kind==\"deploy\" and .phase==\"start\" and .action==\"push\" and .target==\"dev\" and .session_id==\"$A\" and .v==1 and (.pid|type==\"number\") and (.cmd|type==\"string\") and (.cmd|contains(\"git push origin dev\"))"
  assert_feed_ge "$filt" 1 "push writes a schema-complete deploy start record"

  mdir=$(deploys_dir)
  assert_file_exists "$mdir" "per-target marker directory created"
  if [ "$(deploy_marker_count)" -lt 1 ]; then
    fail "expected at least one per-target in-progress marker file after a push"
  fi
  assert_marker_ge '.kind=="deploy" and .phase=="start" and .target=="dev"' 1 "marker records the open start for dev"

  # -- matched merge: a DIFFERENT action, target = current branch (dev) ------
  advance_ms 1000
  hook_bash_pre "$A" "$REPO" "git merge feature-x"
  expect_ok "hook-bash-pre git merge"
  assert_feed_ge ".kind==\"deploy\" and .phase==\"start\" and .action==\"merge\" and .target==\"dev\" and .session_id==\"$A\"" 1 "merge writes a start record targeting the current branch"

  # -- plain command: ZERO deploy records / markers created ------------------
  before=$(feed_count '.kind=="deploy"')
  mbefore=$(deploy_marker_count)
  advance_ms 1000
  hook_bash_pre "$A" "$REPO" "ls -la /var/tmp"
  expect_ok "hook-bash-pre plain ls"
  assert_empty "$(ctx_of)" "a plain command emits no warning"
  after=$(feed_count '.kind=="deploy"')
  assert_eq "$after" "$before" "a plain command must add NO deploy feed record"
  assert_eq "$(deploy_marker_count)" "$mbefore" "a plain command must create NO marker"
}
