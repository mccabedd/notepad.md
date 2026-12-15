param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe",
    # A test-only build (cargo feature ai-fixture) that sends the native providers' requests to
    # NOTEPADMD_AI_FIXTURE_URL (a loopback address) and exports to NOTEPADMD_AI_EXPORT_PATH instead of
    # asking. Part B is skipped (and reported as not run) when it isn't there. Never distribute it.
    [string]$FixtureExe = "F:\nmd-ai-fixture-target\release\notepad-md.exe"
)
# AI Assistant, stage 2: the chat panel, streaming, stopping, errors and local history, end to end
# through the real window. The SSE parser and each adapter are tested in Rust (src-tauri/src/ai);
# the history store too. Everything here talks to a fake provider on this PC (an HttpListener on
# 127.0.0.1) that streams scripted replies; no request leaves it. Keys are synthetic sentinels, and
# the open document holds a sentinel too, to show that no document text is ever sent.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
$metrics = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function M([string]$name, $value) {
    [void]$metrics.Add([pscustomobject]@{ Metric = $name; Value = "$value" })
    Write-Host "METRIC  $name  ::  $value"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 45000))])" }

$data = "$sp\appdata"
$work = "$sp\work-ai2"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$hist = "$data\ai-history.json"
$damaged = "$data\ai-history.damaged.json"
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", $hist, $damaged, "$data\ai-history.json.tmp")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
$mockLog = "$work\mock.log"
function Mock-Lines { if (Test-Path $mockLog) { @(Get-Content $mockLog | Where-Object { $_ }) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline }

$SENT = 'sk-TESTSENTINEL-5b2e81d0-ai-stage2-0000000000'
$DOC = 'DOCSENTINEL-ai-stage2-9f61c3-this-document-must-never-be-sent'
Set-Content "$work\doc.md" "# Private notes`r`n`r`n$DOC`r`n`r`nMore private text: $DOC-2`r`n" -Encoding UTF8

# ---------- the fake provider: one listener, each request served on its own runspace ----------
# The reply is chosen by the last "@word" in the request body (the newest user message):
#   (none) a short reply | @slow 80 lines, one every 250 ms | @hang one word, then silence
#   @md Markdown with unsafe parts | @malformed only bad events | @e401 / @e429 refused
#   @midfail some text, then an error event | @partial some text, then the stream just ends
# Each request is logged as: METHOD path prov=.. scen=.. doc=yes|no key=yes|no auth=..
$port = Get-Random -Minimum 20000 -Maximum 40000
Mock-Reset
$job = Start-Job -ArgumentList $port, $work, $SENT, $DOC -ScriptBlock {
    param($port, $work, $key, $doc)
    $handler = {
        param($c, $work, $key, $doc, $lock)
        $q = $c.Request
        $path = $q.Url.AbsolutePath
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream, [Text.Encoding]::UTF8); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $h = $q.Headers
        $kv = if ($h['x-goog-api-key']) { $h['x-goog-api-key'] } elseif ($h['x-api-key']) { $h['x-api-key'] } elseif ($h['Authorization']) { $h['Authorization'] -replace '^Bearer ', '' } else { '' }
        $auth = if (-not $kv) { 'none' } elseif ($kv -eq $key) { 'ok' } else { 'other' }
        $prov = if ($path -like '*/responses') { 'openai' } elseif ($path -like '*/messages') { 'anthropic' } elseif ($path -like '*streamGenerateContent*') { 'gemini' } elseif ($path -like '*/chat/completions') { 'compatible' } else { 'models' }
        # Only the newest user message counts (earlier turns are sent again with each request).
        $newest = $body
        try {
            $o = $body | ConvertFrom-Json
            $arr = $(if ($o.messages) { $o.messages } elseif ($o.input) { $o.input } elseif ($o.contents) { $o.contents } else { $null })
            if ($arr) { $u = @($arr | Where-Object { $_.role -eq 'user' }); if ($u.Count) { $newest = $u[$u.Count - 1] | ConvertTo-Json -Depth 8 -Compress } }
        } catch {}
        $ms = [regex]::Matches($newest, '@([a-z0-9]+)')
        $scen = if ($ms.Count) { $ms[$ms.Count - 1].Groups[1].Value } else { 'hello' }
        $line = "$($q.HttpMethod) $path prov=$prov scen=$scen doc=$(if ($body.Contains('DOCSENTINEL')) { 'yes' } else { 'no' }) key=$(if ($body.Contains($key)) { 'yes' } else { 'no' }) auth=$auth"
        [Threading.Monitor]::Enter($lock)
        try { [IO.File]::AppendAllText("$work\mock.log", $line + "`n") } finally { [Threading.Monitor]::Exit($lock) }
        if ($prov -eq 'models') {
            $b = [Text.Encoding]::UTF8.GetBytes('{"object":"list","data":[{"id":"mock-model","object":"model"}]}')
            $c.Response.ContentType = 'application/json'
            $c.Response.OutputStream.Write($b, 0, $b.Length)
            $c.Response.Close()
            return
        }
        $r = $c.Response
        if ($scen -eq 'e401' -or $scen -eq 'e429') {
            $r.StatusCode = $(if ($scen -eq 'e401') { 401 } else { 429 })
            $eb = $(if ($scen -eq 'e401') { '{"error":{"type":"authentication_error","code":"invalid_api_key","message":"no"}}' } else { '{"error":{"type":"rate_limit_error","message":"slow down"}}' })
            $b = [Text.Encoding]::UTF8.GetBytes($eb)
            $r.ContentType = 'application/json'
            $r.OutputStream.Write($b, 0, $b.Length)
            $r.Close()
            return
        }
        $r.StatusCode = 200
        $r.ContentType = 'text/event-stream'
        $r.SendChunked = $true
        $out = $r.OutputStream
        $W = { param($s) $b = [Text.Encoding]::UTF8.GetBytes($s); $out.Write($b, 0, $b.Length); $out.Flush() }
        $Text = {
            param($t)
            $j = ConvertTo-Json -InputObject ([string]$t) -Compress
            switch ($prov) {
                'compatible' { "data: {`"choices`":[{`"index`":0,`"delta`":{`"content`":$j}}]}`n`n" }
                'openai' { "event: response.output_text.delta`ndata: {`"type`":`"response.output_text.delta`",`"delta`":$j}`n`n" }
                'anthropic' { "event: content_block_delta`ndata: {`"type`":`"content_block_delta`",`"index`":0,`"delta`":{`"type`":`"text_delta`",`"text`":$j}}`n`n" }
                'gemini' { "data: {`"candidates`":[{`"content`":{`"role`":`"model`",`"parts`":[{`"text`":$j}]}}]}`n`n" }
            }
        }
        $End = switch ($prov) {
            'compatible' { "data: {`"choices`":[{`"index`":0,`"delta`":{},`"finish_reason`":`"stop`"}],`"usage`":{`"prompt_tokens`":7,`"completion_tokens`":3}}`n`ndata: [DONE]`n`n" }
            'openai' { "event: response.completed`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`",`"usage`":{`"input_tokens`":7,`"output_tokens`":3}}}`n`n" }
            'anthropic' { "event: message_delta`ndata: {`"type`":`"message_delta`",`"delta`":{`"stop_reason`":`"end_turn`"},`"usage`":{`"output_tokens`":3}}`n`nevent: message_stop`ndata: {`"type`":`"message_stop`"}`n`n" }
            'gemini' { "data: {`"candidates`":[{`"content`":{`"role`":`"model`",`"parts`":[{`"text`":`"`"}]},`"finishReason`":`"STOP`"}],`"usageMetadata`":{`"promptTokenCount`":7,`"candidatesTokenCount`":3}}`n`n" }
        }
        $Err = switch ($prov) {
            'compatible' { "data: {`"error`":{`"type`":`"server_error`",`"message`":`"boom`"}}`n`n" }
            'openai' { "event: error`ndata: {`"type`":`"error`",`"code`":`"server_error`",`"message`":`"boom`"}`n`n" }
            'anthropic' { "event: error`ndata: {`"type`":`"error`",`"error`":{`"type`":`"overloaded_error`",`"message`":`"boom`"}}`n`n" }
            'gemini' { "data: {`"error`":{`"code`":503,`"status`":`"UNAVAILABLE`",`"message`":`"boom`"}}`n`n" }
        }
        try {
            if ($prov -eq 'anthropic') { & $W "event: message_start`ndata: {`"type`":`"message_start`",`"message`":{`"usage`":{`"input_tokens`":7,`"output_tokens`":1}}}`n`n" }
            switch ($scen) {
                'slow' { for ($i = 1; $i -le 80; $i++) { & $W (& $Text "Line $i of the slow reply.`n`n"); Start-Sleep -Milliseconds 250 }; & $W $End }
                'hang' { & $W (& $Text 'Waiting'); Start-Sleep -Seconds 40 }
                'md' {
                    & $W (& $Text "# Heading`n`nSome **bold** and a [safe link](https://example.com/page) and a [bad link](javascript:alert(1)).`n`n")
                    & $W (& $Text "<script>window.__pwned = 1</script><img src=x onerror=`"window.__pwned = 2`"> <b onclick=`"window.__pwned = 3`">raw html</b>`n`n")
                    & $W (& $Text "![remote picture](https://example.com/pic.png)`n`n``````js`nconst x = 1;`n```````n")
                    & $W $End
                }
                'malformed' { & $W "data: {not json`n`n"; & $W "data: [1,2`n`n"; & $W "data: }}`n`n" }
                'midfail' { & $W (& $Text 'Partial answer '); & $W (& $Text 'before a failure.'); & $W $Err }
                'partial' { & $W (& $Text 'Half of '); & $W (& $Text 'a reply') }
                default { & $W (& $Text 'Mock reply '); & $W (& $Text "from $prov"); & $W (& $Text '.'); & $W $End }
            }
        } catch {}
        try { $r.Close() } catch {}
    }
    $lock = New-Object object
    $pool = [runspacefactory]::CreateRunspacePool(1, 24)
    $pool.Open()
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$port/")
    $l.Start()
    $deadline = (Get-Date).AddMinutes(25)
    $jobs = New-Object System.Collections.ArrayList
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($t.Result).AddArgument($work).AddArgument($key).AddArgument($doc).AddArgument($lock)
        [void]$jobs.Add(@($ps, $ps.BeginInvoke()))
    }
    $l.Stop()
}
for ($i = 0; $i -lt 40; $i++) {
    try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 }
}
Mock-Reset
$base = "http://127.0.0.1:$port/v1"

# Helpers in the page.
$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
# Chat helpers: send as a person would (type, Enter); wait for the reply to end; the last message.
$chat = "const E = (id) => document.getElementById(id); const send = async (text) => { const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=20000) => until(() => !aiChat.req, ms); const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const active = () => invoke('cmd_ai_chat_active'); const streaming = async () => until(() => aiChat.req && aiChat.req.msg.text.length > 0, 15000);"
$P = "$wait $set $chat"

function Curl-Children {
    if (-not $script:proc) { return 0 }
    @(Get-CimInstance Win32_Process -Filter "Name='curl.exe' AND ParentProcessId=$($script:proc.Id)" -ErrorAction SilentlyContinue).Count
}
function Main-MB { [math]::Round((Get-Process -Id $script:proc.Id).PrivateMemorySize64 / 1MB, 1) }
function Hist-Text { if (Test-Path $hist) { Get-Content $hist -Raw -Encoding UTF8 } else { '' } }

# Settings > AI Assistant: on, the given provider and a hand-entered model, then closed.
function Setup-Ai([string]$prov, [string]$baseUrl, [bool]$withKey) {
    $k = $(if ($withKey) { "document.getElementById('ai-key').value = '$SENT'; await click('ai-key-save');" } else { '' })
    $b = $(if ($baseUrl) { "await setVal('ai-baseurl', '$baseUrl');" } else { '' })
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', '$prov'); $b $k await setVal('ai-model-manual', 'mock-model'); document.getElementById('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(200); return [c.enabled, c.provider, c.profiles['$prov'].model, aiChat.on].join('|')"
}

try {
    # ================= A: the normal build, OpenAI-compatible endpoint on this PC =================
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $mem0 = Main-MB

    # C01 Off: no AI button (it is in the right-hand bar, hidden), no panel, nothing written.
    $r = J "$P return JSON.stringify([E('tb-ai').hidden, getComputedStyle(E('tb-ai')).display, E('ai-panel').classList.contains('hidden'), aiChat.on])"
    T 'C01 Assistant off: the AI button and panel hidden' $r ($r -eq '[true,"none",true,false]')

    $r = Setup-Ai 'compatible' $base $false
    T 'C02 Turned on with the compatible endpoint and a model' $r ($r -eq 'true|compatible|mock-model|true')
    $r = J "$P const b = E('tb-ai'); return JSON.stringify([b.hidden, b.getAttribute('aria-pressed'), E('ai-panel').classList.contains('hidden'), b.parentElement.id, b.previousElementSibling && b.previousElementSibling.id, !!E('tb-ai-group'), !!document.querySelector('.toolbar #tb-ai'), b.title])"
    T 'C02 The AI button appears in the right-hand bar below MD (none on the toolbar); panel still closed; tooltip names Ctrl+Shift+I (v2.4.0)' $r ($r -eq '[false,"false",true,"sidebar","preview-mode-btn",false,false,"AI Assistant (Ctrl+Shift+I)"]')

    # C03 Open from the right-hand bar: focus goes to the composer; Close returns it to the toggle.
    $r = J "$P const prev = document.activeElement; E('tb-ai').click(); await pause(200); const a = [document.activeElement.id, E('tb-ai').getAttribute('aria-pressed'), settings.aiOpen, E('ai-panel').getAttribute('role'), !!E('ai-panel').getAttribute('aria-label') || !!E('ai-panel').getAttribute('aria-labelledby')]; E('ai-close').click(); await pause(200); a.push(document.activeElement === prev && prev !== document.body, E('ai-panel').classList.contains('hidden')); return JSON.stringify(a)"
    T 'C03 Open focuses the composer; Close hides it and returns focus where it was (right-hand bar buttons never take focus in this app)' $r ($r -eq '["ai-input","true",true,"complementary",true,true,true]')
    $r = J "$P const btns = ['ai-history-btn', 'ai-new', 'ai-close', 'ai-send', 'ai-stop', 'ai-splitter', 'ai-input']; return btns.filter(id => !(E(id).getAttribute('aria-label') || E(id).textContent.trim() || E(id).title)).join(',') || 'all labelled'"
    T 'C03 Every control in the panel has a label' $r ($r -eq 'all labelled')

    # C04 Width: keyboard steps, Home/End, double-click reset; drag saves only at its end.
    $r = J "$P E('tb-ai').click(); await pause(200); const w0 = E('ai-panel').offsetWidth; const s = E('ai-splitter'); s.focus(); const key = (k, sh) => s.dispatchEvent(new KeyboardEvent('keydown', { key: k, shiftKey: !!sh, bubbles: true, cancelable: true })); key('ArrowLeft'); const w1 = E('ai-panel').offsetWidth; key('ArrowLeft', true); const w2 = E('ai-panel').offsetWidth; key('ArrowRight'); const w3 = E('ai-panel').offsetWidth; key('Home'); const w4 = E('ai-panel').offsetWidth; key('End'); const w5 = E('ai-panel').offsetWidth; const max = aiPanelMaxWidth(); s.dispatchEvent(new MouseEvent('dblclick', { bubbles: true })); const w6 = E('ai-panel').offsetWidth; return JSON.stringify([w0, w1 - w0, w2 - w1, w3 - w2, w4, w5 === Math.round(max), w6, s.getAttribute('aria-valuenow'), document.activeElement.id])"
    T 'C04 Splitter keys: Left +16, Shift+Left +64, Right -16, Home min, End max, double-click 360' $r ($r -eq '[360,16,64,-16,260,true,360,"360","ai-splitter"]')
    $r = J "$P const s = E('ai-splitter'); const x = s.getBoundingClientRect().left + 2; const before = settings.aiWidth; s.dispatchEvent(new MouseEvent('mousedown', { button: 0, clientX: x, clientY: 200, bubbles: true })); window.dispatchEvent(new MouseEvent('mousemove', { clientX: x - 40, clientY: 200, bubbles: true })); window.dispatchEvent(new MouseEvent('mousemove', { clientX: x - 60, clientY: 200, bubbles: true })); const during = settings.aiWidth; const shown = E('ai-panel').offsetWidth; window.dispatchEvent(new MouseEvent('mouseup', { clientX: x - 60, clientY: 200, bubbles: true })); await pause(100); return JSON.stringify([before, during, shown, settings.aiWidth])"
    T 'C04 Drag: the panel follows, the setting changes only when the drag ends' $r ($r -eq '[360,360,420,420]')

    # C05 Both sidebars open: every panel is clamped so the editor keeps its minimum.
    $r = J "$P setNav(true); if (!settings.sidebar) changeSetting('sidebar', true); await pause(400); acSetWidth(5000, false); await pause(200); const ed = E('workspace').getBoundingClientRect().width; const out = [E('nav').classList.contains('hidden'), E('sidebar').classList.contains('hidden'), Math.round(ed), E('ai-panel').offsetWidth, Math.round(aiPanelMaxWidth()), window.innerWidth]; acSetWidth(420, true); setNav(false); changeSetting('sidebar', false); await pause(400); return JSON.stringify(out)"
    $o = $r | ConvertFrom-Json
    T 'C05 With the Vault and the side panel open, a very wide AI panel is clamped; the editor keeps >= 300 px (or the panel is at its 260 px minimum)' $r ($o[0] -eq $false -and $o[1] -eq $false -and ($o[2] -ge 298 -or $o[3] -eq 260) -and $o[3] -le $o[4])

    # C06 A plain reply: streams, finishes, is announced once; nothing from the document is sent.
    Mock-Reset
    $r = J "$P E('editor') && E('editor').focus && E('editor').select && E('editor').select(); let first = 0; const orig = window.acOnEvent; window.acOnEvent = (t, ev) => { if (!first && ev && ev.type === 'delta') first = performance.now(); return orig(t, ev); }; const t0 = performance.now(); await send('Hello there'); await idle(); window.acOnEvent = orig; await until(() => E('ai-live').textContent, 2000); const ttft = first ? first - t0 : -1; const m = last(); return JSON.stringify([m.role, m.text, m.state, m.finish, aiChat.conv.messages.length, E('ai-live').textContent, Math.round(ttft)])"
    $o = $r | ConvertFrom-Json
    T 'C06 A reply streams in and completes' $r ($o[0] -eq 'assistant' -and $o[1] -eq 'Mock reply from compatible.' -and $o[2] -eq 'complete' -and $o[3] -eq 'stop' -and $o[4] -eq 2 -and $o[5] -eq 'Reply finished.')
    M 'TTFT, Enter to first text event in the page (compatible, loopback mock)' "$($o[6]) ms"
    $l = (Mock-Lines) -join ' | '
    T 'C06 One POST to /chat/completions; no document text, no key in the body' $l ($l -eq 'POST /v1/chat/completions prov=compatible scen=hello doc=no key=no auth=none')
    $r = J "$P return JSON.stringify([E('ai-send').hidden, E('ai-stop').hidden, E('ai-panel').getAttribute('aria-busy'), [...E('ai-log').querySelectorAll('.ai-assistant .ai-actions button')].map(b => b.dataset.act)])"
    T 'C06 Idle: Send shown, Stop hidden; the reply has Copy and Regenerate' $r ($r -eq '[false,true,"false",["copy","regenerate"]]')
    $r = J "$P const i = E('ai-input'); i.value = 'line one'; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', shiftKey: true, bubbles: true, cancelable: true })); await pause(200); const n = aiChat.conv.messages.length; i.value = ''; return n"
    T 'C06 Shift+Enter does not send' $r ($r -eq 2)

    # C07 Copy and Regenerate.
    $r = J "$P E('ai-log').querySelector('.ai-assistant [data-act=copy]').click(); await pause(400); const c = await clipboard.readText(); return JSON.stringify([c, E('ai-live').textContent])"
    T 'C07 Copy puts the reply on the clipboard' $r ($r -eq '["Mock reply from compatible.","Copied."]')
    Mock-Reset
    $r = J "$P const id0 = last().id; E('ai-log').querySelector('.ai-assistant [data-act=regenerate]').click(); await pause(100); await idle(); return JSON.stringify([aiChat.conv.messages.length, last().id !== id0, last().state, last().text])"
    T 'C07 Regenerate replaces the last reply with a new one' "$r / $((Mock-Lines) -join ' | ')" ($r -eq '[2,true,"complete","Mock reply from compatible."]' -and (Mock-Lines).Count -eq 1)

    # C08 Restrictive Markdown: no scripts, no inline HTML, no remote pictures, only safe links.
    $r = J "$P window.__pwned = 0; await send('Show me @md'); await idle(); await pause(300); const b = [...E('ai-log').querySelectorAll('.ai-assistant .ai-body')].pop(); const links = [...b.querySelectorAll('a')].map(a => a.getAttribute('href')); const ev = new MouseEvent('click', { bubbles: true, cancelable: true }); const bad = [...b.querySelectorAll('a')].find(a => a.textContent === 'bad link'); if (bad) bad.dispatchEvent(ev); return JSON.stringify([!!b.querySelector('h1'), !!b.querySelector('strong'), !!b.querySelector('pre code'), b.querySelectorAll('script,img,iframe,object,embed,style,b').length, [...b.querySelectorAll('*')].some(e => [...e.attributes].some(a => /^on/i.test(a.name) || a.name === 'src' || a.name === 'style')), links, b.textContent.includes('<script>'), window.__pwned, ev.defaultPrevented])"
    T 'C08 Markdown renders; scripts, raw HTML and pictures do not; javascript: links lose their address; clicks never navigate the window' $r ($r -eq '[true,true,true,0,false,["https://example.com/page",null,"https://example.com/pic.png"],true,0,true]')

    # C09 Stop: the transport ends at once, the partial text is kept and tagged.
    Mock-Reset
    $r = J "$P await send('Count slowly @slow'); await until(() => aiChat.req && aiChat.req.msg.text.includes('Line 3'), 15000); const busy = [E('ai-send').hidden, E('ai-stop').hidden, await active()]; const t0 = performance.now(); E('ai-stop').click(); await until(async () => (await active()) === 0, 5000); const idleMs = performance.now() - t0; const len = last().text.length; await pause(1500); return JSON.stringify([busy, last().state, len > 0, last().text.length === len, E('ai-live').textContent, document.activeElement.id, Math.round(idleMs)])"
    $o = $r | ConvertFrom-Json
    T 'C09 Stop during a reply: Stop button while busy, reply kept as Stopped, no more text after' $r ($o[0][0] -eq $true -and $o[0][1] -eq $false -and $o[0][2] -eq 1 -and $o[1] -eq 'cancelled' -and $o[2] -and $o[3] -and $o[4] -eq 'Stopped.' -and $o[5] -eq 'ai-input')
    M 'Cancel to idle (Stop clicked until no request is running)' "$($o[6]) ms"
    $cc = Curl-Children
    T 'C09 No transport process left after Stop' $cc ($cc -eq 0)

    # C10 Late and malformed events are dropped.
    $r = J "$P const old = aiChat.seq; await send('Again'); await idle(); const before = JSON.stringify(aiChat.conv.messages.map(m => m.text)); const rid = 999999; acOnEvent(old, { type: 'delta', requestId: rid, text: 'LATE' }); acOnEvent(aiChat.seq, { type: 'delta', requestId: rid, text: 'LATE2' }); acOnEvent(aiChat.seq, { type: 'done', status: 'error' }); await pause(300); return JSON.stringify([before === JSON.stringify(aiChat.conv.messages.map(m => m.text)), aiChat.req === null, last().state])"
    T 'C10 Events for a finished or earlier request change nothing' $r ($r -eq '[true,true,"complete"]')
    $r = J "$P await send('Count @slow'); await streaming(); const tok = aiChat.seq; const rid = aiChat.req.requestId; const len0 = aiChat.req.msg.text.length; for (const ev of [null, 7, 'x', { type: 'delta', requestId: rid, text: 42 }, { type: 'delta', requestId: rid + 1, text: 'WRONG-ID' }, { type: 'nonsense', requestId: rid }, { requestId: rid }]) acOnEvent(tok, ev); acOnEvent(tok - 1, { type: 'done', requestId: rid, status: 'error' }); const still = !!aiChat.req && !aiChat.req.msg.text.includes('WRONG') && !aiChat.req.msg.text.includes('42'); aiStop(); await until(async () => (await active()) === 0, 5000); return JSON.stringify([still, last().state])"
    T 'C10 Malformed, mismatched and stale events during a reply are ignored' $r ($r -eq '[true,"cancelled"]')

    # C11 Scroll: a reader who scrolls up keeps their place while text arrives; at the bottom it follows.
    $r = J "$P await send('Long @slow'); await until(() => aiChat.req && aiChat.req.msg.text.includes('Line 12'), 15000); const log = E('ai-log'); log.scrollTop = 0; await pause(1500); const kept = log.scrollTop; log.scrollTop = log.scrollHeight; await pause(1200); const follows = log.scrollHeight - log.scrollTop - log.clientHeight < 40; let maxGap = 0, prev = performance.now(); const t0 = prev; await new Promise(res => { const f = (t) => { maxGap = Math.max(maxGap, t - prev); prev = t; if (t - t0 < 3000) requestAnimationFrame(f); else res(); }; requestAnimationFrame(f); }); const live = []; const mo = new MutationObserver(() => live.push(E('ai-live').textContent)); mo.observe(E('ai-live'), { childList: true, characterData: true, subtree: true }); await pause(1500); mo.disconnect(); const overflow = log.scrollHeight > log.clientHeight; aiStop(); await until(async () => (await active()) === 0, 5000); return JSON.stringify([overflow, kept, follows, Math.round(maxGap), live.length])"
    $o = $r | ConvertFrom-Json
    T 'C11 Scrolled up: position kept while streaming; at the bottom: follows' $r ($o[0] -eq $true -and $o[1] -eq 0 -and $o[2] -eq $true)
    T 'C11 No announcement per piece of text while streaming' $r ($o[4] -eq 0)
    M 'Render responsiveness: longest frame gap over 3 s of streaming (4 lines/s)' "$($o[3]) ms"

    # C12 Switching conversation, turning off, changing provider: each stops the reply in flight.
    $r = J "$P await send('Switch @slow'); await streaming(); const oldId = aiChat.conv.id; E('ai-new').click(); await until(async () => (await active()) === 0, 5000); await pause(300); const h = await invoke('cmd_ai_history_get', { id: oldId }); return JSON.stringify([aiChat.req, aiChat.conv.id !== oldId, aiChat.conv.messages.length, await active(), h.messages[h.messages.length - 1].state, document.activeElement.id])"
    T 'C12 New conversation mid-reply: the reply stops and is saved as stopped' $r ($r -eq '[null,true,0,0,"cancelled","ai-input"]')
    $r = J "$P await send('Off @slow'); await streaming(); openSettings(); showSettingsTab('ai'); await pause(300); await setChk('ai-enabled', false); await until(async () => !aiChat.req, 5000); const a = [aiChat.req, last().state, E('tb-ai').hidden, E('ai-panel').classList.contains('hidden')]; await pause(500); let act; try { act = await invoke('cmd_ai_chat_active'); } catch (e) { act = 'refused'; } a.push(act); await setChk('ai-enabled', true); closeSettings(); await pause(300); a.push(await active(), E('tb-ai').hidden, E('ai-panel').classList.contains('hidden')); return JSON.stringify(a)"
    T 'C12 Turning the assistant off mid-reply stops it and hides the panel; on again restores it' $r ($r -match '^\[null,"cancelled",true,true,(0|"refused"),0,false,false\]$')
    $r = J "$P await send('Provider @slow'); await streaming(); openSettings(); showSettingsTab('ai'); await pause(300); await setVal('ai-provider', 'openai'); await until(async () => !aiChat.req, 5000); await pause(300); const a = [aiChat.req, last().state, await active()]; await setVal('ai-provider', 'compatible'); closeSettings(); return JSON.stringify(a)"
    T 'C12 Changing the provider mid-reply stops it' $r ($r -eq '[null,"cancelled",0]')
    $r = J "$P await send('Endpoint @slow'); await streaming(); const c = JSON.parse(JSON.stringify(ai.view.config)); c.profiles.compatible.baseUrl = 'http://127.0.0.1:$port/other/v1'; const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res.view; aiChatSync(res.view.config); const len = aiChat.req ? aiChat.req.msg.text.length : -1; await pause(1500); const grew = aiChat.req ? aiChat.req.msg.text.length > len : false; aiStop(); await until(async () => (await active()) === 0, 5000); c.profiles.compatible.baseUrl = '$base'; const res2 = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res2.view; aiChatSync(res2.view.config); return JSON.stringify([grew, await active()])"
    T 'C12 Changing the endpoint mid-reply: no more text from the old endpoint reaches the page' $r ($r -eq '[false,0]')
    $cc = Curl-Children
    T 'C12 No transport process left' $cc ($cc -eq 0)

    # C13 Typed failures, each recoverable: the next message works.
    $cases = @(
        @('e401', 'error', 'auth'), @('e429', 'error', 'rate_limited'), @('malformed', 'error', 'malformed'),
        @('midfail', 'error', 'unavailable'), @('partial', 'incomplete', 'interrupted')
    )
    foreach ($cs in $cases) {
        $r = J "$P await send('Try @$($cs[0])'); await idle(); const m = last(); const note = [...E('ai-log').querySelectorAll('.ai-assistant')].pop().querySelector('.ai-note'); return JSON.stringify([m.state, m.error, !!note && note.textContent.length > 0, !!note && (note.getAttribute('role') === 'alert') === (m.state === 'error'), m.text.length > 0])"
        $o = $r | ConvertFrom-Json
        T "C13 @$($cs[0]) ends as $($cs[1]) ($($cs[2])) with a message" $r ($o[0] -eq $cs[1] -and $o[1] -eq $cs[2] -and $o[2] -and $o[3])
    }
    $r = J "$P await send('And now a normal question'); await idle(); return JSON.stringify([last().state, last().text])"
    T 'C13 After the failures a normal message works' $r ($r -eq '["complete","Mock reply from compatible."]')
    $r = J "$P const c = JSON.parse(JSON.stringify(ai.view.config)); c.profiles.compatible.baseUrl = 'http://127.0.0.1:1/v1'; let res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res.view; aiChatSync(res.view.config); await send('Nobody listening'); await idle(); const m = last(); c.profiles.compatible.baseUrl = '$base'; res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res.view; aiChatSync(res.view.config); return JSON.stringify([m.state, m.error])"
    T 'C13 No server at the address: a connection failure, typed' $r ($r -match '^\["error","(connect|network|refused|unreachable)[a-z_]*"\]$')

    # C14 History: saved as you go, titled from the first message, searchable, survives a restart.
    # v2.4.0 Stage 5: "Remember ..." is now a memory-file request (Stage 3/4 memory intent, handled locally with no provider
    # exchange), so the history case uses an ordinary question; the titling rule tested is unchanged.
    $r = J "$P E('ai-new').click(); await send('Recall the **giraffe** question'); await idle(); await aiChat.saveChain; const id = aiChat.conv.id; const t = aiChat.conv.title; return JSON.stringify([t, E('ai-title').textContent, E('ai-unsaved').hidden, id])"
    $o = $r | ConvertFrom-Json
    $giraffe = $o[3]
    T 'C14 The conversation is saved and titled from the first message (Markdown marks removed)' $r ($o[0] -eq 'Recall the giraffe question' -and $o[1] -eq $o[0] -and $o[2] -eq $true)
    T 'C14 The history file is in the app data folder and holds no document text and no key' (Test-Path $hist) ((Test-Path $hist) -and -not (Hist-Text).Contains('DOCSENTINEL') -and -not (Hist-Text).Contains($SENT))
    $r = J "$P E('ai-history-btn').click(); await pause(400); const all = E('ai-hist-list').children.length; const s = E('ai-hist-search'); s.value = 'GIRAFFE'; s.dispatchEvent(new Event('input')); await pause(600); const found = [...E('ai-hist-list').querySelectorAll('.ai-hist-title')].map(x => x.textContent); s.value = 'zebra-nowhere'; s.dispatchEvent(new Event('input')); await pause(600); const none = [E('ai-hist-list').children.length, E('ai-hist-status').textContent]; s.value = ''; s.dispatchEvent(new Event('input')); await pause(600); return JSON.stringify([all > 1, found, none, document.activeElement.id, E('ai-history-btn').getAttribute('aria-pressed')])"
    T 'C14 History view: search is case-insensitive and reports no matches' $r ($r -eq '[true,["Recall the giraffe question"],[0,"No conversations match."],"ai-hist-search","true"]')
    $r = J "$P const li = E('ai-hist-list').querySelector('li[data-id=\""$giraffe\""]'); li.querySelector('[data-act=rename]').click(); await pause(100); const inp = li.querySelector('input'); inp.value = 'Giraffe   facts'; inp.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); await pause(600); const t = E('ai-hist-list').querySelector('li[data-id=\""$giraffe\""] .ai-hist-title').textContent; return JSON.stringify([t, aiChat.conv.title, E('ai-title').textContent, document.activeElement.dataset.act])"
    T 'C14 Rename (inline, Enter): the new name is cleaned and shown; focus returns to Rename' $r ($r -eq '["Giraffe facts","Giraffe facts","Giraffe facts","rename"]')
    $r = J "$P E('ai-panel').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })); await pause(200); return JSON.stringify([aiChat.histOpen, E('ai-log').classList.contains('hidden'), document.activeElement.id])"
    T 'C14 Escape closes the history view and returns focus to History' $r ($r -eq '[false,false,"ai-history-btn"]')
    $mem1 = Main-MB
    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 3
    $r = J "$P await until(() => aiChat.on, 8000); const open = !E('ai-panel').classList.contains('hidden'); const w = E('ai-panel').offsetWidth; E('ai-history-btn').click(); await pause(500); const titles = [...E('ai-hist-list').querySelectorAll('.ai-hist-title')].map(x => x.textContent); E('ai-hist-list').querySelector('li[data-id=\""$giraffe\""] [data-act=open]').click(); await pause(500); return JSON.stringify([open, w, titles.includes('Giraffe facts'), aiChat.conv.id === '$giraffe', aiChat.conv.messages.map(m => m.role + ':' + m.state).join(','), E('ai-log').querySelectorAll('.ai-msg').length])"
    T 'C14 After a restart: panel open at its saved width; the conversation is listed and opens' $r ($r -eq '[true,420,true,true,"user:complete,assistant:complete",2]')

    # C15 Reloading the window mid-reply: the request ends, the partial reply is kept as incomplete.
    $r = J "$P await send('Reload @slow'); await until(() => aiChat.req && aiChat.req.msg.text.includes('Line 22'), 15000); await pause(400); return aiChat.conv.id"
    $rid = $r
    [void](Eval "location.reload()")
    Start-Sleep -Milliseconds 1500
    $t0 = Get-Date
    $r = $null
    for ($i = 0; $i -lt 40; $i++) { try { $r = Eval "(async () => { try { return await invoke('cmd_ai_chat_active'); } catch (e) { return 'x'; } })()"; if ($r -eq 0) { break } } catch {}; Start-Sleep -Milliseconds 250 }
    T 'C15 After a reload no request is left running' $r ($r -eq 0)
    $cc = Curl-Children
    T 'C15 ...and no transport process' $cc ($cc -eq 0)
    Start-Sleep -Seconds 2
    $r = J "$P await until(() => typeof aiChat !== 'undefined' && aiChat.on, 8000); const h = await invoke('cmd_ai_history_get', { id: '$rid' }); const m = h.messages[h.messages.length - 1]; return JSON.stringify([m.role, m.state, m.error, m.text.includes('Line 1 ')])"
    T 'C15 The interrupted reply is in history, tagged incomplete' $r ($r -match '^\["assistant","incomplete","interrupted",true\]$')

    # C16 History off: memory only. Nothing written; earlier conversations hidden, not deleted.
    $before = Hist-Text
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(300); await setChk('ai-history', false); closeSettings(); await pause(200); E('ai-new').click(); await send('Not to be kept @md'); await idle(); await send('Second private turn'); await idle(); await pause(500); const unsaved = !E('ai-unsaved').hidden; E('ai-history-btn').click(); await pause(500); const st = E('ai-hist-status').textContent; const n = E('ai-hist-list').children.length; E('ai-history-btn').click(); return JSON.stringify([unsaved, n, st, aiChat.conv.messages.length])"
    $o = $r | ConvertFrom-Json
    T 'C16 History off: "Not saved" shown, earlier conversations hidden with a count' $r ($o[0] -eq $true -and $o[1] -eq 0 -and $o[2] -match '^History is off .* \d+ conversations saved earlier are hidden until you clear history\.$' -and $o[3] -eq 4)
    T 'C16 History off: the file is untouched' 'compare' ((Hist-Text) -eq $before)
    $r = J "$P try { const r = await invoke('cmd_ai_history_put', { conversation: { id: 'forged1', title: 'x', created: 1, updated: 1, provider: '', model: '', messages: [{ id: 'm1', role: 'user', text: 'forged', at: 1, state: 'complete' }] } }); return JSON.stringify(r); } catch (e) { return 'refused'; }"
    T 'C16 History off: a direct save is refused or ignored' $r ($r -eq '{"saved":false,"title":null}' -or $r -eq 'refused')
    T 'C16 ...and the file is still untouched' 'compare' ((Hist-Text) -eq $before)
    $memConv = J "$P return aiChat.conv.id"
    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 3
    $r = J "$P await until(() => aiChat.on, 8000); return JSON.stringify([aiChat.conv.messages.length, (await invoke('cmd_ai_history_list', { query: '' })).hiddenCount > 0])"
    T 'C16 After a restart with history off, the memory-only conversation is gone' $r ($r -eq '[0,true]')
    T 'C16 ...and it never reached the file' $memConv (-not (Hist-Text).Contains($memConv))
    $r = J "$P await send('Kept once history is on'); await idle(); openSettings(); showSettingsTab('ai'); await pause(300); await setChk('ai-history', true); closeSettings(); await pause(300); await aiChat.saveChain; const h = await invoke('cmd_ai_history_get', { id: aiChat.conv.id }); return JSON.stringify([!!h, h && h.messages.length, E('ai-unsaved').hidden])"
    T 'C16 Turning history on saves the open conversation' $r ($r -eq '[true,2,true]')

    # C17 Delete one; Clear all (with confirmation); neither comes back from a late save.
    $r = J "$P window.__ask = window.appAsk; let asked = ''; window.appAsk = async (t) => { asked = t; return true; }; E('ai-history-btn').click(); await pause(500); const n0 = E('ai-hist-list').children.length; const li = E('ai-hist-list').querySelector('li[data-id=\""$giraffe\""]'); li.querySelector('[data-act=delete]').click(); await pause(800); const n1 = E('ai-hist-list').children.length; const gone = !E('ai-hist-list').querySelector('li[data-id=\""$giraffe\""]'); const put = await invoke('cmd_ai_history_put', { conversation: { id: '$giraffe', title: 'back', created: 1, updated: Date.now(), provider: '', model: '', messages: [{ id: 'm1', role: 'user', text: 'zombie', at: 1, state: 'complete' }] } }); window.appAsk = window.__ask; return JSON.stringify([n1 === n0 - 1, gone, asked.startsWith('Delete \""Giraffe facts\""'), put.saved])"
    T 'C17 Delete asks first, removes the conversation, and a late save cannot bring it back' $r ($r -eq '[true,true,true,false]')
    $r = J "$P let asked = ''; window.__ask = window.appAsk; window.appAsk = async (t) => { asked = t; return false; }; E('ai-hist-clear').click(); await pause(500); const kept = E('ai-hist-list').children.length; window.appAsk = async (t) => true; await send('x'); E('ai-hist-clear').click(); await pause(1000); window.appAsk = window.__ask; const l = await invoke('cmd_ai_history_list', { query: '' }); return JSON.stringify([kept > 0, l.conversations.length, E('ai-hist-status').textContent, aiChat.conv.messages.length, await active()])"
    T 'C17 Clear history: No keeps everything; Yes removes everything and stops any reply' $r ($r -eq '[true,0,"No saved conversations.",0,0]')
    T 'C17 The history file is gone after Clear' (Test-Path $hist) (-not (Test-Path $hist))
    [void](J "$P E('ai-history-btn').click(); return 1")

    # C18 Retention: applied when the file is read and when it is saved.
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $old = $now - 40 * 86400000
    $mk = { param($id, $t, $text) "{`"id`":`"$id`",`"title`":`"$id`",`"created`":$t,`"updated`":$t,`"provider`":`"compatible`",`"model`":`"mock-model`",`"messages`":[{`"id`":`"m-$id`",`"role`":`"user`",`"text`":`"$text`",`"at`":$t,`"state`":`"complete`"}]}" }
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(300); await setVal('ai-retention', '30'); const d = ai.view.config.historyRetentionDays; closeSettings(); return d"
    T 'C18 Retention set to 30 days' $r ($r -eq 30)
    Stop-App
    [IO.File]::WriteAllText($hist, ('{"version":1,"conversations":[' + (& $mk 'recentconv' $now 'recent one') + ',' + (& $mk 'ancientconv' $old 'ancient one') + ']}'), (New-Object Text.UTF8Encoding($false)))
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 3
    $r = J "$P await until(() => aiChat.on, 8000); const l = await invoke('cmd_ai_history_list', { query: '' }); return l.conversations.map(c => c.id).join(',')"
    T 'C18 A conversation older than the retention period is not listed after a restart' $r ($r -eq 'recentconv')
    $r = J "$P await send('A new one'); await idle(); await aiChat.saveChain; return 1"
    $ht = Hist-Text
    T 'C18 ...and it is gone from the file at the next save' 'ancientconv' ($ht.Contains('recentconv') -and -not $ht.Contains('ancientconv'))

    # C19 A damaged file: read-only with a message, never overwritten; Clear moves it aside.
    Stop-App
    Set-Content $hist '{"version":1,"conversations":[{"id":"bro' -Encoding UTF8 -NoNewline
    $bad = Get-Content $hist -Raw
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 3
    $r = J "$P await until(() => aiChat.on, 8000); E('ai-history-btn').click(); await pause(500); const st = E('ai-hist-status').textContent; E('ai-history-btn').click(); await send('After damage'); await idle(); await aiChat.saveChain; await pause(300); return JSON.stringify([st, E('ai-status').hidden, E('ai-status').textContent, last().state])"
    $o = $r | ConvertFrom-Json
    T 'C19 Damaged file: History explains it; chatting still works; the save failure is shown' $r ($o[0] -match "couldn't be read" -and $o[1] -eq $false -and $o[2] -match "read-only|couldn't be read" -and $o[3] -eq 'complete')
    T 'C19 The damaged file is untouched' 'compare' ((Get-Content $hist -Raw) -eq $bad)
    $r = J "$P window.__ask = window.appAsk; window.appAsk = async () => true; E('ai-history-btn').click(); await pause(500); E('ai-hist-clear').click(); await pause(1000); window.appAsk = window.__ask; const st = E('ai-hist-status').textContent; E('ai-history-btn').click(); await send('Fresh start'); await idle(); await aiChat.saveChain; return JSON.stringify([st, (await invoke('cmd_ai_history_list', { query: '' })).conversations.length])"
    T 'C19 Clear: the damaged file is kept aside and history works again' "$r / damaged kept: $(Test-Path $damaged)" ($r -eq '["No saved conversations.",1]' -and (Test-Path $damaged) -and (Get-Content $damaged -Raw) -eq $bad)

    # C20 Another window (Help) cannot reach the chat or history commands.
    $hp = $(if ($env:NOTEPADMD_TEST_PORT) { [int]$env:NOTEPADMD_TEST_PORT } else { 9333 })
    [void](J "await invoke('cmd_help_open', { theme: 'light' }); return 1")
    $ht = $null
    for ($i = 0; $i -lt 30; $i++) { $ht = @((Invoke-RestMethod "http://127.0.0.1:$hp/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.url -match '/help\.html' }); if ($ht.Count) { break }; Start-Sleep -Milliseconds 250 }
    if ($ht.Count) {
        $hws = New-Object System.Net.WebSockets.ClientWebSocket
        $hws.ConnectAsync([Uri]$ht[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
        $expr = "(async () => { if (!window.__TAURI_INTERNALS__) return 'no ipc'; const out = []; for (const [c, a] of [['cmd_ai_chat_start', { conversationId: 'x1', turns: [{ role: 'user', text: 'hi' }] }], ['cmd_ai_chat_cancel_all', {}], ['cmd_ai_chat_active', {}], ['cmd_ai_history_list', { query: '' }], ['cmd_ai_history_get', { id: 'x1' }], ['cmd_ai_history_clear', {}], ['cmd_ai_history_export', { id: 'x1' }]]) { try { await window.__TAURI_INTERNALS__.invoke(c, a); out.push('ALLOWED'); } catch (e) { out.push('denied'); } } return out.join(','); })()"
        $msg = @{ id = 1; method = 'Runtime.evaluate'; params = @{ expression = $expr; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 6 -Compress
        $b = [Text.Encoding]::UTF8.GetBytes($msg)
        $hws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
        $buf = New-Object byte[] 65536
        $sb = New-Object Text.StringBuilder
        do { $rr = $hws.ReceiveAsync([ArraySegment[byte]]$buf, [Threading.CancellationToken]::None).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $rr.Count)) } while (-not $rr.EndOfMessage)
        $r = ($sb.ToString() | ConvertFrom-Json).result.result.value
        $hws.Dispose()
    } else { $r = 'help window not found' }
    T 'C20 The Help window cannot start, stop, list, read, clear or export chats' $r ($r -eq 'no ipc' -or $r -eq (@('denied') * 7 -join ','))
    $r = J "$P return (await invoke('cmd_ai_history_list', { query: '' })).conversations.length"
    T 'C20 ...and history is unchanged' $r ($r -eq 1)

    # C20b Settings export/import never carry the panel's state.
    $r = J "$P const ex = JSON.stringify(exportableSettings()); const o = settings.aiOpen, w = settings.aiWidth; applyImportedSettings({ kind: 'settings', settings: { aiOpen: !o, aiWidth: 999 } }); await pause(300); return JSON.stringify([/aiOpen|aiWidth/.test(ex), settings.aiOpen === o, settings.aiWidth === w])"
    T 'C20b Settings export leaves out the panel state; importing it changes nothing' $r ($r -eq '[false,true,true]')

    # C20c An actual Advanced Find pop-out (window popout-N), evaluated in its own page. Its own bridge
    # is refused every command, a permitted app command included: Tauri's capability covers "main"
    # only, so the call never reaches the app-wide window check or the AI main-window check (that
    # check is tested on its own in Rust: ai::tests::only_the_main_window_may_use_the_assistant).
    # The pop-out's page is filled by the main page's code and reaches the app through the main
    # window's bridge (window.opener), as Advanced Find does. Arguments are well formed throughout.
    $conv = J "$P const l = (await invoke('cmd_ai_history_list', { query: '' })).conversations; return JSON.stringify(await invoke('cmd_ai_history_get', { id: l[0].id }))"
    $r = J "$P openFindBar(true); await pause(400); advPopBtn.click(); await pause(1500); return JSON.stringify([advPoppedOut(), !!advPopup && advPane.ownerDocument !== document])"
    T 'C20c Advanced Find pops out into its own window' $r ($r -eq '[true,true]')
    $pt = $null
    for ($i = 0; $i -lt 30; $i++) { $pt = @((Invoke-RestMethod "http://127.0.0.1:$hp/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.title -match '^Advanced Find' }); if ($pt.Count) { break }; Start-Sleep -Milliseconds 250 }
    Mock-Reset
    if ($pt.Count) {
        $pws = New-Object System.Net.WebSockets.ClientWebSocket
        $pws.ConnectAsync([Uri]$pt[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
        $convJs = $conv.Replace('\', '\').Replace("'", "\'")
        $expr = "(async () => { const I = window.__TAURI_INTERNALS__; if (!I) return JSON.stringify({ ipc: false }); const conv = JSON.parse('$convJs'); const id = conv.id; const ch = '__CHANNEL__:' + I.transformCallback(() => {}); let info; try { info = 'ALLOWED ' + (await I.invoke('cmd_app_info')).version; } catch (e) { info = 'denied: ' + e; } const calls = [['cmd_ai_chat_start', { conversationId: 'popout-x', turns: [{ role: 'user', text: 'from the pop-out' }], onEvent: ch }], ['cmd_ai_chat_cancel', { requestId: 1 }], ['cmd_ai_chat_cancel_all', {}], ['cmd_ai_chat_active', {}], ['cmd_ai_history_list', { query: '' }], ['cmd_ai_history_get', { id }], ['cmd_ai_history_put', { conversation: { ...conv, title: 'Changed from the pop-out' } }], ['cmd_ai_history_rename', { id, title: 'Renamed from the pop-out' }], ['cmd_ai_history_delete', { id }], ['cmd_ai_history_clear', {}], ['cmd_ai_history_export', { id }]]; const out = []; for (const [c, a] of calls) { try { await I.invoke(c, a); out.push(c + '=ALLOWED'); } catch (e) { out.push(c + '=' + String(e)); } } let viaMain; try { viaMain = 'ALLOWED ' + (await window.opener.__TAURI_INTERNALS__.invoke('cmd_app_info')).version; } catch (e) { viaMain = 'denied: ' + e; } return JSON.stringify({ ipc: true, label: I.metadata && I.metadata.currentWindow && I.metadata.currentWindow.label, info, viaMain, out }); })()"
        $msg = @{ id = 1; method = 'Runtime.evaluate'; params = @{ expression = $expr; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 6 -Compress
        $b = [Text.Encoding]::UTF8.GetBytes($msg)
        $pws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
        $buf = New-Object byte[] 65536
        $sb = New-Object Text.StringBuilder
        do { $rr = $pws.ReceiveAsync([ArraySegment[byte]]$buf, [Threading.CancellationToken]::None).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $rr.Count)) } while (-not $rr.EndOfMessage)
        $resp = $sb.ToString() | ConvertFrom-Json
        $pws.Dispose()
        $pr = $resp.result.result.value
        if (-not $pr) { $pr = 'no value: ' + $sb.ToString().Substring(0, [Math]::Min(300, $sb.Length)) }
    } else { $pr = 'pop-out window not found' }
    $po = $null; try { $po = $pr | ConvertFrom-Json } catch { }
    T 'C20c The pop-out has the app bridge and is its own window (popout-N)' $pr ($po -and $po.ipc -and "$($po.label)" -match '^popout-\d+$')
    T 'C20c Its own bridge is refused a permitted app command too (cmd_app_info: capability covers main only)' "$($po.info)" ($po -and "$($po.info)" -eq 'denied: Command cmd_app_info not allowed by ACL')
    T 'C20c From the pop-out page, Advanced Find reaches a permitted app command through the main window' "$($po.viaMain)" ($po -and "$($po.viaMain)" -match '^ALLOWED \d')
    $bad = @($po.out | Where-Object { $_ -notmatch '^(cmd_ai_[a-z_]+)=Command \1 not allowed by ACL$' })
    T 'C20c Its own bridge is refused all 11 chat and history commands' $(if ($bad.Count) { $bad -join ' | ' } else { "$(@($po.out).Count) refused" }) ($po -and @($po.out).Count -eq 11 -and $bad.Count -eq 0)
    $r = J "$P const l = (await invoke('cmd_ai_history_list', { query: '' })).conversations; const c = await invoke('cmd_ai_history_get', { id: l[0].id }); return JSON.stringify([l.length, JSON.stringify(c) === JSON.stringify($conv), await invoke('cmd_ai_chat_active')])"
    T 'C20c ...nothing changed: history the same, no request started, no provider call, no transport process' "$r / mock requests: $((Mock-Lines).Count) / curl: $(Curl-Children)" ($r -eq '[1,true,0]' -and (Mock-Lines).Count -eq 0 -and (Curl-Children) -eq 0)
    $r = J "$P advPopBtn.click(); await pause(800); closeFindBar && closeFindBar(); await pause(200); return JSON.stringify([advPoppedOut(), advPane.ownerDocument === document])"
    T 'C20c Advanced Find goes back into the main window' $r ($r -eq '[false,true]')

    # C21 Nothing left running; nothing from the document ever sent; memory.
    $mem2 = Main-MB
    $r = J "$P return await active()"
    $cc = Curl-Children
    T 'C21 At the end: no request running and no transport process' "active=$r curl=$cc" ($r -eq 0 -and $cc -eq 0)
    $posts = @(Mock-Lines | Where-Object { $_ -match '^POST' })
    $leaks = @($posts | Where-Object { $_ -match 'doc=yes|key=yes' })
    T 'C21 No request body (since the last reset) held document text or a key' "$($posts.Count) posts, $($leaks.Count) leaks" ($leaks.Count -eq 0)
    $hits = @(Get-ChildItem $data -Recurse -File -Filter 'ai-*' | Where-Object { (Get-Content $_.FullName -Raw -ErrorAction SilentlyContinue) -match 'DOCSENTINEL' })
    T 'C21 No AI file in the data folder holds document text' ($hits.Name -join ',') ($hits.Count -eq 0)
    M 'Main process private memory: start / after chats / at end (MB)' "$mem0 / $mem1 / $mem2"
    $r = J "$P resetSettings(); await pause(800); return String(await invoke('cmd_ai_enabled'))"
    Stop-App

    # ================= B: native adapters and export (fixture build) =================
    if (-not (Test-Path $FixtureExe)) {
        T 'B00 Fixture build present (part B)' 'not built: part B NOT RUN' $false
    } else {
        Clear-Ai
        $env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
        $env:NOTEPADMD_AI_EXPORT_PATH = "$work\export.md"
        Remove-Item "$work\export.md" -ErrorAction SilentlyContinue
        Start-App $FixtureExe "$work\doc.md"
        Start-Sleep -Seconds 3
        $expectPath = @{ openai = 'POST /v1/responses'; anthropic = 'POST /v1/messages'; gemini = 'POST /v1beta/models/mock-model:streamGenerateContent' }
        foreach ($prov in 'openai', 'anthropic', 'gemini') {
            $r = Setup-Ai $prov '' $true
            T "B01 $prov on with a key and a model" $r ($r -eq "true|$prov|mock-model|true")
            Mock-Reset
            $r = J "$P if (E('ai-panel').classList.contains('hidden')) E('tb-ai').click(); await pause(200); E('ai-new').click(); await send('Hello $prov'); await idle(); return JSON.stringify([last().state, last().finish, last().text])"
            $l = (Mock-Lines) -join ' | '
            T "B02 $prov streams a reply to completion" "$r / $l" ($r -eq "[`"complete`",`"stop`",`"Mock reply from $prov.`"]" -and $l -eq "$($expectPath[$prov]) prov=$prov scen=hello doc=no key=no auth=ok")
            $outs = foreach ($cs in @(@('e401', 'error', 'auth'), @('e429', 'error', 'rate_limited'), @('malformed', 'error', 'malformed'), @('midfail', 'error', 'unavailable'), @('partial', 'incomplete', 'interrupted'))) {
                $x = J "$P await send('Try @$($cs[0])'); await idle(); return last().state + '/' + last().error"
                "$($cs[0])=$x" + $(if ($x -eq "$($cs[1])/$($cs[2])") { '' } else { ' (expected ' + $cs[1] + '/' + $cs[2] + ')' })
            }
            T "B03 $prov typed failures" ($outs -join ', ') (-not (($outs -join ' ') -match 'expected'))
            $r = J "$P await send('Count @slow'); await streaming(); const t0 = performance.now(); E('ai-stop').click(); await until(async () => (await active()) === 0, 5000); return JSON.stringify([last().state, await active(), Math.round(performance.now() - t0)])"
            $o = $r | ConvertFrom-Json
            T "B04 $prov Stop ends the request" "$r curl=$(Curl-Children)" ($o[0] -eq 'cancelled' -and $o[1] -eq 0 -and (Curl-Children) -eq 0)
            M "Cancel to idle ($prov)" "$($o[2]) ms"
        }
        # Export: the fixture build writes to NOTEPADMD_AI_EXPORT_PATH instead of showing the dialog.
        $r = J "$P await aiChat.saveChain; const id = aiChat.conv.id; E('ai-history-btn').click(); await pause(500); E('ai-hist-list').querySelector('li[data-id=\""' + id + '\""] [data-act=export]').click(); await pause(1000); return E('ai-hist-status').textContent"
        $md = $(if (Test-Path "$work\export.md") { Get-Content "$work\export.md" -Raw -Encoding UTF8 } else { '' })
        T 'B05 Export writes Markdown with headings per turn and state notes' "$r / $($md.Length) chars" ($r -like 'Exported to *' -and $md -match '(?m)^# Hello gemini' -and $md -match '(?m)^## You' -and $md -match '(?m)^## Assistant \(mock-model\)' -and $md -match '_\(incomplete\)_' -and $md -match '_\(stopped\)_' -and $md -match '_\(failed\)_' -and -not $md.Contains('DOCSENTINEL'))
        $l = @(Mock-Lines | Where-Object { $_ -match 'doc=yes|key=yes' })
        T 'B06 No native request body held document text or the key' $l.Count ($l.Count -eq 0)
        $r = J "$P resetSettings(); await pause(800); return String(await invoke('cmd_ai_enabled'))"
        T 'B07 Reset after the fixture run' $r ($r -eq 'false')
        Stop-App
        Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL
        Remove-Item Env:NOTEPADMD_AI_EXPORT_PATH
    }
} finally {
    try { Stop-App } catch {}
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_AI_EXPORT_PATH -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
$metrics | Format-Table -AutoSize | Out-String -Width 200
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
