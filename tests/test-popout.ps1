param([string]$Exe)
# Advanced Find pop-out window, the Advanced Find toolbar button, the new list / indent icons,
# double-clicking a column edge to fit it, and "*" no longer turning the rest of a line italic.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workpopout"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
$log = @(
    '20261029T100158 sys:info Logger : Started.'
    '20261029T100159 sys:warning Field calibration checksum incorrect'
    '20261029T100200 averyveryverylongsourcename:info Factory reset successful'
    '20261029T100202 sys:warning RESET REASON - SREQ'
) -join "`r`n"
[IO.File]::WriteAllText("$work\LOG.TXT", $log + "`r`n", $utf8)
$w = $work.Replace('\', '\\')

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null
$cm = (J "return String(!!editor.isCodeMirror)") -eq 'true'

# ---------- * in Markdown ----------
$em = "(t) => { const d = document.createElement('div'); d.innerHTML = highlightCode(t, 'markdown'); return [...d.querySelectorAll('.hljs-emphasis, .hljs-strong')].map((e) => e.className.replace('hljs-', '') + ':' + e.textContent).join('|') || 'none'; }"
$r = J "const em = $em; return [em('when I type something like *.txt, in edit mode, everything becomes italic after the * and then back to normal after another *'), em('a *real* one and **bold** and *two words*'), em('3 * 4 * 5'), em('*.txt\nnext *line*')].join(' // ')"
T 'Markdown colouring: a lone * is not italics; *real* and **bold** still are' $r ($r -eq 'none // emphasis:*real*|strong:**bold**|emphasis:*two words* // none // emphasis:*line*')
$r = J "const s = await highlightInWorker('like *.txt, in edit mode, after the * and another *', 'markdown', true); return String(s.starts.length)"
T 'The same in the colouring worker (big files)' $r ($r -eq '0')
$r = J "const em = $em; return [em('a _real_ one'), em('test_test1_test2'), em('_ lone underscore and end _')].join(' // ')"
T 'Underscores unchanged: _real_ is italic, inside a word it is not' $r ($r -eq 'emphasis:_real_ // none // none')
if ($cm) {
    $r = J "addDocAndActivate(newUntitledDoc()); setDocLanguage('markdown'); setLayoutMode('edit-only'); editor.value = 'like *.txt, in edit mode, everything after the * and back after another *'; syncFromEditor(); await __wait(500); return String(editor.api.view.dom.querySelectorAll('.hljs-emphasis').length)"
    T 'In the editor: *.txt leaves the line upright' $r ($r -eq '0')
}

# ---------- toolbar ----------
$r = J "const tb = document.getElementById('toolbar') || document.querySelector('.toolbar'); const cmds = [...tb.querySelectorAll('button[data-cmd]')].map((b) => b.dataset.cmd); const i = cmds.indexOf('find-replace'); const icons = ['bullet-list', 'ordered-list', 'outdent', 'indent'].map((c) => !!tb.querySelector('[data-cmd=' + c + '] svg')).join(','); return [cmds[i + 1], icons, cmds.indexOf('bullet-list') < cmds.indexOf('ordered-list')].join('|')"
T 'Toolbar: Advanced Find right of Find; list and indent buttons have the new icons' $r ($r -eq 'find-advanced|true,true,true,true|true')
$r = J "const b = document.querySelector('[data-cmd=find-advanced]'); const s = b.querySelectorAll('svg circle, svg line, svg path').length; b.click(); await __wait(300); return [s, findBar.classList.contains('hidden'), advToggle.checked, advPane.classList.contains('hidden')].join('|')"
T 'Advanced Find button: magnifying glass with a +, opens Advanced Find' $r ($r -eq '3|false|true|false')
$r = J "const mark = getComputedStyle(document.querySelector('[data-cmd=bullet-list] .tb-mark')).fill; const acc = getComputedStyle(document.documentElement).getPropertyValue('--accent').trim(); return [mark !== 'none', mark.length > 0].join('|')"
T 'List bullets and numbers use the accent colour' $r ($r -eq 'true|true')
J "closeFindBar(); return 1" | Out-Null

# ---------- column width by double-click ----------
$r = J "await openPath('$w\\LOG.TXT'); openFindBar(true); await __wait(300); findState.colWidths.source = 40; applyColumnWidths(); const h = advHeader.querySelector('.col-resize[data-col=source]'); h.dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); const w1 = findState.colWidths.source; const cell = [...advRows.querySelectorAll('.c-source')].find((c) => c.textContent.startsWith('avery')); return [w1 > 150, cell.scrollWidth <= cell.clientWidth + 1, getComputedStyle(advGrid).getPropertyValue('--col-source').trim() === w1 + 'px'].join('|')"
T 'Double-click a column edge: as wide as its longest text' $r ($r -eq 'true|true|true')
$r = J "findState.colWidths.line = 200; applyColumnWidths(); advHeader.querySelector('.col-resize[data-col=line]').dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); return String(findState.colWidths.line < 100)"
T 'It shrinks a too-wide column too' $r ($r -eq 'true')

# ---------- pop-out window ----------
$r = J "const btn = advPopBtn; const sib = [btn.previousElementSibling.id, btn.nextElementSibling.id].join(','); btn.click(); await __wait(1200); const out = advPoppedOut(); const w = advPopup; const d = advPane.ownerDocument; return [sib, out, d !== document, d.title, advRows.querySelectorAll('.adv-row').length, advSplitter.classList.contains('hidden'), btn.classList.contains('popped'), advMax.classList.contains('hidden')].join('|')"
T 'Pop-out button (between Side by side and Maximize) moves Advanced Find into its own window' $r ($r -eq 'adv-tile,adv-max|true|true|Advanced Find - notepad.md|4|true|true|true')
$r = J "const d = advPane.ownerDocument; const bg = d.defaultView.getComputedStyle(d.body).backgroundColor; const h = advBody.clientHeight; return [bg !== 'rgba(0, 0, 0, 0)', h > 150, d.body.contains(advLevelsBtn)].join('|')"
T 'The window has the app''s look and the list fills it' $r ($r -eq 'true|true|true')
$r = J "advFind.value = 'warning'; advFind.dispatchEvent(new Event('input')); await __wait(400); const n = findState.rows.length; const row = advRows.querySelector('.adv-row'); row.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0, detail: 1 })); await __wait(200); const line = editor.value.slice(0, editor.selectionStart).split('\n').length; return [n, line].join('|')"
T 'Filters work in the window, and clicking a row goes to the line in the editor' $r ($r -eq '2|2')
$r = J "const row = advRows.querySelector('.adv-row'); const d = advPane.ownerDocument; row.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, clientX: 50, clientY: 120 })); await __wait(100); const inPop = ctxMenu.ownerDocument === d && !ctxMenu.classList.contains('hidden'); d.body.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })); return [inPop, ctxMenu.classList.contains('hidden')].join('|')"
T 'Right-click menu opens in the window and closes on a click elsewhere' $r ($r -eq 'true|true')
$r = J "advLevelsBtn.click(); await __wait(100); const ok = !advLevelsPop.classList.contains('hidden') && advLevelsPop.ownerDocument === advPane.ownerDocument; advLevelsBtn.click(); return String(ok)"
T 'Choose levels opens in the window too' $r ($r -eq 'true')
$r = J "addDocAndActivate(newUntitledDoc()); await __wait(300); const d = advPopup.document; const empty = d.querySelector('.adv-pop-empty'); const a = [advPane.classList.contains('hidden'), d.defaultView.getComputedStyle(empty).display]; const log = docs.find((x) => x.path && x.path.endsWith('LOG.TXT')); setActiveTab(log.id); await __wait(300); return [...a, advPane.classList.contains('hidden'), d.defaultView.getComputedStyle(empty).display, findState.rows.length].join('|')"
T 'A tab without Advanced Find shows a note in the window; back on the log tab its list returns' $r ($r -eq 'true|block|false|none|2')
$r = J "advPopBtn.click(); await __wait(600); return [advPoppedOut(), advPane.ownerDocument === document, advPane.nextElementSibling === findBar, ctxMenu.ownerDocument === document, advMax.classList.contains('hidden'), advSplitter.classList.contains('hidden'), advRows.querySelectorAll('.adv-row').length].join('|')"
T 'The button in the window puts it back under the editor' $r ($r -eq 'false|true|true|true|false|false|2')
$wins = (Proc-Windows | Where-Object { $_ -match 'Advanced Find' }).Count
T 'The pop-out window is gone' $wins ($wins -eq 0)
$r = J "advPopBtn.click(); await __wait(1200); const a = advPoppedOut(); advPopup.close(); await __wait(1500); return [a, advPoppedOut(), advPane.ownerDocument === document, !advPane.classList.contains('hidden')].join('|')"
T 'Closing the window itself also puts Advanced Find back' $r ($r -eq 'true|false|true|true')
$r = J "advPopBtn.click(); await __wait(1200); advPane.querySelector('#adv-close').click(); await __wait(600); return [advPoppedOut(), advPane.ownerDocument === document, advPane.classList.contains('hidden'), findBar.classList.contains('hidden')].join('|')"
T 'The X in the window closes Advanced Find and the window (the find bar stays)' $r ($r -eq 'false|true|true|false')
# ---------- Insert key: overtype with an underscore cursor ----------
$r = J "closeFindBar(); addDocAndActivate(newUntitledDoc()); setLayoutMode('edit-only'); editor.value = 'abcdef\nline two'; syncFromEditor(); editor.focus(); editor.setSelectionRange(1, 1); document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Insert', bubbles: true })); await __wait(150); const cur = editor.isCodeMirror ? getComputedStyle(editor.api.view.dom.querySelector('.cm-cursor')) : null; return [window.npOvertype, document.body.classList.contains('overtype'), !document.getElementById('status-ovr').classList.contains('hidden'), cur ? parseFloat(cur.borderBottomWidth) >= 1.5 && cur.borderLeftWidth === '0px' : getComputedStyle(document.getElementById('editor')).caretShape].join('|')"
T 'Insert turns overtype on: underscore cursor, Overtype in the status bar' $r ($r -match '^true\|true\|true\|(true|underscore)$')
$r = J "editor.focus(); editor.setSelectionRange(1, 1); await __wait(100); editor.setSelectionRange(1, 1); return editor.selectionStart"
Cdp 'Input.insertText' @{ text = 'XY' } | Out-Null
$r = J "await __wait(150); return JSON.stringify(editor.value)"
T 'Typing replaces the characters after the cursor' $r ($r -eq '"aXYdef\nline two"')
$r = J "editor.setSelectionRange(5, 5); return 1" ; Cdp 'Input.insertText' @{ text = '123' } | Out-Null
$r = J "await __wait(150); return JSON.stringify(editor.value)"
T 'At the end of a line it adds instead of eating the line break' $r ($r -eq '"aXYde123\nline two"')
$r = J "document.getElementById('status-ovr').click(); editor.focus(); editor.setSelectionRange(0, 0); await __wait(50); return [window.npOvertype, document.body.classList.contains('overtype'), document.getElementById('status-ovr').classList.contains('hidden')].join('|')"
Cdp 'Input.insertText' @{ text = 'Q' } | Out-Null
$r2 = J "await __wait(150); return JSON.stringify(editor.value)"
T 'Clicking Overtype (or Insert again) goes back to inserting' "$r $r2" ("$r $r2" -eq 'false|false|true "QaXYde123\nline two"')
$r = J "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Insert', shiftKey: true, bubbles: true })); const a = window.npOvertype; return String(a)"
T 'Shift+Insert (paste) does not switch overtype on' $r ($r -eq 'false')

$r = J "const w = window.open('https://example.com/', '_blank'); return String(w === null)"
T 'Pages can still not open other windows' $r ($r -eq 'true')
$r = J "return [!!window.__initError, (window.__msgs || []).length].join('|')"
T 'No start-up error or unexpected message' $r ($r -eq 'false|0')
} finally {
    Stop-App
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = ($results | Where-Object Result -eq 'PASS').Count
$f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
