# OpenCode Unlimited - WARP Connection edition
# Connection-only panel. No gateway, no router, no gateway-hosted provider.
# Two pickers: direct `opencode/<model>` probes and gateway `opencode-unlimited/<model>` models.
[CmdletBinding()]
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$manager = Join-Path $root 'oc2api.ps1'
$modelsFile = Join-Path $root 'models.txt'
$wgcfStateFile = Join-Path $root 'wgcf-accounts\state.json'
$panelStateFile = Join-Path $root 'wgcf-accounts\panel-state.json'
$script:IdentityFile = Join-Path $root 'wgcf-accounts\app-identity.json'
$logFile = Join-Path $root 'oc-unlimited-warp.log'
$script:ShowRequest = Join-Path $env:LOCALAPPDATA 'oc-unlimited\warp-show.request'

function Log([string]$m) {
  try {
    if ((Test-Path -LiteralPath $logFile) -and ((Get-Item -LiteralPath $logFile).Length -gt 4MB)) {
      Move-Item -LiteralPath $logFile -Destination ($logFile + '.1') -Force -ErrorAction SilentlyContinue
    }
    $line = '[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -LiteralPath $logFile -Value $line -ErrorAction SilentlyContinue
  } catch {}
}

function Get-AnsiEncoding {
  try { return [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage) }
  catch { return [Text.Encoding]::Default }
}

function Get-DirectExe {
  $candidates = @(
    (Join-Path $env:USERPROFILE '.opencode\bin\opencode.exe'),
    (Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe')
  )
  foreach ($p in $candidates) { if (Test-Path -LiteralPath $p) { return $p } }
  return 'opencode'
}

function New-HiddenLauncher([string]$Wrapper) {
  $vbs = [IO.Path]::ChangeExtension($Wrapper, '.vbs')
  # WScript.Shell.Run takes one string: cmd.exe /d /c "<wrapper>". VBScript
  # escapes the inner quotes by doubling them. Run's return value is the
  # wrapper's exit code, so wscript.exe exits with the real status instead of 0.
  $body = 'rc = CreateObject("WScript.Shell").Run("cmd.exe /d /c ""' + $Wrapper.Replace('"','""') + '""", 0, True)' + "`r`n" +
    'WScript.Quit rc' + "`r`n"
  [IO.File]::WriteAllText($vbs, $body, (Get-AnsiEncoding))
  return $vbs
}

function New-Runner([string[]]$CmdArgs, [string]$ScriptPath = '') {
  if (-not $ScriptPath) { $ScriptPath = $manager }
  $id = [guid]::NewGuid().ToString('N')
  $wrapper = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.cmd')
  $out = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.out')
  $err = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.err')
  $done = $wrapper + '.done'
  $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'))
  foreach ($a in $CmdArgs) { $argv += ('"' + ([string]$a).Replace('"', '""') + '"') }
  $line = 'powershell.exe ' + ($argv -join ' ') + ' 1> "' + $out + '" 2> "' + $err + '"'
  # The wrapper records the child's real exit code for the panel and exits with
  # it so wscript.exe can pass it on. %ERRORLEVEL% is captured before anything
  # else runs, and the done file carries it in case the launcher is gone.
  $hwid = if (Get-Command Get-AppIdentity -ErrorAction SilentlyContinue) { Get-AppIdentity } else { 'warpid_boot' }
  $body = "@echo off`r`n" +
    "set OC_WARP_HWID=$hwid`r`n" +
    (($line -replace '%', '%%')) + "`r`n" +
    "set RC=%ERRORLEVEL%`r`n" +
    ('(echo done %RC%)> "' + $done + '"') + "`r`n" +
    "exit /b %RC%`r`n"
  [IO.File]::WriteAllText($wrapper, $body, (Get-AnsiEncoding))
  $launcher = New-HiddenLauncher $wrapper
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'wscript.exe'
  $psi.Arguments = '"' + $launcher + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  return [pscustomobject]@{
    Proc = $proc; Wrapper = $wrapper; Launcher = $launcher
    Out = $out; Err = $err; Done = $done
    OutPos = [int64]0; ErrPos = [int64]0; Text = ''
  }
}

function Remove-Runner($r) {
  if (-not $r) { return }
  # The tracked process is wscript.exe. Killing it alone leaves the cmd.exe and
  # powershell.exe children alive, so a cancelled rotation keeps swapping the
  # tunnel. /T kills the entire tree.
  try {
    if (-not $r.Proc.HasExited) {
      & taskkill.exe /T /F /PID $r.Proc.Id 2>$null | Out-Null
    }
  } catch {}
  foreach ($p in @($r.Wrapper, $r.Launcher, $r.Out, $r.Err, $r.Done)) {
    if ($p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
  }
}

function Get-RunnerExit($r) {
  if (-not $r) { return $null }
  if ($r.Done -and (Test-Path -LiteralPath $r.Done)) {
    try {
      $txt = Get-Content -LiteralPath $r.Done -Raw -ErrorAction SilentlyContinue
      if ($txt -match 'done\s+(-?\d+)') { return [int]$Matches[1] }
    } catch {}
  }
  try { if ($r.Proc.HasExited) { return [int]$r.Proc.ExitCode } } catch {}
  return $null
}

if ($SelfTest) {
  # Proves wrapper -> VBS -> caller exit-code propagation without touching any
  # tunnel. A temp script exits 7; both the done file and wscript.exe must say 7.
  $probe = Join-Path $env:TEMP ('oc-warp-selftest-' + [guid]::NewGuid().ToString('N') + '.ps1')
  $r = $null
  $ok = $false
  $detail = ''
  try {
    [IO.File]::WriteAllText($probe, "exit 7`r`n", (Get-AnsiEncoding))
    $r = New-Runner @() -ScriptPath $probe
    [void]$r.Proc.WaitForExit(30000)
    $code = Get-RunnerExit $r
    $doneOk = Test-Path -LiteralPath $r.Done
    $procCode = $null
    try { $procCode = [int]$r.Proc.ExitCode } catch {}
    if ($code -eq 7 -and $procCode -eq 7 -and $doneOk) { $ok = $true }
    else { $detail = "done=$code proc=$procCode file=$doneOk" }
  } catch {
    $detail = $_.Exception.Message
  } finally {
    if ($r) { Remove-Runner $r }
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
  }
  if ($ok) { Write-Output 'SELFTEST ok exit=7'; exit 0 }
  Write-Output ("SELFTEST failed {0}" -f $detail)
  exit 1
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WarpTrayWin32 {
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
'@
[Windows.Forms.Application]::EnableVisualStyles()

function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

if (-not (Test-Admin)) {
  # Tunnel work needs an elevated token. Relaunch this script elevated once
  # instead of failing every wgcf/WireGuard command with a permission error.
  try {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $PSCommandPath + '"'))
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList
    exit 0
  } catch {
    [Windows.Forms.MessageBox]::Show('OpenCode Unlimited WARP needs administrator rights to manage WARP and WireGuard tunnels.', 'OpenCode Unlimited WARP')
    exit 1
  }
}

$mutexName = 'Local\OpenCodeUnlimitedWARP'
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
$script:HaveMutex = $false
try { $script:HaveMutex = $mutex.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] {
  # The previous panel died without releasing; the abandoned mutex is ours now.
  $script:HaveMutex = $true
}
if (-not $script:HaveMutex) {
  # A second launch cannot take the mutex; ask the running panel to come back
  # from the tray instead of telling the user to hunt for the icon.
  try {
    $dir = Split-Path -Parent $script:ShowRequest
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -LiteralPath $script:ShowRequest -Value ([DateTimeOffset]::Now.ToUnixTimeMilliseconds()) -Encoding ASCII
  } catch {
    [Windows.Forms.MessageBox]::Show('OpenCode Unlimited WARP is already running.', 'OpenCode Unlimited WARP')
  }
  exit 0
}

function Get-Models {
  $list = @()
  try {
    $exe = Get-DirectExe
    $out = @(& $exe models 2>$null)
    if ($LASTEXITCODE -eq 0) {
      $list = @($out | ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -like 'opencode/*' } |
        ForEach-Object { $_ -replace '^opencode/', '' } |
        Select-Object -Unique)
    }
  } catch {}
  if ($list.Count -eq 0 -and (Test-Path -LiteralPath $modelsFile)) {
    $list = @(Get-Content -LiteralPath $modelsFile -ErrorAction SilentlyContinue |
      Where-Object { $_ -and $_ -notmatch '^\s*#' } |
      ForEach-Object { $_.Trim() } | Select-Object -Unique)
  }
  if ($list.Count -eq 0) { $list = @('deepseek-v4.1-flash-free') }
  # The panel's default probe model stays first even when the CLI lists it later.
  $list = @($list | Where-Object { $_ -ne 'deepseek-v4.1-flash-free' })
  $list = @('deepseek-v4.1-flash-free') + $list
  return $list
}

function Get-UnlimitedModels {
  # The gateway's list, labelled with its provider so the two pickers are
  # unmistakable. Live /v1/models is the source of truth; models.txt is the
  # offline fallback when the gateway is down.
  $list = @()
  try {
    $req = [Net.HttpWebRequest]::Create('http://127.0.0.1:8090/v1/models')
    $req.Timeout = 3000
    $req.Proxy = $null
    $req.Headers.Add('Authorization', 'Bearer local-test-key')
    $resp = $null
    try { $resp = $req.GetResponse() }
    catch [Net.WebException] { $resp = $_.Exception.Response }
    if ($resp) {
      $sr = New-Object IO.StreamReader($resp.GetResponseStream())
      $body = $sr.ReadToEnd()
      $sr.Dispose(); $resp.Close()
      $j = $body | ConvertFrom-Json
      $list = @($j.data | ForEach-Object { [string]$_.id } | Where-Object { $_ })
    }
  } catch {}
  if ($list.Count -eq 0 -and (Test-Path -LiteralPath $modelsFile)) {
    $list = @(Get-Content -LiteralPath $modelsFile -ErrorAction SilentlyContinue |
      Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
  }
  if ($list.Count -eq 0) { $list = @('deepseek-v4.1-flash-free') }
  return @($list | ForEach-Object { ($_ -replace '^(opencode-unlimited|opencode)/', '') } |
    Select-Object -Unique | ForEach-Object { 'opencode-unlimited/' + $_ })
}

$script:Runner = $null
$script:BusyLabel = ''
$script:BusyCmd = @()
$script:Then = $null
$script:EgressIp = ''
$script:Dirty = $false
$script:FailureFile = Join-Path $root 'wgcf-accounts\failures.jsonl'
$script:FailureHint = ''
$script:PurityBase = $null
$script:Health = @{}
$script:LaneState = ''
$script:LaneLastOk = [int64]0

function Get-AppIdentity {
  # Synthetic, process-local identity for the app-only lane. It changes when
  # the observed egress IP changes and is never written to the system.
  $ip = [string]$script:EgressIp
  $old = $null
  try { if (Test-Path -LiteralPath $script:IdentityFile) { $old = Get-Content -LiteralPath $script:IdentityFile -Raw | ConvertFrom-Json } } catch {}
  # A transient trace failure must not wipe a good identity.
  if (-not $ip -and $old -and ([string]$old.id -match '^warpid_[0-9a-f]{16}$')) { return [string]$old.id }
  if ($old -and $ip -and ([string]$old.ip -eq $ip) -and ([string]$old.id -match '^warpid_[0-9a-f]{16}$')) {
    return [string]$old.id
  }
  $id = 'warpid_' + ([guid]::NewGuid().ToString('N').Substring(0, 16))
  $obj = [pscustomobject]@{ id = $id; ip = $ip; at = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  try {
    $dir = Split-Path -Parent $script:IdentityFile
    if (-not (Test-Path -LiteralPath $dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $tmp = $script:IdentityFile + '.tmp'
    [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $script:IdentityFile -Force
  } catch {}
  Log "app identity rotated for ip '$ip': $id"
  return $id
}

function Clear-AppIdentity {
  try { Remove-Item -LiteralPath $script:IdentityFile -Force -ErrorAction SilentlyContinue } catch {}
  Log 'app identity cleared; next launch regenerates it'
}

function Stop-TunnelCleanup {
  # taskkill /F gives a rotation no chance to run its own teardown; restore the
  # route so a cancelled rotation cannot strand a WireGuard tunnel or leave
  # warp-cli disconnected.
  try {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $manager + '"'), 'wgcf-cleanup')
    Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -ErrorAction Stop | Out-Null
    Log 'cleanup: wgcf-cleanup started'
  } catch {
    Log "cleanup failed: $($_.Exception.Message)"
  }
}

function Stop-UsqueCleanup {
  # Cancelling usque-pool mid-start leaves state enabled with dead exits; take
  # the lane down through the engine so proxies are restored and WARP returns.
  try {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $manager + '"'), 'usque-stop')
    Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -ErrorAction Stop | Out-Null
    Log 'cleanup: usque-stop started'
  } catch {
    Log "usque cleanup failed: $($_.Exception.Message)"
  }
}

function Write-PanelLogLine([string]$Line) {
  try {
    $dir = Join-Path $root 'wgcf-accounts\logs'
    if (-not (Test-Path -LiteralPath $dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $file = Join-Path $dir 'warp-panel.log'
    if ((Test-Path -LiteralPath $file) -and ((Get-Item -LiteralPath $file).Length -gt 2MB)) {
      Move-Item -LiteralPath $file -Destination ($file + '.1') -Force -ErrorAction SilentlyContinue
    }
    Add-Content -LiteralPath $file -Value ('[{0}] {1}' -f (Get-Date).ToString('HH:mm:ss'), $Line) -ErrorAction SilentlyContinue
  } catch {}
}

function Get-FailureSuggestion([string]$Text, [int]$Code) {
  if ($Text -match 'gateway.*not ready|healthz.*unreachable|connection refused.*8090') { return 'Connect WARP (starts the gateway)' }
  if ($Text -match 'model_not_found|not found in the upstream model catalog') { return 'Relaunch (refresh model list)' }
  if ($Text -match 'Free usage limit|quota|429') { return 'Rotate + Retry' }
  if ($Text -match '8083|router') { return 'Connect WARP (reload gateway lane)' }
  if ($Text -match 'warp-cli|registration') { return 'Fresh WARP Block' }
  if ($Text -match 'session') { return 'Open OpenCode (direct)' }
  if ($Code -gt 0) { return 'WARP Diag' }
  return 'WARP Diag'
}

function Write-FailureRecord([string]$Action, [string]$Text, $Code) {
  $sig = if ($Text -match '([A-Za-z_ ]{6,60})') { $Matches[1].Trim() } else { 'unknown' }
  $obj = [pscustomobject]@{
    ts = (Get-Date).ToUniversalTime().ToString('o')
    action = $Action
    code = $Code
    signature = $sig
    ip = [string]$script:EgressIp
    hint = Get-FailureSuggestion $Text ([int]$Code)
    tail = if ($Text.Length -gt 300) { $Text.Substring($Text.Length - 300) } else { $Text }
  }
  try { Add-Content -LiteralPath $script:FailureFile -Value ($obj | ConvertTo-Json -Compress) -ErrorAction SilentlyContinue } catch {}
  $script:FailureHint = "$Action -> $($obj.hint)"
  Write-PanelLogLine "FAIL $Action exit=$Code sig=$sig hint=$($obj.hint)"
}

function Get-PuritySnapshot {
  $route = ''
  try {
    $r = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($r.Count) { $route = [string]$r[0].InterfaceAlias }
  } catch {}
  $ports = ''
  foreach ($p in @(8090, 8083)) {
    try { $ports += if (Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue) { "$p=up;" } else { "$p=down;" } } catch {}
  }
  return [pscustomobject]@{ Path = [string]$env:PATH; Route = $route; Ports = $ports }
}

function Assert-Purity {
  $now = Get-PuritySnapshot
  if (-not $script:PurityBase) { $script:PurityBase = $now; return }
  if ($now.Path -ne $script:PurityBase.Path -or $now.Route -ne $script:PurityBase.Route) {
    $script:FailureHint = 'PURITY ALERT: PATH or default route changed - check for system-wide edits'
    Write-PanelLogLine 'PURITY ALERT: PATH or default route changed'
  }
}

function Set-HealthDot([string]$Name, [string]$State) {
  if (-not $script:HealthDots.ContainsKey($Name)) { return }
  $dot = $script:HealthDots[$Name]
  $color = switch ($State) {
    'ok' { [Drawing.Color]::FromArgb(80, 190, 110) }
    'warn' { [Drawing.Color]::FromArgb(240, 180, 60) }
    'bad' { [Drawing.Color]::FromArgb(220, 70, 70) }
    default { [Drawing.Color]::FromArgb(90, 90, 95) }
  }
  try { $dot.BackColor = $color } catch {}
}

function Update-Health {
  $gwPort = 8090
  $rtPort = 8083
  $epFile = Join-Path $root 'wgcf-accounts\endpoints.json'
  try {
    if (Test-Path -LiteralPath $epFile) {
      $ep = Get-Content -LiteralPath $epFile -Raw | ConvertFrom-Json
      if ($ep.gatewayPort -match '^\d+$') { $gwPort = [int]$ep.gatewayPort }
      if ($ep.routerPort -match '^\d+$') { $rtPort = [int]$ep.routerPort }
    }
  } catch {}
  $key = 'local-test-key'
  try { $key = [string](Get-Content (Join-Path $root 'config.json') -Raw | ConvertFrom-Json).server_keys[0] } catch {}

  # The lane dot answers "is there egress": usque carrying counts as healthy, a
  # configured lane with live but unhealthy exits is amber, and a Disconnected
  # WARP client is only a warning when nothing else carries.
  $warpState = if ([string]$script:Health['warp']) { [string]$script:Health['warp'] } else { 'unknown' }
  $uq = Get-UsqueLaneInfo
  $laneDot = if ($uq.Enabled -and $uq.Alive -gt 0) {
      if ($uq.Healthy -gt 0) { 'ok' } else { 'warn' }
    } elseif ($uq.Enabled) { 'warn' }
    elseif ($warpState -eq 'Connected') { 'ok' }
    elseif ($warpState -eq 'Disconnected') { 'warn' }
    else { 'unknown' }
  Set-HealthDot 'lane' $laneDot
  if ($script:HealthTip) {
    $usqueText = if ($uq.Enabled) { "on $($uq.Healthy)/$($uq.Total) h, $($uq.Alive) alive" } else { 'off' }
    $script:HealthTip.SetToolTip($script:HealthDots['lane'], ('lane : usque ' + $usqueText + ', WARP ' + $warpState))
  }

  Set-HealthDot 'egress' $(if ($script:EgressIp) { 'ok' } else { 'unknown' })

  $gwOk = $false
  try {
    $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$gwPort/healthz")
    $req.Timeout = 1500; $req.Proxy = $null
    $resp = $null
    try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response }
    if ($resp) {
      $sr = New-Object IO.StreamReader($resp.GetResponseStream())
      $body = $sr.ReadToEnd(); $sr.Dispose(); $resp.Close()
      $gwOk = $body -match '"ready"\s*:\s*true'
    }
  } catch {}
  Set-HealthDot 'gateway' $(if ($gwOk) { 'ok' } else { 'bad' })

  $rtOk = $false
  try {
    $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$rtPort/v1/models")
    $req.Timeout = 1500; $req.Proxy = $null
    $req.Headers.Add('Authorization', ('Bearer ' + $key))
    $resp = $req.GetResponse(); $resp.Close(); $rtOk = $true
  } catch {}
  Set-HealthDot 'router' $(if ($rtOk) { 'ok' } else { 'warn' })

  $sessionOk = Test-Path -LiteralPath (Join-Path $root 'wgcf-accounts\test-session.json')
  Set-HealthDot 'session' $(if ($sessionOk) { 'ok' } else { 'warn' })
  Update-UsqueToggle

  # Refresh on every healthy probe: recording only the first recovery leaves
  # the lane amber forever after five minutes of continuous healthy service.
  if ($gwOk) { $script:LaneLastOk = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $age = if ($script:LaneLastOk) { [DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$script:LaneLastOk } else { -1 }
  $lane = if ($gwOk -and $age -ge 0 -and $age -lt 300) { 'OK' }
          elseif ($gwOk) { 'DEGRADED' }
          else { 'CLOSED' }
  $script:LaneState = "$lane $age" + 's'
  if ($lblLane) {
    $lblLane.Text = "LANE $lane"
    $lblLane.ForeColor = if ($lane -eq 'OK') { [Drawing.Color]::FromArgb(80, 190, 110) }
      elseif ($lane -eq 'DEGRADED') { [Drawing.Color]::FromArgb(240, 180, 60) }
      else { [Drawing.Color]::FromArgb(220, 70, 70) }
  }
}

function Start-Engine([string[]]$CmdArgs, [string]$Label, [switch]$KeepOutput, [hashtable]$Then = $null) {
  if ($script:Runner) {
    [Windows.Forms.MessageBox]::Show('A command is still running.', 'OpenCode Unlimited WARP')
    return
  }
  # oc2api.ps1 refuses these while the usque lane owns egress; say so in the
  # panel instead of launching a child that exits 3 without doing anything.
  $laneOwned = @('fresh', 'warp-fresh', 'warp-force', 'disconnect', 'wgcf-fresh', 'wgcf-next',
    'warp-reset', 'wgcf-use', 'wgcf-resume', 'autoscale', 'wgcf-register', 'wgcf-inventory',
    'wgcf-audit', 'wgcf-parallel', 'wgcf-rescan', 'wgcf-scan-ports', 'wgcf-cleanup',
    'wgcf-setup', 'lane-connect')
  if ($CmdArgs -and $CmdArgs.Count -gt 0 -and $laneOwned -contains [string]$CmdArgs[0] -and (Get-UsqueLaneInfo).Enabled) {
    $msg = 'blocked: the usque lane owns egress - stop it before rotating WARP/wgcf'
    $txtOutput.AppendText($msg + "`r`n")
    $lblHint.Text = $msg
    $lblHint.ForeColor = [Drawing.Color]::FromArgb(240, 180, 60)
    Log $msg
    return
  }
  if (-not $KeepOutput) { $script:BusySince = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $script:Then = $Then
  try {
    $script:BusyLabel = $Label
    $script:BusyCmd = @($CmdArgs)
    $script:Runner = New-Runner $CmdArgs
  } catch {
    $script:Runner = $null
    $script:BusyLabel = ''
    $script:BusyCmd = @()
    Update-BusyUi
    Log "launch failed: $($_.Exception.Message)"
    [Windows.Forms.MessageBox]::Show("Could not start '$Label': $($_.Exception.Message)", 'OpenCode Unlimited WARP')
    return
  }
  if (-not $KeepOutput) { $txtOutput.Clear() | Out-Null }
  $txtOutput.AppendText("running: $Label`r`n")
  Log "start: $Label"
  Update-BusyUi
}

function Runner-Done {
  if (-not $script:Runner) { return $false }
  if (Test-Path -LiteralPath $script:Runner.Done) { return $true }
  try { return [bool]$script:Runner.Proc.HasExited } catch { return $true }
}

function Add-RunnerText([string]$Path, [string]$PosKey) {
  if (-not $script:Runner) { return }
  $r = $script:Runner
  $pos = [int64]$r.$PosKey
  $len = [int64]0
  try { $len = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length } catch { return }
  if ($len -le $pos) { return }
  try {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      [void]$fs.Seek($pos, [IO.SeekOrigin]::Begin)
      $n = [int]($len - $pos)
      $buf = New-Object byte[] $n
      $read = $fs.Read($buf, 0, $n)
      if ($read -le 0) { return }
      $chunk = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
      $txtOutput.AppendText($chunk)
      foreach ($ln in ($chunk -split "`r?`n")) {
        if ($ln.Trim()) { Write-PanelLogLine $ln }
      }
      # Keep only the tail: the fallback decision reads the last wall message.
      $r.Text = [string]$r.Text + $chunk
      if ($r.Text.Length -gt 65536) { $r.Text = $r.Text.Substring($r.Text.Length - 65536) }
      $r.$PosKey = $pos + $read
    } finally { $fs.Dispose() }
  } catch {}
}

function Finish-Runner {
  if (-not $script:Runner) { return }
  $r = $script:Runner
  $cmd0 = if ($script:BusyCmd.Count -gt 0) { [string]$script:BusyCmd[0] } else { '' }
  Add-RunnerText $r.Out 'OutPos'
  Add-RunnerText $r.Err 'ErrPos'
  $code = Get-RunnerExit $r
  # The child's exit code is the authority; a warning written to stderr by a
  # successful run must not mark the app dirty.
  $bad = $false
  if ($null -eq $code -or [int]$code -ne 0) { $bad = $true }
  $msg = if (-not $bad) { 'finished (exit 0)' }
    elseif ($null -eq $code) { 'finished with an error (exit unknown)' }
    else { "finished with an error (exit $code)" }
  $txtOutput.AppendText("--- $($script:BusyLabel): $msg ---`r`n")
  Log ("$($script:BusyLabel): $msg")
  Write-PanelLogLine ("END $($script:BusyLabel): $msg")
  if ($bad) {
    Write-FailureRecord $script:BusyLabel ([string]$r.Text) $code
    $script:Dirty = $true
  } else {
    $script:FailureHint = ''
  }
  # An intentional usque start/stop stops CloudflareWARP, which moves the
  # default route. Re-baseline instead of raising the system-edit alarm.
  if ($cmd0 -eq 'usque-pool' -or $cmd0 -eq 'usque-stop') { $script:PurityBase = $null }
  Assert-Purity
  $then = $script:Then
  $script:Then = $null
  Remove-Runner $r
  $script:Runner = $null
  $script:BusyLabel = ''
  $script:BusyCmd = @()
  Update-BusyUi
  Update-UsqueToggle
  if (-not $bad -and $then) {
    if ($then.KeepOutput) { Start-Engine @($then.CmdArgs) $then.Label -KeepOutput }
    else { Start-Engine @($then.CmdArgs) $then.Label }
  }
}

function Get-TestSessionId {
  $path = Join-Path $root 'wgcf-accounts\test-session.json'
  try {
    if (Test-Path -LiteralPath $path) {
      $sid = [string](Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).sessionId
      if ($sid -match '^ses_[A-Za-z0-9_-]+$') { return $sid }
    }
  } catch {}
  return 'ses_1f3a12136983'
}

function Test-DirectModel([string]$Model) {
  if (-not $Model) { return }
  if ($script:Runner) { [Windows.Forms.MessageBox]::Show('A command is still running.', 'OpenCode Unlimited WARP'); return }
  # Test in the user's chosen real session, not the throwaway probe DB.
  # Reusing New-Runner avoids inline quoted commands cmd.exe corrupts on 5.1.
  $sid = Get-TestSessionId
  Start-Engine @('warp-test-session', $sid, $Model) "test opencode/$Model in $sid"
}

function Test-UnlimitedModel([string]$Model) {
  if (-not $Model) { return }
  if ($script:Runner) { [Windows.Forms.MessageBox]::Show('A command is still running.', 'OpenCode Unlimited WARP'); return }
  Start-Engine @('test', $Model) "test opencode-unlimited/$Model"
}

function Get-SelectedModel {
  $m = if ($script:PickModel -and $script:PickModel.SelectedItem) { [string]$script:PickModel.SelectedItem } else { 'opencode/deepseek-v4.1-flash-free' }
  return ($m -replace '^opencode(-unlimited)?/', '')
}

function Get-SelectedUnlimitedModel {
  $m = if ($script:PickUnlimited -and $script:PickUnlimited.SelectedItem) { [string]$script:PickUnlimited.SelectedItem } else { 'opencode-unlimited/deepseek-v4.1-flash-free' }
  return ($m -replace '^opencode(-unlimited)?/', '')
}

function Register-HighSession([string]$SessionId, [int]$Port) {
  # Same map the OC Unlimited panel writes, so the phone bridge can post into
  # a TUI this panel opens as well as one the main panel opens.
  $dir = Join-Path $env:LOCALAPPDATA 'oc-unlimited'
  $path = Join-Path $dir 'high-sessions.json'
  $map = @{}
  try {
    if (Test-Path -LiteralPath $path) {
      foreach ($p in (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).PSObject.Properties) { $map[$p.Name] = $p.Value }
    }
  } catch {}
  $map[$SessionId] = [pscustomobject]@{ port = $Port; at = [DateTime]::UtcNow.ToString('o') }
  $cutoff = [DateTime]::UtcNow.AddDays(-7)
  foreach ($k in @($map.Keys)) {
    $at = $null
    try { $at = [datetime]::Parse([string]$map[$k].at).ToUniversalTime() } catch {}
    if (-not $at -or $at -lt $cutoff) { $map.Remove($k) }
  }
  try {
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    [IO.File]::WriteAllText($path, ($map | ConvertTo-Json -Depth 4 -Compress), (New-Object Text.UTF8Encoding($false)))
  } catch {}
}

function Invoke-SessionPy([string]$Script, [string[]]$PyArgs) {
  $pyExe = $null
  foreach ($c in @('python.exe', 'python')) {
    $cmd = Get-Command $c -ErrorAction SilentlyContinue
    if ($cmd) { $pyExe = $cmd.Source; break }
  }
  if (-not $pyExe) { return '' }
  $pyFile = Join-Path $env:TEMP ('oc-warp-sess-' + [guid]::NewGuid().ToString('N') + '.py')
  $outFile = $pyFile + '.out'
  try {
    [IO.File]::WriteAllText($pyFile, $Script, (New-Object Text.UTF8Encoding($false)))
    & $pyExe $pyFile @PyArgs > $outFile 2>$null
    return (Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue).Trim()
  } catch { return '' } finally {
    Remove-Item -LiteralPath $pyFile, $outFile -Force -ErrorAction SilentlyContinue
  }
}

function Get-SessionProvider([string]$Sid) {
  $db = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
  if (-not (Test-Path -LiteralPath $db) -or $Sid -notmatch '^ses_[A-Za-z0-9_-]+$') { return '' }
  $py = @'
import sqlite3, sys, json
db, sid = sys.argv[1], sys.argv[2]
try:
    c = sqlite3.connect('file:' + db + '?mode=ro', uri=True, timeout=5)
    row = c.execute("select model from session_v2 where id=?", (sid,)).fetchone()
    if row and row[0]:
        print(str(json.loads(row[0]).get('providerID', '')))
except Exception:
    pass
'@
  return (Invoke-SessionPy $py @($db, $Sid))
}

function Get-NewestWarpSession {
  # Reuse an existing session; opening OpenCode must not create a new one.
  $db = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
  if (-not (Test-Path -LiteralPath $db)) { return '' }
  $py = @'
import sqlite3
c = sqlite3.connect("file:C:/Users/ace12/.local/share/opencode/opencode.db?mode=ro", uri=True)
for row in c.execute("select id from session_v2 where model like '%opencode-unlimited%' order by time_created desc limit 20"):
    print(row[0])
'@
  # Invoke-SessionPy returns one string with a line per session. Split first:
  # passing the whole blob as $sid executes every id as a command in the TUI.
  $all = @((Invoke-SessionPy $py @()) -split "`r?`n" | Where-Object { $_ -match '^ses_' })
  if ($all.Count -eq 0) { return '' }
  $held = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" | ForEach-Object {
    if ($_.CommandLine -match '-s\s+(ses_[A-Za-z0-9_-]+)') { $Matches[1] }
  })
  $free = @($all | Where-Object { $held -notcontains $_ })
  if ($free.Count -gt 0) { return $free[0] }
  return $all[0]
}

function Start-OpenCode {
  $folder = if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'Desktop\OpenCode')) { Join-Path $env:USERPROFILE 'Desktop\OpenCode' } else { $env:USERPROFILE }
  $exe = Get-DirectExe
  try {
    if (-not (Test-Admin)) { throw 'panel is not elevated; relaunch OpenCode Unlimited WARP as administrator' }
    if ($exe -ne 'opencode' -and -not (Test-Path -LiteralPath $exe)) { throw "opencode.exe not found: $exe" }

    # Reuse the OC Unlimited TUI if one is already open. It is attached to the
    # shared High service and its session; a second window would fork a new
    # session and make the two panels disagree about what is running.
    $clients = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" | Where-Object {
      $_.CommandLine -match '--server' -and $_.CommandLine -match '-s\s+ses_'
    })
    foreach ($c in $clients) {
      $existing = Get-Process -Id $c.ProcessId -ErrorAction SilentlyContinue
      if ($existing -and $existing.MainWindowHandle -ne [IntPtr]::Zero) {
        $sidMatch = [regex]::Match($c.CommandLine, '-s\s+(ses_[A-Za-z0-9_-]+)')
        $provider = if ($sidMatch.Success) { Get-SessionProvider $sidMatch.Groups[1].Value } else { '' }
        if ($provider -ne 'opencode-unlimited') { continue }
        [void][WarpTrayWin32]::ShowWindow($existing.MainWindowHandle, 9)
        [void][WarpTrayWin32]::SetForegroundWindow($existing.MainWindowHandle)
        try { Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.Interaction]::AppActivate([int]$c.ProcessId) } catch {}
        Log "reuse existing WARP-model OpenCode window (pid $($c.ProcessId)); no new session"
        return
      }
    }

    # No live window: open a new one on the same High service OC Unlimited uses.
    $cfgPath = Join-Path $env:LOCALAPPDATA 'oc-unlimited\high-service.json'
    $cfg = $null
    try { if (Test-Path -LiteralPath $cfgPath) { $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } } catch {}
    $port = if ($cfg -and $cfg.port) { [int]$cfg.port } else { 0 }
    if (-not $port) { throw 'OC Unlimited high-service.json has no port; run the main panel once' }
    $alive = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
    if (-not $alive) {
      $old = $env:OPENCODE_PASSWORD
      $env:OPENCODE_PASSWORD = [string]$cfg.password
      try {
        Start-Process -FilePath $exe -ArgumentList @('serve', '--port', ([string]$port)) -WindowStyle Hidden -WorkingDirectory $folder -ErrorAction Stop | Out-Null
        for ($i = 0; $i -lt 40 -and -not $alive; $i++) {
          Start-Sleep -Milliseconds 250
          $alive = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
        }
      } finally { $env:OPENCODE_PASSWORD = $old }
      if (-not $alive) { throw "OC Unlimited High service did not start on port $port" }
    }
    $sid = Get-NewestWarpSession
    if (-not $sid) { throw 'no existing WARP session found; open one in OpenCode first' }
    Write-PanelLogLine "reusing existing WARP session $sid (no new session created)"
    Register-HighSession $sid $port
    # Read the High-service password inside the child from high-service.json.
    # Never write it into a temp .cmd (that left a plaintext credential behind).
    $cfgLiteral = "'" + ($cfgPath -replace "'", "''") + "'"
    $exeLiteral = "'" + ($exe -replace "'", "''") + "'"
    $dollar = [string][char]36
    $psCommand = $dollar + 'env:OPENCODE_PASSWORD = (Get-Content ' + $cfgLiteral + ' -Raw | ConvertFrom-Json).password; & ' +
                 $exeLiteral + ' --server http://127.0.0.1:' + $port + ' -s ' + $sid
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
    $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList ('/k powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded) -WorkingDirectory $folder -PassThru -ErrorAction Stop
    Log "open opencode-unlimited session $sid on shared High service :$port (elevated pid $($proc.Id))"
  } catch {
    Log "open failed: $($_.Exception.Message)"
    [Windows.Forms.MessageBox]::Show("Could not open OpenCode: $($_.Exception.Message)", 'OpenCode Unlimited WARP')
  }
}

function Relaunch-App {
  # A detached helper waits for this process to release the mutex, then starts
  # the same entrypoint. The tray Exit path is reused via ReallyExit so the
  # runner/probe are torn down before the new panel takes over.
  try {
    $entry = Join-Path $root 'OpenCode Unlimited WARP.cmd'
    $helper = Join-Path $env:TEMP ('oc-warp-relaunch-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $q = [char]34
    $body = "Wait-Process -Id $PID -ErrorAction SilentlyContinue`r`n" +
            "Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c $q$entry$q') -WorkingDirectory '$root' -WindowStyle Hidden`r`n"
    [IO.File]::WriteAllText($helper, $body, (Get-AnsiEncoding))
    Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $helper + '"')) -WindowStyle Hidden -ErrorAction Stop | Out-Null
    Log 'relaunching panel'
    $script:ReallyExit = $true
    $notifyIcon.Visible = $false
    $form.Close()
  } catch {
    Log "relaunch failed: $($_.Exception.Message)"
    [Windows.Forms.MessageBox]::Show("Could not relaunch: $($_.Exception.Message)", 'OpenCode Unlimited WARP')
  }
}

$script:StatusLastAt = [int64]0
$script:StatusIntervalSec = 5
$script:GatewayState = ''
$script:Probe = $null

function Start-StatusProbe {
  if ($script:Probe) { return }
  $cli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
  $stateFile = $wgcfStateFile
  $gwPort = 8090
  try {
    $epFile = Join-Path $root 'wgcf-accounts\endpoints.json'
    if (Test-Path -LiteralPath $epFile) {
      $ep = Get-Content -LiteralPath $epFile -Raw | ConvertFrom-Json
      if ($ep.gatewayPort -match '^\d+$') { $gwPort = [int]$ep.gatewayPort }
    }
  } catch {}
  $ps = [System.Management.Automation.PowerShell]::Create()
  $null = $ps.AddScript({
    param($cli, $stateFile, $gwPort, $usqueFile)
    function Invoke-BoundWarpStatus {
      param([string]$Exe)
      $stem = Join-Path ([IO.Path]::GetTempPath()) ('oc-panel-warp-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
      $outFile = $stem + '.out'
      $errFile = $stem + '.err'
      try {
        $p = Start-Process -FilePath $Exe -ArgumentList @('--accept-tos', 'status') -WindowStyle Hidden -PassThru `
              -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        if (-not $p.WaitForExit(5000)) {
          try { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } catch {}
          return ''
        }
        $text = ''
        foreach ($f in @($outFile, $errFile)) {
          try { $text += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch {}
        }
        return $text
      } finally {
        try { Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue } catch {}
      }
    }
    $warp = 'unknown'
    if (Test-Path -LiteralPath $cli) {
      try {
        $s = Invoke-BoundWarpStatus $cli
        if ($s -match 'Status update:\s*Connected') { $warp = 'Connected' } elseif ($s) { $warp = 'Disconnected' } else { $warp = 'error' }
      } catch { $warp = 'error' }
    } else { $warp = 'not installed' }
    $wgcf = 'Stopped'
    $active = ''
    try {
      $svc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction SilentlyContinue
      if ($svc -and $svc.Status -eq 'Running') { $wgcf = 'Running' }
      if (Test-Path -LiteralPath $stateFile) {
        $st = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
        $active = [string]$st.active
      }
    } catch {}
    # Parse the health body even on 503: exhausted exits still return valid JSON.
    $gw = 'down'
    try {
      $req = [Net.HttpWebRequest]::Create('http://127.0.0.1:' + $gwPort + '/healthz')
      $req.Timeout = 2000
      $req.Proxy = $null
      $resp = $null
      try { $resp = $req.GetResponse() }
      catch [Net.WebException] { $resp = $_.Exception.Response }
      if ($resp) {
        $sr = New-Object IO.StreamReader($resp.GetResponseStream())
        $bodyText = $sr.ReadToEnd()
        $sr.Dispose()
        $resp.Close()
        try {
          $j = $bodyText | ConvertFrom-Json
          if ($j.ready) { $gw = 'up' } else { $gw = 'not ready' }
        } catch { $gw = 'down' }
      }
    } catch {}
    # usque is the app-only lane: enabled in state AND its exits are alive.
    $usque = 'off'
    $usqueLive = 0
    $usqueTotal = 0
    $usquePort = 0
    try {
      if (Test-Path -LiteralPath $usqueFile) {
        $uq = Get-Content -LiteralPath $usqueFile -Raw | ConvertFrom-Json
        $exits = @($uq.exits)
        $usqueTotal = $exits.Count
        if ($uq.enabled) {
          $alive = @{}
          foreach ($pr in @(Get-Process -Name 'usque' -ErrorAction SilentlyContinue)) { $alive[[int]$pr.Id] = $true }
          foreach ($ex in $exits) {
            if ($ex.healthy -and $alive.ContainsKey([int]$ex.pid)) {
              $usqueLive++
              if ($usquePort -eq 0 -and [int]$ex.port -gt 0) { $usquePort = [int]$ex.port }
            }
          }
          $usque = if ($usqueLive -gt 0) { "on $usqueLive/$usqueTotal" } else { 'starting' }
        }
      }
    } catch { $usque = 'error' }
    $ip = ''
    try {
      # The identity must follow the lane that actually owns egress: a usque
      # exit's /64 when the lane is on, else the app-only WARP proxy, else host.
      if ($usquePort -gt 0) {
        $trace = & curl.exe -s --socks5-hostname ('127.0.0.1:' + $usquePort) --connect-timeout 2 --max-time 4 https://www.cloudflare.com/cdn-cgi/trace 2>$null
      } else {
        $trace = & curl.exe -s -x http://127.0.0.1:40000 --connect-timeout 2 --max-time 4 https://www.cloudflare.com/cdn-cgi/trace 2>$null
      }
      foreach ($ln in @($trace)) { if ([string]$ln -match '^ip=(.+)$') { $ip = [string]$Matches[1].Trim(); break } }
      if (-not $ip) {
        $trace = & curl.exe -s --noproxy '*' --connect-timeout 2 --max-time 4 https://www.cloudflare.com/cdn-cgi/trace 2>$null
        foreach ($ln in @($trace)) { if ([string]$ln -match '^ip=(.+)$') { $ip = [string]$Matches[1].Trim(); break } }
      }
    } catch {}
    [pscustomobject]@{ warp = $warp; wgcf = $wgcf; usque = $usque; active = $active; gateway = $gw; ip = $ip }
  })
  $null = $ps.AddArgument($cli)
  $null = $ps.AddArgument($stateFile)
  $null = $ps.AddArgument($gwPort)
  $null = $ps.AddArgument((Join-Path $root 'usque-pool.json'))
  $script:Probe = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
}

function Poll-StatusProbe {
  if (-not $script:Probe) { return }
  $p = $script:Probe
  if (-not $p.Handle.IsCompleted) { return }
  $script:Probe = $null
  try {
    $res = @($p.PS.EndInvoke($p.Handle))
    if ($res.Count -gt 0 -and $res[0]) {
      $r = $res[0]
      $script:GatewayState = [string]$r.gateway
      $script:Health['warp'] = [string]$r.warp
      $newIp = [string]$r.ip
      if ($newIp -and $newIp -ne $script:EgressIp) {
        $script:EgressIp = $newIp
        Get-AppIdentity | Out-Null
        Write-PanelLogLine "EGRESS drift -> $newIp (identity rebound)"
        $script:Health['egress'] = 'changed'
      }
      if ($script:Dirty -and [string]$r.gateway -eq 'up') {
        $script:Dirty = $false
        Write-PanelLogLine 'DIRTY cleared: gateway healthy again'
      }
      $idShort = ''
      try {
        if (Test-Path -LiteralPath $script:IdentityFile) {
          $idShort = ([string](Get-Content -LiteralPath $script:IdentityFile -Raw | ConvertFrom-Json).id) -replace '^warpid_', ''
        }
      } catch {}
      $dirty = if ($script:Dirty) { '[DIRTY] ' } else { '' }
      $lblStatus.Text = "$dirty" + "WARP $($r.warp)   |   wgcf $($r.wgcf)   |   usque $($r.usque)   |   active $($r.active)   |   gateway $($r.gateway)   |   ID $idShort"
    }
  } catch {
    Log "status probe failed: $($_.Exception.Message)"
  } finally {
    try { $p.PS.Dispose() } catch {}
  }
}

function Test-MainPanelRunning {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, 'Local\OpenCodeUnlimited_GUI')
    $got = $false
    try { $got = $m.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { try { $m.ReleaseMutex() } catch {} }
    return -not $got
  } catch { return $false } finally { if ($m) { $m.Dispose() } }
}

function Write-PanelState {
  # The main panel owns panel-state.json while it runs; do not overwrite its
  # scheduler/pending view from this edition.
  if (Test-MainPanelRunning) { return }
  $pending = [pscustomobject]@{ state = 'idle'; label = ''; cmd = '' }
  if ($script:Runner) {
    $pending.state = 'running-background'
    $pending.label = [string]$script:BusyLabel
    $pending.cmd = (@($script:BusyCmd) -join ' ')
  }
  $win = if (-not $form.Visible) { 'hidden' } elseif ($form.WindowState -eq 'Minimized') { 'minimized' } else { 'visible' }
  $obj = [pscustomobject]@{
    ts      = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    pid     = $PID
    edition = 'warp'
    pending = $pending
    window  = $win
  }
  try {
    $dir = Split-Path -Parent $panelStateFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$panelStateFile.tmp"
    ($obj | ConvertTo-Json -Compress -Depth 3) | Set-Content -LiteralPath $tmp -Encoding ASCII -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $panelStateFile -Force -ErrorAction Stop
  } catch {}
}

function Remove-PanelState {
  try {
    if (-not (Test-Path -LiteralPath $panelStateFile)) { return }
    $obj = Get-Content -LiteralPath $panelStateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    if ([int]$obj.pid -eq $PID) { Remove-Item -LiteralPath $panelStateFile -Force -ErrorAction SilentlyContinue }
  } catch {}
}

# ---- window -----------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'OpenCode Unlimited - WARP Connection'
$form.StartPosition = 'CenterScreen'
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'
$form.Size = New-Object System.Drawing.Size(760, 780)
$form.MinimumSize = $form.Size
$form.MaximumSize = $form.Size
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(19, 21, 25)
$form.ForeColor = [System.Drawing.Color]::FromArgb(230, 232, 236)

# system tray: minimize and close hide the panel; the tray icon restores it.
$trayIconImg = $null
try {
  $exe = Get-DirectExe
  if (Test-Path -LiteralPath $exe) { $trayIconImg = [Drawing.Icon]::ExtractAssociatedIcon($exe) }
} catch {}
if (-not $trayIconImg) { $trayIconImg = [Drawing.SystemIcons]::Application }
$form.Icon = $trayIconImg
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Icon = $trayIconImg
$notifyIcon.Text = 'OpenCode Unlimited WARP'
$notifyIcon.Visible = $true
$script:ReallyExit = $false
$script:Restoring = $false

function Show-App {
  # Clear the native minimized state before Show(); a queued Resize would hide
  # the form again otherwise. Drain events while the guard is up.
  $script:Restoring = $true
  $form.Show()
  $form.WindowState = 'Normal'
  [void][WarpTrayWin32]::ShowWindow($form.Handle, 9)
  $form.BringToFront()
  [void][WarpTrayWin32]::SetForegroundWindow($form.Handle)
  $form.Activate()
  [Windows.Forms.Application]::DoEvents()
  $script:Restoring = $false
  Write-PanelState
}

function Check-ShowRequest {
  try {
    if (-not (Test-Path -LiteralPath $script:ShowRequest)) { return }
    Remove-Item -LiteralPath $script:ShowRequest -Force -ErrorAction SilentlyContinue
    Show-App
  } catch {}
}

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$tmiRestore = New-Object System.Windows.Forms.ToolStripMenuItem('Restore')
$tmiRestore.Add_Click({ Show-App })
$tmiExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
$tmiExit.Add_Click({
  $script:ReallyExit = $true
  $notifyIcon.Visible = $false
  $form.Close()
})
$trayMenu.Items.AddRange(@($tmiRestore, $tmiExit))
$notifyIcon.ContextMenuStrip = $trayMenu
$notifyIcon.Add_MouseClick({
  param($sender, $evt)
  if ($evt.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-App }
})
$notifyIcon.Add_DoubleClick({ Show-App })

# ---- theme ------------------------------------------------------------------
$script:FontUi    = New-Object Drawing.Font('Segoe UI', 9)
$script:FontSmall = New-Object Drawing.Font('Segoe UI', 8.25)
$script:FontCaps  = New-Object Drawing.Font('Segoe UI Semibold', 8)
$script:FontTitle = New-Object Drawing.Font('Segoe UI Semibold', 14)
$script:FontLog   = New-Object Drawing.Font('Consolas', 9)

$script:Pal = @{
  Bg       = [Drawing.Color]::FromArgb(19, 21, 25)
  Card     = [Drawing.Color]::FromArgb(29, 32, 38)
  Field    = [Drawing.Color]::FromArgb(22, 25, 30)
  Border   = [Drawing.Color]::FromArgb(52, 58, 68)
  Text     = [Drawing.Color]::FromArgb(232, 235, 240)
  Dim      = [Drawing.Color]::FromArgb(148, 156, 168)
  Accent   = [Drawing.Color]::FromArgb(72, 170, 126)
  AccentBg = [Drawing.Color]::FromArgb(32, 58, 47)
  Hover    = [Drawing.Color]::FromArgb(55, 62, 73)
  Red      = [Drawing.Color]::FromArgb(224, 110, 104)
}

# The stock ComboBox paints a white field and a light arrow button no matter
# what BackColor says, so model selection is a flat button plus a themed menu.
if (-not ('DarkMenuColors' -as [type])) {
  Add-Type -TypeDefinition @"
using System.Drawing;
using System.Windows.Forms;
public class DarkMenuColors : ProfessionalColorTable {
  public override Color ToolStripDropDownBackground { get { return Color.FromArgb(29,32,38); } }
  public override Color MenuBorder { get { return Color.FromArgb(52,58,68); } }
  public override Color MenuItemBorder { get { return Color.FromArgb(52,58,68); } }
  public override Color MenuItemSelected { get { return Color.FromArgb(44,50,60); } }
  public override Color MenuItemSelectedGradientBegin { get { return Color.FromArgb(44,50,60); } }
  public override Color MenuItemSelectedGradientEnd { get { return Color.FromArgb(44,50,60); } }
  public override Color ImageMarginGradientBegin { get { return Color.FromArgb(29,32,38); } }
  public override Color ImageMarginGradientMiddle { get { return Color.FromArgb(29,32,38); } }
  public override Color ImageMarginGradientEnd { get { return Color.FromArgb(29,32,38); } }
  public override Color MenuItemPressedGradientBegin { get { return Color.FromArgb(38,44,53); } }
  public override Color MenuItemPressedGradientEnd { get { return Color.FromArgb(38,44,53); } }
  public override Color CheckBackground { get { return Color.FromArgb(32,58,47); } }
  public override Color CheckSelectedBackground { get { return Color.FromArgb(41,75,60); } }
  public override Color SeparatorDark { get { return Color.FromArgb(52,58,68); } }
  public override Color SeparatorLight { get { return Color.FromArgb(52,58,68); } }
}
"@ -ReferencedAssemblies System.Drawing, System.Windows.Forms
}

$script:CurParent = $form

function New-Card([int]$X, [int]$Y, [int]$W, [int]$H) {
  $c = New-Object System.Windows.Forms.Panel
  $c.Left = $X; $c.Top = $Y; $c.Width = $W; $c.Height = $H
  $c.BackColor = $script:Pal.Card
  $c.Add_Paint({
    param($s, $e)
    $pen = New-Object Drawing.Pen($script:Pal.Border)
    $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
    $pen.Dispose()
  })
  $form.Controls.Add($c)
  return $c
}

function New-Lbl([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $Text; $l.Left = $X; $l.Top = $Y; $l.Width = $W; $l.Height = $H
  $l.ForeColor = $script:Pal.Dim
  $l.Font = $script:FontUi
  $l.AutoEllipsis = $true
  $script:CurParent.Controls.Add($l); return $l
}

function New-Head([string]$Text, [int]$X, [int]$Y, [int]$W) {
  $l = New-Lbl $Text $X $Y $W 16
  $l.Font = $script:FontCaps
  $l.ForeColor = [Drawing.Color]::FromArgb(118, 126, 138)
  return $l
}

function New-Btn([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Kind = 'ghost') {
  $p = $script:Pal
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $Text; $b.Left = $X; $b.Top = $Y; $b.Width = $W; $b.Height = $H
  $b.FlatStyle = 'Flat'
  $b.Font = $script:FontUi
  $b.UseVisualStyleBackColor = $false
  $b.Cursor = [Windows.Forms.Cursors]::Hand
  $b.FlatAppearance.BorderSize = 1
  $b.FlatAppearance.MouseDownBackColor = $p.Field
  switch ($Kind) {
    'primary' {
      $b.BackColor = $p.AccentBg; $b.ForeColor = $p.Text
      $b.FlatAppearance.BorderColor = $p.Accent
      $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(41, 75, 60)
    }
    'tool' {
      $b.BackColor = $p.Card; $b.ForeColor = $p.Dim
      $b.FlatAppearance.BorderColor = $p.Border
      $b.FlatAppearance.MouseOverBackColor = $p.Hover
    }
    'field' {
      $b.BackColor = $p.Field; $b.ForeColor = $p.Text
      $b.FlatAppearance.BorderColor = $p.Border
      $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(30, 34, 41)
    }
    'danger' {
      $b.BackColor = $p.Card; $b.ForeColor = $p.Red
      $b.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(74, 52, 54)
      $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(52, 36, 38)
    }
    default {
      $b.BackColor = $p.Card; $b.ForeColor = $p.Text
      $b.FlatAppearance.BorderColor = $p.Border
      $b.FlatAppearance.MouseOverBackColor = $p.Hover
    }
  }
  $script:CurParent.Controls.Add($b); return $b
}

function New-Picker([int]$X, [int]$Y, [int]$W, [string[]]$Items, [hashtable]$State) {
  $chev = [string][char]0x25BE
  $State.Items = @($Items)
  if (-not $State.SelectedItem) { $State.SelectedItem = [string]$Items[0] }
  $b = New-Btn ($State.SelectedItem + '   ' + $chev) $X $Y $W 28 'field'
  $b.TextAlign = 'MiddleLeft'
  $b.Padding = New-Object Windows.Forms.Padding(10, 0, 0, 0)
  $b.Tag = $State
  $b.Add_Click({
    param($s, $e)
    $st = $s.Tag
    $menu = New-Object Windows.Forms.ContextMenuStrip
    $menu.Renderer = New-Object Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
    $menu.BackColor = $script:Pal.Card
    $menu.ForeColor = $script:Pal.Text
    $menu.ShowImageMargin = $false
    $menu.MaximumSize = New-Object Drawing.Size(0, 420)
    # Event handlers run after this scope returns, so the target lives in script
    # scope; a captured local would be gone by the time the item is clicked.
    $script:PickState = $st
    $script:PickButton = $s
    foreach ($it in @($st.Items)) {
      $mi = New-Object Windows.Forms.ToolStripMenuItem($it)
      $mi.ForeColor = $script:Pal.Text
      $mi.BackColor = $script:Pal.Card
      $mi.Checked = ([string]$it -eq [string]$st.SelectedItem)
      $mi.Add_Click({
        param($ms, $me)
        if (-not $script:PickState) { return }
        $script:PickState.SelectedItem = [string]$ms.Text
        $script:PickButton.Text = $script:PickState.SelectedItem + '   ' + [string][char]0x25BE
      })
      [void]$menu.Items.Add($mi)
    }
    $menu.Show($s, (New-Object Drawing.Point(0, $s.Height)))
  })
  return $b
}

$form.Font = $script:FontUi

# ---- header -----------------------------------------------------------------
$script:CurParent = $form
$title = New-Lbl 'WARP CONNECTION' 18 12 340 30
$title.Font = $script:FontTitle
$title.ForeColor = $script:Pal.Text
$sub = New-Lbl 'gateway + direct lanes . app-only egress' 20 40 340 16
$sub.Font = $script:FontSmall

New-Head 'HEALTH' 470 16 52
$script:HealthDots = @{}
$healthTip = New-Object System.Windows.Forms.ToolTip
$nodeX = 524
foreach ($node in @('lane', 'egress', 'gateway', 'router', 'session')) {
  $dot = New-Object System.Windows.Forms.Panel
  $dot.Left = $nodeX; $dot.Top = 18; $dot.Width = 12; $dot.Height = 12
  $dot.BackColor = [Drawing.Color]::FromArgb(70, 75, 84)
  $dot.Cursor = [Windows.Forms.Cursors]::Help
  $healthTip.SetToolTip($dot, "$node : not checked")
  $script:HealthTip = $healthTip
  $form.Controls.Add($dot)
  $script:HealthDots[$node] = $dot
  $nodeX += 16
}
$lblLane = New-Lbl 'LANE ?' 600 14 140 22
$lblLane.TextAlign = 'MiddleRight'
$lblLane.Font = New-Object Drawing.Font('Segoe UI Semibold', 9)
$lblLane.ForeColor = [Drawing.Color]::FromArgb(160, 160, 165)

# ---- models -----------------------------------------------------------------
$script:CurParent = New-Card 18 62 724 114
New-Head 'MODELS' 14 10 200
New-Head 'DIRECT' 14 44 62
$directItems = @()
foreach ($m in @(Get-Models)) { $directItems += ('opencode/' + $m) }
$script:PickModel = @{ Items = $directItems; SelectedItem = $null }
$bPickModel = New-Picker 82 36 336 $directItems $script:PickModel
$tip = New-Object System.Windows.Forms.ToolTip
$tip.SetToolTip($bPickModel, 'model for the direct opencode/<model> provider')
$bTest = New-Btn 'Test Model' 426 36 110 28 'primary'
$bTest.Add_Click({ Test-DirectModel (Get-SelectedModel) })
$bOpen = New-Btn 'Open OpenCode' 544 36 166 28 'ghost'
$bOpen.Add_Click({ Start-OpenCode })

New-Head 'GATEWAY' 14 80 62
$unlimitedItems = @()
foreach ($m in @(Get-UnlimitedModels)) { $unlimitedItems += $m }
$script:PickUnlimited = @{ Items = $unlimitedItems; SelectedItem = $null }
$bPickUnlimited = New-Picker 82 72 336 $unlimitedItems $script:PickUnlimited
$tip2 = New-Object System.Windows.Forms.ToolTip
$tip2.SetToolTip($bPickUnlimited, 'model for the gateway opencode-unlimited/<model> provider')
$bTestUnlimited = New-Btn 'Test Model' 426 72 110 28 'primary'
$bTestUnlimited.Add_Click({ Test-UnlimitedModel (Get-SelectedUnlimitedModel) })
$lblGwHint = New-Lbl 'via 127.0.0.1:8090' 544 78 166 18
$lblGwHint.Font = $script:FontSmall

# ---- lanes ------------------------------------------------------------------
$script:CurParent = New-Card 18 184 724 74
New-Head 'EGRESS LANES' 14 8 300
$bConnectWarp = New-Btn 'Connect WARP' 14 34 168 28 'primary'
$bConnectWarp.Add_Click({ Start-Engine @('lane-connect', 'warp', '-AppOnly') 'connect WARP' })
$bConnectWgcf = New-Btn 'Connect wgcf' 190 34 168 28 'ghost'
$bConnectWgcf.Add_Click({ Start-Engine @('lane-connect', 'wgcf') 'connect wgcf' })
$bWgcfUse = New-Btn 'wgcf Use (auto)' 366 34 168 28 'ghost'
$bWgcfUse.Add_Click({ Start-Engine @('wgcf-use') 'pick clean wgcf account' })

# Usque lane: MASQUE/HTTP-2 exits over TCP/443, the only egress on networks that
# drop WireGuard UDP 2408. Mirrors the full panel: start sets auto=true (the
# supervisor keeps it up), stop restores the proxy list and WARP.
function Test-PanelElevated {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Get-UsqueLaneOn {
  # Match the engine guard: configured + any live exit. Healthy is a separate
  # signal (the strip and dot show it), not the ownership test - a pid that is
  # alive still owns the loopback port the gateway is pointed at.
  $p = Join-Path $root 'usque-pool.json'
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  try { $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $false }
  if (-not $j.enabled) { return $false }
  foreach ($e in @($j.exits)) {
    if (-not $e) { continue }
    $ep = 0
    if ([int]::TryParse([string]$e.pid, [ref]$ep) -and $ep -gt 0) {
      $proc = Get-Process -Id $ep -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -eq 'usque') { return $true }
    }
  }
  return $false
}

function Get-UsqueLaneInfo {
  $nowSec = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:UsqueInfoCache -and $script:UsqueInfoAt -and ($nowSec - [int64]$script:UsqueInfoAt) -lt 2) { return $script:UsqueInfoCache }
  $info = [pscustomobject]@{ Configured = $false; Enabled = $false; Auto = $false; Target = 6; Mode = 'http2'; Alive = 0; Healthy = 0; Total = 0 }
  $p = Join-Path $root 'usque-pool.json'
  if (-not (Test-Path -LiteralPath $p)) { $script:UsqueInfoCache = $info; $script:UsqueInfoAt = $nowSec; return $info }
  try { $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $script:UsqueInfoCache = $info; $script:UsqueInfoAt = $nowSec; return $info }
  $info.Configured = $true
  $info.Enabled = [bool]$j.enabled
  $info.Auto = [bool]$j.auto
  if ($j.PSObject.Properties['target_count'] -and [int]$j.target_count -gt 0) { $info.Target = [int]$j.target_count }
  elseif ($j.PSObject.Properties['count'] -and [int]$j.count -gt 0) { $info.Target = [int]$j.count }
  if ($j.mode) { $info.Mode = [string]$j.mode }
  $exits = @($j.exits)
  $info.Total = $exits.Count
  foreach ($e in $exits) {
    if (-not $e) { continue }
    $ep = 0
    if ([int]::TryParse([string]$e.pid, [ref]$ep) -and $ep -gt 0) {
      $proc = Get-Process -Id $ep -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -eq 'usque') {
        $info.Alive++
        if ($e.healthy) { $info.Healthy++ }
      }
    }
  }
  $script:UsqueInfoCache = $info
  $script:UsqueInfoAt = $nowSec
  return $info
}

# Lane maintenance and rebuild run as detached children so the panel's single
# runner stays free for operator commands. A maintain pass never restarts the
# gateway and skips busy exits, so this cannot truncate an opencode stream.
function Start-UsqueDetached([string[]]$CmdArgs, [string]$Tag) {
  if (-not (Test-PanelElevated)) { return $false }
  if (-not $CmdArgs -or $CmdArgs.Count -eq 0) { return $false }
  $logDir = Join-Path $root 'wgcf-accounts\logs'
  try { if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null } } catch {}
  $stem = Join-Path $logDir ('usque-' + $Tag)
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $manager + '"')) + @($CmdArgs)
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -PassThru `
          -RedirectStandardOutput ($stem + '.out') -RedirectStandardError ($stem + '.err')
    Write-PanelLogLine ("USQUE $Tag started pid=$($p.Id): $($CmdArgs -join ' ')")
    return $true
  } catch {
    Write-PanelLogLine ("USQUE $Tag launch failed: " + $_.Exception.Message)
    return $false
  }
}

$script:UsqueRebuildAt = [int64]0
$script:UsqueMaintainAt = [int64]0
$script:UsqueMaintSpawnAt = [int64]0

# After a reboot or crash the state still says enabled+auto but every pid is
# dead, and the gateway would boot on dead loopback proxies. Rebuild the lane
# before the gateway serves; usque-pool honours the stored count and mode.
function Maybe-RebuildUsqueLane {
  if (-not (Test-PanelElevated)) { return }
  if ($script:Runner) { return }
  $info = Get-UsqueLaneInfo
  if (-not $info.Configured -or -not $info.Enabled -or -not $info.Auto) { return }
  if ($info.Alive -gt 0) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:UsqueRebuildAt -and ($now - $script:UsqueRebuildAt) -lt 180) { return }
  $script:UsqueRebuildAt = $now
  Log 'usque: lane enabled but no exit is alive; rebuilding'
  [void](Start-UsqueDetached @('usque-pool', [string]$info.Target, [string]$info.Mode, '-SystemImpact') 'rebuild')
}

# One rotation per engine tick keeps a full cycle at rotate_minutes instead of
# two or three times that. Detached, so no modal "command is still running".
function Maybe-MaintainUsqueLane {
  if ($script:Runner) { return }
  $info = Get-UsqueLaneInfo
  if (-not $info.Enabled -or $info.Alive -eq 0) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  # Re-read the state cheaply at most every 30s; spawning a child on every 1s
  # timer tick would be wasteful.
  if ($script:UsqueMaintainAt -and ($now - $script:UsqueMaintainAt) -lt 30) { return }
  $script:UsqueMaintainAt = $now
  $tick = 180
  $last = [int64]0
  try {
    $j = Get-Content -LiteralPath (Join-Path $root 'usque-pool.json') -Raw | ConvertFrom-Json
    $rm = if ($j.PSObject.Properties['rotate_minutes']) { [int]$j.rotate_minutes } else { 15 }
    $n = if ($info.Total -gt 0) { $info.Total } else { 1 }
    if ($rm -gt 0) { $tick = [int][Math]::Ceiling(($rm * 60) / $n) }
    else { $tick = 300 }
    if ($j.PSObject.Properties['last_rotate']) { try { $last = [int64]$j.last_rotate } catch { $last = 0 } }
  } catch {}
  if ($tick -lt 60) { $tick = 60 }
  # Spawn only when a rotation is actually due, measured from the real last
  # rotate so the engine's own spacing gate is always open. A fixed 180s timer
  # drifted against the engine clock and made every second pass skip, stretching
  # the full cycle to ~30 min. Also reconcile a dead/unhealthy exit promptly.
  $due = ($last -le 0 -or ($now - $last) -ge $tick)
  $needReconcile = ($info.Alive -lt $info.Total) -or ($info.Healthy -lt $info.Alive)
  if (-not $due -and -not $needReconcile) { return }
  # Hard floor so a persistently unhealthy exit cannot cause a spawn storm.
  if ($script:UsqueMaintSpawnAt -and ($now - $script:UsqueMaintSpawnAt) -lt 120) { return }
  $script:UsqueMaintSpawnAt = $now
  [void](Start-UsqueDetached @('usque-maintain') 'maintain')
}

function Set-UsqueBtnStyle([bool]$On) {
  if (-not $script:UsqueBtn) { return }
  $p = $script:Pal
  $script:UsqueOn = $On
  $script:UsqueBtn.Text = 'Usque Lane   ' + $(if ($On) { 'ON' } else { 'OFF' })
  $script:UsqueBtn.BackColor = if ($On) { $p.AccentBg } else { $p.Card }
  $script:UsqueBtn.ForeColor = if ($On) { $p.Accent } else { $p.Dim }
  $script:UsqueBtn.FlatAppearance.BorderColor = if ($On) { $p.Accent } else { $p.Border }
}

function Update-UsqueToggle {
  if (-not $script:UsqueBtn) { return }
  $on = Get-UsqueLaneOn
  if ($on -eq $script:UsqueOn) { return }
  Set-UsqueBtnStyle $on
}

$script:UsqueOn = Get-UsqueLaneOn
$script:UsqueBtn = New-Btn 'Usque Lane' 542 34 168 28 'ghost'
Set-UsqueBtnStyle $script:UsqueOn
$script:UsqueBtn.Add_Click({
  # The lane stops/starts the CloudflareWARP service, so it needs the elevated
  # panel (the logon task). Say why instead of failing inside the child.
  if (-not (Test-PanelElevated)) {
    [Windows.Forms.MessageBox]::Show('The usque lane stops and starts the CloudflareWARP service, so it needs the elevated panel (the logon task).', 'OpenCode Unlimited WARP')
    return
  }
  if ($script:UsqueOn) {
    $r = [Windows.Forms.MessageBox]::Show(
      "Stop the usque lane, restore the proxy list and reconnect WARP?`n`nAny request in flight will fail.",
      'OpenCode Unlimited WARP', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    Set-UsqueBtnStyle $false
    Start-Engine @('usque-stop') 'stop usque lane'
  } else {
    $r = [Windows.Forms.MessageBox]::Show(
      "Start the usque lane?`n`nThis stops the CloudflareWARP service (MASQUE over TCP/443), points the gateway at loopback proxies and keeps egress app-only. Any request in flight will fail.",
      'OpenCode Unlimited WARP', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $li = Get-UsqueLaneInfo
    $n = if ($li.Target -gt 0) { [string]$li.Target } else { '6' }
    $mode = if ($li.Mode) { [string]$li.Mode } else { 'http2' }
    Set-UsqueBtnStyle $true
    Start-Engine @('usque-pool', $n, $mode, '-SystemImpact') 'start usque lane (TCP/443 exits)'
  }
})

# ---- rotation ---------------------------------------------------------------
$script:CurParent = New-Card 18 266 724 74
New-Head 'ROTATION' 14 8 300
$bFresh = New-Btn 'Fresh WARP Block' 14 34 168 28 'primary'
$bFresh.Add_Click({ Start-Engine @('warp-fresh', (Get-SelectedModel)) 'fresh WARP block' })
$bForce = New-Btn 'Force WARP (12)' 190 34 168 28 'ghost'
$bForce.Add_Click({ Start-Engine @('warp-force', (Get-SelectedModel), '12') 'force WARP rotation' })
$bWgcfFresh = New-Btn 'wgcf Fresh' 366 34 168 28 'ghost'
$bWgcfFresh.Add_Click({ Start-Engine @('wgcf-fresh', (Get-SelectedModel)) 'wgcf fresh block' })
$bWgcfReg = New-Btn 'wgcf Register' 542 34 168 28 'ghost'
$bWgcfReg.Add_Click({ Start-Engine @('wgcf-register', '10') 'register wgcf accounts' })

# ---- tools ------------------------------------------------------------------
$script:CurParent = New-Card 18 348 724 74
New-Head 'TOOLS' 14 8 200
$bPreflight = New-Btn 'Pre-flight' 14 34 110 28 'tool'
$bPreflight.Add_Click({ Start-Engine @('preflight') 'pre-flight checks' })
$bDiag = New-Btn 'WARP Diag' 131 34 110 28 'tool'
$bDiag.Add_Click({ Start-Engine @('warp-diag') 'WARP diagnostics' })
$bNewId = New-Btn 'New ID' 248 34 110 28 'tool'
$bNewId.Add_Click({
  Clear-AppIdentity
  Start-Engine @('warp-fresh', (Get-SelectedModel)) 'rotate identity and block'
})
$bRotateRetry = New-Btn 'Rotate + Retry' 365 34 110 28 'tool'
$bRotateRetry.Add_Click({
  $model = Get-SelectedModel
  $sid = Get-TestSessionId
  Start-Engine @('warp-fresh', $model, '2') 'rotate WARP block' -Then @{
    CmdArgs = @('warp-test-session', $sid, $model)
    Label = "retry opencode/$model in $sid"
    KeepOutput = $true
  }
})
$bRelaunch = New-Btn 'Relaunch' 482 34 110 28 'tool'
$bRelaunch.Add_Click({ Relaunch-App })
$bDisconnect = New-Btn 'Disconnect' 599 34 110 28 'danger'
$bDisconnect.Add_Click({ Start-Engine @('disconnect') 'disconnect all' })

# ---- gateway ----------------------------------------------------------------
$script:CurParent = New-Card 18 430 724 74
New-Head 'GATEWAY' 14 8 120
$bGwStart = New-Btn 'Start Gateway' 14 34 140 28 'primary'
$bGwStart.Add_Click({
  $script:AutoStartOff = $false
  # Clients point at the :8083 router; bring it up with the gateway so a
  # gateway start never leaves the router dark.
  Start-Engine @('start') 'start gateway' -Then @{ CmdArgs = @('router', 'on'); Label = 'start model router'; KeepOutput = $true }
})
$bGwStop = New-Btn 'Stop Gateway' 162 34 140 28 'ghost'
$bGwStop.Add_Click({
  $script:AutoStartOff = $true
  Start-Engine @('stop') 'stop gateway' -Then @{ CmdArgs = @('router', 'stop'); Label = 'stop model router'; KeepOutput = $true }
})
$lblGwNote = New-Lbl 'auto-starts with the panel' 314 40 220 18
$lblGwNote.Font = $script:FontSmall

# Cancel stays clickable while a command runs; everything else greys out.
$bCancel = New-Btn 'Cancel' 580 34 130 28 'danger'
$bCancel.Add_Click({
  if ($script:Runner) {
    $label = [string]$script:BusyLabel
    $cmd0 = if ($script:BusyCmd.Count -gt 0) { [string]$script:BusyCmd[0] } else { '' }
    Remove-Runner $script:Runner
    $script:Runner = $null
    $script:BusyLabel = ''
    $script:BusyCmd = @()
    $txtOutput.AppendText("--- cancelled ---`r`n")
    Log "cancelled: $label"
    Write-PanelLogLine "CANCEL $label"
    Write-FailureRecord $label 'cancelled by user' (-1)
    $script:Dirty = $true
    if ($label -match 'fresh|rotation|wgcf|connect') { Stop-TunnelCleanup }
    if ($cmd0 -eq 'usque-pool' -or $cmd0 -eq 'usque-stop') { Stop-UsqueCleanup }
    Update-BusyUi
    Update-UsqueToggle
  }
})

$script:ActionButtons = @($bPickModel, $bTest, $bPickUnlimited, $bTestUnlimited,
                          $bConnectWarp, $bConnectWgcf, $bWgcfUse, $script:UsqueBtn,
                          $bFresh, $bForce, $bWgcfFresh, $bWgcfReg,
                          $bPreflight, $bDiag, $bNewId, $bRotateRetry, $bRelaunch, $bDisconnect,
                          $bGwStart, $bGwStop)

# ---- status / hint / console ------------------------------------------------
$script:CurParent = $form
$lblStatus = New-Lbl 'WARP: checking...' 18 512 724 20
$lblStatus.Font = New-Object Drawing.Font('Segoe UI', 9)
$lblStatus.ForeColor = [Drawing.Color]::FromArgb(206, 212, 220)
$lblHint = New-Lbl 'Direct + gateway WARP models. Lane connects are app-only.' 18 534 724 18
$script:HintIdle = $lblHint.Text
$script:HintColor = $lblHint.ForeColor

$script:CurParent = New-Card 18 558 724 176
New-Head 'OUTPUT' 14 8 100
$txtOutput = New-Object System.Windows.Forms.TextBox
$txtOutput.Multiline = $true; $txtOutput.ReadOnly = $true; $txtOutput.ScrollBars = 'Vertical'
$txtOutput.Left = 14; $txtOutput.Top = 28; $txtOutput.Width = 696; $txtOutput.Height = 138
$txtOutput.BackColor = [System.Drawing.Color]::FromArgb(15, 17, 20)
$txtOutput.ForeColor = [System.Drawing.Color]::FromArgb(200, 207, 216)
$txtOutput.BorderStyle = 'None'
$txtOutput.Font = $script:FontLog
$txtOutput.Add_Paint({
  param($s, $e)
  $pen = New-Object Drawing.Pen($script:Pal.Border)
  $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
  $pen.Dispose()
})
$script:CurParent.Controls.Add($txtOutput)

$script:BusySince = [int64]0
$script:BootRetryUntil = [int64]0
$script:BootRetryLast = [int64]0
$script:NotReadySince = [int64]0
$script:AutoStartOff = $false

# Match the full panel: the logon autostart opens this panel, not the gateway,
# so bring the gateway up on launch. `start` is instant and idempotent; the
# gateway is fail-closed, so an offline start just exits and the next tick
# retries. No link test and no expiry: a laptop opened without a connection
# still comes up on its own once WARP can register. Stop sets AutoStartOff.
function Maybe-StartGateway {
  if ($script:AutoStartOff) { return }
  if ($script:Runner) { return }
  if ($script:GatewayState -eq 'up') { $script:NotReadySince = [int64]0; return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:GatewayState -eq 'not ready') {
    # A configured usque lane with no live exit is on dead loopback proxies;
    # restarting the gateway cannot repair that. Let the lane rebuild own it.
    $li = Get-UsqueLaneInfo
    if ($li.Enabled -and $li.Alive -eq 0) { $script:NotReadySince = $now; return }
    # Alive but burning exits: give WARP time to register, then restart once
    # instead of leaving the board at 503 forever.
    if (-not $script:NotReadySince) { $script:NotReadySince = $now; return }
    if (($now - $script:NotReadySince) -lt 180) { return }
    $script:NotReadySince = [int64]0
    $script:BootRetryLast = $now
    Log 'startup: gateway stuck not ready for 180s; restarting'
    Start-Engine @('restart') 'startup: restart stuck gateway'
    return
  }
  $script:NotReadySince = [int64]0
  if ($script:BootRetryLast -and ($now - $script:BootRetryLast) -lt 60) { return }
  $script:BootRetryLast = $now
  Start-Engine @('start') 'startup: start gateway' -Then @{ CmdArgs = @('router', 'on'); Label = 'start model router'; KeepOutput = $true }
}

function Update-BusyUi {
  if (-not $script:Runner) {
    if ($script:FailureHint) {
      $lblHint.Text = "LAST FAILURE: $($script:FailureHint)"
      $lblHint.ForeColor = [Drawing.Color]::FromArgb(240, 120, 100)
    } else {
      $lblHint.Text = $script:HintIdle
      $lblHint.ForeColor = $script:HintColor
    }
    foreach ($b in $script:ActionButtons) { $b.Enabled = $true }
    return
  }
  $elapsed = [int64]([DateTimeOffset]::Now.ToUnixTimeSeconds() - $script:BusySince)
  $text = [string]$script:Runner.Text
  $lines = if ($text) { ([regex]::Matches($text, '\r?\n')).Count + 1 } else { 0 }
  $lblHint.Text = "WORKING: $($script:BusyLabel)  |  ${elapsed}s  |  $lines output lines"
  $lblHint.ForeColor = [Drawing.Color]::FromArgb(255, 190, 90)
  foreach ($b in $script:ActionButtons) { $b.Enabled = $false }
}
$script:PanelStateAt = [int64]0
$script:HealthAt = [int64]0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
  Check-ShowRequest
  if ($script:Runner) {
    Add-RunnerText $script:Runner.Out 'OutPos'
    Add-RunnerText $script:Runner.Err 'ErrPos'
    if (Runner-Done) { Finish-Runner } else { Update-BusyUi }
  }
  Poll-StatusProbe
  Maybe-RebuildUsqueLane
  Maybe-MaintainUsqueLane
  Maybe-StartGateway
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now -ge ($script:StatusLastAt + $script:StatusIntervalSec)) {
    $script:StatusLastAt = $now
    Start-StatusProbe
  }
  if ($now -ge ($script:PanelStateAt + 3)) {
    $script:PanelStateAt = $now
    Write-PanelState
  }
  if ($now -ge ($script:HealthAt + 30)) {
    $script:HealthAt = $now
    Update-Health
  }
})
$timer.Start()

$form.Add_Resize({
  # Minimize goes to the tray, not the taskbar. The guard stops the Resize that
  # Show-App provokes from hiding the form again.
  if ($script:Restoring) { return }
  if ($form.WindowState -eq 'Minimized') { $form.Hide(); Write-PanelState }
})

$form.Add_FormClosing({
  param($sender, $e)
  if (-not $script:ReallyExit) {
    # Close hides to the tray; Exit on the tray menu is the only real quit.
    $e.Cancel = $true
    $form.Hide()
    Write-PanelState
    return
  }
  $timer.Stop()
  if ($script:Runner) {
    $label = [string]$script:BusyLabel
    $cmd0 = if ($script:BusyCmd.Count -gt 0) { [string]$script:BusyCmd[0] } else { '' }
    Remove-Runner $script:Runner
    $script:Runner = $null
    $script:BusyLabel = ''
    $script:BusyCmd = @()
    if ($label -match 'fresh|rotation|wgcf|connect') { Stop-TunnelCleanup }
    if ($cmd0 -eq 'usque-pool' -or $cmd0 -eq 'usque-stop') { Stop-UsqueCleanup }
  }
  if ($script:Probe) {
    try { $script:Probe.PS.Stop() } catch {}
    try { $script:Probe.PS.Dispose() } catch {}
    $script:Probe = $null
  }
  Remove-PanelState
  try { $notifyIcon.Visible = $false; $notifyIcon.Dispose() } catch {}
  try { Remove-Item -LiteralPath $script:ShowRequest -Force -ErrorAction SilentlyContinue } catch {}
  try { if ($script:HaveMutex) { $mutex.ReleaseMutex() } } catch {}
})
$txtOutput.AppendText("WARP Connection ready. Direct opencode/<model> and gateway opencode-unlimited/<model> available.`r`n")
Start-StatusProbe
Maybe-RebuildUsqueLane
Maybe-StartGateway
Update-Health
# Application.Run keeps the message loop alive after Hide(); ShowDialog would
# return as soon as the form is hidden and take the whole panel down with it.
[Windows.Forms.Application]::Run($form)
