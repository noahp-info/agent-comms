# overlap-warn — SPEC "hook-warn": when another LIVE session touched an
# overlapping path within 30 minutes, a pre-edit warning is emitted as
# banner-wrapped PreToolUse additionalContext, an `overlap` feed record is
# appended, and warned/<sid>.tsv dedups repeats (15 min per path+other-sid).
# Also asserts the <150ms wall-time budget and the >=2-component
# dirname-prefix overlap rule.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  hook_touch "$A" "$REPO" "$REPO/backend/billing/invoice.ts"
  expect_ok "hook-touch alice"
  tsv="$(room_dir)/touches/$A.tsv"
  assert_file_exists "$tsv" "alice touches tsv"
  assert_contains "$(cat "$tsv")" "backend/billing/invoice.ts" "touches tsv records repo-relative path"

  # one minute later bob goes to edit the same file -> warning, under budget
  advance_ms 60000
  elapsed_ms 150 hook_warn "$B" "$REPO" "$REPO/backend/billing/invoice.ts"
  expect_ok "hook-warn bob"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "PreToolUse"' "warn output shape"
  ctx=$(ctx_of)
  assert_banner "$ctx" "warn context"
  assert_contains "$ctx" "alice" "warn names the other session"
  assert_contains "$ctx" "backend/billing/invoice.ts" "warn names the path"
  n=$(feed_count '.kind == "overlap"')
  if [ "$n" -lt 1 ]; then
    fail "expected an overlap feed record after the warning, found $n"
  fi
  assert_file_exists "$(room_dir)/warned/$B.tsv" "warn dedup tsv written"

  # same (path, other-sid) again within 15 min -> deduped, silent
  advance_ms 1000
  hook_warn "$B" "$REPO" "$REPO/backend/billing/invoice.ts"
  expect_ok "hook-warn dedup"
  assert_empty "$HOOK_OUT" "repeat warn within 15 min must be deduped"

  # +16 min: dedup window expired, alice's touch is 17 min old (< 30 min).
  # backend/billing (2 components) is a dirname-prefix of backend/billing/sub
  # -> still an overlap per the SPEC rule.
  advance_ms 960000
  hook_warn "$B" "$REPO" "$REPO/backend/billing/sub/util.ts"
  expect_ok "hook-warn prefix overlap"
  ctx=$(ctx_of)
  assert_contains "$ctx" "alice" "dirname-prefix (>=2 components) overlap warns"
}
