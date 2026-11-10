# Analysis: free-usage self-heal retriggering + DPX dead-prefix loop

Date: 2026-11-11
Scope: read-only investigation of the 01:28-01:40 panel log. No live tunnel/route change was made.

## 1. Free-usage: is the repeated trigger a problem?

Short answer: the feature is working as intended; the repeated **log line** is a bug, not a functional fault.

### What is intended

`Maybe-FreeUsageResume` (`oc-unlimited-gui.ps1:3830`) scans the read-only session DB every
`FreeUsageScanSec` = 10 s (`:341`) for block-burned errors (`provider.free-limit` /
`provider.quota` 402/429, and `provider.internal` 502/504 with the quota messages). For each
error row it checks whether the session already produced a later assistant turn with no error.
If so, the block was healed by the client's own retry; it records an "observation" and logs
`self-healed ... no resume needed` instead of resuming the session.

That decision was correct here. For `ses_e4e048df8ffecno9E8r8upKof3`, the newest in-window
quota row is `msg_1c6702f40001fxZQLK6yDy1wGi` (2026-11-11 01:10:03, `provider.quota` 429) with
`assistantAfter=78` and `lastAssistantErrorType=null`: the client retried after a rotation and
succeeded. No resume was needed.

The repeated 429s themselves are normal free-lane quota exhaustion; the client retries and the
gateway rotates the egress `/64`. Expected behavior.

### Root cause of the repeat

In `Maybe-FreeUsageResume` the observation is added to the in-memory ledger at `:3855`
(`Add-FreeUsageObservation`), but the ledger is only persisted at `:3977`
(`Save-FreeUsageLedger`). The block-burned branch returns early at `:3929` (when the current
egress has not yet moved past the error), skipping that save. The next 10 s scan re-reads the
ledger from disk, does not find the observation, adds it again, and logs again. It stops only
when a later scan takes the fall-through path and reaches `Save-FreeUsageLedger`.

Evidence:
- GUI log shows the identical line every ~10-12 s from 01:28:06 to 01:33:09.
- `free-usage-resume.json` (the ledger) now does contain `msg_1c6702f40001fxZQLK6yDy1wGi`
  under `observed`, i.e. it was persisted eventually, after the rotation landed a clean block
  at 01:33:09 and the function stopped returning early.

### Impact

- No repeated rotation and no repeated resume: the healed branch returns before any action.
- Cost is log noise and delayed evidence persistence, plus a 10 s ledger re-read during the
  window. Harmless, but it hides real incidents in the log.

### Fix

Persist the observation before the early return. Simplest correct change: call
`Save-FreeUsageLedger $ledger` immediately after the observation loop (after `:3859`), or add it
just before `return` at `:3929`. Saving twice later is harmless (atomic write, same content).

## 2. DPX: what it is and what went wrong

### Definition

`DPX` = **dead prefiX**. It is a 429 blamed on the public egress `/64`, not on the key.

Detection (`oc2api.ps1`):
- `Get-WgcfDeadPrefixSet` (`:2200`) parses `wgcf-accounts\attempts.log` over
  `DeadPrefixWindowSec` = 21600 s (6 h).
- A `/64` is blacklisted when `DeadPrefixMinAccounts` = 8 (`:1272`) **distinct accounts** got
  429/DPX on it and **no** 200 landed on it in the window.
- `Test-WgcfDeadPrefix` (`:2233`) answers from a 30 s per-process cache.

Behaviour:
- `Wgcf-TestAccount` (`:2984-3003`) re-rolls the same key onto a fresh block while
  `DeadPrefixRerolls` = 2 remain; on exhaustion it returns `DPX`, never a 429 strike.
- `Invoke-WgcfParallelAction` (`:3882-3885`) downgrades a 429 on a blacklisted `/64` to DPX:
  no burn, no reap, streak untouched.
- `Get-Wgcf429Streak` / `Get-WgcfNetStreak` treat DPX as transparent (ignored, neither strike
  nor reset) (`:2298`, `:2323`).

### The loop observed in the log

After the 5-account sweep classified 4 clean + `account_218` DPX:

```
parallel check: 5 account(s)  -> 4 clean, account_218 DPX
parallel check: 1 account(s)  -> account_218 DPX   (x12, ~4-5 s each)
```

`account_218` remains a candidate because the parallel-check filter (`:4088-4102`) excludes
only pinned, clean, burned and quarantined accounts. DPX is deliberately not on that list, and
DPX does not burn or quarantine. The inventory loop (`:4864-4897`) `continue`s after a non-dead
probe round, so it re-tests the same leftover account every round until
`maxProbes = max(4, InventoryRounds*2) = 12` (`:4862`).

The inspection also shows why it can never recover: the wgcf profile carries a **fixed** IPv6
`/64`. `account_218` (re-registered at 01:34:24 after the manual delete) drew
`2a09:bac1:5aa0:8::/64` again. That prefix has 10 distinct accounts with 429/DPX in the last
6 h and zero 200s, so every probe is DPX by definition.

Evidence: `attempts.log` has 12 DPX rows for `account_218` at ~4-5 s intervals
(01:34:52-01:35:38), all on `2a09:bac1:5aa0:8::/64`.

### Why this is a real defect for wgcf

The DPX policy assumes WARP hands out a block per session, so the key is worth keeping for the
next draw. With wgcf, each profile owns a fixed `/64`; a DPX account is therefore permanently
tied to a dead block. Keeping it is fine, but re-probing it 12 times per sweep is pure waste,
and registration can hand the dead block back out.

### Impact

- Up to 12 wireproxy probes (4-5 s each) per DPX account per sweep, delaying real refills.
- `attempts.log` churn and a misleading "tested=16" in the inventory summary.
- The account never becomes clean, so it survives every reap and repeats forever until the
  dead-prefix window expires (6 h) or it is manually deleted.

### Fix options (ranked)

1. Candidate filter (low risk, smallest): in `Invoke-WgcfParallelCheck`, skip an account whose
   latest attempt is `DPX` within `DeadPrefixWindowSec`, or whose profile prefix is in
   `Get-WgcfDeadPrefixSet`. This stops the loop without touching streak/reap policy.
2. Per-run dedupe (defence in depth): remember accounts already classified in the current
   inventory run and never re-probe them in the same sweep.
3. Registration guard: after register/generate, if the new profile's `/64` is blacklisted,
   regenerate/re-register (bounded attempts) so refill does not hand back dead blocks.
4. Optional policy change (wgcf only): recycle a key after N DPX verdicts, because its `/64` is
   fixed. This changes the "DPX keeps the key" rule, so it needs its own decision and test.

## 3. Minor findings

- `egress-recovery: armed (, bad ..., ...)` (`oc-unlimited-gui.ps1:3594`): empty account field
  in the format string; cosmetic.
- Manual "delete non-clean" removed 18 accounts at 01:33:42, including the 12 just registered
  and the 193-198 batch, which is why refill debt climbed again (84 -> 72 -> 67). Expected
  churn, not a bug.

## 4. Test strategy if patched

- Isolated AST harness for the candidate filter: seed a fake attempts.log with a blacklisted
  `/64`, 8+ distinct accounts, and one DPX account; assert it is not returned as a candidate
  while a clean account is.
- Harness for the ledger save: call the extracted function twice with a healed 429 and a
  simulated block-burned path that returns early; assert the observation is persisted after the
  first call and no second log row is produced.
- `tools\safe-patch.ps1 -Mode apply` (Pester + health), no live rotation, gateway PID unchanged.
- Commit and tag a patch release (e.g. `v1.0.1`) per the project release policy.
