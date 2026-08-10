#!/usr/bin/env bash
#
# agent-comms installer.
#
#   install.sh [--dry-run]
#
# Installs into ${CLAUDE_DIR:-$HOME/.claude}:
#   bin/comms.sh      -> $CLAUDE_DIR/scripts/comms.sh
#   viewer/           -> $CLAUDE_DIR/scripts/comms-viewer/
#   skill/SKILL.md    -> $CLAUDE_DIR/skills/comms/SKILL.md
# and merges install/hooks.json into $CLAUDE_DIR/settings.json (timestamped
# backup, jq-validated atomic replace). Idempotent: an event that already has a
# hook whose command contains "scripts/comms.sh" is left untouched.
#
# --dry-run prints the exact settings.json unified diff and the file copy list,
# and writes NOTHING.
#
# Requires: bash 3.2+, jq. macOS/BSD userland compatible.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
HOOKS_JSON="$SCRIPT_DIR/hooks.json"
SETTINGS="$CLAUDE_DIR/settings.json"

DRY_RUN=0

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "install.sh: error: $*" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg (usage: install.sh [--dry-run])" ;;
  esac
done

# ---------------------------------------------------------------- preflight --
command -v jq >/dev/null 2>&1 || die "preflight: jq is required but not found on PATH"

[ -f "$HOOKS_JSON" ] || die "preflight: $HOOKS_JSON not found. This file ships with agent-comms and defines the hook blocks to merge into settings.json; run install.sh from a complete checkout."
jq empty "$HOOKS_JSON" 2>/dev/null || die "preflight: $HOOKS_JSON is not valid JSON"

[ -f "$SRC_ROOT/bin/comms.sh" ]    || die "preflight: $SRC_ROOT/bin/comms.sh not found (incomplete checkout)"
[ -d "$SRC_ROOT/viewer" ]          || die "preflight: $SRC_ROOT/viewer/ not found (incomplete checkout)"
[ -f "$SRC_ROOT/viewer/serve.sh" ] || die "preflight: $SRC_ROOT/viewer/serve.sh not found (incomplete checkout)"
[ -f "$SRC_ROOT/skill/SKILL.md" ]  || die "preflight: $SRC_ROOT/skill/SKILL.md not found (incomplete checkout)"

if [ -e "$SETTINGS" ]; then
  jq empty "$SETTINGS" 2>/dev/null || die "preflight: $SETTINGS exists but is not valid JSON — fix or move it aside first (nothing was changed)"
fi

# hooks.json may be either the full {"hooks": {...}} shape or the bare
# per-event object; normalize to the per-event object.
HOOKS_OBJ="$(jq 'if (type == "object" and has("hooks")) then .hooks else . end' "$HOOKS_JSON")" \
  || die "preflight: failed to read hook blocks from $HOOKS_JSON"
echo "$HOOKS_OBJ" | jq -e 'type == "object" and (to_entries | all(.value | type == "array"))' >/dev/null \
  || die "preflight: $HOOKS_JSON does not contain per-event arrays of matcher groups"

# ------------------------------------------------------------ compute merge --
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-comms-install.XXXXXX")" || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

CURRENT="$WORK/settings.current.json"
if [ -e "$SETTINGS" ]; then
  cp "$SETTINGS" "$CURRENT" || die "cannot read $SETTINGS"
else
  printf '{}\n' > "$CURRENT"
fi

MERGED="$WORK/settings.merged.json"
# Per-COMMAND idempotency. A per-event check would skip an entire event once ANY
# agent-comms hook existed there, so a later version's new hook would never
# install. A per-GROUP check has the opposite bug, and it shipped: a group
# holding one new command alongside one already-installed command was appended
# whole, re-registering the existing command so it ran TWICE on every matching
# tool call. Filter incoming groups down to the commands genuinely absent, then
# drop any group left empty.
jq --argjson h "$HOOKS_OBJ" '
  reduce ($h | keys_unsorted[]) as $ev (.;
    ( [ (.hooks[$ev]? // [])[] | (.hooks? // [])[] | .command? // empty ] ) as $have
    | ( $h[$ev]
        | map( .hooks = ( (.hooks? // [])
                          | map( select( ((.command? // "") as $c | $have | index($c)) | not ) ) ) )
        | map( select( ((.hooks? // []) | length) > 0 ) ) ) as $new
    | .hooks = ((.hooks // {}) + { ($ev): ((.hooks[$ev]? // []) + $new) }))
' "$CURRENT" > "$MERGED" || die "jq merge failed"
jq empty "$MERGED" 2>/dev/null || die "internal: merged settings.json failed validation; aborting with no changes"

SETTINGS_CHANGED=1
if [ -e "$SETTINGS" ] && jq -S . "$CURRENT" > "$WORK/a.json" && jq -S . "$MERGED" > "$WORK/b.json" \
   && cmp -s "$WORK/a.json" "$WORK/b.json"; then
  SETTINGS_CHANGED=0
fi

# --------------------------------------------------------------- copy plan ---
COPY_PLAN="  $SRC_ROOT/bin/comms.sh -> $CLAUDE_DIR/scripts/comms.sh
  $SRC_ROOT/viewer/ -> $CLAUDE_DIR/scripts/comms-viewer/
  $SRC_ROOT/skill/SKILL.md -> $CLAUDE_DIR/skills/comms/SKILL.md"

print_diff() {
  echo "--- settings.json changes ($SETTINGS) ---"
  if [ "$SETTINGS_CHANGED" -eq 0 ]; then
    echo "  (none — agent-comms hooks already present)"
  else
    # diff exits 1 when files differ; that is expected, not an error.
    diff -u --label "settings.json (current)" --label "settings.json (merged)" "$CURRENT" "$MERGED" || true
  fi
  echo "--- end settings.json changes ---"
}

if [ "$DRY_RUN" -eq 1 ]; then
  echo "agent-comms install — DRY RUN (nothing will be written)"
  echo
  echo "Files that would be copied:"
  echo "$COPY_PLAN"
  echo
  print_diff
  exit 0
fi

# ----------------------------------------------------------------- install ---
mkdir -p "$CLAUDE_DIR/scripts" "$CLAUDE_DIR/scripts/comms-viewer" "$CLAUDE_DIR/skills/comms" \
  || die "cannot create directories under $CLAUDE_DIR"

cp "$SRC_ROOT/bin/comms.sh" "$CLAUDE_DIR/scripts/comms.sh"           || die "copy failed: bin/comms.sh"
cp -R "$SRC_ROOT/viewer/." "$CLAUDE_DIR/scripts/comms-viewer/"       || die "copy failed: viewer/"
cp "$SRC_ROOT/skill/SKILL.md" "$CLAUDE_DIR/skills/comms/SKILL.md"    || die "copy failed: skill/SKILL.md"
chmod +x "$CLAUDE_DIR/scripts/comms.sh" "$CLAUDE_DIR/scripts/comms-viewer/serve.sh" 2>/dev/null

echo "Copied:"
echo "$COPY_PLAN"
echo

if [ "$SETTINGS_CHANGED" -eq 0 ]; then
  echo "settings.json: agent-comms hooks already present — no changes made."
else
  NOW_MS="$(date +%s000)"
  if [ -e "$SETTINGS" ]; then
    BACKUP="$SETTINGS.bak-$NOW_MS"
    cp "$SETTINGS" "$BACKUP" || die "backup failed: $BACKUP"
    echo "Backed up settings.json -> $BACKUP"
  fi
  # Stage next to the target so mv is atomic on the same filesystem.
  STAGE="$(mktemp "$CLAUDE_DIR/.settings.json.agent-comms.XXXXXX")" || die "mktemp failed in $CLAUDE_DIR"
  cp "$MERGED" "$STAGE" || { rm -f "$STAGE"; die "staging failed"; }
  jq empty "$STAGE" 2>/dev/null || { rm -f "$STAGE"; die "internal: staged settings.json failed validation; aborting"; }
  mv "$STAGE" "$SETTINGS" || { rm -f "$STAGE"; die "mv into place failed"; }
  print_diff
fi

echo
echo "agent-comms installed. Restart Claude Code sessions to pick up the hooks."
echo "Try: ~/.claude/scripts/comms.sh doctor"
exit 0
