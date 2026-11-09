<#
  gate-tests.ps1 - oc-unlimited test hook for the shared safe-patch gate.

  The generic gate sets SAFE_PATCH_ROOT and (with -Deep) SAFE_PATCH_DEEP.
  This script is project-specific on purpose: Pester, library load, the
  models selftest, and the import/session DB-copy tests.
#>
[CmdletBinding()]
param([switch]$Deep)

$ErrorActionPreference = 'Stop'
$root = if ($env:SAFE_PATCH_ROOT) { $env:SAFE_PATCH_ROOT } else { Split-Path -Parent $PSScriptRoot }
$deep = ($Deep -or $env:SAFE_PATCH_DEEP -eq '1')
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:bad = 0

function Ok([string]$m) { Write-Host "ok    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "info  $m" -ForegroundColor DarkGray }
function Fail([string]$m) { Write-Host "FAIL  $m" -ForegroundColor Red; $script:bad++ }

function Invoke-PesterSuite {
  Info 'Pester 3.4'
  Import-Module Pester -RequiredVersion 3.4.0 -ErrorAction Stop
  $r = Invoke-Pester -Script (Join-Path $root 'tests\oc2api.Tests.ps1') -PassThru
  if ($r.FailedCount -gt 0) {
    Fail ("Pester $($r.FailedCount) failed")
    foreach ($t in @($r.TestResult | Where-Object { $_.Result -ne 'Passed' })) { Fail ('  ' + $t.Name) }
  } else {
    Ok ("Pester $($r.PassedCount)/$($r.PassedCount)")
  }
}

function Test-LibraryLoad {
  Info 'library load'
  $cmd = @'
$env:OC2API_LIBRARY='1'
Set-Location -LiteralPath '__ROOT__'
try { . .\oc2api.ps1; 'LIB_OK pid=' + (Get-GatewayPid) } catch { 'LIB_ERR ' + $_.Exception.Message }
'@.Replace('__ROOT__', $root)
  $out = (& $ps -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1 | Out-String).Trim()
  if ($out -match 'LIB_OK') {
    Ok ('library ' + $out.Replace("`r", ' ').Replace("`n", ' '))
  } else {
    Fail ('library load: ' + $out)
  }
}

function Test-Models {
  Info 'models selftest'
  $tmp = Join-Path $env:TEMP ('oc-gate-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  $outFile = Join-Path $tmp 'models.txt'
  try {
    $env:OC_UNLIMITED_SELFTEST = 'models'
    $env:OC_UNLIMITED_SELFTEST_OUT = $outFile
    & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'oc-unlimited-gui.ps1') -NoConsole 2>$null | Out-Null
    $m = ''
    if (Test-Path -LiteralPath $outFile) { $m = (Get-Content -LiteralPath $outFile -Raw).Trim() }
    if ($m -match '^SELFTEST_MODELS=.+') { Ok ('models selftest (' + $m + ')') }
    else { Fail ("models selftest got '$m'") }
  } finally {
    Remove-Item Env:OC_UNLIMITED_SELFTEST -ErrorAction SilentlyContinue
    Remove-Item Env:OC_UNLIMITED_SELFTEST_OUT -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Test-Deep {
  $dbReal = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
  if (-not (Test-Path -LiteralPath $dbReal)) { Info 'no opencode.db; deep DB tests skipped'; return }
  Info 'deep DB tests (copy)'
  $tmp = Join-Path $env:TEMP ('oc-gate-deep-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  $gui = Join-Path $root 'oc-unlimited-gui.ps1'
  try {
    $db = Join-Path $tmp 'opencode.db'
    Copy-Item -LiteralPath $dbReal -Destination $db -Force

    $in = Join-Path $tmp 'in.json'
    '[{"Id":"ses_gate_a","Title":"gate A","Updated":1700000000000},{"Id":"ses_gate_b","Title":"gate B","Updated":1700000001000}]' |
      Set-Content -LiteralPath $in -Encoding UTF8
    $out = Join-Path $tmp 'import.txt'
    $env:OC_UNLIMITED_SELFTEST = 'import'
    $env:OC_UNLIMITED_SELFTEST_DB = $db
    $env:OC_UNLIMITED_SELFTEST_IN = $in
    $env:OC_UNLIMITED_SELFTEST_OUT = $out
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gui -NoConsole 2>$null | Out-Null
    $first = ''
    if (Test-Path -LiteralPath $out) { $first = (Get-Content -LiteralPath $out -Raw).Trim() }
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gui -NoConsole 2>$null | Out-Null
    $second = ''
    if (Test-Path -LiteralPath $out) { $second = (Get-Content -LiteralPath $out -Raw).Trim() }
    if ($first -eq 'SELFTEST_IMPORT=2' -and $second -eq 'SELFTEST_IMPORT=0') {
      Ok "import selftest ($first then $second)"
    } else {
      Fail "import selftest got '$first' then '$second' (want 2 then 0)"
    }

    $sout = Join-Path $tmp 'session.txt'
    $env:OC_UNLIMITED_SELFTEST = 'session'
    $env:OC_UNLIMITED_SELFTEST_DB = $db
    $env:OC_UNLIMITED_SELFTEST_DIR = $tmp
    $env:OC_UNLIMITED_SELFTEST_OUT = $sout
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gui -NoConsole 2>$null | Out-Null
    $sid = ''
    if (Test-Path -LiteralPath $sout) { $sid = (Get-Content -LiteralPath $sout -Raw).Trim() }
    if ($sid -match '^ses_') { Ok "session selftest ($sid)" } else { Fail "session selftest got '$sid'" }

    $leaks = @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'oc-newsession-*.py*' -ErrorAction SilentlyContinue)
    if ($leaks.Count -eq 0) { Ok 'session selftest left no temp files' }
    else { Fail ("session selftest left $($leaks.Count) temp files") }
  } finally {
    foreach ($v in 'OC_UNLIMITED_SELFTEST', 'OC_UNLIMITED_SELFTEST_DB', 'OC_UNLIMITED_SELFTEST_IN',
                   'OC_UNLIMITED_SELFTEST_OUT', 'OC_UNLIMITED_SELFTEST_DIR') {
      Remove-Item ("Env:" + $v) -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

try {
  Invoke-PesterSuite
  Test-LibraryLoad
  Test-Models
  if ($deep) { Test-Deep }
} catch {
  Fail ('gate hook threw: ' + $_.Exception.Message)
}

if ($script:bad -gt 0) { exit 1 }
exit 0
