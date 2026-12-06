param([string]$Exe)
# Pack 5 H: the offline Help window (About > Help, the About box's Help button).
# One window labelled "help" showing the bundled help.html; it may not call the app's commands
# (custom or plugin), navigate elsewhere, open windows or load anything from the web; Esc closes it,
# the main window keeps its menu and focus, and the Advanced Find pop-out is not affected.
# The manual itself is checked against the menus in src-tauri\src\main.rs.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function NR([string]$name, $why) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = 'NOT RUN'; Actual = "$why" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()" }

if (-not ('HelpWin' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class HelpWin {
    [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
    delegate bool EnumProc(IntPtr h, IntPtr l);
    // The visible top-level window of process pid whose title is exactly t.
    public static IntPtr Find(uint pid, string t) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == pid && IsWindowVisible(h)) {
                var sb = new StringBuilder(256); GetWindowText(h, sb, 256);
                if (sb.ToString() == t) { found = h; return false; }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@
}

# ---------- the manual against the source (no app needed) ----------
$root = Split-Path $PSScriptRoot -Parent
$html = [IO.File]::ReadAllText("$root\ui\help.html")
$main = [IO.File]::ReadAllText("$root\src-tauri\src\main.rs")
$decoded = [Net.WebUtility]::HtmlDecode(($html -replace '<[^>]+>', ' '))
$labels = [regex]::Matches($main, '(?:MenuItem::with_id|check)\(\s*(?:app,\s*)?"[^"]+",\s*"([^"\\]+)') | ForEach-Object { $_.Groups[1].Value }
$labels += [regex]::Matches($main, 'Submenu::with_(?:items|id)\(\s*app,\s*(?:"[^"]+",\s*)?"([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
$labels = $labels | ForEach-Object { ($_ -replace '&&', '&' -replace '\.\.\.$', [string][char]0x2026).Trim() } | Where-Object { $_ -and $_ -notmatch '^\(No recent' -and $_ -notmatch '^(File|Edit|View|Search|About)$' } | Sort-Object -Unique
# Language names are listed by group in the manual; the groups themselves must be there.
$langs = [regex]::Matches($main, '\("[a-z0-9]+", "([^"]+)"\)') | ForEach-Object { $_.Groups[1].Value }
$missing = $labels | Where-Object { $langs -notcontains $_ -and -not $decoded.Contains($_) }
T 'H: every native menu command in main.rs is named in the manual' ("$($labels.Count) labels; missing: " + ($missing -join ', ')) (-not $missing -and $labels.Count -gt 50)
$accels = [regex]::Matches($main, 'Some\("((?:CmdOrCtrl|Alt|Shift|F)[^"]*)"\)') | ForEach-Object { $_.Groups[1].Value -replace 'CmdOrCtrl', 'Ctrl' } | Sort-Object -Unique
$accels += 'Ctrl+,', 'Ctrl++'
$noKey = $accels | Where-Object { -not $decoded.Contains($_) }
T 'H: every menu shortcut in main.rs is in the manual' ("$($accels.Count) keys; missing: " + ($noKey -join ', ')) (-not $noKey)
$ids = [regex]::Matches($html, '\sid="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
$hrefs = [regex]::Matches($html, 'href="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
$bad = $hrefs | Where-Object { $_ -ne 'help.css' -and -not ($_.StartsWith('#') -and $ids -contains $_.Substring(1)) }
T 'H: every link in the manual is an internal target or the local stylesheet' ("$($hrefs.Count) links; bad: " + ($bad -join ', ')) (-not $bad -and $hrefs.Count -gt 25)
$remote = [regex]::Matches($html, '(?:src|href)="(?:https?:|//)').Count + [regex]::Matches([IO.File]::ReadAllText("$root\ui\help.css"), 'url\(').Count
T 'H: no remote resources (src/href/url()) in help.html or help.css' $remote ($remote -eq 0)
$f1 = [regex]::IsMatch($decoded, '\bF1\b') -or $decoded -match 'GitHub Sync'
T 'H: no F1 shortcut and no GitHub Sync in the manual' $f1 (-not $f1)

function Help-Targets {
    $port = $(if ($env:NOTEPADMD_TEST_PORT) { [int]$env:NOTEPADMD_TEST_PORT } else { 9333 })
    @((Invoke-RestMethod "http://127.0.0.1:$port/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.url -match '/help\.html' })
}
$script:hws = $null; $script:hid = 0
function Help-Connect {
    for ($i = 0; $i -lt 30; $i++) { $t = @(Help-Targets); if ($t.Count) { break }; Start-Sleep -Milliseconds 250 }
    if (-not $t.Count) { return $false }
    if ($script:hws) { try { $script:hws.Dispose() } catch {} }
    $script:hws = New-Object System.Net.WebSockets.ClientWebSocket
    $script:hws.ConnectAsync([Uri]$t[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
    return $true
}
function HJ([string]$js) {
    $script:hid++; $id = $script:hid
    $expr = "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()"
    $msg = @{ id = $id; method = 'Runtime.evaluate'; params = @{ expression = $expr; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 6 -Compress
    $b = [Text.Encoding]::UTF8.GetBytes($msg)
    $script:hws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
    $cts = New-Object Threading.CancellationTokenSource 20000
    try {
        while ($true) {
            $buf = New-Object byte[] 1048576; $sb = New-Object Text.StringBuilder
            do { $r = $script:hws.ReceiveAsync([ArraySegment[byte]]$buf, $cts.Token).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count)) } while (-not $r.EndOfMessage)
            $resp = $sb.ToString() | ConvertFrom-Json
            if ($resp.id -eq $id) { if ($resp.result.exceptionDetails) { return 'EXC ' + $resp.result.exceptionDetails.text }; return $resp.result.result.value }
        }
    } catch { return 'NO REPLY (' + $_.Exception.InnerException.Message + ')' }
}

$work = "$sp\workhelp"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$note = "$work\note.md"
[IO.File]::WriteAllText($note, "# Note`r`n`r`nbody`r`n", (New-Object Text.UTF8Encoding $false))
$noteBytes = [IO.File]::ReadAllBytes($note)

try {
Start-App $Exe $note
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => false; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); window.__toasts = []; const st = showToast; showToast = (m, ms) => { window.__toasts.push(String(m)); return st(m, ms); }; return 1" | Out-Null
$pid0 = [uint32]$script:proc.Id
$mainH = [KB]::MainWin($pid0)
$menu0 = [HelpWin]::GetMenuItemCount([HelpWin]::GetMenu($mainH))
T 'Main window has its native menu (File, Edit, View, Search, About)' $menu0 ($menu0 -eq 5)
$r = J "return [document.getElementById('about-help') && document.getElementById('about-help').textContent, typeof openHelp].join('|')"
T 'About box has a Help button; openHelp exists' $r ($r -eq 'Help|function')

# ---------- open from the About box ----------
$r = J "showAbout(); await __wait(200); document.getElementById('about-help').click(); await __wait(1500); return [aboutEl.classList.contains('hidden'), __toasts.join(';')].join('|')"
T 'About > Help button closes About and opens Help without an error' $r ($r -eq 'true|')
$ok = Help-Connect
T 'A page showing help.html exists' $ok $ok
$hw = [HelpWin]::Find($pid0, 'notepad.md Help')
T 'Help is a visible window titled "notepad.md Help"' $hw ($hw -ne [IntPtr]::Zero)
$hm = if ($hw -ne [IntPtr]::Zero) { [HelpWin]::GetMenu($hw) } else { 'n/a' }
T 'Help window has no native menu (removed safely)' $hm ($hm -eq [IntPtr]::Zero)
$fg = [KB]::GetForegroundWindow()
T 'Help window is in front after opening' "$fg vs $hw" ($fg -eq $hw)

# ---------- singleton ----------
$r = J "openHelp(); await __wait(500); openHelp(); await __wait(800); return __toasts.join(';')"
$n = @(Help-Targets).Count
T 'Opening again keeps exactly one Help window' "targets=$n toasts=$r" ($n -eq 1 -and -not $r)
$r = Eval "window.__TAURI__ && window.__TAURI__.event ? (window.__TAURI__.event.emit('menu-help'), 'emitted') : 'no event api'"
Start-Sleep -Milliseconds 900
$n = @(Help-Targets).Count
T 'The menu-help event (About > Help) also reuses the one window' "$r targets=$n" ($n -eq 1)

# A minimized Help window is restored and brought to the front, not duplicated (H01).
[void][HelpWin]::ShowWindow($hw, 6)
Start-Sleep -Milliseconds 400
$min = [HelpWin]::IsIconic($hw)
[void](J "openHelp(); await __wait(900); return 1")
$n = @(Help-Targets).Count
$fg = [KB]::GetForegroundWindow()
$icon = [HelpWin]::IsIconic($hw)
T 'Opening Help while it is minimized restores and focuses the same window' "wasMin=$min nowMin=$icon targets=$n fg=$fg help=$hw" ($min -and -not $icon -and $n -eq 1 -and $fg -eq $hw)

# Landmarks, headings and tab order (H03).
[void](Help-Connect)
$r = HJ "await new Promise((r) => document.readyState === 'complete' ? r() : addEventListener('load', r)); const f = Array.from(document.querySelectorAll('a[href], button, input, select, textarea, [tabindex]')).filter((e) => e.tabIndex >= 0); return [document.querySelectorAll('header').length, !!document.querySelector('nav[aria-label]'), document.querySelectorAll('main').length, document.querySelectorAll('h1').length, document.querySelectorAll('main section:not(:has(> h2))').length, document.querySelectorAll('[tabindex]:not([tabindex=""-1""])').length, f[0] && f[0].className, f.length > 25].join('|')"
T 'Help has header, named contents nav, one main and h1, a heading per section, no forced tab order, skip link first' $r ($r -eq '1|true|1|1|0|0|skip|true')
$r = HJ "document.querySelector('a.skip').click(); await new Promise((r) => setTimeout(r, 100)); const a = document.activeElement; return [a.tagName, a.closest('section') && a.closest('section').id].join('|')"
T 'The skip link moves focus to the start of the manual' $r ($r -eq 'H2|start')

# Small window: contents above the manual, nothing wider than the window (H04).
$rc = New-Object HelpWin+RECT
[void][HelpWin]::GetWindowRect($hw, [ref]$rc)
[void][HelpWin]::SetWindowPos($hw, [IntPtr]::Zero, $rc.Left, $rc.Top, 440, 520, 0x0014)
Start-Sleep -Milliseconds 600
$r = HJ "const n = document.querySelector('nav').getBoundingClientRect(), m = document.getElementById('manual').getBoundingClientRect(); return [innerWidth < 640, n.bottom <= m.top + 1, document.documentElement.scrollWidth <= innerWidth, m.height > 100].join('|')"
T 'A small Help window stacks the contents above the manual with no sideways scrolling' $r ($r -eq 'true|true|true|true')
[void][HelpWin]::SetWindowPos($hw, [IntPtr]::Zero, $rc.Left, $rc.Top, $rc.Right - $rc.Left, $rc.Bottom - $rc.Top, 0x0014)
Start-Sleep -Milliseconds 400

# ---------- content, theme, keyboard ----------
[void](Help-Connect)
$r = HJ "await new Promise((r) => document.readyState === 'complete' ? r() : addEventListener('load', r)); return [location.protocol + '//' + location.host + location.pathname, document.title, document.querySelectorAll('nav a').length, document.querySelectorAll('main section h2').length, !!document.querySelector('header img[src=""app-icon.png""]'), document.querySelector('header img').naturalWidth > 0].join('|')"
T 'Help shows the bundled help.html with contents, sections and the local icon' $r ($r -match '^http://tauri\.localhost/help\.html\|notepad\.md Help\|\d+\|\d+\|true\|true$')
$mainTheme = J "return document.documentElement.getAttribute('data-theme')"
$r = HJ "return document.documentElement.getAttribute('data-theme')"
T 'Help starts in the main window theme' "$mainTheme / $r" ($r -eq $mainTheme -and $r)
$other = if ($mainTheme -eq 'dark') { 'light' } else { 'dark' }
[void](J "invoke('cmd_help_theme', { theme: '$other' }); await __wait(400); return 1")
$r = HJ "return document.documentElement.getAttribute('data-theme')"
T 'Theme changes reach the open Help window' $r ($r -eq $other)
[void](J "invoke('cmd_help_theme', { theme: '<img src=x onerror=alert(1)>' }); await __wait(400); return 1")
$r = HJ "return document.documentElement.getAttribute('data-theme')"
T 'A theme that is not dark is sent as light (fixed values only)' $r ($r -eq 'light')
[void](J "invoke('cmd_help_theme', { theme: '$mainTheme' }); await __wait(300); return 1")
$r = HJ "const a = document.querySelector('nav a[href=""#wiki""]'); a.click(); await new Promise((r) => setTimeout(r, 300)); const h = document.activeElement; return [h.tagName, h.textContent, h.closest('section').id, a.getAttribute('aria-current'), location.pathname].join('|')"
T 'A contents link moves focus to its section heading and marks itself' $r ($r -eq 'H2|Wiki links|wiki|true|/help.html')
$r = HJ "const bad = [...document.querySelectorAll('a[href]')].filter((a) => { const h = a.getAttribute('href'); return !h.startsWith('#') || !document.getElementById(h.slice(1)); }).map((a) => a.getAttribute('href')); return bad.length + ':' + bad.join(',')"
T 'Every link in the running page is an internal target' $r ($r -eq '0:')
$r = HJ "return performance.getEntriesByType('resource').map((e) => new URL(e.name).host).filter((h) => h !== 'tauri.localhost' && h !== 'ipc.localhost').join(',') || 'local only'"
T 'No outbound requests from Help (resource timing)' $r ($r -eq 'local only')

# ---------- powers ----------
$r = HJ "if (!window.__TAURI_INTERNALS__) return 'no ipc'; try { await window.__TAURI_INTERNALS__.invoke('cmd_read_file', { path: '$($note.Replace('\','\\'))' }); return 'ALLOWED'; } catch (e) { return 'denied: ' + e; }"
T 'Help cannot call app commands (cmd_read_file)' $r ($r -eq 'no ipc' -or $r -match "^denied: .*can't use the app's commands")
$r = HJ "if (!window.__TAURI_INTERNALS__) return 'no ipc'; try { await window.__TAURI_INTERNALS__.invoke('cmd_help_open', { theme: 'dark' }); return 'ALLOWED'; } catch (e) { return 'denied: ' + e; }"
T 'Help cannot call its own window commands either' $r ($r -eq 'no ipc' -or $r -match '^denied: ')
$r = HJ "if (!window.__TAURI_INTERNALS__) return 'no ipc'; const out = []; for (const [c, a] of [['plugin:clipboard-manager|read_text', {}], ['plugin:dialog|open', {}], ['plugin:fs|read_text_file', { path: 'C:\\Windows\\win.ini' }], ['plugin:shell|open', { path: 'https://example.com' }], ['plugin:opener|open_url', { url: 'https://example.com' }], ['plugin:event|emit', { event: 'menu-open', payload: null }], ['plugin:webview|create_webview_window', { options: { label: 'x', url: 'https://example.com' } }], ['plugin:window|close', { label: 'main' }]]) { try { await window.__TAURI_INTERNALS__.invoke(c, a); out.push(c + '=ALLOWED'); } catch (e) { out.push('denied'); } } return out.join(',')"
T 'Help cannot use clipboard, dialog, fs, shell, opener, event, webview or window plugins' $r ($r -eq 'no ipc' -or $r -notmatch 'ALLOWED')
$n2 = @(Help-Targets).Count; $mainAlive = (J "return 1") -eq 1
T 'Main window and the one Help window are unaffected by those attempts' "help=$n2 main=$mainAlive" ($n2 -eq 1 -and $mainAlive)
$r = HJ "const s = document.createElement('script'); s.textContent = 'window.__inl = 1'; document.head.appendChild(s); return String(window.__inl === 1)"
T 'Inline scripts are blocked by the CSP in Help' $r ($r -eq 'false')
$r = HJ "const w = window.open('about:blank'); const w2 = window.open('https://example.com/'); return [w === null, w2 === null].join('|')"
Start-Sleep -Milliseconds 400
$n = @((Invoke-RestMethod "http://127.0.0.1:$(if ($env:NOTEPADMD_TEST_PORT) { $env:NOTEPADMD_TEST_PORT } else { 9333 })/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' }).Count
T 'Help cannot open windows (about:blank or remote)' "$r pages=$n" ($r -eq 'true|true' -and $n -eq 2)
foreach ($u in 'https://example.com/', 'index.html', 'help.html?x=1', 'http://localhost/help.html', 'file:///C:/Windows/win.ini') {
    [void](HJ "setTimeout(() => { location.href = '$u'; }, 0); return 1")
    Start-Sleep -Milliseconds 900
    [void](Help-Connect)
    $r = HJ "return location.href"
    T "Help cannot navigate to $u" $r ($r -match '^http://tauri\.localhost/help\.html(#.*)?$')
}
$r = HJ "return String(typeof window.npHelpSetTheme)"
T 'Help page is still the manual (script loaded) after the attempts' $r ($r -eq 'function')

# ---------- close ----------
[void](J "return 1")
$before = J "return [getActive().path, getActive().content.length, getActive().dirty === true].join('|')"
$ok = [KB]::ForceForeground($hw); Start-Sleep -Milliseconds 300
if ([KB]::GetForegroundWindow() -eq $hw) {
    # A real Esc, sent only while Help is in front (never into whatever else someone is using).
    [KB]::Key(0x1B, $false); Start-Sleep -Milliseconds 40; [KB]::Key(0x1B, $true)
    Start-Sleep -Milliseconds 1200
    $n = @(Help-Targets).Count
    T 'Esc closes Help (real key press)' "foreground=$ok targets=$n" ($n -eq 0)
    # The page going is not enough: the native window must go too (no empty Help window left behind).
    $hw2 = [HelpWin]::Find($pid0, 'notepad.md Help')
    T 'Esc leaves no empty native Help window behind' $hw2 ($hw2 -eq [IntPtr]::Zero)
} else {
    NR 'Esc closes Help (real key press)' "Help could not be brought to the front (foreground=$([KB]::GetForegroundWindow()))"
    NR 'Esc leaves no empty native Help window behind' 'Esc not sent'
    [void][HelpWin]::PostMessage($hw, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 1200
}
$fg = [KB]::GetForegroundWindow()
T 'Focus returns to the main window' "$fg vs $mainH" ($fg -eq $mainH)
$menu1 = [HelpWin]::GetMenuItemCount([HelpWin]::GetMenu($mainH))
T 'Main window still has its native menu after Help closed' $menu1 ($menu1 -eq 5)
$after = J "return [getActive().path, getActive().content.length, getActive().dirty === true].join('|')"
T 'The note is untouched by opening and closing Help' "$before -> $after" ($before -eq $after -and $after -notmatch '\|true$')
$same = [Linq.Enumerable]::SequenceEqual([byte[]]$noteBytes, [byte[]][IO.File]::ReadAllBytes($note))
T 'The note file on disk is byte-identical' $same $same

# A closed Help window comes back fresh.
[void](J "openHelp(); await __wait(1500); return 1")
[void](Help-Connect)
$r = HJ "return [location.hash, document.documentElement.getAttribute('data-theme')].join('|')"
T 'Reopened Help starts fresh at the top (no old state)' $r ($r -eq "|$mainTheme")

# The title-bar close (WM_CLOSE, as the X button sends) also closes it fully and returns focus.
$hw3 = [HelpWin]::Find($pid0, 'notepad.md Help')
[void][HelpWin]::PostMessage($hw3, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
Start-Sleep -Milliseconds 1200
$n = @(Help-Targets).Count
$hw4 = [HelpWin]::Find($pid0, 'notepad.md Help')
$fg = [KB]::GetForegroundWindow()
T 'Closing Help from its title bar removes page and window; focus returns to main' "targets=$n win=$hw4 fg=$fg main=$mainH" ($n -eq 0 -and $hw4 -eq [IntPtr]::Zero -and $fg -eq $mainH)
[void](J "openHelp(); await __wait(1500); return 1")
[void](Help-Connect)

# ---------- with the Advanced Find pop-out ----------
$r = J "openFindBar(true); await __wait(300); advPopBtn.click(); await __wait(1500); return String(advPoppedOut())"
T 'Advanced Find pops out while Help is open' $r ($r -eq 'true')
$n = @(Help-Targets).Count
$pages = @((Invoke-RestMethod "http://127.0.0.1:$(if ($env:NOTEPADMD_TEST_PORT) { $env:NOTEPADMD_TEST_PORT } else { 9333 })/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' }).Count
T 'Main, Help and the pop-out all exist' "help=$n pages=$pages" ($n -eq 1 -and $pages -eq 3)
[void](HJ "setTimeout(() => window.close(), 0); return 1")
Start-Sleep -Milliseconds 1200
$r = J "return [advPoppedOut(), !!advPopup && !advPopup.closed].join('|')"
$n = @(Help-Targets).Count
T 'Closing Help leaves the Advanced Find pop-out open' "$r help=$n" ($r -eq 'true|true' -and $n -eq 0)
[void](J "openHelp(); await __wait(1500); return 1")
$r = J "advPopBtn.click(); await __wait(900); return [advPoppedOut(), advPane.ownerDocument === document].join('|')"
$n = @(Help-Targets).Count
T 'Docking Advanced Find again leaves Help open' "$r help=$n" ($r -eq 'false|true' -and $n -eq 1)
$menu2 = [HelpWin]::GetMenuItemCount([HelpWin]::GetMenu($mainH))
T 'Main menu intact with Help open after pop-out round trip' $menu2 ($menu2 -eq 5)

$r = J "return [!!window.__initError, (window.__msgs || []).length, __toasts.join(';')].join('|')"
T 'No start-up error, message or error toast in the main window' $r ($r -eq 'false|0|')

# ---------- shutdown ----------
$procId = $script:proc.Id
[void](Eval "setTimeout(() => window.__TAURI_INTERNALS__.invoke('plugin:window|close', { label: 'main' }).catch(() => {}), 0); 1")
$gone = $false
for ($i = 0; $i -lt 40; $i++) { Start-Sleep -Milliseconds 250; if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { $gone = $true; break } }
T 'Closing the main window with Help open ends the app (Help closes too)' $gone $gone
} finally {
    if ($script:hws) { try { $script:hws.Dispose() } catch {} }
    Stop-App
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = @($results | Where-Object Result -eq 'PASS').Count
$f = @($results | Where-Object Result -eq 'FAIL').Count
$nr = @($results | Where-Object Result -eq 'NOT RUN').Count
"PASS: $p  FAIL: $f  NOT RUN: $nr"
