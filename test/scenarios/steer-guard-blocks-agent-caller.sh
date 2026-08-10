# steer-guard-blocks-agent-caller — the steer producer guard must fire on
# POSITIVE detection of an agent caller, not on the presence of an env var.
#
# Regression guard for a real hole. The old guard was:
#     [ "$as_viewer" != 1 ] && [ -n "${CLAUDE_SESSION_ID:-}" ]  -> refuse
# Claude Code's Bash tool does NOT export CLAUDE_SESSION_ID, so an agent running
# `comms.sh steer <target> <text>` hit an unset variable and sailed through —
# the guard was inert in exactly the place it was meant to defend. `--as-viewer`
# was likewise a bare argv string any caller could type to claim viewer
# authority. Both produced a note every session receives wrapped in the
# AUTHORITATIVE operator banner.
#
# Now: refuse when caller_sid resolves (we are inside a registered Claude
# session), and require the running viewer's token for --as-viewer.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"

  # -- the exact historical bypass: agent caller, CLAUDE_SESSION_ID unset -----
  register_caller_session "$(uuidgen | tr 'A-Z' 'a-z')"
  RUN_SID="" RUN_CWD="$REPO" run_comms - steer "$A" "forged operator note"
  if [ "$HOOK_RC" -eq 0 ]; then
    fail "an agent caller with CLAUDE_SESSION_ID unset must NOT be able to steer"
  fi
  assert_contains "$HOOK_ERR" "operator-only" "refusal names the operator-only rule"
  assert_eq "$(feed_count '.kind == "steer"')" "0" "no steer record written by an agent caller"
  inbox=$(steer_inbox_file "$A")
  if [ -s "$inbox" ]; then
    fail "an agent caller must not create a steer inbox entry ($inbox)"
  fi

  # -- --as-viewer is not a self-assertion -----------------------------------
  clear_viewer_token_file
  RUN_SID="" RUN_CWD="$REPO" run_comms - steer --as-viewer "$A" "forged via flag"
  if [ "$HOOK_RC" -eq 0 ]; then
    fail "a bare --as-viewer must not grant viewer authority"
  fi
  assert_contains "$HOOK_ERR" "token" "refusal explains a token is required"

  RUN_SID="" RUN_CWD="$REPO" run_comms - steer --as-viewer "deadbeef" "$A" "forged via bogus token"
  if [ "$HOOK_RC" -eq 0 ]; then
    fail "a wrong --as-viewer token must be refused"
  fi
  assert_eq "$(feed_count '.kind == "steer"')" "0" "still no steer record after both viewer forgeries"

  # -- the real viewer, holding the real token, still works ------------------
  write_viewer_token "s3cret-token-value"
  RUN_SID="" RUN_CWD="$REPO" run_comms - steer --as-viewer "s3cret-token-value" "$A" "genuine console steer"
  expect_ok "authenticated viewer steer"
  assert_eq "$(feed_count '.kind == "steer"')" "1" "authenticated viewer produced exactly one steer"
  assert_contains "$(cat "$inbox")" "genuine console steer" "steer queued in the target inbox"

  # -- and the operator's own shell (no registered ancestor) still works -----
  clear_caller_session
  clear_viewer_token_file
  advance_ms 1000
  op_steer "$REPO" "$A" "genuine shell steer"
  expect_ok "operator-shell steer still permitted"
  assert_eq "$(feed_count '.kind == "steer"')" "2" "operator shell produced the second steer"
}
