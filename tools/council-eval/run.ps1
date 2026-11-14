param(
  [ValidateSet('baseline', 'council', 'both')][string]$Mode = 'both',
  [int]$Limit = 0,
  [string[]]$Models = @('big-pickle', 'glm-5.3-flash-free', 'flint-40b-free'),
  [string]$BaselineModel = 'big-pickle',
  [string]$OutDir = '',
  [int]$MaxTokens = 1024,
  [int]$TimeoutSec = 300,
  [string]$Ids = '',
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSCommandPath
$repo = Split-Path -Parent (Split-Path -Parent $here)
$council = Join-Path $repo 'tools\council.ps1'
if (-not (Test-Path -LiteralPath $council)) { throw ('council.ps1 not found: ' + $council) }
if (-not $OutDir) { $OutDir = Join-Path $env:TEMP ('council-eval-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

$baseUrl = 'http://127.0.0.1:8080/v1/chat/completions'
$apiKey = 'local-test-key'
$parsed = Get-Content -LiteralPath (Join-Path $here 'gold.json') -Raw | ConvertFrom-Json
$gold = @($parsed)
if ($gold.Count -eq 1 -and $gold[0] -is [System.Array]) { $gold = @($gold[0]) }
if ($Ids) { $gold = @($gold | Where-Object { ([string]$_.id) -match $Ids }) }
if ($Limit -gt 0) { $gold = @($gold | Select-Object -First $Limit) }

function Get-Norm([string]$Text) {
  if (-not $Text) { return '' }
  $t = $Text -replace '(?s)```.*?```', ' '
  $t = $t -replace '`', ''
  $t = $t.ToLowerInvariant()
  $t = $t -replace '\s+', ' '
  return $t.Trim().TrimEnd('.', '!', '?')
}

function Test-Answer($Item, [string]$Text) {
  $n = Get-Norm $Text
  if (-not $n) { return $false }
  $core = $Item.expect -replace '^\^', '' -replace '\$$', ''
  return [bool]([regex]::IsMatch($n, $core, 'IgnoreCase'))
}

function Invoke-Chat([string]$Model, [string]$Prompt) {
  for ($attempt = 0; $attempt -lt 2; $attempt++) {
    $ask = $Prompt
    if ($attempt -gt 0) { $ask = $Prompt + "`n`n(retry attempt 1)" }
    $body = @{
      model = $Model
      messages = @(@{ role = 'user'; content = $ask })
      max_tokens = $MaxTokens
      temperature = 0.2
      stream = $false
      tools = @()
      tool_choice = 'none'
    } | ConvertTo-Json -Depth 6 -Compress
    $bf = Join-Path $env:TEMP ('ce-' + [guid]::NewGuid().ToString('N') + '.json')
    $cf = Join-Path $env:TEMP ('ce-' + [guid]::NewGuid().ToString('N') + '.cfg')
    [IO.File]::WriteAllText($bf, $body, (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($cf, "header = `"Authorization: Bearer $apiKey`"`n", (New-Object Text.UTF8Encoding($false)))
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $raw = & curl.exe -sS --max-time $TimeoutSec -K $cf --data-binary "@$bf" $baseUrl 2>&1
    $sw.Stop()
    Remove-Item -LiteralPath $bf, $cf -Force -ErrorAction SilentlyContinue
    $text = (@($raw) -join "`n")
    $content = ''
    $err = ''
    try {
      $obj = $text | ConvertFrom-Json
      if ($obj.choices -and $obj.choices.Count -gt 0) { $content = [string]$obj.choices[0].message.content }
      if (-not $content -and $obj.error) { $err = [string]$obj.error.message; if (-not $err) { $err = [string]$obj.error } }
    } catch {
      $err = 'unparseable: ' + $text.Substring(0, [Math]::Min(160, $text.Length))
    }
    if ($content) {
      return [pscustomobject]@{ Content = $content; Error = ''; Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1); Answered = $true }
    }
    $limited = $err -match '(?i)free usage limit|rate.?limit|\b429\b'
    if ($limited -and $attempt -eq 0) { Start-Sleep -Seconds 2; continue }
    return [pscustomobject]@{ Content = ''; Error = $err; Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1); Answered = $false }
  }
}

function Get-CouncilAnswer([string]$Dir) {
  $final = Join-Path $Dir 'FINAL.md'
  if (-not (Test-Path $final)) { return '' }
  $md = [IO.File]::ReadAllText($final)
  $m = [regex]::Match($md, '(?s)##\s*Council Response\s*(.*?)(?=\n##\s|\z)')
  if ($m.Success) { return $m.Groups[1].Value }
  return $md
}

$rows = @()
$i = 0
foreach ($item in $gold) {
  $i++
  $label = '[{0}/{1}] {2} ({3})' -f $i, $gold.Count, $item.id, $item.category
  Write-Host $label -ForegroundColor Cyan

  if ($Mode -eq 'baseline' -or $Mode -eq 'both') {
    $r = Invoke-Chat -Model $BaselineModel -Prompt $item.prompt
    $pass = Test-Answer $item $r.Content
    Write-Host ('  baseline  {0,-24} {1,6}s  {2}' -f $BaselineModel, $r.Seconds, $(if ($pass) { 'PASS' } else { 'FAIL' })) -ForegroundColor $(if ($pass) { 'Green' } else { 'Red' })
    $rows += [pscustomobject]@{ id = $item.id; category = $item.category; mode = 'baseline'; pass = $pass; answered = $r.Answered; seconds = $r.Seconds; chars = $r.Content.Length; error = $r.Error; answer = $r.Content }
  }

  if ($Mode -eq 'council' -or $Mode -eq 'both') {
    $safeId = ([string]$item.id) -replace '[^\w\-]', '_'
    $dir = Join-Path $OutDir ('c-' + $safeId)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $log = Join-Path $dir 'run.log'
    $q = $item.prompt.Replace("'", "''")
    $modelList = (@($Models | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ',')
    $runner = Join-Path $dir 'run-council.ps1'
    $code = "& '{0}' -Task custom -Prompt '{1}' -Models @({2}) -MaxTokens {3} -Effort low -ChairmanEffort low -OutDir '{4}'" -f $council, $q, $modelList, $MaxTokens, $dir
    [IO.File]::WriteAllText($runner, $code, (New-Object Text.UTF8Encoding($false)))
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner
    ) -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError ($log + '.err')
    $null = $p.WaitForExit(($TimeoutSec + 120) * 1000)
    if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F | Out-Null }
    $sw.Stop()
    $ans = Get-CouncilAnswer $dir
    $pass = Test-Answer $item $ans
    $err = ''
    if (-not $ans) { $err = 'no FINAL.md answer' }
    Write-Host ('  council   {0,-24} {1,6}s  {2}' -f ('n=' + $Models.Count), [Math]::Round($sw.Elapsed.TotalSeconds, 1), $(if ($pass) { 'PASS' } else { 'FAIL' })) -ForegroundColor $(if ($pass) { 'Green' } else { 'Red' })
    $rows += [pscustomobject]@{ id = $item.id; category = $item.category; mode = 'council'; pass = $pass; answered = ($ans.Length -gt 0); seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1); chars = $ans.Length; error = $err; answer = $ans }
  }
}

$summary = @()
foreach ($mode in @('baseline', 'council')) {
  $set = @($rows | Where-Object { $_.mode -eq $mode })
  if ($set.Count -eq 0) { continue }
  $answered = @($set | Where-Object { $_.answered })
  $passes = @($answered | Where-Object { $_.pass }).Count
  $quota = @($set | Where-Object { -not $_.answered -and $_.error -match '(?i)free usage limit|rate.?limit|\b429\b' }).Count
  $times = @($answered | ForEach-Object { $_.seconds } | Sort-Object)
  $p50 = if ($times.Count -gt 0) { $times[[int][Math]::Floor($times.Count / 2)] } else { 0 }
  $pct = if ($answered.Count -gt 0) { [Math]::Round(100.0 * $passes / $answered.Count, 1) } else { 0 }
  $summary += [pscustomobject]@{
    mode = $mode
    answered = $answered.Count
    correct = $passes
    total = $set.Count
    pct = $pct
    quota_failures = $quota
    p50_seconds = $p50
  }
}

Write-Host ''
$summary | Format-Table -AutoSize | Out-String | Write-Host

$result = [pscustomobject]@{
  created = (Get-Date).ToString('o')
  models = $Models
  baseline = $BaselineModel
  max_tokens = $MaxTokens
  summary = $summary
  rows = $rows
}
$resultPath = Join-Path $OutDir 'results.json'
[IO.File]::WriteAllText($resultPath, ($result | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
if ($Json) { $result | ConvertTo-Json -Depth 6 } else { Write-Host ('results: ' + $resultPath) }
