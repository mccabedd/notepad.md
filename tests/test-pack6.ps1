param([string]$Exe)
# Pack #6 (v2.1.8 candidate): items 01-10 through the real app (DevTools protocol, no real keyboard).
#   01 Advanced Find toggles   02 inline title   03 tagged notes open in Preview   04 clickable tags
#   05 code blocks wrap        06 active tab visible   07 Insert Hyperlink   08/09 Properties size/disclosure
#   10 {{date}} in Insert Properties
# Every fixture is written fresh into a disposable folder of the test directory (also the Vault for 04).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\pack6-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
window.__msgs = window.__msgs || []; dialogApi.ask = async () => false; dialogApi.message = async (m) => { window.__msgs.push(String(m)); };
const FX = '@FJ@';
const open = async (name) => { const d = await openPath(FX + '\\' + name); await until(() => getActive() === d); await sleep(250); return d; };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}
# Real input through the DevTools protocol (not element.click()): the mouse goes to the element's
# centre in the viewport; keys are dispatched as key events to whatever has the focus.
function ClickXY([double]$x, [double]$y) {
    [void](Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseMoved'; x = $x; y = $y; button = 'none'; buttons = 0 })
    [void](Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $x; y = $y; button = 'left'; buttons = 1; clickCount = 1 })
    [void](Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $x; y = $y; button = 'left'; buttons = 0; clickCount = 1 })
    Start-Sleep -Milliseconds 350
}
function ClickSel([string]$sel) {
    $p = J "const b = document.querySelector('$sel'); if (!b) return 'none'; b.scrollIntoView({ block: 'nearest', inline: 'nearest' }); await sleep(60); const r = b.getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])"
    if ($p -eq 'none' -or -not $p) { return $false }
    $xy = $p | ConvertFrom-Json
    ClickXY $xy[0] $xy[1]
    return $true
}
function Key([string]$key, [string]$code, [int]$vk, [string]$text = '') {
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = $key; code = $code; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    if ($text) { [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'char'; key = $key; text = $text; windowsVirtualKeyCode = $vk }) }
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = $key; code = $code; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    Start-Sleep -Milliseconds 250
}
function TypeText([string]$t) { [void](Cdp 'Input.insertText' @{ text = $t }); Start-Sleep -Milliseconds 150 }

# ---------------- fixtures ----------------
$taggedText = "---`ntitle: Brakes`ntags: [handbrake, `"a b`", `"x status:done`"]`nstatus: draft`n---`n# Tagged`n`nBody text.`n"
[void](Fixture 'tagged.md' $taggedText)
[void](Fixture 'scalar.md' "---`ntags: solo`n---`nBody.`n")
[void](Fixture 'block.md' "---`ntags:`n  - blocky`n---`nBody.`n")
[void](Fixture 'untagged.md' "---`ntitle: none`n---`nBody #handbrake here.`n")
[void](Fixture 'bodytag.md' "# Note`n`nOnly a body #tag here.`n")
[void](Fixture 'nulltags.md' "---`ntags: null`n---`nBody.`n")
[void](Fixture 'emptylist.md' "---`ntags: []`n---`nBody.`n")
[void](Fixture 'badyaml.md' "---`ntags: [unclosed`n---`nBody.`n")
[void](Fixture 'ext.markdown' "---`ntags: [handbrake]`n---`nBody.`n")
[void](Fixture 'other.md' "---`ntags: handbrake`n---`nOther.`n")
[void](Fixture 'spaced.md' "---`ntags: [`"a b`"]`n---`nSpaced.`n")
[void](Fixture 'injected.md' "---`ntags: x`nstatus: done`n---`nInjected.`n")
[void](Fixture 'code.md' ("# Code`n`n``````js`nconst veryLongLine = '" + ('x' * 400) + "'; // end`n    indented();`n```````n"))
[void](Fixture 'code2.md' "# Code 2`n`n``````html`n<a href=`"x`">&amp; tab`there</a>  `n`n  trailing spaces and a blank line above`n```````n")
[void](Fixture 'src2.md' "Source two.`n")
[void](Fixture 'gone.md' "Will be deleted on disk while open.`n")
[void](Fixture 'vanish.md' "Will vanish on disk while open.`n")
# Byte oracles for {{date}} insertion: BOM + CRLF, and plain LF; the body has non-ASCII text.
$dateBodyCrlf = "Line one`r`nBody caf$([char]0xE9) $([char]0x2014) end`r`n"
$dateBodyLf = "Line one`nBody caf$([char]0xE9) $([char]0x2014) end`n"
[IO.File]::WriteAllBytes("$fx\date-crlf-bom.md", [byte[]](0xEF, 0xBB, 0xBF) + $utf8.GetBytes($dateBodyCrlf))
[IO.File]::WriteAllBytes("$fx\date-lf.md", $utf8.GetBytes($dateBodyLf))
# Mixed line endings (3 CRLF, 2 LF, no final newline) and a note that contains the date tokens as text.
$dateBodyMixed = "One`r`nTwo`nThree caf$([char]0xE9)`r`nFour`nFive`r`nend"
[IO.File]::WriteAllBytes("$fx\date-mixed.md", $utf8.GetBytes($dateBodyMixed))
$dateTokensBody = "Keep {{date}} and <% tp.date.now(`"YYYY-MM-DD`") %> as text.`n"
[IO.File]::WriteAllBytes("$fx\date-tokens.md", $utf8.GetBytes($dateTokensBody))

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS

# ================= 03: which view a note opens in =================
$r = J @'
settings.openViewMd = 'auto'; const out = {};
for (const n of ['tagged.md', 'scalar.md', 'block.md', 'untagged.md', 'bodytag.md', 'nulltags.md', 'emptylist.md', 'badyaml.md', 'ext.markdown']) { const d = await open(n); out[n] = d.layoutMode; await closeNoSave(d); }
settings.openViewMd = 'preview-only'; return JSON.stringify(out);
'@
T '03 Opening files Automatic, saved .md: flow/scalar/block tags -> Preview; no/empty/null/malformed tags or body #tags -> Edit; .markdown follows Default view (Preview Only by default)' $r ($r -eq '{"tagged.md":"preview-only","scalar.md":"preview-only","block.md":"preview-only","untagged.md":"edit-only","bodytag.md":"edit-only","nulltags.md":"edit-only","emptylist.md":"edit-only","badyaml.md":"edit-only","ext.markdown":"preview-only"}')
$r = J "const d = newUntitledDoc(); addDocAndActivate(d); const r = [settings.newTabView, d.layoutMode, layoutMode]; await closeNoSave(d); return JSON.stringify(r)"
T '03 New Markdown tab starts in Edit although the fresh-profile Default view is Preview Only' $r ($r -eq '["preview-only","edit-only","edit-only"]')
$r = J @'
const keepV = settings.newTabView, keepF = settings.newTabFormat; const out = [];
const host = await open('tagged.md'); setLayoutMode('split-pe'); await sleep(100);
for (const v of ['preview-only', 'split-ep', 'split-pe', 'same']) {
  settings.newTabView = v; settings.newTabFormat = 'markdown'; const m = newUntitledDoc(); addDocAndActivate(m); await sleep(80); out.push('md:' + v + '=' + m.layoutMode + '/' + layoutMode); await closeNoSave(m); setActiveTab(host.id); await sleep(80);
  settings.newTabFormat = 'plaintext'; const t = newUntitledDoc(); addDocAndActivate(t); await sleep(80); out.push('txt:' + v + '=' + t.layoutMode); await closeNoSave(t); setActiveTab(host.id); await sleep(80);
}
settings.openViewMd = 'auto'; settings.newTabView = 'split-ep'; const mk = await open('ext.markdown'); out.push('markdown=' + mk.layoutMode); await closeNoSave(mk);
const ut = await open('untagged.md'); out.push('untagged=' + ut.layoutMode); await closeNoSave(ut); settings.openViewMd = 'preview-only';
settings.newTabView = keepV; settings.newTabFormat = keepF; host.layoutMode = 'preview-only'; await closeNoSave(host);
return JSON.stringify(out);
'@
T '03 New Markdown tabs start in Edit whatever Default view says; new Plain Text tabs (and .markdown under Automatic) still follow it; untagged .md -> Edit under Automatic' $r ($r -eq '["md:preview-only=edit-only/edit-only","txt:preview-only=preview-only","md:split-ep=edit-only/edit-only","txt:split-ep=split-ep","md:split-pe=edit-only/edit-only","txt:split-pe=split-pe","md:same=edit-only/edit-only","txt:same=split-pe","markdown=split-ep","untagged=edit-only"]')
$r = J "const d = await open('tagged.md'); setLayoutMode('split-ep'); await sleep(150); const d2 = await openPath(FX + '\\tagged.md'); await sleep(150); renderPreview(d); await sleep(150); return JSON.stringify([d === d2, d.layoutMode, layoutMode])"
T '03 A view chosen by hand wins: reopening the same note (reuse) and re-rendering keep it' $r ($r -eq '[true,"split-ep","split-ep"]')
$r = J @'
const keep = JSON.parse(JSON.stringify(settings));
loadSettings({ newTabView: 'preview-only' }); const a = settings.newTabView;
loadSettings({ newTabView: 'edit-only' }); const b = settings.newTabView;
loadSettings({ newTabView: 'split-ep' }); const c = settings.newTabView;
loadSettings({}); const e = settings.newTabView;
loadSettings(keep); applySettings();
return JSON.stringify([a, b, c, e, 'settingsRev' in settings]);
'@
T '03 No migration: a stored Default view is loaded as saved (Preview Only stays Preview Only); a fresh profile gets Preview Only' $r ($r -eq '["preview-only","edit-only","split-ep","preview-only",false]')

# ================= 09 / 08: Properties disclosure and size =================
$r = J @'
const d = getActive(); setLayoutMode('preview-only'); await sleep(300);
const box = preview.querySelector(':scope > details.preview-props'); const s = box.querySelector('summary');
const head = s.textContent.trim(); const chev = !!s.querySelector('.preview-props-chev');
return JSON.stringify([box.open, s.getAttribute('aria-expanded'), head, chev, s.tabIndex, /expand|collapse/i.test(s.textContent)]);
'@
T '09 Properties starts collapsed; chevron + "Properties" (optional count); no Expand/Collapse text; focusable; aria-expanded' $r ($r -match '^\[false,"false","Properties( \(\d+\))?",true,0,false\]$')
$r = J @'
const d = getActive(); preview.querySelector('details.preview-props summary').click(); await sleep(150);
const o = await open('untagged.md'); setLayoutMode('preview-only'); await sleep(300); const other = preview.querySelector('details.preview-props').open;
setActiveTab(d.id); await sleep(300); const back = preview.querySelector('details.preview-props').open;
setLayoutMode('split-ep'); await sleep(300); const split = preview.querySelector('details.preview-props').open; setLayoutMode('preview-only'); await sleep(250);
await closeNoSave(o); return JSON.stringify([d.propsOpen, other, back, split]);
'@
T '09 Per-tab state: opened on one tab, still collapsed on another; kept across tab and view switches' $r ($r -eq '[true,false,true,true]')
$r = J @'
const keep = settings.propsExpandDefault; settings.propsExpandDefault = true;
const o = await open('scalar.md'); setLayoutMode('preview-only'); await sleep(300); const a = preview.querySelector('details.preview-props').open;
settings.propsExpandDefault = keep; await closeNoSave(o); return JSON.stringify([a, keep]);
'@
T '09 Expand Properties by Default (on) opens a tab that has no state of its own; default is off' $r ($r -eq '[true,false]')
$r = J @'
const px = (el) => getComputedStyle(el).fontSize; const box = preview.querySelector('details.preview-props');
const body = px(preview.querySelector(':scope > p') || preview);
const sizes = [px(box.querySelector('summary')), px(box.querySelector('dt')), px(box.querySelector('dd')), px(box.querySelector('.props-chip')), px(box.querySelector('.props-edit'))];
changeFontSize(2); await sleep(400); const box2 = preview.querySelector('details.preview-props'); const body2 = px(preview.querySelector(':scope > p') || preview);
const sizes2 = [px(box2.querySelector('summary')), px(box2.querySelector('dd')), px(box2.querySelector('.props-chip'))]; changeFontSize(-2); await sleep(300);
return JSON.stringify([body, sizes.every(s => s === body), body2, sizes2.every(s => s === body2), body !== body2]);
'@
T '08 Heading, keys, values, tag chips and Edit in Source use the document text size, also after zooming' $r ($r -match '^\["[\d.]+px",true,"[\d.]+px",true,true\]$')
$r = J @'
const cs = (el) => getComputedStyle(el); const box = () => preview.querySelector('details.preview-props'); const para = () => preview.querySelector(':scope > p');
// T08 compares computed font SIZE; the panel keeps its own family and weights (spec: preserve weight/colour choices).
const same = (el) => cs(el).fontSize === cs(para()).fontSize;
box().open = false; await sleep(150); const collapsed = [box().open, same(box().querySelector('summary'))];
const keepS = settings.previewFontSize, keepF = settings.previewFont;
changeSetting('previewFontSize', 19); changeSetting('previewFont', 'Georgia'); await sleep(400); box().open = true; await sleep(150);
const b = box(); const live = [cs(para()).fontSize, cs(para()).fontFamily.includes('Georgia') ? 'Georgia' : cs(para()).fontFamily, ['summary', 'dt', 'dd', '.props-chip', '.props-edit'].map(q => same(b.querySelector(q)))];
changeSetting('previewFontSize', keepS); changeSetting('previewFont', keepF); await sleep(300);
return JSON.stringify([collapsed, live]);
'@
$rDark = J @'
const t0 = themeOverride; themeOverride = 'dark'; applyTheme(); setToolbarVisible(true); await sleep(300);
const cs = (el) => getComputedStyle(el); const box = preview.querySelector('details.preview-props'); box.open = true; await sleep(150);
const para = preview.querySelector(':scope > p') || preview; const body = cs(para).fontSize;
const sizes = ['summary', 'dt', 'dd', '.props-chip', '.props-edit'].map((q) => cs(box.querySelector(q)).fontSize === body);
const lum = (c) => { const m = c.match(/[\d.]+/g).map(Number); const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }; return 0.2126 * f(m[0]) + 0.7152 * f(m[1]) + 0.0722 * f(m[2]); };
const ratio = (a, b) => { const x = lum(a), y = lum(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); };
const bgOf = (el) => { for (let e = el; e; e = e.parentElement) { const c = cs(e).backgroundColor; if (c && !/rgba\(.*, 0\)$/.test(c) && c !== 'transparent') return c; } return 'rgb(255, 255, 255)'; };
const dd = box.querySelector('dd'); const textRatio = ratio(cs(dd).color, bgOf(dd));
const tb = document.getElementById('toolbar'); const seps = [...tb.querySelectorAll('.tb-sep')];
const sepOk = seps.length > 0 && seps.every((s) => { const r = s.getBoundingClientRect(); return r.width >= 1 && r.height > 0 && cs(s).visibility === 'visible' && ratio(cs(s).backgroundColor, bgOf(tb)) > 1.2; });
const chip = box.querySelector('.props-tag'); const chipRatio = chip ? ratio(cs(chip).color, bgOf(chip)) : 0;
const dark = document.documentElement.getAttribute('data-theme');
themeOverride = t0; applyTheme(); await sleep(200);
return JSON.stringify([dark, sizes, textRatio >= 4.5, chipRatio >= 4.5, sepOk, +textRatio.toFixed(2), +chipRatio.toFixed(2)]);
'@
T '08 Dark theme (computed styles, not a visual check): Properties parts have the body size; value and tag text contrast >= 4.5:1; toolbar separators visible and distinct from the toolbar' $rDark ($rDark -like '`["dark",`[true,true,true,true,true`],true,true,true,*')
T '08 Collapsed heading matches the body size; after live Settings changes (size 19, Georgia) every Properties part has the body''s size' $r ($r -match '^\[\[false,true\],\["19px","Georgia",\[true,true,true,true,true\]\]\]$')

# 09 keyboard: real Enter/Space key events on the focused heading; focus stays on it.
[void](J "const s = preview.querySelector('details.preview-props summary'); preview.querySelector('details.preview-props').open = false; await sleep(100); s.focus(); return document.activeElement === s")
$seq = @()
Key 'Enter' 'Enter' 13 "`r"
$seq += J "const d = preview.querySelector('details.preview-props'); return [d.open, d.querySelector('summary').getAttribute('aria-expanded'), document.activeElement === d.querySelector('summary'), getActive().propsOpen].join('/')"
Key ' ' 'Space' 32 ' '
$seq += J "const d = preview.querySelector('details.preview-props'); return [d.open, d.querySelector('summary').getAttribute('aria-expanded'), document.activeElement === d.querySelector('summary'), getActive().propsOpen].join('/')"
Key ' ' 'Space' 32 ' '
$seq += J "const d = preview.querySelector('details.preview-props'); return [d.open, document.activeElement === d.querySelector('summary'), getActive().dirty, getActive().content.includes('tags: [handbrake')].join('/')"
$r = $seq -join ' ; '
T '09 Real Enter / Space key events on the focused heading open, close, open; focus stays on it; aria-expanded and tab state follow; text untouched' $r ($r -eq 'true/true/true/true ; false/false/true/false ; true/true/false/true')
$r = J @'
const d = preview.querySelector('details.preview-props'); const chip = d.querySelector('.props-tag'); chip.focus(); const a = document.activeElement === chip;
d.open = false; await sleep(200); const s = d.querySelector('summary');
return JSON.stringify([a, document.activeElement === s, document.activeElement !== document.body]);
'@
T '09 Closed while a control inside had the focus (direct: open=false): the focus moves to the heading, not the page body' $r ($r -eq '[true,true,true]')
[void](J "preview.querySelector('details.preview-props').open = true; await sleep(100); return 1")

# ================= 04: tag chips search the Vault =================
$r = J @'
const box = preview.querySelector('details.preview-props'); box.open = true; await sleep(100);
const tags = [...box.querySelectorAll('.props-tag')].map(b => [b.tagName, b.type, b.textContent]);
const status = [...box.querySelectorAll('dd')].find(dd => dd.textContent === 'draft');
return JSON.stringify([tags, status && !status.querySelector('button')]);
'@
T '04 Tag values are buttons; other values (status) are not' $r ($r -eq '[[["BUTTON","button","handbrake"],["BUTTON","button","a b"],["BUTTON","button","x status:done"]],true]')
$r = J @'
vaultDisable(); await sleep(100); const d = getActive(); const before = d.content;
const ok = await vaultSearchTag('handbrake');
return JSON.stringify([ok, settings.navOpen, settings.navView, document.getElementById('vault-query').value, getActive() === d, d.content === before]);
'@
T '04 No Vault folder: the panel opens on the Vault (choose-a-folder state), nothing is searched or opened' $r ($r -eq '[false,true,"vault","",true,true]')
$r = J "setNav(true, 'vault'); vaultSetRoot(FX); await until(() => vault.state === 'ok'); setNav(false); return vault.state"
T '04 Setup: Vault on the disposable folder' $r ($r -eq 'ok')
$r = J @'
const d = getActive(); const before = d.content; const box = preview.querySelector('details.preview-props'); box.open = true;
const chip = [...box.querySelectorAll('.props-tag')].find(b => b.textContent === 'handbrake'); chip.focus(); chip.click();
await until(() => vault.search.active && !vault.search.running && vault.search.done);
const names = vault.search.hits.map(h => h.name).sort();
return JSON.stringify([settings.navOpen, settings.navView, document.getElementById('vault-query').value, names, getActive() === d, d.content === before, d.dirty, document.activeElement === chip]);
'@
T '04 Click: Vault shown, box holds tags:handbrake, search ran (saved Markdown properties), no file opened, focus stays' $r ($r -eq '[true,"vault","tags:handbrake",["ext.markdown","other.md","tagged.md"],true,true,false,true]')
$r = J @'
const box = preview.querySelector('details.preview-props'); const chip = [...box.querySelectorAll('.props-tag')].find(b => b.textContent === 'a b'); chip.focus(); window.__chip = chip; return document.activeElement === chip;
'@
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13; nativeVirtualKeyCode = 13 })
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'char'; key = 'Enter'; text = "`r"; windowsVirtualKeyCode = 13 })
[void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13; nativeVirtualKeyCode = 13 })
Start-Sleep -Milliseconds 800
$r = J "await until(() => vault.search.active && !vault.search.running && vault.search.done && vault.search.query === 'tags:`"a b`"'); return JSON.stringify([document.getElementById('vault-query').value, vault.search.hits.map(h => h.name).sort(), getActive().dirty, getActive().content.includes('tags: [handbrake')])"
T '04 Enter on a focused chip; a tag with a space is quoted (tags:"a b") and finds both notes; the note is unchanged' $r ($r -eq '["tags:\"a b\"",["spaced.md","tagged.md"],false,true]')
$r = J @'
const chip = [...preview.querySelectorAll('.props-tag')].find(b => b.textContent === 'x status:done'); chip.click();
await until(() => vault.search.active && !vault.search.running && vault.search.done && vault.search.query.startsWith('tags:"x'));
const r = await vaultClassify(document.getElementById('vault-query').value);
return JSON.stringify([document.getElementById('vault-query').value, r.kind, (r.filters || []).length, vault.search.hits.map(h => h.name).sort()]);
'@
T '04 No predicate injection: "x status:done" stays one quoted tags filter and does not match tags:x + status:done' $r ($r -eq '["tags:\"x status:done\"","props",1,["tagged.md"]]')
$r = J @'
const q = ['handbrake', 'a b', 'x"y', 'c:d', 'back\\slash', 'na\u0085me', '#t/n', 'x'.repeat(2000)].map(tagSearchQuery);
const kinds = []; for (const s of q.slice(0, 7)) { const r = await vaultClassify(s); kinds.push(r.kind + ':' + (r.filters || []).map(f => f[0] + '=' + f[1]).join('|')); }
return JSON.stringify([q.slice(0, 7), q[7], kinds]).split(String.fromCharCode(0x85)).join('<NEL>');
'@
T '04 Quoting checked against the Rust parser: one tags filter with the exact value each time; too long -> nothing' $r ($r -eq '[["tags:handbrake","tags:\"a b\"","tags:\"x\\\"y\"","tags:\"c:d\"","tags:\"back\\\\slash\"","tags:\"na<NEL>me\"","tags:#t/n"],"",["props:tags=handbrake","props:tags=a b","props:tags=x\"y","props:tags=c:d","props:tags=back\\slash","props:tags=na<NEL>me","props:tags=#t/n"]]')
$r = J @'
if (!settings.outline) changeSetting('outline', true); renderOutline(); await sleep(300);
const b = [...document.querySelectorAll('#props .props-tag')]; const ok = b.length === 3 && b.every(x => x.tagName === 'BUTTON');
b[0].click(); await until(() => vault.search.active && !vault.search.running && vault.search.done && vault.search.query === 'tags:handbrake');
return JSON.stringify([ok, settings.navView, document.getElementById('vault-query').value]);
'@
T '04 Outline Properties: tag chips are buttons too and search the Vault' $r ($r -eq '[true,"vault","tags:handbrake"]')
# Rapid switching with a dirty note: five chip clicks back to back (DOM clicks, no wait), then five
# 40 ms apart (overlapping running searches). The last tag wins: box, query and results match it; the
# unsaved note is untouched and still the active tab.
$r = J @'
const d = getActive(); const saved = d.content; const dirtyText = saved + '\nUnsaved line.\n';
editor.value = dirtyText; syncFromEditor(); await sleep(400);
const chip = (t) => [...preview.querySelectorAll('.props-tag')].find((b) => b.textContent === t);
const seq = ['handbrake', 'a b', 'x status:done', 'handbrake', 'a b'];
const runs = [];
for (const gap of [0, 40]) {
  for (const t of seq) { const c = chip(t); if (c) c.click(); if (gap) await sleep(gap); }
  await until(() => vault.search.active && !vault.search.running && vault.search.done && vault.search.query === 'tags:"a b"', 5000); await sleep(300);
  runs.push([document.getElementById('vault-query').value, vault.search.query, vault.search.running, vault.search.hits.map((h) => h.name).sort().join(','), getActive() === d, d.dirty, d.content === dirtyText, editor.value === dirtyText].join('|'));
}
editor.value = saved; syncFromEditor(); d.dirty = false; await sleep(300);
return JSON.stringify(runs);
'@
$one = 'tags:\"a b\"|tags:\"a b\"|false|spaced.md,tagged.md|true|true|true|true'
T '04 Rapid tag switching with a dirty note (back to back, and 40 ms apart): last tag wins in the box, query and results; unsaved text kept, same tab' $r ($r -eq "[`"$one`",`"$one`"]")

# ================= 02: inline title =================
$r = J @'
setNav(false); settings.inlineTitle = false; const d = getActive(); setLayoutMode('preview-only'); renderPreview(d); await sleep(300); const off = !preview.querySelector('.preview-inline-title');
changeSetting('inlineTitle', true); await sleep(300);
const t = preview.querySelector(':scope > .preview-inline-title'); const inp = t && t.querySelector('input');
const order = [...preview.children].slice(0, 2).map(e => e.className.split(' ')[0]);
const md = turndownService.turndown(preview.innerHTML);
const outline = [...document.querySelectorAll('#outline-list *')].some(e => e.textContent === 'tagged');
return JSON.stringify([off, !!inp && inp.value, order, md.includes('tagged') && !md.includes('Tagged'), d.dirty, outline, inp && inp.getAttribute('aria-label') ? true : false]);
'@
T '02 Inline title: off by default; on shows the file name (no .md) above Properties; not Markdown, not in Outline, no edit' $r ($r -eq '[true,"tagged",["preview-inline-title","preview-props"],false,false,false,true]')
$r = J @'
const d = getActive(); const ren = async (v) => { const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = v; inp.dispatchEvent(new Event('input')); inp.blur(); await sleep(700); return basename(d.path); };
window.__msgs = [];
const bad = await ren('a/b'); const coll = await ren('untagged'); const nmsgs = window.__msgs.length;
const ok = await ren('renamed note');
const inp = preview.querySelector('.preview-inline-title input');
const r = [bad, coll, nmsgs >= 2, ok, inp && inp.value, d.dirty];
const back = await ren('tagged'); r.push(back); return JSON.stringify(r);
'@
T '02 Rename: bad name and existing name refused (old name kept); a good name renames the file, keeps .md' $r ($r -eq '["tagged.md","tagged.md",true,"renamed note.md","renamed note",false,"tagged.md"]')
$r = Test-Path "$fx\renamed note.md"
$r2 = (Test-Path "$fx\tagged.md") -and (Test-Path "$fx\untagged.md")
T '02 On disk: renamed back, the other note untouched, no leftover' "$r $r2" ((-not $r) -and $r2)
# Correction pass: renaming the tab (saved file) updates the inline title, and back.
$r = J @'
const d = getActive(); const tab = async (v) => { const t = document.querySelector('#tabbar .tab.active .tab-title'); startTabRename(d, t); const inp = document.querySelector('#tabbar input.tab-rename'); inp.value = v; inp.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); await until(() => basename(d.path) === v, 3000); await sleep(200); return [basename(d.path), preview.querySelector('.preview-inline-title input').value]; };
const dirty0 = d.dirty; const c0 = d.content; const a = await tab('tab renamed.md'); const b = await tab('tagged.md'); return JSON.stringify([a, b, d.dirty && { dirty0, c0, c1: d.content, ed: editor.value }]);
'@
T '02 Tab rename of a saved file updates the inline title (and renaming back does too)' $r ($r -eq '[["tab renamed.md","tab renamed"],["tagged.md","tagged"],false]')
$r = J "const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('preview-only'); await sleep(300); const v = preview.querySelector('.preview-inline-title input').value; const r = [v, tabTitle(d)]; await closeNoSave(d); return JSON.stringify(r)"
T '02 Unsaved tab: the inline title is its tab name' $r ($r -match '^\["(.+)","\1"\]$')

# Rename with unsaved text: the text stays (still dirty, undo works), the file's bytes are not written,
# the Vault list and the saved session follow the new name.
$r = J @'
const d = docs.find(x => x.path && basename(x.path) === 'tagged.md'); setActiveTab(d.id); await sleep(200); setLayoutMode('split-ep'); await sleep(300);
const v0 = d.content; editor.focus(); editor.setSelectionRange(v0.length, v0.length); editorInsertText('DIRTY'); await sleep(150); if (d.content !== editor.value) syncFromEditor();
const dirty0 = d.dirty;
const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = 'dirty rename'; inp.dispatchEvent(new Event('input')); inp.blur();
await until(() => basename(d.path) === 'dirty rename.md');
const names = () => ((vault.root && vault.root.children) || []).map(k => vault.nodes.get(k)).filter(Boolean).map(n => n.name);
await until(() => names().includes('dirty rename.md')); const vn = names();
await saveSessionNow();
const tabOk = document.querySelector('#tabbar .tab.active').textContent.includes('dirty rename');
editor.focus(); runToolbarCommand('undo'); await sleep(200); if (d.content !== editor.value) syncFromEditor(); const undone = d.content === v0;
editor.focus(); runToolbarCommand('redo'); await sleep(200); if (d.content !== editor.value) syncFromEditor();
return JSON.stringify([dirty0, basename(d.path), d.dirty, vn.includes('dirty rename.md'), vn.includes('tagged.md'), tabOk, undone, d.content === v0 + 'DIRTY']);
'@
T '02 Rename with unsaved text: renamed, still dirty, Vault list shows the new name only, tab updated, undo/redo still work' $r ($r -eq '[true,"dirty rename.md",true,true,false,true,true,true]')
$disk = [IO.File]::ReadAllBytes("$fx\dirty rename.md"); $want = $utf8.GetBytes($taggedText)
$same = ($disk.Length -eq $want.Length) -and (-not (Compare-Object $disk $want -SyncWindow 0))
$sess = Get-Content -Raw -LiteralPath "$sp\appdata\session.json" -ErrorAction SilentlyContinue
$sessOk = [bool]$sess -and $sess.Contains('dirty rename.md') -and -not $sess.Contains('pack6-' + $stamp + '\\tagged.md')
T '02 On disk the renamed file has the original bytes (unsaved text not written); the saved session has the new path, not the old' "$same $sessOk" ($same -and $sessOk)
$r = J @'
const d = docs.find(x => x.path && basename(x.path) === 'dirty rename.md');
const ren = async (v) => { const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = v; inp.dispatchEvent(new Event('input')); inp.blur(); await sleep(700); return basename(d.path); };
const caseOnly = await ren('Dirty Rename');
const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = 'cancelled name'; inp.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })); await sleep(500);
return JSON.stringify([caseOnly, basename(d.path), preview.querySelector('.preview-inline-title input').value, d.dirty]);
'@
T '02 Case-only rename works; Escape cancels (old name back, nothing renamed); still dirty' $r ($r -eq '["Dirty Rename.md","Dirty Rename.md","Dirty Rename",true]')
$names = @(Get-ChildItem -LiteralPath $fx -Filter '*.md' | ForEach-Object Name)
T '02 On disk: exactly "Dirty Rename.md" (case changed), no "cancelled name.md"' ($names -join ',') (($names -ccontains 'Dirty Rename.md') -and -not ($names -contains 'cancelled name.md') -and -not ($names -ccontains 'dirty rename.md'))
$r = J "const d = docs.find(x => x.path && basename(x.path) === 'Dirty Rename.md'); const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = 'tagged'; inp.dispatchEvent(new Event('input')); inp.blur(); await until(() => basename(d.path) === 'tagged.md'); const r = basename(d.path); await closeNoSave(d); return r"
T '02 Renamed back to tagged.md and closed without saving' $r ($r -eq 'tagged.md')
[void](J "for (const n of ['gone.md', 'src2.md', 'vanish.md']) await open(n); return 1")
Remove-Item -LiteralPath "$fx\gone.md", "$fx\vanish.md" -Force
$r = J @'
window.__msgs = [];
const ren = async (d, v) => { setActiveTab(d.id); await sleep(150); setLayoutMode('preview-only'); await sleep(300); const inp = preview.querySelector('.preview-inline-title input'); inp.focus(); inp.value = v; inp.dispatchEvent(new Event('input')); inp.blur(); await sleep(700); return basename(d.path); };
const find = (n) => docs.find(x => x.path && basename(x.path) === n);
const s = find('src2.md'), v = find('vanish.md');
const a = await ren(s, 'gone'); const m1 = window.__msgs.slice(-1)[0] || '';
const b = await ren(v, 'vanished'); const m2 = window.__msgs.slice(-1)[0] || '';
const g = docs.filter(x => x.path && basename(x.path) === 'gone.md').length;
for (const x of [s, v, find('gone.md')]) if (x) await closeNoSave(x);
return JSON.stringify([a, /already open/.test(m1), b, /no longer exists/.test(m2), g]);
'@
T '02 Destination open in another tab (deleted on disk) refused; source deleted/renamed outside the app refused; tabs keep their paths' $r ($r -eq '["src2.md",true,"vanish.md",true,1]')
$r = "$(Test-Path "$fx\src2.md") $(Test-Path "$fx\gone.md") $(Test-Path "$fx\vanished.md")"
T '02 On disk: src2.md still there, nothing created as gone.md or vanished.md' $r ($r -eq 'True False False')
[void](J "changeSetting('inlineTitle', false); return 1")

# ================= 05: code blocks =================
$r = J @'
const d = await open('code.md'); setLayoutMode('preview-only'); await sleep(400);
const pre = preview.querySelector('pre'); const code = pre.querySelector('code'); const cs = getComputedStyle(code), ps = getComputedStyle(pre);
const r = [cs.whiteSpace, pre.scrollWidth <= pre.clientWidth + 1, code.textContent.includes('\n    indented();'), parseFloat(cs.lineHeight) / parseFloat(cs.fontSize) <= 1.6];
await closeNoSave(d); return JSON.stringify(r);
'@
T '05 Code blocks wrap (no sideways scroll), keep indentation and newlines, compact line height' $r ($r -eq '["pre-wrap",true,true,true]')
# Copy: a real mouse click on the block's Copy button; the clipboard must hold the code exactly
# (the user's clipboard text is saved first and put back afterwards).
[void](J "window.__clipKeep = await clipboard.readText().catch(() => ''); const d = await open('code.md'); setLayoutMode('preview-only'); await sleep(400); await clipboard.writeText('-'); return 1")
[void](ClickSel '#preview pre .code-copy-btn')
$r = J @'
await until(async () => (await clipboard.readText()) !== '-', 2000); const got = await clipboard.readText(); const d = getActive();
const want = d.content.split('```js\n')[1].split('```')[0];
const r = [got === want, got.length, want.length, preview.querySelector('pre .code-copy-btn').classList.contains('copied')]; await closeNoSave(d); return JSON.stringify(r);
'@
T '05 Copy (real click): the clipboard holds the code exactly (long wrapped line, indentation, final newline); button shows Copied' $r ($r -match '^\[true,(\d+),\1,true\]$')
[void](J "const d = await open('code2.md'); setLayoutMode('preview-only'); await sleep(400); await clipboard.writeText('-'); return 1")
[void](ClickSel '#preview pre .code-copy-btn')
$r = J @'
await until(async () => (await clipboard.readText()) !== '-', 2000); const got = await clipboard.readText(); const d = getActive();
const want = d.content.split('```html\n')[1].split('```')[0];
const r = [got === want, JSON.stringify(got)]; await closeNoSave(d); await clipboard.writeText(window.__clipKeep || ''); return JSON.stringify(r);
'@
T '05 Copy keeps HTML-looking text, &amp;, a tab, trailing spaces and a blank line exactly; clipboard put back' $r ($r -like '`[true,*')

# ================= 06: active tab visible =================
$r = J @'
const made = []; for (let i = 0; i < 25; i++) { const d = newUntitledDoc(); d.customTitle = 'Long tab name number ' + i; addDocAndActivate(d); made.push(d); }
await sleep(400); const strip = document.getElementById('tabbar'); const el = strip.querySelector('.tab.active'); const s = strip.getBoundingClientRect(), t = el.getBoundingClientRect();
const lastIn = t.right <= s.right + 1 && t.left >= s.left - 1;
setActiveTab(made[0].id); await sleep(300); const t0 = strip.querySelector('.tab.active').getBoundingClientRect(); const firstIn = t0.left >= s.left - 1 && t0.right <= s.right + 1;
for (const d of made) await closeNoSave(d);
return JSON.stringify([lastIn, firstIn]);
'@
T '06 With many tabs the active one (last added, then the first) is fully inside the tab strip' $r ($r -eq '[true,true]')
# Narrow windows and display scaling, emulated through DevTools (Emulation.setDeviceMetricsOverride:
# CSS width + device pixel ratio). Not a real Windows display-scale change.
[void](J @'
window.__made = []; for (let i = 0; i < 25; i++) { const d = newUntitledDoc(); d.customTitle = 'Overflow tab with a long name ' + i; addDocAndActivate(d); window.__made.push(d); }
window.__vis = async (d) => {
  if (d) { setActiveTab(d.id); await sleep(250); }
  const strip = document.getElementById('tabbar'); const el = strip.querySelector('.tab.active'); const s = strip.getBoundingClientRect(), t = el.getBoundingClientRect();
  const c = el.querySelector('.tab-close'); const cr = c.getBoundingClientRect(); const hit = document.elementFromPoint(cr.left + cr.width / 2, cr.top + cr.height / 2);
  return t.left >= s.left - 1 && t.right <= s.right + 1 && t.right <= innerWidth + 1 && cr.width > 0 && !!hit && (hit === c || c.contains(hit));
};
return 1;
'@)
$rows = @()
foreach ($dsf in 1, 1.25, 1.5) {
    foreach ($w in 420, 760) {
        [void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = 700; deviceScaleFactor = $dsf; mobile = $false })
        Start-Sleep -Milliseconds 400
        $rows += "$w@$dsf=" + (J "const m = window.__made; return [await window.__vis(m[24]), await window.__vis(m[0]), await window.__vis(m[12])].join('/')")
    }
}
$r = $rows -join ' '
T '06 Width 420/760 at scale 1, 1.25, 1.5 (emulated): last, first and middle tab fully in the strip, close button hit-testable' $r ($r -notmatch 'false' -and ($rows.Count -eq 6))
[void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 420; height = 700; deviceScaleFactor = 1.25; mobile = $false })
Start-Sleep -Milliseconds 400
$r = J "const m = window.__made; setActiveTab(m[20].id); await sleep(300); const c = document.querySelector('#tabbar .tab.active .tab-close').getBoundingClientRect(); window.__n = docs.length; return JSON.stringify([c.left + c.width / 2, c.top + c.height / 2])"
$xy = $r | ConvertFrom-Json
ClickXY $xy[0] $xy[1]
$r = J @'
const m = window.__made; const closed = !docs.includes(m[20]) && docs.length === window.__n - 1; const a = await window.__vis();
const d = getActive(); d.customTitle = 'A renamed tab with a much much longer name than before ' + 'x'.repeat(40); renderTabs(); await sleep(300); const b = await window.__vis();
return JSON.stringify([closed, a, b]);
'@
T '06 At 420 px / 1.25: a real click on the active tab''s close button closes it; the next active tab and a renamed (longer) tab stay fully visible' $r ($r -eq '[true,true,true]')
$rows = @()
foreach ($w in 1100, 420) {
    [void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = 700; deviceScaleFactor = 1.25; mobile = $false })
    Start-Sleep -Milliseconds 500
    $rows += J "return String(await window.__vis())"
}
[void](Cdp 'Emulation.clearDeviceMetricsOverride' @{})
Start-Sleep -Milliseconds 300
$r = $rows -join ','
T '06 After the window widens and narrows again the active tab is still fully visible' $r ($r -eq 'true,true')
[void](J "for (const d of window.__made) if (docs.includes(d)) await closeNoSave(d); return 1")

# ================= 07: Insert Hyperlink =================
$r = J @'
const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(200); editor.focus();
openHyperlinkDialog(); await sleep(150); document.getElementById('hyperlink-text').value = 'Google'; document.getElementById('hyperlink-url').value = 'https://www.google.com';
submitHyperlinkDialog(); await sleep(250); const a = d.content;
editor.focus(); runToolbarCommand('undo'); await sleep(200); syncFromEditor(); const b = d.content;
openHyperlinkDialog(); await sleep(150); document.getElementById('hyperlink-text').value = 'x'; document.getElementById('hyperlink-url').value = 'javascript:alert(1)'; submitHyperlinkDialog(); await sleep(200);
const bad = d.content; const msg = document.getElementById('hyperlink-msg').textContent; closeHyperlinkDialog(false);
await closeNoSave(d); return JSON.stringify([a, b, bad, msg !== '']);
'@
T '07 Insert Hyperlink: [Google](https://www.google.com), one undo removes it, javascript: refused without a change' $r ($r -eq '["[Google](https://www.google.com)","","",true]')
# Direct calls into the dialog (openHyperlinkDialog / submitHyperlinkDialog) on a fresh Edit tab.
# H(text, s, e, label|null, url) -> [open result, submit result, content after, dirty after].
[void](J @'
window.__H = async (text, s, e, label, url, between) => {
  const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(120);
  editor.value = text; syncFromEditor(); d.dirty = false; editor.focus(); editor.setSelectionRange(s, e);
  const o = openHyperlinkDialog(); let res = null;
  if (o === 'opened') {
    if (label !== null) document.getElementById('hyperlink-text').value = label;
    document.getElementById('hyperlink-url').value = url;
    if (between) await between(d);
    res = submitHyperlinkDialog(); await sleep(120); closeHyperlinkDialog(false);
  }
  const out = [o, res, d.content, !!d.dirty]; await closeNoSave(d); return out;
};
window.__at = (t, sub, off) => { const i = t.indexOf(sub); return off === undefined ? [i, i + sub.length] : [i + off, i + off]; };
return 1;
'@)
$r = J @'
const cases = [
  ['Use `[a](https://x.com)` here', '[a]', 1],
  ['Use `word` here', 'word'],
  ['```\n[a](https://x.com)\n```\n', '[a]', 1],
  ['```\nplain\n```\n', 'plain'],
  ['    [a](https://x.com)\n', '[a]', 1],
  ['---\ntitle: x\n---\nBody\n', 'x'],
  ['<div>\n[a](https://x.com)\n</div>\n', '[a]', 1],
];
const out = [];
for (const [t, sub, off] of cases) { const [s, e] = window.__at(t, sub, off); const r = await window.__H(t, s, e, 'L', 'https://www.google.com'); out.push(r[0] + '/' + r[1] + '/' + (r[2] === t) + '/' + r[3]); }
return out.join(' ');
'@
T '07 Refused in a code span (link and word), fenced and indented code, front matter and an HTML block; text unchanged, not dirty' $r ($r -eq (@('refused/null/true/false') * 7 -join ' '))
$r = J @'
const url = 'https://en.wikipedia.org/wiki/Foo_(bar)';
const a = await window.__H('Foo', 0, 3, null, url);
const href = hyperlinkRender(a[2]).body.querySelector('a')?.getAttribute('href');
const b = await window.__H('', 0, 0, 'a [b] c\\d', 'https://www.google.com');
return JSON.stringify([a[1], a[2] === '[Foo](https://en.wikipedia.org/wiki/Foo_\\(bar\\))', href === url, b[1], b[2] === '[a \\[b\\] c\\\\d](https://www.google.com)', hyperlinkRender(b[2]).body.textContent.trim()]);
'@
T '07 URL parentheses escaped and the rendered href is the exact URL; [ ] and \ in the text escaped and shown as typed' $r ($r -eq '["inserted",true,true,"inserted",true,"a [b] c\\d"]')
$r = J @'
const t = '[Old](https://old.example "Tip") x';
const a = await window.__H(t, 2, 2, null, 'https://new.example');
const b = await window.__H(t, 2, 2, null, 'https://old.example');
return JSON.stringify([a[1], a[2], b[1], b[2] === t, b[3]]);
'@
T '07 Editing an existing link keeps its title; an unchanged edit writes nothing and leaves the tab clean' $r ($r -eq '["changed","[Old](https://new.example \"Tip\") x","unchanged",true,false]')
$r = J @'
const bad = ['JavaScript:alert(1)', 'jAvAsCrIpT:alert(1)', 'vbscript:msgbox(1)', 'data:text/html,x', 'https://exa\u0007mple.com', 'https://exa\u200Bmple.com', '', '   ', 'file:///C:/x', 'www', 'https://'];
const out = []; for (const u of bad) { const r = await window.__H('', 0, 0, 'x', u); out.push(r[1] + '/' + (r[2] === '') + '/' + r[3]); }
return out.join(' ');
'@
T '07 Bad addresses (javascript any case, vbscript, data, control and zero-width characters, empty, file, no host) refused; nothing written' $r ($r -eq (@('invalid/true/false') * 11 -join ' '))
$r = J @'
const st = await window.__H('', 0, 0, 'Google', 'https://www.google.com', async (d) => { editor.value = 'changed meanwhile'; syncFromEditor(); });
const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(120); editor.focus();
openHyperlinkDialog(); document.getElementById('hyperlink-text').value = 'Google'; document.getElementById('hyperlink-url').value = 'https://www.google.com'; submitHyperlinkDialog(); await sleep(150);
const a = d.content; editor.focus(); runToolbarCommand('undo'); await sleep(150); syncFromEditor(); const u = d.content;
runToolbarCommand('redo'); await sleep(150); syncFromEditor(); const re = d.content;
openHyperlinkDialog(); document.getElementById('hyperlink-text').value = 'Bing'; document.getElementById('hyperlink-url').value = 'https://www.bing.com';
document.getElementById('hyperlink-cancel').click(); await sleep(120); const hidden = document.getElementById('hyperlink-dlg').classList.contains('hidden');
const c = d.content; await closeNoSave(d);
return JSON.stringify([st[1], st[2], a, u, re, hidden, c === a]);
'@
T '07 Text changed while the dialog was open: failed, nothing written; undo then redo; Cancel closes without a change' $r ($r -eq '["failed","changed meanwhile","[Google](https://www.google.com)","","[Google](https://www.google.com)",true,true]')

# Real UI input (DevTools mouse and key events): toolbar button, typing, Tab, Enter; then Escape.
[void](J "setToolbarVisible(true); const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(200); editor.focus(); window.__hd = d; return 1")
[void](ClickSel '.toolbar [data-cmd=hyperlink]')
$open1 = J "return JSON.stringify([!document.getElementById('hyperlink-dlg').classList.contains('hidden'), document.activeElement && document.activeElement.id])"
TypeText 'Google'
Key 'Tab' 'Tab' 9
TypeText 'https://www.google.com'
Key 'Enter' 'Enter' 13
$r = J "await sleep(150); return JSON.stringify([window.__hd.content, document.getElementById('hyperlink-dlg').classList.contains('hidden')])"
T '07 Real clicks and keys: toolbar button, type Google, Tab, type the URL, Enter -> exactly [Google](https://www.google.com)' "$open1 $r" ($open1 -eq '[true,"hyperlink-text"]' -and $r -eq '["[Google](https://www.google.com)",true]')
[void](ClickSel '.toolbar [data-cmd=hyperlink]')
TypeText 'nope'
Key 'Escape' 'Escape' 27
$r = J "await sleep(100); const d = window.__hd; const r = [d.content, document.getElementById('hyperlink-dlg').classList.contains('hidden'), lastFocused]; await closeNoSave(d); return JSON.stringify(r)"
T '07 Real Escape key closes the dialog with no change and returns to the editor' $r ($r -eq '["[Google](https://www.google.com)",true,"editor"]')

# In Preview: select rendered text, then the same dialog; the source edit is checked before success.
$cm = IsCM
[void](J @'
window.__P = async (text, pick, act) => {
  const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(100);
  editor.value = text; syncFromEditor(); d.dirty = false; setLayoutMode('preview-only'); await sleep(450); preview.focus();
  // pick: the text to select, or [text, n] for its n-th occurrence (from 0) in the preview.
  const [pk, nth] = Array.isArray(pick) ? pick : [pick, 0];
  const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); let n, node = null, i = -1, seen = 0;
  outer: while ((n = w.nextNode())) { let j = -1; while ((j = n.data.indexOf(pk, j + 1)) >= 0) { if (seen++ === nth) { node = n; i = j; break outer; } } }
  pick = pk;
  const sel = window.getSelection(); sel.removeAllRanges(); const r = document.createRange();
  if (node) { r.setStart(node, i); r.setEnd(node, i + pick.length); sel.addRange(r); }
  const out = await act(d); const res = [...out, d.content, !!preview.querySelector('a[href="https://www.google.com"]')];
  await closeNoSave(d); return res;
};
// The toolbar's Undo, then Redo (DOM clicks on the real buttons), in Edit; returns the source after each.
window.__H = async (d) => {
  setLayoutMode('edit-only'); await sleep(150); editor.focus();
  document.querySelector('.toolbar [data-cmd=undo]').click(); await sleep(120); syncFromEditor(); const u = d.content;
  document.querySelector('.toolbar [data-cmd=redo]').click(); await sleep(120); syncFromEditor(); return [u, d.content];
};
window.__go = (label, url) => { if (label !== null) document.getElementById('hyperlink-text').value = label; document.getElementById('hyperlink-url').value = url; const r = submitHyperlinkDialog(); closeHyperlinkDialog(false); return r; };
return 1;
'@)
$r = J @'
const a = await window.__P('Intro text here', 'text', async () => { const o = openHyperlinkDialog(); const l = document.getElementById('hyperlink-text').value; const s = window.__go(null, 'https://www.google.com'); await sleep(250); return [o, l, s]; });
return JSON.stringify(a);
'@
T '07 Preview: select "text", Insert -> source is exactly Intro [text](https://www.google.com) here' $r ($r -eq '["opened","text","inserted","Intro [text](https://www.google.com) here",true]')
$r = J @'
const g = await window.__P('Intro text here', 'text', async () => { preview.dataset.guard = '1'; const o = openHyperlinkDialog(); delete preview.dataset.guard; return [o]; });
const s = await window.__P('Intro text here', 'text', async (d) => { const o = openHyperlinkDialog(); renderPreview(d); await sleep(200); return [o, window.__go(null, 'https://www.google.com')]; });
// Fault injection in the block writer (pbSync): it drops the edit (''), or writes a wrong source.
const keep = window.pbSync;
// After the refusal: the tab is still clean, then Undo and Redo. Undo can only reach the test's own
// setup step ('' -> the text); the refused link must never come back.
const fault = async (fake) => window.__P('Intro text here', 'text', async (d) => { window.pbSync = fake; let o, r; try { o = openHyperlinkDialog(); r = window.__go(null, 'https://www.google.com'); await sleep(250); } finally { window.pbSync = keep; } const clean = !d.dirty; const shown = !!preview.querySelector('a'); return [o, r, clean, shown, ...(await window.__H(d))]; });
const f1 = await fault(() => '');
const f2 = await fault((d) => d.content.replace('text', '[text](https://other.example)'));
return JSON.stringify([g, s, f1, f2, window.pbSync === keep]);
'@
$h = if ($cm) { '"","Intro text here"' } else { '"Intro text here","Intro text here"' }
T "07 Preview: guarded preview refused; re-rendered while open (stale map) failed; block writer drops the edit or writes a wrong link (injected) -> failed, source unchanged, tab still clean, no link shown; then Undo/Redo never bring the refused link back (engine: $(if ($cm) {'CodeMirror'} else {'textarea'}))" $r ($r -eq "[[`"refused`",`"Intro text here`",false],[`"opened`",`"failed`",`"Intro text here`",false],[`"opened`",`"failed`",true,false,$h,`"Intro text here`",false],[`"opened`",`"failed`",true,false,$h,`"Intro text here`",false],true]")
# Several blocks and front matter: only the selected occurrence changes, every other byte stays; one undo step.
$r = J @'
const base = '---\ntitle: x\n---\n\nAlpha [one](https://a.example) text\n\nIntro text and text here\n\nOmega text end\n';
const want = base.replace('text and text here', 'text and [text](https://www.google.com) here');
// Undo/Redo with the toolbar buttons while the preview (where the edit was made) has the focus.
const HP = async (d) => { preview.focus(); document.querySelector('.toolbar [data-cmd=undo]').click(); await sleep(200); const u = d.content; preview.focus(); document.querySelector('.toolbar [data-cmd=redo]').click(); await sleep(200); return [u, d.content]; };
const one = (route) => window.__P(base, ['text', 2], async (d) => { const o = openHyperlinkDialog(); const s = window.__go(null, 'https://www.google.com'); await sleep(250); const exact = d.content === want; const dirty = d.dirty; const [u, rd] = route === 'edit' ? await window.__H(d) : await HP(d); return [o, s, exact, dirty, u === base ? 'base' : u === want ? 'link' : 'other', rd === want ? 'link' : rd === base ? 'base' : 'other']; });
const a = await one('preview'); const b = await one('edit');
return JSON.stringify([a.slice(0, 6), b.slice(4, 6)]);
'@
# CodeMirror: one Undo gives the original from the Preview or from Edit (one shared history).
# textarea (fallback engine): the preview edit is in the preview's own undo history, so Undo in the Preview
# gives the original and Redo the link; Undo in the Edit textarea does not reach it (a no-op, link kept).
$h = if ($cm) { '"base","link"' } else { '"link","link"' }
T "07 Preview: 2nd 'text' of the 2nd paragraph (front matter, 3 blocks) -> source is the original with only that span replaced; dirty; one Undo in the Preview gives the original byte-for-byte, Redo the link; Undo from Edit: $(if ($cm) {'same'} else {'no-op (textarea)'}) (engine: $(if ($cm) {'CodeMirror'} else {'textarea'}))" $r ($r -eq "[[`"opened`",`"inserted`",true,true,`"base`",`"link`"],[$h]]")
# Wrong writes the check must refuse (injected block writer output): another occurrence in the same
# block, another block, an unrelated byte changed as well, the front matter changed, the link text changed.
$r = J @'
const base = '---\ntitle: x\n---\n\nAlpha [one](https://a.example) text\n\nIntro text and text here\n\nOmega text end\n';
const want = base.replace('text and text here', 'text and [text](https://www.google.com) here');
const keep = window.pbSync;
const bad = [
  () => base.replace('Intro text', 'Intro [text](https://www.google.com)'),
  () => base.replace('Omega text', 'Omega [text](https://www.google.com)'),
  () => want.replace('Omega', 'omega'),
  () => want.replace('title: x', 'title: y'),
  () => want.replace('[text](https://www.google.com)', '[texts](https://www.google.com)'),
  () => want.replace('Alpha [one](https://a.example)', 'Alpha one'),
];
const out = [];
for (const fake of bad) {
  const res = await window.__P(base, ['text', 2], async (d) => { window.pbSync = fake; let r; try { openHyperlinkDialog(); r = window.__go(null, 'https://www.google.com'); await sleep(250); } finally { window.pbSync = keep; } const same = d.content === base; const clean = !d.dirty;
    // Undo then Redo in the Preview (where the refused edit was typed), then in Edit.
    const seen = []; for (const c of ['undo', 'redo']) { preview.focus(); document.querySelector('.toolbar [data-cmd=' + c + ']').click(); await sleep(200); seen.push(d.content + (preview.querySelector('a[href*="google"]') ? 'LINK-SHOWN' : '')); }
    const pv = seen.every((t) => t === '' || t === base);
    const [u, rd] = await window.__H(d); return [r, same, clean, pv && (u === '' || u === base), rd === base, !(seen.join('') + u + rd).includes('google')]; });
  out.push(res.slice(0, 6).join('/'));
}
return JSON.stringify(out);
'@
$one = '"failed/true/true/true/true/true"'
T '07 Preview: injected wrong writes (other occurrence, other block, extra byte, front matter, link text, other link removed) -> all refused; source byte-identical, tab clean; Undo/Redo (toolbar, in the Preview then in Edit) never bring the refused link back' $r ($r -eq "[$one,$one,$one,$one,$one,$one]")
$r = J @'
const a = await window.__P('See [Old](https://old.example) now', 'Old', async () => { const o = openHyperlinkDialog(); const t = document.getElementById('hyperlink-go').textContent; const s = window.__go(null, 'https://new.example'); await sleep(250); return [o, t, s]; });
return JSON.stringify(a);
'@
T '07 Preview: caret in an existing link -> Change; the source link gets the new address' $r ($r -eq '["opened","Change","changed","See [Old](https://new.example) now",false]')

# ================= 01: Advanced Find toggles =================
$r = J @'
const d = newUntitledDoc(); addDocAndActivate(d); await sleep(150); const st = () => advancedActive();
const seq = []; for (let i = 0; i < 4; i++) { toggleAdvancedFromToolbar(); await sleep(250); seq.push(st()); }
closeFindBar(); await closeNoSave(d); return JSON.stringify(seq);
'@
T '01 Advanced Find opens and closes on successive clicks' $r ($r -eq '[true,false,true,false]')
# The real toolbar button, clicked with DevTools mouse events. State: advancedActive / find bar open / aria-pressed.
[void](J "setToolbarVisible(true); closeFindBar(); const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(100); editor.value = 'alpha beta alpha'; syncFromEditor(); editor.focus(); await sleep(150); window.__fa = d; return 1")
$stJs = "await sleep(120); const b = document.querySelector('.toolbar [data-cmd=find-advanced]'); return [advancedActive(), !findBar.classList.contains('hidden'), b.getAttribute('aria-pressed')].join('/')"
function AdvClick { [void](ClickSel '.toolbar [data-cmd=find-advanced]'); return (J $stJs) }
$on = 'true/true/true'; $off = 'false/false/false'
$seq = @(); for ($i = 0; $i -lt 6; $i++) { $seq += AdvClick }
$r = $seq -join ' '
T '01 Real clicks on the Advanced Find toolbar button x6: open, close, open, close, open, close (aria-pressed follows)' $r ($r -eq (@($on, $off) * 3 -join ' '))
[void](ClickSel '.toolbar [data-cmd=find-replace]')
$a = J $stJs; $b = AdvClick; $c = AdvClick
[void](J "closeFindBar(); return 1")
$r = "$a | $b | $c"
T '01 Regular Find open, then the Advanced button opens Advanced, then closes only Advanced (the find bar stays, as it was)' $r ($r -eq 'false/true/false | true/true/true | false/true/false')
$a = AdvClick
Key 'Escape' 'Escape' 27
$b = J $stJs; $c = AdvClick; $d = AdvClick
$r = "$a | $b | $c | $d"
T '01 Real Escape key closes Advanced Find; the next two clicks still open and close it' $r ($r -eq "$on | $off | $on | $off")
$a = AdvClick
[void](ClickSel '#adv-close')
$b = J $stJs; $c = AdvClick; $d = AdvClick
[void](J "closeFindBar(); return 1")
$r = "$a | $b | $c | $d"
T '01 Advanced pane close button (real click): Advanced closes; the next click opens it again, the one after closes it' $r ($a -eq $on -and $b -like 'false/*' -and $c -eq $on -and $d -like 'false/*/false')
# Native accelerator: Ctrl+Shift+F as OS-injected keystrokes (SendInput to the foreground window, not a
# physical keyboard), from the editor and from the preview. It opens Advanced Find; the toolbar button
# then closes it; the shortcut opens it again; nothing is typed into the note.
if (Focus-App) {
    $edJs = "setLayoutMode('edit-only'); await sleep(150); editor.focus(); return document.activeElement === editor || editor.hasFocus?.() || true"
    [void](J "closeFindBar(); return 1"); [void](J $edJs)
    $before = J "return getActive().content"
    Send-Combo 'CTRL+SHIFT+F'; $k1 = J $stJs
    $k2 = AdvClick
    [void](J $edJs); Send-Combo 'CTRL+SHIFT+F'; $k3 = J $stJs
    Send-Combo 'CTRL+SHIFT+F'; $k4 = J $stJs
    [void](J "closeFindBar(); setLayoutMode('preview-only'); await sleep(300); preview.focus(); return 1")
    Send-Combo 'CTRL+SHIFT+F'; $k5 = J $stJs
    $after = J "closeFindBar(); setLayoutMode('edit-only'); await sleep(150); return getActive().content"
    $r = "editor:$k1 click:$k2 again:$k3 2nd-press:$k4 preview:$k5 text-same=$($before -ceq $after)"
    T '01 Ctrl+Shift+F (OS-injected SendInput, foreground window): opens Advanced from the editor and from the preview; the toolbar button then closes what it opened; shortcut reopens; a 2nd press keeps it open; nothing typed' $r ($k1 -eq $on -and $k2 -eq $off -and $k3 -eq $on -and $k4 -eq $on -and $k5 -eq $on -and $before -ceq $after)
} else {
    Write-Host 'NOT RUN: 01 Ctrl+Shift+F via SendInput (the app window could not be brought to the foreground)'
}
# Across tabs: every click flips the state that is on screen.
$a = AdvClick
$b0 = J ("const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(150); editor.focus(); window.__fb = d; " + $stJs.Substring($stJs.IndexOf('const b')))
$b1 = AdvClick; $b2 = AdvClick
$a0 = J ("setActiveTab(window.__fa.id); await sleep(150); " + $stJs.Substring($stJs.IndexOf('const b')))
$a1 = AdvClick
$flip = { param($x, $y) ($x.Split('/')[0] -ne $y.Split('/')[0]) -and ($y.Split('/')[0] -eq $y.Split('/')[2]) }
$r = "A:$a B:$b0>$b1>$b2 A:$a0>$a1"
T '01 Switching tabs with Advanced open: on each tab every real click flips what is shown (and aria-pressed matches)' $r ($a -eq $on -and (& $flip $b0 $b1) -and (& $flip $b1 $b2) -and (& $flip $a0 $a1))
[void](J "closeFindBar(); for (const d of [window.__fb, window.__fa]) if (docs.includes(d)) await closeNoSave(d); return 1")

# ================= 10: {{date}} in Insert Properties =================
$r = J @'
const keepT = settings.propertiesTemplate, keepV = settings.propertiesTemplateValues;
settings.propertiesTemplate = ['created', 'note', 'tags']; settings.propertiesTemplateValues = [['created', '{{date}}'], ['note', 'on <% tp.date.now("YYYY-MM-DD") %> not {{ date }}'], ['tags', 'daily']];
const n = new Date(); const iso = n.getFullYear() + '-' + String(n.getMonth() + 1).padStart(2, '0') + '-' + String(n.getDate()).padStart(2, '0');
const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); editor.value = 'Body'; syncFromEditor(); await sleep(100);
const res = insertProperties(); await sleep(150); const t = d.content;
const want = '---\ncreated: "' + iso + '"\nnote: "on ' + iso + ' not {{ date }}"\ntags: ["daily"]\n---\n\nBody';
editor.focus(); runToolbarCommand('undo'); await sleep(200); syncFromEditor(); const undone = d.content;
settings.propertiesTemplate = keepT; settings.propertiesTemplateValues = keepV; await closeNoSave(d);
return JSON.stringify([res, t === want, undone, t]);
'@
T '10 Only {{date}} and the exact tp.date.now form become the local date; one undo; other text literal' $r ($r -like '`["inserted",true,"Body",*')
# Byte oracles: a saved file with BOM + CRLF and one with plain LF. Disk unchanged before Save; after
# Save exactly the front matter (in the file's own line ending) + the original body bytes.
$iso = (Get-Date).ToString('yyyy-MM-dd')
foreach ($case in @(@{ f = 'date-crlf-bom.md'; nl = "`r`n"; bom = $true; body = $dateBodyCrlf }, @{ f = 'date-lf.md'; nl = "`n"; bom = $false; body = $dateBodyLf })) {
    $p = "$fx\$($case.f)"
    $orig = [IO.File]::ReadAllBytes($p)
    $r = J @"
const keepT = settings.propertiesTemplate, keepV = settings.propertiesTemplateValues;
settings.propertiesTemplate = ['created']; settings.propertiesTemplateValues = [['created', '{{date}}']];
const d = await open('$($case.f)'); setLayoutMode('edit-only'); await sleep(150);
const res = insertProperties(); await sleep(200); settings.propertiesTemplate = keepT; settings.propertiesTemplateValues = keepV; window.__dd = d;
return JSON.stringify([res, d.dirty]);
"@
    $before = [IO.File]::ReadAllBytes($p)
    $sameBefore = [Convert]::ToBase64String($before) -eq [Convert]::ToBase64String($orig)
    $s = J "const d = window.__dd; const ok = await saveDocGeneric(d); await sleep(250); return JSON.stringify([!!ok, d.dirty])"
    $after = [IO.File]::ReadAllBytes($p)
    $want = $utf8.GetBytes("---$($case.nl)created: `"$iso`"$($case.nl)---$($case.nl)$($case.nl)") + $utf8.GetBytes($case.body)
    if ($case.bom) { $want = [byte[]](0xEF, 0xBB, 0xBF) + $want }
    $exact = [Convert]::ToBase64String($after) -eq [Convert]::ToBase64String([byte[]]$want)
    $u = J "const d = window.__dd; editor.focus(); runToolbarCommand('undo'); await sleep(200); syncFromEditor(); const t = d.content; await closeNoSave(d); return JSON.stringify(t)"
    # (the editor holds LF text; the file's CRLF is put back on save)
    $undoOk = (($u | ConvertFrom-Json) -replace "`r`n", "`n") -ceq ($case.body -replace "`r`n", "`n")
    $r2 = "$r disk-unchanged-before-save=$sameBefore save=$s exact-bytes=$exact undo-restores=$undoOk"
    T "10 $($case.f): {{date}} inserted, disk untouched until Save, then exactly front matter + original bytes (BOM/line endings kept); one undo" $r2 ($r -eq '["inserted",true]' -and $sameBefore -and $s -eq '[true,false]' -and $exact -and $undoOk)
}
# Negative paths: near-miss tokens stay literal (unit check on the expander and through Insert Properties).
$r = J @'
const iso = localIsoDate(new Date());
const near = ['{{ date }}', '{{Date}}', '{{DATE}}', '{{date}', '{date}}', '{{date }}', '{{time}}', '<% tp.date.now("DD-MM-YYYY") %>', '<% tp.date.now() %>', "<% tp.date.now('YYYY-MM-DD') %>", '<%tp.date.now("YYYY-MM-DD")%>', '<% tp.date.now("YYYY-MM-DD", 1) %>', '<%* tp.date.now("YYYY-MM-DD") %>', '<% tp.file.creation_date("YYYY-MM-DD") %>'];
const lit = near.filter((v) => expandPropertyValue(v, iso) !== v);
const two = expandPropertyValue('{{date}}/{{date}}', iso) === iso + '/' + iso;
const keepT = settings.propertiesTemplate, keepV = settings.propertiesTemplateValues;
settings.propertiesTemplate = ['created', 'q', 'near', 'blank']; settings.propertiesTemplateValues = [['created', '{{date}}'], ['q', 'say "hi" \\ {{date}}'], ['near', '{{ date }} <% tp.date.now("DD-MM-YYYY") %>']];
const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); editor.value = 'Body'; syncFromEditor(); await sleep(100);
const res = insertProperties(); await sleep(150); const lines = d.content.split('\n');
const got = [lines[1] === 'created: "' + iso + '"', lines[2] === 'q: "say \\"hi\\" \\\\ ' + iso + '"', lines[3] === 'near: "{{ date }} <% tp.date.now(\\"DD-MM-YYYY\\") %>"', lines[4] === 'blank: ""', !lines[4].includes(iso)];
settings.propertiesTemplate = keepT; settings.propertiesTemplateValues = keepV; await closeNoSave(d);
// Invalid stored values are dropped on load: non-ASCII, too long, blank, a name not in the template.
const loaded = loadedPropertyValues([['a', 'café'], ['a', 'x'.repeat(201)], ['b', ''], ['zz', '{{date}}'], ['c', '{{date}}']], ['a', 'b', 'c']);
return JSON.stringify([lit, two, res, got, loaded, JSON.stringify(lines.slice(0, 5))]);
'@
T '10 Near-miss tokens ({{ date }}, other formats, other Templater calls, missing braces) stay literal; quotes/backslash escaped; a blank value stays blank; invalid stored values dropped' $r ($r -like '`[`[`],true,"inserted",`[true,true,true,true,true`],`[`["c","{{date}}"`]`],*')
# Existing Properties: nothing inserted, nothing expanded, tab stays clean.
$r = J @'
const keepT = settings.propertiesTemplate, keepV = settings.propertiesTemplateValues;
settings.propertiesTemplate = ['created']; settings.propertiesTemplateValues = [['created', '{{date}}']];
const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); const src = '---\ntitle: a\nwhen: "{{date}}"\n---\nBody'; editor.value = src; syncFromEditor(); d.dirty = false; await sleep(100);
const res = insertProperties(); await sleep(150);
const r = [res, d.content === src, d.dirty]; settings.propertiesTemplate = keepT; settings.propertiesTemplateValues = keepV; await closeNoSave(d); return JSON.stringify(r);
'@
T '10 Existing Properties: Insert Properties reports exists, changes nothing (a {{date}} already in it stays), tab clean' $r ($r -eq '["exists",true,false]')
# No expansion on open, paste or save: the tokens are just text everywhere except Insert Properties.
$tokBefore = [IO.File]::ReadAllBytes("$fx\date-tokens.md")
$r = J @'
window.__clipKeep2 = await clipboard.readText().catch(() => '');
const d = await open('date-tokens.md'); setLayoutMode('edit-only'); await sleep(200); const opened = d.content;
await clipboard.writeText(' pasted {{date}} <% tp.date.now("YYYY-MM-DD") %>');
editor.focus(); editor.setSelectionRange(d.content.length, d.content.length); runToolbarCommand('paste');
await until(() => editor.value.includes('pasted'), 2000); syncFromEditor(); const pasted = d.content;
const ok = await saveDocGeneric(d); await sleep(250);
await clipboard.writeText(window.__clipKeep2 || ''); window.__td = d;
return JSON.stringify([opened, pasted, !!ok, d.dirty]);
'@
$tokAfter = [IO.File]::ReadAllBytes("$fx\date-tokens.md")
$tokWant = $utf8.GetBytes($dateTokensBody + ' pasted {{date}} <% tp.date.now("YYYY-MM-DD") %>')
$tokExact = [Convert]::ToBase64String($tokAfter) -ceq [Convert]::ToBase64String([byte[]]$tokWant)
$tokNoIso = -not ($utf8.GetString($tokAfter).Contains($iso))
[void](J "await closeNoSave(window.__td); return 1")
T '10 Open, paste (toolbar Paste, real clipboard saved and put back) and Save never expand {{date}} or tp.date.now: disk bytes = original + pasted text, no date' "$r exact=$tokExact no-date=$tokNoIso" ($tokExact -and $tokNoIso -and $r -like '*,true,false]')
# Mixed line endings: the new lines take the file's usual ending (CRLF here, 3 of 5); every original byte after them is kept.
$p = "$fx\date-mixed.md"
$orig = [IO.File]::ReadAllBytes($p)
$r = J @'
const keepT = settings.propertiesTemplate, keepV = settings.propertiesTemplateValues;
settings.propertiesTemplate = ['created']; settings.propertiesTemplateValues = [['created', '{{date}}']];
const d = await open('date-mixed.md'); setLayoutMode('edit-only'); await sleep(150);
const res = insertProperties(); await sleep(200); settings.propertiesTemplate = keepT; settings.propertiesTemplateValues = keepV;
const ok = await saveDocGeneric(d); await sleep(250); window.__dm = d;
return JSON.stringify([res, d.eol, !!ok, d.dirty]);
'@
$after = [IO.File]::ReadAllBytes($p)
$head = $utf8.GetBytes("---`r`ncreated: `"$iso`"`r`n---`r`n`r`n")
$mixedExact = [Convert]::ToBase64String($after) -ceq [Convert]::ToBase64String([byte[]]($head + $orig))
$tailKept = ($after.Length -ge $orig.Length) -and ([Convert]::ToBase64String($after[($after.Length - $orig.Length)..($after.Length - 1)]) -ceq [Convert]::ToBase64String($orig))
$u = J "const d = window.__dm; editor.focus(); runToolbarCommand('undo'); await sleep(200); syncFromEditor(); const t = d.content; await closeNoSave(d); return JSON.stringify(t)"
$undoOk = (($u | ConvertFrom-Json) -replace "`r`n", "`n") -ceq ($dateBodyMixed -replace "`r`n", "`n")
T '10 Mixed CRLF/LF file: front matter in CRLF (the usual ending), then every original byte unchanged (each line keeps its own ending); one undo' "$r exact=$mixedExact tail-kept=$tailKept undo=$undoOk" ($r -eq '["inserted","crlf",true,false]' -and $mixedExact -and $tailKept -and $undoOk)

# ================= 12: toolbar order, separators, font group, Delete =================
$r = J @'
setToolbarVisible(true); const d = newUntitledDoc(); addDocAndActivate(d); setLayoutMode('edit-only'); await sleep(200); window.__tb = d;
const tb = document.getElementById('toolbar'); const tok = [];
for (const el of tb.children) {
  if (el.hidden) continue; // optional groups that are off (GitHub Sync) are not part of the order
  if (el.classList.contains('tb-sep')) tok.push('|'); else if (el.classList.contains('tb-spacer')) tok.push('SPACER');
  else tok.push([...el.querySelectorAll('button')].map(b => b.dataset.cmd || ('h' + b.dataset.heading)).join(','));
}
return tok.join(' ');
'@
# v2.4.0 Stage 5 (UI-01): Open File is the first group, then its separator.
$want = 'open-file | undo,redo | toggle-line-numbers | h1,h2,h3,h4 | bold,italic,underline,strike | copy,paste,cut | hyperlink,code-block,table,image,insert-properties | checklist,translate-en | bullet-list,ordered-list,outdent,indent | find-replace,find-advanced | SPACER font-dec,font-inc | delete-file'
$pre = ($r -split ' SPACER ')[0]
$nBtn = @(($pre -replace '\|', '' -split '[ ,]+') | Where-Object { $_ }).Count
$nSep = @([regex]::Matches($pre, '\|')).Count
T '12 Toolbar DOM order: Open File first, 28 ordered commands, 10 separators (the 10th after Advanced Find), then free space, Font size group, separator, Delete (29 commands with Delete)' "$r  [buttons=$nBtn seps=$nSep]" ($r -eq $want -and $nBtn -eq 28 -and $nSep -eq 10)
$r = J @'
const tb = document.getElementById('toolbar'); const seps = [...tb.querySelectorAll(':scope > .tb-sep')]; const end = tb.querySelector('.tb-sep-end');
const st = (e) => { const c = getComputedStyle(e), r = e.getBoundingClientRect(); return [c.backgroundColor, c.width, c.height, c.marginLeft, c.marginRight, c.display, c.visibility, r.width > 0 && r.height > 0].join(';'); };
const same = seps.every(s => st(s) === st(end));
const fa = tb.querySelector('[data-cmd=find-advanced]').getBoundingClientRect(), er = end.getBoundingClientRect();
const btns = [...tb.querySelectorAll('button')]; const del = tb.querySelector('[data-cmd=delete-file]').getBoundingClientRect();
const rightmost = btns.every(b => b.dataset.cmd === 'delete-file' || b.getBoundingClientRect().right <= del.left);
const font = tb.querySelector('.tb-font'); const fonts = [...font.querySelectorAll('button')];
return JSON.stringify([same, er.left >= fa.right, end.getBoundingClientRect().width, rightmost, font.getAttribute('role'), font.getAttribute('aria-label'), fonts.map(b => b.getAttribute('aria-label')).join('|')]);
'@
T '12 The separator after Advanced Find is visible and styled like the others; Delete is the rightmost button; font buttons are a labelled group' $r ($r -eq '[true,true,1,true,"group","Font size","Decrease font size|Increase font size"]')
# Keyboard: real Tab key presses from the first button walk the enabled buttons in DOM order.
$domOrder = J "return [...document.querySelectorAll('#toolbar button')].filter(b => !b.disabled && b.offsetParent).map(b => b.dataset.cmd || ('h' + b.dataset.heading)).join(',')"
[void](J "[...document.querySelectorAll('#toolbar button')].find(b => !b.disabled && b.offsetParent).focus(); return 1")
$walk = @(J "const a = document.activeElement; return a.dataset.cmd || ('h' + a.dataset.heading)")
$n = @($domOrder -split ',').Count
for ($i = 1; $i -lt $n; $i++) { Key 'Tab' 'Tab' 9; $walk += J "const a = document.activeElement; return a.closest('#toolbar') ? (a.dataset.cmd || ('h' + a.dataset.heading)) : ('OUT:' + a.tagName + '#' + a.id)" }
$r = $walk -join ','
T '12 Real Tab key presses go through the enabled toolbar buttons in the toolbar''s order (font buttons before Delete)' $r ($r -eq $domOrder)
# Narrow window and display scale (emulated): the toolbar scrolls sideways; Delete and the font buttons stay reachable and clickable.
$rows = @()
foreach ($dsf in 1, 1.25, 1.5) {
    foreach ($w in 420, 760) {
        [void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = 700; deviceScaleFactor = $dsf; mobile = $false })
        Start-Sleep -Milliseconds 350
        $rows += "$w@$dsf=" + (J @'
const tb = document.getElementById('toolbar'); const out = [];
for (const c of ['undo', 'find-advanced', 'font-dec', 'font-inc', 'delete-file']) {
  const b = tb.querySelector('[data-cmd=' + c + ']'); b.scrollIntoView({ block: 'nearest', inline: 'nearest' }); await sleep(40);
  const r = b.getBoundingClientRect(); const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
  out.push(r.left >= -1 && r.right <= innerWidth + 1 && !!hit && (hit === b || b.contains(hit)));
}
const e = tb.querySelector('.tb-sep-end'); e.scrollIntoView({ block: 'nearest', inline: 'nearest' }); await sleep(40);
out.push(e.getBoundingClientRect().width > 0); tb.scrollLeft = 0;
return out.join('/');
'@)
    }
}
$r = $rows -join ' '
T '12 Width 420/760 at scale 1, 1.25, 1.5 (emulated): Undo, Advanced Find, both font buttons, Delete and the end separator reachable and hit-testable' $r ($r -notmatch 'false' -and $rows.Count -eq 6)
[void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 420; height = 700; deviceScaleFactor = 1.25; mobile = $false })
Start-Sleep -Milliseconds 350
$f0 = J "return String(getActive().fontSize)"
[void](ClickSel '#toolbar [data-cmd=font-inc]')
$f1 = J "return String(getActive().fontSize)"
[void](ClickSel '#toolbar [data-cmd=font-dec]')
$f2 = J "return String(getActive().fontSize)"
[void](Cdp 'Emulation.clearDeviceMetricsOverride' @{})
Start-Sleep -Milliseconds 300
$r = "$f0 -> $f1 -> $f2"
T '12 At 420 px / 1.25 (emulated): real clicks on A-up then A-down change the font size and put it back' $r ([double]$f1 -gt [double]$f0 -and $f2 -eq $f0)
[void](J "await closeNoSave(window.__tb); return 1")

# ================= Correction pass (v2.1.8 candidate 2) =================
# Real key and mouse events through the DevTools protocol (not OS input; see the report).
function KeyM([string]$key, [string]$code, [int]$vk, [int]$mods) {
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; modifiers = $mods; key = $key; code = $code; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    [void](Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; modifiers = $mods; key = $key; code = $code; windowsVirtualKeyCode = $vk; nativeVirtualKeyCode = $vk })
    Start-Sleep -Milliseconds 300
}
$r = J @'
setNav(false); changeSetting('inlineTitle', true);
const d = newUntitledDoc(); addDocAndActivate(d); window.__c = d;
let t = ''; for (let i = 1; i <= 60; i++) t += (i === 31 ? '> Paragraph 31 quoted word here.' : 'Paragraph ' + i + ' text.') + '\n\n';
editor.value = t; syncFromEditor(); setLayoutMode('preview-only'); await sleep(400);
const p = preview.querySelector('blockquote p'); p.scrollIntoView({ block: 'center' }); await sleep(200); const top = preview.scrollTop;
const tn = p.firstChild; const i = tn.data.indexOf('word'); const r = document.createRange(); r.setStart(tn, i); r.setEnd(tn, i + 5); // "word " with its space
preview.focus({ preventScroll: true }); getSelection().removeAllRanges(); getSelection().addRange(r);
const o = openHyperlinkDialog(); document.getElementById('hyperlink-url').value = 'https://example.com/'; const s = submitHyperlinkDialog(); await sleep(300);
const line = (c) => c.slice(c.indexOf('> Paragraph 31'), c.indexOf('\n', c.indexOf('> Paragraph 31')));
window.__top = top; window.__line = line;
return JSON.stringify([o, s, line(d.content), preview.scrollTop === top, document.activeElement === preview, (window.__msgs.slice(-1)[0] || '').includes('could not be written')]);
'@
T 'C2/C6 Link in a block quote from Preview (selection with a trailing space): written exactly, space kept outside, view not moved, caret in Preview' $r ($r -eq '["opened","inserted","> Paragraph 31 quoted [word](https://example.com/) here.",true,true,false]')
$seq = @()
foreach ($k in @(@('z', 'KeyZ', 90, 2), @('y', 'KeyY', 89, 2), @('z', 'KeyZ', 90, 2), @('Z', 'KeyZ', 90, 10))) {
    KeyM $k[0] $k[1] $k[2] $k[3]
    $seq += J "const d = window.__c; return (window.__line(d.content).includes('](https') ? 'link' : 'plain') + (preview.scrollTop === window.__top ? '' : ' moved')"
}
$r = $seq -join ','
T 'C1 Ctrl+Z / Ctrl+Y / Ctrl+Z / Ctrl+Shift+Z key events in Preview undo and redo the link; the view stays put' $r ($r -eq 'plain,link,plain,link')
$r = J @'
await closeNoSave(window.__c); const d = newUntitledDoc(); addDocAndActivate(d); window.__c = d; setLayoutMode('preview-only'); await sleep(400);
const kids = [...preview.children].map(e => e.tagName + (e.className ? '.' + e.className.split(' ')[0] : ''));
const p = preview.querySelector(':scope > p'); const b = p ? p.getBoundingClientRect() : null;
return JSON.stringify({ kids, xy: b ? [b.left + 10, b.top + b.height / 2] : null });
'@
$o = $r | ConvertFrom-Json
if ($o.xy) { ClickXY $o.xy[0] $o.xy[1]; TypeText 'typed' }
$r2 = J "await sleep(300); return JSON.stringify([window.__c.content, layoutMode])"
T 'C3 New note, Inline Title on: a paragraph to type in under the title; a click and typing write the text' "$($o.kids -join ',') $r2" (($o.kids -join ',') -eq 'DIV.preview-inline-title,P' -and $r2 -eq '["typed\n","preview-only"]')
foreach ($title in @($true, $false)) {
    $r = J @"
changeSetting('inlineTitle', $($title.ToString().ToLower())); await closeNoSave(window.__c); const d = newUntitledDoc(); addDocAndActivate(d); window.__c = d; setLayoutMode('preview-only'); await sleep(300);
const res = insertProperties(); await sleep(400);
return JSON.stringify([res, layoutMode, document.activeElement === preview, preview.contains(getSelection().anchorNode)]);
"@
    if ($env:NOTEPADMD_EDITOR -eq 'textarea') {
        # The plain editor needs the focus to insert: the editor opens beside the preview (as in v2.1.7),
        # and the preview still has a paragraph to type in below the Properties.
        $r2 = J "const c = window.__c.content; return JSON.stringify([frontmatterOf(c).state, editorHasFocus(), !!preview.querySelector(':scope > p')])"
        T "C4/C5 Insert Properties, textarea engine (Inline Title $title): editor beside the preview with the focus (v2.1.7 behaviour); Preview keeps a place to type" "$r $r2" ($r -eq '["inserted","split-ep",false,false]' -and $r2 -eq '["recognized",true,true]')
        continue
    }
    TypeText 'body'
    $r2 = J "await sleep(300); const c = window.__c.content; return JSON.stringify([c.startsWith('---\n') && /\n---\n\nbody\n$/.test(c), frontmatterOf(c).state, layoutMode])"
    T "C4/C5 Insert Properties in Preview Only (Inline Title $title): stays Preview Only, caret in Preview, typing goes below the Properties" "$r $r2" ($r -eq '["inserted","preview-only",true,true]' -and $r2 -eq '[true,"recognized","preview-only"]')
}
$r = J @'
await closeNoSave(window.__c); changeSetting('inlineTitle', false); if (!settings.outline) changeSetting('outline', true);
const a = await open('tagged.md'); setLayoutMode('split-ep'); renderOutline(); await sleep(250); const box = document.getElementById('props');
const first = box.open; document.getElementById('props-head').click(); await sleep(100); const opened = box.open;
const b = await open('scalar.md'); renderOutline(); await sleep(250); const other = box.open;
setActiveTab(a.id); renderOutline(); await sleep(250); const back = box.open;
const pv = preview.querySelector('.preview-props'); const pvOpen = pv ? pv.open : null;
document.getElementById('props-head').click(); await sleep(100); await closeNoSave(b);
openSettings(); await sleep(100); const label = [...settingsEl.querySelectorAll('label')].map(l => l.textContent.trim()).filter(x => /Inline Title/.test(x)); closeSettings();
return JSON.stringify([first, opened, other, back, pvOpen, label]);
'@
T 'C8/C9 Outline Properties starts collapsed; opened on one tab only, kept when coming back, separate from Preview Properties; label "Show Inline Title"' $r ($r -eq '[false,true,false,true,false,["Show Inline Title"]]')

# ================= 03: restore keeps the per-tab view =================
$r = J "const t = await open('tagged.md'); setLayoutMode('split-ep'); await sleep(150); const d = await open('untagged.md'); setLayoutMode('split-pe'); await sleep(200); await saveSessionNow(); return d.layoutMode"
Stop-App
$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null -KeepSession
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "await until(() => docs.some(x => x.path && basename(x.path) === 'untagged.md')); const d = docs.find(x => x.path && basename(x.path) === 'untagged.md'); const t = docs.find(x => x.path && basename(x.path) === 'tagged.md'); return JSON.stringify([d.layoutMode, t && t.layoutMode])"
T '03 Restored tabs keep their own view (split-pe and the hand-picked split-ep), not the tag rule' $r ($r -eq '["split-pe","split-ep"]')

# ================= 03: upgrade from v2.1.7 with Preview Only stored =================
# The profile is made to look like one saved by v2.1.7: Default view = Preview Only and none of the
# v2.1.8 settings keys. The app must keep that preference for the formats that use it.
[void](Fixture 'plain.txt' "Plain text file.`n")
# Files never opened before (tabs restored from the session keep their own view, by design).
[void](Fixture 'up-untagged.md' "# Untagged`n`nBody.`n")
[void](Fixture 'up-tagged.md' "---`ntags: [upgrade]`n---`n`nBody.`n")
Stop-App
$sessPath = "$sp\appdata\session.json"
$sess = Get-Content $sessPath -Raw | ConvertFrom-Json
foreach ($k in 'settingsRev', 'openViewMd', 'openViewMdChosen', 'openViewTxt', 'openViewPick', 'propsExpandDefault', 'inlineTitle', 'propertiesTemplateValues') { $sess.ui.settings.PSObject.Properties.Remove($k) }
$sess.ui.settings.newTabView = 'preview-only'
$sess.ui.settings.newTabFormat = 'markdown'
[IO.File]::WriteAllText($sessPath, ($sess | ConvertTo-Json -Depth 20), $utf8)
$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null -KeepSession
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J @'
openSettings(); await sleep(100); const out = [settings.newTabView, settingsEl.querySelector('[data-s=newTabView]').value]; closeSettings();
const m = newUntitledDoc(); addDocAndActivate(m); await sleep(100); out.push('md=' + m.layoutMode + '/' + layoutMode); await closeNoSave(m);
settings.newTabFormat = 'plaintext'; const t = newUntitledDoc(); addDocAndActivate(t); await sleep(100); out.push('txt=' + t.layoutMode + '/' + layoutMode); await closeNoSave(t); settings.newTabFormat = 'markdown';
const mk = await open('ext.markdown'); out.push('markdown=' + mk.layoutMode); await closeNoSave(mk);
const pt = await open('plain.txt'); out.push('txtfile=' + pt.layoutMode); await closeNoSave(pt);
const ut = await open('up-untagged.md'); out.push('untagged=' + ut.layoutMode); await closeNoSave(ut);
const tg = await open('up-tagged.md'); out.push('tagged=' + tg.layoutMode); await closeNoSave(tg);
await saveSessionNow(); return JSON.stringify(out);
'@
T '03 Upgrade (v2.1.7-style profile, Preview Only stored): kept and shown in Settings; new Markdown tab Edit; new Plain Text, .markdown and .txt follow Preview Only; .md opens in Preview Only since v2.4.6' $r ($r -eq '["preview-only","preview-only","md=edit-only/edit-only","txt=preview-only/preview-only","markdown=preview-only","txtfile=preview-only","untagged=preview-only","tagged=preview-only"]')
$saved = (Get-Content $sessPath -Raw | ConvertFrom-Json).ui.settings
$r = "$($saved.newTabView) rev=$($null -ne $saved.settingsRev)"
T '03 Upgrade: the stored preference is written back unchanged (no one-time reset, no settingsRev marker)' $r ($r -eq 'preview-only rev=False')
Stop-App
$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null -KeepSession
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "settings.newTabFormat = 'plaintext'; const t = newUntitledDoc(); addDocAndActivate(t); await sleep(100); const v = [settings.newTabView, t.layoutMode]; await closeNoSave(t); settings.newTabFormat = 'markdown'; const m = newUntitledDoc(); addDocAndActivate(m); await sleep(100); v.push(m.layoutMode); await closeNoSave(m); return JSON.stringify(v)"
T '03 Upgrade, second start: still Preview Only for Plain Text, Edit for Markdown' $r ($r -eq '["preview-only","preview-only","edit-only"]')

Stop-App
Remove-Item $fx -Recurse -Force -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
foreach ($x in @($results | Where-Object Result -eq 'FAIL')) { "FAILED: $($x.Test)`n   actual: $($x.Actual)" }
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
