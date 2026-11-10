<#
  settle-debt.ps1 - read-only waiter: watch the wgcf pool until the refill debt
  is paid and the clean set is back at target, then report how long it took.

  Use after a burn/rotation when you want to confirm the ledger really settled
  (debt 0) instead of assuming it did. This only reads state; it never rotates,
  registers, or deletes anything.

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\settle-debt.ps1
    powershell ... -File tools\settle-debt.ps1 -TimeoutMin 20 -IntervalSec 10
    powershell ... -File tools\settle-debt.ps1 -Json

  Exit: 0 settled, 1 timed out, 2 bad root.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [int]$Target = 5,
    [int]$TimeoutMin = 10,
    [int]$IntervalSec = 15,
    [switch]$Json,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$acctDir = Join-Path $Root 'wgcf-accounts'
if (-not (Test-Path -LiteralPath $acctDir)) {
    if ($Json) { [pscustomobject]@{ settled = $false; error = 'wgcf-accounts not found' } | ConvertTo-Json }
    else { Write-Host "no wgcf-accounts under $Root" }
    exit 2
}

$freshSec = 900
if ($Target -lt 0) { $Target = 0 }
$now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
$keep = @('account_175', 'account_168')

function Read-JsonFile {
    param([string]$Path)
    try { if (Test-Path -LiteralPath $Path) { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json) } } catch { }
    return $null
}

function Get-PoolSnapshot {
    $nowSec = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $state = Read-JsonFile (Join-Path $acctDir 'state.json')
    $active = if ($state -and $state.active) { [string]$state.active } else { '' }
    $debtFile = Read-JsonFile (Join-Path $acctDir 'refill-debt.json')
    $debt = if ($debtFile -and $null -ne $debtFile.debt) { [int64]$debtFile.debt } else { 0 }

    $epoch = @{}
    $profiles = 0
    foreach ($ed in @(Get-ChildItem $acctDir -Directory -ErrorAction SilentlyContinue)) {
        if ($ed.Name -notmatch '^account_\d+$') { continue }
        $ef = Join-Path $ed.FullName 'wgcf-account.toml'
        if (-not (Test-Path -LiteralPath $ef)) { $ef = Join-Path $ed.FullName 'wgcf-profile.conf' }
        if (-not (Test-Path -LiteralPath $ef)) { continue }
        $profiles++
        try { $epoch[$ed.Name] = ([DateTimeOffset](Get-Item -LiteralPath $ef).LastWriteTimeUtc).ToUnixTimeSeconds() } catch { }
    }

    $latest = @{}
    $attempts = Join-Path $acctDir 'attempts.log'
    if (Test-Path -LiteralPath $attempts) {
        foreach ($ln in Get-Content -LiteralPath $attempts -ErrorAction SilentlyContinue) {
            $p = $ln -split "`t"
            if ($p.Count -lt 3) { continue }
            if (-not $epoch.ContainsKey($p[1])) { continue }
            $ts = [int64]0
            if (-not [int64]::TryParse($p[0], [ref]$ts)) { continue }
            if ($ts -lt [int64]$epoch[$p[1]]) { continue }
            $prev = $latest[$p[1]]
            if ($null -eq $prev -or $ts -gt [int64]$prev.Ts) { $latest[$p[1]] = @{ Ts = $ts; Code = $p[2] } }
        }
    }

    $clean = 0
    foreach ($k in $latest.Keys) {
        if ($k -eq $active -or ($keep -contains $k)) { continue }
        $v = $latest[$k]
        if ($v.Code -eq '200' -and (($nowSec - [int64]$v.Ts) -le $freshSec)) { $clean++ }
    }

    return [pscustomobject]@{
        at       = $nowSec
        active   = $active
        clean    = $clean
        profiles = $profiles
        debt     = $debt
    }
}

$started = Get-Date
$interval = [Math]::Max(1, $IntervalSec) * 1000
$deadline = $started.AddMinutes([Math]::Max(0, $TimeoutMin))
$polls = 0
$last = $null

while ($true) {
    $last = Get-PoolSnapshot
    $polls++
    $settled = ($last.debt -le 0 -and $last.clean -ge $Target)
    if (-not $Quiet -and -not $Json) {
        Write-Host ("[{0}] clean {1}/{2} | debt {3} | profiles {4} | active {5}" -f (Get-Date -Format 'HH:mm:ss'), $last.clean, $Target, $last.debt, $last.profiles, $(if ($last.active) { $last.active } else { '-' }))
    }
    if ($settled) { break }
    if ((Get-Date) -ge $deadline) { break }
    Start-Sleep -Milliseconds $interval
}

$elapsed = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
$settledFinal = ($last.debt -le 0 -and $last.clean -ge $Target)
$summary = [pscustomobject]@{
    settled    = $settledFinal
    elapsedSec = $elapsed
    polls      = $polls
    clean      = $last.clean
    target     = $Target
    debt       = $last.debt
    profiles   = $last.profiles
    active     = $last.active
}

if ($Json) {
    $summary | ConvertTo-Json -Depth 4
} elseif ($settledFinal) {
    Write-Host ("settled: debt 0, clean {0}/{1} after {2}s ({3} polls)" -f $last.clean, $Target, $elapsed, $polls) -ForegroundColor Green
} else {
    Write-Host ("not settled after {0}s: clean {1}/{2}, debt {3}" -f $elapsed, $last.clean, $Target, $last.debt) -ForegroundColor Yellow
}
if ($settledFinal) { exit 0 } else { exit 1 }
