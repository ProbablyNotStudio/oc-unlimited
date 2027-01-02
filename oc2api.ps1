<#
  oc2api - Windows manager for the opencode2api unlimited-free gateway.

  The gateway runs a local OpenAI-compatible endpoint on 127.0.0.1:8090 that
  serves OpenCode's free models through the anonymous lane (no account, no key),
  rotating its own userspace Cloudflare WARP IPv6 exits. Free quota is scoped to
  the egress block, so a fresh WARP /64 means a fresh bucket.

  Usage:
    oc2api.cmd start [wait]    start it now, do not wait for WARP (wait = block until ready)
    oc2api.cmd open            alias of start (instant; WARP registers in the background)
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
# How long Stop-Gateway waits for a killed process to be reaped before it
# reports failure. Tests shrink it so a denied kill is asserted without a wait.
$script:GatewayStopWaitSec = 10
$logFile = Join-Path $root 'oc2api.log'
$apiUrl  = 'http://127.0.0.1:8090'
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

$exe = Join-Path $root 'opencode2api_v1.5.2_windows_amd64\opencode2api.exe'
if (-not (Test-Path $exe)) {
  $found = Get-ChildItem $root -Recurse -Filter 'opencode2api.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($found) { $exe = $found.FullName }
}
$defaultExe = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe'
$wgcfExe  = Join-Path $root 'wgcf\wgcf.exe'
$wgcfDir  = Join-Path $root 'wgcf-accounts'
# Optional local endpoint overrides (same file the WARP panel reads).
$script:RouterPort = 8083
$endpointsFile = Join-Path $wgcfDir 'endpoints.json'
if (Test-Path -LiteralPath $endpointsFile) {
  try {
    $ep = Get-Content -LiteralPath $endpointsFile -Raw | ConvertFrom-Json
    if ($ep.gatewayPort -and ([string]$ep.gatewayPort -match '^\d+$')) {
      $apiUrl = 'http://127.0.0.1:' + [int]$ep.gatewayPort
    }
    if ($ep.routerPort -and ([string]$ep.routerPort -match '^\d+$')) {
      $script:RouterPort = [int]$ep.routerPort
    }
  } catch {}
}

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
  param([switch]$NoWait)
  $mutex = $null
  $haveLock = $false
  try {
    $mutex = [System.Threading.Mutex]::new($false, 'Local\OpenCodeUnlimited_GatewayStart')
    try { $haveLock = $mutex.WaitOne(15000) } catch [System.Threading.AbandonedMutexException] { $haveLock = $true }
  } catch { $haveLock = $false }
  try {
    [void](Repair-StaleUsqueLane)
    $existing = Get-GatewayPid
    if ($existing) {
      $h = Get-Health
      if ($h -and $h -match '"ready"\s*:\s*true') { Write-Ok "already running (PID $existing)"; return $true }
      # A process still inside its WARP warm-up window is not stale. Killing it
      # here capped WARP initialisation at 90s and made the boot retry thrash.
      $ageSec = -1
      try { $ageSec = [int]((Get-Date) - (Get-Process -Id $existing -ErrorAction Stop).StartTime).TotalSeconds } catch {}
      if ($ageSec -ge 0 -and $ageSec -lt 300) {
        Write-Ok ("gateway already starting (PID {0}); WARP continues registering in the background" -f $existing)
        return $true
      }
      Write-Warn "stale process (PID $existing); restarting"
      if (-not (Stop-Gateway)) {
        Write-Err ("gateway PID {0} is still running; refusing to spawn a second instance" -f $existing)
        return $false
      }
    }

    if (-not (Test-Path $exe))    { Write-Err "gateway binary not found under $root"; return $false }
    if (-not (Test-Path $config)) {
      $example = Join-Path $root 'config.example.json'
      if (Test-Path $example) {
        Copy-Item $example $config
        Write-Warn "config.json missing; created from config.example.json (edit if needed)"
      } else {
        Write-Err "config.json not found under $root"; return $false }
      }
    if (-not (Test-GatewayWarpCoexistence)) { return $false }

    Clear-ProxyEnv
    if ($NoWait) { Write-Info 'starting gateway (WARP registers in the background)...' }
    else { Write-Info 'starting gateway (WARP registration takes a few seconds)...' }
    Rotate-Log $logFile
    Rotate-Log "$logFile.err"
    $proc = Start-Process -FilePath $exe -ArgumentList @('-config', ('"' + $config + '"')) `
              -WorkingDirectory $root -WindowStyle Hidden -PassThru `
              -RedirectStandardOutput $logFile -RedirectStandardError "$logFile.err"
    $proc.Id | Set-Content $pidFile -Encoding ASCII

    if ($NoWait) {
      # Launch only: do not wait for WARP registration. Give the process a moment
      # to fail on a bad config or a taken port, then return so "open" is instant.
      Start-Sleep -Milliseconds 1500
      if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) {
        Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
        Write-Err "gateway exited immediately; see $logFile.err"
        return $false
      }
      Write-Ok "gateway started (PID $($proc.Id)) on $apiUrl - WARP registers in the background"
      return $true
    }
    if (Wait-Health 90) {
      Write-Ok "gateway ready (PID $($proc.Id)) on $apiUrl"
      return $true
    }
    # Leave it running: WARP may simply need longer than the wait window. The
    # panel's boot retry will find a young process and leave it alone.
    Write-Err 'gateway did not become ready within 90s; leaving it running to finish WARP'
    if (Test-Path "$logFile.err") { Get-Content "$logFile.err" -Tail 10 | ForEach-Object { "    $_" } }
    return $false
  } finally {
    if ($haveLock) { try { $mutex.ReleaseMutex() } catch {} }
    if ($mutex) { try { $mutex.Dispose() } catch {} }
  }
}

# Stop-Process opens the target with a wide access mask and fails with
# ACCESS_DENIED when the process was spawned from an elevated shell, even though
# the caller may terminate it. A wedged listener or gateway could then never be
# replaced, and every later restart reported a false success. Fall back to the
# minimal PROCESS_TERMINATE handle, which is enough to kill a same-user process
# across integrity levels.
$script:HardKillReady = $false
function Stop-ProcessHard {
  param([int]$ProcessId)
  if ($ProcessId -le 0) { return $false }
  if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { return $true }
  try { Stop-Process -Id $ProcessId -Force -ErrorAction Stop; return $true } catch {}
  if (-not $script:HardKillReady) {
    $src = @'
using System;
using System.Runtime.InteropServices;
public static class OCHardKill {
  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern bool TerminateProcess(IntPtr handle, uint code);
  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern bool CloseHandle(IntPtr handle);
  public static bool Kill(int pid) {
    IntPtr h = OpenProcess(0x0001, false, pid);
    if (h == IntPtr.Zero) { return false; }
    bool ok = TerminateProcess(h, 1);
    CloseHandle(h);
    return ok;
  }
}
'@
    try { Add-Type -TypeDefinition $src -ErrorAction Stop } catch {}
    $script:HardKillReady = $true
  }
  try { if ([OCHardKill]::Kill($ProcessId)) { return $true } } catch {}
  return $false
}

# The gateway loads its proxy list once at startup, so a caller that just grew
# the list must confirm the running process actually serves the new count. A
# restart that silently kept the old process looks identical otherwise.
function Get-GatewayProxyTotal {
  $h = Get-Health
  if (-not $h) { return -1 }
  try {
    $j = $h | ConvertFrom-Json
    if ($j.proxies) { return [int]$j.proxies.total }
  } catch {}
  return -1
}

function Stop-Gateway {
  # Only touch processes running this tool's binary - other installs are not ours.
  $targets = @(Get-Process opencode2api -ErrorAction SilentlyContinue | Where-Object {
    try { -not $_.Path -or $_.Path -eq $exe } catch { $false }
  })
  if ($targets.Count -eq 0) {
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    Write-Info 'not running'
    return $true
  }
  $denied = @()
  foreach ($t in $targets) {
    if (Stop-ProcessHard -ProcessId ([int]$t.Id)) { continue }
    # A wedged process that refuses PROCESS_TERMINATE is not ours to kill.
    $denied += $t.Id
    Write-Err ("could not stop PID {0}: access denied" -f $t.Id)
  }
  # Stop-Process returns before the kernel reaps the process. Wait so a caller
  # that starts a replacement knows the port and pid file are really free.
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $script:GatewayStopWaitSec) {
    $live = @($targets | Where-Object { Get-Process -Id $_.Id -ErrorAction SilentlyContinue })
    if ($live.Count -eq 0) { break }
    Start-Sleep -Milliseconds 250
  }
  $live = @($targets | Where-Object { Get-Process -Id $_.Id -ErrorAction SilentlyContinue })
  if ($live.Count -gt 0) {
    # Keep a pid file naming a live gateway so no later command mistakes a
    # refused stop for a completed one and reports a false success.
    $keep = if ($denied.Count -gt 0) { $denied[0] } else { $live[0].Id }
    try { Set-Content -LiteralPath $pidFile -Value $keep -Encoding ASCII } catch {}
    if ($denied.Count -gt 0) {
      Write-Err ("gateway PID {0} runs at a higher integrity level; stop or restart it from an elevated panel or shell" -f $denied[0])
    } else {
      Write-Err ("gateway PID {0} did not exit within {1}s" -f $live[0].Id, $script:GatewayStopWaitSec)
    }
    return $false
  }
  Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
  Write-Ok ("stopped (PID {0})" -f (($targets | ForEach-Object { $_.Id }) -join ', '))
  return $true
}

# Restart the gateway and prove it now serves $Wanted proxies. Returns $true only
# when /healthz reports that count; a stop that silently failed would otherwise
# leave the old process routing to the old list while the caller reports success.
function Restart-GatewayForProxies {
  param([int]$Wanted)
  if (-not (Stop-Gateway)) { return $false }
  if (-not (Start-Gateway)) { return $false }
  if ($Wanted -le 0) { return $true }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt 45) {
    $total = Get-GatewayProxyTotal
    if ($total -ge $Wanted) { return $true }
    Start-Sleep -Milliseconds 500
  }
  $seen = Get-GatewayProxyTotal
  Write-Warn ("  gateway serves {0} proxy line(s), expected {1}; a stale process may still hold port 8090" -f $seen, $Wanted)
  return $false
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
  if (-not (Get-GatewayPid)) { Write-Err 'gateway is not running (start it first)'; return $false }
  Write-Info "sending test prompt to '$model'..."
  # generous budget: reasoning models (glm, beam) spend the first tokens thinking
  # A tools array makes this a real client-shaped probe: OpenCode always sends one.
  $tools = @(@{ type = 'function'; function = @{ name = 'bash'; description = 'run a shell command'; parameters = @{ type = 'object'; properties = @{ command = @{ type = 'string' } }; required = @('command') } } })
  $body = @{ model = $model; messages = @(@{ role = 'user'; content = 'reply with exactly: PONG' }); max_tokens = 400; tools = $tools; tool_choice = 'auto' } | ConvertTo-Json -Depth 10 -Compress
  $tmp = [IO.Path]::GetTempFileName()
  Set-Content $tmp $body -NoNewline
  try {
    $out = & curl.exe -sS --noproxy '*' --connect-timeout 8 --max-time 35 -H "Authorization: Bearer $apiKey" -H 'Content-Type: application/json' -X POST --data-binary "@$tmp" "$apiUrl/v1/chat/completions" 2>&1
    $curlExit = $LASTEXITCODE
  } finally {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  }
  if ($curlExit -ne 0) {
    Write-Err ("test request failed (curl exit {0}); stopped after 35s. Check gateway WARP egress and upstream logs." -f $curlExit)
    if ($out) { Write-Host ($out | Out-String).Trim() }
    return $false
  }
  try {
    $j = $out | ConvertFrom-Json
    if ($j.error) { Write-Err ("upstream: " + $j.error.message); return $false }
    $msg = $j.choices[0].message
    if ($msg.content) {
      Write-Ok ("reply: " + ("$($msg.content)".Trim()))
    } elseif ($msg.tool_calls) {
      $names = (@($msg.tool_calls) | ForEach-Object { $_.function.name }) -join ', '
      Write-Ok ("tool call: $names (tool path OK)")
    } else {
      Write-Ok 'empty content, no tool call'
    }
    Write-Host ("  usage: prompt={0} completion={1}" -f $j.usage.prompt_tokens, $j.usage.completion_tokens) -ForegroundColor DarkGray
    return $true
  } catch {
    Write-Err "unexpected response:"
    Write-Host $out
    return $false
  }
}

function Test-ChatRaw([string]$model) {
  $body = @{ model = $model; messages = @(@{ role = 'user'; content = 'reply with exactly: PONG' }); max_tokens = 400 } | ConvertTo-Json -Depth 6 -Compress
  $tmp = [IO.Path]::GetTempFileName()
  $cfgPath = $tmp + '.cfg'
  Set-Content $tmp $body -NoNewline
  Set-Content $cfgPath ('header = "Authorization: Bearer ' + $apiKey + '"' + "`n" + 'header = "Content-Type: application/json"') -NoNewline
  try {
    $raw = (& curl.exe -s --noproxy '*' --max-time 90 -K $cfgPath -w "`n%{http_code}" -X POST --data-binary "@$tmp" "$apiUrl/v1/chat/completions" 2>$null | Out-String).TrimEnd("`r", "`n")
  } finally {
    Remove-Item $tmp, $cfgPath -Force -ErrorAction SilentlyContinue
  }
  $nl = $raw.LastIndexOf("`n")
  $status = if ($nl -ge 0) { $raw.Substring($nl + 1).Trim() } else { '' }
  $payload = if ($nl -ge 0) { $raw.Substring(0, $nl) } else { $raw }
  if ($status -eq '429' -or $payload -match 'Free usage limit|free-limit') { return '429' }
  if ($status -ne '200') { return 'ERR' }
  try { $j = $payload | ConvertFrom-Json -ErrorAction Stop } catch { return 'ERR' }
  if ($j.error) {
    $msg = [string]$j.error.message
    if ($msg -match 'Free usage limit|free-limit|overloaded|rate.?limit') { return '429' }
    return 'ERR'
  }
  $choice = @($j.choices)[0]
  if (-not $choice -or -not $choice.message) { return 'ERR' }
  # A 200 envelope with empty content (or only an error-ish shell) is not proof of life.
  $reply = (([string]$choice.message.content) + ([string]$choice.message.reasoning_content)).Trim()
  if (-not $reply) { return 'ERR' }
  return '200'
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
  $cfgPath = $tmp + '.cfg'
  Set-Content $cfgPath ('header = "Authorization: Bearer ' + $apiKey + '"') -NoNewline
  try {
    & curl.exe -s --noproxy '*' --max-time 10 -K $cfgPath `
      --output $tmp "$apiUrl/v1/models" 2>$null | Out-Null
    $j = Get-Content $tmp -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
    if ($j -and $j.data) { return @($j.data | ForEach-Object { [string]$_.id } | Where-Object { $_ }) }
  } catch {} finally {
    Remove-Item $tmp, $cfgPath -Force -ErrorAction SilentlyContinue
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
    $tmp = "$Path.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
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
  # A synthetic app-only identity is carried in from the panel and isolates
  # the throwaway CLI state. It is never written to the system or shared DB.
  $hwid = [string]$env:OC_WARP_HWID
  $probeDb = if ($hwid -match '^[\w-]{1,64}$') { Join-Path $probeDir ('probe-' + $hwid + '.db') } else { Join-Path $probeDir 'probe.db' }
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
    # Bound the probe. A hung `opencode run` used to wedge a whole rotation for
    # minutes on cycle 1 with no further output and no way to advance.
    $stem = Join-Path $env:TEMP ('oc-probe-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
    $outF = $stem + '.out'
    $errF = $stem + '.err'
    # Direct egress: when WARP is in SOCKS proxy mode the plain CLI would go
    # out on the host route and fail. Hand the child process the loopback proxy
    # via env only - never set a system-wide proxy.
    $oldHttp = $env:HTTP_PROXY
    $oldHttps = $env:HTTPS_PROXY
    $oldNo = $env:NO_PROXY
    $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 6
    $proxyUp = $false
    if ("$settings" -match '(?im)Mode:\s*\S*Proxy') {
      # The configured mode can stay "WarpProxy" while WARP is disconnected.
      # Pointing the probe at a dead loopback proxy makes a healthy block look
      # like ERR, so only proxy the child when the listener actually answers.
      $tc = New-Object Net.Sockets.TcpClient
      try { $tc.Connect('127.0.0.1', 40000); $proxyUp = $true } catch {} finally { try { $tc.Close() } catch {} }
    }
    if ($proxyUp) {
      # WARP's loopback port accepts HTTP CONNECT as well as SOCKS5; the opencode
      # CLI (Bun/undici) only understands the HTTP form.
      $env:HTTP_PROXY = 'http://127.0.0.1:40000'
      $env:HTTPS_PROXY = 'http://127.0.0.1:40000'
      $env:NO_PROXY = ''
    }
    try {
      $p = Start-Process -FilePath $exe -ArgumentList @('run', '--standalone', '--archived', '-m', ("opencode/" + $model), '--format', 'json', 'a') -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $outF -RedirectStandardError $errF
      if (-not $p.WaitForExit(120000)) {
        try { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } catch {}
        Write-Warn 'probe timed out after 120s; result unknown'
        $o = ''
        & $dropProbeDb
        return 'ERR'
      } else {
        $o = ''
        foreach ($f in @($outF, $errF)) {
          try { $o += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch {}
        }
      }
    } finally {
      try { Remove-Item -LiteralPath $outF, $errF -Force -ErrorAction SilentlyContinue } catch {}
      if ($null -eq $oldHttp) { Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue } else { $env:HTTP_PROXY = $oldHttp }
      if ($null -eq $oldHttps) { Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue } else { $env:HTTPS_PROXY = $oldHttps }
      if ($null -eq $oldNo) { Remove-Item Env:NO_PROXY -ErrorAction SilentlyContinue } else { $env:NO_PROXY = $oldNo }
    }
  } catch {} finally {
    if ($null -eq $oldDb) { Remove-Item Env:\OPENCODE_DB -ErrorAction SilentlyContinue }
    else { $env:OPENCODE_DB = $oldDb }
  }
  # Failure markers first: a quota/error body can itself contain "text" (the JSON
  # envelope), so checking the success marker first would misclassify a burned
  # block as 200 and hide the burn.
  if ($o -match 'Free usage limit|free-limit|"status"\s*:\s*429|rate.?limit') { return '429' }
  if ($o -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return 'MODEL' }
  # Only a real assistant text event counts; the JSON envelope alone proves nothing.
  $sawText = $false
  foreach ($line in ($o -split "`r?`n")) {
    $t = $line.Trim()
    if (-not $t.StartsWith('{')) { continue }
    try { $ev = $t | ConvertFrom-Json -ErrorAction Stop } catch { continue }
    if ($ev.type -eq 'error') {
      $em = "$($ev.error)"
      if ($em -match 'Free usage limit|free-limit|429|rate.?limit') { return '429' }
      if ($em -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return 'MODEL' }
      return 'ERR'
    }
    if ($ev.type -eq 'text' -and $ev.part -and ([string]$ev.part.text).Trim()) { $sawText = $true }
  }
  if ($sawText) { return '200' }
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
  $original = $m
  $code = Test-SystemBlock $m
  $fallback = $null
  if ($code -eq 'MODEL' -and $m -ne 'deepseek-v4.1-flash-free') {
    Write-Warn ("model '{0}' is not available to the opencode client - checking the block with deepseek-v4.1-flash-free" -f $m)
    $fallback = $m
    $m = 'deepseek-v4.1-flash-free'
    $code = Test-SystemBlock $m
  }
  # A clean block needs consecutive passes on the exact model over the gateway
  # path too. One tiny CLI prompt can slip through a nearly-exhausted window and
  # the next real chat still 429s; that is the false "clean" we must not report.
  # Agent traffic also skips router failover, so a 429 here is the block, not a
  # different model rescuing the probe.
  if ($code -eq '200' -and (Get-GatewayPid)) {
    $gw = Test-ChatRaw $m
    if ($gw -eq '200') {
      Start-Sleep -Milliseconds 1500
      $gw = Test-ChatRaw $m
    }
    if ($gw -ne '200') { $code = $gw }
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

function Get-TunnelPosture {
  $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
  $mode = 'unknown'
  if ("$settings" -match '(?im)^\(.*?Mode:\s*([^\r\n]+)') { $mode = $Matches[1].Trim() }
  $proxyMode = [bool]("$settings" -match '(?im)^\(.*?Mode:\s*\S*Proxy\b')
  $catchAll = @(Get-NetRoute -DestinationPrefix '0.0.0.0/5', '::/3' -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -eq 'CloudflareWARP' })
  $wgcfSvc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction SilentlyContinue
  $appProxy = $false
  try {
    $client = New-Object Net.Sockets.TcpClient
    $client.Connect('127.0.0.1', 40000)
    $client.Close()
    $appProxy = $true
  } catch {}
  return [pscustomobject]@{
    AppOnly = (Test-AppOnlyLane)
    Mode = $mode
    ProxyMode = $proxyMode
    CatchAllRoutes = $catchAll.Count
    WgcfSystemTunnel = [bool]($wgcfSvc -and $wgcfSvc.Status -eq 'Running')
    AppProxyListening = $appProxy
  }
}

function Ensure-AppOnlyWarpMode {
  # App-only scope means WARP must stay in SOCKS proxy mode: a full-tunnel
  # client installs catch-all 0.0.0.0/5 and ::/3 routes that capture other
  # VPNs (Tailscale) and change the whole host, not just opencode.
  if (-not (Test-AppOnlyLane)) { return $true }
  $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
  if ("$settings" -match '(?im)^\(.*?Mode:\s*\S*Proxy\b') { return $true }
  Write-Info 'app-only scope: switching WARP from full tunnel to SOCKS proxy mode before rotation'
  [void](Invoke-WarpCliBounded -CliArgs @('mode', 'proxy') -TimeoutSec 10)
  [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 15)
  $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
  if ("$settings" -notmatch '(?im)^\(.*?Mode:\s*\S*Proxy\b') {
    Write-Err 'could not put WARP into app-only proxy mode; rotation refused'
    return $false
  }
  return $true
}

function Reset-WarpBlock {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$MaxCycles = 10, [switch]$Force)
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (-not (Test-Path $warp)) { Write-Err 'warp-cli not found'; return $false }
  if (-not (Ensure-AppOnlyWarpMode)) { return $false }

  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  # pre-flight: don't rotate for a model the client cannot test, and don't
  # rotate at all when the current block is already clean - unless forced.
  $probe = Invoke-BlockProbe $Model
  if ($probe.Code -eq '200' -and -not $Force) {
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
  if ($Force -and $probe.Code -eq '200') {
    Write-Info ("forced rotation: current block answers for {0}; rotating anyway" -f $Model)
  }
  # A WARP key reset tears down the route. If the direct CLI is mid-turn it
  # would get ECONNRESET; defer to the next scheduler tick instead.
  if (Test-DirectCliBusy) {
    Write-Warn 'rotation: direct CLI mid-turn - deferring WARP key reset'
    $ErrorActionPreference = $prev
    return $false
  }

  # Serialize with the wgcf/usque supervisors: a forced warp-cli cycle tears
  # down a WireGuard tunnel if one is up, so it must never race a rotation.
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'warp-force')) {
    Write-Err 'wgcf tunnel is busy; not rotating the WARP registration'
    $ErrorActionPreference = $prev
    return $false
  }
  try {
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
    $probe = Invoke-BlockProbe $Model
    $code = $probe.Code

    if ($code -eq '200') {
      Write-Ok ("clean block verified: {0}" -f $ip)
      Write-Ok ("opencode/{0} passed CLI + 2x gateway probes on this block." -f $probe.Model)
      $ErrorActionPreference = $prev
      return $true
    }
    if ($code -eq 'MODEL') {
      Write-Err ("model '{0}' became unavailable mid-rotation; stopping before anything is marked burned" -f $Model)
      $ErrorActionPreference = $prev
      return $false
    }
    if ($code -eq 'ERR') {
      # Probe trouble is not proof the block is burned. Re-check once before
      # blaming the egress; if it is still unreadable, stop instead of rotating.
      $probe = Invoke-BlockProbe $Model
      $code = $probe.Code
      if ($code -eq '200') {
        Write-Ok ("clean block verified: {0}" -f $ip)
        Write-Ok ("opencode/{0} passed CLI + 2x gateway probes on this block." -f $probe.Model)
        $ErrorActionPreference = $prev
        return $true
      }
      if ($code -eq 'ERR') {
        Write-Err ("probe failed on {0} - block status unknown, not rotating" -f $ip)
        $ErrorActionPreference = $prev
        return $false
      }
    }
    Write-Warn ("  {0} on {1} - {2}, rotating again" -f $code, $ip, $(if ($code -eq '429') { 'rate-limited' } else { 'not clean' }))
  }

  } finally {
    Exit-WgcfTunnelLock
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

# Ports proven to carry traffic on this network, persisted by wgcf-scan-ports.
# Validation is strict on purpose: a corrupt (or hostile) file must fall back to
# the built-in order rather than hand a probe an unusable endpoint and turn a
# whole sweep into false NET evidence. Cached by mtime so a probe wave reads the
# small file once, not once per account.
function Read-WgcfPortPref {
  $stamp = $null
  try {
    if (Test-Path -LiteralPath $script:WgcfPortPrefFile) {
      $stamp = (Get-Item -LiteralPath $script:WgcfPortPrefFile).LastWriteTimeUtc.Ticks
    }
  } catch {}
  if ($script:WgcfPortPrefCache -and $script:WgcfPortPrefCache.Stamp -eq $stamp) {
    return @($script:WgcfPortPrefCache.Ports)
  }
  $out = @()
  if ($null -ne $stamp) {
    try {
      $j = Get-Content -LiteralPath $script:WgcfPortPrefFile -Raw -ErrorAction Stop | ConvertFrom-Json
      $seen = @{}
      foreach ($p in @($j.ports)) {
        $v = 0
        if (-not [int]::TryParse([string]$p, [ref]$v)) { continue }
        if ($v -lt 1 -or $v -gt 65535) { continue }
        if ($seen.ContainsKey($v)) { continue }
        $seen[$v] = $true
        $out += [int]$v
        if ($out.Count -ge 64) { break }
      }
    } catch { $out = @() }
  }
  $script:WgcfPortPrefCache = @{ Stamp = $stamp; Ports = @($out) }
  return @($out)
}

# Probe/rotation endpoint order: proven ports first, then the built-in defaults.
# It never shrinks below the defaults, so a ports.json that was right on one
# network cannot strand the pool on a network where that port went dark.
function Get-WgcfProbePortOrder {
  param([int[]]$Ports)
  if ($Ports -and @($Ports).Count -gt 0) { return @($Ports) }
  $out = New-Object System.Collections.ArrayList
  $seen = @{}
  foreach ($p in @(Read-WgcfPortPref) + @($script:WgcfDefaultPorts)) {
    $v = [int]$p
    if ($seen.ContainsKey($v)) { continue }
    $seen[$v] = $true
    [void]$out.Add($v)
  }
  return @($out)
}

function Save-WgcfPortPref {
  param([int[]]$Ports, [string]$Source = 'scan')
  if (-not $Ports -or @($Ports).Count -eq 0) { return $false }
  if (-not (Test-Path $wgcfDir)) { return $false }
  try {
    $clean = @()
    $seen = @{}
    foreach ($p in @($Ports)) {
      $v = [int]$p
      if ($v -lt 1 -or $v -gt 65535) { continue }
      if ($seen.ContainsKey($v)) { continue }
      $seen[$v] = $true
      $clean += $v
    }
    if ($clean.Count -eq 0) { return $false }
    $o = [ordered]@{
      ts     = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      source = [string]$Source
      ports  = @($clean)
    }
    $tmp = "$script:WgcfPortPrefFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:WgcfPortPrefFile -Force
    $script:WgcfPortPrefCache = $null
    return $true
  } catch { return $false }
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
    $tmp = "$wgcfThrottleFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding ASCII
    Move-Item -LiteralPath $tmp -Destination $wgcfThrottleFile -Force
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
  if (Test-WgcfUseRequestPending) {
    Write-Info 'rotated register: a forced pick is pending - not registering'
    return $false
  }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'register')) {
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
      $ws = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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
      # Give the wire back the moment the operator picks an account: the picker
      # is the interactive path and must never wait for a whole refill round.
      if (Test-WgcfUseRequestPending) {
        Write-Warn ("rotated register: a forced pick is pending - stopping after {0} slot(s)" -f $okCount)
        break
      }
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
    # Unless a forced pick landed while we were registering: then the pick owns
    # the wire and restoring the old account would tear it down.
    $restored = $false
    $stateNow = Read-WgcfState
    $pickLanded = (Test-WgcfUseRequestPending) -or ([string]$stateNow.active -and [string]$stateNow.active -ne [string]$priorName)
    if ($pickLanded) {
      Write-Info 'registration: a forced pick took the wire - leaving it active'
      $restored = $true
    } elseif ($priorName -and (Test-Path -LiteralPath $priorProf)) {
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
  $lockInfo = Get-WgcfTunnelLockInfo
  if ($lockInfo) {
    $who = if ($lockInfo.Known -and $lockInfo.Label) { $lockInfo.Label } elseif ($lockInfo.Known) { ('pid {0}' -f $lockInfo.Pid) } else { 'another process' }
    $for = if ($lockInfo.AgeSec -ge 0) { ' for {0}m{1:00}s' -f [int]($lockInfo.AgeSec / 60), [int]($lockInfo.AgeSec % 60) } else { '' }
    $lc = if ($lockInfo.AgeSec -ge 480) { 'Red' } elseif ($lockInfo.AgeSec -ge 300) { 'DarkYellow' } else { 'DarkGray' }
    Write-Host ("tunnel lock: held by {0}{1} (another tunnel change will wait or yield)" -f $who, $for) -ForegroundColor $lc
  }
  $attemptMap = Get-AccountAttemptMap
  $epochMap = Get-AccountEpochMap
  $cleanItems = @(Get-WgcfCleanInventory)
  $cleanPrefix = @{}
  foreach ($ci in $cleanItems) { $cleanPrefix[[string]$ci.Name] = [string]$ci.Prefix }
  $cleanInv = @($cleanItems | ForEach-Object { [string]$_.Name })
  $cleanShown = @($cleanInv | Sort-Object { Get-AccountIndex $_ } | Select-Object -First 24)
  $cleanSuffix = if ($cleanInv.Count -gt $cleanShown.Count) { ', ...' } else { '' }
  $invColor = 'DarkGreen'
  if ($cleanInv.Count -le [int]$script:InventoryLowWater) { $invColor = 'Yellow' }
  elseif ($cleanInv.Count -lt [int]$script:InventoryTarget) { $invColor = 'DarkYellow' }
  $invPolicy = if ($script:ReactiveRotationOnly) { '  reactive: no spare' } else { '' }
  Write-Host ("clean inventory (fresh {0}m): {1}/{2} (low {3}){4}{5}" -f [int]($script:AuditFreshnessSec / 60), $cleanInv.Count, $script:InventoryTarget, $script:InventoryLowWater, $(if ($cleanShown.Count) { '  ' + ($cleanShown -join ', ') + $cleanSuffix } else { '' }), $invPolicy) -ForegroundColor $invColor
  $refillDebt = Read-WgcfRefillDebt
  if ($refillDebt -gt 0) {
    Write-Host ("refill debt: {0} replacement(s) owed (pool ceiling {1})" -f $refillDebt, $script:InventoryMax) -ForegroundColor Yellow
  }
  $backoff = Read-WgcfProbeBackoff
  if ([int64]$backoff.Until -gt $now) {
    $leftMin = [int][Math]::Max(1, [Math]::Ceiling(([int64]$backoff.Until - $now) / 60.0))
    Write-Host ("probe path: DOWN - WARP WireGuard endpoint unreachable (check outbound UDP 2408); auto-refill paused ~{0}m" -f $leftMin) -ForegroundColor Red
  } elseif (Test-WgcfProbePathDown) {
    Write-Host 'probe path: last sweep saw every account NET - check outbound UDP 2408 if this persists' -ForegroundColor Yellow
  }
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
# the peer port moves. 988 sits second because it is the one port beyond the
# four classics that answered a raw WARP handshake on a network where the
# classics were silent; the order is a prior, not a guarantee.
$script:WgcfDefaultPorts = @(2408, 988, 1701, 4500, 500)
# Full WARP UDP port catalog (warp-plus endpoint list). Only wgcf-scan-ports
# sweeps the whole set; probe and rotation stay on the short order above so one
# NET test stays bounded.
$script:WgcfWarpPorts = @(500, 854, 859, 864, 878, 880, 890, 891, 894, 903, 908, 928, 934, 939, 942, 943, 945, 946, 955, 968, 987, 988, 1002, 1010, 1014, 1018, 1070, 1074, 1180, 1387, 1701, 1843, 2371, 2408, 2506, 3138, 3476, 3581, 3854, 4177, 4198, 4233, 4500, 5279, 5956, 7103, 7152, 7156, 7281, 7559, 8319, 8742, 8854, 8886)
# Ports proven to carry traffic on this network, written by wgcf-scan-ports and
# read by every probe/rotation endpoint choice.
$script:WgcfPortPrefFile = Join-Path $wgcfDir 'ports.json'
$script:WgcfPortPrefCache = $null
$script:NetRetryAttempts = 3       # attempts per account before reporting NET (ports cycle on retry)
$script:BurnCooldownSec = 600      # skip an account burned within the last 10 min
$script:BurnRetentionSec = 86400   # burns.log keeps one day; a longer cooldown is meaningless
$script:QuarantineSec   = 21600    # skip an account after 3 activation errors (6 h)
$script:AutoGrowOnExhaust = $true  # all candidates burned -> register fresh accounts
$script:GrowBatch = 5              # accounts registered per refill round (creation itself is unlimited)
# Inventory policy (1:1): the pool that matters is the set of accounts with a
# fresh clean 200, not the number of profile directories. The operator keeps
# exactly one verified spare while one block is on the wire; when that block
# approaches its budget the panel pre-warms (verify an existing candidate or
# register one), and every sweep purges accounts untouched past
# $script:StaleAccountSec, so unverified blocks never pile up. Account
# *creation* has no ceiling - only the stored clean inventory is capped.
$script:InventoryTarget   = 1      # one verified-clean spare kept stored (1:1 policy: the active block plus one)
$script:InventoryMax      = 50     # operator ceiling for InventoryTarget (1..50)
$script:InventoryLowWater = 0      # at or below this many clean, start registering replacements (0 = only when no spare waits)
# Reactive-only policy: keep no spare ahead of need. Rotation still grows the
# pool on demand (a rotation that runs out re-registers), but the background
# inventory sweep, autoscale and 70% pre-warm are off, so the only trigger is a
# free-usage error on the live lane.
$script:ReactiveRotationOnly = $true
$script:InventoryBatch    = 12     # accounts classified per probe round
$script:InventoryRounds   = 6      # registration rounds per sweep: enough to lift a low-water pool to target in one pass (probes get 2x that budget)
$script:PoolTarget = 1             # legacy alias (registration messages, dashboard)
$script:FreshNetRetryCap = 2       # just-registered accounts: 2 port attempts (a live peer handshakes in ~1s)
$script:DonorAttemptsPerSlot = 2   # distinct donors to try per registration slot before the direct path
# Rotated (donor-bounced) registration is slow: it installs a tunnel per donor,
# waits on the handshake/egress probe, and then has to restore the wire. The
# direct path (plain `wgcf register` + generate) needs no tunnel work and matches
# the original wireguard-only behaviour, so it is the default. Set this to $true
# (or pass `wgcf-register -Rotate`) when the host IP is being throttled and the
# donor detour is actually needed.
$script:RotatedRegisterEnabled = $false
$script:DeadAfterErrors = 3        # consecutive activation errors before an account is recycled
$script:RecycleNetStrikes = 2      # evidence-based reap: NET on 2 separate attempts
# A single NET verdict is acted on inside the sweep that produced it (rotation,
# audit, parallel check) because Wgcf-TestAccount already retried the account on
# 2+ ports before reporting NET. This counter is the circuit breaker for the one
# case that policy would be wrong: the whole probe path is down, so every account
# comes back NET and deleting them all would wipe a healthy pool. Three NETs in a
# row with no clean outcome stops deletion for the rest of the run.
$script:NetStormLimit = 3
# A 429 can be evidence about the egress /64 rather than the key. WARP hands out
# a public block per tunnel install, and some blocks answer 429 for every key
# that lands on them, while the same key gets 200 on another block. Parse
# attempts.log for /64s many distinct accounts have 429'd on with no 200 in the
# window; a draw on one of those re-rolls the same key onto a fresh block
# instead of spending a strike against the account.
$script:DeadPrefixMinAccounts = 8      # distinct accounts 429'd on one /64 before it is blacklisted
$script:DeadPrefixWindowSec   = 21600  # only 429/DPX evidence inside this window counts (6 h)
$script:DeadPrefixRerolls     = 2      # same-key re-rolls allowed when it draws a dead prefix
$script:DeadPrefixCacheSec    = 30     # per-process cache for the parsed blacklist
$script:WgcfDeadPrefixCache   = $null  # { Ts, Set } - see Get-WgcfDeadPrefixSet
$script:AuditFreshnessSec = 900    # a 200 older than this is stale inventory, not a known-clean account
# Lane-activity gate. The panel publishes the gateway's live request/stream
# counts to wgcf-accounts\lane-state.json every few seconds; a rotation reads it
# right before it tears down a healthy tunnel and drains until the lane is idle,
# so an in-flight request or open stream is never cut by the route swap. A
# stale/absent file degrades to a routed-log quiet check, which is advisory only
# (request_routed lines are written at completion, so a still-open stream is
# invisible there) - hence the conservative drain in that case.
$script:LaneStateFile      = Join-Path $wgcfDir 'lane-state.json'
$script:LaneStateFreshSec  = 8     # a lane-state older than this is not trusted
$script:WgcfDrainSec       = 30    # max seconds a rotation waits for the lane to drain
$script:WgcfDrainQuietSec  = 12    # degraded fallback: routed-log quiet required before a blind flip
# Exhaustion refill. Every account the pool actually loses is replaced, and a
# real quota burn (429) is over-replaced so the pool grows a buffer: one burn
# adds +2 (net +1), a merely dead/unreachable block adds +1 (net 0). The debt
# is a small durable ledger (wgcf-accounts\refill-debt.json) so a rotation that
# dies mid-run, or a deletion rediscovered by the reap, is still settled by the
# next rotation or the panel's autoscale. Growth stops at InventoryMax.
$script:RefillOnExhaust    = $true
$script:RefillBurnWeight   = 2     # +2 per confirmed 429 quota burn (net +1)
$script:RefillDeadWeight   = 1     # +1 per unreachable/activation-dead account (net 0)
$script:RefillMaxPerRun    = 12    # cap registrations one rotation will spend on debt
$script:RefillDebtFile     = Join-Path $wgcfDir 'refill-debt.json'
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
$script:RotationPreScanBatch = 8   # accounts probed in parallel via userspace wireproxy before a rotation scan (0 disables)
$script:RescanIntervalSec = 180    # re-verify the next 8 stored clean accounts every 3 min (GUI timer)
$script:RescanBatch = 8            # clean accounts re-probed per rescan tick (two 4-wide waves; 0 = all)
$script:VerifiedCleanWindow = 5    # auto-selection only considers this many freshest verified-clean accounts
# An all-NET sweep is ambiguous: the verified blocks may have gone dark, or the
# wireproxy probe path may be down. A control probe of one trusted, non-active
# account resolves it; when no control account is left, this many consecutive
# all-NET sweeps over the same names is enough to conclude the blocks are dead.
$script:ProbeStormStreak = 3
$script:ProbeStormFile = Join-Path $wgcfDir 'probe-net-streak.json'
# The last sweep records whether the probe path itself carried traffic. A NET
# streak is only evidence of a dead block when the path was healthy at the time;
# during an outage the same streak says nothing. This file makes that health
# durable across processes, so a reap-before-probe pass cannot act on a stale
# streak left by a broken probe run.
$script:ProbeHealthSec = 1800
$script:ProbeHealthFile = Join-Path $wgcfDir 'probe-health.json'
# A sweep where every account returns NET and no control account answers is not
# evidence about the pool: the WARP WireGuard endpoint itself did not carry
# traffic. Re-probing on the 120s refill cadence only rewrites the same verdict
# and hides the real fault, so back the automatic probe path off for this long
# after such a verdict. A manual `wgcf-inventory`/`wgcf-parallel` still probes
# immediately (the operator asked for it explicitly).
$script:EndpointBackoffSec = 600
$script:ProbeBackoffFile = Join-Path $wgcfDir 'probe-backoff.json'
$script:WireproxySha256 = 'b176b561fd8bf15d828fcab484cfd5b4fb941cb9f61807901ca64b955af27e1f'
$script:WireproxyCandidates = @(
  (Join-Path $env:LOCALAPPDATA 'oc-unlimited\bin\wireproxy.exe'),
  (Join-Path $env:LOCALAPPDATA 'opencode-infinite\bin\wireproxy.exe')
)
$script:WgcfDeadDir = Join-Path $env:LOCALAPPDATA 'oc-unlimited\wgcf-accounts-dead'
$script:WgcfMutexName = 'Local\OCUnlimitedWgcfTunnel'
# One inventory sweep at a time. The panel scheduler and a manual run can both
# notice a thin clean set within the same minute; without this they would each
# register a batch, which Cloudflare throttles and the pool does not need.
$script:InventoryMutexName = 'Local\OCUnlimitedInventory'
# The exhaustion-debt ledger is a cross-process read-modify-write (rotation, the
# reap and the inventory sweep all book obligations). A dedicated mutex keeps
# those updates atomic without nesting under the inventory or tunnel locks, so a
# rotation booking a deletion can never deadlock against a running sweep.
$script:RefillDebtMutexName = 'Local\OCUnlimitedRefillDebt'
# attempts.log is appended to and occasionally trimmed by rotation, the panel
# rescan, the audit and a manual pick. A cross-process mutex makes append+trim
# one atomic step, so a concurrent writer cannot lose the row it just wrote or
# read a half-rewritten file.
$script:AttemptLogMutexName = 'Local\OCUnlimitedAttemptLog'
# burns.log is appended to and trimmed by rotation, the reap and the audit. Same
# discipline as attempts.log: one cross-process critical section for append+trim
# and a unique staging file, so concurrent burns cannot drop a row or expose a
# half-written file to a reader.
$script:BurnLogMutexName = 'Local\OCUnlimitedBurnLog'
# A forced pick's marker is honored for this long. Defined once and used by the
# helper and by every inline audit yield check, so the window cannot drift.
$script:UseRequestTtlSec = 180
$script:WgcfLock = $null
$script:WgcfLockDepth = 0
$script:WgcfLockOwnerFile = Join-Path $wgcfDir 'tunnel-lock.owner'

# One writer at a time may install or remove the shared wgcf tunnel. Rotation,
# cleanup, the WARP route supervisor and every nested growth path use this name,
# so a route flip can never mistake a rotation's teardown for a dead tunnel.
# Local\ keeps it inside the interactive session, which is where the elevated
# panel and supervisor run.
#
# Reentrant by design. A rotation that hits the end of the pool calls
# Auto-ScaleWarpPool -> Repair-WgcfInventory -> Wgcf-RegisterRotated while it
# still holds the wire. A .NET mutex is recursive per thread, but opening a
# second handle would overwrite the bookkeeping handle and leave one acquire
# count unreleased for the life of the process (and leak the first handle). The
# depth counter keeps exactly one handle and one release per outermost acquire.
# `-Label` names the holder in `tunnel-lock.owner` so `wgcf-list` can show who
# has the wire and for how long; the named mutex stays the source of truth, so a
# leftover file from a crashed run is ignored.
function Enter-WgcfTunnelLock {
  param([int]$TimeoutMs = 0, [string]$Label = '', [switch]$Quiet)
  if ($script:WgcfLockDepth -gt 0 -and $script:WgcfLock) {
    $script:WgcfLockDepth++
    return $true
  }
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $script:WgcfMutexName)
    $got = $false
    $slice = 250
    $waited = 0
    while ($true) {
      $budget = if ($TimeoutMs -le 0) { 0 } else { [Math]::Min($slice, [Math]::Max(0, $TimeoutMs - $waited)) }
      try { $got = $m.WaitOne($budget) }
      catch [System.Threading.AbandonedMutexException] { $got = $true }
      if ($got) { break }
      if ($TimeoutMs -le 0 -or $waited -ge $TimeoutMs) { break }
      $waited += $slice
      # A long wait that prints nothing looks like a freeze. Say what it is.
      if (-not $Quiet -and ($waited % 5000) -eq 0) {
        $who = if ($Label) { " ($Label)" } else { '' }
        Write-Info ("waiting for the wgcf tunnel lock{0} - {1}s" -f $who, [int]($waited / 1000))
      }
    }
    if ($got) {
      $script:WgcfLock = $m
      $script:WgcfLockDepth = 1
      try {
        $o = [pscustomobject]@{
          ts    = [DateTimeOffset]::Now.ToUnixTimeSeconds()
          pid   = $PID
          label = [string]$Label
          name  = $script:WgcfMutexName
        }
        Set-Content -LiteralPath $script:WgcfLockOwnerFile -Value ($o | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction SilentlyContinue
      } catch {}
      return $true
    }
  } catch {}
  if ($m) { try { $m.Dispose() } catch {} }
  return $false
}

function Exit-WgcfTunnelLock {
  if ($script:WgcfLockDepth -gt 1) { $script:WgcfLockDepth--; return }
  if ($script:WgcfLock) {
    try { [void]$script:WgcfLock.ReleaseMutex() } catch {}
    try { $script:WgcfLock.Dispose() } catch {}
    $script:WgcfLock = $null
  }
  $script:WgcfLockDepth = 0
  # Only the process that wrote the file clears it; a failed parse is cleared
  # too so a truncated file cannot survive a crash forever.
  try {
    if (Test-Path -LiteralPath $script:WgcfLockOwnerFile) {
      $o = $null
      try { $o = (Get-Content -LiteralPath $script:WgcfLockOwnerFile -Raw -ErrorAction SilentlyContinue) | ConvertFrom-Json } catch {}
      if (-not $o -or ([int]$o.pid -eq $PID)) {
        Remove-Item -LiteralPath $script:WgcfLockOwnerFile -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}
}

function Test-WgcfTunnelLockHeld {
  # True only when another process currently owns the wire. If this process
  # already holds it (reentrant depth), a zero-wait acquire would succeed, so the
  # answer from here is "not held by someone else".
  if ($script:WgcfLockDepth -gt 0) { return $false }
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

# Who has the wire right now (best effort). The mutex is authoritative: when
# nobody holds it a leftover owner file is stale and ignored, so a crashed run
# cannot make the pool look permanently busy.
function Get-WgcfTunnelLockInfo {
  if (-not (Test-WgcfTunnelLockHeld)) { return $null }
  $o = $null
  try {
    if (Test-Path -LiteralPath $script:WgcfLockOwnerFile) {
      $raw = Get-Content -LiteralPath $script:WgcfLockOwnerFile -Raw -ErrorAction SilentlyContinue
      if ($raw) { $o = $raw | ConvertFrom-Json }
    }
  } catch {}
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($o) {
    return [pscustomobject]@{ Pid = [int]$o.pid; Label = [string]$o.label; AgeSec = [int64]($now - [int64]$o.ts); Known = $true }
  }
  return [pscustomobject]@{ Pid = 0; Label = ''; AgeSec = [int64]-1; Known = $false }
}

# Read the panel-published lane state (gateway active_requests/active_streams).
# Known is only true when the file is fresh AND the panel could actually read the
# monitor; a stale file or ok=false means "unknown", never "idle".
function Read-LaneState {
  $r = [pscustomobject]@{ Known = $false; Requests = 0; Streams = 0; AgeSec = [int64]::MaxValue }
  try {
    if (-not (Test-Path -LiteralPath $script:LaneStateFile)) { return $r }
    $j = Get-Content -LiteralPath $script:LaneStateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $r.AgeSec = [int64]($now - [int64]$j.ts)
    if ($r.AgeSec -ge 0 -and $r.AgeSec -le [int]$script:LaneStateFreshSec -and [bool]$j.ok) {
      $r.Known = $true
      $r.Requests = [int]$j.requests
      $r.Streams = [int]$j.streams
    }
  } catch {}
  return $r
}

# Seconds since the last routed request (any lane) in the gateway log, or a large
# number when it has none. request_routed lines are written at completion, so this
# cannot see a still-open stream - it is only the degraded fallback for a blind
# panel (CLI-only run).
function Get-RoutedQuietSeconds {
  $last = [int64]0
  $hasLog = Test-Path -LiteralPath $logFile
  try {
    if ($hasLog) {
      foreach ($ln in (Get-Content -LiteralPath $logFile -Tail 5000 -ErrorAction SilentlyContinue)) {
        if ($ln -notmatch '"event":"request_routed"') { continue }
        if ($ln -notmatch '"time":"([^"]+)"') { continue }
        $t = [int64]0
        try { $t = [DateTimeOffset]::Parse($Matches[1]).ToUnixTimeSeconds() } catch { continue }
        if ($t -gt $last) { $last = $t }
      }
    }
  } catch {}
  if ($last -le 0) {
    # A present, non-empty log with no routed line in its tail is NOT evidence
    # of quiet - the lines may simply have scrolled past. Report busy so a
    # rotation cannot proceed into a live lane. Only a missing/empty log means
    # "no traffic has ever been routed", which is safe to treat as idle.
    $bytes = 0
    if ($hasLog) { try { $bytes = (Get-Item -LiteralPath $logFile -ErrorAction SilentlyContinue).Length } catch {} }
    if ($bytes -gt 0) { return [int64]0 }
    return [int64]86400
  }
  return ([int64]([DateTimeOffset]::Now.ToUnixTimeSeconds() - $last))
}

# Block until the gateway lane is idle for two consecutive samples (no requests,
# no open streams), or the timeout elapses. -AllowSingleRequest lets a reactive
# rotation move while the one request that just hit a 429 is still counted.
# Returns 'idle' or 'busy'. When the panel's lane-state is unavailable it falls
# back to routed-log quiet so a CLI-only run still rotates.
# A direct `opencode` client never crosses the gateway, so the gateway monitor
# cannot see its in-flight turn. Read the session DB read-only and treat an
# unfinished assistant row (or a queued user turn) on the direct provider as a
# busy lane. A tunnel swap while that turn is streaming is what produces the
# ECONNRESET the user sees.
function Test-DirectSessionBusy {
  param([object[]]$Activity, [int64]$NowMs = 0, [int]$MaxAgeSec = 900)
  if ($NowMs -le 0) { $NowMs = [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }
  $windowMs = [int64]([Math]::Max(1, $MaxAgeSec) * 1000)
  $toI64 = { param($v) if ($null -eq $v -or $v -is [array]) { [int64]0 } else { [int64]$v } }
  foreach ($r in @($Activity)) {
    if (-not $r) { continue }
    if ((& $toI64 $r.time_archived) -gt 0) { continue }
    if ($null -ne $r.parent_id -and [string]$r.parent_id) { continue }
    if ([string]$r.assistant_provider -ne 'opencode') { continue }
    $age = [int64]$NowMs - (& $toI64 $r.newest_time)
    if ($age -lt 0 -or $age -gt $windowMs) { continue }
    if ([string]$r.newest_type -eq 'user') { return $true }
    if ([string]$r.newest_type -eq 'assistant' -and -not [bool]$r.assistant_completed) { return $true }
  }
  return $false
}

function Test-DirectCliBusy {
  param([string]$DbPath = '', [int]$MaxAgeSec = 900)
  if (-not $DbPath) { $DbPath = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db' }
  if (-not (Test-Path -LiteralPath $DbPath)) { return $false }
  $py = Get-Command python -ErrorAction SilentlyContinue
  if (-not $py) { return $false }
  $helper = Join-Path $PSScriptRoot 'tools\direct-cli-busy.py'
  if (-not (Test-Path -LiteralPath $helper)) { return $false }
  $sinceMs = [int64]([DateTimeOffset]::Now.AddSeconds(-[Math]::Max(1, $MaxAgeSec)).ToUnixTimeMilliseconds())
  $out = (& $py.Source $helper $DbPath $sinceMs 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or -not $out) { return $true }
  try {
    # PS 5.1 pipes a JSON array through ConvertFrom-Json as one nested array;
    # -InputObject keeps the rows flat.
    $rows = @(ConvertFrom-Json -InputObject $out)
  } catch { return $true }
  return (Test-DirectSessionBusy -Activity $rows -MaxAgeSec $MaxAgeSec)
}
function Wait-LaneIdle {
  param([int]$TimeoutSec = 30, [switch]$AllowSingleRequest, [switch]$SkipDirectCheck)
  $deadline = (Get-Date).AddSeconds([Math]::Max(0, $TimeoutSec))
  $confirm = 0
  $waited = 0
  $directBusy = $false
  $directCheckedAt = [int64]0
  while ($true) {
    $tickNow = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    if (-not $SkipDirectCheck -and ($tickNow - $directCheckedAt) -ge 3) {
      $directCheckedAt = $tickNow
      $directBusy = Test-DirectCliBusy
    }
    $s = Read-LaneState
    if ($s.Known) {
      $reqOk = if ($AllowSingleRequest) { [int]$s.Requests -le 1 } else { [int]$s.Requests -eq 0 }
      if ($reqOk -and [int]$s.Streams -eq 0 -and -not $directBusy) { $confirm++ } else { $confirm = 0 }
      if ($confirm -ge 2) { return 'idle' }
    } elseif ((Get-RoutedQuietSeconds) -ge [int]$script:WgcfDrainQuietSec -and -not $directBusy) {
      return 'idle'
    } else {
      $confirm = 0
    }
    if ((Get-Date) -ge $deadline) {
      # A busy gateway can be drained best-effort, but a live direct CLI turn
      # cannot be cut at all - report it distinctly so even a forced rotation
      # defers instead of swapping the tunnel mid-stream.
      if ($directBusy) { return 'direct-busy' }
      break
    }
    if ($waited -gt 0 -and ($waited % 5) -eq 0) {
      $d = if ($s.Known) { 'reqs={0} streams={1}' -f $s.Requests, $s.Streams } else { 'lane-state unknown' }
      if ($directBusy) { $d += ', direct=busy' } else { $d += ', direct=idle' }
      Write-Info ('drain: waiting for lane idle ({0}) - {1}s' -f $d, $waited)
    }
    Start-Sleep -Milliseconds 1000
    $waited++
  }
  return 'busy'
}

# The gateway dashboard stores only an argon2 hash of the password, so the panel
# cannot derive it from config.json. Keep the plaintext out of the repo/OneDrive:
# a local file under LOCALAPPDATA, exported as OC_UNLIMITED_WEBUI_PASSWORD so the
# autostart panel and any child inherits it.
$webUiSecretFile = Join-Path $env:LOCALAPPDATA 'oc-unlimited\webui-password'

function Get-WebUiPasswordState {
  $fromEnv = [bool]$env:OC_UNLIMITED_WEBUI_PASSWORD
  $fromFile = Test-Path -LiteralPath $webUiSecretFile
  return [pscustomobject]@{ Env = $fromEnv; File = $fromFile; Path = $webUiSecretFile }
}

function Set-WebUiPassword([string]$Value) {
  if (-not $Value) { Write-Err 'usage: oc2api.ps1 webui-password <password>'; return $false }
  try {
    $dir = Split-Path -Parent $webUiSecretFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($webUiSecretFile, $Value, (New-Object Text.UTF8Encoding($false)))
    # Lock the file to the current user so it is not world-readable.
    try {
      $acl = Get-Acl -LiteralPath $webUiSecretFile
      $acl.SetAccessRuleProtection($true, $false)
      $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
      $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')
      $acl.SetAccessRule($rule)
      Set-Acl -LiteralPath $webUiSecretFile -AclObject $acl
    } catch {}
    $env:OC_UNLIMITED_WEBUI_PASSWORD = $Value
    Write-Ok ('webui password stored at {0} (current user ACL)' -f $webUiSecretFile)
    Write-Info 'restart the panel to pick it up in that process'
    return $true
  } catch {
    Write-Err ('could not store the webui password: ' + $_.Exception.Message)
    return $false
  }
}

# A forced pick (`wgcf-use`, the panel picker) drops this marker before it waits
# for the tunnel lock. Long runners (rotation, donor registration, an inventory
# sweep) check it between accounts and hand the wire over instead of making the
# operator wait minutes for a clean block they can already see in the list.
# Timestamped and self-expiring so a pick that fails to start leaves nothing
# behind that could wedge the next sweep.
function New-WgcfUseRequest {
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    Set-Content -LiteralPath $wgcfUseRequestFile -Value ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Encoding ASCII
  } catch {}
}

function Clear-WgcfUseRequest {
  try { Remove-Item -LiteralPath $wgcfUseRequestFile -Force -ErrorAction SilentlyContinue } catch {}
}

function Test-WgcfUseRequestPending {
  param([int]$MaxAgeSec = 0)
  if ($MaxAgeSec -le 0) { $MaxAgeSec = [int]$script:UseRequestTtlSec }
  if (-not (Test-Path -LiteralPath $wgcfUseRequestFile)) { return $false }
  $raw = Get-Content -LiteralPath $wgcfUseRequestFile -Raw -ErrorAction SilentlyContinue
  $ts = [int64]0
  if (-not [int64]::TryParse(([string]$raw).Trim(), [ref]$ts)) { return $false }
  return ((([DateTimeOffset]::Now.ToUnixTimeSeconds()) - $ts) -lt $MaxAgeSec)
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
    $st = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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

# A trace ip= line answers only "something carried this request". While a tunnel
# install races the host/WARP route it can be the host egress leaking through
# while the account is still dead (live case: hs=none rx=0 but a non-empty ip=).
# Activation success therefore requires the account tunnel to own the wire: the
# service is up, the peer handshaked recently, and the interface received bytes.
# A dead tunnel fails all three even when curl still prints an ip=.
function Test-WgcfTunnelEgress {
  param([string]$Ip, [string]$Method = '', [int]$MaxHandshakeAgeSec = 300)
  if (-not $Ip) { return $false }
  $mode = if ($Method) { $Method } else { Get-WgcfActivationMode }
  if ($mode -eq 'wireguard') {
    if ((Get-WgcfTunnelServiceStatus) -ne 'Running') { return $false }
  } elseif ($mode -eq 'wg-quick') {
    if (-not (Test-WgcfTunnelActive 'wg-quick')) { return $false }
  } else {
    return $false
  }
  $age = Get-WgcfHandshakeAge
  if ($null -eq $age -or $age -lt 0 -or $age -gt $MaxHandshakeAgeSec) { return $false }
  $rx = Get-WgcfTunnelRxBytes
  if ($null -eq $rx -or $rx -le 0) { return $false }
  return $true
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
    Write-Warn 'config.json has warp.enabled=true but WireGuardTunnel$wgcf-active is Running (gateway may fail to init its own WARP). Starting anyway.'
  }
  return $true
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
    $tmp = "$wgcfStateFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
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
    $tmp = "$wgcfScanFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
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
  $st = try { (& $WarpExe --accept-tos status 2>&1 | Out-String) } catch { '' }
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
      $st = try { (& $warpExe --accept-tos status 2>&1 | Out-String) } catch { '' }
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
    $line = if ($Prefix) { "$ts`t$Account`t$Code`t$Prefix" } else { "$ts`t$Account`t$Code" }
    # The append and the 7-day trim are one cross-process critical section: two
    # sweeps writing at once must not interleave a read-modify-write rewrite and
    # drop the row either just appended. A unique temp keeps the atomic promote
    # from clobbering another writer's staging file.
    $mutex = $null
    $held = $false
    try {
      $mutex = New-Object System.Threading.Mutex($false, $script:AttemptLogMutexName)
      try { $held = $mutex.WaitOne(5000) }
      catch [System.Threading.AbandonedMutexException] { $held = $true }
    } catch { $mutex = $null; $held = $false }
    try {
      if (-not $held) { return }
      Add-Content $accountAttemptLog -Value $line -Encoding UTF8
      $cut = $ts - 604800
      $all = @(Get-Content $accountAttemptLog -ErrorAction SilentlyContinue)
      $keep = @($all | Where-Object {
        $p = $_ -split "`t"; $v = [int64]0
        $p.Count -ge 3 -and [int64]::TryParse($p[0], [ref]$v) -and $v -ge $cut
      })
      if ($keep.Count -ne $all.Count) {
        $tmp = "$accountAttemptLog.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
        Set-Content -LiteralPath $tmp -Value $keep -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $accountAttemptLog -Force
      }
    } finally {
      if ($mutex) {
        if ($held) { try { [void]$mutex.ReleaseMutex() } catch {} }
        try { $mutex.Dispose() } catch {}
      }
    }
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

# Distinct egress /64s the pool has actually been observed on (latest 200 row per
# account), not the profile Address prefixes. The quota bucket is keyed by the
# public egress /64, so two "clean" accounts behind the same /64 share one budget.
function Get-WgcfObservedPrefixes {
  $set = @{}
  foreach ($e in @(Get-WgcfCleanInventory -FreshnessSec ([int]::MaxValue))) {
    if ($e.Prefix) { $set[[string]$e.Prefix] = $true }
  }
  return @($set.Keys | Sort-Object)
}

# Egress /64s the pool has empirical proof are dead: many distinct accounts
# 429'd on the block inside the window and not one 200 ever landed on it. The
# quota bucket is keyed by the public egress /64, so a block that fails every
# key is the block's fault, not the keys'. Returns a hashtable (prefix -> $true)
# computed from attempts.log, cached per process for a few seconds so a wave of
# parallel probes does not re-read the log once per account.
function Get-WgcfDeadPrefixSet {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:WgcfDeadPrefixCache -and (($now - [int64]$script:WgcfDeadPrefixCache.Ts) -lt [int64]$script:DeadPrefixCacheSec)) {
    return $script:WgcfDeadPrefixCache.Set
  }
  $accounts = @{}
  $clean = @{}
  if (Test-Path $accountAttemptLog) {
    foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      if ($p.Count -lt 4) { continue }
      if (-not $p[1]) { continue }
      $ts = [int64]0
      if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
      if (($now - $ts) -gt [int64]$script:DeadPrefixWindowSec) { continue }
      $pfx = [string]$p[3]
      if (-not $pfx) { continue }
      if ($p[2] -eq '200') { $clean[$pfx] = $true; continue }
      if ($p[2] -eq '429' -or $p[2] -eq 'DPX') {
        if (-not $accounts.ContainsKey($pfx)) { $accounts[$pfx] = @{} }
        $accounts[$pfx][[string]$p[1]] = $true
      }
    }
  }
  $set = @{}
  foreach ($pfx in @($accounts.Keys)) {
    if ($clean.ContainsKey($pfx)) { continue }
    if ($accounts[$pfx].Count -ge [int]$script:DeadPrefixMinAccounts) { $set[[string]$pfx] = $true }
  }
  $script:WgcfDeadPrefixCache = @{ Ts = $now; Set = $set }
  return $set
}

function Test-WgcfDeadPrefix([string]$Prefix) {
  if (-not $Prefix) { return $false }
  $set = Get-WgcfDeadPrefixSet
  return [bool]$set.ContainsKey([string]$Prefix)
}

# Accounts whose most recent identity-aware attempt inside the dead-prefix window
# is DPX. A DPX is the block's fault, so the account is never burned or reaped -
# but a wgcf profile owns a fixed /64, so re-probing the same key cannot succeed
# until that block heals. Parallel checks skip these; otherwise the inventory
# sweep re-tests the same dead block up to maxProbes times per pass for nothing.
function Get-WgcfDpxAccountSet {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $set = @{}
  if (-not (Test-Path $accountAttemptLog)) { return $set }
  $epochs = Get-AccountEpochMap
  $latest = @{}
  foreach ($line in Get-Content $accountAttemptLog -ErrorAction SilentlyContinue) {
    $p = $line -split "`t"
    if ($p.Count -lt 3) { continue }
    $acct = [string]$p[1]
    if (-not $epochs.ContainsKey($acct)) { continue }
    $ts = [int64]0
    if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
    if ($ts -lt [int64]$epochs[$acct]) { continue }
    if (($now - $ts) -gt [int64]$script:DeadPrefixWindowSec) { continue }
    if (-not $latest.ContainsKey($acct) -or $ts -ge [int64]$latest[$acct].Ts) {
      $latest[$acct] = @{ Ts = $ts; Code = [string]$p[2] }
    }
  }
  foreach ($k in @($latest.Keys)) {
    if ($latest[$k].Code -eq 'DPX') { $set[[string]$k] = $true }
  }
  return $set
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
    $tmp = "$wgcfUseResultFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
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
    if ($p[2] -eq 'NET') { $n++ }
    elseif ($p[2] -eq 'SUSPECT' -or $p[2] -eq 'DPX') { continue }
    else { $n = 0 }
  }
  return $n
}

# Consecutive 429 attempts for one account. A 429 is evidence about the egress
# /64 the key landed on, not about the key: WARP hands out the public block per
# session and the same key alternates 200/429 across sessions. The pool cools a
# single 429 and only recycles after two in a row, symmetric with the NET
# two-strike reaper.
function Get-Wgcf429Streak {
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
    if ($p[2] -eq '429') { $n++ }
    elseif ($p[2] -eq 'SUSPECT' -or $p[2] -eq 'DPX') { continue }
    else { $n = 0 }
  }
  return $n
}

# ---- exhaustion refill ledger ---------------------------------------------
# A durable count of replacements the pool owes because accounts were actually
# removed. It is deliberately small (a JSON {debt,updated}) so a crash between
# deleting a burned account and registering its replacement cannot lose the
# obligation. Weights: a confirmed 429 burn is +2 (the pool grows a buffer), an
# unreachable/activation-dead block is +1 (pure replacement). Growth is always
# clamped to InventoryMax at consume time.
function Read-WgcfRefillDebt {
  $d = [int64]0
  try {
    if (Test-Path -LiteralPath $script:RefillDebtFile) {
      $j = Get-Content -LiteralPath $script:RefillDebtFile -Raw -ErrorAction Stop | ConvertFrom-Json
      if ($null -ne $j.debt) { $d = [int64]$j.debt }
    }
  } catch {}
  if ($d -lt 0) { $d = 0 }
  $cap = [int64]([Math]::Max(1, [int]$script:InventoryMax) * 2)
  if ($d -gt $cap) { $d = $cap }
  return $d
}

function Write-WgcfRefillDebt([int64]$Debt) {
  try {
    $dir = Split-Path -Parent $script:RefillDebtFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $o = [pscustomobject]@{ debt = [int64][Math]::Max(0, $Debt); updated = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
    # A unique temp name keeps two writers that ever race (mutex timed out) from
    # clobbering each other's staging file; the final move is still atomic.
    $tmp = "$script:RefillDebtFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding ASCII -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $script:RefillDebtFile -Force -ErrorAction Stop
  } catch {}
}

function Add-WgcfRefillDebt {
  param([int]$Count = 0, [string]$Reason = '')
  if (-not $script:RefillOnExhaust -or $Count -le 0) { return }
  # Rotation, the reap and the inventory sweep all book obligations, so this
  # read-modify-write must be atomic across processes. A dedicated ledger mutex
  # (never the inventory or tunnel lock) keeps it from nesting inside a lock a
  # sweep already holds, which would deadlock a rotation booking a deletion.
  $mutex = $null
  $held = $false
  try {
    $mutex = New-Object System.Threading.Mutex($false, $script:RefillDebtMutexName)
    try { $held = $mutex.WaitOne(5000) }
    catch [System.Threading.AbandonedMutexException] { $held = $true }
  } catch { $mutex = $null; $held = $false }
  try {
    if (-not $held) { return }
    $before = Read-WgcfRefillDebt
    $after = $before + [int64]$Count
    Write-WgcfRefillDebt $after
  } finally {
    if ($mutex) {
      if ($held) { try { [void]$mutex.ReleaseMutex() } catch {} }
      try { $mutex.Dispose() } catch {}
    }
  }
  $cap = [int64]([Math]::Max(1, [int]$script:InventoryMax) * 2)
  $shown = [Math]::Min($after, $cap)
  Write-Info ("refill: +{0} debt ({1}); owed {2}" -f $Count, $Reason, $shown)
}

# Settle debt under the same ledger mutex Add-WgcfRefillDebt uses, so a rotation
# and the panel's inventory sweep settling at the same time cannot both subtract
# from a stale read and leave phantom (or negative) debt. Returns what is owed.
function Pay-WgcfRefillDebt {
  param([int]$Count = 0)
  if ($Count -le 0) { return (Read-WgcfRefillDebt) }
  $mutex = $null
  $held = $false
  try {
    $mutex = New-Object System.Threading.Mutex($false, $script:RefillDebtMutexName)
    try { $held = $mutex.WaitOne(5000) }
    catch [System.Threading.AbandonedMutexException] { $held = $true }
  } catch { $mutex = $null; $held = $false }
  try {
    # Do not subtract from a stale read when the lock timed out. Report the
    # still-owed debt instead so the caller retries rather than double-paying.
    if (-not $held) { return (Read-WgcfRefillDebt) }
    $before = Read-WgcfRefillDebt
    $left = [Math]::Max([int64]0, [int64]$before - [int64]$Count)
    Write-WgcfRefillDebt $left
    return [int64]$left
  } finally {
    if ($mutex) {
      if ($held) { try { [void]$mutex.ReleaseMutex() } catch {} }
      try { $mutex.Dispose() } catch {}
    }
  }
}

# Profiles actually on disk (a directory without a profile is work, not a slot).
function Get-WgcfProfileCount {
  if (-not (Test-Path $wgcfDir)) { return 0 }
  return [int]@(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) }).Count
}

# How many replacements a sweep should register now: the larger of the target
# deficit and the exhaustion debt, never past the ceiling or a caller's batch cap.
# Using max() (not sum) is what stops a deletion from being paid twice when it is
# both a target deficit and a ledger entry.
function Get-WgcfRefillNeed {
  param([int]$Clean = 0, [int]$Target = 0, [int64]$Debt = 0, [int]$Profiles = 0, [int]$Ceiling = 0, [int]$MaxBatch = 0)
  if ($Ceiling -le 0) { $Ceiling = [int]$script:InventoryMax }
  $room = [Math]::Max(0, [int]$Ceiling - [int]$Profiles)
  $need = [Math]::Max([Math]::Max(0, [int]$Target - [int]$Clean), [int]$Debt)
  # 1:1 policy: owed debt accelerates a due refill but never registers past the
  # stored target, so the pool cannot regrow into a pile.
  if ($Target -gt 0) { $need = [Math]::Min($need, [Math]::Max(0, [int]$Target - [int]$Clean)) }
  $need = [Math]::Min($need, $room)
  if ($MaxBatch -gt 0) { $need = [Math]::Min($need, $MaxBatch) }
  return [Math]::Max(0, $need)
}

# Settle exhaustion debt by registering replacements. Caller is normally a
# rotation (already holding the tunnel lock, after a clean block is active) or
# the inventory sweep. Donor registration flips the wire, so drain the lane first,
# then restore is handled by Wgcf-RegisterRotated from state.json. Partial
# success only consumes the debt it actually paid down.
function Invoke-WgcfRefillDebt {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$Max = 0)
  if (-not $script:RefillOnExhaust) { return 0 }
  if ($Max -le 0) { $Max = [int]$script:RefillMaxPerRun }
  $debt = Read-WgcfRefillDebt
  if ($debt -le 0) { return 0 }
  if (Test-WgcfUseRequestPending) {
    Write-Info 'refill: a forced pick is pending - leaving the debt for the next sweep'
    return 0
  }
  $mode = Get-WgcfActivationMode
  if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
    Write-Info ("refill: debt {0} held - growth needs WireGuard (mode: {1})" -f $debt, $mode)
    return 0
  }
  $profiles = Get-WgcfProfileCount
  # 1:1 policy: the settle path registers toward the stored target like every
  # other refill - debt accelerates, never inflates.
  $clean = [int]@(Get-WgcfCleanAccounts).Count
  $want = Get-WgcfRefillNeed -Clean $clean -Target ([int]$script:InventoryTarget) -Debt $debt -Profiles $profiles -Ceiling $script:InventoryMax -MaxBatch $Max
  if ($want -le 0) {
    if ($profiles -ge [int]$script:InventoryMax) {
      Write-Warn ("refill: debt {0} held - pool is at the ceiling ({1})" -f $debt, $script:InventoryMax)
    } elseif ($clean -ge [int]$script:InventoryTarget -and $debt -gt 0) {
      Write-Info ("refill: {0} owed cancelled - the 1:1 pool is at its target ({1})" -f $debt, $script:InventoryTarget)
      [void](Pay-WgcfRefillDebt -Count ([int64]$debt))
    }
    return 0
  }
  if ([int]$script:WgcfDrainSec -gt 0) { [void](Wait-LaneIdle -TimeoutSec ([int]$script:WgcfDrainSec)) }
  Write-Info ("refill: registering {0} replacement(s) for {1} owed" -f $want, $debt)
  $ok = if ($script:RotatedRegisterEnabled -and (Test-Elevated)) { Wgcf-RegisterRotated -Add $want } else { Wgcf-Register -Add $want }
  $after = Get-WgcfProfileCount
  $added = [Math]::Max(0, $after - $profiles)
  if ($added -gt 0) {
    $left = Pay-WgcfRefillDebt -Count $added
    Write-Ok ("refill: registered {0} replacement(s); {1} still owed" -f $added, $left)
    return $added
  }
  Write-Warn ("refill: registration added nothing for {0} owed (rate limited or failed) - will retry" -f $debt)
  return 0
}

# Permanently remove one account from the pool. The active account and pinned
# backups are refused. The removal is logged to recycle.log so the history of
# a recycled account is auditable even though the directory (and its keys) is
# gone. Attempt/burn rows are left in place: account indices are never reused,
# and the logs self-trim, so stale rows cannot poison a future account.
function Remove-WgcfAccount {
  param([string]$Name, [string]$Reason = '', [string]$Active = '', [int]$RefillWeight = 0)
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
    # Only a deletion that really happened books a refill obligation; a refused
    # active/pinned/last-two removal must not grow the pool.
    if ($RefillWeight -gt 0) { Add-WgcfRefillDebt -Count $RefillWeight -Reason ("recycled {0} ({1})" -f $Name, $Reason) }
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
    # A 429 is evidence about the ephemeral egress /64, not the key: the same key
    # alternates 200/429 across sessions. Reap only after two consecutive 429
    # verdicts; a single burn stays cooling so the next session can re-land it on
    # a clean block instead of wasting a registration.
    if ($burnMap.ContainsKey($d.Name) -and (Get-Wgcf429Streak $d.Name) -ge 2) {
      $ageMin = [int](($now - [int64]$burnMap[$d.Name]) / 60)
      $reason = ("burned {0}m ago" -f $ageMin)
    } elseif ($attemptMap.ContainsKey($d.Name) -and
        ([int]$attemptMap[$d.Name].Err -ge $script:DeadAfterErrors) -and
        (($now - [int64]$attemptMap[$d.Name].Last) -lt $script:QuarantineSec)) {
      $reason = 'quarantined'
    } else {
      $streak = Get-WgcfNetStreak $d.Name
      if ($streak -ge $script:RecycleNetStrikes) {
        # A fresh "path is down" verdict means the streak was accumulated while
        # probes could not carry traffic; those NETs are an outage, not a dead
        # /64. Burn/quarantine reaps above are unaffected because a 429 or an
        # activation failure is real regardless of the probe path.
        if (Test-WgcfProbePathDown) { continue }
        $reason = ("unreachable {0}x in a row" -f $streak)
      }
    }
    if (-not $reason) { continue }
    $w = if ($reason -match '^burned') { [int]$script:RefillBurnWeight } else { [int]$script:RefillDeadWeight }
    if (Remove-WgcfAccount $d.Name $reason $Active -RefillWeight $w) { $removed++ }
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
    # The append and the retention trim are one cross-process critical section,
    # and the rewrite stages to a unique temp before the atomic promote: two
    # sweeps burning at once can neither drop a just-appended row nor let a
    # reader catch a partially written file (the old in-place Set-Content did).
    $mutex = $null
    $held = $false
    try {
      $mutex = New-Object System.Threading.Mutex($false, $script:BurnLogMutexName)
      try { $held = $mutex.WaitOne(5000) }
      catch [System.Threading.AbandonedMutexException] { $held = $true }
    } catch { $mutex = $null; $held = $false }
    try {
      if (-not $held) { return }
      Add-Content $accountBurnLog -Value ("$ts`t$Account`t$Model`t$Code") -Encoding UTF8
      # keep the file small: drop anything older than the retention window
      $cut = $ts - $script:BurnRetentionSec
      $all = @(Get-Content $accountBurnLog -ErrorAction SilentlyContinue)
      $keep = @($all | Where-Object {
        $p = $_ -split "`t"
        $v = [int64]0
        $p.Count -ge 3 -and [int64]::TryParse($p[0], [ref]$v) -and $v -ge $cut
      })
      if ($keep.Count -ne $all.Count) {
        $tmp = "$accountBurnLog.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
        Set-Content -LiteralPath $tmp -Value $keep -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $accountBurnLog -Force
      }
    } finally {
      if ($mutex) {
        if ($held) { try { [void]$mutex.ReleaseMutex() } catch {} }
        try { $mutex.Dispose() } catch {}
      }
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
  $ports = @(Get-WgcfProbePortOrder)
  # An audit and a fresh grow-batch cap at 2 port attempts; rotation keeps the
  # full budget (a NET is one strike per test either way, so recycling still
  # needs two consecutive NET verdicts).
  $maxAttempts = Get-WgcfTestAttempts -Audit:$Audit -Fresh:$Fresh
  # A 429 on a block many other keys already failed on is the block's fault, not
  # this key's. Re-install the same account on the next port (a fresh block)
  # before spending a strike, bounded so a key that keeps drawing dead blocks
  # still returns to the caller. NET retries stay on their own budget.
  $rerollBudget = [Math]::Max(0, [int]$script:DeadPrefixRerolls)
  $rerolls = 0
  $netTries = 0
  $totalAttempts = $maxAttempts + $rerollBudget

  for ($attempt = 0; $attempt -lt $totalAttempts; $attempt++) {
    # A rotation can run for minutes across many accounts and port retries. The
    # start-of-sweep drain cannot see a turn the user begins halfway through, so
    # re-check right before every tunnel install. Returning BUSY (not ACT/NET)
    # keeps the account's strike history intact and lets the caller defer.
    if (Test-DirectCliBusy) {
      Write-Warn ("  ${name}: direct CLI mid-turn - deferring tunnel install")
      return [pscustomobject]@{ Code = 'BUSY'; Method = $mode }
    }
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
      # Mirror the WireGuard path: tear down any interface still bound to the
      # previous account, bring this profile up, then prove the interface
      # actually exists. `wg-quick up` can fail (elevation, a stale iface, a bad
      # conf) and used to be reported as success unconditionally, which turned
      # an activation failure into a phantom NET strike. Require both the up
      # exit code and `wg show` to agree before calling it activated.
      & wg-quick.exe down $conf *>$null 2>&1
      & wg-quick.exe up $conf *>$null 2>&1
      $upOk = ($LASTEXITCODE -eq 0)
      Start-Sleep -Seconds 3
      $ifOk = $false
      $wgExe = Get-Command wg.exe -ErrorAction SilentlyContinue
      if ($wgExe) {
        & $wgExe.Source show $script:WgcfTunnelName *>$null
        $ifOk = ($LASTEXITCODE -eq 0)
      }
      $activated = ($upOk -and $ifOk)
      if (-not $activated) { Write-Warn "  ${name}: wg-quick interface did not come up" }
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
    # An ip= from the host/WARP route is not proof the account tunnel carries
    # traffic; require a fresh handshake and bytes on the account interface.
    if ($ip -and (Test-WgcfTunnelEgress -Ip $ip -Method $mode)) { break }
    $ip = ''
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
    $netTries++
    if ($netTries -lt $maxAttempts) {
      $nextEp = Get-WgcfRetryEndpoint -PeerHost $hostPart -Attempt ($attempt + 1) -Ports $ports
      Write-Info ("  {0}: unreachable on {1} - retrying on {2} ({3}/{4})" -f $name, $endpoint, $nextEp, $netTries, $maxAttempts)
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

  # A 429 on a block the pool already knows is dead says nothing about this key.
  # Record it as DPX evidence (so the block stays blacklisted) but never as a
  # 429 strike, and re-roll the same account onto a fresh block while budget is
  # left. An exhausted budget still returns DPX, not 429, because the prefix -
  # not the key - was proven bad.
  if ($code -eq '429') {
    $deadPfx = Get-EgressPrefixFromIp $ip
    if ($deadPfx -and (Test-WgcfDeadPrefix $deadPfx)) {
      if ($rerolls -lt $rerollBudget) {
        # Record the dead-block evidence for this reroll attempt here; the
        # terminal DPX is recorded by the caller, so recording it here too would
        # duplicate the last row.
        Record-AccountAttempt $name 'DPX' $deadPfx
        $rerolls++
        Write-Warn ("  {0}: 429 on dead egress {1} - re-rolling the same key ({2}/{3})" -f $name, $deadPfx, $rerolls, $rerollBudget)
        continue
      }
      Write-Warn ("  {0}: 429 on dead egress {1} - block blamed, key kept" -f $name, $deadPfx)
      return [pscustomobject]@{ Code = 'DPX'; Method = $mode; Prefix = $deadPfx }
    }
  }

  if ($code -eq 'MODEL') {
    Write-Err ("  model '{0}' is not available to the opencode client - not a burned block" -f $Model)
    return [pscustomobject]@{ Code = 'MODEL'; Method = $mode }
  }
  Write-Warn ("  {0} on {1} - burned" -f $code, $ip)
  return [pscustomobject]@{ Code = $code; Method = $mode; Prefix = (Get-EgressPrefixFromIp $ip) }
  }

  return [pscustomobject]@{ Code = 'NET'; Method = $mode }
}

function Reset-WarpBlockWgcf {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$MaxCycles = 10, [int]$CooldownSec = -1, [switch]$Force, [switch]$Rotate)
  if (-not (Test-Wgcf)) { Write-Err 'wgcf.exe not found'; return $false }
  if (-not (Ensure-AppOnlyWarpMode)) { return $false }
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

  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'rotation')) {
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

  # Lane-drain: a healthy tunnel is about to be replaced. Wait for the gateway
  # lane to go idle so an in-flight request or open stream is not cut by the
  # route swap. A proactive rotation (-Rotate) defers and keeps the current clean
  # account if the lane stays busy; a forced rotation (wgcf-fresh / a burned
  # block) drains best-effort and then proceeds, since moving off the bad block
  # matters more than one cut.
  if ($wgcfActive) {
    $proactive = [bool]$Rotate
    $drain = Wait-LaneIdle -TimeoutSec ([int]$script:WgcfDrainSec) -AllowSingleRequest:(-not $proactive)
    if ($drain -eq 'direct-busy') {
      Write-Warn 'rotation: direct CLI mid-turn - deferring (no tunnel swap while the client is streaming)'
      return $false
    }
    if ($drain -ne 'idle') {
      if ($proactive) {
        Write-Warn 'rotation: gateway lane still busy - deferring (keeping the current clean account)'
        return $true
      }
      Write-Warn 'rotation: gateway lane still busy - proceeding (forced rotation)'
    } else {
      Write-Info 'rotation: gateway lane idle - proceeding'
    }
  }

  # A WireGuard tunnel owns the default route; warp-cli must let go first.
  # Remember whether it was connected so we can restore it if rotation fails.
  # Stop-WarpCliForTunnel waits for it to actually leave Connected; Always On
  # can bring it back, so each test re-asserts this again.
  $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  $warpWasConnected = $false
  if (Test-Path $warp) {
    $ws = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
    if ($ws -match 'Status update:\s*Connected') {
      Write-Info 'disconnecting warp-cli so the WireGuard account can take the route...'
      $warpWasConnected = Stop-WarpCliForTunnel $warp
    }
  }

  $regSw = [System.Diagnostics.Stopwatch]::StartNew()
  # Growth belongs to the clean-inventory policy (InventoryTarget), not to the
  # rotation's MaxCycles budget: topping the profile count up to MaxCycles here
  # created a second, conflicting target. A rotation now only bootstraps a truly
  # empty pool and otherwise reuses what the inventory already provisioned;
  # running out of accounts during the scan is handled by Auto-ScaleWarpPool
  # -Force below. MaxCycles=0 stays preflight-only and never grows.
  if ($MaxCycles -gt 0 -and (Get-WgcfProfileCount) -le 0) {
    Wgcf-Register -Count 1 | Out-Null
  } else {
    try { Repair-WgcfEndpoints | Out-Null } catch { }
  }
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
  $byName = @{}
  foreach ($k in @($byIndex.Keys)) { $byName[$byIndex[$k].Name] = $byIndex[$k] }
  $coolingCount = @($all | Where-Object { (& $isBurned $_) -and -not (& $isQuarantined $_) }).Count
  $quarantinedCount = @($all | Where-Object { & $isQuarantined $_ }).Count
  if ($coolingCount -gt 0) {
    Write-Info ("{0} account(s) burned within the last {1} min will be skipped while cooling" -f $coolingCount, [int]($CooldownSec / 60))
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
  $probeDown = $false
  $netRun = 0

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
    foreach ($e in @(Get-WgcfCleanInventory | Select-Object -First ([Math]::Max(1, [int]$script:VerifiedCleanWindow)))) {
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
      if ($code -eq 'BUSY') { Write-Warn 'rotation: direct CLI mid-turn - deferring'; $stop = $true; break }
      if ($code -eq '429') {
        Record-AccountBurn $preName $Model $code
        $burned[$preName] = $true
        if ((Get-Wgcf429Streak $preName) -ge 2) {
          [void](Remove-WgcfAccount $preName 'burned (quota)' $state.active -RefillWeight $script:RefillBurnWeight)
        } else {
          Write-Info ("  {0}: 429 strike 1/2 - cooling, keeping the key" -f $preName)
        }
        continue
      }
    }
  }

  # Userspace parallel pre-scan: the serial scan installs a tunnel per account
  # (~7-13s each), so a stale clean window costs minutes before a live block is
  # found. Probe a bounded set through wireproxy first - no tunnel, no route
  # change - and try only the /64s that answered 200. The real activation test
  # stays authoritative: the pre-scan never deletes or burns anything, it only
  # orders the scan.
  $prefer = New-Object System.Collections.ArrayList
  $preScanMax = [int]$script:RotationPreScanBatch
  if (-not $success -and -not $stop -and $preScanMax -gt 0 -and $byIndex.Count -gt 1) {
    $wpExe = Get-WireproxyExe
    if ($wpExe) {
      $scanCands = New-Object System.Collections.ArrayList
      foreach ($k in @($byIndex.Keys | Sort-Object)) {
        if ($scanCands.Count -ge $preScanMax) { break }
        $cd = $byIndex[$k]
        if (-not $cd) { continue }
        if ($cd.Name -eq $state.active) { continue }
        if ($tested.ContainsKey($cd.Name)) { continue }
        if ($burned.ContainsKey($cd.Name)) { continue }
        if (& $isBurned $cd) { continue }
        if (& $isQuarantined $cd) { continue }
        if (Test-WgcfAccountPinned $cd.Name $state.active) { continue }
        if (-not (Test-Path (Join-Path $cd.FullName 'wgcf-profile.conf'))) { continue }
        [void]$scanCands.Add([pscustomobject]@{ Name = $cd.Name; Dir = $cd.FullName })
      }
      if ($scanCands.Count -gt 1) {
        Write-Info ("rotation pre-scan: probing {0} account(s) via userspace wireproxy..." -f $scanCands.Count)
        $wave = @(Invoke-WgcfParallelWave -Accounts @($scanCands) -Model $Model -Wireproxy $wpExe)
        foreach ($wr in $wave) {
          if ($wr.Code -ne '200') { continue }
          if ($tested.ContainsKey([string]$wr.Name)) { continue }
          [void]$prefer.Add([string]$wr.Name)
          Record-AccountAttempt ([string]$wr.Name) '200' ([string]$wr.Prefix)
        }
        if ($prefer.Count -gt 0) {
          Write-Info ("rotation pre-scan: {0} account(s) answered 200 - activating them first" -f $prefer.Count)
        } else {
          Write-Info 'rotation pre-scan: no clean block in the batch - falling back to the serial scan'
        }
      }
    }
  }

  $preferIdx = 0
  while (-not $success -and -not $stop -and $attempts -lt $MaxCycles -and
         (($preferIdx -lt $prefer.Count) -or ($next -ge 1 -and $next -le $maxIdx))) {
    # Drain the parallel pre-scan hits before touching the cursor, so a verified
    # clean /64 is activated in one tunnel install instead of walking dead ones.
    $d = $null
    while ($preferIdx -lt $prefer.Count) {
      $pn = [string]$prefer[$preferIdx]
      $preferIdx++
      if ($tested.ContainsKey($pn)) { continue }
      if ($byName.ContainsKey($pn)) { $d = $byName[$pn]; break }
    }
    if (-not $d) {
      $idxNow = $next
      $next = $idxNow + 1
      $d = if ($byIndex.ContainsKey($idxNow)) { $byIndex[$idxNow] } else { $null }
    }
    if (-not $d) { continue }
    if ($tested.ContainsKey($d.Name)) { continue }
    # A quarantined account is dead (repeated activation errors), so recycle it.
    # A still-cooling account is not dead: one 429 is an ephemeral block draw,
    # and the two-strike rule already had the reap delete a real burn. Skipping
    # it preserves the key and lets it return after the cooldown; the pass still
    # advances and grows the pool if nothing is clean.
    if (& $isQuarantined $d) {
      Write-Info ("  {0}: quarantined - recycling" -f $d.Name)
      [void](Remove-WgcfAccount $d.Name 'quarantined' $state.active -RefillWeight $script:RefillDeadWeight)
      continue
    }
    if (& $isBurned $d) {
      $ageMin = [int]((($now - [int64]$burnMap[$d.Name])) / 60)
      Write-Info ("  {0}: cooling ({1}m since last 429) - skipping, keeping the key" -f $d.Name, $ageMin)
      continue
    }
    if (Test-WgcfUseRequestPending) {
      Write-Warn '  a forced pick is pending - stopping rotation so the pick can take the wire'
      $stop = $true
      break
    }
    $tested[$d.Name] = $true
    $attempts++
    Write-Info ("wgcf cycle {0}/{1}: testing {2}..." -f $attempts, $MaxCycles, $d.Name)
    $res = Wgcf-TestAccount $d.FullName $Model -RequireDifferentPrefix $(if ($Rotate) { $prePrefix } else { '' })
    $code = $res.Code
    $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
    Record-AccountAttempt $d.Name $code $pfx
    if ($code -ne 'NET') { $netRun = 0 }
    if ($code -eq '200') { $success = $true; break }
    if ($code -eq 'SAME') { Write-Warn ("  {0} shares the current /64 - trying another" -f $d.Name); continue }
    if ($code -eq 'MODEL') { $stop = $true; break }
    if ($code -eq 'BUSY') { Write-Warn 'rotation: direct CLI mid-turn - deferring'; $stop = $true; break }
    if ($code -eq '429') {
      Record-AccountBurn $d.Name $Model $code
      $burned[$d.Name] = $true
      # One 429 is an ephemeral block assignment, not a dead key: keep it cooling
      # and only recycle after the second consecutive 429.
      if ((Get-Wgcf429Streak $d.Name) -ge 2) {
        [void](Remove-WgcfAccount $d.Name 'burned (quota)' $state.active -RefillWeight $script:RefillBurnWeight)
      } else {
        Write-Info ("  {0}: 429 strike 1/2 - cooling, keeping the key" -f $d.Name)
      }
      continue
    }
    if ($code -eq 'ACT') {
      $rec = if ($attemptMap.ContainsKey($d.Name)) { $attemptMap[$d.Name] } else { @{ Last = [int64]0; Err = 0; Act = 0 } }
      $rec.Err = [int]$rec.Err + 1
      $rec.Act = [int]$rec.Act + 1
      $rec.Last = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      $attemptMap[$d.Name] = $rec
      if ([int]$rec.Err -ge $script:DeadAfterErrors) {
        [void](Remove-WgcfAccount $d.Name ("{0} activation errors" -f [int]$rec.Err) $state.active -RefillWeight $script:RefillDeadWeight)
      }
      continue
    }
    if ($code -eq 'NET') {
      # Wgcf-TestAccount already cycled 2+ ports before reporting NET, but a
      # tunnel NET can also be warp-cli reclaiming the route mid-install. Recycle
      # only when the probe path is healthy and this is the second separate
      # failure. Three NET verdicts in a row with no clean outcome is the probe
      # path, not the pool, so stop deleting and let the restore put the wire back.
      $netRun++
      if ($netRun -ge [int]$script:NetStormLimit) {
        Write-Warn ("  {0}: {1} NET verdicts in a row with no clean block - probe path looks down; keeping the rest of the pool" -f $d.Name, $netRun)
        $probeDown = $true
        break
      }
      if (-not (Test-WgcfNetDeletable $d.Name)) {
        Write-Info ("  {0}: NET not proven dead twice (or probe path suspect) - keeping the key" -f $d.Name)
        continue
      }
      [void](Remove-WgcfAccount $d.Name 'unreachable (rotation)' $state.active -RefillWeight $script:RefillDeadWeight)
    }
  }

  # The pass swept past the last index with no clean block. Recycling during the
  # sweep already dropped accounts that stayed burned or unreachable; growth now
  # registers a fresh batch (evicting a dead account first when the pool is at
  # the cap) and the next pass re-sweeps from the lowest surviving index.
  if (-not $success -and -not $stop -and -not $probeDown -and $next -gt $maxIdx -and $MaxCycles -gt 0 -and $script:AutoGrowOnExhaust) {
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
    $byName = @{}
    $minIdx = 0
    foreach ($d in @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') })) {
      $idx = Get-AccountIndex $d.Name
      if ($idx -lt 1) { continue }
      $byIndex[$idx] = $d
      $byName[$d.Name] = $d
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
        if (Test-WgcfUseRequestPending) {
          Write-Warn '  a forced pick is pending - stopping the fresh batch so the pick can take the wire'
          $stop = $true
          break
        }
        $tested[$d.Name] = $true
        $growTests++
        Write-Info ("wgcf grow cycle {0}: testing {1}..." -f $growTests, $d.Name)
        $res = Wgcf-TestAccount $d.FullName $Model -RequireDifferentPrefix $(if ($Rotate) { $prePrefix } else { '' }) -Fresh
        $code = $res.Code
        $pfx = if ($res.PSObject.Properties['Prefix']) { [string]$res.Prefix } else { '' }
        Record-AccountAttempt $d.Name $code $pfx
        if ($code -ne 'NET') { $netRun = 0 }
        if ($code -eq '200') { $success = $true; break }
        if ($code -eq 'SAME') { Write-Warn ("  {0} shares the current /64 - trying another" -f $d.Name); continue }
        if ($code -eq 'MODEL') { $stop = $true; break }
        if ($code -eq 'BUSY') { Write-Warn 'rotation: direct CLI mid-turn - deferring'; $stop = $true; break }
        if ($code -eq '429') {
      Record-AccountBurn $d.Name $Model $code
      $burned[$d.Name] = $true
      if ((Get-Wgcf429Streak $d.Name) -ge 2) {
        [void](Remove-WgcfAccount $d.Name 'burned (quota)' $state.active -RefillWeight $script:RefillBurnWeight)
      } else {
        Write-Info ("  {0}: 429 strike 1/2 - cooling, keeping the key" -f $d.Name)
      }
      continue
    }
        if ($code -eq 'ACT') {
          $rec = if ($attemptMap.ContainsKey($d.Name)) { $attemptMap[$d.Name] } else { @{ Last = [int64]0; Err = 0; Act = 0 } }
          $rec.Err = [int]$rec.Err + 1
          $rec.Act = [int]$rec.Act + 1
          $rec.Last = [DateTimeOffset]::Now.ToUnixTimeSeconds()
          $attemptMap[$d.Name] = $rec
          if ([int]$rec.Err -ge $script:DeadAfterErrors) {
            [void](Remove-WgcfAccount $d.Name ("{0} activation errors" -f [int]$rec.Err) $state.active -RefillWeight $script:RefillDeadWeight)
          }
          continue
        }
        if ($code -eq 'NET') {
          $netRun++
          if ($netRun -ge [int]$script:NetStormLimit) {
            Write-Warn ("  {0}: {1} NET verdicts in a row - probe path looks down; keeping the rest of the fresh batch" -f $d.Name, $netRun)
            $probeDown = $true
            break
          }
          if (-not (Test-WgcfNetDeletable $d.Name)) {
            Write-Info ("  {0}: NET not proven dead twice (or probe path suspect) - keeping the key" -f $d.Name)
            continue
          }
          [void](Remove-WgcfAccount $d.Name 'unreachable (fresh)' $state.active -RefillWeight $script:RefillDeadWeight)
        }
      }
    }
    # The next pass re-sweeps the whole pool from the lowest surviving index.
    $next = [Math]::Max($minIdx, 1)
  }

  if (-not $stop) { Write-WgcfScan ([Math]::Max($next, 1)) $scanPass $maxIdx 'asc' }

  $ErrorActionPreference = $prev
  if ($success) {
    # End-of-pass refill point: a clean block now holds the wire, so any
    # exhaustion debt booked this run (or by an earlier crashed sweep) can be
    # settled. Donor registration flips the tunnel, which is why it waits until
    # traffic is safe on a verified account.
    if ($script:RefillOnExhaust) { [void](Invoke-WgcfRefillDebt -Model $Model) }
    return $true
  }
  if ($stop) {
    if (Test-WgcfUseRequestPending) {
      Write-Info 'rotation: a forced pick is pending - leaving the wire to it'
      return $false
    }
    if ($warpWasConnected -and (Test-Path $warp)) {
      Write-Info 'restoring warp-cli egress...'
      & $warp --accept-tos connect *>$null 2>&1
    }
    Write-Err 'model error is not a burned block; stopping rotation'
    return $false
  }
  # A pick that landed during the pass already put its account on the wire.
  # Restoring the pre-run account here would silently undo the operator's choice.
  if (Test-WgcfUseRequestPending) {
    Write-Info 'rotation: a forced pick took the wire - not restoring a previous account'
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
  # state.json is user-writable; never let its active field become a path or
  # argument to an elevated WireGuard install.
  if ($state.active -and [string]$state.active -notmatch '^account_[A-Za-z0-9_-]{1,64}$') {
    Write-Err "invalid wgcf active account name: $($state.active)"
    return $false
  }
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
    # An installed tunnel is only "our" account if the config hash matches;
    # a crash mid-rotation can leave a candidate profile on the wire.
    $installed = Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')
    if (Test-Path -LiteralPath $installed) {
      try {
        $want = (Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash
        $have = (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash
        if ($want -ne $have) {
          Write-Warn ("installed wgcf tunnel is a different config than account {0}; not claiming resume" -f $state.active)
          return $false
        }
      } catch {}
    }
    Write-Ok ("wgcf account {0} is already active" -f $state.active)
    return $true
  }
  if (-not (Test-Elevated)) {
    Write-Warn 'activating a WireGuard tunnel needs an elevated shell (Run as Administrator)'
    return $false
  }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'resume')) {
    Write-Err 'another wgcf rotation or tunnel transition is in progress; try again'
    return $false
  }
  try {
    # The account tunnel and warp-cli cannot share the route; let warp-cli go.
    $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warpWasConnected = $false
    if (Test-Path $warp) {
      $ws = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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
        if ($ip -and (Test-WgcfTunnelEgress -Ip $ip -Method $mode)) { break }
        $ip = ''
        Start-Sleep -Milliseconds 400
      }
    }

    if ($started -and $ip -and (Test-WgcfTunnelEgress -Ip $ip -Method $mode)) {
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
  # Failure markers must win: the gateway's quota/error body is JSON that also
  # contains a "text" field, so a success-first check reports a burned block as
  # clean and the pool keeps drawing the dead /64.
  if ($Text -match 'Free usage limit') { return '429' }
  if ($Text -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return 'MODEL' }
  if ($Text -match '"text"') { return '200' }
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
  # Force an IPv4 resolver inside the probe tunnel. wgcf profiles list the IPv6
  # 1.1.1.1 resolvers first, and name resolution over those times out inside many
  # short-lived userspace tunnels, which turns a healthy block into a false NET.
  $text = [regex]::Replace($text, '(?m)^\s*DNS\s*=[^\r\n]*', 'DNS = 1.1.1.1, 1.0.0.1')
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
  $ports = @(Get-WgcfProbePortOrder)
  $maxAttempts = [Math]::Max(1, [int]$script:ParallelNetPorts)
  $exe = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
  $root = Join-Path $env:TEMP ('oc-unlimited-par-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $root | Out-Null
  $allProcs = New-Object System.Collections.ArrayList
  $results = New-Object System.Collections.ArrayList
  try {
    for ($start = 0; $start -lt $Accounts.Count; $start += $Concurrency) {
      # A forced pick outranks the sweep. Userspace probes do not hold the
      # tunnel lock, so without this a pick could land mid-wave and then be
      # overwritten by the sweep's restore. Stop before the next group.
      if (Test-WgcfUseRequestPending) {
        Write-Info '  a forced pick is pending - stopping the probe wave'
        break
      }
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

# Classify one port from a userspace probe. Failure markers are checked before
# success so "Handshake did not complete" is never read as a handshake. 'data'
# is the only verdict worth pinning; 'handshake' proves UDP reaches the endpoint
# but the data plane is blocked, which is a different fault from a silent port.
function Get-WgcfPortVerdict {
  param([string]$TraceIp = '', [string]$LogText = '')
  if ($TraceIp) { return 'data' }
  if ($LogText -match '(?i)received handshake response') { return 'handshake' }
  if ($LogText -match '(?i)sending handshake initiation|did not complete|failed to handshake|handshake timeout') { return 'no-handshake' }
  return 'no-connect'
}

# Which WARP UDP ports actually work from this network, for one account, without
# touching the live tunnel. One userspace wireproxy per port carries a trace
# through the account's own /64. Ports that carry data are pinned for every
# later probe/rotation (ports.json); when the data plane is blocked nothing is
# saved, and the per-port verdicts still say whether UDP reached the endpoint.
function Invoke-WgcfPortScan {
  param([string]$Account = '', [int[]]$Ports = @(), [int]$TimeoutSec = 5, [int]$Concurrency = 4, [switch]$NoSave)
  $wp = Get-WireproxyExe
  if (-not $wp) { Write-Err 'wireproxy not available (pinned binary missing) - port scan skipped'; return $null }
  if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return $null }
  $state = Read-WgcfState
  $active = [string]$state.active
  $pick = ''
  if ($Account) {
    $pick = if ($Account -match '^\d+$') { 'account_' + $Account } else { [string]$Account }
  } else {
    $clean = @(Get-WgcfCleanInventory | Where-Object { -not (Test-WgcfAccountPinned $_.Name $active) })
    if ($clean.Count -gt 0) { $pick = [string]$clean[0].Name }
    if (-not $pick) {
      foreach ($k in @($script:KeepAccounts)) {
        if ($k -and $k -ne $active -and (Test-Path (Join-Path (Join-Path $wgcfDir $k) 'wgcf-profile.conf'))) { $pick = [string]$k; break }
      }
    }
    if (-not $pick) {
      $any = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^account_\d+$' -and $_.Name -ne $active -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) } |
        Sort-Object Name)
      if ($any.Count -gt 0) { $pick = [string]$any[0].Name }
    }
  }
  $dir = Join-Path $wgcfDir $pick
  if (-not $pick -or -not (Test-Path (Join-Path $dir 'wgcf-profile.conf')) -or -not (Test-Path (Join-Path $dir 'wgcf-account.toml'))) {
    Write-Err ("port scan: no complete account to test (pick: '{0}')" -f $pick)
    return $null
  }
  if ($pick -eq $active) {
    Write-Warn ("port scan: {0} is on the wire - a second userspace tunnel with the same key can steal the live peer; pick another account" -f $pick)
    return $null
  }
  $list = if ($Ports -and @($Ports).Count -gt 0) { @($Ports) } else {
    $seen = @{}; $all = New-Object System.Collections.ArrayList
    foreach ($p in @($script:WgcfWarpPorts) + @($script:WgcfDefaultPorts)) {
      $v = [int]$p
      if (-not $seen.ContainsKey($v)) { $seen[$v] = $true; [void]$all.Add($v) }
    }
    @($all)
  }
  if ($Concurrency -lt 1) { $Concurrency = 1 }
  if ($Concurrency -gt 8) { $Concurrency = 8 }
  if ($TimeoutSec -lt 1) { $TimeoutSec = 1 }
  $prof = Join-Path $dir 'wgcf-profile.conf'
  $root = Join-Path $env:TEMP ('oc-unlimited-portscan-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $root | Out-Null
  $rows = New-Object System.Collections.ArrayList
  $procs = New-Object System.Collections.ArrayList
  Write-Info ("port scan: {0}, {1} port(s), {2} at a time, {3}s each" -f $pick, $list.Count, $Concurrency, $TimeoutSec)
  try {
    for ($start = 0; $start -lt $list.Count; $start += $Concurrency) {
      $end = [Math]::Min($start + $Concurrency, $list.Count) - 1
      $slice = @($list[$start..$end])
      $slots = New-Object System.Collections.ArrayList
      foreach ($epPort in $slice) {
        $lp = Get-WgcfParallelPort
        if ($lp -le 0) { continue }
        $conf = New-WgcfWireproxyConf -Profile $prof -Port $lp -EndpointPort $epPort -Dir $root
        $e = Join-Path $root ("ps-{0}.err" -f $epPort)
        $p = $null
        try {
          $p = Start-Process -FilePath $wp -ArgumentList @('-c', ('"' + $conf + '"')) -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $root ("ps-{0}.out" -f $epPort)) -RedirectStandardError $e
        } catch {}
        if (-not $p) { continue }
        [void]$procs.Add($p)
        [void]$slots.Add([pscustomobject]@{ Port = [int]$epPort; Local = [int]$lp; Proc = $p; Err = $e; Up = $false })
      }
      $openDeadline = (Get-Date).AddSeconds([Math]::Max(6, $TimeoutSec + 3))
      while ((Get-Date) -lt $openDeadline) {
        $pending = @($slots | Where-Object { -not $_.Up })
        if ($pending.Count -eq 0) { break }
        foreach ($s in $pending) {
          try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $s.Local); $c.Close(); $s.Up = $true } catch {}
        }
        if (@($slots | Where-Object { -not $_.Up }).Count -gt 0) { Start-Sleep -Milliseconds 150 }
      }
      # A port whose local listener never opened is a local failure, not a
      # network verdict, so it is reported separately and never pinned.
      foreach ($s in $slots) {
        if (-not $s.Up) { [void]$rows.Add([pscustomobject]@{ Port = $s.Port; Verdict = 'local-fail'; RttMs = [int64]-1 }) }
      }
      foreach ($s in @($slots | Where-Object { $_.Up })) {
        $out = Join-Path $root ("trace-{0}.out" -f $s.Port)
        $er = Join-Path $root ("trace-{0}.err" -f $s.Port)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
          $tp = Start-Process -FilePath 'curl.exe' -ArgumentList @('-s', '--max-time', [string]$TimeoutSec, '-x', ('http://127.0.0.1:' + $s.Local), 'https://www.cloudflare.com/cdn-cgi/trace') -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $er
          [void]$procs.Add($tp)
          [void]$tp.WaitForExit(($TimeoutSec + 3) * 1000)
          if (-not $tp.HasExited) { try { $tp.Kill() } catch {} }
        } catch {}
        $sw.Stop()
        # Give wireproxy a beat to flush the handshake retry line to stderr;
        # that line is what separates "sent, no reply" from "never tried".
        Start-Sleep -Milliseconds 500
        $ip = ''
        try { if (Test-Path -LiteralPath $out) { $ip = [string](ConvertFrom-TraceIp (Get-Content -LiteralPath $out -ErrorAction SilentlyContinue)) } } catch {}
        $log = ''
        try { if (Test-Path -LiteralPath $s.Err) { $log = [string](Get-Content -LiteralPath $s.Err -Raw -ErrorAction SilentlyContinue) } } catch {}
        [void]$rows.Add([pscustomobject]@{
          Port    = $s.Port
          Verdict = (Get-WgcfPortVerdict -TraceIp $ip -LogText $log)
          RttMs   = [int64]$sw.ElapsedMilliseconds
        })
      }
      foreach ($s in $slots) { Stop-WgcfParallelProc $s.Proc }
      Start-Sleep -Milliseconds 200
    }
  } finally {
    foreach ($p in $procs) {
      try { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch {}
      try { if ($p) { [void]$p.WaitForExit(2000) } } catch {}
    }
    try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch {}
  }
  $rank = @{ 'data' = 0; 'handshake' = 1; 'no-handshake' = 2; 'no-connect' = 3; 'local-fail' = 4 }
  $sorted = @($rows | Sort-Object @{ Expression = { [int]$rank[[string]$_.Verdict] } }, Port)
  foreach ($r in $sorted) {
    $color = switch ($r.Verdict) {
      'data'         { 'Green' }
      'handshake'    { 'Yellow' }
      'local-fail'   { 'DarkGray' }
      default        { 'DarkGray' }
    }
    $tail = if ($r.RttMs -ge 0) { '  ' + $r.RttMs + 'ms' } else { '' }
    Write-Host ("  {0,5}  {1,-12}{2}" -f $r.Port, $r.Verdict, $tail) -ForegroundColor $color
  }
  $data = @($sorted | Where-Object { $_.Verdict -eq 'data' } | ForEach-Object { [int]$_.Port })
  $hs = @($sorted | Where-Object { $_.Verdict -eq 'handshake' }).Count
  $saved = $false
  if ($data.Count -gt 0 -and -not $NoSave) { $saved = Save-WgcfPortPref -Ports $data -Source ('scan:' + $pick) }
  if ($data.Count -gt 0) {
    Write-Ok ("port scan: {0} port(s) carry data: {1}{2}" -f $data.Count, ($data -join ', '), $(if ($saved) { ' (pinned in ports.json)' } else { '' }))
  } elseif ($hs -gt 0) {
    Write-Warn ("port scan: {0} port(s) complete a handshake but carry no data - the network blocks the WARP data plane, not UDP itself" -f $hs)
  } else {
    Write-Warn 'port scan: no port answered - outbound WARP UDP appears blocked'
  }
  return [pscustomobject]@{ Account = $pick; Tested = $sorted.Count; Data = $data.Count; Handshake = $hs; Saved = [bool]$saved }
}

# Turn one verdict into pool action. 200 -> inventory (recorded with its /64);
# 429 -> burn + delete; NET (all ports failed) -> delete. ACT/ERR/MODEL are never
# delete evidence: a probe or model error is not a dead account. Remove-WgcfAccount
# still enforces the active/pinned/last-two guards.
function Invoke-WgcfParallelAction {
  param([string]$Name, [string]$Code, [string]$Prefix = '', [string]$Model = 'deepseek-v4.1-flash-free', [string]$Active = '', [switch]$NoDelete, [switch]$Suspect)
  if (-not $Name) { return }
  # A NET coming from a sweep that could not prove the probe path is healthy says
  # nothing about the account. Do not write it to attempts.log: the streak counter
  # and the reap both read that log, so recording an outage as a strike turns a
  # temporary probe failure into a permanent "unreachable 2x" delete.
  if ($Suspect -and $Code -eq 'NET') {
    Write-Info ("  {0}: unreachable (probe path suspect - verdict not recorded)" -f $Name)
    return
  }
  # -NoDelete is observation only: no attempts/burns rows, because both feed the
  # reap. A read-only refresh must not poison the next pass into deleting a key.
  # A 429 on a /64 the pool already knows is dead is the block's fault, not the
  # key's: downgrade it to DPX evidence so the streak is untouched and the
  # account is neither burned nor reaped.
  if ($Code -eq '429' -and $Prefix -and (Test-WgcfDeadPrefix $Prefix)) {
    Write-Warn ("  {0}: 429 on dead egress {1} - blaming the block, not the key" -f $Name, $Prefix)
    $Code = 'DPX'
  }
  # A clean 200 is positive evidence, so it is recorded even for a read-only
  # sweep: that row is what refreshes the account's freshness and keeps the
  # periodic rescan from silently letting the whole clean set age out. Only
  # failure codes feed the reap, so those are the ones -NoDelete suppresses.
  if (-not $NoDelete -or $Code -eq '200') { Record-AccountAttempt $Name $Code $Prefix }
  # A forced pick can land mid-slice (userspace probes hold no tunnel lock), so
  # never delete the account that owns the wire right now.
  $activeNow = [string](Read-WgcfState).active
  $guard = if ($Active) { $Active } else { $activeNow }
  $isActive = ([bool]$activeNow -and $Name -eq $activeNow) -or ([bool]$guard -and $Name -eq $guard)
  switch ($Code) {
    '200'   { Write-Ok ("  {0}: clean inventory ({1})" -f $Name, $Prefix) }
    '429'   {
      Write-Warn ("  {0}: burned (429)" -f $Name)
      if ($NoDelete) { Write-Info ("  {0}: 429 (kept, no-delete)" -f $Name); break }
      Record-AccountBurn $Name $Model '429'
      # One 429 is an ephemeral block assignment, not a dead key; recycle only on
      # the second consecutive 429 for the key (see Get-Wgcf429Streak).
      if ($isActive) { Write-Info ("  {0}: 429 but on the wire - keeping" -f $Name) }
      elseif ((Get-Wgcf429Streak $Name) -ge 2) {
        [void](Remove-WgcfAccount $Name 'burned (parallel)' $guard -RefillWeight $script:RefillBurnWeight)
      } else {
        Write-Info ("  {0}: 429 strike 1/2 - cooling, keeping the key" -f $Name)
      }
    }
    'NET'   {
      if ($NoDelete) { Write-Info ("  {0}: unreachable (kept, no-delete)" -f $Name) }
      elseif ($isActive) { Write-Info ("  {0}: unreachable but on the wire - keeping" -f $Name) }
      else { [void](Remove-WgcfAccount $Name 'unreachable (parallel)' $guard -RefillWeight $script:RefillDeadWeight) }
    }
    'MODEL' { Write-Warn ("  {0}: model unavailable - kept" -f $Name) }
    'ACT'   { Write-Info ("  {0}: activation error - kept" -f $Name) }
    default { Write-Info ("  {0}: {1} - kept" -f $Name, $Code) }
  }
}

# Pick an account the pool already trusts to probe when an entire batch comes
# back NET. It must never be the account on the wire: a second tunnel with the
# same key can steal the peer endpoint and cut the live egress. Pinned keep
# accounts are preferred (they are the last known-good backups and are not on the
# wire), then the freshest stored-clean account that the sweep did not test.
# Durable probe-path health, written by every userspace sweep. ok=false means the
# last run could not prove the path carries traffic (every probe NET with no
# healthy control), so NET streaks from that window are not proof of a dead /64.
function Write-WgcfProbeHealth {
  param([bool]$Ok, [string]$Detail = '')
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $o = [ordered]@{ ts = [DateTimeOffset]::Now.ToUnixTimeSeconds(); ok = [bool]$Ok; detail = [string]$Detail }
    $tmp = "$script:ProbeHealthFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:ProbeHealthFile -Force
  } catch {}
}

function Read-WgcfProbeHealth {
  $r = @{ Ok = $null; Ts = [int64]0; Detail = '' }
  if (-not (Test-Path -LiteralPath $script:ProbeHealthFile)) { return $r }
  try {
    $j = Get-Content -LiteralPath $script:ProbeHealthFile -Raw | ConvertFrom-Json
    if ($j.PSObject.Properties.Name -contains 'ok') { $r.Ok = [bool]$j.ok }
    if ($j.PSObject.Properties.Name -contains 'ts') { $r.Ts = [int64]$j.ts }
    if ($j.PSObject.Properties.Name -contains 'detail') { $r.Detail = [string]$j.detail }
  } catch {}
  return $r
}

# Durable "do not auto-probe again yet" window. Written only when a sweep has
# evidence the probe path itself is dark (every probe NET with no healthy
# control), cleared by a sweep that classifies something. A manual run ignores
# it: an operator asking for a sweep wants that sweep.
function Read-WgcfProbeBackoff {
  $r = @{ Until = [int64]0; Ts = [int64]0; Detail = '' }
  if (-not (Test-Path -LiteralPath $script:ProbeBackoffFile)) { return $r }
  try {
    $j = Get-Content -LiteralPath $script:ProbeBackoffFile -Raw | ConvertFrom-Json
    if ($j.PSObject.Properties.Name -contains 'until') { $r.Until = [int64]$j.until }
    if ($j.PSObject.Properties.Name -contains 'ts') { $r.Ts = [int64]$j.ts }
    if ($j.PSObject.Properties.Name -contains 'detail') { $r.Detail = [string]$j.detail }
  } catch {}
  return $r
}

function Write-WgcfProbeBackoff {
  param([string]$Detail = '', [switch]$Clear)
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $until = if ($Clear) { 0 } else { $now + [int64]$script:EndpointBackoffSec }
    $o = [ordered]@{ ts = $now; until = $until; detail = [string]$Detail }
    $tmp = "$script:ProbeBackoffFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:ProbeBackoffFile -Force
  } catch {}
}

function Test-WgcfProbeBackoffActive {
  $b = Read-WgcfProbeBackoff
  return ([int64]$b.Until -gt ([DateTimeOffset]::Now.ToUnixTimeSeconds()))
}

# True only while the newest sweep's "path is down" verdict is still fresh. A
# stale or optimistic record never blocks a reap, so real deaths are still
# collected once a healthy sweep proves them.
function Test-WgcfProbePathDown {
  $h = Read-WgcfProbeHealth
  if ($null -eq $h.Ok -or $h.Ok) { return $false }
  $age = ([DateTimeOffset]::Now.ToUnixTimeSeconds()) - [int64]$h.Ts
  return ($age -lt [int64]$script:ProbeHealthSec)
}

# Rotation sees a NET only after Wgcf-TestAccount cycled its ports. That is enough
# for the userspace sweep (wireproxy egress is authoritative), but a tunnel NET
# can also be warp-cli reclaiming the route mid-install. Recycle only when the
# probe path was healthy and the account has now failed two separate tests,
# matching the evidence-based reaper.
function Test-WgcfNetDeletable {
  param([string]$Name)
  if (-not $Name) { return $false }
  if (Test-WgcfProbePathDown) { return $false }
  return ((Get-WgcfNetStreak $Name) -ge [int]$script:RecycleNetStrikes)
}

function Get-WgcfProbeControlAccount {
  param([object[]]$Exclude = @())
  $skip = @{}
  foreach ($n in @($Exclude)) { if ($n) { $skip[[string]$n] = $true } }
  $active = [string](Read-WgcfState).active
  if ($active) { $skip[$active] = $true }
  foreach ($n in @($script:KeepAccounts)) {
    if ($skip.ContainsKey($n)) { continue }
    if (Test-Path (Join-Path (Join-Path $wgcfDir $n) 'wgcf-profile.conf')) { return $n }
  }
  foreach ($e in @(Get-WgcfCleanInventory)) {
    if ($skip.ContainsKey($e.Name)) { continue }
    if (Test-Path (Join-Path (Join-Path $wgcfDir $e.Name) 'wgcf-profile.conf')) { return $e.Name }
  }
  return ''
}

function Read-WgcfProbeStorm {
  $r = @{ Count = 0; Names = '' }
  if (-not (Test-Path -LiteralPath $script:ProbeStormFile)) { return $r }
  try {
    $j = Get-Content -LiteralPath $script:ProbeStormFile -Raw | ConvertFrom-Json
    if ($j.PSObject.Properties.Name -contains 'count') { $r.Count = [int]$j.count }
    if ($j.PSObject.Properties.Name -contains 'names') { $r.Names = [string]$j.names }
  } catch {}
  return $r
}

function Write-WgcfProbeStorm([int]$Count, [string]$Names) {
  try {
    if (-not (Test-Path $wgcfDir)) { return }
    $o = [pscustomobject]@{ ts = [DateTimeOffset]::Now.ToUnixTimeSeconds(); count = [int]$Count; names = [string]$Names }
    $tmp = "$script:ProbeStormFile.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:ProbeStormFile -Force
  } catch {}
}

# Decide whether an all-NET sweep is a probe-path outage (keep the pool) or real
# per-account deaths (reap them and let the refill loop replace them). Returns a
# scalar [bool] that is $true only when the deaths are believed real; logs go to
# the host so a caller's return value stays a scalar.
function Test-WgcfNetDeathsReal {
  param([object[]]$Exclude = @(), [string]$Model = 'deepseek-v4.1-flash-free', [string]$Wireproxy = '')
  $names = (@($Exclude) | Sort-Object) -join ','
  $streak = Read-WgcfProbeStorm
  $count = if ($streak.Names -eq $names) { [int]$streak.Count + 1 } else { 1 }
  $control = Get-WgcfProbeControlAccount -Exclude $Exclude
  if ($control) {
    if (-not $Wireproxy) { $Wireproxy = Get-WireproxyExe }
    $dir = Join-Path $wgcfDir $control
    $r = @(Invoke-WgcfParallelWave -Accounts @([pscustomobject]@{ Name = $control; Dir = $dir }) -Model $Model -Wireproxy $Wireproxy)
    $code = if ($r.Count -gt 0) { [string]$r[0].Code } else { 'ERR' }
    if ($code -eq '200') {
      Write-WgcfProbeStorm 0 ''
      Write-Info ("  probe-path control: {0} carried traffic - the NET verdicts are real per-account deaths" -f $control)
      return $true
    }
    Write-Info ("  probe-path control: {0} returned {1} - the probe path looks down" -f $control, $code)
  } else {
    Write-Info '  probe-path control: no trusted non-active account to test'
  }
  # A fresh durable "path is down" verdict outranks the local streak. During an
  # outage every sweep is all-NET, so three of them in a row over the same blocks
  # must not be read as real deaths - that is exactly the mass-reap we are
  # guarding against. Reset the streak so it starts clean once the path recovers.
  if (Test-WgcfProbePathDown) {
    Write-Info '  probe path: a recent sweep saw the path down - keeping the pool'
    Write-WgcfProbeStorm 0 ''
    return $false
  }
  Write-WgcfProbeStorm $count $names
  if ($count -ge [int]$script:ProbeStormStreak) {
    Write-Warn ("  probe path: {0} consecutive all-NET sweep(s) over the same accounts - treating the blocks as dead" -f $count)
    Write-WgcfProbeStorm 0 ''
    return $true
  }
  Write-Info ("  probe path: all-NET sweep {0}/{1} - keeping the pool until a later sweep confirms" -f $count, [int]$script:ProbeStormStreak)
  return $false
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
  # A key whose latest attempt is DPX sits on a dead /64. Its profile is fixed to
  # that block, so re-probing it in the same sweep can only produce DPX again.
  $dpxLookup = if ($Rescan) { @{} } else { Get-WgcfDpxAccountSet }
  if ($Rescan) {
    # Re-verify accounts already stored as clean: refresh the 200 timestamp so the
    # inventory keeps its freshness, and reap any /64 that has since turned 429 or
    # gone dark. Oldest evidence first, so the stalest block is re-checked first.
    $candidates = @(Get-WgcfCleanInventory | Where-Object {
        $n = $_.Name
        (Test-Path (Join-Path (Join-Path $wgcfDir $n) 'wgcf-profile.conf')) -and
        -not (Test-WgcfAccountPinned $n $active) -and
        -not ($burnMap.ContainsKey($n) -and (($now - [int64]$burnMap[$n]) -lt $script:BurnCooldownSec)) -and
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
        -not $dpxLookup.ContainsKey($_.Name) -and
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
    return [pscustomobject]@{ Tested = 0; Clean = 0; Dead = 0; Inventory = [int]@(Get-WgcfCleanAccounts).Count; ProbeDown = $false }
  }
  $accts = @($candidates | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Dir = $_.FullName } })
  $label = if ($Rescan) { 'rescan' } else { 'parallel check' }
  Write-Info ("{0}: {1} account(s), {2} at a time, {3} port(s)" -f $label, $accts.Count, $script:ParallelConcurrency, $script:ParallelNetPorts)
  $results = @(Invoke-WgcfParallelWave -Accounts $accts -Model $Model -Wireproxy $wp)
  # A sweep where every probe came back NET is ambiguous: the blocks may all be
  # dead, or the probe path (wireproxy / nested WireGuard / a transient endpoint
  # outage) may be down. A control probe of a trusted account resolves it, so a
  # genuinely dead verified window is reaped and refilled instead of being
  # mistaken for a permanent probe outage.
  $netCount = @($results | Where-Object { $_.Code -eq 'NET' }).Count
  # Any sweep with a meaningful NET share is ambiguous: a single NET during an
  # outage must not be read as a dead /64, and a partial mix can also be a shared
  # endpoint outage. Probe a trusted control when at least half the batch is NET.
  $needsControl = ($results.Count -ge 1 -and $netCount -gt 0 -and $netCount -ge [int][Math]::Ceiling($results.Count / 2))
  $probeDown = $false
  if ($needsControl -and -not $NoDelete) {
    $real = Test-WgcfNetDeathsReal -Exclude @($results | ForEach-Object { $_.Name }) -Model $Model -Wireproxy $wp
    if ($real) {
      Write-Warn ("{0}: {1}/{2} probe(s) returned NET, confirmed by a control probe or repeated identical sweeps - reaping the dead blocks" -f $label, $netCount, $results.Count)
    } else {
      $probeDown = $true
      Write-Warn ("{0}: {1}/{2} probe(s) returned NET and the probe path is suspect - keeping accounts" -f $label, $netCount, $results.Count)
    }
  }
  # Persist the path verdict so a later reap-before-probe pass (autoscale) can
  # tell an outage streak from a genuine death streak across processes. A
  # read-only sweep never writes it.
  if (-not $NoDelete) { Write-WgcfProbeHealth (-not $probeDown) ("{0}: {1}/{2} NET" -f $label, $netCount, $results.Count) }
  $skipDelete = [bool]($NoDelete -or $probeDown)
  foreach ($r in $results) {
    Invoke-WgcfParallelAction -Name $r.Name -Code $r.Code -Prefix $r.Prefix -Model $Model -Active $active -NoDelete:$skipDelete -Suspect:$probeDown
  }
  $reaped = if ($skipDelete) { 0 } else { Invoke-WgcfPoolReap -Model $Model -Active $active }
  $clean = @($results | Where-Object { $_.Code -eq '200' }).Count
  # A 429 already re-blamed on a known-dead /64 (DPX) is the block's fault, not
  # a dead account, so it must not inflate the dead tally.
  $dead = @($results | Where-Object {
      $_.Code -eq 'NET' -or
      ($_.Code -eq '429' -and -not (Test-WgcfDeadPrefix $_.Prefix))
    }).Count
  $inv = [int]@(Get-WgcfCleanAccounts).Count
  Write-Host ("[oc2api] {0}: tested={1} clean={2} dead={3} reaped={4} inventory={5}" -f $label, $results.Count, $clean, $dead, $reaped, $inv)
  return [pscustomobject]@{ Tested = $results.Count; Clean = $clean; Dead = $dead; Reaped = $reaped; Inventory = $inv; ProbeDown = [bool]$probeDown }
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
        if ([int64]::TryParse(([string]$raw).Trim(), [ref]$ts) -and ((([DateTimeOffset]::Now.ToUnixTimeSeconds()) - $ts) -lt [int]$script:UseRequestTtlSec)) {
          Write-Info 'audit: a forced pick is pending - yielding'
          return [pscustomobject]@{ Tested = 0; Clean = 0; Dead = 0; Reaped = 0; Inventory = [int]@(Get-WgcfCleanAccounts).Count; Yielded = $true }
        }
      }
    } catch {}
    $pr = Invoke-WgcfParallelCheck -Model $Model -Batch $Batch
    if ($pr) {
      # Only reap when the sweep proved the probe path healthy; an all-NET sweep
      # is an outage (the check already kept the accounts), so reaping now would
      # delete blocks on a streak that a broken probe produced.
      $reaped = if ([bool]$pr.ProbeDown) { 0 } else { Invoke-WgcfPoolReap -Model $Model }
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
      $ws = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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
  $netAccounts = @()
  foreach ($d in $candidates) {
    if ($tested -ge $Batch) { break }
    # A forced pick writes this marker before waiting for the lock; step aside so
    # the user never waits behind a background sweep.
    try {
      if (Test-Path -LiteralPath $wgcfUseRequestFile) {
        $ts = [int64]0
        $raw = Get-Content -LiteralPath $wgcfUseRequestFile -Raw -ErrorAction SilentlyContinue
        if ([int64]::TryParse(([string]$raw).Trim(), [ref]$ts) -and (($now - $ts) -lt [int]$script:UseRequestTtlSec)) {
          Write-Info 'audit: a forced pick is pending - yielding'
          $yielded = $true
          break
        }
      }
    } catch {}
    # Never hold the tunnel while another transition owns it. Zero wait keeps the
    # audit non-blocking; it simply resumes on a later sweep.
    if (-not (Enter-WgcfTunnelLock -TimeoutMs 0 -Label 'audit')) {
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
      elseif ($code -eq 'NET') { $dead++; $netAccounts += $d.Name }
      elseif ($code -eq 'ACT') { $dead++ }
      elseif ($code -eq 'MODEL') { Write-Warn 'audit: model unavailable - stopping'; break }
      elseif ($code -eq 'BUSY') { Write-Warn 'audit: direct CLI mid-turn - stopping'; break }
    } finally { Exit-WgcfTunnelLock }
  }

  # A final NET verdict already cycled 2 ports inside Wgcf-TestAccount, so the
  # account is dead as far as this sweep can prove: delete it in the same sweep.
  # The one exception is a sweep where every single test returned NET - then the
  # probe path is down (wireproxy / endpoint outage), and deleting would wipe a
  # healthy pool. Same guard as the parallel path.
  if ($netAccounts.Count -gt 0) {
    if ($tested -gt $netAccounts.Count) {
      foreach ($n in $netAccounts) { [void](Remove-WgcfAccount $n 'unreachable (audit)' $active -RefillWeight $script:RefillDeadWeight) }
    } else {
      Write-Warn 'audit: every test returned NET - treating as probe-path failure; keeping accounts'
    }
  }

  # Delete whatever the fresh evidence proves dead, then put the account that was
  # on the wire before the sweep back. Resume is a no-op when it is already up.
  $reaped = Invoke-WgcfPoolReap -Model $Model -Active $active
  $restored = $false
  $pickPending = Test-WgcfUseRequestPending
  if ($pickPending) { Write-Info 'audit: a forced pick took the wire - leaving it active' }
  if (-not $pickPending -and $active) {
    $prof = Join-Path (Join-Path $wgcfDir $active) 'wgcf-profile.conf'
    if (Test-Path -LiteralPath $prof) {
      if (-not (Test-WgcfTunnelActive $mode)) {
        Write-Info ("audit: restoring {0}" -f $active)
        [void](Wgcf-Resume)
      }
      $restored = [bool](Test-WgcfTunnelActive $mode)
    }
  }
  if (-not $pickPending -and -not $restored -and $warpWasConnected -and (Test-Path $warp)) {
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
# Freshest clean account that is not already on the wire. Used by `wgcf-use`
# with no argument so an exhausted lane can be moved to a stored clean block in
# one command, even while an inventory refill is still filling the rest of the
# pool. Returns $null when there is nothing fresh-clean.
function Get-WgcfUsePick {
  param([string]$Active = '')
  $window = [Math]::Max(1, [int]$script:VerifiedCleanWindow)
  $inv = @(Get-WgcfCleanInventory | Select-Object -First $window)
  if ($Active) {
    $pick = $inv | Where-Object { [string]$_.Name -ne $Active } | Select-Object -First 1
    if ($pick) { return $pick }
  }
  return ($inv | Select-Object -First 1)
}

# One wgcf pass walks 1/12..12/12. If no clean /64 answers, reset the WARP
# registration keys once and walk the accounts again. Bounded to three rounds:
# 12/12 -> reset keys -> 1/12..12/12 -> reset keys -> 1/12..12/12. A clean
# block in any round wins; a model error or forced pick stops the loop.
function Invoke-WgcfWithWarpKeyFallback {
  param([string]$Model = 'deepseek-v4.1-flash-free', [int]$MaxCycles = 12,
        [int]$CooldownSec = -1, [int]$Rounds = 3, [switch]$Force, [switch]$Rotate)
  if ($Rounds -lt 1) { $Rounds = 1 }
  for ($round = 1; $round -le $Rounds; $round++) {
    Write-Info ("wgcf round {0}/{1}: scanning up to {2} account(s)" -f $round, $Rounds, $MaxCycles)
    if (Reset-WarpBlockWgcf -Model $Model -MaxCycles $MaxCycles -CooldownSec $CooldownSec -Force:$Force -Rotate:$Rotate) {
      return $true
    }
    if ($round -ge $Rounds) { break }
    if (Test-DirectCliBusy) {
      Write-Warn 'rotation: direct CLI mid-turn - deferring the WARP key reset'
      return $false
    }
    Write-Warn ("wgcf round {0}/{1} found no clean block - WARP key reset {0}/{2}" -f $round, $Rounds, ($Rounds - 1))
    if (-not (Reset-WarpBlock -Model $Model -MaxCycles 1 -Force)) {
      Write-Warn 'WARP key reset failed - giving the remaining wgcf rounds a chance anyway'
    }
  }
  return $false
}

function Wgcf-Use {
  param([string]$Account, [switch]$Probe, [string]$Model = 'deepseek-v4.1-flash-free')

  $name = if ($Account) { $Account.Trim() } else { '' }
  if (-not $name -or $name -match '^(?i:next|clean|auto)$') {
    $pick = Get-WgcfUsePick -Active ([string](Read-WgcfState).active)
    if (-not $pick) {
      Write-Err 'no fresh-clean account to pick - run wgcf-inventory to classify the pool'
      Set-WgcfUseOutcome '' $false 'no fresh-clean account'
      return $false
    }
    $name = [string]$pick.Name
    Write-Info ("picked {0} (clean {1}m ago, {2})" -f $name, [int]([Math]::Floor($pick.AgeSec / 60)), $pick.Prefix)
  }
  if ($name -match '^\d+$') { $name = 'account_' + $name }
  if ($name -notmatch '^account_\d+$') {
    Write-Err ("'{0}' is not an account name (expected account_N or N)" -f $Account)
    return $false
  }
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
  # Ask a running rotation/sweep to hand the wire over, then wait long enough for
  # it to finish the account it is on (a donor restore takes a few seconds). This
  # is what keeps the picker usable while an inventory refill is still running:
  # the sweep stops at its next checkpoint instead of blocking the pick for
  # minutes, and the clean accounts already in the list can be used right away.
  New-WgcfUseRequest
  $lockOk = Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'use'
  if (-not $lockOk) {
    Write-Info 'tunnel is busy - the running rotation/sweep is yielding to this pick...'
    $lockOk = Enter-WgcfTunnelLock -TimeoutMs 70000 -Label 'use'
  }
  if (-not $lockOk) {
    Clear-WgcfUseRequest
    Write-Err 'a rotation is still restarting the tunnel; try again in a few seconds'
    Set-WgcfUseOutcome $name $false 'another tunnel transition is still running'
    return $false
  }
  # Keep the marker alive for its full grace window after a successful pick.
  # A sweep can be inside a userspace probe wave that does not hold the tunnel
  # lock, so it only sees the request at its next checkpoint - possibly after
  # this pick already has the wire. Leaving the marker up makes that sweep stop
  # and, critically, skip its end-of-run restore instead of clobbering the pick.
  # It self-expires, so a successful pick never wedges the scheduler for long.
  New-WgcfUseRequest
  try {
    $prev = Read-WgcfState
    $prevProfile = if ($prev.active) { Join-Path (Join-Path $wgcfDir $prev.active) 'wgcf-profile.conf' } else { '' }
    $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    $warpWasConnected = $false
    if (Test-Path $warp) {
      $ws = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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
    $ports = @(Get-WgcfProbePortOrder)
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
        if ($ip -and (Test-WgcfTunnelEgress -Ip $ip -Method $mode)) { break }
        $ip = ''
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

    if ($everStarted -and $ip -and (Test-WgcfTunnelEgress -Ip $ip -Method $mode)) {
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
    Clear-WgcfUseRequest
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
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'cleanup')) {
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
    $st = try { (& $warp --accept-tos status 2>&1 | Out-String) } catch { '' }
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
  $expectedSha256 = 'E222FD9443D7CB3264D825A3E86967797FC9C938507C5D93E3CC21E4AED11DCC'
  $expectedSize = 15426560
  if (-not (Test-Path $wgcfDir)) { New-Item -ItemType Directory -Path $wgcfDir -Force | Out-Null }
  $tmp = Join-Path $wgcfDir 'wgcf.exe.download'
  Write-Info "downloading wgcf.exe from $url"
  try {
    if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls } catch {}
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -ErrorAction Stop
    $item = Get-Item -LiteralPath $tmp -ErrorAction Stop
    if ($item.Length -ne $expectedSize) { throw "unexpected size $($item.Length) (expected $expectedSize)" }
    $hash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($hash -ne $expectedSha256) { throw "checksum mismatch $hash" }
    Move-Item -LiteralPath $tmp -Destination $wgcfExe -Force
    Write-Ok "wgcf.exe saved to $wgcfExe"
    return $true
  } catch {
    try { if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } } catch {}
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
  param([int]$Existing = 0, [int]$Deficit = -1)
  # $Existing is the clean-inventory count at the call site. A caller that passes
  # only -Existing still behaves: the deficit is target minus clean.
  if ($Deficit -lt 0) { $Deficit = [Math]::Max(0, [int]$script:InventoryTarget - $Existing) }
  if ($Deficit -le 0) { return 0 }
  # One round registers at most GrowBatch; the refill loop repeats. This is a cap
  # on work per round, not a cap on creation.
  return [Math]::Max(1, [Math]::Min([int]$script:GrowBatch, $Deficit))
}

# How many accounts a manual `wgcf-register N` may add. Creation is uncapped: the
# operator asks for N and gets N. The stored clean inventory is what has a ceiling
# (InventoryTarget, at most InventoryMax), and the reap/refill loop keeps that
# honest, so refusing to register here would only leave the pool thin.
function Get-WgcfRegisterRoom {
  param([int]$Existing = 0, [int]$Requested = 0)
  if ($Requested -lt 0) { $Requested = 0 }
  return $Requested
}

# -NoScan registers accounts without the post-register userspace probe. Use it on
# a network where WireGuard UDP is dead: every probe would return NET, and the
# sweep could reap accounts that are only unreachable here. Accounts created this
# way are unverified - run wgcf-audit later on a network with working UDP 2408.
function Test-WgcfRegisterNoScan {
  param([string[]]$RegisterArgs)
  foreach ($a in @($RegisterArgs)) {
    if ($a -and $a -match '(?i)^--?noscan$') { return $true }
  }
  return $false
}

# Read-only probes install no tunnel and, with -NoDelete, write no failure
# evidence, so they are safe while the usque lane owns egress. Anything that can
# delete (parallel without -NoDelete, rescan -Delete) stays behind the guard.
function Test-WgcfReadOnlyScan {
  param([string]$Command, [string[]]$CommandArgs)
  $hasDelete = @($CommandArgs | Where-Object { $_ -and $_ -match '(?i)^--?delete$' }).Count -gt 0
  $hasNoDelete = @($CommandArgs | Where-Object { $_ -and $_ -match '(?i)^--?nodelete$' }).Count -gt 0
  if ($Command -eq 'wgcf-parallel') { return ($hasNoDelete -and -not $hasDelete) }
  if ($Command -eq 'wgcf-rescan') { return (-not $hasDelete) }
  if ($Command -eq 'wgcf-scan-ports') { return $true }
  return $false
}

# Should a sweep spend work on the pool right now? The low-water mark is a
# threshold you act *at*, not only below: a pool sitting on 5 clean accounts with
# a low water of 5 is exactly the "only about 5 left, start refilling" case. A
# pool already at the stored target needs nothing; above the mark but below
# target it is drained by ordinary probe evidence first, and the next sweep that
# drops it to the mark starts the refill.
function Test-WgcfInventoryRefillDue {
  param([int]$Clean = 0, [int]$Target = 0, [int]$LowWater = 0, [int64]$Debt = 0, [switch]$Force)
  if ($Force) { return $true }
  # Reactive-only: refill belongs to a rotation that has actually run out, not to
  # a schedule. An explicit -Force (manual wgcf-inventory / operator action) wins.
  if ($script:ReactiveRotationOnly) { return $false }
  # The target check outranks the debt: under the 1:1 policy the pool is never
  # grown past its stored target, so owed replacements from the old wide-target
  # era (or a deletion burst) accelerate a due refill but never inflate one -
  # a refill at target cancels the remainder instead.
  if ($Clean -ge $Target) { return $false }
  if ($Debt -gt 0) { return $true }
  return ($Clean -le $LowWater)
}

# Inventory refill: keep the *clean* account set at InventoryTarget. This is the
# policy the operator asked for - an unreachable account is deleted in the sweep
# that proved it dead, a clean one is kept, and when the clean set falls below
# InventoryLowWater the pool registers replacements until it is back at the
# target. Account creation itself is uncapped; only the stored clean set is.
#
# The sweep is userspace (wireproxy): it never installs a tunnel, never changes
# the route, and never touches the live egress. A forced pick or another lock
# holder is yielded to by Invoke-WgcfParallelCheck itself. Probing runs until the
# target is reached or the pool has nothing left to classify; only then does it
# register, so a pool with untested accounts is classified before money (and
# Cloudflare registration quota) is spent on new identities.
function Repair-WgcfInventory {
  param(
    [string]$Model = 'deepseek-v4.1-flash-free',
    [int]$Target = 0,
    [int]$LowWater = -1,
    [int]$Batch = 0,
    [switch]$Force,
    [switch]$DryRun
  )
  $Target = if ($Target -gt 0) { [int]$Target } else { [int]$script:InventoryTarget }
  $Target = [Math]::Max(1, [Math]::Min($Target, [int]$script:InventoryMax))
  if ($LowWater -lt 0) { $LowWater = [int]$script:InventoryLowWater }
  $LowWater = [Math]::Max(0, [Math]::Min($LowWater, $Target - 1))
  if ($Batch -le 0) { $Batch = [int]$script:InventoryBatch }

  $empty = [pscustomobject]@{ Tested = 0; Clean = 0; Reaped = 0; Registered = 0; Inventory = 0; Target = $Target; LowWater = $LowWater; Rounds = 0; Storm = $false; DryRun = [bool]$DryRun }
  if (-not (Test-Path $wgcfDir)) { Write-Info 'no wgcf accounts directory'; return $empty }

  $mode = Get-WgcfActivationMode
  $canGrow = ($mode -eq 'wireguard' -or $mode -eq 'wg-quick')
  # 1:1 policy: shed the pile first. Accounts untouched past StaleAccountSec
  # are "not sure if working" by definition - purge them before classifying so
  # the probe budget goes to real candidates and unverified blocks never
  # accumulate. The active account, the pinned backups and the last-two floor
  # are honoured by Remove-WgcfAccount. A -DryRun must not delete anything.
  if (-not $DryRun) { [void](Invoke-WgcfStalePurge) }
  $clean = [int]@(Get-WgcfCleanAccounts).Count
  $debt = Read-WgcfRefillDebt
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) }).Count
  Write-Info ("inventory: clean={0} distinct-src={1} target={2} low-water={3} profiles={4} mode={5} debt={6}" -f $clean, @(Get-WgcfObservedPrefixes).Count, $Target, $LowWater, $profiles, $mode, $debt)

  if (-not (Test-WgcfInventoryRefillDue -Clean $clean -Target $Target -LowWater $LowWater -Debt $debt -Force:$Force)) {
    $why = if ($clean -ge $Target) { "at the stored target ({0})" -f $Target } else { "above the low-water mark ({0})" -f $LowWater }
    Write-Info ("inventory: {0} clean account(s) {1} - nothing to refill" -f $clean, $why)
    return [pscustomobject]@{ Tested = 0; Clean = 0; Reaped = 0; Registered = 0; Inventory = $clean; Target = $Target; LowWater = $LowWater; Rounds = 0; Storm = $false; DryRun = [bool]$DryRun }
  }

  if ($DryRun) {
    $deficit = [Math]::Max(0, $Target - $clean)
    $growRounds = 0
    $deficitLeft = Get-WgcfRefillNeed -Clean $clean -Target $Target -Debt $debt -Profiles $profiles -Ceiling $script:InventoryMax -MaxBatch ([int]$script:InventoryMax)
    while ($deficitLeft -gt 0 -and $growRounds -lt [int]$script:InventoryRounds) {
      $g = Get-WgcfGrowBatch -Existing 0 -Deficit $deficitLeft
      if ($g -le 0) { break }
      $deficitLeft -= $g
      $growRounds++
    }
    Write-Info ("inventory dry run: {0} clean (low {1}), debt {2} - refill due; deficit {3}, up to {4} registration round(s) of {5}, wireproxy sweep would classify untested accounts first" -f $clean, $LowWater, $debt, $deficit, $growRounds, $script:GrowBatch)
    return [pscustomobject]@{ Tested = 0; Clean = 0; Reaped = 0; Registered = 0; Inventory = $clean; Target = $Target; LowWater = $LowWater; Rounds = 0; Storm = $false; DryRun = $true }
  }

  if (-not (Get-WireproxyExe)) {
    Write-Err 'inventory: wireproxy is missing (run wgcf-download); no safe sweep without it'
    return $empty
  }

  $tested = 0
  $cleanFound = 0
  $reaped = 0
  $deleted = 0
  $registered = 0
  $rounds = 0
  $storm = $false
  # Serialize sweeps across processes (panel scheduler + a manual run).
  $invMutex = $null
  try {
    try {
      $invMutex = New-Object System.Threading.Mutex($false, $script:InventoryMutexName)
      $got = $false
      try { $got = $invMutex.WaitOne(0) }
      catch [System.Threading.AbandonedMutexException] { $got = $true }
      if (-not $got) {
        Write-Info 'inventory: another sweep is already running - yielding'
        return $empty
      }
    } catch { $invMutex = $null }
    # Two budgets: registration rounds (the expensive, rate-limited step the
    # operator bounds with InventoryRounds) and probe rounds, which are cheap and
    # only need enough calls to walk whatever is untested (Batch accounts each).
    # Counting a probe as a registration round used to stop a refill at one batch,
    # so a pool that dipped to the low-water mark crawled back instead of
    # returning to the target.
    $maxProbes = [Math]::Max(4, [int]$script:InventoryRounds * 2)
    $probes = 0
    while ($rounds -lt [int]$script:InventoryRounds -and $probes -lt $maxProbes) {
      $clean = [int]@(Get-WgcfCleanAccounts).Count
      $debt = Read-WgcfRefillDebt
      # -Force means re-classify untested/stale accounts even when the clean set
      # already meets the target; it does not force registration past the target.
      if (-not $Force -and $clean -ge $Target -and $debt -le 0) { break }
      # An operator pick outranks the refill: hand the wire over immediately and
      # leave the sweep for the next tick. Everything found so far stays stored.
      if (Test-WgcfUseRequestPending) {
        Write-Info 'inventory: a forced pick is pending - stopping the sweep so it can take the wire'
        break
      }

      # 1. Classify whatever is untested/stale. The userspace sweep deletes a real
      #    NET/429 account as it finds it and keeps the pool when the whole probe
      #    path is down (its own all-NET guard).
      $r = Invoke-WgcfParallelCheck -Model $Model -Batch $Batch
      if ($r -is [pscustomobject]) {
        $tested += [int]$r.Tested
        $cleanFound += [int]$r.Clean
        $reaped += [int]$r.Reaped
        $deleted += [int]$r.Dead
        if ([int]$r.Tested -ge 2 -and [bool]$r.ProbeDown) {
          Write-Warn 'inventory: every probe returned NET and the probe path is suspect - keeping accounts and stopping'
          $storm = $true
          break
        }
        if ([int]$r.Tested -gt 0) {
          $probes++
          # A confirmed-dead all-NET batch has already been reaped by the check.
          # Fall through to registration instead of re-probing the same leftovers
          # (the last-two guard can keep two of them) forever.
          if (-not ([int]$r.Clean -eq 0 -and [int]$r.Dead -eq [int]$r.Tested)) { continue }
        }
      }
      # 2. Nothing left to classify: register replacements if the pool owes a
      #    refill or is still below target. Debt from an account a rotation
      #    deleted (429 burn or dead block) is settled here too, so a crash that
      #    missed its end-of-pass refill is caught by the next inventory sweep.
      $clean = [int]@(Get-WgcfCleanAccounts).Count
      $debt = Read-WgcfRefillDebt
      if ($clean -ge $Target -and $debt -le 0) { break }
      if (-not $canGrow) {
        Write-Warn ("inventory: {0} clean, debt {1}, but growth needs WireGuard (mode: {2}) - not registering" -f $clean, $debt, $mode)
        break
      }
      $profilesNow = Get-WgcfProfileCount
      $grow = Get-WgcfRefillNeed -Clean $clean -Target $Target -Debt $debt -Profiles $profilesNow -Ceiling $script:InventoryMax -MaxBatch $script:GrowBatch
      if ($grow -le 0) {
        if ($debt -gt 0) { Write-Warn ("inventory: debt {0} held - pool is at the ceiling ({1})" -f $debt, $script:InventoryMax) }
        break
      }
      if (Test-WgcfUseRequestPending) {
        Write-Info 'inventory: a forced pick is pending - not registering a replacement batch'
        break
      }
      $rounds++
      $before = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-account.toml')) }).Count
      Write-Info ("inventory: {0} clean of {1} (debt {2}) - registering {3} replacement(s)" -f $clean, $Target, $debt, $grow)
      $ok = if ($script:RotatedRegisterEnabled -and (Test-Elevated)) { Wgcf-RegisterRotated -Add $grow } else { Wgcf-Register -Add $grow }
      $after = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-account.toml')) }).Count
      $added = [Math]::Max(0, $after - $before)
      $registered += $added
      if ($debt -gt 0 -and $added -gt 0) {
        $left = Pay-WgcfRefillDebt -Count $added
        Write-Info ("inventory: paid {0} of {1} refill debt; {2} still owed" -f $added, $debt, $left)
      }
      if (-not $ok -or $added -le 0) {
        Write-Warn 'inventory: registration added nothing (rate limited or failed) - stopping this sweep'
        break
      }
    }

    $cleanNow = [int]@(Get-WgcfCleanAccounts).Count
    $color = if ($cleanNow -ge $Target) { 'Green' } elseif ($cleanNow -ge $LowWater) { 'DarkYellow' } else { 'Yellow' }
    Write-Host ("[oc2api] inventory: clean={0}/{1} (low {2}) tested={3} clean-found={4} deleted={5} reaped={6} registered={7} rounds={8}{9}" -f `
        $cleanNow, $Target, $LowWater, $tested, $cleanFound, $deleted, $reaped, $registered, $rounds, $(if ($storm) { ' storm' } else { '' })) -ForegroundColor $color
    return [pscustomobject]@{
      Tested = $tested; Clean = $cleanFound; Deleted = $deleted; Reaped = $reaped; Registered = $registered
      Inventory = $cleanNow; Target = $Target; LowWater = $LowWater; Rounds = $rounds; Storm = $storm; DryRun = $false
    }
  } finally {
    if ($invMutex) {
      try { [void]$invMutex.ReleaseMutex() } catch {}
      try { $invMutex.Dispose() } catch {}
    }
  }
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

  # The reap above still runs (proven deaths are collected even while the probe
  # path is dark). Growth does not: a down path cannot classify anything, so the
  # refill sweep would only burn 120s ticks and rewrite the same all-NET verdict.
  # A manual -Force run ignores the window.
  if (-not $Force -and (Test-WgcfProbeBackoffActive)) {
    $bo = Read-WgcfProbeBackoff
    $leftMin = [int][Math]::Max(1, [Math]::Ceiling(([int64]$bo.Until - $now) / 60.0))
    $detail = if ($bo.Detail) { " ($($bo.Detail))" } else { '' }
    Write-Warn ("auto-scale: probe path down - WARP WireGuard endpoint unreachable (check outbound UDP 2408); skipping refill for ~{0}m{1}" -f $leftMin, $detail)
    return
  }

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
  # Refill is driven by the clean inventory, not by profile count or the scan
  # cursor. A profile directory that has never produced a fresh 200 is not an
  # asset: it is work. So the sweep classifies untested accounts (deleting the
  # ones that come back unreachable/burned), keeps the clean ones, and only
  # registers replacements when the clean set is below the low-water mark.
  # Creation is uncapped; the stored clean set is what the target bounds.
  $clean = [int]@(Get-WgcfCleanAccounts).Count
  $debt = Read-WgcfRefillDebt
  $profiles = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) })
  if (Test-WgcfInventoryRefillDue -Clean $clean -Target $script:InventoryTarget -LowWater $script:InventoryLowWater -Debt $debt -Force:$Force) {
    if ($debt -gt 0) {
      Write-Warn ("auto-scale: refill debt {0} - settling replacements (clean {1}/{2})" -f $debt, $clean, $script:InventoryTarget)
    } else {
      Write-Warn ("auto-scale: clean inventory {0} at or below low water {1} - refilling toward {2}" -f $clean, $script:InventoryLowWater, $script:InventoryTarget)
    }
    $rep = Repair-WgcfInventory -Model $Model -Force:$Force
    if ($rep -is [pscustomobject]) {
      if ([int]$rep.Registered -gt 0) {
        Write-Ok ("auto-scale: registered {0} replacement(s), inventory {1}/{2}" -f $rep.Registered, $rep.Inventory, $rep.Target)
      }
      if ($rep.Storm) {
        Write-WgcfProbeBackoff -Detail 'all-NET sweep, no healthy control account'
        Write-Warn ("auto-scale: probe path down - WARP WireGuard endpoint unreachable (check outbound UDP 2408); refill stopped without deleting accounts, pausing automatic retry for {0}m" -f [int]($script:EndpointBackoffSec / 60))
      } elseif ([int]$rep.Tested -gt 0) {
        Write-WgcfProbeBackoff -Clear
      }
    }
    if (Test-Path $burnLog) {
      Get-Content $burnLog | Where-Object {
        $parts = $_ -split "`t"
        if ($parts.Count -ge 2) { [int]$parts[0] -gt $cutoff }
      } | Set-Content $burnLog -Encoding UTF8
    }
    return
  }
  Write-Info ("auto-scale: clean inventory {0}/{1} (low {2}, {3} profile(s), distinct-src={4}, debt={5}, acctBurns={6}, modelBurns={7}, gateway status={8}) - not refilling" -f $clean, $script:InventoryTarget, $script:InventoryLowWater, $profiles.Count, @(Get-WgcfObservedPrefixes).Count, $debt, $acctBurns, $burnCount, $status)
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

  # Report the /64s the pool has actually egressed on (latest clean 200 per
  # account), not the profile Address prefixes. Cloudflare NATs the assigned /128
  # to an ephemeral public block, so the profile address says nothing about the
  # quota bucket, and two accounts behind the same egress /64 share one budget.
  $uniq = @(Get-WgcfObservedPrefixes)
  $profiles = if (Test-Path $wgcfDir) { @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'wgcf-profile.conf') }).Count } else { 0 }
  $live = Get-EgressPrefix
  Write-Host ("wgcf accounts with a profile: {0}   distinct observed egress /64s: {1}" -f $profiles, $uniq.Count) -ForegroundColor DarkGray
  foreach ($p in $uniq) { Write-Host "  $p" -ForegroundColor DarkGray }
  if ($live -and ($uniq -contains $live)) {
    Write-Warn ("live egress /64 {0} is shared by a stored-clean account" -f $live)
  }
  if ($uniq.Count -lt 2) {
    Write-Warn 'low observed exit diversity - run: wgcf-register 10'
  } else {
    Write-Ok 'observed exit diversity looks healthy'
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
  $knownBases = @("$apiUrl/v1", 'http://127.0.0.1:8083/v1')
  if ($ocProv -and $ocProv.options -and $ocProv.options.baseURL -and ($knownBases -notcontains [string]$ocProv.options.baseURL)) {
    DocWarn ('baseURL ' + $ocProv.options.baseURL + ' is not a known gateway/router lane')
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
    $isWarp = (($execName -ieq 'wscript.exe') -and ($taskArgs -match 'OpenCode_Unlimited\.vbs|warp-autostart\.ps1')) -or
              (($execName -ieq 'powershell.exe') -and ($taskArgs -match 'warp-autostart\.ps1|oc-unlimited-warp\.ps1|oc-unlimited-gui\.ps1')) -or
              (($execName -ieq 'cmd.exe') -and ($taskArgs -match 'OpenCode Unlimited WARP\.cmd'))
    if (-not $isWarp) { $issues += ('not recognized OC Unlimited autostart: ' + $execName + ' ' + $taskArgs) }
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
        # Anchor to the opencode-unlimited provider block. A global first-match
        # would overwrite another provider's credential if the file is reordered.
        $m = [regex]::Match($txt, '("opencode-unlimited"\s*:\s*\{.*?"apiKey"\s*:\s*")[^"]*(")', 'Singleline')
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

# ---- auto fix -------------------------------------------------------------
# Non-destructive one-shot repair for the config-drift failures that surface as
# "invalid local API key" in the TUI. Reuses the doctor's safe repairs (apiKey
# sync from config.json server_keys[0], pid, models.txt, temp leftovers), then
# verifies the gateway is healthy and a real chat probe answers. It never
# deletes accounts, clears session state, or rewrites keys outside those files.
function Invoke-AutoFix {
  Write-Info 'auto fix: running safe config repairs (doctor --fix)...'
  $docOk = $false
  try { $docOk = [bool](Show-Doctor -Fix) } catch { Write-Warn ('auto fix: doctor failed: ' + $_.Exception.Message) }

  # Confirm the gateway is up before probing; a down gateway is not a config
  # problem and should not be reported as one.
  $health = $null
  try { $health = Get-Health | ConvertFrom-Json } catch {}
  if (-not $health -or $health.ready -ne $true) {
    Write-Err 'auto fix: gateway is not ready (start it or check /healthz)'
    return $false
  }
  Write-Ok 'auto fix: gateway health ready=true'

  # The config that broke this was opencode.jsonc drifting from config.json.
  # Show-Doctor -Fix syncs the apiKey, so a live chat probe now exercises the
  # gateway path. A 200 is a clean answer; a 429 still proves the key was
  # accepted and the request reached upstream (only the free quota is spent),
  # so config is healthy and rotation - not repair - is what is needed. An ERR
  # means the request never reached upstream and is a real remaining failure.
  $probe = Test-ChatRaw 'deepseek-v4.1-flash-free'
  if ($probe -eq '429') {
    Write-Warn 'auto fix: config healthy; upstream free limit reached - rotate the egress block to resume chat'
  } elseif ($probe -ne '200') {
    Write-Err ('auto fix: live chat probe failed (' + $probe + ') - gateway/egress did not answer')
    return $false
  } else {
    Write-Ok 'auto fix: gateway healthy and chat probe answered PONG'
  }
  if (-not $docOk) { Write-Warn 'auto fix: some doctor checks still fail - run Doctor for detail' }
  else { Write-Ok 'auto fix: config consistency checks pass' }
  return $true
}

# ---- support bundle ------------------------------------------------------
$queueUrl     = 'http://127.0.0.1:8082'
$queuePidFile = Join-Path $root 'oc-queue.pid'
$queueScript  = Join-Path $root 'queue-proxy.mjs'
$routerUrl     = 'http://127.0.0.1:8083'
# Share the router wrapper's state namespace so the watchdog and oc2api.ps1
# cannot both think they own (or fail to own) the same 8083 instance.
$routerStateDir = Join-Path $env:LOCALAPPDATA 'oc-unlimited\router'
$routerPidFile = Join-Path $routerStateDir 'router.pid'
# tools\router-watch.ps1 gates on the legacy root path. Publish to both so a
# router started from here is still visible to the watchdog (and a missing
# legacy file can never silently disable revive).
$routerLegacyPidFile = Join-Path $root 'oc-router.pid'

function Set-RouterPid([int]$Id) {
  foreach ($p in @($routerPidFile, $routerLegacyPidFile)) {
    if (-not $p) { continue }
    try {
      $dir = Split-Path -Parent $p
      if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
      [IO.File]::WriteAllText($p, ([string]$Id + "`n"))
    } catch {}
  }
}

function Remove-RouterPidFiles {
  foreach ($p in @($routerPidFile, $routerLegacyPidFile)) {
    if ($p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
  }
}
$routerScript  = Join-Path $root 'tools\model-router.mjs'
$scheduleName = 'OpenCode Unlimited Self-Test'

function Protect-Text([string]$Text) {
  if ($null -eq $Text) { return '' }
  $t = $Text
  $t = [regex]::Replace($t, '(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----', '<redacted-private-key>')
  $t = [regex]::Replace($t, '(?im)(PrivateKey\s*=\s*)[^\r\n]+', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)(Bearer\s+)[A-Za-z0-9._\-]{4,}', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)("X-MCP-Auth"\s*:\s*)"[^"]+"', '$1"<redacted>"')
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
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt 10) {
    $s = Get-QueueStats
    if ($s) {
      # Publish the PID only after the listener answers: a stale PID from a
      # failed bind makes status lie and stop kill nothing.
      if ($proc.HasExited) { Write-Err 'queue proxy exited before it answered'; return $false }
      $proc.Id | Set-Content $queuePidFile -Encoding ASCII
      Write-Ok ("queue proxy ready (PID {0}, concurrency {1}, maxDepth {2})" -f $proc.Id, $s.concurrency, $s.maxDepth)
      return $true
    }
    if ($proc.HasExited) { Write-Err 'queue proxy exited before it answered'; return $false }
    Start-Sleep -Milliseconds 250
  }
  try { if (-not $proc.HasExited) { Stop-ProcessHard -ProcessId $proc.Id | Out-Null } } catch {}
  Write-Err "queue proxy did not answer within 10s (see $queueLog)"
  return $false
}

function Stop-QueueProxy {
  $q = Get-QueuePid
  if ($q) { Stop-ProcessHard -ProcessId $q | Out-Null }
  $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'queue-proxy\.mjs' })
  foreach ($p in $procs) { Stop-ProcessHard -ProcessId ([int]$p.ProcessId) | Out-Null }
  Start-Sleep -Milliseconds 300
  $left = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'queue-proxy\.mjs' })
  if ($left.Count -gt 0) {
    Write-Err ("queue proxy still running ({0} process(es)); PID file kept" -f $left.Count)
    return $false
  }
  if (Test-Path $queuePidFile) { Remove-Item $queuePidFile -Force -ErrorAction SilentlyContinue }
  if ($q -or $procs.Count -gt 0) { Write-Ok ("queue proxy stopped ({0} process(es))" -f [Math]::Max([int]$procs.Count, $(if($q){1}else{0}))) }
  else { Write-Info 'queue proxy is not running' }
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
    else { Write-Info 'opencode.jsonc baseURL -> gateway (8090); run "queue on" to route through the queue' }
  }
  return [bool]$s
}

function Set-QueueBaseUrl([int]$Port) {
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (-not (Test-Path $ocJsonc)) { Write-Err "opencode.jsonc not found at $ocJsonc"; return $false }
  $txt = [IO.File]::ReadAllText($ocJsonc)
  $m = [regex]::Match($txt, '("baseURL"\s*:\s*")http://127\.0\.0\.1:80(80|82|83)(/v1)(")')
  if (-not $m.Success) { Write-Err 'no provider baseURL matching http://127.0.0.1:80xx/v1 in opencode.jsonc'; return $false }
  if (('80' + $m.Groups[2].Value) -eq [string]$Port) { Write-Info ("baseURL already points at port {0}" -f $Port); return $true }
  $newVal = $m.Groups[1].Value + 'http://127.0.0.1:' + $Port + '/v1' + $m.Groups[4].Value
  $txt2 = $txt.Remove($m.Index, $m.Length).Insert($m.Index, $newVal)
  [IO.File]::WriteAllText($ocJsonc, $txt2, (New-Object System.Text.UTF8Encoding($false)))
  Write-Ok ("opencode.jsonc baseURL -> http://127.0.0.1:{0}/v1 (restart the TUI to apply)" -f $Port)
  return $true
}

# ---- model router (external Node sidecar) --------------------------------
function Get-RouterPid {
  if (-not (Test-Path $routerPidFile)) { return $null }
  [int]$q = 0
  $raw = ((Get-Content $routerPidFile -Raw -ErrorAction SilentlyContinue) -as [string])
  if ($raw -and [int]::TryParse($raw.Trim(), [ref]$q)) {
    # A recycled PID must not be mistaken for the router and killed.
    $ci = Get-CimInstance Win32_Process -Filter "ProcessId=$q" -ErrorAction SilentlyContinue
    if ($ci -and $ci.Name -eq 'node.exe' -and $ci.CommandLine -match 'model-router\.mjs') { return $q }
  }
  return $null
}

function Get-RouterStats {
  try {
    return (Invoke-RestMethod -Uri "$routerUrl/_router" -TimeoutSec 3 -ErrorAction Stop)
  } catch { return $null }
}

function Start-ModelRouter {
  if (-not (Test-Path $routerScript)) { Write-Err "model-router.mjs missing at $routerScript"; return $false }
  if (Get-RouterStats) { Write-Ok "model router already running on $routerUrl"; return $true }
  $node = Get-Command node -ErrorAction SilentlyContinue
  if (-not $node) { Write-Err 'node is not on PATH (model router needs Node.js)'; return $false }
  if (-not (Test-Path -LiteralPath $routerStateDir)) { New-Item -ItemType Directory -Path $routerStateDir -Force | Out-Null }
  $routerLog = Join-Path $routerStateDir 'router.log'
  $saved = @{}
  foreach ($k in @('OC_ROUTER_LISTEN','OC_ROUTER_STATE','OC_ROUTER_LOG','OC_ROUTER_RESET')) { $saved[$k] = [Environment]::GetEnvironmentVariable($k,'Process') }
  $env:OC_ROUTER_LISTEN = '127.0.0.1:8083'
  $env:OC_ROUTER_STATE = Join-Path $routerStateDir 'router-state.json'
  $env:OC_ROUTER_LOG = $routerLog
  # Never let the router's exhaustion path churn the system WARP identity from
  # this wrapper - same policy as tools\model-router.ps1.
  $env:OC_ROUTER_RESET = '0'
  try {
    $proc = Start-Process -FilePath $node.Source -ArgumentList @($routerScript) -WorkingDirectory $root -WindowStyle Hidden -PassThru
  } catch {
    foreach ($k in $saved.Keys) { if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $saved[$k] } }
    Write-Err ('model router start failed: ' + $_.Exception.Message); return $false
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    while ($sw.Elapsed.TotalSeconds -lt 10) {
      $s = Get-RouterStats
      if ($s) {
        # Publish the PID only once the listener answers - same rule as the queue
        # proxy. An early write lets two overlapping starters both pass the
        # "already running" check and leaves a dead PID when the loser fails bind.
        if ($proc.HasExited) { Write-Err 'model router exited before it answered'; return $false }
        Set-RouterPid $proc.Id
        Write-Ok ("model router ready (PID {0}, models {1})" -f $proc.Id, @($s.models).Count)
        return $true
      }
      if ($proc.HasExited) { Write-Err 'model router exited before it answered'; return $false }
      Start-Sleep -Milliseconds 250
    }
    try { if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
    Write-Err "model router did not answer within 10s (see $routerLog)"
    return $false
  } finally {
    foreach ($k in $saved.Keys) { if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $saved[$k] } }
  }
}

function Stop-ModelRouter {
  $q = Get-RouterPid
  if ($q) {
    Stop-ProcessHard -ProcessId $q | Out-Null
    Start-Sleep -Milliseconds 300
    if (-not (Get-Process -Id $q -ErrorAction SilentlyContinue)) {
      Remove-RouterPidFiles
      Write-Ok ("model router stopped (PID {0})" -f $q)
      return $true
    }
  }
  $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'model-router\.mjs' })
  foreach ($p in $procs) { Stop-ProcessHard -ProcessId ([int]$p.ProcessId) | Out-Null }
  Start-Sleep -Milliseconds 300
  $left = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'model-router\.mjs' })
  if ($left.Count -gt 0) {
    Write-Err ("model router still running ({0} process(es)); PID file kept" -f $left.Count)
    return $false
  }
  Remove-RouterPidFiles
  if ($q -or $procs.Count -gt 0) { Write-Ok ("model router stopped ({0} process(es))" -f [Math]::Max([int]$procs.Count, $(if($q){1}else{0}))) }
  else { Write-Info 'model router is not running' }
  return $true
}

function Show-RouterStatus {
  $s = Get-RouterStats
  $q = Get-RouterPid
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (-not $s) {
    Write-Warn ("model router is not responding on {0}" -f $routerUrl)
    if ($q) { Write-Info ("stale oc-router.pid (PID {0})" -f $q) }
  } else {
    $open = @($s.models | Where-Object { $_.state -eq 'open' }).Count
    Write-Ok ("model router {0} (PID {1}, {2}/{3} open)" -f $routerUrl, $q, $open, @($s.models).Count)
    if ($s.reset) {
      $resetState = if ($s.reset.enabled) { 'on' } else { 'off' }
      Write-Host ("reset={0} last={1} attempts={2} refused={3}" -f $resetState, $s.reset.lastResult, $s.reset.attempts, $s.reset.refused) -ForegroundColor DarkGray
    }
  }
  if (Test-Path $ocJsonc) {
    $txt = Get-Content $ocJsonc -Raw
    if ($txt -match '127\.0\.0\.1:8083') { Write-Ok 'opencode.jsonc baseURL -> router (8083)' }
    else { Write-Info 'opencode.jsonc baseURL -> gateway (8090); run "router on" to route through the router' }
  }
  return [bool]$s
}

function Set-RouterBaseUrl([int]$Port) {
  $ocJsonc = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (-not (Test-Path $ocJsonc)) { Write-Err "opencode.jsonc not found at $ocJsonc"; return $false }
  $txt = [IO.File]::ReadAllText($ocJsonc)
  $m = [regex]::Match($txt, '("baseURL"\s*:\s*")http://127\.0\.0\.1:80(80|82|83)(/v1)(")')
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
# A resume runs headless, but opencode's default transport is the shared
# background service - the same one every interactive client is attached to. A
# run without --standalone therefore lands in the live session and is rendered
# in the user's own terminal as if they had typed it. Keep the resume on a
# private server so it can only ever touch the database.
function New-SessionResumeArgs {
  param([string]$SessionId, [string]$Message)
  return @('run', '--standalone', '-s', $SessionId, '--auto', '--format', 'json', $Message)
}

# Every opencode.exe command line on the box, so the caller can tell a client
# holding a session from a server or a headless run.
function Get-InteractiveClientCommandLines {
  $lines = New-Object System.Collections.Generic.List[string]
  try {
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction Stop)) {
      $cl = [string]$p.CommandLine
      if ($cl) { [void]$lines.Add($cl) }
    }
  } catch {}
  return @($lines.ToArray())
}

# A session an interactive client is holding belongs to the user: the resumed
# prompt would surface the moment they look at it, and the client is already
# able to finish the turn itself. Only an explicitly attached client names the
# session on its command line, so that is the whole signal. `serve` and `run`
# are the server and headless paths - never a client.
function Test-SessionHeldByInteractiveClient {
  param([string]$SessionId, [string[]]$CommandLines)
  if (-not $SessionId) { return $false }
  $needle = [regex]::Escape($SessionId)
  foreach ($cl in @($CommandLines)) {
    if (-not $cl) { continue }
    if ($cl -notmatch '(?i)opencode') { continue }
    if ($cl -match '(?i)(^|[\s"])serve([\s"]|$)') { continue }
    if ($cl -match '(?i)(^|[\s"])run([\s"]|$)') { continue }
    if ($cl -match $needle) { return $true }
  }
  return $false
}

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
  # Leave a session the user has open alone. The check runs before the gateway
  # probe so a skip never costs a start.
  if (Test-SessionHeldByInteractiveClient -SessionId $SessionID -CommandLines @(Get-InteractiveClientCommandLines)) {
    Write-Info ("session {0} is open in an interactive client - not resuming" -f $SessionID)
    # Console.Out bypasses the PowerShell pipeline, so the redirected stdout
    # still carries the marker without polluting the return value.
    [Console]::Out.WriteLine('{"type":"skip","reason":"session open in an interactive client"}')
    return 0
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
    $resumeArgs = New-SessionResumeArgs -SessionId $SessionID -Message $Message
    & $oc @resumeArgs 2>&1 | Out-Host
    $code = [int]$LASTEXITCODE
  } finally { Pop-Location }
  if ($code -eq 0) { Write-Ok 'session resume finished' }
  else { Write-Warn ("session resume exited {0}" -f $code) }
  return $code
}

# The panel's message ledger records per-minute success counts. Reading it is
# free and tells an agent whether completions actually happened - no liveness
# check can. Kept here so `state` does not need the panel to answer.
function Get-LastCompletionStamp {
  param([string]$Path = (Join-Path $wgcfDir 'message-ledger.jsonl'), [int64]$Now = 0)
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $bestAt = ''
  $bestUnix = [int64]0
  foreach ($ln in @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
    try {
      $o = $ln | ConvertFrom-Json
      if (-not $o -or -not $o.minute) { continue }
      if ([int]$o.success -le 0) { continue }
      $u = [DateTimeOffset]::Parse([string]$o.minute).ToUniversalTime().ToUnixTimeSeconds()
      if ($u -gt $bestUnix) { $bestUnix = $u; $bestAt = [string]$o.minute }
    } catch {}
  }
  if (-not $bestAt) { return $null }
  $age = [int64]($Now - $bestUnix)
  [pscustomobject]@{ at = $bestAt; ageSec = [int]$age; stale = [bool]($age -gt 3600) }
}

# Safe-patch backups are the rollback material; keep the newest N and drop the
# rest. Never touches anything outside the backup directory.
function Rotate-Backups {
  param([string]$Path = (Join-Path $root 'backups'), [int]$Keep = 50, [switch]$DryRun)
  if (-not (Test-Path -LiteralPath $Path)) { return 0 }
  $files = @(Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
  if ($files.Count -le $Keep) { return 0 }
  $drop = @($files | Select-Object -Skip $Keep)
  if (-not $DryRun) { foreach ($f in $drop) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } }
  return [int]$drop.Count
}

# ---- explicit state model ----------------------------------------------
# The app is a set of cooperating state machines that used to be implicit in
# scattered booleans, log strings and files. This table names every machine, its
# legal states and the component that owns it. It is documentation-as-data: the
# `state` command, the snapshot and the regression tests all read the same rows,
# so a machine cannot be renamed in one place and forgotten in another. Nothing
# here changes behaviour; it observes and names what the engines already do.
$script:StateMachines = @(
  [pscustomobject]@{ Name = 'gateway';         Scope = 'engine';     States = @('stopped', 'starting', 'ready', 'draining', 'degraded');                 Summary = 'gateway process and /healthz readiness' }
  [pscustomobject]@{ Name = 'lane';            Scope = 'engine';     States = @('usque', 'warp', 'wgcf', 'direct', 'degraded');                            Summary = 'which egress path currently carries model traffic' }
  [pscustomobject]@{ Name = 'wgcfTunnel';      Scope = 'engine';     States = @('active', 'stale', 'none');                                                Summary = 'WireGuard account tunnel vs warp-cli' }
  [pscustomobject]@{ Name = 'route';           Scope = 'supervisor'; States = @('wgcf', 'warp', 'warp-proxy', 'warp-proxy-degraded', 'degraded', 'unknown'); Summary = 'warp-failover route ownership' }
  [pscustomobject]@{ Name = 'inventory';       Scope = 'engine';     States = @('healthy', 'refill-due', 'sweeping');                                      Summary = 'clean wgcf account pool' }
  [pscustomobject]@{ Name = 'queue';           Scope = 'engine';     States = @('off', 'listening', 'busy', 'overflow');                                   Summary = 'node queue proxy' }
  [pscustomobject]@{ Name = 'scheduler';       Scope = 'panel';      States = @('off', 'idle', 'due', 'rotating');                                         Summary = 'direct-lane wgcf rotation scheduler' }
  [pscustomobject]@{ Name = 'pending';         Scope = 'panel';      States = @('idle', 'queued', 'running-user', 'running-background');                   Summary = 'panel command pipeline' }
  [pscustomobject]@{ Name = 'egressRecovery';  Scope = 'panel';      States = @('inactive', 'armed', 'holding', 'released', 'preempted', 'timeout');       Summary = '429 egress recovery gate' }
  [pscustomobject]@{ Name = 'freeUsage';       Scope = 'panel';      States = @('off', 'idle', 'busy', 'recovered');                                       Summary = 'free-usage resume watcher' }
  [pscustomobject]@{ Name = 'restartContinue'; Scope = 'panel';      States = @('idle', 'restarting', 'waiting', 'probing', 'done');                       Summary = 'restart + continue flow' }
  [pscustomobject]@{ Name = 'window';          Scope = 'panel';      States = @('visible', 'hidden', 'minimized', 'tray', 'restoring');                     Summary = 'panel window / tray visibility' }
  [pscustomobject]@{ Name = 'sessionPicker';   Scope = 'panel';      States = @('idle', 'loading', 'ready', 'error');                                      Summary = 'opencode.db session picker' }
)

# One row in the snapshot. Scope comes from the registry; healthy is decided per
# state so a consumer can gate on a single boolean instead of re-implementing the
# table. Unknown states are never healthy - the honest answer beats a guess.
function New-MachineState {
  param([string]$Name, [string]$State, [string]$Detail = '', [string]$Next = '')
  $def = @($script:StateMachines | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
  $scope = if ($def) { [string]$def.Scope } else { 'unknown' }
  $healthy = switch ($State) {
    'ready'              { $true }
    'active'             { $true }
    'usque'              { $true }
    'direct'             { $true }
    'none'               { $true }
    'healthy'            { $true }
    'listening'          { $true }
    'off'                { $true }
    'idle'               { $true }
    'wgcf'               { $true }
    'warp'               { $true }
    'busy'               { $true }
    'sweeping'           { $true }
    'rotating'           { $true }
    'armed'              { $true }
    'holding'            { $true }
    'released'           { $true }
    'recovered'          { $true }
    'restarting'         { $true }
    'waiting'            { $true }
    'probing'            { $true }
    'done'               { $true }
    'visible'            { $true }
    'hidden'             { $true }
    'minimized'          { $true }
    'tray'               { $true }
    'restoring'          { $true }
    'running-user'       { $true }
    'running-background' { $true }
    'queued'             { $true }
    'loading'            { $true }
    default              { $false }
  }
  [pscustomobject]@{
    name          = $Name
    scope         = $scope
    state         = $State
    healthy       = [bool]$healthy
    informational = $false
    detail        = $Detail
    next          = $Next
  }
}

# One read-only answer to "which egress path is carrying model traffic, and is it
# actually carrying?". This decides nothing and writes nothing: callers render it.
# Owner order matches the real precedence (usque lane first, then the gateway's
# own WARP pool, then a wgcf wire tunnel, else the host's direct route).
function Get-LaneState {
  param([hashtable]$Signals = @{})
  $sig = { param($k, $d) if ($Signals.ContainsKey($k) -and $null -ne $Signals[$k]) { $Signals[$k] } else { $d } }
  $ready = [bool](& $sig 'Ready' $false)
  $warpEnabled = [bool](& $sig 'WarpEnabled' $false)
  $warpBlock = [bool](& $sig 'WarpBlock' $true)
  $tunnel = [string](& $sig 'TunnelStatus' 'Missing')
  $warpCli = [bool](& $sig 'WarpCliConnected' $false)
  $usque = & $sig 'UsqueState' $null
  $usqueEnabled = [bool]($usque -and $usque.PSObject.Properties['enabled'] -and [bool]$usque.enabled)
  $usqueAlive = [bool](& $sig 'UsqueAlive' $false)
  $exits = if ($usque) { @($usque.exits).Count } else { 0 }
  $ph = [int](& $sig 'ProxyHealthy' -1)
  $pt = [int](& $sig 'ProxyTotal' 0)
  # With a proxy list, at least one healthy proxy must carry; without one the
  # gateway routes directly, so readiness is the only proof available.
  $carry = if ($pt -gt 0) { $ph -gt 0 } else { $ready }
  $owner = 'direct'
  $detail = ''
  $next = ''
  if ($usqueEnabled) {
    $owner = 'usque'
    $detail = ('usque {0} exit(s), proxies {1}/{2}' -f $exits, $ph, $pt)
    if ($usqueAlive -and $carry) { $next = '' } elseif (-not $usqueAlive) { $next = 'oc2api.ps1 usque-maintain' }
    else { $next = 'check the usque exits / gateway proxy health' }
  } elseif ($warpEnabled -and $warpBlock) {
    $owner = 'warp'
    $detail = ('gateway WARP pool, proxies {0}/{1}' -f $ph, $pt)
    if (-not $ready) { $next = 'oc2api.ps1 warp-diag' }
  } elseif ($tunnel -eq 'Running' -and -not $warpCli) {
    $owner = 'wgcf'
    $detail = ('wgcf tunnel, proxies {0}/{1}' -f $ph, $pt)
    if (-not $ready) { $next = 'oc2api.ps1 wgcf-resume' }
  } else {
    $owner = 'direct'
    $detail = if ($pt -gt 0) { ('direct, proxies {0}/{1}' -f $ph, $pt) } else { 'direct (no proxy list)' }
    if (-not $ready) { $next = 'oc2api.ps1 start' }
  }
  $healthy = $ready -and $carry -and ($owner -ne 'usque' -or $usqueAlive)
  [pscustomobject]@{
    owner          = $owner
    healthy        = [bool]$healthy
    detail         = $detail
    next           = $next
    alive          = $usqueAlive
    exits          = [int]$exits
    proxiesHealthy = [int]$ph
    proxiesTotal   = [int]$pt
  }
}

# Pure classifier: it only reads the supplied signal bag, so tests can drive
# every transition without a gateway, tunnel or panel. Unknown keys fall back to
# a conservative default instead of throwing.
function Get-StateSnapshot {
  param([hashtable]$Signals = @{})
  $sig = { param($k, $d) if ($Signals.ContainsKey($k) -and $null -ne $Signals[$k]) { $Signals[$k] } else { $d } }
  $machines = New-Object System.Collections.ArrayList

  $gwPid = [int](& $sig 'Pid' 0)
  $ready = [bool](& $sig 'Ready' $false)
  $reachable = [bool](& $sig 'HealthReachable' ($gwPid -ne 0))
  $warpEnabled = [bool](& $sig 'WarpEnabled' $false)
  $warpBlock = [bool](& $sig 'WarpBlock' $true)
  if ($gwPid -eq 0) {
    [void]$machines.Add((New-MachineState 'gateway' 'stopped' 'no pid file or process' 'oc2api.ps1 start'))
  } elseif ($ready) {
    if ($warpEnabled -and -not $warpBlock) {
      [void]$machines.Add((New-MachineState 'gateway' 'degraded' 'warp.enabled but /healthz has no warp block' 'oc2api.ps1 warp-diag'))
    } else {
      [void]$machines.Add((New-MachineState 'gateway' 'ready' ("ready (PID {0})" -f $gwPid) ''))
    }
  } elseif ($reachable) {
    [void]$machines.Add((New-MachineState 'gateway' 'draining' 'responding but not ready (exits exhausted)' 'wait for drain or oc2api.ps1 restart'))
  } else {
    [void]$machines.Add((New-MachineState 'gateway' 'starting' ("process up (PID {0}) but /healthz not reachable" -f $gwPid) 'wait up to 90s, then oc2api.ps1 restart'))
  }

  $tunnel = [string](& $sig 'TunnelStatus' 'Missing')
  $warpCli = [bool](& $sig 'WarpCliConnected' $false)
  $ws = & $sig 'WgcfState' $null
  $activeAcct = ''
  if ($ws -and $ws.PSObject.Properties['active']) { $activeAcct = [string]$ws.active }
  if ($tunnel -eq 'Running' -and -not $warpCli) {
    [void]$machines.Add((New-MachineState 'wgcfTunnel' 'active' (("WireGuard tunnel up{0}" -f $(if ($activeAcct) { " (account $activeAcct)" } else { '' }))) ''))
  } elseif ($activeAcct) {
    [void]$machines.Add((New-MachineState 'wgcfTunnel' 'stale' ("recorded account {0} but the tunnel is not running" -f $activeAcct) 'oc2api.ps1 wgcf-resume'))
  } else {
    [void]$machines.Add((New-MachineState 'wgcfTunnel' 'none' 'no wgcf tunnel recorded or running' ''))
  }

  $routeMode = [string](& $sig 'RouteMode' 'unknown')
  $routeFail = [int](& $sig 'RouteFailures' 0)
  $routeState = switch ($routeMode) {
    'wgcf'                { 'wgcf' }
    'warp'                { 'warp' }
    'warp-proxy'          { 'warp-proxy' }
    'warp-proxy-degraded' { 'warp-proxy-degraded' }
    'degraded'            { 'degraded' }
    'wgcf-degraded'       { 'degraded' }
    default               { 'unknown' }
  }
  $routeNext = switch ($routeState) {
    'degraded'            { 'oc2api.ps1 warp-diag' }
    'warp-proxy-degraded' { 'check warp-cli status; probe socks5h://127.0.0.1:40000' }
    'unknown'             { 'run warp-failover.ps1 once' }
    default               { '' }
  }
  [void]$machines.Add((New-MachineState 'route' $routeState ("mode {0}, failures {1}" -f $routeMode, $routeFail) $routeNext))

  $clean = [int](& $sig 'Clean' 0)
  $debt = [int](& $sig 'Debt' 0)
  $target = [int](& $sig 'Target' 5)
  $lowWater = [int](& $sig 'LowWater' 4)
  $sweeping = [bool](& $sig 'Sweeping' $false)
  if ($sweeping) {
    [void]$machines.Add((New-MachineState 'inventory' 'sweeping' ("clean {0}/{1}, debt {2}" -f $clean, $target, $debt) ''))
  } elseif ($debt -gt 0 -or $clean -le $lowWater) {
    [void]$machines.Add((New-MachineState 'inventory' 'refill-due' ("clean {0}/{1} (low-water {2}), debt {3}" -f $clean, $target, $lowWater, $debt) 'oc2api.ps1 autoscale'))
  } else {
    [void]$machines.Add((New-MachineState 'inventory' 'healthy' ("clean {0}/{1}, debt {2}" -f $clean, $target, $debt) ''))
  }

  $queuePid = [int](& $sig 'QueuePid' 0)
  $qs = & $sig 'QueueStats' $null
  if ($queuePid -eq 0) {
    [void]$machines.Add((New-MachineState 'queue' 'off' 'queue proxy not running' ''))
  } elseif (-not $qs) {
    [void]$machines.Add((New-MachineState 'queue' 'listening' ("proxy PID {0}, /_queue unreadable" -f $queuePid) 'oc2api.ps1 queue status'))
  } elseif ([int]$qs.rejected -gt 0) {
    [void]$machines.Add((New-MachineState 'queue' 'overflow' ("rejected {0}, peak queued {1}" -f $qs.rejected, $qs.peakQueued) 'raise queue depth or lower concurrency'))
  } elseif ([int]$qs.queued -gt 0 -or [int]$qs.active -gt 0) {
    [void]$machines.Add((New-MachineState 'queue' 'busy' ("active {0}, queued {1}" -f $qs.active, $qs.queued) ''))
  } else {
    [void]$machines.Add((New-MachineState 'queue' 'listening' ("active 0, queued 0 (PID {0})" -f $queuePid) ''))
  }

  # Panel-owned machines are published by the GUI to wgcf-accounts\panel-state.json
  # every status tick. When the panel is closed the state is honestly unknown
  # instead of a stale guess.
  $panel = & $sig 'Panel' $null
  $panelVal = {
    param($obj, $name)
    if ($obj -and $obj.PSObject.Properties[$name] -and $null -ne $obj.$name) { return $obj.$name }
    return $null
  }
  $hasSchedSignal = $Signals.ContainsKey('SchedulerOn')
  $schedOn = [bool](& $sig 'SchedulerOn' $false)
  $schedReported = if ($null -ne $panel) { & $panelVal $panel 'scheduler' } else { $null }
  if ($schedReported -and $schedReported.state) {
    [void]$machines.Add((New-MachineState 'scheduler' ([string]$schedReported.state) ([string]$schedReported.detail) ''))
  } elseif ($hasSchedSignal -and -not $schedOn) {
    [void]$machines.Add((New-MachineState 'scheduler' 'off' 'scheduler disabled in gui-state' ''))
  } else {
    $schedRow = New-MachineState 'scheduler' 'unknown' 'panel not publishing (scheduler only runs in the panel)' ''
    $schedRow.healthy = $true
    $schedRow.informational = $true
    [void]$machines.Add($schedRow)
  }

  # Panel-owned machines are informational when the panel is not publishing: a
  # closed panel is not a fault, so they must not inflate the "needs attention"
  # count. They still appear in the snapshot with an honest state.
  $panelMissing = ($null -eq $panel)
  foreach ($name in @('pending', 'egressRecovery', 'freeUsage', 'restartContinue', 'window', 'sessionPicker')) {
    $reported = if (-not $panelMissing) { & $panelVal $panel $name } else { $null }
    $st = if ($reported -and $reported.state) { [string]$reported.state } elseif ($reported -is [string]) { [string]$reported } else { 'unknown' }
    $detail = ''
    $next = ''
    if ($reported -and $reported.detail) { $detail = [string]$reported.detail }
    if ($name -eq 'pending' -and $st -like 'running-*') { $next = 'wait, or Cancel in the panel' }
    elseif ($name -eq 'sessionPicker' -and $st -eq 'error') { $next = 'install Python 3 (picker needs sqlite3)' }
    $row = New-MachineState $name $st $detail $next
    if ($panelMissing) {
      $row.state = 'unknown'
      $row.healthy = $true
      $row.informational = $true
      $row.detail = 'panel not running - state not published'
      $row.next = ''
    }
    [void]$machines.Add($row)
  }

  $lane = Get-LaneState -Signals $Signals
  $laneRow = New-MachineState 'lane' $lane.owner $lane.detail $lane.next
  $laneRow.healthy = [bool]$lane.healthy
  [void]$machines.Add($laneRow)

  $unhealthy = @($machines | Where-Object { -not $_.healthy }).Count
  $informational = @($machines | Where-Object { $_.informational }).Count
  $completion = if ($Signals.ContainsKey('CompletionStamp')) { $Signals['CompletionStamp'] } else { try { Get-LastCompletionStamp } catch { $null } }
  [pscustomobject]@{
    generated     = (Get-Date).ToString('o')
    healthy       = [int]($machines.Count - $unhealthy)
    unhealthy     = [int]$unhealthy
    informational = [int]$informational
    completion    = $completion
    machines      = @($machines)
  }
}

# Best-effort live signal gatherer. Every read is guarded so a missing file or a
# closed panel degrades to a default instead of failing the whole snapshot.
function Get-StateSignals {
  $s = @{}
  try { $s.Pid = [int](Get-GatewayPid) } catch { $s.Pid = 0 }
  $h = ''
  try { $h = [string](Get-Health) } catch { $h = '' }
  $s.HealthReachable = [bool]($h -and $h.Trim())
  $s.Ready = [bool]($h -match '"ready"\s*:\s*true')
  try {
    if ($h) {
      $j = $h | ConvertFrom-Json
      $s.WarpBlock = [bool]$j.warp
      if ($j.proxies) {
        try { $s.ProxyHealthy = [int]$j.proxies.healthy } catch { $s.ProxyHealthy = -1 }
        try { $s.ProxyTotal = [int]$j.proxies.total } catch { $s.ProxyTotal = 0 }
      }
    }
  } catch {}
  try { $s.WarpEnabled = [bool](Get-GatewayWarpEnabled) } catch { $s.WarpEnabled = $false }
  try { $s.TunnelStatus = [string](Get-WgcfTunnelServiceStatus) } catch { $s.TunnelStatus = 'Missing' }
  try { $s.WgcfState = Read-WgcfState } catch { $s.WgcfState = $null }
  # Read-only lane signals: the state file and whether any usque exit is alive.
  # These never start, stop or rotate the lane.
  try { $s.UsqueState = Read-UsqueState } catch { $s.UsqueState = $null }
  try { $s.UsqueAlive = [bool](Test-UsqueLaneActive) } catch { $s.UsqueAlive = $false }
  try {
    $rs = $null
    $rsp = Join-Path $root 'warp-failover-state.json'
    if (Test-Path -LiteralPath $rsp) { $rs = Get-Content -LiteralPath $rsp -Raw -ErrorAction Stop | ConvertFrom-Json }
    if ($rs) { $s.RouteMode = [string]$rs.mode; $s.RouteFailures = [int]$rs.failures } else { $s.RouteMode = 'unknown'; $s.RouteFailures = 0 }
  } catch { $s.RouteMode = 'unknown'; $s.RouteFailures = 0 }
  try { $s.Clean = [int]@(Get-WgcfCleanInventory).Count } catch { $s.Clean = 0 }
  try { $s.Debt = [int](Read-WgcfRefillDebt) } catch { $s.Debt = 0 }
  $s.Target = [int]$script:InventoryTarget
  $s.LowWater = [int]$script:InventoryLowWater
  try {
    $inv = New-Object System.Threading.Mutex($false, 'Local\OCUnlimitedInventory')
    $free = $inv.WaitOne(0)
    $s.Sweeping = -not $free
    if ($free) { try { $inv.ReleaseMutex() } catch {} }
    $inv.Dispose()
  } catch { $s.Sweeping = $false }
  try { $s.QueuePid = [int](Get-QueuePid) } catch { $s.QueuePid = 0 }
  try { $s.QueueStats = Get-QueueStats } catch { $s.QueueStats = $null }
  try {
    $gs = Join-Path $root 'gui-state.json'
    if (Test-Path -LiteralPath $gs) {
      $gj = Get-Content -LiteralPath $gs -Raw -ErrorAction Stop | ConvertFrom-Json
      if ($gj.PSObject.Properties['wgcfScheduler']) { $s.SchedulerOn = [bool]$gj.wgcfScheduler }
    }
  } catch {}
  try {
    $pp = Join-Path $wgcfDir 'panel-state.json'
    if (Test-Path -LiteralPath $pp) { $s.Panel = Get-Content -LiteralPath $pp -Raw -ErrorAction Stop | ConvertFrom-Json }
  } catch {}
  return $s
}

# Append-only transition history. The snapshot itself is a per-tick photograph;
# without this, an overnight failure cannot be reconstructed after the fact.
# Only `state` writes it, so Get-StateSnapshot stays pure and its tests stay
# deterministic. The mutex makes concurrent `state` calls safe.
if (-not $script:StateHistoryPath) { $script:StateHistoryPath = Join-Path $wgcfDir 'state-transitions.jsonl' }

function Get-StateTransitions {
  param([int]$Limit = 50, [string]$Path = $script:StateHistoryPath)
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return @() }
  $rows = @()
  foreach ($ln in @(Get-Content -LiteralPath $Path -Tail $Limit -ErrorAction SilentlyContinue)) {
    try { $o = $ln | ConvertFrom-Json; if ($o -and $o.name) { $rows += $o } } catch {}
  }
  return $rows
}

function Save-StateTransitions {
  param($Snapshot, [int]$MaxLines = 5000, [string]$Path = $script:StateHistoryPath)
  if (-not $Path -or -not $Snapshot) { return }
  $mtx = $null; $held = $false
  try {
    $mtx = New-Object System.Threading.Mutex($false, 'Local\OCUnlimitedStateHistory')
    $held = $mtx.WaitOne(2000)
  } catch {}
  try {
    if (-not $held) { return }
    $prev = @{}
    foreach ($e in @(Get-StateTransitions -Limit $MaxLines -Path $Path)) { $prev[[string]$e.name] = [string]$e.to }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($Snapshot.machines)) {
      $name = [string]$m.name
      $to = [string]$m.state
      if ($prev.ContainsKey($name) -and $prev[$name] -eq $to) { continue }
      $from = if ($prev.ContainsKey($name)) { $prev[$name] } else { '' }
      $entry = [pscustomobject]@{
        ts            = (Get-Date).ToString('o')
        name          = $name
        from          = $from
        to            = $to
        healthy       = [bool]$m.healthy
        informational = [bool]$m.informational
      }
      [void]$lines.Add(($entry | ConvertTo-Json -Compress))
    }
    if ($lines.Count -gt 0) { Add-Content -LiteralPath $Path -Value $lines -Encoding UTF8 }
    $all = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)
    if ($all.Count -gt $MaxLines) {
      [IO.File]::WriteAllLines($Path, ($all | Select-Object -Last $MaxLines), (New-Object Text.UTF8Encoding($false)))
    }
  } finally {
    if ($held) { try { $mtx.ReleaseMutex() } catch {} }
    if ($mtx) { try { $mtx.Dispose() } catch {} }
  }
}

# `state` command: human summary by default, `state --json` for agents and
# scripts. JSON is a single object with one row per machine, so an agent can poll
# one command instead of grepping two 200k-line scripts.
function Show-State {
  param([switch]$Json)
  $signals = Get-StateSignals
  $snap = Get-StateSnapshot -Signals $signals
  Save-StateTransitions -Snapshot $snap
  $history = @(Get-StateTransitions -Limit 50)
  $snap | Add-Member -NotePropertyName history -NotePropertyValue $history -Force
  if ($Json) {
    $active = ''
    if ($signals.WgcfState -and $signals.WgcfState.PSObject.Properties['active']) { $active = [string]$signals.WgcfState.active }
    $pool = [pscustomobject]@{
      active    = $active
      clean     = [int]$signals.Clean
      target    = [int]$signals.Target
      lowWater  = [int]$signals.LowWater
      debt      = [int]$signals.Debt
      sweeping  = [bool]$signals.Sweeping
      scheduler = [bool]$signals.SchedulerOn
    }
    $snap | Add-Member -NotePropertyName pool -NotePropertyValue $pool -Force
    $snap | Add-Member -NotePropertyName lane -NotePropertyValue (Get-LaneState -Signals $signals) -Force
    $snap | ConvertTo-Json -Depth 8
    return
  }
  Write-Host ("OpenCode Unlimited state - {0}" -f (Get-Date).ToString('s'))
  foreach ($m in @($snap.machines)) {
    $flag = if ($m.healthy) { 'ok' } else { '!!' }
    $color = if ($m.healthy) { 'DarkGray' } else { 'Yellow' }
    Write-Host ("  [{0}] {1,-16} {2,-16} {3}" -f $flag, $m.name, $m.state, $m.detail) -ForegroundColor $color
    if (-not $m.healthy -and $m.next) { Write-Host ("       next: {0}" -f $m.next) -ForegroundColor DarkGray }
  }
  $recent = @()
  foreach ($h in $history) {
    try { if ([DateTimeOffset]::Parse([string]$h.ts) -gt [DateTimeOffset]::Now.AddHours(-24)) { $recent += $h } } catch {}
  }
  if ($recent.Count -gt 0) {
    Write-Host '  recent transitions:'
    foreach ($h in (@($recent | Select-Object -Last 5))) {
      $from = if ($h.from) { [string]$h.from } else { 'first-seen' }
      Write-Host ("    {0} {1}: {2} -> {3}" -f ([string]$h.ts).Substring(11, 8), $h.name, $from, $h.to) -ForegroundColor DarkGray
    }
  }
  if ($snap.completion) {
    $c = $snap.completion
    Write-Host ("  last completion: {0} ({1}m ago)" -f $c.at, [int]($c.ageSec / 60)) -ForegroundColor DarkGray
  } else {
    Write-Host '  last completion: none recorded' -ForegroundColor DarkGray
  }
  if ($snap.informational -gt 0) {
    Write-Host ("  ({0} row(s) informational - panel not publishing)" -f $snap.informational) -ForegroundColor DarkGray
  }
  if ($snap.unhealthy -gt 0) { Write-Warn ("{0} machine(s) need attention" -f $snap.unhealthy) }
  else { Write-Ok 'all machines healthy' }
}

# ---- usque MASQUE TCP/443 pool ---------------------------------------------
# usque speaks Cloudflare MASQUE over TCP/443 with HTTP/2 framing. That is the
# only WARP transport that survives a network which drops UDP 2408/443, so this
# lane is the one that still yields clean /64s there. Each registration is its
# own WARP device, so each exit gets its own quota block.
#
# The Cloudflare WARP client must be fully stopped while this lane runs: its WFP
# filter blocks every usque socket even when warp-cli reports Disconnected.
# The supervisor reads usque-pool.json and stays out of the way.
$script:UsqueReleaseUrl   = 'https://github.com/Diniboy1123/usque/releases/download/v4.2.1'
$script:UsqueZipName      = 'usque_4.2.1_windows_amd64.zip'
$script:UsqueRoot         = Join-Path $env:LOCALAPPDATA 'oc-unlimited\usque'
$script:UsqueAccountsDir  = Join-Path $env:LOCALAPPDATA 'oc-unlimited\usque-accounts'
$script:UsqueStandbyDir   = Join-Path $env:LOCALAPPDATA 'oc-unlimited\usque-accounts\standby'
$script:UsqueStatePath    = Join-Path $root 'usque-pool.json'
$script:UsqueBlockLog     = Join-Path $root 'usque-block-changes.jsonl'
$script:UsqueAutoStatePath = Join-Path $root 'usque-auto.json'
$script:UsqueWarpService  = 'CloudflareWARP'
$script:UsqueBasePort     = 41100
$script:UsqueDefaultExits = 8
$script:UsqueMaxExits     = 12
$script:UsqueAutoCooldownSec = 600
# Replace one healthy exit every N minutes so a /64 that the upstream has
# already burned is refreshed before the whole fleet sits in its cooldown.
# 0 disables timed rotation; usque-replace still works by hand.
$script:UsqueRotateMinutes = 15
# Transport for each exit. 'http2' (TCP/443) works on networks that drop QUIC
# and is the safe default here. 'l4' opens one HTTP/3 CONNECT stream per client
# connection: no userspace TCP/IP stack and no idle tunnel for Cloudflare to
# time out, and it starts ~3x faster, but it needs UDP/443 to stay open.
$script:UsqueExitMode = 'http2'
$script:UsqueDnsServers = @('1.1.1.1', '1.0.0.1')
# Standby pool: pre-registered identities ready to swap in so a rotation never
# pays an 8 s registration inside the swap window. Pressure rotation reacts to a
# client-visible anonymous failure instead of a canary: the free tier answers
# 429 to any request that is not the official shape, even from a brand-new /64,
# so a probe cannot tell "burned block" from "not allowed to ask".
$script:UsqueStandbyTarget = 0
$script:UsquePressureRotateSeconds = 60
$script:UsquePressureWindowSeconds = 120
# Registration is throttled per source IP, so a rotated fleet must not burst:
# space enrollments at least this far apart. If the upstream keeps refusing,
# the breaker opens instead of burning every remaining attempt.
$script:UsqueAttemptLog = Join-Path $root 'usque-attempts.jsonl'
$script:UsqueRegisterSpacingSec = 3
$script:UsqueRegisterBreakerCount = 4
$script:UsqueRegisterBreakerWindowSec = 300
$script:UsqueRegisterLastAt = [int64]0
$script:UsqueRegisterFailTimes = @()

# Start/stop rewrite config.json, stop or start the WARP service, and replace the
# whole exit set. A manual run and the supervisor's auto rebuild can overlap (they
# did once), and the second pass then tears down the first one's fresh exits.
# Serialize every lane transition on one named mutex.
$script:UsqueLaneMutexName = 'Local\OCUnlimitedUsqueLane'

function Enter-UsqueLaneLock {
  param([string]$Label = 'usque', [int]$TimeoutSec = 180)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  $waited = $false
  while ($true) {
    $m = $null
    try {
      $m = New-Object System.Threading.Mutex($false, $script:UsqueLaneMutexName)
      if ($m.WaitOne(1000)) { return $m }
    } catch [System.Threading.AbandonedMutexException] {
      return $m                        # previous holder died; the wait succeeded
    } catch {
      if ($m) { $m.Dispose() }
      return $null
    }
    if ($m) { $m.Dispose() }
    if (-not $waited) { $waited = $true; Write-Info ('waiting for the usque lane lock ({0})' -f $Label) }
    if ((Get-Date) -gt $deadline) { return $null }
  }
}

function Exit-UsqueLaneLock {
  param($Mutex)
  if (-not $Mutex) { return }
  try { $Mutex.ReleaseMutex() } catch {}
  try { $Mutex.Dispose() } catch {}
}

# Atomic text write that keeps the destination's BOM. Config/state files must not
# silently flip encoding when this lane edits them.
function Write-TextPreserve {
  param([string]$Path, [string]$Text)
  $bom = $false
  if (Test-Path -LiteralPath $Path) {
    try {
      $bytes = [IO.File]::ReadAllBytes($Path)
      $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    } catch {}
  }
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$Path.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
  [IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($bom)))
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-GatewayConfig {
  param([string]$ConfigPath, $ConfigObject)
  $json = $ConfigObject | ConvertTo-Json -Depth 32
  $json = ($json -replace "`r?`n", "`r`n") + "`r`n"
  Write-TextPreserve $ConfigPath $json
}

function Read-UsqueState {
  param([string]$Path = $script:UsqueStatePath)
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  try { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}

function Write-UsqueState {
  param($State, [string]$Path = $script:UsqueStatePath)
  $json = $State | ConvertTo-Json -Depth 12
  $json = ($json -replace "`r?`n", "`n") + "`n"
  Write-TextPreserve $Path $json
}

# The lane owns egress only while its state says enabled and at least one of the
# recorded usque processes is still alive. A crash therefore fails closed: the
# supervisor sees an inactive lane and can put WARP back.
function Test-UsqueLaneActive {
  param([string]$Path = $script:UsqueStatePath)
  $st = Read-UsqueState -Path $Path
  if (-not $st -or -not [bool]$st.enabled) { return $false }
  foreach ($e in @($st.exits)) {
    if (-not $e) { continue }
    $procId = 0
    if (-not [int]::TryParse([string]$e.pid, [ref]$procId) -or $procId -le 0) { continue }
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -eq 'usque') { return $true }
  }
  return $false
}

# Per-exit liveness and recovery helpers. The lane is only as good as its
# weakest exit: a dead pid silently removes one egress /64 while the gateway
# still lists its port.
function Test-UsqueExitAlive {
  param($Exit)
  if (-not $Exit) { return $false }
  $procId = 0
  if (-not [int]::TryParse([string]$Exit.pid, [ref]$procId) -or $procId -le 0) { return $false }
  $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
  return [bool]($p -and $p.ProcessName -eq 'usque')
}

# A rotation must not kill an exit that is mid-response: the gateway's SOCKS
# stream dies and the client sees a truncated SSE event ("Invalid ... stream
# event"). A recent established connection means busy; sockets older than the
# idle window are keep-alive handles the gateway reuses, not live responses,
# and treating them as busy froze rotation forever (every exit looked busy).
function Test-UsqueExitBusy {
  param([int]$Port, [int]$IdleMinutes = 20)
  if ($Port -le 0) { return $false }
  try {
    $conns = @(Get-NetTCPConnection -LocalPort $Port -State Established -ErrorAction Stop)
    if ($conns.Count -eq 0) { return $false }
    $cut = (Get-Date).AddMinutes(-1 * [Math]::Max(1, $IdleMinutes))
    foreach ($c in $conns) {
      try { if ($c.CreationTime -gt $cut) { return $true } } catch { return $true }
    }
    return $false
  } catch { return $false }
}

# Restart an exit on its existing config and port, then prove it still carries
# WARP traffic. A fresh registration is slower and may land on the same /64,
# so use this before Invoke-UsqueExitReplace.
function Restart-UsqueExit {
  param($Exit, [string]$Exe, [string]$LogDir)
  if (-not $Exit -or -not $Exit.config) { return $null }
  $cfg = [string]$Exit.config
  if (-not (Test-Path -LiteralPath $cfg)) { return $null }
  $port = [int]$Exit.port
  if ($port -le 0) { return $null }
  # A state file can name a dead pid while an untracked usque still holds the port
  # (the stale-pid bug above spawned a duplicate). Adopt a working listener instead
  # of spawning a second one, which dies on "bind: Only one usage of each socket".
  $existing = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($existing) {
    $owner = Get-Process -Id $existing.OwningProcess -ErrorAction SilentlyContinue
    if ($owner -and $owner.ProcessName -eq 'usque') {
      $adopt = Test-UsqueExit -Port $port
      if ($adopt.Ok) {
        Write-Ok ("  exit {0}: adopted live listener pid {1} on {2} -> {3}" -f $Exit.index, $owner.Id, $port, $adopt.Ip)
        return [pscustomobject]@{
          Pid    = $owner.Id
          Ip     = [string]$adopt.Ip
          Subnet = (Get-UsqueSubnet64 ([string]$adopt.Ip))
          Mode   = [string]$Exit.mode
        }
      }
      Stop-Process -Id $owner.Id -Force -ErrorAction SilentlyContinue
    } else {
      Write-Warn ("  exit {0}: port {1} held by non-usque pid {2}; leaving it alone" -f $Exit.index, $port, $existing.OwningProcess)
      return $null
    }
    for ($i = 0; $i -lt 20; $i++) {
      if (-not (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { break }
      Start-Sleep -Milliseconds 250
    }
  }
  Write-Info ("  exit {0}: restarting on port {1}" -f $Exit.index, $port)
  $mode = if ($Exit.mode) { [string]$Exit.mode } else { $script:UsqueExitMode }
  return (Start-UsqueExitVerified -Exe $Exe -ConfigPath $cfg -Port $port -LogDir $LogDir -Mode $mode -AllowFallback)
}

# Per-exit freshness. A replace/revive/refresh changes the /64 an exit carries,
# and each /64 cools on its own upstream clock, so rotation must key off each
# exit's own timestamp instead of one lane-wide last_rotate.
function Get-UsqueExitRefreshAt {
  param($Exit)
  if (-not $Exit) { return [int64]0 }
  if ($null -ne $Exit.replaced_at) { try { return [int64]$Exit.replaced_at } catch {} }
  if ($null -ne $Exit.created_at) { try { return [int64]$Exit.created_at } catch {} }
  return [int64]0
}

# One enrollment per tick spreads the fleet across a full period without a
# burst: tick = period / exit-count, floored at 60 s. A 0 period still disables
# timed rotation exactly as before.
function Get-UsqueRotationTickSeconds {
  param($State, [int]$RotateMinutes = -1)
  if ($RotateMinutes -lt 0) {
    $RotateMinutes = 0
    if ($State -and $null -ne $State.rotate_minutes) { try { $RotateMinutes = [int]$State.rotate_minutes } catch {} }
  }
  if ($RotateMinutes -le 0) { return 0 }
  $n = 1
  if ($State) {
    $c = @($State.exits | Where-Object { $_ }).Count
    if ($c -gt 0) { $n = $c }
  }
  $tick = [int][Math]::Ceiling(($RotateMinutes * 60) / $n)
  if ($tick -lt 60) { $tick = 60 }
  return $tick
}

# Exits whose own /64 is older than the refresh period, oldest first. Empty
# means nothing is due yet (a freshly built fleet is not rotated on day one).
function Get-UsqueRotationDueExits {
  param($State, [int64]$Now = 0, [int]$RotateMinutes = -1)
  if (-not $State) { return @() }
  if ($RotateMinutes -lt 0) {
    $RotateMinutes = 0
    if ($null -ne $State.rotate_minutes) { try { $RotateMinutes = [int]$State.rotate_minutes } catch {} }
  }
  if ($RotateMinutes -le 0) { return @() }
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $period = [int64]$RotateMinutes * 60
  $due = @()
  foreach ($e in @($State.exits)) {
    if (-not $e) { continue }
    if (($Now - (Get-UsqueExitRefreshAt -Exit $e)) -ge $period) { $due += $e }
  }
  if ($due.Count -eq 0) { return @() }
  return @($due | Sort-Object { Get-UsqueExitRefreshAt -Exit $_ })
}

function Get-UsqueRotationDue {
  param($State, [int64]$Now = 0, [int]$RotateMinutes = -1)
  if (-not $State) { return $false }
  if ($RotateMinutes -lt 0) {
    $RotateMinutes = 0
    if ($null -ne $State.rotate_minutes) { $RotateMinutes = [int]$State.rotate_minutes }
  }
  if ($RotateMinutes -le 0) { return $false }
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $last = [int64]0
  if ($null -ne $State.last_rotate) { $last = [int64]$State.last_rotate }
  return (($Now - $last) -ge ([int64]$RotateMinutes * 60))
}

# Oldest identity first. An exit with no timestamps (state written before this
# version) sorts first so the fleet converges on one rotation per maintenance
# pass instead of rotating everything at once.
function Select-UsqueRotationTarget {
  param($Exits)
  $best = $null
  $bestAt = [int64]::MaxValue
  foreach ($e in @($Exits)) {
    if (-not $e) { continue }
    $at = [int64]-1
    if ($null -ne $e.replaced_at) { $at = [int64]$e.replaced_at }
    elseif ($null -ne $e.created_at) { $at = [int64]$e.created_at }
    if (-not $best -or $at -lt $bestAt) { $best = $e; $bestAt = $at }
  }
  return $best
}

# A reboot or a hard crash leaves usque-pool.json saying enabled while the
# loopback exits are gone and config.json still points at them. Repair that
# before the gateway is spawned, or it starts against dead proxies and never
# becomes ready. A live lane is left untouched.
function Repair-StaleUsqueLane {
  param([string]$ConfigPath = $config, [string]$StatePath = $script:UsqueStatePath)
  $st = Read-UsqueState -Path $StatePath
  if (-not $st -or -not [bool]$st.enabled) { return $false }
  if (Test-UsqueLaneActive -Path $StatePath) { return $false }
  if ($st.prev -and $null -ne $st.prev.proxies) {
    try { [void](Restore-GatewayProxies -ConfigPath $ConfigPath -Snapshot $st.prev) } catch {}
  }
  try { $st.enabled = $false; Write-UsqueState -State $st -Path $StatePath } catch {}
  Write-Warn 'usque lane was recorded active but no exit is alive; restored the gateway proxies'
  return $true
}

function ConvertTo-UsqueProxyLines {
  param($Exits)
  $lines = @()
  foreach ($e in @($Exits)) {
    if (-not $e) { continue }
    if ($null -ne $e.healthy -and -not [bool]$e.healthy) { continue }
    $p = 0
    if (-not [int]::TryParse([string]$e.port, [ref]$p) -or $p -le 0) { continue }
    $lines += ('socks5://127.0.0.1:{0}' -f $p)
  }
  return @($lines)
}

# First free loopback port at or above the base. Bound the scan so a broken
# listener table can never turn this into an endless loop.
function Get-UsquePort {
  param([int]$Start = $script:UsqueBasePort, [int[]]$Used = @())
  for ($p = $Start; $p -lt ($Start + 200); $p++) {
    if ($Used -contains $p) { continue }
    $busy = $false
    try { $busy = [bool](Get-NetTCPConnection -State Listen -LocalPort $p -ErrorAction SilentlyContinue) } catch { $busy = $false }
    if (-not $busy) { return $p }
  }
  return 0
}

function Get-UsqueExe {
  param([string]$Root = $script:UsqueRoot)
  $exePath = Join-Path $Root 'usque.exe'
  if (Test-Path -LiteralPath $exePath) { return $exePath }
  if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Force -Path $Root | Out-Null }
  $zip = Join-Path $Root $script:UsqueZipName
  $sumFile = Join-Path $Root 'checksums.txt'
  try {
    if (-not (Test-Path -LiteralPath $sumFile)) {
      Invoke-WebRequest -Uri ($script:UsqueReleaseUrl + '/checksums.txt') -OutFile $sumFile -UseBasicParsing -TimeoutSec 60
    }
    if (-not (Test-Path -LiteralPath $zip)) {
      Write-Info 'downloading usque...'
      Invoke-WebRequest -Uri ($script:UsqueReleaseUrl + '/' + $script:UsqueZipName) -OutFile $zip -UseBasicParsing -TimeoutSec 300
    }
  } catch {
    Write-Err ('usque download failed: ' + $_.Exception.Message)
    return $null
  }
  $expected = ''
  foreach ($line in Get-Content -LiteralPath $sumFile -ErrorAction SilentlyContinue) {
    if ($line -match ('^([0-9a-fA-F]{64})\s+\*?' + [regex]::Escape($script:UsqueZipName) + '$')) {
      $expected = $matches[1].ToLower()
      break
    }
  }
  if (-not $expected) { Write-Err 'usque checksum entry missing'; return $null }
  $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
  if ($actual -ne $expected) {
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Write-Err ("usque checksum mismatch (expected {0}, got {1})" -f $expected, $actual)
    return $null
  }
  try { Expand-Archive -LiteralPath $zip -DestinationPath $Root -Force } catch {
    Write-Err ('usque extract failed: ' + $_.Exception.Message)
    return $null
  }
  if (-not (Test-Path -LiteralPath $exePath)) {
    $found = Get-ChildItem -LiteralPath $Root -Recurse -Filter 'usque.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $exePath = $found.FullName } else { Write-Err 'usque.exe missing after extract'; return $null }
  }
  return $exePath
}

# Never overwrite an existing config: it holds a WARP private key. A valid config
# is reused; registration only runs when the file is missing or unreadable.
# Append-only attempt journal. A rotation that keeps failing, or a build that
# trips the breaker, is then visible after the fact instead of only in stderr.
function Add-UsqueAttemptRecord {
  param([string]$Op, [string]$Label = '', [bool]$Ok = $false, [string]$Mode = '', [string]$ErrorText = '')
  if (-not $script:UsqueAttemptLog) { return }
  try {
    $rec = [ordered]@{
      time  = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      op    = $Op
      label = $Label
      ok    = [bool]$Ok
      mode  = $Mode
      error = $ErrorText
    } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText($script:UsqueAttemptLog, $rec + "`n", (New-Object Text.UTF8Encoding($false)))
  } catch {}
}

# Enrollments are rate-limited per source IP. Space them, and open a breaker
# after repeated refusals: burning the remaining attempts only deepens the
# throttle and leaves the lane without a fresh identity anyway.
function Test-UsqueRegisterBreakerOpen {
  param([int64]$Now = 0)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $window = [int]$script:UsqueRegisterBreakerWindowSec
  $script:UsqueRegisterFailTimes = @($script:UsqueRegisterFailTimes | Where-Object { ($Now - [int64]$_) -lt $window })
  return (@($script:UsqueRegisterFailTimes).Count -ge [int]$script:UsqueRegisterBreakerCount)
}

function Register-UsqueExit {
  param([string]$Exe, [string]$ConfigPath, [string]$AccountsDir, [string]$Label = '')
  if (Test-Path -LiteralPath $ConfigPath) {
    try {
      $j = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
      if ($j.private_key) { return $ConfigPath }
    } catch {}
  }
  $dir = Split-Path -Parent $ConfigPath
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  if (Test-UsqueRegisterBreakerOpen) {
    Write-Warn ('  registration circuit open ({0} failures in {1}s); leaving the lane as-is' -f @($script:UsqueRegisterFailTimes).Count, $script:UsqueRegisterBreakerWindowSec)
    Add-UsqueAttemptRecord -Op 'register' -Label $Label -Ok $false -ErrorText 'circuit open'
    return $null
  }
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    # Pace enrollments so a multi-exit rotation does not look like a burst.
    $wait = [int]$script:UsqueRegisterSpacingSec - ([DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$script:UsqueRegisterLastAt)
    if ($wait -gt 0) { Start-Sleep -Seconds $wait }
    $script:UsqueRegisterLastAt = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    # A fresh registration logs "Config file not found" to stderr on purpose.
    # Under the script's Stop preference that line becomes a terminating error
    # before the exit code is read, so judge success from the code and the file.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $out = (& $Exe register -a -c $ConfigPath 2>&1 | Out-String)
      $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prevEap }
    if ($code -eq 0 -and (Test-Path -LiteralPath $ConfigPath)) {
      $script:UsqueRegisterFailTimes = @()
      Add-UsqueAttemptRecord -Op 'register' -Label $Label -Ok $true
      return $ConfigPath
    }
    $tail = (@($out -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)
    $msg = ("$tail").Trim()
    $script:UsqueRegisterFailTimes += [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Add-UsqueAttemptRecord -Op 'register' -Label $Label -Ok $false -ErrorText $msg
    Write-Warn ("  usque register failed (attempt {0}/3): {1}" -f $attempt, $msg)
    if (Test-UsqueRegisterBreakerOpen) {
      Write-Warn ('  registration circuit tripped after {0} failures; aborting this registration' -f @($script:UsqueRegisterFailTimes).Count)
      return $null
    }
    if ($attempt -lt 3) { Start-Sleep -Seconds ([int][Math]::Min(30, [Math]::Pow(2, $attempt - 1) * 5)) }
  }
  return $null
}

# --- standby identities ------------------------------------------------------

function Get-UsqueStandbyDir {
  if (-not (Test-Path -LiteralPath $script:UsqueStandbyDir)) {
    New-Item -ItemType Directory -Force -Path $script:UsqueStandbyDir | Out-Null
  }
  return $script:UsqueStandbyDir
}

# A standby file is only usable when it parses and still carries the private key
# registration wrote. A half-written file from a killed run is ignored.
function Test-UsqueStandbyFile {
  param([string]$Path)
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
  try {
    $j = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    return [bool]$j.private_key
  } catch { return $false }
}

function Get-UsqueStandbyConfig {
  param([string]$Dir = '')
  if (-not $Dir) { $Dir = Get-UsqueStandbyDir }
  $files = @(Get-ChildItem -LiteralPath $Dir -Filter 'standby-*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
  foreach ($f in $files) {
    if (Test-UsqueStandbyFile -Path $f.FullName) { return $f.FullName }
  }
  return $null
}

function Get-UsqueStandbyCount {
  param([string]$Dir = '')
  if (-not $Dir) { $Dir = Get-UsqueStandbyDir }
  $n = 0
  foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Filter 'standby-*.json' -File -ErrorAction SilentlyContinue)) {
    if (Test-UsqueStandbyFile -Path $f.FullName) { $n++ }
  }
  return $n
}

# One registration per call: enrollments are rate-limited upstream, and a refill
# must never run inside the swap window of a live rotation.
function Invoke-UsqueStandbyRefill {
  param([int]$Target = -1, [switch]$Force)
  if ($Target -lt 0) { $Target = [int]$script:UsqueStandbyTarget }
  if ($Target -le 0 -and -not $Force) { return 0 }
  $dir = Get-UsqueStandbyDir
  if (-not $Force -and (Get-UsqueStandbyCount -Dir $dir) -ge $Target) { return 0 }
  $exePath = Get-UsqueExe
  if (-not $exePath) { Write-Warn 'standby: usque executable not found'; return 0 }
  $stamp = Get-Date -Format 'yyyyMMddHHmmss'
  $path = Join-Path $dir ('standby-{0}.json' -f $stamp)
  if (Test-Path -LiteralPath $path) {
    $path = Join-Path $dir ('standby-{0}-{1}.json' -f $stamp, [Guid]::NewGuid().ToString('N').Substring(0, 6))
  }
  $cfg = Register-UsqueExit -Exe $exePath -ConfigPath $path -AccountsDir $script:UsqueAccountsDir -Label 'standby'
  if (-not $cfg) { Write-Warn 'standby: registration failed; the next pass retries'; return 0 }
  Write-Info ('standby: pre-registered {0}' -f (Split-Path -Leaf $cfg))
  return 1
}

# Move is atomic on NTFS, so a killed process leaves either a standby file or an
# exit config, never half of each. Returns the destination when consumed.
function Move-UsqueStandbyInto {
  param([string]$Destination)
  $src = Get-UsqueStandbyConfig
  if (-not $src) { return $null }
  try {
    Move-Item -LiteralPath $src -Destination $Destination -Force -ErrorAction Stop
    return $Destination
  } catch {
    Write-Warn ('standby: could not move {0}: {1}' -f (Split-Path -Leaf $src), $_.Exception.Message)
    return $null
  }
}

# A canary cannot see quota: a brand-new /64 still answers 429 to an unofficial
# request. The only honest pressure signal is a request the gateway itself made.
# Tail the log from a persisted offset, look for an anonymous failure inside a
# short window, and leave the rotation decision to the caller.
function Test-UsqueUpstreamPressure {
  param([string]$Path = '', [int]$WindowSeconds = -1, [int]$MaxBytes = 262144)
  if (-not $Path) { $Path = $logFile }
  if ($WindowSeconds -lt 0) { $WindowSeconds = [int]$script:UsquePressureWindowSeconds }
  if (-not (Test-Path -LiteralPath $Path)) { return $false }
  $st = Read-UsqueState
  $offset = 0
  if ($st -and $st.PSObject.Properties['log_offset']) { try { $offset = [long]$st.log_offset } catch { $offset = 0 } }
  $length = 0
  try { $length = [long](Get-Item -LiteralPath $Path).Length } catch { return $false }
  if ($length -lt $offset) { $offset = 0 }
  if ($offset -eq 0) { $offset = [Math]::Max(0, $length - $MaxBytes) }
  $text = ''
  $read = 0
  try {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $want = [Math]::Min([long]$MaxBytes, $length - $offset)
      if ($want -gt 0) {
        $fs.Position = $offset
        $buf = New-Object byte[] ([int]$want)
        $read = $fs.Read($buf, 0, [int]$want)
        $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
      }
    } finally { $fs.Dispose() }
  } catch { return $false }
  if ($st) {
    $st | Add-Member -NotePropertyName log_offset -NotePropertyValue ($offset + $read) -Force
    Write-UsqueState -State $st
  }
  if (-not $text) { return $false }
  $cutoff = [DateTimeOffset]::Now.AddSeconds(-1 * $WindowSeconds)
  foreach ($line in ($text -split "`n")) {
    if ($line -notmatch 'FreeUsageLimitError|"status":(429|403|503)|"outcome":"error"') { continue }
    $when = $null
    if ($line -match '"time":"([^"]+)"') { try { $when = [DateTimeOffset]::Parse($Matches[1]) } catch { $when = $null } }
    if ($when -and $when -lt $cutoff) { continue }
    return $true
  }
  return $false
}

function Get-UsqueExitModeChain {
  param([string]$Mode = $script:UsqueExitMode, [switch]$AllowFallback)
  $m = ([string]$Mode).ToLowerInvariant()
  if ($m -ne 'l4' -and $m -ne 'http2') { $m = 'http2' }
  $chain = @($m)
  if ($AllowFallback -and $m -eq 'l4') { $chain += 'http2' }
  return $chain
}

# A rebuild must keep the transport the operator last chose, even after a
# reboot where the marker is the only memory. Requested wins, then the marker,
# then the build default; anything unknown falls back to TCP/443.
function Resolve-UsqueLaneMode {
  param([string]$Requested = '', [string]$Persisted = '', [string]$Default = $script:UsqueExitMode)
  foreach ($candidate in @($Requested, $Persisted, $Default)) {
    $m = ([string]$candidate).ToLowerInvariant()
    if ($m -eq 'l4' -or $m -eq 'http2') { return $m }
  }
  return 'http2'
}

# Transport accounting is derived from state, so status never parses a log.
# LiveFallbacks counts exits that had to drop to http2 while the lane wants l4.
function Get-UsqueTransportSummary {
  param($State)
  if (-not $State) { return $null }
  $lane = if ($State.mode) { [string]$State.mode } else { 'http2' }
  $exits = @($State.exits | Where-Object { $_ })
  $l4 = @($exits | Where-Object { ([string]$_.mode) -eq 'l4' }).Count
  $h2 = @($exits | Where-Object { ([string]$_.mode) -eq 'http2' }).Count
  $lifetime = 0
  if ($State.PSObject.Properties['fallback_count']) { $lifetime = [int]$State.fallback_count }
  return [pscustomobject]@{
    Mode          = $lane
    L4            = $l4
    Http2         = $h2
    Total         = $exits.Count
    LiveFallbacks = $(if ($lane -eq 'l4') { $h2 } else { 0 })
    FallbackCount = $lifetime
  }
}

function Add-UsqueFallbackCount {
  param($State, [int]$Count = 1)
  if (-not $State -or $Count -le 0) { return $false }
  $n = 0
  if ($State.PSObject.Properties['fallback_count']) { $n = [int]$State.fallback_count }
  $State | Add-Member -NotePropertyName fallback_count -NotePropertyValue ($n + $Count) -Force
  return $true
}

function Get-UsqueExitArgs {
  param([string]$Mode = $script:UsqueExitMode, [string]$ConfigPath, [int]$Port)
  $argList = @('-c', $ConfigPath, '-b', '127.0.0.1', '-p', "$Port")
  foreach ($dns in @($script:UsqueDnsServers)) {
    if ($dns) { $argList += @('-d', [string]$dns) }
  }
  if (([string]$Mode).ToLowerInvariant() -eq 'l4') { return @('l4-socks') + $argList }
  return @('socks', '--http2', '--always-reconnect') + $argList
}

function Start-UsqueExit {
  param([string]$Exe, [string]$ConfigPath, [int]$Port, [string]$LogDir, [string]$Mode = $script:UsqueExitMode)
  if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }
  $name = [IO.Path]::GetFileNameWithoutExtension($ConfigPath)
  $outLog = Join-Path $LogDir ($name + '.out')
  $errLog = Join-Path $LogDir ($name + '.err')
  $proc = Start-Process -FilePath $Exe `
    -ArgumentList (Get-UsqueExitArgs -Mode $Mode -ConfigPath $ConfigPath -Port $Port) `
    -WorkingDirectory $LogDir -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog
  return $proc
}

# Start an exit and prove it carries WARP traffic before trusting it. A blocked
# UDP/443 path kills l4 mode without touching TCP, so when the preferred
# transport fails the same config is retried over HTTP/2 on the same port.
function Start-UsqueExitVerified {
  param([string]$Exe, [string]$ConfigPath, [int]$Port, [string]$LogDir, [string]$Mode = $script:UsqueExitMode, [switch]$AllowFallback)
  foreach ($m in (Get-UsqueExitModeChain -Mode $Mode -AllowFallback:$AllowFallback)) {
    $proc = Start-UsqueExit -Exe $Exe -ConfigPath $ConfigPath -Port $Port -LogDir $LogDir -Mode $m
    if (-not $proc) { continue }
    if (-not (Wait-UsquePort -Port $Port -TimeoutSec 20)) {
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      continue
    }
    # A port that answers is not proof our child owns it. A leftover listener
    # from a prior exit would pass the probe while our new process sits idle,
    # and the next stop/replace would then kill the wrong generation.
    $owner = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $owner -or [int]$owner.OwningProcess -ne [int]$proc.Id) {
      $holder = if ($owner) { [int]$owner.OwningProcess } else { 0 }
      Write-Warn ("  port {0}: pid {1} did not own the listener (holder {2}); refusing" -f $Port, $proc.Id, $holder)
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      continue
    }
    $probe = Test-UsqueExit -Port $Port
    if (-not $probe.Ok) { Start-Sleep -Seconds 3; $probe = Test-UsqueExit -Port $Port }
    if ($probe.Ok) {
      return [pscustomobject]@{
        Pid    = $proc.Id
        Ip     = [string]$probe.Ip
        Subnet = (Get-UsqueSubnet64 ([string]$probe.Ip))
        Mode   = $m
      }
    }
    Write-Warn ("  port {0}: {1} did not carry WARP traffic" -f $Port, $m)
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 20; $i++) {
      if (-not (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)) { break }
      Start-Sleep -Milliseconds 250
    }
  }
  return $null
}

function Wait-UsquePort {
  param([int]$Port, [int]$TimeoutSec = 20)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $client = $null
    try {
      $client = New-Object Net.Sockets.TcpClient
      $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
      if ($iar.AsyncWaitHandle.WaitOne(500) -and $client.Connected) { $client.Close(); return $true }
      $client.Close()
    } catch { if ($client) { try { $client.Close() } catch {} } }
    Start-Sleep -Milliseconds 300
  }
  return $false
}

# One parser for both the single probe and the parallel batch: cloudflare's
# trace is the only thing that proves the egress is WARP and not the host.
function ConvertFrom-UsqueTrace {
  param([string]$Text)
  $ip = ''
  $warpOn = $false
  foreach ($line in (([string]$Text) -split "`n")) {
    $l = $line.Trim()
    if ($l -match '^ip=(.+)$') { $ip = $matches[1] }
    if ($l -eq 'warp=on') { $warpOn = $true }
  }
  return [pscustomobject]@{ Ok = [bool]($ip -and $warpOn); Ip = $ip }
}

# A listening port is not enough: the tunnel must carry WARP traffic and report
# warp=on. That rejects a SOCKS listener whose MASQUE handshake never completed.
# ALL_PROXY must be cleared too: curl prefers it over --socks5-hostname and
# would otherwise send the probe through a different proxy or straight out.
function Test-UsqueExit {
  param([int]$Port, [int]$TimeoutSec = 20)
  $oldNoProxy = $env:NO_PROXY
  $oldHttp = $env:HTTP_PROXY
  $oldHttps = $env:HTTPS_PROXY
  $oldAll = $env:ALL_PROXY
  try {
    $env:NO_PROXY = ''
    $env:HTTP_PROXY = ''
    $env:HTTPS_PROXY = ''
    $env:ALL_PROXY = ''
    # Probe over IPv6 first: WARP's IPv4 egress is a shared NAT pool, so an
    # A-record trace reports an address two devices can share. The per-device
    # /64 is only visible over IPv6, and that is the key the quota uses.
    $trace = (& curl.exe -s --max-time $TimeoutSec --socks5-hostname ('127.0.0.1:' + $Port) 'https://[2606:4700:4700::1111]/cdn-cgi/trace' 2>$null | Out-String)
    $parsed = ConvertFrom-UsqueTrace -Text $trace
    if (-not $parsed.Ok) {
      $trace = (& curl.exe -s --max-time $TimeoutSec --socks5-hostname ('127.0.0.1:' + $Port) 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null | Out-String)
      $parsed = ConvertFrom-UsqueTrace -Text $trace
    }
  } finally {
    if ($null -eq $oldNoProxy) { Remove-Item Env:NO_PROXY -ErrorAction SilentlyContinue } else { $env:NO_PROXY = $oldNoProxy }
    if ($null -eq $oldHttp) { Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue } else { $env:HTTP_PROXY = $oldHttp }
    if ($null -eq $oldHttps) { Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue } else { $env:HTTPS_PROXY = $oldHttps }
    if ($null -eq $oldAll) { Remove-Item Env:ALL_PROXY -ErrorAction SilentlyContinue } else { $env:ALL_PROXY = $oldAll }
  }
  return $parsed
}

# Probing exits one at a time costs up to 20s each, so a single maintenance
# pass can outlive the supervisor's 300s tick. Run the fleet in parallel and
# parse every trace with the same rules. Missing or failed ports simply return
# Ok=false; the caller decides whether that means revive or replace.
function Invoke-UsqueProbeBatch {
  param([int[]]$Ports, [int]$TimeoutSec = 8)
  $ports = @($Ports | Where-Object { $_ -gt 0 } | Select-Object -Unique)
  $result = @{}
  if ($ports.Count -eq 0) { return $result }
  $keys = @('NO_PROXY', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')
  $saved = @{}
  foreach ($k in $keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
  $outDir = Join-Path $env:TEMP ('oc-usque-probe-' + $PID + '-' + [Guid]::NewGuid().ToString('N'))
  $jobs = @()
  try {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    foreach ($k in $keys) { [Environment]::SetEnvironmentVariable($k, $null, 'Process') }
    foreach ($p in $ports) {
      try {
        $out = Join-Path $outDir ("$p.out")
        $err = Join-Path $outDir ("$p.err")
        $proc = Start-Process -FilePath 'curl.exe' -WindowStyle Hidden -PassThru `
          -ArgumentList @('-s', '--max-time', "$TimeoutSec", '--socks5-hostname', ('127.0.0.1:' + $p), 'https://[2606:4700:4700::1111]/cdn-cgi/trace') `
          -RedirectStandardOutput $out -RedirectStandardError $err
        $jobs += [pscustomobject]@{ Port = $p; Proc = $proc; Out = $out }
      } catch {
        $result[[int]$p] = [pscustomobject]@{ Ok = $false; Ip = '' }
      }
    }
  } finally {
    foreach ($k in $keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
  }
  try {
    $deadline = (Get-Date).AddSeconds($TimeoutSec + 5)
    foreach ($j in $jobs) {
      $left = [int][Math]::Max(500, ($deadline - (Get-Date)).TotalMilliseconds)
      try { [void]$j.Proc.WaitForExit($left) } catch {}
    }
    foreach ($j in $jobs) {
      $text = ''
      try { if (Test-Path -LiteralPath $j.Out) { $text = [IO.File]::ReadAllText($j.Out) } } catch {}
      try { if (-not $j.Proc.HasExited) { Stop-Process -Id $j.Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
      $parsed = ConvertFrom-UsqueTrace -Text $text
      if (-not $parsed.Ok) { $parsed = Test-UsqueExit -Port ([int]$j.Port) -TimeoutSec $TimeoutSec }
      $result[[int]$j.Port] = $parsed
    }
  } finally {
    try { Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}
  }
  return $result
}

# The quota is keyed on the public /64, so two exits that share the first four
# hextets share one bucket. Keep the split pure and testable: the replace path
# needs the same view the probe produced, not a regex buried in the worker.
function Get-UsqueSubnet64 {
  param([string]$Ip)
  if (-not $Ip) { return '' }
  $parts = $Ip -split ':'
  if ($parts.Count -lt 4) { return $Ip }
  return (($parts[0..3]) -join ':')
}

# Distinct-/64 admission. Two exits on one /64 share one upstream quota and one
# 30-minute cooldown, so a duplicate is not a second block: it is one exit with
# double the wasted attempts. A build keeps the first exit on a subnet and drops
# later ones, so config.json is only ever given distinct blocks.
function Test-UsqueSubnetTaken {
  param([string]$Ip, $Exits)
  $subnet = Get-UsqueSubnet64 $Ip
  if (-not $subnet) { return $false }
  foreach ($e in @($Exits)) {
    if ($e -and $e.ip -and (Get-UsqueSubnet64 ([string]$e.ip)) -eq $subnet) { return $true }
  }
  return $false
}

# Pick one exit whose /64 is shared by another. The last port in the largest
# duplicate group is the target so the choice is deterministic across runs.
function Find-UsqueReplaceTarget {
  param($Exits)
  $live = @()
  foreach ($e in @($Exits)) {
    if (-not $e -or -not $e.Ip) { continue }
    $live += [pscustomobject]@{ Port = [int]$e.Port; Subnet = (Get-UsqueSubnet64 ([string]$e.Ip)) }
  }
  $groups = @($live | Group-Object Subnet | Where-Object { $_.Count -gt 1 })
  if ($groups.Count -eq 0) { return $null }
  $g = $groups | Sort-Object Count -Descending | Select-Object -First 1
  $members = @($g.Group | Sort-Object Port)
  $target = $members[-1]
  return [pscustomobject]@{ Port = $target.Port; Subnet = $target.Subnet }
}

function Stop-UsqueProcesses {
  param($Exits, [string]$ExeRoot = $script:UsqueRoot, [int[]]$Keep)
  foreach ($e in @($Exits)) {
    if (-not $e) { continue }
    $procId = 0
    if ([int]::TryParse([string]$e.pid, [ref]$procId) -and $procId -gt 0) {
      if ($Keep -contains $procId) { continue }
      $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
      if ($p -and $p.ProcessName -eq 'usque') { Stop-ProcessHard -ProcessId $procId | Out-Null }
    }
  }
  # Sweep strays from this install, never another copy of usque. -Keep guards the
  # exits a rebuild just brought up: the sweep runs after they are listening and
  # would otherwise kill them on the same pass that replaced the old set.
  Get-Process usque -ErrorAction SilentlyContinue | Where-Object {
    try {
      $_.Path -and $_.Path.StartsWith($ExeRoot, [StringComparison]::OrdinalIgnoreCase) -and ($Keep -notcontains $_.Id)
    } catch { $false }
  } | ForEach-Object { Stop-ProcessHard -ProcessId ([int]$_.Id) | Out-Null }
}

# Snapshot + replace the gateway proxy list. The caller stores the snapshot in
# usque-pool.json so usque-stop can put the original list back.
# Hot-reload the gateway's config so a proxy change applies to NEW requests
# without stopping the process - in-flight streams keep their old connection.
# The dashboard needs a session cookie and a CSRF token on writes.
function Invoke-GatewayConfigReload {
  param([string]$ConfigPath = $config)
  try {
    $cj = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $base = 'http://127.0.0.1:8081'
    if ($cj.webui -and $cj.webui.listen) { $base = 'http://' + [string]$cj.webui.listen }
    $user = if ($cj.webui -and $cj.webui.username) { [string]$cj.webui.username } else { 'admin' }
    $pass = [string]$env:OC_UNLIMITED_WEBUI_PASSWORD
    if (-not $pass) {
      $pf = Join-Path $env:LOCALAPPDATA 'oc-unlimited\webui-password'
      if (Test-Path -LiteralPath $pf) { $pass = [IO.File]::ReadAllText($pf).Trim() }
    }
    if (-not $pass) { $pass = 'changeme-changeme' }
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $body = @{ username = $user; password = $pass } | ConvertTo-Json -Compress
    $login = Invoke-RestMethod -Uri ($base + '/api/auth/login') -Method Post -ContentType 'application/json' -Body $body -WebSession $session -TimeoutSec 8
    $csrf = [string]$login.csrf_token
    if (-not $csrf) { return $false }
    [void](Invoke-RestMethod -Uri ($base + '/api/config/reload') -Method Post -WebSession $session -Headers @{ 'X-CSRF-Token' = $csrf } -TimeoutSec 8)
    return $true
  } catch {
    Write-Warn ("gateway hot-reload failed: " + $_.Exception.Message)
    return $false
  }
}

# Write the proxy list and adopt it with the least disruptive path available:
# hot reload first, process restart only as a fallback.
function Apply-GatewayProxies {
  param([string[]]$ProxyLines, [string]$ConfigPath = $config, [string]$ProxyFile = '', [int]$TimeoutSec = 6)
  $snap = Set-GatewayUsqueProxies -ConfigPath $ConfigPath -ProxyLines $ProxyLines -ProxyFile $ProxyFile
  if (-not $snap) { return $null }
  if (Invoke-GatewayConfigReload -ConfigPath $ConfigPath) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
      if ((Get-GatewayProxyTotal) -ge @($ProxyLines).Count) { return $snap }
      Start-Sleep -Milliseconds 300
    }
    Write-Warn 'gateway reload did not report the new proxy list in time - restarting'
  }
  if (Restart-GatewayForProxies -Wanted @($ProxyLines).Count) { return $snap }
  # The running gateway may still hold the new proxy list even though adoption
  # failed. Restoring config.json alone leaves config and runtime disagreeing;
  # push the restored list into the live gateway so they converge again.
  [void](Restore-GatewayProxies -ConfigPath $ConfigPath -Snapshot $snap)
  [void](Invoke-GatewayConfigReload -ConfigPath $ConfigPath)
  return $null
}

function Set-GatewayUsqueProxies {
  param([string]$ConfigPath = $config, [string[]]$ProxyLines, [string]$ProxyFile = '')
  if (-not (Test-Path -LiteralPath $ConfigPath)) { Write-Err "config not found: $ConfigPath"; return $null }
  $cfg = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
  $snap = [pscustomobject]@{
    proxies   = if ($cfg.PSObject.Properties.Name -contains 'proxies') { @($cfg.proxies) } else { @() }
    proxyfile = if ($cfg.PSObject.Properties.Name -contains 'proxyfile') { [string]$cfg.proxyfile } else { '' }
  }
  $cfg.proxies = @($ProxyLines)
  $cfg.proxyfile = $ProxyFile
  Write-GatewayConfig -ConfigPath $ConfigPath -ConfigObject $cfg
  return $snap
}

function Restore-GatewayProxies {
  param([string]$ConfigPath = $config, $Snapshot)
  if (-not (Test-Path -LiteralPath $ConfigPath)) { return $false }
  $cfg = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
  $cfg.proxies = @($Snapshot.proxies)
  $cfg.proxyfile = [string]$Snapshot.proxyfile
  Write-GatewayConfig -ConfigPath $ConfigPath -ConfigObject $cfg
  return $true
}

# The lane only runs with CloudflareWARP stopped, so the marker records whether
# the service was up when the lane first took over. A rebuild sees the service
# already stopped (because the lane stopped it) and must inherit that record -
# otherwise usque-stop has no evidence that WARP should come back and leaves the
# host with no egress.
function Get-UsqueWarpWasRunning {
  param($Prior, [bool]$WarpRunning)
  if ($WarpRunning) { return $true }
  if ($Prior -and $Prior.PSObject.Properties.Name -contains 'warp_was_running') {
    return [bool]$Prior.warp_was_running
  }
  return $false
}

function Start-UsquePool {
  param([int]$Count = $script:UsqueDefaultExits, [switch]$Fresh, [string]$Mode = '')
  if ($Count -lt 1) { $Count = 1 }
  if ($Count -gt $script:UsqueMaxExits) { $Count = $script:UsqueMaxExits }

  $exePath = Get-UsqueExe
  if (-not $exePath) { return $false }

  $gatewayWasRunning = [bool](Get-GatewayPid)
  $svc = Get-Service -Name $script:UsqueWarpService -ErrorAction SilentlyContinue
  $warpWasRunning = [bool]($svc -and $svc.Status -eq 'Running')
  if ($warpWasRunning -and -not (Test-Elevated)) {
    Write-Err 'stopping the Cloudflare WARP service needs elevation; its WFP filter blocks every usque socket'
    Write-Err ('run from an elevated shell: powershell -NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" usque-pool ' + $Count)
    return $false
  }

  # The gateway's own userspace WARP pool outranks config.json.proxies. If it is
  # enabled, the loopback lane never carries egress on a default config unless
  # the pool is paused first. Abort rather than serve a lane that cannot route.
  $warpPoolWasOn = Get-GatewayWarpEnabled
  $poolSuspended = $false
  if ($warpPoolWasOn) {
    $sus = Suspend-GatewayWarpPoolForLane
    if ($sus -eq 'n/a') {
      Write-Err 'usque pool: could not pause the gateway WARP pool; the loopback lane cannot own egress'
      return $false
    }
    $poolSuspended = $true
  }

  if (-not (Test-Path -LiteralPath $script:UsqueAccountsDir)) { New-Item -ItemType Directory -Force -Path $script:UsqueAccountsDir | Out-Null }
  $logDir = Join-Path $script:UsqueAccountsDir 'logs'
  if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

  $prior = Read-UsqueState
  $priorExits = if ($prior -and $prior.exits) { @($prior.exits) } else { @() }
  $priorEnabled = [bool]($prior -and $prior.enabled)
  $persistedMode = if ($prior -and $prior.PSObject.Properties['preferred_mode']) { [string]$prior.preferred_mode } else { '' }
  $laneMode = Resolve-UsqueLaneMode -Requested $Mode -Persisted $persistedMode -Default $script:UsqueExitMode
  $prevSnapshot = $null
  if ($prior -and $prior.prev -and $prior.prev.proxies) {
    $prevSnapshot = [pscustomobject]@{ proxies = @($prior.prev.proxies); proxyfile = [string]$prior.prev.proxyfile }
  }
  if (-not $prevSnapshot) {
    $cfgNow = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
    $prevSnapshot = [pscustomobject]@{
      proxies   = if ($cfgNow.PSObject.Properties.Name -contains 'proxies') { @($cfgNow.proxies) } else { @('direct') }
      proxyfile = if ($cfgNow.PSObject.Properties.Name -contains 'proxyfile') { [string]$cfgNow.proxyfile } else { '' }
    }
  }

  $stamp = Get-Date -Format 'yyyyMMddHHmmss'
  if ($Fresh) {
    # A fresh rebuild replaces the lane on purpose. Clear every usque process
    # from this install first, including a fleet the state file no longer
    # describes, so the new exits cannot race a surviving old set onto new ports.
    Write-Info 'usque pool: fresh rebuild - stopping any existing usque processes'
    try { Stop-UsqueProcesses -Exits @() -Keep @() } catch {}
    Start-Sleep -Milliseconds 300
  }
  $exits = @()
  $started = @()
  $usedPorts = @()
  $warpStopped = $false
  try {
    # Start the listeners first, while WARP is still up. The handshake cannot
    # complete yet, but the processes exist, which lets the state marker hold the
    # supervisor out before WARP is stopped. That closes the 15s race where the
    # supervisor could reconnect WARP right after Stop-Service.
    for ($i = 1; $i -le $Count; $i++) {
      $cfgName = if ($Fresh) { "exit-$stamp-$i.json" } else { "exit$i.json" }
      $cfgPath = Join-Path $script:UsqueAccountsDir $cfgName
      $cfg = Register-UsqueExit -Exe $exePath -ConfigPath $cfgPath -AccountsDir $script:UsqueAccountsDir -Label ("exit{0}" -f $i)
      if (-not $cfg) { Write-Warn ("  exit {0}: registration failed - skipping" -f $i); continue }
      $port = Get-UsquePort -Used $usedPorts
      if ($port -le 0) { Write-Warn '  no free loopback port left; stopping at the exits already up'; break }
      $proc = Start-UsqueExit -Exe $exePath -ConfigPath $cfg -Port $port -LogDir $logDir -Mode $laneMode
      $started += $proc
      if (-not (Wait-UsquePort -Port $port -TimeoutSec 20)) {
        Write-Warn ("  exit {0}: did not listen on {1} - skipping" -f $i, $port)
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        continue
      }
      $usedPorts += $port
      $exits += [pscustomobject]@{
        index = $i; port = $port; pid = $proc.Id; config = $cfg; ip = ''; healthy = $false
        mode = $laneMode
        created_at = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      }
    }

    if (@($exits).Count -eq 0) {
      Write-Err 'no usque exit came up; rolling back'
      throw 'no exits'
    }

    $marker = [pscustomobject]@{
      enabled             = $true
      auto                = $true
      created             = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      count               = @($exits).Count
      base_port           = $script:UsqueBasePort
      mode                = $laneMode
      preferred_mode      = $laneMode
      target_count        = $Count
      rotate_minutes      = $script:UsqueRotateMinutes
      last_rotate         = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      warp_was_running    = Get-UsqueWarpWasRunning -Prior $prior -WarpRunning $warpWasRunning
      gateway_was_running = $gatewayWasRunning
      prev                = $prevSnapshot
      exits               = $exits
    }
    # Hold the supervisor out before the WARP filter is removed.
    Write-UsqueState -State $marker

    if ($warpWasRunning) {
      Write-Info 'stopping CloudflareWARP service (usque needs its WFP filter gone)...'
      try { Stop-Service -Name $script:UsqueWarpService -Force -ErrorAction Stop } catch {
        throw ('could not stop CloudflareWARP: ' + $_.Exception.Message)
      }
      $warpStopped = $true
      $deadline = (Get-Date).AddSeconds(25)
      while ((Get-Date) -lt $deadline) {
        $s = Get-Service -Name $script:UsqueWarpService -ErrorAction SilentlyContinue
        if (-not $s -or $s.Status -eq 'Stopped') { break }
        Start-Sleep -Milliseconds 300
      }
      $s = Get-Service -Name $script:UsqueWarpService -ErrorAction SilentlyContinue
      if ($s -and $s.Status -ne 'Stopped') { throw 'CloudflareWARP did not stop' }
    }

    $healthy = @()
    $modeFellBack = $false
    foreach ($e in @($exits)) {
      $probe = Test-UsqueExit -Port $e.port
      if (-not $probe.Ok) { Start-Sleep -Seconds 3; $probe = Test-UsqueExit -Port $e.port }
      if (-not $probe.Ok) {
        # The port listened but the tunnel never carried traffic: most likely
        # UDP/443 is blocked under l4. Retry the same config over HTTP/2.
        Write-Warn ("  exit {0}: {1} did not carry WARP traffic - retrying" -f $e.index, $e.mode)
        Stop-Process -Id ([int]$e.pid) -Force -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 20; $i++) {
          if (-not (Get-NetTCPConnection -LocalPort ([int]$e.port) -State Listen -ErrorAction SilentlyContinue)) { break }
          Start-Sleep -Milliseconds 250
        }
        $retry = Start-UsqueExitVerified -Exe $exePath -ConfigPath $e.config -Port ([int]$e.port) -LogDir $logDir -Mode $e.mode -AllowFallback
        if ($retry) {
          $probe = [pscustomobject]@{ Ok = $true; Ip = $retry.Ip }
          $e.pid = $retry.Pid
          if ([string]$retry.Mode -ne [string]$laneMode) { $modeFellBack = $true }
          $e.mode = $retry.Mode
        }
      }
      if (-not $probe.Ok) {
        Write-Warn ("  exit {0}: SOCKS {1} did not carry WARP traffic - dropping" -f $e.index, $e.port)
        Stop-Process -Id ([int]$e.pid) -Force -ErrorAction SilentlyContinue
        continue
      }
      $e.ip = $probe.Ip
      # Never admit two exits behind one /64: the gateway would list two proxies
      # sharing one quota bucket. Drop the later candidate and free its process;
      # the standby/refill path can add a genuinely distinct block later.
      if (Test-UsqueSubnetTaken -Ip ([string]$e.ip) -Exits $healthy) {
        Write-Warn ("  exit {0}: duplicate /64 {1} - dropping (shared block)" -f $e.index, (Get-UsqueSubnet64 ([string]$e.ip)))
        Stop-Process -Id ([int]$e.pid) -Force -ErrorAction SilentlyContinue
        continue
      }
      $e.healthy = $true
      $healthy += $e
      Write-Ok ("  exit {0}: 127.0.0.1:{1} -> {2} ({3})" -f $e.index, $e.port, $probe.Ip, $e.mode)
    }

    if (@($healthy).Count -eq 0) {
      Write-Err 'no usque exit carried WARP traffic; rolling back'
      throw 'no healthy exits'
    }

    $state = [pscustomobject]@{
      enabled             = $true
      auto                = $true
      created             = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      count               = @($healthy).Count
      base_port           = $script:UsqueBasePort
      mode                = $laneMode
      preferred_mode      = $laneMode
      target_count        = $Count
      rotate_minutes      = $script:UsqueRotateMinutes
      last_rotate         = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      warp_was_running    = Get-UsqueWarpWasRunning -Prior $prior -WarpRunning $warpWasRunning
      gateway_was_running = $gatewayWasRunning
      prev                = $prevSnapshot
      exits               = $healthy
    }
    if ($modeFellBack) { Add-UsqueFallbackCount -State $state | Out-Null }
    Write-UsqueState -State $state

    # Kill whatever the previous pass left, recorded or not. A state file that
    # says disabled can still describe live exits after a failed stop.
    $keep = @($healthy | ForEach-Object { [int]$_.pid })
    $old = @($priorExits | Where-Object { $keep -notcontains [int]$_.pid })
    Stop-UsqueProcesses -Exits $old -Keep $keep

    $proxyLines = ConvertTo-UsqueProxyLines -Exits $healthy
    if (@($proxyLines).Count -eq 0) { throw 'no healthy usque proxies to publish' }
    Write-Info 'adopting the usque proxies on the gateway...'
    # Hot reload first: a lane start must not truncate an in-flight opencode
    # stream. Restart-GatewayForProxies is only the fallback inside Apply.
    if (-not (Apply-GatewayProxies -ProxyLines @($proxyLines))) { throw 'gateway did not adopt the usque proxies' }
    # Start-Gateway repairs a lane whose exits are gone. If that repair fired, the
    # marker is disabled and the gateway is serving the old proxies - never call
    # that a working lane.
    if (-not (Test-UsqueLaneActive)) { throw 'usque exits did not survive the gateway restart' }
    $modeMix = (@($healthy | Group-Object mode | Sort-Object Name | ForEach-Object { '{0} x{1}' -f $_.Name, $_.Count }) -join ', ')
    Write-Ok ("usque lane active: {0} exit(s) via {1}" -f @($healthy).Count, $modeMix)
    return $true
  } catch {
    Write-Err ('usque pool failed: ' + $_.Exception.Message)
    try { Stop-UsqueProcesses -Exits (@($exits) + @($started | ForEach-Object { [pscustomobject]@{ pid = $_.Id } })) } catch {}
    try { Stop-Gateway | Out-Null } catch {}
    try { if ($prevSnapshot) { Restore-GatewayProxies -ConfigPath $config -Snapshot $prevSnapshot | Out-Null } } catch {}
    if ($poolSuspended) { try { [void](Resume-GatewayWarpPoolAfterLane) } catch {} }
    try {
      Write-UsqueState -State ([pscustomobject]@{
        enabled = $false; auto = $true; count = 0; exits = @(); prev = $prevSnapshot
        warp_was_running = $warpWasRunning; gateway_was_running = $gatewayWasRunning
      })
    } catch {}
    if ($warpStopped) {
      try { Start-Service -Name $script:UsqueWarpService -ErrorAction Stop; Start-Sleep -Seconds 3 } catch { Write-Warn 'could not restart CloudflareWARP' }
    }
    try { [void](Start-Gateway) } catch {}
    return $false
  }
}

# Replace a single exit in place, on its existing loopback port. The gateway
# proxy list is keyed by port, so keeping the port means config.json is untouched
# and the rest of the fleet never drops. Registration is retried until the new
# /64 differs from every sibling (or the attempts run out, in which case the
# working-but-colliding exit is kept rather than leaving the lane short).
function Invoke-UsqueExitReplace {
  param([int]$Port = 0, [int]$MaxAttempts = 6, [switch]$NoLock, [hashtable]$Probes = $null, [switch]$DeferIfBusy)
  if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
  $lock = $null
  if (-not $NoLock) {
    $lock = Enter-UsqueLaneLock -Label 'usque-replace'
    if (-not $lock) { Write-Err 'usque lane: another start/stop is still running; not replacing'; return $false }
  }
  try {
    $st = Read-UsqueState
    if (-not $st -or -not [bool]$st.enabled) { Write-Err 'usque lane is not active; nothing to replace'; return $false }
    $exits = @($st.exits)
    if ($exits.Count -eq 0) { Write-Err 'usque lane has no exits recorded'; return $false }

    # state.ip is the registration-time snapshot and goes stale, so measure the
    # live /64 of every exit before deciding what collides. A maintenance pass
    # already probed the fleet and passes the results in; a direct call probes.
    $live = @()
    foreach ($e in $exits) {
      $p = [int]$e.port
      $probe = if ($Probes -and $Probes.ContainsKey($p)) { $Probes[$p] } else { Test-UsqueExit -Port $p }
      $ip = if ($probe.Ok) { $probe.Ip } else { '' }
      $live += [pscustomobject]@{ Port = $p; Ip = $ip; Exit = $e; Subnet = (Get-UsqueSubnet64 $ip) }
    }

    $target = $null
    if ($Port -gt 0) {
      $target = @($live | Where-Object { $_.Port -eq $Port }) | Select-Object -First 1
      if (-not $target) { Write-Err ('no exit is listening on port {0}' -f $Port); return $false }
    } else {
      $pick = Find-UsqueReplaceTarget -Exits $live
      if (-not $pick) { Write-Ok 'every exit already has a distinct /64; nothing to replace'; return $true }
      $target = @($live | Where-Object { $_.Port -eq $pick.Port }) | Select-Object -First 1
    }

    $port = [int]$target.Port
    $oldExit = $target.Exit
    $oldConfig = [string]$oldExit.config
    $others = @($live | Where-Object { $_.Port -ne $port -and $_.Subnet } | Select-Object -ExpandProperty Subnet -Unique)

    # Registration is expensive and killing a busy exit truncates a client stream,
    # so refuse before spending anything. Callers that can retry pass -DeferIfBusy.
    if ($DeferIfBusy -and (Test-UsqueExitBusy -Port $port)) {
      Write-Info ('  replace: port {0} is serving a stream; leaving it for the next pass' -f $port)
      return $true
    }

    $exePath = Get-UsqueExe
    if (-not $exePath) { return $false }
    $logDir = Join-Path $script:UsqueAccountsDir 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

    # A replace must never sweep the healthy fleet: pass every other exit's pid as
    # Keep so Stop-UsqueProcesses only touches the one we are replacing.
    $keep = @($exits | Where-Object { [int]$_.port -ne $port } | ForEach-Object { [int]$_.pid })

    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    $best = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
      $cfgName = 'exit-replace-{0}-{1}.json' -f $stamp, $attempt
      $cfgPath = Join-Path $script:UsqueAccountsDir $cfgName
      if (Test-Path -LiteralPath $cfgPath) {
        $cfgPath = Join-Path $script:UsqueAccountsDir ('exit-replace-{0}-{1}-{2}.json' -f $stamp, $attempt, [Guid]::NewGuid().ToString('N').Substring(0, 6))
      }
      $source = 'register'
      $cfg = $null
      # First attempt prefers an identity that was enrolled ahead of time; the
      # swap then costs a process start instead of an 8 s registration.
      if ($attempt -eq 1) {
        $cfg = Move-UsqueStandbyInto -Destination $cfgPath
        if ($cfg) { $source = 'standby'; Write-Info '  replace: using a pre-registered standby identity' }
      }
      if (-not $cfg) {
        Write-Info ('  replace attempt {0}/{1}: registering a fresh WARP identity' -f $attempt, $MaxAttempts)
        $cfg = Register-UsqueExit -Exe $exePath -ConfigPath $cfgPath -AccountsDir $script:UsqueAccountsDir -Label ("replace-{0}" -f $attempt)
      }
      if (-not $cfg) { Write-Warn '  registration failed; retrying'; continue }

      # Register first, then swap: a failed registration leaves the old exit up
      # instead of darkening the port.
      Stop-UsqueProcesses -Exits @($oldExit) -Keep $keep
      $mode = if ($oldExit.mode) { [string]$oldExit.mode } else { $script:UsqueExitMode }
      $r = Start-UsqueExitVerified -Exe $exePath -ConfigPath $cfg -Port $port -LogDir $logDir -Mode $mode -AllowFallback
      if (-not $r) {
        Write-Warn ('  exit did not carry WARP traffic on port {0}; retrying' -f $port)
        continue
      }
      $subnet = $r.Subnet
      if ($others -notcontains $subnet) {
        $best = [pscustomobject]@{ Pid = $r.Pid; Config = $cfg; Ip = $r.Ip; Subnet = $subnet; Mode = $r.Mode; Unique = $true; Source = $source }
        break
      }
      if ($attempt -ge $MaxAttempts) {
        # Keep the last working attempt even though its /64 collides: a live
        # colliding exit beats a dark port.
        $best = [pscustomobject]@{ Pid = $r.Pid; Config = $cfg; Ip = $r.Ip; Subnet = $subnet; Mode = $r.Mode; Unique = $false; Source = $source }
        break
      }
      Write-Warn ('  new /64 {0} still collides with a sibling; retrying' -f $subnet)
      Stop-Process -Id $r.Pid -Force -ErrorAction SilentlyContinue
    }

    if (-not $best) {
      Write-Err 'could not register a working replacement; restoring the previous exit'
      if ($oldConfig -and (Test-Path -LiteralPath $oldConfig)) {
        $mode = if ($oldExit.mode) { [string]$oldExit.mode } else { $script:UsqueExitMode }
        $r = Start-UsqueExitVerified -Exe $exePath -ConfigPath $oldConfig -Port $port -LogDir $logDir -Mode $mode -AllowFallback
        if ($r) { $oldExit.pid = $r.Pid; $oldExit.mode = $r.Mode }
        Write-UsqueState -State $st
      }
      return $false
    }

    # State written before v1.8 has no replaced_at property. Assigning it directly
    # throws on a PSCustomObject, so add or overwrite the note property instead.
    $replacedAt = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    foreach ($e in $exits) {
      if ([int]$e.port -eq $port) {
        $e.pid = $best.Pid
        $e.config = $best.Config
        $e.ip = $best.Ip
        $e.healthy = $true
        $e | Add-Member -NotePropertyName mode -NotePropertyValue $best.Mode -Force
        $e | Add-Member -NotePropertyName replaced_at -NotePropertyValue $replacedAt -Force
        $e | Add-Member -NotePropertyName source -NotePropertyValue $best.Source -Force
        $e | Add-Member -NotePropertyName subnet -NotePropertyValue $best.Subnet -Force
      }
    }
    $st.exits = $exits
    Add-UsqueBlockChange -Port $port -OldIp ([string]$oldExit.ip) -NewIp ([string]$best.Ip) -Source $best.Source -Reason 'replace'
    if ([string]$best.Mode -ne [string]$mode) { Add-UsqueFallbackCount -State $st | Out-Null }
    Write-UsqueState -State $st

    if ($best.Unique) {
      Write-Ok ('replaced exit on port {0}: {1} (distinct /64)' -f $port, $best.Ip)
    } else {
      Write-Warn ('replaced exit on port {0}: {1} - /64 still shared after {2} attempt(s)' -f $port, $best.Ip, $MaxAttempts)
    }
    if (-not (Test-UsqueLaneActive)) { Write-Err 'the lane is no longer active after the replace'; return $false }
    return [bool]$best.Unique
  } finally { if ($lock) { Exit-UsqueLaneLock $lock } }
}

# Append a brand-new exit at the tail of the fleet on a free loopback port. The
# pool is a list of quota buckets, not a fixed set of ports: when one bucket is
# burned the lane needs another bucket, and swapping the identity on an existing
# port only recycles the same slot. Registration is retried until the new /64
# differs from every sibling, because a colliding append buys nothing.
function Add-UsqueExit {
  param([int]$MaxAttempts = 5, [switch]$NoLock, [hashtable]$Probes = $null, [string]$Reason = 'append')
  if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
  $lock = $null
  if (-not $NoLock) {
    $lock = Enter-UsqueLaneLock -Label 'usque-append'
    if (-not $lock) { Write-Err 'usque lane: another start/stop is still running; not appending'; return $false }
  }
  try {
    $st = Read-UsqueState
    if (-not $st -or -not [bool]$st.enabled) { Write-Err 'usque lane is not active; nothing to append to'; return $false }
    $exits = @($st.exits)
    if ($exits.Count -eq 0) { Write-Err 'usque lane has no exits recorded'; return $false }
    if ($exits.Count -ge [int]$script:UsqueMaxExits) {
      Write-Info ('  append: fleet already at the {0}-exit ceiling' -f $script:UsqueMaxExits)
      return $false
    }

    $exePath = Get-UsqueExe
    if (-not $exePath) { Write-Err '  append: usque binary unavailable'; return $false }
    $logDir = Join-Path $script:UsqueAccountsDir 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

    $usedPorts = @($exits | ForEach-Object { [int]$_.port })
    $port = Get-UsquePort -Used $usedPorts
    if ($port -le 0) { Write-Err '  append: no free loopback port left'; return $false }

    # Measure the live /64 of every sibling before spending a registration; a
    # stale state.ip would let a duplicate through.
    $others = @()
    foreach ($e in $exits) {
      $p = [int]$e.port
      $probe = if ($Probes -and $Probes.ContainsKey($p)) { $Probes[$p] } else { $null }
      $ip = if ($probe -and $probe.Ok) { [string]$probe.Ip } else { [string]$e.ip }
      $subnet = Get-UsqueSubnet64 $ip
      if ($subnet) { $others += $subnet }
    }
    $others = @($others | Select-Object -Unique)

    $mode = if ($st.mode) { [string]$st.mode } else { $script:UsqueExitMode }
    $maxIndex = 0
    foreach ($e in $exits) { try { if ([int]$e.index -gt $maxIndex) { $maxIndex = [int]$e.index } } catch {} }
    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    $best = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
      $cfgName = 'exit-append-{0}-{1}.json' -f $stamp, $attempt
      $cfgPath = Join-Path $script:UsqueAccountsDir $cfgName
      if (Test-Path -LiteralPath $cfgPath) {
        $cfgPath = Join-Path $script:UsqueAccountsDir ('exit-append-{0}-{1}-{2}.json' -f $stamp, $attempt, [Guid]::NewGuid().ToString('N').Substring(0, 6))
      }
      $source = 'register'
      $cfg = $null
      if ($attempt -eq 1) {
        $cfg = Move-UsqueStandbyInto -Destination $cfgPath
        if ($cfg) { $source = 'standby'; Write-Info '  append: using a pre-registered standby identity' }
      }
      if (-not $cfg) {
        Write-Info ('  append attempt {0}/{1}: registering a fresh WARP identity on port {2}' -f $attempt, $MaxAttempts, $port)
        $cfg = Register-UsqueExit -Exe $exePath -ConfigPath $cfgPath -AccountsDir $script:UsqueAccountsDir -Label ("append-{0}" -f $attempt)
      }
      if (-not $cfg) { Write-Warn '  append: registration failed; retrying'; continue }

      $r = Start-UsqueExitVerified -Exe $exePath -ConfigPath $cfg -Port $port -LogDir $logDir -Mode $mode -AllowFallback
      if (-not $r) {
        Write-Warn ('  append: no WARP traffic on port {0}; retrying' -f $port)
        continue
      }
      if ($others -notcontains [string]$r.Subnet) {
        $best = [pscustomobject]@{ Pid = $r.Pid; Config = $cfg; Ip = $r.Ip; Subnet = $r.Subnet; Mode = $r.Mode; Unique = $true; Source = $source }
        break
      }
      if ($attempt -ge $MaxAttempts) {
        # A live exit on a shared /64 still adds gateway concurrency even if it
        # does not add a fresh bucket; keep it rather than leave a dead port.
        $best = [pscustomobject]@{ Pid = $r.Pid; Config = $cfg; Ip = $r.Ip; Subnet = $r.Subnet; Mode = $r.Mode; Unique = $false; Source = $source }
        break
      }
      Write-Warn ('  append: new /64 {0} collides with a sibling; retrying' -f $r.Subnet)
      Stop-Process -Id $r.Pid -Force -ErrorAction SilentlyContinue
    }

    if (-not $best) {
      Write-Err '  append: could not register a working exit; leaving the fleet as-is'
      return $false
    }

    $maxIndex++
    $exitObj = [pscustomobject]@{
      index      = $maxIndex
      port       = $port
      pid        = $best.Pid
      config     = $best.Config
      ip         = $best.Ip
      healthy    = $true
      mode       = $best.Mode
      created_at = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    $exitObj | Add-Member -NotePropertyName subnet -NotePropertyValue $best.Subnet -Force
    $exitObj | Add-Member -NotePropertyName source -NotePropertyValue $best.Source -Force

    $st.exits = @($exits) + @($exitObj)
    $st | Add-Member -NotePropertyName count -NotePropertyValue @($st.exits).Count -Force
    Write-UsqueState -State $st
    Add-UsqueBlockChange -Port $port -OldIp '' -NewIp ([string]$best.Ip) -Source $best.Source -Reason $Reason | Out-Null
    Add-UsqueAttemptRecord -Op 'append' -Label ("append-{0}" -f $maxIndex) -Ok ([bool]$best.Unique) -Mode ([string]$best.Mode) -ErrorText $(if ($best.Unique) { '' } else { 'shared /64' }) | Out-Null

    # Adopt the expanded list without a restart: a restart here truncates any
    # in-flight client stream, and the new port is usable the moment the gateway
    # reloads its proxy list. Apply-GatewayProxies verifies the reload.
    $lines = ConvertTo-UsqueProxyLines -Exits @($st.exits)
    if (@($lines).Count -gt 0 -and (Apply-GatewayProxies -ProxyLines @($lines))) {
      Write-Ok '  append: gateway reloaded on the expanded proxy list'
    } else {
      Write-Warn '  append: gateway did not adopt the expanded proxy list; the new exit is not in rotation yet'
    }

    if ($best.Unique) {
      Write-Ok ('appended exit {0} on port {1}: {2} (distinct /64, fleet now {3})' -f $maxIndex, $port, $best.Ip, @($st.exits).Count)
    } else {
      Write-Warn ('appended exit {0} on port {1}: {2} - /64 still shared after {3} attempt(s)' -f $maxIndex, $port, $best.Ip, $MaxAttempts)
    }
    return [bool]$best.Unique
  } finally { if ($lock) { Exit-UsqueLaneLock $lock } }
}

# Distinct egress /64s in a fleet. Two exits behind one block share a quota
# bucket, so the live process count is the wrong measure of lane width.
function Get-UsqueDistinctSubnets {
  param($Exits)
  $out = @()
  foreach ($e in @($Exits)) {
    if (-not $e) { continue }
    $subnet = Get-UsqueSubnet64 ([string]$e.ip)
    if ($subnet -and $out -notcontains $subnet) { $out += $subnet }
  }
  return $out
}

# Restore the fleet to its target size. The measure is DISTINCT /64s, not live
# processes: two exits behind one block share a quota bucket, so a duplicate is
# worth nothing. Append first, then retire the duplicate, so the fleet never
# dips below target while the replacement is being registered.
function Invoke-UsqueAppendRefill {
  param([int]$Target = -1, [int]$MaxAdds = 1, [switch]$NoLock, [hashtable]$Probes = $null)
  $st = Read-UsqueState
  if (-not $st -or -not [bool]$st.enabled) { return 0 }
  if ($Target -lt 0) {
    $Target = [int]$script:UsqueDefaultExits
    if ($null -ne $st.target_count) { try { $Target = [int]$st.target_count } catch {} }
  }
  if ($Target -le 0) { return 0 }
  if ($Target -gt [int]$script:UsqueMaxExits) { $Target = [int]$script:UsqueMaxExits }
  $healthy = @($st.exits | Where-Object { $_ -and $_.healthy -ne $false })
  $subnets = @(Get-UsqueDistinctSubnets -Exits $healthy)
  $short = $Target - $subnets.Count
  if ($short -le 0) { return 0 }
  if ($MaxAdds -lt 1) { $MaxAdds = 1 }
  if ($short -gt $MaxAdds) { $short = $MaxAdds }
  Write-Info ('  append: fleet has {0} distinct /64 of {1} wanted; adding {2}' -f $subnets.Count, $Target, $short)
  $added = 0
  for ($i = 0; $i -lt $short; $i++) {
    if (-not (Add-UsqueExit -NoLock:$NoLock -Probes $Probes -Reason 'refill')) { break }
    $added++
  }
  if ($added -gt 0) { Remove-UsqueDuplicateExits -NoLock:$NoLock | Out-Null }
  return $added
}

# A duplicate /64 is dead weight in the gateway list: it burns a slot, adds a
# SOCKS hop, and shares the bucket it was supposed to widen. Keep the lowest
# port per subnet (deterministic, matches gateway list order) and retire the
# rest once a distinct replacement is up.
function Remove-UsqueDuplicateExits {
  param([switch]$NoLock)
  $st = Read-UsqueState
  if (-not $st -or -not [bool]$st.enabled) { return 0 }
  $exits = @($st.exits | Where-Object { $_ })
  if ($exits.Count -lt 2) { return 0 }
  $seen = @{}
  $drop = @()
  foreach ($e in ($exits | Sort-Object @{ Expression = { Get-UsqueExitRefreshAt -Exit $_ } }, @{ Expression = { [int]$_.port } })) {
    $subnet = Get-UsqueSubnet64 ([string]$e.ip)
    if (-not $subnet) { continue }
    if ($seen.ContainsKey($subnet)) { $drop += $e } else { $seen[$subnet] = [int]$e.port }
  }
  if ($drop.Count -eq 0) { return 0 }
  $dropPorts = @($drop | ForEach-Object { [int]$_.port })
  $keepPids = @($exits | Where-Object { $dropPorts -notcontains [int]$_.port } | ForEach-Object { [int]$_.pid })
  Stop-UsqueProcesses -Exits $drop -Keep $keepPids | Out-Null
  $st.exits = @($exits | Where-Object { $dropPorts -notcontains [int]$_.port })
  $st | Add-Member -NotePropertyName count -NotePropertyValue @($st.exits).Count -Force
  Write-UsqueState -State $st
  $lines = ConvertTo-UsqueProxyLines -Exits @($st.exits)
  if (@($lines).Count -gt 0 -and (Apply-GatewayProxies -ProxyLines @($lines))) {
    Write-Ok ('  append: retired {0} duplicate-/64 exit(s); gateway reloaded' -f $drop.Count)
  } else {
    Write-Warn '  append: gateway did not adopt the proxy list after retiring duplicates'
  }
  return $drop.Count
}

# The lane owns config.json.proxies whenever the state says enabled, even if
# every exit pid died. Rotation guards must key on that intent so a dead fleet
# cannot be swapped out from under the gateway without an explicit usque-stop.
function Test-UsqueLaneConfigured {
  $st = Read-UsqueState
  return [bool]($st -and [bool]$st.enabled)
}

# Replace/append writes a scratch config and its .out/.err per attempt, and
# nothing else deletes them. Sweep the ones no live exit references and that are
# older than the retention window so a real rotation cadence does not grow the
# directory without bound.
function Remove-UsqueScratch {
  param([int]$KeepHours = 6)
  try {
    $st = Read-UsqueState
    $keep = @()
    if ($st) { $keep = @($st.exits | Where-Object { $_ -and $_.config } | ForEach-Object { [IO.Path]::GetFileName([string]$_.config) }) }
    $cut = (Get-Date).AddHours(-1 * [Math]::Max(1, $KeepHours))
    $dir = $script:UsqueAccountsDir
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }
    $removed = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object {
      $_.Extension -eq '.json' -and $_.Name -match '^exit-(replace|append)-' -and ($keep -notcontains $_.Name) -and $_.LastWriteTime -lt $cut
    })) {
      $stem = [IO.Path]::GetFileNameWithoutExtension($f.Name)
      try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++ } catch {}
      $logDir = Join-Path $dir 'logs'
      foreach ($ext in @('.out', '.err')) {
        $lp = Join-Path $logDir ($stem + $ext)
        if (Test-Path -LiteralPath $lp) { try { Remove-Item -LiteralPath $lp -Force -ErrorAction Stop } catch {} }
      }
    }
    return $removed
  } catch { return 0 }
}

# Keep the running lane honest without rebuilding it: bring back dead exits on
# their existing configs first, replace only what cannot be revived, then spend
# at most one rotation on the oldest identity. One lane lock for the whole pass.
function Invoke-UsqueMaintain {
  param([int]$RotateMinutes = -1, [switch]$NoRotate)
  $lock = Enter-UsqueLaneLock -Label 'usque-maintain'
  if (-not $lock) { Write-Info 'usque lane: another transition is running; skipping maintenance'; return $true }
  try {
    $st = Read-UsqueState
    if (-not $st -or -not [bool]$st.enabled) { return $true }
    $exits = @($st.exits)
    if ($exits.Count -eq 0) { return $true }
    $exePath = Get-UsqueExe
    if (-not $exePath) { Write-Err 'usque maintain: binary unavailable'; return $false }
    $logDir = Join-Path $script:UsqueAccountsDir 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

    # Old state has no rotation fields. Adopt the current time as the baseline so
    # the first maintenance pass does not rotate merely because the file is old.
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $baselined = $false
    if ($null -eq $st.rotate_minutes) {
      $st | Add-Member -NotePropertyName rotate_minutes -NotePropertyValue $script:UsqueRotateMinutes -Force
      $baselined = $true
    }
    if ($null -eq $st.last_rotate -or [int64]$st.last_rotate -le 0) {
      $st | Add-Member -NotePropertyName last_rotate -NotePropertyValue $now -Force
      $baselined = $true
    }
    $stamped = $false
    foreach ($e in $exits) {
      if ($null -eq $e.created_at) {
        $e | Add-Member -NotePropertyName created_at -NotePropertyValue $now -Force
        $stamped = $true
      }
    }
    if ($baselined -or $stamped) { Write-UsqueState -State $st }

    # state.ip is a registration-time snapshot and usque can reconnect to a new
    # /64 without changing its pid. Refresh every live exit so quota accounting,
    # collision checks, and status output see the real egress.
    $refreshed = $false
    $liveExits = @($exits | Where-Object { Test-UsqueExitAlive -Exit $_ })
    $probes = Invoke-UsqueProbeBatch -Ports @($liveExits | ForEach-Object { [int]$_.port }) -TimeoutSec 8
    foreach ($e in $liveExits) {
      try {
        $probe = $probes[[int]$e.port]
        if (-not $probe -or -not $probe.Ok) {
          # A listener that stops answering is not healthy just because its pid
          # lives. Leaving the flag true made maintenance skip it forever and the
          # gateway kept routing to a dead port.
          if ($e.healthy -ne $false) {
            $e.healthy = $false
            $refreshed = $true
          }
          continue
        }
        if ([string]$e.ip -ne [string]$probe.Ip) {
          $changed = Add-UsqueBlockChange -Port ([int]$e.port) -OldIp ([string]$e.ip) -NewIp ([string]$probe.Ip) -Source 'refresh' -Reason 'refresh'
          if ($changed) {
            $e | Add-Member -NotePropertyName replaced_at -NotePropertyValue ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Force
            $e | Add-Member -NotePropertyName source -NotePropertyValue 'refresh' -Force
          }
          $e.ip = [string]$probe.Ip
          $e.healthy = $true
          $refreshed = $true
        }
      } catch {}
    }
    if ($refreshed) { Write-UsqueState -State $st }

    $replacedPorts = @()
    foreach ($e in $exits) {
      try {
        $alive = Test-UsqueExitAlive -Exit $e
        # A pid that lives while the probe fails is a wedged listener (usque keeps
        # the port open but never completes a handshake). Treat it like a dead
        # exit, otherwise it sits in the gateway list routing every request into
        # a black hole.
        if ($alive -and $e.healthy -ne $false) { continue }
        if ($alive) {
          Write-Warn ("  exit {0}: port {1} answers nothing; recycling it" -f $e.index, $e.port)
        } else {
          Write-Warn ("  exit {0}: pid {1} is gone; restarting on port {2}" -f $e.index, $e.pid, $e.port)
        }
        $r = Restart-UsqueExit -Exit $e -Exe $exePath -LogDir $logDir
        if ($r) {
          $prevMode = if ($e.mode) { [string]$e.mode } else { '' }
          $changed = Add-UsqueBlockChange -Port ([int]$e.port) -OldIp ([string]$e.ip) -NewIp ([string]$r.Ip) -Source 'revive' -Reason 'revive'
          if ($changed) {
            $e | Add-Member -NotePropertyName replaced_at -NotePropertyValue ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Force
            $e | Add-Member -NotePropertyName source -NotePropertyValue 'revive' -Force
          }
          $e.pid = $r.Pid; $e.ip = $r.Ip; $e.healthy = $true
          if ($r.Mode) {
            if ($prevMode -and [string]$r.Mode -ne $prevMode) { Add-UsqueFallbackCount -State $st | Out-Null }
            $e | Add-Member -NotePropertyName mode -NotePropertyValue $r.Mode -Force
          }
          $replacedPorts += [int]$e.port
          # Persist the new pid before any re-read below, or the next pass sees the
          # stale pid, restarts the same exit again, and never reaches rotation.
          Write-UsqueState -State $st
          Write-Ok ("  exit {0}: back up on {1} -> {2}" -f $e.index, $e.port, $r.Ip)
          continue
        }
        Write-Warn ("  exit {0}: same-config restart failed; replacing its /64" -f $e.index)
        if (Invoke-UsqueExitReplace -Port ([int]$e.port) -NoLock -MaxAttempts 4) {
          $replacedPorts += [int]$e.port
        }
      } catch {
        Write-Warn ("  exit {0}: maintenance error: {1}" -f $e.index, $_.Exception.Message)
      }
    }
    if ($replacedPorts.Count -gt 0) { $st = Read-UsqueState }

    # An exit with an established connection is mid-response. Rotating it would
    # kill the gateway's SOCKS stream and truncate the client's SSE body, so busy
    # exits are skipped and the next pass picks them up when idle.
    $busyPorts = @($st.exits | Where-Object { Test-UsqueExitBusy -Port ([int]$_.port) } | ForEach-Object { [int]$_.port })
    if ($busyPorts.Count -gt 0) {
      Write-Info ('  rotation: {0} exit(s) serving a stream; leaving them for the next pass' -f $busyPorts.Count)
    }

    # Per-exit rotation: an exit is eligible once its own /64 is older than the
    # refresh period. One enrollment per tick keeps the fleet cycling without a
    # burst; a burned block is refreshed on its own clock instead of waiting a
    # full N-exit cycle behind one lane-wide timer.
    $rotateTick = Get-UsqueRotationTickSeconds -State $st -RotateMinutes $RotateMinutes
    $spacingOpen = $false
    if ($rotateTick -gt 0) {
      $lastRotate = [int64]0
      if ($st.PSObject.Properties['last_rotate']) { try { $lastRotate = [int64]$st.last_rotate } catch { $lastRotate = 0 } }
      $spacingOpen = (([DateTimeOffset]::Now.ToUnixTimeSeconds() - $lastRotate) -ge $rotateTick)
    }
    if (-not $NoRotate -and $rotateTick -gt 0 -and $spacingOpen) {
      $dueExits = @(Get-UsqueRotationDueExits -State $st -RotateMinutes $RotateMinutes)
      $duePorts = @($dueExits | ForEach-Object { [int]$_.port })
      # Skip exits already handled this pass: otherwise a restart of a due exit
      # would satisfy the "already replaced" check and cancel rotation.
      $eligible = @($st.exits | Where-Object { $duePorts -contains [int]$_.port -and $replacedPorts -notcontains [int]$_.port })
      $rotatePool = @($eligible | Where-Object { $busyPorts -notcontains [int]$_.port })
      if ($rotatePool.Count -eq 0 -and $eligible.Count -gt 0) {
        # Every due candidate is busy. One deferred pass is fine; a second means
        # the lane would never refresh, so force the oldest and accept a cut stream.
        $deferred = 0
        if ($st.PSObject.Properties['rotation_deferred']) { try { $deferred = [int]$st.rotation_deferred } catch { $deferred = 0 } }
        $deferred++
        $st | Add-Member -NotePropertyName rotation_deferred -NotePropertyValue $deferred -Force
        Write-UsqueState -State $st
        if ($deferred -ge 2) {
          Write-Warn ('  rotation: all due exits busy for {0} pass(es); rotating anyway to keep the lane fresh' -f $deferred)
          $rotatePool = $eligible
          $st | Add-Member -NotePropertyName rotation_deferred -NotePropertyValue 0 -Force
          Write-UsqueState -State $st
        }
      }
      $target = Select-UsqueRotationTarget -Exits $rotatePool
      if ($target) {
        Write-Info ("  rotating exit {0} (port {1}) to a fresh /64" -f $target.index, $target.port)
        # The replace already needs every live /64 for its collision check; share
        # one probe pass instead of probing the fleet twice.
        $rotateProbes = Invoke-UsqueProbeBatch -Ports @($st.exits | ForEach-Object { [int]$_.port }) -TimeoutSec 8
        $rotated = Invoke-UsqueExitReplace -Port ([int]$target.port) -NoLock -MaxAttempts 4 -Probes $rotateProbes -DeferIfBusy
        if ($rotated) {
          $st | Add-Member -NotePropertyName rotation_deferred -NotePropertyValue 0 -Force
        } else {
          Write-Warn ('  rotation of port {0} did not produce a fresh /64; backing off until the next interval' -f $target.port)
        }
        # Advance the clock on an attempt too: a failed replace already spent up to
        # four registrations, and retrying every maintenance tick would burn more.
        $st = Read-UsqueState
        if ($st) {
          $st | Add-Member -NotePropertyName last_rotate -NotePropertyValue ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Force
          Write-UsqueState -State $st
        }
      }
    }

    # Pressure rotation: a client-visible anonymous failure means the gateway
    # tried every exit it allows and they all refused. One fresh identity beats
    # waiting out the interval, but never more than one per cooldown, or a bad
    # minute would cycle the whole fleet.
    if (-not $NoRotate -and $st -and [bool]$st.enabled) {
      $lastPressure = 0
      if ($st.PSObject.Properties['last_pressure_rotate']) {
        try { $lastPressure = [long]$st.last_pressure_rotate } catch { $lastPressure = 0 }
      }
      $sincePressure = [DateTimeOffset]::Now.ToUnixTimeSeconds() - $lastPressure
      if ($sincePressure -ge [int]$script:UsquePressureRotateSeconds -and (Test-UsqueUpstreamPressure)) {
        # Pressure means a request already failed, so a busy exit is fair game:
        # waiting for it to go idle is how the lane stayed burned until a manual
        # off/on. One rotation per cooldown keeps the cost bounded.
        $pool = @($st.exits | Where-Object { $replacedPorts -notcontains [int]$_.port })
        $target = Select-UsqueRotationTarget -Exits $pool
        if ($target) {
          Write-Info ("  pressure: a recent request failed on the anonymous lane; rotating exit {0} (port {1})" -f $target.index, $target.port)
          $pressureProbes = Invoke-UsqueProbeBatch -Ports @($st.exits | ForEach-Object { [int]$_.port }) -TimeoutSec 8
          $rotated = Invoke-UsqueExitReplace -Port ([int]$target.port) -NoLock -MaxAttempts 4 -Probes $pressureProbes -DeferIfBusy
          $st = Read-UsqueState
          if ($st) {
            $nowSec = [DateTimeOffset]::Now.ToUnixTimeSeconds()
            $st | Add-Member -NotePropertyName last_pressure_rotate -NotePropertyValue $nowSec -Force
            $st | Add-Member -NotePropertyName last_rotate -NotePropertyValue $nowSec -Force
            Write-UsqueState -State $st
          }
          if (-not $rotated) { Write-Warn '  pressure rotation did not produce a fresh /64; waiting for the next window' }
        }
      }
    }

    # Append refill: a rotation only recycles a slot; the fleet is short whenever
    # a build dropped a block or an append target was never reached. Add one
    # working exit at the tail per pass so the pool converges on its target
    # instead of silently running below it.
    if (-not $NoRotate -and $st -and [bool]$st.enabled) {
      try { Invoke-UsqueAppendRefill -NoLock | Out-Null } catch {
        Write-Warn ('  append: refill failed: ' + $_.Exception.Message)
      }
    }

    # Additive proxy refresh: an exit that was still unhealthy when the gateway
    # list was written never entered it. Add healthy ports that are missing;
    # never remove one, because a transient probe miss must not shrink the list.
    $st2 = Read-UsqueState
    if ($st2 -and [bool]$st2.enabled) {
      $wantPorts = @($st2.exits | Where-Object { $_.healthy -ne $false -and $_.ip } | ForEach-Object { [int]$_.port } | Sort-Object -Unique)
      $havePorts = @()
      try {
        $cfgJson = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
        $havePorts = @($cfgJson.proxies | ForEach-Object { if ([string]$_ -match ':(\d+)\s*$') { [int]$Matches[1] } } | Sort-Object -Unique)
      } catch {}
      $missing = @($wantPorts | Where-Object { $havePorts -notcontains $_ })
      if ($missing.Count -gt 0) {
        Write-Info ('  gateway proxy list is missing {0} healthy exit(s); refreshing' -f $missing.Count)
        $lines = ConvertTo-UsqueProxyLines -Exits @($st2.exits | Where-Object { $wantPorts -contains [int]$_.port })
        if (@($lines).Count -gt 0 -and (Apply-GatewayProxies -ProxyLines @($lines))) { Write-Ok 'gateway ready on the refreshed proxy list' }
        else { Write-Warn 'gateway did not adopt the refreshed proxy list' }
      }
    }
    # Refill after the swap, never before it: the pool exists to make the next
    # rotation fast, and one enrollment per pass keeps upstream rate limits calm.
    if ($st2 -and [bool]$st2.enabled) { Invoke-UsqueStandbyRefill | Out-Null }
    try { [void](Remove-UsqueScratch) } catch {}
    return $true
  } catch {
    Write-Warn ('usque maintenance failed: ' + $_.Exception.Message)
    return $false
  } finally { Exit-UsqueLaneLock $lock }
}

# warp-cli has no built-in timeout, and the WARP daemon can accept the socket
# but never answer while the supervisor races us to reconnect the service. An
# unbounded status call then hangs usque-stop forever, so every call is bounded.
# Re-register every live exit in place, keeping the same ports and the gateway
# list untouched. This is the light version of off/on: fresh egress /64s without
# stopping WARP, restarting the gateway, or rebuilding the lane.
function Invoke-UsqueRefresh {
  param([int]$Count = 0)
  $lock = Enter-UsqueLaneLock -Label 'usque-refresh' -TimeoutSec 60
  if (-not $lock) { Write-Err 'usque lane: another transition is running; not refreshing'; return $false }
  try {
    $st = Read-UsqueState
    if (-not $st -or -not [bool]$st.enabled -or -not (Test-UsqueLaneActive)) {
      Write-Err 'usque lane is not active; start it with usque-pool first'
      return $false
    }
    $exits = @($st.exits | Where-Object { Test-UsqueExitAlive -Exit $_ })
    if ($Count -gt 0) { $exits = @($exits | Select-Object -First $Count) }
    if ($exits.Count -eq 0) { Write-Err 'usque lane: no live exits to refresh'; return $false }
    Write-Info ('usque refresh: re-registering {0} exit(s) in place' -f $exits.Count)
    $fresh = 0
    $failed = 0
    foreach ($e in $exits) {
      $port = [int]$e.port
      if ($port -le 0) { continue }
      if (Invoke-UsqueExitReplace -Port $port -NoLock -MaxAttempts 3) {
        $fresh++
        Write-Ok ('  refreshed port {0}' -f $port)
      } else {
        $failed++
        Write-Warn ('  port {0} kept its old /64' -f $port)
      }
    }
    $st = Read-UsqueState
    if ($st) {
      $nowSec = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      $st | Add-Member -NotePropertyName last_rotate -NotePropertyValue $nowSec -Force
      $st | Add-Member -NotePropertyName last_pressure_rotate -NotePropertyValue $nowSec -Force
      $st | Add-Member -NotePropertyName rotation_deferred -NotePropertyValue 0 -Force
      Write-UsqueState -State $st
    }
    Write-Ok ('usque refresh: {0} fresh, {1} unchanged' -f $fresh, $failed)
    return ($fresh -gt 0)
  } finally { Exit-UsqueLaneLock $lock }
}

function Invoke-WarpCliBounded {
  param([string[]]$CliArgs, [int]$TimeoutSec = 8, [string]$Exe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe", [switch]$RawArgs)
  $exePath = if (Test-Path -LiteralPath $Exe) { $Exe } else {
    $cmd = Get-Command $Exe -ErrorAction SilentlyContinue
    if ($cmd) { $cmd.Source } else { $null }
  }
  if (-not $exePath) { return $null }
  $stem = Join-Path $env:TEMP ('oc-warpcli-' + $PID + '-' + [Guid]::NewGuid().ToString('N'))
  $out = $stem + '.out'
  $err = $stem + '.err'
  try {
    $argList = if ($RawArgs) { @($CliArgs) } else { @('--accept-tos') + @($CliArgs) }
    $p = Start-Process -FilePath $exePath -ArgumentList $argList -WindowStyle Hidden -PassThru `
          -RedirectStandardOutput $out -RedirectStandardError $err
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
      return $null
    }
    $text = ''
    foreach ($f in @($out, $err)) {
      try { $text += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch {}
    }
    return $text
  } catch { return $null }
  finally { try { Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue } catch {} }
}

function Invoke-CurlTraceBounded {
  # Advisory trace probe. With -sS curl prints "curl: (28)" on stderr, and under the script's
  # $ErrorActionPreference='Stop' that arrives as a TERMINATING NativeCommandError: a 5s
  # listener hiccup aborted a whole warp-reset before it touched anything. A probe must never
  # do that. Failure is an empty string and the caller decides what it means.
  param([string[]]$CurlArgs, [string]$Url)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $raw = & curl.exe @CurlArgs $Url 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    return ("$raw")
  } catch {
    return ''
  } finally {
    $ErrorActionPreference = $prev
  }
}

# ---- lane scope ------------------------------------------------------------
# Default: a lane is an opencode-only egress. WARP means its app proxy on
# :40000, wgcf means a userspace wireproxy bound to loopback; in both cases
# only config.json's proxy list changes and only the gateway restarts. The
# system route, the WireGuard tunnel service and the CloudflareWARP service
# are left alone. -SystemImpact (or OC_LANE_SCOPE=system) keeps the original
# behaviour for diagnosis and when a real on-wire test is needed.
$script:AppOnlyLanes = $true
function Test-AppOnlyLane {
  $scope = [string]$env:OC_LANE_SCOPE
  if ($scope -ieq 'system') { return $false }
  if ($scope -ieq 'app') { return $true }
  $scopeFile = Join-Path $wgcfDir 'lane-scope.json'
  if (Test-Path -LiteralPath $scopeFile) {
    try {
      $saved = [string](Get-Content -LiteralPath $scopeFile -Raw | ConvertFrom-Json).scope
      if ($saved -ieq 'system') { return $false }
      if ($saved -ieq 'app') { return $true }
    } catch {}
  }
  return [bool]$script:AppOnlyLanes
}

function Get-AppLanePort {
  for ($i = 0; $i -lt 40; $i++) {
    try {
      $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
      $l.Start(); $port = [int]$l.LocalEndpoint.Port; $l.Stop()
      if ($port -gt 1024) { return $port }
    } catch {}
  }
  return 0
}

function Get-AppLaneStatePath { return (Join-Path $wgcfDir 'app-lane.json') }

function Read-AppLaneState {
  $p = Get-AppLaneStatePath
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
}

function Stop-WgcfAppLane {
  # Restore the gateway's original proxies and kill the loopback wireproxy.
  $st = Read-AppLaneState
  if (-not $st) { Write-Info 'app lane: nothing recorded to stop'; return $true }
  $ok = $true
  if ($st.pid) {
    try {
      $proc = Get-Process -Id ([int]$st.pid) -ErrorAction SilentlyContinue
      if ($proc) { Stop-Process -Id ([int]$st.pid) -Force -ErrorAction SilentlyContinue }
    } catch {}
  }
  if ($st.snapshot) {
    $snap = [pscustomobject]@{
      proxies = @($st.snapshot.proxies)
      proxyfile = [string]$st.snapshot.proxyfile
    }
    if (-not (Apply-GatewayProxies -ProxyLines @($snap.proxies) -ProxyFile ([string]$snap.proxyfile))) { $ok = $false }
  }
  [void](Resume-GatewayWarpPoolAfterLane)
  Remove-Item -LiteralPath (Get-AppLaneStatePath) -Force -ErrorAction SilentlyContinue
  if ($st.conf) { Remove-Item -LiteralPath $st.conf -Force -ErrorAction SilentlyContinue }
  if ($ok) { Write-Ok 'app lane: wgcf proxy stopped and gateway proxies restored' }
  return $ok
}

function Start-WgcfAppLane {
  param([string]$Account, [string]$Model = 'deepseek-v4.1-flash-free')
  $wireproxy = Get-WireproxyExe
  if (-not $wireproxy) {
    Write-Err 'app lane: wireproxy is missing (run wgcf-download); no userspace wgcf proxy without it'
    return $null
  }
  if (-not $Account) { $Account = (Read-WgcfState).active }
  $prof = Join-Path (Join-Path $wgcfDir $Account) 'wgcf-profile.conf'
  if (-not (Test-Path -LiteralPath $prof)) { Write-Err ("app lane: no profile for {0}" -f $Account); return $null }
  # A rotation replaces the current app lane. Kill its wireproxy but keep the
  # ORIGINAL proxy snapshot, so lane-app-stop never restores a previous lane.
  $old = Read-AppLaneState
  $baseSnap = $null
  if ($old) {
    if ($old.snapshot) { $baseSnap = [pscustomobject]@{ proxies = @($old.snapshot.proxies); proxyfile = [string]$old.snapshot.proxyfile } }
    if ($old.pid) { try { Stop-Process -Id ([int]$old.pid) -Force -ErrorAction SilentlyContinue } catch {} }
  }
  $port = Get-AppLanePort
  if ($port -le 0) { Write-Err 'app lane: no loopback port available'; return $null }
  $dir = Join-Path $env:TEMP ('oc-applane-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $proc = $null; $conf = ''
  foreach ($ep in @(Get-WgcfProbePortOrder)) {
    $conf = New-WgcfWireproxyConf -Profile $prof -Port $port -EndpointPort $ep -Dir $dir
    try {
      $proc = Start-Process -FilePath $wireproxy -ArgumentList @('-s', '-c', ('"' + $conf + '"')) -WindowStyle Hidden -PassThru
    } catch { $proc = $null; continue }
    $deadline = (Get-Date).AddSeconds(12)
    while ((Get-Date) -lt $deadline) {
      if ($proc.HasExited) { break }
      try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $port); $c.Close(); break } catch {}
      Start-Sleep -Milliseconds 200
    }
    if (-not $proc.HasExited) {
      $trace = Invoke-CurlTraceBounded -CurlArgs @('-sS', '-x', ('http://127.0.0.1:' + $port), '--connect-timeout', '5', '--max-time', '10') -Url 'https://www.cloudflare.com/cdn-cgi/trace'
      if ("$trace" -match 'warp=on') { break }
    }
    try { if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force } } catch {}
    $proc = $null
  }
  if (-not $proc -or $proc.HasExited) {
    Write-Err ("app lane: account {0} could not be carried by a userspace wireproxy" -f $Account)
    return $null
  }
  $proxy = 'http://127.0.0.1:' + $port
  $snap = Apply-GatewayProxies -ProxyLines @($proxy)
  if (-not $snap) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; return $null }
  # Same rule as the WARP lane: the pool would swallow the probe and every real
  # request, leaving the wireproxy idle. Pause it for the lifetime of the lane.
  $warpMark = Suspend-GatewayWarpPoolForLane
  $probe = Test-ChatRaw $Model
  if ($probe -ne '200') {
    $restore = if ($baseSnap) { $baseSnap } else { $snap }
    [void](Apply-GatewayProxies -ProxyLines @($restore.proxies) -ProxyFile ([string]$restore.proxyfile))
    if ($warpMark -eq 'new') { [void](Resume-GatewayWarpPoolAfterLane) }
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Write-Err ("app lane: account {0} carries traffic but the free lane answered {1}" -f $Account, $probe)
    return $null
  }
  $keepSnap = if ($baseSnap) { $baseSnap } else { $snap }
  $state = [pscustomobject]@{
    account = $Account; port = $port; pid = $proc.Id; conf = $conf
    proxy = $proxy
    snapshot = @{ proxies = @($keepSnap.proxies); proxyfile = [string]$keepSnap.proxyfile }
    started = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  }
  [IO.File]::WriteAllText((Get-AppLaneStatePath), ($state | ConvertTo-Json -Depth 6 -Compress), (New-Object System.Text.UTF8Encoding($false)))
  Write-Ok ("app lane: wgcf {0} on loopback {1}, gateway only, model probe 200" -f $Account, $proxy)
  return $state
}

# The gateway's own WARP pool outranks a configured proxy list: with
# warp.enabled=true every request still leaves on a pool exit, so a loopback
# wgcf/WARP lane is cosmetic. A lane that is about to be proved must pause the
# pool first, and lane-app-stop puts it back. The marker records the operator's
# original setting so a restart of the panel does not lose it.
function Get-AppLaneWarpMarkerPath { return (Join-Path $wgcfDir 'lane-warp.json') }

# The WARP pool is built at process start. Disabling it in config takes effect
# at runtime (healthz stops reporting a warp block), but enabling it again does
# not: the process has to come back for the pool to exist. So both directions
# verify the live state and restart only when it disagrees with config.
function Get-LiveWarpPoolPresent {
  $h = Get-Health
  if (-not $h) { return $false }
  try { return [bool](($h | ConvertFrom-Json).warp) } catch { return $false }
}

function Sync-GatewayWarpPoolRuntime {
  param([bool]$Present)
  if ((Get-LiveWarpPoolPresent) -eq $Present) { return $true }
  Write-Info ("app lane: gateway restart needed to {0} the WARP pool" -f $(if ($Present) { 'restore' } else { 'pause' }))
  return (Restart-GatewayForProxies -Wanted 1)
}

function Suspend-GatewayWarpPoolForLane {
  try {
    $cfg = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not ($cfg.PSObject.Properties.Name -contains 'warp') -or -not $cfg.warp) { return 'n/a' }
    if ($cfg.warp.enabled -ne $true) { return 'n/a' }
    $marker = Get-AppLaneWarpMarkerPath
    $result = 'existing'
    if (-not (Test-Path -LiteralPath $marker)) {
      try {
        if (-not (Test-Path -LiteralPath $wgcfDir)) { New-Item -ItemType Directory -Path $wgcfDir -Force | Out-Null }
        [IO.File]::WriteAllText($marker, '{"enabled":true}', (New-Object System.Text.UTF8Encoding($false)))
        $result = 'new'
      } catch { $result = 'n/a' }
    }
    $cfg.warp.enabled = $false
    Write-GatewayConfig -ConfigPath $config -ConfigObject $cfg
    [void](Invoke-GatewayConfigReload -ConfigPath $config)
    if (-not (Sync-GatewayWarpPoolRuntime -Present $false)) {
      Write-Warn 'app lane: the WARP pool is still live - the loopback lane cannot own egress'
      return 'n/a'
    }
    Write-Info 'app lane: gateway WARP pool paused so the loopback lane owns egress'
    return $result
  } catch {
    Write-Warn ("app lane: could not pause the gateway WARP pool: " + $_.Exception.Message)
    return 'n/a'
  }
}

function Resume-GatewayWarpPoolAfterLane {
  $marker = Get-AppLaneWarpMarkerPath
  if (-not (Test-Path -LiteralPath $marker)) { return $true }
  try {
    $want = $false
    try { $want = [bool](Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json).enabled } catch {}
    $cfg = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($cfg.PSObject.Properties.Name -contains 'warp' -and $cfg.warp) {
      $cfg.warp.enabled = $want
      Write-GatewayConfig -ConfigPath $config -ConfigObject $cfg
      [void](Invoke-GatewayConfigReload -ConfigPath $config)
    }
    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    if ($want) {
      [void](Sync-GatewayWarpPoolRuntime -Present $true)
      Write-Info 'app lane: gateway WARP pool restored'
    }
    return $true
  } catch {
    Write-Warn ("app lane: could not restore the gateway WARP pool: " + $_.Exception.Message)
    return $false
  }
}

function Connect-WarpAppLane {
  param([string]$Model = 'deepseek-v4.1-flash-free')
  $warpCli = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (-not (Test-Path -LiteralPath $warpCli)) { Write-Err 'app lane: warp-cli.exe not found'; return $null }
  $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
  if ("$settings" -notmatch '(?im)^\(.*?Mode:\s*\S*Proxy\b') {
    # The panel's Connect WARP button must be one click: put the client into
    # SOCKS proxy mode here instead of asking the user to run warp-cli by hand.
    Write-Info 'app lane: WARP is not in proxy mode; switching to SOCKS proxy mode'
    [void](Invoke-WarpCliBounded -CliArgs @('mode', 'proxy') -TimeoutSec 10)
    $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
    if ("$settings" -notmatch '(?im)^\(.*?Mode:\s*\S*Proxy\b') {
      Write-Err 'app lane: WARP did not enter proxy mode'
      return $null
    }
  }
  $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
  if ("$st" -notmatch 'Status update:\s*Connected') {
    [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 10)
    Start-Sleep -Seconds 2
    $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
  }
  if ("$st" -notmatch 'Status update:\s*Connected') { Write-Err 'app lane: WARP proxy client is not Connected'; return $null }
  $trace = Invoke-CurlTraceBounded -CurlArgs @('-sS', '-x', 'socks5h://127.0.0.1:40000', '--connect-timeout', '5', '--max-time', '10') -Url 'https://www.cloudflare.com/cdn-cgi/trace'
  if ("$trace" -notmatch 'warp=on') { Write-Err 'app lane: WARP proxy listener did not answer'; return $null }
  $proxy = 'socks5h://127.0.0.1:40000'
  # Keep the ORIGINAL proxy snapshot across lane switches (same rule as the
  # wgcf app lane), so lane-app-stop never restores a previous lane.
  $old = Read-AppLaneState
  $baseSnap = $null
  if ($old -and $old.snapshot) { $baseSnap = [pscustomobject]@{ proxies = @($old.snapshot.proxies); proxyfile = [string]$old.snapshot.proxyfile } }
  $snap = Apply-GatewayProxies -ProxyLines @($proxy)
  if (-not $snap) { return $null }
  # The pool outranks the proxy list, so the probe below would ride a pool exit
  # and prove nothing. Pause it first, and put it back if the lane fails.
  $warpMark = Suspend-GatewayWarpPoolForLane
  $probe = Test-ChatRaw $Model
  if ($probe -ne '200') {
    $restore = if ($baseSnap) { $baseSnap } else { $snap }
    [void](Apply-GatewayProxies -ProxyLines @($restore.proxies) -ProxyFile ([string]$restore.proxyfile))
    if ($warpMark -eq 'new') { [void](Resume-GatewayWarpPoolAfterLane) }
    Write-Err ("app lane: WARP proxy carries traffic but the free lane answered {0}" -f $probe)
    return $null
  }
  $keepSnap = if ($baseSnap) { $baseSnap } else { $snap }
  $state = [pscustomobject]@{
    account = 'warp-proxy'; port = 40000; pid = 0; conf = ''
    proxy = $proxy
    snapshot = @{ proxies = @($keepSnap.proxies); proxyfile = [string]$keepSnap.proxyfile }
    started = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  }
  [IO.File]::WriteAllText((Get-AppLaneStatePath), ($state | ConvertTo-Json -Depth 6 -Compress), (New-Object System.Text.UTF8Encoding($false)))
  Write-Ok ("app lane: WARP proxy {0}, gateway only, model probe 200" -f $proxy)
  return $state
}

# App-only replacement for the system-tunnel rotation. Every candidate is
# checked through a userspace wireproxy (no route change, no warp-cli
# disconnect) and activation is a loopback proxy swap with a gateway hot
# reload, so an in-flight opencode stream is never cut. The existing
# inventory/registration machinery is reused unchanged - direct Wgcf-Register
# only talks HTTPS and writes key files.
function Invoke-AppOnlyWgcfRotation {
  param([string]$Model = 'deepseek-v4.1-flash-free')
  $Model = Normalize-Model $Model
  $curState = Read-AppLaneState
  $current = [string]$curState.account
  # A lane record whose wireproxy is gone is not a live block. Excluding it from
  # the hunt would skip the only account that can still answer.
  if ($current -and $curState.pid -and -not (Get-Process -Id ([int]$curState.pid) -ErrorAction SilentlyContinue)) { $current = '' }
  # A stored "clean 200" can be up to 15 minutes old. Probe the shortlist
  # through wireproxy FIRST - a dead block never reaches the slow 5-port
  # activation path, and no system tunnel is installed for any candidate.
  $names = @{}
  foreach ($c in @(Get-WgcfCleanInventory | Select-Object -First 5)) {
    $n = [string]$c.Name
    if ($n -and $n -ne $current) { $names[$n] = (Join-Path $wgcfDir $n) }
  }
  if ($names.Count -lt 12) {
    foreach ($d in @(Get-ChildItem (Join-Path $wgcfDir 'account_*') -Directory -ErrorAction SilentlyContinue |
        Select-Object -First 12)) {
      if ($d.Name -ne $current -and (Test-Path (Join-Path $d.FullName 'wgcf-profile.conf'))) {
        $names[$d.Name] = $d.FullName
      }
    }
  }
  $pool = @($names.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Dir = $names[$_] } })
  $tried = @{}
  for ($pass = 0; $pass -lt 2; $pass++) {
    if ($pool.Count -gt 0) {
      $wave = @(Invoke-WgcfParallelWave -Accounts $pool -Model $Model)
      foreach ($w in @($wave | Where-Object { $_.Code -eq '200' })) {
        $acct = [string]$w.Name
        if ($tried.ContainsKey($acct)) { continue }
        $tried[$acct] = $true
        $st = Start-WgcfAppLane -Account $acct -Model $Model
        if ($st) {
          Write-WgcfState $acct 'wireguard'
          Write-Ok ("app rotation: {0} proved 200 in the userspace probe and is serving on loopback" -f $acct)
          return $true
        }
      }
    }
    if ($pass -eq 0) {
      # Nothing in the stash works: register toward the target (direct HTTPS, no
      # tunnel) and re-probe the fresh identities once.
      Write-Info 'app rotation: no live block in the stash - growing the pool'
      Auto-ScaleWarpPool -Model $Model -Force
      $pool = @(Get-WgcfCleanInventory | Where-Object { [string]$_.Name -ne $current } |
        Select-Object -First 5 | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Dir = (Join-Path $wgcfDir ([string]$_.Name)) } })
      if ($pool.Count -eq 0) {
        # The stored target counts every clean probe, including the block that
        # just answered 429 on the live lane - so "clean 1/1" can leave nothing
        # to move to. This is the reactive path (a real wall), the one place
        # growth is wanted: ask for one block beyond the current clean set.
        $cleanNow = [int]@(Get-WgcfCleanInventory).Count
        $growTarget = [Math]::Min([int]$script:InventoryMax, [Math]::Max([int]$script:InventoryTarget, $cleanNow + 1))
        Write-Info ("app rotation: clean inventory {0} is all walled - registering toward {1}" -f $cleanNow, $growTarget)
        [void](Repair-WgcfInventory -Model $Model -Target $growTarget -Force)
        $pool = @(Get-WgcfCleanInventory | Where-Object { [string]$_.Name -ne $current } |
          Select-Object -First 5 | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Dir = (Join-Path $wgcfDir ([string]$_.Name)) } })
      }
    }
  }
  Write-Err 'app rotation: no working account found (no system tunnel was installed)'
  return $false
}

# ---- WARP <-> wgcf lane handoff ---------------------------------------------
# The CloudflareWARP service installs a WFP filter that blocks the WireGuard
# UDP peers wgcf needs, even while warp-cli reports Disconnected. Always On
# then reconnects the client and the route supervisor restores 'warp'. These
# two files make the handoff explicit: a marker holds the supervisor off while
# wgcf owns the wire, and the previous WARP config is replayed on reconnect.
function Get-WgcfLaneMarkerPath { return (Join-Path $wgcfDir 'wgcf-lane.json') }
function Get-WarpDesiredPath { return (Join-Path $wgcfDir 'warp-desired.json') }

function Read-WgcfLaneMarker {
  $p = Get-WgcfLaneMarkerPath
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
}

function Set-WgcfLaneMarker {
  param([switch]$Enabled, [hashtable]$WarpConfig, [int64]$ExpiresAt = 0)
  $obj = [ordered]@{
    enabled = [bool]$Enabled
    updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    # A hold without a deadline can pin WARP stopped forever after a crash.
    expiresAt = [int64]$ExpiresAt
    warp = if ($WarpConfig) { $WarpConfig } else { @{} }
  }
  $p = Get-WgcfLaneMarkerPath
  $tmp = "$p.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
  [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Compress -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Read-WarpDesired {
  $p = Get-WarpDesiredPath
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-WarpDesired {
  # Capture the config we are leaving so Connect WARP can replay it later.
  $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
  $mode = 'warp'
  $m = [regex]::Match([string]$settings, '(?im)^\(user set\)\s*Mode:\s*([^\r\n]+)')
  if ($m.Success) { $mode = $m.Groups[1].Value.Trim() }
  $obj = [ordered]@{
    mode = $mode
    savedAt = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  }
  $p = Get-WarpDesiredPath
  $tmp = "$p.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
  [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tmp -Destination $p -Force
  return $obj
}

function Stop-CloudflareWarpService {
  $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
  if (-not $svc -or $svc.Status -eq 'Stopped') { return $true }
  try { Stop-Service -Name 'CloudflareWARP' -Force -ErrorAction Stop } catch {
    Write-Err ("lane handoff: could not stop CloudflareWARP: " + $_.Exception.Message)
    return $false
  }
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $deadline) {
    $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -eq 'Stopped') { return $true }
    Start-Sleep -Milliseconds 400
  }
  Write-Err 'lane handoff: CloudflareWARP did not stop in time'
  return $false
}

function Start-CloudflareWarpService {
  $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
  if ($svc -and $svc.Status -eq 'Running') { return $true }
  try { Start-Service -Name 'CloudflareWARP' -ErrorAction Stop } catch {
    Write-Err ("lane handoff: could not start CloudflareWARP: " + $_.Exception.Message)
    return $false
  }
  $deadline = (Get-Date).AddSeconds(25)
  while ((Get-Date) -lt $deadline) {
    $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') { return $true }
    Start-Sleep -Milliseconds 400
  }
  return $false
}

function Connect-WarpSystemLane {
  # Return the host to WARP and replay the saved config when one exists.
  $marker = Read-WgcfLaneMarker
  $desired = if ($marker -and $marker.warp -and $marker.warp.mode) { $marker.warp.mode } else { $null }
  if (-not $desired) { $desired = (Read-WarpDesired).mode }
  if (-not (Start-CloudflareWarpService)) { return $false }
  # The daemon needs a beat after the service starts: warp-cli answers with an
  # os error until its IPC socket exists. Waiting here avoids a 45s loop of
  # doomed connect calls.
  $ready = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $ready) {
    $st0 = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
    if ("$st0" -match 'Status update:') { break }
    Start-Sleep -Milliseconds 500
  }
  if ($desired) {
    # Map a reported mode to the CLI argument (e.g. "Warp" -> "warp"). Only
    # switch when it differs: `mode` itself drops an existing connection.
    $arg = ([string]$desired).ToLowerInvariant() -replace '\s+.*$', ''
    if ($arg -eq 'warpproxy') { $arg = 'proxy' }
    if ($arg -in @('warp', 'proxy', 'doh', 'dot', 'warp+doh', 'warp+dot', 'tunnel_only')) {
      $current = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
      $cm = [regex]::Match([string]$current, '(?im)^\(user set\)\s*Mode:\s*([^\r\n]+)')
      if (-not $cm.Success -or ([string]$cm.Groups[1].Value).Trim() -ne ([string]$desired).Trim()) {
        [void](Invoke-WarpCliBounded -CliArgs @('mode', $arg) -TimeoutSec 10)
        Write-Info ("lane handoff: replayed WARP mode {0}" -f $arg)
      }
    }
  }
  $deadline = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $deadline) {
    [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 10)
    Start-Sleep -Seconds 3
    $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
    if ("$st" -match 'Status update:\s*Connected') {
      $trace = Invoke-CurlTraceBounded -CurlArgs @('-sS', '--noproxy', '*', '--connect-timeout', '5', '--max-time', '10') -Url 'https://www.cloudflare.com/cdn-cgi/trace'
      # A healthy Connected client is the real proof; the trace can still be
      # riding a residual tunnel for a beat after the handoff.
      if ("$st" -match 'Network:\s*healthy' -or "$trace" -match 'warp=on') {
        Set-WgcfLaneMarker -Enabled:$false
        Write-Ok 'lane handoff: WARP reconnected and egress verified'
        return $true
      }
    }
  }
  # Fail open: release the hold so the route supervisor can restore WARP on
  # its next tick instead of leaving the host with no egress.
  Write-Warn 'lane handoff: WARP reconnect failed - releasing the wgcf hold for the supervisor'
  Set-WgcfLaneMarker -Enabled:$false
  Write-Err 'lane handoff: WARP did not come back with verified egress'
  return $false
}

function Connect-WgcfSystemLane {
  # Stop the WARP service (WFP filter), hold the supervisor off with the marker,
  # then use the normal rotation to prove and activate a wgcf account on the
  # wire. If anything fails, put WARP back exactly as we found it.
  # A system takeover supersedes any app-only lane: stop its loopback proxy
  # and restore the original gateway proxies before touching the wire.
  if (Read-AppLaneState) { [void](Stop-WgcfAppLane) }
  $warpCfg = Save-WarpDesired
  if (-not (Stop-CloudflareWarpService)) { return $false }
  # One hour hold ceiling: a crash must not pin WARP stopped indefinitely.
  Set-WgcfLaneMarker -Enabled:$true -WarpConfig @{ mode = [string]$warpCfg.mode } `
    -ExpiresAt (([DateTimeOffset]::Now.ToUnixTimeSeconds()) + 3600)
  $ok = $false
  try {
    $model = Resolve-Model 'deepseek-v4.1-flash-free'
    $ok = Reset-WarpBlockWgcf -Model $model -MaxCycles 10 -Force
  } finally {
    if (-not $ok) {
      Write-Warn 'lane handoff: wgcf failed - restoring WARP'
      [void](Connect-WarpSystemLane)
    }
  }
  if ($ok) { Write-Ok 'lane handoff: wgcf owns the wire; WARP held stopped by the marker' }
  return $ok
}

# An app-only rotation only makes sense when the app lane actually owns the
# gateway's egress. The panel can be in app-only scope while the host is on a
# system wgcf tunnel (or on no lane at all): rotating the loopback proxy then
# cannot repair the active lane and only produces a misleading failure line.
function Test-AppLaneOwnsEgress {
  $st = Read-AppLaneState
  if (-not $st -or -not $st.proxy) { return $false }
  try {
    $cfg = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
    foreach ($p in @($cfg.proxies)) {
      if ([string]$p -match '127\.0\.0\.1') { return $true }
    }
  } catch {}
  return $false
}

function Test-SystemWgcfOwnsEgress {
  $st = Read-WgcfState
  if (-not $st -or -not $st.active) { return $false }
  try { return (Test-WgcfTunnelActive (Get-WgcfActivationMode)) } catch { return $false }
}

# App-only mode still rides the system WARP client's global filter whenever the
# gateway proxy list is "direct" (no loopback lane, no wgcf tunnel). The client
# then owns the wire, so a system rotation is the only lever that clears a wall;
# reporting 'none' here would make every automatic rotation a silent no-op.
function Test-SystemWarpOwnsEgress {
  $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 5
  if (-not $st -or $st -notmatch 'Status update:\s*Connected') { return $false }
  try {
    $cfg = Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json
    foreach ($p in @($cfg.proxies)) {
      # A loopback proxy is an app lane (checked before this); any other explicit
      # proxy routes traffic around the WARP filter, so neither is this wire.
      if ([string]$p -match '127\.0\.0\.1' -or -not ([string]$p -match '^\s*direct\s*$')) { return $false }
    }
  } catch { return $false }
  return $true
}

# 'app' | 'system' | 'none' - none means nobody owns the wire, so a rotation
# would be pure churn and must not run at all.
function Get-RotationScope {
  if (-not (Test-AppOnlyLane)) { return 'system' }
  if (Test-AppLaneOwnsEgress) { return 'app' }
  if (Test-SystemWgcfOwnsEgress) { return 'system' }
  if (Test-SystemWarpOwnsEgress) { return 'system' }
  return 'none'
}

function Connect-DirectLane {
  # Bring the direct-client egress lane up on demand (panel: Connect WARP / Connect wgcf).
  # The lane is chosen explicitly, never silently: putting a wgcf account on the wire
  # disconnects warp-cli, and openhop's App-Only lane needs the client Connected to have
  # a proxy at :40000 at all. Both paths verify real egress instead of trusting
  # "Connected"/"Running", because a connected client with a dead proxy carries nothing.
  param([ValidateSet('warp', 'wgcf')][string]$Lane = 'warp', [switch]$SystemImpact)
  if ((Test-AppOnlyLane) -and -not $SystemImpact) {
    # App-only lanes change config.json's proxy list and restart the gateway;
    # the system route, WireGuard tunnel service and CloudflareWARP service are
    # never touched. Both paths prove the lane with a real model probe before
    # claiming success, and restore the old proxies if it does not answer.
    $connectModel = Resolve-Model 'deepseek-v4.1-flash-free'
    if ($Lane -eq 'warp') { return [bool](Connect-WarpAppLane -Model $connectModel) }
    # Same find-until-valid hunt as an automatic rotation: live userspace probe
    # of the stash first, register only when nothing answers.
    return [bool](Invoke-AppOnlyWgcfRotation -Model $connectModel)
  }
  $warpCli = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  $mode = Get-WgcfActivationMode
  $state = Read-WgcfState

  if ($Lane -eq 'wgcf') {
    if ($mode -ne 'wireguard' -and $mode -ne 'wg-quick') {
      Write-Err ("lane-connect: wgcf needs WireGuard activation (current mode: {0})" -f $mode)
      return $false
    }
    # Fast path: whatever rotation last proved clean goes back on the wire and
    # is verified with a real egress trace. No record, or a record that cannot
    # carry traffic, falls through to the hunt below.
    $connectModel = Resolve-Model 'deepseek-v4.1-flash-free'
    if ($state.active) {
      Write-Info ("lane-connect: putting wgcf account {0} on the wire (warp-cli is disconnected first)" -f $state.active)
      if (Wgcf-Resume) {
        # A Cloudflare trace only proves the tunnel carries traffic. A WARP
        # identity can carry traffic and still be out of free messages today,
        # so the lane is not "working" until the free model actually answers.
        $probe = Test-ChatRaw $connectModel
        if ($probe -eq '200') { return $true }
        Write-Warn ("lane-connect: wgcf account {0} carries traffic but the free lane answered {1} - hunting for a working account" -f $state.active, $probe)
      } else {
        Write-Warn 'lane-connect: wgcf resume failed - hunting for a working account'
      }
    } else {
      Write-Info 'lane-connect: no wgcf account recorded yet - hunting for a working one'
    }
    # Find-until-valid: the rotation tests the stash on the wire (known-clean
    # inventory pre-pass, userspace pre-scan, then serial activation), reaps
    # proven-dead accounts as it goes, and when the stash runs out it GROWS -
    # Auto-ScaleWarpPool registers toward the 1:1 target and the next pass
    # tests the fresh identity. Bounded by MaxCycles and the registration
    # backoff, so "until it works" never means unbounded churn. -Force because
    # a resume that just failed proved the recorded block is spent.
    if (Reset-WarpBlockWgcf -Model $connectModel -MaxCycles 10 -Force) {
      return $true
    }
    Write-Warn 'lane-connect: the wgcf hunt landed nothing valid; falling back to the system WARP client'
  }

  if (-not (Test-Path -LiteralPath $warpCli)) {
    Write-Err 'lane-connect: warp-cli.exe not found, so the WARP lane cannot be brought up'
    return $false
  }
  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'lane-connect')) {
    Write-Err 'lane-connect: another tunnel transition is in progress; try again'
    return $false
  }
  try {
    # Switching lanes means the wgcf tunnel must let go of the route first; a
    # wireguard tunnel and a connected warp-cli cannot both carry traffic.
    if (Test-WgcfTunnelActive $mode) {
      Write-Info 'lane-connect: removing the wgcf tunnel so the WARP client can take the route'
      if ($mode -eq 'wg-quick') {
        if (Get-Command wg-quick.exe -ErrorAction SilentlyContinue) {
          & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
        }
      } else {
        Stop-WgcfWireGuardTunnel
      }
      Write-WgcfState '' $mode
    }
    $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
    $traceArgs = @('-sS', '--noproxy', '*', '--connect-timeout', '5', '--max-time', '10')
    if ("$settings" -match '(?im)^\(.*?Mode:\s*\S*Proxy\b') {
      $traceArgs = @('-sS', '-x', 'socks5h://127.0.0.1:40000', '--connect-timeout', '5', '--max-time', '10')
    }
    $deadline = (Get-Date).AddSeconds(45)
    $connected = $false
    $attempt = 0
    while ((Get-Date) -lt $deadline) {
      $attempt++
      [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 10)
      Start-Sleep -Seconds 2
      $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
      if ("$st" -notmatch 'Status update:\s*Connected') { continue }
      $connected = $true
      $trace = Invoke-CurlTraceBounded -CurlArgs $traceArgs -Url 'https://www.cloudflare.com/cdn-cgi/trace'
      if ("$trace" -match 'warp=on') {
        Write-Ok 'lane-connect: system WARP client is up and egress reports warp=on'
        return $true
      }
      # Connected but carrying nothing is the failure this lane actually has: the
      # local SOCKS5 listener goes dead while the client still says Connected.
      # Rebind it once instead of spinning on connect.
      if ($attempt -eq 2) {
        Write-Warn 'lane-connect: WARP is Connected but its proxy is not answering; rebinding it'
        [void](Invoke-WarpCliBounded -CliArgs @('disconnect') -TimeoutSec 10)
        Start-Sleep -Seconds 1
      }
    }
    if ($connected) {
      Write-Err 'lane-connect: WARP reports Connected but egress never reported warp=on'
    } else {
      Write-Err 'lane-connect: WARP did not come back Connected'
    }
    return $false
  } finally { Exit-WgcfTunnelLock }
}

function Reset-WarpRegistrationIdentity {
  # A registration reset (delete + new) mints a brand-new WARP device identity.
  # When the gateway rides the system WARP client (warp.enabled=false), the
  # upstream free-usage wall keys on that identity, so a reset clears the wall
  # without waiting out the Retry-After. Bounded waits, the wgcf tunnel lock so
  # the route supervisor and the wgcf machinery never fight us mid-cycle, and
  # a two-tier cap: failed resets (reset did not clear the wall) 4/hour,
  # all resets 12/hour — registration churn is what Cloudflare flags.
  param([string]$Model = '')
  $warpCli = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (-not (Test-Path -LiteralPath $warpCli)) { Write-Err 'warp-cli.exe not found'; return $null }

  # Pre-flight: the daemon is the only thing that talks to Cloudflare's
  # registration API. If warp-cli cannot reach it, no churn is possible -
  # refuse instantly and record nothing, so doomed attempts never consume
  # the failure cap (a daemon-down streak once saturated it and blocked the
  # productive reset for the rest of the hour). The tunnel lock is taken
  # after this check; a dead daemon cannot hold it.
  $preFlight = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
  if ("$preFlight" -notmatch 'Status update:') {
    Write-Warn 'warp-reset: WARP daemon unreachable; nothing to reset (no attempt recorded)'
    return $null
  }

  $statePath = Join-Path $root 'warp-reset-state.json'
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $hist = @()
  try {
    if (Test-Path -LiteralPath $statePath) { $hist = @((Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json)) }
  } catch { $hist = @() }
  # Entries are {ts, ok}; legacy bare timestamps predate outcome tracking and
  # count as ok so history never trips the failure cap by accident.
  $hist = @($hist | ForEach-Object {
    if ($_ -is [pscustomobject]) { $_ } else { [pscustomobject]@{ ts = [int64]$_; ok = $true } }
  } | Where-Object { $_.ts -gt ($now - 3600) })
  $failures = @($hist | Where-Object { -not $_.ok })
  if ($failures.Count -ge 4) {
    Write-Warn 'warp-reset: 4 failed resets in the last hour; refusing further registration churn'
    return $null
  }
  if ($hist.Count -ge 12) {
    Write-Warn ('warp-reset: hourly ceiling reached ({0} resets/h); refusing further churn' -f $hist.Count)
    return $null
  }

  if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'warp-reset')) {
    Write-Err 'wgcf tunnel is busy; not resetting the WARP registration'
    return $null
  }
  try {
    # Proxy posture (v1.13.16): with the client parked in SOCKS5 proxy mode a
    # direct trace leaves from the HOME ip with warp=off - by design. Verify
    # through the local listener instead so the outcome is judged on the
    # tunnel itself, not on the system route the tunnel no longer owns.
    $traceArgs = @('-sS', '--noproxy', '*', '--connect-timeout', '5', '--max-time', '10')
    $settings = Invoke-WarpCliBounded -CliArgs @('settings') -TimeoutSec 8
    # "Mode: Proxy" (older clients) or "Mode: WarpProxy on port 40000" (current)
    $proxyPosture = [bool]("$settings" -match '(?im)^\(.*?Mode:\s*\S*Proxy\b')
    if ($proxyPosture) {
      $traceArgs = @('-sS', '-x', 'socks5h://127.0.0.1:40000', '--connect-timeout', '5', '--max-time', '10')
    }
    $pre = Invoke-CurlTraceBounded -CurlArgs $traceArgs -Url 'https://www.cloudflare.com/cdn-cgi/trace'
    $preIp = if ("$pre" -match 'ip=([^\r\n]+)') { $Matches[1] } else { '' }

    # Proxy posture only: an empty pre-trace there means the local WARP SOCKS5 listener is not
    # answering - it is unbound for a beat around every hop, and it also dies for minutes on its
    # own. Rebind the client once. If it still refuses, stop: a blind reset would mint an identity
    # it cannot verify and then charge the failure cap for a listener problem.
    if ($proxyPosture -and -not $preIp) {
      Write-Warn 'warp-reset: WARP proxy listener is not answering; rebinding it first'
      [void](Invoke-WarpCliBounded -CliArgs @('disconnect') -TimeoutSec 10)
      Start-Sleep -Seconds 1
      $rebound = $false
      $rebindDeadline = (Get-Date).AddSeconds(20)
      while ((Get-Date) -lt $rebindDeadline) {
        [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 8)
        Start-Sleep -Seconds 2
        $pre = Invoke-CurlTraceBounded -CurlArgs $traceArgs -Url 'https://www.cloudflare.com/cdn-cgi/trace'
        if ("$pre" -match 'ip=([^\r\n]+)') { $preIp = $Matches[1]; $rebound = $true; break }
      }
      if (-not $rebound) {
        Write-Err 'warp-reset: WARP proxy listener stayed dead; not resetting the registration (no attempt recorded)'
        return $null
      }
      Write-Info ('warp-reset: proxy listener rebound (egress {0})' -f $preIp)
    }

    Write-Info 'warp-reset: deleting the WARP registration...'
    [void](Invoke-WarpCliBounded -CliArgs @('registration', 'delete') -TimeoutSec 15)
    Start-Sleep -Seconds 1
    Write-Info 'warp-reset: registering a new WARP identity...'
    [void](Invoke-WarpCliBounded -CliArgs @('registration', 'new') -TimeoutSec 30)
    Start-Sleep -Seconds 1

    $connected = $false
    $deadline = (Get-Date).AddSeconds(40)
    while ((Get-Date) -lt $deadline) {
      [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 8)
      Start-Sleep -Seconds 2
      $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
      if ($st -match 'Status update:\s*Connected') { $connected = $true; break }
    }
    if (-not $connected) {
      Write-Err 'warp-reset: WARP did not come back Connected; the route supervisor will retry'
      # The registration delete+new already happened, so this attempt must
      # still count as a failure — otherwise a warp-cli that cannot
      # reconnect churns registrations with no cap accounting.
      try {
        $hist = @()
        if (Test-Path -LiteralPath $statePath) {
          $raw = Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop
          if ($raw) {
            # PS 5.1 ConvertFrom-Json can hand back a single nested array
            # through the pipeline; unroll it before normalizing.
            $parsed = $raw | ConvertFrom-Json
            $hist = @($parsed)
            if ($hist.Count -eq 1 -and $hist[0] -is [System.Array]) { $hist = @($hist[0]) }
          }
        }
        $hist = @($hist | ForEach-Object {
          if ($_ -is [pscustomobject] -and $_.psobject.Properties.Name -contains 'ok') { $_ }
          elseif ($_ -is [ValueType]) { [pscustomobject]@{ ts = [int64]$_; ok = $true } }
        })
        $hist += [pscustomobject]@{ ts = $now; ok = $false }
        if ($hist.Count -gt 16) { $hist = @($hist | Select-Object -Last 16) }
        [IO.File]::WriteAllText($statePath, ($hist | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
      } catch { Write-Err ('warp-reset: could not record the failed reset: ' + $_.Exception.Message) }
      return $null
    }

    $post = Invoke-CurlTraceBounded -CurlArgs $traceArgs -Url 'https://www.cloudflare.com/cdn-cgi/trace'
    $postIp = if ("$post" -match 'ip=([^\r\n]+)') { $Matches[1] } else { '' }
    $warpOn = ("$post" -match 'warp=on')

    Write-Ok ('warp-reset: new WARP identity live (egress {0} -> {1}, warp=on: {2})' -f $preIp, $postIp, $warpOn)

    $probe = ''
    if ($Model) {
      Write-Info ('warp-reset: probing {0}...' -f $Model)
      $probe = Test-ChatRaw $Model
      Write-Info ('warp-reset: probe {0} -> {1}' -f $Model, $probe)
    }
    # Outcome tracking: only FAILED resets (still walled after the new
    # identity, probe error, or no tunnel egress) count toward the 4/hour
    # failure cap; productive resets answer demand and are limited by the
    # absolute 12/hour ceiling alone.
    $ok = if ($Model) { $probe -eq '200' } else { [bool]$warpOn }
    $hist += [pscustomobject]@{ ts = $now; ok = $ok }
    try {
      [IO.File]::WriteAllText($statePath, (@($hist | Select-Object -Last 16) | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    } catch {}

    return [pscustomobject]@{ Reset = $true; PreIp = $preIp; PostIp = $postIp; WarpOn = $warpOn; Probe = $probe }
  } finally { Exit-WgcfTunnelLock }
}

function Stop-UsquePool {
  $state = Read-UsqueState
  if (-not $state) { Write-Info 'usque lane is not configured'; return $true }
  $wasEnabled = [bool]$state.enabled
  $exits = @($state.exits)
  $warpWasRunning = [bool]$state.warp_was_running
  $gatewayWasRunning = [bool]$state.gateway_was_running

  # Mark inactive first so the route supervisor is free to restore WARP while
  # the proxy list is being put back. auto=false is the off switch: without it
  # the supervisor would rebuild the lane on its next tick.
  $state.enabled = $false
  $state.auto = $false
  Write-UsqueState -State $state
  Stop-UsqueProcesses -Exits $exits

  # Verify the children actually died before restoring WARP or the gateway: a
  # survivor keeps the old port bound, and the next start would adopt that stale
  # generation instead of spawning a fresh identity.
  if (@($exits).Count -gt 0) {
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
      $still = @($exits | Where-Object { Get-Process -Id ([int]$_.pid) -ErrorAction SilentlyContinue })
      if ($still.Count -eq 0) { break }
      Start-Sleep -Milliseconds 250
    }
    $survivors = @($exits | Where-Object { Get-Process -Id ([int]$_.pid) -ErrorAction SilentlyContinue } | ForEach-Object { [int]$_.port })
    if ($survivors.Count -gt 0) { Write-Warn ('usque stop: process(es) still alive on port(s) {0}' -f ($survivors -join ', ')) }
  }

  $restored = $false
  if ($state.prev -and $null -ne $state.prev.proxies) {
    try {
      $applied = Apply-GatewayProxies -ProxyLines @($state.prev.proxies) -ProxyFile ([string]$state.prev.proxyfile)
      if ($applied) { $restored = $true }
      else { Write-Warn 'usque stop: gateway did not adopt the restored proxy list' }
    } catch { Write-Warn ('could not restore gateway proxies: ' + $_.Exception.Message) }
  }

  # The lane may have paused the gateway's userspace WARP pool. Restore it only
  # after the proxy list is back; this can itself restart the gateway.
  try { [void](Resume-GatewayWarpPoolAfterLane) } catch {}

  if (-not $restored -and ($gatewayWasRunning -or (Get-GatewayPid))) {
    $wanted = 0
    if ($state.prev -and $null -ne $state.prev.proxies) { $wanted = @($state.prev.proxies).Count }
    if (-not (Restart-GatewayForProxies -Wanted $wanted)) {
      Write-Warn 'usque stop: gateway did not come back on the restored proxy list'
    }
  }

  if ($warpWasRunning) {
    Write-Info 'restarting CloudflareWARP service...'
    try {
      Start-Service -Name $script:UsqueWarpService -ErrorAction Stop
      $warpCli = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
      if (Test-Path -LiteralPath $warpCli) {
        # The daemon answers only once the service is fully up. Retry a bounded
        # time, then let the supervisor fix it.
        $connected = $false
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline) {
          $st = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 8
          if ($st -match 'Status update:\s*Connected') { $connected = $true; break }
          [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 8)
          Start-Sleep -Seconds 2
        }
        if (-not $connected) { Write-Warn 'CloudflareWARP did not reconnect; the route supervisor will retry' }
      }
    } catch { Write-Warn ('could not restart CloudflareWARP: ' + $_.Exception.Message) }
  } else {
    Write-Info 'leaving CloudflareWARP stopped (it was not running before the lane started)'
  }

  if ($restored) { Write-Ok 'usque lane stopped; gateway proxies restored' }
  else { Write-Warn 'usque lane stopped; gateway proxies were not restored (no snapshot)' }
  return $true
}

# Auto mode: once the lane has been started, auto stays true so the route
# supervisor can rebuild it after a reboot, a crash, or a network change.
# usque-stop clears the flag, so stopping is permanent until the operator
# starts the lane again. The cooldown keeps a broken network from turning the
# supervisor into a restart loop.
function Invoke-UsqueAuto {
  $st = Read-UsqueState
  if (-not $st) { return $true }                 # never configured
  if (-not [bool]$st.auto) { return $true }      # operator stopped it
  # Auto must obey the same containment rule as the manual command: rebuilding
  # the lane stops CloudflareWARP system-wide, which is not app-only.
  if (Test-AppOnlyLane) {
    Write-Info 'usque auto: app-only scope; system-wide lane rebuild skipped (use usque-pool -SystemImpact)'
    return $true
  }
  if (Test-UsqueLaneActive) { return $true }     # already carrying egress
  if (Test-WgcfTunnelLockHeld) {
    Write-Info 'usque auto: a rotation owns the wire; deferring'
    return $true
  }

  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $last = 0
  try {
    if (Test-Path -LiteralPath $script:UsqueAutoStatePath) {
      $last = [int64]((Get-Content -LiteralPath $script:UsqueAutoStatePath -Raw | ConvertFrom-Json).last_attempt)
    }
  } catch {}
  if ($last -gt 0 -and ($now - $last) -lt $script:UsqueAutoCooldownSec) {
    Write-Info ("usque auto: last attempt {0}s ago; waiting" -f ($now - $last))
    return $true
  }

  if (-not (Test-Elevated)) {
    $svc = Get-Service -Name $script:UsqueWarpService -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') {
      Write-Warn 'usque auto: stopping CloudflareWARP needs elevation; leaving the lane down'
      return $true
    }
  }

  # Book the attempt before the work so a crash cannot cause an immediate retry.
  try { Write-TextPreserve $script:UsqueAutoStatePath ((@{ last_attempt = $now } | ConvertTo-Json) + "`n") } catch {}

  $count = [int]$st.count
  if ($count -lt 1) { $count = $script:UsqueDefaultExits }
  # Rebuild on the transport the operator last chose, not the build default.
  $mode = if ($st.PSObject.Properties['preferred_mode']) { [string]$st.preferred_mode } elseif ($st.mode) { [string]$st.mode } else { '' }
  Write-Info ('usque auto: rebuilding the usque lane ({0} exit(s))' -f $count)
  return (Invoke-UsquePoolStart -Count $count -Mode $mode)
}

# Locked entry points. A transition that cannot take the lock fails closed for
# start (the other run owns the lane) and proceeds for stop (operator intent).
function Invoke-UsquePoolStart {
  param([int]$Count = $script:UsqueDefaultExits, [switch]$Fresh, [string]$Mode = '')
  $lock = Enter-UsqueLaneLock -Label 'usque-pool'
  if (-not $lock) { Write-Err 'usque lane: another start/stop is still running; not starting'; return $false }
  try {
    $st = Read-UsqueState
    if (-not $Fresh -and -not $Mode -and $st -and [bool]$st.enabled -and (Test-UsqueLaneActive) -and [int]$st.count -eq $Count) {
      Write-Ok ('usque lane already active: {0} exit(s)' -f [int]$st.count)
      return $true
    }
    return (Start-UsquePool -Count $Count -Fresh:$Fresh -Mode $Mode)
  } finally { Exit-UsqueLaneLock $lock }
}

function Invoke-UsquePoolStop {
  # Stopping is operator intent: take a short lock so a running transition can
  # finish its state write, then proceed regardless so the lane can always be
  # stopped by hand.
  $lock = Enter-UsqueLaneLock -Label 'usque-stop' -TimeoutSec 30
  if (-not $lock) { Write-Warn 'usque lane: a transition is still running; stopping anyway' }
  try { return (Stop-UsquePool) } finally { Exit-UsqueLaneLock $lock }
}

# Move every exit to one transport without rebuilding the lane. Ports, configs,
# and gateway proxies stay put; only the process on each port is replaced. The
# requested transport is tried first, then the exit's recorded one, so a network
# that blocks QUIC cannot leave a port dark.
function Invoke-UsqueModeSwitch {
  param([string]$Mode, [switch]$AllowFallback)
  $m = ([string]$Mode).ToLowerInvariant()
  if ($m -ne 'l4' -and $m -ne 'http2') { Write-Err 'usage: usque-mode <l4|http2>'; return $false }
  $lock = Enter-UsqueLaneLock -Label 'usque-mode'
  if (-not $lock) { Write-Err 'usque lane: another transition is running; not switching mode'; return $false }
  try {
    $st = Read-UsqueState
    if (-not $st -or -not [bool]$st.enabled) { Write-Err 'usque lane is not active; nothing to switch'; return $false }
    $exePath = Get-UsqueExe
    if (-not $exePath) { return $false }
    $logDir = Join-Path $script:UsqueAccountsDir 'logs'
    $switched = 0
    foreach ($e in @($st.exits)) {
      $port = [int]$e.port
      if ($port -le 0) { continue }
      $listener = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($listener) {
        $holder = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
        if (-not $holder -or $holder.ProcessName -ne 'usque') {
          Write-Warn ("  exit {0}: port {1} is held by something else; skipping" -f $e.index, $port)
          continue
        }
        Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue
      }
      for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 250
      }
      $r = Start-UsqueExitVerified -Exe $exePath -ConfigPath ([string]$e.config) -Port $port -LogDir $logDir -Mode $m -AllowFallback:$AllowFallback
      if (-not $r -and $e.mode -and [string]$e.mode -ne $m) {
        Write-Warn ("  exit {0}: {1} failed; restoring {2}" -f $e.index, $m, $e.mode)
        $r = Start-UsqueExitVerified -Exe $exePath -ConfigPath ([string]$e.config) -Port $port -LogDir $logDir -Mode ([string]$e.mode) -AllowFallback
      }
      if (-not $r) { Write-Warn ("  exit {0}: port {1} is dark" -f $e.index, $port); continue }
      $e.pid = $r.Pid; $e.ip = $r.Ip; $e.healthy = $true
      $e | Add-Member -NotePropertyName mode -NotePropertyValue $r.Mode -Force
      if ([string]$r.Mode -ne [string]$m) { Add-UsqueFallbackCount -State $st | Out-Null }
      Write-UsqueState -State $st
      $switched++
      Write-Ok ("  exit {0}: port {1} -> {2} {3}" -f $e.index, $port, $r.Mode, $r.Ip)
    }
    $st | Add-Member -NotePropertyName mode -NotePropertyValue $m -Force
    $st | Add-Member -NotePropertyName preferred_mode -NotePropertyValue $m -Force
    $script:UsqueExitMode = $m
    Write-UsqueState -State $st
    if ($switched -eq 0) { Write-Err 'no exit moved to a new transport'; return $false }
    Write-Ok ("  {0}/{1} exits now on {2}" -f $switched, @($st.exits).Count, $m)
    return $true
  } catch {
    Write-Warn ('usque mode switch failed: ' + $_.Exception.Message)
    return $false
  } finally { Exit-UsqueLaneLock $lock }
}

# An exit's egress /64 is the unit of free-tier quota. Keep an append-only
# record of every real change so drift is auditable after the fact instead of
# only visible in the latest state snapshot.
function Add-UsqueBlockChange {
  param([int]$Port, [string]$OldIp, [string]$NewIp, [string]$Source = '', [string]$Reason = '')
  try {
    $oldSubnet = Get-UsqueSubnet64 $OldIp
    $newSubnet = Get-UsqueSubnet64 $NewIp
    if (-not $newSubnet -or $oldSubnet -eq $newSubnet) { return $false }
    $entry = [ordered]@{
      time       = [DateTimeOffset]::Now.ToUnixTimeSeconds()
      port       = $Port
      old_subnet = $oldSubnet
      new_subnet = $newSubnet
      source     = $Source
      reason     = $Reason
    } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText($script:UsqueBlockLog, $entry + "`n", (New-Object Text.UTF8Encoding($false)))
    return $true
  } catch { return $false }
}

function Get-UsqueBlockRows {
  param($State)
  $rows = @()
  foreach ($e in @($State.exits)) {
    if (-not $e -or -not $e.ip) { continue }
    $subnet = Get-UsqueSubnet64 ([string]$e.ip)
    if (-not $subnet) { $subnet = [string]$e.ip }
    $replacedAt = [int64]0
    if ($null -ne $e.replaced_at) { $replacedAt = [int64]$e.replaced_at }
    $source = ''
    if ($e.PSObject.Properties['source']) { $source = [string]$e.source }
    $rows += [pscustomobject]@{
      Port = [int]$e.port; Ip = [string]$e.ip; Subnet = [string]$subnet
      Pid = [int]$e.pid; Source = $source; ReplacedAt = $replacedAt
    }
  }
  return $rows
}

function Show-UsqueBlocks {
  param([switch]$Watch)
  do {
    if ($Watch) { Clear-Host }
    $state = Read-UsqueState
    if (-not $state) { Write-Info 'usque blocks: not configured (run: oc2api.ps1 usque-pool 8)'; return }
    $rows = @(Get-UsqueBlockRows -State $state)
    $subnets = @($rows | ForEach-Object { $_.Subnet } | Sort-Object -Unique)
    Write-Host ("  egress blocks: {0} distinct /64 across {1} exit(s)" -f @($subnets).Count, @($rows).Count)
    foreach ($row in $rows) {
      $when = '-'
      if ($row.ReplacedAt -gt 0) { $when = [DateTimeOffset]::FromUnixTimeSeconds($row.ReplacedAt).LocalDateTime.ToString('MM-dd HH:mm:ss') }
      $src = if ($row.Source) { $row.Source } else { '-' }
      Write-Host ("    port {0}  {1,-30} pid {2,-6} {3,-9} changed {4}" -f $row.Port, $row.Subnet, $row.Pid, $src, $when)
    }
    if ($script:UsqueBlockLog -and (Test-Path -LiteralPath $script:UsqueBlockLog)) {
      $last = @(Get-Content -LiteralPath $script:UsqueBlockLog -Tail 1 -ErrorAction SilentlyContinue)
      if ($last.Count -gt 0) { Write-Host ("  ledger     : {0}" -f $last[0]) }
    }
    if ($Watch) { Start-Sleep -Seconds 5 }
  } while ($Watch)
}

function Show-UsqueStatus {
  $state = Read-UsqueState
  if (-not $state) { Write-Info 'usque lane: not configured (run: oc2api.ps1 usque-pool 6)'; return }
  $svc = Get-Service -Name $script:UsqueWarpService -ErrorAction SilentlyContinue
  $laneMode = if ($state.mode) { [string]$state.mode } else { 'http2' }
  Write-Host ("  usque lane : {0} ({1})" -f $(if ([bool]$state.enabled) { 'ACTIVE' } else { 'stopped' }), $laneMode)
  if ($state.PSObject.Properties['preferred_mode'] -and [string]$state.preferred_mode -and [string]$state.preferred_mode -ne [string]$laneMode) {
    Write-Host ("  preferred  : {0}" -f [string]$state.preferred_mode)
  }
  if ($state.PSObject.Properties['target_count'] -and [int]$state.target_count -gt 0) {
    Write-Host ("  target     : {0} distinct /64" -f [int]$state.target_count)
  }
  $sum = Get-UsqueTransportSummary -State $state
  if ($sum) {
    $live = if ($sum.LiveFallbacks -gt 0) { "$($sum.LiveFallbacks) live" } else { 'none live' }
    Write-Host ("  transport  : {0} exits (l4 {1}, http2 {2}); fallbacks {3}, {4} total" -f $sum.Total, $sum.L4, $sum.Http2, $live, $sum.FallbackCount)
  }
  $blockRows = @(Get-UsqueBlockRows -State $state)
  if ($blockRows.Count -gt 0) {
    $distinctBlocks = @($blockRows | ForEach-Object { $_.Subnet } | Sort-Object -Unique).Count
    $newestBlock = ($blockRows | Sort-Object ReplacedAt -Descending | Select-Object -First 1).ReplacedAt
    # A refresh/revive can append to the ledger without a replace timestamp on
    # older state; the ledger is the authority for "last change".
    if ($script:UsqueBlockLog -and (Test-Path -LiteralPath $script:UsqueBlockLog)) {
      try {
        $tail = Get-Content -LiteralPath $script:UsqueBlockLog -Tail 1 -ErrorAction Stop
        if ($tail) { $ledgerAt = [int64](($tail | ConvertFrom-Json).time); if ($ledgerAt -gt $newestBlock) { $newestBlock = $ledgerAt } }
      } catch {}
    }
    $blockWhen = if ($newestBlock -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds($newestBlock).LocalDateTime.ToString('HH:mm:ss') } else { '-' }
    Write-Host ("  blocks     : {0} distinct /64; last change {1}" -f $distinctBlocks, $blockWhen)
  }
  $standby = Get-UsqueStandbyCount
  Write-Host ("  standby    : {0}/{1} pre-registered" -f $standby, [int]$script:UsqueStandbyTarget)
  if ($state.PSObject.Properties['last_pressure_rotate'] -and [long]$state.last_pressure_rotate -gt 0) {
    $when = [DateTimeOffset]::FromUnixTimeSeconds([long]$state.last_pressure_rotate).LocalDateTime.ToString('HH:mm:ss')
    Write-Host ("  pressure   : last rotation at {0}" -f $when)
  }
  Write-Host ("  WARP service: {0}" -f $(if ($svc) { $svc.Status } else { 'Missing' }))
  foreach ($e in @($state.exits)) {
    if (-not $e) { continue }
    $procId = 0
    $alive = $false
    if ([int]::TryParse([string]$e.pid, [ref]$procId) -and $procId -gt 0) {
      $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
      $alive = [bool]($p -and $p.ProcessName -eq 'usque')
    }
    $modeTag = if ($e.mode) { '[' + [string]$e.mode + ']' } else { '' }
    Write-Host ("    exit {0}: port {1} pid {2} {3} {4} {5}" -f $e.index, $e.port, $e.pid, $(if ($alive) { 'up' } else { 'DOWN' }), $modeTag, $(if ($e.ip) { '-> ' + $e.ip } else { '' }))
  }
  $h = Get-Health
  if ($h) {
    try {
      $j = $h | ConvertFrom-Json
      if ($j.proxies) { Write-Host ("  gateway    : proxies {0}/{1} healthy" -f $j.proxies.healthy, $j.proxies.total) }
    } catch {}
  }
}

# --- Our Free Model sidecar -------------------------------------------------
# The local model service behind the "our-free-model" provider. OmniRoute owns
# the normal lifecycle; this lets the panel start or stop that same unit (same
# mutex, same stale-lock repair, same readiness wait) without launching
# OmniRoute itself.
$script:OfmPort = 18900
$script:OfmDataDir = if ($env:OFM_HOME) { $env:OFM_HOME } else { Join-Path $env:USERPROFILE '.our-free-model' }
$script:OfmLauncher = if ($env:OFM_LAUNCHER) { $env:OFM_LAUNCHER } else {
  'C:\1Development\1Dev\1MODDED\Roblox-Workflow\01-Applications\Omnichat\OmniRoute-Chat\Start-Our-Free-Model.ps1'
}

function Test-OfmReady {
  param([int]$Port = $script:OfmPort)
  try {
    $h = Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/health" -f $Port) -TimeoutSec 3 -ErrorAction Stop
    return ([bool]$h.ok -and [string]$h.service -eq 'our-free-model-standalone')
  } catch { return $false }
}

function Get-OfmPid {
  $pidFile = Join-Path $script:OfmDataDir 'service.pid'
  if (Test-Path -LiteralPath $pidFile) {
    try {
      $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim()
      $n = 0
      if ([int]::TryParse($raw, [ref]$n) -and $n -gt 0) { return $n }
    } catch {}
  }
  try {
    $conn = Get-NetTCPConnection -LocalPort $script:OfmPort -State Listen -ErrorAction Stop | Select-Object -First 1
    if ($conn) { return [int]$conn.OwningProcess }
  } catch {}
  return 0
}

function Test-OfmProcess {
  param([int]$TargetPid)
  if ($TargetPid -le 0) { return $false }
  try {
    $p = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $TargetPid) -ErrorAction Stop
    return ($null -ne $p -and [string]$p.CommandLine -match 'cli\.mjs')
  } catch { return $false }
}

function Start-OfmService {
  if (Test-OfmReady) {
    Write-Ok ("Our Free Model is already running: http://127.0.0.1:{0}" -f $script:OfmPort)
    return 0
  }
  if (-not (Test-Path -LiteralPath $script:OfmLauncher)) {
    Write-Err ("Our Free Model launcher not found: {0}" -f $script:OfmLauncher)
    return 1
  }
  if (-not (Test-Path -LiteralPath $script:OfmDataDir)) { New-Item -ItemType Directory -Force -Path $script:OfmDataDir | Out-Null }
  $out = Join-Path $script:OfmDataDir 'launcher.out.log'
  $err = Join-Path $script:OfmDataDir 'launcher.err.log'
  Write-Info ("starting Our Free Model on port {0}" -f $script:OfmPort)
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $script:OfmLauncher),
    '-Port', [string]$script:OfmPort, '-DataDir', ('"{0}"' -f $script:OfmDataDir))
  $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError $err
  [void]$proc.WaitForExit(120000)
  $tail = @()
  foreach ($f in @($out, $err)) {
    if (Test-Path -LiteralPath $f) { $tail += @(Get-Content -LiteralPath $f -Tail 8 -ErrorAction SilentlyContinue) }
  }
  foreach ($line in @($tail | Where-Object { $_ -and $_.Trim() })) { Write-Host $line }
  if (Test-OfmReady) {
    Write-Ok ("Our Free Model is ready: http://127.0.0.1:{0}" -f $script:OfmPort)
    return 0
  }
  Write-Err ("Our Free Model did not start; see {0}" -f (Join-Path $script:OfmDataDir 'service-error.log'))
  return 1
}

function Stop-OfmService {
  $targetPid = Get-OfmPid
  if (-not (Test-OfmProcess $targetPid)) {
    if (Test-OfmReady) {
      Write-Err ("port {0} answers but its owner is not the Our Free Model node process; refusing to kill it" -f $script:OfmPort)
      return 1
    }
    Write-Ok 'Our Free Model is already stopped'
    return 0
  }
  Write-Info ("stopping Our Free Model (pid {0})" -f $targetPid)
  try { Stop-Process -Id $targetPid -Force -ErrorAction Stop }
  catch {
    Write-Err ("could not stop pid {0}: {1}" -f $targetPid, $_.Exception.Message)
    return 1
  }
  $deadline = (Get-Date).AddSeconds(15)
  while ((Get-Date) -lt $deadline) {
    if (-not (Test-OfmProcess $targetPid) -and -not (Test-OfmReady)) {
      Write-Ok 'Our Free Model disconnected'
      return 0
    }
    Start-Sleep -Milliseconds 250
  }
  Write-Err ("Our Free Model is still answering on port {0} after 15s" -f $script:OfmPort)
  return 1
}

function Show-OfmStatus {
  $ready = Test-OfmReady
  $targetPid = Get-OfmPid
  $alive = Test-OfmProcess $targetPid
  $state = if ($ready) { 'running' } elseif ($alive) { 'starting' } else { 'stopped' }
  Write-Host ("Our Free Model : {0}" -f $state)
  Write-Host ("endpoint       : http://127.0.0.1:{0}/v1" -f $script:OfmPort)
  if ($alive) { Write-Host ("pid            : {0} (node cli.mjs)" -f $targetPid) }
  Write-Host ("data           : {0}" -f $script:OfmDataDir)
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

# While the usque lane owns egress, CloudflareWARP is stopped on purpose. Any
# WARP/wgcf rotation would either fight the supervisor or install a tunnel over
# the loopback exits, so refuse it until the lane is stopped explicitly.
# Exception: wgcf-register -NoScan is pure HTTPS registration plus `generate` -
# no tunnel, no probe - so it is safe while the lane is up. -Rotate installs
# donor tunnels, so that combination stays refused.
$usqueOwnedCmds = @('fresh', 'warp-fresh', 'warp-force', 'disconnect', 'wgcf-fresh', 'wgcf-next', 'warp-reset', 'wgcf-use', 'wgcf-resume', 'autoscale', 'wgcf-register', 'wgcf-inventory', 'wgcf-audit', 'wgcf-parallel', 'wgcf-rescan', 'wgcf-scan-ports', 'wgcf-cleanup', 'wgcf-setup', 'lane-connect')
$usqueLaneOk = (($cmd -eq 'wgcf-register' -and (Test-WgcfRegisterNoScan $rest) -and `
  -not (@($rest | Where-Object { $_ -match '(?i)^--?rotate$' }).Count -gt 0)) -or `
  (Test-WgcfReadOnlyScan $cmd $rest))
if (($usqueOwnedCmds -contains $cmd) -and -not $usqueLaneOk -and ((Test-UsqueLaneActive) -or (Test-UsqueLaneConfigured))) {
  Write-Err 'usque lane is active; run "oc2api.ps1 usque-stop" before rotating WARP/wgcf'
  exit 3
}

switch ($cmd) {
  'start'   {
    $wait = @($rest | Where-Object { ([string]$_) -match '(?i)^-?-?(wait|ready)$' }).Count -gt 0
    if ($wait) { if (Start-Gateway) { exit 0 } else { exit 1 } }
    elseif (Start-Gateway -NoWait) { exit 0 } else { exit 1 }
  }
  'open'    { if (Start-Gateway -NoWait) { exit 0 } else { exit 1 } }
  'stop'    { if (Stop-Gateway) { exit 0 } else { exit 1 } }
  'restart' {
    # Abort when the old process is still alive: spawning a second gateway on
    # the same port would fail, and reporting success for an unchanged PID is
    # exactly the silent no-op this used to be.
    if (-not (Stop-Gateway)) { exit 1 }
    $left = Get-GatewayPid
    if ($left) { Write-Err ("gateway PID {0} still running; restart aborted" -f $left); exit 1 }
    if (Start-Gateway) { exit 0 } else { exit 1 }
  }
  'preflight' {
    # Ordered, bounded checks for the WARP panel's one-shot Repair flow.
    $failed = @()
    $warp = Invoke-WarpCliBounded -CliArgs @('status') -TimeoutSec 6
    if ("$warp" -match 'Status update:\s*Connected') { Write-Ok 'warp-cli: Connected' }
    else { Write-Warn 'warp-cli: not Connected'; $failed += 'warp-cli (Connect WARP)' }

    $h = Get-Health
    if ($h -match '"ready"\s*:\s*true') { Write-Ok ("gateway: ready on {0}" -f $apiUrl) }
    else { Write-Err 'gateway: not ready'; $failed += 'gateway (Connect WARP starts it)' }

    $routerUrl = 'http://127.0.0.1:' + [int]$script:RouterPort + '/v1/models'
    try {
      $req = [Net.HttpWebRequest]::Create($routerUrl)
      $req.Timeout = 2500
      $req.Proxy = $null
      $req.Headers.Add('Authorization', ('Bearer ' + $apiKey))
      $resp = $req.GetResponse()
      $resp.Close()
      Write-Ok ("router: responding on {0}" -f $script:RouterPort)
    } catch { Write-Warn ("router: not responding on {0} (optional)" -f $script:RouterPort) }

    $live = @(Get-LiveModels | Where-Object { $_ })
    if ($live.Count -gt 0) { Write-Ok ("models: {0} exposed" -f $live.Count) }
    else { Write-Err 'models: gateway model list empty'; $failed += 'models (models-sync)' }

    $posture = Get-TunnelPosture
    if ($posture.AppOnly) {
      if ($posture.ProxyMode -and $posture.CatchAllRoutes -eq 0 -and -not $posture.WgcfSystemTunnel) {
        Write-Ok 'tunnel: app-only posture'
      } else {
        $failed += 'tunnel (lane-scope app / tunnel-audit --fix: full-tunnel route present)'
      }
    } else {
      Write-Warn 'tunnel: system scope (explicit)'
    }

    if ($failed.Count -eq 0) { Write-Ok 'preflight: all required nodes healthy'; exit 0 }
    Write-Err ("preflight unsatisfied: " + ($failed -join '; '))
    exit 1
  }
  'lane-scope' {
    $wanted = if ($rest.Count -ge 1) { [string]$rest[0] } else { '' }
    if ($wanted -and $wanted -notin @('app', 'system')) { Write-Err 'lane-scope: use app or system'; exit 2 }
    $file = Join-Path $wgcfDir 'lane-scope.json'
    if ($wanted) {
      [IO.File]::WriteAllText($file, ('{"scope":"' + $wanted + '"}'), (New-Object Text.UTF8Encoding($false)))
      Write-Ok ("lane scope set to " + $wanted)
    }
    $scope = if (Test-AppOnlyLane) { 'app' } else { 'system' }
    Write-Host ("lane scope: " + $scope)
    exit 0
  }
  'tunnel-audit' {
    $fix = @($rest | Where-Object { $_ -match '(?i)^-?-?fix$' }).Count -gt 0
    $posture = Get-TunnelPosture
    Write-Host ("scope       : " + $(if ($posture.AppOnly) { 'app-only' } else { 'system' }))
    Write-Host ("WARP mode   : " + $posture.Mode)
    Write-Host ("catch-all   : " + $posture.CatchAllRoutes + ' route(s) via CloudflareWARP')
    Write-Host ("wgcf system : " + $(if ($posture.WgcfSystemTunnel) { 'RUNNING' } else { 'stopped' }))
    Write-Host ("app proxy   : " + $(if ($posture.AppProxyListening) { 'listening on 40000' } else { 'not listening' }))
    if ($fix -and $posture.AppOnly -and (-not $posture.ProxyMode -or $posture.CatchAllRoutes -gt 0)) {
      Write-Info 'tunnel-audit --fix: restoring app-only proxy mode'
      [void](Invoke-WarpCliBounded -CliArgs @('mode', 'proxy') -TimeoutSec 10)
      [void](Invoke-WarpCliBounded -CliArgs @('connect') -TimeoutSec 15)
      $posture = Get-TunnelPosture
    }
    $violations = @()
    if ($posture.AppOnly -and -not $posture.ProxyMode) { $violations += 'WARP is not in proxy mode' }
    if ($posture.AppOnly -and $posture.CatchAllRoutes -gt 0) { $violations += 'catch-all system routes present' }
    if ($posture.AppOnly -and $posture.WgcfSystemTunnel) { $violations += 'system WireGuard wgcf tunnel running' }
    if ($violations.Count -eq 0) { Write-Ok 'tunnel posture OK'; exit 0 }
    Write-Err ('tunnel posture: ' + ($violations -join '; '))
    exit 1
  }
  'status'  { Show-Status; exit 0 }
  'state'   {
    $json = @($rest | Where-Object { $_ -match '(?i)^--?json$' }).Count -gt 0
    Show-State -Json:$json
    exit 0
  }
  'backups' {
    # Explicit operator control over rollback material. Never auto-pruned by doctor.
    $dry = @($rest | Where-Object { $_ -match '(?i)^-?(dry|dryrun|dry-run)$' }).Count -gt 0
    $keepArg = @($rest | Where-Object { $_ -match '^\d+$' }) | Select-Object -First 1
    $keepN = if ($keepArg) { [int]$keepArg } else { 50 }
    $dir = Join-Path $root 'backups'
    $count = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue).Count
    $pruned = Rotate-Backups -Path $dir -Keep $keepN -DryRun:$dry
    if ($dry) { Write-Info ("backups dry-run: {0} file(s), would prune {1}, keep {2}" -f $count, $pruned, $keepN) }
    else { Write-Ok ("backups: pruned {0}, kept {1} (had {2})" -f $pruned, $keepN, $count) }
    exit 0
  }
  'test'    { if (Test-Chat (Resolve-Model ($rest | Select-Object -First 1))) { exit 0 } else { exit 3 } }
  'warp-test-session' {
    # Test against a REAL opencode CLI session (not the throwaway probe DB).
    # The user selected this session explicitly; it may be open in the TUI.
    $sid = if ($rest.Count -ge 1) { [string]$rest[0] } else { '' }
    if ($sid -notmatch '^ses_[A-Za-z0-9_-]+$') { Write-Err 'invalid session id'; exit 2 }
    $m = Resolve-Model $(if ($rest.Count -ge 2 -and $rest[1]) { $rest[1] } else { 'deepseek-v4.1-flash-free' })
    $laneFile = Join-Path $env:LOCALAPPDATA 'oc-unlimited\high-service.json'
    $lane = $null
    try { if (Test-Path -LiteralPath $laneFile) { $lane = Get-Content -LiteralPath $laneFile -Raw | ConvertFrom-Json } } catch {}
    $port = if ($lane -and $lane.port) { [int]$lane.port } else { 28895 }
    $exe = if (Test-Path $defaultExe) { $defaultExe } else { 'opencode' }
    $oldPw = $env:OPENCODE_PASSWORD
    $env:OPENCODE_PASSWORD = [string]$lane.password
    $stem = Join-Path $env:TEMP ('oc-sesprobe-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
    $outF = $stem + '.out'
    $errF = $stem + '.err'
    try {
      # Do not pass -m here: overriding a resumed session's model repins it to
      # the direct provider. Let the session use its own (WARP) model binding.
      $p = Start-Process -FilePath $exe -ArgumentList @('run', '--server', ("http://127.0.0.1:$port"), '-s', $sid, '--format', 'json', 'a') -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $outF -RedirectStandardError $errF
      if (-not $p.WaitForExit(120000)) {
        try { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } catch {}
        Write-Err 'session probe timed out'; exit 3
      }
      $o = ''
      foreach ($f in @($outF, $errF)) { try { $o += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch {} }
      if ($o -match 'Free usage limit|"status"\s*:\s*429|"status":429') { Write-Err "probe for opencode/$m in $sid : 429 (session quota exhausted)"; exit 3 }
      if ($o -match '"text"') { Write-Ok "probe for opencode/$m in $sid : 200"; exit 0 }
      Write-Err "probe for opencode/$m in $sid : ERR"; exit 3
    } finally {
      try { Remove-Item -LiteralPath $outF, $errF -Force -ErrorAction SilentlyContinue } catch {}
      if ($null -eq $oldPw) { Remove-Item Env:OPENCODE_PASSWORD -ErrorAction SilentlyContinue } else { $env:OPENCODE_PASSWORD = $oldPw }
    }
  }
  'warp-test' {
    # Direct-provider probe: no gateway, no router. Used by the WARP
    # Connection edition so its Test Model button exercises opencode/<model>.
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $p = Invoke-BlockProbe $m
    if ($p.Code -eq '200') { Write-Ok ("clean block for opencode/{0}" -f $p.Model); exit 0 }
    Write-Err ("probe for opencode/{0}: {1}" -f $p.Model, $p.Code)
    exit 3
  }
  'desktop-unlock' {
    # Clear the OpenCode Desktop LOCAL free-limit lock (drafts.sqlite state
    # rows). That lock outlives the real upstream wall; this is UI state
    # repair, never quota bypass. Exit 0 = cleared / nothing to do, 2 = error.
    $unlock = Join-Path $root 'tools\desktop-unlock.mjs'
    if (-not (Test-Path -LiteralPath $unlock)) { Write-Err "desktop-unlock: tools\desktop-unlock.mjs missing"; exit 2 }
    $unlockArgs = @($unlock)
    if ($rest -contains '--dry-run') { $unlockArgs += '--dry-run' }
    & node @unlockArgs
    exit $LASTEXITCODE
  }
  'warp-reset' {
    # App-only scope never restarts registration on the system WARP client;
    # the free-usage wall is cleared by registering a fresh wgcf identity and
    # moving the loopback proxy to it instead.
    $scope = Get-RotationScope
    if ($scope -eq 'none') {
      Write-Info 'rotation skipped: app-only scope but no lane owns the gateway egress'
      exit 0
    }
    if ($scope -eq 'app') {
      $am = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
      if (Invoke-AppOnlyWgcfRotation -Model $am) { exit 0 } else { exit 3 }
    }
    # Registration reset: a brand-new WARP device identity clears the upstream
    # free-usage wall when the gateway rides the system WARP client. Capped
    # 4/hour, tunnel-locked, never leaves the tunnel down. Optional model
    # argument reports open/walled after the reset. Exit 3 = nothing done
    # (cap reached, lock busy, or WARP did not come back).
    $m = $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { '' })
    $res = Reset-WarpRegistrationIdentity -Model $m
    if ($res) { exit 0 } else { exit 3 }
  }
  'direct' {
    # Lane #2 probe: the real opencode CLI straight at opencode.ai, bypassing
    # the engine. Divergence with the engine lane is real (separate doors at
    # opencode.ai, independent breaker states), so this answers "is the other
    # door open?" when the engine lane walls. Exit codes pass through from
    # tools\direct-lane.ps1: 0 answered, 1 error, 2 model unknown,
    # 3 reset refused (cap), 4 walled.
    $lane = Join-Path $root 'tools\direct-lane.ps1'
    if (-not (Test-Path $lane)) { Write-Err 'tools\direct-lane.ps1 not found'; exit 1 }
    $fwd = @()
    if ($rest.Count -ge 1 -and $rest[0]) { $fwd += @('-Model', $rest[0]) }
    if ($rest.Count -ge 2 -and $rest[1]) { $fwd += @('-Tries', $rest[1]) }
    & powershell -NoProfile -ExecutionPolicy Bypass -File $lane @fwd
    exit $LASTEXITCODE
  }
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
  'lane-connect' {
    # A disconnect hold means "stay down until I reconnect". Any explicit
    # connect clears it so the route supervisor can work again.
    $hold = Join-Path $wgcfDir 'disconnect-hold.json'
    if (Test-Path -LiteralPath $hold) { Remove-Item -LiteralPath $hold -Force -ErrorAction SilentlyContinue }
    # Optional first arg picks the lane; default is the system WARP client.
    # -SystemImpact is the explicit opt-in for touching the whole system
    # (WireGuard route, warp-cli mode, CloudflareWARP service).
    $lane = if ($rest.Count -ge 1 -and ([string]$rest[0]) -match '(?i)^(warp|wgcf)$') { $Matches[1].ToLower() } else { 'warp' }
    $sys = @($rest | Where-Object { ([string]$_) -match '(?i)^-?-?system(-?impact)?$' }).Count -gt 0
    $appOnly = @($rest | Where-Object { ([string]$_) -match '(?i)^-?-?app(-?only)?$' }).Count -gt 0
    # The panel's Connect buttons are one click: bring the gateway up when it
    # is down so the proxy-list reload is not blocked by a stale status guard.
    if (-not (Get-GatewayPid)) {
      Write-Info 'gateway is not running; starting it for the app lane'
      if (-not (Start-Gateway)) { Write-Err 'gateway did not start; lane connect aborted'; exit 1 }
    }
    if ($lane -eq 'warp' -and -not $appOnly) {
      # Connecting WARP is a system-client action: release the wgcf hold and
      # replay the saved WARP config if one exists. -AppOnly forces the
      # gateway-only proxy path instead.
      if (Connect-WarpSystemLane) { exit 0 } else { exit 1 }
    }
    if ($sys) {
      if (Connect-WgcfSystemLane) { exit 0 } else { exit 1 }
    }
    if (Connect-DirectLane -Lane $lane -SystemImpact:$sys) { exit 0 } else { exit 1 }
  }
  'lane-app-stop' {
    # Stop the opencode-only lane and put the gateway's original proxy list back.
    if (Stop-WgcfAppLane) { exit 0 } else { exit 1 }
  }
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
  'autofix' { if (Invoke-AutoFix) { exit 0 } else { exit 1 } }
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
      'off'   { if (Set-QueueBaseUrl -Port 8090) { exit 0 } else { exit 1 } }
      default { if (Show-QueueStatus) { exit 0 } else { exit 1 } }
    }
  }
  'router' {
    $a = if ($rest.Count -ge 1) { ([string]$rest[0]).ToLower() } else { 'status' }
    switch ($a) {
      'start' { if (Start-ModelRouter) { exit 0 } else { exit 1 } }
      'stop'  { if (Stop-ModelRouter) { exit 0 } else { exit 1 } }
      'on'    { if (-not (Get-RouterStats)) { if (-not (Start-ModelRouter)) { exit 1 } }; if (Set-RouterBaseUrl -Port 8083) { exit 0 } else { exit 1 } }
      'off'   { if (Set-RouterBaseUrl -Port 8090) { exit 0 } else { exit 1 } }
      default { if (Show-RouterStatus) { exit 0 } else { exit 1 } }
    }
  }
  'logs'    { Show-Logs; exit 0 }
  'fresh'   {
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 12 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    # wgcf accounts need WireGuard; otherwise warp-cli is the only rotation path
    $mode = Get-WgcfActivationMode
    if ((Test-Wgcf) -and ($mode -eq 'wireguard' -or $mode -eq 'wg-quick')) {
      Write-Info "trying wgcf multi-account rotation for $m (mode: $mode)..."
      if (Invoke-WgcfWithWarpKeyFallback -Model $m -MaxCycles $n -CooldownSec $cool) { exit 0 }
      Write-Warn 'wgcf rotation exhausted after three WARP key resets'
    } elseif ($mode -eq 'warp-cli') {
      Write-Warn 'WireGuard not installed - wgcf profiles cannot be activated; rotating warp-cli instead'
    }
    if (Reset-WarpBlock -Model $m -MaxCycles $n) { exit 0 } else { exit 3 }
  }
  'disconnect' {
    # Tear down every connection the panel can make, regardless of which lane
    # owns egress: app-lane proxy, wgcf tunnel, and the WARP client. Unlike
    # wgcf-cleanup this deliberately does NOT reconnect warp-cli afterwards.
    if (-not (Enter-WgcfTunnelLock -TimeoutMs 20000 -Label 'disconnect')) {
      Write-Err 'another wgcf rotation or tunnel transition is in progress; disconnect skipped'
      exit 3
    }
    try {
      [void](Stop-WgcfAppLane)
      $state = Read-WgcfState
      $method = [string]$state.method
      if ($method -eq 'wg-quick' -and (Get-Command wg-quick.exe -ErrorAction SilentlyContinue)) {
        & wg-quick.exe down (Join-Path $wgcfDir ($script:WgcfTunnelName + '.conf')) *>$null 2>&1
      }
      Stop-WgcfWireGuardTunnel
      Write-WgcfState '' $method
      # Hold the route supervisor off until the user explicitly reconnects;
      # otherwise it sees the lost egress and reconnects WARP behind our back.
      $hold = Join-Path $wgcfDir 'disconnect-hold.json'
      $holdObj = [pscustomobject]@{ enabled = $true; expiresAt = ([DateTimeOffset]::Now.ToUnixTimeSeconds() + 1800) }
      [IO.File]::WriteAllText($hold, ($holdObj | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
      $warp = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
      if (Test-Path $warp) { & $warp --accept-tos disconnect *>$null 2>&1 }
      Write-Ok 'disconnected: app lane stopped, wgcf tunnel removed, WARP client disconnected'
      exit 0
    } finally { Exit-WgcfTunnelLock }
  }
  'warp-fresh' {
    # WARP-client-only rotation. 'fresh' tries the wgcf pool first when
    # WireGuard is installed; this command keeps that lane separate.
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 12 }
    if (Reset-WarpBlock -Model $m -MaxCycles $n) { exit 0 } else { exit 3 }
  }
  'warp-force' {
    # Manual escape hatch for the system WARP lane: rotate regardless of the
    # current block's probe result and keep going until a clean one answers.
    # Bounded by MaxCycles (default 12) and refused while usque owns egress.
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 12 }
    if (Reset-WarpBlock -Model $m -MaxCycles $n -Force) { exit 0 } else { exit 3 }
  }
  'wgcf-download' { if (Wgcf-Download) { exit 0 } else { exit 1 } }
  'wgcf-register' {
    $c = 6
    $rotate = $false
    $noScan = Test-WgcfRegisterNoScan $rest
    foreach ($a in $rest) {
      if ($a -match '^(\d+)$') { $c = [int]$matches[1] }
      elseif ($a -match '(?i)^-?rotate$') { $rotate = $true }
    }
    # Manual top-up starts clean: drop accounts untouched for 30 min, then purge
    # provably-dead ones, then add only enough to reach the target. At/above the
    # target the purges already freed whatever was stale/dead, so nothing is added.
    # -NoScan is a stash pass: purging on evidence would delete accounts that are
    # only unreachable here, so it skips both purges as well.
    if (-not $noScan) {
      [void](Invoke-WgcfStalePurge)
      [void](Invoke-WgcfPoolReap)
    }
    $existing = 0
    if (Test-Path $wgcfDir) {
      $existing = @(Get-ChildItem $wgcfDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) }).Count
    }
    $c = Get-WgcfRegisterRoom -Existing $existing -Requested $c
    $added = 0
    if ($c -le 0) {
      Write-Info 'wgcf-register: nothing requested - add a count (e.g. wgcf-register 6)'
    } else {
      Write-Info ("wgcf-register: {0} usable account(s), adding {1} (creation is uncapped; clean inventory target {2})" -f $existing, $c, $script:InventoryTarget)
      $ok = if ($rotate) { Wgcf-RegisterRotated -Add $c } else { Wgcf-Register -Add $c }
      if (-not $ok) { exit 1 }
      $added = $c
    }
    if ($noScan) {
      Write-Warn 'wgcf-register: -NoScan set - accounts are registered but NOT verified (no probe, no purge); run wgcf-audit on a network with working UDP 2408'
    } else {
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
      # Then converge: if the clean set has reached the low-water mark, classify
      # what is left and register replacements until the target is met.
      $cleanNow = [int]@(Get-WgcfCleanAccounts).Count
      if (Test-WgcfInventoryRefillDue -Clean $cleanNow -Target $script:InventoryTarget -LowWater $script:InventoryLowWater) {
        [void](Repair-WgcfInventory)
      } else {
        Write-Info ("wgcf-register: clean inventory {0}/{1} - no refill needed" -f $cleanNow, $script:InventoryTarget)
      }
    }
    exit 0
  }
  'wgcf-inventory' {
    # Keep the clean account set at the target: classify untested/stale accounts
    # (deleting the dead ones as they are proven), keep the clean ones, and when
    # the clean set is below the low-water mark register replacements. Creation is
    # uncapped; only the stored clean set is capped (InventoryMax).
    $t = 0; $lw = -1; $dry = $false; $force = $false
    foreach ($x in @($rest)) {
      if ($x -match '^\d+$') {
        if ($t -eq 0) { $t = [int]$x } else { $lw = [int]$x }
        continue
      }
      if ($x -match '(?i)^-?-?dryrun$') { $dry = $true; continue }
      if ($x -match '(?i)^-?-?force$') { $force = $true; continue }
    }
    $res = Repair-WgcfInventory -Target $t -LowWater $lw -DryRun:$dry -Force:$force
    if ($res -is [pscustomobject]) { exit 0 } else { exit 1 }
  }
  'wgcf-list'   { Wgcf-List; exit 0 }
  'wgcf-setup'  { if (Wgcf-Setup) { exit 0 } else { exit 1 } }
  'wgcf-fresh'  {
    # App-only: rotate the loopback proxy, never install a system tunnel.
    $scope = Get-RotationScope
    if ($scope -eq 'none') {
      Write-Info 'rotation skipped: app-only scope but no lane owns the gateway egress'
      exit 0
    }
    if ($scope -eq 'app') {
      $am = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
      if (Invoke-AppOnlyWgcfRotation -Model $am) { exit 0 } else { exit 3 }
    }
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 12 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    $mode = Get-WgcfActivationMode
    if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
      if (Invoke-WgcfWithWarpKeyFallback -Model $m -MaxCycles $n -CooldownSec $cool -Force) { exit 0 }
      Write-Warn 'wgcf rotation exhausted after three WARP key resets'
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
    # App-only: same decision, different mechanism - loopback proxy swap with
    # a gateway hot reload, so the TUI never loses its connection.
    $scope = Get-RotationScope
    if ($scope -eq 'none') {
      Write-Info 'rotation skipped: app-only scope but no lane owns the gateway egress'
      exit 0
    }
    if ($scope -eq 'app') {
      $am = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
      if (Invoke-AppOnlyWgcfRotation -Model $am) { exit 0 } else { exit 3 }
    }
    # Proactive rotation: move to a different account even when the current
    # block is clean, so usage never reaches the upstream 429.
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    $n = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 12 }
    $cool = if ($rest.Count -ge 3 -and $rest[2] -match '^\d+$') { [int]$rest[2] * 60 } else { $script:BurnCooldownSec }
    $mode = Get-WgcfActivationMode
    if ($mode -eq 'wireguard' -or $mode -eq 'wg-quick') {
      if (Invoke-WgcfWithWarpKeyFallback -Model $m -MaxCycles $n -CooldownSec $cool -Rotate) { exit 0 }
      Write-Warn 'wgcf proactive rotation exhausted after three WARP key resets'
      exit 3
    }
    Write-Err ("wgcf-next needs WireGuard activation (current mode: {0})" -f $mode)
    exit 3
  }
  'wgcf-resume' {
    # App-only scope: a recorded loopback lane is already serving; if none is
    # live, use the userspace hunt instead of installing a system tunnel.
    if (Test-AppOnlyLane) {
      $st = Read-AppLaneState
      if ($st -and [bool]$st.port) {
        try {
          $c = New-Object Net.Sockets.TcpClient
          try { $c.Connect('127.0.0.1', [int]$st.port); exit 0 } catch {} finally { $c.Close() }
        } catch {}
      }
      if ((Get-RotationScope) -eq 'app') {
        $am = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
        if (Invoke-AppOnlyWgcfRotation -Model $am) { exit 0 } else { exit 1 }
      }
      Write-Info 'resume skipped: app-only scope but no app lane owns the gateway egress'
      exit 1
    }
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
    # change). Rows whose /64 is still 200 get their freshness refreshed. This is
    # the read-only verifier - the panel runs it on a timer - so it does NOT
    # delete by default; -Delete opts in to reaping a block that now returns 429
    # or is dark. Batch defaults to RescanBatch.
    $b = 0
    $noDel = $true
    foreach ($x in @($rest)) {
      if ($x -match '^\d+$') { $b = [int]$x; continue }
      if ($x -match '(?i)^-?-?nodelete$') { $noDel = $true }
      elseif ($x -match '(?i)^-?-?delete$') { $noDel = $false }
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
  'wgcf-scan-ports' {
    # Learn which WARP UDP ports carry traffic on this network, then pin the
    # proven ones for every later probe/rotation. Userspace only: no tunnel, no
    # route change, live egress untouched. Opt-in `-Ports 988,2408` narrows the
    # sweep; `-NoSave` reports without writing ports.json.
    $rai = @($rest)
    $acct = ''
    $ports = @()
    $timeout = 5
    $conc = 4
    $noSave = $false
    for ($i = 0; $i -lt $rai.Count; $i++) {
      $x = [string]$rai[$i]
      if (-not $x) { continue }
      if ($x -match '(?i)^--?nosave$') { $noSave = $true; continue }
      if ($x -match '(?i)^--?ports$') {
        if ($i + 1 -lt $rai.Count) { $i++; $ports = @(([string]$rai[$i]) -split '[,; ]+' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ }) }
        continue
      }
      if ($x -match '(?i)^--?timeout$') {
        if ($i + 1 -lt $rai.Count) { $i++; $t = 0; if ([int]::TryParse([string]$rai[$i], [ref]$t) -and $t -gt 0) { $timeout = $t } }
        continue
      }
      if ($x -match '(?i)^--?concurrency$') {
        if ($i + 1 -lt $rai.Count) { $i++; $c = 0; if ([int]::TryParse([string]$rai[$i], [ref]$c) -and $c -gt 0) { $conc = $c } }
        continue
      }
      if (-not $acct -and $x -notmatch '^-') { $acct = $x }
    }
    $res = Invoke-WgcfPortScan -Account $acct -Ports $ports -TimeoutSec $timeout -Concurrency $conc -NoSave:$noSave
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
    if (Wgcf-Cleanup) { exit 0 } else { exit 1 }
  }
  'models-sync' {
    if (Sync-Models) { exit 0 } else { exit 1 }
  }
  'secrets-move' {
    $t = if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { '' }
    if (Move-SecretsOffOneDrive -Target $t) { exit 0 } else { exit 1 }
  }
  'webui-password' {
    # Store the dashboard password outside the repo/OneDrive so the panel can read
    # live request/stream counts (config only keeps an argon2 hash). No arg = status.
    $val = if ($rest.Count -ge 1 -and $rest[0]) { [string]$rest[0] } else { '' }
    if (-not $val) {
      $s = Get-WebUiPasswordState
      if ($s.Env -or $s.File) {
        Write-Ok ("webui password configured (file: {0}; env set: {1})" -f $s.File, $s.Env)
        exit 0
      }
      Write-Warn 'webui password not configured - the panel cannot read live lane metrics; run: oc2api.ps1 webui-password <password>'
      exit 1
    }
    if (Set-WebUiPassword $val) { exit 0 } else { exit 1 }
  }
  'autoscale' {
    $m = Resolve-Model $(if ($rest.Count -ge 1 -and $rest[0]) { $rest[0] } else { 'deepseek-v4.1-flash-free' })
    Auto-ScaleWarpPool -Model $m
    exit 0
  }
  'usque-pool' {
    # MASQUE/TCP-443 lane for networks that drop WireGuard UDP. Its WFP filter
    # blocks the usque sockets while CloudflareWARP is running, so taking the
    # lane down changes a *system* service. App-only scope refuses it unless
    # the operator explicitly opts in with -SystemImpact.
    $sys = @($rest | Where-Object { ([string]$_) -match '(?i)^-?-?system(-?impact)?$' }).Count -gt 0
    if ((Test-AppOnlyLane) -and -not $sys) {
      Write-Err 'usque-pool needs the CloudflareWARP service stopped - a system-wide change. Use -SystemImpact to allow it, or use the wgcf app lane.'
      exit 3
    }
    $n = if ($rest.Count -ge 1 -and $rest[0] -match '^\d+$') { [int]$rest[0] } else { $script:UsqueDefaultExits }
    $fresh = @($rest | Where-Object { $_ -match '(?i)^-?-?fresh$' }).Count -gt 0
    $mode = ''
    foreach ($a in $rest) { if ([string]$a -match '(?i)^(l4|http2)$') { $mode = ([string]$a).ToLowerInvariant() } }
    if (Invoke-UsquePoolStart -Count $n -Fresh:$fresh -Mode $mode) { exit 0 } else { exit 1 }
  }
  'usque-stop' { if (Invoke-UsquePoolStop) { exit 0 } else { exit 1 } }
  'usque-standby' {
    # Inspect or top up the pre-registered identity pool used by rotations.
    if (@($rest | Where-Object { $_ -match '(?i)^refill$' }).Count -gt 0) {
      $n = Invoke-UsqueStandbyRefill -Force
      Write-Ok ('standby: registered {0}; pool now {1}/{2}' -f $n, (Get-UsqueStandbyCount), [int]$script:UsqueStandbyTarget)
    } else {
      Write-Host ('  standby    : {0}/{1} pre-registered' -f (Get-UsqueStandbyCount), [int]$script:UsqueStandbyTarget)
    }
    exit 0
  }
  'usque-blocks' {
    # Show the egress /64 each exit is actually using, plus the ledger tail.
    $watch = @($rest | Where-Object { $_ -match '(?i)^-?-?watch$' }).Count -gt 0
    Show-UsqueBlocks -Watch:$watch
    exit 0
  }
  'usque-replace' {
    # Re-register one exit in place on its existing port until its egress /64
    # differs from its siblings. No gateway restart, no fleet drop.
    $p = if ($rest.Count -ge 1 -and $rest[0] -match '^\d+$') { [int]$rest[0] } else { 0 }
    if (Invoke-UsqueExitReplace -Port $p) { exit 0 } else { exit 1 }
  }
  'usque-append' {
    # Add a working exit at the tail of the fleet on a free port, keeping the
    # fleet at its target distinct-/64 count. One append per call.
    $n = if ($rest.Count -ge 1 -and $rest[0] -match '^\d+$') { [int]$rest[0] } else { -1 }
    $adds = if ($rest.Count -ge 2 -and $rest[1] -match '^\d+$') { [int]$rest[1] } else { 1 }
    $added = Invoke-UsqueAppendRefill -Target $n -MaxAdds $adds
    if ($added -gt 0) { exit 0 } else { exit 1 }
  }
  'usque-maintain' {
    # Reconcile dead exits, then rotate at most one /64 per pass. Safe to run
    # while the lane is live: no gateway restart, no fleet sweep.
    $rot = if ($rest.Count -ge 1 -and $rest[0] -match '^\d+$') { [int]$rest[0] } else { -1 }
    $noRot = @($rest | Where-Object { $_ -match '(?i)^-?-?no-?rotate$' }).Count -gt 0
    if (Invoke-UsqueMaintain -RotateMinutes $rot -NoRotate:$noRot) { exit 0 } else { exit 1 }
  }
  'usque-refresh' {
    # Re-register every live exit in place: fresh /64s without stopping WARP or
    # restarting the gateway. This is the automated version of off/on.
    $n = if ($rest.Count -ge 1 -and $rest[0] -match '^\d+$') { [int]$rest[0] } else { 0 }
    if (Invoke-UsqueRefresh -Count $n) { exit 0 } else { exit 1 }
  }
  'usque-mode' {
    # Restart every exit on one transport without rebuilding the lane. l4 is
    # HTTP/3 (fast, no idle tunnel); http2 is TCP/443 for QUIC-blocked networks.
    $m = if ($rest.Count -ge 1) { [string]$rest[0] } else { '' }
    if (Invoke-UsqueModeSwitch -Mode $m -AllowFallback) { exit 0 } else { exit 1 }
  }
  'usque-auto' { if (Invoke-UsqueAuto) { exit 0 } else { exit 1 } }
  'usque-status' { Show-UsqueStatus; exit 0 }
  'ofm-start'  { exit (Start-OfmService) }
  'ofm-stop'   { exit (Stop-OfmService) }
  'ofm-status' { Show-OfmStatus; exit 0 }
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
    Write-Host 'Usage: oc2api.cmd {start [wait]|open|stop|restart|status|state [--json]|test [model]|testall|logs|models-sync|fresh [model] [cycles] [cooldown-min]|wgcf-download|wgcf-register [n] [-Rotate]|wgcf-inventory [target] [low-water] [-DryRun] [-Force]|wgcf-list|wgcf-fresh [model] [cycles] [cooldown-min]|wgcf-next [model] [cycles] [cooldown-min]|wgcf-resume|wgcf-use [account] [-Probe]|wgcf-delete <account> [account ...]|wgcf-audit [batch]|wgcf-parallel [batch] [-NoDelete]|wgcf-rescan [batch] [-NoDelete]|wgcf-cleanup|secrets-move [target]|webui-password [password]|warp-diag|warp-reset [model]|desktop-unlock [--dry-run]|doctor [--json] [--fix]|support|doctor-schedule [install|remove|status]|queue [start|stop|status|on|off]|router [start|stop|status|on|off]|autoscale|lane-connect [warp|wgcf] [-SystemImpact]|lane-app-stop|usque-pool [count] [l4|http2] [-Fresh] [-SystemImpact]|usque-stop|usque-standby [refill]|usque-blocks [-Watch]|usque-maintain [rotate-min] [-NoRotate]|usque-append [target] [adds]|usque-refresh [count]|usque-mode <l4|http2>|usque-auto|usque-status|ofm-start|ofm-stop|ofm-status|proxies-test|proxies-fallback|session-resume <dir> <session> <message...>|run [folder] [opencode args]}'
    exit 1
  }
}
}
