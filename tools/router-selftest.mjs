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
import { fileURLToPath } from 'node:url'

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
    if (model === 'delta-free' && /RETIRED/.test(body.toString('utf8'))) {
      res.writeHead(404, { 'content-type': 'application/json' })
      res.end(JSON.stringify({
        error: { message: 'model "retired-free" was not found in the upstream model catalog', code: 'model_not_found' }
      }))
      return
    }
    if (model === 'delta-free' && /BADPAYLOAD/.test(body.toString('utf8'))) {
      res.writeHead(400, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ error: { message: 'messages: expected an array', type: 'invalid_request_error' } }))
      return
    }
    if (model === 'delta-free' && /STALE_REF/.test(body.toString('utf8')) && /"reasoning_details"/.test(body.toString('utf8'))) {
      res.writeHead(400, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ error: { message: 'Responses continuation requires its original connection and model', type: 'invalid_request_error' } }))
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

// A stub where the whole chain is quota-walled until the reset stub touches
// the unlock file. This is the "one global bucket on the shared credential"
// shape: no model serves, so failover alone cannot rescue the request.
function startUnlockStub(port, unlockFile) {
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
    if (!fs.existsSync(unlockFile)) {
      res.writeHead(429, {
        'content-type': 'application/json',
        'retry-after': String(RETRY_AFTER_SEC)
      })
      res.end(JSON.stringify({
        error: { message: 'Free usage limit reached. Free models work in OpenCode (https://opencode.ai)', type: 'upstream_error' }
      }))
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

// A 403-only upstream: every model "blocked", never "quota". The identity
// reset must not fire for this shape.
function startForbiddenStub(port) {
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
    res.writeHead(403, { 'content-type': 'application/json' })
    res.end(JSON.stringify({
      error: { message: 'blocked by policy', type: 'upstream_error' }
    }))
  })
  return new Promise((resolve, reject) => {
    server.on('error', reject)
    server.listen(port, '127.0.0.1', () => resolve({ server, seen }))
  })
}

// Test double for oc2api.ps1 warp-reset. One invocation appends one line to
// RESET_LOG. RESET_STUB_MODE picks the outcome: ok = exit 0 + touch argv[2],
// refuse = exit 3 (the outcome-cap refusal), fail = exit 2 (broken child).
function writeResetStub(dir) {
  const stubPath = path.join(dir, 'reset-stub.mjs')
  const logPath = path.join(dir, 'reset-log.txt')
  fs.writeFileSync(stubPath, [
    "import fs from 'node:fs'",
    "const unlock = process.argv[2] || ''",
    "fs.appendFileSync(process.env.RESET_LOG, 'invoked ' + process.argv.slice(2).join(' ') + '\\n')",
    "const mode = process.env.RESET_STUB_MODE || 'ok'",
    "if (mode === 'ok') {",
    "  if (unlock) fs.writeFileSync(unlock, 'unlocked')",
    '  process.exit(0)',
    '}',
    "process.exit(mode === 'refuse' ? 3 : 2)",
    ''
  ].join('\n'))
  return { stubPath, logPath }
}

function countResetInvocations(logPath) {
  try {
    return fs.readFileSync(logPath, 'utf8').split('\n').filter((l) => l.startsWith('invoked')).length
  } catch {
    return 0
  }
}

// ---------------------------------------------------------------- router child
function startRouter(upstreamPort, routerPort, stateFile, extraEnv) {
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
    }, extraEnv || {}),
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
  // The main router gets a recording reset double so case (f) can prove the
  // existing scenarios never trigger an identity reset. Its unlock file is
  // never touched because the reset must never fire below.
  const mainReset = writeResetStub(tmp)
  const router = startRouter(upstreamPort, routerPort, stateFile, {
    OC_ROUTER_RESET_CMD: `node "${mainReset.stubPath}" "${path.join(tmp, 'main-unlock.txt')}"`,
    RESET_LOG: mainReset.logPath,
    RESET_STUB_MODE: 'ok'
  })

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

    // 4b. A stale replayed reasoning reference is retried once without it.
    const seenBeforeStale = stub.seen.length
    res = await post(routerPort, {
      model: 'delta-free',
      messages: [
        { role: 'user', content: 'STALE_REF' },
        { role: 'assistant', content: 'ok', reasoning_details: [{ type: 'reasoning.encrypted', data: 'stale' }] },
        { role: 'user', content: 'STALE_REF next' }
      ],
      max_tokens: 4
    })
    await res.text()
    check('stale reasoning reference is retried on the same model',
      res.status === 200 && res.headers.get('x-router-model') === 'delta-free',
      `status=${res.status} model=${res.headers.get('x-router-model')}`)
    check('stale reasoning retry sends exactly one extra leg',
      stub.seen.length - seenBeforeStale === 2, `legs=${stub.seen.length - seenBeforeStale}`)

    // 5. Streaming is relayed byte for byte.
    res = await post(routerPort, { model: 'delta-free', messages: [{ role: 'user', content: 'STREAMME' }], max_tokens: 4 })
    const streamText = await res.text()
    check('stream keeps event-stream content type',
      (res.headers.get('content-type') || '').includes('text/event-stream'),
      `content-type=${res.headers.get('content-type')}`)
    check('stream relays every chunk and the terminator',
      /"he"/.test(streamText) && /"llo"/.test(streamText) && /\[DONE\]/.test(streamText),
      `${streamText.split('data:').length - 1} data frames`)

    // 6. A retired model id answers 404 upstream; it must fail over, not fail.
    const seenBeforeRetired = stub.seen.length
    res = await post(routerPort, { model: 'delta-free', messages: [{ role: 'user', content: 'RETIRED' }], max_tokens: 4 })
    const retiredLegs = stub.seen.slice(seenBeforeRetired)
    check('retired model id fails over to the next model', res.status === 200 &&
      res.headers.get('x-router-model') !== 'delta-free', `status=${res.status} served by ${res.headers.get('x-router-model')}`)
    check('retired model id is tried once before failover', retiredLegs[0] === 'delta-free' && retiredLegs.length === 2,
      `legs=${retiredLegs.join(',')}`)
    const retiredWarm = (await getJson(routerPort, '/_router')).models.find((m) => m.id === 'delta-free')
    check('retired model id is cooled down', retiredWarm && retiredWarm.state === 'cooling',
      `state=${retiredWarm ? retiredWarm.state : 'missing'}`)

    // 7. Non-chat routes pass straight through.
    res = await fetch(`http://127.0.0.1:${routerPort}/v1/models`)
    const models = await res.json()
    check('GET /v1/models passes through', res.status === 200 && Array.isArray(models.data) && models.data.length === 5,
      `status=${res.status} count=${models.data ? models.data.length : 'n/a'}`)

    // 8. Everything quarantined fails open: one attempt, then a clear error.
    await fetch(`http://127.0.0.1:${routerPort}/_router/reset`)
    const beforeFailOpen = (await getJson(routerPort, '/_router')).models.filter((m) => m.state === 'cooling').length
    check('reset clears quarantine', beforeFailOpen === 0, `${beforeFailOpen} cooling after reset`)
    const seenBeforeFailOpen = stub.seen.length
    res = await post(routerPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
    check('cold reset still serves the request', res.status === 200, `status=${res.status}`)
    const failOpenLegs = stub.seen.length - seenBeforeFailOpen
    check('cold reset walks the chain once', failOpenLegs >= 1 && failOpenLegs <= CHAIN.split(',').length,
      `legs=${failOpenLegs}`)

    // 9. State file is written so a restart keeps what it learned.
    const written = fs.existsSync(stateFile)
    check('quarantine state persists to disk', written, written ? stateFile : 'missing')
    if (written) {
      const parsed = JSON.parse(fs.readFileSync(stateFile, 'utf8'))
      const cooling = Object.values(parsed.models || {}).filter((m) => m.until > Date.now()).length
      check('persisted state carries live cooldowns', cooling >= 1, `${cooling} cooling in file`)
    }

    check('no unhandled crash in router output', !/uncaught|unhandled rejection/.test(router.getOutput()),
      router.getOutput().split('\n').filter(Boolean).slice(-1)[0] || 'clean')

    // 10. When every model is blocked, the router walks the whole chain once
    //    (the gateway rotates exits per attempt, so a stamped 429 is stale) and
    //    then reports a clear exhaustion error instead of hanging or looping.
    const deadPort = await freePort()
    const deadStub = await startDeadStub(deadPort)
    const deadRouterPort = await freePort()
    // OC_ROUTER_RESET=0: this scenario asserts today's fail-open shape, and the
    // dead stub would stay walled even after a real reset (case (h) covers
    // that path explicitly).
    const deadRouter = startRouter(deadPort, deadRouterPort, path.join(tmp, 'state-dead.json'), { OC_ROUTER_RESET: '0' })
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
      const deadLegs = deadStub.seen.length - legsBefore
      check('all-blocked request walks the whole chain', deadLegs === CHAIN.split(',').length,
        `legs=${deadLegs} chain=${CHAIN.split(',').length}`)
      check('all-blocked reports router_exhausted', deadBody && deadBody.error && deadBody.error.type === 'router_exhausted',
        deadBody && deadBody.error ? deadBody.error.type : 'no error body')
      check('all-blocked returns promptly', Date.now() - started < 15000, `${Date.now() - started}ms`)
    } finally {
      try { deadRouter.kill() } catch {}
      try { deadStub.server.close() } catch {}
    }

    // ------------------------------------------------ identity reset cases
    // The real upstream wall is one global bucket on the shared `public`
    // credential: every free model answers 429 at once and no failover can
    // rescue the request. `oc2api.ps1 warp-reset` re-mints the WARP device
    // identity and clears it in ~15s, so when the whole walk exhausts on a
    // quota failure the router fires it once, wipes its quarantine windows,
    // and walks the chain a second time. The tests below double the reset
    // command; the router only sees an exit code and the upstream stub only
    // sees the unlock file appear.

    // (a) Whole chain walled -> reset fires once -> windows cleared -> 200.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-ok-'))
      const unlockFile = path.join(dir, 'unlock.txt')
      const upPort = await freePort()
      const upStub = await startUnlockStub(upPort, unlockFile)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'ok'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'reset router listen')
        res = await post(rPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        body = await res.json()
        check('walled chain recovers after identity reset', res.status === 200, `status=${res.status}`)
        check('post-reset answer reports x-router-reset: done', res.headers.get('x-router-reset') === 'done',
          `header=${res.headers.get('x-router-reset')}`)
        check('post-reset answer names a serving model', body.model === [...BLOCKED][0], `served by ${body.model}`)
        check('identity reset fired exactly once', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
        const rinfo = (await getJson(rPort, '/_router')).reset
        check('snapshot exposes reset state', rinfo && rinfo.enabled === true && rinfo.attempts === 1 && rinfo.lastResult === 'done',
          JSON.stringify(rinfo || {}))
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (b) Two concurrent POSTs share one reset (single flight).
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-flight-'))
      const unlockFile = path.join(dir, 'unlock.txt')
      const upPort = await freePort()
      const upStub = await startUnlockStub(upPort, unlockFile)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'ok'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'flight router listen')
        const payload = { model: 'beta-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 }
        const [ra, rb] = await Promise.all([post(rPort, payload), post(rPort, payload)])
        check('first concurrent walled request recovers', ra.status === 200, `status=${ra.status}`)
        check('second concurrent walled request recovers or honors the gap', rb.status === 200 || rb.status === 429,
          `status=${rb.status}`)
        check('concurrent requests spawn a single reset', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (c) Reset refused (exit 3, the outcome cap) -> clear 429, and the min
    //     gap keeps the second POST from spawning another one.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-refuse-'))
      const unlockFile = path.join(dir, 'unlock.txt')
      const upPort = await freePort()
      const upStub = await startUnlockStub(upPort, unlockFile)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'refuse'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'refuse router listen')
        res = await post(rPort, { model: 'gamma-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        const refusedBody = await res.json()
        check('refused reset still reports exhaustion', res.status === 429, `status=${res.status}`)
        check('refused reset reports router_exhausted', refusedBody && refusedBody.error && refusedBody.error.type === 'router_exhausted',
          refusedBody && refusedBody.error ? refusedBody.error.type : 'no error body')
        check('refused reset fired once', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
        res = await post(rPort, { model: 'gamma-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        check('second ask inside the gap returns exhaustion', res.status === 429, `status=${res.status}`)
        check('min gap suppresses a second reset', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
        const rinfo = (await getJson(rPort, '/_router')).reset
        check('refusal is visible in snapshot', rinfo && rinfo.lastResult === 'refused' && rinfo.refused >= 1,
          JSON.stringify(rinfo || {}))
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (d) OC_ROUTER_RESET=0 disables the whole thing.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-off-'))
      const unlockFile = path.join(dir, 'unlock.txt')
      const upPort = await freePort()
      const upStub = await startUnlockStub(upPort, unlockFile)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET: '0',
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'ok'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'off router listen')
        res = await post(rPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        check('disabled reset leaves exhaustion in place', res.status === 429, `status=${res.status}`)
        check('disabled reset never spawns a child', countResetInvocations(logPath) === 0,
          `invocations=${countResetInvocations(logPath)}`)
        const rinfo = (await getJson(rPort, '/_router')).reset
        check('snapshot reports reset disabled', rinfo && rinfo.enabled === false, JSON.stringify(rinfo || {}))
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (e) 403-only chain: blocked, not quota -> no reset, exhaustion as before.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-403-'))
      const upPort = await freePort()
      const upStub = await startForbiddenStub(upPort)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${path.join(dir, 'unlock.txt')}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'ok'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, '403 router listen')
        res = await post(rPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        check('blocked-only chain still exhausts', res.status === 403, `status=${res.status}`)
        check('blocked-only chain fires no reset', countResetInvocations(logPath) === 0,
          `invocations=${countResetInvocations(logPath)}`)
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (g) Broken reset child (exit 2): exhaustion stands, lastResult failed.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-fail-'))
      const unlockFile = path.join(dir, 'unlock.txt')
      const upPort = await freePort()
      const upStub = await startUnlockStub(upPort, unlockFile)
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'fail'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'fail router listen')
        res = await post(rPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        check('failed reset keeps the walled answer', res.status === 429, `status=${res.status}`)
        check('failed reset fired once', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
        const rinfo = (await getJson(rPort, '/_router')).reset
        check('failed reset visible in snapshot', rinfo && rinfo.lastResult === 'failed' && rinfo.attempts === 1,
          JSON.stringify(rinfo || {}))
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // (h) Reset claims success but the wall stands: second pass still 429 and
    //     no x-router-reset header lies about it.
    {
      const dir = fs.mkdtempSync(path.join(tmp, 'reset-stubborn-'))
      const unlockFile = path.join(dir, 'unlock-never-checked.txt')
      const upPort = await freePort()
      // The stub watches a different file, so the reset's unlock never helps.
      const upStub = await startUnlockStub(upPort, path.join(dir, 'not-this-one.txt'))
      const { stubPath, logPath } = writeResetStub(dir)
      const rPort = await freePort()
      const r = startRouter(upPort, rPort, path.join(dir, 'state.json'), {
        OC_ROUTER_RESET_CMD: `node "${stubPath}" "${unlockFile}"`,
        RESET_LOG: logPath,
        RESET_STUB_MODE: 'ok'
      })
      try {
        await waitFor(() => getJson(rPort, '/_router').catch(() => null), 20000, 'stubborn router listen')
        res = await post(rPort, { model: 'alpha-free', messages: [{ role: 'user', content: 'hi' }], max_tokens: 4 })
        check('successful reset that lifts nothing still exhausts', res.status === 429, `status=${res.status}`)
        check('no x-router-reset header on a post-reset failure', res.headers.get('x-router-reset') === null,
          `header=${res.headers.get('x-router-reset')}`)
        check('stubborn-wall reset fired once', countResetInvocations(logPath) === 1,
          `invocations=${countResetInvocations(logPath)}`)
        const rinfo = (await getJson(rPort, '/_router')).reset
        check('stubborn-wall reset recorded as done', rinfo && rinfo.lastResult === 'done', JSON.stringify(rinfo || {}))
      } finally {
        try { r.kill() } catch {}
        try { upStub.server.close() } catch {}
      }
    }

    // Default chain: with no OC_ROUTER_CHAIN override the router must use its
    // built-in list. hy4-flash-free was added to the gateway but the router's
    // chain and try budget had drifted to a hard-coded 12, silently dropping
    // the 13th model from failover. Drive MAX_TRIES from the chain so adding a
    // model can never under-budget the walk again.
    {
      const defDir = fs.mkdtempSync(path.join(tmp, 'default-chain-'))
      const defUp = await startStub(await freePort())
      const defPort = await freePort()
      // OC_ROUTER_CHAIN='' falls back to DEFAULT_CHAIN; an empty
      // OC_ROUTER_MAX_TRIES proves the fallback equals the chain length.
      const defRouter = startRouter(defUp.server.address().port, defPort, path.join(defDir, 'state.json'), {
        OC_ROUTER_CHAIN: '',
        OC_ROUTER_MAX_TRIES: '',
        OC_ROUTER_RESET: '0'
      })
      try {
        await waitFor(() => getJson(defPort, '/_router').catch(() => null), 20000, 'default-chain router listen')
        const defSnap = await getJson(defPort, '/_router')
        const ids = defSnap.models.map((m) => m.id)
        check('default chain includes hy4-flash-free', ids.includes('hy4-flash-free'),
          `count=${ids.length}`)
        check('default chain has no duplicate ids', new Set(ids).size === ids.length,
          `${ids.length} ids, ${new Set(ids).size} unique`)
        const out = defRouter.getOutput()
        const mm = out.match(/models=(\d+)/)
        const tm = out.match(/tries=(\d+)/)
        const fileList = fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'models.txt'), 'utf8')
          .split(/\r?\n/).map((s) => s.trim()).filter((s) => s && !s.startsWith('#'))
        check('try budget is derived from the whole default chain',
          mm && tm && mm[1] === tm[1] && Number(mm[1]) === ids.length && Number(mm[1]) === fileList.length,
          `models=${mm ? mm[1] : '?'} tries=${tm ? tm[1] : '?'} snapshot=${ids.length} file=${fileList.length}`)
      } finally {
        try { defRouter.kill() } catch {}
        try { defUp.server.close() } catch {}
      }
    }

    // (f) None of the scenarios above (which all have open models or a reset
    //     double in place) may have triggered the main router's identity reset.
    check('existing scenarios never trigger an identity reset', countResetInvocations(mainReset.logPath) === 0,
      `invocations=${countResetInvocations(mainReset.logPath)}`)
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
