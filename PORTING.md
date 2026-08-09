# Porting agent-comms to other agents (Codex, Cursor, Aider, …)

agent-comms was built against **Claude Code**, but most of it is agent-agnostic.
This document is the map for forking it to another AI coding tool: what you can
reuse unchanged, and the exact **adapter surface** you must reimplement per host.

> Per-target starting points (research + scaffolds, **untested** — community
> headstarts, not verified integrations) live in [`docs/porting/`](docs/porting/)
> and [`forks/`](forks/): Codex CLI, Cursor, Aider.

## What's agent-agnostic (reuse as-is)

These have **no** Claude Code dependency and should port unchanged:

- **The message bus & room model** — append-only JSONL under a per-repo room
  keyed by the git repo root. Pure filesystem + `git rev-parse`.
- **The overlap-detection algorithm** — file/dir-prefix matching over per-session
  touch indexes.
- **The viewer** — `viewer/server.py` (python3 stdlib HTTP) + `viewer/index.html`
  + its read/write API and the tailnet fronting (`remote.sh`). It talks to the
  bus and a roster, not to any specific agent.
- **Most `comms.sh` verb logic** — say / dm / steer / mute / pause / log / gc /
  doctor operate on the bus, not the host.

## The adapter surface (reimplement per host)

Everything host-specific reduces to six seams. For each, the Claude Code
implementation is noted so you can find the equivalent.

| # | Seam | Claude Code implementation | What a fork must provide |
|---|------|----------------------------|--------------------------|
| 1 | **Liveness / roster** | reads `~/.claude/sessions/<pid>.json` (`{sessionId, cwd, name, status}`) | a way to enumerate live sessions as `{session_id, cwd, name, status}`. If the host has no registry, maintain one from a launcher wrapper (write on start, remove on exit). |
| 2 | **Event hooks** | native hooks: SessionStart, Pre/PostToolUse (Edit/Write + Bash), UserPromptSubmit, Stop, SessionEnd | fire the bus on: session start, before/after file edit, each prompt, turn stop, session end, before a shell command. **This is the make-or-break seam.** Map to the host's hook/extension system, or infer events (file watcher, git-commit stream). |
| 3 | **Context injection** | UserPromptSubmit hook returns `additionalContext` | inject relevant messages into the agent's context each turn. Host equivalents: an MCP resource, a rules/preamble file the agent re-reads, a prompt prepend. If the host only supports *static* context, true per-turn injection may be unavailable (degrade to viewer + manual pull). |
| 4 | **Transcript access** (v4 mirror, optional) | reads `~/.claude/projects/<slug>/<sid>.jsonl` | a reader for the host's conversation transcript (path + format). Optional — the mirror is one feature. |
| 5 | **Command / skill packaging** | a Claude Code skill exposes `/comms` | expose the verbs through the host's command/alias/tool system (slash command, MCP tool, shell alias, IDE command). |
| 6 | **Config install** | `install.sh` merges hook blocks into `~/.claude/settings.json` | adapt install to the host's config file + format (and its hook/extension registration). |

Seams **2 and 3** decide how complete a port can be. A tool with real
hooks + per-turn injection (like Claude Code) ports fully. A tool with only
static context or no hooks degrades to: **the viewer + manual `/comms` + git- or
file-watcher-driven overlap detection** — still useful, but not the invisible
auto-coordination the original gives.

## Recommended integration shapes by host capability

- **Native shell/tool hooks + dynamic context** → port directly (best case).
- **MCP support but no shell hooks** (e.g. Codex CLI, Cursor) → build an
  **MCP-server bridge** exposing comms as tools/resources, plus a launcher or
  extension for presence. Injection becomes "the agent calls a `comms_inbox`
  tool / reads a resource," not automatic — or approximate via a rules file.
- **No hooks, no injection API** (e.g. Aider) → a **git-commit watcher +
  file-watcher + launcher wrapper**: infer edits from the per-edit commit stream,
  approximate injection via a watched read-only context file, expose verbs via
  `/run`. Overlap detection works well off the commit stream; injection is
  best-effort.

## Suggested fork layout

Keep the agent-agnostic core intact and isolate the host adapter:

```
core/            # bus, rooms, overlap, verbs (from comms.sh) — unchanged
viewer/          # server.py + index.html — unchanged
adapters/<host>/ # the six seams above for one host
install-<host>.* # host-specific install
```

## A minimum-viable fork (do this first)

1. **Roster + rooms** (seam 1) so the viewer shows who's live — you get the live
   feed and presence immediately, with zero host hooks.
2. **Manual verbs** (seam 5) — `say`/`dm`/`status` behind the host's command
   system. Now humans and agents can coordinate deliberately.
3. **Overlap detection** — auto if you have edit hooks (seam 2); otherwise off a
   file/commit watcher.
4. **Context injection** (seam 3) last — it's the hardest and the most
   host-dependent; ship the rest without it.

Then decide whether the transcript mirror (seam 4) is worth it for your host.

## Reality check

The per-target docs under `docs/porting/` are researched **starting points**, not
tested integrations. Host internals (session files, hook systems, transcript
formats) change; verify against your installed version before trusting anything.
Contributions that turn a `docs/porting/*` guide into a working `adapters/*` are
very welcome.
