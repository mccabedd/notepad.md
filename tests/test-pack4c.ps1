param([string]$Exe)
# Pack #4, final owner review of cycle E (2026-12-06):
#   ED  where text typed or pasted in the preview lands next to whitespace the preview does not show
#       (spaces, tabs, CRLF/LF/CR, start and end of paragraphs, empty paragraphs, inline formatting),
#       each with undo and redo, checked byte for byte on disk
#   FB  no whole-document fallback: without an exact block mapping (over 1 MB, not mappable, a change
#       that cannot be matched) the preview never writes a converted Markdown version back
#   EN  preview edits in UTF-16 LE/BE (with and without BOM) and Windows-1252 files: every byte
#       outside the edit unchanged; text Windows-1252 cannot hold is never converted silently
# Every fixture is written fresh into a disposable folder of the test directory; nothing else is
# opened. Edits are real editing commands in the page (execCommand / a paste event), not a keyboard.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\pack4c-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
$enc = @{
    utf8 = $utf8
    utf16le = New-Object Text.UnicodeEncoding($false, $false)
    utf16be = New-Object Text.UnicodeEncoding($true, $false)
    cp1252 = [Text.Encoding]::GetEncoding(1252)
}
$bom = @{ utf8 = [byte[]]@(); utf16le = [byte[]](0xFF, 0xFE); utf16be = [byte[]](0xFE, 0xFF); cp1252 = [byte[]]@() }
function Bytes([string]$text, [string]$e, [bool]$withBom) { $b = $enc[$e].GetBytes($text); if ($withBom) { return [byte[]]($bom[$e] + $b) } return [byte[]]$b }
function Put([string]$name, [byte[]]$b) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $b); return $p }
function Same([string]$a, [byte[]]$y) {
    $x = [IO.File]::ReadAllBytes($a)
    if ($x.Length -ne $y.Length) { return "length $($x.Length) vs $($y.Length)" }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return "differs at byte $i" } }
    return 'same'
}
function Show([string]$s) { return ($s -replace "`r", '\r' -replace "`n", '\n' -replace "`t", '\t') }

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 8000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
dialogApi.ask = async () => false; dialogApi.message = async () => {};
const textNodeWith = (s) => { const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); for (let n = w.nextNode(); n; n = w.nextNode()) if (n.data.includes(s)) return n; return null; };
const openFx = async (name, layout = 'split-ep') => { const d = await openPath('@FJ@\\' + name); setLayoutMode(layout); await until(() => getActive() === d && preview.childNodes.length); await sleep(250); return d; };
const saveClose = async (d) => { let asked = ''; dialogApi.ask = async (m) => { asked += m; return false; }; dialogApi.message = async (m) => { asked += m; }; const ok = await saveDocGeneric(d); d.dirty = false; await closeTab(d.id); return ok ? 'saved' : 'not saved: ' + asked.slice(0, 120); };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
// Puts the caret: where = 'start' (before `find`), 'after' (right after `find`), 'end' (end of the
// text node holding `find`), 'outside' (after the last child of the paragraph holding `find`).
const caret = (find, where) => {
  const n = textNodeWith(find); if (!n) return false;
  const r = document.createRange();
  if (where === 'outside') { const p = n.parentElement.closest('p, li, h1, h2, h3, td') || n.parentElement; r.setStart(p, p.childNodes.length); }
  else r.setStart(n, where === 'start' ? n.data.indexOf(find) : where === 'end' ? n.data.length : n.data.indexOf(find) + find.length);
  r.collapse(true); preview.focus(); const s = getSelection(); s.removeAllRanges(); s.addRange(r); return true;
};
const typeIn = async (s) => { document.execCommand('insertText', false, s); await sleep(250); };
const pasteIn = async (s) => { const dt = new DataTransfer(); dt.setData('text/plain', s); preview.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true })); await sleep(250); };
// After an edit: undo gives the original text back exactly, redo the edited one.
const undoRedo = async (d, c0) => { const e1 = d.content; pbUndo(false); await sleep(200); const u = d.content === c0; pbUndo(true); await sleep(200); return [u, d.content === e1]; };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 30s'), 30000))]); })()"
}

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Engine is CodeMirror' $engine ($engine -eq 'codemirror')

# ---------------- ED: insertion next to whitespace the preview does not show ----------------
# Rule: at the end of a paragraph, trailing spaces/tabs the preview drops stand before the caret
# (text goes after them, before the line break); text that starts with whitespace goes before them.
# Inside a paragraph, and at its start, the visible text decides (unchanged).
$ed = @(
    @{ id = 'ED01'; what = 'end of paragraph, trailing space, typed'; src = "See `n"; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See X`n" },
    @{ id = 'ED02'; what = 'end of paragraph, trailing space, URL pasted (stays a link)'; src = "See `n"; find = 'See'; at = 'end'; how = 'paste'; ins = 'https://ffmpeg.org/ffmpeg.html'; want = "See https://ffmpeg.org/ffmpeg.html`n"; link = $true },
    @{ id = 'ED03'; what = 'end of paragraph, trailing tab'; src = "See`t`n"; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See`tX`n" },
    @{ id = 'ED04'; what = 'end of paragraph, two trailing spaces, next paragraph kept'; src = "See  `n`nNext`n"; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See  X`n`nNext`n" },
    @{ id = 'ED05'; what = 'end of paragraph, trailing space, CRLF file'; src = "See `r`n`r`nNext`r`n"; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See X`r`n`r`nNext`r`n" },
    @{ id = 'ED06'; what = 'end of paragraph, trailing space, CR-only file'; src = "See `r`rNext`r"; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See X`r`rNext`r" },
    @{ id = 'ED07'; what = 'end of paragraph, space and tab, mixed CRLF/LF, paste'; src = "Top`n`nSee `t`r`n`r`nNext`n"; find = 'See'; at = 'end'; how = 'paste'; ins = 'https://example.com/a'; want = "Top`n`nSee `thttps://example.com/a`r`n`r`nNext`n"; link = $true },
    @{ id = 'ED08'; what = 'end of file without a line break'; src = "See "; find = 'See'; at = 'end'; how = 'type'; ins = 'X'; want = "See X" },
    @{ id = 'ED09'; what = 'typed text starting with a space stays before the trailing space'; src = "See `n"; find = 'See'; at = 'end'; how = 'type'; ins = ' more'; want = "See more `n" },
    @{ id = 'ED10'; what = 'start of paragraph with indentation'; src = "  Lead text`n"; find = 'Lead'; at = 'start'; how = 'type'; ins = 'X'; want = "  XLead text`n" },
    @{ id = 'ED11'; what = 'start of the paragraph after one with a trailing space'; src = "See `n`nTwo`n"; find = 'Two'; at = 'start'; how = 'type'; ins = 'X'; want = "See `n`nXTwo`n" },
    @{ id = 'ED12'; what = 'end of a line inside a paragraph (CRLF soft break) is unchanged'; src = "aaa `r`nbbb`r`n"; find = 'aaa'; at = 'after'; how = 'type'; ins = 'X'; want = "aaaX `r`nbbb`r`n" },
    @{ id = 'ED13'; what = 'start of a line inside a paragraph (CR soft break)'; src = "aaa`rbbb`r"; find = 'bbb'; at = 'start'; how = 'type'; ins = 'X'; want = "aaa`rXbbb`r" },
    @{ id = 'ED14'; what = 'between two spaces inside a line is unchanged'; src = "one  two`n"; find = 'one'; at = 'after'; how = 'type'; ins = 'X'; want = "oneX  two`n" },
    @{ id = 'ED15'; what = 'end of bold text at paragraph end (inside the bold)'; src = "See **bold** `n"; find = 'bold'; at = 'after'; how = 'type'; ins = 'X'; want = "See **boldX** `n" },
    @{ id = 'ED16'; what = 'caret placed after the bold element at paragraph end (the browser keeps typing in bold)'; src = "See **bold** `n"; find = 'bold'; at = 'outside'; how = 'type'; ins = 'X'; want = "See **boldX** `n" },
    @{ id = 'ED17'; what = 'caret at the start of emphasis in the middle of a line (the browser types before it)'; src = "See *em* end`n"; find = 'em'; at = 'start'; how = 'type'; ins = 'X'; want = "See X*em* end`n" },
    @{ id = 'ED18'; what = 'end of a list item with a trailing space'; src = "- one `n- two`n"; find = 'one'; at = 'end'; how = 'type'; ins = 'X'; want = "- one X`n- two`n" },
    @{ id = 'ED19'; what = 'end of a heading with a trailing space'; src = "# Head `n`nBody`n"; find = 'Head'; at = 'end'; how = 'type'; ins = 'X'; want = "# Head X`n`nBody`n" }
)
foreach ($c in $ed) {
    $name = "$($c.id.ToLower()).md"
    $p = Put $name ($utf8.GetBytes($c.src))
    $how = if ($c.how -eq 'paste') { 'pasteIn' } else { 'typeIn' }
    $chk = if ($c.link) { "renderPreview(d); await sleep(150); const lk = !!preview.querySelector('a[href=`"$(JS $c.ins)`"]');" } else { 'const lk = null;' }
    $r = J @"
const d = await openFx('$name'); const c0 = d.content;
if (!caret('$(JS $c.find)', '$($c.at)')) return 'no caret';
await $how('$(JS $c.ins)');
const ur = await undoRedo(d, c0);
$chk
const s = await saveClose(d);
return JSON.stringify([ur, lk, s]);
"@
    $s = Same $p ($utf8.GetBytes($c.want))
    $got = Show ([IO.File]::ReadAllText($p, $utf8))
    $wantLink = if ($c.link) { 'true' } else { 'null' }
    T "$($c.id) [bytes] $($c.what); undo exact, redo exact" "$r / $s / got '$got'" ($r -eq "[[true,true],$wantLink,`"saved`"]" -and $s -eq 'same')
}

# The trailing empty paragraph the preview adds after a final code block (or table): typing there
# makes a new paragraph after it.
$fence = '```'
$p = Put 'ed20.md' ($utf8.GetBytes("Last `n`n$fence`ncode`n$fence`n"))
$r = J @'
const d = await openFx('ed20.md'); const c0 = d.content; const last = preview.lastElementChild;
const r = document.createRange(); r.setStart(last, 0); r.collapse(true); preview.focus(); const s = getSelection(); s.removeAllRanges(); s.addRange(r);
await typeIn('New');
const ur = await undoRedo(d, c0);
return JSON.stringify([last.tagName, ur, await saveClose(d)]);
'@
$got = [IO.File]::ReadAllText($p, $utf8)
T 'ED20 [bytes] empty paragraph after a final code block: typed text becomes its own paragraph; the rest unchanged; undo/redo exact' "$r / got '$(Show $got)'" ($r -eq '["P",[true,true],"saved"]' -and $got -eq "Last `n`n$fence`ncode`n$fence`n`nNew`n")

# An empty paragraph made with Enter at the end of a paragraph, then typed into.
$p = Put 'ed21.md' ($utf8.GetBytes("One `n`nTwo`n"))
$r = J @'
const d = await openFx('ed21.md'); const c0 = d.content;
caret('One', 'end'); document.execCommand('insertParagraph'); await sleep(250); const mid = d.content;
await typeIn('New');
const r = JSON.stringify([mid === c0 || mid, await saveClose(d)]); return r;
'@
$got = [IO.File]::ReadAllText($p, $utf8)
T 'ED21 [bytes] Enter at the end of a paragraph then typing: a new paragraph between, nothing else changed' "$r / got '$(Show $got)'" ($r -match '"saved"\]$' -and $got -eq "One `n`nNew`n`nTwo`n")

# ---------------- FB: no whole-document fallback ----------------
# Over the 1 MB block-mapping limit: read-only with Edit Source, for plain and for metadata notes.
$para = (1..28000 | ForEach-Object { "Paragraph $_ with *some* text MARK$_." }) -join "`n`n"
$big = Put 'fb-big.md' ($utf8.GetBytes($para + "`n"))
$bigY = Put 'fb-big-yaml.md' ($utf8.GetBytes("---`ntitle: Big`n---`n" + $para + "`n"))
foreach ($k in @(@{ n = 'fb-big.md'; id = 'FB01'; p = $big; w = 'plain note' }, @{ n = 'fb-big-yaml.md'; id = 'FB02'; p = $bigY; w = 'note with metadata' })) {
    $before = [IO.File]::ReadAllBytes($k.p)
    $r = J @"
const d = await openFx('$($k.n)'); await sleep(800); const c0 = d.content;
const ro = preview.getAttribute('contenteditable'); const g = preview.dataset.guard; const btn = !!preview.querySelector('.preview-guard-note .preview-edit-source');
const n = textNodeWith('MARK5.'); const mut = n ? (n.data = n.data + 'Q', true) : false; syncFromPreview(); preview.dispatchEvent(new Event('input')); await sleep(300);
const r = JSON.stringify([d.content.length > 1048576, ro, g, btn, mut, d.content === c0, d.dirty, pbActive(d)]); await closeNoSave(d); return r;
"@
    $s = Same $k.p $before
    T "$($k.id) over 1 MB ($($k.w)): preview read-only with Edit Source; a DOM change writes nothing" "$r / $s" ($r -eq '[true,"false","large",true,true,true,false,false]' -and $s -eq 'same')
}
# Edit Source from the read-only note: the editor gets the focus, the document and layout stay.
$r = J @'
const d = await openFx('fb-big.md'); await sleep(800); const lay = layoutMode;
preview.querySelector('.preview-guard-note .preview-edit-source').click(); await sleep(200);
const r = JSON.stringify([getActive() === d, layoutMode === lay, editor.hasFocus ? editor.hasFocus() : document.activeElement !== preview]); await closeNoSave(d); return r;
'@
T 'FB03 Edit Source on the read-only note: same document and layout, editor focused' $r ($r -eq '[true,true,true]')

# A block whose source differs too much from its Markdown form (a list with "+" markers: every
# item is written differently by the converter): the change cannot be matched, so it is refused
# in a plain note too (v2.1.6 e3 wrote the block as converted Markdown here).
$list = ((1..2200 | ForEach-Object { "+ item $_" }) -join "`n") + "`n`nAfter MARK.`n"
$pl = Put 'fb-list.md' ($utf8.GetBytes($list))
$before = [IO.File]::ReadAllBytes($pl)
$r = J @'
const d = await openFx('fb-list.md'); await sleep(500); const c0 = d.content; const strict = pb && pb.strict;
caret('item 7', 'after'); await typeIn('Q');
const r = JSON.stringify([pbActive(d), strict, d.content === c0, pbStats.lastReason, d.dirty]); await closeNoSave(d); return r;
'@
T 'FB04 [bytes] plain note, change that cannot be matched to the source: refused, source unchanged' "$r / $(Same $pl $before)" ($r -eq '[true,false,true,"the change could not be matched to the source exactly",false]' -and (Same $pl $before) -eq 'same')

# No block map for another reason (SIMULATED: the planner made to fail): read-only, reason 'unmapped'.
$pu = Put 'fb-unmapped.md' ($utf8.GetBytes("# Small`n`nPlain MARK text.`n"))
$before = [IO.File]::ReadAllBytes($pu)
$r = J @'
const keep = pbPlan; pbPlan = () => null;
try { const d = await openFx('fb-unmapped.md'); const c0 = d.content; renderPreview(d); await sleep(150);
  const ro = preview.getAttribute('contenteditable'); const g = preview.dataset.guard;
  const n = textNodeWith('MARK'); n.data = n.data + 'Q'; syncFromPreview(); await sleep(200);
  const r = JSON.stringify([ro, g, d.content === c0, d.dirty]); await closeNoSave(d); return r; } finally { pbPlan = keep; }
'@
T 'FB05 [simulated mapping failure] no block map: read-only (unmapped), nothing written' "$r / $(Same $pu $before)" ($r -eq '["false","unmapped",true,false]' -and (Same $pu $before) -eq 'same')

# Second check: even if a Markdown preview were editable without a block map, nothing is written.
$r = J @'
const d = await openFx('fb-unmapped.md'); const c0 = d.content; pbStop(); preview.setAttribute('contenteditable', 'true'); delete preview.dataset.guard;
const n = textNodeWith('MARK'); n.data = n.data + 'Q'; syncFromPreview(); await sleep(200);
const r = JSON.stringify([d.content === c0, d.dirty]); await closeNoSave(d); return r;
'@
T 'FB06 [simulated] Markdown preview without a block map: syncFromPreview writes nothing' $r ($r -eq '[true,false]')

# An empty body is a valid map with no blocks (not 'unmapped'): the preview stays editable and what
# is typed becomes a new block where the body starts. Front matter bytes stay exactly as they were.
$fm = "---`r`ntitle: Only front matter`r`n---`r`n"
$pf = Put 'fb-fm-only.md' ($utf8.GetBytes($fm))
$r = J @'
const d = await openFx('fb-fm-only.md', 'preview-only'); const c0 = d.content;
const ce = preview.getAttribute('contenteditable'); const g = preview.dataset.guard || '';
const r0 = document.createRange(); r0.setStart(preview, preview.childNodes.length); r0.collapse(true); preview.focus(); getSelection().removeAllRanges(); getSelection().addRange(r0);
await typeIn('hello'); const c1 = d.content; const dirty = d.dirty;
await closeNoSave(d); return JSON.stringify([ce, g, c1.startsWith(c0) && /^\n?hello\n?$/.test(c1.slice(c0.length)), dirty, c1.slice(c0.length)]);
'@
# v2.1.8: the preview puts an empty paragraph after the read-only Properties panel, so there is a
# place to type. What is typed becomes the body, after the front matter, which keeps its exact bytes.
# The new paragraph may be set off by a blank line (the usual block separator); doc.content is LF text
# and saving writes the file's own CRLF, so the endings never mix.
# Not 'unmapped'; the file on disk is unchanged (the tab is closed without saving).
$want = [byte[]]$utf8.GetBytes($fm)
$got = Show ([IO.File]::ReadAllText($pf))
T 'FB07 front matter only: preview not guarded as unmapped; text typed after the panel becomes the body, front matter unchanged' "$r / $got" ($r -match '^\["true","",true,true,' -and (Same $pf $want) -eq 'same')

$pe = Put 'fb-empty.md' ([byte[]]@())
$r = J @'
const d = await openFx('fb-empty.md', 'preview-only'); const c0 = d.content;
const ce = preview.getAttribute('contenteditable'); const g = preview.dataset.guard || '';
const r0 = document.createRange(); r0.setStart(preview, preview.childNodes.length); r0.collapse(true); preview.focus(); getSelection().removeAllRanges(); getSelection().addRange(r0);
await typeIn('hello'); const c1 = d.content; const ur = await undoRedo(d, c0);
const s = await saveClose(d); return JSON.stringify([ce, g, c0, c1.trim(), ur, s]);
'@
$got = Show ([IO.File]::ReadAllText($pe))
T 'FB08 empty file: preview editable, typed text becomes its first block, undo/redo' "$r / $got" ($r -eq '["true","","","hello",[true,true],"saved"]' -and ([IO.File]::ReadAllText($pe)).Trim() -eq 'hello')

# ---------------- EN: encodings ----------------
$mixed = "# Title`r`n`r`nPara *em* MARK end.`n`nTwo`r`nthree`rfour`r`n`r`nCaf$([char]0xE9) $([char]0x20AC) $([char]0x2014) $([char]0x201C)q$([char]0x201D) end`r`n"
$cases = @(
    @{ id = 'EN01'; e = 'utf16le'; bom = $true; label = 'UTF-16 LE with BOM'; code = 'utf16le' },
    @{ id = 'EN02'; e = 'utf16be'; bom = $true; label = 'UTF-16 BE with BOM'; code = 'utf16be' },
    @{ id = 'EN03'; e = 'utf16le'; bom = $false; label = 'UTF-16 LE without BOM'; code = 'utf16le-nobom' },
    @{ id = 'EN04'; e = 'utf16be'; bom = $false; label = 'UTF-16 BE without BOM'; code = 'utf16be-nobom' },
    @{ id = 'EN05'; e = 'cp1252'; bom = $false; label = 'Windows-1252'; code = 'latin1' },
    @{ id = 'EN06'; e = 'utf8'; bom = $true; label = 'UTF-8 with BOM'; code = 'utf8bom' }
)
$emoji = [char]::ConvertFromUtf32(0x1F600)
foreach ($c in $cases) {
    $name = "$($c.id.ToLower()).md"
    $p = Put $name (Bytes $mixed $c.e $c.bom)
    # 'Z' after MARK; in UTF-16 also a character outside the BMP (a surrogate pair).
    $ins = if ($c.e -like 'utf16*') { "Z$emoji" } else { 'Z' }
    $r = J @"
const d = await openFx('$name'); const e0 = d.encoding, l0 = d.eol;
if (!caret('MARK', 'after')) return 'no MARK ' + e0;
await typeIn('$(JS $ins)');
return JSON.stringify([e0, l0, pbActive(d), await saveClose(d)]);
"@
    $want = Bytes ($mixed.Replace('MARK', "MARK$ins")) $c.e $c.bom
    $s = Same $p $want
    T "$($c.id) [bytes] $($c.label), mixed CRLF/LF/CR: preview edit changes only the typed bytes" "$r / $s" ($r -match "^\[`"$(if ($c.code -eq 'utf8bom') { 'utf8(bom)?' } else { $c.code })`",`"\w+`",true,`"saved`"\]$" -and $s -eq 'same')
}

# Windows-1252 with bytes the code page leaves undefined (0x81, 0x8D): kept byte for byte.
$pre = $enc.cp1252.GetBytes("Undefined: A"); $post = $enc.cp1252.GetBytes("B end.`r`n`r`nPara MARK here.`r`n")
$orig = [byte[]]($pre + [byte[]](0x81) + $enc.cp1252.GetBytes(' ') + [byte[]](0x8D) + $post)
$p = Put 'en07.md' $orig
$r = J "const d = await openFx('en07.md'); if (!caret('MARK', 'after')) return 'no MARK'; await typeIn('Z'); return JSON.stringify([d.encoding, await saveClose(d)])"
$i = [Array]::IndexOf($orig, [byte][char]'K', $pre.Length + 4)
$want = [byte[]]($orig[0..$i] + [byte[]](0x5A) + $orig[($i + 1)..($orig.Length - 1)])
$s = Same $p $want
T 'EN07 [bytes] Windows-1252 undefined bytes 0x81/0x8D kept across a preview edit' "$r / $s" ($r -eq '["latin1","saved"]' -and $s -eq 'same')

# Text Windows-1252 cannot hold, typed in the preview: the user is asked; Cancel leaves the file
# byte for byte; agreeing saves as UTF-8 with everything else unchanged.
$src = "Caf$([char]0xE9) MARK $([char]0x20AC)`r`n`r`nTwo`n"
$p = Put 'en08.md' ($enc.cp1252.GetBytes($src))
$before = [IO.File]::ReadAllBytes($p)
$r = J @'
const d = await openFx('en08.md'); if (!caret('MARK', 'after')) return 'no MARK'; await typeIn('\u65E5\u672C');
const asks = []; dialogApi.ask = async (m) => { asks.push(m); return false; };
const ok1 = await saveDocGeneric(d); const st1 = [ok1, d.encoding, d.dirty, asks.length, /UTF-8/.test(asks[0] || '')];
dialogApi.ask = async (m) => { asks.push(m); return true; };
const ok2 = await saveDocGeneric(d); const st2 = [ok2, d.encoding, d.dirty];
await closeNoSave(d); return JSON.stringify([st1, st2]);
'@
$txt = [IO.File]::ReadAllText($p, $utf8)
$wantTxt = $src.Replace('MARK', "MARK$([char]0x65E5)$([char]0x672C)")
T 'EN08 Windows-1252 + text it cannot hold: asked once (UTF-8), Cancel keeps the tab unsaved, OK saves UTF-8 exactly' "$r / '$(Show $txt)'" ($r -eq '[[false,"latin1",true,1,true],[true,"utf8",false]]' -and $txt -eq $wantTxt)
# Cancel alone, checked on disk.
$p = Put 'en09.md' ($enc.cp1252.GetBytes($src))
$before = [IO.File]::ReadAllBytes($p)
$r = J @'
const d = await openFx('en09.md'); if (!caret('MARK', 'after')) return 'no MARK'; await typeIn('\u65E5\u672C');
dialogApi.ask = async () => false; const ok = await saveDocGeneric(d); const r = JSON.stringify([ok, d.dirty]); await closeNoSave(d); return r;
'@
T 'EN09 [bytes] Windows-1252 + text it cannot hold, Cancel: file byte for byte as before' "$r / $(Same $p $before)" ($r -eq '[false,true]' -and (Same $p $before) -eq 'same')

Stop-App

$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
