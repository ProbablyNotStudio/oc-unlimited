#Requires -Version 5.1
<#
.SYNOPSIS
  Search past OpenCode sessions (FTS5 index built by session-index.mjs).

.EXAMPLE
  .\tools\session-search.ps1 "usque stop lock" -Limit 5
  .\tools\session-search.ps1 "council PromptFile" -Since 7d -Open
  .\tools\session-search.ps1 -Rebuild
  .\tools\session-search.ps1 -Gate
#>
param(
  [Parameter(Position = 0)][string]$Query = '',
  [int]$Limit = 5,
  [string]$Since = '',
  [ValidateSet('', 'assistant', 'user', 'synthetic', 'system', 'compaction')][string]$Type = '',
  [switch]$Summaries,
  [switch]$Open,
  [switch]$Rebuild,
  [switch]$Gate,
  [switch]$Stats
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$mjs = Join-Path $root 'tools\session-index.mjs'
if (-not (Test-Path -LiteralPath $mjs)) { Write-Error "missing $mjs"; exit 1 }

function ConvertTo-Cutoff([string]$Span) {
  if (-not $Span) { return 0 }
  if ($Span -match '^(\d+)\s*([dhm])$') {
    $n = [int]$Matches[1]
    switch ($Matches[2]) {
      'd' { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($n * 86400000) }
      'h' { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($n * 3600000) }
      'm' { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($n * 60000) }
    }
  }
  if ($Span -match '^\d{4}-\d{2}-\d{2}$') {
    return ([DateTimeOffset]::Parse($Span + 'T00:00:00Z')).ToUnixTimeMilliseconds()
  }
  throw "bad -Since '$Span' (use 7d, 24h, 90m, or YYYY-MM-DD)"
}

if ($Rebuild) { & node $mjs --rebuild; exit $LASTEXITCODE }
if ($Gate) { & node $mjs --gate; exit $LASTEXITCODE }
if ($Stats) { & node $mjs --stats; exit $LASTEXITCODE }
if (-not $Query) { Write-Error 'give a query, or -Rebuild / -Gate / -Stats'; exit 1 }

$nodeArgs = @($mjs, '--query', $Query, '--limit', "$Limit")
$cut = ConvertTo-Cutoff $Since
if ($cut -gt 0) { $nodeArgs += @('--since', "$cut") }
if ($Type) { $nodeArgs += @('--type', $Type) }
if ($Summaries) { $nodeArgs += '--summaries' }

$out = & node @nodeArgs
$code = $LASTEXITCODE
$out | ForEach-Object { Write-Host $_ }
if ($Open -and $code -eq 0) {
  $hit = ($out | Select-String -Pattern 'ses_[A-Za-z0-9]+' | Select-Object -First 1)
  if ($hit) {
    $sid = $hit.Matches[0].Value
    Write-Host ''
    Write-Host "resume: opencode --session $sid" -ForegroundColor Cyan
  }
}
exit $code
