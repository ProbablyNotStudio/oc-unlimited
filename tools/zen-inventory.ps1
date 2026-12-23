<#
  zen-inventory - probe and track opencode.ai Zen keys.

  The gateway prefers authenticated tiers (zen_keys / go_keys in config.json)
  over the anonymous lane; each real account carries its own quota, so N keys
  beat the one shared anonymous bucket. This tool is the inventory half: it
  takes a keys file (one key per line, `#` comments, optional `|label` after
  the key), probes each with a max_tokens=1 chat completion straight to the
  upstream, and appends one JSONL row per probe.

  Usage:
    tools\zen-inventory.ps1 -KeysFile keys.txt            # probe all keys
    tools\zen-inventory.ps1 -KeysFile keys.txt -Only fp   # re-probe one key
    tools\zen-inventory.ps1 -Status                       # latest verdict per key
    tools\zen-inventory.ps1 -Config                       # print the config.json snippet

  Rows land in zen-keys.jsonl next to this script's repo root:
    { ts, fp, label, status, verdict, retry_after, detail }

  Verdicts: ok (200) / invalid (401) / blocked (403) / quota (429) / error.
#>
[CmdletBinding()]
param(
  [string]$KeysFile,
  [string]$Only,
  [switch]$Status,
  [switch]$Config
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root 'zen-keys.jsonl'
$upstream = 'https://opencode.ai/zen/v1/chat/completions'
# Fingerprint only: the JSONL must never contain a raw key.
function Get-KeyFp([string]$Key) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Key))
    return ([BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 8).ToLower()
  } finally { $sha.Dispose() }
}
function Write-Row([hashtable]$Row) {
  ($Row | ConvertTo-Json -Compress) | Add-Content -LiteralPath $out -Encoding UTF8
}
if ($Config) {
  '# add to config.json (engine restart or WebUI config PUT to apply):'
  '"zen_keys": ['
  '  "<key-1>",'
  '  "<key-2>"'
  '],'
  '# engine picks keys per request (prefer: go|zen) with per-tier retry; the'
  '# anonymous lane stays as the last resort.'
  return
}
if ($Status) {
  if (-not (Test-Path -LiteralPath $out)) { Write-Host 'no zen-keys.jsonl yet'; return }
  $latest = @{}
  foreach ($line in Get-Content -LiteralPath $out) {
    if (-not $line.Trim()) { continue }
    try { $r = $line | ConvertFrom-Json } catch { continue }
    $latest[$r.fp] = $r
  }
  '{0,-10} {1,-8} {2,-19} {3,-12} {4}' -f 'fp', 'status', 'probed', 'retry_after', 'label'
  foreach ($fp in $latest.Keys) {
    $r = $latest[$fp]
    '{0,-10} {1,-8} {2,-19} {3,-12} {4}' -f $r.fp, $r.verdict, ([DateTimeOffset]::FromUnixTimeSeconds([int64]$r.ts).LocalDateTime.ToString('yyyy-MM-dd HH:mm')), $r.retry_after, $r.label
  }
  return
}
if (-not $KeysFile -or -not (Test-Path -LiteralPath $KeysFile)) { Write-Host 'usage: zen-inventory.ps1 -KeysFile <file>  (one key per line, # comments, optional |label)'; exit 2 }
$entries = @()
foreach ($line in Get-Content -LiteralPath $KeysFile) {
  $t = ($line -replace '\r$', '').Trim()
  if (-not $t -or $t.StartsWith('#')) { continue }
  $parts = $t -split '\|', 2
  $entries += [pscustomobject]@{ Key = $parts[0].Trim(); Label = if ($parts.Count -gt 1) { $parts[1].Trim() } else { '' } }
}
if (-not $entries) { Write-Host 'no keys found in' $KeysFile; exit 2 }
foreach ($e in $entries) {
  $fp = Get-KeyFp $e.Key
  if ($Only -and $fp -ne $Only) { continue }
  $body = '{"model":"deepseek-v4.1-flash","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}'
  $tmp = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($tmp, $body)
  # Bearer key goes through a curl config file so it never appears in argv
  # (visible to any process reading WMI/process command lines). Same pattern as
  # tools\council.ps1.
  $cfgPath = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($cfgPath, ('header = "Authorization: Bearer {0}"' -f $e.Key) + "`n" + 'header = "Content-Type: application/json"', (New-Object Text.UTF8Encoding($false)))
  $code = 0; $retry = ''; $verdict = 'error'
  # Keep the curl config (and key) alive only for these calls; delete it in the
  # outer finally. Never persist raw upstream response text: an error body that
  # echoes the submitted key would land in a tracked file.
  try {
    $resp = & curl.exe -sS --noproxy '*' --max-time 20 -K $cfgPath -o "$tmp.out" -w '%{http_code}' `
      -X POST $upstream `
      --data-binary "@$tmp" 2>$null
    [void][int]::TryParse(($resp | Select-Object -Last 1), [ref]$code)
  } catch {}
  switch ($code) {
    200 { $verdict = 'ok' }
    401 { $verdict = 'invalid' }
    403 { $verdict = 'blocked' }
    429 { $verdict = 'quota' }
    default { $verdict = 'error' }
  }
  if ($verdict -eq 'quota' -or $verdict -eq 'blocked') {
    # Retry-After is the refill signal - the engine's own per-tier retry wants it.
    $hdrs = & curl.exe -sS --noproxy '*' --max-time 20 -K $cfgPath -I -X POST $upstream `
      --data-binary '{"model":"deepseek-v4.1-flash","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}' 2>$null
    $m = [regex]::Match(($hdrs -join "`n"), '(?im)^retry-after:\s*(\S+)')
    if ($m.Success) { $retry = $m.Groups[1].Value }
  }
  Remove-Item $tmp, "$tmp.out", $cfgPath -Force -ErrorAction SilentlyContinue
  Write-Row @{ ts = [DateTimeOffset]::Now.ToUnixTimeSeconds(); fp = $fp; label = $e.Label; status = $code; verdict = $verdict; retry_after = $retry }
  Write-Host ('{0} {1} {2} {3}' -f $fp, $e.Label, $code, $verdict)
}
