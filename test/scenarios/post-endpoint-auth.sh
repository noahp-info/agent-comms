# post-endpoint-auth — SPEC viewer "Auth rule":
#   0. Tailscale-Funnel-Request present -> 403 always;
#   1. Tailscale-User-Login present + fronting configured + equals
#      allowed_login -> authorized; otherwise -> 403 with ZERO state change;
#   2. loopback with NO identity header -> authorized when fronting is NOT
#      configured; when it IS configured, only with a valid console key
#      (header absence is not evidence of locality — every `tailscale serve`
#      request also arrives from 127.0.0.1);
#   3. non-loopback client address -> 403.
# Reads follow the same rule. Writes attribute to the operator identity.
#
# Runs viewer/server.py directly against this scenario's mktemp room on a
# free loopback port (clean FAIL, never a crash, if server.py is not built
# yet). A fake `tailscale` shim sits first on PATH — the real binary is
# never installed on this machine and must never be invoked.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  rd=$(room_dir)
  key=$(room_key)
  if [ -z "$key" ]; then
    fail "room.json has no room_key"
  fi
  make_tailscale_shim logged-in "operator@tail.example.com"

  steer_bytes() {
    cat "$rd/steer"/* 2>/dev/null | wc -c | tr -d ' '
  }

  # ---- phase 1: loopback, no fronting configured ------------------------
  viewer_server_start "$key"
  http_request GET /api/room
  assert_http_2xx "GET /api/room"
  assert_contains "$HTTP_BODY" "$key" "server must serve THIS mktemp room, not some other state"

  http_request POST /api/say --data '{"text":"loopback-operator-say-ok"}'
  assert_http_2xx "loopback POST /api/say without fronting"
  n=$(feed_count '.kind == "say" and .text == "loopback-operator-say-ok"')
  if [ "$n" -lt 1 ]; then
    fail "accepted POST /api/say must append the say to messages.jsonl (found $n)"
  fi
  n=$(feed_count '.kind == "say" and .text == "loopback-operator-say-ok" and (.session_id == "operator" or ((.name // "") | contains("operator")))')
  if [ "$n" -lt 1 ]; then
    fail "viewer writes must attribute to the operator identity"
  fi

  http_request POST /api/steer --data "{\"to\":\"$A\",\"text\":\"viewer-steer-abc\"}"
  assert_http_2xx "loopback POST /api/steer without fronting"
  assert_file_exists "$rd/steer/$A.jsonl" "steer POST queues the per-sid inbox entry"
  assert_contains "$(cat "$rd/steer/$A.jsonl")" "viewer-steer-abc" "steer text queued"

  # Rule 3 without fronting: an identity header with NO fronting configured
  # claims a tailnet identity the server cannot verify -> 403, no state.
  feed_before=$(file_size "$(feed_file)")
  http_request POST /api/say --header "Tailscale-User-Login: operator@tail.example.com" --data '{"text":"identity-without-fronting"}'
  assert_eq "$HTTP_STATUS" 403 "identity header without fronting configured -> 403"
  assert_eq "$(file_size "$(feed_file)")" "$feed_before" "unfronted identity 403 leaves the feed byte-identical"

  # ---- phase 2: fronting configured -> the three amended rows -----------
  viewer_server_stop
  p2=$(free_port)
  jq -n --arg l "operator@tail.example.com" --argjson p "$p2" '{allowed_login: $l, port: $p}' > "$rd/viewer-config.json"
  viewer_server_start "$key" "$p2"

  feed_before=$(file_size "$(feed_file)")
  steer_before=$(steer_bytes)

  # Row 3 (mismatch) — 403, zero state change (state asserts anchored HERE,
  # before any authorized fronted write).
  http_request POST /api/say --header "Tailscale-User-Login: intruder@evil.example" --data '{"text":"spoofed-fronted-say"}'
  assert_eq "$HTTP_STATUS" 403 "mismatched identity header -> 403"
  http_request POST /api/steer --header "Tailscale-User-Login: intruder@evil.example" --data "{\"to\":\"$A\",\"text\":\"spoofed-steer\"}"
  assert_eq "$HTTP_STATUS" 403 "spoofed steer -> 403"

  assert_eq "$(file_size "$(feed_file)")" "$feed_before" "403s must leave the feed byte-identical"
  assert_eq "$(steer_bytes)" "$steer_before" "403s must queue no steer inbox bytes"
  n=$(feed_count '.text == "spoofed-fronted-say" or .text == "spoofed-steer"')
  assert_eq "$n" 0 "no rejected payload text anywhere in the feed"

  # Rule 2, fronted half. This assertion used to require the OPPOSITE — that a
  # headerless loopback write was authorized "because loopback stays trusted".
  # That was the fail-open: every `tailscale serve` request also arrives from
  # 127.0.0.1, so header absence proved nothing, and any front that does not
  # inject identity headers became an anonymous public write endpoint.
  http_request POST /api/say --data '{"text":"headerless-fronted-say"}'
  assert_eq "$HTTP_STATUS" 403 "fronted + NO identity header + no console key -> 403"
  n=$(feed_count '.kind == "say" and .text == "headerless-fronted-say"')
  assert_eq "$n" 0 "a headerless fronted write must not land in the feed"

  # The operator's own browser holds the console key and still works.
  CK=$(console_key_from_log)
  http_request POST /api/say --header "X-AC-Console-Key: $CK" --data '{"text":"keyed-fronted-say"}'
  assert_http_2xx "fronted + console key -> authorized"
  n=$(feed_count '.kind == "say" and .text == "keyed-fronted-say"')
  if [ "$n" -lt 1 ]; then
    fail "keyed fronted write must land in the feed (found $n)"
  fi

  http_request POST /api/say --header "Tailscale-User-Login: operator@tail.example.com" --data '{"text":"fronted-matching-say"}'
  assert_http_2xx "matching identity header accepted"
  n=$(feed_count '.kind == "say" and .text == "fronted-matching-say"')
  if [ "$n" -lt 1 ]; then
    fail "matching-identity write must land in the feed (found $n)"
  fi

  # ---- reads follow the same rule ---------------------------------------
  http_request GET "/api/messages?since=0" --header "Tailscale-User-Login: intruder@evil.example"
  assert_eq "$HTTP_STATUS" 403 "reads rejected on identity mismatch"
  http_request GET "/api/messages?since=0" --header "Tailscale-User-Login: operator@tail.example.com"
  assert_http_2xx "reads allowed with matching identity"
  assert_contains "$HTTP_BODY" "fronted-matching-say" "authorized read returns the feed"
  http_request GET "/api/messages?since=0"
  assert_eq "$HTTP_STATUS" 403 "headerless loopback read is refused while fronted"
  http_request GET "/api/messages?since=0" --header "X-AC-Console-Key: $CK"
  assert_http_2xx "the operator's keyed browser reads fine while fronted"
  assert_contains "$HTTP_BODY" "keyed-fronted-say" "keyed read returns the feed"

  viewer_server_stop
}
