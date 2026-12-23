<#
  safe-patch.ps1 - oc-unlimited wrapper for the shared generic gate.

  Engine: %USERPROFILE%\.config\opencode\tools\safe-patch.ps1
  Project hook: tools\gate-tests.ps1 (Pester, library load, models, -Deep DB copy)

  Modes:
    check | test | apply | rollback | list

  Examples:
    powershell -File tools\safe-patch.ps1 -Mode check
    powershell -File tools\safe-patch.ps1 -Mode test -Deep
    powershell -File tools\safe-patch.ps1 -Mode apply -Stage stage -Files oc2api.ps1
    powershell -File tools\safe-patch.ps1 -Mode rollback -Files oc2api.ps1
#>
[CmdletBinding()]
param(
  [ValidateSet('check', 'test', 'apply', 'rollback', 'list')]
  [string]$Mode = 'check',
  [string[]]$Files = @(),
  [string]$Stage = 'stage',
  [switch]$Deep,
  [switch]$Force
)

$root = Split-Path -Parent $PSScriptRoot
$shared = Join-Path $env:USERPROFILE '.config\opencode\tools\safe-patch.ps1'
if (-not (Test-Path -LiteralPath $shared)) {
  Write-Host "ERROR shared gate missing: $shared" -ForegroundColor Red
  exit 1
}

$defaults = @('oc2api.ps1', 'oc-unlimited-gui.ps1', 'queue-proxy.mjs', 'models.txt', 'config.json')
$call = @{
  Mode = $Mode
  Root = $root
  Stage = $Stage
  BackupDir = 'backups'
  TestScript = (Join-Path $PSScriptRoot 'gate-tests.ps1')
  BusyPattern = 'oc2api\.ps1'
  HealthUrl = 'http://127.0.0.1:8090/healthz'
  Deep = [bool]$Deep
  Force = [bool]$Force
}
if ($Files.Count -gt 0) { $call.Files = $Files }
elseif ($Mode -ne 'apply' -and $Mode -ne 'rollback') { $call.Files = $defaults }

# Stale-stage guard: apply promotes the stage copy over the live file, so a
# stage copy older than the live file would silently revert newer work.
$applyFiles = if ($Files.Count -gt 0) { $Files } elseif ($Mode -eq 'apply') { $defaults } else { @() }
if ($Mode -eq 'apply' -and -not $Force) {
  foreach ($f in $applyFiles) {
    $stagePath = Join-Path (Join-Path $root $Stage) $f
    $livePath = Join-Path $root $f
    if ((Test-Path -LiteralPath $stagePath) -and (Test-Path -LiteralPath $livePath) -and
        ((Get-Item -LiteralPath $stagePath).LastWriteTime -lt (Get-Item -LiteralPath $livePath).LastWriteTime)) {
      Write-Host ("ERROR stage copy is stale: {0} ({1}) is older than live ({2})" -f `
        $stagePath, (Get-Item -LiteralPath $stagePath).LastWriteTime, (Get-Item -LiteralPath $livePath).LastWriteTime) -ForegroundColor Red
      Write-Host "refresh the stage copy (copy live over it, or edit it), or pass -Force" -ForegroundColor Red
      exit 1
    }
  }
}

& $shared @call
exit $LASTEXITCODE
