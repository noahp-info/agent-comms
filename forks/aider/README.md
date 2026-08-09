# agent-comms — Aider fork scaffold

> ## ⚠️ UNTESTED — SKELETON ONLY
>
> **None of the scripts in this directory have been run against a real Aider
> install. They have not been tested at all.** They are labeled skeletons to give
> a forker a concrete starting shape, not a working product. There are no test
> claims here because nothing has been tested. Expect to debug every file. Read
> the design rationale and honest capability verdicts in
> [`../../docs/porting/aider.md`](../../docs/porting/aider.md) **first** — it
> explains what is portable, what degrades, and what is outright blocked on
> Aider.

## What this is

Stock terminal **Aider** has no hook/plugin/event API, no session registry, no
per-turn context-injection channel, and no MCP client (see the porting guide).
What it *does* have is an attributed **git-commit-per-edit** stream and a
markdown **chat history file**. This scaffold turns those into inputs for the
*unchanged* agent-comms core (the JSONL bus, overlap math, verbs, and viewer).

The integration is a **launcher wrapper** (there are no hooks to install), plus a
**git-commit watcher** that feeds the core's existing `hook-touch` engine.

## Files

| File | Role | Status |
|---|---|---|
| `aider-comms` | Launcher wrapper: mints a session id, writes the registry file (Claude-Code shape, so the core reads it unchanged), fires `hook-join`, starts the watcher, `exec`s real `aider`, fires `hook-leave` + cleans up on exit. **This replaces the Claude Code hooks entirely.** | skeleton, untested |
| `git-commit-watcher.sh` | Per-session background poller: detects new `(aider)` commits, extracts changed files, synthesizes a hook payload per file, pipes into `comms.sh hook-touch`. This is the "after-file-edit" signal. | skeleton, untested |
| `aider-lint-hook.sh` | Optional alternative after-edit signal: a pass-through `--lint-cmd` wrapper that side-effects a touch/announce. Fires closer to the edit than commit-polling but only covers Aider-edited files and its stdout is seen by the LLM. | skeleton, untested |
| `aider.conf.yml.sample` | Sample `.aider.conf.yml` fragment (read-only CONVENTIONS.md, optional lint-cmd, per-session history file guidance). | sample |
| `CONVENTIONS.md` | Drop-in coding-conventions brief that teaches the model the `/run comms.sh …` verbs and how to treat `[agent-comms]` blocks. This is the degraded stand-in for push injection + the Skill. | sample |

## How the core is reused unchanged

- **Registry / liveness:** `aider-comms` writes `$COMMS_SESSIONS_DIR/<pid>.json`
  in the exact shape `bin/comms.sh` and `viewer/server.py` already parse
  (`{pid,sessionId,cwd,name,status,updatedAt}`), with `pid` = Aider's own pid so
  `kill -0` liveness works for free.
- **Touch stream / overlap / feed / viewer:** the watcher pipes synthetic
  payloads into the existing `hook-touch` subcommand; everything downstream (the
  overlap index, `say`/`dm`/`log`/`status`, the viewer's roster + feed) is the
  unmodified core.

## Setup sketch (UNTESTED)

```sh
# 1. Install the agent-comms core (comms.sh + viewer) as usual — see install/.
#    (Do NOT run the Claude Code settings.json merge; Aider has no hooks.)
# 2. Put this dir on PATH, or symlink the wrapper:
ln -s "$PWD/aider-comms" ~/bin/aider-comms
chmod +x aider-comms git-commit-watcher.sh aider-lint-hook.sh
# 3. Optionally drop CONVENTIONS.md into your repo and reference it in .aider.conf.yml.
# 4. Launch Aider THROUGH the wrapper (this is the whole integration):
aider-comms --model <model> <files...>
# 5. In another repo checkout, launch a second `aider-comms`, then:
comms.sh who        # should list both live Aider sessions
comms.sh watch      # retro viewer: roster + feed
```

## Known limitations (see the porting guide for the full, honest table)

- **No pre-edit warning.** Overlap is detected *post-commit* (after both sides
  already touched the file), never before the edit.
- **No automatic per-turn injection.** Messages flow *out* to `comms-inbox.md`,
  but Aider won't auto-re-read it — delivery is pull (`/run comms.sh log`) or a
  manual `/drop`+`/read`. The `CONVENTIONS.md` brief makes the pull habitual.
- **No Stop-hook steering / awaiting-input status, no automatic deploy
  detection.** Stock Aider exposes no turn-stop or pre-shell event.
- **Transcript mirror** needs a separate markdown reader (not included here) —
  see §3.4 of the porting guide.

Environment knobs honored by the core (set before launching): `COMMS_STATE_DIR`,
`COMMS_SESSIONS_DIR`, `COMMS_NAMES_FILE`, `COMMS_DISABLED`; viewer: `AC_SESSIONS_DIR`,
`AC_PROJECTS_DIR`. See [`../../SPEC.md`](../../SPEC.md).
