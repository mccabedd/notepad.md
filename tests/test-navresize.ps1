param([string]$Exe)
# Pack #1: resizing the side panel (Vault / Outline) by its right edge.
# Runs in the isolated test profile (NOTEPADMD_TEST_DIR); no folders or notes are touched.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 15000))])"
}

$sleep = "const sleep = (ms) => new Promise(r => setTimeout(r, ms));"
$navW = "Math.round(document.getElementById('nav').getBoundingClientRect().width)"
# Drags the splitter by dx with real mouse events, pausing before mouseup so the in-drag state can be read.
$drag = "$sleep const drag = async (dx) => { const bar = document.getElementById('nav-splitter'); const r = bar.getBoundingClientRect(); const x = r.left + r.width / 2, y = r.top + 40; bar.dispatchEvent(new MouseEvent('mousedown', { button: 0, clientX: x, clientY: y, bubbles: true, cancelable: true })); for (let i = 1; i <= 5; i++) { window.dispatchEvent(new MouseEvent('mousemove', { clientX: x + dx * i / 5, clientY: y, bubbles: true })); await sleep(10); } const during = [$navW, settings.navWidth, document.body.classList.contains('nav-resizing')]; window.dispatchEvent(new MouseEvent('mouseup', { button: 0, clientX: x + dx, clientY: y, bubbles: true })); await sleep(50); return during; };"

Start-App $Exe $null
$r = J "$sleep setNav(true, 'vault'); await sleep(200); return JSON.stringify([$navW, settings.navWidth, window.innerWidth])"
T 'Panel opens at the default 240 px' $r ($r -match '^\[240,240,\d+\]$')
$winW = [int](($r -replace '^\[\d+,\d+,(\d+)\]$', '$1'))

# ---------- drag ----------
$r = J "$drag const during = await drag(100); return JSON.stringify([during, $navW, settings.navWidth, document.body.classList.contains('nav-resizing')])"
T 'Drag wider: follows the mouse, the setting changes only when the drag ends' $r ($r -eq '[[340,240,true],340,340,false]')
$r = J "$drag await drag(-1000); return JSON.stringify([$navW, settings.navWidth])"
T 'Drag far left: stops at the 180 px minimum' $r ($r -eq '[180,180]')
$r = J "$drag await drag(5000); const ed = window.innerWidth - document.getElementById('nav').getBoundingClientRect().right; return JSON.stringify([$navW === Math.round(navMaxWidth()), Math.round(ed) >= 300, settings.navWidth === $navW])"
T 'Drag far right: the editor keeps at least 300 px' $r ($r -eq '[true,true,true]')

# ---------- double-click resets ----------
$r = J "$sleep document.getElementById('nav-splitter').dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); await sleep(50); return JSON.stringify([$navW, settings.navWidth])"
T 'Double-click the edge: back to 240 px' $r ($r -eq '[240,240]')

# ---------- window narrower than the preferred width ----------
$r = J "$drag await drag(160); return JSON.stringify([$navW, settings.navWidth])"
T 'Set a preferred width of 400 px' $r ($r -eq '[400,400]')
Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 600; height = 700; deviceScaleFactor = 0; mobile = $false } | Out-Null
$r = J "$sleep await sleep(200); const s = document.getElementById('sidebar'); const sw = s && !s.classList.contains('hidden') ? s.offsetWidth : 0; return JSON.stringify([window.innerWidth, $navW === 600 - 300 - sw, settings.navWidth])"
T 'Narrow window (600 px): panel shrinks so the editor keeps 300 px, preferred width not changed' $r ($r -eq '[600,true,400]')
Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 400; height = 700; deviceScaleFactor = 0; mobile = $false } | Out-Null
$r = J "$sleep await sleep(200); return JSON.stringify([$navW, settings.navWidth])"
T 'Very narrow window (400 px): panel stays at the 180 px minimum' $r ($r -eq '[180,400]')
Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null
$r = J "$sleep await sleep(200); return JSON.stringify([window.innerWidth, $navW, settings.navWidth])"
T 'Window wide again: the preferred 400 px comes back' $r ($r -eq "[$winW,400,400]")

# ---------- persists across a restart ----------
$r = J "await saveSessionNow(); return 'saved'"
Stop-App
Start-App $Exe $null -KeepSession
$r = J "$sleep await sleep(300); return JSON.stringify([settings.navOpen, settings.navWidth, $navW])"
T 'Restart: panel open again at 400 px' $r ($r -eq '[true,400,400]')

# ---------- collapse and expand ----------
$r = J "$sleep setNav(false); await sleep(100); setNav(true, 'vault'); await sleep(100); return JSON.stringify([$navW, settings.navWidth])"
T 'Collapse and expand: 400 px kept' $r ($r -eq '[400,400]')

# ---------- restart while the real window is too narrow ----------
$resize = "const sz = async (w, h) => { const tw = window.__TAURI__.window; const dpi = window.__TAURI__.dpi || tw; await tw.getCurrentWindow().setSize(new dpi.LogicalSize(w, h)); await sleep(500); };"
$r = J "$sleep $resize await sz(620, 700); const s = document.getElementById('sidebar'); const sw = s && !s.classList.contains('hidden') ? s.offsetWidth : 0; return JSON.stringify([$navW === Math.max(180, window.innerWidth - 300 - sw), $navW < 400, settings.navWidth])"
T 'Real window made narrow: panel clamped, preferred 400 px kept' $r ($r -eq '[true,true,400]')
J "await saveSessionNow(); return 1" | Out-Null
Stop-App
Start-App $Exe $null -KeepSession
$r = J "$sleep await sleep(300); return JSON.stringify([window.innerWidth < 700, $navW < 400, settings.navWidth])"
T 'Restart while clamped: still clamped, preferred width still 400 px' $r ($r -eq '[true,true,400]')
$r = J "$sleep $resize await sz(1100, 700); return JSON.stringify([$navW, settings.navWidth])"
T 'Window widened after that restart: 400 px restored' $r ($r -eq '[400,400]')

# ---------- the Outline view uses the same width ----------
$r = J "$sleep setNav(true, 'outline'); await sleep(200); return JSON.stringify([settings.navView, $navW])"
T 'Outline view shares the panel width' $r ($r -eq '["outline",400]')

Stop-App
Start-App $Exe $null
Stop-App

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
