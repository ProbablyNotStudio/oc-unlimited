#!/usr/bin/env node
// Dump the tail of a session as plain text for skill-capture.
// Usage: node tools/session-tail.mjs [--session ses_x] [--messages 40] [--max-chars 24000]
import { DatabaseSync } from 'node:sqlite';
import { homedir } from 'node:os';
import { join } from 'node:path';

const args = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = args.indexOf('--' + name);
  return i >= 0 && args[i + 1] ? args[i + 1] : dflt;
};
const session = opt('session', '');
const messages = Number(opt('messages', '40'));
const maxChars = Number(opt('max-chars', '24000'));

const LIVE = join(homedir(), '.local', 'share', 'opencode', 'opencode.db');
const db = new DatabaseSync(LIVE, { readOnly: true });

let sid = session;
if (!sid) {
  const row = db.prepare('select id from session_v2 order by time_updated desc limit 1').get();
  if (!row) { console.error('no sessions'); process.exit(2); }
  sid = row.id;
}
const meta = db.prepare('select id, title, directory from session_v2 where id = ?').get(sid);
if (!meta) { console.error(`session not found: ${sid}`); process.exit(2); }

const SKIP = new Set(['idle', 'model-switched', 'agent-switched', 'location-switched']);
const rows = db.prepare(`
  select type, seq, time_created, data from session_message
  where session_id = ? order by seq desc limit ?`).all(sid, messages * 3);

function partText(p) {
  if (!p || typeof p !== 'object') return '';
  if (p.type === 'text' && typeof p.text === 'string') return p.text;
  if (p.type === 'tool') {
    const name = p.name || 'tool';
    let input = '';
    try { input = JSON.stringify(p.state?.input ?? {}).slice(0, 600); } catch {}
    let out = '';
    const c = p.state?.content;
    if (Array.isArray(c)) out = c.filter(x => x?.type === 'text').map(x => x.text).join('\n').slice(0, 1200);
    return `[tool:${name}] ${input}${out ? '\n' + out : ''}`;
  }
  return '';
}

function extract(type, raw) {
  let o;
  try { o = JSON.parse(raw); } catch { return ''; }
  if (typeof o.text === 'string' && o.text.trim()) return o.text;
  if (Array.isArray(o.content)) return o.content.map(partText).filter(Boolean).join('\n');
  if (typeof o.summary === 'string') return o.summary;
  return '';
}

const lines = [];
for (const r of rows) {
  if (SKIP.has(r.type)) continue;
  const text = extract(r.type, r.data).trim();
  if (!text) continue;
  const label = r.type === 'user' ? 'USER' : r.type === 'assistant' ? 'ASSISTANT' : r.type.toUpperCase();
  lines.push(`### ${label}\n${text}`);
  if (lines.length >= messages) break;
}
lines.reverse();
let body = lines.join('\n\n');
if (body.length > maxChars) body = '[... older messages omitted ...]\n\n' + body.slice(-maxChars);

console.log(`SESSION ${sid}`);
console.log(`TITLE ${meta.title || '(untitled)'}`);
console.log(`DIR ${meta.directory || ''}`);
console.log('');
console.log(body);
db.close();
