#!/usr/bin/env bash
#
# cursor-adapter.sh — UNTESTED SKELETON.
#
# Translation shim between Cursor's hook system and the REUSED agent-comms
# engine (bin/comms.sh from the parent repo). Cursor sends hook JSON on stdin
# with DIFFERENT field names and a different config schema than Claude Code;
# this shim rewrites the payload into the Claude-shaped envelope the engine's
# hook-* subcommands expect, then pipes it in. It also maintains the hook-based
# session registry that substitutes for ~/.claude/sessions/<pid>.json.
#
# Usage (from .cursor/hooks.json):  cursor-adapter.sh <cursor-event-name>
#
# Contract to preserve from the parent (SPEC.md):
#   - exit 0 on EVERY path (a hook must never break a session).
#   - no stdout except a valid hook JSON response when we intend one.
#   - jq required; if missing, exit 0 silently.
#
# STATUS: NOT IMPLEMENTED / NOT TESTED. Every branch below is a TODO stub that
# documents the intended mapping. Do not treat this as functional.

set -uo pipefail

# --- config (align with parent SPEC "Environment overrides") ------------------
COMMS_SH="${COMMS_SH:-$HOME/.cursor/scripts/comms.sh}"          # reused engine
# Point the engine's roster at a Cursor-specific registry we maintain ourselves,
# since Cursor exposes no pid registry. See docs/porting/cursor.md §1.
export COMMS_SESSIONS_DIR="${COMMS_SESSIONS_DIR:-$HOME/.cursor/.state/comms-sessions}"

command -v jq >/dev/null 2>&1 || exit 0   # SPEC: jq missing -> hook paths exit 0

EVENT="${1:-}"
PAYLOAD="$(cat 2>/dev/null || true)"      # Cursor hook JSON on stdin
[ -n "$PAYLOAD" ] || exit 0

# Cursor base fields (see https://cursor.com/docs/hooks.md):
#   conversation_id, generation_id, hook_event_name, workspace_roots[],
#   transcript_path, user_email, cursor_version ...
SID="$(printf '%s' "$PAYLOAD"   | jq -r '.conversation_id // .session_id // empty' 2>/dev/null)"
CWD="$(printf '%s' "$PAYLOAD"   | jq -r '(.workspace_roots[0]) // .cwd // env.CURSOR_PROJECT_DIR // empty' 2>/dev/null)"
TSCRIPT="$(printf '%s' "$PAYLOAD" | jq -r '.transcript_path // env.CURSOR_TRANSCRIPT_PATH // empty' 2>/dev/null)"
[ -n "$SID" ] || SID="cursor:unknown"
[ -n "$CWD" ] || CWD="$PWD"

# Build a Claude-shaped envelope the engine understands, then feed a subcommand.
# NOTE: the exact target field paths the engine reads are in SPEC.md
# "Hook subcommands" (.session_id, .cwd, .tool_input.file_path, .tool_input.command).
run_engine() {  # $1 = engine subcommand ; stdin = Claude-shaped JSON
  [ -x "$COMMS_SH" ] || return 0
  "$COMMS_SH" "$1" 2>/dev/null || true
}

# Maintain the hook-based registry (substitute for ~/.claude/sessions/<pid>.json).
# LIVE = file present AND updatedAt within TTL (the engine's liveness test must be
# adapted from kill -0 to this TTL check — see docs/porting/cursor.md §1).
registry_write() {  # $1 = status busy|idle
  mkdir -p "$COMMS_SESSIONS_DIR" 2>/dev/null || return 0
  local now; now="$(date +%s000)"
  local f="$COMMS_SESSIONS_DIR/$SID.json"
  # TODO: use mktemp+mv for atomicity, carry a display name, record transcript_path.
  printf '{"sessionId":%s,"cwd":%s,"status":%s,"updatedAt":%s,"transcriptPath":%s}\n' \
    "$(jq -Rn --arg v "$SID" '$v')" \
    "$(jq -Rn --arg v "$CWD" '$v')" \
    "$(jq -Rn --arg v "$1" '$v')" \
    "$now" \
    "$(jq -Rn --arg v "$TSCRIPT" '$v')" \
    > "$f" 2>/dev/null || true
}
registry_remove() { rm -f "$COMMS_SESSIONS_DIR/$SID.json" 2>/dev/null || true; }

case "$EVENT" in
  sessionStart)
    # Claude: SessionStart -> hook-join (append join, emit unread summary).
    # Cursor CAN inject here via {"additional_context": "..."} (one-shot per
    # composer). TODO: capture hook-join's summary output and emit it as
    # additional_context. This is the reliable (one-shot) injection point (§3).
    registry_write busy
    # printf '{"session_id":"%s","cwd":"%s"}' ... | run_engine hook-join
    # TODO: translate hook-join's additionalContext -> {"additional_context": "..."}
    exit 0
    ;;

  sessionEnd)
    # Claude: SessionEnd -> hook-leave (append leave, gc).
    registry_remove
    # ... | run_engine hook-leave
    exit 0
    ;;

  beforeSubmitPrompt)
    # Claude: UserPromptSubmit -> hook-inject (per-turn push of relevant traffic
    # + steer consume). CURSOR CAN'T CLEANLY INJECT HERE (see §3): official docs
    # give it continue/user_message (block path) only; a beta report says its
    # output json is ignored. So here we ONLY: refresh heartbeat, and consume
    # pending steers to redeliver at 'stop' via followup_message. Real per-turn
    # push is attempted in postToolUse instead. Do NOT block the prompt.
    registry_write busy
    exit 0
    ;;

  preToolUse)
    # Claude: PreToolUse Edit|Write -> hook-warn (overlap warning, warn-only).
    # tool_input.file_path lives at Cursor's .tool_input; matcher already limits
    # to write tools. MUST return allow (agent-comms never blocks). Surfacing the
    # warning to the agent is limited (§3) -> record to feed/viewer; optionally
    # stash for the next postToolUse additional_context.
    registry_write busy
    # printf '{"session_id":..,"cwd":..,"tool_input":{"file_path":..}}' | run_engine hook-warn
    # TODO: DO NOT forward any deny; drop the engine's additionalContext or route
    #       it to a pending-inject file consumed by postToolUse.
    exit 0
    ;;

  afterFileEdit)
    # Claude: PostToolUse Edit|Write -> hook-touch. Cursor sends top-level
    # file_path + edits[]. Map file_path -> .tool_input.file_path.
    registry_write busy
    # FP="$(printf '%s' "$PAYLOAD" | jq -r '.file_path // empty')"
    # printf '{"session_id":..,"cwd":..,"tool_input":{"file_path":"'"$FP"'"}}' | run_engine hook-touch
    exit 0
    ;;

  postToolUse)
    # Best-effort per-turn-ish INJECTION point (§3): after a tool runs, Cursor
    # accepts {"additional_context":"..."}. TODO: run the engine's inject logic
    # (deduped via the existing cursor offset so a message isn't re-injected) and
    # emit relevant new traffic + any stashed overlap warning as additional_context.
    registry_write busy
    exit 0
    ;;

  beforeShellExecution)
    # Claude: PreToolUse Bash -> hook-bash-pre (v3 deploy detect + concurrent
    # -deploy warn, advisory/never deny). Cursor sends top-level .command + .cwd.
    # printf '{"session_id":..,"cwd":..,"tool_input":{"command":..}}' | run_engine hook-bash-pre
    exit 0
    ;;

  afterShellExecution)
    # Claude: PostToolUse Bash -> hook-bash-post (v3 deploy end-bracket).
    # printf '{"session_id":..,"cwd":..,"tool_input":{"command":..}}' | run_engine hook-bash-post
    exit 0
    ;;

  stop)
    # Claude: Stop -> hook-stop (deliver queued operator steers; else post
    # awaiting-input status). Cursor 'stop' can auto-submit {"followup_message":
    # "..."} (respects loop_limit) -> deliver pending steers this way. Beware the
    # loop guard (Claude uses .stop_hook_active; Cursor uses loop_limit).
    registry_write idle
    # TODO: consume steer inbox; if any -> emit {"followup_message": "<operator banner>"}
    #       else run hook-stop's awaiting-input status path.
    exit 0
    ;;

  *)
    exit 0
    ;;
esac
