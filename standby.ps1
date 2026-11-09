<#
  standby.ps1 - cold standby gateway for oc-unlimited.

  The standby is a pinned, independent install rooted at .\standby:
    - its own config.json (API port is the same as the primary on purpose)
    - its own pinned oc2api.ps1 and models.txt (never touched by safe-patch)
    - its own pid/log/state
    - junctions to the gateway binary, wgcf.exe, and the shared account pool

  It binds the API port only when the primary is down, so the TUI keeps its
  baseURL and no config change is needed. One gateway runs at a time.

  Commands:
    snapshot      create/refresh the pinned standby install
    start         start the standby (default 8080; -Port for a test instance)
    stop          stop the standby
    status        human status, or -Json
    health        exit 0 when /healthz is ready
    rotate ...    run the pinned oc2api.ps1 (fresh|wgcf-fresh|autoscale|...)
    install-ha    register the Limited logon task for gateway-ha.ps1
    uninstall-ha  remove that task
#>
[CmdletBinding()]
param(
  [ValidateSet('snapshot', 'start', 'stop', 'status', 'health', 'rotate', 'install-ha', 'uninstall-ha')]
  [string]$Action = 'status',
  [int]$Port = 8080,
  [int]$WebPort = 8091,
  [switch]$Json,
  [Parameter(ValueFromRemainingArguments = $false)]
  [string[]]$RotateArgs = @()
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Dir = Join-Path $Root 'standby'
$ConfigFile = Join-Path $Dir 'config.json'
$PinnedMgr = Join-Path $Dir 'oc2api.ps1'
$PinnedModels = Join-Path $Dir 'models.txt'
$LastGoodConfig = Join-Path $Dir 'primary-config.lastgood.json'
$ExeLink = Join-Path $Dir 'opencode2api_v1.4.7_windows_amd64'
$WgcfLink = Join-Path $Dir 'wgcf'
$AccountsLink = Join-Path $Dir 'wgcf-accounts'
$PidFile = Join-Path $Dir 'oc2api.pid'
$Log = Join-Path $Dir 'oc2api.log'
$Err = Join-Path $Dir 'oc2api.log.err'
$StateFile = Join-Path $Dir 'standby-state.json'
$CtlLog = Join-Path $Dir 'standby-control.log'
$TaskName = 'OpenCode Unlimited HA'

function Write-Ctl([string]$Message) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
  try {
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    if ((Test-Path -LiteralPath $CtlLog) -and (Get-Item -LiteralPath $CtlLog).Length -gt 1048576) {
      Move-Item -LiteralPath $CtlLog -Destination ($CtlLog + '.1') -Force
    }
    Add-Content -LiteralPath $CtlLog -Value $line -Encoding UTF8
  } catch {}
  Write-Host $line
}

function Get-GatewayExe {
  $p = Join-Path $Root 'opencode2api_v1.4.7_windows_amd64\opencode2api.exe'
  if (Test-Path -LiteralPath $p) { return $p }
  $f = Get-ChildItem $Root -Recurse -Filter 'opencode2api.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($f) { return $f.FullName }
  throw 'opencode2api.exe not found under the install'
}

function Get-StandbyPid {
  if (-not (Test-Path -LiteralPath $PidFile)) { return 0 }
  $raw = Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue
  $text = if ($null -ne $raw) { $raw.Trim() } else { '' }
  if ($text -notmatch '^\d+$') { return 0 }
  $proc = Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue
  if (-not $proc -or $proc.ProcessName -ne 'opencode2api') { return 0 }
  return [int]$text
}

function Test-PortListening([int]$p) {
  try {
    $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction Stop
    return [bool]$c
  } catch {
    return $false
  }
}

function Get-PortOwner([int]$p) {
  try {
    $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction Stop | Select-Object -First 1
    if ($c) { return [int]$c.OwningProcess }
  } catch {}
  return 0
}

function Get-Healthz([int]$p) {
  $raw = ''
  try {
    $raw = (& curl.exe -s --noproxy '*' --max-time 5 "http://127.0.0.1:$p/healthz" 2>$null | Out-String)
  } catch {}
  $ready = [bool]($raw -and ($raw -match '"ready"\s*:\s*true'))
  $text = if ($raw) { $raw.Trim() } else { '' }
  return [pscustomobject]@{ Ok = [bool]$raw; Ready = $ready; Raw = $text }
}

function Rotate-Log([string]$Path, [int64]$MaxBytes = 20971520) {
  try {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt $MaxBytes)) {
      Move-Item -LiteralPath $Path -Destination ($Path + '.1') -Force
    }
  } catch {}
}

function Ensure-Junction([string]$Path, [string]$Target) {
  if (-not (Test-Path -LiteralPath $Target)) { Write-Ctl "skip junction (target missing): $Target"; return }
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if ($item) {
    if ($item.LinkType -ne 'Junction') { throw "refusing to replace non-junction path: $Path" }
    $cur = @($item.Target) | Select-Object -First 1
    if ($cur -and ([IO.Path]::GetFullPath($cur) -eq [IO.Path]::GetFullPath($Target))) { return }
    [IO.Directory]::Delete($Path)
  }
  New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop | Out-Null
  Write-Ctl "junction: $Path -> $Target"
}

function Save-State([string]$Mode, [int]$ProcessId, [int]$ApiPort) {
  $snap = ''
  try { $snap = (Get-Item -LiteralPath $ConfigFile).LastWriteTimeUtc.ToString('o') } catch {}
  $o = [ordered]@{
    mode = $Mode
    pid = $ProcessId
    port = $ApiPort
    updated = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    snapshot = $snap
  }
  try { ($o | ConvertTo-Json) | Set-Content -LiteralPath $StateFile -Encoding UTF8 } catch {}
}

function New-StandbyConfig([int]$ApiPort, [int]$WebPort) {
  $live = Join-Path $Root 'config.json'
  if (-not (Test-Path -LiteralPath $live)) { throw 'live config.json is missing' }
  $cfg = Get-Content -LiteralPath $live -Raw | ConvertFrom-Json
  $cfg.listen = "127.0.0.1:$ApiPort"
  if (-not $cfg.webui) {
    $cfg | Add-Member -NotePropertyName webui -NotePropertyValue ([pscustomobject]@{}) -Force
  }
  $cfg.webui.enabled = $true
  $cfg.webui.listen = "127.0.0.1:$WebPort"
  $json = ($cfg | ConvertTo-Json -Depth 30) + "`r`n"
  [IO.File]::WriteAllText($ConfigFile, $json, (New-Object System.Text.UTF8Encoding($true)))
}

function Do-Snapshot {
  $p = Get-StandbyPid
  if ($p) { throw "standby is running (PID $p); stop it before snapshot" }
  New-Item -ItemType Directory -Path $Dir -Force | Out-Null
  $liveMgr = Join-Path $Root 'oc2api.ps1'
  if (-not (Test-Path -LiteralPath $liveMgr)) { throw 'oc2api.ps1 is missing' }
  Copy-Item -LiteralPath $liveMgr -Destination $PinnedMgr -Force
  $liveModels = Join-Path $Root 'models.txt'
  if (Test-Path -LiteralPath $liveModels) { Copy-Item -LiteralPath $liveModels -Destination $PinnedModels -Force }
  Copy-Item -LiteralPath (Join-Path $Root 'config.json') -Destination $LastGoodConfig -Force
  New-StandbyConfig $Port $WebPort
  Ensure-Junction $ExeLink (Join-Path $Root 'opencode2api_v1.4.7_windows_amd64')
  Ensure-Junction $WgcfLink (Join-Path $Root 'wgcf')
  Ensure-Junction $AccountsLink (Join-Path $Root 'wgcf-accounts')
  Save-State 'ready' 0 $Port
  Write-Ctl "snapshot complete: api 127.0.0.1:$Port, web 127.0.0.1:$WebPort"
  return 0
}

function Do-Start {
  if (-not (Test-Path -LiteralPath $ConfigFile) -or -not (Test-Path -LiteralPath $PinnedMgr)) {
    throw 'standby is not snapshotted; run: standby.ps1 snapshot'
  }
  $p = Get-StandbyPid
  if ($p) { Write-Ctl "standby already running (PID $p)"; return 0 }
  $exe = Join-Path $ExeLink 'opencode2api.exe'
  if (-not (Test-Path -LiteralPath $exe)) { throw "standby binary link is broken: $exe" }
  if (Test-PortListening $Port) {
    $owner = Get-PortOwner $Port
    throw "port $Port is already in use (PID $owner); the primary is still up"
  }
  foreach ($v in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY',
                   'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy')) {
    Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue
  }
  Rotate-Log $Log
  Rotate-Log $Err
  Write-Ctl "starting standby on 127.0.0.1:$Port (web 127.0.0.1:$WebPort)"
  $proc = Start-Process -FilePath $exe -ArgumentList @(
      '-config', $ConfigFile,
      '-listen', "127.0.0.1:$Port",
      '-web-listen', "127.0.0.1:$WebPort"
    ) -WorkingDirectory $Dir -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput $Log -RedirectStandardError $Err
  $proc.Id | Set-Content -LiteralPath $PidFile -Encoding ASCII
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    $h = Get-Healthz $Port
    if ($h.Ready) {
      Save-State 'serving' $proc.Id $Port
      Write-Ctl "standby ready (PID $($proc.Id))"
      return 0
    }
    Start-Sleep -Milliseconds 800
  }
  Save-State 'starting' $proc.Id $Port
  Write-Ctl "standby did not become ready in 90s; leaving it running (PID $($proc.Id))"
  if (Test-Path -LiteralPath $Err) { Get-Content -LiteralPath $Err -Tail 10 | ForEach-Object { Write-Host "    $_" } }
  return 1
}

function Do-Stop {
  $p = Get-StandbyPid
  if (-not $p) {
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Save-State 'stopped' 0 $Port
    Write-Ctl 'standby not running'
    return 0
  }
  try {
    Stop-Process -Id $p -Force -ErrorAction Stop
  } catch {
    Write-Ctl "stop failed for PID ${p}: $($_.Exception.Message)"
    return 1
  }
  $deadline = (Get-Date).AddSeconds(10)
  while ((Get-Date) -lt $deadline -and (Get-Process -Id $p -ErrorAction SilentlyContinue)) {
    Start-Sleep -Milliseconds 200
  }
  Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
  Save-State 'stopped' 0 $Port
  Write-Ctl "standby stopped (PID $p)"
  return 0
}

function Get-StatusObject {
  $p = Get-StandbyPid
  $listening = Test-PortListening $Port
  $owner = if ($listening) { Get-PortOwner $Port } else { 0 }
  $owned = ($p -gt 0 -and $owner -eq $p)
  $h = if ($listening -and $owned) { Get-Healthz $Port } else { [pscustomobject]@{ Ok = $false; Ready = $false; Raw = '' } }
  return [pscustomobject]@{
    configured = ((Test-Path -LiteralPath $ConfigFile) -and (Test-Path -LiteralPath $PinnedMgr))
    running = [bool]$p
    pid = $p
    port = $Port
    listening = $listening
    ownedByStandby = $owned
    ready = $h.Ready
    health = $h.Raw
  }
}

function Do-Rotate([string[]]$Arguments) {
  if (-not $Arguments -or $Arguments.Count -eq 0) { throw 'rotate needs a command, e.g. rotate -RotateArgs fresh or -RotateArgs autoscale' }
  if (-not (Test-Path -LiteralPath $PinnedMgr)) { throw 'standby manager is missing; run snapshot' }
  Write-Ctl ('rotate: ' + ($Arguments -join ' '))
  & powershell -NoProfile -ExecutionPolicy Bypass -File $PinnedMgr @Arguments
  $code = $LASTEXITCODE
  Write-Ctl "rotate exit $code"
  return $code
}

function Do-InstallHa {
  $ha = Join-Path $Root 'gateway-ha.ps1'
  if (-not (Test-Path -LiteralPath $ha)) { throw 'gateway-ha.ps1 is missing' }
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $ha + '" -AutoHandback') `
    -WorkingDirectory $Root
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
  try { $trigger.Delay = 'PT45S' } catch {}
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
  Write-Ctl "HA task installed: $TaskName (Limited, at logon +45s)"
  return 0
}

function Do-UninstallHa {
  try {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
    Write-Ctl "HA task removed: $TaskName"
  } catch {
    Write-Ctl "HA task was not registered: $($_.Exception.Message)"
  }
  return 0
}

try {
  switch ($Action) {
    'snapshot' { $code = Do-Snapshot }
    'start' { $code = Do-Start }
    'stop' { $code = Do-Stop }
    'status' {
      $o = Get-StatusObject
      if ($Json) { $o | ConvertTo-Json -Compress } else {
        $line = if ($o.running) { "running (PID $($o.pid))" } else { 'stopped' }
        $own = if ($o.ownedByStandby) { 'serving' } else { 'not serving' }
        Write-Host ("standby: {0}; configured={1}; port={2}; {3}; ready={4}" -f $line, $o.configured, $o.port, $own, $o.ready)
      }
      $code = 0
    }
    'health' {
      $h = Get-Healthz $Port
      if ($h.Ready) { Write-Host 'ready'; $code = 0 } else { Write-Host 'not-ready'; $code = 1 }
    }
    'rotate' { $code = Do-Rotate $RotateArgs }
    'install-ha' { $code = Do-InstallHa }
    'uninstall-ha' { $code = Do-UninstallHa }
  }
} catch {
  Write-Ctl ("ERROR: " + $_.Exception.Message)
  $code = 1
}
exit $code
