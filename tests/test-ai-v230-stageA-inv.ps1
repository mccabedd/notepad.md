param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant v2.3.0, refinement Stage A, investigations INV-01 to INV-03: runtime evidence with
# synthetic values only (sentinel words and keys). Nothing is sent anywhere: the AI key is saved
# through the app's own command (no models are fetched without a fake provider, which this run
# does not start; any request fails on 127.0.0.1:9), and the translate key is never used.
#   D:  the personal dictionary (INV-01): where words are kept, normalisation, export, Reset
#   K:  the Google Cloud Translation key (INV-02): encrypted at rest, status only, removal
#   A:  AI provider keys (INV-03): encrypted at rest, bound to profile and endpoint, never shown again
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 30000))])" }
$data = "$sp\appdata"
$work = "$sp\work-ai230sAinv"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$enc = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$work\doc.md", "# Inv`r`n", $enc)
foreach ($f in "$data\ai-config.json", "$data\ai-keys", "$data\translate-key.bin") { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue }
# Synthetic values only.
$TK = 'AIzaTESTSENTINELtranslate0000000000000'
$AK = 'sk-TESTSENTINEL-inv03-0000000000000000000'
$W1 = "Zqxsentinelword"
$W2 = "Zqx" + [char]0x2019 + "s"
# Every file of the data folder (and the WebView2 profile) searched for a value, as UTF-8 and UTF-16.
function Find-Plain([string]$v) {
    $hits = @()
    $L = [Text.Encoding]::GetEncoding(28591)
    $n8 = $v; $n16 = $L.GetString([Text.Encoding]::Unicode.GetBytes($v))
    foreach ($f in Get-ChildItem $data, "$sp\wv2data" -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object Length -lt 64MB) {
        try { $s = $L.GetString([IO.File]::ReadAllBytes($f.FullName)) } catch { continue }
        if ($s.Contains($n8) -or $s.Contains($n16)) { $hits += $f.FullName.Substring($sp.Length) }
    }
    return ($hits | Select-Object -Unique) -join ', '
}
$env:NOTEPADMD_AI_FIXTURE_URL = 'http://127.0.0.1:9'
try {
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3

    # ================= D: dictionary =================
    $r = J "addUserWord('$W1'); addUserWord('$W2'); await saveSessionNow(); return JSON.stringify([...spell.userWords].filter(w => w.startsWith('zqx')))"
    T 'D01 Added words are lowercased; a curly apostrophe is stored as a straight one' $r ($r -match 'zqxsentinelword' -and $r -match "zqx's")
    $s = [IO.File]::ReadAllText("$data\session.json")
    T 'D02 The words are kept in session.json (ui.spell.userWords), in the app data folder' "$([regex]::Match($s, '"userWords":\[[^\]]{0,200}').Value)" ($s -match '"userWords":\[[^\]]*zqxsentinelword')
    $r = J "const x = exportableSettings(); const j = JSON.stringify(x); return JSON.stringify([j.includes('zqxsentinelword'), Object.keys(x).join(',')])"
    T 'D03 Settings export includes the dictionary words' $r ($r -match '^\[true,')
    $r = J "resetSettings(); await new Promise(r => setTimeout(r, 300)); await saveSessionNow(); return JSON.stringify([...spell.userWords].filter(w => w.startsWith('zqx')).length)"
    T 'D04 Reset keeps the words' $r ($r -eq '2')
    $r = J "return JSON.stringify([!!document.querySelector('[id*=dict i],[id*=userword i],[id*=user-word i]'), typeof removeUserWord])"
    T 'D05 (finding) no control or function to remove one word (reported in INV-01, not changed)' $r ($r -eq '[false,"undefined"]')
    J "spell.userWords.delete('zqxsentinelword'); spell.userWords.delete(""zqx's""); await saveSessionNow(); return 1" | Out-Null

    # ================= K: translate key =================
    $r = J "await invoke('cmd_translate_key_set', { key: '$TK' }); return JSON.stringify(await invoke('cmd_translate_key_status'))"
    T 'K01 Saving a synthetic translate key: status is a boolean only' $r ($r -eq 'true')
    T 'K02 translate-key.bin exists and the key is not in any file as plain text' "exists=$(Test-Path "$data\translate-key.bin") hits=[$(Find-Plain $TK)]" ((Test-Path "$data\translate-key.bin") -and -not (Find-Plain $TK))
    $r = J "const j = JSON.stringify(exportableSettings()); return JSON.stringify([j.includes('$TK'), document.getElementById('translate-key').value])"
    T 'K03 Not in the settings export; not left in the form field' $r ($r -eq '[false,""]')
    # Removal while the file is held open without delete sharing.
    $fs = [IO.File]::Open("$data\translate-key.bin", 'Open', 'Read', 'Read')
    $r = J "try { await invoke('cmd_translate_key_set', { key: '' }); return 'ok'; } catch (e) { return 'error ' + e; }"
    $fs.Dispose()
    $still = Test-Path "$data\translate-key.bin"
    $st = J "return JSON.stringify(await invoke('cmd_translate_key_status'))"
    T 'K04 Removal while the file cannot be deleted reports the failure (fixed in v2.3.0; was a false success); the key stays saved' "remove=$r fileStill=$still status=$st" ($r -match '^error The saved key couldn.t be removed' -and $still -and $st -eq 'true')
    $r = J "await invoke('cmd_translate_key_set', { key: '' }); return JSON.stringify(await invoke('cmd_translate_key_status'))"
    T 'K05 Removal when nothing holds the file: gone' "$r exists=$(Test-Path "$data\translate-key.bin")" ($r -eq 'false' -and -not (Test-Path "$data\translate-key.bin"))

    # ================= A: AI keys =================
    $r = J "openSettings(); showSettingsTab('ai'); await new Promise(r => setTimeout(r, 400)); const e = (id) => document.getElementById(id); e('ai-enabled').checked = true; e('ai-enabled').dispatchEvent(new Event('change')); await new Promise(r => setTimeout(r, 400)); e('ai-provider').value = 'openai'; e('ai-provider').dispatchEvent(new Event('change')); await new Promise(r => setTimeout(r, 400)); e('ai-key').value = '$AK'; e('ai-key-save').click(); await new Promise(r => setTimeout(r, 1500)); const o = [ai.view.keys.openai, e('ai-key').value, e('ai-key').type, e('ai-key').placeholder]; closeSettings(); return JSON.stringify(o)"
    T 'A01 Saving a synthetic AI key: status saved, field emptied, a password field, placeholder says hidden' $r ($r -match '^\["saved","","password","Saved \(hidden\)')
    T 'A02 ai-keys\openai.bin exists; the key is in no file as plain text' "exists=$(Test-Path "$data\ai-keys\openai.bin") hits=[$(Find-Plain $AK)]" ((Test-Path "$data\ai-keys\openai.bin") -and -not (Find-Plain $AK))
    $r = J "const v = JSON.stringify(ai.view); return JSON.stringify([v.includes('$AK'), document.documentElement.outerHTML.includes('$AK')])"
    T 'A03 The key never comes back to the page (view and DOM)' $r ($r -eq '[false,false]')
    Copy-Item "$data\ai-keys\openai.bin" "$data\ai-keys\anthropic.bin" -Force
    $r = J "openSettings(); showSettingsTab('ai'); await new Promise(r => setTimeout(r, 400)); const e = (id) => document.getElementById(id); e('ai-provider').value = 'anthropic'; e('ai-provider').dispatchEvent(new Event('change')); await new Promise(r => setTimeout(r, 600)); const o = ai.view.keys.anthropic; closeSettings(); return JSON.stringify(o)"
    T 'A04 A record copied to another profile is not used' $r ($r -ne '"saved"')
    Remove-Item "$data\ai-keys\anthropic.bin" -Force
    $r = J "openSettings(); showSettingsTab('ai'); await new Promise(r => setTimeout(r, 400)); const e = (id) => document.getElementById(id); e('ai-provider').value = 'openai'; e('ai-provider').dispatchEvent(new Event('change')); await new Promise(r => setTimeout(r, 400)); e('ai-key-clear').click(); await new Promise(r => setTimeout(r, 800)); const o = ai.view.keys.openai; closeSettings(); return JSON.stringify(o)"
    T 'A05 Remove key: gone (v2.3.0 Stage C: a key-less removal record may stay, so an old balance cannot come back)' "$r exists=$(Test-Path "$data\ai-keys\openai.bin")" ($r -eq '"none"')
}
finally {
    Stop-App
    Remove-Item Env:\NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Remove-Item "$data\translate-key.bin", "$data\ai-keys" -Recurse -Force -ErrorAction SilentlyContinue
}
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ''
Write-Host "AI v2.3.0 refinement Stage A investigations: $pass passed, $fail failed"
$out = "$sp\results"
New-Item -ItemType Directory $out -Force | Out-Null
$results | Format-Table -AutoSize -Wrap | Out-String -Width 400 | Set-Content "$out\ai-v230-stageA-inv.txt" -Encoding UTF8
if ($fail -gt 0) { exit 1 }
