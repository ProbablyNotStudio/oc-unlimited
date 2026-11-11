# Changelog

All notable changes to `oc-unlimited`. Versions follow semver and are tagged `vX.Y.Z`; check out any release with `git checkout vX.Y.Z` (fetch tags first with `git fetch --tags`).

## [v1.6.0] - 2026-11-11

### Added

- **`wgcf-register N -NoScan`** registers accounts without the post-register probe and without the stale/reap purges. On a network that drops WireGuard UDP 2408 every probe returns `NET`, so a scan adds no evidence and can reap blocks that are only unreachable there. `-NoScan` builds a stash instead; those accounts stay unverified until `wgcf-audit` runs on a network with working UDP.
- **Read-only inventory scans under the usque lane.** `wgcf-parallel -NoDelete` and `wgcf-rescan` (without `-Delete`) now run while the lane is active. They are userspace probes: no tunnel, no route change, and with `-NoDelete` they write no failure evidence, so they cannot fight the supervisor or feed the reap. `wgcf-register -NoScan` is likewise exempt (pure HTTPS register + generate). `-Rotate`, `wgcf-audit`, and any delete-capable form still exit `3` with the lane up.
- Verified live on the UDP-blocked connection: lane up (6/6), `wgcf-register 6 -NoScan` added `account_231`–`account_236` in 101s with zero new `attempts.log` rows, then `wgcf-parallel 6 -NoDelete` tested all six in 48s (all `NET`, kept, no reaping), lane still 6/6 afterwards.

## [v1.5.0] - 2026-11-11

### Added

- **Usque lane toggle in the panel.** The Direct-client WARP card now has a `Usque Lane ● On/Off` switch: clicking it starts the lane (`usque-pool`, auto mode on) or stops it (`usque-stop`, auto off) after a confirmation, so no terminal or manual command is needed. The button reflects the live `usque-pool.json` marker plus a live `usque` exit, so it also flips itself when the route supervisor rebuilds or loses the lane. Both commands run elevated through the existing `Run-Mgr` path.

## [v1.4.1] - 2026-11-11

### Fixed

- A non-elevated panel (manual launch instead of the logon task) skipped `Ensure-RouteSupervisor` with no trace, so a missing route supervisor looked like a silent failure. It now writes one `route supervisor not started: panel is not elevated` line to `oc-unlimited-gui.log`.

## [v1.4.0] - 2026-11-11

### Added

- **Sticky auto mode for the usque lane.** `usque-pool` records `auto=true` in `usque-pool.json`; `usque-stop` records `auto=false`. When every exit dies while auto is on, `warp-failover.ps1` re-registers the lane on its own and logs `usque lane went down; auto mode will rebuild it` followed by `usque auto: lane ensured`, so a blocked-UDP connection self-heals without a manual `usque-pool`. Auto stays off after a stop until you start the lane again.
- Auto is rate-limited twice: a 600s cooldown stamp (`usque-auto.json`) in `oc2api.ps1` and a 300s gate in the supervisor's 15s poll, so a flapping lane cannot restart the gateway in a loop.
- Lane start/stop transitions serialize on the named mutex `Local\OCUnlimitedUsqueLane`. A start that cannot take the lock fails closed; a stop proceeds with a warning.

### Changed

- The lane rebuild sweep takes a keep-set (`Stop-UsqueProcesses -Keep`), so healthy exits started in the same pass are no longer killed immediately after they come up.
- `Start-UsquePool` re-checks `Test-UsqueLaneActive` after writing state and fails with `usque exits did not survive the gateway restart` instead of reporting a lane that is not actually listening.
- `usque-stop` now inherits `warp_was_running` across rebuilds (`Get-UsqueWarpWasRunning`), so a rebuild triggered mid-lane does not lose the original WARP state.
- The supervisor child that runs a rebuild uses `Start-Process` with file redirects and a 300s `WaitForExit`, replacing a pipeline that inherited a handle and blocked forever after the child finished.

### Fixed

- **`usque-stop` could hang for ~600s** when a racing WARP daemon accepted the `warp-cli` socket and never answered. Every `warp-cli` call in the stop path now goes through `Invoke-WarpCliBounded` (8s default), which kills a silent child and returns `$null`.
- `Set-WarpMode` starts the `CloudflareWARP` service before calling `warp-cli`, so a reconnect after a stop no longer talks to a daemon that is not running.
- Suite: 271 Pester tests passing, including a bounded-`warp-cli` regression that proves a slow stub returns `$null` and a fast stub returns its status.

## [v1.3.1] - 2026-11-11

### Fixed

- A reboot or hard crash while the usque lane was recorded `enabled` left `config.json` on loopback exits that no longer existed, so the gateway started against dead proxies and never reported ready. `Start-Gateway` now runs `Repair-StaleUsqueLane` first: if the marker says enabled but no `usque` exit PID is alive, it restores the `prev` proxy snapshot, sets `enabled=false`, and warns. A lane with a live exit is left untouched.
- Verified live on the UDP-blocked connection: a synthetic `enabled=true` marker with a dead exit restored `proxies: ["direct"]`, cleared the flag, and left the running gateway healthy.
- Suite: 262 Pester tests passing.

## [v1.3.0] - 2026-11-11

### Added

- **usque MASQUE lane** for networks that drop WireGuard UDP 2408/443. `oc2api.ps1 usque-pool [count] [-Fresh]`, `usque-stop`, `usque-status` run Cloudflare WARP as MASQUE over TCP/443 with HTTP/2 (`usque socks --http2`), where the WireGuard endpoint never answers. Each registration is its own WARP device, so each exit retires independently when the gateway sees a 429. Default 6 exits on `41100+`, max 12; `-Fresh` registers new configs, otherwise the existing ones are reused.
- The lane snapshots `config.json` `proxies`/`proxyfile` to `usque-pool.json`, writes `socks5://127.0.0.1:<port>` entries, and restarts the gateway. `usque-stop` restores the snapshot, restarts the gateway, then waits for the WARP daemon and retries `warp-cli connect` for up to 30s.
- `warp-failover.ps1` reads `usque-pool.json` and holds WARP stopped while the lane is active (`usque lane active; route supervisor leaving WARP stopped`). The gate fails closed: a missing/disabled marker or a dead exit lets WARP come back.
- Accounts live under `%LOCALAPPDATA%\oc-unlimited\usque-accounts`; the binary is downloaded once under `%LOCALAPPDATA%\oc-unlimited\usque` and verified against the release `checksums.txt` (SHA256).

### Changed

- WARP/wgcf rotation commands (`fresh`, `wgcf-fresh`, `wgcf-next`, `wgcf-use`, `wgcf-resume`, `wgcf-register`, `wgcf-inventory`, `wgcf-audit`, `wgcf-parallel`, `wgcf-rescan`, `wgcf-cleanup`, `wgcf-setup`, `autoscale`) refuse to run while the lane owns egress; they exit `3` with a `run "oc2api.ps1 usque-stop"` hint so a rotation cannot install a tunnel over the loopback exits.
- `Start-UsquePool` starts the listeners and writes the state marker with live PIDs before stopping the WARP service, closing the supervisor race where WARP could be reconnected in the gap. Rollback restarts WARP only when this run actually stopped it.
- `warp-failover.ps1` funnels every `warp-cli` call through `Invoke-WarpCliRaw`, which runs with a local non-terminating preference. A stopped or still-starting WARP daemon used to raise a terminating `NativeCommandError` and kill the supervisor with `FATAL`; it is now a normal probe result.

### Fixed

- `usque register` writes its "Config file not found" notice to stderr on a fresh registration. Under the script's Stop preference that aborted the pool before the exit code was read; registration now judges success from the exit code and the written config.

### Verified

- Live on the UDP-blocked connection: three exits on 41100-41102 with distinct egress addresses, `/healthz` 3/3 proxies, real chat completions (including SSE) returned 200, and four start/stop cycles restored WARP `Running`/`Connected` and `proxies: ["direct"]`. The same supervisor process survived every cycle with no new `FATAL`.
- Suite: 260 Pester tests passing.

## [v1.2.0] - 2026-11-11

### Added

- Probe-path backoff: when a userspace sweep finds every account `NET` and no control account answers, the scheduler now records a durable `probe-backoff.json` window (`$script:EndpointBackoffSec`, 10 min) instead of re-probing on the 120s refill cadence. `Auto-ScaleWarpPool` still reaps proven deaths, then skips growth until the window expires; a healthy classifying sweep clears it, and a manual `wgcf-inventory` is unaffected. This stops a path outage from rewriting the same verdict every two minutes and masking the real fault.

### Changed

- `wgcf-list` names the actual fault: `probe path: DOWN - WARP WireGuard endpoint unreachable (check outbound UDP 2408)` while the window is live, and a softer hint when the last sweep was all-NET. `autoscale` logs the same message with the remaining minutes.

### Fixed

- Test isolation: the all-NET recovery Pester block now redirects `$script:RefillDebtFile`, so its delete-driven sweeps no longer inflate the live `wgcf-accounts\refill-debt.json` on every suite run.

### Tests

- Pester: backoff read/write/clear/expiry, autoscale gating and `-Force` bypass, storm booking and healthy clear, and the `wgcf-list` message. 251 passing.

## [v1.1.1] - 2026-11-11

### Changed

- README front page restructured for a first-time reader: "At a glance" summary, a table of contents, "Quick start", "How it works", and "Layout" up front; the command list became three scannable tables ("Run it", "Check it", "Tune it"); added "Turn it off / back on" and "Dashboard" sections. Corrected stale claims (wgcf registration is serial with backoff, activation uses WireGuard, dashboard password is set via `webui-password` and `config.json` only stores the hash).

## [v1.1.0] - 2026-11-11

### Added

- `oc-off.cmd` / `oc-on.cmd` (via `tools\oc-egress.ps1`): one-click switch between the oc-unlimited egress and the plain public IP. `off` closes the panel, removes the wgcf tunnel, stops the gateway and disconnects WARP (self-elevates for tunnel removal); `on` relaunches the panel, which starts the gateway and its internal WARP pool. The logon task is left untouched, so normal boot behaviour is unchanged. `-Mode status` and `-DryRun` are available.

## [v1.0.1] - 2026-11-11

Two fixes from the 01:28-01:40 panel log analysis (`docs/analysis-freeusage-dpx-20261111.md`).

### Fixed

- DPX accounts are no longer re-probed up to `maxProbes` (12) times per inventory sweep. `Get-WgcfDpxAccountSet` returns accounts whose latest identity-aware attempt is DPX inside the dead-prefix window, and `Invoke-WgcfParallelCheck` excludes them from candidates. A wgcf profile owns a fixed `/64`, so a key stuck on a blacklisted block can never come back clean; it is kept, not burned, and no longer burns probe time.
- The free-usage ledger is persisted right after the observation loop, before the block-burned branch returns. A self-healed observation was previously only held in memory when that branch returned early, so every ~10 s scan re-added it and re-logged `self-healed ... no resume needed`.

### Tests

- Isolated AST harness (temp world) for the DPX exclusion set.
- Pester: DPX exclusion (latest DPX, cleared by a later 200, plain 429 ignored) and the ledger-save placement. 244 passing.

## [v1.0.0] - 2026-11-11

First tagged release. Establishes the commit-and-tag policy: every change is its own commit, and every release is an annotated semver tag plus this changelog so prior releases stay pullable.

### Added

- Isolated-testing policy: routing/tunnel/rotation changes are validated against a simulated OS surface, never by flipping the live network.
- `CHANGELOG.md` and semver release tagging.

### Changed

- Lite engine refreshed; free-usage resume and force-rotate ported from the main engine.
- OpenCode version badge in the panel.

### Fixed

- wgcf audit fixes across rotation and account classification.
- setup keeps `oc-quota` backups out of the plugin scan root.

### Notes

- The `192.168.8.1` direct-route experiment is not part of this release; it was reverted (WireGuard's Windows kill-switch blocks LAN during a full tunnel). Do not reintroduce it.
