param([string]$Exe)
# The log view reads other layouts: syslog, web access logs, JSON lines, log4j-style application
# logs with stack traces, IIS / W3C and CSV exports with a Level column (samples\logs).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workloglayouts"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
Copy-Item "$PSScriptRoot\..\samples\logs\*.log" $work
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText("$work\epoch.log", '{"time":1796372041,"level":30,"name":"svc","msg":"started"}' + "`n" + '{"time":1796372042123,"level":50,"name":"svc","msg":"boom"}' + "`n", $utf8)
[IO.File]::WriteAllText("$work\us_log.txt", "12/24/2026 11:30:00 PM ERROR late`r`n03/04/2026 01:00:00 AM INFO early`r`n", $utf8)
$w = $work.Replace('\', '\\')

# One line per row: line | time | level | source | review
$open = "async (f) => { await openPath('$w\\' + f); openFindBar(true); findState.readableTime = true; await __wait(300); return getActive(); }"
$row = "(d, n) => { const i = logInfo(d); return [n, timeCellText({ doc: d, line: n - 1 }), i.level[n - 1], i.source[n - 1], i.review[n - 1]].join(' ¦ '); }"
$sum = "(d) => { const i = logInfo(d); const k = i.counts; return [i.layout, i.entries, k.error, k.warning, k.info, k.debug, k.trace, k.other].join(','); }"

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; clipboard.writeText = async (t) => { window.__clip = t; }; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); return 1" | Out-Null

$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('1-syslog.log'); return [sum(d), row(d, 1), row(d, 5), row(d, 8), row(d, 13), row(d, 15), row(d, 20)].join(' // ')"
T 'Syslog: priorities and level words as levels, program as Source, readable time, year rolls over' $r ($r -eq 'syslog,20,3,2,15,0,0,0 // 1 ¦ 2026-12-04 08:14:02 ¦ info ¦ systemd ¦  // 5 ¦ 2026-12-04 08:14:06 ¦ warning ¦ recorder-agent ¦ Explicit log severity // 8 ¦ 2026-12-04 08:15:31 ¦ error ¦ recorder-agent ¦ Explicit log severity // 13 ¦ 2026-12-04 08:20:44 ¦ warning ¦ kernel ¦ Explicit log severity // 15 ¦ 2026-12-04 08:22:13 ¦ error ¦ systemd ¦ Explicit log severity // 20 ¦ 2026-12-05 00:00:01 ¦ info ¦ rsyslogd ¦ ')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('2-web-access.log'); return [sum(d), row(d, 3), row(d, 4), row(d, 11)].join(' // ')"
T 'Web access log: 5xx error, 4xx warning, client and user as Source' $r ($r -eq 'web,13,2,3,8,0,0,0 // 3 ¦ 2026-12-04 08:01:19 ¦ info ¦ 192.0.2.10 · jsmith ¦  // 4 ¦ 2026-12-04 08:02:03 ¦ warning ¦ 203.0.113.77 ¦ Explicit log severity // 11 ¦ 2026-12-04 08:06:02 ¦ error ¦ 192.0.2.31 · mlee ¦ Explicit log severity')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('3-app-json.log'); return [sum(d), row(d, 1), row(d, 9), row(d, 12)].join(' // ')"
T 'JSON lines: level, logger and time fields' $r ($r -eq 'json,12,3,1,6,1,1,0 // 1 ¦ 2026-12-04 08:00:00,112 ¦ info ¦ api.server ¦  // 9 ¦ 2026-12-04 08:07:30,000 ¦ trace ¦ scheduler ¦  // 12 ¦ 2026-12-04 08:12:15,330 ¦ fatal ¦ db.pool ¦ Explicit log severity')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('epoch.log'); return [sum(d), row(d, 1), row(d, 2)].join(' // ')"
T 'JSON lines with numeric levels and times in seconds / milliseconds' $r ($r -eq 'json,2,1,0,1,0,0,0 // 1 ¦ 2026-12-04 08:14:01 ¦ info ¦ svc ¦  // 2 ¦ 2026-12-04 08:14:02,123 ¦ error ¦ svc ¦ Explicit log severity')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('4-java-service.log'); return [sum(d), row(d, 1), row(d, 8), row(d, 9), row(d, 19), row(d, 20)].join(' // ')"
T 'Application log with day-first dates; a stack trace belongs to its error' $r ($r -eq 'java,13,1,2,7,1,2,0 // 1 ¦ 2026-12-04 08:00:00,120 ¦ info ¦ c.e.scoring.ScoringService ¦  // 8 ¦ 2026-12-04 08:04:09,655 ¦ error ¦ c.e.scoring.engine.SignalReader ¦ Explicit log severity // 9 ¦  ¦ error ¦ ↳ part of line 8 ¦ Explicit log severity // 19 ¦  ¦ error ¦ ↳ part of line 8 ¦ Explicit log severity // 20 ¦ 2026-12-04 08:04:09,660 ¦ warning ¦ c.e.scoring.queue.JobQueue ¦ Explicit log severity')
$r = J "setLogLevel('Errors', true); refreshAdvanced(); await __wait(100); const a = findState.rows.map((r) => r.line + 1).join(','); setLogLevel('All', true); return a"
T 'Errors lists the error with its stack trace' $r ($r -eq '8,9,10,11,12,13,14,15,16,17,18,19')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('5-iis-w3c.log'); return [sum(d), row(d, 1), row(d, 7), row(d, 11), row(d, 17)].join(' // ')"
T 'IIS / W3C: columns from #Fields, sc-status as level, # lines are headers' $r ($r -eq 'w3c,10,2,2,6,0,0,0 // 1 ¦  ¦  ¦  ¦  // 7 ¦ 2026-12-04 08:01:40 ¦ info ¦ 192.0.2.10 · EXAMPLE\jsmith ¦  // 11 ¦ 2026-12-04 08:06:02 ¦ error ¦ 192.0.2.31 · EXAMPLE\mlee ¦ Explicit log severity // 17 ¦ 2026-12-04 09:00:12 ¦ error ¦ 198.51.100.23 ¦ Explicit log severity')
$r = J "const open = $open; const row = $row; const sum = $sum; const d = await open('6-windows-events.csv.log'); return [sum(d), row(d, 2), row(d, 5), row(d, 7), row(d, 11), row(d, 14)].join(' // ')"
T 'CSV export: Level column, US dates with AM/PM, quoted messages over several lines' $r ($r -eq 'csv,9,3,2,4,0,0,0 // 2 ¦ 2026-12-04 08:00:01 ¦ info ¦ Service Control Manager · 7036 ¦  // 5 ¦ 2026-12-04 08:04:09 ¦ error ¦ ScoringService · 2004 ¦ Explicit log severity // 7 ¦  ¦ error ¦ ↳ part of line 5 ¦ Explicit log severity // 11 ¦ 2026-12-04 12:01:05 ¦ error ¦ Application Error · 1000 ¦ Explicit log severity // 14 ¦ 2026-12-04 12:01:30 ¦ critical ¦ Microsoft-Windows-Kernel-Power · 41 ¦ Explicit log severity')
$r = J "const open = $open; const row = $row; const d = await open('us_log.txt'); return [row(d, 1), row(d, 2)].join(' // ')"
T 'Numeric dates: a month over 12 and AM/PM decide month-first' $r ($r -eq '1 ¦ 2026-12-24 23:30:00 ¦ error ¦  ¦ Explicit log severity // 2 ¦ 2026-03-04 01:00:00 ¦ info ¦  ¦ ')

# ---------- the Layout list, summary, Readable time off ----------
$r = J "const open = $open; const d = await open('4-java-service.log'); await __wait(100); const opts = [...advLayout.options].map((o) => o.value).join(','); const first = advLayout.options[0].textContent; const vis = advLayout.offsetParent !== null; const s = document.getElementById('adv-log-summary').textContent.split(' · ').slice(0, 2).join(' · '); return [opts, first, vis, s].join(' | ')"
T 'Layout list: Auto (with what it found), each layout, New and Import; summary names the layout' $r ($r -eq 'auto,recording,java,syslog,web,json,w3c,csv,generic,__new,__import | Auto: Application log (time [thread] LEVEL logger) | true | 4-java-service.log · Application log (time [thread] LEVEL logger)')
$r = J "advLayout.value = 'generic'; advLayout.dispatchEvent(new Event('change')); await __wait(200); const d = getActive(); const a = [logInfo(d).layout, logInfo(d).level[8], findState.logLayout]; const s = JSON.parse(buildSession()).docs.find((x) => x.path && x.path.endsWith('4-java-service.log')); a.push(s.find && s.find.logLayout); advLayout.value = 'auto'; advLayout.dispatchEvent(new Event('change')); await __wait(200); a.push(logInfo(d).layout); return a.join('|')"
T 'Choosing a layout re-reads the log, is kept with the tab; Auto goes back' $r ($r -eq 'generic|other|generic|generic|java')
$r = J "findState.readableTime = false; renderGrid(); const d = getActive(); const a = timeCellText({ doc: d, line: 0 }); const b = (await (async () => { await openPath('$w\\1-syslog.log'); openFindBar(true); findState.readableTime = false; await __wait(300); return timeCellText({ doc: getActive(), line: 0 }); })()); return a + ' | ' + b"
T 'Readable time off: times as logged' $r ($r -eq '04-12-2026 08:00:00.120 | Dec  4 08:14:02')
$r = J "const d = getActive(); const c = lineTimes(d); const r = parseRange('08:15', '08:16', c); return [r.error || '', d.lang].join('|') + '|' + [...Array(c.lines.length).keys()].filter((i) => c.lines[i] && r.matches(i + 1, c.times[i])).map((i) => i + 1).join(',')"
T 'From / To work on syslog times' $r ($r -eq '|log|8,9,10')
$r = J "return [!!window.__initError, (window.__msgs || []).length].join('|')"
T 'No start-up error or unexpected message' $r ($r -eq 'false|0')
} finally { Stop-App }
$results | Format-Table -AutoSize -Wrap | Out-String -Width 300
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
