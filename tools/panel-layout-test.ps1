# panel-layout-test.ps1 - layout gate for the Direct-client WARP card.
# Usage: panel-layout-test.ps1 [-Path <gui.ps1>]
#
# Parses every New-Btn coordinate in the card band and asserts the buttons do not
# overlap each other or spill outside the card, that the four removed shortcuts
# stay removed, and that the kept controls are still present. Source only: no GUI
# is launched. Exit 0 clean / 1 on any finding.
param([string]$Path)

$ErrorActionPreference = 'Stop'

$guiPath = if ($Path) { $Path } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'oc-unlimited-gui.ps1' }
if (-not (Test-Path $guiPath)) { throw "missing gui script: $guiPath" }

$results = New-Object System.Collections.ArrayList
function Add-Result([string]$name, [bool]$ok, [string]$detail) {
    [void]$results.Add([pscustomobject]@{ Name = $name; Ok = $ok; Detail = $detail })
}

# ---- parse gate ----
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tokens, [ref]$errors)
if ($errors -and $errors.Count -gt 0) {
    throw "parse errors: $(($errors | ForEach-Object { $_.Message }) -join '; ')"
}
Add-Result 'gui parses' $true ''

$gui = [IO.File]::ReadAllText($guiPath)

# ---- collect card controls from source ----
# Card: New-Card 'Direct-client WARP (opencode lane)' 20 472 900 160
# Inner band used by the three button rows: y 504..628, x 40..900.
$cardTop = 504
$cardBottom = 628
$cardLeft = 40
$cardRight = 900

$buttons = @()
foreach ($m in [regex]::Matches($gui, "(?m)New-Btn\s+'([^']*)'\s+(\d+)\s+(\d+)(?:\s+(\d+))?(?:\s+(\d+))?")) {
    $label = $m.Groups[1].Value
    $x = [int]$m.Groups[2].Value
    $y = [int]$m.Groups[3].Value
    $w = if ($m.Groups[4].Success) { [int]$m.Groups[4].Value } else { 150 }
    $h = if ($m.Groups[5].Success) { [int]$m.Groups[5].Value } else { 32 }
    if ($y -lt $cardTop -or $y -gt $cardBottom) { continue }
    $buttons += [pscustomobject]@{ Label = $label; X = $x; Y = $y; W = $w; H = $h; R = ($x + $w); B = ($y + $h) }
}

# The wgcf row is built in a loop (`New-Btn $pair.Text $x 554 $pair.W 32`), so the
# regex above cannot see it. Reproduce that row from its pair table.
$loop = [regex]::Match($gui, '(?s)foreach \(\$pair in @\((.*?)\)\) \{')
if ($loop.Success) {
    $pairRe = @'
Text='([^']+)';\s+Cmd='[^']+';\s+Color=\$[A-Za-z.]+;\s*W=(\d+)
'@
    $x = 40
    foreach ($pm in [regex]::Matches($loop.Groups[1].Value, $pairRe)) {
        $w = [int]$pm.Groups[2].Value
        $buttons += [pscustomobject]@{ Label = $pm.Groups[1].Value; X = $x; Y = 554; W = $w; H = 32; R = ($x + $w); B = (554 + 32) }
        $x += ($w + 8)
    }
}
Add-Result 'card buttons found' ($buttons.Count -ge 16) "$($buttons.Count) buttons in the card band"

# ---- removed controls must be gone ----
$gone = @('Rotation', 'Blocks', 'WARP Diag', 'wgcf List')
foreach ($g in $gone) {
    $hit = @($buttons | Where-Object { $_.Label -eq $g }).Count
    Add-Result ("removed control is gone: $g") ($hit -eq 0) "matches=$hit"
}

# ---- kept controls must still be there ----
$kept = @('Fresh WARP Block', 'Our Free Model', 'Auto-Rotate', 'Force Rotate',
          'wgcf Download', 'wgcf Register', 'wgcf Fresh', 'Unlock Desktop',
          'wgcf Use', 'Usque Lane', 'Connect WARP', 'Connect wgcf',
          'Test Proxies', 'Proxy Fallback', 'Auto-Scale', 'Watchdog')
$missing = @()
foreach ($k in $kept) {
    if (@($buttons | Where-Object { $_.Label -eq $k }).Count -eq 0) { $missing += $k }
}
Add-Result 'all kept controls are still present' ($missing.Count -eq 0) "missing=$($missing -join ',')"

# ---- no overlaps, inside the card ----
$overlaps = @()
for ($i = 0; $i -lt $buttons.Count; $i++) {
    for ($j = $i + 1; $j -lt $buttons.Count; $j++) {
        $a = $buttons[$i]
        $b = $buttons[$j]
        $xHit = ($a.X -lt $b.R) -and ($b.X -lt $a.R)
        $yHit = ($a.Y -lt $b.B) -and ($b.Y -lt $a.B)
        if ($xHit -and $yHit) {
            $overlaps += ("{0}({1},{2}..{3},{4}) x {5}({6},{7}..{8},{9})" -f $a.Label, $a.X, $a.Y, $a.R, $a.B, $b.Label, $b.X, $b.Y, $b.R, $b.B)
        }
    }
}
Add-Result 'no two card buttons overlap' ($overlaps.Count -eq 0) ($overlaps -join ' | ')

$spill = @($buttons | Where-Object { $_.X -lt $cardLeft -or $_.R -gt $cardRight -or $_.Y -lt $cardTop -or $_.B -gt $cardBottom })
Add-Result 'every card button stays inside the card' ($spill.Count -eq 0) `
    (($spill | ForEach-Object { "$($_.Label) $($_.X)..$($_.R) $($_.Y)..$($_.B)" }) -join ' | ')

# three distinct rows, each ending well clear of the card edge
$rows = @($buttons | Group-Object Y | Sort-Object { [int]$_.Name })
Add-Result 'card uses three tidy rows' ($rows.Count -eq 3) `
    (($rows | ForEach-Object { "y=$($_.Name): $($_.Count)" }) -join ' ')

# ---- lane buttons keep their handlers regardless of position ----
Add-Result 'lane buttons still wired' `
    (($gui -match "New-Btn 'Connect WARP'") -and ($gui -match "Run-Mgr @\('lane-connect', 'warp'\)") -and `
     ($gui -match "New-Btn 'Connect wgcf'") -and ($gui -match "Run-Mgr @\('lane-connect', 'wgcf'\)")) ''
Add-Result 'lane-connect still runs elevated' `
    ([bool]([regex]::IsMatch($gui, "(?s)function Test-AdminCommand.*?'lane-connect'"))) ''

# ---- report ----
foreach ($r in $results) {
    $tag = if ($r.Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("  {0}  {1}  ({2})" -f $tag, $r.Name, $r.Detail)
}
$fails = @($results | Where-Object { -not $_.Ok }).Count
Write-Host ("{0}/{1} passed" -f ($results.Count - $fails), $results.Count)
if ($fails -gt 0) { exit 1 }
exit 0
