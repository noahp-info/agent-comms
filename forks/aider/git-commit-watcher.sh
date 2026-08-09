#!/usr/bin/env bash
#
# git-commit-watcher.sh — bridge Aider's commit-per-edit stream into the
# agent-comms "after-file-edit" touch signal.
#
#   ⚠️ UNTESTED SKELETON. Has NOT been run against a real Aider install.
#      See ../../docs/porting/aider.md §3.2 for why this exists and its limits.
#
#   Usage (invoked by aider-comms):
#     git-commit-watcher.sh <session_id> <repo_root> <cwd>
#
# HOW IT WORKS:
#   Aider auto-commits after each successful edit, appending "(aider)" to the
#   author/committer name (aider --attribute-author / --attribute-committer,
#   both default True). We poll `git log`, and for each NEW commit whose author
#   name ends in "(aider)", read its changed files and synthesize the SAME hook
#   payload Claude Code's PostToolUse would send, piping it into the unmodified
#   `comms.sh hook-touch` — one payload per changed file.
#
# HONEST LIMITS:
#   - POST-COMMIT, not post-write: fires slightly after the edit is on disk and
#     committed (not the sub-second post-write of Claude Code). Overlap becomes
#     post-hoc, never a pre-edit warning.
#   - Misses edits that are NOT auto-committed (--no-auto-commits, /run-driven or
#     manual edits, dirty-commit-disabled repos).
#   - Attribution detection is heuristic: if the user disabled attribution
#     (--no-attribute-author) EVERY commit is treated as an edit (over-reports).
#     Tune ATTR_MATCH below for your config.
#
set -uo pipefail

SID="${1:?session_id required}"
REPO_ROOT="${2:?repo_root required}"
CWD="${3:-$REPO_ROOT}"
COMMS_SH="${COMMS_SH:-$HOME/.claude/scripts/comms.sh}"
POLL_SECS="${AIDER_COMMS_POLL_SECS:-3}"
# Author-name marker Aider appends. If you run with --no-attribute-author, set
# AIDER_COMMS_ATTR_MATCH='' to treat all commits as edits (noisier).
ATTR_MATCH="${AIDER_COMMS_ATTR_MATCH:-(aider)}"

command -v git >/dev/null 2>&1 || exit 0
[ -d "$REPO_ROOT/.git" ] || GIT_OPTIONAL_LOCKS=0 git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1 || exit 0

git_c() { GIT_OPTIONAL_LOCKS=0 git -C "$REPO_ROOT" "$@" 2>/dev/null; }

# Baseline: don't replay history — start from the current HEAD.
LAST="$(git_c rev-parse HEAD || echo '')"

# Emit one hook-touch per changed file, synthesizing the Claude Code payload
# shape that comms.sh hook-touch parses: .session_id, .cwd, .tool_input.file_path
emit_touch() { # $1 abs-or-repo-rel file path
  local fp="$1"
  # comms.sh resolves repo-relative itself from .cwd; pass an absolute path.
  case "$fp" in /*) : ;; *) fp="$REPO_ROOT/$fp" ;; esac
  printf '{"session_id":"%s","cwd":"%s","tool_input":{"file_path":"%s"},"hook_event_name":"PostToolUse","tool_name":"Edit"}\n' \
    "$SID" "$CWD" "$fp" \
    | CLAUDE_SESSION_ID="$SID" bash "$COMMS_SH" hook-touch >/dev/null 2>&1 || true
}

while :; do
  # Watcher self-terminates if its parent (aider-comms/aider) is gone.
  if [ -n "${PPID:-}" ] && ! kill -0 "$PPID" 2>/dev/null; then
    exit 0
  fi

  HEAD_NOW="$(git_c rev-parse HEAD || echo "$LAST")"
  if [ -n "$HEAD_NOW" ] && [ "$HEAD_NOW" != "$LAST" ]; then
    # New commits since LAST (oldest-first). Range LAST..HEAD_NOW.
    RANGE="$LAST..$HEAD_NOW"
    [ -n "$LAST" ] || RANGE="$HEAD_NOW"
    for c in $(git_c rev-list --reverse "$RANGE"); do
      AUTHOR="$(git_c show -s --format='%an' "$c")"
      if [ -n "$ATTR_MATCH" ]; then
        case "$AUTHOR" in
          *"$ATTR_MATCH"*) : ;;   # aider-authored -> treat as an edit
          *) continue ;;           # human/other commit -> ignore
        esac
      fi
      # Changed files for this commit (name-only, no rename churn).
      while IFS= read -r f; do
        [ -n "$f" ] && emit_touch "$f"
      done <<EOF
$(git_c show --name-only --pretty=format: "$c" | sed '/^$/d')
EOF
    done
    LAST="$HEAD_NOW"
  fi

  sleep "$POLL_SECS"
done
