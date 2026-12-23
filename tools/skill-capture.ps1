#Requires -Version 5.1
<#
.SYNOPSIS
  Turn the tail of a session into one proposed SKILL.md (idea #1: skill capture).

.DESCRIPTION
  Reads a transcript via tools\session-tail.mjs, asks one model for a single skill,
  lints it, and prints it. -Write creates ~/.config/opencode/skills/<name>/SKILL.md.

.EXAMPLE
  .\tools\skill-capture.ps1
  .\tools\skill-capture.ps1 -Session ses_abc -Messages 60
  .\tools\skill-capture.ps1 -Write
#>
param(
  [string]$Session = '',
  [int]$Messages = 50,
  [int]$MaxChars = 12000,
  [string]$Model = 'baidu/ernie-5.5-flash-preview:free',
  [string]$BaseUrl = 'http://127.0.0.1:18900/v1/chat/completions',
  [string]$ApiKey = '',
  [switch]$Write,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
if (-not $ApiKey) {
  $ApiKey = [string]$env:OC_OFM_KEY
  if (-not $ApiKey) {
    $cfg = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
    if (Test-Path -LiteralPath $cfg) {
      $m = [regex]::Match((Get-Content -LiteralPath $cfg -Raw), '(?s)"our-free-model".*?"apiKey"\s*:\s*"([^"]+)"')
      if ($m.Success) { $ApiKey = $m.Groups[1].Value }
    }
  }
}
if (-not $ApiKey) { throw 'OFM key missing: set OC_OFM_KEY or configure our-free-model in opencode.jsonc' }
$root = Split-Path -Parent $PSScriptRoot
$tail = Join-Path $root 'tools\session-tail.mjs'
if (-not (Test-Path -LiteralPath $tail)) { Write-Error "missing $tail"; exit 1 }

$tailArgs = @($tail, '--messages', "$Messages", '--max-chars', "$MaxChars")
if ($Session) { $tailArgs += @('--session', $Session) }
$transcript = (& node @tailArgs) -join "`n"
if ($LASTEXITCODE -ne 0 -or -not $transcript) { Write-Error 'session tail failed'; exit 1 }

$system = @'
You are a skill librarian for an OpenCode agent. Read the transcript tail.
Propose exactly ONE reusable skill only if the transcript shows a repeatable
procedure with 3+ deterministic steps that is not already covered by a checked-in
tool (tools/*.ps1, tools/*.mjs) or an existing skill. Otherwise skip.

Return STRICT JSON and nothing else:
{"name":"kebab-case","description":"one sentence, <=300 chars","body":"markdown"}
or
{"skip":"short reason"}

Body rules: start with "## When to use", then "## Steps" (numbered, exact
commands), then "## Checks" (how to verify it worked). No secrets, no TODOs,
<=120 lines, PowerShell 5.1 compatible, repo-relative paths only.
You have no tools. Never emit XML, tool calls, or markdown fences around the JSON.
'@

$userBase = "TRANSCRIPT:`n`n$transcript"
$compactNote = "`n`nIMPORTANT: return the complete JSON object in one piece. Keep the body to 40 lines or fewer, no long code blocks, no prose before or after the JSON."
$retryNote = ''
$routes = @(
  @{ Model = $Model; Url = $BaseUrl; Key = $ApiKey },
  @{ Model = 'deepseek-v4.1-flash-free'; Url = 'http://127.0.0.1:8090/v1/chat/completions'; Key = 'local-test-key' }
)
$content = ''
foreach ($route in $routes) {
  $payload = @{
    model = $route.Model
    messages = @(
      @{ role = 'system'; content = $system },
      @{ role = 'user'; content = ($userBase + $retryNote) }
    )
    max_tokens = 8192
    temperature = 0.2
    stream = $false
    tool_choice = 'none'
    tools = @()
  } | ConvertTo-Json -Depth 6
  $bodyFile = Join-Path $env:TEMP ("skill-capture-" + [guid]::NewGuid().ToString('N') + '.json')
  [IO.File]::WriteAllText($bodyFile, $payload, (New-Object Text.UTF8Encoding($false)))
  # Pass headers through a curl config file so the API key never appears in
  # the process list (same pattern as tools\council.ps1).
  $cfgFile = Join-Path $env:TEMP ("skill-capture-" + [guid]::NewGuid().ToString('N') + '.curl')
  [IO.File]::WriteAllText($cfgFile, (@('header = "Authorization: Bearer ' + $route.Key + '"', 'header = "Content-Type: application/json"') -join "`n"), (New-Object Text.UTF8Encoding($false)))
  try {
    $raw = & curl.exe -s --max-time 180 -K $cfgFile --data-binary "@$bodyFile" $route.Url 2>$null
  } finally {
    Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $cfgFile -Force -ErrorAction SilentlyContinue
  }
  if (-not $raw) { Write-Host ("{0}: empty response" -f $route.Model) -ForegroundColor DarkYellow; $retryNote = $compactNote; continue }
  try { $resp = $raw | ConvertFrom-Json } catch { Write-Host ("{0}: unparseable: {1}" -f $route.Model, $raw.Substring(0, [Math]::Min(160, $raw.Length))) -ForegroundColor DarkYellow; $retryNote = $compactNote; continue }
  $candidate = $resp.choices[0].message.content
  if (-not $candidate) {
    $fin = $resp.choices[0].finish_reason
    $reason = $resp.usage.completion_tokens_details.reasoning_tokens
    Write-Host ("{0}: empty content (finish={1}, reasoning_tokens={2})" -f $route.Model, $fin, $reason) -ForegroundColor DarkYellow
    $retryNote = $compactNote
    continue
  }
  $s = $candidate.IndexOf('{'); $e = $candidate.LastIndexOf('}')
  if ($s -ge 0 -and $e -gt $s) { $content = $candidate; break }
  Write-Host ("{0}: non-JSON (truncated?): {1}" -f $route.Model, $candidate.Substring(0, [Math]::Min(160, $candidate.Length))) -ForegroundColor DarkYellow
  $retryNote = $compactNote
}
if (-not $content) { Write-Error 'no route returned a JSON object'; exit 4 }

$start = $content.IndexOf('{'); $end = $content.LastIndexOf('}')
if ($start -lt 0 -or $end -le $start) { Write-Error "no JSON object in: $content"; exit 4 }
try { $skill = $content.Substring($start, $end - $start + 1) | ConvertFrom-Json } catch { Write-Error "bad JSON: $content"; exit 4 }

if ($skill.PSObject.Properties['skip']) {
  Write-Host ("skip: " + $skill.skip) -ForegroundColor Yellow
  exit 2
}

$problems = @()
$name = [string]$skill.name
$desc = [string]$skill.description
$body = [string]$skill.body
if ($name -notmatch '^[a-z0-9]+(-[a-z0-9]+)*$') { $problems += "name is not kebab-case: '$name'" }
if ($name.Length -lt 3 -or $name.Length -gt 48) { $problems += "name length $($name.Length) (3..48)" }
if ($desc.Length -lt 10 -or $desc.Length -gt 300) { $problems += "description length $($desc.Length) (10..300)" }
if ($body.Length -lt 100 -or $body.Length -gt 12000) { $problems += "body length $($body.Length) (100..12000)" }
if ($body -match '(?i)\bTODO\b') { $problems += 'body contains TODO' }
if ($body -match '(?i)(api[_-]?key|secret|password)\s*[:=]\s*\S{8,}') { $problems += 'body looks like it contains a secret' }
foreach ($dir in @("$env:USERPROFILE\.config\opencode\skills", "$env:USERPROFILE\.claude\skills")) {
  if ((Test-Path -LiteralPath (Join-Path $dir $name)) -and $problems.Count -eq 0) {
    $problems += "skill already exists: $dir\$name"
  }
}
if ($problems.Count) {
  Write-Host "lint failed:" -ForegroundColor Red
  $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
  Write-Host "`n--- draft ---" -ForegroundColor DarkGray
  Write-Host ("---`nname: $name`ndescription: $desc`n---`n`n$body")
  exit 3
}

$md = "---`nname: $name`ndescription: $desc`n---`n`n$body`n"
if ($Json) {
  [pscustomobject]@{ name = $name; description = $desc; body = $body; path = '' } | ConvertTo-Json -Depth 4
  exit 0
}
if (-not $Write) {
  Write-Host "draft (use -Write to install):" -ForegroundColor Cyan
  Write-Host $md
  exit 0
}

$dest = Join-Path "$env:USERPROFILE\.config\opencode\skills" $name
New-Item -ItemType Directory -Force -Path $dest | Out-Null
$file = Join-Path $dest 'SKILL.md'
[IO.File]::WriteAllText($file, $md, (New-Object Text.UTF8Encoding($false)))
Write-Host "wrote $file" -ForegroundColor Green
exit 0
