[CmdletBinding()]
param(
  [string[]]$Path = @(),
  [switch]$Changed,
  [switch]$Filtered,
  [switch]$Noisy,
  [switch]$SkipTests,
  [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $env:TEMP ('bug-hunt-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

if ($Path.Count -eq 0) {
  if ($Changed) {
    $lines = @(& git -C $root status --porcelain 2>$null)
    $Path = @($lines | ForEach-Object {
      $p = $_.Substring(3).Trim()
      if ($p -match ' -> ') { $p = ($p -split ' -> ')[-1] }
      $p.Trim('"')
    } | Where-Object { $_ -match '\.(ps1|mjs|js)$' } | ForEach-Object { Join-Path $root $_ })
  } else {
    $Path = @(Get-ChildItem $root -File -Filter *.ps1 | ForEach-Object FullName)
    $tools = Join-Path $root 'tools'
    if (Test-Path $tools) {
      $Path += @(Get-ChildItem $tools -File -Filter *.ps1 | ForEach-Object FullName)
    }
  }
}
$Path = @($Path | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -Unique)
if ($Path.Count -eq 0) { Write-Host 'bug-hunt: nothing to check'; exit 0 }

$report = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$text) { $report.Add($text) }

Add-Line "# bug-hunt $stamp"
Add-Line ''
Add-Line ('files: {0}' -f $Path.Count)
foreach ($f in $Path) { Add-Line ('  ' + $f) }
Add-Line ''

$parseErrors = @()
foreach ($f in $Path) {
  if ($f -notmatch '\.ps1$') { continue }
  $tokens = $null; $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
  foreach ($e in @($errors)) {
    $parseErrors += [pscustomobject]@{ File = $f; Line = $e.Extent.StartLineNumber; Message = $e.Message }
  }
}

Import-Module PSScriptAnalyzer -ErrorAction Stop
$rules = @(
  'PSAvoidAssignmentToAutomaticVariable'
  'PSUseDeclaredVarsMoreThanAssignments'
  'PSReviewUnusedParameter'
  'PSUseUsingScopeModifierInNewRunspaces'
)
if ($Noisy) { $rules += 'PSAvoidUsingEmptyCatchBlock' }
$findings = @()
foreach ($f in $Path) {
  if ($f -notmatch '\.ps1$') { continue }
  $findings += @(Invoke-ScriptAnalyzer -Path $f -IncludeRule $rules -Severity Error, Warning -ErrorAction SilentlyContinue)
}

$nodeErrors = @()
foreach ($f in $Path) {
  if ($f -notmatch '\.(mjs|js)$') { continue }
  $out = & node --check $f 2>&1
  if ($LASTEXITCODE -ne 0) { $nodeErrors += [pscustomobject]@{ File = $f; Message = (@($out) -join ' ') } }
}

$testFailed = @()
$testSummary = ''
if (-not $SkipTests) {
  $testFile = Join-Path $root 'tests\oc2api.Tests.ps1'
  if (Test-Path $testFile) {
    $name = if ($Filtered) { 'Usque*' } else { $null }
    $params = @{ Script = $testFile; PassThru = $true }
    if ($name) { $params.TestName = $name }
    $r = Invoke-Pester @params
    $testSummary = ('Pester: passed={0} failed={1} total={2} in {3:N2}s' -f $r.PassedCount, $r.FailedCount, $r.TotalCount, $r.Time.TotalSeconds)
    $testFailed = @($r.TestResult | Where-Object { -not $_.Passed })
  } else {
    $testSummary = 'Pester: no tests\oc2api.Tests.ps1'
  }
}

Add-Line '## parse'
if ($parseErrors.Count -eq 0) { Add-Line 'ok' } else {
  foreach ($e in $parseErrors) { Add-Line ('ERROR {0}:{1} {2}' -f $e.File, $e.Line, $e.Message) }
}
Add-Line ''
Add-Line '## analyzer'
if ($findings.Count -eq 0) { Add-Line 'ok' } else {
  foreach ($g in ($findings | Group-Object RuleName | Sort-Object Count -Descending)) {
    Add-Line ('{0} x{1}' -f $g.Name, $g.Count)
  }
  Add-Line ''
  foreach ($f in ($findings | Sort-Object ScriptName, Line)) {
    Add-Line ('{0}:{1} {2}: {3}' -f (Split-Path -Leaf $f.ScriptName), $f.Line, $f.RuleName, ($f.Message -replace '\s+', ' '))
  }
}
Add-Line ''
Add-Line '## node'
if ($nodeErrors.Count -eq 0) { Add-Line 'ok' } else {
  foreach ($e in $nodeErrors) { Add-Line ('ERROR {0}: {1}' -f $e.File, $e.Message) }
}
Add-Line ''
Add-Line '## tests'
Add-Line $testSummary
foreach ($t in $testFailed) {
  Add-Line ('FAIL {0}: {1}' -f $t.Describe, $t.Name)
  if ($t.FailureMessage) { Add-Line ('  ' + (($t.FailureMessage -replace '\s+', ' ')).Substring(0, [Math]::Min(240, ($t.FailureMessage -replace '\s+', ' ').Length))) }
}

$outFile = Join-Path $OutDir 'report.md'
[System.IO.File]::WriteAllLines($outFile, $report, (New-Object System.Text.UTF8Encoding($false)))
$report | ForEach-Object { Write-Host $_ }

$bad = $parseErrors.Count + $nodeErrors.Count + @($findings | Where-Object { $_.Severity -eq 'Error' }).Count + $testFailed.Count
Write-Host ''
Write-Host ('bug-hunt: {0} blocking, report {1}' -f $bad, $outFile)
if ($bad -gt 0) { exit 1 } else { exit 0 }
