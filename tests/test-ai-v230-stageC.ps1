param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.3.0 Stage C, end to end through the real window: the two Stage B balance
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
$work = "$sp\work-aiC"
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

$Evidence = $env:NMD_STAGEC_EVIDENCE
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

    # ================= B: Stage B carry-overs (balances) =================
    $A = 'https://127.0.0.1:1/a/v1'
    $Bu = 'https://127.0.0.1:1/b/v1'
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', 'compatible'); await setVal('ai-baseurl', '$A'); await setVal('ai-model-manual', 'zq-model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.provider, c.profiles.compatible.baseUrl, c.profiles.compatible.model].join('|')"
    T 'B00 Setup: an OpenAI-compatible profile at endpoint A (no request is made)' $r ($r -eq "compatible|$A|zq-model")
    $r = In-Settings "$C const i = await typeBal('5'); i.dispatchEvent(new Event('change')); await pause(900); const b = await bal(); return JSON.stringify([errTxt(), b.configured, b.baseline])"
    T 'B01 $5 entered for endpoint A' "$r ledger A=$(Bal '/a/v1')" ($r -eq '["",true,5000000]' -and (Bal '/a/v1') -match '^5000000/')
    # B02 The endpoint changes (as from another window) while the field is being edited.
    $r = In-Settings "$C const i = await typeBal('7'); await cfgWith(c => { c.profiles.compatible.baseUrl = '$Bu'; }); await pause(300); i.dispatchEvent(new Event('change')); await pause(1200); const b = await bal(); return JSON.stringify([errTxt(), i.value, b.configured, !!ai.balanceDirty])"
    $la = Bal '/a/v1'; $lb = Bal '/b/v1'
    T 'B02 Stale A to B: the save is refused with an explanation; the field shows B (empty); nothing resubmitted' $r ($r -match ('^\["[^"]*' + $STALEB) -and $r -match ',"",false,false\]$')
    T 'B02 Both ledger entries: A still $5 (not $7), B has no balance' "A=$la B=$lb" ($la -match '^5000000/' -and (NoBal $lb))
    # B03 The key changes while editing (endpoint B).
    $r = In-Settings "$C const i = await typeBal('8'); await invoke('cmd_ai_key_set', { profile: 'compatible', key: 'sk-zq-synthetic-keyB1-000000' }); await pause(300); i.dispatchEvent(new Event('change')); await pause(1200); const b = await bal(); return JSON.stringify([errTxt().includes('$STALEB'), i.value, b.configured])"
    $la = Bal '/a/v1'; $lb = Bal '/b/v1'
    T 'B03 Key changed while editing: refused as stale; A unchanged, B still without a balance' "$r A=$la B=$lb" ($r -eq '[true,"",false]' -and $la -match '^5000000/' -and (NoBal $lb))
    # B04 Unchanged account: saved for B only.
    $r = In-Settings "$C const i = await typeBal('4'); i.dispatchEvent(new Event('change')); await pause(1000); const b = await bal(); return JSON.stringify([errTxt(), b.baseline])"
    $la = Bal '/a/v1'; $lb = Bal '/b/v1'
    T 'B04 Unchanged endpoint and key: $4 saved for B; A still $5' "$r A=$la B=$lb" ($r -eq '["",4000000]' -and $la -match '^5000000/' -and $lb -match '^4000000/')
    # B05 Model-only change while editing: still the same account, so it saves.
    $r = In-Settings "$C const i = await typeBal('6'); await cfgWith(c => { c.profiles.compatible.model = 'zq-model-2'; }); await pause(300); i.dispatchEvent(new Event('change')); await pause(1000); const b = await bal(); return JSON.stringify([errTxt(), b.baseline, b.configured])"
    $lb = Bal '/b/v1'
    T 'B05 Model-only change while editing: saved for the same account ($6); the balance stays configured' "$r B=$lb" ($r -eq '["",6000000,true]' -and $lb -match '^6000000/')
    # B06 Enter, then the change event of the blur: one save.
    $g0 = Gen '/b/v1'
    $r = In-Settings "$C const i = await typeBal('9'); i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); i.dispatchEvent(new Event('change')); await pause(1200); i.dispatchEvent(new Event('change')); await pause(600); const b = await bal(); return JSON.stringify([errTxt(), b.baseline])"
    $g1 = Gen '/b/v1'
    T 'B06 Enter then blur: saved once (ledger generation +1, not +2)' "$r gen $g0 -> $g1" ($r -eq '["",9000000]' -and $g1 -eq $g0 + 1)
    # B07 A delayed save response after another provider is chosen: the save stays with the account
    # it was made for; the newer provider's form is not touched.
    $r = In-Settings "$C const i = await typeBal('3'); const p = aiBalanceSave(); const keep = ai.view.config.provider; ai.view.config.provider = 'openai'; i.value = 'SENTINEL'; await p; await pause(400); const v = i.value; const e = errTxt(); ai.view.config.provider = keep; ai.balanceDirty = false; await aiUsageLoad(); return JSON.stringify([v, e])"
    $lb = Bal '/b/v1'; $lo = Bal '^openai$'
    T 'B07 Delayed save across a provider switch: saved for B ($3) only; OpenAI untouched; the newer form not overwritten' "$r B=$lb openai=$lo" ($r -eq '["SENTINEL",""]' -and $lb -match '^3000000/' -and (NoBal $lo))
    # B08 Key replaced while the ledger can't be written, then a restart.
    Set-ItemProperty $ledger IsReadOnly $true
    $r = In-Settings "$C E('ai-key').value = 'sk-zq-synthetic-keyB2-000000'; await click('ai-key-save'); await pause(600); await aiUsageLoad(); const b = await bal(); return JSON.stringify([(ai.view.keys || {}).compatible, b.configured, b.text, E('ai-settings-status').textContent + ' | ' + E('ai-usage-warn').textContent])"
    T 'B08 Key replaced with the usage file unwritable: the key is saved; the old balance no longer applies' $r ($r -match '^\["saved",false,"Not configured",')
    Stop-App
    Set-ItemProperty $ledger IsReadOnly $false
    $lbRaw = Bal '/b/v1'
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$P $C const b = await bal(); return JSON.stringify([b.configured, b.text, !!b.reenter])"
    T 'B08 After a restart (ledger reopened): the previous key''s $3 does not reappear' "$r ledger B=$lbRaw" ($r -match '^\[false,"Not configured",')
    # B09 Removal.
    $r = In-Settings "$C const i = await typeBal('2'); i.dispatchEvent(new Event('change')); await pause(1000); const a = (await bal()).baseline; await invoke('cmd_ai_key_clear', { profile: 'compatible' }); await pause(300); await aiUsageLoad(); const b = await bal(); return JSON.stringify([a, b.configured, b.text])"
    T 'B09 Key removed: the balance entered with it no longer applies' $r ($r -eq '[2000000,false,"Not configured"]')
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$P $C const b = await bal(); return JSON.stringify([b.configured, b.text])"
    T 'B09 After a restart: still not configured' $r ($r -eq '[false,"Not configured"]')
    $lt = Ledger-Text
    T 'B10 The usage file holds no key or key text' "len=$($lt.Length)" ($lt.Length -gt 0 -and -not $lt.Contains('sk-zq') -and -not $lt.Contains($SENT))

    # ================= Setup for the rest =================
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    $r2 = In-Settings "await setChk('ai-web', true); await setChk('ai-write', true); await setChk('ai-approval', true); return JSON.stringify([ai.view.config.webSearch, ai.view.config.writeEnabled])"
    T 'Setup: OpenAI gpt-5-mini (fake provider), web search allowed, edits allowed' "$r $r2" ($r -eq 'true|openai|gpt-5-mini|true' -and $r2 -eq '[true,true]')
    $layout0 = J "return layoutMode"

    # ================= C: Current document and selected text only (REF-17/18) =================
    $r = J "$PC await panel(); const o = [...E('ai-ctx-menu').querySelectorAll('[role^=menuitem]')]; return o.filter(x => !x.hidden).map(x => x.dataset.mode).join('|') + (o.some(x => x.dataset.mode === 'mixed' || x.dataset.mode === 'vaultSearch') ? ' (mixed/vaultSearch shown)' : '')"
    # v2.4.0 Stage 1: Automatic (CTX-01) comes first; the v2.3.0 choices follow unchanged. The
    # combined choice (Current document + Vault files, Codex re-review 5) is not offered in the list:
    # it is reached by adding a Vault file to Current document, so its option stays hidden.
    # v2.4.0 Stage 2 (CTX-02/04): one paperclip menu; Vault search is conversational, not a mode.
    T 'C01 Context choices are exactly Automatic, Selected text, Current document, Open tabs, Vault files, No context' $r ($r -eq 'auto|selection|document|tabs|vaultFiles|none')
    $r = J "$PC await panel(); setLayoutMode('edit-only'); await pause(400); await setMode('document'); await unselEd(); const a = E('ai-ctx-selonly-row').hidden; await selEd('salary table and home address'); const b = E('ai-ctx-selonly-row').hidden; return JSON.stringify([a, b, E('ai-ctx-selonly-row').textContent.trim()])"
    T 'C02 "Include selected text only" appears under Current document only while there is a selection' $r ($r -eq '[true,false,"Include selected text only"]')
    $r = J "$PC await toInput(); await acCtxPrepare(); acCtx.open = true; acCtxRender(); await pause(200); const s = acCtx.comp && acCtx.comp.sources[0]; const m = document.querySelector('mark.ai-ctx-sel'); return JSON.stringify([acCtx.sel && acCtx.sel.text, s && s.selection, s && s.selLines, m ? m.textContent : null])"
    T 'C03 Focus moved to the chat box: the selection is kept and marked in the preview of what is sent (line 3)' $r ($r -eq '["salary table and home address","marked","line 3","salary table and home address"]')
    Mock-Reset
    # v2.4.2 (NMD-241-09): New Chat forgets the remembered selection, so the same range given back
    # by the editor is not a new selection; a fresh selection (after a caret, as a click makes) is.
    $r = J "$PC await newChat(); await webOff(); await setMode('document'); await unselEd(); await selEd('salary table and home address'); await toInput(); const m = await ask('Explain the marked part @hello', false); return m.state"
    $b = Last-Body
    T 'C04 Current document with a selection: the whole document is sent once, the selection marked in it (not duplicated)' "$r sel=$(Count $b.Raw 'salary table and home address') start=$(Count $b.Raw '<<<SELECTION START') end=$(Count $b.Raw '<<<SELECTION END') tail=$($b.Raw.Contains('ZQDOCB'))" ($r -eq 'complete' -and (Count $b.Raw 'salary table and home address') -eq 1 -and (Count $b.Raw '<<<SELECTION START') -eq 1 -and (Count $b.Raw '<<<SELECTION END') -eq 1 -and $b.Raw.Contains('ZQDOCB'))
    Mock-Reset
    $r = J "$PC await newChat(); await setMode('document'); await unselEd(); await selEd('salary table and home address'); await toInput(); await selOnly(true); const m = await ask('What does this say? @hello', false); return JSON.stringify([m.state, acCtx.last.scope.mode, acCtx.last.items.length, acCtx.last.items[0].part])"
    $b = Last-Body
    Keep-Body 'C05-selection-only-openai'
    T 'C05 Selected text only: just the selection is sent; nothing else of the document' "$r sel=$($b.Raw.Contains('salary table and home address')) private=$($b.Raw.Contains('ZQPRIVATE')) twice=$($b.Raw.Contains('ZQTWICE')) tail=$($b.Raw.Contains('ZQDOCB')) marker=$($b.Raw.Contains('SELECTION START'))" ($r -eq '["complete","selection",1,"selection"]' -and $b.Raw.Contains('salary table and home address') -and -not $b.Raw.Contains('ZQPRIVATE') -and -not $b.Raw.Contains('ZQTWICE') -and -not $b.Raw.Contains('ZQDOCB') -and -not $b.Raw.Contains('SELECTION START'))
    Mock-Reset
    # v2.4.0 Stage 1: a context chosen in the picker lasts for one message (CTX-05/06), so it is
    # chosen again for this one; what is checked (never widened, held with the reason) is unchanged.
    $r = J "$PC await setMode('document'); await selOnly(true); await unselEd(); await toInput(); const n = aiChat.conv.messages.length; await send('Again @hello'); await pause(800); return JSON.stringify([aiChat.conv.messages.length - n, E('ai-status').textContent, E('ai-ctx-selonly').checked, acCtx.mode, E('ai-input').value])"
    T 'C06 The selection goes: nothing is sent, the reason is shown; selected text only stays chosen (never widened)' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"Select text in the document, or turn off Include selected text only\.",true,"document","Again @hello"\]$' -and @(Posts).Count -eq 0)
    $r = J "$PC E('ai-input').value = ''; await selEd('salary table and home address'); const ok1 = !acCtxItems().blocked; const v0 = editor.value; editor.value = v0 + ' '; editor.dispatchEvent(new Event('input')); await pause(400); const r2 = acCtxItems(); editor.value = v0; editor.dispatchEvent(new Event('input')); await pause(400); return JSON.stringify([ok1, !!r2.blocked, r2.items.length])"
    T 'C07 The document changes after the selection: the old capture is dropped (nothing would be sent)' $r ($r -eq '[true,true,0]')
    $r = J "$PC await selEd('salary table and home address'); const a = getActive().id; openNewTab(); await pause(500); const r1 = acCtxItems(); const nid = getActive().id; await closeTab(nid); await pause(500); setActiveTab(a); await pause(400); return JSON.stringify([r1.items.length, !!r1.blocked, r1.scope.doc === nid, getActive().id === a])"
    T 'C08 Another tab active: the selection of the first document is not used for it' $r ($r -eq '[0,true,true,true]')
    $null = J "$PC await selOnly(false); return 1"
    # C09 Preview: a selection that occurs once is placed exactly; one that occurs twice can't be.
    $r = J "$PC setLayoutMode('preview-only'); await pause(700); const pick = async (t, nth) => { const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); let n, k = 0; while ((n = w.nextNode())) { let i = -1; while ((i = n.data.indexOf(t, i + 1)) >= 0) { if (k++ === nth) { preview.focus(); const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + t.length); const s = getSelection(); s.removeAllRanges(); s.addRange(r); await pause(700); return true; } } } return false; }; const f1 = await pick('home address', 0); const it1 = acCtxItems().items[0]; const a = [acCtx.sel && acCtx.sel.text, !!acCtx.sel && acCtx.sel.start >= 0, JSON.stringify((it1 && it1.sel) || null)]; const f2 = await pick('ZQTWICE', 1); const it = acCtxItems(); await toInput(); await acCtxPrepare(); const s = acCtx.comp.sources[0]; return JSON.stringify([f1, f2, ...a, acCtx.sel && acCtx.sel.text, acCtx.sel && acCtx.sel.start, !!(it.items[0] && it.items[0].sel), it.note || '', s.selection || ''])"
    $o = $r | ConvertFrom-Json
    T 'C09 Preview mode: a unique selection is placed exactly (document offsets)' $r ($o[0] -eq $true -and $o[2] -eq 'home address' -and $o[3] -eq $true -and $o[4] -match '^\[\d+,\d+\]$')
    T 'C09 Preview mode: a selection that occurs twice is not marked, and the preview says why' $r ($o[1] -eq $true -and $o[5] -eq 'ZQTWICE' -and $o[6] -eq -1 -and $o[7] -eq $false -and $o[8] -match 'placed exactly' -and $o[9] -eq '')
    # v2.4.2 (NMD-241-06): a unique Preview selection stays visible (a passive highlight) while the
    # assistant's input has focus, and is cleared when the selection is cleared.
    $r = J "$PC setLayoutMode('preview-only'); await pause(700); const w = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT); let n; while ((n = w.nextNode()) && !n.data.includes('home address')); const i = n.data.indexOf('home address'); preview.focus(); const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + 12); getSelection().removeAllRanges(); getSelection().addRange(r); await pause(700); await toInput(); await pause(200); const h = CSS.highlights.get('nmd-held'); const a = [!!h, h ? [...h][0].toString() : '', document.activeElement === E('ai-input')]; acCtxClearSel(); await pause(100); return JSON.stringify([...a, CSS.highlights.has('nmd-held')])"
    T 'C09b Preview mode: the selection held for the assistant stays highlighted while you type; cleared with it' $r ($r -eq '[true,"home address",true,false]')
    $r = J "$PC setLayoutMode('split-ep'); await pause(700); const i = await selEd('ZQDOCB tail'); const it = acCtxItems().items[0]; await toInput(); await acCtxPrepare(); const s = acCtx.comp.sources[0]; return JSON.stringify([JSON.stringify(it.sel) === JSON.stringify([i, i + 11]), s.selection, s.selLines])"
    T 'C10 Split mode: an editor selection maps to its exact position (line 7)' $r ($r -eq '[true,"marked","line 7"]')
    $r = J "$PC setLayoutMode('$layout0'); await pause(500); acCtxSetMode('selection'); await pause(300); const a = [acCtx.mode, acCtx.selOnly, acCtxPickKey(), acCtxScopeMode()]; await selOnly(false); await setMode('none'); openSettings(); showSettingsTab('ai'); await pause(300); const o = [...E('ai-context').options].map(x => x.value + '=' + x.text).join('|'); closeSettings(); await pause(200); return JSON.stringify([...a, o])"
    # v2.4.0 Stage 1 (MIG-01): Settings offers only defaults that convey no wider standing grant.
    T 'C11 A legacy Selection choice becomes Current document with selected text only (never wider); Settings names it so' $r ($r -eq '["document",true,"selection","selection","auto=Automatic (from what you ask)|none=None|selection=Selected text only"]')
    $r = J "$PC const d = getActive(); const it = acCtxEditorItem(d, 'document', d.content); const r1 = await invoke('cmd_ai_context_prepare', { items: [it], scope: { mode: 'selection', doc: d.id } }).then(() => 'ok', e => String(e)); const r2 = await invoke('cmd_ai_context_prepare', { items: [it], scope: { mode: 'none', doc: '' } }).then(() => 'ok', e => String(e)); const r3 = await invoke('cmd_ai_context_prepare', { items: [it], scope: { mode: 'document', doc: d.id } }).then(() => 'ok', e => String(e)); return JSON.stringify([r1, r2, r3])"
    T 'C12 The backend checks the preview request too: a whole document under selected text only or None is refused' $r ($r -match '^\["[^"]+","[^"]+","ok"\]$' -and $r -notmatch '^\["ok')

    # ================= W: session Web preference and the matrix (REF-09/19) =================
    $r = J "$PC await panel(); await setMode('none'); return ws()"
    T 'W01 After a restart Web starts off' $r ($r -eq 'false,false,false,false')
    Mock-Reset
    $r = J "$PC await newChat(); wb().click(); await pause(150); const a = ws(); await ask('First search @web', false); const b = ws(); await ask('Second search @web', false); return JSON.stringify([a, b, ws(), last().state])"
    $n = @(Get-ChildItem "$work\bodies" -File).Count
    $b = Last-Body
    T 'W02 Web stays on after sending and after the reply; the next message is a web search too' "$r posts=$n tools=$($b.O.tools[0].type)" ($r -eq '["true,true,false,true","true,true,false,true","true,true,false,true","complete"]' -and $n -eq 2 -and $b.O.tools[0].type -eq 'web_search')
    Mock-Reset
    $r = J "$PC await setMode('tabs'); const a = ws(); const t = wb().title; const d = E('ai-web-desc').textContent; await ask('Compare my tabs @hello', false); const b = ws(); await setMode('none'); return JSON.stringify([a, /context/.test(t) && t.length < 90, /context selection/.test(d), b, ws()])"
    $b = Last-Body
    # v2.4.0 Stage 1: Open tabs is chosen for one message (CTX-05/06); once it is sent the picker
    # returns to Automatic, which restores Web as None did.
    T 'W03 Open tabs pause Web without clearing it (context reason); that message has no search; Web is restored after it' "$r tools=$($null -ne $b.O.tools)" ($r -eq '["true,false,true,false",true,true,"true,true,false,true","true,true,false,true"]' -and $null -eq $b.O.tools)
    $r = J "$PC await setMode('vaultFiles'); const a = ws(); await setMode('document'); const c = ws(); await setMode('none'); return JSON.stringify([a, c, ws()])"
    T 'W04 Chosen Vault files pause it too; Current document and None allow it' $r ($r -eq '["true,false,true,false","true,true,false,true","true,true,false,true"]')
    Mock-Reset
    $r = J "$PC await setMode('document'); await unselEd(); E('ai-edit-intent').click(); await pause(150); const a = [ws(), aeState.intent]; await send('Fix the title @hello'); await idle(); await pause(400); const u = lastUser(); return JSON.stringify([...a, !!u.editIntent, !!u.webSearch, aeState.intent, ws()])"
    $b = Last-Body
    T 'W05 Edit on pauses Web for that message (the preference is kept); the message is an edit request without search; then Web applies again' "$r tools=$($null -ne $b.O.tools)" ($r -eq '["true,false,true,false",true,true,false,false,"true,true,false,true"]' -and $null -eq $b.O.tools)
    $r = J "$PC await webOff(); E('ai-edit-intent').click(); await pause(100); const a = aeState.intent; wb().click(); await pause(150); return JSON.stringify([a, aeState.intent, ws(), E('ai-edit-intent').getAttribute('aria-pressed')])"
    T 'W06 Turning Web on while Edit is on turns Edit off visibly (never both)' $r ($r -eq '[true,false,"true,true,false,true","false"]')
    $r = J "$PC await setMode('none'); await send('Slow one @hang'); await pause(1200); E('ai-stop').click(); await idle(); await pause(300); const a = ws(); await ask('Broken @e500', false); const b = [ws(), last().state]; E('tb-ai').click(); await pause(300); E('tb-ai').click(); await pause(300); const c = ws(); await newChat(); const d = ws(); return JSON.stringify([a, ...b, c, d])"
    T 'W07 Web stays requested after Stop, after a failed request, after collapsing the panel and in a new chat' $r ($r -eq '["true,true,false,true","true,true,false,true","error","true,true,false,true","true,true,false,true"]')
    $r = J "$PC openSettings(); showSettingsTab('ai'); await pause(400); await setVal('ai-model-manual', 'gpt-5-nano'); E('ai-model-use').click(); await pause(700); closeSettings(); await pause(300); await panel(); const a = [ws(), wb().getAttribute('aria-disabled'), wb().title]; openSettings(); showSettingsTab('ai'); await pause(400); await setVal('ai-model-manual', 'gpt-5-mini'); E('ai-model-use').click(); await pause(700); closeSettings(); await pause(300); const b = ws(); await setMode('tabs'); const ctxTip = wb().title; await setMode('none'); return JSON.stringify([...a, ctxTip !== a[2] && /context/i.test(ctxTip), b])"
    $o = $r | ConvertFrom-Json
    T 'W08 A model without search: Web kept as requested but unavailable (provider reason, distinct from the context reason); restored with a supported model' $r ($o[0] -match '^true,false,' -and $o[0] -match ',false$' -and $o[2] -match 'provider|model' -and $o[3] -eq $true -and $o[4] -eq 'true,true,false,true')
    # W09 The trusted boundary: direct IPC calls with inconsistent context.
    Mock-Reset
    $IPC = "const st = (a) => { const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; return invoke('cmd_ai_chat_start', Object.assign({ conversationId: 'zq-ipc', turns: [{ role: 'user', text: 'IPC probe @hello', web: false }], context: null, editIntent: false, webSearch: false, onEvent: ch }, a)).then(() => 'ok', (e) => String(e)); }; const d = getActive(); const it = acCtxEditorItem(d, 'document', d.content); const sl = acCtxEditorItem(d, 'selection', 'salary table');"
    $r = J "$PC $IPC const out = {}; out.noScope = await st({}); out.unknown = await st({ scope: { mode: 'everything', doc: '' } }); out.noneItems = await st({ scope: { mode: 'none', doc: '' }, context: [it] }); out.webTabs = await st({ scope: { mode: 'tabs', doc: '' }, context: [it], webSearch: true }); out.webVault = await st({ scope: { mode: 'vaultSearch', doc: '' }, webSearch: true }); out.docWrong = await st({ scope: { mode: 'document', doc: 'zz-other' }, context: [it] }); out.docTwo = await st({ scope: { mode: 'document', doc: d.id }, context: [it, it] }); out.selDoc = await st({ scope: { mode: 'selection', doc: d.id }, context: [it] }); out.selNone = await st({ scope: { mode: 'selection', doc: d.id } }); out.selWeb = await st({ scope: { mode: 'selection', doc: d.id }, context: [sl, sl], webSearch: true }); return JSON.stringify(out)"
    $o = $r | ConvertFrom-Json
    $posts = @(Posts).Count
    T 'W09 Direct IPC: no scope or an unknown one is refused' $r ($o.noScope -match 'Choose a context' -and $o.unknown -match 'Choose a context')
    T 'W09 Direct IPC: None with items, a document not authorised, two documents, a whole document as selection, two selections: all refused' $r ($o.noneItems -ne 'ok' -and $o.docWrong -ne 'ok' -and $o.docTwo -ne 'ok' -and $o.selDoc -ne 'ok' -and $o.selWeb -ne 'ok')
    T 'W09 Direct IPC: web with Open tabs or Vault search refused (context reason); selection-only without a selection refused; nothing was sent' "posts=$posts" ($o.webTabs -eq $WEBCTX -and $o.webVault -eq $WEBCTX -and $o.selNone -match 'Select text' -and $posts -eq 0)
    $r = J "$PC $IPC const ok = await st({ scope: { mode: 'none', doc: '' } }); await pause(1500); return ok"
    T 'W09 Control: a consistent direct call (None, no items) is accepted' "$r posts=$(@(Posts).Count)" ($r -eq 'ok' -and @(Posts).Count -eq 1)
    # W10 Rapid switching while sending: what was decided must still hold, or nothing is sent.
    Mock-Reset
    $r = J "$PC await setMode('none'); await newChat(); const i = E('ai-input'); i.value = 'Rapid one @web'; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); acCtxSetMode('tabs'); await pause(1500); const a = [aiChat.conv.messages.length, E('ai-status').textContent]; await setMode('tabs'); i.value = 'Rapid two @hello'; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); acCtxSetMode('none'); await pause(1500); const b = [aiChat.conv.messages.length, E('ai-status').textContent]; i.value = ''; await setMode('none'); return JSON.stringify([...a, ...b])"
    T 'W10 Rapid context switches during Send: the message is held with an explanation; nothing inconsistent is sent' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,"Web search availability changed[^"]*",0,"Web search availability changed' -and @(Posts).Count -eq 0)

    # ================= P: what a web search request carries (REF-20) =================
    Mock-Reset
    Reply 'The capital of Iceland is Reykjavik.'
    $r = J "$PC await setMode('none'); await newChat(); await webOff(); await ask('What is the capital of Iceland? @r', false); wb().click(); await pause(100); const m = await ask('What will the weather be there tomorrow? @web', false); return JSON.stringify([m.state, lastUser().webHistory, tagOf()])"
    $b = Last-Body
    Keep-Body 'P01-reykjavik-openai'
    $users = @($b.O.input | Where-Object { $_.role -eq 'user' })
    T 'P01 OpenAI follow-up: the earlier question and its Reykjavik answer go with the search; the earlier-turns note is in the instructions; no continuation id' "$r input=$(@($b.O.input).Count) reyk=$($b.Raw.Contains('Reykjavik')) note=$("$($b.O.instructions)".Contains($EARLY)) tool=$($b.O.tools[0].type) prev=$($b.O.previous_response_id) store=$($b.O.store)" ($r -eq '["complete",2,"Web search requested: sent with 2 earlier messages"]' -and @($b.O.input).Count -eq 3 -and $users.Count -eq 2 -and $b.Raw.Contains('Reykjavik') -and $b.Raw.Contains('capital of Iceland') -and "$($b.O.instructions)".Contains($EARLY) -and $b.O.tools[0].type -eq 'web_search' -and $null -eq $b.O.previous_response_id)
    Mock-Reset
    $r = J "$PC const btn = [...E('ai-log').querySelectorAll('[data-act=regenerate]')].pop(); btn.click(); await pause(200); await idle(); await pause(400); return JSON.stringify([last().state, !!lastUser().webSearch])"
    $b = Last-Body
    Keep-Body 'P02-regenerate-openai'
    T 'P02 Regenerate asks the same way: web search with the same eligible history' "$r reyk=$($b.Raw.Contains('Reykjavik')) tool=$($b.O.tools[0].type)" ($r -eq '["complete",true]' -and $b.Raw.Contains('Reykjavik') -and $b.O.tools[0].type -eq 'web_search')
    Mock-Reset
    $r = J "$PC await webOff(); await setMode('tabs'); await ask('ZQSENT-TABS compare my tabs @hello', false); await setMode('none'); wb().click(); await pause(100); const m = await ask('And the weather in Oslo? @web', false); return JSON.stringify([m.state, lastUser().webHistory, tagOf()])"
    $b = Last-Body
    Keep-Body 'P03-restricted-history-openai'
    T 'P03 A turn that used Open tabs (and everything before it) is left out; only the question goes' "$r input=$(@($b.O.input).Count) tabs=$($b.Raw.Contains('ZQSENT-TABS')) doc=$($b.Raw.Contains('ZQPRIVATE')) reyk=$($b.Raw.Contains('Reykjavik')) note=$("$($b.O.instructions)".Contains($EARLY))" ($r -eq '["complete",0,"Web search requested: sent with this message only"]' -and @($b.O.input).Count -eq 1 -and -not $b.Raw.Contains('ZQSENT-TABS') -and -not $b.Raw.Contains('ZQPRIVATE') -and -not $b.Raw.Contains('Reykjavik') -and $b.Raw.Contains('weather in Oslo') -and -not "$($b.O.instructions)".Contains($EARLY))
    Mock-Reset
    $r = J "$PC const now = Date.now(); const id = 'zq-legacy-' + now; await invoke('cmd_ai_history_put', { conversation: { id, title: 'Legacy', created: now, updated: now, provider: 'openai', model: 'gpt-5-mini', messages: [{ id: 'l1', role: 'user', text: 'ZQLEGACY what is the capital of Norway?', at: now, state: 'complete' }, { id: 'l2', role: 'assistant', text: 'Oslo ZQLEGACYREPLY', at: now, state: 'complete' }] } }); await acOpenConversation(id); await pause(500); await setMode('none'); const m = await ask('Weather there? @web', false); return JSON.stringify([m.state, lastUser().webHistory, aiChat.conv.id === id])"
    $b = Last-Body
    Keep-Body 'P04-legacy-history-openai'
    T 'P04 History from before this version (no provenance) is never replayed into a web search' "$r legacy=$($b.Raw.Contains('ZQLEGACY'))" ($r -eq '["complete",0,true]' -and -not $b.Raw.Contains('ZQLEGACY') -and $b.Raw.Contains('Weather there?'))
    Mock-Reset
    Reply 'The capital of Iceland is Reykjavik.'
    $r = J "$PC await newChat(); await webOff(); await ask('ZQOK what is the capital of Iceland? @r', false); aiChat.conv.messages[0].text = 'ZQFORGED ' + aiChat.conv.messages[0].text; wb().click(); await pause(100); const m = await ask('Weather there? @web', false); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'P05 A saved turn whose text no longer matches its provenance (forged or altered) is left out' "$r forged=$($b.Raw.Contains('ZQFORGED')) reyk=$($b.Raw.Contains('Reykjavik'))" ($r -eq '["complete",0]' -and -not $b.Raw.Contains('ZQFORGED') -and -not $b.Raw.Contains('Reykjavik'))
    Mock-Reset
    $r = J "$PC await newChat(); await webOff(); await setMode('document'); await unselEd(); await toInput(); await ask('Summarise ZQDOCTURN @hello', false); wb().click(); await pause(100); await setMode('document'); await unselEd(); await toInput(); const m = await ask('Find news about this @web', false); return JSON.stringify([m.state, lastUser().webHistory, tagOf()])"
    $b = Last-Body
    Keep-Body 'P06-current-document-openai'
    T 'P06 Current document: earlier turns about the same document go with the search, and the document is attached' "$r earlier=$($b.Raw.Contains('ZQDOCTURN')) doc=$($b.Raw.Contains('ZQDOCB'))" ($r -eq '["complete",2,"Web search requested: sent with the current document and 2 earlier messages"]' -and $b.Raw.Contains('ZQDOCTURN') -and $b.Raw.Contains('ZQDOCB'))
    Mock-Reset
    # P06-P09, v2.4.0 Stage 1: each message chooses its context (a choice lasts for one message).
    $r = J "$PC await setMode('document'); await selEd('salary table and home address'); await toInput(); await selOnly(true); const m = await ask('Search for this @web', false); return JSON.stringify([m.state, lastUser().webHistory, tagOf(), acCtx.last.scope.mode])"
    $b = Last-Body
    Keep-Body 'P07-selection-only-openai'
    T 'P07 Selected text only: earlier full-document turns are left out; only the selection goes' "$r earlier=$($b.Raw.Contains('ZQDOCTURN')) tail=$($b.Raw.Contains('ZQDOCB')) private=$($b.Raw.Contains('ZQPRIVATE')) sel=$($b.Raw.Contains('salary table and home address'))" ($r -eq '["complete",0,"Web search requested: sent with the selected text","selection"]' -and -not $b.Raw.Contains('ZQDOCTURN') -and -not $b.Raw.Contains('ZQDOCB') -and -not $b.Raw.Contains('ZQPRIVATE') -and $b.Raw.Contains('salary table and home address'))
    Mock-Reset
    $r = J "$PC await setMode('document'); await selEd('ZQDOCB tail'); await toInput(); await selOnly(true); const m = await ask('And this one? @web', false); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'P08 A different selection: the earlier selection turn is left out' "$r old=$($b.Raw.Contains('salary table')) new=$($b.Raw.Contains('ZQDOCB tail'))" ($r -eq '["complete",0]' -and -not $b.Raw.Contains('salary table') -and $b.Raw.Contains('ZQDOCB tail'))
    Mock-Reset
    $r = J "$PC await selOnly(false); await webOff(); await newChat(); await setMode('document'); await unselEd(); await toInput(); await ask('ZQDOCA question about doc @hello', false); const a = getActive().id; openNewTab(); await pause(500); editor.value = 'ZQOTHERDOC body'; editor.dispatchEvent(new Event('input')); await pause(300); await setMode('document'); await toInput(); await acCtxPrepare(); wb().click(); await pause(100); const m = await ask('Search about this other one @web', false); const nid = getActive().id; getActive().dirty = false; await closeTab(nid); await pause(500); setActiveTab(a); await pause(300); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    T 'P09 Another document: turns about the first document are left out' "$r docA=$($b.Raw.Contains('ZQDOCA')) other=$($b.Raw.Contains('ZQOTHERDOC'))" ($r -eq '["complete",0]' -and -not $b.Raw.Contains('ZQDOCA') -and $b.Raw.Contains('ZQOTHERDOC'))
    # P10 Anthropic: the same follow-up.
    Mock-Reset
    $r = Setup-Ai 'anthropic' 'claude-haiku-4-5'
    Reply 'The capital of Iceland is Reykjavik.'
    $r2 = J "$PC await panel(); await setMode('none'); await newChat(); await webOff(); await ask('What is the capital of Iceland? @r', false); wb().click(); await pause(100); const m = await ask('What will the weather be there tomorrow? @web', false); return JSON.stringify([m.state, lastUser().webHistory, tagOf()])"
    $b = Last-Body
    Keep-Body 'P10-reykjavik-anthropic'
    T 'P10 Anthropic follow-up: earlier question and Reykjavik answer go with the web_search tool; the note is in the system text' "$r $r2 msgs=$(@($b.O.messages).Count) reyk=$($b.Raw.Contains('Reykjavik')) tool=$($b.O.tools[0].type) note=$($b.Raw.Contains($EARLY))" ($r -eq 'true|anthropic|claude-haiku-4-5|true' -and $r2 -eq '["complete",2,"Web search requested: sent with 2 earlier messages"]' -and @($b.O.messages).Count -eq 3 -and $b.Raw.Contains('Reykjavik') -and "$($b.O.tools[0].type)" -match '^web_search_' -and ($b.O.system | ConvertTo-Json -Depth 6 -Compress).Contains($EARLY))
    Mock-Reset
    $r = J "$PC await webOff(); await setMode('tabs'); await ask('ZQSENT-TABS2 compare @hello', false); await setMode('none'); wb().click(); await pause(100); const m = await ask('Weather in Oslo? @web', false); return JSON.stringify([m.state, lastUser().webHistory])"
    $b = Last-Body
    Keep-Body 'P11-restricted-history-anthropic'
    T 'P11 Anthropic: a restricted turn and everything before it are left out' "$r msgs=$(@($b.O.messages).Count) tabs=$($b.Raw.Contains('ZQSENT-TABS2')) reyk=$($b.Raw.Contains('Reykjavik'))" ($r -eq '["complete",0]' -and @($b.O.messages).Count -eq 1 -and -not $b.Raw.Contains('ZQSENT-TABS2') -and -not $b.Raw.Contains('Reykjavik'))

    # ================= D: disclosure (REF-10) =================
    $r = J "$PC const on = E('ai-web-desc').textContent; await webOff(); const off = E('ai-web-desc').textContent; const tip = wb().title; wb().click(); await pause(100); return JSON.stringify([on, off, document.body.innerText.includes('sent alone'), document.body.innerHTML.includes('sent alone'), !!E('ai-web-note'), tip.length < 90])"
    $o = $r | ConvertFrom-Json
    $help = Get-Content "$PSScriptRoot\..\ui\help.html" -Raw -Encoding UTF8
    # Corrective 016: the tooltip is short; the accessible description keeps the full explanation.
    T 'D01 Tooltip and accessible description say what is sent (context, recent eligible messages) and that searches may cost; no "sent alone"; no permanent note' $r ($o[0] -match 'recent' -and $o[0] -match 'may charge' -and $o[1] -match 'off' -and $o[1] -match 'may charge' -and -not $o[2] -and -not $o[3] -and -not $o[4] -and $o[5])
    T 'D02 Help describes the payload and the context rules; no "sent alone"; requested vs searched explained' "len=$($help.Length)" (-not $help.Contains('sent alone') -and $help.Contains('Include selected text only') -and $help.Contains('Web search requested'))

    # ================= H: history and privacy =================
    $ht = Hist-Text
    $keyHex = if (Test-Path "$data\ai-provenance.key") { (Get-Content "$data\ai-provenance.key" -Raw).Trim() } else { '' }
    $allBodies = (@(Get-ChildItem "$work\bodies" -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join '')
    T 'H01 History records provenance and the number of earlier messages sent with a search' "prov=$($ht.Contains('"prov"')) webHistory=$($ht.Contains('"webHistory"'))" ($ht.Contains('"prov"') -and $ht.Contains('"webHistory"'))
    T 'H02 The provenance key is local and never in history, the usage file or a request' "keyLen=$($keyHex.Length)" ($keyHex.Length -eq 32 -and -not $ht.Contains($keyHex) -and -not (Ledger-Text).Contains($keyHex) -and -not $allBodies.Contains($keyHex))

    # ================= End =================
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$PC await panel(); return ws()"
    T 'R01 Restarted after Web was on: Web starts off again' $r ($r -eq 'false,false,false,false')
    $keyHits = @(Mock-Lines | Where-Object { $_ -match 'key=yes' })
    T 'No request carried the key in its body' "body=$($keyHits.Count)" ($keyHits.Count -eq 0)
    T 'doc.md on disk is unchanged (nothing saved)' '' ((Get-Content "$work\doc.md" -Raw) -match 'ZQPRIVATE salary table')
    Stop-App
} finally {
    try { Stop-App } catch {}
    try { Set-ItemProperty $ledger IsReadOnly $false -ErrorAction SilentlyContinue } catch {}
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
