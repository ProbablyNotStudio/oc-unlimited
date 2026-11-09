# Free-usage auto-resume — deeper design

Status: proposed. Supersedes the "plugin signal" sketch. Written 2026-11-09.

## 1. Goal

When OpenCode's free-model lane dies with `Free usage limit reached` (HTTP 429),
the panel should:

1. detect the exact session and message that failed,
2. wait until a verified fresh wgcf block is on the wire,
3. resume that same session once, unattended, with a "continue" instruction,
4. repeat a bounded number of times until the work finishes or the pool cannot
   produce another clean block.

Nothing here restarts the live tunnel just to test, and nothing edits the
running TUI's DB. All DB access is `mode=ro`; all live changes go through the
existing manager/elevation path.

## 2. Evidence (verified against the live DB and binary)

### 2.1 The failure is a structured object, not free text

Assistant rows in `session_message` carry a top-level `error` object:

```json
{
  "type": "provider.free-limit",
  "message": "Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models.",
  "status": 429,
  "response": { "body": "{\"type\":\"error\",\"error\":{\"type\":\"FreeUsageLimitError\",...}}" },
  "retryAfterMs": 43948000
}
```

`retryAfterMs` is ~12.2 h, which is why the client never retries on its own.
A `/64` swap invalidates the upstream bucket, so we do not wait for that timer.

`type = 'provider.free-limit'` is an exact discriminator. Substring searches
for "free usage" are unsafe: they also match conversation text and tool output
(proven during investigation). Always use `json_extract`.

### 2.2 DB shape

- `session_message(id, session_id, type, seq, time_created, time_updated, data)`
  - `type` is one of `assistant|user|idle|synthetic|compaction|model-switched|agent-switched|system`.
  - `data` is JSON; assistant errors live at `$.error`.
- `session_v2` has `directory`, `title`, `parent_id`, `time_archived`,
  `idle_outcome` (`failed|interrupted|succeeded|NULL`), `resume_attempts`,
  `time_suspended`, `time_idle`, `time_busy`.
- SQLite JSON1 is available (verified `json_extract`).

### 2.3 Detection query (read-only)

```sql
SELECT sm.id, sm.session_id, sm.seq, sm.time_created,
       json_extract(sm.data,'$.error.type')    AS error_type,
       json_extract(sm.data,'$.error.status')  AS error_status,
       s.directory, s.title, s.parent_id, s.time_archived, s.idle_outcome,
       (SELECT COUNT(*) FROM session_message u
          WHERE u.session_id = sm.session_id AND u.type='user' AND u.seq > sm.seq) AS user_after,
       (SELECT COUNT(*) FROM session_message e
          WHERE e.session_id = sm.session_id AND e.type='assistant'
            AND json_extract(e.data,'$.error.type')='provider.free-limit') AS error_count
FROM session_message sm
JOIN session_v2 s ON s.id = sm.session_id
WHERE sm.type='assistant'
  AND json_extract(sm.data,'$.error.type')='provider.free-limit'
  AND sm.time_created >= :since_ms
ORDER BY sm.time_created DESC
LIMIT 50
```

After a free-limit error the DB always has a trailing `idle` row and no newer
`user` row (verified on real historical failures). `user_after = 0` therefore
means "the user has not retried by hand yet" and is a required guard.

## 3. Why not a V2 plugin event hook

- The only working local V2 plugin (`plugins/oc-quota`) proves exactly two
  things: `Plugin.define({ id, setup(ctx) })` and `ctx.tool.transform`.
- Binary strings show `event.subscribe`, `permission.hook`, `session.hook` in
  V2, but there is no local type contract; the installed
  `@opencode-ai/plugin`/`sdk` are 1.x and stale versus server 2.2.6.
- Building detection on an unverified `session.error` hook would be guessing,
  which this project forbids.
- The DB signal is structured, precise, already present, and readable
  read-only by the panel using machinery it already has (`Get-PythonExe`,
  temp-file python pattern). The 3 s status timer is a sufficient latency.

Decision: **detect in the panel from the DB.** Keep the plugin question open as
a future accelerator only after the V2 event API is documented and typed. A
plugin is not required to get the outcome the user asked for.

## 4. Requirements and invariants

- Never resume unless egress is verified fresh (`state.json` active, tunnel
  `Running`, warp-cli not `Connected`, gateway ready, gateway idle).
- Never touch the active/clean account or the pinned backups during rotation.
- Resume only the session that actually failed; never a child/subagent session
  (`parent_id IS NOT NULL`), never an archived session.
- One resume at a time, globally (single-flight), with a per-session attempt
  cap and cooldown.
- Do not resume if the user already sent a newer message (they took over).
- Do not resume if gateway `warp.enabled=true` (wgcf cannot move that lane).
- Bounded attempts (default 3) per error chain; back off between attempts.
- Stop on a turn that completes without a new free-limit error, or on an exact
  `TASK DONE` reply.
- All state transitions logged to the panel output and `oc-unlimited-gui.log`.
- No password/key material in logs.

## 5. Components

### 5.1 `Get-FreeUsageSignals` (panel, read-only)

New function near the session helpers. Runs the query from 2.3 via
`Get-PythonExe` + a temp `.py`, `mode=ro`, returns a list of pscustomobjects:

```
MessageId, SessionId, Seq, ErrorTsMs, ErrorStatus, ErrorType,
Directory, Title, ParentId, Archived, IdleOutcome, UserAfter, ErrorCount
```

Lookback window: `FreeUsageSignalMaxAgeSec` (default 1800 s). Stale signals are
ignored, not resumed.

### 5.2 Ledger `free-usage-resume.json` (root)

Small durable state, written atomically (temp + move), so a panel restart does
not lose attempt counts:

```json
{
  "version": 1,
  "sessions": {
    "ses_xxx": {
      "errorMessageId": "msg_xxx",
      "errorCountSeen": 1,
      "attempts": 0,
      "lastAttemptAt": 0,
      "lastOutcome": "",
      "resolved": false
    }
  }
}
```

Trim entries older than `FreeUsageLedgerMaxAgeSec` (default 24 h). The ledger is
advisory: the DB is the source of truth, the ledger only bounds retries.

### 5.3 `Test-CleanAgentEgress` (panel, pure-ish gate)

Returns `$true` only when all hold:

- gateway `/healthz` reachable and `ready:true`;
- `wgcf-accounts\state.json` has `active` and `method` in `wireguard|wg-quick`;
- service `WireGuardTunnel$wgcf-active` is `Running`;
- `warp-cli status` is not `Connected` (same liveness rule as `Wgcf-List`);
- active account's newest current-epoch `attempts.log` code is `200` **or**
  `state.json.updated` is newer than the triggering error (a rotation landed
  after the failure);
- `Get-WgcfMonitorIdle` is `$true` (no in-flight work);
- `Get-GatewayWarpEnabled` is `$false`.

Extract this as a testable function with injected dependencies so a harness can
simulate the world without flipping the real tunnel.

### 5.4 `Ensure-FreshBlock` (panel)

If the gate fails and a free-usage signal is pending:

- if `state.json.updated <= errorTs` (no rotation since the failure) and no
  rotation was attempted in the last `FreeUsageRotateGapSec` (default 30 s),
  run `wgcf-next <selected-model>` via `Run-Mgr` (the normal rotation command,
  which reaps dead accounts and lands on a clean block). Do not run `-Force`
  user-facing `wgcf-fresh` here; `wgcf-next` respects the pool policy.
- if a rotation is already in `Pending`, wait.
- if rotation fails to find a clean block, keep the signal pending and retry on
  a later tick, bounded by the signal max age.

This makes the feature work even when `wgcf Sched` is Off (default), because the
watcher asks for exactly one rotation when it needs one.

### 5.5 `session-resume` (oc2api.ps1 command)

New dispatch branch so the panel reuses the existing de-elevation and pending
machinery:

```
oc2api.ps1 session-resume <directory> <sessionID> <message...>
```

Behavior:

- validate `sessionID` matches `^ses_[A-Za-z0-9]+$` and the directory exists;
- ensure the gateway is up (`Start-Gateway`);
- run the real client in the session directory:

  ```
  opencode.exe run -s <sessionID> --auto --format json -- "<message>"
  ```

  (`--auto` auto-approves non-denied permissions, verified in `run --help`.
  Do **not** pass `--standalone`; that isolates the DB and would not resume the
  real session.)
- stream/forward stdout+stderr and exit with the client's exit code.

The panel calls it with `Run-Mgr @('session-resume', $dir, $sid, $prompt)`.

Resume prompt (single line, no questions):

```
Continue the task from where it stopped. Do not ask questions; make reasonable assumptions and proceed. If the task is already complete, reply with exactly: TASK DONE
```

### 5.6 `Maybe-FreeUsageResume` (panel, on the 3 s status timer)

Ordering: add after `Maybe-WgcfSched` in the `$statusTimer` tick.

```
if Pending or RcState or ResumeWgcfPending or BootRetryUntil: return
if FreeUsageBusy: return
if gateway warp.enabled: return (once per session, log)
signals = Get-FreeUsageSignals()
if none: return
ledger = Read-FreeUsageLedger()
pick the newest actionable signal:
  skip archived, parent_id, user_after>0, age>max, attempts>=cap, resolved
if none: return
if not Test-CleanAgentEgress:
   Ensure-FreshBlock(signal)
   return
if now - lastAttemptAt < cooldown: return
ledger.attempts++
ledger.lastAttemptAt = now
write ledger
Log "free-usage: resuming <sid> (attempt n/cap, block <active>)"
FreeUsageBusy = true
Run-Mgr @('session-resume', $dir, $sid, $prompt) 'free-usage resume'
```

`FreeUsageBusy` is cleared when the pending command completes (hook into
`Complete-Pending`/`Cancel-Pending`) and the next tick evaluates the outcome.

### 5.7 Outcome evaluation (next tick after resume)

Re-run `Get-FreeUsageSignals`. For the session just resumed:

- `error_count` increased  → the resume hit the same limit:
  - if `attempts >= cap`: mark `resolved=false`, `lastOutcome='exhausted'`, stop;
  - else wait for a *new* clean block (require `state.json.updated` newer than
    this attempt before retrying).
- `error_count` unchanged and a newer assistant message exists with no
  `provider.free-limit` error → success: `resolved=true`, drop from ledger.
- newest assistant text is exactly `TASK DONE` → success, `resolved=true`.
- a newer user message appeared → user took over: mark handled, stop.

## 6. State machine

```
        new free-limit error
                |
                v
        [PENDING signal]
                |
     clean egress? --no--> [ENSURE ROTATION] --wait-->
                |
               yes
                |
                v
        [RESUME attempt++] --busy--> run session-resume
                |
                v
      re-query error_count
          /            \
    unchanged         increased
     (done)              |
        |          attempts<cap ?
     resolve        yes -> wait for newer clean block -> RESUME
                    no  -> exhausted (stop)
```

## 7. Clean-block definition (exact)

"Clean" is not "the pool has accounts." It is: the account currently on the
wire carries live traffic for the real client. The gate in 5.3 is the minimum
that proves it without spending a request. When `Maybe-WgcfSched` or
`Maybe-WgcfAudit` already landed a fresh account after the error, the
`state.json.updated > errorTs` test is satisfied directly.

If a probe is ever required, it must reuse the existing isolated probe path
(`Test-SystemBlock`: throwaway `OPENCODE_DB` + `--standalone`), never the live
session DB.

## 8. Failure modes and guards

| Failure | Guard |
|---|---|
| Panel closed when error fires | DB retains the signal; watcher picks it up on next launch (within max age) |
| Two sessions fail at once | single-flight + one resume per tick, newest actionable |
| User retries by hand | `user_after > 0` skips |
| Subagent session fails | `parent_id IS NOT NULL` skips |
| Resume loops on same error | attempt cap + `error_count` comparison + newer-block requirement |
| Rotation cuts in-flight work | gate requires `active_requests==0`; rotation already idle-gated |
| `warp.enabled=true` | watcher refuses; logs once |
| Gateway down | gate false; no resume |
| `opencode run` hangs | relies on client/server timeouts; `Run-Mgr` cancel can stop it; add a hard wall-clock cap in `session-resume` if needed |
| DB locked by TUI | `mode=ro` + `timeout`; read failures return empty and retry next tick |
| Permission prompt | `--auto` auto-approves non-denied; prompt also forbids questions; deny-list stays in config |

## 9. Configuration constants (panel)

```
$script:FreeUsageResumeOn        = $true
$script:FreeUsageSignalMaxAgeSec = 1800
$script:FreeUsageAttemptCap      = 3
$script:FreeUsageCooldownSec     = 60
$script:FreeUsageRotateGapSec    = 30
$script:FreeUsageLedgerMaxAgeSec = 86400
$script:FreeUsageResumePrompt    = 'Continue the task from where it stopped. Do not ask questions; make reasonable assumptions and proceed. If the task is already complete, reply with exactly: TASK DONE'
```

Expose a panel toggle (`free-usage resume: On/Off`) persisted in
`gui-state.json`, defaulting On.

## 10. Test plan (real, no hopeful code)

### 10.1 Detection harness (Python + extracted function)

- Build a temp SQLite DB with the real `session_message`/`session_v2` shape.
- Insert: a free-limit error with no user after; one with a later user message;
  a child session error; an archived session error; a non-free-limit error.
- Assert `Get-FreeUsageSignals` returns only the actionable row and the right
  fields (`error_count`, `user_after`, `directory`).
- Run 3 cycles with shuffled insert order.

### 10.2 Gate harness (extracted `Test-CleanAgentEgress`)

- Stub service/warp-cli/probe/health/monitor via injected closures.
- Assert every single failure (tunnel stopped, warp-cli Connected, health not
  ready, monitor busy, warp enabled, no active) makes the gate false; only the
  all-green world makes it true.

### 10.3 Resume command harness

- `session-resume` rejects a bad session id and a missing directory.
- With a fake `opencode.exe` on PATH that records argv, assert it receives
  `run -s <id> --auto --format json` and the prompt, and no `--standalone`.

### 10.4 Ledger harness

- Attempt increment, cap enforcement, cooldown, atomic write, 24 h trim,
  restart persistence.

### 10.5 Panel integration (STA WinForms, 3 cycles)

- Point `$script:SessionDb`/ledger at a temp DB; stub `Run-Mgr` to capture args.
- Tick the watcher: assert no resume while gate false; assert exactly one
  `session-resume` per clean window; assert cap stops it; assert `TASK DONE` and
  no-error outcomes resolve; assert `user_after` skips.

### 10.6 Real scratch-session resume (last)

- Create a throwaway session, inject a synthetic free-limit error row, make the
  gate true against the live (already clean) tunnel, and let the panel resume it
  with `--auto`. Verify a new assistant turn lands in that session and the
  error_count outcome logic resolves. Do not restart the live gateway/tunnel.
- If a real free-limit can be provoked safely, prefer the actual error path.

### 10.7 Regression

- Pester 47/47, doctor exit 0, safe-patch GATE PASS, encodings preserved
  (`oc2api.ps1` BOM+LF, `oc-unlimited-gui.ps1` no-BOM+LF).

## 11. Rollout

1. Stage `oc2api.ps1` (new `session-resume` branch) and
   `oc-unlimited-gui.ps1` (watcher, ledger, gate, toggle).
2. Run the extraction/STA harnesses to green.
3. `tools\safe-patch.ps1 -Mode apply -Stage stage -Files @('oc2api.ps1','oc-unlimited-gui.ps1')`.
4. Relaunch the panel to load GUI changes (manager changes are live per call).
5. Append durable facts + shas to `MEMORY.md`.

## 12. Decision

Proceed with the **panel DB watcher + `session-resume` + ledger**, no V2 plugin
event hook. The plugin detection path is deferred until the V2 event API is
documented and typed; it is not required to deliver unattended resume, and
guessing violates the project's "no hopeful code" rule.
