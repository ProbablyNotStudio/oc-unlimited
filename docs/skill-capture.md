# Skill capture from session transcripts

Turns a finished session into a candidate `SKILL.md` instead of re-deriving the
same procedure next time. Read-only by default; nothing is installed without
`-Write`.

## What it does

1. `tools/session-tail.mjs` reads the newest (or a named) session straight from
   the OpenCode SQLite DB, read-only, and prints a compact transcript tail.
2. `tools/skill-capture.ps1` asks a free model for strict JSON: either
   `{"name","description","body"}` or `{"skip":"reason"}`.
3. The draft is linted (kebab name, description length, body size, no TODOs or
   secrets, no duplicate skill name). Failures print the draft and exit 3.
4. `-Write` installs it under `~/.config/opencode/skills/<name>/SKILL.md`
   (UTF-8, no BOM).

## Commands

```powershell
# newest session, draft only
.\tools\skill-capture.ps1

# a specific session, longer tail
.\tools\skill-capture.ps1 -Session ses_xxx -Messages 80

# install if the lint passes
.\tools\skill-capture.ps1 -Session ses_xxx -Write
```

Raw transcript only:

```powershell
node tools\session-tail.mjs --messages 40 --max-chars 12000
node tools\session-tail.mjs --session ses_xxx --messages 80
```

## Exit codes

| code | meaning |
|------|---------|
| 0 | draft printed (or written with `-Write`) |
| 2 | model decided the session has no reusable procedure |
| 3 | draft failed lint |
| 4 | no route returned parseable JSON |

## Models

Default route is Our Free Model (`http://127.0.0.1:18900/v1`, model
`baidu/ernie-5.5-flash-preview:free`). Fallback is the gateway
(`deepseek-v4.1-flash-free`). Both run with `tool_choice: none` and no tools, so
a model that insists on emitting tool-call XML fails over instead of producing a
broken draft.

## Keep rule

Build it, run it three times, keep it only if at least one draft is a usable,
non-duplicate skill. Measured on 2026-11-13:

| run | session | outcome |
|-----|---------|---------|
| 1 | current work session | `skip` — procedures already live in checked-in tools |
| 2 | TRAE account setup | draft `check-sms-provider-douyin-inventory`, lint clean |
| 3 | usque lane v1.3.1 | `skip` — existing tools cover it |

One usable draft in three runs → keep. Nothing was installed; the draft was
reviewed and discarded.

## Limits

- It sees only the transcript tail (`-MaxChars`, default 12000) — long sessions
  lose their beginning.
- A model can still return a plausible but wrong procedure; the lint checks
  shape, not truth. Read the draft before `-Write`.
- Large transcripts inflate reasoning and truncate the answer; the retry note
  asks for a compact body, and 8192 output tokens leaves room.
