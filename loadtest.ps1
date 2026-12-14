<#
  loadtest.ps1 - hammer the local gateway with concurrent requests.

    .\loadtest.ps1 -Concurrency 12 -Total 48 -Model deepseek-v4.1-flash-free

  Reports ok / 429 / other, wall time, and effective requests-per-second.
#>
param(
  [int]    $Concurrency = 12,
  [int]    $Total       = 48,
  [string] $Model       = 'deepseek-v4.1-flash-free',
  [int]    $TimeoutSec  = 180
)

$ErrorActionPreference = 'Continue'
try { Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$url  = 'http://127.0.0.1:8090/v1/chat/completions'
$key  = 'local-test-key'
try {
  $cfgPath = Join-Path $PSScriptRoot 'config.json'
  if (Test-Path $cfgPath) {
    $cfgJson = Get-Content $cfgPath -Raw | ConvertFrom-Json
    if ($cfgJson.server_keys -and @($cfgJson.server_keys).Count -gt 0) { $key = [string]@($cfgJson.server_keys)[0] }
  }
} catch {}
$json = @{ model = $Model; messages = @(@{ role = 'user'; content = 'say OK' }); max_tokens = 60 } |
        ConvertTo-Json -Depth 6 -Compress

$handler = New-Object System.Net.Http.HttpClientHandler
$handler.UseProxy = $false
$client = New-Object System.Net.Http.HttpClient($handler)
$client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)

function New-Req {
  $r = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $url)
  [void]$r.Headers.TryAddWithoutValidation('Authorization', "Bearer $key")
  $r.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, 'application/json')
  return $r
}

Write-Host ("[load] model={0} concurrency={1} total={2}" -f $Model, $Concurrency, $Total)

$ok = 0; $limited = 0; $other = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
$done = 0

while ($done -lt $Total) {
  $n = [Math]::Min($Concurrency, $Total - $done)
  $tasks = New-Object System.Collections.Generic.List[object]
  for ($i = 0; $i -lt $n; $i++) {
    [void]$tasks.Add($client.SendAsync((New-Req)))
  }
  $arr = New-Object 'System.Threading.Tasks.Task[]' $tasks.Count
  for ($k = 0; $k -lt $tasks.Count; $k++) { $arr[$k] = $tasks[$k] }
  [void][System.Threading.Tasks.Task]::WhenAll($arr)
  foreach ($t in $tasks) {
    try {
      $resp = $t.Result
      $code = [int]$resp.StatusCode
      $body = $resp.Content.ReadAsStringAsync().Result
      if ($code -eq 200 -and $body -match '"content"') { $ok++ }
      elseif ($body -match 'Free usage limit') { $limited++ }
      else { $other++; Write-Host ("    http {0}: {1}" -f $code, ($body -replace '\s+',' ')) -ForegroundColor DarkYellow }
    } catch {
      $other++
      Write-Host ("    ex: " + $_.Exception.Message) -ForegroundColor DarkYellow
    }
  }
  $done += $n
  Write-Host ("    {0}/{1}  ok={2} 429={3} other={4}" -f $done, $Total, $ok, $limited, $other)
}

$sw.Stop()
$secs = [Math]::Max(0.001, $sw.Elapsed.TotalSeconds)
Write-Host ''
Write-Host ("=== {0} requests in {1:N1}s ===" -f $Total, $secs)
Write-Host ("  ok            : {0}" -f $ok)
Write-Host ("  free-limit    : {0}" -f $limited)
Write-Host ("  other/failed  : {0}" -f $other)
Write-Host ("  throughput    : {0:N2} req/s" -f ($Total / $secs))
try { $client.Dispose() } catch {}
