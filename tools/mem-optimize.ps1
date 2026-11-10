<#
  mem-optimize.ps1 - system-wide RAM / commit optimizer for Windows 11
  Modes:
    -Report            (default) read-only snapshot: RAM, commit, compression, pagefile, top consumers
    -Trim              trim working sets of large processes (does not kill anything)
    -Install           register scheduled task to trim on an interval
    -Uninstall         remove that scheduled task
    -EnableCompression turn on Windows memory compression (admin)
    -AutoPagefile      switch pagefile to system-managed (admin)
    -SelfTest          spawn a dummy process, trim it, prove WS drops, clean up
#>
[CmdletBinding(DefaultParameterSetName = 'Report')]
param(
    [Parameter(ParameterSetName = 'Report')] [switch]$Report,
    [Parameter(ParameterSetName = 'Trim')]   [switch]$Trim,
    [Parameter(ParameterSetName = 'Trim')]   [int]$MinMB = 100,
    [Parameter(ParameterSetName = 'Trim')]   [int]$ThrottleMs = 40,
    [Parameter(ParameterSetName = 'Trim')]   [switch]$Quiet,
    [Parameter(ParameterSetName = 'Install')][switch]$Install,
    [Parameter(ParameterSetName = 'Install')][int]$IntervalMinutes = 20,
    [Parameter(ParameterSetName = 'Uninstall')][switch]$Uninstall,
    [switch]$EnableCompression,
    [switch]$AutoPagefile,
    [switch]$Force,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$TaskName = 'MemOptimize-Trim'
$LogDir   = Join-Path $env:ProgramData 'MemOptimize'
$LogPath  = Join-Path $LogDir 'trim.log'

$Deny = @(
    'idle','system','registry','memory compression','secure system','smss','csrss',
    'wininit','winlogon','services','lsass','lsaiso','dwm','fontdrvhost','sihost',
    'audiodg','wudfhost','spoolsv','trustedinstaller','msmpeng','securityhealthservice'
)

$GameProcesses = @(
    'steam','steamwebhelper','cs2','valorant','leagueoflegends','leagueclient',
    'gta5','rdr2','fortniteclient-win64-shipping','r5apex','robloxplayerbeta',
    'rocketleague','minecraft.windows','javaw','escapefromtarkov','dayz','rustclient',
    'phasmophobia','destiny2','cod','codmw','overwatch','wow','diablo iv',
    'eafc24','fifa23','nba2k24','genshinimpact','starrail'
)

if (-not ('MemNative' -as [type])) {
    $src = @'
using System;
using System.Runtime.InteropServices;
public static class MemNative {
    [DllImport("psapi.dll", SetLastError=true)] public static extern bool EmptyWorkingSet(IntPtr hProcess);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern bool CloseHandle(IntPtr h);
    [DllImport("shell32.dll")] public static extern int SHQueryUserNotificationState(out int state);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out int pid);
    [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
    [DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO info);
}
public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
'@
    Add-Type -TypeDefinition $src
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-AvailMB {
    [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1KB)
}

function Get-Snapshot {
    $os   = Get-CimInstance Win32_OperatingSystem
    $cs   = Get-CimInstance Win32_ComputerSystem
    $pf   = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
    $mma  = Get-MMAgent -ErrorAction SilentlyContinue
    [pscustomobject]@{
        TotalGB       = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        FreeGB        = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
        UsedGB        = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
        CommitGB      = [math]::Round(($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / 1MB, 2)
        CommitLimitGB = [math]::Round($os.TotalVirtualMemorySize / 1MB, 2)
        Compression   = if ($mma) { $mma.MemoryCompression } else { $null }
        PagefileAuto  = $cs.AutomaticManagedPagefile
        PagefileMB    = if ($pf) { ($pf | Measure-Object AllocatedBaseSize -Sum).Sum } else { 0 }
        PagefileUsedMB= if ($pf) { ($pf | Measure-Object CurrentUsage -Sum).Sum } else { 0 }
    }
}

function Test-DisplayBusy {
    param([string[]]$GameProcess)
    $state = 0
    try { [void][MemNative]::SHQueryUserNotificationState([ref]$state) } catch { }
    if ($state -eq 2) { return 'shell-busy' }
    if ($state -eq 3) { return 'd3d-fullscreen' }
    if ($state -eq 4) { return 'presentation-mode' }
    $hwnd = [MemNative]::GetForegroundWindow()
    if ($hwnd -ne [IntPtr]::Zero) {
        $mi = [Activator]::CreateInstance([MONITORINFO])
        $mi.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MONITORINFO])
        $mon = [MemNative]::MonitorFromWindow($hwnd, 2)
        $r = [Activator]::CreateInstance([RECT])
        if ($mon -ne [IntPtr]::Zero -and [MemNative]::GetMonitorInfo($mon, [ref]$mi) -and [MemNative]::GetWindowRect($hwnd, [ref]$r)) {
            $style = [MemNative]::GetWindowLong($hwnd, -16)
            $noCaption = (($style -band 0x00C00000) -eq 0)
            $covers = ($r.Left -le $mi.rcMonitor.Left) -and ($r.Top -le $mi.rcMonitor.Top) -and
                      ($r.Right -ge $mi.rcMonitor.Right) -and ($r.Bottom -ge $mi.rcMonitor.Bottom)
            if ($covers -and $noCaption) { return 'foreground-fullscreen' }
        }
    }
    if ($GameProcess) {
        $fgPid = 0
        try {
            $fg = [MemNative]::GetForegroundWindow()
            [void][MemNative]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        } catch { }
        if ($fgPid -gt 0) {
            $p = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
            if ($p -and ($GameProcess -contains $p.Name)) { return "game-process:$($p.Name)" }
        }
    }
    return $null
}

function Write-Report {
    $s = Get-Snapshot
    Write-Host "== Memory snapshot ==" -ForegroundColor Cyan
    "RAM          : {0} GB used / {1} GB total ({2} GB free)" -f $s.UsedGB, $s.TotalGB, $s.FreeGB
    "Commit       : {0} GB / {1} GB limit" -f $s.CommitGB, $s.CommitLimitGB
    "Compression  : {0}" -f $s.Compression
    "Pagefile     : {0} MB allocated, {1} MB used, auto-managed={2}" -f $s.PagefileMB, $s.PagefileUsedMB, $s.PagefileAuto
    ""
    Write-Host "== Top processes by working set ==" -ForegroundColor Cyan
    Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 15 `
        Id, Name, @{N='WS_MB';E={[math]::Round($_.WorkingSet64/1MB,0)}}, @{N='Private_MB';E={[math]::Round($_.PrivateMemorySize64/1MB,0)}} |
        Format-Table -AutoSize
    $totalWS = (Get-Process | Measure-Object WorkingSet64 -Sum).Sum
    "Sum working set of all processes: {0} MB" -f [math]::Round($totalWS/1MB,0)
}

function Invoke-Trim {
    param([int]$MinMB = 100, [int]$ThrottleMs = 40, [switch]$Quiet, [switch]$Force)

    $before    = Get-AvailMB
    if (-not $Force) {
        $busy = Test-DisplayBusy -GameProcess $GameProcesses
        if ($busy) {
            if (-not $Quiet) { Write-Host "Skipped: display busy ($busy) - gaming/fullscreen/busy app, not trimming." -ForegroundColor Yellow }
            try {
                if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
                "{0}  skipped busy={1} avail={2}MB" -f (Get-Date -Format 's'), $busy, $before | Add-Content -Path $LogPath -Encoding UTF8
            } catch { }
            return [pscustomobject]@{ Trimmed = 0; Skipped = $busy; AvailBefore = $before; AvailAfter = $before; DeltaMB = 0; FreedMB = 0 }
        }
    }
    $me        = $PID
    $parentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=$me").ParentProcessId

    $targets = Get-Process | Where-Object {
        $_.Id -ne 0 -and $_.Id -ne 4 -and $_.Id -ne $me -and $_.Id -ne $parentPid -and
        $Deny -notcontains $_.Name.ToLower() -and
        $_.WorkingSet64 -ge ($MinMB * 1MB)
    } | Sort-Object WorkingSet64 -Descending

    $trimmed = 0; $freedBytes = 0
    foreach ($p in $targets) {
        $ws0 = $p.WorkingSet64
        $h = [IntPtr]::Zero
        try {
            $h = [MemNative]::OpenProcess((0x0100 -bor 0x0400), $false, $p.Id)
            if ($h -ne [IntPtr]::Zero) {
                if ([MemNative]::EmptyWorkingSet($h)) {
                    Start-Sleep -Milliseconds 15
                    try { $p.Refresh(); $ws1 = $p.WorkingSet64; $freedBytes += [math]::Max(0, $ws0 - $ws1) } catch { }
                    $trimmed++
                }
            }
        } catch { }
        finally { if ($h -ne [IntPtr]::Zero) { [void][MemNative]::CloseHandle($h) } }
        if ($ThrottleMs -gt 0) { Start-Sleep -Milliseconds $ThrottleMs }
    }

    Start-Sleep -Milliseconds 200
    $after = Get-AvailMB
    $delta = $after - $before

    if (-not $Quiet) {
        Write-Host ("Trimmed {0} process(es) >= {1} MB; avail RAM {2} MB -> {3} MB ({4:+0;-0;0} MB)" -f `
            $trimmed, $MinMB, $before, $after, $delta) -ForegroundColor Green
    }
    try {
        if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
        "{0}  trimmed={1} minMB={2} avail={3}MB delta={4:+0;-0;0}MB" -f (Get-Date -Format 's'), $trimmed, $MinMB, $after, $delta |
            Add-Content -Path $LogPath -Encoding UTF8
    } catch { }
    return [pscustomobject]@{ Trimmed = $trimmed; AvailBefore = $before; AvailAfter = $after; DeltaMB = $delta; FreedMB = [math]::Round($freedBytes/1MB,0) }
}

function Install-TrimTask {
    param([int]$IntervalMinutes = 20)
    if (-not (Test-Admin)) { throw 'Install needs an elevated shell (right-click PowerShell -> Run as administrator).' }
    $self = (Resolve-Path $PSCommandPath).Path
    $arg  = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$self`" -Trim -Quiet -MinMB 100"
    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
    $who = "{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME
    $principal = New-ScheduledTaskPrincipal -UserId $who -RunLevel Highest -LogonType Interactive
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $set -Principal $principal -Force | Out-Null
    Write-Host "Registered scheduled task '$TaskName' every $IntervalMinutes min (interactive: $who, elevated)." -ForegroundColor Green
    Get-ScheduledTask -TaskName $TaskName | Select-Object TaskName, State | Format-Table -AutoSize
}

function Uninstall-TrimTask {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { Write-Host "No task '$TaskName'." -ForegroundColor Yellow; return }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed task '$TaskName'." -ForegroundColor Green
}

function Enable-MemCompression {
    if (-not (Test-Admin)) { throw 'EnableCompression needs an elevated shell.' }
    $cur = (Get-MMAgent).MemoryCompression
    if ($cur) { Write-Host 'Memory compression already enabled.' -ForegroundColor Green; return }
    Enable-MMAgent -MemoryCompression
    Write-Host "Memory compression -> $( (Get-MMAgent).MemoryCompression )" -ForegroundColor Green
}

function Set-AutoPagefile {
    if (-not (Test-Admin)) { throw 'AutoPagefile needs an elevated shell.' }
    $cs = Get-CimInstance Win32_ComputerSystem
    if ($cs.AutomaticManagedPagefile) { Write-Host 'Pagefile already auto-managed.' -ForegroundColor Green; return }
    Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $true }
    Write-Host 'Pagefile set to system-managed (reboot may be required).' -ForegroundColor Green
}

function Invoke-SelfTest {
    Write-Host '== Self test ==' -ForegroundColor Cyan
    $code = '$a = New-Object byte[] (250MB); for($i=0;$i -lt $a.Length;$i+=4096){$a[$i]=1}; Start-Sleep -Seconds 60'
    $child = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-Command',$code -PassThru -WindowStyle Hidden
    try {
        $deadline = (Get-Date).AddSeconds(15); $ws0 = 0
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 300
            try { $child.Refresh(); $ws0 = $child.WorkingSet64 } catch { }
            if ($ws0 -ge 200MB) { break }
        }
        if ($ws0 -lt 100MB) { throw "dummy process only reached $([math]::Round($ws0/1MB,0)) MB" }
        $h = [MemNative]::OpenProcess((0x0100 -bor 0x0400), $false, $child.Id)
        if ($h -eq [IntPtr]::Zero) { throw 'OpenProcess failed on dummy' }
        $ok = [MemNative]::EmptyWorkingSet($h)
        [void][MemNative]::CloseHandle($h)
        Start-Sleep -Milliseconds 300
        $child.Refresh(); $ws1 = $child.WorkingSet64
        "dummy WS before: {0} MB" -f [math]::Round($ws0/1MB,0)
        "dummy WS after : {0} MB" -f [math]::Round($ws1/1MB,0)
        "EmptyWorkingSet returned: $ok"
        if ($ok -and $ws1 -lt $ws0) { Write-Host 'SELF TEST PASS (working set reduced)' -ForegroundColor Green; return $true }
        throw 'working set did not shrink'
    } finally {
        try { if (-not $child.HasExited) { $child.Kill() } } catch { }
    }
}

if ($SelfTest)            { [void](Invoke-SelfTest); return }
if ($EnableCompression)   { Enable-MemCompression; if ($PSCmdlet.ParameterSetName -eq 'Report' -and -not $Trim -and -not $Install -and -not $Uninstall) { return } }
if ($AutoPagefile)        { Set-AutoPagefile; if ($PSCmdlet.ParameterSetName -eq 'Report' -and -not $Trim -and -not $Install -and -not $Uninstall) { return } }
if ($Install)             { Install-TrimTask -IntervalMinutes $IntervalMinutes; return }
if ($Uninstall)           { Uninstall-TrimTask; return }
if ($Trim)                { Invoke-Trim -MinMB $MinMB -ThrottleMs $ThrottleMs -Quiet:$Quiet -Force:$Force | Format-List; return }
Write-Report
