param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant v2.3.0, refinement Stage A, through the real window. Needs a test build (features
# ai-fixture,test-hooks): the provider hosts are replaced by a fake provider on this PC (an
# HttpListener on 127.0.0.1). No request leaves the PC. Files and keys are synthetic.
#   F:  neutral focus on the message box and the context chip (REF-02/04), light, dark, forced colours
#   B:  the user bubble colour, its text, links, code and selection (REF-03)
#   T:  context typography (REF-05): 11px value, options and explanation; 13px Vault query and Find
#   R:  the resize handle (REF-06/07): position, pointer drag, bounds, Escape and pointercancel,
#       keyboard, double-click, focus and text kept, emulated high DPI, temporary clamps, collapse,
#       restart, malformed saved values, export and Reset
#   E:  no intro paragraph, no permanent Web note, the Web tooltip and description agree (REF-08/10)
#   S:  status bar tooltips and fit at 480px (REF-22)
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 45000))])" }

$data = "$sp\appdata"
$work = "$sp\work-ai230sA"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$shots = "$sp\results\stageA"
Remove-Item $shots -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $shots -Force | Out-Null
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", "$data\ai-history.json", "$data\ai-usage.json")
foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue }
$SENT = 'sk-TESTSENTINEL-v230-stageA-000000000000000'
$enc = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$work\doc.md", "# Start`r`n`r`nSynthetic start document.`r`n", $enc)
[IO.File]::WriteAllText("$work\bad.json", "{ `"a`": 1, }`r`n", $enc)
$Wjs = $work.Replace('\', '\\')

$port = Get-Random -Minimum 20000 -Maximum 40000
$job = Start-Job -ArgumentList $port -ScriptBlock {
    param($port)
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$port/")
    $l.Start()
    $deadline = (Get-Date).AddMinutes(20)
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $c = $t.Result
        $q = $c.Request
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream); [void]$sr.ReadToEnd(); $sr.Dispose() }
        $r = $c.Response
        try {
            if ($q.Url.AbsolutePath -like '*/responses') {
                $r.ContentType = 'text/event-stream'
                $s = "event: response.output_text.delta`ndata: {`"type`":`"response.output_text.delta`",`"delta`":`"Mock reply with a [link](https://ex.example/).`"}`n`n" +
                     "event: response.completed`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`",`"usage`":{`"input_tokens`":10,`"output_tokens`":5}}}`n`n"
            } else {
                $r.ContentType = 'application/json'
                $s = '{"object":"list","data":[{"id":"mock-model","object":"model"}]}'
            }
            $b = [Text.Encoding]::UTF8.GetBytes($s)
            $r.OutputStream.Write($b, 0, $b.Length)
        } catch {}
        try { $r.Close() } catch {}
    }
    $l.Stop()
}
for ($i = 0; $i -lt 40; $i++) {
    try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 }
}

$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$base = "const E = (id) => document.getElementById(id); const send = async (text) => { const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=20000) => until(() => !aiChat.req, ms); const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(400); } }; const cs = (el, p) => getComputedStyle(el, p || null); const rb = (el) => el.getBoundingClientRect(); const ta = () => E('ai-input'); const taH = () => Math.round(rb(ta()).height); const theme = async (t) => { themeOverride = t; applyTheme(); await pause(300); };"
# Contrast ratio of two CSS rgb() colours (WCAG relative luminance).
$cr = "const lum = (c) => { const m = c.match(/[\d.]+/g).slice(0, 3).map(Number).map(v => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }); return 0.2126 * m[0] + 0.7152 * m[1] + 0.0722 * m[2]; }; const ratio = (a, b) => { const x = lum(a), y = lum(b); return Math.round(((Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05)) * 100) / 100; };"
$P = "$wait $set $base $cr"

function Setup-Ai {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', 'openai'); if ((ai.view.keys || {})['openai'] !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', 'gpt-5-mini'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, aiChat.on].join('|')"
}
function Shot([string]$name) {
    $r = J "const r = document.getElementById('ai-panel').getBoundingClientRect(); return JSON.stringify({ x: r.left, y: r.top, width: r.width, height: r.height, scale: 1 })"
    $p = @{ format = 'png' }
    if ($r -notlike 'EXC*') { $p.clip = ($r | ConvertFrom-Json) }
    $s = Cdp 'Page.captureScreenshot' $p
    if ($s.result.data) { [IO.File]::WriteAllBytes("$shots\$name.png", [Convert]::FromBase64String($s.result.data)) }
}
# Real pointer input (CDP mouse events, so pointer capture is the browser's own).
function Mouse([string]$type, [double]$x, [double]$y, [int]$buttons = 1) {
    $p = @{ type = $type; x = $x; y = $y; button = 'left'; buttons = $buttons; clickCount = 1 }
    if ($type -eq 'mouseMoved') { $p.button = $(if ($buttons) { 'left' } else { 'none' }) }
    Cdp 'Input.dispatchMouseEvent' $p | Out-Null
}
function GripXY { (J "const r = document.getElementById('ai-grip').getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])") | ConvertFrom-Json }
function Drag([double]$dy, [switch]$NoRelease) {
    $g = GripXY
    Mouse 'mouseMoved' $g[0] $g[1] 0
    Mouse 'mousePressed' $g[0] $g[1]
    $steps = 6
    for ($i = 1; $i -le $steps; $i++) { Mouse 'mouseMoved' $g[0] ($g[1] + $dy * $i / $steps); Start-Sleep -Milliseconds 30 }
    if (-not $NoRelease) { Mouse 'mouseReleased' $g[0] ($g[1] + $dy) 0 }
    return $g
}
function Key([string]$key, [string]$code, [int]$vk, [int]$mod = 0) {
    Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = $mod } | Out-Null
    Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = $mod } | Out-Null
    Start-Sleep -Milliseconds 120
}
function Metrics([int]$w, [int]$h, [double]$dpr = 1) { Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = $h; deviceScaleFactor = $dpr; mobile = $false } | Out-Null; Start-Sleep -Milliseconds 500 }
function NoMetrics { Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null; Start-Sleep -Milliseconds 500 }
$sess = "$data\session.json"
function SavedPref { $m = [regex]::Match([IO.File]::ReadAllText($sess), '"aiComposerH":\s*(-?[\d.]+|"[^"]*"|null)'); if ($m.Success) { $m.Groups[1].Value } else { '(absent)' } }

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $r = Setup-Ai
    T 'Setup: OpenAI (fake provider), assistant on' $r ($r -eq 'true|openai|true')
    J "$P await panel(); acNewConversation(); acSetWidth(360, false); await pause(400); return 1" | Out-Null

    # ================= E: intro, Web note, Web tooltip =================
    $r = J "$P const log = E('ai-log'); return JSON.stringify([log.querySelectorAll('.ai-empty').length, /Ask a question/i.test(log.textContent), log.children.length])"
    T 'E01 New conversation: no intro paragraph (no .ai-empty, no "Ask a question" text, empty log)' $r ($r -eq '[0,false,0]')
    $r = J "$P return JSON.stringify([!!E('ai-web-note'), document.querySelectorAll('.ai-web-note').length])"
    T 'E02 No permanent Web note element' $r ($r -eq '[false,0]')
    $r = J "$P const b = E('ai-web-toggle'); const d = E('ai-web-desc'); return JSON.stringify([b.getAttribute('aria-describedby'), b.title.length > 0 && b.title !== d.textContent, d.textContent.length > 20, /recent messages/.test(d.textContent) || /not available/.test(d.textContent), b.hidden])"
    T 'E03 Web toggle: a short tooltip (v2.3.0 016); the aria description says what a search sends (Stage C, REF-10) or why it is unavailable' "$r :: $(J "return document.getElementById('ai-web-toggle').title")" ($r -match '^\["ai-web-desc",true,true,true,(true|false)\]$')
    $r = J "$P const b = E('ai-web-toggle'); if (b.hidden || b.disabled) return 'n/a ' + b.title; b.click(); await pause(200); const on = [b.getAttribute('aria-pressed'), b.title === E('ai-web-desc').textContent, !!E('ai-web-note')]; b.click(); await pause(200); return JSON.stringify(on)"
    T 'E04 Web on: still no note, title and description still agree' $r ($r -eq '["true",true,false]' -or $r -like 'n/a*')

    # ================= F: neutral focus =================
    foreach ($th in 'light', 'dark') {
        $r = J "$P await theme('$th'); const muted = cs(document.body).getPropertyValue('--fg-muted').trim(); ta().focus(); await pause(150); const box = ta().closest('.ai-box'); const s = cs(box); const t = cs(ta()); const probe = document.createElement('div'); probe.style.color = 'var(--fg-muted)'; document.body.appendChild(probe); const mc = cs(probe).color; probe.remove(); const acc = document.createElement('div'); acc.style.color = 'var(--accent)'; document.body.appendChild(acc); const ac = cs(acc).color; acc.remove(); return JSON.stringify({ focused: document.activeElement === ta(), within: box.matches(':focus-within'), border: s.borderTopColor, muted: mc, accent: ac, shadow: s.boxShadow, taOutline: t.outlineStyle, taShadow: t.boxShadow })"
        $o = $r | ConvertFrom-Json
        T "F01 $th message box focused: neutral border (--fg-muted), no blue ring, no textarea outline" $r ($o.within -and $o.border -eq $o.muted -and $o.border -ne $o.accent -and $o.shadow -eq 'none' -and $o.taOutline -eq 'none' -and $o.taShadow -eq 'none')
        $r = J "$P await theme('$th'); const sel = E('ai-ctx-pick'); sel.focus({ focusVisible: true }); await pause(150); const chip = E('ai-ctx-chip'); const c = cs(chip), s = cs(sel); const acc = document.createElement('div'); acc.style.color = 'var(--accent)'; document.body.appendChild(acc); const ac = cs(acc).color; acc.remove(); return JSON.stringify({ focused: document.activeElement === sel, fv: sel.matches(':focus-visible'), chipOutline: c.outlineStyle, chipShadow: c.boxShadow, chipBorder: c.borderTopColor, accent: ac, selOutline: s.outlineStyle })"
        $o = $r | ConvertFrom-Json
        T "F02 $th context chip focused (v2.4.0: the paperclip button replaces the select): no blue outline or ring; the button has no outline" $r ($o.focused -and $o.chipOutline -eq 'none' -and $o.chipShadow -eq 'none' -and $o.chipBorder -ne $o.accent -and $o.selOutline -eq 'none')
        $r = J "$P await theme('$th'); const s = cs(E('ai-send')); return JSON.stringify([s.backgroundColor, s.color])"
        T "F03 $th Send keeps its accent colour" $r ($r -notmatch 'rgba\(0, 0, 0, 0\)')
        Shot "focus-$th"
    }
    J "$P await theme('light'); ta().blur(); return 1" | Out-Null
    $r = J "return [...document.styleSheets].flatMap(s => { try { return [...s.cssRules]; } catch (e) { return []; } }).filter(r => r.media && /forced-colors/.test(r.media.mediaText)).map(r => r.cssText).join(' ').match(/ai-box|ai-ctx-chip|ai-grip/g)?.join(',')"
    T 'F04 Forced colours (high contrast): Highlight focus rules exist for the box, the chip and the handle (rules only; not rendered in Windows High Contrast)' $r ($r -match 'ai-box' -and $r -match 'ai-ctx-chip' -and $r -match 'ai-grip')
    # Emulated forced colours (CDP), so the rules are seen to apply.
    Cdp 'Emulation.setEmulatedMedia' @{ features = @(@{ name = 'forced-colors'; value = 'active' }) } | Out-Null
    $r = J "$P ta().focus(); await pause(150); const s = cs(ta().closest('.ai-box')); return JSON.stringify([matchMedia('(forced-colors: active)').matches, s.outlineStyle, s.outlineWidth])"
    Cdp 'Emulation.setEmulatedMedia' @{ features = @() } | Out-Null
    T 'F05 Emulated forced colours: the focused box shows a solid system outline' $r ($r -match '^\[true,"solid","[1-9]')

    # ================= B: user bubble =================
    foreach ($th in 'light', 'dark') {
        $r = J "$P await theme('$th'); if (!E('ai-log').querySelector('.ai-user')) { await send('A synthetic question with a link https://ex.example/ and code'); await idle(); await pause(400); } const b = [...E('ai-log').querySelectorAll('.ai-user .ai-body')].pop(); const s = cs(b); const a = document.createElement('a'); a.href = 'https://ex.example/'; a.textContent = 'probe link'; b.appendChild(a); const ac = cs(a).color; a.remove(); const c = document.createElement('code'); c.textContent = 'x'; b.appendChild(c); const cc = cs(c).backgroundColor; c.remove(); return JSON.stringify({ bg: s.backgroundColor, fg: s.color, text: ratio(s.backgroundColor, s.color), link: ac, linkRatio: ratio(s.backgroundColor, ac), code: cc, fs: s.fontSize, lh: s.lineHeight })"
        $o = $r | ConvertFrom-Json
        T "B01 $th user bubble: background #173e76, text and link contrast at least 4.5:1 (AA)" $r ($o.bg -eq 'rgb(23, 62, 118)' -and $o.text -ge 4.5 -and $o.linkRatio -ge 4.5)
        $r = J "$P const b = [...E('ai-log').querySelectorAll('.ai-user .ai-body')].pop(); const s = cs(b, '::selection'); return JSON.stringify([s.backgroundColor, s.color, ratio(s.backgroundColor, s.color), ratio(s.backgroundColor, cs(b).backgroundColor)])"
        T "B02 $th user bubble selection: text readable (>= 4.5:1) and the highlight stands out from the bubble (>= 2:1)" $r ((($r | ConvertFrom-Json)[2] -ge 4.5) -and (($r | ConvertFrom-Json)[3] -ge 2))
        Shot "bubble-$th"
    }
    J "$P await theme('light'); return 1" | Out-Null

    # ================= T: context typography =================
    # v2.4.0 Stage 5 (retired UI): the select is the paperclip button; its value is the label span (no option elements).
    $r = J "$P const sel = E('ai-ctx-pick'); const o = E('ai-ctx-pick-label'); return JSON.stringify({ sel: cs(sel).fontSize, selLh: cs(sel).lineHeight, opt: cs(o).fontSize, sum: cs(E('ai-ctx-summary')).fontSize, sumLh: cs(E('ai-ctx-summary')).lineHeight })"
    $o = $r | ConvertFrom-Json
    T 'T01 Context button, its value label and the explanation are 11px (computed)' $r ($o.sel -eq '11px' -and $o.opt -eq '11px' -and $o.sum -eq '11px')
    # v2.4.0 Stage 5 (retired UI): Vault search is Automatic (the message is the query, Stage 3); no query field or Find button.
    $r = J "$P acCtxSetMode('vaultSearch', true); await pause(400); const o = { mode: acCtx.mode, gone: ['ai-ctx-query', 'ai-ctx-find', 'ai-ctx-search'].every(id => !E(id)), sum: cs(E('ai-ctx-summary')).fontSize, sumText: E('ai-ctx-summary').textContent.slice(0, 60) }; acCtxSetMode('none', true); await pause(300); return JSON.stringify(o)"
    $o = $r | ConvertFrom-Json
    T 'T02 Vault search is Automatic (no query field or Find button); the explanation is 11px' $r ($o.mode -eq 'auto' -and $o.gone -and $o.sum -eq '11px')
    $r = J "$P const s = cs(ta()); const p = cs(ta(), '::placeholder'); return JSON.stringify([s.fontSize, s.lineHeight, p.fontSize])"
    T 'T03 Composer text stays 13px / 1.5' $r ($r -eq '["13px","19.5px","13px"]')

    # ================= R: resize handle =================
    J "$P settings.aiComposerH = 0; acApplyComposerHeight(); ta().value = 'draft text kept'; ta().focus(); await pause(200); return 1" | Out-Null
    $r = J "$P const box = rb(ta().closest('.ai-box')), g = rb(E('ai-grip')), s = rb(E('ai-send')); return JSON.stringify({ gripTopRight: Math.abs(g.top - box.top) <= 2 && Math.abs(g.right - box.right) <= 2, sendBottomRight: Math.abs(s.bottom - box.bottom) <= 8 && Math.abs(s.right - box.right) <= 8, gripAboveSend: g.bottom <= s.top + 1, resize: cs(ta()).resize, role: E('ai-grip').getAttribute('role'), tab: E('ai-grip').tabIndex, label: E('ai-grip').getAttribute('aria-label') })"
    $o = $r | ConvertFrom-Json
    T 'R01 Handle at the upper right, Send in its lower slot, native resize off, a focusable separator' $r ($o.gripTopRight -and $o.sendBottomRight -and $o.gripAboveSend -and $o.resize -eq 'none' -and $o.role -eq 'separator' -and $o.tab -eq 0)
    $h0 = [int](J "$P return taH()")
    $bottom0 = J "$P return Math.round(rb(ta().closest('.ai-box')).bottom)"
    Drag -100 | Out-Null
    Start-Sleep -Milliseconds 400
    $r = J "$P return JSON.stringify({ h: taH(), pref: settings.aiComposerH, bottom: Math.round(rb(ta().closest('.ai-box')).bottom), text: ta().value, focus: document.activeElement.id, drag: !!aiChat.gripDrag, cls: document.body.classList.contains('ai-grip-dragging') })"
    $o = $r | ConvertFrom-Json
    T "R02 Drag up 100px: taller by 100 (from $h0), saved once, bottom anchored ($bottom0), text and focus kept" $r ([Math]::Abs($o.h - ($h0 + 100)) -le 1 -and $o.pref -eq $o.h -and $o.bottom -eq [int]$bottom0 -and $o.text -eq 'draft text kept' -and $o.focus -eq 'ai-input' -and -not $o.drag -and -not $o.cls)
    J "await saveSessionNow(); return 1" | Out-Null
    $r = SavedPref
    T 'R03 The finished drag reached session.json' $r ($r -eq "$($o.pref)")
    $h1 = $o.h
    # Out of bounds up: clamped so the conversation keeps at least 96px.
    Drag -3000 | Out-Null
    Start-Sleep -Milliseconds 400
    $r = J "$P return JSON.stringify({ h: taH(), pref: settings.aiComposerH, log: E('ai-log').clientHeight, max: acComposerMax(ta()) })"
    $o = $r | ConvertFrom-Json
    T 'R04 Drag far above the window: clamped; the conversation keeps at least 96px' $r ($o.log -ge 95 -and $o.h -eq $o.max -and $o.pref -eq $o.h)
    # Out of bounds down: minimum.
    Drag 3000 | Out-Null
    Start-Sleep -Milliseconds 400
    $r = J "$P return JSON.stringify([taH(), settings.aiComposerH])"
    T 'R05 Drag far below: the 40px minimum' $r ($r -eq '[40,40]')
    J "$P acSetComposerHeight($h1); await pause(200); return 1" | Out-Null
    # Escape during a drag: back to the height before it, nothing saved.
    J "await saveSessionNow(); return 1" | Out-Null
    $g = Drag -80 -NoRelease
    $mid = J "$P return JSON.stringify([taH(), !!aiChat.gripDrag])"
    Key 'Escape' 'Escape' 27
    Mouse 'mouseReleased' $g[0] ($g[1] - 80) 0
    Start-Sleep -Milliseconds 300
    $r = J "$P return JSON.stringify([taH(), settings.aiComposerH, !!aiChat.gripDrag, document.body.classList.contains('ai-grip-dragging'), ta().value])"
    T "R06 Escape during a drag (mid-drag $mid): back to $h1, preference unchanged" $r ($r -eq "[$h1,$h1,false,false,`"draft text kept`"]")
    # pointercancel during a drag (sent to the handle with the drag's own pointer id).
    $g = Drag -80 -NoRelease
    $r0 = J "$P const d = aiChat.gripDrag; if (!d) return 'no drag'; E('ai-grip').dispatchEvent(new PointerEvent('pointercancel', { pointerId: d.id, bubbles: true })); await pause(150); return 'sent'"
    Mouse 'mouseReleased' $g[0] ($g[1] - 80) 0
    Start-Sleep -Milliseconds 300
    $r = J "$P return JSON.stringify([taH(), settings.aiComposerH, !!aiChat.gripDrag])"
    T "R07 pointercancel during a drag ($r0): back to $h1, nothing saved" $r ($r -eq "[$h1,$h1,false]")
    J "await saveSessionNow(); return 1" | Out-Null
    T 'R08 Cancelled drags left session.json as it was' (SavedPref) ((SavedPref) -eq "$h1")
    # Keyboard.
    J "$P E('ai-grip').focus(); await pause(100); return 1" | Out-Null
    Key 'ArrowUp' 'ArrowUp' 38
    $a = J "$P return taH()"
    Key 'ArrowUp' 'ArrowUp' 38 8
    $b = J "$P return taH()"
    Key 'ArrowDown' 'ArrowDown' 40
    $c = J "$P return taH()"
    Key 'Home' 'Home' 36
    $d = J "$P return taH()"
    Key 'End' 'End' 35
    $e = J "$P return JSON.stringify([taH(), acComposerMax(ta()), settings.aiComposerH, document.activeElement.id, E('ai-grip').getAttribute('aria-valuenow')])"
    T "R09 Keys: Up +16, Shift+Up +64, Down -16, Home 40, End the most that fits (start $h1)" "$a $b $c $d $e" ([int]$a -eq $h1 + 16 -and [int]$b -eq $h1 + 80 -and [int]$c -eq $h1 + 64 -and [int]$d -eq 40 -and ($e | ConvertFrom-Json)[0] -eq ($e | ConvertFrom-Json)[1] -and ($e | ConvertFrom-Json)[3] -eq 'ai-grip')
    # Double-click: the default size.
    $g = GripXY
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $g[0]; y = $g[1]; button = 'left'; buttons = 1; clickCount = 1 } | Out-Null
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $g[0]; y = $g[1]; button = 'left'; buttons = 0; clickCount = 1 } | Out-Null
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $g[0]; y = $g[1]; button = 'left'; buttons = 1; clickCount = 2 } | Out-Null
    Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $g[0]; y = $g[1]; button = 'left'; buttons = 0; clickCount = 2 } | Out-Null
    Start-Sleep -Milliseconds 300
    $r = J "$P return JSON.stringify([settings.aiComposerH, ta().style.height, taH()])"
    T "R10 Double-click: back to the default size (default height $h0)" $r ($r -eq "[0,`"`",$h0]")
    # Emulated high DPI (deviceScaleFactor 2): the drag follows the pointer in CSS pixels.
    Metrics 900 800 2
    J "$P acApplyComposerHeight(); await pause(200); return 1" | Out-Null
    $hb = [int](J "$P return taH()")
    Drag -60 | Out-Null
    Start-Sleep -Milliseconds 300
    $r = J "$P return JSON.stringify([taH(), settings.aiComposerH, devicePixelRatio])"
    T "R11 Emulated 200% scaling: a 60px drag adds 60 CSS px (from $hb)" $r ([Math]::Abs((($r | ConvertFrom-Json)[0]) - ($hb + 60)) -le 1 -and ($r | ConvertFrom-Json)[2] -eq 2)
    NoMetrics
    # Temporary clamp: a short window shows less, but the preference survives.
    J "$P acSetComposerHeight(320); await pause(200); return 1" | Out-Null
    Metrics 900 360 1
    J "$P await pause(300); return 1" | Out-Null
    $r = J "$P return JSON.stringify({ h: taH(), pref: settings.aiComposerH, log: E('ai-log').clientHeight })"
    $o = $r | ConvertFrom-Json
    Shot 'clamp-short-window'
    Metrics 380 900 1
    $nar = J "$P return JSON.stringify({ h: taH(), pref: settings.aiComposerH, overflow: document.documentElement.scrollWidth > innerWidth + 1, panelW: Math.round(rb(E('ai-panel')).width) })"
    NoMetrics
    $r2 = J "$P await pause(300); return JSON.stringify([taH(), settings.aiComposerH])"
    T 'R12 Short window: shown smaller, conversation kept >= 96px, preference 320 kept; full size again afterwards' "$r -> $r2" ($o.h -lt 320 -and $o.log -ge 95 -and $o.pref -eq 320 -and $r2 -eq '[320,320]')
    T 'R13 Narrow window (380px): preference kept, no page overflow' $nar (($nar | ConvertFrom-Json).pref -eq 320 -and -not ($nar | ConvertFrom-Json).overflow)
    # Repeated collapse.
    $r = J "$P const out = []; for (let i = 0; i < 4; i++) { E('tb-ai').click(); await pause(250); E('tb-ai').click(); await pause(350); out.push(taH()); } return JSON.stringify([out, settings.aiComposerH])"
    T 'R14 Panel closed and opened four times: height 320 each time, preference unchanged' $r ($r -eq '[[320,320,320,320],320]')
    # History over the log: no refit, nothing saved.
    $r = J "$P E('ai-history-btn') && E('ai-history-btn').click(); await pause(300); const a = [taH(), settings.aiComposerH]; E('ai-history-btn') && E('ai-history-btn').click(); await pause(300); return JSON.stringify([a, taH(), settings.aiComposerH])"
    T 'R15 History opened and closed: preference unchanged' $r ($r -match ',320\]$')
    # Export leaves it out; Reset keeps it.
    $r = J "$P const x = exportableSettings(); return JSON.stringify(['aiComposerH' in (x.settings || x), SETTINGS_KEPT_ON_RESET.includes('aiComposerH'), SETTINGS_NOT_EXPORTED.includes('aiComposerH')])"
    T 'R16 Settings export leaves the height out; Reset keeps it' $r ($r -eq '[false,true,true]')
    # Restart.
    J "await saveSessionNow(); return 1" | Out-Null
    T 'R17 session.json has 320 before the restart' (SavedPref) ((SavedPref) -eq '320')
    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 3
    $r = J "$P await panel(); await pause(400); return JSON.stringify([settings.aiComposerH, taH()])"
    T 'R18 After a restart: preference 320 restored and shown' $r ($r -eq '[320,320]')
    # Malformed saved values fall back to the default.
    foreach ($bad in '"tall"', '-5', '99999', '12.5', 'null') {
        J "await saveSessionNow(); return 1" | Out-Null
        Stop-App
        $txt = [IO.File]::ReadAllText($sess)
        $txt = [regex]::Replace($txt, '"aiComposerH":\s*(-?[\d.]+|"[^"]*"|null)', "`"aiComposerH`":$bad")
        [IO.File]::WriteAllText($sess, $txt, $enc)
        Start-App $Exe "$work\doc.md" -KeepSession
        Start-Sleep -Seconds 3
        $r = J "$P await panel(); await pause(400); return JSON.stringify([settings.aiComposerH, ta().style.height])"
        T "R19 Saved height ${bad}: the default size" $r ($r -eq '[0,""]')
    }
    J "$P acSetComposerHeight(200); await pause(200); return 1" | Out-Null
    $r = J "$P return JSON.stringify([settings.aiComposerH, taH()])"
    T 'R20 After the malformed values the handle still works' $r ($r -eq '[200,200]')

    # ================= S: status bar =================
    J "$P await openPath('$Wjs\\bad.json'); await pause(1500); return 1" | Out-Null
    $r = J "$P const d = E('status-diag'); return JSON.stringify([d.classList.contains('hidden'), d.textContent, d.title])"
    T 'S01 The "1 error" indicator says it is this file''s syntax check' $r ($r -match 'Syntax check of this file \(JSON\): 1 error')
    $r = J "$P const ids = ['status-diag', 'status-follow', 'status-ai-remaining']; return JSON.stringify(ids.map(i => { const e = E(i); return e ? [i, e.classList.contains('hidden'), !!e.title] : [i, 'missing']; }))"
    T 'S02 Diagnostics, Follow and estimated-usage-remaining indicators have tooltips when shown' $r ($r -notmatch 'missing' -and $r -notmatch 'false,false')
    Metrics 480 700 1
    $r = J "$P await pause(300); const sb = document.querySelector('.statusbar'); const vis = [...sb.querySelectorAll('[id^=status-]')].filter(e => e.offsetParent); const out = vis.filter(e => rb(e).right > innerWidth + 0.5 || rb(e).left < -0.5).map(e => e.id); return JSON.stringify({ w: innerWidth, overflow: sb.scrollWidth > sb.clientWidth + 1, outside: out, shown: vis.length })"
    Shot 'status-480'
    NoMetrics
    T 'S03 Status bar at 480px: no item outside the window' $r ((($r | ConvertFrom-Json).outside).Count -eq 0)
}
finally {
    try { Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null } catch {}
    Stop-App
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
}

$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ''
Write-Host "AI v2.3.0 refinement Stage A: $pass passed, $fail failed"
$out = "$sp\results"
New-Item -ItemType Directory $out -Force | Out-Null
$results | Format-Table -AutoSize -Wrap | Out-String -Width 400 | Set-Content "$out\ai-v230-stageA.txt" -Encoding UTF8
if ($fail -gt 0) { exit 1 }
