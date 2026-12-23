<#
  oc2api-selftest.ps1 - scheduled doctor + testall runner.

  Invoked by the "OpenCode Unlimited Self-Test" scheduled task
  (install with: oc2api.ps1 doctor-schedule install).
  Appends results to oc2api-selftest.log and exits non-zero on failure.

  Children run hidden with their own redirected streams and a hard timeout:
  a Ctrl-C or console teardown in the shared scheduler console then cannot
  kill the runner with 0xC000013A before it has logged what happened.
#>
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'oc2api-selftest.log'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script = Join-Path $root 'oc2api.ps1'
$DoctorTimeoutSec = 180
$TestAllTimeoutSec = 900

if (Test-Path $log) {
  try { if ((Get-Item $log).Length -gt 2MB) { Move-Item $log "$log.1" -Force } } catch {}
}

function Say([string]$m) {
  $line = ('[{0}] {1}' -f (Get-Date).ToString('s'), $m)
  Add-Content -Path $log -Value $line -Encoding UTF8
  Write-Host $line
}

function Invoke-Bounded([string]$Command, [int]$TimeoutSec, [string]$Label) {
  $out = Join-Path $env:TEMP ('oc-selftest-' + $Label + '-' + $PID + '.out')
  $err = Join-Path $env:TEMP ('oc-selftest-' + $Label + '-' + $PID + '.err')
  $codeFile = Join-Path $env:TEMP ('oc-selftest-' + $Label + '-' + $PID + '.code')
  $proc = $null
  try {
    # Have the child persist its own exit code: Start-Process -PassThru can
    # hand back a Process whose ExitCode is unset even after WaitForExit.
    $inner = '& ''' + $script + ''' ''' + $Command + '''; [IO.File]::WriteAllText(''' + $codeFile + ''', [string]$LASTEXITCODE)'
    $proc = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $inner) `
      -WorkingDirectory $root -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err -PassThru
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
      try { if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
      Say ("${Label} timed out after ${TimeoutSec}s")
      return 124
    }
    $raw = if (Test-Path -LiteralPath $codeFile) { (Get-Content -LiteralPath $codeFile -Raw).Trim() } else { '' }
    $code = [int]0
    if (-not [int]::TryParse($raw, [ref]$code)) {
      Say ("${Label} returned no exit code - treating as failure")
      return 1
    }
    $text = @()
    foreach ($f in @($out, $err)) {
      if (Test-Path -LiteralPath $f) { $text += @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue) }
    }
    $joined = ($text | Where-Object { $_ -and $_.Trim() }) -join "`n"
    if ($joined) { Add-Content -Path $log -Value $joined -Encoding UTF8 }
    Say ("${Label} exit=${code}")
    return [int]$code
  } catch {
    Say ("${Label} failed: " + $_.Exception.Message)
    return 1
  } finally {
    foreach ($f in @($out, $err, $codeFile)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
  }
}

Say 'self-test start'
$docCode = Invoke-Bounded 'doctor' $DoctorTimeoutSec 'doctor'
$taCode = Invoke-Bounded 'testall' $TestAllTimeoutSec 'testall'
$code = if ($docCode -eq 0 -and $taCode -eq 0) { 0 } else { 1 }
Say ("self-test done exit={0}" -f $code)
exit $code
