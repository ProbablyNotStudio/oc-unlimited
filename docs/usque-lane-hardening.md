# Usque Lane Hardening — Deep Task Spec (v2, second-pass audit)

Status: draft, no code written. Target: `ofm-toggle`, after `v1.13.99`.
Scope: the usque MASQUE lane (`oc2api.ps1`, `oc-unlimited-warp.ps1`, `tools\warp-autostart.ps1`), egress only.

> v2 adds a second audit pass. The headline finding: **the lane is not self-contained.**
> It only carries traffic on this machine because `config.json` was hand-edited to
> `warp.enabled=false`. The start path never does that.

## 0. Second-pass findings (deepest first)

| # | Finding | Evidence | Impact |
|---|---|---|---|
| D1 | **Lane start never pauses the gateway WARP pool.** `Start-UsquePool` writes proxies but never sets `warp.enabled=false`; the pool outranks `config.json.proxies`. `Suspend-GatewayWarpPoolForLane` exists but is only called by the wgcf app-lane path. | `Start-UsquePool` `oc2api.ps1:8210-8428`; suspend defined `:9289`, callers only `:9243`, `:9377`; `Get-GatewayWarpEnabled` `:2211` | On a default config the lane starts but the gateway still egresses via the WARP pool; the final `Restart-GatewayForProxies` also fails-closed because WARP cannot initialise here, so the lane rolls back. **Current working state depends on a manual edit.** |
| D2 | **`usque-auto` is structurally inert in default scope.** It returns before doing anything when `Test-AppOnlyLane` is true, which is the default (`$script:AppOnlyLanes=$true`). | `Invoke-UsqueAuto` `:10041-10050`; `Test-AppOnlyLane` `:9134-9147` | "auto=true" never rebuilds after reboot/crash. `warp-failover.ps1` is the only caller and is not running. Reboot = enabled state, dead pids, dead proxies, no rebuild. |
| D3 | **Usque paths restart the gateway instead of hot-reloading.** `Apply-GatewayProxies` (CSRF reload, in-flight safe) exists, but start/append/dupe-retire/maintain-refresh call `Set-GatewayUsqueProxies` + `Restart-GatewayForProxies` (Stop+Start). | `Apply-GatewayProxies` `:8151`; restarts at `:8403`, `:8695`, `:8777`, `:9019` | Every append kills in-flight SSE. State has `target_count=6`, `distinct=5`, so the first maintain pass **will** append an exit and restart the gateway. A 5-min timer makes that automatic. |
| D4 | **Rotation cadence math does not hold.** `Invoke-UsqueMaintain` rotates at most one exit per call; `rotate_minutes=15`, `tick=period/count=180s`. A 5-min panel timer yields a ~25-min full cycle, not 15. `last_rotate` is 71 min old, so one pass refreshes only one exit. | `Select-UsqueRotationTarget` single target `:7522`; tick `:7467-7481`; maintain `:8910-8959` | "15-minute rotation" is really 25+ min with a 5-min timer, and bursty catch-up is impossible. |
| D5 | **Unbounded scratch configs and logs.** Every replace/append writes `exit-replace-*`/`exit-append-*` config + per-config `.out/.err`; nothing deletes them. v1.13.97 purged 551 by hand but added no sweep. | config naming `:8494`, `:8628`; no removal path (`Select-String` finds only writers) | Measured now: 57 configs, 1156 log files. With real rotation: hundreds/day, thousands over weeks. |
| D6 | **Health split-brain.** Panel `Get-UsqueLaneOn` = enabled + `healthy` + alive; engine `Test-UsqueLaneActive` = enabled + alive only. | panel `:1279-1295`; engine `:7366-7378`; supervisor `warp-failover.ps1:135-149` | Alive-but-unhealthy exits: panel un-blocks rotation buttons the engine refuses (silent exit 3). All pids dead: engine declares lane inactive and allows WARP/wgcf rotation while `config.json` still points at usque ports. |
| D7 | **Strip shows the wrong egress.** The probe tries the system WARP proxy (`:40000`) then `--noproxy '*'` direct; it never uses a usque port. | panel status script `:854-862`; identity `:263-285` | On the usque lane the "ID"/egress is the host IPv4 (or empty), not the lane `/64`. Identity churn tracks the wrong address. |
| D8 | **Pressure rotation is probably dead.** It tails `oc2api.log` for `FreeUsageLimitError|\"status\":429|\"status\":403`; the gateway logs routed requests with a final `\"status\":200` after internal retries. Current log (22 KB) has zero of those markers. | `Test-UsqueUpstreamPressure` `:7782-7822`; log sample `oc2api.log` | A burned block waits for timed rotation; the reactive path never fires. |
| D9 | **Boot order has no lane step.** `warp-autostart.ps1` starts the router, then the panel; the panel starts the gateway. Nothing rebuilds the lane first. | `tools\warp-autostart.ps1:7-17`; `Maybe-StartGateway` panel `:1454` | After reboot the gateway starts on dead loopback proxies before any lane recovery. |
| D10 | **Cancel matcher is over-broad and latent.** `if ($label -match 'usque') { Stop-UsqueCleanup }` in Cancel and FormClosing. | panel `:1405`, `:1549` | Any future usque sub-command run through the runner (maintain/refresh/replace/blocks) stops the whole lane on Cancel/close. |
| D11 | **Stuck-gateway restart (v1.13.99) can churn without repairing.** Restarting a gateway whose config points at dead loopback proxies changes nothing; if it reports ready with unhealthy proxies, the restart never fires. | panel `Maybe-StartGateway` `:1454-1468`; `/healthz` ignores proxy health in `Update-Health` `:416-428` | 180 s restart loop with no egress, or silent permanent failure. |
| D12 | **Stop cannot clean up without a readable state file.** Missing/corrupt `usque-pool.json` makes stop return "not configured" and leave pids + dead proxies. | `Stop-UsquePool` `:9960-9963` | Rare (atomic writes) but unrecoverable from the panel. |
| D13 | **Purity false alarm on system-impact transitions.** Starting the lane stops `CloudflareWARP`, which can change the default route; `Assert-Purity` flags route changes. | `Assert-Purity` panel `:369-376` | Cosmetic warning after every lane start/stop. |
| D14 | **Registration rate vs standby=0.** Real rotation = one fresh WARP registration per tick (~20/h, ~480/day) while `UsqueStandbyTarget=0`; the register breaker is the only brake. | `:7479`, `:7278`, `Register-UsqueExit` `:7654` | Possible upstream registration throttling; design tension with v1.13.97's no-standby decision. |
| D15 | **Snapshot ownership can clobber another lane.** `Start-UsquePool` reuses `prior.prev` even if the config was changed by the wgcf app lane since; stop then restores a stale list. | `:8236-8246`, `:9990-9996` | Niche, but two lanes can fight over `config.json.proxies`. |

## 1. What the lane is today (verified)

Egress is MASQUE/HTTP-2 over TCP/443, not WireGuard. Live: 5 exits on
`41100,41101,41102,41104,41105`, all healthy, `mode=http2`, 71-72 min old,
`target_count=6`, `prev.proxies=['direct']`. `config.json`: `warp.enabled=false`,
5 loopback socks proxies. `CloudflareWARP=Stopped`. `/healthz` ready, proxies 5/5.

| Concern | Owner | Anchor |
|---|---|---|
| Constants (count 8, max 12, rotate 15 min, cooldown 600 s, mutex) | engine | `oc2api.ps1:7250-7295` |
| Start / stop | engine | `Start-UsquePool` `:8210`, `Stop-UsquePool` `:9960` |
| Maintain (probe, revive, rotate, pressure, refill, proxy refresh) | engine | `Invoke-UsqueMaintain` `:8786` |
| Rebuild after down/crash | engine | `Invoke-UsqueAuto` `:10041` |
| Hot proxy adopt | engine | `Apply-GatewayProxies` `:8151` |
| Pool pause/resume | engine | `Suspend/Resume-GatewayWarpPoolForLane` `:9289`/`:9318` |
| Supervisor child wrappers | full panel | `warp-failover.ps1:191`, `:244`, calls `:1037`, `:1050` |
| Status strip + toggle | WARP panel | `oc-unlimited-warp.ps1:863-882`, `:1279`, `:1317` |
| Boot | autostart | `tools\warp-autostart.ps1:7-17` |

## 2. Design rules

- One predicate, three levels: **configured** (`enabled`), **active** (any exit
  alive), **healthy** (probe answers). Rotation is gated on *configured*; UI
  state on *healthy*.
- App-only mutation: only `usque-pool ... -SystemImpact` may stop
  `CloudflareWARP`. Everything else stays loopback.
- One writer: `Local\OCUnlimitedUsqueLane` for every state mutation.
- Prefer hot reload (`Apply-GatewayProxies`) over restart.
- Fail closed, but never leave the gateway pointed at proxies nobody owns.

## 3. Tasks

### P0.0 — lane self-containment (blocker for everything else)

Goal: starting the lane guarantees it actually carries egress on any config.
- `Start-UsquePool`: call `Suspend-GatewayWarpPoolForLane` **before** writing
  proxies; abort if it returns `n/a` while `warp.enabled` was true (pool could
  not be paused).
- Replace `Set-GatewayUsqueProxies` + `Restart-GatewayForProxies` with
  `Apply-GatewayProxies` (hot reload); restart only on reload failure.
- `Stop-UsquePool` and the start catch path: call
  `Resume-GatewayWarpPoolAfterLane` after restoring proxies.
- Acceptance: set `warp.enabled=true` in a scratch config, start the lane, then
  `/healthz` has no warp block, proxies list the exits, one real completion
  succeeds, in-flight stream survives the start (no gateway restart).
- Test: Pester on the write order (suspend before proxies; resume on stop) plus
  a live start/stop cycle with a scratch config.

### P0 — make "auto" true (no new dependency)

**P0.1 Maintenance owner in the WARP panel.**
- Detached child (`Start-Process powershell ... usque-maintain`), never
  `Start-Engine` (modal + `$script:Runner` conflict). Gate on healthy lane.
- Interval = tick (`ceil(rotate_minutes*60/count)`, min 60 s), not a flat 5 min,
  or give maintain catch-up rotation (D4).
- Acceptance: oldest exit age stays under `rotate_minutes`; no gateway restart
  during a rotation-only pass (D3); no lane stop on Cancel (D10).

**P0.2 Rebuild on launch from stored intent.**
- If `usque-pool.json.enabled` and no exit healthy, run
  `usque-pool <target_count> <preferred_mode> -SystemImpact` detached (panel is
  elevated via the logon task). Do **not** call `usque-auto` (D2).
- Sequence it **before** `Maybe-StartGateway` (D9) or the gateway boots on dead
  proxies.
- Acceptance: kill all usque pids, relaunch panel, lane returns; explicit stop
  (`enabled=false`) stays down.

**P0.3 Reachability, not pids.**
- Lane dot green only when `/healthz proxies.healthy == total`; amber partial.
- Strip: `usque on L/T (h H/T)`.
- Acceptance: kill one exit -> amber within a tick; restore -> green.

**P0.4 One predicate.**
- Add `Get-UsqueLaneState` returning `configured|active|healthy|reachable`.
- Panel button guard and engine command guard use the same rows: block rotation
  on `configured` (requires `usque-stop`), not `active` (D6).
- Acceptance: alive-but-unhealthy exits still block rotation with the clear
  message; all-dead but configured also blocks.

**P0.5 Cancel scope.**
- Replace `$label -match 'usque'` with an explicit start/stop flag, or match
  only `usque-pool|usque-stop` (D10).
- Acceptance: cancelling `usque-maintain`/`usque-refresh` does not stop the lane.

### P1 — control and observability

- **P1.1 Status egress via the lane.** Probe `curl --socks5-hostname 127.0.0.1:<port>`
  for the displayed IP/ID when usque is on (D7).
- **P1.2 Pressure signal from the real failure path.** Use the gateway's
  exhausted-request record (or a dedicated counter written by the engine), and
  add a synthetic-log test (D8).
- **P1.3 `usque-blocks` in the panel** from `usque-block-changes.jsonl`.
- **P1.4 Rotate now / replace one exit / count / mode** from the panel.
- **P1.5 Transport:** panel forces `http2`; make bare `usque-pool` prefer
  `http2` here, keep `l4` opt-in.

### P2 — hardening

- **P2.1 Scratch retention.** Maintain deletes `exit-replace-*`/`exit-append-*`
  configs and their logs that are not referenced by state and older than N
  hours (D5).
- **P2.2 Registration budget.** Reconcile `UsqueStandbyTarget=0` with the
  rotation cadence; cap registrations per hour and back off on the register
  breaker (D14).
- **P2.3 Per-exit ledger** `{ts,port,event,code,ms}` surfaced in `ocdash`.
- **P2.4 Quarantine** a port after N probe failures; exclude from the desired
  proxy list until clean.
- **P2.5 Intent marker `wanted`** separate from `enabled`.
- **P2.6 Loopback exposure** documented; add a port-owner check.
- **P2.7 Stop fallback** derives pids/ports from config + install root when the
  state file is unreadable (D12).
- **P2.8 Purity baseline** reset after intentional `-SystemImpact` transitions
  (D13).
- **P2.9 Snapshot ownership** marker so usque does not restore a list written by
  the wgcf lane (D15).

### P3 — deferred

Adaptive count, multi-region selection, dual lane, IPv4-only fallback.

## 4. Test matrix

| Area | Check |
|---|---|
| Unit | `tools\test-quiet.ps1` green; new Pester for suspend/resume order, hot reload, predicate rows, cancel scope, tick math, retention |
| Live | UIA screenshot: strip text, dot color, toggle; no modal during timer |
| Egress | per exit `curl --socks5-hostname 127.0.0.1:<port> https://ipv6.icanhazip.com` |
| Gateway | `/healthz` ready + proxies healthy == total; real completion; in-flight SSE survives rotation |
| Reboot | kill pids, relaunch panel, lane rebuilds before gateway serves; explicit stop stays down |
| Rotation | one maintain pass changes exactly one `/64`, does not restart gateway |
| Cancel | cancel start -> `enabled=false`; cancel maintain -> lane stays up |
| Retention | after N synthetic replaces, old configs/logs pruned, live ones kept |

## 5. Rollout / rollback

- Stage + `tools\safe-patch.ps1` for every `.ps1`.
- Known-good rollback: tag `v1.13.99`.
- Additive state fields only; missing field = old default.
- Never restart the gateway to test the panel.
- Check both file encodings: `oc2api.ps1` BOM+LF, panel/tests no-BOM+LF,
  `config.json` BOM+CRLF.

## 6. Non-goals

- System tunnel, route changes, `opencode2api.exe` edits.
- Replacing the engine's rotation algorithm wholesale.

## 7. Open decisions

1. Rotation cadence: timer at tick (fast recovery, more child procs) vs
   catch-up rotation (one proc, burst). Recommend tick.
2. P0.2 rebuild elevation: panel is already elevated via the logon task; reuse
   it. No self-elevation prompt.
3. D14: keep no-standby (register on demand) or restore a small standby to avoid
   registration bursts. Need upstream evidence before changing.
