# Improving model performance on the free lane

Scope: the 12 free models reachable through `http://127.0.0.1:8080` (opencode zen free tier via
the usque lane). Weights and decoding live upstream, so every lever here is either **request
shaping**, **inference-time compute** (sampling more), or **harness design** (how the agent uses
the model). Nothing here requires a premium key.

The order matters: cheap deterministic wins first, then extra compute where it pays, then
harness/ACI work, then serving-stack tricks that only apply if you ever self-host.

## 0. Measure before you tune

`tools\reasoning-study.ps1` and the bench harnesses in `%TEMP%\opencode\` (bench-models.ps1,
bench-low.ps1, bench-build32.ps1) already do multi-model, multi-task runs. Keep using them:
change one variable, re-run 2 reps, compare latency, `finish_reason`, content chars, reasoning
chars, and a rubric score.

Metric that matters most for agents: **usable output per wall-second**, not raw tokens/s.
A 70 s answer that gets truncated to fragments is worth zero.

Measured baseline on this machine (2026-11-12):

| Model | Review (low) | Reasoning (low) | Build 16k | Build 32k |
|---|---|---|---|---|
| big-pickle | 28.4–29.4 s, 7.5–8.1k ch | 25–54 s, correct | truncated (2.9k/1.5k ch) | 87 s, complete, 8.9k ch |
| deepseek-v4.1-flash | 28.7–46.3 s, 7.3–7.5k ch | 7–20 s, correct | truncated (6.5k/0 ch) | 180 s gateway timeout |

## 1. Free, deterministic wins

### 1.1 Keep the prompt prefix byte-stable (cache hits)

DeepSeek's disk cache and the frontier providers' prefix caches only hit on an **exact prefix
match**; in DeepSeek's model a request serves two cache units, one ending at the user input and
one at the model output, and a later request must *fully* match a persisted unit. Practical rules:

- System prompt first, unchanged across turns. Editing AGENTS.md mid-session invalidates everything after it.
- Append-only conversation. Never rewrite earlier turns, never reorder tools.
- Don't switch models mid-session; each model has its own cache.
- Put volatile content (timestamps, file listings, `git status`) at the *end*.

Your own gateway logs already show ~96% cache hits on the normal path; the 2.6 s vs 9.4 s
difference between `anon:200` and `anon:429,429,200` is largely prefill + retry cost. A 27k-token
prefill is not free — keeping it cache-warm is the single cheapest latency win.

### 1.2 Budget the completion cap, not the effort label

`reasoning_effort=low` is not small on long prompts. Measured: both big-pickle and deepseek still
spent ~60–68k reasoning chars (≈15–17k tokens) on a 600-word build prompt. With `max_tokens=16384`
the reasoning ate the whole budget and content came back empty or cut mid-file.

Rules:

- Long codegen: `max_tokens` **32768**, effort low/medium. big-pickle finished in 87 s; deepseek
  could not finish before the gateway's `retry.timeout_seconds=180`.
- Short Q&A / classification / single-file edits: 2048–4096 is plenty and avoids paying for
  thinking the task does not need.
- Treat `finish_reason=length` as a config bug, not a model failure. Re-run with a bigger cap
  once before judging quality.

### 1.3 Route by task, not by preference

Cost is zero here, so routing buys **latency and completion**, not money.

- big-pickle: default for code generation and review. Only model that finished a 9k-char module at 32k.
- deepseek-v4.1-flash: fastest on short reasoning (7–20 s) and equally accurate; do not give it
  long generations (burns 16k reasoning tokens, then hits the 180 s wall).
- nemotron-3.5-super-vl: long one-shot generation, typed output, but weak on atomicity (it wrote
  a GetAsync→SetAsync lock) — verify its locking/concurrency claims.
- minimax-m3.1-flash: produced invalid Luau and no review output. Exclude for Luau work.
- glm-5.3-flash / longcat / mimo / inkling / iceman / flint / beam: unmeasured; same harness, one hour.

RouteLLM (lm-sys) formalizes this: a matrix-factorization router kept 95% of GPT-4 quality while
cutting cost up to 85% on MT-Bench. Here the analogue is "route to the fast model when the turn is
easy", and it is worth wiring only after per-model timings exist for your real prompts.

### 1.4 Sampling: temperature for code, min-p for prose

Code and tool calls: `temperature 0.1–0.3`, `top_p 0.95`. Determinism beats creativity.

Creative/analysis: **min-p** (arXiv 2407.01082) keeps coherence at higher temperature better than
top-p at equal entropy — the repo (menhguin/minp_paper) ships GPQA/GSM8K logs and notes min-p is
already in Transformers/vLLM (`min_p=0.1`). If the gateway forwards it, `temperature 0.8, min_p 0.05`
is a better default than `top_p 0.9` for writing tasks. Not useful for code.

### 1.5 Constrain the shape of the answer

Free-form parsing is a retry generator. For any structured output (JSON, patch headers, commit
messages), either:

- ask for a fenced block with a fixed schema and validate with the existing parser, or
- use constrained decoding client-side (outlines, guidance, instructor) when you control the
  request format. Outlines/guidance guarantee valid JSON/Lua by masking logits; on a remote API
  the practical version is "schema + local validation + one repair pass", which is still much
  cheaper than a blind retry loop.

### 1.6 Context hygiene

Every token of tool output is paid for on every subsequent turn *and* dilutes attention.

- Truncate command output at the source (`| Select-Object -First 80`, `rg -m 20`).
- Read ranges, not whole 400 KB scripts.
- Fold context before the emergency threshold. Fold early, keep the summary dense; a late
  compaction mid-task costs a full prefill and loses cache warmth.
- Never paste the same file twice; reference the path and line numbers.

LLMLingua (microsoft) is the formal version: a small model drops non-essential tokens, claiming up
to 20× compression with minimal loss; LLMLingua-2 is 3–6× faster and task-agnostic. Worth applying
to *tool output* (logs, search results), never to code you are about to edit.

## 2. Inference-time compute: pay tokens, get quality

### 2.1 Self-consistency (cheap, real gains on reasoning)

Sample n=3–5 at temperature 0.7 and majority-vote the final answer. Gains are largest on math,
logic, and capacity/estimation questions — exactly the class where free models drift. At 7–20 s per
deepseek sample this costs under a minute and needs no verifier. Do not use it for code diffs
(votes do not compose).

### 2.2 Best-of-n with an execution verifier (best ROI for code)

Code has a free, objective verifier: the test suite, the linter, the parser, the build. Generate
2–3 candidates, run the check, keep the first that passes, and only then let the agent see it.
This turns "does the model write good code" into "can the model write code that passes", which is
the only question that matters. It also catches the failure mode we measured — models that emit a
plausible fragment and stop.

Minimum viable loop:

1. ask for the file (temp 0.2, cap sized to the file);
2. write candidate to a temp path;
3. parse/lint/test it;
4. on failure, feed back only the failing lines and regenerate once;
5. on second failure, fall back to a different model.

### 2.3 Reflexion / Self-Refine: one round, not five

Critique-then-revise reliably fixes shallow defects (missing pcall, unvalidated input, wrong
player) and saturates after one or two rounds. Prompt: "list the three most likely runtime
failures in this code, then rewrite only those parts." Diminishing returns and drift appear by
round three.

### 2.4 Mixture-of-Agents (MoA)

togethercomputer/MoA reports 65.1% on AlpacaEval 2.0 vs 57.5% for GPT-4o, using open models only,
by having several models answer and an aggregator synthesize a final response. It is the strongest
published "free models beat a bigger model" result. Cost is 4–5× calls and latency.

Apply it only to high-value, low-frequency work: architecture decisions, security reviews,
post-mortems. Not to every turn — the lane's quota is per egress /64, and MoA multiplies requests.

### 2.5 Prompt/program optimization (DSPy, GEPA)

DSPy compiles prompts and demonstrations against a metric instead of hand-tuning them. GEPA
(DSPy's Jul-2025 reflective prompt evolution) reports beating reinforcement learning for prompt
optimization with far fewer rollouts. Practical use here: take one recurring task (code review,
commit messages, test generation), build a 20–50 example eval set, and let DSPy search the
instruction/demo space. One afternoon of compute can beat weeks of prompt tweaking, and the
result is reproducible.

## 3. Harness design (the biggest lever for agents)

SWE-agent's central finding (NeurIPS 2024) is that the **agent-computer interface** — how tool
output is presented, how errors are surfaced, what guardrails exist — moves benchmark scores more
than swapping the model. mini-SWE-agent reaches 65% on SWE-bench verified in ~100 lines of Python,
which is a strong argument that orchestration frameworks are mostly overhead; the interface and
the feedback loop are the product.

Concrete rules that transfer to OpenCode:

- **Short, structured tool output.** 80-line caps, line numbers, no ANSI noise, no full-file dumps.
- **Fail loud, fail early.** A syntax check after every write beats a 30-turn debug spiral.
- **One action per turn where possible.** Multi-action turns hide which step broke.
- **Deterministic scaffolding for repetitive work.** A script that does the 20 mechanical steps
  frees the model for the 2 judgment calls.
- **Verify, then claim.** Run the test; paste the result. This is also the cheapest hallucination
  filter available.

## 4. Serving-stack levers (not available through the free API)

These need control of weights or the inference server. Listed so you know what you are *not*
missing and what a local build would buy:

- **Speculative decoding** — EAGLE-3 (SafeAILab/EAGLE) reports 5.6× over vanilla decoding on a 13B
  model, 4× for EAGLE-2, with provable distribution preservation; draft heads train in 1–2 days on
  8×3090 and are merged into vLLM, SGLang, TensorRT-LLM. This is the largest single latency win
  available if you self-host.
- **Prefix/radix caching** — SGLang's RadixAttention reuses KV across requests sharing a prefix;
  the same idea as provider-side cache hits, but under your control.
- **Paged attention / continuous batching** — vLLM; throughput, not single-request latency.
- **Quantization** — 4-bit weights for local models; quality loss depends on the model, verify
  with the same harness before trusting it.
- **Prompt compression** — LLMLingua, above; works on the client side even with remote models.

If a local build is ever on the table, the order is: vLLM + a strong open coding model, then
EAGLE-3 draft heads, then quantization only if VRAM-bound.

## 5. A concrete experiment queue (each one afternoon or less)

| # | Experiment | Pass criterion |
|---|---|---|
| 1 | 32k cap + low effort for all build tasks | complete output in ≥90% of runs |
| 2 | Best-of-3 with parse/test verifier on one repo task | fewer failed attempts per accepted patch |
| 3 | Self-consistency n=3 on capacity/math prompts | accuracy up vs single sample at same wall-time budget |
| 4 | min-p vs top-p on a writing prompt set, human or judge-scored | equal or better score at ≥ same diversity |
| 5 | RouteLLM-style rule router (task → model) from your own timings | p50 latency down, no quality regression on the rubric |
| 6 | LLMLingua on tool output only | same task success, fewer input tokens |
| 7 | DSPy compile for one recurring prompt (review or commit msg) | rubric score up vs hand-written baseline |
| 8 | MoA on one high-value review | judged better than single-model review, accept 4× cost |

## 6. What not to bother with

- Temperature sweeps on code beyond 0.1–0.3: noise, not quality.
- "Be more careful" style prompt padding: the shaping already includes the official prompt; extra
  exhortations mostly burn prefix tokens.
- Retrying an identical request after a 429 without changing the egress block: the free tier
  refuses non-official shaping, so the same bytes get the same answer.
- Chasing B (the per-/64 quota) with canaries: measuring it spends it.

## Sources

- DeepSeek context caching (prefix units, hit/miss token accounting): api-docs.deepseek.com/guides/kv_cache
- RouteLLM, 85% cost cut at 95% GPT-4 quality: github.com/lm-sys/RouteLLM (arXiv 2406.18665)
- Mixture-of-Agents, 65.1% vs 57.5% AlpacaEval 2.0: github.com/togethercomputer/MoA (arXiv 2406.04692)
- DSPy / GEPA prompt optimization: github.com/stanfordnlp/dspy (arXiv 2507.19457)
- LLMLingua, up to 20× prompt compression: github.com/microsoft/LLMLingua
- EAGLE-3, 5.6× decoding speedup: github.com/SafeAILab/EAGLE (arXiv 2503.01840)
- SGLang serving stack: github.com/sgl-project/sglang
- Min-p sampling: github.com/menhguin/minp_paper (arXiv 2407.01082)
- SWE-agent ACI, agent-computer interface design: github.com/SWE-agent/SWE-agent (arXiv 2405.15793)
- Local measurements: `%TEMP%\opencode\bench-*.ps1`, `%TEMP%\roblox-model-bench*`
