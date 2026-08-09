#!/usr/bin/env bash
#
# aider-lint-hook.sh — OPTIONAL alternative "after-edit" signal for the Aider fork.
#
#   ⚠️ UNTESTED SKELETON. Has NOT been run against a real Aider install.
#      See ../../docs/porting/aider.md §3.2 for the trade-offs.
#
# Aider runs `--lint-cmd` after each edit (auto-lint defaults to True). By setting
# lint-cmd to THIS wrapper you get an after-edit signal that fires closer to the
# edit than commit-polling. Point REAL_LINT at your actual linter; this runs it
# (pass-through) AND side-effects a comms touch/announce for the changed files.
#
#   .aider.conf.yml:
#     lint-cmd:
#       - "python: /path/to/aider-lint-hook.sh flake8 --max-line-length=100"
#
# CAVEATS (why this is an option, not the recommendation):
#   - Aider passes the changed file paths to the lint-cmd; parsing them is
#     version-dependent — VERIFY how your Aider version invokes lint-cmd.
#   - Its STDOUT is fed back to the LLM (that's the point of lint-cmd), so this
#     wrapper must stay quiet except for genuine lint output.
#   - Only covers files Aider itself edited (not /run or manual edits).
#   - Requires knowing "my session id": aider-comms exports CLAUDE_SESSION_ID,
#     which comms.sh honors as "my sid".
#
set -uo pipefail

COMMS_SH="${COMMS_SH:-$HOME/.claude/scripts/comms.sh}"

# Aider appends the target file(s) as trailing args to the lint command. Split
# our own args from the files Aider tacked on is version-specific — here we
# treat EVERY existing-file argument as a changed file and pass the rest through
# to the real linter. Adjust to your Aider version.
REAL_LINT_ARGS=()
FILES=()
for a in "$@"; do
  if [ -f "$a" ]; then FILES+=("$a"); else REAL_LINT_ARGS+=("$a"); fi
done

# Side effect: announce the touched files to the room (best-effort, never fail).
if [ "${#FILES[@]}" -gt 0 ] && [ -f "$COMMS_SH" ]; then
  # Comma-join for `say --files`.
  joined="$(printf '%s,' "${FILES[@]}")"; joined="${joined%,}"
  bash "$COMMS_SH" say "aider edited: $joined" --files "$joined" >/dev/null 2>&1 || true
fi

# Pass-through: run the real linter so Aider's lint loop behaves normally.
if [ "${#REAL_LINT_ARGS[@]}" -gt 0 ]; then
  exec "${REAL_LINT_ARGS[@]}" "${FILES[@]}"
fi
exit 0
