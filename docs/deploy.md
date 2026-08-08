# Deploy / merge coordination (v3)

v1 warned when two live sessions were about to edit the same file. But the most
expensive collisions in a shared repo don't happen at the editor — they happen at
the **deploy**: two sessions pushing the same branch, merging the same PR, or
running `terraform apply` against the same state within seconds of each other.
Those all run through the **Bash** tool, which v1/v2 never watched.

v3 adds two Bash-wired hook subcommands so the bus learns about merges, pushes,
PR merges, Terraform/OpenTofu applies, and deploy scripts, and a session about to
act on a target another live session is *mid-deploy on* gets a just-in-time
warning. The warning is **advisory** — it names the collision and lets the
session and the human operator decide. It **never blocks** the command.

The exact settings.json blocks that wire these subcommands live in
[`../install/hooks.json`](../install/hooks.json); how `install.sh` merges them is
covered under [Install wiring](#install-wiring) at the end of this document.
General hook rules (exit-0-on-every-failure, `COMMS_*` overrides, non-git no-op)
are the same as every other hook — see [`hooks.md`](hooks.md).

---

## The two Bash hooks

| | `hook-bash-pre` | `hook-bash-post` |
|---|---|---|
| **Event** | `PreToolUse` | `PostToolUse` |
| **Matcher** | `Bash` | `Bash` |
| **Mode** | **sync** (can inject the warning before the command runs) | **async** (nothing to say to the session; must not add latency) |
| **Timeout** | 5 s (backstop; real budget is sub-millisecond on the reject path) | 10 s |
| **Command** | `$HOME/.claude/scripts/comms.sh hook-bash-pre` | `$HOME/.claude/scripts/comms.sh hook-bash-post` |
| **Stdin field consumed** | `.tool_input.command` (plus `.session_id`, `.cwd`) | `.tool_input.command` (plus `.session_id`, `.cwd`) |

`hook-bash-pre` **only ever parses the command string.** It never executes it.
The Bash tool itself runs the command; the hook just reads the text of what is
about to run and, on a deploy match, records a `start` and (maybe) warns.
`hook-bash-post` fires after the Bash tool has finished the command and records
the matching `end`.

> **The hooks never run your deploy.** There is no path in either subcommand that
> shells out to `git push`, `terraform apply`, a deploy script, or anything else
> from the parsed command. Detection is pure string inspection of
> `.tool_input.command`.

---

## What is detected — the deploy allowlist

Matching is **conservative**: only clear, well-known deploy shapes match. The
command string is split on `&&` and `;` so a chained command
(`cd infra && terraform apply`) is scanned segment by segment. Anything that
doesn't match a row below is a **non-deploy** command and is fast-rejected (see
[Fast-reject guarantee](#fast-reject-guarantee)).

| Command shape | `action` | `target` extracted |
|---|---|---|
| `git push [remote] [branch]` | `push` | the pushed branch (or the current branch when the branch is implicit); `dev` / `main` are emphasized as high-stakes targets |
| `git merge <ref>` | `merge` | the **current** branch — i.e. the branch being merged *into* |
| `gh pr merge [N] [--base B]` | `pr-merge` | the base branch `B` from `--base`, else the repo's default branch |
| `terraform apply` / `tofu apply` | `apply` | the workspace hint from `-var-file=<x>`, `-chdir=<dir>`, or the cwd basename; labelled `prod` when a var-file / profile / dir clearly says so, otherwise `terraform:<hint>` |
| `scripts/deploy*`, `./deploy*`, `npm run deploy*`, `make deploy*` | `script` | the script or make/npm target token |

Because the warning is only advisory, **best-effort** is the contract. A false
positive (a `deploy`-named script that isn't really a deploy) costs at most one
advisory line; a false negative (an exotic deploy shape that didn't match) simply
means no warning that time. Neither ever blocks a command or corrupts state.

### How target extraction works

The point of the target is to answer one question: *"are two sessions aiming at
the same thing right now?"* So the extracted target is **normalized** before it
is compared or stored:

1. Pull the raw target token per the table above (branch name, base branch,
   workspace hint, or script/target token).
2. Trim surrounding whitespace and quotes, then **lowercase** it — so `Dev`,
   `dev`, and `refs/heads/dev` collapse toward the same key and `main` vs `MAIN`
   never slip past each other.
3. For Terraform, derive the hint from the strongest available signal in this
   order: an explicit `-var-file=<x>` (e.g. `prod.tfvars` → `prod`), then
   `-chdir=<dir>`, then the cwd basename; when a var-file / profile / directory
   clearly denotes production the target is labelled `prod`, otherwise it is
   `terraform:<hint>` so a bare apply is never confused with a branch push.
4. The normalized target string is hashed; the hash is the filename of the
   in-progress marker (`deploys/<target-hash>.jsonl`) so any two sessions aiming
   at the same normalized target land on the same marker file regardless of how
   they spelled the command.

Extraction is deliberately forgiving. If the shape is recognizable but the exact
target can't be pinned down, a coarse target (e.g. the current branch, or
`terraform:<cwd>`) is still better than none for the "same thing right now" check.

---

## The start / end interval and the concurrent-warn model

Every matched deploy is bracketed by two records with the **same** `action` and
`target`:

- **start** — written by `hook-bash-pre`, *before* the command runs. It is
  appended to the feed (`kind:"deploy"`, `phase:"start"`) **and** to a per-target
  in-progress marker `deploys/<target-hash>.jsonl`.
- **end** — written by `hook-bash-post`, *after* the Bash tool reports the
  command finished. It appends a `kind:"deploy"`, `phase:"end"` record that closes
  this session's open `start` for that target.

Because the Bash tool blocks until the command completes, **start → end brackets
the real in-progress window** — which for `terraform apply` is exactly the state-
lock interval, and for a push/merge is the window during which the remote ref is
being moved. That is precisely the interval during which a second session must not
race in.

### The concurrent warning

On a matched `start`, `hook-bash-pre` checks the target's marker for an **open**
deploy from **another live session**: a `start` with no matching `end`, younger
than **30 minutes**, whose session is still live (registry entry parses + cwd
resolves to this room + `kill -0` succeeds). If it finds one, it emits a warning
that names:

- the other session (and its branch),
- the `action` and `target` about to collide,
- how long ago the other session's deploy started.

The warning is wrapped in the **v1 not-authorization banner** (the same banner as
`hook-warn` — this is coordination signal from another automated session, *not*
operator authorization; see [`hooks.md`](hooks.md#injected-text-is-never-operator-authorization)).

No warning is emitted when the targets differ, when the other session's start has
already been `end`ed, when the other start is older than 30 min, or when the other
session is dead. **Warn dedup:** at most one warning per `(target, other-sid)` per
**5 minutes**, so a burst of same-target commands doesn't spam the session.

### `deploy` message schema

```json
{"v":1,"ts":<ms>,"room":"...","session_id":"...","name":"...","pid":<n>,
 "branch":"...","worktree":"...","kind":"deploy",
 "action":"push|merge|pr-merge|apply|script",
 "target":"<normalized>","phase":"start|end","cmd":"<command, ≤200 chars>"}
```

`deploy` records are surfaced in the feed and the viewer, but they are **not**
added to `hook-inject`'s overlap matching. The targeted PreToolUse warning is the
just-in-time signal; the feed and viewer are the awareness surface. A session with
an open `start` (no matching `end`) is shown as **deploying** in the roster/viewer.

In-progress markers are garbage-collected the same way touches are: an entry is
dropped once it has been `end`ed, is older than 30 min, or belongs to a session
that is no longer live.

---

## Warn-only / advisory — it never blocks

`hook-bash-pre` is a PreToolUse hook, and PreToolUse hooks *can* deny a tool
call. **This one never does.** It has exactly two possible outputs:

- **silence** (the overwhelming common case), or
- an `additionalContext` warning under the `PreToolUse` envelope:

  ```json
  {"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"<banner-wrapped concurrent-deploy warning>"}}
  ```

It emits **no** `permissionDecision`, no `deny`, no `block`. The command proceeds
regardless. This is intentional and load-bearing: agent-comms coordinates, it does
not gate. If two sessions genuinely must not both deploy, that is a decision for
the human operator — the warning exists so a session (and the operator watching
the feed/viewer) can *see* the collision and raise it, not so the tool can veto
it. A crashed, slow, or confused hook likewise can never stop a deploy, because
every failure path exits 0 with no output.

---

## Fast-reject guarantee

`PreToolUse` on `Bash` fires on **every single shell command** a session runs —
it is by far the hottest hook in the whole system. So the very first thing
`hook-bash-pre` does is decide, in a handful of plain string tests against
`.tool_input.command`, whether the command *could* be a deploy at all:

- A command that matches none of the allowlist shapes → **exit 0 immediately,
  silent, with ZERO room I/O.** No room directory is resolved or created, no
  marker file is written, no feed is read, the cwd→room cache isn't even
  consulted. The cost is the string tests and nothing else.
- Only a command that clears the string tests pays for room resolution, marker
  read/write, and the liveness scan.

The `deploy-fast-reject` scenario asserts this directly: after a plain,
non-deploy command runs through the hook, **no room dir and no marker exist** and
the hook's wall time is tiny. This is the guarantee that lets a Bash-wired hook
sit on the critical path of every command without taxing the session.

---

## Reading deploy events in the viewer

`deploy` records flow into the same feed the viewer already polls, so they appear
live (≤2 s) with no viewer changes required to *receive* them. In the viewer:

- **Feed line.** Each `start` / `end` shows as a distinct deploy line — who,
  the `action`, the `target`, and the phase — visually separable from ordinary
  say/touch chatter.
- **Roster status.** A session that currently holds an open `start` (a `start`
  with no matching `end`, still inside the 30-min window) is shown as
  **deploying** in the buddy list — the same surfacing slot the awaiting-input
  and idle states use.
- **Concurrent-warn trail.** When `hook-bash-pre` emits a concurrent-deploy
  warning it also leaves the collision visible on the feed, so the operator sees
  both sides of the race, not just the warned session's view.
- **Export / history.** Because `deploy` records are ordinary feed lines, they
  are included in `File → Save` / `GET /api/export` just like every other kind,
  giving an after-the-fact record of who deployed what and when.

From a shell you can read the same events without the viewer:

```
~/.claude/scripts/comms.sh log 50
```

deploy lines appear inline with the rest of the feed.

---

## Install wiring

`install/hooks.json` carries the two Bash matcher-groups as ready-to-append
fragments:

- **PreToolUse** gains a `{"matcher": "Bash", ...}` group running
  `hook-bash-pre` (sync, `timeout: 5`), *in addition to* the existing
  `Edit|Write|MultiEdit` warn group.
- **PostToolUse** gains a `{"matcher": "Bash", ...}` group running
  `hook-bash-post` (`async: true`, `timeout: 10`), *in addition to* the existing
  `Edit|Write|MultiEdit|NotebookEdit` touch group.

They are separate matcher-groups on purpose. `install.sh` merges each event by
**appending** agent-comms' groups to whatever the operator already has for that
event, so a machine that already runs its own `PreToolUse` / `PostToolUse` `Bash`
hooks keeps them untouched — agent-comms' Bash groups land alongside them, never
replacing or reordering them.

Idempotency is unchanged from v1/v2 and uses the same substring test: if any
existing hook entry for an event already has a `command` containing
`scripts/comms.sh`, that whole event is skipped, so re-running the installer never
duplicates the Bash groups. The full merge algorithm (backup → per-event
idempotency test → append-to-possibly-absent-array → validate → diff) is
documented in [`hooks.md`](hooks.md#how-installsh-merges-hooksjson-into-settingsjson).
