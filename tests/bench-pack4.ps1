param([string]$ExeA, [string]$ExeB = '', [int]$Trials = 7, [string]$Sizes = '10', [string]$Scenarios = 'builtin,custom', [string]$Out = '', [switch]$NoTrace)
# Pack #4 workstream D: Advanced Find / custom layout profile and A/B timing.
# Each trial starts a fresh app (cold worker, cold caches) on a deterministic log, then:
#   open Find with Advanced (from closed) -> wait until the rows reflect the final layout
#   (for your own layouts: until the worker has finished and the view is read again) -> two frames;
#   close and reopen (cached); switch layout and back.
# Instrumentation wraps the app's global functions from outside (refreshAdvanced, computeRows,
# logInfo, renderGrid, autoFitColumns, runLayoutJob, openFindBar): the app's code is not changed.
# Each call is counted with its caller (why it ran). Long tasks come from PerformanceObserver.
# The wrapping inflates timings several-fold: use -NoTrace for timings, the default for call counts.
# Output: one JSON line per trial (raw log) and a median/p95 table. Order alternates A/B per trial.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
function J([string]$js) { Eval "(async () => { const run = (async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 120s'), 120000))]); })()" }
function TreeMemoryMB([int]$rootPid) {
    $all = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, WorkingSetSize
    $ids = New-Object System.Collections.Generic.HashSet[int]; [void]$ids.Add($rootPid)
    do { $added = 0; foreach ($p in $all) { if ($ids.Contains([int]$p.ParentProcessId) -and $ids.Add([int]$p.ProcessId)) { $added++ } } } while ($added)
    [Math]::Round((($all | Where-Object { $ids.Contains([int]$_.ProcessId) } | Measure-Object WorkingSetSize -Sum).Sum) / 1MB)
}

# ---------- deterministic fixtures (fixed seed; checksums printed) ----------
$fx = "$sp\bench4"; New-Item -ItemType Directory -Force $fx | Out-Null
function Make-Log([int]$mb) {
    $p = "$fx\bench-syslog-$($mb)MB.log"
    if (Test-Path $p) { return $p }
    $seed = [uint32]12345
    $hosts = 'web01', 'web02', 'db01', 'cache', 'auth'
    $progs = 'sshd', 'nginx', 'kernel', 'cron', 'systemd', 'postgres'
    $lv = 'INFO', 'INFO', 'INFO', 'WARN', 'ERROR', 'DEBUG', 'NOTICE'
    $words = 'connection', 'accepted', 'from', 'user', 'session', 'opened', 'closed', 'timeout', 'request', 'GET', '/api/v1/items', 'status', '200', 'took', 'ms', 'retry', 'disk', 'usage', 'ok'
    $target = $mb * 1MB
    $sw = New-Object IO.StreamWriter($p, $false, (New-Object Text.UTF8Encoding $false))
    $n = 0; $sec = 0
    while ($sw.BaseStream.Length + 0 -lt $target) {
        $sb = New-Object Text.StringBuilder
        for ($k = 0; $k -lt 2000; $k++) {
            $seed = [uint32](([uint64]$seed * 1103515245 + 12345) % 4294967296)
            $r = [int]($seed -shr 8)
            $sec += ($r % 3)
            $h = [int]($sec / 3600) % 24; $m = [int]($sec / 60) % 60; $s = $sec % 60
            $wc = 4 + ($r % 9)
            $msg = (0..($wc - 1) | ForEach-Object { $words[($r -shr $_) % $words.Count] }) -join ' '
            [void]$sb.AppendFormat("Dec {0,2} {1:00}:{2:00}:{3:00} {4} {5}[{6}]: {7} {8}`n", 1 + [int]($sec / 86400) % 28, $h, $m, $s, $hosts[$r % 5], $progs[($r -shr 3) % 6], 1000 + ($r % 9000), $lv[($r -shr 5) % 7], $msg)
            $n++
        }
        $sw.Write($sb.ToString()); $sw.Flush()
    }
    $sw.Close()
    return $p
}

$layoutJs = @{
    builtin = "settings.logLayouts = []; layoutsVersion++;"
    # A safe custom layout that matches every line, chosen automatically by file name.
    custom  = "settings.logLayouts = [{ id: 'u:bench', name: 'Bench', pattern: '/^(?<time>\\w{3} [ \\d]\\d \\d\\d:\\d\\d:\\d\\d) (?<source>\\S+) (?<prog>[^\\[]+)\\[(?<pid>\\d+)\\]: (?<level>[A-Z]+) (?<message>.*)$/', files: 'bench-*.log' }]; layoutsVersion++;"
    # The same layout with no file pattern: it has to be detected (a 'test' worker on 300 sample lines
    # first, then the 'groups' worker over every line).
    detect  = "settings.logLayouts = [{ id: 'u:bench', name: 'Bench', pattern: '/^(?<time>\\w{3} [ \\d]\\d \\d\\d:\\d\\d:\\d\\d) (?<source>\\S+) (?<prog>[^\\[]+)\\[(?<pid>\\d+)\\]: (?<level>[A-Z]+) (?<message>.*)$/' }]; layoutsVersion++;"
    # A deliberately costlier (but bounded) custom pattern: nested optional groups over the message.
    costly  = "settings.logLayouts = [{ id: 'u:bench', name: 'Costly', pattern: '/^(?<time>\\w{3} [ \\d]\\d \\d\\d:\\d\\d:\\d\\d) (?<source>\\S+) (?<prog>[^\\[]+)\\[(?<pid>\\d+)\\]: (?<level>[A-Z]+) (?<message>(?:\\S+ ?){1,40})$/', files: 'bench-*.log' }]; layoutsVersion++;"
}

$instr = @'
const T = window.__bench = { calls: [], long: [] };
const wrap = (name) => {
  const f = window[name]; if (typeof f !== 'function' || f.__wrapped) return;
  const w = function (...a) {
    const st = (new Error().stack || '').split('\n')[2] || ''; const cause = (st.match(/at (?:async )?([\w$.]+)/) || [, '?'])[1];
    const t = performance.now(); const r = f.apply(this, a); const ms = performance.now() - t;
    T.calls.push({ name, cause, ms, at: t }); return r;
  };
  w.__wrapped = true; window[name] = w;
};
for (const n of ['refreshAdvanced', 'computeRows', 'logInfo', 'renderGrid', 'autoFitColumns', 'openFindBar', 'refreshFind', 'detectLogLayout', 'updateLogSummary']) wrap(n);
const rj = window.runLayoutJob;
window.runLayoutJob = function (k, lines, mode, onEnd) {
  const t = performance.now(); const rec = { name: 'worker:' + mode, cause: 'layoutRun', ms: 0, at: t, lines: lines.length };
  T.calls.push(rec);
  return rj(k, lines, mode, (j) => { rec.ms = performance.now() - t; rec.status = j.status; onEnd(j); });
};
try { new PerformanceObserver((l) => { for (const e of l.getEntries()) T.long.push({ at: e.startTime, ms: e.duration }); }).observe({ type: 'longtask', buffered: false }); } catch (e) { T.noLong = String(e); }
return 1;
'@

# -NoTrace: honest timings. Only the long-task observer is kept; no function is wrapped,
# because wrapping ~200 K per-row calls inflates UI-thread time (and can trip the 2 s layout watchdog).
$instrLight = @'
const T = window.__bench = { calls: [], long: [] };
try { new PerformanceObserver((l) => { for (const e of l.getEntries()) T.long.push({ at: e.startTime, ms: e.duration }); }).observe({ type: 'longtask', buffered: false }); } catch (e) { T.noLong = String(e); }
return 1;
'@

$scenarioJs = @'
const T = window.__bench; const frames = () => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, 0))));
const sum = (from, to) => { const o = {}; for (const c of T.calls) if (c.at >= from && c.at < to) { const k = c.name + '<' + c.cause; o[k] = o[k] || [0, 0]; o[k][0]++; o[k][1] += c.ms; } for (const k in o) o[k][1] = Math.round(o[k][1]); return o; };
const lt = (from, to) => { const x = T.long.filter(e => e.at >= from && e.at < to); return [x.length, Math.round(x.reduce((a, e) => a + e.ms, 0)), Math.round(Math.max(0, ...x.map(e => e.ms)))]; };
@LAYOUT@
const t0 = performance.now(); const d = await openPath('@FILE@'); await frames(); const tOpen = performance.now() - t0;
const a = performance.now(); openFindBar(true); const syncMs = performance.now() - a; await frames(); const firstPaint = performance.now() - a;
const info = await layoutRunsSettled(d, 100000); await frames(); const finalMs = performance.now() - a;
const ok = { layout: info.layout, entries: info.entries, rows: findState.rows.length, note: info.note || '' };
const phase1 = [sum(a, performance.now()), lt(a, performance.now())];
await new Promise(r => setTimeout(r, 500));
const b = performance.now(); closeFindBar(); await frames(); openFindBar(true); await frames(); const reopenMs = performance.now() - b; const phase2 = [sum(b, performance.now()), lt(b, performance.now())];
await new Promise(r => setTimeout(r, 300));
const c = performance.now(); findState.logLayout = 'generic'; refreshAdvanced(); await frames(); findState.logLayout = 'auto'; refreshAdvanced(); await layoutRunsSettled(d, 100000); await frames(); const switchMs = performance.now() - c; const phase3 = [sum(c, performance.now()), lt(c, performance.now())];
const e = performance.now(); const big = d; const small = newUntitledDoc(); addDocAndActivate(small); await frames(); setActiveTab(big.id); await layoutRunsSettled(d, 100000); await frames(); const tabMs = performance.now() - e;
await closeTab(small.id); setActiveTab(big.id);
return JSON.stringify({ tOpen: Math.round(tOpen), syncMs: Math.round(syncMs), firstPaint: Math.round(firstPaint), finalMs: Math.round(finalMs), reopenMs: Math.round(reopenMs), switchMs: Math.round(switchMs), tabMs: Math.round(tabMs), ok, open: phase1, reopen: phase2, switch: phase3, noLong: T.noLong || null });
'@

$exes = @([pscustomobject]@{ Label = 'A'; Exe = $ExeA })
if ($ExeB) { $exes += [pscustomobject]@{ Label = 'B'; Exe = $ExeB } }
$raw = New-Object System.Collections.ArrayList
$logPath = if ($Out) { $Out } else { "$sp\bench4-raw-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).jsonl" }
"exe A: $ExeA $((Get-FileHash $ExeA).Hash.Substring(0, 12))"
if ($ExeB) { "exe B: $ExeB $((Get-FileHash $ExeB).Hash.Substring(0, 12))" }
"raw log: $logPath"
foreach ($mb in ($Sizes -split ',' | ForEach-Object { [int]$_ })) {
    $file = Make-Log $mb
    "fixture $([IO.Path]::GetFileName($file)) $((Get-Item $file).Length) bytes sha256 $((Get-FileHash $file).Hash.Substring(0, 16))"
    $fj = $file -replace '\\', '\\'
    foreach ($sc in ($Scenarios -split ',')) {
        for ($t = 0; $t -lt $Trials; $t++) {
            $order = if ($t % 2) { [array]::Reverse(($x = @($exes))); $x } else { $exes }
            foreach ($e in $order) {
                Start-App $e.Exe $null
                [void](J "dialogApi.ask = async () => false; dialogApi.message = async () => {}; return 1")
                [void](J $(if ($NoTrace) { $instrLight } else { $instr }))
                $r = J ($scenarioJs -replace '@LAYOUT@', $layoutJs[$sc] -replace '@FILE@', $fj)
                $mem = TreeMemoryMB $script:proc.Id
                Stop-App
                $line = "{`"exe`":`"$($e.Label)`",`"mb`":$mb,`"scenario`":`"$sc`",`"trial`":$t,`"memMB`":$mem,`"r`":$r}"
                if ($r -notmatch '^\{') { $line = "{`"exe`":`"$($e.Label)`",`"mb`":$mb,`"scenario`":`"$sc`",`"trial`":$t,`"error`":$(ConvertTo-Json "$r")}" }
                Add-Content -LiteralPath $logPath $line
                [void]$raw.Add($line)
                "  $($e.Label) $($mb)MB $sc #$t -> $(if ($r -match '^\{') { ($r | ConvertFrom-Json) | ForEach-Object { "final $($_.finalMs) ms, firstPaint $($_.firstPaint), reopen $($_.reopenMs), switch $($_.switchMs), mem $mem MB, $($_.ok.layout) $($_.ok.rows) rows" } } else { $r })"
            }
        }
    }
}
# ---------- summary ----------
function Pct($a, [double]$p) { $s = @($a | Sort-Object); if (-not $s.Count) { return $null }; $s[[int][Math]::Min($s.Count - 1, [Math]::Floor(($s.Count - 1) * $p + 0.5))] }
$rows = foreach ($g in ($raw | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.r } | Group-Object exe, mb, scenario)) {
    $rs = $g.Group | ForEach-Object { $_.r }
    $f = $g.Group[0]
    [pscustomobject]@{
        Exe = $f.exe; MB = $f.mb; Scenario = $f.scenario; N = $g.Count
        'final med' = Pct ($rs.finalMs) 0.5; 'final p95' = Pct ($rs.finalMs) 0.95
        'firstPaint med' = Pct ($rs.firstPaint) 0.5; 'sync med' = Pct ($rs.syncMs) 0.5
        'reopen med' = Pct ($rs.reopenMs) 0.5; 'switch med' = Pct ($rs.switchMs) 0.5; 'tab med' = Pct ($rs.tabMs) 0.5
        'longtask max med' = Pct ($rs | ForEach-Object { $_.open[1][2] }) 0.5
        'mem med' = Pct ($g.Group.memMB) 0.5
    }
}
$rows | Format-Table -AutoSize | Out-String -Width 250
