param([string]$Exe)
# .txt files with "log" / "logs" as a word of the name open as logs; clicking a tab puts the keyboard
# back in its editor (so Ctrl+V replaces a selection that is still shown); Enter in a Markdown
# preview paragraph is one line break; Alt shows / hides a switched-off menu bar from its real state.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
function Click([int]$x, [int]$y) {
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $x; y = $y; button = 'left'; clickCount = 1 } | Out-Null
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $x; y = $y; button = 'left'; clickCount = 1 } | Out-Null
}
function Key([string]$key, [string]$code, [int]$vk, [int]$mods = 0, [string]$text = '') {
    $d = @{ type = $(if ($text) { 'keyDown' } else { 'rawKeyDown' }); key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = $mods }
    if ($text) { $d.text = $text }
    Cdp 'Input.dispatchKeyEvent' $d | Out-Null
    Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = 0 } | Out-Null
}
$work = "$sp\workv208"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText("$work\server-logs.txt", "20261029T100158 sys:info Started`r`n20261029T100159 sys:error Broken`r`n", $utf8)
[IO.File]::WriteAllText("$work\blog post.txt", "Just a blog post.`r`n", $utf8)
[IO.File]::WriteAllText("$work\long.log", ((1..400 | ForEach-Object { "2026-12-04 08:{0:D2}:{1:D2} INFO line $_" -f [int][Math]::Floor($_ / 60), ($_ % 60) }) -join "`r`n") + "`r`n", $utf8)
$w = $work.Replace('\', '\\')

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null

# ---------- log names ----------
$yes = 'log.txt','LOG.TXT','logs.txt','app.log.txt','server-logs.txt','Error_Log 2026.txt','AppLog.txt','HTTPLogs.txt','syslog.txt','my log.txt','device1_log.txt','2026-12-04log.txt'
$no = 'blog.txt','logarithm.txt','catalogue.txt','Login.txt','Catalog.txt','Dialogue.txt','Epilogue.txt','Logical.txt','Monologue.txt','Prologue.txt','Analog.txt','Apologize.txt','Technology.txt','backlog.txt','changelog.txt','notes.txt','logo.txt'
$jsYes = ($yes | ForEach-Object { "'$_'" }) -join ','
$jsNo = ($no | ForEach-Object { "'$_'" }) -join ','
$r = J "return [$jsYes].filter((n) => langForPath('C:\\x\\' + n) !== 'log').join(',') || 'all log'"
T 'Opened as logs: log / logs as a word of a .txt name' $r ($r -eq 'all log')
$r = J "return [$jsNo].filter((n) => langForPath('C:\\x\\' + n) !== 'plaintext').join(',') || 'all text'"
T 'Opened as text: blog, logarithm, catalogue, Login, Dialogue, Technology...' $r ($r -eq 'all text')
$r = J "await openPath('$w\\server-logs.txt'); await __wait(400); const a = getActive(); const l = isLogDoc(a); await openPath('$w\\blog post.txt'); await __wait(400); const b = getActive(); return [a.lang, l, b.lang, isLogDoc(b)].join('|')"
T 'Opening the files: server-logs.txt is a Log File with the log view, blog post.txt is text' $r ($r -eq 'log|true|plaintext|false')
$r = J "await openPath('$w\\server-logs.txt'); openFindBar(true); findState.paneHeight = 110; applyAdvancedVisibility(); await __wait(400); const cut = [...advPane.querySelectorAll('.adv-head, .adv-status, .adv-filters')].filter((e) => e.offsetParent && e.scrollHeight > e.clientHeight + 1).map((e) => e.id || e.className); const g = advPane.querySelector('.adv-grid').getBoundingClientRect(); const p = advPane.getBoundingClientRect(); closeFindBar(); return [cut.join(',') || 'none cut', g.height >= 80, g.bottom <= p.bottom + 1].join('|')"
T 'Advanced Find at its smallest: summary and status lines whole, the list still shows rows' $r ($r -eq 'none cut|true|true')
# A long log: the pane follows the splitter both ways (it was held at the height of the whole list).
$r = J "await openPath('$w\\long.log'); openFindBar(true); findState.paneHeight = 520; applyAdvancedVisibility(); await __wait(400); const s = advSplitter.getBoundingClientRect(); return [Math.round(advPane.getBoundingClientRect().height), Math.round(s.left + s.width / 2), Math.round(s.top + s.height / 2)].join(',')"
$h0, $sx, $sy = $r -split ','
Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = [int]$sx; y = [int]$sy; button = 'left'; clickCount = 1 } | Out-Null
foreach ($dy in 60, 120, 200, 300) { Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseMoved'; x = [int]$sx; y = [int]$sy + $dy; button = 'left' } | Out-Null; Start-Sleep -Milliseconds 50 }
Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = [int]$sx; y = [int]$sy + 300; button = 'left'; clickCount = 1 } | Out-Null
$r = J "await __wait(300); const a = Math.round(advPane.getBoundingClientRect().height); const cut = [...advPane.querySelectorAll('.adv-head, .adv-status, .adv-filters')].filter((e) => e.offsetParent && e.scrollHeight > e.clientHeight + 1).length; const sh = advBody.scrollHeight > advBody.clientHeight; closeFindBar(); return [a, findState.paneHeight, cut, sh].join('|')"
$a, $ph, $cut, $sh = $r -split '\|'
T 'A long log: dragging the splitter down makes Advanced Find smaller' "$h0 -> $r" (([int]$a -le [int]$h0 - 250) -and ([int]$a -eq [int]$ph -or [int]$a -gt [int]$ph) -and $cut -eq '0' -and $sh -eq 'true')

# ---------- clicking a tab gives its editor the keyboard ----------
$r = J "addDocAndActivate(newUntitledDoc()); setLayoutMode('edit-only'); editor.value = 'tab one text'; syncFromEditor(); window.__t1 = getActive().id; editor.focus(); editor.setSelectionRange(0, editor.value.length); await __wait(50); addDocAndActivate(newUntitledDoc()); setLayoutMode('edit-only'); editor.value = 'tab two'; syncFromEditor(); window.__t2 = getActive().id; document.activeElement.blur(); await __wait(50); const el = document.querySelector('.tab[data-id=\'' + window.__t1 + '\'] .tab-title'); const rc = el.getBoundingClientRect(); return Math.round(rc.left + 5) + ',' + Math.round(rc.top + rc.height / 2)"
$x, $y = $r -split ','
Click $x $y
$r = J "await __wait(300); const inEd = editor.isCodeMirror ? editor.api.view.hasFocus : document.activeElement === editor; return [getActive().id === window.__t1, inEd, editor.selectionStart, editor.selectionEnd].join('|')"
T 'Clicking a tab puts the keyboard in its editor with the selection kept' $r ($r -eq 'true|true|0|12')
Cdp 'Input.insertText' @{ text = 'pasted' } | Out-Null
$r = J "await __wait(200); return editor.value"
T 'So Ctrl+V / typing replaces the selected text straight away' $r ($r -eq 'pasted')

# ---------- Enter in the Markdown preview ----------
$r = J "addDocAndActivate(newUntitledDoc()); setDocLanguage('markdown'); setLayoutMode('preview-only'); editor.value = 'line 1\nline 2\n'; syncFromEditor(); renderPreviewIfVisible(getActive()); await __wait(300); const p = preview.querySelector('p'); placeCaret(p, p.childNodes.length); preview.focus(); const s = window.getSelection(); s.selectAllChildren(p); s.collapseToEnd(); return 1"
foreach ($t in 'line 3', 'line 4') { Key 'Enter' 'Enter' 13 0 "`r"; Cdp 'Input.insertText' @{ text = $t } | Out-Null }
$r = J "await __wait(400); return JSON.stringify(editor.value)"
T 'Enter in the preview adds one line, not a blank line between' $r ($r -match '^"line 1\\nline 2\\nline 3\\nline 4(\\n)?"$')
Key 'Enter' 'Enter' 13 0 "`r"; Key 'Enter' 'Enter' 13 0 "`r"; Cdp 'Input.insertText' @{ text = 'new paragraph' } | Out-Null
$r = J "await __wait(400); return JSON.stringify(editor.value)"
T 'Enter twice still makes a new paragraph' $r ($r -match '^"line 1\\nline 2\\nline 3\\nline 4\\n\\nnew paragraph(\\n)?"$')
$r = J "editor.value = '- one\n- two'; syncFromEditor(); renderPreviewIfVisible(getActive()); await __wait(300); const li = preview.querySelectorAll('li')[1]; preview.focus(); const s = window.getSelection(); s.selectAllChildren(li); s.collapseToEnd(); return 1"
Key 'Enter' 'Enter' 13 0 "`r"; Cdp 'Input.insertText' @{ text = 'three' } | Out-Null
$r = J "await __wait(400); return JSON.stringify(editor.value)"
T 'Enter in a list still adds a list item' $r ($r -match '^"- one\\n- two\\n- three(\\n)?"$')

# ---------- Alt and a switched-off menu bar ----------
$r = J "changeSetting('menuBar', false); await __wait(300); editor.focus(); return String(menuPeek)"
Key 'Alt' 'AltLeft' 18 0
$a = J "await __wait(400); return String(menuPeek)"
J "menuPeek = false; return 1" | Out-Null   # the page misses that it is shown (as when Windows keeps an Alt press)
Key 'Alt' 'AltLeft' 18 0
$b = J "await __wait(400); return String(menuPeek)"
Key 'Alt' 'AltLeft' 18 0
$c = J "await __wait(400); return String(menuPeek)"
$d = J "document.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })); await __wait(300); return String(menuPeek)"
T 'Alt shows / hides the menu bar by its real state, even after a missed press; a click hides it' "$r $a $b $c $d" ("$r $a $b $c $d" -eq 'false true false true false')
J "changeSetting('menuBar', true); return 1" | Out-Null
} finally { Stop-App }
$results | Format-Table -AutoSize -Wrap | Out-String -Width 250
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
