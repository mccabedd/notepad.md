param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.4.0 Stage 2, end to end through the real window: the single composer (one
# paperclip menu, CTX-02/04) and conversational Vault retrieval (VLT-01..08): the query derived from
# the message, clarification when it is missing or ambiguous, results bound to the exact message
# revision, the search outcomes (hits, none, partial, incomplete, cancelled, unavailable,
# noEligible) with Retry and Stop, partial evidence labelled in the preview, the provider context
# and history, chosen hidden files labelled, no widening of scope. Every refusal is checked to make
# no provider request. Needs a test build (features ai-fixture,test-hooks): the provider is a fake
# on this PC (an HttpListener on 127.0.0.1) that saves every request body; the search deadline and
# per-file delay are synthetic faults (ai-search-ms, search-delay). Keys, documents and Vault
# notes are synthetic. The derivation is also tested in isolation, and the outcomes in Rust
# (src-tauri/src/ai/context/tests.rs).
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
$work = "$sp\work-ai240s2"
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

# Stage 2 Vault: Unicode, names, properties, a hidden folder, and an archive for the time limit.
$V2 = "$work\vault2"
W "$V2\Notes\budget.md" "# Budget`r`n`r`nZQVBUDGET the budget for next year is planned here`r`n"
W "$V2\Notes\garden.md" "# Garden`r`n`r`nZQVGARDEN tomatoes and roses: the garden is planned here`r`n"
W "$V2\Notes\cafe.md" "# Café`r`n`r`nZQCAFE café crème is served at nine`r`n"
W "$V2\Notes\review.md" "# Review`r`n`r`nZQZOE Zoë Ødegård leads the review`r`n"
W "$V2\Tasks\wip.md" "---`r`nstatus: in progress`r`ntags: [car]`r`n---`r`nZQWIP brake service booked`r`n"
W "$V2\Tasks\done.md" "---`r`nstatus: done`r`n---`r`nZQDONE nothing left, in progress no more`r`n"
W "$V2\.private\secret.md" "# Secret`r`n`r`nZQHIDDEN the budget kept private`r`n"
foreach ($n in 1..12) { W ("$V2\Archive\f{0:d2}.md" -f $n) "# Old $n`r`n`r`nZQARCH$n Follow up with Halvorsen about the invoice dispute.`r`n" }
# Codex Stage 2 review fixtures: a literal "status:done" in text; a note named Orchard.md whose
# text never says so, and a decoy that only mentions the name.
W "$V2\Notes\log.md" "# Log`r`n`r`nZQLITERAL wrote status:done on the card by hand`r`n"
W "$V2\Plans\Orchard.md" "ZQORCHARD apples and pears pruned in March`r`n"
W "$V2\Notes\links.md" "ZQDECOY see Orchard.md for the trees`r`n"
# Round 2: an exact file name (tally.md), a similar one (old-tally.md) and a body-only mention.
W "$V2\Notes\tally.md" "ZQTALLY counts for the shed`r`n"
W "$V2\Notes\old-tally.md" "ZQOLDTALLY last year's counts`r`n"
W "$V2\Notes\costs.md" "ZQCOSTS see tally.md for the counts`r`n"
W "$work\vault-empty\.obsidian\x.md" "ZQEMPTY only a dot folder`r`n"
$V2js = $V2.Replace('\', '\\')
$VEjs = "$work\vault-empty".Replace('\', '\\')
$VGjs = "$work\vault-gone".Replace('\', '\\')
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

$Evidence = $env:NMD_V240S2_EVIDENCE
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

    $S2 = "const V2 = '$V2js'; const vwait = async () => { await until(() => !acCtx.vtimer && !acCtx.search.running && acCtx.search.done && acCtxVaultFound().mine, 15000); await pause(250); await acCtxPrepare(); }; const vask = async (t) => { await typeMsg(t); await vwait(); }; const refs = () => acCtxItems().items.filter(x => x.kind === 'vault').map(x => x.ref); const showList = () => { acCtx.open = true; acCtxRender(); }; const listText = () => [...document.querySelectorAll('#ai-ctx-list li')].map(x => x.textContent).join(' | '); const faults = async (f) => invoke('cmd_vault_test_faults', { faults: f }); const unfail = async () => faults(''); const oc = () => acCtx.search.outcome; const shown = (id) => !E(id).hidden; const root = async (p) => { vaultSetRoot(p); await until(() => vault.state !== 'loading', 8000); await pause(400); return vault.state; }; const mi = () => [...E('ai-ctx-menu').querySelectorAll('[role^=menuitem]')];"
    $X = "$Q $S2"

    $r = J "$X return await root(V2)"
    T 'S2-0 Synthetic Vault folder open' $r ($r -eq 'ok')

    # ================= U: the single composer (CTX-02/04) =================
    $r = J "$X await fresh(); const gone = ['ai-ctx-mode', 'ai-ctx-query', 'ai-ctx-find', 'ai-ctx-add', 'ai-ctx-use', 'ai-ctx-search'].filter(id => E(id)); const b = E('ai-ctx-pick'); return JSON.stringify([gone, b.getAttribute('aria-haspopup'), b.getAttribute('aria-expanded'), mi().map(x => x.dataset.mode).join(','), E('ai-ctx-pick-label').textContent, shown('ai-ctx-unpick'), shown('ai-ctx-nocontext') || true])"
    T 'U1 One paperclip menu (Automatic, Selected text, Current document, Open tabs, Vault files…, No context); no context dropdown, no separate Vault query/Find/Add/Use controls' $r ($r -eq '[[],"menu","false","auto,selection,document,tabs,vaultFiles,none","Automatic",false,true]')
    $r = J "$X await fresh(); const b = E('ai-ctx-pick'); b.focus(); b.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true })); await pause(100); const m = E('ai-ctx-menu'); const k = (key) => document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true })); const a = [!m.hidden, b.getAttribute('aria-expanded'), document.activeElement.dataset.mode]; k('ArrowDown'); const d1 = document.activeElement.dataset.mode; k('End'); const d2 = document.activeElement.dataset.mode; k('ArrowDown'); const d3 = document.activeElement.dataset.mode; k('Escape'); await pause(50); const c = [m.hidden, document.activeElement === b, b.getAttribute('aria-expanded')]; b.click(); await pause(50); k('Tab'); await pause(50); return JSON.stringify([...a, d1, d2, d3, ...c, m.hidden])"
    T 'U2 Keyboard: Down opens on the current choice; Down, End and wrap move; Escape closes and returns focus to the paperclip; Tab closes' $r ($r -eq '[true,"true","auto","selection","none","auto",true,true,"false",true]')
    $r = J "$X await fresh(); E('ai-ctx-pick').click(); await pause(50); mi().find(x => x.dataset.mode === 'document').click(); await pause(400); const a = [acCtx.mode, acCtx.manual, E('ai-ctx-pick-label').textContent, shown('ai-ctx-unpick'), E('ai-ctx-menu').hidden, document.activeElement === E('ai-ctx-pick')]; E('ai-ctx-pick').click(); await pause(50); const chk = mi().filter(x => x.getAttribute('aria-checked') === 'true').map(x => x.dataset.mode); acCtxMenu(false); E('ai-ctx-unpick').click(); await pause(400); const b = [acCtx.mode, acCtx.manual, E('ai-ctx-pick-label').textContent, shown('ai-ctx-unpick'), document.activeElement === E('ai-ctx-pick')]; return JSON.stringify([...a, chk, ...b])"
    T 'U3 Current document from the menu: chosen for this draft (label, removable ✕); ✕ returns to Automatic with focus on the paperclip' $r ($r -eq '["document",true,"Current document",true,true,true,["document"],"auto",false,"Automatic",false,true]')
    Mock-Reset
    $r = J "$X await fresh(); await selEd('salary table and home address'); E('ai-ctx-pick').click(); await pause(50); mi().find(x => x.dataset.mode === 'selection').click(); await pause(500); const a = [acCtx.mode, acCtx.selOnly, E('ai-ctx-pick-label').textContent]; await typeMsg('Translate this @hello'); await enter(); await unselEd(); return JSON.stringify([...a, last().state])"
    T 'U4 Selected text from the menu: only the selection is sent (provider payload checked)' "$r posts=$(@(Posts).Count)" ($r -eq '["document",true,"Selected text","complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'salary table and home address') -and -not (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$X await fresh(); acCtx.files = []; const keep = dialogApi.open; dialogApi.open = async () => [V2 + '\\Notes\\garden.md']; E('ai-ctx-pick').click(); await pause(50); mi().find(x => x.dataset.mode === 'vaultFiles').click(); await pause(900); dialogApi.open = keep; await acCtxPrepare(); const a = [acCtx.mode, E('ai-ctx-pick-label').textContent, refs().length]; await typeMsg('Summarize it @hello'); await enter(); return JSON.stringify([...a, last().state, acCtx.mode])"
    T 'U5 Vault files… from the menu opens the picker; the chosen file is attached and sent; Automatic again after Send' "$r posts=$(@(Posts).Count)" ($r -eq '["vaultFiles","Vault files (1)",1,"complete","auto"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQDOCB'))
    Mock-Reset
    $r = J "$X await fresh(); E('ai-ctx-pick').click(); await pause(50); mi().find(x => x.dataset.mode === 'none').click(); await pause(300); const a = [acCtx.mode, E('ai-ctx-pick-label').textContent]; await typeMsg('Summarize this document @hello'); await enter(); return JSON.stringify([...a, last().state])"
    T 'U6 No context from the menu overrides the message: nothing from the documents is sent' "$r posts=$(@(Posts).Count) ctx=$(Body-Ctx)" ($r -eq '["none","No context","complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQDOCB') -and (Body-Ctx) -eq 'False')
    foreach ($th in @('light', 'dark')) {
        $r = J "$X await fresh(); themeOverride = '$th'; applyTheme(); await pause(300); const w0 = settings.aiWidth; settings.aiWidth = 260; aiApplyWidth(); await pause(300); acCtxSetMode('vaultFiles', true); acCtx.files = []; await pause(300); E('ai-ctx-pick').focus({ focusVisible: true }); acCtxMenu(true); await pause(150); const m = E('ai-ctx-menu'), p = E('ai-panel'), s = E('ai-strip'); const rm = m.getBoundingClientRect(), rp = p.getBoundingClientRect(); const cs = getComputedStyle(m); const out = { w: Math.round(rp.width), inside: rm.left >= rp.left - 1 && rm.right <= rp.right + 1 && rm.top >= 0, bg: cs.backgroundColor, fg: cs.color, strip: s.scrollWidth <= s.clientWidth + 1, item: Math.round(mi()[0].getBoundingClientRect().height) }; acCtxMenu(false); acCtxSetMode('auto'); settings.aiWidth = w0; aiApplyWidth(); themeOverride = null; applyTheme(); await pause(200); return JSON.stringify(out)"
        $o = $r | ConvertFrom-Json
        T "U7-$th Narrow sidebar (260 px), $th theme: the menu opens inside the panel, opaque, the strip does not overflow" $r ($o.w -le 262 -and $o.inside -and $o.bg -ne 'rgba(0, 0, 0, 0)' -and $o.bg -ne $o.fg -and $o.strip -and $o.item -ge 18)
    }

    # ================= V: conversational Vault retrieval (VLT-01..08) =================
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about \u201ccafé crème\u201d? @hello'); const a = [acCtx.search.query, oc(), refs().length, awContextOk()]; await enter(); return JSON.stringify([...a, last().state])"
    # v2.4.2 (NMD-241-05/08): a quoted phrase is sent quoted, so it is matched as a phrase.
    T 'V1 Unicode phrase in quotes: searched literally, attached, sent; Web paused with Vault context' "$r posts=$(@(Posts).Count)" ($r -eq '["\"café crème\"","hits",1,false,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQCAFE') -and -not (Body-Has 'ZQVBUDGET'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('What do my notes say about Zoë Ødegård? @hello'); const a = [acCtx.search.query, oc(), refs().length]; await enter(); return JSON.stringify([...a, last().state])"
    T 'V2 A name (Unicode): the whole name is searched' "$r posts=$(@(Posts).Count)" ($r -eq '["Zoë Ødegård","hits",1,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQZOE'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('Search my vault for status:\x22in progress\x22 @hello'); const a = [acCtx.search.query, oc(), refs().length]; await enter(); return JSON.stringify([...a, last().state])"
    T 'V3 Property syntax (status:"in progress"): a property query, not a phrase; the done note that only mentions the words is left out' "$r posts=$(@(Posts).Count)" ($r -eq '["status:\"in progress\"","hits",1,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQWIP') -and -not (Body-Has 'ZQDONE'))
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('Search my vault @hello'); await acCtxPrepare(); const a = [acCtxRes().why, /What should I look for/.test(sum()), acCtx.search.running || acCtx.search.done]; await enter(); return JSON.stringify([...a, nm(), E('ai-input').value])"
    T 'V4 No query in the message: asked what to look for; no search, nothing sent, the text kept' "$r posts=$(@(Posts).Count)" ($r -eq '["vault-query",true,false,0,"Search my vault @hello"]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('Search my vault for \x22budget\x22 and \x22garden\x22 @hello'); await acCtxPrepare(); const a = [acCtxRes().why, acCtx.search.running || acCtx.search.done]; await enter(); return JSON.stringify([...a, nm()])"
    T 'V5 Two different things to look for: asked which; no search, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["vault-query",false,0]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about zqnowhere? @hello'); const a = [oc(), /No note in your Vault contains/.test(sum()), shown('ai-ctx-retry'), refs().length]; await enter(); return JSON.stringify([...a, nm(), st().length > 0])"
    T 'V6 No match: said so, Retry offered; Send refused locally, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["none",true,true,0,0,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X const s = await root('$VEjs'); await fresh(); await vask('What does my vault say about the budget? @hello'); const a = [s, oc(), /no notes that can be searched/.test(sum())]; await enter(); return JSON.stringify([...a, nm()])"
    T 'V7a A Vault with nothing eligible (only a dot folder): noEligible, told apart from no match; zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["ok","noEligible",true,0]' -and @(Posts).Count -eq 0)
    New-Item -ItemType Directory "$work\vault-gone\Notes" -Force | Out-Null
    W "$work\vault-gone\Notes\a.md" "ZQGONE budget`r`n"
    $r = J "$X return await root('$VGjs')"
    Remove-Item "$work\vault-gone" -Recurse -Force
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the budget? @hello'); const a = [oc(), /Nothing is sent/.test(sum()), shown('ai-ctx-retry')]; await enter(); return JSON.stringify([...a, nm()])"
    T 'V7b The Vault folder gone: unavailable (not "no match"), Retry offered; zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["unavailable",true,true,0]' -and @(Posts).Count -eq 0)
    $r = J "$X return await root(V2)"
    T 'V7 cleanup: back to the synthetic Vault' $r ($r -eq 'ok')

    # Time limit: 100 ms per file read (synthetic) and a 900 ms deadline (ai-search-ms) in place of 8 s.
    Mock-Reset
    $r = J "$X await fresh(); await faults('search-delay=100,ai-search-ms=900'); const t0 = performance.now(); await vask('Search my vault for halvorsen @hello'); const ms = Math.round(performance.now() - t0); showList(); const a = [oc(), acCtx.search.found.length, acCtx.search.found.every(f => f.partial), /Partial result/.test(sum()), shown('ai-ctx-retry'), / partial search/.test(listText()), refs().length]; await unfail(); await enter(); const m = last(); const u = aiChat.conv.messages[nm() - 2]; return JSON.stringify([...a, m.state, (u.sources || []).every(s => s.partial === true) && (u.sources || []).length > 0, ms])"
    $o = $r | ConvertFrom-Json
    M 'V8 partial: compose-to-preview ms (100 ms/file, 900 ms deadline)' $o[9]
    T 'V8 Deadline with matches so far: partial, labelled in the preview and the provider context; a deliberate Send sends them, attributed as partial' "$r posts=$(@(Posts).Count) tag=$(Body-Has 'from an incomplete Vault search')" ($o[0] -eq 'partial' -and $o[1] -ge 1 -and $o[2] -and $o[3] -and $o[4] -and $o[5] -and $o[6] -ge 1 -and $o[7] -eq 'complete' -and $o[8] -and @(Posts).Count -eq 1 -and (Body-Has 'ZQARCH') -and (Body-Has 'from an incomplete Vault search'))
    $r = J "$X const c = aiChat.conv.id; await newChat(); await acOpenConversation(c); await pause(600); const u = aiChat.conv.messages.find(m => m.role === 'user'); return JSON.stringify([(u.sources || []).length > 0, (u.sources || []).every(s => s.partial === true)])"
    T 'V8b History reopen keeps the partial label on the sources' $r ($r -eq '[true,true]')
    Mock-Reset
    $r = J "$X await fresh(); await faults('search-delay=100,ai-search-ms=900'); const t0 = performance.now(); await vask('Search my vault for zqnowhere @hello'); const ms = Math.round(performance.now() - t0); const a = [oc(), /before every note was read, with no match/.test(sum()), shown('ai-ctx-retry'), refs().length]; await enter(); await unfail(); return JSON.stringify([...a, nm(), ms])"
    $o = $r | ConvertFrom-Json
    M 'V9 incomplete: compose-to-preview ms (100 ms/file, 900 ms deadline)' $o[5]
    T 'V9 Deadline with no match so far: incomplete (not "no match"), Retry offered; zero requests' "$r posts=$(@(Posts).Count)" ($o[0] -eq 'incomplete' -and $o[1] -and $o[2] -and $o[3] -eq 0 -and $o[4] -eq 0 -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await faults('search-delay=100,ai-search-ms=900'); await vask('Search my vault for halvorsen @hello'); const a = [oc(), acCtx.search.found.length]; await unfail(); const g = acCtx.search.gen; E('ai-ctx-retry').click(); await until(() => !acCtx.search.running && acCtx.search.gen > g, 15000); await pause(300); await acCtxPrepare(); const b = [oc(), acCtx.search.found.length, acCtx.search.found.some(f => f.partial), refs().length, shown('ai-ctx-retry')]; await enter(); return JSON.stringify([...a, ...b, last().state])"
    T 'V10 Retry after a partial search: complete this time (12 notes match, the best 8 attached, none partial), then sent once' "$r posts=$(@(Posts).Count) tag=$(Body-Has 'from an incomplete Vault search')" ($r -match '^\["partial",\d,"hits",8,false,8,false,"complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has 'from an incomplete Vault search'))
    Mock-Reset
    $r = J "$X await fresh(); await faults('search-delay=300'); const i = E('ai-input'); i.focus(); i.value = 'Search my vault for halvorsen @hello'; i.dispatchEvent(new Event('input')); await until(() => acCtx.search.running, 5000); const s0 = shown('ai-ctx-cancel'); E('ai-ctx-cancel').click(); await pause(100); const g = acCtx.search.gen; const a = [s0, oc(), /search stopped/i.test(sum()), shown('ai-ctx-retry')]; await pause(1500); const b = [acCtx.search.running, acCtx.search.gen === g]; await enter(); const held = [nm(), st().length > 0]; await unfail(); E('ai-ctx-retry').click(); await until(() => !acCtx.search.running && acCtx.search.gen > g, 15000); await pause(300); await acCtxPrepare(); const c = [oc(), refs().length > 0]; i.value = ''; return JSON.stringify([...a, ...b, ...held, ...c])"
    T 'V11 Stop while searching: cancelled, no automatic restart, Send refused (zero requests); Retry searches again' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"cancelled",true,true,false,true,0,true,"hits",true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the budget? @hello'); const a = [oc(), refs().length]; await enter(); return JSON.stringify([...a, last().state])"
    T 'V12 No widening: an automatic search leaves out the hidden .private folder' "$r posts=$(@(Posts).Count) hidden=$(Body-Has 'ZQHIDDEN')" ($r -eq '["hits",1,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVBUDGET') -and -not (Body-Has 'ZQHIDDEN'))
    Mock-Reset
    $r = J "$X await fresh(); acCtx.files = []; acCtxSetMode('vaultFiles', true); await acCtxAddPaths([V2 + '\\.private\\secret.md']); await pause(400); await acCtxPrepare(); showList(); const a = [/hidden folder/.test(listText()), refs().length]; await typeMsg('Summarize it @hello'); await enter(); const u = aiChat.conv.messages[nm() - 2]; return JSON.stringify([...a, last().state, (u.sources || []).some(s => s.hidden)])"
    T 'V13 A hidden file chosen deliberately: labelled hidden in the preview and the sources, sent' "$r posts=$(@(Posts).Count)" ($r -eq '[true,1,"complete",true]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQHIDDEN'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the garden? @hello'); await invoke('cmd_vault_test_faults', { faults: 'ai-start-refuse' }); await enter(); const a = [last().state, E('ai-input').value]; await unfail(); await vwait(); const b = [oc(), refs().length > 0]; await enter(); return JSON.stringify([...a, ...b, last().state])"
    T 'V14 Send refused at start (synthetic): the message and its search are kept; the retry sends exactly once' "$r posts=$(@(Posts).Count)" ($r -eq '["error","What does my vault say about the garden? @hello","hits",true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('What does my vault say about the budget? @hello'); const i = E('ai-input'); i.value = 'What does my vault say about the garden? @hello'; i.dispatchEvent(new Event('input')); i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(200); const a = [nm(), st().length > 0]; await vwait(); await enter(); return JSON.stringify([...a, last().state])"
    T 'V15 Send pressed right after an edit, before the new search: held (zero requests for it); never sent from the search callback; Send then sends the new evidence' "$r posts=$(@(Posts).Count) garden=$(Body-Has 'ZQVGARDEN') budget=$(Body-Has 'ZQVBUDGET')" ($r -eq '[0,true,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQVGARDEN') -and -not (Body-Has 'ZQVBUDGET'))

    # ================= Codex Stage 2 review fixes =================
    Mock-Reset
    $r = J "$X await fresh(); await vask('Search my vault for \u201cstatus:done\u201d @hello'); const a = [acCtx.search.query, oc(), refs().length]; await enter(); return JSON.stringify([...a, last().state])"
    T 'V16 A quoted "status:done" is literal text: the note that says it, not the note with the property' "$r posts=$(@(Posts).Count)" ($r -eq '["\"status:done\"","hits",1,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQLITERAL') -and -not (Body-Has 'ZQDONE'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('Search my vault for status:done @hello'); const a = [acCtx.search.query, oc(), refs().length]; await enter(); return JSON.stringify([...a, last().state])"
    T 'V17 status:done unquoted stays a property filter: the done note, not the literal one' "$r posts=$(@(Posts).Count)" ($r -eq '["status:done","hits",1,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDONE') -and -not (Body-Has 'ZQLITERAL'))
    Mock-Reset
    $r = J "$X await fresh(); await typeMsg('Search my Vault for \u2018budget\u2019. Actually search for garden instead. @hello'); await acCtxPrepare(); const a = [acCtxRes().why, /more than one thing/.test(sum()), acCtx.search.running || acCtx.search.done]; await enter(); return JSON.stringify([...a, nm(), E('ai-input').value.length > 0])"
    T 'V18 A quoted phrase redirected by a later clause: held for clarification, no search, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["vault-query",true,false,0,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await vask('Find Orchard.md in my Vault @hello'); const a = [acCtx.search.query, acCtx.search.byName, oc(), refs().length]; await enter(); const u = aiChat.conv.messages[nm() - 2]; const s = (u.sources || [])[0] || {}; let o = ''; try { o = (await invoke('cmd_ai_source_open', { root: vNorm(settings.vaultRoot), source: { kind: 'vault', ref: s.ref || '', vault: s.vault || '', rel: s.rel || '', fid: s.fid || '' }, read: false })).path; } catch (e) { o = 'ERR ' + e; } return JSON.stringify([...a, last().state, s.rel, /Orchard\.md$/.test(o)])"
    T 'V19 A file name is looked up by name: the note whose text never names it is found; the decoy that mentions it is not; its citation opens after the identity check' "$r posts=$(@(Posts).Count) decoy=$(Body-Has 'ZQDECOY')" ($r -eq '["Orchard.md",true,"hits",1,"complete","Plans\\Orchard.md",true]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQORCHARD') -and -not (Body-Has 'ZQDECOY'))
    Mock-Reset
    $r = J "$X await fresh(); await faults('read-error=f03.md'); await vask('Search my vault for halvorsen @hello'); showList(); const a = [oc(), acCtx.search.found.length, acCtx.search.found.every(f => f.partial), /could not read 1 file or folder/.test(sum()), / partial search/.test(listText()), shown('ai-ctx-retry')]; await unfail(); await enter(); const u = aiChat.conv.messages[nm() - 2]; return JSON.stringify([...a, last().state, (u.sources || []).length > 0 && u.sources.every(s => s.partial === true)])"
    T 'V20 A Vault file that cannot be read (synthetic): the excerpts found are partial in the preview, the provider context and the sources; a deliberate Send sends them' "$r posts=$(@(Posts).Count) tag=$(Body-Has 'from an incomplete Vault search')" ($r -eq '["partial",8,true,true,true,true,"complete",true]' -and @(Posts).Count -eq 1 -and (Body-Has 'from an incomplete Vault search'))
    Mock-Reset
    $r = J "$X await fresh(); await faults('read-error=f03.md'); await vask('Search my vault for zqarch3 @hello'); const a = [oc(), refs().length, /could not read 1 file or folder/.test(sum()), shown('ai-ctx-retry')]; await enter(); const b = [nm(), st().length > 0]; await unfail(); return JSON.stringify([...a, ...b])"
    T 'V21 The only match is in the file that cannot be read: incomplete, not "no match"; Send held, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["incomplete",0,true,true,0,true]' -and @(Posts).Count -eq 0)

    # Codex Stage 2 review, round 2.
    Mock-Reset
    $r = J "$X await fresh(); const g0 = acCtx.search.gen; await typeMsg('Search my Vault for \u2018budget\u2019. Actually search for budget 2025 instead @hello'); await acCtxPrepare(); const a = [acCtxRes().why, /more than one thing/.test(sum()), acCtx.search.gen !== g0]; await enter(); return JSON.stringify([...a, nm(), E('ai-input').value.length > 0])"
    T 'V22 A redirect that only extends the earlier phrase (budget, then budget 2025): held for clarification, no search, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["vault-query",true,false,0,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); const g0 = acCtx.search.gen; await typeMsg('Search my vault for status:done. Actually search for status:open instead. @hello'); await acCtxPrepare(); const a = [acCtxRes().why, /more than one thing/.test(sum()), acCtx.search.gen !== g0]; await enter(); return JSON.stringify([...a, nm(), E('ai-input').value.length > 0])"
    T 'V23 A property filter redirected by a later clause: held for clarification, no search, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["vault-query",true,false,0,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await vask('Find tally.md in my Vault @hello'); const a = [acCtx.search.query, acCtx.search.byName, oc(), refs().length]; await enter(); const u = aiChat.conv.messages[nm() - 2]; const s = (u.sources || [])[0] || {}; let o = ''; try { o = (await invoke('cmd_ai_source_open', { root: vNorm(settings.vaultRoot), source: { kind: 'vault', ref: s.ref || '', vault: s.vault || '', rel: s.rel || '', fid: s.fid || '' }, read: false })).path; } catch (e) { o = 'ERR ' + e; } return JSON.stringify([...a, last().state, (u.sources || []).length, s.rel, /\\tally\.md$/.test(o)])"
    T 'V24 Exact file name only: tally.md is sent; old-tally.md and the body-only mention are not; its citation opens' "$r posts=$(@(Posts).Count)" ($r -eq '["tally.md",true,"hits",1,"complete",1,"Notes\\tally.md",true]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQTALLY') -and -not (Body-Has 'ZQOLDTALLY') -and -not (Body-Has 'ZQCOSTS'))
    Mock-Reset
    $r = J "$X await fresh(); await vask('Find ally.md in my Vault @hello'); const a = [acCtx.search.byName, oc(), refs().length, /No note in your Vault is named exactly/.test(sum())]; await enter(); return JSON.stringify([...a, nm(), E('ai-input').value.length > 0])"
    T 'V25 Only similar names exist (tally.md for ally.md): no exact match reported, Send held, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"none",0,true,0,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$X await fresh(); await faults('take-error=f03.md'); await vask('Search my vault for halvorsen @hello'); showList(); const f = acCtx.search.found; const a = [oc(), f.length > 0, f.every(x => x.partial), f.some(x => /f03\.md$/.test(x.rel)), /could not read 1 file or folder/.test(sum()), / partial search/.test(listText())]; await unfail(); await enter(); const u = aiChat.conv.messages[nm() - 2]; return JSON.stringify([...a, last().state, (u.sources || []).length === f.length && u.sources.every(s => s.partial === true)])"
    T 'V26 The walk reads every file, then one matched excerpt fails: the failure counts; every surviving excerpt is partial in the preview, the provider context and the sources' "$r posts=$(@(Posts).Count) tag=$(Body-Has 'from an incomplete Vault search')" ($r -eq '["partial",true,true,false,true,true,"complete",true]' -and @(Posts).Count -eq 1 -and (Body-Has 'from an incomplete Vault search') -and -not (Body-Has 'ZQARCH3 '))
    Mock-Reset
    $r = J "$X await fresh(); await faults('take-error=f03.md'); await vask('Search my vault for zqarch3 @hello'); const a = [oc(), refs().length, /could not be read/.test(sum())]; await enter(); const b = [nm(), st().length > 0]; await unfail(); return JSON.stringify([...a, ...b])"
    T 'V27 Every matched excerpt fails: unreadable, the read failure reported, Send held, zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '["unreadable",0,true,0,true]' -and @(Posts).Count -eq 0)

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
