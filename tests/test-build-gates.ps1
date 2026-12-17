param([string]$Release, [string]$Hooks, [string]$Ghsync, [string]$Update)
# v2.2.3: the distribution exe has none of the test-only behaviour, and the test builds still do
# (positive controls). -Release is the distribution exe; -Hooks is built with ai-fixture,test-hooks;
# -Ghsync with ghsync-fixture; -Update (optional) with update-fixture.
# Checks: the compiled-in test features the exe reports; the Vault fault hooks with
# NOTEPADMD_TEST_HOOKS set (Save to Vault write failure, search delay, remove failure and a destructive
# swap); and whether the fixture variable names are in the exe at all. That the accepted faults
# take effect in the hooks build is shown by the Vault suites run on it (their SIMULATED checks).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e; } })()" }

$dir = "$sp\gates"
Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $dir | Out-Null
[IO.File]::WriteAllText("$dir\doc.md", "gate check`n")
$FAULTS = @('save_write_fail', 'search-delay=500', 'remove-fail-after=0', 'open-swap')
$try = "const out = []; for (const f of $(ConvertTo-Json -Compress $FAULTS)) { out.push(await invoke('cmd_vault_test_faults', { faults: f }).then(() => 'accepted', e => String(e))); } await invoke('cmd_vault_test_faults', { faults: '' }).catch(() => 0); return JSON.stringify(out)"

function Exe-Strings([string]$exe) {
    $t = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe))
    $h = [ordered]@{}
    foreach ($n in 'NOTEPADMD_TEST_HOOKS', 'NOTEPADMD_AI_FIXTURE_URL', 'NOTEPADMD_AI_EXPORT_PATH', 'NOTEPADMD_GHSYNC_FIXTURE', 'NOTEPADMD_UPDATE_FAULT', 'NOTEPADMD_UPDATE_DELAY_MS') { $h[$n] = $t.Contains($n) }
    $h
}

$env:NOTEPADMD_TEST_HOOKS = '1'
try {
    # ---------- distribution exe ----------
    Start-App $Release "$dir\doc.md"
    Start-Sleep -Seconds 3
    $r = J "const i = await invoke('cmd_app_info'); return JSON.stringify([i.version, i.testFeatures || i.test_features, i.updateFixture ?? i.update_fixture])"
    T "Release: version $AppVersion (tauri.conf.json) and no test features compiled in" $r ($r -eq "[`"$AppVersion`",[],false]")
    $r = J $try
    T 'Release with NOTEPADMD_TEST_HOOKS=1: save, search, remove and destructive faults are all refused' $r ($r -eq '["Test hooks are off.","Test hooks are off.","Test hooks are off.","Test hooks are off."]')
    Stop-App
    $s = Exe-Strings $Release
    T 'Release exe: no fixture or fault variable names in the binary' (($s.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') (-not ($s.Values -contains $true))
    # Dependency panic locations once carried the build PC's Cargo registry path, user name included
    # (found in the v2.4.3 full run; build.ps1 now maps the Cargo home to "cargo-home").
    $bin = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($Release))
    $users = @([regex]::Matches($bin, '[A-Za-z]:[\\/]Users[\\/][^\\/\x00]{1,64}[\\/]') | ForEach-Object { $_.Value -replace '(?<=Users[\\/])[^\\/]+', '<name>' } | Sort-Object -Unique)
    T 'Release exe: no build-machine user folder (X:\Users\<name>\...) in the binary' "$($users.Count) distinct: $($users -join ' ')" ($users.Count -eq 0)

    # ---------- hooks build (positive control) ----------
    Start-App $Hooks "$dir\doc.md"
    Start-Sleep -Seconds 3
    $r = J "const i = await invoke('cmd_app_info'); return JSON.stringify([i.version, i.testFeatures || i.test_features])"
    T "Hooks build: version $AppVersion, reports ai-fixture and test-hooks" $r ($r -eq "[`"$AppVersion`",[`"ai-fixture`",`"test-hooks`"]]")
    $r = J $try
    T 'Hooks build with NOTEPADMD_TEST_HOOKS=1: the same faults are accepted (positive control)' $r ($r -eq '["accepted","accepted","accepted","accepted"]')
    Stop-App
    $s = Exe-Strings $Hooks
    T 'Hooks build exe: the hook and AI fixture variable names are present (positive control)' (($s.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') ($s['NOTEPADMD_TEST_HOOKS'] -and $s['NOTEPADMD_AI_FIXTURE_URL'] -and $s['NOTEPADMD_AI_EXPORT_PATH'] -and -not $s['NOTEPADMD_GHSYNC_FIXTURE'] -and -not $s['NOTEPADMD_UPDATE_FAULT'])

    # ---------- GitHub Sync fixture build ----------
    Remove-Item Env:NOTEPADMD_TEST_HOOKS
    Start-App $Ghsync "$dir\doc.md"
    Start-Sleep -Seconds 3
    $r = J "const i = await invoke('cmd_app_info'); return JSON.stringify(i.testFeatures || i.test_features)"
    T 'GitHub Sync fixture build: reports ghsync-fixture only' $r ($r -eq '["ghsync-fixture"]')
    Stop-App
    $s = Exe-Strings $Ghsync
    T 'GitHub Sync fixture exe: NOTEPADMD_GHSYNC_FIXTURE present; hook and AI fixture names absent' (($s.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') ($s['NOTEPADMD_GHSYNC_FIXTURE'] -and -not $s['NOTEPADMD_TEST_HOOKS'] -and -not $s['NOTEPADMD_AI_FIXTURE_URL'])

    # ---------- update fixture build (optional) ----------
    if ($Update) {
        Start-App $Update "$dir\doc.md"
        Start-Sleep -Seconds 3
        $r = J "const i = await invoke('cmd_app_info'); return JSON.stringify([i.testFeatures || i.test_features, i.updateFixture ?? i.update_fixture])"
        T 'Update fixture build: reports update-fixture (positive control)' $r ($r -eq '[["update-fixture"],true]')
        Stop-App
        $s = Exe-Strings $Update
        T 'Update fixture exe: NOTEPADMD_UPDATE_FAULT present (positive control)' (($s.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') ($s['NOTEPADMD_UPDATE_FAULT'])
    }
} finally {
    try { Stop-App } catch {}
    Remove-Item Env:NOTEPADMD_TEST_HOOKS -ErrorAction SilentlyContinue
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = ($results | Where-Object Result -eq 'PASS').Count; $f = ($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
