param([string]$Exe, [int]$Port = 9350)
# Pack #2 workstream C: Advanced Find pop-out / dock / side-by-side lifecycle, window placement
# (measured with Win32 in physical pixels), menu survival, restart after closing mid side-by-side,
# off-screen restore, failure injection, and the pop-out's window-creation / script policy.
# Runs on whatever monitors the PC has; multi-monitor, mixed-DPI and RDP cases are reported in the
# Pack #2 report as manual (they need hardware this suite can't create).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MW {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cb; public RECT rcMonitor, rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int ht, uint flags);
    public static void Place(IntPtr h, int x, int y, int w, int ht) { IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4)); try { ShowWindow(h, 9); System.Threading.Thread.Sleep(300); SetWindowPos(h, IntPtr.Zero, x, y, w, ht, 0x0014); } finally { SetThreadDpiAwarenessContext(old); } }
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr p, IntPtr after, string cls, string title);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    static string R(RECT r) { return r.L + "," + r.T + "," + r.R + "," + r.B; }
    // The visible frame (what the user sees as the window), in physical pixels.
    public static string Frame(IntPtr h) {
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try { RECT r; if (DwmGetWindowAttribute(h, 9, out r, Marshal.SizeOf(typeof(RECT))) != 0) GetWindowRect(h, out r); return R(r); }
        finally { SetThreadDpiAwarenessContext(old); }
    }
    public static string Work(IntPtr h) {
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try { var mi = new MONITORINFO(); mi.cb = Marshal.SizeOf(typeof(MONITORINFO)); GetMonitorInfo(MonitorFromWindow(h, 2), ref mi); return R(mi.rcWork) + "|" + R(mi.rcMonitor); }
        finally { SetThreadDpiAwarenessContext(old); }
    }
    // A top-level window of this process with this exact title (the pop-out).
    public static IntPtr ByTitle(uint pid, string title) {
        IntPtr h = IntPtr.Zero;
        while ((h = FindWindowEx(IntPtr.Zero, h, null, title)) != IntPtr.Zero) { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) return h; }
        return IntPtr.Zero;
    }
}
"@
function Rect([string]$s) { $a = $s.Split(',') | ForEach-Object { [int]$_ }; [pscustomobject]@{ L = $a[0]; T = $a[1]; R = $a[2]; B = $a[3] } }
function MainH { [KB]::MainWin([uint32]$script:proc.Id) }
function PopH { [MW]::ByTitle([uint32]$script:proc.Id, 'Advanced Find - notepad.md') }
function PopCount { @(Proc-Windows | Where-Object { $_ -match 'Advanced Find - notepad.md' }).Count }
function Near($a, $b, [int]$tol = 2) { [math]::Abs($a - $b) -le $tol }

$work = "$sp\workmultiwin"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
$lines = for ($i = 0; $i -lt 60000; $i++) { '2026-12-04 {0:00}:{1:00}:{2:00} host{3} app[{4}]: {5} message number {6} with some text' -f [int]($i / 3600 % 24), [int]($i / 60 % 60), ($i % 60), ($i % 7), (1000 + $i % 50), $(if ($i % 13 -eq 0) { 'error' } else { 'info' }), $i }
[IO.File]::WriteAllText("$work\big.log", ($lines -join "`r`n") + "`r`n", $utf8)
[IO.File]::WriteAllText("$work\note.md", "# note`r`n", $utf8)
$w = $work.Replace('\', '\\')
$prep = "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); window.__errs = []; window.addEventListener('error', (e) => window.__errs.push(e.message)); window.addEventListener('unhandledrejection', (e) => window.__errs.push(String(e.reason))); window.__tw = window.__TAURI__.window.getCurrentWindow(); window.__dpi = window.__TAURI__.dpi; return 1"
# Puts the main window, restored (not maximised), at a known place inside the work area.
function Place-Main {
    $wk = Rect (([MW]::Work((MainH))).Split('|')[0])
    for ($i = 0; $i -lt 3; $i++) {
        [MW]::Place((MainH), $wk.L + 60, $wk.T + 40, 1000, 700); Start-Sleep -Milliseconds 900
        $f = Rect ([MW]::Frame((MainH)))
        if (-not [MW]::IsZoomed((MainH)) -and ($f.R - $f.L) -lt 1100) { return }
    }
}
function Wait-Pop([bool]$want) { for ($i = 0; $i -lt 30; $i++) { if (((PopH) -ne [IntPtr]::Zero) -eq $want) { return $true }; Start-Sleep -Milliseconds 100 }; return $false }

try {
Start-App $Exe $null $Port
J $prep | Out-Null
$hMain = MainH
$menu0 = [MW]::GetMenuItemCount([MW]::GetMenu($hMain))
$wa = [MW]::Work($hMain)
T 'Display (information): work area | monitor, physical px' $wa $true
J "await openPath('$w\\note.md'); await openPath('$w\\big.log'); openFindBar(true); await layoutRunsSettled(getActive()); refreshAdvanced(); await __wait(300); return findState.rows.length" | Out-Null

# ---------- lifecycle: repeated pop out / dock ----------
$bad = @()
for ($k = 1; $k -le 8; $k++) {
    $a = J "advPopBtn.click(); await __wait(900); return [advPoppedOut(), advPane.ownerDocument !== document].join('|')"
    $nOut = PopCount
    $b = J "advPopBtn.click(); await __wait(500); return [advPoppedOut(), advPane.ownerDocument === document, document.querySelectorAll('#adv-pane').length, advPopup === null].join('|')"
    Start-Sleep -Milliseconds 300
    $nIn = PopCount
    if ($a -ne 'true|true' -or $nOut -ne 1 -or $b -ne 'false|true|1|true' -or $nIn -ne 0) { $bad += "cycle $k : $a / out=$nOut / $b / in=$nIn" }
}
T 'Pop out and dock 8 times: one pop-out window each time, none left after docking, one pane' ($(if ($bad) { $bad -join '; ' } else { 'ok' })) (-not $bad)
$menu1 = [MW]::GetMenuItemCount([MW]::GetMenu($hMain))
T 'The main window keeps its menu after 8 pop-out windows closed (earlier bug)' "items before=$menu0 after=$menu1" ($menu0 -gt 0 -and $menu1 -eq $menu0)
# No duplicated listeners: one row click moves the caret once, and one filter change renders once.
$r = J "let n = 0; const orig = window.refreshAdvanced; window.refreshAdvanced = function () { n++; return orig.apply(this, arguments); }; advFind.value = 'error'; advFind.dispatchEvent(new Event('input')); await __wait(800); window.refreshAdvanced = orig; advFind.value = ''; advFind.dispatchEvent(new Event('input')); await __wait(500); return [n, advPopObserver === null, advPopup === null].join('|')"
T 'After the cycles one filter change refreshes once; observer and window references are cleared' $r ($r -eq '1|true|true')

# ---------- failure injection ----------
$r = J "const o = window.open; window.open = () => null; advPopBtn.click(); await __wait(300); window.open = o; return [advPoppedOut(), advPane.ownerDocument === document, !advPane.classList.contains('hidden'), (findStatus.textContent || '').includes('could not be opened')].join('|')"
T 'Window creation fails: message shown, Advanced Find stays in the main window' $r ($r -eq 'false|true|true|true')
$r = J "const o = window.open; window.open = () => null; await tileSideBySide(); window.open = o; return [advPoppedOut(), sideBySide === null].join('|')"
$n = PopCount
T 'Side by side when the window cannot be made: nothing changes, no window' "$r pop=$n" ($r -eq 'false|true' -and $n -eq 0)
$r = J "const o = window.open; window.open = () => { throw new Error('blocked'); }; advPopBtn.click(); await __wait(300); window.open = o; return [advPoppedOut(), advPane.ownerDocument === document].join('|')"
T 'window.open throwing is handled the same way' $r ($r -eq 'false|true')
# Pop-out closed while a filter is being applied to a 60,000-line log.
$r = J "advPopBtn.click(); await __wait(900); advFind.value = 'message number 4'; advFind.dispatchEvent(new Event('input')); advPopup.close(); await __wait(1500); const n = findState.rows.length; advFind.value = ''; advFind.dispatchEvent(new Event('input')); await __wait(400); return [advPoppedOut(), advPane.ownerDocument === document, n > 0, __errs.length].join('|')"
T 'Pop-out closed during filtering: docks back, the filter result is kept, no script errors' $r ($r -eq 'false|true|true|0')
Start-Sleep -Milliseconds 300
T 'No pop-out window left after that' (PopCount) ((PopCount) -eq 0)

# ---------- side by side ----------
Place-Main
$before = [MW]::Frame($hMain)
$r = J "await tileSideBySide(); await __wait(900); return [advPoppedOut(), !!sideBySide].join('|')"
$hPop = PopH
$wk = Rect ($wa.Split('|')[0]); $m = Rect ([MW]::Frame($hMain)); $p = Rect ([MW]::Frame($hPop))
$geom = "work=$($wa.Split('|')[0]) main=$([MW]::Frame($hMain)) pop=$([MW]::Frame($hPop))"
T 'Side by side: on, Advanced Find popped out' $r ($r -eq 'true|true')
$ok = (Near $m.L $wk.L) -and (Near $m.T $wk.T) -and (Near $m.B $wk.B) -and (Near $p.R $wk.R) -and (Near $p.T $wk.T) -and (Near $p.B $wk.B) -and (Near $m.R $p.L 1) -and (Near ($m.R - $m.L) (($wk.R - $wk.L) / 2) 2)
T 'Editor frame fills the left half, Advanced Find the right half, frames meet (+-1 px), work area respected' $geom $ok
$tile1 = "$([MW]::Frame($hMain)) / $([MW]::Frame($hPop))"
$drift = @()
for ($k = 1; $k -le 4; $k++) {
    J "await tileSideBySide(); await __wait(700); return 1" | Out-Null   # second click: back
    $back = [MW]::Frame($hMain)
    $popGone = ((PopH) -eq [IntPtr]::Zero)
    J "await tileSideBySide(); await __wait(900); return 1" | Out-Null
    $tile = "$([MW]::Frame($hMain)) / $([MW]::Frame((PopH)))"
    if ($back -ne $before -or -not $popGone -or $tile -ne $tile1) { $drift += "round $k : back=$back popGone=$popGone tile=$tile" }
}
T 'Side by side on/off 4 more times: same halves every time, editor back to the same place, no drift' ($(if ($drift) { $drift -join '; ' } else { "before=$before tile=$tile1" })) (-not $drift)
# Docking (the pop-out button in the window) ends side by side cleanly.
$r = J "advPopBtn.click(); await __wait(800); return [advPoppedOut(), sideBySide === null, advPane.ownerDocument === document].join('|')"
Start-Sleep -Milliseconds 400
$after = [MW]::Frame($hMain)
T 'Docking during side by side ends it and puts the editor back' "$r main=$after (before $before)" ($r -eq 'false|true|true' -and $after -eq $before)
# A pop-out that was already out keeps its own place to go back to.
$r = J "advPopBtn.click(); await __wait(900); return 1"
$hPop = PopH
$pop0 = [MW]::Frame($hPop)
J "await tileSideBySide(); await __wait(900); await tileSideBySide(); await __wait(900); return 1" | Out-Null
$pop1 = [MW]::Frame((PopH)); $still = ((PopH) -ne [IntPtr]::Zero)
T 'Already popped out: side by side and back returns the pop-out to its own place and keeps it open' "pop before=$pop0 after=$pop1 open=$still" ($still -and $pop1 -eq $pop0)
J "advPopBtn.click(); await __wait(500); return 1" | Out-Null
# Maximised editor: side by side, then back to maximised.
J "await __tw.maximize(); await __wait(700); return 1" | Out-Null
$z0 = [MW]::IsZoomed($hMain)
J "await tileSideBySide(); await __wait(900); return 1" | Out-Null
$zTile = [MW]::IsZoomed($hMain)
J "await tileSideBySide(); await __wait(900); return 1" | Out-Null
$z1 = [MW]::IsZoomed($hMain)
T 'Maximised editor: un-maximised for side by side, maximised again after' "before=$z0 tiled=$zTile after=$z1" ($z0 -and -not $zTile -and $z1)

# ---------- close the app during side by side, then restart ----------
Place-Main
$before = [MW]::Frame($hMain)
J "await __wait(600); scheduleSessionSave(); await __wait(900); await tileSideBySide(); await __wait(1500); return 1" | Out-Null
$tiled = [MW]::Frame($hMain)
[void][MW]::PostMessage($hMain, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
$exited = $script:proc.WaitForExit(8000)
$left = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($sp) -and $_.ProcessName -match '^(notepad-md|notepad.md)$' }).Count
T 'Closing the app during side by side: it exits, nothing left running' "exited=$exited processesLeft=$left" ($exited -and $left -eq 0)
try { $script:ws.Dispose() } catch {}
Start-App $Exe $null $Port -KeepSession
J $prep | Out-Null
Start-Sleep -Milliseconds 1200
$hMain = MainH
$again = [MW]::Frame($hMain)
$r = J "return [advPoppedOut(), sideBySide === null, docs.some((d) => d.path && d.path.endsWith('big.log'))].join('|')"
T 'Restart after that: the editor opens where it was before side by side (not half the screen)' "before=$before tiled=$tiled restart=$again | $r" ($again -eq $before -and $r -eq 'false|true|true')
T 'Restart: no pop-out window comes back by itself' (PopCount) ((PopCount) -eq 0)
# Same with a maximised editor.
J "await __tw.maximize(); await __wait(900); scheduleSessionSave(); await __wait(900); openFindBar(true); await tileSideBySide(); await __wait(1500); return 1" | Out-Null
[void][MW]::PostMessage($hMain, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
$exited = $script:proc.WaitForExit(8000)
try { $script:ws.Dispose() } catch {}
Start-App $Exe $null $Port -KeepSession
J $prep | Out-Null
Start-Sleep -Milliseconds 1500
$hMain = MainH
T 'Maximised, closed during side by side: restarts maximised' "exited=$exited zoomed=$([MW]::IsZoomed($hMain))" ($exited -and [MW]::IsZoomed($hMain))

# ---------- a saved place that is no longer on any screen (unplugged monitor) ----------
# Wait for the window's own move/size tracking to settle first, or it overwrites the place set here.
[void][MW]::ShowWindow((MainH), 9)
$saved = J "await __wait(1500); windowState = { x: -32000, y: -32000, w: 9000, h: 6000, maximized: false }; scheduleSessionSave(); await __wait(1500); return JSON.stringify(windowState)"
Stop-App   # hard stop: the saved state above is what the next start reads
$onDisk = (Get-Content "$sp\appdata\session.json" -Raw) -match '-32000'
T 'Off-screen test setup: the unreachable place was saved' "$saved onDisk=$onDisk" $onDisk
Start-App $Exe $null $Port -KeepSession
J $prep | Out-Null
Start-Sleep -Milliseconds 1500
$hMain = MainH
$f = Rect ([MW]::Frame($hMain)); $mon = Rect (([MW]::Work($hMain)).Split('|')[1])
$inside = $f.L -ge $mon.L - 1 -and $f.T -ge $mon.T - 1 -and $f.R -le $mon.R + 1 -and $f.B -le $mon.B + 1
T 'Saved place on a screen that is gone: opens centred on the main screen and fits on it' "frame=$([MW]::Frame($hMain)) monitor=$(([MW]::Work($hMain)).Split('|')[1])" $inside

# ---------- pop-out policy ----------
J "openFindBar(true); advPopBtn.click(); await __wait(900); return 1" | Out-Null
$r = J "const w = window.open('https://example.invalid/', '_blank'); const w2 = window.open('file:///C:/Windows/win.ini', '_blank'); return [w === null, w2 === null].join('|')"
Start-Sleep -Milliseconds 500
T 'Pages cannot open web or file windows (only the about:blank pop-out is allowed)' "$r windows=$(PopCount)" ($r -eq 'true|true' -and (PopCount) -eq 1)
$r = J "const d = advPopup.document; d.body.insertAdjacentHTML('beforeend', '<img src=`"data:,`" onerror=`"window.opener.__pwn = 1`"><a id=`"x-l`" href=`"javascript:window.opener.__pwn=2`">x</a>'); d.getElementById('x-l').click(); await __wait(500); return String(window.__pwn === undefined)"
T 'The pop-out inherits the page''s script policy: inline handlers and javascript: links do not run' $r ($r -eq 'true')
$r = J "return [advPopup.location.href, advPopup.document.querySelectorAll('script').length].join('|')"
T 'The pop-out is about:blank with no scripts of its own' $r ($r -eq 'about:blank|0')
J "advPopBtn.click(); await __wait(500); return 1" | Out-Null
$r = J "return [__errs.length, !!window.__initError].join('|')"
T 'No script errors and no start-up error' $r ($r -eq '0|false')
} finally {
    Stop-App
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = @($results | Where-Object Result -eq 'PASS').Count
$f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
