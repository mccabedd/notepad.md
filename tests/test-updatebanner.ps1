param(
    [string]$Exe, # the distribution build (U13)
    [string]$FixtureA = 'F:\nmd-fixture\A\notepad.md.exe', # test build v2.1.7 (cargo feature update-fixture)
    [string]$FixtureB = 'F:\nmd-fixture\B\notepad.md.exe'  # test build v2.1.8: the "new version"
)
# Pack #5 (v2.1.7): update scheduling, the banner and release trust, end to end.
# Build the two test builds first (isolated copies, the repository is not touched):
#   tests\build-update-fixture.ps1 -Version 2.1.7 -Out F:\nmd-fixture\A
#   tests\build-update-fixture.ps1 -Version 2.1.8 -Out F:\nmd-fixture\B
# Every check reads a local release file (file:///, test builds only): nothing reaches GitHub.
# Installs happen only to a COPY of build A inside the test folder.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" })
}
function N([string]$name, [string]$why) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = 'NOT RUN'; Actual = $why }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
function Finish {
    $results | Format-Table -AutoSize -Wrap | Out-String -Width 260
    "PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)  NOT RUN: $(@($results | Where-Object Result -eq 'NOT RUN').Count)"
}
$utf8 = New-Object Text.UTF8Encoding $false
$sleepJs = 'await new Promise(r=>setTimeout(r,MS))'
function Wait-Js([int]$ms) { return $sleepJs.Replace('MS', "$ms") }
# Waits (up to 15 s) for the release dialog: a check can take seconds (NOTEPADMD_UPDATE_DELAY_MS stays set for that session).
function Wait-Dialog { return "for (let i = 0; i < 150 && document.getElementById('save-ask').classList.contains('hidden'); i++) await new Promise(r=>setTimeout(r,100))" }

$haveFixtures = (Test-Path $FixtureA) -and (Test-Path $FixtureB)
$rel = "$sp\upd-release"; $appDir = "$sp\upd-app"; $app = "$appDir\notepad.md.exe"
foreach ($d in $rel, $appDir) { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $d | Out-Null }
$releaseUrl = 'file:///' + ("$rel\release.json").Replace('\', '/')
$log = "$rel\release.json.requests.log"
function Requests([string]$what = 'metadata') { if (Test-Path $log) { @(Get-Content $log | Where-Object { $_ -like "* $what" }).Count } else { 0 } }
function FileUrl([string]$name) { 'file:///' + ("$rel\$name").Replace('\', '/') }
function Sha([string]$p) { (Get-FileHash $p -Algorithm SHA256).Hash.ToLower() }

$notes = "## What's new`n`n" + ((1..60 | ForEach-Object { "- Change number $_ in this release" }) -join "`n") + "`n`nEND-OF-NOTES"
# A release reply. $asset = $null for none; $extra adds or overrides top-level fields.
function Write-Release([string]$tag, $asset, [hashtable]$extra = @{}) {
    $o = [ordered]@{ tag_name = $tag; name = $tag; draft = $false; prerelease = $false; html_url = 'https://github.com/mccabedd/notepad.md/releases/tag/' + $tag; body = $notes; assets = @() }
    if ($asset) { $o.assets = @($asset) }
    foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }
    [IO.File]::WriteAllText("$rel\release.json", ($o | ConvertTo-Json -Depth 6), $utf8)
}
function Asset([string]$file, [string]$digest, [long]$size, [string]$name = 'notepad.md-v2.1.8-win-x64.exe') {
    $a = [ordered]@{ name = $name; state = 'uploaded'; browser_download_url = (FileUrl $file); size = $size }
    if ($digest) { $a.digest = $digest }
    return $a
}

$hiddenJs = "document.getElementById('update-banner').classList.contains('hidden')"
$dialogJs = "!document.getElementById('save-ask').classList.contains('hidden')"
$bannerText = 'An update is available. Click here to download and restart.'

if (-not $haveFixtures) {
    foreach ($id in 'U01', 'U03', 'U04', 'U05', 'U06', 'U07', 'U09', 'U10', 'U11', 'U12', 'U14') { N "$id (needs test builds A and B)" "missing $FixtureA or $FixtureB" }
} else {
    Copy-Item $FixtureA $app -Force
    $hashA = Sha $app
    Copy-Item $FixtureB "$rel\new.exe" -Force
    $hashB = Sha "$rel\new.exe"; $sizeB = (Get-Item "$rel\new.exe").Length
    $good = Asset 'new.exe' "sha256:$hashB" $sizeB
    $env:NOTEPADMD_UPDATE_URL = $releaseUrl
    function Intact([string]$label) {
        $alive = -not $script:proc.HasExited
        $same = (Sha $app) -eq $hashA
        $left = @(Get-ChildItem $appDir -Force | Where-Object { $_.Name -ne 'notepad.md.exe' } | ForEach-Object Name) -join ','
        return @{ ok = ($alive -and $same -and -not $left); text = "running=$alive exeUnchanged=$same leftovers=[$left]" }
    }

    # ---------- U01: one check per launch, a few seconds after the window is usable ----------
    Write-Release 'v2.1.7' $good
    Start-App $app $null
    $r0 = "$(Requests)|$(J 'return updateState.requests')"
    Start-Sleep -Milliseconds 6000
    $r = J "return JSON.stringify([updateState.requests, $hiddenJs, updateState.lastDoneWall !== null, !!updateState.timer, updateState.info && updateState.info.newer])"
    T 'U01 Launch: no request during start-up, then exactly one (equal version: no banner)' "atStart=$r0 after6s=$r log=$(Requests)" ($r0 -eq '0|0' -and $r -eq '[1,true,true,true,false]' -and (Requests) -eq 1)

    # ---------- U03: legacy update fields in the session are ignored and dropped ----------
    $legacy = "{ lastUpdateCheck: Date.now() + 30*86400000, updateLatest: '2.1.8', updateDismissed: '2.1.8', updateFailedAt: Date.now() + 86400000 }"
    J "const s = JSON.parse(buildSession()); Object.assign(s.ui.settings, $legacy); await invoke('cmd_session_save', { json: JSON.stringify(s) }); return 1" | Out-Null
    Start-Sleep -Milliseconds 400
    Stop-App
    $seeded = (Get-Content "$sp\appdata\session.json" -Raw) -match 'updateDismissed'
    # ---------- U01: a newer release; the app is usable while the reply is pending ----------
    Write-Release 'v2.1.8' $good
    $env:NOTEPADMD_UPDATE_DELAY_MS = '4000'
    Start-App $app $null -KeepSession
    Remove-Item Env:NOTEPADMD_UPDATE_DELAY_MS
    $r = J "return JSON.stringify([$hiddenJs, typeof settings.updateLatest, typeof settings.lastUpdateCheck, updateState.requests])"
    T 'U03 Seeded legacy fields (future time, dismissed, old answer): no banner from them at start' "seeded=$seeded $r" ($seeded -and $r -eq '[true,"undefined","undefined",0]')
    Start-Sleep -Milliseconds 5500
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = J "const d = newUntitledDoc(); addDocAndActivate(d); const ok = getActive() === d; return JSON.stringify([!!updateState.inFlight, ok, $hiddenJs])"
    $ms = $sw.ElapsedMilliseconds
    T 'U01 While the check waits for its reply the app answers and opens tabs' "$r answeredIn=${ms}ms log=$(Requests)" ($r -eq '[true,true,true]' -and $ms -lt 1500 -and (Requests) -eq 2)
    Start-Sleep -Milliseconds 4500
    $r = J "const b=document.getElementById('update-banner'); return JSON.stringify([!b.classList.contains('hidden'), document.getElementById('update-banner-open').textContent, updateState.requests])"
    T 'U01/U03 The fresh check (not the stored fields) shows the banner with the exact text' $r ($r -eq "[true,`"$bannerText`",1]")
    $r = J "const tb=document.querySelector('.tabbar-wrap').getBoundingClientRect(), b=document.getElementById('update-banner').getBoundingClientRect(), m=document.querySelector('.main-area').getBoundingClientRect(); return JSON.stringify([b.top >= tb.bottom - 1, b.bottom <= m.top + 1, Math.round(b.width) === Math.round(document.body.clientWidth)])"
    T 'U01 Banner sits below the tabs, above the workspace, full width' $r ($r -eq '[true,true,true]')
    $r = J "themeOverride='light'; applyTheme(); const l = getComputedStyle(document.getElementById('update-banner')).backgroundColor; themeOverride='dark'; applyTheme(); const d = getComputedStyle(document.getElementById('update-banner')).backgroundColor; themeOverride='light'; applyTheme(); return l + '|' + d"
    T 'Banner colours (light | dark)' $r ($r -eq 'rgb(255, 244, 206)|rgb(61, 52, 16)')
    $r = J "await saveSessionNow(); return 1"
    $sess = Get-Content "$sp\appdata\session.json" -Raw
    T 'U03 Legacy update fields are gone from the saved session' "" ($sess -notmatch 'updateDismissed|updateLatest|lastUpdateCheck|updateFailedAt')

    # ---------- U04: X dismisses this result only ----------
    $r = J "document.getElementById('update-banner-close').click(); const a = [$hiddenJs, $dialogJs]; const p = await runUpdatePoll(); a.push(p, $hiddenJs); const f = await runUpdatePoll({force:true}); a.push(f, $hiddenJs); return JSON.stringify(a)"
    T 'U04 X hides it without a dialog; not asked again before due; the next check shows it again' $r ($r -eq '[true,false,"not-due",true,"newer",false]')
    J "await saveSessionNow(); return 1" | Out-Null
    T 'U04 Nothing about the dismissal is saved' "" ((Get-Content "$sp\appdata\session.json" -Raw) -notmatch 'updateDismissed|updateLatest|lastUpdateCheck|updateFailedAt')

    # ---------- U05: 24 hours from the latest check; sleep; clock set back; failures ----------
    $clock = "let W = Date.now(), M = performance.now(); updateClock.wall = () => W; updateClock.mono = () => M; updateState.lastDoneWall = W; updateState.lastDoneMono = M; const H = 3600000, out = []; const n0 = updateState.requests;"
    $r = J "$clock
      W += 24*H - 60000; M += 24*H - 60000; out.push(await runUpdatePoll());
      W += 60000; M += 60000; out.push(await runUpdatePoll()); out.push(await runUpdatePoll());
      W -= 72*H; M += 24*H; out.push(await runUpdatePoll()); out.push(await runUpdatePoll());
      W += 96*H; out.push(await runUpdatePoll()); out.push(await runUpdatePoll());
      out.push(updateState.requests - n0, Math.round(updateDueIn()/H));
      return JSON.stringify(out)"
    T 'U05 23:59 not due, 24:00 due once; clock set back 3 days still due by running time, once; after sleep (clock +4 days) one check, no burst' $r ($r -eq '["not-due","newer","not-due","newer","not-due","newer","not-due",3,24]')
    Move-Item "$rel\release.json" "$rel\release.off" -Force
    $r = J "$clock
      W += 24*H; M += 24*H; out.push(await runUpdatePoll(), $hiddenJs);
      W += 23*H; M += 23*H; out.push(await runUpdatePoll());
      W += H; M += H; out.push(await runUpdatePoll());
      return JSON.stringify(out)"
    Move-Item "$rel\release.off" "$rel\release.json" -Force
    T 'U05 A failed check also waits the full 24 hours (the old one-hour retry is gone)' $r ($r -eq '["failed",true,"not-due","failed"]')
    J "updateClock.wall = () => Date.now(); updateClock.mono = () => performance.now(); await runUpdatePoll({force:true}); scheduleUpdatePoll(); return 1" | Out-Null

    # ---------- U06: one request in flight; at most one dialog; only the main process schedules ----------
    $before = Requests
    $r = J "const n = updateState.requests; const all = await Promise.all([freshUpdateCheck(), runUpdatePoll({force:true}), freshUpdateCheck(), runUpdatePoll({force:true})]); return JSON.stringify([updateState.requests - n, all[1], all[0] === all[2]])"
    T 'U06 Four simultaneous callers share one request' "$r log+=$((Requests) - $before)" ($r -eq '[1,"newer",true]' -and (Requests) - $before -eq 1)
    $r = J "let shown = 0; const orig = showUpdateReleaseDialog; showUpdateReleaseDialog = (u) => { shown++; return orig(u); };
      await showAbout(); const a = checkForUpdates(); const b = openUpdateFromBanner(); const c = openUpdateFromBanner(); $(Wait-Dialog);
      const open = $dialogJs, title = document.getElementById('save-ask-title').textContent;
      document.getElementById('save-ask-no').click(); await Promise.all([a, b, c]); showUpdateReleaseDialog = orig; hideAbout();
      return JSON.stringify([shown, open, title, updateState.confirming])"
    T 'U06 About + two banner clicks at once: exactly one release dialog' $r ($r -eq '[1,true,"Update available",false]')
    $before = Requests
    $md = "$sp\upd-forward.md"; [IO.File]::WriteAllText($md, "# forwarded`n", $utf8)
    $p2 = Start-Process $app -ArgumentList "`"$md`"" -PassThru
    $p2exited = $p2.WaitForExit(10000)
    Start-Sleep -Milliseconds 6000
    $r = J "return JSON.stringify([docs.some(d => d.path && d.path.endsWith('upd-forward.md'))])"
    T 'U06 A second launch (file forwarded to the running window) starts no second check' "second exited=$p2exited $r log+=$((Requests) - $before)" ($p2exited -and $r -eq '[true]' -and (Requests) - $before -eq 0)

    # ---------- U07: failures are quiet automatically, accurate manually ----------
    Remove-Item "$rel\release.json"
    $r = J "const p = await runUpdatePoll({force:true}); return JSON.stringify([p, $hiddenJs, $dialogJs])"
    T 'U07 Release unreachable: automatic check fails quietly, banner hidden, no dialog' $r ($r -eq '["failed",true,false]')
    $r = J "await showAbout(); await checkForUpdates(); const t = aboutStatus.textContent; hideAbout(); return t + '|' + aboutStatus.classList.contains('error')"
    T 'U07 About after a failure says it could not check (never "latest")' $r ($r -like 'Could not check for updates: *|true' -and $r -notlike '*latest*')
    [IO.File]::WriteAllText("$rel\release.json", '{"message":"API rate limit exceeded", <<not json', $utf8)
    $r = J "const p = await runUpdatePoll({force:true}); await showAbout(); await checkForUpdates(); const t = aboutStatus.textContent; hideAbout(); return p + '|' + t"
    T 'U07 Malformed reply: quiet automatically; About says GitHub sent an unexpected reply' $r ($r -eq 'failed|Could not check for updates: GitHub sent an unexpected reply.')
    # U08 end to end (the full SemVer table is in the Rust unit tests)
    foreach ($c in @(@('v2.1.8-rc.1', @{}, 'prerelease version'), @('v2.1.8', @{ prerelease = $true }, 'draft or prerelease'), @('v2.1.8', @{ draft = $true }, 'draft or prerelease'), @('2.1.08', @{}, 'invalid version'))) {
        Write-Release $c[0] $good $c[1]
        $r = J "const p = await runUpdatePoll({force:true}); await showAbout(); await checkForUpdates(); const t = aboutStatus.textContent; hideAbout(); return p + '|' + $hiddenJs + '|' + t"
        T "U08 Refused: $($c[0]) $(($c[1].Keys | ForEach-Object { "$_" }) -join ',')" $r ($r -like "failed|true|*$($c[2])*" -and $r -notlike '*have the latest*')
    }
    Write-Release 'V2.1.8+build.7' $good
    $r = J "const p = await runUpdatePoll({force:true}); return p + '|' + updateState.info.latest"
    T 'U08 V prefix and build metadata accepted (2.1.8+build.7 is newer than 2.1.7)' $r ($r -eq 'newer|2.1.8+build.7')
    Write-Release 'v2.1.7+build.9' $good
    $r = J "const p = await runUpdatePoll({force:true}); return p + '|' + $hiddenJs"
    T 'U08 Equal version with other build metadata: not newer, banner cleared' $r ($r -eq 'latest|true')

    # ---------- U09: a newer release without a usable download ----------
    $assetCases = @(
        @('no checksum', (Asset 'new.exe' $null $sizeB), 'checksum'),
        @('no size', (Asset 'new.exe' "sha256:$hashB" 0), 'size'),
        @('wrong file name', (Asset 'new.exe' "sha256:$hashB" $sizeB 'notepad.md-v2.1.8-win-arm64.exe'), ''),
        @('download outside the release folder', ([ordered]@{ name = 'notepad.md-v2.1.8-win-x64.exe'; browser_download_url = 'https://example.com/notepad.md-v2.1.8-win-x64.exe'; size = $sizeB; digest = "sha256:$hashB" }), '')
    )
    foreach ($c in $assetCases) {
        Write-Release 'v2.1.8' $c[1]
        $r = J "const p = await runUpdatePoll({force:true}); await showAbout(); await checkForUpdates(); const t = aboutStatus.textContent; hideAbout(); return p + '|' + $hiddenJs + '|' + t"
        T "U09 Newer release, $($c[0]): no banner, About explains and links the release page" $r ($r -like 'unusable|true|Version 2.1.8 is available, but it can*t be installed automatically: *' -and $r -like "*$($c[2])*" -and $r -like '*https://github.com/mccabedd/notepad.md/releases/tag/v2.1.8')
    }
    Write-Release 'v2.1.8' $null
    $r = J "const p = await runUpdatePoll({force:true}); return p + '|' + $hiddenJs"
    T 'U09 Newer release with no assets at all: no banner' $r ($r -eq 'unusable|true')

    # ---------- U10: notes are inert text; Later; a stale banner; a release that changes ----------
    $evil = '<img src=x onerror="window.__pwned=1"><script>window.__pwned=2</script>[click](javascript:window.__pwned=3)'
    Write-Release 'v2.1.8' $good @{ body = $evil + "`n" + $notes }
    $r = J "await runUpdatePoll({force:true}); document.getElementById('update-banner-open').click(); $(Wait-Dialog);
      const n = document.getElementById('save-ask-notes'); const out = [$dialogJs, document.getElementById('save-ask-text').textContent, n.textContent.includes('<img src=x'), n.textContent.includes('END-OF-NOTES'), n.querySelectorAll('*').length, n.scrollHeight > n.clientHeight, [...document.querySelectorAll('#save-ask .modal-foot button')].map(b=>b.textContent).join(',')];
      n.querySelector('a') && n.querySelector('a').click(); $(Wait-Js 300); out.push(String(window.__pwned));
      document.getElementById('save-ask-no').click(); $(Wait-Js 300); out.push($dialogJs, !$hiddenJs); return JSON.stringify(out)"
    T 'U10 Banner click: dialog with versions, full notes as inert scrollable text, Update now / Later; Later keeps the banner' "$r running=$(-not $script:proc.HasExited)" ($r -eq '[true,"Version 2.1.8 is available (you have 2.1.7).",true,true,0,true,"Update now,Later","undefined",false,true]')
    Write-Release 'v2.1.7' $good
    $r = J "document.getElementById('update-banner-open').click(); $(Wait-Dialog); const out = [$dialogJs, document.getElementById('save-ask-text').textContent]; document.querySelector('#save-ask .modal-foot button').click(); $(Wait-Js 300); out.push($hiddenJs); return JSON.stringify(out)"
    T 'U10 Stale banner (release is now equal): click rechecks, says latest, banner goes' $r ($r -eq '[true,"You have the latest version (v2.1.7).",true]')
    Write-Release 'v2.1.8' $good
    $b2 = [IO.File]::ReadAllBytes("$rel\new.exe") + [Text.Encoding]::ASCII.GetBytes('CHANGED-RELEASE')
    [IO.File]::WriteAllBytes("$rel\new2.exe", $b2)
    $first = J "window.__u = await freshUpdateCheck(); return window.__u.digest"
    Write-Release 'v2.1.8' (Asset 'new2.exe' ("sha256:" + (Sha "$rel\new2.exe")) $b2.Length)
    $r = J "try { await installConfirmedUpdate(window.__u); return 'installed?'; } catch (e) { return updateErrorText(e); }"
    $r = "$r (confirmed $first)"
    $i = Intact
    T 'U10 Release replaced between Update now and the install: refused, nothing changed' "$r $($i.text)" ($r -eq "The release changed while you were deciding. Check for updates again. (confirmed sha256:$hashB)" -and $i.ok)
    $r = J "try { await invoke('cmd_install_update', {}); return 'installed?'; } catch (e) { return String(e); }"
    T 'U10 Install without a confirmed release is refused' $r ($r -eq 'Confirm the update first.')

    # ---------- U12: bad downloads and failed swaps leave the old version running ----------
    [IO.File]::WriteAllBytes("$rel\notexe.bin", (New-Object byte[] 600000))
    $badCases = @(
        @('wrong checksum', (Asset 'new.exe' ('sha256:' + ('0' * 64)) $sizeB), 'The download failed its checksum test, so it was not installed.'),
        @('wrong size', (Asset 'new.exe' "sha256:$hashB" ($sizeB + 1)), 'The download is incomplete (size does not match the release).'),
        @('not a Windows program', (Asset 'notexe.bin' ('sha256:' + (Sha "$rel\notexe.bin")) 600000), 'The download is not a valid Windows program.')
    )
    foreach ($c in $badCases) {
        Write-Release 'v2.1.8' $c[1]
        $r = J "const u = await freshUpdateCheck(); try { await installConfirmedUpdate(u); return 'installed?'; } catch (e) { return updateErrorText(e); }"
        $i = Intact
        T "U12 Refused: $($c[0]); old version keeps running, nothing left behind" "$r $($i.text)" ($r -eq $c[2] -and $i.ok)
    }
    Stop-App
    Write-Release 'v2.1.8' $good
    $faults = @(
        @('stage', 'Could not write to *(Access is denied. (simulated)). Move notepad.md to a folder you can change*'),
        @('swap', 'Could not install the update (simulated). Your current version was kept.'),
        @('spawn', 'The new version could not start (simulated). Your current version was kept.')
    )
    foreach ($f in $faults) {
        $env:NOTEPADMD_UPDATE_FAULT = $f[0]
        Start-App $app $null
        Remove-Item Env:NOTEPADMD_UPDATE_FAULT
        $r = J "const u = await freshUpdateCheck(); try { await installConfirmedUpdate(u); return 'installed?'; } catch (e) { return updateErrorText(e); }"
        $i = Intact
        $again = J "const u = await freshUpdateCheck(); return String(u.installable)"
        T "U12 Simulated $($f[0]) failure: rolled back, old version running, can try again" "$r $($i.text) again=$again" ($r -like $f[1] -and $i.ok -and $again -eq 'true')
        Stop-App
    }
    # A real read-only program folder: this user may not create, rename or delete anything in the suite's own app folder.
    $me = '*' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    try {
        icacls $appDir /deny "${me}:(WD,AD,DC)" | Out-Null
        $denied = $false
        try { [IO.File]::WriteAllText("$appDir\probe.txt", 'x') } catch { $denied = $true }
        Start-App $app $null
        $r = J "const u = await freshUpdateCheck(); try { await installConfirmedUpdate(u); return 'installed?'; } catch (e) { return updateErrorText(e); }"
        $i = Intact
        Stop-App
    } finally { icacls $appDir /remove:d $me | Out-Null }
    $back = $false
    try { [IO.File]::WriteAllText("$appDir\probe.txt", 'x'); Remove-Item "$appDir\probe.txt"; $back = $true } catch {}
    T 'U12 Real read-only program folder: refused with the reason, old version running, nothing left behind' "denied=$denied $r $($i.text) writableAgain=$back" ($denied -and $r -like 'Could not write to *Access is denied*Move notepad.md to a folder you can change*' -and $r -notlike '*simulated*' -and $i.ok -and $back)

    # ---------- U14: closing while a check is pending; a cancelled close; manual retry ----------
    $env:NOTEPADMD_UPDATE_DELAY_MS = '2500'
    Start-App $app $null
    Remove-Item Env:NOTEPADMD_UPDATE_DELAY_MS
    Start-Sleep -Milliseconds 5000 # the start-up check is now in flight
    $r = J "const pending = !!updateState.inFlight; const p = runUpdatePoll(); stopUpdatePolling(); const res = await p; $(Wait-Js 3000); return JSON.stringify([pending, res, $hiddenJs, updateState.timer, updateState.closing])"
    T 'U14 Window closing while a check is pending: the late answer is ignored, no timer left' $r ($r -eq '[true,"skipped",true,0,true]')
    $r = J "resumeUpdatePolling(); return JSON.stringify([updateState.closing, !!updateState.timer])"
    T 'U14 Close abandoned after it began: checks resume' $r ($r -eq '[false,true]')
    $r = J "settings.restoreSession = false; const d = getActive(); d.dirty = true; const p = handleCloseRequested(); $(Wait-Js 800); const asked = $dialogJs; document.getElementById('save-ask-cancel').click(); await p; d.dirty = false; settings.restoreSession = true; return JSON.stringify([asked, updateState.closing, !!updateState.timer])"
    T 'U14 Close cancelled at the save prompt: the schedule keeps running' "$r running=$(-not $script:proc.HasExited)" ($r -eq '[true,false,true]' -and -not $script:proc.HasExited)
    $r = J "await showAbout(); const p = checkForUpdates(); $(Wait-Dialog); const t = [$dialogJs, document.getElementById('save-ask-title').textContent]; document.getElementById('save-ask-no').click(); await p; hideAbout(); t.push(aboutStatus.textContent); return JSON.stringify(t)"
    T 'U14 Manual check afterwards works' $r ($r -eq '[true,"Update available","Update postponed. Version 2.1.8 is available."]')
    Stop-App

    # ---------- U11: the real install, A -> B, with a saved and an unsaved tab ----------
    $saved = "$sp\upd-saved.md"; [IO.File]::WriteAllText($saved, "# Saved before the update`n", $utf8)
    Write-Release 'v2.1.8' $good
    Start-App $app $saved
    Start-Sleep -Milliseconds 6000
    $oldPid = $script:proc.Id
    $r = J "const d = newUntitledDoc(); d.content = 'UNSAVED-BEFORE-UPDATE'; d.dirty = true; addDocAndActivate(d); return String(!$hiddenJs)"
    J "document.getElementById('update-banner-open').click(); $(Wait-Dialog); if (!($dialogJs)) return 'no dialog'; document.getElementById('save-ask-yes').click(); return 'yes'" | Out-Null
    $gone = $script:proc.WaitForExit(30000)
    Start-Sleep -Milliseconds 3000
    $newProc = Get-Process notepad.md -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $app -and $_.Id -ne $oldPid } | Select-Object -First 1
    $leftovers = @(Get-ChildItem $appDir -Force | Where-Object { $_.Name -ne 'notepad.md.exe' } | ForEach-Object Name) -join ','
    T 'U11 Banner -> Update now: old app exits, exe is now B, new app running, nothing left behind' "banner=$r exited=$gone isB=$((Sha $app) -eq $hashB) new=$([bool]$newProc) leftovers=[$leftovers]" ($r -eq 'true' -and $gone -and (Sha $app) -eq $hashB -and $newProc -and -not $leftovers)
    if ($newProc) {
        $script:proc = $newProc
        try {
            $port = $(if ($env:NOTEPADMD_TEST_PORT) { $env:NOTEPADMD_TEST_PORT } else { 9333 })
            $page = $null
            for ($k = 0; $k -lt 40 -and -not $page; $k++) { try { $page = (Invoke-RestMethod "http://127.0.0.1:$port/json" -TimeoutSec 2) | ForEach-Object { $_ } | Where-Object { $_.type -eq 'page' } | Select-Object -First 1 } catch {}; if (-not $page) { Start-Sleep -Milliseconds 250 } }
            $script:ws = New-Object System.Net.WebSockets.ClientWebSocket
            $script:ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
            for ($k = 0; $k -lt 40 -and (Eval "typeof docs !== 'undefined' && docs.length > 0") -ne $true; $k++) { Start-Sleep -Milliseconds 250 }
            Start-Sleep -Milliseconds 6000 # B's own start-up check (release v2.1.8 = B: no banner)
            $r = J "const i = await invoke('cmd_app_info'); return JSON.stringify([i.version, docs.some(d => d.path && d.path.endsWith('upd-saved.md')), docs.some(d => !d.path && d.content === 'UNSAVED-BEFORE-UPDATE' && d.dirty), $hiddenJs, updateState.requests])"
            T 'U11 New version 2.1.8 reopened the saved and the unsaved tab; equal release: no banner' $r ($r -eq '["2.1.8",true,true,true,1]')
        } catch { T 'U11 New version reopened the tabs' "could not connect: $_" $false }
    }
    Stop-App
    Remove-Item Env:NOTEPADMD_UPDATE_URL
}

# ---------- U13: the distribution build never uses the override ----------
if (-not $Exe -or -not (Test-Path $Exe)) { N 'U13 Distribution build ignores the override' "no -Exe given" } else {
    $distDir = "$sp\upd-dist"; Remove-Item $distDir -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $distDir | Out-Null
    Copy-Item $Exe "$distDir\notepad.md.exe"; $distHash = Sha "$distDir\notepad.md.exe"
    if (-not (Test-Path "$rel\new.exe")) { Copy-Item $Exe "$rel\new.exe" }
    $h = Sha "$rel\new.exe"; $s = (Get-Item "$rel\new.exe").Length
    Write-Release 'v99.0.0' (Asset 'new.exe' "sha256:$h" $s 'notepad.md-v99.0.0-win-x64.exe')
    Remove-Item $log -ErrorAction SilentlyContinue
    $env:NOTEPADMD_UPDATE_URL = $releaseUrl
    Start-App "$distDir\notepad.md.exe" $null
    Start-Sleep -Milliseconds 6000
    $r = J "const i = await invoke('cmd_app_info'); await showAbout(); await checkForUpdates(); const t = aboutStatus.textContent; hideAbout(); let inst; try { await invoke('cmd_install_update', { confirmed: { version: '99.0.0', asset_name: 'notepad.md-v99.0.0-win-x64.exe', asset_size: $s, digest: 'sha256:$h' } }); inst = 'installed?'; } catch (e) { inst = String(e); } return JSON.stringify([i.update_fixture, $hiddenJs, t, inst])"
    $msg = 'Update checks are turned off: NOTEPADMD_UPDATE_URL is set, and only test builds use it.'
    T 'U13 Distribution build + override: no request, no banner, check reports it is off, install refused' "$r log=$(Requests) unchanged=$((Sha "$distDir\notepad.md.exe") -eq $distHash)" ($r -eq "[false,true,`"Could not check for updates: $msg`",`"$msg`"]" -and (Requests) -eq 0 -and (Sha "$distDir\notepad.md.exe") -eq $distHash)
    Stop-App
    Remove-Item Env:NOTEPADMD_UPDATE_URL
}

Finish
