param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.4.0 Stage 1, end to end through the real window: local intent from what a
# message asks (CTX-01/03), a context chosen for one draft and its removals (CTX-05..08, the No
# context action), the exact preview admitted by the backend for that draft (SEC-01..05 foundations,
# CTX-09 budget), the legacy default context normalized (MIG-01), and Regenerate checked again
# against the original scope. Every refusal is checked to make no provider request. Needs a test
# build (features ai-fixture,test-hooks): native provider hosts are replaced by a fake provider on
# this PC (an HttpListener on 127.0.0.1) that saves every request body. No request leaves the PC.
# Keys, documents and conversations are synthetic. The rules are also tested in Rust
# (src-tauri/src/ai/scope.rs, chat.rs, mod.rs) and the intent resolver in isolation.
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
$work = "$sp\work-ai240"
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
W "$work\doc.md" "# Private`r`n`r`nZQPRIVATE salary table and home address`r`n`r`nZQTWICE one ZQTWICE two`r`n`r`nZQDOCB tail`r`n"
W "$work\other.md" "# Other`r`n`r`nZQOTHERDOC text of another document`r`n"
$Wjs = $work.Replace('\', '\\')
W "$work\vault\Notes\budget.md" "# Budget`r`n`r`nZQVBUDGET the budget for next year is planned here`r`n"
W "$work\vault\Notes\garden.md" "# Garden`r`n`r`nZQVGARDEN tomatoes and roses: the garden is planned here`r`n"
$Vjs = "$work\vault".Replace('\', '\\')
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

$Evidence = $env:NMD_V240S1_EVIDENCE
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
# Test hooks: a synthetic cmd_ai_chat_start refusal (fault ai-start-refuse, test builds only).
$env:NOTEPADMD_TEST_HOOKS = '1'
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4

    $r = Setup-Ai 'openai' 'gpt-5-mini'
    $r2 = In-Settings "await setChk('ai-web', true); await setChk('ai-write', false); return JSON.stringify([ai.view.config.webSearch, ai.view.config.writeEnabled, ai.view.config.defaultContext])"
    T 'Setup: OpenAI gpt-5-mini (fake provider), web search allowed, edits off, default context Automatic' "$r $r2" ($r -eq 'true|openai|gpt-5-mini|true' -and $r2 -eq '[true,false,"auto"]')

    $S1 = "const typeMsg = async (t) => { const i = E('ai-input'); i.focus(); i.value = t; i.dispatchEvent(new Event('input')); await pause(450); await until(() => !acCtx.timer, 3000); await pause(250); }; const enter = async () => { E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(700); await idle(); await pause(300); }; const st = () => E('ai-status').hidden ? '' : E('ai-status').textContent; const nm = () => aiChat.conv.messages.length; const sum = () => E('ai-ctx-summary').textContent; const fresh = async () => { await newChat(); await webOff(); await unselEd(); await toInput(); };"
    $Q = "$PC $S1"
    function Body-Has([string]$s) { $b = Last-Body; if ($null -eq $b) { return $false }; $b.Raw.Contains($s) }
    function Body-Count([string]$s) { $b = Last-Body; if ($null -eq $b) { return 0 }; ($b.Raw.Length - $b.Raw.Replace($s, '').Length) / $s.Length }
    function Any-Body-Has([string]$s) { foreach ($f in @(Get-ChildItem "$work\bodies" -File -ErrorAction SilentlyContinue)) { if ([IO.File]::ReadAllText($f.FullName, $enc).Contains($s)) { return $true } }; $false }
    function Body-Ctx { $b = Last-Body; if ($null -eq $b) { return 'nobody' }; "$($b.Raw.Contains('Attached sources'))" }

    # ================= I: local intent (CTX-01/03) =================
    Mock-Reset
    $r = J "$Q await panel(); await fresh(); await typeMsg('What is the capital of France? @hello'); const x = acCtxRes(); await enter(); return JSON.stringify([x.mode, x.why, last().state])"
    T 'I01 A general question attaches nothing (Automatic)' "$r posts=$(@(Posts).Count) ctx=$(Body-Ctx)" ($r -eq '["none","general","complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQPRIVATE') -and -not (Body-Has 'Attached sources'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Don’t use my document, just tell me what entropy is @hello'); const x = acCtxRes(); await enter(); return JSON.stringify([x.mode, x.why])"
    T 'I02 A negated mention attaches nothing' "$r posts=$(@(Posts).Count)" ($r -eq '["none","negated"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQPRIVATE'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('How do I save my document? @hello'); const a = acCtxRes().mode; await enter(); await typeMsg('What does ' + String.fromCharCode(0x201C) + 'this document' + String.fromCharCode(0x201D) + ' mean in a contract? @hello'); const b = acCtxRes().mode; await enter(); return JSON.stringify([a, b])"
    T 'I03 An incidental (how-to) or quoted mention attaches nothing' "$r posts=$(@(Posts).Count)" ($r -eq '["none","none"]' -and @(Posts).Count -eq 2 -and -not (Body-Has 'ZQPRIVATE'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Ｓummarize this document @hello'); const x = acCtxRes(); const s = sum(); await enter(); return JSON.stringify([x.mode, /^Automatic: \d+ sources? ready to send/.test(s), st(), acCtx.mode])"
    T 'I04 A request for the document (here with full-width letters) attaches it; the preview shown is sent with one Send' "$r posts=$(@(Posts).Count)" ($r -eq '["document",true,"","auto"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB') -and (Body-Has 'ZQPRIVATE'))
    Mock-Reset
    $r = J "$Q await fresh(); await send('Summarise the current note @hello'); await pause(900); const a = [nm(), st(), E('ai-input').value]; await enter(); return JSON.stringify([...a, nm()])"
    T 'I05 Send reveals context not yet shown: held with zero requests, shown, sent by the next Send' "$r posts=$(@(Posts).Count)" ($r -eq '[0,"The attached context changed since it was shown. Check it, then press Send again.","Summarise the current note @hello",2]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this'); const x = acCtxRes(); await enter(); return JSON.stringify([x.blocked, x.why, nm(), st().length > 0, E('ai-input').value])"
    T 'I06 Ambiguous ("this", nothing selected, no earlier turn): held for clarification, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"ambiguous",0,true,"Summarize this"]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Proofread the selected text'); await enter(); return JSON.stringify([nm(), st()])"
    T 'I07 Selected text asked for with no selection: held, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"This message asks about selected text' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); const a = getActive().id; openNewTab(); await pause(400); editor.value = 'ZQOTHERDOC body'; editor.dispatchEvent(new Event('input')); await pause(300); setActiveTab(a); await pause(400); await selEd('salary table and home address'); await typeMsg('Write a haiku about autumn @hello'); const x = acCtxRes(); await enter(); window.__zqA = a; return JSON.stringify([x.mode, docs.length >= 2, !!acCtxSelection(getActive())])"
    T 'I08 A selection and another tab that the message does not concern are not attached' "$r posts=$(@(Posts).Count)" ($r -eq '["none",true,true]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'salary table') -and -not (Body-Has 'ZQOTHERDOC'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Search my notes for the budget'); const x = acCtxRes(); await enter(); return JSON.stringify([x.mode, x.auto, nm(), /Vault/.test(sum()), /Vault/.test(st())])"
    T 'I09 A Vault question: held until Vault results are checked (the reason shown), zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["vaultSearch",true,0,true,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Tell me about ZQTOPIC please @hello'); await enter(); await typeMsg('Make it shorter @hello'); const x = acCtxRes(); await enter(); return JSON.stringify([x.mode, x.why, nm()])"
    T 'I10 A follow-up uses the conversation, not the document' "$r posts=$(@(Posts).Count)" ($r -eq '["none","follow-up",4]' -and @(Posts).Count -eq 2 -and (Body-Has 'ZQTOPIC') -and -not (Body-Has 'ZQDOCB'))

    # ================= G: grants for one draft (CTX-05..08) =================
    Mock-Reset
    $r = J "$Q await fresh(); await setMode('none'); await typeMsg('Summarize this document @hello'); const a = [acCtx.mode, acCtx.manual]; await enter(); return JSON.stringify([...a, acCtx.mode, acCtx.manual])"
    T 'G01 A manual choice (None) overrides what the message asks; it ends with that message' "$r posts=$(@(Posts).Count)" ($r -eq '["none",true,"auto",false]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$Q await fresh(); await setMode('tabs'); await typeMsg('What is two plus two? @hello'); await enter(); return JSON.stringify([acCtx.last.scope.mode, acCtx.last.items.length, acCtx.mode])"
    T 'G02 An explicit wider choice (Open tabs) is sent for a message that names nothing' "$r posts=$(@(Posts).Count)" ($r -match '^\["tabs",[2-8],"auto"\]$' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB') -and (Body-Has 'ZQOTHERDOC'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this document @hello'); acCtx.open = true; acCtxRender(); await pause(100); const b = document.querySelector('.ai-ctx-remove[data-key]'); const k = b && b.dataset.key; b.click(); await pause(500); const left = acCtxItems().items.length; await enter(); await typeMsg('Summarize this document @hello'); return JSON.stringify([!!k, left, acCtx.last.items.length, acCtxItems().items.length])"
    T 'G03 A source removed with its button is left out of that message only' "$r posts=$(@(Posts).Count)" ($r -eq '[true,0,0,1]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$Q E('ai-input').value = ''; await fresh(); await setMode('tabs'); await typeMsg('Compare these @hello'); acCtx.open = true; acCtxRender(); await pause(100); const b = [...document.querySelectorAll('.ai-ctx-remove[data-key]')].find(x => x.dataset.key !== 'editor:' + getActive().id); b.click(); await pause(500); const v0 = editor.value; editor.value = v0 + ' ZQEDIT'; editor.dispatchEvent(new Event('input')); E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(900); const a = [nm(), st()]; await enter(); editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(300); return JSON.stringify([...a, nm()])"
    T 'G04 A removal survives a held Send (retry): the retried message still leaves it out' "$r posts=$(@(Posts).Count) edit=$(Body-Has 'ZQEDIT') other=$(Body-Has 'ZQOTHERDOC')" ($r -eq '[0,"The attached context changed since it was shown. Check it, then press Send again.",2]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQEDIT') -and -not (Body-Has 'ZQOTHERDOC'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this document @hello'); const vis = !E('ai-ctx-nocontext').hidden; E('ai-ctx-nocontext').click(); await pause(400); const a = [acCtx.mode, acCtx.manual, E('ai-ctx-nocontext').hidden]; await enter(); return JSON.stringify([vis, ...a, acCtx.mode])"
    T 'G05 No context: shown with an attachment; this message goes without one; Automatic after it' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"none",true,true,"auto"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQDOCB'))
    $r = J "$Q await fresh(); await setMode('tabs'); const a = [acCtx.mode, acCtx.manual]; await newChat(); return JSON.stringify([...a, acCtx.mode, acCtx.manual])"
    T 'G06 An abandoned draft (new chat) loses its choice' $r ($r -eq '["tabs",true,"auto",false]')
    Mock-Reset
    $r = J "$Q await fresh(); const v0 = editor.value; editor.value = v0 + ' ZQUNSAVED'; editor.dispatchEvent(new Event('input')); await pause(400); await toInput(); await typeMsg('Summarize this document @hello'); const u = acCtxItems().items[0].unsaved; await enter(); editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(300); return JSON.stringify([u, acCtx.last.items[0].unsaved])"
    T 'G07 Unsaved text is what is sent, marked unsaved' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQUNSAVED'))

    # ================= R: races, budget, admission (SEC-01..05, CTX-09) =================
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this document @hello'); const a = getActive().id; E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); openNewTab(); await pause(1200); const x = [nm(), st()]; const nid = getActive().id; getActive().dirty = false; await closeTab(nid); await pause(400); setActiveTab(a); await pause(400); E('ai-input').value = ''; return JSON.stringify(x)"
    T 'R01 Another tab opened while Send checks the context: held, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"The attached context changed' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this document @hello'); const a = getActive().id; const v0 = editor.value; E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); editor.value = v0 + ' ZQRACE'; editor.dispatchEvent(new Event('input')); await pause(1200); const x = [nm(), st()]; editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; E('ai-input').value = ''; await pause(300); return JSON.stringify(x)"
    T 'R02 The document edited while Send checks the context: held, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"The attached context changed' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await setMode('document'); await selOnly(true); await selEd('salary table and home address'); await toInput(); await typeMsg('Check this @hello'); await unselEd(); await toInput(); await enter(); const x = [nm(), st()]; await selOnly(false); E('ai-input').value = ''; return JSON.stringify(x)"
    T 'R03 A selection cleared before Send (stale selection): held, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"Select text' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Summarize this document ' + 'x'.repeat(4000000) + ' @hello'); const o = !!(acCtx.comp && acCtx.comp.over); await enter(); const x = [o, nm(), st()]; E('ai-input').value = ''; return JSON.stringify(x)"
    T 'R04 Over the model''s limit with the attachment: the preview says so, Send is held, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,0,"This message and its attached context are too long' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('Tell me a story ' + 'x'.repeat(4000000) + ' @hello'); await enter(); const m = last(); const x = [acCtxRes().mode, m && m.role, m && m.state, (m && m.errorMessage || '').slice(0, 60)]; E('ai-input').value = ''; return JSON.stringify(x)"
    T 'R05 Over the limit with no attachment: the backend refuses before sending' "$r posts=$(@(Posts).Count)" ($r -match '^\["none","assistant","error","This message and its attached context are too long' -and @(Posts).Count -eq 0)

    # Codex re-review 4: a draft is consumed by its admitted request, so each case gets its own draft ids.
    $AD = "const DR = 'dzq' + Math.random().toString(36).slice(2, 10); const nd = () => 'dzq' + Math.random().toString(36).slice(2, 10); const d = getActive(); const it = acCtxEditorItem(d, 'document', d.content); const sc = { mode: 'document', doc: d.id }; const prep = async (o) => invoke('cmd_ai_context_prepare', Object.assign({ items: [it], scope: sc, conversationId: 'zq-conv-1', draft: DR }, o || {})); const start = async (o) => { const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; return invoke('cmd_ai_chat_start', Object.assign({ conversationId: 'zq-conv-1', turns: [{ role: 'user', text: 'Admission check @hello' }], context: [it], editIntent: false, webSearch: false, scope: sc, prepared: null, draft: DR, onEvent: ch }, o || {})).then((id) => 'ok', (e) => 'refused: ' + (typeof e === 'string' ? e : JSON.stringify(e)).slice(0, 80)); };"
    Mock-Reset
    $r = J "$Q $AD const c = await prep(); const p = c.prep; const r1 = await start({ prepared: p, draft: 'dzq2' }); const r2 = await start({ prepared: p, context: [Object.assign({}, it, { text: it.text + ' ZQALTERED' })] }); const r3 = await start({ prepared: p, conversationId: 'zq-conv-2' }); const r4 = await start({ prepared: null }); const r5 = await start({ prepared: p, scope: { mode: 'tabs', doc: '' } }); return JSON.stringify([!!p, r1, r2, r3, r4, r5].map(x => typeof x === 'string' ? x.slice(0, 9) : x))"
    T 'R06 Admission: another draft, other text, another conversation, no preparation or another scope are refused before transport' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"refused: ","refused: ","refused: ","refused: ","refused: "]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q $AD const c = await prep(); const r1 = await start({ prepared: c.prep }); await pause(2500); return r1"
    T 'R07 Admission: exactly what was prepared for the draft is admitted once' "$r posts=$(@(Posts).Count)" ($r -eq 'ok' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$Q $AD const mx = { mode: 'mixed', doc: d.id }; const c = await prep({ scope: mx }).then(x => x, e => ({ err: String(e) })); const r1 = c.prep ? await start({ prepared: c.prep, scope: mx, webSearch: true }) : 'noprep ' + (c.err || ''); const t = { mode: 'tabs', doc: '' }; const c2 = await prep({ scope: t }); const r2 = await start({ prepared: c2.prep, scope: t, webSearch: true }); return JSON.stringify([r1.slice(0, 9), r2.slice(0, 9)])"
    T 'R08 Web search with a context that does not allow it (mixed, Open tabs) is refused before transport' "$r posts=$(@(Posts).Count)" ($r -eq '["refused: ","refused: "]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q $AD const r1 = await start({ context: null, scope: { mode: 'none', doc: '' }, editIntent: true, draft: null }); await pause(2500); return r1"
    T 'R09 Edit asked for while edits are off: sent as chat only (no write instructions)' "$r posts=$(@(Posts).Count)" ($r -eq 'ok' -and @(Posts).Count -eq 1 -and -not (Body-Has 'Write access is on'))

    # ================= RG: Regenerate checked again against the original scope =================
    Mock-Reset
    $r = J "$Q await fresh(); await setMode('document'); await typeMsg('Explain the second line @hello'); await enter(); const a = [acCtx.mode, acCtx.last.scope.mode]; const n0 = nm(); acRegenerate(); await pause(900); await idle(); await pause(300); return JSON.stringify([...a, n0, nm(), last().state])"
    T 'RG1 Regenerate after the choice ended: the original scope (Current document) is checked again and sent' "$r posts=$(@(Posts).Count)" ($r -eq '["auto","document",2,2,"complete"]' -and @(Posts).Count -eq 2 -and (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$Q const id0 = last().id; const v0 = editor.value; editor.value = v0 + ' ZQCHANGED'; editor.dispatchEvent(new Event('input')); await pause(400); acRegenerate(); await pause(1200); const x = [last().id === id0, st().length > 0]; editor.value = v0; editor.dispatchEvent(new Event('input')); getActive().dirty = false; await pause(300); return JSON.stringify(x)"
    T 'RG2 Regenerate after the document changed: held, the reply kept, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q const id0 = last().id; await setMode('none'); acRegenerate(); await pause(1200); const x = [last().id === id0, st().length > 0]; await newChat(); return JSON.stringify(x)"
    T 'RG3 Regenerate after No context was chosen: held, the reply kept, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true]' -and @(Posts).Count -eq 0)

    # ================= CX: Codex re-review corrections (v2.4.0 Stage 1) =================
    $CXV = "const V = '$Vjs'; const srch = async (t) => { await acCtxSearch(t); await until(() => !acCtx.search.running, 8000); await pause(200); }; const vwait = async () => { await until(() => !acCtx.vtimer && !acCtx.search.running && acCtx.search.done && acCtxVaultFound().mine, 10000); await pause(250); await acCtxPrepare(); }; const vask = async (t) => { await typeMsg(t); await vwait(); }; const refs = () => acCtxItems().items.filter(x => x.kind === 'vault').map(x => x.ref); const rmFor = (t) => [...document.querySelectorAll('#ai-ctx-list .ai-ctx-remove')].find(b => b.parentElement.textContent.toLowerCase().includes(t)); const showList = () => { acCtx.open = true; acCtxRender(); }; const failStart = async (ms) => invoke('cmd_vault_test_faults', { faults: 'ai-start-refuse' + (ms ? '=' + ms : '') }); const unfail = async () => invoke('cmd_vault_test_faults', { faults: '' });"
    $X = "$Q $CXV"
    # Finding 1: selection-only intent stays narrow.
    Mock-Reset
    $r = J "$X await fresh(); await selEd('salary table and home address'); await typeMsg('Translate just the highlighted text in this document @hello'); const x = acCtxRes(); await enter(); await unselEd(); return JSON.stringify([x.mode, x.why, last().state])"
    T 'CX1-1 "Translate just the highlighted text in this document": only the selection is sent (provider payload checked)' "$r posts=$(@(Posts).Count) sel=$(Body-Has 'salary table') doc=$(Body-Has 'ZQDOCB')" ($r -eq '["selection","selection","complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'salary table and home address') -and -not (Body-Has 'ZQDOCB') -and -not (Body-Has 'ZQTWICE'))
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('Tell me about green tea @hello'); await enter(); const n0 = nm(); await selEd('salary table and home address'); await typeMsg('Explain this again'); const x = acCtxRes(); await enter(); const out = [x.blocked, x.why, n0, nm(), st().length > 0, E('ai-input').value]; await unselEd(); E('ai-input').value = ''; return JSON.stringify(out)"
    T 'CX1-2 "Explain this again" with a selection and earlier turns: held for clarification, zero provider calls for it' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"ambiguous-this",2,2,true,"Explain this again"]' -and @(Posts).Count -eq 1)
    # Finding 2: Vault results are bound to the draft and query (Stage 2: the query comes from the message).
    $r = J "$X vaultSetRoot(V); await until(() => vault.state === 'ok' && vault.rows.length > 0); return vault.state"
    T 'CX2-0 Synthetic Vault folder open' $r ($r -eq 'ok')
    Mock-Reset
    $r = J "$X await fresh(); await vask('Search my vault for the budget @hello'); const a = refs(); const i = E('ai-input'); i.value = 'What does my vault say about the garden? @hello'; i.dispatchEvent(new Event('input')); await pause(30); const mid = acCtxItems().items.length; await vwait(); const b = refs(); const q = acCtx.search.query; await enter(); return JSON.stringify([a.length > 0, mid, b.length > 0 && !b.some(x => a.includes(x)), q, last().state])"
    T 'CX2-1 Two successive Vault questions: the second neither inherits the first''s excerpts nor sends them; the edit sets results aside at once' "$r posts=$(@(Posts).Count) budget=$(Body-Has 'ZQVBUDGET') garden=$(Body-Has 'ZQVGARDEN')" ($r -eq '[true,0,true,"garden","complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); const p = acCtxSearch('budget'); await newChat(); await p; await pause(600); const out = [acCtx.search.found.length, acCtxItems().items.length]; E('ai-input').value = ''; return JSON.stringify(out)"
    T 'CX2-2 A late search result after the draft was abandoned (new conversation) is discarded' "$r posts=$(@(Posts).Count)" ($r -eq '[0,0]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the garden? @hello'); showList(); const n = acCtxItems().items.length; let b; while ((b = [...document.querySelectorAll('#ai-ctx-list .ai-ctx-remove')][0])) { b.click(); await pause(400); } await enter(); const out = [n > 0, nm(), st()]; E('ai-input').value = ''; await setMode('auto'); return JSON.stringify(out)"
    T 'CX2-3 The last Vault excerpt removed: the Vault-dependent send is held locally, zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,0,"No Vault result is left' -and @(Posts).Count -eq 0)
    # Finding 3: one send per grant, enforced in Rust.
    Mock-Reset
    # Codex re-review 4: consumption is per draft (window, conversation, draft id), not per seal.
    $r = J "$X $AD const c1 = await prep(); await pause(20); const c2 = await prep(); const r1 = await start({ prepared: c1.prep }); await pause(2500); const r2 = await start({ prepared: c2.prep }); const again = await prep().then(x => 'sealed ' + !!x.prep, e => String(e)); return JSON.stringify([!!c1.prep && !!c2.prep && c1.prep !== c2.prep, r1, /already sent/.test(r2), /already sent/.test(again)])"
    T 'CX3-1 Two independently issued seals for one draft, submitted one after the other: exactly one provider request; the draft gets no new seal' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"ok",true,true]' -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$X $AD const c1 = await prep(); await pause(20); const c2 = await prep(); const both = await Promise.all([start({ prepared: c1.prep }), start({ prepared: c2.prep })]); await pause(2500); const again = await start({ prepared: c1.prep }); return JSON.stringify([c1.prep !== c2.prep, both.filter(x => x === 'ok').length, both.filter(x => /already sent/.test(x)).length, /already sent/.test(again)])"
    T 'CX3-1b Two independently issued seals for one draft, submitted concurrently (and once more): exactly one provider request' "$r posts=$(@(Posts).Count)" ($r -eq '[true,1,1,true]' -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$X $AD const c1 = await prep(); const r1 = await start({ prepared: c1.prep }); await pause(2500); const D2 = nd(); const c2 = await prep({ draft: D2 }); const r2 = await start({ prepared: c2.prep, draft: D2 }); await pause(2500); return JSON.stringify([r1, r2])"
    T 'CX3-1c After a draft was consumed, a fresh draft sends' "$r posts=$(@(Posts).Count)" ($r -eq '["ok","ok"]' -and @(Posts).Count -eq 2)
    Mock-Reset
    $r = J "$X $AD const c1 = await prep(); await failStart(); const r1 = await start({ prepared: c1.prep }); await unfail(); const r2 = await start({ prepared: c1.prep }); await pause(2500); return JSON.stringify([r1, r2])"
    T 'CX3-1d A refused start (synthetic) consumes nothing: the same seal then sends, once' "$r posts=$(@(Posts).Count)" ($r -eq '["refused: ZQSYNTH refused start","ok"]' -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$X $AD const c = await prep({ draft: '' }); const r1 = await start({ prepared: c.prep || null, draft: null }); return JSON.stringify([c.prep || '', r1.slice(0, 9)])"
    T 'CX3-2 An attached request without a draft: no grant is issued and Send is refused before transport' "$r posts=$(@(Posts).Count)" ($r -eq '["","refused: "]' -and @(Posts).Count -eq 0)
    # Finding 4: UI state is kept until the backend admits the request.
    Mock-Reset
    $r = J "$X await fresh(); window.__zqN = docs.length; const a = getActive().id; openNewTab(); await pause(400); editor.value = 'ZQOTHERDOC body'; editor.dispatchEvent(new Event('input')); await pause(300); const o = getActive().id; setActiveTab(a); await pause(400); await setMode('tabs'); showList(); let rb; while ((rb = [...document.querySelectorAll('#ai-ctx-list .ai-ctx-remove')].find(b => b.dataset.key && b.dataset.key !== 'editor:' + a))) { rb.click(); await pause(400); } window.__zqO = o; await typeMsg('Compare my open tabs @hello'); await failStart(); await enter(); const k = 'editor:' + o; const x = [E('ai-input').value, acCtx.mode, acCtx.manual, acCtxDraft().removed.has(k) && acCtxItems().items.every(i => i.ref === a), last().state, last().errorMessage]; await unfail();  await enter(); const y = [last().state, acCtx.mode]; return JSON.stringify([...x, ...y])"
    T 'CX4-1 Send refused by cmd_ai_chat_start (synthetic): the text, the context choice and the removal are kept; the retry sends exactly that' "$r posts=$(@(Posts).Count) other=$(Body-Has 'ZQOTHERDOC')" ($r -eq '["Compare my open tabs @hello","tabs",true,true,"error","ZQSYNTH refused start","complete","auto"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB') -and -not (Body-Has 'ZQOTHERDOC'))
    Mock-Reset
    $r = J "$X await fresh(); await setMode('document'); await typeMsg('Explain the second line @hello'); await enter(); const id0 = last().id; const n0 = nm(); await failStart(); acRegenerate(); await pause(1500); await idle(); const x = [last().id === id0, nm() === n0, last().state, st(), E('ai-status').hidden === false]; await unfail(); acRegenerate(); await pause(1500); await idle(); await pause(300); return JSON.stringify([...x, last().id !== id0, nm() === n0, last().state])"
    T 'CX4-2 Regenerate (first send + one retry = 2 requests): preparation succeeds, cmd_ai_chat_start refuses (synthetic): the earlier reply is kept; the retry replaces it' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true,"complete","ZQSYNTH refused start",true,true,true,"complete"]' -and @(Posts).Count -eq 2 -and (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('A plain question @hello'); await failStart(1500); const i = E('ai-input'); i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(300); i.value = 'ZQNEWER typing'; await pause(2000); await idle(); const x = [i.value, last().state]; await unfail(); i.value = ''; return JSON.stringify(x)"
    T 'CX4-3 Newer composer text is not overwritten by an older refusal' "$r posts=$(@(Posts).Count)" ($r -eq '["ZQNEWER typing","error"]' -and @(Posts).Count -eq 0)
    # Codex re-review 4, finding 2: a refused message never enters saved or replayed history.
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('ZQREFUSED alpha @hello'); await failStart(); await enter(); await unfail(); const c = aiChat.conv; const shown = c.messages.filter(m => m.text.includes('ZQREFUSED')).length; const saved = await invoke('cmd_ai_history_get', { id: c.id }).then(g => JSON.stringify(g).includes('ZQREFUSED'), () => false); const stored = JSON.stringify(acForStore(c)).includes('ZQREFUSED'); const replay = JSON.stringify(acTurnsUpTo(c.messages.length)).includes('ZQREFUSED'); const back = E('ai-input').value; E('ai-input').value = ''; await typeMsg('Unrelated beta question @hello'); await enter(); const after = [c.messages.some(m => m.text.includes('ZQREFUSED')), last().state]; return JSON.stringify([shown, saved, stored, replay, back, ...after])"
    T 'CX4-4 A refused Send: shown as not sent, never saved or replayed; a later unrelated send excludes it (provider payload checked)' "$r posts=$(@(Posts).Count) refused=$(Any-Body-Has 'ZQREFUSED')" ($r -eq '[1,false,false,false,"ZQREFUSED alpha @hello",false,"complete"]' -and @(Posts).Count -eq 1 -and -not (Any-Body-Has 'ZQREFUSED') -and (Body-Has 'Unrelated beta question'))
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('ZQRETRY gamma @hello'); await failStart(); await enter(); await unfail(); const back = E('ai-input').value; await enter(); const c = aiChat.conv; return JSON.stringify([back, c.messages.filter(m => m.role === 'user' && m.text.includes('ZQRETRY')).length, c.messages.length, last().state])"
    T 'CX4-5 Retry after a refused Send sends the text exactly once (provider payload checked)' "$r posts=$(@(Posts).Count) count=$(Body-Count 'ZQRETRY gamma')" ($r -eq '["ZQRETRY gamma @hello",1,2,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Count 'ZQRETRY gamma') -eq 1)
    Mock-Reset
    $r = J "$X await unfail(); const t = docs.find(d => d.id === window.__zqO); if (t) { setActiveTab(t.id); await pause(300); editor.value = ''; editor.dispatchEvent(new Event('input')); getActive().dirty = false; removeDoc(t.id); await pause(400); } setActiveTab(docs[0].id); await pause(300); return String(docs.length === window.__zqN)"
    T 'CX4 cleanup: the extra tab closed' $r ($r -eq 'true')
    # Finding 5: explicit editor source plus chosen Vault files from the composer.
    Mock-Reset
    $r = J "$X await fresh(); await setMode('document'); await acCtxAddPaths([V + '\\Notes\\budget.md']); await pause(300); await acCtxPrepare(); showList(); const c = acCtx.comp; const pv = [acCtx.mode, c ? c.sources.map(s => s.kind).join('+') : '', /2 sources ready to send/.test(sum()), !!E('ai-ctx-menu').querySelector('[data-mode=vaultFiles]'), awContextOk()]; await typeMsg('Compare the two @hello'); await enter(); const m = last(); const u = aiChat.conv.messages[nm() - 2]; return JSON.stringify([...pv, m.state, (m.sources || []).map(s => s.kind).join('+'), (u.sources || []).map(s => s.kind).join('+'), acCtx.mode])"
    T 'CX5-1 Current document + a chosen Vault file from the composer: previewed together (Web paused), both sent, both attributed' "$r posts=$(@(Posts).Count) doc=$(Body-Has 'ZQDOCB') vault=$(Body-Has 'ZQVBUDGET')" ($r -eq '["mixed","editor+vault",true,true,false,"complete","editor+vault","editor+vault","auto"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB') -and (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); await setMode('document'); await acCtxAddPaths([V + '\\Notes\\budget.md', V + '\\Notes\\garden.md']); await pause(300); await acCtxPrepare(); showList(); const n0 = acCtx.comp.sources.length; rmFor('garden').click(); await pause(500); const a = [acCtx.mode, acCtx.comp.sources.length]; rmFor('doc.md').click(); await pause(500); const b = acCtx.comp.sources.map(s => s.kind).join('+'); await typeMsg('Summarize what is left @hello'); await enter(); return JSON.stringify([n0, ...a, b, last().state])"
    T 'CX5-2 Each chosen source can be taken out on its own (a Vault file, then the document); exactly the rest is sent' "$r posts=$(@(Posts).Count)" ($r -eq '[3,"mixed",2,"vault","complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVBUDGET') -and -not (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQDOCB'))

    # Codex re-review 4, finding 3: Vault evidence and chosen files are bound to the request that authorized them.
    Mock-Reset
    $r = J "$X await fresh(); await setMode('auto'); await vask('Search my vault for the budget @hello'); const m0 = acCtxRes().mode; const a = refs(); const g0 = acCtx.search.gen; const i = E('ai-input'); i.value = 'Search my vault for the budget @hello and its totals'; i.dispatchEvent(new Event('input')); await pause(30); const grown = refs().length; await vwait(); const re = [acCtx.search.gen > g0, acCtx.search.ask === acCtxAsk(), refs().length > 0]; await vask('Search my vault for garden notes @hello'); const b = refs(); await enter(); return JSON.stringify([m0, a.length > 0, grown, ...re, b.length > 0 && !b.some(x => a.includes(x)), last().state])"
    T 'CX6-1 Automatic: appended text sets the checked excerpts aside at once (no reuse) and the new revision is searched for itself; a rewrite sends only its own evidence' "$r posts=$(@(Posts).Count) budget=$(Body-Has 'ZQVBUDGET') garden=$(Body-Has 'ZQVGARDEN')" ($r -eq '["vaultSearch",true,0,true,true,true,true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the budget? @hello'); const a = refs().length; await typeMsg('Tell me about roses @hello'); const b = [acCtxRes().mode, refs().length]; await enter(); return JSON.stringify([a > 0, ...b, last().state])"
    T 'CX6-1b A Vault question rewritten into one that is not: none of the old excerpts are sent' "$r posts=$(@(Posts).Count) budget=$(Body-Has 'ZQVBUDGET') roses=$(Body-Has 'Tell me about roses')" ($r -eq '[true,"none",0,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQVBUDGET') -and (Body-Has 'Tell me about roses'))
    # Codex re-review 5: results are bound to the exact message revision; appended text redirects.
    $RD = "await fresh(); await setMode('auto'); await vask('Search my Vault for the budget @hello'); const a = [refs().length > 0, acCtx.comp ? acCtx.comp.sources.length : 0]; await typeMsg('Search my Vault for the budget @hello Actually, search for garden notes instead.'); await acCtxPrepare(); const pv = [refs().length, acCtx.comp && !acCtxRes().blocked && !acCtxItems().blocked ? acCtx.comp.sources.length : 0, /ready to send/.test(sum()), acCtxRes().why]; await enter(); const held = [nm(), st().length > 0, E('ai-input').value.includes('Actually')];"
    Mock-Reset
    $r = J "$X $RD E('ai-input').value = ''; return JSON.stringify([...a, ...pv, ...held])"
    T 'CX6-4 Appended redirection ("Actually, search for garden notes instead."): the budget excerpts leave the preview, the message is asked to name one thing; Send makes zero provider calls' "$r posts=$(@(Posts).Count)" ($r -eq '[true,1,0,0,false,"vault-query",0,true,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X $RD await vask('Search my vault for garden notes @hello'); const g = refs().length; await enter(); return JSON.stringify([...a, ...pv, ...held, g > 0, last().state])"
    T 'CX6-5 After the redirection, the message corrected to one request: only the evidence found for it (garden, not budget) is sent' "$r posts=$(@(Posts).Count) garden=$(Body-Has 'ZQVGARDEN') budget=$(Body-Has 'ZQVBUDGET')" ($r -eq '[true,1,0,0,false,"vault-query",0,true,true,true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X $RD await setMode('document'); await enter(); const out = [...a, ...pv, ...held, last().state]; await setMode('auto'); return JSON.stringify(out)"
    T 'CX6-6 After the redirection, an explicit context choice (Current document) sends only that: no old Vault excerpts' "$r posts=$(@(Posts).Count) doc=$(Body-Has 'ZQDOCB') budget=$(Body-Has 'ZQVBUDGET')" ($r -eq '[true,1,0,0,false,"vault-query",0,true,true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDOCB') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); await srch('budget'); const f0 = acCtx.search.found.length; const r0 = refs().length; await vask('What does my vault say about the budget? @hello'); const r1 = refs().length; const bound = acCtx.search.ask === acCtxAsk(); await enter(); return JSON.stringify([f0 > 0, r0, r1 > 0, bound, last().state])"
    T 'CX6-7 Search before typing: results found for the empty composer are not reused; the finished question is searched for itself and sent once' "$r posts=$(@(Posts).Count) budget=$(Body-Has 'ZQVBUDGET')" ($r -eq '[true,0,true,true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVBUDGET') -and (Body-Has 'What does my vault say about the budget?'))
    Mock-Reset
    $r = J "$X await fresh(); await invoke('cmd_vault_test_faults', { faults: 'search-delay=400' }); const i = E('ai-input'); i.focus(); i.value = 'What does my vault say about the budget? @hello'; i.dispatchEvent(new Event('input')); await until(() => acCtx.search.running, 5000); const g0 = acCtx.search.gen; i.value = 'What does my vault say about the garden? @hello'; i.dispatchEvent(new Event('input')); await pause(30); const x = [refs().length]; await vwait(); await unfail(); const y = [acCtx.search.gen - g0 >= 2, acCtx.search.query, refs().length > 0]; await enter(); return JSON.stringify([...x, ...y, last().state])"
    T 'CX6-8 The message edited while its search runs: the old search is stopped and its results never shown or sent; the new message is searched for itself' "$r posts=$(@(Posts).Count) garden=$(Body-Has 'ZQVGARDEN') budget=$(Body-Has 'ZQVBUDGET')" ($r -eq '[0,true,"garden",true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); acCtx.files = []; /* files chosen by earlier cases */ await setMode('document'); const conv0 = aiChat.conv.id; const keep = dialogApi.open; dialogApi.open = () => new Promise((res) => setTimeout(() => res([V + '\\Notes\\budget.md']), 800)); const p = acCtxPickFiles(); await pause(100); await newChat(); await p; dialogApi.open = keep; await pause(300); await setMode('document'); await acCtxPrepare(); const pv = acCtx.comp ? acCtx.comp.sources.map(s => s.kind).join('+') : ''; const out0 = [aiChat.conv.id !== conv0, acCtx.files.length, acCtx.mode, pv]; await typeMsg('Explain the second line @hello'); await enter(); return JSON.stringify([...out0, last().state])"
    T 'CX6-2 A picker result arriving after a conversation switch is discarded: absent from the preview and the payload' "$r posts=$(@(Posts).Count) budget=$(Body-Has 'ZQVBUDGET') doc=$(Body-Has 'ZQDOCB')" ($r -eq '[true,0,"document","editor","complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQVBUDGET') -and (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$X await fresh(); acCtx.files = []; /* files chosen by earlier cases */ await setMode('document'); const d0 = acCtxDraft().id; const p = acCtxAddPaths([V + '\\Notes\\garden.md']); acCtxEndDraft(); await p; await pause(300); await setMode('document'); await acCtxPrepare(); const pv = acCtx.comp ? acCtx.comp.sources.map(s => s.kind).join('+') : ''; const out0 = [acCtxDraft().id !== d0, acCtx.files.length, acCtx.mode, pv]; await typeMsg('Explain the second line @hello'); await enter(); return JSON.stringify([...out0, last().state])"
    T 'CX6-3 A file-read result arriving after the draft was abandoned is discarded: absent from the preview and the payload' "$r posts=$(@(Posts).Count) garden=$(Body-Has 'ZQVGARDEN') doc=$(Body-Has 'ZQDOCB')" ($r -eq '[true,0,"document","editor","complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQVGARDEN') -and (Body-Has 'ZQDOCB'))

    # ================= M: legacy default context (MIG-01) =================
    $cfg = "$data\ai-config.json"
    foreach ($case in @(@('tabs', 'auto', 'auto'), @('document', 'auto', 'auto'), @('vaultSearch', 'auto', 'auto'), @('none', 'none', 'none'), @('selection', 'selection', 'document'))) {
        Stop-App
        $t = [IO.File]::ReadAllText($cfg, $enc)
        $t = [regex]::Replace($t, '"defaultContext"\s*:\s*"[^"]*"', '"defaultContext":"' + $case[0] + '"')
        $t = [regex]::Replace($t, '"customInstructions"\s*:\s*"[^"]*"', '"customInstructions":"ZQKEEP"')
        [IO.File]::WriteAllText($cfg, $t, $enc)
        Start-App $Exe "$work\doc.md"
        Start-Sleep -Seconds 4
        $r = J "$Q await panel(); const a = [acCtx.mode, acCtx.manual, acCtx.selOnly]; openSettings(); showSettingsTab('ai'); await pause(400); const v = [E('ai-context').value, ai.view.config.customInstructions, ai.view.config.webSearch, ai.view.config.provider]; closeSettings(); await pause(200); return JSON.stringify([...a, ...v])"
        $sel = $(if ($case[0] -eq 'selection') { 'true' } else { 'false' })
        $want = '["' + $case[2] + '",false,' + $sel + ',"' + $case[1] + '","ZQKEEP",true,"openai"]'
        T "M01 Legacy default '$($case[0])': the composer starts at '$($case[2])', Settings shows '$($case[1])'; other settings kept" $r ($r -eq $want)
    }
    $r = In-Settings "await setVal('ai-context', 'none'); const a = ai.view.config.defaultContext; await setVal('ai-context', 'auto'); return JSON.stringify([a, ai.view.config.defaultContext])"
    $t = [IO.File]::ReadAllText($cfg, $enc)
    T 'M02 Saving from Settings writes only the new values (no broad default remains)' "$r file=$([regex]::Match($t, '"defaultContext"\s*:\s*"[^"]*"').Value)" ($r -eq '["none","auto"]' -and $t -match '"defaultContext"\s*:\s*"auto"' -and $t.Contains('ZQKEEP'))

    # ================= End =================
    $keyHits = @(Mock-Lines | Where-Object { $_ -match 'key=yes' })
    T 'No request carried the key in its body' "body=$($keyHits.Count)" ($keyHits.Count -eq 0)
    T 'doc.md on disk is unchanged (nothing saved)' '' ((Get-Content "$work\doc.md" -Raw) -match 'ZQPRIVATE salary table' -and -not ((Get-Content "$work\doc.md" -Raw) -match 'ZQ(UNSAVED|EDIT|RACE|CHANGED|OTHERDOC)'))
    Stop-App
} finally {
    try { Stop-App } catch {}
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_TEST_HOOKS -ErrorAction SilentlyContinue
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
