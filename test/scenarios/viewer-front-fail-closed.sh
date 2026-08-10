# viewer-front-fail-closed — the viewer must not treat the ABSENCE of a
# Tailscale identity header as proof that a request is local.
#
# Regression guard for an auth-fails-open hole. Every `tailscale serve` request
# also arrives from 127.0.0.1, because the proxy connects to loopback — so the
# client-address check separated nothing, and the only discriminator between
# "trusted local" and "must authenticate" was header PRESENCE. Any front that
# does not inject identity headers (funnel, or a plain TCP serve) therefore
# landed on the trusted branch: an unauthenticated public read/write service,
# able to post and steer as the operator and read every room.
#
# Now: funnel requests are refused outright, and once fronting is configured a
# keyless loopback request gets the static shell and nothing else. The
# local-only case (no viewer-config.json) is deliberately unchanged.
. "$HARNESS_DIR/lib/v2.sh"
. "$HARNESS_DIR/lib/v5.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  key=$(room_key)

  # -- local-only install: no fronting configured, behavior unchanged -------
  clear_viewer_config
  viewer_server_start "$key"
  http_request GET /api/roster
  assert_eq "$HTTP_STATUS" "200" "no fronting configured: loopback read works with no key"
  viewer_server_stop

  # -- fronting configured: loopback alone stops being proof ---------------
  write_viewer_config "op@example.com"
  viewer_server_start "$key"

  # The purest statement of the hole, asserted before anything else: a funnel
  # request carries no identity header and arrives from 127.0.0.1, so the old
  # rule authorized it outright — anonymous, from the public internet.
  http_request GET /api/roster --header "Tailscale-Funnel-Request: true"
  assert_eq "$HTTP_STATUS" "403" "a funnel request is refused (public internet, anonymous)"

  http_request GET /api/roster
  assert_eq "$HTTP_STATUS" "403" "fronted: a keyless loopback read is refused"

  CK=$(console_key_from_log)
  if [ -z "$CK" ]; then
    fail "the server must print its console key in the launch URL (#k=...)"
  fi

  http_request GET /
  assert_eq "$HTTP_STATUS" "200" "the static shell still loads so a keyless tab can explain itself"

  http_request GET /api/roster --header "X-AC-Console-Key: $CK"
  assert_eq "$HTTP_STATUS" "200" "the console key authorizes reads"

  http_request GET /api/roster --header "X-AC-Console-Key: not-the-key"
  assert_eq "$HTTP_STATUS" "403" "a wrong console key is refused"

  # -- writes never ride the static-shell allowance ------------------------
  http_request POST /api/say --data '{"text":"keyless-write-attempt"}'
  assert_eq "$HTTP_STATUS" "403" "fronted: a keyless write is refused"
  assert_eq "$(feed_count '.kind == "say"')" "0" "zero state change on a refused write"

  http_request POST /api/say --header "X-AC-Console-Key: $CK" --data '{"text":"keyed-write"}'
  assert_eq "$HTTP_STATUS" "200" "a keyed write is accepted"
  assert_eq "$(feed_count '.kind == "say"')" "1" "the keyed write landed"

  # -- tailnet identity path unchanged -------------------------------------
  http_request GET /api/roster --header "Tailscale-User-Login: op@example.com"
  assert_eq "$HTTP_STATUS" "200" "a matching tailnet identity still authorizes"

  http_request GET /api/roster --header "Tailscale-User-Login: someone@else.com"
  assert_eq "$HTTP_STATUS" "403" "a mismatched tailnet identity is refused"

  # -- funnel is refused outright, whatever else it carries ----------------
  http_request GET /api/roster --header "Tailscale-Funnel-Request: true" --header "X-AC-Console-Key: $CK"
  assert_eq "$HTTP_STATUS" "403" "a funnel request is refused even holding a valid console key"

  http_request GET /api/roster --header "Tailscale-Funnel-Request: true" --header "Tailscale-User-Login: op@example.com"
  assert_eq "$HTTP_STATUS" "403" "a funnel request is refused even with a matching identity"

  http_request POST /api/say --header "Tailscale-Funnel-Request: true" --header "X-AC-Console-Key: $CK" --data '{"text":"funnel-write"}'
  assert_eq "$HTTP_STATUS" "403" "funnel writes are refused"
  assert_eq "$(feed_count '.kind == "say"')" "1" "no funnel request changed state"

  viewer_server_stop
}
