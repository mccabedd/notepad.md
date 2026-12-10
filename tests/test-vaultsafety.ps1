param([string]$Exe)
# v2.1.3 hardening: cross-drive moves, links, incomplete search, results keyboard, bookmark limit.
# Every file it touches is made here (test folder + a scratch folder on another drive), never real notes.
# Real failures are used where Windows gives one on demand (a file held open by another program);
# the rest use the app's test hooks (NOTEPADMD_TEST_HOOKS), and those checks say "SIMULATED".
# The cross-drive part needs a second fixed drive: set NOTEPADMD_TEST_OTHER_DRIVE_DIR to a folder on
# one, or the first other fixed drive's \notepadmd-tests-xvol is used (made and removed here).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e + ' @ ' + ((e && e.stack)||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => { const box = document.getElementById('save-ask'); let t = ''; if (!box.classList.contains('hidden')) { t = ' (dialog left open: ' + document.getElementById('save-ask-text').textContent + ')'; box.querySelector('.modal-foot button').click(); } r('TIMEOUT' + t); }, 20000))])"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$V = "$sp\vsafe"
$ext = "$sp\vsafe-ext"
if (Test-Path "$V\Linked") { cmd /c rmdir "$V\Linked" | Out-Null }   # the junction itself, never what it points to
Remove-Item $V, $ext -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Multi\sub", "$V\Locked", "$V\WithEmpty\empty", "$ext\sub" | Out-Null
[IO.File]::WriteAllText("$V\Single.md", "single file`n")
[IO.File]::WriteAllText("$V\Dirty.md", "saved text`n")
[IO.File]::WriteAllText("$V\Multi\a.md", "a")
[IO.File]::WriteAllText("$V\Multi\b.md", "b")
[IO.File]::WriteAllText("$V\Multi\sub\c.md", "c")
[IO.File]::WriteAllText("$V\Locked\held.md", "held open by another program")
[IO.File]::WriteAllText("$V\Locked\free.md", "free")
[IO.File]::WriteAllText("$V\WithEmpty\x.md", "x")
New-Item -ItemType Directory "$V\AbortDir" | Out-Null; [IO.File]::WriteAllText("$V\AbortDir\f.md", "abort me")
[IO.File]::WriteAllText("$V\Inbox.md", "# Inbox`nfirst`nthe needle is here`n")
[IO.File]::WriteAllText("$ext\secret.md", "secretneedle outside the Vault")
cmd /c mklink /J "$V\Linked" "$ext" | Out-Null
$VJ = JS $V

# The other drive
$myDrive = [IO.Path]::GetPathRoot($sp).ToUpper()
$X = $env:NOTEPADMD_TEST_OTHER_DRIVE_DIR
$madeX = $false
if (-not $X) {
    $d = [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name.ToUpper() -ne $myDrive } | Select-Object -First 1
    if ($d) { $X = Join-Path $d.Name 'notepadmd-tests-xvol'; $madeX = $true }
}
if ($X) { Remove-Item $X -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $X | Out-Null }
$XJ = JS $X

$wait = "const until = async (f, ms=6000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,50)); return await f(); };"
$answer = "const answer = async (a) => { await until(() => !document.getElementById('save-ask').classList.contains('hidden')); const t = document.getElementById('save-ask-text').textContent; const b = document.getElementById('save-ask-' + a); if (!b) { document.querySelector('#save-ask .modal-foot button').click(); return 'NO BUTTON ' + a + ' in: ' + t; } b.click(); await new Promise(r=>setTimeout(r,100)); return t; };"
$faults = "const faults = (f) => invoke('cmd_vault_test_faults', { faults: f });"
$P = "$wait $answer $faults"

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "$P vaultSetRoot('$VJ'); await until(()=>vault.state==='ok' && vault.nodes.has(vkey('$VJ\\Single.md'))); return vault.state"
T 'Vault opens on the test folder' $r ($r -eq 'ok')

# ---------- cross-drive moves (real second drive) ----------
if (-not $X) {
    T 'Cross-drive moves: NOT RUN (no second fixed drive; set NOTEPADMD_TEST_OTHER_DRIVE_DIR)' 'skipped' $false
} else {
    $r = J "$P await openPath('$VJ\\Single.md'); const d=getActive(); const ok = await vaultMove('$VJ\\Single.md', '$XJ'); return JSON.stringify([ok, samePath(d.path, '$XJ\\Single.md'), recentFiles.some(p=>samePath(p,'$XJ\\Single.md'))])"
    T "Cross-drive move of a file ($myDrive -> $([IO.Path]::GetPathRoot($X))): moved, tab and Recent follow" $r ($r -eq '[true,true,true]' -and (Test-Path "$X\Single.md") -and -not (Test-Path "$V\Single.md"))

    $r = J "$P await openPath('$VJ\\Dirty.md'); const d=getActive(); applyEdit(d, d.content.length, d.content.length, 'UNSAVED'); const ok = await vaultMove('$VJ\\Dirty.md', '$XJ'); return JSON.stringify([ok, samePath(d.path, '$XJ\\Dirty.md'), d.dirty, d.content.endsWith('UNSAVED')])"
    T 'Cross-drive move of a file with unsaved edits: tab follows, edits kept unsaved' $r ($r -eq '[true,true,true,true]' -and ([IO.File]::ReadAllText("$X\Dirty.md") -eq "saved text`n"))

    $r = J "$P const ok = await vaultMove('$VJ\\WithEmpty', '$XJ'); return String(ok)"
    T 'Cross-drive move of a folder keeps its empty subfolder' $r ($r -eq 'true' -and (Test-Path "$X\WithEmpty\empty" -PathType Container) -and (Test-Path "$X\WithEmpty\x.md") -and -not (Test-Path "$V\WithEmpty"))

    # REAL failure: another program holds a file open (read sharing only), so it can't be removed.
    $fs = [IO.File]::Open("$V\Locked\held.md", 'Open', 'Read', 'Read')
    try {
        $r = J "$P await openPath('$VJ\\Locked\\held.md'); const h=getActive(); await openPath('$VJ\\Locked\\free.md'); const f=getActive(); const p = vaultMove('$VJ\\Locked', '$XJ'); const t = await answer('ok'); const ok = await p; return JSON.stringify([ok, t.includes('Nothing was'), samePath(h.path,'$VJ\\Locked\\held.md'), samePath(f.path,'$VJ\\Locked\\free.md')])"
    } finally { $fs.Close() }
    $diskOk = (Test-Path "$V\Locked\held.md") -and (Test-Path "$V\Locked\free.md") -and -not (Test-Path "$X\Locked")
    T 'REAL: a folder with a file held open by another program: refused up front, nothing moved or copied, tabs unchanged' "$r disk=$diskOk" ($r -eq '[false,true,true,true]' -and $diskOk)

    # REAL: a single file held open: copied, the original stays, the tab does not move.
    [IO.File]::WriteAllText("$V\Held1.md", "held")
    $fs = [IO.File]::Open("$V\Held1.md", 'Open', 'Read', 'Read')
    try {
        $r = J "$P await vaultRefresh(); await openPath('$VJ\\Held1.md'); const d=getActive(); const p = vaultMove('$VJ\\Held1.md', '$XJ'); const t = await answer('ok'); const ok = await p; return JSON.stringify([ok, samePath(d.path,'$VJ\\Held1.md'), t])"
    } finally { $fs.Close() }
    T 'REAL: a single file held open: refused up front, original kept, nothing at the destination, tab unchanged' $r ($r -match '^\[false,true,".*in use by another program.*"\]$' -and (Test-Path "$V\Held1.md") -and -not (Test-Path "$X\Held1.md"))

    # SIMULATED: removal fails after one item.
    $r = J "$P await openPath('$VJ\\Multi\\a.md'); await openPath('$VJ\\Multi\\b.md'); await openPath('$VJ\\Multi\\sub\\c.md'); await faults('remove-fail-after=1'); const p = vaultMove('$VJ\\Multi', '$XJ'); await answer('ok'); const ok = await p; await faults(''); const ds = docs.filter(d=>d.path && /[\\\\](a|b|c)\.md$/.test(d.path)).map(d=>d.path); const k = await invoke('cmd_vault_kinds', {root:null, paths: ds}); return JSON.stringify([ok, ds.length, k.every(x=>x==='file'), ds.filter(p=>isUnder(p,'$XJ')).length])"
    T 'SIMULATED removal failure after 1 item: partial; every open tab points at a file that exists; exactly 1 followed' $r ($r -eq '[true,3,true,1]')

    # SIMULATED: the source changes while it is being copied (same size): the move is abandoned.
    $hk = J "return await invoke('cmd_vault_test_faults', { faults: 'source-add' }).then(()=>invoke('cmd_vault_test_faults', { faults: '' })).then(()=>'yes', e=>String(e))"
    if ($hk -ne 'yes') { T "SIMULATED item added to the folder during the move: NOT RUN (this build has no file-changing test hooks: $hk; run the suite with a test-hooks build)" $hk $false } else {
    $before = @(Get-ChildItem $X -Force).Count
    $r = J "$P await vaultRefresh(); await faults('source-add'); const p = vaultMove('$VJ\\AbortDir', '$XJ'); const t = await answer('ok'); const ok = await p; await faults(''); return JSON.stringify([ok, t])"
    $after = @(Get-ChildItem $X -Force).Count
    T 'SIMULATED item added to the folder during the move: move abandoned, source kept, no staging left behind' "$r entries $before->$after" ($r -match '^\[false,".+"\]$' -and (Test-Path "$V\AbortDir\f.md") -and $after -eq $before)
    }

    # Faults are refused without the test switch: checked in a run of the app started without it (end of suite).
}

# ---------- links ----------
$r = J "$P await vaultRefresh(); const n=vault.nodes.get(vkey('$VJ\\Linked')); const row=document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(n.key) + '`"]'); await vaultSetExpanded(n, true); return JSON.stringify([n.link, row.classList.contains('link'), !!row.querySelector('.vault-link-badge'), n.children, vault.expanded.has(n.key)])"
T 'A junction is shown as a link row (badge), and is never opened' $r ($r -eq '[true,true,true,null,false]')
$r = J "$P const a = await invoke('cmd_vault_list', {root:'$VJ', path:'$VJ\\Linked'}).then(()=>'listed', e=>'refused'); const b = await invoke('cmd_vault_list', {root:'$VJ', path:'$VJ\\Linked\\sub'}).then(()=>'listed', e=>'refused'); return JSON.stringify([a,b])"
T 'Rust refuses to list through a link (the link itself and a folder behind it)' $r ($r -eq '["refused","refused"]')
$r = J "$P document.querySelector('#vault-mode-contents').click(); await until(()=>settings.vaultSearchMode==='contents'); const q=document.getElementById('vault-query'); q.value='secretneedle'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return JSON.stringify([vault.search.hits.length, document.getElementById('vault-status').textContent])"
T 'Content search does not go through the link, and says so' $r ($r -match '^\[0,"No matches in what was searched\.( . \d+ files? searched)? . Incomplete: 1 link was not followed\."\]$')
$r = J "$P const n=vault.nodes.get(vkey('$VJ\\Linked')); const before=settings.vaultBookmarks.length; vaultToggleBookmark(n.path, true); return String(settings.vaultBookmarks.length - before)"
T 'A link cannot be bookmarked' $r ($r -eq '0')

# ---------- search status, contents on Enter, keyboard ----------
$r = J "$P vaultClearSearch(); const q=document.getElementById('vault-query'); q.value='needle'; q.dispatchEvent(new Event('input')); await new Promise(r=>setTimeout(r,700)); return JSON.stringify([vault.search.running, vault.search.hits.length, document.getElementById('vault-status').textContent, !document.getElementById('vault-search-go').classList.contains('hidden')])"
T 'Contents mode: typing does not search; it asks for Enter and shows the Search button' $r ($r -match '^\[false,0,"Press Enter to search inside the files.*",true\]$')
$r = J "$P const q=document.getElementById('vault-query'); q.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>!vault.search.running && vault.search.done); return JSON.stringify([vault.search.hits.map(h=>h.name), document.getElementById('vault-status').textContent])"
T 'Enter runs it; the status tells a limited scan from a complete one' $r ($r -match '^\[\["Inbox.md"\],"1 (match|file with matches).*Incomplete: 1 link was not followed\."\]$')
$r = J "$P setNav(true, 'vault'); await new Promise(r=>setTimeout(r,100)); const q=document.getElementById('vault-query'); q.focus(); q.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); await new Promise(r=>setTimeout(r,50)); const box=document.getElementById('vault-results'); const a=[document.activeElement===box || (document.activeElement && (document.activeElement.id||document.activeElement.tagName)), box.getAttribute('role'), !!box.getAttribute('aria-activedescendant'), vault.search.sel]; box.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); const b=vault.search.sel; box.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true})); await new Promise(r=>setTimeout(r,50)); return JSON.stringify([a, b, document.activeElement===q, q.value])"
T 'Keyboard: ArrowDown from the query selects the first result in the listbox; arrows move; Escape goes back to the query' $r ($r -eq '[[true,"listbox",true,"0"],"0:0",true,"needle"]')
$r = J "$P const q=document.getElementById('vault-query'); q.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); const box=document.getElementById('vault-results'); box.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); box.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>basename(getActive().path||'')==='Inbox.md'); await new Promise(r=>setTimeout(r,200)); return JSON.stringify([basename(getActive().path), findState.navLine && findState.navLine.line])"
T 'Enter on a result line opens the file at that line' $r ($r -eq '["Inbox.md",2]')
$r = J "$P const d=getActive(); applyEdit(d, 0, 0, 'NEW FIRST LINE\n'); const q=document.getElementById('vault-query'); q.value='needle'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); const line=document.querySelector('#vault-results .vault-line'); line.click(); await new Promise(r=>setTimeout(r,400)); const t=document.getElementById('app-toast').textContent; applyEdit(d, 0, 15, ''); d.dirty=false; return t"
T 'A result in a tab with unsaved edits that moved the text: says the result describes the saved file' $r ($r -match 'unsaved changes')
$r = J "$P await faults('limit-visit=3'); document.querySelector('#vault-mode-names').click(); const q=document.getElementById('vault-query'); q.value='zzzz-nothing'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); const a=[document.getElementById('vault-status').textContent, document.getElementById('vault-status').classList.contains('incomplete')]; await faults(''); await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return JSON.stringify([a, document.getElementById('vault-status').textContent])"
T 'SIMULATED visit limit: "No matches in what was searched ... Incomplete: stopped after ..."; a full scan says so' $r ($r -match '^\[\["No matches in what was searched\..*Incomplete: stopped after looking at.*",true\],"No matches in what was searched\. . Incomplete: 1 link was not followed\."\]$')

# ---------- bookmark limit ----------
$r = J "$P vaultClearSearch(); settings.vaultBookmarks = Array.from({length: VAULT_MAX_BOOKMARKS}, (_, i) => ({ path: '$VJ\\bm' + i + '.md', dir: false })); vaultToggleBookmark('$VJ\\Inbox.md', false); const t = await answer('ok'); return JSON.stringify([VAULT_MAX_BOOKMARKS, settings.vaultBookmarks.length, settings.vaultBookmarks[0].path.endsWith('bm0.md'), vaultIsBookmarked('$VJ\\Inbox.md'), t.length > 0])"
T 'Bookmark limit (200): existing bookmarks kept, the new one refused with an explanation' $r ($r -eq '[200,200,true,false,true]')
J "settings.vaultBookmarks = []; return 1" | Out-Null

# ---------- removing a link leaves its target alone ----------
$r = J "$P const n=vault.nodes.get(vkey('$VJ\\Linked')); const p = vaultDelete(n); const t = await answer('remove'); await p; await until(()=>!vault.nodes.has(vkey('$VJ\\Linked'))); return JSON.stringify([t.includes('Only the link itself'), vault.nodes.has(vkey('$VJ\\Linked')), document.getElementById('app-toast').textContent])"
T 'Remove link: only the link goes, the folder it pointed to keeps its files' $r ($r -match '^\[true,false,"Removed the link' -and -not (Test-Path "$V\Linked") -and (Test-Path "$ext\secret.md"))

Stop-App

# ---------- the fault hooks are off in a normal run ----------
Start-App $Exe $null
$r = J "return await invoke('cmd_vault_test_faults', { faults: 'remove-fail-after=0' }).then(()=>'accepted', e=>String(e))"
T 'Without NOTEPADMD_TEST_HOOKS the fault hooks are refused' $r ($r -eq 'Test hooks are off.')
Stop-App

if (Test-Path "$V\Linked") { cmd /c rmdir "$V\Linked" | Out-Null }
Remove-Item $V, $ext -Recurse -Force -ErrorAction SilentlyContinue
if ($X) { Remove-Item $X -Recurse -Force -ErrorAction SilentlyContinue }

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
