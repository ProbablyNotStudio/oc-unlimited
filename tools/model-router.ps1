<#
.SYNOPSIS
  Runs the free-model router in front of the gateway.

.DESCRIPTION
  The upstream free tier blocks per model family, not per egress block, so
  rotating exits does nothing once a model answers 429. This wrapper runs
  tools/model-router.mjs, which re-sends a request to the next free model in
  the chain and remembers which models are cooling down.

  Clients point at http://127.0.0.1:8083/v1 instead of http://127.0.0.1:8080/v1.
  Any model id works: ask for a blocked model and it is served by an open one,
  with x-router-model naming the model that answered.

.EXAMPLE
  powershell -File tools\model-router.ps1 start
  powershell -File tools\model-router.ps1 status
  powershell -File tools\model-router.ps1 probe
#>
[CmdletBinding()]
param(
    [ValidateSet('start', 'stop', 'restart', 'status', 'probe', 'logs')]
    [string]$Action = 'status',
    [int]$Port = 8083,
    [string]$Chain = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$routerScript = Join-Path $root 'tools\model-router.mjs'

if (-not (Test-Path -LiteralPath $routerScript)) {
    throw "router script missing: $routerScript"
}

$stateDir = Join-Path $env:LOCALAPPDATA 'oc-unlimited\router'
if (-not (Test-Path -LiteralPath $stateDir)) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
}
$pidFile = Join-Path $stateDir 'router.pid'
$stateFile = Join-Path $stateDir 'router-state.json'
$logFile = Join-Path $stateDir 'router.log'

function Get-RouterProcess {
    # Ask the OS, not the pid file: a stale file after a crash must not hide a
    # live router, and Start-Process' own child pid is the one that listens.
    $found = @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like '*model-router.mjs*' })
    if ($found.Count -eq 0) { return $null }
    return (Get-Process -Id $found[0].ProcessId -ErrorAction SilentlyContinue)
}

function Get-RouterHealth {
    try {
        $raw = & curl.exe -s --noproxy '*' --max-time 5 ('http://127.0.0.1:{0}/_router' -f $Port) 2>$null
        if (-not $raw) { return $null }
        return ($raw | Out-String) | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Start-Router {
    $existing = Get-RouterProcess
    if ($existing) {
        Write-Host ("router already running (PID {0}) on http://127.0.0.1:{1}/v1" -f $existing.Id, $Port)
        return
    }

    $env:OC_ROUTER_LISTEN = "127.0.0.1:$Port"
    $env:OC_ROUTER_STATE = $stateFile
    $env:OC_ROUTER_LOG = $logFile
    # App-only scope: on total exhaustion the router must NOT fall back to the
    # system WARP registration reset (that churns the whole host). Rotation and
    # identity recovery stay with the agent-owned app-only path.
    $env:OC_ROUTER_RESET = '0'
    if ($Chain) { $env:OC_ROUTER_CHAIN = $Chain }

    # UseShellExecute detaches the child: Start-Process -RedirectStandardOutput
    # holds this shell open for as long as the router runs. The router writes its
    # own log file, so no stdout capture is needed.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'node'
    $psi.Arguments = '"' + $routerScript + '"'
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $true
    $psi.WindowStyle = 'Hidden'
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)

    $ready = $false
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        if (Get-RouterHealth) { $ready = $true; break }
        if ($proc.HasExited) { break }
    }

    # Publish the PID only once the listener answers. An early write lets two
    # overlapping starters both pass the "already running" check and leaves a
    # dead PID naming the loser that failed to bind the port.
    if ($ready -and -not $proc.HasExited) {
        Set-Content -LiteralPath $pidFile -Value $proc.Id -Encoding ASCII
    }

    if (-not $ready) {
        $tail = if (Test-Path -LiteralPath $logFile) { (Get-Content -LiteralPath $logFile -Tail 12) -join "`n" } else { '' }
        throw ("router did not answer on port {0}.{1}{2}" -f $Port, [Environment]::NewLine, $tail)
    }

    $snap = Get-RouterHealth
    Write-Host ("router up (PID {0}) on http://127.0.0.1:{1}/v1 -> {2}" -f $proc.Id, $Port, $snap.upstream)
    Write-Host ("models tracked: {0}  open: {1}  cooling: {2}" -f @($snap.models).Count,
        @($snap.models | Where-Object { $_.state -eq 'open' }).Count,
        @($snap.models | Where-Object { $_.state -eq 'cooling' }).Count)
    Write-Host "point clients at: http://127.0.0.1:$Port/v1"
}

function Stop-Router {
    $proc = Get-RouterProcess
    if (-not $proc) {
        Write-Host 'router is not running'
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        return
    }
    try {
        Stop-Process -Id $proc.Id -Force -ErrorAction Stop
    } catch {
        Write-Warning ("could not stop PID {0}: {1}" -f $proc.Id, $_.Exception.Message)
        return
    }
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) { break }
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    Write-Host ("router stopped (PID {0})" -f $proc.Id)
}

function Show-Status {
    $proc = Get-RouterProcess
    $snap = Get-RouterHealth

    if ($Json) {
        [pscustomobject]@{
            running = [bool]($proc -and $snap)
            pid     = if ($proc) { $proc.Id } else { 0 }
            port    = $Port
            health  = $snap
        } | ConvertTo-Json -Depth 6
        return
    }

    if (-not $proc) {
        Write-Host 'router : stopped'
        Write-Host ("start  : powershell -File tools\model-router.ps1 start")
        return
    }
    if (-not $snap) {
        Write-Host ("router : PID {0} but port {1} answers nothing" -f $proc.Id, $Port)
        return
    }

    $models = @($snap.models)
    $open = @($models | Where-Object { $_.state -eq 'open' })
    $cooling = @($models | Where-Object { $_.state -eq 'cooling' })

    Write-Host ("router : PID {0} on http://127.0.0.1:{1}/v1 -> {2}" -f $proc.Id, $Port, $snap.upstream)
    Write-Host ("sticky : {0}" -f $(if ($snap.sticky) { $snap.sticky } else { '(none yet)' }))
    Write-Host ("models : {0} open, {1} cooling, {2} total" -f $open.Count, $cooling.Count, $models.Count)
    foreach ($m in $models) {
        $left = if ($m.cooldownLeftSec -gt 0) { " cool {0}s" -f $m.cooldownLeftSec } else { '' }
        Write-Host ("  {0,-32} {1,-8}{2}" -f $m.id, $m.state, $left)
    }
}

function Invoke-Probe {
    $probeArgs = @($routerScript, '--probe')
    if ($Json) { $probeArgs += '--json' }
    & node @probeArgs
    exit $LASTEXITCODE
}

switch ($Action) {
    'start' { Start-Router }
    'stop' { Stop-Router }
    'restart' { Stop-Router; Start-Sleep -Seconds 1; Start-Router }
    'status' { Show-Status }
    'probe' { Invoke-Probe }
    'logs' {
        if (-not (Test-Path -LiteralPath $logFile)) {
            Write-Host "no log yet at $logFile"
            return
        }
        Get-Content -LiteralPath $logFile -Tail 40
    }
}
