param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe")
# Pack #5 (v2.1.7) S: Vault property queries (key:value) end to end, through the real UI.
# The query parser and the YAML subset are tested in Rust (src-tauri/src/vault/props.rs); this suite
# checks what the user sees. Disposable files in the test folder only; an isolated app profile.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 20000))])" }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }
function W([string]$rel, [string]$text) {
    $p = Join-Path $V $rel
    New-Item -ItemType Directory (Split-Path $p) -Force | Out-Null
    [IO.File]::WriteAllText($p, $text, (New-Object Text.UTF8Encoding $false))
}

$rlo = [string][char]0x202E   # RIGHT-TO-LEFT OVERRIDE
$V = "$sp\vault-props"
Remove-Item $V -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Car\handbrake folder", "$V\Notes" | Out-Null
W 'Car\brakes.md' "---`ntype: guide`nstatus: done`ntags:`n  - Handbrake`n  - car`ndate: 2026-01-05`n---`nCheck the handbrake cable.`nhandbrake again`n"
W 'Car\brakes-crlf.markdown' "---`r`nType: Guide`r`ntags: [handbrake]`r`n---`r`n`r`nthe handbrake`r`n"
W 'Car\lookalike.md' "No Properties here.`n---`ntags: handbrake`n---`n"
W 'Car\handbrake.txt' "---`ntags: [handbrake]`n---`n"
W 'Car\prefix.md' "---`ntags: [handbrake-cable]`n---`nhandbrake`n"
W 'Car\broken.md' "---`ntags: [handbrake`n---`nhandbrake`n"
W 'Car\custom.md' "---`nreviewer: `"Zoë Ä`"`nstatus: `"in progress`"`n---`nx`n"
W 'Car\markup.md' "---`ntags: [handbrake]`nnote: `"<img src=x onerror=alert(1)> $($rlo)gnp.exe`"`n---`n<b>handbrake</b> <script>window.__pwn=1</script>`n"
W 'Notes\plain.md' "the words tags: handbrake as plain text`n"
W 'Notes\path.md' "see C:\Users\notes for it`n"
for ($i = 0; $i -lt 40; $i++) { W "Bulk\n$i.md" "---`ntags: [bulk]`n---`nbody $i`n" }
$VJ = JS $V

$wait = "const until = async (f, ms=8000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); };"
$names = "vault.search.hits.map(h=>h.name).sort()"
$st = "document.getElementById('vault-status')"
# type into the box as a user would (input event), and press Enter
$type = "const typeQ = (v) => { const q=document.getElementById('vault-query'); q.value=v; q.dispatchEvent(new Event('input')); };"
$enter = "const enterQ = async () => { document.getElementById('vault-query').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>vault.search.active && !vault.search.running && (vault.search.done || vault.search.error)); };"
$mode = "const setMode = async (m) => { if (settings.vaultSearchMode !== m) document.getElementById('vault-mode-' + m).click(); await until(()=>settings.vaultSearchMode===m); };"
$P = "$wait $type $enter $mode"
$search = "const run = async (m, q) => { await setMode(m); typeQ(q); await new Promise(r=>setTimeout(r,60)); await enterQ(); return vault.search; };"
$P = "$P $search"

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS
$r = J "$P setNav(true, 'vault'); vaultSetRoot('$VJ'); await until(()=>vault.state==='ok'); return vault.state"
T 'Setup: Vault opened on the disposable folder' $r ($r -eq 'ok')

# ---------- S01 / S04: Names ----------
$r = J "$P const s = await run('names', 'tags:handbrake'); return JSON.stringify([$names, s.done.props, s.hits.every(h=>!h.lines.length), $st.textContent])"
T 'S01 Names tags:handbrake: saved Markdown Properties only (no .txt, folder, body lookalike, prefix)' $r ($r -like '`[`["brakes-crlf.markdown","brakes.md","markup.md"`],true,true,*')
T 'S01 Status names saved Markdown properties and the mode, and is not "every" (one note unreadable)' $r ($r -match 'Names: saved Markdown properties \(tags = handbrake\)' -and $r -match 'Incomplete: 1 note has Properties that could not be read' -and $r -match 'broken\.md' -and $r -notmatch 'Every')
$r = J "$P const s = await run('names', 'reviewer:`"zoë ä`" status:`"IN PROGRESS`"'); return JSON.stringify($names)"
T 'S01 Custom key not in the template, quoted Unicode values, AND, any case' $r ($r -eq '["custom.md"]')
$r = J "$P await run('names', 'tags:hand'); const a = $names; await run('names', 'tags:handbrake-cable'); return JSON.stringify([a, $names])"
T 'S02 Whole values only: tags:hand finds nothing; tags:handbrake-cable finds only that note' $r ($r -eq '[[],["prefix.md"]]')
$r = J "$P await run('names', 'tags:handbrake crlf'); return JSON.stringify([$names, $st.textContent.includes('with \u201Ccrlf\u201D in the file name')])"
T 'S04 Names + phrase: the phrase must be in the file name' $r ($r -eq '[["brakes-crlf.markdown"],true]')

# ---------- S04: Contents ----------
$r = J "$P const s = await run('contents', 'tags:handbrake handbrake'); const b = s.hits.find(h=>h.name==='brakes.md'), c = s.hits.find(h=>h.name==='brakes-crlf.markdown'); return JSON.stringify([$names, b.lines.map(l=>l.line+':'+l.col), c.lines.map(l=>l.line+':'+l.col), $st.textContent.includes('Contents: saved Markdown properties')])"
T 'S04 Contents + phrase: body lines only, numbered as in the file (LF and CRLF)' $r ($r -eq '[["brakes-crlf.markdown","brakes.md","markup.md"],["9:10","10:0"],["6:4"],true]')
$r = J "$P await run('contents', 'tags:handbrake handbrake'); const el = [...document.querySelectorAll('#vault-results .vault-line')].find(e => vault.search.hits[+e.dataset.i].name === 'brakes.md'); el.click(); await until(()=>getActive() && getActive().path && basename(getActive().path)==='brakes.md'); await new Promise(r=>setTimeout(r,150)); const d = getActive(); const c = lineIndex(d); return JSON.stringify([basename(d.path), d.content.slice(c.starts[8] + 10, c.starts[8] + 19)])"
T 'S10 Activating a line opens the note at that body line' $r ($r -eq '["brakes.md","handbrake"]')
$r = J "$P const s = await run('contents', 'type:guide'); return JSON.stringify([$names, s.hits.every(h=>!h.lines.length)])"
T 'S04 Contents without a phrase: the notes, no lines' $r ($r -eq '[["brakes-crlf.markdown","brakes.md"],true]')

# ---------- S03 / S04: plain text is unchanged ----------
$r = J "$P await run('contents', '`"tags: handbrake`"'); const a = $names; await run('contents', 'tags\\: handbrake'); const b = $names; return JSON.stringify([a, b, !!vault.search.done.props])"
T 'S03 Quoted or \: is the literal text, searched as before' $r ($r -eq '[["lookalike.md","plain.md"],["lookalike.md","plain.md"],false]')
$r = J "$P await run('contents', 'C:\\Users\\notes'); return JSON.stringify([$names, !!vault.search.done.props])"
T 'S03 A drive path with a colon stays a literal search' $r ($r -eq '[["path.md"],false]')
$r = J "$P await setMode('names'); typeQ('brakes'); await until(()=>vault.search.active && !vault.search.running && vault.search.done && vault.search.query==='brakes'); return JSON.stringify([$names, !!vault.search.done.props])"
T 'S04 Plain Names search still runs as you type' $r ($r -eq '[["brakes-crlf.markdown","brakes.md"],false]')

# ---------- S09: property queries never run by themselves ----------
$r = J "$P await setMode('names'); typeQ('tags:bulk'); await new Promise(r=>setTimeout(r,700)); const ran = vault.search.query === 'tags:bulk'; const go = !document.getElementById('vault-search-go').classList.contains('hidden'); return JSON.stringify([ran, go, $st.textContent])"
T 'S09 Typing a property query in Names does not search; the Search button shows; status says press Enter' $r ($r -like '`[false,true,"Press Enter to search saved Markdown properties (Names): tags = bulk"`]')
$r = J "$P document.getElementById('vault-mode-contents').click(); await new Promise(r=>setTimeout(r,500)); const a = vault.search.query === 'tags:bulk'; vaultSetScope({ path: '$VJ\\Bulk', name: 'Bulk' }); await new Promise(r=>setTimeout(r,500)); const b = vault.search.query === 'tags:bulk'; vaultSetScope(null); await new Promise(r=>setTimeout(r,300)); return JSON.stringify([a, b, vault.search.query === 'tags:bulk', $st.textContent.startsWith('Press Enter')])"
T 'S09 Switching mode or folder does not run a property query either' $r ($r -eq '[false,false,false,true]')
$r = J "$P document.getElementById('vault-search-go').click(); await until(()=>vault.search.active && !vault.search.running && vault.search.done && vault.search.query==='tags:bulk'); return JSON.stringify([vault.search.hits.length, $st.textContent.includes('40 notes')])"
T 'S09 The Search button runs it' $r ($r -eq '[40,true]')
$r = J "$P await setMode('contents'); const q=document.getElementById('vault-query'); q.value='tags:car'; vaultSetScope({ path: '$VJ\\Car', name: 'Car' }); await vaultRunSearch(); await new Promise(r=>setTimeout(r,300)); const a = JSON.stringify([vault.search.query, !!vault.search.done, $names, !!vault.pendingNote]); vaultSetScope(null); return a"
T 'S09 A search started while the folder change is still checking the query is not stopped by it' $r ($r -eq '["tags:car",true,["brakes.md"],false]')

# ---------- S05: errors ----------
$r = J "$P await setMode('names'); typeQ('tags: handbrake'); await new Promise(r=>setTimeout(r,500)); const a = [$st.classList.contains('error'), $st.textContent, $st.getAttribute('role'), vault.search.query === 'tags: handbrake']; await enterQ(); return JSON.stringify([a, vault.search.hits.length, !!vault.search.done.query_error, $st.classList.contains('error'), $st.title.startsWith('Property search:')])"
T 'S05 "tags: handbrake": an error as you type (role=status), nothing searched; Enter shows the error, no results, help on hover' $r ($r -like '`[`[true,"*has no value*","status",false`],0,true,true,true`]')
$r = J "$P typeQ('tags:handbrake'); await new Promise(r=>setTimeout(r,60)); await enterQ(); return JSON.stringify([$names.length, $st.classList.contains('error')])"
T 'S05 Correcting the query and pressing Enter searches' $r ($r -eq '[3,false]')
$q17 = (0..16 | ForEach-Object { "k$($_):v" }) -join ' '
$r = J "$P const s = await run('names', '$q17'); return JSON.stringify([s.hits.length, !!s.done.query_error, $st.textContent])"
T 'S05 Too many filters: refused with a reason' $r ($r -like '`[0,true,"At most 16 property filters*"`]')

# ---------- S06 / S07: limits are reported, never "every" ----------
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'limit-prop-bytes=200' }); const s = await run('names', 'tags:bulk'); await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([s.hits.length < 40, s.done.prop_stop, $st.textContent.includes('Incomplete: stopped after reading'), $st.textContent.includes('Every')])"
T 'S07 Aggregate byte limit: partial results, says why, never "every" (SIMULATED limit)' $r ($r -eq '[true,"bytes",true,false]')
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'limit-prop-ms=0' }); const s = await run('names', 'tags:bulk'); await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([s.done.prop_stop, $st.textContent.includes('Incomplete: stopped after 0 seconds') || $st.textContent.includes('Incomplete: stopped after')])"
T 'S07 Aggregate time limit reported (SIMULATED limit)' $r ($r -eq '["time",true]')
$r = J "$P vaultSetScope({ path: '$VJ\\Bulk', name: 'Bulk' }); const s = await run('names', 'tags:bulk'); const t = $st.textContent; vaultSetScope(null); return JSON.stringify([s.hits.length, t.includes('Every Markdown note in the folder was checked'), t.includes('40 notes read')])"
T 'S07 Complete search in a folder says so' $r ($r -eq '[40,true,true]')

# ---------- S12: markup in names, values and snippets stays text ----------
$r = J "$P window.__pwn = 0; await run('contents', 'tags:handbrake handbrake'); const box = document.getElementById('vault-results'); return JSON.stringify([box.querySelectorAll('img,script,b').length, window.__pwn, [...box.querySelectorAll('.vault-snip')].some(e=>e.textContent.includes('<script>'))])"
T 'S12 Markup in a note is shown as text in results; nothing runs' $r ($r -eq '[0,0,true]')
$r = J "$P await run('names', 'note:`"<img src=x onerror=alert(1)> $($rlo)gnp.exe`"'); return JSON.stringify([$names, document.querySelectorAll('#vault-status *').length, document.querySelectorAll('#vault-results img').length])"
T 'S12 A query with markup and a bidi control matches the value and is shown as text' $r ($r -eq '[["markup.md"],0,0]')

# ---------- S10: keyboard ----------
$r = J "$P await run('names', 'tags:handbrake'); const q=document.getElementById('vault-query'); q.focus(); q.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); const box=document.getElementById('vault-results'); const a = [document.activeElement===box, !!box.getAttribute('aria-activedescendant')]; box.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>getActive() && getActive().path && /brakes/.test(basename(getActive().path))); return JSON.stringify([a, basename(getActive().path)])"
T 'S10 Arrow into the results and Enter opens a note' $r ($r -match '^\[\[true,true\],"(brakes\.md|brakes-crlf\.markdown|markup\.md)"\]$')

Stop-App
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
