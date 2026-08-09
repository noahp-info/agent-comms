# Porting agent-comms to Aider

> ## ⚠️ UNTESTED — COMMUNITY STARTING POINT
>
> **Nothing in this document or the accompanying `forks/aider/` scaffold has been
> run against a real Aider install. It has not been tested at all.** It is a
> foundational research + design artifact to help someone *start* a fork, not a
> working integration. Every "should", "would", and "can" below is a hypothesis
> derived from Aider's public docs (cited inline), not an observed result. Expect
> to debug. Do not treat any of this as verified behavior, and do not ship it as
> if it were.
>
> The upstream agent-comms core targets **Claude Code**. Aider's architecture is
> substantially different (no rich hook API, no per-turn injection channel, no
> session registry), so a meaningful chunk of the value degrades or must be
> rebuilt. This guide is honest about exactly where.

---

## 1. What agent-comms is (and why the port is uneven)

agent-comms is a zero-daemon, per-repo inter-agent messenger for concurrent
**Claude Code** sessions. See [`SPEC.md`](../../SPEC.md) for the full contract.
It is built from two cleanly separable halves:

- An **agent-agnostic core**: an append-only JSONL message bus + rooms keyed by
  git repo, an overlap-detection algorithm, the whole retro AIM-style web viewer
  (`viewer/server.py` + `viewer/index.html`), and most of the verb logic in
  `bin/comms.sh` (`say`, `dm`, `log`, `status`, `who`, `room`, `mute`, `pause`,
  `gc`, `doctor`, the steer channel, deploy records, rotation).
- A thin **agent-specific adapter surface**: the six integration points where the
  core reaches into the *host agent* — its hooks, its session registry, its
  context-injection channel, and its transcript files.

The port is uneven because Claude Code exposes a first-class hook + injection +
registry + transcript API that agent-comms was designed around, and **Aider
exposes none of those as programmatic extension points**. Aider is a plain
terminal CLI with no hook/plugin/event system and (as of v0.86.x) no MCP client
(see §3.7). What Aider *does* give you — uniquely and usefully — is a
**git-commit-per-edit stream with author attribution** and a **markdown chat
history file**. The pragmatic fork leans entirely on those two signals plus a
**launcher wrapper**.

> Note: **AiderDesk** (a third-party Electron GUI, `hotovo/aider-desk`) *does*
> expose lifecycle hooks (`onPromptFinished`, `onToolCalled`, `onFileAdded`, …).
> If your users run AiderDesk rather than stock Aider, that is a far richer
> adapter surface and worth a separate investigation. This guide targets
> **stock terminal Aider**, which has no such hooks.
> Source: <https://github.com/hotovo/aider-desk>

---

## 2. Reusable as-is vs must-build

| Component | Verdict | Notes |
|---|---|---|
| JSONL bus + room model (`SPEC.md` "Room identity", "Message schema") | **Reuse unchanged** | Keyed by git repo root; Aider also runs inside a git repo. |
| Overlap-detection algorithm (`SPEC.md` "Overlap rule") | **Reuse unchanged** | Pure path math over the touch index. |
| `bin/comms.sh` user verbs (`say`, `dm`, `log`, `status`, `who`, `room`, `status-msg`, `mute`, `unmute`, `pause`, `resume`, `gc`, `doctor`, `steer`) | **Reuse ~unchanged** | They read/write the bus and the registry/cache; they don't call Claude-Code-specific APIs. The only coupling is how "my session id" is resolved (see §3.1). |
| The viewer (`viewer/server.py`, `viewer/index.html`, `serve.sh`, `remote.sh`) | **Reuse unchanged** | It reads the JSONL bus + the registry dir + the cwd-cache over HTTP. Point its `AC_SESSIONS_DIR` at the Aider registry (§3.1). The one exception is the **transcript reader** (§3.4). |
| `comms.sh` **hook subcommands** (`hook-touch`, `hook-warn`, `hook-inject`, `hook-join`, `hook-leave`, `hook-stop`, `hook-bash-pre/post`) | **Partially reusable as callable engines, but their triggers must be rebuilt** | Each expects a Claude Code hook JSON payload on stdin and is wired via `settings.json`. Aider fires none of these. A fork *synthesizes* the payloads from git-commit / file-watch / wrapper events and pipes them into the same subcommands (§3.2). Some (`hook-warn` pre-edit, `hook-inject` per-turn) have **no natural Aider trigger** and degrade — see below. |
| `install/hooks.json` + `install/install.sh`'s settings.json merge | **Must rebuild** | There is no `settings.json` to merge into. Aider config is `.aider.conf.yml` + a launcher wrapper (§3.6). |
| Liveness/roster registry writer | **Must build** | Aider writes no per-session registry (§3.1). |
| Transcript reader in `server.py` | **Must build a variant** | Aider's transcript is markdown, not Claude Code JSONL (§3.4). |

**One-line summary:** the *bus, rooms, overlap math, verbs, and viewer* port
cleanly; the *event triggers, the registry, the injection channel, and the
transcript reader* must be rebuilt or accepted as degraded.

---

## 3. The six adapter points, mapped for Aider

For each: what Aider maps to, evidence, and an honest verdict
(**PORTABLE** / **DEGRADED** / **BLOCKED**).

### 3.1 Liveness / roster — `{session_id, cwd, name, status}` per live session

**Claude Code baseline:** writes `~/.claude/sessions/<pid>.json` with
`{pid, sessionId, cwd, name, status, updatedAt}`; agent-comms reads that dir
(`COMMS_SESSIONS_DIR`, `AC_SESSIONS_DIR` in the viewer) and treats a session as
LIVE iff the file parses, its cwd resolves to the room, and `kill -0 <pid>`
succeeds (`SPEC.md` "Liveness / roster"; `bin/comms.sh:load_registry`/`live_roster`;
`viewer/server.py:roster`).

**Aider reality:** Aider is a plain CLI process. **It writes no session registry
and has no concept of a session id** that agent-comms can read. There is no
public documentation of any such file. (Aider persists only chat/input history
files — §3.4 — which are not a liveness signal.)

**Shim (proposed):** a **launcher wrapper** (`forks/aider/aider-comms`) that:
1. Generates a UUID `session_id` and picks a display name.
2. Writes `$COMMS_SESSIONS_DIR/<pid>.json` in the **exact Claude Code registry
   shape** the core already parses: `{"pid":N,"sessionId":"…","cwd":"…",
   "name":"…","status":"idle","updatedAt":<ms>}`.
3. `exec`s the real `aider "$@"` so the registry file's `pid` is Aider's own pid,
   making `kill -0 <pid>` liveness work for free.
4. On exit (trap), removes the registry file (belt-and-suspenders on top of the
   core's `gc`, which already reaps dead-pid entries).

Because the wrapper reuses the Claude Code registry schema, **`load_registry`,
`live_roster`, and the viewer's `/api/roster` work unchanged.** Also append a
`{session_id,name}` line to `COMMS_NAMES_FILE` so names resolve.

**Verdict: PORTABLE via a launcher wrapper.** The `status` field
(`busy`/`idle`) is the weak spot: Claude Code updates it per turn, but stock
Aider gives the wrapper no turn-boundary signal, so status is best-effort
(leave it `idle`, or have the git-commit watcher flip it to `busy` briefly
around a commit). Roster presence itself is solid.

### 3.2 Event hooks — start, before/after edit, each prompt, turn stop, session end, before shell

**Claude Code baseline:** native hooks fire `comms.sh hook-*` with a JSON payload
(`install/hooks.json`): `SessionStart→hook-join`, `PreToolUse Edit→hook-warn`,
`PostToolUse Edit→hook-touch`, `UserPromptSubmit→hook-inject`, `Stop→hook-stop`,
`SessionEnd→hook-leave`, `PreToolUse Bash→hook-bash-pre`,
`PostToolUse Bash→hook-bash-post`.

**Aider reality: stock Aider has no hook/plugin/event API at all.** There is no
`settings.json` equivalent that runs your command on lifecycle events. The only
command-execution surfaces Aider exposes are:
- `--lint-cmd` / `--auto-lint` (default **True**): runs *after* Aider edits files.
- `--test-cmd` / `--auto-test` (default **False**): runs *after* edits.
- `/run <cmd>` and `/test`: interactive, user-invoked; output is fed back to the LLM.
- `--load FILE`: runs `/commands` from a file **at launch only**.
- Git **auto-commit** (`--auto-commits`, default **True**): Aider commits after
  each successful edit, with attribution (`(aider)` appended to author/committer;
  optional `aider: ` message prefix; `Co-authored-by` trailer default on).

Sources: [Options reference](https://aider.chat/docs/config/options.html),
[Git integration](https://aider.chat/docs/git.html),
[MCP status / no hooks discussion](https://www.deployhq.com/guides/aider).

Mapping each required event:

| agent-comms event | Claude Code hook | Aider trigger | Verdict |
|---|---|---|---|
| **session start** | `SessionStart→hook-join` | Launcher wrapper: after writing the registry, pipe a synthetic payload into `comms.sh hook-join`. | **PORTABLE** (via wrapper) |
| **session end** | `SessionEnd→hook-leave` | Wrapper exit trap → `comms.sh hook-leave`. | **PORTABLE** (via wrapper) |
| **after file edit** | `PostToolUse Edit→hook-touch` | **Git-commit watcher**: poll `git log` for new commits, filter to Aider-authored ones (author name ends with `(aider)`), read `git show --name-only`, and for each changed file synthesize `{"session_id","cwd","tool_input":{"file_path"}}` and pipe into `comms.sh hook-touch`. Alternatively/additionally a filesystem watcher (fswatch/inotify) on the working tree. | **DEGRADED** — works, but the signal is **post-commit**, i.e. slightly *after* the edit is already written and committed, not the sub-second post-write of Claude Code. |
| **before file edit** | `PreToolUse Edit→hook-warn` | **No trigger exists.** Aider has no before-edit event, and by the time a commit appears the edit is already on disk. A filesystem watcher can fire on *save* (a hair earlier than commit) but still after the bytes are written. | **BLOCKED for true pre-edit interception; DEGRADES to post-hoc overlap detection.** You learn about a collision *after* both sides have touched the file (via the touch stream + injected warnings), not before. This is the single biggest capability loss. |
| **each prompt** | `UserPromptSubmit→hook-inject` | **No per-turn hook.** See §3.3 — injection has no automatic channel. | **BLOCKED (automatic); DEGRADES to manual `/run` pull or a re-`/read`.** |
| **turn stop** | `Stop→hook-stop` (awaiting-input status + steer delivery) | **No turn-stop event** in stock Aider. Could be *approximated* by the git-commit watcher going quiet, but there is no reliable "assistant finished a turn" signal. | **BLOCKED / crude approximation.** Operator steer-at-stop delivery (`SPEC.md` v2) does not work automatically. |
| **before a shell command** | `PreToolUse Bash→hook-bash-pre/post` (deploy detection) | Aider runs shell only via user-invoked `/run` (and lint/test cmds). No pre-exec hook. Deploy-shaped commands a user runs *outside* Aider are invisible. If you route deploys through a wrapped `/run` script you could re-add this, but it's not automatic. | **BLOCKED (automatic deploy detection).** |

**Bottom line for hooks:** the **lifecycle bookends (start/end)** and the
**after-edit touch stream** are recoverable (wrapper + git-commit watcher). The
**pre-edit warning, per-turn injection, turn-stop, and Bash/deploy detection**
have no stock Aider trigger and are blocked or degrade to post-hoc / manual.

> **A cleaner "after-edit" alternative to git-watching:** set `--lint-cmd` to a
> small pass-through script (`forks/aider/aider-lint-hook.sh`) that runs your real
> linter *and* side-effects a `comms.sh hook-touch`/`say --files` for the changed
> files. `auto-lint` is on by default and runs right after each edit, so this
> fires closer to the edit than a commit poll — but its stdout is fed back to the
> LLM, so it must stay quiet/pass-through, and it only covers files Aider edited
> (not `/run`-driven or manual edits). Treat it as an option to evaluate, not a
> recommendation, since it hijacks a feature for a side effect.

### 3.3 Context injection — inject text into Aider's context each turn

**Claude Code baseline:** `hook-inject` (UserPromptSubmit) returns
`additionalContext` that is spliced into the model's context **every turn**,
delivering relevant DMs/broadcasts/overlap warnings/steers (`SPEC.md`
"hook-inject").

**Aider reality:** **Aider has no per-turn programmatic injection hook.** The
closest primitives are read-only context files:
- `--read FILE` / `/read` / `read-only:` in `.aider.conf.yml`, and the
  `CONVENTIONS.md` convention — all add a file to context as read-only.
  Sources: [conventions](https://aider.chat/docs/usage/conventions.html),
  [options reference](https://aider.chat/docs/config/options.html).

The critical limitation: **Aider does not reliably re-read files that change on
disk after they've been added.** External edits to an added/read file are not
auto-detected; the documented workaround is to restart Aider or drop-and-re-add
the file. Sources:
[issue #557 "Refresh files content"](https://github.com/paul-gauthier/aider/issues/557),
[issue #3007](https://github.com/Aider-AI/aider/issues/3007),
[FAQ](https://aider.chat/docs/faq.html).

So a **watched, auto-updated `comms-inbox.md` added via `--read` does NOT achieve
per-turn injection** — Aider caches the file's content at add time and won't pick
up the watcher's updates without a manual re-read. Verdict on the "watched read
file" idea: **it approximates *initial* context, not *per-turn* delivery.**

**Degraded paths that actually work:**
1. **On-demand pull via `/run`.** A `comms-inbox.md` (or direct
   `/run comms.sh log`) can be pulled into context whenever the user — or the
   model, if instructed — runs `/run cat comms-inbox.md` (or `/run comms.sh log`).
   `/run` output *is* fed to the LLM. A `CONVENTIONS.md` line like *"before
   starting shared-file work, run `/run comms.sh status` and heed any
   `[agent-comms]` block"* makes this semi-automatic behaviorally.
2. **Manual re-read** of a watcher-maintained file: `/drop comms-inbox.md` then
   `/read comms-inbox.md` forces a refresh.
3. **Startup-only injection** via `--read comms-inbox.md` (fresh at launch) or
   `--message`/`--load` for a one-shot brief.

**Verdict: BLOCKED for automatic per-turn injection; DEGRADES to
`/run`-pull + manual re-read, made behaviorally reliable by a CONVENTIONS.md
instruction.** This is the second-biggest capability loss after the pre-edit
warning: agent-comms' "smart context injection" becomes pull, not push.

### 3.4 Transcript access (v4 mirror)

**Claude Code baseline:** the v4 mirror reads
`<projects>/<slug>/<sid>.jsonl` (Claude Code's per-session JSONL transcript) and
renders user/assistant turns, collapsing tool calls (`SPEC.md` v4;
`viewer/server.py:transcript_path` / `render_transcript_record`, which parse the
Claude Code JSONL schema — `type: user|assistant`, `tool_use`).

**Aider reality:** Aider writes a human-readable **markdown** chat log:
- `.aider.chat.history.md` (default; `--chat-history-file`) — the full
  conversation, editable markdown; also used by `--restore-chat-history`.
- `.aider.input.history` (default; `--input-history-file`) — raw user inputs.

Sources: [options reference](https://aider.chat/docs/config/options.html),
[history file discussion](https://github.com/Aider-AI/aider/issues/2684),
[HISTORY / usage](https://aider.chat/docs/faq.html). These files live in the
repo working dir by default (configurable/relocatable via the flags or
`AIDER_CHAT_HISTORY_FILE` / `AIDER_INPUT_HISTORY_FILE`).

**Reader approach:** replace `server.py`'s JSONL parser with a **markdown
reader** for `.aider.chat.history.md`. The file uses markdown conventions
(headers/blockquotes to separate user vs assistant turns) rather than a strict
schema, so the parser is heuristic: split on turn delimiters, tag user vs
assistant, tail the last ~256 KB for the initial load and read from a byte
`since` on polls (same bounded-tail contract as the JSONL reader). Path
resolution changes too: instead of `<projects>/<slug>/<sid>.jsonl`, resolve the
session's **cwd** (from the registry the wrapper writes, §3.1) and read
`<cwd>/.aider.chat.history.md` — or, better, have the wrapper set
`--chat-history-file` to a per-session path it records in the registry, so
concurrent Aider sessions in one repo don't collide on one history file.

**Verdict: DEGRADED but workable.** Mirroring is achievable, but (a) the parser
is heuristic (markdown, not a stable schema — expect breakage across Aider
versions) and (b) the default single shared history file per repo means the
wrapper should hand each session its own `--chat-history-file` for the mirror to
attribute turns to the right buddy.

### 3.5 Command / skill packaging — how `/comms` is exposed

**Claude Code baseline:** a Skill (`skill/SKILL.md`) exposes `/comms <verb>`,
each a thin `~/.claude/scripts/comms.sh <verb>` call.

**Aider reality:** Aider has no skill/slash-command plugin system, but two clean
options exist:
1. **Inside an Aider session:** `/run comms.sh <verb>` — e.g.
   `/run comms.sh status`, `/run comms.sh say "starting billing refactor"`.
   `/run` executes the shell command and feeds its output back to the LLM, so the
   roster/log actually lands in context. This is the closest analog to the Skill.
2. **From the operator's own shell** (outside Aider): a plain `comms` alias/symlink
   to `comms.sh` — identical to how a human uses agent-comms today, and the
   channel for operator-only verbs like `steer`.

A `CONVENTIONS.md` snippet documenting the `/run comms.sh …` verbs (shipped in
the scaffold) is the practical substitute for the Skill's autoloading.

**Verdict: PORTABLE (degraded ergonomics).** Full verb set is reachable via
`/run`; there's just no autoloaded slash command or trigger-phrase matching.

### 3.6 Config install — `.aider.conf.yml` + wrapper; adapt install.sh

**Claude Code baseline:** `install.sh` copies scripts + jq-merges `hooks.json`
into `~/.claude/settings.json` (`SPEC.md` "Install").

**Aider reality:** there is no `settings.json` and no hooks to merge. The Aider
installer must instead:
1. Copy the core (`comms.sh`, `viewer/`) into place (unchanged).
2. Install the **launcher wrapper** (`aider-comms`) onto `PATH` (this replaces
   the hooks entirely — it is the integration).
3. Install the **git-commit watcher** (started by the wrapper).
4. Optionally write/merge a repo-root or `~/.aider.conf.yml` with:
   ```yaml
   # agent-comms (Aider fork) — see forks/aider/aider.conf.yml.sample
   read: [CONVENTIONS.md]        # includes the comms usage brief
   # lint-cmd: "python foo && aider-lint-hook.sh"   # optional after-edit signal
   ```
5. **Not** touch `~/.claude/` at all.

Config precedence for `.aider.conf.yml`: home dir, then git repo root, then cwd
(later wins). Source:
[YAML config](https://aider.chat/docs/config/aider_conf.html).

**Verdict: PORTABLE (rewritten).** The install is simpler (no settings merge) but
the wrapper-on-PATH step is load-bearing and users must actually launch via the
wrapper (`aider-comms`) instead of `aider`.

### 3.7 (Aside) MCP

Not one of the six, but worth recording: **stock Aider has no MCP client as of
v0.86.x** (open RFC [#4506], closed exploratory PR [#3937]); its nearest
equivalents are `/web`, `/run`, `/read-only`. So an MCP-based integration path is
not available in stock Aider today. Source:
[MCP status](https://www.deployhq.com/guides/aider).

---

## 4. Recommended integration: git-commit-watcher + wrapper + watched context file

The pragmatic architecture, in dependency order:

```
                        ┌─────────────────────────────────────────┐
   user runs  ─────────▶│  aider-comms  (launcher wrapper)         │
   `aider-comms …`      │  1. mint session_id, write registry file │
                        │  2. append name to COMMS_NAMES_FILE       │
                        │  3. comms.sh hook-join                    │
                        │  4. start git-commit-watcher (bg)         │
                        │  5. exec aider --chat-history-file <p> …  │
                        │  6. on exit: hook-leave + rm registry     │
                        └───────────────┬─────────────────────────┘
                                        │ pid = aider's pid  → kill -0 liveness
                                        ▼
   ┌──────────────────────────────────────────────────────────────┐
   │  git-commit-watcher.sh (per session)                          │
   │  poll `git log` → new (aider) commits → `git show --name-only`│
   │  → synth {session_id,cwd,tool_input.file_path} per file       │
   │  → comms.sh hook-touch   (feeds the SAME touch index/overlap) │
   └──────────────────────────────────────────────────────────────┘

   context OUT (degraded):  comms.sh writes bus  →  comms-inbox.md (watcher-maintained)
                            →  user/model pulls via `/run comms.sh log` or re-`/read`
```

Why this shape:
- The **wrapper** is the only place Aider gives you deterministic
  start/end/pid signals, so liveness, join, leave, and per-session history all
  hang off it.
- The **git-commit watcher** turns Aider's *strongest unique signal* (attributed
  commit-per-edit) into the core's existing touch stream, so **overlap detection,
  the feed, and the viewer all work with zero core changes** — just later
  (post-commit) than Claude Code.
- Context flows **out** to a watched `comms-inbox.md`, but because Aider won't
  auto-re-read it, delivery is **pull** (`/run`) not **push**. A `CONVENTIONS.md`
  instruction makes the pull habitual.

### What is portable / degraded / blocked (summary)

| Capability | Status on Aider |
|---|---|
| Message bus, rooms, feed, `say`/`dm`/`log`/`status` | **PORTABLE** (core unchanged) |
| Presence / roster / liveness | **PORTABLE** via launcher wrapper |
| Session join/leave events | **PORTABLE** via wrapper |
| After-edit file tracking (touch stream) | **DEGRADED** — post-commit, not post-write; misses non-commit edits |
| Overlap detection | **DEGRADED** — post-hoc (after both committed), not pre-edit |
| Pre-edit overlap **warning** (block-the-moment) | **BLOCKED** — no before-edit trigger |
| Per-turn context injection ("smart injection") | **BLOCKED (auto)** → **DEGRADES** to `/run` pull + manual re-`/read` |
| Operator steer-at-stop / awaiting-input status | **BLOCKED** — no turn-stop event |
| Deploy/merge detection (Bash hooks) | **BLOCKED (auto)** — no pre-shell hook; only via wrapped `/run` |
| The retro viewer (roster + feed + IM windows) | **PORTABLE** (point `AC_SESSIONS_DIR` at the wrapper's registry) |
| Transcript mirror (v4) | **DEGRADED** — heuristic markdown reader over `.aider.chat.history.md` |
| `/comms` command | **PORTABLE (degraded ergonomics)** via `/run comms.sh …` |
| Config install | **PORTABLE (rewritten)** — wrapper on PATH + `.aider.conf.yml`, no settings.json |

**Net:** you keep the whole *awareness* layer (who's here, what they touched, the
feed, the viewer) and lose most of the *just-in-time interception* layer
(pre-edit warnings, push injection, stop-based steering, deploy warnings). It
becomes a strong **post-hoc coordination + presence** tool rather than a
real-time collision *preventer*.

---

## 5. Minimum viable fork (MVF) path

The smallest thing that delivers real value, in order — each step is independently useful:

1. **Wrapper + registry + join/leave (presence).** Ship `aider-comms`. Now
   `comms.sh status`/`who` and the viewer show live Aider sessions in the repo.
   *(Delivers the roster — the single highest-value, lowest-risk piece.)*
2. **Git-commit watcher → touch stream (awareness).** Wire the watcher to
   `hook-touch`. Now the feed and viewer show who touched what; overlap records
   appear post-hoc. *(Delivers shared situational awareness.)*
3. **`/run comms.sh …` + CONVENTIONS.md brief (manual coordination + pull
   injection).** Document the verbs; agents/operators `say`/`dm`/`log` by hand
   and pull the inbox. *(Delivers deliberate coordination.)*
4. **Viewer wiring.** Set `AC_SESSIONS_DIR`/`AC_PROJECTS_DIR`; confirm roster +
   feed render. *(Delivers the console — mostly free once 1–2 land.)*
5. **(Stretch) Transcript mirror.** Add the markdown reader for
   `.aider.chat.history.md`. *(Highest effort, most version-fragile — do last.)*

Explicitly **out of scope** for an MVF (no viable stock-Aider trigger): pre-edit
warnings, automatic per-turn push injection, Stop-hook steering/awaiting-input,
and automatic deploy detection. Attempt these only if you move to AiderDesk
(§1) or patch Aider itself.

---

## 6. Concrete next steps for a forker

1. Read the scaffold in [`../../forks/aider/`](../../forks/aider/) — it contains
   labeled, **untested** skeletons for the wrapper, the git-commit watcher, the
   lint-hook alternative, a sample `.aider.conf.yml`, and a `CONVENTIONS.md` brief.
2. Stand up steps 1–2 of the MVF against a throwaway repo with two `aider-comms`
   sessions; verify the registry files appear and `comms.sh who` lists both.
3. Make one Aider edit in each; confirm `(aider)` commits appear and the watcher
   emits `hook-touch` (check `comms.sh log` and `touches/<sid>.tsv`).
4. Only then decide whether the degraded injection/warning story is acceptable
   for your users, or whether AiderDesk / an Aider patch is warranted.

---

## Sources

- Aider options reference — <https://aider.chat/docs/config/options.html>
- Aider YAML config (`.aider.conf.yml`) — <https://aider.chat/docs/config/aider_conf.html>
- Aider `.env` config — <https://aider.chat/docs/config/dotenv.html>
- Aider git integration & commit attribution — <https://aider.chat/docs/git.html>
- Aider conventions / `CONVENTIONS.md` / `--read` — <https://aider.chat/docs/usage/conventions.html>
- Aider FAQ — <https://aider.chat/docs/faq.html>
- Aider tips — <https://aider.chat/docs/usage/tips.html>
- "How to Use Aider in 2026" (MCP status: no native MCP as of v0.86.x; RFC #4506; no hooks) — <https://www.deployhq.com/guides/aider>
- External-change refresh limitation — <https://github.com/paul-gauthier/aider/issues/557> and <https://github.com/Aider-AI/aider/issues/3007>
- History-file location/behavior — <https://github.com/Aider-AI/aider/issues/2684>
- AiderDesk (richer hooks, third-party GUI) — <https://github.com/hotovo/aider-desk>
- agent-comms contract — [`SPEC.md`](../../SPEC.md); engine [`bin/comms.sh`](../../bin/comms.sh); viewer [`viewer/server.py`](../../viewer/server.py)

*All Aider behavior above is from documentation, not from running the fork. Verify against your Aider version before relying on any of it.*
