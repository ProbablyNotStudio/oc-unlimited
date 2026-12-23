<#
  usque-capacity.ps1 - measure free-lane capacity across the usque exits.

  Fires N independent sessions at the local gateway, each with its own
  x-session-id, and stops a session at its first 429. Distinct session ids keep
  the gateway from pinning every client to the same preferred proxy, so the
  result shows how the load actually spreads across the lane.

  Without -Run it prints the plan and exits. With -Run it spends free quota.

  Examples:
    .\tools\usque-capacity.ps1
    .\tools\usque-capacity.ps1 -Run -Sessions 6 -Requests 10
    .\tools\usque-capacity.ps1 -Run -Sessions 1 -Requests 30 -OutFile one-exit.csv
#>
[CmdletBinding()]
param(
  [int]$Sessions = 6,
  [int]$Requests = 12,
  [string]$Model = 'deepseek-v4.1-flash-free',
  [string]$BaseUrl = 'http://127.0.0.1:8090',
  [string]$OutFile = '',
  [switch]$Run
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:NO_PROXY = '*'

if ($Sessions -lt 1) { throw 'Sessions must be >= 1' }
if ($Requests -lt 1) { throw 'Requests must be >= 1' }

function Get-GatewayHealth {
  try { return Invoke-RestMethod -Uri ($BaseUrl + '/healthz') -TimeoutSec 10 } catch { return $null }
}

function Get-ExitIp {
  param([int]$Port)
  $oldNo = $env:NO_PROXY
  $oldHttp = $env:HTTP_PROXY
  $oldHttps = $env:HTTPS_PROXY
  try {
    $env:NO_PROXY = ''
    $env:HTTP_PROXY = ''
    $env:HTTPS_PROXY = ''
    # The A-record trace resolves to the shared WARP IPv4 NAT, identical for
    # every exit. The IPv6 literal traces per-device /64 egress, so probe it
    # first and fall back to the A-record only when it fails.
    $trace = (& curl.exe -s --max-time 15 --socks5-hostname ('127.0.0.1:' + $Port) 'https://[2606:4700:4700::1111]/cdn-cgi/trace' 2>$null | Out-String)
    if ($trace -notmatch '(?m)^ip=') {
      $trace = (& curl.exe -s --max-time 15 --socks5-hostname ('127.0.0.1:' + $Port) 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null | Out-String)
    }
  } finally {
    if ($null -eq $oldNo) { Remove-Item Env:NO_PROXY -ErrorAction SilentlyContinue } else { $env:NO_PROXY = $oldNo }
    if ($null -eq $oldHttp) { Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue } else { $env:HTTP_PROXY = $oldHttp }
    if ($null -eq $oldHttps) { Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue } else { $env:HTTPS_PROXY = $oldHttps }
  }
  foreach ($line in ($trace -split "`n")) {
    if ($line.Trim() -match '^ip=(.+)$') { return $matches[1] }
  }
  return ''
}

# The gateway requires a server key; without it every request is a 401.
$configPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'
$key = ''
if (Test-Path -LiteralPath $configPath) {
  try {
    $cfg = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    if ($cfg.server_keys -and @($cfg.server_keys).Count -gt 0) { $key = [string]@($cfg.server_keys)[0] }
  } catch {}
}

function Invoke-CapacitySession {
  param([string]$Base, [string]$ModelId, [string]$Sid, [int]$Count, [string]$Key)
  $uri = $Base + '/v1/chat/completions'
  $payload = @{
    model      = $ModelId
    messages   = @(@{ role = 'user'; content = 'Reply with the single word: pong' })
    max_tokens = 8
    stream     = $false
  } | ConvertTo-Json -Depth 5 -Compress
  $headers = @{ 'x-session-id' = $Sid }
  if ($Key) { $headers['Authorization'] = "Bearer $Key" }
  $rows = @()
  for ($i = 1; $i -le $Count; $i++) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $code = 0
    $err = ''
    try {
      $r = Invoke-WebRequest -Uri $uri -Method Post -Body $payload -ContentType 'application/json' -Headers $headers -TimeoutSec 60 -UseBasicParsing
      $code = [int]$r.StatusCode
    } catch {
      $resp = $_.Exception.Response
      if ($resp) {
        try { $code = [int]$resp.StatusCode } catch { $code = -1 }
      } else {
        $code = -1
        $err = $_.Exception.Message
      }
      if ($code -eq 429 -and $resp -and -not $err) {
        try {
          $reader = New-Object IO.StreamReader($resp.GetResponseStream())
          $err = $reader.ReadToEnd()
          $reader.Close()
        } catch {}
      }
    }
    $sw.Stop()
    $rows += [pscustomobject]@{
      Session = $Sid
      Attempt = $i
      Status  = $code
      Ms      = [int]$sw.ElapsedMilliseconds
      Error   = $err
    }
    if ($code -eq 429) { break }
  }
  return $rows
}

$health = Get-GatewayHealth
if (-not $health) { throw "gateway did not answer $BaseUrl/healthz" }
$proxyText = 'n/a'
if ($health.proxies) { $proxyText = ('{0}/{1}' -f $health.proxies.healthy, $health.proxies.total) }
$anon = if ($health.keys) { $health.keys.anonymous } else { $null }
$exposed = if ($health.models) { $health.models.exposed } else { $null }
Write-Host ('gateway {0} ready={1} anonymous={2} exposed={3} proxies={4}' -f $health.version, $health.ready, $anon, $exposed, $proxyText)

$statePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'usque-pool.json'
if (-not (Test-Path -LiteralPath $statePath)) {
  $statePath = Join-Path $env:LOCALAPPDATA 'oc-unlimited\usque-pool.json'
}
$ports = @()
if (Test-Path -LiteralPath $statePath) {
  try {
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    $ports = @($state.exits | ForEach-Object { [int]$_.port })
    Write-Host ('lane enabled={0} auto={1} exits={2}' -f $state.enabled, $state.auto, $ports.Count)
  } catch {
    Write-Host ('lane state unreadable: ' + $_.Exception.Message)
  }
} else {
  Write-Host 'lane state not found; measuring through whatever the gateway uses'
}
if ($ports.Count -gt 0) {
  foreach ($p in $ports) {
    $ip = Get-ExitIp -Port $p
    $subnet = if ($ip -and ($ip -split ':').Count -ge 4) { (($ip -split ':')[0..3] -join ':') } else { $ip }
    Write-Host ('  port {0} -> {1} ({2})' -f $p, $ip, $subnet)
  }
}

$plan = 'plan: {0} session(s) x up to {1} request(s) against {2}' -f $Sessions, $Requests, $Model
if (-not $Run) {
  Write-Host $plan
  Write-Host 'dry run: pass -Run to spend quota and collect the CSV'
  exit 0
}

Write-Host $plan
$jobs = @()
$started = Get-Date
for ($s = 1; $s -le $Sessions; $s++) {
  $sid = 'cap-' + [guid]::NewGuid().ToString('N')
  $jobs += Start-Job -ScriptBlock ${function:Invoke-CapacitySession} -ArgumentList $BaseUrl, $Model, $sid, $Requests, $key
}
$null = Wait-Job -Job $jobs -Timeout 900
$rows = @()
foreach ($j in $jobs) {
  try { $rows += @(Receive-Job -Job $j -ErrorAction SilentlyContinue) } catch {}
  Remove-Job -Job $j -Force -ErrorAction SilentlyContinue
}

if ($rows.Count -eq 0) {
  Write-Host 'no results; the jobs timed out or failed'
  exit 1
}

$csv = if ($OutFile) { $OutFile } else { 'usque-capacity-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.csv' }
$rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
$rows | Sort-Object Session, Attempt | Format-Table -AutoSize Session, Attempt, Status, Ms

$ok = @($rows | Where-Object { $_.Status -eq 200 }).Count
$limited = @($rows | Where-Object { $_.Status -eq 429 }).Count
$other = @($rows | Where-Object { $_.Status -ne 200 -and $_.Status -ne 429 }).Count
$elapsed = [int]((Get-Date) - $started).TotalSeconds
Write-Host ('total={0} ok={1} 429={2} other={3} elapsed={4}s' -f $rows.Count, $ok, $limited, $other, $elapsed)
foreach ($g in ($rows | Group-Object Session)) {
  $first429 = @($g.Group | Where-Object { $_.Status -eq 429 } | Select-Object -First 1)
  $lastOk = @($g.Group | Where-Object { $_.Status -eq 200 }).Count
  $when = if ($first429.Count -gt 0) { 'attempt ' + $first429[0].Attempt } else { 'none' }
  Write-Host ('  session {0}: ok={1} first429={2}' -f $g.Name, $lastOk, $when)
}
Write-Host ('csv: ' + (Resolve-Path -LiteralPath $csv).Path)
