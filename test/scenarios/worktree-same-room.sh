# worktree-same-room — SPEC "Room identity": a linked git worktree resolves
# to the MAIN repository's room, so sessions in the main checkout and in the
# worktree share one room (built from a throwaway repo + `git worktree add`
# inside the mktemp root).
scenario_run() {
  standard_repo
  WT="$SCEN_ROOT/wt"
  if ! git -C "$REPO" worktree add -q "$WT" -b wt-branch; then
    fail "test setup: git worktree add failed"
  fi

  A=$(spawn_session alice "$REPO")
  W=$(spawn_session wendy "$WT")

  hook_join "$A" "$REPO"
  expect_ok "hook-join in main checkout"
  hook_join "$W" "$WT"
  expect_ok "hook-join in linked worktree"

  assert_eq "$(room_count)" "1" "main checkout and linked worktree share ONE room"

  assert_json "$(cat "$(room_dir)/room.json")" '.repo_root | endswith("/repo")' "room.json points at the MAIN repo root"

  na=$(feed_count ".kind == \"join\" and .session_id == \"$A\"")
  if [ "$na" -lt 1 ]; then
    fail "join record missing for the main-checkout session"
  fi
  nw=$(feed_count ".kind == \"join\" and .session_id == \"$W\"")
  if [ "$nw" -lt 1 ]; then
    fail "join record missing for the worktree session"
  fi
  nb=$(feed_count ".kind == \"join\" and .session_id == \"$W\" and .branch == \"wt-branch\"")
  if [ "$nb" -lt 1 ]; then
    fail "worktree session's join record must carry its own branch (wt-branch)"
  fi
}
