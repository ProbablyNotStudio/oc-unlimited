param(
  [string[]]$Models = @(),
  [ValidateSet('review','math','synth','all')][string]$Task = 'all',
  [int]$MaxTokens = 8192,
  [string]$Effort = 'high',
  [int]$TimeoutSec = 240,
  [int]$Wave = 6,
  [string]$Url = 'http://127.0.0.1:18900/v1/chat/completions',
  [string]$Key = '',
  [string]$OutDir = (Join-Path $env:TEMP ("ofm-bench-" + (Get-Date -Format 'yyyyMMdd-HHmmss')))
)

$ErrorActionPreference = 'Stop'
if (-not $Key) {
  $Key = [string]$env:OC_OFM_KEY
  if (-not $Key) {
    $cfg = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
    if (Test-Path -LiteralPath $cfg) {
      $m = [regex]::Match((Get-Content -LiteralPath $cfg -Raw), '(?s)"our-free-model".*?"apiKey"\s*:\s*"([^"]+)"')
      if ($m.Success) { $Key = $m.Groups[1].Value }
    }
  }
}
if (-not $Key) { throw 'OFM key missing: set OC_OFM_KEY or configure our-free-model in opencode.jsonc' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$chair = @'
You are the chairman of a three-seat council. Decide first, then justify.
Rules: pick one recommendation, name the single strongest disagreement, end with a line "Consensus: High|Partial|Low".
Do not invent facts. Be concise.
'@

$tasks = @{
  review = @{
    Prompt = @'
Seat A: "The retry flag is atomic, so the balance update is safe."
Seat B: "There is a race: the balance is read before the lock and written after it, and the token check happens after the write."
Seat C: "No bug here; the code is fine."

Synthesize the council. What is the correct finding, and which seat is wrong?
'@
    Checks = @(@('race'), @('token|auth'), @('disagree|wrong|incorrect|misleading|not correct'))
  }
  math = @{
    Prompt = @'
The lane has 8 exits. Each egress /64 can serve B free requests per 30 minutes. One exit is replaced every 15 minutes, which yields a fresh /64.

What is the sustainable request rate per hour? Show the arithmetic and one line of conclusion.
'@
    Checks = @(@('4\s*\*?\s*B|4B|4\s*blocks'), @('per hour|/hour|/h\b|hourly'))
  }
  synth = @{
    Prompt = @'
Seat A: "Ship the free lane on Friday; it is reversible and the checks pass."
Seat B: "Do not ship Friday; the rollback was never tested and the owner is away."
Seat C: "Ship, but only after a rollback drill; Friday is fine if the drill passes today."

Synthesize: one recommendation, the strongest dissent, and a consensus level. Under 200 words.
'@
    Checks = @(@('consensus'), @('ship|wait|delay|friday'))
  }
}

if (-not $Models -or $Models.Count -eq 0) {
  $Models = @(
    'kilo-auto/free'
    'nvidia/nemotron-3.5-super-vl:free'
    'stealth/glyph-cluster'
    'baidu/ernie-5.5-flash-preview:free'
    'liquid/lfm-3-1.7b:free'
    'dots-studio/dots-3-note-preview:free'
    'nvidia/nemotron-3.5-lightning:free'
    'cohere/north-mini-code:free'
    'nvidia/nemotron-3-ultra-550b-a55b:free'
    'nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free'
    'openrouter/free'
    'reflection/beam-free'
    'nvidia/nemotron-3.5-lightning-free'
    'workbuddy/deepseek-v4.1-flash'
    'workbuddy/gemini-3.5-flash'
    'workbuddy/hy4-preview'
    'workbuddy/hy4-preview-f'
  )
}

$taskIds = if ($Task -eq 'all') { @('review','math') } else { @($Task) }
$jobs = @()
foreach ($model in $Models) {
  foreach ($id in $taskIds) {
    $spec = $tasks[$id]
    $safe = ($model -replace '[^A-Za-z0-9._-]', '_')
    $out = Join-Path $OutDir ("{0}__{1}.json" -f $safe, $id)
    $bodyFile = Join-Path $OutDir ("{0}__{1}.body.json" -f $safe, $id)
    $body = [ordered]@{
      model = $model
      messages = @(
        @{ role = 'system'; content = $chair }
        @{ role = 'user'; content = $spec.Prompt }
      )
      max_tokens = $MaxTokens
      temperature = 0.2
      reasoning_effort = $Effort
      stream = $false
      tool_choice = 'none'
      tools = @()
    } | ConvertTo-Json -Depth 6 -Compress
    [IO.File]::WriteAllText($bodyFile, $body, (New-Object System.Text.UTF8Encoding($false)))
    $jobs += [pscustomobject]@{ Model = $model; Task = $id; Out = $out; Body = $bodyFile; Checks = $spec.Checks }
  }
}

$worker = {
  param($url, $key, $bodyFile, $out, $timeout)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $hdr = @('-s', '--max-time', "$timeout")
  if ($key) { $hdr += @('-H', "Authorization: Bearer $key") }
  $hdr += @('-H', 'Content-Type: application/json', '--data-binary', "@$bodyFile", $url)
  $raw = & curl.exe @hdr 2>$null
  $sw.Stop()
  $obj = $null
  try { $obj = ($raw | Out-String) | ConvertFrom-Json } catch { }
  $row = [ordered]@{
    seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    http_ok = $false
    content = ''
    finish = ''
    prompt = 0
    completion = 0
    reasoning = 0
    error = ''
  }
  if ($obj -and $obj.choices -and $obj.choices.Count -gt 0) {
    $row.http_ok = $true
    $row.content = [string]$obj.choices[0].message.content
    $row.finish = [string]$obj.choices[0].finish_reason
    if ($obj.usage) {
      $row.prompt = [int]$obj.usage.prompt_tokens
      $row.completion = [int]$obj.usage.completion_tokens
      if ($obj.usage.completion_tokens_details) { $row.reasoning = [int]$obj.usage.completion_tokens_details.reasoning_tokens }
    }
  } elseif ($obj -and $obj.error) {
    $row.error = [string]$obj.error.message
  } else {
    $row.error = ($raw | Out-String).Trim()
    if ($row.error.Length -gt 200) { $row.error = $row.error.Substring(0, 200) }
  }
  [IO.File]::WriteAllText($out, ($row | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
}
$workerText = $worker.ToString()

$results = @()
for ($i = 0; $i -lt $jobs.Count; $i += $Wave) {
  $batch = $jobs[$i..([math]::Min($i + $Wave - 1, $jobs.Count - 1))]
  foreach ($j in $batch) {
    $job = Start-Job -ScriptBlock $worker -ArgumentList $Url, $Key, $j.Body, $j.Out, $TimeoutSec
    $null = Wait-Job $job -Timeout ($TimeoutSec + 60)
    Remove-Job $job -Force
    $row = $null
    if (Test-Path $j.Out) { try { $row = Get-Content $j.Out -Raw | ConvertFrom-Json } catch { } }
    if (-not $row) {
      $row = [pscustomobject]@{ seconds = -1; http_ok = $false; content = ''; finish = ''; prompt = 0; completion = 0; reasoning = 0; error = 'no result' }
    }
    $pass = 0
    foreach ($c in $j.Checks) { if ([string]$row.content -match $c[0]) { $pass++ } }
    $results += [pscustomobject]@{
      model = $j.Model
      task = $j.Task
      sec = $row.seconds
      ok = $row.http_ok
      finish = $row.finish
      words = (@(([string]$row.content) -split '\s+' | Where-Object { $_ }) ).Count
      prompt = $row.prompt
      compl = $row.completion
      reason = $row.reasoning
      rubric = ("{0}/{1}" -f $pass, $j.Checks.Count)
      pass = $pass
      total = $j.Checks.Count
      error = ([string]$row.error)
    }
    Write-Host ("{0,-52} {1,-7} {2,5}s {3,4}w {4,3}/{5} {6}" -f $j.Model, $j.Task, $row.seconds, $results[-1].words, $pass, $j.Checks.Count, $row.finish)
  }
}

$csv = Join-Path $OutDir 'results.csv'
$results | Export-Csv -NoTypeInformation -Path $csv -Encoding UTF8
Write-Host ""
Write-Host "== summary (sorted by pass, then seconds) =="
$results | Sort-Object -Property @{Expression='pass';Descending=$true}, @{Expression='sec';Ascending=$true} |
  Format-Table model, task, sec, words, finish, rubric, prompt, compl, reason -AutoSize | Out-String -Width 220 | Write-Host
Write-Host ("results: {0}" -f $csv)
