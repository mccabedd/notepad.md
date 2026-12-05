param([string]$Exe, [string]$OutDir, [int]$Width = 1200, [int]$Height = 760)
# Pack #1 screenshots: the Vault panel, its menus, search, bookmarks, the Outline view and the
# update banner, light and dark. A made-up demo Vault in the test folder is used, never real notes.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
function J([string]$js) { Eval "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()" }
New-Item -ItemType Directory -Force $OutDir | Out-Null
function Shot([string]$name) {
    Start-Sleep -Milliseconds 400
    $r = Cdp 'Page.captureScreenshot' @{ format = 'png' }
    [IO.File]::WriteAllBytes("$OutDir\$name.png", [Convert]::FromBase64String($r.result.data))
}
function Click([double]$x, [double]$y, [string]$button = 'left') {
    $b = $(if ($button -eq 'right') { 2 } else { 1 })
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $x; y = $y; button = $button; buttons = $b; clickCount = 1 } | Out-Null
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $x; y = $y; button = $button; buttons = 0; clickCount = 1 } | Out-Null
}

$V = "$sp\Demo Vault"
Remove-Item $V -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "$V\Projects\Website redesign", "$V\Projects\Garden", "$V\Journal\2026", "$V\Reference", "$V\Archive" | Out-Null
$files = @{
    'Inbox.md'                                 = "# Inbox`n`n- Call the plumber about the kitchen tap`n- Book the car service`n- Read the chapter on soil pH`n"
    'Projects\Website redesign\Plan.md'        = "# Website redesign`n`n## Goals`n`n- Faster pages`n- A clearer menu`n`n## Timeline`n`nDraft by March, launch in April.`n`n## Open questions`n`n- Which fonts?`n- Who writes the copy?`n"
    'Projects\Website redesign\Meeting notes.md' = "# Meeting notes`n`nAgreed on the colour palette. Next meeting on Friday.`n"
    'Projects\Garden\Planting list.md'         = "# Planting list`n`n- Tomatoes (soil pH 6.2 to 6.8)`n- Basil`n- Runner beans`n"
    'Journal\2026\2026-03-14.md'               = "# 14 March`n`nLong walk by the river. Planted the first tomatoes.`n"
    'Journal\2026\2026-03-15.md'               = "# 15 March`n`nRain all day. Read about soil pH and compost.`n"
    'Reference\Keyboard shortcuts.md'          = "# Keyboard shortcuts`n`n| Keys | Action |`n|---|---|`n| Ctrl+Shift+O | Outline |`n| Ctrl+F | Find |`n"
    'Reference\server.log'                     = "2026-03-14 10:00:01 INFO Started`n2026-03-14 10:00:02 WARN Slow disk`n"
    'Archive\Old ideas.txt'                    = "Some ideas from last year.`n"
}
foreach ($k in $files.Keys) { [IO.File]::WriteAllText("$V\$k", $files[$k], (New-Object Text.UTF8Encoding $false)) }
$VJ = $V.Replace('\', '\\')

# A newer release, so the yellow banner can be shown (a local file; nothing is downloaded).
$rel = "$sp\shots-release"; New-Item -ItemType Directory -Force $rel | Out-Null
[IO.File]::WriteAllText("$rel\release.json", (@{ tag_name = 'v99.0.0'; html_url = 'https://example.invalid/'; body = "## What's new`n`n- Example notes"; assets = @() } | ConvertTo-Json -Depth 5))
$env:NOTEPADMD_UPDATE_URL = 'file:///' + ("$rel\release.json").Replace('\', '/')
Start-App $Exe $null
Remove-Item Env:NOTEPADMD_UPDATE_URL
Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $Width; height = $Height; deviceScaleFactor = 1; mobile = $false } | Out-Null
Cdp 'Emulation.setFocusEmulationEnabled' @{ enabled = $true } | Out-Null
$wait = "const until = async (f, ms=5000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,30)); return await f(); };"
$rowAt = "const rowOf = (p) => [...document.querySelectorAll('#vault-body .vault-row[data-key]')].find(e=>e.dataset.key===vkey(p));"

J "$wait setNav(true,'vault'); vaultSetRoot('$VJ'); await until(()=>vault.state==='ok'); for (const p of ['Projects','Projects\\Website redesign','Journal','Journal\\2026']) { const n=vault.nodes.get(vkey('$VJ\\'+p)); await vaultSetExpanded(n,true); await until(()=>n.children); } await openPath('$VJ\\Projects\\Website redesign\\Plan.md'); vaultToggleBookmark('$VJ\\Projects\\Garden', true); vaultToggleBookmark('$VJ\\Inbox.md', false); return 1" | Out-Null

foreach ($theme in 'light', 'dark') {
    J "themeOverride='$theme'; applyTheme(); hideContextMenu(); document.getElementById('update-banner').classList.add('hidden'); setNav(true,'vault'); return 1" | Out-Null
    Shot "$theme-1-vault"
    $p = (J "$rowAt const r=rowOf('$VJ\\Projects\\Website redesign\\Plan.md').getBoundingClientRect(); return JSON.stringify({x:r.left+60,y:r.top+r.height/2})") | ConvertFrom-Json
    Click $p.x $p.y 'right'
    Shot "$theme-2-file-menu"
    J "hideContextMenu(); return 1" | Out-Null
    $p = (J "$rowAt const r=rowOf('$VJ\\Journal').getBoundingClientRect(); return JSON.stringify({x:r.left+60,y:r.top+r.height/2})") | ConvertFrom-Json
    Click $p.x $p.y 'right'
    Shot "$theme-3-folder-menu"
    J "hideContextMenu(); return 1" | Out-Null
    J "$wait document.querySelector('#vault-mode-contents').click(); const q=document.getElementById('vault-query'); q.value='soil pH'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return 1" | Out-Null
    Shot "$theme-4-content-search"
    J "$wait document.querySelector('#vault-mode-names').click(); const q=document.getElementById('vault-query'); q.value='plan'; await vaultRunSearch(); await until(()=>!vault.search.running && vault.search.done); return 1" | Out-Null
    Shot "$theme-5-name-search"
    J "vaultClearSearch(); setNav(true,'outline'); return 1" | Out-Null
    Shot "$theme-6-outline"
    J "setNav(true,'vault'); document.getElementById('update-banner').classList.remove('hidden'); return 1" | Out-Null
    Shot "$theme-7-update-banner"
}
J "themeOverride='light'; applyTheme(); setNav(false); return 1" | Out-Null
Shot "light-8-panel-closed"
Stop-App
Remove-Item $V, $rel -Recurse -Force -ErrorAction SilentlyContinue
"Saved to $OutDir"
