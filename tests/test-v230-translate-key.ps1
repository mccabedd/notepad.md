param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# notepad.md v2.3.0: the Google Cloud Translation key (translate-key.bin), after the fix for
# removal that could report success while the key stayed saved, and for saving in place.
# Synthetic keys and a disposable data folder only. No translation is requested, so nothing is
# sent to Google. Failures are simulated by holding the key file open without delete sharing.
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
$kf = "$data\translate-key.bin"
$work = "$sp\work-v230tk"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
[IO.File]::WriteAllText("$work\doc.md", "# Key`r`n", (New-Object Text.UTF8Encoding($false)))
Remove-Item $kf -Force -ErrorAction SilentlyContinue
$K1 = 'AIzaTESTSENTINELfirst00000000000000000'
$K2 = 'AIzaTESTSENTINELsecond0000000000000000'
$K3 = 'AIzaTESTSENTINELthird00000000000000000'
$SAVEFAIL = "The key couldn't be saved. Any key saved before is unchanged."
$REMOVEFAIL = "The saved key couldn't be removed, so it is still saved and will still be used. Another program may be using the file; try again."
function Find-Plain([string]$v) {
    $hits = @()
    $L = [Text.Encoding]::GetEncoding(28591)
    $n16 = $L.GetString([Text.Encoding]::Unicode.GetBytes($v))
    foreach ($f in Get-ChildItem $data, "$sp\wv2data" -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object Length -lt 64MB) {
        try { $s = $L.GetString([IO.File]::ReadAllBytes($f.FullName)) } catch { continue }
        if ($s.Contains($v) -or $s.Contains($n16)) { $hits += $f.FullName.Substring($sp.Length) }
    }
    return ($hits | Select-Object -Unique) -join ', '
}
function Leftovers { return (@(Get-ChildItem $data -Force -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.translate-key.bin*' }) | ForEach-Object Name) -join ',' }
function Hash { if (Test-Path $kf) { (Get-FileHash $kf -Algorithm SHA256).Hash } else { 'absent' } }
# The Settings view after an action, as JSON: [status text, Remove enabled, backend status, field value].
$VIEW = "showSettingsTab('general'); await new Promise(r => setTimeout(r, 300)); const v = [document.getElementById('translate-key-status').textContent, !document.getElementById('translate-key-remove').disabled, await invoke('cmd_translate_key_status'), document.getElementById('translate-key').value]; return JSON.stringify(v)"
function Ui-Save([string]$k) { return J "openSettings(); showSettingsTab('general'); await new Promise(r => setTimeout(r, 200)); document.getElementById('translate-key').value = '$k'; document.getElementById('translate-key-save').click(); await new Promise(r => setTimeout(r, 800)); $VIEW" }
function Ui-Remove { return J "openSettings(); showSettingsTab('general'); await new Promise(r => setTimeout(r, 200)); document.getElementById('translate-key-remove').click(); await new Promise(r => setTimeout(r, 800)); $VIEW" }
function Hold { return [IO.File]::Open($kf, 'Open', 'Read', 'Read') }
function Q([string]$s) { return $s.Replace('"', '\"') }
try {
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 2

    $r = Ui-Save $K1
    T 'TK01 Save a key in Settings: stored, recognised, field emptied, Remove enabled' "$r exists=$(Test-Path $kf)" ($r -eq '["A key is saved.",true,true,""]' -and (Test-Path $kf))
    $h1 = Hash
    $r = Ui-Save $K2
    $h2 = Hash
    T 'TK02 Save a different key: replaces the previous record, no temporary or backup file left' "$r changed=$($h1 -ne $h2) leftovers=[$(Leftovers)]" ($r -eq '["A key is saved.",true,true,""]' -and $h1 -ne $h2 -and -not (Leftovers))

    $fs = Hold
    $r = Ui-Save $K3
    $fs.Dispose()
    $h3 = Hash
    T 'TK03 Saving fails (key file in use): says so, previous record byte for byte unchanged, still shown as saved, no temporary file' "$r unchanged=$($h3 -eq $h2) leftovers=[$(Leftovers)]" ($r -eq ('["' + (Q $SAVEFAIL) + '",true,true,"' + $K3 + '"]') -and $h3 -eq $h2 -and -not (Leftovers))
    J "document.getElementById('translate-key').value = ''; return 1" | Out-Null

    $fs = Hold
    $r = Ui-Remove
    $fs.Dispose()
    T 'TK04 Removal fails (key file in use): reports the failure, never success; key still saved and shown as saved' "$r unchanged=$((Hash) -eq $h2)" ($r -eq ('["' + (Q $REMOVEFAIL) + '",true,true,""]') -and (Hash) -eq $h2)

    $r = Ui-Remove
    T 'TK05 Remove: key gone, status says none, Remove disabled' "$r exists=$(Test-Path $kf)" ($r -eq '["No key saved yet.",false,false,""]' -and -not (Test-Path $kf))
    $r = J "try { await invoke('cmd_translate_key_set', { key: '' }); return JSON.stringify(['ok', await invoke('cmd_translate_key_status')]); } catch (e) { return 'error ' + e; }"
    T 'TK06 Removing when no key is saved: succeeds quietly, still none' $r ($r -eq '["ok",false]')

    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 2
    $r = J "openSettings(); $VIEW"
    T 'TK07 After restart following removal: still no key' "$r exists=$(Test-Path $kf)" ($r -eq '["No key saved yet.",false,false,""]' -and -not (Test-Path $kf))

    $null = Ui-Save $K1
    $r2 = Ui-Save $K2
    $h5 = Hash
    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 2
    $r = J "openSettings(); $VIEW"
    T 'TK08 After restart following a replacement: the replacement record is the one kept and recognised' "$r2 / $r same=$((Hash) -eq $h5)" ($r -eq '["A key is saved.",true,true,""]' -and (Hash) -eq $h5)

    $r = J "return JSON.stringify([document.documentElement.outerHTML.includes('AIzaTESTSENTINEL'), JSON.stringify(settings).includes('AIzaTESTSENTINEL'), JSON.stringify(exportableSettings()).includes('AIzaTESTSENTINEL')])"
    $hits = @($K1, $K2, $K3 | ForEach-Object { Find-Plain $_ } | Where-Object { $_ }) -join '; '
    T 'TK09 No key in the page, settings, export, error messages, or any file of the data folder or WebView2 profile (UTF-8 and UTF-16)' "$r files=[$hits]" ($r -eq '[false,false,false]' -and -not $hits -and -not $SAVEFAIL.Contains('AIza') -and -not $REMOVEFAIL.Contains('AIza'))
    J "await invoke('cmd_translate_key_set', { key: '' }); return 1" | Out-Null
}
finally {
    Stop-App
    Remove-Item $kf -Force -ErrorAction SilentlyContinue
}
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ''
Write-Host "v2.3.0 translate key: $pass passed, $fail failed"
$out = "$sp\results"
New-Item -ItemType Directory $out -Force | Out-Null
$results | Format-Table -AutoSize -Wrap | Out-String -Width 400 | Set-Content "$out\v230-translate-key.txt" -Encoding UTF8
if ($fail -gt 0) { exit 1 }
