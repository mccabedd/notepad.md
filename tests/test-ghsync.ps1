param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe",
    # A test-only build (cargo feature ghsync-fixture) that may use local file:// remotes when
    # NOTEPADMD_GHSYNC_FIXTURE=1. Part B is skipped when it isn't there. Never distribute it.
    [string]$FixtureExe = "F:\nmd-ghsync-fixture-target\release\notepad-md.exe"
)
# GitHub Sync, stages 1 to 3 (status, push and pull), end to end through the real UI.
# The Git side (discovery, blocking rules, fetch into a temporary ref, counting, commit, journal,
# guarded push) is tested in Rust (src-tauri/src/ghsync/repo/tests.rs and sync/tests.rs). This suite
# checks the settings page, the toolbar Sync button, the status and start-up checks. Disposable repositories in the test folder only, a fake identity, no network:
# part A never fetches (it only uses "Check settings" and checks that fail before any fetch), and
# part B fetches from a local bare repository.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 30000))])" }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }
function G([string]$dir) {
    # Plain Git for building fixtures (not the app's). A fake identity; nothing global is changed.
    $out = & git -c user.name=Fixture -c user.email=fixture@example.invalid -c core.autocrlf=false -C $dir @args 2>&1
    if ($LASTEXITCODE) { throw "git $args failed in ${dir}: $out" }
    return $out
}
function W([string]$path, [string]$text) {
    New-Item -ItemType Directory (Split-Path $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false))
}

$cfgFile = "$sp\appdata\github-sync.json"
$wait = "const until = async (f, ms=15000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); };"
$toast = "const toastText = () => { const t = document.getElementById('app-toast'); return t && t.classList.contains('show') ? t.textContent : ''; }; const clearToast = () => { const t = document.getElementById('app-toast'); if (t) { t.textContent = ''; t.classList.remove('show'); } };"
# A status check (as the start-up check runs it, but not quiet); returns the toast (or '').
# clickSync clicks the toolbar button (a sync) and waits for it to finish.
$click = "const clickCheck = async () => { clearToast(); const p = ghsCheck(false); const started = ghs.busy; await p; await until(() => !ghs.busy, 60000); await new Promise(r=>setTimeout(r,60)); return (started ? '' : 'NOT-STARTED ') + toastText(); }; const clickSync = async () => { clearToast(); document.getElementById('tb-ghsync').click(); const started = ghs.busy; await until(() => !ghs.busy, 60000); await new Promise(r=>setTimeout(r,60)); return (started ? '' : 'NOT-STARTED ') + toastText(); };"
$setText = "const setText = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await new Promise(r=>setTimeout(r,250)); };"
$get = "const cfg = () => invoke('cmd_ghsync_get');"
$P = "$wait $toast $click $setText $get"
# The button's group is shown or hidden by GitHub Sync (the toolbar itself may be off).
$tbVisible = "!document.getElementById('tb-ghsync-group').hidden"

# ---------- Fixtures ----------
$root = "$sp\ghsync"
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $root | Out-Null

# A: a repository whose remote is a GitHub address (never contacted).
$A = "$root\a-work"
New-Item -ItemType Directory $A | Out-Null
G $A init -q -b main | Out-Null
W "$A\Notes\note.md" "# note`n"
W "$A\Other\x.md" "x`n"
G $A add -A | Out-Null
G $A commit -q -m seed | Out-Null
G $A remote add origin https://github.com/example-owner/example-notes.git | Out-Null
$aHead = (G $A rev-parse HEAD)
$AJ = JS "$A\Notes"

# ---------- Part A: the normal build ----------
Remove-Item $cfgFile -ErrorAction SilentlyContinue
Start-App $Exe $null
$r = J "$P const c = await cfg(); return JSON.stringify([c.enabled, c.remoteUrl, c.gitPath, c.folder, c.hideSuccess, c.checkOnStartup, c.autoSyncOnStartup, c.intervalMinutes, $tbVisible])"
T 'A01 Defaults: off, blank connection settings, check on start-up on, toolbar button hidden' $r ($r -eq '[false,"","","",false,true,false,0,false]')
T 'A01 Nothing is written until a setting changes' (Test-Path $cfgFile) (-not (Test-Path $cfgFile))
$r = J "$P const a = await invoke('cmd_ghsync_check'); const b = await invoke('cmd_ghsync_validate'); return JSON.stringify([a.code, b.code, a.ok])"
T 'A02 Turned off: a check stops before Git runs ("disabled")' $r ($r -eq '["disabled","disabled",false]')

$r = J "$P openSettings(); document.getElementById('stab-github').click(); await new Promise(r=>setTimeout(r,100)); const page = document.getElementById('ghsync-page'); return JSON.stringify([!page.hidden, settings.settingsTab, document.getElementById('ghs-fields').disabled, document.getElementById('ghs-enabled').checked, document.getElementById('ghs-url').placeholder])"
T 'A03 GitHub Sync tab: page shown, fields dimmed while off' $r ($r -eq '[true,"github",true,false,"https://github.com/OWNER/REPO.git"]')

$r = J "$P document.getElementById('ghs-enabled').click(); await until(async () => (await cfg()).enabled); const tb = !toolbarEl.classList.contains('hidden'); setToolbarVisible(true); await new Promise(r=>setTimeout(r,50)); const shown = !!document.getElementById('tb-ghsync').offsetParent; setToolbarVisible(tb); return JSON.stringify([(await cfg()).enabled, document.getElementById('ghs-fields').disabled, $tbVisible, shown])"
T 'A04 Switching it on saves at once, enables the fields and shows the toolbar button' $r ($r -eq '[true,false,true,true]')
T 'A04 Saved in its own settings file' (Test-Path $cfgFile) (Test-Path $cfgFile)

$r = J "$P await setText('ghs-url', 'https://user:ghp_FAKE0000@github.com/example-owner/example-notes.git'); const e = document.getElementById('ghs-url-err'); return JSON.stringify([!e.hidden, (await cfg()).remoteUrl, document.getElementById('ghs-url').value.includes('user:'), document.getElementById('ghs-url').getAttribute('aria-invalid')])"
T 'A05 A URL with credentials is refused (error shown, nothing saved, typed text kept to correct)' $r ($r -eq '[true,"",true,"true"]')
$fileUrl = 'file:///' + ("$root\remote.git").Replace('\', '/')
$r = J "$P await setText('ghs-url', '$(JS $fileUrl)'); return JSON.stringify([!document.getElementById('ghs-url-err').hidden, (await cfg()).remoteUrl])"
T 'A05 A file:// URL is refused by the normal build' $r ($r -eq '[true,""]')
$r = J "$P await setText('ghs-url', 'https://github.com/example-owner/example-notes.git'); return JSON.stringify([document.getElementById('ghs-url-err').hidden, (await cfg()).remoteUrl])"
T 'A05 A GitHub URL is saved' $r ($r -eq '[true,"https://github.com/example-owner/example-notes.git"]')

$r = J "$P await setText('ghs-git', 'git'); const a = [!document.getElementById('ghs-git-err').hidden, (await cfg()).gitPath]; await setText('ghs-git', ''); a.push(document.getElementById('ghs-git-err').hidden); return JSON.stringify(a)"
T 'A06 Git path must be a full path or blank' $r ($r -eq '[true,"",true]')
$r = J "$P await setText('ghs-interval', '99999'); const a = [!document.getElementById('ghs-interval-err').hidden, (await cfg()).intervalMinutes]; await setText('ghs-interval', '30'); a.push(document.getElementById('ghs-interval-err').hidden, (await cfg()).intervalMinutes); await setText('ghs-interval', '0'); return JSON.stringify(a)"
T 'A07 Interval: 0 to 10080 minutes' $r ($r -eq '[true,0,true,30]')

# The folder normally comes from Browse (a native dialog); the test sets it the same way the page does.
$r = J "$P document.getElementById('ghs-folder').value = '$AJ'; await ghsSave(); const st = document.getElementById('ghs-status'); st.textContent = ''; document.getElementById('ghs-test').click(); await until(() => !ghs.busy && st.textContent !== '' && st.textContent !== 'Checking...'); const s = document.getElementById('ghs-status'); return JSON.stringify([(await cfg()).folder === '$AJ', s.textContent, s.classList.contains('error')])"
T 'A08 Check settings (no network): repository, branch, remote and folder' $r ($r -like '`[true,"Repository found. Branch main, tracking origin/main; checking the Notes folder.",false`]')
$r = (G $A for-each-ref --format='%(refname)') -join ','
T 'A08 The repository is untouched (same HEAD, no new refs)' "$r / $(G $A rev-parse HEAD)" (((G $A rev-parse HEAD) -eq $aHead) -and $r -notmatch 'notepadmd' -and -not (Test-Path "$A\.git\FETCH_HEAD"))

$r = J "$P await setText('ghs-url', 'https://github.com/example-owner/another-repo.git'); const st = document.getElementById('ghs-status'); st.textContent = ''; document.getElementById('ghs-test').click(); await until(() => !ghs.busy && st.textContent !== '' && st.textContent !== 'Checking...'); const s = document.getElementById('ghs-status'); return JSON.stringify([s.classList.contains('error'), s.textContent])"
T 'A09 A remote that does not match is refused in plain words (no path, URL or Git output)' $r ($r -match '^\[true,"' -and $r -notmatch 'a-work|github\.com|fatal|ghsync')
$r = J "$P return await clickSync()"
T 'A10 Toolbar sync: refused before any fetch; the message has no path, URL or Git output' $r ($r -like 'GitHub Sync: *' -and $r -notmatch 'a-work|github\.com|fatal|NOT-STARTED')
$r = J "$P closeSettings(); document.getElementById('tb-ghsync').click(); const busy1 = ghs.busy; document.getElementById('tb-ghsync').click(); await until(() => !ghs.busy, 60000); return JSON.stringify([busy1, document.getElementById('tb-ghsync').getAttribute('aria-busy')])"
T 'A11 The button shows it is busy while syncing, and is idle after' $r ($r -eq '[true,"false"]')

$r = J "$P resetSettings(); await until(async () => !(await cfg()).enabled); const c = await cfg(); return JSON.stringify([c.enabled, c.remoteUrl, c.folder, $tbVisible])"
T 'A12 Reset settings turns GitHub Sync off and blanks it' $r ($r -eq '[false,"","",false]')
Stop-App

# ---------- Part B: the fixture build (local bare remote, real fetches) ----------
if (-not (Test-Path $FixtureExe)) {
    T 'B Fixture build present' $FixtureExe $false
} else {
    $remote = "$root\remote.git"
    $W2 = "$root\work"
    $O = "$root\other"
    G $root init -q --bare -b main remote.git | Out-Null
    G $root clone -q $fileUrl work 2>$null | Out-Null
    W "$W2\Notes\note.md" "# note`n"
    W "$W2\Elsewhere\e.md" "e`n"
    G $W2 add -A | Out-Null
    G $W2 commit -q -m seed | Out-Null
    G $W2 push -q -u origin main 2>$null | Out-Null
    G $root clone -q $fileUrl other 2>$null | Out-Null
    $WJ = JS "$W2\Notes"
    # A copy in the test folder (so Start-App's clean-up finds it), under its own name.
    $fx = "$sp\ghsync-fixture\notepad.md.exe"
    New-Item -ItemType Directory (Split-Path $fx) -Force | Out-Null
    Copy-Item $FixtureExe $fx -Force

    $env:NOTEPADMD_GHSYNC_FIXTURE = '1'
    Start-App $fx $null
    $r = J "$P const res = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), enabled: true, remoteUrl: '$(JS $fileUrl)', folder: '$WJ', hideSuccess: false, checkOnStartup: false } }); await refreshGhsyncPage(); return JSON.stringify([Object.keys(res.errors), $tbVisible])"
    T 'B00 Setup: fixture remote accepted, button shown' $r ($r -eq '[[],true]')

    $r = J "$P return await clickCheck()"
    T 'B01 Equal: "Up to date with GitHub."' $r ($r -eq 'GitHub Sync: Up to date with GitHub.')

    W "$W2\Notes\note.md" "# note`nedited`n"
    W "$W2\Notes\new.md" "new`n"
    W "$W2\Elsewhere\e.md" "changed outside`n"
    $r = J "$P return await clickCheck()"
    T 'B02 Changes are counted in the selected folder only' $r ($r -eq 'GitHub Sync: Up to date with GitHub. 2 uncommitted changes in the folder.')

    W "$O\Notes\remote.md" "from elsewhere`n"
    G $O add -A | Out-Null
    G $O commit -q -m remote | Out-Null
    G $O push -q 2>$null | Out-Null
    $before = (G $W2 rev-parse HEAD), (G $W2 rev-parse refs/remotes/origin/main), [IO.File]::ReadAllText("$W2\Notes\note.md")
    $r = J "$P return await clickCheck()"
    T 'B03 Behind: "GitHub has 1 new commit."' $r ($r -eq 'GitHub Sync: GitHub has 1 new commit. 2 uncommitted changes in the folder.')
    $after = (G $W2 rev-parse HEAD), (G $W2 rev-parse refs/remotes/origin/main), [IO.File]::ReadAllText("$W2\Notes\note.md")
    $refs = (G $W2 for-each-ref --format='%(refname)') -join ','
    T 'B03 Nothing changes: HEAD, origin/main and the files are as they were; no temporary ref or FETCH_HEAD left' $refs ((($before -join '|') -eq ($after -join '|')) -and $refs -notmatch 'notepadmd' -and -not (Test-Path "$W2\.git\FETCH_HEAD"))

    # Back to equal and clean, then Hide Success Message.
    G $W2 checkout -q -- . | Out-Null
    Remove-Item "$W2\Notes\new.md"
    G $W2 pull -q --ff-only 2>$null | Out-Null
    $r = J "$P openSettings(); document.getElementById('stab-github').click(); document.getElementById('ghs-hide-success').click(); await until(async () => (await cfg()).hideSuccess); closeSettings(); return await clickCheck()"
    T 'B04 Hide Success Message: no message when there is nothing to do' $r ($r -eq '')
    $r = J "$P return await clickSync()"
    T 'B04 Hide Success Message: no message after a sync with nothing to do' $r ($r -eq '')
    $r = J "$P const r = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), hideSuccess: false } }); await refreshGhsyncPage(); return JSON.stringify([Object.keys(r.errors), !document.getElementById('ghs-warning').hidden, document.getElementById('ghs-warning').textContent.includes('sent to GitHub')])"
    T 'B08 The activation warning is shown while sync is on' $r ($r -eq '[[],true,true]')

    # ---- Stage 2: the sync ----
    $remoteBefore = (G $remote rev-parse main)
    $headBefore = (G $W2 rev-parse HEAD)
    W "$W2\Notes\note.md" "# note`nsynced`n"
    W "$W2\Elsewhere\e.md" "changed outside`n"
    $NJ = JS "$W2\Notes\note.md"
    $r = J "$P await openPath('$NJ'); const d = getActive(); d.content += 'typed'; markDirty(d); const t = await clickSync(); d.content = d.savedContent; markDirty(d); return t"
    T 'B09 An edited tab in the folder: refused before any Git runs' $r ($r -eq 'GitHub Sync: Save or close edited sync files first.')
    T 'B09 Nothing changed: HEAD and GitHub as they were' "" (((G $W2 rev-parse HEAD) -eq $headBefore) -and ((G $remote rev-parse main) -eq $remoteBefore))

    $r = J "$P return await clickSync()"
    T 'B10 Sync: the folder change is committed and sent' $r ($r -eq 'GitHub Sync complete: 1 commit sent to GitHub.')
    $head = (G $W2 rev-parse HEAD)
    $files = (G $W2 diff-tree --no-commit-id --name-only -r "$headBefore" $head) -join ','
    $st = (G $W2 status --porcelain) -join ','
    $branch = (G $W2 symbolic-ref HEAD)
    T 'B10 GitHub has the commit; it changes only the folder; the outside change stays uncommitted; same branch' "$files | $st | $branch" ((G $remote rev-parse main) -eq $head -and $files -eq 'Notes/note.md' -and $st -eq ' M Elsewhere/e.md' -and $branch -eq 'refs/heads/main')
    $msg = (G $W2 log -1 --format=%s)
    T 'B10 Commit message' $msg ($msg -eq 'Sync files with notepad.md')

    $r = J "$P return await clickSync()"
    T 'B11 Sync again: nothing to send' $r ($r -eq 'GitHub Sync complete. Nothing to send.')

    G $W2 commit -q -am outside | Out-Null
    $r = J "$P return await clickSync()"
    T 'B12 A local commit outside the folder: nothing is pushed' $r ($r -like 'GitHub Sync: A local commit changes files outside the sync folder*' -and (G $remote rev-parse main) -eq $head)
    G $W2 reset -q --hard $head | Out-Null

    # An interrupted sync (a journal this run can't resolve) blocks until cleared in Settings.
    $journal = "$sp\appdata\github-sync\work\journal.json"
    W $journal "{not json"
    $r = J "$P return await clickSync()"
    T 'B13 Interrupted sync: recovery required' $r ($r -like 'GitHub Sync: Sync interrupted. Recovery required*')
    $r = J "$P openSettings(); document.getElementById('stab-github').click(); const row = document.getElementById('ghs-recovery-row'); const shown = !row.hidden; document.getElementById('ghs-clear-recovery').click(); await until(() => row.hidden); closeSettings(); return JSON.stringify([shown, row.hidden])"
    T 'B13 Clear recovery: the button is shown, and clearing hides it' $r ($r -eq '[true,true]')
    T 'B13 The journal is set aside, not deleted' "" (-not (Test-Path $journal) -and (Test-Path "$journal.bak"))
    $r = J "$P return await clickSync()"
    T 'B13 Syncing works again' $r ($r -eq 'GitHub Sync complete. Nothing to send.')

    # Start-up check: shows a message only when GitHub has something new.
    $r = J "$P const r = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), checkOnStartup: true, hideSuccess: false } }); return JSON.stringify(Object.keys(r.errors))"
    Stop-App
    Start-App $fx $null -KeepSession
    $r = J "$P await new Promise(r=>setTimeout(r,7000)); await until(() => !ghs.busy); return toastText()"
    T 'B05 Start-up check, up to date: stays quiet' $r ($r -eq '')
    G $O pull -q --ff-only 2>$null | Out-Null
    W "$O\Notes\remote2.md" "again`n"
    G $O add -A | Out-Null
    G $O commit -q -m remote2 | Out-Null
    G $O push -q 2>$null | Out-Null
    Stop-App
    Start-App $fx $null -KeepSession
    $r = J "$P await until(() => toastText() !== '', 15000); return toastText()"
    T 'B06 Start-up check, GitHub has changes: says so a few seconds after start' $r ($r -eq 'GitHub Sync: GitHub has 1 new commit.')

    # ---- Stage 3: pulling ----
    # GitHub is 1 commit ahead (remote2.md). One more changes a file that is open in a tab.
    W "$O\Notes\note.md" "# note`nsynced`nfrom GitHub`n"
    G $O commit -q -am remote3 | Out-Null
    G $O push -q 2>$null | Out-Null
    $headBefore = (G $W2 rev-parse HEAD)
    W "$W2\Notes\local.md" "local`n"
    $r = J "$P return await clickSync()"
    T 'B14 Behind with a local change in the folder: nothing is pulled' $r ($r -like 'GitHub Sync: GitHub has 2 new commits and the folder has local changes, so nothing was synced.*')
    T 'B14 Nothing changed: HEAD and the files as they were' "" ((G $W2 rev-parse HEAD) -eq $headBefore -and -not (Test-Path "$W2\Notes\remote2.md") -and (Test-Path "$W2\Notes\local.md"))
    Remove-Item "$W2\Notes\local.md"

    $NJ = JS "$W2\Notes\note.md"
    $r = J "$P await openPath('$NJ'); const t = await clickSync(); await until(() => getActive().content.includes('from GitHub'), 5000); const d = getActive(); return JSON.stringify([t, d.content.includes('from GitHub'), !!d.dirty])"
    T 'B15 Behind and clean: the commits are pulled and the open tab is reloaded' $r ($r -eq '["GitHub Sync complete: 2 commits received from GitHub.",true,false]')
    # Asked as the repository is configured (G turns autocrlf off; the pull follows the user's setting).
    $st = (& git -C $W2 status --porcelain) -join ','
    $branch = (G $W2 symbolic-ref HEAD)
    T 'B15 The branch is at GitHub''s commit; the files match; nothing uncommitted; same branch' "$st | $branch" ((G $W2 rev-parse HEAD) -eq (G $remote rev-parse main) -and (Test-Path "$W2\Notes\remote2.md") -and ([IO.File]::ReadAllText("$W2\Notes\note.md") -replace "`r", '') -eq "# note`nsynced`nfrom GitHub`n" -and $st -eq '' -and $branch -eq 'refs/heads/main')
    $r = J "$P return await clickSync()"
    T 'B16 Sync again: nothing to send' $r ($r -eq 'GitHub Sync complete. Nothing to send.')

    # ---- Automatic syncs ----
    # tick() backdates the latest sync by just over a minute and runs the interval timer's check.
    $tick = "const tick = async () => { clearToast(); ghs.lastRunAt -= 61000; ghs.lastRunMono -= 61000; ghsAutoTick(); const started = ghs.busy; await until(() => !ghs.busy, 60000); await new Promise(r=>setTimeout(r,60)); return (started ? '' : 'NOT-STARTED ') + toastText(); }; const setCfg = async (o) => { const r = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), ...o } }); await refreshGhsyncPage(); return Object.keys(r.errors).join(','); };"
    $A = "$P $tick"
    $r = J "$A const e = await setCfg({ intervalMinutes: 1, hideSuccess: false }); ghsAutoTick(); return e + '|' + ghs.busy"
    T 'C01 Interval set, not yet due: no sync' $r ($r -eq '|false')
    W "$W2\Notes\auto.md" "auto`n"
    $r = J "$A return await tick()"
    T 'C02 Interval due: a sync runs and reports what was sent' $r ($r -eq 'GitHub Sync complete: 1 commit sent to GitHub.')
    T 'C02 GitHub has the commit' "" ((G $remote rev-parse main) -eq (G $W2 rev-parse HEAD))
    $r = J "$A return await tick()"
    T 'C03 Interval due, nothing to do: quiet' $r ($r -eq '')
    $NJ = JS "$W2\Notes\note.md"
    $r = J "$A await openPath('$NJ'); const d = getActive(); d.content += 'typed'; markDirty(d); const a = await tick(); const tip1 = document.getElementById('tb-ghsync').title; const b = await tick(); return JSON.stringify([a, tip1.includes('Last automatic sync: Save or close edited sync files first.'), b])"
    T 'C04 A problem is shown once, marked automatic, and kept in the tooltip' $r ($r -eq '["GitHub Sync (automatic): Save or close edited sync files first.",true,""]')
    $r = J "$A const d = getActive(); d.content = d.savedContent; markDirty(d); const a = await tick(); return JSON.stringify([a, document.getElementById('tb-ghsync').title])"
    T 'C05 Problem gone: quiet, tooltip cleared' $r ($r -eq '["","GitHub Sync: sync now"]')
    $r = J "$A await setCfg({ intervalMinutes: 0 }); return await tick()"
    T 'C06 Interval 0: no sync' $r ($r -eq 'NOT-STARTED ')

    # Auto sync on start-up: syncs instead of only checking.
    $r = J "$A return await setCfg({ autoSyncOnStartup: true, checkOnStartup: true })"
    G $O pull -q --ff-only 2>$null | Out-Null
    W "$O\Notes\remote4.md" "four`n"
    G $O add -A | Out-Null
    G $O commit -q -m remote4 | Out-Null
    G $O push -q 2>$null | Out-Null
    Stop-App
    Start-App $fx $null -KeepSession
    $r = J "$P await until(() => toastText() !== '', 15000); return toastText()"
    T 'C07 Auto sync on start-up: GitHub''s commit is received a few seconds after start' $r ($r -eq 'GitHub Sync complete: 1 commit received from GitHub.')
    T 'C07 The file arrived; the branch is at GitHub''s commit' "" ((Test-Path "$W2\Notes\remote4.md") -and (G $W2 rev-parse HEAD) -eq (G $remote rev-parse main))
    $r = J "$A return await setCfg({ autoSyncOnStartup: false })"

    # Turned off again: no button, no start-up check.
    $r = J "$P const r = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), enabled: false } }); await refreshGhsyncPage(); return JSON.stringify([$tbVisible, (await invoke('cmd_ghsync_check')).code])"
    T 'B07 Turned off: button hidden, checks refused' $r ($r -eq '[false,"disabled"]')
    Stop-App
    Remove-Item Env:NOTEPADMD_GHSYNC_FIXTURE
}

Remove-Item $cfgFile -ErrorAction SilentlyContinue
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
