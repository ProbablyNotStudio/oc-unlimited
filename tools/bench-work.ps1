[CmdletBinding()]
param(
  [string]$Root,
  [string]$ApiBase = 'http://127.0.0.1:8090',
  [string]$ServerKey = '',
  [string]$Model = 'deepseek-v4.1-flash-free',
  [int]$IntervalSeconds = 5,
  [int]$MaxTokens = 8,
  [int]$FailPauseThreshold = 3,
  [switch]$Once,
  [switch]$Report,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if (-not $Root -or -not (Test-Path -LiteralPath $Root)) {
  $scriptDir = $PSScriptRoot
  if (-not $scriptDir -and $MyInvocation.MyCommand.Path) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
  if (-not $scriptDir) { throw 'Cannot determine project root; pass -Root.' }
  $Root = Split-Path -Parent $scriptDir
}

if (-not $ServerKey) {
  $cfg = Join-Path $Root 'config.json'
  if (Test-Path -LiteralPath $cfg) {
    try { $ServerKey = [string]((Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json).server_keys | Select-Object -First 1) } catch {}
  }
  if (-not $ServerKey) { $ServerKey = 'local-test-key' }
}

$benchDir    = Join-Path $Root '.usage-bench'
$controlFile = Join-Path $benchDir 'control.txt'
$ledger      = Join-Path $benchDir 'ledger.jsonl'
$summary     = Join-Path $benchDir 'summary.md'
$stateFile   = Join-Path $Root 'wgcf-accounts\state.json'
$utf8        = New-Object System.Text.UTF8Encoding($false)

New-Item -ItemType Directory -Force -Path $benchDir | Out-Null
if (-not (Test-Path -LiteralPath $controlFile)) { [IO.File]::WriteAllText($controlFile, "run`n", $utf8) }
if (-not (Test-Path -LiteralPath $ledger)) { [IO.File]::WriteAllText($ledger, '', $utf8) }

function Add-Ledger([hashtable]$o) {
  $o['ts'] = (Get-Date).ToString('o')
  $line = ($o | ConvertTo-Json -Compress)
  [IO.File]::AppendAllText($ledger, $line + "`n", $utf8)
}

function Get-Control {
  try { return ((Get-Content -LiteralPath $controlFile -Raw -ErrorAction Stop).Trim().ToLower()) }
  catch { return 'run' }
}

function Get-State {
  try {
    $s = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    return [pscustomobject]@{ active = [string]$s.active; updated = [string]$s.updated; method = [string]$s.method }
  } catch { return $null }
}

function Get-Egress {
  try {
    $t = (Invoke-WebRequest -Uri 'https://www.cloudflare.com/cdn-cgi/trace' -UseBasicParsing -TimeoutSec 8).Content
    $ip = ($t -split "`n" | Where-Object { $_ -like 'ip=*' } | Select-Object -First 1) -replace '^ip=', ''
    $ip = ("$ip").Trim()
    $p64 = $null
    if ($ip -match ':') {
      $parts = $ip -split ':'
      if ($parts.Count -ge 4) { $p64 = ($parts[0..3] -join ':') + '::/64' }
    }
    return [pscustomobject]@{ ip = $ip; prefix64 = $p64 }
  } catch {
    return [pscustomobject]@{ ip = $null; prefix64 = $null; error = $_.Exception.Message }
  }
}

function Send-Probe([int]$seq) {
  $payload = @{
    model      = $Model
    stream     = $false
    max_tokens = $MaxTokens
    messages   = @(@{ role = 'user'; content = "bench seq=$seq reply with PONG" })
  } | ConvertTo-Json -Depth 6
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $resp = Invoke-WebRequest -Uri ($ApiBase + '/v1/chat/completions') -Method Post `
      -ContentType 'application/json' -Headers @{ Authorization = "Bearer $ServerKey" } `
      -Body $payload -UseBasicParsing -TimeoutSec 60
    $sw.Stop()
    $content = [string]$resp.Content
    $pt = $null; $ct = $null
    try { $j = $content | ConvertFrom-Json; if ($j.usage) { $pt = $j.usage.prompt_tokens; $ct = $j.usage.completion_tokens } } catch { }
    return [pscustomobject]@{ ok = $true; status = [int]$resp.StatusCode; ms = [int]$sw.ElapsedMilliseconds; body = $content; prompt = $pt; completion = $ct }
  } catch {
    $sw.Stop()
    $status = 0
    $text = $_.Exception.Message
    if ($_.Exception.Response) {
      try { $status = [int]$_.Exception.Response.StatusCode } catch { }
      try { $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream()); $text = $sr.ReadToEnd(); $sr.Close() } catch { }
    }
    return [pscustomobject]@{ ok = $false; status = $status; ms = [int]$sw.ElapsedMilliseconds; body = $text; prompt = $null; completion = $null }
  }
}

function Write-Summary {
  $rows = @()
  if (Test-Path -LiteralPath $ledger) {
    $rows = @(Get-Content -LiteralPath $ledger | Where-Object { $_ -match '\S' } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } })
  }
  $reqs = @($rows | Where-Object { $_.type -eq 'request' })
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('# Usage bench summary')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine(('generated: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')))
  [void]$sb.AppendLine(('ledger entries: {0}  requests: {1}' -f $rows.Count, $reqs.Count))
  if ($reqs.Count -eq 0) {
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('no requests logged yet')
    [IO.File]::WriteAllText($summary, $sb.ToString(), $utf8)
    Write-Output $sb.ToString()
    return
  }
  $groups = $reqs | Group-Object { if ($_.account) { $_.account } else { '(unknown)' } }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| account | requests | ok | fail | prompt | completion | first fail | prefixes |')
  [void]$sb.AppendLine('|---|---|---|---|---|---|---|---|')
  foreach ($g in $groups) {
    $ok = @($g.Group | Where-Object { $_.ok }).Count
    $fail = $g.Group.Count - $ok
    $pt = 0; $ct = 0
    foreach ($r in $g.Group) { if ($r.prompt) { $pt += [int]$r.prompt }; if ($r.completion) { $ct += [int]$r.completion } }
    $firstFail = ($g.Group | Where-Object { -not $_.ok } | Select-Object -First 1)
    $pfx = @($g.Group | Where-Object { $_.prefix64 } | ForEach-Object { $_.prefix64 } | Select-Object -Unique) -join ', '
    [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} |' -f `
      $g.Name, $g.Group.Count, $ok, $fail, $pt, $ct, $(if ($firstFail) { $firstFail.ts } else { '' }), $pfx))
  }
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## timeline')
  foreach ($r in $reqs) {
    [void]$sb.AppendLine(('{0}  {1,-12} status={2,-4} ok={3,-5} ms={4,-6} prompt={5} completion={6} prefix={7}' -f `
      $r.ts, $r.account, $r.status, $r.ok, $r.ms, $r.prompt, $r.completion, $r.prefix64))
  }
  [IO.File]::WriteAllText($summary, $sb.ToString(), $utf8)
  Write-Output $sb.ToString()
}

if ($Report) { Write-Summary; return }

if ($DryRun) {
  $st = Get-State
  $eg = Get-Egress
  Write-Output 'dry run (no requests sent)'
  Write-Output ('api    : ' + $ApiBase)
  Write-Output ('model  : ' + $Model)
  Write-Output ('account: ' + $(if ($st) { $st.active } else { '(state unreadable)' }))
  Write-Output ('egress : ' + $eg.ip + '  prefix=' + $eg.prefix64)
  Write-Output ('ledger : ' + $ledger)
  Write-Output ('control: ' + (Get-Control) + '  (file: ' + $controlFile + ')')
  return
}

$seq = 0
$consec = 0
$lastUpdated = $null
$lastEgress = $null
$iterSinceEgress = 0
$sessionStart = Get-Date

Add-Ledger @{ type = 'session_start'; api = $ApiBase; model = $Model; interval = $IntervalSeconds; max_tokens = $MaxTokens }

while ($true) {
  $ctl = Get-Control
  if ($ctl -eq 'stop') { Add-Ledger @{ type = 'session_stop'; requests = $seq }; break }
  if ($ctl -eq 'pause') { Start-Sleep -Seconds 2; continue }

  $st = Get-State
  if ($st -and $st.updated -ne $lastUpdated) {
    if ($lastUpdated) {
      $eg = Get-Egress
      Add-Ledger @{ type = 'rotation'; account = $st.active; state_updated = $st.updated; egress = $eg.ip; prefix64 = $eg.prefix64 }
      $lastEgress = $eg
      $iterSinceEgress = 0
    }
    $lastUpdated = $st.updated
  }

  $iterSinceEgress++
  if ($iterSinceEgress -ge 6 -or -not $lastEgress) {
    $lastEgress = Get-Egress
    $iterSinceEgress = 0
    Add-Ledger @{ type = 'egress'; ip = $lastEgress.ip; prefix64 = $lastEgress.prefix64 }
  }

  $seq++
  $r = Send-Probe $seq
  $account = $null
  if ($st) { $account = $st.active }
  $prefix = $null
  if ($lastEgress) { $prefix = $lastEgress.prefix64 }
  $snippet = ''
  if ($r.body) { $snippet = ([string]$r.body); if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) } }

  Add-Ledger @{ type = 'request'; seq = $seq; account = $account; prefix64 = $prefix; status = $r.status; ok = $r.ok; ms = $r.ms; prompt = $r.prompt; completion = $r.completion; snippet = $snippet }

  $sleep = $IntervalSeconds
  if ($r.ok) {
    if ($consec -gt 0) { Add-Ledger @{ type = 'recovered'; after_failures = $consec } }
    $consec = 0
  } else {
    $consec++
    if ($consec -eq $FailPauseThreshold) { Add-Ledger @{ type = 'block'; consecutive = $consec; status = $r.status } }
    if ($consec -ge $FailPauseThreshold) { $sleep = 20 }
  }

  if ($Once) { break }
  Start-Sleep -Seconds $sleep
}

Write-Output ('stopped after ' + $seq + ' requests; ledger: ' + $ledger)
