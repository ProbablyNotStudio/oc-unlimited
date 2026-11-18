<#
  oc-egress.ps1 - switch this machine between the oc-unlimited egress and the
  plain public IP, without touching the 'OpenCode Unlimited' logon task.

    off    close the panel, remove the wgcf tunnel, stop the gateway, disconnect WARP
    on     start the panel again (it starts the gateway and its internal WARP pool)
    status report tunnel / gateway / WARP and the current public IP

  -DryRun prints what would happen and changes nothing.

  Wrappers: oc-off.cmd (off, self-elevates) and oc-on.cmd (on).
#>
[CmdletBinding()]
param(
  [ValidateSet('off', 'on', 'status')]
  [string]$Mode = 'status',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$oc2api = Join-Path $root 'oc2api.ps1'
$gui = Join-Path $root 'oc-unlimited-gui.ps1'
$warpCli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
$tunnelName = 'wgcf-active'
$tunnelService = 'WireGuardTunnel$' + $tunnelName

function Write-Step([string]$m) { Write-Host "[oc-egress] $m" }

function Test-Elevated {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Get-PublicIp {
  if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { return '' }
  try {
    $ip = (& curl.exe --noproxy '*' -s --max-time 8 https://ifconfig.me 2>$null | Out-String)
    return ($ip).Trim()
  } catch { return '' }
}

function Get-PanelProcesses {
  Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -match 'oc-unlimited-gui\.ps1' }
}

function Invoke-Oc2api([string[]]$CommandArgs) {
  if ($DryRun) { Write-Step ('dry-run: oc2api.ps1 {0}' -f ($CommandArgs -join ' ')); return }
  & powershell -NoProfile -ExecutionPolicy Bypass -File $oc2api @CommandArgs
  if ($LASTEXITCODE -ne 0) { throw "oc2api.ps1 $($CommandArgs -join ' ') failed with exit $LASTEXITCODE" }
}

function Get-WarpState {
  if (-not (Test-Path -LiteralPath $warpCli)) { return 'not installed' }
  $s = (& $warpCli --accept-tos status 2>&1 | Out-String)
  if ($s -match 'Status update:\s*Connected') { return 'connected' }
  if ($s -match 'Status update:\s*Disconnected') { return 'disconnected' }
  return 'unknown'
}

function Get-WgcfState {
  $active = ''
  $state = Join-Path $root 'wgcf-accounts\state.json'
  if (Test-Path -LiteralPath $state) {
    try { $j = Get-Content -LiteralPath $state -Raw | ConvertFrom-Json; $active = [string]$j.active } catch {}
  }
  $svc = Get-Service -Name $tunnelService -ErrorAction SilentlyContinue
  return [pscustomobject]@{ Active = $active; Service = if ($svc) { [string]$svc.Status } else { 'none' } }
}

function Get-GatewayReady {
  try {
    $h = Invoke-RestMethod 'http://127.0.0.1:8080/healthz' -TimeoutSec 3
    return [bool]$h.ready
  } catch { return $false }
}

function Show-Status {
  $wgcf = Get-WgcfState
  $warp = Get-WarpState
  $ready = Get-GatewayReady
  $panels = @(Get-PanelProcesses).Count
  Write-Step ('wgcf tunnel : active={0} service={1}' -f $(if ($wgcf.Active) { $wgcf.Active } else { 'none' }), $wgcf.Service)
  Write-Step ('gateway     : {0}' -f $(if ($ready) { 'ready' } else { 'down' }))
  Write-Step ('panel       : {0} process(es)' -f $panels)
  Write-Step ('cloudflare  : {0}' -f $warp)
  $ip = Get-PublicIp
  Write-Step ('public IP   : {0}' -f $(if ($ip) { $ip } else { '(unknown)' }))
}

function Invoke-Off {
  if (-not (Test-Elevated)) {
    if ($DryRun) { Write-Step 'dry-run: would self-elevate (tunnel removal needs admin)' }
    else {
      Write-Step 'administrator required - relaunching elevated (accept the UAC prompt)...'
      $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode off' -f $PSCommandPath
      Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arg | Out-Null
      return
    }
  }
  # Close the panel first: its route supervisor would reconnect WARP and its
  # timers would resume/rotate a wgcf account right after we removed it.
  $panels = @(Get-PanelProcesses)
  if ($panels.Count -gt 0) {
    if ($DryRun) { Write-Step ('dry-run: would stop {0} panel process(es)' -f $panels.Count) }
    else {
      foreach ($p in $panels) {
        Write-Step ('stopping panel pid {0}' -f $p.ProcessId)
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch {}
      }
    }
  } else {
    Write-Step 'panel: not running'
  }
  Write-Step 'removing wgcf tunnel / restoring warp-cli...'
  Invoke-Oc2api @('wgcf-cleanup')
  Write-Step 'stopping gateway and its internal WARP pool...'
  Invoke-Oc2api @('stop')
  if (Test-Path -LiteralPath $warpCli) {
    if ($DryRun) { Write-Step 'dry-run: warp-cli disconnect' }
    else {
      Write-Step 'disconnecting Cloudflare WARP...'
      & $warpCli --accept-tos disconnect *>$null 2>&1
    }
  }
  Write-Host ''
  Show-Status
}

function Invoke-On {
  $panels = @(Get-PanelProcesses)
  if ($panels.Count -gt 0 -and -not $DryRun) {
    Write-Step ('panel already running (pid {0})' -f $panels[0].ProcessId)
    Write-Host ''
    Show-Status
    return
  }
  Write-Step 'starting OpenCode Unlimited panel (starts the gateway and WARP pool)...'
  if ($DryRun) { Write-Step 'dry-run: start oc-unlimited-gui.ps1'; return }
  Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $gui) -WindowStyle Hidden | Out-Null
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    if (Get-GatewayReady) { break }
    Start-Sleep -Seconds 2
  }
  Write-Host ''
  Show-Status
}

switch ($Mode) {
  'off'    { Invoke-Off }
  'on'     { Invoke-On }
  'status' { Show-Status }
}
