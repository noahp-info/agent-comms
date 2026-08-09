# Porting agent-comms to OpenAI Codex CLI

> ## ⚠️ UNTESTED — COMMUNITY STARTING POINT
>
> **Nothing in this document or the accompanying `forks/codex/` scaffold has been
> run against a real Codex CLI install.** It is a research-grounded *map* of how a
> fork could be built, assembled from Codex's public documentation and
> reverse-engineering write-ups (all cited inline). Tool names, hook payload
> fields, and file formats **will drift** across Codex versions and **must be
> verified locally** before you trust any of it. Where a fact could not be pinned
> to a primary source, it is marked **UNKNOWN / VERIFY**. Do not present any part
> of this as "working."
>
> Sources were gathered in August 2026 against roughly Codex CLI **v0.13x–0.44+**.
> Codex is moving fast; re-check every citation.

---

## 1. TL;DR — the surprising headline

When agent-comms was written, the assumption behind a "fork" was that Codex would
be missing the hook system entirely and everything would have to be rebuilt on an
MCP bridge. **That assumption is now wrong.** As of mid-2026 Codex CLI ships a
lifecycle **hooks system that is deliberately Claude-Code-shaped** — same event
names, `hooks.json` config, `matcher` groups, JSON-on-stdin payloads, and — the
make-or-break detail — **`hookSpecificOutput.additionalContext`** for injecting
text into the model, plus `{"decision":"block","reason":...}` on `Stop`.

That means the two hardest adapter points (event hooks **#2** and context
injection **#3**) are **largely satisfiable with native hooks**, and a Codex fork
can mirror the Claude architecture almost 1:1 rather than being rebuilt as an MCP
server. See the [Codex hooks reference][hooks-ref] and the [hooks-system
deep-dive][deepwiki-hooks].

**What actually has to be built** is narrow:

1. A **session-registry shim** (adapter point #1) — Codex has *no* live-session /
   PID registry equivalent to `~/.claude/sessions/<pid>.json`. This is the one
   genuinely missing primitive.
2. **Tool-name remapping** in the hook matchers — Codex edits via `apply_patch`
   and shells via its exec tool, not `Edit|Write|MultiEdit` / `Bash`.
3. A **Codex-format transcript reader** for the v4 mirror — the rollout JSONL
   schema and file location differ from Claude's.

Everything else — the JSONL bus, room model, overlap algorithm, the entire viewer
(`server.py` + `index.html` + HTTP API), and the bulk of `comms.sh` verb logic —
is agent-agnostic and **reused unchanged**.

---

## 2. What is reusable as-is vs what must be built

| Component | Verdict | Notes |
|---|---|---|
| JSONL message bus + room model (`comms.sh` room/emit/read logic) | **Reuse unchanged** | Keyed off git repo root + `cwd`; nothing Claude-specific. |
| Overlap-detection algorithm (SPEC "Overlap rule") | **Reuse unchanged** | Pure path math over the touch TSVs. |
| Viewer: `server.py`, `index.html`, HTTP API, `serve.sh`, `remote.sh` | **Reuse unchanged** | Reads room state + the registry TSV. Only the **transcript reader** inside `server.py` is host-specific (see #4). |
| User verbs (`status`, `who`, `log`, `say`, `dm`, `steer`, `mute`, `pause`, `watch`, `gc`, `doctor`, …) | **Reuse ~unchanged** | They operate on room state, not on Claude. |
| Hook subcommands (`hook-touch`, `hook-warn`, `hook-inject`, `hook-join`, `hook-leave`, `hook-stop`, `hook-bash-*`) | **Reuse the bodies; re-wire the payload field reads** | The *logic* is agent-agnostic. Only the **input JSON field names** and the **tool matchers** that trigger them change (see #2). |
| **Liveness / roster** (`load_registry`, `live_roster`, `pid_for_sid`, `sid_cwd`) | **Adapter — build a shim** | Depends on `COMMS_SESSIONS_DIR/*.json`. Codex has no such registry. **This is the main build item.** |
| **Transcript mirror** (`transcript_path`, `_clean_message` in `server.py`) | **Adapter — rewrite** | Claude path scheme + record schema are hard-coded; Codex differs (see #4). |
| **Install** (`install.sh`, `hooks.json`) | **Adapter — retarget** | Point at `~/.codex/` and Codex's hook config format (see #6). |
| **Skill packaging** (`skill/SKILL.md`) | **Adapter — repackage** | Becomes a Codex custom-prompt or Skill (see #5). |

The core stays put. The fork is a thin **adapter layer** around it.

---

## 3. The six adapter points, mapped to Codex

### #1 — Liveness / roster  →  **BLOCKED natively; needs a shim (main build item)**

**What the core needs.** `comms.sh` enumerates live sessions by scanning
`COMMS_SESSIONS_DIR` (default `~/.claude/sessions/`) for `*.json` files shaped:

```json
{"pid":N,"sessionId":"…","cwd":"…","name":"…","status":"busy|idle","updatedAt":N}
```

A session is LIVE iff its file parses, its `cwd` resolves to this room, **and
`kill -0 <pid>` succeeds** (`bin/comms.sh` `live_roster`, ~L434–472). The viewer's
`sid_cwd()` reads the same registry.

**What Codex offers.** Nothing equivalent. Codex persists *session history* to
`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` and can list past sessions with
`codex resume --all`, but there is **no live-process / PID registry** and no
documented "who is running right now" surface ([session storage][inventive-paths];
[resume][resume-kb]; roster-enumeration search turned up only `codex resume`, no
PID registry). **Verdict: BLOCKED natively.**

**The shim.** Codex's own hook lifecycle is the fix. Because `SessionStart` and
`SessionEnd` hooks fire (see #2) and every hook payload carries `session_id` and
`cwd` ([hooks reference][hooks-ref]), a wrapper can *maintain the registry the core
already expects*:

- On **`SessionStart`**: write `<COMMS_SESSIONS_DIR>/<pid>.json` with
  `{pid, sessionId, cwd, name, status:"busy", updatedAt}`.
- On **`Stop`**: rewrite the same file with `status:"idle"` + fresh `updatedAt`
  (mirrors Claude's busy/idle).
- On **`UserPromptSubmit`** / `PreToolUse`: bump to `busy` + `updatedAt`.
- On **`SessionEnd`**: delete the file. (`SessionEnd` is documented as *advisory*
  with a **~1 s timeout** ([hooks reference][hooks-ref]) — so treat it as
  best-effort and lean on `comms.sh gc`'s existing `kill -0` reaping to clean up
  files whose process is gone.)

**The PID problem — VERIFY.** The core keys registry files on **pid** and tests
liveness with `kill -0 <pid>`, but the documented hook stdin payload
(`session_id, transcript_path, cwd, hook_event_name, model, permission_mode`,
plus turn fields) **does not include a pid** ([hooks reference][hooks-ref]). The
hook process is a child of the Codex process, so the shim can capture the Codex
PID as **`$PPID`** from inside the hook script. **This must be verified** — if the
hook is run via an intermediate `SHELL -lc` wrapper ([deepwiki][deepwiki-hooks]),
`$PPID` may be the shell, not Codex. Fallbacks if `$PPID` is wrong:
- Point `COMMS_SESSIONS_DIR` at a shim-owned dir and key files on `session_id`
  instead of pid, then relax the core's `kill -0` liveness to an **`updatedAt`
  freshness window** (e.g. "seen in the last N seconds"). This is a *core change*
  (small, isolated to `live_roster`) and should be behind an env flag so the
  agent-agnostic core stays intact.

> **Bottom line:** roster is the one primitive Codex genuinely lacks, but the hook
> lifecycle gives you the exact events needed to synthesize it. Expect to spend
> most of the fork effort here and on validating the PID/liveness mechanism.

---

### #2 — Event hooks  →  **AVAILABLE (native), with tool-name remapping**

Codex's hook system exposes **11 lifecycle events** configured via `hooks.json` or
`[hooks]` tables in `config.toml`, with `matcher` regex groups — structurally the
same model as Claude Code ([hooks reference][hooks-ref]; [deepwiki][deepwiki-hooks]).

| agent-comms needs to fire on… | Claude Code hook | **Codex hook** | Verdict |
|---|---|---|---|
| session start | `SessionStart` (`startup\|resume`) | **`SessionStart`** (`source`: `startup\|resume\|clear\|compact`) | ✅ direct |
| before a file edit | `PreToolUse` `Edit\|Write\|MultiEdit` | **`PreToolUse`** matcher `apply_patch` | ⚠️ **different tool name** |
| after a file edit | `PostToolUse` `Edit\|Write\|MultiEdit\|NotebookEdit` | **`PostToolUse`** matcher `apply_patch` | ⚠️ different tool name |
| each user prompt | `UserPromptSubmit` | **`UserPromptSubmit`** | ✅ direct |
| turn stop | `Stop` | **`Stop`** | ✅ direct |
| session end | `SessionEnd` | **`SessionEnd`** | ✅ (advisory, ~1 s cap) |
| before a shell/bash cmd | `PreToolUse` `Bash` | **`PreToolUse`** matcher for the shell tool | ⚠️ **tool name VERIFY** |

**Tool-name remapping is the catch.** Codex does not have `Edit`/`Write`/
`MultiEdit`; it edits through the **`apply_patch`** tool, and runs shell commands
through its exec/shell tool. The hooks docs show matcher examples `"^Bash$"`,
`"^apply_patch$"`, and `"Edit|Write"` side by side ([hooks reference][hooks-ref]),
and describe `PreToolUse` as firing before "Bash, apply_patch, MCP, or function
tool execution" ([deepwiki][deepwiki-hooks]) — so **`apply_patch`** is the
edit-tool matcher, and the shell tool appears to be surfaced to matchers as
**`Bash`** (a compatibility name). **VERIFY the exact shell-tool matcher string
locally** (candidates seen across sources: `Bash`, `exec_command`, `shell`,
`local_shell`) — run a throwaway `PreToolUse` hook that logs `tool_name` from
stdin and read what Codex actually sends.

Two consequences for the hook subcommand bodies (which are otherwise reused):

- **Field reads change.** Claude gives `.tool_input.file_path`; Codex's
  `apply_patch` `tool_input` is a **patch/command string**, not a `file_path`
  ([hooks reference][hooks-ref] shows `tool_input` as "command string for
  Bash/apply_patch"). `hook-touch` / `hook-warn` must **parse the affected paths
  out of the apply_patch payload** rather than reading a single `file_path`. This
  is the fiddliest code change in the fork. **VERIFY the apply_patch payload
  shape.**
- **Deploy detection (v3) still works** — `hook-bash-pre/post` scan the shell
  command string, which Codex provides as `tool_input` for the shell tool. Only
  the matcher name changes.

Also available and worth using: **`SubagentStart`/`SubagentStop`** (Codex's
Reviewer/subagents), `PreCompact`/`PostCompact` (a nice place to reset cursors on
compaction), and `PermissionRequest`.

---

### #3 — Context injection  →  **AVAILABLE (native), field-name-compatible**

This is the make-or-break point, and Codex passes it. Hooks print JSON to stdout
and can inject model context via the **same field name Claude uses**:

```json
{ "hookSpecificOutput": { "additionalContext": "…text injected into the model…" } }
```

- **`UserPromptSubmit`** and **`SessionStart`** both support `additionalContext`
  (SessionStart injects it as *developer* context) ([hooks reference][hooks-ref]).
  → `hook-inject` and `hook-join` map **directly**, emitting the same shape they
  already emit for Claude.
- **`Stop`** supports **`{"decision":"block","reason":"…"}`**, which "creates a
  continuation prompt from your reason text" ([hooks reference][hooks-ref]) —
  exactly what `hook-stop` relies on to deliver a queued operator **steer** and
  keep the turn going. The `stop_hook_active` guard field is also present.
- A per-hook output budget of **~2,500 tokens** applies (overflow spills to disk)
  ([hooks reference][hooks-ref]); the core's ~2000-char / 8-message caps sit
  safely under it.

> **Verdict: not blocked, not degraded.** The core's injection contract survives
> essentially verbatim. This is the single biggest reason a Codex fork is
> hooks-first rather than MCP-first.

---

### #4 — Transcript access (v4 mirror)  →  **AVAILABLE, different location + schema (rewrite the reader)**

**Location.** Codex writes one JSONL rollout per session to
`~/.codex/sessions/YYYY/MM/DD/rollout-<ISO-timestamp>-<uuid>.jsonl`
([session paths][inventive-paths]; [pixelpaw codex-trace][codex-trace]). This is
**date-partitioned**, unlike Claude's flat `<projects>/<slug>/<sid>.jsonl`.

Two ways to resolve a session's transcript path:
1. **Best:** the hook stdin payload includes **`transcript_path`** directly
   ([hooks reference][hooks-ref]) — have the registry shim (#1) record it into the
   registry file, then the viewer reads it straight from there. This side-steps
   any path-derivation guessing.
2. **Fallback:** glob `~/.codex/sessions/**/rollout-*-<uuid>.jsonl` for the
   session id. (The Claude `slug`-from-cwd scheme in `transcript_path()` does
   **not** apply to Codex and must be replaced.)

**Schema.** The rollout format is a line-per-event envelope
`{"timestamp":…, "type":…, "payload":{…}}` ([reverse-engineering write-up][rollout-re];
[rollout persistence deep-dive][deepwiki-rollout]). Relevant line types:

| Line | Shape (abbreviated) | Maps to |
|---|---|---|
| session meta | `type:"session_meta"`, `payload:{model_provider, cli_version, …}` | dropped (meta) |
| user/assistant msg | `type:"response_item"`, `payload:{type:"message", role:"user\|assistant\|developer", content:[{type:"input_text\|output_text","text":…}]}` | the transcript text |
| tool call | `type:"response_item"`, `payload:{type:"function_call", name, arguments, call_id}` | collapse to `⚙ <name>` |
| tool result | `type:"response_item"`, `payload:{type:"function_call_output", call_id, output}` | collapse to `⚙ result` |
| event | `type:"event_msg"`, `payload:{type:"agent_message\|task_started\|…"}` | dropped |

**What to rewrite.** `server.py`'s `_clean_message()` is hard-coded to Claude's
schema (`obj["type"] in ("user","assistant")`, `message.content` blocks of
`text`/`tool_use`/`tool_result`). For Codex, write a sibling reader that:
- keys off `payload.type == "message"` and reads `payload.role`;
- concatenates `content[].text` where `content[].type` is `input_text` /
  `output_text`;
- collapses `function_call` → `⚙ <name>` and `function_call_output` → `⚙ result`
  (matching by `call_id`, not nesting — per the write-up);
- drops `session_meta` / `event_msg` / reasoning lines.

The rest of the v4 gate (the `transcript-mirror.enabled` flag, the 403, the
bounded tail, the `since=` polling) is **agent-agnostic and reused**. **VERIFY**
the exact `content[].type` strings and role values against a real rollout file —
the format has multiple documented versions (≥0.44 / mid / 2025-08)
([codex-trace][codex-trace]).

---

### #5 — Command / skill packaging (`/comms`)  →  **AVAILABLE (two options)**

Codex exposes user-invokable commands two ways:

- **Custom prompts** — Markdown files in `~/.codex/prompts/*.md` surface as slash
  commands (e.g. `~/.codex/prompts/comms.md` → `/prompts:comms`), with front
  matter (`description`, `argument-hint`) and `$1..$9` / `$ARGUMENTS` placeholders
  ([custom prompts][custom-prompts]; [slash commands][slash-commands]). **Now
  deprecated in favor of Skills, but still functional.**
- **Skills** — the current recommended mechanism for reusable instructions Codex
  can invoke ([custom prompts][custom-prompts]).

**Recommendation.** Ship the existing `skill/SKILL.md` content as **both**: a
`~/.codex/prompts/comms.md` for an immediate `/prompts:comms` entry point (simple,
works today), and optionally a Codex Skill for the sanctioned path. The body
barely changes — it already documents thin `~/.codex/scripts/comms.sh <verb>`
wrappers; only the path prefix and command name differ. (See the scaffold's
`prompts/comms.md` stub.)

---

### #6 — Config install  →  **AVAILABLE, retarget to `~/.codex/`**

Codex hook/MCP config lives under **`~/.codex/`** (user) and project-scoped
`.codex/` in trusted repos:

- **Hooks:** `~/.codex/hooks.json` **or** `[hooks]` tables in `~/.codex/config.toml`
  ([hooks reference][hooks-ref]; [advanced config][advanced-config]). The
  `hooks.json` shape is **the same nested `{event:[{matcher,hooks:[{type,command,
  timeout,…}]}]}` structure as Claude's `settings.json` hooks block** — so
  `install/hooks.json` ports with only the matcher/command edits from #2.
- **MCP servers** (if you also add an MCP bridge, #7): `[mcp_servers]` tables in
  `~/.codex/config.toml`, or `codex mcp add …` ([MCP config][mcp-config]).

**`install.sh` changes** (all mechanical): target `${CODEX_DIR:-~/.codex}` instead
of `~/.claude`; merge into **`~/.codex/hooks.json`** (a dedicated file — cleaner
than TOML-merging `config.toml`, and the JSON merge logic in the current
`install.sh` transfers directly); copy `comms.sh` → `~/.codex/scripts/`, the
viewer → `~/.codex/scripts/comms-viewer/`, and the command → `~/.codex/prompts/`
(and/or a skill dir). Keep the jq-validated atomic-replace + timestamped-backup
flow verbatim. Note Codex's **hook trust model**: non-managed hooks require
explicit review/trust before they run ([hooks reference][hooks-ref];
[deepwiki][deepwiki-hooks]) — the installer should print a one-line notice that
the user must approve the hooks in Codex.

---

## 7. Is an MCP-server bridge the right path? — **No, hooks-first; MCP is complementary**

Codex is heavily MCP-oriented, so an MCP bridge (expose comms as MCP tools /
resources) is worth evaluating deliberately. Verdict:

- **The make-or-break points (#2 event hooks, #3 context injection) are solved by
  native hooks**, including the exact `additionalContext` and `Stop`-block
  contracts the core relies on. An MCP bridge is **not required** and would in
  fact be *worse* for the automatic paths: MCP tools are **model-invoked** (the
  agent must decide to call them), so pre-edit overlap warnings, per-turn
  injection, and stopping-point steers — which must fire deterministically at
  lifecycle boundaries — cannot be guaranteed through MCP alone. Hooks fire
  unconditionally; MCP tools fire only if the model chooses to. For a coordination
  bus, that difference is decisive.
- **Where MCP genuinely helps (optional add-on):** exposing the *user verbs* as
  callable tools — `comms_status`, `comms_say`, `comms_dm`, `comms_who`, `comms_log`
  — so the agent can query/post to the bus mid-task without a shell round-trip, and
  serving the roster as an MCP **resource**. This is a nice ergonomic layer *on top
  of* the hook-driven core, not a replacement for it.

> **Recommended integration:** **hooks-first, mirroring the Claude architecture**,
> plus a **session-registry shim** for #1. Add a **thin optional MCP server** later
> that shells the same `comms.sh` verbs as tools/resources.

---

## 8. Minimum viable fork (MVF) path

Ordered so you get a usable tool fast and defer the fiddly parts:

**Stage 0 — Reuse the core untouched.** Copy `bin/comms.sh`, `viewer/`,
`skill/SKILL.md` as-is. Everything room/bus/overlap/viewer works the moment the
registry exists.

**Stage 1 — Registry shim (unblocks the roster, #1).** Write a tiny hook script
(see `forks/codex/session-registry-shim.sh`) wired to `SessionStart` /
`UserPromptSubmit` / `Stop` / `SessionEnd` that writes/updates/deletes
`$COMMS_SESSIONS_DIR/<pid>.json` in the exact shape the core reads. **Verify the
`$PPID`-as-Codex-PID assumption first** (log it); if it's wrong, switch to
session-id-keyed files + an `updatedAt` freshness liveness flag behind an env
toggle. At the end of Stage 1 you have **`/comms status` / `who` / `say` / `dm` +
the viewer roster** working.

**Stage 2 — Automatic hooks (#2/#3).** Port `install/hooks.json` → Codex hook
config with the tool-name remap (`apply_patch` for edits, the verified shell-tool
name for Bash) and wire `hook-inject` (`UserPromptSubmit`), `hook-join`
(`SessionStart`), `hook-leave` (`SessionEnd`), `hook-stop` (`Stop`). Fix the one
real code change: `hook-touch`/`hook-warn` must parse affected paths out of the
`apply_patch` payload instead of `.tool_input.file_path`. Now overlap warnings,
per-turn injection, and operator steers work automatically.

**Stage 3 — Deploy coordination (v3).** Wire `hook-bash-pre/post` to
`PreToolUse`/`PostToolUse` on the shell tool. Logic is unchanged; only the matcher
name differs.

**Stage 4 — Transcript mirror (v4).** Add the Codex rollout reader
(`forks/codex/codex_transcript_reader.py`) and record `transcript_path` from the
hook payload into the registry so the viewer resolves it without path guessing.

**Stage 5 — Packaging & install.** `~/.codex/prompts/comms.md` (and/or Skill) +
the retargeted `install.sh`.

**Degraded fallback if hooks turn out unusable on your Codex build:** the tool
still functions as **manual `/comms` verbs + the live viewer** (Stages 0–1 only) —
the operator and agents post/read the bus by hand, and the viewer shows the
roster. You lose *automatic* overlap warnings and injection, but the coordination
bus and console remain fully usable. This is the true floor.

---

## 9. Open questions to resolve locally (the VERIFY list)

1. **Shell-tool matcher name** — is it `Bash`, `exec_command`, `shell`, or
   `local_shell`? (Log `tool_name` from a `PreToolUse` hook.)
2. **`apply_patch` `tool_input` shape** — how are affected file paths encoded?
   (Determines the `hook-touch`/`hook-warn` parser.)
3. **PID availability** — does any hook payload carry a pid? Is `$PPID` the Codex
   process or an intervening shell? (Determines whether the registry can stay
   pid-keyed + `kill -0`, or must go freshness-based.)
4. **`SessionEnd` reliability** — does it fire on crash / kill, and within the
   ~1 s budget? (Determines how hard `gc` has to lean on `kill -0` reaping.)
5. **Rollout `content[].type` / `role` values** across Codex versions
   (`input_text`/`output_text`? `user`/`assistant`/`developer`?).
6. **Hook trust prompts** — what exactly must the user approve post-install, and
   can it be scripted/`bypass_hook_trust`? ([hooks reference][hooks-ref])

---

## Sources

- [Codex Hooks reference (learn.chatgpt.com / developers.openai.com)][hooks-ref]
- [Hooks System — DeepWiki (openai/codex)][deepwiki-hooks]
- [Advanced Configuration — developers.openai.com][advanced-config]
- [MCP Server Configuration — DeepWiki (openai/codex)][mcp-config]
- [Custom Prompts — developers.openai.com][custom-prompts]
- [Slash commands in Codex CLI — developers.openai.com][slash-commands]
- [Config file locations (~/.codex) — Inventive HQ][inventive-paths]
- [Resume a Codex CLI session — Inventive HQ][resume-kb]
- [PixelPaw-Labs/codex-trace — session JSONL viewer][codex-trace]
- [Reverse engineering Codex CLI rollout traces — dev.to/milkoor][rollout-re]
- [Rollout Persistence and Replay — DeepWiki (openai/codex)][deepwiki-rollout]

[hooks-ref]: https://learn.chatgpt.com/docs/hooks
[deepwiki-hooks]: https://deepwiki.com/openai/codex/3.11-hooks-system
[advanced-config]: https://developers.openai.com/codex/config-advanced
[mcp-config]: https://deepwiki.com/openai/codex/6.1-mcp-server-configuration
[custom-prompts]: https://developers.openai.com/codex/custom-prompts
[slash-commands]: https://developers.openai.com/codex/guides/slash-commands/
[inventive-paths]: https://inventivehq.com/knowledge-base/openai/where-configuration-files-are-stored
[resume-kb]: https://inventivehq.com/knowledge-base/openai/how-to-resume-sessions
[codex-trace]: https://github.com/PixelPaw-Labs/codex-trace
[rollout-re]: https://dev.to/milkoor/reverse-engineering-codex-cli-rollout-traces-3b9b
[deepwiki-rollout]: https://deepwiki.com/openai/codex/3.5.2-rollout-persistence-and-replay
