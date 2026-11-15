// model-router.mjs - keep working when some free models are quota-blocked.
//
// The upstream free quota is scoped per model family, not per egress block, so
// rotating exits cannot rescue a model that is already exhausted: every exit
// answers 429 for it while sibling models keep serving on the same lane. This
// router sits in front of the gateway and, when a model answers 429, re-sends
// the same request to the next free model that is still open. The client keeps
// asking for whatever it likes; the answer comes from a model that works.
//
// It learns from real traffic (no probing required) and remembers quarantine
// windows across restarts in oc-router-state.json.
//
//   node tools/model-router.mjs                 # serve on 127.0.0.1:8083
//   node tools/model-router.mjs --probe         # one-shot health table
//   node tools/model-router.mjs --probe --json  # machine readable
//
// Point a client at http://127.0.0.1:8083/v1 instead of :8080/v1. Responses
// carry x-router-model (who answered) and x-router-tries.

import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const LISTEN = process.env.OC_ROUTER_LISTEN || '127.0.0.1:8083'
const UPSTREAM = (process.env.OC_ROUTER_UPSTREAM || 'http://127.0.0.1:8080').replace(/\/+$/, '')
const SERVER_KEY = process.env.OC_ROUTER_KEY || readServerKey()

// 300s mirrors the gateway's own free_tier_block_seconds; a repeat offender
// backs off further, up to an hour.
const COOLDOWN_SEC = clampInt(process.env.OC_ROUTER_COOLDOWN_SEC, 300, 30, 86400)
const COOLDOWN_MAX_SEC = clampInt(process.env.OC_ROUTER_COOLDOWN_MAX_SEC, 3600, COOLDOWN_SEC, 86400)
const SHORT_COOLDOWN_SEC = clampInt(process.env.OC_ROUTER_SHORT_COOLDOWN_SEC, 45, 5, 900)
// A 429 from the upstream free tier carries the real window: we measured
// Retry-After: 39026 on one exit and 39025 on two others, i.e. ~10.8 hours,
// identical across egress blocks because the counter is keyed on the shared
// `public` credential. Trusting that number turns a 300s guess into one wasted
// leg per model per window instead of one every five minutes.
//
// It is capped at an hour by default, not at the full 10.8h: the upstream
// counter is a snapshot and the per-model budget may refill earlier, so one
// cheap 429 per blocked model per hour buys back the good models sooner. Set
// OC_ROUTER_RETRY_AFTER_MAX_SEC up to 86400 to trust the header outright.
const RETRY_AFTER_MAX_SEC = clampInt(process.env.OC_ROUTER_RETRY_AFTER_MAX_SEC, 3600, 60, 86400)
// A cold start may have to walk past every exhausted model in the chain before
// it finds an open one, so the default budget covers the whole list.
const MAX_TRIES = clampInt(process.env.OC_ROUTER_MAX_TRIES, 12, 1, 12)
const ATTEMPT_TIMEOUT_MS = clampInt(process.env.OC_ROUTER_ATTEMPT_TIMEOUT_SEC, 120, 5, 900) * 1000
const MAX_BODY = clampInt(process.env.OC_ROUTER_MAX_BODY_BYTES, 32 * 1024 * 1024, 1024, 256 * 1024 * 1024)

const STATE_FILE = process.env.OC_ROUTER_STATE || path.join(process.cwd(), 'oc-router-state.json')
const LOG_FILE = process.env.OC_ROUTER_LOG || path.join(process.cwd(), 'oc-router.log')

// Preference order: strongest coding models first, cheap/fast ones last. Only
// used to break ties between models that are equally available.
const DEFAULT_CHAIN = [
  'deepseek-v4.1-flash-free',
  'glm-5.3-flash-free',
  'mimo-v2.6-flash-free',
  'minimax-m3.1-flash-free',
  'big-pickle',
  'nemotron-3.5-super-vl-free',
  'longcat-2.5-free',
  'beam-free',
  'inkling-2-small-free',
  'iceman-free',
  'flint-40b-free',
  'nemotron-3.5-lightning-free'
]
const CHAIN = (process.env.OC_ROUTER_CHAIN || '')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean)
const ORDER = CHAIN.length ? CHAIN : DEFAULT_CHAIN

const HOP = new Set([
  'host', 'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade', 'content-length', 'accept-encoding', 'expect'
])
const RES_SKIP = new Set([
  'connection', 'keep-alive', 'transfer-encoding', 'content-encoding', 'content-length', 'trailer'
])

function clampInt(value, fallback, min, max) {
  const n = Number.parseInt(value, 10)
  if (!Number.isFinite(n)) return fallback
  return Math.min(max, Math.max(min, n))
}

function readServerKey() {
  try {
    // tools/ lives one level under the repo root, where config.json sits.
    const here = import.meta.dirname || path.dirname(fileURLToPath(import.meta.url))
    const cfgPath = path.join(path.dirname(here), 'config.json')
    // config.json is UTF-8 with a BOM on this host; JSON.parse rejects it.
    const raw = fs.readFileSync(cfgPath, 'utf8').replace(/^\uFEFF/, '')
    const cfg = JSON.parse(raw)
    const keys = Array.isArray(cfg.server_keys) ? cfg.server_keys : []
    return keys.length ? String(keys[0]) : ''
  } catch {
    return ''
  }
}

function logLine(message) {
  const line = `[${new Date().toISOString()}] ${message}\n`
  try { fs.appendFileSync(LOG_FILE, line) } catch {}
}

// ---------------------------------------------------------------- health table

const health = new Map()
let sticky = ''
let dirty = false
let saveTimer = null

function entry(id) {
  let e = health.get(id)
  if (!e) {
    e = { fails: 0, until: 0, lastOk: 0, lastFail: 0, lastKind: '' }
    health.set(id, e)
  }
  return e
}

function loadState() {
  try {
    const raw = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'))
    sticky = typeof raw.sticky === 'string' ? raw.sticky : ''
    for (const [id, e] of Object.entries(raw.models || {})) {
      health.set(id, {
        fails: Number(e.fails) || 0,
        until: Number(e.until) || 0,
        lastOk: Number(e.lastOk) || 0,
        lastFail: Number(e.lastFail) || 0,
        lastKind: typeof e.lastKind === 'string' ? e.lastKind : ''
      })
    }
  } catch {}
}

function saveStateNow() {
  if (!dirty) return
  dirty = false
  const models = {}
  for (const [id, e] of health) models[id] = e
  try {
    fs.writeFileSync(STATE_FILE, JSON.stringify({ savedAt: Date.now(), sticky, models }, null, 2))
  } catch (err) {
    logLine('state write failed: ' + (err && err.message ? err.message : err))
  }
}

function saveState() {
  dirty = true
  if (saveTimer) return
  saveTimer = setTimeout(() => { saveTimer = null; saveStateNow() }, 1500)
  if (saveTimer.unref) saveTimer.unref()
}

function isOpen(id) {
  return entry(id).until <= Date.now()
}

function markOk(id) {
  const e = entry(id)
  e.fails = 0
  e.until = 0
  e.lastOk = Date.now()
  sticky = id
  saveState()
}

function markFail(id, kind, cooldownSec) {
  const e = entry(id)
  e.fails += 1
  e.lastFail = Date.now()
  e.lastKind = kind
  const base = cooldownSec != null
    ? cooldownSec
    : Math.min(COOLDOWN_MAX_SEC, COOLDOWN_SEC * Math.pow(2, Math.min(e.fails - 1, 3)))
  e.until = Date.now() + base * 1000
  saveState()
  logLine(`quarantine ${id} for ${base}s (${kind}, fails=${e.fails})`)
}

// Candidate order: requested model first, then the last model that worked,
// then the preference chain. Anything quarantined is skipped unless nothing
// else is left, in which case we fail open rather than refuse to try.
function candidates(requested) {
  const wanted = typeof requested === 'string' ? requested.trim() : ''
  const now = Date.now()
  const open = []
  const shut = []
  for (const id of ORDER) (isOpen(id) ? open : shut).push(id)

  const rank = (id) => {
    let r = ORDER.indexOf(id)
    if (r < 0) r = ORDER.length
    if (id === wanted) r -= 100
    if (id === sticky) r -= 50
    return r
  }
  open.sort((a, b) => rank(a) - rank(b))

  if (wanted && !ORDER.includes(wanted) && isOpen(wanted)) open.unshift(wanted)

  const out = open.slice()
  if (!out.length) {
    // Failing open: probe the model whose cooldown expires soonest, once. Walking
    // the whole dead chain would just spend one 429 per model on every request.
    shut.sort((a, b) => entry(a).until - entry(b).until)
    if (shut.length) out.push(shut[0])
    logLine('every model is quarantined; failing open on ' + (out[0] || 'none'))
  }
  return out.slice(0, MAX_TRIES)
}

function snapshot() {
  const now = Date.now()
  const models = ORDER.map((id) => {
    const e = entry(id)
    return {
      id,
      state: e.until > now ? 'cooling' : 'open',
      cooldownLeftSec: e.until > now ? Math.ceil((e.until - now) / 1000) : 0,
      fails: e.fails,
      lastKind: e.lastKind,
      lastOkAgoSec: e.lastOk ? Math.round((now - e.lastOk) / 1000) : null
    }
  })
  return { ok: true, listen: LISTEN, upstream: UPSTREAM, sticky, models }
}

// ---------------------------------------------------------------- http plumbing

function sendJson(res, status, payload) {
  if (res.destroyed) return
  if (res.headersSent) { try { res.end() } catch {} return }
  const body = JSON.stringify(payload)
  try {
    res.writeHead(status, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(body) })
    res.end(body)
  } catch {}
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = []
    let len = 0
    let settled = false
    const fail = (err) => { if (settled) return; settled = true; reject(err) }
    req.on('data', (chunk) => {
      if (settled) return
      len += chunk.length
      if (len > MAX_BODY) {
        fail(Object.assign(new Error('request body too large'), { status: 413 }))
        req.destroy()
        return
      }
      chunks.push(chunk)
    })
    req.on('end', () => { if (settled) return; settled = true; resolve(Buffer.concat(chunks)) })
    req.on('error', (err) => fail(err))
    req.on('aborted', () => fail(Object.assign(new Error('client aborted'), { status: 499 })))
  })
}

function forwardHeaders(headers, body) {
  const out = {}
  for (const [k, v] of Object.entries(headers)) {
    if (HOP.has(k.toLowerCase())) continue
    if (k.toLowerCase().startsWith('x-router-')) continue
    out[k] = v
  }
  if (SERVER_KEY && !out.authorization && !out.Authorization) out.authorization = `Bearer ${SERVER_KEY}`
  if (body && body.length) out['content-length'] = String(body.length)
  out['accept-encoding'] = 'identity'
  return out
}

// Errors that mean "this model cannot serve the request right now"; another
// model can. Request-level 4xx means the payload itself is wrong, so stop.
function classify(status) {
  if (status === 429) return 'quota'
  if (status === 403) return 'blocked'
  if (status === 503 || status === 502 || status === 504) return 'upstream'
  if (status === 401) return 'auth'
  if (status === 400 || status === 404 || status === 413 || status === 422) return 'request'
  if (status >= 500) return 'upstream'
  return ''
}

// Retry-After is either delta-seconds or an HTTP-date. Both forms show up in
// the wild; anything unparseable or non-positive yields 0 so the caller falls
// back to its own backoff instead of trusting a broken header.
function parseRetryAfter(value) {
  if (value == null) return 0
  const raw = String(Array.isArray(value) ? value[0] : value).trim()
  if (!raw) return 0
  if (/^\d+$/.test(raw)) {
    const sec = Number.parseInt(raw, 10)
    return sec > 0 ? Math.min(RETRY_AFTER_MAX_SEC, sec) : 0
  }
  const at = Date.parse(raw)
  if (!Number.isFinite(at)) return 0
  const sec = Math.ceil((at - Date.now()) / 1000)
  return sec > 0 ? Math.min(RETRY_AFTER_MAX_SEC, sec) : 0
}

async function callUpstream(urlPath, method, headers, body) {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), ATTEMPT_TIMEOUT_MS)
  try {
    const upstream = await fetch(UPSTREAM + urlPath, {
      method,
      headers,
      body: body && body.length ? body : undefined,
      signal: controller.signal,
      redirect: 'manual'
    })
    clearTimeout(timer)
    return upstream
  } catch (err) {
    clearTimeout(timer)
    throw err
  }
}

async function pipeBody(upstream, res) {
  if (!upstream.body) { res.end(); return }
  const reader = upstream.body.getReader()
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    if (res.destroyed) { reader.cancel().catch(() => {}); return }
    // Backpressure: a slow client must not make us buffer the whole stream.
    if (!res.write(Buffer.from(value))) {
      await new Promise((resolve) => {
        const onDrain = () => { cleanup(); resolve() }
        const onClose = () => { cleanup(); resolve() }
        const cleanup = () => {
          try { res.off('drain', onDrain) } catch {}
          try { res.off('close', onClose) } catch {}
        }
        res.once('drain', onDrain)
        res.once('close', onClose)
      })
    }
  }
  res.end()
}

function copyHeaders(upstream, res, extra) {
  for (const [k, v] of upstream.headers) {
    if (RES_SKIP.has(k.toLowerCase())) continue
    try { res.setHeader(k, v) } catch {}
  }
  for (const [k, v] of Object.entries(extra || {})) {
    try { res.setHeader(k, v) } catch {}
  }
}

async function passthrough(req, res, body) {
  const controller = new AbortController()
  res.on('close', () => { if (!res.writableFinished) controller.abort() })
  try {
    const upstream = await fetch(UPSTREAM + req.url, {
      method: req.method,
      headers: forwardHeaders(req.headers, body),
      body: body && body.length ? body : undefined,
      signal: controller.signal,
      redirect: 'manual'
    })
    res.statusCode = upstream.status
    res.statusMessage = upstream.statusText
    copyHeaders(upstream, res)
    await pipeBody(upstream, res)
  } catch (err) {
    if (err && err.name === 'AbortError') { try { res.end() } catch {} return }
    logLine('passthrough error: ' + (err && err.message ? err.message : err))
    sendJson(res, 502, { error: { message: 'router upstream error: ' + (err && err.message ? err.message : err), type: 'proxy_error' } })
  }
}

// ---------------------------------------------------------------- chat routing

const ROUTED_PATHS = new Set(['/v1/chat/completions', '/v1/responses', '/chat/completions', '/responses'])

function wantsModelRewrite(urlPath) {
  return ROUTED_PATHS.has(urlPath.split('?')[0])
}

async function routeChat(req, res, body) {
  let payload
  try {
    payload = JSON.parse(body.toString('utf8'))
  } catch {
    await passthrough(req, res, body)
    return
  }

  const requested = typeof payload.model === 'string' ? payload.model : ''
  const auto = !requested || requested === 'auto' || requested === 'free' || requested === 'router'
  const list = candidates(auto ? '' : requested)
  if (!list.length) {
    sendJson(res, 503, { error: { message: 'router has no candidate models', type: 'router_error' } })
    return
  }

  const headers = forwardHeaders(req.headers, null)
  let lastStatus = 0
  let lastText = ''
  let tried = 0

  for (const model of list) {
    tried++
    const attemptBody = Buffer.from(JSON.stringify(Object.assign({}, payload, { model })))
    headers['content-length'] = String(attemptBody.length)
    let upstream
    try {
      upstream = await callUpstream(req.url, req.method, headers, attemptBody)
    } catch (err) {
      const aborted = err && err.name === 'AbortError'
      markFail(model, aborted ? 'timeout' : 'network', SHORT_COOLDOWN_SEC)
      lastStatus = 504
      lastText = aborted ? `no response within ${ATTEMPT_TIMEOUT_MS / 1000}s` : String(err && err.message ? err.message : err)
      logLine(`attempt ${tried} ${model}: ${lastText}`)
      continue
    }

    if (upstream.status >= 200 && upstream.status < 300) {
      markOk(model)
      res.statusCode = upstream.status
      res.statusMessage = upstream.statusText
      copyHeaders(upstream, res, {
        'x-router-model': model,
        'x-router-tries': String(tried),
        'x-router-requested': requested || 'auto'
      })
      if (tried > 1) logLine(`served by ${model} after ${tried} tries (asked for ${requested || 'auto'})`)
      await pipeBody(upstream, res)
      return
    }

    const kind = classify(upstream.status)
    let detail = ''
    try { detail = (await upstream.text()).slice(0, 400) } catch {}
    lastStatus = upstream.status
    lastText = detail

    if (kind === 'request') {
      // The payload is wrong, not the model. Hand the error back untouched.
      logLine(`request error ${upstream.status} from ${model}: ${detail.slice(0, 160)}`)
      res.statusCode = upstream.status
      res.statusMessage = upstream.statusText
      copyHeaders(upstream, res, { 'x-router-model': model, 'x-router-tries': String(tried) })
      res.end(detail)
      return
    }

    if (kind === 'auth') {
      logLine(`auth error from ${model}: ${detail.slice(0, 160)}`)
      res.statusCode = upstream.status
      copyHeaders(upstream, res, { 'x-router-model': model })
      res.end(detail)
      return
    }

    if (kind === 'quota' || kind === 'blocked') {
      // Prefer the server's own window over our guess. Without it we would
      // re-probe a 10-hour block every 5 minutes and burn a leg each time.
      const hinted = parseRetryAfter(upstream.headers.get('retry-after'))
      if (hinted) markFail(model, kind, hinted)
      else markFail(model, kind)
      if (hinted) logLine(`retry-after ${model}: ${hinted}s from upstream`)
    } else markFail(model, kind || `http${upstream.status}`, SHORT_COOLDOWN_SEC)
    logLine(`attempt ${tried} ${model}: ${upstream.status} ${kind || ''}`)
  }

  sendJson(res, lastStatus || 502, {
    error: {
      message: `router exhausted ${tried} model(s); last error: ${lastText || 'unknown'}`,
      type: 'router_exhausted'
    }
  })
}

// ---------------------------------------------------------------- probe mode

async function probeModel(model) {
  const started = Date.now()
  let state = 'ERR'
  let note = ''
  let status = 0
  try {
    const upstream = await callUpstream('/v1/chat/completions', 'POST', {
      'content-type': 'application/json',
      authorization: `Bearer ${SERVER_KEY}`,
      'accept-encoding': 'identity'
    }, Buffer.from(JSON.stringify({
      model,
      messages: [{ role: 'user', content: 'hi' }],
      max_tokens: 4,
      stream: false
    })))
    status = upstream.status
    const text = await upstream.text()
    if (status >= 200 && status < 300) {
      state = 'OK'
      markOk(model)
    } else if (/free usage limit/i.test(text)) {
      state = 'QUOTA'
      const hinted = parseRetryAfter(upstream.headers.get('retry-after'))
      if (hinted) markFail(model, 'quota', hinted)
      else markFail(model, 'quota')
      if (hinted) note = `retry-after ${hinted}s`
    } else {
      state = status === 429 ? 'QUOTA' : `HTTP${status}`
      const hinted = status === 429 ? parseRetryAfter(upstream.headers.get('retry-after')) : 0
      if (hinted) markFail(model, classify(status) || `http${status}`, hinted)
      else markFail(model, classify(status) || `http${status}`, SHORT_COOLDOWN_SEC)
    }
    if (!note) note = text.slice(0, 120).replace(/\s+/g, ' ')
  } catch (err) {
    note = String(err && err.message ? err.message : err)
    markFail(model, 'network', SHORT_COOLDOWN_SEC)
  }
  return { model, state, status, ms: Date.now() - started, note }
}

// A cold router otherwise pays the whole dead chain on the first real request.
// Only unverified models are probed, so a restart after a known-good run costs
// nothing and never spends quota on a model already serving traffic.
async function warmProbe() {
  const todo = ORDER.filter((id) => {
    const e = entry(id)
    return e.until <= Date.now() && !e.lastOk && !e.lastFail
  })
  if (!todo.length) return
  logLine(`warm probe: ${todo.length} unverified model(s)`)
  for (const model of todo) {
    const row = await probeModel(model)
    logLine(`warm probe ${model}: ${row.state} ${row.ms}ms`)
  }
  saveStateNow()
}

async function probe() {
  const json = process.argv.includes('--json')
  const rows = []
  for (const model of ORDER) {
    const row = await probeModel(model)
    rows.push(row)
  }
  saveStateNow()
  if (json) {
    process.stdout.write(JSON.stringify({ probedAt: new Date().toISOString(), models: rows }, null, 2) + '\n')
  } else {
    const ok = rows.filter((r) => r.state === 'OK').length
    process.stdout.write(`free model health (${ok}/${rows.length} open)\n`)
    for (const r of rows) {
      process.stdout.write(`  ${r.state.padEnd(6)} ${String(r.ms).padStart(6)}ms  ${r.model}\n`)
    }
    process.stdout.write(`state -> ${STATE_FILE}\n`)
  }
  // A blocked model is data, not a failure: the router's job is to route around it.
  return 0
}

// ---------------------------------------------------------------- server

function startServer() {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1')

    if (url.pathname === '/_router') { sendJson(res, 200, snapshot()); return }
    if (url.pathname === '/_router/reset') {
      health.clear()
      sticky = ''
      saveState()
      sendJson(res, 200, { ok: true, reset: true })
      return
    }

    const hasBody = req.method !== 'GET' && req.method !== 'HEAD'
    if (!hasBody || !wantsModelRewrite(url.pathname)) {
      passthrough(req, res, null).catch(() => {})
      return
    }

    readBody(req).then((body) => {
      if (res.destroyed) return
      routeChat(req, res, body).catch((err) => {
        logLine('route error: ' + (err && err.stack ? err.stack : err))
        sendJson(res, 500, { error: { message: 'router error: ' + (err && err.message ? err.message : err), type: 'router_error' } })
      })
    }).catch((err) => {
      sendJson(res, err && err.status ? err.status : 400, { error: { message: err.message, type: 'invalid_request_error' } })
    })
  })

  const idx = LISTEN.lastIndexOf(':')
  const host = idx >= 0 ? LISTEN.slice(0, idx) : '127.0.0.1'
  const port = Number.parseInt(idx >= 0 ? LISTEN.slice(idx + 1) : LISTEN, 10)

  server.on('error', (err) => {
    logLine('listen failed: ' + (err && err.message ? err.message : err))
    process.stderr.write(`router: cannot listen on ${LISTEN}: ${err && err.message ? err.message : err}\n`)
    process.exit(1)
  })

  server.listen(port, host, () => {
    const msg = `listening on http://${host}:${port} -> ${UPSTREAM} (models=${ORDER.length} cooldown=${COOLDOWN_SEC}s tries=${MAX_TRIES})`
    logLine(msg)
    process.stdout.write(msg + '\n')
    warmProbe().catch((err) => logLine('warm probe failed: ' + (err && err.message ? err.message : err)))
  })

  const shutdown = (signal) => {
    logLine(`${signal} - shutting down`)
    saveStateNow()
    server.close(() => process.exit(0))
    setTimeout(() => process.exit(0), 3000).unref()
  }
  process.on('SIGINT', () => shutdown('SIGINT'))
  process.on('SIGTERM', () => shutdown('SIGTERM'))
  process.on('uncaughtException', (err) => logLine('uncaught: ' + (err && err.stack ? err.stack : err)))
  process.on('unhandledRejection', (err) => logLine('unhandled rejection: ' + (err && err.stack ? err.stack : err)))
}

loadState()

if (process.argv.includes('--probe')) {
  probe().then((code) => process.exit(code)).catch((err) => {
    process.stderr.write('probe failed: ' + (err && err.message ? err.message : err) + '\n')
    process.exit(1)
  })
} else {
  startServer()
}
