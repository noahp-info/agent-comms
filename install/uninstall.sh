#!/usr/bin/env bash
#
# agent-comms uninstaller.
#
#   uninstall.sh [--dry-run] [--purge]
#
# Reverses install.sh against ${CLAUDE_DIR:-$HOME/.claude}:
#   * backs up settings.json (timestamped), then jq-deletes every hook entry
#     whose command contains "scripts/comms.sh", dropping matcher groups and
#     event arrays that become empty (and the hooks object itself if emptied)
#   * removes $CLAUDE_DIR/scripts/comms.sh, $CLAUDE_DIR/scripts/comms-viewer/,
#     and $CLAUDE_DIR/skills/comms/
#   * --purge additionally removes the state dir
#     (${COMMS_STATE_DIR:-$CLAUDE_DIR/.state/comms})
#
# --dry-run prints the exact settings.json diff and removal list, writes NOTHING.
# Idempotent: running it again is a no-op.
#
# Requires: bash 3.2+, jq. macOS/BSD userland compatible.

set -uo pipefail

CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
SETTINGS="$CLAUDE_DIR/settings.json"
STATE_DIR="${COMMS_STATE_DIR:-$CLAUDE_DIR/.state/comms}"

DRY_RUN=0
PURGE=0

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "uninstall.sh: error: $*" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --purge)   PURGE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg (usage: uninstall.sh [--dry-run] [--purge])" ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required but not found on PATH"

# --------------------------------------------------- compute settings change --
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-comms-uninstall.XXXXXX")" || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

SETTINGS_CHANGED=0
CURRENT="$WORK/settings.current.json"
CLEANED="$WORK/settings.cleaned.json"

if [ -e "$SETTINGS" ]; then
  jq empty "$SETTINGS" 2>/dev/null || die "$SETTINGS is not valid JSON — refusing to modify it (nothing was changed)"
  cp "$SETTINGS" "$CURRENT" || die "cannot read $SETTINGS"
  jq '
    if (has("hooks") and (.hooks | type == "object")) then
      .hooks |= with_entries(
        .value |= (
          map(
            if ((.hooks? | type) == "array") then
              .hooks |= map(select(((.command? // "") | contains("scripts/comms.sh")) | not))
            else . end
          )
          | map(select(
              if ((.hooks? | type) == "array") then (.hooks | length) > 0 else true end
            ))
        )
      )
      | .hooks |= with_entries(select((.value | length) > 0))
      | (if (.hooks | length) == 0 then del(.hooks) else . end)
    else . end
  ' "$CURRENT" > "$CLEANED" || die "jq cleanup failed"
  jq empty "$CLEANED" 2>/dev/null || die "internal: cleaned settings.json failed validation; aborting with no changes"
  jq -S . "$CURRENT" > "$WORK/a.json"
  jq -S . "$CLEANED" > "$WORK/b.json"
  cmp -s "$WORK/a.json" "$WORK/b.json" || SETTINGS_CHANGED=1
fi

# ------------------------------------------------------------- removal plan --
REMOVE_LIST=""
[ -e "$CLAUDE_DIR/scripts/comms.sh" ]    && REMOVE_LIST="$REMOVE_LIST  $CLAUDE_DIR/scripts/comms.sh
"
[ -d "$CLAUDE_DIR/scripts/comms-viewer" ] && REMOVE_LIST="$REMOVE_LIST  $CLAUDE_DIR/scripts/comms-viewer/
"
[ -d "$CLAUDE_DIR/skills/comms" ]        && REMOVE_LIST="$REMOVE_LIST  $CLAUDE_DIR/skills/comms/
"
if [ "$PURGE" -eq 1 ] && [ -d "$STATE_DIR" ]; then
  REMOVE_LIST="$REMOVE_LIST  $STATE_DIR/ (state, --purge)
"
fi

print_diff() {
  echo "--- settings.json changes ($SETTINGS) ---"
  if [ ! -e "$SETTINGS" ]; then
    echo "  (no settings.json — nothing to change)"
  elif [ "$SETTINGS_CHANGED" -eq 0 ]; then
    echo "  (none — no agent-comms hook entries found)"
  else
    diff -u --label "settings.json (current)" --label "settings.json (cleaned)" "$CURRENT" "$CLEANED" || true
  fi
  echo "--- end settings.json changes ---"
}

if [ "$DRY_RUN" -eq 1 ]; then
  echo "agent-comms uninstall — DRY RUN (nothing will be written)"
  echo
  echo "Files/directories that would be removed:"
  if [ -n "$REMOVE_LIST" ]; then printf '%s' "$REMOVE_LIST"; else echo "  (none found)"; fi
  echo
  print_diff
  exit 0
fi

# --------------------------------------------------------------- uninstall ---
if [ "$SETTINGS_CHANGED" -eq 1 ]; then
  NOW_MS="$(date +%s000)"
  BACKUP="$SETTINGS.bak-$NOW_MS"
  cp "$SETTINGS" "$BACKUP" || die "backup failed: $BACKUP"
  echo "Backed up settings.json -> $BACKUP"
  STAGE="$(mktemp "$CLAUDE_DIR/.settings.json.agent-comms.XXXXXX")" || die "mktemp failed in $CLAUDE_DIR"
  cp "$CLEANED" "$STAGE" || { rm -f "$STAGE"; die "staging failed"; }
  jq empty "$STAGE" 2>/dev/null || { rm -f "$STAGE"; die "internal: staged settings.json failed validation; aborting"; }
  mv "$STAGE" "$SETTINGS" || { rm -f "$STAGE"; die "mv into place failed"; }
  print_diff
else
  echo "settings.json: no agent-comms hook entries found — no changes made."
fi

rm -f  "$CLAUDE_DIR/scripts/comms.sh"
rm -rf "$CLAUDE_DIR/scripts/comms-viewer"
rm -rf "$CLAUDE_DIR/skills/comms"

if [ "$PURGE" -eq 1 ]; then
  case "$STATE_DIR" in
    ""|"/"|"$HOME") die "refusing to purge suspicious state dir: '$STATE_DIR'" ;;
    *) rm -rf "$STATE_DIR" ;;
  esac
fi

echo
if [ -n "$REMOVE_LIST" ]; then
  echo "Removed:"
  printf '%s' "$REMOVE_LIST"
else
  echo "No installed files found to remove."
fi
echo "agent-comms uninstalled."
exit 0
