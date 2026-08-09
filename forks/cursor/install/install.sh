#!/usr/bin/env bash
#
# install.sh (Cursor fork) — UNTESTED SKELETON.
#
# Sketches the Cursor installer. Mirrors the parent install/install.sh design
# (preflight -> timestamped backup -> jq-merge with per-entry idempotency ->
# staged atomic mv -> --dry-run diff) but targets Cursor's files/schema instead
# of ~/.claude/settings.json:
#
#   reused core:
#     <parent>/bin/comms.sh      -> $CURSOR_SCRIPTS/comms.sh          (unchanged)
#     <parent>/viewer/           -> $CURSOR_SCRIPTS/comms-viewer/     (unchanged)
#   adapter surface (this fork):
#     bin/cursor-adapter.sh      -> $CURSOR_DIR/hooks/cursor-adapter.sh
#     mcp/comms-mcp.mjs          -> $CURSOR_SCRIPTS/comms-mcp/comms-mcp.mjs
#     rules/comms.mdc            -> $CURSOR_DIR/rules/comms.mdc
#   merges (jq, idempotent):
#     install/hooks.json         -> $CURSOR_DIR/hooks.json
#     install/mcp.json           -> $CURSOR_DIR/mcp.json
#
# $CURSOR_DIR is either the project '.cursor/' (git-shareable, required for cloud
# agents) or the global '~/.cursor/' (covers every repo) — the installer should
# let the user pick (--global / --project). Commands in hooks.json resolve
# relative to $CURSOR_DIR; CURSOR_PROJECT_DIR is always set at hook time.
#
# STATUS: NOT IMPLEMENTED / NOT TESTED. The steps below are stubs describing the
# intended install; nothing is copied or merged yet.

set -uo pipefail
echo "agent-comms (Cursor fork) installer — UNTESTED SKELETON, does nothing yet." >&2

# --- preflight (TODO) ---------------------------------------------------------
#   command -v jq   || die "jq required"
#   command -v node || warn "node required for the MCP server"
#   validate parent checkout has bin/comms.sh + viewer/
#   choose CURSOR_DIR: --project => "$PWD/.cursor", --global => "$HOME/.cursor"

# --- copy reused core + adapter files (TODO) ----------------------------------
#   cp parent bin/comms.sh, viewer/  -> $CURSOR_SCRIPTS (UNCHANGED)
#   cp bin/cursor-adapter.sh -> $CURSOR_DIR/hooks/  ; chmod +x
#   cp mcp/comms-mcp.mjs     -> $CURSOR_SCRIPTS/comms-mcp/
#   cp rules/comms.mdc       -> $CURSOR_DIR/rules/

# --- merge hooks.json (TODO: Cursor schema, NOT Claude settings.json) ---------
#   target $CURSOR_DIR/hooks.json shape: {"version":1,"hooks":{"<event>":[{command,...}]}}
#   idempotency: skip any incoming entry whose "command" already references
#   cursor-adapter.sh in that event. Back up + jq-validate + atomic mv, like the
#   parent installer. Support --dry-run (print unified diff, write nothing).

# --- merge mcp.json (TODO) ----------------------------------------------------
#   target $CURSOR_DIR/mcp.json: add/keep mcpServers["agent-comms"]; rewrite the
#   comms-mcp.mjs path to the installed absolute path; don't clobber other servers.

echo "TODO: implement. See docs/porting/cursor.md §6 for the full plan." >&2
exit 0
