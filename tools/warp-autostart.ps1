[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'oc2api.ps1'
$entry = Join-Path $root 'OpenCode Unlimited WARP.cmd'

# Bring the model router up in parallel with the panel: opencode-unlimited
# points at :8083, but router startup must not delay the WARP panel/gateway.
try {
  $routerArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $engine + '"'), 'router', 'start')
  Start-Process -FilePath 'powershell.exe' -ArgumentList $routerArgs -WindowStyle Hidden | Out-Null
} catch {
  # Router failure is not fatal to the panel - preflight reports it.
}

Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c "' + $entry + '"') -WorkingDirectory $root -WindowStyle Hidden | Out-Null
