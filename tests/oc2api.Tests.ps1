# Pester 3.4 regression suite for oc2api.ps1.
# Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Script .\tests\oc2api.Tests.ps1"

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
# Pester shadows $root inside Describe/BeforeEach scopes; keep an explicit
# repo root for tests that need to parse a script from disk.
$script:repoRoot = $root
$script:oldLibrary = $env:OC2API_LIBRARY
$env:OC2API_LIBRARY = '1'
. (Join-Path $root 'oc2api.ps1')
# The shipped inventory policy is reactive-only: a scheduled sweep never
# refills. The scheduled-rule cases below describe the machinery itself,
# so they opt out; the reactive block asserts the shipped default.
$script:ReactiveRotationOnly = $false

Describe 'Normalize-Model' {
  It 'strips the provider prefix' {
    Normalize-Model 'opencode/foo' | Should Be 'foo'
    Normalize-Model 'opencode-unlimited/foo' | Should Be 'foo'
  }
  It 'strips the variant suffix' {
    Normalize-Model 'opencode/grok-4.6#high' | Should Be 'grok-4.6'
  }
  It 'defaults empty input to deepseek' {
    Normalize-Model '' | Should Be 'deepseek-v4.1-flash-free'
  }
  It 'trims bare ids' {
    Normalize-Model '  big-pickle  ' | Should Be 'big-pickle'
  }
}

Describe 'Test-FileEncoding' {
  It 'accepts UTF-8 BOM + LF' {
    $p = Join-Path $TestDrive 'bom-lf.txt'
    [IO.File]::WriteAllText($p, "a`nb`n", (New-Object System.Text.UTF8Encoding($true)))
    Test-FileEncoding $p $true 'LF' | Should Be 'ok'
  }
  It 'accepts UTF-8 no-BOM + LF' {
    $p = Join-Path $TestDrive 'nobom-lf.txt'
    [IO.File]::WriteAllText($p, "a`nb`n", (New-Object System.Text.UTF8Encoding($false)))
    Test-FileEncoding $p $false 'LF' | Should Be 'ok'
  }
  It 'detects a missing BOM' {
    $p = Join-Path $TestDrive 'nobom-lf2.txt'
    [IO.File]::WriteAllText($p, "a`n", (New-Object System.Text.UTF8Encoding($false)))
    Test-FileEncoding $p $true 'LF' | Should Match 'BOM='
  }
  It 'accepts CRLF files with a BOM' {
    $p = Join-Path $TestDrive 'bom-crlf.txt'
    [IO.File]::WriteAllText($p, "a`r`nb`r`n", (New-Object System.Text.UTF8Encoding($true)))
    Test-FileEncoding $p $true 'CRLF' | Should Be 'ok'
  }
  It 'reports missing files' {
    Test-FileEncoding (Join-Path $TestDrive 'nope.txt') $false 'LF' | Should Be 'missing'
  }
}

Describe 'Project file encodings' {
  It 'oc2api.ps1 is UTF-8 BOM + LF' {
    Test-FileEncoding (Join-Path $root 'oc2api.ps1') $true 'LF' | Should Be 'ok'
  }
  It 'oc-unlimited-gui.ps1 is UTF-8 no-BOM + LF' {
    Test-FileEncoding (Join-Path $root 'oc-unlimited-gui.ps1') $false 'LF' | Should Be 'ok'
  }
  It 'config.json is UTF-8 BOM + CRLF' {
    Test-FileEncoding (Join-Path $root 'config.json') $true 'CRLF' | Should Be 'ok'
  }
  It 'models.txt is UTF-8 no-BOM + LF' {
    Test-FileEncoding (Join-Path $root 'models.txt') $false 'LF' | Should Be 'ok'
  }
}

Describe 'ConvertFrom-Jsonc' {
  It 'strips line and block comments but keeps // inside strings' {
    $text = @'
{
  // line comment
  "a": 1, /* block comment */
  "b": "http://x//y"
}
'@
    $o = ConvertFrom-Jsonc $text
    $o.a | Should Be 1
    $o.b | Should Be 'http://x//y'
  }
}

Describe 'Sync-Models' {
  It 'keeps deepseek first, sorts the rest, and preserves the header' {
    $old = $env:OC_UNLIMITED_SELFTEST_LIVE
    try {
      $env:OC_UNLIMITED_SELFTEST_LIVE = 'zeta-free,deepseek-v4.1-flash-free,alpha-free,beta-free'
      $tf = Join-Path $TestDrive 'models.txt'
      [IO.File]::WriteAllText($tf, "# header`nold-free`n", (New-Object System.Text.UTF8Encoding($false)))
      Sync-Models -Path $tf -Quiet | Should Be $true
      $lines = @(Get-Content $tf)
      $lines[0] | Should Be '# header'
      ($lines -join ',') | Should Be '# header,deepseek-v4.1-flash-free,alpha-free,beta-free,zeta-free'
      $bytes = [IO.File]::ReadAllBytes($tf)
      (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) | Should Be $false
    } finally {
      $env:OC_UNLIMITED_SELFTEST_LIVE = $old
    }
  }
  It 'returns false when no models are available' {
    $old = $env:OC_UNLIMITED_SELFTEST_LIVE
    try {
      $env:OC_UNLIMITED_SELFTEST_LIVE = ' '
      Sync-Models -Path (Join-Path $TestDrive 'empty.txt') -Quiet | Should Be $false
    } finally {
      $env:OC_UNLIMITED_SELFTEST_LIVE = $old
    }
  }
}

Describe 'Protect-Text' {
  It 'redacts JSON keys, bearer tokens, and WARP private keys' {
    $text = '{"apiKey":"secret123","server_keys":["key-one"]}' + "`n" +
      'Authorization: Bearer abcdef123456' + "`n" +
      'PrivateKey = AAAAbbbbCCCCdddd' + "`n"
    $r = Protect-Text $text
    $r | Should Not Match 'secret123'
    $r | Should Not Match 'key-one'
    $r | Should Not Match 'abcdef123456'
    $r | Should Not Match 'AAAAbbbbCCCCdddd'
    $r | Should Match '<redacted>'
  }
  It 'redacts PEM private keys' {
    $text = "-----BEGIN PRIVATE KEY-----`nMIIEvQIBADANBgkq`n-----END PRIVATE KEY-----"
    (Protect-Text $text) | Should Be '<redacted-private-key>'
  }
}

Describe 'doctor --json' {
  It 'returns parseable JSON with the documented shape' {
    $raw = [string](Show-Doctor -Json)
    $o = $raw | ConvertFrom-Json
    $o.generated | Should Not BeNullOrEmpty
    $o.root | Should Be $root
    ($o.PSObject.Properties.Name -contains 'fail') | Should Be $true
    ($o.PSObject.Properties.Name -contains 'warn') | Should Be $true
    ($o.PSObject.Properties.Name -contains 'fixes') | Should Be $true
    @($o.results).Count | Should BeGreaterThan 3
    $first = @($o.results)[0]
    ($first.PSObject.Properties.Name -contains 'id') | Should Be $true
    ($first.PSObject.Properties.Name -contains 'status') | Should Be $true
    ($first.PSObject.Properties.Name -contains 'message') | Should Be $true
    (@($o.results | ForEach-Object { $_.status }) -contains 'PASS') | Should Be $true
  }
  It 'runs the config.json schema check' {
    $raw = [string](Show-Doctor -Json)
    $o = $raw | ConvertFrom-Json
    $msgs = (@($o.results) | ForEach-Object { $_.message }) -join "`n"
    $msgs | Should Match 'config\.json (top-level|section|parse)'
  }
}

Describe 'Wait-Until' {
  It 'returns as soon as the condition is true' {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Wait-Until { $true } 5 100
    $sw.Stop()
    $r | Should Be $true
    $sw.Elapsed.TotalSeconds | Should BeLessThan 2
  }
  It 'gives up at the timeout' {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Wait-Until { $false } 1 200
    $sw.Stop()
    $r | Should Be $false
    $sw.Elapsed.TotalSeconds | Should BeGreaterThan 0.8
    $sw.Elapsed.TotalSeconds | Should BeLessThan 4
  }
  It 'polls until a late condition turns true' {
    $script:waitHits = 0
    $r = Wait-Until { $script:waitHits++; $script:waitHits -ge 3 } 3 100
    $r | Should Be $true
    $script:waitHits | Should BeGreaterThan 2
    Remove-Variable waitHits -Scope Script -ErrorAction SilentlyContinue
  }
  It 'sees caller locals through GetNewClosure' {
    function Test-ClosureWait {
      $flag = $true
      Wait-Until ({ $flag }.GetNewClosure()) 2 100
    }
    (Test-ClosureWait) | Should Be $true
  }
}


Describe 'wgcf registration backoff' {
  It 'parses Retry-After header and prose' {
    Get-WgcfRetryAfterSeconds 'Retry-After: 37' | Should Be 37
    Get-WgcfRetryAfterSeconds 'try again in 12 seconds' | Should Be 12
    Get-WgcfRetryAfterSeconds 'nothing here' | Should Be 0
  }
  It 'caps the backoff and honours a hint' {
    (Get-WgcfRegisterBackoff -Attempt 5) | Should BeLessThan ($script:RegisterBackoffMaxSec + 2)
    (Get-WgcfRegisterBackoff -Attempt 2 -RetryAfter 30) | Should Be 30
    (Get-WgcfRegisterBackoff -Attempt 2 -RetryAfter 9999) | Should Be $script:RegisterBackoffMaxSec
  }
  It 'round-trips the throttle gate in TestDrive' {
    $oldDir = $script:wgcfDir
    $oldFile = $script:wgcfThrottleFile
    $script:wgcfDir = $TestDrive
    $script:wgcfThrottleFile = Join-Path $TestDrive 'throttle.json'
    try {
      Clear-WgcfRegisterThrottle
      (Read-WgcfRegisterThrottle) | Should Be 0
      Write-WgcfRegisterThrottle -Seconds 40 -Strikes 2
      $r = Read-WgcfRegisterThrottle
      $r | Should BeGreaterThan 30
      $r | Should BeLessThan 41
      Clear-WgcfRegisterThrottle
      (Read-WgcfRegisterThrottle) | Should Be 0
    } finally {
      $script:wgcfDir = $oldDir
      $script:wgcfThrottleFile = $oldFile
    }
  }
  It 'extends work past the monotonic high-water index' {
    $oldDir = $script:wgcfDir
    $oldScan = $script:wgcfScanFile
    $script:wgcfDir = Join-Path $TestDrive 'pool'
    $script:wgcfScanFile = Join-Path $script:wgcfDir 'scan.json'
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    try {
      New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_02') -Force | Out-Null
      Set-Content (Join-Path $script:wgcfDir 'account_02\wgcf-account.toml') 'x' -Encoding ASCII
      (@{ next = 1; pass = 0; top = 50; dir = 'asc' } | ConvertTo-Json -Compress) | Set-Content $script:wgcfScanFile -Encoding UTF8
      $work = @(Get-WgcfRegisterWork -Add 2)
      $work[0].Name | Should Be 'account_02'
      $work[0].Type | Should Be 'generate'
      $work[1].Name | Should Be 'account_51'
    } finally {
      $script:wgcfDir = $oldDir
      $script:wgcfScanFile = $oldScan
    }
  }
  It 'never refills an empty failed slot - allocates past the high-water instead' {
    $oldDir = $script:wgcfDir
    $oldScan = $script:wgcfScanFile
    $script:wgcfDir = Join-Path $TestDrive 'pool-empty'
    $script:wgcfScanFile = Join-Path $script:wgcfDir 'scan.json'
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    try {
      foreach ($n in @(40, 41)) {
        New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir ("account_$n")) -Force | Out-Null
      }
      Set-Content (Join-Path $script:wgcfDir 'account_40\wgcf-account.toml') 'x' -Encoding ASCII
      Set-Content (Join-Path $script:wgcfDir 'account_40\wgcf-profile.conf') 'x' -Encoding ASCII
      (@{ next = 1; pass = 0; top = 41; dir = 'asc' } | ConvertTo-Json -Compress) | Set-Content $script:wgcfScanFile -Encoding UTF8
      $work = @(Get-WgcfRegisterWork -Add 2)
      # account_41 is empty (no account, no profile): skipped, not reused.
      ($work | Where-Object { $_.Name -eq 'account_41' }).Count | Should Be 0
      $work[0].Name | Should Be 'account_42'
      $work[1].Name | Should Be 'account_43'
    } finally {
      $script:wgcfDir = $oldDir
      $script:wgcfScanFile = $oldScan
    }
  }
  It 'prunes an abandoned empty slot once it is past the grace window' {
    $oldDir = $script:wgcfDir
    $oldScan = $script:wgcfScanFile
    $script:wgcfDir = Join-Path $TestDrive 'pool-prune'
    $script:wgcfScanFile = Join-Path $script:wgcfDir 'scan.json'
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    try {
      Set-Content (Join-Path (New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_50') -Force).FullName 'register.log') 'old' -Encoding ASCII
      (Get-Item (Join-Path $script:wgcfDir 'account_50')).LastWriteTime = (Get-Date).AddMinutes(-11)
      (@{ next = 1; pass = 0; top = 50; dir = 'asc' } | ConvertTo-Json -Compress) | Set-Content $script:wgcfScanFile -Encoding UTF8
      $work = @(Get-WgcfRegisterWork -Add 1)
      (Test-Path (Join-Path $script:wgcfDir 'account_50')) | Should Be $false
      # the retired index is consumed (high-water stays 50), so work starts at 51
      $work[0].Name | Should Be 'account_51'
    } finally {
      $script:wgcfDir = $oldDir
      $script:wgcfScanFile = $oldScan
    }
  }
}

Describe 'wgcf endpoint retry' {
  It 'returns the configured port order by default' {
    $o = @(Get-WgcfEndpointPortOrder)
    ($o -join ',') | Should Be ($script:WgcfDefaultPorts -join ',')
    $o[0] | Should Be 2408
  }
  It 'keeps an explicit port order' {
    (@(Get-WgcfEndpointPortOrder -Ports @(1701, 2408)) -join ',') | Should Be '1701,2408'
  }
  It 'cycles ports across attempts and wraps' {
    $p = @(2408, 1701, 4500, 500)
    (Get-WgcfRetryEndpoint -PeerHost '162.159.192.1' -Attempt 0 -Ports $p) | Should Be '162.159.192.1:2408'
    (Get-WgcfRetryEndpoint -PeerHost '162.159.192.1' -Attempt 1 -Ports $p) | Should Be '162.159.192.1:1701'
    (Get-WgcfRetryEndpoint -PeerHost '162.159.192.1' -Attempt 4 -Ports $p) | Should Be '162.159.192.1:2408'
  }
  It 'falls back to the pinned host when none is given' {
    (Get-WgcfRetryEndpoint -Attempt 0) | Should Be '162.159.192.1:2408'
  }
  It 'has a retry budget above one' {
    $script:NetRetryAttempts | Should BeGreaterThan 1
  }
  It 'writes snapshot fields as real tabs, not literal backtick-t' {
    $line = Format-WgcfAttemptSnapshotLine 'account_01' 'no-handshake' 'disconnected' 'wgcf-active' 'wgcf-active' 'none' '0' '162.159.192.1:1701'
    ($line -split "`t").Count | Should Be 9
    $line.Contains('`t') | Should Be $false
    $line.EndsWith('endpoint=162.159.192.1:1701') | Should Be $true
  }
  It 'records a retry prefix without changing the code column' {
    $oldDir = $script:wgcfDir
    $oldLog = $script:accountAttemptLog
    $script:wgcfDir = $TestDrive
    $script:accountAttemptLog = Join-Path $TestDrive 'attempts.log'
    try {
      Record-AccountAttempt 'account_09' 'NET' -Prefix 'retry port=162.159.192.1:2408'
      $l = @(Get-Content $script:accountAttemptLog)[0] -split "`t"
      $l.Count | Should Be 4
      $l[1] | Should Be 'account_09'
      $l[2] | Should Be 'NET'
      $l[3] | Should Be 'retry port=162.159.192.1:2408'
    } finally {
      $script:wgcfDir = $oldDir
      $script:accountAttemptLog = $oldLog
    }
  }
}
Describe 'wgcf port preference' {
  It 'keeps the default order and includes 988' {
    $o = @(Get-WgcfEndpointPortOrder)
    $o[0] | Should Be 2408
    ($o -contains 988) | Should Be $true
  }
  It 'puts proven ports first but never drops a default' {
    $oldFile = $script:WgcfPortPrefFile
    $oldDir = $script:wgcfDir
    $script:wgcfDir = $TestDrive
    $script:WgcfPortPrefFile = Join-Path $TestDrive 'ports.json'
    $script:WgcfPortPrefCache = $null
    try {
      (Save-WgcfPortPref -Ports @(8854, 988) -Source 'test') | Should Be $true
      $p = @(Get-WgcfProbePortOrder)
      $p[0] | Should Be 8854
      $p[1] | Should Be 988
      foreach ($d in @($script:WgcfDefaultPorts)) { ($p -contains $d) | Should Be $true }
    } finally {
      $script:WgcfPortPrefFile = $oldFile
      $script:wgcfDir = $oldDir
      $script:WgcfPortPrefCache = $null
    }
  }
  It 'ignores a corrupt or out-of-range preference file' {
    $oldFile = $script:WgcfPortPrefFile
    $script:WgcfPortPrefFile = Join-Path $TestDrive 'ports-bad.json'
    $script:WgcfPortPrefCache = $null
    try {
      Set-Content -LiteralPath $script:WgcfPortPrefFile -Value '{not json' -Encoding UTF8
      (@(Read-WgcfPortPref)).Count | Should Be 0
      '{"ports":[0,70000,"x",988,988,8854,-1]}' | Set-Content -LiteralPath $script:WgcfPortPrefFile -Encoding UTF8
      $script:WgcfPortPrefCache = $null
      ((@(Read-WgcfPortPref)) -join ',') | Should Be '988,8854'
    } finally {
      $script:WgcfPortPrefFile = $oldFile
      $script:WgcfPortPrefCache = $null
    }
  }
  It 'keeps an explicit port list verbatim' {
    ((@(Get-WgcfProbePortOrder -Ports @(1701, 2408))) -join ',') | Should Be '1701,2408'
  }
}
Describe 'wgcf port scan verdicts' {
  It 'reads a trace ip as data' {
    (Get-WgcfPortVerdict -TraceIp '1.2.3.4' -LogText '') | Should Be 'data'
  }
  It 'reads a received handshake response as handshake-only' {
    (Get-WgcfPortVerdict -TraceIp '' -LogText 'peer(x) - Received handshake response from peer') | Should Be 'handshake'
  }
  It 'reads a sent-but-unanswered initiation as no-handshake' {
    (Get-WgcfPortVerdict -TraceIp '' -LogText 'peer(x) - Sending handshake initiation') | Should Be 'no-handshake'
    (Get-WgcfPortVerdict -TraceIp '' -LogText 'Handshake did not complete after 5 seconds') | Should Be 'no-handshake'
  }
  It 'falls back to no-connect when nothing was tried' {
    (Get-WgcfPortVerdict -TraceIp '' -LogText '') | Should Be 'no-connect'
  }
}
Describe 'wgcf test attempt budget' {
  It 'keeps the full rotation budget by default' {
    (Get-WgcfTestAttempts) | Should Be $script:NetRetryAttempts
  }
  It 'caps an audit sweep at 2 ports' {
    (Get-WgcfTestAttempts -Audit) | Should Be 2
  }
  It 'caps a just-registered account at 2 ports' {
    (Get-WgcfTestAttempts -Fresh) | Should Be $script:FreshNetRetryCap
    (Get-WgcfTestAttempts -Audit:$false -Fresh:$false) | Should Be $script:NetRetryAttempts
  }
  It 'never returns less than one attempt' {
    $old = $script:NetRetryAttempts
    try {
      $script:NetRetryAttempts = 0
      (Get-WgcfTestAttempts -Fresh) | Should Be 1
    } finally { $script:NetRetryAttempts = $old }
  }
}

Describe 'wgcf pool growth target' {
  It 'caps one refill round at GrowBatch' {
    (Get-WgcfGrowBatch -Existing 0 -Deficit 40) | Should Be $script:GrowBatch
  }
  It 'registers only the remaining deficit below the target' {
    # 1:1 policy: one active block, one verified spare - the default deficit is
    # the whole target.
    (Get-WgcfGrowBatch -Existing 0) | Should Be $script:InventoryTarget
    (Get-WgcfGrowBatch -Existing 0 -Deficit 3) | Should Be 3
    (Get-WgcfGrowBatch -Existing 2) | Should Be 0
  }
  It 'grows nothing when the clean set already meets the target' {
    (Get-WgcfGrowBatch -Existing $script:InventoryTarget) | Should Be 0
    (Get-WgcfGrowBatch -Existing ($script:InventoryTarget + 25)) | Should Be 0
    (Get-WgcfGrowBatch -Existing 0 -Deficit 0) | Should Be 0
  }
  It 'uses the inventory targets (1 stored, low water 0, ceiling 50)' {
    $script:InventoryTarget | Should Be 1
    $script:InventoryLowWater | Should Be 0
    $script:InventoryMax | Should Be 50
  }
}

Describe 'wgcf manual register room' {
  It 'never caps a requested registration (creation is unlimited)' {
    (Get-WgcfRegisterRoom -Existing 0 -Requested 6) | Should Be 6
    (Get-WgcfRegisterRoom -Existing 17 -Requested 6) | Should Be 6
  }
  It 'still allows adds at or above the stored target' {
    (Get-WgcfRegisterRoom -Existing $script:InventoryTarget -Requested 6) | Should Be 6
    (Get-WgcfRegisterRoom -Existing ($script:InventoryTarget + 5) -Requested 6) | Should Be 6
  }
  It 'never returns a negative room' {
    (Get-WgcfRegisterRoom -Existing 4 -Requested -3) | Should Be 0
  }
}

Describe 'wgcf register -NoScan' {
  It 'detects -NoScan in any casing or dash form' {
    (Test-WgcfRegisterNoScan @('6', '-NoScan')) | Should Be $true
    (Test-WgcfRegisterNoScan @('-noscan')) | Should Be $true
    (Test-WgcfRegisterNoScan @('--NoScan')) | Should Be $true
  }
  It 'is false for a plain count or another flag' {
    (Test-WgcfRegisterNoScan @('6')) | Should Be $false
    (Test-WgcfRegisterNoScan @('6', '-Rotate')) | Should Be $false
    (Test-WgcfRegisterNoScan @()) | Should Be $false
    (Test-WgcfRegisterNoScan $null) | Should Be $false
  }
}

Describe 'wgcf read-only scan under the usque lane' {
  It 'allows wgcf-parallel only with -NoDelete' {
    (Test-WgcfReadOnlyScan 'wgcf-parallel' @('6', '-NoDelete')) | Should Be $true
    (Test-WgcfReadOnlyScan 'wgcf-parallel' @('--NoDelete')) | Should Be $true
    (Test-WgcfReadOnlyScan 'wgcf-parallel' @('6')) | Should Be $false
    (Test-WgcfReadOnlyScan 'wgcf-parallel' @()) | Should Be $false
  }
  It 'rejects a parallel scan that also asks to delete' {
    (Test-WgcfReadOnlyScan 'wgcf-parallel' @('-NoDelete', '-Delete')) | Should Be $false
  }
  It 'allows wgcf-rescan unless -Delete is present' {
    (Test-WgcfReadOnlyScan 'wgcf-rescan' @('6')) | Should Be $true
    (Test-WgcfReadOnlyScan 'wgcf-rescan' @()) | Should Be $true
    (Test-WgcfReadOnlyScan 'wgcf-rescan' @('6', '-Delete')) | Should Be $false
  }
  It 'never opens the lane to other wgcf commands' {
    (Test-WgcfReadOnlyScan 'wgcf-audit' @('6')) | Should Be $false
    (Test-WgcfReadOnlyScan 'wgcf-inventory' @()) | Should Be $false
    (Test-WgcfReadOnlyScan 'wgcf-fresh' @()) | Should Be $false
  }
}

Describe 'usque exit /64 splitting' {
  It 'collapses an address to its /64 prefix' {
    Get-UsqueSubnet64 '2a09:bac5:4fa4:2e1e::498:11' | Should Be '2a09:bac5:4fa4:2e1e'
  }
  It 'returns empty for a missing address' {
    Get-UsqueSubnet64 '' | Should Be ''
    Get-UsqueSubnet64 $null | Should Be ''
  }
  It 'returns the input when there are fewer than four hextets' {
    Get-UsqueSubnet64 '2a09:bac5' | Should Be '2a09:bac5'
  }
  It 'reports no target when every /64 is distinct' {
    $exits = @(
      [pscustomobject]@{ Port = 41106; Ip = '2a09:bac1:5ac0:8::1' }
      [pscustomobject]@{ Port = 41107; Ip = '2a09:bac5:4fa4:16d2::1' }
    )
    Find-UsqueReplaceTarget -Exits $exits | Should BeNullOrEmpty
  }
  It 'picks the last port of the largest duplicate group' {
    $exits = @(
      [pscustomobject]@{ Port = 41106; Ip = '2a09:bac1:5ac0:8::1' }
      [pscustomobject]@{ Port = 41107; Ip = '2a09:bac5:4fa4:16d2::1' }
      [pscustomobject]@{ Port = 41113; Ip = '2a09:bac1:5ac0:8::2' }
    )
    $t = Find-UsqueReplaceTarget -Exits $exits
    $t.Port | Should Be 41113
    $t.Subnet | Should Be '2a09:bac1:5ac0:8'
  }
  It 'ignores exits with no measured address' {
    $exits = @(
      [pscustomobject]@{ Port = 41106; Ip = '' }
      [pscustomobject]@{ Port = 41107; Ip = '2a09:bac5:4fa4:16d2::1' }
    )
    Find-UsqueReplaceTarget -Exits $exits | Should BeNullOrEmpty
  }
}

Describe 'wgcf inventory policy' {
  It 'clamps the target to the stored ceiling and keeps the low-water mark below it' {
    $ot = $script:wgcfDir
    $oldA = $accountAttemptLog
    $oldR = $wgcfRecycleLog
    $td = Join-Path $TestDrive 'inv-dry'
    New-Item -ItemType Directory -Path $td -Force | Out-Null
    $script:wgcfDir = $td
    try {
      $r = Repair-WgcfInventory -Target 999 -LowWater 999 -DryRun
      $r.DryRun | Should Be $true
      $r.Target | Should Be $script:InventoryMax
      $r.LowWater | Should Be ($script:InventoryMax - 1)
      $r.Inventory | Should Be 0
      # Dry run must not create, test or delete anything.
      @(Get-ChildItem $td).Count | Should Be 0
    } finally {
      $script:wgcfDir = $ot
      $script:accountAttemptLog = $oldA
      $script:wgcfRecycleLog = $oldR
    }
  }
  It 'treats a pool at the stored target as nothing to refill' {
    $old = @($script:wgcfDir, $accountAttemptLog, $accountBurnLog, $wgcfRecycleLog)
    $td = Join-Path $TestDrive 'inv-at-target'
    New-Item -ItemType Directory -Path $td -Force | Out-Null
    $script:wgcfDir = $td
    $script:accountAttemptLog = Join-Path $td 'attempts.log'
    $script:accountBurnLog = Join-Path $td 'burns.log'
    $script:wgcfRecycleLog = Join-Path $td 'recycle.log'
    $d = New-Item -ItemType Directory -Path (Join-Path $td 'account_01') -Force
    Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value ("{0}`taccount_01`t200`t2a09:bac5::/64" -f $ts) -Encoding UTF8
    try {
      $r = Repair-WgcfInventory -Target 1 -LowWater 0 -DryRun
      $r.Inventory | Should Be 1
      $r.DryRun | Should Be $true
    } finally {
      $script:wgcfDir = $old[0]
      $script:accountAttemptLog = $old[1]
      $script:accountBurnLog = $old[2]
      $script:wgcfRecycleLog = $old[3]
    }
  }
}

Describe 'reactive-only inventory policy' {
  It 'never refills on a schedule, only on a forced sweep' {
    $old = $script:ReactiveRotationOnly
    try {
      $script:ReactiveRotationOnly = $true
      (Test-WgcfInventoryRefillDue -Clean 0 -Target 20 -LowWater 5) | Should Be $false
      (Test-WgcfInventoryRefillDue -Clean 19 -Target 20 -LowWater 5 -Debt 2) | Should Be $false
      (Test-WgcfInventoryRefillDue -Clean 20 -Target 20 -LowWater 5 -Force) | Should Be $true
    } finally { $script:ReactiveRotationOnly = $old }
  }
  It 'ships with the policy enabled' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $oc | Should Match '\$script:ReactiveRotationOnly = \$true'
  }
  It 'gates the panel proactive triggers on the same flag' {
    $gui = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match '\$script:WgcfReactiveOnly = \$true'
    $gui | Should Match '\$quotaWarm = \(-not \$script:WgcfReactiveOnly\)'
    $gui | Should Match 'if \(-not \$script:WgcfReactiveOnly -and -not \$due'
  }
}

Describe 'wgcf inventory refill trigger' {
  It 'starts a refill at the low-water mark, not only below it' {
    (Test-WgcfInventoryRefillDue -Clean 5 -Target 20 -LowWater 5) | Should Be $true
    (Test-WgcfInventoryRefillDue -Clean 4 -Target 20 -LowWater 5) | Should Be $true
    (Test-WgcfInventoryRefillDue -Clean 0 -Target 20 -LowWater 5) | Should Be $true
  }
  It 'leaves a pool above the mark but below target to ordinary evidence' {
    (Test-WgcfInventoryRefillDue -Clean 6 -Target 20 -LowWater 5) | Should Be $false
    (Test-WgcfInventoryRefillDue -Clean 19 -Target 20 -LowWater 5) | Should Be $false
  }
  It 'leaves a pool at or above the stored target alone' {
    (Test-WgcfInventoryRefillDue -Clean 20 -Target 20 -LowWater 5) | Should Be $false
    (Test-WgcfInventoryRefillDue -Clean 31 -Target 20 -LowWater 5) | Should Be $false
  }
  It 'forces a sweep on demand' {
    (Test-WgcfInventoryRefillDue -Clean 20 -Target 20 -LowWater 5 -Force) | Should Be $true
  }
  It 'is what the panel scheduler and wgcf-register both consult' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Auto-ScaleWarpPool.*?Test-WgcfInventoryRefillDue -Clean \$clean'
    $oc | Should Match '(?s)wgcf-register: scanning up to.*?Test-WgcfInventoryRefillDue -Clean \$cleanNow'
  }
  It 'forwards the autoscale -Force switch into the due check and the sweep' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Auto-ScaleWarpPool.*?Test-WgcfInventoryRefillDue -Clean \$clean.*?-Debt \$debt -Force:\$Force'
    $oc | Should Match 'Repair-WgcfInventory -Model \$Model -Force:\$Force'
  }
}

Describe 'wgcf exhaustion refill ledger' {
  function New-RefillPool([int]$Count) {
    for ($i = 1; $i -le $Count; $i++) {
      $n = ('account_{0:00}' -f $i)
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
    }
  }
  BeforeEach {
    $script:oldLedger = @($script:wgcfDir, $accountAttemptLog, $script:accountBurnLog, $wgcfRecycleLog, $script:RefillDebtFile, $script:KeepAccounts)
    $script:wgcfDir = Join-Path $TestDrive ('refill-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
    $script:wgcfRecycleLog = Join-Path $script:wgcfDir 'recycle.log'
    $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
    $script:KeepAccounts = @('account_168', 'account_175')
  }
  AfterEach {
    if ($script:oldLedger) {
      $script:wgcfDir = $script:oldLedger[0]
      $script:accountAttemptLog = $script:oldLedger[1]
      $script:accountBurnLog = $script:oldLedger[2]
      $script:wgcfRecycleLog = $script:oldLedger[3]
      $script:RefillDebtFile = $script:oldLedger[4]
      $script:KeepAccounts = $script:oldLedger[5]
    }
  }
  It 'starts at zero when the ledger file does not exist' {
    (Test-Path -LiteralPath $script:RefillDebtFile) | Should Be $false
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'persists, adds and clamps the debt' {
    Write-WgcfRefillDebt 5
    (Read-WgcfRefillDebt) | Should Be 5
    Add-WgcfRefillDebt -Count 3 -Reason 'test'
    (Read-WgcfRefillDebt) | Should Be 8
    Write-WgcfRefillDebt 99999
    (Read-WgcfRefillDebt) | Should Be ([int64]$script:InventoryMax * 2)
    Write-WgcfRefillDebt -4
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'reads a corrupt ledger as zero instead of failing' {
    Set-Content -LiteralPath $script:RefillDebtFile -Value 'not json' -Encoding ASCII
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'adds no debt while refill is disabled' {
    $oldOn = $script:RefillOnExhaust
    try {
      $script:RefillOnExhaust = $false
      Add-WgcfRefillDebt -Count 2 -Reason 'test'
      (Read-WgcfRefillDebt) | Should Be 0
    } finally {
      $script:RefillOnExhaust = $oldOn
    }
  }
  It 'uses the larger of target deficit and debt, clamped to the ceiling and batch' {
    (Get-WgcfRefillNeed -Clean 10 -Target 20 -Debt 0 -Profiles 30 -Ceiling 50) | Should Be 10
    # 1:1 policy: debt accelerates a due refill but never registers past the
    # stored target - a 4-debt pool 2 under target registers 2, not 4.
    (Get-WgcfRefillNeed -Clean 18 -Target 20 -Debt 4 -Profiles 30 -Ceiling 50) | Should Be 2
    (Get-WgcfRefillNeed -Clean 0 -Target 20 -Debt 0 -Profiles 45 -Ceiling 50) | Should Be 5
    (Get-WgcfRefillNeed -Clean 0 -Target 20 -Debt 9 -Profiles 48 -Ceiling 50) | Should Be 2
    (Get-WgcfRefillNeed -Clean 0 -Target 20 -Debt 9 -Profiles 50 -Ceiling 50) | Should Be 0
    (Get-WgcfRefillNeed -Clean 0 -Target 20 -Debt 9 -Profiles 0 -Ceiling 50 -MaxBatch 6) | Should Be 6
  }
  It 'debt triggers a refill only below the stored target' {
    (Test-WgcfInventoryRefillDue -Clean 19 -Target 20 -LowWater 5 -Debt 2) | Should Be $true
    (Test-WgcfInventoryRefillDue -Clean 20 -Target 20 -LowWater 5 -Debt 2) | Should Be $false
    (Test-WgcfInventoryRefillDue -Clean 20 -Target 20 -LowWater 5 -Debt 0) | Should Be $false
  }
  It 'books weights only when an account is actually removed' {
    New-RefillPool 4
    Write-WgcfRefillDebt 0
    (Remove-WgcfAccount 'account_02' 'unreachable (test)' '' -RefillWeight 1) | Should Be $true
    (Read-WgcfRefillDebt) | Should Be 1
    (Remove-WgcfAccount 'account_03' 'burned (test)' '' -RefillWeight 2) | Should Be $true
    (Read-WgcfRefillDebt) | Should Be 3
  }
  It 'books no debt for an active or pinned account' {
    New-RefillPool 4
    Write-WgcfRefillDebt 0
    (Remove-WgcfAccount 'account_02' 'test' 'account_02' -RefillWeight 2) | Should Be $false
    (Remove-WgcfAccount 'account_168' 'test' '' -RefillWeight 2) | Should Be $false
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'books no debt when the last two accounts are protected' {
    New-RefillPool 2
    Write-WgcfRefillDebt 0
    (Remove-WgcfAccount 'account_01' 'test' '' -RefillWeight 2) | Should Be $false
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_01')) | Should Be $true
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'books no debt when the caller passes weight zero' {
    New-RefillPool 4
    Write-WgcfRefillDebt 0
    (Remove-WgcfAccount 'account_04' 'stale purge' '' -RefillWeight 0) | Should Be $true
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'weights burns and unreachables in rotation and settles debt on success' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match "Remove-WgcfAccount \`$d\.Name 'burned \(quota\)' \`$state\.active -RefillWeight \`$script:RefillBurnWeight"
    $oc | Should Match "unreachable \(rotation\)' \`$state\.active -RefillWeight \`$script:RefillDeadWeight"
    $oc | Should Match "unreachable \(fresh\)' \`$state\.active -RefillWeight \`$script:RefillDeadWeight"
    $oc | Should Match '(?s)if \(\$success\) \{.*?Invoke-WgcfRefillDebt -Model \$Model.*?return \$true'
  }
  It 'settles debt in the inventory sweep and the panel autoscale' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)Repair-WgcfInventory.*?Get-WgcfRefillNeed.*?Pay-WgcfRefillDebt -Count \$added'
    $oc | Should Match '(?s)function Auto-ScaleWarpPool.*?Read-WgcfRefillDebt.*?Test-WgcfInventoryRefillDue -Clean \$clean.*?-Debt \$debt'
  }
  It 'serializes the ledger read-modify-write under a dedicated mutex' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match "RefillDebtMutexName = 'Local\\OCUnlimitedRefillDebt'"
    $oc | Should Match '(?s)function Add-WgcfRefillDebt.*?RefillDebtMutexName.*?WaitOne'
    $oc | Should Match '(?s)function Write-WgcfRefillDebt.*?\$PID.*?\.tmp'
  }
  It 'loses no debt when several processes book at once' {
    Write-WgcfRefillDebt 0
    $ledger = $script:RefillDebtFile
    $mutexName = 'Local\OCUledger-' + [Guid]::NewGuid().ToString('N')
    $child = Join-Path $TestDrive ('ledger-child-' + [Guid]::NewGuid().ToString('N') + '.ps1')
    $ocPath = Join-Path $root 'oc2api.ps1'
    @"
`$env:OC2API_LIBRARY = '1'
. '$ocPath'
`$script:RefillDebtFile = '$ledger'
`$script:RefillOnExhaust = `$true
`$script:InventoryMax = 200
`$script:RefillDebtMutexName = '$mutexName'
Add-WgcfRefillDebt -Count 1 -Reason 'race'
"@ | Set-Content -LiteralPath $child -Encoding UTF8
    $n = 8
    $procs = @()
    for ($i = 0; $i -lt $n; $i++) {
      $procs += Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $child) -PassThru -WindowStyle Hidden
    }
    foreach ($p in $procs) {
      [void]$p.WaitForExit(30000)
      if (-not $p.HasExited) { try { $p.Kill() } catch {} }
    }
    (Read-WgcfRefillDebt) | Should Be $n
  }
}

Describe 'wgcf-use picks a clean account on demand' {
  BeforeEach {
    $script:oldPick = @($script:wgcfDir, $accountAttemptLog, $script:wgcfUseRequestFile)
    $script:wgcfDir = Join-Path $TestDrive ('pick-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:wgcfUseRequestFile = Join-Path $script:wgcfDir 'use-requested'
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    foreach ($spec in @(@{ n = 'account_01'; age = 600 }, @{ n = 'account_02'; age = 60 })) {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $spec.n) -Force
      $toml = Join-Path $d.FullName 'wgcf-account.toml'
      Set-Content -LiteralPath $toml 'x' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
      # The epoch is the identity's registration time; the 200 must be newer or
      # Get-WgcfCleanInventory ignores it (a freed index must not inherit rows).
      [IO.File]::SetLastWriteTimeUtc($toml, [DateTime]::UtcNow.AddSeconds(-($spec.age + 60)))
      Add-Content -LiteralPath $script:accountAttemptLog -Value ("{0}`t{1}`t200`t2a09:bac5::{2}::/64" -f ($now - $spec.age), $spec.n, $spec.age)
    }
  }
  AfterEach {
    if ($script:oldPick) {
      $script:wgcfDir = $script:oldPick[0]
      $script:accountAttemptLog = $script:oldPick[1]
      $script:wgcfUseRequestFile = $script:oldPick[2]
    }
  }
  It 'takes the freshest clean account that is not already on the wire' {
    (Get-WgcfUsePick -Active 'account_02').Name | Should Be 'account_01'
  }
  It 'prefers the freshest block even when another account is active' {
    (Get-WgcfUsePick -Active 'account_99').Name | Should Be 'account_02'
  }
  It 'confines an auto pick to the verified clean window' {
    $old = $script:VerifiedCleanWindow
    try {
      $script:VerifiedCleanWindow = 1
      # account_02 is the freshest (inside the 1-account window) and active;
      # account_01 is outside the window, so the pick must not leave it.
      (Get-WgcfUsePick -Active 'account_02').Name | Should Be 'account_02'
    } finally { $script:VerifiedCleanWindow = $old }
  }
  It 'falls back to the active block when it is the only clean one' {
    Remove-Item -LiteralPath (Join-Path $script:wgcfDir 'account_01') -Recurse -Force
    (Get-WgcfUsePick -Active 'account_02').Name | Should Be 'account_02'
  }
  It 'returns nothing when the pool has no clean block' {
    Remove-Item -LiteralPath $script:accountAttemptLog -Force
    (Get-WgcfUsePick -Active '') | Should Be $null
  }
}

Describe 'wgcf forced pick yields a running sweep' {
  It 'treats a fresh request as pending and a stale one as gone' {
    $ot = $script:wgcfDir
    $oldReq = $script:wgcfUseRequestFile
    $td = Join-Path $TestDrive ('req-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $td -Force | Out-Null
    $script:wgcfDir = $td
    $script:wgcfUseRequestFile = Join-Path $td 'use-requested'
    try {
      (Test-WgcfUseRequestPending) | Should Be $false
      New-WgcfUseRequest
      (Test-WgcfUseRequestPending) | Should Be $true
      Set-Content -LiteralPath $script:wgcfUseRequestFile -Value ([DateTimeOffset]::Now.ToUnixTimeSeconds() - 600) -Encoding ASCII
      (Test-WgcfUseRequestPending) | Should Be $false
      Set-Content -LiteralPath $script:wgcfUseRequestFile -Value 'not-a-timestamp' -Encoding ASCII
      (Test-WgcfUseRequestPending) | Should Be $false
      New-WgcfUseRequest
      Clear-WgcfUseRequest
      (Test-WgcfUseRequestPending) | Should Be $false
    } finally {
      $script:wgcfDir = $ot
      $script:wgcfUseRequestFile = $oldReq
    }
  }
  It 'stops an inventory sweep instead of blocking the pick' {
    $old = @($script:wgcfDir, $accountAttemptLog, $accountBurnLog, $wgcfRecycleLog, $script:wgcfUseRequestFile)
    $td = Join-Path $TestDrive ('yield-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $td -Force | Out-Null
    $script:wgcfDir = $td
    $script:accountAttemptLog = Join-Path $td 'attempts.log'
    $script:accountBurnLog = Join-Path $td 'burns.log'
    $script:wgcfRecycleLog = Join-Path $td 'recycle.log'
    $script:wgcfUseRequestFile = Join-Path $td 'use-requested'
    Set-Content -LiteralPath $script:wgcfUseRequestFile -Value ([DateTimeOffset]::Now.ToUnixTimeSeconds()) -Encoding ASCII
    try {
      $r = Repair-WgcfInventory -Force
      $r.Registered | Should Be 0
      $r.Rounds | Should Be 0
      @(Get-ChildItem $td -Directory -Filter 'account_*').Count | Should Be 0
    } finally {
      $script:wgcfDir = $old[0]
      $script:accountAttemptLog = $old[1]
      $script:accountBurnLog = $old[2]
      $script:wgcfRecycleLog = $old[3]
      $script:wgcfUseRequestFile = $old[4]
    }
  }
  It 'checks for the pick between rotation, registration and refill steps' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match "(?s)foreach \(\`$t in \`$targets\).*?Test-WgcfUseRequestPending"
    $oc | Should Match "(?s)a forced pick is pending - stopping rotation"
    $oc | Should Match "(?s)a forced pick is pending - stopping the fresh batch"
    $oc | Should Match "(?s)a forced pick is pending - stopping the sweep"
    $oc | Should Match '(?s)New-WgcfUseRequest.*?Enter-WgcfTunnelLock -TimeoutMs 70000'
  }
  It 'stops a userspace probe wave before it can overwrite a pick' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)for \(\$start = 0; \$start -lt \$Accounts\.Count.*?Test-WgcfUseRequestPending.*?stopping the probe wave'
  }
  It 'never restores a previous account over a pick that landed mid-run' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)a forced pick took the wire - leaving it active'
    $oc | Should Match '(?s)a forced pick took the wire - not restoring a previous account'
    $oc | Should Match '(?s)audit: a forced pick took the wire - leaving it active'
  }
  It 'keeps the marker alive after a successful pick and clears it on failure' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)Keep the marker alive.*?New-WgcfUseRequest\s*\r?\n\s*try \{'
    $oc | Should Match '(?s)did not produce egress; restoring previous egress.*?Clear-WgcfUseRequest'
  }
}

Describe 'wgcf unreachable account is deleted in the same sweep' {
  # The action is the single point where a probe verdict becomes a pool change,
  # so driving it directly proves the delete policy without touching the wire.
  BeforeEach {
    $script:oldInv = @($script:wgcfDir, $script:accountAttemptLog, $script:accountBurnLog, $script:wgcfRecycleLog, $script:wgcfStateFile, $script:RefillDebtFile)
    $script:wgcfDir = Join-Path $TestDrive ('pool-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    foreach ($n in @('account_01', 'account_02', 'account_03', 'account_04')) {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
    }
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
    $script:wgcfRecycleLog = Join-Path $script:wgcfDir 'recycle.log'
    $script:wgcfStateFile = Join-Path $script:wgcfDir 'state.json'
    Set-Content -LiteralPath $script:wgcfStateFile '{"active":"","method":"","updated":0}' -Encoding ASCII
    $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
  }
  AfterEach {
    if ($script:oldInv) {
      $script:wgcfDir = $script:oldInv[0]
      $script:accountAttemptLog = $script:oldInv[1]
      $script:accountBurnLog = $script:oldInv[2]
      $script:wgcfRecycleLog = $script:oldInv[3]
      $script:wgcfStateFile = $script:oldInv[4]
      $script:RefillDebtFile = $script:oldInv[5]
    }
  }
  It 'deletes a NET account on the first verdict' {
    Invoke-WgcfParallelAction -Name 'account_02' -Code 'NET' -Model 'm' -Active ''
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_02')) | Should Be $false
    (Get-Content -LiteralPath $script:wgcfRecycleLog -Raw) | Should Match 'unreachable \(parallel\)'
  }
  It 'cools a single 429 and records the burn without deleting the key' {
    Invoke-WgcfParallelAction -Name 'account_03' -Code '429' -Model 'm' -Active ''
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_03')) | Should Be $true
    (Get-Content -LiteralPath $script:accountBurnLog -Raw) | Should Match 'account_03'
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'recycles a burned account on the second consecutive 429' {
    Invoke-WgcfParallelAction -Name 'account_03' -Code '429' -Model 'm' -Active ''
    Invoke-WgcfParallelAction -Name 'account_03' -Code '429' -Model 'm' -Active ''
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_03')) | Should Be $false
    (Read-WgcfRefillDebt) | Should Be $script:RefillBurnWeight
  }
  It 'keeps everything under -NoDelete and records nothing (observation only)' {
    Invoke-WgcfParallelAction -Name 'account_04' -Code 'NET' -Model 'm' -Active '' -NoDelete
    Invoke-WgcfParallelAction -Name 'account_03' -Code '429' -Model 'm' -Active '' -NoDelete
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_04')) | Should Be $true
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_03')) | Should Be $true
    (Test-Path -LiteralPath $script:accountAttemptLog) | Should Be $false
    (Test-Path -LiteralPath $script:accountBurnLog) | Should Be $false
  }
  It 'keeps a clean account' {
    Invoke-WgcfParallelAction -Name 'account_01' -Code '200' -Prefix '2a09:bac5::/64' -Model 'm' -Active ''
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_01')) | Should Be $true
    (Get-Content -LiteralPath $script:accountAttemptLog -Raw) | Should Match '200'
  }
}

Describe 'wgcf all-NET recovery separates probe outage from dead blocks' {
  # The all-NET guard protects a healthy pool from a broken probe path, but it
  # must not trap a pool whose verified blocks genuinely went dark. These tests
  # drive the resolver and the sweep with a stubbed wave so no tunnel is touched.
  BeforeEach {
    $script:oldNet = @($script:wgcfDir, $script:wgcfStateFile, $script:accountAttemptLog, $script:accountBurnLog, $script:wgcfRecycleLog, $script:KeepAccounts, $script:ProbeStormFile, $script:ProbeHealthFile, $script:RefillDebtFile)
    $script:wgcfDir = Join-Path $TestDrive ('net-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    foreach ($n in @('account_01', 'account_02', 'account_03', 'account_04', 'account_05')) {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
    }
    $script:wgcfStateFile = Join-Path $script:wgcfDir 'state.json'
    Set-Content -LiteralPath $script:wgcfStateFile '{"active":"","method":"","updated":0}' -Encoding ASCII
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
    $script:wgcfRecycleLog = Join-Path $script:wgcfDir 'recycle.log'
    $script:ProbeStormFile = Join-Path $script:wgcfDir 'probe-net-streak.json'
    $script:ProbeHealthFile = Join-Path $script:wgcfDir 'probe-health.json'
    $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
    $script:KeepAccounts = @('account_05')
  }
  AfterEach {
    if ($script:oldNet) {
      $script:wgcfDir = $script:oldNet[0]
      $script:wgcfStateFile = $script:oldNet[1]
      $script:accountAttemptLog = $script:oldNet[2]
      $script:accountBurnLog = $script:oldNet[3]
      $script:wgcfRecycleLog = $script:oldNet[4]
      $script:KeepAccounts = $script:oldNet[5]
      $script:ProbeStormFile = $script:oldNet[6]
      $script:ProbeHealthFile = $script:oldNet[7]
      $script:RefillDebtFile = $script:oldNet[8]
    }
  }
  It 'prefers a pinned keep account and never the account on the wire' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t200" -f $ts),
      ("{0}`taccount_05`t200" -f $ts)
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $script:wgcfDir 'state.json') '{"active":"account_01","method":"","updated":0}' -Encoding ASCII
    (Get-WgcfProbeControlAccount -Exclude @('account_02')) | Should Be 'account_05'
  }
  It 'falls back to another stored-clean account, skipping the active one' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t200" -f $ts),
      ("{0}`taccount_02`t200" -f $ts)
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $script:wgcfDir 'state.json') '{"active":"account_02","method":"","updated":0}' -Encoding ASCII
    $script:KeepAccounts = @()
    (Get-WgcfProbeControlAccount -Exclude @('account_03')) | Should Be 'account_01'
  }
  It 'treats the NETs as real when the control account carries traffic' {
    Mock Invoke-WgcfParallelWave {
      $out = @()
      foreach ($a in @($Accounts)) {
        $n = [string]$a.Name
        if ($n -eq 'account_05') { $out += [pscustomobject]@{ Name = $n; Code = '200'; Prefix = '2a09:bac5::/64'; Egress = 'x' } }
        else { $out += [pscustomobject]@{ Name = $n; Code = 'NET'; Prefix = ''; Egress = '' } }
      }
      return $out
    }
    $real = Test-WgcfNetDeathsReal -Exclude @('account_01', 'account_02', 'account_03', 'account_04') -Model 'm'
    $real | Should Be $true
  }
  It 'keeps the pool when the control account is dark too' {
    Mock Invoke-WgcfParallelWave {
      $out = @()
      foreach ($a in @($Accounts)) { $out += [pscustomobject]@{ Name = [string]$a.Name; Code = 'NET'; Prefix = ''; Egress = '' } }
      return $out
    }
    $real = Test-WgcfNetDeathsReal -Exclude @('account_01', 'account_02', 'account_03', 'account_04') -Model 'm'
    $real | Should Be $false
    (Read-WgcfProbeStorm).Count | Should Be 1
  }
  It 'concludes the blocks are dead after the configured streak with no control' {
    $script:KeepAccounts = @()
    $ex = @('account_01', 'account_02')
    (Test-WgcfNetDeathsReal -Exclude $ex -Model 'm') | Should Be $false
    (Test-WgcfNetDeathsReal -Exclude $ex -Model 'm') | Should Be $false
    (Test-WgcfNetDeathsReal -Exclude $ex -Model 'm') | Should Be $true
  }
  It 'refuses the storm fallback while a fresh outage verdict stands' {
    # The real incident: repeated all-NET sweeps during an outage reached the
    # storm streak and reaped healthy blocks. A fresh durable down verdict must
    # outrank the streak and reset it, so the pool survives until the path heals.
    $script:KeepAccounts = @()
    $ex = @('account_01', 'account_02')
    Write-WgcfProbeHealth $false 'outage'
    foreach ($n in 1..4) {
      (Test-WgcfNetDeathsReal -Exclude $ex -Model 'm') | Should Be $false
    }
    (Read-WgcfProbeStorm).Count | Should Be 0
    (Test-WgcfProbePathDown) | Should Be $true
  }
  It 'never concludes dead blocks on the streak while a fresh probe-down verdict stands' {
    # The live mass-reap: three all-NET sweeps during an outage with no control
    # account pushed the streak to 3 and deleted a healthy pool. A fresh durable
    # "path is down" verdict must outrank the streak and clear it.
    $script:KeepAccounts = @()
    $ex = @('account_01', 'account_02')
    $names = (@($ex) | Sort-Object) -join ','
    $storm = '{0}' -f (@{ ts = [DateTimeOffset]::Now.ToUnixTimeSeconds(); count = 2; names = $names } | ConvertTo-Json -Compress)
    Set-Content -LiteralPath $script:ProbeStormFile -Value $storm -Encoding UTF8
    Write-WgcfProbeHealth $false 'outage'
    (Test-WgcfNetDeathsReal -Exclude $ex -Model 'm') | Should Be $false
    (Read-WgcfProbeStorm).Count | Should Be 0
  }
  It 'reaps the dead blocks in the sweep when the probe path is healthy' {
    Mock Get-WireproxyExe { 'C:\fake\wireproxy.exe' }
    Mock Invoke-WgcfParallelWave {
      $out = @()
      foreach ($a in @($Accounts)) {
        $n = [string]$a.Name
        if ($n -eq 'account_05') { $out += [pscustomobject]@{ Name = $n; Code = '200'; Prefix = '2a09:bac5::/64'; Egress = 'x' } }
        else { $out += [pscustomobject]@{ Name = $n; Code = 'NET'; Prefix = ''; Egress = '' } }
      }
      return $out
    }
    $r = Invoke-WgcfParallelCheck -Model 'm'
    $r.ProbeDown | Should Be $false
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_01')) | Should Be $false
    $r.Dead | Should Be 4
  }
  It 'keeps the blocks in the sweep when the probe path is down' {
    Mock Get-WireproxyExe { 'C:\fake\wireproxy.exe' }
    Mock Invoke-WgcfParallelWave {
      $out = @()
      foreach ($a in @($Accounts)) { $out += [pscustomobject]@{ Name = [string]$a.Name; Code = 'NET'; Prefix = ''; Egress = '' } }
      return $out
    }
    $r = Invoke-WgcfParallelCheck -Model 'm'
    $r.ProbeDown | Should Be $true
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_01')) | Should Be $true
  }
  It 'is wired into the panel recovery path' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match 'AutoScaleRefillGapSec'
    $gui | Should Match 'WgcfCleanLowWater'
  }
  It 'registers replacements after a confirmed-dead batch instead of re-probing it' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)confirmed-dead all-NET batch.*?Fall through to registration'
  }
}

Describe 'wgcf probe outage does not poison NET strikes' {
  # A NET verdict from a sweep that could not prove the probe path is healthy says
  # nothing about the block. These tests prove it never reaches attempts.log and
  # that a reap cannot act on an outage streak across processes.
  BeforeEach {
    $script:oldPh = @($script:wgcfDir, $script:wgcfStateFile, $script:accountAttemptLog, $script:accountBurnLog, $script:wgcfRecycleLog, $script:KeepAccounts, $script:ProbeStormFile, $script:ProbeHealthFile, $script:RefillDebtFile)
    $script:wgcfDir = Join-Path $TestDrive ('health-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    foreach ($n in @('account_01', 'account_02', 'account_03', 'account_04', 'account_05')) {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
    }
    $script:wgcfStateFile = Join-Path $script:wgcfDir 'state.json'
    Set-Content -LiteralPath $script:wgcfStateFile '{"active":"","method":"","updated":0}' -Encoding ASCII
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
    $script:wgcfRecycleLog = Join-Path $script:wgcfDir 'recycle.log'
    $script:ProbeStormFile = Join-Path $script:wgcfDir 'probe-net-streak.json'
    $script:ProbeHealthFile = Join-Path $script:wgcfDir 'probe-health.json'
    $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
    $script:KeepAccounts = @()
  }
  AfterEach {
    if ($script:oldPh) {
      $script:wgcfDir = $script:oldPh[0]
      $script:wgcfStateFile = $script:oldPh[1]
      $script:accountAttemptLog = $script:oldPh[2]
      $script:accountBurnLog = $script:oldPh[3]
      $script:wgcfRecycleLog = $script:oldPh[4]
      $script:KeepAccounts = $script:oldPh[5]
      $script:ProbeStormFile = $script:oldPh[6]
      $script:ProbeHealthFile = $script:oldPh[7]
      $script:RefillDebtFile = $script:oldPh[8]
    }
  }
  It 'does not record a NET strike when the sweep marked it suspect' {
    Invoke-WgcfParallelAction -Name 'account_02' -Code 'NET' -Model 'm' -Active '' -Suspect
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_02')) | Should Be $true
    if (Test-Path -LiteralPath $script:accountAttemptLog) {
      (Get-Content -LiteralPath $script:accountAttemptLog -Raw) | Should Not Match 'account_02'
    }
    (Get-WgcfNetStreak 'account_02') | Should Be 0
  }
  It 'tracks the probe path health and expires a stale verdict' {
    Write-WgcfProbeHealth $false 'test'
    (Test-WgcfProbePathDown) | Should Be $true
    Write-WgcfProbeHealth $true 'test'
    (Test-WgcfProbePathDown) | Should Be $false
  }
  It 'does not reap a NET streak while the probe path is known down' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds() + 5
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_02`tNET" -f $ts),
      ("{0}`taccount_02`tNET" -f $ts)
    ) -Encoding UTF8
    Write-WgcfProbeHealth $false 'outage'
    (Get-WgcfNetStreak 'account_02') | Should Be 2
    (Invoke-WgcfPoolReap -Model 'm' -Active '') | Should Be 0
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_02')) | Should Be $true
  }
  It 'reaps a NET streak once a healthy sweep proves the path works' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds() + 5
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_02`tNET" -f $ts),
      ("{0}`taccount_02`tNET" -f $ts)
    ) -Encoding UTF8
    Write-WgcfProbeHealth $true 'healthy'
    (Invoke-WgcfPoolReap -Model 'm' -Active '') | Should Be 1
    (Test-Path -LiteralPath (Join-Path $script:wgcfDir 'account_02')) | Should Be $false
  }
  It 'treats a single-account all-NET sweep as an outage' {
    Mock Get-WireproxyExe { 'C:\fake\wireproxy.exe' }
    Mock Invoke-WgcfParallelWave {
      return @([pscustomobject]@{ Name = [string]$Accounts[0].Name; Code = 'NET'; Prefix = ''; Egress = '' })
    }
    $r = Invoke-WgcfParallelCheck -Model 'm' -Batch 1
    $r.ProbeDown | Should Be $true
    $r.Tested | Should Be 1
  }
  It 'writes a down verdict and no strikes after an all-NET sweep' {
    Mock Get-WireproxyExe { 'C:\fake\wireproxy.exe' }
    Mock Invoke-WgcfParallelWave {
      $out = @()
      foreach ($a in @($Accounts)) { $out += [pscustomobject]@{ Name = [string]$a.Name; Code = 'NET'; Prefix = ''; Egress = '' } }
      return $out
    }
    [void](Invoke-WgcfParallelCheck -Model 'm')
    (Test-WgcfProbePathDown) | Should Be $true
    (Get-WgcfNetStreak 'account_01') | Should Be 0
  }
  It 'guards the audit reap and forces an IPv4 probe resolver' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)\$pr = Invoke-WgcfParallelCheck.*?if \(\[bool\]\$pr\.ProbeDown\) \{ 0 \} else \{ Invoke-WgcfPoolReap'
    $oc | Should Match 'DNS = 1\.1\.1\.1, 1\.0\.0\.1'
  }
}

Describe 'session resume validation' {
  It 'refuses a malformed session id' {
    (Invoke-SessionResume -Directory $TestDrive -SessionID 'not-a-session') | Should Be 1
  }
  It 'refuses an empty session id' {
    (Invoke-SessionResume -Directory $TestDrive -SessionID '') | Should Be 1
  }
  It 'refuses a missing directory before touching the gateway' {
    (Invoke-SessionResume -Directory (Join-Path $TestDrive 'nope') -SessionID 'ses_abc123') | Should Be 1
  }
}

Describe 'panel manager command queue' {
  # Run-Mgr lives in the WinForms panel, so extract the real function bodies and
  # drive them with a stubbed OS surface. This proves the queue contract (the
  # actual fix for clicks that vanished while a rotation was running) without
  # launching or disturbing the live panel.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $gtok = $null; $gerr = $null
  $gast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$gtok, [ref]$gerr)
  $gdefs = ($gast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Run-Mgr', 'Start-NextQueuedMgr') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  $script:PendingTimer = New-Object psobject
  $script:PendingTimer | Add-Member -MemberType ScriptMethod -Name Start -Value {}
  $script:CancelBtn = $null
  function Test-Elevated { return $false }
  function Test-MgrUnchanged { return $true }
  function Test-AdminCommand([string[]]$a) { return $true }
  function Disable-Buttons { $global:lblBusy.Text = 'working...' }
  function Enable-Buttons { $global:lblBusy.Text = '' }
  function Set-CancelActive([bool]$b) {}
  function Log([string]$s) { if ($script:QueuedLog) { [void]$script:QueuedLog.Add($s) } }
  function Start-HiddenCmd([string[]]$a, [string]$o, [string]$e) {
    [void]$script:Started.Add(($a -join ' '))
    return [pscustomobject]@{ Proc = $null; Wrapper = 'w'; Launcher = 'l' }
  }
  function Start-DeElevatedCmd([string[]]$a, [string]$o, [string]$e) { return $null }
  . ([scriptblock]::Create($gdefs))

  BeforeEach {
    $script:Pending = $null
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:MgrQueueMax = 8
    $script:Started = New-Object System.Collections.ArrayList
    $script:QueuedLog = New-Object System.Collections.ArrayList
    $global:lblBusy = New-Object psobject -Property @{ Text = '' }
  }

  It 'starts immediately when idle' {
    Run-Mgr @('fresh', 'm') 'fresh'
    $script:Started.Count | Should Be 1
    $script:Pending | Should Not Be $null
    $script:MgrQueue.Count | Should Be 0
  }
  It 'queues a click while busy instead of dropping it' {
    Run-Mgr @('fresh', 'm') 'fresh'
    Run-Mgr @('wgcf-use', 'account_270') 'force'
    $script:MgrQueue.Count | Should Be 1
    $script:Started.Count | Should Be 1
    $global:lblBusy.Text | Should Match '1 queued'
    $script:MgrQueue[0].Label | Should Be 'force'
  }
  It 'dedupes an identical queued command' {
    Run-Mgr @('fresh', 'm') 'fresh'
    Run-Mgr @('wgcf-use', 'account_270') 'force'
    Run-Mgr @('wgcf-use', 'account_270') 'force'
    $script:MgrQueue.Count | Should Be 1
  }
  It 'drains queued commands FIFO on completion' {
    Run-Mgr @('fresh', 'm') 'fresh'
    Run-Mgr @('wgcf-use', 'account_A') 'A'
    Run-Mgr @('wgcf-use', 'account_B') 'B'
    $script:Pending = $null
    Start-NextQueuedMgr
    $script:Started[1] | Should Be 'wgcf-use account_A'
    $script:Pending = $null
    Start-NextQueuedMgr
    $script:Started[2] | Should Be 'wgcf-use account_B'
    $script:MgrQueue.Count | Should Be 0
  }
  It 'bounds the queue at MgrQueueMax' {
    for ($i = 0; $i -lt 12; $i++) {
      $script:Pending = @{ Label = 'busy' }
      Run-Mgr @('wgcf-use', "account_$i") "force $i"
    }
    $script:MgrQueue.Count | Should Be 8
  }
}

Describe 'panel auto-rotate gate' {
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $atok = $null; $aerr = $null
  $aast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$atok, [ref]$aerr)
  $adefs = ($aast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { $_.Name -eq 'Maybe-WgcfSched' } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Run-Mgr {
    param([string[]]$CmdArgs, [string]$Label, [switch]$Background, [string]$Owner = '')
    [void]$script:ARStarted.Add(($CmdArgs -join ' '))
  }
  . ([scriptblock]::Create($adefs))

  BeforeEach {
    $script:ARStarted = New-Object System.Collections.ArrayList
    $script:WgcfSchedOn = $true
  }

  It 'does not rotate when the Auto-Rotate toggle is off' {
    $script:WgcfSchedOn = $false
    Maybe-WgcfSched
    $script:ARStarted.Count | Should Be 0
  }
  It 'has one Auto-Rotate control and no separate wgcf Sched toggle' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    ([regex]::Matches($gui, "New-Btn 'Auto-Rotate'")).Count | Should Be 1
    $gui.Contains("New-Btn 'wgcf Sched'") | Should Be $false
  }
  It 'persists the merged toggle under wgcfScheduler' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui | Should Match 'wgcfScheduler\s+=\s+\[bool\]\$script:WgcfSchedOn'
    $gui | Should Match "contains 'wgcfScheduler'"
  }
}

Describe 'panel force rotate priority' {
  # Force Rotate lives in the WinForms panel: extract the real bodies so the
  # priority/preempt contract is proven without touching the live tunnel.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ftok = $null; $ferr = $null
  $fast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ftok, [ref]$ferr)
  $fdefs = ($fast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Invoke-ForceRotate', 'Run-Mgr', 'Start-NextQueuedMgr') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  $script:PendingTimer = New-Object psobject
  $script:PendingTimer | Add-Member -MemberType ScriptMethod -Name Start -Value {}
  $script:CancelBtn = $null
  function Test-Elevated { return $false }
  function Test-MgrUnchanged { return $true }
  function Test-AdminCommand([string[]]$a) { return $true }
  function Disable-Buttons { $global:lblBusy.Text = 'working...' }
  function Enable-Buttons { $global:lblBusy.Text = '' }
  function Set-CancelActive([bool]$b) {}
  function Log([string]$s) {}
  function Get-SelectedModel { return 'test-model' }
  function Test-EgressRecoveryActive { return [bool]$script:GateActive }
  function Test-EgressRecoveryAllows { param([string]$Cmd = '', [string]$Owner = '') return $true }
  function Enter-EgressRecovery {
    param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0, [switch]$Preempt)
    [void]$script:Entered.Add(('{0}|{1}' -f $Owner, [bool]$Preempt))
    return $true
  }
  function Set-FreeUsageYield { [void]$script:YieldPosted.Add('yield') }
  function Clear-FreeUsageYield { [void]$script:YieldCleared.Add('clear') }
  function Start-HiddenCmd([string[]]$a, [string]$o, [string]$e) {
    [void]$script:Started.Add(($a -join ' '))
    return [pscustomobject]@{ Proc = $null; Wrapper = 'w'; Launcher = 'l' }
  }
  function Start-DeElevatedCmd([string[]]$a, [string]$o, [string]$e) { return $null }
  . ([scriptblock]::Create($fdefs))

  BeforeEach {
    $script:Pending = $null
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:MgrQueueMax = 8
    $script:Started = New-Object System.Collections.ArrayList
    $script:YieldPosted = New-Object System.Collections.ArrayList
    $script:YieldCleared = New-Object System.Collections.ArrayList
    $script:Entered = New-Object System.Collections.ArrayList
    $script:GateActive = $false
    $global:lblBusy = New-Object psobject -Property @{ Text = '' }
  }

  It 'rotates immediately when idle and does not post a yield' {
    Invoke-ForceRotate
    $script:Started[0] | Should Be 'wgcf-next test-model'
    $script:Pending.Owner | Should Be 'force-rotate'
    $script:YieldPosted.Count | Should Be 0
    $script:Entered.Count | Should Be 0
  }
  It 'preempts a running command: posts yield, takes an armed gate, queues priority' {
    $script:Pending = @{ Background = $true; Label = 'autoscale'; Cmd = 'autoscale'; Owner = 'sched' }
    $script:GateActive = $true
    Invoke-ForceRotate
    $script:YieldPosted.Count | Should Be 1
    $script:Entered.Count | Should Be 1
    $script:Entered[0] | Should Be 'force-rotate|True'
    $script:Started.Count | Should Be 0
    $script:MgrQueue.Count | Should Be 1
    $script:MgrQueue[0].Priority | Should Be $true
    $script:MgrQueue[0].Owner | Should Be 'force-rotate'
    $script:MgrQueue[0].Args[0] | Should Be 'wgcf-next'
  }
  It 'clears the yield marker before the priority rotation drains' {
    $script:Pending = @{ Background = $true; Label = 'autoscale'; Cmd = 'autoscale'; Owner = 'sched' }
    Invoke-ForceRotate
    $script:Pending = $null
    Start-NextQueuedMgr
    $script:YieldCleared.Count | Should Be 1
    $script:Started[0] | Should Be 'wgcf-next test-model'
    $script:Pending.Owner | Should Be 'force-rotate'
  }
}

Describe 'panel wgcf Fresh button' {
  It 'rotates via wgcf-next so a clean block cannot short-circuit it' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui.Contains("Run-Mgr @('wgcf-next', " + '$' + "m)") | Should Be $true
    $gui.Contains("Run-Mgr @('wgcf-fresh', " + '$' + "m)") | Should Be $false
  }
}

Describe 'panel wgcf picker Refresh' {
  It 'runs a read-only parallel scan when refreshing status' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui.Contains("`$bRefresh.Add_Click({") | Should Be $true
    $gui.Contains("Run-Mgr @('wgcf-parallel', '-NoDelete')") | Should Be $true
    $gui.Contains("wgcf-parallel', '-NoDelete') 'parallel wgcf scan (read-only)") | Should Be $true
  }
}

Describe 'panel wgcf picker Delete all' {
  # Pull the real helper out of the live script so the test exercises the same
  # selection logic the button uses, not a copy.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ptok = $null; $perr = $null
  $past = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ptok, [ref]$perr)
  $fdef = $past.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WgcfNonCleanTargets' }, $true) | Select-Object -First 1
  . ([scriptblock]::Create($fdef.Extent.Text))

  It 'is wired to a red Delete all button that calls wgcf-delete' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui.Contains('$bDeleteAll.Text = ' + "'Delete all'") | Should Be $true
    $gui.Contains('$bDeleteAll.Add_Click({ & $doDeleteAll }.GetNewClosure())') | Should Be $true
    $gui.Contains("Run-Mgr `$cmdArgs ('delete non-clean wgcf account(s) ' + `$targets.Count)") | Should Be $true
    $gui.Contains('$cmdArgs = @(' + "'wgcf-delete') + `$targets") | Should Be $true
  }

  It 'keeps clean rows and the account on the wire' {
    $rows = @(
      [pscustomobject]@{ Name = 'account_01'; Status = 'clean 2a09:bac5:4fa6:15f::/64' },
      [pscustomobject]@{ Name = 'account_02'; Status = 'clean 2a09:bac5:4fa2:15f::/64' },
      [pscustomobject]@{ Name = 'account_03'; Status = 'burned 18m' },
      [pscustomobject]@{ Name = 'account_04'; Status = 'COOLING 4m' },
      [pscustomobject]@{ Name = 'account_05'; Status = 'clean (no /64)' }
    )
    $r = Get-WgcfNonCleanTargets -Rows $rows -Active 'account_03'
    (@($r.Targets) -join ',') | Should Be 'account_04'
    $r.KeptClean | Should Be 3
  }

  It 'never returns the wire account even when it is not clean' {
    $rows = @(
      [pscustomobject]@{ Name = 'account_07'; Status = '429' },
      [pscustomobject]@{ Name = 'account_08'; Status = 'NET' }
    )
    $r = Get-WgcfNonCleanTargets -Rows $rows -Active 'account_08'
    (@($r.Targets) -join ',') | Should Be 'account_07'
  }

  It 'returns no targets when every account is clean' {
    $rows = @([pscustomobject]@{ Name = 'account_09'; Status = 'clean abc::/64' })
    $r = Get-WgcfNonCleanTargets -Rows $rows -Active 'account_09'
    @($r.Targets).Count | Should Be 0
  }
}

Describe 'wgcf rotated registration is opt-in' {
  It 'defaults to the direct path and only bounces through donors when enabled' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc.Contains('$script:RotatedRegisterEnabled = $false') | Should Be $true
    $oc.Contains('if ($script:RotatedRegisterEnabled -and (Test-Elevated)) { Wgcf-RegisterRotated -Add $want }') | Should Be $true
    $oc.Contains('if ($script:RotatedRegisterEnabled -and (Test-Elevated)) { Wgcf-RegisterRotated -Add $grow }') | Should Be $true
    $oc.Contains('if ($rotate) { Wgcf-RegisterRotated -Add $c }') | Should Be $true
  }
}

Describe 'explicit state model' {
  It 'names every machine exactly once and lists legal states' {
    $names = @($script:StateMachines | ForEach-Object { $_.Name })
    $names.Count | Should Be 13
    (@($names | Select-Object -Unique).Count) | Should Be 13
    foreach ($m in $script:StateMachines) {
      @($m.States).Count -gt 0 | Should Be $true
      $m.Scope | Should Match '^(engine|supervisor|panel)$'
    }
  }

  It 'classifies gateway stopped / ready / draining / starting / degraded' {
    (Get-StateSnapshot -Signals @{}).machines[0].state | Should Be 'stopped'
    (Get-StateSnapshot -Signals @{ Pid = 10; Ready = $true; HealthReachable = $true; WarpBlock = $true }).machines[0].state | Should Be 'ready'
    (Get-StateSnapshot -Signals @{ Pid = 10; Ready = $false; HealthReachable = $true }).machines[0].state | Should Be 'draining'
    (Get-StateSnapshot -Signals @{ Pid = 10; Ready = $false; HealthReachable = $false }).machines[0].state | Should Be 'starting'
    (Get-StateSnapshot -Signals @{ Pid = 10; Ready = $true; HealthReachable = $true; WarpEnabled = $true; WarpBlock = $false }).machines[0].state | Should Be 'degraded'
  }

  It 'classifies the wgcf tunnel and leaves a stale record unhealthy' {
    $a = Get-StateSnapshot -Signals @{ Pid = 1; TunnelStatus = 'Running' }
    $a.machines[1].state | Should Be 'active'
    $b = Get-StateSnapshot -Signals @{ Pid = 1; TunnelStatus = 'Missing'; WgcfState = [pscustomobject]@{ active = 'account_20' } }
    $b.machines[1].state | Should Be 'stale'
    $b.machines[1].healthy | Should Be $false
    $b.machines[1].next | Should Be 'oc2api.ps1 wgcf-resume'
  }

  It 'maps route, inventory and queue states' {
    $r = Get-StateSnapshot -Signals @{ Pid = 1; RouteMode = 'wgcf-degraded'; RouteFailures = 2 }
    $r.machines[2].state | Should Be 'degraded'
    $inv = Get-StateSnapshot -Signals @{ Pid = 1; Clean = 20; Target = 5; LowWater = 4; Debt = 3 }
    $inv.machines[3].state | Should Be 'refill-due'
    $inv.machines[3].next | Should Be 'oc2api.ps1 autoscale'
    $ok = Get-StateSnapshot -Signals @{ Pid = 1; Clean = 6; Target = 5; LowWater = 4; Debt = 0 }
    $ok.machines[3].state | Should Be 'healthy'
    $q = Get-StateSnapshot -Signals @{ Pid = 1; QueuePid = 9; QueueStats = [pscustomobject]@{ rejected = 1; queued = 0; active = 0; peakQueued = 4 } }
    $q.machines[4].state | Should Be 'overflow'
    $q2 = Get-StateSnapshot -Signals @{ Pid = 1; QueuePid = 9; QueueStats = [pscustomobject]@{ rejected = 0; queued = 2; active = 1; peakQueued = 2 } }
    $q2.machines[4].state | Should Be 'busy'
  }

  It 'names the carrying egress lane and flags a configured but dead usque lane' {
    $u = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true; UsqueState = [pscustomobject]@{ enabled = $true; exits = @([pscustomobject]@{ pid = 1 }, [pscustomobject]@{ pid = 2 }) }; UsqueAlive = $true; ProxyHealthy = 2; ProxyTotal = 2 }
    $lane = @($u.machines | Where-Object { $_.name -eq 'lane' })[0]
    $lane.state | Should Be 'usque'
    $lane.healthy | Should Be $true
    $d = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true; UsqueState = [pscustomobject]@{ enabled = $true; exits = @([pscustomobject]@{ pid = 1 }) }; UsqueAlive = $false; ProxyHealthy = 1; ProxyTotal = 1 }
    $dead = @($d.machines | Where-Object { $_.name -eq 'lane' })[0]
    $dead.state | Should Be 'usque'
    $dead.healthy | Should Be $false
    $dead.next | Should Match 'usque-maintain'
    $w = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true; WarpEnabled = $true; WarpBlock = $true }
    (@($w.machines | Where-Object { $_.name -eq 'lane' })[0]).state | Should Be 'warp'
  }

  It 'treats a missing panel as informational, not a fault' {
    $snap = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true; WarpBlock = $true }
    $panelRows = @($snap.machines | Where-Object { $_.scope -eq 'panel' })
    $panelRows.Count | Should Be 7
    foreach ($row in $panelRows) {
      $row.state | Should Be 'unknown'
      $row.healthy | Should Be $true
    }
  }

  It 'reflects the panel-published machines when present' {
    $panel = [pscustomobject]@{
      pending         = [pscustomobject]@{ state = 'running-background'; detail = 'autoscale' }
      egressRecovery  = [pscustomobject]@{ state = 'armed'; detail = 'holding 12s' }
      freeUsage       = [pscustomobject]@{ state = 'busy'; detail = 'ses_x' }
      restartContinue = 'probing'
      window          = 'tray'
      sessionPicker   = [pscustomobject]@{ state = 'error'; detail = 'python missing' }
      scheduler       = [pscustomobject]@{ state = 'rotating'; detail = 'wgcf-next' }
    }
    $snap = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true; WarpBlock = $true; Panel = $panel }
    ($snap.machines | Where-Object { $_.name -eq 'pending' }).state | Should Be 'running-background'
    ($snap.machines | Where-Object { $_.name -eq 'egressRecovery' }).state | Should Be 'armed'
    ($snap.machines | Where-Object { $_.name -eq 'freeUsage' }).state | Should Be 'busy'
    ($snap.machines | Where-Object { $_.name -eq 'restartContinue' }).state | Should Be 'probing'
    ($snap.machines | Where-Object { $_.name -eq 'window' }).state | Should Be 'tray'
    $picker = $snap.machines | Where-Object { $_.name -eq 'sessionPicker' }
    $picker.healthy | Should Be $false
    $picker.next | Should Match 'Python'
    ($snap.machines | Where-Object { $_.name -eq 'scheduler' }).state | Should Be 'rotating'
  }
}

Describe 'panel publishes state machines' {
  It 'writes panel-state.json from the status timer' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui.Contains('function Write-PanelState') | Should Be $true
    $gui.Contains("`$script:PanelStateFile = Join-Path `$script:Root 'wgcf-accounts\panel-state.json'") | Should Be $true
    $gui.Contains('Write-PanelState') | Should Be $true
    $gui.Contains("Write-LaneState`n    Write-PanelState") | Should Be $true
  }
}

Describe 'panel state publisher behavior' {
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $tok = $null; $err = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tok, [ref]$err)
  $fdef = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-PanelState' }, $true) | Select-Object -First 1
  . ([scriptblock]::Create($fdef.Extent.Text))

  $script:PanelStateFile = Join-Path ([IO.Path]::GetTempPath()) ('oc-panel-' + [guid]::NewGuid().ToString('N') + '.json')
  $script:Pending = $null
  $script:EgressRecovery = $null
  $script:FreeUsageResumeOn = $true
  $script:FreeUsageBusy = $false
  $script:FreeUsageBusySession = ''
  $script:PickerState = 'idle'
  $script:PickerDetail = ''
  $script:WgcfSchedOn = $true
  $script:RcState = $null
  $script:Restoring = $false
  $form = [pscustomobject]@{ Visible = $true; WindowState = 'Normal' }
  $notifyIcon = [pscustomobject]@{ Visible = $true }

  It 'publishes an idle machine bag when nothing is running' {
    Write-PanelState
    $j = Get-Content -LiteralPath $script:PanelStateFile -Raw | ConvertFrom-Json
    $j.pending.state | Should Be 'idle'
    $j.egressRecovery.state | Should Be 'inactive'
    $j.freeUsage.state | Should Be 'idle'
    $j.scheduler.state | Should Be 'idle'
    $j.restartContinue | Should Be 'idle'
    $j.window | Should Be 'visible'
    $j.sessionPicker.state | Should Be 'idle'
  }

  It 'publishes a background pending command and egress hold' {
    $script:Pending = @{ Background = $true; Label = 'autoscale wgcf pool'; Cmd = 'autoscale'; Owner = 'sched' }
    $script:EgressRecovery = @{ owner = 'free-usage'; armedAt = ([DateTimeOffset]::Now.ToUnixTimeSeconds() - 12); deadline = 0; badEpoch = 1; badAccount = 'account_1' }
    Write-PanelState
    $j = Get-Content -LiteralPath $script:PanelStateFile -Raw | ConvertFrom-Json
    $j.pending.state | Should Be 'running-background'
    $j.pending.cmd | Should Be 'autoscale'
    # A pending command means the gate is armed but deliberately not releasing
    # background work yet: that is 'holding', not 'armed'.
    $j.egressRecovery.state | Should Be 'holding'
    $j.egressRecovery.owner | Should Be 'free-usage'
    $j.scheduler.state | Should Be 'rotating'
  }

  It 'publishes the session picker machine and egress armed when idle' {
    $script:Pending = $null
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:EgressRecovery = @{ owner = 'free-usage'; armedAt = ([DateTimeOffset]::Now.ToUnixTimeSeconds() - 5); deadline = 0; badEpoch = 0; badAccount = '' }
    $script:PickerState = 'ready'
    $script:PickerDetail = '12 session(s)'
    Write-PanelState
    $j = Get-Content -LiteralPath $script:PanelStateFile -Raw | ConvertFrom-Json
    $j.egressRecovery.state | Should Be 'armed'
    $j.sessionPicker.state | Should Be 'ready'
    $j.sessionPicker.detail | Should Be '12 session(s)'
  }

  It 'marks a hidden-to-tray window' {
    $script:Pending = $null
    $script:EgressRecovery = $null
    $form.Visible = $false
    $notifyIcon.Visible = $true
    Write-PanelState
    (Get-Content -LiteralPath $script:PanelStateFile -Raw | ConvertFrom-Json).window | Should Be 'tray'
    Remove-Item -LiteralPath $script:PanelStateFile -Force -ErrorAction SilentlyContinue
  }
}

Describe 'panel pending completion is sentinel-driven' {
  # The scheduled-task path used to poll Get-ScheduledTask (~600 ms of CIM) on
  # every 500 ms tick, freezing the panel while any de-elevated command ran.
  # Extract the real functions and prove the wrapper writes the markers and the
  # hot path never touches the CIM fallback.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ptok = $null; $perr = $null
  $past = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ptok, [ref]$perr)
  $pdefs = ($past.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('New-RunnerWrapper', 'ConvertTo-CmdSafe', 'Get-AnsiEncoding', 'Get-NowMs', 'Test-TaskDone', 'Test-PendingDone') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"
  . ([scriptblock]::Create($pdefs))
  # Get-NowMs reads $script:Clock; the panel creates it at load time.
  $script:Clock = [System.Diagnostics.Stopwatch]::StartNew()

  $script:CimCalls = 0
  function Test-TaskDone([string]$Name) { $script:CimCalls++; return $false }

  It 'writes start and done markers around a real command' {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('oc-runner-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
      $fakeMgr = Join-Path $dir 'fake-mgr.ps1'
      Set-Content -LiteralPath $fakeMgr -Value 'Write-Output "hello-from-mgr"' -Encoding ASCII
      $script:Mgr = $fakeMgr
      $out = Join-Path $dir 'o.txt'
      $err = Join-Path $dir 'e.txt'
      $wrapper = New-RunnerWrapper @() $out $err
      $started = $wrapper + '.start'
      $done = $wrapper + '.done'
      (Test-Path $started) | Should Be $false
      (Test-Path $done) | Should Be $false
      $p = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', ('"' + $wrapper + '"')) -Wait -PassThru -WindowStyle Hidden
      $p.ExitCode | Should Be 0
      (Test-Path $started) | Should Be $true
      (Test-Path $done) | Should Be $true
      (Get-Content -LiteralPath $out -Raw) | Should Match 'hello-from-mgr'
    } finally {
      Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'never calls Get-ScheduledTask while a sentinel is present' {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('oc-sentinel-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
      $started = Join-Path $dir 'w.start'
      $done = Join-Path $dir 'w.done'
      $script:Pending = @{ Task = 'oc-test'; Started = $started; Done = $done }
      $script:CimCalls = 0

      # Running (start marker only): cheap negative, no CIM.
      Set-Content -LiteralPath $started -Value 'start'
      ([bool](Test-PendingDone)) | Should Be $false
      $script:CimCalls | Should Be 0

      # Done marker wins even though the start marker is still there.
      Set-Content -LiteralPath $done -Value 'done'
      ([bool](Test-PendingDone)) | Should Be $true
      $script:CimCalls | Should Be 0

      # No markers yet: stay quiet inside the throttle window.
      Remove-Item -LiteralPath $started, $done -Force
      $script:TaskPollAt = Get-NowMs
      ([bool](Test-PendingDone)) | Should Be $false
      $script:CimCalls | Should Be 0

      # Only a stale task (no marker after the throttle) falls back to CIM.
      $script:TaskPollAt = (Get-NowMs) - 4000
      ([bool](Test-PendingDone)) | Should Be $false
      $script:CimCalls | Should Be 1
    } finally {
      $script:Pending = $null
      Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

Describe 'wgcf-register scans new accounts' {
  It 'runs a userspace parallel fill after registering' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'wgcf-register: scanning up to'
    $oc | Should Match '(?s)wgcf-register.*?Invoke-WgcfParallelCheck -Batch \$fill'
  }
  It 'also converges the clean inventory after adding' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)Invoke-WgcfParallelCheck -Batch \$fill.*?Repair-WgcfInventory'
  }
  It 'scans new accounts without a blanket no-delete so burns purge immediately' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)wgcf-register: scanning up to.*?Invoke-WgcfParallelCheck -Batch \$fill\)'
    $oc | Should Not Match 'Invoke-WgcfParallelCheck -Batch \$fill -NoDelete'
  }
}

Describe 'parallel probe outage guard' {
  It 'keeps accounts when an entire sweep returns NET and the probe path is suspect' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'the probe path is suspect - keeping accounts'
    $oc | Should Match 'NoDelete:\$skipDelete'
  }
  It 'confirms an all-NET sweep against a control probe before deleting' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'Test-WgcfNetDeathsReal -Exclude'
    $oc | Should Match '\$probeDown = \$false'
  }
}

Describe 'wgcf tunnel mutex' {
  BeforeEach {
    $script:oldMutexName = $script:WgcfMutexName
    $script:oldLockOwner = $script:WgcfLockOwnerFile
    $script:WgcfMutexName = 'Local\OCUtest-' + [Guid]::NewGuid().ToString('N')
    $script:WgcfLockOwnerFile = Join-Path $TestDrive ('lockowner-' + [Guid]::NewGuid().ToString('N') + '.json')
    # Never inherit a depth from an earlier test.
    while ($script:WgcfLockDepth -gt 0) { Exit-WgcfTunnelLock }
    $script:WgcfLock = $null
    $script:WgcfLockDepth = 0
  }
  AfterEach {
    while ($script:WgcfLockDepth -gt 0) { Exit-WgcfTunnelLock }
    $script:WgcfLock = $null
    $script:WgcfLockDepth = 0
    $script:WgcfMutexName = $script:oldMutexName
    $script:WgcfLockOwnerFile = $script:oldLockOwner
  }
  It 'is reentrant and releases exactly once per outermost acquire' {
    (Enter-WgcfTunnelLock -TimeoutMs 0 -Label 'outer') | Should Be $true
    $script:WgcfLockDepth | Should Be 1
    (Enter-WgcfTunnelLock -TimeoutMs 0 -Label 'inner') | Should Be $true
    $script:WgcfLockDepth | Should Be 2
    (Test-Path -LiteralPath $script:WgcfLockOwnerFile) | Should Be $true
    Exit-WgcfTunnelLock
    $script:WgcfLockDepth | Should Be 1
    # Still ours: another process would see it held.
    (Test-WgcfTunnelLockHeld) | Should Be $false
    Exit-WgcfTunnelLock
    $script:WgcfLockDepth | Should Be 0
    (Test-Path -LiteralPath $script:WgcfLockOwnerFile) | Should Be $false
    # Fully released; a fresh acquire still works (no leaked count).
    (Enter-WgcfTunnelLock -TimeoutMs 0) | Should Be $true
    Exit-WgcfTunnelLock
  }
  It 'records the holder and ignores a stale owner file when the mutex is free' {
    Set-Content -LiteralPath $script:WgcfLockOwnerFile -Value ('{"ts":0,"pid":999998,"label":"ghost","name":"x"}') -Encoding ASCII
    (Get-WgcfTunnelLockInfo) | Should Be $null
    (Enter-WgcfTunnelLock -TimeoutMs 0 -Label 'inventory') | Should Be $true
    $o = Get-Content -LiteralPath $script:WgcfLockOwnerFile -Raw | ConvertFrom-Json
    $o.pid | Should Be $PID
    $o.label | Should Be 'inventory'
    Exit-WgcfTunnelLock
    (Test-Path -LiteralPath $script:WgcfLockOwnerFile) | Should Be $false
  }
  It 'times out while a separate process holds the mutex' {
    $marker = Join-Path $TestDrive ('held-' + [Guid]::NewGuid().ToString('N'))
    $holder = Join-Path $TestDrive ('hold-' + [Guid]::NewGuid().ToString('N') + '.ps1')
    @"
`$m = New-Object System.Threading.Mutex(`$false, '$($script:WgcfMutexName)')
[void]`$m.WaitOne()
Set-Content -LiteralPath '$marker' -Value 'held' -Encoding ASCII
Start-Sleep -Seconds 3
[void]`$m.ReleaseMutex()
"@ | Set-Content -LiteralPath $holder -Encoding UTF8
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $holder) -PassThru -WindowStyle Hidden
    try {
      $n = 0
      while (-not (Test-Path -LiteralPath $marker) -and $n -lt 60) { Start-Sleep -Milliseconds 100; $n++ }
      (Test-Path -LiteralPath $marker) | Should Be $true
      (Test-WgcfTunnelLockHeld) | Should Be $true
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $got = Enter-WgcfTunnelLock -TimeoutMs 400 -Quiet
      $sw.Stop()
      $got | Should Be $false
      $sw.ElapsedMilliseconds | Should BeGreaterThan 250
    } finally {
      [void]$p.WaitForExit(8000)
      if (-not $p.HasExited) { try { $p.Kill() } catch {} }
    }
    # Holder gone: the wire is free again.
    (Enter-WgcfTunnelLock -TimeoutMs 2000) | Should Be $true
    Exit-WgcfTunnelLock
  }
  It 'keeps the bookkeeping in the lock helpers, not the callers' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Enter-WgcfTunnelLock.*?\$script:WgcfLockDepth\+\+'
    $oc | Should Match '(?s)function Exit-WgcfTunnelLock.*?\$script:WgcfLockDepth -gt 1'
    $oc | Should Match 'tunnel-lock\.owner'
    $oc | Should Match 'waiting for the wgcf tunnel lock'
  }
}

Describe 'gateway lane-drain gate' {
  BeforeEach {
    $script:oldLaneFile = $script:LaneStateFile
    $script:LaneStateFile = Join-Path $TestDrive ('lane-' + [Guid]::NewGuid().ToString('N') + '.json')
  }
  AfterEach {
    $script:LaneStateFile = $script:oldLaneFile
  }
  function script:New-Lane([int64]$AgeSec = 0, [bool]$Ok = $true, [int]$Requests = 0, [int]$Streams = 0) {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds() - $AgeSec
    $o = [pscustomobject]@{ ts = $ts; ok = $Ok; requests = $Requests; streams = $Streams }
    ($o | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:LaneStateFile -Encoding ASCII
  }
  It 'trusts a fresh ok=true lane state' {
    New-Lane -Requests 0 -Streams 0
    $s = Read-LaneState
    $s.Known | Should Be $true
    $s.Requests | Should Be 0
    $s.Streams | Should Be 0
  }
  It 'reports a busy lane' {
    New-Lane -Requests 2 -Streams 1
    $s = Read-LaneState
    $s.Known | Should Be $true
    $s.Requests | Should Be 2
    $s.Streams | Should Be 1
  }
  It 'never calls a blind panel (ok=false) idle' {
    New-Lane -Ok $false
    (Read-LaneState).Known | Should Be $false
  }
  It 'ignores a stale lane state' {
    New-Lane -AgeSec 60
    (Read-LaneState).Known | Should Be $false
  }
  It 'treats a missing lane state as unknown' {
    (Read-LaneState).Known | Should Be $false
  }
  It 'drains to idle on a fresh idle signal' {
    New-Lane -Requests 0 -Streams 0
    (Wait-LaneIdle -TimeoutSec 8 -SkipDirectCheck) | Should Be 'idle'
  }
  It 'refuses to call a busy lane idle before the timeout' {
    New-Lane -Requests 3 -Streams 2
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Wait-LaneIdle -TimeoutSec 2 -SkipDirectCheck
    $sw.Stop()
    $r | Should Be 'busy'
    $sw.ElapsedMilliseconds | Should BeGreaterThan 1200
  }
  It 'lets a reactive rotation move past the one request that just failed' {
    New-Lane -Requests 1 -Streams 0
    (Wait-LaneIdle -TimeoutSec 8 -AllowSingleRequest -SkipDirectCheck) | Should Be 'idle'
  }
  It 'keeps the drain in Reset-WarpBlockWgcf and never flips without it' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Reset-WarpBlockWgcf.*?Wait-LaneIdle'
    $oc | Should Match 'rotation: gateway lane idle - proceeding'
    $oc | Should Match 'deferring \(keeping the current clean account\)'
    $oc | Should Match 'proceeding \(forced rotation\)'
  }
  It 'defers even a forced rotation while the direct CLI is mid-turn' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Wait-LaneIdle(?s).*?\n\}').Value
    $fn | Should Match "return 'direct-busy'"
    $rot = [regex]::Match($oc, 'function Reset-WarpBlockWgcf(?s).*?\n\}').Value
    $rot | Should Match "eq 'direct-busy'"
    $rot | Should Match 'direct CLI mid-turn'
  }
  It 're-checks the direct CLI before every tunnel install' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Wgcf-TestAccount(?s).*?\n\}').Value
    $fn | Should Match 'Test-DirectCliBusy'
    $fn | Should Match 'direct CLI mid-turn'
    $fn | Should Match "Code = 'BUSY'"
    # The guard must sit inside the per-attempt loop, not just at function entry.
    $loop = [regex]::Match($fn, 'for \(\$attempt = 0;(?s).*?\n  \}').Value
    $loop | Should Match 'Test-DirectCliBusy'
  }
  It 'treats BUSY as a defer signal in every Wgcf-TestAccount caller' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $busy = ([regex]::Matches($oc, "code -eq 'BUSY'")).Count
    # pre-pass, serial scan, grow batch, audit
    $busy | Should BeGreaterThan 2
    $oc | Should Match "BUSY.*deferring"
  }
  It 'never resets WARP keys while the direct CLI is mid-turn' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $warp = [regex]::Match($oc, 'function Reset-WarpBlock(?s).*?\n\}').Value
    $warp | Should Match 'Test-DirectCliBusy'
    $warp | Should Match 'direct CLI mid-turn'
    $fb = [regex]::Match($oc, 'function Invoke-WgcfWithWarpKeyFallback(?s).*?\n\}').Value
    $fb | Should Match 'Test-DirectCliBusy'
  }
  It 'exposes lane-state in the engine usage-free helper set' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'lane-state\.json'
    $oc | Should Match 'function Read-LaneState'
    $oc | Should Match 'function Wait-LaneIdle'
  }
}

Describe 'webui password secret handling' {
  It 'checks the local secret file without the repo' {
    $old = $webUiSecretFile
    try {
      $script:webUiSecretFile = Join-Path $TestDrive ('webui-' + [Guid]::NewGuid().ToString('N'))
      (Get-WebUiPasswordState).File | Should Be $false
      Set-Content -LiteralPath $script:webUiSecretFile -Value 'x' -Encoding ASCII
      (Get-WebUiPasswordState).File | Should Be $true
    } finally {
      $script:webUiSecretFile = $old
    }
  }
  It 'stores the password outside the repo and wires the env var' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'LOCALAPPDATA'
    $oc | Should Match 'OC_UNLIMITED_WEBUI_PASSWORD'
    $oc | Should Match "'webui-password' \{"
    $oc | Should Match 'SetEnvironmentVariable\(''OC_UNLIMITED_WEBUI_PASSWORD'''
  }
  It 'reads the local secret into the env var at panel startup' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match 'OC_UNLIMITED_WEBUI_PASSWORD'
    $gui | Should Match "LOCALAPPDATA 'oc-unlimited\\\\webui-password'|LOCALAPPDATA 'oc-unlimited\\webui-password'"
  }
}

Describe 'panel lane-state publisher' {
  It 'gates proactive rotation on requests AND open streams' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match '(?s)function Get-WgcfMonitorIdle.*?active_requests.*?active_streams'
  }
  It 'publishes lane-state.json atomically each status tick' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match 'function Write-LaneState'
    $gui | Should Match 'lane-state\.json'
    $gui | Should Match 'Move-Item -LiteralPath \$tmp -Destination \$script:LaneStateFile'
    $gui | Should Match '(?s)\$statusTimer\.Add_Tick\(\{.*?Write-LaneState'
  }
  It 'debounces proactive rotation and stays blind-conservative' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match '\$script:WgcfIdleStreak'
    $gui | Should Match 'Math\]::Max\(\[int\]\$script:WgcfQuietSec, 15\)'
  }
}

Describe 'supervisor lane gate' {
  It 'defines the lane helper and fresh window' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match 'function Test-LaneIdleSupervisor'
    $sv | Should Match 'lane-state\.json'
    $sv | Should Match '\$LaneStateFreshSec = 8'
  }
  It 'defers a proactive WARP -> wgcf restore while the lane is busy' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match '(?s)function Test-LaneIdleSupervisorStable.*?transition: Cloudflare WARP -> WGCF primary'
    $sv | Should Match 'not proven idle for two samples'
  }
  It 'does not gate the failure-driven fallback (only proactive restore)' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    # A failed WARP egress probe still restores wgcf immediately, and the
    # wgcf -> WARP fallback must never wait on the lane. The lane check exists
    # only as the helper definition plus the single proactive-restore gate.
    $sv | Should Match '(?s)WARP fallback is connected but its egress probe failed; retrying.*?\(Restore-WgcfPrimary\)'
    ([regex]::Matches($sv, 'Test-LaneIdleSupervisorStable\)')).Count | Should Be 1
  }
  It 'keeps a missing WARP daemon from killing the supervisor' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match 'function Invoke-WarpCliRaw'
    # Bounded process, not an unbounded `& warp-cli | Out-String`.
    ([regex]::Matches($sv, '& \$WarpCli --accept-tos')).Count | Should Be 0
    $fn = [regex]::Match($sv, 'function Invoke-WarpCliRaw(?s).*?\n\}').Value
    $fn | Should Match 'Start-Process -FilePath \$WarpCli'
    $fn | Should Match 'WaitForExit\(8000\)'
    $fn | Should Match 'taskkill\.exe /T /F'
  }
}

Describe 'usque MASQUE lane helpers' {
  It 'builds socks5 loopback proxy lines and skips unhealthy exits' {
    $exits = @(
      [pscustomobject]@{ port = 41100; healthy = $true }
      [pscustomobject]@{ port = 41101; healthy = $false }
      [pscustomobject]@{ port = 0; healthy = $true }
    )
    $lines = @(ConvertTo-UsqueProxyLines -Exits $exits)
    ($lines -join ',') | Should Be 'socks5://127.0.0.1:41100'
  }
  It 'registers through a stderr notice without aborting under Stop' {
    $fake = Join-Path $TestDrive 'usque-stub.cmd'
    $cfg = Join-Path $TestDrive 'exit-stub.json'
    $body = @(
      '@echo off',
      'echo Config file not found: failed to open config file 1>&2',
      ('echo {"private_key":"stub"} > "' + $cfg + '"'),
      'exit /b 0'
    ) -join "`r`n"
    [IO.File]::WriteAllText($fake, $body, (New-Object System.Text.UTF8Encoding($false)))
    $script:UsqueAttemptLog = Join-Path $TestDrive 'attempts.jsonl'
    $got = Register-UsqueExit -Exe $fake -ConfigPath $cfg -AccountsDir $TestDrive -Label 'test'
    $got | Should Be $cfg
    (Test-Path -LiteralPath $cfg) | Should Be $true
  }
  It 'round-trips state as UTF-8 no-BOM + LF' {
    $p = Join-Path $TestDrive 'usque-pool.json'
    Write-UsqueState -State ([pscustomobject]@{ enabled = $true; count = 1; exits = @([pscustomobject]@{ pid = 1; port = 41100 }) }) -Path $p
    $st = Read-UsqueState -Path $p
    [bool]$st.enabled | Should Be $true
    [int]$st.exits[0].port | Should Be 41100
    $bytes = [IO.File]::ReadAllBytes($p)
    (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB)) | Should Be $false
    ([Text.Encoding]::UTF8.GetString($bytes) -match "`r`n") | Should Be $false
  }
  It 'is inactive when the marker is missing, disabled, or has no live usque pid' {
    $p = Join-Path $TestDrive 'lane.json'
    Test-UsqueLaneActive -Path $p | Should Be $false
    [IO.File]::WriteAllText($p, '{"enabled":false,"exits":[{"pid":1}]}', (New-Object System.Text.UTF8Encoding($false)))
    Test-UsqueLaneActive -Path $p | Should Be $false
    $procId = $PID
    [IO.File]::WriteAllText($p, ('{"enabled":true,"exits":[{"pid":' + $procId + '}]}'), (New-Object System.Text.UTF8Encoding($false)))
    Test-UsqueLaneActive -Path $p | Should Be $false
  }
  It 'starts above the base and skips ports already claimed' {
    $used = @(46900, 46901, 46902)
    (Get-UsquePort -Start 46900 -Used $used) | Should Be 46903
  }
  It 'snapshots and restores the gateway proxy list without changing encoding' {
    $p = Join-Path $TestDrive 'config.json'
    $text = "{`r`n  `"proxies`": [ `"direct`" ],`r`n  `"proxyfile`": `"`",`r`n  `"anonymous`": true`r`n}`r`n"
    [IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($true)))
    $snap = Set-GatewayUsqueProxies -ConfigPath $p -ProxyLines @('socks5://127.0.0.1:41100')
    $snap | Should Not Be $null
    $changed = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    (@($changed.proxies) -join ',') | Should Be 'socks5://127.0.0.1:41100'
    Restore-GatewayProxies -ConfigPath $p -Snapshot $snap | Should Be $true
    $back = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    (@($back.proxies) -join ',') | Should Be 'direct'
    [string]$back.proxyfile | Should Be ''
    $bytes = [IO.File]::ReadAllBytes($p)
    (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) | Should Be $true
    ([Text.Encoding]::UTF8.GetString($bytes) -match "`r`n") | Should Be $true
  }
  It 'retries the WARP reconnect instead of trusting auto-connect' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Stop-UsquePool.*?Status update:\\s\*Connected'
    $oc | Should Match 'the route supervisor will retry'
  }
  It 'restores the proxy snapshot when the lane is recorded but dead' {
    $dir = Join-Path $TestDrive 'repair'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $cfg = Join-Path $dir 'config.json'
    $statePath = Join-Path $dir 'usque-pool.json'
    $text = "{`r`n  `"proxies`": [ `"socks5://127.0.0.1:41100`" ],`r`n  `"proxyfile`": `"`"`r`n}`r`n"
    [IO.File]::WriteAllText($cfg, $text, (New-Object System.Text.UTF8Encoding($true)))
    Write-UsqueState -Path $statePath -State ([pscustomobject]@{
      enabled = $true; count = 1
      exits = @([pscustomobject]@{ pid = 999999; port = 41100; healthy = $true })
      prev = [pscustomobject]@{ proxies = @('direct'); proxyfile = '' }
    })
    Repair-StaleUsqueLane -ConfigPath $cfg -StatePath $statePath | Should Be $true
    $back = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json
    (@($back.proxies) -join ',') | Should Be 'direct'
    [string]$back.proxyfile | Should Be ''
    (Read-UsqueState -Path $statePath).enabled | Should Be $false
  }
  It 'leaves a disabled lane alone' {
    $dir = Join-Path $TestDrive 'repair-off'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $cfg = Join-Path $dir 'config.json'
    $statePath = Join-Path $dir 'usque-pool.json'
    [IO.File]::WriteAllText($cfg, "{`"proxies`":[`"direct`"],`"proxyfile`":`"`"}", (New-Object System.Text.UTF8Encoding($false)))
    Write-UsqueState -Path $statePath -State ([pscustomobject]@{ enabled = $false; count = 0; exits = @() })
    Repair-StaleUsqueLane -ConfigPath $cfg -StatePath $statePath | Should Be $false
    ((Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json).proxies -join ',') | Should Be 'direct'
  }
  It 'is wired into dispatch and the supervisor' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match "'usque-pool'"
    $oc | Should Match "'usque-stop'"
    $oc | Should Match "'usque-status'"
    $oc | Should Match 'function Start-UsquePool'
    $oc | Should Match '(?s)function Start-Gateway.*?Repair-StaleUsqueLane'
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match 'function Test-UsqueLaneActive'
    $sv | Should Match 'usque lane active; route supervisor leaving WARP stopped'
  }
  It 'makes the lane sticky unless usque-stop cleared it' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    # Start advertises auto; stop clears it so the supervisor will not rebuild.
    $oc | Should Match '(?s)\$marker = \[pscustomobject\]@\{.*?enabled\s*=\s*\$true.*?auto\s*=\s*\$true'
    $oc | Should Match '(?s)\$state = \[pscustomobject\]@\{.*?enabled\s*=\s*\$true.*?auto\s*=\s*\$true'
    $oc | Should Match '(?s)function Stop-UsquePool.*?\$state\.auto = \$false'
    $oc | Should Match "'usque-auto'"
    $oc | Should Match 'function Invoke-UsqueAuto'
  }
  It 'auto is a no-op without a marker, with auto off, or inside the cooldown' {
    $dir = Join-Path $TestDrive 'auto'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $saved = $script:UsqueStatePath
    $savedAuto = $script:UsqueAutoStatePath
    try {
      $script:UsqueStatePath = Join-Path $dir 'usque-pool.json'
      $script:UsqueAutoStatePath = Join-Path $dir 'usque-auto.json'
      Invoke-UsqueAuto | Should Be $true                     # no marker at all
      Write-UsqueState -Path $script:UsqueStatePath -State ([pscustomobject]@{
        enabled = $false; auto = $false; count = 2; exits = @()
      })
      Invoke-UsqueAuto | Should Be $true                     # operator stopped it
      Write-UsqueState -Path $script:UsqueStatePath -State ([pscustomobject]@{
        enabled = $true; auto = $true; count = 1
        exits = @([pscustomobject]@{ pid = $PID; port = 41100; healthy = $true })
      })
      # The recorded pid is powershell, not usque, so the lane is not active.
      # A fresh attempt stamp must then short-circuit before any start attempt.
      [IO.File]::WriteAllText($script:UsqueAutoStatePath,
        ('{"last_attempt":' + [DateTimeOffset]::Now.ToUnixTimeSeconds() + '}'),
        (New-Object System.Text.UTF8Encoding($false)))
      Invoke-UsqueAuto | Should Be $true
    } finally {
      $script:UsqueStatePath = $saved
      $script:UsqueAutoStatePath = $savedAuto
    }
  }
  It 'lets the supervisor rebuild the lane and own the dead-lane transition' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match 'function Test-UsqueAutoWanted'
    $sv | Should Match 'function Invoke-UsqueAutoChild'
    $sv | Should Match "usque-auto'"
    $sv | Should Match 'usque lane went down; auto mode will rebuild it'
    $sv | Should Match '(?s)if \(Test-UsqueAutoWanted\).*?Invoke-UsqueAutoChild'
  }
  It 'keeps the rebuilt exits through the old-set sweep and verifies the lane' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    # The sweep kills every usque under the install root; a rebuild must hand it
    # the new pids so it cannot delete the set it just proved healthy.
    $oc | Should Match '(?s)function Stop-UsqueProcesses.*?param\([^)]*\[int\[\]\]\$Keep'
    $oc | Should Match '\$Keep -notcontains \$_\.Id'
    $oc | Should Match 'Stop-UsqueProcesses -Exits \$old -Keep \$keep'
    # A repair during the gateway restart disables the marker. Reporting success
    # anyway is what made a dead lane look active.
    $oc | Should Match '(?s)Start-Gateway\).*?Test-UsqueLaneActive.*?usque exits did not survive the gateway restart'
  }
  It 'serializes lane transitions on one named mutex' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'UsqueLaneMutexName'
    $oc | Should Match 'OCUnlimitedUsqueLane'
    $oc | Should Match 'function Enter-UsqueLaneLock'
    $oc | Should Match 'function Exit-UsqueLaneLock'
    $oc | Should Match 'function Invoke-UsquePoolStart'
    $oc | Should Match 'function Invoke-UsquePoolStop'
    $oc | Should Match '(?s)function Invoke-UsqueAuto.*?Invoke-UsquePoolStart'
    $oc | Should Match 'if \(Invoke-UsquePoolStart -Count \$n'
    $oc | Should Match "if \(Invoke-UsquePoolStop\)"
  }
  It 'refuses a second process while the lane lock is held' {
    $oc = Join-Path $root 'oc2api.ps1'
    $sentinel = Join-Path $TestDrive 'lock-held.txt'
    $cmd = "`$env:OC2API_LIBRARY='1'; . '" + $oc + "'; `$m = Enter-UsqueLaneLock -Label test -TimeoutSec 10; if (`$m) { Set-Content -LiteralPath '" + $sentinel + "' -Value held; Start-Sleep -Seconds 8; Exit-UsqueLaneLock `$m }"
    $holder = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd) -WindowStyle Hidden -PassThru
    try {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      while (-not (Test-Path -LiteralPath $sentinel) -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 250 }
      (Test-Path -LiteralPath $sentinel) | Should Be $true
      (Enter-UsqueLaneLock -Label probe -TimeoutSec 1) | Should Be $null
    } finally {
      if (-not $holder.HasExited) { try { Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue } catch {} }
      Remove-Item -LiteralPath $sentinel -Force -ErrorAction SilentlyContinue
    }
  }
  It 'bounds the auto child and logs a deferred result instead of a false success' {
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match 'RedirectStandardOutput \$outFile'
    $sv | Should Match 'WaitForExit\(300000\)'
    $sv | Should Match 'usque auto failed: child exceeded 300s'
    $sv | Should Match 'usque auto: deferred'
    $sv | Should Match 'usque auto: lane ensured'
  }
  It 'remembers that WARP was up so a rebuild cannot lose the restore' {
    Get-UsqueWarpWasRunning -Prior $null -WarpRunning $false | Should Be $false
    Get-UsqueWarpWasRunning -Prior $null -WarpRunning $true | Should Be $true
    Get-UsqueWarpWasRunning -Prior ([pscustomobject]@{ enabled = $false; warp_was_running = $true }) -WarpRunning $false | Should Be $true
    Get-UsqueWarpWasRunning -Prior ([pscustomobject]@{ enabled = $true; warp_was_running = $false }) -WarpRunning $false | Should Be $false
    Get-UsqueWarpWasRunning -Prior ([pscustomobject]@{ enabled = $true }) -WarpRunning $false | Should Be $false
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'Get-UsqueWarpWasRunning -Prior \$prior -WarpRunning \$warpWasRunning'
    $oc | Should Match '(?s)function Stop-UsquePool.*?if \(\$warpWasRunning\) \{'
    $oc | Should Not Match 'if \(\$warpWasRunning -or \$wasEnabled\)'
    $sv = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
    $sv | Should Match '(?s)function Set-WarpMode.*?Start-Service -Name ''CloudflareWARP'''
  }
  It 'bounds warp-cli so a silent daemon cannot hang usque-stop' {
    # A daemon that accepts the socket but never answers froze the reconnect
    # loop forever; the call itself must carry the deadline.
    (Invoke-WarpCliBounded -Exe 'powershell.exe' -RawArgs -CliArgs @('-NoProfile', '-Command', 'Start-Sleep -Seconds 5') -TimeoutSec 1) | Should Be $null
    $fast = Invoke-WarpCliBounded -Exe 'powershell.exe' -RawArgs -CliArgs @('-NoProfile', '-Command', 'Write-Output ''Status update: Connected''') -TimeoutSec 20
    ("$fast") | Should Match 'Status update:\s*Connected'
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match "Invoke-WarpCliBounded -CliArgs @\('status'\)"
    $oc | Should Match '(?s)function Stop-UsquePool.*?Invoke-WarpCliBounded'
  }
}

Describe 'panel free-usage rotation backoff' {
  # Maybe-FreeUsageResume lives in the WinForms panel. Extract the real body and
  # drive it with stubbed signals so the retry policy is proven without the live
  # tunnel: one rotation at a time, and exponential backoff when a run does not
  # advance the rotation epoch.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ftok = $null; $ferr = $null
  $fast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ftok, [ref]$ferr)
  $fdefs = ($fast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Maybe-FreeUsageResume', 'Get-FreeUsagePendingClass') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Get-FreeUsageSignals { return @($script:Signal) }
  function Read-FreeUsageLedger { return @{ version = 1; sessions = @{}; observed = @{} } }
  function Save-FreeUsageLedger($l) {}
  function Add-FreeUsageObservation { param($Ledger, $Signal, $Now) return $false }
  function Log-FreeUsage([string]$s) { if ($script:FULog) { [void]$script:FULog.Add($s) } }
  # The machine reads one clock seam; keep the wall clock in these tests.
  function Get-FreeUsageNow { return [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  function Test-CleanAgentEgress {
    param([int64]$ErrorTsMs = 0, [switch]$SkipFreshness)
    if ($SkipFreshness) { return [bool]$script:CleanBasics }
    return [bool]$script:CleanEgress
  }
  function Get-WgcfRotationEpoch { return [int64]$script:RotEpoch }
  function Get-WgcfCleanCount { return [int]$script:WgcfCleanCount }
  function Get-SelectedModel { return 'deepseek-v4.1-flash-free' }
  function Test-EgressRecoveryActive { return $false }
  function Enter-EgressRecovery { param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0, [switch]$Preempt) return $true }
  function Set-FreeUsageYield {}
  function Clear-FreeUsageYield {}
  function Run-Mgr {
    param([string[]]$CmdArgs, [string]$Label, [switch]$Background, [string]$Owner = '')
    if ($CmdArgs.Count -gt 0 -and [string]$CmdArgs[0] -in @('wgcf-next', 'warp-reset')) { [void]$script:RotateRequests.Add($Label) }
  }
  function Start-FreeUsageResume { param([string]$Dir, [string]$SessionId, [string]$Prompt) return $true }
  . ([scriptblock]::Create($fdefs))

  BeforeEach {
    $script:FreeUsageResumeOn = $true
    $script:FreeUsageBusy = $false
    $script:Pending = $null
    $script:RcState = $null
    $script:ResumeWgcfPending = $false
    $script:BootRetryUntil = 0
    $script:FreeUsageLastScan = 0
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:FreeUsageScanSec = 10
    $script:FreeUsageSignalMaxAgeSec = 1800
    $script:FreeUsageGraceSec = 20
    $script:FreeUsageAttemptCap = 3
    $script:FreeUsageCooldownSec = 60
    $script:FreeUsageChainResetSec = 300
    $script:FreeUsageRotateGapSec = 30
    $script:FreeUsageRotateGapCur = 30
    $script:FreeUsageRotateBackoffMaxSec = 300
    $script:FreeUsageRotateAttemptCap = 3
    $script:FreeUsageResetSlackSec = 60
    $script:FreeUsageResumeStartCapSec = 1800
    $script:FreeUsageRotateLastAt = [int64]0
    $script:FreeUsageRotateEpoch = [int64]-1
    $script:FreeUsageResumePrompt = 'x'
    $script:CleanBasics = $true
    $script:CleanEgress = $false
    $script:RotEpoch = [int64]1000
    $script:WgcfCleanCount = 1
    $script:RotateRequests = New-Object System.Collections.ArrayList
    $script:FULog = New-Object System.Collections.ArrayList
    $script:Signal = [pscustomobject]@{
      SessionId = 'ses_x'; MessageId = 'm1'; Archived = $false; ParentId = ''
      ErrorStatus = 429; HasRetry = $false; LastAssistantRetry = $false
      Directory = $TestDrive
      ErrorTsMs = ([DateTimeOffset]::Now.ToUnixTimeMilliseconds() - 60000)
      AssistantAfter = 0; LastAssistantErrorType = ''; LastAssistantBlock = $false
      NewestSeq = 2; Seq = 2; NewestType = 'idle'; UserAfter = 0; ErrorCount = 1
    }
  }

  It 'requests exactly one rotation per gap' {
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 1
    $script:FreeUsageLastScan = 0
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 1
  }
  It 'doubles the gap when a rotation did not advance the epoch' {
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Maybe-FreeUsageResume
    $script:FreeUsageRotateLastAt = $now - 30
    $script:FreeUsageLastScan = 0
    Maybe-FreeUsageResume
    $script:FreeUsageRotateGapCur | Should Be 60
    $script:RotateRequests.Count | Should Be 2
  }
  It 'resets the gap after a real rotation advance' {
    $script:FreeUsageRotateGapCur = 120
    $script:FreeUsageRotateEpoch = [int64]1000
    $script:RotEpoch = [DateTimeOffset]::Now.ToUnixTimeSeconds() + 100
    $script:CleanEgress = $false
    Maybe-FreeUsageResume
    $script:FreeUsageRotateGapCur | Should Be 30
    $script:RotateRequests.Count | Should Be 0
  }
  It 'never stacks a rotation while one is queued' {
    $script:MgrQueue = New-Object System.Collections.ArrayList
    [void]$script:MgrQueue.Add([pscustomobject]@{ Args = @('wgcf-next', 'm'); Label = 'queued'; Sig = 'x'; Priority = $true })
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 0
  }
}

Describe 'panel free-usage priority preemption' {
  # A fresh 429 outranks proactive WARP work. The panel must detect it even
  # while autoscale/audit/rescan/rotation is running, ask that work to yield,
  # and queue exactly one priority rotation. A user click is never cut and an
  # already-running free-usage rotation is never doubled.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ptok = $null; $perr = $null
  $past = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ptok, [ref]$perr)
  $pdefs = ($past.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Maybe-FreeUsageResume', 'Get-FreeUsagePendingClass') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Get-FreeUsageSignals { return @($script:Signal) }
  function Read-FreeUsageLedger { return @{ version = 1; sessions = @{}; observed = @{} } }
  function Save-FreeUsageLedger($l) {}
  function Add-FreeUsageObservation { param($Ledger, $Signal, $Now) return $false }
  function Log-FreeUsage([string]$s) {}
  # The machine reads one clock seam; keep the wall clock in these tests.
  function Get-FreeUsageNow { return [DateTimeOffset]::Now.ToUnixTimeSeconds() }
  function Test-CleanAgentEgress {
    param([int64]$ErrorTsMs = 0, [switch]$SkipFreshness)
    if ($SkipFreshness) { return [bool]$script:CleanBasics }
    return [bool]$script:CleanEgress
  }
  function Get-WgcfRotationEpoch { return [int64]$script:RotEpoch }
  function Get-WgcfCleanCount { return [int]$script:WgcfCleanCount }
  function Get-SelectedModel { return 'deepseek-v4.1-flash-free' }
  function Test-EgressRecoveryActive { return [bool]$script:GateActive }
  function Enter-EgressRecovery {
    param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0, [switch]$Preempt)
    [void]$script:EnterCalls.Add([pscustomobject]@{ Owner = $Owner; Preempt = [bool]$Preempt })
    return $true
  }
  function Set-FreeUsageYield { [void]$script:YieldMarks.Add('yield') }
  function Clear-FreeUsageYield {}
  function Run-Mgr {
    param([string[]]$CmdArgs, [string]$Label, [switch]$Background, [string]$Owner = '')
    if ($CmdArgs.Count -gt 0 -and [string]$CmdArgs[0] -in @('wgcf-next', 'warp-reset')) { [void]$script:RotateRequests.Add($Label) }
  }
  function Start-FreeUsageResume {
    param([string]$Dir, [string]$SessionId, [string]$Prompt)
    [void]$script:ResumeCalls.Add($SessionId)
    return $true
  }
  . ([scriptblock]::Create($pdefs))

  BeforeEach {
    $script:FreeUsageResumeOn = $true
    $script:FreeUsageBusy = $false
    $script:Pending = $null
    $script:RcState = $null
    $script:ResumeWgcfPending = $false
    $script:BootRetryUntil = 0
    $script:FreeUsageLastScan = 0
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:FreeUsageScanSec = 10
    $script:FreeUsageSignalMaxAgeSec = 1800
    $script:FreeUsageGraceSec = 20
    $script:FreeUsageAttemptCap = 3
    $script:FreeUsageCooldownSec = 60
    $script:FreeUsageChainResetSec = 300
    $script:FreeUsageRotateGapSec = 30
    $script:FreeUsageRotateGapCur = 30
    $script:FreeUsageRotateBackoffMaxSec = 300
    $script:FreeUsageRotateAttemptCap = 3
    $script:FreeUsageResetSlackSec = 60
    $script:FreeUsageResumeStartCapSec = 1800
    $script:FreeUsageRotateLastAt = [int64]0
    $script:FreeUsageRotateEpoch = [int64]-1
    $script:FreeUsageResumePrompt = 'x'
    $script:CleanBasics = $true
    $script:CleanEgress = $false
    $script:RotEpoch = [int64]1000
    $script:WgcfCleanCount = 1
    $script:GateActive = $false
    $script:RotateRequests = New-Object System.Collections.ArrayList
    $script:YieldMarks = New-Object System.Collections.ArrayList
    $script:EnterCalls = New-Object System.Collections.ArrayList
    $script:ResumeCalls = New-Object System.Collections.ArrayList
    $script:Signal = [pscustomobject]@{
      SessionId = 'ses_x'; MessageId = 'm1'; Archived = $false; ParentId = ''
      ErrorStatus = 429; HasRetry = $false; LastAssistantRetry = $false
      Directory = $TestDrive
      ErrorTsMs = ([DateTimeOffset]::Now.ToUnixTimeMilliseconds() - 60000)
      AssistantAfter = 0; LastAssistantErrorType = ''; LastAssistantBlock = $false
      NewestSeq = 2; Seq = 2; NewestType = 'idle'; UserAfter = 0; ErrorCount = 1
    }
  }

  It 'preempts background proactive work and queues one rotation' {
    $script:Pending = @{ Cmd = 'autoscale'; Background = $true; Owner = 'sched'; Label = 'autoscale' }
    Maybe-FreeUsageResume
    $script:YieldMarks.Count | Should Be 1
    $script:RotateRequests.Count | Should Be 1
    $script:EnterCalls.Count | Should Be 1
    $script:EnterCalls[0].Owner | Should Be 'free-usage'
    $script:EnterCalls[0].Preempt | Should Be $true
    $script:ResumeCalls.Count | Should Be 0
  }
  It 'takes the gate even when the scheduler owns it' {
    $script:GateActive = $true
    $script:Pending = @{ Cmd = 'wgcf-next'; Background = $true; Owner = 'sched'; Label = 'scheduler: wgcf-next' }
    Maybe-FreeUsageResume
    $script:EnterCalls.Count | Should Be 1
    $script:EnterCalls[0].Preempt | Should Be $true
    $script:RotateRequests.Count | Should Be 1
  }
  It 'never cuts a user click' {
    $script:Pending = @{ Cmd = 'wgcf-use'; Background = $false; Owner = ''; Label = 'force wgcf account' }
    Maybe-FreeUsageResume
    $script:YieldMarks.Count | Should Be 0
    $script:RotateRequests.Count | Should Be 0
    $script:EnterCalls.Count | Should Be 0
  }
  It 'never doubles its own rotation' {
    $script:Pending = @{ Cmd = 'wgcf-next'; Background = $true; Owner = 'free-usage'; Label = 'free-usage: rotate for clean block' }
    Maybe-FreeUsageResume
    $script:YieldMarks.Count | Should Be 0
    $script:RotateRequests.Count | Should Be 0
  }
  It 'resumes only after the panel is idle and egress is clean' {
    $script:CleanEgress = $true
    $script:Pending = @{ Cmd = 'autoscale'; Background = $true; Owner = 'sched'; Label = 'autoscale' }
    Maybe-FreeUsageResume
    $script:ResumeCalls.Count | Should Be 0
    $script:Pending = $null
    $script:FreeUsageLastScan = 0
    Maybe-FreeUsageResume
    $script:ResumeCalls.Count | Should Be 1
    $script:ResumeCalls[0] | Should Be 'ses_x'
  }
  It 'preempts while the client is still streaming on the dead block' {
    # The client retries on the same /64: assistant rows after the 429 do not
    # mean the block healed, so rotation must still fire.
    $script:Signal.AssistantAfter = 5
    $script:Signal.NewestType = 'assistant'
    $script:Signal.NewestSeq = 99
    $script:Pending = @{ Cmd = 'autoscale'; Background = $true; Owner = 'sched'; Label = 'autoscale' }
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 1
    $script:ResumeCalls.Count | Should Be 0
  }
  It 'falls back to warp-reset when no wgcf account is clean' {
    # The wall keys on the WARP registration identity, so with an empty wgcf
    # clean pool the ladder re-mints that identity instead of firing wgcf-next
    # into the void (which only fed the backoff).
    $script:WgcfCleanCount = 0
    $script:Pending = @{ Cmd = 'autoscale'; Background = $true; Owner = 'sched'; Label = 'autoscale' }
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 1
    $script:RotateRequests[0] | Should Match 'warp-reset'
  }
  It 'does not resume a still-streaming error even when egress looks clean' {
    $script:CleanEgress = $true
    $script:Signal.AssistantAfter = 5
    $script:Signal.NewestType = 'assistant'
    $script:Signal.NewestSeq = 99
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 0
    $script:ResumeCalls.Count | Should Be 0
  }
  It 'does not rotate when egress already moved past the error' {
    $script:CleanEgress = $true
    $script:Pending = @{ Cmd = 'autoscale'; Background = $true; Owner = 'sched'; Label = 'autoscale' }
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 0
    $script:EnterCalls.Count | Should Be 0
  }
}

Describe 'panel free-usage reset-aware hold' {
  # The free-model wall reports retryAfterMs (~20 h, the daily window). A fresh
  # identity/64 clears it, so a few rotations are worth trying; past the budget
  # the wall is a clock, and the machine must wait for the reported reset and
  # resume by itself instead of churning registration resets into the hourly cap.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $htok = $null; $herr = $null
  $hast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$htok, [ref]$herr)
  $hdefs = ($hast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Maybe-FreeUsageResume', 'Get-FreeUsagePendingClass', 'Test-WarpResetSince') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Get-FreeUsageSignals {
    param([string]$DbPath, [int64]$SinceMs = 0)
    return @($script:Signal)
  }
  function Read-FreeUsageLedger { return $script:FULedger }
  function Save-FreeUsageLedger($l) { $script:SavedLedger = $l }
  function Add-FreeUsageObservation { param($Ledger, $Signal, $Now) return $false }
  function Log-FreeUsage([string]$s) { if ($null -ne $script:FULog) { [void]$script:FULog.Add($s) } }
  function Get-FreeUsageNow { return [int64]$script:FUClock }
  function Test-CleanAgentEgress {
    param([int64]$ErrorTsMs = 0, [switch]$SkipFreshness, [switch]$IgnoreIdle)
    if ($SkipFreshness) { return $true }
    return $false
  }
  function Get-WgcfRotationEpoch { return [int64]0 }
  function Get-WgcfCleanCount { return 0 }
  function Get-SelectedModel { return 'deepseek-v4.1-flash-free' }
  function Test-EgressRecoveryActive { return $false }
  function Enter-EgressRecovery { param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0, [switch]$Preempt) return $true }
  function Set-FreeUsageYield {}
  function Clear-FreeUsageYield {}
  function Run-Mgr {
    param([string[]]$CmdArgs, [string]$Label, [switch]$Background, [string]$Owner = '')
    if ($CmdArgs.Count -gt 0 -and [string]$CmdArgs[0] -in @('wgcf-next', 'warp-reset')) { [void]$script:RotateRequests.Add($Label) }
  }
  function Start-FreeUsageResume {
    param([string]$Dir, [string]$SessionId, [string]$Prompt)
    [void]$script:ResumeCalls.Add($SessionId)
    return $true
  }
  . ([scriptblock]::Create($hdefs))

  BeforeEach {
    $script:RealTestRoot = $root
    $script:FUClock = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $script:FreeUsageResumeOn = $true
    $script:FreeUsageBusy = $false
    $script:Pending = $null
    $script:RcState = $null
    $script:ResumeWgcfPending = $false
    $script:BootRetryUntil = 0
    $script:FreeUsageLastScan = 0
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:FreeUsageScanSec = 10
    $script:FreeUsageSignalMaxAgeSec = 1800
    $script:FreeUsageGraceSec = 20
    $script:FreeUsageAttemptCap = 3
    $script:FreeUsageCooldownSec = 60
    $script:FreeUsageChainResetSec = 300
    $script:FreeUsageRotateGapSec = 30
    $script:FreeUsageRotateGapCur = 30
    $script:FreeUsageRotateBackoffMaxSec = 300
    $script:FreeUsageRotateAttemptCap = 3
    $script:FreeUsageResetSlackSec = 60
    $script:FreeUsageResumeStartCapSec = 1800
    $script:FreeUsageRotateLastAt = [int64]0
    $script:FreeUsageRotateEpoch = [int64]-1
    $script:FreeUsageResumePrompt = 'x'
    $script:RotateRequests = New-Object System.Collections.ArrayList
    $script:ResumeCalls = New-Object System.Collections.ArrayList
    $script:FULog = New-Object System.Collections.ArrayList
    $script:FULedger = @{ version = 1; sessions = @{}; observed = @{}; rotations = @{} }
    $script:SavedLedger = $null
    $script:Root = $TestDrive
    $errMs = ([int64]$script:FUClock * 1000) - 60000
    $script:Signal = [pscustomobject]@{
      SessionId = 'ses_x'; MessageId = 'm1'; Archived = $false; ParentId = ''
      ErrorStatus = 429; HasRetry = $false; LastAssistantRetry = $false
      Directory = $TestDrive
      ErrorTsMs = $errMs
      RetryAfterMs = [int64]70000000
      ResetAtMs = ($errMs + [int64]70000000)
      AssistantAfter = 0; LastAssistantErrorType = ''; LastAssistantBlock = $false
      NewestSeq = 2; Seq = 2; NewestType = 'idle'; UserAfter = 0; ErrorCount = 1
    }
  }

  AfterEach {
    # The hold tests point $script:Root at $TestDrive; give the repo root back
    # so later Describes keep reading the real panel source.
    $script:Root = $script:RealTestRoot
    $root = $script:RealTestRoot
  }

  It 'spends at most three rotations, then holds for the reported window' {
    for ($i = 0; $i -lt 5; $i++) {
      $script:FreeUsageLastScan = 0
      # 300s steps: past every backoff gap, inside the signal age window
      $script:FUClock = [int64]$script:FUClock + 300
      Maybe-FreeUsageResume
    }
    $script:RotateRequests.Count | Should Be 3
    (@($script:FULog) | Where-Object { $_ -match 'rotation budget spent' }).Count | Should BeGreaterThan 0
    $script:ResumeCalls.Count | Should Be 0
    # The hold is recorded on the session so the window opening is acted on
    # after the error has aged out of the 30-minute scan window.
    $script:SavedLedger.sessions['ses_x'].holdUntil | Should BeGreaterThan 0
    $script:SavedLedger.sessions['ses_x'].holdErrSec | Should BeGreaterThan 0
  }

  It 'resumes by itself once the reported window opens' {
    # The error is ~20 h old here - far outside the normal scan window - so
    # only the recorded hold can bring this session back. ResetAtMs puts the
    # reported window just past (holdUntil = resetSec + 60s slack).
    $errSec = [int64]$script:FUClock - 70000
    $script:Signal.ErrorTsMs = ([int64]$errSec * 1000)
    $script:Signal.ResetAtMs = ([int64]($script:FUClock - 70) * 1000)
    $script:FULedger.sessions['ses_x'] = @{
      attempts = 1; lastAttemptAt = [int64]$errSec; errorCountSeen = 1
      lastOutcome = 'resuming'; resolved = $false
      holdUntil = [int64]($script:FUClock - 10); holdLoggedAt = [int64]0; holdErrSec = [int64]$errSec
    }
    Maybe-FreeUsageResume
    $script:RotateRequests.Count | Should Be 0
    $script:ResumeCalls.Count | Should Be 1
    $script:ResumeCalls[0] | Should Be 'ses_x'
  }

  It 'a fresh window never overrides a newer user turn' {
    $errSec = [int64]$script:FUClock - 70000
    $script:Signal.ErrorTsMs = ([int64]$errSec * 1000)
    $script:Signal.ResetAtMs = ([int64]($script:FUClock - 70) * 1000)
    $script:Signal.UserAfter = 1
    $script:FULedger.sessions['ses_x'] = @{
      attempts = 0; lastAttemptAt = [int64]0; errorCountSeen = 1
      lastOutcome = ''; resolved = $false
      holdUntil = [int64]($script:FUClock - 10); holdLoggedAt = [int64]0; holdErrSec = [int64]$errSec
    }
    Maybe-FreeUsageResume
    $script:ResumeCalls.Count | Should Be 0
  }

  It 'releases a hold whose session has left the db after two misses' {
    $errSec = [int64]$script:FUClock - 70000
    $script:Signal = @()  # nothing in the db at all
    $script:FULedger.sessions['ses_x'] = @{
      attempts = 1; lastAttemptAt = [int64]$errSec; errorCountSeen = 1
      lastOutcome = 'resuming'; resolved = $false
      holdUntil = [int64]($script:FUClock - 10); holdLoggedAt = [int64]0; holdErrSec = [int64]$errSec
    }
    Maybe-FreeUsageResume
    # First miss only stamps it.
    $script:FULedger.sessions['ses_x'].holdUntil | Should BeGreaterThan 0
    $script:FULedger.sessions['ses_x'].holdLoggedAt | Should Be ([int64]$script:FUClock)
    # A second miss 30s later releases the hold.
    $script:FUClock = [int64]$script:FUClock + 40
    $script:FreeUsageLastScan = 0
    Maybe-FreeUsageResume
    $script:FULedger.sessions['ses_x'].holdUntil | Should Be 0
  }

  It 'the warp reset ledger proves the lane moved past the failure' {
    $errSec = [int64]$script:FUClock - 60
    $resetFile = Join-Path $TestDrive 'warp-reset-state.json'
    # Only a successful reset AFTER the failure counts.
    [IO.File]::WriteAllText($resetFile, (
      ConvertTo-Json -Compress -InputObject @(
        [pscustomobject]@{ ts = $errSec - 30; ok = $false },
        [pscustomobject]@{ ts = $errSec + 30; ok = $true }
      )), (New-Object System.Text.UTF8Encoding($false)))
    (Test-WarpResetSince ([int64]$errSec * 1000)) | Should Be $true
    # A failed reset proves nothing.
    [IO.File]::WriteAllText($resetFile, (
      ConvertTo-Json -Compress -InputObject @([pscustomobject]@{ ts = $errSec + 30; ok = $false })),
      (New-Object System.Text.UTF8Encoding($false)))
    (Test-WarpResetSince ([int64]$errSec * 1000)) | Should Be $false
    # Nor does one that predates the failure.
    [IO.File]::WriteAllText($resetFile, (
      ConvertTo-Json -Compress -InputObject @([pscustomobject]@{ ts = $errSec - 30; ok = $true })),
      (New-Object System.Text.UTF8Encoding($false)))
    (Test-WarpResetSince ([int64]$errSec * 1000)) | Should Be $false
  }
}

Describe 'WARP / wgcf lane handoff' {
  $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
  $fo = Get-Content -LiteralPath (Join-Path $root 'warp-failover.ps1') -Raw
  $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
  $htok = $null; $herr = $null
  $hast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'oc2api.ps1'), [ref]$htok, [ref]$herr)
  $hdefs = ($hast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Read-WgcfLaneMarker', 'Set-WgcfLaneMarker', 'Read-WarpDesired', 'Save-WarpDesired') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"
  . ([scriptblock]::Create($hdefs))
  function Get-WgcfLaneMarkerPath { return $script:HMarker }
  function Get-WarpDesiredPath { return $script:HDesired }
  function Invoke-WarpCliBounded { param([string[]]$CliArgs, [int]$TimeoutSec = 8) return "(user set)`tMode: Warp" }

  BeforeEach {
    $dir = Join-Path $TestDrive ('handoff-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $script:HMarker = Join-Path $dir 'wgcf-lane.json'
    $script:HDesired = Join-Path $dir 'warp-desired.json'
  }

  It 'stores and clears the wgcf hold marker with the WARP config' {
    (Read-WgcfLaneMarker) | Should Be $null
    Set-WgcfLaneMarker -Enabled -WarpConfig @{ mode = 'Warp' }
    $m = Read-WgcfLaneMarker
    $m.enabled | Should Be $true
    $m.warp.mode | Should Be 'Warp'
    Set-WgcfLaneMarker -Enabled:$false
    (Read-WgcfLaneMarker).enabled | Should Be $false
  }
  It 'captures the current WARP mode for replay on reconnect' {
    $d = Save-WarpDesired
    $d.mode | Should Be 'Warp'
    (Read-WarpDesired).mode | Should Be 'Warp'
  }
  It 'stops the WARP service before wgcf and holds the supervisor off' {
    $oc | Should Match 'Stop-CloudflareWarpService'
    $oc | Should Match 'Set-WgcfLaneMarker -Enabled:\$true'
    $fo | Should Match 'function Test-WgcfLaneActive'
    $fo | Should Match 'wgcf lane active; route supervisor leaving WARP stopped'
    $fo | Should Match 'if \(Test-WgcfLaneActive\) \{'
  }
  It 'replays the saved WARP config on connect and clears the hold' {
    $oc | Should Match 'Connect-WarpSystemLane'
    $oc | Should Match 'Set-WgcfLaneMarker -Enabled:\$false'
    $oc | Should Match 'replayed WARP mode'
    $oc | Should Match '\$desired = \(Read-WarpDesired\)\.mode'
  }
  It 'restores WARP when the wgcf handoff fails' {
    $oc | Should Match 'if \(-not \$ok\) \{'
    $oc | Should Match 'lane handoff: wgcf failed - restoring WARP'
  }
  It 'bounds the hold and checks tunnel liveness in the supervisor' {
    $oc | Should Match 'expiresAt = \[int64\]\$ExpiresAt'
    $oc | Should Match '\+ 3600'
    $fo | Should Match '\$j.expiresAt'
    $fo | Should Match 'Get-WgcfService'
  }
  It 'does not leave app-lane state behind on a system takeover' {
    $oc | Should Match 'if \(Read-AppLaneState\) \{ \[void\]\(Stop-WgcfAppLane\)' 
    $oc | Should Match 'Set-WgcfLaneMarker -Enabled:\$false'
  }
  It 'uses two idle samples and preserves proxy state across restores' {
    $fo | Should Match 'function Test-LaneIdleSupervisorStable'
    $fo | Should Match 'LaneIdleStreakSupervisor\+\+'
    $fo | Should Match 'Test-LaneIdleSupervisorStable\)\)'
    $oc | Should Match '\[string\]\$ProxyFile = '''''
    $oc | Should Match 'snap\.proxyfile'
    $oc | Should Match '\$baseSnap = '
    $gui | Should Match 'StartupShowGuard'
    $gui | Should Match 'IsWindowVisible\(\$handle\)'
  }

  It 'rotates the lane that actually owns egress and skips when none does' {
    $oc | Should Match 'function Test-AppLaneOwnsEgress'
    $oc | Should Match 'function Test-SystemWgcfOwnsEgress'
    $oc | Should Match "return 'none'"
    $oc | Should Match '\$scope = Get-RotationScope'
    $oc | Should Match 'rotation skipped: app-only scope but no lane owns the gateway egress'
    ([regex]::Matches($oc, '\$scope = Get-RotationScope')).Count | Should BeGreaterThan 1
  }

  It 'treats a connected system WARP client on a direct gateway proxy as an owned egress lane' {
    $oc | Should Match 'function Test-SystemWarpOwnsEgress'
    $oc | Should Match 'Status update:\\s\*Connected'
    $oc | Should Match 'function Get-RotationScope(?s).{0,400}Test-SystemWarpOwnsEgress'
  }

  It 'keeps app-only dispatch reachable and guards the system rotations' {
    $oc | Should Match '\$appOnly = @\(\$rest'
    $oc | Should Match 'and -not \$appOnly'
    $oc | Should Match "'warp-reset', 'wgcf-use'"
    $oc | Should Match 'if \(Test-AppOnlyLane\) \{' 
    $oc | Should Match 'Invoke-AppOnlyWgcfRotation -Model \$am'
  }
}

Describe 'panel learned quota' {
  # The upstream never publishes the daily message cap. A wall carries
  # retryAfterMs; correlating it with the message ledger yields an observed
  # cap and reset time. Extract the real functions; all paths are temp files.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $qtok = $null; $qerr = $null
  $qast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$qtok, [ref]$qerr)
  $qdefs = ($qast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Read-QuotaLearn', 'Save-QuotaLearn', 'Get-LedgerSuccess', 'Record-QuotaWall', 'Get-QuotaForecast', 'Read-MessageLedger') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"
  . ([scriptblock]::Create($qdefs))

  BeforeEach {
    $script:QDir = Join-Path $TestDrive ('quota-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:QDir -Force | Out-Null
    $script:QLedger = Join-Path $script:QDir 'ledger.jsonl'
    $script:QLearn = Join-Path $script:QDir 'learn.json'
    $script:QNow = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $script:QErrMs = $script:QNow * 1000 - (3600 * 1000)
    $script:QRetry = 20 * 3600 * 1000
    $rows = @(
      ([pscustomobject]@{ minute = [DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 7200).ToString('yyyy-MM-ddTHH:mm:ssZ'); total = 6; success = 3; errors = 3 }),
      ([pscustomobject]@{ minute = [DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 3600).ToString('yyyy-MM-ddTHH:mm:ssZ'); total = 4; success = 2; errors = 2 }),
      ([pscustomobject]@{ minute = [DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 25 * 3600).ToString('yyyy-MM-ddTHH:mm:ssZ'); total = 9; success = 9; errors = 0 })
    )
    [IO.File]::WriteAllText($script:QLedger, (($rows | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $script:QuotaLearnWindowSec = 86400
  }

  It 'learns the cap from ledger success inside the observed window' {
    (Record-QuotaWall -Identity 'account_1' -ErrorTsMs $script:QErrMs -RetryAfterMs $script:QRetry -Now $script:QNow -LedgerPath $script:QLedger -Path $script:QLearn) | Should Be $true
    $e = (Read-QuotaLearn $script:QLearn)['account_1']
    $e.cap | Should Be 5
    $e.samples | Should Be 1
    $e.resetAtMs | Should Be ($script:QErrMs + $script:QRetry)
    # Same error row on the next 10s scan must not inflate the sample.
    (Record-QuotaWall -Identity 'account_1' -ErrorTsMs $script:QErrMs -RetryAfterMs $script:QRetry -Now ($script:QNow + 10) -LedgerPath $script:QLedger -Path $script:QLearn) | Should Be $false
    (Read-QuotaLearn $script:QLearn)['account_1'].samples | Should Be 1
  }

  It 'forecasts used/cap in the live window and advances past an old reset' {
    [void](Record-QuotaWall -Identity 'account_1' -ErrorTsMs $script:QErrMs -RetryAfterMs $script:QRetry -Now $script:QNow -LedgerPath $script:QLedger -Path $script:QLearn)
    $f = Get-QuotaForecast -Identity 'account_1' -Now $script:QNow -LedgerPath $script:QLedger -Path $script:QLearn
    $f.learned | Should Be $true
    $f.cap | Should Be 5
    $f.used | Should Be 5
    $f.pct | Should Be 100
    # A day later the learned window has rolled over: nothing spent yet.
    $f2 = Get-QuotaForecast -Identity 'account_1' -Now ($script:QNow + 86400) -LedgerPath $script:QLedger -Path $script:QLearn
    $f2.used | Should Be 0
    $f2.resetAtMs | Should BeGreaterThan (($script:QNow + 86400) * 1000)
  }

  It 'bounds the learned table and ignores unknowns' {
    $f = Get-QuotaForecast -Identity 'nobody' -Now $script:QNow -LedgerPath $script:QLedger -Path $script:QLearn
    $f.learned | Should Be $false
    $rows = @{}
    for ($i = 0; $i -lt 40; $i++) {
      $rows[('account_' + $i)] = @{ cap = 10; resetAtMs = 0; samples = 1; observedAt = $i; lastErrMs = 0 }
    }
    Save-QuotaLearn -Rows $rows -Path $script:QLearn -Now $script:QNow
    (Read-QuotaLearn $script:QLearn).Count | Should Be 32
  }

  It 'scopes ledger usage to the identity that walled' {
    $nowMs = $script:QNow * 1000
    $rows = @{
      'a' = @{ minute = ([DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 60).ToString('yyyy-MM-ddTHH:mm:ssZ')); success = 4; total = 4; errors = 0; identity = 'account_A' }
      'b' = @{ minute = ([DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 30).ToString('yyyy-MM-ddTHH:mm:ssZ')); success = 9; total = 9; errors = 0; identity = 'account_B' }
      'c' = @{ minute = ([DateTimeOffset]::FromUnixTimeSeconds($script:QNow - 20).ToString('yyyy-MM-ddTHH:mm:ssZ')); success = 2; total = 2; errors = 0 }
    }
    (Get-LedgerSuccess -FromMs ($nowMs - 3600000) -ToMs $nowMs -Rows $rows -Identity 'account_A') | Should Be 6
    (Get-LedgerSuccess -FromMs ($nowMs - 3600000) -ToMs $nowMs -Rows $rows -Identity 'account_B') | Should Be 11
  }

  It 'persists the learned reset window with the cap' {
    [void](Record-QuotaWall -Identity 'account_1' -ErrorTsMs $script:QErrMs -RetryAfterMs $script:QRetry -Now $script:QNow -LedgerPath $script:QLedger -Path $script:QLearn)
    (Read-QuotaLearn $script:QLearn)['account_1'].windowSec | Should Be 86400
  }

  It 'is wired into wall detection, pre-warm and the status readout' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui | Should Match 'Record-QuotaWall -Identity \$ident -ErrorTsMs \$blockSig\.ErrorTsMs'
    $gui | Should Match '\$quotaWarm = \(-not \$script:WgcfReactiveOnly\) -and \$fc -and \$fc\.learned'
    $gui | Should Match 'elseif \(\$quotaWarm\) \{'
    $gui | Should Match 'learned message budget \{0\}% \(\{1\}/\{2\}\)'
    $gui | Should Match 'WgcfIdleStreak -lt 2'
    $gui | Should Match 'budget \{0\}/\{1\}'
  }

  It 'does not rotate on a fixed token count' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui | Should Not Match '\$script:WgcfTokThreshold'
    $gui | Should Not Match '\$u\.tokens -ge'
    $gui | Should Not Match '\$tok70'
    $gui | Should Not Match '170k tokens'
    $gui | Should Match '\$epoch -gt 0 -and \(\$now - \$epoch\) -ge \$script:WgcfMaxAgeSec'
    $gui | Should Match '\$age70 = \[int64\]\[Math\]::Floor\(\$script:WgcfMaxAgeSec \* 0\.70\)'
  }
}

Describe 'app-only lane scope' {
  $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
  $etok = $null; $eerr = $null
  $east = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'oc2api.ps1'), [ref]$etok, [ref]$eerr)
  $edefs = ($east.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { $_.Name -eq 'Test-AppOnlyLane' } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
  . ([scriptblock]::Create($edefs))

  BeforeEach { $script:AppOnlyLanes = $true; Remove-Item Env:OC_LANE_SCOPE -ErrorAction SilentlyContinue }
  AfterEach { Remove-Item Env:OC_LANE_SCOPE -ErrorAction SilentlyContinue }

  It 'defaults to app-only scope' {
    (Test-AppOnlyLane) | Should Be $true
  }
  It 'honours the explicit system and app overrides' {
    $env:OC_LANE_SCOPE = 'system'
    (Test-AppOnlyLane) | Should Be $false
    $env:OC_LANE_SCOPE = 'app'
    (Test-AppOnlyLane) | Should Be $true
  }
  It 'wires the -SystemImpact opt-in into lane-connect and usque-pool' {
    $oc | Should Match 'Connect-DirectLane -Lane \$lane -SystemImpact:\$sys'
    $oc | Should Match 'usque-pool needs the CloudflareWARP service stopped'
    $oc | Should Match 'Test-AppOnlyLane.*-not \$sys'
  }
  It 'app-only wgcf uses loopback wireproxy and never installs a system tunnel' {
    $oc | Should Match 'Start-WgcfAppLane -Account \$acct -Model \$Model'
    $oc | Should Match "\`$proxy = 'http://127\.0\.0\.1:' \+ \`$port"
    $oc | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$proxy\)'
    $oc | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$restore\.proxies\)'
    $oc | Should Match 'Stop-Process -Id \$proc\.Id -Force'
  }
  It 'app-only warp binds the gateway to the WARP client proxy' {
    $oc | Should Match 'socks5h://127\.0\.0\.1:40000'
    $oc | Should Match "'mode', 'proxy'"
  }
  It 'exposes lane-app-stop to restore the original proxy list' {
    $oc | Should Match "'lane-app-stop' \{"
    $oc | Should Match 'Stop-WgcfAppLane'
  }
  It 'adopts proxy changes with a hot reload before any restart' {
    $oc | Should Match '/api/config/reload'
    $oc | Should Match 'X-CSRF-Token'
    $oc | Should Match 'function Apply-GatewayProxies'
    $oc | Should Match 'Invoke-GatewayConfigReload -ConfigPath \$ConfigPath'
    $oc | Should Match 'Restart-GatewayForProxies -Wanted @\(\$ProxyLines\)\.Count'
  }
  It 'routes automatic rotations through the app-only path' {
    $oc | Should Match "'wgcf-next' \{(?s).{0,400}\$scope = Get-RotationScope"
    $oc | Should Match "'wgcf-fresh'  \{(?s).{0,400}\$scope = Get-RotationScope"
    $oc | Should Match "'warp-reset' \{(?s).{0,400}\$scope = Get-RotationScope"
    $oc | Should Match 'Invoke-AppOnlyWgcfRotation -Model \$am'
    $oc | Should Match 'Invoke-WgcfParallelWave -Accounts \$pool -Model \$Model'
    $oc | Should Match 'Auto-ScaleWarpPool -Model \$Model -Force'
  }
  It 'treats a live loopback lane as clean in the free-usage gate' {
    $gui = Get-Content -LiteralPath (Join-Path $root 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match 'function Test-AppLaneEgress'
    $gui | Should Match 'Test-AppLaneEgress -ErrorTsMs \$ErrorTsMs'
    $gui | Should Match 'wgcf-accounts\\app-lane\.json'
  }
}

Describe 'panel message ledger' {
  # The free wall counts messages per day. The gateway's rolling monitor only
  # keeps an hour and its log rotates on restart, so the panel folds the
  # per-minute buckets into a durable JSONL file. Extract the real functions;
  # no gateway, no HTTP and no live lane state is touched.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $mtok = $null; $merr = $null
  $mast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$mtok, [ref]$merr)
  $mdefs = ($mast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('Read-MessageLedger', 'Get-MessagesToday', 'Update-MessageLedgerFromMonitor', 'Get-QuotaIdentity') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"
  function Log { param([string]$m) }
  function Read-WgcfState { return [pscustomobject]@{ active = 'account_1'; method = 'wireguard'; updated = 1 } }
  . ([scriptblock]::Create($mdefs))

  BeforeEach {
    $script:MLPath = Join-Path $TestDrive ('msgs-' + [guid]::NewGuid().ToString('N') + '.jsonl')
    $script:MessageLedgerLastAt = [int64]0
    $script:MessageLedgerToday = $null
    $script:MLNow = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $script:MLMinute = [DateTimeOffset]::FromUnixTimeSeconds($script:MLNow).ToString('yyyy-MM-ddTHH:mm:ssZ')
  }

  It 'merges minute buckets and keeps the high-water values' {
    $seed = [pscustomobject]@{ minute = $script:MLMinute; total = 3; success = 1; errors = 2 } |
      ConvertTo-Json -Compress
    [IO.File]::WriteAllText($script:MLPath, $seed, (New-Object System.Text.UTF8Encoding($false)))
    $prevSec = [int64]$script:MLNow - 60
    $prevMinute = [DateTimeOffset]::FromUnixTimeSeconds($prevSec).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $m = @{ minutes = @(
      [pscustomobject]@{ minute = $script:MLMinute; total = 2; success = 1; errors = 1 },
      [pscustomobject]@{ minute = $prevMinute; total = 5; success = 4; errors = 1 }
    ) }
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now $script:MLNow)
    $rows = Read-MessageLedger $script:MLPath
    $rows.Count | Should Be 2
    $rows[$script:MLMinute].total | Should Be 3
    $rows[$script:MLMinute].errors | Should Be 2
    $script:MessageLedgerToday.total | Should Be 8
    $script:MessageLedgerToday.success | Should Be 5
  }

  It 'a repeated read of the same minute never duplicates a row' {
    $m = @{ minutes = @([pscustomobject]@{ minute = $script:MLMinute; total = 2; success = 1; errors = 1 }) }
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now $script:MLNow)
    $script:MessageLedgerLastAt = [int64]0
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now $script:MLNow)
    (Read-MessageLedger $script:MLPath).Count | Should Be 1
  }

  It 'counts only local-today rows and drops rows older than two days' {
    $oldSec = [int64]$script:MLNow - (3 * 86400)
    $yesSec = [int64]$script:MLNow - 86400
    $old = [DateTimeOffset]::FromUnixTimeSeconds($oldSec).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $yest = [DateTimeOffset]::FromUnixTimeSeconds($yesSec).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $lines = @(
      ([pscustomobject]@{ minute = $script:MLMinute; total = 4; success = 3; errors = 1 } | ConvertTo-Json -Compress),
      ([pscustomobject]@{ minute = $yest; total = 9; success = 9; errors = 0 } | ConvertTo-Json -Compress),
      ([pscustomobject]@{ minute = $old; total = 7; success = 7; errors = 0 } | ConvertTo-Json -Compress)
    )
    [IO.File]::WriteAllText($script:MLPath, ($lines -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $today = Get-MessagesToday -Rows (Read-MessageLedger $script:MLPath) -Now $script:MLNow
    $today.total | Should Be 4
    $today.success | Should Be 3
    $m = @{ minutes = @([pscustomobject]@{ minute = $script:MLMinute; total = 4; success = 3; errors = 1 }) }
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now $script:MLNow)
    (Read-MessageLedger $script:MLPath).Count | Should Be 2
  }

  It 'the 30s gap avoids a monitor read on every status tick' {
    $before = $script:MessageLedgerLastAt
    $m = @{ minutes = @([pscustomobject]@{ minute = $script:MLMinute; total = 1; success = 1; errors = 0 }) }
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now $script:MLNow)
    $script:MessageLedgerLastAt | Should Be $script:MLNow
    [void](Update-MessageLedgerFromMonitor -Metrics $m -Path $script:MLPath -Now ($script:MLNow + 5))
    $script:MessageLedgerLastAt | Should Be $script:MLNow
    (Test-Path -LiteralPath $script:MLPath) | Should Be $true
  }

  It 'is wired into the status readout and survives a restart' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui | Should Match 'wgcf-accounts\\message-ledger\.jsonl'
    $gui | Should Match 'today \{0\} ok'
    $gui | Should Match 'Update-MessageLedgerFromMonitor -Metrics \$mm'
    $gui | Should Match '\$j\.metrics\.series'
  }
}

Describe 'rotation parallel pre-scan' {
  # Reset-WarpBlockWgcf lives in the engine, so extract its real body and drive it
  # with stubbed OS/tunnel/probe surface. The assertion is ordering: a block the
  # userspace pre-scan proved clean must be activated first, instead of being
  # reached only after the serial walk through dead accounts.
  $ocPath = Join-Path $root 'oc2api.ps1'
  $rtok = $null; $rerr = $null
  $rast = [System.Management.Automation.Language.Parser]::ParseFile($ocPath, [ref]$rtok, [ref]$rerr)
  $rdefs = ($rast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { $_.Name -eq 'Reset-WarpBlockWgcf' } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Test-Wgcf { return $true }
  function Ensure-AppOnlyWarpMode { return $true }
  function Get-WgcfActivationMode { return 'wireguard' }
  function Test-Elevated { return $true }
  function Enter-WgcfTunnelLock { param([int]$TimeoutMs, [string]$Label, [switch]$Quiet) return $true }
  function Exit-WgcfTunnelLock {}
  function Read-WgcfState { return @{ active = 'account_01'; method = 'wireguard'; updated = [DateTimeOffset]::Now.ToUnixTimeSeconds() } }
  function Test-WgcfTunnelActive { param([string]$Method) return $false }
  function Invoke-BlockProbe { param([string]$Model) return [pscustomobject]@{ Code = '429'; Model = 'deepseek-v4.1-flash-free' } }
  function Write-RotateTiming { param($Label, $Sec) }
  function Write-Ok { param([string]$m) }
  function Write-Err { param([string]$m) }
  function Write-Warn { param([string]$m) }
  function Write-Info { param([string]$m) }
  function Get-EgressPrefix { return '' }
  function Wait-LaneIdle { param([int]$TimeoutSec, [switch]$AllowSingleRequest) return 'idle' }
  function Stop-WarpCliForTunnel { param([string]$Warp) return $false }
  function Wgcf-Register { param([int]$Count, [int]$Parallel, [int]$Add) if ($null -ne $global:RegisterCalls) { [void]$global:RegisterCalls.Add([pscustomobject]@{ Count = $Count; Add = $Add }) }; return $true }
  function Invoke-WgcfPoolReap { param([string]$Model, [string]$Active) return 0 }
  function Get-AccountBurnMap { param([string]$Model) return $script:BurnMap }
  function Get-AccountAttemptMap { return @{} }
  function Get-AccountIndex { param([string]$Name) $m = [regex]::Match($Name, '^account_(\d+)$'); if ($m.Success) { return [int]$m.Groups[1].Value }; return 0 }
  function Read-WgcfScan { return @{ next = 2; pass = 1; dir = 'asc'; top = 6 } }
  function Write-WgcfScan { param($Next, $Pass, $Top, $Dir) }
  function Get-WgcfCleanInventory { param([int]$FreshnessSec = -1) return @() }
  function Get-WgcfActivePrefix { param([string]$Active) return '' }
  function Test-WgcfAccountPinned { param([string]$Name, [string]$Active) return $false }
  function Get-WireproxyExe { return 'wireproxy.exe' }
  function Invoke-WgcfParallelWave {
    param([object[]]$Accounts, [string]$Model, [string]$Wireproxy, [int]$Concurrency = -1, [int]$TimeoutSec = -1)
    $out = @()
    foreach ($a in @($Accounts)) {
      $code = if ($a.Name -eq $script:PreScanClean) { '200' } else { 'NET' }
      $out += [pscustomobject]@{ Name = [string]$a.Name; Code = $code; Prefix = ('p_' + $a.Name); Egress = '2a09::1' }
    }
    return $out
  }
  function Record-AccountAttempt { param([string]$Name, [string]$Code, [string]$Prefix) }
  function Wgcf-TestAccount {
    param([string]$AccountDir, [string]$Model, [string]$RequireDifferentPrefix, [switch]$Audit, [switch]$Fresh)
    $n = Split-Path $AccountDir -Leaf
    [void]$script:ActivationOrder.Add($n)
    return [pscustomobject]@{ Code = '200'; Method = 'wireguard'; Prefix = ('p_' + $n) }
  }
  function Record-AccountBurn { param([string]$Name, [string]$Model, [string]$Code) }
  function Remove-WgcfAccount { param([string]$Name, [string]$Reason, [string]$Active, [int]$RefillWeight) [void]$script:Removed.Add([pscustomobject]@{ Name = $Name; Reason = $Reason }); return [pscustomobject]@{ Removed = 1 } }
  function Test-WgcfUseRequestPending { return $false }
  function Auto-ScaleWarpPool { param([string]$Model, [switch]$Force) }
  function Invoke-WgcfRefillDebt { param([string]$Model) }
  function Start-WgcfWireGuardTunnel { param([string]$ProfilePath, [string]$Endpoint) return $true }
  function Write-WgcfState { param([string]$Active, [string]$Method) }
  . ([scriptblock]::Create($rdefs))

  BeforeEach {
    $script:ActivationOrder = New-Object System.Collections.ArrayList
    $script:Removed = New-Object System.Collections.ArrayList
    $script:BurnMap = @{}
    $global:RegisterCalls = New-Object System.Collections.ArrayList
    $script:PreScanClean = 'account_05'
    $script:wgcfDir = Join-Path $TestDrive 'wgcf-accounts'
    New-Item -ItemType Directory -Force -Path $script:wgcfDir | Out-Null
    foreach ($i in 1..6) {
      $d = Join-Path $script:wgcfDir ('account_{0:D2}' -f $i)
      New-Item -ItemType Directory -Force -Path $d | Out-Null
      Set-Content -LiteralPath (Join-Path $d 'wgcf-profile.conf') -Value "[Interface]`n" -Encoding ASCII
    }
    $script:WgcfTunnelName = 'wgcf-active'
    $script:BurnCooldownSec = 600
    $script:BurnRetentionSec = 86400
    $script:QuarantineSec = 21600
    $script:DeadAfterErrors = 3
    $script:NetStormLimit = 3
    $script:AutoGrowOnExhaust = $false
    $script:RefillOnExhaust = $false
    $script:RefillBurnWeight = 2
    $script:RefillDeadWeight = 1
    $script:InventoryPrePass = 0
    $script:VerifiedCleanWindow = 5
    $script:RotationPreScanBatch = 8
    $script:KeepAccounts = @()
    $script:GrowBatch = 5
    $script:WgcfDrainSec = 30
    $script:OrigProgramFiles = $env:ProgramFiles
    $env:ProgramFiles = (Join-Path $TestDrive 'no-warp-install')
  }
  AfterEach {
    $env:ProgramFiles = $script:OrigProgramFiles
  }

  It 'activates a pre-scan clean block before the serial cursor' {
    $ok = Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force
    $ok | Should Be $true
    $script:ActivationOrder[0] | Should Be 'account_05'
  }
  It 'falls back to the serial cursor when pre-scan is disabled' {
    $script:RotationPreScanBatch = 0
    $ok = Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force
    $ok | Should Be $true
    $script:ActivationOrder[0] | Should Be 'account_02'
  }
  It 'never deletes from the pre-scan itself' {
    $before = @(Get-ChildItem -LiteralPath $script:wgcfDir -Directory).Count
    [void](Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force)
    $after = @(Get-ChildItem -LiteralPath $script:wgcfDir -Directory).Count
    $after | Should Be $before
  }
  It 'skips a cooling single-strike account instead of deleting it' {
    $script:RotationPreScanBatch = 0
    $script:BurnMap = @{ 'account_02' = [DateTimeOffset]::Now.ToUnixTimeSeconds() }
    $ok = Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force
    $ok | Should Be $true
    @($script:Removed | Where-Object { $_.Name -eq 'account_02' }).Count | Should Be 0
    $script:ActivationOrder[0] | Should Be 'account_03'
  }
  It 'does not top the pool up to MaxCycles when profiles already exist' {
    [void](Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force)
    @($global:RegisterCalls).Count | Should Be 0
  }
  It 'bootstraps one account only when the pool is empty' {
    Get-ChildItem -LiteralPath $script:wgcfDir -Directory | Remove-Item -Recurse -Force
    [void](Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 10 -Force)
    @($global:RegisterCalls).Count | Should Be 1
    $global:RegisterCalls[0].Count | Should Be 1
  }
  It 'never grows when MaxCycles is zero' {
    Get-ChildItem -LiteralPath $script:wgcfDir -Directory | Remove-Item -Recurse -Force
    [void](Reset-WarpBlockWgcf -Model 'deepseek-v4.1-flash-free' -MaxCycles 0 -Force)
    @($global:RegisterCalls).Count | Should Be 0
  }
}

Describe 'egress recovery gate' {
  # The gate lives in the WinForms panel. Extract the real bodies and drive them
  # with a stubbed OS surface: enter/hold/exit policy, the timeout, the gateway
  # abort, and the queue drain that used to bypass every guard.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $etok = $null; $eerr = $null
  $east = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$etok, [ref]$eerr)
  $edefs = ($east.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object {
      @('Run-Mgr', 'Start-NextQueuedMgr', 'Test-EgressRecoveryActive', 'Enter-EgressRecovery',
        'Exit-EgressRecovery', 'Test-EgressRecoveryAllows', 'Advance-EgressRecovery',
        'Read-WgcfStateSummary', 'Test-WgcfCleanSince') -contains $_.Name
    } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"

  function Log([string]$s) { if ($null -ne $script:GLog) { [void]$script:GLog.Add($s) } }
  function Get-Health { return [pscustomobject]@{ ok = [bool]$script:HealthOk } }
  function Test-CleanAgentEgress {
    param([int64]$ErrorTsMs = 0, [switch]$SkipFreshness)
    return [bool]$script:CleanEgress
  }
  function Get-WgcfCleanCount { return [int]$script:CleanCount }
  function Get-GuiEgressPrefix { return [string]$script:Prefix }
  # System WARP lane proof: these tests exercise the wgcf path, so the reset
  # ledger never proves anything unless a test turns it on.
  function Test-WarpResetSince { param([int64]$SinceMs) return [bool]$script:WarpResetOk }
  function Test-EgressRecoveryActive { return $false }
  function Enter-EgressRecovery { param([string]$Owner = 'free-usage', [int64]$ErrorTsMs = 0) return $true }
  function Test-Elevated { return $false }
  function Test-MgrUnchanged { return $true }
  function Test-AdminCommand([string[]]$a) { return $true }
  function Disable-Buttons { $global:lblBusy.Text = 'working...' }
  function Enable-Buttons { $global:lblBusy.Text = '' }
  function Set-CancelActive([bool]$b) {}
  function Start-HiddenCmd([string[]]$a, [string]$o, [string]$e) {
    [void]$script:Started.Add(($a -join ' '))
    return [pscustomobject]@{ Proc = $null; Wrapper = 'w'; Launcher = 'l' }
  }
  function Start-DeElevatedCmd([string[]]$a, [string]$o, [string]$e) { return $null }
  . ([scriptblock]::Create($edefs))

  BeforeEach {
    $script:EgressRecoveryOn = $true
    $script:EgressRecoveryMaxSec = 300
    $script:EgressRecoveryProbeGapSec = 15
    $script:EgressRecoveryLogGapSec = 60
    $script:EgressRecovery = $null
    $script:FreeUsageRotateGapSec = 30
    $script:FreeUsageRotateGapCur = 30
    $script:FreeUsageRotateEpoch = [int64]-1
    $script:WgcfCleanLowWater = 4
    $script:Pending = $null
    $script:MgrQueue = New-Object System.Collections.ArrayList
    $script:MgrQueueMax = 8
    $script:PendingTimer = New-Object psobject
    $script:PendingTimer | Add-Member -MemberType ScriptMethod -Name Start -Value {}
    $script:CancelBtn = $null
    $script:Started = New-Object System.Collections.ArrayList
    $script:GLog = New-Object System.Collections.ArrayList
    $script:HealthOk = $true
    $script:CleanEgress = $true
    $script:CleanCount = 5
    $script:Prefix = 'bad::/64'
    $script:Root = $TestDrive
    $script:WarpResetOk = $false
    $script:WgcfStateFile = Join-Path $TestDrive 'state.json'
    Set-Content -LiteralPath $script:WgcfStateFile -Encoding ASCII -Value '{"active":"account_388","method":"wireguard","updated":100}'
  }

  It 'arms on the bad lane and records the account, epoch, and prefix' {
    (Enter-EgressRecovery -Owner 'free-usage' -ErrorTsMs 5000) | Should Be $true
    $script:EgressRecovery.badAccount | Should Be 'account_388'
    $script:EgressRecovery.badEpoch | Should Be 100
    $script:EgressRecovery.badPrefix | Should Be 'bad::/64'
    $script:EgressRecovery.owner | Should Be 'free-usage'
    $script:GLog[0] | Should Match 'egress-recovery: armed'
  }

  It 'keeps the first actor as the single recovery owner' {
    (Enter-EgressRecovery -Owner 'free-usage') | Should Be $true
    (Enter-EgressRecovery -Owner 'sched') | Should Be $false
    $script:EgressRecovery.owner | Should Be 'free-usage'
  }

  It 'holds probe sweeps and a foreign rotation, but not recovery or user commands' {
    [void](Enter-EgressRecovery -Owner 'free-usage')
    (Test-EgressRecoveryAllows -Cmd 'wgcf-rescan' -Owner 'sched') | Should Be $false
    (Test-EgressRecoveryAllows -Cmd 'wgcf-audit' -Owner 'sched') | Should Be $false
    (Test-EgressRecoveryAllows -Cmd 'wgcf-parallel' -Owner 'sched') | Should Be $false
    (Test-EgressRecoveryAllows -Cmd 'wgcf-inventory' -Owner 'sched') | Should Be $false
    (Test-EgressRecoveryAllows -Cmd 'wgcf-next' -Owner 'free-usage') | Should Be $true
    (Test-EgressRecoveryAllows -Cmd 'wgcf-next' -Owner 'sched') | Should Be $false
    (Test-EgressRecoveryAllows -Cmd 'wgcf-resume') | Should Be $true
    (Test-EgressRecoveryAllows -Cmd 'wgcf-use') | Should Be $true
    (Test-EgressRecoveryAllows -Cmd 'start') | Should Be $true
  }

  It 'allows autoscale only when the clean pool is starving' {
    [void](Enter-EgressRecovery -Owner 'free-usage')
    $script:CleanCount = 5
    (Test-EgressRecoveryAllows -Cmd 'autoscale' -Owner 'sched') | Should Be $false
    $script:CleanCount = 4
    (Test-EgressRecoveryAllows -Cmd 'autoscale' -Owner 'sched') | Should Be $true
  }

  It 'releases only when the prefix moved and an activation advanced' {
    [void](Enter-EgressRecovery -Owner 'free-usage')
    # Same prefix: not proven.
    $script:Prefix = 'bad::/64'
    Set-Content -LiteralPath $script:WgcfStateFile -Encoding ASCII -Value '{"active":"account_399","method":"wireguard","updated":200}'
    $script:EgressRecovery.lastCheck = 0
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $true
    # Moved prefix + new account + later epoch: released.
    $script:Prefix = 'new::/64'
    $script:EgressRecovery.lastCheck = 0
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $false
  }

  It 'stays armed when nothing changed and there is no clean probe' {
    [void](Enter-EgressRecovery -Owner 'free-usage' -ErrorTsMs 5000)
    $script:Prefix = 'bad::/64'
    $script:EgressRecovery.lastCheck = 0
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $true
  }

  It 'releases on a clean probe after the error when the state write raced' {
    $script:Prefix = 'bad::/64'
    $al = Join-Path $TestDrive 'wgcf-accounts'
    New-Item -ItemType Directory -Force -Path $al | Out-Null
    Set-Content -LiteralPath (Join-Path $al 'attempts.log') -Encoding ASCII -Value (( [DateTimeOffset]::Now.ToUnixTimeSeconds().ToString() ) + "`taccount_400`t200")
    [void](Enter-EgressRecovery -Owner 'free-usage' -ErrorTsMs ([DateTimeOffset]::Now.ToUnixTimeMilliseconds() - 60000))
    $script:Prefix = 'new::/64'
    $script:EgressRecovery.lastCheck = 0
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $false
  }

  It 'releases on timeout and resets the retry ladder' {
    [void](Enter-EgressRecovery -Owner 'free-usage')
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $script:EgressRecovery.armedAt = $now - 400
    $script:EgressRecovery.deadline = $now - 1
    $script:FreeUsageRotateGapCur = 120
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $false
    $script:FreeUsageRotateGapCur | Should Be 30
  }

  It 'aborts when the gateway is down so the watchdog owns recovery' {
    [void](Enter-EgressRecovery -Owner 'free-usage')
    $script:HealthOk = $false
    Advance-EgressRecovery
    (Test-EgressRecoveryActive) | Should Be $false
  }

  It 'does not bypass the gate when a queued background command drains' {
    $script:Prefix = 'bad::/64'
    [void](Enter-EgressRecovery -Owner 'free-usage')
    Run-Mgr @('wgcf-rescan', '8') 'rescan' -Background -Owner 'sched'
    $script:Pending | Should Be $null
    $script:MgrQueue.Count | Should Be 0
    $script:Started.Count | Should Be 0
    # Interactive commands still run.
    Run-Mgr @('wgcf-resume') 'resume'
    $script:Started.Count | Should Be 1
  }

  It 'drops a background command that was queued before the gate armed' {
    $script:Pending = @{ Label = 'busy' }
    Run-Mgr @('wgcf-rescan', '8') 'rescan' -Background -Owner 'sched'
    # A command is running, so the rescan queued.
    $script:MgrQueue.Count | Should Be 1
    $script:Started.Count | Should Be 0
    $script:Pending = $null
    [void](Enter-EgressRecovery -Owner 'free-usage')
    Start-NextQueuedMgr
    $script:MgrQueue.Count | Should Be 0
    $script:Started.Count | Should Be 0
  }

  It 'survives three enter/hold/exit cycles' {
    for ($i = 0; $i -lt 3; $i++) {
      $script:Prefix = 'bad::/64'
      [void](Enter-EgressRecovery -Owner 'free-usage')
      (Test-EgressRecoveryActive) | Should Be $true
      $script:CleanEgress = $true
      $script:Prefix = "new$i::/64"
      Set-Content -LiteralPath $script:WgcfStateFile -Encoding ASCII -Value ('{"active":"account_' + (400 + $i) + '","method":"wireguard","updated":' + (200 + $i) + '}')
      $script:EgressRecovery.lastCheck = 0
      Advance-EgressRecovery
      (Test-EgressRecoveryActive) | Should Be $false
    }
  }

  It 'wires every scheduler through the gate' {
    $gui = Get-Content -LiteralPath $guiPath -Raw
    $gui.Contains("wgcf-rescan', [string]`$script:WgcfRescanBatch) (`"rescan clean inventory ({0} stored)`" -f `$clean) -Background -Owner 'sched'") | Should Be $true
    $gui.Contains("wgcf-audit', [string]`$batch) (`"audit wgcf pool ({0} clean, target {1})`" -f `$clean, `$script:WgcfCleanTarget) -Background -Owner 'sched'") | Should Be $true
    $gui.Contains("Run-Mgr @('autoscale') 'autoscale wgcf pool' -Background -Owner 'sched'") | Should Be $true
    $gui.Contains("wgcf-next', `$m) ('scheduler: wgcf-next ({0})' -f `$why) -Background -Owner 'sched'") | Should Be $true
    $gui.Contains("`$rotCmd = if ((Get-WgcfCleanCount) -gt 0) { 'wgcf-next' } else { 'warp-reset' }") | Should Be $true
    $gui.Contains("Run-Mgr @(`$rotCmd, `$m) (`"free-usage: rotate for clean block ({0} via {1})`" -f `$m, `$rotCmd) -Background -Owner 'free-usage'") | Should Be $true
    $gui | Should Match '(?s)\$statusTimer\.Add_Tick\(\{.*?Advance-EgressRecovery'
    $gui | Should Match '(?s)function Run-Mgr \{.*?Test-EgressRecoveryAllows.*?if \(\$script:Pending\)'
  }
}

Describe 'wgcf rescan cadence' {
  It 're-verifies eight stored clean accounts in four-wide waves' {
    $script:RescanBatch | Should Be 8
    $script:ParallelConcurrency | Should Be 4
    $script:RescanIntervalSec | Should Be 180
    $gui = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc-unlimited-gui.ps1') -Raw
    $gui.Contains('$script:WgcfRescanBatch = 8') | Should Be $true
    $gui.Contains('$script:WgcfRescanIntervalSec = 180') | Should Be $true
  }
}

Describe 'wgcf tunnel egress gate' {
  # An ip= from a trace can come from the host/WARP route while the account
  # tunnel is dark. Activation success must require the account tunnel to own
  # the wire: service up, fresh handshake, and bytes actually received.
  It 'rejects an empty ip even when the tunnel looks healthy' {
    Mock Get-WgcfTunnelServiceStatus { 'Running' }
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    (Test-WgcfTunnelEgress -Ip '' -Method 'wireguard') | Should Be $false
  }
  It 'rejects a wireguard tunnel whose service is not running' {
    Mock Get-WgcfTunnelServiceStatus { 'Stopped' }
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
  }
  It 'rejects a missing or stale handshake' {
    Mock Get-WgcfTunnelServiceStatus { 'Running' }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    Mock Get-WgcfHandshakeAge { -1 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
    Mock Get-WgcfHandshakeAge { 400 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
    Mock Get-WgcfHandshakeAge { $null }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
  }
  It 'rejects a handshaked tunnel that received no bytes' {
    Mock Get-WgcfTunnelServiceStatus { 'Running' }
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 0 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
    Mock Get-WgcfTunnelRxBytes { $null }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $false
  }
  It 'accepts a running wireguard tunnel with traffic' {
    Mock Get-WgcfTunnelServiceStatus { 'Running' }
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wireguard') | Should Be $true
  }
  It 'honours wg-quick activation state' {
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    Mock Test-WgcfTunnelActive { $false }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wg-quick') | Should Be $false
    Mock Test-WgcfTunnelActive { $true }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'wg-quick') | Should Be $true
  }
  It 'fails closed in an unknown or warp-cli mode' {
    Mock Get-WgcfHandshakeAge { 5 }
    Mock Get-WgcfTunnelRxBytes { 1024 }
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'warp-cli') | Should Be $false
    (Test-WgcfTunnelEgress -Ip '2a09:bac5::1' -Method 'none') | Should Be $false
  }
}

Describe 'wgcf probe-code classification' {
  It 'classifies a quota body that also carries a text field as 429' {
    (Get-WgcfProbeCode '{"type":"text","text":"Free usage limit reached for this model"}') | Should Be '429'
  }
  It 'classifies a model error that also carries a text field as MODEL' {
    (Get-WgcfProbeCode '{"type":"text","text":"model not found"}') | Should Be 'MODEL'
  }
  It 'classifies a plain text body as 200' {
    (Get-WgcfProbeCode '{"type":"text","text":"hello"}') | Should Be '200'
  }
  It 'classifies an unknown body as ERR' {
    (Get-WgcfProbeCode 'boom') | Should Be 'ERR'
  }
}

Describe 'wgcf 429 strike accounting' {
  BeforeEach {
    $script:old429 = @($script:wgcfDir, $script:accountAttemptLog)
    $script:wgcfDir = Join-Path $TestDrive ('s429-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_01') -Force
    $f = Join-Path $d.FullName 'wgcf-account.toml'
    Set-Content -LiteralPath $f 'x' -Encoding ASCII
    (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
  }
  AfterEach {
    if ($script:old429) {
      $script:wgcfDir = $script:old429[0]
      $script:accountAttemptLog = $script:old429[1]
    }
  }
  It 'counts consecutive 429 rows' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t429" -f ($ts - 3)),
      ("{0}`taccount_01`t429" -f ($ts - 2))
    ) -Encoding UTF8
    (Get-Wgcf429Streak 'account_01') | Should Be 2
  }
  It 'resets the streak on any non-429 verdict' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t429" -f ($ts - 4)),
      ("{0}`taccount_01`t200" -f ($ts - 3)),
      ("{0}`taccount_01`t429" -f ($ts - 2))
    ) -Encoding UTF8
    (Get-Wgcf429Streak 'account_01') | Should Be 1
  }
  It 'ignores a SUSPECT row instead of resetting the streak' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t429" -f ($ts - 3)),
      ("{0}`taccount_01`tSUSPECT" -f ($ts - 2)),
      ("{0}`taccount_01`t429" -f ($ts - 1))
    ) -Encoding UTF8
    (Get-Wgcf429Streak 'account_01') | Should Be 2
  }
  It 'ignores a DPX row instead of resetting the streak' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t429`t2a09:bac1:5aa0:8::/64" -f ($ts - 3)),
      ("{0}`taccount_01`tDPX`t2a09:bac1:5aa0:8::/64" -f ($ts - 2)),
      ("{0}`taccount_01`t429`t2a09:bac5:4faf:2e1e::/64" -f ($ts - 1))
    ) -Encoding UTF8
    (Get-Wgcf429Streak 'account_01') | Should Be 2
  }
  It 'ignores rows from before the account epoch' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t429" -f ($ts - 9000)),
      ("{0}`taccount_01`t429" -f ($ts - 8000))
    ) -Encoding UTF8
    (Get-Wgcf429Streak 'account_01') | Should Be 0
  }
  It 'returns zero for an unknown account or missing log' {
    (Get-Wgcf429Streak 'account_99') | Should Be 0
    (Get-Wgcf429Streak '') | Should Be 0
  }
}

Describe 'wgcf observed egress prefixes' {
  BeforeEach {
    $script:oldPfx = @($script:wgcfDir, $script:accountAttemptLog)
    $script:wgcfDir = Join-Path $TestDrive ('pfx-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    foreach ($n in @('account_01', 'account_02', 'account_03')) {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      $f = Join-Path $d.FullName 'wgcf-account.toml'
      Set-Content -LiteralPath $f 'x' -Encoding ASCII
      (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    }
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
  }
  AfterEach {
    if ($script:oldPfx) {
      $script:wgcfDir = $script:oldPfx[0]
      $script:accountAttemptLog = $script:oldPfx[1]
    }
  }
  It 'collapses accounts seen on the same egress /64' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t200`t2a09:bac5:4fa8::/64" -f ($ts - 3)),
      ("{0}`taccount_02`t200`t2a09:bac5:4fa8::/64" -f ($ts - 2)),
      ("{0}`taccount_03`t200`t2a09:bac1:5a00::/64" -f ($ts - 1))
    ) -Encoding UTF8
    (@(Get-WgcfObservedPrefixes) -join ',') | Should Be '2a09:bac1:5a00::/64,2a09:bac5:4fa8::/64'
  }
  It 'uses the latest clean row per account' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t200`t2a09:bac5:4fa8::/64" -f ($ts - 5)),
      ("{0}`taccount_01`t200`t2a09:bac1:5a00::/64" -f ($ts - 4)),
      ("{0}`taccount_03`t429`t2a09:bac5:4fa8::/64" -f ($ts - 3))
    ) -Encoding UTF8
    (@(Get-WgcfObservedPrefixes) -join ',') | Should Be '2a09:bac1:5a00::/64'
  }
}

Describe 'wgcf net deletable gate' {
  BeforeEach {
    $script:oldDel = @($script:wgcfDir, $script:accountAttemptLog, $script:ProbeHealthFile)
    $script:wgcfDir = Join-Path $TestDrive ('del-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_01') -Force
    $f = Join-Path $d.FullName 'wgcf-account.toml'
    Set-Content -LiteralPath $f 'x' -Encoding ASCII
    (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:ProbeHealthFile = Join-Path $script:wgcfDir 'probe-health.json'
    $script:RecycleNetStrikes = 2
  }
  AfterEach {
    if ($script:oldDel) {
      $script:wgcfDir = $script:oldDel[0]
      $script:accountAttemptLog = $script:oldDel[1]
      $script:ProbeHealthFile = $script:oldDel[2]
    }
  }
  It 'never deletes while the probe path is down' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`tNET" -f ($ts - 2)),
      ("{0}`taccount_01`tNET" -f ($ts - 1))
    ) -Encoding UTF8
    Set-Content -LiteralPath $script:ProbeHealthFile -Value ('{"ok":false,"ts":' + $ts + ',"detail":"down"}') -Encoding ASCII
    (Get-WgcfNetStreak 'account_01') | Should Be 2
    (Test-WgcfNetDeletable 'account_01') | Should Be $false
  }
  It 'ignores a DPX row instead of resetting the NET streak' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`tNET" -f ($ts - 3)),
      ("{0}`taccount_01`tDPX`t2a09:bac1:5aa0:8::/64" -f ($ts - 2)),
      ("{0}`taccount_01`tNET" -f ($ts - 1))
    ) -Encoding UTF8
    (Get-WgcfNetStreak 'account_01') | Should Be 2
  }
  It 'keeps a single strike and deletes on the second' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:ProbeHealthFile -Value ('{"ok":true,"ts":' + $ts + ',"detail":"up"}') -Encoding ASCII
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`tNET" -f ($ts - 1))
    ) -Encoding UTF8
    (Test-WgcfNetDeletable 'account_01') | Should Be $false
    Add-Content -LiteralPath $script:accountAttemptLog -Value ("{0}`taccount_01`tNET" -f $ts) -Encoding UTF8
    (Test-WgcfNetDeletable 'account_01') | Should Be $true
  }
  It 'treats a stale probe verdict as healthy enough to delete' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:ProbeHealthFile -Value ('{"ok":false,"ts":' + ($ts - 9000) + ',"detail":"old"}') -Encoding ASCII
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`tNET" -f ($ts - 2)),
      ("{0}`taccount_01`tNET" -f ($ts - 1))
    ) -Encoding UTF8
    (Test-WgcfNetDeletable 'account_01') | Should Be $true
  }
}

Describe 'wgcf probe-path backoff' {
  BeforeEach {
    $script:oldBo = @($script:wgcfDir, $script:ProbeBackoffFile, $script:EndpointBackoffSec)
    $script:wgcfDir = Join-Path $TestDrive ('bo-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:ProbeBackoffFile = Join-Path $script:wgcfDir 'probe-backoff.json'
    $script:EndpointBackoffSec = 600
  }
  AfterEach {
    if ($script:oldBo) {
      $script:wgcfDir = $script:oldBo[0]
      $script:ProbeBackoffFile = $script:oldBo[1]
      $script:EndpointBackoffSec = $script:oldBo[2]
    }
  }
  It 'is inactive when no backoff was ever written' {
    (Test-WgcfProbeBackoffActive) | Should Be $false
  }
  It 'is active after a down verdict and inactive after a clear' {
    Write-WgcfProbeBackoff -Detail 'all-NET sweep'
    (Test-WgcfProbeBackoffActive) | Should Be $true
    Write-WgcfProbeBackoff -Clear
    (Test-WgcfProbeBackoffActive) | Should Be $false
  }
  It 'writes the configured window and detail' {
    Write-WgcfProbeBackoff -Detail 'outage'
    $b = Read-WgcfProbeBackoff
    ($b.Detail) | Should Be 'outage'
    (($b.Until - $b.Ts)) | Should Be 600
  }
  It 'treats an expired window as inactive' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:ProbeBackoffFile -Value ('{"ts":' + ($ts - 700) + ',"until":' + ($ts - 100) + ',"detail":"old"}') -Encoding ASCII
    (Test-WgcfProbeBackoffActive) | Should Be $false
  }
  It 'gates autoscale growth after the reap and still honours -Force' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Auto-ScaleWarpPool.*?Invoke-WgcfPoolReap -Model \$Model.*?-not \$Force -and \(Test-WgcfProbeBackoffActive\).*?return'
  }
  It 'books the backoff on a storm sweep and clears it on a healthy one' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)if \(\$rep\.Storm\) \{\s*Write-WgcfProbeBackoff -Detail'
    $oc | Should Match 'Write-WgcfProbeBackoff -Clear'
  }
  It 'names the real fault in wgcf-list instead of a bare NET' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match 'probe path: DOWN - WARP WireGuard endpoint unreachable \(check outbound UDP 2408\)'
  }
}

Describe 'wgcf refill debt settlement' {
  BeforeEach {
    $script:oldPay = @($script:wgcfDir, $script:RefillDebtFile)
    $script:wgcfDir = Join-Path $TestDrive ('pay-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
  }
  AfterEach {
    if ($script:oldPay) {
      $script:wgcfDir = $script:oldPay[0]
      $script:RefillDebtFile = $script:oldPay[1]
    }
  }
  It 'subtracts a payment and floors at zero' {
    Write-WgcfRefillDebt 5
    (Pay-WgcfRefillDebt -Count 2) | Should Be 3
    (Read-WgcfRefillDebt) | Should Be 3
    (Pay-WgcfRefillDebt -Count 10) | Should Be 0
    (Read-WgcfRefillDebt) | Should Be 0
  }
  It 'returns the outstanding debt for a zero payment without writing' {
    Write-WgcfRefillDebt 4
    (Pay-WgcfRefillDebt -Count 0) | Should Be 4
    (Read-WgcfRefillDebt) | Should Be 4
  }
  It 'returns a scalar, not a pipeline array' {
    Write-WgcfRefillDebt 6
    $v = Pay-WgcfRefillDebt -Count 1
    ($v -is [int64] -or $v -is [int]) | Should Be $true
    $v | Should Be 5
  }
}

Describe 'wgcf attempt log trim' {
  BeforeEach {
    $script:oldTrim = @($script:wgcfDir, $script:accountAttemptLog)
    $script:wgcfDir = Join-Path $TestDrive ('trim-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_01') -Force
    $f = Join-Path $d.FullName 'wgcf-account.toml'
    Set-Content -LiteralPath $f 'x' -Encoding ASCII
    (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
  }
  AfterEach {
    if ($script:oldTrim) {
      $script:wgcfDir = $script:oldTrim[0]
      $script:accountAttemptLog = $script:oldTrim[1]
    }
  }
  It 'keeps a fresh row and drops one older than seven days' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $old = $ts - 8 * 86400
    Set-Content -LiteralPath $script:accountAttemptLog -Value @(
      ("{0}`taccount_01`t200" -f $old),
      ("{0}`taccount_01`t429" -f ($ts - 60))
    ) -Encoding UTF8
    Record-AccountAttempt 'account_01' '200'
    $rows = @(Get-Content -LiteralPath $script:accountAttemptLog)
    $rows.Count | Should Be 2
    ($rows -join "`n") | Should Not Match ([regex]::Escape([string]$old))
  }
  It 'serializes the append and trim under a mutex' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match "AttemptLogMutexName = 'Local\\OCUnlimitedAttemptLog'"
    $oc | Should Match '(?s)function Record-AccountAttempt.*?AttemptLogMutexName.*?WaitOne'
    $oc | Should Match '(?s)function Record-AccountAttempt.*?\$PID.*?\.tmp'
  }
}

Describe 'wgcf inventory force reclassification' {
  It 'lets -Force reclassify a pool already at target without bypassing the ceiling' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)function Repair-WgcfInventory.*?if \(-not \$Force -and \$clean -ge \$Target -and \$debt -le 0\) \{ break \}'
  }
}

Describe 'wgcf state writers stage to a unique temp' {
  BeforeEach {
    $script:oldWr = @($script:wgcfDir, $script:wgcfStateFile, $script:wgcfScanFile, $script:wgcfUseResultFile, $script:ProbeHealthFile, $script:ProbeStormFile)
    $script:wgcfDir = Join-Path $TestDrive ('wr-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:wgcfStateFile = Join-Path $script:wgcfDir 'state.json'
    $script:wgcfScanFile = Join-Path $script:wgcfDir 'scan.json'
    $script:wgcfUseResultFile = Join-Path $script:wgcfDir 'use-result.json'
    $script:ProbeHealthFile = Join-Path $script:wgcfDir 'probe-health.json'
    $script:ProbeStormFile = Join-Path $script:wgcfDir 'probe-net-streak.json'
  }
  AfterEach {
    if ($script:oldWr) {
      $script:wgcfDir = $script:oldWr[0]
      $script:wgcfStateFile = $script:oldWr[1]
      $script:wgcfScanFile = $script:oldWr[2]
      $script:wgcfUseResultFile = $script:oldWr[3]
      $script:ProbeHealthFile = $script:oldWr[4]
      $script:ProbeStormFile = $script:oldWr[5]
    }
  }
  It 'does not clobber a stale fixed-name temp another process left behind' {
    $cases = @(
      @{ File = $script:wgcfStateFile;     Write = { Write-WgcfState 'account_01' 'wireguard' } },
      @{ File = $script:wgcfScanFile;      Write = { Write-WgcfScan -Next 3 -Pass 1 -Top 9 } },
      @{ File = $script:wgcfUseResultFile; Write = { Write-WgcfUseResult 'account_01' $true 'ok' '' } },
      @{ File = $script:ProbeHealthFile;   Write = { Write-WgcfProbeHealth $true 'up' } },
      @{ File = $script:ProbeStormFile;    Write = { Write-WgcfProbeStorm 2 'a,b' } }
    )
    foreach ($c in $cases) {
      $sentinel = 'stale-' + [Guid]::NewGuid().ToString('N')
      Set-Content -LiteralPath ($c['File'] + '.tmp') -Value $sentinel -Encoding ASCII
      & $c['Write']
      (Test-Path -LiteralPath $c['File']) | Should Be $true
      (Get-Content -LiteralPath ($c['File'] + '.tmp') -Raw).Trim() | Should Be $sentinel
    }
  }
}

Describe 'wgcf burn log recording' {
  BeforeEach {
    $script:oldBurn = @($script:wgcfDir, $script:accountBurnLog, $script:BurnRetentionSec)
    $script:wgcfDir = Join-Path $TestDrive ('burn-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
    $script:BurnRetentionSec = 86400
  }
  AfterEach {
    if ($script:oldBurn) {
      $script:wgcfDir = $script:oldBurn[0]
      $script:accountBurnLog = $script:oldBurn[1]
      $script:BurnRetentionSec = $script:oldBurn[2]
    }
  }
  It 'appends a row and drops one older than retention' {
    $ts = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $old = $ts - 8 * 86400
    Set-Content -LiteralPath $script:accountBurnLog -Value @(
      ("{0}`taccount_01`tdeepseek-v4.1-flash-free`t429" -f $old),
      ("{0}`taccount_01`tdeepseek-v4.1-flash-free`t429" -f ($ts - 60))
    ) -Encoding UTF8
    Record-AccountBurn 'account_02' 'deepseek-v4.1-flash-free' '429'
    $rows = @(Get-Content -LiteralPath $script:accountBurnLog)
    $rows.Count | Should Be 2
    ($rows -join "`n") | Should Not Match ([regex]::Escape([string]$old))
  }
  It 'serializes append and trim under a dedicated mutex with a unique temp' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match "BurnLogMutexName = 'Local\\OCUnlimitedBurnLog'"
    $oc | Should Match '(?s)function Record-AccountBurn.*?BurnLogMutexName.*?WaitOne'
    $oc | Should Match '(?s)function Record-AccountBurn.*?\$PID.*?\.tmp'
  }
  It 'loses no burn when several processes record at once' {
    $log = $script:accountBurnLog
    $dir = $script:wgcfDir
    $mutexName = 'Local\OCUburn-' + [Guid]::NewGuid().ToString('N')
    $child = Join-Path $TestDrive ('burn-child-' + [Guid]::NewGuid().ToString('N') + '.ps1')
    $ocPath = Join-Path (Split-Path -Parent $here) 'oc2api.ps1'
    $childLines = @(
      "`$env:OC2API_LIBRARY = '1'"
      ". '$ocPath'"
      "`$script:wgcfDir = '$dir'"
      "`$script:accountBurnLog = '$log'"
      "`$script:BurnRetentionSec = 86400"
      "`$script:BurnLogMutexName = '$mutexName'"
      "Record-AccountBurn 'account_09' 'deepseek-v4.1-flash-free' '429'"
    )
    Set-Content -LiteralPath $child -Value $childLines -Encoding UTF8
    $n = 6
    $procs = @()
    for ($i = 0; $i -lt $n; $i++) {
      $procs += Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $child) -PassThru -WindowStyle Hidden
    }
    foreach ($p in $procs) {
      [void]$p.WaitForExit(30000)
      if (-not $p.HasExited) { try { $p.Kill() } catch {} }
    }
    (@(Get-Content -LiteralPath $log)).Count | Should Be $n
  }
}

Describe 'wgcf forced-pick window is one shared constant' {
  It 'uses UseRequestTtlSec in the helper and both audit checks' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match 'UseRequestTtlSec = 180'
    $oc | Should Match '(?s)function Test-WgcfUseRequestPending.*?UseRequestTtlSec'
    (([regex]::Matches($oc, '\$script:UseRequestTtlSec')).Count -ge 3) | Should Be $true
    $oc | Should Not Match 'Now\.ToUnixTimeSeconds\(\)\) - \$ts\) -lt 120'
    $oc | Should Not Match '\(\$now - \$ts\) -lt 120'
  }
}

Describe 'wgcf rescan is read-only by default' {
  It 'defaults the rescan branch to no-delete and opts in with -Delete' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $m = [regex]::Match($oc, "(?s)'wgcf-rescan'\s*\{(.*?)'wgcf-parallel'")
    $m.Success | Should Be $true
    $m.Groups[1].Value | Should Match '\$noDel = \$true'
    $m.Groups[1].Value | Should Match '(?i)delete'
  }
  It 'keeps wgcf-parallel delete-enabled by default' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $m = [regex]::Match($oc, "(?s)'wgcf-parallel'\s*\{(.*?)'proxies-test'")
    $m.Success | Should Be $true
    $m.Groups[1].Value | Should Match '\$noDel = \$false'
  }
}

Describe 'wgcf wg-quick activation is verified' {
  It 'checks the up result and the live interface instead of assuming success' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $m = [regex]::Match($oc, "(?s)activating \`$name via wg-quick.*?Write-RotateTiming")
    $m.Success | Should Be $true
    $branch = $m.Value
    $branch | Should Match 'wg-quick\.exe up'
    $branch | Should Match '\.Source show'
    $branch | Should Match '\$activated = \(\$upOk -and \$ifOk\)'
    $branch | Should Not Match '\$activated = \$true'
  }
}

Describe 'wgcf audit books refill debt for unreachable blocks' {
  It 'passes the dead-block weight when the audit deletes a NET account' {
    $oc = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $here) 'oc2api.ps1') -Raw
    $oc | Should Match "unreachable \(audit\)' \`$active -RefillWeight \`$script:RefillDeadWeight"
    $oc | Should Not Match "unreachable \(audit\)' \`$active\)"
  }
  It 'adds RefillDeadWeight to the ledger for that deletion' {
    $script:oldAud = @($script:wgcfDir, $script:accountAttemptLog, $script:accountBurnLog, $wgcfRecycleLog, $script:RefillDebtFile, $script:KeepAccounts, $script:RefillOnExhaust)
    try {
      $script:RefillOnExhaust = $true
      $script:wgcfDir = Join-Path $TestDrive ('audit-del-' + [Guid]::NewGuid().ToString('N'))
      New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
      foreach ($n in @('account_01', 'account_02', 'account_03', 'account_04')) {
        $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
        Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-account.toml') 'x' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $d.FullName 'wgcf-profile.conf') 'x' -Encoding ASCII
      }
      $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
      $script:accountBurnLog = Join-Path $script:wgcfDir 'burns.log'
      $wgcfRecycleLog = Join-Path $script:wgcfDir 'recycle.log'
      $script:RefillDebtFile = Join-Path $script:wgcfDir 'refill-debt.json'
      Write-WgcfRefillDebt 0
      (Remove-WgcfAccount 'account_02' 'unreachable (audit)' '' -RefillWeight $script:RefillDeadWeight) | Should Be $true
      (Read-WgcfRefillDebt) | Should Be $script:RefillDeadWeight
    } finally {
      if ($script:oldAud) {
        $script:wgcfDir = $script:oldAud[0]
        $script:accountAttemptLog = $script:oldAud[1]
        $script:accountBurnLog = $script:oldAud[2]
        $wgcfRecycleLog = $script:oldAud[3]
        $script:RefillDebtFile = $script:oldAud[4]
        $script:KeepAccounts = $script:oldAud[5]
        $script:RefillOnExhaust = $script:oldAud[6]
      }
    }
  }
}

Describe 'read-only parallel sweep still records a clean 200' {
  BeforeEach {
    $script:oldRo = @($script:wgcfDir, $script:accountAttemptLog, $script:WgcfDeadPrefixCache)
    $script:wgcfDir = Join-Path $TestDrive ('ro-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir 'account_01') -Force
    $f = Join-Path $d.FullName 'wgcf-account.toml'
    Set-Content -LiteralPath $f 'x' -Encoding ASCII
    (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-1)
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $script:WgcfDeadPrefixCache = $null
  }
  AfterEach {
    if ($script:oldRo) {
      $script:wgcfDir = $script:oldRo[0]
      $script:accountAttemptLog = $script:oldRo[1]
      $script:WgcfDeadPrefixCache = $script:oldRo[2]
    }
  }
  It 'writes the 200 row under -NoDelete so freshness is refreshed' {
    Invoke-WgcfParallelAction -Name 'account_01' -Code '200' -Prefix '2a09:bac1:5aa0:8::/64' -NoDelete
    $rows = @(Get-Content -LiteralPath $script:accountAttemptLog -ErrorAction SilentlyContinue)
    @($rows | Where-Object { ($_ -split "`t")[2] -eq '200' }).Count | Should Be 1
    (@(Get-WgcfCleanAccounts) -contains 'account_01') | Should Be $true
  }
  It 'still suppresses a failure row under -NoDelete' {
    Invoke-WgcfParallelAction -Name 'account_01' -Code '429' -Prefix '2a09:bac5:4faf:2e1e::/64' -NoDelete
    $rows = @(Get-Content -LiteralPath $script:accountAttemptLog -ErrorAction SilentlyContinue)
    $rows.Count | Should Be 0
  }
}

Describe 'wgcf DPX accounts are not re-probed' {
  BeforeEach {
    $script:oldDpx = @($script:wgcfDir, $script:accountAttemptLog)
    $script:wgcfDir = Join-Path $TestDrive ('dpx-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:wgcfDir -Force | Out-Null
    foreach ($n in 'account_01', 'account_02', 'account_03') {
      $d = New-Item -ItemType Directory -Path (Join-Path $script:wgcfDir $n) -Force
      $f = Join-Path $d.FullName 'wgcf-account.toml'
      Set-Content -LiteralPath $f 'x' -Encoding ASCII
      (Get-Item -LiteralPath $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-1)
    }
    $script:accountAttemptLog = Join-Path $script:wgcfDir 'attempts.log'
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    Set-Content -LiteralPath $script:accountAttemptLog -Encoding UTF8 -Value @(
      ("{0}`taccount_01`tDPX`t2a09:bac1:5aa0:8::/64" -f ($now - 20)),
      ("{0}`taccount_02`tDPX`t2a09:bac1:5aa0:8::/64" -f ($now - 200)),
      ("{0}`taccount_02`t200`t2a09:bac5:4fa0:137d::/64" -f ($now - 10)),
      ("{0}`taccount_03`t429`t2a09:bac1:5ac0:8::/64" -f ($now - 10))
    )
  }
  AfterEach {
    if ($script:oldDpx) {
      $script:wgcfDir = $script:oldDpx[0]
      $script:accountAttemptLog = $script:oldDpx[1]
    }
  }
  It 'excludes an account whose latest attempt is DPX' {
    $set = Get-WgcfDpxAccountSet
    $set.ContainsKey('account_01') | Should Be $true
  }
  It 'clears the exclusion once a later 200 lands' {
    $set = Get-WgcfDpxAccountSet
    $set.ContainsKey('account_02') | Should Be $false
  }
  It 'ignores a plain 429 that is not a DPX' {
    $set = Get-WgcfDpxAccountSet
    $set.ContainsKey('account_03') | Should Be $false
  }
}

Describe 'free-usage ledger persists before the early return' {
  It 'saves the observation before the block-burned branch can return' {
    $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc-unlimited-gui.ps1'))
    $obsAt = $src.IndexOf("Log-FreeUsage ('free-usage: {0} self-healed")
    $saveAt = $src.IndexOf('Save-FreeUsageLedger $ledger', $obsAt)
    $retAt = $src.IndexOf('      return', $obsAt)
    ($obsAt -ge 0 -and $saveAt -gt $obsAt -and $saveAt -lt $retAt) | Should Be $true
  }
}

Describe 'gateway stop reports failure instead of faking success' {
  $ocPath = Join-Path $root 'oc2api.ps1'
  $tok = $null; $perr = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($ocPath, [ref]$tok, [ref]$perr)
  $fdef = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stop-Gateway' }, $true) | Select-Object -First 1
  $fnSrc = $fdef.Extent.Text

  It 'returns false and keeps a pid file naming the denied process' {
    $script:GatewayStopWaitSec = 0
    try {
      $out = & {
        $exe = 'C:\gw\opencode2api.exe'
        $pidFile = 'C:\gw\oc2api.pid'
        $state = @{
          Alive = @([pscustomobject]@{ Id = 4242; Path = $exe })
          Written = @()
          Removed = $false
        }
        function Get-Process {
          param([string]$Name, [int]$Id, $ErrorAction)
          if ($PSBoundParameters.ContainsKey('Id')) { return @($state.Alive | Where-Object { $_.Id -eq $Id }) }
          return @($state.Alive)
        }
        function Stop-Process { param([int]$Id, [switch]$Force, $ErrorAction) throw 'Access is denied.' }
        function Set-Content { param($LiteralPath, $Value, $Encoding) $state.Written += [pscustomobject]@{ Path = $LiteralPath; Value = [string]$Value } }
        function Remove-Item { param($LiteralPath, [switch]$Force, $ErrorAction) $state.Removed = $true }
        function Write-Info($m) {}
        function Write-Ok($m) {}
        function Write-Err($m) {}
        . ([scriptblock]::Create($fnSrc))
        $ok = Stop-Gateway
        [pscustomobject]@{ Ok = $ok; Written = $state.Written; Removed = $state.Removed }
      }
      $out.Ok | Should Be $false
      $out.Removed | Should Be $false
      @($out.Written).Count | Should Be 1
      $out.Written[0].Path | Should Be 'C:\gw\oc2api.pid'
      $out.Written[0].Value | Should Be '4242'
    } finally {
      $script:GatewayStopWaitSec = 10
    }
  }

  It 'returns true and clears the pid file once the process is gone' {
    $out = & {
      $exe = 'C:\gw\opencode2api.exe'
      $pidFile = 'C:\gw\oc2api.pid'
      $state = @{
        Alive = @([pscustomobject]@{ Id = 4242; Path = $exe })
        Written = @()
        Removed = $false
      }
      function Get-Process {
        param([string]$Name, [int]$Id, $ErrorAction)
        if ($PSBoundParameters.ContainsKey('Id')) { return @($state.Alive | Where-Object { $_.Id -eq $Id }) }
        return @($state.Alive)
      }
      function Stop-Process { param([int]$Id, [switch]$Force, $ErrorAction) $state.Alive = @() }
      function Set-Content { param($LiteralPath, $Value, $Encoding) $state.Written += [pscustomobject]@{ Path = $LiteralPath; Value = [string]$Value } }
      function Remove-Item { param($LiteralPath, [switch]$Force, $ErrorAction) $state.Removed = $true }
      function Write-Info($m) {}
      function Write-Ok($m) {}
      function Write-Err($m) {}
      . ([scriptblock]::Create($fnSrc))
      $ok = Stop-Gateway
      [pscustomobject]@{ Ok = $ok; Written = $state.Written; Removed = $state.Removed }
    }
    $out.Ok | Should Be $true
    $out.Removed | Should Be $true
    @($out.Written).Count | Should Be 0
  }

  It 'refuses to spawn a second gateway when the stop fails' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match '(?s)stale process \(PID \$existing\); restarting.*?if \(-not \(Stop-Gateway\)\).*?return \$false'
  }

  It 'exits non-zero from stop and restart when the stop fails' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match "'stop'\s+\{ if \(Stop-Gateway\) \{ exit 0 \} else \{ exit 1 \} \}"
    $oc | Should Match '(?s)''restart'' \{.*?if \(-not \(Stop-Gateway\)\) \{ exit 1 \}.*?restart aborted'
  }

  It 'runs stop and restart elevated in the panel' {
    $gui = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc-unlimited-gui.ps1'))
    $gui | Should Match "(?s)function Test-AdminCommand.*?'usque-pool', 'usque-stop', 'stop', 'restart'"
    # The Connect button installs a WireGuard tunnel / reconnects WARP, so it
    # must run High like the other lane controls.
    $gui | Should Match "(?s)function Test-AdminCommand.*?'lane-connect'"
  }
}

Describe 'Usque rotation helpers' {
  It 'is never due when rotation is off' {
    $s = [pscustomobject]@{ rotate_minutes = 0; last_rotate = 1000 }
    Get-UsqueRotationDue -State $s -Now 100000 | Should Be $false
  }

  It 'is due at the interval boundary' {
    $s = [pscustomobject]@{ rotate_minutes = 30; last_rotate = 1000 }
    Get-UsqueRotationDue -State $s -Now 2800 | Should Be $true
  }

  It 'is not due one second before the interval' {
    $s = [pscustomobject]@{ rotate_minutes = 30; last_rotate = 1000 }
    Get-UsqueRotationDue -State $s -Now 2799 | Should Be $false
  }

  It 'honours an explicit interval override' {
    $s = [pscustomobject]@{ rotate_minutes = 0; last_rotate = 1000 }
    Get-UsqueRotationDue -State $s -Now 1300 -RotateMinutes 5 | Should Be $true
  }

  It 'picks the exit with the oldest replacement' {
    $exits = @(
      [pscustomobject]@{ port = 1; replaced_at = 500 },
      [pscustomobject]@{ port = 2; replaced_at = 100 },
      [pscustomobject]@{ port = 3; replaced_at = 900 }
    )
    (Select-UsqueRotationTarget -Exits $exits).port | Should Be 2
  }

  It 'treats an exit with no timestamp as the oldest' {
    $exits = @(
      [pscustomobject]@{ port = 1; replaced_at = 500 },
      [pscustomobject]@{ port = 2 }
    )
    (Select-UsqueRotationTarget -Exits $exits).port | Should Be 2
  }
}

Describe 'Usque maintenance wiring' {
  It 'defaults to eight exits' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'UsqueDefaultExits = 8'
  }

  It 'defaults timed rotation to 15 minutes' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'UsqueRotateMinutes = 15'
  }

  It 'exposes usque-maintain in dispatch and usage' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match "'usque-maintain'"
    $oc | Should Match 'usque-maintain \[rotate-min\]'
  }

  It 'lets replace reuse the caller lane lock' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match '(?s)function Invoke-UsqueExitReplace.*?\[switch\]\$NoLock'
  }

  It 'records rotation metadata on the exit and the lane' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'created_at = \[DateTimeOffset\]::Now\.ToUnixTimeSeconds\(\)'
    $oc | Should Match 'rotate_minutes\s+= \$script:UsqueRotateMinutes'
  }

  It 'upgrades pre-v1.8 exit state without a property setter' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'Add-Member -NotePropertyName replaced_at'
    $oc | Should Match 'Add-Member -NotePropertyName created_at'
  }

  It 'supervisor maintains the live lane' {
    $wf = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\warp-failover.ps1'))
    $wf | Should Match 'Invoke-UsqueMaintainChild'
    $wf | Should Match 'usque-maintain'
  }
}

Describe 'Usque transport selection' {
  It 'runs l4-socks by default with Cloudflare DNS' {
    $a = @(Get-UsqueExitArgs -Mode 'l4' -ConfigPath 'C:\cfg\exit1.json' -Port 41100)
    $a[0] | Should Be 'l4-socks'
    $joined = $a -join ' '
    $joined | Should Match '-d 1\.1\.1\.1'
    $joined | Should Match '-d 1\.0\.0\.1'
    $joined | Should Match '-p 41100'
    $joined | Should Not Match '--http2'
  }

  It 'runs socks over http2 with always-reconnect' {
    $a = @(Get-UsqueExitArgs -Mode 'http2' -ConfigPath 'C:\cfg\exit1.json' -Port 41100)
    $a[0] | Should Be 'socks'
    $joined = $a -join ' '
    $joined | Should Match '--http2'
    $joined | Should Match '--always-reconnect'
  }

  It 'falls back from l4 to http2 only when allowed' {
    (@(Get-UsqueExitModeChain -Mode 'l4') -join ',') | Should Be 'l4'
    (@(Get-UsqueExitModeChain -Mode 'l4' -AllowFallback) -join ',') | Should Be 'l4,http2'
    (@(Get-UsqueExitModeChain -Mode 'http2' -AllowFallback) -join ',') | Should Be 'http2'
    (@(Get-UsqueExitModeChain -Mode 'bogus') -join ',') | Should Be 'http2'
  }

  It 'defaults the lane to http2 and exposes usque-mode' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match "UsqueExitMode = 'http2'"
    $oc | Should Match "'usque-mode'"
    $oc | Should Match 'usque-mode <l4\|http2>'
  }
}

Describe 'Usque transport accounting' {
  It 'splits exits by transport and counts live fallbacks' {
    $st = [pscustomobject]@{
      mode = 'l4'
      fallback_count = 2
      exits = @(
        [pscustomobject]@{ mode = 'l4' },
        [pscustomobject]@{ mode = 'l4' },
        [pscustomobject]@{ mode = 'http2' }
      )
    }
    $s = Get-UsqueTransportSummary -State $st
    $s.Mode | Should Be 'l4'
    $s.L4 | Should Be 2
    $s.Http2 | Should Be 1
    $s.Total | Should Be 3
    $s.LiveFallbacks | Should Be 1
    $s.FallbackCount | Should Be 2
  }

  It 'reports no live fallbacks when the lane itself is http2' {
    $st = [pscustomobject]@{
      mode = 'http2'
      exits = @([pscustomobject]@{ mode = 'http2' })
    }
    $s = Get-UsqueTransportSummary -State $st
    $s.LiveFallbacks | Should Be 0
    $s.FallbackCount | Should Be 0
    $s.Http2 | Should Be 1
  }

  It 'creates and increments the lifetime fallback counter' {
    $st = [pscustomobject]@{ mode = 'l4'; exits = @() }
    (Add-UsqueFallbackCount -State $st) | Should Be $true
    $st.fallback_count | Should Be 1
    (Add-UsqueFallbackCount -State $st -Count 2) | Should Be $true
    $st.fallback_count | Should Be 3
    (Add-UsqueFallbackCount -State $null) | Should Be $false
  }

  It 'prints transport accounting in status' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'transport\s+: \{0\} exits \(l4 \{1\}, http2 \{2\}\)'
    $oc | Should Match 'fallbacks \{3\}, \{4\} total'
  }
}

Describe 'Usque lane hardening' {
  It 'resolves transport as requested then persisted then default' {
    (Resolve-UsqueLaneMode -Requested 'http2' -Persisted 'l4' -Default 'l4') | Should Be 'http2'
    (Resolve-UsqueLaneMode -Requested '' -Persisted 'http2' -Default 'l4') | Should Be 'http2'
    (Resolve-UsqueLaneMode -Requested '' -Persisted '' -Default 'l4') | Should Be 'l4'
    (Resolve-UsqueLaneMode -Requested 'bogus' -Persisted 'bogus' -Default 'l4') | Should Be 'l4'
    (Resolve-UsqueLaneMode -Requested '' -Persisted '' -Default 'bogus') | Should Be 'http2'
  }

  It 'parses a warp trace and rejects a direct route' {
    $ok = ConvertFrom-UsqueTrace -Text "fl=1`nip=2a09:bac5:4faa:137d::1f1:1de`nwarp=on`ncolo=SIN"
    $ok.Ok | Should Be $true
    $ok.Ip | Should Be '2a09:bac5:4faa:137d::1f1:1de'
    (ConvertFrom-UsqueTrace -Text "ip=1.2.3.4`nwarp=off").Ok | Should Be $false
    (ConvertFrom-UsqueTrace -Text '').Ok | Should Be $false
  }

  It 'requires the spawned pid to own the listener' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'OwningProcess -ne \[int\]\$proc\.Id'
  }

  It 'persists the preferred transport and prints it' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'preferred_mode\s+= \$laneMode'
    $oc | Should Match 'NotePropertyName preferred_mode'
    $oc | Should Match 'preferred  :'
  }

  It 'stops with a bounded lock and verifies the kill' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match "usque-stop' -TimeoutSec 30"
    $oc | Should Match 'process\(es\) still alive on port\(s\)'
  }

  It 'batches fleet probes and shares them with a rotation' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'Invoke-UsqueProbeBatch'
    $oc | Should Match '-Probes \$rotateProbes'
  }
}

Describe 'Usque lane cleanup (v1.9.3)' {
  It 'sweeps the old fleet on a fresh rebuild' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match '(?s)if \(\$Fresh\) \{.{0,500}?Stop-UsqueProcesses -Exits @\(\) -Keep @\(\)'
  }

  It 'kills recorded prior exits even when the state says disabled' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Not Match 'if \(\$priorEnabled -and @\(\$priorExits\)\.Count -gt 0\)'
    $oc | Should Match '(?s)# Kill whatever the previous pass left.{0,500}?Stop-UsqueProcesses -Exits \$old -Keep \$keep'
  }

  It 'reports the actual mode mix, not the requested mode' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'Group-Object mode'
    $oc | Should Match '\{0\} x\{1\}'
    $oc | Should Match 'usque lane active: \{0\} exit\(s\) via \{1\}" -f @\(\$healthy\)\.Count, \$modeMix'
  }

  It 'adds healthy exits the gateway list is missing' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'gateway proxy list is missing'
    $oc | Should Match '\$missing = @\(\$wantPorts \| Where-Object \{ \$havePorts -notcontains \$_ \}\)'
    $oc | Should Match 'gateway ready on the refreshed proxy list'
  }

  It 'treats a late child as success when the lane is complete' {
    $sv = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\warp-failover.ps1'))
    $sv | Should Match 'function Test-UsqueLaneComplete'
    $sv | Should Match 'child outlived the 300s bound but the lane is complete'
    $sv | Should Match 'child outlived the 180s bound but the lane is complete'
  }

  It 'still fails the child when the lane is incomplete on timeout' {
    $sv = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\warp-failover.ps1'))
    $sv | Should Match "(?s)child outlived the 300s bound but the lane is complete'.{0,300}?usque auto failed: child exceeded 300s"
    $sv | Should Match "(?s)child outlived the 180s bound but the lane is complete'.{0,300}?usque maintain failed: child exceeded 180s"
  }
}

Describe 'Usque standby pool and pressure rotation (v1.10.0)' {
  It 'picks the oldest valid standby and ignores empty or temp files' {
    $dir = Join-Path $env:TEMP ('oc-standby-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    try {
      Set-Content -LiteralPath (Join-Path $dir 'standby-20260101000000.json') -Value '{"private_key":"k"}' -Encoding ASCII
      Start-Sleep -Milliseconds 30
      Set-Content -LiteralPath (Join-Path $dir 'standby-20260102000000.json') -Value '{"private_key":"k2"}' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $dir 'standby-20260103000000.json') -Value '' -Encoding ASCII
      Set-Content -LiteralPath (Join-Path $dir 'standby-20260104000000.tmp') -Value '{"private_key":"x"}' -Encoding ASCII
      (Split-Path -Leaf (Get-UsqueStandbyConfig -Dir $dir)) | Should Be 'standby-20260101000000.json'
      (Get-UsqueStandbyCount -Dir $dir) | Should Be 2
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
  }

  It 'moves a standby into place and reports it consumed' {
    $dir = Join-Path $env:TEMP ('oc-standby-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $oldDir = $script:UsqueStandbyDir
    try {
      $script:UsqueStandbyDir = $dir
      $src = Join-Path $dir 'standby-20260101000000.json'
      Set-Content -LiteralPath $src -Value '{"private_key":"k"}' -Encoding ASCII
      $dst = Join-Path $dir 'exit-replace-1.json'
      (Move-UsqueStandbyInto -Destination $dst) | Should Be $dst
      (Test-Path -LiteralPath $dst) | Should Be $true
      (Test-Path -LiteralPath $src) | Should Be $false
    } finally {
      $script:UsqueStandbyDir = $oldDir
      Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'refills at most one identity per pass' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'function Invoke-UsqueStandbyRefill'
    $oc | Should Match '(?s)if \(-not \$Force -and \(Get-UsqueStandbyCount -Dir \$dir\) -ge \$Target\) \{ return 0 \}'
    $oc | Should Match 'standby: pre-registered'
    $oc | Should Match 'Invoke-UsqueStandbyRefill \| Out-Null'
  }

  It 'prefers a standby identity on the first replace attempt' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match '(?s)if \(\$attempt -eq 1\) \{\s*\$cfg = Move-UsqueStandbyInto -Destination \$cfgPath'
    $oc | Should Match "source = 'standby'"
    $oc | Should Match 'replace: using a pre-registered standby identity'
  }

  It 'rotates on pressure and records the cooldown' {
    $oc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\oc2api.ps1'))
    $oc | Should Match 'function Test-UsqueUpstreamPressure'
    $oc | Should Match 'pressure: a recent request failed on the anonymous lane'
    $oc | Should Match 'last_pressure_rotate'
    $oc | Should Match 'UsquePressureRotateSeconds'
  }

  It 'detects anonymous pressure only inside the window' {
    $tmp = Join-Path $env:TEMP ('oc-pressure-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldState = $script:UsqueStatePath
    try {
      $script:UsqueStatePath = Join-Path $tmp 'state.json'
      '{"enabled":true,"exits":[]}' | Set-Content -LiteralPath $script:UsqueStatePath -Encoding ASCII
      $log = Join-Path $tmp 'oc2api.log'
      $now = (Get-Date).ToString('o')
      ('{"time":"' + $now + '","status":429,"error":"FreeUsageLimitError"}') | Set-Content -LiteralPath $log -Encoding UTF8
      (Test-UsqueUpstreamPressure -Path $log -WindowSeconds 120) | Should Be $true
      (Test-UsqueUpstreamPressure -Path $log -WindowSeconds 120) | Should Be $false
      ('{"time":"' + $now + '","status":429,"error":"FreeUsageLimitError"}') | Add-Content -LiteralPath $log -Encoding UTF8
      (Test-UsqueUpstreamPressure -Path $log -WindowSeconds 120) | Should Be $true
    } finally {
      $script:UsqueStatePath = $oldState
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'ignores stale and unrelated log lines' {
    $tmp = Join-Path $env:TEMP ('oc-pressure-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldState = $script:UsqueStatePath
    try {
      $script:UsqueStatePath = Join-Path $tmp 'state.json'
      '{"enabled":true,"exits":[]}' | Set-Content -LiteralPath $script:UsqueStatePath -Encoding ASCII
      $log = Join-Path $tmp 'oc2api.log'
      $old = (Get-Date).AddHours(-3).ToString('o')
      ('{"time":"' + $old + '","status":429,"error":"FreeUsageLimitError"}') | Set-Content -LiteralPath $log -Encoding UTF8
      ('{"time":"' + (Get-Date).ToString('o') + '","status":500,"error":"upstream"}' + "`n") | Add-Content -LiteralPath $log -Encoding UTF8
      (Test-UsqueUpstreamPressure -Path $log -WindowSeconds 120) | Should Be $false
    } finally {
      $script:UsqueStatePath = $oldState
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

Describe 'Usque egress block ledger (v1.11.0)' {
  It 'records a change only when the /64 differs' {
    $tmp = Join-Path $env:TEMP ('oc-blocks-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldLog = $script:UsqueBlockLog
    try {
      $script:UsqueBlockLog = Join-Path $tmp 'blocks.jsonl'
      Add-UsqueBlockChange -Port 41100 -OldIp '2a09:bac1:5ac0:8::1:1' -NewIp '2a09:bac1:5ae0:8::2:2' -Reason 'test'
      Add-UsqueBlockChange -Port 41100 -OldIp '2a09:bac1:5ae0:8::2:2' -NewIp '2a09:bac1:5ae0:8::2:9' -Reason 'test'
      Add-UsqueBlockChange -Port 41101 -OldIp '' -NewIp '2a09:bac5:4fa5:16d2::246:82' -Reason 'test'
      $rows = @(Get-Content -LiteralPath $script:UsqueBlockLog)
      $rows.Count | Should Be 2
      ($rows[0] | ConvertFrom-Json).new_subnet | Should Be '2a09:bac1:5ae0:8'
      ($rows[1] | ConvertFrom-Json).old_subnet | Should BeNullOrEmpty
    } finally {
      $script:UsqueBlockLog = $oldLog
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'maps state exits to block rows with provenance' {
    $state = [pscustomobject]@{ exits = @(
        [pscustomobject]@{ port = 41100; pid = 11; ip = '2a09:bac1:5ae0:8::1:1'; replaced_at = 100; source = 'standby' },
        [pscustomobject]@{ port = 41101; pid = 12; ip = '' }
      ) }
    $rows = @(Get-UsqueBlockRows -State $state)
    $rows.Count | Should Be 1
    $rows[0].Subnet | Should Be '2a09:bac1:5ae0:8'
    $rows[0].Source | Should Be 'standby'
    $rows[0].ReplacedAt | Should Be 100
  }

  It 'wires the command, the status line, and the change hooks' {
    # Resolve the engine from the loaded function so the assertion works both
    # in-place and under the gate hook's relocated copy.
    $engine = (Get-Command Show-UsqueBlocks).ScriptBlock.File
    if (-not $engine -or -not (Test-Path -LiteralPath $engine)) { $engine = Join-Path $root 'oc2api.ps1' }
    $oc = Get-Content -LiteralPath $engine -Raw
    $oc | Should Match "'usque-blocks' \{"
    $oc | Should Match 'Show-UsqueBlocks -Watch:\$watch'
    $oc | Should Match 'blocks     : \{0\} distinct /64'
    $oc | Should Match 'usque-block-changes\.jsonl'
    $oc | Should Match '-Reason ''replace'''
    $oc | Should Match '-Reason ''refresh'''
    $oc | Should Match '-Reason ''revive'''
    $oc | Should Match "\-Source 'refresh' \-Reason 'refresh'"
    $oc | Should Match "\-Source 'revive' \-Reason 'revive'"
    $oc | Should Match 'Get-Content -LiteralPath \$script:UsqueBlockLog -Tail 1'
  }
  It 'returns true only when the ledger records a new block' {
    $tmp = Join-Path $env:TEMP ('oc-block-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $oldLog = $script:UsqueBlockLog
    try {
      $script:UsqueBlockLog = Join-Path $tmp 'ledger.jsonl'
      (Add-UsqueBlockChange -Port 1 -OldIp '2a09:bac1:5ac0:8::1:1' -NewIp '2a09:bac1:5ae0:8::2:2' -Reason 'test') | Should Be $true
      (Add-UsqueBlockChange -Port 1 -OldIp '2a09:bac1:5ae0:8::2:2' -NewIp '2a09:bac1:5ae0:8::2:9' -Reason 'test') | Should Be $false
      @(Get-Content -LiteralPath $script:UsqueBlockLog).Count | Should Be 1
    } finally {
      $script:UsqueBlockLog = $oldLog
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

Describe 'Our Free Model sidecar' {
  It 'treats a closed port as not ready' {
    (Test-OfmReady -Port 55991) | Should Be $false
  }
  It 'never mistakes a non-cli.mjs process for the service' {
    (Test-OfmProcess 0) | Should Be $false
    (Test-OfmProcess $PID) | Should Be $false
  }
  It 'requires the standalone service identity and advertises all three commands' {
    (Get-Command Test-OfmReady -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    (Get-Command Start-OfmService -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    (Get-Command Stop-OfmService -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    (Get-Command Show-OfmStatus -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    (Get-Command Test-OfmReady).Definition | Should Match 'our-free-model-standalone'
  }
  It 'starts the shared launcher with the panel defaults' {
    $script:OfmLauncher | Should Match 'Start-Our-Free-Model\.ps1'
    $script:OfmPort | Should Be 18900
    $def = (Get-Command Start-OfmService).Definition
    $def.Contains("'-Port', [string]`$script:OfmPort") | Should Be $true
    $def.Contains("'-DataDir', ") | Should Be $true
  }
  It 'refuses to kill a port owner that is not the service' {
    (Get-Command Stop-OfmService).Definition | Should Match 'refusing to kill it'
    (Get-Command Test-OfmProcess).Definition.Contains('cli\.mjs') | Should Be $true
  }
  It 'wires an off-by-default GUI toggle that streams logs' {
    $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
    if (Test-Path -LiteralPath $guiPath) {
      $gui = Get-Content -LiteralPath $guiPath -Raw
      $gui | Should Match "New-Btn 'Our Free Model' 224 510 170 32"
      $gui | Should Match '\$script:OfmOn = Get-OfmOn'
      $gui | Should Match 'Update-OfmToggle'
      $gui | Should Match "Run-Mgr @\('ofm-start'\)"
      $gui | Should Match "Run-Mgr @\('ofm-stop'\)"
    } else {
      (Get-Command Start-OfmService -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    }
  }
}

Describe 'Usque rotation drain (v1.11.7)' {
  It 'detects an exit that is still serving a stream' {
    (Get-Command Test-UsqueExitBusy -ErrorAction SilentlyContinue) | Should Not BeNullOrEmpty
    $def = (Get-Command Test-UsqueExitBusy).Definition
    $def.Contains('-State Established') | Should Be $true
    $def.Contains('-LocalPort $Port') | Should Be $true
  }
  It 'skips busy exits when choosing a rotation target' {
    $oc = Get-Content -LiteralPath (Get-Command Test-UsqueExitBusy).ScriptBlock.File -Raw
    $oc.Contains('$busyPorts = @($st.exits | Where-Object { Test-UsqueExitBusy -Port ([int]$_.port) }') | Should Be $true
    $oc.Contains('$rotatePool = @($eligible | Where-Object { $busyPorts -notcontains [int]$_.port })') | Should Be $true
  }
  It 'defers a replace before spending a registration' {
    $def = (Get-Command Invoke-UsqueExitReplace).Definition
    $def.Contains('[switch]$DeferIfBusy') | Should Be $true
    $def.Contains('Test-UsqueExitBusy -Port $port') | Should Be $true
  }
  It 'passes the defer flag on both rotation paths' {
    $oc = Get-Content -LiteralPath (Get-Command Test-UsqueExitBusy).ScriptBlock.File -Raw
    ([regex]::Matches($oc, '-Probes \$(rotateProbes|pressureProbes) -DeferIfBusy')).Count | Should Be 2
  }
}

Describe 'Usque rotation liveness (v1.11.22)' {
  $script:oc = Get-Content -LiteralPath (Get-Command Test-UsqueExitBusy).ScriptBlock.File -Raw

  It 'treats only recent connections as busy' {
    $script:oc | Should Match 'function Test-UsqueExitBusy \{\s*param\(\[int\]\$Port, \[int\]\$IdleMinutes = 20\)'
    $script:oc | Should Match '\$c\.CreationTime -gt \$cut'
  }

  It 'caps busy deferrals and forces a rotation' {
    $script:oc | Should Match 'rotation_deferred'
    $script:oc | Should Match 'all due exits busy for \{0\} pass\(es\); rotating anyway'
  }

  It 'does not let busy exits block pressure rotation' {
    $script:oc | Should Match '\$pool = @\(\$st\.exits \| Where-Object \{ \$replacedPorts -notcontains \[int\]\$_\.port \}\)'
    $pressureBlock = ([regex]::Match($script:oc, '(?s)\$pool = @\(\$st\.exits.*?\$rotated = Invoke-UsqueExitReplace')).Value
    $pressureBlock.Contains('$busyPorts') | Should Be $false
  }

  It 'ships an in-place refresh command' {
    $script:oc | Should Match 'function Invoke-UsqueRefresh'
    $script:oc | Should Match "'usque-refresh' \{"
    $script:oc | Should Match 'usque refresh: \{0\} fresh, \{1\} unchanged'
    $script:oc | Should Match 'usque-refresh \[count\]'
  }
}
Describe 'Usque distinct /64 admission (v1.11.23)' {
  It 'reduces an IPv6 address to its /64' {
    Get-UsqueSubnet64 '2a09:bac5:4faa:16c8::245:62' | Should Be '2a09:bac5:4faa:16c8'
  }
  It 'leaves a short or non-IPv6 value unchanged' {
    Get-UsqueSubnet64 '10.0.0.1' | Should Be '10.0.0.1'
  }
  It 'returns empty for empty input' {
    Get-UsqueSubnet64 '' | Should Be ''
  }
  It 'reports a shared /64 as taken' {
    $exits = @([pscustomobject]@{ ip = '2a09:bac5:4faa:16c8::245:62' })
    Test-UsqueSubnetTaken -Ip '2a09:bac5:4faa:16c8::245:99' -Exits $exits | Should Be $true
  }
  It 'accepts a distinct /64' {
    $exits = @([pscustomobject]@{ ip = '2a09:bac5:4faa:16c8::245:62' })
    Test-UsqueSubnetTaken -Ip '2a09:bac5:4fab:16c8::245:e7' -Exits $exits | Should Be $false
  }
  It 'does not treat an empty or ip-less exit as a collision' {
    $exits = @([pscustomobject]@{ ip = '' }, [pscustomobject]@{ port = 41101 })
    Test-UsqueSubnetTaken -Ip '2a09:bac5:4faa:16c8::1' -Exits $exits | Should Be $false
  }
  It 'drops duplicate-/64 exits during a build' {
    $ocAdm = Get-Content -LiteralPath (Get-Command Test-UsqueSubnetTaken).ScriptBlock.File -Raw
    $ocAdm | Should Match 'Test-UsqueSubnetTaken -Ip \(\[string\]\$e\.ip\) -Exits \$healthy'
    $ocAdm | Should Match 'duplicate /64 .* - dropping'
  }
}

Describe 'Atomic BOM+CRLF gateway config write' {
  It 'preserves the BOM and writes CRLF only' {
    $p = Join-Path $TestDrive 'config.json'
    [IO.File]::WriteAllText($p, "{`r`n  `"proxies`": [`"old`"],`r`n  `"other`": 1`r`n}`r`n", (New-Object System.Text.UTF8Encoding($true)))
    $obj = [pscustomobject]@{ proxies = @('socks5://127.0.0.1:41100'); other = 1 }
    Write-GatewayConfig -ConfigPath $p -ConfigObject $obj
    $bytes = [IO.File]::ReadAllBytes($p)
    ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should Be $true
    $raw = [IO.File]::ReadAllText($p)
    ([regex]::Matches($raw, "(?<!`r)`n")).Count | Should Be 0
    ($raw.EndsWith("`r`n")) | Should Be $true
    $parsed = $raw | ConvertFrom-Json
    $parsed.proxies[0] | Should Be 'socks5://127.0.0.1:41100'
    $parsed.other | Should Be 1
  }
}

Describe 'Usque per-exit rotation + registration pacing (v1.12.1)' {
  It 'reads the newest per-exit refresh stamp' {
    (Get-UsqueExitRefreshAt ([pscustomobject]@{ replaced_at = 500; created_at = 100 })) | Should Be 500
    (Get-UsqueExitRefreshAt ([pscustomobject]@{ created_at = 100 })) | Should Be 100
    (Get-UsqueExitRefreshAt ([pscustomobject]@{ port = 41100 })) | Should Be 0
  }
  It 'derives a per-exit tick from the period and exit count' {
    $st = [pscustomobject]@{ rotate_minutes = 15; exits = @(1..8 | ForEach-Object { [pscustomobject]@{ port = 41100 + $_ } }) }
    (Get-UsqueRotationTickSeconds -State $st) | Should Be 113
  }
  It 'floors the tick at 60 s and disables on a zero period' {
    $big = [pscustomobject]@{ rotate_minutes = 15; exits = @(1..40 | ForEach-Object { [pscustomobject]@{ port = $_ } }) }
    (Get-UsqueRotationTickSeconds -State $big) | Should Be 60
    (Get-UsqueRotationTickSeconds -State ([pscustomobject]@{ rotate_minutes = 0; exits = @() })) | Should Be 0
  }
  It 'selects only exits past their own refresh period, oldest first' {
    $st = [pscustomobject]@{ rotate_minutes = 15; exits = @(
      [pscustomobject]@{ port = 41100; replaced_at = 100000 },
      [pscustomobject]@{ port = 41101; created_at = 100000 - 1200 },
      [pscustomobject]@{ port = 41102; replaced_at = 100000 - 2000 }
    ) }
    $due = @(Get-UsqueRotationDueExits -State $st -Now 100000 -RotateMinutes 15)
    @($due).Count | Should Be 2
    $due[0].port | Should Be 41102
    $due[1].port | Should Be 41101
  }
  It 'reports nothing due for a freshly built fleet' {
    $st = [pscustomobject]@{ rotate_minutes = 15; exits = @([pscustomobject]@{ port = 41100; created_at = 100000 }) }
    @(Get-UsqueRotationDueExits -State $st -Now 100000 -RotateMinutes 15).Count | Should Be 0
  }
  It 'drives maintenance from due exits and tick spacing' {
    $ocRot = Get-Content -LiteralPath (Get-Command Get-UsqueRotationDueExits).ScriptBlock.File -Raw
    $ocRot | Should Match 'Get-UsqueRotationDueExits -State \$st'
    $ocRot | Should Match 'Get-UsqueRotationTickSeconds -State \$st'
  }
  It 'paces registrations and opens a breaker instead of bursting' {
    $ocReg = Get-Content -LiteralPath (Get-Command Register-UsqueExit).ScriptBlock.File -Raw
    $ocReg | Should Match 'UsqueRegisterSpacingSec'
    $ocReg | Should Match 'registration circuit open'
    $ocReg | Should Match 'Add-UsqueAttemptRecord'
  }
  It 'writes one JSON line per attempt' {
    $p = Join-Path $TestDrive 'attempts.jsonl'
    $script:UsqueAttemptLog = $p
    Add-UsqueAttemptRecord -Op 'register' -Label 'exit1' -Ok $true -Mode 'l4'
    $line = (Get-Content -LiteralPath $p -Raw).Trim()
    $rec = $line | ConvertFrom-Json
    $rec.op | Should Be 'register'
    $rec.label | Should Be 'exit1'
    $rec.ok | Should Be $true
  }
}

Describe 'Usque IPv6 egress probe (v1.12.2)' {
  It 'probes the per-device IPv6 trace first' {
    $ocProbe = Get-Content -LiteralPath (Get-Command Test-UsqueExit).ScriptBlock.File -Raw
    $ocProbe | Should Match '2606:4700:4700::1111'
  }
  It 'falls back to the IPv4 trace when IPv6 is unavailable' {
    $ocProbe = Get-Content -LiteralPath (Get-Command Test-UsqueExit).ScriptBlock.File -Raw
    $ocProbe | Should Match 'www\.cloudflare\.com/cdn-cgi/trace'
  }
  It 'uses IPv6 in the parallel batch and retries failures singly' {
    $ocBatch = Get-Content -LiteralPath (Get-Command Invoke-UsqueProbeBatch).ScriptBlock.File -Raw
    $ocBatch | Should Match '2606:4700:4700::1111'
    $ocBatch | Should Match 'Test-UsqueExit -Port'
  }
}

Describe 'Usque append-at-tail refill (v1.12.3)' {
  It 'appends a new exit instead of only recycling a port' {
    $ocAdd = Get-Content -LiteralPath (Get-Command Add-UsqueExit).ScriptBlock.File -Raw
    $ocAdd | Should Match 'function Add-UsqueExit'
    $ocAdd | Should Match 'Get-UsquePort -Used \$usedPorts'
    $ocAdd | Should Match 'Start-UsqueExitVerified'
    $ocAdd | Should Match '\$st\.exits = @\(\$exits\) \+ @\(\$exitObj\)'
  }
  It 'refuses to append past the fleet ceiling' {
    $ocAdd = Get-Content -LiteralPath (Get-Command Add-UsqueExit).ScriptBlock.File -Raw
    $ocAdd | Should Match 'UsqueMaxExits'
    $ocAdd | Should Match 'fleet already at the'
  }
  It 'retries until the appended /64 differs from every sibling' {
    $ocAdd = Get-Content -LiteralPath (Get-Command Add-UsqueExit).ScriptBlock.File -Raw
    $ocAdd | Should Match '\$others -notcontains \[string\]\$r\.Subnet'
    $ocAdd | Should Match 'collides with a sibling; retrying'
  }
  It 'reloads the gateway so the appended port is actually used' {
    $ocAdd = Get-Content -LiteralPath (Get-Command Add-UsqueExit).ScriptBlock.File -Raw
    $ocAdd | Should Match 'Set-GatewayUsqueProxies'
    $ocAdd | Should Match 'Stop-Gateway'
    $ocAdd | Should Match 'Start-Gateway'
  }
  It 'measures the shortfall in distinct /64s, not live processes' {
    $ocRefill = Get-Content -LiteralPath (Get-Command Invoke-UsqueAppendRefill).ScriptBlock.File -Raw
    $ocRefill | Should Match 'Get-UsqueDistinctSubnets'
    $ocRefill | Should Match '\$short = \$Target - \$subnets\.Count'
    $ocDistinct = Get-Content -LiteralPath (Get-Command Get-UsqueDistinctSubnets).ScriptBlock.File -Raw
    $ocDistinct | Should Match 'Get-UsqueSubnet64'
    $ocDistinct | Should Match '\$out -notcontains \$subnet'
  }
  It 'retires a duplicate /64 only after a distinct replacement is up' {
    $ocRefill = Get-Content -LiteralPath (Get-Command Invoke-UsqueAppendRefill).ScriptBlock.File -Raw
    $ocRefill | Should Match 'if \(\$added -gt 0\) \{ Remove-UsqueDuplicateExits'
    $ocDup = Get-Content -LiteralPath (Get-Command Remove-UsqueDuplicateExits).ScriptBlock.File -Raw
    $ocDup | Should Match 'Get-UsqueExitRefreshAt -Exit \$_'
    $ocDup | Should Match 'Stop-UsqueProcesses'
  }
  It 'runs the refill from maintenance and exposes usque-append' {
    $ocMaint = Get-Content -LiteralPath (Get-Command Invoke-UsqueMaintain).ScriptBlock.File -Raw
    $ocMaint | Should Match 'Invoke-UsqueAppendRefill -NoLock'
    $ocMaint | Should Match 'append: refill failed'
  }
  It 'records the target count when the lane is built' {
    $ocPool = Get-Content -LiteralPath (Get-Command Start-UsquePool).ScriptBlock.File -Raw
    $ocPool | Should Match 'target_count\s+= \$Count'
  }
}

Describe 'Usque unhealthy exit handling (v1.12.4)' {
  It 'clears the healthy flag when a live exit stops answering' {
    $ocMaint = Get-Content -LiteralPath (Get-Command Invoke-UsqueMaintain).ScriptBlock.File -Raw
    $ocMaint | Should Match '\$e\.healthy = \$false'
    $ocMaint | Should Match '\$refreshed = \$true'
  }
  It 'recycles a wedged listener instead of skipping it' {
    $ocMaint = Get-Content -LiteralPath (Get-Command Invoke-UsqueMaintain).ScriptBlock.File -Raw
    $ocMaint | Should Match '\$alive = Test-UsqueExitAlive -Exit \$e'
    $ocMaint | Should Match 'answers nothing; recycling it'
    $ocMaint | Should Match 'if \(\$alive -and \$e\.healthy -ne \$false\) \{ continue \}'
  }
}

Describe 'Usque hard kill and gateway proxy verification (v1.12.5)' {
  It 'falls back to PROCESS_TERMINATE when Stop-Process is denied' {
    $oc = Get-Content -LiteralPath (Get-Command Stop-ProcessHard).ScriptBlock.File -Raw
    $oc | Should Match 'function Stop-ProcessHard'
    $oc | Should Match 'OpenProcess\(0x0001, false, pid\)'
    $oc | Should Match 'TerminateProcess\(h, 1\)'
    $oc | Should Match 'Stop-Process -Id \$ProcessId -Force -ErrorAction Stop'
  }
  It 'routes the gateway and stray sweeps through the hard kill' {
    $oc = Get-Content -LiteralPath (Get-Command Stop-Gateway).ScriptBlock.File -Raw
    $oc | Should Match 'if \(Stop-ProcessHard -ProcessId \(\[int\]\$t\.Id\)\) \{ continue \}'
    $ocSweep = Get-Content -LiteralPath (Get-Command Stop-UsqueProcesses).ScriptBlock.File -Raw
    $ocSweep | Should Match 'Stop-ProcessHard -ProcessId \(\[int\]\$_\.Id\)'
  }
  It 'verifies the gateway serves the expanded proxy count before claiming success' {
    $oc = Get-Content -LiteralPath (Get-Command Restart-GatewayForProxies).ScriptBlock.File -Raw
    $oc | Should Match 'if \(-not \(Stop-Gateway\)\) \{ return \$false \}'
    $oc | Should Match 'if \(\$total -ge \$Wanted\) \{ return \$true \}'
    $oc | Should Match 'a stale process may still hold port 8080'
  }
  It 'appends and refreshes proxies through the hot-reload path' {
    $ocAppend = Get-Content -LiteralPath (Get-Command Add-UsqueExit).ScriptBlock.File -Raw
    # Scope to the function body: a restart in Add-UsqueExit truncates in-flight
    # streams, so the append must adopt the list via the verified hot reload.
    $body = [regex]::Match($ocAppend, '(?s)function Add-UsqueExit \{.*?\n\}').Value
    $body.Length | Should BeGreaterThan 200
    $body | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$lines\)'
    $body | Should Not Match 'Restart-GatewayForProxies'
    $body | Should Not Match 'Stop-Gateway \| Out-Null'
    $ocMaint = Get-Content -LiteralPath (Get-Command Invoke-UsqueMaintain).ScriptBlock.File -Raw
    $ocMaint | Should Match 'Apply-GatewayProxies -ProxyLines'
  }
  It 'retires duplicates and stops the lane through the hot-reload path' {
    $ocDedupe = Get-Content -LiteralPath (Get-Command Remove-UsqueDuplicateExits).ScriptBlock.File -Raw
    $dedupeBody = [regex]::Match($ocDedupe, '(?s)function Remove-UsqueDuplicateExits \{.*?\n\}').Value
    $dedupeBody.Length | Should BeGreaterThan 200
    $dedupeBody | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$lines\)'
    $ocStop = Get-Content -LiteralPath (Get-Command Stop-UsquePool).ScriptBlock.File -Raw
    $stopBody = [regex]::Match($ocStop, '(?s)function Stop-UsquePool \{.*?\n\}').Value
    $stopBody.Length | Should BeGreaterThan 200
    $stopBody | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$state\.prev\.proxies\)'
    $stopBody | Should Match 'Restart-GatewayForProxies -Wanted \$wanted'
    $stopBody | Should Match 'gateway did not come back on the restored proxy list'
  }
  It 'builds the pool through the hot-reload path' {
    $ocPool = Get-Content -LiteralPath (Get-Command Start-UsquePool).ScriptBlock.File -Raw
    $poolBody = [regex]::Match($ocPool, '(?s)function Start-UsquePool \{.*?\n\}').Value
    $poolBody.Length | Should BeGreaterThan 200
    $poolBody | Should Match 'Apply-GatewayProxies -ProxyLines @\(\$proxyLines\)'
    $poolBody | Should Match "gateway did not adopt the usque proxies"
  }
}

# --- honesty + breaker regressions -------------------------------------------
# These assert real behavior. Each one failed before its fix landed.

Describe 'Get-RoutedQuietSeconds' {
  It 'does not claim a day of quiet when a routed request fell outside the tail window' {
    $saved = $logFile
    try {
      $f = Join-Path $TestDrive 'quiet-window.log'
      $stamp = (Get-Date).ToUniversalTime().ToString('o')
      $lines = New-Object System.Collections.Generic.List[string]
      [void]$lines.Add(('{{"time":"{0}","event":"request_routed"}}' -f $stamp))
      for ($i = 0; $i -lt 450; $i++) { [void]$lines.Add(('{{"time":"{0}","event":"other"}}' -f $stamp)) }
      [IO.File]::WriteAllLines($f, $lines)
      $logFile = $f
      $q = Get-RoutedQuietSeconds
      $q | Should BeLessThan 60
    } finally { $logFile = $saved }
  }
  It 'still reports a day of quiet when no log exists at all' {
    $saved = $logFile
    try { $logFile = (Join-Path $TestDrive 'no-such.log'); Get-RoutedQuietSeconds | Should Be 86400 }
    finally { $logFile = $saved }
  }
}

Describe 'Set-RouterPid' {
  It 'publishes the pid to both the canonical path and the watchdog gate path' {
    $savedNew = $routerPidFile
    $savedOld = $routerLegacyPidFile
    try {
      $newP = Join-Path $TestDrive 'router\router.pid'
      $oldP = Join-Path $TestDrive 'oc-router.pid'
      $script:routerPidFile = $newP
      $script:routerLegacyPidFile = $oldP
      Set-RouterPid 4242
      (Get-Content -LiteralPath $newP -Raw).Trim() | Should Be '4242'
      (Get-Content -LiteralPath $oldP -Raw).Trim() | Should Be '4242'
    } finally { $script:routerPidFile = $savedNew; $script:routerLegacyPidFile = $savedOld }
  }
}

Describe 'Get-ProxyFixupBreaker' {
  BeforeEach {
    $wf = Join-Path $script:repoRoot 'warp-failover.ps1'
    if (-not (Test-Path -LiteralPath $wf)) { throw "missing $wf" }
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($wf, [ref]$tok, [ref]$err)
    if ($err.Count) { throw ('warp-failover.ps1 parse error: ' + $err[0].Message) }
    $def = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-ProxyFixupBreaker' }, $true) | Select-Object -First 1
    if (-not $def) { throw 'Get-ProxyFixupBreaker is missing from warp-failover.ps1' }
    . ([scriptblock]::Create($def.Extent.Text))
  }
  It 'trips after three rotations inside the hour' {
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $a = $now - 100; $b = $now - 200; $c = $now - 300
    Get-ProxyFixupBreaker -AttemptTimes @($a, $b, $c) -Now $now | Should Be $true
  }
  It 'does not trip when every rotation is older than the hour' {
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $a = $now - 4000; $b = $now - 5000; $c = $now - 6000
    Get-ProxyFixupBreaker -AttemptTimes @($a, $b, $c) -Now $now | Should Be $false
  }
  It 'does not trip below the cap' {
    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $a = $now - 100; $b = $now - 200
    Get-ProxyFixupBreaker -AttemptTimes @($a, $b) -Now $now | Should Be $false
  }
}

Describe 'Resolve-RouterPidFile' {
  BeforeEach {
    $wf = Join-Path $script:repoRoot 'tools\router-watch.ps1'
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($wf, [ref]$tok, [ref]$err)
    if ($err.Count) { throw ('router-watch.ps1 parse error: ' + $err[0].Message) }
    $def = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resolve-RouterPidFile' }, $true) | Select-Object -First 1
    if (-not $def) { throw 'Resolve-RouterPidFile is missing from router-watch.ps1' }
    . ([scriptblock]::Create($def.Extent.Text))
  }
  It 'falls back to the canonical pid file when the legacy gate is missing' {
    $dir = Join-Path $TestDrive 'canon'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $canon = Join-Path $dir 'router.pid'
    Set-Content -LiteralPath $canon -Value '9'
    $PidFile = Join-Path $TestDrive 'gone.pid'
    $CanonicalPidFile = $canon
    Resolve-RouterPidFile | Should Be $canon
  }
  It 'prefers the legacy pid file when both exist' {
    $legacy = Join-Path $TestDrive 'legacy.pid'
    $canon = Join-Path $TestDrive 'canon2.pid'
    Set-Content -LiteralPath $legacy -Value '1'
    Set-Content -LiteralPath $canon -Value '2'
    $PidFile = $legacy
    $CanonicalPidFile = $canon
    Resolve-RouterPidFile | Should Be $legacy
  }
}

Describe 'state informational rows' {
  It 'marks panel-owned rows informational when the panel is absent' {
    $s = Get-StateSnapshot -Signals @{}
    $rows = @($s.machines | Where-Object { $_.informational })
    $rows.Count | Should BeGreaterThan 0
    (@($rows | Where-Object { $_.state -ne 'unknown' })).Count | Should Be 0
  }
  It 'leaves engine-owned rows authoritative' {
    $s = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true }
    $s.machines[0].state | Should Be 'ready'
    $s.machines[0].informational | Should Be $false
  }
  It 'exposes an informational count on the snapshot' {
    $s = Get-StateSnapshot -Signals @{}
    $s.informational | Should BeGreaterThan 0
  }
}

Describe 'state transition history' {
  BeforeEach {
    $script:StateHistoryPath = Join-Path $TestDrive 'state-transitions.jsonl'
  }
  It 'records a transition only when a machine state actually changes' {
    $a = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true }
    Save-StateTransitions -Snapshot $a
    Save-StateTransitions -Snapshot $a
    $b = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $false; HealthReachable = $true }
    Save-StateTransitions -Snapshot $b
    $h = @(Get-StateTransitions -Limit 50)
    $gw = @($h | Where-Object { $_.name -eq 'gateway' })
    $gw.Count | Should Be 2
    $gw[0].to | Should Be 'ready'
    $gw[1].from | Should Be 'ready'
    $gw[1].to | Should Be 'draining'
  }
  It 'trims the log to the requested line budget' {
    $line = '{"ts":1,"name":"gateway","from":"a","to":"b"}'
    1..12 | ForEach-Object { Add-Content -LiteralPath $script:StateHistoryPath -Value $line }
    $a = Get-StateSnapshot -Signals @{ Pid = 1; Ready = $true; HealthReachable = $true }
    Save-StateTransitions -Snapshot $a -MaxLines 5
    @(Get-Content -LiteralPath $script:StateHistoryPath).Count | Should BeLessThan 6
  }
}

Describe 'Get-LastCompletionStamp' {
  It 'returns the newest minute that actually recorded a success' {
    $f = Join-Path $TestDrive 'message-ledger.jsonl'
    $rows = @(
      '{"minute":"2026-11-18T09:59:00Z","total":4,"success":1,"errors":3}',
      '{"minute":"2026-11-18T10:00:00Z","total":6,"success":0,"errors":6}',
      '{"minute":"2026-11-18T10:01:00Z","total":5,"success":2,"errors":3}'
    )
    [IO.File]::WriteAllLines($f, $rows)
    $now = ([DateTimeOffset]::Parse('2026-11-18T10:05:00Z')).ToUnixTimeSeconds()
    $s = Get-LastCompletionStamp -Path $f -Now $now
    $s.at | Should Match '10:01:00'
    $s.ageSec | Should Be 240
    $s.stale | Should Be $false
  }
  It 'returns null when the ledger has no successes at all' {
    $f = Join-Path $TestDrive 'no-success-ledger.jsonl'
    [IO.File]::WriteAllLines($f, @('{"minute":"2026-11-18T10:00:00Z","total":6,"success":0,"errors":6}'))
    Get-LastCompletionStamp -Path $f -Now 1794970800 | Should Be $null
  }
  It 'returns null when no ledger exists' {
    Get-LastCompletionStamp -Path (Join-Path $TestDrive 'missing-ledger.jsonl') | Should Be $null
  }
}

Describe 'Rotate-Backups' {
  BeforeEach {
    $dir = Join-Path $TestDrive 'backups'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    for ($i = 0; $i -lt 8; $i++) {
      $p = Join-Path $dir ("f$i.bak")
      Set-Content -LiteralPath $p -Value 'x'
      (Get-Item -LiteralPath $p).LastWriteTime = (Get-Date).AddMinutes($i - 8)
    }
    $script:BackupTestDir = $dir
  }
  It 'reports a dry run without deleting anything' {
    $n = Rotate-Backups -Path $script:BackupTestDir -Keep 3 -DryRun
    $n | Should Be 5
    @(Get-ChildItem -LiteralPath $script:BackupTestDir -File).Count | Should Be 8
  }
  It 'keeps only the newest files' {
    $n = Rotate-Backups -Path $script:BackupTestDir -Keep 3
    $n | Should Be 5
    $names = @(Get-ChildItem -LiteralPath $script:BackupTestDir -File | ForEach-Object { $_.Name })
    $names -contains 'f7.bak' | Should Be $true
    $names -contains 'f0.bak' | Should Be $false
  }
}

Describe 'Tier 1 hardening' {
  It 'wgcf-cleanup dispatch honors the Wgcf-Cleanup return code' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "(?m)^\s*'wgcf-cleanup'\s*\{(?s).*?^\s*\}").Value
    $block | Should Match 'if \(Wgcf-Cleanup\)'
    $block | Should Match 'exit 1'
  }
  It 'router PID is published only inside the health-answered branch' {
    $fn = (Get-Command Start-ModelRouter).ScriptBlock.ToString()
    $loopAt = $fn.IndexOf('while ($sw.Elapsed')
    $pidAt = $fn.IndexOf('Set-RouterPid')
    # The old bug wrote the PID immediately after spawn (before the health
    # loop). It must now be inside the wait loop, gated on Get-RouterStats
    # answering. Early write lets two starters both pass "already running"
    # and leaves a dead PID when the loser fails to bind.
    $pidAt | Should BeGreaterThan $loopAt
    $fn.Substring($pidAt - 400, 400) | Should Match 'Get-RouterStats'
  }
  It 'model-router wrapper publishes its PID only after the health answer' {
    $m = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\model-router.ps1') -Raw
    $all = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\model-router.ps1')
    $startAt = @($all | Select-String '\$proc = \[System\.Diagnostics\.Process\]::Start' | Select-Object -Last 1)[0].LineNumber
    $seg = (@($all | Select-Object -Skip ($startAt - 1) -First 25)) -join "`n"
    $pidAt = $seg.IndexOf('Set-Content -LiteralPath $pidFile')
    $healthAt = $seg.IndexOf('Get-RouterHealth')
    $pidAt | Should BeGreaterThan $healthAt
  }
  It 'zen-inventory passes the key through a curl config file, not argv' {
    $z = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\zen-inventory.ps1') -Raw
    @([regex]::Matches($z, 'Authorization: Bearer \$\(')).Count | Should Be 0
    $z | Should Match '-K '
  }
  It 'zen-inventory does not persist raw upstream response detail' {
    $z = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\zen-inventory.ps1') -Raw
    $z | Should Not Match 'detail\s*='
  }
}

Describe 'Tier 2 hardening' {
  It 'Apply-GatewayProxies reloads config after restoring the snapshot' {
    $fn = (Get-Command Apply-GatewayProxies).ScriptBlock.ToString()
    $restoreAt = $fn.IndexOf('Restore-GatewayProxies')
    $reloadAfter = $fn.IndexOf('Invoke-GatewayConfigReload', $restoreAt)
    $restoreAt | Should BeGreaterThan -1
    $reloadAfter | Should BeGreaterThan $restoreAt
  }
  It 'queue proxy has a bounded upstream timeout' {
    $q = Get-Content -LiteralPath (Join-Path $script:repoRoot 'queue-proxy.mjs') -Raw
    $q | Should Match 'UPSTREAM_TIMEOUT_MS'
    $q | Should Match 'AbortSignal\.timeout|setTimeout\([^\n]*abort'
  }
  It 'panel surfaces the last completion stamp with a stale flag' {
    $g = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-gui.ps1') -Raw
    $g | Should Match 'last \{0\}m ago'
    $g | Should Match 'STALE'
    $g | Should Match 'Get-LastCompletionAge'
  }
  It 'completion stamp reports the newest success minute age' {
    $f = Join-Path $TestDrive 'comp-ledger.jsonl'
    $stamp = [DateTimeOffset]::UtcNow.AddMinutes(-5).ToString('o')
    $line = '{"minute":"' + $stamp + '","total":4,"success":2,"errors":2}'
    [IO.File]::WriteAllText($f, $line + "`n")
    $s = Get-LastCompletionStamp -Path $f
    $s.ageSec | Should BeGreaterThan 0
    $s.ageSec | Should BeLessThan 600
  }
}

Describe 'warp-force manual rotation' {
  It 'Reset-WarpBlock accepts Force and skips the clean-block short circuit when forced' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Reset-WarpBlock \{(?s).*?\n\}').Value
    $fn.Contains('[switch]$Force') | Should Be $true
    $fn.Contains("if (`$probe.Code -eq '200' -and -not `$Force)") | Should Be $true
    $fn.Contains('current block is already clean') | Should Be $true
  }
  It 'Reset-WarpBlock holds the tunnel lock around its rotation loop' {
    $fn = [regex]::Match((Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw), 'function Reset-WarpBlock \{(?s).*?\n\}').Value
    $fn.Contains('Enter-WgcfTunnelLock') | Should Be $true
    $fn.Contains('Exit-WgcfTunnelLock') | Should Be $true
    $enter = $fn.IndexOf('Enter-WgcfTunnelLock')
    $loop = $fn.IndexOf('for ($i = 1')
    $enter | Should BeLessThan $loop
  }
  It 'warp-force dispatch forces rotation and is guarded by the usque ownership list' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "'warp-force' \{(?s).*?\n  \}").Value
    $block | Should Match 'Reset-WarpBlock -Model \$m -MaxCycles \$n -Force'
    $block | Should Match 'MaxCycles'
    $oc | Should Match '\$usqueOwnedCmds = @\([^\n]*''warp-force'''
  }
}

Describe 'council and sift use warp models only' {
  It 'normalizes every model to opencode-unlimited and ignores OFM/nvidia profiles' {
    $c = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\council.ps1') -Raw
    $c | Should Match 'function ConvertTo-WarpModel'
    $c | Should Match 'gateway takes bare ids on its warp/unlimited lane'
    $c | Should Match '\$BaseUrl = ''http://127\.0\.0\.1:8080/v1/chat/completions'''
    $c | Should Match '\$ApiKey = ''local-test-key'''
    $c | Should Match '\$Models \| ForEach-Object \{ ConvertTo-WarpModel \$_ \}'
    $c | Should Match '\$Chairman = ConvertTo-WarpModel \$Chairman'
    $profiles = [regex]::Match($c, 'Profile routes are deliberately ignored(?s).*?\$profiles = @\{\}').Value
    $profiles | Should Match '\$profiles = @\{\}'
  }

  It 'sift forwards only warp models to council' {
    $s = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:repoRoot) 'sift\sift.ps1') -Raw
    $s | Should Match "BaseUrl = 'http://127\.0\.0\.1:8080/v1/chat/completions'"
    $s | Should Match "ApiKey = 'local-test-key'"
    $s | Should Match 'gateway takes bare ids; strip any provider prefix'
  }
}

Describe 'sift: council key config cleanup' {
  It 'carries the curl cfg path on the call and deletes it after reading' {
    $c = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\council.ps1') -Raw
    $c | Should Match 'Cfg\s*=\s*\$cfgPath'
    $c | Should Match 'Remove-Item[^\n]*\$Call\.Cfg'
  }
}

Describe 'sift: dispatch and repair correctness' {
  It 'has exactly one usque-append case using the refill helper' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $hits = @([regex]::Matches($oc, "'usque-append'\s*\{"))
    $hits.Count | Should Be 1
    $hits[0].Value | Should Not BeNullOrEmpty
    $block = [regex]::Match($oc, "'usque-append' \{(?s).*?\n  \}").Value
    $block | Should Match 'Invoke-UsqueAppendRefill'
    $block | Should Not Match 'Add-UsqueExit'
  }
  It 'scopes the doctor apiKey fix to the opencode-unlimited provider' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $m = [regex]::Match($oc, 'if \(\$ocJsonc -and \$ocKey(?s).*?key sync failed')
    $m.Value | Should Match 'opencode-unlimited'
    $m.Value | Should Not Match "[regex]::Match\(\$txt, '\(\`"apiKey\`""
  }
  It 'bails out of ledger critical sections when the mutex wait times out' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    # Four writers must check $held before entering the read-modify-write.
    foreach ($id in @('Record-AccountAttempt','Record-AccountBurn','Add-WgcfRefillDebt','Pay-WgcfRefillDebt')) {
      $fn = [regex]::Match($oc, ('function ' + $id + '(?s).*?\n\}')).Value
      $fn | Should Match 'if \(-not \$held\)'
    }
  }
  It 'defaults fresh and wgcf-fresh cycles to 12' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $hit = @([regex]::Matches($oc, '\$n = if \(\$rest\.Count -ge 2[^\n]*?else \{ 10 \}'))
    $hit.Count | Should Be 0
  }
}

Describe 'sift: panel monitor backoff' {
  It 'arms the down-until stamp when the monitor fetch returns null' {
    $gui = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-gui.ps1') -Raw
    $fn = [regex]::Match($gui, 'function Refresh-StatusCore(?s).*?\n\}').Value
    $fn | Should Match 'WgcfMonitorDownUntil'
  }
}

Describe 'auto fix (safe config repair)' {
  It 'repairs config drift and verifies with a live probe, without wiping state' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $oc | Should Match "'autofix'\s*\{"
    $fn = [regex]::Match($oc, 'function Invoke-AutoFix(?s).*?\n\}').Value
    $fn | Should Match 'Show-Doctor -Fix'
    $fn | Should Match 'Test-ChatRaw'
    $fn | Should Match 'Get-Health'
    $fn | Should Match "eq '429'"
    $block = [regex]::Match($oc, "'autofix' \{(?s).*?\n  \}").Value
    $block | Should Match 'Invoke-AutoFix'
    $block | Should Not Match 'Remove-Item'
  }
  It 'exposes a non-destructive Auto Fix button in the panel' {
    $gui = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-gui.ps1') -Raw
    $gui | Should Match "New-Btn 'Auto Fix'"
    $m = [regex]::Match($gui, "(?s)\`$bAutoFix\.Add_Click\(\{.*?\}\)").Value
    $m | Should Match "Run-Mgr @\('autofix'\)"
    $m | Should Not Match 'Remove-Item'
  }
}

Describe 'model router chain' {
  It 'reads the shared models.txt list instead of a hardcoded stale chain' {
    $r = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\model-router.mjs') -Raw
    $r | Should Match 'models\.txt'
    $order = [regex]::Match($r, 'const ORDER = (?s).*?readModelList\(\)').Value
    $order | Should Not Match 'glm-5\.3-flash-free'
    $order | Should Not Match 'inkling-2-small-free'
  }
  It 'drops quarantine entries for models no longer in the chain' {
    $r = Get-Content -LiteralPath (Join-Path $script:repoRoot 'tools\model-router.mjs') -Raw
    $r | Should Match 'delete .+\.models\['
  }
}

Describe 'WARP connection build' {
  It 'uses the direct opencode provider and never the gateway' {
    $root = Join-Path $script:repoRoot 'oc-unlimited-warp.ps1'
    Test-Path $root | Should Be $true
    $p = Get-Content -LiteralPath $root -Raw
    $p | Should Match 'opencode/\$Model|opencode/'' \+'
    $p | Should Match 'Start-Engine @\(''warp-fresh'', \(Get-SelectedModel\)'
    $p | Should Match 'Start-Engine @\(''warp-force'''
    $p | Should Match 'Start-Engine @\(''wgcf-fresh'''
    $p | Should Match 'Start-Engine @\(''lane-connect'''
    # The second picker routes through the local gateway/router; no engine
    # operation here starts the gateway directly.
    $p | Should Not Match 'Start-Gateway'
    $p | Should Match 'healthz'
    $p | Should Match 'endpoints\.json'
    $p | Should Match 'routerPort'
  }
  It 'journals failures with an action hint' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Write-FailureRecord'
    $p | Should Match 'failures\.jsonl'
    $p | Should Match 'function Get-FailureSuggestion'
    $p | Should Match 'LAST FAILURE:'
    $p | Should Match 'function Write-PanelLogLine'
    $p | Should Match 'warp-panel\.log'
  }

  It 'keeps rotation in app-only WARP proxy mode' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Ensure-AppOnlyWarpMode(?s).*?\n\}').Value
    $fn | Should Match 'Test-AppOnlyLane'
    $fn | Should Match "'mode', 'proxy'"
    $fn | Should Match 'full tunnel'
    $r = [regex]::Match($oc, 'function Reset-WarpBlock \{(?s).*?\n\}').Value
    $r | Should Match 'Ensure-AppOnlyWarpMode'
  }

  It 'audits tunnel posture and refuses full-tunnel in app-only scope' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $oc | Should Match 'function Get-TunnelPosture'
    $block = [regex]::Match($oc, "'tunnel-audit' \{(?s).*?\n  \}").Value
    $block | Should Match 'catch-all'
    $block | Should Match "'mode', 'proxy'"
    $scope = [regex]::Match($oc, "'lane-scope' \{(?s).*?\n  \}").Value
    $scope | Should Match 'lane-scope.json'
    $fn = [regex]::Match($oc, 'function Test-AppOnlyLane(?s).*?\n\}').Value
    $fn | Should Match 'lane-scope.json'
    $wf = Get-Content -LiteralPath (Join-Path $script:repoRoot 'warp-failover.ps1') -Raw
    $wf | Should Match 'function Test-FailoverAppOnly'
    $wf | Should Match 'app-only scope: full-tunnel WARP refused'
    $wf | Should Match 'not installing a system WireGuard wgcf tunnel'
  }

  It 'uses a fixed dialog layout with aligned health and lane controls' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match "FormBorderStyle = 'FixedDialog'"
    $p | Should Match 'MaximizeBox = \$false'
    $p | Should Match "New-Lbl 'LANE \?' 600 14 140 22"
    $p | Should Match 'nodeX = 524'
    $p | Should Match 'nodeX \+= 16'
  }

  It 'shows a five-node health lattice and gateway lane pill' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Set-HealthDot'
    $p | Should Match '\$script:HealthDots'
    $p | Should Match 'foreach \(\$node in @\(''lane'', ''egress'', ''gateway'', ''router'', ''session''\)\)'
    $p | Should Match 'function Update-Health'
    $p | Should Match 'LANE \$lane'
    $p | Should Match 'CLOSED'
    $p | Should Match 'New-Card 18 558 724 176'
    $p | Should Match 'usque \$\(\$r\.usque\)'
  }
  It 'blocks lane-owned verbs while the usque lane carries egress' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match '\$laneOwned = @\(''fresh'', ''warp-fresh'''
    $p | Should Match 'blocked: the usque lane owns egress'
  }
  It 'stops the usque lane when a usque run is cancelled' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Stop-UsqueCleanup'
    $p | Should Match "if \(\`$cmd0 -eq 'usque-pool' -or \`$cmd0 -eq 'usque-stop'\) \{ Stop-UsqueCleanup \}"
    $p | Should Match 'usque-stop'
  }
  It 'restarts a gateway that stays not ready instead of serving 503 forever' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Maybe-StartGateway(?s).*?\n\}').Value
    $fn | Should Match 'not ready'
    $fn | Should Match 'stuck not ready for 180s'
    $fn | Should Match 'Start-Engine @\(''restart''\)'
  }
  It 'does not treat a stderr warning on a zero exit as a failure' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Finish-Runner(?s).*?\n\}').Value
    $fn | Should Not Match 'ErrPos -gt 0'
  }
  It 'writes a good identity when a probe returns no ip' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Get-AppIdentity(?s).*?\n\}').Value
    $fn | Should Match 'if \(-not \$ip'
  }

  It 'audits scope and marks cancelled runs dirty' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Get-PuritySnapshot'
    $p | Should Match 'function Assert-Purity'
    $p | Should Match 'PURITY ALERT'
    $p | Should Match '\$script:Dirty = \$true'
    $p | Should Match '\[DIRTY\]'
  }

  It 'runs one-shot preflight with configurable endpoints' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match "New-Btn 'Pre-flight'"
    $p | Should Match "Start-Engine @\('preflight'\)"
    $p | Should Match 'endpoints\.json'
    $p | Should Match 'routerPort'
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "'preflight' \{(?s).*?\n  \}").Value
    $block | Should Match 'warp-cli:'
    $block | Should Match 'gateway:'
    $block | Should Match 'router:'
    $block | Should Match 'models:'
    $oc | Should Match 'endpoints\.json'
    $oc | Should Match '\$script:RouterPort'
  }

  It 'has a hidden entrypoint' {
    $cmd = Join-Path $script:repoRoot 'OpenCode Unlimited WARP.cmd'
    Test-Path $cmd | Should Be $true
    $c = Get-Content -LiteralPath $cmd -Raw
    $c | Should Match 'oc-unlimited-warp\.ps1'
    $c | Should Match '-WindowStyle Hidden'
  }

  It 'kills the whole process tree on cancel and exit' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'taskkill\.exe /T /F /PID'
    $p | Should Not Match 'Stop-Process -Id \$r\.Proc\.Id'
  }

  It 'runs the status probe off the UI thread and throttles it' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match '\$script:StatusIntervalSec'
    $p | Should Match 'function Start-StatusProbe'
    $p | Should Match 'function Poll-StatusProbe'
    $p | Should Match 'BeginInvoke'
    $p | Should Match 'warp-cli'
    $p | Should Match 'healthz'
  }

  It 'uses the engine direct-probe command instead of inline command quoting' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $start = $p.IndexOf('function Test-DirectModel')
    $next = $p.IndexOf('function Get-SelectedModel', $start)
    $fn = $p.Substring($start, $next - $start)
    $fn.Contains("Start-Engine @('warp-test-session', " + '$sid, ' + '$Model)') | Should Be $true
    $fn | Should Match 'Get-TestSessionId'
    ($fn -match '\-Command') | Should Be $false
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "'warp-test-session' \{(?s).*?\n  \}").Value
    $block | Should Match '\^ses_\[A-Za-z0-9_-\]\+\$'
    $block | Should Match "'--server'"
    $block | Should Match '-s'', \$sid'
    $block | Should Match 'OPENCODE_PASSWORD'
    $legacy = [regex]::Match($oc, "'warp-test' \{(?s).*?\n  \}").Value
    $legacy | Should Match 'Invoke-BlockProbe'
  }

  It 'propagates the engine exit code through the wrapper and launcher' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'set RC=%ERRORLEVEL%'
    $p | Should Match 'exit /b %RC%'
    $p | Should Match 'WScript\.Quit rc'
    $p | Should Match 'echo done %RC%'
    $p | Should Match 'Get-RunnerExit'
    # A 429 is a non-zero exit (warp-test exits 3), not a text pattern.
    $p | Should Not Match '"type":"error"'
  }

  It 'propagates a non-zero exit code end to end' {
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -SelfTest 2>&1
    $LASTEXITCODE | Should Be 0
    ($out -join "`n") | Should Match 'SELFTEST ok'
  }

  It 'does not clean a marker it never writes' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Remove-Runner(?s).*?\n\}').Value
    $fn | Should Not Match "'\.start'"
  }

  It 'reports a crashed or failed launcher instead of calling it finished' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Finish-Runner(?s).*?\n\}').Value
    $fn | Should Match 'Get-RunnerExit'
    $fn | Should Match 'exit unknown'
    $fn | Should Match 'finished with an error'
  }

  It 'streams output while the command runs' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Add-RunnerText'
    $p | Should Match 'Add-RunnerText \$script:Runner\.Out'
    $p | Should Match 'Add-RunnerText \$script:Runner\.Err'
    $p | Should Match 'OutPos'
    $p | Should Match 'FileShare\]::ReadWrite'
  }

  It 'cleans up a stranded tunnel after cancel and close' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Stop-TunnelCleanup'
    $p | Should Match 'wgcf-cleanup'
    $cancel = [regex]::Match($p, '(?s)\$bCancel\.Add_Click\(\{.*?\n\}\)').Value
    $cancel | Should Match 'Stop-TunnelCleanup'
    $close = [regex]::Match($p, '(?s)\$form\.Add_FormClosing\(\{.*?\n\}\)').Value
    $close | Should Match 'Stop-TunnelCleanup'
    $close | Should Match 'Remove-Runner'
  }

  It 'connects lanes app-only' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match "lane-connect', 'warp', '-AppOnly'"
    $p | Should Match "lane-connect', 'wgcf'"
    $p | Should Not Match "lane-connect'[^\r\n]*-SystemImpact"
    # Only the usque lane touches the system; connect buttons stay app-only.
    $p | Should Match "usque-pool', \`$n, \`$mode, '-SystemImpact'"
    # A healthy gateway must refresh the lane timestamp on every probe, or the
    # lane turns DEGRADED after five minutes of uninterrupted healthy service.
    $fn = [regex]::Match($p, 'function Update-Health(?s).*?\n\}').Value
    $fn | Should Match 'if \(\$gwOk\) \{ \$script:LaneLastOk = '
    $fn | Should Not Match 'if \(\$gwOk -and -not \$script:LaneLastOk\)'
  }

  It 'loads the model list from the direct CLI' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match '& \$exe models'
    $p | Should Match 'opencode/\*'
    $p | Should Match 'models\.txt'
  }

  It 'self-elevates the panel and opens the TUI on the same elevated token' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Test-Admin'
    $p | Should Match '-Verb RunAs'
    $fn = [regex]::Match($p, 'function Start-OpenCode(?s).*?\n\}').Value
    # Reuse an existing WARP session/TUI; never create a new session on click.
    $fn | Should Match 'Get-CimInstance Win32_Process -Filter "Name=''opencode.exe''"'
    $fn | Should Match 'Get-SessionProvider'
    $fn | Should Match 'Get-NewestWarpSession'
    $fn | Should Match 'no new session created'
    $p | Should Match 'function Get-NewestWarpSession'
    $p | Should Not Match 'function New-UnlimitedSession'
    $fn | Should Match '-s\\s\+ses_'
    $fn | Should Match '\[WarpTrayWin32\]::ShowWindow'
    $fn | Should Match '\[WarpTrayWin32\]::SetForegroundWindow'
    $fn | Should Match 'high-service\.json'
    # One session id only: a multi-line blob makes PowerShell run every id as a
    # command and leaves a console full of CommandNotFoundException popups.
    $picker = [regex]::Match($p, 'function Get-NewestWarpSession(?s).*?\n\}').Value
    $picker | Should Match '-split'
    $picker | Should Match '\$free\[0\]'
  }

  It 'opens exactly one session id in the TUI command' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $fn = [regex]::Match($p, 'function Start-OpenCode(?s).*?\n\}').Value
    $fn | Should Match ' -s '' \+ \$sid'
    $fn | Should Not Match '\-s \+ \$all'
    $fn | Should Match 'Register-HighSession'
    # Password is read inside the child from high-service.json, never written
    # into a temp batch file.
    $fn | Should Match 'ConvertFrom-Json\)\.password'
    $fn | Should Match 'EncodedCommand'
    $fn | Should Not Match 'set OPENCODE_PASSWORD='
    $fn | Should Not Match 'oc-warp-open-'
    $fn | Should Match '/k '
    $fn | Should Not Match "'mini'"
    $fn | Should Match 'Test-Admin'
    $fn | Should Not Match 'explorer\.exe'
  }

  It 'survives an abandoned mutex from a crashed panel' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'AbandonedMutexException'
    $p | Should Match '\$script:HaveMutex = \$true'
  }

  It 'publishes panel state without clobbering the main panel' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'panel-state\.json'
    $p | Should Match 'function Write-PanelState'
    $p | Should Match 'Local\\OpenCodeUnlimited_GUI'
    $p | Should Match 'running-background'
  }

  It 'hides to the system tray instead of exiting on minimize and close' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'New-Object System\.Windows\.Forms\.NotifyIcon'
    $p | Should Match 'function Show-App'
    $p | Should Match '\$script:ReallyExit'
    $p | Should Match '\$script:Restoring'
    $p | Should Match 'Add_Resize'
    $p | Should Match 'Add_FormClosing'
    $p | Should Match 'New-Object System\.Windows\.Forms\.ToolStripMenuItem\(''Exit''\)'
    # Close cancels and hides unless the tray Exit item asked for a real quit.
    $close = [regex]::Match($p, '(?s)\$form\.Add_FormClosing\(\{.*?\n\}\)').Value
    $close | Should Match 'if \(-not \$script:ReallyExit\)'
    $close | Should Match '\$e\.Cancel = \$true'
    $close | Should Match '\$form\.Hide\(\)'
    # A second launch asks the running panel to come back from the tray.
    $p | Should Match 'warp-show\.request'
    $p | Should Match 'function Check-ShowRequest'
    $p | Should Match 'Check-ShowRequest'
    # Hide() must not end the message loop: ShowDialog would exit the process.
    $p | Should Match '\[Windows\.Forms\.Application\]::Run\(\$form\)'
    $p | Should Not Match 'ShowDialog\(\)'
  }

  It 'has no full-tunnel UDP fallback' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Not Match 'warp-udp'
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $oc | Should Not Match "'warp-udp' \{"
    $oc | Should Not Match '\$usqueOwnedCmds = @\([^\n]*''warp-udp'''
  }

  It 'offers both model providers in separate labelled pickers' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Get-UnlimitedModels'
    $p | Should Match 'opencode-unlimited/'
    $p | Should Match "New-Head 'DIRECT' 14 44 62"
    $p | Should Match "New-Head 'GATEWAY' 14 80 62"
    $p | Should Match '\$bPickUnlimited = New-Picker 82 72 336'
    $p | Should Match 'function Get-SelectedUnlimitedModel'
    $fn = [regex]::Match($p, 'function Test-UnlimitedModel(?s).*?\n\}').Value
    $fn | Should Match 'Start-Engine @\(''test'', \$Model\)'
  }

  It 'rotates a synthetic app-only identity with the egress IP' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'app-identity\.json'
    $p | Should Match 'function Get-AppIdentity'
    $p | Should Match 'function Clear-AppIdentity'
    $p | Should Match 'warpid_'
    $runner = [regex]::Match($p, 'function New-Runner(?s).*?\n\}').Value
    $runner | Should Match 'set OC_WARP_HWID='
    $p | Should Match '\^ip=\(\.\+\)\$'
    $p | Should Match '\$script:EgressIp'
    $p | Should Match "New-Btn 'New ID'"
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Test-SystemBlock(?s).*?\n\}').Value
    $fn | Should Match '\$env:OC_WARP_HWID'
    $fn | Should Match 'probe-'
    $fn | Should Match '\$hwid'
  }

  It 'passes the High-service password to elevated window wrappers' {
    $g = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-gui.ps1') -Raw
    $fn = [regex]::Match($g, 'function Start-WindowTask(?s).*?\n\}').Value
    $fn | Should Match 'high-service\.json'
    $fn | Should Match 'set OPENCODE_PASSWORD='
    $fn | Should Match 'EncodedCommand'
  }

  It 'relaunches the panel from a button' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Relaunch-App'
    $p | Should Match "New-Btn 'Relaunch'"
    $fn = [regex]::Match($p, 'function Relaunch-App(?s).*?\n\}').Value
    $fn | Should Match 'Wait-Process -Id \$PID'
    $fn | Should Match '\$script:ReallyExit = \$true'
    $fn | Should Match '\$form\.Close\(\)'
  }

  It 'chains a session retry after a successful block rotation' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match "New-Btn 'Rotate \+ Retry'"
    $p | Should Match 'Start-Engine @\(''warp-fresh'', \$model, ''2''\)'
    $p | Should Match 'CmdArgs = @\(''warp-test-session'', \$sid, \$model\)'
    $p | Should Match '\$script:Then = \$Then'
    $finish = [regex]::Match($p, 'function Finish-Runner(?s).*?\n\}').Value
    $finish | Should Match '\$then = \$script:Then'
    $finish | Should Match 'if \(-not \$bad -and \$then\)'
  }

  It 'shows an ongoing command and keeps only Cancel clickable' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match 'function Update-BusyUi'
    $p | Should Match 'WORKING: \$\(\$script:BusyLabel\)'
    $p | Should Match '\$\{elapsed\}s'
    $p | Should Match '\$script:HintIdle'
    $p | Should Match '\$script:BusySince'
    $p | Should Match '\$script:ActionButtons'
    $fn = [regex]::Match($p, 'function Update-BusyUi(?s).*?\n\}').Value
    # Idle restores every action button; busy disables them, not Cancel.
    $fn | Should Match '\$b\.Enabled = \$true'
    $fn | Should Match '\$b\.Enabled = \$false'
    $fn | Should Not Match 'bCancel'
    $p | Should Match 'Update-BusyUi'
  }

  It 'bounds the block probe so rotation cannot hang on one cycle' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Test-SystemBlock(?s).*?\n\}').Value
    $fn | Should Match 'WaitForExit\(120000\)'
    $fn | Should Match 'taskkill\.exe /T /F'
    $fn | Should Match 'probe timed out after 120s'
    $fn | Should Not Match '2>&1 \| Out-String'
    # Direct CLI egress follows the app-only WARP proxy without system changes.
    $fn | Should Match "'http://127\.0\.0\.1:40000'"
    $fn | Should Match '\$env:HTTPS_PROXY = ' 
    $fn | Should Match '\$oldHttps = \$env:HTTPS_PROXY'
  }

  It 'holds the route supervisor down after an explicit disconnect' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $disc = [regex]::Match($oc, "'disconnect' \{(?s).*?\n  \}").Value
    $disc | Should Match 'disconnect-hold\.json'
    $disc | Should Match 'expiresAt'
    $lane = [regex]::Match($oc, "'lane-connect' \{(?s).*?\n  \}").Value
    $lane | Should Match 'disconnect-hold\.json'
    $lane | Should Match 'Remove-Item'
    $wf = Get-Content -LiteralPath (Join-Path $script:repoRoot 'warp-failover.ps1') -Raw
    $wf | Should Match 'function Test-DisconnectHold'
    $wf | Should Match 'disconnect hold active; route supervisor staying down'
  }

  It 'disconnects every lane from one button' {
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Match "New-Btn 'Disconnect'"
    $p | Should Match 'Start-Engine @\(''disconnect''\)'
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "'disconnect' \{(?s).*?\n  \}").Value
    $block | Should Match 'Stop-WgcfAppLane'
    $block | Should Match 'Stop-WgcfWireGuardTunnel'
    $block | Should Match '--accept-tos disconnect'
    $block | Should Not Match '--accept-tos connect'
    $block | Should Match 'Enter-WgcfTunnelLock'
    $oc | Should Match '\$usqueOwnedCmds = @\([^\n]*''disconnect'''
  }

  It 'keeps wgcf rotation separate from the WARP-only Fresh button' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $block = [regex]::Match($oc, "'warp-fresh' \{(?s).*?\n  \}").Value
    $block | Should Match 'Reset-WarpBlock -Model \$m -MaxCycles \$n'
    $block | Should Not Match 'Invoke-WgcfWithWarpKeyFallback'
    $oc | Should Match '\$usqueOwnedCmds = @\([^\n]*''warp-fresh'''
  }

  It 'starts the gateway and puts WARP in proxy mode on a one-click connect' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $lane = [regex]::Match($oc, "'lane-connect' \{(?s).*?\n  \}").Value
    $lane | Should Match "-not \(Get-GatewayPid\)"
    $lane | Should Match 'Start-Gateway'
    $fn = [regex]::Match($oc, 'function Connect-WarpAppLane(?s).*?\n\}').Value
    $fn | Should Match "'mode', 'proxy'"
    $fn | Should Not Match 'run "warp-cli set-mode warp-proxy" first'
    $p = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc-unlimited-warp.ps1') -Raw
    $p | Should Not Match 'Confirm-Gateway'
    $p | Should Not Match 'The gateway is not running'
    $p | Should Match 'Start-Engine @\(''lane-connect'', ''warp'', ''-AppOnly''\)'
  }
}

Describe 'direct lane drain and WARP key fallback' {
  It 'treats an in-flight direct opencode turn as busy' {
    $rows = @(
      [pscustomobject]@{ id = 'ses_a'; time_archived = 0; parent_id = $null; newest_type = 'assistant'; newest_seq = 9; newest_time = 1795256821102; assistant_seq = 9; assistant_time = 1795256821102; assistant_completed = 0; assistant_provider = 'opencode'; last_user_time = 1795256820929 }
    )
    Test-DirectSessionBusy -Activity $rows -NowMs 1795256830000 -MaxAgeSec 900 | Should Be $true
  }
  It 'ignores finished, stale, archived, parent and gateway turns' {
    $base = [pscustomobject]@{ id = 'ses_a'; time_archived = 0; parent_id = $null; newest_type = 'assistant'; newest_seq = 9; newest_time = 1795256821102; assistant_seq = 9; assistant_time = 1795256821102; assistant_completed = 1; assistant_provider = 'opencode'; last_user_time = 1795256820929 }
    $now = 1795256830000
    Test-DirectSessionBusy -Activity @($base) -NowMs $now -MaxAgeSec 900 | Should Be $false
    $inflight = $base | Select-Object *; $inflight.assistant_completed = 0
    Test-DirectSessionBusy -Activity @($inflight) -NowMs ($now + 1000000) -MaxAgeSec 900 | Should Be $false
    $archived = $base | Select-Object *; $archived.time_archived = 1; $archived.assistant_completed = 0
    Test-DirectSessionBusy -Activity @($archived) -NowMs $now -MaxAgeSec 900 | Should Be $false
    $parent = $base | Select-Object *; $parent.parent_id = 'ses_parent'; $parent.assistant_completed = 0
    Test-DirectSessionBusy -Activity @($parent) -NowMs $now -MaxAgeSec 900 | Should Be $false
    $gateway = $base | Select-Object *; $gateway.assistant_completed = 0; $gateway.assistant_provider = 'opencode-unlimited'
    Test-DirectSessionBusy -Activity @($gateway) -NowMs $now -MaxAgeSec 900 | Should Be $false
  }
  It 'treats a queued user turn as busy' {
    $rows = @(
      [pscustomobject]@{ id = 'ses_a'; time_archived = 0; parent_id = $null; newest_type = 'user'; newest_seq = 10; newest_time = 1795256829900; assistant_seq = 9; assistant_time = 1795256821102; assistant_completed = 1; assistant_provider = 'opencode'; last_user_time = 1795256829900 }
    )
    Test-DirectSessionBusy -Activity $rows -NowMs 1795256830000 -MaxAgeSec 900 | Should Be $true
  }
  It 'drains the direct CLI lane before a tunnel swap' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Wait-LaneIdle(?s).*?\n\}').Value
    $fn | Should Match 'Test-DirectCliBusy'
    $fn | Should Match 'direct=busy'
    $fn | Should Match '\$directBusy'
  }
  It 'retries wgcf three rounds with one WARP key reset between them' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Invoke-WgcfWithWarpKeyFallback(?s).*?\n\}').Value
    $fn | Should Match 'Reset-WarpBlockWgcf'
    $fn | Should Match 'Reset-WarpBlock -Model \$Model -MaxCycles 1 -Force'
    $fn | Should Match 'WARP key reset'
    $fn | Should Match '\$Rounds = 3'
    foreach ($cmd in @('fresh', 'wgcf-fresh', 'wgcf-next')) {
      $re = "(?m)^  '" + [regex]::Escape($cmd) + "'\s+\{(?s).*?(?=^  '[^']+'\s+\{|\z)"
      $block = [regex]::Match($oc, $re).Value
      $block | Should Match 'Invoke-WgcfWithWarpKeyFallback'
    }
  }
}

Describe 'session resume isolation' {
  It 'runs the resume on a private server, never the shared background service' {
    $a = @(New-SessionResumeArgs -SessionId 'ses_abc123' -Message 'hello')
    ($a -contains 'run') | Should Be $true
    ($a -contains '--standalone') | Should Be $true
    ($a -contains '-s') | Should Be $true
    ($a -contains 'ses_abc123') | Should Be $true
    ($a -contains '--auto') | Should Be $true
    ($a -join ' ') | Should Match '--format json'
    $a[$a.Count - 1] | Should Be 'hello'
  }
  It 'treats a session named on an interactive client command line as held' {
    $lines = @(
      '"C:\x\opencode.exe" serve --port 28895',
      '"C:\x\opencode.exe" run --standalone -s ses_abc123 --auto --format json go',
      '"C:\x\opencode.exe" --server http://127.0.0.1:28895 -s ses_abc123'
    )
    Test-SessionHeldByInteractiveClient -SessionId 'ses_abc123' -CommandLines $lines | Should Be $true
  }
  It 'does not treat servers or headless runs as holding the session' {
    $lines = @(
      '"C:\x\opencode.exe" serve --port 28895 -s ses_abc123',
      '"C:\x\opencode.exe" run --standalone -s ses_abc123 --auto'
    )
    Test-SessionHeldByInteractiveClient -SessionId 'ses_abc123' -CommandLines $lines | Should Be $false
  }
  It 'ignores clients attached to a different session and empty input' {
    Test-SessionHeldByInteractiveClient -SessionId 'ses_abc123' -CommandLines @('"C:\x\opencode.exe" --server http://127.0.0.1:28895 -s ses_zzz') | Should Be $false
    Test-SessionHeldByInteractiveClient -SessionId '' -CommandLines @('"C:\x\opencode.exe" --server http://127.0.0.1:28895 -s ses_abc123') | Should Be $false
    Test-SessionHeldByInteractiveClient -SessionId 'ses_abc123' -CommandLines @() | Should Be $false
  }
  It 'refuses a held session before probing the gateway and never calls opencode' {
    $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
    $fn = [regex]::Match($oc, 'function Invoke-SessionResume(?s).*?\n\}').Value
    $fn | Should Match 'Test-SessionHeldByInteractiveClient'
    $fn | Should Match 'New-SessionResumeArgs'
    $fn | Should Not Match '& \$oc run'
    $held = $fn.IndexOf('Test-SessionHeldByInteractiveClient -SessionId')
    $gate = $fn.IndexOf('Start-Gateway')
    $held | Should BeGreaterThan -1
    $gate | Should BeGreaterThan -1
    ($held -lt $gate) | Should Be $true
  }
}

Describe 'app rotation grows past a walled-only stash' {
  $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
  It 'ignores a lane record whose wireproxy is gone' {
    $fn = [regex]::Match($oc, '(?s)function Invoke-AppOnlyWgcfRotation.*?
}').Value
    $fn | Should Match 'Get-Process -Id \(\[int\]\$curState\.pid\)'
    $fn | Should Match "\`$current = ''"
  }
  It 'registers one block beyond the clean set when every clean block is walled' {
    $fn = [regex]::Match($oc, '(?s)function Invoke-AppOnlyWgcfRotation.*?
}').Value
    $fn | Should Match '\$growTarget = \[Math\]::Min\(\[int\]\$script:InventoryMax'
    $fn | Should Match 'Repair-WgcfInventory -Model \$Model -Target \$growTarget -Force'
    $fn | Should Match 'clean inventory \{0\} is all walled'
  }
}

Describe 'app lane pauses the gateway WARP pool' {
  $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
  It 'pauses the pool before the lane probe and restores it on stop' {
    $warpFn = [regex]::Match($oc, '(?s)function Connect-WarpAppLane.*?
}').Value
    $wgcfFn = [regex]::Match($oc, '(?s)function Start-WgcfAppLane.*?
}').Value
    $stopFn = [regex]::Match($oc, '(?s)function Stop-WgcfAppLane.*?
}').Value
    foreach ($fn in @($warpFn, $wgcfFn)) {
      $suspend = $fn.IndexOf('Suspend-GatewayWarpPoolForLane')
      $probe = $fn.IndexOf('Test-ChatRaw $Model')
      $suspend | Should BeGreaterThan -1
      $probe | Should BeGreaterThan -1
      ($suspend -lt $probe) | Should Be $true
    }
    $stopFn | Should Match 'Resume-GatewayWarpPoolAfterLane'
  }
  It 'only restores the pool on failure when this lane created the marker' {
    $oc | Should Match "if \(\`$warpMark -eq 'new'\) \{ \[void\]\(Resume-GatewayWarpPoolAfterLane\) \}"
  }
  It 'writes the marker as plain JSON so a reload can read it' {
    $oc | Should Match 'lane-warp\.json'
    $oc | Should Match '\{"enabled":true\}'
  }
}

Describe 'app lane reconciles the pool with a restart' {
  $oc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'oc2api.ps1') -Raw
  It 'restarts only when the live pool disagrees with config' {
    $oc | Should Match 'function Sync-GatewayWarpPoolRuntime'
    $oc | Should Match '\(Get-LiveWarpPoolPresent\) -eq \$Present'
    $oc | Should Match 'Restart-GatewayForProxies -Wanted 1'
  }
  It 'fails the lane when the pool cannot be paused' {
    $sus = [regex]::Match($oc, '(?s)function Suspend-GatewayWarpPoolForLane.*?
\}').Value
    $sus | Should Match 'the WARP pool is still live'
  }
}

$env:OC2API_LIBRARY = $script:oldLibrary
