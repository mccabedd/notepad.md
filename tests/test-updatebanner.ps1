param([string]$Exe)
# Pack #1: automatic update checks and the yellow "An update is available" banner.
# Every check reads a local release file (NOTEPADMD_UPDATE_URL, file:/// only): nothing reaches GitHub,
# and nothing is installed (the one "Update now" below gets a download that fails its checksum).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" })
}
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }

$rel = "$sp\update-banner"; Remove-Item $rel -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $rel | Out-Null
$exeUrl = 'file:///' + ("$rel\new.exe").Replace('\', '/')
Copy-Item $Exe "$rel\new.exe"   # a valid program whose checksum will not match the release's
$longNotes = "## What's new`n`n" + ((1..60 | ForEach-Object { "- Change number $_ in this release" }) -join "`n") + "`n`nEND-OF-NOTES"
function Write-Release([string]$tag) {
    $o = @{ tag_name = $tag; html_url = 'https://github.com/mccabedd/notepad.md/releases/tag/' + $tag; body = $longNotes
        assets = @(@{ name = 'notepad.md-' + $tag + '-win-x64.exe'; browser_download_url = $exeUrl; size = (Get-Item "$rel\new.exe").Length; digest = 'sha256:' + ('0' * 64) }) }
    [IO.File]::WriteAllText("$rel\release.json", ($o | ConvertTo-Json -Depth 5))
}
$bannerState = "const b=document.getElementById('update-banner'); return JSON.stringify([!b.classList.contains('hidden'), document.getElementById('update-banner-open').textContent])"
$hidden = "document.getElementById('update-banner').classList.contains('hidden')"
$env:NOTEPADMD_UPDATE_URL = 'file:///' + ("$rel\release.json").Replace('\', '/')

# ---------- 1, 14: latest version installed; start-up is not held up ----------
Write-Release "v$AppVersion"
$sw = [Diagnostics.Stopwatch]::StartNew()
Start-App $Exe $null
$startMs = $sw.ElapsedMilliseconds
$r = J "return String(settings.lastUpdateCheck) + '|' + !!updateState.inFlight"
T 'Start-up finishes before the first automatic check (it runs a few seconds later)' "$r startMs=$startMs" ($r -eq '0|false')
Start-Sleep -Milliseconds 6000
$r = J "return JSON.stringify([$hidden, settings.lastUpdateCheck > 0, settings.updateLatest])"
T 'Latest version installed: automatic check ran, no banner' $r ($r -eq '[true,true,""]')

# ---------- 2: a newer version ----------
Write-Release 'v99.0.0'
$r = J "const p = await runUpdatePoll(); return p"
T 'A check within 24 h of the last one does not ask again' $r ($r -eq 'not-due')
$r = J "settings.lastUpdateCheck = Date.now() - 25*3600*1000; const p = await runUpdatePoll(); return p + '|' + settings.updateLatest"
T 'After 24 h the check runs again and finds v99.0.0' $r ($r -eq 'newer|99.0.0')
$r = J $bannerState
T 'Banner appears with the exact text' $r ($r -eq '[true,"An update is available. Click here to download and restart."]')
$r = J "const tb=document.querySelector('.tabbar-wrap').getBoundingClientRect(), b=document.getElementById('update-banner').getBoundingClientRect(), m=document.querySelector('.main-area').getBoundingClientRect(); return JSON.stringify([b.top >= tb.bottom - 1, b.bottom <= m.top + 1, Math.round(b.width) === Math.round(document.body.clientWidth)])"
T 'Banner sits below the tabs, above the workspace, full width' $r ($r -eq '[true,true,true]')
$r = J "themeOverride='light'; applyTheme(); return getComputedStyle(document.getElementById('update-banner')).backgroundColor"
T 'Banner is yellow (light theme)' $r ($r -eq 'rgb(255, 244, 206)')

# ---------- 3, 4: close with X; the next check brings it back ----------
$r = J "document.getElementById('update-banner-close').click(); return JSON.stringify([$hidden, document.getElementById('save-ask').classList.contains('hidden')])"
T 'X hides the banner without opening the dialog' $r ($r -eq '[true,true]')
$r = J "const p = await runUpdatePoll(); return p + '|' + $hidden"
T 'Same polling cycle: the closed banner stays closed' $r ($r -eq 'not-due|true')
$r = J "settings.lastUpdateCheck = Date.now() - 25*3600*1000; const p = await runUpdatePoll(); return p + '|' + $hidden"
T 'Next 24-hour check still finds the update: the banner returns' $r ($r -eq 'newer|false')

# ---------- 5, 6, 7, 8: offline, malformed answers, no alerts, no tight retries ----------
Remove-Item "$rel\release.json"
$r = J "const p = await runUpdatePoll({force:true}); return JSON.stringify([p, document.getElementById('save-ask').classList.contains('hidden'), document.querySelectorAll('.toast:not(.hidden)').length])"
T 'Offline (no release reachable): check fails quietly, no dialog' $r ($r -eq '["failed",true,0]')
[IO.File]::WriteAllText("$rel\release.json", '{"message":"API rate limit exceeded", <<not json')
$r = J "const p = await runUpdatePoll({force:true}); return JSON.stringify([p, document.getElementById('save-ask').classList.contains('hidden')])"
T 'Malformed / rate-limit style answer: no crash, no dialog' $r ($r -eq '["failed",true]')
$r = J "settings.lastUpdateCheck = Date.now() - 25*3600*1000; const a = await runUpdatePoll(); const b = await runUpdatePoll(); return a + '|' + b"
T 'After a failure, the next hour does not ask again (no retry loop)' $r ($r -eq 'backoff|backoff')
$r = J "editor.value; return typeof docs === 'object' && docs.length > 0 && !window.__initError"
T 'Editor keeps working after failed checks' $r ($r -eq $true)

# ---------- hardening: the backoff survives a restart, ignores a clock set back, ends on a manual success ----------
$r = J "await saveSessionNow(); return String(settings.updateFailedAt > 0)"
T 'A failed automatic check is recorded in the session' $r ($r -eq 'true')
Stop-App
Start-App $Exe $null -KeepSession
Start-Sleep -Milliseconds 6000
$r = J "settings.lastUpdateCheck = Date.now() - 25*3600*1000; const p = await runUpdatePoll(); return p + '|' + (settings.updateFailedAt > 0)"
T 'Restart after a failed check: still in backoff, no immediate retry' $r ($r -eq 'backoff|true')
$r = J "settings.updateFailedAt = Date.now() + 5*3600*1000; settings.lastUpdateCheck = Date.now() - 25*3600*1000; const p = await runUpdatePoll(); return p"
T 'A failure time in the future (clock set back) is ignored: the check runs' $r ($r -eq 'failed')
Write-Release 'v99.0.0'
$r = J "settings.updateFailedAt = Date.now(); const p = checkForUpdates(); await new Promise(r=>setTimeout(r,800)); const shown = !document.getElementById('save-ask').classList.contains('hidden'); document.getElementById('save-ask-no').click(); await p; return JSON.stringify([shown, settings.updateFailedAt])"
T 'About > Check for Updates works during the backoff, and its success clears it' $r ($r -eq '[true,0]')

# ---------- 9, 10, 11: About while the banner shows; banner opens the full release dialog; Later ----------
J "settings.updateFailedAt = 0; await runUpdatePoll({force:true}); return 1" | Out-Null
$r = J "await showAbout(); const a = !document.getElementById('about').classList.contains('hidden'); const b = !$hidden; hideAbout(); return a + '|' + b"
T 'About opens while the banner is showing' $r ($r -eq 'True|True' -or $r -eq 'true|true')
J "document.getElementById('update-banner-open').click(); return 1" | Out-Null
Start-Sleep -Milliseconds 500
$r = J "const box=document.getElementById('save-ask'); return JSON.stringify([!box.classList.contains('hidden'), document.getElementById('save-ask-title').textContent, document.getElementById('save-ask-text').textContent, document.getElementById('save-ask-notes').textContent.includes('Change number 60') && document.getElementById('save-ask-notes').textContent.includes('END-OF-NOTES'), [...box.querySelectorAll('.modal-foot button')].map(b=>b.textContent).join(',')])"
T 'Banner click: release dialog with both versions and the complete notes' $r ($r -eq "[true,`"Update available`",`"Version 99.0.0 is available (you have $AppVersion).`",true,`"Update now,Later`"]")
$r = J "document.getElementById('save-ask-no').click(); await new Promise(r=>setTimeout(r,200)); return JSON.stringify([document.getElementById('save-ask').classList.contains('hidden'), !$hidden])"
T 'Later closes the dialog, installs nothing, the banner stays' "$r running=$(-not $script:proc.HasExited)" ($r -eq '[true,true]' -and -not $script:proc.HasExited)

# ---------- 12: Update now goes through the existing verified install (bad checksum -> refused) ----------
J "document.getElementById('update-banner-open').click(); return 1" | Out-Null
Start-Sleep -Milliseconds 500
J "document.getElementById('save-ask-yes').click(); return 1" | Out-Null
Start-Sleep -Milliseconds 3000
$r = J "const box=document.getElementById('save-ask'); const out = [!box.classList.contains('hidden'), document.getElementById('save-ask-text').textContent]; box.querySelector('.modal-foot button').click(); await new Promise(r=>setTimeout(r,200)); out.push(!$hidden); return JSON.stringify(out)"
T 'Update now: download checked by SHA-256, bad file refused, app keeps running' "$r running=$(-not $script:proc.HasExited)" ($r -eq '[true,"The download failed its checksum test, so it was not installed.",true]' -and -not $script:proc.HasExited)

# ---------- 13: a restart keeps the schedule (and the answer) ----------
$before = J "await runUpdatePoll({force:true}); await saveSessionNow(); return String(settings.lastUpdateCheck)"
Stop-App
Start-App $Exe $null -KeepSession
Start-Sleep -Milliseconds 6000
$r = J "return String(settings.lastUpdateCheck) + '|' + settings.updateLatest + '|' + !$hidden"
T 'Restart: no new check within 24 h, banner shown from the last answer' "$r before=$before" ($r -eq "$before|99.0.0|true")
J "document.getElementById('update-banner-close').click(); await saveSessionNow(); return 1" | Out-Null
Stop-App
Start-App $Exe $null -KeepSession
Start-Sleep -Milliseconds 6000
$r = J "return String(settings.lastUpdateCheck) + '|' + $hidden"
T 'Restart after X in the same cycle: banner stays closed' $r ($r -eq "$before|true")

# Settings > Reset keeps the schedule
$r = J "resetSettings(); return String(settings.lastUpdateCheck) + '|' + settings.updateLatest"
T 'Settings Reset keeps the update schedule' $r ($r -eq "$before|99.0.0")

# Dark theme colour
$r = J "themeOverride='dark'; applyTheme(); runUpdatePoll({force:true}).then(()=>0); await new Promise(r=>setTimeout(r,800)); return getComputedStyle(document.getElementById('update-banner')).backgroundColor"
T 'Banner is yellow (dark theme)' $r ($r -eq 'rgb(61, 52, 16)')
Stop-App
Remove-Item Env:NOTEPADMD_UPDATE_URL

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
