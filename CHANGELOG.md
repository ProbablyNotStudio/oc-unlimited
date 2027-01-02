## v1.13.107 - 2027-01-02

- **No logon autostart task.** `setup.ps1` no longer registers the `OpenCode Unlimited` boot task; `tools\warp-autostart.ps1` stays on disk but is unused.
- **Router always up when you launch the app.** `OpenCode Unlimited WARP.cmd` runs `oc2api.ps1 router on` (starts the router on `:8083`, points `opencode.jsonc` at it) before launching the WARP panel.
- **Both panels' gateway buttons own the router.** In the WARP panel and the plain GUI, `Start Gateway` / `Restart` chain `router on` (auto-start and watchdog recovery do too); `Stop Gateway` chains `router stop`, so the `:8083` router always follows the gateway state.
- **Setup leaves the router to the panels.** `setup.ps1` starts only the gateway; the router comes up when you press `Start Gateway` or launch `OpenCode Unlimited WARP.cmd`.
- **Kill switch covers Node/wrappers.** `oc-kill.ps1` (now tracked) kills scoped `node.exe` (opencode/oc-unlimited/model-router/queue-proxy/ocdash/oc-mobile), `bun.exe`/`bunx.exe`, temp `oc-unlimited-run/open-*`/`oc-deelev-*`/`oc-*` wrapper processes, and all descendants of matched processes (MCP servers included). Unrelated Node processes are left alone. It also stops any running `OpenCode Unlimited*` scheduled task and unregisters transient `OpenCode Unlimited Run *` runner tasks; the persistent `ocdash` and `Self-Test` tasks stay registered.
- Root cause of the `ECONNREFUSED` loop: the router process was dead while the client pointed at `:8083`; the gateway on `:8090` was healthy throughout.
- **Clean-block probes no longer report false positives/positives.** `Test-ChatRaw` now checks real HTTP 200 + parsed `choices[0].message` content (not substring matches). `Test-SystemBlock` parses JSONL events, needs a real assistant text event, and only routes through WARP's loopback proxy when port 40000 is actually listening (a stale `WarpProxy` mode while disconnected used to turn healthy blocks into `ERR`). `Invoke-BlockProbe` now requires the CLI probe plus two spaced gateway-path probes on the same model before calling a block clean; `Reset-WarpBlock` also re-checks `ERR` instead of rotating and only labels 429 as rate-limited.

## v1.13.106 - 2026-12-25

- **Router: retry stale visual/responses continuation without replayed reasoning.** A 400 like `Responses continuation requires its original connection and model` (or an expired/missing reasoning reference) is now retried once on the same model with `reasoning_details`/`previous_response_id` stripped, so image/vision turns don't fail when OpenCode replays an upstream reasoning reference after a model/connection change. Covered by `tools/router-selftest.mjs` (60/60).
- **Model/config cleanup.** `models.txt` drops stale `seaglass-alpha-free`/`subq-savant-1.4-free` to match the 9 live gateway models. `config.example.json` refreshed (adds `keys_direct`, stream-resume fields, `password_hash`; normalized encoding/EOL).
- **WARP panel/autostart.** Autostart/doctor recognize the WARP panel launcher; `warp-autostart.ps1` starts the router in parallel (no panel delay); WARP panel paints health after startup.
- Verified: `node tools/router-selftest.mjs` 60/60; `powershell -NoProfile -File tools/test-quiet.ps1` 536/536.

## v1.13.105 - 2026-12-14

- **Gateway moved off 8080.** `steamwebhelper` holds `::1:8080` and another app needs `:8080`, so the gateway now binds `127.0.0.1:8090` (`config.json` `listen`). Router (`:8083`) upstreams to `:8090`; dashboard stays `:8081`.
- **Every client follows the port.** Engine, both GUIs, queue proxy, ocdash, health-audit, council, loadtest, bench/study/tracker tools, snapshots, `config.example.json`, docs and the guard's health URL. Local clients outside the repo: `sift\sift.ps1`, the live `oc-quota` plugin and config-guard's `-Gateway` default.
- Verified: `safe-patch` gate PASS on both passes (Pester 536/536; syntax and encoding preserved per file); gateway PID 17280 `ready` on `:8090`; `/v1/models` answers on `:8090` and `:8083`; dashboard 200; router PID 11160 on `:8083 -> :8090` tracking 11 models; live completion through the router (`subq-savant-1.4-free`) returned `port ok`.

## v1.13.104 - 2026-12-11

- **A stale model chain bricked chat.** The router reads `models.txt` once at boot. The Dec 10 model sync landed at 16:58, after the router started at 16:39, so when `deepseek-v4.1-flash-free` hit its quota the failover walked into the retired `flint-40b-free` and the gateway's 404 was handed to the client as a hard error: `model "flint-40b-free" was not found in the upstream model catalog`.
- **The chain heals itself.** `refreshOrder()` stats `models.txt` on each request and reloads the candidate order and try budget when its mtime changes, so `models-sync` no longer needs a router restart.
- **A retired id fails over instead of failing.** A 404 carrying `not found in the upstream model catalog` or `model_not_found` is now a model fault: cool it (`COOLDOWN_MAX_SEC`) and try the next candidate. Other request-level 4xx still pass through untouched.
- **Default chain refreshed** to the 11 live ids; it applies only when `models.txt` is missing.
- Verified: `node --check`; `tools\router-selftest.mjs` 58/58 (adds retired-id failover; keeps 11-model default chain and budget assertions); live router restarted on PID 7700 and serving `:8083` with 11 models. Live proof: `deepseek-v4.1-flash-free` (quota-walled) and `flint-40b-free` (retired) both answered 200 from `subq-savant-1.4-free` on try 2.

## v1.13.103 - 2026-12-10

- **Free model list synced to the live gateway (11 models).** `models-sync` added `flint-v1.1-free`, `muse-ember-1.1-free`, and `subq-savant-1.4-free`, and dropped `flint-40b-free` because the upstream no longer serves it.
- **Provider block corrected.** `~/.config/opencode/opencode.jsonc` `opencode-unlimited` now lists exactly the 11 live ids (added the three above; removed the dead `beam-free`, `longcat-2.5-free`, `flint-40b-free`, `tidepool-alpha-free`). Applied through config-guard (check pass, snapshot, reload, `opencode models` shows 11).
- **Dead ids are real dead ends.** Direct probes returned `not found in the upstream model catalog` for `glm-5.3-flash-free`, `inkling-2-small-free`, `tidepool-alpha-free`, `tinsel-alpha-free`, `flint-40b-free`, `longcat-2.5-free`, `minimax-m3.1-flash-free`, `crouton-alpha-free`, `beam-free`; only the 11 live ids answer. README corrected from the stale 13-model/dead-id list.
- Verified: new models answer through the router (`flint-v1.1-free` completion OK); Pester 536/536.

## v1.13.102 - 2026-12-03

- **One readable answer to "what is carrying model traffic".** `oc2api.ps1 state` now includes a `lane` row (and a top-level `lane` object in `--json`) that names the owner (`usque`, `warp`, `wgcf`, `direct`) and whether it is actually carrying: gateway ready plus at least one healthy proxy, and for usque at least one live exit. It is derived from the same signals the panel uses, so the dot, the engine and `state` can stop disagreeing.
- **Read-only by construction.** `Get-LaneState` reads the health block, `usque-pool.json` and whether a usque exit process is alive. It starts, stops, rotates and rewrites nothing; the gateway proxy list, WARP pool and models are untouched. Verified live while usque was carrying: gateway PID unchanged (8468), `/healthz` ready 6/6, completion `OK`, `lane.owner=usque`.
- The row is appended after the panel rows so the documented machine indexes (`machines[0..4]`) stay stable for existing consumers. Pester 536/536.

## v1.13.101 - 2026-12-03

- **Append refill no longer restarts the gateway.** Found live while exercising the new maintain driver: `Add-UsqueExit` still called `Restart-GatewayForProxies` after an append, so a rotation that collided on a `/64` (dedupe drops to 5, append refills to 6) stopped the gateway and cut in-flight streams. It now adopts the expanded list through the verified hot reload (`Apply-GatewayProxies`), like dedupe/refresh/stop. This is the last restart on the rotation path.
- Verified live: a post-fix `usque-maintain` pass rotated one exit (collision + retry, one busy exit deferred) and left the gateway PID unchanged (8468 -> 8468), `/healthz` ready 6/6. `Apply-GatewayProxies` hot reload is proven by the dedupe step keeping the same PID on the prior pass. Pester 535/535 (the append test now scopes to the function body and forbids `Restart-GatewayForProxies`/`Stop-Gateway`).

## v1.13.100 - 2026-12-03

- **Lane start is self-contained.** Starting usque now pauses the gateway's own WARP pool first (the pool outranks `config.json.proxies`); if the pool cannot be paused it aborts instead of serving a loopback lane that cannot route. Stop restores the proxy list, then resumes the pool.
- **Rotation stops restarting the gateway.** Pool build, duplicate retire, proxy refresh, and stop now adopt the new list via the CSRF hot reload (`Apply-GatewayProxies`), with a restart only as fallback. An in-flight opencode stream is no longer truncated by a lane change.
- **Rotation never cuts a live stream.** Maintain skips busy exits (established connection within 20 min) and every rotation passes `-DeferIfBusy`, so a busy exit is left for the next pass even on the deferred path.
- **Dead fleet cannot be rotated out from under the gateway.** A configured lane with every pid dead (`Test-UsqueLaneConfigured`) still blocks WARP/wgcf rotation; only `usque-stop` releases it. The panel's stuck-gateway restart no longer churns while the lane owns egress but is rebuilding.
- **Rotation cadence actually holds.** The panel's maintain tick is gated on the real `last_rotate` (30 s read throttle, 120 s spawn floor) instead of a fixed 180 s timer, which drifted and made every second pass skip (~30 min full cycle); one exit still rotates per pass with no gateway restart. The panel rebuilds a configured+auto lane with no live exit before the gateway serves.
- **Unbounded scratch kept in check.** `Remove-UsqueScratch` prunes `exit-replace-*`/`exit-append-*` configs and their `.out/.err` older than 6 h that no live exit references.
- **Pressure + transport.** The pressure matcher now also catches `503` and `"outcome":"error"`; the default exit transport is `http2` (the `l4` SOCKS path is broken on this network).
- **UI truth.** The lane dot is green only when a healthy usque exit carries, amber when the lane is live but no exit is healthy; the usque tooltip shows `on H/T h, A alive`. Start uses the stored target/mode; Cancel/close runs `usque-stop` only for `usque-pool`/`usque-stop` runs (no over-broad `usque` match).
- Verified: Pester 535/535, gateway `ready:true` proxies 5/5, live completion `OK`, five distinct `/64` exits, no gateway restart on proxy adoption.

## v1.13.99 - 2026-12-03

- **Dead usque button fixed.** The Usque Lane start now passes `usque-pool 6 http2 -SystemImpact` after a confirm, so it actually starts instead of exiting 3 under the app-only guard; `http2` avoids the broken `l4` transport.
- **Lane-owned verbs say why.** While usque carries egress, the verbs `oc2api.ps1` refuses (fresh/warp-fresh/warp-force/disconnect/wgcf-*/lane-connect/...) are blocked in the panel with a clear message instead of launching a child that silently exits 3.
- **Cancel cannot strand the lane.** Cancelling or closing a usque run now runs `usque-stop`, so `usque-pool.json` cannot stay `enabled` with dead pids (the exact failure produced earlier).
- **Output card fits.** The card is 724x176 (textbox 138) inside the 744x741 client area; the 21 px bottom clip is gone.
- **Health dot tells the truth.** The first dot is now `lane`: usque carrying is green, a Disconnected WARP client is only amber when nothing else carries; its tooltip updates.
- **Stuck gateway recovers.** A gateway that stays `not ready` for 180 s is restarted instead of serving 503 forever.
- **No false failures.** A warning on stderr with exit 0 no longer marks the panel dirty; runner output is decoded as UTF-8 (mojibake gone).
- **Identity survives a bad probe.** An empty egress IP no longer wipes the app identity (was 15 rotations/day from transient trace failures).
- **Usque toggle requires a healthy exit**, not just any live `usque` pid.
- Verified: live panel screenshot (`usque on 5/5`, full output card), gateway `ready:true`, Pester 535/535.
## v1.13.98 - 2026-12-03

- **usque indicator on the status strip.** The line now reads `WARP x | wgcf y | usque on L/T | active z | gateway up | ID ...`. The status probe parses `usque-pool.json` and counts an exit only when it is `healthy` in state *and* its pid is a live `usque` process, so a stale state file cannot claim the lane is up; it reports `off`, `starting`, `on L/T`, or `error`.
- Verified on the live panel: `WARP Disconnected | wgcf Stopped | usque on 5/5 | active | gateway up | ID ...`, Pester 530/530.
## v1.13.97 - 2026-12-03

- **No stored WARP reserve.** `UsqueStandbyTarget` 2 -> 0: the usque lane no longer pre-registers standby exit configs before it is started, so a block is never registered ahead of the moment it carries traffic (a stored block can be walled by the time it is used). The lane registers its first exit on start; a few seconds slower, no dead reserve.
- Purged what was already stored: 7 stale `wgcf-accounts\account_*` profiles (all older than the 30 min purge threshold; archived to `backups\wgcf-inventory-purged-*`, not deleted), 551 accumulated usque scratch configs and 2 standby configs.
- `InventoryTarget` stays 1 on purpose: `Repair-WgcfInventory` clamps to `[Math]::Max(1, target)`, so one account is registered at the moment a rotation runs dry - registering 0 would leave the fallback lane with nothing to activate. The stored pile was the problem, not the on-demand single.
## v1.13.96 - 2026-12-03

- **WARP panel redesign.** Every group now sits on its own bordered card (MODELS, EGRESS LANES, ROTATION, TOOLS, GATEWAY, OUTPUT), header carries the title, a status subtitle, the five-node health lattice and the lane pill, and the window grew to 760x780 so nothing is crammed.
- **Model pickers replaced.** The stock WinForms ComboBox paints a white field and a light arrow button under a dark theme (verified against Flat/Popup/owner-draw), so both model selects are now flat field buttons with a themed dropdown menu (darker colours, current model check-marked, capped height with scroll) and a chevron.
- Status line reads as `WARP x | wgcf y | active z | gateway up | ID ...` instead of colon soup; the output box lost its white border, gained a matching frame, and the fixed 200px empty panel that hid the first characters of every line is gone.
- Usque lamp is now plain `ON` / `OFF` text: U+25CF rendered as a missing-glyph box in Segoe UI.
- Verified: UIA against the real `.cmd` entrypoint - 760x780 on screen, 27 buttons, picker menu opens and adopts `opencode/beam-free` (and `Test Model` then ran `opencode/beam-free` in the log), 3 Pre-flight cycles grey 23 controls then restore, 3 log lines; Pester 530/530.
## v1.13.95 - 2026-12-03

- WARP panel gains a **Usque Lane** toggle (row under the gateway buttons), mirroring the full panel. On = `usque-pool` (MASQUE/HTTP-2 exits over TCP/443, the only egress when the network drops WireGuard UDP 2408); Off = `usque-stop` with a confirm, restoring the proxy list and WARP. The lamp reads live state from `usque-pool.json` plus the exit PIDs, refreshes after every command and on the 30s health tick, greys out while another command runs, and refuses on a non-elevated panel (the lane stops/starts the CloudflareWARP service).
- Verified: panel relaunched, UIA finds the button at 360,250 in a 760x560 window; 3 click cycles (Pre-flight) show it greyed during the run and back to "Usque Lane ● Off"; panel log confirms the command; `Get-UsqueLaneOn` 5/5 (missing/disabled/wrong-process/dead-pid/no-exits).

## v1.13.94 - 2026-12-03

- WARP panel now starts the gateway itself on launch, like the full panel. The logon autostart only opens the panel, so a reboot used to leave the gateway STOPPED until a manual click. It retries every 60s with no expiry, so a laptop opened offline still comes up on its own once WARP can register. **Stop Gateway** sets a flag that suppresses the auto-start until **Start Gateway** is pressed.
- Verified: panel relaunched, gateway spawned by the panel and `/healthz` ready in ~36s; 7/7 logic self-checks (down/gap/up/warming/manual-stop/busy).

## v1.13.93 - 2026-12-03

- `oc2api.ps1 test` now exits non-zero on failure. `Test-Chat` returns `$true`/`$false`; the `test` verb exits `3` when the gateway is down, the request fails, or upstream errors. The panel's Test Model button (it reads exit code + stderr only) now shows red instead of a false green.
- Probes no longer write the API key to a temp `.cfg`: the full `Test-Chat`/`Test-ChatRaw` pass `Authorization` directly to `curl -H`, so a hard kill cannot leave the key in `%TEMP%`. `oc2api-lite.ps1` already did this; it now also sends the tools array and the same exit code.
- Registration throttle, wgcf lane marker, and warp-desired state are now written temp+atomic-move, so a crash mid-write cannot leave corrupt JSON that the readers silently drop (which forgot a throttle or a lane hold).
- `start`/`open -NoWait` removes `oc2api.pid` when the gateway dies inside the 1.5 s grace window instead of leaving a stale pid file.
- Docs: `AGENTS.md`/`README.md` corrected (`start` is instant, `start wait` blocks); inventory constants restated to match `doc-drift`.
- Verified: `test deepseek-v4.1-flash-free` -> PONG exit 0; `test hy4-flash-free` -> PONG exit 0; gateway-down -> exit 3; Pester 530/0; doc-drift 26/26.

## v1.13.92 - 2026-12-03

- `oc2api.ps1 test` now sends a real client-shaped request: it includes a `tools` array and `tool_choice: auto`, exactly what OpenCode sends on every turn. The old tool-less probe passed while the CLI failed on v1.4.7; a PONG from `test` now means the tool path works, not just a bare chat.
- `Test-Chat` accepts either a text reply or a tool call (`tool path OK`) as success, so a model that chooses a tool instead of answering still proves the request shape is accepted.
- Verified: `test` -> `reply: PONG` (prompt=5804, tools present) and the real CLI `opencode-unlimited/deepseek-v4.1-flash-free` -> PONG, both on the same gateway minute.

## v1.13.91 - 2026-12-03

- `start` no longer blocks on WARP registration. `oc2api.ps1 start` (and `open`) spawns the gateway and returns in ~2 s with "WARP registers in the background"; the pool keeps warming inside the gateway. Use `start wait` (or `start ready`) for the old block-until-ready behaviour that automation and cold boot need.
- `Start-Gateway -NoWait` waits only 1.5 s to catch an immediate crash, then returns; the already-starting branch returns immediately instead of waiting out the 300 s warm-up window. The panel's Start button is therefore instant. `run`, session-resume and lane-connect still call the blocking function, so they never proceed against a half-up gateway.
- Verified: `start` from stopped returned exit 0 in 2143 ms with the gateway PID spawned; `open` while warming returned instantly with "already starting ... WARP continues".

## v1.13.90 - 2026-12-03

- Upgraded the gateway to upstream **v1.5.2** (opencode2api_v1.5.2_windows_amd64). The free lane now validates the exact tool vocabulary and refuses every tool-bearing request from v1.4.7 with FreeUsageLimitError - the model answered a plain "PONG" probe but the CLI/desktop failed on every real turn. v1.5.2 rewrites client tool descriptions (NBSP) and carries the current official tool set, so 	ools requests answer 200 again.
- config.json proxies is empty ([]). With warp.enabled=true the WARP pool owns inference egress, but v1.5.2 sends model discovery and the capability/metadata catalog through proxies; the leftover socks5h://127.0.0.1:40000 pointed at a disconnected WARP client, so /v1/models exposed 0 models and /healthz stayed degraded.
- Raised warp.pool_size to 32 and performance.max_anonymous_exits to 8: the free quota is scoped per exit /64 for 30 minutes, so one exit per request failed as soon as that block was walled. Verified deepseek-v4.1-flash-free 10/10 direct through the gateway and 3/3 through the real CLI.
- Updated oc2api.ps1, oc2api-lite.ps1, and setup.ps1 to the new binary path; v1.4.7 stays on disk for rollback.
## v1.13.89 - 2026-12-03

- `lane-connect wgcf` (and the WARP app lane) now really take egress. The gateway's own WARP pool outranks `config.json` proxies: with `warp.enabled=true` every request still left on a pool exit, so the loopback wireproxy sat idle while the command reported "model probe 200". The lane start now pauses the pool before the probe (`Suspend-GatewayWarpPoolForLane`), remembers the original setting in `wgcf-accounts\lane-warp.json`, and `lane-app-stop` restores it (`Resume-GatewayWarpPoolAfterLane`).
- The pool is built at process start: disabling it applies on hot reload, enabling it does not. `Sync-GatewayWarpPoolRuntime` compares `/healthz` with config and restarts the gateway only in the direction that needs it, and the lane fails closed if the pool is still live.
- Verified end to end: `lane-connect wgcf` -> `account_05` on `127.0.0.1:55074`, `warp.enabled=false`, `/healthz` has no WARP block, trace `ip=2a09:bac5:4fae:2646::3d0:3b warp=on`, `hy4-flash-free` PONG through `8083`.
- Tests: `app lane pauses the gateway WARP pool` + `app lane reconciles the pool with a restart`. safe-patch GATE PASS.

## v1.13.88 - 2026-12-03

- `lane-connect wgcf` / `warp-reset` / `wgcf-fresh` no longer fail with "no working account found" when the only clean block is the one that just answered 429. `Invoke-AppOnlyWgcfRotation` treats a lane record whose wireproxy process is gone as "no current block" instead of excluding that account, and when the stash still has no candidate it registers one block beyond the clean set (`Repair-WgcfInventory -Target clean+1 -Force`) - the stored target counts the walled block, so `clean 1/1` previously meant "nothing to do" and the hunt ended empty.
- Verified end to end: `lane-connect wgcf` -> `account_01 ... model probe 200`, gateway proxies `http://127.0.0.1:64003`, trace `ip=2a09:bac5:4faa:25cd::3c4:4e warp=on`, `hy4-flash-free` PONG through `8083`.
- Tests: new `app rotation grows past a walled-only stash` block (dead-pid guard, growth-past-target wiring). safe-patch GATE PASS, Pester 525/0.

## v1.13.87 - 2026-12-03

- wgcf is reactive-only: no spare is hunted ahead of need. `$script:ReactiveRotationOnly = $true` makes `Test-WgcfInventoryRefillDue` return `$false` for every scheduled caller (panel autoscale, `wgcf-register` converge, status sweep). A rotation that actually runs out of accounts (`Auto-ScaleWarpPool -Force`) and an explicit `wgcf-inventory`/`wgcf-register -Force` still grow the pool.
- Panel scheduler mirrors it with `$script:WgcfReactiveOnly = $true`: the learned-budget 80% trigger, the tunnel-age trigger and the 70% pre-warm are off; only a recent free-usage 429 rotates.
- `status` prints `reactive: no spare` next to the clean inventory so the policy is visible.
- Tests: new `reactive-only inventory policy` block (schedule returns false, `-Force` returns true, panel gates wired). Existing scheduled-rule cases opt out of the gate explicitly.
- Verified: safe-patch GATE PASS, Pester 523/0, `oc2api.ps1 autoscale` -> `clean inventory 0/1 ... - not refilling`.

## v1.13.86 - 2026-12-03

- Router cooldowns no longer trust the upstream `Retry-After` window. With the gateway's own WARP pool rotating exits inside a request, a 429 that reaches `tools\model-router.mjs` means the gateway already finished its retries; the old 1h cap hid models that were healthy again on a fresh `/64`. Defaults: `COOLDOWN_SEC` 300 -> 90, `COOLDOWN_MAX_SEC` 3600 -> 180, `RETRY_AFTER_MAX_SEC` 3600 -> 180 (all still overridable by env).
- `loadState()` clamps every restored `until` to `now + COOLDOWN_MAX_SEC`, so a stale hour-long stamp written by an older build cannot gate a model that the gateway has since restored.
- Verified: `node --check`, `tools\router-selftest.mjs` 55/0, safe-patch GATE PASS. Live through `127.0.0.1:8083`: `hy4-flash-free`, `seaglass-alpha-free`, `deepseek-v4.1-flash-free` each answered PONG and each was served by itself (`x-router-model`, `tries=1`).

## v1.13.85 - 2026-12-02

- `models-sync` reconciled `models.txt` with the live gateway: 9 exposed models, removed `beam-free`, `seaglass-alpha-free` retained. Deepseek stays first, remaining entries sorted.
- Verified 520/0 Pester, parse 0. `opencode.jsonc` still carries its own model copy and needs a separate edit; the router also needs a stop/start to reload the list.

## v1.13.84 - 2026-11-27

- Fixed a permanent `LANE DEGRADED`: `Update-Health` recorded the gateway's last-OK timestamp only on the first recovery and never refreshed it, so a gateway healthy for five minutes flipped to amber and stayed there. It now refreshes on every healthy probe.
- Verified by restarting the panel three times with a healthy gateway — each showed `LANE OK`. Added a Pester assertion on the refresh. 520/0 Pester, GATE PASS.
- Path audit: no live config, launcher, scheduled task or state file points at the old `OneDrive\Desktop\OpenCode` root; the remaining matches are historical lines in old logs and stage archives. The broken junction itself is untouched.

## v1.13.83 - 2026-11-27

- Fixed `the model uses an upstream protocol that opencode2api does not expose` in the gateway-provider TUI. The gateway was fine (`/v1/chat/completions` returned PONG); the router was using a stale `models.txt` whose sticky `tidepool-alpha-free` is no longer an exposed chat model, and it treats a 400 as a request error so it never fails over. `models-sync` added `seaglass-alpha-free` and removed `longcat-2.5-free` / `tidepool-alpha-free`.
- Router must be explicitly stopped and started after a model-list change (`router restart` is only status in this engine); it came back with 10 models and serves requests again.
- Verified: gateway model test PONG, router `/v1/chat/completions` 200 with failover, 520/0 Pester.

## v1.13.82 - 2026-11-26

- **Fixed the flashing PowerShell popup.** `Get-NewestWarpSession` returned all 20 matching ids as one multi-line string, so clicking `Open OpenCode (direct)` built a command with `-s <id>` followed by 19 bare session ids. PowerShell tried to execute each as a cmdlet, producing `CommandNotFoundException` in a visible console. It now splits the query output into lines and returns one id.
- Added two Pester assertions: the picker splits lines and returns `$free[0]`, and the TUI command uses only `$sid`.
- Verified through the real button after restarting the panel: the generated command has exactly one `ses_` id on one line; panel log shows a single session id. Parse 0; 520/0 Pester.

## v1.13.81 - 2026-11-25

- Added **Start Gateway** / **Stop Gateway** buttons to the WARP panel. They dispatch `start` / `stop` through the same `oc2api.ps1` runner as every other action. Autostart was left untouched: it brings up the router and panel only, so the gateway stays manual.
- Fixed the broken TUI rendering: all 281 `session_v2` rows whose `directory` still pointed at the dead OneDrive junction were repointed to `Desktop\OpenCode`. Backup taken before the edit at `backups\opencode-db-before-dir-fix-20261125-192611.db`. Reopened a session and confirmed the TUI footer shows `~/Desktop/OpenCode`.
- Panel layout: new button row above the status line; status, hint and output box shifted down inside the fixed 760x560 dialog.
- Verified by clicking the real buttons 3 start/stop cycles: STOPPED → RUNNING each time, `/healthz` 200 while running. Parse 0; 519/0 Pester.

## v1.13.80 - 2026-11-25

- Ignore rotated logs (`*.log.*`) so `warp-failover.log.1` no longer leaves the working tree dirty.
- Verified no live launch point still references the old root: registry Run/RunOnce (both hives and Wow6432Node), services, startup folders and scheduled tasks are clear. The only remaining old-path tasks are `MPT API` and `MPT WebUI`, both disabled with their project removed.

## v1.13.79 - 2026-11-25

- Repointed the remaining live `OneDrive\Desktop\OpenCode` / `OneDrive/Desktop/OpenCode` references across the workspace to `Desktop\OpenCode`. The old root is now a broken junction, so those paths were dead. Covered `muse-bypass`, `Roblox`, `REA-Game_Design_Document`, `ghost-playtester`, root notes and `docs/usque-lane.md`; build artifacts, archives, stage dirs and release history were left untouched.
- Machine-local, not in this commit: 38 source/doc files outside the repo, plus the `GDD-Forge.exe` desktop shortcut working directory. Originals backed up to `backups\repoint-*`.
- Verified: no old-path variants remain in live files; changed Python files compile and changed JSON configs parse; no connection tests (restricted network).

## v1.13.78 - 2026-11-25

- **Post-move path fix.** `Start-OpenCode` now resolves the OpenCode folder at `Desktop\OpenCode` instead of `OneDrive\Desktop\OpenCode`, with a fallback to the user profile when that folder is absent.
- Machine-local migration (no repo files): repointed the `oc-mobile.vbs` startup entry that produced `Can not find script file ...\OneDrive\Desktop\OpenCode\oc-mobile\start-hidden.vbs`, and updated scheduled tasks `OpenCode Unlimited Self-Test`, `OpenCode Unlimited ocdash`, `OC-Mobile Switch`, `MemOptimize-Trim` and `GhostStudioMcp` to the new root. Disabled the stale `MPT API` / `MPT WebUI` tasks (their project was removed). Original task XML and VBS backed up to `backups\`.
- Refreshed stale OneDrive paths in `AGENTS.md` / `MEMORY.md`. Connection checks intentionally skipped per the current restricted network.
- Tests: 519/0 Pester, parse 0.

## v1.13.77 - 2026-11-24

- **Open OpenCode no longer creates a session.** Replaced `New-UnlimitedSession` with read-only `Get-NewestWarpSession`: the button picks the newest existing `opencode-unlimited` session not currently held by a TUI and attaches to it. If no WARP session exists it reports an error instead of writing a new DB row. Existing visible WARP TUI windows are still focused rather than duplicated.
- Verified live: session count 200 before and after the click, `new-sessions=0`. Also closed leftover visible `OC | OC-Unlimited` consoles from earlier tests.
- Tests: 519/0 Pester, GATE PASS.

## v1.13.76 - 2026-11-24

- Autostart now brings up the model router before the WARP panel. Added `tools/warp-autostart.ps1`, which calls `oc2api.ps1 router start` then launches `OpenCode Unlimited WARP.cmd` hidden. This fixes `ECONNREFUSED` on `opencode-unlimited` after login, because the CLI provider points at `:8083`.
- Scheduled task `OpenCode Unlimited` action updated to run that script. Original task XML backed up to `backups/opencode-unlimited-task-before-router-autostart.xml`.
- Verified live: stopped the router, started the task, router came back (PID 5180), `LastTaskResult=0`, single WARP panel running.
- Tests: 519/0 Pester, GATE PASS. Task change is machine-local.

## v1.13.75 - 2026-11-23

- UI polish: fixed-size dialog (no maximize/resize), health dots tightened and aligned, LANE pill widened so `LANE DEGRADED` fits on one line, bottom-row buttons respaced, and the stale startup banner now names both direct and gateway providers.
- Autostart task `OpenCode Unlimited` now launches `OpenCode Unlimited WARP.cmd` instead of the main GUI. Original task XML backed up to `backups/opencode-unlimited-task-before-warp.xml`. Verified `Start-ScheduledTask` produced the WARP panel (PID 16396), `LastTaskResult=0`.
- Tests: 519/0 Pester, GATE PASS. Task change is machine-local; the repo commit carries only panel/test/doc changes.

## v1.13.74 - 2026-11-23

- **Removed the full-tunnel UDP fallback.** `warp-udp` is gone from the engine, panel fallback chain, usque ownership list, AGENTS command list, and tests. Rotation exhaustion now reports through the failure journal instead of switching WARP to full tunnel.
- **Full app-only tunnel audit.** Added `tunnel-audit [-Fix]` and `lane-scope [app|system]` with a durable `wgcf-accounts/lane-scope.json` defaulting to `app`. Audit checks WARP proxy mode, catch-all `0.0.0.0/5`/`::/3` routes, system wgcf WireGuard service, and the loopback app proxy; `--Fix` restores proxy mode. Preflight now fails on any app-only posture violation.
- `warp-failover.ps1` now reads the same scope: in app-only it maps every `Set-WarpMode 'warp'` to `proxy`, refuses to uninstall the wgcf tunnel for a system WARP fallback, and refuses to install a system WireGuard wgcf tunnel. Explicit `-SystemImpact`/`OC_LANE_SCOPE=system` still keeps the old behavior.
- Verified live: `lane scope: app`, `tunnel-audit` reported `WarpProxy`, 0 catch-all routes, system wgcf stopped, app proxy listening, exit 0; `preflight` included `tunnel: app-only posture`.
- Tests: 518/0 Pester, GATE PASS.

## v1.13.73 - 2026-11-23

- **Rotation now enforces app-only WARP mode.** `Ensure-AppOnlyWarpMode` runs at the start of `Reset-WarpBlock` and `Reset-WarpBlockWgcf`: in app-only scope it refuses full-tunnel WARP, switches the client to SOCKS proxy mode, and reconnects before any key reset. Previously rotation inherited whatever mode the client was in, so a full-tunnel mode installed catch-all `0.0.0.0/5` and `::/3` routes and took down Tailscale despite the panel being app-only.
- Verified live: after switching the client to `WarpProxy`, the catch-all routes disappeared and `tailscale status` came back online. The `warp-udp` last resort still sets full-tunnel mode deliberately; the next rotation now restores app-only proxy mode.
- Tests: 517/0 Pester, GATE PASS.

## v1.13.72 - 2026-11-22

- Added all council must-haves plus novel ideas 11 and 13. Failure journal: `wgcf-accounts/failures.jsonl` records action, exit code, stderr signature, egress IP and a suggested button; the hint line shows the last failure and never auto-clicks. Structured timestamped log pane file `wgcf-accounts/logs/warp-panel.log` (2 MB rotate).
- Five-node health lattice (warp / egress / gateway / router / session) with colored dots and tooltips, refreshed lazily every 30s, plus a gateway-lane pill (`OK` / `DEGRADED` / `CLOSED` with last-success age).
- Purity guard snapshots PATH, default route and listening ports and raises a red `PURITY ALERT` on out-of-scope change. Cancel now journals a failure and marks the panel `[DIRTY]` until a healthy gateway probe clears it.
- `Pre-flight` button runs a new bounded engine command `preflight` (warp-cli, gateway, router, models). Gateway/router ports are configurable via `wgcf-accounts/endpoints.json` (defaults 8080/8083) and honored by the engine and panel; CLI provider baseURL still needs a config edit if the router port changes.
- Verified live: preflight reported all four nodes healthy exit 0; UI exposed Pre-flight, LANE pill and health label; panel log created. Tests: 516/0 Pester, GATE PASS.
- Skipped novel ideas 8 (run replay), 9 (last-good model), 10 (A/B harness), 12 (redacted export).

## v1.13.71 - 2026-11-22

- Fixed the verified WARP/WARP-model defects from the sift audit. Supervisor and panel status probes now run `warp-cli` through bounded `Start-Process`/`WaitForExit` with tree-kill; child timeout paths kill the whole tree and clean temp files. `disconnect-hold` stops applying once any egress is live, so rotations no longer suppress the supervisor for 30 min. WARP→wgcf restore stops the CloudflareWARP service before installing WireGuard. Supervisor now treats a fresh WARP-panel `panel-state.json` with no runner as an idle lane.
- Session probe no longer passes `-m`, so a real WARP-pinned session stays `providerID=opencode-unlimited` (verified before/after). `Invoke-BlockProbe` also checks the gateway lane, not just the direct CLI door. `wgcf-resume` refuses an installed tunnel whose config hash differs from `state.active`, and `state.active` is regex-validated before reaching elevated `wireguard.exe`.
- `usque-auto` now obeys app-only scope. Gateway key, council bearer and High-service password no longer sit in argv/temp batch files; `Protect-Text` redacts `X-MCP-Auth`. Council default seat changed from dead `glm-5.3-flash-free` to live `tidepool-alpha-free`; config-guard applied the same model drift fix to `opencode.jsonc` (3 dead ids removed, `tidepool-alpha-free` added). Doctor accepts the intentional 8083 router baseURL. UDP fallback now also covers `wgcf-fresh`/`wgcf-next`. Panel labels/log text now name both providers honestly.
- Tests: 512/0 Pester, GATE PASS. Skipped as separate systems: `ofm-start` unsigned launcher, support-bundle token scope, cached `usque.exe` integrity.
- Machine-local: `C:\Users\ace12\OneDrive\Desktop\OpenCode\sift\sift.ps1` still no writer for lane-state, but the supervisor now reads the WARP panel's state instead.

## v1.13.70 - 2026-11-22

- **Council and sift now run warp models only.** `tools/council.ps1` strips any provider prefix from `-Models`/`-Chairman`, sends bare ids to the local gateway (`127.0.0.1:8080`, key `local-test-key`), and ignores the saved `council-profiles.json` so OFM/nvidia/workbuddy routes can never pull a seat off the lane. `sift.ps1 council` applies the same normalization before calling council.
- Verified live: a seat given `opencode/deepseek-v4.1-flash-free` produced `model=deepseek-v4.1-flash-free` in the gateway body and answered in 2.2s. An OFM chairman id (`deepseek-v4.1-flash`) was stripped and the gateway's non-free rejection fell back to the seat answer, as designed.
- Tests: 512/0 Pester, safe-patch GATE PASS. Note `sift.ps1` lives outside this repo at `C:\Users\ace12\OneDrive\Desktop\OpenCode\sift\sift.ps1`; its edit is machine-local, not versioned here.

## v1.13.69 - 2026-11-22

- **Rotate + Retry button.** Borrowed openhop's best idea: react to the real session's limit state. The button runs a bounded app-only `warp-fresh <model> 2`, then on success chains `warp-test-session <sid> <model>` to retry the chosen session. The chain is a generic `-Then` on `Start-Engine`, consumed in `Finish-Runner` only on exit 0; a failed rotation still goes to the UDP fallback instead.
- Verified live: log showed `start: rotate WARP block` → `rotate WARP block: finished (exit 0)` → `start: retry opencode/deepseek-v4.1-flash-free in ses_1f3a12136983` → `finished with an error (exit 3)` (the expected 429 on the exhausted real session). No system-wide WARP/TUN/PATH changes were adopted from openhop.
- Tests: 510/0 Pester, doc-drift 26/26, safe-patch GATE PASS.

## v1.13.68 - 2026-11-22

- **Fixed the High-service password on both Open OpenCode buttons.** The scheduled-task wrapper used by the main panel's `Open Elevated (Admin)` now writes `OPENCODE_PASSWORD` from `high-service.json` before launching the encoded terminal command; the WARP panel launches its TUI through a wrapper that sets the password in the child itself. No more `Server at http://127.0.0.1:28895 requires a password` error.
- **Open OpenCode opens a WARP-model session.** v2 has no top-level model flag, so the panel creates a fresh `session_v2` row pinned to `opencode-unlimited/<selected model>` and attaches the TUI to it. It reuses an existing TUI only if that session's provider is already `opencode-unlimited`; direct-model windows are not reused. The model JSON is passed via env so PowerShell 5.1 cannot strip its quotes.
- Verified by real click: wrapper contained `set OPENCODE_PASSWORD=...`, child `opencode.exe --server ... -s ses_d1e9a639fc51` spawned under it, and the new session row stored `{"id":"beam-free","providerID":"opencode-unlimited"}`.
- Tests: 509/0 Pester, doc-drift 26/26, safe-patch GATE PASS.

## v1.13.67 - 2026-11-22

- **Direct Test Model now runs in a real CLI session.** Instead of the isolated throwaway probe, the direct picker calls the new `oc2api.ps1 warp-test-session <sid> <model>`, which attaches to the shared High service on port 28895 and sends the one-word prompt into the chosen session. The session id defaults to `ses_1f3a12136983` and is configurable in `wgcf-accounts/test-session.json` (gitignored). Result is classified as 200/429/ERR and shown in the panel output.
- Verified live: `warp-test-session ses_1f3a12136983 deepseek-v4.1-flash-free` returned `429 (session quota exhausted)` in 13s. That confirms the free-message cap is per real session/install, not per egress IP or the synthetic probe identity — the unlimited picker (gateway) is the working path until the 8:00 AM reset.
- Tests: 508/0 Pester, doc-drift 26/26, safe-patch GATE PASS.

## v1.13.66 - 2026-11-22

- **Synthetic app-only identity that follows the egress IP.** The panel stores `wgcf-accounts/app-identity.json` with a `warpid_<16hex>` value regenerated whenever the observed egress IP changes; every engine child gets `OC_WARP_HWID=<id>` via its wrapper, and the engine uses it to isolate the throwaway probe DB. Nothing is written to the registry or system. A `New ID` button clears the identity and rotates the WARP block. The status line now shows `ID: <short>`.
- **Fixed direct egress.** With WARP in SOCKS proxy mode the direct `opencode` CLI was going out on the host route (or failing with `UnsupportedProxyProtocol` when handed `socks5h://`). The probe now detects proxy mode and passes `http://127.0.0.1:40000` to the child via env only — WARP's loopback port accepts HTTP CONNECT and Bun/undici understands it. `warp-test deepseek-v4.1-flash-free` now returns `429` in ~7s instead of `ERR` in ~86s. Probe timeout raised to 120s so a slow but real answer is not killed.
- Tests: 508/0 Pester, doc-drift 26/26, safe-patch GATE PASS.

## v1.13.65 - 2026-11-22

- **Two labelled model pickers.** Row 1 is `MODEL (direct opencode provider)` with `opencode/<model>` items and its Test Model button; row 2 is `MODEL (unlimited WARP gateway)` with `opencode-unlimited/<model>` items and a second Test Model button that runs the engine's gateway `test` command. The gateway list comes from live `/v1/models`, falling back to `models.txt`; provider prefixes make the two unmistakable. Connection buttons below stay on the direct model.
- **Relaunch button** next to Cancel. A detached helper waits for the current PID to release the mutex, then starts the same entrypoint; the panel exits through the normal tray-exit cleanup. Verified by a real click: old PID 7632 -> new PID 16044, one instance.
- Real UI: 2 Test Model buttons present; second click logged `test opencode-unlimited/beam-free` and finished exit 0. Tests: 507/0 Pester, doc-drift 26/26, safe-patch GATE PASS.

## v1.13.64 - 2026-11-22

- **Bounded the block probe so Force WARP cannot hang on one cycle.** `Test-SystemBlock` used `opencode run ... | Out-String` with no timeout; a stuck probe wedged rotation at cycle 1 indefinitely. It now uses a redirected `Start-Process`, waits at most 60s, tree-kills on timeout and returns `ERR` so the cycle rotates. No more silent multi-minute stalls.
- **Disconnect stays disconnected.** `disconnect` now writes `wgcf-accounts/disconnect-hold.json` (30-minute expiry); `warp-failover.ps1` sees the hold and stops restoring WARP behind the button's back. Any `lane-connect` clears the hold. Verified live: after disconnect with the refreshed supervisor, WARP stayed Disconnected past the 3-strike (~30s) window and the route log showed `disconnect hold active`.
- Tests: 505/0 Pester, doc-drift 26/26, safe-patch syntax/encoding check PASS. The full gate hook's models-selftest step hung after promote again on this host; Pester/library steps passed first.
- Note: the route supervisor must be restarted once to load the new hold check; an already-running copy keeps reconnecting.

## v1.13.63 - 2026-11-22

- **Open OpenCode reuses the OC Unlimited TUI instead of forking a new one.** If an `opencode --server ... -s ses_...` client with a window is already running, the button restores and focuses that window and creates no new session. If none is open, it attaches a fresh session to the same High service from `high-service.json` (starting the service if needed), registers the session in `high-sessions.json`, and launches the TUI with `--server ... -s <sid>`. No private service per click.
- Tests: 503/0 Pester, doc-drift 26/26, safe-patch GATE PASS. Real click with an existing visible TUI: logged `reuse existing OpenCode window`, zero new clients. Fresh click with no visible window: opened `ses_85f1d345fe48` on shared port 28895.

## v1.13.62 - 2026-11-22

- **Open OpenCode (direct) now opens the full TUI.** It launches plain `opencode` in its own elevated console window (window title `OpenCode`) instead of `opencode mini -m ...`. opencode v2 has no top-level model flag, so the model is picked inside the TUI; Test Model still uses the combo selection. Verified by a real button click: child parent = panel PID, `elevated=True`, no CLI flags.

## v1.13.61 - 2026-11-22

- **Ongoing work is visible.** A `WORKING: <label> | Ns | N output lines` line replaces the hint while a command runs; all action buttons grey out and only Cancel stays clickable. The line is driven by the existing 1s timer and reverts to the hint when the runner finishes or is cancelled.
- **Fresh WARP Block is WARP-only now.** It calls the new `oc2api.ps1 warp-fresh`, which runs `Reset-WarpBlock` without touching the wgcf pool. The old `fresh` command still tries wgcf multi-account rotation first when WireGuard is installed — that is why the button previously connected wgcf; wgcf now stays on its own buttons.
- **New Disconnect button.** `oc2api.ps1 disconnect` stops the app lane, removes the wgcf WireGuard tunnel, clears wgcf state, and disconnects warp-cli without reconnecting it (unlike `wgcf-cleanup`). Holds the tunnel lock and is refused while usque owns egress.
- Tests: 503/0 Pester, doc-drift 26/26, safe-patch GATE PASS. Real UI: 3/3 cycles showed the WORKING line, action buttons disabled, Cancel enabled, and full restore on completion. Live disconnect: wgcf tunnel removed, state cleared, WARP Disconnected, gateway still healthy; connection restored afterwards.

## v1.13.60 - 2026-11-22

- **Fixed Open OpenCode (direct).** The button ran `opencode -m opencode/<model>`, but in opencode v2 `-m`/`--model` only exists on the `run` and `mini` subcommands; the bare form printed help and exited, so nothing opened. It now launches `opencode mini -m opencode/<model>` directly from the already-elevated panel (no Explorer de-elevation shim), so the TUI inherits the High token. Verified by a real button click: new child process, parent = panel PID, `elevated=True`, command line `mini -m opencode/deepseek-v4.1-flash-free`.
- Tests: 500/0 Pester, doc-drift 26/26, safe-patch syntax/encoding check PASS. The full gate hook's models-selftest step hung twice on this host mid-session; the same selftest passes standalone, and the hooked Pester/library steps passed before the hang.

## v1.13.59 - 2026-11-22

- **WARP Connection panel now hides to the tray.** Minimize and window-close hide the form; the tray icon (or a second launch) restores it, and only the tray menu's Exit quits. The app runs on `Application.Run($form)` so `Hide()` no longer ends the message loop. Native restore clears the minimized state before `Show()` and drains queued `Resize` events under a guard.
- **Connect WARP is one click.** The engine starts the gateway when it is down and puts the WARP client into SOCKS proxy mode when it is not already there. The panel no longer blocks with a "start it first: oc2api.ps1 start" message. The earlier "WARP is not in proxy mode - run warp-cli set-mode warp-proxy first" dead end is gone.
- **Last-resort rotation fallback is traffic+DNS over UDP, not DNS-only HTTPS.** New `oc2api.ps1 warp-udp` switches to `mode warp` (tunnel with normal UDP DNS proxying) after `fresh`/`warp-force` exhaust traffic+DNS (HTTPS) blocks with registration resets. Busy/defer exits do not trigger it; only the wall markers do.
- Tests: 500/0 Pester (3 new), doc-drift 26/26, safe-patch GATE PASS. Real UI: 3/3 close-and-restore cycles hide the form, keep the same PID, and republish `window=hidden`/`window=visible`. `warp-udp` live: exit 0, `Mode: Warp`, Connected. `lane-connect warp -AppOnly` from a stopped gateway: engine logged "gateway is not running; starting it" then "gateway ready".

## v1.13.58 - 2026-11-21

- **WARP Connection build hardened.** Cancel and window-close now use `taskkill /T /F` so the cmd/PowerShell children die with the launcher — a cancelled rotation can no longer keep swapping the tunnel. Status probing is throttled to 5s instead of spawning `warp-cli` every tick. The Test Model button uses the new engine `warp-test` command (`Invoke-BlockProbe` -> `opencode run --standalone -m opencode/<model>`) instead of inline quoted commands, which cmd.exe corrupted on PowerShell 5.1. Error detection is narrowed to real failure markers, the crashed-launcher exit code is reported, and the dead `.start` cleanup is gone. The `.cmd` entrypoint is CRLF.
- Tests: 489/0 Pester (6 new), doc-drift 26/26, safe-patch GATE PASS. Engine `warp-test deepseek-v4.1-flash-free` returned `probe ... 429` exit 3 as expected; panel window zero stderr.

## v1.13.57 - 2026-11-21

- **New WARP Connection edition (`OpenCode Unlimited WARP.cmd` -> `oc-unlimited-warp.ps1`).** A thin, connection-only panel that never starts the gateway, router, or gateway-hosted provider. Model list comes from `models.txt`; Test Model probes `opencode/<model>` directly, and Open OpenCode launches the direct provider. Connection controls cover Fresh WARP Block, Force WARP, wgcf Fresh/Register/Use, Connect WARP/wgcf, and WARP Diag.
- **Rotation now re-checks the direct CLI before every tunnel install.** v1.13.56 checked only at sweep start; a turn begun mid-rotation was still cut. `Wgcf-TestAccount` returns `BUSY` before each install, and all four callers treat it as defer rather than account failure. Combined with the existing start-of-sweep drain and the WARP key-reset guard, no tunnel swap or key reset can cut a live direct turn.
- Tests: 483/0 Pester (3 new), doc-drift 26/26, safe-patch GATE PASS. Real-window check: 760x560, all 13 controls exposed, zero stderr; direct Test Model click logged and finished cleanly.

## v1.13.56 - 2026-11-21

- **Rotation no longer cuts the direct `opencode` CLI mid-turn.** The gateway monitor cannot see a direct client, so the idle gate used to call a lane busy with a streaming TUI idle. `tools/direct-cli-busy.py` reads `opencode.db` read-only and reports unfinished assistant rows (or queued user turns) on provider `opencode`. `Wait-LaneIdle` now polls it, returns a distinct `direct-busy`, and `Reset-WarpBlockWgcf` / `Reset-WarpBlock` both defer the tunnel swap and the WARP key reset while that turn is live — including forced rotations. No more `ECONNRESET` when a clean block activates.
- **Wgcf fallback now cycles three times before giving up.** `Invoke-WgcfWithWarpKeyFallback` scans 1/12..12/12, resets the WARP registration keys once, scans the accounts again, and repeats up to three rounds. `fresh`, `wgcf-fresh`, and `wgcf-next` all use it. A live direct turn suspends the key reset instead of cutting it.
- Tests: 479/0 Pester (10 new), doc-drift 26/26, safe-patch GATE PASS, live direct-busy probe on this host.

## v1.13.55 - 2026-11-21

- **Removed the fixed 170k-prompt-token rotation trigger.** It assumed every model has the same context window; hy4 is 1m and deepseek 250k, so a raw token count says nothing about the quota meter that actually walls the lane. `$script:WgcfTokThreshold` is gone. The scheduler now rotates on a recent 429, 80% of the learned message budget, or 25 min age (`oc-unlimited-gui.ps1:4042-4055`).
- **Pre-warm is age-only now.** The old 70% branch fired on tokens OR age; it now fires at 70% of the 25 min age and logs the block age instead of a token percentage (`:4054-4070`). The toggle label no longer says 170k tokens.
- Tests: 472/0 Pester (1 new regression asserting no token trigger), doc-drift 26/26, safe-patch GATE PASS.

## v1.13.54 - 2026-11-21

- **The free-usage resume typed into whatever opencode window the user had open.** `Invoke-SessionResume` ran `opencode run -s <id> --auto --format json "<prompt>"` **without `--standalone`**, so the CLI attached to the shared background service instead of a private server. That is the same transport every interactive client uses, so the injected "Continue the task from where it stopped..." landed in the live session and was rendered in the user's own terminal. The repo already required `--standalone` for every scripted run (it is why the block probes are isolated); the resume was the one caller that skipped it. The args are now built by `New-SessionResumeArgs` and always include `--standalone`.
- **A session an interactive client is holding is never resumed.** `Test-SessionHeldByInteractiveClient` reads the `opencode.exe` command lines and treats an explicitly attached client (`--server <url> -s ses_...`) as owning that session; servers (`serve`) and headless runs (`run`) are ignored. A held session is skipped before the gateway probe, costs no start, and reports `{"type":"skip",...}` on stdout so the panel logs `skipped (session is open in a client)` instead of a false "finished".
- Tests: 471/0 Pester (5 new), doc-drift 26/26, safe-patch GATE PASS on all three files, live probe on this host detects the attached TUI session and ignores an unattached one.

## v1.13.53 - 2026-11-21

- **Automatic rotation was a permanent no-op when the gateway rode the system WARP client.** `Get-RotationScope` only recognized a loopback app lane or an active wgcf tunnel. With app-only lanes on, `config.json.proxies = ["direct"]` and a connected WARP client it returned `none`, so every scheduler `wgcf-next`, `wgcf-fresh` and `warp-reset` printed "rotation skipped" and exited 0. The message-budget wall could never clear and egress recovery ended in a 300s timeout.
- Added `Test-SystemWarpOwnsEgress`: a connected `warp-cli` plus a direct (or absent) gateway proxy list now resolves to `system`, so the owning WARP client is rotated. Loopback or explicit external proxies still fall through, preserving app-lane detection and the no-op guard.
- Tests: 466/0 Pester, doc-drift 26/26, safe-patch GATE PASS on both files, four-case live scope probe (direct+connected -> system; loopback/external/disconnected -> none).
## v1.13.52 - 2026-11-20

Sift council findings, verified against source and fixed with TDD:

- **HIGH — council left plaintext upstream API keys in `%TEMP%`.** `tools/council.ps1`
  wrote `Authorization: Bearer <key>` into `<Tag>.curl.cfg` and never deleted
  it; 338 cfg files (30 with real `ofm-P2` keys) were stranded. The cfg path is
  now carried on the call object and deleted in `Read-Call`; a startup sweep
  removes configs left by older runs. Live leftovers purged (338 -> 0).
- Removed the duplicate `usque-append` dispatch case; the dead first clause
  shadowed the documented `[target] [adds]` refill handler.
- Scoped the `doctor --fix` apiKey rewrite to the `opencode-unlimited` block so
  a reordered jsonc can no longer overwrite another provider's credential.
  This hardens the Auto Fix button.
- Ledger writers (attempt/burn logs, refill-debt add/pay) now bail when the 5s
  mutex wait times out instead of doing an unlocked read-modify-write.
- `fresh`/`wgcf-fresh` default cycles raised 10 -> 12 to match AGENTS/MEMORY.
- Panel: arm the monitor down-until stamp on a null fetch so the blocking
  dashboard probe no longer runs on every 3s tick while the WebUI is unhealthy.
- Tests: 465/0 Pester, doc-drift 26/26, layout 12/12, safe-patch GATE PASS on
  all four files, real `autofix` dispatch exit 0.

## v1.13.51 - 2026-11-20

- **Auto Fix** button in the panel's diagnostic row. The config-drift failure
  that showed up as `invalid local API key` in the TUI is now a one-click,
  non-destructive repair: `oc2api.ps1 autofix` runs `doctor --fix` (syncs
  opencode.jsonc apiKey from `config.json server_keys[0]`, repairs stale pid,
  re-syncs models.txt, sweeps temp runners), checks `/healthz`, then sends a
  real chat probe. A 200 reports PONG; a 429 is reported as a healthy config
  with an upstream free-limit wall (rotation, not repair, is needed); an ERR
  is a real failure. It never deletes WARP accounts, session pins, or keys — a
  full reset would destroy those, so this deliberately does not do one.
- Tests: 459/0 Pester, panel layout 12/12, real `autofix` dispatch exit 0,
  safe-patch GATE PASS on all three files; button verified by real mouse click
  streaming its result into the panel output.

## v1.13.50 - 2026-11-20

- Panel header: the anonymous-key flag read `anon True` after the compact
  header change; it now reads `anon` / `keyed`.

## v1.13.49 - 2026-11-20

- Panel lag fix. The 3s status tick parsed `wgcf-accounts\message-ledger.jsonl`
  three times per tick (message meter, quota forecast, completion age). At 2.5k
  rows that was ~1.4s per parse on the UI thread. One parse is now cached per
  `(path, mtime, length)`, the completion stamp is memoised against the same
  identity, and the 30s ledger writer hands its rows back to the cache so its
  own rewrite never forces a re-read. Measured: cold 1,150ms -> warm 15ms.
- Output box: lines are buffered and flushed on a 120ms timer instead of one
  `AppendText` + `ScrollToCaret` per line, with an immediate flush at 200 lines
  and an 800-line cap (keeps the last 400). `Clear Output` drops the buffer too.
- Command output is read incrementally: a byte-offset tail scan emits only
  complete appended lines, so a long rotation no longer re-reads a few hundred
  KB twice a second. UTF-16 streams fall back to the full read.
- Status card header compacted to three lines (model counters folded into the
  lanes line, `api :8080/v1` into line 1) so the message meter is no longer
  clipped; `Force WARP` button added next to `Fresh WARP Block`, output box
  grown 60 -> 72 px.
- Tests: 457/0 Pester, panel layout 12/12, isolated perf harness 12/12,
  safe-patch GATE PASS.

## v1.13.48 - 2026-11-20

- Router chain now reads `models.txt` (the gateway-reconciled list) instead of a
  hardcoded 13-model list. Stale quarantine entries for models outside the chain
  are dropped on load, along with a stale sticky model.
- This fixes `400 the model uses an upstream protocol that opencode2api does not
  expose` when the router walked into `glm-5.3-flash-free`, `minimax-m3.1-flash-free`
  or `inkling-2-small-free` — models the gateway no longer exposes.
- Router selftest updated to derive its expected chain size from `models.txt`.
- Tests written first (2 RED observed): 457/0 Pester, router selftest 55/0,
  safe-patch GATE PASS. Restarted the router; cleared stale cooldowns from its
  state file (backup at `%TEMP%\opencode\router-state.before-clear.json`).
  DeepSeek now returns 200 in three consecutive router requests.

## v1.13.47 - 2026-11-20

- Added `warp-force [model] [cycles]` — manual WARP-lane escape hatch. It
  bypasses the "current block is already clean" short circuit and keeps rotating
  the system WARP registration until a clean block answers, bounded by `cycles`
  (default 12). Holds the wgcf tunnel lock so it cannot race wgcf/usque, is
  refused while usque owns egress, and exits `3` if no clean block is found.
- `Reset-WarpBlock` now takes `-Force` and runs its loop under the tunnel lock.
- Tests written first (3 RED observed): Pester green, doc-drift, safe-patch PASS.

## v1.13.46 - 2026-11-19

Documentation cleanup from the council's user-value lens: removed the "Cold
standby + HA supervisor" section from `MEMORY.md` and the stale "remove a
leftover standby" clause from `README.md`. Verified none of `standby.ps1`,
`gateway-ha.ps1`, the `standby\` folder, the `OpenCode Unlimited HA` task, or the
`lblStandby` panel label exist — the docs promised failover that was never
shipped. `MEMORY.md` now carries a tombstone so a future reader knows it was
deliberately removed. Left AGENTS.md:14 unchanged: the council claimed
`queue on/off` can't move the client off 8083, but `Set-QueueBaseUrl:6279` matches
`80(80|82|83)`, so the claim was wrong.

## v1.13.45 - 2026-11-19

Tier 2 of the council deep dive.

- `Apply-GatewayProxies` now reloads `config.json` into the live gateway after
  restoring a failed adoption snapshot — config and running proxy list converge
  instead of drifting until someone restarts.
- `queue-proxy.mjs` adds a bounded upstream timeout (default 300s,
  `OC_QUEUE_UPSTREAM_TIMEOUT_MS`). A hung upstream no longer holds a concurrency
  slot forever (previously four hung fetches wedged every `/v1` request); the
  timer is cleared on all paths.
- Panel info line now shows `last completion: Nm ago` with a `[STALE]` flag past
  an hour, using a self-contained `Get-LastCompletionAge` helper reading the same
  message ledger as `state --json`. Verified on the live ledger (2m ago).
- Tests written first (RED observed): 452/0 Pester, lane 17/17, free-usage 24/24,
  doc-drift 26/0, layout 12/12, node --check, safe-patch PASS.

## v1.13.44 - 2026-11-19

Tier 1 of the council deep dive — cheap, high-value failure-path fixes.

- `wgcf-cleanup` dispatch now honors `Wgcf-Cleanup`'s return code — a lock-
  blocked cleanup exits 1 instead of falsely reporting success.
- Router PID is published only after `/_router` answers, in both `Start-ModelRouter`
  (`oc2api.ps1`) and `tools\model-router.ps1`. Overlapping starters can no longer
  both pass the "already running" check and leave a dead PID naming the loser.
  Reconciled the live stale canonical PID (12104) to the real router PID 15000.
- `zen-inventory.ps1` passes the Zen key through a `-K` curl config file instead
  of argv (not visible in the process list), and no longer persists raw upstream
  response bodies — an error echoing a key could have landed in a tracked file.
  `zen-keys.jsonl` removed from git and added to `.gitignore`.
- Verified: probe with a throwaway key returned 401 (auth path works) with no
  key echoed. Tests written first (RED observed for all five): 448/0 Pester,
  lane 17/17, free-usage 24/24, doc-drift 26/0, layout 12/12, safe-patch PASS.

## v1.13.43 - 2026-11-18

Reverted the v1.13.42 static proxy lane. Live research showed free public
proxies burn their wall bucket after roughly one completion (one proxy: OK then
5 consecutive timeouts; another: walled on reconnect), so the lane was not a
usable egress and would be a trap if left enabled. The `proxy-connect` /
`proxy-disconnect` / `proxy-lane` commands, Geonode helpers, proxy state file,
rotation-scope `proxy` branch, and their tests are removed. The pre-existing
`Test-Proxies` / `Get-ProxyFallback` helpers (unrelated, from #19) are kept.

Final egress lanes: **WARP, wgcf, usque** only. Gateway left on `["direct"]`
(WARP), lane state clean, verified with a PONG. Revert applied as a new commit
with no history rewrite, so v1.13.42 remains pullable via its tag.

## v1.13.41 - 2026-11-18

- `state --json` now carries `completion`: the newest success recorded in the
  panel's `message-ledger.jsonl`, with age in seconds and a stale flag (>1 h).
  No new instrumentation and no metered quota — the ledger already records
  per-minute success counts. The human `state` view prints it too. This closes
  the last observability hole: liveness can be green while no completion has
  actually happened.
- Added explicit `oc2api.ps1 backups [dry|N]` to prune safe-patch backups to the
  newest N (default 50). Deliberately NOT wired into `doctor --fix` — that
  command is documented as safe repair and must never silently delete rollback
  material. Ran once: 611 -> 50 files pruned, newest kept.
- Tests written first (five failed for missing behavior): 443/0 Pester, lane
  17/17, free-usage 24/24, doc-drift 26/0, layout 12/12, self-test exit 0,
  gateway untouched, safe-patch gate PASS. Live: completion stamp and dry-run
  both verified against real data.

## v1.13.40 - 2026-11-18

Completed the two observability layers left open by the outside-the-box scan.

- `state --json` now marks panel-owned rows that are force-healthy because the
  panel is closed with `informational: true`, and exposes an `informational`
  count on the snapshot. The human `state` view prints that count instead of
  implying every row was verified. Engine rows stay authoritative.
- Added append-only transition history: every actual machine state change is
  written to `wgcf-accounts\state-transitions.jsonl` (mutex-guarded, capped at
  5000 lines, first sighting recorded with `from: ''`). `state --json` exposes
  the last 50 as `history`; the human view prints the last 5 changes in 24 h.
  `Get-StateSnapshot` stays pure — only `state` writes history, so tests and
  other callers have no side effects.
- Tests written first (all five failed for the missing behavior): 438/0 Pester,
  lane 17/17, free-usage 24/24, doc-drift 26/0, layout 12/12. Live check:
  `state --json` returned healthy=11 / unhealthy=1 / informational=0 / history=12,
  and the human view showed the recorded transitions. Gate PASS, gateway untouched.

## v1.13.39 - 2026-11-18

Outside-the-box scan follow-up: honesty + breaker fixes.

- Fixed the v1.13.37 regression where `oc2api.ps1` stopped refreshing root
  `oc-router.pid`, the only file `tools\router-watch.ps1` gates on. Router PIDs
  are now published to both paths (`Set-RouterPid`) and removed from both, and
  the watchdog accepts either path (`Resolve-RouterPidFile`). Deleting the
  legacy file can no longer silently disable revive.
- `Get-RoutedQuietSeconds` no longer claims 86400s of quiet when a routed
  request has scrolled past its tail window; it scans 5000 lines and, for a
  present non-empty log with no routed line, reports busy (0) so rotation
  cannot proceed into a live lane.
- Added a durable hourly breaker to the WARP Proxy posture: after 3 tunnel
  key rotations in an hour the supervisor stops churning and marks the lane
  `warp-proxy-degraded`; the counter clears as soon as the lane recovers. This
  closes the most dangerous unattended case — no egress, Proxy posture, no
  wgcf fallback, key rotation all night.
- README clean-inventory section corrected from 5/4 to the live 1:1 policy.
- Tests added first (RED observed for all five behaviors): 433/0 Pester,
  lane 17/17, free-usage 24/24, doc-drift 26/0, layout 12/12. Proxy breaker
  exercised end-to-end against a durable temp state file (trip at 3, clear on
  recovery). Live watchdog run exits 0, router answers 13 models, gateway
  health 200, safe-patch gate PASS.

## v1.13.38 - 2026-11-18

- Startup show guard no longer logs a line on every healthy tick; it logs only
  when it actually restores a hidden window (`restored hidden window at try=N`)
  and when it gives up after 15 tries. Reproduced the hidden-on-startup case:
  the guard caught it at try=3 and restored a 956x1007 visible window.
- Rewrote `oc2api-selftest.ps1` with bounded hidden child processes: each child
  writes its own exit code to a temp file (Start-Process -PassThru can return a
  Process with an unset ExitCode), the runner fails if that code is missing, and
  a hard timeout kills a hung doctor/testall. This removes the `0xC000013A`
  (control-C) failure — the scheduled task now completes with `LastTaskResult 0`
  and the log shows `doctor exit=0`, `testall exit=0`, `self-test done exit=0`.
- Tests: Pester 425/0, syntax checks on both scripts, panel guard reproduced,
  scheduled task run via schtasks returned result=0, safe-patch gate PASS.

## v1.13.37 - 2026-11-18

Second imperfection scan (sidecars, tool scripts, state/release hygiene), fixed:

- `oc2api.ps1 router start` now uses the same state/PID namespace as
  `tools\model-router.ps1` and pins `OC_ROUTER_RESET=0`, so the two wrappers
  cannot spawn duplicate 8083 instances or fire a system WARP reset.
- `queue on/off` accepts a `:8083` baseURL (verified: current config recognized).
- `ocdash.mjs` fallback port is 8084, not the router's 8083; the logon task now
  persists a custom `-Port` (reinstalled with `-Port 8084`).
- `queue-proxy.mjs` reports listen errors instead of silently swallowing
  EADDRINUSE, and `oc2api.ps1` writes its PID file only after the listener
  answers, killing the child on timeout.
- `tools\health-audit.ps1` (target 1 / low water 0) and `tools\settle-debt.ps1`
  (default target 1) match the live 1:1 policy. `tools\gate-tests.ps1` no longer
  hides skipped tests as a perfect score. `tools\oc-egress.ps1` throws on a
  failed `oc2api.ps1` exit instead of reporting success.
- Hardcoded OFM bearer key removed from `bench-ofm.ps1`, `skill-capture.ps1`
  and `chair-bench.ps1` — resolved from `OC_OFM_KEY` or `opencode.jsonc`;
  `skill-capture.ps1` passes headers via a curl config file so the key stays
  out of the process list.
- `config.example.json` double UTF-8 BOM fixed (JSON parses), docs updated to
  live config values, `HANDOFF.md` rewritten to current v1.13.36 state, and
  all `stage-*` trees plus HANDOFF added to `.gitignore`.
- Known, not fixed: weekly self-test's last result is `0xC000013A` (control-C
  during the testall phase); `backups/` remains unbounded.
- Tests: Pester 425/0, lane 17/17, free-usage harness 24/24, doc-drift 26/0,
  layout 12/12, syntax checks on all changed scripts, gate PASS.

## v1.13.36 - 2026-11-18

- Fixed the misleading `app rotation: no working account found (no system tunnel was installed)` log line: automatic rotations now run on the lane that actually owns egress. `Get-RotationScope` returns `app` only when `app-lane.json` exists and gateway proxies point at loopback, `system` when a wgcf tunnel owns the wire, and `none` when nobody does — in which case the tick is skipped instead of churning. Applied to `wgcf-next`, `wgcf-fresh`, `warp-reset` and `wgcf-resume`.
- Verified live in library mode with the current topology: `appOwns=False`, `systemOwns=True`, `scope=system` — the scheduler will now use the system rotation path instead of the app-only hunt.
- Tests: Pester 425/0 (new scope-selection case), lane 17/17, free-usage harness 24/24, doc-drift 26/0, layout 12/12, gate PASS.

## v1.13.35 - 2026-11-18

Closed the remaining harmless-but-real contradictions from the v1.13.34 scan:

- Route supervisor now requires **two consecutive fresh idle samples** for a proactive WARP→wgcf restore, matching the panel's `WgcfIdleStreak >= 2` proof. One-sample lulls can no longer flip the wire under a stream; failure-driven fallback stays ungated.
- `Apply-GatewayProxies` forwards `proxyfile` and every app-lane restore carries the saved value; `Connect-WarpAppLane` preserves the ORIGINAL snapshot across lane switches so `lane-app-stop` cannot restore a previous lane.
- Panel startup self-heal: a one-shot 1.5 s timer calls the same `Show-App`/`SW_RESTORE` path as the tray Restore action if the native window comes up invisible after a relaunch.
- Tests: Pester 424/0 (supervisor gate + proxy-state assertions updated), lane 17/17, free-usage harness 24/24, doc-drift 26/0, layout 12/12, gate PASS.

## v1.13.34 - 2026-11-18

Project-wide contradiction scan (read-only, three lanes) followed by targeted fixes:

- App-only dispatch honored: `lane-connect warp` now defaults to the system handoff with config replay but respects `-AppOnly`; `wgcf-resume` in app-only scope checks the live loopback lane or runs the userspace hunt instead of installing a system tunnel; `warp-reset` added to the usque guard list.
- Lane handoff state hardened: system takeover stops any app lane first (kills its wireproxy and restores the original gateway proxies); the wgcf marker now carries a one-hour expiry and the supervisor checks wgcf tunnel liveness, so a crash cannot pin WARP stopped forever; WARP reconnect clears the marker only after verified egress and fails open to the supervisor otherwise.
- Learned quota corrected: identity helper keeps accounting on `warp` when no wgcf account is active, ledger rows are stamped by identity so a rotated lane no longer inherits another identity's usage, and the learned reset window is persisted with the cap. Removed the unreachable 80% pre-warm log branch.
- Port collision fixed: `ocdash` moved to `127.0.0.1:8084` (the model router owns 8083); scheduled task uses the new default, `/dashz` verified live.
- Harness/docs drift: `stage-lane` now tests the live sources (stale staged copy gave false green), its app-only case asserts dispatch choice rather than stubbing the function under test, and the scaffold's learned-budget case is explicitly source-only. AGENTS.md/MEMORY.md updated for the router, handoff, lane commands, test count, repo status, and non-fixed model counts.
- Tests: Pester 423/0 (new ledger-identity, marker-TTL and dispatch cases), lane 17/17 on live sources, free-usage harness 24/24, doc-drift 26/0, layout 12/12, gate PASS.

## v1.13.33 - 2026-11-18

- **Fixed the WARP auto-reconnect / wgcf conflict.** The CloudflareWARP
  service's WFP filter blocks the WireGuard UDP peers wgcf needs even while
  warp-cli says Disconnected, and Always On plus the route supervisor kept
  putting WARP back. `lane-connect wgcf -SystemImpact` now saves the current
  WARP mode to `wgcf-accounts\warp-desired.json`, stops the service, writes a
  `wgcf-accounts\wgcf-lane.json` hold marker, and runs the normal rotation to
  prove and activate an account. `warp-failover.ps1` honours that marker and
  leaves WARP stopped while the marker is enabled (same gate pattern as the
  usque lane). On failure the handoff restores WARP automatically.
- `lane-connect warp` now owns the reverse transition: clears the marker,
  starts the service, waits for the daemon, replays the saved mode only when
  it differs, reconnects and verifies egress. A daemon-not-ready window after
  service start is waited out instead of burning the connect loop.
- Verified live: wgcf handoff reached account_377 with a clean model probe,
  IPv6 egress `2a09:bac5:4fac:2e1e::498:69 warp=on`, WARP service stopped,
  supervisor logging "wgcf lane active; route supervisor leaving WARP
  stopped". Then WARP reconnect replayed the saved `Warp` mode from a forced
  `proxy` mode and verified egress; host left on WARP, Connected.
- Tests: Pester 418/0 (new 6-case `WARP / wgcf lane handoff` suite), lane
  17/17, free-usage harness 24/24, doc-drift 26/0, gate PASS.

## v1.13.32 - 2026-11-18

- Closed the learned-quota gap: the 80% forecast now triggers the **rotation**
  itself, not just the spare pre-warm. It uses the same idle gate as any other
  proactive swap (two consecutive idle evaluations, `WgcfDrainSec` 30), so the
  fresh identity is put on the wire while no stream is in flight. The spare
  verified by the pre-warm is what that swap uses.
- Token/age triggers still own the high-usage case, and a reactive 429 still
  bypasses the cadence. With no recorded epoch the token/age triggers stay
  skipped; the learned message window carries its own reset time and works
  without one.
- Tests: Pester 413/0 (learned-quota suite now asserts the rotation branch and
  the idle gate), free-usage harness 24/24, lane 17/17, layout 12/12,
  doc-drift 26/0, gate PASS.

## v1.13.31 - 2026-11-18

- **Learned quota budget.** Every free-model wall carries `retryAfterMs`;
  correlating it with the durable message ledger yields the actual message cap
  an identity walled at and the reset time. `quota-learn.json` stores the
  observed cap per identity (deduped per error, highest sample wins, 32-entry
  bound). The status line shows `learned budget: used/cap (pct%)` and the 70%
  pre-warm now also fires at 80% of the learned message budget - leaving before
  the wall instead of after it. Requires a day of ledger data to be predictive;
  until then it stays silent.
- **Router wired into the client.** `opencode.jsonc` now points the active
  provider at the free-model router (8083) instead of the raw gateway (8080).
  `tools\model-router.ps1` sets `OC_ROUTER_RESET=0` so the router never falls
  back to the system WARP registration reset - identity recovery stays with
  the app-only path. Verified live through 8083: `/v1/models` returned 12
  models and a chat completion returned 200 with `x-router-tries: 2` (the
  first model was walled, the second answered).
- **Message-budget discipline** added to AGENTS.md: on the free lane the wall
  counts messages, so batch related work into one shell call instead of one
  tool call per step. The only lever that lowers total consumption.
- Local models deliberately skipped (low-end laptop). Session-affinity hopping
  and cross-model diversification were investigated and rejected: README §Sessions
  says the hash only chooses among configured keys/proxies (there is one proxy),
  and `oc-router-state.json` shows all 13 free models walling within ~6s on the
  shared public credential.
- Tests: Pester 413/0 (new 4-case `panel learned quota` suite), lane 17/17,
  free-usage harness 23/23, layout 12/12, doc-drift 26/0, gate PASS.

## v1.13.30 - 2026-11-18

- **Rotations no longer cut the TUI connection.** Proxy changes are now
  adopted with a CSRF-authenticated `POST /api/config/reload` against the
  dashboard (session cookie + `X-CSRF-Token` from login), so new requests pick
  up the new proxy while in-flight streams keep their old connection. A
  process restart is only a fallback when reload does not report the list in
  time. Verified live: gateway PID unchanged across a reload+apply, health
  ready, proxy count correct.
- In app-only scope, automatic rotations are intercepted at dispatch:
  `wgcf-next`, `wgcf-fresh` and `warp-reset` all call the same
  `Invoke-AppOnlyWgcfRotation` — live userspace wireproxy probe of the clean
  inventory + a pool slice first (a stale "clean" row never reaches the slow
  5-port activation path), loopback wireproxy activation with a model probe,
  `state.json` bookkeeping, and direct HTTPS registration only when nothing
  answers. No `Stop-WarpCliForTunnel`, no `wireguard.exe`, no route change,
  no gateway restart. `Test-AppLaneEgress` in the panel treats a live loopback
  lane as clean in the free-usage gate.
- The app-lane state preserves the ORIGINAL gateway proxy snapshot across
  rotations, so `lane-app-stop` never restores a previous lane.
- Live limitation (honest): the end-to-end switch could not be proven during
  this run because outbound UDP 2408 was down — every userspace probe returned
  NET, the existing probe-path backoff engaged, and the rotation failed with
  no proxy/tunnel/restart change. The no-disruption mechanism itself is
  verified; a successful switch needs the UDP path back.
- Tests: Pester 409/0 (new hot-reload and app-rotation assertions), lane
  harness 17/17, free-usage harness 23/23, layout 12/12, doc-drift 26/0,
  gate PASS.

## v1.13.29 - 2026-11-18

- **Lane scope is app-only by default.** `lane-connect warp|wgcf` (both panel
  buttons) now changes only opencode's egress: gateway `config.json` proxies +
  a gateway restart. WARP uses its App-Only proxy at
  `socks5h://127.0.0.1:40000`; wgcf starts a userspace `wireproxy` bound to a
  loopback port for a verified account. No `wireguard.exe /installtunnelservice`,
  no default-route change, no `warp-cli` mode change and no `CloudflareWARP`
  service stop. Both paths fire a real model probe and restore the original
  proxies if the lane does not answer.
- `lane-app-stop` restores the saved proxy list and kills the loopback
  wireproxy (state in `wgcf-accounts\app-lane.json`).
- `-SystemImpact` (or `OC_LANE_SCOPE=system`) is the explicit opt-in for the
  original on-wire behaviour when a real system test is needed. `usque-pool`
  requires it because it stops CloudflareWARP: app-only scope refuses with
  exit 3 instead of touching the service.
- Scope boundary: rotation and free-usage recovery still use the system path -
  gating them would stop quota recovery. Existing system tunnels are not torn
  down by an app-only connect; use `wgcf-cleanup` or
  `lane-connect warp -SystemImpact` to return the host to the WARP client.
- Tests: Pester 406/0 (new 6-case `app-only lane scope` suite), lane harness
  17/17 (new app-only branch cases), layout 12/12, free-usage harness 23/23,
  doc-drift 26/0, gate PASS. Verified live that `usque-pool` refuses with the
  CloudflareWARP service still Running.

## v1.13.28 - 2026-11-18

- Durable **message meter**, because the free wall is per message/day, not per
  token. The gateway's `/api/monitor` keeps only a rolling hour of
  `metrics.series` per-minute buckets and `oc2api.log` rotates on restart, so
  the day's count used to be unrecoverable. The panel now folds those buckets
  into `wgcf-accounts\message-ledger.jsonl` (one JSON line per UTC minute,
  high-water totals, two-day trim, atomic write), dedupes on re-read, and
  shows `messages today: N ok / N total / N errors` in the status readout.
  `ok` is the messages that actually reached upstream - the total/errors split
  exposes dashboard noise separately.
  - `Get-WgcfMonitorMetrics` now returns the raw per-minute series; the status
    core fetches it at most once per 30 s (not every 3 s tick).
  - Fixed a PS 5.1 JSON trap on the way: piping an array into `ConvertTo-Json`
    produces one JSON array, so each ledger row is serialized individually.
- Pester: new `panel message ledger` suite (5 cases: high-water merge, dedupe,
  local-day filter + trim, 30 s gap, wiring assertions) - 400 tests, 0 failed.
  Verified falsified with the deliberate failing-test fixture earlier.
- Verified live after promote + panel restart: ledger 64 rows, readout visible
  via Win32 child-window text (WinForms labels are Pane, not Text, in this
  harness's UIA tree), 3/3 cycles. Gateway HTTP 200, layout 12/12, lane 15/15,
  free-usage harness 23/23, doc-drift 26/0, gate PASS.
- Caveat: the readout sums the local calendar day; the upstream free window
  resets around 08:02, so treat it as a directional meter, not the exact
  upstream counter.

## v1.13.27 - 2026-11-17

- Context hygiene, no capability removed. `AGENTS.md` 48,803 -> 33,219 bytes
  (~12.2k -> ~8.3k tokens per request): the long runtime paragraphs on usque
  ownership, wgcf state/rotation/inventory, and lane drain moved verbatim into
  `MEMORY.md` under an on-demand pointer index, with compact bullets keeping
  every decision and all doc-drift contract literals. `doc-drift` 26/0 after
  the split.
- New `tools\test-quiet.ps1`: runs the Pester suite in a child process and
  prints only `FAIL|...` rows plus `SUMMARY|failed=N|total=N` (exit 1 on
  failure). Pester's own per-test output and the library's `[oc2api]` progress
  logs stay out of the caller's context - 395 tests now cost one line instead
  of ~590. Verified green (0/395) and falsified with a deliberate failing test
  (FAIL row + exit 1).
- Verified after the trim: doc-drift 26/0, Pester 395/0, panel layout 12/12,
  lane harness 15/15, free-usage harness 23/23.

## v1.13.26 - 2026-11-17

- `lane-connect wgcf` is now find-until-valid. The old behaviour refused with
  "no wgcf account recorded; run wgcf-register first" and fell straight to the
  WARP lane when a resume failed. It now:
  1. resumes the recorded account and verifies **both** real egress *and* a
     free-model probe (`Test-ChatRaw` on deepseek) - a Cloudflare trace alone
     proved only that the tunnel carries traffic, not that the identity still
     has free messages today;
  2. when there is no record, the resume fails, or the probe answers 429/ERR,
     runs `Reset-WarpBlockWgcf -Model <model> -MaxCycles 10 -Force`: known-clean
     pre-pass, userspace wireproxy pre-scan, serial on-wire activation with
     reaping, and at the end of the stash `Auto-ScaleWarpPool -Force` registers
     toward the 1:1 target and tests the fresh identity - it keeps going until
     a block actually answers 200 on the model;
  3. falls back to the system WARP client only after the hunt lands nothing,
     so the host is never left dark.
  Bounded by `MaxCycles` 10, the registration backoff and Cloudflare's
  throttle gate - a second click retries rather than churning without end.
- Verified live end to end (exit 0): resumed account_301, egress fine but the
  model probe answered 429, so the hunt rejected it, saw account_301 burn and
  cool, then landed account_335 with a clean `2a09:bac5:4fab:2e1e::/64` and a
  200 probe; `test` now PONGs on that block and clean inventory reads 1/1.
- `stage-lane\run-isolated-test.ps1` 15/15 (new cases: no-account hunts,
  empty hunt falls back to WARP, walled-but-connected block triggers the hunt,
  resume still short-circuits on a 200 probe), Pester 395/0, doc-drift 26/0,
  gate PASS.

## v1.13.25 - 2026-11-17

- **wgcf inventory is 1:1** at the operator's request: one block on the wire,
  one verified spare - no pile of blocks of unknown health.
  - `$script:InventoryTarget` 5 -> 1, `$script:InventoryLowWater` 4 -> 0
    (`PoolTarget` alias follows): a sweep registers at most one replacement and
    only when no verified spare is waiting. The GUI mirrors it
    (`WgcfCleanTarget` 1, `WgcfCleanLowWater` 0), so the audit gate and the
    120 s autoscale cadence fire only when the spare is actually missing.
  - Every inventory sweep now purges accounts untouched past
    `$script:StaleAccountSec` (30 min) before classifying - skipped on
    `-DryRun` - so "not sure if working" blocks are deleted instead of
    accumulating. The active account, the pinned backups and the last-two floor
    stay protected. First live run: 42 profiles -> 9 (95 stale purges logged).
  - **70% pre-warm** (`Maybe-WgcfSched`): while the live block is still
    serving, at 70% of its budget (>=119k uncached prompt tokens or >=17.5 min
    age) the scheduler verifies one clean spare via `autoscale` (probe existing
    candidates first, register only if none passes), gapped to 120 s. It never
    rotates - the 100% trigger (170k tokens / 25 min / 429) still owns that
    decision, and with the spare waiting the swap is instant.
  - Refill debt can no longer regrow a pile: `Test-WgcfInventoryRefillDue`
    puts the target check ahead of debt (at target, a refill never fires),
    `Get-WgcfRefillNeed` clamps to the target deficit (debt accelerates, never
    inflates), and the settle path registers toward the target and cancels the
    remainder when the 1:1 pool is full. The 18 replacements owed under the old
    5-target policy were migrated to 0 as part of the switch.
  - Auto-Rotate is now ON in `gui-state.json` - the pre-warm is a scheduler
    feature and the reactive path needs it armed; toggle in the panel to turn
    the whole proactive policy off.
- Verified live: Pester 395/395 (3 runs), `stage-freesig` harness 23/23 (3
  runs, now covering the pre-warm: fires at 70% with no spare, suppressed with
  one waiting, silent below 70%, 100% trigger still rotates), layout 12/12,
  lane harness 13/13, doc-drift 26/0, gate PASS, panel restarted (one instance,
  956x1007), end-to-end PONG on the lane after the sweep activated a verified
  wgcf block.

## v1.13.24 - 2026-11-17

- Free-usage resume actually resumes on the WARP lane. The egress gate
  (`Test-CleanAgentEgress`) only understood the wgcf tunnel and the usque pool,
  so with `warp.enabled=false` and no wgcf account it reported "not clean"
  forever: the panel rotated `warp-reset` every gap until the hourly cap and
  never resumed the session - even after a reset whose own probe answered 200.
  The gate now recognises the system WARP lane, with a successful
  registration reset recorded after the failure (`warp-reset-state.json`)
  as the proof, and `Advance-EgressRecovery` releases the recovery gate on the
  same evidence instead of sitting out its 300 s timeout.
- The wall is a daily window, and the error carries the refill time. Signals
  now read `$.error.retryAfterMs` (`ResetAtMs = error + retryAfter`), the loop
  buys at most 3 rotations per walled message (`FreeUsageRotateAttemptCap`),
  and once the budget is spent it records a hold on the session
  (`holdUntil`/`holdErrSec` in `free-usage-resume.json`) and waits for the
  reported window instead of churning registration resets.
- When the window opens the session resumes by itself, even though the error
  has long left the 30-minute scan window: the held session triggers one
  widened DB read (`holdErrSec`-anchored), its age filters are relaxed for that
  session only, and a fresh user turn or a gone session releases the hold
  (two misses 30 s apart).
- A hung resume child can no longer wedge detection forever: the run is
  abandoned after 30 minutes (`FreeUsageResumeStartCapSec`), the child is
  stopped, and `Complete-FreeUsageResume -Force` can clear a half-failed start.
- `Test-WarpResetSince` unrolls the nested-array shape PS 5.1 `ConvertFrom-Json`
  hands back through the pipeline (same guard oc2api.ps1 already carries) -
  without it the warp-lane proof never fired.
- One clock seam for the machine (`Get-FreeUsageNow`) so the harness can step
  time; `stage-freesig\run-isolated-test.ps1` drives 19 cases (warp-lane gate,
  gate release, rotation budget, window-open resume, hang cap, ledger
  round-trip) against stubs; Pester gains the `panel free-usage reset-aware
  hold` suite (5 tests) and the free-usage/egress-gate harnesses stub the new
  seams. Full suite 395 tests, 0 failures; gate PASS; panel restarted and
  verified live (one instance, 956x1007 at 482,12).

## v1.13.23 - 2026-11-17

- Panel `Direct-client WARP` card cleaned up. Four shortcuts removed at the
  request of the layout: `Rotation` (dashboard shortcut), `Blocks`
  (`usque-blocks`), `WARP Diag` (`warp-diag`) and `wgcf List`. All four remain
  available in the CLI (`wgcf-list`, `usque-blocks`, `warp-diag`) and the
  dashboard still carries the rotation view - they were only crowding the card.
- The card was genuinely broken, not just busy: it carried four overlapping
  rows, so `Connect WARP` sat on top of `Test Proxies` and `Proxy Fallback`,
  `Connect wgcf` covered `Rotation`, and `wgcf Use` covered `Usque Lane`. It is
  now three clean rows with 8 px gutters, every button inside the card:
  - row 1 (y=510): Fresh WARP Block · Our Free Model · Auto-Rotate · Force Rotate · hint
  - row 2 (y=554): wgcf Download · wgcf Register · wgcf Fresh · Unlock Desktop · wgcf Use · Usque Lane
  - row 3 (y=592): Connect WARP · Connect wgcf · Test Proxies · Proxy Fallback · Auto-Scale · Watchdog
- New `tools\panel-layout-test.ps1 [-Path <gui.ps1>]`: parses every `New-Btn`
  coordinate in the card band (including the loop-built wgcf row), fails on any
  pairwise overlap, any button outside the card, the four removed shortcuts
  reappearing, or a kept control going missing. 12/12 on the live file, and
  verified to fail by reintroducing an overlap.
- Verified live: gate PASS, panel restarted through the logon task (HIGH, one
  instance, 956x1007), all 17 control rects read back over UI Automation with
  zero overlaps and three distinct rows, the four removed labels gone from the
  tree, a captured screenshot checked, and `Connect WARP` driven by real mouse
  clicks three cycles - each logged `lane-connect: system WARP client is up and
  egress reports warp=on`. Egress still `warp=on`.

## v1.13.22 - 2026-11-17

- Direct-client egress lane is now one click in the panel, next to the Usque
  toggle: `Connect WARP` (green) and `Connect wgcf` (ghost) on the
  `Direct-client WARP` card, both run elevated. `Unlock Desktop` had been
  covered by the Usque button; it now sits at x=590, Usque at x=728.
- New CLI verb `lane-connect [warp|wgcf]` (`Connect-DirectLane`). The lane is
  chosen explicitly, never silently: putting a wgcf account on the wire
  disconnects warp-cli, and openhop's App-Only lane needs the client Connected
  to have a proxy at `127.0.0.1:40000` at all. An earlier auto-prefer version
  proved this the hard way - one call resumed `account_269` and left the
  openhop lane dead.
- `warp` lane: takes the route back from an active wgcf tunnel first
  (`Stop-WgcfWireGuardTunnel` / `wg-quick down`, then clears the recorded
  account), then connects warp-cli and waits for `warp=on` through the
  posture-appropriate tracer (SOCKS5 listener in proxy mode, direct otherwise).
  A client that says `Connected` while its proxy is dead gets exactly one
  rebind, not a spin. Bounded at 45 s and fails honestly.
- `wgcf` lane: refuses unless the activation mode is really `wireguard` /
  `wg-quick` and an account is recorded (so `Wgcf-Resume`'s "nothing to
  resume" success cannot be mistaken for a live lane), then resumes that
  account; a failed resume falls back to the WARP lane.
- Both paths hold the wgcf tunnel lock, and `lane-connect` is refused while the
  usque lane owns egress.
- Verified in isolation (`stage-lane\run-isolated-test.ps1`, 13/13, three
  cycles) with warp-cli, curl, clock/sleep, wgcf state/tunnel and the tunnel
  lock stubbed: wgcf lane refuses without WireGuard and without an account,
  resumes the recorded account, warp lane tears down a live wgcf tunnel, one
  rebind for a dead proxy, bounded honest failure, busy lock touches nothing,
  failed resume falls back to WARP. Then live: promoted through the gate
  (Pester + `/healthz` 200, encodings preserved), `lane-connect warp` repaired
  the real lane (wgcf tunnel removed, `Connected`, `:40000` open, `warp=on`),
  and the panel was restarted and driven by real mouse clicks three times -
  each cycle logged `lane-connect: system WARP client is up and egress reports
  warp=on`.

## v1.13.21 - 2026-11-17

- `warp-reset` no longer dies on its own advisory trace. With the client in
  proxy posture the pre-trace goes through the local WARP SOCKS5 listener
  (`socks5h://127.0.0.1:40000`), and that listener has intermittent dead
  windows; `curl -sS` then writes `curl: (28)` to stderr, which under the
  script's `$ErrorActionPreference='Stop'` arrives as a TERMINATING
  NativeCommandError. A 5 s listener hiccup aborted the whole reset before it
  touched anything (observed at 10:48, `oc2api.ps1:8525`).
- New `Invoke-CurlTraceBounded` helper: runs curl with a local
  `$ErrorActionPreference='Continue'`, discards stderr, and returns `''` on any
  non-zero exit. Used by both the pre- and post-trace.
- Proxy posture only: an empty pre-trace now means "listener not answering".
  One bounded `disconnect` + `connect` rebind is attempted (20 s), then the
  trace is retried. If the listener stays dead the reset refuses before the
  registration delete/new and records nothing, so a listener problem can no
  longer burn the 4/hour failed-reset cap or mint an unverifiable identity.
  Direct posture is unchanged: an empty trace still resets, no rebind.
- Verified in isolation (`stage-curltrace\run-isolated-test.ps1`, 6/6, 3
  cycles) with warp-cli, curl, the tunnel lock and the model probe all stubbed:
  dead proxy returns `''` without throwing, live trace still returns the body,
  dead listener refuses with zero registration churn and no state write,
  rebind-then-reset proceeds, healthy listener skips the rebind, direct posture
  never rebinds. Promoted through the safe-patch gate (Pester + `/healthz`
  200).

## v1.13.20 - 2026-11-17

- openhop `NoRealIpError` refusals closed without patching openhop: its
  `zen_proxy` refuses OpenCode traffic the instant the App-Only WARP SOCKS5
  listener (`127.0.0.1:40000`) does not answer, and that listener is unbound
  for a beat while WARP rebinds it around a hop - so requests landing in that
  beat were dropped even though the tunnel was seconds from working.
- `tools\openhop-wait\zen_proxy_wait.py` wraps `zen_proxy._open_warp_direct`
  with a bounded retry (default 20 s, `OUC_WARP_PROXY_WAIT_SEC`, clamped
  2-60 s; 0.25 s backoff capped at 1 s). A refusal that reports a real leak
  (`leaking the real IP`) is never retried, and when the budget runs out the
  original `NoRealIpError` propagates, so fail-closed behaviour is unchanged.
- `tools\openhop-wait\sitecustomize.py` installs one `sys.meta_path` finder
  that only claims the name `zen_proxy` and patches the module after its own
  code has run. It lives in the user's site-packages, not in openhop's tree,
  because `openhop_app._deploy_scripts_and_shims()` re-copies every worker
  script out of the PyInstaller bundle on each launch/repair and would
  overwrite an edited `scripts\zen_proxy.py`.
- `tools\openhop-patch.ps1 -Status|-Install|-Uninstall|-Test [-Deep]` manages
  it: status shows installed/active/keeper-pid/worker version, install backs
  up a third-party `sitecustomize.py` if one exists, and `-Test` runs the
  wrapper in an isolated temp dir with a fake `zen_proxy` (patched on import,
  waited ~2.75 s for a 2 s budget, 5 attempts, leak refusal immediate,
  re-wrap idempotent). `-Deep` also imports the real `zen_proxy` and asserts
  the wrapper landed.
- The running keeper holds the old module in memory; the wrapper loads on its
  next start (openhop restart or reboot). Nothing in openhop was modified and
  nothing restarted to install it.

## v1.13.19 - 2026-11-17

- tools\council.ps1: default route moved off the local WARP gateway. Seats
  and the chairman now call opencode's own inference door
  (`https://opencode.ai/inference/openai/v1/chat/completions`, `Bearer
  public`) with the equivalent free-model ids - the same anonymous lane the
  OpenCode client uses. `baidu/ernie-5.5-flash-preview:free` (an
  OFM-profile model) is replaced by `hy4-flash-free`; every remaining default
  id exists on that door.
- Existing overrides still work: `-BaseUrl`/`-ApiKey` for the gateway,
  `council-profiles.json` for per-model routes (workbuddy/OFM, Kilo, etc).
- sift.ps1 (`sift council`): inherits the new defaults and gains
  `-Models a,b,c` to choose the seats per run.

## v1.13.18 - 2026-11-17

- warp-failover.ps1: three honesty fixes found by live forensics after the
  supervisor churned a healthy full-tunnel WARP into a structurally-dead wgcf
  ladder for half an hour:
  - Test-WgcfHealthy fake-positive closed: with the WARP client parked in
    Proxy mode, the direct IPv6 egress probe exits via the HOME address
    (warp=off) and passed as "healthy wgcf". A parked Proxy client now
    disqualifies wgcf, and the probe must report warp on/plus - a real wgcf
    tunnel is a WARP registration over WireGuard, so its trace says warp=on.
  - WARP recovery loop bounded: after 3 verified-failed Restore-WgcfPrimary
    attempts the recovery clock is cleared and the supervisor parks on WARP
    instead of churning the route every cycle. Deferred attempts (lane busy)
    don't count as failures and now push the clock forward instead of
    deferring every 15s pass.
  - The route.mode=warp reconnect no longer fires unconditionally: a
    connected WARP is only re-asserted when the parked mode drifted (e.g. a
    DNS-only pin); a real drop reconnects as before.

## v1.13.17 - 2026-11-17

- Fix: warp-cli mode string mismatch. Current client builds report proxy
  posture as `Mode: WarpProxy on port 40000`, not `Mode: Proxy` - the
  supervisor's warp-proxy branch never matched, fell through to the wgcf
  ladder and churned the tunnel (SOCKS5 listener flap, engine saw
  "proxy unavailable"). All mode checks now match the `Proxy` substring
  (warp-failover.ps1 branch + Test-WarpProxyLane, panel egress line,
  warp-reset traceArgs).

## v1.13.16 - 2026-11-17

- WARP proxy posture (openhop steal #1): the system WARP client parks in
  `warp-cli mode proxy` and tunnels for its local SOCKS5 listener
  (127.0.0.1:40000); the gateway egresses through
  `proxies: ["socks5://127.0.0.1:40000"]` instead of full-tunnel default
  routing. Scoped egress - only the engine rides WARP, the rest of the PC
  keeps the home IP.
- warp-failover.ps1: proxy-aware supervisor. New first branch keeps the
  lane alive (connect / disconnect+connect / `tunnel rotate-keys`
  escalation ladder - fresh key-pair, same registration), parks in
  `warp-proxy` / `warp-proxy-degraded` and never fires the wgcf or
  full-tunnel fallback ladders from proxy posture. New
  Invoke-WarpProxyProbe / Test-WarpProxyLane verify egress through
  socks5h://127.0.0.1:40000, not the system route.
- oc2api.ps1: warp-reset trace verification is proxy-aware (in Proxy mode
  the cdn-cgi/trace probe runs through the SOCKS5 listener, so warp=on is
  read honestly instead of failing on the direct route); `state` knows
  the warp-proxy / warp-proxy-degraded route states.
- oc2api.ps1: new `desktop-unlock [--dry-run]` command - clears the
  OpenCode Desktop LOCAL free-limit lock (drafts.sqlite state rows
  free-limit / go-upsell / %free%limit%). That lock outlives the real
  upstream wall and keeps the app blocked even when upstream serves
  again; UI-state repair, never quota bypass.
- tools\desktop-unlock.mjs: node:sqlite implementation (WAL-safe while
  the Desktop app runs; never touches history or the session DB).
- Panel: egress line reports "WARP SOCKS5 proxy (127.0.0.1:40000)" when
  the client is parked in proxy mode (Get-LaneStatus now caches the
  warp-cli mode); new "Unlock Desktop" button in the Direct-client WARP
  card runs `desktop-unlock`.

## v1.13.15 - 2026-11-16

- Panel: "Direct lane" button next to Test Model - runs the lane #2 probe
  against the selected model and streams the verdict into the output box.
- oc2api.ps1: new `direct <model> [tries]` command wrapping
  tools\direct-lane.ps1 (exit codes pass through: 0 answered, 4 walled,
  3 reset refused).

## v1.13.14 - 2026-11-16

- tools\direct-lane.ps1: lane #2 probe. Runs the real `opencode` CLI
  (`--standalone --archived`, throwaway probe DB, real session DB never
  touched) straight at opencode.ai, bypassing the engine. Classifies
  answered / walled (`Free usage limit` or opencode.ai's own
  `bili_throttle_terminal` forward-breaker) / unknown-model / timeout;
  `-ResetOnWall` chains `warp-reset` (cap-aware), `-FreshDb` drops the
  throwaway DB for a brand-new client instance. Exit codes: 0 answered,
  1 error, 2 model unknown, 3 reset refused, 4 walled.
- Finding: lane divergence is real - the engine lane (inference API) and
  the direct client lane (client API) are separate doors with independent
  breaker states; engine 200 while the client lane walls the same minute.
  bili is opencode.ai's forward-proxy layer, not local software.

## v1.13.13 - 2026-11-16

- Restore the v1.13.12 panel header (live egress + lanes row) and the gemini-web
  bridge card, both lost when a `safe-patch apply` ran with the default `stage`
  directory left stale: the gate promoted a pre-bridge `stage\oc-unlimited-gui.ps1`
  over the edited live file and the result was committed as v1.13.12. Recovered
  from the promote-time backup; nothing else in that commit survives review.
- tools\safe-patch.ps1: stale-stage guard. In apply mode the wrapper now refuses
  (exit 1) when a stage copy is older than the live file it would overwrite -
  that combination can only revert newer work. `-Force` overrides deliberately;
  the edit-the-stage-copy workflow is unaffected because editing makes the stage
  copy newer than live.

## v1.13.12 - 2026-11-16

- Panel header shows the truth about all three lanes. The old line read the
  engine's `/healthz` warp block only, so with the gateway in direct mode it
  said "WARP off (system direct route)" even while the system WARP client was
  Connected and carrying the egress. The header now reports live egress from
  `warp-cli status` (Connected/Connecting/Disconnected/service-stopped), plus
  a lanes row: wgcf tunnel + fresh-clean count vs target, usque lane on/off
  with healthy-exit ratio from `usque-pool.json`, and the failover supervisor's
  current mode from `warp-failover-state.json`. warp-cli and the clean-count
  scan are cached for 12s so the 3s tick stays cheap.

## v1.13.11 - 2026-11-16

- warp-reset: daemon pre-flight. When `warp-cli` cannot reach the CloudflareWARP
  daemon, `warp-reset` now refuses instantly and records nothing - such attempts
  make zero registration-API calls, so they are not churn and must never consume
  the 4/hour failure cap. Previously four daemon-down attempts saturated the cap
  and blocked the productive reset for the rest of the hour (2026-11-16 19:13).
  The absolute 12/hour ceiling is unchanged and counts only attempts that
  actually churned; the failed tier keeps guarding real connect-fail loops.

## v1.13.10 - 2026-11-16

- Router watchdog: the route supervisor (`warp-failover.ps1`) now keeps the
  model-router sidecar alive. A dead sidecar leaves `oc-router.pid` behind
  while `:8083` stops answering; every 60s the supervisor spots that, revives
  via `router start`, and confirms within 20s. Capped at 3 revives per rolling
  hour (`oc-router-watchdog.json`); `tools/router-watch.ps1` exits 0/4/2/1 and
  logs `[watchdog]` lines to `oc-router.log`. Root cause it guards against:
  the sidecar died silently mid-session while `opencode.jsonc` pointed at
  `:8083`, so clients latched ECONNREFUSED circuit-breakers.
- `oc2api.ps1` hardening: the 9 direct `warp-cli status` reads no longer
  terminate under `ErrorActionPreference=Stop` when the CloudflareWARP daemon
  is down (usque lane active keeps it stopped by design). The merged
  NativeCommandError is now caught and treated as "daemon unreachable", which
  un-breaks `doctor --json` and the Pester `doctor --json` tests whenever the
  daemon is not running. Side effect: `doctor` no longer exits 1 with 0
  failures in that posture.
## v1.13.9 - 2026-11-16

- Router failover chain gains `hy4-flash-free` (13 models; the gateway exposed
  it but the chain's hard-coded try budget of 12 would have dropped it from the
  walk). `OC_ROUTER_MAX_TRIES` now derives its default and ceiling from the
  chain length, so adding a model can never silently under-budget failover
  again; an explicit override is still honoured but clamped to the chain.
- Selftest: 3 new checks (default chain carries hy4-flash-free, no duplicate
  ids, boot-log try budget equals the whole chain) — 55 total.

## v1.13.8 - 2026-11-16

- Router warp-reset hook: when the router's whole model chain walls on the
  global free-usage bucket, it now fires `oc2api.ps1 warp-reset` itself,
  clears its quarantine windows, and serves the retried request instead of
  returning the 429 (response header `x-router-reset: done`). One reset in
  flight, 60 s minimum gap (`OC_ROUTER_RESET_MIN_GAP_SEC`, 10-600), bounded
  wait `OC_ROUTER_RESET_TIMEOUT_SEC` (default 120, 30-300; the child is never
  killed mid-reset), kill switch `OC_ROUTER_RESET=0`. `GET /_router` gained a
  `reset` row (`enabled/lastAt/lastResult/attempts/refused`). Refusals (the
  warp-reset outcome cap) and failures fall back to the normal exhausted
  response. Selftest extended to 52 checks (single-flight, refuse/fail paths,
  disabled, 403-only chains); `node tools/router-selftest.mjs` 52/52.
- `oc2api.ps1 router [start|stop|status|on|off]`: sidecar lifecycle beside
  `queue`. `router on` starts `tools/model-router.mjs` on `:8083` and points
  `opencode.jsonc` at it; `router off` restores `:8080` and stops the sidecar.
- README: wall-model paragraph corrected to the global credential bucket
  (identical Retry-After across exits + home IP), router sidecar documented.

## v1.13.7 - 2026-11-16

- Panel: antigravity toggle text now renders. The 500px-wide empty
  gemini-web account label overlapped the button and painted over it
  (earlier-added controls win the paint order); label narrowed to 290px
  and the antigravity toggle is a filled accent button.

## v1.13.6 - 2026-11-16

- Panel: antigravity bridge toggle beside the gemini-web bridge.
- Panel header is now lane-aware in real time: when the gateway egresses
  through the usque proxy list (healthz has no `warp` block but
  `proxies.total > 1`) the status line reads "egress via usque lane: N/M
  proxies healthy" instead of the wrong "WARP off (system direct route)".
- A 503 with a proxy list now shows "Gateway: DEGRADED - usque lane
  unhealthy" with the healthy/total counts (previously mislabeled
  "Gateway: STARTING" forever, since that branch assumed the warp pool).

## v1.13.5 - 2026-11-16

- Panel: show gemini-web account email (profile identity) beside bridge.

## v1.13.4 - 2026-11-16

- Panel: show gemini-web bridge account suffix beside toggle.

## v1.13.3 - 2026-11-16

- `warp-reset` cap is now outcome-based: only FAILED resets (probe still 429
  or errored after the new identity, or no tunnel egress) count toward the
  4/hour cap; productive resets - the ones that actually cleared the wall -
  are limited only by an absolute 12/hour ceiling (registration churn is what
  Cloudflare flags). State file entries are `{ts, ok}` now; legacy bare
  timestamps are treated as ok so history never trips the failure cap.
  The not-connected failure path now records `{ts, ok=false}` too — the
  registration delete+new has already happened by then, so an unrecoverable
  warp-cli can no longer churn registrations with zero cap accounting.
  Rationale: a fresh identity bucket burns in ~10-15 min of heavy use, so a
  flat 4/hour cap ran dry exactly when the feature was working.
- `warp-reset-state.json` added to `.gitignore` (runtime state).

## v1.13.2 - 2026-11-16

- Panel: the gemini-web bridge toggle now actually starts/stops uvicorn
  instead of flipping state only.

## v1.13.1 - 2026-11-16

- Panel: gemini-web bridge refresh button.

## v1.13.0 - 2026-11-16

- New `warp-reset [model]` command: deletes and re-registers the system WARP
  client identity, then reconnects and (optionally) probes a model. The
  upstream free-usage wall keys on the WARP registration identity when the
  gateway rides the system client (`warp.enabled=false`), so a reset re-mints
  the one thing the wall counts - the panel's free-usage ladder now falls back
  to it whenever the wgcf clean pool is empty (prefers `wgcf-next` first).
  Guardrails: hourly cap of 4 resets (state in `warp-reset-state.json`), the
  wgcf tunnel lock so the route supervisor never fights a reset mid-cycle,
  bounded waits, and a pre/post egress trace so the log shows the exact
  identity change. Never needs elevation; never touches the wgcf tunnel.

## v1.12.9 - 2026-11-16

- The route supervisor no longer overrides a user-pinned WARP mode.
  `Set-WarpMode` reads the current `warp-cli settings` first; when the client
  reports `(user set) Mode: DnsOverHttps` it refuses every switch (full-tunnel
  and proxy) and logs `user pinned WARP mode to DNS-only (HTTPS); refusing
  '<mode>' switch`. The 429 egress-recovery ladder used to persist
  `Mode: Warp` into the client config, silently discarding a user-set
  DNS-only (HTTPS) pin mid-test. Recovery resumes when the pin is lifted.

## v1.12.8 - 2026-11-15

- `tools/usque-capacity.ps1` now traces egress over the IPv6 literal
  (`https://[2606:4700:4700::1111]/cdn-cgi/trace`) first and falls back to the
  A-record URL only when that fails. The A-record trace resolves to the shared
  WARP IPv4 NAT, so every exit used to report the same `104.28.x.x` address and
  the per-port listing could not tell the exits apart; the IPv6 literal shows
  the per-device `/64`. Verified live: 12/12 exits report 12 distinct `/64`
  blocks.

## v1.12.7 - 2026-11-15

- The model router now trusts the upstream `Retry-After` on a 429 instead of
  guessing. Measured on this lane the header read `39026` seconds (~10.8 h) and
  was identical on three different `/64` exits (`41100`/`41103`/`41107`), because
  the free-tier counter is keyed on the shared `public` credential and not on the
  egress block. The old 300 s guess therefore re-probed a ten-hour block every
  five minutes and spent a real request each time.
- `parseRetryAfter()` in `tools/model-router.mjs` accepts both delta-seconds and
  HTTP-date forms, ignores unparseable or non-positive values, and caps the
  window with `OC_ROUTER_RETRY_AFTER_MAX_SEC` (default 3600, range 60-86400). The
  one-hour default re-tests a blocked model hourly so a refilled budget is
  noticed quickly; set it to 86400 to trust the header outright.
- Applies to both paths: a live request that 429s in `routeChat`, and a
  `--probe`/warm-probe result, so `oc-router.cmd status` shows the real window
  (observed `cool 3595s`) rather than a five-minute fiction.
- `tools/router-selftest.mjs` stub now sends `retry-after: 900` on its 429s and
  asserts the cooldown reflects the header rather than the router's own
  `OC_ROUTER_COOLDOWN_SEC=120`: 25 passed, 0 failed.

## v1.12.6 - 2026-11-15

- Added a free-model router in front of the gateway: `tools/model-router.mjs`,
  started by `tools\model-router.ps1` (or `oc-router.cmd`), listening on
  `http://127.0.0.1:8083/v1`. The upstream free tier throttles per model family,
  not per egress block — a blocked model answers 429 on all twelve exits at once
  (`"attempts":12`, twelve identical `anon:429` legs), while other free models on
  the same lane answer normally. Rotating exits therefore cannot recover a
  request; switching models can.
- Routing: ask for any model, including a blocked one, and the router re-sends the
  same body with the next free model in preference order. A model that answers
  429/403 is quarantined with exponential cooldown (300 s doubling to a 3600 s
  cap), a network failure gets 45 s, and request-level 400/404/413/422 errors are
  passed through untouched instead of being retried. Success sets
  `x-router-model`, `x-router-tries`, and `x-router-requested`. Quarantine
  persists to `%LOCALAPPDATA%\oc-unlimited\router\router-state.json`, so a restart
  keeps what live traffic already taught it.
- Streaming is relayed chunk by chunk with `text/event-stream` intact, non-chat
  routes pass through byte for byte, and `GET /_router` reports each model's state
  (`open`/`cooling` with seconds left) so an operator can see which free models are
  usable right now without spending quota.
- `tools/router-selftest.mjs` proves it against a stub upstream (no quota spent):
  24 checks covering quarantine, fail-open-once when every model is blocked,
  request-error passthrough, streaming, passthrough routes, and state persistence.
- Measured on the live lane at the time of writing: 6 of 12 free models open
  (`beam-free` took 30/30 sequential requests with no 429 at all), 6 in quota
  cooldown. With the router, a request for `deepseek-v4.1-flash-free` was served by
  `nemotron-3.5-lightning-free` on try 2, streaming included.

## v1.12.5 - 2026-11-15

- Killing a process that a higher integrity level spawned now works. `Stop-Process`
  opens its target with a wide access mask and is refused with ACCESS_DENIED even
  when the caller is allowed to terminate it, so a wedged `usque` listener or a
  gateway started from an elevated shell survived every restart, kept owning its
  port, and made each later restart report a false success. `Stop-ProcessHard`
  tries `Stop-Process` first, then falls back to `OpenProcess(PROCESS_TERMINATE)`
  plus `TerminateProcess`, which is enough for a same-user process across
  integrity levels. `Stop-Gateway`, `Stop-UsqueProcesses`, and the stray sweep
  all use it.
- A gateway restart is no longer reported as successful when it did not happen.
  The gateway reads its proxy list only at startup, and `Start-Gateway` returns
  early on an already-ready instance, so `Stop-Gateway | Out-Null; if
  (Start-Gateway)` claimed success while the old process still served the old
  list. `Restart-GatewayForProxies` gates the restart on `Stop-Gateway`'s result
  and then polls `/healthz` for up to 45 s until `proxies.total` reaches the
  intended count, warning `gateway serves N proxy line(s), expected M` when a
  stale process still holds port 8080. Appends, the additive refresh, the pool
  build, duplicate retirement, and `usque-stop` all route through it, so a new
  exit is only announced as in rotation when the gateway agrees, and a stop that
  cannot put the old list back is reported instead of silently leaving the
  gateway on a dead lane.
- Root cause evidence: `Stop-Process -Id 13396 -Force` returned `Access is
  denied` for a same-user pid, while `OpenProcess(0x0001)` + `TerminateProcess`
  killed it immediately and the listener on 41102 was free again.

## v1.12.4 - 2026-11-15

- A live exit that stops answering no longer keeps `healthy = true` forever.
  The maintenance probe refresh used to skip any failed probe (`if (-not
  $probe.Ok) { continue }`), so a wedged listener kept its flag, stayed in the
  gateway list, and swallowed every request routed to it. A failed probe now
  clears the flag and persists it.
- Maintenance recycles a wedged listener instead of skipping it. The revive
  pass only looked at `Test-UsqueExitAlive` (pid liveness), so a pid that lived
  while the SOCKS handshake never completed was treated as healthy and skipped.
  It now falls through to `Restart-UsqueExit` (which kills and respawns when its
  own probe fails) and logs `port N answers nothing; recycling it`.
- Both defects were found on the live lane after v1.12.3: port 41104 held pid
  9948, listened, and answered no `cdn-cgi/trace` at all while the other eleven
  exits returned distinct /64s.

## v1.12.3 - 2026-11-15

- The usque lane now refills by appending, not by shrinking. A rotation
  recycles a slot, so the fleet stayed short whenever a build dropped a block
  (8 requested, 7 admitted) and a shared /64 could sit in the list forever.
  `Add-UsqueExit` picks a free loopback port, registers a fresh WARP identity,
  and appends the exit to state — retrying up to 5 identities until the new
  /64 does not collide with a sibling. The gateway proxy list is rewritten and
  restarted once per appended exit, never per probe.
- `Invoke-UsqueAppendRefill` measures lane width in distinct /64s, not live
  processes (two exits behind one block share a quota bucket), and tops the
  fleet up to `target_count` one exit per maintenance pass.
- `Remove-UsqueDuplicateExits` retires the surplus exit after a successful
  append, keeping the lowest port per /64 so the gateway list stays stable.
- New `usque-append [target] [adds]` command; `usque-status` prints the target
  distinct-/64 count; `Start-UsquePool` records `target_count` in state.

## v1.12.2 - 2026-11-15

- The usque exit probe now traces over IPv6 first and falls back to IPv4.
  WARP's IPv4 egress is a shared NAT pool, so the A-record trace reported an
  address two devices can share; the distinct-/64 admission gate then dropped
  healthy exits as "duplicates" (4 of 8 at the last build, all on
  104.28.194.x/104.28.226.x). Probing `https://[2606:4700:4700::1111]/cdn-cgi/trace`
  returns the per-device `2a09:...` /64, which is the key the quota actually
  uses. The parallel batch probes IPv6 and retries failed ports through the
  single-exit path, which owns the IPv4 fallback.

## v1.12.1 - 2026-11-15

- Usque rotation is now per-exit instead of one global gate. The maintenance
  pass derives a tick of `rotate_minutes * 60 / exit_count` (floor 60s), then
  refreshes only the exits whose `replaced_at`/`created_at` is older than
  `rotate_minutes`, oldest first. A busy pool no longer starves rotation: the
  deferral message changed to "all due exits busy ... rotating anyway", and
  pressure rotation still ignores busy exits entirely.
- Exit registration is paced and breakered. `Register-UsqueExit` spaces
  attempts by `UsqueRegisterSpacingSec` (3s) and stops early when
  `UsqueRegisterBreakerCount` (4) failures land inside
  `UsqueRegisterBreakerWindowSec` (300s), so a Cloudflare registration throttle
  no longer burns the whole attempt budget into a 10s backoff burst.
- Every registration attempt is appended to `usque-attempts.jsonl`
  (`{time,op,label,ok,mode,error}`), labelled at each call site
  (`standby`, `exitN`, `replace-N`), giving per-exit attribution for the
  429-vs-429 correlation the council asked for.

## v1.12.0 - 2026-11-15

- Elevated windows no longer run a private `--standalone` server, so they stay
  live: the phone bridge can only reach the shared service, which is why an
  admin window only showed a phone prompt after reopening the session. Admin
  windows now attach with `--server http://127.0.0.1:<port>` to a High companion
  service (`Get-HighLane`, password in `%LOCALAPPDATA%\oc-unlimited\high-service.json`,
  started on first elevated launch) and stay genuinely elevated, because the
  server that runs tools runs inside the High lane.
- `Open-OpenCode` registers each elevated session in
  `%LOCALAPPDATA%\oc-unlimited\high-sessions.json`, and the launch wrappers
  export `OPENCODE_PASSWORD` from the lane config, so an elevated TUI attaches
  without a prompt.
- The High lane is additive: the Medium background service on 28894 is
  untouched, so normal windows and their tools keep their current level.
## v1.11.23 - 2026-11-15

- Usque builds now admit only distinct egress /64s: a candidate exit whose /64
  is already held by an admitted exit is dropped (process stopped) before the
  gateway proxy list is written, so `config.json` never lists two proxies behind
  one quota bucket (the N=12 build once admitted 9 exits / 6 blocks). Added the
  `Test-UsqueSubnetTaken` helper and Pester coverage for /64 splitting, build
  admission, and the atomic BOM+CRLF gateway config write.
## v1.11.22 - 2026-11-15

- Rotation no longer freezes when the gateway holds keep-alive sockets: an exit
  counts as busy only for connections younger than 20 minutes, busy deferrals are
  capped at two passes (then one rotation is forced), and pressure rotation
  ignores busy exits.
- New `usque-refresh [count]`: re-register live exits in place for fresh egress
  /64s without stopping WARP or restarting the gateway (the automated version of
  the manual off/on that recovered a burned lane).
## v1.11.21 - 2026-11-15

- Added `tools/council-eval`: a frozen gold set and runner that scores a
  single-model baseline against the council on correctness and latency.
  Measured: both saturate the current set (20/20 easy, 10/10 hard); the
  council costs 30-40x the latency on closed-form questions.
## v1.11.20 - 2026-11-14

- Seats end with `VERDICT:` and `CONFIDENCE:`; council tallies them and prints the modal verdict.
- The chairman is told the tally and must mark a disagreement `Chairman override:`; a differing verdict appends `## Chairman Dissent`.
- `summary.json` gains `tally_valid`, `tally_modal`, `tally_modal_count`, `tally[]`, `chairman_verdict`, `chairman_agrees_with_tally`.
- Chairman gets a 600 s client budget and one compact-prompt retry (2.5k per seat, 16k tokens) before falling back to a seat answer.
- A seat that spends the whole budget on reasoning gets one direct "answer now" retry before the budget doubles; a verdict line that also carries CONFIDENCE is split correctly.
- A seat that hits the free-tier limit gets one retry after 2 s; verdict agreement tolerates paraphrase instead of demanding identical strings.
## v1.11.19 - 2026-11-14

- Fixed a false-positive junk rejection: a long answer that quotes the tool-call token list is now kept; only short tool-call blobs are rejected.
## v1.11.18 - 2026-11-14

- Added `flint-40b-free` as a seventh council seat (correct code, no hidden reasoning).
## v1.11.17 - 2026-11-14

- Added 
emotron-3.5-super-vl-free as a sixth council seat.
## v1.11.16 - 2026-11-14

- Replaced the retired 
vidia/nemotron-3-ultra-550b-a55b:free seat with
  
emotron-3.5-lightning-free (the Nvidia route now returns model_not_found).
# Changelog

All notable changes to `oc-unlimited`. Versions follow semver and are tagged `vX.Y.Z`; check out any release with `git checkout vX.Y.Z` (fetch tags first with `git fetch --tags`).

## [v1.11.15] - 2026-11-14

### Fixed

- **Council seats that emit tool-call syntax no longer count as answers.** Every request now carries a system message stating the model has no tools and must answer in plain prose, and `Read-Call` marks a result failed when `finish_reason` is `tool_calls`, when the content matches DSML/`<tool_call>`/`<function_calls>`/`invoke name=` markers, or when a `stop` response has no content. Junk is excluded from the "answered" count and from synthesis, so a dead chairman falls back to the best real seat instead of a tool-call blob.

## [v1.11.14] - 2026-11-13

### Fixed

- **Ten defects in `tools/council.ps1` from a second `sift council` pass (10/10 citations verified).** A profile `maxTokens` now acts as a real cap instead of being ignored when smaller than `-MaxTokens`. Stage 2 honours `-MaxTokens`; stage 3 takes `max(-MaxTokens, 32768)`. Judge text is capped at the seat cap like seat answers. A missing `FINAL RANKING:` marker no longer turns the whole evaluation into a ranking. Error objects without `.message` no longer produce an empty error. `Save-Stage` keeps one file per attempt instead of overwriting retries. `Read-Call` disposes the curl process. Prompt truncation raises a cap below the marker size to 80 characters instead of producing a negative budget. The bearer key moved out of curl argv into a `-K` config file.

## [v1.11.13] - 2026-11-13

### Fixed

- **Four hardening issues in `tools/council.ps1`, found by `sift council`.** A profile `maxTokens` above `-MaxTokensCeiling` is now clamped on the first call instead of only on retries. A non-numeric profile `maxTokens` no longer throws a cast error. Prompt truncation reserves room for the omission marker, so the result stays under `-MaxPromptChars`. `-Rank` with more than 26 seats throws a named error instead of emitting labels the ranking regex cannot match.

## [v1.11.12] - 2026-11-13

### Fixed

- **Three failure paths in `tools/council.ps1`, found by `sift council`.** `-Task custom` without `-Prompt`/`-PromptFile` crashed on a null prompt at the `.Replace` call; it now throws a named error. curl ran with `-s` but not `-S`, so transport failures (timeout, DNS, refused) wrote nothing to stderr and the seat reported an empty error; it now surfaces curl's message. `Read-Call` kept curl's stderr as the result error even when the response parsed cleanly, so a harmless warning dropped a valid answer; the success branch now clears it.

## [v1.11.11] - 2026-11-13

### Changed

- **Council escalation ceiling raised to 65,536.** The gateway accepts `max_tokens: 65536` (verified: HTTP 200, `finish=stop`), so a truncated seat or chairman can now take two doublings from 16,384 instead of stopping at 32,768. Pass `-MaxTokensCeiling` when a provider caps lower.

## [v1.11.10] - 2026-11-13

### Fixed

- **Council seats died at the token ceiling.** A reasoning model can spend the whole `max_tokens` budget on hidden reasoning and return `finish=length` with zero content — observed on big-pickle, which burned all 16,384 tokens and answered nothing, silently costing the stage that seat. Each call is now retried at double the budget, up to `-MaxTokensCeiling` (default 32,768) and `-TokenEscalations` rounds (default 2); only the largest attempt per model is retried, the first usable answer stays as a fallback, and a `finish=stop` answer wins over a longer truncated one. Escalations are logged, and `summary.json` records `max_tokens_ceiling`, `token_escalations`, and the `max` each call actually used. Stage 1, the optional ranking stage, and the chairman share the same retry path.

## [v1.11.9] - 2026-11-13

### Fixed

- **The panel launched the legacy OpenCode binary, so the TUI's `/update` never worked.** The CLI now lives at `%USERPROFILE%\.opencode\bin\opencode.exe` — the local-install layout the official updater recognizes (verified: `opencode upgrade 2.3.0` reports `Using method: curl`). The panel resolves that path first and falls back to the old `%LOCALAPPDATA%\opencode\bin` copy, so an existing install keeps working.

## [v1.11.8] - 2026-11-13

### Fixed

- **The panel's health probe could freeze forever.** Windows PowerShell 5.1 on .NET Framework exposes `Environment.TickCount` but not `Environment.TickCount64`; the latter silently binds to `$null`, so every throttle comparison read `0 -lt 1000` and `Update-Health` returned before it ever started a probe. The snapshot stayed empty and the status line claimed "health probe is failing" while `/healthz` answered in about 100 ms. The panel now uses a `Stopwatch`-based monotonic clock, drops a probe stuck for more than 5 s, logs init failures (throttled to one line per 15 s), and falls back to a plain `Invoke-RestMethod` read when `System.Net.Http` is unavailable.

## [v1.11.7] - 2026-11-13

### Fixed

- **Rotation cut live streams.** The 15-minute rotation and the pressure rotation replaced an exit without checking whether the gateway was still streaming through it. Killing that `usque` process closed the SOCKS socket mid-response, the gateway forwarded a truncated SSE body, and the client surfaced it as `Invalid opencode-unlimited/openai-compatible-chat stream event encountered`. Rotation now treats any exit with an established connection as busy: it picks an idle exit instead, leaves the busy one for the next pass, and `Invoke-UsqueExitReplace -DeferIfBusy` refuses to spend a registration if the race is lost. A lane whose exits are all busy simply defers rotation rather than truncating a response.

## [v1.11.6] - 2026-11-13

### Fixed

- **Startup before the network is up.** On a cold boot the gateway is often alive while DHCP/DNS/WARP are not, so `/healthz` cannot answer; the panel called it down and re-fired a start every 60 s, each one answering "already running". The panel now probes the link (TCP to 1.1.1.1:443, cached 10 s) and shows `Gateway: WAITING` / "no internet connection - retrying automatically" without issuing a start or logging a false "still down". A live process behind a failing probe is also left alone for 900 s instead of being restarted, so a slow upstream handshake no longer looks like a crash; a genuinely wedged process still ages past that window and is restarted.

## [v1.11.5] - 2026-11-13

### Added

- **Our Free Model toggle.** The panel now starts and stops the local model service behind the `our-free-model` provider without launching OmniRoute. The lamp mirrors the live `/health` answer (off is the default and nothing auto-starts), the engine reuses OmniRoute's own `Start-Our-Free-Model.ps1` launcher so mutex and stale-lock handling stay in one place, and every action streams its log into the panel. `ofm-start`, `ofm-stop`, and `ofm-status` are available from the CLI too. Stop refuses to kill a port 18900 owner that is not the service's `node cli.mjs`, and disconnect asks for confirmation because anything pointed at that endpoint fails until it is started again.

## [v1.11.4] - 2026-11-12

### Fixed

- **Boot-time false "gateway down".** A cold boot leaves the gateway process alive for one to two minutes before `/healthz` answers. The panel probed with a 2 s budget, declared it down, fired a duplicate start, and sat on "health probe pending" while the process was already warming. It now detects that state (port open plus a live `opencode2api` pid younger than 300 s), shows `Gateway: STARTING` / "gateway process is up - waiting for /healthz", and neither logs "still down" nor starts a second instance. A pid older than the warm window still triggers the retry, and a failing probe on an old process now says "health probe is failing - see oc-unlimited-gui.log" instead of "pending" forever.

## [v1.11.3] - 2026-11-12

### Fixed

- **Usque row widths.** "Auto-Scale" and "Watchdog" wrap their toggle text and "WARP Diag" clipped at the right edge after the Blocks button landed. Rotation 76, Blocks 76, Auto-Scale 122, Watchdog 128, WARP Diag 150 — 8 px gaps, ending at x=900.

## [v1.11.2] - 2026-11-12

### Added

- **`Blocks` button in the panel.** The usque row second line gained a Blocks button that runs `usque-blocks` through the normal manager path, so the egress `/64` list and the ledger tail print into the panel log. "Rotation Dash" shrank to "Rotation" to make room.

## [v1.11.1] - 2026-11-12

### Fixed

- **Refresh and revive timestamps.** A `/64` change discovered by the maintenance probe refresh or by reviving a dead exit now stamps `replaced_at` and `source` on the exit, so the `usque-blocks` `changed` column and `usque-status` no longer lag behind the ledger.
- **Status "last change" is ledger-backed.** When older state carries no replace timestamp, the status line falls back to the newest ledger row instead of showing `-`.

## [v1.11.0] - 2026-11-12

### Added

- **`usque-blocks` view.** Lists every exit's port, egress `/64`, pid, provenance, and when that identity last changed, plus the distinct-block count and the ledger tail. `-Watch` redraws every 5 s so a drift is visible while it happens.
- **Block-change ledger.** `usque-block-changes.jsonl` records one line per real `/64` change (`time`, `port`, `old_subnet`, `new_subnet`, `source`, `reason`) from replacements, probe refreshes, and revivals. `usque-status` gained `blocks : N distinct /64; last change HH:mm:ss`.

### Notes

- The ledger is append-only and local: `Get-Content .\usque-block-changes.jsonl -Tail 20` or `-Wait` is the whole audit trail. A probe that reports the same `/64` writes nothing, so the file stays a change log rather than a heartbeat.

## [v1.10.0] - 2026-11-12

### Added

- **Standby identity pool.** Two configs are enrolled ahead of time under `usque-accounts\standby`, so a rotation swaps in a ready identity instead of paying an ~8 s registration inside the swap window. `Invoke-UsqueExitReplace` consumes the oldest standby file first and falls back to a live registration when the swap fails. `usque-standby [refill]` inspects or tops up the pool.
- **Pressure-driven rotation.** `usque-maintain` tails new bytes of `oc2api.log` and rotates one exit when a recent request hit `FreeUsageLimitError` / `status 429` on the anonymous lane. One rotation per 60 s, shared with the timed rotation, and the window is 120 s, so a single bad minute cannot cycle the fleet. `usque-status` shows the last pressure rotation and the standby count.
- **Per-exit provenance.** A replaced exit records `source` (`standby` or `register`) and its `subnet`, so state shows how each `/64` arrived.

### Changed

- `usque-maintain` refills the standby pool at most one identity per pass, after the swap, so enrollment rate limits never collide with a rotation.

### Notes

- The probe idea was revised after a control experiment: a brand-new `/64` still answers `429 FreeUsageLimitError` to an unofficial request, so a canary cannot separate "burned block" from "not the official shape". Pressure is inferred from real gateway failures instead. Design and evidence: `docs/usque-probe-lane-design.md`.

### Verified

- New Pester coverage for standby selection (ignores temp/empty files), the refill target and single-registration rule, pressure parsing (in-window hit, stale hit, unrelated status, empty log, truncation reset), and the standby-first replace path.

## [v1.9.3] - 2026-11-12

### Fixed

- **A fresh rebuild sweeps the old fleet.** `usque-pool -Fresh` stops every usque process from this install before registering new exits, so a stale lane cannot survive alongside the new one.
- **Prior exits are killed even when the state says disabled.** The previous-pass cleanup no longer depends on `enabled=true`. After a failed or hung stop, live exits were left running while a new pass started a second fleet on higher ports.
- **The success line reports the real transport mix.** `usque lane active: N exit(s) via l4 x7, http2 x1` instead of claiming the requested transport for every exit.
- **The gateway proxy list catches up with recovery.** When `usque-maintain` finds healthy exits that are missing from `config.json` (for example exits that failed their startup probe), it rewrites the proxy list and restarts the gateway. Ports are only added, never removed, so a transient probe miss cannot shrink the fleet.
- **A child that outlives its bound is judged by the lane.** When a supervisor child hits its 180s/300s timeout, the supervisor kills it and then checks `usque-pool.json` plus the live pids. A complete lane counts as success instead of being logged as a build failure.

### Changed

- `usque-maintain` logs the proxy-list refresh so a recovering lane is visible in `warp-failover.log`.

### Verified

- New Pester tests cover the fresh-rebuild sweep, the unconditional prior-exit kill, the mode-mix message, the additive proxy refresh, and the late-child acceptance path.

## [v1.9.2] - 2026-11-12

### Fixed

- **Listener ownership is verified.** A verified start confirms the pid it spawned owns the listening port. A leaked or foreign listener can no longer be adopted as the exit, which used to make a dead exit look healthy and pin traffic to a stale `/64`.
- **Stops are serialized and verified.** `usque-stop` waits up to 30s for the lane lock, then after killing the exits waits up to 10s and warns with any survivor ports. WARP and the gateway are restored only once the ports are free.
- **WARP is restarted only when it was running before the lane started.** Stopping the lane no longer brings WARP back on a host that deliberately had it off.
- **Probes no longer leak proxy environment.** `Test-UsqueExit` and the batch prober clear `ALL_PROXY` as well as `HTTP(S)_PROXY`/`NO_PROXY`, so a host-wide all-proxy cannot route the health check around the exit.

### Changed

- **Transport choice persists.** The lane records `preferred_mode`; `usque-pool`, `usque-auto`, and a rebuild after a reboot reuse it instead of dropping to the build default. `usque-pool <n> [l4|http2]` sets it explicitly, and `usque-status` prints `preferred` when the live fleet differs.
- **Fleet probes run in parallel.** `usque-maintain` refreshes every exit `/64` in one 8s batch, and rotation shares that pass with the replace collision check instead of probing the fleet twice.

### Verified

- New Pester tests cover mode resolution order, trace parsing, ownership refusal, preferred-mode persistence, and the stop lock.

## [v1.9.1] - 2026-11-12

### Added

- **Fallback accounting.** The lane now records `fallback_count` (lifetime exits that dropped from the requested transport to HTTP/2) in `usque-pool.json`, bumped when a verified start, replace, revive, or `usque-mode` switch lands on a different transport than requested.
- `usque-status` prints a transport line: `N exits (l4 X, http2 Y); fallbacks Z live, N total`. Live count is derived from exit state, so it is instant and does not parse logs.

### Changed

- The pool-start success line reports the actual transport instead of the stale `TCP/443 MASQUE` text.

### Verified

- New Pester tests cover the transport split, live-vs-lifetime fallback counts, and the counter's create/increment behavior.

## [v1.9.0] - 2026-11-12

### Changed

- **Exits default to the l4 transport.** Each exit now runs `l4-socks` (one HTTP/3 CONNECT stream per client connection) instead of `socks --http2`. It keeps no idle tunnel for Cloudflare to time out and measured ~3x faster cold start locally (1.7s vs 5.3s; steady state unchanged). The lane records the transport per exit and at the state level.
- **Automatic HTTP/2 fallback.** When an l4 exit listens but never carries WARP traffic (QUIC/UDP blocked), the same config is retried over `socks --http2 --always-reconnect` on the same port. Cold starts, revives, rotations, and replacements all use the verified start path, so one blocked transport cannot darken a port.
- **New `usque-mode <l4|http2>`.** Restarts every exit on one transport without rebuilding the lane or touching gateway proxies; per-exit fallback to the recorded transport keeps failures from leaving gaps.
- **Exits use Cloudflare DNS inside the tunnel** (`-d 1.1.1.1 -d 1.0.0.1`) instead of the l4 default Quad9 list.
- **Maintenance refreshes `state.ip` every pass.** `usque` can reconnect to a new `/64` without changing its pid; the recorded egress is now re-probed so quota accounting and collision checks stop drifting.
- `usque-status` shows the lane transport and a `[l4]`/`[http2]` tag per exit.

### Verified

- Pester suite green, including new argument/fallback assertions; isolated probes on a fresh registration kept one `/64` per session across l4 and http2.

## [v1.8.4] - 2026-11-11

### Changed

- **Timed rotation defaults to 15 minutes.** One exit is re-registered every 15 minutes instead of 30, doubling the rate at which burned `/64` blocks are replaced. The tradeoff is that healthy identities are spent sooner (8 exits now cycle in 2 hours, not 4). Existing lane state keeps its recorded `rotate_minutes`, so this release also rewrites the live state to 15. `usque-maintain <minutes>` still overrides per run and `0` disables.

### Verified

- Pester 308/308 plus the new default assertion; live lane rotates on the 15-minute interval from the next tick.

## [v1.8.3] - 2026-11-11

### Fixed

- **A restart adopts a live listener instead of colliding with it.** When the state pid was stale but an untracked `usque` still owned the loopback port, the restart spawned a second process on the same port and the newcomer died with "bind: Only one usage of each socket address". Maintenance now probes the port first: a working `usque` listener is adopted (pid and measured `/64` recorded), a dead `usque` listener is stopped and the port is allowed to free before the spawn, and a non-`usque` owner is logged and left alone.

### Verified

- Pester 308/308; live lane repairs the stale 41100 exit on the next tick without a duplicate bind.

## [v1.8.2] - 2026-11-11

### Fixed

- **A revived exit keeps its new pid.** The same-config restart path updated the exit in memory, then re-read the state file and discarded the pid, so every maintenance tick restarted the same port again. The new pid and measured `/64` are now written before any re-read.
- **Rotation still runs when the oldest exit was just revived.** The rotation target pool now excludes exits already handled in the same pass instead of silently cancelling the rotation.

### Verified

- Pester 308/308; live lane 6/6 healthy before the pass; the next 300s tick restarts the stale exit once, persists its new pid, and rotates the next-oldest identity.

## [v1.8.1] - 2026-11-11

### Fixed

- **Replacing an exit on state written before v1.8 no longer throws.** `Invoke-UsqueExitReplace` assigned `$e.replaced_at` directly, which fails on a `PSCustomObject` that has no such property ("The property 'replaced_at' cannot be found on this object"), aborting the whole maintenance pass with `usque maintenance failed`. The timestamp is now written with `Add-Member -Force`, and maintain stamps missing per-exit `created_at` values the same way.
- **A failed rotation backs off instead of retrying every 300s.** `last_rotate` advances after a rotation attempt even when no distinct `/64` was produced, so a stubborn block cannot spend four registrations per maintenance tick.

### Verified

- Pester 308/308; live lane 6/6 healthy, rotation window intact.

## [v1.8.0] - 2026-11-11

### Added

- **`usque-maintain [rotate-min] [-NoRotate]`** reconciles the live lane without rebuilding it. Dead exits are restarted on their existing config and loopback port first; only an exit that cannot be revived is replaced, and then at most once per pass. One lane lock covers the whole pass, and `Invoke-UsqueExitReplace` gained `-NoLock` so maintain does not deadlock on its own mutex.
- **Timed `/64` refresh.** The lane now records `rotate_minutes` (default 30) and `last_rotate`, plus `created_at`/`replaced_at` per exit. When the window elapses, maintenance replaces the oldest identity with a fresh one, which moves that exit off a burned egress block without touching the gateway or the rest of the fleet. `rotate_minutes = 0` or `-NoRotate` disables it. State written by older versions is baselined on the first pass instead of rotating immediately.
- **Supervisor maintenance.** `warp-failover.ps1` runs `usque-maintain` as a bounded child every 300s while the lane is active, so a crashed exit no longer hides behind `Test-UsqueLaneActive`'s "any live pid" check.
- **`tools\usque-capacity.ps1`** measures free-lane capacity across exits. Distinct `x-session-id` values per session, per-session stop at the first 429, CSV plus a per-session first-429 summary. It prints the plan and exits unless `-Run` is given, since the run spends quota.
- Default lane width is now 8 exits (`UsqueDefaultExits`), still capped at 12.

### Verified

- Pester 307/307 (11 new tests: rotation due/override, oldest-target selection, missing-timestamp ordering, default width, dispatch/usage, `-NoLock`, state metadata, supervisor wiring).
- The maintenance path is read-only when every exit is alive and the rotation window has not elapsed.

## [v1.7.2] - 2026-11-11

### Fixed

- **Failed gateway stop is no longer reported as success.** `Stop-Gateway` now returns `[bool]`: it signals every same-path `opencode2api` process, waits up to 10s for the kernel to reap them, and only then clears `oc2api.pid`. A refused kill (the usual `Access is denied` when a medium-integrity panel targets a gateway an elevated run spawned) prints the PID error plus the higher-integrity hint, rewrites `oc2api.pid` with the live PID, and returns `$false` instead of deleting the pid file and letting the next command believe the gateway is gone.
- `stop` exits `1` when the stop fails, and `restart` aborts with `1` if the old PID survives instead of spawning alongside it and calling `Start-Gateway`'s "already running" branch a success. The stale-process branch of `Start-Gateway` likewise refuses to spawn over a live gateway.
- The panel lists `stop` and `restart` in `Test-AdminCommand`, so an elevated panel runs them High and can actually kill a High gateway; a non-elevated panel now fails loudly with the elevation hint.

### Verified

- Isolated function tests with stubbed `Get-Process`/`Stop-Process`: denied kill returns `$false`, keeps the pid file naming the live PID, and clears nothing; a successful kill returns `$true` and removes the pid file.
- Pester 296/296 (5 new tests covering the bool contract, the spawn guard, the dispatch exit codes, and the panel admin list).

## [v1.7.1] - 2026-11-11

### Added

- **`usque-replace [port]`** re-registers one MASQUE exit in place on its existing loopback port until its egress `/64` differs from every sibling exit, then rewrites only that exit's state entry. The gateway proxy list is keyed by port, so a replace never restarts the gateway and never drops the rest of the fleet. With no port it finds the largest duplicate `/64` group and targets its highest port. Registration is retried (default 6 attempts); a failed registration leaves the old exit up instead of darkening the port, and if every attempt collides the last working exit is kept rather than leaving the lane short. The healthy fleet is passed as `-Keep` so the shared process sweep only touches the exit being replaced. Pure helpers `Get-UsqueSubnet64` and `Find-UsqueReplaceTarget` are unit-tested.

### Verified

- Live: rebuild landed 8 exits that collapsed to 7 distinct `/64`s (41106/41113 shared one); `usque-replace` split an exit onto a fresh `/64` with no gateway restart. Pester 291/291 (6 new tests).
- Egress is stable within a MASQUE session but re-rolls when usque reconnects ("Detected outbound activity … Reconnecting … Connected"); observed reconnects at 16:22/16:27/16:32 re-mapped several exits to different `/64`s. A distinct-`/64` split is therefore a point-in-time guarantee, not permanent; the pool still rotates across buckets over time.

## [v1.7.0] - 2026-11-11

### Added

- **`wgcf-scan-ports [account] [-Ports ...] [-Timeout n] [-Concurrency n] [-NoSave]`** finds which WARP UDP ports work from the current network, using one account's own userspace wireproxy tunnel (no system tunnel, no route change, live egress untouched). Each port is classified `data`, `handshake` (peer replied, no data - the data plane is blocked, not UDP), `no-handshake` (initiation sent, no reply) or `no-connect`. Ports that carry data are pinned in `wgcf-accounts/ports.json`; nothing is pinned when no port carries data, so a blocked network cannot poison the order.
- **Persisted probe-port preference.** `Read-WgcfPortPref` / `Save-WgcfPortPref` validate the file hard (integer 1-65535, deduped, capped) and ignore a corrupt one. `Get-WgcfProbePortOrder` puts proven ports first but always keeps every built-in default behind them, so a pin cannot strand the pool on a different network. `Wgcf-TestAccount`, `Invoke-WgcfParallelWave` and `wgcf-use` now choose endpoints through it.
- `wgcf-scan-ports` is a read-only userspace probe, so it is exempt from the usque-lane exit-3 guard like `wgcf-parallel -NoDelete` / `wgcf-rescan`.

### Changed

- Probe port order is now `2408, 988, 1701, 4500, 500`. Port `988` was the one port beyond the four classics that answered a raw WARP handshake on the restricted network where 2408/1701/4500/500 were silent; adding it makes a `NET` verdict name the right fault and gives a network that only opens 988 a chance to produce clean blocks.
- `wgcf-scan-ports` runs wireproxy with its log enabled and reads the stderr handshake lines, so "sent, no reply" is reported as `no-handshake` instead of a generic `no-connect`.

### Verified

- Isolated harness on the staged script: default order, proven-first ordering, corrupt/out-of-range file fallback, explicit-order passthrough, and all four port verdicts - 13/13 green.
- Live on the UDP-blocked connection (`account_214`, ports 988 and 2408, 5s each): both verdicts `no-handshake`, nothing pinned, probe order unchanged - the honest result for a network that drops the WARP endpoint.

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
