# openhop-patch.ps1 - bounded-retry wrapper for openhop's WARP listener (:40000).
# Usage: openhop-patch.ps1 [-Status] | -Install | -Uninstall | -Test [-Deep]
#
# openhop re-copies scripts/zen_proxy.py from its PyInstaller bundle on every deploy, so the patch
# lives in the user's site-packages (sitecustomize.py + zen_proxy_wait.py) and wraps the module at
# import time instead of editing openhop files. Fail-closed behaviour is preserved; only a refusal
# that a rebinding listener can recover from is retried, and never past the budget.

[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Status')]
    [switch]$Status,

    [Parameter(ParameterSetName = 'Install')]
    [switch]$Install,

    [Parameter(ParameterSetName = 'Uninstall')]
    [switch]$Uninstall,

    [Parameter(ParameterSetName = 'Test')]
    [switch]$Test,

    # Also import the real zen_proxy and assert the wrapper landed (read-only, no traffic).
    [switch]$Deep,

    # Seconds the wrapper may keep retrying before it propagates NoRealIpError.
    [double]$BudgetSec = 20
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$SourceDir = Join-Path $PSScriptRoot 'openhop-wait'
$ScriptFiles = @('sitecustomize.py', 'zen_proxy_wait.py')
$OpenhopScripts = Join-Path $env:LOCALAPPDATA 'openhop\scripts'
$Marker = 'oc-openhop-wait-patch'

function Get-Python {
    foreach ($name in @('python', 'py')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    throw 'python not found on PATH'
}

function Get-UserSite {
    $py = Get-Python
    $out = & $py -c "import site; print(site.getusersitepackages())" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "python could not report site.getusersitepackages(): $out" }
    return ($out | Select-Object -First 1).ToString().Trim()
}

function Assert-Parse {
    if (-not (Test-Path $PSCommandPath)) { return }
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $msg = ($errors | ForEach-Object { $_.Message }) -join '; '
        throw "parse errors in openhop-patch.ps1: $msg"
    }
}

function Get-FileState {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    $item = Get-Item $Path
    return [pscustomobject]@{ Path = $Path; Length = $item.Length; Hash = (Get-FileHash $Path -Algorithm SHA256).Hash }
}

function Show-Status {
    $site = Get-UserSite
    Write-Host "openhop-patch status"
    Write-Host "  source   : $SourceDir"
    Write-Host "  target   : $site"
    Write-Host "  python   : $(Get-Python)"

    foreach ($name in $ScriptFiles) {
        $src = Join-Path $SourceDir $name
        if (-not (Test-Path $src)) { Write-Host ("  {0,-18}: MISSING in repo" -f $name); continue }
        $dst = Join-Path $site $name
        $srcState = Get-FileState $src
        $dstState = Get-FileState $dst
        if (-not $dstState) {
            Write-Host ("  {0,-18}: not installed" -f $name)
        } elseif ($dstState.Hash -eq $srcState.Hash) {
            Write-Host ("  {0,-18}: installed (matches repo)" -f $name)
        } else {
            Write-Host ("  {0,-18}: installed but DIFFERS from repo (rerun -Install)" -f $name)
        }
    }

    $py = Get-Python
    $probe = & $py -c "import sys; print(','.join(type(f).__name__ for f in sys.meta_path[:2]))" 2>&1
    if ($LASTEXITCODE -eq 0) {
        if ("$probe" -match '_Finder') {
            Write-Host "  sitecustomize  : active in a fresh interpreter"
        } else {
            Write-Host "  sitecustomize  : NOT active (found: $probe)"
        }
    } else {
        Write-Host "  sitecustomize  : probe failed: $probe"
    }

    $keeper = Get-CimInstance Win32_Process -Filter "Name='pythonw.exe' or Name='python.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match 'warp_keeper\.py' }
    if ($keeper) {
        $ids = ($keeper | ForEach-Object { $_.ProcessId }) -join ', '
        Write-Host "  keeper running : pid $ids (started before the patch -> restart openhop to load it)"
    } else {
        Write-Host "  keeper running : no (next start picks the patch up)"
    }

    $versionFile = Join-Path $env:LOCALAPPDATA 'openhop\worker_version.txt'
    if (Test-Path $versionFile) {
        Write-Host "  worker version : $((Get-Content $versionFile -Raw).Trim())"
    }
}

function Install-Patch {
    Assert-Parse
    $site = Get-UserSite
    if (-not (Test-Path $site)) {
        New-Item -ItemType Directory -Path $site -Force | Out-Null
    }
    foreach ($name in $ScriptFiles) {
        $src = Join-Path $SourceDir $name
        if (-not (Test-Path $src)) { throw "missing source file: $src" }
        $dst = Join-Path $site $name
        if ((Test-Path $dst) -and -not (Select-String -Path $dst -Pattern $Marker -Quiet)) {
            $bak = "$dst.ocbak"
            if (-not (Test-Path $bak)) { Copy-Item $dst $bak }
            Write-Host "  backup: $bak"
        }
        Copy-Item $src $dst -Force
        Write-Host "  installed: $dst"
    }

    $py = Get-Python
    $probe = & $py -c "import sitecustomize, zen_proxy_wait; print(zen_proxy_wait.budget_sec())" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "installed modules fail to import: $probe" }
    Write-Host "  import check: ok (budget $probe s)"

    $finder = & $py -c "import sys; print(any(type(f).__name__ == '_Finder' for f in sys.meta_path))" 2>&1
    if ("$finder".Trim() -ne 'True') { throw "sitecustomize did not install its finder (got: $finder)" }
    Write-Host "  finder: installed"

    if ($Deep) { Test-Wrapper -UseRealModule $true }

    Write-Host ''
    Write-Host "The running keeper holds the old zen_proxy in memory. Restart openhop (or let it cycle"
    Write-Host "the keeper) to load the wrapper."
}

function Uninstall-Patch {
    $site = Get-UserSite
    foreach ($name in $ScriptFiles) {
        $dst = Join-Path $site $name
        if (-not (Test-Path $dst)) { Write-Host "  absent: $dst"; continue }
        if (-not (Select-String -Path $dst -Pattern $Marker -Quiet)) {
            Write-Host "  kept (not ours): $dst"; continue
        }
        Remove-Item $dst -Force
        Write-Host "  removed: $dst"
        $bak = "$dst.ocbak"
        if (Test-Path $bak) {
            Move-Item $bak $dst -Force
            Write-Host "  restored: $dst"
        }
    }
}

function Test-Wrapper {
    param([bool]$UseRealModule = $false)

    $py = Get-Python
    $root = Join-Path $env:TEMP ("openhop-wait-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $siteDir = Join-Path $root 'site'
    $modDir = Join-Path $root 'mods'
    New-Item -ItemType Directory -Path $siteDir -Force | Out-Null
    New-Item -ItemType Directory -Path $modDir -Force | Out-Null

    foreach ($name in $ScriptFiles) {
        Copy-Item (Join-Path $SourceDir $name) (Join-Path $siteDir $name) -Force
    }

    $fake = @'
class NoRealIpError(ConnectionRefusedError):
    pass


CALLS = []


def _open_warp_direct(clean_host, port, warp_state):
    CALLS.append((clean_host, port))
    raise NoRealIpError(
        "WARP proxy (port 40000) isn't answering (ConnectionRefusedError); "
        "not sending OpenCode out with your own IP"
    )
'@
    Set-Content -Path (Join-Path $modDir 'zen_proxy.py') -Value $fake -Encoding UTF8

    $runner = @'
import json
import os
import sys
import time

import zen_proxy
import zen_proxy_wait

out = {}
out["patched"] = bool(getattr(zen_proxy._open_warp_direct, zen_proxy_wait.MARKER, False))
if not out["patched"]:
    raise SystemExit("zen_proxy._open_warp_direct was not wrapped")

start = time.monotonic()
try:
    zen_proxy._open_warp_direct("api.opencode.ai", 443, None)
except zen_proxy.NoRealIpError:
    out["waited"] = round(time.monotonic() - start, 3)
else:
    raise SystemExit("expected NoRealIpError to survive the wait")

out["calls"] = len(zen_proxy.CALLS)
if out["calls"] < 3:
    raise SystemExit("retried only %d time(s)" % out["calls"])
if out["waited"] < 1.0:
    raise SystemExit("did not wait (%.3fs)" % out["waited"])

leak_calls = []


def _leak():
    leak_calls.append(1)
    raise zen_proxy.NoRealIpError(
        "WARP proxy is leaking the real IP (warp=off); refusing OpenCode traffic"
    )


wrapped = zen_proxy_wait.wrap_open_warp_direct(_leak, zen_proxy.NoRealIpError, budget=20.0)
leak_start = time.monotonic()
try:
    wrapped()
except zen_proxy.NoRealIpError:
    pass
out["leak_ms"] = round((time.monotonic() - leak_start) * 1000)
if len(leak_calls) != 1:
    raise SystemExit("a real leak refusal was retried %d time(s)" % len(leak_calls))
if out["leak_ms"] > 500:
    raise SystemExit("a real leak refusal was delayed (%d ms)" % out["leak_ms"])

again = zen_proxy_wait.wrap_open_warp_direct(zen_proxy._open_warp_direct, zen_proxy.NoRealIpError)
out["idempotent"] = bool(getattr(again, zen_proxy_wait.MARKER, False))
if not out["idempotent"]:
    raise SystemExit("re-wrapping produced an unmarked function")

print(json.dumps(out))
'@
    $runnerPath = Join-Path $root 'run_test.py'
    Set-Content -Path $runnerPath -Value $runner -Encoding UTF8

    $oldPath = $env:PYTHONPATH
    $oldBudget = $env:OUC_WARP_PROXY_WAIT_SEC
    $oldServer = $env:OUC_STRICT_PROXY
    try {
        $env:PYTHONPATH = "$siteDir;$modDir"
        $env:OUC_WARP_PROXY_WAIT_SEC = '2'
        $env:OUC_STRICT_PROXY = '0'
        $out = & $py $runnerPath 2>&1
        $code = $LASTEXITCODE
    } finally {
        $env:PYTHONPATH = $oldPath
        $env:OUC_WARP_PROXY_WAIT_SEC = $oldBudget
        $env:OUC_STRICT_PROXY = $oldServer
    }

    if ($code -ne 0) { throw "isolated wrapper test failed (exit $code): $out" }
    Write-Host "  isolated test : $out"

    if ($UseRealModule) {
        $real = Join-Path (Get-UserSite) 'zen_proxy_wait.py'
        if (-not (Test-Path $real)) { throw 'zen_proxy_wait.py not installed; run -Install first' }
        $check = @'
import sys
sys.path.insert(0, r"__SCRIPTS__")
import zen_proxy
import zen_proxy_wait
print(bool(getattr(zen_proxy._open_warp_direct, zen_proxy_wait.MARKER, False)))
'@
        $check = $check.Replace('__SCRIPTS__', $OpenhopScripts)
        $checkPath = Join-Path $root 'real_check.py'
        Set-Content -Path $checkPath -Value $check -Encoding UTF8
        $res = & $py $checkPath 2>&1
        if ($LASTEXITCODE -ne 0) { throw "real zen_proxy import check failed: $res" }
        if ("$res".Trim() -ne 'True') { throw 'real zen_proxy._open_warp_direct is not wrapped' }
        Write-Host "  real module   : wrapped ($OpenhopScripts)"
    }

    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

switch ($PSCmdlet.ParameterSetName) {
    'Install'   { Install-Patch }
    'Uninstall' { Uninstall-Patch }
    'Test'      { Test-Wrapper -UseRealModule $Deep }
    default     { Show-Status }
}
