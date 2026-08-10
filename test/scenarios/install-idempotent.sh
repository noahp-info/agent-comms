# install-idempotent — installing twice must never register a hook command twice.
#
# Regression guard for a bug that shipped and immediately bit. The merge was
# per-matcher-GROUP: it appended an incoming group whole if ANY command in it was
# new. When a release added hook-approve to the same Bash group that already held
# hook-bash-pre, the whole group was appended — re-registering hook-bash-pre so it
# ran TWICE on every Bash tool call. Silent, and it survives every future install.
#
# The merge is now per-COMMAND. This scenario installs into a throwaway
# CLAUDE_DIR twice and asserts no command appears more than once in any event,
# and that a pre-existing agent-comms hook does not block a NEW one from landing
# (the failure mode the per-group logic was originally written to avoid).
. "$HARNESS_DIR/lib/v2.sh"

scenario_run() {
  local cd_dir="$SCEN_ROOT/claude-home" inst="$ROOT_DIR/install/install.sh"
  [ -f "$inst" ] || fail "install/install.sh is missing"
  mkdir -p "$cd_dir"

  # Start from settings that ALREADY carry one agent-comms hook, which is the
  # exact state that triggered the bug.
  jq -n '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[
          {type:"command",command:"$HOME/.claude/scripts/comms.sh hook-bash-pre",timeout:5}]}]}}' \
    > "$cd_dir/settings.json"

  CLAUDE_DIR="$cd_dir" /bin/bash "$inst" > "$SCEN_ROOT/install1.log" 2>&1 \
    || fail "first install failed: $(tail -3 "$SCEN_ROOT/install1.log" | tr '\n' ' ')"
  CLAUDE_DIR="$cd_dir" /bin/bash "$inst" > "$SCEN_ROOT/install2.log" 2>&1 \
    || fail "second install failed: $(tail -3 "$SCEN_ROOT/install2.log" | tr '\n' ' ')"

  jq empty "$cd_dir/settings.json" 2>/dev/null || fail "settings.json is not valid JSON after installing"

  # no command may appear twice within one event
  dupes=$(jq -r '.hooks | to_entries[]
    | .key as $ev
    | [ .value[] | (.hooks // [])[] | .command ]
    | group_by(.) | map(select(length > 1) | .[0]) | .[]
    | "\($ev): \(.)"' "$cd_dir/settings.json" 2>/dev/null)
  if [ -n "$dupes" ]; then
    fail "a hook command is registered more than once: $dupes"
  fi

  # and the new hook actually landed alongside the pre-existing one
  n=$(jq -r '[ .hooks.PreToolUse[] | (.hooks // [])[] | .command
               | select(test("hook-approve")) ] | length' "$cd_dir/settings.json")
  assert_eq "$n" "1" "a NEW hook installs exactly once next to an existing agent-comms hook"
  n=$(jq -r '[ .hooks.PreToolUse[] | (.hooks // [])[] | .command
               | select(test("hook-bash-pre")) ] | length' "$cd_dir/settings.json")
  assert_eq "$n" "1" "the pre-existing hook is left alone, not re-registered"
}
