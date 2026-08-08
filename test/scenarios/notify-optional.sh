# notify-optional — SPEC v2 notifications: without notify.json a stopping
# point fires NO curl at all; with {"ntfy_topic": ...} present, ONE
# best-effort background curl to https://ntfy.sh/<topic> fires after the
# awaiting-input status (and on emitted overlap warnings) WITHOUT blocking
# the hook. `curl` is a PATH shim that records its argv and then sleeps 3s:
# a blocking implementation blows the wall-time assert, and no real network
# request can ever be made.
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  make_curl_shim 3
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  # ---- no notify.json -> no curl ----------------------------------------
  advance_ms 1000
  hook_stop "$A" "$REPO"
  expect_ok "quiet stop without notify config"
  assert_eq "$(awaiting_count "$A")" 1 "awaiting-input status posted (positive control)"
  sleep 0.3
  if [ -s "$CURL_LOG" ]; then
    fail "no notify.json configured, yet curl was invoked: $(head -1 "$CURL_LOG")"
  fi

  # ---- with notify.json -> ONE fire-and-forget curl per stopping point --
  printf '%s\n' '{"ntfy_topic":"harness-notify-topic"}' > "$COMMS_STATE_DIR/notify.json"
  verb "$A" "$REPO" say "un-dedup the next stop"
  expect_ok "alice say (breaks status dedup)"
  advance_ms 1000
  elapsed_ms 1500 hook_stop "$A" "$REPO"
  expect_ok "stop with notify config"
  assert_eq "$(awaiting_count "$A")" 2 "second awaiting-input status posted"
  wait_for_contains "$CURL_LOG" "ntfy.sh/harness-notify-topic" 50 "background notify curl after the stop"
  lines=$(wc -l < "$CURL_LOG" | tr -d ' ')
  assert_eq "$lines" 1 "exactly ONE curl per stopping point"

  # ---- an emitted overlap warning also notifies, still within budget ----
  hook_touch "$B" "$REPO" "$REPO/backend/api/hotfile.ts"
  expect_ok "bob touch"
  advance_ms 30000
  elapsed_ms 150 hook_warn "$A" "$REPO" "$REPO/backend/api/hotfile.ts"
  expect_ok "overlap warn with notify config"
  assert_contains "$(ctx_of)" "backend/api/hotfile.ts" "warning emitted (positive control)"
  wait_for_count "$CURL_LOG" "ntfy.sh/harness-notify-topic" 2 50 "background notify curl after the overlap warning"
}
