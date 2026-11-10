<#
  doc-drift.ps1 - read-only drift check between AGENTS.md claims and the live
  engine constants in oc2api.ps1.

  AGENTS.md is always loaded as the stable reference, so a constant changed in
  oc2api.ps1 without updating the note (or the reverse) is real drift: an agent
  reads the doc, acts on the old number, and gets a surprising result. This
  asserts the number and the matching sentence together.

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\doc-drift.ps1
    powershell ... -File tools\doc-drift.ps1 -Json
    powershell ... -File tools\doc-drift.ps1 -Root C:\some\copy

  Exit: 0 when no FAIL, 1 when any FAIL.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$agentsPath = Join-Path $Root 'AGENTS.md'
$enginePath = Join-Path $Root 'oc2api.ps1'

$results = New-Object System.Collections.ArrayList
function Add-Result {
    param([string]$Check, [string]$Status, [string]$Detail)
    [void]$results.Add([pscustomobject]@{ check = $Check; status = $Status; detail = $Detail })
}

if (-not (Test-Path -LiteralPath $agentsPath)) { Add-Result 'files' 'FAIL' 'AGENTS.md not found' }
if (-not (Test-Path -LiteralPath $enginePath)) { Add-Result 'files' 'FAIL' 'oc2api.ps1 not found' }
if ($results.Count -gt 0) {
    if ($Json) {
        [pscustomobject]@{ generated = (Get-Date).ToString('o'); fail = 1; warn = 0; pass = 0; results = $results } | ConvertTo-Json -Depth 5
    } else {
        $results | ForEach-Object { Write-Host ("[{0}] {1}: {2}" -f $_.status, $_.check, $_.detail) }
    }
    exit 1
}

$agents = Get-Content -LiteralPath $agentsPath -Raw
$engine = Get-Content -LiteralPath $enginePath -Raw

# name, expected value, literal claim that must exist in AGENTS.md
$expect = @(
    @{ Name = 'InventoryTarget';    Value = 5;     Doc = '`$script:InventoryTarget` (5' },
    @{ Name = 'InventoryLowWater';  Value = 4;     Doc = '`$script:InventoryLowWater` (4' },
    @{ Name = 'InventoryMax';       Value = 50;    Doc = '`$script:InventoryMax` 50' },
    @{ Name = 'GrowBatch';          Value = 5;     Doc = '`$script:GrowBatch` (5' },
    @{ Name = 'InventoryRounds';    Value = 6;     Doc = '`$script:InventoryRounds` (6' },
    @{ Name = 'AuditFreshnessSec';  Value = 900;   Doc = '`$script:AuditFreshnessSec` (15 min' },
    @{ Name = 'BurnCooldownSec';    Value = 600;   Doc = 'burned within the last **10 min**' },
    @{ Name = 'RefillBurnWeight';   Value = 2;     Doc = 'confirmed `429` = +2' },
    @{ Name = 'NetStormLimit';      Value = 3;     Doc = '`$script:NetStormLimit` (3' },
    @{ Name = 'RecycleNetStrikes';  Value = 2;     Doc = '`$script:RecycleNetStrikes` (2' },
    @{ Name = 'DeadAfterErrors';    Value = 3;     Doc = '`$script:DeadAfterErrors` (3' },
    @{ Name = 'QuarantineSec';      Value = 21600; Doc = 'quarantine an account for 6 h' }
)

foreach ($e in $expect) {
    $m = [regex]::Match($engine, ('\$script:' + [regex]::Escape($e.Name) + '\s*=\s*(\d+)'))
    if (-not $m.Success) {
        Add-Result ('constant.' + $e.Name) 'FAIL' 'not found in oc2api.ps1'
        continue
    }
    $actual = [int]$m.Groups[1].Value
    if ($actual -ne [int]$e.Value) {
        Add-Result ('constant.' + $e.Name) 'FAIL' ("engine has {0}, doc contract expects {1}" -f $actual, $e.Value)
    } else {
        Add-Result ('constant.' + $e.Name) 'PASS' ("= {0}" -f $actual)
    }
    if ($agents.IndexOf($e.Doc, [StringComparison]::Ordinal) -lt 0) {
        Add-Result ('doc.' + $e.Name) 'FAIL' ("AGENTS.md lacks: {0}" -f $e.Doc)
    } else {
        Add-Result ('doc.' + $e.Name) 'PASS' 'claim present'
    }
}

# The 2-streak reap rule is prose, not a constant: assert both halves exist.
$rule = @(
    @{ Check = 'rule.429-streak'; Doc = 'two consecutive 429s'; Detail = '2-streak reap rule' },
    @{ Check = 'rule.single-429'; Doc = 'a single 429 only cools'; Detail = 'single 429 cools only' }
)
foreach ($r in $rule) {
    if ($agents.IndexOf($r.Doc, [StringComparison]::Ordinal) -lt 0) {
        Add-Result $r.Check 'FAIL' ("AGENTS.md lacks: {0}" -f $r.Doc)
    } else {
        Add-Result $r.Check 'PASS' $r.Detail
    }
}

$fails = @($results | Where-Object { $_.status -eq 'FAIL' }).Count
$passes = @($results | Where-Object { $_.status -eq 'PASS' }).Count

if ($Json) {
    [pscustomobject]@{
        generated = (Get-Date).ToString('o')
        root      = $Root
        fail      = $fails
        warn      = 0
        pass      = $passes
        results   = $results
    } | ConvertTo-Json -Depth 5
    if ($fails -gt 0) { exit 1 } else { exit 0 }
}

Write-Host ''
Write-Host '== AGENTS.md vs engine constants ==' -ForegroundColor Cyan
foreach ($r in $results) {
    $c = if ($r.status -eq 'FAIL') { 'Red' } else { 'Green' }
    Write-Host ("[{0,-4}] {1,-24} {2}" -f $r.status, $r.check, $r.detail) -ForegroundColor $c
}
Write-Host ''
Write-Host ("summary: {0} pass, {1} fail" -f $passes, $fails) -ForegroundColor $(if ($fails -gt 0) { 'Red' } else { 'Green' })
if ($fails -gt 0) { exit 1 } else { exit 0 }
