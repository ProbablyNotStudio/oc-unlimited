<#
  OpenCode Unlimited - simple button panel for the oc2api gateway.

  Double-click "OpenCode Unlimited.cmd" to launch.
  Every command from the README is a button here.
#>
[CmdletBinding()]
param([switch]$NoConsole)

# A second launch never kills the running panel; it asks it to come forward
# instead. The instance mutex below is the single authority.

# Relaunch into a windowless process on first run. Hiding the console HWND is
# not enough under Windows Terminal (it keeps a visible tab), so start a child
# with CreateNoWindow and exit this one - restore then shows only the GUI.
if (-not $NoConsole -and $PSCommandPath -and (Test-Path $PSCommandPath)) {
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -NoConsole'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [void][System.Diagnostics.Process]::Start($psi)
    return
  } catch {
    # fall through and run in-process if relaunch fails
  }
}

# hide any console window that still exists - no flash, no foreground popup
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class Win32 {
  [DllImport("kernel32.dll")]
  public static extern IntPtr GetConsoleWindow();
  [DllImport("user32.dll")]
  public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")]
  public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")]
  public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")]
  public static extern bool IsWindowVisible(IntPtr hWnd);
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [DllImport("user32.dll")]
  public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern int GetClassName(IntPtr hWnd, StringBuilder name, int count);
  [DllImport("user32.dll")]
  public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")]
  public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
  [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
  public static extern int SetWindowTheme(IntPtr hWnd, string pszSubAppName, string pszSubIdList);
  [DllImport("dwmapi.dll")]
  public static extern int DwmSetWindowAttribute(IntPtr hWnd, int attr, ref int value, int size);
}
'@ -ErrorAction SilentlyContinue
try {
  $hwnd = [Win32]::GetConsoleWindow()
  if ($hwnd -ne [IntPtr]::Zero) { [void][Win32]::ShowWindow($hwnd, 0) }  # SW_HIDE
} catch {}

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch {
  try { [void][Reflection.Assembly]::Load('System.Net.Http, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b03f5f7f11d50a3a') } catch {}
}
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::SystemAware) } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [Windows.Forms.Application]::SetUnhandledExceptionMode([Windows.Forms.UnhandledExceptionMode]::CatchException) } catch {}

# Some sessions resolve profile paths to 8.3 (e.g. C:\Users\GFAM~1) which can
# throw from PowerShell's provider. Normalize to the real long path.
foreach ($name in 'TEMP','TMP','USERPROFILE','LOCALAPPDATA','APPDATA','HOME') {
  $v = [Environment]::GetEnvironmentVariable($name, 'Process')
  if (-not $v) { continue }
  try {
    $full = [IO.Path]::GetFullPath($v)
    if (Test-Path -LiteralPath $full) { $full = (Get-Item -LiteralPath $full -Force).FullName }
    if ($full -and $full -ne $v) { [Environment]::SetEnvironmentVariable($name, $full, 'Process') }
  } catch {}
}
$script:Root = $null
try { $script:Root = [IO.Path]::GetFullPath($PSScriptRoot) } catch { $script:Root = $PSScriptRoot }
function Pin-GuiLocation {
  try { [Environment]::CurrentDirectory = $script:Root } catch {}
  try { [System.IO.Directory]::SetCurrentDirectory($script:Root) } catch {}
}
Pin-GuiLocation

# ---------------------------------------------------------------- paths
$script:Root     = Split-Path -Parent $MyInvocation.MyCommand.Path
try { [Environment]::CurrentDirectory = $script:Root } catch {}
try { Set-Location -LiteralPath $script:Root } catch {}
$script:Mgr      = Join-Path $script:Root 'oc2api.ps1'
$script:Loader   = Join-Path $script:Root 'loadtest.ps1'
$script:StateFile= Join-Path $script:Root 'gui-state.json'
$script:ConfigPath = Join-Path $script:Root 'config.json'
$script:ModelsFile = Join-Path $script:Root 'models.txt'
$script:GuiLog     = Join-Path $script:Root 'oc-unlimited-gui.log'
# Durable per-minute request counts survive a gateway restart (oc2api.log does
# not). The free wall is per message per day, so this is the meter that matters.
$script:MessageLedgerFile = Join-Path $script:Root 'wgcf-accounts\message-ledger.jsonl'
$script:MessageLedgerToday = $null
$script:MessageLedgerLastAt = [int64]0
# Learned quota per identity: the message count observed at the first wall and
# the upstream reset time from retryAfterMs. Feeds the pre-warm threshold.
$script:QuotaLearnFile = Join-Path $script:Root 'wgcf-accounts\quota-learn.json'
$script:QuotaLearnWindowSec = 86400
function Get-QuotaIdentity {
  try { $a = [string](Read-WgcfState).active } catch { $a = '' }
  if ($a) { return $a }
  return 'warp'
}
$script:ShowRequest = Join-Path $env:LOCALAPPDATA 'oc-unlimited\gui-show.request'
# Prefer the official local install (~/.opencode/bin, the layout the updater
# recognizes) and fall back to the older hand-placed copy.
$script:Exe = @(
  (Join-Path $env:USERPROFILE '.opencode\bin\opencode.exe'),
  (Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe')
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $script:Exe) { $script:Exe = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe' }
$script:SessionDb= Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
$script:ApiUrl    = 'http://127.0.0.1:8090'
# Windows PowerShell 5.1 on .NET Framework exposes only Environment.TickCount
# (int32, wraps every 49.7 days). TickCount64 silently binds to $null there, which
# turned every throttle check into "0 -lt N" and froze the health probe forever.
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()
function Get-NowMs { return [int64]$script:Clock.ElapsedMilliseconds }
$script:LogPath   = Join-Path $script:Root 'oc2api.log'
$script:WgcfStateFile = Join-Path $script:Root 'wgcf-accounts\state.json'
$script:LaneStateFile = Join-Path $script:Root 'wgcf-accounts\lane-state.json'
$script:PanelStateFile = Join-Path $script:Root 'wgcf-accounts\panel-state.json'
$script:WgcfIdleStreak = 0
# If the dashboard password is not in the environment, pick it up from the local
# secret file (LOCALAPPDATA, outside OneDrive) so the panel can read the gateway's
# live request/stream counts. The password is never stored in config or the repo.
try {
  if (-not $env:OC_UNLIMITED_WEBUI_PASSWORD) {
    $wf = Join-Path $env:LOCALAPPDATA 'oc-unlimited\webui-password'
    if (Test-Path -LiteralPath $wf) {
      $pw = [IO.File]::ReadAllText($wf).Trim()
      if ($pw -and -not $env:OC_UNLIMITED_WEBUI_PASSWORD) { $env:OC_UNLIMITED_WEBUI_PASSWORD = $pw }
    }
  }
} catch {}
# True while a startup restore of the last known wgcf account is running; the
# gateway and the route supervisor wait for it so the tunnel is up first.
$script:ResumeWgcfPending = $false
$script:GuiLogWrites = 0

if (-not (Test-Path $script:Mgr)) {
  [System.Windows.Forms.MessageBox]::Show("oc2api.ps1 not found next to this app.`nExpected: $script:Mgr", 'OpenCode Unlimited') | Out-Null
  exit 1
}

# The elevated panel executes this script. Remember its hash so a file swapped
# out while the panel runs is not silently launched with the High token.
$script:MgrHash = $null
try { $script:MgrHash = (Get-FileHash -LiteralPath $script:Mgr -Algorithm SHA256 -ErrorAction Stop).Hash } catch {}
function Test-MgrUnchanged {
  if (-not $script:MgrHash) { return $true }
  try { return ((Get-FileHash -LiteralPath $script:Mgr -Algorithm SHA256 -ErrorAction Stop).Hash -eq $script:MgrHash) }
  catch { return $false }
}

# A path under the user's profile can be rewritten by any medium-integrity
# process running as that user. Never execute such a binary while elevated.
function Test-UserWritablePath([string]$Path) {
  if (-not $Path) { return $false }
  try { $full = [IO.Path]::GetFullPath($Path) } catch { return $false }
  foreach ($root in @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:TEMP)) {
    if (-not $root) { continue }
    $r = ''
    try { $r = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\' } catch { continue }
    if ($full.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}

# Resolve python once. The panel runs High; a python.exe under the user profile
# would be replaceable by a medium process and turn every DB read into High
# code execution. Cache the absolute path and refuse that case.
$script:PythonExe = $null
$script:PythonResolved = $false
function Get-PythonExe {
  if ($script:PythonResolved) { return $script:PythonExe }
  $script:PythonResolved = $true
  $candidates = @()
  foreach ($name in @('python','python3','py')) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) {
      $p = [string]$cmd.Source; if (-not $p) { $p = [string]$cmd.Path }
      if ($p) { $candidates += $p }
    }
  }
  foreach ($p in @('C:\Program Files\Python312\python.exe','C:\Program Files\Python311\python.exe','C:\Program Files\Python310\python.exe')) {
    if (Test-Path $p) { $candidates += $p }
  }
  foreach ($exe in $candidates | Select-Object -Unique) {
    if ($exe -like '*\Microsoft\WindowsApps\python*.exe') { continue }
    if ((Test-Elevated) -and (Test-UserWritablePath $exe)) {
      Write-GuiLog ("refusing elevated python from user-writable path: " + $exe)
      continue
    }
    $script:PythonExe = $exe
    return $exe
  }
  Write-GuiLog 'python not found - session picker disabled'
  return $null
}

# Bring the already-running panel forward instead of starting a second copy.
function Show-ExistingPanel {
  $script:FoundWin = [IntPtr]::Zero
  $script:FoundScore = [int64]0
  try {
    $cb = [Win32+EnumWindowsProc]{
      param($h, $l)
      if ($h -eq [IntPtr]::Zero -or -not [Win32]::IsWindow($h)) { return $true }
      $cls = New-Object System.Text.StringBuilder 256
      [void][Win32]::GetClassName($h, $cls, 256)
      if ($cls.ToString() -notlike 'WindowsForms10.Window*') { return $true }
      [uint32]$procId = 0
      [void][Win32]::GetWindowThreadProcessId($h, [ref]$procId)
      try { $pname = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { return $true }
      if ($pname -notin @('powershell', 'pwsh')) { return $true }
      # The panel also owns small untitled helper windows (tooltip / notify
      # plumbing) with the same class. A real form has a form-sized rect, so
      # score by area and prefer the titled window. Picking the first match
      # used to restore a 136x39 helper and leave the panel hidden.
      $r = New-Object Win32+RECT
      if (-not [Win32]::GetWindowRect($h, [ref]$r)) { return $true }
      $w = $r.Right - $r.Left
      $ht = $r.Bottom - $r.Top
      if ($w -lt 300 -or $ht -lt 200) { return $true }
      $score = [int64]$w * [int64]$ht
      try {
        $txt = New-Object System.Text.StringBuilder 256
        [void][Win32]::GetWindowText($h, $txt, 256)
        if ($txt.ToString() -like '*OpenCode Unlimited*') { $score += 100000000 }
      } catch {}
      if ($score -gt $script:FoundScore) { $script:FoundScore = $score; $script:FoundWin = $h }
      return $true
    }
    [void][Win32]::EnumWindows($cb, [IntPtr]::Zero)
  } catch {}
  if ($script:FoundWin -eq [IntPtr]::Zero) { return $false }
  try {
    [void][Win32]::ShowWindow($script:FoundWin, 9)   # SW_RESTORE
    [void][Win32]::SetForegroundWindow($script:FoundWin)
  } catch {}
  return $true
}

# One panel per user session. A second launch never kills the first: it
# restores the running window, or drops a request the panel polls.
$script:InstanceMutex = $null
$duplicate = $false
try {
  $mutexName = 'Local\OpenCodeUnlimited_GUI'
  if ($env:OC_UNLIMITED_SELFTEST) { $mutexName += '_test' }
  $createdNew = $false
  # A filtered (medium) token must be able to open the elevated panel's mutex
  # so the duplicate path is detected instead of starting a second GUI.
  $sec = New-Object System.Security.AccessControl.MutexSecurity
  try {
    $everyone = New-Object System.Security.Principal.SecurityIdentifier('S-1-1-0')
    $rule = New-Object System.Security.AccessControl.MutexAccessRule(
      $everyone,
      [System.Security.AccessControl.MutexRights]::FullControl,
      [System.Security.AccessControl.AccessControlType]::Allow)
    $sec.AddAccessRule($rule)
  } catch {}
  $script:InstanceMutex = [System.Threading.Mutex]::new($true, $mutexName, [ref]$createdNew, $sec)
  if (-not $createdNew) { $duplicate = $true }
} catch { $duplicate = $true }
if ($duplicate) {
  # Try a direct restore and always drop the request as well: SetForegroundWindow
  # can fail across integrity levels, and the running panel's 500ms timer will
  # finish the job from the marker.
  [void](Show-ExistingPanel)
  try {
    $reqDir = Split-Path -Parent $script:ShowRequest
    if ($reqDir) { New-Item -ItemType Directory -Force -Path $reqDir | Out-Null }
    Set-Content -LiteralPath $script:ShowRequest -Value ([DateTimeOffset]::Now.ToUnixTimeMilliseconds()) -Encoding ASCII
  } catch {}
  exit 0
}

function Write-GuiLog([string]$m) {
  try {
    $script:GuiLogWrites++
    # Keep the durable log bounded; a crash loop can otherwise fill the disk.
    if (($script:GuiLogWrites % 50) -eq 1 -and (Test-Path $script:GuiLog)) {
      if ((Get-Item -LiteralPath $script:GuiLog).Length -gt 4194304) {
        Move-Item -LiteralPath $script:GuiLog -Destination "$($script:GuiLog).1" -Force
      }
    }
    Add-Content -LiteralPath $script:GuiLog -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8
  } catch {}
}
[Windows.Forms.Application]::add_ThreadException({
  param($sender, $evt)
  Write-GuiLog ("ThreadException: " + $evt.Exception.ToString())
  try { Pin-GuiLocation } catch {}
  try { if ($script:NotifyIcon) { $script:NotifyIcon.ShowBalloonTip(5000, 'OpenCode Unlimited', 'UI error logged (oc-unlimited-gui.log)', 'Warning') } } catch {}
  $evt.Handled = $true
})
[AppDomain]::CurrentDomain.add_UnhandledException({
  param($sender, $evt)
  Write-GuiLog ("UnhandledException: " + $evt.ExceptionObject.ToString())
})

# single source of truth for the API key
$script:ApiKey = 'local-test-key'
function Refresh-ApiKey {
  try {
    if (Test-Path $script:ConfigPath) {
      $cj = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
      if ($cj.server_keys -and @($cj.server_keys).Count -gt 0) { $script:ApiKey = [string]@($cj.server_keys)[0] }
    }
  } catch {}
}
Refresh-ApiKey

# ---------------------------------------------------------------- state
$script:LastFolder = $(if (Test-Path 'C:\opencode') { 'C:\opencode' } else { $script:Root })
$script:MarkedSessions = @()
# Session picker machine state: idle -> loading -> ready|error. Published to
# panel-state.json so `oc2api.ps1 state` can tell "picker failed" (no python /
# DB unreadable) apart from "picker simply has no sessions".
$script:PickerState = 'idle'
$script:PickerDetail = ''
$script:WatchdogOn = $false
$script:AutoScaleOn = $true
# Auto-Rotate: the single toggle over automatic wgcf scheduler rotation.
# Auto-Scale/refill stays independent.
$script:WgcfSchedOn = $false
# Reactive-only rotation: rotate when the lane actually hits a free-usage wall,
# not on a learned budget percentage or tunnel age. No spare is kept ahead of
# need; a rotation that runs out of accounts still registers on demand.
$script:WgcfReactiveOnly = $true
$script:WgcfSchedLastEval = [int64]0
$script:WgcfSchedLastRotate = [int64]0
$script:WgcfHttpClient = $null
$script:WgcfHttpBase = $null
$script:WgcfMonitorDownUntil = [int64]0
# Proactive rotation budget: rotate at the learned message-budget threshold,
# when the account has been live for the max age, or as a reactive 429 backstop.
# A fixed token count is deliberately NOT a trigger: context windows differ per
# model (hy4 1m, deepseek 250k), so tokens cannot stand in for the quota meter.
$script:WgcfMaxAgeSec = 1500
$script:WgcfEvalSec = 10
$script:WgcfMinRotateGapSec = 120
# A 429 on the direct lane is a hard signal to move egress now, so a reactive
# rotation uses a much shorter guard than the proactive token/age path.
$script:WgcfReactiveGapSec = 20
$script:WgcfQuietSec = 8
$script:AutoScaleLastRun = 0
# A thin clean set must be refilled promptly: the ordinary autoscale cadence is
# 10 min, but when clean drops to the low-water mark (or below) a rescan just
# proved blocks are dying, so the scheduler is allowed to recover at this shorter
# interval instead of leaving the direct lane without a fresh block for 10 min.
$script:AutoScaleRefillGapSec = 120
# Audit inventory: keep this many fresh-clean accounts ready for rotation. A 200
# older than the freshness window is stale, not dead, so it does not count.
$script:WgcfCleanTarget = 1
$script:WgcfCleanLowWater = 0
# Pre-warm: at 70% of the live block's age verify one clean spare so the
# rotation at 100% swaps instantly instead of hunting. Gapped so a busy block
# does not re-run the sweep every evaluation.
$script:WgcfPreWarmLastAt = [int64]0
$script:WgcfPreWarmGapSec = 120
$script:WgcfCleanFreshSec = 900
$script:WgcfKeepAccounts = @('account_175', 'account_168')
$script:WgcfAuditLastRun = [DateTimeOffset]::Now.ToUnixTimeSeconds()
# Periodic re-verification of accounts already stored as clean. Userspace probes
# (wireproxy) never touch the live tunnel, so this can refresh the inventory on
# a fixed cadence and retire a /64 that has since turned 429 or gone dark.
$script:WgcfRescanIntervalSec = 180
$script:WgcfRescanBatch = 8
$script:WgcfRescanLastRun = [DateTimeOffset]::Now.ToUnixTimeSeconds()
$script:WatchdogMisses = 0
$script:WatchdogWasUp = $false
$script:TaskCleanup = @()
$script:ModelsSyncLast = 0
$script:BootRetryUntil = 0
$script:BootRetryLast = 0

# ---------------------------------------------------------------- free-usage resume
# Detect a free-model 429 in the session DB (read-only), wait for a fresh wgcf
# block, then resume the exact session once. Bounded by free-usage-resume.json.
$script:FreeUsageResumeOn = $true
$script:FreeUsageSignalMaxAgeSec = 1800
$script:FreeUsageAttemptCap = 3
$script:FreeUsageCooldownSec = 60
$script:FreeUsageGraceSec = 20
$script:FreeUsageChainResetSec = 300
$script:FreeUsageRotateGapSec = 30
# How many egress rotations one walled message may buy. A fresh WARP identity
# or wgcf /64 clears the daily allocation, so a few tries are worth it; past
# that the wall is a time window, not a block, and hammering registration churn
# only burns Cloudflare's hourly cap. The signal carries retryAfterMs, so the
# loop then waits for that reset and resumes by itself.
$script:FreeUsageRotateAttemptCap = 3
# Resume this long after the upstream reset time so a clock skew does not land
# the retry a second before the window opens.
$script:FreeUsageResetSlackSec = 60
# A resume child that never exits must not wedge detection forever.
$script:FreeUsageResumeStartCapSec = 1800
$script:FreeUsageScanSec = 10
# One clock for the free-usage machine: every decision reads this seam, so a
# harness can freeze or step time without the real wall clock leaking in.
function Get-FreeUsageNow { return [DateTimeOffset]::Now.ToUnixTimeSeconds() }
$script:FreeUsageLastScan = [int64]0
$script:FreeUsageLedgerMaxAgeSec = 86400
$script:FreeUsageResumePrompt = 'Continue the task from where it stopped. If it is not finished, keep working without asking questions. When it is done, give the final results of the task, then finish with exactly this line: TASK DONE'
$script:FreeUsageLedgerFile = Join-Path $script:Root 'free-usage-resume.json'
$script:FreeUsageBusy = $false
$script:FreeUsageBusySession = ''
$script:FreeUsageRotateLastAt = [int64]0
# Free-usage rotation retries back off when a run does not land a clean block.
# Without this a dead probe path re-runs a full serial scan every gap (~35s),
# which is the "wait for the whole wgcf process" stall. Reset on a real advance.
$script:FreeUsageRotateGapCur = $script:FreeUsageRotateGapSec
$script:FreeUsageRotateBackoffMaxSec = 300
$script:FreeUsageRotateEpoch = [int64]-1
$script:FreeUsageResumePreemptLastAt = [int64]0
# Egress recovery gate: after a free-limit/429 the direct lane is dead until a
# rotation lands a new /64. Background sweeps (rescan/audit/parallel) and a
# second rotation would only compete for the tunnel lock and burn the dead
# block, so they are held until the lane provably moved. The gateway, the
# recovery rotation, and every user action stay live - a gate that could trap
# the panel would be worse than the storm it prevents. In-memory only: a panel
# restart forgets it, so nothing can stay stuck.
$script:EgressRecoveryOn = $true
$script:EgressRecoveryMaxSec = 300
$script:EgressRecoveryProbeGapSec = 15
$script:EgressRecoveryLogGapSec = 60
$script:EgressRecovery = $null
$script:FreeUsageResumeStartedAt = [int64]0
$script:FreeUsageResumeProc = $null
$script:FreeUsageResumeTask = $null
$script:FreeUsageResumeWrapper = $null
$script:FreeUsageResumeLauncher = $null
$script:FreeUsageResumeOut = ''
$script:FreeUsageResumeErr = ''
if (Test-Path $script:StateFile) {
  try {
    $st = Get-Content $script:StateFile -Raw | ConvertFrom-Json
    if ($st.lastFolder) { $script:LastFolder = $st.lastFolder }
    if ($st.PSObject.Properties.Name -contains 'markedSessions') { $script:MarkedSessions = @($st.markedSessions) }
    if ($st.PSObject.Properties.Name -contains 'watchdog') { $script:WatchdogOn = [bool]$st.watchdog }
    if ($st.PSObject.Properties.Name -contains 'autoScale') { $script:AutoScaleOn = [bool]$st.autoScale }
    if ($st.PSObject.Properties.Name -contains 'wgcfScheduler') { $script:WgcfSchedOn = [bool]$st.wgcfScheduler }
    if ($st.PSObject.Properties.Name -contains 'freeUsageResume') { $script:FreeUsageResumeOn = [bool]$st.freeUsageResume }
  } catch {}
}
# A persisted scheduler must not fire the instant the panel opens: wait a full
# eval interval, and hold the first rotation for the whole min-gap so a startup
# wgcf resume has time to settle before the direct lane can be rotated away.
if ($script:WgcfSchedOn) {
  $script:WgcfSchedLastEval = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $script:WgcfSchedLastRotate = $script:WgcfSchedLastEval
}
if (-not $script:MarkedSessions) { $script:MarkedSessions = @() }
$script:Pending = $null
# A user click made while another manager command runs is queued instead of
# dropped. Background timers dedupe by argv, so a queued command never piles up.
$script:MgrQueue = New-Object System.Collections.ArrayList
$script:MgrQueueMax = 8
$script:SupervisorCheckLast = 0
$script:SupervisorElevationWarned = $false

$models = @()
if (Test-Path $script:ModelsFile) {
  $models = @(Get-Content $script:ModelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
}
if ($models.Count -eq 0) {
  $models = @(
    'deepseek-v4.1-flash-free',
    'big-pickle',
    'glm-5.3-flash-free',
    'mimo-v2.6-flash-free',
    'beam-free',
    'crouton-alpha-free',
    'flint-40b-free',
    'nemotron-3.5-lightning-free',
    'nemotron-3.5-super-vl-free'
  )
}
$script:KnownModels = @($models)
# Ids the real `opencode` client actually serves. Used only to spot sessions
# pinned to a model that no longer exists (the old bogus `opencode/d` probes).
$script:RealModelIds = @()
try {
  if (Test-Path $script:Exe) {
    $rm = & $script:Exe models 2>$null
    $script:RealModelIds = @($rm | Where-Object { $_ -match '^opencode/' } | ForEach-Object { ($_ -split '/', 2)[1] })
  }
} catch {}
if ($script:RealModelIds.Count -eq 0) { $script:RealModelIds = @($models) }

# The picker value is only trusted when it matches a known model; anything else
# (a stale or bogus value) falls back to deepseek so it is never handed to the
# backend or, worse, to the opencode client.
function Get-SelectedModel {
  $v = if ($combo -and $combo.SelectedItem) { $combo.SelectedItem.ToString() } else { '' }
  if ($v -and ($script:KnownModels -contains $v)) { return $v }
  return 'deepseek-v4.1-flash-free'
}

# ---------------------------------------------------------------- theme
$C = @{
  Bg      = [Drawing.Color]::FromArgb(13,14,18)
  Panel   = [Drawing.Color]::FromArgb(23,25,32)
  Card    = [Drawing.Color]::FromArgb(23,25,32)
  Card2   = [Drawing.Color]::FromArgb(31,34,44)
  Panel2  = [Drawing.Color]::FromArgb(31,34,44)
  Field   = [Drawing.Color]::FromArgb(11,12,16)
  Text    = [Drawing.Color]::FromArgb(232,235,242)
  Dim     = [Drawing.Color]::FromArgb(138,143,163)
  Green   = [Drawing.Color]::FromArgb(62,207,142)
  Red     = [Drawing.Color]::FromArgb(242,109,109)
  Yellow  = [Drawing.Color]::FromArgb(242,193,78)
  Blue    = [Drawing.Color]::FromArgb(91,141,239)
  Border  = [Drawing.Color]::FromArgb(38,42,53)
  Border2 = [Drawing.Color]::FromArgb(52,57,72)
}
$fontUI   = New-Object Drawing.Font('Segoe UI', 9)
$fontBtn  = New-Object Drawing.Font('Segoe UI', 9)
$fontBtnS = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
$fontMono = New-Object Drawing.Font('Consolas', 9)
$fontBig  = New-Object Drawing.Font('Segoe UI', 12, [Drawing.FontStyle]::Bold)
$fontHdr  = New-Object Drawing.Font('Segoe UI', 8, [Drawing.FontStyle]::Bold)

# ---------------------------------------------------------------- ui
$form = New-Object Windows.Forms.Form
$form.Text            = 'OpenCode Unlimited'
$form.ClientSize      = New-Object Drawing.Size(940, 880)
$form.BackColor       = $C.Bg
$form.ForeColor       = $C.Text
$form.Font            = $fontUI
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox     = $false
$form.MinimizeBox     = $true
$form.AutoScaleDimensions = New-Object Drawing.SizeF(96, 96)
$form.AutoScaleMode   = 'Dpi'
$form.AutoScroll      = $false
$form.StartPosition   = 'CenterScreen'
$form.KeyPreview      = $true
try { $form.Icon = [Drawing.Icon]::ExtractAssociatedIcon($script:Exe) } catch {}

# shortcut helper card (top-right, subtle)

# system tray icon - minimize to tray instead of taskbar clutter
$trayIconImg = $null
try { if (Test-Path $script:Exe) { $trayIconImg = [Drawing.Icon]::ExtractAssociatedIcon($script:Exe) } } catch {}
if (-not $trayIconImg) { $trayIconImg = [Drawing.SystemIcons]::Application }
$form.Icon = $trayIconImg
$notifyIcon = New-Object Windows.Forms.NotifyIcon
$notifyIcon.Icon = $trayIconImg
$notifyIcon.Text = 'OpenCode Unlimited'
$notifyIcon.Visible = $true
$script:NotifyIcon = $notifyIcon

function Show-App {
  # Restore must clear the native minimized state and let queued Resize
  # events drain while the guard is still up, or the minimize handler
  # immediately hides the form again.
  $script:Restoring = $true
  $form.Show()
  $form.WindowState = 'Normal'
  [void][Win32]::ShowWindow($form.Handle, 9)   # SW_RESTORE
  $form.BringToFront()
  [void][Win32]::SetForegroundWindow($form.Handle)
  $form.Activate()
  $notifyIcon.Visible = $true
  [Windows.Forms.Application]::DoEvents()
  $script:Restoring = $false
}

# A second launch drops this marker when it cannot reach the window directly.
function Check-ShowRequest {
  try {
    if (-not (Test-Path -LiteralPath $script:ShowRequest)) { return }
    Remove-Item -LiteralPath $script:ShowRequest -Force -ErrorAction SilentlyContinue
    Show-App
  } catch {}
}

$trayMenu = New-Object Windows.Forms.ContextMenuStrip
$tmiRestore = New-Object Windows.Forms.ToolStripMenuItem('Restore')
$tmiRestore.Add_Click({ Show-App })
$tmiDash = New-Object Windows.Forms.ToolStripMenuItem('Dashboard')
$tmiDash.Add_Click({ Start-Process 'http://127.0.0.1:8081'; Log 'opened dashboard in browser' })
$tmiStatus = New-Object Windows.Forms.ToolStripMenuItem('Status')
$tmiStatus.Add_Click({ Run-Mgr @('status') 'status' })
$tmiSep1 = New-Object Windows.Forms.ToolStripSeparator
$tmiStart = New-Object Windows.Forms.ToolStripMenuItem('Start Gateway')
$tmiStart.Add_Click({ Invoke-GatewayStart })
$tmiStop = New-Object Windows.Forms.ToolStripMenuItem('Stop Gateway')
$tmiStop.Add_Click({ if (Confirm-Action 'Stop') { $script:WatchdogWasUp = $false; Invoke-GatewayStop } })
$tmiRestart = New-Object Windows.Forms.ToolStripMenuItem('Restart Gateway')
$tmiRestart.Add_Click({ if (Confirm-Action 'Restart') { Invoke-GatewayStart 'restart gateway' 'restart' } })
$tmiRelaunch = New-Object Windows.Forms.ToolStripMenuItem('Relaunch App')
$tmiRelaunch.Add_Click({ Restart-App })
$tmiFreeUsage = New-Object Windows.Forms.ToolStripMenuItem(('Free-usage resume: ' + $(if ($script:FreeUsageResumeOn) { 'On' } else { 'Off' })))
$tmiFreeUsage.Add_Click({
  $script:FreeUsageResumeOn = -not $script:FreeUsageResumeOn
  $tmiFreeUsage.Text = 'Free-usage resume: ' + $(if ($script:FreeUsageResumeOn) { 'On' } else { 'Off' })
  Save-FolderState
  Log ('free-usage resume ' + $(if ($script:FreeUsageResumeOn) { 'enabled' } else { 'disabled' }))
})
$tmiSep2 = New-Object Windows.Forms.ToolStripSeparator
$tmiExit = New-Object Windows.Forms.ToolStripMenuItem('Exit')
$tmiExit.Add_Click({
  # Exit only closes this panel. The gateway (and the optional queue proxy)
  # keep running so the next launch reuses them instead of restarting the
  # session. Closing the window itself still hides to tray.
  $tmiExit.Enabled = $false
  $tmiExit.Text = 'Closing panel...'
  Log 'Exit: panel closed; gateway left running for reuse'
  $script:ReallyExit = $true
  $notifyIcon.Visible = $false
  $form.Close()
})
$trayMenu.Items.AddRange(@($tmiRestore, $tmiDash, $tmiStatus, $tmiSep1, $tmiStart, $tmiStop, $tmiRestart, $tmiRelaunch, $tmiFreeUsage, $tmiSep2, $tmiExit))
$notifyIcon.ContextMenuStrip = $trayMenu
$notifyIcon.Add_MouseClick({
  param($sender, $evt)
  if ($evt.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-App }
})
$notifyIcon.Add_DoubleClick({ Show-App })

# auto-start on boot: prefer an elevated logon task; fall back to a Startup
# shortcut (which cannot elevate) when the task is not registered.
$startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$startupShortcut = Join-Path $startupDir 'OpenCode Unlimited.lnk'
$bootTaskName = 'OpenCode Unlimited'
$hasBootTask = $false
try { $hasBootTask = [bool](Get-ScheduledTask -TaskName $bootTaskName -ErrorAction Stop) } catch {}
if ($hasBootTask) {
  Remove-Item $startupShortcut -Force -ErrorAction SilentlyContinue
} elseif (-not (Test-Path $startupShortcut)) {
  try {
    $ws = New-Object -ComObject WScript.Shell
    $shortcut = $ws.CreateShortcut($startupShortcut)
    $shortcut.TargetPath = 'powershell.exe'
    $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ($script:Root + '\oc-unlimited-gui.ps1') + '"'
    $shortcut.WorkingDirectory = $script:Root
    $shortcut.IconLocation = $script:Exe
    $shortcut.Save()
  } catch {}
}

# Minimize behaves like any normal window: it stays in the taskbar and the
# button restores it. Closing (X) hides to the tray so the gateway keeps
# running; the tray icon brings the panel back.
$script:ReallyExit = $false
$script:Relaunching = $false
$script:Restoring = $false

# closing the window hides to tray; use the tray Exit item to actually quit
$form.Add_FormClosing({
  param($sender, $e)
  if (-not $script:ReallyExit) {
    $e.Cancel = $true
    $form.WindowState = 'Normal'
    $form.Hide()
    $notifyIcon.Visible = $true
  }
})

function New-Btn {
  param([string]$Text, [int]$X, [int]$Y, [int]$W = 150, [int]$H = 32, $Color = $null)
  $b = New-Object Windows.Forms.Button
  $b.Text = $Text; $b.Location = New-Object Drawing.Point($X, $Y)
  $b.Size = New-Object Drawing.Size($W, $H)
  $b.FlatStyle = 'Flat'
  # Palette: green/blue are filled primaries; red/yellow become outlined tones
  # (dark fill + colored text/border) so destructive/caution reads without a
  # full-color slab; no color is a neutral ghost button.
  $isFill = $Color -and (($Color -eq $C.Green) -or ($Color -eq $C.Blue))
  $isTone = $Color -and (-not $isFill)
  $base = $C.Card
  if ($isFill) {
    $b.Font = $fontBtnS
    $b.BackColor = $Color
    $b.ForeColor = [Drawing.Color]::FromArgb(13,14,18)
    $b.FlatAppearance.BorderColor = $Color
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb([Math]::Min(255,$Color.R+22), [Math]::Min(255,$Color.G+22), [Math]::Min(255,$Color.B+22))
    $b.FlatAppearance.MouseDownBackColor = $Color
  } elseif ($isTone) {
    # Outlined tone: a visible tint of the accent over the card, not a near-
    # invisible outline. Border is 2px so red/yellow read as real buttons.
    $b.Font = $fontBtnS
    $b.ForeColor = $Color
    $b.BackColor = [Drawing.Color]::FromArgb(
      [int]($Color.R * 0.20 + $base.R * 0.80),
      [int]($Color.G * 0.20 + $base.G * 0.80),
      [int]($Color.B * 0.20 + $base.B * 0.80))
    $b.FlatAppearance.BorderColor = $Color
    $b.FlatAppearance.BorderSize = 2
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(
      [int]($Color.R * 0.32 + $base.R * 0.68),
      [int]($Color.G * 0.32 + $base.G * 0.68),
      [int]($Color.B * 0.32 + $base.B * 0.68))
    $b.FlatAppearance.MouseDownBackColor = $b.BackColor
  } else {
    $b.Font = $fontBtn
    $b.BackColor = $C.Card2
    $b.ForeColor = $C.Text
    $b.FlatAppearance.BorderColor = $C.Border2
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(40,44,56)
    $b.FlatAppearance.MouseDownBackColor = $C.Field
  }
  $b.Cursor = 'Hand'
  $b.UseVisualStyleBackColor = $false
  $b.Region = New-Object System.Drawing.Region((New-RoundedPath 0 0 ($W - 1) ($H - 1) 7))
  $form.Controls.Add($b)
  return $b
}

# Toggle buttons read as state, not actions: a leading dot + green/dim text.
function Set-ToggleStyle($Btn, [string]$Label, [bool]$On) {
  $dot = [char]0x25CF
  $Btn.Text = "$Label  $dot " + $(if ($On) { 'On' } else { 'Off' })
  $Btn.Font = $fontBtnS
  $Btn.BackColor = $C.Card2
  $Btn.ForeColor = if ($On) { $C.Green } else { $C.Dim }
  $Btn.FlatAppearance.BorderColor = if ($On) { $C.Green } else { $C.Border2 }
}

# Cancel stays enabled and visible at all times; it lights up red while a
# command is running and falls back to a neutral ghost when idle.
function Set-CancelActive([bool]$Active) {
  $b = $script:CancelBtn
  if (-not $b) { return }
  $base = $C.Card
  if ($Active) {
    $b.Font = $fontBtnS
    $b.ForeColor = $C.Red
    $b.BackColor = [Drawing.Color]::FromArgb(
      [int]($C.Red.R * 0.20 + $base.R * 0.80),
      [int]($C.Red.G * 0.20 + $base.G * 0.80),
      [int]($C.Red.B * 0.20 + $base.B * 0.80))
    $b.FlatAppearance.BorderColor = $C.Red
    $b.FlatAppearance.BorderSize = 2
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(
      [int]($C.Red.R * 0.32 + $base.R * 0.68),
      [int]($C.Red.G * 0.32 + $base.G * 0.68),
      [int]($C.Red.B * 0.32 + $base.B * 0.68))
  } else {
    $b.Font = $fontBtn
    $b.ForeColor = $C.Text
    $b.BackColor = $C.Card2
    $b.FlatAppearance.BorderColor = $C.Border2
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(40,44,56)
  }
}

function New-Lbl {
  param([string]$Text, [int]$X, [int]$Y, [int]$W = 200, [int]$H = 16, $Color = $null, [drawing.font]$F = $null)
  $l = New-Object Windows.Forms.Label
  $l.Text = $Text; $l.Location = New-Object Drawing.Point($X, $Y)
  $l.Size = New-Object Drawing.Size($W, $H)
  $l.ForeColor = if ($Color) { $Color } else { $C.Text }
  $l.Font = if ($F) { $F } else { $fontUI }
  $l.BackColor = $C.Card
  $form.Controls.Add($l)
  return $l
}

# ---------------------------------------------------------------- ui chrome
$script:Cards = @()
function New-RoundedPath([int]$x, [int]$y, [int]$w, [int]$h, [int]$r) {
  $path = New-Object System.Drawing.Drawing2D.GraphicsPath
  $d = $r * 2
  $path.AddArc($x, $y, $d, $d, 180, 90)
  $path.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
  $path.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
  $path.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
  $path.CloseFigure()
  return $path
}

function New-Card {
  param([string]$Title, [int]$X, [int]$Y, [int]$W, [int]$H, $Accent = $null)
  $p = New-Object Windows.Forms.Panel
  $p.Location = New-Object Drawing.Point($X, $Y)
  $p.Size = New-Object Drawing.Size($W, $H)
  $p.BackColor = $C.Card
  $p.BorderStyle = 'None'
  $p.Tag = $C.Border
  $p.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $path = New-RoundedPath 1 1 ($s.Width - 2) ($s.Height - 2) 14
    if ($s.Tag) {
      $pen = New-Object Drawing.Pen($s.Tag, 1)
      $g.DrawPath($pen, $path)
      $pen.Dispose()
    }
    $path.Dispose()
  })
  $reg = New-RoundedPath 0 0 ($W - 1) ($H - 1) 14
  $p.Region = New-Object System.Drawing.Region($reg)
  $form.Controls.Add($p)
  $script:Cards += $p
  if ($Title) {
    $t = New-Object Windows.Forms.Label
    $t.Text = $Title.ToUpper()
    $t.Location = New-Object Drawing.Point(18, 12)
    $t.AutoSize = $true
    $t.ForeColor = $C.Dim
    $t.Font = $fontHdr
    $t.BackColor = $C.Card
    $p.Controls.Add($t)
  }
  if ($Accent) {
    $bar = New-Object Windows.Forms.Panel
    $bar.Location = New-Object Drawing.Point(5, 17)
    $bar.Size = New-Object Drawing.Size(3, 14)
    $bar.BackColor = $Accent
    $p.Controls.Add($bar)
  }
  return $p
}

# --- status card
$statusPanel = New-Card '' 20 16 900 64 $C.Green

$dot = New-Object Windows.Forms.Label
$dot.Text = [char]0x25CF; $dot.Font = New-Object Drawing.Font('Segoe UI', 15)
$dot.Location = New-Object Drawing.Point(42, 28); $dot.Size = New-Object Drawing.Size(24, 28)
$dot.ForeColor = $C.Dim; $dot.BackColor = $C.Card
$form.Controls.Add($dot)

$lblState = New-Object Windows.Forms.Label
$lblState.Text = 'checking...'; $lblState.Font = $fontBig
$lblState.Location = New-Object Drawing.Point(74, 16); $lblState.Size = New-Object Drawing.Size(620, 24)
$lblState.ForeColor = $C.Text; $lblState.BackColor = $C.Card
$form.Controls.Add($lblState)

$lblInfo = New-Object Windows.Forms.Label
$lblInfo.Text = ''; $lblInfo.Font = $fontMono
$lblInfo.Location = New-Object Drawing.Point(74, 40); $lblInfo.Size = New-Object Drawing.Size(600, 47)
$lblInfo.ForeColor = $C.Dim; $lblInfo.BackColor = $C.Card
$form.Controls.Add($lblInfo)

$lblElevation = New-Object Windows.Forms.Label
$lblElevation.Text = 'Elevated: checking'
$lblElevation.Font = New-Object Drawing.Font('Consolas', 8)
$lblElevation.Location = New-Object Drawing.Point(700, 20); $lblElevation.Size = New-Object Drawing.Size(190, 16)
$lblElevation.TextAlign = 'MiddleRight'
$lblElevation.ForeColor = $C.Dim; $lblElevation.BackColor = $C.Card
$form.Controls.Add($lblElevation)

$lblOcVer = New-Object Windows.Forms.Label
$lblOcVer.Text = 'opencode: checking'
$lblOcVer.Font = New-Object Drawing.Font('Consolas', 8)
$lblOcVer.Location = New-Object Drawing.Point(700, 38); $lblOcVer.Size = New-Object Drawing.Size(190, 16)
$lblOcVer.TextAlign = 'MiddleRight'
$lblOcVer.ForeColor = $C.Dim; $lblOcVer.BackColor = $C.Card
$form.Controls.Add($lblOcVer)

# --- gateway card
New-Card 'Gateway' 20 88 900 80 $C.Green | Out-Null
$bStart = New-Btn 'Start Gateway' 40 120 150 32 $C.Green
$bStart.Add_Click({ Invoke-GatewayStart })
$bStop = New-Btn 'Stop' 198 120 100 32 $C.Red
$bStop.Add_Click({ if (Confirm-Action 'Stop') { $script:WatchdogWasUp = $false; Invoke-GatewayStop } })
$bRest = New-Btn 'Restart' 306 120 110 32 $C.Yellow
$bRest.Add_Click({
  if (Confirm-Action 'Restart') {
    Log 'restart re-registers the gateway internal WARP pool (the agent path)'
    Invoke-GatewayStart 'restart gateway' 'restart'
  }
})
$bDash = New-Btn 'Dashboard' 424 120 120 32
$bDash.Add_Click({ Start-Process 'http://127.0.0.1:8081'; Log 'opened dashboard in browser' })
$bFiles = New-Btn 'Open Folder' 552 120 140 32
$bFiles.Add_Click({ Start-Process $script:Root; Log "opened $script:Root" })
$bLogs = New-Btn 'Show Logs' 700 120 200 32
$bLogs.Add_Click({ Run-Mgr @('logs') 'show logs' })

# --- model card
New-Card 'Model' 20 178 900 80 $C.Blue | Out-Null
$lblM = New-Lbl 'Model' 40 212 56 16 $C.Dim
$combo = New-Object Windows.Forms.ComboBox
$combo.DropDownStyle = 'DropDownList'
$combo.Location = New-Object Drawing.Point(104, 206)
$combo.Size = New-Object Drawing.Size(320, 25)
$combo.BackColor = $C.Field; $combo.ForeColor = $C.Text
$combo.FlatStyle = 'Flat'; $combo.Font = $fontMono
$models | ForEach-Object { [void]$combo.Items.Add($_) }
$combo.SelectedIndex = 0
$form.Controls.Add($combo)
$bTest = New-Btn 'Test Model' 444 204 110 32
$bTest.Add_Click({
  $m = Get-SelectedModel
  Run-Mgr @('test', $m) "test $m"
})
$bDirect = New-Btn 'Direct lane' 562 204 110 32
$bDirect.Add_Click({
  $m = Get-SelectedModel
  Run-Mgr @('direct', $m) "direct lane $m"
})
$bTestAll = New-Btn 'Test All' 680 204 110 32
$bTestAll.Add_Click({
  Run-Mgr @('testall') 'test all models'
})
$bSyncModels = New-Btn 'Sync Models' 798 204 110 32
$bSyncModels.Add_Click({ Run-Mgr @('models-sync') 'sync models' })

# --- session card
New-Card 'Session' 20 268 900 104 $C.Yellow | Out-Null
$lblS = New-Lbl 'Session' 40 302 56 16 $C.Dim
$comboSession = New-Object Windows.Forms.ComboBox
$comboSession.DropDownStyle = 'DropDownList'
$comboSession.Location = New-Object Drawing.Point(104, 296)
$comboSession.Size = New-Object Drawing.Size(320, 25)
$comboSession.BackColor = $C.Field; $comboSession.ForeColor = $C.Text
$comboSession.FlatStyle = 'Flat'; $comboSession.Font = $fontMono
[void]$comboSession.Items.Add('loading sessions...')
$comboSession.SelectedIndex = 0
$form.Controls.Add($comboSession)
$bRefSess = New-Btn 'Refresh' 444 294 110 32
$bRefSess.Add_Click({ Populate-SessionPicker })
$bEnsure = New-Btn 'Ensure' 562 294 110 32 $C.Yellow
$bEnsure.Add_Click({
  $m = Get-SelectedModel
  Ensure-Ready $m
})
$bRc = New-Btn 'Restart+Continue' 680 294 220 32 $C.Blue
$bRc.Add_Click({
  $sel = $comboSession.SelectedIndex
  if ($sel -lt 0 -or $sel -ge $script:Sessions.Count) { Log 'no session selected'; return }
  $s = $script:Sessions[$sel]
  $m = Get-SelectedModel
  Restart-Continue $s.Id $script:LastFolder $m $s
})
$chkCont = New-Object Windows.Forms.CheckBox
$chkCont.Text = 'continue last session'
$chkCont.Location = New-Object Drawing.Point(104, 330)
$chkCont.Size = New-Object Drawing.Size(220, 20)
$chkCont.ForeColor = $C.Text; $chkCont.BackColor = $C.Card
$chkCont.FlatStyle = 'Flat'
$form.Controls.Add($chkCont)

# --- opencode card
New-Card 'OpenCode' 20 382 900 80 $C.Blue | Out-Null
$bOpen = New-Btn 'Open OpenCode' 40 414 170 32 $C.Blue
$bOpen.Add_Click({ Invoke-OpenCodeCard })
$bOpenElevated = New-Btn 'Open Elevated (Admin)' 218 414 200 32 $C.Yellow
$bOpenElevated.Add_Click({ Invoke-OpenCodeCard -Elevated })
$bMark = New-Btn 'Mark Active' 426 414 130 32
$bMark.Add_Click({
  $sel = $comboSession.SelectedIndex
  if ($sel -lt 0 -or $sel -ge $script:Sessions.Count) { Log 'no session selected'; return }
  $sid = $script:Sessions[$sel].Id
  $marked = @($script:MarkedSessions)
  if ($marked -contains $sid) {
    $script:MarkedSessions = @($marked | Where-Object { $_ -ne $sid })
    Log "unmarked $((Short-Id $sid))..."
  } else {
    $script:MarkedSessions += $sid
    Log "marked $((Short-Id $sid))... [*]"
  }
  Save-MarkedSessions
  Populate-SessionPicker
  for ($i = 0; $i -lt $script:Sessions.Count; $i++) {
    if ($script:Sessions[$i].Id -eq $sid) { $comboSession.SelectedIndex = $i; break }
  }
})
$bFolder = New-Btn 'Choose Folder...' 564 414 150 32
$bFolder.Add_Click({
  $dlg = New-Object Windows.Forms.FolderBrowserDialog
  $dlg.Description = 'Folder to open OpenCode in'
  if ($script:LastFolder -and (Test-Path $script:LastFolder)) { $dlg.SelectedPath = $script:LastFolder }
  if ($dlg.ShowDialog() -eq 'OK') {
    $script:LastFolder = $dlg.SelectedPath
    Save-FolderState
    Log "folder: $($script:LastFolder)"
  }
})
$bClearSess = New-Btn 'Clear Picker' 722 414 178 32 $C.Red
$bClearSess.Add_Click({
  $r = [Windows.Forms.MessageBox]::Show(
        'Clear the session picker and the marked list?`n`nopencode.db is NOT modified - history stays intact. Use this if the picker looks stale.',
        'OpenCode Unlimited',
        [Windows.Forms.MessageBoxButtons]::YesNo,
        [Windows.Forms.MessageBoxIcon]::Question)
  if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
  $script:MarkedSessions = @()
  Save-FolderState
  $script:Sessions = @()
  $comboSession.Items.Clear()
  [void]$comboSession.Items.Add('no sessions (picker cleared)')
  $comboSession.SelectedIndex = 0
  $script:ActiveSession = $null
  Log 'picker cleared (opencode.db untouched)'
})
$lblOpenHint = New-Lbl 'opens in the folder picked below' 40 446 400 14 $C.Dim

# --- direct-client WARP card. The agent (opencode-unlimited/*) leaves through
# the gateway's internal WARP pool shown in the status card. These controls
# rotate only the direct opencode/<model> lane on the system route.
New-Card 'Direct-client WARP (opencode lane)' 20 472 900 160 $C.Green | Out-Null
$bFresh = New-Btn 'Fresh WARP Block' 40 510 130 32 $C.Green
$bFresh.Add_Click({
  $m = Get-SelectedModel
  Run-Mgr @('warp-fresh', $m) "fresh WARP block (verify with $m)"
})
$bForceWarp = New-Btn 'Force WARP' 176 510 136 32 $C.Green
$bForceWarp.Add_Click({
  $m = Get-SelectedModel
  Run-Mgr @('warp-force', $m, '12') "force WARP rotation until clean (verify with $m)"
})
$lblHint = New-Lbl 'direct lane only' 748 518 150 16 $C.Dim
$x = 40
foreach ($pair in @(
  @{Text='wgcf Download';  Cmd='wgcf-download'; Color=$C.Yellow; W=130},
  @{Text='wgcf Register';  Cmd='wgcf-register'; Color=$C.Yellow; W=130},
  @{Text='wgcf Fresh';     Cmd='wgcf-fresh';    Color=$C.Green; W=130}
)) {
  $b = New-Btn $pair.Text $x 554 $pair.W 32 $pair.Color
  if ($pair.Cmd -eq 'wgcf-register') {
    $b.Add_Click({
      Log 'registering wgcf WARP accounts (10)...'
      Run-Mgr @('wgcf-register', '10') 'register wgcf accounts'
    })
  } elseif ($pair.Cmd -eq 'wgcf-fresh') {
    $b.Add_Click({
      $m = Get-SelectedModel
      # "Fresh" means a different block even when the current one is still clean
      # (wgcf-fresh intentionally short-circuits there). wgcf-next forces a
      # distinct /64, so the button always produces a visible rotation.
      Run-Mgr @('wgcf-next', $m) "wgcf fresh block ($m)"
    })
  } else {
    $cmdName = $pair.Cmd
    $b.Add_Click({ Run-Mgr @($cmdName) $cmdName }.GetNewClosure())
  }
  $x += ($pair.W + 8)
}

# Desktop unlock: clears the OpenCode Desktop LOCAL free-limit lock from
# drafts.sqlite (state rows). That lock outlives the real upstream wall and
# keeps the app blocked even when the upstream serves again - UI state
# repair, never quota bypass.
$bUnlock = New-Btn 'Unlock Desktop' 454 554 130 32
$bUnlock.Add_Click({ Run-Mgr @('desktop-unlock') 'desktop unlock' })

# Lane connect: the direct-client egress lane in one click, the counterpart of
# the Usque toggle next to it. Explicit, never silent: Connect WARP restores the
# system WARP client (and takes the route back from a wgcf tunnel), Connect wgcf
# puts the recorded WireGuard account on the wire - which disconnects warp-cli,
# so openhop's App-Only proxy goes away until WARP is connected again. Both
# verify warp=on instead of trusting "Connected".
$bLaneWarp = New-Btn 'Connect WARP' 40 592 150 32 $C.Green
$bLaneWarp.Add_Click({ Run-Mgr @('lane-connect', 'warp', '-AppOnly') 'connect WARP lane (app-only)' })
$bLaneWgcf = New-Btn 'Connect wgcf' 198 592 150 32
$bLaneWgcf.Add_Click({ Run-Mgr @('lane-connect', 'wgcf') 'connect wgcf lane' })
$bDisconnect = New-Btn 'Disconnect' 356 592 120 32 $C.Red
$bDisconnect.Add_Click({
  $r = [Windows.Forms.MessageBox]::Show(
    "Disconnect all lanes (WARP/wgcf/usque/app proxy)?`n`nActive requests may fail.",
    'OpenCode Unlimited', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
  if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
  Run-Mgr @('disconnect') 'disconnect all lanes'
})

# Usque lane toggle: swaps the gateway between its internal WARP pool and the
# usque MASQUE/TCP-443 exits, the only egress that works on networks dropping
# WireGuard UDP 2408. Start sets auto=true (supervisor keeps it up); stop sets
# auto=false (lane stays off until started again).
function Get-UsqueLaneOn {
  $p = Join-Path $script:Root 'usque-pool.json'
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  try { $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $false }
  if (-not $j.enabled) { return $false }
  foreach ($e in @($j.exits)) {
    $ep = 0
    if ($e -and [int]::TryParse([string]$e.pid, [ref]$ep) -and $ep -gt 0) {
      $proc = Get-Process -Id $ep -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -eq 'usque') { return $true }
    }
  }
  return $false
}
function Update-UsqueToggle {
  if (-not $script:UsqueBtn) { return }
  $info = Get-UsqueLaneInfo
  $on = [bool]($info.Enabled -and $info.Alive -gt 0)
  if ($on -eq $script:UsqueOn) { return }
  $script:UsqueOn = $on
  Set-ToggleStyle $script:UsqueBtn 'Usque Lane' $on
}
$script:UsqueOn = $false
$u0 = Get-UsqueLaneInfo; $script:UsqueOn = [bool]($u0.Enabled -and $u0.Alive -gt 0)
$script:UsqueRebuildAt = [int64]0
$script:UsqueMaintainAt = [int64]0
$script:UsqueMaintSpawnAt = [int64]0

function Get-UsqueLaneInfo {
  $nowMs = Get-NowMs
  if ($script:UsqueInfoCache -and ($nowMs - $script:UsqueInfoCacheAt) -lt 2000) { return $script:UsqueInfoCache }
  $info = [pscustomobject]@{ Configured = $false; Enabled = $false; Auto = $false; Target = 6; Mode = 'http2'; Alive = 0; Healthy = 0; Total = 0 }
  $p = Join-Path $script:Root 'usque-pool.json'
  if (-not (Test-Path -LiteralPath $p)) { $script:UsqueInfoCache = $info; $script:UsqueInfoCacheAt = $nowMs; return $info }
  try { $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $script:UsqueInfoCache = $info; $script:UsqueInfoCacheAt = $nowMs; return $info }
  $info.Configured = $true; $info.Enabled = [bool]$j.enabled; $info.Auto = [bool]$j.auto
  if ($j.PSObject.Properties['target_count'] -and [int]$j.target_count -gt 0) { $info.Target = [int]$j.target_count }
  elseif ($j.PSObject.Properties['count'] -and [int]$j.count -gt 0) { $info.Target = [int]$j.count }
  if ($j.mode) { $info.Mode = [string]$j.mode }
  $exits = @($j.exits); $info.Total = $exits.Count
  foreach ($e in $exits) {
    if (-not $e) { continue }; $ep = 0
    if ([int]::TryParse([string]$e.pid, [ref]$ep) -and $ep -gt 0) {
      $proc = Get-Process -Id $ep -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -eq 'usque') { $info.Alive++; if ($e.healthy) { $info.Healthy++ } }
    }
  }
  $script:UsqueInfoCache = $info; $script:UsqueInfoCacheAt = $nowMs
  return $info
}

function Test-UsqueLaneOwned {
  $info = Get-UsqueLaneInfo
  return [bool]($info.Configured -and $info.Enabled -and ($info.Alive -gt 0 -or $info.Auto))
}

function Start-UsqueDetached([string[]]$CmdArgs, [string]$Tag) {
  if (-not (Test-Elevated)) { return $false }
  if (-not $CmdArgs -or $CmdArgs.Count -eq 0) { return $false }
  $logDir = Join-Path $script:Root 'wgcf-accounts\logs'
  try { if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null } } catch {}
  $stem = Join-Path $logDir ('usque-' + $Tag)
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $script:Mgr + '"')) + @($CmdArgs)
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput ($stem + '.out') -RedirectStandardError ($stem + '.err')
    Log ("usque $Tag started pid=$($p.Id): $($CmdArgs -join ' ')"); return $true
  } catch { Log ("usque $Tag launch failed: " + $_.Exception.Message); return $false }
}

function Maybe-RebuildUsqueLane {
  if (-not (Test-Elevated) -or $script:Pending) { return }
  $info = Get-UsqueLaneInfo
  if (-not $info.Configured -or -not $info.Enabled -or -not $info.Auto -or $info.Alive -gt 0) { return }
  if (Test-ActiveEgressRecovery) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:UsqueRebuildAt -and ($now - $script:UsqueRebuildAt) -lt 180) { return }
  $script:UsqueRebuildAt = $now
  Log 'usque: lane enabled but no exit is alive; rebuilding'
  [void](Start-UsqueDetached @('usque-pool', [string]$info.Target, [string]$info.Mode, '-SystemImpact') 'rebuild')
}

function Maybe-MaintainUsqueLane {
  if ($script:Pending) { return }
  $info = Get-UsqueLaneInfo
  if (-not $info.Enabled -or $info.Alive -eq 0) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:UsqueMaintainAt -and ($now - $script:UsqueMaintainAt) -lt 30) { return }
  $script:UsqueMaintainAt = $now
  $tick = 180; $last = [int64]0
  try {
    $j = Get-Content -LiteralPath (Join-Path $script:Root 'usque-pool.json') -Raw | ConvertFrom-Json
    $rm = if ($j.PSObject.Properties['rotate_minutes']) { [int]$j.rotate_minutes } else { 15 }
    $n = if ($info.Total -gt 0) { $info.Total } else { 1 }
    $tick = if ($rm -gt 0) { [int][Math]::Ceiling(($rm * 60) / $n) } else { 300 }
    if ($j.PSObject.Properties['last_rotate']) { try { $last = [int64]$j.last_rotate } catch { $last = 0 } }
  } catch {}
  if ($tick -lt 60) { $tick = 60 }
  $due = ($last -le 0 -or ($now - $last) -ge $tick)
  $needReconcile = ($info.Alive -lt $info.Total) -or ($info.Healthy -lt $info.Alive)
  if ((-not $due -and -not $needReconcile) -or ($script:UsqueMaintSpawnAt -and ($now - $script:UsqueMaintSpawnAt) -lt 120)) { return }
  $script:UsqueMaintSpawnAt = $now
  [void](Start-UsqueDetached @('usque-maintain') 'maintain')
}
$script:UsqueBtn = New-Btn 'Usque Lane' 750 554 150 32
Set-ToggleStyle $script:UsqueBtn 'Usque Lane' $script:UsqueOn
$script:UsqueBtn.Add_Click({
  # The lane stops/starts the CloudflareWARP service, so a filtered panel
  # cannot own it; say why instead of failing inside the child.
  if (-not (Test-Elevated)) { Log 'usque lane toggle needs an elevated panel (logon task)'; return }
  if ($script:UsqueOn) {
    $r = [Windows.Forms.MessageBox]::Show(
      "Stop the usque lane, restore the direct proxy list and reconnect WARP?`n`nAny request in flight will fail.",
      'OpenCode Unlimited', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $script:UsqueOn = $false
    Set-ToggleStyle $script:UsqueBtn 'Usque Lane' $false
    Run-Mgr @('usque-stop') 'stop usque lane'
  } else {
    $n = '6'
    $mode = 'http2'
    try {
      $p = Join-Path $script:Root 'usque-pool.json'
      if (Test-Path -LiteralPath $p) {
        $j = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($j.PSObject.Properties['target_count'] -and [int]$j.target_count -gt 0) { $n = [string][int]$j.target_count }
        elseif ($j.PSObject.Properties['count'] -and [int]$j.count -gt 0) { $n = [string][int]$j.count }
        if ($j.mode) { $mode = [string]$j.mode }
      }
    } catch {}
    $r = [Windows.Forms.MessageBox]::Show(
      "Start the usque lane ($n x $mode, TCP/443, system impact)?`n`nThis stops/starts the CloudflareWARP service.",
      'OpenCode Unlimited', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Question)
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $script:UsqueOn = $true
    Set-ToggleStyle $script:UsqueBtn 'Usque Lane' $true
    Run-Mgr @('usque-pool', $n, $mode, '-SystemImpact') "start usque lane ($n x $mode, TCP/443 exits)"
  }
})
# Our Free Model sidecar toggle. Default OFF: the panel never starts it by
# itself, and the lamp mirrors the live /health answer. OmniRoute may own the
# same service; the launcher's mutex keeps the two from double-starting.
function Initialize-OfmHealthClient {
  if ($script:OfmHealthClient) { return $script:OfmHealthClient }
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.UseProxy = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(1)
  $script:OfmHealthClient = $client
  return $client
}

function ConvertFrom-OfmHealthResponse($r) {
  if (-not $r.IsSuccessStatusCode) { return $false }
  $j = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
  return ([bool]$j.ok -and [string]$j.service -eq 'our-free-model-standalone')
}

function Get-OfmOn {
  try {
    $c = Initialize-OfmHealthClient
    $r = $c.GetAsync('http://127.0.0.1:18900/health').GetAwaiter().GetResult()
    try { return (ConvertFrom-OfmHealthResponse $r) } finally { $r.Dispose() }
  } catch { return $false }
}
$script:OfmHealthClient = $null
$script:OfmHealthTask = $null
$script:OfmHealthStartedAt = [int64]0
$script:OfmCheckAt = [int64]0
# Probe asynchronously: Invoke-RestMethod to a dead loopback port blocked the
# UI thread for ~1s on every 3s status tick.
function Update-OfmToggle {
  if (-not $script:OfmBtn) { return }
  $now = Get-NowMs
  $on = $null
  if ($script:OfmHealthTask) {
    if (-not $script:OfmHealthTask.IsCompleted) {
      if (($now - $script:OfmHealthStartedAt) -lt 5000) { return }
      $script:OfmHealthTask = $null
      $script:OfmCheckAt = $now
      try { if ($script:OfmHealthClient) { $script:OfmHealthClient.Dispose() } } catch {}
      $script:OfmHealthClient = $null
      return
    }
    $task = $script:OfmHealthTask
    $script:OfmHealthTask = $null
    try {
      $r = $task.GetAwaiter().GetResult()
      try { $on = ConvertFrom-OfmHealthResponse $r } finally { $r.Dispose() }
    } catch {
      $on = $false
      try { if ($script:OfmHealthClient) { $script:OfmHealthClient.Dispose() } } catch {}
      $script:OfmHealthClient = $null
    }
  } elseif (($now - $script:OfmCheckAt) -ge 5000) {
    $script:OfmCheckAt = $now
    try {
      $c = Initialize-OfmHealthClient
      $script:OfmHealthTask = $c.GetAsync('http://127.0.0.1:18900/health')
      $script:OfmHealthStartedAt = $now
      return
    } catch {
      $on = $false
      try { if ($script:OfmHealthClient) { $script:OfmHealthClient.Dispose() } } catch {}
      $script:OfmHealthClient = $null
    }
  } else { return }
  if ($null -eq $on) { return }
  if ($on -eq $script:OfmOn) { return }
  $script:OfmOn = $on
  Set-ToggleStyle $script:OfmBtn 'Our Free Model' $on
}
$script:OfmOn = Get-OfmOn
$script:OfmBtn = New-Btn 'Our Free Model' 314 510 170 32
Set-ToggleStyle $script:OfmBtn 'Our Free Model' $script:OfmOn
$script:OfmBtn.Add_Click({
  if ($script:OfmOn) {
    $r = [Windows.Forms.MessageBox]::Show(
      "Disconnect Our Free Model?`n`nAnything using it (OmniRoute, OpenCode our-free-model/*) fails until it is started again.",
      'OpenCode Unlimited', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $script:OfmOn = $false
    Set-ToggleStyle $script:OfmBtn 'Our Free Model' $false
    Run-Mgr @('ofm-stop') 'disconnect Our Free Model'
  } else {
    $script:OfmOn = $true
    Set-ToggleStyle $script:OfmBtn 'Our Free Model' $true
    Run-Mgr @('ofm-start') 'connect Our Free Model'
  }
})
# Rotation controls: Auto-Rotate is the single master switch over the wgcf
# scheduler (Auto-Scale/refill stays separate); Force Rotate preempts any
# in-flight command and rotates the direct lane now.
$bAutoRotate = New-Btn 'Auto-Rotate' 484 510 110 32
Set-ToggleStyle $bAutoRotate 'Auto-Rotate' ([bool]$script:WgcfSchedOn)
$bAutoRotate.Add_Click({
  $script:WgcfSchedOn = -not $script:WgcfSchedOn
  Set-ToggleStyle $bAutoRotate 'Auto-Rotate' ([bool]$script:WgcfSchedOn)
  Save-FolderState
  if ($script:WgcfSchedOn) {
    $script:WgcfSchedLastEval = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $script:WgcfSchedLastRotate = $script:WgcfSchedLastEval
    Log 'auto-rotate started (rotate at learned budget / 25 min, idle-only)'
  } else { Log 'auto-rotate stopped' }
})
$bForceRotate = New-Btn 'Force Rotate' 600 510 140 32 $C.Green
$bForceRotate.Add_Click({ Invoke-ForceRotate })
# Build the account picker rows: name + last known status. Mirrors the scoring
# in oc2api.ps1 Wgcf-List (burn cool-down 10m, quarantine 3 consecutive ACT/ERR
# within 6h). The running panel cannot call into oc2api.ps1 synchronously, so the
# two files/logs are read directly here; keep the constants in step if changed.
function Get-WgcfAccountRows {
  $acctDir = Join-Path $script:Root 'wgcf-accounts'
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $cooldown = 600
  $quarantine = 21600
  $active = ''
  $method = ''
  try {
    $st = Get-Content (Join-Path $acctDir 'state.json') -Raw | ConvertFrom-Json
    $active = [string]$st.active
    if ($st.PSObject.Properties.Name -contains 'method') { $method = [string]$st.method }
  } catch {}
  # Mirror Wgcf-List's liveness rule: state.json is trusted only when its tunnel
  # is actually Running and warp-cli is not Connected; otherwise the row is STALE.
  $activeLive = $false
  if ($active) {
    if ($method -eq 'wireguard') {
      $svc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction SilentlyContinue
      $activeLive = [bool]($svc -and $svc.Status -eq 'Running')
    }
    if ($activeLive) {
      $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
      if (Test-Path $warpExe) {
        $ws = (& $warpExe --accept-tos status 2>&1 | Out-String)
        if ($ws -match 'Status update:\s*Connected') { $activeLive = $false }
      }
    }
  }

  # Identity epoch: a recycled index is re-registered under the same name, so
  # any burn/attempt row older than the account's current credential files
  # describes a previous identity and must not colour the picker. Mirrors
  # oc2api.ps1 Get-AccountEpochMap.
  $epoch = @{}
  foreach ($ed in @(Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue)) {
    if ($ed.Name -notmatch '^account_\d+$') { continue }
    $ef = Join-Path $ed.FullName 'wgcf-account.toml'
    if (-not (Test-Path -LiteralPath $ef)) { $ef = Join-Path $ed.FullName 'wgcf-profile.conf' }
    if (-not (Test-Path -LiteralPath $ef)) { continue }
    try { $epoch[$ed.Name] = ([DateTimeOffset](Get-Item -LiteralPath $ef).LastWriteTimeUtc).ToUnixTimeSeconds() } catch {}
  }

  $burnAt = @{}
  $burnsPath = Join-Path $acctDir 'burns.log'
  if (Test-Path $burnsPath) {
    foreach ($line in Get-Content $burnsPath -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      if ($p.Count -ge 3) {
        $v = [int64]0
        if ([int64]::TryParse($p[0], [ref]$v) -and $epoch.ContainsKey($p[1]) -and
            $v -ge [int64]$epoch[$p[1]] -and
            (-not $burnAt.ContainsKey($p[1]) -or $burnAt[$p[1]] -lt $v)) { $burnAt[$p[1]] = $v }
      }
    }
  }

  $attLast = @{}; $attErr = @{}; $attCode = @{}; $attPrefix = @{}
  $attPath = Join-Path $acctDir 'attempts.log'
  if (Test-Path $attPath) {
    foreach ($line in Get-Content $attPath -ErrorAction SilentlyContinue) {
      $p = $line -split "`t"
      if ($p.Count -lt 3) { continue }
      if (-not $epoch.ContainsKey($p[1])) { continue }
      $v = [int64]0
      if (-not [int64]::TryParse($p[0], [ref]$v)) { continue }
      if ($v -lt [int64]$epoch[$p[1]]) { continue }
      if (-not $attLast.ContainsKey($p[1])) { $attLast[$p[1]] = [int64]0; $attErr[$p[1]] = 0 }
      if ($v -ge $attLast[$p[1]]) {
        $attLast[$p[1]] = $v; $attCode[$p[1]] = $p[2]
        $attPrefix[$p[1]] = if ($p.Count -ge 4) { [string]$p[3] } else { '' }
      }
      if ($p[2] -eq 'ACT' -or $p[2] -eq 'ERR') { $attErr[$p[1]] = [int]$attErr[$p[1]] + 1 } else { $attErr[$p[1]] = 0 }
    }
  }
  $freshSec = 900  # mirror $script:AuditFreshnessSec

  $rows = @()
  foreach ($d in (Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^account_\d+$' -and (Test-Path (Join-Path $_.FullName 'wgcf-profile.conf')) } |
      Sort-Object { [int](($_.Name -split '_')[1]) } -Descending)) {
    $n = $d.Name
    $notes = @()
    if ($active -eq $n) { $notes += $(if ($activeLive) { 'ACTIVE' } else { 'STALE' }) }
    if ($burnAt.ContainsKey($n)) {
      $age = [int]($now - $burnAt[$n]); if ($age -lt 0) { $age = 0 }
      if ($age -lt $cooldown) { $notes += ('COOLING {0}m' -f [int]($age / 60)) }
      else { $notes += ('burned {0}m' -f [int]($age / 60)) }
    }
    if ($attLast.ContainsKey($n) -and [int]$attErr[$n] -ge 3 -and (($now - $attLast[$n]) -lt $quarantine)) {
      $notes += 'QUARANTINED'
    }
    if ($notes.Count -eq 0) {
      if ($attCode.ContainsKey($n)) {
        $code = [string]$attCode[$n]
        if ($code -eq '200') {
          $ageSec = if ($attLast[$n] -gt 0) { $now - [int64]$attLast[$n] } else { [int64]::MaxValue }
          if ($ageSec -le $freshSec) {
            $pfx = if ($attPrefix.ContainsKey($n)) { [string]$attPrefix[$n] } else { '' }
            $notes += ('clean ' + $(if ($pfx) { $pfx } else { '(no /64)' }))
          } else { $notes += 'ok' }
        } else { $notes += $code }
      } else {
        $notes += 'untested'
      }
    }
    $tested = ''
    if ($attLast.ContainsKey($n) -and $attLast[$n] -gt 0) {
      $mins = [int](($now - $attLast[$n]) / 60)
      if ($mins -lt 60) {
        $tested = ('{0}m ago' -f $mins)
      } else {
        $hrs = [int]($mins / 60)
        $rem = $mins % 60
        $tested = $(if ($rem -gt 0) { '{0}h {1}m ago' -f $hrs, $rem } else { '{0}h ago' -f $hrs })
      }
    }
    $rows += [pscustomobject]@{ Name = $n; Status = ($notes -join ', '); Tested = $tested }
  }
  return $rows
}

# Split picker rows into the accounts a "Delete all" should remove: everything
# whose last status is not clean, minus the account currently on the wire.
# Pure so the panel handler stays thin and this is directly testable.
function Get-WgcfNonCleanTargets {
  param([object[]]$Rows = @(), [string]$Active = '')
  $targets = New-Object System.Collections.ArrayList
  $kept = 0
  foreach ($row in @($Rows)) {
    if ($null -eq $row) { continue }
    $n = [string]$row.Name
    if (-not $n) { continue }
    if ($Active -and $n -eq $Active) { continue }
    if ([string]$row.Status -match 'clean') { $kept++; continue }
    [void]$targets.Add($n)
  }
  [pscustomobject]@{ Targets = @($targets); KeptClean = $kept }
}

$bWgcfUse = New-Btn 'wgcf Use' 592 554 150 32
$bWgcfUse.Add_Click({
  $rows = @(Get-WgcfAccountRows)
  if ($rows.Count -eq 0) { Log 'no wgcf accounts with profiles'; return }
  $rootPath = $script:Root
  $active = ''
  try { $active = [string](Get-Content (Join-Path $script:Root 'wgcf-accounts\state.json') -Raw | ConvertFrom-Json).active } catch {}
  $activeRow = $rows | Where-Object { $_.Name -eq $active } | Select-Object -First 1
  $activeStatus = if ($activeRow) { [string]$activeRow.Status } elseif ($active) { 'not listed' } else { 'none' }
  $activeLive = [bool]($activeStatus -match 'ACTIVE')
  $pickerState = @{
    Rows = @($rows); Items = $null; Active = $active; ActiveStatus = $activeStatus
    ActiveLive = $activeLive; Activating = ''; ActivatingAt = [int64]0
    Notice = ''; NoticeAt = [int64]0
  }

  $dlg = New-Object Windows.Forms.Form
  $dlg.Text = ('Force wgcf account - current: {0}' -f $(if ($active) { $active } else { 'none' }))
  $dlg.ClientSize = New-Object Drawing.Size(560, 506)
  $dlg.StartPosition = 'CenterScreen'
  $dlg.FormBorderStyle = 'FixedDialog'
  $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
  $dlg.ShowIcon = $false; $dlg.ShowInTaskbar = $false
  $dlg.BackColor = $C.Bg; $dlg.ForeColor = $C.Text; $dlg.Font = $fontUI

  $lbl = New-Object Windows.Forms.Label
  $lbl.Text = 'Pick an account to force onto the wire. Cooling, quarantine and burn history are bypassed; the tunnel is verified and the previous egress restored if the pick cannot carry traffic.'
  $lbl.Location = New-Object Drawing.Point(16, 10); $lbl.Size = New-Object Drawing.Size(528, 34)
  $lbl.ForeColor = $C.Dim; $lbl.BackColor = $C.Bg; $dlg.Controls.Add($lbl)

  # Currently-in-use banner: the one the panel is actually on the wire with.
  $banner = New-Object Windows.Forms.Panel
  $banner.Location = New-Object Drawing.Point(16, 46); $banner.Size = New-Object Drawing.Size(528, 26)
  $banner.BackColor = $C.Card2; $dlg.Controls.Add($banner)
  $accent = New-Object Windows.Forms.Panel
  $accent.Location = New-Object Drawing.Point(0, 0); $accent.Size = New-Object Drawing.Size(4, 26)
  $accent.BackColor = $(if ($activeLive) { $C.Green } elseif ($active) { $C.Red } else { $C.Dim })
  $banner.Controls.Add($accent)
  $lblNow = New-Object Windows.Forms.Label
  $lblNow.Text = ('IN USE:  {0}   [{1}]' -f $(if ($active) { $active } else { 'none' }), $activeStatus)
  $lblNow.Location = New-Object Drawing.Point(12, 0); $lblNow.Size = New-Object Drawing.Size(508, 26)
  $lblNow.TextAlign = 'MiddleLeft'
  $lblNow.Font = $fontBtnS
  $lblNow.ForeColor = $(if ($activeLive) { $C.Green } elseif ($active) { $C.Red } else { $C.Dim })
  $lblNow.BackColor = $C.Card2
  $banner.Controls.Add($lblNow)

  $lblCounts = New-Object Windows.Forms.Label
  $lblCounts.Location = New-Object Drawing.Point(16, 78); $lblCounts.Size = New-Object Drawing.Size(528, 18)
  $lblCounts.ForeColor = $C.Dim; $lblCounts.BackColor = $C.Bg; $dlg.Controls.Add($lblCounts)

  $lblFilter = New-Object Windows.Forms.Label
  $lblFilter.Text = 'Filter'
  $lblFilter.Location = New-Object Drawing.Point(16, 110); $lblFilter.Size = New-Object Drawing.Size(44, 20)
  $lblFilter.ForeColor = $C.Dim; $lblFilter.BackColor = $C.Bg; $dlg.Controls.Add($lblFilter)

  $tbFilter = New-Object Windows.Forms.TextBox
  $tbFilter.Location = New-Object Drawing.Point(62, 108); $tbFilter.Size = New-Object Drawing.Size(482, 24)
  $tbFilter.BackColor = $C.Field; $tbFilter.ForeColor = $C.Text
  $tbFilter.BorderStyle = 'FixedSingle'; $tbFilter.Font = $fontMono
  $dlg.Controls.Add($tbFilter)

  $lv = New-Object Windows.Forms.ListView
  $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $true
  $lv.HideSelection = $false; $lv.GridLines = $false; $lv.HeaderStyle = 'Nonclickable'
  $lv.OwnerDraw = $true; $lv.ShowItemToolTips = $true
  $lv.Location = New-Object Drawing.Point(16, 140); $lv.Size = New-Object Drawing.Size(528, 262)
  $lv.BackColor = $C.Field; $lv.ForeColor = $C.Text
  $lv.BorderStyle = 'FixedSingle'; $lv.Font = $fontMono
  [void]$lv.Columns.Add('Account', 150)
  [void]$lv.Columns.Add('Last status', 260)
  [void]$lv.Columns.Add('Tested', 96)
  $dlg.Controls.Add($lv)

  $hdrBrush = New-Object Drawing.SolidBrush($C.Card2)
  $hdrPen = New-Object Drawing.Pen($C.Border2)
  $hdrColor = $C.Dim
  $selBack = [Drawing.Color]::FromArgb(48, 62, 96)
  $selFore = [Drawing.Color]::FromArgb(236, 240, 248)
  $fieldBack = $C.Field
  $bodyFont = $fontMono

  $lv.Add_DrawColumnHeader({
    param($s, $e)
    $g = $e.Graphics
    $g.FillRectangle($hdrBrush, $e.Bounds)
    $g.DrawLine($hdrPen, $e.Bounds.Left, ($e.Bounds.Bottom - 1), $e.Bounds.Right, ($e.Bounds.Bottom - 1))
    $sf = New-Object Drawing.StringFormat
    $sf.LineAlignment = [Drawing.StringAlignment]::Center
    $sf.FormatFlags = [Drawing.StringFormatFlags]::NoWrap
    $r = New-Object Drawing.RectangleF(($e.Bounds.X + 8), $e.Bounds.Y, ($e.Bounds.Width - 8), $e.Bounds.Height)
    $g.DrawString($e.Header.Text, $bodyFont, (New-Object Drawing.SolidBrush($hdrColor)), $r, $sf)
  }.GetNewClosure())

  $lv.Add_DrawItem({ param($s, $e) $e.DrawDefault = $false }.GetNewClosure())

  $lv.Add_DrawSubItem({
    param($s, $e)
    $g = $e.Graphics
    $bg = if ($e.Item.Selected) { $selBack } else { $e.Item.BackColor }
    $g.FillRectangle((New-Object Drawing.SolidBrush($bg)), $e.Bounds)
    $fg = if ($e.Item.Selected) { $selFore } else { $e.Item.ForeColor }
    $sf = New-Object Drawing.StringFormat
    $sf.LineAlignment = [Drawing.StringAlignment]::Center
    $sf.FormatFlags = [Drawing.StringFormatFlags]::NoWrap
    $r = New-Object Drawing.RectangleF(($e.Bounds.X + 8), $e.Bounds.Y, ($e.Bounds.Width - 12), $e.Bounds.Height)
    $g.DrawString($e.SubItem.Text, $bodyFont, (New-Object Drawing.SolidBrush($fg)), $r, $sf)
  }.GetNewClosure())

  # Re-read every log/state file and rebuild rows in place. Called by the poll
  # timer, the Refresh button and right after a forced activation, so a row
  # turns ACTIVE / burned / COOLING / STALE without reopening the picker.
  $refreshRows = {
    try { $r = @(Get-WgcfAccountRows) } catch { return }
    if ($r.Count -eq 0) { return }
    $st = $pickerState
    $st.Rows = $r
    $rawActive = ''
    try { $rawActive = [string](Get-Content (Join-Path $rootPath 'wgcf-accounts\state.json') -Raw | ConvertFrom-Json).active } catch {}
    $st.Active = $rawActive
    $ar = $r | Where-Object { $_.Name -eq $rawActive } | Select-Object -First 1
    $st.ActiveStatus = if ($ar) { [string]$ar.Status } elseif ($rawActive) { 'not listed' } else { 'none' }
    $st.ActiveLive = [bool]($st.ActiveStatus -match 'ACTIVE')
    # wgcf-use runs out of process, so learn its outcome from the result file.
    # This clears the banner on a refusal (lock busy, not elevated, no egress)
    # that never changed state.json, instead of leaving "activating ..." stale.
    $useResult = $null
    try { $useResult = (Get-Content (Join-Path $rootPath 'wgcf-accounts\use-result.json') -Raw -ErrorAction Stop | ConvertFrom-Json) } catch {}
    if ($st.Activating) {
      $age = [DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$st.ActivatingAt
      $matched = [bool]($useResult -and
        [string]$useResult.account -eq [string]$st.Activating -and
        ([int64]$useResult.ts -ge [int64]$st.ActivatingAt))
      if ($matched) {
        $st.Notice = if ($useResult.ok) { '   ' + $st.Activating + ' is active' } else { '   ' + $st.Activating + ' failed: ' + [string]$useResult.reason }
        $st.NoticeAt = [int64]$useResult.ts
        $st.Activating = ''
      } elseif ($st.Active -eq $st.Activating -or $age -gt 90) { $st.Activating = '' }
    }
    if ($st.Notice -and (([DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$st.NoticeAt) -gt 30)) { $st.Notice = '' }

    $items = New-Object System.Collections.ArrayList
    foreach ($row in $r) {
      $status = [string]$row.Status
      $col = $C.Text
      if ($status -match 'ACTIVE') { $col = $C.Green }
      elseif ($status -match 'clean') { $col = $C.Green }
      elseif ($status -match 'STALE|QUARANTINED') { $col = $C.Red }
      elseif ($status -match 'COOLING') { $col = $C.Yellow }
      elseif ($status -match 'burned') { $col = $C.Dim }
      elseif ($status -match '^(429|ERR|ACT)$') { $col = $C.Yellow }
      elseif ($status -match '^(NET|SAME|untested)$') { $col = $C.Dim }
      $inUse = ($st.Active -eq [string]$row.Name)
      $it = New-Object Windows.Forms.ListViewItem([string]$row.Name)
      [void]$it.SubItems.Add($status)
      [void]$it.SubItems.Add([string]$row.Tested)
      $it.Tag = $row.Name
      $it.ForeColor = $col
      $it.BackColor = $(if ($inUse) { [Drawing.Color]::FromArgb(20, 46, 34) } else { $C.Field })
      $it.ToolTipText = ('{0} - {1}{2}{3}' -f $row.Name, $status, $(if ($row.Tested) { ' (tested ' + $row.Tested + ')' } else { '' }), $(if ($inUse) { ' - currently in use' } else { '' }))
      [void]$items.Add($it)
    }
    $st.Items = $items

    $accent.BackColor = $(if ($st.ActiveLive) { $C.Green } elseif ($st.Active) { $C.Red } else { $C.Dim })
    $lblNow.ForeColor = $(if ($st.ActiveLive) { $C.Green } elseif ($st.Active) { $C.Red } else { $C.Dim })
    $suffix = if ($st.Activating) { '   activating ' + $st.Activating + '...' } elseif ($st.Notice) { $st.Notice } else { '' }
    $lblNow.Text = ('IN USE:  {0}   [{1}]{2}' -f $(if ($st.Active) { $st.Active } else { 'none' }), $st.ActiveStatus, $suffix)
    $dlg.Text = ('Force wgcf account - current: {0}' -f $(if ($st.Active) { $st.Active } else { 'none' }))

    $cooling = @($r | Where-Object { $_.Status -match 'COOLING' }).Count
    $quar = @($r | Where-Object { $_.Status -match 'QUARANTINED' }).Count
    $cleanCnt = @($r | Where-Object { $_.Status -match 'clean' }).Count
    $lblCounts.Text = ('{0} accounts    active: {1} [{2}]    clean: {3}    cooling: {4}    quarantined: {5}' -f $r.Count, $(if ($st.Active) { $st.Active } else { 'none' }), $st.ActiveStatus, $cleanCnt, $cooling, $quar)
  }.GetNewClosure()

  $applyFilter = {
    param([string]$q, [switch]$KeepSelection)
    $st = $pickerState
    $q = ([string]$q).Trim()
    $keep = ''
    if ($lv.SelectedItems.Count -gt 0) { $keep = [string]$lv.SelectedItems[0].Tag }
    $lv.BeginUpdate()
    try {
      $lv.Items.Clear()
      if ($st.Items) {
        foreach ($it in $st.Items) {
          if (-not $q -or $it.Text -like "*$q*" -or $it.SubItems[1].Text -like "*$q*") { [void]$lv.Items.Add($it) }
        }
      }
    } finally { $lv.EndUpdate() }
    $target = ''
    if ($KeepSelection -and $keep) { $target = $keep }
    if (-not $target) { $target = $st.Active }
    foreach ($it in $lv.Items) {
      if ($it.Tag -eq $target) { $it.Selected = $true; $it.Focused = $true; $it.EnsureVisible(); return }
    }
    if ($lv.Items.Count -gt 0) { $lv.Items[0].Selected = $true; $lv.Items[0].Focused = $true }
  }.GetNewClosure()

  $tbFilter.Add_TextChanged({ param($s, $e) & $applyFilter $s.Text }.GetNewClosure())

  $chkProbe = New-Object Windows.Forms.CheckBox
  $chkProbe.Text = 'Probe the model after activating (slower - runs the real opencode client)'
  $chkProbe.Location = New-Object Drawing.Point(16, 410); $chkProbe.Size = New-Object Drawing.Size(528, 24)
  $chkProbe.Appearance = 'Button'
  $chkProbe.TextAlign = 'MiddleLeft'
  $chkProbe.FlatStyle = 'Flat'
  $chkProbe.BackColor = $C.Card2; $chkProbe.ForeColor = $C.Text
  $chkProbe.FlatAppearance.BorderColor = $C.Border2
  $chkProbe.FlatAppearance.CheckedBackColor = $C.Green
  $chkProbe.Cursor = 'Hand'; $chkProbe.UseVisualStyleBackColor = $false
  $chkProbe.Add_CheckedChanged({
    $chkProbe.BackColor = if ($chkProbe.Checked) { $C.Green } else { $C.Card2 }
    $chkProbe.ForeColor = if ($chkProbe.Checked) { [Drawing.Color]::FromArgb(15,16,20) } else { $C.Text }
  }.GetNewClosure())
  $dlg.Controls.Add($chkProbe)

  # Force-activate the selection, then keep the dialog open so the poll timer
  # can show the outcome (ACTIVE, burned, COOLING, STALE, QUARANTINED).
  $doActivate = {
    if ($lv.SelectedItems.Count -eq 0) { return }
    $sel = [string]$lv.SelectedItems[0].Tag
    if (-not $sel) { return }
    $cmdArgs = @('wgcf-use', $sel)
    if ($chkProbe.Checked) { $cmdArgs += '-probe' }
    $pickerState.Activating = $sel
    $pickerState.ActivatingAt = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $pickerState.Notice = ''
    Run-Mgr $cmdArgs ("force wgcf account " + $sel)
    & $refreshRows
    & $applyFilter $tbFilter.Text -KeepSelection
  }.GetNewClosure()

  $lv.Add_DoubleClick({ & $doActivate }.GetNewClosure())

  # Permanently delete the selected accounts (single or multi). Unlike the
  # automatic recycler this bypasses pin/last-two protection, but the account
  # currently on the wire is refused. Confirm first; the CLI re-checks.
  $doDelete = {
    $names = @()
    foreach ($it in $lv.SelectedItems) { $t = [string]$it.Tag; if ($t) { $names += $t } }
    if ($names.Count -eq 0) {
      [void][Windows.Forms.MessageBox]::Show('Select one or more accounts first.', 'Delete accounts', 'OK', 'Information')
      return
    }
    $active = [string]$pickerState.Active
    $blocked = @($names | Where-Object { $active -and $_ -eq $active })
    if ($blocked.Count -gt 0) {
      [void][Windows.Forms.MessageBox]::Show(('Cannot delete the account currently on the wire: {0}' -f ($blocked -join ', ')), 'Delete accounts', 'OK', 'Warning')
      return
    }
    $msg = if ($names.Count -eq 1) {
      ('Permanently delete {0}? This removes its keys and cannot be undone.' -f $names[0])
    } else {
      ('Permanently delete {0} accounts? This removes their keys and cannot be undone.' + "`r`n`r`n" + ($names -join ', ')) -f $names.Count
    }
    $r = [Windows.Forms.MessageBox]::Show($msg, 'Delete accounts', 'YesNo', 'Warning')
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $cmdArgs = @('wgcf-delete') + $names
    Run-Mgr $cmdArgs ('delete wgcf account(s) ' + ($names -join ', '))
    & $refreshRows
    & $applyFilter $tbFilter.Text
  }.GetNewClosure()

  # Bulk cleanup: permanently delete every account whose last status is not
  # clean, keeping the verified-clean blocks and the account currently on the
  # wire (which wgcf-delete refuses anyway). Same manual path as Delete
  # selected, so pin/last-two guards are bypassed for exactly these names.
  $doDeleteAll = {
    try { $allRows = @(Get-WgcfAccountRows) } catch { $allRows = @() }
    if ($allRows.Count -eq 0) {
      [void][Windows.Forms.MessageBox]::Show('No accounts to clean up.', 'Delete all non-clean', 'OK', 'Information')
      return
    }
    $active = [string]$pickerState.Active
    $sel = Get-WgcfNonCleanTargets -Rows $allRows -Active $active
    $targets = @($sel.Targets)
    $keptClean = [int]$sel.KeptClean
    if ($targets.Count -eq 0) {
      [void][Windows.Forms.MessageBox]::Show('Every account is clean (or currently on the wire); nothing to delete.', 'Delete all non-clean', 'OK', 'Information')
      return
    }
    $preview = if ($targets.Count -le 12) { $targets -join ', ' } else {
      (($targets | Select-Object -First 12) -join ', ') + (' ... +{0} more' -f ($targets.Count - 12))
    }
    $keepNote = 'Keeping {0} clean account(s){1}.' -f $keptClean, $(if ($active) { ' and the account on the wire (' + $active + ')' } else { '' })
    $msg = ('Permanently delete {0} account(s) that are not clean? This removes their keys and cannot be undone.' + "`r`n`r`n" + '{1}' + "`r`n`r`n" + '{2}') -f $targets.Count, $preview, $keepNote
    $r = [Windows.Forms.MessageBox]::Show($msg, 'Delete all non-clean', 'YesNo', 'Warning')
    if ($r -ne [Windows.Forms.DialogResult]::Yes) { return }
    $cmdArgs = @('wgcf-delete') + $targets
    Run-Mgr $cmdArgs ('delete non-clean wgcf account(s) ' + $targets.Count)
    & $refreshRows
    & $applyFilter $tbFilter.Text
  }.GetNewClosure()

  # Live status polling: every 4s until the dialog closes. This is what turns
  # the selected row green/burned/COOLING after wgcf-use finishes writing
  # state.json and the burn/attempt logs.
  $refreshTimer = New-Object Windows.Forms.Timer
  $refreshTimer.Interval = 5000
  $refreshTimer.Add_Tick({ Pin-GuiLocation; & $refreshRows; & $applyFilter $tbFilter.Text -KeepSelection }.GetNewClosure())
  $dlg.Add_FormClosed({ try { $refreshTimer.Stop(); $refreshTimer.Dispose() } catch {} }.GetNewClosure())

  $lblLegend = New-Object Windows.Forms.Label
  $lblLegend.Text = 'IN USE green   clean /64 green   COOLING amber   QUARANTINED red   burned dim   dbl-click activates'
  $lblLegend.Location = New-Object Drawing.Point(16, 436); $lblLegend.Size = New-Object Drawing.Size(528, 16)
  $lblLegend.Font = $fontHdr
  $lblLegend.ForeColor = $C.Dim; $lblLegend.BackColor = $C.Bg; $dlg.Controls.Add($lblLegend)

  $bRefresh = New-Object Windows.Forms.Button
  $bRefresh.Text = 'Refresh status'; $bRefresh.Size = New-Object Drawing.Size(104, 32)
  $bRefresh.Location = New-Object Drawing.Point(16, 462)
  $bRefresh.FlatStyle = 'Flat'; $bRefresh.BackColor = $C.Card2; $bRefresh.ForeColor = $C.Text
  $bRefresh.FlatAppearance.BorderColor = $C.Border2; $bRefresh.Cursor = 'Hand'; $bRefresh.UseVisualStyleBackColor = $false
  # Refresh always re-reads local state; it also kicks a read-only parallel
  # scan so the list's last-status/freshness updates without waiting for the
  # periodic timer. wgcf-parallel uses userspace wireproxy (no tunnel, no
  # route, no elevation) and skips the active/pinned account, so the live work
  # session is untouched; -NoDelete keeps it observation-only (no burns or
  # deletes). Run-Mgr queues it behind any in-flight command.
  $bRefresh.Add_Click({
    & $refreshRows
    & $applyFilter $tbFilter.Text -KeepSelection
    $pickerState.Notice = '   parallel scan started (read-only)'
    $pickerState.NoticeAt = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Run-Mgr @('wgcf-parallel', '-NoDelete') 'parallel wgcf scan (read-only)'
  }.GetNewClosure())
  $dlg.Controls.Add($bRefresh)

  $ok = New-Object Windows.Forms.Button
  $ok.Text = 'Activate account'; $ok.Size = New-Object Drawing.Size(108, 32)
  $ok.Location = New-Object Drawing.Point(128, 462)
  $ok.FlatStyle = 'Flat'; $ok.BackColor = $C.Blue; $ok.ForeColor = [Drawing.Color]::FromArgb(15,16,20)
  $ok.FlatAppearance.BorderColor = $C.Blue; $ok.Cursor = 'Hand'; $ok.UseVisualStyleBackColor = $false
  $ok.Add_Click({ & $doActivate }.GetNewClosure())
  $dlg.Controls.Add($ok)

  $bDelete = New-Object Windows.Forms.Button
  $bDelete.Text = 'Delete selected'; $bDelete.Size = New-Object Drawing.Size(108, 32)
  $bDelete.Location = New-Object Drawing.Point(244, 462)
  $bDelete.FlatStyle = 'Flat'; $bDelete.BackColor = $C.Red; $bDelete.ForeColor = [Drawing.Color]::FromArgb(15,16,20)
  $bDelete.FlatAppearance.BorderColor = $C.Red; $bDelete.Cursor = 'Hand'; $bDelete.UseVisualStyleBackColor = $false
  $bDelete.Add_Click({ & $doDelete }.GetNewClosure())
  $dlg.Controls.Add($bDelete)

  $bDeleteAll = New-Object Windows.Forms.Button
  $bDeleteAll.Text = 'Delete all'; $bDeleteAll.Size = New-Object Drawing.Size(80, 32)
  $bDeleteAll.Location = New-Object Drawing.Point(360, 462)
  $bDeleteAll.FlatStyle = 'Flat'; $bDeleteAll.BackColor = $C.Red; $bDeleteAll.ForeColor = [Drawing.Color]::FromArgb(15,16,20)
  $bDeleteAll.FlatAppearance.BorderColor = $C.Red; $bDeleteAll.Cursor = 'Hand'; $bDeleteAll.UseVisualStyleBackColor = $false
  $bDeleteAll.Add_Click({ & $doDeleteAll }.GetNewClosure())
  $dlg.Controls.Add($bDeleteAll)

  $cancel = New-Object Windows.Forms.Button
  $cancel.Text = 'Close'; $cancel.Size = New-Object Drawing.Size(96, 32)
  $cancel.Location = New-Object Drawing.Point(448, 462)
  $cancel.FlatStyle = 'Flat'; $cancel.BackColor = $C.Card2; $cancel.ForeColor = $C.Text
  $cancel.FlatAppearance.BorderColor = $C.Border2; $cancel.Cursor = 'Hand'; $cancel.UseVisualStyleBackColor = $false
  $cancel.DialogResult = 'Cancel'; $dlg.Controls.Add($cancel)
  $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel

  # Dark title bar and dark native scrollbar; the ListView body/header are owner
  # drawn below, this only fixes the window chrome and the scroll track.
  try {
    $null = $dlg.Handle
    [void][Win32]::SetWindowTheme($dlg.Handle, 'DarkMode_Explorer', $null)
    [void][Win32]::SetWindowTheme($lv.Handle, 'DarkMode_Explorer', $null)
    $one = 1
    [void][Win32]::DwmSetWindowAttribute($dlg.Handle, 20, [ref]$one, 4)
    [void][Win32]::DwmSetWindowAttribute($dlg.Handle, 19, [ref]$one, 4)
  } catch {}

  & $refreshRows
  & $applyFilter ''
  $lv.Focus()
  $refreshTimer.Start()

  [void]$dlg.ShowDialog()
  $dlg.Dispose()
})
# second row: diagnostics + toggles. The Rotation / Blocks / WARP Diag
# shortcuts were removed: `wgcf-list` (the row above) and `oc2api.ps1
# usque-blocks` / `warp-diag` still exist in the CLI, and the dashboard carries
# the rotation view. They crowded this row into the lane buttons.
$bProxyTest = New-Btn 'Test Proxies' 356 592 120 32
$bProxyTest.Add_Click({ Run-Mgr @('proxies-test') 'test proxies' })
$bProxyFallback = New-Btn 'Proxy Fallback' 484 592 140 32
$bProxyFallback.Add_Click({ Run-Mgr @('proxies-fallback') 'proxy fallback' })
$bAutoScale = New-Btn 'Auto-Scale' 632 592 122 32
Set-ToggleStyle $bAutoScale 'Auto-Scale' ([bool]$script:AutoScaleOn)
$bAutoScale.Add_Click({
  $script:AutoScaleOn = -not $script:AutoScaleOn
  Set-ToggleStyle $bAutoScale 'Auto-Scale' ([bool]$script:AutoScaleOn)
  Save-FolderState
  Log ('auto-scale ' + $(if ($script:AutoScaleOn) { 'enabled' } else { 'disabled' }))
})
$bWatchdog = New-Btn 'Watchdog' 762 592 128 32
Set-ToggleStyle $bWatchdog 'Watchdog' ([bool]$script:WatchdogOn)
$bWatchdog.Add_Click({
  $script:WatchdogOn = -not $script:WatchdogOn
  Set-ToggleStyle $bWatchdog 'Watchdog' ([bool]$script:WatchdogOn)
  Save-FolderState
  Log ('watchdog ' + $(if ($script:WatchdogOn) { 'enabled' } else { 'disabled' }))
})

# --- config card
New-Card 'Config && Sessions' 20 640 900 80 $C.Yellow | Out-Null
$bConfig = New-Btn 'Config Editor' 40 672 150 32
$bConfig.Add_Click({
  $configPath = $script:ConfigPath
  if (-not (Test-Path $configPath)) { Log 'config.json not found'; return }
  $dlg = New-Object Windows.Forms.Form
  $dlg.Text = 'Config Editor - config.json'
  $dlg.ClientSize = New-Object Drawing.Size(760, 560)
  $dlg.StartPosition = 'CenterParent'
  $dlg.FormBorderStyle = 'Sizable'
  $dlg.MinimumSize = New-Object Drawing.Size(560, 420)
  $dlg.BackColor = $C.Bg
  $dlg.ForeColor = $C.Text
  $dlg.Font = $fontUI
  $tb = New-Object Windows.Forms.TextBox
  $tb.Multiline = $true; $tb.ScrollBars = 'Both'; $tb.WordWrap = $false
  $tb.AcceptsReturn = $true; $tb.AcceptsTab = $true
  $tb.Font = $fontMono
  $tb.Location = New-Object Drawing.Point(12, 12)
  $tb.Size = New-Object Drawing.Size(736, 476)
  $tb.Anchor = 'Top,Left,Right,Bottom'
  $tb.BackColor = $C.Field; $tb.ForeColor = $C.Text
  $tb.Text = [IO.File]::ReadAllText($configPath)
  $dlg.Controls.Add($tb)
  $lblCfgState = New-Object Windows.Forms.Label
  $lblCfgState.Text = 'Changes are validated before writing. A .bak is kept.'
  $lblCfgState.Location = New-Object Drawing.Point(12, 492)
  $lblCfgState.Size = New-Object Drawing.Size(650, 18)
  $lblCfgState.Anchor = 'Bottom,Left,Right'
  $lblCfgState.ForeColor = $C.Dim
  $dlg.Controls.Add($lblCfgState)
  $btnSave = New-Object Windows.Forms.Button
  $btnSave.Text = 'Save && Validate'; $btnSave.Size = New-Object Drawing.Size(150, 32)
  $btnSave.Location = New-Object Drawing.Point(12, 516); $btnSave.Anchor = 'Bottom,Left'
  $btnSave.FlatStyle = 'Flat'; $btnSave.BackColor = $C.Green
  $btnSave.ForeColor = [Drawing.Color]::FromArgb(15,16,20)
  $btnSave.FlatAppearance.BorderColor = $C.Green
  $btnSave.Cursor = 'Hand'; $btnSave.UseVisualStyleBackColor = $false
  $dlg.Controls.Add($btnSave)
  $btnReload = New-Object Windows.Forms.Button
  $btnReload.Text = 'Reload File'; $btnReload.Size = New-Object Drawing.Size(120, 32)
  $btnReload.Location = New-Object Drawing.Point(174, 516); $btnReload.Anchor = 'Bottom,Left'
  $btnReload.FlatStyle = 'Flat'; $btnReload.BackColor = $C.Card2
  $btnReload.ForeColor = $C.Text
  $btnReload.FlatAppearance.BorderColor = $C.Border2
  $btnReload.Cursor = 'Hand'; $btnReload.UseVisualStyleBackColor = $false
  $dlg.Controls.Add($btnReload)
  $btnBak = New-Object Windows.Forms.Button
  $btnBak.Text = 'Load .bak'; $btnBak.Size = New-Object Drawing.Size(120, 32)
  $btnBak.Location = New-Object Drawing.Point(306, 516); $btnBak.Anchor = 'Bottom,Left'
  $btnBak.FlatStyle = 'Flat'; $btnBak.BackColor = $C.Card2
  $btnBak.ForeColor = $C.Text
  $btnBak.FlatAppearance.BorderColor = $C.Border2
  $btnBak.Cursor = 'Hand'; $btnBak.UseVisualStyleBackColor = $false
  $dlg.Controls.Add($btnBak)
  $btnClose = New-Object Windows.Forms.Button
  $btnClose.Text = 'Close'; $btnClose.Size = New-Object Drawing.Size(90, 32)
  $btnClose.Location = New-Object Drawing.Point(658, 516); $btnClose.Anchor = 'Bottom,Right'
  $btnClose.FlatStyle = 'Flat'; $btnClose.BackColor = $C.Card2
  $btnClose.ForeColor = $C.Text
  $btnClose.FlatAppearance.BorderColor = $C.Border2
  $btnClose.Cursor = 'Hand'; $btnClose.UseVisualStyleBackColor = $false
  $dlg.Controls.Add($btnClose)

  $btnSave.Add_Click({
    $text = $tb.Text
    $obj = $null
    try { $obj = $text | ConvertFrom-Json } catch {
      $lblCfgState.Text = 'Invalid JSON: ' + $_.Exception.Message
      $lblCfgState.ForeColor = $C.Red
      return
    }
    if (-not ($obj.PSObject.Properties.Name -contains 'listen')) {
      $lblCfgState.Text = 'Missing required key: listen'; $lblCfgState.ForeColor = $C.Red; return
    }
    if (-not $obj.server_keys -or @($obj.server_keys).Count -eq 0) {
      $lblCfgState.Text = 'Missing required key: server_keys'; $lblCfgState.ForeColor = $C.Red; return
    }
    $backup = $configPath + '.bak'
    try {
      Copy-Item $configPath $backup -Force -ErrorAction Stop
      [IO.File]::WriteAllText($configPath, $text, (New-Object System.Text.UTF8Encoding($true)))
    } catch {
      $lblCfgState.Text = 'Write failed: ' + $_.Exception.Message
      $lblCfgState.ForeColor = $C.Red
      return
    }
    $lblCfgState.Text = 'Saved. Backup: config.json.bak. Restart the gateway to apply.'
    $lblCfgState.ForeColor = $C.Green
    Refresh-ApiKey
    Log 'config.json saved (backup: config.json.bak)'
  })
  $btnReload.Add_Click({
    try {
      $tb.Text = [IO.File]::ReadAllText($configPath)
      $lblCfgState.Text = 'Reloaded from disk.'; $lblCfgState.ForeColor = $C.Dim
    } catch {
      $lblCfgState.Text = 'Reload failed: ' + $_.Exception.Message; $lblCfgState.ForeColor = $C.Red
    }
  })
  $btnBak.Add_Click({
    $backup = $configPath + '.bak'
    if (-not (Test-Path $backup)) {
      $lblCfgState.Text = 'No config.json.bak yet.'; $lblCfgState.ForeColor = $C.Red; return
    }
    try {
      $tb.Text = [IO.File]::ReadAllText($backup)
      $lblCfgState.Text = 'Loaded backup into the editor. Save to restore it.'; $lblCfgState.ForeColor = $C.Yellow
    } catch {
      $lblCfgState.Text = 'Backup read failed: ' + $_.Exception.Message; $lblCfgState.ForeColor = $C.Red
    }
  })
  $btnClose.Add_Click({ $dlg.Close() })
  [void]$dlg.ShowDialog($form)
})
$bExportSess = New-Btn 'Export Sessions' 198 672 150 32
$bExportSess.Add_Click({
  $outFile = Join-Path $env:TEMP ('opencode_sessions_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
  try {
    $sessions = @($script:Sessions | ForEach-Object { @{ Id = $_.Id; Title = $_.Title; Updated = $_.Updated } })
    $sessions | ConvertTo-Json -Depth 2 | Set-Content $outFile -Encoding UTF8
    Log "sessions exported to $outFile"
  } catch {
    Log "export failed: $($_.Exception.Message)"
  }
})
$bImportSess = New-Btn 'Import Sessions' 356 672 150 32
$bImportSess.Add_Click({
  $dlg = New-Object Windows.Forms.OpenFileDialog
  $dlg.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
  $dlg.Title = 'Import sessions from JSON'
  if ($dlg.ShowDialog() -eq 'OK') {
    $added = 0
    try { $added = Import-Sessions $dlg.FileName } catch { Log "import failed: $($_.Exception.Message)" }
    Populate-SessionPicker
    Log "imported $added sessions"
  }
})
$bRepair = New-Btn 'Repair Autostart' 514 672 180 32 $C.Yellow
$bRepair.Add_Click({
  if (-not (Test-Elevated)) { Log 'autostart repair needs the elevated panel'; return }
  if (Repair-BootTask) { Log 'autostart task re-registered (RunLevel Highest)' }
  else { Log 'autostart repair failed (see oc-unlimited-gui.log)' }
})
$bSecrets = New-Btn 'Secrets Off OneDrive' 702 672 198 32 $C.Yellow
$bSecrets.Add_Click({ Run-Mgr @('secrets-move') 'move wgcf secrets off OneDrive' })

# --- output card
New-Card 'Output' 20 720 900 140 $C.Blue | Out-Null
$bDoctor = New-Btn 'Doctor' 40 732 110 32 $C.Green
$bDoctor.Add_Click({ Run-Mgr @('doctor') 'doctor (read-only checks)' })
$bAutoFix = New-Btn 'Auto Fix' 158 732 110 32 $C.Green
$bAutoFix.Add_Click({ Run-Mgr @('autofix') 'auto fix (non-destructive config repair)' })
$bSupport = New-Btn 'Support Bundle' 276 732 140 32
$bSupport.Add_Click({ Run-Mgr @('support') 'support bundle' })
$bRelaunchApp = New-Btn 'Relaunch App' 424 732 130 32 $C.Yellow
$bRelaunchApp.Add_Click({ Restart-App })
$bCancel = New-Btn 'Cancel' 562 732 90 32
$script:CancelBtn = $bCancel
$bCancel.Add_Click({ Cancel-Pending })
$bCopyDiag = New-Btn 'Copy Diag' 660 732 100 32
$bCopyDiag.Add_Click({ Copy-Diagnostics })
$bClear = New-Btn 'Clear Output' 768 732 132 32
$bClear.Add_Click({ $box.Clear(); if ($script:OutBuf) { $script:OutBuf.Clear() } })
$lblBusy = New-Object Windows.Forms.Label
$lblBusy.Text = ''
$lblBusy.Location = New-Object Drawing.Point(40, 762)
$lblBusy.Size = New-Object Drawing.Size(700, 18)
$lblBusy.ForeColor = $C.Yellow
$lblBusy.BackColor = $C.Card
$lblBusy.Font = New-Object Drawing.Font('Segoe UI', 8, [Drawing.FontStyle]::Bold)
$form.Controls.Add($lblBusy)

$box = New-Object Windows.Forms.TextBox
$box.Multiline = $true; $box.ScrollBars = 'Vertical'; $box.ReadOnly = $true
$box.Location = New-Object Drawing.Point(40, 784)
$box.Size = New-Object Drawing.Size(860, 72)
$box.BackColor = $C.Field; $box.ForeColor = $C.Text
$box.Font = $fontMono; $box.BorderStyle = 'FixedSingle'
$form.Controls.Add($box)

# WinForms adds controls to the back of the z-order, so push the card
# backgrounds behind everything once all foreground controls exist.
foreach ($card in $script:Cards) { $card.SendToBack() }

# ---------------------------------------------------------------- helpers
# The output box is a plain multiline TextBox: every AppendText reallocates the
# whole buffer and ScrollToCaret repaints it, so a rotation that streams a few
# hundred lines cost a few hundred full repaints. Lines are buffered and flushed
# on a 120ms timer (one append per burst), and the box is capped so a long
# session cannot grow it without bound.
$script:OutBuf = New-Object System.Collections.ArrayList
$script:OutCap = 800
$script:OutKeep = 400

function Flush-Out {
  if (-not $script:OutBuf -or $script:OutBuf.Count -eq 0) { return }
  $batch = ($script:OutBuf -join "`r`n")
  $script:OutBuf.Clear()
  try {
    $box.AppendText($batch + "`r`n")
    if ($box.GetLineFromCharIndex($box.TextLength) -gt $script:OutCap) {
      $idx = $box.GetFirstCharIndexFromLine($script:OutKeep)
      if ($idx -gt 0) { $box.Select(0, $idx); $box.SelectedText = '' }
    }
    $box.SelectionStart = $box.TextLength
    $box.ScrollToCaret()
  } catch { Write-GuiLog ("output flush: " + $_.Exception.Message) }
}

function Log([string]$m) {
  $ts = (Get-Date).ToString('HH:mm:ss')
  [void]$script:OutBuf.Add("[$ts] $m")
  # A burst larger than the cap is flushed immediately so the buffer cannot grow
  # while the timer is starved by a long synchronous call.
  if ($script:OutBuf.Count -ge 200) { Flush-Out }
}

$outTimer = New-Object Windows.Forms.Timer
$outTimer.Interval = 250
$outTimer.Add_Tick({ if ($script:OutBuf -and $script:OutBuf.Count -gt 0) { Pin-GuiLocation; Flush-Out } })
$outTimer.Start()

# Restart only the panel. A detached helper waits for this process to exit,
# then starts a fresh instance. The gateway and queue proxy are untouched, and
# the single-instance mutex is released on exit so the new panel takes over.
function Restart-App {
  # A double-click must not spawn two helpers racing to start two panels.
  if ($script:Relaunching -or $script:ReallyExit) { Log 'relaunch already in progress'; return }
  try {
    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if (-not $selfPath) { $selfPath = Join-Path $script:Root 'oc-unlimited-gui.ps1' }
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) { Log 'relaunch: script path is unknown'; return }
    $safePath = $selfPath -replace "'", "''"
    $helper = @'
$parent = __PID__
$script = '__SCRIPT__'
# Wait for this panel to release the single-instance mutex before starting the
# replacement. If it never exits, do NOT start a doomed second instance that
# would hit the mutex and vanish - leave the running panel alone.
$waits = 240
if ($env:OC_UNLIMITED_RELAUNCH_WAITS) { try { $waits = [int]$env:OC_UNLIMITED_RELAUNCH_WAITS } catch { $waits = 240 } }
$gone = $false
for ($i = 0; $i -lt $waits; $i++) {
  if (-not (Get-Process -Id $parent -ErrorAction SilentlyContinue)) { $gone = $true; break }
  Start-Sleep -Milliseconds 250
}
if (-not $gone) { exit 0 }
Start-Sleep -Milliseconds 500
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -NoConsole'
$psi.UseShellExecute = $true
$psi.Verb = 'runas'
$psi.WindowStyle = 'Hidden'
try {
  [void][System.Diagnostics.Process]::Start($psi)
} catch {
  try { $psi.Verb = ''; [void][System.Diagnostics.Process]::Start($psi) } catch {}
}
'@
    $helper = $helper.Replace('__PID__', [string]$PID).Replace('__SCRIPT__', $safePath)
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($helper))
    $script:Relaunching = $true
    Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$enc) -WindowStyle Hidden | Out-Null
    Log 'relaunching the panel elevated (gateway stays up)...'
    $script:ReallyExit = $true
    $notifyIcon.Visible = $false
    $form.Close()
  } catch {
    $script:Relaunching = $false
    Log ('relaunch failed: ' + $_.Exception.Message)
  }
}

# Keep exactly one route supervisor, and replace it when its script changed.
# Without this a supervisor started before a fix keeps running the old logic
# until the next reboot. Throttled so the 3s status timer cannot thrash.
function Ensure-RouteSupervisor {
  # A medium-integrity panel cannot stop/start WARP, so it must not own the
  # supervisor. Say so once instead of skipping silently: a manual (non-elevated)
  # launch otherwise looks like the panel simply never started one.
  if (-not (Test-Elevated)) {
    if (-not $script:SupervisorElevationWarned) {
      $script:SupervisorElevationWarned = $true
      Log 'route supervisor not started: panel is not elevated (use the OpenCode Unlimited logon task)'
    }
    return
  }
  # A startup restore owns the tunnel; launching the supervisor now would see a
  # missing tunnel and start counting failures toward a WARP failover.
  if ($script:ResumeWgcfPending) { return }
  $scriptPath = Join-Path $script:Root 'warp-failover.ps1'
  if (-not (Test-Path -LiteralPath $scriptPath)) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:SupervisorCheckLast -and ($now - $script:SupervisorCheckLast) -lt 60) { return }
  $script:SupervisorCheckLast = $now
  $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -and ($_.CommandLine -match 'warp-failover\.ps1') -and ($_.ProcessId -ne $PID)
  })
  $stamp = (Get-Item -LiteralPath $scriptPath).LastWriteTime
  $current = @($procs | Where-Object { $_.CreationDate -and $_.CreationDate -ge $stamp })
  if ($current.Count -gt 0) { return }
  foreach ($p in $procs) {
    try {
      Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
      Log ("route supervisor PID " + $p.ProcessId + " stopped (script changed)")
    } catch {}
  }
  $routeArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $scriptPath + '"'
  if (Test-Path -LiteralPath (Join-Path $script:Root 'warp-failover-test.request')) { $routeArgs += ' -ForceFallbackTest' }
  Start-Process -FilePath 'powershell.exe' -ArgumentList $routeArgs -WindowStyle Hidden
  Log 'WGCF/WARP route supervisor (re)started'
}

function Save-FolderState {
  # Write-then-rename: a crash mid-write must not wipe marks/toggles.
  $tmp = "$script:StateFile.tmp"
  @{
    lastFolder    = $script:LastFolder
    markedSessions = @($script:MarkedSessions)
    watchdog      = [bool]$script:WatchdogOn
    autoScale     = [bool]$script:AutoScaleOn
    wgcfScheduler = [bool]$script:WgcfSchedOn
    freeUsageResume = [bool]$script:FreeUsageResumeOn
  } | ConvertTo-Json | Set-Content $tmp -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $script:StateFile -Force
}

function Save-MarkedSessions {
  Save-FolderState
}

# localhost health without touching any system proxy. Probe asynchronously and
# let the timers read the last snapshot - the old synchronous GetResult() froze
# the UI for 2s per tick whenever the gateway was down.
$script:HealthClient = $null
$script:HealthTask = $null
$script:HealthTaskAt = [int64]0
$script:HealthTaskStartedAt = [int64]0
$script:HealthSnapshot = $null
$script:HealthSnapshotAt = [int64]0
$script:HealthLastErrorAt = [int64]0

function Initialize-HealthClient {
  if ($script:HealthClient) { return }
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.UseProxy = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(2)
  $script:HealthClient = $client
}

# A cached HttpClient can be left unusable after a failed probe (stale
# keep-alive, DNS/handler fault). Drop it so the next tick starts clean.
function Reset-HealthClient {
  try { if ($script:HealthClient) { $script:HealthClient.Dispose() } } catch {}
  $script:HealthClient = $null
}

# Fast TCP liveness check used only when the async /healthz probe has no
# snapshot yet. A listening port means the gateway process is up even if an
# HTTP probe is between retries, so the panel must not claim STOPPED.
function Test-GatewayPort {
  $uri = [System.Uri]$script:ApiUrl
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $iar = $client.BeginConnect($uri.Host, $uri.Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(300)) { return $false }
    $client.EndConnect($iar)
    return $true
  } catch {
    return $false
  } finally {
    try { $client.Close() } catch {}
  }
}

# A cold boot leaves the gateway process alive for one to two minutes before
# /healthz reports ready. While it is warming the panel must say STARTING and
# must not fire another start: the engine already treats a young pid as alive.
function Get-GatewayPidAge {
  try {
    $pidFile = Join-Path $script:Root 'oc2api.pid'
    $raw = ''
    if (Test-Path -LiteralPath $pidFile) {
      $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim()
    }
    $procId = 0
    if ($raw -match '^\d+$') { $procId = [int]$raw }
    if ($procId -le 0) {
      $proc = Get-Process -Name 'opencode2api' -ErrorAction SilentlyContinue |
        Sort-Object StartTime | Select-Object -First 1
      if ($proc) { $procId = $proc.Id }
    }
    if ($procId -le 0) { return -1 }
    $p = Get-Process -Id $procId -ErrorAction Stop
    return [int]((Get-Date) - $p.StartTime).TotalSeconds
  } catch {
    return -1
  }
}

function Test-GatewayWarming {
  if (-not (Test-GatewayPort)) { return $false }
  $age = Get-GatewayPidAge
  return ($age -ge 0 -and $age -lt 300)
}

# A cold boot often beats DHCP/DNS. The gateway cannot become healthy without a
# link, and restarting it only prints "already running", so probe the link once
# (cached 10s) and let the caller wait instead of hammering start.
function Test-InternetLink {
  $now = Get-NowMs
  if ($script:NetLinkAt -and ($now - $script:NetLinkAt) -lt 10000) {
    return [bool]$script:NetLinkOk
  }
  $script:NetLinkAt = $now
  $ok = $false
  $client = $null
  try {
    $client = New-Object System.Net.Sockets.TcpClient
    $task = $client.ConnectAsync('1.1.1.1', 443)
    if ($task.Wait(1200)) { $ok = [bool]$client.Connected }
  } catch { $ok = $false } finally {
    if ($client) { try { $client.Close() } catch {} }
  }
  $script:NetLinkOk = $ok
  return $ok
}

# How long a live gateway may sit behind a failing health probe before the boot
# watchdog treats it as wedged and restarts it.
$script:GatewayStaleSec = 900

function Convert-HealthResponse($r) {
  $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  $httpOk = $r.IsSuccessStatusCode
  # /healthz answers 503 with a full JSON body while WARP has no live exit,
  # so parse either way and only fall back to raw text if it is not JSON.
  $obj = $null
  try { $obj = $body | ConvertFrom-Json } catch {}
  if ($obj) {
    $obj | Add-Member -NotePropertyName ok -NotePropertyValue $httpOk -Force
    return $obj
  }
  return @{ ok = $false; raw = $body }
}

# Kick a probe if none is in flight; absorb one that finished. Never blocks.
function Update-Health {
  $now = Get-NowMs
  if ($script:HealthTask) {
    if (-not $script:HealthTask.IsCompleted) {
      # A probe that never completes must not wedge the panel forever.
      if (($now - $script:HealthTaskStartedAt) -lt 5000) { return }
      $script:HealthTask = $null
      $script:HealthSnapshot = $null
      $script:HealthSnapshotAt = $now
      Reset-HealthClient
      if (($now - $script:HealthLastErrorAt) -ge 15000) {
        $script:HealthLastErrorAt = $now
        Write-GuiLog 'health probe did not complete in 5s; client reset'
      }
      return
    }
    $task = $script:HealthTask
    $script:HealthTask = $null
    $script:HealthSnapshotAt = $now
    try {
      $r = $task.GetAwaiter().GetResult()
      try { $script:HealthSnapshot = Convert-HealthResponse $r } finally { $r.Dispose() }
    } catch {
      $script:HealthSnapshot = $null
      Reset-HealthClient
      if (($now - $script:HealthLastErrorAt) -ge 15000) {
        $script:HealthLastErrorAt = $now
        Write-GuiLog ("health probe failed: " + $_.Exception.Message)
      }
    }
    return
  }
  if (($now - $script:HealthTaskAt) -lt 1000) { return }
  $script:HealthTaskAt = $now
  try {
    Initialize-HealthClient
    $script:HealthTask = $script:HealthClient.GetAsync($script:ApiUrl + '/healthz')
    $script:HealthTaskStartedAt = $now
  } catch {
    $script:HealthTask = $null
    $script:HealthSnapshot = $null
    $script:HealthSnapshotAt = $now
    Reset-HealthClient
    if (($now - $script:HealthLastErrorAt) -ge 15000) {
      $script:HealthLastErrorAt = $now
      Write-GuiLog ("health probe init failed: " + $_.Exception.Message)
    }
    # If the HttpClient type is unavailable in this host, still answer the
    # panel truthfully with a plain read (1s cap) instead of failing silently.
    try {
      $raw = Invoke-RestMethod -Uri ($script:ApiUrl + '/healthz') -TimeoutSec 1 -ErrorAction Stop
      $raw | Add-Member -NotePropertyName ok -NotePropertyValue $true -Force
      $script:HealthSnapshot = $raw
    } catch {
      $script:HealthSnapshot = $null
    }
  }
}

# Cached read for timers and UI: never blocks.
function Get-Health {
  Update-Health
  return $script:HealthSnapshot
}

# One real blocking probe, for decisions that cannot wait for a tick.
function Get-HealthSync {
  try {
    Initialize-HealthClient
    $r = $script:HealthClient.GetAsync($script:ApiUrl + '/healthz').GetAwaiter().GetResult()
    try { $script:HealthSnapshot = Convert-HealthResponse $r } finally { $r.Dispose() }
    $script:HealthSnapshotAt = Get-NowMs
    return $script:HealthSnapshot
  } catch {
    $script:HealthSnapshot = $null
    $script:HealthSnapshotAt = Get-NowMs
    Reset-HealthClient
    return $null
  }
}

# opencode binary version, read-only. The installed version runs locally once
# and is cached against the exe mtime; the "latest" feed is fetched async and
# cached on disk for 6h, so a status tick never blocks on the network.
$script:OcVerCachePath = Join-Path $env:LOCALAPPDATA 'oc-unlimited\opencode-version.json'
$script:OcVerTtlSec = 21600
$script:OcExeVersion = $null
$script:OcExeVersionAt = [int64]0
$script:OcExeVersionMtime = [int64]0
$script:OcLatestVersion = $null
$script:OcLatestAt = [int64]0
$script:OcFeedClient = $null
$script:OcFeedTask = $null
$script:OcFeedTaskAt = [int64]0
$script:OcFeedDiskLoaded = $false

function Get-OpenCodeInstalledVersion {
  $exe = $script:Exe
  if (-not (Test-Path -LiteralPath $exe)) { return $null }
  $mtime = [int64]0
  try { $mtime = (Get-Item -LiteralPath $exe).LastWriteTimeUtc.Ticks } catch {}
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:OcExeVersion -and $mtime -eq $script:OcExeVersionMtime -and ($now - $script:OcExeVersionAt) -lt 3600) {
    return $script:OcExeVersion
  }
  $ver = $null
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = '--version'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($p.WaitForExit(4000)) {
      $out = [string]$p.StandardOutput.ReadToEnd() + ' ' + [string]$p.StandardError.ReadToEnd()
      $m = [regex]::Match($out, '\d+\.\d+\.\d+')
      if ($m.Success) { $ver = $m.Value }
    } else {
      try { $p.Kill() } catch {}
    }
    try { $p.Dispose() } catch {}
  } catch { $ver = $null }
  $script:OcExeVersion = $ver
  $script:OcExeVersionAt = $now
  $script:OcExeVersionMtime = $mtime
  return $ver
}

function Read-OpenCodeVersionCache {
  if ($script:OcFeedDiskLoaded) { return }
  $script:OcFeedDiskLoaded = $true
  try {
    if (-not (Test-Path -LiteralPath $script:OcVerCachePath)) { return }
    $j = Get-Content -LiteralPath $script:OcVerCachePath -Raw -ErrorAction Stop | ConvertFrom-Json
    if ([string]$j.latest -match '^\d+\.\d+\.\d+$') {
      $script:OcLatestVersion = [string]$j.latest
      $script:OcLatestAt = [int64]$j.checkedAt
    }
  } catch {}
}

function Save-OpenCodeVersionCache {
  try {
    $dir = Split-Path -Parent $script:OcVerCachePath
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $obj = [ordered]@{ checkedAt = $script:OcLatestAt; latest = $script:OcLatestVersion }
    $json = $obj | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($script:OcVerCachePath, $json, (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
}

function Initialize-OcFeedClient {
  if ($script:OcFeedClient) { return }
  try {
    # PS 5.1 does not preload System.Net.Http in every host and still defaults
    # to old TLS; force both so the update feed can actually answer.
    try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch {}
    try {
      $cur = [Net.ServicePointManager]::SecurityProtocol
      [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(8)
    $script:OcFeedClient = $client
  } catch { $script:OcFeedClient = $null }
}

function Update-OpenCodeLatestVersion {
  Read-OpenCodeVersionCache
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:OcFeedTask) {
    if (-not $script:OcFeedTask.IsCompleted) { return }
    $task = $script:OcFeedTask
    $script:OcFeedTask = $null
    try {
      $r = $task.GetAwaiter().GetResult()
      try {
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $j = $text | ConvertFrom-Json
        if ([string]$j.version -match '^\d+\.\d+\.\d+$') {
          $script:OcLatestVersion = [string]$j.version
          $script:OcLatestAt = $now
          Save-OpenCodeVersionCache
        }
      } finally { $r.Dispose() }
    } catch {
      try { $script:OcFeedClient.Dispose() } catch {}
      $script:OcFeedClient = $null
    }
    return
  }
  if (($now - $script:OcLatestAt) -lt $script:OcVerTtlSec) { return }
  if (($now - $script:OcFeedTaskAt) -lt 300) { return }
  $script:OcFeedTaskAt = $now
  try {
    Initialize-OcFeedClient
    if ($script:OcFeedClient) {
      $script:OcFeedTask = $script:OcFeedClient.GetAsync('https://opencode.ai/update/api/latest/cli/opencode/')
    }
  } catch {
    $script:OcFeedTask = $null
    try { $script:OcFeedClient.Dispose() } catch {}
    $script:OcFeedClient = $null
  }
}

function Get-OpenCodeVersionStatus {
  $installed = Get-OpenCodeInstalledVersion
  Update-OpenCodeLatestVersion
  $latest = $script:OcLatestVersion
  return [pscustomobject]@{
    installed       = $installed
    latest          = $latest
    updateAvailable = [bool]($installed -and $latest -and $latest -ne $installed)
  }
}

# The elevated logon task opens the panel, not the gateway. Start the gateway
# once at panel startup so a reboot does not leave it STOPPED until a click.
function Start-GatewayIfDown {
  $h = Get-HealthSync
  if ($h) { return $false }
  if (-not (Test-InternetLink)) {
    # Start anyway so the gateway is up as soon as egress appears.
    Log 'no internet link detected - starting gateway anyway'
  }
  if (Test-GatewayWarming) {
    # The process is up but /healthz is not ready yet. Starting it again only
    # produces "already running" noise; wait for the probe to flip.
    Log 'gateway is starting - waiting for readiness'
    if (-not $script:BootRetryUntil) {
      # Still arm the watchdog: if the pid ages past the warm window and the
      # probe never succeeds, Maybe-BootRetry will restart it.
      $script:BootRetryUntil = [DateTimeOffset]::Now.AddSeconds($script:GatewayStaleSec + 120).ToUnixTimeSeconds()
      $script:BootRetryLast = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    return $false
  }
  $age = Get-GatewayPidAge
  if ((Test-GatewayPort) -and $age -ge 0 -and $age -lt $script:GatewayStaleSec) {
    # Alive and listening but not healthy: give it the stale window before a
    # restart. Covers a slow upstream handshake, not just the first 5 minutes.
    Log 'gateway is up but not healthy yet - waiting for the probe'
    if (-not $script:BootRetryUntil) {
      $script:BootRetryUntil = [DateTimeOffset]::Now.AddSeconds($script:GatewayStaleSec + 120).ToUnixTimeSeconds()
      $script:BootRetryLast = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
    return $false
  }
  Log 'gateway not running - starting it'
  Invoke-GatewayStart 'startup: start gateway'
  return $true
}

# ------------------------------------------------------- privilege scoping
# The logon task starts this panel at High integrity so it can repair
# autostart and activate wgcf tunnels. Nothing else needs admin: the gateway
# and the agent run as a limited token so a compromised session cannot touch
# the machine. A one-shot scheduled task is the only reliable de-elevation
# lever here (CreateProcessWithTokenW needs SeImpersonate and fails 1314 from
# a filtered token; a RunLevel Limited task works from both shells).
function Test-Elevated {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

# The process integrity level (the token's mandatory label). The panel is
# long-lived, so the value is read once and cached. WindowsIdentity.Groups does
# not include the integrity SID, so read TokenIntegrityLevel directly.
function Get-ProcessIntegrity {
  if ($script:IntegrityLevel) { return $script:IntegrityLevel }
  $lvl = 'UNKNOWN'
  try {
    if (-not ('OCIntegrity' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OCIntegrity {
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll", SetLastError=true)] static extern bool CloseHandle(IntPtr h);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr tok);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool GetTokenInformation(IntPtr tok, int cls, IntPtr buf, int len, out int ret);
  [DllImport("advapi32.dll")] static extern IntPtr GetSidSubAuthority(IntPtr sid, int idx);
  [DllImport("advapi32.dll")] static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);
  public static int Level(int pid) {
    IntPtr h = OpenProcess(0x1000, false, pid);
    if (h == IntPtr.Zero) return -1;
    try {
      IntPtr tok;
      if (!OpenProcessToken(h, 0x0008, out tok)) return -1;
      try {
        int len; GetTokenInformation(tok, 25, IntPtr.Zero, 0, out len);
        IntPtr buf = Marshal.AllocHGlobal(len);
        try {
          if (!GetTokenInformation(tok, 25, buf, len, out len)) return -1;
          IntPtr sid = Marshal.ReadIntPtr(buf);
          int cnt = Marshal.ReadByte(GetSidSubAuthorityCount(sid));
          return Marshal.ReadInt32(GetSidSubAuthority(sid, cnt - 1));
        } finally { Marshal.FreeHGlobal(buf); }
      } finally { CloseHandle(tok); }
    } finally { CloseHandle(h); }
  }
}
'@
    }
    $rid = [OCIntegrity]::Level($PID)
    $script:IntegrityRid = $rid
    $lvl = switch ($rid) {
      0 { 'UNTRUSTED' }
      4096 { 'LOW' }
      8192 { 'MEDIUM' }
      8448 { 'MEDIUM+' }
      12288 { 'HIGH' }
      16384 { 'SYSTEM' }
      20480 { 'PROTECTED' }
      default { ('0x{0:X4}' -f $rid) }
    }
  } catch { $lvl = 'UNKNOWN' }
  $script:IntegrityLevel = $lvl
  return $lvl
}

$script:RunnerPrefix = 'OpenCode Unlimited Run '

function Test-AdminCommand([string[]]$CmdArgs) {
  if (-not $CmdArgs -or $CmdArgs.Count -eq 0) { return $false }
  return ($CmdArgs[0].ToLower() -in @('fresh', 'warp-fresh', 'warp-force', 'warp-reset', 'disconnect', 'wgcf-fresh', 'wgcf-next', 'wgcf-resume', 'wgcf-use', 'wgcf-audit', 'wgcf-setup', 'wgcf-cleanup', 'usque-pool', 'usque-stop', 'stop', 'restart', 'lane-connect'))
}

# A task that runs cmd.exe directly flashes a console/Windows Terminal window in
# the user session. Wrap the .cmd in a VBScript and run it through wscript.exe
# with a hidden window and bWaitOnReturn so the task still tracks the child.
function New-HiddenLauncher([string]$Wrapper) {
  $vbs = [IO.Path]::ChangeExtension($Wrapper, '.vbs')
  $body = 'CreateObject("WScript.Shell").Run "cmd.exe /d /c ""' + $Wrapper + '""", 0, True' + "`r`n"
  [IO.File]::WriteAllText($vbs, $body, (Get-AnsiEncoding))
  return $vbs
}

function Get-LauncherPath([string]$Wrapper) {
  if (-not $Wrapper) { return '' }
  return [IO.Path]::ChangeExtension($Wrapper, '.vbs')
}

function New-LimitedTask([string]$Wrapper, [string]$WorkDir, [string]$RunLevel = 'Limited') {
  $name = $script:RunnerPrefix + [guid]::NewGuid().ToString('N')
  $launcher = New-HiddenLauncher $Wrapper
  $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $launcher + '"') -WorkingDirectory $WorkDir
  $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel $RunLevel
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::FromHours(2)) -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
  Start-ScheduledTask -TaskName $name -ErrorAction Stop
  return $name
}

# run one oc2api command as the filtered user token; output is streamed to the
# same temp files the pending watcher already reads
# cmd.exe reads ANSI, not UTF-8/ASCII. Write the wrapper in the active code
# page and double '%' so paths/args survive (ASCII mangled non-ASCII and a '%'
# in a path expanded as a variable).
function Get-AnsiEncoding {
  try { return [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage) }
  catch { return [Text.Encoding]::Default }
}
function ConvertTo-CmdSafe([string]$s) { return ($s -replace '%', '%%') }

function New-RunnerWrapper([string[]]$CmdArgs, [string]$Out, [string]$Err) {
  $wrapper = Join-Path $env:TEMP ('oc-unlimited-run-' + [guid]::NewGuid().ToString('N') + '.cmd')
  $q = { param($s) "'" + (([string]$s) -replace "'", "''") + "'" }
  $argv = @('&', (& $q $script:Mgr))
  foreach ($a in $CmdArgs) { $argv += (& $q ([string]$a)) }
  $ps = ($argv -join ' ') + '; exit $LASTEXITCODE'
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
  $safeOut = ([string]$Out).Replace('"', '')
  $safeErr = ([string]$Err).Replace('"', '')
  $line = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + $enc + ' 1> "' + $safeOut + '" 2> "' + $safeErr + '"'
  # Start/done sentinels. The scheduled-task path cannot see the child process,
  # so completion used to be polled through Get-ScheduledTask: ~600 ms of CIM
  # work every 500 ms tick, which froze the panel for the whole run. The wrapper
  # running in the task writes these cheap marker files instead, so the hot
  # path is two Test-Path calls and never blocks the UI thread.
  $started = $wrapper + '.start'
  $done = $wrapper + '.done'
  $body = "@echo off`r`n" +
    (ConvertTo-CmdSafe ('echo start> "' + $started.Replace('"','') + '"')) + "`r`n" +
    (ConvertTo-CmdSafe $line) + "`r`n" +
    (ConvertTo-CmdSafe ('echo done> "' + $done.Replace('"','') + '"')) + "`r`n" +
    "exit /b 0`r`n"
  [IO.File]::WriteAllText($wrapper, $body, (Get-AnsiEncoding))
  return $wrapper
}

function Start-DeElevatedCmd([string[]]$CmdArgs, [string]$Out, [string]$Err) {
  try {
    $wrapper = New-RunnerWrapper $CmdArgs $Out $Err
    $name = New-LimitedTask $wrapper $script:Root
    return [pscustomobject]@{ Task = $name; Wrapper = $wrapper }
  } catch {
    Write-GuiLog ('de-elevated start failed: ' + $_.Exception.ToString())
    return $null
  }
}

# Elevated commands (the admin half of the wgcf buttons) are started directly by
# the panel. Start-Process -WindowStyle Hidden still shows a console/Windows
# Terminal window on this host, so run the same wrapper through the hidden
# wscript launcher and keep the process handle for pending/cancel.
function Start-HiddenCmd([string[]]$CmdArgs, [string]$Out, [string]$Err) {
  try {
    $wrapper = New-RunnerWrapper $CmdArgs $Out $Err
    $launcher = New-HiddenLauncher $wrapper
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'wscript.exe'
    $psi.Arguments = '"' + $launcher + '"'
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $script:Root
    $proc = [System.Diagnostics.Process]::Start($psi)
    return [pscustomobject]@{ Proc = $proc; Wrapper = $wrapper; Launcher = $launcher }
  } catch {
    Write-GuiLog ('hidden start failed: ' + $_.Exception.ToString())
    return $null
  }
}

# hand the interactive agent the requested token level; `start` detaches so the
# one-shot task can end immediately without taking the TUI with it
function Start-WindowTask([string]$Exe, [string[]]$Arguments, [string]$WorkDir, [string]$RunLevel) {
  try {
    if (-not (Test-Path $WorkDir)) { $WorkDir = $script:Root }
    $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
    $hasWt = Test-Path $wt
    $launchExe = $Exe
    $exeLiteral = "'" + ([string]$launchExe -replace "'", "''") + "'"
    $argLiterals = @($Arguments | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
    $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
    $highCfg = Join-Path (Join-Path $env:LOCALAPPDATA 'oc-unlimited') 'high-service.json'
    $highCfgLiteral = "'" + ($highCfg -replace "'", "''") + "'"
    $dirLiteral = "'" + ([string]$WorkDir -replace "'", "''") + "'"
    $highPw = [string]((Get-Content -LiteralPath $highCfg -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).password)
    $psCommand = "Set-Location -LiteralPath $dirLiteral; " + ([string][char]36) + 'env:OPENCODE_PASSWORD = (Get-Content ' + $highCfgLiteral + ' -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).password; ' + [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
    $wrapper = Join-Path $env:TEMP ('oc-unlimited-open-' + [guid]::NewGuid().ToString('N') + '.cmd')
    if ($hasWt) {
      $line = 'start "" "' + $wt + '" -w new -d "' + $WorkDir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
    } else {
      $line = 'start "" /D "' + $WorkDir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
    }
    $body = "@echo off`r`n$line`r`nexit /b 0`r`n"
    [IO.File]::WriteAllText($wrapper, (ConvertTo-CmdSafe $body), (Get-AnsiEncoding))
    $name = New-LimitedTask $wrapper $WorkDir $RunLevel
    $script:TaskCleanup += [pscustomobject]@{ Task = $name; Wrapper = $wrapper }
    return $true
  } catch {
    Write-GuiLog ('window task launch failed: ' + $_.Exception.ToString())
    return $false
  }
}

function Start-DeElevatedWindow([string]$Exe, [string[]]$Arguments, [string]$WorkDir) {
  return (Start-WindowTask $Exe $Arguments $WorkDir 'Limited')
}

function Start-ElevatedWindow([string]$Exe, [string[]]$Arguments, [string]$WorkDir) {
  return (Start-WindowTask $Exe $Arguments $WorkDir 'Highest')
}

function Remove-PendingTask {
  if (-not $script:Pending) { return }
  try {
    if ($script:Pending.ContainsKey('Task')) {
      try { Unregister-ScheduledTask -TaskName $script:Pending.Task -Confirm:$false -ErrorAction SilentlyContinue } catch {}
    }
    if ($script:Pending.ContainsKey('Wrapper')) {
      Remove-Item -LiteralPath $script:Pending.Wrapper -Force -ErrorAction SilentlyContinue
      $launcher = Get-LauncherPath $script:Pending.Wrapper
      if ($launcher) { Remove-Item -LiteralPath $launcher -Force -ErrorAction SilentlyContinue }
      foreach ($marker in @(($script:Pending.Wrapper + '.start'), ($script:Pending.Wrapper + '.done'))) {
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}
}

function Test-TaskDone([string]$Name) {
  try {
    $t = Get-ScheduledTask -TaskName $Name -ErrorAction Stop
    if ($t.State -in @('Running', 'Queued')) { return $false }
    # A freshly registered task reports Ready for a moment before its first
    # instance starts. 267009/267011 mean "running" / "has not yet run".
    $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction SilentlyContinue
    if ($info -and ($info.LastTaskResult -eq 267009 -or $info.LastTaskResult -eq 267011)) { return $false }
    return $true
  } catch { return $true }
}

function Test-PendingDone {
  if (-not $script:Pending) { return $false }
  if ($script:Pending.ContainsKey('Task')) {
    # Cheap sentinel first: the wrapper writes .start when it begins and .done
    # after the command exits, so a healthy run costs two file probes per tick.
    # Get-ScheduledTask is the expensive fallback (and is throttled) for the case
    # where the task never launched and no sentinel can appear.
    $done = [string]$script:Pending.Done
    if ($done -and (Test-Path -LiteralPath $done)) { return $true }
    $started = [string]$script:Pending.Started
    if ($started -and (Test-Path -LiteralPath $started)) { return $false }
    $now = Get-NowMs
    if (($now - [int64]$script:TaskPollAt) -ge 3000) {
      $script:TaskPollAt = $now
      return (Test-TaskDone $script:Pending.Task)
    }
    return $false
  }
  if (-not $script:Pending.Proc) { return $true }
  return [bool]$script:Pending.Proc.HasExited
}

function Cleanup-FinishedTasks {
  if (-not $script:TaskCleanup -or $script:TaskCleanup.Count -eq 0) { return }
  $keep = @()
  foreach ($item in @($script:TaskCleanup)) {
    if (Test-TaskDone $item.Task) {
      try { Unregister-ScheduledTask -TaskName $item.Task -Confirm:$false -ErrorAction SilentlyContinue } catch {}
      Remove-Item -LiteralPath $item.Wrapper -Force -ErrorAction SilentlyContinue
      $launcher = Get-LauncherPath $item.Wrapper
      if ($launcher) { Remove-Item -LiteralPath $launcher -Force -ErrorAction SilentlyContinue }
    } else { $keep += $item }
  }
  $script:TaskCleanup = $keep
}

# one-shots survive a crash; sweep them once per panel start
function Cleanup-Tasks {
  try {
    Get-ScheduledTask -TaskName ($script:RunnerPrefix + '*') -ErrorAction SilentlyContinue |
      ForEach-Object { try { Unregister-ScheduledTask -TaskName $_.TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch {} }
  } catch {}
  try {
    foreach ($pat in @('oc-unlimited-run-*.cmd', 'oc-unlimited-open-*.cmd', 'oc-unlimited-run-*.vbs', 'oc-unlimited-open-*.vbs')) {
      Get-ChildItem $env:TEMP -Filter $pat -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
    }
  } catch {}
  $script:TaskCleanup = @()
}

function Test-WarpBootAction {
  param($Action)
  $execName = [IO.Path]::GetFileName([string]$Action.Execute)
  $taskArgs = [string]$Action.Arguments
  if ($execName -ieq 'powershell.exe') { return [bool]($taskArgs -match 'oc-unlimited-gui\.ps1') }
  return $false
}

function Test-BootTask {
  try {
    $t = Get-ScheduledTask -TaskName 'OpenCode Unlimited' -ErrorAction Stop
    if ($t.Principal.RunLevel -ne 'Highest') { return $false }
    # Plain GUI owns boot on this machine.
    if (-not (Test-WarpBootAction $t.Actions[0])) { return $false }
    # A logon trigger with no delay fires before DHCPv6/WARP is usable.
    $delay = ''
    try { $delay = [string]$t.Triggers[0].Delay } catch {}
    if (-not $delay -or $delay -eq 'PT0S') { return $false }
    return $true
  } catch { return $false }
}

function Repair-BootTask {
  try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ($script:Root + '\oc-unlimited-gui.ps1') + '" -NoConsole') `
      -WorkingDirectory $script:Root
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
    # Give DHCPv6/WARP a head start; the panel retries anyway if this is not enough.
    try { $trigger.Delay = 'PT30S' } catch {}
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
      -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'OpenCode Unlimited' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    return $true
  } catch {
    Write-GuiLog ('boot task repair failed: ' + $_.Exception.ToString())
    return $false
  }
}

# Open every chat in a brand-new Windows Terminal window. The session ID
# supplied by the picker is passed unchanged, so a fresh shell resumes history.
function Invoke-OpenCodeCard {
  param([switch]$Elevated)
  if (-not (Test-Path $script:Exe)) { Log "opencode.exe not found: $($script:Exe)"; return }
  $dir = $script:LastFolder
  if (-not (Test-Path $dir)) { $dir = $script:Root }
  $a = @()
  $sel = $comboSession.SelectedIndex
  if ($sel -ge 0 -and $sel -lt $script:Sessions.Count) {
    # A specific pick always uses -s <id>. --continue means "the last session"
    # and would silently override the pick, so it is never combined with -s.
    $s = $script:Sessions[$sel]
    if (-not (Test-SessionModelOk $s)) {
      Log "session $((Short-Id $s.Id))... is pinned to unavailable model '$($s.ModelId)'"
      $newId = New-SessionId -Directory $dir
      if ($newId) {
        $s = [pscustomobject]@{ Id = $newId }
        Log "opened a fresh session $((Short-Id $newId))... instead (old session untouched)"
        Populate-SessionPicker
      }
    }
    $a = @('-s', $s.Id)
    Log "opening session $((Short-Id $s.Id))..."
  } elseif ($chkCont.Checked) {
    $a = @('--continue')
    Log 'opening the last session (--continue)'
  } else {
    $newId = New-SessionId -Directory $dir
    if ($newId) {
      $a = @('-s', $newId)
      Log "created new session $((Short-Id $newId))..."
      Populate-SessionPicker
    }
  }
  Log "opening OpenCode in $dir"
  [void](Open-OpenCode $dir $a -Elevated:$Elevated)
}

function Get-HighLane {
  # Elevated windows attach to a High companion server so the phone bridge can
  # post into them live. --standalone would give them a private, unreachable
  # server instead (the old behavior that made high windows go stale).
  $dir = Join-Path $env:LOCALAPPDATA 'oc-unlimited'
  $cfgPath = Join-Path $dir 'high-service.json'
  $cfg = $null
  try { if (Test-Path $cfgPath) { $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json } } catch {}
  if (-not $cfg -or -not $cfg.port -or -not $cfg.password) {
    try { [void][IO.Directory]::CreateDirectory($dir) } catch {}
    $chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'.ToCharArray()
    $pw = -join (1..40 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    $cfg = [pscustomobject]@{ port = 28895; password = $pw }
    try {
      [IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
      try {
        $acl = Get-Acl -LiteralPath $cfgPath
        $acl.SetAccessRuleProtection($true, $false)
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')
        $acl.SetAccessRule($rule)
        Set-Acl -LiteralPath $cfgPath -AclObject $acl
      } catch {}
    } catch {}
  }
  $port = [int]$cfg.port
  $alive = $false
  try { $alive = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) } catch {}
  if (-not $alive -and (Test-Elevated)) {
    $old = $env:OPENCODE_PASSWORD
    $env:OPENCODE_PASSWORD = [string]$cfg.password
    try {
      Start-Process -FilePath $script:Exe -ArgumentList 'serve', '--port', ([string]$port) -WindowStyle Hidden -WorkingDirectory $script:Root | Out-Null
      for ($i = 0; $i -lt 40 -and -not $alive; $i++) {
        Start-Sleep -Milliseconds 250
        try { $alive = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) } catch {}
      }
    } finally {
      $env:OPENCODE_PASSWORD = $old
    }
    if ($alive) { Log "high lane service listening on 127.0.0.1:$port" }
    else { Log "high lane service did not start on 127.0.0.1:$port" }
  }
  return $cfg
}

function Register-HighSession([string]$SessionId, [int]$Port) {
  if (-not $SessionId) { return }
  $dir = Join-Path $env:LOCALAPPDATA 'oc-unlimited'
  $path = Join-Path $dir 'high-sessions.json'
  $map = @{}
  try {
    if (Test-Path $path) {
      $raw = Get-Content $path -Raw | ConvertFrom-Json
      foreach ($p in $raw.PSObject.Properties) { $map[$p.Name] = $p.Value }
    }
  } catch {}
  $map[$SessionId] = [pscustomobject]@{ port = $Port; at = (Get-Date).ToUniversalTime().ToString('o') }
  $cutoff = (Get-Date).ToUniversalTime().AddDays(-7)
  foreach ($k in @($map.Keys)) {
    $at = $null
    try { $at = [datetime]::Parse([string]$map[$k].at).ToUniversalTime() } catch {}
    if (-not $at -or $at -lt $cutoff) { $map.Remove($k) }
  }
  try {
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText($path, ($map | ConvertTo-Json -Depth 4 -Compress), (New-Object Text.UTF8Encoding $false))
  } catch {}
}

function Open-OpenCode([string]$Dir, [string[]]$Arguments, [switch]$Elevated) {
  if (-not (Test-Path $script:Exe)) { Log "opencode.exe not found: $($script:Exe)"; return $false }
  if (-not (Test-Path $Dir)) { $Dir = $script:Root }
  if (-not $Arguments -or $Arguments.Count -eq 0) { $Arguments = @($Dir) }
  if ($Elevated) {
    # A High TUI still talks to a shared server, and that server is what runs
    # tools. Attaching the elevated TUI to the High companion service keeps
    # tool execution elevated AND keeps the window live: the phone bridge posts
    # into that same server, so new turns appear without reopening the session.
    # --standalone would hide the session behind a private, unreachable server.
    $lane = Get-HighLane
    $lanePort = [int]$lane.port
    $laneAlive = $false
    try { $laneAlive = [bool](Get-NetTCPConnection -LocalPort $lanePort -State Listen -ErrorAction SilentlyContinue) } catch {}
    $elevArgs = @($Arguments)
    if ($laneAlive) {
      $elevArgs = @('--server', ('http://127.0.0.1:' + $lanePort)) + @($Arguments)
      $sidArg = ''
      for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
        if ($Arguments[$i] -eq '-s') { $sidArg = [string]$Arguments[$i + 1] }
      }
      Register-HighSession $sidArg $lanePort
    } else {
      Log "high lane not running; opening elevated OpenCode directly (no live bridge attach)"
    }
    if (Test-Elevated) {
      # Panel already elevated: launch directly.
      try {
        $exeLiteral = "'" + ([string]$script:Exe -replace "'", "''") + "'"
        $argLiterals = @($elevArgs | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
        $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
        $dirLiteral = "'" + ([string]$Dir -replace "'", "''") + "'"
        $highCfg = Join-Path (Join-Path $env:LOCALAPPDATA 'oc-unlimited') 'high-service.json'
        $highCfgLiteral = "'" + ($highCfg -replace "'", "''") + "'"
        $psCommand = "Set-Location -LiteralPath $dirLiteral; " + [string][char]36 + 'env:OPENCODE_PASSWORD = (Get-Content ' + $highCfgLiteral + ' -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).password; ' + [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
        $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
        if (Test-Path $wt) {
          Start-Process -FilePath $wt -ArgumentList ('-w new -d "' + $Dir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded) -WorkingDirectory $Dir
        } else {
          Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoLogo -NoExit -EncodedCommand ' + $encoded) -WorkingDirectory $Dir
        }
        Log 'opened OpenCode in a fresh terminal as ADMIN (already elevated)'
        return $true
      } catch {
        Log "failed to launch elevated OpenCode: $($_.Exception.Message)"
        return $false
      }
    }
    try {
      $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
      $hasWt = Test-Path $wt
      $launchExe = $script:Exe
      $exeLiteral = "'" + ([string]$launchExe -replace "'", "''") + "'"
      $argLiterals = @($elevArgs | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
      $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
      $dirLiteral = "'" + ([string]$Dir -replace "'", "''") + "'"
      $highCfg = Join-Path (Join-Path $env:LOCALAPPDATA 'oc-unlimited') 'high-service.json'
      $highCfgLiteral = "'" + ($highCfg -replace "'", "''") + "'"
      $psCommand = "Set-Location -LiteralPath $dirLiteral; " + [string][char]36 + 'env:OPENCODE_PASSWORD = (Get-Content ' + $highCfgLiteral + ' -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).password; ' + [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
      $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
      if ($hasWt) {
        $wtArgs = '-w new -d "' + $Dir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
        Start-Process -FilePath $wt -ArgumentList $wtArgs -WorkingDirectory $Dir -Verb RunAs
      } else {
        Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoLogo -NoExit -EncodedCommand ' + $encoded) -WorkingDirectory $Dir -Verb RunAs
      }
      Log 'opened OpenCode elevated via UAC prompt'
      return $true
    } catch {
      Log "failed to launch elevated OpenCode: $($_.Exception.Message)"
      return $false
    }
  }
  if (Test-Elevated) {
    $ok = Start-DeElevatedWindow $script:Exe $Arguments $Dir
    if ($ok) { Log 'opened OpenCode in a fresh terminal with a limited token' }
    return [bool]$ok
  }
  try {
    $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
    $hasWt = Test-Path $wt
    $launchExe = $script:Exe
    $exeLiteral = "'" + ([string]$launchExe -replace "'", "''") + "'"
    $argLiterals = @($Arguments | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
    $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
    $highCfg = Join-Path (Join-Path $env:LOCALAPPDATA 'oc-unlimited') 'high-service.json'
    $highCfgLiteral = "'" + ($highCfg -replace "'", "''") + "'"
    $dirLiteral = "'" + ([string]$Dir -replace "'", "''") + "'"
    $psCommand = "Set-Location -LiteralPath $dirLiteral; " + ([string][char]36) + 'env:OPENCODE_PASSWORD = (Get-Content ' + $highCfgLiteral + ' -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).password; ' + [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
    if ($hasWt) {
      $wtArgs = '-w new -d "' + $Dir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
      Start-Process -FilePath $wt -ArgumentList $wtArgs -WorkingDirectory $Dir
      Log 'opened OpenCode in a fresh Windows Terminal window'
    } else {
      Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoLogo -NoExit -EncodedCommand ' + $encoded) -WorkingDirectory $Dir
      Log 'opened OpenCode in a fresh PowerShell window (Windows Terminal not found)'
    }
    return $true
  } catch {
    Log "failed to launch OpenCode terminal: $($_.Exception.Message)"
    return $false
  }
}

function Reload-ModelList {
  $m = @()
  if (Test-Path $script:ModelsFile) {
    $m = @(Get-Content $script:ModelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
  }
  if ($m.Count -eq 0) { return }
  $sel = if ($combo -and $combo.SelectedItem) { $combo.SelectedItem.ToString() } else { '' }
  $script:KnownModels = @($m)
  $combo.BeginUpdate()
  try {
    $combo.Items.Clear()
    foreach ($x in $m) { [void]$combo.Items.Add($x) }
    $idx = [Array]::IndexOf($m, $sel)
    $combo.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
  } finally {
    $combo.EndUpdate()
  }
}

function Maybe-SyncModels {
  if ($script:Pending -or $script:RcState) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now - $script:ModelsSyncLast -lt 21600) { return }   # 6 h
  $h = Get-Health
  if (-not ($h -and $h.ok -eq $true)) { return }
  $script:ModelsSyncLast = $now
  Run-Mgr @('models-sync') 'periodic: sync models'
}

# run any oc2api command in the background, stream output into the box
function Disable-Buttons {
  # Keep the panel interactive while a long WARP/gateway operation runs.
  # Run-Mgr already serializes manager commands through $script:Pending; only
  # the cancel control needs to change state.
  $lblBusy.Text = 'working... (Cancel stops it; other commands are ignored until this run finishes)'
  Set-CancelActive $true
}

function Enable-Buttons {
  Set-CancelActive $false
  $lblBusy.Text = ''
}

function Run-Mgr {
  param([string[]]$CmdArgs, [string]$Label, [switch]$Background, [string]$Owner = '')
  $cmd = if ($CmdArgs.Count -gt 0) { ([string]$CmdArgs[0]).ToLower() } else { '' }
  $laneOwned = @('fresh', 'warp-fresh', 'warp-force', 'disconnect', 'wgcf-fresh', 'wgcf-next',
    'warp-reset', 'wgcf-use', 'wgcf-resume', 'autoscale', 'wgcf-register', 'wgcf-inventory',
    'wgcf-audit', 'wgcf-parallel', 'wgcf-rescan', 'wgcf-scan-ports', 'wgcf-cleanup',
    'wgcf-setup', 'lane-connect')
  if ((-not $Background) -and $cmd -and ($laneOwned -contains $cmd) -and (Test-UsqueLaneOwned)) {
    $msg = 'blocked: usque lane owns egress - stop Usque Lane first'
    Log $msg
    [Windows.Forms.MessageBox]::Show($msg, 'OpenCode Unlimited', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    return
  }
  # The egress recovery gate holds only scheduled work. A user click never
  # passes -Background, so it always runs; a held command must return before the
  # queue block, or it would queue and bypass the gate on drain.
  if ($Background -and -not (Test-EgressRecoveryAllows -Cmd $cmd -Owner $Owner)) { return }
  if ($script:Pending) {
    if (-not $script:MgrQueue) { $script:MgrQueue = New-Object System.Collections.ArrayList }
    # Do not silently swallow the click: queue one copy per distinct command and
    # surface it. Complete-Pending drains the queue, so clicks that land during a
    # long rotation still run afterwards instead of vanishing.
    $sig = (($CmdArgs | ForEach-Object { ([string]$_).ToLower() }) -join '|')
    $dup = $false
    foreach ($q in $script:MgrQueue) { if ($q.Sig -eq $sig) { $dup = $true; break } }
    if (-not $dup -and $script:MgrQueue.Count -lt $script:MgrQueueMax) {
      # An account pick is the interactive path: it must not sit behind a long
      # rotation/refill in FIFO order. The engine now makes the running sweep
      # yield as soon as it sees the pick, so run these first once it exits.
      $prio = ($CmdArgs.Count -gt 0 -and (@('wgcf-use', 'wgcf-next', 'wgcf-resume', 'warp-reset') -contains ([string]$CmdArgs[0]).ToLower()))
      $entry = [pscustomobject]@{ Args = @($CmdArgs); Label = $Label; Sig = $sig; Priority = $prio; Background = [bool]$Background; Owner = $Owner }
      if ($prio) {
        $at = 0
        while ($at -lt $script:MgrQueue.Count -and $script:MgrQueue[$at].Priority) { $at++ }
        $script:MgrQueue.Insert($at, $entry)
        Log ('priority: {0} (the running sweep yields, then this runs next)' -f $Label)
      } else {
        [void]$script:MgrQueue.Add($entry)
        Log ('queued: {0} (runs when the current command finishes)' -f $Label)
      }
    }
    $script:QueuedCount = $script:MgrQueue.Count
    $lblBusy.Text = if ($script:MgrQueue.Count -gt 0) { ('busy - {0} queued' -f $script:MgrQueue.Count) } else { 'busy - wait for current command' }
    return
  }
  if ((Test-Elevated) -and -not (Test-MgrUnchanged)) {
    Log 'oc2api.ps1 changed on disk - restart the panel before running elevated commands'
    return
  }
  Disable-Buttons
  Log "> $Label"
  $out = [IO.Path]::GetTempFileName()
  $err = [IO.Path]::GetTempFileName()
  if ((Test-Elevated) -and -not (Test-AdminCommand $CmdArgs)) {
    # Limited token: gateway, opencode, and read-only probes must not run High.
    $r = Start-DeElevatedCmd $CmdArgs $out $err
    if (-not $r) {
      Enable-Buttons
      Log 'could not start the de-elevated runner (see oc-unlimited-gui.log)'
      return
    }
    $script:TaskPollAt = Get-NowMs
    $script:Pending = @{ Task = $r.Task; Wrapper = $r.Wrapper; Started = ($r.Wrapper + '.start'); Done = ($r.Wrapper + '.done'); Out = $out; Err = $err; Label = $Label; ShownOut = 0; ShownErr = 0; SawClean = $false; Background = [bool]$Background; Owner = $Owner; Cmd = $cmd; StartedAt = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  } else {
    # quote the path: Start-Process joins the array without quoting
    $r = Start-HiddenCmd $CmdArgs $out $err
    if (-not $r) {
      Enable-Buttons
      Log 'could not start the command (see oc-unlimited-gui.log)'
      return
    }
    $script:Pending = @{ Proc = $r.Proc; Wrapper = $r.Wrapper; Launcher = $r.Launcher; Out = $out; Err = $err; Label = $Label; ShownOut = 0; ShownErr = 0; SawClean = $false; Background = [bool]$Background; Owner = $Owner; Cmd = $cmd; StartedAt = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  }
  if ($script:CancelBtn) { Set-CancelActive $true }
  $script:PendingTimer.Start()
}

# Pop one queued manager command once the current one finishes. Called from
# Complete-Pending so a click that arrived mid-run is executed next, and from
# Cancel-Pending after the cancel cleanup has been dispatched.
function Start-NextQueuedMgr {
  if ($script:Pending) { return }
  while ($script:MgrQueue -and $script:MgrQueue.Count -gt 0) {
    $next = $script:MgrQueue[0]
    $script:MgrQueue.RemoveAt(0)
    $bg = $false; $own = ''
    if ($next.PSObject.Properties['Background']) { $bg = [bool]$next.Background }
    if ($next.PSObject.Properties['Owner']) { $own = [string]$next.Owner }
    # A scheduled command queued before the gate armed must not run when it
    # drains. Drop it and let the next tick re-evaluate.
    if ($bg -and -not (Test-EgressRecoveryAllows -Cmd ([string]$next.Args[0]).ToLower() -Owner $own)) { continue }
    # A free-usage priority rotation (or a manual force rotate) posted the yield
    # marker to preempt the command that just finished. Clear it before the
    # rotation starts, or the rotation would honor its own marker at the first
    # checkpoint and stop before testing a single account.
    if ($own -eq 'free-usage' -or $own -eq 'force-rotate') { Clear-FreeUsageYield }
    Run-Mgr $next.Args $next.Label -Background:$bg -Owner $own
    return
  }
}

# Gateway start/stop/restart own the :8083 model router too. Clients point at
# the router, so it must never sit dark while the gateway is up or linger
# after an explicit stop. The second Run-Mgr call queues behind the first.
function Invoke-GatewayStart([string]$Label = 'start gateway', [string]$Verb = 'start') {
  Run-Mgr @($Verb) $Label
  Run-Mgr @('router', 'on') 'start model router'
}
function Invoke-GatewayStop([string]$Label = 'stop gateway') {
  Run-Mgr @('stop') $Label
  Run-Mgr @('router', 'stop') 'stop model router'
}

# Encoding is detected once per stream from its BOM, matching what Get-Content
# would have used. A cmd `1> file` redirect writes raw 8-bit bytes with no BOM,
# which is what [Text.Encoding]::Default decodes. Returns $null for UTF-16 so the
# caller can fall back to the full-read path (a 2-byte scan is not worth it).
function Get-StreamEncoding([string]$path) {
  try {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $b = New-Object byte[] 3
      $n = $fs.Read($b, 0, 3)
    } finally { $fs.Dispose() }
    if ($n -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return $null }
    if ($n -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { return $null }
    if ($n -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return (New-Object System.Text.UTF8Encoding($false)) }
  } catch {}
  return [Text.Encoding]::Default
}

# Read only the bytes appended since the last tick. Re-reading the whole file
# every 500ms was O(file) per tick - a long rotation's output file reaches a few
# hundred KB and the panel paid for it twice a second on the UI thread. The
# offset only advances past complete lines, so a byte split across ticks can
# never be mis-decoded.
function Emit-StreamTail([string]$path, [string]$field) {
  $posKey = 'Pos' + $field
  $encKey = 'Enc' + $field
  if (-not $script:Pending.ContainsKey($posKey)) { $script:Pending[$posKey] = [int64]0 }
  if (-not $script:Pending.ContainsKey($encKey)) { $script:Pending[$encKey] = $null }
  $pos = [int64]$script:Pending[$posKey]
  $len = [int64]0
  try { $len = (Get-Item -LiteralPath $path -ErrorAction Stop).Length } catch { return }
  if ($len -lt $pos) { $pos = [int64]0; $script:Pending[$posKey] = $pos }
  if ($len -eq $pos) { return }
  if ($null -eq $script:Pending[$encKey]) { $script:Pending[$encKey] = Get-StreamEncoding $path }
  $enc = $script:Pending[$encKey]
  if ($null -eq $enc) {
    # UTF-16: keep the original full read so the line split stays correct.
    $lines = @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue)
    $shownKey = 'Shown' + $field
    $shown = [int]$script:Pending[$shownKey]
    for ($i = $shown; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -ne '') {
        Log $lines[$i]
        if ($lines[$i] -match 'clean block') { $script:Pending['SawClean'] = $true }
      }
    }
    $script:Pending[$shownKey] = $lines.Count
    $script:Pending[$posKey] = $len
    return
  }
  $buf = $null; $read = 0
  try {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      [void]$fs.Seek($pos, [IO.SeekOrigin]::Begin)
      $n = [int]($len - $pos)
      $buf = New-Object byte[] $n
      while ($read -lt $n) {
        $r = $fs.Read($buf, $read, $n - $read)
        if ($r -le 0) { break }
        $read += $r
      }
    } finally { $fs.Dispose() }
  } catch { return }
  if (-not $buf -or $read -le 0) { return }
  $start = 0
  if ($pos -eq 0) {
    if ($read -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) { $start = 3 }
  }
  for ($i = $start; $i -lt $read; $i++) {
    if ($buf[$i] -ne 10) { continue }
    $lineLen = $i - $start
    if ($lineLen -gt 0 -and $buf[$i - 1] -eq 13) { $lineLen-- }
    if ($lineLen -gt 0) {
      $line = $enc.GetString($buf, $start, $lineLen).TrimEnd("`r")
      Log $line
      if ($line -match 'clean block') { $script:Pending['SawClean'] = $true }
    }
    $start = $i + 1
  }
  $script:Pending[$posKey] = $pos + $start
}

function Emit-PendingLines {
  if (-not $script:Pending) { return }
  foreach ($fld in @('Out', 'Err')) {
    $f = $script:Pending[$fld]
    if (-not $f) { continue }
    if (-not (Test-Path -LiteralPath $f)) { continue }
    Emit-StreamTail $f $fld
  }
}

function Cancel-Pending {
  if (-not $script:Pending) { $lblBusy.Text = ''; return }
  $label = [string]$script:Pending.Label
  if ($script:Pending.ContainsKey('Task')) {
    try { Stop-ScheduledTask -TaskName $script:Pending.Task -ErrorAction SilentlyContinue } catch {}
    try {
      $w = [string]$script:Pending.Wrapper
      if ($w) {
        $leaf = [IO.Path]::GetFileName($w)
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -like "*$leaf*" } | ForEach-Object {
          & taskkill.exe /T /F /PID $_.ProcessId 2>$null | Out-Null
        }
      }
    } catch {}
  } else {
    $p = $script:Pending.Proc
    try {
      if (-not $p.HasExited) { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null }
    } catch {}
  }
  Emit-PendingLines
  foreach ($f in @($script:Pending.Out, $script:Pending.Err)) {
    try { Remove-Item $f -Force -ErrorAction SilentlyContinue } catch {}
  }
  Remove-PendingTask
  $script:Pending = $null
  $script:PendingTimer.Stop()
  if ($label -eq 'free-usage resume') { $script:FreeUsageBusy = $false; $script:FreeUsageBusySession = ''; $script:FreeUsageResumeStartedAt = [int64]0 }
  Enable-Buttons
  Log 'cancelled current command'
  # Cleanup is manual after cancel (auto-run made cancel look like it did nothing).
  if ($label -match 'rotation|fresh|wgcf|auto-scale|WARP') {
    Log 'rotation/WARP was cancelled; run "WARP -> Cleanup stale routes" if route is stuck'
  }
  Refresh-Status
  Start-NextQueuedMgr
}

function Complete-Pending {
  if (-not $script:Pending) { return }
  Emit-PendingLines
  if (-not (Test-PendingDone)) { return }
  $script:PendingTimer.Stop()
  Emit-PendingLines
  $cleanBlock = [bool]$script:Pending['SawClean']
  $label = [string]$script:Pending.Label
  foreach ($f in @($script:Pending.Out, $script:Pending.Err)) {
    try { Remove-Item $f -Force -ErrorAction SilentlyContinue } catch {}
  }
  Remove-PendingTask
  $script:Pending = $null
  if ($label -eq 'free-usage resume') { $script:FreeUsageBusy = $false; $script:FreeUsageBusySession = ''; $script:FreeUsageResumeStartedAt = [int64]0 }
  Enable-Buttons
  Refresh-Status
  Update-WgcfStatus
  if ($label -eq 'sync models' -or $label -eq 'periodic: sync models') {
    Reload-ModelList
    Log ("model picker reloaded (" + $script:KnownModels.Count + " models)")
  }
  if ($cleanBlock) {
    $notifyIcon.ShowBalloonTip(5000, 'OpenCode Unlimited', 'Clean WARP block found!', 'Info')
  }
  Start-NextQueuedMgr
}

function Update-WgcfStatus {
  $wgcfPath = Join-Path $script:Root 'wgcf\wgcf.exe'
  $script:WgcfReady = (Test-Path $wgcfPath)
}

# state.json names the last account rotation proved clean. If its tunnel is not
# already up (reboot, failed rotation, panel relaunch), reactivate it before the
# gateway starts so the panel never silently serves from the host IP.
function Test-WgcfResumeNeeded {
  if (-not (Test-Elevated)) { return $false }
  if (-not (Test-Path -LiteralPath $script:WgcfStateFile)) { return $false }
  try { $st = Get-Content -LiteralPath $script:WgcfStateFile -Raw | ConvertFrom-Json } catch { return $false }
  if (-not $st -or -not $st.active) { return $false }
  $method = [string]$st.method
  if ($method -and $method -ne 'wireguard' -and $method -ne 'wg-quick') { return $false }
  $profile = Join-Path $script:Root ('wgcf-accounts\' + $st.active + '\wgcf-profile.conf')
  if (-not (Test-Path -LiteralPath $profile)) { return $false }
  try {
    $svc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction Stop
    if ($svc.Status -eq 'Running') {
      # A running service is only proof when it carries the recorded account; a
      # crash mid-rotation can leave a candidate's conf installed instead.
      $activeConf = Join-Path $script:Root 'wgcf-accounts\wgcf-active.conf'
      if ((Test-Path -LiteralPath $activeConf) -and
          ((Get-FileHash -LiteralPath $activeConf -Algorithm SHA256).Hash -eq
           (Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash)) {
        return $false
      }
      return $true
    }
  } catch {}
  return $true
}

# Runs once the startup restore has completed (or failed): bring the gateway up
# against whatever egress the restore left in place.
function Maybe-StartAfterResume {
  if (-not $script:ResumeWgcfPending) { return }
  if ($script:Pending) { return }
  $script:ResumeWgcfPending = $false
  try {
    if (Start-GatewayIfDown) {
      $script:BootRetryUntil = [DateTimeOffset]::Now.AddSeconds($script:GatewayStaleSec + 120).ToUnixTimeSeconds()
      $script:BootRetryLast = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
  } catch { Write-GuiLog ('startup after resume: ' + $_.Exception.ToString()) }
}

# opt-in: restart the gateway if it stops answering after being up
function Maybe-Watchdog {
  if (-not $script:WatchdogOn) { return }
  if ($script:Pending) { return }
  $h = Get-Health
  if ($h) {
    $script:WatchdogWasUp = $true
    $script:WatchdogMisses = 0
    return
  }
  $age = Get-GatewayPidAge
  $listening = Test-GatewayPort
  if (-not $script:WatchdogWasUp) {
    # Never-ready but stuck process: recover after stale window.
    if ($listening -and $age -ge $script:GatewayStaleSec) {
      Log "watchdog: gateway never became ready after ${age}s - restarting it"
      Invoke-GatewayStart 'watchdog: restart stuck gateway'
    }
    return
  }
  $script:WatchdogMisses++
  if ($script:WatchdogMisses -ge 2) {
    $script:WatchdogMisses = 0
    Log 'watchdog: gateway stopped responding - restarting it'
    Invoke-GatewayStart 'watchdog: start gateway'
  }
}

# The logon task can fire before DHCPv6/WARP is usable. When the first start
# misses the 90s window, retry in the background for ten minutes so the panel
# recovers on its own instead of sitting STOPPED until a manual start.
function Maybe-BootRetry {
  if (-not $script:BootRetryUntil) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now -gt $script:BootRetryUntil) { $script:BootRetryUntil = 0; return }
  if ($script:Pending -or $script:RcState) { return }
  $h = Get-Health
  if ($h) { $script:BootRetryUntil = 0; return }
  # No link: nothing to recover until connectivity returns.
  if (-not (Test-InternetLink)) { return }
  # A live gateway behind a failing probe is not "down". Leave it alone until
  # it ages past the stale window; restarting it only prints "already running".
  $age = Get-GatewayPidAge
  $listening = Test-GatewayPort
  if ($listening -and $age -ge 0 -and $age -lt $script:GatewayStaleSec) { return }
  if ($now - $script:BootRetryLast -lt 60) { return }
  $script:BootRetryLast = $now
  if ($listening -and $age -ge $script:GatewayStaleSec) {
    Log "startup: gateway stuck not-ready for ${age}s - restarting it"
    Invoke-GatewayStart 'startup retry: restart stuck gateway'
  } else {
    Log 'startup: gateway still down - retrying'
    Invoke-GatewayStart 'startup retry: start gateway'
  }
}

# opt-in: grow the wgcf pool when the gateway reports WARP pressure
function Maybe-AutoScale {
  # A wgcf account only helps the direct opencode/<model> lane, never the
  # gateway's internal pool. Trigger the command on its own schedule and let
  # `autoscale` decide from real per-account burns, instead of firing on
  # gateway pressure (the wrong subsystem, which accounts cannot fix).
  if (-not $script:AutoScaleOn) { return }
  # Startup recovery owns the gateway; don't rotate the wgcf pool underneath it.
  if ($script:BootRetryUntil) { return }
  if ($script:Pending -or $script:RcState) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  # A pool at or below low water is already in trouble: recover on the short gap
  # so a dead verified window is refilled within a couple of minutes. Otherwise
  # keep the ordinary 10-min cadence.
  $dueNow = ((Get-WgcfCleanCount) -le $script:WgcfCleanLowWater)
  $gap = if ($dueNow) { [int]$script:AutoScaleRefillGapSec } else { 600 }
  if ($now - $script:AutoScaleLastRun -lt $gap) { return }
  # Growth/rotation takes the tunnel lock and can flip the direct egress, which
  # drops any in-flight request. Only run it while the gateway is idle; retry on
  # a later tick (don't consume the 10-min window while busy).
  $idle = Get-WgcfMonitorIdle
  if ($null -eq $idle) {
    $u = Get-WgcfUsageSince (Get-WgcfRotationEpoch)
    $idle = (($now - $u.lastAt) -gt $script:WgcfQuietSec)
  }
  if (-not $idle) { return }
  $script:AutoScaleLastRun = $now
  Run-Mgr @('autoscale') 'autoscale wgcf pool' -Background -Owner 'sched'
}

# Fresh-clean inventory: accounts whose latest attempt is a 200 inside the
# freshness window, excluding the account on the wire and the pinned backups.
function Get-WgcfCleanCount {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($script:WgcfCleanCountCacheAt -and ($now - [int64]$script:WgcfCleanCountCacheAt) -lt 30 -and $null -ne $script:WgcfCleanCountCache) { return [int]$script:WgcfCleanCountCache }
  $acctDir = Join-Path $script:Root 'wgcf-accounts'
  $path = Join-Path $acctDir 'attempts.log'
  if (-not (Test-Path -LiteralPath $path)) { $script:WgcfCleanCountCache = 0; $script:WgcfCleanCountCacheAt = $now; return 0 }
  $active = ''
  try { $active = [string](Get-Content -LiteralPath (Join-Path $acctDir 'state.json') -Raw | ConvertFrom-Json).active } catch {}
  # Identity epoch: drop attempt rows older than the account's current
  # credential files so a recycled index cannot report a previous identity's 200.
  $epoch = @{}
  foreach ($ed in @(Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue)) {
    if ($ed.Name -notmatch '^account_\d+$') { continue }
    $ef = Join-Path $ed.FullName 'wgcf-account.toml'
    if (-not (Test-Path -LiteralPath $ef)) { $ef = Join-Path $ed.FullName 'wgcf-profile.conf' }
    if (-not (Test-Path -LiteralPath $ef)) { continue }
    try { $epoch[$ed.Name] = ([DateTimeOffset](Get-Item -LiteralPath $ef).LastWriteTimeUtc).ToUnixTimeSeconds() } catch {}
  }
  $latest = @{}
  foreach ($ln in Get-Content -LiteralPath $path -ErrorAction SilentlyContinue) {
    $p = $ln -split "`t"
    if ($p.Count -lt 3) { continue }
    if (-not $epoch.ContainsKey($p[1])) { continue }
    $ts = [int64]0
    if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
    if ($ts -lt [int64]$epoch[$p[1]]) { continue }
    $latest[$p[1]] = @{ Ts = $ts; Code = $p[2] }
  }
  $n = 0
  foreach ($k in $latest.Keys) {
    if ($k -eq $active) { continue }
    if ($script:WgcfKeepAccounts -contains $k) { continue }
    $v = $latest[$k]
    if ($v.Code -eq '200' -and (($now - [int64]$v.Ts) -le $script:WgcfCleanFreshSec)) { $n++ }
  }
  $script:WgcfCleanCountCache = $n; $script:WgcfCleanCountCacheAt = $now
  return $n
}

# Inventory-driven audit: when fewer than WgcfCleanTarget fresh-clean accounts
# are ready, test a small batch in the background (the CLI tears each test down
# and restores the live account). A 10-minute floor keeps it from thrashing the
# route; when inventory stays full the floor ages out, so a drop triggers at once.
function Maybe-WgcfAudit {
  if (-not $script:AutoScaleOn) { return }
  # A sweep tears the tunnel down for the whole batch (~15s per candidate) and
  # only restores the live account at the end, so it drops in-flight requests.
  # When the gateway's own WARP pool is disabled, the direct lane IS the agent's
  # live egress, so skip the audit there and leave rotation to the idle-gated
  # scheduler; its inventory value is weak anyway (a /64 is per-activation).
  try {
    $cj = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
    if (-not ($cj.warp -and $cj.warp.enabled -eq $true)) { return }
  } catch { return }
  if ($script:BootRetryUntil) { return }
  if ($script:Pending -or $script:RcState) { return }
  if ($script:ResumeWgcfPending) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if (($now - $script:WgcfAuditLastRun) -lt 600) { return }
  $clean = Get-WgcfCleanCount
  if ($clean -ge $script:WgcfCleanTarget) { return }
  $batch = [Math]::Min(6, [Math]::Max(1, $script:WgcfCleanTarget - $clean))
  $script:WgcfAuditLastRun = $now
  Run-Mgr @('wgcf-audit', [string]$batch) ("audit wgcf pool ({0} clean, target {1})" -f $clean, $script:WgcfCleanTarget) -Background -Owner 'sched'
}

# Periodic re-verification of the stored clean inventory. Userspace probes are
# read-only against the live wire, so unlike the serial audit this is safe while
# the direct lane carries traffic. It runs every WgcfRescanIntervalSec while
# there is anything to re-check; a stored /64 that now returns 429 or is dark is
# burned/deleted, and the normal audit refills the freed slot.
function Maybe-WgcfRescan {
  if (-not $script:AutoScaleOn) { return }
  if ($script:BootRetryUntil) { return }
  if ($script:Pending -or $script:RcState) { return }
  if ($script:ResumeWgcfPending) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if (($now - $script:WgcfRescanLastRun) -lt $script:WgcfRescanIntervalSec) { return }
  $clean = Get-WgcfCleanCount
  if ($clean -le 0) { return }
  $script:WgcfRescanLastRun = $now
  Run-Mgr @('wgcf-rescan', [string]$script:WgcfRescanBatch) ("rescan clean inventory ({0} stored)" -f $clean) -Background -Owner 'sched'
}

# Proactive wgcf rotation. It rotates only the direct opencode/<model> lane
# (the wgcf account pool), not the gateway's internal WARP pool. The pool is
# rotated before the upstream free quota is spent: when uncached prompt tokens
# reach the budget, when the account reaches max age, or reactively on a 429.
# A request count is not a trigger, so a still-clean account is left alone.
# Budget is read from the routed-request log since the current tunnel epoch, so
# it needs no dashboard auth. A rotation only runs while the gateway reports
# zero in-flight requests.

# Unix time of the current tunnel activation (anything else resets the bucket).
function Get-WgcfRotationEpoch {
  try {
    if (-not (Test-Path -LiteralPath $script:WgcfStateFile)) { return [int64]0 }
    $st = Get-Content -LiteralPath $script:WgcfStateFile -Raw | ConvertFrom-Json
    if ($st -and $st.updated) { return [int64]$st.updated }
  } catch {}
  return [int64]0
}

# Sum direct-lane usage logged since the given epoch. A 429 leg is the reactive
# backstop, not budget spent. Returns requests, prompt tokens, a recent-429
# flag, and the last routed time (for the log-only idle fallback).
function Get-WgcfUsageSince([int64]$SinceEpoch) {
  $r = @{ requests = 0; tokens = [int64]0; recent429 = $false; lastAt = [int64]0 }
  if (-not (Test-Path -LiteralPath $script:LogPath)) { return $r }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $lines = Get-Content -LiteralPath $script:LogPath -Tail 800 -ErrorAction SilentlyContinue
  foreach ($ln in $lines) {
    if ($ln -notmatch '"event":"request_routed"') { continue }
    if ($ln -notmatch '"legs":"([^"]*)"') { continue }
    if ($Matches[1] -notmatch '@direct') { continue }
    if ($ln -notmatch '"time":"([^"]+)"') { continue }
    $t = [int64]0
    try { $t = [DateTimeOffset]::Parse($Matches[1]).ToUnixTimeSeconds() } catch { continue }
    if ($t -lt $SinceEpoch) { continue }
    if ($t -gt $r.lastAt) { $r.lastAt = $t }
    $status = 0
    if ($ln -match '"status":(\d+)') { $status = [int]$Matches[1] }
    if ($status -eq 429) {
      if (($now - $t) -le 120) { $r.recent429 = $true }
      continue
    }
    if ($status -ne 200) { continue }
    $r.requests++
    # Count only uncached prompt tokens. A request re-sends the whole
    # conversation, and ~97% of it is cache hits, so summing raw "in" inflated
    # the budget ~50x and fired the token trigger after ~2 requests.
    $inTok = [int64]0; $cached = [int64]0
    if ($ln -match '"in":(\d+)') { $inTok = [int64]$Matches[1] }
    if ($ln -match '"cached":(\d+)') { $cached = [int64]$Matches[1] }
    $r.tokens += [Math]::Max([int64]0, ($inTok - $cached))
  }
  return $r
}

# Dashboard endpoint + username, or $null when the WebUI is disabled.
function Get-WgcfWebUiBase {
  try {
    $cj = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
    if (-not $cj.webui -or $cj.webui.enabled -ne $true) { return $null }
    $listen = [string]$cj.webui.listen
    if (-not $listen) { $listen = '127.0.0.1:8081' }
    $port = ($listen -split ':')[-1]
    if (-not $port) { return $null }
    $user = if ($cj.webui.username) { [string]$cj.webui.username } else { 'admin' }
    $pass = if ($cj.webui.password) { [string]$cj.webui.password }
            elseif ($env:OC_UNLIMITED_WEBUI_PASSWORD) { $env:OC_UNLIMITED_WEBUI_PASSWORD }
            else { 'change-this-admin-password' }
    return @{ base = ("http://127.0.0.1:{0}" -f $port); user = $user; pass = $pass }
  } catch { return $null }
}

# Shared no-proxy HTTP client for the dashboard. The gateway clears proxy env
# for its own probes; the panel must do the same or a future WARP system proxy
# could swallow a loopback call. The CookieContainer carries the WebUI session.
function Get-WgcfHttpClient([string]$Base) {
  if ($script:WgcfHttpClient -and $script:WgcfHttpBase -eq $Base) { return $script:WgcfHttpClient }
  if ($script:WgcfHttpClient) { try { $script:WgcfHttpClient.Dispose() } catch {} }
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.UseProxy = $false
  $handler.CookieContainer = New-Object System.Net.CookieContainer
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(5)
  $script:WgcfHttpClient = $client
  $script:WgcfHttpBase = $Base
  return $client
}

function Reset-WgcfHttpClient {
  try { if ($script:WgcfHttpClient) { $script:WgcfHttpClient.Dispose() } } catch {}
  $script:WgcfHttpClient = $null
  $script:WgcfHttpBase = $null
}

# $true idle, $false busy, $null unknown (WebUI off/unreachable/bad creds).
function Get-WgcfMonitorMetrics {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now -lt $script:WgcfMonitorDownUntil) { return $null }
  if ($script:WgcfMonitorCache -and ((Get-NowMs) - $script:WgcfMonitorCacheAtMs) -lt 8000) { return $script:WgcfMonitorCache }
  $ui = Get-WgcfWebUiBase
  if (-not $ui) { return $null }
  $pass = if ($ui.pass) { $ui.pass } elseif ($env:OC_UNLIMITED_WEBUI_PASSWORD) { $env:OC_UNLIMITED_WEBUI_PASSWORD } else { 'change-this-admin-password' }
  try {
    $c = Get-WgcfHttpClient $ui.base
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
      $r = $c.GetAsync($ui.base + '/api/monitor').GetAwaiter().GetResult()
      try {
        if ($r.StatusCode -eq [System.Net.HttpStatusCode]::Unauthorized -and $attempt -eq 0) {
          $body = @{ username = $ui.user; password = $pass } | ConvertTo-Json
          $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
          $lr = $c.PostAsync($ui.base + '/api/auth/login', $content).GetAwaiter().GetResult()
          try {
            if (-not $lr.IsSuccessStatusCode) { throw 'webui login failed' }
          } finally { $lr.Dispose(); $content.Dispose() }
          continue
        }
        if (-not $r.IsSuccessStatusCode) { $script:WgcfMonitorDownUntil = $now + 30; $script:WgcfMonitorCache = $null; return $null }
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $j = $text | ConvertFrom-Json
        $ar = 0; $as = 0
        if ($null -ne $j.metrics.active_requests) { $ar = [int]$j.metrics.active_requests }
        if ($null -ne $j.metrics.active_streams) { $as = [int]$j.metrics.active_streams }
        # The rolling per-minute buckets are the only durable source of
        # "messages spent today" - the gateway log rotates on restart.
        $minutes = @()
        # The gateway exposes the rolling per-minute buckets as metrics.series
        # (older builds called them minutes); the literal field name matters.
        $series = if ($j.metrics -and $j.metrics.series) { $j.metrics.series } else { $null }
        if (-not $series -and $j.metrics -and $j.metrics.minutes) { $series = $j.metrics.minutes }
        if ($series) {
          foreach ($m in @($series)) {
            if (-not $m.minute) { continue }
            $minutes += [pscustomobject]@{
              minute  = [string]$m.minute
              total   = [int]$m.total
              success = [int]$m.success
              errors  = [int]$m.errors
            }
          }
        }
        $res = @{ active_requests = $ar; active_streams = $as; minutes = $minutes }
        $script:WgcfMonitorCache = $res
        $script:WgcfMonitorCacheAtMs = Get-NowMs
        return $res
      } finally { $r.Dispose() }
    }
    return $null
  } catch {
    Reset-WgcfHttpClient
    $script:WgcfMonitorDownUntil = $now + 60
    $script:WgcfMonitorCache = $null
    return $null
  }
}

# ---- durable message meter --------------------------------------------------
# One JSON line per minute (UTC ISO key + total/success/errors). The dashboard
# only keeps a rolling hour, so without this file a gateway restart erases the
# day's count - exactly when the free wall is closest.
# The 3s status tick used to parse this file three times per tick: once for the
# message meter, once for the quota forecast, once for the completion age. At
# 2.5k rows that was ~1.4s per parse on the UI thread, so the panel spent most
# of the tick inside ConvertFrom-Json - and it got worse every minute the ledger
# grew. One parse is cached per (path, mtime, length); the writer below refreshes
# the cache in place so its own rewrite never forces a re-read.
$script:LedgerCache = @{ Path = ''; Mtime = [int64]0; Length = [int64]0; Rows = @{} }
$script:LastCompletionAt = [int64]0
$script:LastCompletionStamp = ''

function Read-MessageLedger {
  param([string]$Path = $script:MessageLedgerFile)
  $empty = @{}
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $empty }
  $stamp = [int64]0; $len = [int64]0
  try {
    $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
    $stamp = $fi.LastWriteTimeUtc.Ticks
    $len = [int64]$fi.Length
  } catch { return $empty }
  $c = $script:LedgerCache
  if ($c -and $c.Path -eq $Path -and $c.Mtime -eq $stamp -and $c.Length -eq $len) { return $c.Rows }
  $rows = @{}
  foreach ($line in @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
    if (-not $line) { continue }
    try { $j = $line | ConvertFrom-Json } catch { continue }
    if (-not $j.minute) { continue }
    $rows[[string]$j.minute] = @{
      minute = [string]$j.minute
      total = [int]$j.total
      success = [int]$j.success
      errors = [int]$j.errors
    }
  }
  $script:LedgerCache = @{ Path = $Path; Mtime = $stamp; Length = $len; Rows = $rows }
  return $rows
}

function Get-LastCompletionAge {
  param([string]$Path = $script:MessageLedgerFile, [int64]$Now = 0)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $rows = Read-MessageLedger $Path
  if (-not $rows -or $rows.Count -eq 0) { return $null }
  # Derive the newest success from the shared cache instead of re-reading the
  # file; the scan is memoised against the same (path, mtime, length) identity.
  $c = $script:LedgerCache
  $stamp = if ($c) { ('{0}|{1}|{2}' -f $c.Path, $c.Mtime, $c.Length) } else { '' }
  if ($script:LastCompletionStamp -ne $stamp) {
    $best = [int64]0
    foreach ($k in @($rows.Keys)) {
      $r = $rows[$k]
      if (-not $r -or [int]$r.success -le 0) { continue }
      try { $u = [DateTimeOffset]::Parse([string]$r.minute).ToUniversalTime().ToUnixTimeSeconds() } catch { continue }
      if ($u -gt $best) { $best = $u }
    }
    $script:LastCompletionAt = $best
    $script:LastCompletionStamp = $stamp
  }
  if ([int64]$script:LastCompletionAt -le 0) { return $null }
  return [int]($Now - [int64]$script:LastCompletionAt)
}

function Get-MessagesToday {
  param([hashtable]$Rows, [int64]$Now = 0)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $today = [DateTimeOffset]::FromUnixTimeSeconds($Now).LocalDateTime.Date
  $total = [int]0; $success = [int]0; $errors = [int]0
  foreach ($k in @($Rows.Keys)) {
    $e = $Rows[$k]
    try { $stamp = [DateTimeOffset]::Parse([string]$e.minute).LocalDateTime.Date } catch { continue }
    if ($stamp -ne $today) { continue }
    $success += [int]$e.success
    $errors += [int]$e.errors
    $total += [int]$e.total
  }
  return @{ total = $total; success = $success; errors = $errors }
}

function Update-MessageLedgerFromMonitor {
  param($Metrics, [string]$Path = $script:MessageLedgerFile, [int64]$Now = 0)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  # The status timer fires every 3s; one read (and one HTTP fetch) every 30s
  # is plenty for a per-minute meter.
  if (($Now - [int64]$script:MessageLedgerLastAt) -lt 30) { return $script:MessageLedgerToday }
  $script:MessageLedgerLastAt = $Now
  if ($null -eq $Metrics -or -not $Metrics.minutes) { return $script:MessageLedgerToday }
  try {
    $rows = Read-MessageLedger $Path
    foreach ($m in @($Metrics.minutes)) {
      if (-not $m.minute) { continue }
      $key = [string]$m.minute
      $old = if ($rows.ContainsKey($key)) { $rows[$key] } else { @{ total = 0; success = 0; errors = 0; identity = '' } }
      # A later read of the same minute is cumulative; keep the high-water mark.
      $rows[$key] = @{
        minute = $key
        # Stamp the lane that owned the minute so per-identity quota learning
        # does not inherit another identity's usage after a rotation.
        identity = if ($old.identity) { [string]$old.identity } else { Get-QuotaIdentity }
        total = [Math]::Max([int]$old.total, [int]$m.total)
        success = [Math]::Max([int]$old.success, [int]$m.success)
        errors = [Math]::Max([int]$old.errors, [int]$m.errors)
      }
    }
    # Two days is enough for "today" plus a rollover boundary; bounded file.
    $cutoff = [DateTimeOffset]::FromUnixTimeSeconds($Now).AddDays(-2)
    $keep = @()
    foreach ($k in @($rows.Keys)) {
      try { $stamp = [DateTimeOffset]::Parse([string]$rows[$k].minute) } catch { continue }
      if ($stamp -ge $cutoff) { $keep += $rows[$k] }
    }
    # The cache handed back below must mirror the file, not the pre-filter
    # dictionary: a dropped row left in it would reappear on the next read and
    # inflate the meter.
    $rows = @{}
    foreach ($r in @($keep)) { $rows[[string]$r.minute] = $r }
    $obj = @($keep | Sort-Object { [DateTimeOffset]::Parse([string]$_.minute) } | ForEach-Object {
      [pscustomobject]@{ minute = $_.minute; total = $_.total; success = $_.success; errors = $_.errors }
    })
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # Serialize each row on its own line. ConvertTo-Json collects an array
    # into one JSON array when piped whole, which Read-MessageLedger cannot
    # parse as a single row.
    $lines = @($obj | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 })
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($lines -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
    # Hand the rows we just wrote back to the cache with the new stamp, so the
    # next tick reads memory instead of re-parsing the file it just produced.
    try {
      $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
      $script:LedgerCache = @{ Path = $Path; Mtime = $fi.LastWriteTimeUtc.Ticks; Length = [int64]$fi.Length; Rows = $rows }
    } catch {}
    $script:MessageLedgerToday = Get-MessagesToday -Rows $rows -Now $Now
  } catch {
    Log ('message ledger: ' + $_.Exception.Message)
  }
  return $script:MessageLedgerToday
}

# ---- learned quota ---------------------------------------------------------
# The upstream never publishes the per-identity message cap, but every wall
# carries retryAfterMs. Correlating it with the message ledger gives an
# observed cap and a reset time, so the pre-warm can fire before the wall.
function Read-QuotaLearn {
  param([string]$Path = $script:QuotaLearnFile)
  $rows = @{}
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $rows }
  try {
    $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($p in @($j.PSObject.Properties)) {
      $e = $p.Value
      $rows[$p.Name] = @{
        cap = [int]$e.cap; resetAtMs = [int64]$e.resetAtMs
        windowSec = [int]$(if ($e.PSObject.Properties.Name -contains 'windowSec' -and [int]$e.windowSec -gt 0) { $e.windowSec } else { [int]$script:QuotaLearnWindowSec })
        samples = [int]$e.samples; observedAt = [int64]$e.observedAt
        lastErrMs = [int64]$e.lastErrMs
      }
    }
  } catch {}
  return $rows
}

function Save-QuotaLearn {
  param([hashtable]$Rows, [string]$Path = $script:QuotaLearnFile, [int64]$Now = 0)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $obj = @{}
  $keep = @($Rows.Keys | Where-Object { $Rows[$_].cap -gt 0 } |
    Sort-Object { [int64]$Rows[$_].observedAt } -Descending | Select-Object -First 32)
  foreach ($k in $keep) { $obj[$k] = $Rows[$k] }
  try {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Compress -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
  } catch {}
}

function Get-LedgerSuccess {
  param([int64]$FromMs, [int64]$ToMs, [hashtable]$Rows, [string]$Identity = '')
  $sum = [int]0
  foreach ($k in @($Rows.Keys)) {
    $row = $Rows[$k]
    # Old ledger rows have no identity; they belong to whatever lane was live
    # when they were written, so keep them as legacy contributions.
    if ($Identity -and $row.identity -and ([string]$row.identity -ne $Identity)) { continue }
    try { $stamp = [DateTimeOffset]::Parse([string]$row.minute).ToUnixTimeMilliseconds() } catch { continue }
    if ($stamp -lt $FromMs -or $stamp -gt $ToMs) { continue }
    $sum += [int]$row.success
  }
  return $sum
}

function Record-QuotaWall {
  param([string]$Identity, [int64]$ErrorTsMs, [int64]$RetryAfterMs, [int64]$Now = 0,
        [string]$LedgerPath = $script:MessageLedgerFile, [string]$Path = $script:QuotaLearnFile)
  if (-not $Identity -or $ErrorTsMs -le 0 -or $RetryAfterMs -le 0) { return $false }
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $rows = Read-QuotaLearn $Path
  $e = if ($rows.ContainsKey($Identity)) { $rows[$Identity] } else { @{ cap = 0; resetAtMs = 0; samples = 0; observedAt = 0; lastErrMs = 0; windowSec = [int]$script:QuotaLearnWindowSec } }
  if ([int64]$e.lastErrMs -eq $ErrorTsMs) { return $false }
  $resetAtMs = $ErrorTsMs + $RetryAfterMs
  $windowStartMs = $resetAtMs - ([int64]$script:QuotaLearnWindowSec * 1000)
  $used = Get-LedgerSuccess -FromMs $windowStartMs -ToMs $ErrorTsMs -Rows (Read-MessageLedger $LedgerPath) -Identity $Identity
  if ($used -le 0) { return $false }
  $e.lastErrMs = $ErrorTsMs
  # Keep the highest observed cap: an earlier low count can be a different
  # bucket (short cooldown), while the daily wall is the ceiling we care about.
  if ([int]$used -gt [int]$e.cap) { $e.cap = [int]$used }
  $e.resetAtMs = $resetAtMs
  $e.windowSec = [int]$script:QuotaLearnWindowSec
  $e.samples = [int]$e.samples + 1
  $e.observedAt = $Now
  $rows[$Identity] = $e
  Save-QuotaLearn -Rows $rows -Path $Path -Now $Now
  return $true
}

function Get-QuotaForecast {
  param([string]$Identity, [int64]$Now = 0,
        [string]$LedgerPath = $script:MessageLedgerFile, [string]$Path = $script:QuotaLearnFile)
  if ($Now -le 0) { $Now = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  $all = Read-QuotaLearn $Path
  $nowMs = $Now * 1000
  $empty = @{ used = 0; cap = 0; pct = 0; resetAtMs = [int64]0; learned = $false }
  if (-not $Identity -or -not $all.ContainsKey($Identity)) { return $empty }
  $e = $all[$Identity]
  if ([int]$e.cap -le 0) { return $empty }
  $resetMs = [int64]$e.resetAtMs
  # Advance the learned 24h window until the next reset is in the future.
  $windowSec = [int64]$e.windowSec
  while ($resetMs -le $nowMs) { $resetMs += ($windowSec * 1000) }
  $startMs = $resetMs - ($windowSec * 1000)
  $used = Get-LedgerSuccess -FromMs $startMs -ToMs $nowMs -Rows (Read-MessageLedger $LedgerPath) -Identity $Identity
  $pct = [int][Math]::Floor(($used / [Math]::Max(1, [int]$e.cap)) * 100)
  return @{ used = $used; cap = [int]$e.cap; pct = $pct; resetAtMs = $resetMs; learned = $true }
}

# Tri-state idleness: $true/$false when the monitor answers, $null when it is
# unreachable (the caller falls back to a log-quiet heuristic).
function Get-WgcfMonitorIdle {
  $m = Get-WgcfMonitorMetrics
  if ($null -eq $m) { return $null }
  return ([int]$m.active_requests -eq 0 -and [int]$m.active_streams -eq 0)
}

# Publish the live lane state for the engine's rotation drain. Written every
# status tick (3s): the engine reads it right before it tears down a healthy
# tunnel. ok=false means the panel could not read the monitor (auth/blind), so
# the engine stays conservative instead of believing the lane is idle.
function Write-LaneState {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $m = Get-WgcfMonitorMetrics
  $obj = if ($null -eq $m) {
    [pscustomobject]@{ ts = $now; ok = $false; requests = -1; streams = -1 }
  } else {
    [pscustomobject]@{ ts = $now; ok = $true; requests = [int]$m.active_requests; streams = [int]$m.active_streams }
  }
  try {
    $dir = Split-Path -Parent $script:LaneStateFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$script:LaneStateFile.tmp"
    ($obj | ConvertTo-Json -Compress) | Set-Content -LiteralPath $tmp -Encoding ASCII -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $script:LaneStateFile -Force -ErrorAction Stop
  } catch {}
}

# Publish the live panel-owned state machines (pending pipeline, egress recovery,
# free-usage, restart+continue, scheduler, window) to a file the CLI and agents
# read. This is the counterpart to Write-LaneState: it names the states the panel
# already tracks in memory so `oc2api.ps1 state --json` can see them while the
# panel is hidden to the tray.
function Write-PanelState {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $pending = [pscustomobject]@{ state = 'idle'; label = ''; cmd = ''; owner = '' }
  if ($script:Pending) {
    $bg = [bool]$script:Pending.Background
    $pending.state = if ($bg) { 'running-background' } else { 'running-user' }
    $pending.label = [string]$script:Pending.Label
    $pending.cmd = [string]$script:Pending.Cmd
    $pending.owner = [string]$script:Pending.Owner
  }
  $egress = [pscustomobject]@{ state = 'inactive'; owner = ''; detail = '' }
  if ($script:EgressRecovery) {
    $g = $script:EgressRecovery
    $age = [int64]($now - [int64]$g.armedAt)
    # 'holding' is the real state whenever a command owns the panel: the gate is
    # armed but deliberately not letting background work run yet. 'armed' means
    # it is free to release on the next clean-egress proof.
    $held = [bool]($script:Pending -or ($script:MgrQueue -and $script:MgrQueue.Count -gt 0))
    $egress.state = if ($held) { 'holding' } else { 'armed' }
    $egress.owner = [string]$g.owner
    $egress.detail = ("holding {0}s, owner {1}" -f $age, $g.owner)
  }
  $freeState = if (-not $script:FreeUsageResumeOn) { 'off' } elseif ($script:FreeUsageBusy) { 'busy' } else { 'idle' }
  $free = [pscustomobject]@{ state = $freeState; detail = $(if ($script:FreeUsageBusySession) { [string]$script:FreeUsageBusySession } else { '' }) }
  $schedState = if (-not $script:WgcfSchedOn) { 'off' }
    elseif ($script:Pending -and ([string]$script:Pending.Cmd) -match '^(wgcf-next|wgcf-fresh|autoscale|wgcf-register|wgcf-inventory)$') { 'rotating' }
    else { 'idle' }
  $sched = [pscustomobject]@{ state = $schedState; detail = ''; autoRotate = [bool]$script:WgcfSchedOn }
  $win = if ($script:Restoring) { 'restoring' }
    elseif (-not $form.Visible) { if ($notifyIcon.Visible) { 'tray' } else { 'hidden' } }
    elseif ($form.WindowState -eq 'Minimized') { 'minimized' }
    else { 'visible' }
  $rc = if ($script:RcState) { [string]$script:RcState } else { 'idle' }
  $picker = [pscustomobject]@{
    state  = $(if ($script:PickerState) { [string]$script:PickerState } else { 'idle' })
    detail = $(if ($script:PickerDetail) { [string]$script:PickerDetail } else { '' })
  }
  $obj = [pscustomobject]@{
    ts              = $now
    pid             = $PID
    pending         = $pending
    egressRecovery  = $egress
    freeUsage       = $free
    scheduler       = $sched
    restartContinue = $rc
    window          = $win
    sessionPicker   = $picker
  }
  try {
    $dir = Split-Path -Parent $script:PanelStateFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$script:PanelStateFile.tmp"
    ($obj | ConvertTo-Json -Compress -Depth 4) | Set-Content -LiteralPath $tmp -Encoding ASCII -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $script:PanelStateFile -Force -ErrorAction Stop
  } catch {}
}

function Maybe-WgcfSched {
  if (-not $script:WgcfSchedOn) { return }
  # The gate's owner is the single recovery actor. A second scheduler rotation
  # would just queue behind it and burn the dead block again.
  if (Test-EgressRecoveryActive) { return }
  if ($script:Pending -or $script:RcState) { return }
  if ($script:ResumeWgcfPending) { return }
  if ($script:BootRetryUntil) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  # The gateway's own WARP pool owns egress when it is enabled; a wgcf tunnel
  # rotation cannot move the agent lane then.
  try {
    $cj = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
    if ($cj.warp -and $cj.warp.enabled -eq $true) { return }
  } catch { return }
  $h = Get-Health
  if (-not ($h -and $h.ok -eq $true)) { return }

  $epoch = Get-WgcfRotationEpoch
  $u = Get-WgcfUsageSince $epoch
  $reactive = [bool]$u.recent429
  # A recent 429 bypasses the proactive 10s cadence so egress moves promptly;
  # the proactive token/age path keeps its slower evaluation interval.
  if (-not $reactive -and (($now - $script:WgcfSchedLastEval) -lt $script:WgcfEvalSec)) { return }
  $script:WgcfSchedLastEval = $now

  $due = $false; $why = ''
  # With no recorded epoch the tunnel age is unknown and cumulative usage spans
  # past activations, so the token/age triggers are skipped; the reactive 429
  # and the learned message budget (which carries its own window) still apply.
  # Learned daily message budget from the ledger + retryAfterMs. This is the
  # meter that actually walls the lane, so at 80% it becomes a rotation trigger
  # (on the idle gate below), not just a pre-warm hint.
  $fc = $null
  try { $fc = Get-QuotaForecast -Identity (Get-QuotaIdentity) -Now $now } catch {}
  $quotaWarm = (-not $script:WgcfReactiveOnly) -and $fc -and $fc.learned -and ([int]$fc.pct -ge 80)
  if ($reactive) {
    $due = $true; $why = 'recent 429 on direct lane'
  } elseif ($quotaWarm) {
    $due = $true; $why = ('learned message budget {0}% ({1}/{2})' -f $fc.pct, $fc.used, $fc.cap)
  } elseif ((-not $script:WgcfReactiveOnly) -and $epoch -gt 0 -and ($now - $epoch) -ge $script:WgcfMaxAgeSec) {
    $due = $true; $why = ('{0} min old' -f [int](($now - $epoch) / 60))
  }
  # 1:1 pre-warm: while the live block is still serving, at ~70% of its budget
  # make sure exactly one verified-clean spare is waiting. The sweep classifies
  # untested accounts first (probes are free) and registers only when none
  # passes, so "find another 1 clean block" never spends the registration API
  # unless it has to. The learned-budget rotation above uses the same spare;
  # at 80% it goes straight to the idle-gated swap instead of waiting.
  if (-not $script:WgcfReactiveOnly -and -not $due -and -not $reactive -and $epoch -gt 0) {
    $age70 = [int64][Math]::Floor($script:WgcfMaxAgeSec * 0.70)
    if (($now - $epoch) -ge $age70 -and
        (($now - [int64]$script:WgcfPreWarmLastAt) -ge $script:WgcfPreWarmGapSec)) {
      if ((Get-WgcfCleanCount) -lt $script:WgcfCleanTarget) {
        $script:WgcfPreWarmLastAt = $now
        $pct = [int][Math]::Floor((($now - $epoch) / [Math]::Max(1, [int64]$script:WgcfMaxAgeSec)) * 100)
        Log ('scheduler: pre-warm at ~{0}% of the block age ({1} min) - verifying one clean spare' -f $pct, [int](($now - $epoch) / 60))
        Run-Mgr @('autoscale') 'pre-warm: verify one clean spare' -Background -Owner 'sched'
      }
    }
  }
  if (-not $due) { return }
  $gap = if ($reactive) { $script:WgcfReactiveGapSec } else { $script:WgcfMinRotateGapSec }
  if (($now - $script:WgcfSchedLastRotate) -lt $gap) { return }

  # Rotate only while idle so the egress swap cannot cut an in-flight request.
  if ($reactive) {
    # A 429 is a hard stop for the current egress: move while the single request
    # that hit it is the only in-flight work and no stream is mid-body. Otherwise
    # fall back to full idle so a busy session is never cut.
    $m = Get-WgcfMonitorMetrics
    if ($null -eq $m) {
      $idle = (($now - $u.lastAt) -gt $script:WgcfQuietSec)
    } else {
      $idle = (([int]$m.active_requests -eq 0) -or (([int]$m.active_requests -le 1) -and ([int]$m.active_streams -eq 0)))
    }
    if (-not $idle) { return }
  } else {
    $idle = Get-WgcfMonitorIdle
    if ($null -eq $idle) {
      # Monitor blind: be conservative for a proactive flip - require a longer
      # routed-log quiet window, since request_routed lines are written at
      # completion and cannot prove a stream is closed.
      $idle = (($now - $u.lastAt) -gt [Math]::Max([int]$script:WgcfQuietSec, 15))
    }
    if ($idle) { $script:WgcfIdleStreak++ } else { $script:WgcfIdleStreak = 0 }
    # Require two consecutive idle evaluations so a lull between requests does
    # not count as idle.
    if ($script:WgcfIdleStreak -lt 2) { return }
  }

  $script:WgcfSchedLastRotate = $now
  $m = Get-SelectedModel
  if (-not (Enter-EgressRecovery -Owner 'sched')) { return }
  Log ('scheduler: wgcf-next ({0}) - rotating for {1}' -f $why, $m)
  Run-Mgr @('wgcf-next', $m) ('scheduler: wgcf-next ({0})' -f $why) -Background -Owner 'sched'
}

# ---------------------------------------------------------------- free-usage resume
# The free-model lane returns "Free usage limit reached" (429) with a ~12 h
# retryAfter, so the client leaves the session idle. Reading that exact error
# object out of the read-only DB is far more precise than scraping text (the
# words also appear in ordinary chat/tool output). These helpers detect it,
# wait for a fresh wgcf block, and resume the one session once per attempt.

function Read-FreeUsageLedger {
  param([string]$Path = $script:FreeUsageLedgerFile)
  $empty = @{ version = 1; sessions = @{}; observed = @{}; rotations = @{} }
  if (-not (Test-Path -LiteralPath $Path)) { return $empty }
  try {
    $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $sessions = @{}
    if ($j -and $j.sessions) {
      foreach ($p in $j.sessions.PSObject.Properties) {
        $s = $p.Value
        $sessions[$p.Name] = @{
          attempts       = [int]$s.attempts
          lastAttemptAt  = [int64]$s.lastAttemptAt
          errorCountSeen = [int]$s.errorCountSeen
          lastOutcome    = [string]$s.lastOutcome
          resolved       = [bool]$s.resolved
          holdUntil      = [int64]$(if ($s.PSObject.Properties.Name -contains 'holdUntil') { $s.holdUntil } else { 0 })
          holdLoggedAt   = [int64]$(if ($s.PSObject.Properties.Name -contains 'holdLoggedAt') { $s.holdLoggedAt } else { 0 })
          holdErrSec     = [int64]$(if ($s.PSObject.Properties.Name -contains 'holdErrSec') { $s.holdErrSec } else { 0 })
        }
      }
    }
    # Rotation budget per walled message: count/lastAt/holdUntil. Keeping it
    # keyed by message id means a new wall is a new budget, and the reset time
    # of the wall that was actually retried is what the wait is measured from.
    $rotations = @{}
    if ($j -and ($j.PSObject.Properties.Name -contains 'rotations') -and $j.rotations) {
      foreach ($p in $j.rotations.PSObject.Properties) {
        $rr = $p.Value
        $rotations[$p.Name] = @{
          count = [int]$rr.count
          lastAt = [int64]$rr.lastAt
          at = [int64]$(if ($rr.PSObject.Properties.Name -contains 'at') { $rr.at } else { 0 })
        }
      }
    }
    $observed = @{}
    if ($j -and $j.observed) {
      foreach ($p in $j.observed.PSObject.Properties) {
        $o = $p.Value
        $observed[$p.Name] = @{
          session = [string]$o.session
          type    = [string]$o.type
          status  = [int]$o.status
          at      = [int64]$o.at
          seenAt  = [int64]$o.seenAt
          outcome = [string]$o.outcome
        }
      }
    }
    return @{ version = 1; sessions = $sessions; observed = $observed; rotations = $rotations }
  } catch { return $empty }
}

function Save-FreeUsageLedger {
  param([hashtable]$Ledger, [string]$Path = $script:FreeUsageLedgerFile)
  try {
    $obj = @{ version = 1; sessions = @{}; observed = @{}; rotations = @{} }
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    foreach ($k in @($Ledger.sessions.Keys)) {
      $e = $Ledger.sessions[$k]
      if ([int64]$e.lastAttemptAt -gt 0 -and ($now - [int64]$e.lastAttemptAt) -gt $script:FreeUsageLedgerMaxAgeSec) { continue }
      $obj.sessions[$k] = $e
    }
    # Rotation budgets are bounded twice: by age and by count, so the file
    # cannot grow with every walled message.
    if ($Ledger.ContainsKey('rotations') -and $Ledger.rotations) {
      $rotKeep = New-Object System.Collections.Generic.List[object]
      foreach ($rk in @($Ledger.rotations.Keys)) {
        $re = $Ledger.rotations[$rk]
        if (-not $re) { continue }
        if (($now - [int64]$re.at) -gt $script:FreeUsageLedgerMaxAgeSec) { continue }
        $rotKeep.Add([pscustomobject]@{ key = $rk; entry = $re })
      }
      foreach ($it in @($rotKeep | Sort-Object { [int64]$_.entry.at } -Descending | Select-Object -First 32)) {
        $obj.rotations[$it.key] = $it.entry
      }
    }
    # Observations are evidence of a block the client healed on its own. Keep
    # them bounded the same way, newest first, so the ledger cannot grow.
    if ($Ledger.ContainsKey('observed') -and $Ledger.observed) {
      $fresh = New-Object System.Collections.Generic.List[object]
      foreach ($ok in @($Ledger.observed.Keys)) {
        $oe = $Ledger.observed[$ok]
        if (-not $oe) { continue }
        if (($now - [int64]$oe.at) -gt $script:FreeUsageLedgerMaxAgeSec) { continue }
        $fresh.Add([pscustomobject]@{ key = $ok; entry = $oe })
      }
      $keep = @($fresh | Sort-Object { [int64]$_.entry.at } -Descending | Select-Object -First 64)
      foreach ($it in $keep) { $obj.observed[$it.key] = $it.entry }
    }
    $tmp = "$Path.tmp"
    $json = $obj | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
  } catch { Log-FreeUsage ('free-usage: ledger write failed: ' + $_.Exception.Message) }
}

# Free-usage decisions must survive the UI: the output box is transient, so
# mirror them into the durable gui log as well.
function Log-FreeUsage([string]$m) {
  Log $m
  Write-GuiLog $m
}

# Record one compact observation per healed block so a self-healed incident is
# provable later. Evidence only: never counts as an attempt, never blocks a
# later genuine resume. Returns $true only when a new row was stored.
function Add-FreeUsageObservation {
  param([hashtable]$Ledger, $Signal, [int64]$Now)
  if (-not $Ledger.ContainsKey('observed') -or $null -eq $Ledger['observed']) { $Ledger['observed'] = @{} }
  $id = [string]$Signal.MessageId
  if (-not $id) { return $false }
  $at = [int64][Math]::Floor([int64]$Signal.ErrorTsMs / 1000)
  if ($Ledger['observed'].ContainsKey($id)) {
    if ([int64]$Ledger['observed'][$id].at -ge $at) { return $false }
  }
  $Ledger['observed'][$id] = @{
    session = [string]$Signal.SessionId
    type    = [string]$Signal.ErrorType
    status  = [int]$Signal.ErrorStatus
    at      = $at
    seenAt  = [int64]$Now
    outcome = 'self-healed'
  }
  return $true
}

# Reads every recent free-limit failure plus the context needed to decide
# whether it is still actionable (no newer user turn, no recovery, idle).
function Get-FreeUsageSignals {
  param([string]$DbPath = $script:SessionDb, [int64]$SinceMs = 0)
  if (-not (Test-Path -LiteralPath $DbPath)) { return @() }
  if ($SinceMs -le 0) {
    $SinceMs = [int64]([DateTimeOffset]::Now.AddSeconds(-$script:FreeUsageSignalMaxAgeSec).ToUnixTimeMilliseconds())
  }
  $py = @'
import sqlite3, json, sys
db, since_ms = sys.argv[1], int(sys.argv[2])

# A "block burned" error is any failure that a fresh wgcf /64 fixes: the
# client's own free lane (provider.free-limit), the gateway's upstream free
# quota (provider.quota 402/429), and the gateway giving up after its retries
# (provider.internal 502 "all upstream attempts failed" or 504 "upstream request
# timed out"). Transport aborts, auth failures, cancellations and unrelated
# provider errors are deliberately excluded.
def block(alias):
    d = alias + "data"
    t = "json_extract(%s,'$.error.type')" % d
    st = "CAST(json_extract(%s,'$.error.status') AS INTEGER)" % d
    msg = "json_extract(%s,'$.error.message')" % d
    return ("((%s IN ('provider.free-limit','provider.quota') AND %s IN (402,429))"
            " OR (%s='provider.internal' AND %s IN (502,504)"
            " AND (%s LIKE '%%all upstream attempts failed%%' OR %s LIKE '%%upstream request timed out%%')))"
            % (t, st, t, st, msg, msg))

try:
    conn = sqlite3.connect(f'file:{db}?mode=ro', uri=True, timeout=3)
    cur = conn.cursor()
    q = """
    SELECT sm.id, sm.session_id, sm.seq, sm.time_created,
           json_extract(sm.data,'$.error.type')   AS error_type,
           json_extract(sm.data,'$.error.status') AS error_status,
           s.directory, s.title, s.parent_id, s.time_archived, s.idle_outcome,
           (SELECT COUNT(*) FROM session_message u
              WHERE u.session_id = sm.session_id AND u.type='user' AND u.seq > sm.seq) AS user_after,
           (SELECT COUNT(*) FROM session_message e
              WHERE e.session_id = sm.session_id AND e.type='assistant'
                AND {BLOCK_E}) AS error_count,
           (SELECT COUNT(*) FROM session_message a
              WHERE a.session_id = sm.session_id AND a.type='assistant' AND a.seq > sm.seq) AS assistant_after,
           (SELECT json_extract(a.data,'$.error.type') FROM session_message a
              WHERE a.session_id = sm.session_id AND a.type='assistant' AND a.seq > sm.seq
              ORDER BY a.seq DESC LIMIT 1) AS last_assistant_error_type,
           (SELECT CASE WHEN {BLOCK_A} THEN 1 ELSE 0 END FROM session_message a
              WHERE a.session_id = sm.session_id AND a.type='assistant' AND a.seq > sm.seq
              ORDER BY a.seq DESC LIMIT 1) AS last_assistant_block,
           (SELECT z.type FROM session_message z
              WHERE z.session_id = sm.session_id ORDER BY z.seq DESC LIMIT 1) AS newest_type,
           (SELECT z.seq FROM session_message z
              WHERE z.session_id = sm.session_id ORDER BY z.seq DESC LIMIT 1) AS newest_seq,
           CAST(json_extract(sm.data,'$.error.retryAfterMs') AS INTEGER) AS retry_after_ms,
           (CASE WHEN json_extract(sm.data,'$.retry') IS NOT NULL THEN 1 ELSE 0 END) AS has_retry,
           (SELECT CASE WHEN json_extract(a.data,'$.retry') IS NOT NULL THEN 1 ELSE 0 END FROM session_message a
              WHERE a.session_id = sm.session_id AND a.type='assistant' AND a.seq > sm.seq
              ORDER BY a.seq DESC LIMIT 1) AS last_assistant_retry
    FROM session_message sm
    LEFT JOIN session_v2 s ON s.id = sm.session_id
    WHERE sm.type='assistant'
      AND {BLOCK_SM}
      AND sm.time_created >= ?
    ORDER BY sm.time_created DESC
    LIMIT 50
    """.replace('{BLOCK_SM}', block('sm.')).replace('{BLOCK_E}', block('e.')).replace('{BLOCK_A}', block('a.'))
    cur.execute(q, (since_ms,))
    rows = cur.fetchall()
    out = []
    for r in rows:
        out.append({
            'messageID': r[0], 'sessionID': r[1], 'seq': r[2], 'timeCreated': r[3],
            'errorType': r[4], 'errorStatus': r[5], 'directory': r[6], 'title': r[7],
            'parentID': r[8], 'archived': r[9], 'idleOutcome': r[10],
            'userAfter': r[11], 'errorCount': r[12], 'assistantAfter': r[13],
            'lastAssistantErrorType': r[14], 'lastAssistantBlock': r[15],
            'newestType': r[16], 'newestSeq': r[17],
            'retryAfterMs': r[18],
            'hasRetry': r[19], 'lastAssistantRetry': r[20],
        })
    print(json.dumps(out))
    conn.close()
except Exception as e:
    print(json.dumps({'error': str(e)}))
    sys.exit(1)
'@
  $pyExe = Get-PythonExe
  if (-not $pyExe) { return @() }
  $pyFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-freesig-' + [guid]::NewGuid().ToString('N') + '.py')
  Set-Content -LiteralPath $pyFile $py -Encoding UTF8
  try {
    $out = & $pyExe $pyFile $DbPath $SinceMs 2>"$pyFile.err"
    if ($LASTEXITCODE -ne 0 -or -not $out) {
      $err = Get-Content "$pyFile.err" -Raw -ErrorAction SilentlyContinue
      if ($err) { Log-FreeUsage ('free-usage: db read failed: ' + $err.Trim()) }
      return @()
    }
    $arr = $out | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $arr) { return @() }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($arr)) {
      if ($r.PSObject.Properties.Name -contains 'error') { Log-FreeUsage ('free-usage: db read: ' + $r.error); return @() }
      # The free-model wall is a daily window: retryAfterMs is when the
      # allocation refills. 0 when the tier did not report one. PS 5.1 has no
      # if-expression, so the reset stamp is computed here, not in the literal.
      $retryMs = [int64]$r.retryAfterMs
      $resetAtMs = [int64]0
      if ($retryMs -gt 0) { $resetAtMs = [int64]$r.timeCreated + $retryMs }
      [void]$list.Add([pscustomobject]@{
        MessageId              = [string]$r.messageID
        SessionId              = [string]$r.sessionID
        Seq                    = [int64]$r.seq
        ErrorTsMs              = [int64]$r.timeCreated
        ErrorType              = [string]$r.errorType
        ErrorStatus            = [int]$r.errorStatus
        Directory              = [string]$r.directory
        Title                  = [string]$r.title
        ParentId               = [string]$r.parentID
        Archived               = $r.archived
        IdleOutcome            = [string]$r.idleOutcome
        UserAfter              = [int]$r.userAfter
        ErrorCount             = [int]$r.errorCount
        AssistantAfter         = [int]$r.assistantAfter
        LastAssistantErrorType = [string]$r.lastAssistantErrorType
        LastAssistantBlock     = [bool]($r.lastAssistantBlock -eq 1)
        NewestType             = [string]$r.newestType
        NewestSeq              = [int64]$r.newestSeq
        RetryAfterMs           = $retryMs
        ResetAtMs              = $resetAtMs
        HasRetry               = [bool]($r.hasRetry -eq 1)
        LastAssistantRetry     = [bool]($r.lastAssistantRetry -eq 1)
      })
    }
    return $list
  } finally {
    Remove-Item $pyFile -Force -ErrorAction SilentlyContinue
    Remove-Item "$pyFile.err" -Force -ErrorAction SilentlyContinue
  }
}

# Is the system WARP client carrying traffic? One helper so the gate, the
# planner and the harness read the same seam instead of shelling warp-cli
# three different ways.
function Test-SystemWarpConnected {
  $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
  if (-not (Test-Path $warpExe)) { return $false }
  try { return (((& $warpExe --accept-tos status 2>&1) | Out-String) -match 'Status update:\s*Connected') } catch { return $false }
}

# System WARP lane proof: warp-reset records one {ts, ok} row per registration
# reset, and ok is only true when the reset's own probe answered 200. A row
# newer than the failure is therefore the same evidence a wgcf epoch is on the
# tunnel lane: the identity the wall keyed on is gone.
function Test-WarpResetSince([int64]$SinceMs) {
  try {
    $p = Join-Path $script:Root 'warp-reset-state.json'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $since = [int64][Math]::Floor($SinceMs / 1000)
    # PS 5.1 ConvertFrom-Json can hand back a single nested array through the
    # pipeline; unroll it before normalizing (same shape oc2api.ps1 guards).
    $hist = @((Get-Content -LiteralPath $p -Raw | ConvertFrom-Json))
    if ($hist.Count -eq 1 -and $hist[0] -is [System.Array]) { $hist = @($hist[0]) }
    foreach ($e in $hist) {
      if ($null -eq $e) { continue }
      if (-not ($e.PSObject.Properties.Name -contains 'ok')) { continue }
      if ([int64]$e.ts -gt $since -and [bool]$e.ok) { return $true }
    }
  } catch {}
  return $false
}

# Gate: the wgcf tunnel is the live agent egress and its block was activated
# after the failure. All OS reads are overridable so a harness can simulate a
# world without flipping the real tunnel.
# App-only lanes carry opencode through a loopback proxy instead of a system
# tunnel, so the "tunnel service Running" proof below does not apply to them.
function Test-AppLaneEgress {
  param([int64]$ErrorTsMs = 0)
  try {
    $p = Join-Path $script:Root 'wgcf-accounts\app-lane.json'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $j = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    if (-not $j -or -not $j.port -or -not $j.started) { return $false }
    if ($ErrorTsMs -gt 0 -and ([int64]$j.started * 1000) -le $ErrorTsMs) { return $false }
    $c = New-Object Net.Sockets.TcpClient
    try { $c.Connect('127.0.0.1', [int]$j.port); return $true } catch { return $false }
    finally { $c.Close() }
  } catch { return $false }
}

function Test-CleanAgentEgress {
  param([int64]$ErrorTsMs = 0, [switch]$SkipFreshness, [switch]$IgnoreIdle, [hashtable]$Override = @{})
  function O([string]$k, [scriptblock]$calc) {
    if ($Override -and $Override.ContainsKey($k)) { return $Override[$k] }
    return (& $calc)
  }
  $ready = O 'HealthReady' { $h = Get-Health; [bool]($h -and $h.ok -eq $true) }
  if (-not $ready) { return $false }
  $warp = O 'WarpEnabled' {
    try {
      $cj = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
      return [bool]($cj.warp -and $cj.warp.enabled -eq $true)
    } catch { return $false }
  }
  if ($warp) { return $false }
  # App-only lane: proof is a live loopback proxy started after the failure
  # (its rotation already probed the model through it before switching).
  if (-not $Override -or -not $Override.ContainsKey('AppLane')) {
    if (Test-AppLaneEgress -ErrorTsMs $ErrorTsMs) { return $true }
  } elseif ($Override['AppLane']) { return $true }
  # Usque lane: a live multi-exit pool is the agent egress, not the wgcf tunnel.
  # The gateway hops exits per request, so a resume is not pinned to the burned
  # block; a ready gateway plus one healthy exit is proof enough. No freshness
  # requirement here: the next request may land on a different /64 anyway.
  $usqueOn = O 'UsqueOn' { Get-UsqueLaneOn }
  if ($usqueOn) {
    $healthy = O 'UsqueHealthy' {
      try {
        $up = Join-Path $script:Root 'usque-pool.json'
        if (-not (Test-Path -LiteralPath $up)) { return 0 }
        $j = Get-Content -LiteralPath $up -Raw | ConvertFrom-Json
        if (-not $j.enabled) { return 0 }
        return [int](@($j.exits | Where-Object { $_ -and $_.healthy -eq $true }).Count)
      } catch { return 0 }
    }
    if ([int]$healthy -lt 1) { return $false }
    if (-not $IgnoreIdle) {
      $idle = O 'UsqueIdle' { $h = Get-Health; [bool]($h -and $h.ok -eq $true) }
      if (-not $idle) { return $false }
    }
    return $true
  }
  # System WARP lane: the gateway rides the host route (warp.enabled=false) and
  # warp-cli is the egress, with no wgcf account yet - the normal state right
  # after the WARP lane was connected. The tunnel checks below cannot describe
  # it, so this used to report "not clean" forever: the free-usage loop rotated
  # warp-reset every gap until its hourly cap and never resumed, even after a
  # reset whose own probe answered 200. Proof here is that recorded reset.
  $wgcfActive = $false
  if ($Override -and $Override.ContainsKey('State')) {
    $wgcfActive = [bool]([string]$Override['State'].active)
  } else {
    try {
      if (Test-Path -LiteralPath $script:WgcfStateFile) {
        $s0 = Get-Content -LiteralPath $script:WgcfStateFile -Raw | ConvertFrom-Json
        $wgcfActive = [bool]([string]$s0.active)
      }
    } catch {}
  }
  if (-not $wgcfActive) {
    $warpUp = O 'WarpConnected' { Test-SystemWarpConnected }
    if (-not $warpUp) { return $false }
    if ($SkipFreshness) { return $true }
    if ($ErrorTsMs -le 0) { return $false }
    return (Test-WarpResetSince $ErrorTsMs)
  }
  $active = ''; $method = ''; $updated = [int64]0
  if ($Override -and $Override.ContainsKey('State')) {
    $st = $Override['State']
    $active = [string]$st.active; $method = [string]$st.method; $updated = [int64]$st.updated
  } else {
    try {
      if (Test-Path -LiteralPath $script:WgcfStateFile) {
        $st = Get-Content -LiteralPath $script:WgcfStateFile -Raw | ConvertFrom-Json
        $active = [string]$st.active; $method = [string]$st.method; $updated = [int64]$st.updated
      }
    } catch {}
  }
  if (-not $active) { return $false }
  if ($method -and $method -ne 'wireguard' -and $method -ne 'wg-quick') { return $false }
  $tunnel = O 'TunnelStatus' {
    try { return (Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction Stop).Status.ToString() } catch { return 'Missing' }
  }
  if ($tunnel -ne 'Running') { return $false }
  $warpConnected = O 'WarpConnected' {
    $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    if (-not (Test-Path $warpExe)) { return $false }
    try { return (((& $warpExe --accept-tos status 2>&1) | Out-String) -match 'Status update:\s*Connected') } catch { return $false }
  }
  if ($warpConnected) { return $false }
  if (-not $IgnoreIdle) {
    $idle = O 'Idle' {
      $m = Get-WgcfMonitorIdle
      if ($null -ne $m) { return [bool]$m }
      $epoch = Get-WgcfRotationEpoch
      $u = Get-WgcfUsageSince $epoch
      return [bool](($([DateTimeOffset]::Now.ToUnixTimeSeconds()) - [int64]$u.lastAt) -gt $script:WgcfQuietSec)
    }
    if (-not $idle) { return $false }
  }
  if (-not $SkipFreshness) {
    if ($ErrorTsMs -le 0) { return $false }
    $errSec = [int64][Math]::Floor($ErrorTsMs / 1000)
    if ($updated -le $errSec) { return $false }
  }
  return $true
}

# ---------------------------------------------------------------- egress recovery gate
# One in-memory recovery session. Entered the moment a rotation is requested for
# a dead/free-limited lane; released only when a later activation is on the wire
# and the /64 actually moved (or after a hard timeout, or when the gateway goes
# down and the watchdog must take over).

function Read-WgcfStateSummary {
  try {
    if (-not (Test-Path -LiteralPath $script:WgcfStateFile)) { return @{ active = ''; method = ''; updated = [int64]0 } }
    $st = Get-Content -LiteralPath $script:WgcfStateFile -Raw | ConvertFrom-Json
    return @{ active = [string]$st.active; method = [string]$st.method; updated = [int64]$st.updated }
  } catch { return @{ active = ''; method = ''; updated = [int64]0 } }
}

# Current egress /64 via the Cloudflare trace. WireGuard owns the route, so the
# trace is direct; keep it short and proxy-free since it runs on the UI timer.
function Get-GuiEgressPrefix {
  try {
    $trace = & curl.exe -s --max-time 2 --noproxy '*' 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
    $ip = ((@($trace) | Where-Object { $_ -match '^ip=' }) -replace '^ip=','') -join ''
    if ($ip -notmatch ':') { return '' }
    $parts = $ip -split ':'
    if ($parts.Count -ge 4) { return (($parts[0..3] -join ':') + '::/64') }
    return ''
  } catch { return '' }
}

# A fresh clean probe recorded after the error is the fallback proof when the
# state write races the activation (epoch did not advance but the block did).
function Test-WgcfCleanSince([int64]$SinceMs) {
  try {
    $p = Join-Path $script:Root 'wgcf-accounts\attempts.log'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $since = [int64][Math]::Floor($SinceMs / 1000)
    foreach ($line in Get-Content -LiteralPath $p -ErrorAction SilentlyContinue) {
      $f = $line -split "`t"
      if ($f.Count -ge 3) {
        $ts = [int64]0
        if ([int64]::TryParse($f[0], [ref]$ts) -and $ts -gt $since -and $f[2] -eq '200') { return $true }
      }
    }
  } catch {}
  return $false
}

function Test-EgressRecoveryActive { return [bool]$script:EgressRecovery }

# Idempotent: returns true when this caller owns (or the gate is disabled, so
# recovery rotations still run with the feature off) and false when another
# actor already owns the recovery. The first enterer captures the bad lane.
function Enter-EgressRecovery {
  param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0, [switch]$Preempt)
  if (-not $script:EgressRecoveryOn) { return $true }
  if ($script:EgressRecovery) {
    if ($script:EgressRecovery.owner -eq $Owner) { return $true }
    if (-not $Preempt) { return $false }
    # A fresh 429 outranks proactive work: take the gate from the scheduler but
    # keep the original arm time and deadline so the hold stays bounded from
    # when the incident began, and refresh the bad lane to what is on the wire.
    $st = Read-WgcfStateSummary
    $script:EgressRecovery.owner = $Owner
    $script:EgressRecovery.errorTsMs = [int64]$ErrorTsMs
    $script:EgressRecovery.badEpoch = [int64]$st.updated
    $script:EgressRecovery.badAccount = [string]$st.active
    Log ('egress-recovery: preempted by {0} (priority over in-flight proactive work)' -f $Owner)
    return $true
  }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $st = Read-WgcfStateSummary
  $prefix = [string](Get-GuiEgressPrefix)
  $script:EgressRecovery = @{
    owner      = $Owner
    armedAt    = $now
    deadline   = $now + [int64]$script:EgressRecoveryMaxSec
    errorTsMs  = [int64]$ErrorTsMs
    badEpoch   = [int64]$st.updated
    badAccount = [string]$st.active
    badPrefix  = $prefix
    lastCheck  = [int64]0
    lastLog    = [int64]0
    timedOut   = $false
    aborted    = ''
  }
  $shown = if ($prefix) { $prefix } else { 'unknown' }
  Log ('egress-recovery: armed ({0}, bad {1}, epoch {2}, hold {3}s)' -f $st.active, $shown, $st.updated, $script:EgressRecoveryMaxSec)
  return $true
}

function Exit-EgressRecovery {
  param([string]$Why = 'released')
  if (-not $script:EgressRecovery) { return }
  $g = $script:EgressRecovery
  $elapsed = [DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$g.armedAt
  # Any release opens a clean retry ladder: a timed-out gate must not leave the
  # free-usage loop on a long backoff, and an aborted one hands control back.
  $script:FreeUsageRotateGapCur = $script:FreeUsageRotateGapSec
  $script:FreeUsageRotateEpoch = [int64]-1
  $how = if ($g.timedOut) { 'timed out' } elseif ($g.aborted) { 'aborted: ' + $g.aborted } else { 'clean' }
  Log ('egress-recovery: {0} after {1}s ({2})' -f $Why, $elapsed, $how)
  $script:EgressRecovery = $null
}

# Held set is explicit so a new command defaults to allowed. autoscale is the
# one exception: growth is recovery, so a starving pool may refill during the
# gate; everything above low water waits.
function Test-EgressRecoveryAllows {
  param([string]$Cmd = '', [string]$Owner = '')
  if (-not $script:EgressRecovery) { return $true }
  $c = ([string]$Cmd).ToLower()
  switch ($c) {
    'wgcf-rescan'    { return $false }
    'wgcf-audit'     { return $false }
    'wgcf-parallel'  { return $false }
    'wgcf-inventory' { return $false }
    'autoscale'      { return ((Get-WgcfCleanCount) -le $script:WgcfCleanLowWater) }
    'wgcf-next'      { return ([bool]$Owner -and $Owner -eq [string]$script:EgressRecovery.owner) }
  }
  return $true
}

# Called from the status timer before the schedulers so a release tick can also
# let held work run. Never blocks on the rotation: a pending command defers the
# proof, and the deadline bounds the whole gate.
function Advance-EgressRecovery {
  if (-not $script:EgressRecovery) { return }
  $g = $script:EgressRecovery
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now -ge [int64]$g.deadline) {
    $g.timedOut = $true
    Exit-EgressRecovery 'timeout'
    return
  }
  $h = Get-Health
  if (-not ($h -and $h.ok -eq $true)) {
    # Gateway liveness is the watchdog's job; never hold its recovery.
    $g.aborted = 'gateway down'
    Exit-EgressRecovery 'aborted'
    return
  }
  if ($script:Pending -or ($script:MgrQueue -and $script:MgrQueue.Count -gt 0)) {
    if (($now - [int64]$g.lastLog) -ge $script:EgressRecoveryLogGapSec) {
      $g.lastLog = $now
      Log ('egress-recovery: holding background ({0}s)' -f ($now - [int64]$g.armedAt))
    }
    return
  }
  if (($now - [int64]$g.lastCheck) -lt $script:EgressRecoveryProbeGapSec) { return }
  $g.lastCheck = $now
  $st = Read-WgcfStateSummary
  # A real activation advances the epoch; an unknown baseline (0) only needs a
  # non-zero epoch. A changed active account is independent corroboration.
  $advanced = if ([int64]$g.badEpoch -gt 0) { [int64]$st.updated -gt [int64]$g.badEpoch } else { [int64]$st.updated -gt 0 }
  $moved = ([bool]$g.badAccount -and [bool]$st.active -and ([string]$st.active -ne [string]$g.badAccount))
  if (-not (Test-CleanAgentEgress -SkipFreshness)) { return }
  # System WARP lane: a successful registration reset after the gate armed is
  # the whole proof - there is no wgcf epoch or /64 to compare, and without
  # this the gate sat on its 300s timeout holding background work.
  if ([int64]$g.errorTsMs -gt 0 -and (Test-WarpResetSince $g.errorTsMs)) {
    Exit-EgressRecovery 'released (warp reset)'
    return
  }
  $prefix = ''
  $prefixOk = $false
  if ($advanced -or $moved) {
    $prefix = [string](Get-GuiEgressPrefix)
    $prefixOk = ([bool]$prefix -and ([string]$prefix -ne [string]$g.badPrefix))
  }
  if ($prefixOk -and ($advanced -or $moved)) {
    Exit-EgressRecovery 'released'
    return
  }
  if ($g.errorTsMs -gt 0) {
    if (-not $prefix) { $prefix = [string](Get-GuiEgressPrefix) }
    if ([bool]$prefix -and ([string]$prefix -ne [string]$g.badPrefix) -and (Test-WgcfCleanSince $g.errorTsMs)) {
      Exit-EgressRecovery 'released (clean probe)'
      return
    }
  }
  if (($now - [int64]$g.lastLog) -ge $script:EgressRecoveryLogGapSec) {
    $g.lastLog = $now
    Log ('egress-recovery: holding background ({0}s, epoch {1} -> {2})' -f ($now - [int64]$g.armedAt), $g.badEpoch, $st.updated)
  }
}

# Run session-resume detached from the panel's Pending pipeline: the resumed
# agent can work for minutes, and its `opencode run --format json` stream must
# never hold the UI busy or dump raw JSON into the output box. Output goes to a
# temp file; only a one-line summary is logged when it exits.
function Start-FreeUsageResume([string]$Dir, [string]$SessionId, [string]$Prompt) {
  if ((Test-Elevated) -and -not (Test-MgrUnchanged)) {
    Write-GuiLog 'free-usage resume skipped: oc2api.ps1 changed on disk - restart the panel'
    return $false
  }
  $stamp = [guid]::NewGuid().ToString('N')
  $out = Join-Path $env:TEMP ('oc-free-usage-resume-' + $stamp + '.out')
  $err = Join-Path $env:TEMP ('oc-free-usage-resume-' + $stamp + '.err')
  $script:FreeUsageResumeOut = $out
  $script:FreeUsageResumeErr = $err
  $cmd = @('session-resume', $Dir, $SessionId, $Prompt)
  try {
    if ((Test-Elevated) -and -not (Test-AdminCommand $cmd)) {
      $r = Start-DeElevatedCmd $cmd $out $err
      if (-not $r) { throw 'de-elevated runner start failed' }
      $script:FreeUsageResumeTask = $r.Task
      $script:FreeUsageResumeWrapper = $r.Wrapper
      $script:FreeUsageResumeLauncher = $null
      $script:FreeUsageResumeProc = $null
    } else {
      $r = Start-HiddenCmd $cmd $out $err
      if (-not $r) { throw 'hidden runner start failed' }
      $script:FreeUsageResumeProc = $r.Proc
      $script:FreeUsageResumeTask = $null
      $script:FreeUsageResumeWrapper = $r.Wrapper
      $script:FreeUsageResumeLauncher = $r.Launcher
    }
    return $true
  } catch {
    Write-GuiLog ('free-usage resume start failed: ' + $_.Exception.ToString())
    foreach ($f in @($out, $err)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $script:FreeUsageResumeOut = ''
    $script:FreeUsageResumeErr = ''
    return $false
  }
}

function Test-FreeUsageResumeDone {
  if ($script:FreeUsageResumeTask) { return (Test-TaskDone $script:FreeUsageResumeTask) }
  if ($script:FreeUsageResumeProc) { return [bool]$script:FreeUsageResumeProc.HasExited }
  return $true
}

function Complete-FreeUsageResume {
  param([switch]$Force)
  if (-not $script:FreeUsageBusy) { return }
  if (-not $script:FreeUsageResumeTask -and -not $script:FreeUsageResumeProc) {
    # Nothing tracked: a start that half-failed leaves Busy true with no child.
    # Only -Force may clear that, so a missing handle is never silent success.
    if ($Force) {
      $script:FreeUsageBusy = $false
      $script:FreeUsageBusySession = ''
      $script:FreeUsageResumeStartedAt = [int64]0
    }
    return
  }
  if (-not $Force -and -not (Test-FreeUsageResumeDone)) { return }
  if ($Force) {
    # A hung resume must not keep running behind the panel and fight the next
    # one for the same session; stop it before releasing the flag.
    try {
      if ($script:FreeUsageResumeTask) { Stop-ScheduledTask -TaskName $script:FreeUsageResumeTask -ErrorAction SilentlyContinue }
      elseif ($script:FreeUsageResumeProc -and -not $script:FreeUsageResumeProc.HasExited) {
        & taskkill.exe /T /F /PID $script:FreeUsageResumeProc.Id 2>$null | Out-Null
      }
    } catch {}
  }
  $summary = 'finished'
  try {
    if ($script:FreeUsageResumeOut -and (Test-Path -LiteralPath $script:FreeUsageResumeOut)) {
      Copy-Item -LiteralPath $script:FreeUsageResumeOut -Destination (Join-Path $script:Root 'free-usage-resume-last.json') -Force -ErrorAction SilentlyContinue
      if (Select-String -LiteralPath $script:FreeUsageResumeOut -Pattern '"type":"skip"' -Quiet -ErrorAction SilentlyContinue) {
        $summary = 'skipped (session is open in a client)'
      } elseif (Select-String -LiteralPath $script:FreeUsageResumeOut -Pattern '"type":"error"','free usage limit','all upstream attempts failed' -Quiet -ErrorAction SilentlyContinue) {
        $summary = 'finished with an error'
      } elseif (Select-String -LiteralPath $script:FreeUsageResumeOut -Pattern 'TASK DONE' -Quiet -ErrorAction SilentlyContinue) {
        $summary = 'finished (TASK DONE)'
      }
    }
    if ($script:FreeUsageResumeErr -and (Test-Path -LiteralPath $script:FreeUsageResumeErr)) {
      $et = @(Get-Content -LiteralPath $script:FreeUsageResumeErr -Tail 3 -ErrorAction SilentlyContinue)
      if ($et.Count -gt 0 -and (($et -join ' ').Trim() -ne '')) { $summary += ' (stderr present)' }
    }
  } catch {}
  Log-FreeUsage ('free-usage: resume {0} {1}' -f $script:FreeUsageBusySession, $summary)
  if ($script:FreeUsageResumeTask) { try { Unregister-ScheduledTask -TaskName $script:FreeUsageResumeTask -Confirm:$false -ErrorAction SilentlyContinue } catch {} }
  if ($script:FreeUsageResumeWrapper) { Remove-Item -LiteralPath $script:FreeUsageResumeWrapper -Force -ErrorAction SilentlyContinue }
  if ($script:FreeUsageResumeLauncher) { Remove-Item -LiteralPath $script:FreeUsageResumeLauncher -Force -ErrorAction SilentlyContinue }
  foreach ($f in @($script:FreeUsageResumeOut, $script:FreeUsageResumeErr)) { if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
  $script:FreeUsageResumeProc = $null
  $script:FreeUsageResumeTask = $null
  $script:FreeUsageResumeWrapper = $null
  $script:FreeUsageResumeLauncher = $null
  $script:FreeUsageResumeOut = ''
  $script:FreeUsageResumeErr = ''
  $script:FreeUsageBusy = $false
  $script:FreeUsageBusySession = ''
  $script:FreeUsageResumeStartedAt = [int64]0
}

# Free-usage has priority over proactive WARP work. Classify whatever command
# currently owns the panel so the 429 path knows whether it may preempt it:
#   user      - a click: never cut it.
#   own       - a free-usage rotation is already in flight: do not stack another.
#   proactive - autoscale/audit/rescan/rotation: ask it to yield and rotate now.
#   otherbg   - background, but not WARP egress work: wait.
function Get-FreeUsagePendingClass {
  $p = $script:Pending
  if (-not $p) { return 'none' }
  $bg = $false; $owner = ''; $cmd = ''
  if ($p -is [hashtable]) {
    if ($p.ContainsKey('Background')) { $bg = [bool]$p.Background }
    if ($p.ContainsKey('Owner')) { $owner = [string]$p.Owner }
    if ($p.ContainsKey('Cmd')) { $cmd = [string]$p.Cmd }
  } else {
    if ($p.PSObject.Properties['Background']) { $bg = [bool]$p.Background }
    if ($p.PSObject.Properties['Owner']) { $owner = [string]$p.Owner }
    if ($p.PSObject.Properties['Cmd']) { $cmd = [string]$p.Cmd }
  }
  if ($owner -eq 'free-usage') { return 'own' }
  if (-not $bg) { return 'user' }
  if (@('autoscale', 'wgcf-audit', 'wgcf-rescan', 'wgcf-next', 'wgcf-parallel', 'wgcf-inventory') -contains $cmd.ToLower()) { return 'proactive' }
  return 'otherbg'
}

# The same timestamped marker a forced pick posts, so a running sweep stops at
# its next checkpoint and hands the wire to the priority rotation.
function Set-FreeUsageYield {
  try {
    $d = Split-Path -Parent $script:WgcfStateFile
    if (-not (Test-Path -LiteralPath $d)) { return }
    Set-Content -LiteralPath (Join-Path $d 'use-requested') -Value ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Encoding ASCII
  } catch {}
}

function Clear-FreeUsageYield {
  try {
    $d = Split-Path -Parent $script:WgcfStateFile
    Remove-Item -LiteralPath (Join-Path $d 'use-requested') -Force -ErrorAction SilentlyContinue
  } catch {}
}

# Manual priority rotation from the panel. It outranks a running command: post
# the yield marker so a sweep/rotation stops at its next checkpoint, take over
# the recovery gate when one is armed (otherwise the queued wgcf-next would be
# dropped on drain), then queue a priority rotation owned by 'force-rotate'.
# Start-NextQueuedMgr clears the marker before this rotation starts so it does
# not yield to its own request.
function Invoke-ForceRotate {
  $m = Get-SelectedModel
  if (Test-EgressRecoveryActive) {
    [void](Enter-EgressRecovery -Owner 'force-rotate' -Preempt)
  }
  if ($script:Pending) {
    Set-FreeUsageYield
    Log 'force rotate: preempting the current command (it yields at its next checkpoint)'
    Run-Mgr @('wgcf-next', $m) 'force rotate wgcf-next' -Owner 'force-rotate'
  } else {
    Run-Mgr @('wgcf-next', $m) ("force rotate wgcf-next ({0})" -f $m) -Owner 'force-rotate'
  }
}

function Maybe-FreeUsageResume {
  if (-not $script:FreeUsageResumeOn) { return }
  $now = Get-FreeUsageNow
  if ($script:FreeUsageBusy) {
    # A resume child that hangs (dead upstream, a prompt the agent never
    # answers) used to leave FreeUsageBusy true forever, so detection stopped
    # for the rest of the panel's life. Abandon it after the cap and let the
    # next tick decide again.
    if ([int64]$script:FreeUsageResumeStartedAt -gt 0 -and
        ($now - [int64]$script:FreeUsageResumeStartedAt) -ge $script:FreeUsageResumeStartCapSec) {
      Log-FreeUsage ('free-usage: resume {0} exceeded {1}s - abandoning it' -f $script:FreeUsageBusySession, $script:FreeUsageResumeStartCapSec)
      Complete-FreeUsageResume -Force
    }
    return
  }
  # A resume must not run while the gateway is leaving/restarting or a startup
  # restore is in flight: those would fight the route transition.
  if ($script:RcState -or $script:ResumeWgcfPending -or $script:BootRetryUntil) { return }
  # A fresh 429 outranks proactive WARP work, so detection still runs while a
  # sweep/audit/rotation is mid-flight. Only a click (never cut), our own
  # rotation (already handling it), or unrelated background work stops the scan.
  $pendClass = Get-FreeUsagePendingClass
  if ($pendClass -eq 'user' -or $pendClass -eq 'own' -or $pendClass -eq 'otherbg') { return }
  if (($now - $script:FreeUsageLastScan) -lt $script:FreeUsageScanSec) { return }
  $script:FreeUsageLastScan = $now
  $signals = @(Get-FreeUsageSignals)
  $ledger = Read-FreeUsageLedger
  # A session held for the reported quota window becomes due long after the
  # error has aged out of the normal 30-minute scan window, so the held session
  # gets one widened read when its window opens. Two misses 30s apart (a bad
  # sqlite read looks the same as a deleted session) release the hold.
  $heldId = ''; $heldUntil = [int64]0; $heldErrSec = [int64]0
  foreach ($hk in @($ledger.sessions.Keys)) {
    $he = $ledger.sessions[$hk]
    if ([int64]$he.holdUntil -gt 0 -and $now -ge ([int64]$he.holdUntil - 60)) {
      $heldId = $hk; $heldUntil = [int64]$he.holdUntil; $heldErrSec = [int64]$he.holdErrSec
      break
    }
  }
  if ($heldId) {
    $inWindow = $false
    foreach ($s in $signals) { if ($s.SessionId -eq $heldId) { $inWindow = $true; break } }
    if (-not $inWindow) {
      $wide = @()
      if ($heldErrSec -gt 0 -and $script:SessionDb -and (Test-Path -LiteralPath $script:SessionDb)) {
        $wide = @(Get-FreeUsageSignals -SinceMs ((([int64]$heldErrSec - 60) * 1000)))
      }
      if ($wide.Count -gt 0) {
        $signals = $wide
      } else {
        $heMiss = $ledger.sessions[$heldId]
        if ([int64]$heMiss.holdLoggedAt -gt 0 -and ($now - [int64]$heMiss.holdLoggedAt) -ge 30) {
          $heMiss.holdUntil = [int64]0
          $ledger.sessions[$heldId] = $heMiss
          Save-FreeUsageLedger $ledger
          Log-FreeUsage ('free-usage: {0} is gone from the session db - releasing the quota-window hold' -f $heldId)
        } elseif ([int64]$heMiss.holdLoggedAt -le 0) {
          $heMiss.holdLoggedAt = $now
          $ledger.sessions[$heldId] = $heMiss
          Save-FreeUsageLedger $ledger
        }
      }
    }
  }
  if ($signals.Count -eq 0) { return }
  # Drop entries whose session has since produced an assistant turn with no error.
  # A healed block that was never resumed is evidence, not an attempt: record it
  # once so the next incident is provable from the ledger, not just the DB.
  foreach ($s in $signals) {
    if ($s.AssistantAfter -gt 0 -and -not $s.LastAssistantErrorType) {
      if ($ledger.sessions.ContainsKey($s.SessionId)) {
        Log-FreeUsage ('free-usage: {0} recovered - clearing ledger' -f $s.SessionId)
        [void]$ledger.sessions.Remove($s.SessionId)
      } elseif (Add-FreeUsageObservation -Ledger $ledger -Signal $s -Now $now) {
        Log-FreeUsage ('free-usage: {0} self-healed ({1} {2}) - no resume needed' -f $s.SessionId, $s.ErrorType, $s.ErrorStatus)
      }
    }
  }
  # Persist now: the block-burned branch below returns early, and an observation
  # that is only held in memory is re-added and re-logged by every 10s scan until
  # a tick happens to reach the later save.
  Save-FreeUsageLedger $ledger
  # Rotation preemption is decided from the error alone. A later assistant row
  # does not prove the block healed: the client retries on the SAME dead block,
  # so its retry/stream rows used to be miscounted as "recovered" and hid a live
  # 429 from the egress gate until the session went fully idle (2+ min of a
  # proactive rotation holding the panel). Test-CleanAgentEgress is the only
  # proof that the block moved past the error, so use it for the gate and let
  # the stricter resume filters below apply only to resuming a session.
  $blockSig = $null
  foreach ($s in $signals) {
    if (-not $s.SessionId -or -not $s.MessageId) { continue }
    if ($s.Archived) { continue }
    if ($s.ParentId) { continue }
    if (@(402, 429, 502, 504) -notcontains $s.ErrorStatus) { continue }
    if ($s.HasRetry) { continue }
    if ($s.LastAssistantRetry) { continue }
    if (-not $s.Directory -or -not (Test-Path -LiteralPath $s.Directory)) { continue }
    $ageB = $now - [int64][Math]::Floor($s.ErrorTsMs / 1000)
    # A held session is read on a widened window once its quota window opens;
    # its error is deliberately old and must not be dropped for it.
    if ($ageB -gt $script:FreeUsageSignalMaxAgeSec -and $s.SessionId -ne $heldId) { continue }
    if ($ageB -lt $script:FreeUsageGraceSec) { continue }
    $blockSig = $s
    break
  }
  if ($blockSig -and [int64]$blockSig.RetryAfterMs -gt 0) {
    # Learn the observed daily cap from this wall before any rotation changes
    # the identity. Deduped per error timestamp, so 10s scans do not inflate
    # the sample count.
    try {
      $ident = Get-QuotaIdentity
      [void](Record-QuotaWall -Identity $ident -ErrorTsMs $blockSig.ErrorTsMs -RetryAfterMs $blockSig.RetryAfterMs)
    } catch {}
  }

  # A live block-burned error outranks any proactive work. Rotate as soon as the
  # error is terminal and old enough; Test-CleanAgentEgress (never a later
  # assistant row) is the only proof the block moved past it. Return after this
  # so a fresh 429 is never mistaken for a session that is ready to resume.
  #
  # The free-model wall reports retryAfterMs (~20 h, the daily window). A fresh
  # identity clears it, so a few rotations are worth trying - but once the
  # budget is spent the wall is a clock, not a block: holding for the reported
  # reset beats churning registrations into Cloudflare's hourly cap.
  $forceResume = $false
  if ($blockSig) {
    $errSecB = [int64][Math]::Floor($blockSig.ErrorTsMs / 1000)
    $rot = if ($ledger.ContainsKey('rotations') -and $ledger.rotations.ContainsKey($blockSig.MessageId)) {
      $ledger.rotations[$blockSig.MessageId]
    } else {
      @{ count = 0; lastAt = [int64]0; at = $now }
    }
    $holdUntil = [int64]0
    if ([int64]$blockSig.ResetAtMs -gt 0) {
      $holdUntil = [int64][Math]::Floor([int64]$blockSig.ResetAtMs / 1000) + [int64]$script:FreeUsageResetSlackSec
    }
    if ($holdUntil -gt 0 -and $now -ge $holdUntil) {
      $forceResume = $true
      if ($ledger.ContainsKey('rotations')) { [void]$ledger.rotations.Remove($blockSig.MessageId) }
      $when = [DateTimeOffset]::FromUnixTimeSeconds($holdUntil).LocalDateTime.ToString('HH:mm')
      Log-FreeUsage ('free-usage: quota window for {0} reopened at {1} - resuming without rotating' -f $blockSig.SessionId, $when)
    }
  }
  if ($blockSig -and -not $forceResume) {
    # Provider-side quota windows (e.g. "Free usage limit reached for 11 hours")
    # are not fixed by WARP/wgcf rotation. Hold until the reported reset instead
    # of burning registration attempts; the reopen path above resumes later.
    $isProviderQuota = $blockSig.ErrorType -in @('provider.free-limit', 'provider.quota')
    if ($isProviderQuota) {
      if ($holdUntil -gt ($now + 120)) {
        $hEntry = if ($ledger.sessions.ContainsKey($blockSig.SessionId)) { $ledger.sessions[$blockSig.SessionId] } else {
          @{ attempts = 0; lastAttemptAt = [int64]0; errorCountSeen = 0; lastOutcome = ''; resolved = $false; holdUntil = [int64]0; holdLoggedAt = [int64]0; holdErrSec = [int64]0 }
        }
        if ([int64]$hEntry.holdUntil -ne $holdUntil -or [int64]$hEntry.holdLoggedAt -le 0) {
          $hEntry.holdUntil = $holdUntil
          $hEntry.holdErrSec = [int64][Math]::Floor($blockSig.ErrorTsMs / 1000)
          if ([int64]$hEntry.holdLoggedAt -le 0) { $hEntry.holdLoggedAt = $now }
          $ledger.sessions[$blockSig.SessionId] = $hEntry
          Save-FreeUsageLedger $ledger
          $when = [DateTimeOffset]::FromUnixTimeSeconds($holdUntil).LocalDateTime.ToString('HH:mm')
          Log-FreeUsage ('free-usage: {0} hit {1} quota window - holding until {2} (no WARP rotation)' -f $blockSig.SessionId, $blockSig.ErrorType, $when)
        }
        return
      }
      # No/short reset time: still a provider quota, not a WARP block. Don't burn rotations.
      if (($now - [int64]$rot.at) -ge 300) {
        $rot.at = $now
        if ($ledger.ContainsKey('rotations')) { $ledger.rotations[$blockSig.MessageId] = $rot; Save-FreeUsageLedger $ledger }
        Log-FreeUsage ('free-usage: {0} hit {1} (no reset window) - skipping WARP rotation' -f $blockSig.SessionId, $blockSig.ErrorType)
      }
      return
    }
    if (-not (Test-CleanAgentEgress -ErrorTsMs $blockSig.ErrorTsMs)) {
      # A busy lane is not by itself a reason to rotate. If the active block
      # already moved past this error, resume now on the clean block instead of
      # waiting for an idle window: a resume starts a new run, it does not flip
      # the wire, so there is no in-flight request to cut.
      if (-not (Test-CleanAgentEgress -ErrorTsMs $blockSig.ErrorTsMs -IgnoreIdle)) {
      # Rotation budget: a fresh identity/64 is worth a few tries, then the
      # wall is the daily clock the tier reported. Hold for its reset instead
      # of spending Cloudflare's hourly registration cap for nothing.
      if ([int]$rot.count -ge [int]$script:FreeUsageRotateAttemptCap) {
        if ($holdUntil -gt 0) {
          # Record the hold on the session so the window opening is acted on
          # even after the error has aged out of the 30-minute scan window.
          $hEntry = if ($ledger.sessions.ContainsKey($blockSig.SessionId)) { $ledger.sessions[$blockSig.SessionId] } else {
            @{ attempts = 0; lastAttemptAt = [int64]0; errorCountSeen = 0; lastOutcome = ''; resolved = $false; holdUntil = [int64]0; holdLoggedAt = [int64]0; holdErrSec = [int64]0 }
          }
          if ([int64]$hEntry.holdUntil -ne $holdUntil) {
            $hEntry.holdUntil = $holdUntil
            $hEntry.holdErrSec = [int64][Math]::Floor($blockSig.ErrorTsMs / 1000)
            $hEntry.holdLoggedAt = [int64]0
            $ledger.sessions[$blockSig.SessionId] = $hEntry
          }
          if (($now - [int64]$rot.at) -ge 300) {
            $rot.at = $now
            $ledger.rotations[$blockSig.MessageId] = $rot
            Save-FreeUsageLedger $ledger
            $when = [DateTimeOffset]::FromUnixTimeSeconds($holdUntil).LocalDateTime.ToString('HH:mm')
            Log-FreeUsage ('free-usage: {0} rotation budget spent ({1}) - holding for the quota window at {2}' -f $blockSig.SessionId, $rot.count, $when)
          } elseif ($ledger.sessions.ContainsKey($blockSig.SessionId) -and [int64]$ledger.sessions[$blockSig.SessionId].holdUntil -eq $holdUntil) {
            Save-FreeUsageLedger $ledger
          }
        }
        return
      }
      # Need a rotation that lands after the failure. Only ask while the rest of
      # the egress path is healthy, and rate-limit the request.
      $basics = Test-CleanAgentEgress -SkipFreshness
      $epoch = Get-WgcfRotationEpoch
      $errSec = [int64][Math]::Floor($blockSig.ErrorTsMs / 1000)
      # A rotation that lands a clean block advances the epoch past the error.
      if ($epoch -gt $errSec) {
        $script:FreeUsageRotateGapCur = $script:FreeUsageRotateGapSec
        $script:FreeUsageRotateEpoch = [int64]-1
      }
      $usqueInfo = Get-UsqueLaneInfo
      $deadUsque = [bool]($usqueInfo.Configured -and $usqueInfo.Enabled -and $usqueInfo.Alive -le 0)
      if ($deadUsque) {
        Maybe-RebuildUsqueLane
        if (($now - [int64]$rot.at) -ge 300) {
          $rot.at = $now
          if ($ledger.ContainsKey('rotations')) { $ledger.rotations[$blockSig.MessageId] = $rot; Save-FreeUsageLedger $ledger }
          Log-FreeUsage 'free-usage: usque lane enabled but dead - rebuild requested, skipping WARP/wgcf rotation'
        }
        return
      }
      # Never stack a rotation behind one that is still running or queued, and if
      # the previous run did not advance the epoch, double the gap instead of
      # re-running the same serial scan on the next tick.
      if ($basics -and ($epoch -le $errSec) -and
          (-not $script:MgrQueue -or $script:MgrQueue.Count -eq 0) -and
          (($now - $script:FreeUsageRotateLastAt) -ge $script:FreeUsageRotateGapCur)) {
        if ($script:FreeUsageRotateLastAt -gt 0 -and $epoch -le $script:FreeUsageRotateEpoch) {
          $script:FreeUsageRotateGapCur = [Math]::Min(
            [Math]::Max($script:FreeUsageRotateGapCur * 2, $script:FreeUsageRotateGapSec),
            $script:FreeUsageRotateBackoffMaxSec)
        }
        $script:FreeUsageRotateLastAt = $now
        $script:FreeUsageRotateEpoch = $epoch
        # A proactive sweep holds the panel; a fresh 429 outranks it. Post the
        # yield marker so it stops at its next checkpoint, then take the gate
        # so our priority rotation is the next thing that runs.
        if ($pendClass -eq 'proactive') {
          Set-FreeUsageYield
          Log-FreeUsage 'free-usage: priority over in-flight proactive work - asking it to yield'
        }
        [void](Enter-EgressRecovery -Owner 'free-usage' -ErrorTsMs $blockSig.ErrorTsMs -Preempt)
        $m = Get-SelectedModel
        # WARP registration reset is the preferred rotation (like WARP version);
        # fall back to wgcf only when WARP is unavailable.
        $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
        $rotCmd = if (Test-Path -LiteralPath $warpExe) { 'warp-reset' } elseif ((Get-WgcfCleanCount) -gt 0) { 'wgcf-next' } else { 'warp-reset' }
        Log-FreeUsage ('free-usage: rotating egress for a fresh block ({0} via {1}, retry backoff {2}s)' -f $m, $rotCmd, $script:FreeUsageRotateGapCur)
        Run-Mgr @($rotCmd, $m) ("free-usage: rotate for clean block ({0} via {1})" -f $m, $rotCmd) -Background -Owner 'free-usage'
        if ($ledger.ContainsKey('rotations')) {
          $rot.count = [int]$rot.count + 1
          $rot.lastAt = $now
          if ([int64]$rot.at -le 0) { $rot.at = $now }
          $ledger.rotations[$blockSig.MessageId] = $rot
          Save-FreeUsageLedger $ledger
        }
      }
      return
      }
    }
  }

  $chosen = $null
  # The reported window opened: resume the session that hit the wall. This
  # deliberately skips the clean-egress test - a refilled quota is the proof,
  # and the block may still look dirty to every heuristic here.
  if ($forceResume -and $blockSig) {
    $errSecF = [int64][Math]::Floor($blockSig.ErrorTsMs / 1000)
    $entry = if ($ledger.sessions.ContainsKey($blockSig.SessionId)) { $ledger.sessions[$blockSig.SessionId] } else {
      @{ attempts = 0; lastAttemptAt = [int64]0; errorCountSeen = 0; lastOutcome = ''; resolved = $false; holdUntil = [int64]0; holdLoggedAt = [int64]0 }
    }
    if ([int64]$entry.lastAttemptAt -gt 0 -and ($errSecF - [int64]$entry.lastAttemptAt) -gt $script:FreeUsageChainResetSec) {
      $entry.attempts = 0; $entry.resolved = $false; $entry.lastOutcome = ''
    }
    $settled = ($blockSig.UserAfter -eq 0) -and (-not $blockSig.LastAssistantBlock) -and
      (($blockSig.NewestSeq -eq $blockSig.Seq) -or ($blockSig.NewestType -eq 'idle'))
    if ($settled -and -not $entry.resolved -and ([int]$entry.attempts -lt $script:FreeUsageAttemptCap)) {
      $chosen = @{ Signal = $blockSig; Entry = $entry }
    } elseif ($settled -and [int]$entry.attempts -ge $script:FreeUsageAttemptCap) {
      $entry.lastOutcome = 'exhausted'
      $ledger.sessions[$blockSig.SessionId] = $entry
    }
  }
  if ($null -eq $chosen) {
  foreach ($s in $signals) {
    if (-not $s.SessionId -or -not $s.MessageId) { continue }
    if ($s.Archived) { continue }
    if ($s.ParentId) { continue }
    if (@(402, 429, 502, 504) -notcontains $s.ErrorStatus) { continue }
    # The client retries on its own; only a terminal row (no pending retry) is ours.
    if ($s.HasRetry) { continue }
    if ($s.LastAssistantRetry) { continue }
    if (-not $s.Directory -or -not (Test-Path -LiteralPath $s.Directory)) { continue }
    $errSec = [int64][Math]::Floor($s.ErrorTsMs / 1000)
    $age = $now - $errSec
    if ($age -gt $script:FreeUsageSignalMaxAgeSec -and $s.SessionId -ne $heldId) { continue }
    if ($age -lt $script:FreeUsageGraceSec) { continue }
    # Already recovered on a later assistant turn.
    if ($s.AssistantAfter -gt 0 -and -not $s.LastAssistantErrorType) { continue }
    # A newer block-burned error supersedes this one; the newest is the candidate.
    if ($s.LastAssistantBlock) { continue }
    # A different failure type after the error is not ours to retry.
    if ($s.AssistantAfter -gt 0 -and $s.LastAssistantErrorType) { continue }
    # Only act when the turn has finished (newest is idle, or this error itself).
    if ($s.NewestSeq -ne $s.Seq -and $s.NewestType -ne 'idle') { continue }
    $entry = if ($ledger.sessions.ContainsKey($s.SessionId)) { $ledger.sessions[$s.SessionId] } else {
      @{ attempts = 0; lastAttemptAt = [int64]0; errorCountSeen = 0; lastOutcome = ''; resolved = $false }
    }
    # A genuinely new failure much later starts a fresh chain.
    if ([int64]$entry.lastAttemptAt -gt 0 -and ($errSec - [int64]$entry.lastAttemptAt) -gt $script:FreeUsageChainResetSec) {
      $entry.attempts = 0; $entry.resolved = $false; $entry.lastOutcome = ''
    }
    if ($entry.resolved) { continue }
    if ([int]$entry.attempts -ge $script:FreeUsageAttemptCap) {
      if ($entry.lastOutcome -ne 'exhausted') {
        $entry.lastOutcome = 'exhausted'
        $ledger.sessions[$s.SessionId] = $entry
        Log-FreeUsage ('free-usage: {0} exhausted after {1} attempts - leaving it alone' -f $s.SessionId, $entry.attempts)
      }
      continue
    }
    if ([int]$entry.attempts -eq 0 -and $s.UserAfter -gt 0) { continue }
    if ([int64]$entry.lastAttemptAt -gt 0 -and ($now - [int64]$entry.lastAttemptAt) -lt $script:FreeUsageCooldownSec) { continue }
    $chosen = @{ Signal = $s; Entry = $entry }
    break
  }
  }
  Save-FreeUsageLedger $ledger
  if ($null -eq $chosen) { return }
  $sig = $chosen.Signal
  $entry = $chosen.Entry

  # Egress is clean (a rotated block is on the wire). Resume now. If a proactive
  # sweep owns the panel, preempt it the same way a fresh 429 does: post the yield
  # marker so it stops at its next checkpoint and resume on a later tick. Never
  # cut a user click or our own run - Get-FreeUsagePendingClass already returned
  # for user/own/otherbg, so a Pending here is proactive.
  if ($script:Pending -or ($script:MgrQueue -and $script:MgrQueue.Count -gt 0)) {
    if ($pendClass -eq 'proactive') {
      Set-FreeUsageYield
      if (($now - [int64]$script:FreeUsageResumePreemptLastAt) -ge $script:FreeUsageRotateGapSec) {
        $script:FreeUsageResumePreemptLastAt = $now
        Log-FreeUsage 'free-usage: resume preempting in-flight proactive work - asking it to yield'
      }
    }
    return
  }

  $entry.attempts = [int]$entry.attempts + 1
  $entry.lastAttemptAt = $now
  $entry.errorCountSeen = [int]$sig.ErrorCount
  $entry.lastOutcome = 'resuming'
  $entry.resolved = $false
  $entry.holdUntil = [int64]0
  $ledger.sessions[$sig.SessionId] = $entry
  Save-FreeUsageLedger $ledger
  $script:FreeUsageBusy = $true
  $script:FreeUsageBusySession = $sig.SessionId
  $script:FreeUsageResumeStartedAt = $now
  Log-FreeUsage ('free-usage: resuming {0} attempt {1}/{2}' -f $sig.SessionId, $entry.attempts, $script:FreeUsageAttemptCap)
  if (-not (Start-FreeUsageResume $sig.Directory $sig.SessionId $script:FreeUsageResumePrompt)) {
    $script:FreeUsageBusy = $false
    $script:FreeUsageBusySession = ''
    $script:FreeUsageResumeStartedAt = [int64]0
  }
}


function Protect-Text([string]$Text) {
  if ($null -eq $Text) { return '' }
  $t = $Text
  $t = [regex]::Replace($t, '(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----', '<redacted-private-key>')
  $t = [regex]::Replace($t, '(?im)(PrivateKey\s*=\s*)[^\r\n]+', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)(Bearer\s+)[A-Za-z0-9._\-]{4,}', '$1<redacted>')
  $t = [regex]::Replace($t, '(?i)("(?:server_keys|zen_keys|go_keys|apiKey|api_key|password|password_hash|token|secret|private_key)"\s*:\s*)("(?:[^"\\]|\\.)*"|\[[^\]]*\]|[^,\r\n}]+)', '$1"<redacted>"')
  $t = [regex]::Replace($t, '(?i)((?:^|\s)(?:server_keys|apiKey|password|token|secret)\s*[=:]\s*)[^\s,;]+', '$1<redacted>')
  foreach ($lit in @('local-test-key', 'change-this-local-key')) { if ($lit.Length -ge 8) { $t = $t.Replace($lit, '<redacted>') } }
  return $t
}

function Copy-Diagnostics {
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('OpenCode Unlimited diagnostics - ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
  [void]$sb.AppendLine("root: $($script:Root)")
  [void]$sb.AppendLine('--- healthz ---')
  $h = Get-Health
  if ($h) {
    try { [void]$sb.AppendLine(($h | ConvertTo-Json -Depth 6 -Compress)) }
    catch { [void]$sb.AppendLine('(unparseable healthz)') }
  } else {
    [void]$sb.AppendLine('(unreachable)')
  }
  [void]$sb.AppendLine('--- config summary ---')
  try {
    $cj = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
    [void]$sb.AppendLine(("listen={0} warp.enabled={1} pool_size={2} stack={3} source_ipv6={4} server_keys={5} anonymous={6}" -f `
      $cj.listen, $cj.warp.enabled, $cj.warp.pool_size, $cj.warp.stack, $cj.warp.source_ipv6, @($cj.server_keys).Count, $cj.anonymous))
  } catch { [void]$sb.AppendLine('(config unreadable)') }
  [void]$sb.AppendLine('--- log tail ---')
  foreach ($lf in @((Join-Path $script:Root 'oc2api.log'), (Join-Path $script:Root 'oc2api.log.err'))) {
    if (Test-Path $lf) {
      [void]$sb.AppendLine("[$lf]")
      Get-Content $lf -Tail 20 -ErrorAction SilentlyContinue | ForEach-Object { [void]$sb.AppendLine((Protect-Text $_)) }
    }
  }
  try {
    [Windows.Forms.Clipboard]::SetText($sb.ToString())
    Log 'diagnostics copied to clipboard'
  } catch {
    Log ('clipboard copy failed: ' + $_.Exception.Message)
  }
}

# Lane status: what is actually on/off across the three egress lanes. warp-cli
# (process spawn) and the wgcf clean inventory (directory scan) are too heavy
# for every 3 s tick, so they refresh at most every 12 s and are cached; the
# service check rides the same slow cadence.
$script:LaneStatus = @{ At = [DateTime]::MinValue; WarpCli = '?'; WarpSvc = '?'; Clean = $null; WarpMode = '?' }
function Get-LaneStatus {
  $now = [DateTime]::Now
  if (($now - $script:LaneStatus.At).TotalMilliseconds -ge 12000) {
    $script:LaneStatus.At = $now
    $warpExe = "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe"
    if (Test-Path $warpExe) {
      $ws = try { (& $warpExe --accept-tos status 2>&1 | Out-String) } catch { '' }
      if ($ws -match 'Status update:\s*Connected') { $script:LaneStatus.WarpCli = 'Connected' }
      elseif ($ws -match 'Status update:\s*Connecting') { $script:LaneStatus.WarpCli = 'Connecting' }
      elseif ($ws -match 'Status update:') { $script:LaneStatus.WarpCli = 'Disconnected' }
      else { $script:LaneStatus.WarpCli = 'unreachable' }
      # Tunnel mode (Warp/Proxy/...) decides what the egress line should say:
      # Proxy means the client tunnels into a local SOCKS5 listener, not the
      # default route, so "system WARP client (Connected)" would be a lie.
      $wsm = try { (& $warpExe --accept-tos settings 2>&1 | Out-String) } catch { '' }
      if ($wsm -match '(?im)^\(.*?\)\s*Mode:\s*([^\r\n]+)') { $script:LaneStatus.WarpMode = $Matches[1].Trim() }
      else { $script:LaneStatus.WarpMode = '?' }
    } else { $script:LaneStatus.WarpCli = 'n/a' }
    $svc = Get-Service -Name 'CloudflareWARP' -ErrorAction SilentlyContinue
    $script:LaneStatus.WarpSvc = if ($svc) { $svc.Status.ToString() } else { 'Missing' }
    $script:LaneStatus.Clean = try { Get-WgcfCleanCount } catch { $null }
  }
  return $script:LaneStatus
}

function Refresh-StatusCore {
  # Per-minute request buckets feed the durable message meter. Check the gap
  # before the fetch too, so we do not hit the dashboard on every 3s tick.
  try {
    if ((([DateTimeOffset]::Now.ToUnixTimeSeconds()) - [int64]$script:MessageLedgerLastAt) -ge 30) {
      $mm = Get-WgcfMonitorMetrics
      if ($null -ne $mm) { [void](Update-MessageLedgerFromMonitor -Metrics $mm) }
      else {
        # A non-2xx returns null without touching the down-until stamp (only
        # the catch sets it). Arm it here too, or the blocking fetch below runs
        # on every 3s tick while the dashboard is unhealthy.
        $script:WgcfMonitorDownUntil = [DateTimeOffset]::Now.ToUnixTimeSeconds() + 30
      }
    }
  } catch {}
  # The palette is built once at load; rebuild the status colors if a stale
  # or partially-loaded instance left it null instead of throwing every tick.
  if (-not $script:C) {
    $script:C = @{
      Red    = [Drawing.Color]::FromArgb(242,109,109)
      Yellow = [Drawing.Color]::FromArgb(242,193,78)
      Green  = [Drawing.Color]::FromArgb(62,207,142)
      Text   = [Drawing.Color]::FromArgb(232,235,242)
      Dim    = [Drawing.Color]::FromArgb(138,143,163)
    }
  }
  try {
    $vs = Get-OpenCodeVersionStatus
    if ($vs.installed) {
      if ($vs.updateAvailable) {
        $lblOcVer.Text = "opencode $($vs.installed) -> $($vs.latest)"
        $lblOcVer.ForeColor = $script:C.Yellow
      } else {
        $suffix = if ($vs.latest) { ' (latest)' } else { '' }
        $lblOcVer.Text = "opencode $($vs.installed)$suffix"
        $lblOcVer.ForeColor = $script:C.Dim
      }
    } else {
      $lblOcVer.Text = 'opencode: not found'
      $lblOcVer.ForeColor = $script:C.Dim
    }
  } catch {}
  $h = Get-Health
  if (-not $h) {
    if ($script:Pending -and ([string]$script:Pending.Label -match 'start|restart|retry')) {
      $dot.ForeColor = $script:C.Yellow
      $lblState.Text = 'Gateway: STARTING'
      $lblState.ForeColor = $script:C.Yellow
      $lblInfo.Text = 'waiting for WARP to register...'
      return
    }
    if (Test-GatewayWarming) {
      # Process is alive but /healthz is not ready: a normal cold-boot state.
      $dot.ForeColor = $script:C.Yellow
      $lblState.Text = 'Gateway: STARTING'
      $lblState.ForeColor = $script:C.Yellow
      $lblInfo.Text = 'gateway process is up - waiting for /healthz'
      return
    }
    if (-not (Test-InternetLink)) {
      # A boot before DHCP/DNS/WARP is up. The gateway is fine; it just has
      # nowhere to talk to. Say that instead of "STOPPED".
      $dot.ForeColor = $script:C.Yellow
      $lblState.Text = 'Gateway: WAITING'
      $lblState.ForeColor = $script:C.Yellow
      $lblInfo.Text = 'no internet connection - retrying automatically'
      return
    }
    $dot.ForeColor = $script:C.Red
    $lblState.Text = 'Gateway: STOPPED'
    $lblState.ForeColor = $script:C.Red
    $lblInfo.Text = 'Press "Start Gateway" to bring it up.'
    if (Test-GatewayPort) {
      # Port open, process too old to be "warming", and no snapshot: the probe
      # itself is failing. Say so instead of "pending" forever.
      $dot.ForeColor = $script:C.Yellow
      $lblState.Text = 'Gateway: RUNNING'
      $lblState.ForeColor = $script:C.Yellow
      $lblInfo.Text = 'health probe is failing - see oc-unlimited-gui.log'
    }
    return
  }
  if ($h.ok -eq $false -and -not $h.warp) {
    $dot.ForeColor = $script:C.Yellow
    $lblState.ForeColor = $script:C.Yellow
    if ($h.proxies -and [int]$h.proxies.total -gt 0) {
      # 503 with a proxy list: usque lane, not the warp pool
      $lblState.Text = 'Gateway: DEGRADED - usque lane unhealthy'
      $lblInfo.Text = ('usque proxies {0}/{1} healthy - exits re-register on their own, or press Restart' -f [int]$h.proxies.healthy, [int]$h.proxies.total)
    } else {
      $lblState.Text = 'Gateway: STARTING'
      $lblInfo.Text = "$($h.raw)"
    }
    return
  }
  if ($h.ok -eq $false -and $h.warp) {
    # reachable but not ready: WARP has no live exit (exits cooling after heavy use)
    $dot.ForeColor = $script:C.Yellow
    $lblState.Text = 'Gateway: DEGRADED - no live WARP exit'
    $lblState.ForeColor = $script:C.Yellow
    $lblInfo.Text = ("WARP {0}  exits={1} active={2} standby={3} cooling={4}`r`n" +
                     "exits are cooling after rate limiting; it recovers on its own, or press Restart") -f `
      $h.warp.status, $h.warp.size, $h.warp.active, $h.warp.standby, $h.warp.cooling
    return
  }
  if ($h.ok -eq $false) {
    $dot.ForeColor = $script:C.Yellow
    $lblState.Text = 'Gateway: DEGRADED'
    $lblState.ForeColor = $script:C.Yellow
    $lblInfo.Text = "$($h.raw)`r`nAPI: http://127.0.0.1:8090/v1"
    return
  }
  $tunnel = 'Missing'
  try { $tunnel = (Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction Stop).Status.ToString() } catch {}
  $lane = Get-LaneStatus
  # usque lane state comes from its own pool file, not healthz: the supervisor
  # can enable/disable the lane between health probes.
  $us = $null
  try { $us = Get-Content -LiteralPath (Join-Path $script:Root 'usque-pool.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
  $usTotal = 0; $usHealthy = 0
  if ($us -and $us.exits) { $usTotal = @($us.exits).Count; $usHealthy = @($us.exits | Where-Object { $_.healthy }).Count }
  $usOn = [bool]($us -and [bool]$us.enabled)
  $sup = ''
  try { $sup = [string](Get-Content -LiteralPath (Join-Path $script:Root 'warp-failover-state.json') -Raw -ErrorAction Stop | ConvertFrom-Json).mode } catch {}
  if (-not $sup) { $sup = 'n/a' }
  $warpOk = $true
  if ($h.warp) {
    $warpOk = ($h.warp.status -eq 'ready')
    $warpLine = ("WARP {0}  exits={1} active={2} standby={3} cooling={4}" -f $h.warp.status, $h.warp.size, $h.warp.active, $h.warp.standby, $h.warp.cooling)
    if ($tunnel -eq 'Running') { $warpLine += '  [CONFLICT: wgcf tunnel is also up]' }
  } elseif ($h.proxies -and [int]$h.proxies.total -gt 1) {
    # gateway egresses through the usque proxy list (healthz has no warp block)
    $warpLine = ('egress via usque lane: {0}/{1} proxies healthy' -f [int]$h.proxies.healthy, [int]$h.proxies.total)
  } elseif ($tunnel -eq 'Running') {
    $warpLine = 'egress via wgcf tunnel (WireGuard)'
  } elseif ($lane.WarpMode -match 'Proxy') {
    # WARP client parked in proxy mode: it tunnels for the local SOCKS5
    # listener (default 127.0.0.1:40000) and owns no default route.
    $warpLine = 'egress: WARP SOCKS5 proxy (127.0.0.1:40000)'
  } else {
    # No engine pool, no usque list, no wgcf tunnel: the gateway egresses
    # "direct", which rides the system WARP client when it is Connected.
    $warpLine = switch ($lane.WarpCli) {
      'Connected'    { 'egress: system WARP client (Connected)' }
      'Connecting'   { 'egress: system WARP client (Connecting)' }
      'Disconnected' { 'egress: home IP direct (system WARP Disconnected)' }
      'n/a'          { 'egress: home IP direct (warp-cli not installed)' }
      default {
        if ($lane.WarpSvc -eq 'Stopped') { 'egress: home IP direct (CloudflareWARP service stopped)' }
        else { 'egress: home IP direct (system WARP unreachable)' }
      }
    }
  }
  $cleanTxt = 'n/a'
  if ($null -ne $lane.Clean) { $cleanTxt = ('{0}/{1}' -f [int]$lane.Clean, [int]$script:WgcfCleanTarget) }
  $wgTxt = if ($tunnel -eq 'Running') { 'on' } else { 'off' }
  $usTxt = if ($usOn) { ('on {0}/{1} healthy' -f $usHealthy, $usTotal) } else { 'off' }
  $laneLine = ('lanes  wgcf: {0} (clean {1})   usque: {2}   supervisor: {3}   models {4}' -f $wgTxt, $cleanTxt, $usTxt, $sup, [int]$h.models.exposed)
  $dot.ForeColor = if ($warpOk) { $script:C.Green } else { $script:C.Yellow }
  $lblState.Text = 'Gateway: RUNNING'
  $lblState.ForeColor = if ($warpOk) { $script:C.Green } else { $script:C.Yellow }
  $mt = $script:MessageLedgerToday
  $msgLine = if ($mt) {
    ('today {0} ok / {1} total / {2} errors' -f [int]$mt.success, [int]$mt.total, [int]$mt.errors)
  } else {
    'today -- (monitor warming up)'
  }
  try {
    $fc = Get-QuotaForecast -Identity (Get-QuotaIdentity)
    if ($fc -and $fc.learned) {
      $msgLine += ('  budget {0}/{1} ({2}%)' -f $fc.used, $fc.cap, $fc.pct)
    }
  } catch {}
  try {
    $compAge = Get-LastCompletionAge
    if ($null -ne $compAge) {
      $msgLine += ('  last {0}m ago{1}' -f [int]($compAge / 60), $(if ($compAge -gt 3600) { ' [STALE]' } else { '' }))
    }
  } catch {}
  # Three lines fit the card: the old four-line string put the model counters
  # outside the label height, so the last line was always clipped.
  $lblInfo.Text = ("{0}   api :8090/v1   {1}`r`n{2}`r`n{3}" -f $warpLine, $(if ($h.keys.anonymous) { 'anon' } else { 'keyed' }), $laneLine, $msgLine)
}

function Update-ElevationLabel {
  try {
    $lvl = Get-ProcessIntegrity
    $color = $script:C.Dim
    switch ($lvl) {
      'HIGH' { $color = $script:C.Green }
      'SYSTEM' { $color = $script:C.Green }
      'PROTECTED' { $color = $script:C.Green }
      'MEDIUM' { $color = $script:C.Yellow }
      'MEDIUM+' { $color = $script:C.Yellow }
      'LOW' { $color = $script:C.Red }
      'UNTRUSTED' { $color = $script:C.Red }
    }
    $text = 'Elevated: ' + $lvl
    # Admin token but oc2api.ps1 changed on disk: the running copy is stale.
    if ((Test-Elevated) -and -not (Test-MgrUnchanged)) {
      $text += ' !'
      $color = $script:C.Yellow
    }
    $lblElevation.Text = $text
    $lblElevation.ForeColor = $color
  } catch {
    $lblElevation.Text = 'Elevated: ?'
    $lblElevation.ForeColor = $script:C.Dim
  }
}

function Refresh-Status {
  try { Refresh-StatusCore } finally { Update-ElevationLabel }
}

# ---------------------------------------------------------------- sessions
# Read recent sessions from opencode.db read-only (mode=ro URI) so the running
# TUI's lock on the db never blocks us.
# Get-RecentSessions returns DB *history* (up to 20). Get-ActiveSessions
# returns only sessions that currently have an open opencode.exe window
# (matched by -s <id> on the process command line). The picker shows active
# sessions first (â˜…), then history. Closed tabs leave rows in the DB; use
# "Clear Sessions" to reset the picker.
function Get-RecentSessions {
  $db = $script:SessionDb
  if (-not (Test-Path $db)) { return @() }
  $py = @"
import sqlite3, json, sys
db = sys.argv[1]
try:
    conn = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
    cur = conn.cursor()
    cur.execute("PRAGMA table_info(session_v2)")
    cols = [r[1] for r in cur.fetchall()]
    select_cols = []
    for c in ['id', 'title', 'model', 'time_updated', 'updated_at', 'updatedAt', 'update_time']:
        if c in cols:
            select_cols.append(c)
    if not select_cols:
        select_cols = ['id']
    if 'id' not in select_cols:
        select_cols.insert(0, 'id')
    order_col = 'time_updated' if 'time_updated' in cols else ('updated_at' if 'updated_at' in cols else ('updatedAt' if 'updatedAt' in cols else 'rowid'))
    where = "WHERE time_archived IS NULL" if 'time_archived' in cols else ""
    query = f"SELECT {','.join(select_cols)} FROM session_v2 {where} ORDER BY {order_col} DESC LIMIT 20"
    cur.execute(query)
    rows = cur.fetchall()
    result = []
    for r in rows:
        d = {}
        for i, c in enumerate(select_cols):
            d[c] = r[i]
        result.append(d)
    print(json.dumps(result))
    conn.close()
except Exception as e:
    print(json.dumps({"error": str(e)}))
    sys.exit(1)
"@
  $pyExe = Get-PythonExe
  if (-not $pyExe) { Log 'python not found - cannot read opencode.db'; return @() }
  # GetTempFileName() creates a zero-byte file; appending '.py' orphaned it on
  # every refresh. Use a unique name that is never pre-created.
  $pyFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-sessions-' + [guid]::NewGuid().ToString('N') + '.py')
  Set-Content -LiteralPath $pyFile $py -Encoding UTF8
  try {
    $out = & $pyExe $pyFile $db 2>"$pyFile.err"
    if ($LASTEXITCODE -ne 0) {
      $err = Get-Content "$pyFile.err" -Raw -ErrorAction SilentlyContinue
      Log "session read failed: $err"
      return @()
    }
    $arr = $out | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $arr) {
      Log "session read returned empty or invalid JSON"
      return @()
    }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($arr)) {
      $sid = if ($r.PSObject.Properties.Name -contains 'id') { $r.id } else { '' }
      $title = if ($r.PSObject.Properties.Name -contains 'title') { $r.title } else { '' }
      $upd = if ($r.PSObject.Properties.Name -contains 'time_updated') { $r.time_updated }
             elseif ($r.PSObject.Properties.Name -contains 'updated_at') { $r.updated_at }
             elseif ($r.PSObject.Properties.Name -contains 'updatedAt') { $r.updatedAt }
             elseif ($r.PSObject.Properties.Name -contains 'update_time') { $r.update_time }
             else { 0 }
      if (-not $sid) { continue }
      if (-not $title) { $title = 'untitled' }
      $mid = ''; $prov = ''
      if ($r.PSObject.Properties.Name -contains 'model' -and $r.model) {
        try {
          $mj = $r.model | ConvertFrom-Json -ErrorAction Stop
          $mid = "$($mj.id)"; $prov = "$($mj.providerID)"
        } catch {}
      }
      [void]$list.Add([pscustomobject]@{ Id = "$sid"; Title = "$title"; Updated = [int64]$upd; ModelId = $mid; ProviderId = $prov })
    }
    return $list
  } finally {
    Remove-Item $pyFile -Force -ErrorAction SilentlyContinue
    Remove-Item "$pyFile.err" -Force -ErrorAction SilentlyContinue
  }
}

# returns sessions that currently have an open opencode.exe window, matched by
# -s <id> on the process command line. looks them up in opencode.db.
function Get-ActiveSessions {
  $db = $script:SessionDb
  if (-not (Test-Path $db)) { return @() }
  $activeIds = @()
  try {
    $procs = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue
    foreach ($p in $procs) {
      $cmd = $p.CommandLine
      if ($cmd -match '\-s\s*"?([^\s"]+)"?') {
        $activeIds += $matches[1]
      }
    }
  } catch {}
  if ($activeIds.Count -eq 0) { return @() }
  $activeIds = $activeIds | Select-Object -Unique
  $py = @"
import sqlite3, json, sys
db = sys.argv[1]
ids = sys.argv[2:]
try:
    conn = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
    cur = conn.cursor()
    cur.execute("PRAGMA table_info(session_v2)")
    cols = [r[1] for r in cur.fetchall()]
    select_cols = []
    for c in ['id', 'title', 'time_updated', 'updated_at', 'updatedAt', 'update_time']:
        if c in cols:
            select_cols.append(c)
    if not select_cols:
        select_cols = ['id']
    if 'id' not in select_cols:
        select_cols.insert(0, 'id')
    placeholders = ','.join('?' for _ in ids)
    query = f"SELECT {','.join(select_cols)} FROM session_v2 WHERE id IN ({placeholders})"
    cur.execute(query, ids)
    rows = cur.fetchall()
    result = []
    for r in rows:
        d = {}
        for i, c in enumerate(select_cols):
            d[c] = r[i]
        result.append(d)
    print(json.dumps(result))
    conn.close()
except Exception as e:
    print(json.dumps({"error": str(e)}))
    sys.exit(1)
"@
  $pyExe = Get-PythonExe
  if (-not $pyExe) { return @() }
  $pyFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-active-' + [guid]::NewGuid().ToString('N') + '.py')
  Set-Content -LiteralPath $pyFile $py -Encoding UTF8
  try {
    $out = & $pyExe $pyFile $db $activeIds 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    $arr = $out | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $arr) { return @() }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($arr)) {
      $sid = if ($r.PSObject.Properties.Name -contains 'id') { $r.id } else { '' }
      $title = if ($r.PSObject.Properties.Name -contains 'title') { $r.title } else { '' }
      $upd = if ($r.PSObject.Properties.Name -contains 'time_updated') { $r.time_updated }
             elseif ($r.PSObject.Properties.Name -contains 'updated_at') { $r.updated_at }
             elseif ($r.PSObject.Properties.Name -contains 'updatedAt') { $r.updatedAt }
             elseif ($r.PSObject.Properties.Name -contains 'update_time') { $r.update_time }
             else { 0 }
      if (-not $sid) { continue }
      if (-not $title) { $title = 'untitled' }
      $mid = ''; $prov = ''
      if ($r.PSObject.Properties.Name -contains 'model' -and $r.model) {
        try {
          $mj = $r.model | ConvertFrom-Json -ErrorAction Stop
          $mid = "$($mj.id)"; $prov = "$($mj.providerID)"
        } catch {}
      }
      [void]$list.Add([pscustomobject]@{ Id = "$sid"; Title = "$title"; Updated = [int64]$upd; ModelId = $mid; ProviderId = $prov })
    }
    return $list
  } finally {
    Remove-Item $pyFile -Force -ErrorAction SilentlyContinue
    Remove-Item "$pyFile.err" -Force -ErrorAction SilentlyContinue
  }
}

# create a new session row in opencode.db and return its id, so a bare launch
# still shows up as an active window in the picker.
function New-SessionId {
  param([string]$Directory = '', [string]$DbPath = '')
  $db = if ($DbPath) { $DbPath } else { $script:SessionDb }
  if (-not (Test-Path $db)) { return '' }
  $newId = 'ses_' + ([guid]::NewGuid().ToString('N').Substring(0,12))
  $ts = [int64]([DateTimeOffset]::Now.ToUnixTimeMilliseconds())
  $title = 'New session - ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
  $dir = if ($Directory) { $Directory } else { $script:LastFolder }
  if (-not $dir) { $dir = $script:Root }
  # session_v2 has NOT NULL project_id/slug/directory/version/time_created/
  # time_updated with no defaults. Copy project_id/version from the newest
  # existing row (satisfies the project FK) instead of inserting a broken row.
  $py = @"
import sqlite3, sys
db, sid, title, ts, directory = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
try:
    conn = sqlite3.connect(db, timeout=5)
    cur = conn.cursor()
    cur.execute("PRAGMA table_info(session_v2)")
    info = cur.fetchall()
    cols = [r[1] for r in info]
    required = [r[1] for r in info if r[3] and r[4] is None and not r[5]]
    cur.execute("SELECT * FROM session_v2 ORDER BY time_updated DESC LIMIT 1")
    tcols = [d[0] for d in cur.description]
    trow = cur.fetchone()
    tmpl = dict(zip(tcols, trow)) if trow else {}
    values = {'id': sid, 'title': title, 'time_created': ts, 'time_updated': ts}
    if 'slug' in cols:
        values['slug'] = 'session-' + sid.split('_', 1)[-1][:12]
    if 'directory' in cols:
        values['directory'] = directory
    for c in required:
        if c not in values:
            if c in tmpl and tmpl[c] is not None:
                values[c] = tmpl[c]
            else:
                print('ERROR: no template session to copy ' + c + ' from')
                sys.exit(1)
    use = [c for c in values if c in cols]
    q = 'INSERT INTO session_v2 (' + ','.join(use) + ') VALUES (' + ','.join('?' for _ in use) + ')'
    cur.execute(q, [values[c] for c in use])
    conn.commit()
    conn.close()
    print(sid)
except Exception as e:
    print('ERROR: ' + str(e))
    sys.exit(1)
"@
  $pyExe = Get-PythonExe
  if (-not $pyExe) { return '' }
  $pyFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-newsession-' + [guid]::NewGuid().ToString('N') + '.py')
  Set-Content -LiteralPath $pyFile $py -Encoding UTF8
  try {
    $out = & $pyExe $pyFile $db $newId $title $ts $dir 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    return $out.Trim()
  } finally {
    Remove-Item $pyFile -Force -ErrorAction SilentlyContinue
    Remove-Item "$pyFile.err" -Force -ErrorAction SilentlyContinue
  }
}

# Import exported {Id,Title,Updated} rows as real, append-only session rows.
# Existing ids are skipped; required columns are copied from the newest row the
# same way New-SessionId does, so the project FK stays valid.
function Import-Sessions([string]$Path) {
  if (-not (Test-Path $Path)) { return 0 }
  $recs = $null
  try { $recs = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { Log 'import failed: invalid JSON'; return 0 }
  $items = @()
  foreach ($s in @($recs)) {
    $sid = [string]$s.Id
    if (-not $sid -or $sid.Length -lt 4) { continue }
    $title = if ($s.Title) { [string]$s.Title } else { 'imported session' }
    $upd = [int64]0
    try { $upd = [int64]$s.Updated } catch { $upd = 0 }
    if ($upd -le 0) { $upd = [int64]([DateTimeOffset]::Now.ToUnixTimeMilliseconds()) }
    $items += [pscustomobject]@{ Id = $sid; Title = $title; Updated = $upd }
  }
  if ($items.Count -eq 0) { return 0 }
  $db = $script:SessionDb
  if (-not (Test-Path $db)) { return 0 }
  $pyExe = Get-PythonExe
  if (-not $pyExe) { return 0 }
  $json = ConvertTo-Json -InputObject @($items) -Depth 3 -Compress
  $py = @"
import sqlite3, json, sys
db, payload_path = sys.argv[1], sys.argv[2]
with open(payload_path, encoding='utf-8') as f:
    rows = json.load(f)
conn = sqlite3.connect(db, timeout=10)
try:
    cur = conn.cursor()
    cur.execute("PRAGMA table_info(session_v2)")
    info = cur.fetchall()
    cols = [r[1] for r in info]
    required = [r[1] for r in info if r[3] and r[4] is None and not r[5]]
    cur.execute("SELECT * FROM session_v2 ORDER BY time_updated DESC LIMIT 1")
    tcols = [d[0] for d in cur.description]
    trow = cur.fetchone()
    tmpl = dict(zip(tcols, trow)) if trow else {}
    added = 0
    for row in rows:
        sid = str(row.get('Id') or '')
        if not sid:
            continue
        cur.execute("SELECT 1 FROM session_v2 WHERE id = ?", (sid,))
        if cur.fetchone():
            continue
        ts = int(row.get('Updated') or 0)
        values = {'id': sid, 'title': str(row.get('Title') or 'imported session'), 'time_created': ts, 'time_updated': ts}
        if 'slug' in cols:
            values['slug'] = 'session-' + sid.split('_', 1)[-1][:12]
        if 'directory' in cols:
            values['directory'] = str(tmpl.get('directory') or '')
        for c in required:
            if c not in values:
                if c in tmpl and tmpl[c] is not None:
                    values[c] = tmpl[c]
                else:
                    print(json.dumps({'added': added, 'error': 'missing required column ' + c}))
                    sys.exit(1)
        use = [c for c in values if c in cols]
        q = 'INSERT INTO session_v2 (' + ','.join(use) + ') VALUES (' + ','.join('?' for _ in use) + ')'
        cur.execute(q, [values[c] for c in use])
        added += 1
    conn.commit()
    print(json.dumps({'added': added}))
finally:
    conn.close()
"@
  $pyFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-import-' + [guid]::NewGuid().ToString('N') + '.py')
  $jsonFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-import-' + [guid]::NewGuid().ToString('N') + '.json')
  $errFile = $pyFile + '.err'
  Set-Content -LiteralPath $pyFile $py -Encoding UTF8
  # PowerShell 5.1 mangles embedded double quotes when passing a JSON string
  # to a native exe, so hand the payload over as a file.
  [IO.File]::WriteAllText($jsonFile, $json, (New-Object System.Text.UTF8Encoding($false)))
  try {
    $out = & $pyExe $pyFile $db $jsonFile 2>$errFile
    if ($LASTEXITCODE -ne 0) {
      $e = ''
      try { $e = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) } catch {}
      Write-GuiLog ('import python failed: ' + $e)
      return 0
    }
    $res = $out | ConvertFrom-Json -ErrorAction SilentlyContinue
    if ($res -and $res.added) { return [int]$res.added }
    return 0
  } finally {
    Remove-Item -LiteralPath $pyFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $jsonFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
  }
}

# populate the session picker from opencode.db read-only history.
# sessions with an open opencode.exe window OR manually marked are â˜… active.
function Populate-SessionPicker {
  $script:PickerState = 'loading'
  $script:PickerDetail = ''
  if (-not (Get-PythonExe)) {
    $script:PickerState = 'error'
    $script:PickerDetail = 'python not found - picker disabled'
  }
  $sessions = Get-RecentSessions
  $active   = Get-ActiveSessions
  $activeIds = @()
  foreach ($a in $active) { $activeIds += $a.Id }
  $script:Sessions = $sessions
  $comboSession.Items.Clear()
  if ($sessions.Count -gt 0) {
    for ($i = 0; $i -lt $sessions.Count; $i++) {
      $sid = $sessions[$i].Id
      $isActive = ($activeIds -contains $sid) -or ($script:MarkedSessions -contains $sid)
      [void]$comboSession.Items.Add((Session-Label $sessions[$i] $isActive))
    }
    $script:ActiveSession = $sessions[0]
    $activeId = Short-Id $script:ActiveSession.Id
    $activeTitle = $script:ActiveSession.Title
    $sessionIdList = @($sessions | ForEach-Object { $_.Id })
    $nActive = (@($activeIds | Where-Object { $sessionIdList -contains $_ })).Count
    $nMarked = @($script:MarkedSessions | Where-Object { $sessionIdList -contains $_ }).Count
    Log "sessions: $($sessions.Count) found - active: $nActive running, marked: $nMarked, latest: $activeId... ($activeTitle)"
  } else {
    [void]$comboSession.Items.Add('no sessions found')
    $script:ActiveSession = $null
    Log 'no sessions found in opencode.db'
  }
  $comboSession.SelectedIndex = 0
  if ($script:PickerState -ne 'error') {
    $script:PickerState = 'ready'
    $script:PickerDetail = ("{0} session(s)" -f @($sessions).Count)
  }
}

# A session remembers the model it was created with. If that model is gone
# (the old bogus `opencode/d` probes are the known case) continuing it fails
# with "Model unavailable", so the picker marks it and Restart+Continue opens
# a fresh session instead of the dead one.
function Test-SessionModelOk($s) {
  if (-not $s -or -not $s.ModelId) { return $true }
  switch ($s.ProviderId) {
    'opencode-unlimited' { return ($script:KnownModels -contains $s.ModelId) }
    'opencode'           { return ($script:RealModelIds -contains $s.ModelId) }
    default              { return $true }
  }
}

function Short-Id($id) {
  $s = [string]$id
  if ($s.Length -gt 8) { return $s.Substring(0,8) }
  return $s
}

function Session-Label($s, $isActive = $false) {
  $age = ''
  if ($s.Updated -gt 0) {
    # Both sides in the same clock: a UTC timestamp minus local Get-Date is
    # off by the timezone offset (a just-touched session looked hours old).
    $ms = [DateTimeOffset]::Now.ToUnixTimeMilliseconds() - [int64]$s.Updated
    if ($ms -lt 0) { $ms = 0 }
    $age = ' (' + ([TimeSpan]::FromMilliseconds($ms)).ToString('dd\.hh\:mm') + ' ago)'
  }
  $star = if ($isActive) { 'â˜… ' } else { '  ' }
  $bad = ''
  if (-not (Test-SessionModelOk $s)) { $bad = "  [model '$($s.ModelId)' unavailable]" }
  "$star$($s.Title)$age  [$((Short-Id $s.Id))...]$bad"
}

# ensure gateway is up and WARP has a live exit; report only, never launches chat
function Ensure-Ready([string]$model) {
  $h = Get-HealthSync
  if (-not $h) { Log 'gateway stopped - start it first'; return $false }
  if ($h.ok -eq $false) { Log "gateway not ready: $($h.raw)"; return $false }
  if ($h.warp -and $h.warp.status -ne 'ready') { Log "gateway up but WARP not ready ($($h.warp.status))"; return $false }
  Log 'quota is ready'
  return $true
}

# restart gateway, wait ready, verify, then launch opencode -s <session>
# runs asynchronously via the PendingTimer so the GUI never freezes.
$script:RcState  = $null   # null | restarting | waiting | probing | done
$script:RcSid    = $null
$script:RcFolder = $null
$script:RcModel  = $null
$script:RcBadModel = ''
$script:RcSw     = [Diagnostics.Stopwatch]::StartNew()

function Restart-Continue([string]$sessionId, [string]$folder, [string]$model, $session = $null) {
  if ($script:Pending) {
    Log 'a command is still running; wait for it to finish before restart & continue'
    return
  }
  if (-not (Confirm-Action 'Restart')) { return }
  if ($script:RcState -and $script:RcState -ne 'done') {
    Log 'restart already in progress'; return
  }
  $script:RcState  = 'restarting'
  $script:RcSid    = $sessionId
  $script:RcFolder = $folder
  $script:RcModel  = $model
  $script:RcBadModel = if ($session -and -not (Test-SessionModelOk $session)) { "$($session.ModelId)" } else { '' }
  $script:RcSw.Reset(); $script:RcSw.Start()
  Log "> restarting gateway"
  Invoke-GatewayStart 'restart gateway' 'restart'
}

function Advance-RcState {
  if (-not $script:RcState) { return }
  switch ($script:RcState) {
    'restarting' {
      # wait for the restart mgr to finish, then poll health
      if ($script:Pending) { return }
      $h = Get-Health
      if ($h -and $h.ok -eq $true -and ((-not $h.warp) -or ($h.warp.status -eq 'ready'))) {
        $script:RcState = 'probing'
        Log 'gateway ready'
        break
      }
      if ($script:RcSw.Elapsed.TotalSeconds -gt 90) {
        Log 'gateway did not come back ready'; $script:RcState = $null; return
      }
      return
    }
    'probing' {
      Log 'gateway ready - WARP exits live'
      $script:RcState = 'done'
      break
    }
    'done' {
      # launch opencode -s <session>. --continue would mean "the last session"
      # and override -s; the selected id is authoritative here. The interactive
      # TUI cannot take --model, so a session pinned to a missing model is
      # replaced with a fresh one (the old session is never deleted).
      if (-not (Test-Path $script:Exe)) { Log "opencode.exe not found: $($script:Exe)"; $script:RcState = $null; return }
      $dir = $script:RcFolder
      if (-not (Test-Path $dir)) { $dir = $script:Root }
      if ($script:RcBadModel) {
        Log "session $((Short-Id $script:RcSid))... is pinned to unavailable model '$($script:RcBadModel)'"
        $newId = New-SessionId -Directory $dir
        if ($newId) {
          $script:RcSid = $newId
          Log "opened a fresh session $((Short-Id $newId))... instead (old session untouched)"
        } else {
          Log 'could not create a replacement session; continuing the old one (may fail)'
        }
        $script:RcBadModel = ''
      }
      $a = @('-s', $script:RcSid)
      Log "opening OpenCode session $($script:RcSid) in $dir"
      [void](Open-OpenCode $dir $a)
      $script:RcState = $null
    }
  }
}

# ---------------------------------------------------------------- events
# destructive buttons confirm first, so a stray click or spacebar cannot bounce
# the gateway out from under a running chat
function Confirm-Action([string]$what) {
  $r = [Windows.Forms.MessageBox]::Show(
        "$what the gateway?`n`nAny request in flight will fail.",
        'OpenCode Unlimited',
        [Windows.Forms.MessageBoxButtons]::YesNo,
        [Windows.Forms.MessageBoxIcon]::Warning)
  return ($r -eq [Windows.Forms.DialogResult]::Yes)
}

# keyboard shortcuts
$form.Add_KeyDown({
  if ($_.KeyCode -eq 'F5') { $bRefSess.PerformClick() }
  elseif ($_.KeyCode -eq 'Escape') { $form.Hide(); $notifyIcon.Visible = $true }
})

# ---------------------------------------------------------------- timers
$script:PendingTimer = New-Object Windows.Forms.Timer
$script:PendingTimer.Interval = 500
$script:PendingTimer.Add_Tick({
  Pin-GuiLocation
  try {
    Advance-RcState
    if ($script:Pending -and $script:Pending.ContainsKey('StartedAt') -and (([DateTimeOffset]::Now.ToUnixTimeSeconds() - [int64]$script:Pending.StartedAt) -gt 2700)) {
      Log "pending command timed out: $($script:Pending.Label)"
      Cancel-Pending
    } else {
      Complete-Pending
    }
    if ($script:LoadWatch -and $script:LoadWatch.Proc.HasExited) {
      if (Test-Path $script:LoadWatch.Out) {
        Get-Content $script:LoadWatch.Out -Raw -ErrorAction SilentlyContinue | ForEach-Object {
          $_ -split "`r?`n" | Where-Object { $_ -ne '' } | ForEach-Object { Log $_ }
        }
        Remove-Item $script:LoadWatch.Out -Force -ErrorAction SilentlyContinue
      }
      $script:LoadWatch = $null
      $script:PendingLoad = $false
      $script:PendingTimer.Stop()
      Enable-Buttons
      Refresh-Status
    }
  } catch {
    Write-GuiLog ("pending timer: " + $_.Exception.ToString() + "`n" + $_.ScriptStackTrace)
  }
})

$statusTimer = New-Object Windows.Forms.Timer
$statusTimer.Interval = 3000
$statusTimer.Add_Tick({
  try {
    Pin-GuiLocation
    Refresh-Status
    # Publish the lane state before the schedulers run so a rotation they launch
    # this tick can already see a fresh idle/busy signal.
    Write-LaneState
    Write-PanelState
    # The usque lane can be rebuilt by the supervisor without a click, so the
    # toggle follows the live marker instead of trusting its last click.
    Update-UsqueToggle
    Maybe-RebuildUsqueLane
    Maybe-MaintainUsqueLane
    # Same for the Our Free Model sidecar: OmniRoute or a crash can change it
    # between clicks, so the lamp mirrors /health.
    Update-OfmToggle
    # Advance-RcState used to run only from PendingTimer, which is stopped the
    # moment the restart command completes. Polling here lets "Restart &
    # Continue" reach the launch step after Pending has cleared.
    Advance-RcState
    Maybe-StartAfterResume
    Advance-EgressRecovery
    Maybe-Watchdog
    Maybe-AutoScale
    Maybe-WgcfAudit
    Maybe-WgcfRescan
    Maybe-WgcfSched
    Maybe-FreeUsageResume
    Complete-FreeUsageResume
    Ensure-RouteSupervisor
    Maybe-SyncModels
    Cleanup-FinishedTasks
    Maybe-BootRetry
  } catch {
    Write-GuiLog ("status timer: " + $_.Exception.ToString() + "`n" + $_.ScriptStackTrace)
  }
})

$showTimer = New-Object Windows.Forms.Timer
$showTimer.Interval = 500
$showTimer.Add_Tick({ Pin-GuiLocation; Check-ShowRequest })

$form.Add_Shown({
  try { Log 'OpenCode Unlimited ready.'; Log "root: $($script:Root)" } catch {}
  $notifyIcon.Visible = $true
  # Timers first: no earlier failure may leave the panel without them.
  $showTimer.Start()
  $statusTimer.Start()
  [void](Update-Health)
  try { Refresh-Status } catch { Write-GuiLog ("startup refresh: " + $_.Exception.ToString()) }
  try { Update-WgcfStatus } catch {}
  try {
    $restartRequest = Join-Path $script:Root 'warp-failover-restart.request'
    if ((Test-Path -LiteralPath $restartRequest) -and (Test-Elevated)) {
      $stalePid = 0
      $stalePidText = (Get-Content -LiteralPath $restartRequest -Raw -ErrorAction SilentlyContinue).Trim()
      if ([int]::TryParse($stalePidText, [ref]$stalePid) -and $stalePid -gt 0 -and $stalePid -ne $PID) {
        try {
          Stop-Process -Id $stalePid -Force -ErrorAction Stop
          Start-Sleep -Milliseconds 700
          Log ("restarted stale route supervisor PID " + $stalePid)
        } catch {
          Log ("stale route supervisor PID " + $stalePid + " was not running: " + $_.Exception.Message)
        }
      }
      Remove-Item -LiteralPath $restartRequest -Force -ErrorAction SilentlyContinue
    }
    $resumeNeeded = $false
    try { $resumeNeeded = Test-WgcfResumeNeeded } catch {}
    if ($resumeNeeded) {
      # Bring the recorded account back before anything commits to a route. The
      # supervisor and the gateway start after this finishes.
      $script:ResumeWgcfPending = $true
      Log 'restoring the last active wgcf account before the gateway starts'
      Run-Mgr @('wgcf-resume') 'startup: restore last wgcf account'
    } else {
      $routeSupervisor = Join-Path $script:Root 'warp-failover.ps1'
      if ((Test-Path -LiteralPath $routeSupervisor) -and (Test-Elevated)) {
        Ensure-RouteSupervisor
      }
    }
  } catch { Write-GuiLog ("route supervisor launch: " + $_.Exception.ToString()) }
  # one-shot runners from a previous crash are dead weight
  try { Cleanup-Tasks } catch {}
  # the logon task is the only autostart path that can run elevated; heal it
  # when missing, and drop the shortcut it replaces
  try {
    if (Test-Elevated -and -not (Test-BootTask)) {
      if (Repair-BootTask) {
        Log 'autostart task was missing - re-registered (RunLevel Highest)'
        Remove-Item (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\OpenCode Unlimited.lnk') -Force -ErrorAction SilentlyContinue
      } else {
        Log 'autostart task missing and repair failed (see oc-unlimited-gui.log)'
      }
    }
  } catch { Write-GuiLog ("autostart check: " + $_.Exception.ToString()) }
  # after a reboot this panel autostarts before the gateway exists. If the
  # first attempt misses (DHCPv6/WARP not up yet), retry in the background
  # for ten minutes instead of sitting STOPPED.
  try {
    # A pending wgcf restore owns the tunnel and starts the gateway when done.
    if ((-not $script:ResumeWgcfPending) -and (Start-GatewayIfDown)) {
      $script:BootRetryUntil = [DateTimeOffset]::Now.AddSeconds($script:GatewayStaleSec + 120).ToUnixTimeSeconds()
      $script:BootRetryLast = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    }
  } catch { Write-GuiLog ("startup gateway: " + $_.Exception.ToString()) }
  # The session picker shells out to python (1-2s). Defer it so the window
  # paints and gateway recovery is already armed; a hang there cannot block boot.
  $script:PickerTimer = New-Object Windows.Forms.Timer
  $script:PickerTimer.Interval = 300
  $script:PickerTimer.Add_Tick({
    Pin-GuiLocation
    $script:PickerTimer.Stop()
    try { $script:PickerTimer.Dispose() } catch {}
    try { Populate-SessionPicker } catch { Write-GuiLog ("session picker: " + $_.Exception.ToString()) }
  })
  $script:PickerTimer.Start()
  # park focus on the model list, never on a button, so a stray spacebar
  # cannot trigger a gateway action
  try { $form.ActiveControl = $combo } catch {}
})

if ($env:OC_UNLIMITED_SELFTEST -eq 'session') {
  $r = New-SessionId -DbPath $env:OC_UNLIMITED_SELFTEST_DB -Directory $env:OC_UNLIMITED_SELFTEST_DIR
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value $r -Encoding UTF8 }
  [Console]::Out.WriteLine('SELFTEST_SESSION=' + $r)
  exit 0
}
if ($env:OC_UNLIMITED_SELFTEST -eq 'boot') {
  $started = Start-GatewayIfDown
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value ("SELFTEST_BOOT_STARTED=" + $started) -Encoding UTF8 }
  [Console]::Out.WriteLine('SELFTEST_BOOT_STARTED=' + $started)
  exit 0
}
if ($env:OC_UNLIMITED_SELFTEST -eq 'state') {
  Save-FolderState
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value 'SELFTEST_STATE=ok' -Encoding UTF8 }
  [Console]::Out.WriteLine('SELFTEST_STATE=ok')
  exit 0
}
if ($env:OC_UNLIMITED_SELFTEST -eq 'models') {
  Reload-ModelList
  $o = 'SELFTEST_MODELS=' + ($script:KnownModels -join ',')
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value $o -Encoding UTF8 }
  [Console]::Out.WriteLine($o)
  exit 0
}
if ($env:OC_UNLIMITED_SELFTEST -eq 'import') {
  if ($env:OC_UNLIMITED_SELFTEST_DB) { $script:SessionDb = $env:OC_UNLIMITED_SELFTEST_DB }
  $n = 0
  try { $n = Import-Sessions $env:OC_UNLIMITED_SELFTEST_IN } catch { Write-GuiLog ('import selftest: ' + $_.Exception.ToString()) }
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value ("SELFTEST_IMPORT=" + $n) -Encoding UTF8 }
  [Console]::Out.WriteLine('SELFTEST_IMPORT=' + $n)
  exit 0
}
if ($env:OC_UNLIMITED_SELFTEST -eq 'deelevate') {
  $dir = Join-Path ([IO.Path]::GetTempPath()) ('oc-deelev-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $marker = Join-Path $dir 'groups.txt'
  $wrapper = Join-Path $dir 'probe.cmd'
  $body = "@echo off`r`nwhoami /groups > `"$marker`" 2>&1`r`nexit /b 0`r`n"
  [IO.File]::WriteAllText($wrapper, (ConvertTo-CmdSafe $body), (Get-AnsiEncoding))
  $taskName = $null
  $taskOk = $false
  try {
    $taskName = New-LimitedTask $wrapper $dir
    for ($i = 0; $i -lt 60; $i++) {
      Start-Sleep -Milliseconds 250
      if ((Test-TaskDone $taskName) -and (Test-Path $marker)) { $taskOk = $true; break }
    }
  } catch { Write-GuiLog ('deelevate selftest: ' + $_.Exception.ToString()) }
  $groups = if (Test-Path $marker) { Get-Content $marker -Raw } else { '' }
  if ($taskName) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
  $medium = [bool]($groups -match 'S-1-16-8192|Medium Mandatory')
  $deny = [bool]($groups -match 'Group used for deny only')
  $out = Join-Path $dir 'out.txt'
  $err = Join-Path $dir 'err.txt'
  Set-Content -LiteralPath $out -Value '' -Encoding ASCII
  Set-Content -LiteralPath $err -Value '' -Encoding ASCII
  $streamOk = $false
  $runner = $null
  try {
    $runner = Start-DeElevatedCmd @('status') $out $err
    if ($runner) {
      for ($i = 0; $i -lt 120; $i++) {
        Start-Sleep -Milliseconds 250
        if (Test-TaskDone $runner.Task) {
          $streamOk = [bool]((Get-Content $out -Raw -ErrorAction SilentlyContinue) -match 'gateway:\s*(RUNNING|STOPPED)|\[oc2api\]')
          break
        }
      }
    }
  } catch { Write-GuiLog ('deelevate stream: ' + $_.Exception.ToString()) }
  if ($runner) {
    Unregister-ScheduledTask -TaskName $runner.Task -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runner.Wrapper -Force -ErrorAction SilentlyContinue
  }
  Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
  $res = if ($taskOk -and $medium -and $streamOk) { 'ok' } else { 'fail' }
  $o = 'SELFTEST_DEELEVATE=' + $res + ' medium=' + $medium + ' deny=' + $deny + ' task=' + $taskOk + ' stream=' + $streamOk
  if ($env:OC_UNLIMITED_SELFTEST_OUT) { Set-Content -LiteralPath $env:OC_UNLIMITED_SELFTEST_OUT -Value $o -Encoding UTF8 }
  [Console]::Out.WriteLine($o)
  if ($res -eq 'ok') { exit 0 } else { exit 1 }
}

# A relaunch after the panel was hidden to tray can inherit a hidden native
# window: Application.Run shows the form but Windows keeps it invisible. Check
# once after the message loop starts and restore it the same way a tray click
# does, so a reboot/autostart always leaves a visible panel.
$script:StartupShowTries = 0
$script:StartupShowGuard = New-Object Windows.Forms.Timer
$script:StartupShowGuard.Interval = 1000
$script:StartupShowGuard.Add_Tick({
  Pin-GuiLocation
  $script:StartupShowTries++
  try {
    $handle = $form.Handle
    $visible = if ($handle) { [Win32]::IsWindowVisible($handle) } else { $false }
    if ($handle -and -not $visible) {
      Show-App
      Write-GuiLog ("startup show guard: restored hidden window at try={0}" -f $script:StartupShowTries)
      $script:StartupShowGuard.Stop()
      $script:StartupShowGuard.Dispose()
      return
    }
  } catch {
    Write-GuiLog ('startup show guard error: ' + $_.Exception.Message)
  }
  if ($script:StartupShowTries -ge 15) {
    Write-GuiLog 'startup show guard: window still hidden after 15 tries - use the tray Restore item'
    $script:StartupShowGuard.Stop()
    $script:StartupShowGuard.Dispose()
  }
})
$script:StartupShowGuard.Start()

[Windows.Forms.Application]::Run($form)
$statusTimer.Stop()
$showTimer.Stop()
$script:PendingTimer.Stop()
$notifyIcon.Visible = $false
$notifyIcon.Dispose()