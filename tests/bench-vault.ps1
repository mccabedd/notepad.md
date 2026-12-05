param([string]$Exe, [int]$Runs = 5)
# Pack #1 performance and memory figures (CLAUDE-IMPLEMENTATION.md §17). Run it on the build before
# Pack #1 and on the new one; the Vault figures are skipped on a build without the Vault.
# Everything runs in the isolated test profile and on files made here (NOTEPADMD_TEST_DIR\bench-vault).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()" }
function Med($a) { $s = @($a | Sort-Object); $s[[int][Math]::Floor($s.Count / 2)] }
function Out([string]$what, $value) { "{0,-62} {1}" -f $what, $value }

# The app and every process under it (the WebView2 browser, renderer, GPU and utility processes).
function Tree-Memory {
    $all = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, WorkingSetSize, PrivatePageCount
    $ids = New-Object 'System.Collections.Generic.HashSet[uint32]'
    [void]$ids.Add([uint32]$script:proc.Id)
    do {
        $added = $false
        foreach ($p in $all) { if (-not $ids.Contains($p.ProcessId) -and $ids.Contains($p.ParentProcessId)) { [void]$ids.Add($p.ProcessId); $added = $true } }
    } while ($added)
    $mine = $all | Where-Object { $ids.Contains($_.ProcessId) }
    $ws = ($mine | Measure-Object WorkingSetSize -Sum).Sum / 1MB
    $priv = ($mine | Measure-Object PrivatePageCount -Sum).Sum / 1MB
    $app = ($mine | Where-Object ProcessId -eq $script:proc.Id).WorkingSetSize / 1MB
    return "{0:N0} MB working set, {1:N0} MB private ({2} processes; app process alone {3:N0} MB)" -f $ws, $priv, $mine.Count, $app
}
function Heap { $h = Cdp 'Runtime.getHeapUsage' @{}; return "{0:N1} MB JS heap used" -f ($h.result.usedSize / 1MB) }
function Settle { Cdp 'HeapProfiler.collectGarbage' @{} | Out-Null; Start-Sleep -Seconds 3 }

# ---------- fixtures ----------
$B = "$sp\bench-vault"
Remove-Item $B -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$B\Big", "$B\Wide", "$B\Many", "$B\Dest", "$B\Docs" | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
$para = "Some ordinary note text with a few **bold** words, a [link](https://example.com) and a list item.`n"
for ($i = 0; $i -lt 5000; $i++) { [IO.File]::WriteAllText(("$B\Big\note {0:D4}.md" -f $i), "# Note $i`n$para", $utf8) }       # 5,000 entries in one folder
for ($i = 0; $i -lt 500; $i++) { [IO.File]::WriteAllText(("$B\Wide\entry {0:D3}.md" -f $i), "# Entry $i`n$para", $utf8) }     # a folder with hundreds of files
for ($d = 0; $d -lt 20; $d++) {                                                                                                    # 2,000 files, 20 folders, to search
    New-Item -ItemType Directory ("$B\Docs\folder {0:D2}" -f $d) | Out-Null
    for ($i = 0; $i -lt 100; $i++) { $t = "# Doc $d-$i`n" + ($para * 20); if ($i % 25 -eq 0) { $t += "the rare zebrafish appears here`n" }; [IO.File]::WriteAllText(("$B\Docs\folder {0:D2}\doc {1:D3}.md" -f $d, $i), $t, $utf8) }
}
New-Item -ItemType Directory "$B\Many\Moving" | Out-Null
for ($i = 0; $i -lt 1000; $i++) { [IO.File]::WriteAllText(("$B\Many\Moving\m {0:D4}.md" -f $i), "m $i", $utf8) }                 # a folder of 1,000 files to move
$line = "Line of a ten megabyte Markdown document, with *some* emphasis and a little more text to fill it.`n"
[IO.File]::WriteAllText("$B\big-10mb.md", ($line * [Math]::Ceiling(10MB / $line.Length)), $utf8)
[IO.File]::WriteAllText("$B\small.md", "# Small`n$para", $utf8)
[IO.File]::WriteAllText("$B\medium.md", ("# Medium`n" + ($para * 2000)), $utf8)
$BJ = $B.Replace('\', '\\')
"Exe: $Exe ($((Get-Item $Exe).Length) bytes)"

# ---------- clean startup ----------
$starts = @()
for ($i = 0; $i -lt $Runs; $i++) {
    Stop-App
    Start-Sleep -Milliseconds 1200
    $env:NOTEPADMD_DATA_DIR = "$sp\appdata"; Remove-Item "$sp\appdata\session.json" -ErrorAction SilentlyContinue
    $env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = '--remote-debugging-port=9333'; $env:WEBVIEW2_USER_DATA_FOLDER = "$sp\wv2data"
    $env:NOTEPADMD_UPDATE_URL = 'file:///' + ("$sp\no-update-server\release.json").Replace('\', '/')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $script:proc = Start-Process $Exe -PassThru
    Remove-Item Env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS, Env:WEBVIEW2_USER_DATA_FOLDER, Env:NOTEPADMD_UPDATE_URL
    $wsUrl = $null
    while (-not $wsUrl -and $sw.ElapsedMilliseconds -lt 20000) { try { $p = (Invoke-RestMethod 'http://127.0.0.1:9333/json' -TimeoutSec 1) | Where-Object { $_.type -eq 'page' } | Select-Object -First 1; if ($p) { $wsUrl = $p.webSocketDebuggerUrl } } catch { Start-Sleep -Milliseconds 30 } }
    $script:ws = New-Object System.Net.WebSockets.ClientWebSocket
    $script:ws.ConnectAsync([Uri]$wsUrl, [Threading.CancellationToken]::None).Wait()
    while ((Eval "typeof statusLayout !== 'undefined' && !!statusLayout.textContent && typeof docs !== 'undefined' && docs.length > 0 && !!activeId") -ne $true) { Start-Sleep -Milliseconds 20 }
    $starts += $sw.ElapsedMilliseconds
}
Out "Clean startup to ready (ms, median of $Runs)" "$(Med $starts)   [$($starts -join ', ')]"
$hasVault = (Eval "typeof vault !== 'undefined' && typeof vaultSetRoot === 'function'") -eq $true
Cdp 'Emulation.setFocusEmulationEnabled' @{ enabled = $true } | Out-Null

Settle
Out "Idle memory, Vault closed" "$(Tree-Memory); $(Heap)"

$wait = "const until = async (f, ms=60000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,5)); return await f(); }; const frame = () => new Promise(r=>requestAnimationFrame(()=>r(1)));"
if ($hasVault) {
    $r = J "$wait const a=performance.now(); setNav(true,'vault'); vaultSetRoot('$BJ'); await until(()=>vault.state==='ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length > 0); await frame(); return Math.round(performance.now()-a)"
    Out "Open the Vault (top level, 5 folders + 3 files) (ms)" $r
    Settle
    Out "Idle memory, Vault open" "$(Tree-Memory); $(Heap)"
    $r = J "$wait const n=vault.nodes.get(vkey('$BJ\\Wide')); const a=performance.now(); await vaultSetExpanded(n, true); await until(()=>n.children && n.children.length===500); await frame(); return Math.round(performance.now()-a)"
    Out "Expand a folder with 500 files (ms)" $r
    $r = J "$wait const n=vault.nodes.get(vkey('$BJ\\Big')); const a=performance.now(); await vaultSetExpanded(n, true); await until(()=>n.children && n.children.length===5000); await frame(); const t=Math.round(performance.now()-a); return t + ' ms; ' + vault.rows.length + ' rows, ' + document.querySelectorAll('#vault-body .vault-row').length + ' built'"
    Out "Expand a folder with 5,000 files" $r
    Settle
    Out "Idle memory, Vault open with 5,500 rows listed" "$(Tree-Memory); $(Heap)"
    $r = J "$wait const body=document.getElementById('vault-body'); const t=[]; for (let i=0;i<40;i++){ const a=performance.now(); body.scrollTop += 600; body.dispatchEvent(new Event('scroll')); await frame(); t.push(performance.now()-a); } t.sort((x,y)=>x-y); return t[20].toFixed(1) + ' ms median, ' + t[39].toFixed(1) + ' ms worst'"
    Out "Scroll the 5,500-row tree (per frame, 40 frames)" $r
    $r = J "$wait const q=document.getElementById('vault-query'); const t=[]; for (const s of ['note 4','entry 2','doc 05']) { const a=performance.now(); q.value=s; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); t.push(Math.round(performance.now()-a) + ' ms (' + vault.search.hits.length + ' hits)'); } return t.join(', ')"
    Out "Name search over ~8,500 files and folders" $r
    $r = J "$wait document.querySelector('#vault-mode-contents').click(); await until(()=>vault.search.mode==='contents' && !vault.search.running); const q=document.getElementById('vault-query'); const t=[]; for (const s of ['zebrafish','ordinary note']) { const a=performance.now(); q.value=s; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); t.push(s + ': ' + Math.round(performance.now()-a) + ' ms, ' + vault.search.hits.length + ' files, ' + vault.search.done.searched + ' read' + (vault.search.done.truncated ? ', stopped at the result limit' : '')); } document.querySelector('#vault-mode-names').click(); q.value=''; vaultClearSearch(); return t.join('; ')"
    Out "Content search (all ~8,500 files, 10 MB file included)" $r
    $r = J "$wait const n=vault.nodes.get(vkey('$BJ\\Big')); await vaultSetExpanded(n, false); const m=vault.nodes.get(vkey('$BJ\\Wide')); await vaultSetExpanded(m, false); const k=vkey('$BJ\\big-10mb.md'); await until(()=>[...document.querySelectorAll('#vault-body .vault-row[data-key]')].some(e=>e.dataset.key===k)); const row=[...document.querySelectorAll('#vault-body .vault-row[data-key]')].find(e=>e.dataset.key===k); const a=performance.now(); row.click(); await until(()=>getActive().path && basename(getActive().path)==='big-10mb.md' && getActive().content.length > 10000000); await frame(); await frame(); return Math.round(performance.now()-a)"
    Out "Open the 10 MB document by clicking it in the Vault (ms)" $r
} else {
    $r = J "$wait const a=performance.now(); await openPath('$BJ\\big-10mb.md'); await frame(); await frame(); return Math.round(performance.now()-a)"
    Out "Open the 10 MB document (openPath) (ms)" $r
}

# ---------- tabs, scrolling, typing (Vault open on the new build) ----------
J "await openPath('$BJ\\small.md'); await openPath('$BJ\\medium.md'); return 1" | Out-Null
$r = J "$wait const ids=docs.filter(d=>d.path).map(d=>d.id); const t=[]; for (let i=0;i<30;i++){ const id=ids[i%ids.length]; const a=performance.now(); setActiveTab(id); await frame(); t.push(performance.now()-a); } t.sort((x,y)=>x-y); return t[15].toFixed(1) + ' ms median, ' + t[29].toFixed(1) + ' ms worst (' + ids.length + ' tabs incl. 10 MB)'"
Out "Switch tabs (per switch incl. paint, 30 switches)" $r
$r = J "$wait const d=docs.find(x=>x.path && basename(x.path)==='big-10mb.md'); setActiveTab(d.id); await frame(); const sc=document.querySelector('.cm-scroller') || editor; const t=[]; for (let i=0;i<40;i++){ const a=performance.now(); sc.scrollTop += 2000; await frame(); t.push(performance.now()-a); } t.sort((x,y)=>x-y); return t[20].toFixed(1) + ' ms median, ' + t[39].toFixed(1) + ' ms worst'"
Out "Scroll the 10 MB document (per frame, 40 frames)" $r
J "editor.focus(); if (window.npEditor && npEditor.isCodeMirror) { const v=npEditor.view; v.dispatch({selection:{anchor:v.state.doc.length}}); } else editor.setSelectionRange(editor.value.length, editor.value.length); return 1" | Out-Null
$keys = @()
foreach ($c in ('Typing at the end of ten megabytes.'.ToCharArray())) { $sw = [Diagnostics.Stopwatch]::StartNew(); Cdp 'Input.insertText' @{ text = "$c" } | Out-Null; Eval "new Promise(r=>requestAnimationFrame(()=>r(1)))" | Out-Null; $keys += $sw.Elapsed.TotalMilliseconds }
Out "Typing in the 10 MB document (ms per key incl. paint, median)" ([Math]::Round((Med $keys), 1))
Settle
Out "Memory with the 10 MB document open" "$(Tree-Memory); $(Heap)"

if ($hasVault) {
    for ($i = 0; $i -lt 200; $i++) { [IO.File]::WriteAllText(("$B\Docs\folder 00\added {0:D3}.md" -f $i), "added", $utf8) }
    New-Item -ItemType Directory "$B\Docs\made outside" | Out-Null
    $r = J "$wait const f=vault.nodes.get(vkey('$BJ\\Docs')); await vaultSetExpanded(f, true); const g=vault.nodes.get(vkey('$BJ\\Docs\\folder 00')); await vaultSetExpanded(g, true); const a=performance.now(); await vaultRefresh(); await until(()=>vault.nodes.has(vkey('$BJ\\Docs\\made outside')) && vault.nodes.get(vkey('$BJ\\Docs\\folder 00')).children.length===300); await frame(); return Math.round(performance.now()-a)"
    Out "Refresh after 200 files and a folder were added outside (ms)" $r
    $r = J "$wait const a=performance.now(); const ok = await vaultMove('$BJ\\Many\\Moving', '$BJ\\Dest'); return ok + ', ' + Math.round(performance.now()-a)"
    $moved = (Get-ChildItem "$B\Dest\Moving" -File -ErrorAction SilentlyContinue).Count
    Out "Move a folder of 1,000 files (same volume) (ok, ms)" "$r; $moved files at the destination"
    $r = J "$wait const t=performance.now(); for (let i=0;i<5;i++) { await openPath('$BJ\\Docs\\folder 01\\doc 00' + i + '.md'); } const a=performance.now(); const ids=docs.map(d=>d.id); for (let i=0;i<20;i++){ setActiveTab(ids[i%ids.length]); await frame(); } return ((performance.now()-a)/20).toFixed(1)"
    Out "Switch tabs with the Vault open and expanded (ms per switch, 8 tabs)" $r
    J "setNav(false); return 1" | Out-Null
    Settle
    Out "Memory after closing the Vault panel again" "$(Tree-Memory); $(Heap)"
}

Stop-App
Remove-Item $B -Recurse -Force -ErrorAction SilentlyContinue
