<#
  oc-snapshot.ps1 - project state backup / verify / restore for oc-unlimited.

  A snapshot is a byte-exact copy of the curated project state plus a hash
  manifest, so a restore can be proven correct instead of hoped-for.

    backup    capture the current curated state into
              %LOCALAPPDATA%\oc-unlimited\state-snapshots\<stamp> (off OneDrive)
    list      show snapshots (newest first)
    verify    re-hash a snapshot's stored files (and optionally a live target)
    restore   take a safety snapshot of the target, then copy a snapshot back

  Snapshot storage defaults off OneDrive because the curated set includes
  wgcf-account.toml / wgcf-profile.conf (WARP private keys) and
  opencode.jsonc (API key). Writing under the project tree or OneDrive is
  refused unless -Force is passed.

  Curated include set:
    root scripts/configs, tools\, tests\, docs\, wgcf-accounts state + accounts,
    and ~\.config\opencode\opencode.jsonc (kind "external").

  Runtime logs (attempts/burns/recycle/rotation) are intentionally excluded:
  they are append-only history and restoring stale copies re-introduces events.

  wgcf-accounts is a directory junction; it is enumerated explicitly so the
  link itself is never copied and the underlying account files are read through.

  Examples:
    powershell -NoProfile -File tools\oc-snapshot.ps1 -Mode backup
    powershell -NoProfile -File tools\oc-snapshot.ps1 -Mode list
    powershell -NoProfile -File tools\oc-snapshot.ps1 -Mode verify -Snapshot latest
    powershell -NoProfile -File tools\oc-snapshot.ps1 -Mode restore -Snapshot latest
    powershell -NoProfile -File tools\oc-snapshot.ps1 -Mode restore -Snapshot latest -TargetRoot C:\Temp\oc-restore-test
#>
[CmdletBinding()]
param(
  [ValidateSet('backup', 'list', 'verify', 'restore')]
  [string]$Mode = 'list',

  [string]$Snapshot = 'latest',

  [string]$TargetRoot,

  [string]$SnapshotRoot,

  [string]$ExternalRoot,

  [string]$PreRestoreRoot,

  [string]$Label = '',

  [switch]$Live,

  [switch]$SkipSafety,

  [switch]$NoExternal,

  [switch]$Force
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not $SnapshotRoot) { $SnapshotRoot = Join-Path $env:LOCALAPPDATA 'oc-unlimited\state-snapshots' }
$script:AllowUnsafeSnapshot = [bool]$Force
$script:RealExternalDir = Join-Path $env:USERPROFILE '.config\opencode'
$script:RealExternalFile = Join-Path $script:RealExternalDir 'opencode.jsonc'

$script:RootFiles = @(
  'oc2api.ps1'
  'oc2api-lite.ps1'
  'oc-unlimited-gui.ps1'
  'opencode-unlimited-lite.ps1'
  'gateway-ha.ps1'
  'warp-failover.ps1'
  'standby.ps1'
  'loadtest.ps1'
  'oc2api-selftest.ps1'
  'queue-proxy.mjs'
  'config.json'
  'config.json.rotation.json'
  'config.json.models.catalog.json'
  'config.json.models.dev.json'
  'models.txt'
  'gui-state.json'
  'warp-failover-state.json'
  'free-usage-resume.json'
  'free-usage-resume-last.json'
  'oc2api.cmd'
  'OpenCode Unlimited.cmd'
  'OpenCode Unlimited Lite.cmd'
  'README.md'
  'AGENTS.md'
  'MEMORY.md'
)
$script:RootDirs = @('tools', 'tests', 'docs')
$script:WgcfStateFiles = @(
  'state.json'
  'scan.json'
  'wgcf-active.conf'
  'use-requested'
  'use-result.json'
)
$script:WgcfAccountFiles = @('wgcf-account.toml', 'wgcf-profile.conf')

function Write-Info([string]$m) { Write-Host $m -ForegroundColor Cyan }
function Write-Ok([string]$m) { Write-Host $m -ForegroundColor Green }
function Write-Warn([string]$m) { Write-Host $m -ForegroundColor Yellow }
function Write-Err([string]$m) { Write-Host $m -ForegroundColor Red }

function Get-Sha256([string]$Path) {
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
  }
  $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
  [IO.File]::WriteAllText($Path, $Text, $enc)
}

function Get-RelPath([string]$Root, [string]$Full) {
  $r = $Root.TrimEnd('\') + '\'
  if ($Full.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) {
    return $Full.Substring($r.Length)
  }
  return $Full
}

function Test-UnsafeSnapshotRoot {
  param([string]$Path)
  try { $full = [IO.Path]::GetFullPath($Path) } catch { return $false }
  $proj = [IO.Path]::GetFullPath($script:ProjectRoot).TrimEnd('\') + '\'
  if ($full.StartsWith($proj, [StringComparison]::OrdinalIgnoreCase)) { return 'inside the project tree' }
  if ($full -match '(?i)\\OneDrive(\\|$)') { return 'inside OneDrive' }
  return $false
}

function Get-IncludeFiles {
  param([string]$SourceRoot, [bool]$IncludeExternal)

  $items = New-Object System.Collections.ArrayList

  foreach ($name in $script:RootFiles) {
    $p = Join-Path $SourceRoot $name
    if (Test-Path -LiteralPath $p -PathType Leaf) {
      [void]$items.Add([pscustomobject]@{ Kind = 'project'; Rel = $name; Abs = (Resolve-Path -LiteralPath $p).Path })
    }
  }

  foreach ($name in $script:RootDirs) {
    $d = Join-Path $SourceRoot $name
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
    Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
      [void]$items.Add([pscustomobject]@{ Kind = 'project'; Rel = (Get-RelPath $SourceRoot $_.FullName); Abs = $_.FullName })
    }
  }

  $wa = Join-Path $SourceRoot 'wgcf-accounts'
  if (Test-Path -LiteralPath $wa -PathType Container) {
    foreach ($name in $script:WgcfStateFiles) {
      $p = Join-Path $wa $name
      if (Test-Path -LiteralPath $p -PathType Leaf) {
        [void]$items.Add([pscustomobject]@{ Kind = 'project'; Rel = "wgcf-accounts\$name"; Abs = (Resolve-Path -LiteralPath $p).Path })
      }
    }
    Get-ChildItem -LiteralPath $wa -Directory -Force -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^account_\d+$' } |
      Sort-Object Name |
      ForEach-Object {
        $acct = $_
        foreach ($name in $script:WgcfAccountFiles) {
          $p = Join-Path $acct.FullName $name
          if (Test-Path -LiteralPath $p -PathType Leaf) {
            [void]$items.Add([pscustomobject]@{ Kind = 'project'; Rel = "wgcf-accounts\$($acct.Name)\$name"; Abs = (Resolve-Path -LiteralPath $p).Path })
          }
        }
      }
  }

  if ($IncludeExternal -and (Test-Path -LiteralPath $script:RealExternalFile -PathType Leaf)) {
    [void]$items.Add([pscustomobject]@{ Kind = 'external'; Rel = 'opencode.jsonc'; Abs = $script:RealExternalFile })
  }

  return @($items.ToArray())
}

function Get-StoredRel([string]$Kind, [string]$Rel) {
  if ($Kind -eq 'external') { return ('files/_external/' + $Rel.Replace('\', '/')) }
  return ('files/' + $Rel.Replace('\', '/'))
}

function Get-SnapshotNames {
  if (-not (Test-Path -LiteralPath $SnapshotRoot)) { return @() }
  Get-ChildItem -LiteralPath $SnapshotRoot -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'MANIFEST.json') } |
    Sort-Object Name -Descending |
    ForEach-Object { $_.Name }
}

function Resolve-SnapshotDir([string]$Name) {
  if (-not $Name -or $Name -eq 'latest') {
    $names = @(Get-SnapshotNames)
    if ($names.Count -eq 0) { throw "No snapshots found under $SnapshotRoot" }
    return (Join-Path $SnapshotRoot $names[0])
  }
  $direct = Join-Path $SnapshotRoot $Name
  if (Test-Path -LiteralPath $direct -PathType Container) { return $direct }
  if (Test-Path -LiteralPath $Name -PathType Container) { return (Resolve-Path -LiteralPath $Name).Path }
  throw "Snapshot not found: $Name"
}

function Read-Manifest([string]$SnapDir) {
  $mp = Join-Path $SnapDir 'MANIFEST.json'
  if (-not (Test-Path -LiteralPath $mp)) { throw "Missing MANIFEST.json in $SnapDir" }
  $obj = Get-Content -LiteralPath $mp -Raw -Encoding UTF8 | ConvertFrom-Json
  return $obj
}

function New-Snapshot {
  param(
    [string]$SourceRoot,
    [string]$OutRoot,
    [bool]$IncludeExternal,
    [string]$Tag = ''
  )

  if (-not (Test-Path -LiteralPath $SourceRoot -PathType Container)) {
    throw "Source root not found: $SourceRoot"
  }

  $unsafe = Test-UnsafeSnapshotRoot $OutRoot
  if ($unsafe -and -not $script:AllowUnsafeSnapshot) {
    throw ("Refusing to write snapshot {0}: {1}. Snapshots contain WARP private keys; keep them off OneDrive. Use -Force only if you accept that." -f $OutRoot, $unsafe)
  }

  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $name = $stamp
  if ($Tag) {
    $safe = ($Tag -replace '[^\w\-]', '-').Trim('-')
    if ($safe) { $name = "$stamp-$safe" }
  }
  $snapDir = Join-Path $OutRoot $name
  $n = 1
  while (Test-Path -LiteralPath $snapDir) {
    $n++
    $snapDir = Join-Path $OutRoot "$name-$n"
  }
  New-Item -ItemType Directory -Path $snapDir -Force | Out-Null

  $files = Get-IncludeFiles -SourceRoot $SourceRoot -IncludeExternal $IncludeExternal
  if ($files.Count -eq 0) { throw "No files matched the include set under $SourceRoot" }

  $entries = New-Object System.Collections.ArrayList
  $errors = New-Object System.Collections.ArrayList
  $totalBytes = [Int64]0

  foreach ($f in $files) {
    try {
      $storedRel = Get-StoredRel $f.Kind $f.Rel
      $dst = Join-Path $snapDir ($storedRel.Replace('/', '\'))
      $dstDir = Split-Path -Parent $dst
      if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
      $hash = Get-Sha256 $f.Abs
      [IO.File]::Copy($f.Abs, $dst, $true)
      $size = (Get-Item -LiteralPath $dst).Length
      [void]$entries.Add([pscustomobject]@{
        Kind = $f.Kind
        Rel = $f.Rel
        Stored = $storedRel
        Size = $size
        Sha256 = $hash
        Source = $f.Abs
      })
      $totalBytes += $size
    } catch {
      [void]$errors.Add("$($f.Rel): $($_.Exception.Message)")
    }
  }

  $state = $null
  try { $state = Get-StateCapture -Root $SourceRoot } catch { $state = @{ error = $_.Exception.Message } }

  $manifest = [pscustomobject]@{
    Tool = 'oc-snapshot'
    Version = 1
    Name = (Split-Path -Leaf $snapDir)
    Created = (Get-Date).ToString('o')
    SourceRoot = (Resolve-Path -LiteralPath $SourceRoot).Path
    IncludesExternal = $IncludeExternal
    FileCount = $entries.Count
    TotalBytes = $totalBytes
    Errors = @($errors.ToArray())
    Entries = @($entries.ToArray())
    State = $state
  }

  Write-Utf8NoBom (Join-Path $snapDir 'MANIFEST.json') ($manifest | ConvertTo-Json -Depth 8)

  $sums = New-Object System.Text.StringBuilder
  foreach ($e in $entries) {
    [void]$sums.AppendLine(("{0} *{1}" -f $e.Sha256, $e.Stored))
  }
  Write-Utf8NoBom (Join-Path $snapDir 'SHA256SUMS.txt') $sums.ToString()

  Write-Utf8NoBom (Join-Path $snapDir 'STATE.json') ($state | ConvertTo-Json -Depth 8)

  return [pscustomobject]@{
    Name = $manifest.Name
    Dir = $snapDir
    FileCount = $entries.Count
    TotalBytes = $totalBytes
    Errors = @($errors.ToArray())
  }
}

function Get-StateCapture([string]$Root) {
  $cap = [ordered]@{
    capturedAt = (Get-Date).ToString('o')
    sourceRoot = (Resolve-Path -LiteralPath $Root).Path
    machine = $env:COMPUTERNAME
    active = $null
    method = $null
    warp = $null
    gateway = $null
    pid = $null
  }
  $st = Join-Path $Root 'wgcf-accounts\state.json'
  if (Test-Path -LiteralPath $st) {
    try {
      $s = Get-Content -LiteralPath $st -Raw -Encoding UTF8 | ConvertFrom-Json
      $cap.active = $s.active
      $cap.method = $s.method
    } catch { }
  }
  $cfg = Join-Path $Root 'config.json'
  if (Test-Path -LiteralPath $cfg) {
    try {
      $c = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($c.PSObject.Properties.Name -contains 'warp') { $cap.warp = $c.warp }
    } catch { }
  }
  $pidFile = Join-Path $Root 'oc2api.pid'
  if (Test-Path -LiteralPath $pidFile) {
    try { $cap.pid = (Get-Content -LiteralPath $pidFile -Raw).Trim() } catch { }
  }
  try {
    $r = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/healthz' -TimeoutSec 3 -UseBasicParsing
    $cap.gateway = @{ status = [int]$r.StatusCode; body = ($r.Content -as [string]) }
  } catch {
    $cap.gateway = @{ status = 'unreachable'; error = $_.Exception.Message }
  }
  return [pscustomobject]$cap
}

function Get-TargetPath {
  param($Entry, [string]$Target, [string]$ExtRoot)
  if ($Entry.Kind -eq 'external') { return (Join-Path $ExtRoot $Entry.Rel) }
  return (Join-Path $Target $Entry.Rel)
}

function Resolve-ExternalRoot {
  param([string]$Target, [string]$Override)
  if ($Override) { return $Override }
  $proj = (Resolve-Path -LiteralPath $script:ProjectRoot).Path.TrimEnd('\')
  $tgt = (Resolve-Path -LiteralPath $Target).Path.TrimEnd('\')
  if ($tgt.Equals($proj, [StringComparison]::OrdinalIgnoreCase)) {
    return $script:RealExternalDir
  }
  return (Join-Path $tgt '_external')
}

function Test-SnapshotIntegrity([string]$SnapDir) {
  $man = Read-Manifest $SnapDir
  $bad = New-Object System.Collections.ArrayList
  $checked = 0
  foreach ($e in $man.Entries) {
    $checked++
    $p = Join-Path $SnapDir ($e.Stored.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
      [void]$bad.Add("$($e.Stored): missing"); continue
    }
    $size = (Get-Item -LiteralPath $p).Length
    if ($size -ne [int64]$e.Size) { [void]$bad.Add("$($e.Stored): size $size != $($e.Size)"); continue }
    $h = Get-Sha256 $p
    if ($h -ne $e.Sha256) { [void]$bad.Add("$($e.Stored): hash $h != $($e.Sha256)") }
  }
  return [pscustomobject]@{ Manifest = $man; Checked = $checked; Failures = @($bad.ToArray()) }
}

function Test-LiveIntegrity([string]$SnapDir, [string]$Target, [string]$ExtRoot) {
  $man = Read-Manifest $SnapDir
  $bad = New-Object System.Collections.ArrayList
  $checked = 0
  foreach ($e in $man.Entries) {
    $checked++
    $p = Get-TargetPath $e $Target $ExtRoot
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
      [void]$bad.Add("$($e.Rel): missing at $p"); continue
    }
    $h = Get-Sha256 $p
    if ($h -ne $e.Sha256) { [void]$bad.Add("$($e.Rel): hash $h != $($e.Sha256)") }
  }
  return [pscustomobject]@{ Manifest = $man; Checked = $checked; Failures = @($bad.ToArray()) }
}

function Format-Bytes([int64]$n) {
  if ($n -ge 1MB) { return ('{0:N2} MB' -f ($n / 1MB)) }
  if ($n -ge 1KB) { return ('{0:N1} KB' -f ($n / 1KB)) }
  return "$n B"
}

# ---------------------------------------------------------------- dispatch

switch ($Mode) {

  'backup' {
    if (-not (Test-Path -LiteralPath $SnapshotRoot)) { New-Item -ItemType Directory -Path $SnapshotRoot -Force | Out-Null }
    $includeExt = -not $NoExternal
    Write-Info "Backing up curated state from $script:ProjectRoot"
    $res = New-Snapshot -SourceRoot $script:ProjectRoot -OutRoot $SnapshotRoot -IncludeExternal $includeExt -Tag $Label
    Write-Ok ("Snapshot: {0}" -f $res.Dir)
    Write-Ok ("Files: {0}   Size: {1}" -f $res.FileCount, (Format-Bytes $res.TotalBytes))
    if ($res.Errors.Count -gt 0) {
      Write-Err "Completed with $($res.Errors.Count) error(s):"
      $res.Errors | ForEach-Object { Write-Err "  $_" }
      exit 1
    }
    Write-Ok "Backup OK"
    exit 0
  }

  'list' {
    $names = @(Get-SnapshotNames)
    if ($names.Count -eq 0) { Write-Warn "No snapshots under $SnapshotRoot"; exit 0 }
    Write-Info "Snapshots under $SnapshotRoot"
    $rows = foreach ($name in $names) {
      $dir = Join-Path $SnapshotRoot $name
      try {
        $m = Read-Manifest $dir
        [pscustomobject]@{
          Name = $name
          Files = $m.FileCount
          Size = Format-Bytes ([int64]$m.TotalBytes)
          Created = ([datetime]$m.Created).ToString('yyyy-MM-dd HH:mm:ss')
          External = [bool]$m.IncludesExternal
        }
      } catch {
        [pscustomobject]@{ Name = $name; Files = '?'; Size = '?'; Created = '?'; External = '?' }
      }
    }
    $rows | Format-Table -AutoSize
    exit 0
  }

  'verify' {
    $dir = Resolve-SnapshotDir $Snapshot
    Write-Info "Verifying snapshot: $dir"
    $r = Test-SnapshotIntegrity $dir
    if ($r.Failures.Count -eq 0) {
      Write-Ok ("Snapshot OK: {0} files verified" -f $r.Checked)
    } else {
      Write-Err ("Snapshot FAILED: {0} of {1} file(s)" -f $r.Failures.Count, $r.Checked)
      $r.Failures | ForEach-Object { Write-Err "  $_" }
    }
    if ($Live) {
      $target = if ($TargetRoot) { (Resolve-Path -LiteralPath $TargetRoot).Path } else { $script:ProjectRoot }
      $ext = Resolve-ExternalRoot -Target $target -Override $ExternalRoot
      Write-Info "Comparing live target: $target"
      $lr = Test-LiveIntegrity $dir $target $ext
      if ($lr.Failures.Count -eq 0) {
        Write-Ok ("Live OK: {0} files match snapshot" -f $lr.Checked)
      } else {
        Write-Err ("Live DIFFERS: {0} of {1} file(s)" -f $lr.Failures.Count, $lr.Checked)
        $lr.Failures | ForEach-Object { Write-Err "  $_" }
        exit 1
      }
    }
    if ($r.Failures.Count -gt 0) { exit 1 }
    exit 0
  }

  'restore' {
    $dir = Resolve-SnapshotDir $Snapshot
    $target = if ($TargetRoot) { $TargetRoot } else { $script:ProjectRoot }
    if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
    $target = (Resolve-Path -LiteralPath $target).Path
    $ext = Resolve-ExternalRoot -Target $target -Override $ExternalRoot

    Write-Info "Snapshot: $dir"
    Write-Info "Target:   $target"
    if ($ext) { Write-Info "External: $ext" }

    $pre = $null
    if (-not $SkipSafety) {
      $isReal = $target.TrimEnd('\').Equals($script:ProjectRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)
      $existing = @(Get-IncludeFiles -SourceRoot $target -IncludeExternal $isReal)
      if ($existing.Count -eq 0) {
        Write-Warn "Target has no curated files yet; skipping pre-restore safety snapshot."
      } else {
        if (-not (Test-Path -LiteralPath $SnapshotRoot)) { New-Item -ItemType Directory -Path $SnapshotRoot -Force | Out-Null }
        $preRoot = if ($PreRestoreRoot) { $PreRestoreRoot } else { Join-Path $SnapshotRoot '_pre-restore' }
        Write-Info "Safety snapshot of target before restore..."
        $pre = New-Snapshot -SourceRoot $target -OutRoot $preRoot -IncludeExternal $isReal -Tag 'pre-restore'
        Write-Ok ("Safety snapshot: {0}" -f $pre.Dir)
      }
    }

    $man = Read-Manifest $dir
    $copied = 0
    $failed = New-Object System.Collections.ArrayList

    foreach ($e in $man.Entries) {
      try {
        $src = Join-Path $dir ($e.Stored.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "snapshot file missing: $src" }
        $dst = Get-TargetPath $e $target $ext
        $dstDir = Split-Path -Parent $dst
        if ($dstDir -and -not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
        [IO.File]::Copy($src, $dst, $true)
        $h = Get-Sha256 $dst
        if ($h -ne $e.Sha256) { throw "post-copy hash mismatch at $dst" }
        $copied++
      } catch {
        [void]$failed.Add("$($e.Rel): $($_.Exception.Message)")
      }
    }

    $preInfo = [pscustomobject]@{
      restoredAt = (Get-Date).ToString('o')
      snapshot = $man.Name
      target = $target
      externalRoot = $ext
      safetySnapshot = if ($pre) { $pre.Dir } else { $null }
      copied = $copied
      failed = @($failed.ToArray())
    }
    Write-Utf8NoBom (Join-Path $dir 'PRE-RESTORE.json') ($preInfo | ConvertTo-Json -Depth 6)

    if ($failed.Count -eq 0) {
      Write-Ok ("Restore OK: {0} files restored and hash-verified" -f $copied)
      exit 0
    }
    Write-Err ("Restore FAILED: {0} error(s), {1} file(s) copied" -f $failed.Count, $copied)
    $failed | ForEach-Object { Write-Err "  $_" }
    exit 1
  }
}
