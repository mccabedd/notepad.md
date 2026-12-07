param([string]$Exe)
# Pack #3: byte-exact saving of files with NULs and mixed line endings (both editor engines),
# YAML front matter (preview, Outline, Properties, export), inert wiki links and hidden characters.
# Fixtures are synthetic (tests\fixtures\pack3). The authentic 33-NUL note is never copied into
# the repository: set NOTEPADMD_AUTHENTIC_NUL to its path to include it; without it those checks
# are reported as NOT RUN.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()" }
$fx = "$PSScriptRoot\fixtures\pack3"
$work = "$sp\work-pack3"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$w = $work.Replace('\', '/')
$authentic = $env:NOTEPADMD_AUTHENTIC_NUL
if (-not $authentic) { $authentic = "$PSScriptRoot\..\pack3-report\authentic\NVCleanInstall.md.orig" }
$haveAuthentic = Test-Path -LiteralPath $authentic
$notRun = New-Object System.Collections.ArrayList

function Same([string]$a, [string]$b) {
    $x = [IO.File]::ReadAllBytes($a); $y = [IO.File]::ReadAllBytes($b)
    if ($x.Length -ne $y.Length) { return "length $($x.Length) vs $($y.Length)" }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return "differs at byte $i" } }
    return 'same'
}
function Fresh([string]$name, [string]$as) { Copy-Item -LiteralPath "$fx\$name" "$work\$as" -Force; (Get-Item "$work\$as").IsReadOnly = $false; return "$w/$as" }

# Opens a copy, optionally types "!" at a position (JS expression over c = the text), saves, closes.
# $after: 'keep' (save as is), 'insert', or 'undo' (insert, then undo before saving).
function EditSave([string]$path, [string]$posExpr, [string]$after) {
    $js = @"
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const d = await openPath('$path'); setLayoutMode('split-ep'); await sleep(300);
const c = d.content;
if ('$after' !== 'keep') {
  const pos = $posExpr;
  editor.focus(); editor.setSelectionRange(pos, pos); editorInsertText('!'); await sleep(250);
  if (d.content !== c.slice(0, pos) + '!' + c.slice(pos)) return 'insert did not land: ' + JSON.stringify(d.content.slice(Math.max(0, pos - 8), pos + 8));
  if ('$after' === 'undo') { editor.focus(); runToolbarCommand('undo'); await sleep(250); if (d.content !== c) return 'undo did not restore the text'; }
}
const ask = dialogApi.ask, msg = dialogApi.message; let asked = '';
dialogApi.ask = async (m) => { asked += m; return false; }; dialogApi.message = async (m) => { asked += m; };
let ok; try { ok = await saveDocGeneric(d); } finally { dialogApi.ask = ask; dialogApi.message = msg; }
d.dirty = false; await closeTab(d.id);
return ok ? 'saved' : 'not saved: ' + asked;
"@
    return J $js
}

function ByteSuite([string]$engine) {
    # IO02: synthetic 33 NULs inside mixed CRLF / LF / CR endings.
    foreach ($mode in 'keep', 'undo') {
        $p = Fresh 'synthetic-33-nul.md' "nul-$engine-$mode.md"
        $r = EditSave $p "c.indexOf('after') + 5" $mode
        $s = Same "$work\nul-$engine-$mode.md" "$fx\synthetic-33-nul.md"
        T "[$engine] IO02 33-NUL file: save ($mode) keeps every byte" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
    }
    $p = Fresh 'synthetic-33-nul.md' "nul-$engine-insert.md"
    $r = EditSave $p "c.indexOf('after') + 5" 'insert'
    $s = Same "$work\nul-$engine-insert.md" "$fx\expected-synthetic-33-nul-insert.md"
    T "[$engine] IO02 33-NUL file: one inserted ! matches the oracle byte for byte" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

    $p = Fresh 'isolated-nul.md' "iso-$engine.md"
    $r = EditSave $p '0' 'keep'
    $s = Same "$work\iso-$engine.md" "$fx\isolated-nul.md"
    T "[$engine] IO02 separated NULs and a lone CR: unchanged save keeps every byte" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

    # IO08: identical lines with different endings.
    foreach ($mode in 'keep', 'undo') {
        $p = Fresh 'mixed-eol.md' "eol-$engine-$mode.md"
        $r = EditSave $p "c.split('\n')[0].length + 1 + c.split('\n')[1].length" $mode
        $s = Same "$work\eol-$engine-$mode.md" "$fx\mixed-eol.md"
        T "[$engine] IO08 mixed endings: save ($mode) keeps every byte" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
    }
    $p = Fresh 'mixed-eol.md' "eol-$engine-insert.md"
    $r = EditSave $p "c.split('\n')[0].length + 1 + c.split('\n')[1].length" 'insert'
    $s = Same "$work\eol-$engine-insert.md" "$fx\expected-mixed-eol-insert.md"
    T "[$engine] IO08 mixed endings: ! at the end of line 2 matches the oracle" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')

    # The authentic note (by path only; never stored in the repository).
    if ($haveAuthentic) {
        Copy-Item -LiteralPath $authentic "$work\auth-$engine-keep.md" -Force; (Get-Item "$work\auth-$engine-keep.md").IsReadOnly = $false
        $r = EditSave "$w/auth-$engine-keep.md" '0' 'keep'
        $s = Same "$work\auth-$engine-keep.md" $authentic
        T "[$engine] Authentic 33-NUL note: unchanged save keeps every byte" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
        Copy-Item -LiteralPath $authentic "$work\auth-$engine-ins.md" -Force; (Get-Item "$work\auth-$engine-ins.md").IsReadOnly = $false
        $r = EditSave "$w/auth-$engine-ins.md" "c.lastIndexOf('\0') + 1" 'insert'
        $orig = [IO.File]::ReadAllBytes($authentic); $last = [Array]::LastIndexOf($orig, [byte]0)
        $want = New-Object byte[] ($orig.Length + 1)
        [Array]::Copy($orig, 0, $want, 0, $last + 1); $want[$last + 1] = 0x21; [Array]::Copy($orig, $last + 1, $want, $last + 2, $orig.Length - $last - 1)
        [IO.File]::WriteAllBytes("$work\auth-expected.md", $want)
        $s = Same "$work\auth-$engine-ins.md" "$work\auth-expected.md"
        T "[$engine] Authentic 33-NUL note: one ! after the NULs changes exactly one byte position" "$r / $s" ($r -eq 'saved' -and $s -eq 'same')
    } else { [void]$notRun.Add("[$engine] Authentic 33-NUL note checks: file not present ($authentic)") }
}

# ---------- CodeMirror engine ----------
Start-App $Exe $null
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Default editor engine is CodeMirror' $engine ($engine -eq 'codemirror')
ByteSuite $engine

# ---------- Front matter, preview guard, Outline, Properties ----------
foreach ($f in 'frontmatter-outline.md', 'invalid-properties.md', 'plain-markdown-sandwich.md', 'wiki.md', 'synthetic-33-nul.md') { Copy-Item "$fx\$f" "$work\fm-$f" -Force }
$r = J "const bodyText = () => [...preview.childNodes].filter(n => !(n.classList && n.classList.contains('preview-props'))).map(n => n.textContent).join(''); const d = await openPath('$w/fm-frontmatter-outline.md'); setLayoutMode('split-ep'); await new Promise(r=>setTimeout(r,700)); const fm = frontmatterOf(d.content); return JSON.stringify([fm.state, d.content.slice(fm.bodyStart, fm.bodyStart + 5), bodyText().includes('keep this in YAML'), bodyText().includes('pack-3'), preview.dataset.guard || '', !!preview.querySelector('.preview-guard-note'), preview.getAttribute('contenteditable'), !!preview.querySelector('details.preview-props .props-edit')])"
# v2.1.6 (owner decision, Requirement C): no blanket read-only rule; metadata shows in the preview's Properties section.
T 'FM01 front matter closed by ... is recognised; body only, editable, Properties with Edit in Source (v2.1.6)' $r ($r -eq '["recognized","\n# [[",false,false,"",false,"true",true]')
$r = J "const d = getActive(); const before = d.content; preview.dispatchEvent(new Event('input', {bubbles:true})); await new Promise(r=>setTimeout(r,500)); return JSON.stringify([d.content === before, d.dirty])"
T 'FM01 an input event with no change writes nothing back' $r ($r -eq '[true,false]')
$r = J "setLayoutMode('preview-only'); await new Promise(r=>setTimeout(r,500)); const b = preview.querySelector('details.preview-props .props-edit'); if (!b) return 'no button'; b.click(); await new Promise(r=>setTimeout(r,400)); const m = layoutMode; setLayoutMode('split-ep'); await new Promise(r=>setTimeout(r,400)); return m"
T 'FM01 Edit in Source (Properties) in preview-only view opens the source editor' $r ($r -eq 'split-ep')
$r = J "return JSON.stringify(headingsOf(getActive().content).map(h => [h.level, h.text, getActive().content.slice(h.offset, h.offset + 4)]))"
T 'OL01/02 Outline: wiki-link label, Setext heading, duplicate title; fenced # and YAML --- ignored' $r ($r -eq '[[1,"Install notes","# [["],[1,"Real Setext","Real"],[1,"Install notes","# In"]]')
$r = J "const p = propertiesOf(frontmatterOf(getActive().content)); return JSON.stringify([p.ok, p.rows.map(x => x.key), (p.rows.find(x=>x.key==='tags')||{}).items, ((p.rows.find(x=>x.key==='description')||{}).value||'').includes('keep this in YAML')])"
T 'PR01 Properties: comment skipped, block text and block list read' $r ($r -eq '[true,["status","description","tags"],["pack-3"],true]')
$r = J "if (!settings.outline) changeSetting('outline', true); renderOutline(); await new Promise(r=>setTimeout(r,200)); const box = document.getElementById('props'); return JSON.stringify([box.classList.contains('hidden'), box.querySelectorAll('.props-list dt').length, !!box.querySelector('.props-edit')])"
T 'PR01 Properties panel lists the three keys with an Edit in Source button' $r ($r -eq '[false,3,true]')
$r = J "const html = buildExportHtml(getActive()); return JSON.stringify([html.includes('keep this in YAML'), html.includes('Real Setext'), /<h1[^>]*>[^<]*Not a heading/.test(html)])"
T 'FM01 Export as HTML leaves the metadata out' $r ($r -eq '[false,true,false]')

$r = J "const d = await openPath('$w/fm-invalid-properties.md'); setLayoutMode('split-ep'); await new Promise(r=>setTimeout(r,600)); const p = propertiesOf(frontmatterOf(d.content)); renderOutline(); await new Promise(r=>setTimeout(r,200)); const box = document.getElementById('props'); return JSON.stringify([p.ok, /appears twice/.test(p.message||''), p.line, /cannot be shown/.test(box.textContent), !!preview.querySelector('em'), (preview.querySelector('h1')||{}).textContent])"
T 'PR02 duplicate key: diagnostic with line, no HTML from values, body still previews' $r ($r -match '^\[false,true,\d+,true,false,"Body"\]$')

$r = J "const d = await openPath('$w/fm-plain-markdown-sandwich.md'); setLayoutMode('split-ep'); await new Promise(r=>setTimeout(r,600)); return JSON.stringify([frontmatterOf(d.content).state, (preview.querySelector('h2')||{}).textContent, (preview.querySelector('h1')||{}).textContent, preview.dataset.guard || '', headingsOf(d.content).map(h=>h.level+h.text)])"
T 'FM03 prose between --- lines stays Markdown (Setext h2, editable preview)' $r ($r -eq '["none","Readable prose, without a YAML mapping.","Body","",["2Readable prose, without a YAML mapping.","1Body"]]')

$r = J "const d = await openPath('$w/fm-wiki.md'); setLayoutMode('split-ep'); await new Promise(r=>setTimeout(r,600)); const s = [...preview.querySelectorAll('.wikilink')]; return JSON.stringify([s.map(x=>x.textContent), s.some(x=>x.closest('a')||x.querySelector('a')), preview.dataset.guard || '', preview.textContent.includes('[[Literal]]'), (preview.querySelector('code')||{}).textContent, preview.textContent.includes('![[Embed]]')])"
T 'WL02 wiki links render as labels (no <a>); escaped, code and embed literal; no banner (v2.1.6)' $r ($r -eq '[["Display","Topic","Topic.md","./Topic","Folder/Topic","Missing","Table alias"],false,"",true,"[[Code]]",true]')
$r = J "return JSON.stringify(headingsOf(getActive().content).map(h=>h.text))"
T 'OL02 Outline uses the wiki-link label' $r ($r -eq '["Display"]')
$r = J "const html = buildExportHtml(getActive()); return JSON.stringify([(html.match(/class=`"wikilink`"/g)||[]).length, /<a [^>]*>(Display|Topic|Missing)/.test(html)])"
T 'WL02 exported wiki links are inert spans' $r ($r -eq '[7,false]')
$r = J "return JSON.stringify(['[[a|b|c]]','[[../x]]','[[C:/x]]','[[http://x]]','[[a#b]]','[[a\\b]]','[[]]','[[a\nb]]'].map(s => !!scanWikiLink(s)))"
T 'WL01 unsafe or malformed wiki targets are not links ([[a#b]] is a heading link since v2.1.6)' $r ($r -eq '[false,false,false,false,true,false,false,false]')

$r = J "const d = await openPath('$w/fm-synthetic-33-nul.md'); await new Promise(r=>setTimeout(r,600)); const p = propertiesOf(frontmatterOf(d.content)); return JSON.stringify([p.ok && p.rows.map(x => x.key + '=' + (x.items ? x.items.join('|') : x.value)), headingsOf(d.content).map(h=>h.level+h.text), preview.dataset.guard || ''])"
T 'IO02/FM synthetic 33-NUL note: properties, Outline; no banner (v2.1.6: NUL blocks protected one by one)' $r ($r -eq '[["type=note","status=active","tags=fixture|bytes"],["1Install notes","2Update guide"],""]')
$r = J "return hiddenCharSummary(getActive())"
T 'HC01 hidden-character summary counts the 33 NULs and the mixed endings' $r ($r -match '33 .{1,3} NUL.*U\+0000' -and $r -match 'Mixed line endings')
Stop-App

# ---------- Textarea engine ----------
Start-App $Exe $null
[void](J "localStorage.setItem('notepadmd.editor', 'textarea'); return 1")
Stop-App
Start-App $Exe $null
$engine = if (IsCM) { 'codemirror' } else { 'textarea' }
T 'Textarea engine selected for the second pass' $engine ($engine -eq 'textarea')
if ($engine -eq 'textarea') { ByteSuite 'textarea' } else { [void]$notRun.Add('Textarea byte checks: engine could not be switched') }
[void](J "localStorage.removeItem('notepadmd.editor'); return 1")
Stop-App

$results | Format-Table -AutoSize -Wrap | Out-String -Width 220
foreach ($n in $notRun) { "NOT RUN: $n" }
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
"PASS: $pass  FAIL: $fail"
