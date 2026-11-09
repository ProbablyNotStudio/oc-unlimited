<#
  reasoning-bench.ps1 - compare reasoning effort levels on the local gateway.

  Sends the same task set at each effort level (reasoning_effort is a per-request
  field, so config.json does not change and nothing restarts), then reports
  pass rate, latency, completion tokens and reasoning tokens.

  Tasks cover Roblox Studio / Luau coding and everyday assistant work. Each
  task has a deterministic rubric (required and forbidden regexes) plus optional
  validators (exact JSON, bullet count) so a run is scored without a judge model.

  Usage:
    powershell -File tools\reasoning-bench.ps1
    powershell -File tools\reasoning-bench.ps1 -Efforts low,high -Runs 3
    powershell -File tools\reasoning-bench.ps1 -Only rbx- -DryRun

  Results: .usage-bench\reasoning-<stamp>.jsonl + .md (gitignored)
#>
[CmdletBinding()]
param(
  [string]$Root,
  [string]$ApiBase = 'http://127.0.0.1:8080',
  [string]$Model = 'deepseek-v4.1-flash-free',
  [string[]]$Efforts = @('low', 'high'),
  [int]$Runs = 2,
  [int]$MaxAttempts = 4,
  [string]$Only = '',
  # Overrides every task's max_tokens. Reasoning tokens count against max_tokens,
  # so a small cap truncates high-effort answers; raise it to score quality alone.
  [int]$MaxTokens = 0,
  # Optional system prompt, applied to every request. Use it to test whether a
  # skill / instruction style changes reasoning spend and truncation.
  [string]$System = '',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
# -File passes "low,high" as one string, so split comma lists back into levels.
$Efforts = @($Efforts | ForEach-Object { ([string]$_) -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Efforts.Count -eq 0) { throw 'no efforts given' }
$rest = @('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')
foreach ($e in $Efforts) {
  if ($rest -notcontains $e.ToLowerInvariant()) { throw "unknown reasoning effort '$e'" }
}
if (-not $Root -or -not (Test-Path -LiteralPath $Root)) {
  $scriptDir = $PSScriptRoot
  if (-not $scriptDir -and $MyInvocation.MyCommand.Path) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
  if (-not $scriptDir) { throw 'Cannot determine project root; pass -Root.' }
  $Root = Split-Path -Parent $scriptDir
}
$Root = (Resolve-Path -LiteralPath $Root).Path
$cfgPath = Join-Path $Root 'config.json'

$ServerKey = ''
if (Test-Path -LiteralPath $cfgPath) {
  try { $ServerKey = [string]((Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).server_keys | Select-Object -First 1) } catch {}
}
if (-not $ServerKey) { $ServerKey = 'local-test-key' }

$benchDir = Join-Path $Root '.usage-bench'
New-Item -ItemType Directory -Force -Path $benchDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonl = Join-Path $benchDir ("reasoning-$stamp.jsonl")
$report = Join-Path $benchDir ("reasoning-$stamp.md")
$utf8 = New-Object System.Text.UTF8Encoding($false)

# ---------------------------------------------------------------- task set
$tasks = @(
  @{
    Id = 'rbx-remote'; Kind = 'roblox'; MaxTokens = 1100
    Prompt = @'
Write a Roblox Luau server script for ServerScriptService. It creates a RemoteEvent named "BuyItem" and handles OnServerEvent. Validate that the item id is a string and is present in an allowlist table, enforce a 1 second per-player cooldown using os.clock, and reply to the caller with either success or an error string. Output code only.
'@
    Require = @(
      'Instance\.new\s*\(\s*[''"]RemoteEvent[''"]',
      'OnServerEvent',
      'os\.clock|tick\(',
      'FireClient',
      '(?i)(allow|valid|item|prices)[A-Za-z_]*\s*=\s*\{'
    )
    Forbid = @('TODO', 'Your code here')
  }
  @{
    Id = 'rbx-datastore'; Kind = 'roblox'; MaxTokens = 1200
    Prompt = @'
Write a Roblox Luau module that loads and saves a player document with DataStoreService. Use GetAsync and SetAsync inside pcall, retry up to 3 times with a short wait between attempts, and return a default document when the key does not exist. Output code only.
'@
    Require = @(
      'DataStoreService',
      'GetDataStore',
      'GetAsync',
      'SetAsync',
      'pcall',
      '(for\s+\w+\s*=\s*1\s*,|while\s+[^\r\n]*(attempt|retry))'
    )
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-path'; Kind = 'roblox'; MaxTokens = 1200
    Prompt = @'
Write a Roblox Luau server script where an NPC follows a target player using PathfindingService. Create a path, compute it to the target position, follow every waypoint with the Humanoid MoveTo, and stop cleanly if the path status is not success. Output code only.
'@
    Require = @(
      'PathfindingService',
      '(CreatePath|FindPathAsync)',
      'ComputeAsync',
      'MoveTo',
      'Humanoid',
      '(PathStatus|Status)'
    )
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-bugfix'; Kind = 'roblox'; MaxTokens = 900
    Prompt = @'
This Roblox Luau function crashes for some players:

local function addCoins(player, amount)
  local stats = player:FindFirstChild("leaderstats")
  local coins = stats and stats:FindFirstChild("Coins")
  coins.Value = coins.Value + amount
end

Explain in one short paragraph why it can fail, then give the fixed function. Keep it brief.
'@
    Require = @(
      'nil',
      'if\s+[^\r\n]*coins',
      'return',
      'coins\.Value'
    )
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-json'; Kind = 'daily'; MaxTokens = 700; Validate = 'json'
    Prompt = @'
Transform this JSON:

[{"name":"a","qty":2,"price":3.5},{"name":"b","qty":1,"price":4}]

Return only a JSON array with the same objects plus "total" (qty*price) and "expensive" (total > 5). No prose, no code fence.
'@
    Expected = @(
      [pscustomobject]@{ name = 'a'; total = 7.0; expensive = $true },
      [pscustomobject]@{ name = 'b'; total = 4.0; expensive = $false }
    )
    Require = @(); Forbid = @()
  }
  @{
    Id = 'daily-ps'; Kind = 'daily'; MaxTokens = 900
    Prompt = @'
Write a PowerShell script that recursively finds files larger than 100 MB under C:\Data, then prints each full path and its size in MB rounded to one decimal, largest first. Output the script only.
'@
    Require = @(
      'Get-ChildItem',
      '-Recurse',
      'Where-Object',
      'Length',
      '(100MB|104857600)',
      'Sort-Object',
      '(Select-Object|ForEach-Object)'
    )
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-debug'; Kind = 'daily'; MaxTokens = 900
    Prompt = @'
A PowerShell script fails with "Cannot index into a null array" on this line:

$items = Get-ChildItem -Path $dir -Filter *.log
Write-Host $items[0].FullName

State the root cause and give a corrected version. Be concise.
'@
    Require = @(
      '(null|empty)',
      'Count',
      'if\s*\(',
      'Get-ChildItem'
    )
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-summarize'; Kind = 'daily'; MaxTokens = 700; Validate = 'bullets'
    Prompt = @'
Incident note: The nightly sync failed twice because the upstream API timed out after 30 seconds. The client retried immediately, which amplified load and triggered rate limits. We will add exponential backoff with jitter, raise the timeout to 60 seconds, and alert when a run exceeds 10 minutes. Owner: platform team. Review date: Friday.

Summarize as exactly three "- " bullets covering cause, fix, and owner. Then add one line starting with "Action:" with the single next step. Nothing else.
'@
    Bullets = 3; ActionLine = $true
    Require = @('(?i)backoff', '(?i)timeout', '(?i)platform')
    Forbid = @()
  }
)

if ($Only) { $tasks = @($tasks | Where-Object { $_.Id -match $Only }) }
if ($tasks.Count -eq 0) { throw "no tasks match -Only '$Only'" }
if ($MaxTokens -gt 0) {
  foreach ($t in $tasks) { $t.MaxTokens = $MaxTokens }
}

# ---------------------------------------------------------------- helpers
function Get-JsonAnswer([string]$text) {
  $t = [string]$text
  $t = $t -replace '(?s)^\s*```[A-Za-z]*\s*', ''
  $t = $t -replace '(?s)\s*```\s*$', ''
  $i = $t.IndexOfAny([char[]]@('[', '{'))
  if ($i -lt 0) { return $null }
  $t = $t.Substring($i)
  $j = $t.LastIndexOfAny([char[]]@(']', '}'))
  if ($j -lt 0) { return $null }
  $t = $t.Substring(0, $j + 1)
  try { return ($t | ConvertFrom-Json) } catch { return $null }
}

function Test-JsonTask($task, [string]$text) {
  $got = Get-JsonAnswer $text
  if ($null -eq $got) { return $false }
  $g = @($got); $e = @($task.Expected)
  if ($g.Count -ne $e.Count) { return $false }
  for ($k = 0; $k -lt $e.Count; $k++) {
    if ([string]$g[$k].name -ne [string]$e[$k].name) { return $false }
    try {
      if ([Math]::Abs([double]$g[$k].total - [double]$e[$k].total) -gt 0.001) { return $false }
    } catch { return $false }
    if (([string]$g[$k].expensive).ToLower() -ne ([string]$e[$k].expensive).ToLower()) { return $false }
  }
  return $true
}

function Test-BulletTask($task, [string]$text) {
  $lines = @(([string]$text) -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
  $bullets = @($lines | Where-Object { $_ -match '^\s*-\s+\S' })
  $actions = @($lines | Where-Object { $_ -match '^\s*Action:\s*\S' })
  return ($bullets.Count -eq [int]$task.Bullets -and ((-not $task.ActionLine) -or $actions.Count -eq 1))
}

function Measure-Task($task, [string]$text) {
  $clean = [string]$text
  $hits = 0
  $missed = @()
  foreach ($pat in @($task.Require)) {
    if ($clean -match $pat) { $hits++ } else { $missed += $pat }
  }
  $bad = @()
  foreach ($pat in @($task.Forbid)) {
    if ($clean -match $pat) { $bad += $pat }
  }
  $validator = $true
  $validatorName = ''
  if ($task.Validate -eq 'json') { $validatorName = 'json'; $validator = Test-JsonTask $task $clean }
  elseif ($task.Validate -eq 'bullets') { $validatorName = 'bullets'; $validator = Test-BulletTask $task $clean }
  $pass = ($hits -eq @($task.Require).Count) -and ($bad.Count -eq 0) -and $validator
  return [pscustomobject]@{
    hits = $hits; required = @($task.Require).Count; forbidden = @($bad).Count
    missed = @($missed); validator = $validatorName; validatorOk = $validator; pass = [bool]$pass
  }
}

function Invoke-Chat([string]$effort, $task) {
  $messages = @()
  if ($System) { $messages += @{ role = 'system'; content = $System } }
  $messages += @{ role = 'user'; content = [string]$task.Prompt }
  $payload = @{
    model = $Model; stream = $false; temperature = 0.3; max_tokens = [int]$task.MaxTokens
    reasoning_effort = $effort
    messages = $messages
  } | ConvertTo-Json -Depth 8
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $status = 0; $body = ''; $err = ''
  try {
    $r = Invoke-WebRequest -Uri ($ApiBase + '/v1/chat/completions') -Method Post -ContentType 'application/json' `
      -Headers @{ Authorization = "Bearer $ServerKey" } -Body $payload -UseBasicParsing -TimeoutSec 300
    $sw.Stop()
    $status = [int]$r.StatusCode
    $body = [string]$r.Content
  } catch {
    $sw.Stop()
    $err = $_.Exception.Message
    if ($_.Exception.Response) {
      try { $status = [int]$_.Exception.Response.StatusCode } catch {}
      try {
        $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())
        $body = $sr.ReadToEnd(); $sr.Close()
      } catch {}
    }
  }
  $j = $null
  if ($body) { try { $j = $body | ConvertFrom-Json } catch {} }
  $content = ''
  $reasoning = ''
  $finish = ''
  $ct = $null; $rt = $null
  if ($j -and $j.choices -and @($j.choices).Count -gt 0) {
    $msg = $j.choices[0].message
    if ($msg) {
      $content = [string]$msg.content
      if ($msg.PSObject.Properties.Name -contains 'reasoning_content') { $reasoning = [string]$msg.reasoning_content }
    }
    $finish = [string]$j.choices[0].finish_reason
  }
  if ($j -and $j.usage) {
    $ct = $j.usage.completion_tokens
    if ($j.usage.PSObject.Properties.Name -contains 'completion_tokens_details' -and $j.usage.completion_tokens_details) {
      $rt = $j.usage.completion_tokens_details.reasoning_tokens
    }
  }
  return [pscustomobject]@{
    Status = $status; Ms = [int]$sw.ElapsedMilliseconds; Content = $content; Reasoning = $reasoning
    Finish = $finish; CompletionTokens = $ct; ReasoningTokens = $rt; Error = $err; Raw = $body
  }
}

# ---------------------------------------------------------------- run
$rows = New-Object System.Collections.Generic.List[object]
Write-Host ("reasoning bench: model={0} efforts={1} runs={2} tasks={3}" -f $Model, ($Efforts -join ','), $Runs, $tasks.Count)
if ($System) { Write-Host ("system prompt: " + ($System -replace "`r?`n", ' ')) }
if ($DryRun) {
  foreach ($t in $tasks) { Write-Host ("  {0,-16} {1,-7} max_tokens={2} require={3}" -f $t.Id, $t.Kind, $t.MaxTokens, @($t.Require).Count) }
  Write-Host ("dry run: {0} requests would be sent" -f ($tasks.Count * $Efforts.Count * $Runs))
  return
}

foreach ($effort in $Efforts) {
  foreach ($task in $tasks) {
    for ($run = 1; $run -le $Runs; $run++) {
      $attempt = 0
      $res = $null
      do {
        $attempt++
        $res = Invoke-Chat $effort $task
        $usable = ($res.Status -eq 200 -and $res.Content.Trim() -ne '')
        if ($usable) { break }
        if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds (5 * $attempt) }
      } while ($attempt -lt $MaxAttempts)

      # An infrastructure failure (quota 429, upstream 502/504, transport) is not
      # a model-quality answer, so it is reported as "error" and kept out of the
      # pass-rate denominator instead of being scored as a wrong answer.
      $usable = ($res.Status -eq 200 -and $res.Content.Trim() -ne '')
      $score = Measure-Task $task $res.Content
      $outcome = if (-not $usable) { 'error' } elseif ($score.pass) { 'pass' } else { 'fail' }
      $row = [pscustomobject]@{
        ts = (Get-Date).ToString('o'); model = $Model; effort = $effort; task = $task.Id; kind = $task.Kind; run = $run
        status = $res.Status; attempts = $attempt; ms = $res.Ms; outcome = $outcome
        max_tokens = [int]$task.MaxTokens; system_len = $System.Length
        completion_tokens = $res.CompletionTokens; reasoning_tokens = $res.ReasoningTokens
        finish = $res.Finish; chars = $res.Content.Length; reasoning_chars = $res.Reasoning.Length
        hits = $score.hits; required = $score.required; forbidden = $score.forbidden
        missed = @($score.missed); validator = $score.validator; validator_ok = $score.validatorOk; pass = $score.pass
        error = $res.Error
        content = if ($res.Content.Length -gt 1200) { $res.Content.Substring(0, 1200) } else { $res.Content }
      }
      [IO.File]::AppendAllText($jsonl, ($row | ConvertTo-Json -Compress -Depth 6) + "`n", $utf8)
      [void]$rows.Add($row)
      $tag = switch ($outcome) { 'pass' { 'PASS' } 'fail' { 'fail' } default { 'error' } }
      Write-Host ("  {0,-6} {1,-15} run {2} {3,6} ms  tokens={4,-4} reasoning={5,-4} {6}" -f `
        $effort, $task.Id, $run, $res.Ms, $res.CompletionTokens, $res.ReasoningTokens, $tag)
      if ($outcome -eq 'error' -and $res.Status) {
        Write-Host ("         http {0}: {1}" -f $res.Status, (($res.Error -replace '\s+', ' ').Trim()))
      }
    }
  }
}

# ---------------------------------------------------------------- report
function Stat-Rows($subset, [string]$label) {
  $all = @($subset)
  $n = $all.Count
  $valid = @($all | Where-Object { $_.outcome -ne 'error' })
  $errors = $n - $valid.Count
  $pass = @($valid | Where-Object { $_.outcome -eq 'pass' }).Count
  $ms = @($valid | ForEach-Object { [double]$_.ms })
  $ct = @($valid | Where-Object { $null -ne $_.completion_tokens } | ForEach-Object { [double]$_.completion_tokens })
  $rt = @($valid | Where-Object { $null -ne $_.reasoning_tokens } | ForEach-Object { [double]$_.reasoning_tokens })
  $avg = { param($a) if ($a.Count -eq 0) { 0 } else { [Math]::Round(($a | Measure-Object -Average).Average, 1) } }
  [pscustomobject]@{
    Label = $label; N = $n; Valid = $valid.Count; Errors = $errors; Pass = $pass
    PassPct = if ($valid.Count) { [Math]::Round(100.0 * $pass / $valid.Count, 1) } else { 0 }
    AvgMs = & $avg $ms
    AvgCompletion = & $avg $ct
    AvgReasoning = & $avg $rt
    Failed = ($valid.Count - $pass)
  }
}

$byEffort = @($Efforts | ForEach-Object { $e = $_; Stat-Rows @($rows | Where-Object { $_.effort -eq $e }) $e })
$detail = @()
foreach ($effort in $Efforts) {
  foreach ($task in $tasks) {
    $detail += Stat-Rows @($rows | Where-Object { $_.effort -eq $effort -and $_.task -eq $task.Id }) ("{0}/{1}" -f $effort, $task.Id)
  }
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('# Reasoning effort benchmark')
[void]$sb.AppendLine('')
[void]$sb.AppendLine(('generated: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')))
[void]$sb.AppendLine(('model: `{0}`   efforts: {1}   runs/task: {2}   tasks: {3}' -f $Model, ($Efforts -join ', '), $Runs, $tasks.Count))
[void]$sb.AppendLine(('api: {0}   raw: `{1}`' -f $ApiBase, (Split-Path -Leaf $jsonl)))
if ($System) { [void]$sb.AppendLine(('system prompt: `{0}`' -f ($System -replace "`r?`n", ' '))) }
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Overall by effort')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort | pass | pass % | errors | avg ms | avg completion | avg reasoning | failed |')
[void]$sb.AppendLine('|---|---|---|---|---|---|---|---|')
foreach ($s in $byEffort) {
  [void]$sb.AppendLine(('| {0} | {1}/{2} | {3}% | {4} | {5} | {6} | {7} | {8} |' -f $s.Label, $s.Pass, $s.Valid, $s.PassPct, $s.Errors, $s.AvgMs, $s.AvgCompletion, $s.AvgReasoning, $s.Failed))
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Per task')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort/task | pass | errors | avg ms | avg completion | avg reasoning |')
[void]$sb.AppendLine('|---|---|---|---|---|---|')
foreach ($s in $detail) {
  [void]$sb.AppendLine(('| {0} | {1}/{2} | {3} | {4} | {5} | {6} |' -f $s.Label, $s.Pass, $s.Valid, $s.Errors, $s.AvgMs, $s.AvgCompletion, $s.AvgReasoning))
}
$missRows = @($rows | Where-Object { $_.outcome -eq 'fail' })
if ($missRows.Count) {
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('## Rubric misses')
  [void]$sb.AppendLine('')
  foreach ($m in $missRows) {
    $why = @()
    if (@($m.missed).Count) { $why += ('missing ' + (@($m.missed) -join ' | ')) }
    if ($m.forbidden -gt 0) { $why += 'forbidden token' }
    if ($m.validator -and -not $m.validator_ok) { $why += ($m.validator + ' validator failed') }
    if ($m.finish -eq 'length' -or ($null -ne $m.completion_tokens -and [int]$m.completion_tokens -ge [int]$m.max_tokens)) {
      $why += ('truncated at max_tokens=' + $m.max_tokens)
    }
    [void]$sb.AppendLine(('- {0} {1} run {2}: tokens={3} {4}' -f $m.effort, $m.task, $m.run, $m.completion_tokens, ($why -join '; ')))
  }
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Rubric: every required regex present, no forbidden token, and the task validator (exact JSON, bullet/action count) passes. Rows that returned no usable answer (quota 429, upstream 502/504, transport) are counted as errors, not as wrong answers.')
[IO.File]::WriteAllText($report, $sb.ToString(), $utf8)

Write-Host ''
Write-Host $sb.ToString()
Write-Host ("raw: {0}" -f $jsonl)
