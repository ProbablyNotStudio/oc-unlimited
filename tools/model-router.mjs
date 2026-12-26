// model-router.mjs - keep working when some free models are quota-blocked.
//
// The upstream free wall is one global leaky bucket keyed on the shared
// `public` credential: when it trips, EVERY free model answers 429 at once, on
// every egress, so failover alone cannot rescue the request. Within an open
// window this router re-sends a 429'd request to the next free model that is
// still serving. When the whole walk exhausts on quota failures, it fires
// `oc2api.ps1 warp-reset` (re-mints the WARP device identity the bucket keys
// on), drops its own quarantine windows, and walks the chain a second time
// before giving up. The client keeps asking for whatever it likes; the answer
// comes from a model that works.
//
// It learns from real traffic (no probing required) and remembers quarantine
// windows across restarts in oc-router-state.json.
//
//   node tools/model-router.mjs                 # serve on 127.0.0.1:8083
//   node tools/model-router.mjs --probe         # one-shot health table
//   node tools/model-router.mjs --probe --json  # machine readable
//
// Point a client at http://127.0.0.1:8083/v1 instead of :8090/v1. Responses
// carry x-router-model (who answered), x-router-tries, and x-router-reset
// (set to "done" when the answer came from the post-reset second pass).

import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'
import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const LISTEN = process.env.OC_ROUTER_LISTEN || '127.0.0.1:8083'
const UPSTREAM = (process.env.OC_ROUTER_UPSTREAM || 'http://127.0.0.1:8090').replace(/\/+$/, '')
const SERVER_KEY = process.env.OC_ROUTER_KEY || readServerKey()

// The gateway rotates WARP exits inside a single request and retires a burned
// exit itself, so a 429 that reaches this router already means the gateway has
// finished its own retries. The cooldown only has to cover the gap until the
// next exit is live, not the upstream's advertised window: trusting Retry-After
// (~10.8h, capped at 1h) hid models that were healthy again on a fresh /64.
const COOLDOWN_SEC = clampInt(process.env.OC_ROUTER_COOLDOWN_SEC, 90, 30, 86400)
const COOLDOWN_MAX_SEC = clampInt(process.env.OC_ROUTER_COOLDOWN_MAX_SEC, 180, COOLDOWN_SEC, 86400)
const SHORT_COOLDOWN_SEC = clampInt(process.env.OC_ROUTER_SHORT_COOLDOWN_SEC, 45, 5, 900)
// A 429 from the upstream free tier carries the real window: we measured
// Retry-After: 39026 on one exit and 39025 on two others, i.e. ~10.8 hours,
// identical across egress blocks because the counter is keyed on the shared
// `public` credential. Trusting that number turns a 300s guess into one wasted
// leg per model per window instead of one every five minutes.
//
// It is capped at three minutes by default, not at the full 10.8h, because a
// fresh WARP exit normally resets the bucket the header describes. Set
// OC_ROUTER_RETRY_AFTER_MAX_SEC up to 86400 to trust the header outright.
const RETRY_AFTER_MAX_SEC = clampInt(process.env.OC_ROUTER_RETRY_AFTER_MAX_SEC, 180, 60, 86400)
const ATTEMPT_TIMEOUT_MS = clampInt(process.env.OC_ROUTER_ATTEMPT_TIMEOUT_SEC, 120, 5, 900) * 1000
const MAX_BODY = clampInt(process.env.OC_ROUTER_MAX_BODY_BYTES, 32 * 1024 * 1024, 1024, 256 * 1024 * 1024)

const STATE_FILE = process.env.OC_ROUTER_STATE || path.join(process.cwd(), 'oc-router-state.json')
const LOG_FILE = process.env.OC_ROUTER_LOG || path.join(process.cwd(), 'oc-router.log')

// Identity reset: the escape hatch for the global free wall. OC_ROUTER_RESET=0
// turns it off. The default command is the repo's own warp-reset; tests and
// exotic setups override the whole command line and the model id is appended
// as the last argument when it is shell-safe. The timeout only stops WAITING —
// the child is never killed, because a registration reset interrupted
// mid-flight could strand the WARP client; warp-reset bounds itself.
const RESET_ENABLED = process.env.OC_ROUTER_RESET !== '0'
const RESET_TIMEOUT_SEC = clampInt(process.env.OC_ROUTER_RESET_TIMEOUT_SEC, 120, 30, 300)
const RESET_MIN_GAP_SEC = clampInt(process.env.OC_ROUTER_RESET_MIN_GAP_SEC, 60, 10, 600)
const RESET_CMD_BASE = process.env.OC_ROUTER_RESET_CMD ||
  `powershell -NoProfile -ExecutionPolicy Bypass -File "${path.join(import.meta.dirname, '..', 'oc2api.ps1')}" warp-reset`

// Preference order: strongest coding models first, cheap/fast ones last. Only
// used to break ties between models that are equally available.
const DEFAULT_CHAIN = [
  'deepseek-v4.1-flash-free',
  'mimo-v2.6-flash-free',
  'big-pickle',
  'nemotron-3.5-super-vl-free',
  'seaglass-alpha-free',
  'muse-ember-1.1-free',
  'subq-savant-1.4-free',
  'flint-v1.1-free',
  'iceman-free',
  'nemotron-3.5-lightning-free',
  'hy4-flash-free'
]
const CHAIN = (process.env.OC_ROUTER_CHAIN || '')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean)
// models.txt is the shared free-model list reconciled with the live gateway by
// models-sync. Reading it here keeps failover from walking into models the
// gateway no longer exposes (a 400 protocol error ends the whole chain).
const LIST_FILE = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'models.txt')
function readModelList() {
  try {
    const list = fs.readFileSync(LIST_FILE, 'utf8')
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter((s) => s && !s.startsWith('#'))
    if (list.length) return list
  } catch {}
  return DEFAULT_CHAIN
}
let ORDER = CHAIN.length ? CHAIN : readModelList()

// A cold start may have to walk past every exhausted model in the chain before
// it finds an open one, so the default budget covers the whole list. Derive it
// from the chain so adding a model can never silently drop one from failover;
// an explicit OC_ROUTER_MAX_TRIES may still cap it below the chain length.
let MAX_TRIES = clampInt(process.env.OC_ROUTER_MAX_TRIES, ORDER.length, 1, ORDER.length)

// models-sync rewrites models.txt while this process may be running. Reload on
// change so a retired id can never be retried until someone restarts the router.
let listStamp = CHAIN.length ? 0 : listFileStamp()

function listFileStamp() {
  try { return fs.statSync(LIST_FILE).mtimeMs } catch { return 0 }
}

function refreshOrder() {
  if (CHAIN.length) return
  const stamp = listFileStamp()
  if (!stamp || stamp === listStamp) return
  listStamp = stamp
  const list = readModelList()
  if (!list.length) return
  ORDER = list
  MAX_TRIES = clampInt(process.env.OC_ROUTER_MAX_TRIES, ORDER.length, 1, ORDER.length)
  logLine(`model list reloaded from models.txt (${ORDER.length} models)`)
}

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
    // Cooldowns written by an older build (or the upstream Retry-After) can be
    // an hour long. Clamp them on load so one stale stamp cannot hide a model
    // that the gateway has already restored on another exit.
    const cap = Date.now() + COOLDOWN_MAX_SEC * 1000
    sticky = typeof raw.sticky === 'string' ? raw.sticky : ''
    for (const [id, e] of Object.entries(raw.models || {})) {
      // Drop entries for models that left the chain. Their stale cooldowns
      // otherwise hide a model that may be healthy again after a sync.
      if (!ORDER.includes(id)) { delete raw.models[id]; dirty = true; continue }
      health.set(id, {
        fails: Number(e.fails) || 0,
        until: Math.min(Number(e.until) || 0, cap),
        lastOk: Number(e.lastOk) || 0,
        lastFail: Number(e.lastFail) || 0,
        lastKind: typeof e.lastKind === 'string' ? e.lastKind : ''
      })
    }
    if (sticky && !ORDER.includes(sticky)) { sticky = ''; dirty = true }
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
    // Every model is quarantined. The gateway rotates WARP exits inside each
    // attempt and retires a burned one, so a stamped 429 describes an old /64,
    // not the model. Walking the whole chain once is what turns "router
    // exhausted 1 model(s)" into an answer; probing a single dead model on
    // every request just fails the same way for the whole cooldown.
    shut.sort((a, b) => entry(a).until - entry(b).until)
    for (const id of shut) out.push(id)
    logLine('every model is quarantined; failing open across ' + out.length + ' model(s)')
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
  return { ok: true, listen: LISTEN, upstream: UPSTREAM, sticky, models, reset: Object.assign({}, RESET_STATE) }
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

// ---------------------------------------------------------------- identity reset

const RESET_STATE = { enabled: RESET_ENABLED, lastAt: 0, lastResult: 'never', attempts: 0, refused: 0 }
let resetInFlight = null

async function doIdentityReset(model) {
  // The model id reaches a shell command line, so only pass ids that cannot
  // carry metacharacters; an unsafe or auto ask passes no argument at all,
  // which warp-reset treats as "reset, skip the probe".
  const arg = model ? ` ${model}` : ''
  const child = spawn(RESET_CMD_BASE + arg, { shell: true, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })
  let out = ''
  child.stdout.on('data', (c) => { out += c.toString() })
  child.stderr.on('data', (c) => { out += c.toString() })
  let stoppedWaiting = false
  const outcome = await new Promise((resolve) => {
    const timer = setTimeout(() => {
      stoppedWaiting = true
      resolve('failed')
    }, RESET_TIMEOUT_SEC * 1000)
    if (timer.unref) timer.unref()
    child.on('error', () => { clearTimeout(timer); resolve('failed') })
    child.on('close', (code) => {
      clearTimeout(timer)
      if (stoppedWaiting) return
      resolve(code === 0 ? 'done' : code === 3 ? 'refused' : 'failed')
    })
  })
  RESET_STATE.lastResult = outcome
  const tail = out.trim().split('\n').filter(Boolean).pop() || ''
  logLine(`identity reset${arg}: ${outcome}` +
    (stoppedWaiting ? ` (stopped waiting after ${RESET_TIMEOUT_SEC}s; child still running)` : '') +
    (tail ? ` — ${tail.slice(0, 160)}` : ''))
  return outcome
}

// Single flight: concurrent callers join the running reset. Once one reset
// starts, the min-gap window suppresses further spawns until it elapses.
function runIdentityReset(model) {
  if (!RESET_ENABLED) return Promise.resolve('skipped')
  if (resetInFlight) return resetInFlight
  if (Date.now() - RESET_STATE.lastAt < RESET_MIN_GAP_SEC * 1000) {
    RESET_STATE.refused += 1
    RESET_STATE.lastResult = 'refused'
    logLine(`identity reset suppressed (min gap ${RESET_MIN_GAP_SEC}s)`)
    return Promise.resolve('refused')
  }
  RESET_STATE.lastAt = Date.now()
  RESET_STATE.attempts += 1
  resetInFlight = doIdentityReset(model).finally(() => { resetInFlight = null })
  return resetInFlight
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

// Upstream rejects a replayed reasoning reference once the connection or model
// that minted it is gone ("Responses continuation requires its original
// connection and model"). The reference is optional history, so retry once
// without it instead of failing the turn.
function isStaleContinuation(text) {
  if (!text) return false
  if (/Responses continuation requires its original connection/i.test(text)) return true
  return /reasoning (?:item|reference)/i.test(text) && /(?:not found|expir|does not exist|no longer)/i.test(text)
}

function stripStaleReasoning(payload) {
  const out = Object.assign({}, payload)
  let changed = false
  if (Array.isArray(out.messages)) {
    let hit = false
    out.messages = out.messages.map((m) => {
      if (!m || typeof m !== 'object' || !('reasoning_details' in m)) return m
      const copy = Object.assign({}, m)
      delete copy.reasoning_details
      hit = true
      return copy
    })
    if (hit) changed = true
  }
  if (Array.isArray(out.input)) {
    const kept = out.input.filter((item) => !(item && typeof item === 'object' && item.type === 'reasoning'))
    if (kept.length !== out.input.length) { out.input = kept; changed = true }
  }
  if ('previous_response_id' in out) { delete out.previous_response_id; changed = true }
  return { payload: out, changed }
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

  const headers = forwardHeaders(req.headers, null)
  let lastStatus = 0
  let lastText = ''
  let tried = 0
  let sawQuota = false
  let didReset = false

  for (let pass = 0; pass < 2; pass++) {
    const list = candidates(auto ? '' : requested)
    if (!list.length) {
      sendJson(res, 503, { error: { message: 'router has no candidate models', type: 'router_error' } })
      return
    }

    for (const model of list) {
      tried++
      let attemptPayload = Object.assign({}, payload, { model })
      let upstream = null
      let detail = ''
      for (let leg = 0; leg < 2; leg++) {
        const attemptBody = Buffer.from(JSON.stringify(attemptPayload))
        headers['content-length'] = String(attemptBody.length)
        upstream = null
        try {
          upstream = await callUpstream(req.url, req.method, headers, attemptBody)
        } catch (err) {
          const aborted = err && err.name === 'AbortError'
          markFail(model, aborted ? 'timeout' : 'network', SHORT_COOLDOWN_SEC)
          lastStatus = 504
          lastText = aborted ? `no response within ${ATTEMPT_TIMEOUT_MS / 1000}s` : String(err && err.message ? err.message : err)
          logLine(`attempt ${tried} ${model}: ${lastText}`)
          break
        }
        if (upstream.status >= 200 && upstream.status < 300) break
        try { detail = (await upstream.text()).slice(0, 400) } catch {}
        if (leg === 0 && upstream.status === 400 && isStaleContinuation(detail)) {
          const stripped = stripStaleReasoning(attemptPayload)
          if (stripped.changed) {
            logLine(`retrying ${model} without stale reasoning references: ${detail.slice(0, 120)}`)
            attemptPayload = stripped.payload
            upstream = null
            continue
          }
        }
        break
      }
      if (!upstream) continue

      if (upstream.status >= 200 && upstream.status < 300) {
        markOk(model)
        res.statusCode = upstream.status
        res.statusMessage = upstream.statusText
        const extra = {
          'x-router-model': model,
          'x-router-tries': String(tried),
          'x-router-requested': requested || 'auto'
        }
        if (didReset) extra['x-router-reset'] = 'done'
        copyHeaders(upstream, res, extra)
        if (tried > 1) logLine(`served by ${model} after ${tried} tries (asked for ${requested || 'auto'}${didReset ? ', post-reset' : ''})`)
        await pipeBody(upstream, res)
        return
      }

      const kind = classify(upstream.status)
      lastStatus = upstream.status
      lastText = detail

      if (kind === 'request') {
        // A retired id left in the chain is a model problem, not a payload
        // problem: the same request already answers on another model. Cool it
        // and keep walking instead of bricking the client until a restart.
        if (upstream.status === 404 && /not found in the upstream model catalog|model_not_found/i.test(detail)) {
          markFail(model, 'missing', COOLDOWN_MAX_SEC)
          logLine(`missing model ${model}: ${detail.slice(0, 160)}`)
          continue
        }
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
        if (kind === 'quota') sawQuota = true
        const hinted = parseRetryAfter(upstream.headers.get('retry-after'))
        if (hinted) markFail(model, kind, hinted)
        else markFail(model, kind)
        if (hinted) logLine(`retry-after ${model}: ${hinted}s from upstream`)
      } else markFail(model, kind || `http${upstream.status}`, SHORT_COOLDOWN_SEC)
      logLine(`attempt ${tried} ${model}: ${upstream.status} ${kind || ''}`)
    }

    // The walk exhausted on at least one quota failure. If the whole wall is
    // the global free bucket, no model can serve: re-mint the identity once,
    // drop the (now stale) quarantine windows, and walk the chain again. A
    // refusal or failed reset falls through to the honest error below.
    if (pass === 0 && sawQuota) {
      const resetModel = !auto && /^[\w.-]+$/.test(requested) ? requested : ''
      const result = await runIdentityReset(resetModel)
      if (result === 'done') {
        for (const e of health.values()) e.until = 0
        saveState()
        didReset = true
        continue
      }
    }
    break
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
  refreshOrder()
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
    refreshOrder()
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
