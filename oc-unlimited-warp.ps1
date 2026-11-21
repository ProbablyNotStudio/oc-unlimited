# OpenCode Unlimited - WARP Connection edition
# Connection-only panel. No gateway, no router, no gateway-hosted provider.
# All model operations use the direct `opencode/<model>` provider.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$root = $PSScriptRoot
$manager = Join-Path $root 'oc2api.ps1'
$modelsFile = Join-Path $root 'models.txt'
$wgcfStateFile = Join-Path $root 'wgcf-accounts\state.json'
$logFile = Join-Path $root 'oc-unlimited-warp.log'

$mutexName = 'Local\OpenCodeUnlimitedWARP'
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $mutex.WaitOne(0)) {
  [Windows.Forms.MessageBox]::Show('OpenCode Unlimited WARP is already running.', 'OpenCode Unlimited WARP')
  exit 0
}

function Log([string]$m) {
  try {
    $line = '[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -LiteralPath $logFile -Value $line -ErrorAction SilentlyContinue
  } catch {}
}

function Get-Models {
  $list = @('deepseek-v4.1-flash-free')
  if (Test-Path -LiteralPath $modelsFile) {
    $fromFile = @(Get-Content -LiteralPath $modelsFile -ErrorAction SilentlyContinue |
      Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
    if ($fromFile.Count -gt 0) { $list = $fromFile }
  }
  if ($list -notcontains 'deepseek-v4.1-flash-free') { $list = @('deepseek-v4.1-flash-free') + $list }
  return $list
}

function Get-DirectExe {
  $candidates = @(
    (Join-Path $env:USERPROFILE '.opencode\bin\opencode.exe'),
    (Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe')
  )
  foreach ($p in $candidates) { if (Test-Path -LiteralPath $p) { return $p } }
  return 'opencode'
}

function Get-AnsiEncoding {
  try { return [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage) }
  catch { return [Text.Encoding]::Default }
}

function New-HiddenLauncher([string]$Wrapper) {
  $vbs = [IO.Path]::ChangeExtension($Wrapper, '.vbs')
  # WScript.Shell.Run takes one string: cmd.exe /d /c "<wrapper>". VBScript
  # escapes the inner quotes by doubling them; no concatenation operators.
  $body = 'CreateObject("WScript.Shell").Run "cmd.exe /d /c ""' + $Wrapper.Replace('"','""') + '""", 0, True' + "`r`n"
  [IO.File]::WriteAllText($vbs, $body, (Get-AnsiEncoding))
  return $vbs
}

function New-Runner([string[]]$CmdArgs) {
  $id = [guid]::NewGuid().ToString('N')
  $wrapper = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.cmd')
  $out = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.out')
  $err = Join-Path $env:TEMP ('oc-warp-run-' + $id + '.err')
  $done = $wrapper + '.done'
  $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $manager + '"'))
  foreach ($a in $CmdArgs) { $argv += ('"' + ([string]$a).Replace('"', '""') + '"') }
  $line = 'powershell.exe ' + ($argv -join ' ') + ' 1> "' + $out + '" 2> "' + $err + '"'
  $body = "@echo off`r`n" +
    (($line -replace '%', '%%')) + "`r`n" +
    ('echo done> "' + $done + '"') + "`r`n" +
    "exit /b 0`r`n"
  [IO.File]::WriteAllText($wrapper, $body, (Get-AnsiEncoding))
  $launcher = New-HiddenLauncher $wrapper
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'wscript.exe'
  $psi.Arguments = '"' + $launcher + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  return [pscustomobject]@{ Proc = $proc; Wrapper = $wrapper; Launcher = $launcher; Out = $out; Err = $err; Done = $done }
}

function Remove-Runner($r) {
  if (-not $r) { return }
  try { if (-not $r.Proc.HasExited) { Stop-Process -Id $r.Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
  foreach ($p in @($r.Wrapper, $r.Launcher, $r.Out, $r.Err, $r.Done, ($r.Wrapper + '.start'))) {
    if ($p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
  }
}

$script:Runner = $null
$script:BusyLabel = ''

function Start-Engine([string[]]$CmdArgs, [string]$Label) {
  if ($script:Runner) {
    [Windows.Forms.MessageBox]::Show('A command is still running.', 'OpenCode Unlimited WARP')
    return
  }
  $script:BusyLabel = $Label
  $script:Runner = New-Runner $CmdArgs
  $txtOutput.Clear() | Out-Null
  $txtOutput.AppendText("running: $Label`r`n")
  Log "start: $Label"
}

function Runner-Done {
  if (-not $script:Runner) { return $false }
  if (Test-Path -LiteralPath $script:Runner.Done) { return $true }
  try { return [bool]$script:Runner.Proc.HasExited } catch { return $true }
}

function Finish-Runner {
  if (-not $script:Runner) { return }
  $r = $script:Runner
  $msg = 'finished'
  try {
    if (Test-Path -LiteralPath $r.Out) {
      $text = Get-Content -LiteralPath $r.Out -Raw -ErrorAction SilentlyContinue
      if ($text) { $txtOutput.AppendText($text); if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { $txtOutput.AppendText("`r`n") } }
      if ($text -match '(?i)error|failed|429|not available') { $msg = 'finished with an error' }
    }
    if (Test-Path -LiteralPath $r.Err) {
      $e = Get-Content -LiteralPath $r.Err -Raw -ErrorAction SilentlyContinue
      if ($e) { $txtOutput.AppendText($e) }
    }
  } catch {}
  $txtOutput.AppendText("--- $($script:BusyLabel): $msg ---`r`n")
  Log ("$($script:BusyLabel): $msg")
  Remove-Runner $r
  $script:Runner = $null
  $script:BusyLabel = ''
}

function Test-DirectModel([string]$Model) {
  if (-not $Model) { return }
  if ($script:Runner) { [Windows.Forms.MessageBox]::Show('A command is still running.', 'OpenCode Unlimited WARP'); return }
  $exe = Get-DirectExe
  $id = [guid]::NewGuid().ToString('N')
  $out = Join-Path $env:TEMP ('oc-warp-test-' + $id + '.out')
  $err = Join-Path $env:TEMP ('oc-warp-test-' + $id + '.err')
  $done = Join-Path $env:TEMP ('oc-warp-test-' + $id + '.done')
  $args = @('-NoProfile','-ExecutionPolicy','Bypass','-Command',
    ('& "{0}" run --standalone --archived -m "opencode/{1}" --format json "ping"; if ($LASTEXITCODE -eq 0) {{ "OK" }} else {{ "FAIL" }}' -f $exe, $Model))
  $line = 'powershell.exe ' + (($args | ForEach-Object { '"' + ([string]$_).Replace('"','""') + '"' }) -join ' ') +
    ' 1> "' + $out + '" 2> "' + $err + '"' + "`r`n" + ('echo done> "' + $done + '"') + "`r`n"
  $wrapper = Join-Path $env:TEMP ('oc-warp-test-' + $id + '.cmd')
  [IO.File]::WriteAllText($wrapper, $line, (Get-AnsiEncoding))
  $launcher = New-HiddenLauncher $wrapper
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'wscript.exe'; $psi.Arguments = '"' + $launcher + '"'
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  $script:Runner = [pscustomobject]@{ Proc = $proc; Wrapper = $wrapper; Launcher = $launcher; Out = $out; Err = $err; Done = $done }
  $script:BusyLabel = "test opencode/$Model"
  $txtOutput.Clear() | Out-Null
  $txtOutput.AppendText("testing direct provider opencode/$Model ...`r`n")
  Log "test: opencode/$Model"
}

function Get-SelectedModel {
  if ($cmbModel.SelectedItem) { return [string]$cmbModel.SelectedItem }
  return 'deepseek-v4.1-flash-free'
}

function Update-Status {
  $warp = 'unknown'
  try {
    $cli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
    if (Test-Path -LiteralPath $cli) {
      $s = (& $cli --accept-tos status 2>&1 | Out-String)
      if ($s -match 'Status update:\s*Connected') { $warp = 'Connected' } else { $warp = 'Disconnected' }
    } else { $warp = 'not installed' }
  } catch {}
  $wgcf = 'Stopped'
  $active = ''
  try {
    $svc = Get-Service -Name 'WireGuardTunnel$wgcf-active' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') { $wgcf = 'Running' }
    if (Test-Path -LiteralPath $wgcfStateFile) {
      $st = Get-Content -LiteralPath $wgcfStateFile -Raw | ConvertFrom-Json
      $active = [string]$st.active
    }
  } catch {}
  $lblStatus.Text = "WARP: $warp    wgcf tunnel: $wgcf    active: $active"
}

# ---- window -----------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'OpenCode Unlimited - WARP Connection'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(760, 560)
$form.MinimumSize = $form.Size
$form.BackColor = [System.Drawing.Color]::FromArgb(24, 26, 30)
$form.ForeColor = [System.Drawing.Color]::FromArgb(230, 232, 236)

function New-Lbl([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $Text; $l.Left = $X; $l.Top = $Y; $l.Width = $W; $l.Height = $H
  $l.ForeColor = [System.Drawing.Color]::FromArgb(180, 186, 196)
  $form.Controls.Add($l); return $l
}
function New-Btn([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $Text; $b.Left = $X; $b.Top = $Y; $b.Width = $W; $b.Height = $H
  $b.FlatStyle = 'Flat'
  $b.BackColor = [System.Drawing.Color]::FromArgb(42, 92, 68)
  $b.ForeColor = [System.Drawing.Color]::White
  $form.Controls.Add($b); return $b
}

New-Lbl 'MODEL (direct opencode provider)' 20 16 320 20 | Out-Null
$cmbModel = New-Object System.Windows.Forms.ComboBox
$cmbModel.Left = 20; $cmbModel.Top = 38; $cmbModel.Width = 320; $cmbModel.DropDownStyle = 'DropDownList'
foreach ($m in @(Get-Models)) { [void]$cmbModel.Items.Add($m) }
$cmbModel.SelectedIndex = 0
$form.Controls.Add($cmbModel)

$bTest = New-Btn 'Test Model' 352 36 130 26
$bTest.Add_Click({ Test-DirectModel (Get-SelectedModel) })

$bOpen = New-Btn 'Open OpenCode (direct)' 492 36 190 26
$bOpen.Add_Click({
  $folder = if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'OneDrive\Desktop\OpenCode')) { Join-Path $env:USERPROFILE 'OneDrive\Desktop\OpenCode' } else { $env:USERPROFILE }
  Start-Process -FilePath (Get-DirectExe) -ArgumentList @('-m', ('opencode/' + (Get-SelectedModel))) -WorkingDirectory $folder
})

New-Lbl 'WARP CONNECTION' 20 82 320 20 | Out-Null
$bFresh = New-Btn 'Fresh WARP Block' 20 106 160 30
$bFresh.Add_Click({ Start-Engine @('fresh', (Get-SelectedModel)) 'fresh WARP block' })
$bForce = New-Btn 'Force WARP (12)' 188 106 160 30
$bForce.Add_Click({ Start-Engine @('warp-force', (Get-SelectedModel), '12') 'force WARP rotation' })
$bWgcfFresh = New-Btn 'wgcf Fresh' 356 106 150 30
$bWgcfFresh.Add_Click({ Start-Engine @('wgcf-next', (Get-SelectedModel)) 'wgcf fresh block' })
$bWgcfReg = New-Btn 'wgcf Register' 514 106 150 30
$bWgcfReg.Add_Click({ Start-Engine @('wgcf-register', '10') 'register wgcf accounts' })

$bConnectWarp = New-Btn 'Connect WARP' 20 144 160 30
$bConnectWarp.Add_Click({ Start-Engine @('lane-connect', 'warp') 'connect WARP' })
$bConnectWgcf = New-Btn 'Connect wgcf' 188 144 160 30
$bConnectWgcf.Add_Click({ Start-Engine @('lane-connect', 'wgcf', '-SystemImpact') 'connect wgcf' })
$bWgcfUse = New-Btn 'wgcf Use (auto)' 356 144 150 30
$bWgcfUse.Add_Click({ Start-Engine @('wgcf-use') 'pick clean wgcf account' })
$bDiag = New-Btn 'WARP Diag' 514 144 150 30
$bDiag.Add_Click({ Start-Engine @('warp-diag') 'WARP diagnostics' })

$bCancel = New-Btn 'Cancel' 20 182 100 28
$bCancel.Add_Click({
  if ($script:Runner) { Remove-Runner $script:Runner; $script:Runner = $null; $script:BusyLabel = ''; $txtOutput.AppendText("--- cancelled ---`r`n") }
})

$lblStatus = New-Lbl '' 20 220 720 22
$lblHint = New-Lbl 'Direct provider only - no gateway, no router, no gateway-hosted models.' 20 244 720 20 | Out-Null

$txtOutput = New-Object System.Windows.Forms.TextBox
$txtOutput.Multiline = $true; $txtOutput.ReadOnly = $true; $txtOutput.ScrollBars = 'Vertical'
$txtOutput.Left = 20; $txtOutput.Top = 272; $txtOutput.Width = 720; $txtOutput.Height = 250
$txtOutput.BackColor = [System.Drawing.Color]::FromArgb(16, 18, 20)
$txtOutput.ForeColor = [System.Drawing.Color]::FromArgb(210, 216, 224)
$txtOutput.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($txtOutput)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
  if ($script:Runner -and (Runner-Done)) { Finish-Runner }
  Update-Status
})
$timer.Start()

$form.Add_FormClosing({
  $timer.Stop()
  if ($script:Runner) { Remove-Runner $script:Runner }
  try { $mutex.ReleaseMutex() } catch {}
})
$txtOutput.AppendText("WARP Connection edition ready. Model provider: opencode/<model>`r`n")
Update-Status
[void]$form.ShowDialog()
