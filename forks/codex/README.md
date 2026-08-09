# forks/codex — Codex CLI adapter scaffold (UNTESTED)

> ## ⚠️ UNTESTED STARTING POINT — DO NOT ASSUME ANY OF THIS RUNS
>
> These files are a **skeleton**, hand-written from Codex CLI documentation and
> reverse-engineering write-ups. **None of it has been executed against a real
> Codex CLI install.** Tool names, hook payload fields, and file formats are
> unverified and marked `# VERIFY` inline. Treat this as a map, not a product.
> There are **no tests and no test claims** here on purpose.
>
> Read [`../../docs/porting/codex.md`](../../docs/porting/codex.md) first — it is
> the actual guide, with every claim cited. This directory only holds the stubs
> that guide refers to.

## The one-paragraph orientation

The agent-agnostic **core** of agent-comms (`bin/comms.sh`, `viewer/`,
`skill/SKILL.md`) is reused **unchanged**. A Codex fork is a thin **adapter** that
(1) synthesizes the live-session registry the core reads, since Codex has none;
(2) re-wires the hook config to Codex's hook system and tool names; (3) swaps the
v4 transcript reader for Codex's rollout format; (4) repackages `/comms` and the
installer under `~/.codex/`. Codex's hooks are Claude-Code-shaped and support
`hookSpecificOutput.additionalContext`, so this is a **hooks-first** port, not an
MCP rebuild. See the porting guide for why.

## What's in here (all stubs)

| File | Purpose | Status |
|---|---|---|
| `hooks.json` | Codex hook config — the Codex analogue of `install/hooks.json`, with remapped tool matchers | **stub / VERIFY tool names** |
| `session-registry-shim.sh` | Maintains `$COMMS_SESSIONS_DIR/<pid>.json` from Codex lifecycle hooks (adapter point #1 — the main build item) | **stub / VERIFY PID mechanism** |
| `codex_transcript_reader.py` | Codex rollout-JSONL → `{role,text}` reader to replace `server.py`'s Claude-schema `_clean_message` (adapter point #4) | **stub / VERIFY schema** |
| `prompts/comms.md` | Codex custom-prompt exposing `/prompts:comms` (adapter point #5) | **stub** |

## What is NOT re-implemented here (reused from the core, on purpose)

The JSONL bus, room model, overlap algorithm, all user verbs, the entire viewer
and its HTTP API, the v4 mirror gate/tail/polling, and the hook subcommand
*bodies*. Do not fork those — wire the adapter around them.

## First thing to do before writing any real code

Resolve the `VERIFY` list in the porting guide (§9). In particular, drop a
throwaway `PreToolUse` hook that logs the raw stdin JSON to a file and read what
Codex actually sends for `tool_name`, `tool_input`, and whether any pid is
present. Everything else keys off those three facts.
