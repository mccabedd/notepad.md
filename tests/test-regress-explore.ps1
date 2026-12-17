param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe")
# Full regression (2026-12): exploratory edge cases that no other suite names directly. File edge
# cases (empty file, mixed line endings, deleted while open, long Unicode name, large file, racing
# saves), Vault path boundaries through the real IPC commands, and startup with malformed data files.
# Everything lives in the test folder (NOTEPADMD_TEST_DIR); no real Vault, profile or network.
#   tests\test-regress-explore.ps1 -Exe <notepad.md.exe>
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }); Write-Host "$(if ($pass) { 'PASS' } else { 'FAIL' })  $name  ::  $actual" }
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 60000))])" }
$utf8 = New-Object Text.UTF8Encoding $false
$work = "$sp\work-explore"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$w = $work.Replace('\', '/')
# Message boxes are recorded, never shown (they would block the page).
$P = "window.__msgs = window.__msgs || []; if (!window.__stub) { window.__stub = 1; dialogApi.message = async (m) => { window.__msgs.push(String(m)); }; dialogApi.ask = async (m) => { window.__msgs.push('ASK ' + String(m)); return false; }; }"
function Hex([string]$p) { ([IO.File]::ReadAllBytes($p) | ForEach-Object { $_.ToString('X2') }) -join ' ' }

try {
    Start-App $Exe $null
    J "window.__errs = []; window.addEventListener('error', (e) => window.__errs.push(String(e.message))); window.addEventListener('unhandledrejection', (e) => window.__errs.push('rej ' + String(e.reason))); return 1" | Out-Null

    # ---------- E01 empty file ----------
    [IO.File]::WriteAllBytes("$work\empty.md", [byte[]]@())
    $r = J "$P const d = await openPath('$w/empty.md'); applyEdit(d, 0, 0, 'x'); const a = await saveDocGeneric(d); applyEdit(d, 0, 1, ''); const b = await saveDocGeneric(d); return JSON.stringify([d.content, a, b, d.dirty, d.encoding])"
    $len = (Get-Item "$work\empty.md").Length
    T 'E01 Empty file: edit, save, empty again, save: 0 bytes on disk (no BOM, no newline added)' "$r len=$len" ($r -eq '["",true,true,false,"utf8"]' -and $len -eq 0)

    # ---------- E02 mixed line endings ----------
    [IO.File]::WriteAllBytes("$work\mixed.txt", [Text.Encoding]::ASCII.GetBytes("one`r`ntwo`nthree`r`nfour`n"))
    $r = J "$P const d = await openPath('$w/mixed.txt'); const i = d.content.indexOf('three'); applyEdit(d, i, i + 5, 'THREE'); return JSON.stringify([await saveDocGeneric(d), d.dirty])"
    $h = Hex "$work\mixed.txt"
    T 'E02 Mixed CRLF/LF file: one line edited, every other line keeps its own ending' "$r | $h" ($r -eq '[true,false]' -and [IO.File]::ReadAllText("$work\mixed.txt") -eq "one`r`ntwo`nTHREE`r`nfour`n")

    # ---------- E03 file deleted by another program while open ----------
    [IO.File]::WriteAllText("$work\gone.md", "keep me`n", $utf8)
    J "$P await openPath('$w/gone.md'); return 1" | Out-Null
    Remove-Item "$work\gone.md" -Force; Start-Sleep -Milliseconds 2500
    $r = J "$P window.__msgs = []; const d = getActive(); applyEdit(d, 0, 0, 'edited '); const ok = await saveDocGeneric(d); return JSON.stringify([ok, d.dirty, d.content, window.__msgs.length])"
    $exists = Test-Path "$work\gone.md"
    $disk = if ($exists) { [IO.File]::ReadAllText("$work\gone.md") } else { '' }
    $o = $r | ConvertFrom-Json
    # Either saved (file recreated with exactly the tab's text) or refused with the text kept in a dirty tab: never lost.
    $okSaved = $o[0] -eq $true -and $exists -and $disk -eq "edited keep me`n" -and $o[1] -eq $false
    $okKept = $o[0] -eq $false -and $o[1] -eq $true -and $o[2] -eq "edited keep me`n"
    T 'E03 File deleted while open: save recreates it with the tab text, or refuses and keeps the text (never lost)' "$r exists=$exists" ($okSaved -or $okKept)

    # ---------- E04 long Unicode file name ----------
    $name = 'Ünïcødé 日本語 ' + [char]::ConvertFromUtf32(0x1F600) + ' ' + ('n' * 180) + '.md'
    [IO.File]::WriteAllText("$work\$name", "# Title`n", $utf8)
    $jsPath = ("$w/$name").Replace("'", "\'")
    $r = J "$P const d = await openPath('$jsPath'); if (!d) return 'null ' + JSON.stringify(window.__msgs); applyEdit(d, d.content.length, d.content.length, 'body ✓\n'); return JSON.stringify([await saveDocGeneric(d), d.dirty, tabTitle(d).length > 0])"
    T 'E04 Long Unicode/emoji file name (~200 chars): opens, saves, text intact' "$r" ($r -eq '[true,false,true]' -and [IO.File]::ReadAllText("$work\$name", $utf8) -eq "# Title`nbody ✓`n")

    # ---------- E05 large file ----------
    $line = 'INFO 2026-12-17 12:00:00.000 [worker-7] request handled in 12 ms, status=200, path=/api/v1/items' + "`n"
    $big = New-Object Text.StringBuilder; while ($big.Length -lt 8MB) { [void]$big.Append($line) }
    [IO.File]::WriteAllText("$work\big.log", $big.ToString(), $utf8)
    $size = (Get-Item "$work\big.log").Length
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = J "$P const t = performance.now(); const d = await openPath('$w/big.log'); const tOpen = Math.round(performance.now() - t); applyEdit(d, d.content.length, d.content.length, 'END-MARK\n'); const t2 = performance.now(); const ok = await saveDocGeneric(d); return JSON.stringify([ok, d.layoutMode || '', tOpen, Math.round(performance.now() - t2)])"
    $sw.Stop()
    $after = (Get-Item "$work\big.log").Length
    $tail = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes("$work\big.log"), [int]$after - 9, 9)
    T 'E05 Large file (8 MB log): opens in Edit Only, one edit saved, size grows by exactly the edit' "$r size=$size->$after wall=$($sw.ElapsedMilliseconds)ms" ($r -match '^\[true,"edit-only",\d+,\d+\]$' -and $after -eq $size + 9 -and $tail -eq "END-MARK`n")

    # ---------- E06 racing saves ----------
    [IO.File]::WriteAllText("$work\race2.md", "start`n", $utf8)
    $r = J "$P window.__msgs = []; const d = await openPath('$w/race2.md'); const ps = []; for (let i = 0; i < 15; i++) { applyEdit(d, 0, d.content.length, 'version ' + i + '\n'); ps.push(saveDocGeneric(d)); } const res = await Promise.all(ps); return JSON.stringify([res.filter(Boolean).length, d.dirty, d.content, window.__msgs.length])"
    $left = @(Get-ChildItem $work -Force | Where-Object { $_.Name -like '*.notepadmd-tmp' -or $_.Name -like '*.tmp' }).Count
    $disk = [IO.File]::ReadAllText("$work\race2.md")
    $o = $r | ConvertFrom-Json
    T 'E06 15 overlapping saves: every save succeeds with no error or prompt; the file ends with the last text, tab clean, no temp files left' "$r disk=$($disk.Trim()) left=$left" ($disk -eq "version 14`n" -and $o[0] -eq 15 -and $o[1] -eq $false -and $o[3] -eq 0 -and $left -eq 0)

    # ---------- E10 quick double/triple saves, repeated (found in the v2.4.3 full run) ----------
    # Before the fix: spurious "Could not save" errors and "changed outside notepad.md" prompts from our
    # own overlapping saves, conflict flags, and a tab marked saved while the disk held an earlier text.
    [IO.File]::WriteAllText("$work\race3.md", "start`n", $utf8)
    $r = J @"
$P const d = await openPath('$w/race3.md'); const o = { falses: 0, msgs: 0, cleanButDiskDiffers: 0, conflict: 0, sample: '' };
for (let k = 0; k < 16; k++) {
  window.__msgs = []; const ps = []; const n = 2 + (k % 2);
  for (let i = 0; i < n; i++) { applyEdit(d, 0, d.content.length, 'r' + k + ' v' + i + '\n'); ps.push(saveDocGeneric(d)); }
  const res = await Promise.all(ps);
  o.falses += res.filter(x => !x).length; o.msgs += window.__msgs.length; if (!o.sample && window.__msgs.length) o.sample = window.__msgs[0].slice(0, 120);
  await new Promise(r => setTimeout(r, 700));
  const disk = (await invoke('cmd_read_file', { path: d.path })).content.replace(/\r\n/g, '\n');
  if (!d.dirty && disk !== d.content) o.cleanButDiskDiffers++;
  if (d.conflict) o.conflict++;
}
return JSON.stringify(o);
"@
    T 'E10 Quick double/triple saves x16: no error, no overwrite prompt, no conflict; never marked saved while the disk differs' "$r" ($r -eq '{"falses":0,"msgs":0,"cleanButDiskDiffers":0,"conflict":0,"sample":""}')

    # ---------- E11 long path (found in the v2.4.3 full run) ----------
    # A document whose own path is just under 260 characters: the save's temporary name passes 260.
    $n11 = ('n' * (250 - $work.Length - 4)) + '.md'
    [IO.File]::WriteAllText("$work\$n11", "# T`n", $utf8)
    $r = J "$P window.__msgs = []; const d = await openPath('$w/$n11'); if (!d) return 'open failed'; applyEdit(d, d.content.length, d.content.length, 'saved\n'); return JSON.stringify([await saveDocGeneric(d), d.dirty, window.__msgs.length])"
    T 'E11 A document whose path is 250 characters saves (its temporary name passes 260)' "$r path=$(("$work\$n11").Length)" ($r -eq '[true,false,0]' -and [IO.File]::ReadAllText("$work\$n11") -eq "# T`nsaved`n")

    # ---------- E07 Vault path boundaries through the IPC commands ----------
    $vault = "$work\vault"; New-Item -ItemType Directory "$vault\sub" -Force | Out-Null
    [IO.File]::WriteAllText("$vault\sub\in.md", "inside`n", $utf8)
    [IO.File]::WriteAllText("$work\secret.txt", "outside secret`n", $utf8)
    $v = $vault.Replace('\', '/')
    $r = J "const tries = [['open ..', () => invoke('cmd_vault_open_file', { root: '$v', path: '$v/sub/../../secret.txt' })], ['open abs', () => invoke('cmd_vault_open_file', { root: '$v', path: '$w/secret.txt' })], ['open note ..', () => invoke('cmd_vault_open_note', { root: '$v', path: '$v/../secret.txt' })], ['save_new ..', () => invoke('cmd_vault_save_new', { root: '$v', name: '../escaped.md', content: 'x' })], ['save_new abs', () => invoke('cmd_vault_save_new', { root: '$v', name: '$w/escaped2.md', content: 'x' })], ['create_note dir', () => invoke('cmd_vault_create_note', { root: '$v', dir: '$w', name: 'escaped3' })], ['create_note ..', () => invoke('cmd_vault_create_note', { root: '$v', dir: '$v', name: '../escaped4' })], ['rename ..', () => invoke('cmd_vault_rename', { root: '$v', path: '$v/sub/in.md', name: '../../escaped5.md' })], ['delete outside', () => invoke('cmd_vault_delete', { root: '$v', path: '$w/secret.txt', permanent: false })], ['folder ..', () => invoke('cmd_vault_create_folder', { root: '$v', dir: '$v', name: '../escaped6' })]]; const out = []; for (const [n, f] of tries) { try { const x = await f(); out.push(n + '=ALLOWED ' + JSON.stringify(x).slice(0, 80)); } catch (e) { out.push(n + '=refused'); } } return out.join(' | ')"
    $escaped = @(Get-ChildItem $work -Force -Filter 'escaped*').Count
    T 'E07 Vault IPC refuses every path outside the Vault (.., absolute, rename/create/delete/folder)' "$r | escaped files=$escaped secret=$(Test-Path "$work\secret.txt")" ($r -notmatch 'ALLOWED' -and $escaped -eq 0 -and (Test-Path "$work\secret.txt") -and (Test-Path "$vault\sub\in.md"))
    $r = J "const x = await invoke('cmd_vault_open_file', { root: '$v', path: '$v/sub/in.md' }); return x.content"
    T 'E07 Control: a note inside the Vault opens through the same command' $r ($r -eq "inside`n")

    $errs = J "return JSON.stringify(window.__errs)"
    T 'E08 No uncaught page errors during the file and Vault checks' $errs ($errs -eq '[]')
    Stop-App

    # ---------- E09 startup with malformed data files ----------
    $ad = "$sp\appdata"
    $saved = @{}
    foreach ($f in 'session.json', 'ai-config.json', 'github-sync.json', 'ai-history.json', 'ai-usage.json') { if (Test-Path "$ad\$f") { $saved[$f] = [IO.File]::ReadAllBytes("$ad\$f") } }
    try {
        foreach ($f in 'session.json', 'ai-config.json', 'github-sync.json', 'ai-history.json', 'ai-usage.json') { [IO.File]::WriteAllText("$ad\$f", '{ "broken": [1, 2,', $utf8) }
        [IO.File]::WriteAllText("$work\after.md", "after restart`n", $utf8)
        Start-App $Exe "$work\after.md" -KeepSession
        $r = J "$P await new Promise(r => setTimeout(r, 1500)); return JSON.stringify([docs.length > 0, !!docs.find(d => d.path && /after\.md$/.test(d.path)), typeof aiChat !== 'undefined'])"
        T 'E09 Startup with malformed session, AI, sync, history and usage files: the window opens and the requested file is there' $r ($r -eq '[true,true,true]')
        $r = J "try { const a = await invoke('cmd_ai_get'); const g = await invoke('cmd_ghsync_get'); return JSON.stringify([typeof a, typeof g]); } catch (e) { return 'ERR ' + e; }"
        T 'E09 AI and GitHub Sync settings fall back to defaults instead of failing' $r ($r -eq '["object","object"]')
        $r = J "const d = getActive(); applyEdit(d, 0, 0, 'ok '); return String(await saveDocGeneric(d))"
        T 'E09 Saving still works after the malformed start' $r ($r -eq 'true' -and [IO.File]::ReadAllText("$work\after.md") -eq "ok after restart`n")
    } finally {
        Stop-App
        foreach ($f in 'session.json', 'ai-config.json', 'github-sync.json', 'ai-history.json', 'ai-usage.json') { if ($saved.ContainsKey($f)) { [IO.File]::WriteAllBytes("$ad\$f", $saved[$f]) } else { Remove-Item "$ad\$f" -ErrorAction SilentlyContinue } }
    }
    T 'E99 The suite ran to the end' 'yes' $true
} catch {
    T 'E99 The suite ran to the end' "aborted: $($_.Exception.Message) @ line $($_.InvocationInfo.ScriptLineNumber)" $false
} finally {
    Stop-App
}
$results | Format-Table -AutoSize -Wrap | Out-String -Width 300 | Write-Host
$fail = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
Write-Host "PASS: $($results.Count - $fail)  FAIL: $fail"
if ($fail) { exit 1 }
