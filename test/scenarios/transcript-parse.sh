# transcript-parse — SPEC v4 parsing/rendering. A fabricated
# <projects>/<slug>/<sid>.jsonl with user + assistant + tool_use turns (plus a
# tool_result and a meta record) must render CLEAN via GET /api/transcript:
#   * user text and assistant text blocks, in order;
#   * tool calls collapsed to a compact "⚙ <tool>" marker — NOT raw args;
#   * raw tool RESULT content dropped;
#   * meta record types dropped;
#   * each line is {role, text} with role in {user, assistant}.
# Asserts on parsed body shape + ordering + presence/absence of specific text,
# so a raw-JSON pass-through or a do-nothing stub fails on precise reasons.
. "$HARNESS_DIR/lib/v4.sh"

scenario_run() {
  make_projects_dir
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  # Fabricate a realistic CC transcript: prompt -> assistant text -> tool call
  # -> tool result -> meta -> prompt -> assistant text.
  append_transcript "$A" "$REPO" "$(tx_user "USER_ONE_add_the_parser")"
  append_transcript "$A" "$REPO" "$(tx_assistant_text "ASSISTANT_ONE_on_it")"
  append_transcript "$A" "$REPO" "$(tx_assistant_tool "Bash" "RAWARG_SHOULD_NOT_APPEAR_12345")"
  append_transcript "$A" "$REPO" "$(tx_tool_result "TOOLRESULT_SHOULD_NOT_APPEAR_67890")"
  append_transcript "$A" "$REPO" "$(tx_meta "META_SHOULD_NOT_APPEAR_summary")"
  append_transcript "$A" "$REPO" "$(tx_user "USER_TWO_now_test_it")"
  append_transcript "$A" "$REPO" "$(tx_assistant_text "ASSISTANT_TWO_tests_green")"

  viewer_server_start_v4 "$key"
  mirror_on
  assert_http_2xx "enable mirror"

  get_transcript "$A"
  assert_eq "$HTTP_STATUS" 200 "GET /api/transcript 200 with flag on"

  # Shape: lines[] carry {role, text}; roles are only user/assistant.
  assert_json "$HTTP_BODY" '.lines | type == "array" and length >= 4' "body has a lines array with the rendered turns"
  assert_json "$HTTP_BODY" '.lines | all(.role == "user" or .role == "assistant")' "every rendered line's role is user or assistant"
  assert_json "$HTTP_BODY" '[.lines[] | select(.role == "user")] | length >= 2' "both user prompts rendered as user turns"
  assert_json "$HTTP_BODY" '[.lines[] | select(.role == "assistant")] | length >= 2' "assistant turns rendered as assistant"

  txt=$(transcript_texts)

  # Clean user/assistant text, in conversational order.
  assert_before "$txt" "USER_ONE_add_the_parser" "ASSISTANT_ONE_on_it" "user prompt precedes its assistant reply"
  assert_before "$txt" "ASSISTANT_ONE_on_it" "USER_TWO_now_test_it" "first exchange precedes the second prompt"
  assert_before "$txt" "USER_TWO_now_test_it" "ASSISTANT_TWO_tests_green" "second prompt precedes its reply"

  # Tool call collapsed to the compact "⚙ <tool>" marker.
  assert_contains "$txt" "⚙" "tool call collapsed to the ⚙ marker"
  assert_contains "$txt" "Bash" "collapsed marker names the tool"

  # Raw args, raw tool results, and meta records are all dropped from the body.
  assert_not_contains "$HTTP_BODY" "RAWARG_SHOULD_NOT_APPEAR_12345" "raw tool args must not be rendered"
  assert_not_contains "$HTTP_BODY" "TOOLRESULT_SHOULD_NOT_APPEAR_67890" "raw tool results must not be rendered"
  assert_not_contains "$HTTP_BODY" "META_SHOULD_NOT_APPEAR_summary" "meta record types must be dropped"

  viewer_server_stop
}
