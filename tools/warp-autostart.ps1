[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'oc2api.ps1'
$entry = Join-Path $root 'OpenCode Unlimited WARP.cmd'

# Bring the model router up first: opencode-unlimited points at :8083 and an
# autostart that only opens the panel leaves the WARP model dead on login.
try {
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $engine router start | Out-Null
} catch {
  # Router failure is not fatal to the panel - preflight reports it.
}

Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c "' + $entry + '"') -WorkingDirectory $root -WindowStyle Hidden | Out-Null
