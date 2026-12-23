<#
  health-audit.ps1 - read-only consistency/health audit for oc-unlimited.

  Unlike `oc2api.ps1 doctor` (which checks the toolkit's own wiring), this audits
  the *live pool + scheduler invariants*: debt vs clean vs profiles, stale locks
  and markers, burn storms, refill reconciliation, scheduled tasks, gateway.

  It never starts, stops, rotates, or writes anything. Safe to run any time.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\health-audit.ps1
    powershell ... -File tools\health-audit.ps1 -Json
    powershell ... -File tools\health-audit.ps1 -StaleLockMin 5 -BurnStormN 6 -BurnWindowMin 10

  Exit: 0 when no FAIL, 1 when any FAIL (WARN/INFO do not fail - same contract as doctor).
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$Json,
    [int]$StaleLockMin = 8,
    [int]$DebtWarn = 1,
    [int]$BurnStormN = 12,
    [int]$BurnWindowMin = 10,
    [int]$DashPort = 8083
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$acctDir = Join-Path $Root 'wgcf-accounts'
$freshSec = 900
# Keep in sync with oc2api.ps1 InventoryTarget/InventoryLowWater (1:1 policy).
$targetClean = 1
$lowWater = 0
$ceiling = 50
$keep = @('account_175', 'account_168')
$useTtlSec = 180
$now = [DateTimeOffset]::Now.ToUnixTimeSeconds()

$results = New-Object System.Collections.ArrayList

function Add-Result {
    param([string]$Check, [string]$Status, [string]$Detail, [string]$Next = '')
    [void]$results.Add([pscustomobject]@{ check = $Check; status = $Status; detail = $Detail; next = $Next })
}

function Read-JsonFile {
    param([string]$Path)
    try { if (Test-Path -LiteralPath $Path) { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json) } } catch { }
    return $null
}

function Get-HttpJson {
    param([string]$Url, [int]$TimeoutMs = 3000)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $resp = $null
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            $resp = $_.Exception.Response
            if (-not $resp) { throw }
        }
        try {
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
            try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $resp.Dispose() }
        return ($text | ConvertFrom-Json)
    } catch { return $null }
}

function Get-CleanCount {
    param([string]$Dir, [string]$Active, [double]$FreshSec)
    $path = Join-Path $Dir 'attempts.log'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $epoch = @{}
    foreach ($ed in @(Get-ChildItem $Dir -Directory -ErrorAction SilentlyContinue)) {
        if ($ed.Name -notmatch '^account_\d+$') { continue }
        $ef = Join-Path $ed.FullName 'wgcf-account.toml'
        if (-not (Test-Path -LiteralPath $ef)) { $ef = Join-Path $ed.FullName 'wgcf-profile.conf' }
        if (-not (Test-Path -LiteralPath $ef)) { continue }
        try { $epoch[$ed.Name] = ([DateTimeOffset](Get-Item -LiteralPath $ef).LastWriteTimeUtc).ToUnixTimeSeconds() } catch { }
    }
    $latest = @{}
    foreach ($ln in Get-Content -LiteralPath $path -ErrorAction SilentlyContinue) {
        $p = $ln -split "`t"
        if ($p.Count -lt 3) { continue }
        if (-not $epoch.ContainsKey($p[1])) { continue }
        $ts = [int64]0
        if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
        if ($ts -lt [int64]$epoch[$p[1]]) { continue }
        $prev = $latest[$p[1]]
        if ($null -eq $prev -or $ts -gt [int64]$prev.Ts) { $latest[$p[1]] = @{ Ts = $ts; Code = $p[2] } }
    }
    $n = 0
    foreach ($k in $latest.Keys) {
        if ($k -eq $Active) { continue }
        if ($keep -contains $k) { continue }
        $v = $latest[$k]
        if ($v.Code -eq '200' -and (($now - [int64]$v.Ts) -le $FreshSec)) { $n++ }
    }
    return $n
}

function Test-MutexHeld {
    param([string]$Name)
    $m = $null
    try {
        $m = [System.Threading.Mutex]::OpenExisting($Name)
        $got = $m.WaitOne(0)
        if ($got) { try { $m.ReleaseMutex() } catch { } ; return $false }
        return $true
    } catch [System.Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch {
        return $null
    } finally {
        if ($m) { try { $m.Dispose() } catch { } }
    }
}

# --- gateway ---------------------------------------------------------------
$health = Get-HttpJson 'http://127.0.0.1:8090/healthz' 3000
if ($health) {
    if ($health.ready) {
        Add-Result 'gateway' 'PASS' ("ready {0}; models {1}/{2}; proxies {3}/{4}" -f $health.version, $health.models.exposed, $health.models.total, $health.proxies.healthy, $health.proxies.total) ''
    } else {
        Add-Result 'gateway' 'FAIL' 'reachable but not ready (exits exhausted?)' 'restart gateway or wait for rotation'
    }
    if (-not $health.warp) {
        Add-Result 'gateway.warp' 'INFO' 'WARP pool disabled - wgcf tunnel is the live egress' 'expected for warp.enabled=false'
    }
    if ($health.proxies -and [int]$health.proxies.total -gt 0 -and [int]$health.proxies.healthy -lt [int]$health.proxies.total) {
        Add-Result 'gateway.proxies' 'WARN' ("{0}/{1} proxies healthy" -f $health.proxies.healthy, $health.proxies.total) 'check upstream / rotate'
    }
} else {
    Add-Result 'gateway' 'FAIL' 'healthz unreachable (127.0.0.1:8090)' 'start the gateway / panel'
}

# --- wgcf pool -------------------------------------------------------------
$state = Read-JsonFile (Join-Path $acctDir 'state.json')
$active = if ($state -and $state.active) { [string]$state.active } else { '' }
Add-Result 'pool.active' 'INFO' ($(if ($active) { $active } else { '(none)' })) ''

$profiles = 0
$excluded = @()
if ($active) { $excluded += $active }
$excluded += $keep
$excludedPresent = 0
foreach ($ed in @(Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue)) {
    if ($ed.Name -notmatch '^account_\d+$') { continue }
    $toml = Join-Path $ed.FullName 'wgcf-account.toml'
    $conf = Join-Path $ed.FullName 'wgcf-profile.conf'
    if (-not (Test-Path -LiteralPath $toml) -and -not (Test-Path -LiteralPath $conf)) { continue }
    $profiles++
    if ($excluded -contains $ed.Name) { $excludedPresent++ }
}
$clean = Get-CleanCount -Dir $acctDir -Active $active -FreshSec $freshSec

$debt = 0
$dj = Read-JsonFile (Join-Path $acctDir 'refill-debt.json')
if ($dj -and $null -ne $dj.debt) { $debt = [int64]$dj.debt }

# A thin clean set is only a fault when autoscale is free to act. The scheduler
# defers every refill/rotation while the lane has work in flight (a flip would
# cut a live request), so a busy lane explains a sub-low-water clean set; a FAIL
# there would cry wolf during ordinary agent load.
$laneBusy = $false
$ls = Read-JsonFile (Join-Path $acctDir 'lane-state.json')
if ($ls -and $ls.ok -and $null -ne $ls.ts) {
    $tsFresh = (($now - [int64]$ls.ts) -le 30)
    $inflight = ([int]$ls.requests -gt 0) -or ([int]$ls.streams -gt 0)
    $laneBusy = ($tsFresh -and $inflight)
}

Add-Result 'pool.profiles' 'INFO' ("{0} profiles (ceiling {1})" -f $profiles, $ceiling) ''
if ($clean -ge $targetClean) {
    Add-Result 'pool.clean' 'PASS' ("{0} fresh-clean / target {1} (low water {2})" -f $clean, $targetClean, $lowWater) ''
} elseif ($laneBusy) {
    Add-Result 'pool.clean' 'WARN' ("{0} fresh-clean / target {1} (low water {2}); lane busy" -f $clean, $targetClean, $lowWater) 'autoscale deferred while a request is in flight - refill resumes when idle'
} elseif ($clean -ge $lowWater) {
    Add-Result 'pool.clean' 'WARN' ("{0} fresh-clean / target {1} (low water {2})" -f $clean, $targetClean, $lowWater) 'autoscale will refill toward target'
} else {
    Add-Result 'pool.clean' 'FAIL' ("{0} fresh-clean / target {1} (low water {2}); lane idle" -f $clean, $targetClean, $lowWater) 'autoscale will refill toward target'
}

if ($debt -gt 0) {
    $st = if ($debt -ge 2 * $ceiling) { 'FAIL' } elseif ($debt -ge $DebtWarn) { 'WARN' } else { 'PASS' }
    Add-Result 'pool.debt' $st ("{0} replacement(s) owed" -f $debt) 'settled by the next idle autoscale/rotation (batches of 5)'
} else {
    Add-Result 'pool.debt' 'PASS' '0 owed' ''
}

if ($profiles -ge $ceiling) {
    Add-Result 'pool.ceiling' 'WARN' ("pool at ceiling ({0}) - refill held" -f $ceiling) 'reap dead accounts or raise InventoryMax'
}

# reconciliation: clean is below target, debt is 0, but there are untested profiles
# (profiles - clean - active - pinned). Untested work is fine; flag only if many idle.
$untested = [Math]::Max(0, $profiles - $clean - $excludedPresent)
if ($clean -lt $targetClean -and $debt -le 0 -and $untested -ge 5) {
    Add-Result 'pool.reconcile' 'WARN' ("{0} untested/stale profiles, clean {1}, debt 0" -f $untested, $clean) 'run oc2api.ps1 wgcf-audit (or wgcf-inventory) to classify'
} else {
    Add-Result 'pool.reconcile' 'PASS' ("untested/stale ~{0}" -f $untested) ''
}

# --- markers & locks -------------------------------------------------------
$useReq = Join-Path $acctDir 'use-requested'
if (Test-Path -LiteralPath $useReq) {
    $ts = [int64]0
    try { [void][int64]::TryParse((Get-Content -LiteralPath $useReq -Raw).Trim(), [ref]$ts) } catch { }
    $age = if ($ts -gt 0) { $now - $ts } else { -1 }
    if ($age -ge 0 -and $age -lt $useTtlSec) {
        Add-Result 'marker.use' 'INFO' ("forced pick pending ({0}s old, TTL {1}s)" -f $age, $useTtlSec) 'refill yields until it lands'
    } else {
        # Stale means older than the TTL, which is harmless: refill only yields
        # while the marker is fresh, so a leftover never blocks anything.
        Add-Result 'marker.use' 'INFO' ($(if ($age -ge 0) { "stale use-requested marker ({0}m old, TTL {1}s) - ignored" -f [int]($age / 60), $useTtlSec } else { 'use-requested marker unparseable - ignored' })) 'delete the file to silence'
    }
} else {
    Add-Result 'marker.use' 'PASS' 'no pending pick marker' ''
}

$ownerFile = Join-Path $acctDir 'tunnel-lock.owner'
$mutexHeld = Test-MutexHeld 'Local\OCUnlimitedWgcfTunnel'
$ownerAgeMin = $null
$lbl = '?'
$who = '?'
if (Test-Path -LiteralPath $ownerFile) {
    try {
        $mt = (Get-Item -LiteralPath $ownerFile).LastWriteTime
        $ownerAgeMin = [math]::Round(((Get-Date) - $mt).TotalMinutes, 1)
        $o = Read-JsonFile $ownerFile
        $lbl = if ($o -and $o.label) { [string]$o.label } else { '?' }
        $who = if ($o -and $o.pid) { [string]$o.pid } else { '?' }
    } catch { $lbl = '?'; $who = '?' }
}
if ($mutexHeld -eq $true) {
    $st = if ($ownerAgeMin -ne $null -and $ownerAgeMin -gt $StaleLockMin) { 'WARN' } else { 'PASS' }
    Add-Result 'lock.tunnel' $st ("held by {0} (pid {1}) for {2}m" -f $lbl, $who, $ownerAgeMin) $(if ($st -eq 'WARN') { 'long-held lock - check for a stuck rotation/sweep' } else { '' })
} elseif ($mutexHeld -eq $false) {
    if ($ownerAgeMin -ne $null) {
        Add-Result 'lock.tunnel' 'INFO' ("free (leftover owner file, {0}m old - ignored)" -f $ownerAgeMin) ''
    } else {
        Add-Result 'lock.tunnel' 'PASS' 'free' ''
    }
} else {
    Add-Result 'lock.tunnel' 'INFO' 'mutex state unknown' ''
}

# --- burn storm / rotation churn ------------------------------------------
$attemptLog = Join-Path $acctDir 'attempts.log'
$burnsRecent = 0
$lastAttemptAgeMin = $null
if (Test-Path -LiteralPath $attemptLog) {
    try { $lastAttemptAgeMin = [math]::Round(((Get-Date) - (Get-Item -LiteralPath $attemptLog).LastWriteTime).TotalMinutes, 1) } catch { }
    $burnEpoch = @{}
    foreach ($ed in @(Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue)) {
        if ($ed.Name -notmatch '^account_\d+$') { continue }
        $ef = Join-Path $ed.FullName 'wgcf-account.toml'
        if (-not (Test-Path -LiteralPath $ef)) { $ef = Join-Path $ed.FullName 'wgcf-profile.conf' }
        if (-not (Test-Path -LiteralPath $ef)) { continue }
        try { $burnEpoch[$ed.Name] = ([DateTimeOffset](Get-Item -LiteralPath $ef).LastWriteTimeUtc).ToUnixTimeSeconds() } catch { }
    }
    $cut = $now - ($BurnWindowMin * 60)
    foreach ($ln in Get-Content -LiteralPath $attemptLog -ErrorAction SilentlyContinue) {
        $p = $ln -split "`t"
        if ($p.Count -lt 3) { continue }
        if (-not $burnEpoch.ContainsKey($p[1])) { continue }
        $ts = [int64]0
        if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
        if ($ts -lt [int64]$burnEpoch[$p[1]]) { continue }
        if ($ts -gt $cut -and $p[2] -eq '429') { $burnsRecent++ }
    }
}
if ($burnsRecent -ge $BurnStormN) {
    Add-Result 'pool.burns' 'WARN' ("{0} 429s in the last {1}m" -f $burnsRecent, $BurnWindowMin) 'normal during heavy use; refill handles it'
} else {
    Add-Result 'pool.burns' 'PASS' ("{0} 429(s) in the last {1}m" -f $burnsRecent, $BurnWindowMin) ''
}
Add-Result 'pool.activity' 'INFO' ($(if ($lastAttemptAgeMin -ne $null) { "last probe {0}m ago" -f $lastAttemptAgeMin } else { 'no attempts.log' })) ''

# recent NET (dark peer, not burn) from rotation.log
$rotLog = Join-Path $acctDir 'rotation.log'
if (Test-Path -LiteralPath $rotLog) {
    $recentNet = 0
    foreach ($ln in (Get-Content -LiteralPath $rotLog -Tail 20 -ErrorAction SilentlyContinue)) {
        $p = $ln -split "`t"
        $ts = [int64]0
        if ($p.Count -ge 2 -and [int64]::TryParse($p[0], [ref]$ts) -and ($now - $ts) -lt ($BurnWindowMin * 60) -and $ln -match 'no-handshake|rx=0') { $recentNet++ }
    }
    if ($recentNet -ge 3) { Add-Result 'pool.net' 'WARN' ("{0} NET results in the last {1}m" -f $recentNet, $BurnWindowMin) 'probe path may be down; rotation retries ports' }
    else { Add-Result 'pool.net' 'PASS' 'no recent NET storm' '' }
}

# scan cursor sanity
$scan = Read-JsonFile (Join-Path $acctDir 'scan.json')
if ($scan) {
    Add-Result 'pool.cursor' 'INFO' ("next {0} / top {1} / pass {2}" -f $scan.next, $scan.top, $scan.pass) ''
}

# --- driver (panel/autoscale) ---------------------------------------------
$panel = $null
try {
    $panel = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'oc-unlimited-gui\.ps1' } | Select-Object -First 1
} catch { }
if ($panel) {
    Add-Result 'driver.panel' 'PASS' ("panel running (pid {0})" -f $panel.ProcessId) ''
} else {
    if ($debt -gt 0 -or $clean -lt $lowWater) {
        Add-Result 'driver.panel' 'WARN' 'panel not running - no autoscale to settle the pool' 'start the panel or run: oc2api.ps1 autoscale'
    } else {
        Add-Result 'driver.panel' 'INFO' 'panel not running (pool healthy)' ''
    }
}

# --- observability sidecar ------------------------------------------------
$dash = Get-HttpJson ('http://127.0.0.1:' + $DashPort + '/dashz') 900
if ($dash) {
    Add-Result 'sidecar.dash' 'PASS' ("ocdash live (clean {0}/{1}, debt {2})" -f $dash.pool.clean, $dash.pool.target, $dash.pool.debt) ''
} else {
    Add-Result 'sidecar.dash' 'INFO' 'ocdash not running (optional; TUI footer falls back to gateway only)' 'start with: tools\ocdash.ps1 start'
}

# --- scheduled tasks -------------------------------------------------------
foreach ($t in @(
    @{ Name = 'OpenCode Unlimited'; Optional = $false },
    @{ Name = 'OpenCode Unlimited Self-Test'; Optional = $true },
    @{ Name = 'MemOptimize-Trim'; Optional = $true }
)) {
    try {
        $task = Get-ScheduledTask -TaskName $t.Name -ErrorAction SilentlyContinue
        if (-not $task) {
            if (-not $t.Optional) { Add-Result ("task." + $t.Name) 'WARN' 'not registered' 're-register via the panel / installer' }
            continue
        }
        $info = Get-ScheduledTaskInfo -TaskName $t.Name -TaskPath $task.TaskPath -ErrorAction SilentlyContinue
        $res = if ($info) { $info.LastTaskResult } else { $null }
        $st = if ($task.State -eq 'Disabled') { 'WARN' } elseif ($null -ne $res -and [int]$res -ne 0 -and [int]$res -ne 267011) { 'FAIL' } else { 'PASS' }
        $det = "{0}; last result {1}" -f $task.State, $res
        if ($info -and $info.NextRunTime) { $det += ("; next {0}" -f $info.NextRunTime) }
        Add-Result ("task." + $t.Name) $st $det ''
    } catch {
        Add-Result ("task." + $t.Name) 'INFO' 'could not read task' ''
    }
}

# --- output ----------------------------------------------------------------
$fails = @($results | Where-Object { $_.status -eq 'FAIL' }).Count
$warns = @($results | Where-Object { $_.status -eq 'WARN' }).Count
$passes = @($results | Where-Object { $_.status -eq 'PASS' }).Count

if ($Json) {
    [pscustomobject]@{
        generated = (Get-Date).ToString('o')
        root      = $Root
        fail      = $fails
        warn      = $warns
        pass      = $passes
        results   = $results
    } | ConvertTo-Json -Depth 6
    if ($fails -gt 0) { exit 1 } else { exit 0 }
}

$color = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'DarkGray' }
Write-Host ""
Write-Host "== oc-unlimited health audit ==" -ForegroundColor Cyan
Write-Host ("root: {0}   {1}" -f $Root, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor DarkGray
Write-Host ""
foreach ($r in $results) {
    $c = $color[$r.status]
    if (-not $c) { $c = 'Gray' }
    Write-Host ("[{0,-4}] {1,-16} {2}" -f $r.status, $r.check, $r.detail) -ForegroundColor $c
    if ($r.next) { Write-Host ("       {0}" -f $r.next) -ForegroundColor DarkGray }
}
Write-Host ""
Write-Host ("summary: {0} pass, {1} warn, {2} fail" -f $passes, $warns, $fails) -ForegroundColor $(if ($fails -gt 0) { 'Red' } elseif ($warns -gt 0) { 'Yellow' } else { 'Green' })
if ($fails -gt 0) { exit 1 } else { exit 0 }
