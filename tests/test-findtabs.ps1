param([string]$Exe)
# Code block copy button (green tick + "Code Copied" toast), a find bar per tab, and the log view in
# Advanced Find for .log files and .txt files with "log" in the name.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workfindtabs"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null

$utf8 = New-Object Text.UTF8Encoding $false
$logText = @(
    '20261029T100158 sys:info Logger : Started.'
    '20261029T100158 sys:debug Forced RTC watchdog'
    '20261029T100159 sys:warning Field calibration checksum incorrect'
    '20261029T100159 sys:warning Fallback to factory calibration'
    '20261029T100200 fs:info Factory reset successful'
    '20261029T100202 sys:warning RESET REASON - SREQ'
    '20261029T100202 sys:info No SETUP.INI found, file missing'
    ''
    '20261102T162552 sys:info Logger : Started.'
    'E12;20261102T162553;event Device powered up on USB'
    '20261102T163447 rec:debug Configured GUID 6ce25c06'
    'free text with no time'
) -join "`r`n"
[IO.File]::WriteAllText("$work\LOG.TXT", $logText + "`r`n", $utf8)
[IO.File]::WriteAllText("$work\notes.txt", "plain notes`r`nno log here`r`n", $utf8)
[IO.File]::WriteAllText("$work\app.log", "2026-10-29 10:01:58,123 [main] TRACE App.Start - booting`r`n2026-10-29 10:01:59,001 [main] ERROR App.Db - connection failed`r`n", $utf8)
[IO.File]::WriteAllText("$work\day_log.txt", "2026-10-29 10:01:58 WARN disk nearly full`r`n2026-10-29 10:02:00 INFO ok`r`n", $utf8)
$w = $work.Replace('\', '\\')

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null

# ---------- copy button in a code block ----------
$r = J "addDocAndActivate(newUntitledDoc()); setDocLanguage('markdown'); setLayoutMode('split'); editor.value = 'Text\n\n``````\nthis is some code\n``````\n'; syncFromEditor(); await __wait(400); const btn = preview.querySelector('pre .code-copy-btn'); btn.click(); await __wait(150); const t = document.getElementById('app-toast'); return [window.__clip, btn.classList.contains('copied'), !!btn.querySelector('path'), getComputedStyle(btn).color, t && t.textContent, t && t.classList.contains('show')].join('|')"
T 'Copy: code on the clipboard, icon becomes a green tick, toast says Code Copied' $r ($r -eq "this is some code`n|true|true|rgb(46, 160, 67)|Code Copied|true")
$r = J "await __wait(2100); const btn = preview.querySelector('pre .code-copy-btn'); const t = document.getElementById('app-toast'); return [btn.classList.contains('copied'), !!btn.querySelector('rect'), t.classList.contains('show')].join('|')"
T 'After 2 seconds the copy icon and the toast go back' $r ($r -eq 'false|true|false')

# ---------- a find bar per tab ----------
$r = J "const ids = []; for (let i = 0; i < 3; i++) { addDocAndActivate(newUntitledDoc()); setLayoutMode('edit-only'); editor.value = 'alpha beta alpha ' + i; syncFromEditor(); ids.push(activeId); } window.__t = ids; return ids.length"
$hid = "findBar.classList.contains('hidden')"
$advHid = "advPane.classList.contains('hidden')"
$r = J "setActiveTab(__t[1]); openFindBar(); findInput.value = 'beta'; findInput.dispatchEvent(new Event('input')); await __wait(200); const a = [$hid, findState.matches.length]; setActiveTab(__t[0]); const b = [$hid, findInput.value, findState.matches.length]; setActiveTab(__t[2]); const c = [$hid, findInput.value]; return [...a, ...b, ...c].join('|')"
T 'Find opened on tab 2 does not appear on tabs 1 and 3' $r ($r -eq 'false|1|true||0|true|')
$r = J "openFindBar(true); findInput.value = 'alpha'; findInput.dispatchEvent(new Event('input')); await __wait(250); const a = [$hid, $advHid, findState.rows.length]; setActiveTab(__t[1]); const b = [$hid, $advHid, findInput.value]; setActiveTab(__t[0]); const c = [$hid, $advHid]; return [...a, ...b, ...c].join('|')"
T 'Advanced Find opened on tab 3 does not appear on tabs 1 and 2; tab 2 keeps its own find bar' $r ($r -eq 'false|false|1|false|true|beta|true|true')
$r = J "setActiveTab(__t[2]); const a = [$hid, $advHid, findInput.value, advToggle.checked]; setActiveTab(__t[1]); closeFindBar(); setActiveTab(__t[2]); return [...a, $hid, $advHid].join('|')"
T 'Back on tab 3 its Advanced Find is still open; closing tab 2''s find bar leaves tab 3''s open' $r ($r -eq 'false|false|alpha|true|false|false')
$r = J "const s = JSON.parse(buildSession()); const f = s.docs.map((d) => d.find ? (d.find.open ? 'open' : 'closed') + ':' + d.find.find + ':' + d.find.advanced : '-'); return f.slice(-3).join(' ')"
T 'session.json keeps each tab''s find bar' $r ($r -eq '- closed:beta:false open:alpha:true')
$r = J "const ui = JSON.parse(buildSession()).ui.find; return ['open' in ui, 'find' in ui, 'matchCase' in ui, 'paneHeight' in ui].join('|')"
T 'Shared settings (match case, pane size) are kept once, not per tab' $r ($r -eq 'false|false|true|true')
$r = J "setActiveTab(__t[0]); docs.forEach((x) => { x.findUi = null; }); restoreFindState({ open: true, advanced: false, find: 'old', matchCase: false }); const a = [$hid, findInput.value]; setActiveTab(__t[1]); return [...a, $hid].join('|')"
T 'A session from v2.0.5 (one find bar for all) opens it on the active tab only' $r ($r -eq 'false|old|true')
J "docs.forEach((x) => { x.findUi = null; }); closeFindBar(); return 1" | Out-Null

# ---------- log view ----------
$r = J "await openPath('$w\\LOG.TXT'); findState.paneHeight = 520; openFindBar(true); await __wait(300); const vis = (el) => !el.classList.contains('hidden') && el.offsetParent !== null; return [[...advHeader.querySelectorAll('.c')].filter((e) => getComputedStyle(e).display !== 'none').map((e) => e.textContent.replace(/ [▲▼]$/, '')).join(','), vis(advLevelsBtn), vis(advReadable), vis(document.getElementById('adv-log-summary'))].join('|')"
T 'LOG.TXT: columns Line #, Time (as logged), Level, Source, Review flag, Original log line; Choose levels and Readable time shown' $r ($r -eq 'Line #,Time (as logged),Level,Source,Review flag,Original log line|true|true|true')
$r = J "return document.getElementById('adv-log-summary').textContent"
T 'Summary of the entries by level' $r ($r -eq 'LOG.TXT · Recording log (LOG.TXT) · 12 entries: 0 errors, 3 warnings, 4 info, 2 debug, 2 events/other. Explicit error and warning levels are not a diagnosis.')
$row = "(n) => { const el = [...advRows.querySelectorAll('.adv-row')].find((x) => x.querySelector('.c-line').textContent === String(n)); return el ? [...el.querySelectorAll('.c')].filter((e) => getComputedStyle(e).display !== 'none').map((e) => e.textContent).join(' ¦ ') : 'none'; }"
$r = J "const row = $row; const a = [row(3), row(7), row(10)]; advBody.scrollTop = 99999; renderGrid(); a.push(row(12)); advBody.scrollTop = 0; renderGrid(); return a.join(' // ')"
T 'Rows: level, source and review flag as in the monitoring tool' $r ($r -eq '3 ¦ 20261029T100159 ¦ warning ¦ sys ¦ Explicit log severity ¦ 20261029T100159 sys:warning Field calibration checksum incorrect // 7 ¦ 20261029T100202 ¦ info ¦ sys ¦ Review keyword ¦ 20261029T100202 sys:info No SETUP.INI found, file missing // 10 ¦ 20261102T162553 ¦ event ¦ Event code E12 · event ¦  ¦ E12;20261102T162553;event Device powered up on USB // 12 ¦  ¦ other ¦ Unclassified log line ¦  ¦ free text with no time')
$r = J "const row = $row; advReadable.click(); await __wait(50); const a = row(1); advReadable.click(); await __wait(50); return a + ' // ' + row(1)"
T 'Readable time: 20261029T100158 shows as 2026-10-29 10:01:58, and back' $r ($r -eq '1 ¦ 2026-10-29 10:01:58 ¦ info ¦ sys ¦  ¦ 20261029T100158 sys:info Logger : Started. // 1 ¦ 20261029T100158 ¦ info ¦ sys ¦  ¦ 20261029T100158 sys:info Logger : Started.')
$r = J "advLevelsBtn.click(); await __wait(50); const pop = document.getElementById('adv-levels-pop'); const labels = [...pop.querySelectorAll('label')].map((l) => l.firstChild.nextSibling.textContent.trim()).join(','); const open = !pop.classList.contains('hidden'); const box = pop.querySelector('input[data-level=Warnings]'); box.click(); await __wait(50); const rows1 = findState.rows.map((r) => r.line + 1).join(','); const stillOpen = !pop.classList.contains('hidden'); pop.querySelector('input[data-level=Events]').click(); await __wait(50); const rows2 = findState.rows.map((r) => r.line + 1).join(','); const allOff = pop.querySelector('input[data-level=All]').checked; return [labels, open, rows1, stillOpen, rows2, allOff, advLevelsBtn.textContent].join('|')"
T 'Choose levels: the list, ticking Warnings then Events lists only those (popup stays open)' $r ($r -eq 'All levels,Errors,Warnings,Info,Debug,Events,Other / unparsed,Review prompts,Bookmarks|true|3,4,6|true|3,4,6,10|false|Warnings, Events ▾')
$r = J "document.body.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })); const closed = document.getElementById('adv-levels-pop').classList.contains('hidden'); return advStatus.textContent.slice(0, 26) + '|' + closed"
T 'A click elsewhere closes the popup; status counts entries' $r ($r -eq 'Showing 4 of 12 entries.|true')
$r = J "setLogLevel('Review', true); await __wait(50); const a = findState.rows.map((r) => r.line + 1).join(','); setLogLevel('All', true); await __wait(50); return a + '|' + findState.rows.length"
T 'Review prompts: severity and review words; All levels lists everything again' $r ($r -eq '3,4,6,7,10|12')
$r = J "setLogLevel('Debug', true); advFind.value = 'GUID'; advFind.dispatchEvent(new Event('input')); await __wait(300); const a = findState.rows.map((r) => r.line + 1).join(','); document.getElementById('adv-clear-filters').click(); await __wait(100); return [a, findState.levels.has('All'), findState.rows.length, advLevelsBtn.textContent].join('|')"
T 'Levels combine with Find; Clear filters also shows all levels again' $r ($r -eq '11|true|12|Choose levels ▾')
$r = J "setLogLevel('Bookmarks', true); setBookmarks(getActive(), [4], 'Green'); await __wait(50); refreshAdvanced(); const a = findState.rows.map((r) => r.line + 1).join(','); setBookmarks(getActive(), [4], null); setLogLevel('All', true); return a"
T 'Bookmarks level lists the bookmarked lines' $r ($r -eq '5')
$r = J "findState.sortKey = 'level'; findState.sortDir = 1; refreshAdvanced(); const a = findState.rows.slice(0, 4).map((r) => r.line + 1).join(','); findState.sortKey = 'line'; refreshAdvanced(); return a"
T 'Sort by Level (empty values last)' $r ($r -eq '2,11,10,1')

$r = J "await openPath('$w\\notes.txt'); openFindBar(true); await __wait(300); return [[...advHeader.querySelectorAll('.c')].filter((e) => getComputedStyle(e).display !== 'none').map((e) => e.textContent.replace(/ [▲▼]$/, '')).join(','), advLevelsBtn.offsetParent === null, advReadable.offsetParent === null].join('|')"
T 'notes.txt (no "log" in the name): the usual Advanced Find columns, no log controls' $r ($r -eq 'Line #,Time,Text|true|true')
$r = J "await openPath('$w\\app.log'); openFindBar(true); await __wait(300); const pop = document.getElementById('adv-levels-pop'); advLevelsBtn.click(); await __wait(50); const labels = [...pop.querySelectorAll('input')].map((i) => i.dataset.level).join(','); advLevelsBtn.click(); const row = $row; return [labels, document.getElementById('adv-log-summary').textContent, row(1), row(2)].join(' // ')"
T 'A detailed .log: Trace in the levels, logger as Source' $r ($r -eq 'All,Errors,Warnings,Info,Debug,Trace,Other,Review,Bookmarks // app.log · Application log (time [thread] LEVEL logger) · 2 entries: 1 errors, 0 warnings, 0 info, 0 debug, 1 trace, 0 other. Explicit error and warning levels are not a diagnosis. // 1 ¦ 2026-10-29 10:01:58,123 ¦ trace ¦ App.Start ¦  ¦ main ¦ 2026-10-29 10:01:58,123 [main] TRACE App.Start - booting // 2 ¦ 2026-10-29 10:01:59,001 ¦ error ¦ App.Db ¦ Explicit log severity ¦ main ¦ 2026-10-29 10:01:59,001 [main] ERROR App.Db - connection failed')
$r = J "await openPath('$w\\day_log.txt'); openFindBar(true); await __wait(300); const row = $row; return [advLevelsBtn.offsetParent !== null, row(1), row(2)].join(' // ')"
T 'day_log.txt (a .txt with "log" as a word of the name, other format): level found near the time' $r ($r -eq 'true // 1 ¦ 2026-10-29 10:01:58 ¦ warning ¦  ¦ Explicit log severity ¦ 2026-10-29 10:01:58 WARN disk nearly full // 2 ¦ 2026-10-29 10:02:00 ¦ info ¦  ¦  ¦ 2026-10-29 10:02:00 INFO ok')
$r = J "const log = docs.find((d) => d.path && d.path.endsWith('LOG.TXT')); setActiveTab(log.id); await __wait(200); const a = [findBar.classList.contains('hidden'), advToggle.checked, advLevelsBtn.offsetParent !== null]; setLogLevel('Warnings', true); advReadable.click(); const notes = docs.find((d) => d.path && d.path.endsWith('notes.txt')); setActiveTab(notes.id); const b = [findState.levels.has('All'), advReadable.checked]; setActiveTab(log.id); const c = [findState.levels.has('Warnings'), advReadable.checked, findState.rows.length]; return [...a, ...b, ...c].join('|')"
T 'Levels and Readable time belong to the tab too' $r ($r -eq 'false|true|true|true|false|true|true|3')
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
