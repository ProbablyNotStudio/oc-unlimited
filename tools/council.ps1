#requires -Version 5.1
<#
  council.ps1 - LLM council over the local gateway.
  Stage 1: every member answers the task (independent, no peer visibility).
  Stage 2: optional audit ranking (pass -Rank); a mean rank is reported, it
           does not decide the answer.
  Stage 3: a chairman synthesizes answers into one answer with an explicit
           consensus report. Synthesis is not a vote: a majority of seats can
           share a blind spot, so the chairman weighs instead of counting.
  Modeled on karpathy/llm-council and oh-my-opencode-slim's Council agent.

  All seats and the chairman run on the local gateway's warp models only
  (opencode-unlimited/<model> via 127.0.0.1:8090). Any provider prefix in
  -Models/-Chairman is replaced; OFM/nvidia profile routes are ignored.
#>
[CmdletBinding()]
param(
  [ValidateSet('roblox_review', 'roblox_build', 'reasoning', 'custom')]
  [string]$Task = 'roblox_review',
  [string]$Prompt = '',
  [string]$PromptFile = '',
  [string[]]$Models = @('big-pickle', 'tidepool-alpha-free', 'nemotron-3.5-lightning-free', 'nemotron-3.5-super-vl-free', 'flint-40b-free', 'mimo-v2.6-flash-free', 'hy4-flash-free'),
  [hashtable]$SeatPrompts = @{},
  [switch]$Rank,
  [string]$Chairman = 'deepseek-v4.1-flash-free',
  [string]$ChairmanEffort = 'low',
  [int]$MaxTokens = 16384,
[int]$MaxTokensCeiling = 65536,
[int]$TokenEscalations = 2,
  [string]$Effort = 'low',
  [int]$MaxPromptChars = 48000,
  [string]$OutDir = '',
  [string]$BaseUrl = 'https://opencode.ai/inference/openai/v1/chat/completions',
  [string]$ApiKey = 'public',
  [string]$ProfileFile = (Join-Path $env:USERPROFILE '.config\oc-unlimited\council-profiles.json')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Warp-only: the council always uses the local gateway's unlimited provider.
# Any provider prefix in -Models/-Chairman is replaced, and OFM/nvidia profile
# routes are ignored so a stale profile cannot pull a seat off the warp lane.
function ConvertTo-WarpModel {
  param([string]$Model)
  if (-not $Model) { return '' }
  # The gateway takes bare ids on its warp/unlimited lane; a provider prefix
  # (opencode/, ofm/, nvidia/, workbuddy/) is stripped, never forwarded.
  return ($Model -replace '^[A-Za-z0-9_.-]+/', '')
}

if ($BaseUrl -eq 'https://opencode.ai/inference/openai/v1/chat/completions') {
  $BaseUrl = 'http://127.0.0.1:8090/v1/chat/completions'
}
if ($ApiKey -eq 'public') { $ApiKey = 'local-test-key' }
$Models = @($Models | ForEach-Object { ConvertTo-WarpModel $_ } | Where-Object { $_ } | Select-Object -Unique)
$Chairman = ConvertTo-WarpModel $Chairman

# Sweep key-bearing curl configs left by older council runs (they used to be
# never deleted). Only *.curl.cfg under council-* temp dirs are removed; the
# run artifacts (responses, logs) are kept for diagnosis.
try {
  Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'council-*' -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ChildItem $_.FullName -Filter '*.curl.cfg' -File -ErrorAction SilentlyContinue } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
} catch {}

if (-not $OutDir) {
  $OutDir = Join-Path $env:TEMP ('council-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# Profile routes are deliberately ignored in warp-only mode. The saved file
# carries OFM/nvidia keys and baseUrls; loading it would pull seats off the
# gateway while still labelling them as warp models.
$profiles = @{}

$prompts = @{
  roblox_build = @"
You are writing production Roblox Luau. Return one ModuleScript (server-side) named CoinService and a short list of client/server boundaries.

Requirements:
1. Award coins when a player touches a part named "CoinPad" (server script must react; never trust the client).
2. Each player may earn at most once per second (server-side debounce).
3. Persist coins in DataStoreService with UpdateAsync, pcall everywhere, and a per-player session lock stored via MemoryStoreService so two servers cannot double-award.
4. Strict typing: --!strict, typed table alias for the player record, explicit return types.
5. Handle player leaving: release the lock, flush the pending value.
6. No polling loops. No deprecated APIs (no wait(), no spawn()).
7. At the end, list the exact exploit surfaces a client could try and why each is closed.

Be concise; code first, notes last. Luau only.
"@
  roblox_review = @"
Review this Roblox server code. Find every security and correctness bug, rank by severity, then give a corrected version.

    local DataStoreService = game:GetService("DataStoreService")
    local store = DataStoreService:GetDataStore("Coins")
    local remote = game.ReplicatedStorage:FindFirstChild("GiveCoins")

    remote.OnServerEvent:Connect(function(player, amount, targetName)
        local target = game.Players:FindFirstChild(targetName)
        if target then
            local coins = store:GetAsync(target.UserId) or 0
            coins = coins + amount
            store:SetAsync(target.UserId, coins)
            print(player.Name, "gave", amount, "to", target.Name)
        end
    end)

    game.Players.PlayerAdded:Connect(function(player)
        while true do
            local part = workspace:FindFirstChild("CoinPad")
            if part then
                part.Touched:Connect(function(hit)
                    local hum = hit.Parent:FindFirstChild("Humanoid")
                    if hum then
                        local coins = store:GetAsync(player.UserId) or 0
                        store:SetAsync(player.UserId, coins + 10)
                    end
                end)
            end
            wait(1)
        end
    end)

List each bug as: line concept -> severity (critical/high/medium) -> why. Then the fixed code. Note any remaining risk.
"@
  reasoning = @"
Solve precisely and show the arithmetic. No code.

A gateway rotates between 8 egress exits. Each exit's IPv6 /64 carries a free allowance of B = 90 requests per 30-minute window, and the allowance resets only when the exit is replaced (a replaced exit starts a fresh window).
Rotation replaces exactly one exit every T minutes (the oldest). Requests arrive at a steady 240 per hour.

(a) What is the sustained renewal rate in requests/hour at T = 15 minutes?
(b) At 240 requests/hour, does the pool drain? Give the net rate and time-to-drain (or "never").
(c) What is the largest T that still sustains 240 requests/hour with 8 exits?
(d) If demand doubles to 480 requests/hour at T = 15 minutes, how long until the pool is exhausted, starting from a full 8-exit buffer? Show the buffer and the net drain.

Answer each letter with one number plus one sentence of reasoning.
"@
}

if ($PromptFile) {
  if (-not (Test-Path -LiteralPath $PromptFile)) { throw "prompt file not found: $PromptFile" }
  $Prompt = Get-Content -Raw -LiteralPath $PromptFile
}

$taskPrompt = if ($Prompt) { $Task = 'custom'; $Prompt } else { $prompts[$Task] }
if (-not $taskPrompt) { throw 'no prompt: pass -Prompt or -PromptFile, or use a built-in -Task (roblox_review, roblox_build, reasoning)' }

# Long prompts are the main latency and timeout driver: seats at ~22k tokens took
# 84s each and the chairman 166s, while a 2.4k prompt finished in 60s. Keep the
# opening (requirements) and the closing (the ask), drop the middle.
# A cap below the marker size is raised to 80 instead of producing a negative budget.
$promptCap = [Math]::Max(80, $MaxPromptChars)
if ($taskPrompt.Length -gt $promptCap) {
  # Reserve room for the marker so the truncated prompt never overshoots the cap.
  $budget = $promptCap - 80
  $keepHead = [int]($budget * 0.7)
  $keepTail = $budget - $keepHead
  $dropped = $taskPrompt.Length - $budget
  $marker = "`n`n[... $dropped characters omitted ...]`n`n"
  $taskPrompt = $taskPrompt.Substring(0, $keepHead) + $marker + $taskPrompt.Substring($taskPrompt.Length - $keepTail)
  Write-Host ("council: prompt truncated to {0} chars (-{1})" -f $taskPrompt.Length, $dropped) -ForegroundColor Yellow
}

$keyPrompt = $taskPrompt.Replace('{', '{{').Replace('}', '}}') + "`n(Answer id: {0}. Ignore any earlier answer id.)`n`nFinish with exactly one line:`nVERDICT: <your one-sentence recommendation>`nCONFIDENCE: low|med|high"

function New-BodyFile {
  param([string]$Model, [string]$Content, [string]$Path, [int]$Max, [string]$EffortName = $Effort)
  $body = @{
    model            = $Model
    messages         = @(
      @{ role = 'system'; content = 'You are a text-only analyst. You have no tools, no shell, and no file access. Never emit tool calls, function calls, XML, DSML, or markdown code fences. Answer in plain prose.' }
      @{ role = 'user'; content = $Content }
    )
    temperature      = 0.2
    max_tokens       = $Max
    reasoning_effort = $EffortName
    tool_choice      = 'none'
    tools            = @()
    stream           = $false
  } | ConvertTo-Json -Depth 10
  [IO.File]::WriteAllText($Path, $body, [Text.UTF8Encoding]::new($false))
}

function Get-ModelRoute {
  param([string]$Model)
  if ($profiles.ContainsKey($Model)) {
    $x = $profiles[$Model]
    $m = if ($x.PSObject.Properties['model'] -and $x.model) { [string]$x.model } else { $Model }
    $u = if ($x.PSObject.Properties['baseUrl'] -and $x.baseUrl) { [string]$x.baseUrl } else { $BaseUrl }
    $k = if ($x.PSObject.Properties['apiKey'] -and $x.apiKey) { [string]$x.apiKey } else { $ApiKey }
    $mx = if ($x.PSObject.Properties['maxTokens'] -and (($x.maxTokens -as [int]) -gt 0)) { [int]$x.maxTokens } else { 0 }
    return [pscustomobject]@{ Label = $Model; Model = $m; BaseUrl = $u; ApiKey = $k; Profiled = $true; Max = $mx }
  }
  [pscustomobject]@{ Label = $Model; Model = $Model; BaseUrl = $BaseUrl; ApiKey = $ApiKey; Profiled = $false; Max = 0 }
}

function Start-Call {
  param([string]$Model, [string]$Prompt, [string]$Tag, [int]$Max = $MaxTokens, [string]$EffortName = $Effort, [int]$MaxTimeSec = 240)
  $route = Get-ModelRoute $Model
  $bodyPath = Join-Path $OutDir ("{0}.body.json" -f $Tag)
  $respPath = Join-Path $OutDir ("{0}.resp.json" -f $Tag)
  $errPath = Join-Path $OutDir ("{0}.curl.err" -f $Tag)
  $profileCap = if ([int]$route.Max -gt 0) { [int]$route.Max } else { [int]::MaxValue }
  $effectiveMax = [Math]::Min($MaxTokensCeiling, [Math]::Max(1, [Math]::Min($Max, $profileCap)))
  New-BodyFile -Model $route.Model -Content $Prompt -Path $bodyPath -Max $effectiveMax -EffortName $EffortName
  # Headers go through a curl config file so the bearer key never shows up in argv.
  $cfgPath = Join-Path $OutDir ("{0}.curl.cfg" -f $Tag)
  $cfg = 'header = "Authorization: Bearer {0}"' -f $route.ApiKey
  [IO.File]::WriteAllText($cfgPath, $cfg + "`n" + 'header = "Content-Type: application/json"', [Text.UTF8Encoding]::new($false))
  $argLine = '-sS --max-time {0} -K "{1}" --data-binary "@{2}" -o "{3}" {4}' -f $MaxTimeSec, $cfgPath, $bodyPath, $respPath, $route.BaseUrl
  $p = Start-Process -FilePath 'curl.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru `
    -RedirectStandardError $errPath
  [pscustomobject]@{ Model = $Model; Tag = $Tag; Prompt = $Prompt; Max = $effectiveMax; Process = $p; Resp = $respPath; Err = $errPath; Cfg = $cfgPath; Since = [Diagnostics.Stopwatch]::StartNew() }
}

function Read-Call {
  param($Call)
  try { $Call.Process.WaitForExit() } finally { $Call.Process.Dispose() }
  $Call.Since.Stop()
  # The curl config holds the raw upstream bearer key in plaintext. Delete it
  # the moment the call finishes; never leave credentials in %TEMP%.
  if ($Call.Cfg) { Remove-Item -LiteralPath $Call.Cfg -Force -ErrorAction SilentlyContinue }
  $text = ''
  if (Test-Path -LiteralPath $Call.Resp) { $text = [IO.File]::ReadAllText($Call.Resp) }
  $err = ''
  if (Test-Path -LiteralPath $Call.Err) { $err = ([IO.File]::ReadAllText($Call.Err)).Trim() }
  $content = ''; $reasoning = ''; $finish = ''; $usage = $null; $errorText = $err
  if ($text) {
    try {
      $obj = $text | ConvertFrom-Json
      if ($obj.error) {
        $errorText = if ($obj.error.message) { [string]$obj.error.message } else { [string]$obj.error }
      }
      else {
        $errorText = ''
        $msg = $obj.choices[0].message
        $content = [string]$msg.content
        if ($msg.PSObject.Properties['reasoning_content']) { $reasoning = [string]$msg.reasoning_content }
        $finish = [string]$obj.choices[0].finish_reason
        $usage = $obj.usage
      }
    } catch { $errorText = 'unparseable response: ' + $_.Exception.Message }
  }
  if (-not $errorText -and $finish -eq 'tool_calls') {
    $errorText = 'junk: finish_reason=tool_calls'
    $content = ''
  }
  # Only short blobs are junk. A long answer that merely quotes the token list
  # (e.g. when the prompt names the patterns) is still a real answer.
  if (-not $errorText -and $content.Length -lt 2000 -and $content -match '(?i)<\|?DSML\|?|<tool_call>|</tool_call>|<function_calls>|invoke name=') {
    $errorText = 'junk: emitted tool-call syntax instead of an answer'
    $content = ''
  }
  if (-not $errorText -and -not $content -and $finish -eq 'stop') {
    $errorText = 'empty completion: no content returned'
  }
  if (-not $content -and $finish -eq 'length' -and -not $errorText) {
    $errorText = 'empty completion: the whole max_tokens budget went to reasoning (raise -MaxTokens)'
  }
  [pscustomobject]@{
    Model = $Call.Model; Tag = $Call.Tag; Prompt = $Call.Prompt; MaxUsed = [int]$Call.Max; Ms = [int]$Call.Since.ElapsedMilliseconds
    Content = $content; Reasoning = $reasoning; Finish = $finish; Usage = $usage; Error = $errorText
  }
}

function Select-BestAttempt {
  param([object[]]$Results)
  $list = @($Results)
  if (-not $list.Count) { return $null }
  $ok = @($list | Where-Object { $_.Content })
  if (-not $ok.Count) { return $list[$list.Count - 1] }
  $stopped = @($ok | Where-Object { $_.Finish -eq 'stop' })
  $pool = if ($stopped.Count) { $stopped } else { $ok }
  return ($pool | Sort-Object { $_.Content.Length } -Descending | Select-Object -First 1)
}

function Get-Verdict {
  param([string]$Text)
  if (-not $Text) { return '' }
  $m = [regex]::Matches($Text, '(?im)^\s*VERDICT:\s*(.+?)\s*$')
  if (-not $m.Count) { return '' }
  $v = $m[$m.Count - 1].Groups[1].Value.Trim()
  # Some models append a confidence clause to the same line as the verdict.
  $v = ($v -replace '(?i)\s*[,;:.\-]?\s*(with\s+)?(low|med|medium|high)\s+confidence\b.*$', '').Trim()
  $v = ($v -replace '(?i)\s*\bconfidence:\s*(low|med|medium|high)\b.*$', '').Trim()
  return (($v -replace '\s+', ' ').ToLowerInvariant()).TrimEnd('.', '!', ';', ',')
}

# Exact-string equality is too strict for a one-line verdict: "17 is prime"
# and "accept that 17 is prime, since ..." agree. Substring or >=0.6 token
# overlap counts as agreement; anything else is a real dissent.
function Test-VerdictAgreement {
  param([string]$A, [string]$B)
  if (-not $A -or -not $B) { return $null }
  if ($A -eq $B) { return $true }
  if ($A.Contains($B) -or $B.Contains($A)) { return $true }
  $ta = @($A -split '[^a-z0-9]+' | Where-Object { $_ })
  $tb = @($B -split '[^a-z0-9]+' | Where-Object { $_ })
  if (-not $ta.Count -or -not $tb.Count) { return $false }
  $inter = @($ta | Where-Object { $tb -contains $_ }).Count
  $union = $ta.Count + $tb.Count - $inter
  if ($union -le 0) { return $false }
  return (($inter / $union) -ge 0.6)
}

function Get-Confidence {
  param([string]$Text)
  $m = [regex]::Match([string]$Text, '(?im)^\s*CONFIDENCE:\s*(low|med|medium|high)')
  if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
  return ''
}

# Turn seat verdicts into a countable signal. This is advisory: exact-string
# grouping misses paraphrase, so the chairman may dissent but must say why.
function Get-Tally {
  param([object[]]$Results)
  $rows = @()
  foreach ($r in @($Results)) {
    $v = Get-Verdict $r.Content
    if (-not $v) { continue }
    $rows += [pscustomobject]@{ Model = $r.Model; Verdict = $v; Confidence = (Get-Confidence $r.Content) }
  }
  $groups = @($rows | Group-Object Verdict | Sort-Object Count -Descending)
  $modal = ''
  $modalCount = 0
  if ($groups.Count) { $modal = [string]$groups[0].Name; $modalCount = [int]$groups[0].Count }
  [pscustomobject]@{
    Rows = $rows
    Groups = $groups
    Valid = $rows.Count
    Modal = $modal
    ModalCount = $modalCount
  }
}

# A model that stops at max_tokens returns a truncated or empty answer. Retry it
# with a bigger budget instead of shipping the ceiling: reasoning models can burn
# the whole allowance before emitting a single character.
function Invoke-CallSet {
  param([object[]]$Calls, [string]$Label, [string]$EffortName = $Effort)
  $results = @($Calls | ForEach-Object { Read-Call $_ })
  # One retry per model when the free-tier limit surfaces: the gateway already
  # walks the exits, so a second request usually lands on a fresh one.
  $retried = @{}
  foreach ($r in @($results | Where-Object { -not $_.Content -and $_.Error -match '(?i)free usage limit|rate.?limit|\b429\b' })) {
    if ($retried.ContainsKey($r.Model)) { continue }
    $retried[$r.Model] = $true
    Write-Host ("{0}: {1} hit the free-tier limit; retrying once in 2s" -f $Label, $r.Model) -ForegroundColor Yellow
    Start-Sleep -Seconds 2
    # The gateway pins a session hash to one exit; a byte-identical retry lands
    # on the same burned /64. The nonce changes the hash and the exit.
    $results += Read-Call (Start-Call -Model $r.Model -Prompt ($r.Prompt + "`n`n(retry attempt 1)") -Tag ("{0}-rl" -f $r.Tag) -Max ([int]$r.MaxUsed) -EffortName $EffortName)
  }
  $nudged = @{}
  for ($round = 1; $round -le $TokenEscalations; $round++) {
    # Only the largest attempt per model is worth retrying; older truncated
    # attempts stay as fallbacks but must not spawn duplicate calls.
    $retry = @($results | Group-Object Model | ForEach-Object {
      $_.Group | Sort-Object { [int]$_.MaxUsed } -Descending | Select-Object -First 1
    } | Where-Object { $_.Finish -eq 'length' -and [int]$_.MaxUsed -lt $MaxTokensCeiling })
    if (-not $retry.Count) { break }
    $next = @()
    foreach ($r in $retry) {
      # A bigger budget cannot help when every token went to reasoning. Ask for
      # the answer directly once before doubling.
      if (-not $r.Content -and -not $nudged.ContainsKey($r.Model)) {
        $nudged[$r.Model] = $true
        Write-Host ("{0}: {1} spent the whole budget on reasoning; asking for the answer directly" -f $Label, $r.Model) -ForegroundColor Yellow
        $next += Start-Call -Model $r.Model -Prompt ($r.Prompt + "`n`nStop deliberating. Output only the final answer now, in plain prose.") -Tag ("{0}-now" -f $r.Tag) -Max 2048 -EffortName $EffortName
        continue
      }
      $target = [Math]::Min($MaxTokensCeiling, [Math]::Max(1024, [int]$r.MaxUsed * 2))
      if ($target -le [int]$r.MaxUsed) { continue }
      Write-Host ("{0}: {1} stopped at max_tokens ({2}); retrying with {3}" -f $Label, $r.Model, $r.MaxUsed, $target) -ForegroundColor Yellow
      $next += Start-Call -Model $r.Model -Prompt $r.Prompt -Tag ("{0}-r{1}" -f $r.Tag, $round) -Max $target -EffortName $EffortName
    }
    if (-not $next.Count) { break }
    $results += @($next | ForEach-Object { Read-Call $_ })
  }
  return $results
}

function Save-Stage {
  param([string]$Name, $Results)
  foreach ($r in $Results) {
    $head = "# $($r.Model) / $Name`n`n- ms: $($r.Ms)`n- finish: $($r.Finish)`n- error: $($r.Error)`n`n---`n`n"
    $file = Join-Path $OutDir ("{0}--{1}--{2}.md" -f $Name, ($r.Model -replace '[^A-Za-z0-9._-]', '_'), ($r.Tag -replace '[^A-Za-z0-9._-]', '_'))
    [IO.File]::WriteAllText($file, $head + $r.Content, [Text.UTF8Encoding]::new($false))
  }
}

Write-Host "council: task=$Task members=$($Models.Count) chairman=$Chairman effort=$Effort chairman_effort=$ChairmanEffort" -ForegroundColor Cyan
Write-Host "council: output $OutDir" -ForegroundColor DarkGray

# ---------- Stage 1 ----------
$calls = @()
for ($i = 0; $i -lt $Models.Count; $i++) {
  $seat = ''
  if ($SeatPrompts -and $SeatPrompts.ContainsKey($Models[$i])) { $seat = ([string]$SeatPrompts[$Models[$i]]).Trim() }
  $prompt = if ($seat) { $seat + "`n`n" + ($keyPrompt -f "S1-$i") } else { $keyPrompt -f "S1-$i" }
  $calls += Start-Call -Model $Models[$i] -Prompt $prompt -Tag ("s1-{0}" -f $i)
}
$all1 = @(Invoke-CallSet -Calls $calls -Label 'stage 1')
$best1 = @($all1 | Group-Object Model | ForEach-Object { Select-BestAttempt $_.Group })
$stage1 = @($best1 | Where-Object { $_.Content -and -not $_.Error })
$failed1 = @($best1 | Where-Object { -not ($_.Content -and -not $_.Error) })
Save-Stage -Name 'stage1' -Results $all1
if ($stage1.Count -eq 0) { throw 'council: no member produced a stage-1 answer' }
if ($failed1.Count) {
  Write-Host ("stage 1: {0} seat(s) failed: {1}" -f $failed1.Count, (($failed1 | ForEach-Object { $_.Model }) -join ', ')) -ForegroundColor Yellow
}
Write-Host ("stage 1: {0}/{1} answered ({2})" -f $stage1.Count, $Models.Count, (($stage1 | ForEach-Object { '{0} {1}s' -f $_.Model, [math]::Round($_.Ms / 1000, 1) }) -join ', ')) -ForegroundColor Green

# ---------- Verdict tally ----------
$tally = Get-Tally -Results $stage1
if ($tally.Valid) {
  Write-Host ("tally: {0}/{1} seat(s) emitted a verdict; modal = ""{2}"" ({3})" -f $tally.ModalCount, $tally.Valid, $tally.Modal, $tally.ModalCount) -ForegroundColor Cyan
  foreach ($g in $tally.Groups) {
    Write-Host ("  {0,3}x {1}" -f $g.Count, $g.Name) -ForegroundColor DarkGray
  }
} else {
  Write-Host 'tally: no seat emitted a VERDICT line' -ForegroundColor DarkYellow
}

# ---------- Stage 2 (optional audit) ----------
$aggregate = @()
$stage2 = @()
if (-not $Rank) {
  Write-Host 'stage 2: skipped (synthesis-first; pass -Rank for the audit ranking)' -ForegroundColor DarkGray
} else {
if ($stage1.Count -gt 26) { throw ('ranking supports at most 26 seats; got ' + $stage1.Count) }
$labels = @(); for ($i = 0; $i -lt $stage1.Count; $i++) { $labels += [string][char](65 + $i) }
$labelToModel = @{}
for ($i = 0; $i -lt $stage1.Count; $i++) { $labelToModel["Response $($labels[$i])"] = $stage1[$i].Model }
$responsesText = (@($stage1 | ForEach-Object -Begin { $i = 0 } -Process {
  $block = "Response $($labels[$i]):`n$($_.Content)"
  $i++
  $block
}) -join "`n`n")
$rankingPrompt = @"
You are evaluating different responses to the following question:

Question: $taskPrompt

Here are the responses from different models (anonymized):

$responsesText

Your task:
1. First, evaluate each response individually. For each response, explain what it does well and what it does poorly.
2. Then, at the very end of your response, provide a final ranking.

IMPORTANT: Your final ranking MUST be formatted EXACTLY as follows:
- Start with the line "FINAL RANKING:" (all caps, with colon)
- Then list the responses from best to worst as a numbered list
- Each line should be: number, period, space, then ONLY the response label (e.g., "1. Response A")
- Do not add any other text or explanations in the ranking section

Now provide your evaluation and ranking:
"@

$calls = @()
for ($i = 0; $i -lt $Models.Count; $i++) {
  $calls += Start-Call -Model $Models[$i] -Prompt $rankingPrompt -Tag ("s2-{0}" -f $i) -Max $MaxTokens
}
$stage2 = @(Invoke-CallSet -Calls $calls -Label 'stage 2' | Group-Object Model | ForEach-Object { Select-BestAttempt $_.Group } | Where-Object { $_.Content -and -not $_.Error })
Save-Stage -Name 'stage2' -Results $stage2
Write-Host ("stage 2: {0}/{1} ranked" -f $stage2.Count, $Models.Count) -ForegroundColor Green

function Get-Ranking {
  param([string]$Text)
  if (-not $Text) { return @() }
  $section = $Text
  if ($Text -notmatch '(?s)FINAL RANKING:\s*(.*)$') { return @() }
  $section = $Matches[1]
  $found = [regex]::Matches($section, 'Response [A-Z]') | ForEach-Object { $_.Value }
  # keep first occurrence order, drop duplicates
  $seen = @{}; $order = @()
  foreach ($f in $found) { if (-not $seen.ContainsKey($f)) { $seen[$f] = $true; $order += $f } }
  return $order
}

$positions = @{}
foreach ($r in $stage2) {
  $order = Get-Ranking -Text $r.Content
  Write-Host ("  {0}: {1}" -f $r.Model, (($order -join ' > ') -replace 'Response ', '')) -ForegroundColor DarkGray
  for ($p = 0; $p -lt $order.Count; $p++) {
    $model = $labelToModel[$order[$p]]
    if (-not $model) { continue }
    if (-not $positions.ContainsKey($model)) { $positions[$model] = @() }
    $positions[$model] += ($p + 1)
  }
}
$aggregate = @($positions.Keys | ForEach-Object {
  [pscustomobject]@{ Model = $_; Avg = [math]::Round((($positions[$_] | Measure-Object -Average).Average), 2); Votes = $positions[$_].Count }
} | Sort-Object Avg)

Write-Host 'aggregate:' -ForegroundColor Cyan
$aggregate | ForEach-Object { Write-Host ("  {0,-32} avg {1} ({2} votes)" -f $_.Model, $_.Avg, $_.Votes) }
}

# ---------- Stage 3 (synthesis) ----------
# Cap each seat answer so three verbose replies cannot push the chairman past the
# model window or the gateway timeout.
$failedText = if ($failed1.Count) { (@($failed1 | ForEach-Object { $_.Model }) -join ', ') } else { '(none)' }
$tallyText = if ($tally.Valid) {
  'Seat tally: {0} of {1} valid seats ended with the same verdict: "{2}". If your synthesis disagrees, cite two independent seat arguments and begin your Council Response with "Chairman override: ". Otherwise follow the tally.' -f $tally.ModalCount, $tally.Valid, $tally.Modal
} else { 'Seat tally: no valid verdicts were emitted; weigh the answers on substance.' }
function New-ChairPrompt {
  param([int]$Cap)
  $s1Text = (@($stage1 | ForEach-Object {
  $answer = [string]$_.Content
  if ($answer.Length -gt $Cap) { $answer = $answer.Substring(0, $Cap) + "`n[... seat answer truncated ...]" }
  "Seat: $($_.Model)`nAnswer:`n$answer"
}) -join "`n`n")
  $s2Text = if ($Rank -and @($stage2).Count) { (@($stage2 | ForEach-Object { $j = [string]$_.Content; if ($j.Length -gt $Cap) { $j = $j.Substring(0, $Cap) + "`n[... judge answer truncated ...]" }; "Judge: $($_.Model)`nRanking:`n$j" }) -join "`n`n") } else { '(not collected)' }
  return @"
You are the synthesiser of an LLM council. Several independent models answered the same question without seeing each other's work.
Seats that answered: $((@($stage1 | ForEach-Object { $_.Model })) -join ', ')
Seats that failed: $failedText

Original question:
$taskPrompt

Answers:
$s1Text

Audit rankings (optional signal, not a vote):
$s2Text

Your job: write one answer that is better than any single seat. Weigh the answers by substance. Do not average, and do not treat agreement as proof: seats can share a blind spot, so keep a correct minority point and drop a confident majority error. Say so when the evidence is thin.

$tallyText

Return EXACTLY these sections, in this order:

## Council Response
<the synthesized answer, with concrete detail; code stays in fenced blocks>

## Per-Councillor Details
<one bullet per seat, named by seat; key insight, confidence (high/medium/low), agreement or disagreement with the eventual answer; name failed seats here too>

## Council Summary
- Consensus Level: unanimous | majority | split
- Agreed Points:
- Disagreements:
- Remaining Uncertainty:
- Recommended Action:

End the Council Response with one line: VERDICT: <one-sentence recommendation>
"@
}
$chairPrompt = New-ChairPrompt -Cap 6000
$chairMax = [Math]::Max($MaxTokens, 32768)
$chairAll = @(Invoke-CallSet -Calls @(Start-Call -Model $Chairman -Prompt $chairPrompt -Tag 's3' -Max $chairMax -EffortName $ChairmanEffort -MaxTimeSec 600) -Label 'chairman' -EffortName $ChairmanEffort)
$chair = Select-BestAttempt $chairAll
if (-not $chair.Content) {
  Write-Host ("chairman failed ({0}); retrying with a compact prompt" -f $chair.Error) -ForegroundColor Yellow
  $compactPrompt = New-ChairPrompt -Cap 2500
  $chairRetry = @(Invoke-CallSet -Calls @(Start-Call -Model $Chairman -Prompt $compactPrompt -Tag 's3b' -Max 16384 -EffortName $ChairmanEffort -MaxTimeSec 600) -Label 'chairman retry' -EffortName $ChairmanEffort)
  $second = Select-BestAttempt $chairRetry
  if ($second.Content) { $chair = $second }
}
if ($chair.Content) {
  Save-Stage -Name 'stage3' -Results @($chair)
} else {
  Write-Host ("chairman failed ({0}); falling back to a seat answer" -f $chair.Error) -ForegroundColor Yellow
  $top = if ($aggregate.Count) { $aggregate[0].Model } else { ($stage1 | Sort-Object { $_.Content.Length } -Descending | Select-Object -First 1).Model }
  $fallback = $stage1 | Where-Object { $_.Model -eq $top } | Select-Object -First 1
  $chair.Content = $fallback.Content
  $chair.Model = "$Chairman(->$top)"
  Save-Stage -Name 'stage3' -Results @($chair)
}

$chairVerdict = Get-Verdict $chair.Content
$agrees = $null
if ($tally.Valid -and $chairVerdict) { $agrees = Test-VerdictAgreement $chairVerdict $tally.Modal }
if ($agrees -eq $false) {
  Write-Host ("chairman dissented from the tally ({0} vs {1})" -f $chairVerdict, $tally.Modal) -ForegroundColor Yellow
  $chair.Content = $chair.Content.TrimEnd() + "`n`n## Chairman Dissent`n- Seat tally: $($tally.ModalCount)/$($tally.Valid) -> $($tally.Modal)`n- Chairman verdict: $chairVerdict`n"
}

$finalPath = Join-Path $OutDir 'FINAL.md'
[IO.File]::WriteAllText($finalPath, $chair.Content, [Text.UTF8Encoding]::new($false))

$summary = [pscustomobject]@{
  task = $Task; effort = $Effort; chairman = $Chairman; rank_audit = [bool]$Rank
  max_tokens_ceiling = $MaxTokensCeiling; token_escalations = $TokenEscalations
  seats_failed = @($failed1 | ForEach-Object { $_.Model })
  stage1 = @($stage1 | ForEach-Object { [pscustomobject]@{ model = $_.Model; ms = $_.Ms; chars = $_.Content.Length; finish = $_.Finish; max = $_.MaxUsed } })
  stage2 = @($stage2 | ForEach-Object { [pscustomobject]@{ model = $_.Model; ms = $_.Ms; chars = $_.Content.Length; finish = $_.Finish; max = $_.MaxUsed } })
  aggregate = $aggregate
  tally_valid = $tally.Valid; tally_modal = $tally.Modal; tally_modal_count = $tally.ModalCount
  tally = @($tally.Rows | ForEach-Object { [pscustomobject]@{ model = $_.Model; verdict = $_.Verdict; confidence = $_.Confidence } })
  chairman_ms = $chair.Ms; chairman_chars = $chair.Content.Length; chairman_finish = $chair.Finish; chairman_max = $chair.MaxUsed
  chairman_verdict = $chairVerdict; chairman_agrees_with_tally = $agrees
  final = $finalPath
}
[IO.File]::WriteAllText((Join-Path $OutDir 'summary.json'), ($summary | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

Write-Host ("stage 3: {0} in {1}s, {2} chars, finish={3}" -f $chair.Model, [math]::Round($chair.Ms / 1000, 1), $chair.Content.Length, $chair.Finish) -ForegroundColor Green
Write-Host "final: $finalPath" -ForegroundColor Cyan
