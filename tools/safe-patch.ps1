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
  HealthUrl = 'http://127.0.0.1:8080/healthz'
  Deep = [bool]$Deep
  Force = [bool]$Force
}
if ($Files.Count -gt 0) { $call.Files = $Files }
elseif ($Mode -ne 'apply' -and $Mode -ne 'rollback') { $call.Files = $defaults }

& $shared @call
exit $LASTEXITCODE
