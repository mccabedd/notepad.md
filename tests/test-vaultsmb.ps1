param([string]$Exe)
# Pack #2 (D): Vault moves and copies across providers: local NTFS <-> an SMB share, both directions,
# plus a same-share control. Set NOTEPADMD_TEST_SMB_DIR to a disposable folder path on a real share
# (UNC, e.g. \\server\share\notepadmd-smbtest); it is made and removed here, and nothing else on the
# share is touched. Without it the suite reports NOT RUN.
# REAL results use real files, real Windows share modes and real failures; SIMULATED ones use the
# app's test hooks (NOTEPADMD_TEST_HOOKS) and say so.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"

$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) {
    Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e + ' @ ' + ((e && e.stack)||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => { const box = document.getElementById('save-ask'); let t = ''; if (!box.classList.contains('hidden')) { t = ' (dialog left open: ' + document.getElementById('save-ask-text').textContent + ')'; box.querySelector('.modal-foot button').click(); } r('TIMEOUT' + t); }, 30000))])"
}
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }

# name|kind|sha256|attributes|mtime for every item below $p (sorted), so trees can be compared exactly.
function Sig([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return '<missing>' }
    $root = (Get-Item -LiteralPath $p -Force)
    $items = @($root) + @(Get-ChildItem -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue)
    $lines = foreach ($i in $items) {
        $rel = $i.FullName.Substring($root.FullName.Length)
        $a = [int]($i.Attributes -band ([IO.FileAttributes]'ReadOnly,Hidden'))
        if ($i.PSIsContainer) { "$rel|d|$a" }
        else { "$rel|f|$((Get-FileHash -LiteralPath $i.FullName -Algorithm SHA256).Hash)|$a|$($i.LastWriteTimeUtc.ToString('yyyyMMddHHmmss'))" }
    }
    return (($lines | Sort-Object) -join "`n")
}
function Stages([string]$dir) { return @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\..*\.notepadmd-(move|copy|save)-' }).Count }

$smb = $env:NOTEPADMD_TEST_SMB_DIR
if (-not $smb) {
    T 'Vault across providers: NOT RUN (set NOTEPADMD_TEST_SMB_DIR to a disposable folder on an SMB share)' 'skipped' $false
    $results | Format-Table -AutoSize -Wrap | Out-String -Width 260
    "PASS: 0  FAIL: 1"
    return
}
$local = "$sp\vsmb-local"
Remove-Item $local, $smb -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $local, $smb | Out-Null

# Facts about the environment, for the report.
$build = [Environment]::OSVersion.Version.ToString()
$fsLocal = (Get-Volume -DriveLetter ([IO.Path]::GetPathRoot($sp).Substring(0, 1)) -ErrorAction SilentlyContinue).FileSystemType
$smbInfo = try { (Get-SmbConnection -ErrorAction Stop | Where-Object { $smb -like "\\$($_.ServerName)\$($_.ShareName)*" } | Select-Object -First 1 | ForEach-Object { "dialect $($_.Dialect)" }) } catch { 'dialect: not readable without admin (Get-SmbConnection: access denied)' }
Write-Host "Windows $build; local $sp ($fsLocal); share $smb ($smbInfo)"

$wait = "const until = async (f, ms=8000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,50)); return await f(); };"
$answer = "const answer = async (a) => { await until(() => !document.getElementById('save-ask').classList.contains('hidden')); const t = document.getElementById('save-ask-text').textContent; const b = document.getElementById('save-ask-' + a); if (!b) { document.querySelector('#save-ask .modal-foot button').click(); return 'NO BUTTON ' + a + ' in: ' + t; } b.click(); await new Promise(r=>setTimeout(r,100)); return t; };"
$faults = "const faults = (f) => invoke('cmd_vault_test_faults', { faults: f });"
$P = "$wait $answer $faults"

$env:NOTEPADMD_TEST_HOOKS = '1'
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_TEST_HOOKS

function Run-Direction([string]$label, [string]$V, [string]$X) {
    $VJ = JS $V; $XJ = JS $X
    Remove-Item "$V\*", "$X\*" -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory "$V\Tree\sub", "$V\Tree\empty", "$V\Ctl", "$V\Locked", "$V\Part\s", "$V\AllHeld", "$V\AbortDir", "$X\Denied" -Force | Out-Null
    [IO.File]::WriteAllText("$V\Clean.md", "clean`r`nline two`r`n")
    [IO.File]::WriteAllText("$V\Dirty.md", "saved text`n")
    [IO.File]::WriteAllText("$V\Ctl.md", "same volume control")
    [IO.File]::WriteAllBytes("$V\Tree\bin.dat", [byte[]](0..255 + 255..0))
    [IO.File]::WriteAllText("$V\Tree\a.md", "a"); [IO.File]::WriteAllText("$V\Tree\sub\b.md", "b")
    [IO.File]::WriteAllText("$V\Tree\hidden-ro.md", "attrs"); (Get-Item "$V\Tree\hidden-ro.md").Attributes = 'ReadOnly, Hidden'
    (Get-Item "$V\Tree\a.md").LastWriteTimeUtc = [datetime]'2020-01-02T03:04:05Z'
    [IO.File]::WriteAllText("$V\Exist.md", "the one being moved"); [IO.File]::WriteAllText("$X\Exist.md", "already at the destination")
    [IO.File]::WriteAllText("$V\CopyMe.md", "copy me")
    [IO.File]::WriteAllText("$V\Locked\held.md", "held"); [IO.File]::WriteAllText("$V\Locked\free.md", "free")
    [IO.File]::WriteAllText("$V\Held1.md", "held single")
    [IO.File]::WriteAllText("$V\Part\a.md", "a"); [IO.File]::WriteAllText("$V\Part\b.md", "b"); [IO.File]::WriteAllText("$V\Part\s\c.md", "c")
    [IO.File]::WriteAllText("$V\AllHeld\x.md", "x")
    [IO.File]::WriteAllText("$V\AbortDir\f.md", "abort me")
    [IO.File]::WriteAllText("$V\ToDenied.md", "to a denied folder")

    $r = J "$P vaultSetRoot('$VJ'); await until(()=>vault.state==='ok' && vault.nodes.has(vkey('$VJ\\Clean.md'))); settings.vaultBookmarks = []; return vault.state"
    T "[$label] Vault opens" $r ($r -eq 'ok')

    # Same-volume control: one rename inside the source provider.
    $before = Sig "$V\Ctl.md"
    $r = J "$P await vaultRefresh(); const ok = await vaultMove('$VJ\\Ctl.md', '$VJ\\Ctl'); return String(ok)"
    T "[$label] REAL same-volume control: file moved by rename, bytes unchanged, no stage" $r ($r -eq 'true' -and (Sig "$V\Ctl\Ctl.md") -eq $before -and -not (Test-Path "$V\Ctl.md") -and (Stages "$V\Ctl") -eq 0)

    # Clean file: tab, Recent and bookmark follow; bytes and mtime identical.
    $before = Sig "$V\Clean.md"
    $r = J "$P await openPath('$VJ\\Clean.md'); const d=getActive(); vaultToggleBookmark('$VJ\\Clean.md', false); const ok = await vaultMove('$VJ\\Clean.md', '$XJ'); return JSON.stringify([ok, samePath(d.path,'$XJ\\Clean.md'), recentFiles.some(p=>samePath(p,'$XJ\\Clean.md')), settings.vaultBookmarks.some(b=>samePath(b.path,'$XJ\\Clean.md')), document.getElementById('app-toast').textContent])"
    T "[$label] REAL clean file move: moved, bytes+mtime equal, tab/Recent/bookmark follow, no stage" "$r stages=$(Stages $X)" ($r -match '^\[true,true,true,true,"Moved ' -and (Sig "$X\Clean.md") -eq $before -and -not (Test-Path "$V\Clean.md") -and (Stages $X) -eq 0)

    # Dirty note: follows, edits stay unsaved, the disk copy is the saved text.
    $r = J "$P await openPath('$VJ\\Dirty.md'); const d=getActive(); applyEdit(d, d.content.length, d.content.length, 'UNSAVED'); const ok = await vaultMove('$VJ\\Dirty.md', '$XJ'); return JSON.stringify([ok, samePath(d.path,'$XJ\\Dirty.md'), d.dirty, d.content.endsWith('UNSAVED')])"
    T "[$label] REAL dirty note move: tab follows, edits kept unsaved, disk has the saved text" $r ($r -eq '[true,true,true,true]' -and [IO.File]::ReadAllText("$X\Dirty.md") -eq "saved text`n" -and -not (Test-Path "$V\Dirty.md"))

    # Populated tree with an empty subfolder, a binary file, hidden+read-only attributes and an old mtime.
    $before = Sig "$V\Tree"
    $r = J "$P await vaultRefresh(); await openPath('$VJ\\Tree\\sub\\b.md'); const d=getActive(); const ok = await vaultMove('$VJ\\Tree', '$XJ'); return JSON.stringify([ok, samePath(d.path,'$XJ\\Tree\\sub\\b.md')])"
    $after = Sig "$X\Tree"
    T "[$label] REAL tree move: names, structure, empty folder, bytes, hidden/read-only, mtime identical; source gone" "$r same=$($after -eq $before)" ($r -eq '[true,true]' -and $after -eq $before -and -not (Test-Path "$V\Tree") -and (Stages $X) -eq 0)

    # Explicit copy from the other provider into the Vault (what an Explorer drop does): both exist, bytes equal.
    [IO.File]::WriteAllText("$X\Dropped.md", "dropped in from the other provider")
    $r = J "$P const res = await vinvoke('cmd_vault_copy', { src: '$XJ\\Dropped.md', destDir: '$VJ' }); return JSON.stringify([res.outcome, samePath(res.path,'$VJ\\Dropped.md')])"
    T "[$label] REAL explicit copy into the Vault from the other provider: original kept, copy byte-identical" $r ($r -eq '["copied",true]' -and (Sig "$V\Dropped.md") -eq (Sig "$X\Dropped.md"))

    # Existing target: Cancel leaves both; Keep both makes "Exist copy.md" and never touches the existing one.
    $r = J "$P await vaultRefresh(); const p = vaultMove('$VJ\\Exist.md', '$XJ'); const t = await answer('cancel'); const ok = await p; return JSON.stringify([ok, t.includes('already exists')])"
    T "[$label] REAL existing target, Cancel: nothing changes" $r ($r -eq '[false,true]' -and [IO.File]::ReadAllText("$X\Exist.md") -eq 'already at the destination' -and (Test-Path "$V\Exist.md"))
    $r = J "$P const p = vaultMove('$VJ\\Exist.md', '$XJ'); await answer('both'); const ok = await p; return String(ok)"
    T "[$label] REAL existing target, Keep both: 'Exist copy.md' made, the existing file untouched" $r ($r -eq 'true' -and [IO.File]::ReadAllText("$X\Exist copy.md") -eq 'the one being moved' -and [IO.File]::ReadAllText("$X\Exist.md") -eq 'already at the destination' -and -not (Test-Path "$V\Exist.md"))

    # Held source (REAL share modes; on an SMB source the holder's handle is an SMB open).
    $fs = [IO.File]::Open("$V\Locked\held.md", 'Open', 'Read', 'Read')
    try {
        $r = J "$P await vaultRefresh(); await openPath('$VJ\\Locked\\held.md'); const h=getActive(); const p = vaultMove('$VJ\\Locked', '$XJ'); const t = await answer('ok'); const ok = await p; return JSON.stringify([ok, t, samePath(h.path,'$VJ\\Locked\\held.md')])"
    } finally { $fs.Close() }
    T "[$label] REAL folder with a held file: refused up front, nothing at the destination, tab unchanged" "$r stages=$(Stages $X)" ($r -match '^\[false,".*in use by another program.*",true\]$' -and (Test-Path "$V\Locked\held.md") -and (Test-Path "$V\Locked\free.md") -and -not (Test-Path "$X\Locked") -and (Stages $X) -eq 0)
    $fs = [IO.File]::Open("$V\Held1.md", 'Open', 'Read', 'Read')
    try {
        $r = J "$P await vaultRefresh(); const p = vaultMove('$VJ\\Held1.md', '$XJ'); const t = await answer('ok'); const ok = await p; return JSON.stringify([ok, t])"
    } finally { $fs.Close() }
    T "[$label] REAL single held file: refused up front, original kept, nothing at the destination" "$r stages=$(Stages $X)" ($r -match '^\[false,".*in use by another program.*"\]$' -and (Test-Path "$V\Held1.md") -and -not (Test-Path "$X\Held1.md") -and (Stages $X) -eq 0)

    # Permission denial at the destination (REAL: a deny ACE on a disposable folder).
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    icacls "$X\Denied" /deny "${me}:(OI)(CI)(W,AD,WD)" | Out-Null
    try {
        $r = J "$P await vaultRefresh(); const p = vaultMove('$VJ\\ToDenied.md', '$XJ\\Denied'); const t = await answer('ok'); const ok = await p; return JSON.stringify([ok, t])"
    } finally { icacls "$X\Denied" /remove:d "$me" | Out-Null }
    T "[$label] REAL destination denies writing: refused, original kept, nothing left in the folder" "$r left=$(@(Get-ChildItem "$X\Denied" -Force).Count)" ($r -match '^\[false,".+"\]$' -and $r -notmatch 'TIMEOUT|EXC' -and (Test-Path "$V\ToDenied.md") -and @(Get-ChildItem "$X\Denied" -Force).Count -eq 0)

    # SIMULATED post-placement outcomes.
    $r = J "$P await vaultRefresh(); const mine = []; for (const f of ['a.md', 'b.md', 's\\c.md']) { await openPath('$VJ\\Part\\' + f); mine.push(getActive()); } await faults('remove-fail-after=1'); const p = vaultMove('$VJ\\Part', '$XJ'); const t = await answer('ok'); const ok = await p; await faults(''); const ds = mine.map(d=>d.path); const k = await invoke('cmd_vault_kinds', {root:null, paths: ds}); return JSON.stringify([ok, ds.length, k.every(x=>x==='file'), ds.filter(p=>isUnder(p,'$XJ')).length, t.includes('could not be removed')])"
    T "[$label] SIMULATED removal fails after 1 item: partial, every tab on an existing file, exactly 1 followed, message says so" $r ($r -eq '[true,3,true,1,true]' -and (Sig "$X\Part") -ne '<missing>')
    $r = J "$P await vaultRefresh(); await openPath('$VJ\\AllHeld\\x.md'); const d=getActive(); await faults('remove-fail-after=0'); const p = vaultMove('$VJ\\AllHeld', '$XJ'); const t = await answer('ok'); const ok = await p; await faults(''); return JSON.stringify([ok, samePath(d.path,'$VJ\\AllHeld\\x.md'), t.includes('two copies')])"
    T "[$label] SIMULATED no original can be removed: copied, originals intact, tab stays, message says two copies" $r ($r -eq '[true,true,true]' -and (Test-Path "$V\AllHeld\x.md") -and (Test-Path "$X\AllHeld\x.md"))
    $before = @(Get-ChildItem $X -Force).Count
    $r = J "$P await vaultRefresh(); await faults('source-add'); const p = vaultMove('$VJ\\AbortDir', '$XJ'); const t = await answer('ok'); const ok = await p; await faults(''); return JSON.stringify([ok, t])"
    $after = @(Get-ChildItem $X -Force).Count
    T "[$label] SIMULATED item added during the move: abandoned, source kept, no stage left" "$r entries $before->$after" ($r -match '^\[false,"Something in it changed.*"\]$' -and (Test-Path "$V\AbortDir\f.md") -and $after -eq $before)
    $r = J "$P await vaultRefresh(); await faults('copy-corrupt'); const p = vaultMove('$VJ\\CopyMe.md', '$XJ\\Denied'); const t = await answer('ok'); const ok = await p; await faults(''); return JSON.stringify([ok, t])"
    T "[$label] SIMULATED a byte arrives wrong: verification refuses, original kept, no stage left" "$r stages=$(Stages "$X\Denied")" ($r -match '^\[false,".+"\]$' -and $r -notmatch 'TIMEOUT|EXC' -and (Test-Path "$V\CopyMe.md") -and -not (Test-Path "$X\Denied\CopyMe.md") -and (Stages "$X\Denied") -eq 0)
}

Run-Direction 'NTFS -> SMB' $local $smb
Run-Direction 'SMB -> NTFS' $smb $local
J "settings.vaultBookmarks = []; return 1" | Out-Null
Stop-App

Remove-Item $local, $smb -Recurse -Force -ErrorAction SilentlyContinue
T 'Disposable folders removed (local and on the share)' "$(Test-Path $local) $(Test-Path $smb)" (-not (Test-Path $local) -and -not (Test-Path $smb))

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$p = @($results | Where-Object Result -eq 'PASS').Count; $f = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $p  FAIL: $f"
