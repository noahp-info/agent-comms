# Porting agent-comms to Cursor — foundational adapter guide

> **⚠️ UNTESTED — COMMUNITY STARTING POINT.** Nothing in this document or in
> `forks/cursor/` has been run against a live Cursor install. It is a
> research-backed *design*, assembled from Cursor's public documentation and
> third-party write-ups (all cited inline), plus a reading of the agent-comms
> core. Every "maps to" claim is a hypothesis to be verified on real Cursor,
> not a tested fact. Treat the scaffold as a labeled skeleton, not a working
> integration. Where the evidence is thin or the docs and beta reports
> disagree, that is called out explicitly rather than smoothed over.

Audience: someone who wants to fork agent-comms so concurrent **Cursor** agent
sessions (Composer / Agent chat, and the Cursor CLI) coordinate the same way
concurrent Claude Code sessions do today.

---

## TL;DR verdict

Cursor is a far better port target than it would have been a year ago, because
**Cursor shipped a Claude-Code-style hooks system in v1.7 (Oct 2025) and
extended it through early 2026** — session/prompt/tool/shell/file lifecycle
events that fire local shell scripts with JSON on stdin. That collapses most of
the "make-or-break" risk in adapter point #2.

| What | Status for a Cursor fork |
|---|---|
| JSONL bus + room model + overlap algorithm | **Fully portable** — reuse `bin/comms.sh` core logic unchanged |
| Viewer (`server.py` + `index.html` + HTTP API) | **Fully portable** — agent-agnostic, reuse as-is |
| Event hooks (touch / warn / deploy / lifecycle) | **Mostly portable** — Cursor hooks map to all seven required events; payload shape differs → needs a thin translation shim |
| Deploy detection (v3) | **Fully portable** — `beforeShellExecution` / `afterShellExecution` map cleanly |
| Transcript mirror (v4) | **Portable, different format** — Cursor exposes `transcript_path`; format is plain-text `.txt`, not Claude's JSONL → new reader |
| Liveness / roster (#1) | **Degraded** — no native pid registry; build a hook-maintained registry with heartbeat + TTL instead of `kill -0` |
| **Per-turn context injection (#3)** | **Degraded — the real limitation.** No clean equivalent of Claude's `UserPromptSubmit` `additionalContext` push. Best available: `sessionStart` one-shot inject + `postToolUse` best-effort inject + an MCP "inbox" pull tool. See §3. |
| Steer delivery (v2, mid-turn push) | **Degraded** — same root cause as #3; degrades to tool-boundary `agent_message` or MCP pull |
| Command/skill packaging (`/comms`) | **Portable, re-shaped** — MCP tools (agent-facing) + extension command (operator-facing) + a rule (guidance) |
| Config install | **Portable, different files** — `.cursor/hooks.json` + `.cursor/mcp.json` + `.cursor/rules/*.mdc` (different schema than Claude `settings.json`) |

**Recommended integration path:** a **hooks package + companion MCP server**,
optionally plus a small VS Code/Cursor extension for the operator-facing viewer
launch. Reuse the entire agent-agnostic core; build only the adapter surface.

**One-line honesty:** the reactive *detection* side (who touched what, who is
deploying, transcripts) ports well; the *push-into-the-agent's-context* side
(smart per-turn injection, live steering) is where Cursor is weaker than Claude
Code and where a fork degrades to one-shot injection + pull-based tools.

---

## Reusable core vs. must-build

### Reuse unchanged (agent-agnostic)
These are not Claude-specific and a fork should copy them verbatim:

- **The JSONL message bus + room model** — append-only `messages.jsonl`, room
  keyed by git repo root, cursors, touches, flags. (`SPEC.md` §"Room identity",
  §"Message schema", §"Room directory layout".)
- **The overlap-detection algorithm** — the exact path-overlap rule
  (`SPEC.md` §"Overlap rule (exact)") and the bounded hot-path caps.
- **The viewer** — `viewer/server.py`, `viewer/index.html`, `viewer/serve.sh`,
  and the whole read/write HTTP API. It reads room state off disk and shells to
  the engine; it has no Claude dependency. The v4 transcript endpoint is the
  only piece that assumes a transcript *format* (JSONL) — see §4.
- **Most user verbs** in `comms.sh` — `status`, `who`, `log`, `room`, `say`,
  `dm`, `status-msg`, `mute`, `pause`, `resume`, `gc`, `doctor`. These operate
  on room state and don't care what agent produced it.
- **Deploy allowlist + target extraction** (v3) — pure string parsing of shell
  commands; agent-agnostic.

### Must build (the adapter surface)
Everything below is Claude-Code-specific in today's engine and must be adapted:

1. **A liveness/roster provider** — replace the `~/.claude/sessions/<pid>.json`
   + `kill -0` model (`SPEC.md` §"Liveness / roster") with a Cursor-appropriate
   source. See §1.
2. **A hook payload translation shim** — Cursor's hook JSON has different field
   names and a different config schema than Claude's. The engine's `hook-*`
   subcommands read `.session_id`, `.cwd`, `.tool_input.file_path`, etc.
   (`SPEC.md` §"Hook subcommands"); Cursor sends `conversation_id`,
   `workspace_roots`, `file_path`, `command`, … A thin translator maps one to
   the other so the core engine logic can stay untouched. See §2 and
   `forks/cursor/bin/cursor-adapter.sh`.
3. **An injection path** — Cursor has no `UserPromptSubmit`→`additionalContext`
   equivalent. See §3 for the (degraded) options.
4. **A transcript reader for Cursor's format** — see §4.
5. **Command packaging** — an MCP server + rule + optional extension instead of
   a `SKILL.md`. See §5.
6. **A Cursor installer** — targets `.cursor/*` files. See §6.

---

## The six adapter points, mapped for Cursor

### 1. Liveness / roster — **DEGRADED (buildable via a hook-maintained registry)**

**Claude Code today:** a session is LIVE iff `~/.claude/sessions/<pid>.json`
parses, its `cwd` resolves to this room, AND `kill -0 <pid>` succeeds. Registry
fields: `{pid, sessionId, cwd, name, status:"busy"|"idle", updatedAt}`
(`SPEC.md` §"Liveness / roster").

**Cursor:** there is **no documented, stable, machine-readable registry of live
Cursor windows/agent sessions with pid + cwd + status.** What exists:

- Cursor chat/agent sessions ("composers") are persisted in **SQLite**
  (`state.vscdb`), not a live-pid registry — that store is history, not a
  liveness signal, and its schema is reverse-engineered/unstable.
  ([vibe-replay: what Cursor stores locally](https://vibe-replay.com/blog/cursor-local-storage/),
  [cursaves: how Cursor stores chats](https://github.com/Callum-Ward/cursaves/blob/main/docs/how-cursor-stores-chats.md))
- The hooks base payload exposes `workspace_roots` and each hook knows its
  `conversation_id` / `session_id`, but **no pid is documented** in hook
  payloads ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)) — so
  `kill -0` liveness parity is not achievable directly.

**Proposed shim — a self-maintained registry written by the hooks themselves:**

- On **`sessionStart`** (fields `session_id`, `is_background_agent`,
  `composer_mode`; env `CURSOR_PROJECT_DIR`, `workspace_roots`), the adapter
  writes `<sessions_dir>/<session_id>.json` =
  `{sessionId, cwd, name, status:"busy", updatedAt, is_background_agent}`.
  This is the Cursor analogue of `~/.claude/sessions/<pid>.json`; point
  `COMMS_SESSIONS_DIR` at it.
- Use frequent hooks as a **heartbeat**: `beforeSubmitPrompt`, `afterFileEdit`,
  `postToolUse`, `afterAgentResponse`, `stop` all refresh `updatedAt` and flip
  `status` between `busy` (mid-turn) and `idle` (`stop` / `afterAgentResponse`).
- On **`sessionEnd`** (fields `session_id`, `reason`, `duration_ms`,
  `final_status`) delete the registry file.
- **Liveness = freshness, not `kill -0`.** Since there's no pid, redefine LIVE
  as "registry file exists AND `updatedAt` within a TTL (e.g. 90–120 s)". The
  engine's `gc` (`SPEC.md` §"gc") already prunes-against-reality; adapt its
  liveness test from `kill -0` to the TTL check. Crashes (no `sessionEnd`) are
  reaped by the TTL rather than by pid death — a real behavioral difference to
  document for users.

**Alternative / complement — a companion extension.** A VS Code/Cursor
extension can track truly-open workspaces via `workspace.onDidChangeWorkspace
Folders`, `window.onDidChangeWindowState`, and the `workspaceOpen` hook
(fields `workspace_roots`, `user_email`) and maintain the registry with real
open/close signals rather than heartbeat inference. This is more accurate for
"is a window open" but heavier to build/install. Cursor runs ~90% of VS Code
extensions and uses the same extension API and packaging
([Cursor extensions docs](https://cursor.com/help/customization/extensions),
[Luca Becker: Cursor vs VSCode extensions](https://luca-becker.me/blog/cursor-vs-vscode-extensions/)) —
but note the marketplace caveat in §5.

**Verdict:** No native parity, but a **hook-maintained registry with a TTL
liveness rule** is a clean, zero-daemon shim that fits the engine's existing
`COMMS_SESSIONS_DIR` abstraction. Degraded (no pid, TTL-based liveness), not
blocked.

---

### 2. Event hooks — **MOSTLY PORTABLE (this is the make-or-break win)**

Cursor added agent-lifecycle hooks in **v1.7 (Oct 2025)** and expanded them
through early 2026; they run **local shell scripts that receive JSON on stdin
and return JSON on stdout**, configured in `.cursor/hooks.json`
(project) or `~/.cursor/hooks.json` (global). This is deliberately close to
Claude Code's model — Cursor "matches Claude's event set and adds two of its own
(`beforeShellExecution`, `beforeMCPExecution`)."
([Cursor Hooks docs](https://cursor.com/docs/hooks.md),
[InfoQ: Cursor 1.7 adds hooks](https://www.infoq.com/news/2025/10/cursor-hooks/),
[GitButler: Cursor hooks deep dive](https://blog.gitbutler.com/cursor-hooks-deep-dive),
[Petralian: cloud vs local hooks](https://petralian.com/posts/cursor-cloud-hooks-vs-local-hooks-2026))

**Mapping each event agent-comms needs → Cursor hook:**

| agent-comms need (Claude hook) | Cursor hook | Fields available | Notes / verdict |
|---|---|---|---|
| session start (`SessionStart`→`hook-join`) | **`sessionStart`** | `session_id`, `is_background_agent`, `composer_mode`; env `CURSOR_PROJECT_DIR` | ✓ Fires once per new composer. Also the entry point for one-shot injection (§3). |
| before-file-edit (`PreToolUse Edit\|Write`→`hook-warn`) | **`preToolUse`** (matcher on write tools) | `tool_name`, `tool_input`, `tool_use_id`, `cwd`, `agent_message` | ✓ Fires before any tool incl. edits. **Must return allow** — agent-comms warns, never blocks. Surfacing the warning to the agent is the hard part (§3). |
| after-file-edit (`PostToolUse Edit\|Write`→`hook-touch`) | **`afterFileEdit`** | `file_path`, `edits[]` (`old_string`/`new_string`) | ✓ Clean map for the touch index. (Also `postToolUse` with `tool_output` if you prefer a single tool hook.) |
| each prompt / turn (`UserPromptSubmit`→`hook-inject`) | **`beforeSubmitPrompt`** | `prompt`, `attachments` | ✓ Fires per turn — but **injection capability is the catch** (§3). Great as a heartbeat + steer-consume trigger regardless. |
| turn stop (`Stop`→`hook-stop`) | **`stop`** and/or **`afterAgentResponse`** | `stop`: `status`, `loop_count`. `afterAgentResponse`: `text` | ✓ `stop` can auto-submit a `followup_message` (respecting `loop_limit`) — a real analogue of Claude's `decision:block` steer redelivery (§3). |
| session end (`SessionEnd`→`hook-leave`) | **`sessionEnd`** | `session_id`, `reason`, `duration_ms`, `final_status`, `error_message` | ✓ Clean map. |
| before shell command (`PreToolUse Bash`→`hook-bash-pre`, v3) | **`beforeShellExecution`** | `command`, `cwd`, `sandbox` | ✓ Clean map for deploy detection. Deny via exit code `2` (agent-comms won't — advisory only). |
| after shell command (`PostToolUse Bash`→`hook-bash-post`, v3) | **`afterShellExecution`** | `command`, `output`, `duration` | ✓ Clean map for the deploy end-bracket. |

**All seven required event types map.** That is the decisive result: the
reactive detection layer (touch tracking, overlap detection, deploy
bracketing, lifecycle) is portable.

**Config schema differs from Claude.** Cursor's `hooks.json` is:

```json
{
  "version": 1,
  "hooks": {
    "afterFileEdit": [
      { "command": "./hooks/comms-adapter.sh afterFileEdit", "type": "command", "timeout": 10 }
    ],
    "beforeShellExecution": [
      { "command": "./hooks/comms-adapter.sh beforeShellExecution", "timeout": 5 }
    ]
  }
}
```

vs. Claude's `settings.json` `{ "PostToolUse": [ { "matcher": "...", "hooks":
[ { "type":"command", "command":"..." } ] } ] }`. Different keys, different
nesting — the installer (§6) must target this schema, not merge into Claude's.

**Payload shape differs.** Cursor sends `file_path` at top level (not
`.tool_input.file_path`), `command` (not `.tool_input.command`),
`conversation_id`/`session_id` (not `.session_id`), `workspace_roots`/`cwd`
(not `.cwd`). The engine's `hook-*` subcommands expect the Claude shapes
(`SPEC.md` §"Hook subcommands"). **Solution: a translation shim**
(`forks/cursor/bin/cursor-adapter.sh`) that reads the Cursor payload, rewrites
it into the Claude-shaped envelope, and pipes it to the unchanged
`comms.sh hook-*` subcommand. Every hook returns exit 0 / allow so it can never
break a Cursor turn — matching agent-comms' "exit 0 on every failure path"
invariant (`SPEC.md` §"Platform / style constraints").

**Cloud vs local.** `sessionStart`/`sessionEnd`/`beforeMCPExecution` are
**local-only** and user-level `~/.cursor/hooks.json` is **not available to cloud
agents**; cloud agents run only command hooks from repo-root `.cursor/hooks.json`
([Cursor Hooks docs](https://cursor.com/docs/hooks.md)). agent-comms is a
same-machine, per-repo tool anyway, so target **local IDE + local CLI**; treat
cloud/background agents as out of scope for v1 of the fork.

**Verdict:** the strongest part of the port. Near-full event parity; the only
work is a payload/config translation shim.

---

### 3. Context injection — **DEGRADED. This is the key limitation. Be honest about it.**

**What agent-comms needs:** `hook-inject` runs on every `UserPromptSubmit` and
returns `additionalContext` — arbitrary text (relevant DMs, overlap notices,
broadcasts, and v2 operator steers) **pushed into the agent's context on every
turn** (`SPEC.md` §"Hook subcommands", §v2). This per-turn push is the heart of
"smart context injection" and of live steering.

**Cursor has no clean equivalent.** The evidence is mixed and worth stating
precisely:

- **Rules (`.cursor/rules/*.mdc`) are essentially static.** They support four
  activation modes (Always Apply, Auto Attached, Agent Requested, Manual), but
  the content injected is a **static file**, and rules aren't re-evaluated
  reliably mid-conversation: "context-aware `.mdc` rules work best when applied
  at the start of a new dialog … Cursor has already established the context and
  doesn't always re-evaluate which rules to apply mid-dialog."
  ([Morph: Cursor rules best practices](https://www.morphllm.com/cursor-rules-best-practices),
  [Agent Rules Builder: complete guide](https://www.agentrulegen.com/guides/cursor-rules-guide)).
  A rule cannot run a command or carry live per-turn data. At best a rule can
  *instruct the agent to go read a file / call a tool* — which relies on the
  agent choosing to comply, not a guaranteed push.
- **`beforeSubmitPrompt` fires per turn but its injection power is limited /
  version-dependent.** The official docs list its outputs as `continue`
  (boolean, to block) + `user_message` — i.e. a **block-with-message** path, not
  an `additional_context` injection ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)).
  An early beta review is even blunter: "In the beta version, you cannot do much
  here other than record this information — Cursor doesn't respect any output
  json here currently."
  ([GitButler deep dive](https://blog.gitbutler.com/cursor-hooks-deep-dive)).
  So the one hook that fires at the exact right moment (per prompt) is the one
  that **can't cleanly inject context** today.
- **`sessionStart` *can* inject** — it accepts an `"additional_context"` string
  (and an `"env"` object) ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)).
  But it fires **once per composer**, not per turn.
- **`postToolUse` can inject `additional_context`** after a tool runs
  ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)). Since agents call
  tools constantly, this is the **closest thing to a per-turn push** — but it's
  triggered by tool use, not by the prompt, so it's bursty and needs dedup, and
  it won't fire on a pure-conversation turn with no tool call.
- **`stop` / `subagentStop` can auto-submit a `followup_message`** (respecting
  `loop_limit`, default 5) ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)).
  This is a genuine analogue of Claude's v2 `Stop`-hook steer redelivery
  (`SPEC.md` §"Stopping points"): a queued operator steer can be delivered as a
  `followup_message` so the agent continues with it.
- **MCP tools = pull, not push.** Cursor has first-class MCP support (see §5);
  a `comms_inbox` tool lets the agent *fetch* pending messages — reliable and
  clean, but the agent has to call it.

**Recommended (degraded) injection strategy for the fork, in priority order:**

1. **`sessionStart` `additional_context`** — inject the unread summary + roster
   at session start (maps to `hook-join`'s summary). Reliable, one-shot.
2. **`postToolUse` `additional_context`** — best-effort per-turn-ish push of new
   relevant traffic (dedup via the existing cursor mechanism so the same message
   isn't re-injected). This is the nearest approximation to `hook-inject`.
3. **`stop` `followup_message`** — deliver queued operator **steers** at the
   stopping point (the v2 semantic), and optionally nudge the agent to call the
   inbox tool if there's unread cross-session traffic.
4. **An MCP `comms_inbox` / `comms_status` tool** (§5) + a **static rule** that
   tells the agent when to call it (the rule replaces `SKILL.md`'s trigger
   prose). This is the dependable floor when pushes don't land.

**Overlap warnings specifically:** detection works (`preToolUse`, §2), but
*surfacing* the warning to the agent pre-edit is the degraded part. Options:
(a) write the warning to the feed + viewer only (operator sees it, agent
doesn't) — safest, fully works; (b) surface it via the next `postToolUse`
`additional_context`; (c) as a last resort, `preToolUse` can `deny` with an
`agent_message` — but agent-comms is **warn-only, never block** (`SPEC.md`
§"Overlap rule", skill "Trust rules"), so a deny would violate the tool's
contract and should be avoided. Recommend (a)+(b).

**Verdict:** true per-turn *push* injection — the smart-context and live-steer
features — is **the biggest degradation** in a Cursor fork. It degrades to
one-shot `sessionStart` injection + best-effort `postToolUse` injection +
`stop` `followup_message` for steers + an MCP pull tool. The coordination *bus*
still works fully; what weakens is how proactively it reaches the agent
mid-turn.

---

### 4. Transcript access (v4 mirror) — **PORTABLE, DIFFERENT FORMAT**

**Claude Code today:** transcripts are `<projects>/<slug>/<sid>.jsonl`, JSONL
with `user`/`assistant`/tool turns; the v4 reader tails the last ~256 KB and
parses JSONL tolerantly (`SPEC.md` §v4 "Transcript location", "Endpoint").

**Cursor stores transcripts in three places:**

- **SQLite** — `globalStorage/state.vscdb` (table `cursorDiskKV`, keys
  `composerData:<id>` and `bubbleId:<composerId>:<bubbleId>`) and per-workspace
  `workspaceStorage/<hash>/state.vscdb` (`ItemTable`). Rich but
  **reverse-engineered and unstable** — schema has changed across versions and
  users have lost history on upgrades.
  ([vibe-replay](https://vibe-replay.com/blog/cursor-local-storage/),
  [cursaves docs](https://github.com/Callum-Ward/cursaves/blob/main/docs/how-cursor-stores-chats.md),
  [cursor-history storage model](https://zread.ai/S2thend/cursor-history/7-cursor-data-storage-model))
- **Plain-text agent transcripts** — `~/.cursor/projects/{sanitized-path}/
  agent-transcripts/{composerId}.txt`, where the dir is the project path with
  `/`→`-` and the leading slash stripped. "Cursor does not load conversations
  from these files — they're supplementary."
  ([cursaves docs](https://github.com/Callum-Ward/cursaves/blob/main/docs/how-cursor-stores-chats.md))
- **The hooks `transcript_path`** — the base hook payload includes
  `transcript_path` (and env `CURSOR_TRANSCRIPT_PATH`, "if transcripts
  enabled"); `subagentStop` includes `agent_transcript_path`
  ([Cursor Hooks docs](https://cursor.com/docs/hooks.md)). **This is the clean,
  officially-surfaced path** — the adapter captures it from any hook payload and
  records the `session_id → transcript_path` mapping in the registry (§1), and
  the viewer reads that file.

**Reader approach for the fork:**
- Prefer the **hook-provided `transcript_path`** (stored per session) over
  guessing the `~/.cursor/projects/...` path — no slug-derivation guesswork, and
  it respects the "transcripts enabled" setting.
- The v4 endpoint's **JSONL parser must be swapped for a plain-text reader**
  (the `.txt` transcripts are not JSONL). Keep everything else: the same-machine
  gate, the `transcript-mirror.enabled` flag, the 403-when-disabled server gate,
  the bounded ~256 KB tail, the `since`-offset polling, and the clean
  user/assistant rendering (`SPEC.md` §v4 "Endpoint", "IM window").
- SQLite is a **fallback** if you need structured turns, but treat its schema as
  unstable; don't build the v1 fork on it.

**Verdict:** available and same-machine (matching Claude's constraint), via the
hook-exposed `transcript_path`. The v4 mirror ports with a **new text reader**
in place of the JSONL parser.

---

### 5. Command / skill packaging (`/comms`) — **PORTABLE, RE-SHAPED**

**Claude Code today:** a skill (`skill/SKILL.md`) whose description tells Claude
when to invoke the `~/.claude/scripts/comms.sh` verbs.

**Cursor has no drop-in `SKILL.md` equivalent, but three complementary
mechanisms cover the surface:**

1. **MCP server (agent-facing) — the primary path.** Cursor has first-class MCP
   support (native since early 2025; resources since v1.6/Sept 2025), configured
   via `.cursor/mcp.json` (project) or `~/.cursor/mcp.json` (global), same format
   as Claude Desktop, transports stdio / SSE / streamable-HTTP
   ([TrueFoundry: MCP in Cursor](https://www.truefoundry.com/blog/mcp-servers-in-cursor-setup-configuration-and-security-guide),
   [MCP Playground: mcp.json guide](https://mcpplaygroundonline.com/blog/cursor-mcp-setup-guide)).
   Expose the verbs as MCP tools — `comms_status`, `comms_who`, `comms_log`,
   `comms_say`, `comms_dm`, `comms_status_msg`, `comms_inbox` — each a thin
   wrapper that shells to the reused `comms.sh` verb. This is how the agent
   *and* the user drive comms inside Cursor's agent chat, and `comms_inbox` is
   the pull-based backstop for the §3 injection gap. **Do not expose a `steer`
   tool** — steers are operator-only (`SPEC.md` §v2 "producer guard").
2. **A rule (`.cursor/rules/comms.mdc`) — guidance.** Port `SKILL.md`'s
   "when to use / trust rules" prose into an Always-Apply rule so the agent
   knows when to call the MCP tools and how to treat `[agent-comms]` vs
   `[agent-comms:operator]` banners. (Static — but guidance *is* static, so this
   is a fine fit.)
3. **A VS Code/Cursor extension command (operator-facing).** A command-palette
   entry ("agent-comms: Open viewer") + a status-bar item to launch
   `viewer/serve.sh` and show live roster count — the human-operator ergonomics
   (`watch`/`kill`). Optional but nice.

**Caveat — extension distribution.** Cursor left the MS VS Code Marketplace for
**OpenVSX** in June 2025; not every extension is on OpenVSX and manual `.vsix`
installs don't auto-update
([DevClass: marketplace wars](https://www.devclass.com/development/2025/04/08/vs-code-extension-marketplace-wars-cursor-users-hit-roadblocks/1629343),
[Cursor extensions docs](https://cursor.com/help/customization/extensions)).
For a fork, ship the extension as a `.vsix` for manual/OpenVSX install, or skip
it in the MVP and launch the viewer from a shell/MCP tool.

**Verdict:** `/comms` ports as **MCP tools + a rule + an optional extension
command** — arguably a cleaner, more discoverable surface than a single skill.

---

### 6. Config install — **PORTABLE, DIFFERENT FILES**

**Claude Code today:** `install.sh` copies scripts under `~/.claude/` and
jq-merges `install/hooks.json` into `~/.claude/settings.json` (idempotent,
backed up, jq-validated) (`SPEC.md` §"Install").

**A Cursor installer touches different files:**

| Purpose | File | Format / note |
|---|---|---|
| Hooks | `.cursor/hooks.json` (project) or `~/.cursor/hooks.json` (global) | `{ "version":1, "hooks": { "<event>": [ {command,type,timeout,matcher,…} ] } }` — **different schema** than Claude `settings.json`; merge per-event arrays, same idempotency idea (skip entries whose `command` already points at the adapter) |
| Hook scripts | `.cursor/hooks/comms-adapter.sh` (+ the reused `comms.sh`) | commands are resolved relative to the `hooks.json` dir; `CURSOR_PROJECT_DIR` is always set |
| MCP server | `.cursor/mcp.json` or `~/.cursor/mcp.json` | `{ "mcpServers": { "agent-comms": { "command":"node", "args":["…/comms-mcp.js"] } } }` — same shape as Claude Desktop |
| Rule | `.cursor/rules/comms.mdc` | `.mdc` with YAML frontmatter (`alwaysApply: true`) |
| Extension (optional) | `.vsix` via OpenVSX / manual install | manual installs don't auto-update |

**Reuse the install.sh engine design:** same preflight (jq present, JSON
parses), timestamped backup, jq-merge with per-entry idempotency, staged atomic
`mv`, `--dry-run` diff (`install/install.sh` is a good template). Only the
**targets and the merge schema** change. Global (`~/.cursor/`) vs project
(`.cursor/`) is a genuine choice: project-scoped is git-shareable with the team
(and required for cloud agents), global covers every repo — the installer should
let the user pick.

**Verdict:** the installer *pattern* ports directly; it just writes Cursor's
files with Cursor's schema.

---

## Recommended integration approach

**Hooks package + companion MCP server (+ optional extension).**

```
Cursor agent turn/tool/shell/file/session events
        │  (JSON on stdin)
        ▼
.cursor/hooks.json ──► .cursor/hooks/comms-adapter.sh   [translation shim]
        │  rewrites Cursor payload → Claude-shaped envelope
        ▼
comms.sh hook-*  (REUSED CORE ENGINE)  ──►  JSONL bus + room state on disk
        ▲                                          │
        │                                          ▼
MCP server (comms_status/say/dm/inbox…) ◄── agent & user in Cursor chat
        │                                          │
        ▼                                          ▼
   REUSED viewer (server.py + index.html) ◄── operator (browser / extension cmd)
```

- **Reuse** the entire agent-agnostic core: bus, rooms, overlap algorithm,
  viewer, deploy logic, and every user verb.
- **Build** only: the `cursor-adapter.sh` translation shim, the
  hook-maintained registry (§1), the MCP server, the `.mdc` rule, the Cursor
  installer, and the swap-in text transcript reader (§4).
- **Injection** is the deliberately-weak seam: `sessionStart` one-shot +
  `postToolUse` best-effort + `stop` `followup_message` for steers + MCP pull.
  Design the fork so coordination still works fully even if every push path is
  off (the viewer + `comms_inbox` are the floor).

---

## Minimum-viable fork path (ordered, each step independently useful)

1. **Viewer + manual verbs (no hooks).** Install the reused viewer and expose
   `comms.sh` verbs as MCP tools. Roster via a hook-maintained registry seeded
   by just `sessionStart`/`sessionEnd`. Result: operator can watch the room;
   agents/users can `say`/`dm`/`status`/`inbox` manually. **Zero injection, zero
   auto-tracking — but a real, usable coordination surface.**
2. **Reactive auto-tracking hooks.** Wire `afterFileEdit`→touch,
   `beforeShellExecution`/`afterShellExecution`→deploy bracket, and the full
   lifecycle (`sessionStart`/`sessionEnd`/`stop` heartbeat) through
   `cursor-adapter.sh`. Overlap *detection* via `preToolUse`; surface it to the
   **feed + viewer only** at first (no agent push yet).
3. **Best-effort injection.** Add `sessionStart` `additional_context` (join
   summary) and `postToolUse` `additional_context` (per-turn-ish relevant
   traffic, deduped via cursors). Now agents start *receiving* coordination
   in-context, degraded but live.
4. **Steering (v2) + transcript mirror (v4).** Deliver operator steers via
   `stop` `followup_message`; add the transcript endpoint with a plain-text
   reader fed by the hook-provided `transcript_path`.

Ship step 1 first and honestly — it's genuinely useful and fully within
Cursor's capabilities — before betting on the injection seam.

---

## What's fully portable / degraded / blocked (summary)

- **Fully portable (reuse as-is):** JSONL bus, room model, overlap algorithm,
  the whole viewer + HTTP API, most `comms.sh` verbs, deploy detection logic,
  transcript-capture-by-path.
- **Degraded (buildable, weaker than Claude):** liveness/roster (TTL heartbeat,
  no pid); **per-turn context injection** (one-shot + best-effort + pull, not a
  guaranteed per-turn push — *the* limitation); overlap-warning *surfacing* to
  the agent; operator steer delivery (tool-boundary / `followup_message` / pull);
  transcript mirror (works, but new text reader needed).
- **Blocked / not recommended:** exact `kill -0` pid liveness parity (no pid in
  hook payloads); building on the `state.vscdb` SQLite internals (opaque,
  unstable — use `transcript_path` instead); cloud/background agents (out of
  scope for a same-machine tool).

---

## Sources

- [Cursor Hooks — official docs](https://cursor.com/docs/hooks.md) — event
  list, fields, I/O contract, config schema, cloud vs local, env vars.
- [InfoQ — Cursor 1.7 adds hooks for agent lifecycle control](https://www.infoq.com/news/2025/10/cursor-hooks/)
- [GitButler — Deep dive into the new Cursor hooks](https://blog.gitbutler.com/cursor-hooks-deep-dive) — beta note that `beforeSubmitPrompt` output isn't respected.
- [Petralian — Cursor cloud vs local hooks](https://petralian.com/posts/cursor-cloud-hooks-vs-local-hooks-2026)
- [Cursor MCP setup — TrueFoundry](https://www.truefoundry.com/blog/mcp-servers-in-cursor-setup-configuration-and-security-guide),
  [MCP Playground — mcp.json location/format](https://mcpplaygroundonline.com/blog/cursor-mcp-setup-guide)
- [Cursor Rules best practices — Morph](https://www.morphllm.com/cursor-rules-best-practices),
  [Cursor Rules complete guide — Agent Rules Builder](https://www.agentrulegen.com/guides/cursor-rules-guide) — static-rule limitation, activation modes.
- [Cursor extensions — official docs](https://cursor.com/help/customization/extensions),
  [DevClass — VS Code marketplace wars / OpenVSX move](https://www.devclass.com/development/2025/04/08/vs-code-extension-marketplace-wars-cursor-users-hit-roadblocks/1629343),
  [Luca Becker — Cursor vs VSCode extensions](https://luca-becker.me/blog/cursor-vs-vscode-extensions/)
- [VS Code Extension API reference](https://code.visualstudio.com/api/references/vscode-api) — workspace/window/terminal events for the optional companion extension.
- [vibe-replay — what Cursor stores in ~/.cursor and state.vscdb](https://vibe-replay.com/blog/cursor-local-storage/),
  [cursaves — how Cursor stores chats](https://github.com/Callum-Ward/cursaves/blob/main/docs/how-cursor-stores-chats.md),
  [cursor-history — data storage model](https://zread.ai/S2thend/cursor-history/7-cursor-data-storage-model) — transcript/SQLite locations and the plain-text `agent-transcripts/*.txt`.
- [Cursor CLI — headless agent](https://www.learncursor.dev/guides/cursor-cli),
  [Cursor changelog — CLI agent modes (Jan 2026)](https://cursor.com/changelog/cli-jan-16-2026) — CLI as an additional local target.

*Verify all of the above against your installed Cursor version before relying on
it — Cursor's hooks and storage have moved fast and some fields/behaviors are
version-dependent (notably the `beforeSubmitPrompt` injection question in §3).*
