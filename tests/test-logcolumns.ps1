param([string]$Exe)
# Log view, steps 2 and 3: each layout's own fields as columns (chosen on a right-click of the
# headings, remembered per layout), sorting and filtering on them, and your own layouts written in
# the New layout dialog (pattern, time format, level words, file names), with import / export.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\worklogcolumns"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
Copy-Item "$PSScriptRoot\..\samples\logs\*.log" $work
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText("$work\rec_device.txt", "[04.12.2026 08:01:02] REC-7 I: Recording started`r`n[04.12.2026 08:01:05] REC-7 W: Battery 18%`r`n  check the charger`r`n[04.12.2026 08:02:10] REC-9 E: Upload failed`r`n[04.12.2026 08:03:00] REC-7 X: Odd level`r`n", $utf8)
[IO.File]::WriteAllText("$work\other.txt", "[04.12.2026 08:01:02] REC-7 I: Recording started`r`n", $utf8)
$w = $work.Replace('\', '\\')

$open = "async (f) => { await openPath('$w\\' + f); openFindBar(true); await __wait(300); return getActive(); }"
$heads = "() => [...advHeader.querySelectorAll('[data-sort]')].map((e) => e.dataset.sort).filter((k) => k !== 'file').join(',')"
$cells = "(n) => { const r = [...advRows.querySelectorAll('.adv-row')].find((x) => findState.rows[+x.dataset.i].line === n - 1); return r ? [...r.querySelectorAll('.c')].map((e) => e.textContent).join(' ¦ ') : 'no row'; }"
$device = "{ id: 'u:dev1', name: 'Device', pattern: '[{time}] {device} {level}: {message}', timeFormat: 'dd.MM.yyyy HH:mm:ss', levels: 'E=error, W=warning, I=info', unmatched: 'continue', files: '*_device.txt' }"

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); findState.paneHeight = 560; return 1" | Out-Null

# ---------- step 2: the layouts' own columns ----------
$r = J "const open = $open; const heads = $heads; const out = []; for (const f of ['1-syslog.log', '2-web-access.log', '3-app-json.log', '4-java-service.log', '5-iis-w3c.log', '6-windows-events.csv.log']) { await open(f); out.push(heads()); } return out.join(' // ')"
T 'Each layout shows its own fields as columns' $r ($r -eq 'line,time,level,source,review,f_host,f_pid,text // line,time,level,source,review,f_method,f_url,f_status,f_bytes,text // line,time,level,source,review,f_user,f_ip,f_request_id,f_dependency,text // line,time,level,source,review,f_thread,text // line,time,level,source,review,f_cs-method,f_cs-uri-stem,f_sc-status,f_time-taken,text // line,time,level,source,review,f_Event_ID,f_Task_Category,text')
$r = J "const open = $open; const cells = $cells; await open('2-web-access.log'); findState.readableTime = true; renderGrid(); const a = cells(11); await open('4-java-service.log'); renderGrid(); const b = cells(9); return a.split(' ¦ ').slice(5, 9).join(' ¦ ') + ' // ' + b.split(' ¦ ').slice(3, 6).join(' ¦ ')"
T 'Field cells: method, URL, status, bytes; a stack-trace line leaves them empty' $r ($r -eq 'PUT ¦ /api/v2/studies/88413/notes ¦ 500 ¦ 312 // ↳ part of line 8 ¦ Explicit log severity ¦ ')
$r = J "const open = $open; await open('2-web-access.log'); findState.sortKey = 'f_bytes'; findState.sortDir = -1; refreshAdvanced(); const a = findState.rows.slice(0, 4).map((r) => logCellValue(r.doc, r.line, 'f_bytes')).join(','); findState.sortDir = 1; refreshAdvanced(); const b = findState.rows.slice(0, 3).map((r) => logCellValue(r.doc, r.line, 'f_bytes')).join(','); findState.sortKey = 'line'; refreshAdvanced(); return a + ' / ' + b"
T 'Sorting on a field puts numbers in order (48211 before 5123, empty last)' $r ($r -eq '431984113,48211,5123,312 / 0,0,17')

# ---------- column filters ----------
$r = J "const open = $open; await open('2-web-access.log'); addColumnFilter('f_status', 'Status', '200', false); addColumnFilter('f_status', 'Status', '503', false); await __wait(200); const a = findState.rows.map((r) => r.line + 1).join(','); addColumnFilter('source', 'Source', '198.51.100.23', true); await __wait(200); const b = findState.rows.map((r) => r.line + 1).join(','); const chips = document.getElementById('adv-col-filters').textContent; return a + ' / ' + b + ' / ' + chips"
T 'Column filters: Status 200 or 503, then not this client; shown as chips' $r ($r -eq '1,3,7,8,9,10,12 / 1,3,7,12 / Column filters:Status = “200”✕Status = “503”✕Source ≠ “198.51.100.23”✕')
$r = J "const s = JSON.parse(buildSession()).docs.find((x) => x.path && x.path.endsWith('2-web-access.log')).find.colFilters.length; document.querySelector('#adv-col-filters button[data-n=\'2\']').click(); await __wait(200); const a = findState.rows.length; advClearFilters.click(); await __wait(200); return [s, a, findState.colFilters.length, findState.rows.length, document.getElementById('adv-col-filters').classList.contains('hidden')].join('|')"
T 'Kept with the tab; ✕ removes one, Clear filters removes all' $r ($r -eq '3|7|0|13|true')
$r = J "const open = $open; const d = await open('4-java-service.log'); addColumnFilter('f_thread', 'Thread', logCellValue(d, 7, 'f_thread'), false); await __wait(200); const a = findState.rows.map((r) => r.line + 1).join(','); advClearFilters.click(); await __wait(100); return logCellValue(d, 7, 'f_thread') + ' ' + a"
T 'Filtering on a thread keeps the stack trace of its entries' $r ($r -eq 'pool-1-thread-3 7,8,9,10,11,12,13,14,15,16,17,18,19,20')

# ---------- right-click menus ----------
$r = J "const open = $open; await open('2-web-access.log'); refreshAdvanced(); await __wait(100); const row = [...advRows.querySelectorAll('.adv-row')].find((x) => findState.rows[+x.dataset.i].line === 10); const cell = row.querySelector('[data-col=\'f_status\']'); const rc = cell.getBoundingClientRect(); row.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 2, clientX: rc.left + 5, clientY: rc.top + 5 })); const cell2 = [...advRows.querySelectorAll('.adv-row')].find((x) => findState.rows[+x.dataset.i].line === 10).querySelector('[data-col=f_status]'); cell2.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: rc.left + 5, clientY: rc.top + 5 })); await __wait(200); const t = document.getElementById('ctx-menu').innerText; hideContextMenu(); const l = t.split(String.fromCharCode(10)).find((x) => x.includes('Filter by')); return l ? l.slice(l.indexOf('Filter by')).trim() : 'none: ' + t.slice(0, 200)"
T 'Row menu on a Status cell: Filter by Status “500”' $r ($r -like 'Filter by Status “500”*')
$r = J "const h = advHeader.querySelector('[data-sort=\'f_url\']'); const rc = h.getBoundingClientRect(); h.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: rc.left + 5, clientY: rc.top + 5 })); await __wait(200); const t = document.getElementById('ctx-menu').innerText.replace(/\s+/g, ' '); hideContextMenu(); return t"
T 'Heading menu lists the columns to tick, message only, and going back' $r ($r -like '*COLUMNS · WEB SERVER ACCESS LOG*Time (as logged)*Level*Source*Review flag*Client*User*Method*URL*Protocol*Status*Bytes*Referrer*User agent*Duration*Last column: the message only*Columns this layout starts with*')
$r = J "const heads = $heads; const cells = $cells; setLogColumn('web', 'review', false); setLogColumn('web', 'f_agent', true); await __wait(100); const a = heads(); findState.colPrefs.web.message = true; refreshAdvanced(); await __wait(100); const b = cells(4).split(' ¦ ').pop(); const hdr = advHeader.querySelector('[data-sort=\'text\']').textContent; const saved = JSON.stringify(captureFindState().colPrefs.web); return a + ' / ' + b + ' / ' + hdr + ' / ' + saved"
T 'Columns hidden / shown and message only, remembered for the layout' $r ($r -eq 'line,time,level,source,f_method,f_url,f_status,f_bytes,f_agent,text / GET /wp-login.php HTTP/1.1 404 / Message / {"show":["f_agent"],"hide":["review"],"message":true}')
$r = J "const rows = findState.rows.slice(0, 1); copyRows(rows, 'table'); const t = window.__clip.split(String.fromCharCode(9)); delete findState.colPrefs.web; refreshAdvanced(); return t.length + '|' + t.slice(0, 9).join('|') + '|' + t[10].slice(0, 20)"
T 'Copy as table: the columns shown' $r ($r -eq '11|1|2026-12-04 08:01:12|2-web-access.log|info|192.0.2.10|GET|/portal/login|200|5123|192.0.2.10 - - [04/D')
$r = J "const open = $open; await open('5-iis-w3c.log'); findState.paneHeight = 560; applyAdvancedVisibility(); await __wait(200); return [advBody.scrollWidth > advBody.clientWidth || parseInt(advGrid.style.getPropertyValue('--grid-min')) <= advBody.clientWidth, parseInt(advGrid.style.getPropertyValue('--grid-min')) > 1000].join('|')"
T 'Many columns: the list scrolls sideways instead of squeezing them' $r ($r -eq 'true|true')

# ---------- step 3: your own layouts ----------
$r = J "settings.logLayouts = [$device]; layoutsVersion++; const open = $open; const d = await open('rec_device.txt'); findState.readableTime = true; const i = await layoutRunsSettled(d); const rows = [1, 2, 3, 4, 5].map((n) => [timeCellText({ doc: d, line: n - 1 }), i.level[n - 1], i.source[n - 1], logCellValue(d, n - 1, 'f_device'), i.msgs[n - 1].trim()].join(' ¦ ')); return [d.lang + ' ' + isLogDoc(d) + ' ' + i.layout + ' ' + i.entries].concat(rows).join(' // ')"
T 'Your layout: chosen by file name, time format, level words, a field, a continuation line' $r ($r -eq 'plaintext true u:dev1 4 // 2026-12-04 08:01:02 ¦ info ¦  ¦ REC-7 ¦ Recording started // 2026-12-04 08:01:05 ¦ warning ¦  ¦ REC-7 ¦ Battery 18% //  ¦ warning ¦ ↳ part of line 2 ¦ REC-7 ¦ check the charger // 2026-12-04 08:02:10 ¦ error ¦  ¦ REC-9 ¦ Upload failed // 2026-12-04 08:03:00 ¦ info ¦  ¦ REC-7 ¦ Odd level')
$r = J "const heads = $heads; const d = getActive(); const a = heads(); const opts = [...advLayout.options].map((o) => o.textContent); const c = lineTimes(d); const range = parseRange('2026-12-04 08:01:04', '2026-12-04 08:02:30', c); advFrom.value = '2026-12-04 08:01:04'; advTo.value = '2026-12-04 08:02:30'; refreshAdvanced(); const rows = findState.rows.map((r) => r.line + 1).join(','); advClearFilters.click(); return a + ' / ' + opts.slice(0, 1).concat(opts.slice(9)).join(';') + ' / ' + rows"
T 'Its fields as columns; listed under Layout with New / Edit / Import / Export; From / To use its times' $r ($r -eq 'line,time,level,source,review,f_device,text / Auto;Device;New layout…;Edit “Device”…;Import layouts…;Export your layouts… / 2,3,4')
$r = J "const open = $open; const d = await open('other.txt'); return [isLogDoc(d), logLayoutChoice(d)].join('|')"
T 'Other files are not taken over by the layout' $r ($r -eq 'false|auto')

# ---------- the dialog ----------
$r = J "const open = $open; await open('4-java-service.log'); advLayout.value = '__new'; advLayout.dispatchEvent(new Event('change')); await __wait(400); const q = (s) => document.querySelector('.layout-dlg ' + s); return [!!q('#ld-name'), q('#ld-pattern').value, q('#ld-sample').value.split('\n').length, q('#ld-fit').textContent, advLayout.value].join(' | ')"
T 'New layout: sample lines from the tab, a first guess at the pattern, a preview' $r ($r -eq 'true | {time} [{thread}] {level}  {source} - {message} | 8 | 8 of 8 sample lines fit the pattern. | auto')
$r = J "const q = (s) => document.querySelector('.layout-dlg ' + s); const set = (s, v) => { q(s).value = v; q(s).dispatchEvent(new Event('input', { bubbles: true })); }; set('#ld-pattern', '{time} [{bad name}] {message}'); await __wait(300); const a = q('#ld-error').textContent; set('#ld-pattern', '{time} [{thread}] {level} {logger} - {message}'); set('#ld-time', 'dd-MM-yyyy HH:mm:ss.fff'); await __wait(300); const b = q('#ld-error').classList.contains('hidden'); const th = [...q('#ld-preview').querySelectorAll('th')].map((e) => e.textContent).join(','); const first = [...q('#ld-preview').querySelectorAll('tbody tr:first-child td')].map((e) => e.textContent).slice(1, 3).join(','); q('#ld-save').click(); await __wait(200); const c = q('#ld-error').textContent; set('#ld-name', 'Device'); await __wait(300); q('#ld-save').click(); await __wait(200); const dup = q('#ld-error').textContent; return [a, b, th, first, c, dup].join(' | ')"
T 'Dialog: pattern errors, the preview with the time read, a name is needed and must be new' $r ($r -eq '⚠ "{bad name}" is not a field: use letters, digits and _ (for example {time}, {thread_id}), or {*} to skip text. | true | ,Time,Level,Source,thread,logger,Message | 2026-12-04 08:00:00,120,info | ⚠ Give the layout a name. | ⚠ You already have a layout called “Device”.')
$r = J "const q = (s) => document.querySelector('.layout-dlg ' + s); q('#ld-name').value = 'Scoring service'; q('#ld-save').click(); await __wait(300); const d = getActive(); const mine = customLayouts().map((x) => x.name).join(','); const i = await layoutRunsSettled(d); return [!document.querySelector('.layout-dlg'), mine, findState.logLayout === customLayouts()[1].id, i.layout === customLayouts()[1].id, logCellValue(d, 0, 'f_logger'), i.level[7], i.kind[8]].join('|')"
T 'Save: added to your layouts and used for this tab' $r ($r -eq 'true|Device,Scoring service|true|true|c.e.scoring.ScoringService|error|cont')

# ---------- export, import, edit, delete ----------
$r = J "dialogApi.save = async () => '$w\\layouts.json'; await exportLayouts(); const f = await invoke('cmd_read_file', { path: '$w\\layouts.json' }); const data = JSON.parse(f.content); return [data.kind, data.layouts.length, data.layouts[0].pattern].join('|')"
T 'Export writes your layouts to a file' $r ($r -eq 'notepad.md log layouts|2|[{time}] {device} {level}: {message}')
$r = J "const id = customLayouts()[1].id; openLayoutDialog(id); await __wait(300); const t = document.querySelector('#ld-title').textContent; document.querySelector('#ld-delete').click(); await __wait(300); return [t, customLayouts().length, findState.logLayout, (await layoutRunsSettled(getActive())).layout, !document.querySelector('.layout-dlg')].join('|')"
T 'Edit, then Delete: the tab goes back to Auto' $r ($r -eq 'Edit log layout|1|auto|java|true')
$r = J "settings.logLayouts = [{ ...settings.logLayouts[0], pattern: 'changed {message}' }]; layoutsVersion++; dialogApi.open = async () => '$w\\layouts.json'; await importLayouts(); return customLayouts().map((x) => x.name + '=' + x.pattern).join(' ; ')"
T 'Import: same name replaces, new names are added' $r ($r -eq 'Device=[{time}] {device} {level}: {message} ; Scoring service={time} [{thread}] {level} {logger} - {message}')
$r = J "let e1 = ''; try { applyImportedLayouts({ kind: 'settings' }); } catch (e) { e1 = e.message; } return e1"
T 'Import of another file says so' $r ($r -eq 'This is not a notepad.md log layouts file.')

# ---------- kept after a restart ----------
J "const open = $open; await open('2-web-access.log'); setLogColumn('web', 'f_referrer', true); await saveSessionNow(); return 1" | Out-Null
Stop-App
Start-App $Exe $null -KeepSession
J "window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null
$r = J "await __wait(500); return [customLayouts().map((x) => x.name).join(','), JSON.stringify((findState.colPrefs.web || {}).show)].join(' | ')"
T 'Your layouts and column choices are kept after a restart' $r ($r -eq 'Device,Scoring service | ["f_referrer"]')
J "settings.logLayouts = []; layoutsVersion++; findState.colPrefs = {}; await saveSessionNow(); return 1" | Out-Null
$r = J "return [!!window.__initError, (window.__msgs || []).length].join('|')"
T 'No start-up error or unexpected message' $r ($r -eq 'false|0')
} finally { Stop-App }
$results | Format-Table -AutoSize -Wrap | Out-String -Width 300
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
