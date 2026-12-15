param([string]$Exe)
# Preview editing: how typed text is escaped in the source (v2.2.3).
#   tests\test-preview-escape.ps1 -Exe <notepad-md.exe>
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
$fx = "$sp\prevesc-$stamp"
New-Item -ItemType Directory -Force $fx | Out-Null
$FJ = JS $fx
$utf8 = New-Object Text.UTF8Encoding($false)
function Fixture([string]$name, [string]$text) { $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($text)); return $p }
$prelude = @'
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 6000) => { const t = Date.now(); while (!(await f()) && Date.now() - t < ms) await sleep(40); return await f(); };
dialogApi.ask = async () => false; dialogApi.message = async () => {};
const textNodeWith = (s) => { const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); for (let n = w.nextNode(); n; n = w.nextNode()) if (n.data.includes(s)) return n; return null; };
// Types s in the preview right after the text `after` (a real editing command: fires input).
const typeAfter = async (after, s) => { const n = textNodeWith(after); if (!n) return false; preview.focus(); const r = document.createRange(); r.setStart(n, n.data.indexOf(after) + after.length); r.collapse(true); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); document.execCommand('insertText', false, s); await sleep(200); return true; };
const openFx = async (name, layout = 'split-ep') => { const d = await openPath('@FJ@\\' + name); setLayoutMode(layout); await until(() => getActive() === d && preview.childNodes.length); await sleep(250); return d; };
const saveClose = async (d) => { let asked = ''; dialogApi.ask = async (m) => { asked += m; return false; }; dialogApi.message = async (m) => { asked += m; }; const ok = await saveDocGeneric(d); d.dirty = false; await closeTab(d.id); return ok ? 'saved' : 'not saved: ' + asked.slice(0, 120); };
const closeNoSave = async (d) => { d.dirty = false; await closeTab(d.id); };
'@
function J([string]$js) {
    $body = ($prelude + "`n" + $js).Replace('@FJ@', $FJ)
    Eval "(async () => { const run = (async () => { try { $body } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 20s'), 20000))]); })()"
}
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
# Preview editing writes text to the source escaped only where Markdown would read it differently
# (renderer.js npEscapeMarkdown). Before v2.2.3 every \ was doubled and every _ and * escaped, so a
# Windows path typed in the preview came out as Computer\\HKEY\_CURRENT\_USER\\Software.
# The escaping rules themselves are checked by node tests/check-preview-escape.js.
Fixture 'esc.md' "# Esc`n`nStart MARK here.`n`n- one MARK`n- two`n" | Out-Null
Fixture 'old.md' "# Old`n`nOld Computer\\HKEY\_CURRENT\_USER\\Software MARK end.`n" | Out-Null
Start-App $Exe $null
Start-Sleep -Milliseconds 800
$path = 'Computer\HKEY_CURRENT_USER\Software and \\care.local\shared\scans and %LOCALAPPDATA%\Example Vendor x_y'
$pj = $path.Replace('\', '\\')
$r = J "const d = await openFx('esc.md'); await typeAfter('Start MARK', ' $pj'); await sleep(400); const para = d.content; await typeAfter('one MARK', ' $pj'); await sleep(400); const out = { para, list: d.content, shown: preview.innerText }; out.saved = await saveClose(d); return JSON.stringify(out);"
$o = $null; try { $o = $r | ConvertFrom-Json } catch {}
$want = 'Computer\HKEY_CURRENT_USER\Software and \\\care.local\shared\scans and %LOCALAPPDATA%\Example Vendor x_y'
T 'PE01 A Windows path typed in a paragraph in the preview is written to the source as typed (\\ before a UNC name gets the one escape)' $(if ($o) { $o.para } else { $r }) ($null -ne $o -and $o.para.Contains("Start MARK $want here."))
T 'PE02 The same in a list item' $(if ($o) { $o.list } else { $r }) ($null -ne $o -and $o.list.Contains("- one MARK $want`n"))
T 'PE03 The preview shows the text exactly as typed, in the paragraph and the list item' $(if ($o) { $o.shown } else { $r }) ($null -ne $o -and ([regex]::Matches($o.shown, [regex]::Escape($path))).Count -eq 2)
$disk = [IO.File]::ReadAllText("$fx\esc.md", $utf8)
T 'PE04 Saved to disk the same' $disk ($disk.Contains("Start MARK $want here.") -and $disk.Contains("- one MARK $want`n"))

$r = J "const d = await openFx('esc.md'); await typeAfter('Start MARK', ' _not em_ *not em* 2 * 3'); await sleep(400); const out = { src: d.content, em: preview.querySelectorAll('em, strong').length, shown: preview.innerText }; await closeNoSave(d); return JSON.stringify(out);"
$o = $null; try { $o = $r | ConvertFrom-Json } catch {}
T 'PE05 Text that would read as emphasis is still escaped, and the preview shows it literally' $r ($null -ne $o -and $o.src.Contains('Start MARK \_not em\_ \*not em\* 2 * 3') -and $o.em -eq 0 -and $o.shown.Contains('_not em_ *not em* 2 * 3'))

$r = J "const d = await openFx('old.md'); await typeAfter('MARK', ' added'); await sleep(400); const out = { src: d.content }; await closeNoSave(d); return JSON.stringify(out);"
$o = $null; try { $o = $r | ConvertFrom-Json } catch {}
T 'PE06 A note written with the old escapes keeps them when the same paragraph is edited (only the typed text is new)' $r ($null -ne $o -and $o.src -eq "# Old`n`nOld Computer\\HKEY\_CURRENT\_USER\\Software MARK added end.`n")

Stop-App
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
