# oc-unlimited

OpenCode's free models with **no account and no quota wall**, on Windows.

A local OpenAI-compatible gateway (`opencode2api`) serves OpenCode's free models
through the **anonymous lane** and rotates its own **userspace Cloudflare WARP
IPv6 exits**. Wire your OpenCode at it and `deepseek-v4.1-flash-free`,
`big-pickle`, `glm-5.3-flash-free` and friends just answer.

## Install (Windows 10/11 x64, one click)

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

## Why this works when IP rotation alone didn't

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
  config.example.json                  template; setup.ps1 seeds config.json from it
  config.json                          generated gateway config (local key + WARP pool)
  models.txt                           free-model list (GUI picker + Test All)
  oc2api.ps1 / oc2api.cmd              start/stop/status/test/logs/run
  oc2api.log / oc2api.log.err          gateway logs
  oc2api.pid                           running gateway PID
  opencode2api_v1.4.7_windows_amd64\
    opencode2api.exe                   the gateway (v1.4.7, sha256-verified)
```

## Use

```bat
cd /d "%USERPROFILE%\oc-unlimited"    :: adjust to where you extracted the folder

oc2api.cmd start                 :: start the gateway (background, hidden)
oc2api.cmd status                :: WARP pool + exposed models
oc2api.cmd test big-pickle       :: one-shot prompt through the gateway
oc2api.cmd testall               :: try every model in models.txt
oc2api.cmd warp-diag             :: WARP pool + /64 exit diversity
oc2api.cmd doctor                :: read-only health/consistency check (exit 1 on FAIL)
oc2api.cmd doctor --json         :: same checks as JSON (exit still reflects FAIL)
oc2api.cmd doctor --fix          :: repair pid/key/models drift + temp leftovers only
oc2api.cmd support               :: redacted diagnostics zip in support\
oc2api.cmd doctor-schedule install :: weekly Sunday 03:00 doctor + testall task
oc2api.cmd queue start           :: Node sidecar on :8082 (4 concurrent, 32 deep)
oc2api.cmd queue on|off          :: route opencode.jsonc through the queue / back
oc2api.cmd autoscale             :: grow the wgcf pool if WARP is under pressure
oc2api.cmd proxies-test          :: validate proxies.txt
oc2api.cmd logs                  :: tail the log
oc2api.cmd restart               :: bounce it
oc2api.cmd stop                  :: stop it
oc2api.cmd run                   :: ensure it is up, then open OpenCode
oc2api.cmd run "C:\path\to\project" --continue
```

`start` waits for `/healthz` to report ready (WARP registration takes a few
seconds) and fails loudly instead of silently falling back.

Dashboard / config UI while it runs: <http://127.0.0.1:8081> (`admin` /
`change-this-admin-password`). Change it in `config.json` -> `webui` before
moving `webui.listen` off `127.0.0.1`.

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
the previous copy as `oc-quota.bak-<timestamp>`.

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

### Which model to use now

Both paths work; pick either:

| Model ID | Path | Needs |
|---|---|---|
| `opencode/deepseek-v4.1-flash-free` | your account → system WARP (MASQUE) | a clean block (`oc2api.cmd fresh`) |
| `opencode-unlimited/deepseek-v4.1-flash-free` | local gateway → its own WARP pool | the gateway running |

The gateway rotates internally and doesn't depend on the system client's state,
so it is the lower-maintenance default. The system path is the one to reach for
if you ever want to drop the gateway entirely.

### Reasoning effort

`reasoning_effort` is a **per-request** field on `/v1/chat/completions`, so you
can change it without editing `config.json` or restarting the gateway. The
config value (`reasoning.effort`, default `high`) is only the fallback.

`tools\reasoning-bench.ps1` measures the levels on a fixed task set (4 Roblox
Studio / Luau coding tasks, 4 everyday tasks) with deterministic rubrics:

```bat
powershell -File tools\reasoning-bench.ps1 -DryRun
powershell -File tools\reasoning-bench.ps1 -Efforts low,high -Runs 2
powershell -File tools\reasoning-bench.ps1 -Efforts low,high,medium -Runs 1 -MaxTokens 2600
```

It writes `.usage-bench\reasoning-<stamp>.jsonl` and a Markdown report with pass
rate, latency, completion tokens and reasoning tokens. Responses that never
arrive (quota 429, upstream 502/504, transport) are counted as errors rather
than wrong answers, and each rubric miss names the pattern that was missing.

Measured on this host with `deepseek-v4.1-flash-free` at the same token budget,
`low` and `high` scored identically on correctness (8/8 each at a 2600-token
cap), but `high` was ~30% slower and used about twice the tokens. At a tight
cap (900-1200 tokens) `high` lost points only because its reasoning tokens
counted against `max_tokens` and truncated the answer. Use `low` for routine
edits and tool-heavy loops, `high` when a task needs real planning.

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
oc2api.cmd wgcf-list            :: list registered accounts
oc2api.cmd wgcf-fresh           :: rotate through wgcf accounts until clean
oc2api.cmd fresh                :: tries wgcf first, falls back to warp-cli
```

The GUI has matching buttons: **⬇ wgcf Download**, **📝 wgcf Register**,
**📋 wgcf List**. The existing **Fresh WARP Block** button now tries wgcf
rotation first before falling back to warp-cli.

Notes:
- `wgcf-register` registers up to 4 accounts in parallel (each in its own
  directory), then retries any parallel failure once sequentially, so a burst
  rate-limit does not lose the batch.
- wgcf accounts are stored in `wgcf-accounts/account_NN/` with their
  `wgcf-account.toml` and `wgcf-profile.conf` (WireGuard config).
- WireGuard client is not required — wgcf registers via Cloudflare's API
  directly. Activation uses `warp-cli connect` (must be installed).
- If you install the WireGuard Windows client, you can manually import
  `wgcf-profile.conf` for standalone tunnel use.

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
