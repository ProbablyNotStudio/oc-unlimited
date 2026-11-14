# council-eval

A frozen gold set and runner that measures whether the council is worth its
latency: single-model baseline vs the full multi-model council, scored on
answer correctness and wall time.

## Run

```powershell
# both modes, whole set
.\tools\council-eval\run.ps1 -Mode both

# baseline only, hard items only
.\tools\council-eval\run.ps1 -Mode baseline -Ids '^h'

# a subset, JSON summary to stdout
.\tools\council-eval\run.ps1 -Mode council -Ids '^m0[1-5]$' -Json
```

Parameters: `-Mode baseline|council|both` (default `both`), `-Limit`,
`-Models` (council seats), `-BaselineModel` (default `big-pickle`),
`-OutDir`, `-MaxTokens` (default 1024), `-TimeoutSec`, `-Ids` (regex on id),
`-Json`.

Output: per-question rows plus a summary table
(`answered / correct / total / pct / quota_failures / p50_seconds`) and
`results.json` in the output directory. Council answers are read from each
question's `FINAL.md` (`## Council Response`).

## Gold set

`gold.json` holds `{id, category, prompt, expect}`. `expect` is a regex
applied to the normalized answer (code fences and backticks stripped,
lowercased, whitespace collapsed, trailing `.!?` trimmed), so a correct answer
wrapped in prose still passes. `m01-m20` are short closed-form items;
`h21-h30` add harder arithmetic, false-premise detection, and exact
instruction following.

## Results (2026-11-15, 3 seats + deepseek chairman, 1024 tokens)

| set | baseline | council | baseline p50 | council p50 |
|-----|----------|---------|--------------|-------------|
| m01-m20 | 20/20 | 20/20 | 1.7 s | 50.6 s |
| h21-h30 | 10/10 | 10/10 | 1.9 s | 26-170 s |

Both saturate. On closed-form questions the council buys no accuracy for
roughly 30-40x the latency, so it should stay a tool for open-ended review and
synthesis (where the sift runs did find real defects), not a default for Q&A.

The harness is still useful: it catches regressions (seat removals, prompt or
token changes) and gives a number once a set exists where the baseline is not
perfect. Adding items that a single model reliably misses is the next step
before claiming any council gain.

## Notes

- Baseline retries once on a free-tier 429 with a changed prompt (the gateway
  pins a session hash to one exit), so quota misses are reported as
  `quota_failures` instead of being scored as wrong answers.
- Council runs are isolated in per-question directories under `-OutDir`; a
  crashed parent can be harvested by reading each `c-<id>/FINAL.md`.
