# Session recall — FTS5 design

Deep dive for idea #2 from the five-item list (cross-session search). Everything
below was measured on this machine on 2026-11-13, not estimated.

## Why

The work is repetitive across sessions: the same lane fix, the same config knob,
the same bench protocol get re-derived because the transcript is not queryable.
`acp_status`/`decompress` only reach the *current* session. Council, handoff and
MEMORY.md cover deliberate notes, not incidental findings.

## Measured facts (final build)

| Metric | Value |
|---|---|
| Sessions in `session_v2` | 83 (71 titled) |
| `session_message` rows | 19,250+ |
| Rows with indexable text | 17,724 |
| Indexed characters | 29.5M (40.7M before the 4000-char/doc cap) |
| Index build (full) | 2–3 s |
| Index size | 49.5 MB after VACUUM |
| Typical query | 0.2–3.1 ms |
| Worst query tested (`safe-patch rollback`) | 31.8 ms |
| Gate | 10/10 recall, 3/3 random negatives |

Toolchain: Node 24.20 `node:sqlite` (SQLite 3.50.4, FTS5 compiled in). The live
DB is `C:\Users\ace12\.local\share\opencode\opencode.db` (183.6 MB, WAL), opened
read-only.

## Schema

```sql
create table docs(
  id integer primary key, session_id text, message_id text, seq int,
  type text, created int, text text
);
create unique index docs_mid on docs(message_id);
create virtual table fts using fts5(
  text, content='docs', content_rowid='rowid',
  tokenize="unicode61 remove_diacritics 2", columnsize=0
);
```

External-content FTS keeps rows joinable (session, type, timestamp) and the index
small. `unicode61` beats `porter` for code identifiers and paths; prefix queries
(`"preferred_mo*"`) are available when a bareword misbehaves.

## Extraction rules (load-bearing)

`session_message.data` is a JSON object whose shape depends on `type`.

- `user` → `data.text`
- `assistant` → every `content[]` part:
  - `{"type":"text"}` → `text`
  - `{"type":"tool","name":…,"state":{"input":…,"content":[{"type":"text"}]}}`
    → tool name + `state.input` (first 2000 chars) + each `state.content[].text`
    (first 4000 chars)
- `synthetic`, `system` → `text` (plus `description`)
- `compaction` → `summary` (and `reason` when present)

Getting the `tool` branch right is the difference between 11.0M and 40.7M
indexable chars: the naive extractor (only `type:"text"` and `type:"tool-call"`)
skips 1,881 assistant rows and every bash/read/edit output.

Skip entirely: `idle`, `model-switched`, `agent-switched`, `location-switched`
(zero text, no search value), and `content[]` parts of type `reasoning`
(hidden chain-of-thought; noisy and often duplicated).

Each doc is capped at 4000 chars (`DOC_CAP`) to keep the index near 50 MB.
Coverage is asserted as **row coverage** (`kept / rows-with-text`, bar 0.95), not
char ratio — the cap makes char ratio meaningless and produced a false alarm.

## Redaction

Text passes through a redactor before insert: `sk-…`, `ofm-…`, `ghp_…`, `AKIA…`,
`xox…`, `nvapi-…`, `AIza…`, `Bearer <token>`, and JWT-shaped strings become
`[redacted]`. This is a seatbelt, not a guarantee — the index still lives outside
the repo and is never synced.

## Query

```
.\tools\session-search.ps1 "usque lock timeout" [-Since 30d] [-Limit 10] [-Type assistant] [-Open]
.\tools\session-search.ps1 -Rebuild | -Gate | -Stats
```

- Build the MATCH expression token-wise, quoting each token:
  `'"' + tok.Replace('"','""') + '"'` joined by spaces (implicit AND). A raw
  `billion-context` crashes FTS5 with `no such column: context`.
- Rank with `bm25(fts, 1.0)`, take `snippet(fts, 0, '[', ']', ' … ', 10)`.
- Dedupe by `message_id`, then cap 2 hits per session; compaction summaries repeat
  earlier answers and otherwise crowd out the original (excluded unless
  `--summaries`).
- Print: local time, session id, type, session title, snippet. `-Open` prints the
  resume command (`opencode --session <id>`) instead of launching anything.

## Incremental indexing

Store `max(created)` in a meta table. On `--update`, index rows with
`created >= watermark - 60s`, skip message ids already in `docs` (unique index),
then advance the watermark. Full rebuild drops and recreates both tables (a plain
rebuild used to append duplicates and double the file), then VACUUMs.

Prefer the read-only DB over `GET /api/session/{id}/message`: it is one query, it
is faster, and the API still requires one call per session. The schema risk is
accepted and bounded — a drift breaks the reader loudly rather than corrupting the
live DB (we never write it).

## Where it lives

- Index: `%LOCALAPPDATA%\oc-unlimited\session-index.db` (outside the repo).
- Indexer: `tools\session-index.mjs` (Node 24, stdlib only).
- Wrapper: `tools\session-search.ps1` (UX, `-Since` parsing, `-Open`).
- Skill: `~/.config/opencode/skills/session-recall/SKILL.md` — "before re-deriving
  a fix, search past sessions; quote the session id in the answer."

## Risks

- The index contains secrets that survive redaction (prose, unusual key formats).
  Keep it under `%LOCALAPPDATA%`, never in the repo, never synced.
- Duplicate content from compaction folds inflates hits; the per-session cap and
  preferring `assistant` over `compaction` handles the common case.
- A stale index silently misses recent work: the query header prints
  `index N min old`.
- 49.5 MB today; ~400 MB at 5× the history. Acceptable; prune by age if needed.

## Gate (the keep rule)

`--gate` runs 10 self-authored queries that must return the right session in the
top 3 (bar 7/10, currently 10/10) plus 3 **random nonces** that must return zero
hits. The nonces are generated per run: fixed negative strings get indexed by the
gate's own transcript and then fail forever.

## Effort

Actual: ~2.5 h — indexer 80 min (including two real bugs: duplicate rebuild,
self-poisoned negatives), wrapper 25 min, skill 10 min, doc and tests 35 min.
