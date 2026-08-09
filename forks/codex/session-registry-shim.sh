#!/usr/bin/env bash
#
# session-registry-shim.sh — UNTESTED Codex CLI adapter (agent-comms fork)
# =============================================================================
# Adapter point #1: Codex CLI has NO live-session / PID registry equivalent to
# Claude Code's ~/.claude/sessions/<pid>.json. The agent-comms core enumerates
# live sessions by scanning $COMMS_SESSIONS_DIR for *.json files shaped:
#
#     {"pid":N,"sessionId":"…","cwd":"…","name":"…","status":"busy|idle","updatedAt":N}
#
# and treats a session as LIVE iff the file parses, its cwd maps to the room,
# AND `kill -0 <pid>` succeeds (bin/comms.sh live_roster). This shim SYNTHESIZES
# that registry from Codex lifecycle hooks so the core needs no changes.
#
# Wire it (see forks/codex/hooks.json):
#     SessionStart     -> shim start   (create/refresh, status busy)
#     UserPromptSubmit -> shim busy    (bump status busy + updatedAt)
#     Stop             -> shim idle    (status idle + updatedAt)
#     SessionEnd       -> shim end     (delete the file)
#
# !!! NOTHING BELOW HAS BEEN RUN AGAINST CODEX. Every `# VERIFY` is a real
# !!! unknown. Read docs/porting/codex.md §1, §3(#1), §9 before trusting this.
# =============================================================================
#
# Style follows the core: bash 3.2 safe, `set -uo pipefail`, ALWAYS exit 0 (a
# hook must never break a session), jq required (absent -> silent no-op), writes
# only under $COMMS_SESSIONS_DIR.

set -uo pipefail

# The core reads this dir (default ~/.claude/sessions). Point it somewhere
# Codex-owned so we never collide with a real Claude registry.
#   export COMMS_SESSIONS_DIR="$HOME/.codex/.state/sessions"   # recommended
SESSIONS_DIR="${COMMS_SESSIONS_DIR:-$HOME/.claude/sessions}"

# COMMS_DISABLED short-circuits the whole system (parity with the core).
[ -n "${COMMS_DISABLED:-}" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

action="${1:-}"
[ -n "$action" ] || exit 0

# ---- read the hook payload from stdin -------------------------------------
# Documented common fields: session_id, transcript_path, cwd, hook_event_name,
# model, permission_mode (learn.chatgpt.com/docs/hooks). NOTE: no pid field.
payload="$(cat 2>/dev/null || true)"

json_get() { # $1 = jq path ; echoes value or empty
  [ -n "$payload" ] || { echo ""; return; }
  printf '%s' "$payload" | jq -r "$1 // empty" 2>/dev/null || echo ""
}

sid="$(json_get '.session_id')"
cwd="$(json_get '.cwd')"
[ -n "$cwd" ] && cwd="${cwd}" || cwd="$PWD"
transcript_path="$(json_get '.transcript_path')"   # used by the v4 mirror (#4)

# Fall back to a synthetic id if Codex ever omits session_id.
[ -n "$sid" ] || sid="codex-$$-$(date +%s)"

# ---- resolve the Codex process PID ----------------------------------------
# VERIFY (docs/porting/codex.md §9.3): the hook payload carries NO pid, so we
# assume the hook's PARENT process is the Codex process. If Codex runs hooks via
# an intervening `SHELL -lc` wrapper, $PPID may be the shell, not Codex — in
# which case pid-keyed files + `kill -0` liveness will be WRONG, and you should
# switch the core to session-id-keyed files + an updatedAt-freshness liveness
# check (a small, isolated change to live_roster, gated behind an env flag).
pid="$PPID"
case "$pid" in ''|0|*[!0-9]*) pid="$$" ;; esac

# Display name: reuse the core's names file if present, else a short sid label.
NAMES_FILE="${COMMS_NAMES_FILE:-$HOME/.claude/.state/session-names.jsonl}"
name=""
if [ -f "$NAMES_FILE" ]; then
  name="$(SID="$sid" jq -rR 'fromjson? // empty | select(.session_id==env.SID) | .name' "$NAMES_FILE" 2>/dev/null | tail -n1)"
fi
[ -n "$name" ] || name="sid:${sid:0:8}"

now_ms="${COMMS_NOW_MS:-$(date +%s000)}"
reg_file="$SESSIONS_DIR/$pid.json"

write_registry() { # $1 = status
  mkdir -p "$SESSIONS_DIR" 2>/dev/null || return 0
  tmp="$(mktemp "$SESSIONS_DIR/.reg.XXXXXX" 2>/dev/null)" || return 0
  # Extra fields (transcript_path) are harmless to the core's reader and let the
  # viewer resolve the Codex rollout path without path-guessing (#4).
  jq -n \
    --argjson pid "$pid" \
    --arg sid "$sid" \
    --arg cwd "$cwd" \
    --arg name "$name" \
    --arg status "$1" \
    --argjson updatedAt "$now_ms" \
    --arg tpath "$transcript_path" \
    '{pid:$pid, sessionId:$sid, cwd:$cwd, name:$name, status:$status, updatedAt:$updatedAt, transcriptPath:$tpath}' \
    > "$tmp" 2>/dev/null && mv -f "$tmp" "$reg_file" 2>/dev/null
  rm -f "$tmp" 2>/dev/null
}

case "$action" in
  start|busy) write_registry "busy" ;;
  idle)       write_registry "idle" ;;
  end)        rm -f "$reg_file" 2>/dev/null ;;
  *)          : ;;  # unknown action -> no-op
esac

exit 0
