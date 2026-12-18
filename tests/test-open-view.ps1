param([string]$Exe)
# v2.4.5/v2.4.6: Settings > General > Opening files: the view Markdown and Text files open in, through the real
# app (DevTools protocol). Every fixture is written fresh into a disposable folder of the test directory.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$env:NOTEPADMD_TEST_REAL_OPEN_VIEW = '1'   # check the real defaults, not the harness's older rule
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

# ---- defaults (v2.4.6: Markdown opens in Preview Only) ----
$r = J "return JSON.stringify([settings.openViewMd, settings.openViewTxt, settings.openViewPick, settings.newTabView, await views($all)])"
T 'Fresh profile: Markdown Preview Only (tagged or not, .md and .markdown); Text Automatic follows Default view; code Edit' $r ($r -eq '["preview-only","auto","md","preview-only",{"tagged.md":"preview-only","untagged.md":"preview-only","ext.markdown":"preview-only","notes.txt":"preview-only","board.bbcode":"preview-only","conf.json":"edit-only"}]')
$r = J "settings.openViewMd = 'auto'; const a = await views(['tagged.md','untagged.md']); settings.openViewMd = 'preview-only'; return JSON.stringify(a)"
T 'Markdown Automatic keeps the tag rule: tagged Preview, untagged Edit' $r ($r -eq '{"tagged.md":"preview-only","untagged.md":"edit-only"}')

# ---- each view, each type, neither touches the other ----
$r = J @"
const out = [];
for (const v of ['edit-only', 'preview-only', 'split-ep', 'split-pe']) {
  settings.openViewMd = v; settings.openViewTxt = 'auto'; settings.newTabView = 'preview-only';
  const a = await views($all); out.push('md:' + v + '=' + [a['tagged.md'], a['untagged.md'], a['ext.markdown'], a['notes.txt'], a['board.bbcode'], a['conf.json']].join(','));
}
settings.openViewMd = 'preview-only';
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
$r = J "settings.openViewMd = 'split-pe'; const d = await open('tagged.md'); setLayoutMode('edit-only'); await sleep(100); const d2 = await openPath(FX + '\\tagged.md'); await sleep(100); const r = [d === d2, d.layoutMode]; await closeNoSave(d); const n = newUntitledDoc(); r.push(n.layoutMode); settings.openViewMd = 'preview-only'; return JSON.stringify(r)"
T 'A view picked by hand is kept when the open tab is opened again; new Markdown tabs still start in Edit' $r ($r -eq '[true,"edit-only","edit-only"]')

# ---- the Settings row, with real clicks ----
$r = J "openSettings(); showSettingsTab('general'); await sleep(300); const s = document.getElementById('open-view'); return JSON.stringify([!!s, s && s.offsetParent !== null, document.querySelector('input[name=open-view-pick][value=md]').checked, s.value, s.options[0].textContent])"
T 'Settings > General shows the row: Markdown picked, Preview Only' $r ($r -eq '[true,true,true,"preview-only","Automatic (Preview if tagged)"]')
$ok = ClickSel 'input[name=open-view-pick][value=txt]'
$r = J "return JSON.stringify([settings.openViewPick, document.querySelector('input[name=open-view-pick][value=txt]').checked, document.getElementById('open-view').options[0].textContent])"
T 'Clicking Text switches the row to Text files' "$ok $r" ($ok -and $r -eq '["txt",true,"Same as New tabs > Default view"]')
$r = J "const s = document.getElementById('open-view'); s.value = 'split-pe'; s.dispatchEvent(new Event('change', { bubbles: true })); await sleep(100); return JSON.stringify([settings.openViewTxt, settings.openViewMd, settings.openViewMdChosen])"
T 'Choosing a view with Text picked sets only the Text setting' $r ($r -eq '["split-pe","preview-only",false]')
$ok = ClickSel 'input[name=open-view-pick][value=md]'
$r = J "const s = document.getElementById('open-view'); const shown = s.value; s.value = 'split-ep'; s.dispatchEvent(new Event('change', { bubbles: true })); await sleep(100); closeSettings(); await sleep(200); const a = await views(['untagged.md','notes.txt']); return JSON.stringify([shown, settings.openViewMd, settings.openViewMdChosen, settings.openViewTxt, a])"
T 'Back on Markdown the row shows its own value; files then open as chosen' "$ok $r" ($ok -and $r -eq '["preview-only","split-ep",true,"split-pe",{"untagged.md":"split-ep","notes.txt":"split-pe"}]')

# ---- stored values ----
$r = J @'
const keep = JSON.parse(JSON.stringify(settings));
loadSettings({ openViewMd: 'split-pe', openViewTxt: 'edit-only', openViewPick: 'txt' }); const a = [settings.openViewMd, settings.openViewTxt, settings.openViewPick];
loadSettings({ openViewMd: 'same', openViewTxt: 42, openViewPick: 'x' }); a.push(settings.openViewMd, settings.openViewTxt, settings.openViewPick);
loadSettings({}); a.push(settings.openViewMd, settings.openViewTxt);
loadSettings({ openViewMd: 'auto' }); a.push(settings.openViewMd);
loadSettings({ openViewMd: 'auto', openViewMdChosen: true }); a.push(settings.openViewMd);
loadSettings({ openViewMd: 'edit-only' }); a.push(settings.openViewMd);
loadSettings(keep); applySettings();
return JSON.stringify(a);
'@
T 'Saved choices load; bad values fall back; a v2.4.5 untouched Automatic becomes Preview Only, a chosen one stays' $r ($r -eq '["split-pe","edit-only","txt","preview-only","auto","md","preview-only","auto","preview-only","auto","edit-only"]')

# ---- v2.4.6: the Font lists and the focus ring ----
$r = J @'
openSettings(); showSettingsTab('general'); await until(() => installedFonts !== null, 8000);
const e = document.querySelector('select[data-s=editFont]'), p = document.querySelector('select[data-s=previewFont]');
const names = [...e.options].map(o => o.value);
return JSON.stringify([e.tagName, installedFonts.length > 20, e.options.length === installedFonts.length, names.includes('Arial'), e.value, p.value, document.querySelectorAll('input[list]').length, !!document.getElementById('font-list')]);
'@
T 'Font lists are dropdowns of the installed fonts, the current fonts selected, no datalist left' $r ($r -eq '["SELECT",true,true,true,"Consolas","Segoe UI",0,false]')
$r = J @'
const e = document.querySelector('select[data-s=editFont]'); e.value = 'Arial'; e.dispatchEvent(new Event('change', { bubbles: true })); await sleep(150);
const fam = getComputedStyle(document.documentElement).getPropertyValue('--edit-font-family');
settings.editFont = 'Not A Real Font'; syncSettingsForm(); const kept = [e.value, e.options[0].value];
settings.editFont = 'consolas'; syncSettingsForm(); const cased = e.value;
settings.editFont = 'Consolas'; applySettings(); syncSettingsForm();
return JSON.stringify([fam.includes('Arial'), kept, cased, e.value]);
'@
T 'Choosing a font applies it; a font not installed stays listed and chosen; other capitals still match' $r ($r -eq '[true,["Not A Real Font","Not A Real Font"],"Consolas","Consolas"]')
$r = J @'
const s = document.querySelector('select[data-s=caretStyle]'); s.scrollIntoView({ block: 'center' }); await sleep(100);
return 'ok';
'@
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = 'Tab'; code = 'Tab'; windowsVirtualKeyCode = 9 }); [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = 'Tab'; code = 'Tab'; windowsVirtualKeyCode = 9 })
$r = J @'
const s = document.querySelector('select[data-s=caretStyle]'); s.focus({ focusVisible: true }); await sleep(100);
const cs = getComputedStyle(s);
return JSON.stringify([s.matches(':focus-visible'), cs.outlineStyle, cs.boxShadow.includes('inset')]);
'@
T 'Keyboard focus on a Settings list: no outside outline, an inset ring instead' $r ($r -eq '[true,"none",true]')
$r = J "closeSettings(); return 'closed'"

$r = J "settings.openViewMd = 'preview-only'; settings.openViewMdChosen = false; settings.openViewTxt = 'auto'; settings.openViewPick = 'md'; scheduleSessionSave(); return window.__msgs.length"
T 'No error messages during the run' $r ($r -eq '0')

Stop-App
Remove-Item -Recurse -Force $fx -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
