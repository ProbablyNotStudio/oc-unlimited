[CmdletBinding()]
param(
  [switch]$DryRun,
  [switch]$NoWait
)

$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun) {
  try {
    $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($NoWait) { $argsList += '-NoWait' }
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argsList -WorkingDirectory (Split-Path -Parent $PSCommandPath)
    exit 0
  } catch {
    Write-Host 'Elevation cancelled or failed. Nothing killed.' -ForegroundColor Yellow
    if (-not $NoWait) { Start-Sleep -Seconds 3 }
    exit 1
  }
}

function Get-AliveTargets {
  $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
  $byId = @{}
  foreach ($p in $procs) { $byId[[int]$p.ProcessId] = $p }
  $excluded = New-Object 'System.Collections.Generic.HashSet[int]'
  $cur = $PID
  while ($cur -gt 4 -and $excluded.Add([int]$cur)) {
    $p = $byId[[int]$cur]
    if (-not $p) { break }
    $cur = [int]$p.ParentProcessId
  }
  $killNames = @(
    'opencode2api.exe', 'opencode.exe', 'opencode-pty.exe', 'bun.exe', 'bunx.exe',
    'wgcf.exe', 'usque.exe', 'wireproxy.exe', 'wg.exe', 'wg-quick.exe',
    'warp-cli.exe'
  )
  $cmdRegex = '(?i)(oc-unlimited[\\/][^"]*\.(ps1|cmd|bat|mjs|js|vbs))|(opencode-unlimited(-lite)?\.ps1)|(model-router\.mjs)|(queue-proxy\.mjs)|(ocdash\.(mjs|ps1))|(oc-mobile-gateway)|(OC_Mobile_Switch)|(oc-unlimited-(run|open)-)|(oc-deelev-)|(oc-freesig-)|(oc-sessions-)|(oc-active-)|(oc-newsession-)|(oc-import-)'
  $nodeRegex = '(?i)(opencode|oc-unlimited|model-router|queue-proxy|ocdash|oc-mobile)'
  $seeds = @{}
  $out = @()
  foreach ($p in $procs) {
    $pidInt = [int]$p.ProcessId
    if ($excluded.Contains($pidInt)) { continue }
    $name = if ($p.Name) { $p.Name.ToLowerInvariant() } else { '' }
    $cmd = if ($p.CommandLine) { [string]$p.CommandLine } else { '' }
    $hit = ($killNames -contains $name) -or ($cmd -match $cmdRegex)
    if (-not $hit -and $name -eq 'node.exe' -and $cmd -match $nodeRegex) { $hit = $true }
    if ($hit) {
      $seeds[$pidInt] = $true
      $out += [pscustomobject]@{ Id = $pidInt; Name = $p.Name; CommandLine = $cmd }
    }
  }
  # Take descendants of matched processes too (MCP node servers, wrapper
  # powershell/cmd children) so nothing is left orphaned behind the parent.
  $added = $true
  while ($added) {
    $added = $false
    foreach ($p in $procs) {
      $pidInt = [int]$p.ProcessId
      if ($excluded.Contains($pidInt) -or $seeds.ContainsKey($pidInt)) { continue }
      $anc = [int]$p.ParentProcessId
      $depth = 0
      while ($anc -gt 4 -and $depth -lt 64) {
        if ($seeds.ContainsKey($anc)) {
          $seeds[$pidInt] = $true
          $cmd = if ($p.CommandLine) { [string]$p.CommandLine } else { '' }
          $out += [pscustomobject]@{ Id = $pidInt; Name = $p.Name; CommandLine = $cmd }
          $added = $true
          break
        }
        $ap = $byId[$anc]
        if (-not $ap) { break }
        $anc = [int]$ap.ParentProcessId
        $depth++
      }
    }
  }
  return $out
}

$targets = @(Get-AliveTargets | Sort-Object Id)
if ($DryRun) {
  if ($targets.Count -eq 0) {
    Write-Host 'No OC Unlimited / OpenCode / Bun processes found.'
  } else {
    Write-Host ("Would kill {0} process(es):" -f $targets.Count)
    foreach ($t in $targets) {
      $brief = if ($t.CommandLine.Length -gt 110) { $t.CommandLine.Substring(0, 110) + '...' } else { $t.CommandLine }
      Write-Host ("  {0,6}  {1,-18} {2}" -f $t.Id, $t.Name, $brief)
    }
  }
  exit 0
}

$killed = @()
$failed = @()
foreach ($t in $targets) {
  if (-not (Get-Process -Id $t.Id -ErrorAction SilentlyContinue)) { continue }
  & taskkill.exe /F /T /PID $t.Id *> $null
  if ($LASTEXITCODE -eq 0 -or -not (Get-Process -Id $t.Id -ErrorAction SilentlyContinue)) {
    $killed += $t
  } else {
    $failed += $t
  }
}

Write-Host ''
Write-Host '=== OC Unlimited Kill Switch ===' -ForegroundColor Cyan
if ($killed.Count -eq 0 -and $failed.Count -eq 0) {
  Write-Host 'Nothing was running.'
} else {
  foreach ($t in $killed) { Write-Host ("  killed  {0,6}  {1}" -f $t.Id, $t.Name) -ForegroundColor Green }
  foreach ($t in $failed) { Write-Host ("  FAILED  {0,6}  {1}" -f $t.Id, $t.Name) -ForegroundColor Red }
  Write-Host ("Killed {0}, failed {1}." -f $killed.Count, $failed.Count)
}

$left = @(Get-AliveTargets)
if ($left.Count -gt 0) {
  Write-Host ("Still alive: {0}" -f (($left | ForEach-Object { "$($_.Name)($($_.Id))" }) -join ', ')) -ForegroundColor Yellow
}
Write-Host ''
if (-not $NoWait) {
  Write-Host 'Closing in 4 seconds...'
  Start-Sleep -Seconds 4
}
