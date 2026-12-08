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
T 'S01 Status (v2.1.9 compact): "3 notes found · N scanned", a "Partial results · 1 unreadable" line, the full reason with the path in its details, never "every"' $r ($r -match '3 notes found · \d+ scanned' -and $r -match 'Partial results · 1 unreadable' -and $r -match '1 note has Properties that could not be read' -and $r -match 'broken\.md' -and $r -notmatch 'Every' -and $r -notmatch 'tags = handbrake')
$r = J "$P const s = await run('names', 'reviewer:`"zoë ä`" status:`"IN PROGRESS`"'); return JSON.stringify($names)"
T 'S01 Custom key not in the template, quoted Unicode values, AND, any case' $r ($r -eq '["custom.md"]')
$r = J "$P await run('names', 'tags:hand'); const a = $names; await run('names', 'tags:handbrake-cable'); return JSON.stringify([a, $names])"
T 'S02 Whole values only: tags:hand finds nothing; tags:handbrake-cable finds only that note' $r ($r -eq '[[],["prefix.md"]]')
$r = J "$P await run('names', 'tags:handbrake crlf'); return JSON.stringify([$names, $st.querySelector('.vault-status-line').textContent.startsWith('1 note found \u00B7 ')])"
T 'S04 Names + phrase: the phrase must be in the file name (status: 1 note found, singular)' $r ($r -eq '[["brakes-crlf.markdown"],true]')

# ---------- S04: Contents ----------
$r = J "$P const s = await run('contents', 'tags:handbrake handbrake'); const b = s.hits.find(h=>h.name==='brakes.md'), c = s.hits.find(h=>h.name==='brakes-crlf.markdown'); return JSON.stringify([$names, b.lines.map(l=>l.line+':'+l.col), c.lines.map(l=>l.line+':'+l.col), $st.querySelector('.vault-status-line').textContent.startsWith('3 notes found · ')])"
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
$r = J "$P document.getElementById('vault-search-go').click(); await until(()=>vault.search.active && !vault.search.running && vault.search.done && vault.search.query==='tags:bulk'); return JSON.stringify([vault.search.hits.length, $st.textContent.startsWith('40 notes found')])"
T 'S09 The Search button runs it' $r ($r -eq '[40,true]')
$r = J "$P await setMode('contents'); const q=document.getElementById('vault-query'); q.value='tags:car'; vaultSetScope({ path: '$VJ\\Car', name: 'Car' }); await vaultRunSearch(); await new Promise(r=>setTimeout(r,300)); const a = JSON.stringify([vault.search.query, !!vault.search.done, $names, !!vault.pendingNote]); vaultSetScope(null); return a"
T 'S09 A search started while the folder change is still checking the query is not stopped by it' $r ($r -eq '["tags:car",true,["brakes.md"],false]')

# ---------- S05: errors ----------
$r = J "$P await setMode('names'); typeQ('tags: handbrake'); await new Promise(r=>setTimeout(r,500)); const a = [$st.classList.contains('error'), $st.textContent, $st.getAttribute('role'), vault.search.query === 'tags: handbrake']; await enterQ(); return JSON.stringify([a, vault.search.hits.length, !!vault.search.done.query_error, $st.classList.contains('error'), $st.title === 'Search filenames, contents or Properties. Example: tags:unicodes. Press Enter to search.'])"
T 'S05 "tags: handbrake": an error as you type (role=status), nothing searched; Enter shows the error, no results, help on hover' $r ($r -like '`[`[true,"*has no value*","status",false`],0,true,true,true`]')
$r = J "$P typeQ('tags:handbrake'); await new Promise(r=>setTimeout(r,60)); await enterQ(); return JSON.stringify([$names.length, $st.classList.contains('error')])"
T 'S05 Correcting the query and pressing Enter searches' $r ($r -eq '[3,false]')
$q17 = (0..16 | ForEach-Object { "k$($_):v" }) -join ' '
$r = J "$P const s = await run('names', '$q17'); return JSON.stringify([s.hits.length, !!s.done.query_error, $st.textContent])"
T 'S05 Too many filters: refused with a reason' $r ($r -like '`[0,true,"At most 16 property filters*"`]')

# ---------- S06 / S07: limits are reported, never "every" ----------
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'limit-prop-bytes=200' }); const s = await run('names', 'tags:bulk'); await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([s.hits.length < 40, s.done.prop_stop, $st.querySelector('summary').textContent.includes('Partial results · size limit reached') && $st.textContent.includes('Stopped after reading'), $st.textContent.includes('Every')])"
T 'S07 Aggregate byte limit: partial results, says why, never "every" (SIMULATED limit)' $r ($r -eq '[true,"bytes",true,false]')
$r = J "$P await invoke('cmd_vault_test_faults', { faults: 'limit-prop-ms=0' }); const s = await run('names', 'tags:bulk'); await invoke('cmd_vault_test_faults', { faults: '' }); return JSON.stringify([s.done.prop_stop, $st.querySelector('summary').textContent.includes('Partial results · time limit reached') && $st.textContent.includes('Stopped after ')])"
T 'S07 Aggregate time limit reported (SIMULATED limit)' $r ($r -eq '["time",true]')
$r = J "$P vaultSetScope({ path: '$VJ\\Bulk', name: 'Bulk' }); const s = await run('names', 'tags:bulk'); const t = $st.textContent, tip = $st.querySelector('.vault-status-line').title, more = !!$st.querySelector('details'); vaultSetScope(null); return JSON.stringify([s.hits.length, tip.includes('Every Markdown note in the folder was checked'), t === '40 notes found · 40 scanned', more])"
T 'S07 Complete search in a folder: one line, no warning line, "every note checked" on hover' $r ($r -eq '[40,true,true,false]')

# ---------- S12: markup in names, values and snippets stays text ----------
$r = J "$P window.__pwn = 0; await run('contents', 'tags:handbrake handbrake'); const box = document.getElementById('vault-results'); return JSON.stringify([box.querySelectorAll('img,script,b').length, window.__pwn, [...box.querySelectorAll('.vault-snip')].some(e=>e.textContent.includes('<script>'))])"
T 'S12 Markup in a note is shown as text in results; nothing runs' $r ($r -eq '[0,0,true]')
$r = J "$P await run('names', 'note:`"<img src=x onerror=alert(1)> $($rlo)gnp.exe`"'); return JSON.stringify([$names, [...document.querySelectorAll('#vault-status *')].filter(e => !['SPAN','DETAILS','SUMMARY','UL','LI'].includes(e.tagName)).length, document.querySelectorAll('#vault-results img').length, $st.textContent.startsWith('1 note found')])"
T 'S12 A query with markup and a bidi control matches the value and is shown as text' $r ($r -eq '[["markup.md"],0,0,true]')

# ---------- S10: keyboard ----------
$r = J "$P await run('names', 'tags:handbrake'); const q=document.getElementById('vault-query'); q.focus(); q.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true})); const box=document.getElementById('vault-results'); const a = [document.activeElement===box, !!box.getAttribute('aria-activedescendant')]; box.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true})); await until(()=>getActive() && getActive().path && /brakes/.test(basename(getActive().path))); return JSON.stringify([a, basename(getActive().path)])"
T 'S10 Arrow into the results and Enter opens a note' $r ($r -match '^\[\[true,true\],"(brakes\.md|brakes-crlf\.markdown|markup\.md)"\]$')

# ---------- S13 (v2.1.9): the compact status ----------
$r = J "return JSON.stringify([vaultSearchGapLabels({ links: 24, meta_invalid: 10, too_big: 1, errors: 2 }, 'names'), vaultSearchGapLabels({ links: 1, dir_limited: 1, result_limited: true }, 'contents'), vaultSearchGapLabels({ prop_stop: 'bytes' }, 'names'), vaultSearchGapLabels({}, 'names')])"
T 'S13 Warning words come from the real counts, singular and plural' $r ($r -eq '[["1 file too large","24 links skipped","2 read errors","10 unreadable"],["first 300 shown","1 large folder cut short","1 link skipped"],["size limit reached"],[]]')
$r = J "$P const el = document.createElement('div'); const line = (gaps, labels) => { vaultRenderPropsStatus(el, { hits: [], query: 'x', mode: 'names' }, { searched: 5 }, gaps, labels); return el.querySelector('.vault-status-line').textContent; }; const a = [line([], []), line(['1 link not followed'], ['1 link skipped'])]; await run('names', 'tags:nosuchtag'); a.push($st.querySelector('.vault-status-line').textContent.replace(/\d+ scanned/, 'N scanned'), !!$st.querySelector('summary')); return JSON.stringify(a)"
T 'S13 No results: "No notes found" only when complete; otherwise "in what was searched" and the warning line' $r ($r -eq '["No notes found · 5 scanned","No notes found in what was searched · 5 scanned","No notes found in what was searched · N scanned",true]')
$r = J "$P await run('names', 'tags:handbrake'); const d = () => $st.querySelector('details.vault-status-more'); const a = [d().open, $st.querySelectorAll('.vault-status-line').length]; d().querySelector('summary').click(); await new Promise(r=>setTimeout(r,50)); a.push(d().open, d().querySelector('li').textContent.includes('broken.md')); vaultRenderResults(); a.push(d().open); await run('names', 'tags:handbrake'); a.push(d().open); return JSON.stringify(a)"
T 'S13 Details start closed, open on click (showing the path), stay open when the list is redrawn, closed again for a new search' $r ($r -eq '[false,1,true,true,true,false]')
$r = J "$P await run('names', 'tags:handbrake'); const d = $st.querySelector('details'); d.open = true; const v = document.getElementById('vault'); const w0 = v.style.width; v.style.width = '180px'; await new Promise(r=>setTimeout(r,80)); const line = $st.querySelector('.vault-status-line'), sum = d.querySelector('summary'); const res = [$st.scrollWidth <= $st.clientWidth + 1, line.getBoundingClientRect().height < 20, sum.getBoundingClientRect().height < 20, d.querySelector('ul').scrollWidth <= d.querySelector('ul').clientWidth + 1, $st.getBoundingClientRect().right <= v.getBoundingClientRect().right + 1]; v.style.width = w0; d.open = false; return JSON.stringify(res)"
T 'S13 Narrow side panel (180 px): nothing overflows; summary and warning stay one line each; details wrap' $r ($r -eq '[true,true,true,true,true]')
$contrast = "const lum = (c) => { const m = c.match(/\d+(\.\d+)?/g).map(Number); const f = (x) => { x /= 255; return x <= 0.03928 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4); }; return 0.2126 * f(m[0]) + 0.7152 * f(m[1]) + 0.0722 * f(m[2]); }; const bgOf = (el) => { while (el) { const b = getComputedStyle(el).backgroundColor; if (b && !/rgba\(0, 0, 0, 0\)|transparent/.test(b)) return b; el = el.parentElement; } return 'rgb(255,255,255)'; }; const ratio = (el) => { const a = lum(getComputedStyle(el).color), b = lum(bgOf(el)); return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05); };"
$r = J "$P $contrast await run('names', 'tags:handbrake'); const out = []; for (const t of ['light', 'dark']) { document.documentElement.setAttribute('data-theme', t); await new Promise(r=>setTimeout(r,50)); out.push(t + ':' + (ratio($st.querySelector('summary')) >= 4.5) + ',' + (ratio($st.querySelector('.vault-status-line')) >= 4.5)); } applyTheme(); return JSON.stringify(out)"
T 'S13 Summary and warning text keep at least 4.5:1 contrast in light and dark' $r ($r -eq '["light:true,true","dark:true,true"]')

Stop-App
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
