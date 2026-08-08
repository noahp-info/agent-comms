# no-overlap-silence — SPEC "hook-warn" + "Overlap rule": edits that do NOT
# overlap another session's touches stay silent. Covers: unrelated area,
# repo-root file, the bare single-component dirname prefix (src never
# matches src/deep), and one's own touches never triggering a self-warning.
scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  hook_touch "$A" "$REPO" "$REPO/backend/billing/x.ts"
  expect_ok "hook-touch alice backend/billing/x.ts"
  hook_touch "$A" "$REPO" "$REPO/src/a.c"
  expect_ok "hook-touch alice src/a.c"
  hook_touch "$B" "$REPO" "$REPO/docs/notes.md"
  expect_ok "hook-touch bob docs/notes.md"

  # Positive control: before asserting silence, prove the touches actually
  # landed. Without this the scenario is all-negative and a do-nothing engine
  # would pass every assert below.
  rd=$(room_dir)
  assert_file_exists "$rd/touches/$A.tsv" "positive control: alice's touch TSV recorded"
  assert_contains "$(cat "$rd/touches/$A.tsv")" "backend/billing/x.ts" "positive control: alice's TSV holds the billing touch"
  assert_file_exists "$rd/touches/$B.tsv" "positive control: bob's touch TSV recorded"
  n=$(feed_count '.kind == "touch"')
  assert_eq "$n" "3" "positive control: all three touches reached the feed"

  advance_ms 30000

  hook_warn "$B" "$REPO" "$REPO/frontend/app/y.ts"
  expect_ok "hook-warn unrelated area"
  assert_empty "$HOOK_OUT" "unrelated path must not warn"

  hook_warn "$B" "$REPO" "$REPO/README.md"
  expect_ok "hook-warn repo-root file"
  assert_empty "$HOOK_OUT" "repo-root file must not warn"

  # src/a.c vs src/deep/b.c: dirnames differ; the shorter dirname 'src' has
  # only 1 component, so the prefix rule must NOT match.
  hook_warn "$B" "$REPO" "$REPO/src/deep/b.c"
  expect_ok "hook-warn single-component prefix"
  assert_empty "$HOOK_OUT" "bare single-component dirname prefix must not warn"

  # bob's own touch of docs/notes.md must never warn bob
  hook_warn "$B" "$REPO" "$REPO/docs/notes.md"
  expect_ok "hook-warn own touch"
  assert_empty "$HOOK_OUT" "a session's own touches must not warn it"

  n=$(feed_count '.kind == "overlap"')
  assert_eq "$n" "0" "no overlap records should be appended"
}
