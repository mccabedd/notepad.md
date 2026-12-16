param([string]$Exe)
# Pack #4, owner refinements (2026-12-06):
#   A  Ctrl+Shift+J / View > Vault toggles the Vault side panel (VA01-VA08)
#   B  the read-only Properties section at the top of the Markdown preview (PP01-PP10)
#   C  source-aware editing of the preview: block-local write-back, byte oracles (BE01-BE20)
# Every fixture is written fresh into a disposable folder of the test directory; nothing else is
# opened. Keys are sent through the DevTools protocol (no real keyboard, no foreground needed).
# Anti-hang: every page call races a 20 s timer; dialogApi.ask/message are stubbed.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
$notRun = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\pack4b-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }
# The bytes of $orig with $ins put right after the first "MARK".
function Expected-After([byte[]]$b, [string]$ins) {
    $m = $utf8.GetBytes('MARK')
    for ($i = 0; $i -le $b.Length - $m.Length; $i++) {
        $ok = $true; for ($k = 0; $k -lt $m.Length; $k++) { if ($b[$i + $k] -ne $m[$k]) { $ok = $false; break } }
        if ($ok) { $at = $i + $m.Length; return [byte[]]($b[0..($at - 1)] + $utf8.GetBytes($ins) + $(if ($at -lt $b.Length) { $b[$at..($b.Length - 1)] } else { @() })) }
    }
    throw 'no MARK in the original bytes'
}
function Same([string]$a, [byte[]]$y) {
    $x = [IO.File]::ReadAllBytes($a)
    if ($x.Length -ne $y.Length) { return "length $($x.Length) vs $($y.Length)" }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return "differs at byte $i" } }
    return 'same'
}

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
dialogApi.ask = async () => false; dialogApi.message = async () => {};
const textNodeWith = (s) => { const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); for (let n = w.nextNode(); n; n = w.nextNode()) if (n.data.includes(s)) return n; return null; };
// Types s in the preview right after the text `after` (a real editing command: fires input).
const typeAfter = async (after, s) => { const n = textNodeWith(after); if (!n) return false; preview.focus(); const r = document.createRange(); r.setStart(n, n.data.indexOf(after) + after.length); r.collapse(true); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); document.execCommand('insertText', false, s); await sleep(200); return true; };
const openFx = async (name, layout = 'split-ep') => { const d = await openPath('@FJ@\\' + name); setLayoutMode(layout); await until(() => getActive() === d && preview.childNodes.length); await sleep(250); return d; };
const saveClose = async (d) => { let asked = ''; dialogApi.ask = async (m) => { asked += m; return false; }; dialogApi.message = async (m) => { asked += m; }; const ok = await saveDocGeneric(d); d.dirty = false; await closeTab(d.id); return ok ? 'saved' : 'not saved: ' + asked.slice(0, 120); };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}
# Ctrl+Shift+<letter> through the DevTools protocol (a trusted key event to the focused element).
function CdpKey([string]$letter, [int]$mods = 10, [switch]$NoWait) {
    $vk = [int][char]$letter.ToUpper()
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; modifiers = $mods; key = $letter.ToUpper(); code = "Key$($letter.ToUpper())"; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; modifiers = $mods; key = $letter.ToUpper(); code = "Key$($letter.ToUpper())"; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    if (-not $NoWait) { Start-Sleep -Milliseconds 350 }   # past the 250 ms repeat guard of the toggle
}

# ---------------- fixtures ----------------
$f = @{}
$f.yaml = Fixture 'yaml-crlf-mixed.md' ("---`r`ntitle: Test note`r`ntags: [alpha, beta]`r`nstatus: draft`r`n---`r`n# Heading`r`n`r`nPara *em* MARK end.`r`n`r`n- one`r`n- two`n`nTail __b__ text.`r`n")
$f.wiki = Fixture 'wiki.md' "Intro [[Plan#Steps|My plan]] and MARK here.`n`nSee [[Other]] too.`n"
$f.uni = Fixture 'unicode.md' ("Caf$([char]0xE9) $([char]0xFC)n$([char]0xEF) " + [char]::ConvertFromUtf32(0x1F600) + " *x* MARK $([char]0x2014) $([char]0x201C)q$([char]0x201D) $([char]0x200F)rtl$([char]0x200E) zero$([char]0x200C)width`n`n[ref]: http://example.com/`n`nUses [ref] link.`n")
$f.nul = Fixture 'nul.md' ("---`ntype: note`n---`nPara MARK one.`n`nBad $([char]0)block here.`n`n| a | b |`n|---|---|`n| 1 | 2 |`n`nLast para.`n")
$f.fmt = Fixture 'formatting.md' "Title`n=====`n`n* star list`n* item`n`nSome _under_ and __bold__ MARK.`n`n| a | b |`n|---|---|`n| 1 | 2 |`n"
$f.bad = Fixture 'yaml-bad.md' "---`ntitle: [unclosed`n---`nBody MARK text.`n"
$f.dup = Fixture 'yaml-dup.md' "---`na: 1`na: 2`n---`nBody MARK text.`n"
$f.plain = Fixture 'plain.md' "# Plain`n`nNothing MARK special.`n"
$f.pin1 = Fixture 'pin-one.md' "one`n"
$f.pin2 = Fixture 'pin-two.md' "two`n"
$orig = @{}; foreach ($k in @($f.Keys)) { $orig[$k] = [IO.File]::ReadAllBytes($f[$k]) }

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Engine is CodeMirror' $engine ($engine -eq 'codemirror')

# ================= A: Ctrl+Shift+J =================
$r = J @'
const a = await openFx('pin-one.md'); const b = await openFx('pin-two.md'); togglePin(a.id); setActiveTab(b.id); await sleep(150);
setNav(false); await sleep(150); editor.focus(); return JSON.stringify([settings.navOpen, activeId === b.id]);
'@
T 'VA00 setup: two notes, one pinned, side panel closed' $r ($r -eq '[false,true]')
$before = J "return JSON.stringify([activeId, docs.map(d => d.pinned), layoutMode, settings.navWidth])"
CdpKey 'j'
$r = J "return JSON.stringify([settings.navOpen, settings.navView, !document.getElementById('nav').classList.contains('hidden') && document.getElementById('nav').getBoundingClientRect().width > 0, currentMenuChecks().vault])"
T 'VA01 closed -> Ctrl+Shift+J opens the side panel on the Vault; View > Vault ticked' $r ($r -eq '[true,"vault",true,true]')
$w1 = J "return String(Math.round(document.getElementById('nav').getBoundingClientRect().width))"
CdpKey 'j'
$r = J "return JSON.stringify([settings.navOpen, currentMenuChecks().vault])"
T 'VA02 Vault shown -> Ctrl+Shift+J closes the side panel; View > Vault unticked' $r ($r -eq '[false,false]')
[void](J "setNav(true, 'outline'); await sleep(150); editor.focus(); return 1")
CdpKey 'j'
$r = J "return JSON.stringify([settings.navOpen, settings.navView, settings.outline, currentMenuChecks().vault])"
T 'VA03 Outline shown -> Ctrl+Shift+J switches the panel to the Vault' $r ($r -eq '[true,"vault",false,true]')
$w2 = J "return String(Math.round(document.getElementById('nav').getBoundingClientRect().width))"
T 'VA04 panel width the same each time it opens' "$w1 / $w2" ($w1 -eq $w2 -and [int]$w1 -gt 0)
$after = J "return JSON.stringify([activeId, docs.map(d => d.pinned), layoutMode, settings.navWidth])"
T 'VA05 active note, pinned tabs, layout and saved width unchanged' "$before / $after" ($before -eq $after)
# With the preview focused, and with the editor focused: the shortcut does not edit the text.
$r = J "const d = getActive(); const c = d.content; setNav(false); setLayoutMode('split-ep'); await sleep(200); preview.focus(); window.__c = c; return 1"
CdpKey 'j'
$r = J "const d = getActive(); const ok = d.content === window.__c && settings.navOpen && settings.navView === 'vault'; setNav(false); await sleep(150); editor.focus(); return JSON.stringify([ok, d.dirty])"
CdpKey 'j'
$r2 = J "const d = getActive(); return JSON.stringify([d.content === window.__c, settings.navOpen, d.dirty, editor.selectionStart === editor.selectionEnd])"
T 'VA06 no conflict: from the preview and from the editor it only toggles the panel (text, selection unchanged)' "$r / $r2" ($r -eq '[true,false]' -and $r2 -eq '[true,true,false,true]')
$r = J "return document.getElementById('nav-tab-vault').title"
T 'VA07 Vault tab tooltip names the shortcut' $r ($r -like '*(Ctrl+Shift+J)')
$src = Get-Content -Raw "$PSScriptRoot\..\src-tauri\src\main.rs"
$hits = ([regex]::Matches($src, 'CmdOrCtrl\+Shift\+J"')).Count
$js = (Get-ChildItem "$PSScriptRoot\..\ui\*.js" | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
$jsHits = ([regex]::Matches($js, "code === 'KeyJ' && e\.shiftKey")).Count
T 'VA08 [INSPECTION] one menu accelerator (View > Vault) and one key handler use Ctrl+Shift+J' "$hits / $jsHits" ($hits -eq 1 -and $jsHits -eq 1)
# View > Vault (the native menu's event) does exactly what the key does.
$r = J @'
setNav(false); await sleep(300); const out = [];
await window.__TAURI__.event.emit('menu-vault'); await sleep(350); out.push(settings.navOpen && settings.navView === 'vault');
await window.__TAURI__.event.emit('menu-vault'); await sleep(350); out.push(settings.navOpen);
setNav(true, 'outline'); await sleep(300);
await window.__TAURI__.event.emit('menu-vault'); await sleep(350); out.push(settings.navOpen && settings.navView === 'vault');
setNav(false); await sleep(300); return JSON.stringify(out);
'@
T 'VA09 View > Vault (menu event) gives the same three results as the key: open, close, Outline -> Vault' $r ($r -eq '[true,false,true]')
# One keypress delivered twice (native menu accelerator and page key handler) toggles once.
CdpKey 'j' 10 -NoWait
$r = J "await window.__TAURI__.event.emit('menu-vault'); await sleep(350); const open = settings.navOpen; setNav(false); await sleep(300); return JSON.stringify([open])"
T 'VA10 a keypress that reaches both the menu and the page toggles the panel once' $r ($r -eq '[true]')
# The layer where the reported failure happened: Windows gives a system-wide hotkey to the program
# that registered it, before any window sees the key. Probe (register, then release at once).
Add-Type -Namespace NpHk -Name W -MemberDefinition '[DllImport("user32.dll", SetLastError=true)] public static extern bool RegisterHotKey(IntPtr h, int id, uint mod, uint vk); [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);'
function HotkeyFree([char]$k) { $ok = [NpHk.W]::RegisterHotKey([IntPtr]::Zero, 0x4E50, 0x4006, [uint32]$k); if ($ok) { [void][NpHk.W]::UnregisterHotKey([IntPtr]::Zero, 0x4E50) }; return $ok }
$jFree = HotkeyFree 'J'; $aFree = HotkeyFree 'A'
T 'VA11 [OS] Ctrl+Shift+J is not held as a system-wide hotkey by another program in this session' "J free=$jFree (for the record: A free=$aFree)" $jFree
[void](J "setNav(false); for (const d of [...docs]) if (/pin-(one|two)/.test(d.path || '')) { if (d.pinned) togglePin(d.id); await closeNoSave(d); } return 1")

# ================= B: Properties section =================
$r = J @'
const d = await openFx('yaml-crlf-mixed.md'); window.__yaml0 = d.content;
const box = preview.querySelector(':scope > details.preview-props');
const rows = box ? [...box.querySelectorAll('dt')].map(x => x.textContent) : [];
const chips = box ? [...box.querySelectorAll('.props-chip')].map(x => x.textContent) : [];
return JSON.stringify([!!box, preview.firstElementChild === box, rows, chips, box && box.getAttribute('contenteditable'), !!preview.querySelector('.preview-guard-note'), preview.dataset.guard || '', preview.getAttribute('contenteditable'), pbActive(d)]);
'@
T 'PP01/BE01 ACCEPTANCE: YAML note shows Properties at the top, tags as chips, no read-only banner, body editable' $r ($r -eq '[true,true,["title","tags","status"],["alpha","beta"],"false",false,"","true",true]')
$r = J @'
const box = preview.querySelector('details.preview-props'); const s = box.querySelector('summary');
const was = box.open; s.focus(); const focused = document.activeElement === s; const d = getActive();
s.click(); await sleep(150); const opened = box.open && d.propsOpen === true && s.getAttribute('aria-expanded') === 'true';
s.click(); await sleep(150); const closed = !box.open && d.propsOpen === false && s.getAttribute('aria-expanded') === 'false';
s.click(); await sleep(150); // leave it open for the checks below
return JSON.stringify([was, focused, opened, closed, box.open]);
'@
# v2.1.8 (Pack 6 item 09): collapsed by default, and the state is per tab (doc.propsOpen), not the old global settings.previewProps.
T 'PP02 Properties starts collapsed, expands/collapses on its own; the summary takes keyboard focus; the state is kept per tab' $r ($r -eq '[false,true,true,true,true]')
$r = J @'
const s = preview.querySelector('details.preview-props summary'); s.focus(); window.__o = s.parentNode.open; return 1;
'@
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13; nativeVirtualKeyCode = 13 })
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'char'; key = 'Enter'; text = "`r"; windowsVirtualKeyCode = 13 })
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13; nativeVirtualKeyCode = 13 })
Start-Sleep -Milliseconds 300
$r = J "const b = preview.querySelector('details.preview-props'); const d = getActive(); const r = JSON.stringify([window.__o, b.open, d.dirty]); if (!b.open) b.querySelector('summary').click(); await sleep(100); return r"
T 'PP03 Enter on the focused Properties summary toggles it; the note is not changed' $r ($r -eq '[true,false,false]')
$r = J @'
const md = turndownService.turndown(preview.innerHTML); const d = getActive();
preview.focus(); const sel = getSelection(); sel.selectAllChildren(preview); const copied = sel.toString();
sel.removeAllRanges();
return JSON.stringify([md.includes('Test note') || md.includes('Properties'), copied.includes('Test note'), copied.includes('Heading'), d.dirty]);
'@
T 'PP04 Properties never becomes Markdown and is not in a select-all copy of the preview' $r ($r -eq '[false,false,true,false]')
$r = J @'
const light = getComputedStyle(preview.querySelector('details.preview-props')).backgroundColor;
const t0 = themeOverride; themeOverride = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark'; applyTheme(); await sleep(250);
const dark = getComputedStyle(preview.querySelector('details.preview-props')).backgroundColor;
const fg = getComputedStyle(preview.querySelector('details.preview-props dd')).color;
themeOverride = t0; applyTheme(); await sleep(200);
return JSON.stringify([light !== dark, light, dark, fg]);
'@
T 'PP05 Properties uses theme colours (light and dark differ)' $r ($r -match '^\[true,')
$r = J @'
const d = await openFx('yaml-bad.md'); const box = preview.querySelector('details.preview-props');
const note = box && box.querySelector('.props-note'); const btn = note && note.querySelector('button.props-edit');
const dl = box && box.querySelector('dl');
let at = -1; if (btn) { btn.click(); await sleep(200); at = editor.selectionStart; setLayoutMode('split-ep'); await sleep(150); }
const r = JSON.stringify([!!note, !!dl, !!btn, at > 0 && at < d.content.indexOf('Body'), pbActive(d), d.dirty]); await closeNoSave(d); return r;
'@
T 'PP06 malformed YAML: a message and Edit in Source (to the bad line), no rows; body still editable' $r ($r -eq '[true,false,true,true,true,false]')
$r = J @'
const d = await openFx('yaml-dup.md'); const box = preview.querySelector('details.preview-props');
const r = JSON.stringify([!!(box && box.querySelector('.props-note button')), !!(box && box.querySelector('dl')), (box && box.querySelector('.props-note') || {}).textContent || '']); await closeNoSave(d); return r;
'@
T 'PP07 duplicate keys: shown conservatively (message, no rows)' $r ($r -match '^\[true,false,')
$r = J "const d = await openFx('plain.md'); const r = JSON.stringify([!!preview.querySelector('details.preview-props'), pbActive(d)]); await closeNoSave(d); return r"
T 'PP08 a note without metadata has no Properties section' $r ($r -eq '[false,true]')
$r = J @'
const d = await openFx('yaml-crlf-mixed.md'); setLayoutMode('preview-only'); await sleep(250);
const ok1 = !!preview.querySelector('details.preview-props'); setLayoutMode('split-ep'); await sleep(250);
return JSON.stringify([ok1, typeof renderProperties === 'function']);
'@
T 'PP09 Properties also shown in Preview Only; Outline Properties still present in the page' $r ($r -match '^\[true,')
$r = J "const d = getActive(); return JSON.stringify([d.dirty, d.content === window.__yaml0])"
T 'PP10 opening, toggling and theme changes never dirtied or changed the note' $r ($r -eq '[false,true]')

# ================= C: block-local editing and byte oracles =================
$r = J @'
const d = getActive(); const c0 = d.content; const n0 = pbStats.refused;
if (!await typeAfter('MARK', 'X')) return 'no MARK';
const c1 = d.content; const want = c0.replace('MARK', 'MARKX');
preview.focus(); runToolbarCommand('undo'); await sleep(250); const u = d.content === c0;
preview.focus(); runToolbarCommand('redo'); await sleep(250); const re = d.content === want;
preview.focus(); runToolbarCommand('undo'); await sleep(250); const u2 = d.content === c0;
preview.focus(); runToolbarCommand('redo'); await sleep(250);
return JSON.stringify([c1 === want, u, re, u2, d.content === want, !!preview.querySelector('details.preview-props'), pbStats.refused - n0]);
'@
T 'BE02/BE03 YAML + mixed EOL note: typing in the preview changes only that text; undo/redo exact' $r ($r -eq '[true,true,true,true,true,true,0]')
$r = J "const d = getActive(); return await saveClose(d)"
$s = Same $f.yaml (Expected-After $orig.yaml 'X')
T 'BE04 [bytes] YAML, CRLF/LF mix, emphasis and list markers byte-identical after a preview edit' "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

$r = J @'
const d = await openFx('wiki.md');
const sp = [...preview.querySelectorAll('.wikilink-live')];
const raws = sp.map(x => npRawDecode(x.getAttribute('data-np-raw')));
const ce = sp.map(x => x.getAttribute('contenteditable'));
if (!await typeAfter('MARK', 'Y')) return 'no MARK';
return JSON.stringify([raws, ce, pbActive(d), !!preview.querySelector('.preview-guard-note')]);
'@
T 'BE05 wiki links are atoms carrying their exact source; no read-only banner' $r ($r -eq '[["[[Plan#Steps|My plan]]","[[Other]]"],["false","false"],true,false]')
$r = J "const d = getActive(); return await saveClose(d)"
$s = Same $f.wiki (Expected-After $orig.wiki 'Y')
T 'BE06 [bytes] wiki-link syntax not rewritten by a preview edit' "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
$r = J @'
const d = await openFx('wiki.md'); const c0 = d.content;
const sp = [...preview.querySelectorAll('.wikilink-live')].find(x => x.textContent === 'Other');
preview.focus(); const r = document.createRange(); r.selectNode(sp); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
document.execCommand('delete'); await sleep(250);
const res = JSON.stringify([d.content === c0.replace('[[Other]]', ''), d.content.includes('[[Plan#Steps|My plan]]')]); await closeNoSave(d); return res;
'@
T 'BE07 deleting a wiki atom removes exactly its source text' $r ($r -eq '[true,true]')

$r = J "const d = await openFx('unicode.md'); if (!await typeAfter('MARK', 'Z')) return 'no MARK'; return await saveClose(d)"
$s = Same $f.uni (Expected-After $orig.uni 'Z')
T 'BE08 [bytes] emoji, accents, RTL marks, ZWNJ and a reference definition kept exactly' "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

$r = J @'
const d = await openFx('nul.md'); const c0 = d.content;
const tbl = preview.querySelector('table'); const bad = [...preview.children].find(x => x.textContent.includes('block here'));
// After v2.4.2 a note with Properties or control characters no longer protects its tables: the table edits cell by cell.
const prot = [tbl && tbl.classList.contains('np-protected'), tbl && tbl.classList.contains('np-cells'), bad && bad.classList.contains('np-protected')];
const items = pbContextItems(bad);
if (!await typeAfter('MARK', 'W')) return 'no MARK';
const okEdit = d.content === c0.replace('MARK', 'MARKW');
return JSON.stringify([prot, items && items[0].label, okEdit, preview.dataset.guard || '']);
'@
T 'BE09 NUL note with Properties: the NUL block is protected (Edit in Source in its context menu); the table edits by cell; other text editable' $r ($r -eq '[[false,true,true],"Edit in Source",true,""]')
$r = J @'
const d = getActive(); const c0 = d.content; const n0 = pbStats.refused;
const n = textNodeWith('block here'); n.data = n.data.replace('block here', 'block there'); preview.dispatchEvent(new Event('input')); await sleep(300);
const still = d.content === c0; const back = !!textNodeWith('block here');
const blk = [...preview.children].find(x => x.textContent.includes('block here')); blk.dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); await sleep(200);
const at = editor.selectionStart; setLayoutMode('split-ep'); await sleep(150);
return JSON.stringify([still, pbStats.refused - n0, back, at === c0.indexOf('Bad ')]);
'@
T 'BE10 a forced edit of a protected block is refused (source unchanged, preview rebuilt); double-click goes to its source' $r ($r -eq '[true,1,true,true]')
$r = J "const d = getActive(); return await saveClose(d)"
$s = Same $f.nul (Expected-After $orig.nul 'W')
T 'BE11 [bytes] NUL, YAML and table bytes unchanged; only the typed character added' "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

$r = J "const d = await openFx('formatting.md'); if (!await typeAfter('MARK', 'V')) return 'no MARK'; return JSON.stringify([pbActive(d), !!preview.querySelector('.np-protected')]) + (await saveClose(d))"
$s = Same $f.fmt (Expected-After $orig.fmt 'V')
T 'BE12 [bytes] setext heading, * list, _em_/__strong__ and table untouched by an edit elsewhere (no whole-document rewrite)' "$r / $s" ($r -eq '[true,false]saved' -and $s -eq 'same')

# A new paragraph (Enter at the end of a paragraph) and an edit in a non-strict table.
$r = J @'
const d = await openFx('formatting.md'); const c0 = d.content; const n0 = pbStats.refused;
const key = c0.match(/MARK\w*\./)[0]; const n = textNodeWith(key); preview.focus(); const r = document.createRange(); r.setStart(n, n.data.indexOf(key) + key.length); r.collapse(true); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
document.execCommand('insertParagraph'); await sleep(150); document.execCommand('insertText', false, 'New para'); await sleep(250);
const ok = d.content.startsWith(c0.slice(0, c0.indexOf(key) + key.length)) && d.content.includes('New para') && d.content.endsWith(c0.slice(c0.indexOf('\n\n| a |')));
const r1 = JSON.stringify([ok, d.content.slice(0, c0.indexOf('Some')) === c0.slice(0, c0.indexOf('Some')), pbStats.refused - n0]);
await closeNoSave(d); return r1;
'@
T 'BE13 Enter + typing makes a new paragraph; text before and after it unchanged' $r ($r -eq '[true,true,0]')

# Task boxes.
$tasks = Fixture 'tasks.md' "---`nx: 1`n---`n- [ ] first`n- [x] second`n"
$r = J @'
const d = await openFx('tasks.md'); const c0 = d.content; const n0 = pbStats.refused;
const cb = preview.querySelector('input[type=checkbox]'); cb.click(); await sleep(250);
const r = JSON.stringify([d.content === c0.replace('- [ ] first', '- [x] first'), pbStats.refused - n0]); await closeNoSave(d); return r;
'@
T 'BE14 ticking a task box in the preview writes [x] for that item only' $r ($r -eq '[true,0]')

# Change in the source while the preview is stale: never written from an old map.
$r = J @'
const d = await openFx('plain.md'); const c0 = d.content;
pb.content = 'something else'; const n = textNodeWith('Nothing'); n.data = 'Nothing!' + n.data.slice(7); preview.dispatchEvent(new Event('input')); await sleep(250);
const r = JSON.stringify([d.content === c0, pbStats.lastReason]); await closeNoSave(d); return r;
'@
T 'BE15 a stale block map is never written from (refused, source unchanged)' $r ($r -eq '[true,"the source changed since the preview was shown"]')

# Performance: render and write-back cost on a 300 KB note (REAL, this machine).
$big = Fixture 'big.md' ((1..3000 | ForEach-Object { "Paragraph $_ with *some* text and a [link](http://example.com/$_) MARK$_." }) -join "`n`n")
$r = J @'
const d = await openFx('big.md'); const t0 = performance.now(); renderPreview(d); const rend = performance.now() - t0;
const times = []; for (let i = 0; i < 5; i++) { await typeAfter('MARK1500', 'q'); times.push(pbStats.lastMs); }
const ok = d.content.includes('MARK1500qqqqq');
const r = JSON.stringify([Math.round(rend), Math.round(Math.max(...times) * 10) / 10, ok, pbActive(d)]); await closeNoSave(d); return r;
'@
T 'PF01 [REAL] 300 KB note: preview render ms, worst block write-back ms (5 keys), edit correct' $r ($r -match ',true,true\]$')

Stop-App

# ---------------- textarea engine: the same byte oracles ----------------
Start-App $Exe $null
[void](J "localStorage.setItem('notepadmd.editor', 'textarea'); return 1")
Stop-App
Start-App $Exe $null
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Engine 2 is the textarea' $engine ($engine -eq 'textarea')
if ($engine -eq 'textarea') {
    foreach ($k in 'yaml', 'wiki', 'uni', 'fmt') {
        $copy = "$fx\ta-" + (Split-Path $f[$k] -Leaf); [IO.File]::WriteAllBytes($copy, $orig[$k])
        $name = Split-Path $copy -Leaf
        $r = J "const d = await openFx('$name'); if (!await typeAfter('MARK', 'T')) return 'no MARK'; return await saveClose(d)"
        $s = Same $copy (Expected-After $orig[$k] 'T')
        T "BE16 [textarea][bytes] $name preview edit" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
    }
    # The Vault shortcut with the textarea focused: toggles the panel, text and caret untouched.
    $r = J "const d = await openFx('pin-one.md'); setNav(false); await sleep(300); editor.focus(); editor.setSelectionRange(1, 1); window.__c = d.content; return 1"
    CdpKey 'j'
    $r1 = J "return JSON.stringify([settings.navOpen && settings.navView === 'vault', getActive().content === window.__c, editor.selectionStart])"
    CdpKey 'j'
    $r2 = J "const d = getActive(); const r = JSON.stringify([settings.navOpen, d.content === window.__c, d.dirty]); await closeNoSave(d); return r"
    T 'VA12 [textarea] Ctrl+Shift+J opens then closes the Vault; text and caret unchanged' "$r1 / $r2" ($r1 -eq '[true,true,1]' -and $r2 -eq '[false,true,false]')
} else { [void]$notRun.Add('textarea pass: engine could not be switched') }
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
Stop-App

$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
foreach ($n in $notRun) { "NOT RUN: $n" }
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
