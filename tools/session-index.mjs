#!/usr/bin/env node
// Session recall: FTS5 index over OpenCode's session store.
// Modes: --rebuild | --update (default) | --query "..." | --gate | --stats
// Index lives outside the repo: %LOCALAPPDATA%\oc-unlimited\session-index.db
import { DatabaseSync } from 'node:sqlite';
import { existsSync, mkdirSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';

const LIVE = process.env.OC_DB || join(homedir(), '.local', 'share', 'opencode', 'opencode.db');
const IDX_DIR = process.env.OC_INDEX_DIR || join(process.env.LOCALAPPDATA || join(homedir(), 'AppData', 'Local'), 'oc-unlimited');
const IDX = join(IDX_DIR, 'session-index.db');
const DOC_CAP = 4000;
const SKIP_TYPES = new Set(['idle', 'model-switched', 'agent-switched', 'location-switched']);

const SECRET_PATTERNS = [
  /\bsk-[A-Za-z0-9_-]{16,}/g,
  /\bofm-[A-Za-z0-9_-]{16,}/g,
  /\bgh[pousr]_[A-Za-z0-9]{20,}/g,
  /\bAKIA[0-9A-Z]{16}\b/g,
  /\bxox[baprs]-[A-Za-z0-9-]{10,}/g,
  /\bnvapi-[A-Za-z0-9_-]{20,}/g,
  /\bAIza[0-9A-Za-z_-]{30,}/g,
  /\bBearer\s+[A-Za-z0-9._-]{16,}/g,
  /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g,
];

function redact(s) {
  let out = s;
  for (const re of SECRET_PATTERNS) out = out.replace(re, '[redacted]');
  return out;
}

function textOf(v, cap) {
  return typeof v === 'string' ? (cap ? v.slice(0, cap) : v) : '';
}

function extract(data) {
  let obj;
  try { obj = typeof data === 'string' ? JSON.parse(data) : data; } catch { return ''; }
  if (!obj || typeof obj !== 'object') return '';
  const out = [];
  for (const k of ['text', 'summary', 'title', 'reason']) {
    const v = textOf(obj[k]);
    if (v.trim()) out.push(v);
  }
  for (const p of obj.content || []) {
    if (!p || typeof p !== 'object') continue;
    const t = p.type;
    if (t === 'text') {
      const v = textOf(p.text);
      if (v.trim()) out.push(v);
    } else if (t === 'tool') {
      const name = p.name || p.toolName || '';
      const st = p.state && typeof p.state === 'object' ? p.state : {};
      let inp = '';
      try { inp = JSON.stringify(st.input || p.input || {}).slice(0, 2000); } catch {}
      out.push(`${name} ${inp}`);
      for (const c of st.content || []) {
        if (c && typeof c === 'object') {
          const v = textOf(c.text);
          if (v.trim()) out.push(v.slice(0, 4000));
        }
      }
    }
  }
  return out.join('\n').trim();
}

function schema(db) {
  db.exec(`create table if not exists docs(
    id integer primary key, session_id text, message_id text, seq int,
    type text, created int, text text)`);
  db.exec(`create virtual table if not exists fts using fts5(
    text, content='docs', content_rowid='rowid',
    tokenize="unicode61 remove_diacritics 2", columnsize=0)`);
  db.exec('create table if not exists meta(k text primary key, v text)');
  db.exec('create unique index if not exists docs_mid on docs(message_id)');
}

function openIndex(create, reset) {
  if (!create && !existsSync(IDX)) throw new Error(`index missing: ${IDX} (run --rebuild)`);
  mkdirSync(IDX_DIR, { recursive: true });
  const db = new DatabaseSync(IDX);
  db.exec('pragma journal_mode = wal');
  db.exec('pragma synchronous = normal');
  if (reset) {
    db.exec('drop table if exists fts');
    db.exec('drop table if exists docs');
  }
  schema(db);
  return db;
}

function metaGet(db, k) {
  const r = db.prepare('select v from meta where k = ?').get(k);
  return r ? r.v : null;
}

function metaSet(db, k, v) {
  db.prepare('insert into meta(k, v) values (?, ?) on conflict(k) do update set v = excluded.v').run(k, String(v));
}

function readLive() {
  if (!existsSync(LIVE)) throw new Error(`session db missing: ${LIVE}`);
  const db = new DatabaseSync(LIVE, { readOnly: true });
  const rows = db.prepare('select id, session_id, seq, type, time_created, data from session_message').all();
  const sessions = new Map(db.prepare('select id, title, time_created from session_v2').all().map(r => [r.id, r]));
  db.close();
  return { rows, sessions };
}

function rebuild(full) {
  const t0 = Date.now();
  const { rows } = readLive();
  const db = openIndex(true, full);
  const watermark = full ? 0 : Number(metaGet(db, 'watermark') || 0);
  const since = watermark ? watermark - 60_000 : 0;
  const insert = db.prepare('insert into docs(session_id, message_id, seq, type, created, text) values (?,?,?,?,?,?)');
  const known = full ? new Set() : new Set(db.prepare('select message_id from docs').all().map(r => r.message_id));
  let kept = 0, chars = 0, total = 0, withText = 0;
  db.exec('begin');
  for (const r of rows) {
    if (since && r.time_created < since) continue;
    if (SKIP_TYPES.has(r.type)) continue;
    if (known.has(r.id)) continue;
    const text = extract(r.data);
    if (!text) continue;
    withText++;
    total += text.length;
    const trimmed = redact(text).slice(0, DOC_CAP);
    if (!trimmed) continue;
    insert.run(r.session_id, r.id, r.seq, r.type, r.time_created, trimmed);
    kept++; chars += trimmed.length;
  }
  db.exec('commit');
  db.exec("insert into fts(fts) values('rebuild')");
  db.exec('pragma optimize');
  db.exec('vacuum');
  const maxCreated = rows.reduce((m, r) => Math.max(m, r.time_created), 0);
  metaSet(db, 'watermark', maxCreated);
  metaSet(db, 'built_at', Date.now());
  const coverage = withText ? kept / withText : Number(metaGet(db, 'coverage') || 0);
  metaSet(db, 'coverage', coverage.toFixed(3));
  metaSet(db, 'chars_full', total || Number(metaGet(db, 'chars_full') || 0));
  metaSet(db, 'docs', db.prepare('select count(*) as n from docs').get().n);
  db.close();
  const size = statSync(IDX).size;
  console.log(`indexed ${kept}/${withText} docs (${coverage.toFixed(3)} row coverage), ${chars.toLocaleString()}/${total.toLocaleString()} chars (${(size / 1e6).toFixed(1)} MB) in ${((Date.now() - t0) / 1000).toFixed(2)}s (${full ? 'full' : 'incremental'})`);
  if (withText && coverage < 0.95) {
    console.error(`row coverage too low: ${coverage.toFixed(3)} (expected >= 0.95) — extractor regressed?`);
    process.exit(3);
  }
}

function matchExpr(q) {
  return q.trim().split(/\s+/).filter(Boolean)
    .map(t => '"' + t.replace(/"/g, '""') + '"')
    .join(' ');
}

function search(db, q, { limit = 10, since = 0, includeSummaries = false, type = '' } = {}) {
  const where = ['fts match ?'];
  const args = [matchExpr(q)];
  if (since) { where.push('d.created >= ?'); args.push(since); }
  if (type) { where.push('d.type = ?'); args.push(type); }
  if (!includeSummaries) where.push("d.type <> 'compaction'");
  const sql = `select d.session_id, d.message_id, d.type, d.created, d.text,
      bm25(fts, 1.0) as score, snippet(fts, 0, '[', ']', ' ... ', 10) as snip
    from fts join docs d on d.rowid = fts.rowid
    where ${where.join(' and ')} order by score limit ?`;
  args.push(limit * 4);
  const rows = db.prepare(sql).all(...args);
  const seen = new Set();
  const perSession = new Map();
  const out = [];
  for (const r of rows) {
    if (seen.has(r.message_id)) continue;
    seen.add(r.message_id);
    const n = perSession.get(r.session_id) || 0;
    if (n >= 2) continue;
    perSession.set(r.session_id, n + 1);
    out.push(r);
    if (out.length >= limit) break;
  }
  return out;
}

function fmt(ts) {
  const d = new Date(Number(ts));
  return d.toISOString().replace('T', ' ').slice(0, 16);
}

function query(q, opts) {
  const db = openIndex(false);
  const rows = search(db, q, opts);
  const built = Number(metaGet(db, 'built_at') || 0);
  const age = built ? Math.round((Date.now() - built) / 60000) : -1;
  console.log(`query ${JSON.stringify(q)}  index ${age >= 0 ? age + ' min old' : 'age unknown'}  ${rows.length} hit(s)`);
  const sessions = new Map(readLive().sessions);
  for (const r of rows) {
    const s = sessions.get(r.session_id);
    const title = s && s.title ? s.title.slice(0, 48) : '(untitled)';
    const snip = String(r.snip || '').replace(/\s+/g, ' ').slice(0, 180);
    console.log(`\n${fmt(r.created)}  ${r.session_id}  ${r.type}  ${title}`);
    console.log(`  ${snip}`);
  }
  db.close();
}

const GATE = [
  { q: 'usque stop lock 30', re: /TimeoutSec\s+30|usque-stop/i },
  { q: 'gateway warming 300', re: /warming|STARTING/i },
  { q: 'preferred_mode', re: /preferred_mode/i },
  { q: 'council PromptFile', re: /PromptFile/i },
  { q: 'chairman benchmark WorkBuddy', re: /WorkBuddy|chair-?bench/i },
  { q: 'kilo free models baidu', re: /baidu|kilo/i },
  { q: 'chrome-devtools-mcp', re: /chrome-devtools-mcp/i },
  { q: 'session_message type distribution', re: /session_message|type distribution/i },
  { q: 'safe-patch rollback', re: /safe-patch|rollback/i },
  { q: 'billion-context 200000', re: /billion-context|200000/i },
];
const nonce = () => 'zz' + Math.random().toString(36).slice(2, 10) + 'q';
const NEGATIVES = [nonce(), nonce(), nonce()];

function gate() {
  const db = openIndex(false);
  let pass = 0;
  console.log('gate: top-3 must contain an expected term\n');
  for (const g of GATE) {
    const rows = search(db, g.q, { limit: 3, includeSummaries: true });
    const hit = rows.some(r => g.re.test(String(r.text || '')) || g.re.test(String(r.snip || '')));
    if (hit) pass++;
    console.log(`${hit ? 'PASS' : 'FAIL'}  ${g.q}  (${rows.length} hits)`);
  }
  console.log(`\ntop-3: ${pass}/${GATE.length} (bar: 7/10)\n`);
  let negPass = 0;
  for (const n of NEGATIVES) {
    const rows = search(db, n, { limit: 3, includeSummaries: true });
    const bad = rows.some(r => String(r.text || '').toLowerCase().includes(n.split(' ')[0]));
    if (!bad) negPass++;
    console.log(`${bad ? 'FAIL' : 'PASS'}  negative ${JSON.stringify(n)}  (${rows.length} hits)`);
  }
  console.log(`\nnegatives: ${negPass}/${NEGATIVES.length} (bar: 3/3)`);
  db.close();
  process.exit(pass >= 7 && negPass === NEGATIVES.length ? 0 : 4);
}

function stats() {
  const db = openIndex(false);
  const docs = db.prepare('select count(*) as n from docs').get().n;
  const size = statSync(IDX).size;
  console.log(JSON.stringify({
    db: IDX, live: LIVE, docs, size_mb: +(size / 1e6).toFixed(1),
    coverage: metaGet(db, 'coverage'), watermark: metaGet(db, 'watermark'),
    built_at: metaGet(db, 'built_at'),
  }, null, 2));
  db.close();
}

const argv = process.argv.slice(2);
const mode = argv[0] || '--update';
if (mode === '--rebuild') rebuild(true);
else if (mode === '--update') rebuild(false);
else if (mode === '--query') {
  const q = argv[1] || '';
  if (!q) { console.error('usage: --query "text" [--limit N] [--since YYYY-MM-DD] [--type TYPE] [--summaries]'); process.exit(2); }
  const opt = { limit: 10, since: 0, includeSummaries: false, type: '' };
  for (let i = 2; i < argv.length; i++) {
    if (argv[i] === '--limit') opt.limit = Number(argv[++i]) || 10;
    else if (argv[i] === '--since') opt.since = Date.parse(argv[++i]) || 0;
    else if (argv[i] === '--type') opt.type = argv[++i] || '';
    else if (argv[i] === '--summaries') opt.includeSummaries = true;
  }
  query(q, opt);
} else if (mode === '--gate') gate();
else if (mode === '--stats') stats();
else { console.error('usage: session-index.mjs [--rebuild|--update|--query "text"|--gate|--stats]'); process.exit(2); }
