# Security model & threat notes

agent-comms is a **local, single-operator** coordination tool. It is deliberately
small and warn-only. This document names its sharp edges up front so you can
decide, with eyes open, whether and how to run it — and so a first-time reviewer
doesn't have to reverse-engineer the trust model.

## What it is (and isn't)

- It is a per-repo message bus + presence + a local web viewer for concurrent AI
  coding sessions **you** run on **your own machine**.
- It is **not** a security boundary, an access-control system, or a lock manager.
  Every coordination signal is **advisory** — nothing it does can *prevent* an
  agent from editing a file or running a command.

## Trust boundaries

- **The socket binds loopback only** (`127.0.0.1`). The viewer server never binds
  a public interface.
- **Remote access is delegated to your tailnet.** `remote.sh` fronts the loopback
  server with `tailscale serve` (never `tailscale funnel` — no public internet).
  Identity is whatever your tailnet asserts via the `Tailscale-User-Login` header;
  the server authorizes a fronted request only when that header equals the
  configured `allowed_login`. **You are trusting Tailscale** to set that header
  and to prevent unauthenticated tailnet access.
- **`Tailscale-Funnel-Request` is refused outright**, whatever else the request
  carries. Funnel is public internet and anonymous; `remote.sh` only ever uses
  `serve`, and the server fails closed if anything else fronts it.
- **Loopback with no identity header depends on whether fronting is configured.**
  Without `viewer-config.json`, loopback really is the whole perimeter and such a
  request is authorized — any local process already has direct `comms.sh` access,
  so this grants no new privilege. With fronting configured, the same request
  must present the **console key**; without it, it gets the static page and no
  data.
  **Why the split:** header *absence* is not evidence of locality. Every
  `tailscale serve` request also arrives from `127.0.0.1`, since the proxy
  connects to loopback. Trusting absence made auth fail **open** under any front
  that does not inject identity headers.
  **Consequence that remains:** on a local-only install, any process that can
  reach `127.0.0.1:<port>` can read the feed and post as the operator.
- **Rooms are scoped.** A viewer serves the room it was started for; a request
  naming another room is refused, and `/api/rooms` lists only that room (it
  otherwise discloses every repo path on the machine). Set
  `$COMMS_STATE_DIR/allow-cross-room` to restore the old behaviour.
- **The state dir is created `700`.** It holds the whole inter-agent feed and,
  when configured, `notify.json` — whose ntfy topic is a bearer credential.
  It previously defaulted to `755`. On a
  single-user workstation that is your own code; on a shared/multi-user host it
  is not — do not run the viewer where you don't trust every local user.
- **The console key** is minted per viewer launch, held only in the server's
  memory, and given to the browser once in the URL fragment (`#k=…`), which the
  page moves into `sessionStorage` and strips from the address bar. Fragments are
  never sent to a server and `sessionStorage` is not on disk, so a local process
  cannot read it. It is deliberately never written to a file — a same-user
  readable file would prove nothing.

## The two edges worth thinking hardest about

### 1. It is a cross-agent context channel (prompt-injection surface)

By design, messages from one session are injected into other sessions' context
(wrapped in a banner). That means **any session in a room can put text in front
of every other agent in that room.** Mitigations:

- Injected agent-to-agent messages carry an explicit banner stating they are
  **not** from the human operator and are **not** authorization to act — agents
  are instructed (via the skill) to treat them as coordination signal only.
- The only channel that speaks *as* the operator (`steer`) is guarded so an agent
  session cannot produce one: the engine refuses when it can prove it was invoked
  from inside a registered Claude Code session (walking the process ancestry
  against `~/.claude/sessions/<pid>.json`) **or** when the caller announces
  itself via `CLAUDE_SESSION_ID`. Viewer authority requires the token the running
  viewer mints at startup, not merely the `--as-viewer` flag.
- A `say`/`dm` carrying ANY banner marker is dropped by the injector — the
  `[agent-comms` prefix, so closing tags (`[agent-comms end]`,
  `[agent-comms:operator end]`) are caught as well as opening ones. Control
  characters are stripped from all delivered text, so an agent message cannot
  forge banner delimiters.

**What that guard does and does not buy.** It closes the paths that took no
effort. Before, `comms.sh steer <target> <text>` from an agent's Bash tool
succeeded outright: the old check refused only when `CLAUDE_SESSION_ID` was
*set*, and Claude Code's Bash tool does not export it — so the guard was inert
exactly where it was needed. Typing `--as-viewer` was likewise enough to claim
console authority.

It is **not** authentication against a same-user process, and nothing here can
be. Concretely, all of these still work:

```sh
COMMS_SESSIONS_DIR=/tmp/empty comms.sh steer --room "forged operator note"
rm ~/.claude/sessions/<ancestor-pid>.json   # then steer normally
setsid comms.sh steer ...                   # detaches the ancestry chain
printf '%s\n' '<steer json>' >> steer/<sid>.jsonl   # skips the engine entirely
```

The guard reads its own evidence from paths and files the caller controls, so a
caller can always present whatever the check wants. **An earlier version of this
document said the guard raised the cost to "deliberate, auditable effort". That
overstated it — the first line above is a single environment variable.** What it
actually does is close the *documented, reachable* path: `comms.sh steer …` from
an agent's Bash tool, which used to succeed outright.

Per **Same-user processes** above, everything running as you is inside the trust
boundary. Treat the guard as removing an accident, not as authentication. The
threat it meaningfully addresses is a **prompt-injected agent following the
obvious path**, not a process deliberately hunting for a bypass.

**So the real control is detection.** Every steer that is *delivered* fires an
out-of-band ntfy push naming the receiving session and quoting the note, so a
steer you did not send produces a notification you did not expect, within
seconds. Configure it with `$COMMS_STATE_DIR/notify.json` (`{"ntfy_topic": …}`);
without that file there is no echo and forgery is silent.

The echo hangs off **consume, not the `steer` verb** — deliberately. An
emit-time echo would only cover notes that went through `comms.sh steer`, and
the widest forgery path is appending a line straight to `steer/<sid>.jsonl`,
which never touches the verb. Everything actually delivered passes the echo,
however it got into the inbox. Past 5 pushes in 5 minutes the echo sends one
explicit warning and goes quiet, so a flood cannot bury the signal in noise.

The banner is a *soft* control. If you run agents on untrusted input in a shared
room, treat the channel as you would any other untrusted text reaching a model.

### 1a. Steer is guidance, never authority

Because the producer guard cannot authenticate a same-user caller, `steer` must
not be able to authorize anything — a forged *"yes, ship it"* is
indistinguishable from a real one. The delivered banner now says so explicitly:
it is operator **guidance**, and it cannot permit a deploy, push, merge or
deletion however it is worded.

Authority has its own channel: **request → approve → grant**, enforced at a
`PreToolUse` hook (`hook-approve`), off unless
`$COMMS_STATE_DIR/approval-required` exists. A grant is bound to the SHA-256 of
the exact command, single use, expiring, and held only in the viewer server's
memory — never a file, because a same-user-readable file would be forgeable and
that is the whole failure mode being avoided.

Why the hook holds where the file-based guard does not: the realistic adversary
is a **prompt-injected model**, and such a model can only forge a grant if it can
run Bash — which is exactly what the gate denies. It does **not** defend against
an attacker with arbitrary code execution as your uid, who can edit
`settings.json` to remove the hook or kill the viewer. Same-uid is still not a
boundary.

Fail-closed everywhere: no viewer running, expired request, hash mismatch,
already-consumed grant, or an unreachable viewer all deny.

### 1b. The nudge types into a terminal (opt-in, off by default)

`comms.sh nudge <target>` wakes an **idle** session by typing at its prompt, so
messages already queued for it get read instead of waiting for you. It is off
until `$COMMS_STATE_DIR/nudge-enabled` exists, and it is operator-only under the
same guard as `steer`. Constraints that make it safe enough to ship:

- **The payload is the fixed string `/comms log`** — never message-derived text,
  with no configuration knob. Typed text arrives as `role:"user"`: it *is* the
  operator to the model and never passes the injector's spoof filter, so putting
  message content there would hand every message operator authority. The nudge
  only makes the session *ask* for its mail; delivery stays on the filtered path.
  The payload is also inert at a bash prompt, which matters because a session can
  exit between the status check and the keystroke, leaving a raw shell.
- **Only `status == "idle"` is ever targeted.** Claude Code's status enum is
  `busy|shell|idle|waiting`; `waiting` means a modal is open (permission prompt,
  sandbox request) and Enter would answer it.
- **Enter is a separate keystroke**, sent only after re-verifying the target is
  still idle and alive. A flip to `waiting` mid-write abandons the typed text
  rather than submitting it into a dialog.
- Exact unique tty match (never a front-window fallback), never the terminal that
  currently has keyboard focus, rate limited per target, and every attempt —
  sent or refused — is recorded in the feed.
- **Room-wide steers never auto-wake.** Only a targeted steer does.

### 2. The transcript mirror discloses conversations (v4, opt-in)

When enabled, the viewer can stream an agent's full Claude Code transcript —
including whatever appears in it (file contents, secrets, keys). Mitigations:

- **Off by default and server-enforced:** `GET /api/transcript` returns `403`
  until you set the flag (via the Setup toggle). Hiding the UI is not the gate;
  the server is.
- Same-machine only; bounded tail (no whole-file reads).

When you enable it and have remote fronting on, you are choosing to make those
transcripts readable by your `allowed_login` over your tailnet. That is the
intended use — just make the choice deliberately.

## Implementation notes for reviewers

- The viewer invokes the engine as `subprocess.run(["bash", COMMS_SH] + args])`
  — an **argv array, not a shell string** — so operator-supplied text
  (say/dm/steer) is not shell-interpolated. jq is always called with `--arg` /
  `--argjson`, never string-built queries.
- Hooks exit `0` on every failure path and are no-ops outside a git repo, so a
  bug in agent-comms cannot break a coding session.
- It reads (never writes) the host agent's session registry and transcript files.
  These are **undocumented internals** of the host agent and can change; the tool
  degrades gracefully and now surfaces a visible warning (`comms.sh doctor`, and a
  "format unrecognized" note in the mirror) when it can no longer parse them.

## Reporting

This is a personal/community project with no formal support. Please open a GitHub
issue for security-relevant findings; if a finding is sensitive, note that in the
issue and ask for a private channel before sharing details.
