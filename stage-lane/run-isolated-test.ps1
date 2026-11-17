# Isolated test for Connect-DirectLane (oc2api.ps1) and the two lane buttons (gui).
# No live warp-cli call, no tunnel flip, no route change: clock, sleep, warp-cli,
# curl, wgcf state/tunnel, and the tunnel lock are all stubbed.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File stage-lane\run-isolated-test.ps1
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'oc2api.ps1'
$guiPath = Join-Path $PSScriptRoot 'oc-unlimited-gui.ps1'
foreach ($p in @($scriptPath, $guiPath)) {
    if (-not (Test-Path $p)) { throw "missing staged file: $p" }
}

$results = New-Object System.Collections.ArrayList
function Add-Result([string]$name, [bool]$ok, [string]$detail) {
    [void]$results.Add([pscustomobject]@{ Name = $name; Ok = $ok; Detail = $detail })
}

# ---- parse gates ----
foreach ($p in @($scriptPath, $guiPath)) {
    $t = $null
    $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$t, [ref]$e)
    $name = Split-Path $p -Leaf
    if ($e -and $e.Count -gt 0) {
        Add-Result "$name parses" $false (($e | ForEach-Object { $_.Message }) -join '; ')
    } else {
        Add-Result "$name parses" $true ''
    }
}

# ---- GUI wiring (source level: the form is built at runtime) ----
$gui = [IO.File]::ReadAllText($guiPath)
Add-Result 'gui: both lane buttons wired' `
    (($gui -match "New-Btn 'Connect WARP' 40 598 150 32") -and ($gui -match "Run-Mgr @\('lane-connect', 'warp'\)") -and `
     ($gui -match "New-Btn 'Connect wgcf' 198 598 150 32") -and ($gui -match "Run-Mgr @\('lane-connect', 'wgcf'\)")) ''
Add-Result 'gui: lane-connect runs elevated (admin arm)' `
    ([bool]([regex]::IsMatch($gui, "(?s)function Test-AdminCommand.*?'lane-connect'"))) ''

$usque = [regex]::Match($gui, "UsqueBtn = New-Btn 'Usque Lane' (\d+) (\d+) (\d+) (\d+)")
$unlock = [regex]::Match($gui, "bUnlock = New-Btn 'Unlock Desktop' (\d+) (\d+) (\d+) (\d+)")
if ($usque.Success -and $unlock.Success) {
    $uX = [int]$usque.Groups[1].Value
    $lX = [int]$unlock.Groups[1].Value
    $lR = $lX + [int]$unlock.Groups[3].Value
    $uR = $uX + [int]$usque.Groups[3].Value
    Add-Result 'gui: Unlock Desktop and Usque Lane no longer overlap' (($lR -le $uX) -and ($uR -le 920)) `
        "unlock=$lX..$lR usque=$uX..$uR"
} else {
    Add-Result 'gui: Unlock Desktop and Usque Lane no longer overlap' $false 'buttons not found'
}

# ---- part B: Connect-DirectLane against stubs ----
$env:OC2API_LIBRARY = '1'
. $scriptPath
$env:OC2API_LIBRARY = $null

$global:Clock = [datetime]'2026-11-17T12:00:00'
$global:CliLog = New-Object System.Collections.ArrayList
$global:TraceQueue = New-Object System.Collections.ArrayList
$global:LaneMode = 'wireguard'
$global:LaneActive = 'account_269'
$global:ResumeResult = $true
$global:StatusText = 'Status update: Connected'
$global:LockOk = $true
$global:WgcfTunnelUp = $false

function Get-Date { return $global:Clock }
function Start-Sleep {
    param($Seconds = 1, $Milliseconds)
    if ($Milliseconds) { $global:Clock = $global:Clock.AddMilliseconds([double]$Milliseconds) }
    else { $global:Clock = $global:Clock.AddSeconds([double]$Seconds) }
}
function Write-Info { param([string]$m) [void]$global:CliLog.Add("INFO $m") }
function Write-Ok { param([string]$m) [void]$global:CliLog.Add("OK $m") }
function Write-Warn { param([string]$m) [void]$global:CliLog.Add("WARN $m") }
function Write-Err { param([string]$m) [void]$global:CliLog.Add("ERR $m") }
function Enter-WgcfTunnelLock { param($TimeoutMs, $Label, [switch]$Quiet) return $global:LockOk }
function Exit-WgcfTunnelLock { }

function Get-WgcfActivationMode { return $global:LaneMode }
function Read-WgcfState { return [pscustomobject]@{ active = $global:LaneActive; method = $global:LaneMode } }
function Write-WgcfState { param($Active, $Method) [void]$global:CliLog.Add("STATE '$Active' '$Method'") }
function Test-WgcfTunnelActive { param($Method) return [bool]$global:WgcfTunnelUp }
function Stop-WgcfWireGuardTunnel { [void]$global:CliLog.Add('TUNNEL STOP'); $global:WgcfTunnelUp = $false }
function Wgcf-Resume {
    [void]$global:CliLog.Add('RESUME')
    if ($global:ResumeResult) { $global:WgcfTunnelUp = $true }
    return $global:ResumeResult
}

function Invoke-WarpCliBounded {
    param([string[]]$CliArgs, [int]$TimeoutSec = 8, [string]$Exe, [switch]$RawArgs)
    $joined = ($CliArgs -join ' ')
    [void]$global:CliLog.Add("CLI $joined")
    if ($joined -eq 'settings') { return "(user set)`tMode: WarpProxy on port 40000" }
    if ($joined -eq 'status') { return $global:StatusText }
    return 'OK'
}

function Invoke-CurlTraceBounded {
    param([string[]]$CurlArgs, [string]$Url)
    if ($global:TraceQueue.Count -gt 0) {
        $next = $global:TraceQueue[0]
        [void]$global:TraceQueue.RemoveAt(0)
        return $next
    }
    return ''
}

function Reset-Case([string]$mode, $active, [bool]$tunnelUp) {
    $global:CliLog.Clear()
    $global:TraceQueue.Clear()
    $global:Clock = [datetime]'2026-11-17T12:00:00'
    $global:LaneMode = $mode
    $global:LaneActive = $active
    $global:WgcfTunnelUp = $tunnelUp
    $global:ResumeResult = $true
    $global:StatusText = 'Status update: Connected'
    $global:LockOk = $true
}
function Count-Log([string]$pattern) { return @($global:CliLog | Where-Object { $_ -match $pattern }).Count }

try {
    # 1. wgcf lane refuses when WireGuard is not the activation mode
    Reset-Case 'warp-cli' 'account_269' $false
    $r = Connect-DirectLane -Lane 'wgcf'
    Add-Result 'wgcf lane refuses without WireGuard' ((-not $r) -and ((Count-Log '^RESUME$') -eq 0) -and ((Count-Log 'CLI ') -eq 0)) `
        "ok=$r resume=$(Count-Log '^RESUME$') cli=$(Count-Log 'CLI ')"

    # 2. wgcf lane refuses with no recorded account
    Reset-Case 'wireguard' $null $false
    $r = Connect-DirectLane -Lane 'wgcf'
    Add-Result 'wgcf lane refuses with no recorded account' ((-not $r) -and ((Count-Log '^RESUME$') -eq 0)) "ok=$r resume=$(Count-Log '^RESUME$')"

    # 3. wgcf lane resumes the account and stops there
    Reset-Case 'wireguard' 'account_269' $false
    $r = Connect-DirectLane -Lane 'wgcf'
    Add-Result 'wgcf lane resumes the recorded account' ($r -and ((Count-Log '^RESUME$') -eq 1) -and ((Count-Log 'CLI connect') -eq 0)) `
        "ok=$r resume=$(Count-Log '^RESUME$') connects=$(Count-Log 'CLI connect')"

    # 4. warp lane takes the route back from a live wgcf tunnel, then verifies egress
    Reset-Case 'wireguard' 'account_269' $true
    [void]$global:TraceQueue.Add("ip=2a09:bac5:4fac:16c8::245:be`nwarp=on")
    $r = Connect-DirectLane -Lane 'warp'
    Add-Result 'warp lane tears down a live wgcf tunnel first' `
        ($r -and ((Count-Log 'TUNNEL STOP') -eq 1) -and ((Count-Log "STATE '' 'wireguard'") -eq 1) -and ((Count-Log '^RESUME$') -eq 0)) `
        "ok=$r stop=$(Count-Log 'TUNNEL STOP') state=$(Count-Log 'STATE') resume=$(Count-Log '^RESUME$')"

    # 5. warp lane, connected but the proxy is dead -> exactly one rebind, then success
    Reset-Case 'wireguard' $null $false
    [void]$global:TraceQueue.Add("ip=104.28.194.105`nwarp=off")
    [void]$global:TraceQueue.Add('')
    [void]$global:TraceQueue.Add("ip=2a09:bac5:4fff:1::9`nwarp=on")
    $r = Connect-DirectLane -Lane 'warp'
    Add-Result 'connected-but-dead proxy triggers exactly one rebind' ($r -and ((Count-Log 'CLI disconnect') -eq 1)) `
        "ok=$r disconnects=$(Count-Log 'CLI disconnect')"

    # 6. warp lane that never comes up fails honestly and stays bounded
    Reset-Case 'wireguard' $null $false
    $global:StatusText = 'Status update: Disconnected'
    $r = Connect-DirectLane -Lane 'warp'
    $elapsed = ($global:Clock - [datetime]'2026-11-17T12:00:00').TotalSeconds
    Add-Result 'no connection fails honestly and is bounded' `
        ((-not $r) -and ($elapsed -le 50) -and ((Count-Log 'ERR lane-connect: WARP did not come back') -eq 1)) `
        "ok=$r elapsed=${elapsed}s"

    # 7. busy tunnel lock -> nothing touched
    Reset-Case 'wireguard' $null $false
    $global:LockOk = $false
    $r = Connect-DirectLane -Lane 'warp'
    Add-Result 'a busy tunnel lock refuses before touching anything' ((-not $r) -and ((Count-Log 'CLI ') -eq 0) -and ((Count-Log 'TUNNEL STOP') -eq 0)) `
        "ok=$r cli=$(Count-Log 'CLI ')"

    # 8. wgcf lane, resume fails -> falls back to the WARP lane and verifies it
    Reset-Case 'wireguard' 'account_269' $false
    $global:ResumeResult = $false
    [void]$global:TraceQueue.Add("ip=2a09:bac5:4fac:16c8::245:be`nwarp=on")
    $r = Connect-DirectLane -Lane 'wgcf'
    Add-Result 'failed wgcf resume falls back to WARP' ($r -and ((Count-Log '^RESUME$') -eq 1) -and ((Count-Log 'OK lane-connect: system WARP') -eq 1)) `
        "ok=$r resume=$(Count-Log '^RESUME$') okLines=$(Count-Log 'OK lane-connect: system WARP') trace=1"
} finally {
    $global:LockOk = $true
}

# ---- report ----
foreach ($r in $results) {
    $tag = if ($r.Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("  {0}  {1}  ({2})" -f $tag, $r.Name, $r.Detail)
}
$fails = @($results | Where-Object { -not $_.Ok }).Count
Write-Host ("{0}/{1} passed" -f ($results.Count - $fails), $results.Count)
if ($fails -gt 0) { exit 1 }
exit 0
