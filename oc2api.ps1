<#
  oc2api - Windows manager for the opencode2api unlimited-free gateway.

  The gateway runs a local OpenAI-compatible endpoint on 127.0.0.1:8080 that
  serves OpenCode's free models through the anonymous lane (no account, no key),
  rotating its own userspace Cloudflare WARP IPv6 exits. Free quota is scoped to
  the egress block, so a fresh WARP /64 means a fresh bucket.

  Usage:
    oc2api.cmd start           start the gateway (background, hidden)
    oc2api.cmd stop            stop it
    oc2api.cmd restart         restart
    oc2api.cmd status          health, WARP pool, exposed models
    oc2api.cmd test [model]    send a test prompt through the gateway
    oc2api.cmd logs            tail the gateway log
    oc2api.cmd run [args...]   ensure it is up, then open OpenCode
#>
[CmdletBinding()]
param(
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]] $Args
)

$ErrorActionPreference = 'Stop'
$root    = $PSScriptRoot
$config  = Join-Path $root 'config.json'
$pidFile = Join-Path $root 'oc2api.pid'
$logFile = Join-Path $root 'oc2api.log'
$apiUrl  = 'http://127.0.0.1:8080'
# Single source of truth for the key: config.json server_keys[0].
$apiKey  = 'local-test-key'
if (Test-Path $config) {
  try {
    $cfgJson = Get-Content $config -Raw | ConvertFrom-Json
    if ($cfgJson.server_keys -and @($cfgJson.server_keys).Count -gt 0) {
      $apiKey = [string]@($cfgJson.server_keys)[0]
    }
  } catch {}
}
$modelsFile = Join-Path $root 'models.txt'

$exe = Join-Path $root 'opencode2api_v1.4.7_windows_amd64\opencode2api.exe'
if (-not (Test-Path $exe)) {
  $found = Get-ChildItem $root -Recurse -Filter 'opencode2api.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($found) { $exe = $found.FullName }
}
$defaultExe = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe'
$wgcfExe  = Join-Path $root 'wgcf\wgcf.exe'
$wgcfDir  = Join-Path $root 'wgcf-accounts'

function Write-Info($m) { Write-Host "[oc2api] $m" -ForegroundColor DarkGray }
function Write-Ok  ($m) { Write-Host "[oc2api] $m" -ForegroundColor Green }
function Write-Warn($m) { Write-Host "[oc2api] $m" -ForegroundColor Yellow }
function Write-Err ($m) { Write-Host "[oc2api] $m" -ForegroundColor Red }

# The gateway manages its own WARP tunnel; an inherited HTTP proxy would fight it.
function Clear-ProxyEnv {
  Remove-Item env:HTTP_PROXY,env:HTTPS_PROXY,env:ALL_PROXY,env:PROXY,env:ACTIVE_PROXY,env:OC_TPROXY -ErrorAction SilentlyContinue
  $env:NO_PROXY = '*'
}

# Poll a condition so rotation waits only as long as the tunnel actually needs.
# The timeout keeps the old fixed sleep as a ceiling, never a floor.
function Wait-Until {
  param([scriptblock]$Condition, [int]$TimeoutSec = 8, [int]$IntervalMs = 250)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    if (& $Condition) { return $true }
    Start-Sleep -Milliseconds $IntervalMs
  }
  return [bool](& $Condition)
}

function Get-GatewayPid {
  if (Test-Path $pidFile) {
    $rawPid = Get-Content $pidFile -Raw -ErrorAction SilentlyContinue
    $p = if ($null -ne $rawPid) { $rawPid.Trim() } else { '' }
    if ($p -match '^\d+$') {
      $proc = Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -eq 'opencode2api') {
        # A recycled PID must never be mistaken for the gateway and killed.
        $path = $null
        try { $path = $proc.Path } catch {}
        if (-not $path -or $path -eq $exe) { return [int]$p }
      }
    }
  }
  $proc = Get-Process opencode2api -ErrorAction SilentlyContinue | Where-Object {
    try { -not $_.Path -or $_.Path -eq $exe } catch { $false }
  } | Select-Object -First 1
  if ($proc) { return $proc.Id }
  return 0
}

function Get-Health {
  try { return (& curl.exe -s --noproxy '*' --max-time 8 "$apiUrl/healthz" 2>$null | Out-String) } catch { return '' }
}

function Wait-Health([int]$timeoutSec) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $timeoutSec) {
    $h = Get-Health
    if ($h -and $h -match '"ready"\s*:\s*true') { return $true }
    Start-Sleep -Milliseconds 1000
  }
  return $false
}

# The gateway appends to its stdout log forever. Rotate before each spawn (the
# file is closed then) so a long-lived install cannot fill the disk.
function Rotate-Log([string]$Path, [int64]$MaxBytes = 20971520) {
  try {
    if ((Test-Path $Path) -and ((Get-Item $Path).Length -gt $MaxBytes)) {
      Move-Item -LiteralPath $Path -Destination "$Path.1" -Force
    }
  } catch {}
}

function Start-Gateway {
  $existing = Get-GatewayPid
  if ($existing) {
    $h = Get-Health
    if ($h -and $h -match '"ready"\s*:\s*true') { Write-Ok "already running (PID $existing)"; return $true }
    # A process still inside its WARP warm-up window is not stale. Killing it
    # here capped WARP initialisation at 90s and made the boot retry thrash.
    $ageSec = -1
    try { $ageSec = [int]((Get-Date) - (Get-Process -Id $existing -ErrorAction Stop).StartTime).TotalSeconds } catch {}
    if ($ageSec -ge 0 -and $ageSec -lt 300) {
      Write-Info ("gateway is still starting (PID {0}, {1}s); leaving it up" -f $existing, $ageSec)
      return $false
    }
    Write-Warn "stale process (PID $existing); restarting"
    Stop-Gateway | Out-Null
  }

  if (-not (Test-Path $exe))    { Write-Err "gateway binary not found under $root"; return $false }
  if (-not (Test-Path $config)) { Write-Err "config.json not found under $root"; return $false }
  if (-not (Test-GatewayWarpCoexistence)) { return $false }

  Clear-ProxyEnv
  Write-Info 'starting gateway (WARP registration takes a few seconds)...'
  Rotate-Log $logFile
  Rotate-Log "$logFile.err"
  $proc = Start-Process -FilePath $exe -ArgumentList @('-config', $config) `
            -WorkingDirectory $root -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $logFile -RedirectStandardError "$logFile.err"
  $proc.Id | Set-Content $pidFile -Encoding ASCII

  if (Wait-Health 90) {
    Write-Ok "gateway ready (PID $($proc.Id)) on $apiUrl"
    return $true
  }
  # Leave it running: WARP may simply need longer than the wait window. The
  # panel's boot retry will find a young process and leave it alone.
  Write-Err 'gateway did not become ready within 90s; leaving it running to finish WARP'
  if (Test-Path "$logFile.err") { Get-Content "$logFile.err" -Tail 10 | ForEach-Object { "    $_" } }
  return $false
}

function Stop-Gateway {
  $p = Get-GatewayPid
  if (-not $p) { Write-Info 'not running'; return }
  try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Ok "stopped (PID $p)" }
  catch { Write-Warn "could not stop PID $p : $($_.Exception.Message)" }
  # Only touch processes running this tool's binary - other installs are not ours.
  Get-Process opencode2api -ErrorAction SilentlyContinue | Where-Object {
    try { -not $_.Path -or $_.Path -eq $exe } catch { $false }
  } | Stop-Process -Force -ErrorAction SilentlyContinue
  Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

function Show-Status {
  $p = Get-GatewayPid
  if (-not $p) { Write-Warn 'gateway: STOPPED'; return }
  Write-Ok "gateway: RUNNING (PID $p)"
  $h = Get-Health
  if (-not $h) { Write-Warn '  /healthz unreachable'; return }
  try {
    $j = $h | ConvertFrom-Json
    if ($j.warp) {
      Write-Host ("  WARP       : {0}  stack={1} exits={2} active={3} standby={4} cooling={5}" -f `
        $j.warp.status, $j.warp.stack, $j.warp.size, $j.warp.active, $j.warp.standby, $j.warp.cooling)
    } else {
      if (Get-GatewayWarpEnabled) {
        Write-Warn '  WARP       : enabled but /healthz has no WARP block yet (starting or exhausted)'
      } else {
        $egress = if ((Get-WgcfTunnelServiceStatus) -eq 'Running') { 'off (egress via wgcf tunnel)' } else { 'off (system direct route)' }
        Write-Host ("  WARP       : {0}" -f $egress)
      }
    }
    if (-not (Test-GatewayWarpCoexistence -Quiet)) {
      Write-Host '  EGRESS     : CONFLICT - warp.enabled=true while the wgcf tunnel is Running' -ForegroundColor Red
    }
    Write-Host ("  Free models: {0} exposed / {1} upstream" -f $j.models.exposed, $j.models.total)
    Write-Host ("  Anonymous  : {0}" -f $j.keys.anonymous)
    Write-Host ("  API base   : {0}/v1" -f $apiUrl)
    Write-Host  "  Dashboard  : http://127.0.0.1:8081"
  } catch { Write-Host $h }
}

function Test-Chat([string]$model) {
  if (-not $model) { $model = 'deepseek-v4.1-flash-free' }
  if (-not (Get-GatewayPid)) { Write-Err 'gateway is not running (start it first)'; return }
  Write-Info "sending test prompt to '$model'..."
  # generous budget: reasoning models (glm, beam) spend the first tokens thinking
  $body = @{ model = $model; messages = @(@{ role = 'user'; content = 'reply with exactly: PONG' }); max_tokens = 400 } | ConvertTo-Json -Depth 6 -Compress
  $tmp = [IO.Path]::GetTempFileName()
  Set-Content $tmp $body -NoNewline
  $out = & curl.exe -sS --noproxy '*' --connect-timeout 8 --max-time 35 -H "Authorization: Bearer $apiKey" -H 'Content-Type: application/json' -X POST --data-binary "@$tmp" "$apiUrl/v1/chat/completions" 2>&1
  $curlExit = $LASTEXITCODE
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  if ($curlExit -ne 0) {
    Write-Err ("test request failed (curl exit {0}); stopped after 35s. Check gateway WARP egress and upstream logs." -f $curlExit)
    if ($out) { Write-Host ($out | Out-String).Trim() }
    return
  }
  try {
    $j = $out | ConvertFrom-Json
    if ($j.error) { Write-Err ("upstream: " + $j.error.message); return }
    $txt = $j.choices[0].message.content
    Write-Ok ("reply: " + ("$txt".Trim()))
    Write-Host ("  usage: prompt={0} completion={1}" -f $j.usage.prompt_tokens, $j.usage.completion_tokens) -ForegroundColor DarkGray
  } catch {
    Write-Err "unexpected response:"
    Write-Host $out
  }
}

function Test-ChatRaw([string]$model) {
  $body = @{ model = $model; messages = @(@{ role = 'user'; content = 'reply with exactly: PONG' }); max_tokens = 400 } | ConvertTo-Json -Depth 6 -Compress
  $tmp = [IO.Path]::GetTempFileName()
  Set-Content $tmp $body -NoNewline
  $out = & curl.exe -s --noproxy '*' --max-time 90 -H "Authorization: Bearer $apiKey" -H 'Content-Type: application/json' -X POST --data-binary "@$tmp" "$apiUrl/v1/chat/completions" 2>$null
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  if ("$out" -match '"content"') { return '200' }
  if ("$out" -match 'Free usage limit') { return '429' }
  return 'ERR'
}

function Get-ModelList {
  $list = @()
  if (Test-Path $modelsFile) {
    $list = @(Get-Content $modelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
  }
  if ($list.Count -eq 0) {
    $list = @('deepseek-v4.1-flash-free', 'big-pickle')
  }
  return $list
}

# The gateway is the source of truth for which free models it can serve right
# now. models.txt drifted (9 lines vs 11 exposed), so the picker and testall
# were silently missing iceman-free and inkling-2-small-free.
function Get-LiveModels {
  if ($env:OC_UNLIMITED_SELFTEST_LIVE) {
    return @($env:OC_UNLIMITED_SELFTEST_LIVE -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  }
  $tmp = [IO.Path]::GetTempFileName()
  try {
    & curl.exe -s --noproxy '*' --max-time 10 -H "Authorization: Bearer $apiKey" `
      --output $tmp "$apiUrl/v1/models" 2>$null | Out-Null
    $j = Get-Content $tmp -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
    if ($j -and $j.data) { return @($j.data | ForEach-Object { [string]$_.id } | Where-Object { $_ }) }
  } catch {} finally {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  }
  return @()
}

function Sync-Models {
  param([string]$Path = '', [switch]$Quiet)
  if (-not $Path) { $Path = $modelsFile }
  $live = @(Get-LiveModels | Select-Object -Unique)
  if ($live.Count -eq 0) {
    if (-not $Quiet) { Write-Err 'could not read /v1/models (is the gateway running?)' }
    return $false
  }
  # Keep deepseek first (the safe fallback) and sort the rest for stable output.
  $ordered = @()
  if ($live -contains 'deepseek-v4.1-flash-free') { $ordered += 'deepseek-v4.1-flash-free' }
  $ordered += @($live | Where-Object { $_ -ne 'deepseek-v4.1-flash-free' } | Sort-Object)
  $old = @()
  $header = @()
  if (Test-Path $Path) {
    $raw = @(Get-Content $Path)
    $header = @($raw | Where-Object { $_ -match '^\s*#' -and $_ -ne '' })
    $old = @($raw | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
  }
  $changed = (($old -join "`n") -ne ($ordered -join "`n"))
  if ($changed) {
    $tmp = "$Path.tmp"
    # models.txt is UTF-8 no-BOM + LF; Set-Content would add a BOM and CRLF.
    $body = @($header) + @($ordered)
    $text = ($body -join "`n") + "`n"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
  }
  if (-not $Quiet) {
    if ($changed) {
      $added = @($ordered | Where-Object { $old -notcontains $_ })
      $removed = @($old | Where-Object { $ordered -notcontains $_ })
      Write-Ok ("models synced: {0} exposed" -f $ordered.Count)
      if ($added.Count) { Write-Info ("  added: " + ($added -join ', ')) }
      if ($removed.Count) { Write-Info ("  removed: " + ($removed -join ', ')) }
    } else {
      Write-Ok ("models already current ({0})" -f $ordered.Count)
    }
  }
  return $true
}

function Show-Logs {
  if (Test-Path $logFile) { Get-Content $logFile -Tail 35 }
  else { Write-Warn "no log at $logFile" }
}

# ---- fresh WARP block ----------------------------------------------------
# The free quota is scoped to the egress /64 block, so a fresh WARP
# registration that lands on a different block means a fresh bucket.
# Blocks are shared, so some are pre-burned: rotate, test, rotate again.
# This touches the SYSTEM Cloudflare WARP client (MASQUE), not the gateway's
# own tunnel - which is why the test goes through the system path.

# Models are bare in this repo (models.txt) but callers may hand us a fully
# qualified id ("opencode/foo", "opencode-unlimited/foo#high"). Normalize so a
# bad/qualified model can never be mistaken for a burned WARP block.
function Normalize-Model([string]$Model) {
  if (-not $Model) { return 'deepseek-v4.1-flash-free' }
  $m = $Model.Trim()
  $m = ($m -split '#')[0].Trim()
  $m = $m -replace '^(opencode-unlimited|opencode)/', ''
  if (-not $m) { return 'deepseek-v4.1-flash-free' }
  return $m
}

# Cache the model ids the real `opencode` client actually serves. A bad or
# truncated picker value is rejected here, before it ever reaches the client,
# so no more `opencode/d` sessions are created.
$script:RealModelIds = $null
function Get-RealModelIds {
  if ($null -ne $script:RealModelIds) { return $script:RealModelIds }
  $exe = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
  try {
    $out = & $exe models 2>$null
    $script:RealModelIds = @($out | Where-Object { $_ -match '^opencode/' } | ForEach-Object { ($_ -split '/', 2)[1] })
  } catch { $script:RealModelIds = @() }
  return $script:RealModelIds
}

# Coerce whatever the caller handed us into a model the real client can serve.
# Anything unrecognised (e.g. the old bogus `d`) is replaced with deepseek, so
# no `opencode/d` probe session can ever be created again.
function Resolve-Model([string]$Model) {
  $m = Normalize-Model $Model
  $real = Get-RealModelIds
  if ($real.Count -gt 0) {
    if ($real -contains $m) { return $m }
    return 'deepseek-v4.1-flash-free'
  }
  # client listing failed; fall back to the shared list
  $known = Get-ModelList
  if ($known -contains $m) { return $m }
  return 'deepseek-v4.1-flash-free'
}

# cheap accurate check. It MUST be the real client: curl gets bucketed
# differently (TLS fingerprint), returning 429 on blocks where opencode
# answers 200 - verified on this machine. ~6-10s, creates an archived
# throwaway session. Returns 200 | 429 | MODEL | ERR. A model error must never
# be reported as a burned block.
function Test-SystemBlock([string]$model) {
  $model = Normalize-Model $model
  $real = Get-RealModelIds
  if ($real.Count -gt 0 -and ($real -notcontains $model)) { return 'MODEL' }
  $exe = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
  # A probe must never write into the user's real session DB. OPENCODE_DB
  # points the private server at a throwaway database; --standalone stops the
  # probe from being routed through the user's long-running background service
  # (which would ignore our env and use the real DB anyway).
  $probeDir = Join-Path ([IO.Path]::GetTempPath()) 'oc-unlimited-probe'
  $probeDb = Join-Path $probeDir 'probe.db'
  $oldDb = $env:OPENCODE_DB
  $o = ''
  $dropProbeDb = {
    foreach ($suffix in @('', '-shm', '-wal')) {
      try { if (Test-Path ($probeDb + $suffix)) { Remove-Item ($probeDb + $suffix) -Force -ErrorAction Stop } } catch {}
    }
  }
  try {
    if (-not (Test-Path $probeDir)) { New-Item -ItemType Directory -Force -Path $probeDir | Out-Null }
    # Reuse the throwaway probe DB across accounts so opencode does not re-run its
    # migrations on every probe. It is rebuilt when stale (>6h), oversized (>16 MB),
    # or after an ambiguous failure, so a corrupt/locked DB cannot wedge probing.
    # The real session DB is never touched: OPENCODE_DB still points here.
    $reuse = $false
    if (Test-Path -LiteralPath $probeDb) {
      try {
        $fi = Get-Item -LiteralPath $probeDb
        $reuse = ($fi.Length -le (16 * 1MB)) -and (((Get-Date) - $fi.LastWriteTime).TotalHours -lt 6)
      } catch { $reuse = $false }
    }
    if (-not $reuse) { & $dropProbeDb }
    $env:OPENCODE_DB = $probeDb
    $o = (& $exe run --standalone --archived -m ("opencode/" + $model) --format json 'a' 2>&1 | Out-String)
  } catch {} finally {
    if ($null -eq $oldDb) { Remove-Item Env:\OPENCODE_DB -ErrorAction SilentlyContinue }
    else { $env:OPENCODE_DB = $oldDb }
  }
  if ($o -match '"text"') { return '200' }
  if ($o -match 'Free usage limit') { return '429' }
  if ($o -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return 'MODEL' }
  # Ambiguous failure: drop the throwaway DB so the next probe rebuilds it clean.
  & $dropProbeDb
  return 'ERR'
}

# Probe the current block once, with a deepseek fallback when the requested
# model is not available to the real client. The bucket is keyed by the egress
# /64, so deepseek is a valid freshness probe even when the user picked a
# model the official client no longer recognises.
function Invoke-BlockProbe([string]$Model) {
  $m = Normalize-Model $Model
  $code = Test-SystemBlock $m
  $fallback = $null
  if ($code -eq 'MODEL' -and $m -ne 'deepseek-v4.1-flash-free') {
    Write-Warn ("model '{0}' is not available to the opencode client - checking the block with deepseek-v4.1-flash-free" -f $m)
    $fallback = $m
    $m = 'deepseek-v4.1-flash-free'
    $code = Test-SystemBlock $m
  }
  return [pscustomobject]@{ Code = $code; Model = $m; Fallback = $fallback }
}

# Cloudflare cdn-cgi/trace prints one ip= line. Select-String returned MatchInfo
# objects, so the old -replace left an array (or nothing) in $ip and `-f` threw
# on System.Object[] / a zero-length argument list. Return one scalar string,
# empty when the trace has no ip= line.
function ConvertFrom-TraceIp {
  param([string[]]$Lines)
  foreach ($ln in @($Lines)) {
    if ($ln -match '^ip=(.+)$') { return [string]$Matches[1].Trim() }
  }
  return ''
}

function Reset-WarpBlock {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$MaxCycles = 10)
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (-not (Test-Path $warp)) { Write-Err 'warp-cli not found'; return $false }

  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  # pre-flight: don't rotate for a model the client cannot test, and don't
  # rotate at all when the current block is already clean.
  $probe = Invoke-BlockProbe $Model
  if ($probe.Code -eq '200') {
    Write-Ok ("current block is already clean for opencode/{0} - no rotation needed" -f $probe.Model)
    $ErrorActionPreference = $prev
    return $true
  }
  if ($probe.Code -eq 'MODEL') {
    Write-Err ("model '{0}' is not available to the opencode client; cannot validate a block. Pick a model from models.txt." -f (Normalize-Model $Model))
    $ErrorActionPreference = $prev
    return $false
  }
  $Model = $probe.Model

  # A wgcf WireGuard tunnel owns the default route while it is up, so warp-cli
  # cannot change the egress until it is removed.
  $st = Read-WgcfState
  if ($st.method -eq 'wireguard' -or $st.method -eq 'wg-quick') {
    Write-Info 'removing active wgcf tunnel so warp-cli can rotate the route...'
    Stop-WgcfWireGuardTunnel
    if (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
      & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
    }
    # Keep the recorded account so a later wgcf attempt can still restore it;
    # `method='warp-cli'` already tells the panel not to auto-resume it.
    Write-WgcfState $st.active 'warp-cli'
  }

  for ($i = 1; $i -le $MaxCycles; $i++) {
    Write-Info ("cycle {0}/{1}: rotating WARP registration..." -f $i, $MaxCycles)
    & $warp --accept-tos registration delete *>$null
    # Delete is synchronous; only wait when the client still reports Connected.
    [void](Wait-Until ({ -not ((& $warp --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected') }.GetNewClosure()) 4 250)
    & $warp --accept-tos registration new *>$null
    & $warp --accept-tos connect *>$null
    # Connect usually settles in 1-3 s; poll instead of sleeping the full 8 s.
    $connected = Wait-Until ({
      ((& $warp --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected')
    }.GetNewClosure()) 10 400
    if (-not $connected) {
      # One retry covers a registration that was not ready on the first connect.
      & $warp --accept-tos connect *>$null
      $connected = Wait-Until ({
        ((& $warp --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected')
      }.GetNewClosure()) 8 400
    }
    if (-not $connected) { Write-Warn '  not connected, retrying'; continue }

    $trace = @(& curl.exe -s -x 'http://127.0.0.1:40000' --max-time 8 `
            https://www.cloudflare.com/cdn-cgi/trace 2>$null)
    $ip = ConvertFrom-TraceIp $trace
    $code = Test-SystemBlock $Model

    if ($code -eq '200') {
      Write-Ok ("clean block: {0}" -f $ip)
      Write-Ok ("opencode/{0} is live on this block." -f $Model)
      $ErrorActionPreference = $prev
      return $true
    }
    if ($code -eq 'MODEL') {
      Write-Err ("model '{0}' became unavailable mid-rotation; stopping before anything is marked burned" -f $Model)
      $ErrorActionPreference = $prev
      return $false
    }
    Write-Warn ("  {0} on {1} - burned, rotating again" -f $code, $ip)
  }

  $ErrorActionPreference = $prev
  Write-Err ("no clean block after {0} cycles. WARP's pool may be saturated; try again later." -f $MaxCycles)
  return $false
}

# ---------------------------------------------------------------- wgcf multi-account WARP
# wgcf (ViRb3/wgcf) registers independent Cloudflare WARP accounts and emits
# standard WireGuard profiles. Each account gets its own IPv6 /64 block, so a
# pool of pre-registered accounts = instant rotation without re-registering.
function Test-Wgcf {
  if (-not (Test-Path $wgcfExe)) { return $false }
  try {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & $wgcfExe 2>&1 | Out-String
    $ErrorActionPreference = $prev
    return ($out -match 'register|generate|status')
  } catch { return $false }
}

# The default WireGuard endpoint is a dual-stack hostname that resolves AAAA
# first. This host has no native IPv6 - the only IPv6 route is the wgcf tunnel
# itself - so a handshake aimed at the IPv6 endpoint can never leave the box.
# Pinning the peer to Cloudflare's IPv4 WARP address makes the outer transport
# use the working IPv4 path. The inner tunnel still carries IPv6, so each
# account keeps its own egress /64.
function Set-WgcfEndpointIpv4 {
  param([string]$Path, [string]$Endpoint = $script:WgcfEndpointIpv4)
  if (-not $Endpoint) { $Endpoint = '162.159.192.1:2408' }
  try {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $text = [System.IO.File]::ReadAllText($Path)
    if ($text -notmatch '(?m)^\s*Endpoint\s*=') { return $false }
    $new = [regex]::Replace($text, '(?m)^\s*Endpoint\s*=[^\r\n]*', ('Endpoint = ' + $Endpoint))
    if ($new -eq $text) { return $false }
    [System.IO.File]::WriteAllText($Path, $new, (New-Object System.Text.UTF8Encoding($false)))
    return $true
  } catch { return $false }
}

# Rewrite every registered account's profile. Returns the number changed so a
# caller can report it; callers that only want the side effect pipe to Out-Null.
function Repair-WgcfEndpoints {
  param([string]$Endpoint = $script:WgcfEndpointIpv4)
  if (-not $Endpoint) { $Endpoint = '162.159.192.1:2408' }
  $changed = 0
  foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue)) {
    $p = Join-Path $d.FullName 'wgcf-profile.conf'
    if (Set-WgcfEndpointIpv4 -Path $p -Endpoint $Endpoint) { $changed++ }
  }
  return $changed
}

# Ordered peer ports for one account. Returns the configured order unchanged;
# the caller indexes it by attempt number so a retry always moves to the next
# port instead of restarting on the one that just went dark.
function Get-WgcfEndpointPortOrder {
  param([int[]]$Ports)
  if (-not $Ports -or @($Ports).Count -eq 0) { return @($script:WgcfDefaultPorts) }
  return @($Ports)
}

# host:port for a given attempt, cycling through the port order. Pinning the
# numeric IPv4 host keeps the outer transport off the dead AAAA path; moving the
# port gives each retry a fresh handshake without re-registering the account.
function Get-WgcfRetryEndpoint {
  param([string]$PeerHost, [int]$Attempt = 0, [int[]]$Ports = @())
  if (-not $PeerHost) { $PeerHost = '162.159.192.1' }
  $order = @(Get-WgcfEndpointPortOrder $Ports)
  $i = [Math]::Max(0, [int]$Attempt) % $order.Count
  return ('{0}:{1}' -f $PeerHost, $order[$i])
}

# --- registration throttle ------------------------------------------------
# Cloudflare answers the registration API with HTTP 429 when one source IP
# registers too fast. A tight retry cannot win that race; it only extends the
# window. Persist the backoff the API asked for so every caller honours it.
function Read-WgcfRegisterThrottle {
  if (-not (Test-Path -LiteralPath $wgcfThrottleFile)) { return 0 }
  try {
    $j = Get-Content -LiteralPath $wgcfThrottleFile -Raw | ConvertFrom-Json
    $left = [int64]$j.until - [DateTimeOffset]::Now.ToUnixTimeSeconds()
    if ($left -gt 0) { return [int]$left }
  } catch {}
  return 0
}

function Write-WgcfRegisterThrottle {
  param([int]$Seconds, [int]$Strikes = 1)
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $o = [pscustomobject]@{
      until   = [DateTimeOffset]::Now.ToUnixTimeSeconds() + [Math]::Max(1, $Seconds)
      strikes = $Strikes
      updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $wgcfThrottleFile -Encoding ASCII
  } catch {}
}

function Clear-WgcfRegisterThrottle {
  try { Remove-Item -LiteralPath $wgcfThrottleFile -Force -ErrorAction SilentlyContinue } catch {}
}

# Cloudflare sometimes returns a Retry-After hint (header text in the wgcf log,
# or "try again in N seconds" in the body). Honour it instead of guessing.
function Get-WgcfRetryAfterSeconds {
  param([string]$Text)
  if (-not $Text) { return 0 }
  $m = [regex]::Match($Text, '(?i)retry-after\s*[:=]\s*(\d+)')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  $m = [regex]::Match($Text, '(?i)(?:re)?try\s+(?:again\s+)?in\s+(\d+)\s*(?:s|sec|second)')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  return 0
}

# Exponential backoff with optional Retry-After and up to 25% jitter so two
# callers do not wake on the same tick after a shared throttle window.
function Get-WgcfRegisterBackoff {
  param([int]$Attempt, [int]$RetryAfter = 0)
  if ($RetryAfter -gt 0) { return [Math]::Min($RetryAfter, $script:RegisterBackoffMaxSec) }
  $base = $script:RegisterBackoffMinSec * [Math]::Pow(2, [Math]::Max(0, $Attempt - 1))
  $base = [Math]::Min($base, $script:RegisterBackoffMaxSec)
  $jitter = Get-Random -Minimum 0 -Maximum ([Math]::Max(1, [int]($base * 0.25)))
  return [int]($base + $jitter)
}

function Test-WgcfRegisterRateLimited {
  param([string]$Output)
  return [bool]($Output -match '(?i)429|too many requests')
}

# Choose the next $Add usable slots: retry registered-but-profileless slots
# first, then extend past the monotonic high-water index so an index is never
# reused (which would inherit a deleted account's burn/quarantine rows).
function Get-WgcfRegisterWork {
  param([int]$Add)
  if ($Add -lt 1) { return @() }
  $maxIdx = 0
  $work = @()
  $stale = @()
  foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
    if ($d.Name -notmatch '^account_(\d+)$') { continue }
    $n = [int]$matches[1]
    if ($n -gt $maxIdx) { $maxIdx = $n }
    if (Test-Path (Join-Path $d.FullName 'wgcf-profile.conf')) { continue }
    if (Test-Path (Join-Path $d.FullName 'wgcf-account.toml')) {
      # Registered but the profile never generated: finish it in place. This is
      # the same identity, so the index was never freed and is not "reused".
      $work += [pscustomobject]@{ Name = $d.Name; Dir = $d.FullName; Type = 'generate' }
    } else {
      # No account and no profile: a failed-registration leftover. Account
      # indices are a monotonic high-water mark and must never be refilled, so
      # this slot is pruned (not reused) and new work goes past $maxIdx.
      $stale += $d
    }
  }
  try {
    $hw = Read-WgcfScan
    if ($null -ne $hw.top -and [int]$hw.top -gt $maxIdx) { $maxIdx = [int]$hw.top }
  } catch {}
  # Reclaim abandoned empty slots, but keep a grace window so a registration
  # still writing its first files is never deleted from underneath it.
  foreach ($d in $stale) {
    try {
      if (((Get-Date) - $d.LastWriteTime).TotalMinutes -ge 10) {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
      }
    } catch {}
  }
  $work = @($work | Select-Object -First $Add)
  $room = $Add - $work.Count
  for ($i = $maxIdx + 1; $room -gt 0; $i++) {
    $name = 'account_{0:D2}' -f $i
    $dir = Join-Path $wgcfDir $name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $work += [pscustomobject]@{ Name = $name; Dir = $dir; Type = 'register' }
    $room--
  }
  return $work
}

# Register+generate one slot, honouring the shared throttle and backing off
# with jitter on a 429. Returns $true only when both the account TOML and the
# WireGuard profile exist afterwards.
function Invoke-WgcfRegisterSlot {
  param([string]$Name, [string]$Dir)
  if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
  $gate = Read-WgcfRegisterThrottle
  if ($gate -gt $script:RegisterBackoffMaxSec) {
    Write-Warn ("  {0}: registration throttled for {1}s more - skipping this slot" -f $Name, $gate)
    return $false
  }
  if ($gate -gt 0) {
    Write-Info ("  {0}: waiting {1}s for the registration throttle to clear" -f $Name, $gate)
    Start-Sleep -Seconds $gate
  }
  $ok = $false
  $strikes = 0
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  Push-Location -LiteralPath $Dir
  try {
    for ($attempt = 1; $attempt -le $script:RegisterMaxAttempts -and -not $ok; $attempt++) {
      $pre = Read-WgcfRegisterThrottle
      if ($pre -gt 0 -and $pre -le $script:RegisterBackoffMaxSec) { Start-Sleep -Seconds $pre }
      & $wgcfExe register --accept-tos *> register.log 2>&1
      $regExit = $LASTEXITCODE
      if ($regExit -eq 0) { & $wgcfExe generate *> generate.log 2>&1 }
      $ok = (Test-Path (Join-Path $Dir 'wgcf-account.toml')) -and (Test-Path (Join-Path $Dir 'wgcf-profile.conf'))
      if ($ok) { Clear-WgcfRegisterThrottle; break }
      $log = @(Get-Content (Join-Path $Dir 'register.log') -ErrorAction SilentlyContinue) -join ' '
      if (Test-WgcfRegisterRateLimited $log) {
        $strikes++
        $delay = Get-WgcfRegisterBackoff -Attempt $strikes -RetryAfter (Get-WgcfRetryAfterSeconds $log)
        Write-WgcfRegisterThrottle -Seconds $delay -Strikes $strikes
        if ($attempt -lt $script:RegisterMaxAttempts) {
          Write-Warn ("  {0}: 429 from Cloudflare; backing off {1}s (attempt {2}/{3})" -f $Name, $delay, $attempt, $script:RegisterMaxAttempts)
          Start-Sleep -Seconds $delay
        }
      } elseif ($attempt -lt $script:RegisterMaxAttempts) {
        $delay = Get-WgcfRegisterBackoff -Attempt $attempt
        Write-Warn ("  {0}: register failed; retrying in {1}s (attempt {2}/{3})" -f $Name, $delay, $attempt, $script:RegisterMaxAttempts)
        Start-Sleep -Seconds $delay
      }
    }
  } finally {
    Pop-Location
    $ErrorActionPreference = $prevEap
  }
  return $ok
}

function Wgcf-Register {
  param([int]$Count = 10, [int]$Parallel = 1, [int]$Add = 0)

  if (-not (Test-Wgcf)) { Write-Err 'wgcf.exe not found. Run: oc2api.cmd wgcf-download'; return $false }
  if (-not (Test-Path $wgcfDir)) { New-Item -ItemType Directory -Path $wgcfDir -Force | Out-Null }

  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  $failed = 0
  $missing = @()
  $needGen = @()

  if ($Add -gt 0) {
    # Explicitly add N usable accounts to the existing pool: finish any slot
    # that registered but never generated a profile, then extend past the
    # highest index. Existing usable accounts are left alone and a freed low
    # index is never refilled.
    $work = @(Get-WgcfRegisterWork -Add $Add)
    $missing = @($work | Where-Object { $_.Type -eq 'register' })
    $needGen = @($work | Where-Object { $_.Type -eq 'generate' })
    Write-Info ("adding {0} account(s) to the pool (register {1}, generate {2})" -f $Add, $missing.Count, $needGen.Count)
  } else {
    # Top up to $Count usable accounts. Indices are a monotonic high-water mark,
    # so the shortfall is registered past the highest existing index instead of
    # refilling a recycled low slot (which would inherit that slot's history).
    $have = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) }).Count
    $deficit = $Count - $have
    if ($deficit -gt 0) {
      $work = @(Get-WgcfRegisterWork -Add $deficit)
      $missing = @($work | Where-Object { $_.Type -eq 'register' })
      $needGen = @($work | Where-Object { $_.Type -eq 'generate' })
      Write-Info ("topping up to {0} account(s): registering {1}, generating {2}" -f $Count, $missing.Count, $needGen.Count)
    }
  }

  if ($missing.Count -gt 0) {
    Write-Info ("registering {0} wgcf account(s)..." -f $missing.Count)
    # Serial by default: Cloudflare rate-limits registration per source IP, so a
    # parallel burst mostly converts into 429s that still need backoff. Callers
    # that know their egress is unthrottled can raise -Parallel for a best-effort
    # warm-up, but every failure still funnels through the backoff runner.
    if ($Parallel -gt 1 -and $missing.Count -gt 1) {
      $par = [Math]::Min($Parallel, $missing.Count)
      Write-Info ("  parallel warm-up: {0} at a time" -f $par)
      $jobs = @()
      foreach ($m in $missing) {
        while ((@($jobs | Where-Object { $_.State -eq 'Running' })).Count -ge $par) {
          Start-Sleep -Milliseconds 200
        }
        $jobs += Start-Job -ArgumentList $wgcfExe, $m.Dir, $m.Name -ScriptBlock {
          param($exePath, $dir, $name)
          $ErrorActionPreference = 'Continue'
          Set-Location -LiteralPath $dir
          & $exePath register --accept-tos *> register.log 2>&1
          $reg = $LASTEXITCODE
          if ($reg -eq 0) { & $exePath generate *> generate.log 2>&1 }
          [pscustomobject]@{ Name = $name }
        }
        Start-Sleep -Milliseconds 250
      }
      [void]($jobs | Wait-Job -Timeout 120)
      $jobs | Where-Object { $_.State -eq 'Running' } | Stop-Job -ErrorAction SilentlyContinue
      $jobs | Receive-Job -ErrorAction SilentlyContinue | Out-Null
      $jobs | Remove-Job -ErrorAction SilentlyContinue
    }

    foreach ($m in $missing) {
      if (Test-Path (Join-Path $m.Dir 'wgcf-profile.conf')) { Write-Ok "  $($m.Name) registered"; continue }
      if (Invoke-WgcfRegisterSlot -Name $m.Name -Dir $m.Dir) {
        Write-Ok "  $($m.Name) registered"
      } else {
        $failed++
        $why = @(Get-Content (Join-Path $m.Dir 'register.log') -ErrorAction SilentlyContinue | Select-Object -Last 2) -join ' '
        Write-Warn "  register failed for $($m.Name): $why"
      }
    }
  }

  # Accounts that registered but never produced a profile only need `generate`
  # (re-registering would throw away a valid private key).
  foreach ($m in $needGen) {
    $ok = $false
    for ($attempt = 1; $attempt -le $script:RegisterMaxAttempts -and -not $ok; $attempt++) {
      Push-Location -LiteralPath $m.Dir
      & $wgcfExe generate *> generate.log 2>&1
      Pop-Location
      $ok = Test-Path (Join-Path $m.Dir 'wgcf-profile.conf')
      if (-not $ok -and $attempt -lt $script:RegisterMaxAttempts) { Start-Sleep -Seconds (Get-WgcfRegisterBackoff -Attempt $attempt) }
    }
    if ($ok) { Write-Ok "  $($m.Name) profile generated" }
    else { $failed++; Write-Warn "  generate failed for $($m.Name)" }
  }

  # Repair freshly generated and pre-existing profiles so rotation always gets
  # a peer it can actually reach over this host's IPv4-only uplink.
  try { Repair-WgcfEndpoints | Out-Null } catch { }

  $ErrorActionPreference = $prev
  if ($failed -gt 0) {
    Write-Err ("wgcf-register: {0} account(s) failed" -f $failed)
    return $false
  }
  return $true
}

# Register fresh accounts through *different* egress /64s instead of the single
# throttled host route. Cloudflare rate-limits the registration API per source
# IP, so bouncing each registration through an already-registered account's
# WireGuard tunnel (each owns its own /64) sidesteps the 429 that blocks same-IP
# growth. Needs an elevated shell because it installs the tunnel service; the
# account that was on the wire before the run is restored afterwards, so the
# operator's egress is never left changed.
function Wgcf-RegisterRotated {
  param([int]$Add = 6)
  if ($Add -lt 1) { $Add = 1 }
  if (-not (Test-Wgcf)) { Write-Err 'wgcf.exe not found. Run: oc2api.cmd wgcf-download'; return $false }
  $mode = Get-WgcfActivationMode
  if (($mode -ne 'wireguard' -and $mode -ne 'wg-quick') -or -not (Test-Elevated)) {
    Write-Warn ("rotated registration needs WireGuard and an elevated shell (mode={0}); using the direct path" -f $mode)
    return (Wgcf-Register -Add $Add)
  }
  if (-not (Test-Path $wgcfDir)) { New-Item -ItemType Directory -Path $wgcfDir -Force | Out-Null }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000)) {
    Write-Err 'another wgcf rotation or tunnel transition is in progress; try again'
    return $false
  }
  try {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $state = Read-WgcfState
    $priorName = [string]$state.active
    $priorProf = if ($priorName) { Join-Path (Join-Path $wgcfDir $priorName) 'wgcf-profile.conf' } else { '' }
    $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warpWasConnected = $false
    if (Test-Path $warp) {
      $ws = (& $warp --accept-tos status 2>&1 | Out-String)
      if ($ws -match 'Status update:\s*Connected') { $warpWasConnected = $true }
    }
    [void](Stop-WarpCliForTunnel $warp)

    $work = @(Get-WgcfRegisterWork -Add $Add)
    $targets = @($work | Where-Object { $_.Type -eq 'register' })
    $gens    = @($work | Where-Object { $_.Type -eq 'generate' })
    Write-Info ("rotated register: {0} slot(s) ({1} register, {2} generate)" -f $Add, $targets.Count, $gens.Count)

    # Donors: any account with a profile, excluding the slots being registered.
    # A donor only needs to carry traffic, not to be inside its model quota, so
    # even a quota-burned account's /64 is a valid registration egress. Rank
    # recently-clean donors first and push known-dark ones out of the rotation:
    # a donor that just failed a handshake or is quarantined only wastes the 10s
    # probe window before the slot falls back to the slower direct path.
    $targetNames = @{}
    foreach ($t in $work) { $targetNames[$t.Name] = $true }
    $attemptMap = Get-AccountAttemptMap
    $donorNow = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $cleanDonors = @{}
    foreach ($cn in @(Get-WgcfCleanAccounts)) { $cleanDonors[$cn] = $true }
    $donorCandidates = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object {
        $_.Name -match '^account_\d+$' -and
        (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) -and
        -not $targetNames.ContainsKey($_.Name)
      } | ForEach-Object {
        $n = $_.Name
        $rec = if ($attemptMap.ContainsKey($n)) { $attemptMap[$n] } else { @{ Last = [int64]0; Err = 0; Act = 0 } }
        $quarantined = ([int]$rec.Err -ge $script:DeadAfterErrors) -and (($donorNow - [int64]$rec.Last) -lt $script:QuarantineSec)
        $dark = (Get-WgcfNetStreak $n) -ge $script:RecycleNetStrikes
        [pscustomobject]@{
          Dir   = $_
          Name  = $n
          Dead  = [bool]($quarantined -or $dark)
          Clean = [bool]$cleanDonors.ContainsKey($n)
          Last  = [int64]$rec.Last
        }
      })
    $liveDonors = @($donorCandidates | Where-Object { -not $_.Dead })
    # Prefer recently-clean (known to carry traffic), then least-recently-tested
    # so load spreads across the pool. If every donor looks dead, still try them
    # rather than dropping straight to the direct path.
    $donorPool = if ($liveDonors.Count -gt 0) { $liveDonors } else { $donorCandidates }
    $donors = @($donorPool | Sort-Object @{ Expression = { if ($_.Clean) { 0 } else { 1 } } }, @{ Expression = { $_.Last } })
    if ($donors.Count -eq 0) {
      Write-Warn 'rotated register: no donor account carries a profile; using the direct path'
      return (Wgcf-Register -Add $Add)
    }

    $conf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
    $stopDonor = {
      if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
      else { & wg-quick.exe down $conf *>$null 2>&1 }
    }

    $okCount = 0
    $failed = 0
    $di = 0
    $failedDonors = @{}
    $maxDonorTries = [Math]::Min([Math]::Max(1, $script:DonorAttemptsPerSlot), $donors.Count)
    foreach ($t in $targets) {
      $ip = ''
      $donor = $null
      $triedThisSlot = @{}
      $tries = 0
      while ($tries -lt $maxDonorTries -and -not $ip) {
        # Round-robin to the next donor not already tried for this slot and not
        # known bad from an earlier slot in this same run. Bounded retries mean a
        # single dark donor no longer forces the slot onto the direct path.
        $pick = $null
        $scanned = 0
        while ($scanned -lt $donors.Count) {
          $cand = $donors[$di % $donors.Count]
          $di++
          $scanned++
          if ($triedThisSlot.ContainsKey($cand.Name)) { continue }
          if ($failedDonors.ContainsKey($cand.Name)) { continue }
          $pick = $cand
          break
        }
        if (-not $pick) { break }
        $triedThisSlot[$pick.Name] = $true
        $tries++
        $prof = Join-Path $pick.Dir.FullName 'wgcf-profile.conf'
        $started = $false
        if ($mode -eq 'wireguard') { $started = Start-WgcfWireGuardTunnel $prof }
        else {
          Copy-Item $prof $conf -Force -ErrorAction SilentlyContinue
          & wg-quick.exe up $conf *>$null 2>&1
          Start-Sleep -Seconds 3
          $started = $true
        }
        if ($started) {
          # Registration egresses over the donor's IPv6 /64, not the shared v4 /32
          # every account here shares, so the pre-check must trace v6 or it can
          # bless a donor whose block is dark. A live peer handshakes within a few
          # seconds (measured 1.1-5.8s); a dark session never does, so bail on a
          # missing handshake instead of sitting out a fixed 15s window.
          $deadline = (Get-Date).AddSeconds(10)
          $startAt = Get-Date
          while ((Get-Date) -lt $deadline) {
            $trace = & curl.exe -6 -s --noproxy '*' --max-time 3 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
            $ip = ConvertFrom-TraceIp @($trace)
            if ($ip) { break }
            if (((Get-Date) - $startAt).TotalSeconds -ge 5) {
              # -1 = installed but no handshake yet; null = wg.exe not readable
              # (keep waiting, do not mislabel). Abort only on a confirmed absence.
              $age = Get-WgcfHandshakeAge
              if ($null -ne $age -and $age -lt 0) { break }
            }
            Start-Sleep -Milliseconds 300
          }
        }
        if (-not $ip) {
          Write-Warn ("  {0}: donor {1} did not carry traffic - trying another donor" -f $t.Name, $pick.Name)
          & $stopDonor
          $failedDonors[$pick.Name] = $true
          continue
        }
        $donor = $pick
      }
      if (-not $ip) {
        Write-Warn ("  {0}: no donor carried traffic; using the direct path for this slot" -f $t.Name)
        if (Invoke-WgcfRegisterSlot -Name $t.Name -Dir $t.Dir) { $okCount++ } else { $failed++ }
        continue
      }
      Write-Info ("  registering {0} via donor {1} (egress {2})..." -f $t.Name, $donor.Name, $ip)
      if (Invoke-WgcfRegisterSlot -Name $t.Name -Dir $t.Dir) { $okCount++; Write-Ok "  $($t.Name) registered" }
      else { $failed++; Write-Warn ("  {0}: still failed via donor {1}" -f $t.Name, $donor.Name) }
      & $stopDonor
    }

    # Generate-only slots need no network routing; just retry the local generate.
    foreach ($g in $gens) {
      $ok = $false
      for ($a = 1; $a -le $script:RegisterMaxAttempts -and -not $ok; $a++) {
        Push-Location -LiteralPath $g.Dir
        & $wgcfExe generate *> generate.log 2>&1
        Pop-Location
        $ok = Test-Path (Join-Path $g.Dir 'wgcf-profile.conf')
        if (-not $ok -and $a -lt $script:RegisterMaxAttempts) { Start-Sleep -Seconds (Get-WgcfRegisterBackoff -Attempt $a) }
      }
      if ($ok) { $okCount++ } else { $failed++ }
    }

    try { Repair-WgcfEndpoints | Out-Null } catch {}

    # Restore the pre-run egress so registration never leaves the route changed.
    $restored = $false
    if ($priorName -and (Test-Path -LiteralPath $priorProf)) {
      Write-Info ("restoring {0} after registration..." -f $priorName)
      [void](Wgcf-Resume)
      $restored = [bool](Test-WgcfTunnelActive $mode)
    }
    if (-not $restored -and $warpWasConnected -and (Test-Path $warp)) {
      Write-Info 'restoring warp-cli egress'
      & $warp --accept-tos connect *>$null 2>&1
    }

    if ($failed -gt 0) { Write-Err ("wgcf-register-rotated: {0} slot(s) failed" -f $failed); return $false }
    Write-Ok ("rotated register: added {0} account(s)" -f $okCount)
    return $true
  } finally {
    $ErrorActionPreference = $prevEap
    Exit-WgcfTunnelLock
  }
}

function Wgcf-Setup {
  $mode = Get-WgcfActivationMode
  if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
    Write-Ok "WireGuard is already available (mode: $mode)"
    if (-not (Test-Elevated)) { Write-Warn 'tunnel activation needs an elevated shell (Run as Administrator)' }
    return $true
  }
  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if (-not $winget) {
    Write-Warn 'winget not found. Install WireGuard from https://www.wireguard.com/install/ then re-run wgcf-list.'
    return $false
  }
  Write-Info 'installing WireGuard via winget (the tunnel service needs elevation)...'
  & winget install --id WireGuard.WireGuard --silent --accept-package-agreements --accept-source-agreements 2>&1 | Select-Object -Last 6 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
  Start-Sleep -Seconds 3
  $mode = Get-WgcfActivationMode
  if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
    Write-Ok "WireGuard installed (mode: $mode)."
    if (Test-Elevated) { Write-Ok 'Run wgcf-fresh to switch the account pool on.' }
    else { Write-Warn 'Restart this toolkit as Administrator, then run wgcf-fresh to activate the pool.' }
    return $true
  }
  Write-Err 'WireGuard install did not complete. Install it manually from https://www.wireguard.com/install/'
  return $false
}

function Wgcf-List {
  if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return }
  $dirs = Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue
  if (-not $dirs) { Write-Info 'no wgcf accounts found'; return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $cooldown = $script:BurnCooldownSec
  $mode = Get-WgcfActivationMode
  $state = Read-WgcfState
  $stateLive = $false
  if ($state.active) { $stateLive = Test-WgcfTunnelActive $state.method }
  Write-Host ("activation: {0}" -f $mode) -ForegroundColor DarkGray
  if ($mode -eq 'wireguard') { Write-Host '  wgcf profiles are activated through wireguard.exe' -ForegroundColor DarkGray }
  elseif ($mode -eq 'wg-quick') { Write-Host '  wgcf profiles are activated through wg-quick' -ForegroundColor DarkGray }
  elseif ($mode -eq 'warp-cli') {
    Write-Warn '  WireGuard not installed: wgcf profiles are NOT used.'
    Write-Warn '  run "oc2api.ps1 wgcf-setup" to install WireGuard and make this pool real'
  } else {
    Write-Err '  no activation method (WireGuard or warp-cli missing)'
  }
  if (($mode -eq 'wireguard' -or $mode -eq 'wg-quick') -and -not (Test-Elevated)) {
    Write-Warn '  activating tunnels needs an elevated shell (Run as Administrator)'
  }
  if ($state.active) {
    $label = if ($stateLive) { '' } else { ' (inactive)' }
    $color = if ($stateLive) { 'Green' } else { 'DarkYellow' }
    Write-Host ("active: {0} via {1}{2}" -f $state.active, $state.method, $label) -ForegroundColor $color
  }
  $attemptMap = Get-AccountAttemptMap
  $epochMap = Get-AccountEpochMap
  $cleanItems = @(Get-WgcfCleanInventory)
  $cleanPrefix = @{}
  foreach ($ci in $cleanItems) { $cleanPrefix[[string]$ci.Name] = [string]$ci.Prefix }
  $cleanInv = @($cleanItems | ForEach-Object { [string]$_.Name })
  $cleanShown = @($cleanInv | Sort-Object { Get-AccountIndex $_ } | Select-Object -First 24)
  $cleanSuffix = if ($cleanInv.Count -gt $cleanShown.Count) { ', ...' } else { '' }
  Write-Host ("clean inventory (fresh {0}m): {1}{2}" -f [int]($script:AuditFreshnessSec / 60), $cleanInv.Count, $(if ($cleanShown.Count) { '  ' + ($cleanShown -join ', ') + $cleanSuffix } else { '' })) -ForegroundColor DarkGreen
  Write-Host 'wgcf accounts:' -ForegroundColor DarkGray
  foreach ($d in $dirs) {
    $acct = Join-Path $d.FullName 'wgcf-account.toml'
    $prof = Join-Path $d.FullName 'wgcf-profile.conf'
    $hasProf = Test-Path $prof
    $status = if (Test-Path $acct) { 'registered' } else { 'missing' }
    $profTxt = if ($hasProf) { 'profile' } else { 'no-profile' }
    $notes = @()
    if ($state.active -eq $d.Name) { $notes += $(if ($stateLive) { 'ACTIVE' } else { 'STALE' }) }
    if (Test-Path $accountBurnLog) {
      $last = [int64]0
      $burnFloor = if ($epochMap.ContainsKey($d.Name)) { [int64]$epochMap[$d.Name] } else { [int64]0 }
      foreach ($line in Get-Content $accountBurnLog -ErrorAction SilentlyContinue) {
        $p = $line -split "`t"
        if ($p.Count -ge 3 -and $p[1] -eq $d.Name) {
          $v = [int64]0
          if ([int64]::TryParse($p[0], [ref]$v) -and $v -gt $last -and $v -ge $burnFloor) { $last = $v }
        }
      }
      if ($last -gt 0) {
        $age = [int]($now - $last)
        if ($age -lt $cooldown) { $notes += ('COOLING ({0}m)' -f [int]($age / 60)) }
        else { $notes += ('burned {0}m' -f [int]($age / 60)) }
      }
    }
    if ($attemptMap.ContainsKey($d.Name)) {
      $a = $attemptMap[$d.Name]
      if ([int]$a.Err -ge 3 -and (($now - [int64]$a.Last) -lt $script:QuarantineSec)) {
        $notes += ('QUARANTINED ({0} ERR)' -f $a.Err)
      }
      if ([int64]$a.Last -gt 0) { $notes += ('tested {0}m ago' -f [int](($now - [int64]$a.Last) / 60)) }
    }
    if ($cleanPrefix.ContainsKey($d.Name) -and -not ($state.active -eq $d.Name -and $stateLive)) {
      $pfx = $cleanPrefix[$d.Name]
      $notes += ('CLEAN ' + $(if ($pfx) { $pfx } else { '(no /64)' }))
    }
    Write-Host ("  {0,-14} {1,-10} {2,-10} {3}" -f $d.Name, $status, $profTxt, ($notes -join ' | ')) -ForegroundColor $(if ($cleanPrefix.ContainsKey($d.Name)) { 'Green' } else { 'DarkGray' })
  }
}

# Per-account burn + attempt memory. Each wgcf account has its own egress /64;
# once that block answers 429 the free quota does not come back for a while, so
# re-testing it just burns wall-clock. Remember the last failure per account+model
# and the last test per account, then rotate round-robin over the healthy ones.
$accountBurnLog    = Join-Path $wgcfDir 'burns.log'
$accountAttemptLog = Join-Path $wgcfDir 'attempts.log'
# One line per NET attempt with the real state at failure (warp-cli, default
# route owners, handshake age, rx bytes). stdout is not persisted, so without
# this a "no traffic" attempt is indistinguishable from a reconnect race.
$accountRotationLog = Join-Path $wgcfDir 'rotation.log'
$wgcfStateFile     = Join-Path $wgcfDir 'state.json'
# Latest forced activation outcome (wgcf-use). The panel's wgcf Use picker reads
# this to clear its "activating ..." banner and show why a pick was refused.
$wgcfUseResultFile = Join-Path $wgcfDir 'use-result.json'
# A forced pick drops this marker so a background audit yields the tunnel
# between accounts instead of making the user wait. It is timestamped and ages
# out, so no cleanup is needed even if the pick crashes.
$wgcfUseRequestFile = Join-Path $wgcfDir 'use-requested'
# Ascending-scan cursor: `next` is the lowest account index still untested in
# the current pass (1 -> 2 -> ... -> top). Persisted so a later rotation
# resumes instead of re-testing the pool; top+1 means the pass swept everything.
$wgcfScanFile      = Join-Path $wgcfDir 'scan.json'
# Registration throttle gate. Cloudflare rate-limits the registration API per
# source IP (HTTP 429); one shared gate means the panel, a manual run and the
# scheduler all back off from the same window instead of each rediscovering it.
$wgcfThrottleFile  = Join-Path $wgcfDir 'register-throttle.json'
$script:WgcfTunnelName = 'wgcf-active'
$script:WgcfEndpointIpv4 = '162.159.192.1:2408'  # IPv4 WARP peer; this host has no native IPv6
# Port success is stochastic and inverts between runs (2408 won 70% then 25%;
# 1701 40% then 67%), so no single port is "best". Cycle instead: a retry on a
# different port beats hammering a cold one. The IPv4 host stays pinned; only
# the peer port moves.
$script:WgcfDefaultPorts = @(2408, 1701, 4500, 500)
$script:NetRetryAttempts = 3       # attempts per account before reporting NET (ports cycle on retry)
$script:BurnCooldownSec = 600      # skip an account burned within the last 10 min
$script:BurnRetentionSec = 86400   # burns.log keeps one day; a longer cooldown is meaningless
$script:QuarantineSec   = 21600    # skip an account after 3 activation errors (6 h)
$script:AutoGrowOnExhaust = $true  # all candidates burned -> register fresh accounts
$script:GrowBatch = 6              # accounts to add when growing the pool
$script:PoolTarget = 20            # maintained working set: at this size only recycle/refill happens (no growth)
$script:FreshNetRetryCap = 2       # just-registered accounts: 2 port attempts (a live peer handshakes in ~1s)
$script:DonorAttemptsPerSlot = 2   # distinct donors to try per registration slot before the direct path
$script:DeadAfterErrors = 3        # consecutive activation errors before an account is recycled
$script:RecycleNetStrikes = 2      # consecutive unreachable (NET) attempts before an account is recycled
$script:AuditFreshnessSec = 900    # a 200 older than this is stale inventory, not a known-clean account
$script:StaleAccountSec = 1800     # manual wgcf-register purges accounts untouched (registered/probed) for 30 min
$script:RegisterBackoffMinSec = 5  # first 429 backoff; doubles per consecutive strike
$script:RegisterBackoffMaxSec = 120 # cap on any single throttle wait
$script:RegisterMaxAttempts   = 5  # attempts per registration slot before giving up
# Never recycle these even when they fail: the account in state.json is always
# protected in code, and these are the last known-good backups the operator
# wants kept while the old burned pool is cleaned up.
$script:KeepAccounts = @('account_175', 'account_168')
# Userspace parallel checking (wireproxy). Each account gets its own proxy on a
# loopback port; the host route, the live wgcf tunnel and warp-cli are never
# touched, so a sweep cannot cut in-flight work. The binary is pinned by SHA.
$script:ParallelConcurrency = 4
$script:ParallelTimeoutSec = 45
$script:ParallelBatch = 12          # default manual wgcf-parallel batch (0 = all candidates)
$script:ParallelNetPorts = 2       # ports to try in one sweep before NET is final
$script:InventoryPrePass = 3       # fresh-clean inventory accounts tried before a rotation scan (0 disables)
$script:RescanIntervalSec = 600    # re-verify the stored clean inventory every 10 min (GUI timer)
$script:RescanBatch = 6            # clean accounts re-probed per rescan tick (0 = all)
$script:WireproxySha256 = 'b176b561fd8bf15d828fcab484cfd5b4fb941cb9f61807901ca64b955af27e1f'
$script:WireproxyCandidates = @(
  (Join-Path $env:LOCALAPPDATA 'oc-unlimited\bin\wireproxy.exe'),
  (Join-Path $env:LOCALAPPDATA 'opencode-infinite\bin\wireproxy.exe')
)
$script:WgcfDeadDir = Join-Path $env:LOCALAPPDATA 'oc-unlimited\wgcf-accounts-dead'
$script:WgcfMutexName = 'Local\OCUnlimitedWgcfTunnel'
$script:WgcfLock = $null

# One writer at a time may install or remove the shared wgcf tunnel. Rotation,
# cleanup and the WARP route supervisor all use this name, so a route flip can
# never mistake a rotation's teardown for a dead tunnel. Local\ keeps it inside
# the interactive session, which is where the elevated panel and supervisor run.
function Enter-WgcfTunnelLock {
  param([int]$TimeoutMs = 0)
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $script:WgcfMutexName)
    $got = $false
    try { $got = $m.WaitOne($TimeoutMs) }
    catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { $script:WgcfLock = $m; return $true }
  } catch {}
  if ($m) { try { $m.Dispose() } catch {} }
  return $false
}

function Exit-WgcfTunnelLock {
  if ($script:WgcfLock) {
    try { [void]$script:WgcfLock.ReleaseMutex() } catch {}
    try { $script:WgcfLock.Dispose() } catch {}
    $script:WgcfLock = $null
  }
}

function Test-WgcfTunnelLockHeld {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $script:WgcfMutexName)
    $got = $false
    try { $got = $m.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { try { [void]$m.ReleaseMutex() } catch {}; return $false }
    return $true
  } catch { return $false } finally { if ($m) { try { $m.Dispose() } catch {} } }
}

# An account that fails to activate this many times is not burned, it is broken:
# move it out of the pool so it stops costing a test cycle every quarantine.
function Park-DeadAccount {
  param($Dir, [string]$ActiveAccount = '')
  if (-not $Dir) { return }
  if ($ActiveAccount -and $Dir.Name -eq $ActiveAccount) { return }
  try {
    if (-not (Test-Path $script:WgcfDeadDir)) { New-Item -ItemType Directory -Force -Path $script:WgcfDeadDir | Out-Null }
    $dest = Join-Path $script:WgcfDeadDir ($Dir.Name + '-' + (Get-Date -Format 'yyyyMMddHHmmss'))
    Move-Item -LiteralPath $Dir.FullName -Destination $dest -Force -ErrorAction Stop
    Write-Warn ("  {0}: parked as dead after {1} activation errors -> {2}" -f $Dir.Name, $script:DeadAfterErrors, $dest)
  } catch {
    Write-Warn ("  {0}: could not park dead account: {1}" -f $Dir.Name, $_.Exception.Message)
  }
}

function Get-WgcfExe {
  $c = Get-Command wireguard.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($p in @("$env:ProgramFiles\WireGuard\wireguard.exe", "${env:ProgramFiles(x86)}\WireGuard\wireguard.exe")) {
    if (Test-Path $p) { return $p }
  }
  return $null
}

# Userspace WireGuard for parallel checks. Never kernel WireGuard: wireproxy only
# opens a local proxy, so testing an account cannot disturb the live tunnel or
# the system route. The pinned SHA is enforced; a different binary is refused.
function Get-WireproxyExe {
  $override = $env:OC_UNLIMITED_WIREPROXY
  $cands = @()
  if ($override) { $cands += $override }
  $cands += $script:WireproxyCandidates
  foreach ($p in $cands) {
    if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
    try {
      $h = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($script:WireproxySha256 -and $h -ne $script:WireproxySha256) {
        Write-Warn ("wireproxy at {0} has sha256 {1}, expected {2} - refusing to use it" -f $p, $h, $script:WireproxySha256)
        continue
      }
      return $p
    } catch {
      Write-Warn ("wireproxy at {0} is unreadable: {1}" -f $p, $_.Exception.Message)
    }
  }
  return $null
}

# Which layer can actually put a wgcf profile on the wire?
#   wireguard : wireguard.exe /installtunnelservice  (real per-account /64)
#   wg-quick  : wg-quick.exe up <conf>               (wireguard-tools)
#   warp-cli  : Cloudflare's own client only; wgcf profiles are NOT used
function Get-WgcfActivationMode {
  if (Get-WgcfExe) { return 'wireguard' }
  if (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) { return 'wg-quick' }
  if (Test-Path "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe") { return 'warp-cli' }
  return 'none'
}

function Test-Elevated {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Read-WgcfState {
  $s = @{ active = ''; method = ''; updated = [int64]0 }
  if (Test-Path $wgcfStateFile) {
    try {
      $j = Get-Content $wgcfStateFile -Raw | ConvertFrom-Json
      if ($j.PSObject.Properties.Name -contains 'active')  { $s.active  = [string]$j.active }
      if ($j.PSObject.Properties.Name -contains 'method')  { $s.method  = [string]$j.method }
      if ($j.PSObject.Properties.Name -contains 'updated') { $s.updated = [int64]$j.updated }
    } catch {}
  }
  return $s
}

function Test-WgcfTunnelActive {
  param([string]$Method = '')
  if (-not $Method) { $Method = (Read-WgcfState).method }
  $tunnel = $false
  if ($Method -eq 'wireguard') {
    $svc = Get-Service -Name ('WireGuardTunnel$' + $script:WgcfTunnelName) -ErrorAction SilentlyContinue
    $tunnel = [bool]($svc -and $svc.Status -eq 'Running')
  } elseif ($Method -eq 'wg-quick') {
    $wg = Get-Command wg.exe -ErrorAction SilentlyContinue
    if ($wg) {
      & $wg.Source show $script:WgcfTunnelName *>$null
      $tunnel = ($LASTEXITCODE -eq 0)
    }
  }
  if (-not $tunnel) { return $false }
  # A connected warp-cli owns the route, so an installed account tunnel is not
  # actually the live egress (verified: handshakes but carries no traffic).
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (Test-Path $warp) {
    $st = (& $warp --accept-tos status 2>&1 | Out-String)
    if ($st -match 'Status update:\s*Connected') { return $false }
  }
  return $true
}

# The gateway's userspace WARP (config warp.enabled) and the system wgcf tunnel
# cannot run together on this host: the gateway's egress probes time out while
# WireGuardTunnel$wgcf-active owns the routes, and warp.enabled is fail-closed.
# Pick one layer instead of letting the gateway die on a config that cannot work.
function Get-WgcfTunnelServiceStatus {
  $svc = Get-Service -Name ('WireGuardTunnel$' + $script:WgcfTunnelName) -ErrorAction SilentlyContinue
  if ($svc) { return $svc.Status.ToString() }
  return 'Missing'
}

function Get-GatewayWarpEnabled {
  if (-not (Test-Path $config)) { return $false }
  try {
    $cj = Get-Content $config -Raw | ConvertFrom-Json
    if ($cj.PSObject.Properties.Name -contains 'warp') { return [bool]$cj.warp.enabled }
  } catch {}
  return $false
}

function Test-GatewayWarpCoexistence {
  param([switch]$Quiet)
  if (-not (Get-GatewayWarpEnabled)) { return $true }
  if ((Get-WgcfTunnelServiceStatus) -ne 'Running') { return $true }
  if (-not $Quiet) {
    Write-Err 'config.json has warp.enabled=true but WireGuardTunnel$wgcf-active is Running.'
    Write-Err 'The gateway userspace WARP is fail-closed and cannot initialise beside the wgcf tunnel.'
    Write-Err 'Use one egress layer:'
    Write-Err '  wgcf primary  : keep the tunnel and set warp.enabled=false (recommended)'
    Write-Err ('  gateway WARP  : Stop-Service -Name "{0}"; set it to Manual; then set warp.enabled=true' -f ('WireGuardTunnel$' + $script:WgcfTunnelName))
  }
  return $false
}

function Write-WgcfState {
  param([string]$Active, [string]$Method)
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $o = [pscustomobject]@{
      active  = $Active
      method  = $Method
      updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    # Write-then-rename so a crash mid-write cannot leave a truncated state file.
    $tmp = "$wgcfStateFile.tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $wgcfStateFile -Force
  } catch {}
}

# Persisted ascending-scan cursor. See $wgcfScanFile.
function Read-WgcfScan {
  $s = @{ next = $null; pass = 0; top = $null; dir = ''; updated = [int64]0 }
  if (Test-Path $wgcfScanFile) {
    try {
      $j = Get-Content $wgcfScanFile -Raw | ConvertFrom-Json
      if (($j.PSObject.Properties.Name -contains 'next') -and $null -ne $j.next) { $s.next = [int]$j.next }
      if ($j.PSObject.Properties.Name -contains 'pass') { $s.pass = [int]$j.pass }
      if (($j.PSObject.Properties.Name -contains 'top') -and $null -ne $j.top) { $s.top = [int]$j.top }
      if ($j.PSObject.Properties.Name -contains 'dir') { $s.dir = [string]$j.dir }
      if ($j.PSObject.Properties.Name -contains 'updated') { $s.updated = [int64]$j.updated }
    } catch {}
  }
  return $s
}

function Write-WgcfScan {
  param([int]$Next, [int]$Pass, [int]$Top, [string]$Dir = 'asc')
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    # Keep `top` monotonic: it doubles as the account-index high-water mark so a
    # recycled highest index is never handed to a fresh registration (which would
    # inherit its stale burn/quarantine rows).
    $prevTop = -1
    if (Test-Path $wgcfScanFile) {
      try {
        $pj = Get-Content $wgcfScanFile -Raw | ConvertFrom-Json
        if ($null -ne $pj.top) { $prevTop = [int]$pj.top }
      } catch {}
    }
    if ($prevTop -gt $Top) { $Top = $prevTop }
    $o = [pscustomobject]@{
      next    = $Next
      pass    = $Pass
      top     = $Top
      dir     = $Dir
      updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    $tmp = "$wgcfScanFile.tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $wgcfScanFile -Force
  } catch {}
}

# account_100 must sort after account_99, so compare the numeric suffix, never
# the directory name as a string.
function Get-AccountIndex {
  param([string]$Name)
  if ($Name -match '^account_(\d+)$') { return [int]$matches[1] }
  return -1
}

# Opt-in per-phase rotation timing. Set OC2API_ROTATE_TIMING=1 to see where a
# rotation spends its time; off by default so normal runs stay quiet. Logs with
# Write-Host so it can never pollute a function's return value.
$script:RotateTimingEnabled = ($env:OC2API_ROTATE_TIMING -eq '1')
function Write-RotateTiming([string]$Phase, [double]$Seconds) {
  if (-not $script:RotateTimingEnabled) { return }
  Write-Host ("[oc2api] timing {0}: {1:N2}s" -f $Phase, $Seconds) -ForegroundColor DarkCyan
}

# WireGuard on Windows is driven by wireguard.exe; the tunnel service is named
# after the .conf basename. Keep one named tunnel so accounts swap cleanly.
function Stop-WgcfWireGuardTunnel {
  $exe = Get-WgcfExe
  if (-not $exe) { return }
  $svcName = 'WireGuardTunnel$' + $script:WgcfTunnelName
  if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) {
    & $exe /uninstalltunnelservice $script:WgcfTunnelName *>$null 2>&1
  }
  # Removal can take a few seconds; installing the next account before the old
  # adapter is gone leaves the tunnel half-configured and the probe broken.
  $deadline = (Get-Date).AddSeconds(8)
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Service -Name $svcName -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 300
  }
}

function Start-WgcfWireGuardTunnel {
  param([string]$ProfilePath, [string]$Endpoint = '')
  $exe = Get-WgcfExe
  if (-not $exe) { return $false }
  if (-not (Test-Elevated)) { Write-Warn '  WireGuard tunnel install needs an elevated shell'; return $false }
  $conf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
  Copy-Item $ProfilePath $conf -Force -ErrorAction SilentlyContinue
  if ($Endpoint) { [void](Set-WgcfEndpointIpv4 -Path $conf -Endpoint $Endpoint) }
  Stop-WgcfWireGuardTunnel
  & $exe /installtunnelservice $conf *>$null 2>&1
  # The service reports Running before the handshake settles; wait for the
  # service itself here and let the probe retry until traffic flows.
  $svcName = 'WireGuardTunnel$' + $script:WgcfTunnelName
  $deadline = (Get-Date).AddSeconds(15)
  while ((Get-Date) -lt $deadline) {
    $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') { return $true }
    Start-Sleep -Milliseconds 400
  }
  return $false
}

# Seconds since the tunnel's last WireGuard handshake. Returns -1 when the
# interface reports no handshake yet, $null when wg.exe is unavailable or not
# readable (caller then falls back to waiting on the egress trace). Reading it
# lets rotation abandon an unreachable peer in seconds instead of waiting out
# the full egress window.
function Get-WgcfHandshakeAge {
  $wg = $null
  $exe = Get-WgcfExe
  if ($exe) {
    $cand = Join-Path (Split-Path -Parent $exe) 'wg.exe'
    if (Test-Path $cand) { $wg = $cand }
  }
  if (-not $wg) {
    $c = Get-Command wg.exe -ErrorAction SilentlyContinue
    if ($c) { $wg = $c.Source }
  }
  if (-not $wg) { return $null }
  $prev = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $out = & $wg show $script:WgcfTunnelName latest-handshakes 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  } catch { return $null } finally { $ErrorActionPreference = $prev }
  $best = [int64]0
  foreach ($line in ($out -split "`r?`n")) {
    $p = $line -split "`t"
    if ($p.Count -lt 2) { continue }
    $ts = [int64]0
    if ([int64]::TryParse($p[1].Trim(), [ref]$ts) -and $ts -gt $best) { $best = $ts }
  }
  if ($best -le 0) { return -1 }
  return ([DateTimeOffset]::Now.ToUnixTimeSeconds() - $best)
}

# Cumulative bytes received on the tunnel interface. A peer that handshakes but
# never returns traffic is a dead /64 bucket; this lets the trace loop give up
# instead of burning the whole timeout. Returns $null when wg.exe is unavailable.
function Get-WgcfTunnelRxBytes {
  $wg = $null
  $exe = Get-WgcfExe
  if ($exe) {
    $cand = Join-Path (Split-Path -Parent $exe) 'wg.exe'
    if (Test-Path $cand) { $wg = $cand }
  }
  if (-not $wg) {
    $c = Get-Command wg.exe -ErrorAction SilentlyContinue
    if ($c) { $wg = $c.Source }
  }
  if (-not $wg) { return $null }
  $prev = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $out = & $wg show $script:WgcfTunnelName transfer 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  } catch { return $null } finally { $ErrorActionPreference = $prev }
  $rx = [int64]0
  foreach ($line in ($out -split "`r?`n")) {
    $p = $line -split "`t"
    if ($p.Count -lt 2) { continue }
    $v = [int64]0
    if ([int64]::TryParse($p[1].Trim(), [ref]$v)) { $rx += $v }
  }
  return $rx
}

# warp-cli full-tunnel steals the default route from a WireGuard account. This
# disconnects it and waits until it reports not-Connected; returns whether it was
# connected first, so the caller can restore it if rotation ends without a block.
# "Always On" can reconnect on its own, so rotation calls this again per attempt.
function Stop-WarpCliForTunnel {
  param([string]$WarpExe)
  if (-not $WarpExe -or -not (Test-Path $WarpExe)) { return $false }
  $st = (& $WarpExe --accept-tos status 2>&1 | Out-String)
  if ($st -notmatch 'Status update:\s*Connected') { return $false }
  & $WarpExe --accept-tos disconnect *>$null 2>&1
  [void](Wait-Until ({ -not ((& $WarpExe --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected') }.GetNewClosure()) 6 250)
  return $true
}

# Alias of the interface that owns a default route. Empty when the family has no
# default route; the tunnel name when the wgcf tunnel owns it.
function Get-DefaultRouteOwner([string]$Prefix) {
  try {
    $r = Get-NetRoute -DestinationPrefix $Prefix -ErrorAction Stop |
      Where-Object { $_.NextHop -eq '::' -or $_.NextHop -eq '0.0.0.0' } |
      Sort-Object RouteMetric | Select-Object -First 1
    if ($r) { return [string]$r.InterfaceAlias }
  } catch {}
  return ''
}

# NET means "tunnel up, no traffic". Capture the state that separates the three
# real causes: warp-cli holding the route, a tunnel whose route had not settled,
# or a genuinely dark peer. Appended to rotation.log and surfaced once.
# One tab-joined line for rotation.log. Kept separate so its field layout is
# unit-testable without touching warp-cli, routes or wg.exe.
function Format-WgcfAttemptSnapshotLine {
  param([string]$Account, [string]$Reason, [string]$Warp, [string]$Owner6, [string]$Owner4, [string]$Age, [string]$Rx, [string]$Endpoint = '')
  return ("{0}`t{1}`t{2}`twarp={3}`troute6={4}`troute4={5}`ths={6}`trx={7}`tendpoint={8}" -f `
    [DateTimeOffset]::Now.ToUnixTimeSeconds(), $Account, $Reason, $Warp, $Owner6, $Owner4, $Age, $Rx, $Endpoint)
}

function Write-WgcfAttemptSnapshot {
  param([string]$Account, [string]$Reason, [string]$Endpoint = '')
  if (-not (Test-Path $wgcfDir)) { return }
  try {
    $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warp = 'missing'
    if (Test-Path $warpExe) {
      $st = (& $warpExe --accept-tos status 2>&1 | Out-String)
      if ($st -match 'Status update:\s*Connected') { $warp = 'connected' }
      elseif ($st -match 'Status update:\s*Connecting') { $warp = 'connecting' }
      elseif ($st -match 'Status update:\s*Disconnected') { $warp = 'disconnected' }
      else { $warp = 'unknown' }
    }
    $owner6 = Get-DefaultRouteOwner '::/0'
    $owner4 = Get-DefaultRouteOwner '0.0.0.0/0'
    $age = Get-WgcfHandshakeAge
    $ageTxt = if ($null -eq $age) { 'na' } elseif ($age -lt 0) { 'none' } else { "${age}s" }
    $rx = Get-WgcfTunnelRxBytes
    $rxTxt = if ($null -eq $rx) { 'na' } else { [string]$rx }
    if ((Test-Path $accountRotationLog) -and (Get-Item -LiteralPath $accountRotationLog).Length -gt 2097152) {
      Move-Item -LiteralPath $accountRotationLog -Destination ($accountRotationLog + '.1') -Force -ErrorAction SilentlyContinue
    }
    $line = Format-WgcfAttemptSnapshotLine $Account $Reason $warp $owner6 $owner4 $ageTxt $rxTxt $Endpoint
    Add-Content -LiteralPath $accountRotationLog -Value $line -Encoding UTF8
    Write-Info ("  {0}: {1} warp={2} route6={3} route4={4} hs={5} rx={6} ep={7}" -f $Account, $Reason, $warp, $owner6, $owner4, $ageTxt, $rxTxt, $Endpoint)
  } catch {}
}

# Per-account identity epoch: the mtime of wgcf-account.toml, written when the
# WARP identity was registered. Status rows (attempts/burns) are keyed by the
# bare account name, so when a freed index is refilled the new identity must not
# inherit the previous account's rows. Every status reader drops rows older than
# the account's epoch and ignores names with no live directory.
function Get-AccountEpochMap {
  $m = @{}
  if (-not (Test-Path $wgcfDir)) { return $m }
  foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue)) {
    if ($d.Name -notmatch '^account_\d+$') { continue }
    $f = Join-Path $d.FullName 'wgcf-account.toml'
    if (-not (Test-Path -LiteralPath $f)) { $f = Join-Path $d.FullName 'wgcf-profile.conf' }
    if (-not (Test-Path -LiteralPath $f)) { continue }
    try { $m[$d.Name] = ([DateTimeOffset](Get-Item -LiteralPath $f).LastWriteTimeUtc).ToUnixTimeSeconds() } catch {}
  }
  return $m
}

function Get-AccountAttemptMap {
  $map = @{}
  if (-not (Test-Path $accountAttemptLog)) { return $map }
  $epochs = Get-AccountEpochMap
  foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
    $p = $line -split "`t"
    if ($p.Count -lt 3) { continue }
    if (-not $epochs.ContainsKey($p[1])) { continue }
    $ts = [int64]0
    if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
    if ($ts -lt [int64]$epochs[$p[1]]) { continue }
    if (-not $map.ContainsKey($p[1])) { $map[$p[1]] = @{ Last = [int64]0; Err = 0; Act = 0 } }
    if ($ts -gt $map[$p[1]].Last) { $map[$p[1]].Last = $ts }
    # ACT = the account could not be activated (bad registration/profile).
    # NET = the tunnel came up but no traffic flowed; that is transient egress,
    # not a broken account, so it must not count toward quarantine.
    if ($p[2] -eq 'ACT' -or $p[2] -eq 'ERR') {
      $map[$p[1]].Err = [int]$map[$p[1]].Err + 1
      $map[$p[1]].Act = [int]$map[$p[1]].Act + 1
    } else {
      $map[$p[1]].Err = 0
    }
  }
  return $map
}

function Record-AccountAttempt {
  param([string]$Account, [string]$Code, [string]$Prefix = '')
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    if ($Prefix) {
      "$ts`t$Account`t$Code`t$Prefix" | Add-Content $accountAttemptLog -Encoding UTF8
    } else {
      "$ts`t$Account`t$Code" | Add-Content $accountAttemptLog -Encoding UTF8
    }
    $cut = $ts - 604800
    $all = @(Get-Content $accountAttemptLog -ErrorAction SilentlyContinue)
    $keep = @($all | Where-Object {
      $p = $_ -split "`t"; $v = [int64]0
      $p.Count -ge 3 -and [int64]::TryParse($p[0], [ref]$v) -and $v -ge $cut
    })
    if ($keep.Count -ne $all.Count) { Set-Content $accountAttemptLog $keep -Encoding UTF8 }
  } catch {}
}

# Accounts whose most recent attempt is a clean 200 inside the freshness window.
# An audit refreshes this inventory lazily; an older 200 is stale, not dead, so
# it is re-tested when rotation actually reaches it instead of being rewritten.
function Get-WgcfCleanAccounts {
  param([int]$FreshnessSec = -1)
  if ($FreshnessSec -lt 0) { $FreshnessSec = $script:AuditFreshnessSec }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $latest = @{}
  $epochs = Get-AccountEpochMap
  if (Test-Path $accountAttemptLog) {
    foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      if ($p.Count -lt 3) { continue }
      if (-not $epochs.ContainsKey($p[1])) { continue }
      $ts = [int64]0
      if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
      if ($ts -lt [int64]$epochs[$p[1]]) { continue }
      $latest[$p[1]] = @{ Ts = $ts; Code = $p[2] }
    }
  }
  $out = @()
  foreach ($k in $latest.Keys) {
    $v = $latest[$k]
    if ($v.Code -eq '200' -and (($now - [int64]$v.Ts) -le $FreshnessSec)) { $out += $k }
  }
  return $out
}

# Egress /64 of the account that is on the wire, from the recorded 200. This is
# the block to avoid when picking an inventory replacement; no trace is needed.
function Get-WgcfActivePrefix {
  param([string]$Active = '')
  if (-not $Active) { $Active = [string](Read-WgcfState).active }
  if (-not $Active) { return '' }
  foreach ($e in @(Get-WgcfCleanInventory -FreshnessSec ([int]::MaxValue))) {
    if ($e.Name -eq $Active -and $e.Prefix) { return $e.Prefix }
  }
  return ''
}

# Clean inventory with the /64 each account actually egressed from. The first
# three attempt columns are the legacy contract; an optional fourth column holds
# the prefix written on a clean 200, so rotation can pick a different block
# without spending a trace.
function Get-WgcfCleanInventory {
  param([int]$FreshnessSec = -1)
  if ($FreshnessSec -lt 0) { $FreshnessSec = $script:AuditFreshnessSec }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $latest = @{}
  $epochs = Get-AccountEpochMap
  if (Test-Path $accountAttemptLog) {
    foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      if ($p.Count -lt 3) { continue }
      if (-not $epochs.ContainsKey($p[1])) { continue }
      $ts = [int64]0
      if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
      if ($ts -lt [int64]$epochs[$p[1]]) { continue }
      $prefix = if ($p.Count -ge 4) { [string]$p[3] } else { '' }
      $latest[$p[1]] = @{ Ts = $ts; Code = $p[2]; Prefix = $prefix }
    }
  }
  $out = @()
  foreach ($k in $latest.Keys) {
    $v = $latest[$k]
    if ($v.Code -eq '200' -and (($now - [int64]$v.Ts) -le $FreshnessSec)) {
      $out += [pscustomobject]@{ Name = $k; Prefix = [string]$v.Prefix; Ts = [int64]$v.Ts; AgeSec = [int64]($now - [int64]$v.Ts) }
    }
  }
  return @($out | Sort-Object AgeSec)
}

# when the CLI is launched out of process. The file is small and rewritten in
# place (tmp + rename) so a reader never sees a partial JSON document.
function Write-WgcfUseResult {
  param([string]$Account, [bool]$Ok, [string]$Reason = '', [string]$Egress = '')
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $o = [pscustomobject]@{
      ts      = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      account = $Account
      ok      = [bool]$Ok
      reason  = [string]$Reason
      egress  = [string]$Egress
    }
    $tmp = "$wgcfUseResultFile.tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $wgcfUseResultFile -Force
  } catch {}
}

# Record + announce one forced-use outcome. AttemptCode is only supplied when
# the account itself was exercised (no egress -> NET, tunnel would not start ->
# ACT); environmental refusals (not elevated, lock busy, wrong mode) leave the
# attempt log alone so they cannot push a healthy account toward quarantine.
function Set-WgcfUseOutcome {
  param([string]$Account, [bool]$Ok, [string]$Reason = '', [string]$Egress = '', [string]$AttemptCode = '')
  if ($AttemptCode) { Record-AccountAttempt $Account $AttemptCode }
  Write-WgcfUseResult $Account $Ok $Reason $Egress
}

$wgcfRecycleLog = Join-Path $wgcfDir 'recycle.log'

# The account on the wire and the operator-pinned backups are never recycled.
function Test-WgcfAccountPinned {
  param([string]$Name, [string]$Active = '')
  if (-not $Name) { return $false }
  if ($Active -and $Name -eq $Active) { return $true }
  if (-not $Active) { $Active = (Read-WgcfState).active }
  if ($Active -and $Name -eq $Active) { return $true }
  return [bool]($script:KeepAccounts -contains $Name)
}

# Consecutive NET attempts for one account, counted from the chronological
# attempt log. A 200/429/ACT/ERR/SAME resets the streak, so "unreachable twice
# in a row across rotations" is what triggers a recycle - not two NETs split by
# a successful activation.
function Get-WgcfNetStreak {
  param([string]$Account)
  $n = 0
  if (-not $Account -or -not (Test-Path $accountAttemptLog)) { return 0 }
  $epochs = Get-AccountEpochMap
  if (-not $epochs.ContainsKey($Account)) { return 0 }
  $epoch = [int64]$epochs[$Account]
  foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
    $p = $line -split "`t"
    if ($p.Count -lt 3 -or $p[1] -ne $Account) { continue }
    $ts = [int64]0
    if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
    if ($ts -lt $epoch) { continue }
    if ($p[2] -eq 'NET') { $n++ } else { $n = 0 }
  }
  return $n
}

# Permanently remove one account from the pool. The active account and pinned
# backups are refused. The removal is logged to recycle.log so the history of
# a recycled account is auditable even though the directory (and its keys) is
# gone. Attempt/burn rows are left in place: account indices are never reused,
# and the logs self-trim, so stale rows cannot poison a future account.
function Remove-WgcfAccount {
  param([string]$Name, [string]$Reason = '', [string]$Active = '')
  if (-not $Name -or $Name -notmatch '^account_\d+$') { return $false }
  if (Test-WgcfAccountPinned $Name $Active) {
    Write-Info ("  {0}: kept as active/pinned backup ({1})" -f $Name, $Reason)
    return $false
  }
  $dir = Join-Path $wgcfDir $Name
  if (-not (Test-Path -LiteralPath $dir)) { return $false }
  # Never let a recycle empty the pool: keep the last two accounts even if the
  # pins are gone, so a rotation always has something left to restore.
  $live = 0
  foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })) {
    $live++
  }
  if ($live -le 2) {
    Write-Warn ("  {0}: not recycled ({1}) - only {2} account(s) left" -f $Name, $Reason, $live)
    return $false
  }
  try {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
    Write-Warn ("  {0}: recycled ({1})" -f $Name, $Reason)
    try {
      $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      "$ts`t$Name`t$Reason" | Add-Content -LiteralPath $wgcfRecycleLog -Encoding UTF8
    } catch {}
    return $true
  } catch {
    Write-Warn ("  {0}: could not recycle: {1}" -f $Name, $_.Exception.Message)
    return $false
  }
}

# Manual operator delete from the pool picker. This is not the recycler: it
# deletes exactly the named accounts (single or many), even pinned backups or
# the last two live ones, because the operator asked for it. Only the account on
# the wire is refused, since removing its keys would strand the active tunnel.
# Every removal is logged to recycle.log. Returns removed/refused counts.
function Remove-WgcfAccountManual {
  param([string[]]$Names, [string]$Active = '')
  if (-not $Active) { $Active = (Read-WgcfState).active }
  $removed = 0
  $refused = 0
  foreach ($raw in @($Names)) {
    if (-not $raw) { continue }
    $name = ([string]$raw).Trim()
    if ($name -match '^\d+$') { $name = 'account_' + $name }
    if ($name -notmatch '^account_\d+$') {
      Write-Warn ("  {0}: not an account name" -f $raw)
      $refused++
      continue
    }
    if ($Active -and $name -eq $Active) {
      Write-Warn ("  {0}: refused - account is on the wire" -f $name)
      $refused++
      continue
    }
    $dir = Join-Path $wgcfDir $name
    if (-not (Test-Path -LiteralPath $dir)) {
      Write-Warn ("  {0}: not found" -f $name)
      $refused++
      continue
    }
    try {
      Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
      Write-Warn ("  {0}: deleted manually" -f $name)
      try {
        $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
        "$ts`t$name`tmanual delete" | Add-Content -LiteralPath $wgcfRecycleLog -Encoding UTF8
      } catch {}
      $removed++
    } catch {
      Write-Warn ("  {0}: could not delete: {1}" -f $name, $_.Exception.Message)
      $refused++
    }
  }
  return [pscustomobject]@{ Removed = $removed; Refused = $refused }
}

# Pick one non-protected account to evict so a capped pool can be refilled:
# burned first, then quarantined, then twice-unreachable. Returns '' when every
# remaining account looks healthy, in which case there is nothing worth evicting.
function Get-WgcfRecyclableAccount {
  param([string]$Active = '', [string]$Model = 'deepseek-v4.1-flash-free')
  if (-not $Active) { $Active = (Read-WgcfState).active }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $burnMap = Get-AccountBurnMap $Model
  $attemptMap = Get-AccountAttemptMap
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') } |
    Sort-Object { Get-AccountIndex $_.Name })
  foreach ($d in $profiles) {
    if (Test-WgcfAccountPinned $d.Name $Active) { continue }
    $b = if ($burnMap.ContainsKey($d.Name)) { [int64]$burnMap[$d.Name] } else { [int64]0 }
    if ($b -gt 0 -and (($now - $b) -lt $script:BurnCooldownSec)) { return $d.Name }
  }
  foreach ($d in $profiles) {
    if (Test-WgcfAccountPinned $d.Name $Active) { continue }
    if ($attemptMap.ContainsKey($d.Name) -and ([int]$attemptMap[$d.Name].Err -ge 3) -and
        (($now - [int64]$attemptMap[$d.Name].Last) -lt $script:QuarantineSec)) { return $d.Name }
  }
  foreach ($d in $profiles) {
    if (Test-WgcfAccountPinned $d.Name $Active) { continue }
    if ((Get-WgcfNetStreak $d.Name) -ge $script:RecycleNetStrikes) { return $d.Name }
  }
  return ''
}

# Detect-and-delete sweep run by the scheduler (autoscale) and before a rotation
# pass. It tests nothing: it acts on evidence already in burns.log / attempts.log,
# so a dead account is permanently removed the moment any run notices it and the
# freed slot can be refilled by a fresh registration. Only provably-dead accounts
# are removed (still-burned, quarantined, twice-unreachable); the active account,
# pinned backups, and the last two live accounts are refused inside
# Remove-WgcfAccount. Returns the number of accounts recycled.
function Invoke-WgcfPoolReap {
  param([string]$Model = 'deepseek-v4.1-flash-free', [string]$Active = '')
  if (-not $Active) { $Active = (Read-WgcfState).active }
  if (-not (Test-Path $wgcfDir)) { return 0 }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $burnMap = Get-AccountBurnMap $Model
  $attemptMap = Get-AccountAttemptMap
  $removed = 0
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) } |
    Sort-Object { Get-AccountIndex $_.Name })
  foreach ($d in $profiles) {
    if (Test-WgcfAccountPinned $d.Name $Active) { continue }
    $reason = ''
    # Any recorded burn counts as dead, not only one inside the cooldown: the
    # pool is disposable and the operator wants burned /64s purged permanently
    # so a fresh block replaces them. A burn from the current pass is recorded
    # after this snapshot, so it is reaped on the next tick/pass.
    if ($burnMap.ContainsKey($d.Name)) {
      $ageMin = [int](($now - [int64]$burnMap[$d.Name]) / 60)
      $reason = ("burned {0}m ago" -f $ageMin)
    } elseif ($attemptMap.ContainsKey($d.Name) -and
        ([int]$attemptMap[$d.Name].Err -ge $script:DeadAfterErrors) -and
        (($now - [int64]$attemptMap[$d.Name].Last) -lt $script:QuarantineSec)) {
      $reason = 'quarantined'
    } else {
      $streak = Get-WgcfNetStreak $d.Name
      if ($streak -ge $script:RecycleNetStrikes) { $reason = ("unreachable {0}x in a row" -f $streak) }
    }
    if (-not $reason) { continue }
    if (Remove-WgcfAccount $d.Name $reason $Active) { $removed++ }
  }
  if ($removed -gt 0) {
    Write-Warn ("reap: recycled {0} dead account(s) for opencode/{1}" -f $removed, $Model)
  }
  return $removed
}

# Manual `wgcf-register` starts from a clean slate: an account is stale once
# nothing has happened to it (registration or a probe) for $script:StaleAccountSec.
# Age is measured from max(identity epoch, last attempt), so a recently tested
# account survives while old untested identities are purged before a top-up.
# Removal still goes through Remove-WgcfAccount, so the account on the wire, the
# pinned backups, and the last-two-live guard are honoured. Returns removed count.
function Invoke-WgcfStalePurge {
  param([string]$Active = '')
  $removed = 0
  if (-not (Test-Path $wgcfDir)) { return $removed }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $epochs = Get-AccountEpochMap
  $attemptMap = Get-AccountAttemptMap
  if (-not $Active) { $Active = (Read-WgcfState).active }
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^account_\d+$' } |
    Sort-Object { Get-AccountIndex $_.Name })
  $limitMin = [int]($script:StaleAccountSec / 60)
  foreach ($d in $profiles) {
    $n = $d.Name
    if (Test-WgcfAccountPinned $n $Active) { continue }
    $stamp = [int64]0
    if ($epochs.ContainsKey($n)) { $stamp = [int64]$epochs[$n] }
    if ($attemptMap.ContainsKey($n) -and [int64]$attemptMap[$n].Last -gt $stamp) {
      $stamp = [int64]$attemptMap[$n].Last
    }
    if ($stamp -le 0) { continue }
    $age = $now - $stamp
    if ($age -lt $script:StaleAccountSec) { continue }
    $ageMin = [int]($age / 60)
    if (Remove-WgcfAccount $n ("stale {0}m > {1}m" -f $ageMin, $limitMin) $Active) { $removed++ }
  }
  if ($removed -gt 0) {
    Write-Info ("stale purge: removed {0} account(s) untouched for {1}m" -f $removed, $limitMin)
  }
  return $removed
}

function Get-EgressPrefixFromIp([string]$Ip) {
  if ([string]::IsNullOrWhiteSpace($Ip)) { return '' }
  if ($Ip -notmatch ':') { return '' }
  $parts = $Ip -split ':'
  if ($parts.Count -ge 4) { return (($parts[0..3] -join ':') + '::/64') }
  return ''
}

function Get-EgressPrefix {
  # Current egress /64 via Cloudflare trace. WireGuard/wg-quick own the system
  # route, so the trace goes direct (no MASQUE proxy) and needs no elevation.
  try {
    $trace = & curl.exe -s --max-time 4 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
    $ip = ((@($trace) | Where-Object { $_ -match '^ip=' }) -replace '^ip=','') -join ''
    return (Get-EgressPrefixFromIp $ip)
  } catch { return '' }
}

function Get-AccountBurnMap {
  param([string]$Model)
  $map = @{}
  if (-not (Test-Path $accountBurnLog)) { return $map }
  $epochs = Get-AccountEpochMap
  foreach ($line in Get-Content $accountBurnLog -ErrorAction SilentlyContinue) {
    $p = $line -split "`t"
    if ($p.Count -ge 3 -and $p[2] -eq $Model) {
      if (-not $epochs.ContainsKey($p[1])) { continue }
      $ts = [int64]0
      if ([int64]::TryParse($p[0], [ref]$ts) -and $ts -ge [int64]$epochs[$p[1]]) {
        if (-not $map.ContainsKey($p[1]) -or $map[$p[1]] -lt $ts) { $map[$p[1]] = $ts }
      }
    }
  }
  return $map
}

function Record-AccountBurn {
  param([string]$Account, [string]$Model, [string]$Code)
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    "$ts`t$Account`t$Model`t$Code" | Add-Content $accountBurnLog -Encoding UTF8
    # keep the file small: drop anything older than the retention window
    $cut = $ts - $script:BurnRetentionSec
    $keep = @(Get-Content $accountBurnLog -ErrorAction SilentlyContinue | Where-Object {
      $p = $_ -split "`t"
      $v = [int64]0
      $p.Count -ge 3 -and [int64]::TryParse($p[0], [ref]$v) -and $v -ge $cut
    })
    if ($keep.Count -ne (Get-Content $accountBurnLog -ErrorAction SilentlyContinue).Count) {
      Set-Content $accountBurnLog $keep -Encoding UTF8
    }
  } catch {}
}

# How many port attempts one account test may spend before reporting NET.
# Rotation keeps the full budget; an audit (freshness sweep) and a just-
# registered account cap at 2: a live peer handshakes in ~1s, so the third port
# rarely rescues a dark one and just adds ~10s of dead wait per account.
function Get-WgcfTestAttempts {
  param([switch]$Audit, [switch]$Fresh)
  $n = if ($script:NetRetryAttempts -gt 0) { [int]$script:NetRetryAttempts } else { 1 }
  if ($Audit -and $n -gt 2) { $n = 2 }
  if ($Fresh -and $n -gt $script:FreshNetRetryCap) { $n = [int]$script:FreshNetRetryCap }
  return $n
}

function Wgcf-TestAccount {
  param([string]$AccountDir, [string]$Model = 'deepseek-v4.1-flash-free', [string]$RequireDifferentPrefix = '', [switch]$Audit, [switch]$Fresh)
  $Model = Normalize-Model $Model
  $name = Split-Path $AccountDir -Leaf
  $acct = Join-Path $AccountDir 'wgcf-account.toml'
  $prof = Join-Path $AccountDir 'wgcf-profile.conf'
  if (-not (Test-Path $acct)) { Write-Warn "  ${name}: no registration"; return [pscustomobject]@{ Code = 'ACT'; Method = 'none' } }
  if (-not (Test-Path $prof)) { Write-Warn "  ${name}: no profile";      return [pscustomobject]@{ Code = 'ACT'; Method = 'none' } }

  $mode = Get-WgcfActivationMode
  $conf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
  # The retry is the point: a NET is usually a cold UDP path, not a dead account,
  # so re-install on the next port before reporting NET. Port success inverts
  # between runs, so cycle rather than pick a "best" port.
  $hostPart = '162.159.192.1'
  try {
    $pm = [regex]::Match([System.IO.File]::ReadAllText($prof), '(?m)^\s*Endpoint\s*=\s*([0-9.]+):\d+')
    if ($pm.Success) { $hostPart = $pm.Groups[1].Value }
  } catch {}
  $ports = @(Get-WgcfEndpointPortOrder)
  # An audit and a fresh grow-batch cap at 2 port attempts; rotation keeps the
  # full budget (a NET is one strike per test either way, so recycling still
  # needs two consecutive NET verdicts).
  $maxAttempts = Get-WgcfTestAttempts -Audit:$Audit -Fresh:$Fresh

  for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
    $endpoint = Get-WgcfRetryEndpoint -PeerHost $hostPart -Attempt $attempt -Ports $ports
    $activated = $false
    $actSw = [System.Diagnostics.Stopwatch]::StartNew()

    if ($mode -eq 'wireguard') {
      Write-Info "  activating $name via WireGuard ($endpoint)..."
      $activated = Start-WgcfWireGuardTunnel $prof -Endpoint $endpoint
      if (-not $activated) { Write-Warn "  ${name}: WireGuard tunnel did not come up" }
    } elseif ($mode -eq 'wg-quick') {
      Write-Info "  activating $name via wg-quick ($endpoint)..."
      Copy-Item $prof $conf -Force -ErrorAction SilentlyContinue
      [void](Set-WgcfEndpointIpv4 -Path $conf -Endpoint $endpoint)
      & wg-quick.exe up $conf *>$null 2>&1
      Start-Sleep -Seconds 3
      $activated = $true
    }
    Write-RotateTiming ("{0} activate" -f $name) $actSw.Elapsed.TotalSeconds

    if (-not $activated) {
      return [pscustomobject]@{ Code = 'ACT'; Method = $mode }
    }

    # Always On warp-cli can reconnect between cycles and reclaim the default
    # route mid-test, which looks exactly like a peer that never handshakes. Knock
    # it back down before this attempt's clock starts (the first disconnect is in
    # Reset-WarpBlockWgcf; this covers every account after it).
    if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
      [void](Stop-WarpCliForTunnel "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe")
    }

  # The MASQUE proxy (127.0.0.1:40000) only exists for warp-cli; a WireGuard
  # tunnel is a system route, so the trace must go direct. A live peer
  # handshakes within ~1s of the first packet; the trace retries cover a slow
  # start, but a tunnel that still has no handshake after real traffic has been
  # sent is unreachable, so stop waiting instead of paying the old 30s window.
  $traceArgs = @('-s', '--max-time', '3')
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') { $traceArgs += @('-x', 'http://127.0.0.1:40000') }
  $traceUrl = 'https://www.cloudflare.com/cdn-cgi/trace'
  $ip = ''
  $startedAt = Get-Date
  # A live peer handshakes within ~1s. The first attempt on a port stays patient
  # for a cold install; a retry on another port gives up sooner, because the
  # previous port already proved the path is dark. This trims the redundant wait
  # without reducing the number of independent port attempts.
  $retryAttempt = ($attempt -gt 0)
  $hsDeadline = if ($retryAttempt) { 7 } else { 10 }
  $rxDeadline = if ($retryAttempt) { 9 } else { 13 }
  $stopSec = if ($retryAttempt) { 12 } else { 16 }
  $stop = $startedAt.AddSeconds($stopSec)
  $sawHandshake = $false
  $rxChecked = $false
  $netReason = ''
  $traceSw = [System.Diagnostics.Stopwatch]::StartNew()
  while ((Get-Date) -lt $stop) {
    $trace = & curl.exe @traceArgs $traceUrl 2>$null
    $ip = ((@($trace) | Where-Object { $_ -match '^ip=' }) -replace '^ip=','') -join ''
    if ($ip) { break }
    $elapsed = ((Get-Date) - $startedAt).TotalSeconds
    # A cold tunnel install can take several seconds to complete its first
    # handshake, but an unreachable peer stays dark. The first attempt gets the
    # patient $hsDeadline; a retry port bails earlier. The caller retries on the
    # next port before recycling. A live peer handshakes within ~1s.
    if (-not $sawHandshake -and $elapsed -ge 3) {
      $age = Get-WgcfHandshakeAge
      if ($null -ne $age -and $age -ge 0) {
        $sawHandshake = $true
      } elseif ($elapsed -ge $hsDeadline) {
        $netReason = 'no-handshake'
        Write-Warn "  ${name}: no WireGuard handshake - peer unreachable"
        break
      }
    }
    if ($sawHandshake -and -not $rxChecked -and $elapsed -ge $rxDeadline) {
      $rxChecked = $true
      $rx = Get-WgcfTunnelRxBytes
      if ($null -ne $rx -and $rx -le 0) {
        $netReason = 'dead-block'
        Write-Warn "  ${name}: handshake but no traffic received - dead block"
        break
      }
    }
    Start-Sleep -Milliseconds 300
  }
  Write-RotateTiming ("{0} trace" -f $name) $traceSw.Elapsed.TotalSeconds

  if (-not $ip) {
    if (-not $netReason) { $netReason = 'timeout' }
    Write-WgcfAttemptSnapshot $name $netReason $endpoint
    $tdSw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
    elseif ($mode -eq 'wg-quick') { & wg-quick.exe down $conf *>$null 2>&1 }
    Write-RotateTiming ("{0} teardown" -f $name) $tdSw.Elapsed.TotalSeconds
    # Intermediate failures stay in rotation.log (which records the endpoint and
    # state per attempt). Only the final verdict is written to attempts.log, so
    # two retries inside one test do not fake a 3-strike recycle streak; a truly
    # dark account still accrues one NET per test across rotations.
    if ($attempt -lt ($maxAttempts - 1)) {
      $nextEp = Get-WgcfRetryEndpoint -PeerHost $hostPart -Attempt ($attempt + 1) -Ports $ports
      Write-Info ("  {0}: unreachable on {1} - retrying on {2} ({3}/{4})" -f $name, $endpoint, $nextEp, ($attempt + 1), ($maxAttempts - 1))
      continue
    }
    return [pscustomobject]@{ Code = 'NET'; Method = $mode }
  }

  $probeSw = [System.Diagnostics.Stopwatch]::StartNew()
  $probe = Invoke-BlockProbe $Model
  Write-RotateTiming ("{0} probe" -f $name) $probeSw.Elapsed.TotalSeconds
  $code = $probe.Code

  if ($code -eq '200') {
    # Proactive rotation must land on a different egress block; a clean account
    # that shares the current /64 does not reset the upstream bucket.
    if ($RequireDifferentPrefix) {
      $newPfx = Get-EgressPrefixFromIp $ip
      if ($newPfx -and $newPfx -eq $RequireDifferentPrefix) {
        Write-Warn ("  {0}: same egress block {1} - not a fresh bucket" -f $name, $newPfx)
        if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
        elseif ($mode -eq 'wg-quick') { & wg-quick.exe down $conf *>$null 2>&1 }
        # Keep the last known-good account in state.json. The tunnel is down, and
        # liveness is judged from the service, so a relaunch can restore the good
        # /64 instead of losing it to a rotation that found nothing better.
        return [pscustomobject]@{ Code = 'SAME'; Method = $mode; Prefix = $newPfx }
      }
    }
    # An audit must not steal the wire: it tests, then releases the tunnel so
    # the caller can restore the account that was live before the sweep. It also
    # never touches state.json, so a clean-but-idle test does not look active.
    if ($Audit) {
      Write-Ok ("  clean: {0} via {1} (opencode/{2})" -f $ip, $mode, $probe.Model)
      $tdSw = [System.Diagnostics.Stopwatch]::StartNew()
      if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
      elseif ($mode -eq 'wg-quick') { & wg-quick.exe down $conf *>$null 2>&1 }
      Write-RotateTiming ("{0} audit teardown" -f $name) $tdSw.Elapsed.TotalSeconds
      return [pscustomobject]@{ Code = '200'; Method = $mode; Egress = $ip; Prefix = (Get-EgressPrefixFromIp $ip) }
    }
    # Keep the clean tunnel up: that is the whole point of rotating.
    Write-Ok ("  clean block: {0} via {1} (opencode/{2})" -f $ip, $mode, $probe.Model)
    Write-WgcfState $name $mode
    return [pscustomobject]@{ Code = '200'; Method = $mode; Egress = $ip; Prefix = (Get-EgressPrefixFromIp $ip) }
  }

  # Not clean: release the route so the next candidate can take over.
  $tdSw = [System.Diagnostics.Stopwatch]::StartNew()
  if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
  elseif ($mode -eq 'wg-quick') { & wg-quick.exe down $conf *>$null 2>&1 }
  Write-RotateTiming ("{0} teardown" -f $name) $tdSw.Elapsed.TotalSeconds
  # Do not clear state.json here. A failed candidate must not erase the last
  # known-good account; the tunnel is down, and a relaunch should resume that
  # account rather than fall back to the host IP / warp-cli.

  if ($code -eq 'MODEL') {
    Write-Err ("  model '{0}' is not available to the opencode client - not a burned block" -f $Model)
    return [pscustomobject]@{ Code = 'MODEL'; Method = $mode }
  }
  Write-Warn ("  {0} on {1} - burned" -f $code, $ip)
  return [pscustomobject]@{ Code = $code; Method = $mode }
  }

  return [pscustomobject]@{ Code = 'NET'; Method = $mode }
}

function Reset-WarpBlockWgcf {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$MaxCycles = 10, [int]$CooldownSec = -1, [switch]$Force, [switch]$Rotate)
  if (-not (Test-Wgcf)) { Write-Err 'wgcf.exe not found'; return $false }
  if ($CooldownSec -lt 0) { $CooldownSec = $script:BurnCooldownSec }
  # burns.log is trimmed to one day, so a cooldown beyond that would silently
  # stop skipping anything. Clamp instead of pretending it works.
  if ($CooldownSec -gt $script:BurnRetentionSec) {
    Write-Warn ("cooldown {0} min exceeds the {1} min burn history; clamping" -f [int]($CooldownSec / 60), [int]($script:BurnRetentionSec / 60))
    $CooldownSec = $script:BurnRetentionSec
  }

  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Err 'wgcf account rotation needs WireGuard; run: oc2api.ps1 wgcf-setup'
    return $false
  }
  if (-not (Test-Elevated)) {
    Write-Warn 'activating a WireGuard tunnel needs an elevated shell (Run as Administrator)'
    return $false
  }

  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000)) {
    Write-Err 'another wgcf rotation or tunnel transition is in progress; try again'
    return $false
  }
  try {

  # pre-flight validates the model and can skip rotation. A clean block only
  # means "nothing to do" when it already comes from a wgcf account; a clean
  # warp-cli block is a different egress, so -Force rotates anyway.
  $state = Read-WgcfState
  # a stale state file (e.g. after a reboot) must not look like a live tunnel
  $wgcfActive = [bool]($state.active -and (Test-WgcfTunnelActive $state.method))
  $preSw = [System.Diagnostics.Stopwatch]::StartNew()
  $probe = Invoke-BlockProbe $Model
  Write-RotateTiming 'preflight probe' $preSw.Elapsed.TotalSeconds
  # -Rotate is a proactive rotation: it deliberately ignores the clean-block
  # short-circuit so a healthy-but-almost-spent /64 is replaced before it 429s.
  if (-not $Rotate -and $probe.Code -eq '200' -and ($wgcfActive -or -not $Force)) {
    Write-Ok ("current block is already clean for opencode/{0} - no rotation needed" -f $probe.Model)
    return $true
  }
  if ($probe.Code -eq 'MODEL') {
    Write-Err ("model '{0}' is not available to the opencode client; cannot validate a block. Pick a model from models.txt." -f (Normalize-Model $Model))
    return $false
  }
  $Model = $probe.Model

  # Proactive rotation remembers the current egress block and forces the new
  # account onto a different one; the current account is excluded below so we
  # cannot "rotate" onto the same clean tunnel.
  $prePrefix = ''
  if ($Rotate) {
    $prePrefix = Get-EgressPrefix
    if ($prePrefix) { Write-Info ("proactive rotate: current block {0}" -f $prePrefix) }
  }

  # A WireGuard tunnel owns the default route; warp-cli must let go first.
  # Remember whether it was connected so we can restore it if rotation fails.
  # Stop-WarpCliForTunnel waits for it to actually leave Connected; Always On
  # can bring it back, so each test re-asserts this again.
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  $warpWasConnected = $false
  if (Test-Path $warp) {
    $ws = (& $warp --accept-tos status 2>&1 | Out-String)
    if ($ws -match 'Status update:\s*Connected') {
      Write-Info 'disconnecting warp-cli so the WireGuard account can take the route...'
      $warpWasConnected = Stop-WarpCliForTunnel $warp
    }
  }

  $regSw = [System.Diagnostics.Stopwatch]::StartNew()
  Wgcf-Register -Count $MaxCycles | Out-Null
  Write-RotateTiming 'register' $regSw.Elapsed.TotalSeconds

  # Delete accounts already proven dead by earlier runs before this pass maps the
  # pool, so the scan never wastes cycles on them. A removed index is retired
  # and never reused; fresh registrations always extend past the high-water.
  [void](Invoke-WgcfPoolReap -Model $Model)

  $all = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })
  if ($all.Count -eq 0) {
    $all = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue)
  }
  if ($all.Count -eq 0) {
    Write-Err 'no wgcf accounts registered'
    if ($warpWasConnected -and (Test-Path $warp)) { & $warp --accept-tos connect *>$null 2>&1 }
    return $false
  }

  # Proactive rotation must leave the current account; otherwise the clean
  # tunnel is re-picked and nothing changes.
  if ($Rotate -and $state.active) {
    $others = @($all | Where-Object { $_.Name -ne $state.active })
    if ($others.Count -gt 0) { $all = $others }
  }

  # Ascending numeric scan. Walk account indices upward (account_01, 02, ...)
  # and persist the cursor so a later rotation resumes where this one stopped
  # instead of re-testing the whole pool. `next` is the lowest index not yet
  # tested in this pass; passing the last index means the whole pool was swept
  # with no clean block, so recycling + growth is the next step.
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $burnMap = Get-AccountBurnMap $Model
  $attemptMap = Get-AccountAttemptMap
  $isBurned = {
    param($d)
    $burnMap.ContainsKey($d.Name) -and (($now - [int64]$burnMap[$d.Name]) -lt $CooldownSec)
  }
  $isQuarantined = {
    param($d)
    $attemptMap.ContainsKey($d.Name) -and
    ([int]$attemptMap[$d.Name].Err -ge 3) -and
    (($now - [int64]$attemptMap[$d.Name].Last) -lt $script:QuarantineSec)
  }

  # Numeric index -> directory. $all is already filtered (the active account is
  # excluded on -Rotate); directories without a usable profile are skipped.
  $byIndex = @{}
  $maxIdx = 0
  $minIdx = 0
  foreach ($d in $all) {
    $idx = Get-AccountIndex $d.Name
    if ($idx -lt 1) { continue }
    $byIndex[$idx] = $d
    if ($idx -gt $maxIdx) { $maxIdx = $idx }
    if ($minIdx -eq 0 -or $idx -lt $minIdx) { $minIdx = $idx }
  }
  $coolingCount = @($all | Where-Object { (& $isBurned $_) -and -not (& $isQuarantined $_) }).Count
  $quarantinedCount = @($all | Where-Object { & $isQuarantined $_ }).Count
  if ($coolingCount -gt 0) {
    Write-Info ("{0} account(s) burned within the last {1} min will be recycled as the scan reaches them" -f $coolingCount, [int]($CooldownSec / 60))
  }
  if ($quarantinedCount -gt 0) {
    Write-Info ("{0} account(s) quarantined after repeated activation errors will be recycled" -f $quarantinedCount)
  }

  $scan = Read-WgcfScan
  $scanPass = [int]$scan.pass
  $next = 0
  if (($null -ne $scan.next) -and ($scan.dir -eq 'asc') -and ([int]$scan.next -ge 1) -and ([int]$scan.next -le $maxIdx)) {
    # resume the pass in progress
    $next = [int]$scan.next
  } else {
    # no asc cursor yet, the pool shrank below it, or the previous pass
    # finished: begin a fresh ascending pass at the lowest index
    $next = [Math]::Max($minIdx, 1)
    $scanPass++
  }
  Write-WgcfScan $next $scanPass $maxIdx 'asc'
  if ($next -gt 0) {
    Write-Info ("ascending scan: pass {0}, starting at account_{1:D2}" -f $scanPass, $next)
  }

  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  $attempts = 0
  $tested = @{}
  $burned = @{}
  $stop = $false
  $success = $false

  # Inventory-first pre-pass: a fresh clean 200 the audit already recorded is the
  # cheapest path to a different block. Try a bounded set whose recorded /64 is
  # not the block we are leaving before the ascending scan. Any failure (SAME,
  # 429, NET, ACT) just falls through to the normal scan; nothing is deleted here.
  $preMax = [int]$script:InventoryPrePass
  if ($preMax -gt 0) {
    $avoid = @()
    if ($prePrefix) { $avoid += $prePrefix }
    $ap = Get-WgcfActivePrefix $state.active
    if ($ap) { $avoid += $ap }
    $preTries = 0
    foreach ($e in @(Get-WgcfCleanInventory)) {
      if ($success -or $stop -or $preTries -ge $preMax) { break }
      $preName = [string]$e.Name
      if (-not $preName -or $preName -eq $state.active) { continue }
      if (Test-WgcfAccountPinned $preName $state.active) { continue }
      if ($burnMap.ContainsKey($preName)) { continue }
      if ($attemptMap.ContainsKey($preName)) {
        $rec = $attemptMap[$preName]
        if (([int]$rec.Err -ge $script:DeadAfterErrors) -and ((($now - [int64]$rec.Last)) -lt $script:QuarantineSec)) { continue }
      }
      $preDir = Join-Path $wgcfDir $preName
      if (-not (Test-Path (Join-Path $preDir 'wgcf-profile.conf'))) { continue }
      if ($avoid.Count -gt 0 -and $e.Prefix -and ($avoid -contains [string]$e.Prefix)) { continue }
      $preTries++
      Write-Info ("inventory pre-pass: activating known-clean {0} ({1})..." -f $preName, $e.Prefix)
      $res = Wgcf-TestAccount $preDir $Model -RequireDifferentPrefix $prePrefix
      $code = $res.Code
      $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
      Record-AccountAttempt $preName $code $pfx
      if ($code -eq '200') { $success = $true; break }
      if ($code -eq 'MODEL') { $stop = $true; break }
      if ($code -eq '429') { Record-AccountBurn $preName $Model $code; $burned[$preName] = $true; continue }
    }
  }

  while (-not $success -and -not $stop -and $next -ge 1 -and $next -le $maxIdx -and $attempts -lt $MaxCycles) {
    $idxNow = $next
    $next = $idxNow + 1
    $d = if ($byIndex.ContainsKey($idxNow)) { $byIndex[$idxNow] } else { $null }
    if (-not $d) { continue }
    if ($tested.ContainsKey($d.Name)) { continue }
    # Recycle, don't just skip: a quarantined or still-burned account only
    # wastes a slot. The active account and pinned backups are refused inside
    # Remove-WgcfAccount, and a fresh 429 from this pass is not in $burnMap yet,
    # so a just-burned account survives to be recycled by a later pass.
    if (& $isQuarantined $d) {
      Write-Info ("  {0}: quarantined - recycling" -f $d.Name)
      [void](Remove-WgcfAccount $d.Name 'quarantined' $state.active)
      continue
    }
    if (& $isBurned $d) {
      Write-Info ("  {0}: still burned - recycling" -f $d.Name)
      [void](Remove-WgcfAccount $d.Name 'burned' $state.active)
      continue
    }
    $tested[$d.Name] = $true
    $attempts++
    Write-Info ("wgcf cycle {0}/{1}: testing {2}..." -f $attempts, $MaxCycles, $d.Name)
    $res = Wgcf-TestAccount $d.FullName $Model -RequireDifferentPrefix $(if ($Rotate) { $prePrefix } else { '' })
    $code = $res.Code
    $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
    Record-AccountAttempt $d.Name $code $pfx
    if ($code -eq '200') { $success = $true; break }
    if ($code -eq 'SAME') { Write-Warn ("  {0} shares the current /64 - trying another" -f $d.Name); continue }
    if ($code -eq 'MODEL') { $stop = $true; break }
    if ($code -eq '429') { Record-AccountBurn $d.Name $Model $code; $burned[$d.Name] = $true; continue }
    if ($code -eq 'ACT') {
      $rec = if ($attemptMap.ContainsKey($d.Name)) { $attemptMap[$d.Name] } else { @{ Last = [int64]0; Err = 0; Act = 0 } }
      $rec.Err = [int]$rec.Err + 1
      $rec.Act = [int]$rec.Act + 1
      $rec.Last = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      $attemptMap[$d.Name] = $rec
      if ([int]$rec.Err -ge $script:DeadAfterErrors) {
        [void](Remove-WgcfAccount $d.Name ("{0} activation errors" -f [int]$rec.Err) $state.active)
      }
      continue
    }
    if ($code -eq 'NET') {
      $streak = Get-WgcfNetStreak $d.Name
      if ($streak -ge $script:RecycleNetStrikes) {
        [void](Remove-WgcfAccount $d.Name ("unreachable {0}x in a row" -f $streak) $state.active)
      } else {
        Write-Info ("  {0}: unreachable ({1}/{2}) - recycling on the next strike" -f $d.Name, $streak, $script:RecycleNetStrikes)
      }
    }
  }

  # The pass swept past the last index with no clean block. Recycling during the
  # sweep already dropped accounts that stayed burned or unreachable; growth now
  # registers a fresh batch (evicting a dead account first when the pool is at
  # the cap) and the next pass re-sweeps from the lowest surviving index.
  if (-not $success -and -not $stop -and $next -gt $maxIdx -and $MaxCycles -gt 0 -and $script:AutoGrowOnExhaust) {
    Write-WgcfScan ($maxIdx + 1) $scanPass $maxIdx 'asc'
    Write-Warn 'ascending scan reached the last account with no clean block - growing the wgcf pool'
    Auto-ScaleWarpPool -Model $Model -Force
    $oldMax = $maxIdx
    $newMax = 0
    foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })) {
      $idx = Get-AccountIndex $d.Name
      if ($idx -gt $newMax) { $newMax = $idx }
    }
    # Rebuild the index map: Auto-Scale may have recycled accounts below the top.
    $byIndex = @{}
    $minIdx = 0
    foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })) {
      $idx = Get-AccountIndex $d.Name
      if ($idx -lt 1) { continue }
      $byIndex[$idx] = $d
      if ($minIdx -eq 0 -or $idx -lt $minIdx) { $minIdx = $idx }
    }
    if ($newMax -gt $oldMax) {
      $scanPass++
      $maxIdx = $newMax
      Write-Info ("ascending scan: {0} new account(s) - testing fresh batch" -f ($newMax - $oldMax))
      $growTests = 0
      for ($j = $oldMax + 1; $j -le $newMax -and $growTests -lt $script:GrowBatch; $j++) {
        $d = if ($byIndex.ContainsKey($j)) { $byIndex[$j] } else { $null }
        if (-not $d -or -not (Test-Path (Join-Path $d.FullName 'wgcf-profile.conf'))) { continue }
        if ($tested.ContainsKey($d.Name)) { continue }
        $tested[$d.Name] = $true
        $growTests++
        Write-Info ("wgcf grow cycle {0}: testing {1}..." -f $growTests, $d.Name)
        $res = Wgcf-TestAccount $d.FullName $Model -RequireDifferentPrefix $(if ($Rotate) { $prePrefix } else { '' }) -Fresh
        $code = $res.Code
        $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
        Record-AccountAttempt $d.Name $code $pfx
        if ($code -eq '200') { $success = $true; break }
        if ($code -eq 'SAME') { Write-Warn ("  {0} shares the current /64 - trying another" -f $d.Name); continue }
        if ($code -eq 'MODEL') { $stop = $true; break }
        if ($code -eq '429') { Record-AccountBurn $d.Name $Model $code; $burned[$d.Name] = $true; continue }
        if ($code -eq 'ACT') {
          $rec = if ($attemptMap.ContainsKey($d.Name)) { $attemptMap[$d.Name] } else { @{ Last = [int64]0; Err = 0; Act = 0 } }
          $rec.Err = [int]$rec.Err + 1
          $rec.Act = [int]$rec.Act + 1
          $rec.Last = [DateTimeOffset]::Now.ToUnixTimeSeconds()
          $attemptMap[$d.Name] = $rec
          if ([int]$rec.Err -ge $script:DeadAfterErrors) {
            [void](Remove-WgcfAccount $d.Name ("{0} activation errors" -f [int]$rec.Err) $state.active)
          }
          continue
        }
        if ($code -eq 'NET') {
          $streak = Get-WgcfNetStreak $d.Name
          if ($streak -ge $script:RecycleNetStrikes) {
            [void](Remove-WgcfAccount $d.Name ("unreachable {0}x in a row" -f $streak) $state.active)
          }
        }
      }
    }
    # The next pass re-sweeps the whole pool from the lowest surviving index.
    $next = [Math]::Max($minIdx, 1)
  }

  if (-not $stop) { Write-WgcfScan ([Math]::Max($next, 1)) $scanPass $maxIdx 'asc' }

  $ErrorActionPreference = $prev
  if ($success) { return $true }
  if ($stop) {
    if ($warpWasConnected -and (Test-Path $warp)) {
      Write-Info 'restoring warp-cli egress...'
      & $warp --accept-tos connect *>$null 2>&1
    }
    Write-Err 'model error is not a burned block; stopping rotation'
    return $false
  }

  # No candidate passed. Leaving active:"" with no tunnel forces a manual
  # gateway restart, so put the last known-good account back on the wire.
  # Re-read state.json here instead of trusting the snapshot from the start:
  # a rotation/fallback may have updated it earlier in this run, and a stale
  # read would restore the wrong (or no) account. Restore even when the account
  # was tested this run, unless it was actually burned (429) - a NET failure is
  # environmental, not a bad account.
  $restored = $false
  $stateNow = Read-WgcfState
  $restoreAcct = if ($stateNow.active) { $stateNow.active } else { $state.active }
  if ($restoreAcct -and -not $burned.ContainsKey($restoreAcct)) {
    $prevProf = Join-Path (Join-Path $wgcfDir $restoreAcct) 'wgcf-profile.conf'
    if (Test-Path $prevProf) {
      Write-Warn ("no clean block - restoring previous account {0}" -f $restoreAcct)
      if ($mode -eq 'wireguard') {
        $restored = Start-WgcfWireGuardTunnel $prevProf
      } elseif ($mode -eq 'wg-quick') {
        $tconf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
        Copy-Item $prevProf $tconf -Force -ErrorAction SilentlyContinue
        & wg-quick.exe up $tconf *>$null 2>&1
        Start-Sleep -Seconds 3
        $restored = $true
      }
      if ($restored) {
        Write-WgcfState $restoreAcct $mode
        Write-Ok ("restored {0}; tunnel kept up" -f $restoreAcct)
      }
    }
  }
  if (-not $restored -and $warpWasConnected -and (Test-Path $warp)) {
    Write-Info 'restoring warp-cli egress...'
    & $warp --accept-tos connect *>$null 2>&1
  }
  Write-Err ("no clean block after testing {0} wgcf accounts" -f $attempts)
  return $false
  } finally { Exit-WgcfTunnelLock }
}

# Re-activate the account recorded in state.json without probing or rotating.
# The panel calls this at startup so a reboot or relaunch returns to the same
# /64 instead of silently serving from the host IP or warp-cli. A record that is
# missing, unreadable, or whose profile is gone is left alone (no guesswork).
function Wgcf-Resume {
  $state = Read-WgcfState
  if (-not $state.active) {
    Write-Info 'no last active wgcf account recorded; nothing to resume'
    return $true
  }
  $profile = Join-Path (Join-Path $wgcfDir $state.active) 'wgcf-profile.conf'
  if (-not (Test-Path -LiteralPath $profile)) {
    Write-Warn ("last active account {0} has no profile; cannot resume" -f $state.active)
    return $false
  }
  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Info ("wgcf resume needs WireGuard (current mode: {0}); leaving the route alone" -f $mode)
    return $true
  }
  if (Test-WgcfTunnelActive $mode) {
    Write-Ok ("wgcf account {0} is already active" -f $state.active)
    return $true
  }
  if (-not (Test-Elevated)) {
    Write-Warn 'activating a WireGuard tunnel needs an elevated shell (Run as Administrator)'
    return $false
  }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000)) {
    Write-Err 'another wgcf rotation or tunnel transition is in progress; try again'
    return $false
  }
  try {
    # The account tunnel and warp-cli cannot share the route; let warp-cli go.
    $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warpWasConnected = $false
    if (Test-Path $warp) {
      $ws = (& $warp --accept-tos status 2>&1 | Out-String)
      if ($ws -match 'Status update:\s*Connected') {
        Write-Info 'disconnecting warp-cli so the WireGuard account can take the route...'
        & $warp --accept-tos disconnect *>$null 2>&1
        $warpWasConnected = $true
        [void](Wait-Until ({ -not ((& $warp --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected') }.GetNewClosure()) 4 250)
      }
    }

    Write-Info ("resuming last active wgcf account {0}..." -f $state.active)
    $started = $false
    if ($mode -eq 'wireguard') {
      $started = Start-WgcfWireGuardTunnel $profile
    } else {
      $tconf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
      Copy-Item $profile $tconf -Force -ErrorAction SilentlyContinue
      & wg-quick.exe up $tconf *>$null 2>&1
      Start-Sleep -Seconds 3
      $started = $true
    }

    # A service that reports Running before the handshake settles is not proof
    # of a live peer. Test the real egress the same way rotation does, bounded so
    # a dead account cannot hold up boot; then fall back to warp-cli.
    $ip = ''
    if ($started) {
      $deadline = (Get-Date).AddSeconds(15)
      while ((Get-Date) -lt $deadline) {
        $trace = & curl.exe -6 -s --noproxy '*' --max-time 4 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
        $ip = ((@($trace) | Where-Object { $_ -match '^ip=' }) -replace '^ip=', '') -join ''
        if ($ip) { break }
        Start-Sleep -Milliseconds 400
      }
    }

    if ($started -and $ip) {
      Write-WgcfState $state.active $mode
      Write-Ok ("wgcf account {0} restored (egress {1})" -f $state.active, $ip)
      return $true
    }

    Write-Warn ("could not verify wgcf account {0}; tearing it down" -f $state.active)
    if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
    elseif (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
      & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
    }
    if ($warpWasConnected -and (Test-Path $warp)) {
      Write-Info 'restoring warp-cli egress...'
      & $warp --accept-tos connect *>$null 2>&1
    }
    return $false
  } finally { Exit-WgcfTunnelLock }
}

# ---------------------------------------------------------------------------
# Parallel clean-block checker (userspace wireproxy)
# Each account is probed through its own wireproxy HTTP listener: a userspace
# WireGuard client with no TUN, no route change, no elevation. The live wgcf
# tunnel, warp-cli, the gateway, state.json and the real session DB are never
# touched. A NET is only final after every configured port failed in the same
# sweep, so a cold UDP path is not mistaken for a dead account.
# ---------------------------------------------------------------------------

function Get-WgcfParallelPort {
  for ($i = 0; $i -lt 40; $i++) {
    try {
      $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
      $l.Start()
      $port = ([Net.IPEndPoint]$l.LocalEndpoint).Port
      $l.Stop()
      if ($port -gt 1024) { return $port }
    } catch {}
  }
  return 0
}

function Get-WgcfProbeCode([string]$Text) {
  if ($Text -match '"text"') { return '200' }
  if ($Text -match 'Free usage limit') { return '429' }
  if ($Text -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return 'MODEL' }
  return 'ERR'
}

# The raw wgcf profile with the peer port moved to this sweep's port and a
# loopback [http] listener appended. The account's own profile is never changed.
function New-WgcfWireproxyConf {
  param([string]$Profile, [int]$Port, [int]$EndpointPort, [string]$Dir)
  $text = [System.IO.File]::ReadAllText($Profile)
  $hostPart = '162.159.192.1'
  $pm = [regex]::Match($text, '(?m)^\s*Endpoint\s*=\s*([0-9.]+):\d+')
  if ($pm.Success) { $hostPart = $pm.Groups[1].Value }
  $endpoint = '{0}:{1}' -f $hostPart, $EndpointPort
  $text = [regex]::Replace($text, '(?m)^\s*Endpoint\s*=[^\r\n]*', ('Endpoint = ' + $endpoint))
  $text = $text.TrimEnd() + "`r`n`r`n[http]`r`nBindAddress = 127.0.0.1:$Port`r`n"
  $conf = Join-Path $Dir ("wp-{0}-{1}.conf" -f $EndpointPort, $Port)
  [System.IO.File]::WriteAllText($conf, $text, (New-Object System.Text.UTF8Encoding($false)))
  return $conf
}

function Stop-WgcfParallelProc($Proc) {
  if (-not $Proc) { return }
  try { if (-not $Proc.HasExited) { Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
  # Stop-Process returns before the child is reaped; wait so a caller's
  # process sweep does not see a just-killed wireproxy still in the table.
  try { [void]$Proc.WaitForExit(3000) } catch {}
}

# Probe a batch of accounts in parallel. Each slice of $Concurrency starts its
# own proxies, traces, and probes; a slice is fully torn down before the next
# one so the process count is bounded no matter how big the inventory is.
function Invoke-WgcfParallelWave {
  param([object[]]$Accounts, [string]$Model = 'deepseek-v4.1-flash-free', [string]$Wireproxy = '', [int]$Concurrency = -1, [int]$TimeoutSec = -1)
  $Model = Normalize-Model $Model
  if (-not $Wireproxy) { $Wireproxy = Get-WireproxyExe }
  if (-not $Wireproxy) { return @() }
  if ($Concurrency -lt 1) { $Concurrency = [int]$script:ParallelConcurrency }
  if ($TimeoutSec -lt 1) { $TimeoutSec = [int]$script:ParallelTimeoutSec }
  $ports = @(Get-WgcfEndpointPortOrder)
  $maxAttempts = [Math]::Max(1, [int]$script:ParallelNetPorts)
  $exe = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
  $root = Join-Path $env:TEMP ('oc-unlimited-par-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $root | Out-Null
  $allProcs = New-Object System.Collections.ArrayList
  $results = New-Object System.Collections.ArrayList
  try {
    for ($start = 0; $start -lt $Accounts.Count; $start += $Concurrency) {
      $end = [Math]::Min($start + $Concurrency, $Accounts.Count) - 1
      $slice = @($Accounts[$start..$end])
      $slots = New-Object System.Collections.ArrayList
      foreach ($a in $slice) {
        $prof = Join-Path $a.Dir 'wgcf-profile.conf'
        $acct = Join-Path $a.Dir 'wgcf-account.toml'
        if (-not (Test-Path $prof) -or -not (Test-Path $acct)) {
          [void]$results.Add([pscustomobject]@{ Name = $a.Name; Code = 'ACT'; Prefix = ''; Egress = '' })
          continue
        }
        [void]$slots.Add([pscustomobject]@{
          Name = $a.Name; Dir = $a.Dir; Profile = $prof
          Port = 0; Proc = $null; Code = 'ERR'; Prefix = ''; Egress = ''
          HasEgress = $false; Up = $false; Trace = $null; TraceOut = ''
          ProbeProc = $null; OutTask = $null; ErrTask = $null
        })
      }
      if ($slots.Count -eq 0) { continue }
      for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
        $pending = @($slots | Where-Object { -not $_.HasEgress })
        if ($pending.Count -eq 0) { break }
        $epPort = $ports[$attempt % $ports.Count]
        foreach ($s in $pending) {
          Stop-WgcfParallelProc $s.Proc
          $s.Proc = $null
          $s.Up = $false
          $s.Port = Get-WgcfParallelPort
          if ($s.Port -le 0) { continue }
          $conf = New-WgcfWireproxyConf -Profile $s.Profile -Port $s.Port -EndpointPort $epPort -Dir $root
          $o = Join-Path $root ("wp-{0}-{1}.out" -f $s.Name, $epPort)
          $e = Join-Path $root ("wp-{0}-{1}.err" -f $s.Name, $epPort)
          try {
            $p = Start-Process -FilePath $Wireproxy -ArgumentList @('-s', '-c', ('"' + $conf + '"')) -WindowStyle Hidden -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
          } catch { continue }
          [void]$allProcs.Add($p)
          $s.Proc = $p
          $deadline = (Get-Date).AddSeconds(15)
          while ((Get-Date) -lt $deadline) {
            if ($p.HasExited) { break }
            try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $s.Port); $c.Close(); $s.Up = $true; break } catch {}
            Start-Sleep -Milliseconds 200
          }
        }
        $up = @($slots | Where-Object { $_.Up -and -not $_.HasEgress })
        foreach ($t in $up) {
          $out = Join-Path $root ("trace-{0}-{1}.out" -f $t.Name, $epPort)
          $er = Join-Path $root ("trace-{0}-{1}.err" -f $t.Name, $epPort)
          try {
            $tp = Start-Process -FilePath 'curl.exe' -ArgumentList @('-s', '--max-time', '10', '-x', ('http://127.0.0.1:' + $t.Port), 'https://www.cloudflare.com/cdn-cgi/trace') -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $er
            [void]$allProcs.Add($tp)
            $t.Trace = $tp
            $t.TraceOut = $out
          } catch {}
        }
        foreach ($t in $up) { if ($t.Trace) { [void]$t.Trace.WaitForExit(12000) } }
        foreach ($t in $up) {
          $ip = ''
          try {
            if ($t.TraceOut -and (Test-Path -LiteralPath $t.TraceOut)) {
              $ip = [string](ConvertFrom-TraceIp (Get-Content -LiteralPath $t.TraceOut -ErrorAction SilentlyContinue))
            }
          } catch {}
          if ($ip) {
            $t.HasEgress = $true
            $t.Egress = $ip
            $t.Prefix = Get-EgressPrefixFromIp $ip
          } else {
            Stop-WgcfParallelProc $t.Proc
            $t.Proc = $null
            $t.Up = $false
          }
        }
      }
      # Tunnel carried traffic: run the real opencode probe through it.
      $probes = @($slots | Where-Object { $_.HasEgress -and $_.Up })
      $pi = 0
      foreach ($s in $probes) {
        $pi++
        $db = Join-Path $root ("probe-{0}-{1}.db" -f $s.Name, $pi)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = ('run --standalone --archived -m opencode/{0} --format json a' -f $Model)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['OPENCODE_DB'] = $db
        $psi.EnvironmentVariables['HTTPS_PROXY'] = ('http://127.0.0.1:' + $s.Port)
        $psi.EnvironmentVariables['HTTP_PROXY'] = ('http://127.0.0.1:' + $s.Port)
        $psi.EnvironmentVariables['NO_PROXY'] = ''
        $psi.EnvironmentVariables['ALL_PROXY'] = ''
        $psi.EnvironmentVariables['PROXY'] = ''
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try { [void]$proc.Start() } catch { $s.Code = 'ERR'; continue }
        $s.ProbeProc = $proc
        $s.OutTask = $proc.StandardOutput.ReadToEndAsync()
        $s.ErrTask = $proc.StandardError.ReadToEndAsync()
        [void]$allProcs.Add($proc)
      }
      foreach ($s in $probes) {
        $p = $s.ProbeProc
        if (-not $p) { continue }
        [void]$p.WaitForExit($TimeoutSec * 1000)
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
        $txt = ''
        try { $txt = [string]$s.OutTask.Result } catch {}
        try { $txt = $txt + "`n" + [string]$s.ErrTask.Result } catch {}
        $s.Code = Get-WgcfProbeCode $txt
      }
      foreach ($s in $slots) {
        if (-not $s.HasEgress) { $s.Code = 'NET' }
        Stop-WgcfParallelProc $s.Proc
        [void]$results.Add([pscustomobject]@{ Name = $s.Name; Code = $s.Code; Prefix = $s.Prefix; Egress = $s.Egress })
      }
    }
  } finally {
    foreach ($p in $allProcs) {
      try {
        if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        if ($p) { [void]$p.WaitForExit(3000) }
      } catch {}
    }
    try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch {}
  }
  return @($results)
}

# Turn one verdict into pool action. 200 -> inventory (recorded with its /64);
# 429 -> burn + delete; NET (all ports failed) -> delete. ACT/ERR/MODEL are never
# delete evidence: a probe or model error is not a dead account. Remove-WgcfAccount
# still enforces the active/pinned/last-two guards.
function Invoke-WgcfParallelAction {
  param([string]$Name, [string]$Code, [string]$Prefix = '', [string]$Model = 'deepseek-v4.1-flash-free', [string]$Active = '', [switch]$NoDelete)
  if (-not $Name) { return }
  Record-AccountAttempt $Name $Code $Prefix
  switch ($Code) {
    '200'   { Write-Ok ("  {0}: clean inventory ({1})" -f $Name, $Prefix) }
    '429'   {
      Write-Warn ("  {0}: burned (429)" -f $Name)
      Record-AccountBurn $Name $Model '429'
      if (-not $NoDelete) { [void](Remove-WgcfAccount $Name 'burned (parallel)' $Active) }
    }
    'NET'   {
      if ($NoDelete) { Write-Info ("  {0}: unreachable (kept, no-delete)" -f $Name) }
      else { [void](Remove-WgcfAccount $Name 'unreachable (parallel)' $Active) }
    }
    'MODEL' { Write-Warn ("  {0}: model unavailable - kept" -f $Name) }
    'ACT'   { Write-Info ("  {0}: activation error - kept" -f $Name) }
    default { Write-Info ("  {0}: {1} - kept" -f $Name, $Code) }
  }
}

# Fill the clean inventory without touching the wire. Candidates are the ones
# the serial audit would test: non-active, non-pinned, no fresh-clean 200, not
# burned/quarantined. Batch 0 means the configured default; negative means all.
function Invoke-WgcfParallelCheck {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$Batch = 0, [switch]$NoDelete, [switch]$Rescan)
  $Model = Normalize-Model $Model
  $wp = Get-WireproxyExe
  if (-not $wp) { Write-Err 'wireproxy not available (pinned binary missing) - parallel check skipped'; return $null }
  if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return $null }
  if ($Batch -eq 0) { $Batch = if ($Rescan) { [int]$script:RescanBatch } else { [int]$script:ParallelBatch } }
  $state = Read-WgcfState
  $active = [string]$state.active
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $burnMap = Get-AccountBurnMap $Model
  $attemptMap = Get-AccountAttemptMap
  $cleanLookup = @{}
  foreach ($c in @(Get-WgcfCleanAccounts)) { $cleanLookup[$c] = $true }
  if ($Rescan) {
    # Re-verify accounts already stored as clean: refresh the 200 timestamp so the
    # inventory keeps its freshness, and reap any /64 that has since turned 429 or
    # gone dark. Oldest evidence first, so the stalest block is re-checked first.
    $candidates = @(Get-WgcfCleanInventory | Where-Object {
        $n = $_.Name
        (Test-Path (Join-Path (Join-Path $wgcfDir $n) 'wgcf-profile.conf')) -and
        -not (Test-WgcfAccountPinned $n $active) -and
        -not $burnMap.ContainsKey($n) -and
        -not ($attemptMap.ContainsKey($n) -and
              ([int]$attemptMap[$n].Err -ge $script:DeadAfterErrors) -and
              (($now - [int64]$attemptMap[$n].Last) -lt $script:QuarantineSec))
      } | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; FullName = (Join-Path $wgcfDir $_.Name); AgeSec = [int64]$_.AgeSec }
      } | Sort-Object AgeSec -Descending)
  } else {
    $candidates = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object {
        $_.Name -match '^account_\d+$' -and
        (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) -and
        -not (Test-WgcfAccountPinned $_.Name $active) -and
        -not $cleanLookup.ContainsKey($_.Name) -and
        -not $burnMap.ContainsKey($_.Name) -and
        -not ($attemptMap.ContainsKey($_.Name) -and
              ([int]$attemptMap[$_.Name].Err -ge $script:DeadAfterErrors) -and
              (($now - [int64]$attemptMap[$_.Name].Last) -lt $script:QuarantineSec))
      } | Sort-Object {
        $n = $_.Name
        if ($attemptMap.ContainsKey($n)) { [int64]$attemptMap[$n].Last } else { [int64]0 }
      })
  }
  if ($Batch -gt 0 -and $candidates.Count -gt $Batch) { $candidates = @($candidates | Select-Object -First $Batch) }
  if ($candidates.Count -eq 0) {
    Write-Info $(if ($Rescan) { 'rescan: no stored clean accounts to test' } else { 'parallel check: nothing to test' })
    return [pscustomobject]@{ Tested = 0; Clean = 0; Dead = 0; Inventory = [int]@(Get-WgcfCleanAccounts).Count }
  }
  $accts = @($candidates | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Dir = $_.FullName } })
  $label = if ($Rescan) { 'rescan' } else { 'parallel check' }
  Write-Info ("{0}: {1} account(s), {2} at a time, {3} port(s)" -f $label, $accts.Count, $script:ParallelConcurrency, $script:ParallelNetPorts)
  $results = @(Invoke-WgcfParallelWave -Accounts $accts -Model $Model -Wireproxy $wp)
  # A sweep where every probe came back NET is almost always the probe path
  # (wireproxy / nested WireGuard / a transient endpoint outage), not the
  # accounts: keep them rather than wipe a healthy pool on infrastructure
  # failure. Real per-account NETs (a mixed sweep) still delete.
  $netCount = @($results | Where-Object { $_.Code -eq 'NET' }).Count
  $probeDown = ($results.Count -ge 2 -and $netCount -eq $results.Count)
  if ($probeDown) {
    Write-Warn ("{0}: all {1} probe(s) returned NET - treating as probe-path failure; keeping accounts" -f $label, $netCount)
  }
  $skipDelete = [bool]($NoDelete -or $probeDown)
  foreach ($r in $results) {
    Invoke-WgcfParallelAction -Name $r.Name -Code $r.Code -Prefix $r.Prefix -Model $Model -Active $active -NoDelete:$skipDelete
  }
  $reaped = if ($skipDelete) { 0 } else { Invoke-WgcfPoolReap -Model $Model -Active $active }
  $clean = @($results | Where-Object { $_.Code -eq '200' }).Count
  $dead = @($results | Where-Object { $_.Code -eq 'NET' -or $_.Code -eq '429' }).Count
  $inv = [int]@(Get-WgcfCleanAccounts).Count
  Write-Host ("[oc2api] {0}: tested={1} clean={2} dead={3} reaped={4} inventory={5}" -f $label, $results.Count, $clean, $dead, $reaped, $inv)
  return [pscustomobject]@{ Tested = $results.Count; Clean = $clean; Dead = $dead; Reaped = $reaped; Inventory = $inv }
}

# Inventory sweep: test a small batch of non-active, non-pinned accounts to keep
# a battery of known-clean /64s ready for rotation, then reap the dead ones. It
# is deliberately not a rotation: every test tears its tunnel down and the account
# in state.json is restored afterwards, so a sweep never steals the live wire or
# consumes an account's budget beyond the tiny probe. It yields to a forced pick
# (UseRequestFile) and to any other tunnel holder (per-account lock, zero wait).
function Wgcf-Audit {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$Batch = 6)
  $Model = Normalize-Model $Model
  if ($Batch -lt 1) { $Batch = 1 }

  # Userspace path first: wireproxy checks need no elevation, no tunnel and no
  # route change, so the live egress and the gateway are never at risk. The
  # serial sweep below is only the fallback when the pinned binary is missing.
  if (Get-WireproxyExe) {
    if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return $false }
    try {
      if (Test-Path -LiteralPath $wgcfUseRequestFile) {
        $ts = [int64]0
        $raw = Get-Content -LiteralPath $wgcfUseRequestFile -Raw -ErrorAction SilentlyContinue
        if ([int64]::TryParse(([string]$raw).Trim(), [ref]$ts) -and ((([DateTimeOffset]::Now.ToUnixTimeSeconds()) - $ts) -lt 120)) {
          Write-Info 'audit: a forced pick is pending - yielding'
          return [pscustomobject]@{ Tested = 0; Clean = 0; Dead = 0; Reaped = 0; Inventory = [int]@(Get-WgcfCleanAccounts).Count; Yielded = $true }
        }
      }
    } catch {}
    $pr = Invoke-WgcfParallelCheck -Model $Model -Batch $Batch
    if ($pr) {
      $reaped = Invoke-WgcfPoolReap -Model $Model
      return [pscustomobject]@{ Tested = $pr.Tested; Clean = $pr.Clean; Dead = $pr.Dead; Reaped = $reaped; Inventory = $pr.Inventory; Yielded = $false }
    }
  }

  if (-not (Test-Wgcf)) { Write-Err 'wgcf.exe not found'; return $false }
  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Err ("wgcf audit needs WireGuard activation (current mode: {0})" -f $mode)
    return $false
  }
  if (-not (Test-Elevated)) {
    Write-Warn 'activating a WireGuard tunnel needs an elevated shell (Run as Administrator)'
    return $false
  }
  if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return $false }

  $state = Read-WgcfState
  $active = [string]$state.active
  # Remember whether warp-cli owned the route before the sweep; each test knocks
  # it down, so if nothing is restored afterwards we must hand egress back.
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  $warpWasConnected = $false
  if (Test-Path $warp) {
    try {
      $ws = (& $warp --accept-tos status 2>&1 | Out-String)
      if ($ws -match 'Status update:\s*Connected') { $warpWasConnected = $true }
    } catch {}
  }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $burnMap = Get-AccountBurnMap $Model
  $attemptMap = Get-AccountAttemptMap
  $freshClean = @(Get-WgcfCleanAccounts)
  $cleanLookup = @{}
  foreach ($c in $freshClean) { $cleanLookup[$c] = $true }

  # Candidate order: least-recently-tested first, so stale inventory is refreshed
  # ahead of accounts that were just checked. Active, pinned and fresh-clean
  # accounts are skipped; a fresh clean account is already inventory.
  $candidates = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object {
      $_.Name -match '^account_\d+$' -and
      (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) -and
      -not (Test-WgcfAccountPinned $_.Name $active) -and
      -not $cleanLookup.ContainsKey($_.Name) -and
      -not $burnMap.ContainsKey($_.Name) -and
      -not ($attemptMap.ContainsKey($_.Name) -and
            ([int]$attemptMap[$_.Name].Err -ge $script:DeadAfterErrors) -and
            (($now - [int64]$attemptMap[$_.Name].Last) -lt $script:QuarantineSec))
    } | Sort-Object {
      $n = $_.Name
      if ($attemptMap.ContainsKey($n)) { [int64]$attemptMap[$n].Last } else { [int64]0 }
    })

  $tested = 0
  $clean = 0
  $dead = 0
  $yielded = $false
  foreach ($d in $candidates) {
    if ($tested -ge $Batch) { break }
    # A forced pick writes this marker before waiting for the lock; step aside so
    # the user never waits behind a background sweep.
    try {
      if (Test-Path -LiteralPath $wgcfUseRequestFile) {
        $ts = [int64]0
        $raw = Get-Content -LiteralPath $wgcfUseRequestFile -Raw -ErrorAction SilentlyContinue
        if ([int64]::TryParse(([string]$raw).Trim(), [ref]$ts) -and (($now - $ts) -lt 120)) {
          Write-Info 'audit: a forced pick is pending - yielding'
          $yielded = $true
          break
        }
      }
    } catch {}
    # Never hold the tunnel while another transition owns it. Zero wait keeps the
    # audit non-blocking; it simply resumes on a later sweep.
    if (-not (Enter-WgcfTunnelLock -TimeoutMs 0)) {
      Write-Info 'audit: tunnel is busy - yielding'
      $yielded = $true
      break
    }
    try {
      $tested++
      Write-Info ("audit {0}/{1}: testing {2}..." -f $tested, $Batch, $d.Name)
      $res = Wgcf-TestAccount $d.FullName $Model -Audit
      $code = [string]$res.Code
      $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
      Record-AccountAttempt $d.Name $code $pfx
      if ($code -eq '200') { $clean++ }
      elseif ($code -eq '429') { Record-AccountBurn $d.Name $Model $code; $dead++ }
      elseif ($code -eq 'NET' -or $code -eq 'ACT') { $dead++ }
      elseif ($code -eq 'MODEL') { Write-Warn 'audit: model unavailable - stopping'; break }
    } finally { Exit-WgcfTunnelLock }
  }

  # Delete whatever the fresh evidence proves dead, then put the account that was
  # on the wire before the sweep back. Resume is a no-op when it is already up.
  $reaped = Invoke-WgcfPoolReap -Model $Model -Active $active
  $restored = $false
  if ($active) {
    $prof = Join-Path (Join-Path $wgcfDir $active) 'wgcf-profile.conf'
    if (Test-Path -LiteralPath $prof) {
      if (-not (Test-WgcfTunnelActive $mode)) {
        Write-Info ("audit: restoring {0}" -f $active)
        [void](Wgcf-Resume)
      }
      $restored = [bool](Test-WgcfTunnelActive $mode)
    }
  }
  if (-not $restored -and $warpWasConnected -and (Test-Path $warp)) {
    Write-Info 'audit: restoring warp-cli egress'
    & $warp --accept-tos connect *>$null 2>&1
  }

  $cleanNow = @(Get-WgcfCleanAccounts).Count
  Write-Host ("[oc2api] audit: tested={0} clean={1} dead={2} reaped={3} inventory={4} yielded={5}" -f $tested, $clean, $dead, $reaped, $cleanNow, $yielded)
  return [pscustomobject]@{ Tested = $tested; Clean = $clean; Dead = $dead; Reaped = $reaped; Inventory = $cleanNow; Yielded = $yielded }
}

# Force one named account onto the wire, bypassing rotation, burn cool-down, and
# quarantine. This is the manual lever behind the account list: `wgcf-list`
# shows the pool, `wgcf-use N` puts exactly that account on the wire even when
# the scheduler would skip it. The tunnel is kept only when it actually carries
# traffic; otherwise the previous account (or warp-cli) is restored so a forced
# pick cannot leave the host without egress.
function Wgcf-Use {
  param([string]$Account, [switch]$Probe, [string]$Model = 'deepseek-v4.1-flash-free')

  if (-not $Account) { Write-Err 'usage: wgcf-use <account>  (e.g. 64 or account_64)'; return $false }
  $name = $Account.Trim()
  if ($name -match '^\d+$') { $name = 'account_' + $name }
  if ($name -notmatch '^account_\d+$') {
    Write-Err ("'{0}' is not an account name (expected account_N or N)" -f $Account)
    return $false
  }
  # Tell a background audit to yield. Timestamped and self-expiring, so an
  # aborted pick leaves nothing that can wedge the sweep.
  try { Set-Content -LiteralPath $wgcfUseRequestFile -Value ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Encoding ASCII } catch {}
  $dir = Join-Path $wgcfDir $name
  $profile = Join-Path $dir 'wgcf-profile.conf'
  if (-not (Test-Path -LiteralPath $dir)) { Write-Err ("no such account: {0}" -f $name); Set-WgcfUseOutcome $name $false 'no such account'; return $false }
  if (-not (Test-Path -LiteralPath $profile)) { Write-Err ("{0} has no profile (run wgcf-register)" -f $name); Set-WgcfUseOutcome $name $false 'no profile'; return $false }

  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Err ("wgcf-use needs WireGuard activation (current mode: {0})" -f $mode)
    Set-WgcfUseOutcome $name $false ('needs WireGuard activation (mode: {0})' -f $mode)
    return $false
  }
  if (-not (Test-Elevated)) {
    Write-Warn 'activating a WireGuard tunnel needs an elevated shell (Run as Administrator)'
    Set-WgcfUseOutcome $name $false 'needs an elevated shell'
    return $false
  }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000)) {
    Write-Err 'another wgcf rotation or tunnel transition is in progress; try again'
    Set-WgcfUseOutcome $name $false 'another tunnel transition is in progress'
    return $false
  }
  try {
    $prev = Read-WgcfState
    $prevProfile = if ($prev.active) { Join-Path (Join-Path $wgcfDir $prev.active) 'wgcf-profile.conf' } else { '' }
    $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warpWasConnected = $false
    if (Test-Path $warp) {
      $ws = (& $warp --accept-tos status 2>&1 | Out-String)
      if ($ws -match 'Status update:\s*Connected') {
        Write-Info 'disconnecting warp-cli so the WireGuard account can take the route...'
        & $warp --accept-tos disconnect *>$null 2>&1
        $warpWasConnected = $true
        [void](Wait-Until ({ -not ((& $warp --accept-tos status 2>&1 | Out-String) -match 'Status update:\s*Connected') }.GetNewClosure()) 4 250)
      }
    }

    Write-Info ("forcing wgcf account {0} onto the wire..." -f $name)
    # Same port-cycle rotation uses. A WireGuard peer that is dark on one UDP
    # port is often reachable on another, so a manual switch-back must not report
    # NET on the first miss (verified: profiles pin :2408 and that port is
    # frequently a no-handshake while 1701/4500 work). Test the profile's peer
    # host across the port order before giving up.
    $hostPart = '162.159.192.1'
    try {
      $pm = [regex]::Match([System.IO.File]::ReadAllText($profile), '(?m)^\s*Endpoint\s*=\s*([0-9.]+):\d+')
      if ($pm.Success) { $hostPart = $pm.Groups[1].Value }
    } catch {}
    $ports = @(Get-WgcfEndpointPortOrder)
    $maxAttempts = Get-WgcfTestAttempts
    $ip = ''
    $everStarted = $false
    $lastReason = ''
    for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
      $endpoint = Get-WgcfRetryEndpoint -PeerHost $hostPart -Attempt $attempt -Ports $ports
      # Always-On warp-cli can reclaim the route between attempts; knock it back
      # down before each install (the first disconnect was done above).
      if ($warp) { [void](Stop-WarpCliForTunnel $warp) }
      Write-Info ("  activating {0} via {1} ({2})..." -f $name, $mode, $endpoint)
      $started = $false
      if ($mode -eq 'wireguard') {
        $started = Start-WgcfWireGuardTunnel $profile -Endpoint $endpoint
      } else {
        $tconf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
        Copy-Item $profile $tconf -Force -ErrorAction SilentlyContinue
        [void](Set-WgcfEndpointIpv4 -Path $tconf -Endpoint $endpoint)
        & wg-quick.exe up $tconf *>$null 2>&1
        Start-Sleep -Seconds 3
        $started = $true
      }
      if ($started) { $everStarted = $true }
      if (-not $started) { $lastReason = 'tunnel did not start'; break }

      $ip = ''
      $startedAt = Get-Date
      $retryAttempt = ($attempt -gt 0)
      $hsDeadline = if ($retryAttempt) { 7 } else { 10 }
      $rxDeadline = if ($retryAttempt) { 9 } else { 13 }
      $stopSec    = if ($retryAttempt) { 12 } else { 16 }
      $stop = $startedAt.AddSeconds($stopSec)
      $sawHandshake = $false
      $rxChecked = $false
      while ((Get-Date) -lt $stop) {
        $trace = & curl.exe -6 -s --noproxy '*' --max-time 4 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
        $ip = (ConvertFrom-TraceIp @($trace))
        if ($ip) { break }
        $elapsed = ((Get-Date) - $startedAt).TotalSeconds
        if (-not $sawHandshake -and $elapsed -ge 3) {
          $age = Get-WgcfHandshakeAge
          if ($null -ne $age -and $age -ge 0) { $sawHandshake = $true }
          elseif ($elapsed -ge $hsDeadline) { $lastReason = 'no-handshake'; break }
        }
        if ($sawHandshake -and -not $rxChecked -and $elapsed -ge $rxDeadline) {
          $rxChecked = $true
          $rx = Get-WgcfTunnelRxBytes
          if ($null -ne $rx -and $rx -le 0) { $lastReason = 'dead-block'; break }
        }
        Start-Sleep -Milliseconds 300
      }
      if ($ip) { break }
      if (-not $lastReason) { $lastReason = 'timeout' }
      # Record the failed attempt like rotation does, so rotation.log explains a
      # manual switch-back instead of only the generic use-result reason.
      Write-WgcfAttemptSnapshot $name $lastReason $endpoint
      if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
      elseif (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
        & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
      }
      if ($attempt -lt ($maxAttempts - 1)) {
        $nextEp = Get-WgcfRetryEndpoint -PeerHost $hostPart -Attempt ($attempt + 1) -Ports $ports
        Write-Info ("  {0}: unreachable on {1} - retrying on {2} ({3}/{4})" -f $name, $endpoint, $nextEp, ($attempt + 1), ($maxAttempts - 1))
      }
    }

    if ($everStarted -and $ip) {
      Write-WgcfState $name $mode
      Set-WgcfUseOutcome $name $true '' $ip '200'
      Write-Ok ("account {0} is now active (egress {1})" -f $name, $ip)
      if ($Probe) {
        $p = Invoke-BlockProbe $Model
        switch ($p.Code) {
          '200'   { Write-Ok ("model probe: opencode/{0} is clean on {1}" -f $p.Model, $name) }
          'MODEL' { Write-Warn ("model probe: '{0}' is unavailable to the client - not a burned account" -f $p.Model) }
          default { Write-Warn ("model probe: {0} on {1} - account is rate-limited/burned right now" -f $p.Code, $name) }
        }
      }
      return $true
    }

    Write-Warn ("account {0} did not produce egress; restoring previous egress" -f $name)
    if (-not $everStarted) {
      Set-WgcfUseOutcome $name $false 'tunnel did not start' '' 'ACT'
    } else {
      $why = if ($lastReason) { $lastReason } else { 'no handshake/traffic' }
      Set-WgcfUseOutcome $name $false ("no egress ($why)") '' 'NET'
    }
    # If this failed pick supplied the second NET/ACT strike, reap it now so a
    # dead account does not linger in the pool (or the picker list) until the
    # next scheduler tick. state.json still names the previous account here, so
    # that account is protected and is not the one removed.
    [void](Invoke-WgcfPoolReap -Model $Model)
    if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
    elseif (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
      & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
    }

    # "Service Running" is not proof of a live peer; the adapter can be up before
    # the handshake settles. Verify real egress before claiming a restore, and
    # never restore the account that just failed.
    $restored = $false
    $sameAsTarget = ($prev.active -and $prev.active -eq $name)
    if ($prevProfile -and -not $sameAsTarget -and (Test-Path -LiteralPath $prevProfile)) {
      $startedPrev = $false
      if ($mode -eq 'wireguard') {
        $startedPrev = Start-WgcfWireGuardTunnel $prevProfile
      } else {
        $tconf = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
        Copy-Item $prevProfile $tconf -Force -ErrorAction SilentlyContinue
        & wg-quick.exe up $tconf *>$null 2>&1
        Start-Sleep -Seconds 3
        $startedPrev = $true
      }
      if ($startedPrev) {
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
          $trace = & curl.exe -6 -s --noproxy '*' --max-time 4 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
          $eip = ConvertFrom-TraceIp @($trace)
          if ($eip) { $restored = $true; break }
          Start-Sleep -Milliseconds 400
        }
        if ($restored) { Write-Ok ("restored previous account {0} (egress {1})" -f $prev.active, $eip) }
      }
    }

    if (-not $restored) {
      # Last resort: never leave the host without egress. Drop the account tunnel
      # and fall back to warp-cli even if it had been disconnected before.
      Write-Warn 'could not restore an account tunnel; falling back to warp-cli for egress'
      if ($mode -eq 'wireguard') { Stop-WgcfWireGuardTunnel }
      elseif (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
        & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
      }
      if (Test-Path $warp) { & $warp --accept-tos connect *>$null 2>&1 }
    }
    return $false
  } finally { Exit-WgcfTunnelLock }
}

# Cancel or crash can kill rotation before it tears its tunnel down. Restore a
# sane egress: remove the account tunnel, then reconnect warp-cli if it is off.
function Wgcf-Cleanup {
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000)) {
    Write-Warn 'another wgcf rotation or tunnel transition is in progress; cleanup skipped'
    return $false
  }
  try {
  $state = Read-WgcfState
  $mode = $state.method
  if ($mode -eq 'wireguard') {
    Write-Info 'removing active wgcf WireGuard tunnel...'
    Stop-WgcfWireGuardTunnel
    Write-WgcfState '' 'wireguard'
  } elseif ($mode -eq 'wg-quick') {
    if (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
      & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
    }
    Write-WgcfState '' 'wg-quick'
  } else {
    # Even without state, an installed tunnel service may be left behind.
    Stop-WgcfWireGuardTunnel
  }
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (Test-Path $warp) {
    $st = (& $warp --accept-tos status 2>&1 | Out-String)
    if ($st -notmatch 'Status update:\s*Connected') {
      Write-Info 'restoring warp-cli egress...'
      & $warp --accept-tos connect *>$null 2>&1
    }
  }
  Write-Ok 'rotation cleanup complete'
  return $true
  } finally { Exit-WgcfTunnelLock }
}

# wgcf-accounts holds WARP private keys. If the toolkit lives under OneDrive,
# those keys are being synced to the cloud. Relocate the data to local appdata
# and leave a junction behind, so every existing path keeps working while
# OneDrive sees only a reparse point.
function Move-SecretsOffOneDrive {
  param([string]$Source = '', [string]$Target = '')
  if (-not $Source) { $Source = $wgcfDir }
  if (-not (Test-Path $Source)) { Write-Err "no secrets folder at $Source"; return $false }
  $item = Get-Item -LiteralPath $Source -Force
  if ($item.LinkType) {
    Write-Info ("already redirected ({0}) -> {1}" -f $item.LinkType, $item.Target)
    return $true
  }
  if (($Source -eq $wgcfDir) -and ($Source -notmatch '\\OneDrive\\')) {
    Write-Info "secrets are not under OneDrive ($Source); nothing to move"
    return $true
  }
  if (-not $Target) { $Target = Join-Path $env:LOCALAPPDATA 'oc-unlimited\wgcf-accounts' }
  if ($Target -match '\\OneDrive\\') { Write-Err 'target must not be under OneDrive'; return $false }
  $st = Read-WgcfState
  if ($st.active -and (Test-WgcfTunnelActive $st.method)) {
    Write-Err 'a wgcf tunnel is active; run wgcf-cleanup first'
    return $false
  }
  if (Test-Path $Target) {
    if (@(Get-ChildItem $Target -Force -ErrorAction SilentlyContinue).Count -gt 0) {
      Write-Err "target already exists and is not empty: $Target"; return $false
    }
  } else {
    New-Item -ItemType Directory -Force -Path $Target | Out-Null
  }

  $before = @(Get-ChildItem $Source -Recurse -File -ErrorAction SilentlyContinue)
  try {
    Copy-Item -Path (Join-Path $Source '*') -Destination $Target -Recurse -Force -ErrorAction Stop
  } catch {
    Write-Err "copy failed: $($_.Exception.Message)"; return $false
  }
  $after = @(Get-ChildItem $Target -Recurse -File -ErrorAction SilentlyContinue)
  if ($after.Count -ne $before.Count) {
    Write-Err ("copy verification failed ({0} -> {1} files); source left untouched" -f $before.Count, $after.Count)
    Remove-Item $Target -Recurse -Force -ErrorAction SilentlyContinue
    return $false
  }

  # Swap atomically: rename the original aside, junction the name, then drop the
  # backup. If mklink fails the rename is reversed, so no key is ever lost.
  $backup = "$Source.oneDrive-backup-" + (Get-Date -Format 'yyyyMMddHHmmss')
  try {
    Rename-Item -LiteralPath $Source -NewName (Split-Path $backup -Leaf) -ErrorAction Stop
  } catch {
    Write-Err "could not move the original aside: $($_.Exception.Message)"; return $false
  }
  try {
    # New-Item avoids cmd.exe quoting entirely (the old string-concatenated
    # mklink line could be broken by a quote in the target path).
    New-Item -ItemType Junction -Path $Source -Target $Target -ErrorAction Stop | Out-Null
  } catch {
    Rename-Item -LiteralPath $backup -NewName (Split-Path $Source -Leaf) -ErrorAction SilentlyContinue
    Write-Err ("junction creation failed: " + $_.Exception.Message)
    return $false
  }
  $count = @(Get-ChildItem $Source -Recurse -File -ErrorAction SilentlyContinue).Count
  if ($count -ne $before.Count) {
    Write-Err ("junction points somewhere unexpected ({0} files vs {1})" -f $count, $before.Count)
    Write-Warn "backup kept at $backup"
    return $false
  }
  Write-Ok ("secrets moved off OneDrive -> {0}" -f $Target)
  try { Remove-Item $backup -Recurse -Force -ErrorAction Stop }
  catch { Write-Warn "backup still contains keys at $backup - verify then delete it" }
  return $true
}

# ---- download wgcf ----------------------------------------------------------
function Wgcf-Download {
  $url = 'https://github.com/ViRb3/wgcf/releases/download/v2.3.1/wgcf_2.3.1_windows_amd64.exe'
  if (-not (Test-Path $wgcfDir)) { New-Item -ItemType Directory -Path $wgcfDir -Force | Out-Null }
  Write-Info "downloading wgcf.exe from $url"
  try {
    $web = New-Object System.Net.WebClient
    $web.DownloadFile($url, $wgcfExe)
    Write-Ok "wgcf.exe saved to $wgcfExe"
    return $true
  } catch {
    Write-Err "download failed: $($_.Exception.Message)"
    return $false
  }
}

# ---- residential proxy fallbacks (#19) --------------------------------------
$proxiesFile = Join-Path $root 'proxies.txt'

function Test-Proxies {
  param([string[]]$Proxies)
  $working = @()
  foreach ($p in $Proxies) {
    if (-not $p) { continue }
    $trace = & curl.exe -s --max-time 10 -x $p https://www.cloudflare.com/cdn-cgi/trace 2>$null
    $ip = @($trace | Where-Object { $_ -match '^ip=' } | ForEach-Object { $_ -replace '^ip=', '' })[0]
    if ($ip) {
      $working += $p
      Write-Ok "  proxy OK: $p -> $ip"
    } else {
      Write-Warn "  proxy dead: $p"
    }
  }
  return $working
}

function Get-ProxyFallback {
  if (-not (Test-Path $proxiesFile)) { return $null }
  $proxies = Get-Content $proxiesFile | Where-Object { $_ -and $_ -notmatch '^#' }
  if (-not $proxies) { return $null }
  $working = Test-Proxies $proxies
  if ($working.Count -gt 0) { return $working[0] }
  return $null
}

# ---- auto-scale WARP pool (#20) --------------------------------------------
$burnLog = Join-Path $root 'burn.log'

function Record-Burn {
  param([string]$Model)
  $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  "$ts`t$Model" | Add-Content $burnLog -Encoding UTF8
}

# How many accounts to register this grow pass. Below the target we top up only
# to the target; at or above it we register nothing (0) - the pool only recycles
# and refills dead slots there, it does not grow past the target.
function Get-WgcfGrowBatch {
  param([int]$Existing = 0)
  if ($script:PoolTarget -gt 0) {
    if ($Existing -ge $script:PoolTarget) { return 0 }
    return [Math]::Max(0, [Math]::Min([int]$script:GrowBatch, [int]$script:PoolTarget - $Existing))
  }
  return [int]$script:GrowBatch
}

# How many accounts a manual `wgcf-register N` may add. Like the grow batch it
# tops up only to the target, so a manual run after a reap refills the freed
# slots instead of pushing the pool past 20. PoolTarget 0 means unlimited.
function Get-WgcfRegisterRoom {
  param([int]$Existing = 0, [int]$Requested = 0)
  if ($Requested -lt 0) { $Requested = 0 }
  if ($script:PoolTarget -gt 0) {
    return [Math]::Max(0, [Math]::Min($Requested, [int]$script:PoolTarget - $Existing))
  }
  return $Requested
}

function Auto-ScaleWarpPool {
  param([string]$Model = 'deepseek-v4.1-flash-free', [switch]$Force)
  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Info 'auto-scale: WireGuard is not installed - wgcf accounts cannot be used (run: oc2api.ps1 wgcf-setup)'
    return
  }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $cutoff = $now - 600

  # Reap first: any account already proven dead (burned/quarantined/twice-
  # unreachable) is deleted now, whether or not the pool needs to grow. This is
  # the scheduler's delete half of the create/delete loop; the rest of this
  # function is the create half.
  [void](Invoke-WgcfPoolReap -Model $Model)

  # model 429s seen by the CLI (informational only)
  $burnCount = 0
  if (Test-Path $burnLog) {
    Get-Content $burnLog | Where-Object {
      $parts = $_ -split "`t"
      if ($parts.Count -ge 2 -and $parts[1] -eq $Model) { [int]$parts[0] -gt $cutoff }
    } | ForEach-Object { $burnCount++ }
  }
  # per-account burns are the only real signal that the wgcf /64 pool is thin;
  # the gateway's own cooling exits are a different subsystem and cannot be
  # fixed by registering more wgcf accounts.
  $acctBurns = 0
  if (Test-Path $accountBurnLog) {
    Get-Content $accountBurnLog -ErrorAction SilentlyContinue | Where-Object {
      $parts = $_ -split "`t"
      $v = [int64]0
      $parts.Count -ge 3 -and $parts[2] -eq $Model -and [int64]::TryParse($parts[0], [ref]$v) -and $v -gt $cutoff
    } | ForEach-Object { $acctBurns++ }
  }

  # live pool pressure straight from the gateway
  $status = 'unknown'; $active = 0; $cooling = 0; $size = 0
  $h = Get-Health
  if ($h) {
    try {
      $j = $h | ConvertFrom-Json
      $w = $j.warp
      if ($w) {
        if ($w.status)  { $status  = [string]$w.status }
        if ($w.active)  { $active  = [int]$w.active }
        if ($w.cooling) { $cooling = [int]$w.cooling }
        if ($w.size)    { $size    = [int]$w.size }
      } else {
        # warp.enabled=false: egress runs through the wgcf tunnel / direct
        # route, so there is no internal WARP pool to report.
        $status = 'off'
      }
    } catch {}
  }
  # Growth is a last resort, gated on the ascending-scan cursor: while any
  # account in the pass remainder [next..maxIdx] is still testable (has a
  # profile, not burned within the cooldown, not quarantined), rotation still
  # has candidates and must not grow. Growth happens only after the pass swept
  # past the last index with none left - a full sweep of unreachable/blocked
  # peers is the one case where fresh registrations can recover egress. This is
  # what makes "scan 1 -> 177, then autoscale" one bounded event per pass instead
  # of endless registration churn (Cloudflare 429) while good accounts remain.
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })
  $maxIdx = 0
  $minIdx = 0
  foreach ($d in $profiles) {
    $idx = Get-AccountIndex $d.Name
    if ($idx -lt 1) { continue }
    if ($idx -gt $maxIdx) { $maxIdx = $idx }
    if ($minIdx -eq 0 -or $idx -lt $minIdx) { $minIdx = $idx }
  }
  $scan = Read-WgcfScan
  # An exhausted pass records next = maxIdx + 1, which keeps ready at 0 so the
  # growth branch runs; a fresh/unset cursor means the whole pool is untried.
  $scanNext = if ($null -eq $scan.next -or $scan.dir -ne 'asc') { [Math]::Max($minIdx, 1) } else { [int]$scan.next }
  $ready = 0
  if ($scanNext -gt 0 -and $scanNext -le $maxIdx) {
    $burnMap = Get-AccountBurnMap $Model
    $attemptMap = Get-AccountAttemptMap
    foreach ($d in $profiles) {
      $idx = Get-AccountIndex $d.Name
      if ($idx -lt $scanNext -or $idx -gt $maxIdx) { continue }
      $q = $attemptMap.ContainsKey($d.Name) -and ([int]$attemptMap[$d.Name].Err -ge 3) -and (($now - [int64]$attemptMap[$d.Name].Last) -lt $script:QuarantineSec)
      if ($q) { continue }
      $b = if ($burnMap.ContainsKey($d.Name)) { [int64]$burnMap[$d.Name] } else { [int64]0 }
      if ($b -gt 0 -and (($now - $b) -lt $script:BurnCooldownSec)) { continue }
      $ready++
    }
  }
  if ($ready -eq 0) {
    Write-Warn ("auto-scale: ascending scan exhausted ({0} profile(s), cursor {1}) - growing wgcf account pool" -f $profiles.Count, $(if ($null -eq $scan.next) { 'new' } else { [string]$scan.next }))
    $existing = 0
    if (Test-Path $wgcfDir) {
      $existing = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-account.toml') }).Count
    }
    $grow = Get-WgcfGrowBatch -Existing $existing
    if ($grow -le 0) {
      # The reap above already removed provably-dead accounts, so reaching the
      # target here means every remaining account looks clean. Never evict a
      # healthy account just to register another: leave the pool alone and try
      # again on the next tick, after rotation/scheduler evidence marks a slot
      # dead (that tick reaps it, then refills back to the target).
      Write-Warn ("auto-scale: pool at target ({0}/{1}) with no dead account to recycle - not growing" -f $existing, $script:PoolTarget)
      return
    }
    # In an elevated WireGuard panel, grow through donor /64s so growth is not
    # blocked by the single host IP's registration throttle.
    if (Test-Elevated) { [void](Wgcf-RegisterRotated -Add $grow) }
    else { [void](Wgcf-Register -Add $grow) }
    $after = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-account.toml') }).Count
    if ($after -gt $existing) {
      $capText = if ($script:PoolTarget -gt 0) { [string]$script:PoolTarget } else { 'unlimited' }
      Write-Ok ("auto-scale: pool {0} -> {1} (target {2})" -f $existing, $after, $capText)
    } else {
      Write-Warn 'auto-scale: no new accounts were registered (wgcf register failed or rate limited)'
    }
    if (Test-Path $burnLog) {
      Get-Content $burnLog | Where-Object {
        $parts = $_ -split "`t"
        if ($parts.Count -ge 2) { [int]$parts[0] -gt $cutoff }
      } | Set-Content $burnLog -Encoding UTF8
    }
  } else {
    Write-Info ("auto-scale: {0} untried account(s) remain in this ascending pass (cursor {1}, acctBurns={2}, modelBurns={3}, gateway status={4}) - not growing" -f $ready, $(if ($null -eq $scan.next) { 'new' } else { [string]$scan.next }), $acctBurns, $burnCount, $status)
  }
}

# ---- WARP exit diversity diagnostics ---------------------------------------
function Show-WarpDiag {
  $h = Get-Health
  if (-not $h) { Write-Err '/healthz unreachable'; return }
  $j = $null
  try { $j = $h | ConvertFrom-Json } catch { Write-Err 'healthz is not JSON'; return }
  $w = $j.warp
  if (-not $w) { Write-Warn 'no warp block in healthz'; return }
  Write-Host ("WARP status={0} stack={1} size={2} active={3} standby={4} cooling={5} preload={6}" -f `
    $w.status, $w.stack, $w.size, $w.active, $w.standby, $w.cooling, $w.preload) -ForegroundColor DarkGray

  $src = ''
  try {
    $cj = Get-Content $config -Raw | ConvertFrom-Json
    if ($cj.warp.PSObject.Properties.Name -contains 'source_ipv6') { $src = [string]$cj.warp.source_ipv6 }
  } catch {}
  if ($src) {
    Write-Ok "source_ipv6: $src"
  } else {
    Write-Info 'source_ipv6: (unset) - gateway uses the tunnel address; set a routed /64 only if you have one'
  }

  $prefixes = @()
  if (Test-Path $wgcfDir) {
    foreach ($d in Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue) {
      $prof = Join-Path $d.FullName 'wgcf-profile.conf'
      if (-not (Test-Path $prof)) { continue }
      $line = (Get-Content $prof | Select-String '^Address\s*=' | Select-Object -First 1)
      if (-not $line) { continue }
      $m = [regex]::Match($line.Line, '([0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){3,7})/\d+')
      if ($m.Success) {
        $parts = $m.Groups[1].Value -split ':'
        if ($parts.Count -ge 4) { $prefixes += (($parts[0..3] -join ':') + '::/64') }
      }
    }
  }
  $uniq = @($prefixes | Select-Object -Unique)
  Write-Host ("wgcf accounts with a profile: {0}   distinct /64 prefixes: {1}" -f @($prefixes).Count, $uniq.Count) -ForegroundColor DarkGray
  foreach ($p in $uniq) { Write-Host "  $p" -ForegroundColor DarkGray }
  if ($uniq.Count -lt 2) {
    Write-Warn 'low exit diversity - run: wgcf-register 10'
  } else {
    Write-Ok 'exit diversity looks healthy'
  }
}

# ---- doctor -------------------------------------------------------------
# Read-only consistency / health check. Never starts, stops, or rotates
# anything. Exit 0 when no check FAILs; WARN and INFO do not fail.
function ConvertFrom-Jsonc([string]$Text) {
  $sb = New-Object System.Text.StringBuilder
  $inStr = $false; $esc = $false; $i = 0
  while ($i -lt $Text.Length) {
    $ch = $Text[$i]
    if ($inStr) {
      [void]$sb.Append($ch)
      if ($esc) { $esc = $false }
      elseif ($ch -eq '\') { $esc = $true }
      elseif ($ch -eq '"') { $inStr = $false }
      $i++
    } else {
      if ($ch -eq '"') { $inStr = $true; [void]$sb.Append($ch); $i++ }
      elseif ($ch -eq '/' -and $i + 1 -lt $Text.Length -and $Text[$i+1] -eq '/') {
        while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
      }
      elseif ($ch -eq '/' -and $i + 1 -lt $Text.Length -and $Text[$i+1] -eq '*') {
        $i += 2
        while ($i + 1 -lt $Text.Length -and -not ($Text[$i] -eq '*' -and $Text[$i+1] -eq '/')) { $i++ }
        $i += 2
      } else { [void]$sb.Append($ch); $i++ }
    }
  }
  $clean = [regex]::Replace($sb.ToString(), ',\s*([}\]])', '$1')
  return ($clean | ConvertFrom-Json)
}

function Test-FileEncoding([string]$Path, [bool]$Bom, [string]$Eol) {
  if (-not (Test-Path $Path)) { return 'missing' }
  $bytes = [IO.File]::ReadAllBytes($Path)
  $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
  $text = [Text.Encoding]::UTF8.GetString($bytes)
  $lf   = ([regex]::Matches($text, "`n")).Count
  $crlf = ([regex]::Matches($text, "`r`n")).Count
  $cr   = ([regex]::Matches($text, "`r")).Count
  $eolOk = $true
  if ($Eol -eq 'LF') { $eolOk = ($cr -eq 0) }
  elseif ($Eol -eq 'CRLF') { $eolOk = ($lf -gt 0 -and $cr -eq $lf -and $crlf -eq $lf) }
  $bomOk = ($hasBom -eq $Bom)
  if ($bomOk -and $eolOk) { return 'ok' }
  $why = @()
  if (-not $bomOk) { $why += ('BOM=' + $hasBom + ' want ' + $Bom) }
  if (-not $eolOk) { $why += ('EOL is not ' + $Eol) }
  return ($why -join ', ')
}

function Show-Doctor {
  param([switch]$Json, [switch]$Fix)
  $doc = @{ Fail = 0; Warn = 0; Fix = 0 }
  $results = New-Object System.Collections.ArrayList
  function DocAdd([string]$Id, [string]$Status, [string]$Msg) {
    [void]$results.Add([pscustomobject]@{ id = $Id; status = $Status; message = $Msg })
    if (-not $Json) {
      $color = switch ($Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } 'FIX' { 'Cyan' } default { 'DarkGray' } }
      Write-Host ("[{0}] {1}" -f $Status, $Msg) -ForegroundColor $color
    }
  }
  function DocPass($m) { DocAdd '' 'PASS' $m }
  function DocWarn($m, $id = '') { DocAdd $id 'WARN' $m; $doc.Warn++ }
  function DocFail($m, $id = '') { DocAdd $id 'FAIL' $m; $doc.Fail++ }
  function DocInfo($m) { DocAdd '' 'INFO' $m }
  function DocInt($v)  { try { return [int]$v } catch { return 0 } }

  if (-not $Json) {
    Write-Host ''
    Write-Host 'oc2api doctor - read-only consistency check' -ForegroundColor Cyan
    Write-Host ('root: ' + $root) -ForegroundColor DarkGray
    Write-Host ''
  }

  # --- process
  $gp = Get-GatewayPid
  $procs = @(Get-Process opencode2api -ErrorAction SilentlyContinue)
  if ($gp) { DocPass "gateway process running (PID $gp)" } else { DocFail 'gateway process not running' }
  if ($procs.Count -gt 1) { DocWarn ("multiple opencode2api processes ({0}) - stop then start" -f $procs.Count) }
  if (Test-Path $pidFile) {
    if (-not $gp) { DocWarn -m ('stale oc2api.pid (' + (Get-Content $pidFile -Raw).Trim() + ') - no matching gateway process') -id 'pid-stale' }
  } elseif ($gp) { DocWarn -m 'gateway running without oc2api.pid' -id 'pid-missing' }

  # --- health
  $healthRaw = Get-Health
  $j = $null
  if (-not $healthRaw) { DocFail '/healthz unreachable' }
  else {
    try { $j = $healthRaw | ConvertFrom-Json }
    catch { DocFail '/healthz did not return JSON' }
  }
  if ($j) {
    if ($j.ready -eq $true) { DocPass 'healthz ready=true' } else { DocFail ('healthz ready=' + $j.ready) }
    if ($j.version) { DocInfo ('gateway version ' + $j.version) }
    $w = $j.warp
    if ($w) {
      $wa = DocInt $w.active; $ws = DocInt $w.size; $wc = DocInt $w.cooling
      if ($wa -gt 0) { DocPass ("WARP active={0}/{1} standby={2} cooling={3}" -f $wa, $ws, (DocInt $w.standby), $wc) }
      else { DocWarn 'WARP has no active exits' }
      if ($wc -gt $ws) { DocWarn ("WARP cooling exceeds size ({0}>{1}) - pool strained" -f $wc, $ws) }
    } elseif (Get-GatewayWarpEnabled) {
      DocFail 'config warp.enabled=true but healthz has no warp block'
    } elseif ((Get-WgcfTunnelServiceStatus) -eq 'Running') {
      DocPass 'gateway WARP off; free lanes egress via the wgcf tunnel'
    } else {
      DocInfo 'gateway WARP off; free lanes use the system direct route'
    }
    $mm = $j.models
    if ($mm) {
      $mx = DocInt $mm.exposed; $mt = DocInt $mm.total
      if ($mx -gt 0) { DocPass ("models exposed={0}/{1}" -f $mx, $mt) } else { DocWarn 'gateway exposes no models' }
      $sv = $mm.stale
      if ($null -ne $sv) {
        $sc = 0
        if ($sv -is [System.Collections.IEnumerable] -and -not ($sv -is [string])) { $sc = @($sv).Count }
        else { $sc = DocInt $sv }
        if ($sc -gt 0) { DocWarn ("models stale={0} (refresh pending?)" -f $sc) }
      }
    }
  }

  # --- opencode.jsonc (config + key + model list)
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  $ocCfg = $null
  if (Test-Path $ocJsonc) {
    try { $ocCfg = ConvertFrom-Jsonc (Get-Content $ocJsonc -Raw | Out-String); DocPass 'opencode.jsonc parsed' }
    catch { DocWarn ('opencode.jsonc parse failed: ' + $_.Exception.Message) }
  } else { DocWarn 'opencode.jsonc not found' }

  $ocProv = $null
  if ($ocCfg -and $ocCfg.provider -and ($ocCfg.provider.PSObject.Properties.Name -contains 'opencode-unlimited')) {
    $ocProv = $ocCfg.provider.'opencode-unlimited'
  }
  $ocKey = $null
  if ($ocProv -and $ocProv.options) { $ocKey = [string]$ocProv.options.apiKey }
  if ($ocKey) {
    if ($ocKey -eq $apiKey) { DocPass 'API key matches config.json server_keys[0]' }
    else { DocFail -m 'API key mismatch: opencode.jsonc != config.json server_keys[0]' -id 'key' }
  } else { DocWarn 'opencode.jsonc has no provider.opencode-unlimited.options.apiKey' }
  if ($ocProv -and $ocProv.options -and $ocProv.options.baseURL -and ([string]$ocProv.options.baseURL -ne "$apiUrl/v1")) {
    DocWarn ('baseURL ' + $ocProv.options.baseURL + ' != ' + $apiUrl + '/v1')
  }

  # --- live model list
  $live = @(Get-LiveModels | Where-Object { $_ } | Select-Object -Unique)
  if ($live.Count -gt 0) { DocPass ("GET /v1/models returned {0} models" -f $live.Count) }
  else { DocFail 'GET /v1/models returned no models (gateway down or key rejected)' }

  if ($live.Count -gt 0) {
    if (-not (Test-Path $modelsFile)) { DocFail -m "models.txt missing at $modelsFile" -id 'models-file-missing' }
    else {
      $fileModels = @(Get-Content $modelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
      $missing = @($live | Where-Object { $fileModels -notcontains $_ })
      $extra   = @($fileModels | Where-Object { $live -notcontains $_ })
      if ($missing.Count -or $extra.Count) {
        DocWarn -m ("models.txt drift: missing {0}, stale {1} (run models-sync)" -f $missing.Count, $extra.Count) -id 'models-drift'
        if ($missing.Count) { DocInfo ('  missing: ' + ($missing -join ', ')) }
        if ($extra.Count)   { DocInfo ('  stale: '   + ($extra -join ', ')) }
      } else { DocPass ("models.txt matches live ({0})" -f $live.Count) }
      $dupes = @($fileModels | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
      if ($dupes.Count) { DocWarn -m ('models.txt duplicates: ' + ($dupes -join ', ')) -id 'models-dupes' }
    }
  }

  if ($ocProv -and $ocProv.models -and $live.Count -gt 0) {
    $ocModels = @($ocProv.models.PSObject.Properties.Name)
    $missing = @($live | Where-Object { $ocModels -notcontains $_ })
    $extra   = @($ocModels | Where-Object { $live -notcontains $_ })
    if ($missing.Count -or $extra.Count) {
      DocWarn ("opencode.jsonc models drift: missing {0}, stale {1}" -f $missing.Count, $extra.Count)
      if ($missing.Count) { DocInfo ('  missing: ' + ($missing -join ', ')) }
      if ($extra.Count)   { DocInfo ('  stale: '   + ($extra -join ', ')) }
    } else { DocPass ("opencode.jsonc models match live ({0})" -f $live.Count) }
    if ($ocModels -notcontains 'deepseek-v4.1-flash-free') { DocWarn 'opencode.jsonc is missing the deepseek fallback model' }
  }
  if ($ocCfg -and $ocCfg.model) {
    $dm = ([string]$ocCfg.model) -replace '^opencode-unlimited/', ''
    if ($live.Count -gt 0 -and $live -notcontains $dm) { DocWarn ("default model '$dm' is not exposed") }
    else { DocPass ("default model: $dm") }
  }

  # --- config.json schema (warn on keys the gateway does not know)
  $knownTop = @('listen','server_keys','zen_keys','go_keys','anonymous','warp','proxies','proxyfile','upstream','retry','models','performance','logging','webui','prefer','reasoning','rotation')
  $knownSections = @{
    warp        = @('enabled','pool_size','stack','source_ipv6')
    retry       = @('max_attempts','timeout_seconds')
    models      = @('refresh_seconds','protocols','free_only','active_probes')
    performance = @('max_idle_conns','max_idle_conns_per_host','max_conns_per_host','idle_conn_timeout_seconds','connect_timeout_seconds','failure_cooldown_seconds','attempt_timeout_seconds','first_event_timeout_seconds','max_anonymous_exits','free_tier_block_seconds')
    logging     = @('level','ring_size','dump_request_bodies')
    webui       = @('enabled','listen','username','password','password_hash','session_ttl_minutes')
    upstream    = @('zen','go','anonymous')
    reasoning   = @('effort','effort_by_model')
    rotation    = @('sota','sweet','first_output_seconds')
  }
  if (Test-Path $config) {
    try {
      $rawCfg = Get-Content $config -Raw | ConvertFrom-Json
      $top = @($rawCfg.PSObject.Properties.Name)
      $unknownTop = @($top | Where-Object { $knownTop -notcontains $_ })
      if ($unknownTop.Count) { DocWarn ('config.json unknown top-level key(s): ' + ($unknownTop -join ', ')) }
      else { DocPass 'config.json top-level keys known' }
      $bad = @()
      foreach ($sec in $knownSections.Keys) {
        if ($top -notcontains $sec) { continue }
        $val = $rawCfg.$sec
        if (-not $val -or $val -isnot [pscustomobject]) { continue }
        $unknown = @($val.PSObject.Properties.Name | Where-Object { $knownSections[$sec] -notcontains $_ })
        if ($unknown.Count) { $bad += ($sec + ': ' + ($unknown -join ', ')) }
      }
      if ($bad.Count) { DocWarn ('config.json unknown section key(s): ' + ($bad -join '; ')) }
      else { DocPass 'config.json section keys known' }
    } catch { DocWarn ('config.json parse failed: ' + $_.Exception.Message) }
  } else { DocFail 'config.json missing' }

  # --- wgcf pool
  $mode = Get-WgcfActivationMode
  switch ($mode) {
    'wireguard' { DocPass 'wgcf activation: wireguard (per-account /64)' }
    'wg-quick'  { DocPass 'wgcf activation: wg-quick (per-account /64)' }
    'warp-cli'  { DocWarn 'wgcf activation: warp-cli - wgcf profiles unused (run wgcf-setup)' }
    default     { DocWarn 'wgcf activation: none (install WireGuard or Cloudflare WARP)' }
  }
  if ((Get-GatewayWarpEnabled) -and (Get-WgcfTunnelServiceStatus) -eq 'Running') {
    DocFail 'warp.enabled=true and WireGuardTunnel$wgcf-active are both active (they cannot coexist)'
  }
  $acctCount = 0
  if (Test-Path $wgcfDir) {
    $acctCount = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') }).Count
  }
  if ($acctCount -eq 0) { DocWarn 'no wgcf accounts with a profile' } else { DocPass ("wgcf accounts: {0}" -f $acctCount) }
  $st = Read-WgcfState
  if ($st.active) {
    if (Test-WgcfTunnelActive $st.method) { DocPass ("wgcf active account: {0} ({1})" -f $st.active, $st.method) }
    else { DocWarn ("wgcf state names {0} but the tunnel is not active (stale state)" -f $st.active) }
    if ($st.updated -gt 0) {
      $ageMin = [math]::Round(([DateTimeOffset]::Now.ToUnixTimeSeconds() - $st.updated) / 60, 1)
      DocInfo ("wgcf state updated {0} min ago" -f $ageMin)
    }
  } else { DocInfo 'no active wgcf account recorded' }

  # --- autostart
  try {
    $t = Get-ScheduledTask -TaskName 'OpenCode Unlimited' -ErrorAction Stop
    $act = @($t.Actions)[0]
    $execName = [IO.Path]::GetFileName([string]$act.Execute)
    $taskArgs = [string]$act.Arguments
    $issues = @()
    if ($t.Principal.RunLevel -ne 'Highest') { $issues += ('RunLevel=' + $t.Principal.RunLevel) }
    if ($execName -ne 'powershell.exe') { $issues += ('exec=' + $execName) }
    if ($taskArgs -notmatch 'oc-unlimited-gui\.ps1') { $issues += 'wrong script' }
    # Same check Test-BootTask makes: a logon trigger with no delay fires
    # before DHCPv6/WARP is usable.
    $delay = ''
    try { $delay = [string]$t.Triggers[0].Delay } catch {}
    if (-not $delay -or $delay -eq 'PT0S') { $issues += 'logon delay missing' }
    if ($issues.Count -eq 0) { DocPass 'autostart task configured (Highest, delayed logon, panel script)' }
    else { DocWarn ('autostart task misconfigured: ' + ($issues -join '; ') + ' (Repair Autostart)') }
  } catch { DocWarn 'autostart task missing (Repair Autostart from the elevated panel)' }

  # --- encodings
  $encChecks = @(
    @{ Path = (Join-Path $root 'oc2api.ps1');           Bom = $true;  Eol = 'LF' },
    @{ Path = (Join-Path $root 'oc-unlimited-gui.ps1'); Bom = $false; Eol = 'LF' },
    @{ Path = (Join-Path $root 'config.json');          Bom = $true;  Eol = 'CRLF' },
    @{ Path = (Join-Path $root 'models.txt');           Bom = $false; Eol = 'LF' }
  )
  foreach ($e in $encChecks) {
    $leaf = Split-Path $e.Path -Leaf
    $r = Test-FileEncoding $e.Path $e.Bom $e.Eol
    if ($r -eq 'ok') { DocPass ('encoding ok: ' + $leaf) }
    elseif ($r -eq 'missing') { DocFail ('encoding: missing ' + $leaf) }
    else { DocWarn ('encoding drift: ' + $leaf + ' - ' + $r) }
  }

  # --- session DB (read-only, never writes)
  $db = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
  if (-not (Test-Path $db)) { DocWarn 'session DB not found (no opencode sessions yet)' }
  else {
    $py = Get-Command python -ErrorAction SilentlyContinue
    if ($py) {
      $pyCode = @(
        'import sqlite3,sys,os',
        'p=os.path.abspath(sys.argv[1])',
        "c=sqlite3.connect('file:'+p.replace(os.sep,'/')+'?mode=ro',uri=True)",
        "print(c.execute('select count(*) from session_v2').fetchone()[0])",
        'c.close()'
      ) -join "`n"
      $out = (& $py.Source -c $pyCode $db 2>&1 | Out-String).Trim()
      if ($LASTEXITCODE -eq 0 -and $out -match '^\d+$') { DocPass ("session DB readable ({0} rows in session_v2)" -f $out) }
      else { DocFail ('session DB not readable: ' + $out) }
    } else { DocInfo 'python not on PATH; session DB check skipped' }
  }

  # --- proxy env (the scripts clear it before launching, but a stray proxy
  # inherited from the shell would still break a manual gateway start)
  $proxies = @()
  foreach ($n in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','PROXY','ACTIVE_PROXY','OC_TPROXY')) {
    $v = [Environment]::GetEnvironmentVariable($n)
    if ($v) { $proxies += ($n + '=' + $v) }
  }
  if ($proxies.Count) {
    $warpOnly = @($proxies | Where-Object { $_ -notmatch '=https?://127\.0\.0\.1:40000/?$' }).Count -eq 0
    if ($warpOnly) { DocInfo 'WARP proxy env present (cleared before the gateway starts)' }
    else { DocWarn ('non-WARP proxy env set (clear before starting the gateway): ' + ($proxies -join ', ')) }
  } else { DocPass 'no proxy env vars set' }

  # --- log sizes
  foreach ($f in @($logFile, "$logFile.err")) {
    if (Test-Path $f) {
      $sz = (Get-Item $f).Length
      if ($sz -gt 20971520) { DocWarn ((Split-Path $f -Leaf) + ' is ' + [math]::Round($sz / 1MB, 1) + ' MB (rotates on next start)') }
    }
  }
  $guiLog = Join-Path $root 'oc-unlimited-gui.log'
  if (Test-Path $guiLog) {
    if ((Get-Item $guiLog).Length -gt 4194304) { DocWarn 'oc-unlimited-gui.log is over 4 MB' }
  }

  # --- temp runner leftovers (swept on panel startup)
  $tmpDir = [IO.Path]::GetTempPath()
  $leftCmd = @(Get-ChildItem $tmpDir -Filter 'oc-unlimited-*.cmd' -File -ErrorAction SilentlyContinue)
  $leftDir = @(Get-ChildItem $tmpDir -Filter 'oc-deelev-*' -Directory -ErrorAction SilentlyContinue)
  if (($leftCmd.Count + $leftDir.Count) -gt 0) { DocAdd 'temp' 'INFO' ("temp runner leftovers: {0} (swept on panel startup)" -f ($leftCmd.Count + $leftDir.Count)) }

  # --- safe repairs (only with -Fix; never restart, start, or rotate)
  $fixedIds = @()
  if ($Fix) {
    $gp2 = Get-GatewayPid
    if ((Test-Path $pidFile) -and -not $gp2) {
      Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
      $fixedIds += 'pid-stale'; DocAdd 'pid-stale' 'FIX' 'removed stale oc2api.pid'
    }
    if ($gp2 -and -not (Test-Path $pidFile)) {
      $gp2 | Set-Content $pidFile -Encoding ASCII
      $fixedIds += 'pid-missing'; DocAdd 'pid-missing' 'FIX' ("wrote oc2api.pid ({0})" -f $gp2)
    }
    if ($ocJsonc -and $ocKey -and ($ocKey -ne $apiKey)) {
      try {
        $txt = [IO.File]::ReadAllText($ocJsonc)
        $m = [regex]::Match($txt, '("apiKey"\s*:\s*")[^"]*(")')
        if ($m.Success) {
          $newVal = $m.Groups[1].Value + $apiKey + $m.Groups[2].Value
          $txt2 = $txt.Remove($m.Index, $m.Length).Insert($m.Index, $newVal)
          [IO.File]::WriteAllText($ocJsonc, $txt2, (New-Object System.Text.UTF8Encoding($false)))
          $fixedIds += 'key'; DocAdd 'key' 'FIX' 'updated opencode.jsonc apiKey from config.json server_keys[0]'
        }
      } catch { DocWarn ('key sync failed: ' + $_.Exception.Message) }
    }
    if ($live.Count -gt 0) {
      $before = if (Test-Path $modelsFile) { (Get-FileHash $modelsFile -Algorithm SHA256).Hash } else { '' }
      if (Sync-Models -Quiet) {
        $after = if (Test-Path $modelsFile) { (Get-FileHash $modelsFile -Algorithm SHA256).Hash } else { '' }
        if ($after -ne $before) {
          $fixedIds += @('models-file-missing','models-drift','models-dupes')
          DocAdd 'models-drift' 'FIX' 'models.txt re-synced from live /v1/models'
        }
      }
    }
    $tmpDir2 = [IO.Path]::GetTempPath()
    $fc = @(Get-ChildItem $tmpDir2 -Filter 'oc-unlimited-*.cmd' -File -ErrorAction SilentlyContinue)
    $fd = @(Get-ChildItem $tmpDir2 -Filter 'oc-deelev-*' -Directory -ErrorAction SilentlyContinue)
    if (($fc.Count + $fd.Count) -gt 0) {
      $fc | Remove-Item -Force -ErrorAction SilentlyContinue
      $fd | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
      $fixedIds += 'temp'; DocAdd 'temp' 'FIX' ("removed {0} temp runner leftovers" -f ($fc.Count + $fd.Count))
    }
  }

  $fail = @($results | Where-Object { $_.status -eq 'FAIL' })
  $warn = @($results | Where-Object { $_.status -eq 'WARN' })
  $fixes = @($results | Where-Object { $_.status -eq 'FIX' })
  $remaining = @($fail | Where-Object { $fixedIds -notcontains $_.id })

  if ($Json) {
    return ([pscustomobject]@{
      generated = (Get-Date).ToString('o')
      root      = $root
      fail      = $remaining.Count
      warn      = $warn.Count
      fixes     = $fixes.Count
      results   = $results
    } | ConvertTo-Json -Depth 5)
  } else {
    Write-Host ''
    if ($remaining.Count -eq 0) {
      if ($warn.Count -eq 0) { Write-Ok 'doctor: all checks passed' }
      else { Write-Warn ("doctor: {0} warning(s), 0 failures" -f $warn.Count) }
    } else {
      Write-Err ("doctor: {0} failure(s), {1} warning(s)" -f $remaining.Count, $warn.Count)
    }
  }
  return ($remaining.Count -eq 0)
}

# ---- support bundle ------------------------------------------------------
$queueUrl     = 'http://127.0.0.1:8082'
$queuePidFile = Join-Path $root 'oc-queue.pid'
$queueScript  = Join-Path $root 'queue-proxy.mjs'
$scheduleName = 'OpenCode Unlimited Self-Test'

function Protect-Text([string]$Text) {
  if ($null -eq $Text) { return '' }
  $t = $Text
  $t = [regex]::Replace($t, '(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----', '<redacted-private-key>')
  $t = [regex]::Replace($t, '(?im)(PrivateKey\s*=\s*)[^\r\n]+', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)(Bearer\s+)[A-Za-z0-9._\-]{4,}', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)("(?:server_keys|zen_keys|go_keys|apiKey|api_key|password|password_hash|token|secret|private_key)"\s*:\s*)("(?:[^"\\]|\\.)*"|\[[^\]]*\]|[^,\r\n}]+)', '$1"<redacted>"')
  $t = [regex]::Replace($t, '(?i)((?:^|\s)(?:server_keys|apiKey|password|token|secret)\s*[=:]\s*)[^\s,;]+', '$1<redacted>')
  foreach ($lit in @($apiKey, 'local-test-key', 'change-this-local-key')) {
    if ($lit -and $lit.Length -ge 8) { $t = $t.Replace($lit, '<redacted>') }
  }
  return $t
}

function Get-Tail([string]$Path, [int]$Lines = 300) {
  if (-not (Test-Path $Path)) { return "(missing: $Path)" }
  try { return ((Get-Content $Path -Tail $Lines -ErrorAction Stop) -join "`n") } catch { return "(unreadable: $Path)" }
}

function Get-QueueStats {
  try {
    return (Invoke-RestMethod -Uri "$queueUrl/_queue" -TimeoutSec 3 -ErrorAction Stop)
  } catch { return $null }
}

function New-SupportBundle {
  $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
  $outDir = Join-Path $root 'support'
  if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
  $stage = Join-Path ([IO.Path]::GetTempPath()) ("oc-unlimited-support-$ts")
  New-Item -ItemType Directory -Path $stage -Force | Out-Null
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  try {
    Write-Info 'collecting diagnostics ...'
    $doctorJson = ''
    try { $doctorJson = [string](Show-Doctor -Json) } catch { $doctorJson = (@{ error = $_.Exception.Message } | ConvertTo-Json) }
    [IO.File]::WriteAllText((Join-Path $stage 'doctor.json'), (Protect-Text $doctorJson), $utf8)

    $health = $null
    try { $h = Get-Health; if ($h) { $health = $h | ConvertFrom-Json } } catch {}
    $status = [pscustomobject]@{
      generated  = (Get-Date).ToString('o')
      root       = $root
      gatewayPid = Get-GatewayPid
      queuePid   = Get-QueuePid
      health     = $health
      queue      = Get-QueueStats
    }
    [IO.File]::WriteAllText((Join-Path $stage 'status.json'), (Protect-Text ($status | ConvertTo-Json -Depth 6)), $utf8)

    $exeVer = ''
    try { $exeVer = (Get-Item $exe).VersionInfo.FileVersion } catch {}
    $nodeVer = '(none)'
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($node) { try { $nodeVer = (& $node.Source --version 2>$null | Out-String).Trim() } catch {} }
    $envText = @(
      ('generated: ' + (Get-Date).ToString('o')),
      ('root: ' + $root),
      ('os: ' + [Environment]::OSVersion.VersionString),
      ('powershell: ' + $PSVersionTable.PSVersion.ToString()),
      ('user: ' + [Environment]::UserName),
      ('gateway exe: ' + $exe),
      ('gateway version: ' + $exeVer),
      ('node: ' + $nodeVer),
      ('api key length: ' + $apiKey.Length)
    ) -join "`n"
    [IO.File]::WriteAllText((Join-Path $stage 'environment.txt'), $envText, $utf8)

    $inv = New-Object System.Collections.ArrayList
    foreach ($name in @('oc2api.ps1','oc2api.cmd','oc-unlimited-gui.ps1','oc2api-selftest.ps1','queue-proxy.mjs','config.json','models.txt','oc2api.log','oc2api.log.err','oc-unlimited-gui.log','oc-queue.log','oc-queue.err.log','opencode.jsonc')) {
      if ($name -eq 'opencode.jsonc') { continue }
      $p = Join-Path $root $name
      if (Test-Path $p) {
        $fi = Get-Item $p
        [void]$inv.Add(('{0}\t{1}\t{2}' -f $name, $fi.Length, $fi.LastWriteTime.ToString('o')))
      } else { [void]$inv.Add(('{0}\tmissing' -f $name)) }
    }
    $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
    if (Test-Path $ocJsonc) {
      $fi = Get-Item $ocJsonc
      [void]$inv.Add(('opencode.jsonc\t{0}\t{1}' -f $fi.Length, $fi.LastWriteTime.ToString('o')))
    }
    $db = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
    if (Test-Path $db) { [void]$inv.Add(('session DB\t{0}\t{1}' -f (Get-Item $db).Length, (Get-Item $db).LastWriteTime.ToString('o'))) }
    $acct = 0
    if (Test-Path $wgcfDir) { $acct = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') }).Count }
    [void]$inv.Add(('wgcf accounts with profile: {0}' -f $acct))
    [IO.File]::WriteAllText((Join-Path $stage 'files.txt'), (($inv -join "`n") + "`n"), $utf8)

    if (Test-Path $modelsFile) { [IO.File]::WriteAllText((Join-Path $stage 'models.txt'), (Get-Content $modelsFile -Raw), $utf8) }
    if (Test-Path $config) { [IO.File]::WriteAllText((Join-Path $stage 'config.redacted.json'), (Protect-Text (Get-Content $config -Raw)), $utf8) }
    if (Test-Path $ocJsonc) { [IO.File]::WriteAllText((Join-Path $stage 'opencode.redacted.jsonc'), (Protect-Text (Get-Content $ocJsonc -Raw)), $utf8) }

    $logsDir = Join-Path $stage 'logs'
    New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
    $logTargets = [ordered]@{
      'oc2api.tail.log'        = $logFile
      'oc2api-err.tail.log'    = "$logFile.err"
      'gui.tail.log'           = (Join-Path $root 'oc-unlimited-gui.log')
      'queue.tail.log'         = (Join-Path $root 'oc-queue.log')
      'queue-err.tail.log'     = (Join-Path $root 'oc-queue.err.log')
      'selftest.tail.log'      = (Join-Path $root 'oc2api-selftest.log')
    }
    foreach ($k in $logTargets.Keys) { [IO.File]::WriteAllText((Join-Path $logsDir $k), (Protect-Text (Get-Tail $logTargets[$k])), $utf8) }

    $readme = @(
      'OpenCode Unlimited support bundle',
      ('generated: ' + (Get-Date).ToString('o')),
      '',
      'Contents: doctor.json, status.json, environment.txt, files.txt, models.txt,',
      'config.redacted.json, opencode.redacted.jsonc, logs/*.tail.log',
      '',
      'Redaction: API keys, server_keys, passwords/hashes, bearer tokens, and',
      'private keys are replaced before anything is written. Review before sharing.'
    ) -join "`n"
    [IO.File]::WriteAllText((Join-Path $stage 'README.txt'), $readme, $utf8)

    $zip = Join-Path $outDir ("oc-unlimited-support-$ts.zip")
    if (Test-Path $zip) { Remove-Item $zip -Force }
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal -Force
    Write-Ok ("support bundle: $zip ({0:N0} KB)" -f ((Get-Item $zip).Length / 1KB))
    return $zip
  } catch {
    Write-Err ('support bundle failed: ' + $_.Exception.Message)
    return $null
  } finally {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# ---- scheduled self-test ------------------------------------------------
function Show-DoctorSchedule {
  $t = Get-ScheduledTask -TaskName $scheduleName -ErrorAction SilentlyContinue
  if (-not $t) { Write-Warn 'scheduled self-test not installed'; Write-Info 'run: oc2api.ps1 doctor-schedule install'; return $false }
  $info = Get-ScheduledTaskInfo -TaskName $scheduleName -ErrorAction SilentlyContinue
  Write-Ok ("scheduled self-test: {0}" -f $t.State)
  $act = @($t.Actions)[0]
  if ($act) { Write-Host ("  action: {0} {1}" -f $act.Execute, $act.Arguments) -ForegroundColor DarkGray }
  if ($info) {
    Write-Host ("  last run: {0}  result: 0x{1:X}  next run: {2}" -f $info.LastRunTime, $info.LastTaskResult, $info.NextRunTime) -ForegroundColor DarkGray
  }
  return $true
}

function Install-DoctorSchedule {
  $wrapper = Join-Path $root 'oc2api-selftest.ps1'
  if (-not (Test-Path $wrapper)) { Write-Err "wrapper missing at $wrapper"; return $false }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $wrapper + '"')
  $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '03:00'
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
  $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
  try {
    Register-ScheduledTask -TaskName $scheduleName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force -ErrorAction Stop | Out-Null
    Write-Ok 'scheduled self-test installed (weekly Sunday 03:00, RunLevel Limited)'
    return $true
  } catch {
    Write-Err ('schedule install failed: ' + $_.Exception.Message)
    return $false
  }
}

function Remove-DoctorSchedule {
  $t = Get-ScheduledTask -TaskName $scheduleName -ErrorAction SilentlyContinue
  if (-not $t) { Write-Info 'scheduled self-test is not installed'; return $true }
  try {
    Unregister-ScheduledTask -TaskName $scheduleName -Confirm:$false -ErrorAction Stop
    Write-Ok 'scheduled self-test removed'
    return $true
  } catch {
    Write-Err ('schedule remove failed: ' + $_.Exception.Message)
    return $false
  }
}

# ---- queue proxy (external Node sidecar) --------------------------------
function Get-QueuePid {
  if (-not (Test-Path $queuePidFile)) { return $null }
  [int]$q = 0
  $raw = ((Get-Content $queuePidFile -Raw -ErrorAction SilentlyContinue) -as [string])
  if ($raw -and [int]::TryParse($raw.Trim(), [ref]$q)) {
    # A recycled PID must not be mistaken for the queue proxy and killed.
    $ci = Get-CimInstance Win32_Process -Filter "ProcessId=$q" -ErrorAction SilentlyContinue
    if ($ci -and $ci.Name -eq 'node.exe' -and $ci.CommandLine -match 'queue-proxy\.mjs') { return $q }
  }
  return $null
}

function Start-QueueProxy {
  if (-not (Test-Path $queueScript)) { Write-Err "queue-proxy.mjs missing at $queueScript"; return $false }
  if (Get-QueueStats) { Write-Ok "queue proxy already running on $queueUrl"; return $true }
  $node = Get-Command node -ErrorAction SilentlyContinue
  if (-not $node) { Write-Err 'node is not on PATH (queue proxy needs Node.js)'; return $false }
  $queueLog = Join-Path $root 'oc-queue.log'
  try {
    $proc = Start-Process -FilePath $node.Source -ArgumentList @($queueScript) -WorkingDirectory $root -WindowStyle Hidden -PassThru
  } catch { Write-Err ('queue proxy start failed: ' + $_.Exception.Message); return $false }
  $proc.Id | Set-Content $queuePidFile -Encoding ASCII
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt 10) {
    $s = Get-QueueStats
    if ($s) { Write-Ok ("queue proxy ready (PID {0}, concurrency {1}, maxDepth {2})" -f $proc.Id, $s.concurrency, $s.maxDepth); return $true }
    Start-Sleep -Milliseconds 250
  }
  Write-Err "queue proxy did not answer within 10s (see $queueLog)"
  return $false
}

function Stop-QueueProxy {
  $q = Get-QueuePid
  if ($q) {
    Stop-Process -Id $q -Force -ErrorAction SilentlyContinue
    Remove-Item $queuePidFile -Force -ErrorAction SilentlyContinue
    Write-Ok ("queue proxy stopped (PID {0})" -f $q)
    return $true
  }
  $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'queue-proxy\.mjs' })
  if (Test-Path $queuePidFile) { Remove-Item $queuePidFile -Force -ErrorAction SilentlyContinue }
  if ($procs.Count -eq 0) { Write-Info 'queue proxy is not running'; return $true }
  foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  Write-Ok ("queue proxy stopped ({0} process(es))" -f $procs.Count)
  return $true
}

function Show-QueueStatus {
  $s = Get-QueueStats
  $q = Get-QueuePid
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (-not $s) {
    Write-Warn ("queue proxy is not responding on {0}" -f $queueUrl)
    if ($q) { Write-Info ("stale oc-queue.pid (PID {0})" -f $q) }
  } else {
    Write-Ok ("queue proxy {0} (PID {1})" -f $queueUrl, $q)
    Write-Host ("active={0} queued={1} concurrency={2} maxDepth={3} completed={4} rejected={5} failed={6}" -f $s.active, $s.queued, $s.concurrency, $s.maxDepth, $s.completed, $s.rejected, $s.failed) -ForegroundColor DarkGray
  }
  if (Test-Path $ocJsonc) {
    $txt = Get-Content $ocJsonc -Raw
    if ($txt -match '127\.0\.0\.1:8082') { Write-Ok 'opencode.jsonc baseURL -> queue (8082)' }
    else { Write-Info 'opencode.jsonc baseURL -> gateway (8080); run "queue on" to route through the queue' }
  }
  return [bool]$s
}

function Set-QueueBaseUrl([int]$Port) {
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (-not (Test-Path $ocJsonc)) { Write-Err "opencode.jsonc not found at $ocJsonc"; return $false }
  $txt = [IO.File]::ReadAllText($ocJsonc)
  $m = [regex]::Match($txt, '("baseURL"\s*:\s*")http://127\.0\.0\.1:80(80|82)(/v1)(")')
  if (-not $m.Success) { Write-Err 'no provider baseURL matching http://127.0.0.1:80xx/v1 in opencode.jsonc'; return $false }
  if (('80' + $m.Groups[2].Value) -eq [string]$Port) { Write-Info ("baseURL already points at port {0}" -f $Port); return $true }
  $newVal = $m.Groups[1].Value + 'http://127.0.0.1:' + $Port + '/v1' + $m.Groups[4].Value
  $txt2 = $txt.Remove($m.Index, $m.Length).Insert($m.Index, $newVal)
  [IO.File]::WriteAllText($ocJsonc, $txt2, (New-Object System.Text.UTF8Encoding($false)))
  Write-Ok ("opencode.jsonc baseURL -> http://127.0.0.1:{0}/v1 (restart the TUI to apply)" -f $Port)
  return $true
}

# Resume one OpenCode session unattended after a free-usage failure. The panel
# supplies the directory and id straight from the session DB. --auto clears
# permissions that were not explicitly denied; --standalone is deliberately
# omitted so the real session is continued instead of a throwaway probe DB.
function Invoke-SessionResume {
  param([string]$Directory, [string]$SessionID, [string]$Message)
  if (-not $SessionID -or $SessionID -notmatch '^ses_[A-Za-z0-9_-]+$') {
    Write-Err ("invalid session id: '{0}'" -f $SessionID)
    return 1
  }
  if (-not $Directory -or -not (Test-Path -LiteralPath $Directory)) {
    Write-Err ("session directory not found: '{0}'" -f $Directory)
    return 1
  }
  if (-not $Message) {
    $Message = 'Continue the task from where it stopped. If it is not finished, keep working without asking questions. When it is done, give the final results of the task, then finish with exactly this line: TASK DONE'
  }
  if (-not (Start-Gateway)) {
    Write-Err 'gateway is not ready; not resuming'
    return 1
  }
  $oc = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
  Clear-ProxyEnv
  Write-Info ("resuming session {0} in {1}" -f $SessionID, $Directory)
  $code = 1
  Push-Location -LiteralPath $Directory
  try {
    & $oc run -s $SessionID --auto --format json $Message 2>&1 | Out-Host
    $code = [int]$LASTEXITCODE
  } finally { Pop-Location }
  if ($code -eq 0) { Write-Ok 'session resume finished' }
  else { Write-Warn ("session resume exited {0}" -f $code) }
  return $code
}

# ---- dispatch -----------------------------------------------------------
$cmd = if ($Args -and $Args.Count -gt 0) { $Args[0].ToLower() } else { 'status' }
$rest = @()
if ($Args -and $Args.Count -gt 1) { $rest = @($Args[1..($Args.Count-1)]) }

# Test hook: exercise the relocation on throwaway paths without touching real keys.
if ($env:OC2API_LIBRARY -ne '1') {
if ($env:OC_UNLIMITED_SELFTEST -eq 'secrets') {
  $ok = Move-SecretsOffOneDrive -Source $env:OC_UNLIMITED_SELFTEST_SRC -Target $env:OC_UNLIMITED_SELFTEST_DST
  Write-Host ('SELFTEST_SECRETS=' + $ok)
  if ($ok) { exit 0 } else { exit 1 }
}

switch ($cmd) {
  'start'   { if (Start-Gateway) { exit 0 } else { exit 1 } }
  'stop'    { Stop-Gateway; exit 0 }
  'restart' { Stop-Gateway; $sw=[Diagnostics.Stopwatch]::StartNew(); while($sw.Elapsed.TotalSeconds -lt 10 -and (Get-GatewayPid)){Start-Sleep -Milliseconds 500}; if (Start-Gateway) { exit 0 } else { exit 1 } }
  'status'  { Show-Status; exit 0 }
  'test'    { Test-Chat ($rest | Select-Object -First 1); exit 0 }
  'testall' {
    if (-not (Get-GatewayPid)) { Write-Err 'gateway is not running (start it first)'; exit 1 }
    $list = Get-ModelList
    $okCount = 0; $limited = 0; $fail = 0
    foreach ($m in $list) {
      Write-Info "testing $m ..."
      $code = Test-ChatRaw $m
      switch ($code) {
        '200'   { Write-Ok "  $m -> OK"; $okCount++ }
        '429'   { Write-Warn "  $m -> 429 (rotating, retry later)"; $limited++ }
        default { Write-Err "  $m -> FAIL"; $fail++ }
      }
    }
    Write-Host ("[oc2api] testall summary: ok={0} limited={1} fail={2}" -f $okCount, $limited, $fail)
    if ($okCount -gt 0) { exit 0 } else { exit 2 }
  }
  'warp-diag' { Show-WarpDiag; exit 0 }
  'doctor'  {
    $dj = @($rest | Where-Object { $_ -eq '--json' }).Count -gt 0
    $df = @($rest | Where-Object { $_ -eq '--fix' }).Count -gt 0
    if ($dj) {
      $json = Show-Doctor -Json -Fix:$df
      Write-Output $json
      $parsed = $null
      try { $parsed = $json | ConvertFrom-Json } catch {}
      if ($parsed -and [int]$parsed.fail -eq 0) { exit 0 } else { exit 1 }
    } elseif (Show-Doctor -Fix:$df) { exit 0 } else { exit 1 }
  }
  'support' { if (New-SupportBundle) { exit 0 } else { exit 1 } }
  'doctor-schedule' {
    $a = if ($rest.Count -ge 1) { ([string]$rest[0]).ToLower() } else { 'status' }
    switch ($a) {
      'install' { if (Install-DoctorSchedule) { exit 0 } else { exit 1 } }
      'remove'  { if (Remove-DoctorSchedule) { exit 0 } else { exit 1 } }
      default   { if (Show-DoctorSchedule) { exit 0 } else { exit 1 } }
    }
  }
  'queue' {
    $a = if ($rest.Count -ge 1) { ([string]$rest[0]).ToLower() } else { 'status' }
    switch ($a) {
      'start' { if (Start-QueueProxy) { exit 0 } else { exit 1 } }
      'stop'  { if (Stop-QueueProxy) { exit 0 } else { exit 1 } }
      'on'    { if (-not (Get-QueueStats)) { if (-not (Start-QueueProxy)) { exit 1 } }; if (Set-QueueBaseUrl -Port 8082) { exit 0 } else { exit 1 } }
      'off'   { if (Set-QueueBaseUrl -Port 8080) { exit 0 } else { exit 1 } }
      default { if (Show-QueueStatus) { exit 0 } else { exit 1 } }
    }
  }
  'logs'    { Show-Logs; exit 0 }
  'fresh'   {
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 10 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    # wgcf accounts need WireGuard; otherwise warp-cli is the only rotation path
    $mode = Get-WgcfActivationMode
    if ((Test-Wgcf) -and ($mode -eq 'wireguard' -or $mode -eq 'wg-quick')) {
      Write-Info "trying wgcf multi-account rotation for $m (mode: $mode)..."
      if (Reset-WarpBlockWgcf -Model $m -MaxCycles $n -CooldownSec $cool) { exit 0 }
      Write-Warn 'wgcf rotation exhausted, falling back to warp-cli'
    } elseif ($mode -eq 'warp-cli') {
      Write-Warn 'WireGuard not installed - wgcf profiles cannot be activated; rotating warp-cli instead'
    }
    if (Reset-WarpBlock -Model $m -MaxCycles $n) { exit 0 } else { exit 3 }
  }
  'wgcf-download' { if (Wgcf-Download) { exit 0 } else { exit 1 } }
  'wgcf-register' {
    $c = 6
    $rotate = $false
    foreach ($a in $rest) {
      if ($a -match '^(\d+)$') { $c = [int]$matches[1] }
      elseif ($a -match '(?i)^-?rotate$') { $rotate = $true }
    }
    # Manual top-up starts clean: drop accounts untouched for 30 min, then purge
    # provably-dead ones, then add only enough to reach the target. At/above the
    # target the purges already freed whatever was stale/dead, so nothing is added.
    [void](Invoke-WgcfStalePurge)
    [void](Invoke-WgcfPoolReap)
    $existing = 0
    if (Test-Path $wgcfDir) {
      $existing = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) }).Count
    }
    $c = Get-WgcfRegisterRoom -Existing $existing -Requested $c
    $added = 0
    if ($c -le 0) {
      Write-Info ("wgcf-register: pool already at or above target ({0}/{1}) - nothing to add" -f $existing, $script:PoolTarget)
    } else {
      Write-Info ("wgcf-register: {0} usable account(s), adding {1} to reach target {2}" -f $existing, $c, $script:PoolTarget)
      $ok = if ($rotate) { Wgcf-RegisterRotated -Add $c } else { Wgcf-Register -Add $c }
      if (-not $ok) { exit 1 }
      $added = $c
    }
    # Probe untested accounts right after registration instead of waiting for a
    # rotation to happen to walk them. The userspace wireproxy check never touches
    # the live tunnel/route, so a manual registration lands in the clean inventory
    # immediately. A pool already at target still scans any untested leftovers.
    $fill = [Math]::Max(1, [Math]::Min([int]$script:ParallelBatch, $(if ($added -gt 0) { [int]$added } else { [int]$script:ParallelBatch })))
    Write-Info ("wgcf-register: scanning up to {0} untested account(s) for clean /64s..." -f $fill)
    # No -NoDelete here: the systemic all-NET guard inside Invoke-WgcfParallelCheck
    # already keeps the pool safe on a probe-path outage, so a fresh 429 or a real
    # per-account NET still deletes immediately as the pool policy requires.
    [void](Invoke-WgcfParallelCheck -Batch $fill)
    exit 0
  }
  'wgcf-list'   { Wgcf-List; exit 0 }
  'wgcf-setup'  { if (Wgcf-Setup) { exit 0 } else { exit 1 } }
  'wgcf-fresh'  {
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 10 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    $mode = Get-WgcfActivationMode
    if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
      if (Reset-WarpBlockWgcf -Model $m -MaxCycles $n -CooldownSec $cool -Force) { exit 0 }
      Write-Warn 'wgcf rotation did not produce a clean account; falling back to warp-cli'
      if (Reset-WarpBlock -Model $m -MaxCycles $n) { exit 0 } else { exit 3 }
    }
    if ($mode -eq 'warp-cli') {
      Write-Warn 'WireGuard is not installed, so wgcf profiles cannot be activated.'
      Write-Warn 'Run "oc2api.ps1 wgcf-setup" once; rotating warp-cli as a fallback now.'
      if (Reset-WarpBlock -Model $m -MaxCycles $n) { exit 0 } else { exit 3 }
    }
    Write-Err 'no activation method available (install WireGuard or Cloudflare WARP)'
    exit 3
  }
  'wgcf-next' {
    # Proactive rotation: move to a different account even when the current
    # block is clean, so usage never reaches the upstream 429.
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 10 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    $mode = Get-WgcfActivationMode
    if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
      if (Reset-WarpBlockWgcf -Model $m -MaxCycles $n -CooldownSec $cool -Rotate) { exit 0 }
      Write-Warn 'wgcf proactive rotation found no distinct clean account'
      exit 3
    }
    Write-Err ("wgcf-next needs WireGuard activation (current mode: {0})" -f $mode)
    exit 3
  }
  'wgcf-resume' {
    # Startup recovery: put the last account rotation proved clean back on the
    # wire; no probe, no new account, no burn bookkeeping.
    if (Wgcf-Resume) { exit 0 } else { exit 1 }
  }
  'wgcf-use' {
    # Force one named account onto the wire, bypassing rotation/cooling/quarantine.
    $acct = $null
    $probe = $false
    foreach ($x in @($rest)) {
      if ($x -ieq '-probe' -or $x -ieq '--probe') { $probe = $true }
      elseif (-not $acct) { $acct = $x }
    }
    if (Wgcf-Use -Account $acct -Probe:$probe) { exit 0 } else { exit 1 }
  }
  'wgcf-delete' {
    # Manual permanent delete from the picker: single or multiple names, bypasses
    # the pin / last-two-live guards, refuses only the account on the wire.
    $names = @($rest | Where-Object { $_ })
    if ($names.Count -eq 0) { Write-Err 'usage: wgcf-delete <account> [account ...]'; exit 1 }
    $res = Remove-WgcfAccountManual -Names $names
    if ($res.Removed -gt 0) { exit 0 } else { exit 1 }
  }
  'wgcf-audit' {
    # Refresh the clean-account battery and reap the dead ones. Batch is
    # optional; the panel passes min(6, target - clean).
    $b = 6
    foreach ($x in @($rest)) { if ($x -match '^\d+$') { $b = [int]$x; break } }
    $res = Wgcf-Audit -Batch $b
    if ($res -is [pscustomobject]) { exit 0 } else { exit 1 }
  }
  'wgcf-rescan' {
    # Re-verify the stored clean inventory (userspace wireproxy, no tunnel/route
    # change). Rows whose /64 is still 200 get their freshness refreshed; a block
    # that now returns 429 or is dark is burned/deleted. Batch defaults to
    # RescanBatch; -NoDelete keeps it observation-only.
    $b = 0
    $noDel = $false
    foreach ($x in @($rest)) {
      if ($x -match '^\d+$') { $b = [int]$x; continue }
      if ($x -match '(?i)^-?-?nodelete$') { $noDel = $true }
    }
    $res = Invoke-WgcfParallelCheck -Batch $b -NoDelete:$noDel -Rescan
    if ($res -is [pscustomobject]) { exit 0 } else { exit 1 }
  }
  'wgcf-parallel' {
    # Userspace parallel inventory fill. No tunnel, no route, no elevation; the
    # live egress is untouched. Batch defaults to ParallelBatch; -NoDelete keeps
    # it observation-only.
    $b = 0
    $noDel = $false
    foreach ($x in @($rest)) {
      if ($x -match '^\d+$') { $b = [int]$x; continue }
      if ($x -match '(?i)^-?-?nodelete$') { $noDel = $true }
    }
    $res = Invoke-WgcfParallelCheck -Batch $b -NoDelete:$noDel
    if ($res -is [pscustomobject]) { exit 0 } else { exit 1 }
  }
  'proxies-test' {
    if (-not (Test-Path $proxiesFile)) {
      Write-Warn "no proxies.txt at $proxiesFile (one proxy URL per line)"
      exit 1
    }
    $plist = @(Get-Content $proxiesFile | Where-Object { $_ -and $_ -notmatch '^#' })
    if ($plist.Count -eq 0) { Write-Warn 'proxies.txt is empty'; exit 1 }
    $working = Test-Proxies $plist
    if ($working.Count -gt 0) {
      Write-Ok "working proxies: $($working -join ', ')"
      exit 0
    } else {
      Write-Err 'no working proxies found'
      exit 1
    }
  }
  'proxies-fallback' {
    $p = Get-ProxyFallback
    if ($p) { Write-Ok "fallback proxy: $p"; exit 0 } else { Write-Err 'no fallback proxy available'; exit 1 }
  }
  'wgcf-cleanup' {
    Wgcf-Cleanup
    exit 0
  }
  'models-sync' {
    if (Sync-Models) { exit 0 } else { exit 1 }
  }
  'secrets-move' {
    $t = if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { '' }
    if (Move-SecretsOffOneDrive -Target $t) { exit 0 } else { exit 1 }
  }
  'autoscale' {
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    Auto-ScaleWarpPool -Model $m
    exit 0
  }
  'session-resume' {
    # Called by the panel's free-usage watcher: resume one exact session once.
    $dir = if ($rest.Count -ge 1) { [string]$rest[0] } else { '' }
    $sid = if ($rest.Count -ge 2) { [string]$rest[1] } else { '' }
    $msg = ''
    if ($rest.Count -ge 3) { $msg = (@($rest[2..($rest.Count - 1)]) -join ' ') }
    exit (Invoke-SessionResume -Directory $dir -SessionID $sid -Message $msg)
  }
  'run'     {
    if (-not (Start-Gateway)) { exit 1 }
    $oc = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
    $dir = (Get-Location).Path
    if ($rest.Count -ge 1 -and (Test-Path $rest[0])) { $dir = $rest[0]; $rest = @($rest[1..($rest.Count-1)]) }
    Write-Host ''
    Write-Ok "opening OpenCode in $dir"
    Push-Location $dir
    try { & $oc @rest } finally { Pop-Location }
    exit 0
  }
  default {
    Write-Host 'Usage: oc2api.cmd {start|stop|restart|status|test [model]|testall|logs|models-sync|fresh [model] [cycles] [cooldown-min]|wgcf-download|wgcf-register [n] [-Rotate]|wgcf-list|wgcf-fresh [model] [cycles] [cooldown-min]|wgcf-next [model] [cycles] [cooldown-min]|wgcf-resume|wgcf-use [account] [-Probe]|wgcf-delete <account> [account ...]|wgcf-audit [batch]|wgcf-parallel [batch] [-NoDelete]|wgcf-rescan [batch] [-NoDelete]|wgcf-cleanup|secrets-move [target]|warp-diag|doctor [--json] [--fix]|support|doctor-schedule [install|remove|status]|queue [start|stop|status|on|off]|autoscale|proxies-test|proxies-fallback|session-resume <dir> <session> <message...>|run [folder] [opencode args]}'
    exit 1
  }
}
}
