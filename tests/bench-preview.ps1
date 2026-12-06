param([string]$ExeA, [string]$ExeB, [int]$Trials = 3, [string]$Out = '')
# Pack #4 (Requirement C): Markdown preview cost, A/B.
# For each exe and each fixture, a fresh app opens the note in Split view, then:
#   render  = median of 7 timed renderPreview(doc) calls (the synchronous part: lex, map, sanitise, attach)
#   sync    = median of 5 timed syncFromPreview() calls after a one-character DOM edit at the end of
#             the first paragraph (v2.1.5: whole-document Turndown; v2.1.6: block write-back).
#             On a note v2.1.5 shows read-only, v2.1.5 has no write-back: reported as n/a.
# Fixtures are deterministic and are written to the test folder only.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
function J([string]$js) { Eval "(async () => { const run = (async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })(); return await Promise.race([run, new Promise(r => setTimeout(() => r('TIMEOUT 120s'), 120000))]); })()" }
$fx = "$sp\bench-preview"; New-Item -ItemType Directory -Force $fx | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
function Make-Md([string]$name, [int]$kb, [bool]$strict) {
    $sb = New-Object Text.StringBuilder
    if ($strict) { [void]$sb.Append("---`ntitle: Bench`ntags: [a, b]`n---`n") }
    $i = 0
    while ($sb.Length -lt $kb * 1024) {
        $i++
        $link = if ($strict) { " see [[Note $i|label $i]]" } else { " see [link $i](http://example.com/$i)" }
        [void]$sb.Append("## Section $i`n`nParagraph $i with *emphasis*, **strong**, ``code`` and$link. Lorem ipsum dolor sit amet, consectetur adipiscing elit.`n`n- item one $i`n- item two $i`n`n| a | b |`n|---|---|`n| $i | x |`n`n")
    }
    $p = "$fx\$name"; [IO.File]::WriteAllBytes($p, $utf8.GetBytes($sb.ToString())); return $p
}
$fixtures = @(
    @{ n = 'plain-300KB.md'; p = (Make-Md 'plain-300KB.md' 300 $false) },
    @{ n = 'yaml-wiki-300KB.md'; p = (Make-Md 'yaml-wiki-300KB.md' 300 $true) },
    @{ n = 'plain-900KB.md'; p = (Make-Md 'plain-900KB.md' 900 $false) }
)
$exes = @(@{ k = 'A'; e = $ExeA }, @{ k = 'B'; e = $ExeB })
$lines = @()
foreach ($x in $exes) { $h = (Get-FileHash $x.e).Hash.Substring(0, 12); $lines += "exe $($x.k): $($x.e) $h" }
$rows = @()
for ($t = 0; $t -lt $Trials; $t++) {
    $order = if ($t % 2) { @($exes[1], $exes[0]) } else { $exes }
    foreach ($x in $order) {
        foreach ($f in $fixtures) {
            Start-App $x.e $null
            $pj = $f.p -replace '\\', '\\'
            $r = J @"
const med = (a) => { a = a.slice().sort((x, y) => x - y); return a[a.length >> 1]; };
const d = await openPath('$pj'); setLayoutMode('split-ep'); await new Promise(r => setTimeout(r, 1500));
const rt = []; for (let i = 0; i < 7; i++) { const t0 = performance.now(); renderPreview(d); rt.push(performance.now() - t0); await new Promise(r => setTimeout(r, 50)); }
const ro = preview.getAttribute('contenteditable') === 'false';
const st = [];
if (!ro) for (let i = 0; i < 5; i++) {
  const p = [...preview.querySelectorAll('p')].find(e => e.textContent.startsWith('Paragraph')); const w = document.createTreeWalker(p, NodeFilter.SHOW_TEXT); const n = w.nextNode();
  n.data = n.data + 'Q'; const t0 = performance.now(); syncFromPreview(); st.push(performance.now() - t0); await new Promise(r => setTimeout(r, 100));
}
const ok = ro || (d.content.match(/Q/g) || []).length === 5;
return JSON.stringify({ render: Math.round(med(rt)), sync: st.length ? +med(st).toFixed(1) : null, ro, ok, chars: d.content.length });
"@
            Stop-App
            $o = try { $r | ConvertFrom-Json } catch { $null }
            $lines += "  $($x.k) $($f.n) #$t -> $r"
            if ($o) { $rows += [pscustomobject]@{ Exe = $x.k; Fixture = $f.n; Render = $o.render; Sync = $o.sync; ReadOnly = $o.ro; Ok = $o.ok } }
        }
    }
}
$lines += ''
foreach ($g in ($rows | Group-Object Exe, Fixture)) {
    $rs = @($g.Group.Render | Sort-Object); $ss = @($g.Group | Where-Object { $null -ne $_.Sync } | ForEach-Object { $_.Sync } | Sort-Object)
    $lines += '{0,-34} N={1} render med {2,5} ms   sync med {3,7}   read-only {4}   edit correct {5}' -f $g.Name, $g.Count, $rs[[math]::Floor($rs.Count / 2)], $(if ($ss.Count) { "$($ss[[math]::Floor($ss.Count / 2)]) ms" } else { 'n/a' }), ($g.Group[0].ReadOnly), (-not ($g.Group.Ok -contains $false))
}
$lines | ForEach-Object { $_ }
if ($Out) { $lines | Set-Content -Encoding UTF8 $Out }
