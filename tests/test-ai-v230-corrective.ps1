param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.3.0 corrective stage (A1-A3, 012-018), through the real window. Set-up copied
# from test-ai-v230-stageC.ps1. Original Stage C description follows: the two Stage B balance
# carry-overs (balance saves bound to the account being edited; a key change makes an old balance
# unusable, also across a failed ledger write and a restart), Current document and selected text
# only (REF-17/18), the session Web preference and the context/Web matrix (REF-09/19), and what a
# web search request carries (REF-20) with its disclosure (REF-10). Needs a test build (features
# ai-fixture,test-hooks): native provider hosts are replaced by a fake provider on this PC (an
# HttpListener on 127.0.0.1) that saves every request body. No request leaves the PC. Keys,
# documents and conversations are synthetic. The provenance rules are also tested in Rust
# (src-tauri/src/ai/scope.rs, context/tests.rs, usage.rs, secrets.rs, mod.rs).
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
$work = "$sp\work-aiK"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work, "$work\bodies" | Out-Null
$hist = "$data\ai-history.json"
$ledger = "$data\ai-usage.json"
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", $hist, "$data\ai-history.damaged.json", "$data\ai-history.json.tmp", $ledger, "$data\ai-usage.damaged.json", "$data\ai-usage.json.tmp", "$data\ai-provenance.key", "$data\ai-usage.v1.json")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
$mockLog = "$work\mock.log"
function Mock-Lines { if (Test-Path $mockLog) { @(Get-Content $mockLog | Where-Object { $_ }) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline; Get-ChildItem "$work\bodies" -File -ErrorAction SilentlyContinue | Remove-Item -Force }
function Posts { @(Mock-Lines | Where-Object { $_ -match '^POST' }) }

$SENT = 'sk-TESTSENTINEL-c0c0a11e-ai-stageC-0000000000'
$enc = New-Object Text.UTF8Encoding($false)
function W([string]$p, [string]$t) { New-Item -ItemType Directory (Split-Path $p) -Force | Out-Null; [IO.File]::WriteAllText($p, $t, $enc) }
W "$work\doc.md" "# Private`r`n`r`nZQPRIVATE salary table and home address`r`n`r`nZQTWICE one ZQTWICE two`r`n`r`nZQDOCB tail`r`n`r`nÜnïcode ZQUNI 日本語 café 🌞 line one`r`nsecond line`r`n`r`n| a | b |`r`n|---|---|`r`n| ZQT1 | ZQT2 |`r`n"
foreach ($vf in @(@('a.md', 'zqvault a'), @('a.md.txt', 'zqvault b'), @('Sub\a.md', 'zqvault c'), @('ünï cöde.md', 'zqvault d'))) { W "$work\vault\$($vf[0])" $vf[1] }
W "$work\other.md" "# Other`r`n`r`nZQOTHERDOC text of another document`r`n"
$Wjs = $work.Replace('\', '\\')
function Hash1([string]$p) { (Get-FileHash $p -Algorithm SHA256).Hash }

# The newest request body, parsed.
function Last-Body {
    $f = @(Get-ChildItem "$work\bodies" -File | Sort-Object Name)
    if (-not $f.Count) { return $null }
    $raw = [IO.File]::ReadAllText($f[$f.Count - 1].FullName, $enc)
    [pscustomobject]@{ Raw = $raw; O = ($raw | ConvertFrom-Json) }
}
function Hist-Text { if (Test-Path $hist) { Get-Content $hist -Raw -Encoding UTF8 } else { '' } }
function Ledger-Text { if (Test-Path $ledger) { Get-Content $ledger -Raw -Encoding UTF8 } else { '' } }
function Reply([string]$t) { [IO.File]::WriteAllText("$work\reply.txt", $t.Replace("`r`n", "`n"), $enc) }

$port = Get-Random -Minimum 20000 -Maximum 40000
Mock-Reset
$job = Start-Job -ArgumentList $port, $work, $SENT -ScriptBlock {
    param($port, $work, $key)
    $handler = {
        param($c, $work, $key, $lock)
        $q = $c.Request
        $path = $q.Url.AbsolutePath
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream, [Text.Encoding]::UTF8); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $h = $q.Headers
        $kv = if ($h['x-goog-api-key']) { $h['x-goog-api-key'] } elseif ($h['x-api-key']) { $h['x-api-key'] } elseif ($h['Authorization']) { $h['Authorization'] -replace '^Bearer ', '' } else { '' }
        $auth = if (-not $kv) { 'none' } elseif ($kv -eq $key) { 'ok' } else { 'other' }
        $prov = if ($path -like '*/responses') { 'openai' } elseif ($path -like '*/messages') { 'anthropic' } elseif ($path -like '*streamGenerateContent*') { 'gemini' } elseif ($path -like '*/chat/completions') { 'compatible' } else { 'models' }
        $newest = $body
        try {
            $o = $body | ConvertFrom-Json
            $arr = $(if ($o.messages) { $o.messages } elseif ($o.input) { $o.input } elseif ($o.contents) { $o.contents } else { $null })
            if ($arr) { $u = @($arr | Where-Object { $_.role -eq 'user' }); if ($u.Count) { $newest = $u[$u.Count - 1] | ConvertTo-Json -Depth 8 -Compress } }
        } catch {}
        $ms = [regex]::Matches($newest, '@([a-z0-9]+)')
        $scen = if ($ms.Count) { $ms[$ms.Count - 1].Groups[1].Value } else { 'hello' }
        $line = "$($q.HttpMethod) $path prov=$prov scen=$scen key=$(if ($body.Contains($key)) { 'yes' } else { 'no' }) auth=$auth"
        [Threading.Monitor]::Enter($lock)
        try {
            [IO.File]::AppendAllText("$work\mock.log", $line + "`n")
            if ($q.HttpMethod -eq 'POST') { $n = @(Get-ChildItem "$work\bodies" -File).Count + 1; [IO.File]::WriteAllText(("$work\bodies\{0:D4}.json" -f $n), $body, (New-Object Text.UTF8Encoding($false))) }
        } finally { [Threading.Monitor]::Exit($lock) }
        if ($prov -eq 'models') {
            $b = [Text.Encoding]::UTF8.GetBytes('{"object":"list","data":[{"id":"mock-model","object":"model"}]}')
            $c.Response.ContentType = 'application/json'
            $c.Response.OutputStream.Write($b, 0, $b.Length)
            $c.Response.Close()
            return
        }
        $r = $c.Response
        if ($scen -eq 'e500') {
            # A server error: the reply doesn't say whether the provider did (billable) work.
            $r.StatusCode = 500
            $b = [Text.Encoding]::UTF8.GetBytes('{"error":{"type":"api_error","message":"Internal server error"}}')
            $r.ContentType = 'application/json'
            $r.OutputStream.Write($b, 0, $b.Length)
            $r.Close()
            return
        }
        if ($scen -eq 'e401') {
            $r.StatusCode = 401
            $b = [Text.Encoding]::UTF8.GetBytes('{"error":{"type":"authentication_error","code":"invalid_api_key","message":"no"}}')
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
        $NL = "`n"
        $Ev = { param($name, $json) "event: $name$NL" + "data: $json$NL$NL" }
        $Text = {
            param($t)
            $j = ConvertTo-Json -InputObject ([string]$t) -Compress
            switch ($prov) {
                'compatible' { "data: {`"choices`":[{`"index`":0,`"delta`":{`"content`":$j}}]}`n`n" }
                'openai' { & $Ev 'response.output_text.delta' ('{"type":"response.output_text.delta","delta":' + $j + '}') }
                'anthropic' { & $Ev 'content_block_delta' ('{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":' + $j + '}}') }
            }
        }
        $Usage = '{"input_tokens":9000,"input_tokens_details":{"cached_tokens":100},"output_tokens":40,"output_tokens_details":{"reasoning_tokens":12}}'
        $WebUsage = '{"input_tokens":9000,"input_tokens_details":{"cached_tokens":100},"output_tokens":40,"output_tokens_details":{"reasoning_tokens":12},"tool_usage":{"web_search":{"num_requests":1}}}'
        $End = switch ($prov) {
            'compatible' { "data: {`"choices`":[{`"index`":0,`"delta`":{},`"finish_reason`":`"stop`"}],`"usage`":{`"prompt_tokens`":7,`"completion_tokens`":3}}`n`ndata: [DONE]`n`n" }
            'openai' { & $Ev 'response.completed' ('{"type":"response.completed","response":{"status":"completed","usage":' + $Usage + '}}') }
            'anthropic' { (& $Ev 'message_delta' '{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":2000,"output_tokens":30}}') + (& $Ev 'message_stop' '{"type":"message_stop"}') }
        }
        try {
            if ($prov -eq 'anthropic') { & $W (& $Ev 'message_start' '{"type":"message_start","message":{"usage":{"input_tokens":2000,"output_tokens":1}}}') }
            switch ($scen) {
                'hang' { & $W (& $Text 'Waiting'); Start-Sleep -Seconds 40 }
                'nousage' { & $W (& $Text 'No usage here.'); & $W (& $Ev 'response.completed' '{"type":"response.completed","response":{"status":"completed"}}') }
                'r' { $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8); & $W (& $Text $t); & $W $End }
                'web' {
                    if ($prov -eq 'openai') {
                        # The text: "Rust 1.99 is out (blog). Docs here." Two sources are safe; a script URL,
                        # a URL with a password and a data: URL are not and must never be shown.
                        & $W (& $Ev 'response.output_item.added' '{"type":"response.output_item.added","item":{"type":"web_search_call","id":"ws1","status":"in_progress"}}')
                        & $W (& $Text 'Rust 1.99 is out (blog). ')
                        & $W (& $Text 'Docs here.')
                        $ann = '[{"type":"url_citation","start_index":18,"end_index":24,"url":"https://blog.rust-lang.example/1.99","title":"Rust 1.99 <img src=x onerror=window.__pwned=9>"},' +
                            '{"type":"url_citation","start_index":0,"end_index":5,"url":"javascript:window.__pwned=1","title":"x"},' +
                            '{"type":"url_citation","start_index":0,"end_index":5,"url":"https://user:pw@evil.example/","title":"x"},' +
                            '{"type":"url_citation","start_index":0,"end_index":5,"url":"data:text/html,<b>x</b>","title":"x"},' +
                            '{"type":"url_citation","start_index":25,"end_index":35,"url":"https://docs.example/guide?a=1&b=2","title":"Guide"}]'
                        & $W (& $Ev 'response.completed' ('{"type":"response.completed","response":{"status":"completed","output":[{"type":"web_search_call","id":"ws1","status":"completed","action":{"type":"search","query":"rust release"}},{"type":"message","content":[{"type":"output_text","text":"Rust 1.99 is out (blog). Docs here.","annotations":' + $ann + '}]}],"usage":' + $WebUsage + '}}'))
                    } else {
                        & $W (& $Ev 'content_block_start' '{"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"s1","name":"web_search","input":{}}}')
                        & $W (& $Ev 'content_block_delta' '{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"query\": \"weather paris\"}"}}')
                        & $W (& $Ev 'content_block_stop' '{"type":"content_block_stop","index":0}')
                        & $W (& $Ev 'content_block_start' '{"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"s1","content":[{"type":"web_search_result","url":"https://w.example/paris","title":"Paris","encrypted_content":"zz"}]}}')
                        & $W (& $Ev 'content_block_stop' '{"type":"content_block_stop","index":1}')
                        & $W (& $Ev 'content_block_start' '{"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}')
                        & $W (& $Ev 'content_block_delta' '{"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://w.example/paris","title":"Paris","cited_text":"sunny","encrypted_index":"x"}}}')
                        & $W (& $Ev 'content_block_delta' '{"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"javascript:window.__pwned=4","title":"bad","cited_text":"x","encrypted_index":"x"}}}')
                        & $W (& $Ev 'content_block_delta' '{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"It is sunny 🌞."}}')
                        & $W (& $Ev 'content_block_stop' '{"type":"content_block_stop","index":2}')
                        & $W (& $Ev 'content_block_start' '{"type":"content_block_start","index":3,"content_block":{"type":"web_search_tool_result","tool_use_id":"s2","content":{"type":"web_search_tool_result_error","error_code":"max_uses_exceeded"}}}')
                        & $W (& $Ev 'content_block_stop' '{"type":"content_block_stop","index":3}')
                        & $W (& $Ev 'message_delta' '{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":2000,"output_tokens":30,"cache_read_input_tokens":50,"server_tool_use":{"web_search_requests":1}}}')
                        & $W (& $Ev 'message_stop' '{"type":"message_stop"}')
                    }
                }
                'webr' {
                    # A searched reply whose text comes from reply.txt (no citations).
                    $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8)
                    & $W (& $Text $t)
                    & $W (& $Ev 'response.completed' ('{"type":"response.completed","response":{"status":"completed","output":[{"type":"web_search_call","id":"ws1","status":"completed","action":{"type":"search","query":"q"}}],"usage":' + $WebUsage + '}}'))
                }
                default { & $W (& $Text 'Mock reply '); & $W (& $Text "from $prov."); & $W $End }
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
    $deadline = (Get-Date).AddMinutes(30)
    $jobs = New-Object System.Collections.ArrayList
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($t.Result).AddArgument($work).AddArgument($key).AddArgument($lock)
        [void]$jobs.Add(@($ps, $ps.BeginInvoke()))
    }
    $l.Stop()
}
for ($i = 0; $i -lt 40; $i++) {
    try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 }
}
Mock-Reset

$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$chat = "const E = (id) => document.getElementById(id); const send = async (text) => { const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=20000) => until(() => !aiChat.req, ms); const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const active = () => invoke('cmd_ai_chat_active'); const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(300); } }; const lastEl = () => [...E('ai-log').querySelectorAll('.ai-assistant')].pop(); const webOn = async () => { if (E('ai-web-toggle').getAttribute('aria-pressed') !== 'true') E('ai-web-toggle').click(); await pause(100); }; const ask = async (text, web) => { await panel(); if (web) await webOn(); await send(text); await idle(); await pause(400); return last(); };"
$P = "$wait $set $chat"

function Curl-Children {
    if (-not $script:proc) { return 0 }
    @(Get-CimInstance Win32_Process -Filter "Name='curl.exe' AND ParentProcessId=$($script:proc.Id)" -ErrorAction SilentlyContinue).Count
}
# Settings > AI Assistant: on, the given provider and a hand-entered model, a key, then closed.
function Setup-Ai([string]$prov, [string]$model) {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', '$prov'); if ((ai.view.keys || {})['$prov'] !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', '$model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, c.profiles['$prov'].model, aiChat.on].join('|')"
}
# Settings > AI Assistant, then a script run there, then closed.
function In-Settings([string]$js) { J "$P openSettings(); showSettingsTab('ai'); await pause(500); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
# The Reset confirmation is a native dialog: the page's dialogApi.ask is replaced so the test can
# record the question and answer it (window.__askAnswer = false cancels).
$ASK = "dialogApi.ask = async (m, o) => { (window.__asks = window.__asks || []).push(String(m) + ' | ' + JSON.stringify(o || {})); return window.__askAnswer !== false; };"
$SYS = "The user turned on web search for this message. Search the web before you answer"
$EARLIER = '[Earlier answer written with web search.'

$Evidence = $env:NMD_CORR_EVIDENCE
function Keep-Body([string]$name) {
    if (-not $Evidence) { return }
    New-Item -ItemType Directory $Evidence -Force | Out-Null
    $f = @(Get-ChildItem "$work\bodies" -File | Sort-Object Name)
    if ($f.Count) { Copy-Item $f[$f.Count - 1].FullName (Join-Path $Evidence "$name.json") -Force }
}
function Count([string]$hay, [string]$needle) { ([regex]::Matches($hay, [regex]::Escape($needle))).Count }
# A ledger balance by account (pattern on the account key): "baseline/gGeneration", "absent" or "none".
function Bal([string]$pat) {
    $u = Ledger-Text
    if (-not $u) { return 'none' }
    $o = $u | ConvertFrom-Json
    $bs = $o.balances
    if ($null -eq $bs -and $o.data) { $bs = $o.data.balances }
    if ($null -eq $bs) { return 'absent' }
    $p = @($bs.PSObject.Properties | Where-Object { $_.Name -match $pat })
    if (-not $p.Count) { return 'absent' }
    $b = $p[0].Value.baseline
    if ($null -eq $b) { $b = 'null' }
    "$b/g$($p[0].Value.generation)"
}
function Gen([string]$pat) { $v = Bal $pat; if ($v -match '/g(\d+)$') { [int]$Matches[1] } else { -1 } }
function NoBal([string]$v) { $v -eq 'absent' -or $v -eq 'none' -or $v -match '^null/' }

$C = "const bal = async () => (await invoke('cmd_ai_usage')).balance; const typeBal = async (v) => { const i = E('ai-balance'); i.focus(); await pause(100); i.value = v; i.dispatchEvent(new Event('input')); await pause(50); return i; }; const cfgWith = (f) => { const c = JSON.parse(JSON.stringify(ai.view.config)); f(c); return invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); }; const errTxt = () => E('ai-balance-err').hidden ? '' : E('ai-balance-err').textContent;"
$CX = "const selEd = async (t) => { if (layoutMode === 'preview-only') { setLayoutMode('edit-only'); await pause(200); } /* v2.4.7: Markdown opens in Preview Only */ const v = editor.value; const i = v.indexOf(t); editor.focus(); editor.setSelectionRange(i, i + t.length); editor.dispatchEvent(new Event('select')); await pause(700); return i; }; const unselEd = async () => { editor.focus(); editor.setSelectionRange(3, 3); editor.dispatchEvent(new Event('select')); await pause(700); }; const toInput = async () => { E('ai-input').focus(); await pause(250); }; const setMode = async (m) => { acCtxSetMode(m, true); /* v2.4.0 Stage 2: the paperclip menu's choice (manual, this draft) */ await pause(300); await acCtxPrepare(); await pause(100); }; const wb = () => E('ai-web-toggle'); const ws = () => [wb().getAttribute('aria-pressed'), wb().classList.contains('on'), wb().classList.contains('suspended'), awEffective()].join(','); const webOff = async () => { if (wb().getAttribute('aria-pressed') === 'true') wb().click(); await pause(100); }; const newChat = async () => { await panel(); E('ai-new').click(); await pause(400); }; const selOnly = async (v) => { const b = E('ai-ctx-selonly'); if (b.checked !== v) { b.checked = v; b.dispatchEvent(new Event('change')); } await pause(300); await acCtxPrepare(); }; const lastUser = () => [...aiChat.conv.messages].reverse().find(m => m.role === 'user'); const tagOf = () => { const t = [...E('ai-log').querySelectorAll('.ai-web-tag')].pop(); return t ? t.textContent : ''; };"
$PC = "$P $C $CX"
$EARLY = 'Earlier messages of this conversation are included'
$WEBCTX = 'Web search is unavailable with this context selection. Choose None or Current document.'
$STALEB = 'changed while you were editing'

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    # Real input through Chromium's pipeline (CDP Input.*): a mouse click moves focus as a user's does.
    function Click-Sel([string]$css) {
        $r = Eval "(() => { const e = document.querySelector('$css'); const b = e.getBoundingClientRect(); return JSON.stringify([b.left + b.width / 2, b.top + Math.min(b.height / 2, 12)]); })()"
        $p = $r | ConvertFrom-Json
        foreach ($t in 'mousePressed', 'mouseReleased') { Cdp 'Input.dispatchMouseEvent' @{ type = $t; x = [double]$p[0]; y = [double]$p[1]; button = 'left'; clickCount = 1 } | Out-Null }
        Start-Sleep -Milliseconds 300
    }
    function Type-Real([string]$t) { Cdp 'Input.insertText' @{ text = $t } | Out-Null; Start-Sleep -Milliseconds 300 }
    function Enter-Real { Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13 } | Out-Null; Cdp 'Input.dispatchKeyEvent' @{ type = 'char'; key = 'Enter'; text = "`r" } | Out-Null; Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = 'Enter'; code = 'Enter'; windowsVirtualKeyCode = 13 } | Out-Null; Start-Sleep -Milliseconds 300 }
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    M 'Setup' $r
    M 'Setup web' (In-Settings "await setChk('ai-web', true); return String(ai.view.config.webSearch)")
    function Click-At([string]$css, [double]$dx, [double]$dy) {
        $p = (Eval "(() => { const b = document.querySelector('$css').getBoundingClientRect(); return JSON.stringify([b.left, b.top]); })()") | ConvertFrom-Json
        foreach ($t in 'mousePressed', 'mouseReleased') { Cdp 'Input.dispatchMouseEvent' @{ type = $t; x = [double]$p[0] + $dx; y = [double]$p[1] + $dy; button = 'left'; clickCount = 1 } | Out-Null }
        Start-Sleep -Milliseconds 300
    }
    #@SECTIONS@
    # ================= A3 (013): select first, then type normally (real input) =================
    $SELJS = "const now = () => { const x = acCtxItems(); return JSON.stringify([document.activeElement && document.activeElement.id, lastFocused, x.blocked || false, x.items.map(i => i.part + ':' + i.text).join('|'), acCtx.note, ws()]); }; const rectOf = (t) => { const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); let n; while ((n = w.nextNode())) { const i = n.data.indexOf(t); if (i >= 0) { const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + t.length); const b = r.getBoundingClientRect(); return JSON.stringify([b.left + 1, b.right - 1, b.top + b.height / 2]); } } return 'none'; };"
    function Drag-Real([double]$x1, [double]$x2, [double]$y) {
        Cdp 'Input.dispatchMouseEvent' @{ type = 'mousePressed'; x = $x1; y = $y; button = 'left'; clickCount = 1 } | Out-Null
        foreach ($k in 1..6) { Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseMoved'; x = $x1 + ($x2 - $x1) * $k / 6; y = $y; button = 'left'; buttons = 1 } | Out-Null }
        Cdp 'Input.dispatchMouseEvent' @{ type = 'mouseReleased'; x = $x2; y = $y; button = 'left'; clickCount = 1 } | Out-Null
        Start-Sleep -Milliseconds 700
    }
    function Key-Real([string]$key, [string]$code, [int]$vk, [int]$mod = 0, [int]$n = 1) {
        foreach ($i in 1..$n) { Cdp 'Input.dispatchKeyEvent' @{ type = 'rawKeyDown'; key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = $mod } | Out-Null; Cdp 'Input.dispatchKeyEvent' @{ type = 'keyUp'; key = $key; code = $code; windowsVirtualKeyCode = $vk; modifiers = $mod } | Out-Null }
        Start-Sleep -Milliseconds 300
    }
    $TARGET = 'salary table and home address'
    foreach ($lay in 'preview-ro', 'edit-only', 'preview-only', 'split') {
        $mode = if ($lay -eq 'preview-ro') { 'preview-only' } else { $lay }
        $null = J "$PC $SELJS await panel(); await newChat(); setLayoutMode('$mode'); await pause(600); await setMode('document'); if (wb().getAttribute('aria-pressed') !== 'true') wb().click(); await pause(200); await selOnly(true); E('ai-ctx-selonly').focus(); if ('$lay' === 'preview-ro') preview.setAttribute('contenteditable', 'false'); return 1"
        if ($mode -eq 'preview-only') {
            $pt = (J "$PC $SELJS return rectOf('$TARGET')") | ConvertFrom-Json
            Drag-Real $pt[0] $pt[1] $pt[2]
        } else {
            # A real click in the editor, then a real Shift+Right selection over the text.
            Click-At '#editor' 60 40
            $null = J "$PC const i = editor.value.indexOf('$TARGET'); editor.setSelectionRange(i, i); return 1"
            Key-Real 'ArrowRight' 'ArrowRight' 39 8 $TARGET.Length
        }
        M "A3 $lay after selecting" (J "$PC $SELJS return now()")
        Click-Sel '#ai-input'
        M "A3 $lay after real click on the composer" (J "$PC $SELJS return now()")
        Type-Real 'What does this say?'
        M "A3 $lay after typing" (J "$PC $SELJS await pause(900); return now()")
        Mock-Reset
        Enter-Real
        $null = J "$PC await idle(); await pause(300); return 1"
        $b = Last-Body
        $raw = if ($b) { $b.Raw } else { '' }
        $out = "posts=$(@(Posts).Count) target=$(Count $raw $TARGET) ZQTWICE=$(Count $raw 'ZQTWICE') ZQDOCB=$(Count $raw 'ZQDOCB') ZQPRIVATE=$(Count $raw 'ZQPRIVATE') status=" + (J "$PC return E('ai-status').hidden ? '' : E('ai-status').textContent")
        $how = if ($mode -eq 'preview-only') { 'real drag in the preview' } else { 'real click + Shift+Right in the editor' }
        T "A3-$lay [real] Web on, selected text only: $how, real click on the composer, real typing, real Enter: exactly the selection is sent" $out ($out -eq 'posts=1 target=1 ZQTWICE=0 ZQDOCB=0 ZQPRIVATE=0 status=')
        $null = J "$PC E('ai-input').value = ''; await selOnly(false); await webOff(); preview.setAttribute('contenteditable', 'true'); return 1"
    }
    # Coverage labels: [real] = CDP Input.* events through Chromium's input pipeline; [emulated] =
    # page script (DOM selection APIs, .focus(), synthetic events); [ipc] = direct Tauri IPC; every
    # provider is the fixture (no live provider is contacted).
    $VJ = "$work\vault".Replace('\', '\\')
    $VP = "const V = '$VJ'; const vrow = (p) => vault.rows.some((r) => r.kind === 'node' && r.key === vkey(p)); const vmenu = async (p) => { const el = p ? document.querySelector('#vault-body .vault-row[data-key=`"' + CSS.escape(vkey(p)) + '`"]') : E('vault-body'); el.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 60, clientY: 60 })); await pause(80); return [...ctxMenu.querySelectorAll('button')]; }; const vpick = async (p, label) => { const b = (await vmenu(p)).find((x) => x.textContent.includes(label)); if (!b) { hideContextMenu(); return 'NO ' + label; } b.click(); await pause(200); hideContextMenu(); return 'ok'; }; const vsearch = async (q) => { settings.vaultSearchMode = 'names'; E('vault-query').value = q; await vaultRunSearch(); await until(() => !vault.search.running); return vault.search.hits.map((h) => h.name).sort().join(','); }; const vclear = () => { E('vault-query').value = ''; vaultClearSearch(); };"
    $IPC = "const DRI = 'dzq' + Math.random().toString(36).slice(2, 10); const st = (a) => { const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; return invoke('cmd_ai_chat_start', Object.assign({ conversationId: 'zq-ipc', turns: [{ role: 'user', text: 'IPC probe @hello', web: true }], context: null, editIntent: false, webSearch: true, draft: DRI, onEvent: ch }, a)).then(() => 'ok', (e) => String(e)); }; const d = getActive(); const it = acCtxEditorItem(d, 'document', d.content); const sl = acCtxEditorItem(d, 'selection', 'salary table'); const sc = { mode: 'document', doc: d.id }; const ss = { mode: 'selection', doc: d.id }; const prep = async (items, scope, conv) => (await invoke('cmd_ai_context_prepare', { items, scope, conversationId: conv || 'zq-ipc', draft: DRI })).prep || ''; /* v2.4.0 Codex re-review 3: an attachment is granted to a named draft */"

    # ================= A2: the prepared-context handle (direct IPC) =================
    Mock-Reset
    $r = J "$PC $IPC const p = await prep([it], sc); const ok = await st({ context: [it], scope: sc, prepared: p }); await pause(1500); return JSON.stringify([p.startsWith('p1.'), ok])"
    T 'A2-01 [ipc] OpenAI positive: a prepared Current document with its handle is accepted' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"ok"]' -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$PC $IPC const p = await prep([sl], ss); const ok = await st({ context: [sl], scope: ss, prepared: p }); await pause(1500); return ok"
    T 'A2-02 [ipc] Selection-only positive: the prepared selection is accepted' "$r posts=$(@(Posts).Count)" ($r -eq 'ok' -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$PC $IPC const p = await prep([it], sc); const alt = Object.assign({}, it, { text: it.text + ' ZQALTERED' }); const parts = p.split('.'); const o = { altered: await st({ context: [alt], scope: sc, prepared: p }), missing: await st({ context: [it], scope: sc }), empty: await st({ context: [it], scope: sc, prepared: '' }), garbage: await st({ context: [it], scope: sc, prepared: 'p1.' + Date.now() + '.zz' }), expired: await st({ context: [it], scope: sc, prepared: 'p1.' + (Date.now() - 700000) + '.' + parts[2] }), extra: await st({ context: [it, sl], scope: sc, prepared: p }), scope: await st({ context: [sl], scope: ss, prepared: p }), conv: await st({ conversationId: 'zq-other', context: [it], scope: sc, prepared: p }) }; await pause(1500); return JSON.stringify(o)"
    $o = $r | ConvertFrom-Json
    $posts = @(Posts).Count
    T 'A2-03 [ipc] Altered text in the same tab, a missing, empty or forged handle: refused with "review the context"; nothing sent' "$r posts=$posts" ($o.altered -match 'Review the context preview' -and $o.missing -match 'Review the context preview' -and $o.empty -match 'Review the context preview' -and $o.garbage -match 'Review the context preview' -and $posts -eq 0)
    T 'A2-04 [ipc] An expired handle, an extra attachment, a stale scope and another conversation: all refused before transport' "posts=$posts" ($o.expired -match 'expired' -and $o.extra -ne 'ok' -and $o.scope -match 'Review the context preview' -and $o.conv -match 'Review the context preview' -and $posts -eq 0)
    Mock-Reset
    $r = J "$PC $IPC const ok = await st({ context: null, scope: { mode: 'none', doc: '' } }); await pause(1500); return ok"
    T 'A2-05 [ipc] Control: None attaches nothing and needs no handle' "$r posts=$(@(Posts).Count)" ($r -eq 'ok' -and @(Posts).Count -eq 1)
    # The same through the window: Send and Regenerate prepare and pass the handle themselves.
    Mock-Reset
    $r = J "$PC await panel(); await newChat(); await setMode('document'); await selOnly(false); await unselEd(); await toInput(); const m = await ask('Search about my doc @web', true); const btn = [...E('ai-log').querySelectorAll('[data-act=regenerate]')].pop(); btn.click(); await pause(200); await idle(); await pause(400); return JSON.stringify([m.state, last().state, E('ai-status').hidden])"
    $b = Last-Body
    T 'A2-06 [emulated] Send and Regenerate with Web on and Current document both reach the provider with the document' "$r posts=$(@(Posts).Count) doc=$($b.Raw.Contains('ZQDOCB'))" ($r -eq '["complete","complete",true]' -and @(Posts).Count -eq 2 -and $b.Raw.Contains('ZQDOCB'))
    # ---- Web Regenerate freshness (it12): a Web reply with an attachment is asked again only while
    # the composer's current context is exactly that attachment; otherwise nothing is sent and the
    # reply stays. Synthetic document, mock provider.
    $RG = "const rgBtn = () => [...E('ai-log').querySelectorAll('[data-act=regenerate]')].pop(); const rgGo = async () => { const id = last().id; const n = aiChat.conv.messages.length; rgBtn().click(); await pause(300); await idle(); await pause(500); return JSON.stringify({ kept: last().id === id && last().role === 'assistant' && aiChat.conv.messages.length === n && !!lastEl(), st: E('ai-status').hidden ? '' : E('ai-status').textContent }); }; const rgNew = async () => { const id = last().id; rgBtn().click(); await pause(300); await idle(); await pause(500); return JSON.stringify([last().state, last().role === 'assistant' && last().id !== id, E('ai-status').hidden]); }; const docAsk = async () => { await newChat(); setLayoutMode('split'); await pause(300); await setMode('document'); await selOnly(false); await unselEd(); await toInput(); return (await ask('Regen doc @web', true)).state; }; const selAsk = async () => { await newChat(); setLayoutMode('split'); await pause(300); await setMode('document'); await selOnly(true); await selEd('salary table and home address'); await toInput(); return (await ask('Regen sel @web', true)).state; }; const reopen = async () => { await aiChat.saveChain; await pause(300); const cid = aiChat.conv.id; acCtx.last = null; await newChat(); await acOpenConversation(cid); await pause(500); return cid; };"
    function Regen-Stale([string]$id, [string]$label, [string]$setup, [string]$perturb, [string]$restore) {
        $s = J "$PC $RG $setup"
        Mock-Reset
        $r = J "$PC $RG $perturb; const o = await rgGo(); $restore; return o"
        $o = $r | ConvertFrom-Json
        $posts = @(Posts).Count
        T "${id} [emulated] ${label}: nothing sent, the reply stays, review the context and send again" "setup=$s $r posts=$posts" ($s -eq 'complete' -and $o.kept -and $o.st -match 'Review the context, then send the message again' -and $posts -eq 0)
    }
    $s = J "$PC $RG return await docAsk()"
    Mock-Reset
    $r = J "$PC $RG return await rgNew()"
    $b = Last-Body
    T 'RG-01 [emulated] Web Regenerate, Current document unchanged: sent again with exactly the verified document' "setup=$s $r posts=$(@(Posts).Count) docb=$($b.Raw.Contains('ZQDOCB'))" ($s -eq 'complete' -and $r -eq '["complete",true,true]' -and @(Posts).Count -eq 1 -and $b.Raw.Contains('ZQDOCB') -and $b.Raw.Contains('ZQPRIVATE'))
    $s = J "$PC $RG return await selAsk()"
    Mock-Reset
    $r = J "$PC $RG return await rgNew()"
    $b = Last-Body
    T 'RG-02 [emulated] Web Regenerate, selected text only unchanged: exactly the selection is sent; the surrounding text is absent' "setup=$s $r posts=$(@(Posts).Count) sel=$($b.Raw.Contains('salary table and home address')) docb=$($b.Raw.Contains('ZQDOCB')) priv=$($b.Raw.Contains('ZQPRIVATE'))" ($s -eq 'complete' -and $r -eq '["complete",true,true]' -and @(Posts).Count -eq 1 -and $b.Raw.Contains('salary table and home address') -and -not $b.Raw.Contains('ZQDOCB') -and -not $b.Raw.Contains('ZQPRIVATE') -and -not $b.Raw.Contains('ZQTWICE'))
    Regen-Stale 'RG-03' 'The source document was edited after the reply' 'return await docAsk()' "const v0 = editor.value; editor.value = 'ZQEDIT ' + v0; editor.dispatchEvent(new Event('input')); await pause(300)" "editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(300)"
    Regen-Stale 'RG-04' 'Selected text only: another range is selected' 'return await selAsk()' "await selEd('ZQTWICE one'); await toInput()" ""
    Regen-Stale 'RG-05' 'Selected text only: the selection is cleared' 'return await selAsk()' "await unselEd(); await toInput()" ""
    Regen-Stale 'RG-06' 'Another tab is active (the source tab is still open)' 'return await docAsk()' "const a0 = getActive().id; openNewTab(); await pause(400)" "const nid = getActive().id; getActive().dirty = false; await closeTab(nid); await pause(400); setActiveTab(a0); await pause(300)"
    Regen-Stale 'RG-07' 'The source tab was closed' "await newChat(); window.__rgA0 = getActive().id; openNewTab(); await pause(400); editor.value = 'ZQNEWTAB source text'; editor.dispatchEvent(new Event('input')); await pause(300); await setMode('document'); await selOnly(false); await unselEd(); await toInput(); return (await ask('Regen tab @web', true)).state" "const nid = getActive().id; getActive().dirty = false; await closeTab(nid); await pause(400); setActiveTab(window.__rgA0); await pause(300)" ""
    Regen-Stale 'RG-08' 'The context mode was changed to None' 'return await docAsk()' "await setMode('none')" "await setMode('document')"
    # A change while the backend prepares the attachment again: discarded before transmission.
    $s = J "$PC $RG return await docAsk()"
    Mock-Reset
    $r = J "$PC $RG const id = last().id; const n = aiChat.conv.messages.length; const v0 = editor.value; rgBtn().click(); const busy = !!aiChat.regenBusy; editor.value = 'ZQRACE ' + v0; editor.dispatchEvent(new Event('input')); await pause(800); await idle(); await pause(300); const o = { busy, kept: last().id === id && aiChat.conv.messages.length === n && !!lastEl(), st: E('ai-status').hidden ? '' : E('ai-status').textContent }; editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(300); return JSON.stringify(o)"
    $o = $r | ConvertFrom-Json
    T 'RG-09 [emulated] The document changes while the attachment is prepared again: discarded before transmission; the reply stays' "setup=$s $r posts=$(@(Posts).Count)" ($s -eq 'complete' -and $o.busy -and $o.kept -and $o.st -match 'Review the context' -and @(Posts).Count -eq 0)
    Regen-Stale 'RG-10' 'Reopened from history (the attachment can not be verified): not sent without it' "const st = await docAsk(); await reopen(); return lastUser().sources && lastUser().sources.length ? st : 'NOSOURCES'" "" ""
    $s = J "$PC $RG await newChat(); await setMode('none'); const st = (await ask('Regen none @web', true)).state; await reopen(); return st"
    Mock-Reset
    $r = J "$PC $RG return await rgNew()"
    $b = Last-Body
    T 'RG-11 [emulated] A reopened Web reply that had no attachment is regenerated (with none)' "setup=$s $r posts=$(@(Posts).Count) docb=$($b.Raw.Contains('ZQDOCB'))" ($s -eq 'complete' -and $r -eq '["complete",true,true]' -and @(Posts).Count -eq 1 -and -not $b.Raw.Contains('ZQDOCB'))
    $s = J "$PC $RG await newChat(); await webOff(); await setMode('document'); await selOnly(false); await unselEd(); await toInput(); return (await ask('Regen plain @hello', false)).state"
    Mock-Reset
    $r = J "$PC $RG return await rgNew()"
    $b = Last-Body
    T 'RG-12 [emulated] Control: ordinary (non-Web) Regenerate with Current document still works' "setup=$s $r posts=$(@(Posts).Count) docb=$($b.Raw.Contains('ZQDOCB'))" ($s -eq 'complete' -and $r -eq '["complete",true,true]' -and @(Posts).Count -eq 1 -and $b.Raw.Contains('ZQDOCB'))
    # ---- Web Regenerate when web search is no longer available (it13): checked before the
    # conversation changes; the reply stays exactly as it was and nothing is sent.
    $RGU = "const snap = () => JSON.stringify([aiChat.conv.messages.length, last().id, last().role, last().text, lastEl() ? lastEl().textContent : null]); const rgTry = async () => { const before = snap(); rgBtn().click(); await pause(500); await idle(); await pause(300); return JSON.stringify({ same: snap() === before, st: E('ai-status').hidden ? '' : E('ai-status').textContent, reason: awReason(), allowed: awAllowed(), supported: awSupported() }); };"
    $s = J "$PC $RG return await docAsk()"
    $null = In-Settings "await setChk('ai-web', false); return String(ai.view.config.webSearch)"
    Mock-Reset
    $r = J "$PC $RG $RGU await panel(); return await rgTry()"
    $o = $r | ConvertFrom-Json
    $posts = @(Posts).Count
    $null = In-Settings "await setChk('ai-web', true); return String(ai.view.config.webSearch)"
    T 'RG-13 [emulated] Web search turned off in Settings after a Web reply (Current document): Regenerate keeps the reply unchanged, explains why, sends nothing' "setup=$s $r posts=$posts" ($s -eq 'complete' -and $o.same -and -not $o.allowed -and $o.st -eq 'This message used web search, which is not available now: it is off in Settings.' -and $posts -eq 0)
    $s = J "$PC $RG return await docAsk()"
    $null = In-Settings "await setVal('ai-model-manual', 'gpt-5-nano'); E('ai-model-use').click(); await pause(700); return ai.view.config.profiles.openai.model"
    Mock-Reset
    $r = J "$PC $RG $RGU await panel(); return await rgTry()"
    $o = $r | ConvertFrom-Json
    $posts = @(Posts).Count
    $null = In-Settings "await setVal('ai-model-manual', 'gpt-5-mini'); E('ai-model-use').click(); await pause(700); return ai.view.config.profiles.openai.model"
    T 'RG-14 [emulated] A model without web search selected after a Web reply (Current document): Regenerate keeps the reply unchanged, gives the model reason, sends nothing' "setup=$s $r posts=$posts" ($s -eq 'complete' -and $o.same -and $o.allowed -and -not $o.supported -and $o.st -eq ('This message used web search, which is not available now: ' + $o.reason) -and $posts -eq 0)
    $r = J "$PC $RG return JSON.stringify([awAllowed(), awSupported()])"
    M 'RG after restore (allowed, supported)' $r
    $null = J "$PC await setMode('document'); await selOnly(false); await unselEd(); await webOff(); return 1"
    Mock-Reset
    $r = J "$PC const i = E('ai-input'); i.value = 'Changed before send @hello'; const v0 = editor.value; editor.value = 'ZQLATE ' + v0; editor.dispatchEvent(new Event('input')); i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(1200); const s = E('ai-status').textContent; editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(900); i.value = ''; await webOff(); return s"
    T 'A2-07 [emulated] The document changed between preview and Send (rapid edit): held with an explanation; nothing sent' "$r posts=$(@(Posts).Count)" ($r -match 'changed' -and @(Posts).Count -eq 0)

    # ================= 012, 015, 016, 017 =================
    $r = J "$PC return JSON.stringify([typeof acSourcesEl, E('ai-log').querySelectorAll('.ai-user .ai-sources, .ai-user .ai-msg-sources').length, [...E('ai-log').querySelectorAll('.ai-user')].length > 0])"
    T '012 [emulated] A user message no longer lists its attached sources' $r ($r -eq '["undefined",0,true]')
    $r = J "$PC const b = E('ai-log').querySelector('.ai-user .ai-body'); return getComputedStyle(b).padding"
    T '015 [emulated] User bubble padding is 4px 8px' $r ($r -eq '4px 8px')
    $r = J "$PC await setMode('none'); await webOff(); const off = wb().title; wb().click(); await pause(150); const on = wb().title; await setMode('tabs'); await pause(200); const ctx = wb().title; await setMode('none'); await webOff(); return JSON.stringify([off, on, ctx, E('ai-web-desc').textContent])"
    $o = $r | ConvertFrom-Json
    T '016 [emulated] Short Web tooltips (off, on, paused by context); the long text stays in the accessible description' $r ($o[0] -eq 'Enable web search.' -and $o[1] -eq 'Web search enabled until turned off.' -and $o[2] -eq 'Web search paused: unavailable with this context. Choose None or Current document.' -and $o[3].EndsWith('More in Help, under AI Assistant.') -and $o[3].Length -gt 80)
    Mock-Reset
    $r = J "$PC await newChat(); const m = await ask('Rust news? @web', true); await webOff(); return JSON.stringify([m.state, lastEl().innerText.includes('Searched:'), (m.searches || []).length])"
    T '017 [emulated] A searched reply no longer shows a "Searched:" line' $r ($r -match '^\["complete",false')

    # ================= 014: chat font size =================
    $r = J "$PC openSettings(); showSettingsTab('ai'); await pause(300); const fs = E('ai-chat-font'); fs.value = '18'; fs.dispatchEvent(new Event('change', { bubbles: true })); await pause(300); closeSettings(); await pause(300); const b = E('ai-log').querySelector('.ai-assistant .ai-body'); return JSON.stringify([settings.aiChatFontSize, getComputedStyle(b).fontSize, getComputedStyle(E('ai-input')).fontSize !== '18px'])"
    T '014 [emulated] Chat font size 18 px applies to message text only (not the message box)' $r ($r -eq '[18,"18px",true]')

    # ================= 018: individual Vault file exclusions (before the restart) =================
    $r = J "$PC $VP vaultSetRoot(V); await until(() => vault.state === 'ok' && vault.rows.length > 0); if (!settings.navOpen) E('nav-toggle').click(); await pause(200); const m = (await vmenu(V + '\\a.md')).map((b) => b.textContent.trim()); hideContextMenu(); const x = await vpick(V + '\\a.md', 'Hide File'); await saveSessionNow(); return JSON.stringify([m.includes('Hide File'), x, settings.vaultHiddenFiles.length, vrow(V + '\\a.md'), vrow(V + '\\a.md.txt'), await vsearch('a')])"
    T '018-01 [emulated] Hide File on a.md: gone from the tree and from name search; a.md.txt and Sub\a.md stay' $r ($r -eq '[true,"ok",1,false,true,"a.md,a.md.txt"]')
    $r = J "$PC $VP vclear(); const res = await invoke('cmd_ai_context_search', { root: V, query: 'zqvault', hidden: [], gen: 991, hiddenFiles: settings.vaultHiddenFiles }); const all = await invoke('cmd_ai_context_search', { root: V, query: 'zqvault', hidden: [], gen: 992, hiddenFiles: [] }); const n = (r) => (r.found || []).map((f) => f.rel).join('|'); return JSON.stringify([n(res), n(all)])"
    $o = $r | ConvertFrom-Json
    T '018-02 [ipc] AI Vault search leaves the hidden file out (and finds it without the list)' $r (@($o[0] -split '\|') -notcontains 'a.md' -and @($o[0] -split '\|') -contains 'Sub\a.md' -and @($o[1] -split '\|') -contains 'a.md')
    $r = J "$PC $VP vaultSetHiddenFile(V + '\\ünï cöde.md', true); const q = vsearch('d'); vaultSetHiddenFile(V + '\\Sub\\a.md', true); await q; await until(() => !vault.search.running); const h = vault.search.hits.map((x) => x.name).sort().join(','); vclear(); return JSON.stringify([settings.vaultHiddenFiles.length, h])"
    T '018-03 [emulated] Unicode name with spaces hidden; a file hidden while a search is running is not in its results' $r ($r -eq '[3,"a.md.txt"]')
    $r = J "$PC $VP await vpick(null, 'Show Hidden Folders'); const a = [settings.vaultShowHidden, vrow(V + '\\a.md')]; await vpick(null, 'Show Hidden Folders'); return JSON.stringify(a)"
    T '018-04 [emulated] Show Hidden Folders shows hidden files again (dimmed)' $r ($r -eq '[true,true]')
    $r = J "$PC $VP vaultSetHiddenFile(V + '\\Sub\\a.md', false); await saveSessionNow(); return JSON.stringify(settings.vaultHiddenFiles.length)"
    T '018-05 [emulated] Unhide one file' $r ($r -eq '2')

    # ================= A1: provenance of a reply over save, restart and reopen (OpenAI) =================
    Mock-Reset
    Reply 'Paris today: sunny, 21 degrees ZQPARIS.'
    $r = J "$PC await setMode('none'); await newChat(); await webOff(); const m = await ask('What is the weather in Paris today? @r', false); await pause(800); await saveSessionNow(); return JSON.stringify([m.state, aiChat.conv.id])"
    $o = $r | ConvertFrom-Json
    $convA = $o[1]
    T 'A1-01 [emulated] OpenAI reply completed and saved' $r ($o[0] -eq 'complete' -and (Hist-Text).Contains('ZQPARIS'))
    Stop-App
    Remove-Item "$work\vault\ünï cöde.md" -Force
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 4
    $r = J "$PC $VP await until(() => vault.state === 'ok', 8000); return JSON.stringify([settings.aiChatFontSize, settings.vaultHiddenFiles.length, vrow(V + '\\a.md'), getComputedStyle(E('ai-log')).getPropertyValue('--ai-chat-fs').trim()])"
    T '014/018-06 [emulated] After a restart: chat font size 18 and the two hidden files are kept' $r ($r -eq '[18,2,false,"18px"]')
    $r = J "$PC openSettings(); await pause(800); const t = E('vault-hidden-files').innerText; const head = E('vault-hidden-files-head').textContent; closeSettings(); return JSON.stringify([head, t.includes('not found'), (t.match(/Unhide/g) || []).length])"
    T '018-07 [emulated] Settings lists the hidden files; a moved or deleted one says so' $r ($r -eq '["Hidden files (2)",true,2]')
    Mock-Reset
    $r = J "$PC await panel(); await acOpenConversation('$convA'); await pause(500); await setMode('none'); const m = await ask('What about tomorrow morning? @web', true); return JSON.stringify([m.state, lastUser().webHistory, aiChat.conv.id === '$convA'])"
    $b = Last-Body
    Keep-Body 'A1-01-reopen-followup-openai'
    T 'A1-02 [emulated] OpenAI: after restart and reopen, "What about tomorrow morning?" carries the earlier question and answer' "$r paris=$($b.Raw.Contains('ZQPARIS'))" ($r -eq '["complete",2,true]' -and $b.Raw.Contains('ZQPARIS') -and $b.Raw.Contains('weather in Paris today'))
    Mock-Reset
    $r = J "$PC const a = aiChat.conv.messages.find((x) => x.role === 'assistant'); a.text = a.text + ' ZQCHANGED'; const m = await ask('And the day after? @web', true); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'A1-03 [emulated] A reply whose text was changed after it was bound is left out (not in the request body)' "$r changed=$($b.Raw.Contains('ZQCHANGED'))" ($r -match '^\["complete",' -and -not $b.Raw.Contains('ZQCHANGED') -and $b.Raw.Contains('And the day after?'))
    Mock-Reset
    $r = J "$PC await webOff(); await newChat(); const i = E('ai-input'); i.value = 'ZQSLOW question @hang'; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(1500); aiStop(); await idle(); await pause(500); const st = last().state; const m = await ask('Follow up on that @web', true); await webOff(); return JSON.stringify([st, m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'A1-04 [emulated] A stopped reply is not replayed into a web search' "$r slow=$($b.Raw.Contains('ZQSLOW')) waiting=$($b.Raw.Contains('Waiting'))" ($r -match '^\["(stopped|cancelled)","complete",0\]' -and -not $b.Raw.Contains('ZQSLOW') -and -not $b.Raw.Contains('Waiting'))
    Mock-Reset
    Reply 'Without web: it says Paris ZQPARIS2.'
    $r = J "$PC await acOpenConversation('$convA'); await pause(400); const m = await ask('Plain follow-up @r', false); return m.state"
    $b = Last-Body
    T 'A1-05 [emulated] The changed reply still works in normal chat (sent without Web)' "$r changed=$($b.Raw.Contains('ZQCHANGED'))" ($r -eq 'complete' -and $b.Raw.Contains('ZQCHANGED'))

    # ================= A1/A2 on Anthropic =================
    Mock-Reset
    $r = J "$PC $IPC const p = await prep([it], sc); window.__zqPrep = p; return p.startsWith('p1.')"
    $s = Setup-Ai 'anthropic' 'claude-haiku-4-5'
    $r2 = J "$PC $IPC const old = await st({ context: [it], scope: sc, prepared: window.__zqPrep }); const p = await prep([it], sc); const ok = await st({ context: [it], scope: sc, prepared: p }); await pause(1500); return JSON.stringify([old, ok])"
    $o = $r2 | ConvertFrom-Json
    T 'A2-08 [ipc] A handle prepared for OpenAI is refused after switching to Anthropic; a fresh Anthropic handle is accepted' "$r $s $r2 posts=$(@(Posts).Count)" ($r -eq 'true' -and $o[0] -match 'Review the context preview' -and $o[1] -eq 'ok' -and @(Posts).Count -eq 1)
    Mock-Reset
    Reply 'Paris today: sunny, 21 degrees ZQPARISB.'
    $r = J "$PC await panel(); await setMode('none'); await newChat(); await webOff(); const m = await ask('What is the weather in Paris today? @r', false); await pause(800); await saveSessionNow(); return JSON.stringify([m.state, aiChat.conv.id])"
    $o = $r | ConvertFrom-Json
    $convB = $o[1]
    Stop-App
    Start-App $Exe "$work\doc.md" -KeepSession
    Start-Sleep -Seconds 4
    Mock-Reset
    $r = J "$PC await panel(); await acOpenConversation('$convB'); await pause(500); await setMode('none'); const m = await ask('What about tomorrow morning? @web', true); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    Keep-Body 'A1-06-reopen-followup-anthropic'
    T 'A1-06 [emulated] Anthropic: after restart and reopen, the follow-up carries the earlier question and answer' "$r paris=$($b.Raw.Contains('ZQPARISB')) msgs=$(@($b.O.messages).Count)" ($r -eq '["complete",2]' -and $b.Raw.Contains('ZQPARISB') -and @($b.O.messages).Count -eq 3)
    Mock-Reset
    $r = J "$PC const a = aiChat.conv.messages.find((x) => x.role === 'assistant'); a.text = a.text + ' ZQCHANGEDB'; const m = await ask('And the day after? @web', true); await webOff(); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'A1-07 [emulated] Anthropic: a changed reply is left out of the web request body' "$r changed=$($b.Raw.Contains('ZQCHANGEDB'))" ($r -match '^\["complete",' -and -not $b.Raw.Contains('ZQCHANGEDB'))
    $s = Setup-Ai 'openai' 'gpt-5-mini'
    $null = J "$PC openSettings(); showSettingsTab('ai'); await pause(300); const fs = E('ai-chat-font'); fs.value = '13'; fs.dispatchEvent(new Event('change', { bubbles: true })); await pause(300); closeSettings(); return 1"

    # ================= A3 (013): emulated invalidation and content cases =================
    $TGT = 'salary table and home address'
    $IV = "const blk = () => { const x = acCtxItems(); return (x.blocked ? 'blocked' : 'ok') + ':' + x.items.map((i) => i.text).join('|'); }; const prepSel = async () => { await panel(); setLayoutMode('split'); await pause(300); await setMode('document'); await selOnly(true); await selEd('$TGT'); await toInput(); };"
    $r = J "$PC $IV await newChat(); await prepSel(); const a = blk(); E('ai-ctx-selonly').focus(); await toInput(); E('tb-ai').focus(); await toInput(); const i = E('ai-input'); i.value = 'first draft'; i.dispatchEvent(new Event('input')); i.value = 'second draft'; i.dispatchEvent(new Event('input')); await pause(900); return JSON.stringify([a, blk()])"
    T 'A3-05 [emulated] Repeated focus moves and question edits keep the selection' $r ($r -eq "[`"ok:$TGT`",`"ok:$TGT`"]")
    $r = J "$PC $IV await prepSel(); const v0 = editor.value; editor.value = 'Z' + v0; editor.dispatchEvent(new Event('input')); await pause(500); const a = blk(); editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(500); await prepSel(); await setMode('none'); await setMode('document'); const b = blk(); await prepSel(); await selOnly(false); await selOnly(true); const c = blk(); await prepSel(); aiClosePanel(); await panel(); await pause(200); const d2 = blk(); return JSON.stringify([a, b, c, d2])"
    T 'A3-06 [emulated] An edit, a context change, turning selected text only off and closing the panel forget the selection (never the whole document)' $r ($r -eq '["blocked:","blocked:","blocked:","blocked:"]')
    $r = J "$PC $IV await prepSel(); const a0 = getActive().id; openNewTab(); await pause(400); const b = blk(); const nid = getActive().id; getActive().dirty = false; await closeTab(nid); await pause(400); setActiveTab(a0); await pause(300); const c = blk(); editor.focus(); editor.setSelectionRange(3, 3); editor.dispatchEvent(new Event('select')); await pause(500); await selEd('$TGT'); await toInput(); return JSON.stringify([b, c, blk()])"
    T 'A3-07 [emulated] Another tab (and back) forgets the selection; the same range selected again (after a caret) is a new selection' $r ($r -eq "[`"blocked:`",`"blocked:`",`"ok:$TGT`"]")
    # An explicit clear: a real click in the preview collapses the selection there.
    $null = J "$PC $IV await prepSel(); setLayoutMode('preview-only'); await pause(500); const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); let n; while ((n = w.nextNode())) { const k = n.data.indexOf('$TGT'); if (k >= 0) { const g = document.createRange(); g.setStart(n, k); g.setEnd(n, k + 6); preview.focus(); const s = getSelection(); s.removeAllRanges(); s.addRange(g); break; } } await pause(600); await toInput(); return 1"
    $a = J "$PC $IV return blk()"
    Click-At '#preview' 40 12
    $r = J "$PC $IV await pause(600); await toInput(); return blk()"
    T 'A3-08 [real] A click in the preview (explicit clear) forgets the selection; focus moving to the composer did not' "$a then $r" ($a -eq 'ok:salary' -and $r -eq 'blocked:')
    Mock-Reset
    $r = J "$PC $IV await webOff(); await newChat(); setLayoutMode('edit-only'); await pause(400); await setMode('document'); await selOnly(true); const v = editor.value; const s0 = v.indexOf('ZQUNI'); const e0 = v.indexOf('ZQT2') + 4; editor.focus(); editor.setSelectionRange(s0, e0); editor.dispatchEvent(new Event('select')); await pause(700); await toInput(); window.__zqSel = v.slice(s0, e0); const m = await ask('Explain this table @hello', false); return JSON.stringify([m.state, acCtxItems().items.length, window.__zqSel.includes('\n')])"
    $b = Last-Body
    $sel = J "return window.__zqSel"
    $ctxTxt = ($b.O.input | ConvertTo-Json -Depth 8 -Compress | ConvertFrom-Json | ForEach-Object { $_.content } | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.text } }) -join "`n"
    # v2.4.0 Stage 1: the second figure is what the composer attaches after the send: nothing, as
    # the choice lasted for that message only (CTX-05/06); v2.3.0 kept it (1).
    T 'A3-09 [emulated] Multiline Unicode table selection, Web off: exactly the selected text is sent; nothing else of the document' "$r exact=$($ctxTxt.Contains($sel)) uni=$($b.Raw.Contains('日本語')) docb=$($b.Raw.Contains('ZQDOCB')) priv=$($b.Raw.Contains('ZQPRIVATE'))" ($r -eq '["complete",0,true]' -and $ctxTxt.Contains($sel) -and $b.Raw.Contains('日本語') -and $b.Raw.Contains('| ZQT1 | ZQT2') -and -not $b.Raw.Contains('ZQDOCB') -and -not $b.Raw.Contains('ZQPRIVATE'))
    $null = J "$PC await selOnly(false); setLayoutMode('split'); await pause(300); return 1"
    $r = J "$PC loadSettings({ aiChatFontSize: 99 }); const a = settings.aiChatFontSize; loadSettings({ aiChatFontSize: '14' }); const b = settings.aiChatFontSize; return JSON.stringify([a, b])"
    T '014 [emulated] An unknown saved size falls back to 13' $r ($r -match '^\[13,')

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
