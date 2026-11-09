<#
  oc2api-selftest.ps1 - scheduled doctor + testall runner.

  Invoked by the "OpenCode Unlimited Self-Test" scheduled task
  (install with: oc2api.ps1 doctor-schedule install).
  Appends results to oc2api-selftest.log and exits non-zero on failure.
#>
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'oc2api-selftest.log'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script = Join-Path $root 'oc2api.ps1'

if (Test-Path $log) {
  try { if ((Get-Item $log).Length -gt 2MB) { Move-Item $log "$log.1" -Force } } catch {}
}

function Say([string]$m) {
  $line = ('[{0}] {1}' -f (Get-Date).ToString('s'), $m)
  Add-Content -Path $log -Value $line -Encoding UTF8
  Write-Host $line
}

Say 'self-test start'
$docCode = 1
$taCode = 1
try {
  $doc = (& $ps -NoProfile -ExecutionPolicy Bypass -File $script doctor 2>&1 | Out-String).Trim()
  $docCode = $LASTEXITCODE
  Say ("doctor exit={0}" -f $docCode)
  if ($doc) { Add-Content -Path $log -Value $doc -Encoding UTF8 }
} catch {
  Say ('doctor failed: ' + $_.Exception.Message)
}
try {
  $ta = (& $ps -NoProfile -ExecutionPolicy Bypass -File $script testall 2>&1 | Out-String).Trim()
  $taCode = $LASTEXITCODE
  Say ("testall exit={0}" -f $taCode)
  if ($ta) { Add-Content -Path $log -Value $ta -Encoding UTF8 }
} catch {
  Say ('testall failed: ' + $_.Exception.Message)
}

$code = 1
if ($docCode -eq 0 -and $taCode -eq 0) { $code = 0 }
Say ("self-test done exit={0}" -f $code)
exit $code
