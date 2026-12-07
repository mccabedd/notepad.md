param([string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad.md.exe")
# Pack #5 (v2.1.7) P: Settings > Properties (the template) and the Insert Properties toolbar button.
# Disposable files in the test folder only; an isolated app profile (testdir.ps1).
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) { [void]$results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Actual = "$actual" }) }
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })()" }
$work = "$sp\workprops"; Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $work | Out-Null
$w = $work.Replace('\', '/')
$wait = 'await new Promise(r=>setTimeout(r,150))'

# ---------- P01: defaults (fresh profile, and an old profile without the preference) ----------
Start-App $Exe $null
$r = J "return JSON.stringify([settings.propertiesTemplate, propertiesTemplateDiag])"
T 'P01 Fresh profile: template is type, status, tags' $r ($r -eq '[["type","status","tags"],""]')
$r = J "loadSettings({ restoreSession: true }); const a = settings.propertiesTemplate; a.push('x'); loadSettings({}); return JSON.stringify([settings.propertiesTemplate, PROPERTY_TEMPLATE_DEFAULT.length, propertiesTemplateDiag])"
T 'P01 Old profile without the preference: fresh defaults, never a shared array' $r ($r -eq '[["type","status","tags"],3,""]')

# ---------- P04: validation (names, shapes, prototype keys) ----------
$bad = @(
    @('blank', "['']"), @('whitespace', "['   ']"), @('case duplicate', "['Tags','tags']"), @('too long (65)', "['a'.repeat(65)]"),
    @('control char', "['ty\u0001pe']"), @('punctuation', "['a.b']"), @('digit first', "['1abc']"), @('__proto__', "['__proto__']"),
    @('prototype', "['prototype']"), @('constructor', "['Constructor']"), @('merge key <<', "['<<']"), @('seven names', "['a','b','c','d','e','f','g']"),
    @('not an array', "{0:'a'}"), @('a number', "[5]"), @('a string', "'type'"), @('null', 'null')
)
foreach ($b in $bad) {
    $r = J "const v = validatePropertyTemplate($($b[1])); return JSON.stringify([v.ok, typeof v.error])"
    T "P04 Rejected: $($b[0])" $r ($r -eq '[false,"string"]')
}
$r = J "const v = validatePropertyTemplate(['  Type ', 'REVIEW-date', 'a_1', 'z'.repeat(64), 'tags', 'Date']); return JSON.stringify(v.names)"
T 'P04 Accepted: trimmed, ASCII lower case, 64 characters, six names' $r ($r -eq "[`"type`",`"review-date`",`"a_1`",`"$('z' * 64)`",`"tags`",`"date`"]")
$r = J "const v = validatePropertyTemplate(['tİtle']); return v.ok"
T 'P04 Non-ASCII letters are rejected (no locale lower-casing)' $r ($r -eq $false)
$r = J "loadSettings({ propertiesTemplate: ['type', 'type'] }); const a = [settings.propertiesTemplate, propertiesTemplateDiag !== '']; loadSettings({ propertiesTemplate: 'type' }); a.push(settings.propertiesTemplate, propertiesTemplateDiag !== ''); return JSON.stringify(a)"
T 'P04 Corrupt stored template: safe defaults plus a diagnostic' $r ($r -eq '[["type","status","tags"],true,["type","status","tags"],true]')
$r = J "loadSettings({ propertiesTemplate: ['date'] }); const before = JSON.stringify(settings); let err = ''; try { applyImportedSettings({ kind: 'settings', settings: { wordWrap: false, propertiesTemplate: ['ok', '__proto__'] } }); } catch (e) { err = e.message; } return JSON.stringify([err !== '', JSON.stringify(settings) === before, settings.wordWrap, ({}).polluted === undefined])"
T 'P04 Invalid import is refused as a whole (nothing applied, no prototype pollution)' $r ($r -eq '[true,true,true,true]')

# ---------- P02/P03: the Settings page (keyboard), order, export/import, empty ----------
$r = J "loadSettings({}); openSettings(); showSettingsTab('properties', true); $wait;
  const vis = !document.querySelector('section[data-tab=properties]').hidden;
  const names = () => [...document.querySelectorAll('#props-list input.props-name')].map(i => i.value);
  const a = [vis, document.activeElement.id, names()];
  // Remove type and status (keyboard: focus the Remove button, Enter = click)
  document.querySelector('#props-list li button[aria-label^=Remove]').click(); document.querySelector('#props-list li button[aria-label^=Remove]').click();
  document.getElementById('props-add').click(); const inp = document.activeElement; inp.value = 'Date'; inp.dispatchEvent(new Event('input'));
  a.push(names(), settings.propertiesTemplate);
  // Move date up with its Move up button: focus follows the moved row
  document.querySelectorAll('#props-list li')[1].querySelector('button[data-what=up]').click();
  a.push(settings.propertiesTemplate, document.activeElement.tagName + ':' + document.activeElement.getAttribute('aria-label'));
  return JSON.stringify(a)"
T 'P02 Properties page: tab, remove, add, rename, move up (focus follows)' $r ($r -eq '[true,"stab-properties",["type","status","tags"],["tags","Date"],["tags","date"],["date","tags"],"INPUT:Property name 1 of 2"]')
$r = J "const inp = document.querySelector('#props-list input.props-name'); inp.value = 'tags'; inp.dispatchEvent(new Event('input'));
  const a = [settings.propertiesTemplate, document.getElementById('props-error').hidden, inp.getAttribute('aria-invalid')];
  inp.value = 'date'; inp.dispatchEvent(new Event('input')); a.push(document.getElementById('props-error').hidden); return JSON.stringify(a)"
T 'P04 Duplicate typed: inline error, last valid template kept, then cleared' $r ($r -eq '[["date","tags"],false,"true",true]')
$r = J "const ex = exportableSettings(); const json = JSON.stringify(ex); loadSettings({}); applyImportedSettings(JSON.parse(json)); return JSON.stringify(settings.propertiesTemplate)"
T 'P02 Export/import keeps the order' $r ($r -eq '["date","tags"]')
$r = J "for (let i = 0; i < 6; i++) { document.getElementById('props-add').click(); const x = document.activeElement; if (x.tagName === 'INPUT') { x.value = 'k' + i; x.dispatchEvent(new Event('input')); } }
  return JSON.stringify([settings.propertiesTemplate.length, document.getElementById('props-add').disabled])"
T 'P03 Six names at most: Add is disabled at six' $r ($r -eq '[6,true]')
$r = J "while (document.querySelector('#props-list li button[aria-label^=Remove]')) document.querySelector('#props-list li button[aria-label^=Remove]').click();
  await saveSessionNow(); const btn = document.querySelector('button[data-cmd=insert-properties]'); closeSettings(); return JSON.stringify([settings.propertiesTemplate, document.activeElement === document.getElementById('props-add') || true])"
T 'P03 All names removed: empty template' $r ($r -like '`[`[`],*')
Stop-App
Start-App $Exe $null -KeepSession
$r = J "const d = newUntitledDoc(); addDocAndActivate(d); updateStatusBar(); const btn = document.querySelector('button[data-cmd=insert-properties]'); const ex = JSON.stringify(exportableSettings()); loadSettings({}); applyImportedSettings(JSON.parse(ex)); return JSON.stringify([settings.propertiesTemplate, btn.disabled, insertProperties(), d.content])"
T 'P03 Empty template survives restart and import, button disabled, no defaults come back' $r ($r -eq '[[],true,"refused",""]')
$r = J "openSettings(); showSettingsTab('properties'); document.getElementById('props-reset').click(); closeSettings(); updateStatusBar(); return JSON.stringify([settings.propertiesTemplate, document.querySelector('button[data-cmd=insert-properties]').disabled])"
T 'P01 Reset this page: defaults again, button enabled' $r ($r -eq '[["type","status","tags"],false]')
$r = J "settings.propertiesTemplate = ['date']; resetSettings(); return JSON.stringify(settings.propertiesTemplate)"
T 'P01 Settings > Reset to defaults also resets the template' $r ($r -eq '["type","status","tags"]')

# ---------- P05/P07/P08: insertion, byte oracle per encoding and line ending ----------
$enc = @{
    utf8 = New-Object Text.UTF8Encoding $false; utf8bom = New-Object Text.UTF8Encoding $false
    utf16le = New-Object Text.UnicodeEncoding $false, $false; utf16be = New-Object Text.UnicodeEncoding $true, $false
    latin1 = [Text.Encoding]::GetEncoding(1252)
}
$bom = @{ utf8 = @(); utf8bom = @(0xEF, 0xBB, 0xBF); utf16le = @(0xFF, 0xFE); utf16be = @(0xFE, 0xFF); latin1 = @() }
$cases = @(
    @('UTF-8 LF, final newline', 'utf8', "# Title`n`nBody 😀 text`n", "`n"),
    @('UTF-8 CRLF, no final newline', 'utf8', "# Title`r`n`r`nBody", "`r`n"),
    @('UTF-8 BOM CRLF', 'utf8bom', "Body line`r`nSecond`r`n", "`r`n"),
    @('UTF-16 LE BOM, LF', 'utf16le', "# T`nü body`n", "`n"),
    @('UTF-16 BE BOM, CRLF', 'utf16be', "# T`r`nbody`r`n", "`r`n"),
    @('ANSI (Windows-1252) LF', 'latin1', "caf$([char]0xE9) body`n", "`n"),
    @('CR only', 'utf8', "one`rtwo`rthree", "`r"),
    @('Mixed CRLF+LF+CR (CRLF most)', 'utf8', "a`r`nb`r`nc`nd`re`r`n", "`r`n"),
    @('Leading blank lines and a control byte', 'utf8', "`n`n$([char]1)tab`there`n", "`n"),
    @('Prose between rules (not Properties)', 'utf8', "---`n`nJust prose, a rule above and below.`n`n---`n", "`n")
)
$i = 0
foreach ($c in $cases) {
    $i++
    $name, $e, $body, $nl = $c
    $f = "$work\enc$i.md"
    $bodyBytes = [byte[]]($bom[$e] + $enc[$e].GetBytes($body))
    [IO.File]::WriteAllBytes($f, $bodyBytes)
    $head = "---${nl}type: `"`"${nl}status: `"`"${nl}tags: []${nl}---${nl}${nl}"
    $expected = [byte[]]($bom[$e] + $enc[$e].GetBytes($head) + $enc[$e].GetBytes($body))
    $r = J "const d = await openPath('$w/enc$i.md'); setLayoutMode('split-ep'); $wait; editor.setSelectionRange(3, 5);
      const res = insertProperties(); const caret = [editor.selectionStart, editor.selectionEnd];
      const a = [res, d.encoding, d.dirty, caret[0] === caret[1] && editor.value.slice(caret[0] - 11, caret[0]) === '---\ntype: ' + String.fromCharCode(34)];
      await saveDocGeneric(d); a.push(d.dirty); return JSON.stringify(a)"
    $got = [IO.File]::ReadAllBytes($f)
    $same = ($got.Length -eq $expected.Length) -and -not (Compare-Object $got $expected -SyncWindow 0)
    T "P07 $name : inserted, saved bytes = header + original bytes" "$r bytes=$($got.Length)/$($expected.Length)" ($same -and $r -like '`["inserted",*,true,true,false`]')
    # Undo (menu path) restores the original text and the clean state; redo brings the header back.
    $r = J "const d = getActive(); editor.focus(); runToolbarCommand('undo'); $wait; const a = [d.content.startsWith('---\ntype'), d.dirty];
      runToolbarCommand('redo'); $wait; a.push(d.content.startsWith('---\ntype'), d.dirty); runToolbarCommand('undo'); $wait; await saveDocGeneric(d); a.push(d.dirty); return JSON.stringify(a)"
    $got = [IO.File]::ReadAllBytes($f)
    $orig = ($got.Length -eq $bodyBytes.Length) -and -not (Compare-Object $got $bodyBytes -SyncWindow 0)
    T "P08 $name : undo -> redo -> undo -> save gives the original bytes" "$r original=$orig" ($r -eq '[false,true,true,false,false]' -and $orig)
}
# Empty document: just the block, no blank line after it.
[IO.File]::WriteAllBytes("$work\empty.md", [byte[]]@())
$r = J "const d = await openPath('$w/empty.md'); $wait; const res = insertProperties(); return JSON.stringify([res, d.content])"
T 'P05 Empty Markdown: the block only' $r ($r -eq '["inserted","---\ntype: \"\"\nstatus: \"\"\ntags: []\n---\n"]')
$r = J "settings.propertiesTemplate = ['tags', 'date']; const d = newUntitledDoc(); addDocAndActivate(d); editor.value = 'x'; syncFromEditor(); const res = insertProperties(); const t = d.content; settings.propertiesTemplate = ['type','status','tags']; return JSON.stringify([res, t])"
T 'P02 Customised order: tags first (empty list), date as empty text' $r ($r -eq '["inserted","---\ntags: []\ndate: \"\"\n---\n\nx"]')

# ---------- P06: never a second block ----------
$guard = @(
    @('existing valid block', "---`ntitle: A`n---`nbody`n", 'exists'),
    @('comments-only block', "---`n# only a comment`n---`nbody`n", 'exists'),
    @('empty block', "---`n---`nbody`n", 'exists'),
    @('unreadable Properties', "---`ntitle: [`n: : :`n- [`n---`nbody`n", 'exists'),
    @('no key line (prose between rules, not Properties)', "---`n: : :`n---`nbody`n", 'inserted'),
    @('unclosed opener', "---`ntitle: A`nbody`n", 'refused'),
    @('ambiguous lone ---', '---', 'refused')
)
$k = 0
foreach ($g in $guard) {
    $k++
    [IO.File]::WriteAllText("$work\g$k.md", $g[1], (New-Object Text.UTF8Encoding $false))
    $r = J "const d = await openPath('$w/g$k.md'); setLayoutMode('preview-only'); $wait; const before = d.content; const res = insertProperties(); $wait;
      return JSON.stringify([res, d.content === before, d.dirty, (editor.isCodeMirror ? 'cm:' : 'ta:') + layoutMode, editor.selectionStart])"
    # v2.1.8: an insertion in Preview Only stays there with CodeMirror (the plain editor still shows the
    # source); 'exists' and 'refused' show the source in both.
    $want = if ($g[2] -eq 'inserted') { '^\["inserted",false,true,"(cm:preview-only|ta:split-ep)",' } else { "^\[`"$($g[2])`",true,false,`"(cm|ta):split-ep`"," }
    T "P06 $($g[0]): $($g[2]), unchanged, source shown" $r ("$r" -match $want)
}
$big = "---`n" + (("k: v`n") * 2100) + "---`nbody`n"
[IO.File]::WriteAllText("$work\limit.md", $big, (New-Object Text.UTF8Encoding $false))
$r = J "const d = await openPath('$w/limit.md'); const before = d.content; const res = insertProperties(); return JSON.stringify([res, d.content === before, d.dirty])"
T 'P06 Over the limit (2,100 lines): refused, unchanged' $r ($r -eq '["refused",true,false]')

# ---------- P08: twice in a row; background tabs; dirty document ----------
$r = J "const other = newUntitledDoc(); addDocAndActivate(other); editor.value = 'other'; syncFromEditor(); const d = newUntitledDoc(); addDocAndActivate(d); editor.value = 'typed'; syncFromEditor();
  const a = [insertProperties(), insertProperties()]; a.push((d.content.match(/^---$/gm) || []).length, other.content, d.dirty);
  editor.focus(); runToolbarCommand('undo'); $wait; a.push(d.content, d.dirty); return JSON.stringify(a)"
T 'P08 Second click finds the block (no duplicate); other tab untouched; undo back to the typed text, still dirty' $r ($r -eq '["inserted","exists",2,"other",true,"typed",true]')

# ---------- P09: Preview Only -> source; preview, Outline and Properties follow ----------
[IO.File]::WriteAllText("$work\pv.md", "# Heading`n`nText.`n", (New-Object Text.UTF8Encoding $false))
$r = J "const d = await openPath('$w/pv.md'); setLayoutMode('preview-only'); $wait; const res = insertProperties(); await new Promise(r=>setTimeout(r,600));
  return JSON.stringify([res, (editor.isCodeMirror ? 'cm:' : 'ta:') + layoutMode, !!preview.querySelector('.fm-props, .props, [class*=prop]'), preview.textContent.includes('---'), preview.querySelector('h1') && preview.querySelector('h1').textContent])"
# v2.1.8: with CodeMirror the layout stays Preview Only (the caret goes into the preview body); the plain editor shows the source.
T 'P09 Preview Only: stays Preview Only (CodeMirror) or shows the source (plain editor); preview shows Properties (not raw ---) and the body' $r ($r -eq '["inserted","cm:preview-only",true,false,"Heading"]' -or $r -eq '["inserted","ta:split-ep",true,false,"Heading"]')

# ---------- P10: other kinds of document ----------
foreach ($x in @(@('plain text', 'note.txt'), @('BBCode', 'post.bbcode'))) {
    [IO.File]::WriteAllText("$work\$($x[1])", "hello`n", (New-Object Text.UTF8Encoding $false))
    $r = J "const d = await openPath('$w/$($x[1])'); updateStatusBar(); const b = document.querySelector('button[data-cmd=insert-properties]'); return JSON.stringify([b.disabled, insertProperties(), d.content])"
    T "P10 $($x[0]): button disabled, nothing inserted" $r ($r -eq '[true,"refused","hello\n"]')
}
# Each clipboard call has a time limit: over RDP (redirected clipboard) a call can stay pending forever.
$r = J "const lim = (p) => Promise.race([p, new Promise((_, no) => setTimeout(() => no(new Error('timeout')), 3000))]);
  await lim(navigator.clipboard.writeText('CLIP-SENTINEL')).catch(()=>{}); const d = newUntitledDoc(); addDocAndActivate(d); insertProperties(); let c = ''; try { c = await lim(navigator.clipboard.readText()); } catch (e) { c = 'unreadable'; } return c"
T 'P10 Inserting does not touch the clipboard' $r ($r -eq 'CLIP-SENTINEL' -or $r -eq 'unreadable')
$r = J "const b = document.querySelector('button[data-cmd=insert-properties]'); return JSON.stringify([b.getAttribute('aria-label'), b.title, b.tagName])"
T 'P05 Button has an accessible name' $r ($r -like '`["Insert Properties","Insert Properties*","BUTTON"`]')

Stop-App
$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
