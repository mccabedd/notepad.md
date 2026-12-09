param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe", [string[]]$Only, [int]$TimeoutMinutes = 12, [switch]$Interactive)
# Runs every app-level suite against a copy of the exe in the test folder.
# Each suite runs in its own PowerShell process with a time limit, and its full output is saved to
# <test folder>\results\<suite>.txt as soon as it finishes, so a hung suite can't lose the others' results.
# Rust unit tests run separately:  cd src-tauri; cargo test
$sp = . "$PSScriptRoot\testdir.ps1"
New-Item -ItemType Directory -Force "$sp\bin", "$sp\results" | Out-Null
Copy-Item $Exe "$sp\bin\notepad.md.exe" -Force   # some suites need this exact file name
$exeCopy = "$sp\bin\notepad.md.exe"
$suites = 'test-pack3','test-pack4','test-pack4b', 'test-pack4c','test-hardening','test-security','test-polish','test-v109','test-v110','test-bookmarks','test-validation','test-validation2','test-rebrand','test-sync','test-v141','test-v142','test-spelllogs','test-memory','test-v202','test-findtabs','test-popout','test-v208','test-v210','test-v211','test-loglayouts','test-logcolumns','test-updatebanner','test-help','test-props', 'test-props-search','test-v219','test-v222','test-vault','test-vaultsafety','test-vaultui','test-vaultopen','test-layoutsecurity','test-multiwindow','test-navresize','test-round15','test-round14','test-round13','test-all','test-features','test-round3','test-round4','test-round5','test-round6','test-round7','test-round9','test-round11'
# These press real keys or move the real mouse: only run them when nobody is using the PC (and the screen isn't locked).
if ($Interactive) { $suites += 'test-round8', 'test-round10', 'test-round12', 'test-layout' }
if ($Only) { $suites = @($suites) + @('test-round8', 'test-round10', 'test-round12', 'test-layout') | Where-Object { $Only -contains $_ } | Select-Object -Unique }
$summary = "$sp\results\summary.txt"
"Run started $(Get-Date -Format s) with $Exe" | Set-Content $summary
$script:notPassed = @()
$script:partial = @()
foreach ($t in $suites) {
    $log = "$sp\results\$t.txt"
    Remove-Item $log -ErrorAction SilentlyContinue   # never read an old run's log as this run's result
    $p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', "& '$PSScriptRoot\$t.ps1' -Exe '$exeCopy' *>&1 | Out-String -Width 250 | Set-Content -Encoding UTF8 '$log'" -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit($TimeoutMinutes * 60000)) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        "TIMED OUT after $TimeoutMinutes minutes" | Add-Content $log
    }
    # Never leave a test copy of the app (or its dialogs) behind for the next suite.
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $pp = $_.Path; $pp -and $pp.StartsWith($sp) -and $_.ProcessName -match '^(notepad-md|notepad.md|np[0-9]+)$' } | Stop-Process -Force -ErrorAction SilentlyContinue
    $out = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
    $sum = ($out -split "`n" | Where-Object { $_ -match 'PASS: \d+|TIMED OUT' } | Select-Object -Last 1)
    # A suite only counts as passed when it printed its "PASS: n  FAIL: 0" line. A crash, an empty
    # log or a missing script (no summary line) is reported as NOT PASSED, never as a quiet blank.
    $verdict = if (-not (Test-Path "$PSScriptRoot\$t.ps1")) { 'NOT PASSED (no such suite)' }
        elseif ($sum -match 'TIMED OUT') { 'NOT PASSED (timed out)' }
        elseif (-not $sum) { 'NOT PASSED (no summary line: crashed or empty output)' }
        elseif ($sum -match 'FAIL: [1-9]' -or $out -match '\sFAIL\s') { 'FAILED' }
        # A PowerShell error inside a suite (for example a check whose arguments failed to bind) can skip
        # that check without any FAIL line, so the suite would look fully passed. Never count that as a pass.
        elseif ($out -match 'FullyQualifiedErrorId') { "NOT PASSED ($(([regex]::Matches($out, 'FullyQualifiedErrorId')).Count) PowerShell error(s) in the log: a check may not have run)" }
        else { 'passed' }
    # Checks a suite could not run (for example the update test builds are missing) are named, never hidden.
    if ($verdict -ne 'passed') { $script:notPassed += , $t }
    elseif ($sum -match 'NOT RUN: ([1-9]\d*)') { $verdict = "passed, $($Matches[1]) check(s) NOT RUN"; $script:partial += , $t }
    $lines = @("== $t  $($sum -replace '\s+$','')  [$verdict]") + @($out -split "`n" | Where-Object { $_ -match '\sFAIL\s' } | ForEach-Object { "   " + $_.Trim().Substring(0, [Math]::Min(220, $_.Trim().Length)) })
    $lines | Add-Content $summary
    $lines
}
# Say plainly what was not covered, so a short run is never mistaken for a full one.
$tail = @()
if (-not $Interactive -and -not $Only) { $tail += "NOT RUN (interactive: real keyboard/mouse; use -Interactive on an idle, unlocked PC): test-round8, test-round10, test-round12, test-layout" }
if ($script:partial.Count) { $tail += "SOME CHECKS NOT RUN in: " + ($script:partial -join ', ') + " (see their logs)" }
$tail += $(if ($script:notPassed.Count) { "OVERALL: NOT PASSED - " + ($script:notPassed -join ', ') } else { "OVERALL: all $(@($suites).Count) suites run passed" })
$tail | Add-Content $summary
$tail
