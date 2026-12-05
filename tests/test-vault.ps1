param([string]$Exe)
# Pack #1: the Vault (left panel). Every file it touches is made here, in the test folder
# (NOTEPADMD_TEST_DIR, default %TEMP%\notepadmd-tests\vault-*): never real notes.
# The Windows folder picker can't be driven from a test, so the folder it would return is passed
# straight to the function it feeds (vaultSetRoot / vaultMove).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"   # as it happens, so a stuck run still shows how far it got
}
# Every check gives up after 15 s; a dialog left open by a failed step is closed so the next check can run.
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => { const box = document.getElementById('save-ask'); let t = ''; if (!box.classList.contains('hidden')) { t = ' (dialog left open: ' + document.getElementById('save-ask-text').textContent + ')'; box.querySelector('.modal-foot button').click(); } r('TIMEOUT' + t); }, 15000))])"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }   # a path inside a JS '...' string

$V = "$sp\vault-a"
Remove-Item $V, "$sp\vault-b", "$sp\vault-big", "$sp\vault-ext" -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Projects\Alpha", "$V\Journal", "$V\Empty", "$sp\vault-ext" | Out-Null
[IO.File]::WriteAllText("$V\Inbox.md", "# Inbox`nfirst line`nthe needle is here`nlast")
[IO.File]::WriteAllText("$V\Projects\Plan.md", "# Plan`nstep one`nanother needle, and NEEDLE again`n")
[IO.File]::WriteAllText("$V\Projects\Alpha\Notes.md", "alpha notes")
[IO.File]::WriteAllText("$V\Journal\2026-01-01.md", "new year")
[IO.File]::WriteAllText("$V\Journal\Plan.md", "a second Plan.md, in Journal")
[IO.File]::WriteAllText("$V\data.txt", "plain text")
[IO.File]::WriteAllText("$sp\vault-ext\Dropped.md", "from outside")
$VJ = JS $V

$wait = "const until = async (f, ms=4000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,50)); return await f(); };"
$rowNames = "[...document.querySelectorAll('#vault-body .vault-row[data-key] .vault-name')].map(e=>e.textContent)"
$dlg = "document.getElementById('save-ask')"
$answer = "const answer = async (a) => { await until(() => !$dlg.classList.contains('hidden')); const t = document.getElementById('save-ask-text').textContent; const b = document.getElementById('save-ask-' + a); if (!b) { document.querySelector('#save-ask .modal-foot button').click(); return 'NO BUTTON ' + a + ' in: ' + t; } b.click(); await new Promise(r=>setTimeout(r,100)); return t; };"
$P = "$wait $answer"

# ---------- first start: panel closed, then the empty Vault ----------
Start-App $Exe $null
$r = J "return JSON.stringify([document.getElementById('nav').classList.contains('hidden'), settings.navOpen, settings.vaultRoot, !!document.getElementById('nav-toggle')])"
T 'First start: side panel closed, no Vault folder, toggle button present' $r ($r -eq '[true,false,"",true]')
$r = J "$P document.getElementById('nav-toggle').click(); await until(()=>!document.getElementById('nav').classList.contains('hidden')); return JSON.stringify([settings.navOpen, settings.navView, document.querySelector('#vault-body .vault-empty-title') && document.querySelector('#vault-body .vault-empty-title').textContent, !!document.getElementById('vault-choose'), document.getElementById('vault-query').disabled, Math.round(document.getElementById('nav').getBoundingClientRect().width)])"
T 'Toggle opens the Vault view: "No folder selected" with Choose Vault Folder, search disabled, 240 px' $r ($r -eq '[true,"vault","Vault",true,true,240]')
$r = J "return document.querySelector('#vault-body .vault-empty').textContent"
T 'Empty state says "No folder selected."' $r ($r -match 'No folder selected\.')

# ---------- choose a folder: lazy tree ----------
$sw = [Diagnostics.Stopwatch]::StartNew()
$r = J "$P vaultSetRoot('$VJ'); await until(()=>vault.state==='ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length > 0); return JSON.stringify($rowNames)"
$ms = $sw.ElapsedMilliseconds
T 'Vault lists the top level (folders first, then files); subfolders are not read yet' "$r ($ms ms)" ($r -eq '["Empty","Journal","Projects","data.txt","Inbox.md"]' -or $r -eq '["Empty","Journal","Projects","Inbox.md","data.txt"]')
$r = J "return JSON.stringify([vault.nodes.get(vkey('$VJ\\Projects')).children, document.getElementById('vault-query').disabled])"
T 'Projects not read until opened; search enabled' $r ($r -eq '[null,false]')
$r = J "$P const row = document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(vkey('$VJ\\Projects')) + '`"] .vault-chev'); row.click(); await until(()=>vault.nodes.get(vkey('$VJ\\Projects')).children); await new Promise(r=>setTimeout(r,100)); return JSON.stringify([$rowNames, settings.vaultExpanded])"
T 'Chevron opens Projects; open folder remembered' $r ($r -eq "[[`"Empty`",`"Journal`",`"Projects`",`"Alpha`",`"Plan.md`",`"data.txt`",`"Inbox.md`"],[`"$($V.Replace('\','\\'))\\Projects`"]]" -or $r -eq "[[`"Empty`",`"Journal`",`"Projects`",`"Alpha`",`"Plan.md`",`"Inbox.md`",`"data.txt`"],[`"$($V.Replace('\','\\'))\\Projects`"]]")
$r = J "const rows=[...document.querySelectorAll('#vault-body .vault-row[data-key]')]; const a=rows.find(e=>e.textContent.includes('Alpha')), p=rows.find(e=>e.textContent.includes('Projects')); return parseInt(a.style.paddingLeft) - parseInt(p.style.paddingLeft)"
T 'Children are indented under their folder' $r ([int]$r -gt 0)

# ---------- single click opens a file; its row is highlighted ----------
$r = J "$P const row = [...document.querySelectorAll('#vault-body .vault-row[data-key]')].find(e=>e.textContent==='Inbox.md'); row.click(); await until(()=>getActive().path && samePath(getActive().path, '$VJ\\Inbox.md')); await new Promise(r=>setTimeout(r,100)); const act=document.querySelector('#vault-body .vault-row.active-file'); return JSON.stringify([basename(getActive().path), act && act.textContent, docs.length])"
T 'Click on a file opens it; its row shows as the open file' $r ($r -eq '["Inbox.md","Inbox.md",1]')
$r = J "$P const row = [...document.querySelectorAll('#vault-body .vault-row[data-key]')].find(e=>e.textContent==='Inbox.md'); row.click(); await new Promise(r=>setTimeout(r,300)); return docs.length"
T 'Clicking it again does not open a second tab' $r ($r -eq 1)

# ---------- keyboard ----------
$r = J "$P const b=document.getElementById('vault-body'); b.focus(); vaultSelect(vkey('$VJ\\Empty')); const k=(key,o={})=>b.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true,...o})); k('ArrowDown'); const a=vault.nodes.get(vault.selKey).name; k('ArrowRight'); await until(()=>vault.nodes.get(vkey('$VJ\\Journal')).children); k('ArrowRight'); const c=vault.nodes.get(vault.selKey).name; k('ArrowLeft'); const d=vault.nodes.get(vault.selKey).name; k('ArrowLeft'); const e=vault.expanded.has(vkey('$VJ\\Journal')); k('End'); const f=vault.nodes.get(vault.selKey).name; k('Home'); const g=vault.nodes.get(vault.selKey).name; return JSON.stringify([a,c,d,e,f,g])"
T 'Keys: Down, Right opens / enters, Left goes up / closes, End, Home' $r ($r -match '^\["Journal","2026-01-01.md","Journal",false,"(data.txt|Inbox.md)","Empty"\]$')
$r = J "$P const b=document.getElementById('vault-body'); vaultSelect(vkey('$VJ\\data.txt')); b.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>samePath(getActive().path||'', '$VJ\\data.txt')); return basename(getActive().path) + '|' + docs.length"
T 'Enter on a file opens it' $r ($r -eq 'data.txt|2')
$r = J "$P let leaked=false; const h=()=>{leaked=true}; const b=document.getElementById('vault-body'); b.focus(); vaultSelect(vkey('$VJ\\data.txt')); const before=getActive().id; const ev=new KeyboardEvent('keydown',{key:'Delete',bubbles:true,cancelable:true}); document.addEventListener('keydown',h); b.dispatchEvent(ev); document.removeEventListener('keydown',h); const t = await answer('cancel'); return JSON.stringify([leaked, t.includes('data.txt'), t.includes('Recycle Bin'), getActive().id===before])"
T 'Delete key asks first (path shown, Recycle Bin); the key does not reach the editor; Cancel keeps it' $r ($r -eq '[false,true,true,true]')

# ---------- context menus, in the order of the spec ----------
$r = J "$P const n=vault.nodes.get(vkey('$VJ\\Inbox.md')); vaultShowMenu(n, 100, 100); await new Promise(r=>setTimeout(r,50)); const t=ctxMenu.textContent; hideContextMenu(); return t"
T 'File menu items' $r ($r -match 'Open in new tab.*Open to the left.*Make a copy.*Move file to\.\.\..*Bookmark\.\.\..*Merge entire file with\.\.\..*Copy path.*Show in system explorer.*Rename.*Delete')
$r = J "$P const n=vault.nodes.get(vkey('$VJ\\Journal')); vaultShowMenu(n, 100, 100); await new Promise(r=>setTimeout(r,50)); const t=ctxMenu.textContent; hideContextMenu(); return t"
T 'Folder menu items' $r ($r -match 'New note.*New folder.*Make a copy.*Move folder to\.\.\..*Search in folder.*Bookmark\.\.\..*Copy path.*Show in system explorer.*Rename\.\.\..*Delete')

# ---------- new note / new folder ----------
$r = J "$P await vaultNewItem(vault.nodes.get(vkey('$VJ\\Journal')), 'note'); const inp=vault.edit.input; const sel=[inp.value, inp.selectionStart, inp.selectionEnd]; inp.value='Today.md'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>getActive().path && basename(getActive().path)==='Today.md'); return JSON.stringify([sel, basename(getActive().path), vault.nodes.has(vkey('$VJ\\Journal\\Today.md'))])"
T 'New note: name box at the top of the folder (Untitled.md, stem selected); Enter creates and opens it' $r ($r -eq '[["Untitled.md",0,8],"Today.md",true]')
T 'New note exists on disk, empty' ((Test-Path "$V\Journal\Today.md") -and (Get-Item "$V\Journal\Today.md").Length -eq 0) ((Test-Path "$V\Journal\Today.md") -and (Get-Item "$V\Journal\Today.md").Length -eq 0)
$r = J "$P await vaultNewItem(vault.nodes.get(vkey('$VJ\\Journal')), 'note'); const inp=vault.edit.input; inp.value='Today.md'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); const t = await answer('ok'); const still=!!vault.edit; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true})); return JSON.stringify([t, still, !!vault.edit])"
T 'New note with a name already taken: error, nothing overwritten, Esc cancels' $r ($r -match '^\[".+",true,false\]$' -and (Get-Item "$V\Journal\Today.md").Length -eq 0)
$r = J "$P await vaultNewItem(vault.root, 'folder'); const inp=vault.edit.input; inp.value='..\\escape'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); const t = await answer('ok'); inp.value='Archive'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>vault.nodes.has(vkey('$VJ\\Archive'))); return JSON.stringify([t.length>0, vault.nodes.has(vkey('$VJ\\Archive'))])"
T 'New folder: a name with a path in it is refused; then "Archive" is made' $r ($r -eq '[true,true]' -and (Test-Path "$V\Archive") -and -not (Test-Path "$sp\escape"))

# ---------- rename an open file with unsaved edits ----------
$r = J "$P await openPath('$VJ\\Inbox.md'); const d=getActive(); applyEdit(d, d.content.length, d.content.length, '\nUNSAVED'); const n=vault.nodes.get(vkey('$VJ\\Inbox.md')); vaultStartRename(n); const inp=vault.edit.input; const sel=[inp.selectionStart, inp.selectionEnd]; inp.value='Inbox renamed.md'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>!vault.edit); return JSON.stringify([sel, basename(d.path), d.dirty, d.content.endsWith('UNSAVED'), document.querySelector('.tab.active .tab-title').textContent, recentFiles.some(p=>samePath(p,'$VJ\\Inbox renamed.md')), recentFiles.some(p=>samePath(p,'$VJ\\Inbox.md'))])"
T 'Rename (F2 box selects the name without .md): the open tab follows, unsaved text kept, Recent Files updated' $r ($r -eq '[[0,5],"Inbox renamed.md",true,true,"Inbox renamed.md",true,false]')
T 'Renamed on disk; the saved text was not changed' "$((Test-Path "$V\Inbox renamed.md")) $((Test-Path "$V\Inbox.md"))" ((Test-Path "$V\Inbox renamed.md") -and -not (Test-Path "$V\Inbox.md") -and ([IO.File]::ReadAllText("$V\Inbox renamed.md") -notmatch 'UNSAVED'))
$r = J "$P await new Promise(r=>setTimeout(r,2500)); await checkExternalChanges(); const d=getActive(); return JSON.stringify([!!d.missing, !!d.conflict, document.getElementById('disk-notice') ? document.getElementById('disk-notice').classList.contains('hidden') : true])"
T 'No false "changed / deleted on disk" warning after the rename' $r ($r -eq '[false,false,true]')
$r = J "$P const d=getActive(); await saveDocGeneric(d, false); return JSON.stringify([d.dirty, basename(d.path)])"
T 'Saving writes to the new name' "$r" ($r -eq '[false,"Inbox renamed.md"]' -and ([IO.File]::ReadAllText("$V\Inbox renamed.md") -match 'UNSAVED'))

# ---------- rename a folder holding an open file ----------
$r = J "$P await openPath('$VJ\\Projects\\Alpha\\Notes.md'); const d=getActive(); vaultSetExpanded(vault.nodes.get(vkey('$VJ\\Projects\\Alpha')), true); await new Promise(r=>setTimeout(r,200)); vaultStartRename(vault.nodes.get(vkey('$VJ\\Projects'))); const inp=vault.edit.input; inp.value='Work'; inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>!vault.edit); await new Promise(r=>setTimeout(r,200)); return JSON.stringify([relToRoot(d.path), settings.vaultExpanded.map(relToRoot).sort(), vault.nodes.has(vkey('$VJ\\Work\\Alpha\\Notes.md'))])"
T 'Folder rename: open tab inside it and the open folders follow' $r ($r -eq '["Work\\Alpha\\Notes.md",["Journal","Work","Work\\Alpha"],true]')

# ---------- move, with a name already taken ----------
$r = J "$P const p = vaultMove('$VJ\\Work\\Plan.md', '$VJ\\Journal'); const t = await answer('both'); const ok = await p; return JSON.stringify([ok, t.includes('already exists'), vault.nodes.has(vkey('$VJ\\Journal\\Plan copy.md'))])"
T 'Keep both: moved as "Plan copy.md", the other Plan.md untouched' $r ($r -eq '[true,true,true]' -and (Test-Path "$V\Journal\Plan copy.md") -and -not (Test-Path "$V\Work\Plan.md") -and ([IO.File]::ReadAllText("$V\Journal\Plan.md") -eq 'a second Plan.md, in Journal'))
$r = J "$P await openPath('$VJ\\Journal\\2026-01-01.md'); const d=getActive(); const ok = await vaultMove('$VJ\\Journal\\2026-01-01.md', '$VJ\\Archive'); return JSON.stringify([ok, relToRoot(d.path)])"
T 'Move an open file: its tab follows' $r ($r -eq '[true,"Archive\\2026-01-01.md"]')
$r = J "$P const p = vaultMove('$VJ\\Work', '$VJ\\Work\\Alpha'); const t = await answer('ok'); return JSON.stringify([await p, t])"
T 'A folder cannot be moved into itself' $r ($r -match '^\[false,".+"\]$' -and (Test-Path "$V\Work\Alpha\Notes.md"))

# ---------- copy ----------
$r = J "$P await vaultCopy(vault.nodes.get(vkey('$VJ\\data.txt'))); return JSON.stringify([vault.nodes.has(vkey('$VJ\\data copy.txt')), vault.selKey===vkey('$VJ\\data copy.txt')])"
T 'Make a copy: "data copy.txt" next to it, selected' $r ($r -eq '[true,true]' -and ([IO.File]::ReadAllText("$V\data copy.txt") -eq 'plain text'))

# ---------- open to the left ----------
$r = J "$P await openPath('$VJ\\data.txt'); setActiveTab(docs[docs.length-1].id); await vaultOpenLeft('$VJ\\Journal\\Plan.md'); return JSON.stringify([docs.findIndex(d=>d.path && samePath(d.path,'$VJ\\Journal\\Plan.md')), samePath(getActive().path,'$VJ\\Journal\\Plan.md')])"
T 'Open to the left: the new tab goes first (nothing pinned) and is active' $r ($r -eq '[0,true]')

# ---------- merge ----------
$r = J "$P await openPath('$VJ\\Journal\\Plan copy.md'); const a=getActive(); const ac=a.content; const B='$VJ\\Archive\\2026-01-01.md'; dialogApi.open = async () => B; const p = vaultMerge(vault.nodes.get(vkey('$VJ\\Journal\\Plan copy.md'))); const t = await answer('a'); await answer('ok'); await p; return JSON.stringify([t.includes('A: '), getActive()===a, a.content === ac + (ac.endsWith('\n')?'':'\n') + 'new year', a.dirty])"
T 'Merge: B added to the end of A on a new line, in the editor, not saved' $r ($r -eq '[true,true,true,true]' -and ([IO.File]::ReadAllText("$V\Journal\Plan copy.md") -notmatch 'new year'))

# ---------- delete ----------
$r = J "$P await openPath('$VJ\\data copy.txt'); const id=getActive().id; const p = vaultDelete(vault.nodes.get(vkey('$VJ\\data copy.txt'))); await answer('recycle'); await p; return JSON.stringify([docs.some(d=>d.id===id), vault.nodes.has(vkey('$VJ\\data copy.txt'))])"
T 'Delete a clean open file: to the Recycle Bin, its tab closes' $r ($r -eq '[false,false]' -and -not (Test-Path "$V\data copy.txt"))
$r = J "$P const d = docs.find(x=>x.path && samePath(x.path,'$VJ\\Journal\\Plan copy.md')); const p = vaultDelete(vault.nodes.get(vkey('$VJ\\Journal\\Plan copy.md'))); const t = await answer('recycle'); await p; return JSON.stringify([t.includes('unsaved'), docs.includes(d), !!d.missing, d.dirty, d.content.includes('new year')])"
T 'Delete a file with unsaved edits: warned, tab kept with its text, marked deleted' $r ($r -eq '[true,true,true,true,true]' -and -not (Test-Path "$V\Journal\Plan copy.md"))
$r = J "$P const p = vaultDelete(vault.nodes.get(vkey('$VJ\\Empty'))); const t = await answer('recycle'); await p; return t.includes('everything in it')"
T 'Delete a folder: the warning says everything in it goes' $r ($r -eq 'true' -and -not (Test-Path "$V\Empty"))

# ---------- search: names and contents ----------
$r = J "$P const q=document.getElementById('vault-query'); q.value='plan'; q.dispatchEvent(new Event('input')); await until(()=>vault.search.active && !vault.search.running && vault.search.done); return JSON.stringify([[...document.querySelectorAll('#vault-results .vault-hit .vault-name')].map(e=>e.textContent), document.getElementById('vault-body').classList.contains('hidden'), document.getElementById('vault-status').textContent])"
T 'Name search (case-insensitive): Plan.md found, tree hidden meanwhile' $r ($r -match '^\[\["Plan.md"\],true,"1 match"\]$')
[IO.File]::WriteAllText("$V\Work\Alpha\Needle.md", "alpha`nanother needle`nand NEEDLE again`n")
$r = J "$P document.querySelector('#vault-mode-contents').click(); await until(()=>settings.vaultSearchMode==='contents' && !vault.search.running); const q=document.getElementById('vault-query'); q.value='needle'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return JSON.stringify([settings.vaultSearchMode, vault.search.hits.map(h=>h.name+':'+h.count).sort(), document.querySelectorAll('#vault-results .vault-line mark').length])"
T 'Content search: files, match counts and highlighted lines' $r ($r -eq '["contents",["Inbox renamed.md:1","Needle.md:2"],3]')
$r = J "$P const line=[...document.querySelectorAll('#vault-results .vault-line')].find(e=>vault.search.hits[+e.dataset.i].name==='Inbox renamed.md'); line.click(); await until(()=>basename(getActive().path||'')==='Inbox renamed.md'); await new Promise(r=>setTimeout(r,200)); const d=getActive(); return JSON.stringify([findState.navLine && findState.navLine.line, d.content.split('\n')[2]])"
T 'Clicking a matching line opens the file at that line' $r ($r -eq '[2,"the needle is here"]')
$r = J "$P vaultSearchIn(vault.nodes.get(vkey('$VJ\\Work'))); const q=document.getElementById('vault-query'); q.value='needle'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return JSON.stringify([document.getElementById('vault-scope-name').textContent, vault.search.hits.map(h=>h.name)])"
T 'Search in folder: only that folder is searched' $r ($r -eq '["Work",["Needle.md"]]')
$r = J "$P document.getElementById('vault-scope-clear').click(); await until(()=>!vault.search.running && vault.search.done); const q=document.getElementById('vault-query'); q.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true})); return JSON.stringify([vault.scope, q.value, vault.search.active, document.getElementById('vault-body').classList.contains('hidden'), settings.vaultExpanded.length > 0])"
T 'Escape clears the search; the tree and its open folders come back' $r ($r -eq '[null,"",false,false,true]')
J "document.querySelector('#vault-mode-names').click(); return 1" | Out-Null

# ---------- bookmarks ----------
$r = J "$P vaultToggleBookmark('$VJ\\Archive', true); vaultToggleBookmark('$VJ\\Inbox renamed.md', false); await new Promise(r=>setTimeout(r,100)); return JSON.stringify([document.getElementById('vault-bookmarks').classList.contains('hidden'), [...document.querySelectorAll('#vault-bm-list .vault-name')].map(e=>e.textContent)])"
T 'Bookmarks: a folder and a file, listed under the tree' $r ($r -eq '[false,["Archive","Inbox renamed.md"]]')
$r = J "$P const p = vaultMove('$VJ\\Inbox renamed.md', '$VJ\\Archive'); await p; return JSON.stringify(settings.vaultBookmarks.map(b=>relToRoot(b.path)))"
T 'A bookmarked file that is moved here keeps its bookmark' $r ($r -eq '["Archive","Archive\\Inbox renamed.md"]')
Remove-Item "$V\Archive\Inbox renamed.md"
$r = J "$P await vaultCheckBookmarks(); return JSON.stringify([...document.querySelectorAll('#vault-bm-list .vault-row')].map(e=>e.classList.contains('missing')))"
T 'A bookmark whose file was removed outside the app is shown as missing (kept)' $r ($r -eq '[false,true]')

# ---------- outside changes, refresh ----------
New-Item -ItemType Directory "$V\Made outside" | Out-Null
[IO.File]::WriteAllText("$V\Made outside\x.md", "x")
$r = J "$P await vaultRefresh(); return vault.nodes.has(vkey('$VJ\\Made outside'))"
T 'Refresh shows a folder made outside the app' $r ($r -eq 'true')

# ---------- files dropped from Explorer ----------
$r = J "$P const row=document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(vkey('$VJ\\Journal')) + '`"]'); const rc=row.getBoundingClientRect(); const dpr=devicePixelRatio; const pos={x:(rc.left+30)*dpr, y:(rc.top+5)*dpr}; const over=vaultExternalDragOver({position:pos}); const hl=vault.extTarget===vkey('$VJ\\Journal'); const handled = await vaultExternalDrop({paths:['$(JS "$sp\vault-ext\Dropped.md")'], position:pos}); return JSON.stringify([over, hl, handled, vault.nodes.has(vkey('$VJ\\Journal\\Dropped.md'))])"
T 'Drop from Explorer on a Vault folder: highlighted, then copied into it' $r ($r -eq '[true,true,true,true]' -and (Test-Path "$V\Journal\Dropped.md") -and (Test-Path "$sp\vault-ext\Dropped.md"))
$r = J "$P const ws=document.getElementById('workspace').getBoundingClientRect(); const dpr=devicePixelRatio; return JSON.stringify([vaultExternalDragOver({position:{x:(ws.left+200)*dpr,y:(ws.top+200)*dpr}}), await vaultExternalDrop({paths:[], position:{x:(ws.left+200)*dpr,y:(ws.top+200)*dpr}})])"
T 'A drop on the editor is not taken by the Vault (it opens the files, as before)' $r ($r -eq '[false,false]')

# ---------- odd names: markup-looking, Unicode, very long ----------
$odd = '&lt;i&gt;x&amp;y ünï 日本 😀.md'
$long = ('L' * 200) + '.md'
[IO.File]::WriteAllText("$V\$odd", "odd")
[IO.File]::WriteAllText("$V\$long", "long")
$oddJ = JS $odd
$r = J "$P await vaultRefresh(); const rows=[...document.querySelectorAll('#vault-body .vault-row[data-key]')]; const o=rows.find(e=>e.querySelector('.vault-name').textContent==='$oddJ'); const l=rows.find(e=>e.querySelector('.vault-name').textContent==='$long'); return JSON.stringify([!!o, o && !o.querySelector('i'), !!l, l && l.scrollWidth <= document.getElementById('vault-body').clientWidth + 1])"
T 'Names that look like HTML, Unicode and 200-character names are shown as plain text, within the panel' $r ($r -eq '[true,true,true,true]')
$r = J "$P await openPath('$VJ\\$oddJ'); return JSON.stringify([basename(getActive().path), getActive().content])"
T 'The Unicode-named file opens' $r ($r -eq "[`"$oddJ`",`"odd`"]")
Remove-Item -LiteralPath "$V\$long"

# ---------- dragging inside the window ----------
[IO.File]::WriteAllText("$V\Drag me.md", "drag")
$dragTo = "const rowOf = (k) => [...document.querySelectorAll('#vault-body .vault-row[data-key]')].find(e=>e.dataset.key===k); const dragTo = async (key, x2, y2) => { const r = rowOf(key).getBoundingClientRect(); const x = r.left + 30, y = r.top + r.height / 2; rowOf(key).dispatchEvent(new MouseEvent('mousedown', { button: 0, clientX: x, clientY: y, bubbles: true })); for (let i = 1; i <= 6; i++) { window.dispatchEvent(new MouseEvent('mousemove', { clientX: x + (x2 - x) * i / 6, clientY: y + (y2 - y) * i / 6, bubbles: true, cancelable: true })); await new Promise(r=>setTimeout(r,20)); } const mid = [document.body.classList.contains('vault-dragging'), vault.drag && vault.drag.targetKey]; window.dispatchEvent(new MouseEvent('mouseup', { button: 0, clientX: x2, clientY: y2, bubbles: true })); return mid; };"
$r = J "$P $dragTo await vaultRefresh(); const src=vkey('$VJ\\Drag me.md'), dst=vkey('$VJ\\Journal'); const jr=rowOf(dst).getBoundingClientRect(); const mid = await dragTo(src, jr.left + 40, jr.top + jr.height / 2); await until(()=>vault.nodes.has(vkey('$VJ\\Journal\\Drag me.md'))); return JSON.stringify([mid[0], mid[1]===dst, vault.nodes.has(vkey('$VJ\\Journal\\Drag me.md')), document.body.classList.contains('vault-dragging')])"
T 'Drag a file onto a folder: target highlighted, file moved into it' $r ($r -eq '[true,true,true,false]' -and (Test-Path "$V\Journal\Drag me.md") -and -not (Test-Path "$V\Drag me.md"))
$r = J "$P $dragTo const n = docs.length; const src=vkey('$VJ\\Journal\\Drag me.md'); const ws=document.getElementById('workspace').getBoundingClientRect(); await dragTo(src, ws.left + 200, ws.top + 200); await until(()=>docs.length > n); return JSON.stringify([docs.length - n, basename(getActive().path||'')])"
T 'Drag a file onto the editor: it opens in a tab' $r ($r -eq '[1,"Drag me.md"]')
$r = J "$P $dragTo const src=vkey('$VJ\\Journal'); const ar=rowOf(vkey('$VJ\\Journal')).getBoundingClientRect(); const mid = await dragTo(src, ar.left + 40, ar.top + ar.height / 2); await new Promise(r=>setTimeout(r,300)); return JSON.stringify([vault.nodes.has(vkey('$VJ\\Journal')), document.getElementById('toast') ? document.getElementById('toast').textContent : ''])"
T 'Drop a folder on itself: refused, nothing moved' $r ($r -match '^\[true,' -and (Test-Path "$V\Journal\Drag me.md"))

# ---------- the Outline shares the panel ----------
$r = J "$P document.getElementById('nav-tab-outline').click(); await new Promise(r=>setTimeout(r,100)); const a=[settings.navView, settings.outline, document.getElementById('outline').classList.contains('hidden'), document.getElementById('vault').classList.contains('hidden')]; toggleOutline(); await new Promise(r=>setTimeout(r,100)); const b=[settings.navOpen, settings.outline]; await new Promise(r=>setTimeout(r,400)); toggleOutline(); await new Promise(r=>setTimeout(r,100)); const c=[settings.navOpen, settings.navView]; document.getElementById('nav-tab-vault').click(); return JSON.stringify([a,b,c, settings.outline])"
T 'Outline tab and the Outline toggle (Ctrl+Shift+O) open/close the same panel' $r ($r -eq '[["outline",true,false,true],[false,false],[true,"outline"],false]')

# ---------- restart keeps it all ----------
$r = J "settings.navWidth = 300; applyNavWidth(); await saveSessionNow(); return 1"
Stop-App
Start-App $Exe $null -KeepSession
$r = J "$P await until(()=>vault.state==='ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length); await new Promise(r=>setTimeout(r,300)); return JSON.stringify([settings.navOpen, settings.navView, samePath(settings.vaultRoot,'$VJ'), Math.round(document.getElementById('nav').getBoundingClientRect().width), vault.expanded.has(vkey('$VJ\\Work')), settings.vaultBookmarks.length, settings.vaultSearchMode])"
T 'Restart: panel, view, Vault folder, width, open folders and bookmarks come back' $r ($r -eq '[true,"vault",true,300,true,2,"names"]')

# ---------- a Vault folder that is not there ----------
$r = J "$P vaultSetRoot('$(JS "$sp\vault-gone")'); await until(()=>vault.state==='unavailable'); return JSON.stringify([vault.state, !!document.getElementById('vault-retry'), !!document.getElementById('vault-change'), !!document.getElementById('vault-disable'), document.querySelector('#vault-body').textContent.includes('vault-gone'), settings.vaultRoot.endsWith('vault-gone'), document.getElementById('vault-query').disabled])"
T 'Missing Vault folder: "unavailable" with Retry / Change Folder / Disable, path kept, no crash' $r ($r -eq '["unavailable",true,true,true,true,true,true]')
New-Item -ItemType Directory "$sp\vault-gone" | Out-Null
$r = J "$P document.getElementById('vault-retry').click(); await until(()=>vault.state==='ok'); return vault.state"
T 'Retry once it is back' $r ($r -eq 'ok')
$r = J "$P document.getElementById('vault-retry') ; vaultDisable(); await new Promise(r=>setTimeout(r,100)); return JSON.stringify([settings.vaultRoot, !!document.getElementById('vault-choose')])"
T 'Disable Vault: back to "No folder selected"' $r ($r -eq '["",true]')
Remove-Item "$sp\vault-gone" -Recurse -Force

# ---------- a big folder: 5,000 files ----------
New-Item -ItemType Directory "$sp\vault-big" | Out-Null
1..5000 | ForEach-Object { [IO.File]::WriteAllText("$sp\vault-big\note-$($_.ToString('00000')).md", "note $_") }
$r = J "$P const t=performance.now(); vaultSetRoot('$(JS "$sp\vault-big")'); await until(()=>vault.state==='ok' && vault.rows.length===5000, 20000); const ms=Math.round(performance.now()-t); const dom=document.querySelectorAll('#vault-body .vault-row').length; const b=document.getElementById('vault-body'); const t2=performance.now(); b.scrollTop = 2500*22; vaultRenderWindow(); const ms2=Math.round(performance.now()-t2); const vis=[...document.querySelectorAll('#vault-body .vault-row .vault-name')].map(e=>e.textContent); return JSON.stringify([vault.rows.length, dom, ms, ms2, vis.includes('note-02501.md')])"
$big = $r | ConvertFrom-Json
T '5,000 files: listed, only the rows in view are built, scrolling stays quick' "$r (rows, DOM rows, load ms, scroll ms, row in view)" ($big[0] -eq 5000 -and $big[1] -lt 200 -and $big[2] -lt 3000 -and $big[3] -lt 50 -and $big[4])
$r = J "$P const t=performance.now(); const q=document.getElementById('vault-query'); q.value='04999'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done, 10000); return JSON.stringify([vault.search.hits.map(h=>h.name), Math.round(performance.now()-t)])"
T 'Name search over 5,000 files' $r ($r -match '^\[\["note-04999.md"\],\d+\]$')
J "vaultClearSearch(); vaultDisable(); await saveSessionNow(); return 1" | Out-Null
$mem = [math]::Round((Get-Process -Id $script:proc.Id).WorkingSet64 / 1MB)
T "App process working set after the 5,000-file Vault: $mem MB (measured, not a limit)" $mem $true

Stop-App
Remove-Item $V, "$sp\vault-big", "$sp\vault-ext" -Recurse -Force -ErrorAction SilentlyContinue

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
