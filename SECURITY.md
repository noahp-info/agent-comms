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
- **Loopback with no identity header is always authorized** — fronting configured
  or not. Rationale: any local process already has direct `comms.sh` access, so
  loopback grants no new privilege, and locking out your own desktop browser when
  remote is enabled would be a false control. **Consequence:** any process that
  can reach `127.0.0.1:<port>` on your machine can read the feed and post as the
  operator. On a single-user workstation that is your own code; on a shared/multi-
  user host it is not — do not run the viewer on a host where you don't trust
  every local user.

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
- A `say`/`dm` carrying the operator banner marker is dropped by the injector
  (anti-spoof), and control characters are stripped from all delivered text, so
  an agent message cannot forge banner delimiters.

**What that guard does and does not buy.** It closes the paths that took no
effort. Before, `comms.sh steer <target> <text>` from an agent's Bash tool
succeeded outright: the old check refused only when `CLAUDE_SESSION_ID` was
*set*, and Claude Code's Bash tool does not export it — so the guard was inert
exactly where it was needed. Typing `--as-viewer` was likewise enough to claim
console authority.

It is **not** authentication against a determined same-user process, and nothing
here can be. A process that deliberately detaches (`setsid`, `nohup`) breaks the
ancestry chain and reads as an operator shell; any same-user process can read the
token file (mode 600) or append a line directly to `steer/<sid>.jsonl`, which the
delivery path renders with operator authority. Per **Same-user processes** above,
everything running as you is inside the trust boundary. The guard raises the cost
from *one word* to *deliberate, auditable effort* — treat it as that, not more.

The banner is a *soft* control. If you run agents on untrusted input in a shared
room, treat the channel as you would any other untrusted text reaching a model.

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
