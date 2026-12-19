param([string]$Exe)
# Pack #4: wiki-link navigation (WL01-WL12), byte oracles in both editor engines (IO02-IO08),
# Outline navigation (OL03), Properties keyboard (PR03), front matter timing (FM04).
# Every fixture is made fresh by tests\fixtures\pack4\New-Pack4Fixtures.ps1 in a disposable folder.
# Anti-hang: every page call races a 20 s timer; dialogApi.ask/message are stubbed; the wiki
# chooser is an HTML dialog driven by events, never awaited while open.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
$notRun = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fxRoot = "$sp\pack4-$stamp"
$gen = & "$PSScriptRoot\fixtures\pack4\New-Pack4Fixtures.ps1" -Out $fxRoot
if ($gen -ne 'ok') { throw "fixture generator failed: $gen" }
$V = "$fxRoot\vault"; $VJ = JS $V
$O = "$fxRoot\outside"; $OJ = JS $O
$B = "$fxRoot\bytes"; $BJ = JS $B
$homeCopy = "$fxRoot\Home.orig"; Copy-Item -LiteralPath "$V\Home.md" $homeCopy

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
dialogApi.ask = async () => false; dialogApi.message = async () => {};
const live = (t) => [...preview.querySelectorAll('.wikilink-live')].find(x => x.textContent === t);
const dlg = () => document.getElementById('wiki-dlg');
const dlgOpen = () => !!dlg() && !dlg().classList.contains('hidden');
const esc = () => { (document.activeElement || dlg()).dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })); };
const name = () => { const d = getActive(); return d && d.path ? d.path.split('\\').pop() : null; };
const home = () => docs.find(d => d.path && d.path.endsWith('\\Home.md'));
const goHome = async () => { const h = home(); setActiveTab(h.id); await until(() => getActive() === h && live('Plan')); await sleep(150); return h; };
// At the heading: in the editor the caret is at the heading's own offset (found with indexOf, not the
// app's parser); in Preview Only the preview selection sits in the heading element with that text.
const atHeading = (d, mark, text) => {
  if (layoutMode !== 'preview-only') return editor.selectionStart === d.content.indexOf(mark) && d.content.indexOf(mark) >= 0;
  const s = getSelection(); const n = s.anchorNode && (s.anchorNode.nodeType === 1 ? s.anchorNode : s.anchorNode.parentElement);
  const h = n && n.closest && n.closest('h1,h2,h3,h4,h5,h6'); return !!h && preview.contains(h) && h.textContent.trim() === text;
};
const follow = async (t, want) => { const s = live(t); if (!s) return 'NO SPAN ' + t; const before = wikiLastStatus; wikiLastStatus = ''; s.click(); await until(() => want ? name() === want : (wikiLastStatus || dlgOpen())); await sleep(120); return name(); };
'@
function J([string]$js) {
    $body = $prelude + "`n" + ($js -replace '@VJ@', $VJ -replace '@OJ@', $OJ -replace '@BJ@', $BJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}
function Same([string]$a, [string]$b) {
    $x = [IO.File]::ReadAllBytes($a); $y = [IO.File]::ReadAllBytes($b)
    if ($x.Length -ne $y.Length) { return "length $($x.Length) vs $($y.Length)" }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return "differs at byte $i" } }
    return 'same'
}

# ================= wiki links (CodeMirror engine) =================
$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
$homeMtime = (Get-Item "$V\Home.md").LastWriteTimeUtc

$r = J @'
vaultSetRoot('@VJ@'); await until(() => vault.state === 'ok');
const h = await openPath('@VJ@\\Home.md'); setLayoutMode('split-ep'); await until(() => live('Plan')); await sleep(200);
const spans = [...preview.querySelectorAll('.wikilink-live')];
const all = [...preview.querySelectorAll('.wikilink')];
const forged = all.find(x => x.textContent === 'Forged');
return JSON.stringify([vault.state, spans.length, all.length, !!forged, forged && (forged.classList.contains('wikilink-live') || forged.hasAttribute('role') || forged.hasAttribute('tabindex') || forged.hasAttribute('data-wiki')), spans.every(s => s.getAttribute('role') === 'link' && s.tabIndex === 0 && !s.hasAttribute('data-wiki') && /wiki link$/.test(s.getAttribute('aria-label'))), preview.dataset.guard, preview.getAttribute('contenteditable')]);
'@
# v2.1.6 (owner decision, Requirement C): no read-only banner; the preview stays editable (links are atoms).
T 'WL07 15 parser links are live; the forged HTML span is an inert label; ARIA role/tabindex/label set' $r ($r -eq '["ok",15,16,true,false,true,null,"true"]')

$r = J @'
const t = preview.textContent;
return JSON.stringify([t.includes('[[Literal]]'), t.includes('[[Code]]'), t.includes('![[Embed]]'), t.includes('[[Fenced]]'), !!preview.querySelector('code .wikilink, pre .wikilink'), !live('Literal') && !live('Code') && !live('Embed') && !live('Fenced')]);
'@
T 'WL07 escaped, inline code, fenced code and embeds stay literal and inert' $r ($r -eq '[true,true,true,true,false,true]')

$r = J @'
const h = home(); const n = docs.length; const r = await follow('Plan', 'Plan.md');
return JSON.stringify([r, docs.length - n, h.dirty, getActive().path.endsWith('\\Projects\\Plan.md')]);
'@
T 'WL01 [[Plan]] opens the unique Vault note Projects\Plan.md; source not dirty' $r ($r -eq '["Plan.md",1,false,true]')

$r = J @'
await goHome(); const n = docs.length; const r = await follow('My plan', 'Plan.md');
return JSON.stringify([r, docs.length - n]);
'@
T 'WL02/WL06 [[Plan|My plan]] shows the alias, opens the target, reuses the open tab' $r ($r -eq '["Plan.md",0]')

$r = J @'
await goHome(); const a = await follow('Projects/Sub/Deep', 'Deep.md');
await goHome(); const s = [...preview.querySelectorAll('.wikilink-live')]; const uni = s.find(x => x.textContent.startsWith('Caf')); uni.click(); await until(() => name() && name().startsWith('Caf')); const b = name();
await goHome(); const cy = s.length && [...preview.querySelectorAll('.wikilink-live')].find(x => x.textContent === '\u041f\u0440\u0438\u0432\u0435\u0442'); cy.click(); await until(() => name() === '\u041f\u0440\u0438\u0432\u0435\u0442.md'); const c = name() === '\u041f\u0440\u0438\u0432\u0435\u0442.md';
return JSON.stringify([a, b === 'Caf\u00e9 \u00fcn\u00ef \ud83d\ude00.md', c]);
'@
T 'WL03 nested path, accented+emoji and Cyrillic note names open' $r ($r -eq '["Deep.md",true,true]')

$r = J @'
const h = await goHome(); live('Twin').click(); await until(dlgOpen);
const list = document.getElementById('wiki-dlg-list'); const opts = [...list.options].map(o => o.textContent);
const focusIn = document.activeElement === list; const title = document.getElementById('wiki-dlg-title').textContent;
esc(); await until(() => !dlgOpen()); await sleep(100);
const back = document.activeElement && document.activeElement.textContent === 'Twin';
return JSON.stringify([title, opts, focusIn, dlgOpen(), getActive() === h, back]);
'@
T 'WL04/WL10 [[Twin]] (two notes): chooser lists both, focus in list, Escape cancels, focus returns to the link' $r ($r -eq '["Which note?",["Archive\\Twin.md","Projects\\Twin.md"],true,false,true,true]')

$r = J @'
await goHome(); live('Twin').click(); await until(dlgOpen);
const list = document.getElementById('wiki-dlg-list'); list.selectedIndex = 1;
list.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
await until(() => name() === 'Twin.md'); return getActive().path.endsWith('\\Projects\\Twin.md');
'@
T 'WL04 choosing the second note with Enter opens exactly that note' $r ($r -eq 'true')

$r = J @'
const h = await goHome(); const n = docs.length; live('Nope').click(); await until(dlgOpen);
const title = document.getElementById('wiki-dlg-title').textContent; const openHidden = document.getElementById('wiki-dlg-open').hidden;
document.getElementById('wiki-dlg-copy').click(); await sleep(150); const clip = await clipboard.readText();
esc(); await until(() => !dlgOpen());
return JSON.stringify([title, openHidden, clip, docs.length - n, getActive() === h]);
'@
T 'WL04 missing note: dialog, no Open, Copy target copies [[Nope]] target, nothing opened' $r ($r -eq '["Note not found",true,"Nope",0,true]')
T 'WL04 missing note was not created on disk' (Test-Path "$V\Nope.md") (-not (Test-Path "$V\Nope.md"))

$r = J @'
await goHome(); live('Folder').click(); await until(dlgOpen); const t = document.getElementById('wiki-dlg-title').textContent; esc(); await until(() => !dlgOpen());
return t;
'@
T 'WL03 a folder named Folder.md is not a note (missing)' $r ($r -eq 'Note not found')

$r = J @'
await goHome(); const r = await follow('Plan#Steps', 'Plan.md'); await sleep(200);
const d = getActive(); const a = [layoutMode, atHeading(d, '## Steps', 'Steps')];
setLayoutMode('split-ep'); await goHome(); await follow('Plan#Steps', 'Plan.md'); await sleep(200);
const b = [layoutMode, atHeading(d, '## Steps', 'Steps')];
return JSON.stringify([r, ...a, ...b]);
'@
T 'WL05 [[Plan#Steps]] opens Plan at the Steps heading (opens in Preview Only since v2.4.6: preview selection; Split: editor caret)' $r ($r -eq '["Plan.md","preview-only",true,"split-ep",true]')

$r = J @'
const th = await openPath('@VJ@\\Tagged\\TagHome.md'); setLayoutMode('split-ep'); await until(() => live('TagPlan#Steps')); await sleep(200);
const r = await follow('TagPlan#Steps', 'TagPlan.md'); await sleep(250); const d = getActive();
const a = [r, layoutMode, atHeading(d, '## Steps', 'Steps'), d.dirty];
d.dirty = false; await closeTab(d.id); th.dirty = false; await closeTab(th.id); await sleep(150);
return JSON.stringify(a);
'@
T 'WL05 [[TagPlan#Steps]] to a tagged note: opens in Preview Only and the preview selection is in the Steps heading; not dirty' $r ($r -eq '["TagPlan.md","preview-only",true,false]')

$r = J @'
await goHome(); await follow('Plan#No such heading', 'Plan.md'); await until(() => /no heading/i.test(wikiLastStatus)); return JSON.stringify([name(), wikiLastStatus]);
'@
T 'WL05 missing heading: note opens, message says the heading is not there' $r ($r -match '^\["Plan.md","There is no heading')

$r = J @'
const h = await goHome(); live('#Local two').click(); await sleep(300);
return JSON.stringify([getActive() === h, editor.selectionStart === h.content.indexOf('## Local two'), h.dirty]);
'@
T 'WL05 [[#Local two]] goes to the heading in this note, without dirtying it' $r ($r -eq '[true,true,false]')

$r = J @'
await goHome(); await follow('Dup#Same', 'Dup.md'); await until(() => /headings are called/.test(wikiLastStatus)); const d = getActive();
return JSON.stringify([atHeading(d, '## Same', 'Same'), wikiLastStatus]);
'@
T 'WL05 duplicate headings: goes to the first and says so' $r ($r -eq '[true,"2 headings are called \"Same\": went to the first."]')

$r = J @'
await goHome(); await follow('Plan#^blk1', 'Plan.md'); await until(() => /Block links/.test(wikiLastStatus)); return /not supported/.test(wikiLastStatus);
'@
T 'WL05 [[Plan#^blk1]] opens the note and reports block links as unsupported' $r ($r -eq 'true')

$r = J @'
const h = await goHome(); const n = docs.length; wikiLastStatus = ''; live('Out/Secret').click(); await until(() => wikiLastStatus); const a = wikiLastStatus;
await goHome(); wikiLastStatus = ''; live('./Plan').click(); await until(() => wikiLastStatus); const b = wikiLastStatus;
return JSON.stringify([/link/i.test(a), b.length > 0 && !/opened/.test(b), docs.length - n, docs.some(d => d.path && /Secret/.test(d.path)), getActive() === h]);
'@
T 'WL08 [[Out/Secret]] through a junction is refused; [[./Plan]] reported unsupported; nothing opened' $r ($r -eq '[true,true,0,false,true]')

$r = J @'
const out = [];
const tryOpen = async (p) => { try { await vinvoke('cmd_vault_open_note', { path: p }); return 'OPENED'; } catch (e) { return String(e).slice(0, 40); } };
out.push(await tryOpen('@OJ@\\Secret.md'));
out.push(await tryOpen('@VJ@\\Out\\Secret.md'));
out.push(await tryOpen('@VJ@\\..\\outside\\Secret.md'));
out.push(await tryOpen('@VJ@\\Folder.md'));
out.push(await tryOpen('C:\\Windows\\win.ini'));
const res = async (t) => (await vinvoke('cmd_vault_resolve_wikilink', { source: '@VJ@\\Home.md', target: t })).status;
for (const t of ['../outside/Secret', '@OJ@\\Secret', '\\\\localhost\\c$\\Windows\\win', 'https://example.com', 'file:///C:/x', 'CON', 'Plan.md:ads', '\\\\.\\PhysicalDrive0']) out.push(await res(t));
return JSON.stringify(out);
'@
T 'WL08 direct calls: outside, junction, .., folder and C:\ reads refused; traversal/URL/UNC/device/ADS unsupported' $r (($r -notmatch 'OPENED') -and ($r -match '(,"unsupported"){8}\]$'))

$r = J @'
await goHome(); const n = docs.length; const s = live('Plan'); const out = [];
const r = document.createRange(); r.selectNodeContents(s); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
s.click(); await sleep(400); out.push(name()); sel.removeAllRanges();
s.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0, clientX: 10, clientY: 10 }));
s.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, button: 0, clientX: 60, clientY: 10 })); await sleep(400); out.push(name());
s.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, button: 1 })); await sleep(300); out.push(name());
s.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2 })); await sleep(300); out.push(name());
out.push(docs.length - n); return JSON.stringify(out);
'@
T 'WL10 no activation on a selection, a drag, a middle click or a right-click' $r ($r -eq '["Home.md","Home.md","Home.md","Home.md",0]')

$r = J @'
await goHome(); const s = live('Plan'); s.focus(); const f = document.activeElement === s;
s.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await until(() => name() === 'Plan.md'); const a = name();
await goHome(); const d = live('Projects/Sub/Deep'); d.focus(); d.dispatchEvent(new KeyboardEvent('keydown', { key: ' ', bubbles: true, cancelable: true })); await until(() => name() === 'Deep.md'); const b = name();
return JSON.stringify([f, a, b]);
'@
T 'WL10 keyboard: focusable link, Enter and Space follow it' $r ($r -eq '[true,"Plan.md","Deep.md"]')

$r = J @'
const out = []; await goHome();
vaultDisable(); await sleep(200); wikiLastStatus = ''; live('Plan').click(); await until(() => wikiLastStatus); out.push(/Choose a Vault/.test(wikiLastStatus), name());
settings.vaultRoot = '@VJ@-missing'; wikiLastStatus = ''; live('Plan').click(); await until(() => wikiLastStatus); out.push(/not available/.test(wikiLastStatus), name());
vaultSetRoot('@VJ@'); await until(() => vault.state === 'ok');
await invoke('cmd_vault_test_faults', { faults: 'limit-visit=3' });
const r1 = await vinvoke('cmd_vault_resolve_wikilink', { source: '@VJ@\\Home.md', target: 'Nope' });
wikiLastStatus = ''; live('Nope').click(); await until(() => wikiLastStatus || dlgOpen()); const opened = dlgOpen(); if (opened) esc();
await invoke('cmd_vault_test_faults', { faults: '' });
out.push(r1.status, opened, /complete/i.test(wikiLastStatus), name()); return JSON.stringify(out);
'@
T 'WL11 no Vault; unavailable Vault; a walk cut short says incomplete, not missing (SIMULATED limit)' $r ($r -eq '[true,"Home.md",true,"Home.md","incomplete",false,true,"Home.md"]')

$r = J @'
const h = home(); return JSON.stringify([h.dirty, docs.filter(d => d.dirty).length]);
'@
T 'WL12 after every link click no tab is dirty' $r ($r -eq '[false,0]')
$s = Same "$V\Home.md" $homeCopy
T 'WL12 Home.md bytes and time stamp unchanged after all navigation (byte oracle)' "$s / $((Get-Item "$V\Home.md").LastWriteTimeUtc -eq $homeMtime)" ($s -eq 'same' -and (Get-Item "$V\Home.md").LastWriteTimeUtc -eq $homeMtime)
T 'WL08 the outside folder is untouched' (Get-Content -Raw "$O\Secret.md") ((Get-Content -Raw "$O\Secret.md") -match 'SECRET')

# ---------- export stays inert ----------
$r = J @'
// The 15 parser links export as plain labels. The fixture's forged span is the note's own raw HTML and
// is exported as written (as any raw HTML was in v2.1.5); the export page has no link code to act on it.
await goHome(); const html = buildExportHtml(getActive());
const parser = [...html.matchAll(/<span class="wikilink" title="Wiki link: [^"]*">/g)].length;
const tokens = [...html.matchAll(/data-wiki="([^"]*)"/g)].map(m => m[1]);
return JSON.stringify([parser, tokens, /wikiActivate|followWikiLink/.test(html)]);
'@
T 'WL07 exported HTML: 15 inert parser labels, no live token (only the forged span''s own all-zero text), no link code' $r ($r -eq '[15,["00000000000000000000000000000000:0"],false]')

# ================= Outline navigation, Properties keyboard, front matter timing =================
$r = J @'
const d = await openPath('@VJ@\\Projects\\Plan.md'); setLayoutMode('split-ep'); if (!settings.outline) changeSetting('outline', true); renderOutline(); await sleep(300);
const items = [...document.querySelectorAll('#outline-list .outline-item')]; items[2].click(); await sleep(250);
const a = editor.selectionStart === d.content.indexOf('## Steps');
setLayoutMode('preview-only'); await sleep(400); gotoHeading(2); await sleep(250);
// Plan.md is shorter than the pane: "scrolled" means at the top, or as far as the pane can scroll;
// and the preview selection is in the heading.
const el = preview.querySelectorAll('h1,h2,h3')[2]; const top0 = el.getBoundingClientRect().top - preview.getBoundingClientRect().top;
const top = (top0 > -2 && top0 < 40) || preview.scrollTop >= preview.scrollHeight - preview.clientHeight - 1 ? (atHeading(d, '## Steps', 'Steps') ? 0 : 999) : top0;
setLayoutMode('split-ep'); await sleep(300);
editor.focus(); editor.setSelectionRange(0, 0); editorInsertText('# New top\n'); await sleep(400);
gotoHeading(3); await sleep(200); gotoHeading(3); await sleep(250);
const b = editor.selectionStart === d.content.indexOf('## Steps');
runToolbarCommand('undo'); await sleep(300); const clean = !d.dirty;
return JSON.stringify([items.map(x => x.textContent), a, top > -2 && top < 40, b, clean]);
'@
T 'OL03 [codemirror] Outline: editor offset, preview scroll in Preview Only, correct after an edit above' $r ($r -eq '[["Plan","Intro","Steps"],true,true,true,true]')

$r = J @'
const d = makeDoc(null, '---\ntitle: T\ntags: [a, b]\n---\n# Body\n', {}); addDocAndActivate(d); setLayoutMode('split-ep'); renderOutline(); await sleep(300);
const b = document.querySelector('#props .props-edit'); if (!b) return 'no button';
// v2.1.8: the Outline's Properties start collapsed; open them the way a user does (the heading).
if (!document.getElementById('props').open) { document.getElementById('props-head').click(); await sleep(150); }
const c0 = d.content, d0 = d.dirty; // an untitled tab with text is already "unsaved"
b.focus(); const f = document.activeElement === b; b.click(); await sleep(250);
const ae = document.activeElement; return JSON.stringify([f, b.tagName, !!(ae && ae.closest && ae.closest('.cm-editor, #editor, textarea')), d.content !== c0 || d.dirty !== d0]);
'@
T 'PR03 Properties Edit-in-Source is a focusable button; activating it moves focus to the editor; nothing dirtied' $r ($r -match '^\[true,"BUTTON",true,false\]$')

$r = J @'
const t = (f) => { const s = performance.now(); const v = f(); return [performance.now() - s, v]; };
const out = {};
const big = '---\n' + 'k: ' + 'x'.repeat(65536 - 12) + '\n---\n# B\n';
const atLimit = '---\n' + Array.from({ length: 2046 }, (_, i) => 'k' + i + ': v').join('\n') + '\n---\n# B\n';
const over = '---\n' + Array.from({ length: 2100 }, (_, i) => 'k' + i + ': v').join('\n') + '\n---\n# B\n';
const unclosed = '---\n' + 'a: b\n'.repeat(200000);
const nasty = '---\n' + ('k: "' + '\\"'.repeat(5000) + '\n').repeat(10) + '---\n';
for (const [n, s] of Object.entries({ big, atLimit, over, unclosed, nasty })) {
  const [ms1, fm] = t(() => frontmatterOf(s)); const [ms2, p] = t(() => (fm.state === 'recognized' ? propertiesOf(fm) : null)); const [ms3, hs] = t(() => headingsOf(s));
  // [state, front matter + Properties ms, chars, Markdown headings ms (marked's lexer; the preview pays the same)]
  fmCache = { text: null };
  out[n] = [fm.state, Math.round(ms1 + ms2), s.length, Math.round(ms3)];
}
return JSON.stringify(out);
'@
"FM04 timings [state, front-matter+Properties ms, chars, headings/lexer ms]: $r"
T 'FM04 front matter at/over 64 KiB and 2,048 lines, unclosed and pathological input: front matter + Properties under 100 ms each' $r ($r -match '^\{' -and -not ([regex]::Matches($r, '\["\w+",(\d+),') | Where-Object { [int]$_.Groups[1].Value -gt 100 }))

# ---------- Hidden Characters (CodeMirror): real BOM vs in-text FEFF, per-break endings, no contamination ----------
$bj = JS $B
$r = J @'
const out = {};
if (!settings.showHidden) changeSetting('showHidden', true);
setLayoutMode('edit-only');
for (const f of ['utf8-bom-nonbmp.md', 'unicode-separators.md', 'mixed-noeol.md', 'utf8-crlf-controls.md']) {
  const d = await openPath('@BJ@\\' + f); await sleep(500);
  const root = document.querySelector('.cm-content') || document.getElementById('editor-highlight');
  const eols = [...root.querySelectorAll('.hc-eol')].map(e => e.dataset.e);
  const codes = [...new Set([...root.querySelectorAll('.hc-zw,.hc-nb')].map(e => e.dataset.c))].sort();
  out[f] = { bomMark: root.querySelectorAll('.hc-bom').length, eols, codes, sum: hiddenCharSummary(d), clean: !d.dirty, text: d.content.includes('\u00b7') || d.content.includes('\u2192') };
}
changeSetting('showHidden', false); setLayoutMode('split-ep');
return JSON.stringify(out);
'@
$h = $r | ConvertFrom-Json
"HC detail: $r"
T 'HC01 real UTF-8 BOM: one BOM marker; summary says BOM at the start' "$($h.'utf8-bom-nonbmp.md'.bomMark) / $($h.'utf8-bom-nonbmp.md'.sum)" ($h.'utf8-bom-nonbmp.md'.bomMark -eq 1 -and $h.'utf8-bom-nonbmp.md'.sum -match 'BOM\) at the start')
T 'HC01 no-BOM file with an in-text U+FEFF: no BOM marker, not reported as a file BOM' "$($h.'unicode-separators.md'.bomMark) / $($h.'unicode-separators.md'.sum)" ($h.'unicode-separators.md'.bomMark -eq 0 -and $h.'unicode-separators.md'.sum -notmatch 'at the start' -and $h.'unicode-separators.md'.codes -contains 'FEFF')
T 'HC02 mixed endings: one marker per real break (CRLF, LF, CR, CRLF), none after the unterminated last line' ($h.'mixed-noeol.md'.eols -join ',') (($h.'mixed-noeol.md'.eols -join ',') -eq 'CRLF,LF,CR,CRLF')
T 'HC02 C0/C1/ESC/DEL/zero-width/separators get code labels (0007 000B 000C 001B 007F 0085 200B)' (($h.'utf8-crlf-controls.md'.codes + $h.'unicode-separators.md'.codes) -join ',') ((@('0007', '000B', '000C', '001B', '007F', '0085', '200B') | ForEach-Object { ($h.'utf8-crlf-controls.md'.codes + $h.'unicode-separators.md'.codes) -contains $_ }) -notcontains $false)
T 'HC03 markers never enter the text; no tab became dirty' (($h.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value.clean)/$($_.Value.text)" }) -join ' ') (-not ($h.PSObject.Properties | Where-Object { -not $_.Value.clean -or $_.Value.text }))

$r = J @'
if (!settings.showHidden) changeSetting('showHidden', true);
const d = await openPath('@BJ@\\mixed-noeol.md'); setLayoutMode('split-ep'); await sleep(300); // a new .md opens in Preview Only
editor.focus(); editor.setSelectionRange(0, 0); const t = editor.value.slice(0, 4); editor.setSelectionRange(0, d.content.length); document.execCommand('copy'); await sleep(150);
const clip = await clipboard.readText(); const html = buildExportHtml(d);
changeSetting('showHidden', false);
return JSON.stringify([clip === d.content, /hc-(sp|eol|zw|bom)/.test(html)]);
'@
T 'HC03 copying with Hidden Characters on gives the plain text; export has no markers' $r ($r -eq '[true,false]')

$r = J @'
// The Outline (on since OL03) re-lexes the whole document on every toggle: a separate,
// pre-existing cost (about 2.7 s here on v2.1.5 too), measured on its own below, not part of HC04.
const outlineWas = settings.outline; if (outlineWas) changeSetting('outline', false);
const big = ('word \u00a0 x\u200by\t\n').repeat(60000); const d = makeDoc(null, big, {}); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(300);
const t0 = performance.now(); changeSetting('showHidden', true); await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); const on = performance.now() - t0;
const t1 = performance.now(); editor.setSelectionRange(big.length / 2, big.length / 2); editorInsertText('z'); await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); const type = performance.now() - t1;
const s0 = performance.now(); const sum = hiddenCharSummary(d); const sumMs = performance.now() - s0;
changeSetting('showHidden', false); await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
changeSetting('outline', true); await sleep(300);
const o0 = performance.now(); changeSetting('showHidden', true); await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); const withOutline = performance.now() - o0;
changeSetting('showHidden', false); if (!outlineWas) changeSetting('outline', false);
d.dirty = false; await closeTab(d.id); setLayoutMode('split-ep');
return JSON.stringify([Math.round(on), Math.round(type), Math.round(sumMs), big.length, Math.round(withOutline)]);
'@
"HC04 timings [toggle on ms, one keystroke ms, summary ms, chars, toggle with Outline on ms (info, pre-existing)]: $r"
$hc4 = $r | ConvertFrom-Json
T 'HC04 1 MB of hidden characters: toggle, a keystroke and the summary each under 1 s (REAL, one run, Outline off)' $r ($hc4.Count -eq 5 -and $hc4[0] -lt 1000 -and $hc4[1] -lt 1000 -and $hc4[2] -lt 1000)

# ---------- PF07 layout watchdog: a busy UI thread must not stop a healthy worker; a hung one is still stopped ----------
$r = J @'
const block = (ms) => { const e = performance.now() + ms; while (performance.now() < e) {} };
const run = (k, lines) => new Promise(res => { const t = performance.now(); runLayoutJob(k, lines, 'groups', j => res([j.status, j.reason, Math.round(performance.now() - t)])); block(2600); });
const good = compileLayout({ pattern: '/^(?<time>\\w{3} [ \\d]\\d \\d\\d:\\d\\d:\\d\\d) (?<source>\\S+) (?<prog>[^\\[]+)\\[(?<pid>\\d+)\\]: (?<level>[A-Z]+) (?<message>.*)$/' });
const lines = []; for (let i = 0; i < 400000; i++) lines.push('Jan  5 10:' + String(i % 60).padStart(2, '0') + ':00 host app[' + i + ']: INFO message number ' + i);
const a = await run(good, lines);
const evil = compileLayout({ pattern: '/^(?<x>(a+)+)$/' });
const b = await run(evil, ['a'.repeat(40) + '!']);
return JSON.stringify([a, b]);
'@
"PF07 [healthy job with a 2.6 s UI block, hung job with a 2.6 s UI block]: $r"
$pf7 = $r | ConvertFrom-Json
T 'PF07 a 2.6 s UI-thread block does not stop a healthy layout worker' $r ($pf7[0][0] -eq 'done')
T 'PF07 a hung worker is still stopped by the 2 s watchdog (limit unchanged)' $r ($pf7[1][0] -eq 'stopped' -and $pf7[1][1] -like 'one line took over 2*' -and $pf7[1][2] -lt 6000)
Stop-App

# ================= byte oracles, both engines =================
function Expected-Insert([string]$file, [string]$enc) {
    $b = [IO.File]::ReadAllBytes($file)
    switch ($enc) {
        'utf16le' { $m = [Text.Encoding]::Unicode.GetBytes('MARK'); $x = [Text.Encoding]::Unicode.GetBytes('!') }
        'utf16be' { $m = [Text.Encoding]::BigEndianUnicode.GetBytes('MARK'); $x = [Text.Encoding]::BigEndianUnicode.GetBytes('!') }
        default { $m = [Text.Encoding]::ASCII.GetBytes('MARK'); $x = [byte[]](0x21) }
    }
    for ($i = 0; $i -le $b.Length - $m.Length; $i++) {
        $ok = $true; for ($k = 0; $k -lt $m.Length; $k++) { if ($b[$i + $k] -ne $m[$k]) { $ok = $false; break } }
        if ($ok) { $at = $i + $m.Length; return [byte[]]($b[0..($at - 1)] + $x + $b[$at..($b.Length - 1)]) }
    }
    # No MARK (the optional private file): the edit is "!" at the very end of the text.
    if ($enc -eq 'utf8') { return [byte[]]($b + $x) }
    throw "MARK not found in $file"
}
$byteFiles = [ordered]@{ 'utf8-crlf-controls.md' = 'utf8'; 'utf8-bom-nonbmp.md' = 'utf8'; 'utf16le-bom.txt' = 'utf16le'; 'utf16be-bom.txt' = 'utf16be'; 'cp1252.txt' = 'ansi'; 'unicode-separators.md' = 'utf8'; 'mixed-noeol.md' = 'utf8' }
# IO01: the owner's authentic 33-NUL note, only when its private local copy is named in
# NOTEPADMD_PRIVATE_NUL. It is copied into the disposable folder; only pass/fail is reported.
if ($env:NOTEPADMD_PRIVATE_NUL -and (Test-Path -LiteralPath $env:NOTEPADMD_PRIVATE_NUL)) {
    Copy-Item -LiteralPath $env:NOTEPADMD_PRIVATE_NUL "$B\private-nul.md"
    # The private source is kept read-only; the disposable copy must be writable for the save checks.
    (Get-Item -LiteralPath "$B\private-nul.md").IsReadOnly = $false
    $nul = ([IO.File]::ReadAllBytes("$B\private-nul.md") | Where-Object { $_ -eq 0 }).Count
    T 'IO01 private authentic note copied to the disposable folder (NUL bytes counted)' $nul ($nul -eq 33)
    $byteFiles['private-nul.md'] = 'utf8'
} else { [void]$notRun.Add('IO01 authentic 33-NUL note: NOTEPADMD_PRIVATE_NUL not set (private file, not in the repository)') }
$work = "$fxRoot\work"; New-Item -ItemType Directory $work | Out-Null; $w = JS $work

function EditSave([string]$path, [string]$after) {
    $js = @'
const d = await openPath('@P@'); setLayoutMode('split-ep'); await sleep(300);
const c = d.content;
if ('@A@' !== 'keep') {
  const k = c.indexOf('MARK'); const pos = k >= 0 ? k + 4 : c.length;
  editor.focus(); editor.setSelectionRange(pos, pos); editorInsertText('!'); await sleep(250);
  if (d.content !== c.slice(0, pos) + '!' + c.slice(pos)) return 'insert did not land';
  if ('@A@' === 'undo') { editor.focus(); runToolbarCommand('undo'); await sleep(250); if (d.content !== c) return 'undo did not restore the text'; }
}
let asked = ''; dialogApi.ask = async (m) => { asked += m; return false; }; dialogApi.message = async (m) => { asked += m; };
const ok = await saveDocGeneric(d);
d.dirty = false; await closeTab(d.id);
return ok ? 'saved' : 'not saved: ' + asked.slice(0, 120);
'@
    return J ($js -replace '@P@', (JS $path) -replace '@A@', $after)
}
function ByteSuite([string]$engine) {
    foreach ($f in $byteFiles.Keys) {
        foreach ($mode in 'keep', 'undo', 'insert') {
            $copy = "$work\$engine-$mode-$f"; Copy-Item -LiteralPath "$B\$f" $copy
            $r = EditSave $copy $mode
            if ($mode -eq 'insert') { [IO.File]::WriteAllBytes("$copy.expected", (Expected-Insert "$B\$f" $byteFiles[$f])); $s = Same $copy "$copy.expected" }
            else { $s = Same $copy "$B\$f" }
            T "[$engine] IO byte oracle $f : $mode" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
        }
    }
}

Start-App $Exe $null
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Engine 1 is CodeMirror' $engine ($engine -eq 'codemirror')
ByteSuite $engine
Stop-App

Start-App $Exe $null
[void](J "localStorage.setItem('notepadmd.editor', 'textarea'); return 1")
Stop-App
Start-App $Exe $null
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Engine 2 is the textarea' $engine ($engine -eq 'textarea')
if ($engine -eq 'textarea') {
    ByteSuite 'textarea'
    $r = J @'
vaultSetRoot('@VJ@'); await until(() => vault.state === 'ok');
const h = await openPath('@VJ@\\Home.md'); setLayoutMode('split-ep'); await until(() => live('Plan')); await sleep(200);
const a = await follow('Plan#Steps', 'Plan.md'); await sleep(200); const d = getActive(); setLayoutMode('split-ep');
await goHome(); await follow('Plan#Steps', 'Plan.md'); await sleep(200);
const ok = editor.selectionStart === d.content.indexOf('## Steps');
if (!settings.outline) changeSetting('outline', true); renderOutline(); await sleep(250);
document.querySelectorAll('#outline-list .outline-item')[1].click(); await sleep(250);
return JSON.stringify([a, ok, editor.selectionStart === d.content.indexOf('## Intro'), home().dirty]);
'@
    T 'WL05/OL03 [textarea] heading link and Outline land on the heading offset' $r ($r -eq '["Plan.md",true,true,false]')
} else { [void]$notRun.Add('textarea pass: engine could not be switched') }
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
Stop-App
# The junction is removed with rmdir (never a recursive delete through it); the rest is left in
# the disposable test folder.
cmd /c rmdir "$V\Out" | Out-Null
# The owner's private note must not linger: delete only this run's copies of it (inside $fxRoot).
Get-ChildItem -LiteralPath $fxRoot -Recurse -File -Filter '*private-nul*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
if (Get-ChildItem -LiteralPath $fxRoot -Recurse -File -Filter '*private-nul*' -ErrorAction SilentlyContinue) { [void]$notRun.Add('cleanup: a copy of the private note could not be deleted from ' + $fxRoot) }

$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
foreach ($n in $notRun) { "NOT RUN: $n" }
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
