# nudge-gates — the nudge types into another session's terminal, so every gate
# is refuse-by-default and the payload is a fixed constant.
#
# What this pins:
#   * OFF unless the operator created the flag file — no keystrokes by default
#   * operator-only, exactly like steer (an agent caller is refused)
#   * ONLY status=="idle" is a legal target. `waiting` means a MODAL IS OPEN
#     (permission prompt) and Enter would answer it; `busy` needs no nudge
#   * the payload is `/comms log` — never message-derived text, no override
#   * Enter is sent as a SEPARATE keystroke after re-verifying the target is
#     still idle, so an idle->waiting flip abandons the text instead of
#     submitting it into a permission dialog
#   * rate limited per target
#   * every attempt is audited, refused or not
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  make_nudge_shim "/dev/ttys999" "count=1 focused=no"
  clear_caller_session

  # -- off by default: no flag file, no keystrokes --------------------------
  disable_nudge
  set_session_status "$A" idle
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "disabled" "nudge refuses while the flag file is absent"
  assert_eq "$(nudge_op_count type)" "0" "no text typed while disabled"
  assert_eq "$(nudge_op_count enter)" "0" "no Enter sent while disabled"

  # -- operator-only: an agent caller is refused ----------------------------
  enable_nudge
  register_caller_session "$(uuidgen | tr 'A-Z' 'a-z')"
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  if [ "$HOOK_RC" -eq 0 ]; then
    fail "an agent caller must not be able to nudge another session's terminal"
  fi
  assert_contains "$HOOK_ERR" "operator-only" "nudge carries the steer guard"
  assert_eq "$(nudge_op_count type)" "0" "no keystrokes for an agent caller"
  clear_caller_session

  # -- a `waiting` target is never typed into (a modal is open) -------------
  set_session_status "$A" waiting
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "not idle" "waiting target refused"
  assert_eq "$(nudge_op_count type)" "0" "never type into a session with a dialog open"
  assert_eq "$(nudge_op_count enter)" "0" "never press Enter into a permission dialog"

  # -- a busy target is refused too (its Stop will fire) --------------------
  set_session_status "$A" busy
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "not idle" "busy target refused"
  assert_eq "$(nudge_op_count type)" "0" "still no keystrokes"

  # -- a focused terminal is never typed into ------------------------------
  set_session_status "$A" idle
  make_nudge_shim "/dev/ttys999" "count=1 focused=yes"
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "focus" "focused terminal refused"
  assert_eq "$(nudge_op_count type)" "0" "the human may be typing there"

  # -- an ambiguous tty match is never guessed -----------------------------
  make_nudge_shim "/dev/ttys999" "count=2 focused=no"
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "ambiguous" "two matching terminals refused"
  assert_eq "$(nudge_op_count type)" "0" "no front-window fallback"

  # -- the happy path: exactly one match, idle, not focused ----------------
  make_nudge_shim "/dev/ttys999" "count=1 focused=no"
  advance_ms 600000
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  expect_ok "operator nudge of an idle session"
  assert_eq "$(nudge_op_count type)" "1" "text typed once"
  assert_eq "$(nudge_op_count enter)" "1" "Enter sent once"
  assert_eq "$(nudge_typed_payload)" "/comms log" "payload is the fixed read-only verb"

  # Enter must be a SEPARATE op issued after the type, so the TOCTOU re-check
  # sits between them.
  ops=$(nudge_ops | tr '\n' ' ')
  assert_contains "$ops" "type enter" "Enter is a separate keystroke after the text"

  # -- audited ------------------------------------------------------------
  if [ "$(feed_count '.kind == "status" and (.text | startswith("nudge "))')" -lt 1 ]; then
    fail "every nudge attempt must leave an audit record in the feed"
  fi

  # -- rate limited -------------------------------------------------------
  RUN_SID="" RUN_CWD="$REPO" run_comms - nudge alice
  assert_contains "$HOOK_ERR" "rate limited" "a second immediate nudge is refused"
  assert_eq "$(nudge_op_count type)" "1" "no second keystroke burst"
}
