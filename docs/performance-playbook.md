# Model performance playbook

What actually makes the models in this stack faster and better, what does not, and how to
prove a change. Measured numbers are from this machine; paper numbers are cited so they can
be checked.

Companion: `docs/model-performance.md` (earlier inference-time notes and the experiment
queue). This file supersedes the general advice there and keeps only what survived testing.

---

## 1. Split "performance" into four levers

| Lever | Question | Cost | Latency | Quality |
|---|---|---|---|---|
| Model choice | which model per task | high | high | high |
| Inference-time compute | reasoning effort, samples | medium | high | medium–high |
| Harness / context | what the model sees and how | low | medium | **highest per dollar** |
| Orchestration | council, subagents, pipelines | medium | high | medium |

Most of the gain available to us is in the third row. It is also the only row where a change
is cheap to reverse.

---

## 2. What we measured here

### Model ranking (tool-free, rubric-graded)

| Model | Review | Math | Long build | Notes |
|---|---|---|---|---|
| `big-pickle` | **11/11, 15 findings, 15 s** | pass | **finishes** (87 s, 8,895 chars at 32k) | best reviewer; only model that completes long builds |
| `deepseek-v4.1-flash-free` | 10/11, 62 s | pass | killed at 180 s | thorough, slow; best chairman at 8.3 s synth |
| `nemotron-3.5-super-vl-free` | good plan | pass | one-shot 226 lines | TOCTOU lock bug, per-award DataStore writes |
| `minimax-m3.1-flash-free` | invalid Luau (`const`, `GetSortedIndexService`) | pass | — | never use for Luau |
| `baidu/ernie-5.5-flash-preview:free` (Kilo) | 3/3, 11 s | 2/2, 21 s | — | best free non-WARP; chair contender |
| `nvidia/nemotron-3-ultra-550b-a55b:free` (Kilo) | 3/3, 20 s | 2/2, 40 s | — | replaces nemotron-super in the seats |
| `workbuddy/hy3`, `kimi-k2.8-preview`, `glm-5.2` | 3/3 | 2/2 | — | seat-grade, slower on math |
| `workbuddy/hy4-preview`, `-f`, `hy4free` | 0/3 | 0/2 | — | burns the whole budget on reasoning, returns nothing |
| `workbuddy/gemini-3.5-flash` | error | error | — | garbled provider response |
| `nvidia/nemotron-3.5-lightning-free` | error | error | — | duplicate catalog id, "model not found" |

### Effort and tokens

- WARP honours `reasoning_effort`: `none` = 0 reasoning tokens at 4.2 s; `medium` measured
  **fewer** reasoning tokens (128) than the default (1,227). Effort is not a monotonic
  latency dial; measure per task.
- WorkBuddy **ignores** effort: 1,000–1,600 reasoning tokens even at `none`; at
  `max_tokens` 2048 with default or `max` effort it spends the entire budget thinking and
  returns zero content.
- Math needs high effort and a large budget: WARP spent 3,056 reasoning tokens and 36 s;
  WorkBuddy still exhausted 4,096 tokens and answered nothing.
- `max_tokens` 8,192 is the practical floor for math and long synthesis on these models.

### Latency and cache

- Healthy lane: 2.6 s first token; a 429→429→200 retry chain: 9.4 s. Lane health is a
  latency feature, not just an availability feature.
- Gateway shaping adds ~5.8k prompt tokens per request (WARP prompt 5,909 vs WorkBuddy 172).
  That is paid once per cache miss, not per token.
- Prompt cache hit rate measured at 96.36% over 826 turns; compaction calls were 1.93% of
  prompt tokens at 94.7% cache.
- Context wall: 301,351 tokens accepted, ~400k rejected. Configured limit is 200k.

---

## 3. External evidence worth trusting

| Source | Finding | What it means for us |
|---|---|---|
| SWE-agent (2405.15793) | ACI design alone: 12.5% SWE-bench pass@1, 87.7% HumanEvalFix | tool/feedback interface beats model swapping |
| Agentless (2407.01489) | 3-phase localize→repair→validate: **32.0%**, $0.70, beats complex agents | prefer a fixed pipeline for well-scoped work |
| Large Language Monkeys (2407.21787) | coverage grows log-linearly with samples; SWE-bench Lite 15.9% (1) → **56%** (250); majority voting plateaus without a verifier | sample-and-verify, not sample-and-vote |
| FrugalGPT (2305.05176) | cascade + prompt adaptation matches GPT-4 at **98% lower cost** | route cheap first, escalate on failure |
| Mixture-of-Agents (2406.04692) | layered aggregation 65.1% vs GPT-4o 57.5% AlpacaEval 2.0 | council helps only with real diversity |
| Multi-Agent Debate (2311.17371) | debate does not reliably beat self-consistency; tuned multi-persona can | skip debate rounds |
| Self-correction (2310.01798) | intrinsic self-critique often **degrades** reasoning | verify with tests/tools, not vibes |
| Chain-of-Verification (2309.11495) | draft → verification questions → independent answers → final cuts hallucination | cheap check for factual/plan output |

---

## 4. Ranked moves for this stack

### P0 — do now, cheap, reversible

1. **Route by task, not by preference.**
   - code review → `big-pickle`
   - long build / multi-file edit → `big-pickle` (only model that finishes)
   - plan / architecture → `nvidia/nemotron-3-ultra-550b-a55b:free`
   - short synthesis / chair → `deepseek-v4.1-flash-free`
   - fast chat / classification → `glm-5.3-flash-free`
   Expected: fewer 180 s timeouts, better reviews. Measure: completion rate and wall time on
   the 12-task set.
2. **Effort per task, not globally.** `low` for chat and synthesis, `high` for math and
   tricky code, `none` only for formatting/classification. Do not use `medium` as a default
   — it measured the same as `high` on our probes.
3. **Protect the prompt cache.** Do not switch models or edit AGENTS.md mid-session; keep the
   system prefix frozen. At 96% cache, a busted prefix costs ~25× more input tokens for the
   rest of the session.
4. **Keep the lane healthy.** A 429 retry chain costs 3.6× the latency of a clean request.
   Pressure-driven rotation already exists; do not point the agent at a single exit.

### P1 — harness work, biggest quality-per-dollar

5. **Cap what goes in.** Tool output truncation is already on (1,000 lines / 32 KB). Add:
   read by range, grep before read, subagent summaries capped at ~1–2k tokens. Context is a
   budget, not a bucket.
6. **Order for the model.** Problem and constraints first, data second, the ask last for
   long contexts; keep one delimiter style. (Anthropic long-context guidance; Gemini 2026
   guidance agrees.)
7. **Best-of-N with a verifier** for high-stakes code: sample 3 at temperature ~0.6, run
   lint/tests, take the first that passes. The Monkeys result says coverage is the win; the
   verifier is what converts coverage into correctness.
8. **Verification loop, not self-critique.** Draft → generate 3–5 check questions → answer
   them against the artifact (tests, greps, docs) → final. Do not ask the model to "review
   its own answer" without new evidence.

### P2 — structural, only with a task set to prove it

9. **Agentless-style pipeline** for scoped tasks: localize (grep/read) → patch → validate
   (build/tests). Reserve the free-form agent loop for genuinely open work.
10. **Council only for uncertain, expensive decisions** — 4–6 seats, low effort, locked
    angles, chairman synthesis. Not for one-right-answer tasks, not for creation, not for
    summarization.
11. **Prompt optimization** (DSPy/APE) once a 12–15 task set exists: optimize the few-shot
    set and instruction wording against measured pass rate, not vibes.

---

## 5. Measurement protocol

- **Task set:** 12–15 paired tasks: 4 planted-bug reviews, 3 long builds, 3 planning tasks,
  2 reasoning traps, 2 summarization/brevity tasks.
- **Grade:** blinded rubric 1–5 (correctness, completeness, risk honesty) plus defect recall
  for reviews. No model names in the grading sheet.
- **Keep rule:** +0.5 mean rubric or +10 points recall, with no build regression, ≤4 calls
  per task, timeout rate <10%, latency <2.5×, paired-bootstrap CI above 0.
- **Record:** task id, model, effort, tokens, wall time, rubric, verifier result. Store as
  CSV next to the harness (`tools/bench-ofm.ps1` already does this shape).

## 6. Anti-patterns (measured here)

- Setting `reasoning_effort` on WorkBuddy models — ignored.
- Treating `medium` as a middle setting — it behaved like `high`.
- Sending 32k `max_tokens` to deepseek — it burns the budget thinking and truncates.
- Debate rounds between seats — no reliable gain over independent answers.
- More seats without different angles — correlation, not diversity.
- Self-critique with no new evidence — can make answers worse.
- Raising `max_tokens` without a content check — hy4 models returned 0 words at every budget.
- Rotating a channel IP for an account-keyed free tier — no extra quota, adds ban risk.

## 7. Next experiments (ordered)

1. Router prototype: task→model table enforced in the harness; measure completion and time
   on the 12-task set. (~2 h)
2. Best-of-3 + verifier on review tasks; measure defect recall vs single sample. (~2 h)
3. CoVe on planning tasks; measure factual errors per plan. (~1 h)
4. Agentless pipeline for one scoped repo task; compare against the current loop. (~3 h)
5. Cache-bust audit: count prefix changes per session from logs; target zero unforced. (~1 h)
6. Effort sweep on the real review task (none/low/high), 2 reps, same prompt. (~1 h)
