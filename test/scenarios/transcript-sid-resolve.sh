# transcript-sid-resolve — SPEC v4 path resolution. The server resolves the
# sid's cwd from the live roster / registry, then computes
# <projects>/<slug>/<sid>.jsonl where slug = that cwd with every non-[A-Za-z0-9]
# char replaced by '-'. To prove it uses the SESSION's registered cwd (not the
# server's own working dir, and not a blind glob for <sid>.jsonl):
#   * the session is registered with cwd = a subdir of the repo ($REPO/sub),
#     which is DISTINCT from the server's cwd ($REPO) yet still resolves to the
#     same room;
#   * the true transcript lives at slug_of($REPO/sub)/<sid>.jsonl;
#   * a DECOY at slug_of($REPO)/<sid>.jsonl (the repo-root slug the server would
#     pick if it ignored the roster cwd) holds text that must NOT surface.
# A correct resolver returns the true content and never the decoy.
. "$HARNESS_DIR/lib/v4.sh"

scenario_run() {
  make_projects_dir
  standard_repo
  SUB="$REPO/sub"
  mkdir -p "$SUB"
  # Registered cwd is the subdir; it still resolves (via git) to the repo room.
  A=$(spawn_session alice "$SUB")
  hook_join "$A" "$SUB"
  expect_ok "hook-join alice (from subdir cwd)"
  key=$(room_key)

  # True transcript at the slug derived from the registered cwd ($REPO/sub).
  append_transcript "$A" "$SUB" "$(tx_user "CORRECT_SLUG_from_registered_cwd")"
  append_transcript "$A" "$SUB" "$(tx_assistant_text "CORRECT_SLUG_reply")"

  # Decoy at the repo-root slug — same <sid>.jsonl basename, wrong directory.
  append_transcript "$A" "$REPO" "$(tx_user "WRONG_SLUG_repo_root_decoy")"

  # Sanity: the two slugs really differ, else the test proves nothing.
  if [ "$(slug_of_cwd "$SUB")" = "$(slug_of_cwd "$REPO")" ]; then
    fail "internal: subdir and repo-root slugs must differ for this test"
  fi

  viewer_server_start_v4 "$key"
  mirror_on
  assert_http_2xx "enable mirror"

  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 200 "GET /api/transcript 200"
  assert_contains "$HTTP_BODY" "CORRECT_SLUG_from_registered_cwd" "resolver reads the transcript at slug(registered cwd)"
  assert_contains "$HTTP_BODY" "CORRECT_SLUG_reply" "resolver returns the full resolved transcript"
  assert_not_contains "$HTTP_BODY" "WRONG_SLUG_repo_root_decoy" "resolver must use the roster cwd, not the repo-root / server cwd"

  viewer_server_stop
}
