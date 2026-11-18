# Single-shot model-router watchdog, invoked as a bounded child by the route
# supervisor (warp-failover.ps1) about once a minute. Exit codes:
#   0 = router healthy, or not desired (no oc-router.pid) - nothing to do
#   4 = router was down and a revive succeeded
#   2 = router is down but the revive cap is reached - waiting for the window
#   1 = unexpected error, or a revive attempt that never came up
# The desired-state signal is the pid file: `router on`/`router start` writes
# it, `router off`/`router stop` removes it, a crash leaves it behind. A crash
# is therefore exactly "pid file present + /_router not answering".
# Two launchers exist (oc2api.ps1 and tools\model-router.ps1) and they use
# different paths, so Resolve-RouterPidFile accepts either as the signal.
[CmdletBinding()]
param(
  # Repo root; defaults to the parent of tools\ so the script works from any
  # cwd. Resolved in the body: $PSScriptRoot is still empty inside param
  # defaults on Windows PowerShell 5.1.
  [string]$Root = ''
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }

$RouterUrl = 'http://127.0.0.1:8083/_router'
$PidFile = Join-Path $Root 'oc-router.pid'
$CanonicalPidFile = Join-Path $env:LOCALAPPDATA 'oc-unlimited\router\router.pid'
$StatePath = Join-Path $Root 'oc-router-watchdog.json'

function Resolve-RouterPidFile {
  # Prefer whichever path currently carries a live desire. Both launchers now
  # write both, but older installs may only have one.
  $paths = @($PidFile, $CanonicalPidFile)
  foreach ($p in $paths) { if (Test-Path -LiteralPath $p) { return $p } }
  return $PidFile
}
$RouterLog = Join-Path $Root 'oc-router.log'
$Oc2api = Join-Path $Root 'oc2api.ps1'
$MaxRevivesPerHour = 3
$ReviveConfirmSec = 20

function Write-WatchLog([string]$Message) {
  $line = '[{0}] [watchdog] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
  try { Add-Content -LiteralPath $RouterLog -Value $line -Encoding UTF8 } catch {}
  Write-Output $line
}

function Test-RouterAlive {
  try {
    [void](Invoke-RestMethod -Uri $RouterUrl -TimeoutSec 2 -ErrorAction Stop)
    return $true
  } catch { return $false }
}

function Read-CapState {
  if (-not (Test-Path -LiteralPath $StatePath)) { return @() }
  try {
    $j = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    if ($j.revives) { return @([int64[]]$j.revives) }
  } catch {}
  return @()
}

function Save-CapState([int64[]]$Revives) {
  try {
    @{ revives = $Revives; savedAt = (Get-Date -Format 'o') } |
      ConvertTo-Json -Compress | Set-Content -LiteralPath $StatePath -Encoding ASCII
  } catch {}
}

try {
  $PidFile = Resolve-RouterPidFile
  if (-not (Test-Path -LiteralPath $PidFile)) { exit 0 }
  if (Test-RouterAlive) { exit 0 }

  $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $revives = @(Read-CapState | Where-Object { ($_ + 3600) -gt $now })
  if ($revives.Count -ge $MaxRevivesPerHour) {
    [void](Write-WatchLog ('router down but revive cap reached ({0} in the last hour); waiting for the window to clear' -f $revives.Count))
    exit 2
  }

  $stalePid = (Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue)
  if (-not (Test-Path -LiteralPath $Oc2api)) {
    [void](Write-WatchLog 'router down but oc2api.ps1 is missing; cannot revive')
    exit 1
  }
  [void](Write-WatchLog ('router down while oc-router.pid says PID {0}; reviving via router start' -f ("$stalePid").Trim()))

  # `router start` is idempotent, writes the pid file itself and never touches
  # the opencode.jsonc baseURL (only `router on` rewrites config).
  try {
    Start-Process -FilePath 'powershell.exe' `
      -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Oc2api, 'router', 'start') `
      -WindowStyle Hidden | Out-Null
  } catch {
    [void](Write-WatchLog ('revive spawn failed: ' + $_.Exception.Message))
    exit 1
  }

  $deadline = (Get-Date).AddSeconds($ReviveConfirmSec)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 1
    if (Test-RouterAlive) {
      Save-CapState (@($revives) + @($now))
      [void](Write-WatchLog 'router back up')
      exit 4
    }
  }

  Save-CapState (@($revives) + @($now))
  [void](Write-WatchLog 'revive attempt did not answer within 20s; will re-check next cycle')
  exit 1
} catch {
  try { [void](Write-WatchLog ('unexpected error: ' + $_.Exception.Message)) } catch {}
  exit 1
}
