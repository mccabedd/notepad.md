param([string]$Exe)
# Real keyboard (SendInput): the Ctrl+Alt+1..4 layout shortcuts, on the digit row and the numpad.
# Needs an idle, unlocked, local desktop. Prints a "PASS: n  FAIL: m" line, as the other suites do.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
Copy-Item "$PSScriptRoot\fixtures\sample.md" "$sp\test-layout.md" -Force
Start-App $Exe "$sp\test-layout.md"
Install-KeyLog
$focused = Focus-App
T 'The app window has keyboard focus' $focused ($focused -eq $true)
"Start layout: $(Eval 'layoutMode')"
$want = [ordered]@{ 'CTRL+ALT+2' = 'preview-only'; 'CTRL+ALT+3' = 'split-ep'; 'CTRL+ALT+4' = 'split-pe'; 'CTRL+ALT+1' = 'edit-only'
    'CTRL+ALT+NUM2' = 'preview-only'; 'CTRL+ALT+NUM4' = 'split-pe'; 'CTRL+ALT+NUM1' = 'edit-only' }
foreach ($combo in $want.Keys) {
    Send-Combo $combo
    $layout = Eval 'layoutMode'; $keys = Pop-KeyLog
    T "$combo switches the layout to $($want[$combo])" "layout=$layout keys=$keys" ($layout -eq $want[$combo])
}
Stop-App
$results | Format-Table -AutoSize -Wrap | Out-String -Width 200
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
