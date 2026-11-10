<#
  debloat-audit.ps1 - inventory + tiered, reversible debloat for Windows 11.

  Modes:
    -Report            (default) processes by RAM, services, startup, tasks, appx, with tier+why
    -Apply             dry-run unless -Confirm; disables SAFE-tier items (services->Manual, tasks disabled, startup Run removed)
    -Apply -IncludeCaution -Confirm   also does CAUTION tier (your apps: CRD, VPN, launchers)
    -Rollback          restore from the latest backup (services, tasks, Run values)
    -List              show the rule database

  Never touches: Defender, audio, GPU, Cloudflare WARP, WireGuard tunnel, OpenCode toolkit.
  Backups: C:\ProgramData\MemOptimize\debloat-backup-<stamp>.json
  Log:     C:\ProgramData\MemOptimize\debloat.log
#>
[CmdletBinding(DefaultParameterSetName = 'Report')]
param(
    [Parameter(ParameterSetName = 'Report')] [switch]$Report,
    [Parameter(ParameterSetName = 'Apply')]  [switch]$Apply,
    [Parameter(ParameterSetName = 'Apply')]  [switch]$IncludeCaution,
    [switch]$Confirm,
    [Parameter(ParameterSetName = 'Rollback')][switch]$Rollback,
    [Parameter(ParameterSetName = 'List')]   [switch]$List
)

$ErrorActionPreference = 'Stop'
$DataDir = Join-Path $env:ProgramData 'MemOptimize'
$LogPath = Join-Path $DataDir 'debloat.log'

$Rules = @(
    [pscustomobject]@{ Kind='Service'; Match='^chromoting$';                      Tier='Caution'; Action='Disable'; Why='Chrome Remote Desktop host. Disable only if you never remote into this PC.' }
    [pscustomobject]@{ Kind='Service'; Match='^CodexSandboxService\.OpenAI\.Codex$'; Tier='Safe';   Action='Manual';  Why='OpenAI Codex desktop sandbox. Only needed while the Codex app runs.' }
    [pscustomobject]@{ Kind='Service'; Match='^brave$';                           Tier='Safe';    Action='Manual';  Why='Brave update service. Browser still updates via its task.' }
    [pscustomobject]@{ Kind='Service'; Match='^edgeupdate$';                      Tier='Safe';    Action='Manual';  Why='Edge updater service. Updates still run via scheduled tasks.' }
    [pscustomobject]@{ Kind='Service'; Match='^ClickToRunSvc$';                   Tier='Keep';    Action='Keep';    Why='Microsoft Office Click-to-Run. Required for Office.' }
    [pscustomobject]@{ Kind='Service'; Match='^CloudflareWARP$';                  Tier='Keep';    Action='Keep';    Why='Cloudflare WARP. Used by the OpenCode gateway/toolkit.' }
    [pscustomobject]@{ Kind='Service'; Match='^WireGuardTunnel\$';                Tier='Keep';    Action='Keep';    Why='WireGuard tunnel (wgcf-active). Your toolkit egress.' }
    [pscustomobject]@{ Kind='Service'; Match='^(MDCoreSvc|WinDefend|WdNisSvc)$';  Tier='Keep';    Action='Keep';    Why='Microsoft Defender. Never disable.' }
    [pscustomobject]@{ Kind='Service'; Match='^IntelGraphicsSoftwareService$';    Tier='Keep';    Action='Keep';    Why='Intel graphics control. Leave alone.' }

    [pscustomobject]@{ Kind='Task'; Match='^BraveSoftwareUpdateTask';             Tier='Safe';    Action='Disable'; Why='Brave updater task. Manual/periodic update still works.' }
    [pscustomobject]@{ Kind='Task'; Match='^MicrosoftEdgeUpdateTask';             Tier='Safe';    Action='Disable'; Why='Edge updater task. Edge still updates on launch.' }
    [pscustomobject]@{ Kind='Task'; Match='^KillRPCAttendedService';              Tier='Caution'; Action='Disable'; Why='RemotePC attended remote-support. Disable if you never use RemotePC.' }
    [pscustomobject]@{ Kind='Task'; Match='^OpenCode Unlimited';                  Tier='Keep';    Action='Keep';    Why='Your OpenCode panel/runner tasks.' }
    [pscustomobject]@{ Kind='Task'; Match='^MemOptimize-Trim';                    Tier='Keep';    Action='Keep';    Why='The RAM trim task you installed.' }

    [pscustomobject]@{ Kind='Startup'; Match='^MicrosoftEdgeAutoLaunch';          Tier='Safe';    Action='Remove';  Why='Edge pre-launch at logon. Safe to remove; Edge opens normally.' }
    [pscustomobject]@{ Kind='Startup'; Match='^UrbanVPN';                         Tier='Caution'; Action='Remove';  Why='UrbanVPN autostart. Remove if you do not use it.' }
    [pscustomobject]@{ Kind='Startup'; Match='^STOVE';                            Tier='Caution'; Action='Remove';  Why='Smilegate STOVE launcher autostart.' }
    [pscustomobject]@{ Kind='Startup'; Match='^RobloxPlayerBeta';                 Tier='Caution'; Action='Remove';  Why='Roblox launched to tray at logon.' }
    [pscustomobject]@{ Kind='Startup'; Match='^OpenVPN-GUI';                      Tier='Caution'; Action='Remove';  Why='OpenVPN GUI autostart. Remove if unused.' }
    [pscustomobject]@{ Kind='Startup'; Match='^CloudflareWARP$';                  Tier='Keep';    Action='Keep';    Why='WARP client. Used by your toolkit.' }
    [pscustomobject]@{ Kind='Startup'; Match='^WavesAudio';                       Tier='Keep';    Action='Keep';    Why='Audio driver.' }
    [pscustomobject]@{ Kind='Startup'; Match='^jcode-hotkey';                     Tier='Caution'; Action='Remove';  Why='Your own hotkey launcher shortcut.' }

    [pscustomobject]@{ Kind='Appx'; Match='^(Clipchamp\.Clipchamp|Microsoft\.BingNews|Microsoft\.BingWeather|Microsoft\.GetHelp|Microsoft\.Getstarted|Microsoft\.Microsoft3DViewer|Microsoft\.MicrosoftSolitaireCollection|Microsoft\.YourPhone|Microsoft\.SkypeApp|Microsoft\.ZuneMusic|Microsoft\.ZuneVideo|Microsoft\.People|Microsoft\.MixedReality\.Portal)$'; Tier='Safe'; Action='Remove'; Why='Stock Windows bloat app. Reinstallable from the Store.' }

    [pscustomobject]@{ Kind='Process'; Match='^opencode$';                         Tier='Info';    Action='Keep';    Why='The OpenCode agent (Bun runtime). One service+client+worker per session; close unused windows.' }
    [pscustomobject]@{ Kind='Process'; Match='^(Discord)$';                        Tier='Info';    Action='Keep';    Why='User app. Uses one process per helper/GPU.' }
    [pscustomobject]@{ Kind='Process'; Match='^(brave|chrome|msedge)$';            Tier='Info';    Action='Keep';    Why='Browser. One process per tab/extension; not bloat.' }
    [pscustomobject]@{ Kind='Process'; Match='^(MsMpEng|NisSrv|MpDefenderCoreService)$'; Tier='Keep'; Action='Keep';  Why='Defender. Never disable.' }
    [pscustomobject]@{ Kind='Process'; Match='^(dwm|explorer|sihost|csrss|lsass|svchost|fontdrvhost)$'; Tier='Keep'; Action='Keep'; Why='Core Windows shell/runtime.' }
)

function Find-Rule { param($Kind, $Text)
    $r = $Rules | Where-Object { $_.Kind -eq $Kind -and $Text -match $_.Match } | Select-Object -First 1
    if ($r) { return $r }
    [pscustomobject]@{ Kind=$Kind; Match=''; Tier='Unknown'; Action='Keep'; Why='Not classified - leave alone unless you know it.' }
}

function Write-Log { param($Msg)
    try {
        if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
        "{0}  {1}" -f (Get-Date -Format 's'), $Msg | Add-Content -Path $LogPath -Encoding UTF8
    } catch { }
}

function Get-Inventory {
    $procs = Get-Process | Where-Object { $_.WorkingSet64 -gt 15MB } | Sort-Object WorkingSet64 -Descending | ForEach-Object {
        $p = $_; $co = $null; $desc = $null; $path = $null
        try { $path = $p.Path } catch { }
        try { $fi = $p.MainModule.FileVersionInfo; $co = $fi.CompanyName; $desc = $fi.FileDescription } catch { }
        $rule = Find-Rule -Kind 'Process' -Text $p.Name
        [pscustomobject]@{ Name=$p.Name; PID=$p.Id; WS_MB=[int]($p.WorkingSet64/1MB); Priv_MB=[int]($p.PrivateMemorySize64/1MB); Company=$co; Desc=$desc; Tier=$rule.Tier; Why=$rule.Why; Path=$path }
    }

    $svcs = Get-CimInstance Win32_Service | Where-Object { ($_.State -eq 'Running' -or $_.StartMode -eq 'Auto') -and $_.PathName -and $_.PathName -notmatch '\\Windows\\(system32|SysWOW64|System32)' } | ForEach-Object {
        $rule = Find-Rule -Kind 'Service' -Text $_.Name
        [pscustomobject]@{ Name=$_.Name; Display=$_.DisplayName; StartMode=$_.StartMode; Tier=$rule.Tier; Action=$rule.Action; Why=$rule.Why }
    } | Sort-Object Name

    $runKeys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')
    $startup = foreach ($k in $runKeys) {
        if (Test-Path $k) {
            $props = Get-ItemProperty $k
            foreach ($n in $props.PSObject.Properties) {
                if ($n.Name -notmatch '^PS') {
                    $rule = Find-Rule -Kind 'Startup' -Text $n.Name
                    [pscustomobject]@{ Key=$k; Name=$n.Name; Command=$n.Value; Tier=$rule.Tier; Action=$rule.Action; Why=$rule.Why }
                }
            }
        }
    }
    $sf = [Environment]::GetFolderPath('Startup')
    if (Test-Path $sf) {
        foreach ($f in Get-ChildItem $sf -File) {
            $base = [IO.Path]::GetFileNameWithoutExtension($f.Name)
            $rule = Find-Rule -Kind 'Startup' -Text $base
            $startup += [pscustomobject]@{ Key='StartupFolder'; Name=$f.Name; Command=$f.FullName; Tier=$rule.Tier; Action=$rule.Action; Why=$rule.Why }
        }
    }

    $tasks = Get-ScheduledTask | Where-Object { $_.State -ne 'Disabled' -and $_.TaskPath -notmatch '^\\Microsoft\\' } | ForEach-Object {
        $rule = Find-Rule -Kind 'Task' -Text $_.TaskName
        [pscustomobject]@{ TaskName=$_.TaskName; TaskPath=$_.TaskPath; Tier=$rule.Tier; Action=$rule.Action; Why=$rule.Why }
    } | Sort-Object TaskName

    $appx = Get-AppxPackage | Where-Object { $_.Publisher -notmatch 'Microsoft' -or $_.Name -match '^Microsoft\.(BingNews|BingWeather|GetHelp|Getstarted|Microsoft3DViewer|MicrosoftSolitaireCollection|YourPhone|SkypeApp|ZuneMusic|ZuneVideo|People|MixedReality\.Portal|Clipchamp)' } | ForEach-Object {
        $rule = Find-Rule -Kind 'Appx' -Text $_.Name
        [pscustomobject]@{ Name=$_.Name; Publisher=$_.Publisher; Tier=$rule.Tier; Action=$rule.Action; Why=$rule.Why }
    } | Sort-Object Name

    [pscustomobject]@{ Processes=$procs; Services=$svcs; Startup=$startup; Tasks=$tasks; Appx=$appx }
}

function Show-Report {
    $inv = Get-Inventory
    $os = Get-CimInstance Win32_OperatingSystem
    $usedGB = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory)/1MB,2)
    $totalGB = [math]::Round($os.TotalVisibleMemorySize/1MB,2)
    Write-Host ("== Memory: {0} / {1} GB used ==" -f $usedGB, $totalGB) -ForegroundColor Cyan

    Write-Host "`n== Processes >= 15 MB (name, RAM, tier) ==" -ForegroundColor Cyan
    $inv.Processes | Select-Object -First 30 Name,PID,WS_MB,Priv_MB,Company,Tier,Why | Format-Table -AutoSize -Wrap

    Write-Host "`n== Running non-Microsoft services ==" -ForegroundColor Cyan
    $inv.Services | Select-Object Name,Display,StartMode,Tier,Action,Why | Format-Table -AutoSize -Wrap

    Write-Host "`n== Startup entries ==" -ForegroundColor Cyan
    $inv.Startup | Select-Object Name,Key,Tier,Action,Why | Format-Table -AutoSize -Wrap

    Write-Host "`n== Scheduled tasks (non-Microsoft) ==" -ForegroundColor Cyan
    $inv.Tasks | Select-Object TaskName,Tier,Action,Why | Format-Table -AutoSize -Wrap

    Write-Host "`n== Packaged apps (Appx) ==" -ForegroundColor Cyan
    $inv.Appx | Select-Object Name,Tier,Action,Why | Format-Table -AutoSize -Wrap

    $safe = @($inv.Services + $inv.Startup + $inv.Tasks + $inv.Appx | Where-Object { $_.Tier -eq 'Safe' }).Count
    $caut = @($inv.Services + $inv.Startup + $inv.Tasks + $inv.Appx | Where-Object { $_.Tier -eq 'Caution' }).Count
    Write-Host ("`nSafe actions available: {0}   Caution: {1}" -f $safe, $caut) -ForegroundColor Green
}

function Invoke-Apply {
    param([switch]$IncludeCaution, [switch]$Confirm)
    $inv = Get-Inventory
    $tiers = @('Safe'); if ($IncludeCaution) { $tiers += 'Caution' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = [pscustomobject]@{ stamp=$stamp; services=@(); tasks=@(); run=@() }

    $svcTargets  = $inv.Services | Where-Object { $tiers -contains $_.Tier -and $_.Action -in @('Manual','Disable') }
    $taskTargets = $inv.Tasks    | Where-Object { $tiers -contains $_.Tier -and $_.Action -eq 'Disable' }
    $runTargets  = $inv.Startup  | Where-Object { $tiers -contains $_.Tier -and $_.Action -eq 'Remove' -and $_.Key -ne 'StartupFolder' }

    Write-Host "`n== Planned changes ==" -ForegroundColor Cyan
    $svcTargets  | ForEach-Object { Write-Host ("service  {0}  -> {1}" -f $_.Name, $_.Action) -ForegroundColor Yellow }
    $taskTargets | ForEach-Object { Write-Host ("task     {0}  -> Disable" -f $_.TaskName) -ForegroundColor Yellow }
    $runTargets  | ForEach-Object { Write-Host ("startup  {0}\{1}  -> remove" -f $_.Key, $_.Name) -ForegroundColor Yellow }

    if (-not $Confirm) {
        Write-Host "`nDry run. Re-run with -Confirm to apply." -ForegroundColor Yellow
        return
    }

    foreach ($s in $svcTargets) {
        try {
            $live = Get-CimInstance Win32_Service -Filter "Name='$($s.Name)'"
            if ($live) {
                $backup.services += [pscustomobject]@{ Name=$s.Name; OriginalStartMode=$live.StartMode }
                $newMode = if ($s.Action -eq 'Disable') { 'Disabled' } else { 'Manual' }
                $regStart = if ($s.Action -eq 'Disable') { 4 } else { 3 }
                $rk = "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)"
                $done = $false
                try { Set-ItemProperty -Path $rk -Name Start -Value $regStart -Type DWord -ErrorAction Stop; $done = $true }
                catch { }
                if (-not $done) {
                    $scStart = if ($s.Action -eq 'Disable') { 'disabled' } else { 'demand' }
                    & sc.exe config $s.Name start= $scStart 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0) { $done = $true }
                }
                if (-not $done) { Set-Service -Name $s.Name -StartupType $newMode -ErrorAction Stop; $done = $true }
                Write-Log "service $($s.Name) StartMode=$($live.StartMode) -> $newMode"
                Write-Host ("service  {0}  -> {1}" -f $s.Name, $newMode) -ForegroundColor Green
            } else {
                Write-Host ("service  {0}  not found, skipped" -f $s.Name) -ForegroundColor DarkGray
            }
        } catch {
            Write-Host ("service  {0}  FAILED: {1}" -f $s.Name, $_.Exception.Message) -ForegroundColor Red
            Write-Log "service $($s.Name) FAILED: $($_.Exception.Message)"
        }
    }
    foreach ($t in $taskTargets) {
        try {
            $backup.tasks += [pscustomobject]@{ TaskName=$t.TaskName; TaskPath=$t.TaskPath }
            Disable-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop | Out-Null
            Write-Log "task $($t.TaskPath)$($t.TaskName) disabled"
            Write-Host ("task     {0}  -> disabled" -f $t.TaskName) -ForegroundColor Green
        } catch {
            Write-Host ("task     {0}  FAILED: {1}" -f $t.TaskName, $_.Exception.Message) -ForegroundColor Red
            Write-Log "task $($t.TaskPath)$($t.TaskName) FAILED: $($_.Exception.Message)"
        }
    }
    foreach ($r in $runTargets) {
        try {
            $liveKey = $r.Key
            if (-not (Test-Path $liveKey)) { continue }
            $val = (Get-ItemProperty $liveKey -Name $r.Name -ErrorAction SilentlyContinue).$($r.Name)
            if ($null -ne $val) {
                $backup.run += [pscustomobject]@{ Key=$r.Key; Name=$r.Name; Value=$val }
                Remove-ItemProperty -Path $liveKey -Name $r.Name -ErrorAction Stop
                Write-Log "startup $($r.Key)\$($r.Name) removed"
                Write-Host ("startup  {0}\{1}  -> removed" -f $r.Key, $r.Name) -ForegroundColor Green
            }
        } catch {
            Write-Host ("startup  {0}\{1}  FAILED: {2}" -f $r.Key, $r.Name, $_.Exception.Message) -ForegroundColor Red
            Write-Log "startup $($r.Key)\$($r.Name) FAILED: $($_.Exception.Message)"
        }
    }

    if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    $bfile = Join-Path $DataDir "debloat-backup-$stamp.json"
    $backup | ConvertTo-Json -Depth 5 | Set-Content -Path $bfile -Encoding UTF8
    Write-Host "`nApplied. Backup: $bfile" -ForegroundColor Green
    Write-Host "Rollback: .\debloat-audit.ps1 -Rollback" -ForegroundColor Green
}

function Invoke-Rollback {
    $latest = Get-ChildItem $DataDir -Filter 'debloat-backup-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { Write-Host 'No backup found.' -ForegroundColor Yellow; return }
    $b = Get-Content $latest.FullName -Raw | ConvertFrom-Json
    Write-Host "Rolling back from $($latest.Name)" -ForegroundColor Cyan
    foreach ($s in @($b.services)) {
        if ($s -and $s.Name) {
            try {
                $regStart = switch ($s.OriginalStartMode) { 'Auto' { 2 } 'Manual' { 3 } 'Disabled' { 4 } default { 3 } }
                $rk = "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)"
                $ok = $false
                try { Set-ItemProperty -Path $rk -Name Start -Value $regStart -Type DWord -ErrorAction Stop; $ok = $true } catch { }
                if (-not $ok) { Set-Service -Name $s.Name -StartupType $s.OriginalStartMode -ErrorAction Stop }
                Write-Log "rollback service $($s.Name) -> $($s.OriginalStartMode)"
                Write-Host ("service  {0}  restored -> {1}" -f $s.Name, $s.OriginalStartMode) -ForegroundColor Green
            } catch {
                Write-Host ("service  {0}  rollback FAILED: {1}" -f $s.Name, $_.Exception.Message) -ForegroundColor Red
                Write-Log "rollback service $($s.Name) FAILED: $($_.Exception.Message)"
            }
        }
    }
    foreach ($t in @($b.tasks)) {
        if ($t -and $t.TaskName) {
            try { Enable-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop | Out-Null; Write-Log "rollback task $($t.TaskPath)$($t.TaskName) enabled"; Write-Host ("task     {0}  enabled" -f $t.TaskName) -ForegroundColor Green }
            catch { Write-Host ("task     {0}  rollback FAILED: {1}" -f $t.TaskName, $_.Exception.Message) -ForegroundColor Red }
        }
    }
    foreach ($r in @($b.run)) {
        if ($r -and $r.Name) {
            try { New-ItemProperty -Path $r.Key -Name $r.Name -Value $r.Value -PropertyType String -Force -ErrorAction Stop | Out-Null; Write-Log "rollback startup $($r.Key)\$($r.Name)"; Write-Host ("startup  {0}\{1}  restored" -f $r.Key, $r.Name) -ForegroundColor Green }
            catch { Write-Host ("startup  {0}\{1}  rollback FAILED: {2}" -f $r.Key, $r.Name, $_.Exception.Message) -ForegroundColor Red }
        }
    }
    Write-Host 'Rollback complete.' -ForegroundColor Green
}

if ($List)     { $Rules | Select-Object Kind,Match,Tier,Action,Why | Format-Table -AutoSize -Wrap; return }
if ($Rollback) { Invoke-Rollback; return }
if ($Apply)    { Invoke-Apply -IncludeCaution:$IncludeCaution -Confirm:$Confirm; return }
Show-Report
