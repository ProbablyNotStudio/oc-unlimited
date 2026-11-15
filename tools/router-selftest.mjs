// router-selftest.mjs - proves the free-model router routes around quota.
//
// Runs entirely against a local stub upstream: no real quota is spent and no
// network is touched. The stub answers 429 for a configurable blocklist and a
// normal completion for everything else, so every assertion here is about the
// router's own behaviour.
//
//   node tools/router-selftest.mjs

import http from 'node:http'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'

const BLOCKED = new Set(['alpha-free', 'beta-free', 'gamma-free'])
const OPEN = ['delta-free', 'epsilon-free']
const CHAIN = [...BLOCKED, ...OPEN].join(',')
// Deliberately different from the router's own default cooldown (passed as
// OC_ROUTER_COOLDOWN_SEC=120 below) so a cooldown that matches this value
// proves the router trusted the header instead of its own backoff.
const RETRY_AFTER_SEC = 900

let pass = 0
let fail = 0
const failures = []

function ok(name, detail) {
  pass++
  process.stdout.write(`  ok   ${name}${detail ? ' (' + detail + ')' : ''}\n`)
}

function bad(name, detail) {
  fail++
  failures.push(name + (detail ? ': ' + detail : ''))
  process.stdout.write(`  FAIL ${name}${detail ? ' (' + detail + ')' : ''}\n`)
}

function check(name, cond, detail) {
  if (cond) ok(name, detail)
  else bad(name, detail)
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms))
}

async function waitFor(fn, timeoutMs, label) {
  const deadline = Date.now() + timeoutMs
  for (;;) {
    try {
      const v = await fn()
      if (v) return v
    } catch {}
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`)
    await sleep(150)
  }
}

function freePort() {
  return new Promise((resolve, reject) => {
    const s = http.createServer()
    s.on('error', reject)
    s.listen(0, '127.0.0.1', () => {
      const p = s.address().port
      s.close(() => resolve(p))
    })
  })
}

function readBody(req) {
  return new Promise((resolve) => {
    const chunks = []
    req.on('data', (c) => chunks.push(c))
    req.on('end', () => resolve(Buffer.concat(chunks)))
  })
}

// ---------------------------------------------------------------- stub upstream

function startStub(port) {
  const seen = []
  const server = http.createServer(async (req, res) => {
    if (req.method === 'GET' && req.url.startsWith('/v1/models')) {
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ object: 'list', data: [...BLOCKED, ...OPEN].map((id) => ({ id })) }))
      return
    }
    const body = await readBody(req)
    let model = ''
    try { model = JSON.parse(body.toString('utf8')).model || '' } catch {}
    seen.push(model)

    if (BLOCKED.has(model)) {
      // Real upstreams send the window with the 429 (we measured 39026s). The
      // stub sends a short one so the test can tell it apart from the router's
      // own 120s default cooldown.
      res.writeHead(429, {
        'content-type': 'application/json',
        'retry-after': String(RETRY_AFTER_SEC)
      })
      res.end(JSON.stringify({
        error: { message: 'Free usage limit reached. Free models work in OpenCode (https://opencode.ai)', type: 'upstream_error' }
      }))
      return
    }
    if (model === 'delta-free' && /BADPAYLOAD/.test(body.toString('utf8'))) {
      res.writeHead(400, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ error: { message: 'messages: expected an array', type: 'invalid_request_error' } }))
      return
    }
    if (model === 'delta-free' && /STREAMME/.test(body.toString('utf8'))) {
      res.writeHead(200, { 'content-type': 'text/event-stream' })
      res.write('data: {"choices":[{"delta":{"content":"he"}}]}\n\n')
      res.write('data: {"choices":[{"delta":{"content":"llo"}}]}\n\n')
      res.end('data: [DONE]\n\n')
      return
    }
    res.writeHead(200, { 'content-type': 'application/json' })
    res.end(JSON.stringify({
      id: 'stub-1',
      object: 'chat.completion',
      model,
      choices: [{ index: 0, message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }],
      usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 }
    }))
  })
  return new Promise((resolve, reject) => {
    server.on('error', reject)
    server.listen(port, '127.0.0.1', () => resolve({ server, seen }))
  })
}

// A stub that rejects everything, to prove the fail-open path terminates.
function startDeadStub(port) {
  const seen = []
  const server = http.createServer(async (req, res) => {
    if (req.method === 'GET' && req.url.startsWith('/v1/models')) {
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ object: 'list', data: [...BLOCKED, ...OPEN].map((id) => ({ id })) }))
      return
    }
    const body = await readBody(req)
    let model = ''
    try { model = JSON.parse(body.toString('utf8')).model || '' } catch {}
    seen.push(model)
    res.writeHead(429, { 'content-type': 'application/json' })
    res.end(JSON.stringify({
      error: { message: 'Free usage limit reached. Free models work in OpenCode (https://opencode.ai)', type: 'upstream_error' }
    }))
  })
  return new Promise((resolve, reject) => {
    server.on('error', reject)
    server.listen(port, '127.0.0.1', () => resolve({ server, seen }))
  })
}

// ---------------------------------------------------------------- router child
function startRouter(upstreamPort, routerPort, stateFile) {
  const child = spawn(process.execPath, [path.join(import.meta.dirname, 'model-router.mjs')], {
    cwd: import.meta.dirname,
    env: Object.assign({}, process.env, {
      OC_ROUTER_LISTEN: `127.0.0.1:${routerPort}`,
      OC_ROUTER_UPSTREAM: `http://127.0.0.1:${upstreamPort}`,
      OC_ROUTER_KEY: 'selftest-key',
      OC_ROUTER_CHAIN: CHAIN,
      OC_ROUTER_STATE: stateFile,
      OC_ROUTER_LOG: stateFile + '.log',
      OC_ROUTER_COOLDOWN_SEC: '120',
      OC_ROUTER_MAX_TRIES: '6',
      OC_ROUTER_ATTEMPT_TIMEOUT_SEC: '20'
    }),
    stdio: ['ignore', 'pipe', 'pipe']
  })
  let out = ''
  child.stdout.on('data', (c) => { out += c.toString() })
  child.stderr.on('data', (c) => { out += c.toString() })
  child.getOutput = () => out
  return child
}

function post(port, body, headers) {
  return fetch(`http://127.0.0.1:${port}/v1/chat/completions`, {
    method: 'POST',
    headers: Object.assign({ 'content-type': 'application/json', authorization: 'Bearer selftest-key' }, headers || {}),
    body: JSON.stringify(body)
  })
}

function getJson(port, urlPath) {
  return fetch(`http://127.0.0.1:${port}${urlPath}`).then((r) => r.json())
}

// ---------------------------------------------------------------- tests

async function main() {
  const upstreamPort = await freePort()
  const routerPort = await freePort()
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'oc-router-selftest-'))
  const stateFile = path.join(tmp, 'state.json')

  const stub = await startStub(upstreamPort)
  const router = startRouter(upstreamPort, routerPort, stateFile)

  try {
    process.stdout.write('router selftest\n')
    await waitFor(() => getJson(routerPort, '/_router').catch(() => null), 20000, 'router listen')

    // Startup warm probe must already have learned the blocklist from the stub.
    await waitFor(async () => {
      const snap = await getJson(routerPort, '/_router')
      const cooling = snap.models.filter((m) => m.state === 'cooling').length
      return cooling >= BLOCKED.size ? snap : null
    }, 20000, 'warm probe quarantine')

    const snap = await getJson(routerPort, '/_router')
    check('warm probe quarantines the blocked models',
      snap.models.filter((m) => m.state === 'cooling').length === BLOCKED.size,
      `${snap.models.filter((m) => m.state === 'cooling').length}/${BLOCKED.size} cooling`)
    check('warm probe leaves open models available',
      snap.models.filter((m) => m.state === 'open').length === OPEN.length,
      `${snap.models.filter((m) => m.state === 'open').length}/${OPEN.length} open`)

    // The upstream 429 carried retry-after: 900. A cooldown near 900 proves the
    // router honoured it; 120 would mean it fell back to its own backoff and
    // would re-probe a 10-hour block every two minutes.
    const coolingNow = snap.models.filter((m) => m.state === 'cooling')
    check('retry-after header sets the cooldown window',
      coolingNow.length === BLOCKED.size && coolingNow.every((m) => m.cooldownLeftSec > 120 && m.cooldownLeftSec <= RETRY_AFTER_SEC),
      coolingNow.map((m) => `${m.id}=${m.cooldownLeftSec}s`).join(' '))

    // 1. Asking for a blocked model still gets an answer.
    let res = await post(routerPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
    let body = await res.json()
    check('blocked model request succeeds', res.status === 200, `status=${res.status}`)
    check('answer comes from an open model', OPEN.includes(body.model), `served by ${body.model}`)
    check('x-router-model reports the serving model', res.headers.get('x-router-model') === body.model,
      `header=${res.headers.get('x-router-model')}`)
    check('x-router-requested preserves the ask', res.headers.get('x-router-requested') === 'alpha-free',
      `header=${res.headers.get('x-router-requested')}`)

    // 2. Quarantine survives a second ask for the same dead model.
    const seenBefore = stub.seen.length
    res = await post(routerPort, { model: 'beta-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
    check('second blocked ask succeeds too', res.status === 200, `status=${res.status}`)
    const retried = stub.seen.slice(seenBefore)
    check('a cooling model is not retried', !retried.includes('beta-free'), `legs=${retried.join(',')}`)

    // 3. auto picks an open model.
    res = await post(routerPort, { model: 'auto', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
    body = await res.json()
    check('auto routes to an open model', res.status === 200 && OPEN.includes(body.model), `served by ${body.model}`)

    // 4. A request-level 400 is passed through, not retried.
    const seenBefore400 = stub.seen.length
    res = await post(routerPort, { model: 'delta-free', messages: 'BADPAYLOAD', max_tokens: 4 })
    const text400 = await res.text()
    check('request error passes through untouched', res.status === 400, `status=${res.status}`)
    check('request error body is the upstream body', /expected an array/.test(text400), text400.slice(0, 60))
    check('request error is not retried across models', stub.seen.length - seenBefore400 === 1,
      `legs=${stub.seen.length - seenBefore400}`)

    // 5. Streaming is relayed byte for byte.
    res = await post(routerPort, { model: 'delta-free', messages: [{ role: 'user', content: 'STREAMME' }], max_tokens: 4 })
    const streamText = await res.text()
    check('stream keeps event-stream content type',
      (res.headers.get('content-type') || '').includes('text/event-stream'),
      `content-type=${res.headers.get('content-type')}`)
    check('stream relays every chunk and the terminator',
      /"he"/.test(streamText) && /"llo"/.test(streamText) && /\[DONE\]/.test(streamText),
      `${streamText.split('data:').length - 1} data frames`)

    // 6. Non-chat routes pass straight through.
    res = await fetch(`http://127.0.0.1:${routerPort}/v1/models`)
    const models = await res.json()
    check('GET /v1/models passes through', res.status === 200 && Array.isArray(models.data) && models.data.length === 5,
      `status=${res.status} count=${models.data ? models.data.length : 'n/a'}`)

    // 7. Everything quarantined fails open: one attempt, then a clear error.
    await fetch(`http://127.0.0.1:${routerPort}/_router/reset`)
    const beforeFailOpen = (await getJson(routerPort, '/_router')).models.filter((m) => m.state === 'cooling').length
    check('reset clears quarantine', beforeFailOpen === 0, `${beforeFailOpen} cooling after reset`)
    const seenBeforeFailOpen = stub.seen.length
    res = await post(routerPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
    check('cold reset still serves the request', res.status === 200, `status=${res.status}`)
    const failOpenLegs = stub.seen.length - seenBeforeFailOpen
    check('cold reset walks the chain once', failOpenLegs >= 1 && failOpenLegs <= CHAIN.split(',').length,
      `legs=${failOpenLegs}`)

    // 8. State file is written so a restart keeps what it learned.
    const written = fs.existsSync(stateFile)
    check('quarantine state persists to disk', written, written ? stateFile : 'missing')
    if (written) {
      const parsed = JSON.parse(fs.readFileSync(stateFile, 'utf8'))
      const cooling = Object.values(parsed.models || {}).filter((m) => m.until > Date.now()).length
      check('persisted state carries live cooldowns', cooling >= 1, `${cooling} cooling in file`)
    }

    check('no unhandled crash in router output', !/uncaught|unhandled rejection/.test(router.getOutput()),
      router.getOutput().split('\n').filter(Boolean).slice(-1)[0] || 'clean')

    // 9. When every model is blocked, the router fails open once and reports a
    //    clear exhaustion error instead of hanging or looping.
    const deadPort = await freePort()
    const deadStub = await startDeadStub(deadPort)
    const deadRouterPort = await freePort()
    const deadRouter = startRouter(deadPort, deadRouterPort, path.join(tmp, 'state-dead.json'))
    try {
      await waitFor(() => getJson(deadRouterPort, '/_router').catch(() => null), 20000, 'dead router listen')
      await waitFor(async () => {
        const s = await getJson(deadRouterPort, '/_router')
        return s.models.every((m) => m.state === 'cooling') ? s : null
      }, 30000, 'all models quarantined')
      const legsBefore = deadStub.seen.length
      const started = Date.now()
      res = await post(deadRouterPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
      const deadBody = await res.json()
      check('all-blocked request fails open exactly once', deadStub.seen.length - legsBefore === 1,
        `legs=${deadStub.seen.length - legsBefore}`)
      check('all-blocked reports router_exhausted', deadBody && deadBody.error && deadBody.error.type === 'router_exhausted',
        deadBody && deadBody.error ? deadBody.error.type : 'no error body')
      check('all-blocked returns promptly', Date.now() - started < 15000, `${Date.now() - started}ms`)
    } finally {
      try { deadRouter.kill() } catch {}
      try { deadStub.server.close() } catch {}
    }
  } catch (err) {
    bad('selftest run', err && err.message ? err.message : String(err))
  } finally {
    try { router.kill() } catch {}
    try { stub.server.close() } catch {}
    try { fs.rmSync(tmp, { recursive: true, force: true }) } catch {}
  }

  process.stdout.write(`\n${pass} passed, ${fail} failed\n`)
  if (fail) {
    for (const f of failures) process.stdout.write(`  - ${f}\n`)
    process.exit(1)
  }
  process.exit(0)
}

main().catch((err) => {
  process.stderr.write('selftest crashed: ' + (err && err.stack ? err.stack : err) + '\n')
  process.exit(1)
})
