param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# v2.4.0 Stage 5 usability supplement (UI-01..04, KB-01..07, HELP-01..05), end to end through the
# real window: the Open File toolbar button, the Vault (Ctrl+Shift+J) and AI Assistant
# (Ctrl+Shift+I) sidebar shortcuts sent as OS keyboard input, and the Help window's Keyboard
# shortcuts tables in both themes. A local listener stands in for the provider and counts every
# request, so "opening the AI panel sends nothing" is measured, not assumed. Works on the release
# build; the provider override (NOTEPADMD_AI_FIXTURE_URL) only takes effect in a test build, so on
# a release build the zero-request checks still hold but prove less (noted in the output).
# All files are synthetic.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 30000))])" }

$data = "$sp\appdata"
$work = "$sp\work-v240s5"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$enc = New-Object Text.UTF8Encoding($false)
function W([string]$p, [string]$t) { New-Item -ItemType Directory (Split-Path $p) -Force | Out-Null; [IO.File]::WriteAllText($p, $t, $enc) }
W "$work\doc.md" "# Stage 5`r`n`r`nZQS5DOC body text`r`n"
W "$work\vault\Notes\a.md" "# A`r`n`r`nZQS5VAULT note`r`n"
$Vjs = "$work\vault".Replace('\', '\\')
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", "$data\ai-history.json", "$data\ai-usage.json", "$data\ai-provenance.key", "$data\ai-memory-ledger.json")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
$SENT = 'sk-TESTSENTINEL-c0c0a11e-ai-stage5-0000000000'

# A listener that logs every request (method and path) and answers models lists; nothing else.
$mockLog = "$work\mock.log"
function Mock-Lines { if (Test-Path $mockLog) { @(Get-Content $mockLog | Where-Object { $_ }) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline }
$port = Get-Random -Minimum 20000 -Maximum 40000
Mock-Reset
$job = Start-Job -ArgumentList $port, $mockLog -ScriptBlock {
    param($port, $log)
    $l = New-Object Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$port/")
    $l.Start()
    while ($l.IsListening) {
        $c = $l.GetContext()
        [IO.File]::AppendAllText($log, "$($c.Request.HttpMethod) $($c.Request.Url.AbsolutePath)`n")
        $b = [Text.Encoding]::UTF8.GetBytes('{"object":"list","data":[{"id":"mock-model","object":"model"}]}')
        $c.Response.ContentType = 'application/json'
        $c.Response.OutputStream.Write($b, 0, $b.Length)
        $c.Response.Close()
    }
}
for ($i = 0; $i -lt 40; $i++) { try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 } }
Mock-Reset

$wait = "const until = async (f, ms=8000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms)); const E = (id) => document.getElementById(id);"
$set = "const setVal = async (id, v) => { const el = E(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = E(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { E(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$st = "const aiOpen = () => !E('ai-panel').classList.contains('hidden'); const vOpen = () => !!(settings.navOpen && settings.navView === 'vault'); const aiS = () => [aiOpen(), E('tb-ai').getAttribute('aria-pressed') === String(aiOpen()), settings.aiOpen === aiOpen()].join(','); const vS = () => [vOpen(), !E('nav').classList.contains('hidden') === vOpen()].join(',');"
$P = "$wait $set $st"
function Combo([string]$c) { Send-Combo $c; Start-Sleep -Milliseconds 350 }

# Help window over DevTools (as in test-help.ps1).
function Help-Targets {
    $hp = $(if ($env:NOTEPADMD_TEST_PORT) { [int]$env:NOTEPADMD_TEST_PORT } else { 9333 })
    @((Invoke-RestMethod "http://127.0.0.1:$hp/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.url -match '/help\.html' })
}
$script:hws = $null; $script:hid = 0
function Help-Connect {
    for ($i = 0; $i -lt 30; $i++) { $t = @(Help-Targets); if ($t.Count) { break }; Start-Sleep -Milliseconds 250 }
    if (-not $t.Count) { return $false }
    $script:hws = New-Object System.Net.WebSockets.ClientWebSocket
    $script:hws.ConnectAsync([Uri]$t[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
    return $true
}
function HCdp([string]$method, $params) {
    $script:hid++; $id = $script:hid
    $msg = @{ id = $id; method = $method; params = $params } | ConvertTo-Json -Depth 8 -Compress
    $b = [Text.Encoding]::UTF8.GetBytes($msg)
    $script:hws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
    $cts = New-Object Threading.CancellationTokenSource 20000
    try {
        while ($true) {
            $buf = New-Object byte[] 1048576; $sb = New-Object Text.StringBuilder
            do { $r = $script:hws.ReceiveAsync([ArraySegment[byte]]$buf, $cts.Token).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count)) } while (-not $r.EndOfMessage)
            $resp = $sb.ToString() | ConvertFrom-Json
            if ($resp.id -eq $id) { return $resp }
        }
    } catch { return $null }
}
function HJ([string]$js) {
    $r = HCdp 'Runtime.evaluate' @{ expression = "(async () => { try { $js } catch (e) { return 'EXC ' + e.message; } })()"; returnByValue = $true; awaitPromise = $true }
    if (-not $r) { return 'NO REPLY' }
    if ($r.result.exceptionDetails) { return 'EXC ' + $r.result.exceptionDetails.text }
    return $r.result.result.value
}

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    Focus-App

    # ================= UI-01..04: Open File toolbar button =================
    # A fresh profile may start with the toolbar hidden (View > Toolbar, Ctrl+T): show it.
    $tbWas = J "const v = !toolbarEl.classList.contains('hidden'); setToolbarVisible(true); await new Promise(r => setTimeout(r, 300)); return v"
    Write-Host "Toolbar visible at start: $tbWas"
    $r = J "$P const tb = E('toolbar'); const b = tb.querySelector('button'); const u = tb.querySelector('[data-cmd=undo]'); const g = b.parentElement; const sep = g.nextElementSibling; const bs = b.querySelector('svg'), us = tb.querySelector('[data-cmd=hyperlink] svg'); return JSON.stringify([b.dataset.cmd, b.title, b.getAttribute('aria-label'), g.classList.contains('tb-group'), g.children.length, sep && sep.classList.contains('tb-sep'), sep && sep.nextElementSibling && sep.nextElementSibling.contains(u), bs.getAttribute('width') === us.getAttribute('width') && bs.getAttribute('height') === us.getAttribute('height') && bs.getAttribute('viewBox') === us.getAttribute('viewBox'), bs.getAttribute('aria-hidden')])"
    T 'U01 The first toolbar button is Open File, alone in the first group, then a separator, then Undo/Redo; tooltip and name "Open File (Ctrl+O)"; icon drawn like the other SVG icons (Insert Hyperlink: viewBox, size)' $r ($r -eq '["open-file","Open File (Ctrl+O)","Open File (Ctrl+O)",true,1,true,true,true,"true"]')
    $r = J "$P const b = E('toolbar').querySelector('[data-cmd=open-file]'), u = E('toolbar').querySelector('[data-cmd=hyperlink]'); const rb = b.getBoundingClientRect(), ru = u.getBoundingClientRect(); const cb = getComputedStyle(b), cu = getComputedStyle(u); const tbr = E('toolbar').getBoundingClientRect(); return JSON.stringify([rb.width > 10 && Math.round(rb.width) === Math.round(ru.width), Math.round(rb.height) === Math.round(ru.height), Math.abs(rb.top - ru.top) < 1, rb.right <= E('toolbar').querySelector('[data-cmd=undo]').getBoundingClientRect().left, rb.left - tbr.left < 16, cb.color === cu.color, cb.backgroundColor === cu.backgroundColor, !b.disabled])"
    T 'U02 Same size, row and colours as the other SVG icon buttons (Insert Hyperlink); left of Undo; at the far left of the toolbar; enabled' $r ($r -eq '[true,true,true,true,true,true,true,true]')
    # The native picker is the page's dialogApi.open: recorded and cancelled, as File > Open and Ctrl+O use it.
    $hook = "window.__opens = []; if (!window.__origOpen) window.__origOpen = dialogApi.open; dialogApi.open = async (o) => { window.__opens.push(JSON.stringify(o)); return null; };"
    $r = J "$P $hook const n0 = docs.length; E('toolbar').querySelector('[data-cmd=open-file]').click(); await until(() => __opens.length > 0, 3000); await pause(200); return JSON.stringify([__opens.length, docs.length === n0, JSON.parse(__opens[0]).multiple === true])"
    $byButton = J "return window.__opens[0]"
    Combo 'CTRL+O'
    $r2 = J "return JSON.stringify([window.__opens.length, window.__opens[1] === window.__opens[0]])"
    T 'U03 Clicking it opens the same native picker (same options) as Ctrl+O (OS keyboard input); cancelling opens nothing' "$r | $r2" ($r -eq '[1,true,true]' -and $r2 -eq '[2,true]')
    $r = J "$P document.querySelector('#toolbar [data-cmd=open-file]').focus(); await pause(50); const a = document.activeElement; return JSON.stringify([a.dataset.cmd, a.tabIndex >= 0])"
    Combo 'ENTER'
    $r2 = J "return window.__opens.length"
    T 'U04 Keyboard: the button takes focus and Enter opens the picker' "$r | opens=$r2" ($r -eq '["open-file",true]' -and $r2 -eq 3)
    [void](J "dialogApi.open = window.__origOpen; return 1")

    # ================= KB-01..03: Vault, Ctrl+Shift+J =================
    [void](J "$P vaultSetRoot('$Vjs'); await pause(600); return 1")
    [void](J "$P if (vOpen()) toggleVaultPanel(); await pause(300); editor.focus(); return 1")
    $w0 = J "return settings.navWidth"
    $seq = @()
    for ($i = 0; $i -lt 6; $i++) { Combo 'CTRL+SHIFT+J'; $seq += (J "$P return vS()") }
    $w1 = J "return settings.navWidth"
    $doc = J "return editor.value.includes('ZQS5DOC') && !editor.value.includes('J')"
    T 'K01 Ctrl+Shift+J (OS input) x6 from the editor: Vault opens and closes each time, state and panel agree; width kept; nothing typed' "$($seq -join ' ') | width $w0->$w1 | doc=$doc" (($seq -join ' ') -eq 'true,true false,true true,true false,true true,true false,true' -and $w0 -eq $w1 -and $doc -eq $true)

    # ================= KB-04..07: AI Assistant, Ctrl+Shift+I =================
    [void](J "$P editor.focus(); return 1")
    $off = @()
    for ($i = 0; $i -lt 2; $i++) { Combo 'CTRL+SHIFT+I'; $off += (J "$P return [aiChat.on, aiOpen(), E('tb-ai').hidden].join(',')") }
    $doc = J "return editor.value === editor.value && !editor.value.includes('I\n') && editor.value.includes('ZQS5DOC')"
    T 'K02 AI turned off (default): Ctrl+Shift+I does nothing (no panel, button hidden, nothing typed), no requests' "$($off -join ' ') | doc=$doc | requests=$(@(Mock-Lines).Count)" (($off -join ' ') -eq 'false,false,true false,false,true' -and $doc -eq $true -and @(Mock-Lines).Count -eq 0)

    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', 'openai'); if ((ai.view.keys || {}).openai !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', 'mock-model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, aiChat.on, E('tb-ai').hidden].join('|')"
    T 'K03 Setup: AI on with the fake provider and a key (Settings closed); the sidebar button shows' $r ($r -eq 'true|openai|true|false')
    Mock-Reset
    $tt = J "$P return [E('tb-ai').title, E('tb-ai').getAttribute('aria-label')].join('|')"
    T 'K04 The AI button''s tooltip and name give the shortcut' $tt ($tt -eq 'AI Assistant (Ctrl+Shift+I)|AI Assistant (Ctrl+Shift+I)')

    [void](J "$P if (aiOpen()) aiTogglePanel(); await pause(300); editor.focus(); return 1")
    $aw0 = J "return settings.aiWidth"
    Combo 'CTRL+SHIFT+I'
    $first = J "$P return [aiOpen(), document.activeElement.id].join(',')"
    [void](J "$P E('ai-input').value = 'ZQS5DRAFT keep me'; E('ai-input').dispatchEvent(new Event('input')); return 1")
    $seq = @()
    for ($i = 0; $i -lt 7; $i++) { Combo 'CTRL+SHIFT+I'; $seq += (J "$P return aiS()") }
    $after = J "$P return JSON.stringify([E('ai-input').value, settings.aiWidth, aiChat.req ? 'busy' : 'idle', (aiChat.conv && aiChat.conv.messages || []).length])"
    $exp = @('false,true,true', 'true,true,true', 'false,true,true', 'true,true,true', 'false,true,true', 'true,true,true', 'false,true,true') -join ' '
    T 'K05 Ctrl+Shift+I (OS input) from the editor opens the panel with the composer focused; 7 more presses close/open/close..., aria-pressed and the saved state agree' "$first | $($seq -join ' ')" ($first -eq 'true,ai-input' -and ($seq -join ' ') -eq $exp)
    T 'K06 Toggling keeps the draft, the width and the conversation; nothing is sent; zero provider requests' "$after | width0=$aw0 | requests=$(@(Mock-Lines).Count)" ($after -eq "[`"ZQS5DRAFT keep me`",$aw0,`"idle`",0]" -and @(Mock-Lines).Count -eq 0)

    # Focus contexts: preview, the find bar, the composer itself, the Vault tree.
    $ctx = @()
    [void](J "$P setLayoutMode('split-ep'); await pause(400); return 1")
    [void](J "$P if (aiOpen()) aiTogglePanel(); await pause(200); const p = E('preview'); p.focus(); return document.activeElement.id")
    Combo 'CTRL+SHIFT+I'; $ctx += 'preview:' + (J "$P return aiOpen()")
    Combo 'CTRL+SHIFT+I'; $ctx += (J "$P return aiOpen()")
    [void](J "$P openFindBar(false); await pause(300); return document.activeElement.id")
    $fid = J "return document.activeElement.id"
    Combo 'CTRL+SHIFT+I'; $ctx += "find($fid):" + (J "$P return aiOpen()")
    [void](J "$P E('ai-input').focus(); return 1")
    Combo 'CTRL+SHIFT+I'; $ctx += 'composer:' + (J "$P return aiOpen()")
    [void](J "$P if (!vOpen()) toggleVaultPanel(); await pause(400); E('vault-body').focus(); return 1")
    Combo 'CTRL+SHIFT+I'; $ctx += 'vault:' + (J "$P return [aiOpen(), vOpen()].join('+')")
    Combo 'CTRL+SHIFT+I'; $ctx += (J "$P return aiOpen()")
    T 'K07 Focus contexts: works from the preview, the find bar, the composer (closes) and the Vault tree (both panels stay usable); zero requests' "$($ctx -join ' ') | requests=$(@(Mock-Lines).Count)" (($ctx -join ' ') -match '^preview:true false find\([^)]*\):true composer:false vault:true\+true false$' -and @(Mock-Lines).Count -eq 0)

    # Turned off again: the shortcut stops, the panel closes.
    $r = J "$P if (!aiOpen()) aiTogglePanel(); await pause(200); openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', false); closeSettings(); await pause(400); return [aiChat.on, aiOpen(), E('tb-ai').hidden].join(',')"
    Combo 'CTRL+SHIFT+I'
    $r2 = J "$P return aiOpen()"
    T 'K08 AI turned off with the panel open: it closes and Ctrl+Shift+I no longer opens it; zero requests' "$r | $r2 | requests=$(@(Mock-Lines).Count)" ($r -eq 'false,false,true' -and $r2 -eq $false -and @(Mock-Lines).Count -eq 0)

    # ================= HELP-01..05 =================
    [void](J "openHelp(); return 1")
    if (Help-Connect) {
        [void](HJ "await new Promise((r) => document.readyState === 'complete' ? r() : addEventListener('load', r)); return 1")
        $r = HJ "const s = document.getElementById('keys'); const hs = [...s.querySelectorAll('h3')].map(h => h.textContent); const ts = [...s.querySelectorAll('table')]; const heads = ts.every(t => [...t.querySelectorAll('thead th')].map(x => x.textContent).join('|') === 'Shortcut|Action'); const twoCol = ts.every(t => [...t.querySelectorAll('tbody tr')].every(r => r.children.length === 2)); return JSON.stringify([hs.join('|'), ts.length, heads, twoCol, s.querySelectorAll('tbody tr').length])"
        T 'H01 Keyboard shortcuts: eight categories, each a two-column Shortcut/Action table' $r ($r -match '^\["Files and tabs\|Editing\|View and panels\|Find and navigate\|Advanced Find pane\|Vault panel\|AI Assistant panel\|Menus and dialogs",8,true,true,\d+\]$')
        $r = HJ "const t = document.getElementById('keys').textContent; return ['Ctrl+Shift+I', 'Ctrl+Shift+J', 'Ctrl+O', 'Ctrl+U', 'Ctrl+Shift+Z', 'Ctrl+Alt+S', 'Shift+F10'].map(k => t.includes(k)).join(',') + '|' + /AI Assistant is turned on/.test(t) + '|' + /folder button/.test(t)"
        T 'H02 It lists the new and inherited shortcuts (AI with its on-only note, Vault, Open File and its button, editor undo-selection and redo, save all, menu key)' $r ($r -eq 'true,true,true,true,true,true,true|true|true')
        $r = HJ "const a = document.querySelector('nav a[href=""#keys""]'); a.click(); await new Promise(r => setTimeout(r, 200)); return [!!a, location.hash].join('|')"
        T 'H03 The contents link reaches it' $r ($r -eq 'true|#keys')
        # Both themes: Help takes the main window's theme (help.rs npHelpSetTheme); set each and measure the contrast of table text and kbd.
        $lum = "const L = (c) => { const m = c.match(/[\d.]+/g).map(Number); const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }; return 0.2126 * f(m[0]) + 0.7152 * f(m[1]) + 0.0722 * f(m[2]); }; const bgOf = (el) => { while (el) { const b = getComputedStyle(el).backgroundColor; if (b && !/rgba\(0, 0, 0, 0\)|transparent/.test(b)) return b; el = el.parentElement; } return 'rgb(255, 255, 255)'; }; const cr = (el) => { const a = L(getComputedStyle(el).color), b = L(bgOf(el)); return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05); };"
        $themes = @()
        foreach ($sch in 'light', 'dark') {
            [void](HJ "window.npHelpSetTheme('$sch'); return 1")
            Start-Sleep -Milliseconds 300
            $themes += "$sch=" + (HJ "$lum const s = document.getElementById('keys'); const td = s.querySelector('tbody td:last-child'), k = s.querySelector('kbd'), th = s.querySelector('th'); return [cr(td), cr(k), cr(th)].map(x => x.toFixed(1)).join('/') + ':' + getComputedStyle(document.body).backgroundColor")
        }
            $ok = $true; $bgs = @()
        foreach ($t in $themes) { if ($t -match '=([\d.]+)/([\d.]+)/([\d.]+):(.*)$') { if ([double]$Matches[1] -lt 4.5 -or [double]$Matches[2] -lt 4.5 -or [double]$Matches[3] -lt 4.5) { $ok = $false }; $bgs += $Matches[4] } else { $ok = $false } }
        T 'H04 Light and dark: table text, kbd and headers keep at least 4.5:1 contrast; the backgrounds differ' ($themes -join ' ; ') ($ok -and $bgs.Count -eq 2 -and $bgs[0] -ne $bgs[1])
        $shots = "$PSScriptRoot\..\docs\v240-stage5-shots"
        New-Item -ItemType Directory $shots -Force | Out-Null
        foreach ($sch in 'light', 'dark') {
            [void](HJ "window.npHelpSetTheme('$sch'); return 1")
            [void](HJ "document.getElementById('keys-view').scrollIntoView(); return 1")
            Start-Sleep -Milliseconds 300
            $s = HCdp 'Page.captureScreenshot' @{ format = 'png' }
            if ($s -and $s.result.data) { [IO.File]::WriteAllBytes("$shots\help-keys-$sch.png", [Convert]::FromBase64String($s.result.data)) }
        }
            try { $script:hws.Dispose() } catch {}
    } else {
        T 'H01 Help window reachable over DevTools' 'no help target' $false
    }

    # Main window in both themes: the Open File button keeps the toolbar's colours.
    $th = @()
    foreach ($i in 1..2) {
        $th += (J "$P toggleTheme(); await pause(450); const b = document.querySelector('#toolbar [data-cmd=open-file]'), u = document.querySelector('#toolbar [data-cmd=hyperlink]'); const cb = getComputedStyle(b), cu = getComputedStyle(u); return [document.documentElement.getAttribute('data-theme'), cb.color === cu.color, getComputedStyle(b.querySelector('path')).stroke === getComputedStyle(u.querySelector('path')).stroke].join(',')")
        $tn = J "return document.documentElement.getAttribute('data-theme')"
        $sh = Cdp 'Page.captureScreenshot' @{ format = 'png'; clip = @{ x = 0; y = 0; width = 900; height = 110; scale = 1 } }
        if ($sh.result.data) { New-Item -ItemType Directory "$PSScriptRoot\..\docs\v240-stage5-shots" -Force | Out-Null; [IO.File]::WriteAllBytes("$PSScriptRoot\..\docs\v240-stage5-shots\toolbar-$tn.png", [Convert]::FromBase64String($sh.result.data)) }
    }
    T 'U05 Both themes: the Open File icon uses the same colour and stroke as Insert Hyperlink' ($th -join ' ; ') (@($th | Where-Object { $_ -match ',true,true$' }).Count -eq 2 -and ($th -join ' ') -match 'dark' -and ($th -join ' ') -match 'light')

    T 'doc.md on disk is unchanged (nothing saved)' '' ((Get-Content "$work\doc.md" -Raw) -match 'ZQS5DOC body text')
    T 'Zero provider requests over the whole run after setup' "requests=$(@(Mock-Lines).Count) exe=$(Split-Path $Exe -Leaf)" (@(Mock-Lines).Count -eq 0)
    Stop-App
} finally {
    try { Stop-App } catch {}
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
