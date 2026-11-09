<#
  gateway-ha.ps1 - keep the OpenCode Unlimited gateway serving.

  Watches the primary /healthz. When it stays down, it promotes the cold
  standby (standby\config.json, same API port) so the TUI keeps working.
  While the standby serves, it collects a diagnosis of the primary and runs
  only safe repairs (config restore, doctor --fix, models-sync). It never
  stops or restarts the serving instance.

  Opt-in handback (-AutoHandback) stops the standby and tries the primary
  again, rolling back to the standby if the primary does not come up.

  Run once:   powershell -File gateway-ha.ps1 -Once
  Daemon:     powershell -File gateway-ha.ps1
  Install:    standby.ps1 install-ha
#>
[CmdletBinding()]
param(
  [switch]$Once,
  [int]$IntervalSec = 15,
  [int]$FailureThreshold = 3,
  [int]$StartupGraceSec = 240,
  [int]$PrimaryPort = 8080,
  [int]$StandbyPort = 8080,
  [switch]$NoRepair,
  [switch]$AutoHandback,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$StandbyDir = Join-Path $Root 'standby'
$StandbyScript = Join-Path $Root 'standby.ps1'
$Mgr = Join-Path $Root 'oc2api.ps1'
$PrimaryPidFile = Join-Path $Root 'oc2api.pid'
$StandbyPidFile = Join-Path $StandbyDir 'oc2api.pid'
$HaStateFile = Join-Path $StandbyDir 'ha-state.json'
$HaLog = Join-Path $StandbyDir 'ha.log'
$DiagDir = Join-Path $StandbyDir 'diagnosis'
$LastGoodConfig = Join-Path $StandbyDir 'primary-config.lastgood.json'

function Write-HaLog([string]$Message) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
  try {
    New-Item -ItemType Directory -Path $StandbyDir -Force | Out-Null
    if ((Test-Path -LiteralPath $HaLog) -and (Get-Item -LiteralPath $HaLog).Length -gt 1048576) {
      Move-Item -LiteralPath $HaLog -Destination ($HaLog + '.1') -Force
    }
    Add-Content -LiteralPath $HaLog -Value $line -Encoding UTF8
  } catch {}
  if (-not $Once) { Write-Host $line }
}

function Get-Healthz([int]$Port) {
  $raw = ''
  try {
    $raw = (& curl.exe -s --noproxy '*' --max-time 5 "http://127.0.0.1:$Port/healthz" 2>$null | Out-String)
  } catch {}
  $ready = [bool]($raw -and ($raw -match '"ready"\s*:\s*true'))
  $text = if ($raw) { $raw.Trim() } else { '' }
  return [pscustomobject]@{ Ok = [bool]$raw; Ready = $ready; Raw = $text }
}

function Get-PidFromFile([string]$Path, [string]$Name) {
  if (-not (Test-Path -LiteralPath $Path)) { return 0 }
  $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
  $text = if ($null -ne $raw) { $raw.Trim() } else { '' }
  if ($text -notmatch '^\d+$') { return 0 }
  $proc = Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue
  if (-not $proc -or $proc.ProcessName -ne $Name) { return 0 }
  return [int]$text
}

function Get-PortOwner([int]$Port) {
  try {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop | Select-Object -First 1
    if ($c) { return [int]$c.OwningProcess }
  } catch {}
  return 0
}

function Test-StandbyServing {
  $p = Get-PidFromFile $StandbyPidFile 'opencode2api'
  if (-not $p) { return $false }
  return ((Get-PortOwner $StandbyPort) -eq $p)
}

# A young primary process may still be registering WARP. Treat it as starting,
# not dead, so the standby does not steal the port during boot.
function Test-PrimaryStarting {
  $p = Get-PidFromFile $PrimaryPidFile 'opencode2api'
  if (-not $p) { return $false }
  try {
    $age = ((Get-Date) - (Get-Process -Id $p -ErrorAction Stop).StartTime).TotalSeconds
    return ($age -ge 0 -and $age -lt 300)
  } catch {
    return $false
  }
}

# Child output goes to temp FILES, never a pipe. The gateway spawned by the
# child inherits the child's stdout handle; if that handle is a pipe, the
# caller waits for the gateway to exit instead of the child. Files avoid that.
function Invoke-Child([string]$Script, [string[]]$Arguments, [int]$TimeoutSec) {
  $outFile = [IO.Path]::GetTempFileName()
  $errFile = [IO.Path]::GetTempFileName()
  try {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
    foreach ($a in $Arguments) { $argList += [string]$a }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WorkingDirectory $Root `
      -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { $p.Kill() } catch {}
      return [pscustomobject]@{ Code = -1; Out = 'timeout'; Err = '' }
    }
    $o = if (Test-Path -LiteralPath $outFile) { (Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue) } else { '' }
    $e = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) } else { '' }
    return [pscustomobject]@{ Code = [int]$p.ExitCode; Out = [string]$o; Err = [string]$e }
  } catch {
    return [pscustomobject]@{ Code = -1; Out = ''; Err = $_.Exception.Message }
  } finally {
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
  }
}

function Invoke-Standby([string[]]$Arguments) {
  $r = Invoke-Child $StandbyScript $Arguments 180
  foreach ($line in (($r.Out + "`n" + $r.Err) -split "`r?`n")) {
    if ($line.Trim()) { Write-HaLog ("standby: " + $line.Trim()) }
  }
  return [int]$r.Code
}

function Invoke-Mgr([string[]]$Arguments, [int]$TimeoutSec = 150) {
  return (Invoke-Child $Mgr $Arguments $TimeoutSec)
}

function Test-JsonFile([string]$Path) {
  try { [void](Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json); return $true } catch { return $false }
}

function Save-HaState([string]$Mode, [string]$Detail) {
  $o = [ordered]@{
    mode = $Mode
    detail = $Detail
    primaryPort = $PrimaryPort
    standbyPort = $StandbyPort
    standbyPid = (Get-PidFromFile $StandbyPidFile 'opencode2api')
    updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  }
  try {
    New-Item -ItemType Directory -Path $StandbyDir -Force | Out-Null
    ($o | ConvertTo-Json) | Set-Content -LiteralPath $HaStateFile -Encoding UTF8
  } catch {}
}

function Write-Diagnosis([string]$Reason) {
  try {
    New-Item -ItemType Directory -Path $DiagDir -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $path = Join-Path $DiagDir ("primary-$stamp.txt")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("oc-unlimited primary diagnosis")
    [void]$sb.AppendLine("generated: $(Get-Date -Format 'o')")
    [void]$sb.AppendLine("reason:    $Reason")
    [void]$sb.AppendLine("root:      $Root")
    [void]$sb.AppendLine("")
    $pp = Get-PidFromFile $PrimaryPidFile 'opencode2api'
    [void]$sb.AppendLine("primary pid file : $(if ($pp) { $pp } else { 'none/dead' })")
    $owner = Get-PortOwner $PrimaryPort
    [void]$sb.AppendLine("port $PrimaryPort owner: $(if ($owner) { $owner } else { 'none' })")
    $ph = Get-Healthz $PrimaryPort
    [void]$sb.AppendLine("primary healthz  : ok=$($ph.Ok) ready=$($ph.Ready)")
    if ($ph.Raw) { [void]$sb.AppendLine("  raw: $($ph.Raw)") }
    try {
      $svc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction Stop
      [void]$sb.AppendLine("wgcf tunnel      : $($svc.Status)")
    } catch { [void]$sb.AppendLine('wgcf tunnel      : missing') }
    $warpCli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
    if (Test-Path -LiteralPath $warpCli) {
      try {
        $ws = (& $warpCli --accept-tos status 2>&1 | Out-String).Trim()
        [void]$sb.AppendLine("warp-cli         : $ws")
      } catch { [void]$sb.AppendLine('warp-cli         : probe failed') }
    }
    [void]$sb.AppendLine("config.json valid: $(Test-JsonFile (Join-Path $Root 'config.json'))")
    try {
      $d = Get-PSDrive -Name ([IO.Path]::GetPathRoot($Root).TrimEnd(':\')) -ErrorAction SilentlyContinue
      if ($d) { [void]$sb.AppendLine("disk free (GB)   : $([math]::Round($d.Free / 1GB, 1))") }
    } catch {}
    foreach ($lf in @((Join-Path $Root 'oc2api.log'), (Join-Path $Root 'oc2api.log.err'), $HaLog)) {
      if (Test-Path -LiteralPath $lf) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- $lf (tail 25) ---")
        Get-Content -LiteralPath $lf -Tail 25 -ErrorAction SilentlyContinue | ForEach-Object { [void]$sb.AppendLine($_) }
      }
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("--- processes ---")
    Get-Process opencode2api -ErrorAction SilentlyContinue | ForEach-Object {
      [void]$sb.AppendLine("opencode2api PID $($_.Id) started $($_.StartTime)")
    }
    [IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item -LiteralPath $path -Destination (Join-Path $StandbyDir 'last-diagnosis.txt') -Force -ErrorAction SilentlyContinue
    Write-HaLog "diagnosis written: $path"
    return $path
  } catch {
    Write-HaLog ("diagnosis failed: " + $_.Exception.Message)
    return ''
  }
}

function Test-PrimaryStartable {
  # Probe the primary on throwaway ports before stopping the standby. Safe
  # only when the gateway owns no WARP pool: a second WARP stack would fight
  # the live route.
  try {
    $liveConfig = Join-Path $Root 'config.json'
    if (-not (Test-JsonFile $liveConfig)) { return $false }
    $cfg = Get-Content -LiteralPath $liveConfig -Raw | ConvertFrom-Json
    if ($cfg.warp -and $cfg.warp.enabled) { Write-HaLog 'startability probe skipped: gateway WARP is enabled'; return $false }
    $exe = Join-Path $Root 'opencode2api_v1.4.7_windows_amd64\opencode2api.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Write-HaLog 'startability probe skipped: binary missing'; return $false }
    $out = Join-Path $env:TEMP ('ocu-probe-' + [guid]::NewGuid().ToString('N') + '.log')
    $err = Join-Path $env:TEMP ('ocu-probe-' + [guid]::NewGuid().ToString('N') + '.err')
    $p = Start-Process -FilePath $exe -ArgumentList @(
        '-config', $liveConfig,
        '-listen', '127.0.0.1:8095',
        '-web-listen', '127.0.0.1:8096'
      ) -WorkingDirectory $Root -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $out -RedirectStandardError $err
    $ok = $false
    $deadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $deadline) {
      $h = Get-Healthz 8095
      if ($h.Ready) { $ok = $true; break }
      if ($p.HasExited) { break }
      Start-Sleep -Milliseconds 700
    }
    try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch {}
    try { $p.WaitForExit(5000) | Out-Null } catch {}
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    Write-HaLog "startability probe: $ok"
    return $ok
  } catch {
    Write-HaLog ('startability probe failed: ' + $_.Exception.Message)
    return $false
  }
}

function Repair-Primary {
  if ($NoRepair) { return }
  $liveConfig = Join-Path $Root 'config.json'
  if (-not (Test-JsonFile $liveConfig)) {
    if (Test-Path -LiteralPath $LastGoodConfig) {
      Copy-Item -LiteralPath $LastGoodConfig -Destination $liveConfig -Force
      Write-HaLog 'primary config.json was invalid; restored the last-good snapshot'
    } else {
      Write-HaLog 'primary config.json is invalid and no snapshot exists'
    }
  }
  $r = Invoke-Mgr @('doctor', '--fix')
  Write-HaLog ("repair: doctor --fix exit {0}" -f $r.Code)
  if ($r.Out) { foreach ($l in ($r.Out -split "`r?`n" | Where-Object { $_ -match '\[FAIL\]|\[WARN\]|\[PASS\]' } | Select-Object -Last 6)) { Write-HaLog ("  " + $l) } }
  $m = Invoke-Mgr @('models-sync') 90
  Write-HaLog ("repair: models-sync exit {0}" -f $m.Code)
}

function Start-Primary {
  $r = Invoke-Mgr @('start') 150
  Write-HaLog ("primary start exit {0}" -f $r.Code)
  return ($r.Code -eq 0)
}

function Invoke-Mutex {
  try {
    $created = $false
    $m = New-Object System.Threading.Mutex($true, 'Local\OpenCodeUnlimited_HA', [ref]$created)
    if (-not $created) {
      $m.Dispose()
      return $null
    }
    return $m
  } catch {
    return $null
  }
}

$mutex = $null
if (-not $Once) {
  $mutex = Invoke-Mutex
  if (-not $mutex) {
    Write-HaLog 'another HA supervisor is already running'
    exit 0
  }
}

$failures = 0
$standbyFailures = 0
$lastRepair = 0
$lastHandback = 0
$startedAt = Get-Date

try {
  while ($true) {
    try {
      $inGrace = ((Get-Date) - $startedAt).TotalSeconds -lt $StartupGraceSec
      $serving = Test-StandbyServing
      $ph = Get-Healthz $PrimaryPort
      $mode = 'primary'
      $detail = ''

      if ($serving) {
        $sh = Get-Healthz $StandbyPort
        if ($sh.Ready) {
          $standbyFailures = 0
          $mode = 'standby'
          $detail = 'standby is serving'
        } else {
          $standbyFailures++
          $mode = 'standby-degraded'
          $detail = "standby health failed $standbyFailures/$FailureThreshold"
          if ($standbyFailures -ge $FailureThreshold) {
            [void](Write-Diagnosis 'standby stopped answering /healthz')
            if ((Invoke-Standby @('stop')) -eq 0) { [void](Invoke-Standby @('start', '-Port', "$StandbyPort")) }
            $standbyFailures = 0
          }
        }
        $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
        if (-not $NoRepair -and ($now - $lastRepair) -ge 300) {
          Repair-Primary
          $lastRepair = $now
        }
        if ($AutoHandback -and $sh.Ready -and -not $inGrace -and ($now - $lastHandback) -ge 600 -and
            (Test-JsonFile (Join-Path $Root 'config.json')) -and (Test-Path -LiteralPath (Join-Path $Root 'oc2api.ps1')) -and
            (Test-PrimaryStartable)) {
          $lastHandback = $now
          Write-HaLog 'handback: stopping standby and retrying the primary'
          [void](Invoke-Standby @('stop'))
          if (Start-Primary) {
            $nh = Get-Healthz $PrimaryPort
            if ($nh.Ready) {
              $mode = 'primary'
              $detail = 'handback ok'
              Write-HaLog 'handback: primary is serving again'
            } else {
              Write-HaLog 'handback: primary did not become ready; restoring standby'
              [void](Invoke-Standby @('start', '-Port', "$StandbyPort"))
              $mode = 'standby'
              $detail = 'handback rolled back'
            }
          } else {
            Write-HaLog 'handback: primary start failed; restoring standby'
            [void](Invoke-Standby @('start', '-Port', "$StandbyPort"))
            $mode = 'standby'
            $detail = 'handback rolled back'
          }
        }
      } elseif ($ph.Ready) {
        $failures = 0
        $mode = 'primary'
        $detail = 'primary is serving'
        if (Get-PidFromFile $StandbyPidFile 'opencode2api') {
          Write-HaLog 'primary is healthy but a standby is still running; stopping it'
          [void](Invoke-Standby @('stop'))
        }
      } elseif ($inGrace -or (Test-PrimaryStarting)) {
        $mode = 'primary-starting'
        $detail = 'primary is warming up'
        $failures = 0
      } else {
        $failures++
        $mode = 'primary-degraded'
        $detail = "primary health failed $failures/$FailureThreshold"
        if ($failures -ge $FailureThreshold) {
          [void](Write-Diagnosis 'primary /healthz stayed down')
          $code = Invoke-Standby @('start', '-Port', "$StandbyPort")
          if ($code -eq 0) {
            $mode = 'standby'
            $detail = 'promoted standby'
            $failures = 0
            Write-HaLog 'primary down: standby promoted'
            if (-not $NoRepair) { Repair-Primary; $lastRepair = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
          } else {
            $mode = 'degraded'
            $detail = 'standby failed to start'
            Write-HaLog 'primary down and standby failed to start'
          }
        }
      }

      Save-HaState $mode $detail
      if ($Once) {
        if ($Json) {
          [pscustomobject]@{ mode = $mode; detail = $detail; primaryPort = $PrimaryPort; standbyPort = $StandbyPort } | ConvertTo-Json -Compress
        } else {
          Write-Host ("HA: {0} - {1}" -f $mode, $detail)
        }
        break
      }
    } catch {
      Write-HaLog ("loop error: " + $_.Exception.ToString())
      if ($Once) { throw }
    }
    Start-Sleep -Seconds $IntervalSec
  }
} finally {
  if ($mutex) {
    try { $mutex.ReleaseMutex() } catch {}
    try { $mutex.Dispose() } catch {}
  }
}
exit 0
