# Pester 3.4 regression suite for oc2api.ps1.
# Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Script .\tests\oc2api.Tests.ps1"

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$script:oldLibrary = $env:OC2API_LIBRARY
$env:OC2API_LIBRARY = '1'
. (Join-Path $root 'oc2api.ps1')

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
  It 'tops up only to the target below it' {
    (Get-WgcfGrowBatch -Existing 0) | Should Be $script:GrowBatch
    (Get-WgcfGrowBatch -Existing 17) | Should Be ($script:PoolTarget - 17)
  }
  It 'stops growing at or above the target (recycle/refill only)' {
    (Get-WgcfGrowBatch -Existing $script:PoolTarget) | Should Be 0
    (Get-WgcfGrowBatch -Existing ($script:PoolTarget + 25)) | Should Be 0
  }
  It 'uses 20 as the maintained working-set target' {
    $script:PoolTarget | Should Be 20
  }
}

Describe 'wgcf manual register room' {
  It 'clamps a manual add to the remaining room below the target' {
    (Get-WgcfRegisterRoom -Existing 0 -Requested 6) | Should Be 6
    (Get-WgcfRegisterRoom -Existing 17 -Requested 6) | Should Be 3
  }
  It 'adds nothing at or above the target' {
    (Get-WgcfRegisterRoom -Existing $script:PoolTarget -Requested 6) | Should Be 0
    (Get-WgcfRegisterRoom -Existing ($script:PoolTarget + 5) -Requested 6) | Should Be 0
  }
  It 'never returns a negative room' {
    (Get-WgcfRegisterRoom -Existing 4 -Requested -3) | Should Be 0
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

Describe 'panel pending completion is sentinel-driven' {
  # The scheduled-task path used to poll Get-ScheduledTask (~600 ms of CIM) on
  # every 500 ms tick, freezing the panel while any de-elevated command ran.
  # Extract the real functions and prove the wrapper writes the markers and the
  # hot path never touches the CIM fallback.
  $guiPath = Join-Path $root 'oc-unlimited-gui.ps1'
  $ptok = $null; $perr = $null
  $past = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$ptok, [ref]$perr)
  $pdefs = ($past.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { @('New-RunnerWrapper', 'ConvertTo-CmdSafe', 'Get-AnsiEncoding', 'Test-TaskDone', 'Test-PendingDone') -contains $_.Name } |
    ForEach-Object { $_.Extent.Text }) -join "`n`n"
  . ([scriptblock]::Create($pdefs))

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
      $script:TaskPollAt = [Environment]::TickCount64
      ([bool](Test-PendingDone)) | Should Be $false
      $script:CimCalls | Should Be 0

      # Only a stale task (no marker after the throttle) falls back to CIM.
      $script:TaskPollAt = [Environment]::TickCount64 - 4000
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
  It 'also scans leftovers when the pool is already at target' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)pool already at or above target.*?Invoke-WgcfParallelCheck -Batch \$fill'
  }
  It 'scans new accounts without a blanket no-delete so burns purge immediately' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '(?s)wgcf-register: scanning up to.*?Invoke-WgcfParallelCheck -Batch \$fill\)'
    $oc | Should Not Match 'Invoke-WgcfParallelCheck -Batch \$fill -NoDelete'
  }
}

Describe 'parallel probe outage guard' {
  It 'keeps accounts when an entire sweep returns NET' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match 'probe-path failure; keeping accounts'
    $oc | Should Match 'NoDelete:\$skipDelete'
  }
  It 'still deletes on a real per-account NET (mixed sweep)' {
    $oc = Get-Content -LiteralPath (Join-Path $root 'oc2api.ps1') -Raw
    $oc | Should Match '\$probeDown = \(\$results\.Count -ge 2 -and \$netCount -eq \$results\.Count\)'
  }
}

$env:OC2API_LIBRARY = $script:oldLibrary
