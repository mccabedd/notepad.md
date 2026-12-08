param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe")
# v2.1.9 A: Settings > Properties > "Automatically insert Properties in new documents", end to end
# through the real app (DevTools protocol). Disposable files in the test folder only; an isolated
# app profile (testdir.ps1). The compact Vault status is covered in test-props-search.ps1 (S01-S13).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$fx = "$sp\v219-" + [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }
[void](Fixture 'plain.md' "# Existing`n`nBody text.`n")
[void](Fixture 'notes.txt' "Just text.`n")
[void](Fixture 'empty.md' '')

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
window.__msgs = window.__msgs || []; dialogApi.ask = async () => false; dialogApi.message = async (m) => { window.__msgs.push(String(m)); };
const FX = '@FJ@';
const open = async (name) => { const d = await openPath(FX + '\\' + name); await until(() => getActive() === d); await sleep(200); return d; };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
const DEF = '---\ntype: ""\nstatus: ""\ntags: []\n---\n';
// A new tab the way the user makes one; returns it once it is the active tab.
const viaPlus = async () => { const n = docs.length; document.getElementById('tab-new').click(); await until(() => docs.length > n); await sleep(150); return getActive(); };
const viaMenu = async () => { const n = docs.length; await window.__TAURI__.event.emit('menu-new'); await until(() => docs.length > n, 3000); await sleep(150); return docs.length > n ? getActive() : null; };
const caret = () => [editor.selectionStart, editor.selectionEnd];
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}
# Ctrl+N as a key event through the DevTools protocol (to whatever has the focus).
function CtrlN {
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; modifiers = 2; key = 'n'; code = 'KeyN'; windowsVirtualKeyCode = 78; nativeVirtualKeyCode = 78 })
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; modifiers = 2; key = 'n'; code = 'KeyN'; windowsVirtualKeyCode = 78; nativeVirtualKeyCode = 78 })
    Start-Sleep -Milliseconds 400
}

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS

# ---------- A01: default off; the setting is stored only as true/false ----------
$r = J "const a = [settings.autoInsertProperties]; openSettings(); showSettingsTab('properties', true); await sleep(100); const cb = settingsEl.querySelector('input[data-s=autoInsertProperties]'); a.push(!!cb, cb && cb.checked, cb && cb.closest('label').textContent.trim()); closeSettings(); const s0 = JSON.stringify(settings); loadSettings({ restoreSession: true }); a.push(settings.autoInsertProperties); loadSettings({ autoInsertProperties: 'yes' }); a.push(settings.autoInsertProperties); loadSettings({ autoInsertProperties: 1 }); a.push(settings.autoInsertProperties); loadSettings(JSON.parse(s0)); return JSON.stringify(a)"
T 'A01 Fresh profile: off; the checkbox is on the Properties page with the exact label; a missing or non-boolean stored value means off' $r ($r -eq '[false,true,false,"Automatically insert Properties in new documents",false,false,false]')

# ---------- A02: off = new tabs stay empty ----------
$r = J "const d = await viaPlus(); const out = [d.content, d.dirty]; await closeNoSave(d); return JSON.stringify(out)"
T 'A02 Off: a new tab (+) is empty and not unsaved' $r ($r -eq '["",false]')

# ---------- A03: switched on in Settings (the real checkbox), saved with the session ----------
$r = J "openSettings(); showSettingsTab('properties', true); await sleep(100); const cb = settingsEl.querySelector('input[data-s=autoInsertProperties]'); cb.click(); await sleep(50); const a = [settings.autoInsertProperties, cb.checked]; closeSettings(); await saveSessionNow(); return JSON.stringify(a)"
T 'A03 Ticking the checkbox turns it on' $r ($r -eq '[true,true]')
$saved = (Get-Content "$sp\appdata\session.json" -Raw | ConvertFrom-Json).ui.settings
T 'A03 The choice is written to session.json' $saved.autoInsertProperties ($saved.autoInsertProperties -eq $true)

# ---------- A04: Ctrl+N, File > New and + all give the template, once, at the top ----------
$r = J "const d = getActive(); if (d) editor.focus(); return docs.length"
$before = [int]$r
CtrlN
$r = J "await until(() => docs.length > $before); await sleep(200); const d = getActive(); await sleep(100); const out = [docs.length - $before, d.path, d.lang, d.layoutMode, layoutMode, d.content === DEF, caret().join(','), d.content.length, editorHasFocus(), d.dirty, /^#\s/m.test(d.content), tabTitle(d).startsWith('Untitled')]; return JSON.stringify(out)"
T 'A04 Ctrl+N: one Markdown tab in Edit with the template block, the caret after it (not inside the YAML), focused, unsaved, no # heading, Untitled' $r ($r -match '^\[1,null,"markdown","edit-only","edit-only",true,"(\d+),\1",\1,true,true,false,true\]$')
$r = J "const d = getActive(); editorInsertText('Hello'); await sleep(100); const out = [d.content === DEF + 'Hello', frontmatterOf(d.content).state]; return JSON.stringify(out)"
T 'A04 Typing goes below the Properties block' $r ($r -eq '[true,"recognized"]')
$r = J "const d = getActive(); const res = insertProperties(); await sleep(100); const out = [res, (d.content.match(/^---$/gm) || []).length]; await closeNoSave(d); return JSON.stringify(out)"
T 'A04 No duplicate: Insert Properties on that tab changes nothing' $r ($r -eq '["exists",2]')
$r = J "const d = await viaMenu(); if (!d) return 'NO-EVENT'; const out = [d.content === DEF, caret().join(',') === DEF.length + ',' + DEF.length, d.layoutMode]; await closeNoSave(d); return JSON.stringify(out)"
if ($r -eq 'NO-EVENT') { Write-Host 'NOT RUN: A04 File > New (the menu event could not be sent from the page)' }
else { T 'A04 File > New: the same block, caret after it, Edit' $r ($r -eq '[true,true,"edit-only"]') }
$r = J "const d = await viaPlus(); const out = [d.content === DEF, caret().join(',') === DEF.length + ',' + DEF.length]; await closeNoSave(d); return JSON.stringify(out)"
T 'A04 The + button: the same block, caret after it' $r ($r -eq '[true,true]')

# ---------- A05: the template's names, order, values and {{date}} ----------
$r = J "const keep = JSON.stringify(settings); loadSettings({ ...settings, propertiesTemplate: ['date', 'Status', 'tags'], propertiesTemplateValues: [['date', '{{date}}'], ['tags', 'inbox']] }); const d = await viaPlus(); const want = '---\ndate: \`"' + localIsoDate(new Date()) + '\`"\nstatus: \`"\`"\ntags: [\`"inbox\`"]\n---\n'; const out = [d.content === want, d.content]; await closeNoSave(d); loadSettings(JSON.parse(keep)); return JSON.stringify(out)"
T 'A05 Names in order (lower-cased), starting values, {{date}} = today (local), tags as a list' $r ($r -like '`[true,*')
$r = J "const keep = JSON.stringify(settings); loadSettings({ ...settings, propertiesTemplate: ['a', 'b', 'c', 'd', 'e', 'f'] }); const d = await viaPlus(); const out = [d.content.split('\n').length, d.content.startsWith('---\na: \`"\`"\nb:'), d.content.endsWith('f: \`"\`"\n---\n')]; await closeNoSave(d); loadSettings(JSON.parse(keep)); return JSON.stringify(out)"
T 'A05 Six names (the limit): all six, in order' $r ($r -eq '[9,true,true]')

# ---------- A06: empty template, Plain Text, files opened, last tab closed ----------
$r = J "const keep = JSON.stringify(settings); loadSettings({ ...settings, propertiesTemplate: [] }); const a = [settings.propertiesTemplate.length]; const d = await viaPlus(); a.push(d.content, d.dirty); await closeNoSave(d); loadSettings(JSON.parse(keep)); return JSON.stringify(a)"
T 'A06 Empty template: no empty YAML block, nothing at all' $r ($r -eq '[0,"",false]')
$r = J "settings.newTabFormat = 'plaintext'; const d = await viaPlus(); const a = [d.lang, d.content]; await closeNoSave(d); settings.newTabFormat = 'markdown'; return JSON.stringify(a)"
T 'A06 New Plain Text tab: nothing inserted' $r ($r -eq '["plaintext",""]')
$r = J "const a = []; for (const n of ['plain.md', 'empty.md', 'notes.txt']) { const d = await open(n); a.push(n + '=' + JSON.stringify(d.content) + '/' + d.dirty); await closeNoSave(d); } return JSON.stringify(a)"
T 'A06 Files opened from disk (.md with text, empty .md, .txt) are never changed' $r ($r -eq '["plain.md=\"# Existing\\n\\nBody text.\\n\"/false","empty.md=\"\"/false","notes.txt=\"Just text.\\n\"/false"]')
$r = J "for (const d of docs.slice()) await closeNoSave(d); await sleep(200); const d = getActive(); return JSON.stringify([docs.length, d.content, d.dirty])"
T 'A06 The blank tab left when the last tab closes stays empty (no unsaved-tab prompt loop)' $r ($r -eq '[1,"",false]')

# ---------- A07: Preview, inline title, Properties collapsed ----------
$r = J "const keep = [settings.inlineTitle, settings.propsExpandDefault]; settings.inlineTitle = true; settings.propsExpandDefault = false; const d = await viaPlus(); setLayoutMode('preview-only'); await sleep(250); const props = preview.querySelector('.preview-props'); const out = [!!props, props && props.open, preview.querySelectorAll('h1').length, !!preview.querySelector('.preview-inline-title'), d.content === DEF, d.path]; setLayoutMode('edit-only'); await sleep(100); await closeNoSave(d); settings.inlineTitle = keep[0]; settings.propsExpandDefault = keep[1]; return JSON.stringify(out)"
T 'A07 Preview: one Properties section, collapsed; no # heading in the document; inline title stays a view-only title; nothing saved' $r ($r -match '^\[true,false,0,(true|false),true,null\]$')

# ---------- A08: restore: an untitled tab with Properties comes back as it was, never a second block ----------
$r = J "const d = await viaPlus(); editorInsertText('Body'); await sleep(100); await saveSessionNow(); return JSON.stringify([docs.length, d.content === DEF + 'Body'])"
T 'A08 Before restart' $r ($r -eq '[2,true]')
Stop-App
$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null -KeepSession
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "await sleep(300); return JSON.stringify([settings.autoInsertProperties, docs.length, docs.map(d => d.path ? 'file' : d.content === '' ? 'blank' : d.content === DEF + 'Body' ? 'props+body' : 'OTHER ' + JSON.stringify(d.content))])"
T 'A08 After restart: still on; the restored tabs are exactly as saved (one block, the blank tab still blank)' $r ($r -eq '[true,2,["blank","props+body"]]')
$r = J "for (const d of docs.slice()) await closeNoSave(d); openSettings(); showSettingsTab('properties', true); await sleep(100); settingsEl.querySelector('input[data-s=autoInsertProperties]').click(); closeSettings(); const d = await viaPlus(); const out = [settings.autoInsertProperties, d.content]; await closeNoSave(d); return JSON.stringify(out)"
T 'A08 Turned off again: new tabs are empty; the template itself is kept' $r ($r -eq '[false,""]')
$r = J "return JSON.stringify(settings.propertiesTemplate)"
T 'A08 Template unchanged by the switch' $r ($r -eq '["type","status","tags"]')

Stop-App
Remove-Item $fx -Recurse -Force -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
foreach ($x in @($results | Where-Object Result -eq 'FAIL')) { "FAILED: $($x.Test)`n   actual: $($x.Actual)" }
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
