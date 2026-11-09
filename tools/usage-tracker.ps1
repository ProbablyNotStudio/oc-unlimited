[CmdletBinding()]
param(
  [string]$Root,
  [int]$MaxLines = 20000,
  [switch]$Json,
  [switch]$IncludeBurns
)

$ErrorActionPreference = 'Stop'

if (-not $Root -or -not (Test-Path -LiteralPath $Root)) {
  $scriptDir = $PSScriptRoot
  if (-not $scriptDir -and $MyInvocation.MyCommand.Path) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
  if ($scriptDir) { $Root = Split-Path -Parent $scriptDir } else { $Root = 'C:\Users\ace12\OneDrive\Desktop\OpenCode\oc-unlimited' }
}
$logPath = Join-Path $Root 'oc2api.log'
$burnsPath = Join-Path $Root 'wgcf-accounts\burns.log'
$apiUrl = 'http://127.0.0.1:8080'

function Get-Health {
  try {
    $r = Invoke-RestMethod -Uri ($apiUrl + '/healthz') -TimeoutSec 4
    [pscustomobject]@{
      ok            = $true
      ready         = [bool]$r.ready
      status        = [string]$r.status
      version       = [string]$r.version
      models        = [int]$r.models.exposed
      modelsTotal   = [int]$r.models.total
      anonymous     = [bool]$r.keys.anonymous
      proxiesTotal  = [int]$r.proxies.total
      proxiesHealthy= [int]$r.proxies.healthy
      warp          = [bool]($null -ne $r.warp)
      warpStatus    = if ($null -ne $r.warp) { [string]$r.warp.status } else { '' }
    }
  } catch {
    [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
  }
}

function Get-ExitName([string]$legs) {
  if ([string]::IsNullOrWhiteSpace($legs)) { return 'unknown' }
  if ($legs -match '@([^\s@]+)\s*$') { return $Matches[1] }
  return 'unknown'
}

function Get-LegsStatus([string]$legs) {
  if ([string]::IsNullOrWhiteSpace($legs)) { return $null }
  if ($legs -match '^[A-Za-z0-9_]+:(\d{3}):') { return [int]$Matches[1] }
  return $null
}

$events = New-Object System.Collections.Generic.List[object]
if (Test-Path -LiteralPath $logPath) {
  $lines = Get-Content -LiteralPath $logPath -Tail $MaxLines -ErrorAction SilentlyContinue
  foreach ($ln in $lines) {
    if ($ln -notmatch '"event":"request_routed"') { continue }
    try { $o = $ln | ConvertFrom-Json } catch { continue }
    try { $t = [datetimeoffset]::Parse($o.time).LocalDateTime } catch { continue }
    $legs = [string]$o.legs
    $inTok = 0
    if ($null -ne $o.'in') { $inTok = [int]$o.'in' }
    $events.Add([pscustomobject]@{
      time       = $t
      model      = [string]$o.model
      tier       = [string]$o.tier
      channel    = [string]$o.channel
      exit       = (Get-ExitName $legs)
      status     = [int]$o.status
      legsStatus = (Get-LegsStatus $legs)
      outcome    = [string]$o.outcome
      success    = ([string]$o.outcome -eq 'success')
      duration   = [int]$o.duration_ms
      attempts   = [int]$o.attempts
      input      = $inTok
      output     = [int]$o.out
      cached     = [int]$o.cached
      reasoning  = [int]$o.reasoning_tokens
    })
  }
}

$sorted = @($events | Sort-Object time)
$now = Get-Date
$todayStart = $now.Date
$todayEvents = @($sorted | Where-Object { $_.time -ge $todayStart })
$hourStart = $now.AddHours(-1)
$hourEvents = @($sorted | Where-Object { $_.time -ge $hourStart })

function Summarize([object[]]$evts) {
  $total = $evts.Count
  $succ = @($evts | Where-Object { $_.success }).Count
  $fail = $total - $succ
  $inp = 0; $outp = 0; $cached = 0; $reasoning = 0
  foreach ($e in $evts) {
    $inp += $e.input; $outp += $e.output; $cached += $e.cached; $reasoning += $e.reasoning
  }
  [pscustomobject]@{
    requests = $total
    success  = $succ
    failures = $fail
    rate     = if ($total -gt 0) { [math]::Round($succ / $total, 4) } else { 0 }
    input    = $inp
    output   = $outp
    cached   = $cached
    reasoning= $reasoning
    tokens   = $inp + $outp
  }
}

$today = Summarize $todayEvents
$hour  = Summarize $hourEvents

$perModel = @(
  $todayEvents | Group-Object model | ForEach-Object {
    $s = Summarize @($_.Group)
    [pscustomobject]@{
      model    = $_.Name
      requests = $s.requests
      success  = $s.success
      failures = $s.failures
      tokens   = $s.tokens
      output   = $s.output
    }
  } | Sort-Object requests -Descending
)

$perExit = @(
  $todayEvents | Group-Object exit | ForEach-Object {
    $s = Summarize @($_.Group)
    [pscustomobject]@{
      exit     = $_.Name
      requests = $s.requests
      success  = $s.success
      failures = $s.failures
    }
  } | Sort-Object requests -Descending
)

$rateHits = @($todayEvents | Where-Object { $_.status -eq 429 -or $_.legsStatus -eq 429 } |
  ForEach-Object { [pscustomobject]@{ time = $_.time.ToString('HH:mm:ss'); model = $_.model; exit = $_.exit; status = $_.status; legsStatus = $_.legsStatus } })

$block = $null
if ($sorted.Count -gt 0) {
  $last = $sorted[$sorted.Count - 1]
  if (-not $last.success) {
    $start = $last.time
    $count = 0
    for ($i = $sorted.Count - 1; $i -ge 0; $i--) {
      if ($sorted[$i].success) { break }
      $start = $sorted[$i].time
      $count++
    }
    $block = [pscustomobject]@{
      active         = $true
      since          = $start
      elapsedSeconds = [int]($now - $start).TotalSeconds
      failures       = $count
      lastStatus     = $last.status
      lastExit       = $last.exit
    }
  } else {
    $block = [pscustomobject]@{
      active         = $false
      lastSuccess    = $last.time
      idleSeconds    = [int]($now - $last.time).TotalSeconds
      lastExit       = $last.exit
    }
  }
}

$burns = @()
if ($IncludeBurns -and (Test-Path -LiteralPath $burnsPath)) {
  $burns = @(Get-Content -LiteralPath $burnsPath -ErrorAction SilentlyContinue | ForEach-Object {
    $parts = $_ -split "`t"
    if ($parts.Count -ge 4) {
      $burnTime = $parts[0]
      try { $burnTime = [datetimeoffset]::FromUnixTimeSeconds([int64]$parts[0]).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { }
      [pscustomobject]@{
        time    = $burnTime
        account = $parts[1]
        model   = $parts[2]
        status  = $parts[3]
      }
    }
  })
}

$health = Get-Health

$result = [pscustomobject]@{
  generatedAt = $now.ToString('yyyy-MM-dd HH:mm:ss zzz')
  logPath     = $logPath
  logEvents   = $sorted.Count
  firstEvent  = if ($sorted.Count -gt 0) { $sorted[0].time.ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
  lastEvent   = if ($sorted.Count -gt 0) { $sorted[$sorted.Count-1].time.ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
  health      = $health
  block       = $block
  today       = $today
  lastHour    = $hour
  perModel    = $perModel
  perExit     = $perExit
  rateHits    = $rateHits
  burns       = $burns
}

if ($Json) {
  $result | ConvertTo-Json -Depth 6
  return
}

Write-Output ('OpenCode Unlimited usage  ' + $result.generatedAt)
Write-Output ('log: ' + $logPath + '  events=' + $result.logEvents)
if ($health.ok) {
  Write-Output ('gateway: ready={0} status={1} {2} models={3}/{4} anon={5} proxies={6}/{7} warp={8}' -f `
    $health.ready, $health.status, $health.version, $health.models, $health.modelsTotal, `
    $health.anonymous, $health.proxiesHealthy, $health.proxiesTotal, $(if ($health.warp) { $health.warpStatus } else { 'off' }))
} else {
  Write-Output ('gateway: unreachable (' + $health.error + ')')
}
Write-Output ''
Write-Output 'today:'
Write-Output ('  requests={0} success={1} failures={2} rate={3:P1}' -f $today.requests, $today.success, $today.failures, $today.rate)
Write-Output ('  tokens in={0} out={1} total={2} cached={3} reasoning={4}' -f $today.input, $today.output, $today.tokens, $today.cached, $today.reasoning)
Write-Output ('last hour: requests={0} success={1} failures={2}' -f $hour.requests, $hour.success, $hour.failures)

Write-Output ''
if ($block) {
  if ($block.active) {
    Write-Output ('status: BLOCKED since {0} ({1}s, {2} failed) last={3}@{4}' -f $block.since.ToString('HH:mm:ss'), $block.elapsedSeconds, $block.failures, $block.lastStatus, $block.lastExit)
  } else {
    Write-Output ('status: healthy, last success {0} ({1}s ago) via {2}' -f $block.lastSuccess.ToString('HH:mm:ss'), $block.idleSeconds, $block.lastExit)
  }
} else {
  Write-Output 'status: no requests in log'
}

if ($perExit.Count -gt 0) {
  Write-Output ''
  Write-Output 'exits today:'
  foreach ($x in $perExit) {
    Write-Output ('  {0,-10} requests={1} success={2} failures={3}' -f $x.exit, $x.requests, $x.success, $x.failures)
  }
}

if ($perModel.Count -gt 0) {
  Write-Output ''
  Write-Output 'models today:'
  foreach ($m in $perModel) {
    Write-Output ('  {0,-32} requests={1} success={2} failures={3} out={4} total={5}' -f $m.model, $m.requests, $m.success, $m.failures, $m.output, $m.tokens)
  }
}

if ($rateHits.Count -gt 0) {
  Write-Output ''
  Write-Output ('429 events today: ' + $rateHits.Count)
  foreach ($h in $rateHits) {
    Write-Output ('  {0} {1} @{2} status={3} legs={4}' -f $h.time, $h.model, $h.exit, $h.status, $h.legsStatus)
  }
}

if ($IncludeBurns -and $burns.Count -gt 0) {
  Write-Output ''
  Write-Output ('burns.log entries: ' + $burns.Count)
  foreach ($b in $burns | Select-Object -Last 10) {
    Write-Output ('  {0} {1} {2} {3}' -f $b.time, $b.account, $b.model, $b.status)
  }
}
