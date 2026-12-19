param(
    [string]$Exe = "$PSScriptRoot\..\target-fixture\release\notepad-md.exe"
)
# AI Assistant, v2.4.1 Keyword Aliases, end to end through the real window. The case IDs KA-01..25
# are derived for this release (the original plan list was not kept). Settings (the Add Alias
# switch, rows, validation), expansion of the first word only, once, at the composer, the
# expansion driving context, Vault search, memory and the budget, the backend binding of the typed
# text and alias revision at prepare and start, history (typed text beside what was sent),
# Regenerate without a new expansion, refusal recovery, export, the zero-alias path and both
# themes. Needs a test build (features ai-fixture,test-hooks): providers are replaced by a fake
# provider on this PC (an HttpListener on 127.0.0.1) that saves every request body. No request
# leaves the PC. Keys, documents and aliases are synthetic. The matching rules are also tested in
# Rust (src-tauri/src/ai/alias.rs) and in node (tests/check-alias.js) from tests/alias-vectors.json.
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
$work = "$sp\work-ai241"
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
# Conversation export writes here instead of asking (test builds only).
$env:NOTEPADMD_AI_EXPORT_PATH = "$work\export.md"
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4

    $S1 = "const typeMsg = async (t) => { const i = E('ai-input'); i.focus(); i.value = t; i.dispatchEvent(new Event('input')); await pause(450); await until(() => !acCtx.timer, 3000); await pause(250); }; const enter = async () => { E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(700); await idle(); await pause(300); }; const st = () => E('ai-status').hidden ? '' : E('ai-status').textContent; const nm = () => aiChat.conv.messages.length; const sum = () => E('ai-ctx-summary').textContent; const fresh = async () => { await newChat(); await webOff(); await unselEd(); await toInput(); };"
    $KA = "const kaCfg = () => ai.view.config.aliases; const kaErr = () => E('ai-aliases-err').hidden ? '' : E('ai-aliases-err').textContent; const kaRowEls = () => [...E('ai-alias-list').querySelectorAll('.ai-alias-row')]; const kaAdd = async (k, ins) => { E('ai-alias-add').click(); await pause(150); const rs = kaRowEls(); const r = rs[rs.length - 1]; r.querySelector('.ai-alias-kw').value = k; const t = r.querySelector('.ai-alias-in'); t.value = ins; t.dispatchEvent(new Event('change')); await pause(700); return r; }; const kaRm = async (i) => { kaRowEls()[i].querySelector('.ai-alias-rm').click(); await pause(700); }; const kaInv = () => kaRowEls().map(r => [r.querySelector('.ai-alias-kw').getAttribute('aria-invalid') === 'true', r.querySelector('.ai-alias-in').getAttribute('aria-invalid') === 'true']); const eff = (t) => akResolve(t, aiChat.config.aliases); const lu = () => [...aiChat.conv.messages].reverse().find(m => m.role === 'user');"
    $Q = "$PC $S1 $KA"
    function In-Settings([string]$js) { J "$Q openSettings(); showSettingsTab('ai'); await pause(500); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
    function JO($x) { try { $v = ($x | ConvertFrom-Json -ErrorAction Stop); return ,$v } catch { return ,@() } }
    # The newest user turn of the newest request body, as text (every string under it, joined).
    function User-Text {
        $b = Last-Body
        if ($null -eq $b) { return '' }
        $o = $b.O
        $arr = $(if ($o.messages) { $o.messages } elseif ($o.input) { $o.input } elseif ($o.contents) { $o.contents } else { @() })
        $u = @($arr | Where-Object { $_.role -eq 'user' })
        if (-not $u.Count) { return '' }
        $acc = New-Object System.Collections.ArrayList
        $walk = $null
        $walk = { param($x) if ($null -eq $x) { return }; if ($x -is [string]) { [void]$acc.Add($x); return }; if ($x -is [array] -or $x -is [System.Collections.IEnumerable] -and -not ($x -is [string])) { foreach ($y in $x) { & $walk $y }; return }; foreach ($p in $x.PSObject.Properties) { if ($p.Name -in @('text', 'content', 'parts')) { & $walk $p.Value } } }
        & $walk $u[$u.Count - 1]
        $acc -join "`n"
    }
    function Body-Has([string]$s) { $b = Last-Body; if ($null -eq $b) { return $false }; $b.Raw.Contains($s) }
    function User-Has([string]$s) { (User-Text).Contains($s) }
    function Any-Body-Has([string]$s) { foreach ($f in @(Get-ChildItem "$work\bodies" -File -ErrorAction SilentlyContinue)) { if ([IO.File]::ReadAllText($f.FullName, $enc).Contains($s)) { return $true } }; $false }

    # ================= Settings =================
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    T 'Setup: OpenAI gpt-5-mini (fake provider on 127.0.0.1), edits off' $r ($r -eq 'true|openai|gpt-5-mini|true')
    $r = In-Settings "return JSON.stringify([kaCfg(), E('ai-alias-on').checked, kaRowEls().length, !!E('ai-alias-title'), E('ai-alias-list').getAttribute('role')])"
    $cfgText = [IO.File]::ReadAllText("$data\ai-config.json", $enc)
    T 'KA-01 Default: Keyword Aliases off with no entries; the switch is off and the list empty' "$r" ($r -eq '[{"enabled":false,"items":[]},false,0,true,"group"]')

    $r = In-Settings "await setChk('ai-alias-on', true); await kaAdd('tldr', 'ZQEXPAND Summarize the following in three bullet points: @hello'); await kaAdd('sumdoc', 'Summarize this document @hello'); await kaAdd('findb', 'Search my notes for the budget'); await kaAdd('webby', 'Search the web for the latest Rust release @hello'); return JSON.stringify([kaCfg().enabled, kaCfg().items.map(x => x.keyword), kaErr(), kaRowEls().length])"
    $cfgText = [IO.File]::ReadAllText("$data\ai-config.json", $enc)
    T 'KA-02 Add Alias on, four rows added and saved (each saved on change)' "$r file=$($cfgText.Contains('ZQEXPAND'))" ($r -eq '[true,["tldr","sumdoc","findb","webby"],"",4]' -and $cfgText.Contains('ZQEXPAND'))

    $rev0 = J "$Q openSettings(); showSettingsTab('ai'); await pause(400); const v = ai.view.revision; closeSettings(); await pause(200); return v"
    $r = In-Settings "await kaAdd('two words', 'x'); const a = [kaErr(), JSON.stringify(kaInv()[4]), kaRowEls().length, kaCfg().items.length]; await kaRm(4); return JSON.stringify([...a, kaErr(), kaRowEls().length, kaCfg().items.length])"
    T 'KA-03 A keyword with a space is refused: the reason shown, its field marked, the row kept to fix, nothing saved' "$r" ($r -match '^\["[^"]+","\[true,false\]",5,4,"",4,4\]$')
    $r = In-Settings "await kaAdd('TLDR', 'other'); const a = [kaErr(), JSON.stringify(kaInv()[4]), kaCfg().items.length]; await kaRm(4); await kaAdd('ok1', '   '); const b = [kaErr(), JSON.stringify(kaInv()[4]), kaCfg().items.length]; await kaRm(4); return JSON.stringify([...a, ...b, kaErr()])"
    T 'KA-04 A duplicate keyword (differing only in case) and an empty instruction are refused' "$r" ($r -match '^\["[^"]+","\[true,false\]",4,"[^"]+","\[false,true\]",4,""\]$')
    $r = J "$Q openSettings(); showSettingsTab('ai'); await pause(400); const base = JSON.parse(JSON.stringify(ai.view.config.aliases)); const tryA = async (items) => { const c = JSON.parse(JSON.stringify(ai.view.config)); c.aliases = { enabled: true, items }; const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res.view; return !!(res.errors && res.errors.aliases); }; const out = [await tryA([{ keyword: 'k'.repeat(65), instruction: 'x' }]), await tryA([{ keyword: 'k'.repeat(64), instruction: 'x' }]), await tryA([{ keyword: 'big', instruction: 'x'.repeat(4097) }]), await tryA([{ keyword: 'ctl', instruction: 'a' + String.fromCharCode(7) + 'b' }]), await tryA(Array.from({ length: 129 }, (_, i) => ({ keyword: 'k' + i, instruction: 'x' })))]; await tryA(base.items); const fin = JSON.stringify(ai.view.config.aliases.items.map(x => x.keyword)); refreshAiPage && await refreshAiPage(); closeSettings(); await pause(300); return JSON.stringify([...out, fin])"
    T 'KA-05 Limits: keyword over 64, instruction over 4096 bytes, a control character, 129 entries refused; 64 accepted' "$r" ($r -eq '[true,false,true,true,true,"[\"tldr\",\"sumdoc\",\"findb\",\"webby\"]"]')

    # ================= Expansion =================
    Mock-Reset
    $r = J "$Q await panel(); await fresh(); const raw = '  tldr the meeting notes @hello'; await typeMsg(raw); const e = eff(raw); await enter(); return JSON.stringify([e, lu().text, lu().typedText, E('ai-input').value])"
    $o = JO $r
    T 'KA-06 Leading whitespace, then the keyword: replaced once; the provider receives the expansion' "$r user=[$(User-Text)]" ($o[0] -eq '  ZQEXPAND Summarize the following in three bullet points: @hello the meeting notes @hello' -and $o[1] -eq $o[0] -and $o[2] -eq '  tldr the meeting notes @hello' -and (User-Has $o[0]) -and -not (User-Has 'tldr the meeting') -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$Q await fresh(); const raw = 'TlDr  a\n\n  b\tc é\u{1F31E} @hello  '; await typeMsg(raw); const e = eff(raw); await enter(); return JSON.stringify([e, lu().text === e, e.endsWith(' a\n\n  b\tc é\u{1F31E} @hello  ')])"
    $o = JO $r
    $ut = (User-Text) -replace "`n", '\n' -replace "`t", '\t'
    T 'KA-07 Matched without regard to case; the rest of the text is kept exactly (spaces, blank lines, tabs, non-ASCII)' "$r user=[$ut]" ($o[1] -eq $true -and $o[2] -eq $true -and $o[0].StartsWith('ZQEXPAND') -and (User-Has $o[0].TrimEnd()) -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$Q const out = []; const q = String.fromCharCode(34); for (const raw of [q + 'tldr' + q + ' x @hello', 'tldr: x @hello', 'tldr, x @hello', 'please tldr x @hello', '(tldr) x @hello']) { await fresh(); await typeMsg(raw); const e = eff(raw); await enter(); out.push([e, lu().text === raw, lu().typedText === undefined]); } return JSON.stringify(out)"
    T 'KA-08 Quoted, punctuated or later keywords do not match: sent exactly as typed, no typed text kept' "$r posts=$(@(Posts).Count) exp=$(Any-Body-Has 'ZQEXPAND')" ($r -eq '[[null,true,true],[null,true,true],[null,true,true],[null,true,true],[null,true,true]]' -and @(Posts).Count -eq 5 -and -not (Any-Body-Has 'ZQEXPAND'))
    Mock-Reset
    $r = J "$Q await fresh(); const raw = 'tldr tldr @hello'; await typeMsg(raw); await enter(); return JSON.stringify([lu().text])"
    T 'KA-09 Expanded once: a second keyword and the instruction itself are not expanded again' "$r" ($r -eq '["ZQEXPAND Summarize the following in three bullet points: @hello tldr @hello"]' -and (User-Has 'bullet points: @hello tldr @hello'))
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('tldr'); const a = eff('tldr'); await enter(); return JSON.stringify([a, lu().text, lu().typedText])"
    T 'KA-10 The keyword alone sends just the instruction' "$r" ($r -eq '["ZQEXPAND Summarize the following in three bullet points: @hello","ZQEXPAND Summarize the following in three bullet points: @hello","tldr"]' -and @(Posts).Count -eq 1)

    # ================= Context from the effective text =================
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('sumdoc'); const x = acCtxRes(); const s = sum(); await enter(); return JSON.stringify([x.mode, /^Automatic: \d+ sources? ready to send/.test(s), nm()])"
    T 'KA-11 Automatic context reads the expansion: an alias asking for the document attaches it' "$r doc=$(Body-Has 'ZQDOCB')" ($r -eq '["document",true,2]' -and (Body-Has 'ZQDOCB') -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('findb'); const x = acCtxRes(); const k = acCtxAsk ? String(acCtxAsk()) : ''; await enter(); return JSON.stringify([x.mode, nm(), /Vault/.test(st()), k.startsWith('alias' + String.fromCharCode(0))])"
    T 'KA-12 A Vault search is planned from the expansion and its results bound to the alias (held until checked)' "$r posts=$(@(Posts).Count)" ($r -eq '["vaultSearch",0,true,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); const raw = 'tldr notes'; await typeMsg(raw); const d = acCtxDraftText(); const t = acCtxTypedText(); E('ai-input').value = ''; await pause(300); return JSON.stringify([d, t])"
    T 'KA-13 The draft text used for context, memory and the budget is the expansion; the raw text is kept for freshness' "$r" ($r -eq '["ZQEXPAND Summarize the following in three bullet points: @hello notes","tldr notes"]')

    # ================= Backend binding =================
    $r = J "$Q const out = []; const P = (a) => invoke('cmd_ai_context_prepare', Object.assign({ items: [], scope: { mode: 'none', doc: '', auto: true }, conversationId: null, draft: null, draftChars: 3, web: false }, a)).then(() => 'OK', e => String(e)); out.push(await P({ typed: 'nothing to expand' })); out.push(await P({ typed: 'tldr x', items: [{ kind: 'memory', ref: 'memory', text: 'tldr x' }] })); out.push(await P({ typed: 'tldr x', items: [{ kind: 'memory', ref: 'memory', text: eff('tldr x') }] })); return JSON.stringify(out)"
    $o = JO $r
    T 'KA-14 Prepare: a typed text that no longer expands is stale; memory is consulted for the expansion only' "$r" ($o[0] -like '*Keyword Aliases changed*' -and $o[1] -like '*Keyword Aliases changed*' -and $o[2] -notlike '*Keyword Aliases changed*')
    Mock-Reset
    $r = J "$Q openSettings(); showSettingsTab('ai'); await pause(400); const rev = ai.view.revision; closeSettings(); await pause(200); const S = (typed, last, ar) => new Promise((res) => { const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; invoke('cmd_ai_chat_start', { conversationId: 'ka-' + Math.random().toString(36).slice(2), turns: [{ role: 'user', text: last }], context: null, editIntent: false, webSearch: false, scope: { mode: 'none', doc: '', auto: true }, prepared: null, draft: null, typed, aliasRev: ar, onEvent: ch }).then(() => res('STARTED'), (e) => res(typeof e === 'string' ? e : JSON.stringify(e))); }); const e = eff('tldr x @hello'); const out = [await S('tldr x @hello', e, rev + 1), await S('tldr x @hello', e, null), await S('tldr x @hello', 'tldr x @hello', rev), await S('tldr y @hello', e, rev)]; return JSON.stringify(out)"
    $o = JO $r
    T 'KA-15 Start: refused for an old alias revision, a missing revision, or text the alias does not give; no request made' "$r posts=$(@(Posts).Count)" (@($o | Where-Object { $_ -like '*Keyword Aliases changed*' }).Count -eq 4 -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('tldr race @hello'); const revBefore = ai.view.revision; const c = JSON.parse(JSON.stringify(ai.view.config)); c.aliases.items[0].instruction = 'ZQNEWER instruction @hello'; const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); const raced = res && (!res.errors || !res.errors.aliases) ? 2 : 3; await enter(); await pause(800); const msgs = aiChat.conv.messages.map(m => String(m.errorMessage || '')).join(' | '); const a = [raced, E('ai-input').value, msgs + ' | ' + st(), ai.view.revision > revBefore]; await enter(); return JSON.stringify([...a, lu().text, lu().typedText])"
    $o = JO $r
    T 'KA-16 Aliases changed between the page expanding and the start: refused at the backend, nothing sent, the typed text returned; the next Send uses the new alias' "$r posts=$(@(Posts).Count)" ($o[0] -eq 2 -and $o[1] -eq 'tldr race @hello' -and $o[2] -like '*Keyword Aliases changed*' -and $o[3] -eq $true -and $o[4] -eq 'ZQNEWER instruction @hello race @hello' -and $o[5] -eq 'tldr race @hello' -and @(Posts).Count -eq 1 -and -not (Any-Body-Has 'ZQEXPAND'))
    $r = In-Settings "const t = kaRowEls()[0].querySelector('.ai-alias-in'); t.value = 'ZQEXPAND Summarize the following in three bullet points: @hello'; t.dispatchEvent(new Event('change')); await pause(700); return kaCfg().items[0].instruction"
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('webby'); await enter(); return JSON.stringify([!!lu().webSearch, ws(), !!lu().editIntent, last().state])"
    T 'KA-17 An alias that asks for a web search gives no Web, edit or memory authority (Web stays off)' "$r web=$(Body-Has 'web_search')" ($r -match '^\[false,"false,' -and -not (Body-Has '"web_search') -and @(Posts).Count -eq 1)

    # ================= History, display, Regenerate, refusal =================
    Mock-Reset
    $r = J "$Q await fresh(); await typeMsg('tldr show me @hello'); await enter(); await pause(600); const u = [...E('ai-log').querySelectorAll('.ai-user')].pop(); const d = u && u.querySelector('details.ai-alias-sent'); return JSON.stringify([lu().text, lu().typedText, !!d, d && d.open, d && d.querySelector('summary').textContent, d && d.querySelector('.ai-alias-text').textContent, u && u.textContent.includes('tldr show me')])"
    $o = JO $r
    $h = Hist-Text
    T 'KA-18 History keeps the expansion as the message and the typed text beside it' "$($o[0]) | $($o[1]) | file=$($h.Contains('typedText'))" ($o[0] -eq 'ZQEXPAND Summarize the following in three bullet points: @hello show me @hello' -and $o[1] -eq 'tldr show me @hello' -and $h -match '"typedText"\s*:\s*"tldr show me @hello"')
    T 'KA-19 Shown as typed, with a closed disclosure of what was sent' "$r" ($o[2] -eq $true -and $o[3] -eq $false -and $o[4] -eq 'Sent with a Keyword Alias' -and $o[5] -eq $o[0] -and $o[6] -eq $true)
    Mock-Reset
    $r = In-Settings "const t = kaRowEls()[0].querySelector('.ai-alias-in'); t.value = 'ZQCHANGED @hello'; t.dispatchEvent(new Event('change')); await pause(700); return kaCfg().items[0].instruction"
    $r2 = J "$Q await panel(); acRegenerate(); await pause(500); await idle(); await pause(400); return JSON.stringify([lu().text, lu().typedText, last().state])"
    T 'KA-20 Regenerate sends the stored expansion again, never expanding anew (alias since changed)' "$r2 user=[$(User-Text)]" ($r -eq 'ZQCHANGED @hello' -and $r2 -eq '["ZQEXPAND Summarize the following in three bullet points: @hello show me @hello","tldr show me @hello","complete"]' -and (User-Has 'ZQEXPAND Summarize') -and -not (Body-Has 'ZQCHANGED') -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$Q await fresh(); await invoke('cmd_vault_test_faults', { faults: 'ai-start-refuse' }); await typeMsg('tldr refused @hello'); await enter(); await pause(500); const lm = last(); const a = [E('ai-input').value, String(lm && lm.errorMessage || st()).length > 0, aiChat.conv.messages.filter(m => m.role === 'user' && m.state === 'complete').length]; await invoke('cmd_vault_test_faults', { faults: '' }); await enter(); return JSON.stringify([...a, lu().text, lu().typedText])"
    $o = JO $r
    T 'KA-21 A refused message gives back the text as typed (not the expansion); the retry sends it' "$r posts=$(@(Posts).Count)" ($o[0] -eq 'tldr refused @hello' -and $o[1] -eq $true -and $o[3] -eq 'ZQCHANGED @hello refused @hello' -and $o[4] -eq 'tldr refused @hello' -and @(Posts).Count -eq 1)

    # Both themes: the Settings block and the disclosure take the theme's colours.
    $r = J "$Q const lum = (c) => { const m = c.match(/[\d.]+/g).map(Number); const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }; return 0.2126 * f(m[0]) + 0.7152 * f(m[1]) + 0.0722 * f(m[2]); }; const cr = (a, b) => { const x = lum(a), y = lum(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); }; const bgOf = (el) => { while (el) { const b = getComputedStyle(el).backgroundColor; if (b && !/rgba\(0, 0, 0, 0\)|transparent/.test(b)) return b; el = el.parentElement; } return 'rgb(255, 255, 255)'; }; const out = []; for (const th of ['light', 'dark']) { themeOverride = th; applyTheme(); await pause(300); openSettings(); showSettingsTab('ai'); await pause(400); E('ai-alias-add').click(); await pause(150); const kw = kaRowEls()[0].querySelector('.ai-alias-kw'); const c1 = cr(getComputedStyle(kw).color, bgOf(kw)); const t1 = cr(getComputedStyle(E('ai-alias-title')).color, bgOf(E('ai-alias-title'))); await kaRm(kaRowEls().length - 1); closeSettings(); await pause(300); const s = [...E('ai-log').querySelectorAll('details.ai-alias-sent summary')].pop(); const c2 = s ? cr(getComputedStyle(s).color, bgOf(s)) : 0; out.push([th, document.documentElement.getAttribute('data-theme'), c1 >= 4.5, t1 >= 4.5, c2 >= 4.5, Math.round(c2 * 10) / 10]); } themeOverride = null; applyTheme(); return JSON.stringify(out)"
    T 'KA-25 Both themes: the alias fields, heading and disclosure are readable (contrast at least 4.5:1)' $r ($r -match '^\[\["light","light",true,true,true,[\d.]+\],\["dark","dark",true,true,true,[\d.]+\]\]$')

    # ================= Old records, export, zero aliases =================
    $r = J "$Q const s = JSON.stringify(exportableSettings()); return JSON.stringify([s.includes('ZQCHANGED'), s.includes('sumdoc'), s.includes('aliases')])"
    T 'KA-22 Settings export leaves Keyword Aliases out (they stay on this PC)' $r ($r -eq '[false,false,false]')
    $r = J "$Q const p = await invoke('cmd_ai_history_export', { id: aiChat.conv.id }).catch(e => 'ERR ' + e); return String(p)"
    $md = $(if ($r -and (Test-Path $r)) { [IO.File]::ReadAllText($r, $enc) } else { '' })
    T 'KA-23 Markdown export shows the typed text, then what was sent' "path=$r" ($md.Contains('tldr refused @hello') -and $md.Contains('_Sent with a Keyword Alias as:_') -and $md.Contains('> ZQCHANGED @hello refused @hello'))
    if ($r -and (Test-Path $r)) { Remove-Item $r -Force }

    # Records from before v2.4.1 (no typedText) and messages that did not expand stay as they were.
    Stop-App
    $hj = Get-Content $hist -Raw -Encoding UTF8 | ConvertFrom-Json
    $convs = @($(if ($hj.conversations) { $hj.conversations } elseif ($hj.data) { $hj.data.conversations } else { @() }))
    $plain = @($convs | ForEach-Object { $_.messages } | Where-Object { $_.role -eq 'user' -and $_.text -like '*tldr: x*' })
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$Q await panel(); const all = (await invoke('cmd_ai_history_list', { query: '' }).catch(() => null)); return JSON.stringify([aiChat.on, Array.isArray(all) || (all && typeof all === 'object')])"
    T 'KA-24a Old and unexpanded messages carry no typed text, and load unchanged after restart' "plain=$($plain.Count) typed=$(@($plain | Where-Object { $_.typedText }).Count) $r" ($plain.Count -ge 1 -and @($plain | Where-Object { $_.typedText }).Count -eq 0 -and $r -match '^\[true,true\]')

    Mock-Reset
    $r = In-Settings "await setChk('ai-alias-on', false); return JSON.stringify([kaCfg().enabled, kaCfg().items.length, kaRowEls().length, akKey(aiChat.config.aliases)])"
    $r2 = J "$Q await fresh(); await typeMsg('tldr off @hello'); await enter(); return JSON.stringify([lu().text, lu().typedText === undefined])"
    T 'KA-24 Off: the rows are kept but nothing expands; the message goes as typed' "$r $r2" ($r -eq '[false,4,4,""]' -and $r2 -eq '["tldr off @hello",true]' -and (User-Has 'tldr off @hello') -and -not (Body-Has 'ZQCHANGED'))
    Mock-Reset
    $r = In-Settings "await setChk('ai-alias-on', true); for (let i = 0; i < 4; i++) await kaRm(0); return JSON.stringify([kaCfg().enabled, kaCfg().items.length, kaRowEls().length, akKey(aiChat.config.aliases), document.activeElement && document.activeElement.id])"
    $r2 = J "$Q await fresh(); await typeMsg('tldr empty @hello'); const k = acCtxAsk ? String(acCtxAsk()) : ''; await enter(); return JSON.stringify([lu().text, lu().typedText === undefined, k.startsWith('alias')])"
    T 'KA-25a On with no entries (the zero-alias path): nothing expands; Remove of the last row moves focus to Add Alias' "$r $r2" ($r -eq '[true,0,0,"","ai-alias-add"]' -and $r2 -eq '["tldr empty @hello",true,false]' -and @(Posts).Count -eq 1)

    # ================= Codex review: seal, budget, Vault, quotes, Regenerate, reset =================
    # Every case below adds the aliases it needs (the list is empty after KA-25a).
    $r = In-Settings "await kaAdd('tldr', 'ZQEXPAND Summarize the following in three bullet points: @hello'); await kaAdd('big', 'ZQBIG ' + 'y'.repeat(4000)); return JSON.stringify([kaCfg().enabled, kaCfg().items.map(x => x.keyword), kaErr()])"
    T 'KA-26.0 Setup: tldr and big added' $r ($r -eq '[true,["tldr","big"],""]')
    $SX = "const sc = { mode: 'none', doc: '', auto: true }; const revNow = async () => { openSettings(); showSettingsTab('ai'); await pause(400); const v = ai.view.revision; closeSettings(); await pause(200); return v; }; const PR = (conv, draft, typed, n) => invoke('cmd_ai_context_prepare', { items: [], scope: sc, conversationId: conv, draft, draftChars: n, web: false, typed }).then(c => c, x => ({ err: String(x) })); const ST = (conv, last, typed, draft, prepared, ar) => new Promise((res) => { const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; invoke('cmd_ai_chat_start', { conversationId: conv, turns: [{ role: 'user', text: last }], context: null, editIntent: false, webSearch: false, scope: sc, prepared, draft, typed, aliasRev: ar, onEvent: ch }).then(() => res('STARTED'), (x) => res(typeof x === 'string' ? x : JSON.stringify(x))); }); const F = (f) => invoke('cmd_vault_test_faults', { faults: f }); const setIns = async (k, ins, refresh) => { const c = JSON.parse(JSON.stringify(ai.view.config)); c.aliases.items.find(x => x.keyword === k).instruction = ins; const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); if (refresh) await aiKeyRefresh(); return !(res.errors && res.errors.aliases); };"
    $Y = "$Q $SX"

    # Codex review 1: an alias-only send (nothing attached) needs its own prepared grant.
    Mock-Reset
    $r = J "$Y await panel(); const rev = await revNow(); const conv = 'ka26' + Math.random().toString(36).slice(2, 8); const raw = 'tldr seal @hello'; const e = eff(raw); const n = [...e].length; const out = []; out.push(await ST(conv, e, raw, 'kad0', null, rev)); out.push(await ST(conv, e, raw, 'kad0', 'p1.1.AAAA', rev)); const a = await PR(conv, 'kada', raw, n); out.push(!!a.prep); out.push(await ST(conv, e, raw, 'kadb', a.prep, rev)); await setIns('big', 'ZQBIG ' + 'y'.repeat(3999), true); const rev2 = ai.view.revision; out.push(rev2 > rev); out.push(await ST(conv, e, raw, 'kada', a.prep, rev2)); const d = await PR(conv, 'kadd', raw, n); out.push(await ST(conv, e, raw, 'kadd', d.prep, rev2)); await pause(2500); out.push(await ST(conv, e, raw, 'kadd', d.prep, rev2)); return JSON.stringify(out)"
    $o = JO $r
    $p = @(Posts).Count
    T 'KA-26 Alias-only send: a missing, forged, other-draft or stale seal is refused with no request; a valid seal makes exactly one request and is then spent' "$r posts=$p" ($o.Count -eq 8 -and $o[0] -like '*Keyword Aliases changed*' -and $o[1] -like '*Keyword Aliases changed*' -and $o[2] -eq $true -and $o[3] -like '*Keyword Aliases changed*' -and $o[4] -eq $true -and $o[5] -like '*Keyword Aliases changed*' -and $o[6] -eq 'STARTED' -and $o[7] -ne 'STARTED' -and $p -eq 1 -and (Body-Has 'ZQEXPAND Summarize the following'))
    Mock-Reset
    $r = J "$Y await fresh(); await typeMsg('tldr sealed page @hello'); await enter(); return JSON.stringify([last().state, lu().text, lu().typedText])"
    T 'KA-26b The page prepares and sends an alias-only message (one request)' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","ZQEXPAND Summarize the following in three bullet points: @hello sealed page @hello","tldr sealed page @hello"]' -and @(Posts).Count -eq 1)

    # Over-budget expansion: the typed text fits, the expansion does not.
    Mock-Reset
    $r = J "$Y await panel(); let lo = 1, hi = 200000; while (hi - lo > 1) { const m = (lo + hi) >> 1; const c = await PR(null, null, 'big ' + 'x'.repeat(m), 0); if (c.over) hi = m; else lo = m; } const raw = 'big ' + 'x'.repeat(lo + 60); const plain = !!(await PR(null, null, null, [...raw].length)).over; const over = (await PR(null, null, raw, 0)).over; await fresh(); await typeMsg(raw); await enter(); await pause(300); return JSON.stringify([lo, plain, over, st(), E('ai-input').value === raw, nm()])"
    $o = JO $r
    T 'KA-27 An alias that takes the message over the budget holds it: nothing sent, the typed text kept, the reason given' "$r posts=$(@(Posts).Count)" ($o.Count -eq 6 -and $o[0] -gt 1000 -and $o[1] -eq $false -and $o[2] -eq $true -and $o[3] -like '*once its keyword is expanded*' -and $o[4] -eq $true -and $o[5] -eq 0 -and @(Posts).Count -eq 0)
    $lo = $o[0]
    Mock-Reset
    $r = J "$Y const rev = await revNow(); const conv = 'ka27' + Math.random().toString(36).slice(2, 8); const raw = 'big ' + 'x'.repeat($lo + 60); const e = eff(raw); const c = await PR(conv, 'kab1', raw, 0); const s = await ST(conv, e, raw, 'kab1', c.prep || null, rev); E('ai-input').value = ''; return JSON.stringify([!!c.over, s])"
    $o = JO $r
    T 'KA-27b The backend refuses the over-budget expansion too, even with its seal (no request)' "$($r.Substring(0, [Math]::Min(200, $r.Length))) posts=$(@(Posts).Count)" ($o[0] -eq $true -and $o[1] -ne 'STARTED' -and @(Posts).Count -eq 0)

    # Codex review: a completed alias-driven Vault send, and an alias changed while the search runs.
    $CXV = "const V = '$Vjs'; const vwait = async () => { await until(() => !acCtx.vtimer && !acCtx.search.running && acCtx.search.done && acCtxVaultFound().mine, 15000); await pause(250); await acCtxPrepare(); }; const vask = async (t) => { await typeMsg(t); await vwait(); }; const refs = () => acCtxItems().items.filter(x => x.kind === 'vault').map(x => x.ref); const pend = () => !!(acCtx.vtimer || acCtx.search.running);"
    $X = "$Y $CXV"
    $r = J "$X vaultSetRoot(V); await until(() => vault.state === 'ok' && vault.rows.length > 0); return vault.state"
    $r2 = In-Settings "await kaAdd('vb', 'Search my vault for the budget @hello'); return kaCfg().items.map(x => x.keyword).join(',')"
    T 'KA-28.0 Setup: the Vault opened; alias vb added' "$r $r2" ($r -eq 'ok' -and $r2 -eq 'tldr,big,vb')
    Mock-Reset
    $r = J "$X await fresh(); await vask('vb'); const a = refs(); const x = acCtxRes(); await enter(); return JSON.stringify([x.mode, a.length, last().state, lu().text, lu().typedText])"
    $o = JO $r
    $ut = User-Text
    T 'KA-28 A completed alias-driven Vault send: the expansion and its authorized excerpts reach the provider' "$r posts=$(@(Posts).Count)" ($o[0] -eq 'vaultSearch' -and $o[1] -gt 0 -and $o[2] -eq 'complete' -and $o[3] -eq 'Search my vault for the budget @hello' -and $o[4] -eq 'vb' -and (Body-Has 'ZQVBUDGET') -and $ut.Contains('Search my vault for the budget @hello') -and -not ($ut -match '(^|\n)vb(\s|$)') -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$X await fresh(); await F('search-delay=400'); await typeMsg('vb'); const p0 = pend(); const ok = await setIns('vb', 'Search my vault for the garden @hello', true); await vwait(); await F(''); const b = refs().length; await enter(); return JSON.stringify([p0, ok, b, last().state, lu().text, lu().typedText])"
    $o = JO $r
    T 'KA-29 The alias changed while its Vault search ran (page told): searched again; only the new excerpts sent' "$r posts=$(@(Posts).Count) budget=$(Any-Body-Has 'ZQVBUDGET')" ($o[0] -eq $true -and $o[1] -eq $true -and $o[2] -gt 0 -and $o[3] -eq 'complete' -and $o[4] -eq 'Search my vault for the garden @hello' -and (Body-Has 'ZQVGARDEN') -and -not (Any-Body-Has 'ZQVBUDGET') -and @(Posts).Count -eq 1)
    Mock-Reset
    $r = J "$X await fresh(); await F('search-delay=400'); await typeMsg('vb'); const p0 = pend(); const ok = await setIns('vb', 'Search my vault for the budget @hello', false); await vwait(); await F(''); const b = refs().length; await enter(); await pause(800); const msgs = aiChat.conv.messages.map(m => String(m.errorMessage || '')).join(' | '); const out = [p0, ok, b, E('ai-input').value, msgs + ' | ' + st(), aiChat.conv.messages.filter(m => m.role === 'assistant' && m.state === 'complete').length]; await aiKeyRefresh(); return JSON.stringify(out)"
    $o = JO $r
    T 'KA-29b The alias changed while its Vault search ran (page not told): refused, no excerpt sent, the typed text returned' "$r posts=$(@(Posts).Count)" ($o[0] -eq $true -and $o[1] -eq $true -and $o[3] -eq 'vb' -and $o[4] -like '*Keyword Aliases changed*' -and $o[5] -eq 0 -and @(Posts).Count -eq 0 -and -not (Any-Body-Has 'ZQVGARDEN') -and -not (Any-Body-Has 'ZQVBUDGET'))

    # Codex review 2: quoted first words are literal; quoted keywords are refused.
    Mock-Reset
    $r = J "$Y const out = []; for (const raw of ['\u201ctldr\u201d x @hello', '\u2018tldr\u2019 x @hello', '\u00abtldr\u00bb x @hello', '\u201etldr\u201c x @hello', String.fromCharCode(96) + 'tldr x @hello', String.fromCharCode(39) + 'tldr x @hello']) { await fresh(); await typeMsg(raw); const e = eff(raw); await enter(); out.push([e, lu().text === raw, lu().typedText === undefined]); } return JSON.stringify(out)"
    T 'KA-30 Curly, angle, back and single quotation marks before the keyword: sent exactly as typed' "$r posts=$(@(Posts).Count) exp=$(Any-Body-Has 'ZQEXPAND')" ($r -eq (('[null,true,true],' * 6).TrimEnd(',') | ForEach-Object { "[$_]" }) -and @(Posts).Count -eq 6 -and -not (Any-Body-Has 'ZQEXPAND'))
    $r = J "$Y const tryK = async (k) => { const c = JSON.parse(JSON.stringify(ai.view.config)); c.aliases.items.push({ keyword: k, instruction: 'ZQQUOTED' }); const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); await aiKeyRefresh(); return !!(res.errors && res.errors.aliases); }; const out = []; for (const k of ['\u201ctldr\u201d', String.fromCharCode(34) + 'q', '\u2018q', '\u00abq']) out.push(await tryK(k)); const forged = { enabled: true, items: [{ keyword: '\u201ctldr\u201d', instruction: 'ZQQUOTED' }] }; out.push(akResolve('\u201ctldr\u201d x', forged)); out.push(akKeywordError('\u201ctldr\u201d').length > 0); out.push(JSON.stringify(ai.view.config.aliases.items.map(x => x.keyword))); return JSON.stringify(out)"
    $cfgText = [IO.File]::ReadAllText("$data\ai-config.json", $enc)
    T 'KA-30b A keyword that starts with a quotation mark cannot be saved, and a hand-made one never matches' "$r" ($r -eq '[true,true,true,true,null,true,"[\"tldr\",\"big\",\"vb\"]"]' -and -not $cfgText.Contains('ZQQUOTED'))

    # Regenerate after the alias was turned off or deleted: the stored expansion is sent again.
    Mock-Reset
    $r = J "$Y await fresh(); await typeMsg('tldr regen @hello'); await enter(); return JSON.stringify([last().state, lu().text])"
    $r2 = In-Settings "await setChk('ai-alias-on', false); return String(kaCfg().enabled)"
    Mock-Reset
    $r3 = J "$Y await panel(); acRegenerate(); await pause(500); await idle(); await pause(400); return JSON.stringify([lu().text, lu().typedText, last().state])"
    $p3 = @(Posts).Count; $b3 = (User-Has 'ZQEXPAND Summarize the following in three bullet points: @hello regen @hello')
    $r4 = In-Settings "await setChk('ai-alias-on', true); const i = kaCfg().items.findIndex(x => x.keyword === 'tldr'); await kaRm(i); return kaCfg().items.map(x => x.keyword).join(',')"
    Mock-Reset
    $r5 = J "$Y await panel(); acRegenerate(); await pause(500); await idle(); await pause(400); return JSON.stringify([lu().text, lu().typedText, last().state])"
    $want = '["ZQEXPAND Summarize the following in three bullet points: @hello regen @hello","tldr regen @hello","complete"]'
    T 'KA-31 Regenerate after the alias is turned off, then deleted: the stored expansion is sent each time' "$r | $r2 | $r3 p=$p3 | $r4 | $r5 p=$(@(Posts).Count)" ($r -match '^\["complete"' -and $r2 -eq 'false' -and $r3 -eq $want -and $p3 -eq 1 -and $b3 -and $r4 -eq 'big,vb' -and $r5 -eq $want -and @(Posts).Count -eq 1 -and (User-Has 'ZQEXPAND Summarize the following in three bullet points: @hello regen @hello'))

    # Memory consent given for this draft is asked for again when the aliases change.
    $r = J "$Y await fresh(); await typeMsg('vb memory'); const d = acCtx.draft; d.memoryOk = 'ZQOK'; await pause(300); const kept = d.memoryOk; const ok = await setIns('vb', 'Search my vault for the garden please @hello', true); await pause(500); const out = [kept, ok, acCtx.draft === d, d.memoryOk]; E('ai-input').value = ''; return JSON.stringify(out)"
    T 'KA-32 An alias change voids the memory consent this draft gave (it is asked for again)' $r ($r -eq '["ZQOK",true,true,""]')

    # Reset clears the aliases.
    $r = J "$Y const v = await invoke('cmd_ai_reset'); await aiKeyRefresh(); return JSON.stringify([v.config.aliases, ai.view.config.aliases])"
    $cfgText = $(if (Test-Path "$data\ai-config.json") { [IO.File]::ReadAllText("$data\ai-config.json", $enc) } else { '' })
    T 'KA-33 Reset removes every alias (switch off, list empty, none left in the file)' "$r" ($r -eq '[{"enabled":false,"items":[]},{"enabled":false,"items":[]}]' -and -not $cfgText.Contains('ZQBIG') -and -not $cfgText.Contains('Search my vault'))

    # ================= End =================
    $keyHits = @(Mock-Lines | Where-Object { $_ -match 'key=yes' })
    T 'No request carried the key in its body' "body=$($keyHits.Count)" ($keyHits.Count -eq 0)
    T 'doc.md on disk is unchanged (nothing saved)' '' ((Get-Content "$work\doc.md" -Raw) -match 'ZQPRIVATE salary table')
    Stop-App
} finally {
    try { Stop-App } catch {}
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_TEST_HOOKS -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_AI_EXPORT_PATH -ErrorAction SilentlyContinue
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
