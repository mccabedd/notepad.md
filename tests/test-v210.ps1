param([string]$Exe)
# Advanced Find: columns fit their text (unless dragged), long lines scroll sideways, the two rows of
# filters and options, Maximize / Restore icons, and a narrow window never scrolls the whole app.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workv210"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
$long = 'x' * 600
[IO.File]::WriteAllText("$work\app.log", "2026-12-04 08:00:01 INFO short line`r`n2026-12-04 08:00:02 ERROR $long END`r`n2026-12-04 08:00:03 WARN another`r`n", $utf8)
$w = $work.Replace('\', '\\')

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => {}; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null

# ---------- the two rows ----------
$r = J "await openPath('$w\\app.log'); openFindBar(true); findState.paneHeight = 320; applyAdvancedVisibility(); await __wait(500); return [...advPane.querySelectorAll('.adv-filter-row')].map((row) => [...row.querySelectorAll('select, input, button')].filter((e) => e.offsetParent).map((e) => e.id).join(',')).join(' / ')"
T 'Row 1: Show, Find, Hide, From, To, Layout; row 2: Readable time, Match case, Whole word, Regex, Wildcard, In, Add Bookmarks, Bookmarks' $r ($r -eq 'adv-levels,adv-find,adv-hide,adv-from,adv-to,adv-layout,adv-clear-filters / adv-readable,adv-case,adv-word,adv-regex,adv-wild,adv-scope,adv-add-bm,adv-prev-bm,adv-next-bm')
$r = J "return [advPane.querySelector('#adv-prev-bm').textContent, advPane.querySelector('#adv-next-bm').textContent, advPane.querySelector('.adv-bm-nav').textContent.trim()].join('|')"
T 'Bookmark buttons are arrows only' $r ($r -eq '◀|▶|Bookmarks: ◀▶')

# ---------- Maximize / Restore ----------
$r = J "const a = [advMax.getAttribute('aria-label'), !!advMax.querySelector('rect'), advMax.textContent.trim()]; advMax.click(); await __wait(200); const b = [advMax.getAttribute('aria-label'), !!advMax.querySelector('path'), getComputedStyle(document.querySelector('.main-area')).display]; advMax.click(); await __wait(200); return a.concat(b, [advMax.getAttribute('aria-label')]).join('|')"
T 'Maximize is the one-square icon, Restore the two-square icon' $r ($r -eq 'Maximize|true||Restore|true|none|Maximize')

# ---------- columns fit their text ----------
$r = J "await __wait(200); const cut = [...advRows.querySelectorAll('.adv-row .c:not(.c-text)')].filter((c) => c.scrollWidth > c.clientWidth + 1).length; const hc = [...advHeader.querySelectorAll('.c:not(.c-text)')].filter((c) => c.scrollWidth > c.clientWidth + 1).length; return [cut, hc, findState.colWidths.time < 170, findState.colWidths.line < 70, findState.colWidths.level < 90].join('|')"
T 'Every column is as wide as its text: nothing cut, narrower than the old fixed widths' $r ($r -eq '0|0|true|true|true')
$r = J "const h = advHeader.querySelector('[data-sort=time] .col-resize').getBoundingClientRect(); return Math.round(h.left + h.width / 2) + ',' + Math.round(h.top + h.height / 2) + ',' + findState.colWidths.time"
$hx, $hy, $tw = $r -split ','
Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = [int]$hx; y = [int]$hy; button = 'left'; clickCount = 1 } | Out-Null
Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseMoved'; x = [int]$hx + 80; y = [int]$hy; button = 'left' } | Out-Null
Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = [int]$hx + 80; y = [int]$hy; button = 'left'; clickCount = 1 } | Out-Null
$r = J "await __wait(200); const a = findState.colWidths.time; advFind.value = 'line'; advFind.dispatchEvent(new Event('input', { bubbles: true })); await __wait(500); const b = findState.colWidths.time; advFind.value = ''; advFind.dispatchEvent(new Event('input', { bubbles: true })); await __wait(500); return [a, b].join('|')"
$a, $b = $r -split '\|'
T 'A column dragged wider keeps its width when the list changes' "$tw -> $r" ([int]$a -ge [int]$tw + 70 -and $a -eq $b)
$r = J "const h = advHeader.querySelector('[data-sort=time] .col-resize'); h.dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); await __wait(200); return [findState.colWidths.time, !!findState.colManual.time].join('|')"
T 'Double-clicking its edge fits it to the text again' "$tw -> $r" ($r -eq "$tw|false")

# ---------- long lines scroll sideways ----------
$r = J "await __wait(200); const t = [...advRows.querySelectorAll('.c-text')].find((c) => c.textContent.includes('END')); const sideways = advBody.scrollWidth > advBody.clientWidth + 200; const whole = t.scrollWidth <= t.clientWidth + 1; const same = Math.abs(advHeader.scrollWidth - advRows.scrollWidth) <= 2; advBody.scrollLeft = advBody.scrollWidth; advBody.dispatchEvent(new Event('scroll')); await __wait(200); const end = t.getBoundingClientRect().right <= advBody.getBoundingClientRect().right + 2; const head = advHeader.style.transform; const sb = getComputedStyle(advBody).scrollbarColor === getComputedStyle(document.querySelector('.cm-scroller, .editor')).scrollbarColor; advBody.scrollLeft = 0; return [sideways, whole, same, end, head !== '' && head !== 'translateX(0px)', sb].join('|')"
T 'A line longer than the pane: the list scrolls sideways to its end, headings follow, same scrollbar style as the editor' $r ($r -eq 'true|true|true|true|true|true')

# ---------- a narrow window ----------
Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 520; height = 700; deviceScaleFactor = 1; mobile = $false } | Out-Null
$r = J "await __wait(500); const se = document.scrollingElement; const fb = findBar.getBoundingClientRect(); const out = [...findBar.querySelectorAll('button, input, label')].filter((e) => e.offsetParent && e.getBoundingClientRect().right > innerWidth + 1).map((e) => e.id || e.className); const advOut = [...advPane.querySelectorAll('button, input, select')].filter((e) => e.offsetParent && e.getBoundingClientRect().right > innerWidth + 1).map((e) => e.id); return [se.scrollWidth <= innerWidth, se.scrollHeight <= innerHeight, getComputedStyle(document.body).overflow, out.join(',') || 'all in', advOut.join(',') || 'all in'].join('|')"
T 'A narrow window: no scrollbars on the whole app, the find bar and Advanced Find wrap to fit' $r ($r -eq 'true|true|hidden|all in|all in')
Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null
J "closeFindBar(); return 1" | Out-Null
# ---------- the find bar: Find box, count, arrows, Clear, then the rest ----------
$r = J "openFindBar(); await __wait(200); findInput.value = 'line'; findInput.dispatchEvent(new Event('input')); await __wait(400); return [...findBar.children].filter((e) => e.offsetParent).map((e) => e.id || e.className).join(',') + '|' + findStatus.textContent"
T 'Find bar: Find box, x of xx, up, down, Clear, then the options, Replace, Bookmark All, Advanced' $r ($r -match '^find-box,find-status,find-prev,find-next,find-clear,find-toggles,find-box,replace-one,replace-all,find-bookmark,find-adv,find-close\|\d+ of \d+$')

# ---------- side by side ----------
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class Tile {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int l, t, r, b; }
  [StructLayout(LayoutKind.Sequential)] public struct MI { public int cb; public RECT mon, work; public uint flags; }
  [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int n);
  [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
  [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MI i);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr h);
  [DllImport("user32.dll")] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EP f, IntPtr l);
  public static void Aware() { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
  public static string Frame(uint pid, string title) {
    string o = null;
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); if (p != pid || !IsWindowVisible(h)) return true;
      var sb = new System.Text.StringBuilder(256); GetWindowText(h, sb, 256); if (!sb.ToString().StartsWith(title)) return true;
      RECT f; DwmGetWindowAttribute(h, 9, out f, Marshal.SizeOf(typeof(RECT)));
      var mi = new MI(); mi.cb = Marshal.SizeOf(mi); GetMonitorInfo(MonitorFromWindow(h, 2), ref mi);
      o = f.l + "," + f.t + "," + f.r + "," + f.b + "|" + mi.work.l + "," + mi.work.t + "," + mi.work.r + "," + mi.work.b; return false; }, IntPtr.Zero);
    return o;
  }
}
"@
[Tile]::Aware()
$full = (Resolve-Path $Exe).Path
$appPid = (Get-Process | Where-Object { $_.Path -and $_.Path -eq $full -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1).Id
$r = J "closeFindBar(); await openPath('$w\\app.log'); openFindBar(true); await __wait(400); document.getElementById('adv-tile').click(); await __wait(2000); return [advPoppedOut(), document.title].join('|')"
$main = [Tile]::Frame([uint32]$appPid, 'app.log')
$pop = [Tile]::Frame([uint32]$appPid, 'Advanced Find')
function Near($a, $b) { [Math]::Abs([int]$a - [int]$b) -le 2 }
$ok = $false
if ($main -and $pop) {
    $mf, $wk = $main -split '\|'; $pf, $wk2 = $pop -split '\|'
    $m = [int[]]($mf -split ','); $q = [int[]]($pf -split ','); $k = [int[]]($wk -split ',')
    $mid = $k[0] + [int][Math]::Floor(($k[2] - $k[0]) / 2)
    $ok = (Near $m[0] $k[0]) -and (Near $m[1] $k[1]) -and (Near $m[3] $k[3]) -and (Near $m[2] $mid) -and (Near $q[0] $mid) -and (Near $q[1] $k[1]) -and (Near $q[2] $k[2]) -and (Near $q[3] $k[3]) -and ($wk -eq $wk2)
}
T 'Side by side: Advanced Find pops out; the editor fills the left half of the screen, Advanced Find the right half' "$r main=$main pop=$pop" ($r -like 'true|*' -and $ok)
J "dockAdvanced(); await __wait(400); closeFindBar(); return 1" | Out-Null
# ---------- the menu bar after a pop-out ----------
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class MenuProbe {
  [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsMenu(IntPtr h);
}
"@
$full = (Resolve-Path $Exe).Path
$top = (Get-Process | Where-Object { $_.Path -and $_.Path -eq $full -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1).MainWindowHandle
$m0 = [MenuProbe]::GetMenu($top)
$r = J "openFindBar(true); await __wait(300); advPopBtn.click(); await __wait(1500); const out = advPoppedOut(); advPopBtn.click(); await __wait(1500); changeSetting('menuBar', false); await __wait(300); const shown = await invoke('cmd_toggle_menu_peek'); return [out, advPoppedOut(), shown].join('|')"
$m1 = [MenuProbe]::GetMenu($top)
J "changeSetting('menuBar', true); return 1" | Out-Null
T 'After popping Advanced Find out and back, Alt still shows the menu bar (its menu is not destroyed)' "$r menu=$([MenuProbe]::IsMenu($m1)) same=$($m0 -eq $m1)" ($r -eq 'true|false|true' -and [MenuProbe]::IsMenu($m1) -and $m0 -eq $m1 -and $m0 -ne [IntPtr]::Zero)
} finally { Stop-App }$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
