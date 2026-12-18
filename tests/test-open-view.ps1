param([string]$Exe)
# v2.4.5: Settings > General > Opening files: the view Markdown and Text files open in, through the real
# app (DevTools protocol). Every fixture is written fresh into a disposable folder of the test directory.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\openview-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }
[void](Fixture 'tagged.md' "---`ntags: [a]`n---`n# Tagged`n")
[void](Fixture 'untagged.md' "# Plain note`n")
[void](Fixture 'ext.markdown' "# Ext`n")
[void](Fixture 'notes.txt' "Some text.`n")
[void](Fixture 'board.bbcode' "[b]x[/b]`n")
[void](Fixture 'conf.json' "{}`n")

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
window.__msgs = window.__msgs || []; dialogApi.ask = async () => false; dialogApi.message = async (m) => { window.__msgs.push(String(m)); };
const FX = '@FJ@';
const open = async (name) => { const d = await openPath(FX + '\\' + name); await until(() => getActive() === d); await sleep(150); return d; };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
const views = async (names) => { const o = {}; for (const n of names) { const d = await open(n); o[n] = d.layoutMode; await closeNoSave(d); } return o; };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 30s'), 30000))]); })()"
}
function ClickSel([string]$sel) {
    $p = J "const b = document.querySelector('$sel'); if (!b) return 'none'; b.scrollIntoView({ block: 'center' }); await sleep(80); const r = b.getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])"
    if ($p -eq 'none' -or -not $p) { return $false }
    $xy = $p | ConvertFrom-Json
    foreach ($t in 'mouseMoved', 'mousePressed', 'mouseReleased') {
        [void](Cdp 'Input.dispatchMouseEvent' @{ type = $t; x = $xy[0]; y = $xy[1]; button = $(if ($t -eq 'mouseMoved') { 'none' } else { 'left' }); buttons = $(if ($t -eq 'mousePressed') { 1 } else { 0 }); clickCount = 1 })
    }
    Start-Sleep -Milliseconds 300
    return $true
}

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS

$all = "['tagged.md','untagged.md','ext.markdown','notes.txt','board.bbcode','conf.json']"

# ---- defaults keep the older behaviour ----
$r = J "return JSON.stringify([settings.openViewMd, settings.openViewTxt, settings.openViewPick, settings.newTabView, await views($all)])"
T 'Fresh profile: both Automatic; tagged .md Preview, untagged Edit, .markdown/.txt/.bbcode follow Default view, code Edit' $r ($r -eq '["auto","auto","md","preview-only",{"tagged.md":"preview-only","untagged.md":"edit-only","ext.markdown":"preview-only","notes.txt":"preview-only","board.bbcode":"preview-only","conf.json":"edit-only"}]')

# ---- each view, each type, neither touches the other ----
$r = J @"
const out = [];
for (const v of ['edit-only', 'preview-only', 'split-ep', 'split-pe']) {
  settings.openViewMd = v; settings.openViewTxt = 'auto'; settings.newTabView = 'preview-only';
  const a = await views($all); out.push('md:' + v + '=' + [a['tagged.md'], a['untagged.md'], a['ext.markdown'], a['notes.txt'], a['board.bbcode'], a['conf.json']].join(','));
}
settings.openViewMd = 'auto';
return JSON.stringify(out);
"@
T 'Markdown setting: .md (tagged or not) and .markdown open in the chosen view; .txt/.bbcode/code unchanged' $r ($r -eq '["md:edit-only=edit-only,edit-only,edit-only,preview-only,preview-only,edit-only","md:preview-only=preview-only,preview-only,preview-only,preview-only,preview-only,edit-only","md:split-ep=split-ep,split-ep,split-ep,preview-only,preview-only,edit-only","md:split-pe=split-pe,split-pe,split-pe,preview-only,preview-only,edit-only"]')
$r = J @"
const out = [];
for (const v of ['edit-only', 'preview-only', 'split-ep', 'split-pe']) {
  settings.openViewTxt = v; settings.openViewMd = 'auto'; settings.newTabView = 'preview-only';
  const a = await views($all); out.push('txt:' + v + '=' + [a['notes.txt'], a['tagged.md'], a['untagged.md'], a['board.bbcode'], a['conf.json']].join(','));
}
settings.openViewTxt = 'auto';
return JSON.stringify(out);
"@
T 'Text setting: .txt opens in the chosen view; Markdown Automatic rule, .bbcode and code unchanged' $r ($r -eq '["txt:edit-only=edit-only,preview-only,edit-only,preview-only,edit-only","txt:preview-only=preview-only,preview-only,edit-only,preview-only,edit-only","txt:split-ep=split-ep,preview-only,edit-only,preview-only,edit-only","txt:split-pe=split-pe,preview-only,edit-only,preview-only,edit-only"]')
$r = J "settings.newTabView = 'split-ep'; const a = await views(['notes.txt','ext.markdown']); settings.newTabView = 'preview-only'; return JSON.stringify(a)"
T 'Automatic Text and .markdown follow New tabs > Default view' $r ($r -eq '{"notes.txt":"split-ep","ext.markdown":"split-ep"}')
$r = J "settings.openViewMd = 'split-pe'; const d = await open('tagged.md'); setLayoutMode('edit-only'); await sleep(100); const d2 = await openPath(FX + '\\tagged.md'); await sleep(100); const r = [d === d2, d.layoutMode]; await closeNoSave(d); const n = newUntitledDoc(); r.push(n.layoutMode); settings.openViewMd = 'auto'; return JSON.stringify(r)"
T 'A view picked by hand is kept when the open tab is opened again; new Markdown tabs still start in Edit' $r ($r -eq '[true,"edit-only","edit-only"]')

# ---- the Settings row, with real clicks ----
$r = J "openSettings(); showSettingsTab('general'); await sleep(300); const s = document.getElementById('open-view'); return JSON.stringify([!!s, s && s.offsetParent !== null, document.querySelector('input[name=open-view-pick][value=md]').checked, s.value, s.options[0].textContent])"
T 'Settings > General shows the row: Markdown picked, Automatic (Preview if tagged)' $r ($r -eq '[true,true,true,"auto","Automatic (Preview if tagged)"]')
$ok = ClickSel 'input[name=open-view-pick][value=txt]'
$r = J "return JSON.stringify([settings.openViewPick, document.querySelector('input[name=open-view-pick][value=txt]').checked, document.getElementById('open-view').options[0].textContent])"
T 'Clicking Text switches the row to Text files' "$ok $r" ($ok -and $r -eq '["txt",true,"Same as New tabs > Default view"]')
$r = J "const s = document.getElementById('open-view'); s.value = 'split-pe'; s.dispatchEvent(new Event('change', { bubbles: true })); await sleep(100); return JSON.stringify([settings.openViewTxt, settings.openViewMd])"
T 'Choosing a view with Text picked sets only the Text setting' $r ($r -eq '["split-pe","auto"]')
$ok = ClickSel 'input[name=open-view-pick][value=md]'
$r = J "const s = document.getElementById('open-view'); const shown = s.value; s.value = 'split-ep'; s.dispatchEvent(new Event('change', { bubbles: true })); await sleep(100); closeSettings(); await sleep(200); const a = await views(['untagged.md','notes.txt']); return JSON.stringify([shown, settings.openViewMd, settings.openViewTxt, a])"
T 'Back on Markdown the row shows its own value; files then open as chosen' "$ok $r" ($ok -and $r -eq '["auto","split-ep","split-pe",{"untagged.md":"split-ep","notes.txt":"split-pe"}]')

# ---- stored values ----
$r = J @'
const keep = JSON.parse(JSON.stringify(settings));
loadSettings({ openViewMd: 'split-pe', openViewTxt: 'edit-only', openViewPick: 'txt' }); const a = [settings.openViewMd, settings.openViewTxt, settings.openViewPick];
loadSettings({ openViewMd: 'same', openViewTxt: 42, openViewPick: 'x' }); a.push(settings.openViewMd, settings.openViewTxt, settings.openViewPick);
loadSettings({}); a.push(settings.openViewMd, settings.openViewTxt);
loadSettings(keep); applySettings();
return JSON.stringify(a);
'@
T 'Saved choices load; unknown values fall back to Automatic / Markdown' $r ($r -eq '["split-pe","edit-only","txt","auto","auto","md","auto","auto"]')
$r = J "settings.openViewMd = 'auto'; settings.openViewTxt = 'auto'; settings.openViewPick = 'md'; scheduleSessionSave(); return window.__msgs.length"
T 'No error messages during the run' $r ($r -eq '0')

Stop-App
Remove-Item -Recurse -Force $fx -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
