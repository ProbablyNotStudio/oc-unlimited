#requires -version 5.1
<#
  setup.ps1 - one-click install / repair for the oc-unlimited toolkit.

  Installs every prerequisite, downloads and hash-verifies the pinned wireproxy,
  hardens config.json, moves WARP keys off OneDrive, registers the account pool,
  wires opencode.jsonc, registers the scheduled tasks, starts the gateway and
  verifies /healthz + doctor.

  Safe modes:
    -Plan            report everything, change nothing
    -Repair          no downloads/installs; verify + heal config/wiring/tasks/health
    -NoDownload      install nothing from the network (still verifies)
    -SkipAccounts    do not register/rotate wgcf accounts
    -SkipTasks       do not register scheduled tasks
    -SkipElevate     never relaunch elevated
    -Accounts N      accounts to register (default 10)

  Dot-source with OC_SETUP_LIBRARY=1 to load the functions without running.
#>
[CmdletBinding()]
param(
  [switch]$Plan,
  [switch]$NoDownload,
  [switch]$Repair,
  [switch]$SkipAccounts,
  [switch]$SkipTasks,
  [switch]$SkipElevate,
  [int]$Accounts = 10,
  [string]$Root = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$script:VisitRoot = if ($Root) { $Root } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:Root = (Resolve-Path -LiteralPath $script:VisitRoot).Path
$script:Engine = Join-Path $script:Root 'oc2api.ps1'
$script:GuiScript = Join-Path $script:Root 'oc-unlimited-gui.ps1'
$script:WarpAutostart = Join-Path $script:Root 'tools\warp-autostart.ps1'
$script:GatewayExe = Join-Path $script:Root 'opencode2api_v1.5.2_windows_amd64\opencode2api.exe'
$script:WgcfExe = Join-Path $script:Root 'wgcf\wgcf.exe'
$script:ModelsFile = Join-Path $script:Root 'models.txt'
$script:ConfigFile = Join-Path $script:Root 'config.json'
$script:ConfigTemplate = Join-Path $script:Root 'config.example.json'
$script:LogFile = Join-Path $script:Root 'setup.log'
$script:WgcfDir = Join-Path $script:Root 'wgcf-accounts'
$script:PluginSrc = Join-Path $script:Root 'plugins\oc-quota'
$script:PluginDest = Join-Path $env:USERPROFILE '.config\opencode\plugins\oc-quota'
$script:PluginBackupDir = Join-Path $env:USERPROFILE '.config\opencode\plugin-backups'

$script:WireproxyDest = Join-Path $env:LOCALAPPDATA 'oc-unlimited\bin\wireproxy.exe'
$script:WireproxyUrl = 'https://github.com/windtf/wireproxy/releases/download/v1.1.3/wireproxy_windows_amd64.tar.gz'
$script:WireproxyTarSha = 'bce041ea9fe0f8a3351301dcbe29cdf6a523bb25cf9c62f17ebb5699a8051d0f'
$script:WireproxyExeSha = 'b176b561fd8bf15d828fcab484cfd5b4fb941cb9f61807901ca64b955af27e1f'
$script:OpencodeExe = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe'
$script:OpenCodeConfig = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
$script:GatewayUrl = 'http://127.0.0.1:8090'

$script:Failed = 0
$script:Warned = 0

$script:DoDownload = -not ($NoDownload -or $Repair)
$script:DoAccounts = -not ($SkipAccounts -or $Repair)

# Rebuild the pass-through arguments so a self-elevated relaunch keeps intent.
$script:PassArgs = @()
foreach ($k in $PSBoundParameters.Keys) {
  $v = $PSBoundParameters[$k]
  if ($v -is [System.Management.Automation.SwitchParameter]) {
    if ($v.IsPresent) { $script:PassArgs += ('-' + $k) }
  } else {
    $script:PassArgs += @(('-' + $k), [string]$v)
  }
}

function Write-Log {
  param([string]$Message, [string]$Level = 'INFO')
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
  if (-not $Plan) { try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch {} }
  $color = switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } 'STEP' { 'Cyan' } default { 'Gray' } }
  Write-Host $line -ForegroundColor $color
}
function Write-Step { param([string]$m) Write-Log $m 'STEP' }
function Write-Ok   { param([string]$m) Write-Log $m 'OK' }
function Write-Warn2{ param([string]$m) $script:Warned++; Write-Log $m 'WARN' }
function Write-Fail2{ param([string]$m) $script:Failed++; Write-Log $m 'FAIL' }

function Update-EnvPath {
  $m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  $u = [Environment]::GetEnvironmentVariable('Path', 'User')
  $env:Path = (@($m, $u) -join ';')
}

function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Invoke-Elevate {
  if ($Plan) { Write-Log ('plan: would relaunch elevated with: ' + ($script:PassArgs -join ' ')) 'INFO'; return $true }
  $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath) + $script:PassArgs
  try {
    Start-Process -FilePath $shell -Verb RunAs -ArgumentList $argList | Out-Null
    return $true
  } catch {
    Write-Fail2 ('elevation refused: ' + $_.Exception.Message)
    return $false
  }
}

function Invoke-Exe {
  param([string]$FilePath, [string[]]$Arguments, [string]$Label = '')
  $shown = ('{0} {1}' -f $FilePath, ($Arguments -join ' ')).Trim()
  if ($Plan) { Write-Log ('plan: would run ' + $shown) 'INFO'; return 0 }
  Write-Log ('exec: ' + $shown) 'INFO'
  try {
    & $FilePath @Arguments
    return [int]$LASTEXITCODE
  } catch {
    Write-Warn2 ('exec failed (' + $Label + '): ' + $_.Exception.Message)
    return 1
  }
}

function Get-Sha256([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
}

# ---- individual prerequisites ----------------------------------------------

function Test-Winget { return [bool](Get-Command winget.exe -ErrorAction SilentlyContinue) }

function Install-WingetPkg {
  param([string]$Id, [string]$Label)
  if (-not (Test-Winget)) { Write-Warn2 ('winget missing - install ' + $Label + ' manually'); return $false }
  $code = Invoke-Exe 'winget' @('install', '--id', $Id, '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements') $Label
  Update-EnvPath
  return ($code -eq 0)
}

function Test-Node { return [bool](Get-Command node -ErrorAction SilentlyContinue) }
function Test-WireGuardInstalled {
  if (Get-Command wireguard.exe -ErrorAction SilentlyContinue) { return $true }
  foreach ($p in @("$env:ProgramFiles\WireGuard\wireguard.exe", "${env:ProgramFiles(x86)}\WireGuard\wireguard.exe")) {
    if (Test-Path -LiteralPath $p) { return $true }
  }
  return $false
}
function Test-WarpClient { return (Test-Path -LiteralPath "$env:ProgramFiles\Cloudflare\Cloudflare WARP\warp-cli.exe") }
function Test-OpenCode { return (Test-Path -LiteralPath $script:OpencodeExe) }

function Install-Wireproxy {
  $cur = Get-Sha256 $script:WireproxyDest
  if ($cur -eq $script:WireproxyExeSha) { Write-Ok 'wireproxy: pinned binary already present'; return $true }
  # The engine also probes a fallback location; accept a valid pin there too.
  $fallback = Join-Path $env:LOCALAPPDATA 'opencode-infinite\bin\wireproxy.exe'
  if ((Get-Sha256 $fallback) -eq $script:WireproxyExeSha) {
    Write-Ok ('wireproxy: pinned binary already present at ' + $fallback)
    return $true
  }
  if ($cur -and $cur -ne $script:WireproxyExeSha) {
    Write-Warn2 ('wireproxy: existing binary hash ' + $cur.Substring(0, 12) + ' != pin; replacing')
  }
  if (-not $script:DoDownload) { Write-Warn2 'wireproxy: not installed and downloads disabled'; return $false }
  if ($Plan) { Write-Log ('plan: would download ' + $script:WireproxyUrl + ' and verify pin') 'INFO'; return $true }
  $tmp = Join-Path $env:TEMP ('oc-wireproxy-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  try {
    $tar = Join-Path $tmp 'wireproxy.tar.gz'
    Write-Step 'wireproxy: downloading'
    Invoke-WebRequest -UseBasicParsing -Uri $script:WireproxyUrl -OutFile $tar
    $tarSha = Get-Sha256 $tar
    if ($tarSha -ne $script:WireproxyTarSha) {
      Write-Fail2 ('wireproxy: tarball hash ' + $tarSha + ' != ' + $script:WireproxyTarSha)
      return $false
    }
    Write-Ok 'wireproxy: tarball hash verified'
    & tar.exe -xzf $tar -C $tmp
    if ($LASTEXITCODE -ne 0) { Write-Fail2 'wireproxy: tar extraction failed'; return $false }
    $exe = Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'wireproxy.exe' -File | Select-Object -First 1
    if (-not $exe) { Write-Fail2 'wireproxy: wireproxy.exe not found in archive'; return $false }
    $exeSha = Get-Sha256 $exe.FullName
    if ($exeSha -ne $script:WireproxyExeSha) {
      Write-Fail2 ('wireproxy: exe hash ' + $exeSha + ' != pin ' + $script:WireproxyExeSha)
      return $false
    }
    Write-Ok 'wireproxy: exe hash verified against pin'
    $binDir = Split-Path $script:WireproxyDest -Parent
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    Copy-Item -LiteralPath $exe.FullName -Destination $script:WireproxyDest -Force
    Write-Ok ('wireproxy: installed -> ' + $script:WireproxyDest)
    return $true
  } catch {
    Write-Fail2 ('wireproxy: download failed: ' + $_.Exception.Message)
    return $false
  } finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Install-OpenCode {
  if (Test-OpenCode) { Write-Ok 'opencode: client already present'; return $true }
  if (-not (Test-Node)) { Write-Warn2 'opencode: Node.js not available; cannot install client'; return $false }
  if (-not $script:DoDownload) { Write-Warn2 'opencode: client missing and downloads disabled'; return $false }
  if ($Plan) { Write-Log 'plan: would run npm install -g opencode-ai' 'INFO'; return $true }
  $code = Invoke-Exe 'npm' @('install', '-g', 'opencode-ai') 'opencode'
  Update-EnvPath
  if (Test-OpenCode) { Write-Ok 'opencode: client installed'; return $true }
  # The npm shim may land elsewhere; try to place the real exe where the toolkit expects it.
  $found = Get-Command opencode.exe -ErrorAction SilentlyContinue
  if (-not $found) {
    $cand = Get-ChildItem -LiteralPath "$env:APPDATA\npm\node_modules\opencode-ai" -Recurse -Filter 'opencode.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cand) { $found = [pscustomobject]@{ Source = $cand.FullName } }
  }
  if ($found -and (Test-Path -LiteralPath $found.Source)) {
    $destDir = Split-Path $script:OpencodeExe -Parent
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    Copy-Item -LiteralPath $found.Source -Destination $script:OpencodeExe -Force
    if (Test-OpenCode) { Write-Ok ('opencode: placed client at ' + $script:OpencodeExe); return $true }
  }
  Write-Warn2 'opencode: install did not place opencode.exe; install manually from https://opencode.ai'
  return ($code -eq 0)
}

# ---- configuration ---------------------------------------------------------

function New-ApiKey {
  $bytes = New-Object byte[] 24
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  $rng.GetBytes($bytes)
  $rng.Dispose()
  return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Set-ConfigKey {
  if (-not (Test-Path -LiteralPath $script:ConfigFile)) {
    if (-not (Test-Path -LiteralPath $script:ConfigTemplate)) { Write-Fail2 'config.json missing (bundled config.example.json required)'; return $null }
    if ($Plan) {
      Write-Log 'plan: would seed config.json from config.example.json' 'INFO'
    } else {
      Copy-Item -LiteralPath $script:ConfigTemplate -Destination $script:ConfigFile -Force
      Write-Ok 'config.json: seeded from config.example.json'
    }
  }
  $source = if (Test-Path -LiteralPath $script:ConfigFile) { $script:ConfigFile } else { $script:ConfigTemplate }
  $bytes = [IO.File]::ReadAllBytes($source)
  $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
  $txt = [Text.Encoding]::UTF8.GetString($bytes)
  $m = [regex]::Match($txt, '("server_keys"\s*:\s*\[\s*")([^"]*)(")')
  if (-not $m.Success) { Write-Fail2 'config.json: server_keys not found'; return $null }
  $current = $m.Groups[2].Value
  $placeholders = @('', 'local-test-key', 'change-this-local-key', 'changeme')
  if ($placeholders -contains $current) {
    $key = New-ApiKey
    if (-not $Plan) {
      $new = $txt.Substring(0, $m.Index) + $m.Groups[1].Value + $key + $m.Groups[3].Value + $txt.Substring($m.Index + $m.Length)
      $enc = New-Object System.Text.UTF8Encoding($hasBom)
      [IO.File]::WriteAllText($script:ConfigFile, $new, $enc)
    }
    Write-Ok ('server key: generated a fresh key' + $(if ($Plan) { ' (plan)' } else { '' }))
    return $key
  }
  Write-Ok 'server key: existing key kept'
  return $current
}

function Get-ModelList {
  if (-not (Test-Path -LiteralPath $script:ModelsFile)) { return @('deepseek-v4.1-flash-free') }
  $list = @(Get-Content -LiteralPath $script:ModelsFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
  if ($list.Count -eq 0) { return @('deepseek-v4.1-flash-free') }
  return $list
}

function New-OpenCodeTemplate([string]$Key) {
  $modelList = @(Get-ModelList)
  $models = [ordered]@{}
  foreach ($m in $modelList) { $models[$m] = [pscustomobject]@{} }
  $cfg = [ordered]@{
    '$schema'  = 'https://opencode.ai/config.json'
    'model'    = ('opencode-unlimited/' + $modelList[0])
    'provider' = [ordered]@{
      'opencode-unlimited' = [ordered]@{
        'npm'     = '@ai-sdk/openai-compatible'
        'name'    = 'OpenCode Unlimited'
        'options' = [ordered]@{ 'baseURL' = 'http://127.0.0.1:8090/v1'; 'apiKey' = $Key }
        'models'  = $models
      }
    }
  }
  return ($cfg | ConvertTo-Json -Depth 10)
}

function Set-ApiKeyInText([string]$Text, [string]$Key) {
  $m = [regex]::Match($Text, '("apiKey"\s*:\s*")[^"]*(")')
  if (-not $m.Success) { return $Text }
  return $Text.Substring(0, $m.Index) + $m.Groups[1].Value + $Key + $m.Groups[2].Value + $Text.Substring($m.Index + $m.Length)
}

function Set-OpenCodeConfig([string]$Key) {
  if (-not $Key) { Write-Warn2 'opencode.jsonc: no key to wire'; return $false }
  $p = $script:OpenCodeConfig
  if ($Plan) {
    if (Test-Path -LiteralPath $p) { Write-Log 'plan: would patch opencode.jsonc apiKey (+ provider if missing)' 'INFO' }
    else { Write-Log ('plan: would create ' + $p) 'INFO' }
    return $true
  }
  $dir = Split-Path -Parent $p
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  if (Test-Path -LiteralPath $p) {
    $bytes = [IO.File]::ReadAllBytes($p)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $txt = [Text.Encoding]::UTF8.GetString($bytes)
    if ($txt -match 'opencode-unlimited') {
      $new = Set-ApiKeyInText $txt $Key
      if ($new -ne $txt) {
        $enc = New-Object System.Text.UTF8Encoding($hasBom)
        [IO.File]::WriteAllText($p, $new, $enc)
        Write-Ok 'opencode.jsonc: apiKey synced to config.json'
      } else {
        Write-Ok 'opencode.jsonc: already wired'
      }
      return $true
    }
    $bak = $p + '.bak-setup-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $p -Destination $bak -Force
    Write-Warn2 ('opencode.jsonc: no opencode-unlimited provider; backed up to ' + (Split-Path $bak -Leaf) + ' and wrote a fresh one')
  }
  $json = New-OpenCodeTemplate $Key
  [IO.File]::WriteAllText($p, ($json + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  Write-Ok ('opencode.jsonc: wrote provider + ' + (Get-ModelList).Count + ' models')
  return $true
}

# ---- engine orchestration --------------------------------------------------

function Invoke-Engine {
  param([string[]]$EngineArgs)
  if ($Plan) { Write-Log ('plan: would run engine: oc2api.ps1 ' + ($EngineArgs -join ' ')) 'INFO'; return 0 }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  & $ps -NoProfile -ExecutionPolicy Bypass -File $script:Engine @EngineArgs
  return [int]$LASTEXITCODE
}

function Test-OneDrivePath([string]$Path) { return ($Path -match '(?i)onedrive') }

function Test-ReparsePoint([string]$Path) {
  try { return [bool]((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) } catch { return $false }
}

function Install-BootTask {
  if ($Plan) { Write-Log 'plan: would register autostart task (RunLevel Highest, PT30S delay, WARP panel)' 'INFO'; return $true }
  try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script:WarpAutostart + '"') `
      -WorkingDirectory $script:Root
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
    try { $trigger.Delay = 'PT30S' } catch {}
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
      -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'OpenCode Unlimited' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Write-Ok 'autostart task registered (WARP panel, RunLevel Highest, PT30S delay)'
    return $true
  } catch {
    Write-Warn2 ('autostart task failed: ' + $_.Exception.Message)
    return $false
  }
}

function Wait-Gateway([int]$TimeoutSec = 90) {
  if ($Plan) { Write-Log 'plan: would start gateway and wait for /healthz' 'INFO'; return $true }
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    try {
      $r = Invoke-RestMethod -Uri ($script:GatewayUrl + '/healthz') -TimeoutSec 3 -ErrorAction Stop
      if ($r.ready -eq $true) { return $true }
    } catch {}
    Start-Sleep -Milliseconds 800
  }
  return $false
}

# ---- pipeline --------------------------------------------------------------

function Step-Preflight {
  Write-Step 'preflight'
  $ok = $true
  $os = [Environment]::OSVersion.Version
  Write-Ok ('windows ' + $os.ToString())
  if (-not [Environment]::Is64BitOperatingSystem) { Write-Fail2 '64-bit Windows required'; $ok = $false }
  Write-Ok ('powershell ' + $PSVersionTable.PSVersion.ToString())
  foreach ($f in @($script:Engine, $script:GatewayExe, $script:WgcfExe, $script:ModelsFile)) {
    if (Test-Path -LiteralPath $f) { Write-Ok ('found ' + (Split-Path $f -Leaf)) }
    else { Write-Fail2 ('missing required file: ' + $f); $ok = $false }
  }
  if (Test-Path -LiteralPath $script:ConfigFile) { Write-Ok 'found config.json' }
  elseif (Test-Path -LiteralPath $script:ConfigTemplate) { Write-Ok 'found config.example.json (config.json will be seeded)' }
  else { Write-Fail2 ('missing required file: ' + $script:ConfigFile); $ok = $false }
  try {
    $free = (Get-PSDrive -Name ($script:Root.Substring(0, 1))).Free
    if ($free -lt 500MB) { Write-Warn2 ('low disk space: ' + [int]($free / 1MB) + ' MB free') }
    else { Write-Ok ('disk free: ' + [int]($free / 1MB) + ' MB') }
  } catch {}
  if (-not (Test-Admin)) { Write-Warn2 'not elevated - WireGuard install, tunnel activation and tasks need admin' }
  else { Write-Ok 'running elevated' }
  return $ok
}

function Step-Dependencies {
  Write-Step 'dependencies'
  if (-not (Test-Node)) {
    if ($script:DoDownload) {
      Write-Step 'installing Node.js LTS (npm/npx + opencode client + queue)'
      if (Install-WingetPkg 'OpenJS.NodeJS.LTS' 'Node.js') { Write-Ok 'Node.js installed' }
      else { Write-Warn2 'Node.js not installed' }
    } else { Write-Warn2 'Node.js missing (downloads disabled)' }
  } else { Write-Ok ('Node.js present: ' + (Get-Command node).Source) }

  if (-not (Test-WireGuardInstalled)) {
    if ($script:DoDownload) {
      Write-Step 'installing WireGuard (per-account /64 activation)'
      if (Install-WingetPkg 'WireGuard.WireGuard' 'WireGuard') { Write-Ok 'WireGuard installed' }
      else { Write-Warn2 'WireGuard not installed - wgcf pool will fall back to warp-cli' }
    } else { Write-Warn2 'WireGuard missing (downloads disabled)' }
  } else { Write-Ok 'WireGuard present' }

  if (-not (Test-WarpClient)) {
    if ($script:DoDownload) {
      Write-Step 'installing Cloudflare WARP client (fallback rotation / fresh)'
      if (Install-WingetPkg 'Cloudflare.Warp' 'Cloudflare WARP') { Write-Ok 'Cloudflare WARP installed' }
      else { Write-Warn2 'Cloudflare WARP not installed (optional; fresh/fallback limited)' }
    } else { Write-Warn2 'Cloudflare WARP missing (downloads disabled)' }
  } else { Write-Ok 'Cloudflare WARP present' }

  [void](Install-Wireproxy)
  [void](Install-OpenCode)
  return ($script:Failed -eq 0)
}

function Step-HardenConfig {
  Write-Step 'configure'
  $key = Set-ConfigKey
  if (-not $key) { return $null }
  if (Test-Path -LiteralPath $script:ModelsFile) { Write-Ok ('models.txt: ' + (Get-ModelList).Count + ' models') }
  return $key
}

function Step-Secrets {
  Write-Step 'secrets'
  if (-not (Test-OneDrivePath $script:Root)) { Write-Ok 'not under OneDrive - keys stay local'; return $true }
  if (Test-ReparsePoint $script:WgcfDir) { Write-Ok 'wgcf-accounts already relocated off OneDrive'; return $true }
  if ($Plan) { Write-Log 'plan: would run engine: oc2api.ps1 secrets-move' 'INFO'; return $true }
  $code = Invoke-Engine @('secrets-move')
  if ($code -eq 0) { Write-Ok 'WARP keys moved off OneDrive' }
  else { Write-Warn2 'secrets-move did not complete (stop any active wgcf tunnel and re-run)' }
  return ($code -eq 0)
}

function Step-Accounts {
  Write-Step 'wgcf accounts'
  if (-not $script:DoAccounts) { Write-Ok 'skipped'; return $true }
  if (-not (Test-WireGuardInstalled)) { Write-Warn2 'WireGuard missing - cannot register a usable pool'; return $false }
  $code = Invoke-Engine @('wgcf-register', [string]$Accounts)
  if ($code -ne 0) { Write-Warn2 ('wgcf-register exited ' + $code); return $false }
  Write-Ok ('registered/refreshed up to ' + $Accounts + ' accounts')
  $fresh = Invoke-Engine @('wgcf-fresh')
  if ($fresh -eq 0) { Write-Ok 'wgcf-fresh landed a clean /64' }
  else { Write-Warn2 ('wgcf-fresh exited ' + $fresh + ' (blocks are shared; retry later)') }
  return $true
}

function Step-Wiring([string]$Key) {
  Write-Step 'opencode wiring'
  return (Set-OpenCodeConfig $Key)
}

function Step-Plugin {
  Write-Step 'opencode plugin'
  if (-not (Test-Path -LiteralPath $script:PluginSrc)) { Write-Warn2 'plugins\oc-quota missing; skipping'; return $true }
  if ($Plan) { Write-Log ('plan: would install oc-quota plugin -> ' + $script:PluginDest) 'INFO'; return $true }
  try { [Environment]::SetEnvironmentVariable('OC_UNLIMITED_ROOT', $script:Root, 'User') } catch {}
  # Opencode scans every directory under plugins\ as a plugin. A backup left
  # there carries the same package name and loads as a failed duplicate, so
  # backups live in a sibling plugin-backups\ directory instead.
  try {
    $pluginRoot = Split-Path -Parent $script:PluginDest
    $strays = @(Get-ChildItem -LiteralPath $pluginRoot -Directory -Force -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -like 'oc-quota.bak-*' })
    if ($strays.Count -gt 0) {
      New-Item -ItemType Directory -Path $script:PluginBackupDir -Force | Out-Null
      foreach ($s in $strays) {
        Move-Item -LiteralPath $s.FullName -Destination (Join-Path $script:PluginBackupDir $s.Name) -Force
      }
      Write-Ok ('plugin: moved {0} stray backup(s) out of plugins\' -f $strays.Count)
    }
  } catch {}
  try {
    $srcFiles = @(Get-ChildItem -LiteralPath $script:PluginSrc -File -Force)
    $need = -not (Test-Path -LiteralPath $script:PluginDest)
    if (-not $need) {
      foreach ($f in $srcFiles) {
        $d = Join-Path $script:PluginDest $f.Name
        if (-not (Test-Path -LiteralPath $d)) { $need = $true; break }
        if ((Get-FileHash -LiteralPath $d -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash) { $need = $true; break }
      }
    }
    if (-not $need) { Write-Ok 'plugin: already installed'; return $true }
    if ($need) {
      if (Test-Path -LiteralPath $script:PluginDest) {
        New-Item -ItemType Directory -Path $script:PluginBackupDir -Force | Out-Null
        $bak = Join-Path $script:PluginBackupDir (('oc-quota.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')))
        Copy-Item -LiteralPath $script:PluginDest -Destination $bak -Recurse -Force
        Write-Ok ('plugin: existing install backed up to ' + $bak)
      }
      New-Item -ItemType Directory -Path $script:PluginDest -Force | Out-Null
      foreach ($f in $srcFiles) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $script:PluginDest $f.Name) -Force
      }
      Write-Ok ('plugin installed: ' + $script:PluginDest)
    }
    return $true
  } catch {
    Write-Warn2 ('plugin install failed: ' + $_.Exception.Message)
    return $false
  }
}

function Step-Tasks {
  Write-Step 'scheduled tasks'
  if ($SkipTasks) { Write-Ok 'skipped'; return $true }
  $code = Invoke-Engine @('doctor-schedule', 'install')
  if ($code -eq 0) { Write-Ok 'weekly self-test scheduled' } else { Write-Warn2 'doctor-schedule install failed' }
  [void](Install-BootTask)
  return $true
}

function Step-StartVerify {
  Write-Step 'start + verify'
  $start = Invoke-Engine @('start')
  if ($start -ne 0) { Write-Warn2 ('gateway start exited ' + $start) }
  if (-not (Wait-Gateway)) { Write-Fail2 'gateway did not become ready on /healthz'; return $false }
  Write-Ok 'gateway ready on /healthz'
  $models = 0
  try {
    $h = Invoke-RestMethod -Uri ($script:GatewayUrl + '/healthz') -TimeoutSec 5
    $models = [int]$h.models.exposed
  } catch {}
  Write-Ok ('models exposed: ' + $models)
  $ms = Invoke-Engine @('models-sync')
  if ($ms -eq 0) { Write-Ok 'models.txt synced with live /v1/models' } else { Write-Warn2 'models-sync failed' }
  $dj = Invoke-Engine @('doctor', '--json')
  if ($dj -eq 0) { Write-Ok 'doctor: no failures' } else { Write-Warn2 ('doctor reported issues (exit ' + $dj + ')') }
  return $true
}

function Invoke-Setup {
  $banner = 'oc-unlimited setup' + $(if ($Plan) { ' [PLAN]' } elseif ($Repair) { ' [REPAIR]' } else { '' })
  Write-Host ''
  Write-Host ('== ' + $banner + ' ==') -ForegroundColor Cyan
  Write-Host ('root: ' + $script:Root) -ForegroundColor DarkGray
  Write-Host ''

  $isAdmin = Test-Admin
  if (-not $isAdmin -and -not $SkipElevate -and -not $Plan) {
    Write-Warn2 'not elevated - relaunching as Administrator'
    if (Invoke-Elevate) { return 0 }
    return 1
  }

  $pre = Step-Preflight
  if (-not $pre) { Write-Fail2 'preflight failed'; return 1 }

  [void](Step-Dependencies)
  $key = Step-HardenConfig
  if (-not $key) { Write-Fail2 'configure failed'; return 1 }
  [void](Step-Secrets)
  [void](Step-Accounts)
  [void](Step-Wiring $key)
  [void](Step-Plugin)
  [void](Step-Tasks)
  [void](Step-StartVerify)

  Write-Host ''
  if ($script:Failed -eq 0) {
    Write-Host ('== setup complete (' + $script:Warned + ' warning(s)) ==') -ForegroundColor Green
    if (-not $SkipTasks -and -not $Plan) { Write-Host 'The panel and TUI load new wiring on next launch.' -ForegroundColor DarkGray }
    return 0
  }
  Write-Host ('== setup finished with ' + $script:Failed + ' failure(s), ' + $script:Warned + ' warning(s) ==') -ForegroundColor Red
  Write-Host ('See ' + $script:LogFile) -ForegroundColor DarkGray
  return 1
}

if ($env:OC_SETUP_LIBRARY -eq '1') { return }
exit (Invoke-Setup)
