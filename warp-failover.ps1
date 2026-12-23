[CmdletBinding()]
param(
  [switch]$Once,
  [switch]$ForceFallbackTest
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$ServiceName = 'WireGuardTunnel$wgcf-active'
$WarpCli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
$ProbeUrl = 'https://www.cloudflare.com/cdn-cgi/trace'
$LogPath = Join-Path $Root 'warp-failover.log'
$StatePath = Join-Path $Root 'warp-failover-state.json'
$PollSeconds = 15
$FailureThreshold = 3
$RecoverySeconds = 300
$script:Mutex = $null
$WgcfRoot = Join-Path $Root 'wgcf-accounts'
$WgcfStatePath = Join-Path $WgcfRoot 'state.json'
$WgcfBurnsPath = Join-Path $WgcfRoot 'burns.log'
$LaneStatePath = Join-Path $WgcfRoot 'lane-state.json'
$LaneStateFreshSec = 8
$TunnelLockName = 'Local\OCUnlimitedWgcfTunnel'
$BurnCooldownSec = 600
$script:TunnelLock = $null
$script:RotationLogAt = $null
# Consecutive Restore-WgcfPrimary attempts that failed to verify (deferred
# attempts don't count). At 3 the recovery clock is cleared and the supervisor
# parks on WARP instead of churning the route every cycle on a network where
# the wgcf tunnel can never come up.
$script:WgcfRestoreFails = 0
$script:UsqueLogAt = $null
$script:UsqueWasActive = $false
$script:UsqueAutoAt = $null
$script:WgcfLaneLogAt = $null
$script:RouterWatchAt = $null
$UsqueStatePath = Join-Path $Root 'usque-pool.json'

function Write-RouteLog([string]$Message) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
  try {
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1048576) {
      Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.1') -Force
    }
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
  } catch {}
  Write-Host $line
}

function Test-Admin {
  $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
  return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WireGuardExe {
  $c = Get-Command wireguard.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($p in @("$env:ProgramFiles\WireGuard\wireguard.exe", "${env:ProgramFiles(x86)}\WireGuard\wireguard.exe")) {
    if (Test-Path -LiteralPath $p) { return $p }
  }
  return $null
}

# Rotation and the route supervisor must never move the same tunnel at once.
function Enter-TunnelLock([int]$TimeoutMs = 0) {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $TunnelLockName)
    $got = $false
    try { $got = $m.WaitOne($TimeoutMs) }
    catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { $script:TunnelLock = $m; return $true }
  } catch {}
  if ($m) { try { $m.Dispose() } catch {} }
  return $false
}

function Exit-TunnelLock {
  if ($script:TunnelLock) {
    try { [void]$script:TunnelLock.ReleaseMutex() } catch {}
    try { $script:TunnelLock.Dispose() } catch {}
    $script:TunnelLock = $null
  }
}

function Test-RotationBusy {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $TunnelLockName)
    $got = $false
    try { $got = $m.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { try { [void]$m.ReleaseMutex() } catch {}; return $false }
    return $true
  } catch { return $false } finally { if ($m) { try { $m.Dispose() } catch {} } }
}

# An explicit wgcf lane handoff stops CloudflareWARP (its WFP filter blocks
# WireGuard UDP peers). While the marker says enabled, reconnecting WARP here
# would kill the lane, so hold off exactly like the usque lane does.
function Test-WgcfLaneActive {
  $p = Join-Path $Root 'wgcf-accounts\wgcf-lane.json'
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  try {
    $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not [bool]$j.enabled) { return $false }
    # A hold outlives neither its deadline nor the tunnel it protects.
    if ($j.expiresAt -and ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -ge [int64]$j.expiresAt) { return $false }
    $svc = Get-WgcfService
    return [bool]($svc -and $svc.Status -eq 'Running')
  } catch { return $false }
}

# The panel's Disconnect button writes this hold so the supervisor does not
# immediately restore WARP after an explicit teardown. It expires on its own,
# is removed by any Connect command, and stops applying as soon as any egress
# is live again (a rotation may reconnect without touching the marker).
function Test-DisconnectHold {
  $p = Join-Path $Root 'wgcf-accounts\disconnect-hold.json'
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  try {
    $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not [bool]$j.enabled) { return $false }
    if ($j.expiresAt -and ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -ge [int64]$j.expiresAt) { return $false }
    if (Test-WarpConnected) { return $false }
    $svc = Get-WgcfService
    if ($svc -and $svc.Status -eq 'Running') { return $false }
    return $true
  } catch { return $false }
}

# The usque lane needs CloudflareWARP stopped (its WFP filter blocks MASQUE
# sockets). While it owns egress the supervisor must not reconnect WARP; a
# missing state file, disabled flag, or any dead exit means "not active".
function Test-UsqueLaneActive {
  if (-not (Test-Path -LiteralPath $UsqueStatePath)) { return $false }
  try {
    $j = Get-Content -LiteralPath $UsqueStatePath -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not [bool]$j.enabled) { return $false }
    foreach ($e in @($j.exits)) {
      if (-not $e) { continue }
      $procId = 0
      if (-not [int]::TryParse([string]$e.pid, [ref]$procId) -or $procId -le 0) { continue }
      $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
      if ($p -and $p.ProcessName -eq 'usque') { return $true }
    }
  } catch {}
  return $false
}

# A complete lane means every recorded exit has an address, no exit is marked
# unhealthy, and every pid is still the usque process it claims to be.
function Test-UsqueLaneComplete {
  if (-not (Test-Path -LiteralPath $UsqueStatePath)) { return $false }
  try {
    $j = Get-Content -LiteralPath $UsqueStatePath -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not [bool]$j.enabled) { return $false }
    $exits = @($j.exits)
    if ($exits.Count -lt 1) { return $false }
    foreach ($e in $exits) {
      if (-not $e) { return $false }
      if ([string]::IsNullOrWhiteSpace([string]$e.ip)) { return $false }
      if ($e.healthy -eq $false) { return $false }
      $procId = 0
      if (-not [int]::TryParse([string]$e.pid, [ref]$procId) -or $procId -le 0) { return $false }
      $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
      if (-not $p -or $p.ProcessName -ne 'usque') { return $false }
    }
    return $true
  } catch { return $false }
}

# The lane's state carries the operator's intent: auto=true means "keep this
# lane up", cleared only by usque-stop. The supervisor reads it so a reboot or
# a crash does not need a manual usque-pool run.
function Test-UsqueAutoWanted {
  if (-not (Test-Path -LiteralPath $UsqueStatePath)) { return $false }
  try {
    $j = Get-Content -LiteralPath $UsqueStatePath -Raw -ErrorAction Stop | ConvertFrom-Json
    return [bool]$j.auto
  } catch { return $false }
}

# usque-auto owns the whole transition (stop WARP, probe exits, rewrite config,
# restart the gateway). Run it in a child so this long-lived process keeps a
# clean error preference and never inherits a terminating stderr write.
#
# Output goes to files, never a pipe: a grandchild that inherits the pipe keeps
# the read open and Out-String blocks forever, which is why an earlier rebuild
# finished the work but never logged its result and the poll loop stopped.
function Invoke-UsqueAutoChild {
  $oc = Join-Path $Root 'oc2api.ps1'
  if (-not (Test-Path -LiteralPath $oc)) { return $false }
  $stem = Join-Path $env:TEMP ('oc-usque-auto-' + $PID)
  $outFile = $stem + '.out'
  $errFile = $stem + '.err'
  $code = -1
  try {
    $proc = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $oc, 'usque-auto') `
      -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    # Hard bound so a stuck child cannot stop the supervisor from polling.
    if (-not $proc.WaitForExit(300000)) {
      try { & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null } catch {}
      # The child may have finished the transition and only failed to exit
      # (inherited handles). Judge the outcome by the lane, not by the process.
      if (Test-UsqueLaneComplete) {
        Write-RouteLog 'usque auto: child outlived the 300s bound but the lane is complete'
        try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
        return $true
      }
      Write-RouteLog 'usque auto failed: child exceeded 300s'
      try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
      return $false
    }
    $code = [int]$proc.ExitCode
  } catch {
    Write-RouteLog ('usque auto failed to launch: ' + $_.Exception.Message)
    return $false
  }
  $tail = ''
  foreach ($f in @($outFile, $errFile)) {
    if ($tail) { break }
    try { $tail = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }) | Select-Object -Last 1 } catch {}
  }
  try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
  # Exit 0 without a live lane means the child deferred (cooldown/rotation) - say
  # so instead of claiming success.
  if ($code -eq 0 -and (Test-UsqueLaneActive)) {
    Write-RouteLog 'usque auto: lane ensured'
    return $true
  }
  if ($code -eq 0) {
    Write-RouteLog ('usque auto: deferred ({0})' -f $(if ($tail) { ("$tail").Trim() } else { 'lane still down' }))
    return $true
  }
  Write-RouteLog ("usque auto failed (exit {0}): {1}" -f $code, ("$tail").Trim())
  return $false
}

# The lane is live, so the supervisor's remaining job is keeping it honest:
# revive dead exits and refresh one burned /64 every rotation window. Bounded
# like the auto child so a stuck maintenance pass cannot stop the WARP poll.
function Invoke-UsqueMaintainChild {
  $oc = Join-Path $Root 'oc2api.ps1'
  if (-not (Test-Path -LiteralPath $oc)) { return $false }
  $stem = Join-Path $env:TEMP ('oc-usque-maintain-' + $PID)
  $outFile = $stem + '.out'
  $errFile = $stem + '.err'
  $code = -1
  try {
    $proc = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $oc, 'usque-maintain') `
      -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $proc.WaitForExit(180000)) {
      try { & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null } catch {}
      if (Test-UsqueLaneComplete) {
        Write-RouteLog 'usque maintain: child outlived the 180s bound but the lane is complete'
        try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
        return $true
      }
      Write-RouteLog 'usque maintain failed: child exceeded 180s'
      try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
      return $false
    }
    $code = [int]$proc.ExitCode
  } catch {
    Write-RouteLog ('usque maintain failed to launch: ' + $_.Exception.Message)
    return $false
  }
  $tail = ''
  foreach ($f in @($outFile, $errFile)) {
    if ($tail) { break }
    try { $tail = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }) | Select-Object -Last 1 } catch {}
  }
  try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
  if ($code -eq 0) {
    if ($tail -and $tail -match '(?i)rotat|restart|back up|replac') { Write-RouteLog ('usque maintain: ' + ("$tail").Trim()) }
    return $true
  }
  Write-RouteLog ("usque maintain failed (exit {0}): {1}" -f $code, ("$tail").Trim())
  return $false
}

# The model router is a plain node sidecar with no supervisor of its own; when
# it dies the CLI keeps failing with ECONNREFUSED until someone notices. The
# child is a single-shot check (tools/router-watch.ps1) that revives it with
# `router start` when oc-router.pid says it should be running. Bounded like the
# usque children so a stuck check cannot stall the WARP poll.
function Invoke-RouterWatchChild {
  $watch = Join-Path $Root 'tools\router-watch.ps1'
  if (-not (Test-Path -LiteralPath $watch)) { return }
  $stem = Join-Path $env:TEMP ('oc-router-watch-' + $PID)
  $outFile = $stem + '.out'
  $errFile = $stem + '.err'
  $code = -1
  try {
    $proc = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watch, '-Root', $Root) `
      -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $proc.WaitForExit(40000)) {
      try { & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null } catch {}
      try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
      Write-RouteLog 'router watch: child exceeded the 40s bound'
      return
    }
    $code = [int]$proc.ExitCode
  } catch {
    Write-RouteLog ('router watch failed to launch: ' + $_.Exception.Message)
    return
  }
  if ($code -eq 0) { return }
  $tail = ''
  foreach ($f in @($outFile, $errFile)) {
    if ($tail) { break }
    try { $tail = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }) | Select-Object -Last 1 } catch {}
  }
  try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
  if ($code -eq 4) {
    Write-RouteLog ('router watch: ' + ("$tail").Trim())
  } else {
    Write-RouteLog ('router watch issue (exit {0}): {1}' -f $code, ("$tail").Trim())
  }
}

function Get-WgcfAccountState {
  if (-not (Test-Path -LiteralPath $WgcfStatePath)) { return $null }
  try {
    $j = Get-Content -LiteralPath $WgcfStatePath -Raw | ConvertFrom-Json
    if ($j.active -and [string]$j.active -notmatch '^account_[A-Za-z0-9_-]{1,64}$') {
      Write-RouteLog 'invalid wgcf active account name in state.json; refusing restore'
      return $null
    }
    if ($j.active) { return [pscustomobject]@{ Active = [string]$j.active; Method = [string]$j.method } }
  } catch {}
  return $null
}

function Test-WgcfAccountUsable([string]$Name) {
  if (-not $Name) { return $false }
  $dir = Join-Path $WgcfRoot $Name
  $prof = Join-Path $dir 'wgcf-profile.conf'
  if (-not (Test-Path -LiteralPath $prof)) { return $false }
  # Identity epoch: the mtime of wgcf-account.toml (or the profile) is when this
  # WARP identity was registered. A burn recorded before that belongs to a
  # previous account that reused the same index, so it must not count.
  $epoch = [int64]0
  $idFile = Join-Path $dir 'wgcf-account.toml'
  if (-not (Test-Path -LiteralPath $idFile)) { $idFile = $prof }
  try { $epoch = ([DateTimeOffset](Get-Item -LiteralPath $idFile).LastWriteTimeUtc).ToUnixTimeSeconds() } catch {}
  if (Test-Path -LiteralPath $WgcfBurnsPath) {
    $cut = [DateTimeOffset]::Now.ToUnixTimeSeconds() - $BurnCooldownSec
    if ($cut -lt $epoch) { $cut = $epoch }
    foreach ($line in Get-Content -LiteralPath $WgcfBurnsPath -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      $ts = [int64]0
      if ($p.Count -ge 2 -and $p[1] -eq $Name -and [int64]::TryParse($p[0], [ref]$ts) -and $ts -ge $cut) {
        return $false
      }
    }
  }
  return $true
}

# Uninstall the whole service, not just Stop-Service: the adapter can linger
# after Stop-Service and WARP will not hold a full tunnel next to it.
function Remove-WgcfTunnel {
  $svc = Get-WgcfService
  if (-not $svc) { return $true }
  $wg = Get-WireGuardExe
  if ($wg) {
    & $wg /uninstalltunnelservice 'wgcf-active' *>$null 2>&1
  } else {
    try { Stop-Service -Name $ServiceName -Force -ErrorAction Stop }
    catch { Write-RouteLog ("could not stop WGCF service: " + $_.Exception.Message); return $false }
  }
  if (-not (Wait-WgcfState 'Stopped' 20)) {
    Write-RouteLog 'WGCF service did not stop'
    return $false
  }
  $deadline = (Get-Date).AddSeconds(10)
  do {
    $routes = @(Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue |
      Where-Object { $_.InterfaceAlias -eq 'wgcf-active' })
    if ($routes.Count -eq 0) { return $true }
    Start-Sleep -Milliseconds 400
  } while ((Get-Date) -lt $deadline)
  Write-RouteLog 'WGCF default route still present after uninstall'
  return $false
}

function Install-WgcfTunnel([string]$Conf) {
  $wg = Get-WireGuardExe
  if ($wg) {
    & $wg /installtunnelservice $Conf *>$null 2>&1
    return (Wait-WgcfState 'Running' 20)
  }
  $svc = Get-WgcfService
  if ($svc) {
    try { Start-Service -Name $ServiceName -ErrorAction Stop } catch { return $false }
    return (Wait-WgcfState 'Running' 20)
  }
  return $false
}

# Install the account rotation last proved clean, never whatever profile the
# failed test left on disk. A blank state means rotation gave up, so stay on WARP.
function Restore-WgcfTunnelFromState {
  $st = Get-WgcfAccountState
  if (-not $st -or $st.Method -ne 'wireguard') {
    Write-RouteLog 'no clean wgcf account recorded; not restoring the primary'
    return $false
  }
  if (-not (Test-WgcfAccountUsable $st.Active)) {
    Write-RouteLog ("account {0} is dead or burned; not restoring the primary" -f $st.Active)
    return $false
  }
  $prof = Join-Path (Join-Path $WgcfRoot $st.Active) 'wgcf-profile.conf'
  $conf = Join-Path $WgcfRoot 'wgcf-active.conf'
  Copy-Item -LiteralPath $prof -Destination $conf -Force -ErrorAction SilentlyContinue
  if (-not (Install-WgcfTunnel $conf)) {
    Write-RouteLog 'WGCF service did not reach Running'
    return $false
  }
  return $true
}

# warp-cli writes failures ("Unable to connect to the cloudflare warp daemon")
# to stderr. Under the script's Stop preference that becomes a terminating
# error, which used to kill the supervisor with FATAL whenever the WARP service
# was stopped or still starting - exactly what the usque lane does. Funnel every
# call through one helper that keeps its own non-terminating preference.
function Invoke-WarpCliRaw([string[]]$Arguments) {
  if (-not (Test-Path -LiteralPath $WarpCli)) { return [pscustomobject]@{ Output = ''; Code = -1 } }
  # A bare `& warp-cli ... | Out-String` has no timeout: a daemon that accepts
  # the socket but never answers freezes this single-threaded supervisor.
  $stem = Join-Path ([IO.Path]::GetTempPath()) ('oc-failover-warp-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
  $outFile = $stem + '.out'
  $errFile = $stem + '.err'
  try {
    $p = Start-Process -FilePath $WarpCli -ArgumentList (@('--accept-tos') + @($Arguments)) `
          -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $p.WaitForExit(8000)) {
      try { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } catch {}
      return [pscustomobject]@{ Output = ''; Code = -1 }
    }
    $code = [int]$p.ExitCode
    $text = ''
    foreach ($f in @($outFile, $errFile)) {
      try { $text += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch {}
    }
    return [pscustomobject]@{ Output = $text; Code = $code }
  } catch {
    return [pscustomobject]@{ Output = ''; Code = -1 }
  } finally {
    try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
  }
}

function Get-WarpStatusText {
  if (-not (Test-Path -LiteralPath $WarpCli)) { return 'warp-cli-missing' }
  return ((Invoke-WarpCliRaw @('status')).Output.Trim())
}

function Test-WarpConnected {
  return ((Get-WarpStatusText) -match '(?im)Status update:\s*Connected')
}

function Get-WarpMode {
  if (-not (Test-Path -LiteralPath $WarpCli)) { return 'unknown' }
  $settings = (Invoke-WarpCliRaw @('settings')).Output
  if ($settings -match '(?im)^\(user set\)\s*Mode:\s*([^\r\n]+)') { return $Matches[1].Trim() }
  if ($settings -match '(?im)^\(.*?\)\s*Mode:\s*([^\r\n]+)') { return $Matches[1].Trim() }
  return 'unknown'
}

function Invoke-WarpCli([string[]]$Arguments) {
  if (-not (Test-Path -LiteralPath $WarpCli)) { return $false }
  $result = Invoke-WarpCliRaw $Arguments
  if ($result.Code -ne 0) {
    Write-RouteLog ("warp-cli {0} failed (exit {1}): {2}" -f ($Arguments -join ' '), $result.Code, $result.Output.Trim())
    return $false
  }
  return $true
}

function Wait-WarpState([bool]$Connected, [int]$Seconds = 35) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  do {
    if ((Test-WarpConnected) -eq $Connected) { return $true }
    Start-Sleep -Milliseconds 500
  } while ((Get-Date) -lt $deadline)
  return ((Test-WarpConnected) -eq $Connected)
}

function Get-WgcfService {
  return Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
}

function Wait-WgcfState([string]$State, [int]$Seconds = 20) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  do {
    $svc = Get-WgcfService
    if ($svc -and $svc.Status.ToString() -eq $State) { return $true }
    if (-not $svc -and $State -eq 'Stopped') { return $true }
    Start-Sleep -Milliseconds 400
  } while ((Get-Date) -lt $deadline)
  $svc = Get-WgcfService
  return [bool]($svc -and $svc.Status.ToString() -eq $State)
}

function Invoke-EgressProbe {
  foreach ($family in @('-6', '-4')) {
    try {
      $lines = & curl.exe $family -sS --noproxy '*' --connect-timeout 5 --max-time 9 $ProbeUrl 2>&1
      $exitCode = $LASTEXITCODE
    } catch {
      continue
    }
    if ($exitCode -eq 0) {
      $body = (($lines | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | Out-String))
      $ip = ''
      $warp = ''
      if ($body -match '(?m)^ip=(.+)$') { $ip = $Matches[1].Trim() }
      if ($body -match '(?m)^warp=(.+)$') { $warp = $Matches[1].Trim() }
      if ($ip) { return [pscustomobject]@{ Ok = $true; Family = $family; Ip = $ip; Warp = $warp } }
    }
  }
  return [pscustomobject]@{ Ok = $false; Family = ''; Ip = ''; Warp = '' }
}
function Test-WgcfHealthy {
  $svc = Get-WgcfService
  if (-not $svc -or $svc.Status -ne 'Running') { return $false }
  # warp-cli in proxy/MASQUE mode can still report Connected while wgcf owns
  # the default route; only a full-tunnel WARP connection disqualifies wgcf.
  if ((Test-WarpConnected) -and ((Get-WarpMode) -match 'WarpWithDnsOverHttps|WarpWithDnsOverTls|TunnelOnly|^warp$')) { return $false }
  # A parked Proxy-mode client leaves the default route on the host, so the
  # direct probe below exits via the HOME address and would pass the checks
  # underneath as a fake "healthy wgcf". A parked client can never prove the
  # wgcf tunnel carries traffic - disqualify it here too.
  if ((Test-WarpConnected) -and ((Get-WarpMode) -match 'Proxy')) { return $false }
  $route = @(Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -eq 'wgcf-active' })
  if ($route.Count -eq 0) { return $false }
  $probe = Invoke-EgressProbe
  # The wgcf tunnel is a WARP registration over WireGuard: a healthy tunnel's
  # trace reports warp=on/plus. Home-IP egress reports warp=off and must never
  # count as wgcf health (that fake-positive parked the route in 'wgcf' for
  # half an hour on a network where WireGuard UDP is blocked outright).
  return [bool]($probe.Ok -and $probe.Family -eq '-6' -and $probe.Warp -ne 'off')
}

# Mirror of the engine's lane gate: the panel publishes the gateway's live
# request/stream counts to lane-state.json. A proactive WARP -> wgcf restore is
# otherwise a route flip under in-flight traffic; only proceed when the lane is
# idle. Unknown/stale state is NOT idle (conservative: keep WARP a bit longer).
function Test-LaneIdleSupervisor {
  try {
    if (Test-Path -LiteralPath $LaneStatePath) {
      $j = Get-Content -LiteralPath $LaneStatePath -Raw -ErrorAction Stop | ConvertFrom-Json
      $age = [DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$j.ts
      if ($age -ge 0 -and $age -le [int]$LaneStateFreshSec -and [bool]$j.ok) {
        return ([int]$j.requests -eq 0 -and [int]$j.streams -eq 0)
      }
    }
  } catch {}
  # The WARP Connection edition cannot read the gateway monitor, so it never
  # publishes lane-state.json. Its panel-state.json still proves no engine
  # command is running; use that as a conservative idle signal instead of
  # deferring every proactive restore forever when the main GUI is closed.
  try {
    $psPath = Join-Path $Root 'wgcf-accounts\panel-state.json'
    if (Test-Path -LiteralPath $psPath) {
      $p = Get-Content -LiteralPath $psPath -Raw -ErrorAction Stop | ConvertFrom-Json
      $age = [DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$p.ts
      if ($age -ge 0 -and $age -le 8 -and [string]$p.edition -eq 'warp' -and
          [string]$p.pending.state -eq 'idle') { return $true }
    }
  } catch {}
  return $false
}
# The panel requires two consecutive idle evaluations for a proactive swap;
# one fresh sample can be a lull between requests. Match that proof here so the
# supervisor cannot flip the wire under an in-flight stream.
$script:LaneIdleStreakSupervisor = 0
function Test-LaneIdleSupervisorStable {
  if (Test-LaneIdleSupervisor) {
    $script:LaneIdleStreakSupervisor++
    return ($script:LaneIdleStreakSupervisor -ge 2)
  }
  $script:LaneIdleStreakSupervisor = 0
  return $false
}
function Test-WarpHealthy {
  if (-not (Test-WarpConnected)) { return $false }
  $mode = Get-WarpMode
  if ($mode -notmatch 'WarpWithDnsOverHttps|WarpWithDnsOverTls|TunnelOnly|^warp$') { return $false }
  $probe = Invoke-EgressProbe
  return [bool]($probe.Ok -and $probe.Warp -eq 'on')
}

function Invoke-WarpProxyProbe {
  # Proxy-mode egress check: traffic only rides the tunnel when it is aimed at
  # the local SOCKS5 listener (default 127.0.0.1:40000). A direct trace from
  # this posture reports the HOME ip with warp=off - that is the design, not a
  # leak - so the lane can only be judged through the listener itself.
  $port = if ($env:OC_WARP_PROXY_PORT) { $env:OC_WARP_PROXY_PORT } else { '40000' }
  try {
    $lines = & curl.exe -sS -x ("socks5h://127.0.0.1:" + $port) --connect-timeout 5 --max-time 9 $ProbeUrl 2>&1
    $exitCode = $LASTEXITCODE
  } catch {
    return [pscustomobject]@{ Ok = $false; Ip = ''; Warp = '' }
  }
  if ($exitCode -ne 0) { return [pscustomobject]@{ Ok = $false; Ip = ''; Warp = '' } }
  $body = (($lines | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | Out-String))
  $ip = ''
  $warp = ''
  if ($body -match '(?m)^ip=(.+)$') { $ip = $Matches[1].Trim() }
  if ($body -match '(?m)^warp=(.+)$') { $warp = $Matches[1].Trim() }
  if ($ip) { return [pscustomobject]@{ Ok = $true; Ip = $ip; Warp = $warp } }
  return [pscustomobject]@{ Ok = $false; Ip = ''; Warp = '' }
}

function Test-WarpProxyLane {
  # Proxy posture health: client connected, mode Proxy, and the tunnel
  # actually carries :40000 traffic (warp=on via the SOCKS5 listener).
  if (-not (Test-WarpConnected)) { return $false }
  if ((Get-WarpMode) -notmatch 'Proxy') { return $false }
  $probe = Invoke-WarpProxyProbe
  return [bool]($probe.Ok -and $probe.Warp -eq 'on')
}

function Save-RouteState([string]$Mode, [int]$Failures = 0, [int64]$LastRecovery = 0) {
  $state = [ordered]@{
    mode = $Mode
    failures = $Failures
    last_recovery = $LastRecovery
    updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  }
  $tmp = $StatePath + '.tmp'
  $state | ConvertTo-Json -Compress | Set-Content -LiteralPath $tmp -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}

function Read-RouteState {
  if (Test-Path -LiteralPath $StatePath) {
    try { return (Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json) } catch {}
  }
  return [pscustomobject]@{ mode = 'unknown'; failures = 0; last_recovery = 0 }
}

function Test-FailoverAppOnly {
  $scopeFile = Join-Path $WgcfRoot 'lane-scope.json'
  $envScope = [string]$env:OC_LANE_SCOPE
  if ($envScope -ieq 'system') { return $false }
  if ($envScope -ieq 'app') { return $true }
  if (Test-Path -LiteralPath $scopeFile) {
    try {
      $saved = [string](Get-Content -LiteralPath $scopeFile -Raw | ConvertFrom-Json).scope
      if ($saved -ieq 'system') { return $false }
      if ($saved -ieq 'app') { return $true }
    } catch {}
  }
  return $true
}

function Set-WarpMode([string]$Mode) {
  if ($Mode -eq 'warp' -and (Test-FailoverAppOnly)) {
    Write-RouteLog 'app-only scope: full-tunnel WARP refused; using proxy mode'
    $Mode = 'proxy'
  }
  # The user can pin the client to DNS-only (HTTPS) while testing. The readback
  # is the only pin signal we have (warp-cli records the last setter, and this
  # supervisor never sets DnsOverHttps itself), so refuse every mode switch
  # while it is pinned instead of stomping the user's choice back to full
  # tunnel. Recovery keeps working the moment the pin is lifted.
  $currentMode = Get-WarpMode
  if ($currentMode -eq 'DnsOverHttps') {
    Write-RouteLog ("user pinned WARP mode to DNS-only (HTTPS); refusing '{0}' switch" -f $Mode)
    return $false
  }
  # The usque lane leaves CloudflareWARP Stopped. warp-cli cannot reach a
  # stopped daemon, so a stop/reboot after the lane leaves the supervisor's
  # fallback dead unless the service is brought back first.
  $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
  if ($svc -and $svc.Status -ne 'Running') {
    try { Start-Service -Name 'CloudflareWARP' -ErrorAction Stop }
    catch { Write-RouteLog 'could not start CloudflareWARP service'; return $false }
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
      $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
      if ($svc -and $svc.Status -eq 'Running') { break }
      Start-Sleep -Milliseconds 300
    }
    if (-not $svc -or $svc.Status -ne 'Running') {
      Write-RouteLog 'CloudflareWARP service did not start'
      return $false
    }
  }
  if (Test-WarpConnected) {
    if (-not (Invoke-WarpCli @('disconnect'))) { return $false }
    if (-not (Wait-WarpState $false 20)) { return $false }
  }
  return (Invoke-WarpCli @('mode', $Mode))
}

function Enable-WarpFallback {
  if (Test-FailoverAppOnly) {
    Write-RouteLog 'app-only scope: not uninstalling the wgcf tunnel for a system WARP fallback'
    return $false
  }
  if (-not (Enter-TunnelLock 20000)) {
    Write-RouteLog 'rotation owns the wgcf tunnel; not switching to WARP'
    return $false
  }
  try {
    Write-RouteLog 'transition: WGCF -> Cloudflare WARP full-tunnel'
    if (-not (Remove-WgcfTunnel)) { return $false }
    $routes = @(Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue |
      Where-Object { $_.InterfaceAlias -eq 'wgcf-active' })
    if ($routes.Count -gt 0) {
      Write-RouteLog 'WGCF default route still present; refusing overlapping tunnel start'
      return $false
    }
    if (-not (Set-WarpMode 'warp')) {
      Write-RouteLog 'could not set WARP full-tunnel mode'
      [void](Restore-WgcfTunnelFromState)
      return $false
    }
    if (-not (Invoke-WarpCli @('connect')) -or -not (Wait-WarpState $true 40)) {
      Write-RouteLog 'Cloudflare WARP did not reach Connected'
      try { Invoke-WarpCli @('disconnect') | Out-Null } catch {}
      Set-WarpMode 'proxy' | Out-Null
      [void](Restore-WgcfTunnelFromState)
      return $false
    }
    if (-not (Test-WarpHealthy)) {
      Write-RouteLog 'Cloudflare WARP connected but egress probe failed'
      Invoke-WarpCli @('disconnect') | Out-Null
      Set-WarpMode 'proxy' | Out-Null
      [void](Restore-WgcfTunnelFromState)
      return $false
    }
    Save-RouteState 'warp' 0 0
    Write-RouteLog 'fallback active: Cloudflare WARP full-tunnel verified'
    return $true
  } finally { Exit-TunnelLock }
}

function Restore-WarpFallbackAfterRecovery {
  Write-RouteLog 'WGCF recovery did not verify; restoring full-tunnel WARP'
  try {
    $svc = Get-WgcfService
    if ($svc -and $svc.Status -ne 'Stopped') {
      Stop-Service -Name $ServiceName -Force -ErrorAction Stop
    }
    if (-not (Wait-WgcfState 'Stopped' 20)) {
      Write-RouteLog 'WGCF did not stop before WARP recovery'
      return $false
    }
    if (-not (Set-WarpMode 'warp')) {
      Write-RouteLog 'could not set WARP full-tunnel mode during recovery'
      return $false
    }
    if (-not (Test-WarpConnected)) {
      if (-not (Invoke-WarpCli @('connect')) -or -not (Wait-WarpState $true 40)) {
        Write-RouteLog 'WARP did not reconnect during recovery'
        return $false
      }
    }
    if (Test-WarpHealthy) {
      Save-RouteState 'warp' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
      Write-RouteLog 'WARP fallback re-established after failed WGCF recovery'
      return $true
    }
    Write-RouteLog 'WARP reconnect completed but egress verification failed'
  } catch {
    Write-RouteLog ("WARP recovery exception: " + $_.Exception.Message)
  }
  Save-RouteState 'degraded' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
  Write-RouteLog 'route recovery degraded; supervisor will retry'
  return $false
}

function Restore-WgcfPrimary {
  if (Test-FailoverAppOnly) {
    Write-RouteLog 'app-only scope: not installing a system WireGuard wgcf tunnel'
    return $null
  }
  if (-not (Enter-TunnelLock 20000)) {
    Write-RouteLog 'rotation owns the wgcf tunnel; skipping primary restore'
    return $false
  }
  try {
    $st = Get-WgcfAccountState
    if (-not $st -or $st.Method -ne 'wireguard' -or -not (Test-WgcfAccountUsable $st.Active)) {
      # Rotation has not produced (or has since burned) a clean account. Keep
      # WARP healthy and push the recovery clock instead of resurrecting the
      # profile a failed test left on disk.
      if (-not (Test-WarpConnected)) {
        [void](Set-WarpMode 'warp')
        [void](Invoke-WarpCli @('connect'))
        [void](Wait-WarpState $true 40)
      }
      Save-RouteState 'warp' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
      if ($st -and $st.Active) {
        Write-RouteLog ("account {0} is dead or burned; staying on WARP" -f $st.Active)
      } else {
        Write-RouteLog 'no clean wgcf account recorded; staying on WARP'
      }
      return $false
    }

    # Proactive WARP -> wgcf restore: don't flip the route under in-flight
    # gateway traffic. If WARP is still healthy and the lane is busy, keep WARP
    # and try again next tick rather than cutting an open request/stream.
    if ((Test-WarpConnected) -and (Test-WarpHealthy) -and -not (Test-LaneIdleSupervisorStable)) {
      Write-RouteLog 'primary restore deferred: gateway lane not proven idle for two samples (WARP stays up)'
      # Push the recovery clock forward so the next attempt waits a full cycle
      # instead of deferring (and logging) every 15s pass. Returns $null (not
      # $false) so the recovery-clock caller can tell a deferral from a
      # verified failure and only the latter counts toward the churn streak.
      Save-RouteState 'warp' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
      return $null
    }
    Write-RouteLog 'transition: Cloudflare WARP -> WGCF primary'
    if (Test-WarpConnected) {
      if (-not (Invoke-WarpCli @('disconnect')) -or -not (Wait-WarpState $false 20)) {
        Write-RouteLog 'could not disconnect WARP before WGCF recovery'
        return (Restore-WarpFallbackAfterRecovery)
      }
    }
    if (-not (Invoke-WarpCli @('mode', 'proxy'))) {
      Write-RouteLog 'could not restore WARP local-proxy mode'
      return (Restore-WarpFallbackAfterRecovery)
    }
    # The WFP filter blocks WireGuard UDP peers even while warp-cli reports
    # Disconnected. Stop the service before installing the account tunnel;
    # Restore-WarpFallbackAfterRecovery -> Set-WarpMode starts it again.
    $warpSvc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
    if ($warpSvc -and $warpSvc.Status -ne 'Stopped') {
      try { Stop-Service -Name 'CloudflareWARP' -Force -ErrorAction Stop }
      catch {
        Write-RouteLog 'could not stop CloudflareWARP before WGCF recovery'
        return (Restore-WarpFallbackAfterRecovery)
      }
      $svcDeadline = (Get-Date).AddSeconds(20)
      while ((Get-Date) -lt $svcDeadline) {
        $warpSvc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
        if (-not $warpSvc -or $warpSvc.Status -eq 'Stopped') { break }
        Start-Sleep -Milliseconds 300
      }
      if ($warpSvc -and $warpSvc.Status -ne 'Stopped') {
        Write-RouteLog 'CloudflareWARP did not stop before WGCF recovery'
        return (Restore-WarpFallbackAfterRecovery)
      }
    }
    if (-not (Restore-WgcfTunnelFromState)) {
      return (Restore-WarpFallbackAfterRecovery)
    }
    for ($i = 1; $i -le 10; $i++) {
      try {
        if (Test-WgcfHealthy) {
          Save-RouteState 'wgcf' 0 0
          Write-RouteLog 'primary restored: WGCF egress verified'
          $script:WgcfRestoreFails = 0
          return $true
        }
      } catch {
        Write-RouteLog ("WGCF egress probe transient error (" + $i + "/10): " + $_.Exception.Message)
      }
      Start-Sleep -Seconds 2
    }
    return (Restore-WarpFallbackAfterRecovery)
  } catch {
    Write-RouteLog ("WGCF restore exception: " + $_.Exception.Message)
    return (Restore-WarpFallbackAfterRecovery)
  } finally { Exit-TunnelLock }
}
function Get-CurrentRouteSummary {
  $svc = Get-WgcfService
  $warpConnected = Test-WarpConnected
  $mode = Get-WarpMode
  $probe = Invoke-EgressProbe
  return [pscustomobject]@{
    WgcfService = if ($svc) { $svc.Status.ToString() } else { 'Missing' }
    WarpConnected = $warpConnected
    WarpMode = $mode
    EgressOk = $probe.Ok
    EgressIp = $probe.Ip
    EgressFamily = $probe.Family
  }
}

if ($Once) {
  Get-CurrentRouteSummary | Format-List
  exit 0
}

if (-not (Test-Admin)) {
  Write-RouteLog 'ERROR: supervisor needs the existing elevated OpenCode Unlimited logon task'
  exit 5
}
if (-not (Test-Path -LiteralPath $WarpCli)) {
  Write-RouteLog ("ERROR: warp-cli missing at " + $WarpCli)
  exit 6
}

try {
  $script:Mutex = [Threading.Mutex]::new($false, 'Global\OCUnlimitedWarpFailover')
  if (-not $script:Mutex.WaitOne(0)) {
    Write-RouteLog 'another supervisor instance is already running'
    exit 0
  }
} catch {
  Write-RouteLog ("ERROR: supervisor mutex: " + $_.Exception.Message)
  exit 7
}

# WARP Proxy posture cannot fail over to wgcf (WireGuard UDP is dead here), so
# key rotation is its only repair lever. Without a breaker a box with no egress
# rotates keys every few ticks forever. Cap it at MaxPerWindow per hour, durable
# across supervisor restarts, and clear it the moment the lane comes back.
$script:ProxyRotationPath = Join-Path $Root 'warp-failover-proxy-rotations.json'
$script:ProxyRotationWindowSec = 3600
$script:ProxyRotationMax = 3

function Get-ProxyFixupBreaker {
  param(
    [int[]]$AttemptTimes = @(),
    [int]$Now = 0,
    [int]$WindowSec = 3600,
    [int]$MaxPerWindow = 3
  )
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $recent = @($AttemptTimes | Where-Object { ($_ + $WindowSec) -gt $Now })
  return ($recent.Count -ge $MaxPerWindow)
}

function Get-ProxyRotationTimes {
  try {
    if (Test-Path -LiteralPath $script:ProxyRotationPath) {
      $j = Get-Content -LiteralPath $script:ProxyRotationPath -Raw -ErrorAction Stop | ConvertFrom-Json
      return @(@($j.times) | ForEach-Object { [int]$_ })
    }
  } catch {}
  return @()
}

function Add-ProxyRotationTime {
  $cut = [DateTimeOffset]::Now.ToUnixTimeSeconds() - $script:ProxyRotationWindowSec
  $keep = @(Get-ProxyRotationTimes | Where-Object { $_ -gt $cut })
  $keep += [DateTimeOffset]::Now.ToUnixTimeSeconds()
  try {
    [IO.File]::WriteAllText($script:ProxyRotationPath, (@{ times = $keep } | ConvertTo-Json -Compress))
  } catch {}
}

function Clear-ProxyRotationTimes {
  Remove-Item -LiteralPath $script:ProxyRotationPath -Force -ErrorAction SilentlyContinue
}

try {
  $state = Read-RouteState
  $failures = [int]$state.failures
  $lastRecovery = [int64]$state.last_recovery
  $script:ProxyFixups = 0

  if ($ForceFallbackTest) {
    Remove-Item -LiteralPath (Join-Path $Root 'warp-failover-test.request') -Force -ErrorAction SilentlyContinue
    Write-RouteLog 'SELFTEST: forcing one WGCF -> WARP -> WGCF transition cycle'
    if (Enable-WarpFallback) {
      Start-Sleep -Seconds 6
      if (Restore-WgcfPrimary) {
        Write-RouteLog 'SELFTEST PASS: both tunnel transitions verified'
      } else {
        Write-RouteLog 'SELFTEST WARNING: WGCF restore failed; fallback recovery path was attempted'
      }
    } else {
      Write-RouteLog 'SELFTEST FAIL: WARP fallback transition failed'
    }
  }

  while ($true) {
    # Lane-independent: keep the model router sidecar alive. Throttled to one
    # child per minute, so a healthy router costs the supervisor nothing.
    if (-not $script:RouterWatchAt -or ((Get-Date) - $script:RouterWatchAt).TotalSeconds -ge 60) {
      $script:RouterWatchAt = Get-Date
      Invoke-RouterWatchChild
    }

    # Rotation holds the cross-process lock while it swaps accounts. Flipping
    # to WARP during that window is what caused the old thrash.
    if (Test-RotationBusy) {
      if (-not $script:RotationLogAt -or ((Get-Date) - $script:RotationLogAt).TotalSeconds -ge 60) {
        Write-RouteLog 'rotation is active; route supervisor holding off'
        $script:RotationLogAt = Get-Date
      }
      Start-Sleep -Seconds $PollSeconds
      continue
    }
    $script:RotationLogAt = $null

    if (Test-DisconnectHold) {
      if (-not $script:DisconnectHoldLogAt -or ((Get-Date) - $script:DisconnectHoldLogAt).TotalSeconds -ge 60) {
        Write-RouteLog 'disconnect hold active; route supervisor staying down'
        $script:DisconnectHoldLogAt = Get-Date
      }
      Start-Sleep -Seconds $PollSeconds
      continue
    }
    $script:DisconnectHoldLogAt = $null

    # Explicit wgcf handoff: CloudflareWARP was deliberately stopped so its WFP
    # filter cannot block the WireGuard peers. Do not reconnect behind it.
    if (Test-WgcfLaneActive) {
      if (-not $script:WgcfLaneLogAt -or ((Get-Date) - $script:WgcfLaneLogAt).TotalSeconds -ge 300) {
        Write-RouteLog 'wgcf lane active; route supervisor leaving WARP stopped'
        $script:WgcfLaneLogAt = Get-Date
      }
      Start-Sleep -Seconds $PollSeconds
      continue
    }
    $script:WgcfLaneLogAt = $null

    # usque MASQUE lane: it only works with CloudflareWARP stopped, so reconnect
    # here would restore the WFP filter and kill every exit. Hold until it ends.
    if (Test-UsqueLaneActive) {
      $script:UsqueWasActive = $true
      $script:UsqueAutoAt = $null
      if (-not $script:UsqueLogAt -or ((Get-Date) - $script:UsqueLogAt).TotalSeconds -ge 300) {
        Write-RouteLog 'usque lane active; route supervisor leaving WARP stopped'
        $script:UsqueLogAt = Get-Date
        # Revive dead exits and refresh one /64 per rotation window. Runs as a
        # child so the poll loop keeps its own 300s cadence and never blocks on
        # a slow registration.
        [void](Invoke-UsqueMaintainChild)
      }
      Start-Sleep -Seconds $PollSeconds
      continue
    }
    $script:UsqueLogAt = $null

    if ($script:UsqueWasActive) {
      $script:UsqueWasActive = $false
      Write-RouteLog 'usque lane went down; auto mode will rebuild it'
    }

    # Sticky lane: while the marker says auto and no exit is alive, let
    # usque-auto rebuild it. The child carries its own cooldown, so a network
    # that cannot host the lane cannot turn this into a restart loop.
    if (Test-UsqueAutoWanted) {
      if (-not $script:UsqueAutoAt -or ((Get-Date) - $script:UsqueAutoAt).TotalSeconds -ge 300) {
        $script:UsqueAutoAt = Get-Date
        [void](Invoke-UsqueAutoChild)
        # The rebuild restarts the gateway on new proxies; re-evaluate next tick
        # instead of reading a half-changed WARP/proxy state now.
        Start-Sleep -Seconds 1
        continue
      }
    }

    $warpConnected = Test-WarpConnected
    $warpMode = Get-WarpMode
    $svc = Get-WgcfService
    $route = Read-RouteState

    # Mode string is client-version dependent: older builds report "Proxy",
    # current builds report "WarpProxy on port 40000". Match the substring.
    if ($warpConnected -and $warpMode -match 'Proxy') {
      # v1.13.16 warp-proxy posture: the client parks in SOCKS5 proxy mode and
      # ONLY traffic aimed at 127.0.0.1:40000 rides the tunnel (the engine's
      # egress entry). The wgcf/full-tunnel ladders below must never fire from
      # here: WireGuard UDP is structurally dead on this network, and
      # Restore-WgcfPrimary parks in exactly this mode, so "restoring" would
      # fight the posture instead of fixing it.
      if (Test-WarpProxyLane) {
        if ($script:ProxyFixups) {
          Write-RouteLog 'WARP proxy lane recovered'
          $script:ProxyFixups = 0
        }
        Clear-ProxyRotationTimes
        Save-RouteState 'warp-proxy' 0 0
      } else {
        $script:ProxyFixups = ([int]$script:ProxyFixups) + 1
        Write-RouteLog ("WARP proxy lane unhealthy via 127.0.0.1:40000 (strike {0})" -f $script:ProxyFixups)
        switch ($script:ProxyFixups) {
          1 { [void](Invoke-WarpCli @('connect')) }
          2 {
            [void](Invoke-WarpCli @('disconnect'))
            Start-Sleep -Seconds 2
            [void](Invoke-WarpCli @('connect'))
          }
          default {
            # Escalate once per streak: re-roll the tunnel key-pair (fresh /64)
            # while keeping the registration - registration churn is
            # warp-reset's job and stays capped there. The hourly breaker stops
            # a box with no egress from rotating keys all night.
            $recentRotations = @(Get-ProxyRotationTimes)
            if (Get-ProxyFixupBreaker -AttemptTimes $recentRotations -WindowSec $script:ProxyRotationWindowSec -MaxPerWindow $script:ProxyRotationMax) {
              Write-RouteLog 'WARP proxy breaker: 3 key rotations in the last hour; pausing churn until the window clears'
              Save-RouteState 'warp-proxy-degraded' $script:ProxyFixups 0
            } else {
              [void](Invoke-WarpCli @('tunnel', 'rotate-keys'))
              Add-ProxyRotationTime
              Start-Sleep -Seconds 2
              [void](Invoke-WarpCli @('connect'))
              $script:ProxyFixups = 0
            }
          }
        }
        if ((Wait-WarpState $true 30) -and (Test-WarpProxyLane)) {
          $script:ProxyFixups = 0
          Save-RouteState 'warp-proxy' 0 0
        } else {
          Save-RouteState 'warp-proxy-degraded' $script:ProxyFixups 0
        }
      }
    } elseif ($warpConnected -and $warpMode -match 'WarpWithDnsOverHttps|WarpWithDnsOverTls|TunnelOnly|^warp$') {
      if (Test-WarpHealthy) {
        $lastRecovery = [int64]$route.last_recovery
        $nowSec = [DateTimeOffset]::Now.ToUnixTimeSeconds()
        if ($script:WgcfRestoreFails -ge 3) {
          # Repeated verified-failed restores: stop churning the route every
          # cycle. Clear the clock (no more attempts) until WARP itself
          # degrades or the supervisor restarts.
          if ($lastRecovery -gt 0) { Save-RouteState 'warp' 0 0 }
        } elseif ($lastRecovery -le 0) {
          # Start the recovery clock once and persist it; otherwise it resets
          # to "now" every loop and recovery can never fire.
          Save-RouteState 'warp' 0 $nowSec
        } elseif (($nowSec - $lastRecovery) -ge $RecoverySeconds) {
          # $null = deferred (lane busy, no attempt made); $false = attempted
          # and failed to verify. Only real failures feed the churn streak.
          $restore = Restore-WgcfPrimary
          if ($restore) { $script:WgcfRestoreFails = 0 }
          elseif ($null -ne $restore) { $script:WgcfRestoreFails++ }
        }
      } else {
        Write-RouteLog 'WARP fallback is connected but its egress probe failed; retrying'
        [void](Restore-WgcfPrimary)
      }
    } elseif ([string]$route.mode -eq 'warp') {
      # Rotation or a startup resume may have just put a healthy wgcf account on
      # the wire while we were still committed to WARP. Adopt it instead of
      # reconnecting WARP over its route, which would silently kill the fresh
      # tunnel and make the resume pointless.
      if ($svc -and $svc.Status -eq 'Running' -and (Test-WgcfHealthy)) {
        Write-RouteLog 'fresh WGCF tunnel is healthy; adopting it instead of WARP'
        $failures = 0
        Save-RouteState 'wgcf' 0 0
      } elseif (-not (Test-WarpConnected)) {
        # We already committed to WARP and it actually dropped: reconnect. Do
        # not read the stopped wgcf service as a new failure and re-run the
        # flip while WARP is still up and serving.
        Write-RouteLog 'WARP fallback dropped; reconnecting'
        [void](Set-WarpMode 'warp')
        [void](Invoke-WarpCli @('connect'))
        if ((Wait-WarpState $true 40) -and (Test-WarpHealthy)) {
          Save-RouteState 'warp' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
        } else {
          Save-RouteState 'degraded' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds())
        }
      } else {
        # Connected but the parked mode drifted away from full-tunnel (e.g. a
        # DNS-only pin): re-assert the mode once instead of churning it every
        # pass.
        Write-RouteLog 'WARP fallback connected in a drifted mode; re-asserting full-tunnel'
        [void](Set-WarpMode 'warp')
        if (Test-WarpHealthy) { Save-RouteState 'warp' 0 ([int64]$route.last_recovery) }
        else { Save-RouteState 'degraded' 0 ([DateTimeOffset]::Now.ToUnixTimeSeconds()) }
      }
    } else {
      if (Test-WgcfHealthy) {
        if ($failures -gt 0) { Write-RouteLog 'WGCF egress recovered'; $failures = 0 }
        Save-RouteState 'wgcf' 0 0
      } else {
        $failures++
        Write-RouteLog ("WGCF egress probe failed ({0}/{1})" -f $failures, $FailureThreshold)
        if ($failures -ge $FailureThreshold) {
          if (Enable-WarpFallback) { $failures = 0 }
          else { Save-RouteState 'degraded' $failures 0 }
        } else {
          Save-RouteState 'wgcf-degraded' $failures 0
        }
      }
    }

    Start-Sleep -Seconds $PollSeconds
  }
} catch {
  Write-RouteLog ("FATAL: " + $_.Exception.ToString())
  exit 8
} finally {
  if ($script:Mutex) {
    try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch {}
  }
}