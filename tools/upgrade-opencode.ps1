<#
  upgrade-opencode.ps1 - apply or roll back a staged opencode binary upgrade.

  The download/staging is done separately: extract the verified release zip to
  %LOCALAPPDATA%\oc-unlimited\upgrade\<version>\opencode.exe and a hot DB
  backup plus the old exe live in ...\upgrade\backup\. This tool only swaps the
  live binary, and refuses while any opencode.exe is running (Windows locks a
  running image). Run it from a plain shell with every TUI closed.

  Usage:
    powershell -File tools\upgrade-opencode.ps1            # show staged vs live
    powershell -File tools\upgrade-opencode.ps1 -Apply      # swap (needs no opencode running)
    powershell -File tools\upgrade-opencode.ps1 -Rollback   # restore newest exe backup
#>
[CmdletBinding()]
param(
  [switch]$Apply,
  [switch]$Rollback,
  [string]$UpgradeDir = (Join-Path $env:LOCALAPPDATA 'oc-unlimited\upgrade')
)

$ErrorActionPreference = 'Stop'
$bin = Join-Path $env:LOCALAPPDATA 'opencode\bin'
$live = Join-Path $bin 'opencode.exe'
$backupDir = Join-Path $UpgradeDir 'backup'
$cachePath = Join-Path $env:LOCALAPPDATA 'oc-unlimited\opencode-version.json'

function Get-OcVersion([string]$exe) {
  if (-not (Test-Path -LiteralPath $exe)) { return $null }
  try {
    $out = & $exe --version 2>$null
    $m = [regex]::Match([string]$out, '\d+\.\d+\.\d+')
    if ($m.Success) { return $m.Value }
  } catch {}
  return $null
}

function Assert-NoOpencodeRunning {
  $procs = @(Get-Process -Name 'opencode' -ErrorAction SilentlyContinue)
  if ($procs.Count -gt 0) {
    $ids = ($procs | ForEach-Object { $_.Id }) -join ', '
    throw "opencode.exe is running (pid $ids). Close every TUI/session, then rerun."
  }
}

function Set-VersionCache([string]$version) {
  try {
    $dir = Split-Path -Parent $cachePath
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $json = [ordered]@{ checkedAt = $now; latest = $version } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($cachePath, $json, (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
}

$liveVer = Get-OcVersion $live
Write-Host ("live:    " + $(if ($liveVer) { $liveVer } else { '(not found)' }))

if ($Rollback) {
  Assert-NoOpencodeRunning
  if (-not (Test-Path -LiteralPath $backupDir)) { throw "no backup dir: $backupDir" }
  $bak = Get-ChildItem -LiteralPath $backupDir -Filter 'opencode-*.exe' -File |
         Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $bak) { throw "no exe backup under $backupDir" }
  $bakVer = Get-OcVersion $bak.FullName
  Write-Host ("rollback target: " + $bak.Name + " (" + $(if ($bakVer) { $bakVer } else { 'unknown' }) + ")")
  $tmp = Join-Path $bin 'opencode.exe.restore'
  Copy-Item -LiteralPath $bak.FullName -Destination $tmp -Force
  Move-Item -LiteralPath $tmp -Destination $live -Force
  $nowVer = Get-OcVersion $live
  if ($bakVer -and $nowVer -ne $bakVer) { throw "rollback verify failed: live reports $nowVer" }
  if ($nowVer) { Set-VersionCache $nowVer }
  Write-Host ("restored: " + $(if ($nowVer) { $nowVer } else { 'unknown' }))
  exit 0
}

$staged = @()
if (Test-Path -LiteralPath $UpgradeDir) {
  foreach ($d in Get-ChildItem -LiteralPath $UpgradeDir -Directory -ErrorAction SilentlyContinue) {
    $exe = Join-Path $d.FullName 'opencode.exe'
    if (-not (Test-Path -LiteralPath $exe)) { continue }
    $v = Get-OcVersion $exe
    if ($v) { $staged += [pscustomobject]@{ Version = $v; Exe = $exe; Dir = $d.FullName } }
  }
}
if ($staged.Count -eq 0) { Write-Host 'staged:  (none)'; exit 1 }
$target = $staged | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1
Write-Host ("staged:  " + $target.Version + "  " + $target.Exe)

if (-not $Apply) {
  if ($liveVer -eq $target.Version) { Write-Host 'already current; nothing to do' }
  else { Write-Host 'run with -Apply (all opencode sessions closed) to swap' }
  exit 0
}

if ($liveVer -eq $target.Version) { Write-Host 'already current; nothing to do'; exit 0 }
Assert-NoOpencodeRunning

if (-not (Test-Path -LiteralPath $backupDir)) { [void](New-Item -ItemType Directory -Path $backupDir -Force) }
$exeBak = Join-Path $backupDir ("opencode-" + $(if ($liveVer) { $liveVer } else { 'current' }) + ".exe")
if (-not (Test-Path -LiteralPath $exeBak)) {
  Copy-Item -LiteralPath $live -Destination $exeBak -Force
  Write-Host ("backed up live exe -> " + (Split-Path -Leaf $exeBak))
}

$tmp = Join-Path $bin 'opencode.exe.new'
Copy-Item -LiteralPath $target.Exe -Destination $tmp -Force
try {
  Move-Item -LiteralPath $tmp -Destination $live -Force
  $newVer = Get-OcVersion $live
  if ($newVer -ne $target.Version) { throw "post-swap version mismatch: live reports $newVer" }
  Set-VersionCache $newVer
  Write-Host ("upgraded: " + $liveVer + " -> " + $newVer)
  Write-Host 'relaunch the panel/TUI to load the new binary.'
} catch {
  try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch {}
  if (Test-Path -LiteralPath $exeBak) {
    Copy-Item -LiteralPath $exeBak -Destination $live -Force -ErrorAction SilentlyContinue
    Write-Host ("swap failed, restored backup: " + $_.Exception.Message)
  }
  throw
}
