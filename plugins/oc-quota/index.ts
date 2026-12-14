import { Plugin } from "@opencode/plugin"

const GATEWAY = (globalThis as any).process?.env?.OC_QUOTA_GATEWAY ?? "http://127.0.0.1:8090"
const KEY = (globalThis as any).process?.env?.OC_QUOTA_KEY ?? "local-test-key"
const TIMEOUT_MS = Number((globalThis as any).process?.env?.OC_QUOTA_TIMEOUT_MS) || 5_000

type Health = {
  status?: string
  ready?: boolean
  version?: string
  warp?: { status?: string; stack?: string; size?: number; preload?: number; active?: number; standby?: number; cooling?: number }
  models?: { total?: number; exposed?: number; stale?: boolean }
  keys?: { total?: number; anonymous?: boolean }
  proxies?: { total?: number; healthy?: number; unhealthy?: number }
}

function deadline(signal?: AbortSignal) {
  const controller = new AbortController()
  const abort = () => controller.abort()
  if (signal) {
    if (signal.aborted) controller.abort()
    else signal.addEventListener("abort", abort, { once: true })
  }
  const timer = setTimeout(abort, TIMEOUT_MS)
  return {
    signal: controller.signal,
    done() {
      clearTimeout(timer)
      signal?.removeEventListener("abort", abort)
    },
  }
}

export async function readHealth(signal?: AbortSignal): Promise<{ http: number; body: Health }> {
  const d = deadline(signal)
  try {
    const res = await fetch(`${GATEWAY}/healthz`, {
      signal: d.signal,
      headers: { authorization: `Bearer ${KEY}` },
    })
    const raw = await res.json().catch(() => ({}))
    const body = (raw && typeof raw === "object" ? raw : {}) as Health
    return { http: res.status, body }
  } finally {
    d.done()
  }
}

export default Plugin.define({
  id: "oc-quota",
  async setup(ctx) {
    await ctx.tool.transform((editor) => {
      editor.add({
        name: "gateway_status",
        description:
          "Read the local OpenCode Unlimited gateway /healthz: ready flag, WARP pool (active/size/standby/cooling), exposed model count, key/proxy health. Use this instead of curling 127.0.0.1:8090 or re-deriving pool state.",
        input: { type: "object", properties: {}, additionalProperties: false },
        execute: async (_input, context) => {
          try {
            const { http, body } = await readHealth(context.signal)
            const warp = body.warp ?? {}
            const models = body.models ?? {}
            const summary = {
              http,
              status: body.status,
              ready: body.ready === true,
              version: body.version,
              warpEnabled: body.warp != null && typeof body.warp === "object" && String(warp.status ?? "").toLowerCase() !== "off",
              warp: body.warp
                ? {
                    status: warp.status,
                    stack: warp.stack,
                    active: warp.active,
                    size: warp.size,
                    standby: warp.standby,
                    cooling: warp.cooling,
                  }
                : { status: "off" },
              models: { exposed: models.exposed, total: models.total, stale: models.stale },
              keys: body.keys,
              proxies: body.proxies,
            }
            return { content: JSON.stringify(summary, null, 2) }
          } catch (err) {
            return { content: `gateway unreachable: ${String(err)}` }
          }
        },
      })
    })
  },
})
