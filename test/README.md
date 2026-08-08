# agent-comms test harness

Simulation harness for the whole agent-comms contract (`SPEC.md`). It spins up
fake-but-real Claude Code sessions, drives the engine's hook subcommands and
user verbs exactly the way the Claude Code harness would, time-travels via
`COMMS_NOW_MS`, and asserts on both the hook output and the on-disk room state.

## Running

```sh
bash test/harness.sh              # all 21 scenarios (13 v1 + 8 v2)
bash test/harness.sh overlap-warn # a single scenario
bash test/harness.sh --list      # scenario names
```

One `PASS <name>` / `FAIL <name>: <reason>` line per scenario, a summary line,
and a nonzero exit if anything failed. `HARNESS_VERBOSE=1` additionally dumps
the failing scenario's stderr.

## Guarantees

- **Full isolation.** Every scenario runs in a fresh `mktemp` root; all of
  `COMMS_STATE_DIR`, `COMMS_SESSIONS_DIR`, `COMMS_NAMES_FILE`, `CLAUDE_DIR`,
  and even `HOME` point inside it. `COMMS_DISABLED` and `CLAUDE_SESSION_ID`
  are unset. Nothing outside the mktemp root is ever read or written.
- **Real liveness.** Fake sessions are real `sleep 3600` pids with registry
  JSON (`<pid>.json`) and names-file lines, so `kill -0`-based liveness
  behaves exactly as in production. `dead-session-gc` kills a pid for real.
- **Time travel.** `set_now <ms>` / `advance_ms <delta>` drive `COMMS_NOW_MS`,
  letting scenarios cross the 10-min touch-dedup, 15-min warn-dedup, and
  30-min overlap windows instantly.
- **Hang-proof.** Every engine invocation runs under a 10-second
  process-group timeout (`test/lib/runner.py`, python3 stdlib only). A
  missing, broken, or hanging `bin/comms.sh` yields clean per-scenario FAIL
  lines with the reason — the harness itself never crashes or hangs.
- **Honest latency checks.** `elapsed_ms 150 hook_warn ...` asserts the
  SPEC's wall-time budget for `hook-warn` / `hook-inject`; the measurement is
  taken tightly around the engine process, not around harness plumbing.
- **Teardown always runs.** Spawned pids are killed and the mktemp root
  removed even when a scenario fails or the run is interrupted.

## Scenarios (SPEC "Test harness" section — exact names)

| Scenario | Verifies |
|---|---|
| `overlap-warn` | pre-edit warning: banner + other session's name + path, `overlap` feed record, 15-min warn dedup, ≥2-component dirname-prefix rule, <150ms |
| `no-overlap-silence` | non-overlapping edits stay silent (incl. bare 1-component prefix and own touches) |
| `dm-delivery` | `dm` verb by display name → recipient's next injection; sender excluded; <150ms |
| `broadcast-say-no-files` | file-less `say` reaches everyone; `say --files` only overlapping sessions |
| `cursor-advance-idempotent` | delivered once, cursor = feed size, second inject silent |
| `mute-pause-semantics` | `muted-<sid>` (warn+inject suppressed, cursor still advances), `pause-<sid>` (touches skipped, status record), room `paused` |
| `rotation-cursor-reset` | >5MB feed archived by `hook-join`; stale cursor > size resets to 0 and re-anchors |
| `dead-session-gc` | `gc` prunes dead-session state, appends synthetic `leave`, never touches registry files |
| `subagent-burst-dedup` | 5 rapid touches → one `touch` feed record; new record after the 10-min window |
| `torn-line-tolerance` | corrupt feed lines silently dropped by inject and `log` |
| `non-git-noop` | non-git cwd: every hook exits 0, silent, zero room state |
| `worktree-same-room` | `git worktree add` checkout maps to the MAIN repo's room (one room, both joins, worktree branch recorded) |
| `hot-path-load` | SPEC "Bounded hot paths" worst case: 200-line touch TSVs on two live sessions + ~64KB unread backlog; warn+inject <150ms, warn ≤2000 bytes as one summary line per session (≤3 paths + `(+N more)`), `overlap` record files ≤10 |

## v2 scenarios (SPEC "# v2" section — exact names)

| Scenario | Verifies |
|---|---|
| `steer-delivered-at-stop` | pending operator steer → `hook-stop` emits `{"decision":"block"}` with the authoritative operator banner; per-sid inbox (`steer/<sid>.jsonl`) consumed atomically; next stop → no block + ONE "at a stopping point — awaiting input" status |
| `steer-delivered-on-prompt` | `hook-inject` consumes pending steers FIRST and prepends them (operator banner) ahead of ordinary v1-bannered traffic; consumed, never repeated; <150ms |
| `steer-once-only` | at-most-once per session across BOTH paths (stop→inject and inject→stop), for targeted and room-wide steers; a room steer still reaches each OTHER session that hasn't seen it |
| `steer-producer-guard` | agent-context `steer` verb refused with zero steer state; agent `say`/`dm` spoofing `[agent-comms:operator]` dropped by the inject filter and never surfaces at a stop |
| `stop-status-dedup` | repeated quiet stops → ONE awaiting-input status; dedup keys on THIS sid's latest feed record (another session's traffic doesn't reset it; the sid's own activity does) |
| `stop-hook-active-guard` | `stop_hook_active: true` → immediate exit 0: no block, inbox untouched, no status; the same steer then delivers on a normal stop (positive control) |
| `post-endpoint-auth` | `viewer/server.py` on a mktemp room + free loopback port: loopback writes OK (operator attribution) without fronting; with `viewer-config.json`, missing/mismatched `Tailscale-User-Login` → 403 with ZERO state change, matching login → accepted; reads follow the same rule; clean FAIL if server.py isn't built yet |
| `notify-optional` | no `notify.json` → no curl; with `{"ntfy_topic":…}` → ONE background curl to `ntfy.sh/<topic>` per stopping point (and on emitted overlap warnings), recorded by a PATH `curl` shim that sleeps 3s so a blocking implementation blows the wall-time budget |

v2 helpers live in `test/lib/v2.sh` (sourced per-scenario, never by v1
scenarios): `hook_stop`, `op_steer` (operator-shell steer producer),
`steer_inbox_file`, `awaiting_count`, `assert_operator_banner`,
`assert_before`, `make_curl_shim` / `make_tailscale_shim` (PATH shims —
tailscale is never installed for real; curl never reaches the network),
`viewer_server_start` / `viewer_server_stop` / `http_request` /
`assert_http_2xx` (drive `viewer/server.py` via its `AC_*` env contract and
a python3-stdlib client, `test/lib/httpreq.py` — no curl, nothing piped),
and `wait_for_contains` / `wait_for_count` (bounded polls for background
effects). Server pids are registered in the scenario's pid file, so
teardown always reaps them.

## Scenario API

Each `test/scenarios/<name>.sh` defines `scenario_run()` and is sourced into
an isolated `set -e` subshell with these helpers available:

- `spawn_session <name> <cwd>` → prints sid; `session_pid <sid>`
- `hook <sid> <cwd> <subcmd> <payload-json>` — builds the hook stdin envelope
  and pipes it to `bin/comms.sh`; sugar: `hook_touch` `hook_warn` `hook_inject`
  `hook_join` `hook_leave`
- `verb <sid> <cwd> <verb> [args…]` — user verb with `CLAUDE_SESSION_ID` set
- results of the last invocation: `$HOOK_RC` `$HOOK_OUT` `$HOOK_ERR` `$HOOK_MS`;
  `ctx_of` extracts `.hookSpecificOutput.additionalContext`
- `set_now` / `advance_ms`, `elapsed_ms <budget-ms> <cmd…>`
- asserts: `expect_ok`, `assert_contains`, `assert_not_contains`,
  `assert_empty`, `assert_eq`, `assert_json <json> <jq-expr> <label>`,
  `assert_file_exists`, `assert_file_absent`, `assert_banner`, `fail <reason>`
- state: `room_dir` `room_count` `feed_file` `feed_count <jq-filter>`
  `cursor_of <sid>` `file_size`, `standard_repo`, `inflate_feed`

`HARNESS_COMMS_BIN=/path/to/engine.sh` points the harness at an alternate
engine build (used to self-test the harness against broken/hanging stubs).

bash 3.2 / BSD userland compatible; dependencies: jq, git, python3 (stdlib),
uuidgen, awk.
