param([string]$Exe)
# v2.4.2: source-preserving Preview table cell editing (NMD-241-01, TC01-TC10), structured action
# blocks left out of the rendered reply only when validated (NMD-241-10, RB01-RB08) and the Keyword
# Alias row layout (NMD-241-11, AL01-AL04). Fixtures are written fresh into a disposable folder of the
# test directory; nothing else is opened and no provider is contacted. Every page call races a 20 s
# timer; dialogApi.ask/message are stubbed.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\v242-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }
function Bytes([string]$p) { return $utf8.GetString([IO.File]::ReadAllBytes($p)) }

# Odd but valid source: no outer pipes on one row, padding, alignment, an escaped pipe, CRLF lines.
$tbl = "Intro MARK.`r`n`r`n| Name   |  Ver  | Note |`r`n|:-------|:-----:|-----:|`r`n| alpha  | 7.3.0 | a \| b |`r`nbeta | 1.0 |   |`r`n`r`nAfter.`r`n"
$f = @{}
$f.t1 = Fixture 't1.md' $tbl
$f.t2 = Fixture 't2.md' "| a | b |`n|---|---|`n| 1 |`n`nText.`n"
$f.t3 = Fixture 't3.md' "| a | b |`n|---|---|`n| 1 | 2 |`n"
# After v2.4.2: notes with Properties or wiki links no longer protect every table.
$t4 = "---`ntype: note`ntags: [x]`n---`nSee [[Other note]] here.`n`n| k | v |`n|---|---|`n| one | two |`n`nEnd.`n"
$f.t4 = Fixture 't4.md' $t4
$f.t5 = Fixture 't5.md' "See [[Other]].`n`n| k | v |`n|---|---|`n| [[Other]] | two |`n"

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
dialogApi.ask = async () => false; dialogApi.message = async () => {};
const openFx = async (name, layout = 'split-ep') => { const d = await openPath('@FJ@\\' + name); setLayoutMode(layout); await until(() => getActive() === d && preview.childNodes.length); await sleep(250); return d; };
const saveClose = async (d) => { const ok = await saveDocGeneric(d); d.dirty = false; await closeTab(d.id); return ok ? 'saved' : 'not saved'; };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
const cell = (r, c) => preview.querySelector('table').rows[r].cells[c];
// Types s at the end of a cell's text (a real editing command: fires input).
const typeIn = async (td, s, atStart) => { td.focus(); const r = document.createRange(); r.selectNodeContents(td); r.collapse(!!atStart); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); document.execCommand('insertText', false, s); await sleep(250); };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}

Start-App $Exe $null

# ---------- NMD-241-01: table cells ----------
$r = J "const d = await openFx('t1.md'); const t = preview.querySelector('table'); return JSON.stringify([t.classList.contains('np-cells'), cell(1, 2).classList.contains('np-cell'), t.closest('[contenteditable]').getAttribute('contenteditable'), cell(1, 2).textContent, t.classList.contains('np-protected')])"
# The cells stay in the preview's one editing area (a selection can cross them); pbCellCompute
# keeps each change to one cell's source span.
T 'TC01 a mappable table is editable cell by cell (cells marked, inside the editable preview, not protected)' $r ($r -eq '[true,true,"true","a | b",false]')

$r = J "const d = getActive(); await typeIn(cell(1, 0), 'Z'); return JSON.stringify([d.content.includes('| alphaZ  | 7.3.0 | a \\| b |'), d.dirty])"
$r2 = J "return await saveClose(getActive())"
$exp = $tbl.Replace('| alpha  |', '| alphaZ  |')
T 'TC02 [bytes] typing in a cell changes only that cell: padding, alignment row, escaped pipe, a row without outer pipes and CRLF kept' "$r / $r2" ($r -eq '[true,true]' -and $r2 -eq 'saved' -and (Bytes $f.t1) -eq $exp)

[IO.File]::WriteAllBytes($f.t1, $utf8.GetBytes($tbl))
$r = J "const d = await openFx('t1.md'); await typeIn(cell(2, 1), ' x|y'); return JSON.stringify([d.content.includes('beta | 1.0 x\\|y |   |'), d.content.split('\n').length])"
T 'TC03 a pipe typed in a cell is written escaped, and no other row changes' $r ($r -eq '[true,9]')
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t1.md'); const c0 = d.content; await typeIn(cell(2, 2), 'n'); return JSON.stringify([d.content === c0.replace('beta | 1.0 |   |', 'beta | 1.0 | n  |'), d.content.split('\n')[5]])"
T 'TC04 text typed into an empty cell lands inside that cell' $r ($r -eq '[true,"beta | 1.0 | n  |"]')
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t1.md'); const c0 = d.content; const td = cell(1, 0); td.focus(); const r = document.createRange(); r.selectNodeContents(td); r.collapse(false); getSelection().removeAllRanges(); getSelection().addRange(r); const dt = new DataTransfer(); dt.setData('text/plain', 'one\ntwo'); td.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true })); await sleep(250); const a = [d.content === c0, document.getElementById('status-dirty').textContent]; const dt2 = new DataTransfer(); dt2.setData('text/plain', 'P\r\n'); td.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt2, bubbles: true, cancelable: true })); await sleep(250); return JSON.stringify([...a, d.content === c0.replace('| alpha  |', '| alphaP  |')])"
$o = $r | ConvertFrom-Json
T 'TC05 a multiline paste into a cell is refused with a message; a single line (one trailing newline) is pasted' $r ($o[0] -eq $true -and $o[1] -match '^Not pasted' -and $o[2] -eq $true)
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t1.md'); const c0 = d.content; const td = cell(1, 0); await typeIn(td, '', false); td.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true })); await sleep(250); const at = (c) => { const n = getSelection().anchorNode; return !!n && c.contains(n); }; const a = at(cell(1, 1)); cell(1, 1).dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true })); await sleep(250); const b = at(cell(1, 0)); cell(1, 0).dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await sleep(250); return JSON.stringify([a, b, d.content === c0, at(cell(2, 0))])"
T 'TC06 Tab / Shift+Tab move between cells and Enter moves down, as before; the source is unchanged' $r ($r -eq '[true,true,true,true]')
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t3.md'); insertRow(cell(1, 0), true); await sleep(400); const a = d.content; alignColumn(cell(0, 1), 'center'); await sleep(400); const t = preview.querySelector('table'); return JSON.stringify([a.trim().split('\n').length, /\|\s*:-+:\s*\|\s*$/m.test(d.content), t.classList.contains('np-cells')])"
T 'TC07 structural operations still work (insert row, align column) and the table is editable again afterwards' $r ($r -eq '[4,true,true]')
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t2.md'); const t = preview.querySelector('table'); return JSON.stringify([t.classList.contains('np-protected'), t.classList.contains('np-cells'), (pbContextItems(t) || [])[0] && pbContextItems(t)[0].label])"
T 'TC08 a table whose cells do not map to the source (a short row) stays protected (Edit in Source)' $r ($r -eq '[true,false,"Edit in Source"]')
[void](J "await closeNoSave(getActive()); return 1")
$r = J "const d = await openFx('t4.md'); const t = preview.querySelector('table'); const ok = [t.classList.contains('np-protected'), t.classList.contains('np-cells')]; await typeIn(cell(1, 1), 'Z'); return JSON.stringify([...ok, d.dirty])"
$r2 = J "return await saveClose(getActive())"
T 'TC11 [bytes] a note with Properties and a wiki link: its table edits by cell; Properties, the link and everything else unchanged' "$r / $r2" ($r -eq '[false,true,true]' -and $r2 -eq 'saved' -and (Bytes $f.t4) -eq $t4.Replace('| one | two |', '| one | twoZ |'))
$r = J "const d = await openFx('t5.md'); const t = preview.querySelector('table'); const ok = [t.classList.contains('np-protected'), t.classList.contains('np-cells')]; await typeIn(cell(1, 1), 'Z'); await typeIn(cell(1, 0), 'Y'); return JSON.stringify([...ok, d.dirty])"
$r2 = J "return await saveClose(getActive())"
T 'TC12 [bytes] a wiki link in a cell is read through its source (data-np-raw): the table edits by cell and the link stays [[Other]]' "$r / $r2 / $(Bytes $f.t5)" ($r -eq '[false,true,true]' -and $r2 -eq 'saved' -and (Bytes $f.t5) -eq "See [[Other]].`n`n| k | v |`n|---|---|`n| [[Other]]Y | twoZ |`n")

$r = J "const d = await openFx('t3.md'); const c0 = d.content; const a = cell(1, 0), b = cell(1, 1); a.firstChild.data = 'X'; b.firstChild.data = 'Y'; preview.dispatchEvent(new Event('input')); await sleep(400); return JSON.stringify([d.content === c0, cell(1, 0).textContent, cell(1, 1).textContent])"
T 'TC09 a forced change to two cells at once is refused: source unchanged, preview rebuilt' $r ($r -eq '[true,"1","2"]')
[void](J "await closeNoSave(getActive()); return 1")

$r = J "const d = await openFx('t3.md'); const td = cell(1, 0); td.focus(); const r = document.createRange(); r.selectNodeContents(td); getSelection().removeAllRanges(); getSelection().addRange(r); const rc = r.getBoundingClientRect(); td.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: rc.left + rc.width / 2, clientY: rc.top + rc.height / 2, button: 2 })); await sleep(250); const m = [...document.querySelectorAll('#ctx-menu:not(.hidden) button')].map(x => x.textContent.trim()).filter(Boolean); document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })); await sleep(100); return JSON.stringify(m.slice(0, 12))"
T 'TC10 right-clicking selected text in a cell shows the standard edit items (Cut / Copy / Paste)' $r ($r -match 'Cut' -and $r -match 'Copy' -and $r -match 'Paste')
[void](J "const d = getActive(); if (d) await closeNoSave(d); return 1")

# ---------- NMD-241-10: what the reply shows ----------
$RB = @'
const F = '```';
const reply = ['Intro [S1].', '', F + 'nmd-new Plan', 'first', F, '', 'Middle.', F + 'nmd-edit S9', 'x', F, F + 'js', 'code()', F, 'End.'].join('\n');
const blk = (start, end, head) => ({ start, end, head, lines: 14 });
const base = (items) => ({ role: 'assistant', text: reply, sources: [], edits: { items, refused: [], group: null } });
const shown = (m) => acReplyShown(m);
'@
$r = J "$RB const s = shown(base([{ block: blk(2, 4, F + 'nmd-new Plan') }])); return JSON.stringify([s.includes('nmd-new'), s.includes('nmd-edit S9'), s.includes('code()'), s.includes('Middle.'), s.includes('Intro [S1].'), s.includes('End.')])"
T 'RB01 only the accepted block is left out; a refused block, normal code and the prose stay' $r ($r -eq '[false,true,true,true,true,true]')
$r = J "$RB return JSON.stringify([shown(base([{ block: blk(2, 4, F + 'nmd-new Other') }])) === reply, shown(base([{ block: { ...blk(2, 4, F + 'nmd-new Plan'), lines: 15 } }])) === reply, shown(base([{ block: blk(1, 4, '') }])) === reply, shown(base([{ block: blk(10, 12, F + 'js') }])) === reply, shown(base([{ block: blk(2, 3, F + 'nmd-new Plan') }])) === reply])"
T 'RB02 a block whose place does not match the reply (other head, line count, not an nmd fence, not closed there) shows the reply whole' $r ($r -eq '[true,true,true,true,true]')
$r = J "$RB return JSON.stringify([shown(base([{}])) === reply, shown({ role: 'assistant', text: reply, sources: [] }) === reply, shown({ ...base([{ block: blk(2, 4, F + 'nmd-new Plan') }]), streaming: true }) === reply, shown(base([{ block: blk(2, 4, F + 'nmd-new Plan') }, { block: blk(2, 4, F + 'nmd-new Plan') }])) === reply])"
T 'RB03 history without the place, a reply still streaming and the same block claimed twice: the reply is shown whole' $r ($r -eq '[true,true,true,true]')
$r = J "$RB const m = base([{ block: blk(2, 4, F + 'nmd-new Plan'), id: 'p1', kind: 'new', label: 'new', name: 'Plan', hunks: [], status: 'pending', note: '' }]); const el = acMessageEl(m, 0, false); const body = el.querySelector('.ai-body'); return JSON.stringify([body.textContent.includes('first'), body.textContent.includes('code()'), m.text === reply])"
T 'RB04 rendered: the panel stands for the block (its text is not in the reply body), the stored reply is unchanged' $r ($r -eq '[false,true,true]')

# ---------- NMD-241-11: alias rows ----------
$AL = @'
// Inside the real Settings > AI page, so the dialog's own input and textarea rules apply (after v2.4.2: the
// v2.4.2 test built the row outside the dialog and missed the 220px .modal-body input rule).
if (!document.querySelector('#ai-page') || !document.querySelector('#ai-page').offsetParent) { openSettings(); await sleep(300); document.querySelector('[data-tab="ai"]:not(section)').click(); await sleep(300); }
const host = document.createElement('div'); host.style.cssText = 'position:fixed;left:0;top:0;visibility:hidden;'; document.getElementById('ai-page').appendChild(host);
const list = document.createElement('div'); list.className = 'ai-alias-list'; host.appendChild(list);
list.appendChild(aiAliasRow({ keyword: 'tr', instruction: 'Translate this into English.' }));
const row = list.firstChild; const kw = row.querySelector('.ai-alias-kw'), ins = row.querySelector('.ai-alias-in'), rm = row.querySelector('.ai-alias-rm');
const at = async (w, fs) => { host.style.width = w + 'px'; host.style.fontSize = fs || ''; await sleep(60); const k = kw.getBoundingClientRect(), i = ins.getBoundingClientRect(), b = rm.getBoundingClientRect(), h = host.getBoundingClientRect(); return { stacked: i.top >= k.bottom - 1, sameLine: Math.abs(k.top - b.top) < 2, inside: k.left >= h.left - 1 && b.right <= h.right + 1 && i.right <= h.right + 1, apart: i.top >= k.bottom - 1 ? k.right <= b.left + 1 : k.right <= i.left + 1 && i.right <= b.left + 1, insW: Math.round(i.width) }; };
'@
$r = J "$AL const a = await at(560); const b = await at(220); host.remove(); return JSON.stringify([a.stacked, a.sameLine, a.inside, b.stacked, b.sameLine, b.inside, a.apart, b.apart])"
T 'AL01 default width: keyword, instruction and Remove on one line; narrow: the row stacks; nothing overflows or overlaps' $r ($r -eq '[false,true,true,true,true,true,true,true]')
$r = J "$AL host.remove(); const L = document.getElementById('ai-alias-list'); L.appendChild(aiAliasRow({ keyword: 'vs', instruction: 'Search the Vault for:' })); await sleep(100); const R = L.lastChild; const k = R.querySelector('.ai-alias-kw').getBoundingClientRect(), i = R.querySelector('.ai-alias-in').getBoundingClientRect(), b = R.querySelector('.ai-alias-rm').getBoundingClientRect(); R.remove(); return JSON.stringify([k.width > 0, k.right <= i.left + 1, i.right <= b.left + 1, Math.abs(k.top - i.top) < 2])"
T 'AL04 the real Settings list: keyword, instruction and Remove side by side without overlap, tops aligned' $r ($r -eq '[true,true,true,true]')
$res = @()
foreach ($fs in '13px', '16px', '19.5px') { $res += J "$AL const a = await at(300, '$fs'); const b = await at(640, '$fs'); host.remove(); return JSON.stringify([a.inside, b.inside, b.stacked, a.apart, b.apart])" }
T 'AL02 larger text (about 100/125/150%): nothing overflows or overlaps at narrow or default widths' ($res -join ' ') (@($res | Where-Object { $_ -notmatch '^\[true,true,false,true,true\]$' }).Count -eq 0)
$r = J "$AL await at(220); const order = [...row.children].map(x => x.className); const lab = [kw.getAttribute('aria-label'), ins.getAttribute('aria-label'), rm.getAttribute('aria-label')]; const cs = getComputedStyle(ins).resize; host.remove(); return JSON.stringify([order.join(' '), lab, cs])"
T 'AL03 stacked: DOM and keyboard order, labels and vertical resizing unchanged' $r ($r -eq '["ai-alias-kw ai-alias-in ai-alias-rm",["Keyword","Instruction for tr","Remove the alias tr"],"vertical"]')

Stop-App

$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
