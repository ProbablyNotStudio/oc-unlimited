param(
  [ValidateSet('sweep', 'long', 'quality', 'all')]
  [string]$Mode = 'all',
  [string[]]$Efforts = @('', 'none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'),
  [int]$MaxTokens = 2048,
  [string]$OutFile = (Join-Path $env:TEMP 'chair-bench.json')
)

$ofmKey = [string]$env:OC_OFM_KEY
if (-not $ofmKey) {
  $cfg = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
  if (Test-Path -LiteralPath $cfg) {
    $m = [regex]::Match((Get-Content -LiteralPath $cfg -Raw), '(?s)"our-free-model".*?"apiKey"\s*:\s*"([^"]+)"')
    if ($m.Success) { $ofmKey = $m.Groups[1].Value }
  }
}
$models = @(
  @{ Label = 'WARP'; Url = 'http://127.0.0.1:8090/v1/chat/completions'; Key = 'local-test-key'; Model = 'deepseek-v4.1-flash-free' }
)
if ($ofmKey) { $models += @{ Label = 'WorkBuddy'; Url = 'http://127.0.0.1:18900/v1/chat/completions'; Key = $ofmKey; Model = 'workbuddy/deepseek-v4.1-flash' } }
else { Write-Host 'WorkBuddy seat skipped: set OC_OFM_KEY or configure our-free-model in opencode.jsonc' -ForegroundColor DarkYellow }

$chair = @"
You are the chairman of a three-model council. Synthesize the seats into one decision.
Rules: state the council decision first; name the agreed points; name any disagreement and say who was wrong and why; end with a consensus level of High, Partial or Low. Do not invent facts.
"@

function Invoke-Chair {
  param($Model, [string]$Prompt, [int]$MaxTokens, [string]$Effort)
  $body = @{
    model = $Model.Model
    messages = @(@{ role = 'user'; content = $Prompt })
    max_tokens = $MaxTokens
    temperature = 0.2
    tool_choice = 'none'
    tools = @()
    stream = $false
  }
  if ($Effort) { $body.reasoning_effort = $Effort }
  $tmp = [System.IO.Path]::GetTempFileName()
  [System.IO.File]::WriteAllText($tmp, ($body | ConvertTo-Json -Depth 6 -Compress), [System.Text.UTF8Encoding]::new($false))
  $out = "$tmp.out"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $code = & curl.exe -s --max-time 240 -H "Authorization: Bearer $($Model.Key)" -H 'Content-Type: application/json' --data-binary "@$tmp" -o $out -w '%{http_code}' $Model.Url
  $sw.Stop()
  $raw = if (Test-Path $out) { Get-Content -LiteralPath $out -Raw } else { '' }
  Remove-Item $tmp, $out -Force -ErrorAction SilentlyContinue
  $text = ''; $usage = $null; $finish = ''; $err = ''
  try {
    $j = $raw | ConvertFrom-Json
    if ($j.error) {
      $err = if ($j.error.message) { [string]$j.error.message } else { [string]$j.error }
    } else {
      $text = [string]$j.choices[0].message.content
      $finish = [string]$j.choices[0].finish_reason
      $usage = $j.usage
    }
  } catch { $err = 'unparsable response' }
  [pscustomobject]@{
    Http = [int]$code
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    Words = if ($text) { ($text -split '\s+' | Where-Object { $_ }).Count } else { 0 }
    Finish = $finish
    Prompt = if ($usage) { $usage.prompt_tokens } else { $null }
    Completion = if ($usage) { $usage.completion_tokens } else { $null }
    Reasoning = if ($usage -and $usage.completion_tokens_details) { $usage.completion_tokens_details.reasoning_tokens } else { $null }
    Text = $text
    Error = $err
  }
}

$shortTask = @"
$chair

Task: decide whether to merge.
Seat A: "Safe: the retry flag is atomic, so concurrent requests cannot double-spend."
Seat B: "There is a race in the await: the balance is read before the lock and written after it. The token check also runs after the write."
Seat C: "No bug found. Performance is good."
"@

$longTask = @"
$chair

Task: decide whether to merge.
Seat A: "The handler is safe. The retry flag is atomic, so concurrent requests cannot double-spend. I also reviewed the logging, the pool sizing, the timeout handling and the retry policy and all of it matches the documented contract. No further changes are needed. The tests pass and the code is already in production on a similar path, so the risk is low. I would merge today."
Seat B: "There is a race in the await: the balance is read before the lock and written after it, so two requests can both pass the check. The token check also runs after the write, so an invalid token can still mutate state before it is rejected. Beyond that, the retry loop has no jitter, so a burst of failures will retry in lockstep. In the logs the second write is recorded before the lock release, which is consistent with the race. I would not merge until the check is moved inside the lock and the token validation runs first."
Seat C: "No bug found. Performance is good. The pool sizing looks fine and the timeouts are reasonable. The retry policy matches the docs. I would merge after a short soak test, mostly to be careful. The logging is verbose but harmless."
"@

function Add-Row($Mode, $Model, $Effort, $Task, $r) {
  [pscustomobject]@{
    Mode = $Mode; Model = $Model.Label; Effort = if ($Effort) { $Effort } else { '(default)' }
    Task = $Task; Http = $r.Http; Sec = $r.Seconds
    Words = $r.Words; Finish = $r.Finish
    Prompt = $r.Prompt; Completion = $r.Completion; Reasoning = $r.Reasoning
    Text = $r.Text; Error = $r.Error
  }
}

$rows = @()

if ($Mode -in @('sweep', 'all')) {
  foreach ($m in $models) {
    foreach ($e in $Efforts) {
      Write-Host ("sweep {0} effort={1}" -f $m.Label, ($(if ($e) { $e } else { '(default)' })))
      $r = Invoke-Chair -Model $m -Prompt $shortTask -MaxTokens $MaxTokens -Effort $e
      $rows += Add-Row 'sweep' $m $e 'short synthesis' $r
    }
  }
}

if ($Mode -in @('long', 'all')) {
  foreach ($m in $models) {
    foreach ($e in @('high')) {
      Write-Host ("long {0} effort={1}" -f $m.Label, $e)
      $r = Invoke-Chair -Model $m -Prompt $longTask -MaxTokens $MaxTokens -Effort $e
      $rows += Add-Row 'long' $m $e 'long synthesis' $r
    }
  }
}

if ($Mode -in @('quality', 'all')) {
  $tasks = @(
    @{
      Name = 'T1 code review'
      Prompt = $shortTask
      Must = @('race', 'token|auth', 'disagree|wrong|incorrect|misleading|not correct')
      MaxWords = 250
    }
    @{
      Name = 'T2 rebuild plan'
      Prompt = @"
$chair

Task: pick the safest way to rebuild the lane.
Seat A: "Run oc2api.ps1 usque-pool 8 -Fresh; it stops the old exits and builds cleanly."
Seat B: "Delete usque-pool.json first so the state cannot be stale, then run the pool."
Seat C: "Stop the gateway, rebuild the lane, then start the gateway again."
"@
      Must = @('backup|snapshot|restore|rollback', "do not|don't|avoid|never", 'delete|remove|state file')
      MaxWords = 250
    }
    @{
      Name = 'T3 math'
      Prompt = @"
$chair

Task: pick the correct rate.
Facts: eight exits; each egress /64 grants B free requests per 30 minutes; the lane replaces one exit every 15 minutes.
Seat A: "Sustainable rate is 4B per hour."
Seat B: "Sustainable rate is 2B per hour."
Seat C: "Sustainable rate is 8B per hour."
"@
      Must = @('4\s*(B|blocks)', 'per hour|/hour|/h\b')
      MaxWords = 250
    }
    @{
      Name = 'T4 brevity'
      Prompt = @"
$chair
Hard limit: 120 words.

Task: should the free lane ship on Friday?
Seat A: "Yes. The lane is green and the fallback is tested."
Seat B: "Yes. Eight exits, all healthy, rollback is a tag checkout."
Seat C: "Yes, as long as the rollback tag exists and the panel is relaunched."
"@
      Must = @('ship|friday|yes', 'consensus|high')
      MaxWords = 120
    }
  )
  foreach ($m in $models) {
    foreach ($t in $tasks) {
      Write-Host ("quality {0} :: {1}" -f $m.Label, $t.Name)
      $r = Invoke-Chair -Model $m -Prompt $t.Prompt -MaxTokens 4096 -Effort 'high'
      $hits = 0
      foreach ($pat in $t.Must) { if ($r.Text -match "(?i)$pat") { $hits++ } }
      $row = Add-Row 'quality' $m 'high' $t.Name $r
      $row | Add-Member -NotePropertyName Rubric -NotePropertyValue ("{0}/{1}" -f $hits, $t.Must.Count)
      $row | Add-Member -NotePropertyName Pass -NotePropertyValue ($hits -eq $t.Must.Count)
      $row | Add-Member -NotePropertyName WithinWords -NotePropertyValue ($r.Words -le $t.MaxWords)
      $rows += $row
    }
  }
}

$rows | Format-Table Mode, Model, Effort, Task, Http, Sec, Words, Finish, Prompt, Completion, Reasoning -AutoSize
if ($rows | Where-Object { $_.Error }) {
  $rows | Where-Object { $_.Error } | ForEach-Object { "ERR {0} / {1}: {2}" -f $_.Model, $_.Effort, $_.Error }
}
$rows | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutFile -Encoding UTF8
Write-Host ("saved: {0}" -f $OutFile)
