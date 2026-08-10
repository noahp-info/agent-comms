# gated-command-matching — a gated pattern must match only at the HEAD of a
# command segment, never anywhere in the string.
#
# Regression guard for a bug that shipped and broke this project's own
# development within a minute of the gate being switched on. The matcher was a
# raw substring test, so ANY command that merely mentioned a pattern was denied:
#
#     grep -rn "terraform apply" docs/        -> DENIED
#     echo "git push is a thing"              -> DENIED
#
# A gate that fires on false positives blocks real work and trains the operator
# to approve without reading, which is worse than having no gate. It also cannot
# be loosened by the operator without disabling the whole thing.
#
# The inverse must keep working: separators, env assignments and wrapper words
# must not smuggle a gated command past the head check.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  enable_approval

  # -- mentions must NOT be gated -----------------------------------------
  # No viewer is running, so a gated command would fail closed and deny; every
  # allow below therefore proves the matcher never fired.
  for c in \
    'git status --short' \
    'echo "git push is a thing"' \
    'grep -rn "terraform apply" docs/' \
    'cat notes.md # remember to git push later' \
    'ls -la | grep rm' \
    'printf "%s" "{\"cmd\":\"terraform apply\"}"'
  do
    hook_approve "$A" "$REPO" "$c"
    expect_ok "hook-approve: $c"
    assert_allowed "merely mentioning a gated pattern must not gate: $c"
  done

  # -- real invocations MUST be gated -------------------------------------
  for c in \
    'git push origin main' \
    'cd /tmp && git push origin main' \
    'FOO=1 sudo terraform apply -auto-approve' \
    'rm -rf /tmp/scratch' \
    'gh pr merge 3 --merge' \
    'terraform destroy'
  do
    hook_approve "$A" "$REPO" "$c"
    expect_ok "hook-approve: $c"
    assert_denied "a real invocation must be gated: $c"
  done

  # -- the operator's own list replaces the default ------------------------
  printf '%s\n' '# only guard applies' 'terraform apply' > "$COMMS_STATE_DIR/gated-commands"
  hook_approve "$A" "$REPO" "git push origin main"
  assert_allowed "a custom list replaces the default set entirely"
  hook_approve "$A" "$REPO" "terraform apply"
  assert_denied "the custom pattern still gates"
  rm -f "$COMMS_STATE_DIR/gated-commands"
}
