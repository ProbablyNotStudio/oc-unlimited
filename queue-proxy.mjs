import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'

const LISTEN = process.env.OC_QUEUE_LISTEN || '127.0.0.1:8082'
const UPSTREAM = (process.env.OC_QUEUE_UPSTREAM || 'http://127.0.0.1:8080').replace(/\/+$/, '')
const CONCURRENCY = clampInt(process.env.OC_QUEUE_CONCURRENCY, 4, 1, 64)
const MAX_DEPTH = clampInt(process.env.OC_QUEUE_MAX_DEPTH, 32, 1, 4096)
const MAX_BODY = clampInt(process.env.OC_QUEUE_MAX_BODY_BYTES, 32 * 1024 * 1024, 1024, 256 * 1024 * 1024)
const UPSTREAM_TIMEOUT_MS = clampInt(process.env.OC_QUEUE_UPSTREAM_TIMEOUT_MS, 300000, 5000, 3600000)

const LOG_FILE = process.env.OC_QUEUE_LOG || path.join(process.cwd(), 'oc-queue.log')
try { if (fs.statSync(LOG_FILE).size > 2 * 1024 * 1024) fs.renameSync(LOG_FILE, LOG_FILE + '.1') } catch {}
function logLine(message) {
  try { fs.appendFileSync(LOG_FILE, `[${new Date().toISOString()}] ${message}\n`) } catch {}
}
process.on('uncaughtException', (err) => logLine('uncaught: ' + (err && err.stack ? err.stack : err)))
process.on('unhandledRejection', (err) => logLine('unhandled rejection: ' + (err && err.stack ? err.stack : err)))

const startedAt = Date.now()
const queue = []
let reading = 0
const stats = { active: 0, peakQueued: 0, completed: 0, failed: 0, rejected: 0 }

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

function snapshot() {
  return {
    ok: true,
    listen: LISTEN,
    upstream: UPSTREAM,
    concurrency: CONCURRENCY,
    maxDepth: MAX_DEPTH,
    active: stats.active,
    queued: queue.length,
    peakQueued: stats.peakQueued,
    completed: stats.completed,
    failed: stats.failed,
    rejected: stats.rejected,
    uptimeSec: Math.round((Date.now() - startedAt) / 1000)
  }
}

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
    out[k] = v
  }
  if (body && body.length) out['content-length'] = String(body.length)
  out['accept-encoding'] = 'identity'
  return out
}

async function proxy(req, res, body) {
  const controller = new AbortController()
  res.on('close', () => { if (!res.writableFinished) controller.abort() })
  // A stalled upstream must not hold a concurrency slot forever. Without this
  // timer, four hung fetches wedge every /v1 request at CONCURRENCY=4.
  const timeout = setTimeout(() => controller.abort(), UPSTREAM_TIMEOUT_MS)
  timeout.unref?.()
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
    for (const [k, v] of upstream.headers) {
      if (RES_SKIP.has(k.toLowerCase())) continue
      try { res.setHeader(k, v) } catch {}
    }
    if (!upstream.body) { res.end(); return }
    const reader = upstream.body.getReader()
    for (;;) {
      const { done, value } = await reader.read()
      if (done) break
      if (res.destroyed) { reader.cancel().catch(() => {}); return }
      // Respect socket backpressure; without this a slow client makes the
      // proxy buffer the whole upstream stream in memory.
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
  } catch (err) {
    if (err && err.name === 'AbortError') { try { res.end() } catch {} return }
    logLine('upstream error: ' + (err && err.message ? err.message : err))
    sendJson(res, 502, { error: { message: 'queue upstream error: ' + (err && err.message ? err.message : err), type: 'proxy_error' } })
  } finally {
    clearTimeout(timeout)
  }
}

async function run(job) {
  try {
    await proxy(job.req, job.res, job.body)
    stats.completed++
  } catch {
    stats.failed++
  }
}

function pump() {
  while (stats.active < CONCURRENCY && queue.length > 0) {
    const job = queue.shift()
    // A client that left while queued must not consume a slot.
    if (job.res.destroyed || job.res.writableEnded) continue
    stats.active++
    run(job).finally(() => { stats.active--; pump() })
  }
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url || '/', 'http://127.0.0.1')
  if (url.pathname === '/_queue') { sendJson(res, 200, snapshot()); return }

  const queued = req.method !== 'GET' && req.method !== 'HEAD' && url.pathname.startsWith('/v1/')
  if (!queued) { proxy(req, res, null).catch(() => {}); return }

  // Refuse before reading: a full queue used to accept up to MAX_BODY per
  // request first, so an overflow burst buffered MAX_DEPTH x 32 MB.
  if (queue.length + reading >= MAX_DEPTH) {
    stats.rejected++
    sendJson(res, 429, { error: { message: `queue full (depth ${MAX_DEPTH}); retry shortly`, type: 'rate_limit_error' } })
    req.resume()
    return
  }
  reading++
  readBody(req).then((body) => {
    reading--
    if (res.destroyed) return
    queue.push({ req, res, body })
    stats.peakQueued = Math.max(stats.peakQueued, queue.length)
    pump()
  }).catch((err) => {
    reading--
    sendJson(res, err && err.status ? err.status : 400, { error: { message: err.message, type: 'invalid_request_error' } })
  })
})

function shutdown(signal) {
  logLine(`${signal} - draining (active=${stats.active} queued=${queue.length})`)
  server.close(() => process.exit(0))
  setTimeout(() => process.exit(0), 5000).unref()
}

process.on('SIGINT', () => shutdown('SIGINT'))
process.on('SIGTERM', () => shutdown('SIGTERM'))

const idx = LISTEN.lastIndexOf(':')
const host = idx >= 0 ? LISTEN.slice(0, idx) : '127.0.0.1'
const port = Number.parseInt(idx >= 0 ? LISTEN.slice(idx + 1) : LISTEN, 10)
server.on('error', (err) => {
  logLine(`listen error: ${err && err.stack ? err.stack : err}`)
  process.exit(1)
})
server.listen(port, host, () => {
  logLine(`listening on http://${host}:${port} -> ${UPSTREAM} (concurrency=${CONCURRENCY} maxDepth=${MAX_DEPTH})`)
})
