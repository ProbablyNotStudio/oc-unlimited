#!/usr/bin/env node
// oc-unlimited — clear the OpenCode Desktop local free-limit lock.
//
// The Desktop app keeps its own "free limit reached / go upsell" gate inside
// %APPDATA%\ai.opencode.desktop\drafts.sqlite (table `state`). That lock is
// LOCAL UI state: it outlives the real upstream wall and keeps the app blocked
// even when the upstream can serve again. Deleting those state rows is what
// openhop's clear_opencode_free_limit() does; this is the same move, minimal.
//
// Never touches sessions, history, or opencode.db. WAL mode makes this safe
// while the Desktop app is running (the app picks the change up on reload).
//
// Usage: node tools\desktop-unlock.mjs [--dry-run]
// Exit:  0 cleared (or nothing to do) / 2 error (no db, unexpected schema)
import { DatabaseSync } from 'node:sqlite';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { homedir, platform } from 'node:os';

const EXACT_KEYS = ['free-limit', 'go-upsell'];
const LIKE_PATTERN = '%free%limit%';

function dbPath() {
  if (platform() === 'win32') {
    return join(
      process.env.APPDATA ?? join(homedir(), 'AppData', 'Roaming'),
      'ai.opencode.desktop',
      'drafts.sqlite'
    );
  }
  return join(homedir(), '.config', 'ai.opencode.desktop', 'drafts.sqlite');
}

const dryRun = process.argv.slice(2).includes('--dry-run');
const path = dbPath();
if (!existsSync(path)) {
  console.error(`desktop-unlock: no drafts.sqlite at ${path}`);
  process.exit(2);
}

let db;
try {
  db = new DatabaseSync(path);
} catch (err) {
  console.error(`desktop-unlock: cannot open ${path}: ${err.message}`);
  process.exit(2);
}

try {
  const table = db
    .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='state'")
    .get();
  if (!table) {
    console.error('desktop-unlock: `state` table missing (unexpected schema); doing nothing');
    process.exit(2);
  }
  const rows = db
    .prepare('SELECT key FROM state WHERE key IN (?, ?) OR key LIKE ?')
    .all(EXACT_KEYS[0], EXACT_KEYS[1], LIKE_PATTERN);
  if (rows.length === 0) {
    console.log('desktop-unlock: no local free-limit keys present; nothing to do');
    process.exit(0);
  }
  for (const row of rows) console.log(`desktop-unlock: found key "${row.key}"`);
  if (dryRun) {
    console.log(`desktop-unlock: dry run — ${rows.length} key(s) would be deleted`);
    process.exit(0);
  }
  const res = db
    .prepare('DELETE FROM state WHERE key IN (?, ?) OR key LIKE ?')
    .run(EXACT_KEYS[0], EXACT_KEYS[1], LIKE_PATTERN);
  console.log(
    `desktop-unlock: deleted ${res.changes} key(s); reload the Desktop app to re-evaluate`
  );
  process.exit(0);
} finally {
  db.close();
}
