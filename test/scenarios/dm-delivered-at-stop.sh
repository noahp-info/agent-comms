# dm-delivered-at-stop — SPEC v2 "Stopping points" step 2: a DM addressed to a
# session is delivered by hook-stop as {"decision":"block","reason":...} wrapped
# in the v1 (NON-authoritative) banner — not only on that session's next prompt.
#
# Regression guard: hook-stop used to consume steers ONLY, so a `dm` had exactly
# one delivery point (a human typing into the target session). A session that
# finished a turn and went idle never saw it.
#
# Delivery consumes the cursor: the next stop emits no block, posts exactly ONE
# awaiting-input status, and the message never reappears on a later prompt.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  verb "$A" "$REPO" dm bob "do not touch billing.ts, I am mid-refactor"
  expect_ok "dm verb"

  # -- bob's stop must deliver the dm -------------------------------------
  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob with a pending dm"
  assert_json "$HOOK_OUT" '.decision == "block"' "stop must emit decision:block for a pending dm"
  reason=$(printf '%s' "$HOOK_OUT" | jq -r '.reason // empty')
  assert_banner "$reason" "stop block reason"
  assert_contains "$reason" "do not touch billing.ts" "dm text delivered at the stopping point"
  assert_eq "$(awaiting_count "$B")" 0 "a delivering stop must NOT post an awaiting-input status"

  # agent-to-agent chatter is NEVER operator authority, whatever envelope it rides
  assert_not_contains "$reason" "[agent-comms:operator]" "chatter must not carry the operator banner"

  # -- consumed: no redelivery at a later stop ----------------------------
  advance_ms 1000
  hook_stop "$B" "$REPO"
  expect_ok "hook-stop bob after consumption"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "no block once the dm is consumed"
  assert_not_contains "${HOOK_OUT:-}" "do not touch billing.ts" "dm never redelivered at a later stop"
  assert_eq "$(awaiting_count "$B")" 1 "quiet stop posts one awaiting-input status"

  # -- nor on the next prompt (stop and inject share one cursor) ----------
  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject bob"
  assert_not_contains "$(ctx_of)" "do not touch billing.ts" "stop-consumed dm must not reappear on prompt"

  # -- the sender never receives their own dm at a stop -------------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop alice"
  assert_not_contains "${HOOK_OUT:-}" "do not touch billing.ts" "sender must not receive own dm at stop"
}
