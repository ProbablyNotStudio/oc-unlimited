# Run a Pester suite and print only failures plus a one-line summary.
# The library under test writes its own progress with Write-Host; capturing a
# child process is the only way to keep that out of the caller's context while
# still seeing every failure.
# Usage: powershell -NoProfile -File tools\test-quiet.ps1 [-Script <path>]
param(
    [string]$Script = 'tests\oc2api.Tests.ps1',
    [switch]$Worker
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$path = $Script
if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $root $path }
if (-not (Test-Path -LiteralPath $path)) { Write-Output "ERROR|missing test script: $path"; exit 2 }
$path = [IO.Path]::GetFullPath($path)

if (-not $Worker) {
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Worker -Script $path 2>&1
    $code = $LASTEXITCODE
    foreach ($line in $out) {
        if ([string]$line -match '^(FAIL|SUMMARY|ERROR)\|') { Write-Output ([string]$line) }
    }
    exit $code
}

Import-Module Pester -RequiredVersion 3.4.0
$r = Invoke-Pester -Script $path -PassThru -Quiet
$lines = New-Object System.Collections.Generic.List[string]
foreach ($t in $r.TestResult) {
    if (-not $t.Passed) {
        # Pester's failure messages are multi-line; keep the first meaningful
        # line so one failure never floods the output.
        $head = (([string]$t.FailureMessage) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        [void]$lines.Add(('FAIL|{0}|{1}|{2}' -f $t.Describe, $t.Name, $head))
    }
}
[void]$lines.Add(('SUMMARY|failed={0}|total={1}' -f $r.FailedCount, $r.TotalCount))
foreach ($l in $lines) { Write-Output $l }
if ($r.FailedCount -gt 0) { exit 1 }
exit 0
