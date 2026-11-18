#!/usr/bin/env node
// ocdash - read-only observability sidecar for oc-unlimited.
//
// Aggregates what the TUI footer and the panel already know into one place:
// the gateway /healthz, the wgcf clean pool (identity-aware, same rules the
// engine uses), the refill debt, the lane drain state, and the panel's
// published machines. It never writes pool state, never rotates, never starts
// or stops anything. GET only.
//
//   GET /dashz  -> JSON snapshot
//   GET /       -> tiny auto-refreshing HTML dashboard
//
// Env:
//   OC_DASH_LISTEN   host:port (default 127.0.0.1:8084; 8083 is the model router)
//   OC_UNLIMITED_ROOT  repo root (default: parent of this file's dir)
//   OC_DASH_GATEWAY  gateway base (default http://127.0.0.1:8080)
//   OC_QUOTA_KEY     gateway bearer key (default local-test-key)
//   OC_DASH_LOG      log file (default <root>/ocdash.log)

import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const ROOT = process.env.OC_UNLIMITED_ROOT || path.resolve(HERE, '..')
const ACCT = path.join(ROOT, 'wgcf-accounts')
const GATEWAY = (process.env.OC_DASH_GATEWAY || 'http://127.0.0.1:8080').replace(/\/+$/, '')
const KEY = process.env.OC_QUOTA_KEY || 'local-test-key'
const LISTEN = process.env.OC_DASH_LISTEN || '127.0.0.1:8084'
const LOG_FILE = process.env.OC_DASH_LOG || path.join(ROOT, 'ocdash.log')

const FRESH_SEC = 900
const TARGET = 5
const LOW_WATER = 4
const CEILING = 50
const KEEP = new Set(['account_175', 'account_168'])
const HTTP_TIMEOUT_MS = 3000
const SNAPSHOT_TTL_MS = 1000
const LANE_FRESH_SEC = 8

function clampInt(value, fallback, min, max) {
  const n = Number.parseInt(value, 10)
  if (!Number.isFinite(n)) return fallback
  return Math.min(max, Math.max(min, n))
}

try {
  if (fs.statSync(LOG_FILE).size > 2 * 1024 * 1024) fs.renameSync(LOG_FILE, LOG_FILE + '.1')
} catch {}
function logLine(message) {
  try { fs.appendFileSync(LOG_FILE, `[${new Date().toISOString()}] ${message}\n`) } catch {}
}
process.on('uncaughtException', (err) => logLine('uncaught: ' + (err && err.stack ? err.stack : err)))
process.on('unhandledRejection', (err) => logLine('unhandled rejection: ' + (err && err.stack ? err.stack : err)))

function readJson(name) {
  try {
    let text = fs.readFileSync(path.join(ACCT, name), 'utf8')
    if (text.charCodeAt(0) === 0xfeff) text = text.slice(1)
    return JSON.parse(text)
  } catch {
    return null
  }
}

function readText(file) {
  try {
    const text = fs.readFileSync(file, 'utf8')
    return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text
  } catch { return '' }
}

function num(value) {
  return typeof value === 'number' && Number.isFinite(value) ? value : undefined
}

async function readGateway() {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), HTTP_TIMEOUT_MS)
  const started = Date.now()
  try {
    const res = await fetch(`${GATEWAY}/healthz`, {
      signal: controller.signal,
      headers: { authorization: `Bearer ${KEY}` },
    })
    const body = await res.json().catch(() => ({}))
    const safe = body && typeof body === 'object' ? body : {}
    const warp = safe.warp && typeof safe.warp === 'object' ? safe.warp : null
    const models = safe.models && typeof safe.models === 'object' ? safe.models : {}
    const keys = safe.keys && typeof safe.keys === 'object' ? safe.keys : {}
    const proxies = safe.proxies && typeof safe.proxies === 'object' ? safe.proxies : {}
    return {
      reachable: true,
      http: res.status,
      ready: safe.ready === true || safe.status === 'ok',
      status: safe.status,
      version: safe.version,
      latencyMs: Date.now() - started,
      warpEnabled: warp != null && String(warp.status ?? '').toLowerCase() !== 'off',
      warp: warp
        ? {
            status: warp.status,
            stack: warp.stack,
            active: num(warp.active),
            size: num(warp.size),
            standby: num(warp.standby),
            cooling: num(warp.cooling),
            preload: num(warp.preload),
          }
        : { status: 'off' },
      models: { exposed: num(models.exposed), total: num(models.total), stale: models.stale === true },
      keys: { total: num(keys.total), anonymous: keys.anonymous === true },
      proxies: { total: num(proxies.total), healthy: num(proxies.healthy), unhealthy: num(proxies.unhealthy) },
    }
  } catch (err) {
    return {
      reachable: false,
      http: 0,
      ready: false,
      latencyMs: Date.now() - started,
      warpEnabled: false,
      warp: { status: 'off' },
      models: {},
      keys: {},
      proxies: {},
      error: String(err && err.message ? err.message : err),
    }
  } finally {
    clearTimeout(timer)
  }
}

function readPool(nowSec) {
  const st = readJson('state.json') ?? {}
  const active = typeof st.active === 'string' ? st.active : ''
  const debtFile = readJson('refill-debt.json') ?? {}
  const debt = num(debtFile.debt) ?? 0

  const epochs = new Map()
  let profiles = 0
  try {
    for (const ent of fs.readdirSync(ACCT, { withFileTypes: true })) {
      if (!ent.isDirectory() || !/^account_\d+$/.test(ent.name)) continue
      let file = path.join(ACCT, ent.name, 'wgcf-account.toml')
      if (!fs.existsSync(file)) file = path.join(ACCT, ent.name, 'wgcf-profile.conf')
      if (!fs.existsSync(file)) continue
      profiles++
      const ms = fs.statSync(file).mtimeMs
      epochs.set(ent.name, Math.floor(ms / 1000))
    }
  } catch {}

  const latest = new Map()
  let lastAttempt = 0
  let burns10m = 0
  const attemptsPath = path.join(ACCT, 'attempts.log')
  if (fs.existsSync(attemptsPath)) {
    const lines = readText(attemptsPath).split('\n')
    for (const line of lines) {
      const p = line.split('\t')
      if (p.length < 3) continue
      const ts = Number.parseInt(p[0], 10)
      if (!Number.isFinite(ts)) continue
      const name = p[1]
      const epoch = epochs.get(name)
      if (epoch === undefined) continue
      if (ts < epoch) continue
      if (ts > lastAttempt) lastAttempt = ts
      if (nowSec - ts <= 600 && p[2] === '429') burns10m++
      const prev = latest.get(name)
      if (!prev || ts > prev.ts) latest.set(name, { ts, code: p[2] })
    }
  }

  let clean = 0
  const cleanNames = []
  for (const [name, v] of latest) {
    if (name === active || KEEP.has(name)) continue
    if (v.code === '200' && nowSec - v.ts <= FRESH_SEC) {
      clean++
      cleanNames.push(name)
    }
  }
  cleanNames.sort()

  const excluded = new Set(KEEP)
  if (active) excluded.add(active)
  let excludedPresent = 0
  for (const name of epochs.keys()) {
    if (excluded.has(name)) excludedPresent++
  }

  return {
    active: active || null,
    method: st.method ?? null,
    updated: num(st.updated),
    profiles,
    clean,
    cleanNames,
    target: TARGET,
    lowWater: LOW_WATER,
    ceiling: CEILING,
    debt,
    untested: Math.max(0, profiles - clean - excludedPresent),
    keep: [...KEEP],
    burns10m,
    lastAttemptSecAgo: lastAttempt ? Math.max(0, nowSec - lastAttempt) : null,
  }
}

function readLane(nowSec) {
  const lane = readJson('lane-state.json')
  if (!lane || typeof lane !== 'object') return { ok: false }
  const ts = num(lane.ts) ?? 0
  const ageSec = ts ? Math.max(0, nowSec - ts) : null
  const requests = num(lane.requests) ?? 0
  const streams = num(lane.streams) ?? 0
  const fresh = ageSec !== null && ageSec <= LANE_FRESH_SEC
  return {
    ok: lane.ok === true,
    ts: ts || null,
    ageSec,
    fresh,
    requests,
    streams,
    idle: lane.ok === true && fresh && requests === 0 && streams === 0,
  }
}

function readPanel(nowSec) {
  const panel = readJson('panel-state.json')
  if (!panel || typeof panel !== 'object') return { published: false }
  const ts = num(panel.ts) ?? 0
  const ageSec = ts ? Math.max(0, nowSec - ts) : null
  const machines = {}
  for (const key of ['pending', 'egressRecovery', 'freeUsage', 'scheduler', 'restartContinue', 'window', 'sessionPicker']) {
    const v = panel[key]
    if (v && typeof v === 'object') machines[key] = v.state ?? v
    else if (typeof v === 'string') machines[key] = v
  }
  return {
    published: true,
    pid: num(panel.pid),
    ts: ts || null,
    ageSec,
    fresh: ageSec !== null && ageSec <= LANE_FRESH_SEC,
    machines,
  }
}

let cached = { at: 0, body: null }
let inflight = null

async function buildSnapshot(nowMs) {
  const nowSec = Math.floor(nowMs / 1000)
  const gateway = await readGateway()
  const pool = readPool(nowSec)
  const lane = readLane(nowSec)
  const panel = readPanel(nowSec)
  const body = {
    at: nowMs,
    root: ROOT,
    gateway,
    pool,
    lane,
    panel,
    healthy:
      gateway.ready === true &&
      pool.clean >= pool.lowWater &&
      (lane.ok !== true || lane.idle === true || lane.fresh === false || lane.requests > 0 || lane.streams > 0),
  }
  cached = { at: nowMs, body }
  return body
}

async function snapshot() {
  const nowMs = Date.now()
  if (cached.body && nowMs - cached.at < SNAPSHOT_TTL_MS) return cached.body
  if (inflight) return inflight
  inflight = buildSnapshot(nowMs)
  try {
    return await inflight
  } finally {
    inflight = null
  }
}

const HTML = `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ocdash - oc-unlimited</title>
<style>
:root{--bg:#1a1b26;--fg:#c0caf5;--dim:#565f89;--green:#9ece6a;--amber:#e0af68;--red:#f7768e;--blue:#7aa2f7;--violet:#bb9af7;--panel:#24283b}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 ui-monospace,SFMono-Regular,Consolas,monospace}
header{display:flex;align-items:baseline;gap:12px;padding:18px 24px;border-bottom:1px solid var(--panel)}
h1{font-size:16px;font-weight:600;margin:0;color:var(--violet)}
#stamp{color:var(--dim);font-size:12px}
main{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:16px;padding:20px 24px}
.card{background:var(--panel);border-radius:10px;padding:16px 18px}
.card h2{font-size:12px;text-transform:uppercase;letter-spacing:.08em;color:var(--dim);margin:0 0 10px}
.big{font-size:26px;font-weight:600}
.row{display:flex;justify-content:space-between;gap:12px;color:var(--dim);font-size:13px}
.row b{color:var(--fg);font-weight:500}
.green{color:var(--green)}.amber{color:var(--amber)}.red{color:var(--red)}.blue{color:var(--blue)}.dim{color:var(--dim)}
.gauge{font-size:18px;letter-spacing:1px;color:var(--blue)}
.err{color:var(--red);font-size:12px;margin-top:8px}
#down{display:none;padding:10px 24px;background:#3b1e26;color:var(--red);font-size:13px}
</style></head><body>
<header><h1>ocdash</h1><span id="stamp">connecting...</span></header>
<div id="down">sidecar not answering - retrying</div>
<main>
  <section class="card"><h2>Gateway</h2><div id="gw" class="big dim">--</div><div id="gwrows"></div></section>
  <section class="card"><h2>wgcf pool</h2><div id="pool" class="big dim">--</div><div class="gauge" id="gauge"></div><div id="poolrows"></div></section>
  <section class="card"><h2>Lane</h2><div id="lane" class="big dim">--</div><div id="lanerows"></div></section>
  <section class="card"><h2>Panel</h2><div id="panel" class="big dim">--</div><div id="panelrows"></div></section>
</main>
<script>
function el(id){return document.getElementById(id)}
function esc(v){return String(v==null?'?':v).replace(/[&<>"']/g,function(c){return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]})}
function rows(target,pairs){el(target).innerHTML=pairs.map(function(p){return '<div class="row"><span>'+esc(p[0])+'</span><b>'+esc(p[1])+'</b></div>'}).join('')}
function ago(sec){return sec==null?'-':sec<60?sec+'s':Math.round(sec/60)+'m'}
function val(v){return v==null?'?':v}
async function tick(){
  let d
  try{ const r=await fetch('/dashz',{cache:'no-store'}); if(!r.ok) throw 0; d=await r.json() }
  catch(e){ el('down').style.display='block'; el('stamp').textContent='offline'; return }
  el('down').style.display='none'
  el('stamp').textContent='updated '+new Date(d.at).toLocaleTimeString()
  const g=d.gateway,p=d.pool,l=d.lane,m=d.panel
  el('gw').className='big '+(g.ready?'green':'red')
  el('gw').textContent=g.reachable?(g.ready?'ready':'not ready'):'down'
  rows('gwrows',[['version',val(g.version)],['models',val(g.models.exposed)+'/'+val(g.models.total)],['keys',val(g.keys.total)],['proxies',val(g.proxies.healthy)+'/'+val(g.proxies.total)],['warp',g.warpEnabled?'pool '+(val(g.warp.active)+'/'+val(g.warp.size)):'external egress'],['latency',val(g.latencyMs)+'ms']])
  const strained=g.warpEnabled&&g.warp&&g.warp.cooling>g.warp.size
  el('pool').className='big '+(p.clean>=p.target?'green':p.clean>=p.lowWater?'amber':'red')
  el('pool').textContent=p.clean+' clean / '+p.target
  const cells=12,fill=Math.max(0,Math.min(cells,Math.round((p.clean/Math.max(1,p.target))*cells)))
  el('gauge').textContent='\\u2588'.repeat(fill)+'\\u2591'.repeat(cells-fill)
  rows('poolrows',[['profiles',val(p.profiles)+' / '+p.ceiling],['debt',p.debt],['burns 10m',p.burns10m],['last probe',ago(p.lastAttemptSecAgo)],['active',val(p.active)]])
  el('lane').className='big '+(l.ok===false?'dim':(l.idle?'green':'blue'))
  el('lane').textContent=l.ok===false?'no data':(l.idle?'idle':'busy')
  rows('lanerows',[['requests',val(l.requests)],['streams',val(l.streams)],['age',ago(l.ageSec)]])
  el('panel').className='big '+(m.fresh?'green':'dim')
  el('panel').textContent=m.published?(m.fresh?'live':'stale'):'closed'
  const mm=m.machines||{}
  rows('panelrows',Object.keys(mm).slice(0,6).map(k=>[k,mm[k]]))
}
tick(); setInterval(tick,3000)
</script></body></html>`

const server = http.createServer(async (req, res) => {
  const method = req.method || 'GET'
  if (method !== 'GET' && method !== 'HEAD') {
    res.writeHead(405, { 'content-type': 'text/plain', allow: 'GET, HEAD' })
    res.end('method not allowed\n')
    return
  }
  let pathname = '/'
  try { pathname = new URL(req.url || '/', 'http://localhost').pathname } catch {}
  try {
    if (pathname === '/dashz') {
      const body = await snapshot()
      const text = JSON.stringify(body)
      res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' })
      res.end(method === 'HEAD' ? undefined : text)
      return
    }
    if (pathname === '/' || pathname === '/index.html') {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' })
      res.end(method === 'HEAD' ? undefined : HTML)
      return
    }
    if (pathname === '/favicon.ico') {
      res.writeHead(204)
      res.end()
      return
    }
    res.writeHead(404, { 'content-type': 'text/plain' })
    res.end('not found\n')
  } catch (err) {
    logLine('request error: ' + (err && err.stack ? err.stack : err))
    if (!res.headersSent) {
      res.writeHead(500, { 'content-type': 'application/json' })
    }
    try { res.end(JSON.stringify({ error: 'internal' })) } catch {}
  }
})

const [host, portRaw] = LISTEN.includes(':') ? LISTEN.split(/:(?=\d+$)/) : ['127.0.0.1', LISTEN]
const port = clampInt(portRaw, 8083, 1, 65535)
const bindHost = ((host && host.trim()) || '127.0.0.1').replace(/^\[|\]$/g, '')
server.on('error', (err) => {
  logLine('listen error: ' + (err && err.stack ? err.stack : err))
  process.exit(1)
})
server.listen(port, bindHost, () => {
  logLine(`ocdash listening on ${bindHost}:${port} root=${ROOT}`)
})
