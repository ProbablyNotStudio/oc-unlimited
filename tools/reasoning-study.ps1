<#
  reasoning-study.ps1 - deeper companion to reasoning-bench.ps1.

  Benchmarks reasoning effort as an economic decision, not a single A/B:

    - 12 fixed tasks, 6 Roblox/Luau and 6 everyday, each tagged basic or
      planning so you can see where effort actually buys accuracy.
    - Deterministic rubrics (required/forbidden regexes, exact JSON, bullet
      counts). No judge model: LLM judges have a documented pro-reasoning bias.
    - Per request: latency, completion tokens, reasoning tokens, visible
      tokens, finish_reason, attempts, outcome.
    - Reports pass rate with Wilson 95% interval, p50/p95 latency, reasoning
      share of the completion budget against the provider's documented effort
      ratios, truncation rate, reasoning-token variance, basic vs planning
      tiers, and a modelled "start low, escalate on failure" policy compared
      with fixed high effort.

  Reasoning tokens count against max_tokens, so a small -MaxTokens starves the
  answer at high effort. Use 0 (task defaults) to measure the product, or a
  large cap to measure quality alone.

  Usage:
    powershell -File tools\reasoning-study.ps1 -DryRun
    powershell -File tools\reasoning-study.ps1
    powershell -File tools\reasoning-study.ps1 -Efforts low,medium,high -Runs 3
    powershell -File tools\reasoning-study.ps1 -Efforts none,minimal,low,medium,high,xhigh,max -Only daily-json -Runs 1
    powershell -File tools\reasoning-study.ps1 -MaxTokens 2600 -Efforts low,high
    powershell -File tools\reasoning-study.ps1 -System 'Be terse. No planning. Answer with the code only.'

  Results: .usage-bench\study-<stamp>.jsonl + .md (gitignored)
#>
[CmdletBinding()]
param(
  [string]$Root,
  [string]$ApiBase = 'http://127.0.0.1:8080',
  [string]$Model = 'deepseek-v4.1-flash-free',
  [string[]]$Efforts = @('low', 'medium', 'high'),
  [int]$Runs = 2,
  [int]$MaxAttempts = 4,
  [int]$MaxTokens = 0,
  [string]$Only = '',
  [string]$System = '',
  # Re-render the report from a previous .jsonl without sending new requests.
  [string]$FromJsonl = '',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# -File passes "low,high" as one string.
$Efforts = @($Efforts | ForEach-Object { ([string]$_) -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Efforts.Count -eq 0) { throw 'no efforts given' }
$validEfforts = @('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')
foreach ($e in $Efforts) {
  if ($validEfforts -notcontains $e.ToLowerInvariant()) { throw "unknown reasoning effort '$e'" }
}

# Documented share of the output budget each level may spend on reasoning.
$effortRatio = @{ none = 0.0; minimal = 0.10; low = 0.20; medium = 0.50; high = 0.80; xhigh = 0.95; max = 0.95 }

if (-not $Root -or -not (Test-Path -LiteralPath $Root)) {
  $scriptDir = $PSScriptRoot
  if (-not $scriptDir -and $MyInvocation.MyCommand.Path) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
  if (-not $scriptDir) { throw 'Cannot determine project root; pass -Root.' }
  $Root = Split-Path -Parent $scriptDir
}
$Root = (Resolve-Path -LiteralPath $Root).Path

$ServerKey = ''
$cfgPath = Join-Path $Root 'config.json'
if (Test-Path -LiteralPath $cfgPath) {
  try { $ServerKey = [string]((Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).server_keys | Select-Object -First 1) } catch {}
}
if (-not $ServerKey) { $ServerKey = 'local-test-key' }

$benchDir = Join-Path $Root '.usage-bench'
New-Item -ItemType Directory -Force -Path $benchDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonl = Join-Path $benchDir ("study-$stamp.jsonl")
$report = Join-Path $benchDir ("study-$stamp.md")
$utf8 = New-Object System.Text.UTF8Encoding($false)

# ---------------------------------------------------------------- task set
# Tier 'basic' = a competent answer is short and local.
# Tier 'planning' = the answer needs design decisions before code.
$tasks = @(
  @{
    Id = 'rbx-remote'; Kind = 'roblox'; Tier = 'basic'; MaxTokens = 1100
    Prompt = @'
Write a Roblox Luau server script for ServerScriptService. It creates a RemoteEvent named "BuyItem" and handles OnServerEvent. Validate that the item id is a string and is present in an allowlist table, enforce a 1 second per-player cooldown using os.clock, and reply to the caller with either success or an error string. Output code only.
'@
    Require = @('Instance\.new\s*\(\s*[''"]RemoteEvent[''"]', 'OnServerEvent', 'os\.clock|tick\(', 'FireClient', '(?i)(allow|valid|item|prices)[A-Za-z_]*\s*=\s*\{')
    Forbid = @('TODO', 'Your code here')
  }
  @{
    Id = 'rbx-datastore'; Kind = 'roblox'; Tier = 'basic'; MaxTokens = 1200
    Prompt = @'
Write a Roblox Luau module that loads and saves a player document with DataStoreService. Use GetAsync and SetAsync inside pcall, retry up to 3 times with a short wait between attempts, and return a default document when the key does not exist. Output code only.
'@
    Require = @('GetDataStore', 'GetAsync', 'SetAsync', 'pcall', '(for\s+\w+\s*=\s*1\s*,|while\s+[^\r\n]*(attempt|retry))')
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-path'; Kind = 'roblox'; Tier = 'basic'; MaxTokens = 1200
    Prompt = @'
Write a Roblox Luau server script where an NPC follows a target player using PathfindingService. Create a path, compute it to the target position, follow every waypoint with the Humanoid MoveTo, and stop cleanly if the path status is not success. Output code only.
'@
    Require = @('PathfindingService', '(CreatePath|FindPathAsync)', 'ComputeAsync', 'MoveTo', 'Humanoid', '(PathStatus|Status)')
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-bugfix'; Kind = 'roblox'; Tier = 'basic'; MaxTokens = 900
    Prompt = @'
This Roblox Luau function crashes for some players:

local function addCoins(player, amount)
  local stats = player:FindFirstChild("leaderstats")
  local coins = stats and stats:FindFirstChild("Coins")
  coins.Value = coins.Value + amount
end

Explain in one short paragraph why it can fail, then give the fixed function. Keep it brief.
'@
    Require = @('nil', 'if\s+[^\r\n]*coins', 'return', 'coins\.Value')
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-tokenbucket'; Kind = 'roblox'; Tier = 'planning'; MaxTokens = 2600
    Prompt = @'
Design a server-authoritative purchase flow for a Roblox experience that must survive spam and duplicate replies. Requirements: per-player token bucket rate limit, RemoteEvent argument validation, persistence to DataStore with retry, and idempotency so a retried request cannot charge twice. State the invariants in three bullets, then give the Luau server code.
'@
    Require = @('(?i)token bucket|bucket', '(?i)idempot', 'DataStore', 'pcall', '(?i)retry|backoff', '(?i)validat|type\s*\(', '(?i)invariant|must never|guarantee')
    Forbid = @('TODO')
  }
  @{
    Id = 'rbx-refactor'; Kind = 'roblox'; Tier = 'planning'; MaxTokens = 1200
    Prompt = @'
Refactor this Roblox Luau block to guard clauses with no nesting deeper than one level, and make the reward table driven instead of a chain of ifs. Keep behavior identical and say in one line what you changed.

local function grant(player, kind)
  if player then
    if player.Parent then
      if kind == "coins" then player.leaderstats.Coins.Value += 100
      elseif kind == "gems" then player.leaderstats.Gems.Value += 5
      elseif kind == "xp" then player.leaderstats.XP.Value += 20
      end
    end
  end
end
'@
    Require = @('return', '(?i)(table|Map|lookup|rewards?\s*=\s*\{)', 'Func|function', '(?i)guard|early', 'coins|gems|xp')
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-json'; Kind = 'daily'; Tier = 'basic'; MaxTokens = 700; Validate = 'json'
    Prompt = @'
Transform this JSON:

[{"name":"a","qty":2,"price":3.5},{"name":"b","qty":1,"price":4}]

Return only a JSON array with the same objects plus "total" (qty*price) and "expensive" (total > 5). No prose, no code fence.
'@
    Expected = @(
      [pscustomobject]@{ name = 'a'; total = 7.0; expensive = $true }
      [pscustomobject]@{ name = 'b'; total = 4.0; expensive = $false }
    )
    Require = @(); Forbid = @()
  }
  @{
    Id = 'daily-ps'; Kind = 'daily'; Tier = 'basic'; MaxTokens = 900
    Prompt = @'
Write a PowerShell script that recursively finds files larger than 100 MB under C:\Data, then prints each full path and its size in MB rounded to one decimal, largest first. Output the script only.
'@
    Require = @('Get-ChildItem', '-Recurse', 'Where-Object', 'Length', '(100MB|104857600)', 'Sort-Object', '(Select-Object|ForEach-Object)')
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-debug'; Kind = 'daily'; Tier = 'basic'; MaxTokens = 900
    Prompt = @'
A PowerShell script fails with "Cannot index into a null array" on this line:

$items = Get-ChildItem -Path $dir -Filter *.log
Write-Host $items[0].FullName

State the root cause and give a corrected version. Be concise.
'@
    Require = @('(null|empty)', 'Count', 'if\s*\(', 'Get-ChildItem')
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-summarize'; Kind = 'daily'; Tier = 'basic'; MaxTokens = 700; Validate = 'bullets'
    Prompt = @'
Incident note: The nightly sync failed twice because the upstream API timed out after 30 seconds. The client retried immediately, which amplified load and triggered rate limits. We will add exponential backoff with jitter, raise the timeout to 60 seconds, and alert when a run exceeds 10 minutes. Owner: platform team. Review date: Friday.

Summarize as exactly three "- " bullets covering cause, fix, and owner. Then add one line starting with "Action:" with the single next step. Nothing else.
'@
    Bullets = 3; ActionLine = $true
    Require = @('(?i)backoff', '(?i)timeout', '(?i)platform')
    Forbid = @()
  }
  @{
    Id = 'daily-runbook'; Kind = 'daily'; Tier = 'planning'; MaxTokens = 2400
    Prompt = @'
You must deploy three services (api, worker, web) into a 20 minute window. api and worker share a Redis cache with a changed key schema in this release. Each service restarts rolling through the load balancer. Write an ordered runbook: numbered steps, a rollback for every step, the health gate you check before moving on, and name the single riskiest step and why. Be compact.
'@
    Require = @('(?i)1[\.\)]', '(?i)rollback|revert|undeploy', '(?i)health|readiness|probe|gate', '(?i)riskiest|highest risk', '(?i)cache|redis', '(?i)order|first|before')
    Forbid = @('TODO')
  }
  @{
    Id = 'daily-sql'; Kind = 'daily'; Tier = 'planning'; MaxTokens = 1200
    Prompt = @'
Schema: orders(id, customer_id, created_at, total_cents, status), order_items(order_id, sku, qty, unit_cents), customers(id, email, country).

Write one query returning, for each country, the number of customers who placed at least one paid order in 2025 and their total paid revenue, highest revenue first. Then explain which index you would add and why. Output the query first, then two or three sentences.
'@
    Require = @('(?i)select', '(?i)join', '(?i)2025', '(?i)group\s+by', '(?i)sum\s*\(', '(?i)index', '(?i)country')
    Forbid = @('TODO')
  }
)

if ($Only) { $tasks = @($tasks | Where-Object { $_.Id -match $Only }) }
if ($tasks.Count -eq 0) { throw "no tasks match -Only '$Only'" }
if ($MaxTokens -gt 0) { foreach ($t in $tasks) { $t.MaxTokens = $MaxTokens } }

# ---------------------------------------------------------------- scoring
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
  $validatorName = ''
  $validator = $true
  if ($task.Validate -eq 'json') { $validatorName = 'json'; $validator = Test-JsonTask $task $clean }
  elseif ($task.Validate -eq 'bullets') { $validatorName = 'bullets'; $validator = Test-BulletTask $task $clean }
  return [pscustomobject]@{
    hits = $hits
    required = @($task.Require).Count
    forbidden = @($bad).Count
    missed = @($missed)
    validator = $validatorName
    validatorOk = $validator
    pass = [bool](($hits -eq @($task.Require).Count) -and ($bad.Count -eq 0) -and $validator)
  }
}

# ---------------------------------------------------------------- transport
function Invoke-Chat([string]$effort, $task) {
  $messages = @()
  if ($System) { $messages += @{ role = 'system'; content = $System } }
  $messages += @{ role = 'user'; content = [string]$task.Prompt }
  $payload = @{
    model = $Model
    stream = $false
    temperature = 0.3
    max_tokens = [int]$task.MaxTokens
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

  $content = ''; $reasoning = ''; $finish = ''
  $ct = $null; $rt = $null
  if ($body) {
    try {
      $j = $body | ConvertFrom-Json
      if ($j.choices -and @($j.choices).Count -gt 0) {
        $msg = $j.choices[0].message
        if ($msg) {
          $content = [string]$msg.content
          if ($msg.PSObject.Properties.Name -contains 'reasoning_content') { $reasoning = [string]$msg.reasoning_content }
        }
        $finish = [string]$j.choices[0].finish_reason
      }
      if ($j.usage) {
        $ct = $j.usage.completion_tokens
        if ($j.usage.PSObject.Properties.Name -contains 'completion_tokens_details' -and $j.usage.completion_tokens_details) {
          $rt = $j.usage.completion_tokens_details.reasoning_tokens
        }
      }
    } catch {}
  }
  return [pscustomobject]@{
    Status = $status; Ms = [int]$sw.ElapsedMilliseconds; Content = $content; Reasoning = $reasoning
    Finish = $finish; CompletionTokens = $ct; ReasoningTokens = $rt; Error = $err
  }
}

# ---------------------------------------------------------------- run
$rows = New-Object System.Collections.Generic.List[object]
$total = $tasks.Count * $Efforts.Count * $Runs
Write-Host ("reasoning study: model={0} efforts={1} runs={2} tasks={3} requests={4}" -f $Model, ($Efforts -join ','), $Runs, $tasks.Count, $total)
if ($System) { Write-Host ("system prompt: " + ($System -replace "`r?`n", ' ')) }
if ($DryRun) {
  foreach ($t in $tasks) {
    Write-Host ("  {0,-16} {1,-7} {2,-9} max_tokens={3,-5} require={4}" -f $t.Id, $t.Kind, $t.Tier, $t.MaxTokens, @($t.Require).Count)
  }
  Write-Host ("dry run: {0} requests would be sent" -f $total)
  return
}

if ($FromJsonl) {
  if (-not (Test-Path -LiteralPath $FromJsonl)) { throw "jsonl not found: $FromJsonl" }
  $loaded = 0
  foreach ($line in @(Get-Content -LiteralPath $FromJsonl)) {
    if (-not $line.Trim()) { continue }
    try { $r = $line | ConvertFrom-Json } catch { continue }
    [void]$rows.Add($r)
    $loaded++
  }
  if ($loaded -eq 0) { throw "no rows in $FromJsonl" }
  # Derive the run shape from the data so the header stays truthful.
  $Efforts = @($rows | ForEach-Object { [string]$_.effort } | Select-Object -Unique)
  # Index the list directly: @($list)[0] throws "Argument types do not match"
  # on a generic List[object] under Windows PowerShell 5.1.
  $Model = [string]$rows[0].model
  $Runs = (@($rows | ForEach-Object { [int]$_.run }) | Measure-Object -Maximum).Maximum
  $tasks = @($rows | Group-Object task | ForEach-Object {
    [pscustomobject]@{
      Id = $_.Name
      Tier = [string]$_.Group[0].tier
      Kind = [string]$_.Group[0].kind
      MaxTokens = [int]$_.Group[0].max_tokens
    }
  })
  $total = $rows.Count
  # Point the report header at the file that was actually read.
  $jsonl = (Resolve-Path -LiteralPath $FromJsonl).Path
  $report = Join-Path $benchDir ("study-rerender-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".md")
  Write-Host ("re-render: {0} rows from {1}" -f $loaded, (Split-Path -Leaf $jsonl))
} else {
foreach ($effort in $Efforts) {
  foreach ($task in $tasks) {
    for ($run = 1; $run -le $Runs; $run++) {
      $attempt = 0
      $res = $null
      do {
        $attempt++
        $res = Invoke-Chat $effort $task
        # Any 200 is a real answer. An empty body at 200 means the model spent the
        # whole budget reasoning, which is a scoring failure, not a transport one,
        # so it is not retried (the same cap would truncate again).
        if ($res.Status -eq 200) { break }
        if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds (5 * $attempt) }
      } while ($attempt -lt $MaxAttempts)

      $answered = ($res.Status -eq 200)
      $blank = [bool]($answered -and $res.Content.Trim() -eq '')
      $score = Measure-Task $task $res.Content
      $outcome = 'error'
      if ($answered) { if ($score.pass) { $outcome = 'pass' } else { $outcome = 'fail' } }

      $visible = $null
      if ($null -ne $res.CompletionTokens -and $null -ne $res.ReasoningTokens) {
        $visible = [int]$res.CompletionTokens - [int]$res.ReasoningTokens
      }
      $truncated = [bool]($res.Finish -eq 'length' -or ($null -ne $res.CompletionTokens -and [int]$res.CompletionTokens -ge [int]$task.MaxTokens))

      $row = [pscustomobject]@{
        ts = (Get-Date).ToString('o'); model = $Model; effort = $effort
        task = $task.Id; kind = $task.Kind; tier = $task.Tier; run = $run
        status = $res.Status; attempts = $attempt; ms = $res.Ms; outcome = $outcome
        max_tokens = [int]$task.MaxTokens; system_len = $System.Length
        completion_tokens = $res.CompletionTokens; reasoning_tokens = $res.ReasoningTokens; visible_tokens = $visible
        finish = $res.Finish; truncated = $truncated; blank = $blank
        chars = $res.Content.Length; reasoning_chars = $res.Reasoning.Length
        hits = $score.hits; required = $score.required; forbidden = $score.forbidden
        missed = @($score.missed); validator = $score.validator; validator_ok = $score.validatorOk
        error = $res.Error
        content = $(if ($res.Content.Length -gt 1200) { $res.Content.Substring(0, 1200) } else { $res.Content })
      }
      [IO.File]::AppendAllText($jsonl, ($row | ConvertTo-Json -Compress -Depth 6) + "`n", $utf8)
      [void]$rows.Add($row)

      $tag = 'error'
      if ($outcome -eq 'pass') { $tag = 'PASS' } elseif ($outcome -eq 'fail') { $tag = 'fail' }
      if ($blank) { $tag = 'blank' }
      $rtShow = ''
      if ($null -ne $res.ReasoningTokens) { $rtShow = $res.ReasoningTokens }
      Write-Host ("  {0,-7} {1,-16} r{2} {3,6} ms tok={4,-5} reason={5,-5} {6}" -f $effort, $task.Id, $run, $res.Ms, $res.CompletionTokens, $rtShow, $tag)
      if ($outcome -eq 'error' -and $res.Status) {
        Write-Host ("          http {0}: {1}" -f $res.Status, (($res.Error -replace '\s+', ' ').Trim()))
      }
    }
  }
}
}

# ---------------------------------------------------------------- statistics
function Get-Wilson([double]$p, [int]$n) {
  if ($n -le 0) { return @(0.0, 0.0) }
  $z = 1.96
  $denom = 1.0 + ($z * $z / $n)
  $center = ($p + ($z * $z / (2.0 * $n))) / $denom
  $margin = ($z * [Math]::Sqrt(($p * (1.0 - $p) / $n) + ($z * $z / (4.0 * $n * $n)))) / $denom
  return @([Math]::Max(0.0, $center - $margin), [Math]::Min(1.0, $center + $margin))
}

function Get-Percentile($values, [double]$pct) {
  $a = @($values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ } | Sort-Object)
  if ($a.Count -eq 0) { return 0 }
  if ($a.Count -eq 1) { return [Math]::Round($a[0], 1) }
  $idx = [int][Math]::Ceiling($pct * $a.Count) - 1
  if ($idx -lt 0) { $idx = 0 }
  if ($idx -ge $a.Count) { $idx = $a.Count - 1 }
  return [Math]::Round($a[$idx], 1)
}

function Get-Mean($values) {
  $a = @($values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
  if ($a.Count -eq 0) { return 0 }
  return [Math]::Round((($a | Measure-Object -Average).Average), 1)
}

function Get-Cv($values) {
  $a = @($values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
  if ($a.Count -lt 2) { return 0 }
  $m = ($a | Measure-Object -Average).Average
  if ($m -le 0) { return 0 }
  $sd = [Math]::Sqrt((($a | ForEach-Object { ($_ - $m) * ($_ - $m) } | Measure-Object -Sum).Sum) / ($a.Count - 1))
  return [Math]::Round(100.0 * $sd / $m, 1)
}

function Stat-Rows($subset, [string]$label) {
  $all = @($subset)
  $valid = @($all | Where-Object { $_.outcome -ne 'error' })
  $pass = @($valid | Where-Object { $_.outcome -eq 'pass' }).Count
  $p = 0.0
  if ($valid.Count -gt 0) { $p = [double]$pass / [double]$valid.Count }
  $ci = Get-Wilson $p $valid.Count
  $completions = @($valid | ForEach-Object { $_.completion_tokens })
  $reasoning = @($valid | ForEach-Object { $_.reasoning_tokens })
  $share = 0.0
  if ((Get-Mean $completions) -gt 0) { $share = [Math]::Round(100.0 * (Get-Mean $reasoning) / (Get-Mean $completions), 1) }
  return [pscustomobject]@{
    Label = $label
    N = $all.Count
    Valid = $valid.Count
    Errors = ($all.Count - $valid.Count)
    Pass = $pass
    PassPct = [Math]::Round(100.0 * $p, 1)
    CiLow = [Math]::Round(100.0 * $ci[0], 1)
    CiHigh = [Math]::Round(100.0 * $ci[1], 1)
    P50 = (Get-Percentile @($valid | ForEach-Object { $_.ms }) 0.50)
    P95 = (Get-Percentile @($valid | ForEach-Object { $_.ms }) 0.95)
    MeanMs = (Get-Mean @($valid | ForEach-Object { $_.ms }))
    MeanCompletion = (Get-Mean $completions)
    MeanReasoning = (Get-Mean $reasoning)
    ReasoningShare = $share
    ReasoningCv = (Get-Cv $reasoning)
    Truncated = @($valid | Where-Object { $_.truncated }).Count
    Empty = @($valid | Where-Object { $_.blank }).Count
    EmptyBudget = @($valid | Where-Object { $_.blank -and $_.finish -eq 'length' }).Count
    EmptyTool = @($valid | Where-Object { $_.blank -and $_.finish -eq 'tool_calls' }).Count
    Failed = ($valid.Count - $pass)
  }
}

$byEffort = @()
foreach ($e in $Efforts) { $byEffort += Stat-Rows @($rows | Where-Object { $_.effort -eq $e }) $e }

$byTier = @()
foreach ($e in $Efforts) {
  foreach ($tier in @('basic', 'planning')) {
    $subset = @($rows | Where-Object { $_.effort -eq $e -and $_.tier -eq $tier })
    if ($subset.Count) { $byTier += Stat-Rows $subset ("{0}/{1}" -f $e, $tier) }
  }
}

$byTask = @()
foreach ($e in $Efforts) {
  foreach ($t in $tasks) {
    $subset = @($rows | Where-Object { $_.effort -eq $e -and $_.task -eq $t.Id })
    if ($subset.Count) { $byTask += Stat-Rows $subset ("{0}/{1}" -f $e, $t.Id) }
  }
}

# Modelled escalation: try the cheapest level first, pay for a higher level only
# when the cheap attempt failed. Uses the observed pass and cost rates.
$policy = @()
if (($Efforts -contains 'low') -and ($Efforts -contains 'high')) {
  $lowStat = $byEffort | Where-Object { $_.Label -eq 'low' }
  $highStat = $byEffort | Where-Object { $_.Label -eq 'high' }
  $lowP = 0.0; $highP = 0.0
  if ($lowStat.Valid) { $lowP = [double]$lowStat.Pass / [double]$lowStat.Valid }
  if ($highStat.Valid) { $highP = [double]$highStat.Pass / [double]$highStat.Valid }
  $escP = $lowP + ((1.0 - $lowP) * $highP)
  $escMs = $lowStat.MeanMs + ((1.0 - $lowP) * $highStat.MeanMs)
  $escTok = $lowStat.MeanCompletion + ((1.0 - $lowP) * $highStat.MeanCompletion)
  $policy += [pscustomobject]@{ Name = 'fixed low'; PassPct = [Math]::Round(100.0 * $lowP, 1); MeanMs = $lowStat.MeanMs; MeanTokens = $lowStat.MeanCompletion }
  $policy += [pscustomobject]@{ Name = 'fixed high'; PassPct = [Math]::Round(100.0 * $highP, 1); MeanMs = $highStat.MeanMs; MeanTokens = $highStat.MeanCompletion }
  $policy += [pscustomobject]@{ Name = 'low, escalate on fail'; PassPct = [Math]::Round(100.0 * $escP, 1); MeanMs = [Math]::Round($escMs, 1); MeanTokens = [Math]::Round($escTok, 1) }
}

# ---------------------------------------------------------------- report
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('# Reasoning effort study')
[void]$sb.AppendLine('')
[void]$sb.AppendLine(('generated: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')))
[void]$sb.AppendLine(('model: `{0}`   efforts: {1}   runs/task: {2}   tasks: {3}   requests: {4}' -f $Model, ($Efforts -join ', '), $Runs, $tasks.Count, $total))
[void]$sb.AppendLine(('api: {0}   raw: `{1}`' -f $ApiBase, (Split-Path -Leaf $jsonl)))
if ($FromJsonl) { [void]$sb.AppendLine('note: re-rendered from an existing result file; no new requests were sent.') }
if ($System) { [void]$sb.AppendLine(('system prompt: `{0}`' -f ($System -replace "`r?`n", ' '))) }
[void]$sb.AppendLine('')

[void]$sb.AppendLine('## Effort level vs reasoning budget')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Documented share of `max_tokens` a level may spend on reasoning, next to the measured share.')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort | documented budget | measured reasoning share | mean reasoning tokens | reasoning CV |')
[void]$sb.AppendLine('|---|---|---|---|---|')
foreach ($s in $byEffort) {
  $ratio = $effortRatio[$s.Label]
  if ($null -eq $ratio) { $ratio = 0.0 }
  [void]$sb.AppendLine(('| {0} | {1}% | {2}% | {3} | {4}% |' -f $s.Label, [Math]::Round(100.0 * $ratio, 0), $s.ReasoningShare, $s.MeanReasoning, $s.ReasoningCv))
}
[void]$sb.AppendLine('')

[void]$sb.AppendLine('## Leaderboard')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort | pass | pass % (95% CI) | errors | empty | p50 ms | p95 ms | mean tokens | truncated | failed |')
[void]$sb.AppendLine('|---|---|---|---|---|---|---|---|---|---|')
foreach ($s in $byEffort) {
  [void]$sb.AppendLine(('| {0} | {1}/{2} | {3}% ({4}-{5}) | {6} | {7} | {8} | {9} | {10} | {11} | {12} |' -f $s.Label, $s.Pass, $s.Valid, $s.PassPct, $s.CiLow, $s.CiHigh, $s.Errors, $s.Empty, $s.P50, $s.P95, $s.MeanCompletion, $s.Truncated, $s.Failed))
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('`empty` counts responses that came back with no visible text: either the model spent the whole token budget on reasoning (`finish_reason: length`, billed anyway) or it emitted a tool call that no tool could answer (`finish_reason: tool_calls`). Both are counted as failed answers, not as transport errors.')
[void]$sb.AppendLine('')

[void]$sb.AppendLine('## Basic vs planning')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort/tier | pass | pass % | p50 ms | mean reasoning |')
[void]$sb.AppendLine('|---|---|---|---|---|')
foreach ($s in $byTier) { [void]$sb.AppendLine(('| {0} | {1}/{2} | {3}% | {4} | {5} |' -f $s.Label, $s.Pass, $s.Valid, $s.PassPct, $s.P50, $s.MeanReasoning)) }
[void]$sb.AppendLine('')

[void]$sb.AppendLine('## Per task')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| effort/task | pass | errors | p50 ms | mean tokens | mean reasoning | truncated |')
[void]$sb.AppendLine('|---|---|---|---|---|---|---|')
foreach ($s in $byTask) { [void]$sb.AppendLine(('| {0} | {1}/{2} | {3} | {4} | {5} | {6} | {7} |' -f $s.Label, $s.Pass, $s.Valid, $s.Errors, $s.P50, $s.MeanCompletion, $s.MeanReasoning, $s.Truncated)) }
[void]$sb.AppendLine('')

if ($policy.Count) {
  [void]$sb.AppendLine('## Effort policy (modelled from the measured rates)')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| policy | expected pass % | mean ms per task | mean tokens per task |')
  [void]$sb.AppendLine('|---|---|---|---|')
  foreach ($p in $policy) { [void]$sb.AppendLine(('| {0} | {1}% | {2} | {3} |' -f $p.Name, $p.PassPct, $p.MeanMs, $p.MeanTokens)) }
  [void]$sb.AppendLine('')
}

$missRows = @($rows | Where-Object { $_.outcome -eq 'fail' })
$emptyRows = @($rows | Where-Object { $_.blank })
if ($emptyRows.Count) {
  [void]$sb.AppendLine('## Empty responses')
  [void]$sb.AppendLine('')
  [void]$sb.AppendLine('| effort | task | run | finish | reasoning tokens | cap | ms |')
  [void]$sb.AppendLine('|---|---|---|---|---|---|---|')
  foreach ($m in $emptyRows) {
    [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $m.effort, $m.task, $m.run, $m.finish, $m.reasoning_tokens, $m.max_tokens, $m.ms))
  }
  [void]$sb.AppendLine('')
}
$errRows = @($rows | Where-Object { $_.outcome -eq 'error' })
if ($missRows.Count) {
  [void]$sb.AppendLine('## Rubric misses')
  [void]$sb.AppendLine('')
  foreach ($m in $missRows) {
    $why = @()
    if ($m.blank) {
      if ($m.finish -eq 'tool_calls') { $why += 'no visible output: the model emitted a tool call although no tool was offered' }
      else { $why += ('no visible output: ' + $m.reasoning_tokens + ' reasoning tokens consumed the whole cap=' + $m.max_tokens) }
    }
    if (@($m.missed).Count) { $why += ('missing ' + (@($m.missed) -join ' | ')) }
    if ($m.forbidden -gt 0) { $why += 'forbidden token' }
    if ($m.validator -and -not $m.validator_ok) { $why += ($m.validator + ' validator failed') }
    if ($m.truncated -and -not $m.blank) { $why += ('truncated at max_tokens=' + $m.max_tokens + ' with ' + $m.reasoning_tokens + ' reasoning tokens') }
    [void]$sb.AppendLine(('- {0} {1} r{2}: {3}' -f $m.effort, $m.task, $m.run, ($why -join '; ')))
  }
  [void]$sb.AppendLine('')
}
if ($errRows.Count) {
  [void]$sb.AppendLine('## Transport errors (excluded from pass rates)')
  [void]$sb.AppendLine('')
  foreach ($m in $errRows) {
    [void]$sb.AppendLine(('- {0} {1} r{2}: http {3} after {4} attempts' -f $m.effort, $m.task, $m.run, $m.status, $m.attempts))
  }
  [void]$sb.AppendLine('')
}

[void]$sb.AppendLine('## Method notes')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('- Scoring is deterministic: required regexes present, no forbidden token, validator (exact JSON, bullet and action count) passes. No judge model is used, because LLM judges have a measured pro-reasoning bias.')
[void]$sb.AppendLine('- A response with no usable answer (quota 429, upstream 502/504, transport) is counted as an error and kept out of the pass-rate denominator.')
[void]$sb.AppendLine('- Reasoning tokens are billed against `max_tokens`. A row is flagged truncated when `finish_reason` is `length` or completion tokens reach the cap.')
[void]$sb.AppendLine('- Pass-rate intervals are Wilson 95%. `reasoning CV` is the coefficient of variation of reasoning tokens: high values mean the same prompt sometimes thinks 10x longer than usual.')
[void]$sb.AppendLine('')

[void]$sb.AppendLine('## What the literature says')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('- **Effort ratios are budget shares, not caps.** OpenRouter documents `high` as roughly 80% of the output limit, `medium` 50%, `low` 20%, `minimal` 10%, `max`/`xhigh` 95%, and warns that when reasoning consumes the whole budget the response comes back `finish_reason: length` with empty content while the reasoning tokens are still billed (<https://openrouter.ai/docs/use-cases/reasoning-tokens>).')
[void]$sb.AppendLine('- **Higher effort can lose tasks that lower effort solved, at up to 42x the cost on easy ones.** Sun et al., *What Effort Level Should I Choose? On the Economics of Reasoning Effort in LLM Agents* (arXiv:2610.34491). Their recommended policy - start at the lowest effort, escalate after a verified failure - is the one modelled above.')
[void]$sb.AppendLine('- **More effort changes accuracy by a few points at most while multiplying time up to 7x** in long-horizon diagnostic agents, and every Pareto-optimal run used a simple harness. Bi et al., arXiv:2610.35767.')
[void]$sb.AppendLine('- **Raising effort increases agreement between models but reduces per-item consistency.** Gorecki and Hardt, arXiv:2610.41691.')
[void]$sb.AppendLine('- **Truncated reasoning can be worse than no reasoning.** DeepSeek-V3.2 scored 53% with reasoning disabled but 17% with chain-of-thought cut to a 50% budget. Su et al., *Broken Chains: The Cost of Incomplete Reasoning in LLMs* (arXiv:2602.14444).')
[void]$sb.AppendLine('- **Explicit token constraints on thinking often fail**, while structural changes such as batch prompting cut reasoning tokens by 76% at equal or better accuracy. Srivastava et al., arXiv:2511.04108.')
[void]$sb.AppendLine('- **Skills move accuracy at every effort level** (4.5 to 18.8 points for weaker executors) but are compiled from verified traces, not from role-play instructions. Chalef et al., arXiv:2611.01386.')
[void]$sb.AppendLine('- **Unrelated decoys in context, README files, or skills can inflate reasoning up to 17x** in coding agents. Kumar et al., *OverThink* (arXiv:2502.02542).')
[void]$sb.AppendLine('- **LLM-as-judge has a strong pro-reasoning bias** (98.3% of pairs versus 55.2% of human votes), so longer answers score better regardless of quality. Zheng et al., arXiv:2611.09061.')
[void]$sb.AppendLine('')

[IO.File]::WriteAllText($report, $sb.ToString(), $utf8)
Write-Host ''
Write-Host $sb.ToString()
Write-Host ("raw: {0}" -f $jsonl)
Write-Host ("report: {0}" -f $report)
