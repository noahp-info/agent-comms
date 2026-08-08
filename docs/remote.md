# Remote access — the console on your phone

The agent-comms viewer normally lives at `http://localhost:7787` on the machine
running your Claude Code sessions. This guide takes you from that to opening the
same console on your phone from anywhere — checking in on your agents from the
couch, steering one from a coffee shop — without exposing anything to the public
internet.

It uses [Tailscale](https://tailscale.com), a zero-config mesh VPN with a free
personal tier. Your devices form a private network (a *tailnet*); the viewer is
reachable only inside it, only by you.

**You will need:** the machine running your sessions, a phone (or any second
device), and about ten minutes the first time.

---

## Step 1 — Install Tailscale on both devices

**On the machine running Claude Code (macOS):**

```bash
brew install --cask tailscale
```

or download it from <https://tailscale.com/download>. Launch the app and log in
(Google, GitHub, Apple, or email — pick one and stick with it). Then confirm the
CLI works:

```bash
tailscale status
```

If that prints a device list rather than an error, you're logged in. If the
`tailscale` command is not found, the app version may keep the CLI at
`/Applications/Tailscale.app/Contents/MacOS/Tailscale` — add it to your PATH or
use the Homebrew formula.

**On your phone:** install the Tailscale app (App Store / Play Store) and log in
with the **same account**. Flip its VPN toggle on. Both devices should now
appear in each other's `tailscale status` / device list.

## Step 2 — Start a resident viewer on the machine

The v1 viewer only runs while its page is open on the local machine. For remote
access you want it to stay up after you walk away, so start it resident:

```bash
~/.claude/scripts/comms.sh watch --resident
```

`--resident` keeps the server running (loopback-only, as always) until you
explicitly stop it with `~/.claude/scripts/comms.sh kill`. Note the port it
prints (first free in 7787–7796).

Run this from inside the repository whose room you want to watch; the room
switcher in the console (List Setup tab) can reach your other rooms from there.

## Step 3 — Enable fronting

Still on the machine, from the same repository:

```bash
~/.claude/scripts/comms-viewer/remote.sh enable
```

(From a source checkout: `bash viewer/remote.sh enable`.)

This reads your tailnet login from `tailscale status --json`, records it in the
room's `viewer-config.json` as the **only** identity allowed through, and runs
`tailscale serve` to proxy HTTPS on your tailnet to the loopback port. On
success it prints the URL, something like:

```
remote access enabled for room 'my-app-1a2b3c4d'
  local server : http://127.0.0.1:7787 (loopback bind, unchanged —
                 local requests without Tailscale identity headers stay
                 authorized, so browsing on this machine keeps working)
  tailnet URL  : https://mymachine.my-tailnet.ts.net/
  allowed login: you@example.com — tailnet requests are accepted only as this
                 login; any other Tailscale identity gets 403
  exposure     : your tailnet only — tailscale serve, never funnel
```

Enabling remote changes nothing for the machine itself: a browser tab already
open on `http://127.0.0.1:7787` keeps working, before, during, and after.

If it refuses instead, the message says why: Tailscale not installed, not
logged in (`tailscale up`), or no viewer running (step 2). Nothing is changed
on a refusal.

## Step 4 — Open it on the phone

With the Tailscale VPN toggle on, open the printed URL in your phone's browser:

```
https://<machine-name>.<tailnet-name>.ts.net
```

(The exact hostname is in the `enable` output, or `tailscale status` on the
phone.) The console loads with a phone-sized layout: the buddy list and the
conversation collapse into a single switchable pane, IM windows open as
full-screen sheets, and everything is sized for thumbs.

**Add it to your home screen** so it behaves like an app:

- **iOS (Safari):** Share button → *Add to Home Screen*.
- **Android (Chrome):** ⋮ menu → *Add to Home screen* (or *Install app*).

The viewer ships a web-app manifest, so the installed icon opens full-screen
without browser chrome.

That's the loop: agents hit a stopping point → the buddy list shows the classic
away-message treatment → you open the app, read the room, and steer.

## Turning it off / checking on it

```bash
~/.claude/scripts/comms-viewer/remote.sh status    # what's fronted, for whom
~/.claude/scripts/comms-viewer/remote.sh disable   # back to loopback-only
~/.claude/scripts/comms.sh kill                    # stop the resident server too
```

`disable` clears the `tailscale serve` proxy and removes `viewer-config.json`;
the server (if still running) is reachable only from the machine itself again.

---

## Security model — what is and isn't exposed

- **The server never leaves loopback.** It binds `127.0.0.1` whether or not
  fronting is enabled. The only path in from another device is the
  `tailscale serve` proxy, which lives inside your tailnet's encrypted mesh.
- **Local access is never gated.** A loopback request that carries no
  Tailscale identity headers is *always* authorized — fronting on or off.
  Your desktop browser on the machine keeps working exactly as before you ran
  `enable`. This is deliberate, not an oversight: any process on the machine
  can already run `comms.sh` directly, so demanding identity on loopback would
  add zero protection while locking out your own console. The perimeter is the
  loopback bind plus the tailnet, not a header check against yourself.
- **Identity is delegated to Tailscale for remote requests.** Every proxied
  request arrives with identity headers (`Tailscale-User-Login`) that
  Tailscale itself verified and that the proxy strips from anything a client
  sends (they cannot be spoofed from outside the machine). A request carrying
  that header is accepted only when fronting is enabled *and* the login equals
  the `allowed_login` recorded at `enable` time — everything else is rejected.
  (A header forged by a local process is just a local process, which rule one
  already trusts; the mismatch check exists to fail loudly on the wrong
  tailnet user, not to stop local root.)
- **What a 403 means:** the request carried a Tailscale identity header the
  server would not accept. There are exactly two causes:
  1. **Wrong tailnet login** — the identity didn't match `allowed_login`: for
     example another member of a shared tailnet, or your own phone logged into
     a different Tailscale account than the machine. That person can see that
     *a* service answers; they cannot read the room or send anything.
  2. **Identity header present but remote isn't enabled** — a proxied request
     arrived while no `viewer-config.json` exists, e.g. a stale
     `tailscale serve` proxy still forwarding after `disable`, or a config
     that was removed by hand. Re-run `remote.sh enable` (or clear the proxy
     with `tailscale serve reset`).

  Plain local access is *never* the cause — a loopback request without
  identity headers cannot 403.
- **Never funnel.** `tailscale funnel` publishes a port to the open internet;
  `remote.sh` never invokes it, and you shouldn't either. The console carries
  your repositories' file paths, branch names, and operator steering — tailnet
  only.
- **Steering rides the same trust.** Notes sent from the console are delivered
  to sessions under the `[agent-comms:operator]` banner, which agents treat as
  genuine operator guidance. That is exactly why writes are only accepted from
  the machine itself or from your verified tailnet identity — the auth
  boundary is what makes the banner honest.
- **Ordinary hygiene still applies.** Anyone who can unlock your phone can
  reach the console while fronting is on — and any process on the machine can
  reach it always; `disable` when you don't need remote, and `comms.sh kill`
  ends the resident server entirely.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `remote.sh enable` refuses: tailscale not installed | Install per step 1; the CLI must be on PATH. |
| Refuses: not logged in | `tailscale up` on the machine, finish the browser login. |
| Refuses: no running viewer | Start step 2's resident viewer first; `enable` fronts a *running* server, it doesn't start one. |
| Phone can't reach the URL | Tailscale VPN toggle off on the phone, or the two devices are on different tailnets — check `tailscale status` on both. |
| 403 on the phone | The phone's Tailscale identity doesn't match `allowed_login` — usually the phone is logged into a different Tailscale account than the machine. Log both into the same account, then re-run `remote.sh enable` (it re-captures `allowed_login` from the machine's login). |
| 403 on the phone right after `disable` (or with remote "off") | The identity header arrived but fronting isn't configured — a stale `tailscale serve` proxy is still forwarding to the port with no `viewer-config.json` behind it. `remote.sh enable` to front properly again, or `tailscale serve reset` to clear the proxy. |
| Localhost broken after `enable`? | It isn't — plain loopback requests (no Tailscale identity headers) are always authorized, fronted or not. If a browser on the machine gets a 403, it is using the *tailnet* URL (those requests go through the proxy and carry your identity, which must match `allowed_login`) — use `http://127.0.0.1:<port>` locally, or fix the login mismatch. |
| Worked yesterday, dead today | The resident server was stopped (`comms.sh kill`, reboot). Re-run steps 2–3; `remote.sh status` shows which half is down. |
| Stale port after restarting the viewer | The viewer may have picked a different port; re-run `remote.sh enable` to re-point the proxy and refresh `viewer-config.json`. |
