# Usque lane: probe-driven rotation + standby registration pool

Status: design locked, implementation in progress. Date 2026-11-12.

## 1. What the experiments proved

### Control experiment (decisive)

Registered a brand-new usque device (new Cloudflare account, new egress block
`2a09:bac1:5a80:8::245:ff`, `warp=on`, colo HKG) and immediately sent a minimal
completion request through its SOCKS port:

```
POST https://opencode.ai/inference/v1/chat/completions
{"model":"deepseek-v4.1-flash-free","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"stream":false}
-> HTTP 429 FreeUsageLimitError
```

A fresh `/64` cannot be out of quota, so the 429 is **not** a per-`/64` quota
signal for this request. The free tier refuses traffic that is not the official
OpenCode client shape. A minimal canary therefore cannot distinguish "burned
block" from "not allowed to ask".

All eight live exits answered the same 429 with both a minimal body and a body
carrying the official system-prompt marker, while the gateway kept serving
`200` with `"legs":"anon:200:5023ms@***"`.

### Corollaries

- The gateway masks proxy identity in `oc2api.log` (`@***`), and `/healthz`
  reports only counts. There is no per-exit attribution available from the
  gateway without its admin login.
- `usque register` costs ~8 s and produces a working config; `--http2` is the
  only viable transport here (QUIC/UDP 443 is blocked on this network).
- The 30-minute, per-`/64` quota documented in the gateway README still exists,
  but it is invisible from the client side. We must infer pressure from
  client-visible failures, not from canaries.

## 2. Revised idea 1: pressure-driven rotation

Replace "probe each exit, rotate the burned one" with "watch the request path,
rotate one exit when the fleet starts failing".

Signal sources, in order of reliability:

| Signal | Source | Meaning |
|---|---|---|
| `status:429` + `FreeUsageLimitError` on a chat request | `oc2api.log` `request_routed` line | every exit the gateway tried refused |
| `"outcome":"error"` with tier `anonymous` | same line | anonymous lane failed |
| sustained `attempts >= 3` | same line | the fleet needed many retries |

A small tailer reads only new bytes of `oc2api.log` (offset persisted in
`usque-pool.json`), matches the last N seconds, and asks for one rotation.
Cooldowns:

- minimum 60 s between pressure rotations (avoid a stampede on one bad minute),
- no more than one rotation per supervisor tick,
- a pressure rotation counts as the scheduled rotation for that interval.

The per-exit ledger stays, but it records facts, not guesses:

```
exits[i] = { port, pid, ip, network64, mode, created_at, replaced_at,
             source: "live" | "standby", rotations }
```

`network64` is derived from the observed egress IP, so the status view can show
which blocks are currently in use and how long each has carried traffic. No
claim is made about remaining quota.

## 3. Revised idea 2: standby registration pool

Keep two pre-registered configs on disk. Rotation consumes one instead of
paying the 8 s registration inside the swap window.

```
usque-accounts/
  exit-<stamp>-<n>.json      live configs (never touched by the pool)
  standby/
    standby-<stamp>-<n>.json pre-registered, not running
```

Rules:

- A standby config is valid when it has an `enrollment`/private key and came
  from a successful `usque register`; age is informational, not a hard expiry.
- `Invoke-UsqueExitReplace` prefers a standby config: move it out of
  `standby/`, rename to the exit config path for the target port, start it.
  On any start failure, fall back to a fresh registration, and keep the failed
  standby file for inspection instead of deleting it.
- After a successful rotation, refill the pool to target size, at most one
  registration per maintain pass, so registration rate limits never collide
  with traffic.
- Refill runs under the lane lock and writes the file atomically
  (`tmp` + move) so a killed process never leaves a half-written config.
- `usque stop` leaves the standby pool untouched; `usque-pool -Fresh` may
  refill it but must not consume it.

## 4. Flows

Scheduled rotation (existing): supervisor tick -> maintain -> one replace ->
consume standby -> refill if below target.

Pressure rotation (new): maintain -> read new log bytes -> if a 429/error hit
within 60 s and no rotation in 60 s -> one replace -> consume standby -> refill.

Startup: if the standby pool is below target and the lane is active, refill one
config per pass; never block lane start on registration.

## 5. Failure modes

| Failure | Mitigation |
|---|---|
| Registration rate limited by Cloudflare | one refill per pass, log the Retry-After style delay, keep serving with fewer standby |
| Standby config stale/rejected | start failure falls back to a live registration; failed file archived |
| Log format drifts | tailer matches only `"status":429` and `FreeResponseLimitError`/`FreeUsageLimitError` substrings; a parse miss is a no-op, never a rotation |
| Log rotation truncates the file | offset > length resets to 0; bounded read of the last 256 KiB |
| Two rotations in one minute | lock + `last_rotate` guard + per-tick cap |
| Gateway restarted mid-swap | proxies rewritten after the swap, verify `Test-UsqueLaneActive` before declaring success |
| Kill during standby write | tmp + atomic move; startup ignores `*.tmp` |

## 6. Test plan

Unit (Pester 3.4, stage):

- `Get-UsqueStandbyConfig` picks the oldest valid file and ignores `*.tmp`,
  empty files, and files without a key.
- `Invoke-UsqueStandbyRefill` respects the target, registers at most once,
  and never deletes an existing standby on failure (mock the register call).
- `Test-UsqueUpstreamPressure` parses fixture lines: a 429 within window ->
  true; a 429 older than the window -> false; a 500 -> false; an empty or
  rotated file -> false; offset advances and resets on truncation.
- Rotation flow: with a fake standby file and mocked start, the replace
  consumes the standby and reports `source: standby`.

Integration (dry-run harness, no live traffic):

- Seed two standby files and a fake log with one 429; run maintain with
  `-NoRotate` off; assert one rotation and a refill attempt.

Live (last step, reversible):

- One scheduled rotation consumes the standby, gateway stays 8/8, the new
  exit has a distinct `/64`, and the standby pool refills to target within
  two ticks.

## 7. Defaults and flags

- `UsqueStandbyTarget = 2`
- `UsquePressureRotateSeconds = 60`
- `UsquePressureWindowSeconds = 120`
- `usque-status` prints standby count and last pressure rotation.
- Any of these can be overridden via `usque-pool.json` for field debugging.

## 8. Deferred

- A real canary that replays the exact official shape (system prompt, tool
  set, headers). Needs capture of a gateway egress request; high effort,
  fragile against upstream changes. Revisit only if pressure-driven rotation
  proves too blunt.
- Multiplexing several exits behind one listener (idea 3): still rejected,
  one burned block would stall every stream through it.
