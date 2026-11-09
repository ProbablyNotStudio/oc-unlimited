# OpenCode Unlimited Lite - a small, frozen-engine fallback panel.
#
# Design: this app never calls the live oc2api.ps1. It drives oc2api-lite.ps1,
# a pinned copy of the tested engine at the same install root, so a breaking
# change in the main panel/engine cannot take the fallback down with it.
#
# The window is fixed-size by design: no resize, no maximize, no layout drift.

[CmdletBinding()]
param(
  [switch]$NoElevate
)

$ErrorActionPreference = 'Continue'

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class LiteWin32 {
  [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")]
  public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
}
'@ -ErrorAction SilentlyContinue
try {
  $hwnd = [LiteWin32]::GetConsoleWindow()
  if ($hwnd -ne [IntPtr]::Zero) { [void][LiteWin32]::ShowWindow($hwnd, 0) }
} catch {}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue } catch {}
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::SystemAware) } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Root          = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Engine        = Join-Path $script:Root 'oc2api-lite.ps1'
$script:MainEngine    = Join-Path $script:Root 'oc2api.ps1'
$script:LiteDir       = Join-Path $script:Root 'lite'
$script:PinsDir       = Join-Path $script:LiteDir 'pins'
$script:StateFile     = Join-Path $script:LiteDir 'gui-state.json'
$script:RootStateFile = Join-Path $script:Root 'gui-state.json'
$script:ConfigPath    = Join-Path $script:Root 'config.json'
$script:ModelsFile    = Join-Path $script:Root 'models.txt'
$script:WgcfDir       = Join-Path $script:Root 'wgcf-accounts'
$script:WgcfStateFile = Join-Path $script:WgcfDir 'state.json'
$script:LogPath       = Join-Path $script:Root 'oc2api.log'
$script:LiteLog       = Join-Path $script:Root 'oc-unlimited-lite.log'
$script:ApiUrl        = 'http://127.0.0.1:8080'
$script:Exe           = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe'
$script:Selftest      = [bool]$env:OC_UNLIMITED_SELFTEST

if (-not (Test-Path -LiteralPath $script:Engine)) {
  [System.Windows.Forms.MessageBox]::Show(
    "oc2api-lite.ps1 not found next to this app.`nExpected: $($script:Engine)",
    'OpenCode Unlimited Lite') | Out-Null
  exit 1
}

function Test-Elevated {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

# Fallback apps often get launched from a shortcut. Ask once for admin because
# wgcf tunnel activation needs it; if elevation is refused, keep running so the
# non-admin functions (gateway, model test, opencode) still work.
if (-not (Test-Elevated) -and -not $NoElevate -and -not $script:Selftest) {
  try {
    $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '"'
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs | Out-Null
    return
  } catch {}
}

# One Lite per session. The engine's tunnel mutex is separate and shared with
# the full panel, so the two can never rotate a tunnel at the same time.
$script:InstanceMutex = $null
try {
  $name = 'Local\OpenCodeUnlimited_Lite'
  if ($script:Selftest) { $name += '_test' }
  $created = $false
  $script:InstanceMutex = [System.Threading.Mutex]::new($false, $name, [ref]$created)
  $owned = $false
  try { $owned = $script:InstanceMutex.WaitOne(0) }
  catch [System.Threading.AbandonedMutexException] { $owned = $true }
  if (-not $owned) { return }
} catch {}
if ($script:Selftest -and $env:OC_UNLIMITED_LITE_MUTEX) {
  try {
    $n2 = 'Local\' + $env:OC_UNLIMITED_LITE_MUTEX
    $c2 = $false
    $script:InstanceMutex = [System.Threading.Mutex]::new($false, $n2, [ref]$c2)
    [void]$script:InstanceMutex.WaitOne(0)
  } catch {}
}

function Write-LiteLog([string]$m) {
  try {
    if ((Test-Path $script:LiteLog) -and (Get-Item -LiteralPath $script:LiteLog).Length -gt 1048576) {
      Move-Item -LiteralPath $script:LiteLog -Destination "$($script:LiteLog).1" -Force
    }
    Add-Content -LiteralPath $script:LiteLog -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8
  } catch {}
}

[Windows.Forms.Application]::add_ThreadException({
  param($sender, $evt)
  Write-LiteLog ('ThreadException: ' + $evt.Exception.ToString())
  $evt.Handled = $true
})
[AppDomain]::CurrentDomain.add_UnhandledException({
  param($sender, $evt)
  Write-LiteLog ('UnhandledException: ' + $evt.ExceptionObject.ToString())
})

# ---------------------------------------------------------------- engine pins
function Get-ShortHash([string]$Path) {
  try { return (Get-FileHash -LiteralPath $Path -Algorithm SHA1 -ErrorAction Stop).Hash.Substring(0, 12) }
  catch { return '????????????' }
}
function Get-FullHash([string]$Path) {
  try { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash }
  catch { return '' }
}

# ---------------------------------------------------------------- isolation
# Lite keeps its own state and a golden snapshot of the small files it depends
# on under lite\. A broken write in the main app can then be healed before Lite
# asks the engine to do anything. The gateway, tunnel and OpenCode session DB
# stay shared on purpose: there is still exactly one gateway and one session
# store, so the TUI continues to see its sessions.
function Test-JsonFile([string]$Path) {
  try {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if (-not $raw -or -not $raw.Trim()) { return $false }
    $null = $raw | ConvertFrom-Json -ErrorAction Stop
    return $true
  } catch { return $false }
}
function Test-ModelsFile([string]$Path) {
  try {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $rows = @(Get-Content -LiteralPath $Path -ErrorAction Stop |
      Where-Object { $_ -and $_ -notmatch '^\s*#' })
    return ($rows.Count -gt 0)
  } catch { return $false }
}
function Test-PsFile([string]$Path) {
  try {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if ((Get-Item -LiteralPath $Path).Length -eq 0) { return $false }
    $tok = $null; $err = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tok, [ref]$err)
    return (-not ($err -and $err.Count))
  } catch { return $false }
}
function Copy-WithBackup([string]$Src, [string]$Dst, [string]$Label) {
  try {
    if (-not (Test-Path -LiteralPath $Src)) { return $false }
    $dir = Split-Path -Parent $Dst
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ((Test-Path -LiteralPath $Dst) -and ((Get-Item -LiteralPath $Dst).Length -gt 0)) {
      $bak = $Dst + '.broken-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
      Copy-Item -LiteralPath $Dst -Destination $bak -Force -ErrorAction SilentlyContinue
    }
    Copy-Item -LiteralPath $Src -Destination $Dst -Force
    Write-LiteLog ("healed $Label from lite pin")
    return $true
  } catch {
    Write-LiteLog ("heal $Label failed: " + $_.Exception.Message)
    return $false
  }
}

# Seed a pin the first time a live file is healthy; never overwrite an existing
# good pin, so a later corruption of the live file cannot also poison the pin.
function Ensure-FilePin([string]$Live, [string]$Pin, [string]$Label, [scriptblock]$Valid) {
  $pinOk = (& $Valid $Pin)
  if (-not $pinOk) {
    if (& $Valid $Live) {
      try {
        Copy-Item -LiteralPath $Live -Destination $Pin -Force
        Write-LiteLog ("pinned $Label")
      } catch { Write-LiteLog ("pin $Label failed: " + $_.Exception.Message) }
    } else {
      Write-LiteLog ("$Label missing and no valid pin")
    }
    return
  }
  if (-not (& $Valid $Live)) {
    [void](Copy-WithBackup $Pin $Live $Label)
  }
}

function Ensure-Isolation {
  try { New-Item -ItemType Directory -Force -Path $script:PinsDir | Out-Null } catch { return }
  Ensure-FilePin $script:ConfigPath (Join-Path $script:PinsDir 'config.json') 'config.json' { param($p) Test-JsonFile $p }
  Ensure-FilePin $script:ModelsFile (Join-Path $script:PinsDir 'models.txt') 'models.txt' { param($p) Test-ModelsFile $p }

  # Frozen engine snapshot: if the live copy is gone or will not parse, put the
  # pinned engine back. A parseable but different copy is left alone (deliberate
  # refresh) and only reported.
  $pinEngine = Join-Path $script:PinsDir 'oc2api-lite.ps1'
  $pinHashFile = Join-Path $script:PinsDir 'oc2api-lite.sha256'
  if (-not (Test-PsFile $pinEngine)) {
    if (Test-PsFile $script:Engine) {
      try {
        Copy-Item -LiteralPath $script:Engine -Destination $pinEngine -Force
        Set-Content -LiteralPath $pinHashFile -Value (Get-FullHash $script:Engine) -Encoding ASCII
        Write-LiteLog 'pinned frozen engine'
      } catch { Write-LiteLog ('pin engine failed: ' + $_.Exception.Message) }
    }
  } elseif (-not (Test-PsFile $script:Engine)) {
    [void](Copy-WithBackup $pinEngine $script:Engine 'oc2api-lite.ps1')
  } else {
    $want = ''
    try { $want = ([string](Get-Content -LiteralPath $pinHashFile -Raw -ErrorAction SilentlyContinue)).Trim() } catch {}
    $have = Get-FullHash $script:Engine
    if ($want -and $have -and ($want -ne $have)) {
      Write-LiteLog 'engine differs from lite pin (left in place; refresh the pin deliberately)'
    }
  }
}

Ensure-Isolation

$script:LiteSha = Get-ShortHash $script:Engine
$script:MainSha = Get-ShortHash $script:MainEngine
$script:EngineDiffers = ($script:LiteSha -ne $script:MainSha)

# ---------------------------------------------------------------- palette
$C = @{
  Bg      = [Drawing.Color]::FromArgb(13,14,18)
  Card    = [Drawing.Color]::FromArgb(23,25,32)
  Card2   = [Drawing.Color]::FromArgb(31,34,44)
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
$fontHdr  = New-Object Drawing.Font('Segoe UI', 8, [Drawing.FontStyle]::Bold)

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
  $p.Region = New-Object System.Drawing.Region((New-RoundedPath 0 0 ($W - 1) ($H - 1) 14))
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
  if ($Accent) {
    $bar = New-Object Windows.Forms.Panel
    $bar.Location = New-Object Drawing.Point(5, 17)
    $bar.Size = New-Object Drawing.Size(3, 14)
    $bar.BackColor = $Accent
    $p.Controls.Add($bar)
  }
  $lbl = New-Object Windows.Forms.Label
  $lbl.Text = $Title
  $lbl.Font = $fontHdr
  $lbl.ForeColor = $C.Dim
  $lbl.Location = New-Object Drawing.Point(16, 9)
  $lbl.Size = New-Object Drawing.Size(300, 16)
  $lbl.BackColor = [Drawing.Color]::Transparent
  $p.Controls.Add($lbl)
  return $p
}

function New-Btn {
  param([string]$Text, [int]$X, [int]$Y, [int]$W = 150, [int]$H = 32, $Color = $null)
  $b = New-Object Windows.Forms.Button
  $b.Text = $Text
  $b.Location = New-Object Drawing.Point($X, $Y)
  $b.Size = New-Object Drawing.Size($W, $H)
  $b.FlatStyle = 'Flat'
  $isFill = $Color -and (($Color -eq $C.Green) -or ($Color -eq $C.Blue))
  $isTone = $Color -and (-not $isFill)
  $base = $C.Card
  if ($isFill) {
    $b.Font = $fontBtnS
    $b.BackColor = $Color
    $b.ForeColor = [Drawing.Color]::FromArgb(13,14,18)
    $b.FlatAppearance.BorderColor = $Color
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(
      [Math]::Min(255,$Color.R+22), [Math]::Min(255,$Color.G+22), [Math]::Min(255,$Color.B+22))
    $b.FlatAppearance.MouseDownBackColor = $Color
  } elseif ($isTone) {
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
  return $b
}

function Set-ToggleStyle($Btn, [string]$Label, [bool]$On) {
  $dot = [char]0x25CF
  $Btn.Text = "$Label  $dot " + $(if ($On) { 'On' } else { 'Off' })
  $Btn.Font = $fontBtnS
  $Btn.BackColor = $C.Card2
  $Btn.ForeColor = if ($On) { $C.Green } else { $C.Dim }
  $Btn.FlatAppearance.BorderColor = if ($On) { $C.Green } else { $C.Border2 }
  $Btn.FlatAppearance.BorderSize = 1
}

function Set-CancelActive([bool]$Active) {
  $b = $script:CancelBtn
  if (-not $b) { return }
  if ($Active) {
    $b.Font = $fontBtnS
    $b.ForeColor = $C.Red
    $b.BackColor = [Drawing.Color]::FromArgb(75, 45, 45)
    $b.FlatAppearance.BorderColor = $C.Red
    $b.FlatAppearance.BorderSize = 2
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(95, 55, 55)
  } else {
    $b.Font = $fontBtn
    $b.ForeColor = $C.Text
    $b.BackColor = $C.Card2
    $b.FlatAppearance.BorderColor = $C.Border2
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(40,44,56)
  }
}

# ---------------------------------------------------------------- state
$script:Models = @()
if (Test-Path $script:ModelsFile) {
  $script:Models = @(Get-Content $script:ModelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
}
if ($script:Models.Count -eq 0) {
  $script:Models = @('deepseek-v4.1-flash-free','big-pickle','glm-5.3-flash-free','mimo-v2.6-flash-free')
}

$script:WatchdogOn = $false
$script:AutoScaleOn = $true
$script:WgcfSchedOn = $false
$script:StateSource = $script:StateFile
if (-not (Test-Path $script:StateFile) -and (Test-Path $script:RootStateFile)) {
  $script:StateSource = $script:RootStateFile
}
if (Test-Path $script:StateSource) {
  try {
    $st = Get-Content $script:StateSource -Raw | ConvertFrom-Json
    if ($st.PSObject.Properties.Name -contains 'watchdog')      { $script:WatchdogOn = [bool]$st.watchdog }
    if ($st.PSObject.Properties.Name -contains 'autoScale')     { $script:AutoScaleOn = [bool]$st.autoScale }
    if ($st.PSObject.Properties.Name -contains 'wgcfScheduler') { $script:WgcfSchedOn = [bool]$st.wgcfScheduler }
  } catch {}
}
$script:SchedLastEval = [DateTimeOffset]::Now.ToUnixTimeSeconds()
$script:SchedLastRotate = $script:SchedLastEval
$script:AutoScaleLast = [int64]0
$script:WatchdogWasUp = $false
$script:WatchdogMisses = 0

# ---------------------------------------------------------------- ui
$form = New-Object Windows.Forms.Form
$form.Text            = 'OpenCode Unlimited Lite'
$form.ClientSize      = New-Object Drawing.Size(744, 600)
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
try { $form.Icon = [Drawing.Icon]::ExtractAssociatedIcon($script:Exe) } catch {}

$script:ControlCounts = @{}

# status card
$cardStatus = New-Card 'STATUS' 12 12 720 88 $C.Blue
$form.Controls.Add($cardStatus)
$lblInfo = New-Object Windows.Forms.Label
$lblInfo.Text = 'Gateway: checking...'
$lblInfo.Font = $fontMono
$lblInfo.ForeColor = $C.Dim
$lblInfo.Location = New-Object Drawing.Point(26, 34)
$lblInfo.Size = New-Object Drawing.Size(460, 18)
$lblInfo.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblInfo)
$lblElev = New-Object Windows.Forms.Label
$lblElev.Text = 'Elevated: ?'
$lblElev.Font = $fontBtnS
$lblElev.ForeColor = $C.Dim
$lblElev.TextAlign = 'MiddleRight'
$lblElev.Location = New-Object Drawing.Point(500, 32)
$lblElev.Size = New-Object Drawing.Size(206, 18)
$lblElev.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblElev)
$lblEngine = New-Object Windows.Forms.Label
$lblEngine.Text = "Engine: LITE (frozen $($script:LiteSha))"
$lblEngine.Font = $fontMono
$lblEngine.ForeColor = if ($script:EngineDiffers) { $C.Yellow } else { $C.Dim }
$lblEngine.Location = New-Object Drawing.Point(26, 56)
$lblEngine.Size = New-Object Drawing.Size(460, 18)
$lblEngine.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblEngine)
$lblLoops = New-Object Windows.Forms.Label
$lblLoops.Text = 'Loops: checking'
$lblLoops.Font = $fontMono
$lblLoops.ForeColor = $C.Dim
$lblLoops.TextAlign = 'MiddleRight'
$lblLoops.Location = New-Object Drawing.Point(500, 54)
$lblLoops.Size = New-Object Drawing.Size(206, 18)
$lblLoops.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblLoops)

# gateway card
$cardGw = New-Card 'GATEWAY' 12 108 350 92 $C.Green
$form.Controls.Add($cardGw)
$bStart = New-Btn 'Start' 26 144 100 32 $C.Green
$bStart.Add_Click({ Run-Engine @('start') 'start gateway' })
$form.Controls.Add($bStart)
$bStop = New-Btn 'Stop' 134 144 100 32 $C.Red
$bStop.Add_Click({ Run-Engine @('stop') 'stop gateway' })
$form.Controls.Add($bStop)
$bRestart = New-Btn 'Restart' 242 144 104 32 $C.Yellow
$bRestart.Add_Click({ Run-Engine @('restart') 'restart gateway' })
$form.Controls.Add($bRestart)

# model card
$cardModel = New-Card 'MODEL' 374 108 358 92 $C.Blue
$form.Controls.Add($cardModel)
$comboModel = New-Object Windows.Forms.ComboBox
$comboModel.DropDownStyle = 'DropDownList'
$comboModel.FlatStyle = 'Flat'
$comboModel.Font = $fontMono
$comboModel.BackColor = $C.Field
$comboModel.ForeColor = $C.Text
$comboModel.Location = New-Object Drawing.Point(388, 148)
$comboModel.Size = New-Object Drawing.Size(210, 24)
foreach ($m in $script:Models) { [void]$comboModel.Items.Add($m) }
if ($comboModel.Items.Count -gt 0) { $comboModel.SelectedIndex = 0 }
$form.Controls.Add($comboModel)
$bTest = New-Btn 'Test Model' 606 144 112 32 $C.Blue
$bTest.Add_Click({
  $m = Get-SelectedModel
  if ($m) { Run-Engine @('test', $m) "test model $m" }
})
$form.Controls.Add($bTest)

# direct WARP card
$cardWarp = New-Card 'DIRECT WARP (wgcf accounts)' 12 208 720 128 $C.Blue
$form.Controls.Add($cardWarp)
$bFresh = New-Btn 'wgcf Fresh' 26 244 130 32 $C.Green
$bFresh.Add_Click({
  $m = Get-SelectedModel
  # wgcf-next forces a distinct /64 even when the current block is still clean,
  # so the button always produces a visible rotation (matches the main panel).
  if ($m) { Run-Engine @('wgcf-next', $m) "wgcf fresh block ($m)" } else { Run-Engine @('wgcf-next') 'wgcf fresh block' }
})
$form.Controls.Add($bFresh)
$bUse = New-Btn 'wgcf Use' 164 244 130 32 $C.Blue
$bUse.Add_Click({ Show-WgcfPicker })
$form.Controls.Add($bUse)
$bSched = New-Btn 'wgcf Sched' 26 288 150 32
$bSched.Add_Click({
  $script:WgcfSchedOn = -not $script:WgcfSchedOn
  Set-ToggleStyle $bSched 'wgcf Sched' ([bool]$script:WgcfSchedOn)
  Save-Toggles
  Log ('wgcf scheduler ' + $(if ($script:WgcfSchedOn) { 'enabled' } else { 'disabled' }))
})
$form.Controls.Add($bSched)
$bAuto = New-Btn 'Auto-Scale' 184 288 150 32
$bAuto.Add_Click({
  $script:AutoScaleOn = -not $script:AutoScaleOn
  Set-ToggleStyle $bAuto 'Auto-Scale' ([bool]$script:AutoScaleOn)
  Save-Toggles
  Log ('auto-scale ' + $(if ($script:AutoScaleOn) { 'enabled' } else { 'disabled' }))
})
$form.Controls.Add($bAuto)
$bWatch = New-Btn 'Watchdog' 342 288 150 32
$bWatch.Add_Click({
  $script:WatchdogOn = -not $script:WatchdogOn
  Set-ToggleStyle $bWatch 'Watchdog' ([bool]$script:WatchdogOn)
  Save-Toggles
  Log ('watchdog ' + $(if ($script:WatchdogOn) { 'enabled' } else { 'disabled' }))
})
$form.Controls.Add($bWatch)
$lblToggles = New-Object Windows.Forms.Label
$lblToggles.Text = 'Sched rotates the direct lane on age/429. Auto-Scale grows the pool. Watchdog restarts a gateway that stops answering.'
$lblToggles.Font = $fontUI
$lblToggles.ForeColor = $C.Dim
$lblToggles.Location = New-Object Drawing.Point(500, 288)
$lblToggles.Size = New-Object Drawing.Size(206, 46)
$lblToggles.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblToggles)

# opencode card
$cardOc = New-Card 'OPENCODE' 12 344 720 92 $C.Green
$form.Controls.Add($cardOc)
$bOpen = New-Btn 'Open OpenCode' 26 380 150 32 $C.Green
$bOpen.Add_Click({ Open-OpenCode $false })
$form.Controls.Add($bOpen)
$bOpenElev = New-Btn 'Open Elevated (Admin)' 184 380 180 32 $C.Yellow
$bOpenElev.Add_Click({ Open-OpenCode $true })
$form.Controls.Add($bOpenElev)
$lblOcHint = New-Object Windows.Forms.Label
$lblOcHint.Text = 'Normal opens a limited token. Elevated opens --standalone as admin.'
$lblOcHint.Font = $fontUI
$lblOcHint.ForeColor = $C.Dim
$lblOcHint.Location = New-Object Drawing.Point(380, 386)
$lblOcHint.Size = New-Object Drawing.Size(326, 22)
$lblOcHint.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblOcHint)

# output card
$cardOut = New-Card 'OUTPUT' 12 444 720 108 $C.Blue
$form.Controls.Add($cardOut)
$box = New-Object Windows.Forms.TextBox
$box.Multiline = $true
$box.ReadOnly = $true
$box.ScrollBars = 'Vertical'
$box.WordWrap = $false
$box.Font = $fontMono
$box.BackColor = $C.Field
$box.ForeColor = $C.Text
$box.BorderStyle = 'FixedSingle'
$box.Location = New-Object Drawing.Point(26, 474)
$box.Size = New-Object Drawing.Size(692, 64)
$box.HideSelection = $false
$form.Controls.Add($box)

$bOpenLogs = New-Btn 'Open Logs' 12 560 120 32
$bOpenLogs.Add_Click({
  try {
    if (Test-Path $script:LogPath) { Start-Process notepad.exe -ArgumentList ('"' + $script:LogPath + '"') | Out-Null }
    else { Log 'no oc2api.log yet' }
  } catch { Log ('could not open logs: ' + $_.Exception.Message) }
})
$form.Controls.Add($bOpenLogs)
$bClear = New-Btn 'Clear' 140 560 120 32
$bClear.Add_Click({ $box.Clear() })
$form.Controls.Add($bClear)
$bCancel = New-Btn 'Cancel' 268 560 120 32
$script:CancelBtn = $bCancel
$bCancel.Add_Click({ Cancel-Pending })
$form.Controls.Add($bCancel)
$lblBusy = New-Object Windows.Forms.Label
$lblBusy.Text = ''
$lblBusy.Font = $fontUI
$lblBusy.ForeColor = $C.Dim
$lblBusy.Location = New-Object Drawing.Point(400, 566)
$lblBusy.Size = New-Object Drawing.Size(332, 20)
$lblBusy.BackColor = [Drawing.Color]::Transparent
$form.Controls.Add($lblBusy)

# Cards are backgrounds. SendToBack keeps them behind the form-absolute buttons
# (same z-order fix the main panel applies); otherwise a card covers the
# controls laid out over it and swallows their clicks.
foreach ($card in @($cardStatus, $cardGw, $cardModel, $cardWarp, $cardOc, $cardOut)) {
  if ($card) { $card.SendToBack() }
}

# initial toggle render
Set-ToggleStyle $bSched 'wgcf Sched' ([bool]$script:WgcfSchedOn)
Set-ToggleStyle $bAuto 'Auto-Scale' ([bool]$script:AutoScaleOn)
Set-ToggleStyle $bWatch 'Watchdog' ([bool]$script:WatchdogOn)
Set-CancelActive $false

# ---------------------------------------------------------------- helpers
function Log([string]$m) {
  try {
    $box.AppendText($m + "`r`n")
    if ($box.TextLength -gt 200000) {
      $cut = $box.TextLength - 120000
      $box.Text = $box.Text.Substring($cut)
    }
    $box.SelectionStart = $box.TextLength
    $box.ScrollToCaret()
  } catch {}
  Write-LiteLog $m
}

function Get-SelectedModel {
  try {
    if ($comboModel.SelectedItem) { return [string]$comboModel.SelectedItem }
  } catch {}
  return ''
}

function Save-Toggles {
  $obj = @{}
  if (Test-Path $script:StateFile) {
    try {
      $j = Get-Content $script:StateFile -Raw | ConvertFrom-Json
      foreach ($p in $j.PSObject.Properties) {
        if ($p.Name -in @('watchdog','autoScale','wgcfScheduler')) { continue }
        $obj[$p.Name] = $p.Value
      }
    } catch {}
  }
  $obj['watchdog']      = [bool]$script:WatchdogOn
  $obj['autoScale']     = [bool]$script:AutoScaleOn
  $obj['wgcfScheduler'] = [bool]$script:WgcfSchedOn
  try {
    $dir = Split-Path -Parent $script:StateFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$($script:StateFile).tmp"
    ($obj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:StateFile -Force
  } catch { Write-LiteLog ('save toggles failed: ' + $_.Exception.Message) }
}

function Test-FullPanelRunning {
  try {
    $procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue
    foreach ($p in @($procs)) {
      if ($p.CommandLine -and $p.CommandLine -match 'oc-unlimited-gui\.ps1') { return $true }
    }
  } catch {}
  return $false
}

function Read-WgcfState {
  try {
    if (Test-Path $script:WgcfStateFile) {
      return Get-Content $script:WgcfStateFile -Raw | ConvertFrom-Json
    }
  } catch {}
  return $null
}

function Read-WarpEnabled {
  try {
    if (Test-Path $script:ConfigPath) {
      $j = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
      return [bool]($j.warp -and $j.warp.enabled -eq $true)
    }
  } catch {}
  return $false
}

# ---------------------------------------------------------------- health
$script:HealthClient = $null
$script:HealthTask = $null
$script:HealthOk = $false
$script:HealthBody = $null
function Initialize-HealthClient {
  if ($script:HealthClient) { return }
  try {
    $script:HealthClient = New-Object System.Net.Http.HttpClient
    $script:HealthClient.Timeout = [TimeSpan]::FromSeconds(2)
  } catch { $script:HealthClient = $null }
}

function Update-Health {
  Initialize-HealthClient
  if (-not $script:HealthClient) { $script:HealthOk = $false; return }
  if ($script:HealthTask -and $script:HealthTask.IsCompleted) {
    $resp = $null
    try { $resp = $script:HealthTask.Result } catch { $resp = $null }
    if ($resp) {
      try {
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $script:HealthBody = $text | ConvertFrom-Json
        $script:HealthOk = [bool]$script:HealthBody.ready
      } catch {
        $script:HealthBody = $null
        $script:HealthOk = $false
      } finally { $resp.Dispose() }
    } else {
      $script:HealthBody = $null
      $script:HealthOk = $false
    }
    $script:HealthTask = $null
  }
  if (-not $script:HealthTask) {
    try { $script:HealthTask = $script:HealthClient.GetAsync($script:ApiUrl + '/healthz') }
    catch { $script:HealthTask = $null; $script:HealthOk = $false }
  }
}

# ---------------------------------------------------------------- status
$script:FullPanelRunning = $false
$script:FullPanelCheckedAt = [int64]0
function Refresh-Status {
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if (($now - $script:FullPanelCheckedAt) -ge 30) {
    $script:FullPanelCheckedAt = $now
    $script:FullPanelRunning = Test-FullPanelRunning
    Ensure-Isolation
  }
  $gw = if ($script:HealthOk) { 'READY' } else { 'DOWN' }
  $extra = ''
  if ($script:HealthOk) {
    if (Read-WarpEnabled) {
      $extra = ' · gateway WARP on'
    } else {
      $extra = ' · direct lane'
    }
    try {
      if ($script:HealthBody -and $script:HealthBody.warp) {
        $w = $script:HealthBody.warp
        $extra += (" · pool {0}/{1} c{2}" -f $w.active, $w.size, $w.cooling)
      }
    } catch {}
  }
  $lblInfo.Text = "Gateway: $gw$extra"
  $lblInfo.ForeColor = if ($script:HealthOk) { $C.Green } else { $C.Red }

  if (Test-Elevated) {
    $lblElev.Text = 'Elevated: HIGH'
    $lblElev.ForeColor = $C.Green
  } else {
    $lblElev.Text = 'Elevated: NO (wgcf needs admin)'
    $lblElev.ForeColor = $C.Yellow
  }

  if ($script:EngineDiffers) {
    $lblEngine.Text = "Engine: LITE frozen $($script:LiteSha) · main $($script:MainSha) differs"
    $lblEngine.ForeColor = $C.Yellow
  } else {
    $lblEngine.Text = "Engine: LITE frozen $($script:LiteSha)"
    $lblEngine.ForeColor = $C.Dim
  }

  if ($script:FullPanelRunning) {
    $lblLoops.Text = 'Loops: full panel owns'
    $lblLoops.ForeColor = $C.Yellow
  } else {
    $lblLoops.Text = 'Loops: LITE · isolated'
    $lblLoops.ForeColor = $C.Green
  }

  $st = Read-WgcfState
  if ($st -and $st.active) {
    $acct = [string]$st.active
    $method = [string]$st.method
    $lblOcHint.Text = "Direct account: $acct ($method). Normal opens a limited token; Elevated opens --standalone as admin."
  } else {
    $lblOcHint.Text = 'Direct account: none. Normal opens a limited token; Elevated opens --standalone as admin.'
  }
}

# ---------------------------------------------------------------- runner
$script:Pending = $null
$script:Queue = New-Object System.Collections.ArrayList
$script:QueueMax = 8
function Emit-PendingLines {
  if (-not $script:Pending) { return }
  foreach ($fld in @('Out','Err')) {
    $f = $script:Pending[$fld]
    if (-not $f -or -not (Test-Path -LiteralPath $f)) { continue }
    $lines = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)
    $key = 'Shown' + $fld
    $n = [int]$script:Pending[$key]
    if ($lines.Count -gt $n) {
      for ($i = $n; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -ne '') { Log $lines[$i] }
      }
      $script:Pending[$key] = $lines.Count
    }
  }
}

function Run-Engine {
  param([string[]]$CmdArgs, [string]$Label)
  if ($script:Pending) {
    $sig = (($CmdArgs | ForEach-Object { ([string]$_).ToLower() }) -join '|')
    $dup = $false
    foreach ($q in $script:Queue) { if ($q.Sig -eq $sig) { $dup = $true; break } }
    if (-not $dup -and $script:Queue.Count -lt $script:QueueMax) {
      [void]$script:Queue.Add([pscustomobject]@{ Args = @($CmdArgs); Label = $Label; Sig = $sig })
      Log ('queued: {0} (runs when the current command finishes)' -f $Label)
    }
    $lblBusy.Text = if ($script:Queue.Count -gt 0) { ('busy - {0} queued' -f $script:Queue.Count) } else { 'busy - wait for the current command or cancel it' }
    return
  }
  $out = [IO.Path]::GetTempFileName()
  $err = [IO.Path]::GetTempFileName()
  $psExe = 'powershell.exe'
  try {
    $cmd = Get-Command powershell -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $psExe = [string]$cmd.Source }
  } catch {}
  # cmd /c gives us two things Start-Process does not: stdout/stderr stream to
  # files while the engine runs, and a reliable process exit code. Start-Process
  # -PassThru returns $null for ExitCode on this host.
  $inner = '"' + $psExe + '" -NoProfile -ExecutionPolicy Bypass -File "' + $script:Engine + '"'
  foreach ($a in $CmdArgs) { $inner += ' "' + ([string]$a).Replace('"', '""') + '"' }
  $inner += ' 1> "' + $out + '" 2> "' + $err + '"'
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = '/d /c "' + $inner + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $script:Root
    $p = [System.Diagnostics.Process]::Start($psi)
  } catch {
    Log ('could not start the engine: ' + $_.Exception.Message)
    Remove-Item $out, $err -Force -ErrorAction SilentlyContinue
    return
  }
  $script:Pending = @{ Proc = $p; Out = $out; Err = $err; Label = $Label; ShownOut = 0; ShownErr = 0 }
  Set-CancelActive $true
  $lblBusy.Text = "working: $Label"
  Log "> $Label"
  $script:PendingTimer.Start()
}

function Start-NextQueuedEngine {
  if ($script:Pending) { return }
  if (-not $script:Queue -or $script:Queue.Count -eq 0) { return }
  $next = $script:Queue[0]
  $script:Queue.RemoveAt(0)
  Run-Engine $next.Args $next.Label
}

function Cancel-Pending {
  if (-not $script:Pending) { return }
  $p = $script:Pending.Proc
  $label = [string]$script:Pending.Label
  try { if (-not $p.HasExited) { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } } catch {}
  Emit-PendingLines
  foreach ($f in @($script:Pending.Out, $script:Pending.Err)) {
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
  }
  $script:Pending = $null
  $script:PendingTimer.Stop()
  Set-CancelActive $false
  $lblBusy.Text = ''
  Log 'cancelled current command'
  # taskkill /F gives rotation no chance to run its own teardown; restore the
  # route here so a cancelled rotation cannot strand a tunnel (same as the panel).
  if ($label -match 'rotation|fresh|wgcf|auto-scale|WARP') {
    Run-Engine @('wgcf-cleanup') 'rotation cleanup after cancel'
  }
  Start-NextQueuedEngine
}

$script:PendingTimer = New-Object Windows.Forms.Timer
$script:PendingTimer.Interval = 200
$script:PendingTimer.Add_Tick({
  if (-not $script:Pending) { $script:PendingTimer.Stop(); return }
  Emit-PendingLines
  $p = $script:Pending.Proc
  if ($p.HasExited) {
    Emit-PendingLines
    $code = $p.ExitCode
    foreach ($f in @($script:Pending.Out, $script:Pending.Err)) {
      Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
    $label = [string]$script:Pending.Label
    $script:Pending = $null
    $script:PendingTimer.Stop()
    Set-CancelActive $false
    $lblBusy.Text = ''
    Log "-- $label finished (exit $code)"
    Start-NextQueuedEngine
  }
})

# ---------------------------------------------------------------- wgcf picker
function Show-WgcfPicker {
  if ($script:Pending) { Log 'busy - wait for the current command'; return }
  $names = @()
  if (Test-Path $script:WgcfDir) {
    $names = @(Get-ChildItem -LiteralPath $script:WgcfDir -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^account_\d+$' } |
      Sort-Object { [int]($_.Name -replace '\D','') } |
      ForEach-Object { $_.Name })
  }
  if ($names.Count -eq 0) { Log 'no wgcf accounts registered'; return }

  $dlg = New-Object Windows.Forms.Form
  $dlg.Text = 'wgcf Use - pick an account'
  $dlg.ClientSize = New-Object Drawing.Size(380, 330)
  $dlg.FormBorderStyle = 'FixedSingle'
  $dlg.MaximizeBox = $false
  $dlg.MinimizeBox = $false
  $dlg.StartPosition = 'CenterParent'
  $dlg.BackColor = $C.Bg
  $dlg.ForeColor = $C.Text
  $dlg.Font = $fontUI

  $lb = New-Object Windows.Forms.ListBox
  $lb.Location = New-Object Drawing.Point(14, 14)
  $lb.Size = New-Object Drawing.Size(352, 246)
  $lb.Font = $fontMono
  $lb.BackColor = $C.Field
  $lb.ForeColor = $C.Text
  $lb.BorderStyle = 'FixedSingle'
  $lb.IntegralHeight = $false
  foreach ($n in $names) { [void]$lb.Items.Add($n) }
  if ($lb.Items.Count -gt 0) { $lb.SelectedIndex = 0 }
  $dlg.Controls.Add($lb)

  $bxUse = New-Btn 'Use' 14 274 110 32 $C.Green
  $bxUse.Add_Click({
    if ($lb.SelectedItem) { $script:PickedAccount = [string]$lb.SelectedItem; $dlg.Close() }
  }.GetNewClosure())
  $dlg.Controls.Add($bxUse)
  $bxCancel = New-Btn 'Cancel' 134 274 110 32
  $bxCancel.Add_Click({ $dlg.Close() }.GetNewClosure())
  $dlg.Controls.Add($bxCancel)

  $script:PickedAccount = ''
  $dlg.Add_Shown({ $lb.Focus() }.GetNewClosure())
  $lb.Add_DoubleClick({ if ($lb.SelectedItem) { $script:PickedAccount = [string]$lb.SelectedItem; $dlg.Close() } }.GetNewClosure())
  [void]$dlg.ShowDialog($form)
  $dlg.Dispose()
  if ($script:PickedAccount) { Run-Engine @('wgcf-use', $script:PickedAccount) "wgcf-use $($script:PickedAccount)" }
}

# ---------------------------------------------------------------- opencode
function Open-OpenCode([bool]$Elevated) {
  if (-not (Test-Path $script:Exe)) { Log "opencode.exe not found: $($script:Exe)"; return }
  $ocArgs = @()
  if ($Elevated) { $ocArgs = @('--standalone') }
  if ($Elevated) {
    if (Test-Elevated) {
      $ok = Start-OpenTerminal $script:Exe $ocArgs $script:Root $false
      if ($ok) { Log 'opened OpenCode as ADMIN (elevated)' }
    } else {
      $ok = Start-OpenTerminal $script:Exe $ocArgs $script:Root $true
      if ($ok) { Log 'opened OpenCode elevated via UAC' }
    }
    return
  }
  if (Test-Elevated) {
    $ok = Start-LimitedWindow $script:Exe $ocArgs $script:Root
    if ($ok) { Log 'opened OpenCode with a limited token' }
  } else {
    $ok = Start-OpenTerminal $script:Exe $ocArgs $script:Root $false
    if ($ok) { Log 'opened OpenCode' }
  }
}

$script:TasksToSweep = @()
function Start-OpenTerminal([string]$Exe, [string[]]$Arguments, [string]$Dir, [bool]$RunAs) {
  try {
    if (-not (Test-Path $Dir)) { $Dir = $script:Root }
    $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
    if (-not (Test-Path $wt)) { throw 'Windows Terminal (wt.exe) was not found' }
    $exeLiteral = "'" + ([string]$Exe -replace "'", "''") + "'"
    $argLiterals = @($Arguments | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
    $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
    $psCommand = [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
    $wtArgs = '-w new -d "' + $Dir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
    if ($RunAs) {
      Start-Process -FilePath $wt -ArgumentList $wtArgs -WorkingDirectory $Dir -Verb RunAs | Out-Null
    } else {
      Start-Process -FilePath $wt -ArgumentList $wtArgs -WorkingDirectory $Dir | Out-Null
    }
    return $true
  } catch {
    Log ('failed to launch OpenCode terminal: ' + $_.Exception.Message)
    return $false
  }
}

function Start-LimitedWindow([string]$Exe, [string[]]$Arguments, [string]$Dir) {
  try {
    if (-not (Test-Path $Dir)) { $Dir = $script:Root }
    $wt = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
    if (-not (Test-Path $wt)) { throw 'Windows Terminal (wt.exe) was not found' }
    $exeLiteral = "'" + ([string]$Exe -replace "'", "''") + "'"
    $argLiterals = @($Arguments | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" })
    $argsLiteral = [string][char]64 + [char]40 + ($argLiterals -join [string][char]44) + [char]41
    $psCommand = [string][char]36 + 'exe = ' + $exeLiteral + '; ' + [string][char]36 + 'argv = ' + $argsLiteral + '; & ' + [string][char]36 + 'exe @argv'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psCommand))
    $wrapper = Join-Path $env:TEMP ('oc-lite-open-' + [guid]::NewGuid().ToString('N') + '.cmd')
    $line = 'start "" "' + $wt + '" -w new -d "' + $Dir + '" powershell.exe -NoLogo -NoExit -EncodedCommand ' + $encoded
    $body = "@echo off`r`n" + ($line -replace '%','%%') + "`r`nexit /b 0`r`n"
    [IO.File]::WriteAllText($wrapper, $body, [Text.Encoding]::Default)
    # Task Scheduler running cmd.exe flashes a console/Windows Terminal window in
    # the user session. Launch it through a hidden wscript that waits, so the
    # task still tracks the child but nothing appears on screen.
    $launcher = [IO.Path]::ChangeExtension($wrapper, '.vbs')
    $vbsBody = 'CreateObject("WScript.Shell").Run "cmd.exe /d /c ""' + $wrapper + '""", 0, True' + "`r`n"
    [IO.File]::WriteAllText($launcher, $vbsBody, [Text.Encoding]::Default)

    $name = 'OpenCode Unlimited Lite Open ' + [guid]::NewGuid().ToString('N')
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $launcher + '"') -WorkingDirectory $Dir
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
      -ExecutionTimeLimit ([TimeSpan]::FromMinutes(10)) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $name -ErrorAction Stop
    $script:TasksToSweep += [pscustomobject]@{ Name = $name; Wrapper = $wrapper; Launcher = $launcher; At = (Get-Date) }
    return $true
  } catch {
    Write-LiteLog ('limited launch failed: ' + $_.Exception.ToString())
    Log ('limited launch failed: ' + $_.Exception.Message)
    return $false
  }
}

function Sweep-Tasks {
  if (-not $script:TasksToSweep -or $script:TasksToSweep.Count -eq 0) { return }
  $keep = @()
  foreach ($t in $script:TasksToSweep) {
    if (((Get-Date) - $t.At).TotalMinutes -ge 5) {
      try { Unregister-ScheduledTask -TaskName $t.Name -Confirm:$false -ErrorAction SilentlyContinue } catch {}
      Remove-Item -LiteralPath $t.Wrapper -Force -ErrorAction SilentlyContinue
      if ($t.Launcher) { Remove-Item -LiteralPath $t.Launcher -Force -ErrorAction SilentlyContinue }
    } else { $keep += $t }
  }
  $script:TasksToSweep = $keep
}

# ---------------------------------------------------------------- loops
function Maybe-Watchdog {
  if (-not $script:WatchdogOn) { return }
  if ($script:Pending) { return }
  if ($script:HealthOk) { $script:WatchdogWasUp = $true; $script:WatchdogMisses = 0; return }
  if (-not $script:WatchdogWasUp) { return }
  $script:WatchdogMisses++
  if ($script:WatchdogMisses -ge 2) {
    $script:WatchdogMisses = 0
    Log 'watchdog: gateway stopped answering - starting it'
    Run-Engine @('start') 'watchdog: start gateway'
  }
}

function Maybe-AutoScale {
  if (-not $script:AutoScaleOn) { return }
  if ($script:Pending) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($now - $script:AutoScaleLast -lt 600) { return }
  if (-not $script:HealthOk) { return }
  $script:AutoScaleLast = $now
  $m = Get-SelectedModel
  if ($m) { Run-Engine @('autoscale', $m) 'auto-scale wgcf pool' }
  else { Run-Engine @('autoscale') 'auto-scale wgcf pool' }
}

function Maybe-WgcfSched {
  if (-not $script:WgcfSchedOn) { return }
  if ($script:Pending) { return }
  if (Read-WarpEnabled) { return }
  if (-not $script:HealthOk) { return }
  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if (($now - $script:SchedLastEval) -lt 30) { return }
  $script:SchedLastEval = $now
  $st = Read-WgcfState
  if (-not $st -or -not $st.updated) { return }
  $epoch = [int64]$st.updated
  if ($epoch -le 0) { return }
  $age = $now - $epoch
  if ($age -lt 1500) { return }
  if (($now - $script:SchedLastRotate) -lt 120) { return }
  $script:SchedLastRotate = $now
  $m = Get-SelectedModel
  Log ('scheduler: wgcf-next ({0} min old)' -f [int]($age / 60))
  if ($m) { Run-Engine @('wgcf-next', $m) 'scheduler: wgcf-next' }
  else { Run-Engine @('wgcf-next') 'scheduler: wgcf-next' }
}

$script:StatusTimer = New-Object Windows.Forms.Timer
$script:StatusTimer.Interval = 2000
$script:StatusTimer.Add_Tick({
  Update-Health
  Refresh-Status
  Sweep-Tasks
})

$script:LoopTimer = New-Object Windows.Forms.Timer
$script:LoopTimer.Interval = 60000
$script:LoopTimer.Add_Tick({
  if ($script:Pending) { return }
  if ($script:FullPanelRunning) { return }
  Update-Health
  Maybe-Watchdog
  Maybe-AutoScale
  Maybe-WgcfSched
})

# ---------------------------------------------------------------- start
Log "OpenCode Unlimited Lite started (engine $($script:LiteSha))"
Log "Isolation: lite\ (pins + own state) · shared gateway + OpenCode sessions"
if ($script:EngineDiffers) {
  Log "WARNING: lite engine differs from oc2api.ps1 (main $($script:MainSha)); using the frozen copy"
}
Save-Toggles
Refresh-Status
$script:StatusTimer.Start()
$script:LoopTimer.Start()

$form.Add_Shown({
  Update-Health
  Refresh-Status
})

[void][System.Windows.Forms.Application]::Run($form)
