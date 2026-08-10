# my-sid-no-guess — identifying the calling session must be proven, never
# guessed, and must fail closed when it cannot be established.
#
# Regression guard. my_sid used to fall back to:
#     live_roster | sort -k6,6 -r | head -1     # most recently updated session
# so when CLAUDE_SESSION_ID was unset — which is the NORMAL case inside Claude
# Code's Bash tool — every verb an agent ran was attributed to whatever other
# session happened to be most recently active. Observed live: a session posting
# under a different session's identity.
#
# Now: proven ancestry (a pid registered by Claude Code itself) wins; a claimed
# env var is only a fallback; and with neither, write verbs refuse rather than
# post as someone else.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  # bob is the most recently updated session — the old code's "me"
  advance_ms 1000
  set_session_status "$B" busy
  clear_caller_session

  # -- no provable identity: a write verb must FAIL, not guess ---------------
  RUN_SID="" RUN_CWD="$REPO" run_comms - say "who am i"
  if [ "$HOOK_RC" -eq 0 ]; then
    fail "say with no provable caller identity must fail closed, not guess a sid"
  fi
  assert_eq "$(feed_count '.kind == "say"')" "0" "nothing posted when identity is unknown"
  if [ "$(feed_count ".kind == \"say\" and .session_id == \"$B\"")" -gt 0 ]; then
    fail "a verb must never be attributed to the most-recently-updated session"
  fi

  # -- proven ancestry decides attribution ----------------------------------
  register_caller_session "$A"
  RUN_SID="" RUN_CWD="$REPO" run_comms - say "posting as alice"
  expect_ok "say with a registered caller ancestor"
  assert_eq "$(feed_count ".kind == \"say\" and .session_id == \"$A\"")" "1" \
    "verb attributed to the session proven by process ancestry"

  # -- proven ancestry BEATS a contradictory claimed env var ----------------
  advance_ms 1000
  RUN_SID="$B" RUN_CWD="$REPO" run_comms - say "claiming to be bob"
  expect_ok "say with a spoofed CLAUDE_SESSION_ID"
  if [ "$(feed_count ".kind == \"say\" and .session_id == \"$B\"")" -gt 0 ]; then
    fail "a claimed CLAUDE_SESSION_ID must not override proven ancestry"
  fi
  assert_eq "$(feed_count ".kind == \"say\" and .session_id == \"$A\"")" "2" \
    "both posts attributed to the proven caller, not the claimed one"
}
