# mute-pause-semantics — SPEC flags:
#   muted-<sid>  suppresses warnings and injections (inject still advances
#                the cursor);
#   pause-<sid>  stealth: the session's own touches are not recorded, and a
#                status record is appended on pause;
#   paused       (room-wide) suppresses warnings for everyone.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  hook_touch "$A" "$REPO" "$REPO/backend/api/a.ts"
  expect_ok "hook-touch alice"
  rd=$(room_dir)

  # -- mute suppresses warnings ------------------------------------------
  verb "$B" "$REPO" mute
  expect_ok "mute verb"
  assert_file_exists "$rd/muted-$B" "muted flag file"

  advance_ms 30000
  hook_warn "$B" "$REPO" "$REPO/backend/api/a.ts"
  expect_ok "hook-warn while muted"
  assert_empty "$HOOK_OUT" "muted session must get no warning"

  verb "$B" "$REPO" unmute
  expect_ok "unmute verb"
  assert_file_absent "$rd/muted-$B" "muted flag removed"

  # +16 min: any dedup window is expired, touch still < 30 min old
  advance_ms 960000
  hook_warn "$B" "$REPO" "$REPO/backend/api/a.ts"
  expect_ok "hook-warn after unmute"
  assert_contains "$(ctx_of)" "backend/api/a.ts" "warning fires again after unmute"

  # -- muted inject is silent but still advances the cursor --------------
  verb "$B" "$REPO" mute
  expect_ok "mute verb (again)"
  verb "$A" "$REPO" say "missed-while-muted"
  expect_ok "say while bob muted"
  advance_ms 1000
  hook_inject "$B" "$REPO"
  expect_ok "hook-inject while muted"
  assert_empty "$HOOK_OUT" "muted inject must be silent"
  assert_eq "$(cursor_of "$B")" "$(file_size "$(feed_file)")" "muted inject still advances cursor"
  verb "$B" "$REPO" unmute
  expect_ok "unmute verb (again)"

  # -- per-session pause: own touches are skipped ------------------------
  status_before=$(feed_count '.kind == "status"')
  verb "$A" "$REPO" pause
  expect_ok "pause verb"
  assert_file_exists "$rd/pause-$A" "pause flag file"
  status_after=$(feed_count '.kind == "status"')
  if [ "$status_after" -le "$status_before" ]; then
    fail "pause must append a status record noting it ($status_before -> $status_after)"
  fi

  hook_touch "$A" "$REPO" "$REPO/backend/api/paused-era.ts"
  expect_ok "hook-touch while paused"
  assert_not_contains "$(cat "$rd/touches/$A.tsv")" "paused-era" "touches skipped while paused"

  verb "$A" "$REPO" resume
  expect_ok "resume verb"
  assert_file_absent "$rd/pause-$A" "pause flag removed"

  hook_touch "$A" "$REPO" "$REPO/backend/api/fresh.ts"
  expect_ok "hook-touch after resume"
  assert_contains "$(cat "$rd/touches/$A.tsv")" "backend/api/fresh.ts" "touches recorded after resume"

  # -- room-wide pause suppresses warnings -------------------------------
  verb "$A" "$REPO" pause --room
  expect_ok "pause --room verb"
  assert_file_exists "$rd/paused" "room paused flag file"

  advance_ms 30000
  hook_warn "$B" "$REPO" "$REPO/backend/api/fresh.ts"
  expect_ok "hook-warn while room paused"
  assert_empty "$HOOK_OUT" "room pause must suppress warnings"

  verb "$A" "$REPO" resume --room
  expect_ok "resume --room verb"
  assert_file_absent "$rd/paused" "room paused flag removed"

  advance_ms 960000
  hook_warn "$B" "$REPO" "$REPO/backend/api/fresh.ts"
  expect_ok "hook-warn after room resume"
  assert_contains "$(ctx_of)" "backend/api/fresh.ts" "warning returns after room resume"
}
