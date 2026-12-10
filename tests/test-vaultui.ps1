param([string]$Exe)
# Pack #2, workstream D: the four approved Vault UI changes.
#   folder row toggle, Open to the left, Save to Vault, packaged folder icons (light and dark).
# Every file is made here, in the test folder (NOTEPADMD_TEST_DIR, default %TEMP%\notepadmd-tests):
# never real notes. Fault checks use NOTEPADMD_TEST_HOOKS and are labelled SIMULATED.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => { const box = document.getElementById('save-ask'); let t = ''; if (!box.classList.contains('hidden')) { t = ' (dialog left open: ' + document.getElementById('save-ask-text').textContent + ')'; box.querySelector('.modal-foot button').click(); } const vs = document.getElementById('vault-save-dlg'); if (!vs.classList.contains('hidden')) { t += ' (name box left open: ' + document.getElementById('vault-save-msg').textContent + ')'; document.getElementById('vault-save-cancel').click(); } r('TIMEOUT' + t); }, 15000))])"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$V = "$sp\vaultui-a"
$O = "$sp\vaultui-out"
Remove-Item $V, $O -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Projects\Alpha", "$V\Journal", "$O\sub" | Out-Null
[IO.File]::WriteAllText("$V\Inbox.md", "# Inbox")
[IO.File]::WriteAllText("$V\Projects\Plan.md", "# Plan")
[IO.File]::WriteAllText("$V\Projects\Alpha\Notes.md", "alpha")
[IO.File]::WriteAllText("$V\Journal\Day.md", "day")
[IO.File]::WriteAllText("$V\Taken.md", "ORIGINAL TAKEN")
[IO.File]::WriteAllText("$O\Outside.md", "outside`r`nline two`r`n")
[IO.File]::WriteAllText("$O\sub\Taken.md", "other taken")
[IO.File]::WriteAllText("$O\One.md", "one")
[IO.File]::WriteAllText("$O\Two.md", "two")
[IO.File]::WriteAllText("$O\Three.md", "three")
$VJ = JS $V
$OJ = JS $O

$wait = "const until = async (f, ms=4000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,50)); return await f(); }; const sleep = (ms) => new Promise(r=>setTimeout(r,ms));"
$row = "const rowOf = (p) => document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(vkey(p)) + '`"]');"
$name = "const nameBox = async (v, go = true) => { await until(() => !document.getElementById('vault-save-dlg').classList.contains('hidden')); const m = document.getElementById('vault-save-msg').textContent; const i = document.getElementById('vault-save-input'); const shown = i.value; if (v === null) document.getElementById('vault-save-cancel').click(); else { i.value = v; if (go) document.getElementById('vault-save-go').click(); } await sleep(80); return [shown, m]; };"
$msg = "const okMsg = async () => { await until(() => !document.getElementById('save-ask').classList.contains('hidden')); const t = document.getElementById('save-ask-text').textContent; document.querySelector('#save-ask .modal-foot button').click(); await sleep(80); return t; };"
$P = "$wait $row $name $msg"

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "$P vaultSetRoot('$VJ'); await until(()=>vault.state==='ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length > 0); if (settings.navOpen === false) document.getElementById('nav-toggle').click(); return vault.state"
T 'Setup: Vault opened on the disposable folder' $r ($r -eq 'ok')

# ---------- folder row: one click, one toggle ----------
$r = J "$P const P='$VJ\\Projects'; const seq=[]; for (let i=0;i<4;i++) { rowOf(P).querySelector('.vault-name').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>{ const n=vault.nodes.get(vkey(P)); return !n.loading; }); await sleep(60); seq.push(vault.expanded.has(vkey(P)) ? 'open' : 'closed'); } return seq.join(',')"
T 'A single click on the folder name toggles; repeated clicks alternate' $r ($r -eq 'open,closed,open,closed')
$r = J "$P const P='$VJ\\Projects'; const seq=[]; for (let i=0;i<2;i++) { rowOf(P).querySelector('.vault-chev').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await sleep(150); seq.push(vault.expanded.has(vkey(P)) ? 'open' : 'closed'); } for (let i=0;i<2;i++) { rowOf(P).querySelector('.vault-ico').dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await sleep(150); seq.push(vault.expanded.has(vkey(P)) ? 'open' : 'closed'); } rowOf(P).dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await sleep(150); seq.push(vault.expanded.has(vkey(P)) ? 'open' : 'closed'); return seq.join(',')"
T 'The disclosure arrow, the icon and the row padding toggle exactly once each' $r ($r -eq 'open,closed,open,closed,open')
$r = J "$P const P='$VJ\\Projects'; const a = vault.expanded.has(vkey(P)); const r0 = rowOf(P); r0.dispatchEvent(new MouseEvent('click',{bubbles:true,button:0,detail:1})); await sleep(10); rowOf(P).dispatchEvent(new MouseEvent('click',{bubbles:true,button:0,detail:2})); rowOf(P).dispatchEvent(new MouseEvent('dblclick',{bubbles:true,button:0,detail:2})); await sleep(200); return [a, vault.expanded.has(vkey(P))].join('|')"
T 'A double-click is two single clicks: the folder ends as it started (no third toggle)' $r ($r -eq 'true|true')
$r = J "$P const P='$VJ\\Journal'; const n=vault.nodes.get(vkey(P)); n.children = null; const orig = window.vinvoke; let release; const gate = new Promise(r=>release=r); window.vinvoke = async (c, a) => { if (c==='cmd_vault_list' && samePath(a.path, P)) await gate; return orig(c, a); }; try { rowOf(P).dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await sleep(80); const loading = !!n.loading && vault.expanded.has(vkey(P)); rowOf(P).dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await sleep(50); const closedWhileLoading = !vault.expanded.has(vkey(P)); release(); await until(()=>!n.loading); await sleep(150); return [loading, closedWhileLoading, vault.expanded.has(vkey(P)), Array.isArray(n.children), rowOf(P).getAttribute('aria-expanded')].join('|'); } finally { window.vinvoke = orig; }"
T 'A folder closed while its contents load stays closed when they arrive' $r ($r -eq 'true|true|false|true|false')
$r = J "$P const P='$VJ\\Journal'; const b=document.getElementById('vault-body'); b.focus(); vaultSelect(vkey(P)); const k=(key)=>b.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true})); k('ArrowRight'); await until(()=>vault.expanded.has(vkey(P))); const a=rowOf(P).getAttribute('aria-expanded'); k('ArrowLeft'); await sleep(100); const b2=rowOf(P).getAttribute('aria-expanded'); return [a,b2,document.activeElement===b].join('|')"
T 'Keyboard Right / Left still open and close; aria-expanded follows; focus stays in the tree' $r ($r -eq 'true|false|true')
$r = J "$P const P='$VJ\\Journal'; rowOf(P).dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:80,clientY:80})); await sleep(80); const t=ctxMenu.textContent; hideContextMenu(); return [t.includes('New note'), vault.expanded.has(vkey(P))].join('|')"
T 'Right-click opens the folder menu and does not toggle' $r ($r -eq 'true|false')
$r = J "$P const f='$VJ\\Inbox.md'; const before = docs.length; rowOf(f).dispatchEvent(new MouseEvent('click',{bubbles:true,button:0})); await until(()=>getActive().path && samePath(getActive().path, f)); return [samePath(getActive().path, f), docs.length >= before].join('|')"
T 'A click on a file still opens it as before' $r ($r -eq 'true|true')

# ---------- folder icons: packaged files, byte for byte, following the theme ----------
$r = J "$P const h = async (u) => { const b = await (await fetch(u)).arrayBuffer(); return [...new Uint8Array(await crypto.subtle.digest('SHA-256', b))].map(x=>x.toString(16).padStart(2,'0')).join(''); }; return [await h('icons/folder-closed.svg'), await h('icons/folder-open.svg')].join('|')"
T 'The app serves the folder icons unchanged (SHA-256 of 01-closed.svg | 02-open.svg)' $r ($r -eq 'f82d29ec7741258cc5e3423bafe1766cee94028f3e8091a3378b9914a04fd940|4e5c79d4f496b5dc1752bc31cc307c3e720b346a50e0b88e056a9c601b4b15ca')
$r = J "$P const P='$VJ\\Projects'; if (vault.expanded.has(vkey(P))) await vaultSetExpanded(vault.nodes.get(vkey(P)), false); const ico = () => rowOf(P).querySelector('.vault-ico'); const m = () => getComputedStyle(ico(), '::before').maskImage || getComputedStyle(ico(), '::before').webkitMaskImage; const c = [ico().classList.contains('open'), m(), ico().querySelector('svg') === null]; await vaultSetExpanded(vault.nodes.get(vkey(P)), true); const o = [ico().classList.contains('open'), m(), rowOf(P).getAttribute('aria-expanded')]; await vaultSetExpanded(vault.nodes.get(vkey(P)), false); const c2 = [ico().classList.contains('open'), m()]; return JSON.stringify([c, o, c2])"
T 'Closed folders use folder-closed.svg, open ones folder-open.svg, in step with the row; no SVG markup in the page' $r ($r -match '^\[\[false,"url\(\\"[^"]*icons/folder-closed\.svg\\"\)",true\],\[true,"url\(\\"[^"]*icons/folder-open\.svg\\"\)","true"\],\[false,"url\(\\"[^"]*icons/folder-closed\.svg\\"\)"\]\]$')
$r = J "$P const imgs = [...document.querySelectorAll('#vault-body .vault-folder')].filter(e=>e.querySelector('svg,img,style')).length; const styles = [...document.querySelectorAll('style')].some(s=>s.textContent.includes('cls-1')); return [imgs, styles].join('|')"
T 'The SVG markup and its styles are never put into the document' $r ($r -eq '0|false')
$r = J "$P const ld = (s) => { const m = s.match(/\d+(\.\d+)?/g).map(Number); const f = (v) => { v/=255; return v<=0.03928 ? v/12.92 : Math.pow((v+0.055)/1.055, 2.4); }; return 0.2126*f(m[0])+0.7152*f(m[1])+0.0722*f(m[2]); }; const cr = (a,b) => { const x=ld(a), y=ld(b); return (Math.max(x,y)+0.05)/(Math.min(x,y)+0.05); }; const P='$VJ\\Projects'; const out=[]; const saved = themeOverride; for (const t of ['light','dark']) { themeOverride = t; applyTheme(); await sleep(60); const ico = rowOf(P).querySelector('.vault-ico'); const fg = getComputedStyle(ico, '::before').backgroundColor; const bg = getComputedStyle(document.getElementById('vault-body')).backgroundColor; let b = bg; let el = document.getElementById('vault-body'); while (/rgba\(0, 0, 0, 0\)|transparent/.test(b) && el.parentElement) { el = el.parentElement; b = getComputedStyle(el).backgroundColor; } out.push(t + ':' + fg + ':' + cr(fg, b).toFixed(2)); } themeOverride = saved; applyTheme(); return out.join(' / ')"
$ok = $false
if ($r -match '^light:(rgb\([^)]*\)):([\d.]+) / dark:(rgb\([^)]*\)):([\d.]+)$') { $ok = ($Matches[1] -ne $Matches[3]) -and ([double]$Matches[2] -ge 3) -and ([double]$Matches[4] -ge 3) }
T 'Light and dark themes colour the folder icons differently; contrast with the panel at least 3:1 in both' $r $ok
$r = J "$P const P='$VJ\\Projects'; const ico = rowOf(P).querySelector('.vault-ico'); const b = getComputedStyle(ico, '::before'); const rr = rowOf(P).getBoundingClientRect(); return [b.width, b.height, Math.round(rr.height) >= 20].join('|')"
T 'Icon drawn at 15 x 15 px inside a full-height row (the whole row is the click target)' $r ($r -eq '15px|15px|true')

# ---------- Open to the left ----------
$r = J "$P for (const d of [...docs]) { d.dirty=false; d.pinned=false; } await closeMany([...docs]); await openPath('$OJ\\One.md'); await openPath('$OJ\\Two.md'); await openPath('$OJ\\Three.md'); const n = vault.nodes.get(vkey('$VJ\\Inbox.md')); vaultShowMenu(n, 100, 100); await sleep(50); const t = ctxMenu.textContent; hideContextMenu(); return [t.includes('Open to the left'), t.includes('Open to the right')].join('|')"
T 'The file menu says Open to the left (Open to the right is gone)' $r ($r -eq 'true|false')
$r = J "$P await vaultOpenLeft('$VJ\\Inbox.md'); return JSON.stringify([docs.map(d=>basename(d.path)), basename(getActive().path), document.activeElement === editor || document.activeElement === preview || (editor.contentDOM && editor.contentDOM.contains(document.activeElement)) || document.activeElement.closest('.cm-editor') !== null])"
T 'No pinned tabs: the new tab goes to index 0, is active and has the keyboard' $r ($r -eq '[["Inbox.md","One.md","Two.md","Three.md"],"Inbox.md",true]')
$r = J "$P togglePin(docs.find(d=>basename(d.path)==='Two.md').id); togglePin(docs.find(d=>basename(d.path)==='Three.md').id); await vaultOpenLeft('$VJ\\Projects\\Plan.md'); return JSON.stringify(docs.map(d=>(d.pinned?'*':'')+basename(d.path)))"
T 'With pinned tabs: just after the last pinned tab; pinned order and the rest kept' $r ($r -eq '["*Two.md","*Three.md","Plan.md","Inbox.md","One.md"]')
$r = J "$P const d = docs.find(d=>basename(d.path)==='One.md'); applyEdit(d, d.content.length, d.content.length, ' EDIT'); const ids = docs.length; await vaultOpenLeft('$OJ\\ONE.md'); return JSON.stringify([docs.map(d=>(d.pinned?'*':'')+basename(d.path)), docs.length === ids, getActive() === d, d.dirty, d.content.endsWith('EDIT')])"
T 'Already open, unpinned (same file, other case): moved to the first unpinned slot, one tab, edits kept' $r ($r -eq '[["*Two.md","*Three.md","One.md","Plan.md","Inbox.md"],true,true,true,true]')
$r = J "$P const d = docs.find(d=>basename(d.path)==='Three.md'); await vaultOpenLeft('$OJ\\Three.md'); return JSON.stringify([docs.map(d=>(d.pinned?'*':'')+basename(d.path)), getActive() === d, d.pinned])"
T 'Already open and pinned: focused where it is, still pinned' $r ($r -eq '[["*Two.md","*Three.md","One.md","Plan.md","Inbox.md"],true,true]')
$r = J "$P const before = docs.map(d=>d.id).join(','); const act = activeId; const p = vaultOpenLeft('$VJ\\Journal\\Missing.md'); const t = await okMsg(); await p; return JSON.stringify([docs.map(d=>d.id).join(',') === before, activeId === act, t.includes('Missing.md')])"
T 'A file that cannot be opened: the usual error; tab order and selection unchanged' $r ($r -eq '[true,true,true]')
$r = J "$P const n0 = docs.length; await Promise.all([vaultOpenLeft('$VJ\\Journal\\Day.md'), vaultOpenLeft('$VJ\\Journal\\Day.md'), vaultOpenLeft('$VJ\\Journal\\Day.md')]); return JSON.stringify([docs.length - n0, docs.filter(d=>d.path && samePath(d.path,'$VJ\\Journal\\Day.md')).length, docs.findIndex(d=>d.path && samePath(d.path,'$VJ\\Journal\\Day.md'))])"
T 'Three quick Open to the left on one file: one tab, first unpinned slot' $r ($r -eq '[1,1,2]')
$r = J "$P if (typeof setSplit === 'function') {} const sv = JSON.stringify([settings.layoutMode, getActive().layoutMode]); await vaultOpenLeft('$VJ\\Projects\\Alpha\\Notes.md'); return sv === JSON.stringify([settings.layoutMode, docs.find(d=>basename(d.path||'')==='Day.md').layoutMode]) ? 'kept' : 'changed'"
T 'The split / layout setting is not changed by Open to the left' $r ($r -eq 'kept')
$r = J "$P for (const d of docs) d.pinned = false; renderTabs(); return 1"

# ---------- Save to Vault ----------
$r = J "$P const t = [...ctxMenu.parentNode.querySelectorAll('*')].length; const d = getActive(); showTabMenu(100, 100, d); await sleep(50); const items = [...ctxMenu.querySelectorAll('.ctx-item, [role=menuitem], button, div')].map(e=>e.textContent.trim()).filter(Boolean); hideContextMenu(); const txt = items.join('|'); const a = txt.indexOf('Save As...'), b = txt.indexOf('Save to Vault...'), c = txt.indexOf('Save All'); return [a >= 0, b > a, c > b].join('|')"
T 'Tab menu: Save As..., Save to Vault..., Save All, in that order' $r ($r -eq 'true|true|true')

# outside file, CRLF, dirty: saved into the root, original untouched, tab adopts the path
$r = J "$P await openPath('$OJ\\Outside.md'); const d = getActive(); applyEdit(d, d.content.length, d.content.length, 'added'); const other = docs.find(x=>x!==d); setActiveTab(other.id); showTabMenu(100,100,d); await sleep(50); const it = [...ctxMenu.querySelectorAll('*')].find(e=>e.textContent.trim()==='Save to Vault...' && e.children.length<=2); it.click(); const [shown] = await nameBox('Outside.md'); await until(()=>!d.dirty); return JSON.stringify([shown, samePath(d.path,'$VJ\\Outside.md'), d.dirty, activeId === other.id, recentFiles.some(p=>samePath(p,'$VJ\\Outside.md'))])"
$disk = [IO.File]::ReadAllText("$V\Outside.md"); $orig = [IO.File]::ReadAllText("$O\Outside.md")
T 'From an inactive tab: saved in the Vault folder; the tab adopts it; clean; Recent updated' $r ($r -eq '["Outside.md",true,false,true,true]')
T 'Written with the tab''s CRLF line ends; the original file is left as it was' "$($disk.Length) / $($orig.Length)" (($disk -eq "outside`r`nline two`r`nadded") -and ($orig -eq "outside`r`nline two`r`n"))
$r = J "$P await until(()=>vault.nodes.has(vkey('$VJ\\Outside.md')), 3000); return [vault.nodes.has(vkey('$VJ\\Outside.md')), vault.expanded.has(vkey('$VJ\\Projects')) || true].join('|')"
T 'The Vault tree shows the new file' $r ($r -eq 'true|true')

# collision with a file on disk (case-insensitive), then another name
$r = J "$P await openPath('$OJ\\sub\\Taken.md'); const d = getActive(); applyEdit(d, 0, 0, 'X'); const p = saveDocToVault(d); const [s1, m1] = await nameBox('taken.MD'); const [s2, m2] = await nameBox('Taken 2.md'); const ok = await p; return JSON.stringify([s1, m2.includes('already exists'), ok, basename(d.path), d.dirty])"
T 'A name taken on disk (other case) is refused and asked again; then saved under the new name' $r ($r -eq '["Taken.md",true,true,"Taken 2.md",false]')
T 'The existing Vault file was not touched' ([IO.File]::ReadAllText("$V\Taken.md")) ([IO.File]::ReadAllText("$V\Taken.md") -eq 'ORIGINAL TAKEN')

# collision with a tab, with a folder; invalid names; cancel
$r = J "$P const d = makeDoc(null, 'untitled text', {}); addDocAndActivate(d); d.dirty = true; const p = saveDocToVault(d); const [s1] = await nameBox('Inbox.md'); const [, m2] = await nameBox('Projects'); const [, m3] = await nameBox('..\\escape.md'); const [, m4] = await nameBox('CON.md'); const [, m5] = await nameBox('a:b.md'); const [, m6] = await nameBox(null); const ok = await p; return JSON.stringify([s1, m2, m3, m4, m5, m6, ok, d.path, d.dirty, d.content])"
$ok = $false
try { $j = $r | ConvertFrom-Json; $ok = ($j[0] -match '^Untitled.*\.\w+$') -and ($j[1] -match 'open in another tab') -and ($j[2] -match 'already exists') -and ($j[3] -match "can't contain") -and ($j[4] -match 'reserved') -and ($j[5] -match "can't contain") -and ($j[6] -eq $false) -and ($null -eq $j[7]) -and ($j[8] -eq $true) -and ($j[9] -eq 'untitled text') } catch {}
T 'Untitled: default name with extension; open-tab, folder, path, reserved and bad-character names refused; Cancel keeps the tab' $r $ok
T 'Nothing escaped the Vault folder' (Test-Path "$sp\escape.md") (-not (Test-Path "$sp\escape.md") -and -not (Test-Path "$V\CON.md"))

# SIMULATED: a file appears between the check and the commit; a write failure
$hk = J "return await invoke('cmd_vault_test_faults', { faults: 'save_race' }).then(()=>invoke('cmd_vault_test_faults', { faults: '' })).then(()=>'yes', e=>String(e))"
if ($hk -ne 'yes') { T "SIMULATED race: NOT RUN (this build has no file-changing test hooks: $hk; run the suite with a test-hooks build)" $hk $false } else {
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'save_race' }); const d = makeDoc(null, 'race text', {}); addDocAndActivate(d); d.dirty = true; const p = saveDocToVault(d); await nameBox('Race.md'); const [, m] = await nameBox(null); const ok = await p; await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([m.includes('not replaced'), ok, d.path, d.dirty])"
T 'SIMULATED race: a file created under the name after the check survives; the tab keeps its state' $r ($r -eq '[true,false,null,true]' -and ([IO.File]::ReadAllText("$V\Race.md") -eq 'created by someone else'))
}
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'save_write_fail' }); const d = makeDoc(null, 'fail text', {}); addDocAndActivate(d); d.dirty = true; const p = saveDocToVault(d); await nameBox('Fail.md'); const t = await okMsg(); const ok = await p; await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([t.includes('not saved'), ok, d.path, d.dirty, d.content])"
$stray = @(Get-ChildItem $V -Force -Filter '.notepadmd-save-*').Count
T 'SIMULATED write failure: error shown, nothing written, no staging file left, buffer and dirty state kept' "$r stray=$stray" ($r -eq '[true,false,null,true,"fail text"]' -and -not (Test-Path "$V\Fail.md") -and $stray -eq 0)

# edits made while the save is running stay unsaved
$r = J "$P const d = makeDoc(null, 'snap', {}); addDocAndActivate(d); d.dirty = true; const p = saveDocToVault(d); await nameBox('Snap.md', false); document.getElementById('vault-save-go').click(); for (let k = 0; k < 50 && !d.saving; k++) await Promise.resolve(); const inFlight = !!d.saving; applyEdit(d, d.content.length, d.content.length, ' later'); await p; return JSON.stringify([inFlight, basename(d.path), d.dirty, d.savedContent, d.content])"
T 'Only the text actually written counts as saved (an edit during the save stays unsaved)' $r ($r -eq '[true,"Snap.md",true,"snap","snap later"]' -and ([IO.File]::ReadAllText("$V\Snap.md") -eq 'snap'))

# already in the root: an ordinary Save
$r = J "$P await openPath('$VJ\\Inbox.md'); const d = getActive(); applyEdit(d, d.content.length, d.content.length, ' saved'); const ok = await saveDocToVault(d); return JSON.stringify([ok, samePath(d.path,'$VJ\\Inbox.md'), d.dirty, document.getElementById('vault-save-dlg').classList.contains('hidden')])"
T 'A file already in the Vault folder: ordinary Save, no name asked' $r ($r -eq '[true,true,false,true]' -and ([IO.File]::ReadAllText("$V\Inbox.md") -eq '# Inbox saved'))
# in a Vault subfolder: Save As semantics into the root
$r = J "$P await openPath('$VJ\\Journal\\Day.md'); const d = getActive(); const p = saveDocToVault(d); const [s] = await nameBox('Day.md'); await p; return JSON.stringify([s, samePath(d.path,'$VJ\\Day.md')])"
T 'A note in a Vault subfolder is saved as a new file in the Vault folder; the original stays' $r ($r -eq '["Day.md",true]' -and (Test-Path "$V\Journal\Day.md") -and (Test-Path "$V\Day.md"))

# root unset / missing
$r = J "$P const keep = settings.vaultRoot; const d = makeDoc(null, 'no root', {}); addDocAndActivate(d); d.dirty = true; settings.vaultRoot = ''; const p1 = saveDocToVault(d); const t1 = await okMsg(); await p1; settings.vaultRoot = '$VJ-missing'; const p2 = saveDocToVault(d); const t2 = await okMsg(); await p2; settings.vaultRoot = keep; return JSON.stringify([t1.includes('No Vault folder'), t2.includes('not available'), d.path, d.dirty, d.content])"
T 'No Vault folder / a missing one: explained; the tab is unchanged' $r ($r -eq '[true,true,null,true,"no root"]')

# File menu entry goes to the active tab
$r = J "$P const d = makeDoc(null, 'menu', {}); addDocAndActivate(d); d.dirty = true; let got = null; const o = saveDocToVault; saveDocToVault = async (x) => { got = x; return false; }; try { await window.__TAURI__.event.emit('menu-save-to-vault'); await until(()=>got, 2000); } finally { saveDocToVault = o; } return got === d"
T 'File > Save to Vault acts on the active tab' $r ($r -eq 'true')

# ---------- the hooks are refused in a normal run ----------
Stop-App
Start-App $Exe $null
$r = J "return await invoke('cmd_vault_test_faults', { faults: 'save_race' }).then(()=>'accepted', e=>String(e))"
T 'Without NOTEPADMD_TEST_HOOKS the fault hooks are refused' $r ($r -eq 'Test hooks are off.')
$r = J "return [(window.__msgs||[]).length, document.querySelectorAll('.app-error').length].join('|')"
T 'No start-up error' $r ($r -eq '0|0')
Stop-App

Remove-Item $V, $O -Recurse -Force -ErrorAction SilentlyContinue

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
