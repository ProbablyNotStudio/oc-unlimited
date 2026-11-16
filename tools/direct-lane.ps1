# direct-lane.ps1 - lane #2: real opencode client straight at opencode.ai.
#
# Lane #1 is the engine (127.0.0.1:8080) whose free wall is the shared anonymous
# credential bucket - proven insensitive to egress/identity rotation. Lane #2 is
# the built-in `opencode/<model>` provider: every run is a fresh anonymous client
# (throwaway DB, no auth.json), so the only axis left is egress IP. On a wall we
# re-mint the WARP registration via `oc2api.ps1 warp-reset` (cap-aware, never
# gamed) and retry.
#
# Exit codes: 0 answered, 1 attempt error, 2 model unknown to the client,
# 3 reset refused (cap) while still walled, 4 all tries walled.
param(
  [string]$Prompt = 'Reply with exactly: PONG',
  [string]$Model = 'deepseek-v4.1-flash-free',
  [int]$Tries = 3,
  [switch]$ResetOnWall,
  [switch]$FreshDb,
  [int]$TimeoutSec = 240
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$oc2api = Join-Path $root 'oc2api.ps1'
$exe = Join-Path $env:LOCALAPPDATA 'opencode\bin\opencode.exe'
if (-not (Test-Path $exe)) { Write-Host '[direct] opencode.exe not found'; exit 1 }

# Same throwaway DB contract as oc2api.ps1 Test-SystemBlock: the real session DB
# is never touched. -FreshDb drops it so the next run is a brand-new client.
$probeDir = Join-Path ([IO.Path]::GetTempPath()) 'oc-unlimited-probe'
$probeDb  = Join-Path $probeDir 'probe.db'
New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
function Drop-ProbeDb {
  foreach ($suffix in @('', '-shm', '-wal')) {
    try { if (Test-Path ($probeDb + $suffix)) { Remove-Item ($probeDb + $suffix) -Force -ErrorAction Stop } } catch {}
  }
}
if ($FreshDb) { Drop-ProbeDb }

function Invoke-DirectAttempt([string]$model, [string]$prompt) {
  $oldDb = $env:OPENCODE_DB
  $env:OPENCODE_DB = $probeDb
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = 'run --standalone --archived -m "opencode/' + $model + '" --format json "' + ($prompt -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { $p.Kill() } catch {}
      $partial = ''
      try { if ($outTask.IsCompleted) { $partial = $outTask.Result } } catch {}
      return @{ Verdict = 'TIMEOUT'; Output = $partial }
    }
    $o = ($outTask.Result + $errTask.Result)
    if ($o -match 'Free usage limit|bili_throttle_terminal|rate_limit_error') { return @{ Verdict = '429'; Output = $o } }
    if ($o -match 'Model unavailable|model not found|No such model|unknown model|invalid model') { return @{ Verdict = 'MODEL'; Output = $o } }
    if ($o -match '"text"') { return @{ Verdict = '200'; Output = $o } }
    return @{ Verdict = 'ERR'; Output = $o }
  } finally {
    if ($null -eq $oldDb) { Remove-Item Env:\OPENCODE_DB -ErrorAction SilentlyContinue }
    else { $env:OPENCODE_DB = $oldDb }
  }
}

for ($i = 1; $i -le $Tries; $i++) {
  Write-Host ('[direct] attempt {0}/{1} model={2}' -f $i, $Tries, $Model)
  $r = Invoke-DirectAttempt $Model $Prompt
  switch ($r.Verdict) {
    '200' {
      $text = ''
      foreach ($line in ($r.Output -split "`n")) {
        if ($line -match '"type":"text"') {
          try { $j = $line | ConvertFrom-Json; $text = $j.part.text; break } catch {}
        }
      }
      Write-Host ('[direct] 200 on attempt {0}' -f $i)
      if ($text) { Write-Host ('[direct] reply: ' + $text) }
      exit 0
    }
    '429' {
      Write-Host ('[direct] walled on attempt {0}' -f $i)
      if (-not $ResetOnWall -or $i -eq $Tries) { continue }
      Write-Host '[direct] re-minting WARP identity (warp-reset)...'
      $res = & powershell -NoProfile -ExecutionPolicy Bypass -File $oc2api warp-reset $Model 2>&1
      $code = $LASTEXITCODE
      $res | Select-Object -Last 3 | ForEach-Object { Write-Host ('  | ' + $_) }
      if ($code -eq 3) {
        Write-Host '[direct] warp-reset refused (cap); cannot rotate now'
        exit 3
      }
      if ($code -eq 0 -and ($res -match 'new WARP identity live')) {
        Write-Host '[direct] fresh egress live; retrying...'
      } else {
        Write-Host ('[direct] warp-reset did not confirm success (exit {0})' -f $code)
      }
    }
    'MODEL' { Write-Host '[direct] model unknown to the opencode client'; exit 2 }
    'TIMEOUT' { Write-Host ('[direct] attempt timed out after {0}s' -f $TimeoutSec) }
    default {
      Write-Host '[direct] attempt error'
      if ($r.Output.Length -gt 400) { Write-Host ($r.Output.Substring(0, 400)) } else { Write-Host $r.Output }
    }
  }
}
Write-Host '[direct] all tries exhausted'
exit 4
