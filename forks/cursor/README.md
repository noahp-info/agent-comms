# agent-comms — Cursor fork scaffold (UNTESTED SKELETON)

> **⚠️ UNTESTED / COMMUNITY STARTING POINT.** None of the files in this
> directory have been run against a live Cursor install. They are a **labeled
> skeleton** to accompany the design in
> [`docs/porting/cursor.md`](../../docs/porting/cursor.md). There are **no
> passing tests**, no verified behavior, and several deliberate `TODO` gaps.
> Do not present any of this as "working." Read the porting guide first.

This scaffold sketches the **adapter surface** a Cursor fork must supply. The
agent-agnostic **core** (JSONL bus, room model, overlap algorithm, the whole
`viewer/`, and most `comms.sh` verbs) is meant to be **reused unchanged** from
the parent repo — it is deliberately NOT copied here.

## What's here (all skeletons)

| Path | Purpose | State |
|---|---|---|
| `bin/cursor-adapter.sh` | Translation shim: Cursor hook JSON (stdin) → Claude-shaped envelope → reused `comms.sh hook-*`. Also maintains the hook-based session registry. | skeleton, untested |
| `install/hooks.json` | Cursor `.cursor/hooks.json` template wiring each lifecycle event to the adapter. | template, untested |
| `install/mcp.json` | `.cursor/mcp.json` snippet registering the comms MCP server. | template, untested |
| `rules/comms.mdc` | Always-Apply rule = the agent-facing guidance that `SKILL.md` provides for Claude. | draft |
| `mcp/comms-mcp.mjs` | Node stdio MCP server skeleton exposing comms verbs by shelling to the reused `comms.sh`. | skeleton, untested |
| `install/install.sh` | Sketch of a Cursor installer (targets `.cursor/*`). | skeleton, untested |

## The one hard limitation (read this)

Cursor has **no clean per-turn context-injection hook** equivalent to Claude
Code's `UserPromptSubmit` → `additionalContext`. The reactive detection side
(who touched what, who's deploying, transcripts) ports well; **pushing** that
info into the agent every turn does not. This fork degrades injection to:
`sessionStart` one-shot inject + `postToolUse` best-effort inject + `stop`
`followup_message` for operator steers + an MCP `comms_inbox` **pull** tool.
See `docs/porting/cursor.md` §3 for the full, cited analysis.

## Assumed layout when installed (not created by this scaffold)

```
<reused core, copied by the installer>
  comms.sh                      # parent repo bin/comms.sh, unchanged
  comms-viewer/                 # parent repo viewer/, unchanged
.cursor/
  hooks.json                    # from install/hooks.json
  hooks/cursor-adapter.sh       # from bin/cursor-adapter.sh
  mcp.json                      # merged from install/mcp.json
  rules/comms.mdc               # from rules/comms.mdc
```

## Next steps to make this real (none done here)

1. Confirm every Cursor hook field name / injection behavior against your
   installed Cursor version (they are version-dependent).
2. Implement the payload translation in `cursor-adapter.sh` for each event.
3. Adapt the engine's liveness test from `kill -0` to the registry TTL check.
4. Build a Cursor test harness (the parent `test/harness.sh` fakes Claude
   registry files + hook envelopes; a Cursor harness must fake Cursor's).
5. Swap the v4 transcript reader from JSONL to Cursor's plain-text format.
