param([string]$Exe)
# Pack #2 workstream A: your own log layouts are untrusted input. Patterns run in layout-worker.js
# and are stopped when they stall; file-name globs match without a regex; invalid dates are not
# turned into real ones; imported layout files are checked and limited. Disposable files only.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\worklayoutsec"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
# A line that almost fits /^(\S+) ((\w+\s?)*)$/ : exponential backtracking (24 letters took 114 ms in V8, each one more doubles it).
$evil = (1..40 | ForEach-Object { "12:00 " + ('a' * 40) + '!' }) -join "`r`n"
[IO.File]::WriteAllText("$work\evil_dev.log", $evil + "`r`n", $utf8)
[IO.File]::WriteAllText("$work\good_dev.log", "12:00:01 INFO Started`r`n12:00:02 ERROR Upload failed`r`n12:00:03 WARN Battery low`r`n", $utf8)
[IO.File]::WriteAllText("$work\dates.log", "2026-02-30 10:00:00 INFO not a date`r`n2026-02-28 10:00:00 INFO a date`r`n2026-13-01 10:00:00 INFO not a month`r`n25:61:00 INFO not a time`r`n2028-02-29 23:59:59 INFO leap day`r`n", $utf8)
[IO.File]::WriteAllText("$work\big.json", '{"layouts":[' + ('"' + ('x' * (1100 * 1024)) + '"') + ']}', $utf8)
[IO.File]::WriteAllText("$work\bad.json", '{"layouts": [ {"name": "a", ', $utf8)
$items = @()
$items += '{"name":"Ok one","pattern":"{time} {level} {message}"}'
$items += '{"name":"Bad regex","pattern":"/(?<time>[/"}'
$items += '{"name":"No fields","pattern":"just text"}'
$items += '{"name":42,"pattern":"{time} {message}"}'
$items += '{"name":"Long","pattern":"{time} ' + ('x' * 2100) + ' {message}"}'
$items += '{"name":"Proto","pattern":"{__proto__} {message}","__proto__":{"polluted":"yes"},"constructor":{"prototype":{"polluted":"yes"}}}'
$items += '{"name":"<img src=x onerror=window.__xss=1>","pattern":"{time} {level} {message}","timeFormat":"<b>yyyy</b>"}'
$items += '"a string"'
$items += 'null'
$items += '[1,2]'
[IO.File]::WriteAllText("$work\mixed.json", '{"kind":"notepad.md log layouts","version":1,"layouts":[' + ($items -join ',') + ']}', $utf8)
$many = (1..250 | ForEach-Object { '{"name":"L' + $_ + '","pattern":"{time} {message}"}' }) -join ','
[IO.File]::WriteAllText("$work\many.json", '{"layouts":[' + $many + ']}', $utf8)
$w = $work.Replace('\', '\\')

$open = "async (f) => { await openPath('$w\\' + f); openFindBar(true); await __wait(300); return getActive(); }"
# Largest gap between timer ticks over ms milliseconds: how long the window's thread was blocked.
$gap = "(ms) => new Promise((res) => { let last = performance.now(); let max = 0; const t = setInterval(() => { const n = performance.now(); max = Math.max(max, n - last); last = n; }, 10); setTimeout(() => { clearInterval(t); res(Math.round(max)); }, ms); })"

try {
Start-App $Exe $null
J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true; window.__wait = (ms) => new Promise((r) => setTimeout(r, ms)); window.__flash = []; const f0 = flashFindStatus; flashFindStatus = (m) => { window.__flash.push(String(m)); return f0(m); }; return 1" | Out-Null

# ---------- file-name globs ----------
$r = J "settings.logLayouts = [{ id: 'u:g1', name: 'Glob', pattern: '{time} {message}', files: '*a*a*a*a*a*a*a*a*b' }]; layoutsVersion++; const name = 'C:\\x\\' + 'a'.repeat(200) + '.log'; const t0 = performance.now(); const a = layoutForFile(name); const ms = performance.now() - t0; return [a, ms < 50, layoutForFile('C:\\x\\aaaaaaaab'), layoutForFile('C:\\x\\AXAYAZAAAAAB')].join('|')"
T 'Glob *a*a*a*a*a*a*a*a*b on a 200-letter name: no match, under 50 ms (the regex took over a minute at 60)' $r ($r -eq '|true|u:g1|u:g1')
$r = J "const g = (p, s) => globMatch(p, s); return [g('*.log', 'x.LOG'), g('rec?.txt', 'rec1.txt'), g('rec?.txt', 'rec.txt'), g('*', ''), g('a*', 'a'), g('*_device.txt', 'x_device.txt.bak'), g('[x].log', '[x].log'), g('a.b', 'aXb')].join('|')"
T 'Globs: * and ? only, case ignored, other characters as written' $r ($r -eq 'true|true|false|true|true|false|true|false')

# ---------- dates ----------
$r = J "const c = { lines: [] }; const s = (t) => { const x = findStamp(t, c); return x ? new Date(x.t).toISOString().slice(0, 19) : 'none'; }; return [s('2026-02-30 10:00:00 x'), s('2026-02-28 10:00:00 x'), s('2026-13-01 10:00:00 x'), s('2026-01-01 24:00:00 x'), s('2026-01-01 23:60:00 x'), s('2028-02-29 23:59:59 x'), s('2027-02-29 00:00:00 x'), s('04/Dec/2026:08:01:12 +0000'), s('31/Apr/2026:08:01:12 +0000')].join('|')"
T 'Invalid dates and times are not rolled over into real ones' $r ($r -eq 'none|2026-02-28T10:00:00|none|none|none|2028-02-29T23:59:59|none|2026-12-04T08:01:12|none')
$r = J "const open = $open; const d = await open('dates.log'); const c = lineTimes(d); return c.stamps.slice(0, 5).map((s) => s || '-').join('|')"
T 'In a log: lines with impossible dates get no time stamp of their own' $r ($r -eq '-|2026-02-28 10:00:00|-|-|2028-02-29 23:59:59')
$r = J "const tf = compileTimeFormat('dd.MM.yyyy HH:mm:ss'); return [tf.parse('30.02.2026 10:00:00'), tf.parse('28.02.2026 10:00:00') !== null, tf.parse('01.01.2026 25:00:00')].join('|')"
T 'Custom time formats: invalid dates are not read' $r ($r -eq '|true|')
$r = J "const c = lineTimes(getActive()); const a = parseBound('2026-02-30', false, c); const b = parseBound('2026-02-28', false, c); return [!!a.error, b.kind].join('|')"
T 'From / To: an impossible date is an error, not the next month' $r ($r -eq 'true|time')

# ---------- a pattern that never ends ----------
$r = J "settings.logLayouts = [{ id: 'u:evil', name: 'Evil', pattern: '/^(?<time>\\S+) (?<message>(\\w+\\s?)*)$/', files: 'evil_*.log' }]; layoutsVersion++; window.__flash = []; const open = $open; const gap = $gap; const t0 = performance.now(); const d = await open('evil_dev.log'); const g = gap(4000); const first = logInfo(d); const blocked = await g; const info = await layoutRunsSettled(d, 10000); const took = Math.round(performance.now() - t0); return [first.layout, info.layout, info.customId, /was stopped/.test(info.note), blocked < 250, took < 8000, window.__flash.some((m) => /Evil.*was stopped/.test(m)), info.entries].join('|') + ' (blocked ' + blocked + ' ms, stopped after ' + took + ' ms)'"
T 'A catastrophic regex is stopped in its worker; the window stays responsive; read as Other with a note' $r ($r -like 'generic|generic|u:evil|true|true|true|true|40 *')
$r = J "updateLogSummary(); return advLogSummary.textContent.slice(0, 120)"
T 'The summary line says the layout was stopped' $r ($r -like '(*Evil* was stopped: one line took over 2 seconds; read as Other)*')
$r = J "const d = getActive(); const c = layoutRunText.get(d); const t0 = performance.now(); logInfo(d); const ms = performance.now() - t0; return [[...c.layoutRuns.values()].every((j) => j.status !== 'running'), ms < 200].join('|')"
T 'Once stopped it is not started again for the same text' $r ($r -eq 'true|true')
$r = J "settings.logLayouts = [{ id: 'u:evil', name: 'Evil', pattern: '/^(?<time>\\S+) (?<level>[A-Z]+) (?<message>.*)/', files: 'evil_*.log;good_*.log' }]; layoutsVersion++; const open = $open; const d = await open('good_dev.log'); const info = await layoutRunsSettled(d); return [info.layout, info.note, info.level.slice(0, 3).join(','), info.msgs[1]].join('|')"
T 'After fixing the pattern, the next analysis uses it' $r ($r -eq 'u:evil||info,error,warning|Upload failed')
$r = J "settings.logLayouts = [{ id: 'u:poly', name: 'Poly', pattern: '{a}:{b}:{c} {message}', files: '' }]; layoutsVersion++; const d = getActive(); findState.logLayout = 'u:poly'; d.content = 'x:'.repeat(1500) + '\n' + d.content; const gap = $gap; const g = gap(3000); const info = await layoutRunsSettled(d, 10000); const blocked = await g; findState.logLayout = 'auto'; return [info.layout === 'u:poly' || /stopped/.test(info.note), blocked < 250].join('|') + ' (' + (info.note || 'read') + ', blocked ' + blocked + ' ms)'"
T 'A placeholder pattern on a long line without a fit: no blocking either way' $r ($r -like 'true|true *')

# ---------- the dialog ----------
$r = J "const open = $open; await open('evil_dev.log'); openLayoutDialog(null); await __wait(200); const q = (s) => document.querySelector('.layout-dlg ' + s); const set = (s, v) => { q(s).value = v; q(s).dispatchEvent(new Event('input', { bubbles: true })); }; const gap = $gap; set('#ld-name', 'Stuck'); set('#ld-pattern', '/^(?<time>\\S+) (?<message>(\\w+\\s?)*)$/'); const g = gap(3500); const blocked = await g; const err = q('#ld-error').textContent; q('#ld-save').click(); await __wait(100); const err2 = q('#ld-error').textContent; const n = customLayouts().length; closeLayoutDialog(); return [/stopped/.test(err), blocked < 250, /stopped on the sample lines/.test(err2), n].join('|') + ' (blocked ' + blocked + ' ms)'"
T 'Dialog preview: the pattern is stopped, the window stays responsive, Save refuses it' $r ($r -like 'true|true|true|1 *')

# ---------- importing layouts ----------
J "settings.logLayouts = [{ id: 'u:keep', name: 'Keep', pattern: '{time} {level} {message}' }]; layoutsVersion++; return 1" | Out-Null
$imp = "async (f) => { window.__flash = []; dialogApi.open = async () => '$w\\' + f; await importLayouts(); return window.__flash.join(' / '); }"
$r = J "const imp = $imp; const a = await imp('bad.json'); const b = await imp('big.json'); const c = await imp('missing.json'); return [/not valid JSON.*not changed/.test(a), /over 1 MB.*not changed/.test(b), /Import failed.*not changed/.test(c), customLayouts().map((x) => x.name).join(',')].join('|')"
T 'Import: invalid JSON, a file over 1 MB and a missing file are refused; layouts unchanged' $r ($r -eq 'true|true|true|Keep')
$r = J "const bad = []; for (const v of [null, 42, 'x', true, {}, { layouts: 'x' }, { layouts: [] }, [null, 1, 'a']]) { try { applyImportedLayouts(v); bad.push('took'); } catch (e) { bad.push('no'); } } return bad.join(',') + '|' + customLayouts().length"
T 'Import: wrong root types and empty lists are refused' $r ($r -eq 'no,no,no,no,no,no,no,no|1')
$r = J "const imp = $imp; const m = await imp('mixed.json'); const names = customLayouts().map((x) => x.name); return [names.length, names.includes('Ok one'), /Imported 2 layouts.*Left out 8/.test(m), ({}).polluted === undefined, Object.prototype.polluted === undefined, customLayouts().every((x) => Object.keys(x).join(',') === 'id,name,pattern,timeFormat,levels,unmatched,files')].join('|') + ' :: ' + m"
T 'Import: bad items left out and counted, no prototype pollution, only known keys kept' $r ($r -like '3|true|true|true|true|true :: *')
$r = J "const d = getActive(); findState.logLayout = 'auto'; refreshAdvanced(); await __wait(200); const opts = [...advLayout.options].map((o) => o.textContent); const x = customLayouts().find((x) => x.name.startsWith('<img')); return [opts.includes(x.name), !document.querySelector('img[src=x]'), window.__xss === undefined, x.timeFormat].join('|')"
T 'Imported names render as text' $r ($r -eq 'true|true|true|<b>yyyy</b>')
$r = J "const imp = $imp; const m = await imp('many.json'); return [customLayouts().length, /Left out 53.*the most there can be/.test(m)].join('|') + ' :: ' + m"
T 'Import: at most 200 layouts' $r ($r -like '200|true :: *')
$r = J "settings.logLayouts = []; layoutsVersion++; await saveSessionNow(); return [!!window.__initError, (window.__msgs || []).length].join('|')"
T 'No start-up error or unexpected message' $r ($r -eq 'false|0')
} finally { Stop-App }
$results | Format-Table -AutoSize -Wrap | Out-String -Width 300
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
