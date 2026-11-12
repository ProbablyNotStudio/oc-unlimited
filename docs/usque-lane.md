# usque lane — reference

A pool of Cloudflare WARP (MASQUE/Connect-IP) exits, each a loopback SOCKS5 listener
backed by its own registered `/64`, rotated on a timer and on upstream pressure.

The lane exists for one reason: opencode's free tier meters usage per **egress block**
(IPv6 `/64`, IPv4 `/32`) with a 30-minute window. Eight distinct blocks extend the runway;
rotation replaces the oldest identity so the pool keeps producing fresh blocks.

---

## 1. Topology

```
consumer (gateway / your program)
        │  socks5h://127.0.0.1:<port>
        ▼
 ┌──────────────────────────────────────────────────────────┐
 │ usque.exe (v4.2.1)  socks --http2 --always-reconnect      │
 │   -c <identity>.json -b 127.0.0.1 -p <port>               │
 │   -d 1.1.1.1 -d 1.0.0.1                                   │
 └──────────────────────────────────────────────────────────┘
        │  MASQUE / Connect-IP over TCP/443
        ▼
 Cloudflare edge ──► distinct egress /64 per identity
```

Eight exits by default, ports `41100`–`41107`. The base moves and ports are reassigned on
rebuild, so **never hardcode a port**; read it from state.

`l4` mode (`l4-socks`, QUIC over UDP/443) is faster in theory but UDP/443 is blocked on
this network — an isolated single-exit probe timed out at the SOCKS negotiation. Treat
`http2` as the only viable transport here.

---

## 2. Components

| Path | Role | Notes |
|---|---|---|
| `%LOCALAPPDATA%\oc-unlimited\usque\usque.exe` | client binary | v4.2.1, 13,038,080 B |
| `%LOCALAPPDATA%\oc-unlimited\usque-accounts\exit*.json` | registered identities | one ECDSA P-256 key per identity |
| `...\usque-accounts\standby\standby-*.json` | pre-registered spares | target 2, oldest consumed first |
| `<repo>\usque-pool.json` | lane state | the contract; see §4 |
| `<repo>\usque-block-changes.jsonl` | `/64` change ledger | append-only, gitignored |
| `<repo>\oc2api.ps1` | engine and CLI | `usque-*` verbs |
| `<repo>\warp-failover.ps1` | supervisor | 300 s tick: auto-rebuild, maintain, rotate |
| `<repo>\config.json` | gateway proxy list | `proxies[]` of `socks5://127.0.0.1:<port>` |
| `127.0.0.1:8080/healthz` | gateway health | `proxies.total`, `proxies.healthy` |
| `127.0.0.1:8081` | gateway web UI | request stats, key pool, node health |

The gateway is `opencode2api` v1.4.7 listening on `127.0.0.1:8080`. Its UI does not expose
per-exit `/64`s; use `usque-blocks` for that.

---

## 3. Identity file

One JSON per registered identity (values shown are placeholders):

```json
{
  "private_key": "<base64 ECDSA P-256 private key>",
  "endpoint_v4": "162.159.198.2",
  "endpoint_v6": "2606:4700:103::2",
  "endpoint_h2_v4": "162.159.198.2",
  "endpoint_h2_v6": "",
  "endpoint_pub_key": "-----BEGIN PUBLIC KEY-----\n...\n-----END PUBLIC KEY-----\n",
  "id": "<uuid>",
  "access_token": "<uuid>",
  "ipv4": "172.16.0.2",
  "ipv6": "2606:4700:110:8a2b:...:c947"
}
```

- `private_key` + `id` + `access_token` are the registration. Losing the file loses the identity.
- `endpoint_h2_v4` is what `--http2` uses; `endpoint_h2_v6` is empty by default.
- The inner `ipv4`/`ipv6` are tunnel addresses, not the egress address. Egress is measured by
  the trace probe (`ip=` in `curl https://www.cloudflare.com/cdn-cgi/trace`).

---

## 4. State contract — `usque-pool.json`

```json
{
  "enabled": true,
  "auto": true,
  "created": 1794467974,
  "count": 8,
  "base_port": 41100,
  "mode": "http2",
  "preferred_mode": "http2",
  "rotate_minutes": 15,
  "warp_was_running": true,
  "gateway_was_running": true,
  "prev": { "proxies": ["direct"], "proxyfile": "" },
  "exits": [
    {
      "index": 1,
      "port": 41100,
      "pid": 11488,
      "config": "C:\\Users\\<you>\\AppData\\Local\\oc-unlimited\\usque-accounts\\exit-replace-20261112153506-3.json",
      "ip": "2a09:bac5:4fa2:2e1e::498:73",
      "healthy": true,
      "mode": "http2",
      "created_at": 1794467959,
      "replaced_at": 1794468965,
      "source": "register",
      "subnet": "2a09:bac5:4fa2:2e1e"
    }
  ],
  "last_pressure_rotate": 1794470448,
  "last_rotate": 1794470448,
  "log_offset": 60001
}
```

| Field | Meaning |
|---|---|
| `enabled` | lane owns egress; WARP is stopped on purpose |
| `auto` | supervisor may rebuild when unhealthy |
| `count` | desired exit count |
| `base_port` | first candidate port; actual ports are scanned from here (+200) |
| `mode` / `preferred_mode` | active transport / transport to restore on rebuild |
| `rotate_minutes` | timed rotation interval (default 15) |
| `warp_was_running` | whether `usque-stop` should restart CloudflareWARP |
| `gateway_was_running` | whether `usque-stop` should restart the gateway |
| `prev.proxies` | gateway proxy list to restore on stop |
| `exits[].ip` | last measured egress address |
| `exits[].subnet` | first four hextets (`/64`) |
| `exits[].source` | `register`, `standby`, `replace`, `refresh`, `revive` |
| `exits[].created_at` / `replaced_at` | Unix seconds |
| `log_offset` | persisted `oc2api.log` offset for pressure detection |

Stable for consumers: `enabled`, `count`, `mode`, `exits[].port`, `exits[].healthy`,
`exits[].ip`, `exits[].subnet`. Everything else is internal bookkeeping.

---

## 5. CLI

Run from the repo root.

| Command | Effect |
|---|---|
| `.\oc2api.ps1 usque-pool [count] [l4\|http2] [-Fresh]` | rebuild; `-Fresh` kills every existing usque process first |
| `.\oc2api.ps1 usque-stop` | stop lane, restore gateway proxies and WARP |
| `.\oc2api.ps1 usque-status` | mode, exits, blocks, standby, gateway |
| `.\oc2api.ps1 usque-blocks [-Watch]` | per-exit `/64` and change history |
| `.\oc2api.ps1 usque-standby [refill]` | standby pool state / refill now |
| `.\oc2api.ps1 usque-maintain [rotate-min] [-NoRotate]` | one maintenance pass |
| `.\oc2api.ps1 usque-mode <l4\|http2>` | switch transport in place |
| `.\oc2api.ps1 usque-auto` | supervisor entry point |

`usque-status` sample:

```
  usque lane : ACTIVE (http2)
  transport  : 8 exits (l4 0, http2 8); fallbacks 1 live, 3 total
  blocks     : 8 distinct /64; last change 11:02:20
  standby    : 2/2 registered
  exits      : up [http2] -> 2a09:bac5:4fa2:2e1e::498:73
  gateway    : proxies 8/8 healthy
```

Exit codes follow the dispatcher: `0` success, `1` failure.

---

## 6. Dependencies

**Hard**

- Windows, PowerShell 5.1.
- Outbound **TCP/443** to `162.159.198.2` (`http2` mode). `l4` additionally needs UDP/443,
  which is blocked here.
- `CloudflareWARP` service installed. The lane stops it while active; service control needs
  elevation. Binding loopback SOCKS does not.
- Writable `usque-pool.json`, `config.json`, accounts directory.

**Not required**

- Inbound ports, firewall rules, LAN exposure, admin for normal operation, any hosted service.

**Mutually exclusive with**

- The WARP/wgcf lane. The engine refuses WARP rotation while the usque lane is enabled.

---

## 7. Lifecycle

1. **Start** — scan free ports, start listeners immediately (WARP still up avoids the
   supervisor racing in), write the marker, stop `CloudflareWARP`, probe each exit for
   `warp=on` and an egress address, retry failures with transport fallback, write healthy
   exits to state, write `config.json` proxies, restart the gateway.
2. **Maintain** (supervisor tick, ~5 min) — refresh egress addresses, revive dead exits,
   append missing healthy ports to the gateway proxy list, rotate on pressure, refill standby.
3. **Rotate** — every `rotate_minutes`, replace the oldest exit: prefer a standby identity,
   else register, start on the same port, verify the new `/64` differs from every other
   exit. A failed replace still counts against the interval.
4. **Pressure** — a `429`/`403`/`FreeUsageLimitError` in the gateway log within 120 s and
   outside a 60 s cooldown triggers a rotation pass.
5. **Stop** — take the stop lock, write `enabled=false`/`auto=false` first, kill exits, wait
   up to 10 s and report survivors, restore `prev.proxies`, restart the gateway, restart
   WARP only if `warp_was_running`.

---

## 8. Quota model

- Quota is keyed to the **egress block**, not the account: IPv6 `/64`, 30-minute window.
- `capacity ≈ count × B`, where `B` is the free allowance per `/64`.
- `renewal ≈ B / rotate_minutes` — one fresh block per pass.
- 8 exits at 15 minutes: 8 identities cycle in ≈ 2 hours; each identity returns after 2 hours,
  well past the 30-minute window.
- **Verified 2026-11-12:** a 429 is usually a *shaping* refusal, not exhaustion. A fresh
  identity on a brand-new `/64` still answered `FreeUsageLimitError` to a raw body, while
  `opencode run` through the gateway returned 200 in 2.7 s (`tier=zen`, `attempts=1`,
  `legs="anon:200:2641ms@***"`). The gateway shapes anonymous requests with the official
  OpenCode system prompt and tool set, so shaped traffic passes where raw traffic does not.
- Exit-level 429s still happen and are handled: one observed request logged `attempts=3` and
  `legs="anon:429:2633ms@*** anon:429:2483ms@*** anon:200:4284ms@***"` before succeeding. The
  gateway visits exits up to `max_anonymous_exits` and surfaces an error only when every
  attempt is refused.

---

## 9. Wiring a program

### Read state (recommended)

```powershell
$root  = 'C:\Users\ace12\OneDrive\Desktop\OpenCode\oc-unlimited'
$state = Get-Content (Join-Path $root 'usque-pool.json') -Raw | ConvertFrom-Json
if (-not $state.enabled) { throw 'usque lane is stopped' }

$exits = @($state.exits | Where-Object { $_.healthy -and $_.ip } | Sort-Object index)
if ($exits.Count -eq 0) { throw 'no healthy usque exits' }

$proxy = 'socks5h://127.0.0.1:{0}' -f $exits[0].port
```

Rules:

- Use `socks5h://` (remote DNS); the exits resolve through the tunnel.
- Re-read on `LastWriteTime` change. Ports move on rebuild; `/64`s move on rotation.
- Round-robin across exits for parallel work; keep one port for a request chain.
- Probe once before a long job rather than trusting `healthy` blindly.
- Prefer state over `config.json`: the gateway's proxy list can lag one maintain pass.

### Cycle exits with failover

```powershell
$idx = 0
function Get-ExitProxy {
  param($Exits)
  for ($i = 0; $i -lt $Exits.Count; $i++) {
    $e = $Exits[($script:idx + $i) % $Exits.Count]
    $p = 'socks5h://127.0.0.1:{0}' -f $e.port
    $trace = & curl.exe -s --max-time 8 --socks5-hostname ('127.0.0.1:{0}' -f $e.port) https://www.cloudflare.com/cdn-cgi/trace 2>$null
    if ($trace -match 'warp=on' -and $trace -match 'ip=') {
      $script:idx = ($script:idx + $i + 1) % $Exits.Count
      return $p
    }
  }
  throw 'all usque exits failed the probe'
}
```

### Any language

- `curl`: `--socks5-hostname 127.0.0.1:<port>`
- Python `requests`: `proxies={"https": "socks5h://127.0.0.1:<port>"}` (needs `requests[socks]`)
- Node: `undici` `ProxyAgent('socks5h://...')` or `socks-proxy-agent`
- Env: `ALL_PROXY=socks5h://127.0.0.1:<port>` — remember to unset it; a stale `ALL_PROXY`
  is the most common "network is broken" cause.

### Concurrency

- Every transition takes the mutex `Local\OCUnlimitedUsqueLane`. If you start/stop the lane
  from your own tool, acquire the same name or you will race a rebuild.
- `usque-pool -Fresh` kills **every** usque process under the install root. Never run it
  concurrently with another start/stop.
- The lane and WARP/wgcf are mutually exclusive.

### Gateway vs direct free endpoint (verified)

Use the gateway (`http://127.0.0.1:8080/v1/chat/completions` with a `server_keys` value) or the
official CLI (`opencode run -m opencode-unlimited/<model>`) — both send officially shaped
traffic and pass.

If you point your own client at a usque SOCKS port and call the free endpoint directly, you must
replicate official OpenCode shaping (system prompt and tool vocabulary). A minimal JSON body is
rejected with `FreeUsageLimitError` / 429 no matter how fresh the egress `/64` is — verified with
a fresh registration and the same minimal body.

Consequence: a 429 from a hand-written probe says nothing about lane health. Judge the lane with
a shaped completion through the gateway, not with a raw canary.

---

## 10. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `usque-blocks` shows `changed -` for recent exits | last change predates the stamping code | run `usque-maintain` once; new rows stamp `replaced_at` |
| exit has no `ip`, trace empty | probe failed at startup | `usque-maintain`, or `usque-replace` that port |
| gateway `proxies 1/1` while 8 exits live | the list was written when only one exit was healthy | next maintain pass appends missing ports and restarts the gateway |
| 429 on every exit | blocks burned, or an unshaped direct request | use the gateway/CLI; a direct client must send official shaping |
| `l4` reports "did not carry WARP traffic" | UDP/443 blocked on this network | use `http2` (`usque-mode http2`) |
| lane start/stop never returns | spawned children inherit the console pipe | run via `Start-Process` with redirected out/err files; supervisor bounds the child and accepts a complete lane |
| WARP still stopped after `usque-stop` | stale `warp_was_running=false` | `Start-Service CloudflareWARP` manually, or start the lane and stop it again |
| ports moved after a rebuild | `Get-UsquePort` skips still-bound ports | expected; read ports from state |
| `usque-pool` says "already active" | fast-skip when enabled + active + same count and no mode requested | pass a mode or `-Fresh` |

Diagnostics that do not change state:

```powershell
.\oc2api.ps1 usque-status
.\oc2api.ps1 usque-blocks
Get-Content .\usque-pool.json -Raw
curl.exe -s --socks5-hostname 127.0.0.1:41100 https://www.cloudflare.com/cdn-cgi/trace
Invoke-RestMethod http://127.0.0.1:8080/healthz
Get-Process usque | Select-Object Id, StartTime
Get-Content "$env:LOCALAPPDATA\oc-unlimited\usque-accounts\logs\*.err" -Tail 20
```

---

## 11. Block ledger

`usque-block-changes.jsonl` — one JSON object per line, appended only when the `/64`
actually changes:

```json
{"time":1794452540,"port":41115,"old_subnet":"2a09:bac5:4fa1:16d2",
 "new_subnet":"2a09:bac5:4fa3:16dc","source":"","reason":"refresh"}
```

`reason` ∈ `replace`, `refresh`, `revive`. `usque-blocks -Watch` re-renders every 5 s. The
ledger is runtime state and is gitignored; it is not a backup of identities.

---

## 12. Versions

| Tag | Change |
|---|---|
| v1.8.4 | timed rotation 15 min (was 30) |
| v1.9.0 | http2-default hardening; listener ownership |
| v1.9.1 | `preferred_mode`, batched probes, serialized stop |
| v1.9.2 | listener-ownership proof, shared probe batch, stop verification |
| v1.9.3 | `-Fresh` sweep, honest mode mix, gateway proxy refresh, late-child success |
| v1.10.0 | standby registration pool, pressure-driven rotation |
| v1.11.0 | `usque-blocks`, `/64` change ledger |
| v1.11.1 | ledger stamps on refresh/revive, status falls back to ledger tail |
| v1.11.2 | GUI Blocks button |
| v1.11.3 | GUI row layout rebalance |

---

## 13. Limitations

- One machine, one lane. Two supervisors would fight over the same ports and mutex.
- Identities are not portable across machines without copying the account directory; the
  registration binds the key pair, not the host.
- `/64` selection is Cloudflare's; you cannot request a specific block.
- Rotation is either timed or pressure-driven. There is no per-request quota accounting —
  the free tier does not publish remaining allowance. A 429 is a signal, not proof of
  exhaustion: an unshaped request is refused even on a fresh `/64` (see §8).
- `l4` remains implemented but unusable on networks that drop UDP/443.

---

## 14. Install and bootstrap

1. **Prerequisites** — `setup.ps1` (invoked by `setup.cmd`) self-elevates and installs/checks
   what the lane needs: PowerShell, the WARP service, and the gateway binary and config.
2. **Client** — `usque.exe` lives in `%LOCALAPPDATA%\oc-unlimited\usque` alongside its
   `README.md`, release zip, and `checksums.txt`.
3. **Identity** — registration is `usque register` followed by `usque enroll`. The engine
   wraps this in `Register-UsqueExit`: reuse an existing config with a private key, else three
   attempts with 5/10/20 s backoff. A standby identity is the same file produced earlier and
   parked in `usque-accounts\standby`.
4. **First start** — `.\oc2api.ps1 usque-pool 8 http2`. The pass registers 8 identities,
   binds 8 listeners, verifies each egress, writes `config.json`, and restarts the gateway.

Nothing needs to be downloaded at run time; identities are created once and reused.

## 15. Boot persistence and recovery

- A scheduled task named **OpenCode Unlimited** runs at logon with
  `RunLevel HighestAvailable`:
  `powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File <repo>\oc-unlimited-gui.ps1 -NoConsole`.
- The panel, once started, brings the gateway up (`Run-Mgr @('start') 'startup: start gateway'`)
  and, when `usque-pool.json` says `enabled=true`, the supervisor rebuilds the lane on its
  ~300 s tick.
- If the task is missing, the GUI creates it on demand; if task registration is unavailable it
  falls back to a Startup shortcut at
  `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\OpenCode Unlimited.lnk`.
- `Start-Gateway` repairs a stale lane first, refuses to spawn a second instance when a live
  pid is healthy or younger than 300 s, clears proxy environment variables, then waits up to
  90 s for `/healthz`.
- After a reboot with the task disabled: run `.\oc2api.ps1 usque-pool 8 http2` manually, or
  start the panel and press Start.

## 16. Logs and runtime artifacts

| File | Contents |
|---|---|
| `<repo>\oc2api.log`, `.err` | gateway stdout/stderr, including 429/403 lines used for pressure rotation |
| `<repo>\warp-failover.log` | supervisor decisions: auto rebuild, rotation, late children, failures |
| `<repo>\oc-unlimited-gui.log` | panel actions and manager output |
| `<repo>\usque-block-changes.jsonl` | `/64` change ledger |
| `<repo>\usque-pool.json` | lane state |
| `...\usque-accounts\logs\<port>.out/.err` | per-exit client output; the first place to look for SOCKS negotiation errors |
| `%TEMP%\oc-usque-auto-*.out/.err` | supervisor child output, deleted after the run |

## 17. Security posture

- Listeners bind `127.0.0.1` only; nothing is exposed to the LAN or the internet.
- SOCKS5 has **no authentication**. Any local process under any user that can reach the port
  can use the exits, attribute traffic to your `/64`s, and burn quota. Treat the ports as
  trusted-local.
- `usque-accounts\*.json` contain private keys and access tokens. Keep that directory
  user-private; never commit it. The repo ignores `usque-block-changes.jsonl` but the account
  directory lives outside the repo for this reason.
- The gateway keeps its own key material in `config.json`; the lane never reads it.

## 18. Teardown

```powershell
.\oc2api.ps1 usque-stop          # kills exits, restores gateway proxies, restarts WARP if it was up
Unregister-ScheduledTask -TaskName 'OpenCode Unlimited' -Confirm:$false   # optional: no boot start
```

To remove the lane entirely: stop it, delete `usque-pool.json`, `usque-block-changes.jsonl`,
and `%LOCALAPPDATA%\oc-unlimited\usque-accounts`, then start the lane again if you want fresh
identities. Removing identities without stopping first leaves orphan listeners; run
`usque-stop` (or `usque-pool -Fresh`) first.

## 19. Wrappers and shortcuts

| Entry point | Purpose |
|---|---|
| `oc2api.cmd` | short launcher for `oc2api.ps1` from Explorer/terminal |
| `oc2api.ps1 <verb>` | the engine and CLI |
| `oc-on.cmd`, `oc-off.cmd` | start/stop the whole stack |
| `OpenCode Unlimited.cmd` | panel launcher (`-NoConsole` skips a console window) |
| `oc-unlimited-gui.ps1` | tray/panel: status, lane buttons, Blocks view, Rotation |
| `start-lane.out/.err` | output files when a lane start runs detached (avoids the pipe hang) |
