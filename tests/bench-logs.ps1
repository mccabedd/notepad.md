param(
    [string]$Exe,
    [string]$Fixtures = 'F:\notepadmd-bench\fixtures',
    [string]$Out = "$PSScriptRoot\..\pack2-report\bench",
    [int]$Runs = 7,
    [string[]]$Only,
    [string]$Label = 'run'
)
# Advanced Find / log-analysis benchmark (BENCHMARK.md, "Advanced Find and log analysis").
# Fixtures come from tests\bench\gen-logs.js (deterministic; never committed). The app runs with its
# own disposable profile under the fixtures' parent folder, never the user's.
# For each fixture: open it, open Advanced Find (first analysis), then repeat each operation $Runs times
# and record median / p95 / worst wall time, the longest main-thread task inside it (UI blocking),
# main-thread busy time (CDP TaskDuration), renderer CPU, JS heap, and the process tree's memory.
$ErrorActionPreference = 'Stop'
if (-not $env:NOTEPADMD_TEST_DIR) { $env:NOTEPADMD_TEST_DIR = Join-Path (Split-Path $Fixtures) 'work' }
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
New-Item -ItemType Directory -Force $Out | Out-Null
$manifest = Get-Content "$Fixtures\manifest.json" -Raw | ConvertFrom-Json
if ($Only) { $Only = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() }); $manifest = $manifest | Where-Object { $Only -contains $_.name } }

function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }

# ---------- the machine ----------
function Get-Env {
    $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1)
    $os = Get-CimInstance Win32_OperatingSystem
    $vc = Get-CimInstance Win32_VideoController | Where-Object CurrentRefreshRate | Select-Object -First 1
    $plan = (powercfg /getactivescheme) -replace '^.*\((.*)\).*$', '$1'
    $load = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 5).CounterSamples | Measure-Object CookedValue -Average
    $top = Get-Process | Sort-Object CPU -Descending | Select-Object -First 6 | ForEach-Object { $_.ProcessName }
    [ordered]@{
        cpu = $cpu.Name.Trim(); cores = $cpu.NumberOfCores; threads = $cpu.NumberOfLogicalProcessors
        ramGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1); windows = "$($os.Caption) $($os.Version) build $($os.BuildNumber)"
        refreshHz = $vc.CurrentRefreshRate; power = $plan; idleCpuPctBefore = [math]::Round($load.Average, 1); busiestProcesses = ($top -join ', ')
    }
}

# ---------- memory of the app's process tree (the exe and its WebView2 processes) ----------
function Get-Tree {
    $all = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, WorkingSetSize, PrivatePageCount
    $ids = @($script:proc.Id); $grew = $true
    while ($grew) { $grew = $false; foreach ($p in $all) { if ($ids -contains $p.ParentProcessId -and $ids -notcontains $p.ProcessId) { $ids += $p.ProcessId; $grew = $true } } }
    $all | Where-Object { $ids -contains $_.ProcessId }
}
function Get-Mem {
    $t = Get-Tree
    $ws = ($t | Measure-Object WorkingSetSize -Sum).Sum
    $pb = ($t | Measure-Object PrivatePageCount -Sum).Sum
    $heap = (Cdp 'Runtime.getHeapUsage' @{}).result
    [ordered]@{ privateMB = [math]::Round($pb / 1MB, 1); workingSetMB = [math]::Round($ws / 1MB, 1); heapUsedMB = [math]::Round($heap.usedSize / 1MB, 1); heapTotalMB = [math]::Round($heap.totalSize / 1MB, 1) }
}
function Get-RendererCpu {
    # The renderer is the WebView2 process whose command line has --type=renderer; all its threads (main + workers).
    $ids = (Get-Tree | Where-Object Name -eq 'msedgewebview2.exe').ProcessId
    $s = 0.0
    foreach ($i in $ids) {
        $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$i").CommandLine
        if ($cl -match '--type=renderer') { $p = Get-Process -Id $i -ErrorAction SilentlyContinue; if ($p) { $s += $p.TotalProcessorTime.TotalMilliseconds } }
    }
    $s
}
function Get-TaskMs { $m = (Cdp 'Performance.getMetrics' @{}).result.metrics; (($m | Where-Object name -eq 'TaskDuration').value) * 1000 }
$script:peakPrivate = 0

# One timed operation: wall time, longest main-thread task overlapping it, main-thread busy time, renderer CPU.
function Op([string]$js) {
    $cpu0 = Get-RendererCpu; $task0 = Get-TaskMs
    $r = J "const B = window.__B; B.lt.length = 0; const t0 = performance.now(); const extra = await (async () => { $js })(); await B.frame(); const t1 = performance.now(); await new Promise((r) => setTimeout(r, 120)); const blk = B.lt.filter(([s, d]) => s + d > t0 - 1 && s < t1 + 1); return JSON.stringify({ ms: t1 - t0, block: blk.reduce((m, [, d]) => Math.max(m, d), 0), extra: extra === undefined ? null : extra })"
    $task1 = Get-TaskMs; $cpu1 = Get-RendererCpu
    if ($r -like 'EXC*' -or $r -like 'EXC:*') { throw "JS failed: $r" }
    $o = $r | ConvertFrom-Json
    $mem = Get-Tree | Measure-Object PrivatePageCount -Sum
    if ($mem.Sum -gt $script:peakPrivate) { $script:peakPrivate = $mem.Sum }
    [pscustomobject]@{ ms = [math]::Round($o.ms, 1); block = [math]::Round($o.block, 1); mainMs = [math]::Round($task1 - $task0 - 120 * 0, 1); cpuMs = [math]::Round($cpu1 - $cpu0, 1); extra = $o.extra }
}
function Stats($xs) {
    $a = @($xs | Sort-Object); $n = $a.Count
    if (-not $n) { return $null }
    $med = if ($n % 2) { $a[[int][math]::Floor($n / 2)] } else { ($a[$n / 2 - 1] + $a[$n / 2]) / 2 }
    $p95 = $a[[int][math]::Ceiling(0.95 * $n) - 1]
    [ordered]@{ n = $n; median = [math]::Round($med, 1); p95 = [math]::Round($p95, 1); worst = [math]::Round($a[-1], 1) }
}
function Repeat([string]$name, [string]$js, [string]$after = '') {
    $acc = @()
    for ($i = 0; $i -lt $Runs; $i++) {
        $acc += Op $js
        if ($after) { J "$after; await window.__B.frame(); return 1" | Out-Null }
    }
    $first = $acc[0]; $rest = @($acc | Select-Object -Skip 1)
    [ordered]@{
        op = $name; first = $first.ms; firstBlock = $first.block
        wall = Stats ($rest | ForEach-Object ms); block = Stats ($rest | ForEach-Object block)
        mainMs = Stats ($rest | ForEach-Object mainMs); rendererCpuMs = Stats ($rest | ForEach-Object cpuMs)
        extra = $first.extra
    }
}

$layouts = "[{ id: 'u:benchrec', name: 'Recording (bench)', pattern: '[{time}] {device} {level}: {message}', timeFormat: 'dd.MM.yyyy HH:mm:ss', levels: 'E=error, W=warning, I=info, D=debug', unmatched: 'continue', files: 'bench-recording*' }, { id: 'u:benchcustom', name: 'Pipe (bench)', pattern: '{time}|{node}|{level}|{message}', timeFormat: `"yyyy-MM-dd'T'HH:mm:ss.fff`", levels: 'FAIL=error, WARN=warning, OK=info, TRACE=debug', unmatched: 'continue', files: 'bench-custom*' }]"
$setup = @"
window.__B = window.__B || { lt: [], frame: () => new Promise((r) => requestAnimationFrame(() => setTimeout(r, 0))) };
if (!window.__B.obs) { window.__B.obs = new PerformanceObserver((l) => { for (const e of l.getEntries()) window.__B.lt.push([e.startTime, e.duration]); }); window.__B.obs.observe({ entryTypes: ['longtask'] }); }
dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; dialogApi.ask = async () => true;
settings.logLayouts = $layouts; layoutsVersion++; findState.paneHeight = 420;
// v2.1.3 and earlier parse every layout synchronously and have no layoutRunsSettled: use logInfo there.
if (typeof layoutRunsSettled !== 'function') window.layoutRunsSettled = async (d) => logInfo(d);
return navigator.userAgent.match(/Edg\/[\d.]+/)[0];
"@

$all = [ordered]@{ label = $Label; started = (Get-Date -Format s); exe = (Split-Path $Exe -Leaf); runs = $Runs; env = (Get-Env); fixtures = @() }
$fx = $Fixtures.Replace('\', '\\')

foreach ($m in $manifest) {
    Write-Host "== $($m.name)  ($([math]::Round($m.bytes / 1e6)) MB, $($m.entries) entries)"
    Start-App $Exe $null
    Cdp 'Performance.enable' @{} | Out-Null
    $wv2 = J $setup
    Cdp 'HeapProfiler.collectGarbage' @{} | Out-Null
    $script:peakPrivate = 0
    $res = [ordered]@{ name = $m.name; bytes = $m.bytes; entries = $m.entries; webview2 = $wv2; memory = [ordered]@{ baseline = (Get-Mem) }; ops = @() }
    $f = "$fx\\$($m.file)"
    try {
        # 1. open the file (read, decode, editor ready)
        $o = Op "await openPath('$f'); window.__d = getActive(); return window.__d.content.length"
        $res.ops += [ordered]@{ op = 'Open file'; first = $o.ms; firstBlock = $o.block; mainMs = $o.mainMs; rendererCpuMs = $o.cpuMs; extra = $o.extra }
        $res.memory.afterOpen = Get-Mem
        # 2. first Advanced Find: layout detection, line index, timestamps, fields, first grid
        $o = Op "openFindBar(true); const i = await layoutRunsSettled(__d); refreshAdvanced(); return [i.layout, i.entries, findState.rows.length, advRows.children.length, document.getElementsByTagName('*').length].join('|')"
        $res.ops += [ordered]@{ op = 'Open Advanced Find (first: detection + analysis + grid)'; first = $o.ms; firstBlock = $o.block; mainMs = $o.mainMs; rendererCpuMs = $o.cpuMs; extra = $o.extra }
        $res.memory.afterAnalysis = Get-Mem
        $lay = ($o.extra -split '\|')[0]
        # parse vs render, warm: computeRows() alone, then the grid
        $res.ops += Repeat 'Refresh breakdown: computeRows (parse/filter/sort)' "const t = performance.now(); computeRows(); return Math.round(performance.now() - t)"
        $res.ops += Repeat 'Refresh breakdown: renderGrid + autoFitColumns + header' "renderGrid(); autoFitColumns(); renderHeader(); return advRows.children.length"
        $res.ops += Repeat 'Reopen Advanced Find (cached analysis)' "closeFindBar(); await window.__B.frame(); openFindBar(true); await layoutRunsSettled(__d); return findState.rows.length"
        $res.ops += Repeat 'Severity filter: errors only' "findState.levels = new Set(['error']); refreshAdvanced(); return findState.rows.length" "findState.levels = new Set(['All']); refreshAdvanced()"
        $res.ops += Repeat 'Text filter: matches almost nothing' "findInput.value = 'zq9xv-nomatch'; refreshAdvanced(); return findState.rows.length" "findInput.value = ''; refreshAdvanced()"
        $res.ops += Repeat 'Text filter: matches almost every entry' "findInput.value = 'e'; refreshAdvanced(); return findState.rows.length" "findInput.value = ''; refreshAdvanced()"
        $res.ops += Repeat 'From / To: one hour' "advFrom.value = '2026-12-04 01:00:00'; advTo.value = '2026-12-04 02:00:00'; refreshAdvanced(); return findState.rows.length" "advFrom.value = ''; advTo.value = ''; refreshAdvanced()"
        $fcol = J "const k = [...advHeader.querySelectorAll('[data-sort]')].map((e) => e.dataset.sort).find((k) => k.startsWith('f_')); return k || ''"
        foreach ($k in @('time', 'level', 'source', $fcol, 'text') | Where-Object { $_ }) {
            $res.ops += Repeat "Sort: $k (descending)" "findState.sortKey = '$k'; findState.sortDir = -1; refreshAdvanced(); return findState.rows.length" "findState.sortKey = 'line'; findState.sortDir = 1; refreshAdvanced()"
        }
        $res.ops += Repeat 'Columns: hide Review flag' "setLogColumn('$lay', 'review', false); refreshAdvanced(); return advHeader.querySelectorAll('[data-sort]').length" "setLogColumn('$lay', 'review', true); refreshAdvanced()"
        $res.ops += Repeat 'Auto-fit the Source column' "autoFitColumn('source'); return findState.colWidths.source"
        $res.ops += Repeat 'Scroll: 30 steps through the list (per run)' "let worst = 0; for (let s = 0; s < 30; s++) { const t = performance.now(); advBody.scrollTop = Math.floor(advBody.scrollHeight * s / 30); renderGrid(); await window.__B.frame(); worst = Math.max(worst, performance.now() - t); } advBody.scrollTop = 0; renderGrid(); return Math.round(worst)"
        $res.ops += Repeat 'Select a result and jump to its line' "const i = Math.floor(findState.rows.length * 0.73); selectOnly(i); revealRow(i, true); return i"
        $alt = J "const o = [...advLayout.options].map((x) => x.value).filter((v) => v && v !== 'auto' && v !== '$lay' && !v.startsWith('__')); return o.includes('syslog') && '$lay' !== 'syslog' ? 'syslog' : o[0]"
        $res.ops += Repeat "Switch layout to $alt and back to Auto (per run)" "advLayout.value = '$alt'; advLayout.dispatchEvent(new Event('change')); await layoutRunsSettled(__d); advLayout.value = 'auto'; advLayout.dispatchEvent(new Event('change')); await layoutRunsSettled(__d); return findState.rows.length"
        $res.memory.afterOps = Get-Mem
        $o = Op "closeFindBar(); return 1"
        $res.ops += [ordered]@{ op = 'Close Advanced Find'; first = $o.ms; firstBlock = $o.block; mainMs = $o.mainMs; rendererCpuMs = $o.cpuMs }
        $o = Op "__d.dirty = false; await closeMany([__d]); window.__d = null; return docs.length"
        $res.ops += [ordered]@{ op = 'Close the document'; first = $o.ms; firstBlock = $o.block; mainMs = $o.mainMs; rendererCpuMs = $o.cpuMs }
        Cdp 'HeapProfiler.collectGarbage' @{} | Out-Null; Start-Sleep -Milliseconds 500
        $res.memory.afterCloseGC = Get-Mem
        $res.memory.peakPrivateSampledMB = [math]::Round($script:peakPrivate / 1MB, 1)
        $res.msgs = J "return (window.__msgs || []).join(' // ')"
    } catch { $res.error = "$_"; Write-Host "  ERROR $_ :: $($_.ScriptStackTrace -replace "`n", " <- ")" }
    finally { Stop-App }
    $all.fixtures += $res
    $res | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 "$Out\$Label-$($m.name).json"
}

# Tab switching between two analysed logs with different layouts (first switch, then returning).
$pair = @($manifest | Where-Object { $_.name -in 'syslog-10mb', 'jsonl-10mb' })
if ($pair.Count -eq 2) {
    Write-Host '== tab switching (syslog-10mb <-> jsonl-10mb)'
    Start-App $Exe $null
    Cdp 'Performance.enable' @{} | Out-Null
    J $setup | Out-Null
    $tabs = [ordered]@{ name = 'tab-switch syslog-10mb / jsonl-10mb'; ops = @() }
    try {
        J "window.__a = (await openPath('$fx\\$($pair[0].file)'), getActive()); openFindBar(true); await layoutRunsSettled(__a); window.__b = (await openPath('$fx\\$($pair[1].file)'), getActive()); await layoutRunsSettled(__b); refreshAdvanced(); return 1" | Out-Null
        $tabs.ops += Repeat 'Switch tab (Advanced Find open, other layout); first run = first visit' "setActiveTab(getActive() === __a ? __b.id : __a.id); await layoutRunsSettled(getActive()); return logInfo(getActive()).layout"
        $tabs.memory = Get-Mem
    } catch { $tabs.error = "$_"; Write-Host "  ERROR $_" }
    finally { Stop-App }
    $all.fixtures += $tabs
}

$all.finished = (Get-Date -Format s)
$all | ConvertTo-Json -Depth 10 | Set-Content -Encoding UTF8 "$Out\$Label.json"

# A readable table.
$lines = @("# Log-analysis benchmark: $Label", '', "Started $($all.started), finished $($all.finished); $Runs runs per operation (the first is reported apart; median / p95 / worst over the rest).", '')
$lines += '| Machine | |'; $lines += '|---|---|'
foreach ($k in $all.env.Keys) { $lines += "| $k | $($all.env[$k]) |" }
foreach ($r in $all.fixtures) {
    $lines += ''; $lines += "## $($r.name)" + $(if ($r.bytes) { " ($([math]::Round($r.bytes / 1e6)) MB, $($r.entries) entries)" } else { '' })
    if ($r.error) { $lines += ''; $lines += "**Error:** $($r.error)" }
    $lines += ''; $lines += '| Operation | First (ms) | Median | p95 | Worst | Longest block (median) | Main-thread busy (median) | Renderer CPU (median) | Result |'; $lines += '|---|---:|---:|---:|---:|---:|---:|---:|---|'
    foreach ($o in $r.ops) {
        $w = $o.wall
        $lines += "| $($o.op) | $($o.first) | $(if ($w) { $w.median }) | $(if ($w) { $w.p95 }) | $(if ($w) { $w.worst }) | $(if ($o.block) { $o.block.median } else { $o.firstBlock }) | $(if ($o.mainMs -is [System.Collections.IDictionary]) { $o.mainMs.median } else { $o.mainMs }) | $(if ($o.rendererCpuMs -is [System.Collections.IDictionary]) { $o.rendererCpuMs.median } else { $o.rendererCpuMs }) | $($o.extra) |"
    }
    if ($r.memory) {
        $lines += ''; $lines += '| Memory (MB) | Private bytes | Working set | JS heap used |'; $lines += '|---|---:|---:|---:|'
        foreach ($k in $r.memory.Keys) { $v = $r.memory[$k]; if ($v -is [System.Collections.IDictionary]) { $lines += "| $k | $($v.privateMB) | $($v.workingSetMB) | $($v.heapUsedMB) |" } else { $lines += "| $k | $v | | |" } }
    }
}
$lines -join "`n" | Set-Content -Encoding UTF8 "$Out\$Label.md"
"Wrote $Out\$Label.json and $Out\$Label.md"
