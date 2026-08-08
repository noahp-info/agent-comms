# dm-delivery — SPEC "dm" verb + "hook-inject": a DM addressed to a session
# (by display name) lands in that session's next prompt injection, banner
# wrapped, within the <150ms inject budget; the sender never receives their
# own DM back.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" dm bob "please leave db.ts to me"
  expect_ok "dm verb"
  n=$(feed_count ".kind == \"dm\" and .to == \"$B\"")
  if [ "$n" -lt 1 ]; then
    fail "expected a dm feed record with to=<bob sid>, found $n"
  fi

  advance_ms 1000
  elapsed_ms 150 hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "UserPromptSubmit"' "inject output shape"
  ctx=$(ctx_of)
  assert_banner "$ctx" "inject context"
  assert_contains "$ctx" "please leave db.ts to me" "dm text delivered to recipient"

  # the sender's own messages are excluded from their injections
  advance_ms 1000
  hook_inject "$A" "$REPO"
  expect_ok "hook-inject alice"
  assert_not_contains "$(ctx_of)" "please leave db.ts to me" "sender must not receive own dm"
}
