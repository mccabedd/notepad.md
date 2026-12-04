param([string]$Exe)
# Toolbar Find / Advanced Find show and hide; Side by side goes back to how it was; the update box
# shows the whole release notes in a box that scrolls.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workv211"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
[IO.File]::WriteAllText("$work\app.log", "2026-12-04 08:00:01 INFO one`r`n2026-12-04 08:00:02 ERROR two`r`n", (New-Object Text.UTF8Encoding $false))
$w = $work.Replace('\', '\\')

Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Tile11 {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int l, t, r, b; }
  [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int n);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  public static void Maximize(IntPtr h) { ShowWindow(h, 3); }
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
      o = f.l + "," + f.t + "," + f.r + "," + f.b + (IsZoomed(h) ? ",max" : ""); return false; }, IntPtr.Zero);
    return o;
  }
}
"@
[Tile11]::Aware()

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => {}; clipboard.writeText = async (t) => {}; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null

# ---------- toolbar Find / Advanced Find ----------
$r = J "await openPath('$w\\app.log'); await __wait(300); const f = document.querySelector('.toolbar [data-cmd=find-replace]'); const a = document.querySelector('.toolbar [data-cmd=find-advanced]'); const st = () => [!findBar.classList.contains('hidden'), advancedActive(), f.classList.contains('active'), a.classList.contains('active')].join(','); const out = []; f.click(); await __wait(200); out.push(st()); f.click(); await __wait(200); out.push(st()); return out.join(' / ')"
T 'Toolbar Find: a click shows the find bar (button pressed), another hides it' $r ($r -eq 'true,false,true,false / false,false,false,false')
$r = J "const f = document.querySelector('.toolbar [data-cmd=find-replace]'); const a = document.querySelector('.toolbar [data-cmd=find-advanced]'); const st = () => [!findBar.classList.contains('hidden'), advancedActive(), f.classList.contains('active'), a.classList.contains('active')].join(','); const out = []; a.click(); await __wait(300); out.push(st()); a.click(); await __wait(300); out.push(st()); return out.join(' / ')"
T 'Toolbar Advanced Find: a click shows it, another hides it (and the find bar it opened)' $r ($r -eq 'true,true,false,true / false,false,false,false')
$r = J "const f = document.querySelector('.toolbar [data-cmd=find-replace]'); const a = document.querySelector('.toolbar [data-cmd=find-advanced]'); const st = () => [!findBar.classList.contains('hidden'), advancedActive()].join(','); const out = []; f.click(); await __wait(200); a.click(); await __wait(300); out.push(st()); a.click(); await __wait(300); out.push(st()); closeFindBar(); return out.join(' / ')"
T 'With the find bar already open, Advanced Find hides again and leaves the find bar open' $r ($r -eq 'true,true / true,false')

# ---------- side by side, and back ----------
$full = (Resolve-Path $Exe).Path
$appPid = [uint32](Get-Process | Where-Object { $_.Path -and $_.Path -eq $full -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1).Id
$before = [Tile11]::Frame($appPid, 'app.log')
$r = J "openFindBar(true); await __wait(300); advPane.querySelector('#adv-tile').click(); await __wait(2000); return [advPoppedOut(), advPane.querySelector('#adv-tile').classList.contains('active')].join(',')"
$tiled = [Tile11]::Frame($appPid, 'app.log')
$r2 = J "advPane.querySelector('#adv-tile').click(); await __wait(1200); return [advPoppedOut(), advPane.querySelector('#adv-tile').classList.contains('active')].join(',')"
$after = [Tile11]::Frame($appPid, 'app.log')
T 'Side by side, then a second click: Advanced Find comes back and the window returns to its place and size' "$r -> $r2  before=$before tiled=$tiled after=$after" ($r -eq 'true,true' -and $r2 -eq 'false,false' -and $tiled -ne $before -and $after -eq $before)
$r = J "advPane.querySelector('#adv-tile').click(); await __wait(2000); const a = advPoppedOut(); advPopBtn.click(); await __wait(1200); return [a, advPoppedOut(), advPane.querySelector('#adv-tile').classList.contains('active')].join(',')"
$after2 = [Tile11]::Frame($appPid, 'app.log')
T 'Side by side, then putting Advanced Find back with its own button: the window returns to its place too' "$r after=$after2" ($r -eq 'true,false,false' -and $after2 -eq $before)
J "closeFindBar(); return 1" | Out-Null

# From a maximised window: side by side, then back to maximised.
$mainH = (Get-Process -Id $appPid).MainWindowHandle
[Tile11]::Maximize($mainH); Start-Sleep -Milliseconds 800
$maxBefore = [Tile11]::Frame($appPid, 'app.log')
$r = J "openFindBar(true); await __wait(300); advPane.querySelector('#adv-tile').click(); await __wait(2000); const a = advPoppedOut(); advPane.querySelector('#adv-tile').click(); await __wait(1200); return [a, advPoppedOut()].join(',')"
Start-Sleep -Milliseconds 500
$maxAfter = [Tile11]::Frame($appPid, 'app.log')
T 'A maximised window goes side by side and comes back maximised' "$r before=$maxBefore after=$maxAfter" ($r -eq 'true,false' -and $maxBefore -like '*,max' -and $maxAfter -eq $maxBefore)
J "closeFindBar(); return 1" | Out-Null

# ---------- the update box ----------
$notes = "## notepad.md v9.9.9`n`nIf you have v1.3.0 or later, update.`n`n### Fixed`n" + ((1..60 | ForEach-Object { "- **Change $_** with ``code`` and a [link](https://example.com)" }) -join "`n") + "`n- LAST CHANGE`n`n### Download`n**[x.exe](https://example.com)** SHA-256`n`n### Licence`nMIT"
$jsNotes = ($notes | ConvertTo-Json)
$r = J "const t = releaseNotesText($jsNotes); const p = appAsk('Version 9.9.9 is available (you have 2.1.1).', { title: 'Update available', okLabel: 'Update now', cancelLabel: 'Later', notes: t, after: 'Download and install it now?' }); await __wait(300); const n = document.getElementById('save-ask-notes'); const box = document.querySelector('#save-ask .modal-panel').getBoundingClientRect(); const res = [n.textContent.includes('• Change 1 with code and a link'), n.textContent.includes('LAST CHANGE'), /Download|Licence|SHA-256|##|\*\*/.test(n.textContent), n.scrollHeight > n.clientHeight + 50, getComputedStyle(n).overflowY, !document.getElementById('save-ask-after').classList.contains('hidden'), box.bottom <= innerHeight, document.getElementById('save-ask-yes').textContent]; document.getElementById('save-ask-no').click(); await p; return res.join('|')"
T 'Update box: all the release notes (no Download / Licence sections or Markdown marks) in a box that scrolls' $r ($r -eq 'true|true|false|true|auto|true|true|Update now')
$r = J "const p = appAsk('Plain question?', { title: 'Q' }); await __wait(200); const r = [document.getElementById('save-ask-notes').classList.contains('hidden'), document.getElementById('save-ask-after').classList.contains('hidden')].join('|'); document.getElementById('save-ask-no').click(); await p; return r"
T 'Other questions have no notes box' $r ($r -eq 'true|true')
} finally { Stop-App }
$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
