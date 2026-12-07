param([Parameter(Mandatory)][string]$Out)
# Deterministic Pack #4 fixtures, made at test time in a disposable folder (never in real notes).
#   $Out\vault\...      a small Vault for wiki-link navigation (non-ASCII names, duplicates, a
#                       junction to a folder outside the Vault, a folder named like a note)
#   $Out\outside\...    the folder the junction points to (must never be opened by a wiki link)
#   $Out\bytes\...      byte-oracle files: each has the ASCII marker MARK, after which tests insert "!"
# Same input, same bytes: no clocks, no randomness. Non-ASCII is written with [char] codes so this
# file's own encoding does not matter.
$ErrorActionPreference = 'Stop'
function C([int[]]$cps) { -join ($cps | ForEach-Object { [char]::ConvertFromUtf32($_) }) }
$e = C 0xE9; $u = C 0xFC; $i = C 0xEF; $smile = C 0x1F600; $cyr = C 0x41F, 0x440, 0x438, 0x432, 0x435, 0x442
$utf8 = New-Object Text.UTF8Encoding($false)

function Put([string]$rel, [string]$text) {
    $p = Join-Path $Out $rel
    New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
    [IO.File]::WriteAllText($p, $text, $utf8)
}
function PutBytes([string]$rel, [byte[]]$bytes) {
    $p = Join-Path $Out $rel
    New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
    [IO.File]::WriteAllBytes($p, $bytes)
}

if (Test-Path -LiteralPath $Out) { throw "Out folder already exists: $Out (use a fresh disposable folder)" }
New-Item -ItemType Directory $Out | Out-Null

# ---------- the Vault ----------
$home_ = @"
# Home

Plain: [[Plan]] alias: [[Plan|My plan]] nested: [[Projects/Sub/Deep]] twin: [[Twin]] missing: [[Nope]]

Headings: [[Plan#Steps]] [[Plan#No such heading]] [[#Local two]] [[Dup#Same]] block: [[Plan#^blk1]]

Unicode: [[Caf$e $($u)n$($i) $smile]] [[$cyr]] escape: [[Out/Secret]] dot: [[./Plan]] folder: [[Folder]]

Inert: \[[Literal]] ``[[Code]]`` ![[Embed]]

``````
[[Fenced]]
``````

<span class="wikilink wikilink-live" data-wiki="00000000000000000000000000000000:0" role="link" tabindex="0">Forged</span>

## Local one

text

## Local two

end
"@
Put 'vault\Home.md' ($home_ -replace "`r`n", "`n")
Put 'vault\Projects\Plan.md' "# Plan`n`n## Intro`n`nx`n`n## Steps`n`n1. one`n"
Put 'vault\Projects\Sub\Deep.md' "# Deep`n"
Put 'vault\Projects\Twin.md' "# Twin in Projects`n"
Put 'vault\Archive\Twin.md' "# Twin in Archive`n"
Put 'vault\Dup.md' "# Dup`n`n## Same`n`na`n`n## Same`n`nb`n"
# v2.1.8: a tagged note opens in Preview Only, so [[TagPlan#Steps]] exercises the Preview Only heading jump.
Put 'vault\Tagged\TagPlan.md' "---`ntags: [plan]`n---`n# Tag plan`n`n## Intro`n`nx`n`n## Steps`n`n1. one`n"
Put 'vault\Tagged\TagHome.md' "# Tag home`n`nGo: [[TagPlan#Steps]]`n"
Put "vault\Notes\Caf$e $($u)n$($i) $smile.md" "# Unicode name`n"
Put "vault\Notes\$cyr.md" "# Cyrillic name`n"
New-Item -ItemType Directory -Force (Join-Path $Out 'vault\Folder.md') | Out-Null   # a folder, not a note
Put 'outside\Secret.md' "# SECRET outside the Vault`n"
Put 'outside\Plan.md' "# Outside Plan (must never open)`n"
$j = Join-Path $Out 'vault\Out'
cmd /c mklink /J "`"$j`"" "`"$(Join-Path $Out 'outside')`"" | Out-Null
if (-not (Test-Path -LiteralPath $j)) { throw 'junction not created' }

# ---------- byte oracles ----------
# Each body has MARK once; the tests insert "!" right after it. The expected bytes are computed by
# the test from the file's own encoding (see Expected-Insert in test-pack4.ps1).
$ctl = (C 0x07) + (C 0x0B) + (C 0x0C) + (C 0x1B) + '[31m' + (C 0x7F)
$body = "Line one$smile`r`nMARK is here: caf$e $cyr`r`ncontrols:$ctl|end`r`nlast`r`n"
PutBytes 'bytes\utf8-crlf-controls.md' $utf8.GetBytes($body)
PutBytes 'bytes\utf8-bom-nonbmp.md' ([byte[]](0xEF, 0xBB, 0xBF) + $utf8.GetBytes($body))
PutBytes 'bytes\utf16le-bom.txt' ([byte[]](0xFF, 0xFE) + [Text.Encoding]::Unicode.GetBytes($body))
PutBytes 'bytes\utf16be-bom.txt' ([byte[]](0xFE, 0xFF) + [Text.Encoding]::BigEndianUnicode.GetBytes($body))
$ansi = "Caf$e na$($i)ve r$($e)sum$e`nMARK $(C 0x2018)quoted$(C 0x2019) $(C 0x20AC)5`n"
PutBytes 'bytes\cp1252.txt' ([Text.Encoding]::GetEncoding(1252).GetBytes($ansi))
# C1 controls and Unicode line/paragraph separators: not line breaks for this app's line map.
$sep = "a$(C 0x85)b$(C 0x2028)c$(C 0x2029)d`nMARK zero$(C 0x200B)width$(C 0xFEFF)bom-in-text`n"
PutBytes 'bytes\unicode-separators.md' $utf8.GetBytes($sep)
# Mixed endings with no ending on the last line.
PutBytes 'bytes\mixed-noeol.md' $utf8.GetBytes("crlf`r`nlf`ncr`rMARK`r`nno newline at end")
'ok'
