<#
  ocdash.ps1 - manage the read-only ocdash observability sidecar.

  start | stop | restart | status | log | url | install | uninstall
    start     launch node tools\ocdash.mjs hidden, wait for /dashz
    stop      stop the tracked process (only if its command line is ocdash.mjs)
    restart   stop then start
    status    process + HTTP snapshot summary (exit 0 when serving, 1 otherwise)
    log       tail ocdash.log
    url       print the dashboard URL
    install   register a logon task that starts the sidecar (RunLevel Limited)
    uninstall remove that logon task

  The sidecar only reads /healthz and the wgcf-accounts state files. It never
  rotates, starts, stops, or writes pool state.

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\ocdash.ps1 start
    powershell ... -File tools\ocdash.ps1 status
    powershell ... -File tools\ocdash.ps1 start -Port 8084
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('start', 'stop', 'restart', 'status', 'log', 'url', 'install', 'uninstall')]
    [string]$Action = 'status',
    [int]$Port = 8084
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Script = Join-Path $PSScriptRoot 'ocdash.mjs'
$PidFile = Join-Path $Root 'ocdash.pid'
$LogFile = Join-Path $Root 'ocdash.log'
$TaskName = 'OpenCode Unlimited ocdash'
$Url = "http://127.0.0.1:$Port/dashz"

function Get-NodePath {
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:ProgramFiles 'nodejs\node.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe')
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}

function Get-DashProcess {
    if (-not (Test-Path -LiteralPath $PidFile)) { return $null }
    $raw = ''
    try { $raw = (Get-Content -LiteralPath $PidFile -Raw -ErrorAction Stop).Trim() } catch { return $null }
    $procId = 0
    if (-not [int]::TryParse($raw, [ref]$procId)) { return $null }
    if ($procId -le 0) { return $null }
    $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=$procId") -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    if ($proc.CommandLine -notmatch 'ocdash\.mjs') { return $null }
    return $proc
}

function Test-DashHttp {
    param([int]$TimeoutMs = 2000)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $resp = $req.GetResponse()
        try {
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
            try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
            return [pscustomobject]@{ ok = [int]$resp.StatusCode -eq 200; body = $body }
        } finally { $resp.Dispose() }
    } catch {
        return [pscustomobject]@{ ok = $false; body = $null }
    }
}

function Start-Dash {
    if (-not (Test-Path -LiteralPath $Script)) { Write-Host "missing $Script"; return $false }
    $existing = Get-DashProcess
    if ($existing) {
        Write-Host ("ocdash already running (pid {0})" -f $existing.ProcessId)
        return $true
    }
    $node = Get-NodePath
    if (-not $node) { Write-Host 'node not found on PATH' ; return $false }
    $env:OC_UNLIMITED_ROOT = $Root
    $env:OC_DASH_LOG = $LogFile
    $env:OC_DASH_LISTEN = "127.0.0.1:$Port"
    $proc = Start-Process -FilePath $node -ArgumentList @($Script) -WindowStyle Hidden -PassThru -ErrorAction Stop
    Set-Content -LiteralPath $PidFile -Value ([string]$proc.Id) -Encoding ascii
    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        $probe = Test-DashHttp -TimeoutMs 700
        if ($probe.ok) {
            Write-Host ("ocdash started (pid {0}) -> http://127.0.0.1:{1}/" -f $proc.Id, $Port)
            return $true
        }
        if ($proc.HasExited) { break }
    }
    if ($proc.HasExited) {
        Write-Host ("ocdash exited (code {0}); see {1}" -f $proc.ExitCode, $LogFile)
    } else {
        Write-Host ("ocdash pid {0} running but /dashz not answering yet; see {1}" -f $proc.Id, $LogFile)
    }
    return $false
}

function Stop-Dash {
    $proc = Get-DashProcess
    if (-not $proc) {
        Write-Host 'ocdash not running'
        if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }
        return $true
    }
    try { Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop } catch { }
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 150
        if (-not (Get-Process -Id $proc.ProcessId -ErrorAction SilentlyContinue)) { break }
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Write-Host ("ocdash stopped (pid {0})" -f $proc.ProcessId)
    return $true
}

function Show-Status {
    $proc = Get-DashProcess
    $probe = Test-DashHttp
    $task = Get-DashTask
    $taskText = if ($task) { [string]$task.State } else { 'not installed' }
    if (-not $proc) {
        Write-Host 'ocdash: not running'
        Write-Host ("  logon task: {0}" -f $taskText)
        if ($probe.ok) { Write-Host ("  note: something answers on {0} (untracked process?)" -f $Url) }
        return $false
    }
    Write-Host ("ocdash: running (pid {0})" -f $proc.ProcessId)
    Write-Host ("  url: http://127.0.0.1:{0}/" -f $Port)
    Write-Host ("  logon task: {0}" -f $taskText)
    if (-not $probe.ok) {
        Write-Host '  http: no answer on /dashz'
        return $false
    }
    try {
        $d = $probe.body | ConvertFrom-Json
        $g = $d.gateway; $p = $d.pool; $l = $d.lane; $m = $d.panel
        Write-Host ("  gateway: {0} {1} models {2}/{3}" -f $(if ($g.ready) { 'ready' } else { 'not-ready' }), $g.version, $g.models.exposed, $g.models.total)
        Write-Host ("  pool: {0} clean / {1} target, {2} profiles, debt {3}" -f $p.clean, $p.target, $p.profiles, $p.debt)
        Write-Host ("  lane: {0}; panel: {1}" -f $(if ($l.ok -eq $false) { 'no-data' } elseif ($l.idle) { 'idle' } else { 'busy' }), $(if ($m.published) { if ($m.fresh) { 'live' } else { 'stale' } } else { 'closed' }))
    } catch {
        Write-Host '  http: answered but body was not JSON'
        return $false
    }
    return $true
}

function Get-DashTask {
    try { return (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) } catch { return $null }
}

function Install-DashTask {
    try {
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $ps `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '" start -Port ' + $Port) `
            -WorkingDirectory $Root
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
        try { $trigger.Delay = 'PT30S' } catch {}
        $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Write-Host ("ocdash logon task installed: {0}" -f $TaskName)
        return $true
    } catch {
        Write-Host ('ocdash task install failed: ' + $_.Exception.Message)
        return $false
    }
}

function Uninstall-DashTask {
    try {
        $task = Get-DashTask
        if (-not $task) { Write-Host 'ocdash logon task not present'; return $true }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Write-Host ("ocdash logon task removed: {0}" -f $TaskName)
        return $true
    } catch {
        Write-Host ('ocdash task remove failed: ' + $_.Exception.Message)
        return $false
    }
}

switch ($Action) {
    'start' { if (Start-Dash) { exit 0 } else { exit 1 } }
    'stop' { if (Stop-Dash) { exit 0 } else { exit 1 } }
    'restart' { [void](Stop-Dash); if (Start-Dash) { exit 0 } else { exit 1 } }
    'status' { if (Show-Status) { exit 0 } else { exit 1 } }
    'install' { if (Install-DashTask) { exit 0 } else { exit 1 } }
    'uninstall' { if (Uninstall-DashTask) { exit 0 } else { exit 1 } }
    'log' {
        if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Tail 40 } else { Write-Host "no log at $LogFile" }
        exit 0
    }
    'url' { Write-Host ("http://127.0.0.1:{0}/" -f $Port); exit 0 }
    default { Show-Status | Out-Null; exit 1 }
}
