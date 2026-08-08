# steer-delivered-at-stop — SPEC v2 "Stopping points": a pending operator
# steer (seeded via the operator-shell producer `comms.sh steer <sid>`) is
# delivered by hook-stop as {"decision":"block","reason":...} wrapped in the
# AUTHORITATIVE operator banner; delivery consumes the per-sid inbox entry
# atomically; the next stop emits no block and posts exactly ONE
# "at a stopping point — awaiting input" status record.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"

  # -- operator seeds a steer for alice (positive control on real state) --
  op_steer "$REPO" "$A" "please rebase onto dev before continuing"
  expect_ok "operator-shell steer verb"
  inbox=$(steer_inbox_file "$A")
  assert_file_exists "$inbox" "per-sid steer inbox (steer/<sid>.jsonl) created"
  assert_contains "$(cat "$inbox")" "please rebase onto dev" "steer text queued in the inbox"
  n=$(feed_count '.kind == "steer" and .session_id == "operator"')
  if [ "$n" -lt 1 ]; then
    fail "steer must ALSO be appended to messages.jsonl with operator identity (found $n steer records)"
  fi

  # -- first stop: decision:block with the operator banner ----------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop with a pending steer"
  assert_json "$HOOK_OUT" '.decision == "block"' "stop must emit decision:block"
  reason=$(printf '%s' "$HOOK_OUT" | jq -r '.reason // empty')
  assert_operator_banner "$reason" "stop block reason"
  assert_contains "$reason" "please rebase onto dev before continuing" "steer text delivered in the reason"
  assert_eq "$(awaiting_count "$A")" 0 "a delivering stop must NOT post an awaiting-input status"

  # -- inbox consumed atomically ------------------------------------------
  if [ -s "$inbox" ] && grep -F -q "please rebase onto dev" "$inbox" 2>/dev/null; then
    fail "delivered steer must be consumed from the inbox (still present in $inbox)"
  fi

  # -- second stop: no block, ONE awaiting-input status -------------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "hook-stop after consumption"
  assert_not_contains "${HOOK_OUT:-}" '"decision"' "no block once the steer is consumed"
  assert_not_contains "${HOOK_OUT:-}" "please rebase" "steer never redelivered at a later stop"
  assert_eq "$(awaiting_count "$A")" 1 "quiet stop posts one awaiting-input status"
  n=$(feed_count ".kind == \"status\" and .session_id == \"$A\" and (.text | contains(\"at a stopping point\"))")
  if [ "$n" -lt 1 ]; then
    fail "awaiting-input status must use the SPEC wording 'at a stopping point — awaiting input'"
  fi
}
