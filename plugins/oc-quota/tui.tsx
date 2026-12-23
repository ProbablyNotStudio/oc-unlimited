import { Plugin } from "@opencode/plugin/tui"
import { createSignal } from "solid-js"

const env = (globalThis as any).process?.env ?? {}
const ENDPOINT = `${env.OC_QUOTA_GATEWAY ?? "http://127.0.0.1:8090"}/healthz`
const DASH = env.OC_QUOTA_DASH ?? "http://127.0.0.1:8083/dashz"
const KEY = env.OC_QUOTA_KEY ?? "local-test-key"
const POLL_MS = 10_000
const TIMEOUT_MS = Number(env.OC_QUOTA_TIMEOUT_MS) || 5_000
const DASH_TIMEOUT_MS = 1_200
const HISTORY = 24

const C = {
  green: "#9ece6a",
  amber: "#e0af68",
  red: "#f7768e",
  dim: "#565f89",
  blue: "#7aa2f7",
  text: "#c0caf5",
  violet: "#bb9af7",
}

export type Snapshot = {
  ok: boolean
  ready: boolean
  http: number
  status?: string
  warpOn: boolean
  version?: string
  active?: number
  size?: number
  standby?: number
  cooling?: number
  exposed?: number
  total?: number
  stale: boolean
  keysTotal?: number
  anonymous: boolean
  proxiesHealthy?: number
  proxiesTotal?: number
  clean?: number
  cleanTarget?: number
  debt?: number
  laneIdle?: boolean
  laneKnown?: boolean
  at: number
  coolingHistory: number[]
  activeHistory: number[]
}

type View = { ok: boolean; label: string; color: string }

function object(value: any): any {
  return value && typeof value === "object" ? value : {}
}

export function snapshot(body: any, http: number): Snapshot {
  const safe = object(body)
  const warp = object(safe.warp)
  const models = object(safe.models)
  const keys = object(safe.keys)
  const proxies = object(safe.proxies)
  const ready = safe.ready === true || safe.status === "ok"
  const warpOn = safe.warp != null && typeof safe.warp === "object" && String(warp.status ?? "").toLowerCase() !== "off"
  return {
    ok: ready,
    ready,
    http,
    status: safe.status,
    warpOn,
    version: safe.version,
    active: warp.active,
    size: warp.size,
    standby: warp.standby,
    cooling: warp.cooling ?? 0,
    exposed: models.exposed,
    total: models.total,
    stale: models.stale === true,
    keysTotal: keys.total,
    anonymous: keys.anonymous === true,
    proxiesHealthy: proxies.healthy,
    proxiesTotal: proxies.total,
    at: Date.now(),
    coolingHistory: [],
    activeHistory: [],
  }
}

function append(values: number[], value?: number): number[] {
  if (typeof value !== "number" || !Number.isFinite(value)) return values.slice(-HISTORY)
  return [...values, value].slice(-HISTORY)
}

export function merge(prev: Snapshot, next: Snapshot): Snapshot {
  const base: Snapshot = next.ok
    ? next
    : { ...prev, ok: false, ready: false, http: next.http, status: next.status, at: next.at }
  return {
    ...base,
    coolingHistory: append(prev.coolingHistory, next.ok ? next.cooling : prev.cooling),
    activeHistory: append(prev.activeHistory, next.ok ? next.active : prev.active),
  }
}

export function view(s: Snapshot): View {
  const strained = typeof s.size === "number" && typeof s.cooling === "number" && s.cooling > s.size
  const pool = typeof s.clean === "number" ? ` · cl ${s.clean}/${s.cleanTarget ?? "?"}${s.debt ? ` d${s.debt}` : ""}` : ""
  const label = !s.ok
    ? s.http === 0
      ? "✕ GW down"
      : "✕ GW not-ready"
    : !s.warpOn
      ? `● GW off${pool}`
      : `${strained ? "▲" : "●"} GW ${s.active ?? "?"}/${s.size ?? "?"}${s.cooling ? ` c${s.cooling}` : ""}${pool}`
  return { ok: s.ok, label, color: !s.ok ? C.red : !s.warpOn ? C.green : strained ? C.amber : C.green }
}

export function gauge(active?: number, size?: number): string {
  const cells = 8
  if (typeof active !== "number" || typeof size !== "number" || size <= 0) return "░".repeat(cells)
  const filled = Math.max(0, Math.min(cells, Math.round((active / size) * cells)))
  return "█".repeat(filled) + "░".repeat(cells - filled)
}

export function spark(values: number[], ceiling = 8): string {
  if (values.length === 0) return "·"
  const chars = "▁▂▃▄▅▆▇█"
  const top = Number.isFinite(ceiling) && ceiling > 0 ? ceiling : 8
  return values
    .map((v) => {
      const ratio = Number.isFinite(v) ? Math.max(0, Math.min(1, v / top)) : 0
      return chars[Math.round(ratio * (chars.length - 1))]
    })
    .join("")
}

export function eta(values: number[]): { draining: boolean; perMin: number; minutes: number } | null {
  if (!Array.isArray(values) || values.length < 3) return null
  const samples = values.slice(-6).filter((v) => typeof v === "number" && Number.isFinite(v))
  if (samples.length < 3) return null
  const last = samples[samples.length - 1]
  const spanMin = ((samples.length - 1) * POLL_MS) / 60_000
  if (spanMin <= 0) return null
  const perMin = (samples[0] - last) / spanMin
  if (!Number.isFinite(perMin) || perMin <= 0) return { draining: false, perMin: 0, minutes: 0 }
  const minutes = last / perMin
  return { draining: true, perMin, minutes: Number.isFinite(minutes) ? Math.max(0, minutes) : 0 }
}

export async function runDoctor(): Promise<string> {
  const proc = (globalThis as any).process
  if (!proc) return "doctor unavailable: no process context"
  try {
    const cp = await import("node:child_process")
    const root = proc.env?.OC_UNLIMITED_ROOT
    if (!root) return "doctor unavailable: set OC_UNLIMITED_ROOT to the oc-unlimited folder"
    const windir = proc.env?.SystemRoot ?? "C:\\WINDOWS"
    const ps = `${windir}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe`
    const script = `${root}\\oc2api.ps1`
    return await new Promise<string>((resolve) => {
      cp.execFile(
        ps,
        ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "doctor"],
        { timeout: 60_000, windowsHide: true, maxBuffer: 4 * 1024 * 1024 },
        (err: any, stdout: string, stderr: string) => {
          const text = `${stdout || ""}${stderr || ""}`.trim()
          resolve(text || (err ? `doctor failed: ${err.message}` : "doctor produced no output"))
        },
      )
    })
  } catch (err: any) {
    return `doctor unavailable: ${err?.message ?? err}`
  }
}

type DashPool = { clean?: number; target?: number; debt?: number }
type DashLane = { ok?: boolean; idle?: boolean }

async function readDash(): Promise<{ pool?: DashPool; lane?: DashLane } | null> {
  const controller = new AbortController()
  const timeout = setTimeout(() => controller.abort(), DASH_TIMEOUT_MS)
  try {
    const res = await fetch(DASH, { signal: controller.signal })
    if (!res.ok) return null
    const raw = await res.json().catch(() => null)
    const safe = object(raw)
    return { pool: object(safe.pool), lane: object(safe.lane) }
  } catch {
    return null
  } finally {
    clearTimeout(timeout)
  }
}

export async function read(): Promise<Snapshot> {
  const controller = new AbortController()
  const timeout = setTimeout(() => controller.abort(), TIMEOUT_MS)
  const dashPromise = readDash().catch(() => null)
  try {
    const res = await fetch(ENDPOINT, {
      signal: controller.signal,
      headers: { authorization: `Bearer ${KEY}` },
    })
    const raw = await res.json().catch(() => ({}))
    const base = snapshot(raw, res.status)
    const dash = await dashPromise
    if (dash && dash.pool) {
      if (typeof dash.pool.clean === "number") base.clean = dash.pool.clean
      if (typeof dash.pool.target === "number") base.cleanTarget = dash.pool.target
      if (typeof dash.pool.debt === "number") base.debt = dash.pool.debt
    }
    if (dash && dash.lane && typeof dash.lane.ok === "boolean") {
      base.laneKnown = true
      base.laneIdle = dash.lane.ok === true && dash.lane.idle === true
    }
    return base
  } catch {
    const dash = await dashPromise
    const base: Snapshot = { ...snapshot({}, 0), ok: false, ready: false, http: 0 }
    if (dash && dash.pool) {
      if (typeof dash.pool.clean === "number") base.clean = dash.pool.clean
      if (typeof dash.pool.target === "number") base.cleanTarget = dash.pool.target
      if (typeof dash.pool.debt === "number") base.debt = dash.pool.debt
    }
    if (dash && dash.lane && typeof dash.lane.ok === "boolean") {
      base.laneKnown = true
      base.laneIdle = dash.lane.ok === true && dash.lane.idle === true
    }
    return base
  } finally {
    clearTimeout(timeout)
  }
}

const EMPTY: Snapshot = { ...snapshot({}, 0), ok: false, ready: false, http: 0 }

export default Plugin.define({
  id: "oc-quota.tui",
  setup(context) {
    const [state, setState] = createSignal<Snapshot>(EMPTY)
    let alive = true
    let inflight = false

    const refresh = async () => {
      const next = await read()
      if (alive) setState((prev) => merge(prev, next))
      return next
    }

    const poll = async () => {
      if (inflight) return
      inflight = true
      try {
        await refresh()
      } finally {
        inflight = false
      }
    }

    const strained = () => {
      const s = state()
      return typeof s.size === "number" && typeof s.cooling === "number" && s.cooling > s.size
    }
    const accent = () => (!state().ok ? C.red : strained() ? C.amber : C.green)
    const drainLabel = () => {
      const e = eta(state().activeHistory)
      return e && e.draining ? `-${e.perMin.toFixed(1)}/min · eta ~${Math.max(1, Math.round(e.minutes))}m` : "stable"
    }

    const Panel = () => (
      <box flexDirection="column">
        <text fg={C.violet}>OpenCode Unlimited · gateway</text>
        <text fg={C.dim}>{`${state().ok ? "ready" : state().http ? "not ready" : "unreachable"} · ${state().version ?? "?"} · http ${state().http || "—"}`}</text>
        <text fg={C.dim}> </text>
        <text fg={C.blue}>{state().warpOn ? "WARP pool" : "WARP pool (off - external egress)"}</text>
        <text fg={accent()}>{state().warpOn ? `${gauge(state().active, state().size)}  ${state().active ?? "?"}/${state().size ?? "?"} active` : "no internal WARP pool"}</text>
        <text fg={C.text}>{state().warpOn ? `standby ${state().standby ?? "?"} · cooling ${state().cooling ?? "?"}${strained() ? "  ⚠ strained" : ""}` : "egress runs through the system route (wgcf tunnel)"}</text>
        <text fg={C.text}>{typeof state().clean === "number" ? `wgcf clean ${state().clean}/${state().cleanTarget ?? "?"}${state().debt ? ` · debt ${state().debt}` : ""}${state().laneKnown ? ` · lane ${state().laneIdle ? "idle" : "busy"}` : ""}` : "wgcf clean —  · start ocdash for pool detail"}</text>
        <text fg={C.dim}> </text>
        <text fg={C.text}>{`models ${state().exposed ?? "?"}/${state().total ?? "?"}${state().stale ? " stale" : ""} · keys ${state().keysTotal ?? "?"}${state().anonymous ? " anon" : ""} · proxies ${state().proxiesHealthy ?? "?"}/${state().proxiesTotal ?? "?"}`}</text>
        <text fg={C.dim}> </text>
        <text fg={C.violet}>{state().warpOn ? `cooling ${spark(state().coolingHistory, Math.max(8, (state().size ?? 8) * 4))}  ${state().cooling ?? "?"}` : "cooling —"}</text>
        <text fg={C.violet}>{state().warpOn ? `active  ${spark(state().activeHistory, Math.max(1, state().size ?? 8))}  ${state().active ?? "?"}/${state().size ?? "?"}` : "active  —"}</text>
        <text fg={C.dim}>{state().warpOn ? `drain   ${drainLabel()}` : "drain   —"}</text>
        <text fg={C.dim}> </text>
        <text fg={C.dim}>{`${state().ok ? "" : "last known · "}updated ${Math.round(Math.max(0, Date.now() - state().at) / 1000)}s ago · esc closes`}</text>
      </box>
    )

    void poll()
    const timer = setInterval(() => {
      if (alive) void poll()
    }, POLL_MS)

    const render = () => {
      const v = view(state())
      const e = eta(state().activeHistory)
      const suffix = e && e.draining && state().ok ? ` · eta ~${Math.max(1, Math.round(e.minutes))}m` : ""
      return <text fg={v.color}>{v.label + suffix}</text>
    }
    const offPrompt = context.ui.slot({ append: "prompt.footer.status", render })
    const offHome = context.ui.slot({ append: "home.footer.status", render })

    context.keymap.layer(() => ({
      mode: "global",
      commands: [
        {
          id: "oc-quota.show",
          title: "Gateway quota",
          group: "Gateway",
          palette: true,
          slash: { name: "quota" },
          run: async () => {
            await refresh()
            context.ui.dialog.set({ size: "large", centered: true })
            context.ui.dialog.show(Panel, () => {})
          },
        },
        {
          id: "oc-quota.diag",
          title: "Run doctor",
          group: "Gateway",
          palette: true,
          slash: { name: "diag" },
          run: async () => {
            const [text, setText] = createSignal("running oc2api doctor ...")
            const Diag = () => (
              <box flexDirection="column">
                <text fg={C.violet}>oc2api doctor</text>
                <text fg={C.dim}> </text>
                <text fg={C.text}>{text()}</text>
                <text fg={C.dim}> </text>
                <text fg={C.dim}>esc closes</text>
              </box>
            )
            context.ui.dialog.set({ size: "large", centered: true })
            context.ui.dialog.show(Diag, () => {})
            setText(await runDoctor())
          },
        },
      ],
    }))

    return () => {
      alive = false
      clearInterval(timer)
      offPrompt()
      offHome()
    }
  },
})
