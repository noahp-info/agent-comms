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
- The only channel that speaks *as* the operator (`steer`) is producible **solely**
  by your own shell (`comms.sh steer`) or the authenticated viewer — never by an
  agent; a `say`/`dm` containing the operator banner marker is dropped by the
  injector (anti-spoof).

The banner is a *soft* control. If you run agents on untrusted input in a shared
room, treat the channel as you would any other untrusted text reaching a model.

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
