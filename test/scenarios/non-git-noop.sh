# non-git-noop — SPEC "Room identity": a cwd outside any git repository is a
# silent no-op everywhere — every hook exits 0 with no output and no room
# state is created. Ends with a positive control: the SAME session driven
# from a real git cwd MUST create state, proving the earlier silence came
# from the non-git check and not from a do-nothing engine.
scenario_run() {
  PLAIN="$SCEN_ROOT/plain"
  mkdir -p "$PLAIN"
  P=$(spawn_session pat "$PLAIN")

  hook_join "$P" "$PLAIN"
  expect_ok "hook-join in non-git cwd"
  assert_empty "$HOOK_OUT" "hook-join silent outside git"

  hook_touch "$P" "$PLAIN" "$PLAIN/notes.txt"
  expect_ok "hook-touch in non-git cwd"
  assert_empty "$HOOK_OUT" "hook-touch silent outside git"

  hook_warn "$P" "$PLAIN" "$PLAIN/notes.txt"
  expect_ok "hook-warn in non-git cwd"
  assert_empty "$HOOK_OUT" "hook-warn silent outside git"

  hook_inject "$P" "$PLAIN"
  expect_ok "hook-inject in non-git cwd"
  assert_empty "$HOOK_OUT" "hook-inject silent outside git"

  hook_leave "$P" "$PLAIN"
  expect_ok "hook-leave in non-git cwd"
  assert_empty "$HOOK_OUT" "hook-leave silent outside git"

  assert_eq "$(room_count)" "0" "no room may be created for a non-git cwd"

  # Positive control: drive the SAME session from a real git cwd inside the
  # mktemp root. State MUST now appear — a do-nothing engine that "passed"
  # every silence assert above fails here.
  standard_repo

  hook_join "$P" "$REPO"
  expect_ok "hook-join in git cwd (positive control)"
  hook_touch "$P" "$REPO" "$REPO/notes.txt"
  expect_ok "hook-touch in git cwd (positive control)"

  assert_eq "$(room_count)" "1" "positive control: git cwd must create exactly one room"
  rd=$(room_dir)
  assert_file_exists "$rd/touches/$P.tsv" "positive control: touch TSV recorded in git cwd"
  assert_contains "$(cat "$rd/touches/$P.tsv")" "notes.txt" "positive control: TSV holds the touched path"
  n=$(feed_count '.kind == "join"')
  assert_eq "$n" "1" "positive control: join record reached the feed"
  n=$(feed_count '.kind == "touch"')
  assert_eq "$n" "1" "positive control: touch record reached the feed"
}
