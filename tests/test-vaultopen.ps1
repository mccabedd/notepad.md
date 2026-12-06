param([string]$Exe)
# Pack 5: opening files from the Vault tree, Vault search and Vault bookmarks goes through the
# checked reader (cmd_vault_open_file): inside the Vault, inside the searched folder, no links, and
# checked and read on one handle. The regression: a folder is replaced by a junction to a folder
# outside the Vault after the tree or the results listed it (REAL swap, done here with rename and
# mklink /J on disposable folders). Nothing from outside may be read or shown.
# Every file is made here, in the test folder (NOTEPADMD_TEST_DIR): never real notes.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => { const box = document.getElementById('save-ask'); let t = ''; if (!box.classList.contains('hidden')) { t = ' (dialog left open: ' + document.getElementById('save-ask-text').textContent + ')'; box.querySelector('.modal-foot button').click(); } r('TIMEOUT' + t); }, 15000))])"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$V = "$sp\vaultopen-a"
$O = "$sp\vaultopen-out"
function Remove-Swap { if (Test-Path "$V\Swap") { if ((Get-Item "$V\Swap" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { cmd /c rmdir "$V\Swap" | Out-Null } } }
function Swap-On { Rename-Item "$V\Swap" 'Swap-moved'; cmd /c mklink /J "$V\Swap" "$O" | Out-Null }
function Swap-Off { Remove-Swap; if (Test-Path "$V\Swap-moved") { Rename-Item "$V\Swap-moved" 'Swap' } }
Remove-Swap
Remove-Item $V, $O -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Notes", "$V\Other", "$V\Swap", $O | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText("$V\Notes\a.md", "---`ntags: [x]`n---`ninside note`nsecond needle line`n", $utf8)
[IO.File]::WriteAllText("$V\Notes\b.txt", "plain needle", $utf8)
[IO.File]::WriteAllText("$V\Notes\c.json", '{"needle": 1}', $utf8)
[IO.File]::WriteAllText("$V\Notes\u16.txt", "utf16 needle", (New-Object Text.UnicodeEncoding $false, $true))
[IO.File]::WriteAllText("$V\Notes\e.ini", "[s]`nkey=1", $utf8)
[IO.File]::WriteAllText("$V\Other\o.md", "other needle", $utf8)
[IO.File]::WriteAllText("$V\Swap\s.md", "---`ntags: [x]`n---`nswap inside needle`n", $utf8)
[IO.File]::WriteAllText("$O\s.md", "---`ntags: [x]`n---`nOUTSIDE SECRET needle`n", $utf8)
[IO.File]::WriteAllText("$O\plain.md", "outside plain", $utf8)
$VJ = JS $V
$OJ = JS $O

$wait = "const until = async (f, ms=5000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const sleep = (ms) => new Promise(r=>setTimeout(r,ms));"
$row = "const rowOf = (p) => document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(vkey(p)) + '`"]');"
# The in-app message box (appMessage and openPath's error both use it): its text, then OK; '' if none came.
$msg = "const msgOf = async (ms=4000) => { const ok = await until(() => !document.getElementById('save-ask').classList.contains('hidden'), ms); if (!ok) return ''; const t = document.getElementById('save-ask-text').textContent; document.querySelector('#save-ask .modal-foot button').click(); await sleep(80); return t; };"
$reset = "const resetTabs = async () => { for (const d of [...docs]) { d.dirty=false; d.pinned=false; } await closeMany([...docs]); await sleep(60); };"
$menu = "const pick = async (label) => { await sleep(40); const b = [...ctxMenu.querySelectorAll('button')].find(b => (b.querySelector('.ctx-label')||b).textContent.trim() === label); if (!b) { hideContextMenu(); return false; } b.click(); return true; };"
# Which Vault commands the page sent (wraps vinvoke; the Tauri bridge itself cannot be wrapped: its invoke is read-only).
$spy = "const spyOn = () => { window.__cmds = []; if (window.__vspied) return true; const orig = window.vinvoke; window.vinvoke = (c, a) => { (window.__cmds = window.__cmds || []).push(c); return orig(c, a); }; window.__vspied = window.vinvoke !== orig; return window.__vspied; };"
$search = "const runSearch = async (mode, text) => { const b = document.getElementById(mode === 'contents' ? 'vault-mode-contents' : 'vault-mode-names'); if (settings.vaultSearchMode !== mode) b.click(); await until(()=>settings.vaultSearchMode===mode && !vault.search.running); const q=document.getElementById('vault-query'); q.value=text; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return vault.search.hits.map(h=>h.name).sort().join(','); }; const hitEl = (name, line) => [...document.querySelectorAll(line ? '#vault-results .vault-line' : '#vault-results .vault-hit')].find(e => vault.search.hits[+e.dataset.i] && vault.search.hits[+e.dataset.i].name === name);"
$shown = "const leaked = () => docs.some(d => (d.content||'').includes('OUTSIDE SECRET')) || document.body.innerText.includes('OUTSIDE SECRET');"
$P = "$wait $row $msg $reset $menu $spy $search $shown"
# State to compare after a refused open: the tab list, the active tab and its text.
$snap = "const snap = () => JSON.stringify([docs.map(d=>d.id), activeId, getActive() && getActive().content]);"

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
try {
$r = J "$P vaultSetRoot('$VJ'); await until(()=>vault.state==='ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length > 0); if (settings.navOpen === false) document.getElementById('nav-toggle').click(); for (const f of ['Notes','Other','Swap']) { const n = vault.nodes.get(vkey('$VJ\\' + f)); if (n && !vault.expanded.has(n.key)) await vaultSetExpanded(n, true); } await until(()=>rowOf('$VJ\\Swap\\s.md') && rowOf('$VJ\\Notes\\a.md')); return [vault.state, spyOn()].join('|')"
T 'Setup: Vault on the disposable folder, rows listed, command spy on' $r ($r -eq 'ok|true')

# ---------- normal opens from the tree ----------
$r = J "$P await resetTabs(); window.__cmds=[]; rowOf('$VJ\\Notes\\a.md').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>getActive() && getActive().path && basename(getActive().path)==='a.md'); const d=getActive(); return JSON.stringify([d.content.includes('inside note'), d.encoding, __cmds.includes('cmd_vault_open_file')])"
T 'Tree click opens a Markdown note through cmd_vault_open_file' $r ($r -eq '[true,"utf8",true]')
$r = J "$P const d=getActive(); const st = (await invoke('cmd_file_stat', { paths: [d.path] }))[0]; return JSON.stringify([!!d.disk, d.disk && st && d.disk.mtime === st.mtime && d.disk.size === st.size])"
T 'The opened tab records the same time and size the save check compares (no false changed-on-disk)' $r ($r -eq '[true,true]')
$r = J "$P const b=document.getElementById('vault-body'); b.focus(); vaultSelect(vkey('$VJ\\Notes\\b.txt')); b.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>basename(getActive().path||'')==='b.txt'); return getActive().content"
T 'Keyboard Enter in the tree opens a .txt file' $r ($r -eq 'plain needle')
$r = J "$P const n = vault.nodes.get(vkey('$VJ\\Notes\\c.json')); vaultShowMenu(n, 100, 100); const ok = await pick('Open in new tab'); await until(()=>basename(getActive().path||'')==='c.json'); return JSON.stringify([ok, getActive().content])"
T 'Tree context menu Open in new tab opens a .json file' $r ($r -eq '[true,"{\"needle\": 1}"]')
$r = J "$P rowOf('$VJ\\Notes\\u16.txt').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>basename(getActive().path||'')==='u16.txt'); return JSON.stringify([getActive().content, getActive().encoding])"
T 'A UTF-16 file opens decoded, with its encoding kept for saving' $r ($r -eq '["utf16 needle","utf16le"]')
$r = J "$P rowOf('$VJ\\Notes\\e.ini').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>basename(getActive().path||'')==='e.ini'); return JSON.stringify(getActive().content)"
T 'A file type that is not a note (.ini) opens as before' $r ($r -eq '"[s]\nkey=1"')
$r = J "$P const n0 = docs.length; window.__cmds=[]; rowOf('$VJ\\Notes\\a.md').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>basename(getActive().path||'')==='a.md'); await sleep(100); return JSON.stringify([docs.length - n0, docs.filter(d=>basename(d.path||'')==='a.md').length, __cmds.includes('cmd_vault_open_file')])"
T 'An open tab is reused: no second tab and no second read' $r ($r -eq '[0,1,false]')
$r = J "$P await resetTabs(); await vaultOpenLeft('$VJ\\Notes\\b.txt'); return basename(getActive().path||'')"
T 'Open to the left still opens through the checked reader' $r ($r -eq 'b.txt')

# ---------- search results: lines, scope, property search, stale results ----------
$r = J "$P await resetTabs(); const hits = await runSearch('contents', 'needle'); const el = hitEl('a.md', true); el.click(); await until(()=>basename(getActive().path||'')==='a.md'); await sleep(200); return JSON.stringify([hits, vault.search.scope && samePath(vault.search.scope, '$VJ'), findState.navLine && findState.navLine.line, layoutMode])"
T 'Contents search: a line result opens the note in a new tab at the match (line 5)' $r ($r -eq '["a.md,b.txt,c.json,o.md,s.md,u16.txt",true,4,"preview-only"]')
$r = J "$P setLayoutMode('split-ep'); await sleep(150); editor.setSelectionRange(0, 0); hitEl('a.md', true).click(); await sleep(300); return JSON.stringify([basename(getActive().path||''), lineOf(lineIndex(getActive()), editor.selectionStart) + 1, getSelectedText()])"
T 'With the editor shown, the line result selects the match (line 5, "needle")' $r ($r -eq '["a.md",5,"needle"]')
$r = J "$P await resetTabs(); vaultSearchIn({ path: '$VJ\\Notes', name: 'Notes' }); const hits = await runSearch('contents', 'needle'); window.__cmds=[]; hitEl('b.txt', true).click(); await until(()=>basename(getActive().path||'')==='b.txt'); await sleep(200); return JSON.stringify([hits, samePath(vault.search.scope, '$VJ\\Notes'), getActive().content, findState.navLine && findState.navLine.line, __cmds.includes('cmd_vault_open_file')])"
T 'Search in folder: results come from that folder; a line result opens through the checked reader at the match' $r ($r -eq '["a.md,b.txt,c.json,u16.txt",true,"plain needle",0,true]')
$r = J "$P $snap const s0 = snap(); const p = vaultOpenResult('$VJ\\Other\\o.md'); const t = await msgOf(); await p; return JSON.stringify([t.includes('not inside the folder that was searched'), snap() === s0])"
T 'A result outside the searched folder is refused with a clear message; tabs unchanged' $r ($r -eq '[true,true]')
$r = J "$P vaultSetScope(null); await resetTabs(); const hits = await runSearch('names', 'e.ini'); hitEl('e.ini').click(); await until(()=>basename(getActive().path||'')==='e.ini'); return JSON.stringify([hits, getActive().content.startsWith('[s]')])"
T 'Names search: a file result (.ini) opens' $r ($r -eq '["e.ini",true]')
$r = J "$P await resetTabs(); const hits = await runSearch('names', 'tags:x'); hitEl('a.md').click(); await until(()=>basename(getActive().path||'')==='a.md'); return JSON.stringify([hits, getActive().content.includes('inside note')])"
T 'Property search (tags:x): a result opens' $r ($r -eq '["a.md,s.md",true]')
$r = J "$P await resetTabs(); const hits = await runSearch('contents', 'needle'); return hits"
Remove-Item "$V\Other\o.md"
$r2 = J "$P $snap const s0 = snap(); hitEl('o.md', true).click(); const t = await msgOf(); return JSON.stringify([t.includes('o.md') && t.includes('no longer exists'), snap() === s0])"
T 'Stale result (file deleted after the search): clear message, tabs unchanged' "$r -> $r2" ($r2 -eq '[true,true]')
[IO.File]::WriteAllText("$V\Other\o.md", "other needle", $utf8)

# ---------- the regression: folder replaced by a junction after listing ----------
# Round 1: property search results and the tree, listed before the swap.
$r = J "$P await resetTabs(); const n = makeDoc(null, 'current note text', {}); addDocAndActivate(n); return await runSearch('names', 'tags:x')"
T 'Swap round 1: results listed before the swap' $r ($r -eq 'a.md,s.md')
Swap-On
$pre = [IO.File]::ReadAllText("$V\Swap\s.md")
$isJ = [bool]((Get-Item "$V\Swap" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
T 'REAL swap: Swap is now a junction and the general file reader would return the outside bytes' "$isJ | $($pre.Trim() -replace '\s+', ' ')" ($isJ -and $pre.Contains('OUTSIDE SECRET'))
$refused = "const refused = async (go) => { const s0 = snap(); window.__cmds = []; const p = go(); const t = await msgOf(); await p; await sleep(100); return JSON.stringify([t.includes('s.md') && t.includes('link'), snap() === s0, leaked()]); };"
$Q = "$P $snap $refused"
$want = '[true,true,false]'
$r = J "$Q return await refused(() => { hitEl('s.md').click(); })"
T 'Swap: clicking the search result refuses (link message), current note untouched, nothing from outside' $r ($r -eq $want)
$r = J "$Q return await refused(() => { const box = document.getElementById('vault-results'); vaultSelectResult(vaultResultKey(hitEl('s.md')), false); box.focus(); box.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); })"
T 'Swap: Enter on the search result refuses the same way' $r ($r -eq $want)
$r = J "$Q return await refused(async () => { hitEl('s.md').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:90,clientY:90})); await pick('Open in new tab'); })"
T 'Swap: search result menu Open in new tab refuses' $r ($r -eq $want)
$r = J "$Q return await refused(async () => { hitEl('s.md').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:90,clientY:90})); await pick('Open to the left'); })"
T 'Swap: search result menu Open to the left refuses' $r ($r -eq $want)
$r = J "$Q const n = vault.nodes.get(vkey('$VJ\\Swap\\s.md')); const stale = !!rowOf('$VJ\\Swap\\s.md') && n && !n.link; const out = await refused(() => { rowOf('$VJ\\Swap\\s.md').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); }); return stale + '|' + out"
T 'Swap: clicking the tree row listed before the swap refuses' $r ($r -eq "true|$want")
$r = J "$Q return await refused(() => { const b=document.getElementById('vault-body'); b.focus(); vaultSelect(vkey('$VJ\\Swap\\s.md')); b.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); })"
T 'Swap: Enter on the tree row refuses' $r ($r -eq $want)
$r = J "$Q return await refused(async () => { vaultShowMenu(vault.nodes.get(vkey('$VJ\\Swap\\s.md')), 100, 100); await pick('Open in new tab'); })"
T 'Swap: tree menu Open in new tab refuses' $r ($r -eq $want)
$r = J "$Q return await refused(async () => { vaultShowMenu(vault.nodes.get(vkey('$VJ\\Swap\\s.md')), 100, 100); await pick('Open to the left'); })"
T 'Swap: tree menu Open to the left refuses' $r ($r -eq $want)
$r = J "$Q return await refused(() => vaultOpenFile('$VJ\\Swap\\s.md'))"
T 'Swap: the drag-to-editor and new-note route (vaultOpenFile) refuses' $r ($r -eq $want)
Swap-Off

# Round 2: a contents search line result, listed before the swap.
$r = J "$P return await runSearch('contents', 'swap inside')"
T 'Swap round 2: contents result listed before the swap' $r ($r -eq 's.md')
Swap-On
$r = J "$Q return await refused(() => { hitEl('s.md', true).click(); })"
T 'Swap: clicking a contents line result refuses' $r ($r -eq $want)
$r = J "$Q const keep = vault.search.scope; vault.search.scope = '$VJ\\Swap'; try { return await refused(() => vaultOpenResult('$VJ\\Swap\\s.md')); } finally { vault.search.scope = keep; }"
T 'Swap: a result of a search limited to the swapped folder refuses' $r ($r -eq $want)
$r = J "$P vaultSetScope(null); vaultToggleBookmark('$VJ\\Swap\\s.md', false); $snap const s0 = snap(); const b = settings.vaultBookmarks.find(b => samePath(b.path, '$VJ\\Swap\\s.md')); const p = vaultOpenBookmark(b); const t = await msgOf(); await p; vaultToggleBookmark('$VJ\\Swap\\s.md', false); return JSON.stringify([t.includes('link'), snap() === s0, leaked()])"
T 'Swap: a Vault bookmark to the note refuses' $r ($r -eq '[true,true,false]')
Swap-Off
$r = J "$P vaultClearSearch(); await resetTabs(); rowOf('$VJ\\Swap\\s.md').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>basename(getActive().path||'')==='s.md'); return JSON.stringify([getActive().content.includes('swap inside'), leaked()])"
T 'After the real folder is back, the same row opens the real note' $r ($r -eq '[true,false]')

# ---------- outside the Vault workflow: unchanged ----------
$r = J "$P window.__cmds=[]; const d = await openPath('$OJ\\plain.md'); return JSON.stringify([d && d.content, __cmds.length])"
T 'File > Open path (openPath) outside the Vault opens as before, without the Vault reader' $r ($r -eq '["outside plain",0]')
} finally {
    Stop-App
    Swap-Off
}
Remove-Swap
Remove-Item $V, $O -Recurse -Force -ErrorAction SilentlyContinue

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
