param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe")
# v2.2.2: hidden folders in the Vault panel. Right-click > Hide Folder / Unhide Folder, Show Hidden
# Folders (tree and root menus), Settings > General > Vault > Hide folders starting with a dot, and
# Vault search leaving hidden folders out. Disposable folders in the test folder only; an isolated
# app profile (testdir.ps1). Nothing on disk may change: checked at the end.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

$V = "$sp\v222-" + [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
New-Item -ItemType Directory -Force "$V\Notes", "$V\copilot\deep", "$V\.obsidian", "$V\.agents" | Out-Null
[IO.File]::WriteAllText("$V\Notes\zebra-1.md", "striped zebra")
[IO.File]::WriteAllText("$V\copilot\zebra-2.md", "striped zebra")
[IO.File]::WriteAllText("$V\copilot\deep\zebra-4.md", "striped zebra")
[IO.File]::WriteAllText("$V\.obsidian\zebra-3.md", "striped zebra")
[IO.File]::WriteAllText("$V\.agents\zebra-5.md", "striped zebra")
[IO.File]::WriteAllText("$V\readme.md", "top level")
function Snapshot { (Get-ChildItem $V -Recurse -Force | ForEach-Object { "$($_.FullName)|$($_.Attributes)|$(if (-not $_.PSIsContainer) { $_.Length })" }) -join "`n" }
$before = Snapshot
$VJ = JS $V

$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
const V = '@VJ@';
const rowOf = (p) => document.querySelector('#vault-body .vault-row[data-key="' + CSS.escape(vkey(p)) + '"]');
const inRows = (p) => vault.rows.some((r) => r.kind === 'node' && r.key === vkey(p));
const menuOf = async (p) => { const el = p ? rowOf(p) : document.getElementById('vault-body'); el.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 60, clientY: 60 })); await sleep(80); return [...ctxMenu.querySelectorAll('button')]; };
const labels = (btns) => btns.map((b) => b.textContent.trim());
const pick = async (p, label) => { const b = (await menuOf(p)).find((x) => x.textContent.includes(label)); if (!b) { hideContextMenu(); return 'NO ' + label; } if (b.disabled) { hideContextMenu(); return 'DISABLED ' + label; } b.click(); await sleep(150); hideContextMenu(); return 'ok'; };
const search = async (q, mode) => { settings.vaultSearchMode = mode; document.getElementById('vault-query').value = q; await vaultRunSearch(); await until(() => !vault.search.running); return vault.search.hits.map((h) => h.name).sort(); };
const clearSearch = () => { document.getElementById('vault-query').value = ''; vaultClearSearch(); };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@VJ@', $VJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}

Start-App $Exe $null
$r = J "vaultSetRoot(V); await until(() => vault.state === 'ok' && vault.rows.length > 0); if (!settings.navOpen) document.getElementById('nav-toggle').click(); await sleep(200); return JSON.stringify([vault.state, settings.vaultHidden, settings.vaultShowHidden, settings.vaultHideDots, ['.agents', '.obsidian', 'copilot', 'Notes'].map((n) => inRows(V + '\\' + n))])"
T 'H01 Fresh profile: nothing hidden, Show Hidden and the dot setting off; dot folders and copilot listed' $r ($r -eq '["ok",[],false,false,[true,true,true,true]]')

# ---------- menus ----------
$r = J "const a = labels(await menuOf(V + '\\copilot')); hideContextMenu(); const b = labels(await menuOf(null)); hideContextMenu(); const c = labels(await menuOf(V + '\\readme.md')); hideContextMenu(); return JSON.stringify([a.some((t) => t.includes('Hide Folder')), a.some((t) => t.includes('Show Hidden Folders')), b.some((t) => t.includes('Show Hidden Folders')), c.some((t) => t.includes('Hide Folder'))])"
T 'H02 Folder menu has Hide Folder and Show Hidden Folders; the tree (empty part) has Show Hidden Folders; a file has no Hide Folder' $r ($r -eq '[true,true,true,false]')

# ---------- hide ----------
$r = J "const x = await pick(V + '\\copilot', 'Hide Folder'); await saveSessionNow(); return JSON.stringify([x, inRows(V + '\\copilot'), inRows(V + '\\Notes'), settings.vaultHidden.map((p) => samePath(p, V + '\\copilot'))])"
T 'H03 Hide Folder: copilot leaves the tree, the others stay, the list holds its path' $r ($r -eq '["ok",false,true,[true]]')
$saved = (Get-Content "$sp\appdata\session.json" -Raw | ConvertFrom-Json).ui.settings
T 'H03 The hidden list is written to notepad.md''s session (not the Vault)' (@($saved.vaultHidden) -join ';') (@($saved.vaultHidden).Count -eq 1 -and $saved.vaultHidden[0] -like '*\copilot')

$r = J "const a = await search('zebra', 'names'); const d1 = vault.search.done.hidden; const b = await search('striped', 'contents'); const d2 = vault.search.done.hidden; clearSearch(); return JSON.stringify([a, b, d1, d2])"
T 'H04 Names and Contents search leave out the hidden folder and everything in it' $r ($r -eq '[["zebra-1.md","zebra-3.md","zebra-5.md"],["zebra-1.md","zebra-3.md","zebra-5.md"],1,1]')

# ---------- show hidden ----------
$r = J "const x = await pick(null, 'Show Hidden Folders'); const row = rowOf(V + '\\copilot'); const m = labels(await menuOf(V + '\\copilot')); hideContextMenu(); const s = await search('zebra', 'names'); clearSearch(); return JSON.stringify([x, settings.vaultShowHidden, !!row && row.classList.contains('vault-hidden'), rowOf(V + '\\Notes').classList.contains('vault-hidden'), m.some((t) => t.includes('Unhide Folder')), m.find((t) => t.includes('Show Hidden')).startsWith('✓'), s])"
T 'H05 Show Hidden Folders: copilot is back, dimmed, with Unhide Folder and a tick; search finds everything' $r ($r -eq '["ok",true,true,false,true,true,["zebra-1.md","zebra-2.md","zebra-3.md","zebra-4.md","zebra-5.md"]]')

$r = J "await vaultSetExpanded(vault.nodes.get(vkey(V + '\\copilot')), true); await sleep(150); const r = rowOf(V + '\\copilot\\deep'); return JSON.stringify([!!r && r.classList.contains('vault-hidden')])"
T 'H05 What is inside a hidden folder is dimmed too' $r ($r -eq '[true]')

$r = J "await vaultSearchIn(vault.nodes.get(vkey(V + '\\copilot'))); await sleep(100); await pick(null, 'Show Hidden Folders'); const s = await search('zebra', 'names'); const out = [settings.vaultShowHidden, s]; clearSearch(); vault.scope = null; vaultUpdateScope(); return JSON.stringify(out)"
T 'H06 Search in folder on a hidden folder still searches it (the chosen folder is never left out)' $r ($r -eq '[false,["zebra-2.md","zebra-4.md"]]')

# ---------- unhide ----------
$r = J "await pick(null, 'Show Hidden Folders'); const x = await pick(V + '\\copilot', 'Unhide Folder'); await pick(null, 'Show Hidden Folders'); return JSON.stringify([x, settings.vaultHidden, settings.vaultShowHidden, inRows(V + '\\copilot'), rowOf(V + '\\copilot').classList.contains('vault-hidden')])"
T 'H07 Unhide Folder: the list is empty again and copilot shows normally' $r ($r -eq '["ok",[],false,true,false]')

# ---------- dot folders ----------
$r = J "openSettings(); await sleep(100); const cb = settingsEl.querySelector('input[data-s=vaultHideDots]'); const lbl = cb && cb.closest('label').textContent.trim(); cb.click(); await sleep(150); closeSettings(); const s = await search('zebra', 'names'); clearSearch(); return JSON.stringify([!!cb, lbl.startsWith('Hide folders starting with a dot'), settings.vaultHideDots, inRows(V + '\\.obsidian'), inRows(V + '\\.agents'), inRows(V + '\\copilot'), s])"
T 'H08 Settings > General > Hide folders starting with a dot: .obsidian and .agents leave the tree and search' $r ($r -eq '[true,true,true,false,false,true,["zebra-1.md","zebra-2.md","zebra-4.md"]]')

$r = J "await pick(null, 'Show Hidden Folders'); const row = rowOf(V + '\\.obsidian'); const x = await pick(V + '\\.obsidian', 'Unhide Folder'); await pick(null, 'Show Hidden Folders'); return JSON.stringify([!!row && row.classList.contains('vault-hidden'), x, inRows(V + '\\.obsidian')])"
T 'H08 A dot folder shown by Show Hidden is dimmed; Unhide Folder is greyed (the setting hides it)' $r ($r -eq '[true,"DISABLED Unhide Folder",false]')

$r = J "await pick(V + '\\copilot', 'Hide Folder'); await saveSessionNow(); return JSON.stringify([inRows(V + '\\copilot'), settings.vaultHidden.length])"
T 'H09 Before restart: copilot hidden again, dot setting on' $r ($r -eq '[false,1]')
Stop-App
Start-App $Exe $null -KeepSession
$r = J "await until(() => vault.state === 'ok' && vault.rows.length > 0); await sleep(200); return JSON.stringify([settings.vaultHideDots, settings.vaultHidden.length, ['.agents', '.obsidian', 'copilot', 'Notes'].map((n) => inRows(V + '\\' + n))])"
T 'H09 After restart: the hidden list and the dot setting are kept' $r ($r -eq '[true,1,[false,false,false,true]]')

$r = J "loadSettings({ vaultHidden: 'x', vaultShowHidden: 'yes', vaultHideDots: 1 }); const a = [settings.vaultHidden, settings.vaultShowHidden, settings.vaultHideDots]; loadSettings({ vaultHidden: [1, '', 'kept'] }); a.push(settings.vaultHidden); return JSON.stringify(a)"
T 'H10 Bad stored values are ignored' $r ($r -eq '[[],false,false,["kept"]]')
Stop-App

$after = Snapshot
T 'H11 Nothing on disk changed (no files added, no attributes set)' ($(if ($after -eq $before) { 'same' } else { 'CHANGED' })) ($after -eq $before)

Remove-Item $V -Recurse -Force -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
foreach ($x in @($results | Where-Object Result -eq 'FAIL')) { "FAILED: $($x.Test)`n   actual: $($x.Actual)" }
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
