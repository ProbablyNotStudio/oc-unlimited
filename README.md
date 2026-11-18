# oc-unlimited

OpenCode's free models with **no account and no quota wall**, on Windows.

A local OpenAI-compatible gateway (`opencode2api`) serves OpenCode's free models
through the **anonymous lane** and rotates its own **userspace Cloudflare WARP
IPv6 exits**. Wire your OpenCode at it and `deepseek-v4.1-flash-free`,
`big-pickle`, `glm-5.3-flash-free` and friends just answer.

## At a glance

| | |
|---|---|
| **What you get** | A local OpenAI-compatible gateway serving OpenCode's free models, with automatic IPv6 egress rotation so the free quota keeps refreshing. |
| **Needs** | Windows 10/11 x64, PowerShell, outbound **UDP 2408**, and `OpenCode`. `setup.cmd` installs the rest (Node, WireGuard, WARP, the gateway binary). |
| **Cost** | Free. No account, token, or API key. |
| **Default model** | `opencode-unlimited/deepseek-v4.1-flash-free` |
| **Everyday use** | `oc2api.cmd start` then use OpenCode normally. The panel (`OpenCode Unlimited.cmd`) is optional. |
| **Turn it off** | Double-click `oc-off.cmd` (back to your ISP IP). `oc-on.cmd` brings it back. |

## Contents

- [Quick start](#quick-start-windows-1011-x64) — one double-click
- [How it works](#how-it-works) — why a fresh `/64` = a fresh quota
- [Layout](#layout) — what the files are
- [Everyday commands](#everyday-commands) — the commands you actually use
- [Turn it off / back on](#turn-it-off--back-on) — public IP vs oc-unlimited
- [Dashboard](#dashboard) — the local web UI
- [Diagnostics](#diagnostics) — `doctor`, `support`, `queue`
- [OpenCode wiring](#opencode-wiring) — the provider block
- [OpenCode plugin](#opencode-plugin-oc-quota) — the TUI footer and commands
- [Capacity tuning](#capacity-tuning-measured) — measured numbers and knobs
- [GUI controls](#gui-controls) — the panel buttons
- [Config knobs](#config-knobs-configjson) — `config.json`
- [Session picker](#session-picker--auto-continue) — resume a chat
- [wgcf rotation](#wgcf-multi-account-warp-rotation) — the optional account pool
- [Notes](#notes) — limits and gotchas

## Quick start (Windows 10/11 x64)

Clone the repository or copy/unzip the folder anywhere you like, for example
`%USERPROFILE%\oc-unlimited`:

```bat
git clone https://github.com/ProbablyNotStudio/oc-unlimited "%USERPROFILE%\oc-unlimited"
```

Then double-click **`setup.cmd`**. It self-elevates with UAC and:

1. checks Windows/PowerShell and the required files
2. installs Node.js LTS, WireGuard and Cloudflare WARP via `winget` when missing
3. downloads and SHA-256-verifies the pinned `wireproxy` userspace tunnel
4. installs the OpenCode CLI (`opencode-ai`) when missing
5. seeds `config.json` from `config.example.json` and generates a local API key
6. registers the WARP account pool and lands a clean `/64`
7. wires `%USERPROFILE%\.config\opencode\opencode.jsonc` to the local gateway
8. installs the `oc-quota` OpenCode plugin (status footer, `/quota`, `/diag`,
   and the `gateway_status` tool)
9. registers the weekly self-test and the autostart task
10. starts the gateway and verifies `/healthz` + `doctor`

Wait for `== setup complete ==`. No accounts, tokens or keys are needed. If the
folder lives under OneDrive, the WARP private keys are moved to
`%LOCALAPPDATA%\oc-unlimited\wgcf-accounts` automatically.

Re-run `setup.cmd` any time to repair; the pipeline is idempotent. Useful flags:

```bat
powershell -ExecutionPolicy Bypass -File setup.ps1 -Plan       :: preview, change nothing
powershell -ExecutionPolicy Bypass -File setup.ps1 -Repair     :: fix config, wiring, tasks, health
powershell -ExecutionPolicy Bypass -File setup.ps1 -NoDownload :: skip network installs
```

## How it works

The free quota upstream is scoped to the **egress block**, not to your account
and not to a single address:

- an IPv6 exit is keyed and cooled by its **`/64`**, an IPv4 exit by its `/32`
- Cloudflare WARP's IPv4 egress is one shared NAT address that is routinely
  exhausted; the **IPv6 stack gets its own egress per WireGuard registration**
- an exit answered with `429`/`403` is retired immediately and replaced

So a fresh WARP `/64` = a fresh bucket. The gateway registers its own WARP
devices (userspace WireGuard, no TUN / admin / routing changes), keeps a pool of
6 exits, and picks a new one whenever an exit gets rate limited. It also speaks
with the **official Bun TLS fingerprint**, which a generic `curl` / `HttpClient`
probe does not.

Verified on this machine:

```
deepseek-v4.1-flash-free  -> PONG
big-pickle                -> PONG
glm-5.3-flash-free        -> PONG
mimo-v2.6-flash-free      -> PONG
beam-free                 -> PONG
crouton-alpha-free        -> PONG
flint-40b-free / iceman-free / inkling-2-small-free / nemotron-3.5-lightning-free / nemotron-3.5-super-vl-free -> exposed
```

Gateway log for one request:

```
"channel":"anonymous","anonymous":true,"attempts":1,
"legs":"anon:200:1098ms@warp:2a09:bac5:4fa7:2e1e::/64","outcome":"success"
```

## Layout

```
oc-unlimited\
  setup.cmd / setup.ps1                one-click installer (idempotent)
  config.example.json                  template; setup.ps1 seeds config.json from it
  config.json                          generated gateway config (local key + WARP pool)
  models.txt                           free-model list (GUI picker + Test All)
  oc2api.ps1 / oc2api.cmd              start/stop/status/test/logs/run
  oc-unlimited-gui.ps1                 the panel (OpenCode Unlimited.cmd)
  oc-off.cmd / oc-on.cmd               switch the egress off / back on
  tools\oc-egress.ps1                  implementation behind oc-off/oc-on (off|on|status)
  plugins\oc-quota\                    OpenCode footer / quota / diag plugin
  oc2api.log / oc2api.log.err          gateway logs
  oc2api.pid                           running gateway PID
  opencode2api_v1.4.7_windows_amd64\
    opencode2api.exe                   the gateway (v1.4.7, sha256-verified)
```

## Everyday commands

Run from the project folder (`cd /d "%USERPROFILE%\oc-unlimited"`). The `.cmd`
wrappers launch a hidden background process and return immediately; to see real
output and exit codes, call the script directly:
`powershell -NoProfile -ExecutionPolicy Bypass -File .\oc2api.ps1 <cmd>`.

**Run it**

| Command | Does |
|---|---|
| `oc2api.cmd start` | Start the gateway (waits for `/healthz`, fails loudly if WARP cannot init) |
| `oc2api.cmd status` | Show WARP pool, exposed models, and whether it is ready |
| `oc2api.cmd restart` / `oc2api.cmd stop` | Bounce / stop the gateway |
| `oc2api.cmd run` | Ensure it is up, then open OpenCode |
| `oc2api.cmd run "C:\path\to\project" --continue` | Same, in a specific folder/session |
| `OpenCode Unlimited.cmd` | Open the GUI panel (tray-capable) |

**Check it**

| Command | Does |
|---|---|
| `oc2api.cmd test <model>` | One-shot prompt through the gateway |
| `oc2api.cmd testall` | Try every model in `models.txt` |
| `oc2api.cmd doctor` | Read-only health/consistency check (exit 1 on FAIL) |
| `oc2api.cmd doctor --json` | Same checks as JSON |
| `oc2api.cmd doctor --fix` | Repair only pid/key/models drift + temp leftovers |
| `oc2api.cmd state [--json]` | Per-machine state snapshot; `--json` adds `informational`, `history`, `completion` |
| `oc2api.cmd proxy-lane` | Show the fourth (static proxy) lane state |
| `oc2api.cmd proxy-connect <url>` | Verify a proxy against opencode.ai, then adopt it app-only (rotations skip) |
| `oc2api.cmd proxy-disconnect` | Restore prior gateway proxies; lane off |
| `oc2api.cmd backups [dry\|N]` | Prune safe-patch backups to the newest N (default 50); `dry` only reports |
| `oc2api.cmd warp-diag` | WARP pool + distinct `/64` exits |
| `oc2api.cmd warp-reset [model]` | new WARP registration identity; clears the free-usage wall (failed resets capped 4/h, 12/h ceiling; daemon-down attempts record nothing and never consume the cap) |
| `oc2api.cmd logs` | Tail the gateway log |
| `oc2api.cmd support` | Redacted diagnostics zip in `support\` |

**Tune it (optional)**

| Command | Does |
|---|---|
| `oc2api.cmd fresh [model] [cycles]` | Rotate the system WARP block until the real client answers 200 |
| `oc2api.cmd wgcf-inventory` | Keep the clean account pool at target (refill at low water) |
| `oc2api.cmd autoscale` | Same sweep, scheduler-style |
| `oc2api.cmd wgcf-list` | Clean inventory count + per-account status |
| `oc2api.cmd usque-pool [n]` | MASQUE/TCP-443 exits for networks that drop WireGuard UDP (admin; stops the WARP client) |
| `oc2api.cmd usque-status` | Exit ports, PIDs, egress, gateway proxy health |
| `oc2api.cmd usque-stop` | Restore the gateway proxy list and reconnect the WARP client |
| panel `Usque Lane` toggle | Start/stop the lane with auto mode in one click (Direct-client WARP card) |
| `oc2api.cmd queue start` / `queue on` | Node queue sidecar on `:8082` (4 concurrent, 32 deep) |
| `oc2api.cmd router on` / `router off` | Node model-router sidecar on `:8083` (failover + warp-reset hook) |
| `oc2api.cmd webui-password <pw>` | Store the dashboard password (kept out of the repo) |

`start` waits for `/healthz` to report ready (WARP registration takes a few
seconds) and fails loudly instead of silently falling back.

### When WireGuard UDP is blocked

Some networks (hotel, campus, mobile hotspot) drop UDP 2408/443, so the WARP
WireGuard endpoint never answers and every wgcf account probes `NET`. The
gateway cannot fall back to its own WARP pool there either. The usque lane
speaks MASQUE over TCP/443 with HTTP/2, which survives those networks:

```
oc2api.cmd usque-pool 6      # needs admin: it stops the WARP client first
oc2api.cmd usque-status
oc2api.cmd usque-stop
```

`usque-pool` registers one WARP device per exit (default 6, max 12, ports
41100+) and writes them as `socks5://127.0.0.1:<port>` entries in
`config.json`, then restarts the gateway. `usque-stop` restores the previous
proxy list and brings the WARP client back. While the lane is active the route
supervisor leaves WARP stopped and the WARP/wgcf rotation commands refuse to
run (exit 3), so stop the lane before rotating. Accounts live under
`%LOCALAPPDATA%\oc-unlimited\usque-accounts`; the binary is verified against
the release checksums under `%LOCALAPPDATA%\oc-unlimited\usque`.

Two inventory commands are exempt from that refusal because they never touch
the lane's path: `wgcf-register N -NoScan` (pure HTTPS register + generate) and
read-only probes (`wgcf-parallel -NoDelete`, `wgcf-rescan` without `-Delete`).
Neither installs a tunnel; the scans write no failure evidence with
`-NoDelete`. `-Rotate`, `wgcf-audit`, and any delete-capable form stay refused.

Starting the lane also turns on **auto mode** (`usque-pool.json` `auto=true`).
If every exit dies, the route supervisor re-registers the lane by itself
(`usque lane went down; auto mode will rebuild it`, then
`usque auto: lane ensured`) instead of waiting for a manual `usque-pool`.
Auto mode is rate-limited (600s on-disk cooldown plus a 300s supervisor gate)
and start/stop transitions serialize on the named mutex
`Local\OCUnlimitedUsqueLane`, so a supervisor rebuild and a manual command
cannot interleave. `usque-stop` sets `auto=false`, so the lane stays off until
you start it again. Every `warp-cli` call in the stop path is time-bounded,
because a daemon that accepts the socket but never answers used to hang
`usque-stop` for ten minutes.

## Turn it off / back on

`oc-off.cmd` returns you to your normal public IP; `oc-on.cmd` brings
oc-unlimited back. Neither touches the logon task, so a reboot still behaves
normally.

| File | Does |
|---|---|
| `oc-off.cmd` | Stop the panel, remove the wgcf tunnel, stop the gateway, disconnect WARP, then print your public IP. Self-elevates (UAC) because removing the tunnel service needs admin. |
| `oc-on.cmd` | Launch the panel (starts the gateway and its WARP pool) and wait for `/healthz`. No-op if the panel is already running. |

Add `-DryRun` to preview, or run `tools\oc-egress.ps1 -Mode status` to inspect
tunnel / gateway / WARP / public IP without changing anything.

## Dashboard

While the gateway runs, the local web UI is at <http://127.0.0.1:8081>
(username `admin`). `config.json` only holds an argon2 hash, so set or rotate
the password with `oc2api.cmd webui-password <pw>` (kept outside the repo).
Do that before moving `webui.listen` off `127.0.0.1`.

## Diagnostics

- `doctor` is read-only. `--json` emits
  `{generated,root,fail,warn,fixes,results}` and keeps the FAIL exit code.
  `--fix` only repairs a stale/missing `oc2api.pid`, an `opencode.jsonc` key
  that drifted from `server_keys[0]`, `models.txt` drift, and temp runner
  leftovers.
- `support` writes `support\oc-unlimited-support-<timestamp>.zip` containing
  doctor output, health/queue status, a file inventory, `models.txt`, redacted
  `config.json` / `opencode.jsonc`, and log tails. API keys, passwords, bearer
  tokens, and private keys are replaced before anything is written.
- `doctor-schedule install` registers **OpenCode Unlimited Self-Test**: weekly
  Sunday 03:00, `RunLevel Limited`, running `oc2api-selftest.ps1` (doctor then
  `testall`, appended to `oc2api-selftest.log`). Use `status` / `remove` to
  inspect or delete it.
- `queue` runs `queue-proxy.mjs` (Node) on `127.0.0.1:8082` in front of the
  gateway: at most 4 in-flight `/v1` requests, depth 32, `429` on overflow,
  with stats at `/_queue`. `queue on` rewrites `opencode.jsonc` to `:8082`
  (restart the TUI to apply); `queue off` points it back at `:8080`. Override
  with `OC_QUEUE_CONCURRENCY`, `OC_QUEUE_MAX_DEPTH`, `OC_QUEUE_LISTEN`, and
  `OC_QUEUE_UPSTREAM`.
- `router` runs `tools/model-router.mjs` (Node) on `127.0.0.1:8083` in front of
  the gateway with free-model failover and the warp-reset hook. The chain
  defaults to the gateway's free-model list (currently 13 models, hy4-flash-free
  included) and the try budget follows it automatically. `router on` starts the
  sidecar if needed and rewrites `opencode.jsonc` to `:8083`
  (restart the TUI to apply); `router off` points it back at `:8080` and stops
  the sidecar. `router status` shows per-model health plus the reset counters.
  If the sidecar dies while `oc-router.pid` still names it, the route
  supervisor (`warp-failover.ps1`) revives it via `router start` — max 3
  revives per rolling hour (`oc-router-watchdog.json`).

## OpenCode wiring

Already applied to `%USERPROFILE%\.config\opencode\opencode.jsonc`
(the previous file is kept as `opencode.jsonc.bak`):

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "model": "opencode-unlimited/deepseek-v4.1-flash-free",
  "provider": {
    "opencode-unlimited": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "OpenCode Unlimited (WARP)",
      "options": {
        "baseURL": "http://127.0.0.1:8080/v1",
        "apiKey": "local-test-key"
      },
      "models": { "deepseek-v4.1-flash-free": {}, "big-pickle": {}, "glm-5.3-flash-free": {},
                  "mimo-v2.6-flash-free": {}, "beam-free": {}, "crouton-alpha-free": {},
                  "flint-40b-free": {}, "iceman-free": {}, "inkling-2-small-free": {},
                  "nemotron-3.5-lightning-free": {},
                  "nemotron-3.5-super-vl-free": {} }
    }
  }
}
```

The `apiKey` shown is the template value; `setup.ps1` replaces it (and
`config.json` -> `server_keys[0]`) with a freshly generated 48-character key.

The shape matters: it is **`provider`** (singular) with **`npm`** and
**`options`**. The v2-docs shape (`providers` / `package` / `settings`) is
rejected by this build and fails with `Model unavailable`.

Point an existing chat at it with `/models` and pick
`opencode-unlimited/deepseek-v4.1-flash-free` — the conversation stays, the
backend changes.

## OpenCode plugin (`oc-quota`)

`setup.ps1` installs `plugins\oc-quota\` to
`%USERPROFILE%\.config\opencode\plugins\oc-quota\`. It adds:

- a status footer (`GW active/size`, amber when exits are cooling, red when the
  gateway is not ready)
- the `/quota` panel and `/diag` command in the TUI
- a `gateway_status` tool the agent can call instead of curling `/healthz`

Re-running setup updates the plugin only when the shipped files differ and keeps
the previous copy under `%USERPROFILE%\.config\opencode\plugin-backups\` as
`oc-quota.bak-<timestamp>`. Backups are deliberately kept out of
`plugins\` because Opencode scans every directory there as a plugin and would
load a backup as a failed duplicate.

Verified end to end:

```
$ opencode run -m opencode-unlimited/deepseek-v4.1-flash-free "reply with exactly: PONG"
{"type":"text", ..., "text":"PONG" ...}
{"type":"step_finish", ..., "reason":"stop","cost":0,...}
```

## Capacity tuning (measured)

Each WARP `/64` block carries its own free quota, so headroom scales with how
many *distinct* blocks you keep in rotation — not with raw pool size. Measured
here with `loadtest.ps1`:

| Concurrency | Requests | OK | free-limit | Throughput |
|---|---|---|---|---|
| 12 | 96 | 96 | 0 | 2.4 req/s |
| 24 | 96 | 96 | 0 | 6.4 req/s |
| 32 | 96 | 96 | 0 | 7.7 req/s |
| 48 | 128 | 128 | 0 | 9.2 req/s |
| 64 | 128 | 128 | 0 | 15.1 req/s |
| 96 | 256 | 236 | 20 | 11.0 req/s |
| 128 | 256 | 256 | 0 | 26.3 req/s |

```
.\loadtest.ps1 -Concurrency 32 -Total 96 -Model deepseek-v4.1-flash-free
```

**The ceiling is Cloudflare's supply of distinct `/64` blocks, not the config.**
Set `pool_size` too high and it backfires — the gateway keeps registering exits
that resolve to blocks it already holds:

```
WARN  Discarding duplicate WARP exit: egress is already active or cooling down: 2a09:bac5:4fa4:2e1e::/64
INFO  OpenCode WARP registration paused for 1m0s
WARN  all active WARP exits exhausted or cooling down; stopping retries
```

At `pool_size: 32` a 48-way burst produced 68/96 `free-limit`; at `pool_size: 8`
with `max_anonymous_exits: 12` and `retry.max_attempts: 8`, the same load gave
96/96. Because the active ring already scales to concurrency (one exit per
in-flight lease plus a spare), the default small pool is the right shape.

The tuned values, now in `config.json`:

```jsonc
"warp":        { "pool_size": 8, "stack": "ipv6" },
"performance": { "max_anonymous_exits": 12 },
"retry":       { "max_attempts": 8 }
```

### Going beyond WARP's shared pool

Both of these give genuinely new blocks instead of reshuffling the same ones:

- **`warp.source_ipv6`** — an IPv6 `/64` routed to this host (needs `stack: "ipv6"`).
  Each exit then binds its own outer source address, so the pool stops colliding
  on duplicates. This is the real "unlimited" lever, and it needs native IPv6.
- **`proxies`** — add residential/static exits, each buying a distinct block.

Real-world note: OpenCode sends one request at a time per session, so the useful
load is far below every number above — a single session will not see a `429`.

## The system-WARP reset (from the "OpenCode Limit Bypass" method)

Independent of the gateway: your **system Cloudflare WARP client** is already on
the **MASQUE** protocol (`warp-cli settings` shows `WARP tunnel protocol:
MASQUE`), in proxy mode on port 40000. Rotating its registration lands you on a
different egress `/64` block — a fresh bucket for the *built-in* `opencode/...`
provider, no gateway involved.

```bat
oc2api.cmd fresh                    :: rotate until opencode answers 200
oc2api.cmd fresh big-pickle 12      :: other model, more cycles
```

Each cycle is `registration delete` → `new` → `connect`, then a real check.
Waits are adaptive: the script polls `warp-cli status` instead of sleeping a
fixed 2+2+8 s, so a cycle usually takes ~1-4 s (the 4+10 s ceilings only apply
when a tunnel stalls), typically clean within 1-3 cycles, and the system
stays in your normal proxy-mode setup (no full-tunnel switch needed — tested;
`tunnel_only` is **not** required, the fresh registration is what matters).

Two things learned the hard way here:

- **Blocks are shared.** Some freshly-issued blocks are already burned by other
  users, so a single rotation is not guaranteed — hence the rotate-and-test
  loop (8 of 8 came back burned once, then clean on the next run).
- **The check must be the real client.** `curl` with the account token returns
  `429` on blocks where `opencode` answers `200` — the TLS fingerprint buckets
  differently. This is the same reason the gateway speaks with Bun's
  fingerprint. So `fresh` tests by actually running `opencode`, which creates a
  small throwaway session per probe.

The GUI button **♻ Fresh WARP Block** runs this and streams the per-cycle
output.

### Idle-safe rotations

A rotation replaces the route underneath live traffic, so the panel publishes
the gateway's live request/stream counts to `wgcf-accounts\lane-state.json` on
every status tick. Before a proactive `wgcf-next` or scheduler rotation (and
before the route supervisor's WARP -> wgcf restore) the engine waits for that
lane to be idle, so no in-flight request or open stream is cut; a forced
`wgcf-fresh` (or one leaving a burned block) drains best-effort and then
proceeds. With the panel closed there is no lane state, so it falls back to a
routed-log quiet window - blind, because `request_routed` lines are written at
completion, so it waits longer. The dashboard stores only an argon2 hash; store
the plaintext once with `oc2api.cmd webui-password <password>` (written under
`%LOCALAPPDATA%\oc-unlimited`, never in the repo) and the panel reads it at
startup.

### Which model to use now

Both paths work; pick either:

| Model ID | Path | Needs |
|---|---|---|
| `opencode/deepseek-v4.1-flash-free` | your account → system WARP (MASQUE) | a clean block (`oc2api.cmd fresh`) |
| `opencode-unlimited/deepseek-v4.1-flash-free` | local gateway → its own WARP pool | the gateway running |

The gateway rotates internally and doesn't depend on the system client's state,
so it is the lower-maintenance default. The system path is the one to reach for
if you ever want to drop the gateway entirely.

### When a free model answers 429 (model router)

The upstream free tier throttles through **one global bucket keyed on the
shared `public` credential** - not per egress block. Identical `Retry-After`
values ticked in lockstep across three different `/64` exits, public proxies,
and the home IP, and a walled model answers 429 on every exit at once
(`"attempts":12`, twelve identical `anon:429` legs in `oc2api.log`). More exits
cannot fix that; waiting out the refill, or re-minting the credential identity
(warp-reset, below), can.

`oc-router.cmd start` runs `tools/model-router.mjs` on
`http://127.0.0.1:8083/v1`. Point clients there instead of `:8080`:

```
opencode-unlimited  baseURL http://127.0.0.1:8080/v1   (direct, may 429)
                    baseURL http://127.0.0.1:8083/v1   (router, routes around 429)
```

Ask for any model — a blocked one included — and the router re-sends the same
body with the next free model in preference order:

```
oc-router.cmd status      # which models are open right now, and for how long
oc-router.cmd probe       # one-shot health table (spends a little quota)
oc-router.cmd stop        # stop it
```

`x-router-model` names the model that answered, `x-router-tries` how many
attempts it took, `x-router-requested` what you asked for. `GET /_router` is the
same table as JSON. A request-level 400/404/413/422 is passed straight through
and never retried; streaming is relayed chunk by chunk.

When the upstream 429 carries a `Retry-After`, the router uses that window
instead of guessing. Measured on this lane the header said `39026` seconds
(~10.8 h) and was identical across three different `/64` exits, because the
counter is keyed on the shared `public` credential — so the old 300 s guess was
re-probing a ten-hour block every five minutes. The header is capped at one hour
by default (`OC_ROUTER_RETRY_AFTER_MAX_SEC`, 60–86400; raise it to 86400 to
trust the header outright) so a model is re-tested hourly rather than parked for
the whole window.

When the whole chain walls at once - the global bucket on the shared `public`
credential emptied - the router can clear the wall itself instead of returning
the 429: it fires `oc2api.ps1 warp-reset`, which re-mints the system WARP
registration identity (~15 s), opens the models back up, and serves the retry.
The hook is on by default and is bounded: one reset in flight at a time, at
least 60 s between attempts, and the child is never killed mid-reset
(`OC_ROUTER_RESET=0` to disable; `OC_ROUTER_RESET_TIMEOUT_SEC` default 120,
30-300, only stops waiting; `OC_ROUTER_RESET_MIN_GAP_SEC` default 60, 10-600).
A post-reset success adds an `x-router-reset: done` response header, and
`GET /_router` gains a `reset` row (`enabled/lastAt/lastResult/attempts/refused`).
Refusals (the warp-reset outcome cap) and failures fall back to the normal
exhausted 429/502 response.

The chain is `OC_ROUTER_CHAIN` (comma separated) if you want a different order.
`node tools/router-selftest.mjs` proves the routing against a stub upstream and
spends no quota.

### Reasoning effort

`reasoning_effort` is a **per-request** field on `/v1/chat/completions`, so you
can change it without editing `config.json` or restarting the gateway. The
config value (`reasoning.effort`, default `high`) is only the fallback.

`tools\reasoning-bench.ps1` is the quick A/B: it measures the levels on 8 fixed
tasks (4 Roblox Studio / Luau coding tasks, 4 everyday tasks) with deterministic
rubrics.

`tools\reasoning-study.ps1` is the deeper study. It uses 12 tasks (6 Roblox, 6
everyday) tagged `basic` or `planning`, runs each level several times, and
reports:

- pass rate with a Wilson 95% interval, so you can see whether a difference is
  real at that sample size
- p50/p95 latency, mean tokens, mean reasoning tokens, and reasoning tokens as a
  share of the completion budget next to the provider's documented ratio
- the coefficient of variation of reasoning tokens: the same prompt can think
  ten times longer on one run than the next
- `basic` versus `planning` tiers, per-task rows, and every rubric miss
- empty answers, split into "spent the whole budget thinking" (`finish_reason:
  length`) and "emitted a tool call nobody could answer" (`tool_calls`)
- a modelled effort policy: fixed `low`, fixed `high`, and "start `low`, escalate
  only after a failed answer", compared on expected pass rate, ms, and tokens

```bat
powershell -File tools\reasoning-bench.ps1 -DryRun
powershell -File tools\reasoning-bench.ps1 -Efforts low,high -Runs 2
powershell -File tools\reasoning-bench.ps1 -Efforts low,high,medium -Runs 1 -MaxTokens 2600

powershell -File tools\reasoning-study.ps1 -DryRun
powershell -File tools\reasoning-study.ps1 -Efforts low,medium,high -Runs 2
powershell -File tools\reasoning-study.ps1 -Efforts none,minimal,low,medium,high,xhigh,max -Only daily-json -Runs 1
powershell -File tools\reasoning-study.ps1 -System 'Be terse. No planning. Answer with the code only.'
powershell -File tools\reasoning-study.ps1 -FromJsonl .usage-bench\study-20260101-120000.jsonl
```

Both write `.usage-bench\reasoning-<stamp>.jsonl` / `.usage-bench\study-<stamp>.jsonl`
plus a Markdown report. Responses that never arrive (quota 429, upstream
502/504, transport) are counted as errors rather than wrong answers; a 200 with
no visible text is counted as a failed answer, because retrying the same cap
would only truncate again. `-FromJsonl` re-renders a report from an existing
result file without sending a single request, which is how the numbers below
were recomputed.

Measured on this host with `deepseek-v4.1-flash-free`:

- At a 2600-token cap, `low` and `high` scored identically on the 8-task A/B
  (8/8 each), but `high` was ~30% slower and used roughly twice the tokens.
- In the 12-task study (2 runs each, 72 requests) the pass rates were `low`
  79.2%, `medium` 87.5%, `high` 79.2%, all with overlapping intervals: on a
  free tier with this much run-to-run noise, effort is not a reliable accuracy
  lever. `basic` tasks passed 94-100% at every level; the whole spread sat in
  `planning` tasks (37.5% at `low`, 75% at `medium`, 50% at `high`).
- The provider's documented ratio (`low` 20%, `medium` 50%, `high` 80% of the
  output budget on reasoning) is compressed in practice: measured shares were
  63%, 66%, and 76%. Even `low` spends most of its tokens thinking.
- Reasoning tokens are volatile: coefficient of variation 181% at `low`, 144%
  at `medium`, 135% at `high`. One prompt that answers in 2 s can take 30 s.
- Because reasoning tokens are billed inside `max_tokens`, a tight cap hurts the
  higher levels first: `high` lost points at 900-1200 tokens purely to
  truncation, and one task (`rbx-tokenbucket`, a multi-constraint purchase-flow
  design) burned the entire 2600-token cap on reasoning at every level and
  returned nothing.
- Escalating on failure beat both fixed levels in the model: 95.7% expected pass
  for ~7% more time than fixed `high` and ~24% more than fixed `low`.

Practical default: `low` for routine edits and tool-heavy loops, `medium` when a
task needs design decisions, `high` only when a first answer actually failed.
If a level keeps coming back empty, raise `max_tokens` before raising effort.

## GUI controls

`OpenCode Unlimited.cmd` opens the panel (windowless, tray-capable). Long
operations run in the background and stream into the output box; **Cancel**
stops the current one.

- **Tray menu** — Restore, Dashboard, Status, Start/Stop/Restart Gateway, Exit.
  Closing the window or pressing Esc hides it to the tray. Exit closes only the
  panel: the gateway (and queue proxy) keep running, and the next launch reuses
  them instead of restarting the session.
- **Test All** — runs `testall` in the background, so the UI stays responsive.
- **Config Editor** — validates JSON, refuses to save a broken file, keeps
  `config.json.bak`, and can load that backup back into the editor.
- **Copy Diag** — copies healthz, a config summary (no keys), and the log tail
  to the clipboard.
- **Support Bundle** — writes a redacted diagnostics zip under `support\`
  (doctor + status + logs).
- **WARP Diag** — shows pool counts and the distinct `/64` prefixes across the
  registered wgcf accounts.
- **Auto-Scale** (on by default) — when the gateway reports WARP pressure, it
  grows the wgcf account pool (throttled to once per 10 minutes).
- **Watchdog** (off by default) — restarts the gateway if it stops answering.
- **wgcf Scheduler** (off by default) — every 5 minutes runs `wgcf-fresh` for
  the selected model, so it actually rotates the system WARP block instead of
  only registering accounts.
- **Clear Picker** — clears the dropdown and marked list; it never deletes rows
  from `opencode.db`.

The API key and model list are read from `config.json` (`server_keys[0]`) and
`models.txt`, so changing either does not require editing the scripts.

## Config knobs (`config.json`)

| Key | Meaning |
|---|---|
| `anonymous` | `true`; use the anonymous free lane, no account or key |
| `warp.enabled` | `true`; free-lane traffic leaves through the WARP tunnel, no proxy |
| `warp.pool_size` | upper bound on WARP exits (1-32) |
| `warp.stack` | `ipv6` (default), `ipv4`, `dual` |
| `warp.source_ipv6` | optional IPv6 `/64` each exit binds its outer source from |
| `models.free_only` | `true`; expose and route only free models |
| `retry.max_attempts` | tries before returning the last upstream `429` |
| `proxies` | fallback egress list; `["direct"]` = no proxy |

Requires outbound **UDP to Cloudflare (port 2408)** for the tunnel. Startup is
fail-closed: if WARP cannot initialise, the gateway exits instead of quietly
serving from your own IP.

## Session picker / auto-continue

The GUI reads your recent sessions read-only from `opencode.db` (it never
touches the running TUI's lock) and lists them in the session dropdown:

- **Session dropdown** — recent sessions with title and age. The most recent
  session is marked with **★** (active). Pick one, then
  `Open OpenCode` launches `opencode -s <id> [--continue]` directly into it.
- **Ensure Ready** — checks the gateway health and runs a throwaway probe
  (`opencode <model> "a"`) on a no-session call. Tells you green/yellow/red
  without spending a real message on a known-bad gateway.
- **Restart + Continue** — confirms, restarts the gateway, waits for WARP
  readiness, verifies with a throwaway probe, then launches your selected
  session with `--continue`. If the pool is still saturated, it reports
  honestly instead of spinning forever.

### Session resume workflow

```
1. Pick a session from the dropdown
2. Click "Ensure Ready" — confirms the gateway + a clean WARP block
3. Click "Restart + Continue" — restarts, waits, verifies, resumes your chat
```

Or simply pick a session and click **Open OpenCode** — it launches immediately
without the readiness check (useful when you already know the gateway is up).

## wgcf multi-account WARP rotation

The free WARP pool is shared and can saturate. `oc2api.cmd fresh` rotates the
system `warp-cli` registration, but each cycle re-registers (adaptive waits,
~1-4 s typical) and Cloudflare rate-limits registration frequency.

**wgcf** (ViRb3/wgcf) registers independent WARP accounts directly via
Cloudflare's API and emits standard WireGuard profiles. Pre-registering N
accounts gives you a pool of ready-to-use `/64` blocks — rotation is instant,
no re-registration needed.

```
oc2api.cmd wgcf-download        :: download wgcf.exe (v2.3.1)
oc2api.cmd wgcf-register 8      :: register 8 WARP accounts via wgcf
oc2api.cmd wgcf-inventory       :: keep the stored clean set at 5 (refill at 4)
oc2api.cmd wgcf-scan-ports      :: find which WARP UDP ports carry data here; pins them
oc2api.cmd wgcf-list            :: list registered accounts
oc2api.cmd wgcf-fresh           :: rotate through wgcf accounts until clean
oc2api.cmd fresh                :: tries wgcf first, falls back to warp-cli
```

The GUI has matching buttons: **⬇ wgcf Download**, **📝 wgcf Register**,
**📋 wgcf List**. The existing **Fresh WARP Block** button now tries wgcf
rotation first before falling back to warp-cli.

Notes:
- `wgcf-register` adds to the existing pool (retries failed slots first, then
  extends past the high-water index). Registration is serial by default because
  Cloudflare throttles the registration API per source IP; failures retry with
  backoff and a shared on-disk gate, so the panel, a manual run, and autoscale
  back off from the same window.
- `wgcf-register N -NoScan` registers N accounts without the post-register
  probe and without the stale/reap purges. Use it on a network that drops
  WireGuard UDP: every probe there returns `NET`, so scanning adds no evidence
  and could reap blocks that are only unreachable. The accounts are unverified —
  run `wgcf-audit` on a network with working UDP 2408.
- `wgcf-scan-ports [account] [-Ports 988,2408] [-Timeout 6] [-Concurrency 4]
  [-NoSave]` sweeps the full WARP UDP port catalog through one account's own
  userspace tunnel (no system tunnel, no route change) and classifies each port
  `data`, `handshake` (peer replied but no data — the network blocks the data
  plane, not UDP), `no-handshake` (initiation sent, no reply) or `no-connect`.
  Ports that carry data are pinned in `wgcf-accounts/ports.json`, which every
  later probe and rotation tries first; the built-in defaults always stay in the
  order behind them, so a pin cannot strand the pool on another network. Nothing
  is pinned when no port carries data. Probes try `2408, 988, 1701, 4500, 500`
  by default — 988 is included because it answered a raw WARP handshake on a
  network where the four classics were silent.
- wgcf accounts live in `wgcf-accounts/account_NN/` with their
  `wgcf-account.toml` and `wgcf-profile.conf` (WireGuard config).
- Activation uses WireGuard (`wgcf-setup` installs it), so each account puts its
  own `/64` on the wire; in `warp-cli` mode the profiles are not used and
  rotation falls back to `warp-cli`.

### Clean inventory (1 verified spare, refill at 0)

The pool is managed as a set of **clean** accounts, not as a directory count:

- an account whose probe comes back unreachable is deleted in that same sweep
  (the probe already retried it on several peer ports first), as is one that
  answers `429`;
- an account that answers cleanly is kept — that is what rotation reuses;
- untested and stale accounts are scanned before anything new is registered;
- the panel re-verifies the next `8` stored clean accounts every `3` minutes
  (read-only userspace probes), so a small fresh buffer stays ready without
  scanning the whole pool;
- when the clean set drops to the low-water mark (`0`), the pool registers
  replacements until it is back at the target (`1`, ceiling `50`). This is the
  1:1 policy: one active block plus one verified spare, never an unverified pile.

Account *creation* has no ceiling — only the stored clean set does — so a thin
pool refills instead of refusing to grow. `wgcf-inventory [target] [low-water]`
runs a sweep by hand (`-DryRun` only plans it, `-Force` ignores the low-water
trigger); the panel scheduler does the same about every 10 minutes, and two
sweeps never run at once. When fresh-clean is already at the low-water mark the
scheduler shortens that cadence to about 2 minutes, so a verified window that
suddenly goes dark is refilled without a manual pick.

An all-unreachable sweep is ambiguous — the blocks may be dead, or the probe
path may be down. The sweep disambiguates with a control probe of one trusted,
non-active account (a pinned keep account, else the freshest stored-clean account
it did not test) through the same wireproxy path: a clean control means the batch
is genuinely dead and those accounts are reaped and replaced, while an
unreachable control keeps the pool. If no control account is left, three
consecutive all-unreachable sweeps over the same names is taken as proof the
blocks died, so a real outage still recovers and a transient one never wipes the
pool.

**Exhaustion refill.** Deleting an account also books a replacement. A
confirmed `429` (quota burn) books **+2** so the pool nets a buffer, while an
unreachable or activation-dead block books **+1** (a straight replacement).
The debt is persisted in `wgcf-accounts\refill-debt.json` and settled at the
end of a rotation pass once a clean block is active, or by the next
`wgcf-inventory`/autoscale sweep - so a crash between delete and refill cannot
lose the obligation. Growth still stops at the ceiling (`50`), and a forced
`wgcf-use` pick pauses refill until it has the wire.

**The picker stays usable while a sweep runs.** Choosing an account (`wgcf-use`
with an id, or with no argument to take the freshest verified-clean block that
is not already active; auto-selection stays within the `5` freshest verified
blocks even when older 200s are still inside the freshness window) writes `wgcf-accounts\use-requested`, which every long runner
checks between steps: a rotation, a donor registration batch, a probe wave and
the refill loop all stop at their next checkpoint and hand the wire over instead
of making you wait for the whole sweep. The marker stays alive for a short grace
window after a successful pick, so a sweep that was mid-wave cannot restore its
own account over yours; if the pick fails it is cleared and the previous egress
is restored. In the panel, `wgcf-use`/`wgcf-next`/`wgcf-resume` are queued ahead
of other commands for the same reason.

**One writer, and it is visible.** Only tunnel-installing work (`fresh`,
`wgcf-register`, `wgcf-fresh`, `wgcf-use`, `wgcf-resume`, `wgcf-cleanup`,
`autoscale`) takes the tunnel lock; the userspace probe wave does not, so it
never queues behind a live tunnel. The lock is reentrant, so growth reached from
inside a rotation (`rotation -> autoscale -> inventory -> register`) reuses the
same handle instead of leaking one. While another process owns the wire,
`wgcf-list` prints `tunnel lock: held by <label> for NmSs` (amber past 5 min, red
past 8), and a long wait prints `waiting for the wgcf tunnel lock (<label>) - Ns`
every few seconds instead of looking frozen. A stale owner file from a crashed
run is ignored whenever the lock is actually free.

## Notes

- There is no second gateway, standby install, or failover daemon. If the panel
  or `oc2api.ps1` is broken, use the Lite app (`OpenCode Unlimited Lite.cmd`):
  it drives its own pinned engine copy against the same gateway, config, and
  account pool. Remove a leftover standby by deleting the `standby\` folder and
  the `OpenCode Unlimited HA` scheduled task.
- WARP's pool is shared. If a region's exits are saturated, the gateway keeps
  churning fresh exits; retrying a model usually lands on a clean `/64` (that is
  exactly what happened with `big-pickle` here — first call `429`, second `PONG`).
- To get a stable, unshared egress, set `warp.source_ipv6` to an IPv6 `/64`
  routed to this host (needs `stack: "ipv6"` and native IPv6).
- Add a shortcut to `shell:startup` running `oc2api.cmd start` if you want the
  gateway always on.
- `oc-reset` (the egress prober) and `oc-rotate` (the account switcher) are now
  obsolete for this purpose — the quota is per egress block, and this gateway
  supplies fresh blocks directly.
