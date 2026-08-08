# hot-path-load — SPEC "Bounded hot paths": the worst case the toy-sized
# scenarios never exercised. Two live sessions, 200-line touch TSVs on BOTH
# (200 distinct paths sharing a dirname, so overlap matching actually fires
# at scale), and a ~64KB unread say-backlog for the receiving session. Then:
#   * hook-warn and hook-inject each complete in <120ms (elapsed_ms budget —
#     tighter than the 150ms hook ceiling so bounded-ness is asserted with
#     real headroom; an unbounded regression lands at 200ms+)
#   * warn additionalContext is <=2000 bytes TOTAL and summarized — ONE line
#     per other session naming <=3 overlapping paths plus "(+N more)", never
#     an enumeration of every match
#   * the `overlap` feed record's files array is capped at 10 entries
#   * positive controls: the warning AND the injection actually fired
#   * hook-stop — sync, fires on EVERY stop — stays under the same 120ms
#     budget against the loaded rig, and its awaiting-input status lands
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  standard_repo
  A=$(spawn_session alice "$REPO")
  B=$(spawn_session bob "$REPO")

  hook_join "$A" "$REPO"
  expect_ok "hook-join alice"
  hook_join "$B" "$REPO"
  expect_ok "hook-join bob"

  rd=$(room_dir)
  feed=$(feed_file)
  room_key=$(basename "$rd")

  # Seed the worst case directly (200 hook-touch round-trips would dominate
  # the scenario's own runtime; the TSVs and the feed are the engine's real
  # inputs either way):
  #   touches/<alice>.tsv  200 lines, distinct paths backend/billing/hot_NNN.ts,
  #                        all inside the 30-min warn window
  #   touches/<bob>.tsv    200 lines, distinct paths backend/billing/mine_NNN.ts,
  #                        all inside the 60-min inject window
  #   messages.jsonl       ~64KB of unread `say` records from alice whose files
  #                        overlap bob's touches (cursor for bob stays behind),
  #                        newest one carrying a distinctive tail marker
  mkdir -p "$rd/touches"
  python3 - "$rd" "$feed" "$room_key" "$A" "$B" "$REPO" "$COMMS_NOW_MS" << 'PY'
import json, sys
rd, feed, room, a_sid, b_sid, repo, now = sys.argv[1:8]
now = int(now)

with open("%s/touches/%s.tsv" % (rd, a_sid), "a") as f:
    for i in range(200):
        f.write("%d\tbackend/billing/hot_%03d.ts\n" % (now - (200 - i) * 900, i))
with open("%s/touches/%s.tsv" % (rd, b_sid), "a") as f:
    for i in range(200):
        f.write("%d\tbackend/billing/mine_%03d.ts\n" % (now - (200 - i) * 900, i))

pad = "load-test filler content to fatten every backlog line " * 4
wrote, i, lines = 0, 0, []
while wrote < 66000:  # ~64KB of unread backlog, a hair past the 65536 tail bound
    i += 1
    rec = {"v": 1, "ts": now - 300000 + i, "room": room, "session_id": a_sid,
           "name": "alice", "pid": 12345, "branch": "main", "worktree": repo,
           "kind": "say", "files": ["backend/billing/mine_%03d.ts" % (150 + i % 50)],
           "text": "backlog note %d %s" % (i, pad)}
    line = json.dumps(rec, separators=(",", ":")) + "\n"
    lines.append(line)
    wrote += len(line)
lines[-1] = lines[-1].replace("backlog note %d " % i, "backlog-tail-marker %d " % i)
with open(feed, "a") as f:
    f.write("".join(lines))
PY

  # ---- hook-warn under load ------------------------------------------------
  # bob edits backend/billing/main.ts: all 200 of alice's hot_ paths share its
  # dirname, so matching genuinely happens; the output must summarize.
  elapsed_ms 120 hook_warn "$B" "$REPO" "$REPO/backend/billing/main.ts"
  expect_ok "hook-warn under load"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "PreToolUse"' "warn fired (positive control)"
  ctx=$(ctx_of)
  assert_banner "$ctx" "warn context under load"
  assert_contains "$ctx" "alice" "warn names the other session"
  assert_contains "$ctx" "backend/billing/hot_" "warn names at least one overlapping path"

  bytes=$(printf '%s' "$ctx" | wc -c | tr -d ' ')
  if [ "$bytes" -gt 2000 ]; then
    fail "warn additionalContext is $bytes bytes; SPEC caps the total at 2000"
  fi

  # Summarization shape: ONE line per other session (alice is the only one),
  # naming at most 3 overlapping paths, with the rest rolled into "(+N more)".
  path_lines=$(printf '%s\n' "$ctx" | grep -c 'backend/billing/hot_' || true)
  if [ "$path_lines" -ne 1 ]; then
    fail "expected ONE summary line per other session naming its paths, found $path_lines lines with overlapping paths"
  fi
  path_mentions=$(printf '%s' "$ctx" | awk '{ n += gsub(/backend\/billing\/hot_/, "") } END { print n + 0 }')
  if [ "$path_mentions" -gt 3 ]; then
    fail "warn names $path_mentions overlapping paths; SPEC caps it at 3 plus a (+N more) summary"
  fi
  assert_contains "$ctx" "(+" "warn summarizes the surplus paths (open of '(+N more)')"
  assert_contains "$ctx" "more)" "warn summarizes the surplus paths (close of '(+N more)')"

  # ---- overlap feed record cap ---------------------------------------------
  flen=$(jq -Rn '[inputs | fromjson? // empty | select(.kind == "overlap")] | last | (.files // []) | length' < "$feed")
  case "$flen" in ''|*[!0-9]*) fail "no overlap feed record found after the warning" ;; esac
  if [ "$flen" -lt 1 ]; then
    fail "overlap feed record has an empty files array"
  fi
  if [ "$flen" -gt 10 ]; then
    fail "overlap feed record carries $flen files; SPEC caps the array at 10"
  fi

  # ---- hook-inject under load ----------------------------------------------
  # bob's cursor is still at 0, so the full ~64KB backlog is unread and every
  # candidate line's files must be matched against his (deduped) touch set.
  advance_ms 1000
  elapsed_ms 120 hook_inject "$B" "$REPO"
  expect_ok "hook-inject under load"
  assert_json "$HOOK_OUT" '.hookSpecificOutput.hookEventName == "UserPromptSubmit"' "inject fired (positive control)"
  ictx=$(ctx_of)
  assert_banner "$ictx" "inject context under load"
  assert_contains "$ictx" "backlog-tail-marker" "newest backlog message delivered"
  ibytes=$(printf '%s' "$ictx" | wc -c | tr -d ' ')
  # SPEC caps inject content at the newest 8 messages / ~2000 chars; allow
  # headroom for the banner and per-line formatting, but an unsummarized
  # backlog dump (tens of KB) must fail.
  if [ "$ibytes" -gt 4096 ]; then
    fail "inject additionalContext is $ibytes bytes; the ~2000-char cap is not being applied"
  fi

  # ---- write-time TSV prune (SPEC "Bounded hot paths" retention) -----------
  # The touch index is a live coordination index, not history: hook-touch must
  # prune entries past the 60-min matching window and hard-cap the file at the
  # 200 newest lines. Seed bob's TSV with 5000 lines (300 recent + 4700 stale),
  # drive ONE real hook-touch, and the file must come back bounded.
  btsv="$rd/touches/$B.tsv"
  python3 - "$btsv" "$COMMS_NOW_MS" << 'PY'
import sys
tsv, now = sys.argv[1], int(sys.argv[2])
with open(tsv, "w") as f:
    for i in range(4600):  # stale bulk: ~2h old, oldest file positions
        f.write("%d\tbackend/stale/old_%04d.ts\n" % (now - 7200000 - i, i))
    for i in range(300):   # recent: inside the 60-min window
        f.write("%d\tbackend/billing/fresh_%03d.ts\n" % (now - 300000 + i * 1000, i))
    # Stale TIMESTAMPS in the NEWEST file positions: the position-based hard
    # cap (tail -n 200) alone cannot remove these, so the "no stale entries"
    # assertion below genuinely tests the 60-min AGE filter (mutation-proof:
    # disabling the age prune leaves these in the survivors and fails the grep).
    for i in range(100):
        f.write("%d\tbackend/stale/old_tail_%03d.ts\n" % (now - 7200000 + i, i))
PY
  hook_touch "$B" "$REPO" "$REPO/backend/billing/one_more.ts"
  expect_ok "hook-touch on an oversized TSV"
  tlines=$(wc -l < "$btsv" | tr -d ' ')
  if [ "$tlines" -gt 200 ]; then
    fail "touches TSV has $tlines lines after hook-touch; write-time prune must cap it at 200"
  fi
  if [ "$tlines" -lt 1 ]; then
    fail "touches TSV is empty after hook-touch; prune must keep recent entries"
  fi
  if grep -q 'backend/stale/old_' "$btsv"; then
    fail "touches TSV still contains entries older than the 60-min matching window after prune"
  fi
  grep -q 'backend/billing/one_more.ts' "$btsv" || fail "the just-touched path must survive the prune"

  # ---- hook-stop under load ------------------------------------------------
  # Stop is a sync hook that fires on every stop. Against the same loaded rig
  # (fat feed, big TSVs) a quiet stop must still: check bob's steer inbox
  # (empty), dedup against his latest feed record, and append ONE
  # awaiting-input status — all under the 120ms hot-path budget. Bob's latest
  # feed record is the touch appended just above, so the status genuinely
  # lands in the loaded feed (positive control, not a dedup no-op).
  advance_ms 1000
  elapsed_ms 120 hook_stop "$B" "$REPO"
  expect_ok "hook-stop under load"
  assert_empty "${HOOK_OUT:-}" "quiet stop must be silent on stdout"
  assert_eq "$(awaiting_count "$B")" 1 "awaiting-input status lands in the loaded feed"
}
