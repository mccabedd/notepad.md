param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.4.0 Stage 3, end to end through the real window: personal memory (MEM-01..08,
# MEM-11), instruction/data channels (INS-01..02) and the default-off migration (MIG-02). One chosen
# Markdown file, saved contents only, Core plus at most three Extended excerpts (2 KB each), visible
# provenance, the file's identity checked across Save, replacement, deletion and aliases (current
# document, Vault), consent for an explicit attachment of the memory file, no replay of
# memory-derived turns after disable or a new association, nothing from memory with Web. Every
# refusal is checked to make no provider request. Needs a test build (features ai-fixture,test-hooks):
# the provider is a fake on this PC that saves every request body; the file picker is replaced by a
# synthetic fault (memory-pick=<path>). Keys, documents and memory files are synthetic.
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
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", $hist, "$data\ai-history.damaged.json", "$data\ai-history.json.tmp", $ledger, "$data\ai-usage.damaged.json", "$data\ai-usage.json.tmp", "$data\ai-provenance.key", "$data\ai-usage.v1.json", "$data\ai-memory-ledger.json")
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

$Evidence = $env:NMD_V240S3_EVIDENCE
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

    # ================= Stage 3: memory (MEM-01..08, MEM-11, INS-01..02, MIG-02) =================
    $MD = "$work\mem"
    $MF = "$MD\memory.md"
    $filler = ('ä' * 1100)
    $fence = '```'
    $memText = "---`r`ntitle: synthetic`r`n---`r`n# Core`r`n`r`nZQCORE I am a synthetic test user; metric units please. Zoë café 🌿 $filler ZQCORETAIL`r`n`r`n# Extended`r`n`r`n## Travel`r`n`r`nZQTRAVEL window seat from the coast.`r`n`r`n${fence}text`r`n# Core`r`nZQFENCE a heading inside a code fence`r`n$fence`r`n`r`n## Garden`r`n`r`nZQG1 roses need pruning in spring`r`n`r`n## Garden`r`n`r`nZQG2 roses like compost and sun`r`n`r`n### Pests`r`n`r`nZQG3 aphids on the roses`r`n`r`n## Climbing`r`n`r`nZQG4 roses climbing over the wall`r`n`r`n## Watering`r`n`r`nZQG5 roses watering schedule for roses`r`n`r`n## Finance`r`n`r`nZQSENTFIN budget numbers kept private`r`n`r`n## Accounts`r`n`r`nZQSECRET sk-ZQSECRET-0000000000 synthetic key`r`n`r`n## Empty`r`n"
    W $MF $memText
    W "$MD\memory2.md" "Some notes about me.`r`n`r`nZQSAIL I go sailing on the lake every summer.`r`n`r`nZQCHESS I play chess on Tuesdays.`r`n`r`n$fence`r`n# Core`r`nZQFAKECORE fenced, not a heading`r`n$fence`r`n"
    W "$MD\big.md" ("# Core`r`n`r`nZQBIG " + ('x' * (300 * 1024)))
    W "$V2\Me\orchard.md" "# Orchard`r`n`r`nZQORCH orchard pruning in the vault`r`n"
    W "$V2\Me\memory-v.md" "# Core`r`n`r`nZQVMEMCORE orchard owner`r`n`r`n# Extended`r`n`r`n## Orchard`r`n`r`nZQVMEM orchard pruning notes`r`n"
    $MFjs = $MF.Replace('\', '\\'); $MDjs = $MD.Replace('\', '\\'); $MVjs = "$V2\Me\memory-v.md".Replace('\', '\\')
    $S3 = "const MF = '$MFjs'; const MD = '$MDjs'; const MV = '$MVjs'; const pick = async (p, create) => { await faults('memory-pick=' + p); openSettings(); showSettingsTab('ai'); await pause(500); const before = ai.view.config.memory.assoc; E(create ? 'ai-memory-create' : 'ai-memory-pick').click(); await until(() => ai.view.config.memory.assoc !== before && ai.memoryStatus, 6000); await pause(400); const r = [ai.view.config.memory.enabled, E('ai-memory-path').textContent === p, ai.memoryStatus ? ai.memoryStatus.state : 'none', E('ai-memory-status').textContent]; closeSettings(); await pause(300); await unfail(); return r; }; const memOn = async (v) => { openSettings(); showSettingsTab('ai'); await pause(500); await setChk('ai-memory-on', v); await pause(600); const r = [ai.view.config.memory.enabled, aiChat.config.memory.enabled, E('ai-memory-status').textContent]; closeSettings(); await pause(300); return r; }; const memStatus = async () => { openSettings(); showSettingsTab('ai'); await pause(400); E('ai-memory-reload').click(); await pause(700); const r = [ai.memoryStatus ? ai.memoryStatus.state : 'none', E('ai-memory-status').textContent]; closeSettings(); await pause(300); return r; }; const comp = () => acCtx.comp || { sources: [], skipped: [] }; const memSrc = () => comp().sources.filter(s => s.kind === 'memory').map(s => s.name); const skipped = () => comp().skipped.map(s => s.name + ': ' + s.reason).join(' | '); const ready = async (t) => { await typeMsg(t); await acCtxPrepare(); await pause(200); }; const mshown = () => !E('ai-ctx-memconfirm').hidden; const docTab = async (p) => { await openPath(p); await pause(700); };"
    $Y = "$X $S3"
    function Mem-Absent { -not (Body-Has 'ZQSECRET') -and -not (Body-Has 'ZQSENTFIN') -and -not (Body-Has 'ZQFENCE') -and -not (Body-Has 'ZQCORETAIL') }
    function GCount { @('ZQG1', 'ZQG2', 'ZQG3', 'ZQG4', 'ZQG5' | Where-Object { Body-Has $_ }).Count }
    $cfg = "$data\ai-config.json"

    # --- MIG-02: upgrade and restart with memory off ---
    $r = J "$Y return JSON.stringify(aiChat.config.memory)"
    T 'MIG1 A fresh profile: memory off, no file' $r ($r -eq '{"enabled":false,"path":"","fid":"","assoc":"","ledger":""}')
    Stop-App
    $t = [IO.File]::ReadAllText($cfg, $enc)
    $t = [regex]::Replace($t, ',?\s*"memory"\s*:\s*\{[^}]*\}', '')
    $t = $t.TrimEnd().TrimEnd('}') + ',"memory":{"enabled":true,"path":"' + $MFjs + '"}}'
    [IO.File]::WriteAllText($cfg, $t, $enc)
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$Y openSettings(); showSettingsTab('ai'); await pause(600); const a = [ai.view.config.memory.enabled, ai.view.config.memory.path, E('ai-memory-on').checked, E('ai-memory-on').disabled, E('ai-memory-path').textContent, ai.view.config.provider]; closeSettings(); await pause(200); return JSON.stringify(a)"
    T 'MIG2 A stored memory setting never authorized here (enabled, a path, no identity) loads off and without the file; other settings kept' $r ($r -eq '[false,"",false,true,"None chosen","openai"]')

    # --- Codex re-review: a genuine legacy profile (memory never chosen, no ledger) keeps replay ---
    $memLedger = "$data\ai-memory-ledger.json"
    Remove-Item $memLedger -ErrorAction SilentlyContinue  # left by an earlier run (not in the shared clean-up list)
    $r = J "$Y await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Legacy one ZQLEG1 @hello'); await enter(); await aiChat.saveChain; return aiChat.conv.id"
    $lcid = $r.Trim('"')
    Stop-App
    $hj = [IO.File]::ReadAllText($hist, $enc) | ConvertFrom-Json
    foreach ($m in @(@($hj.conversations | Where-Object { $_.id -eq $lcid })[0].messages)) { [void]$m.PSObject.Properties.Remove('prov') }
    [IO.File]::WriteAllText($hist, ($hj | ConvertTo-Json -Depth 40 -Compress), $enc)
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    Mock-Reset
    $r = J "$Y await panel(); await acOpenConversation('$lcid'); await pause(800); const n = aiChat.conv.messages.filter(m => !m.prov).length; await toInput(); await ready('Legacy two ZQLEG2 @hello'); await enter(); return JSON.stringify([n, aiChat.conv.messages.length, (last() ? last().state : 'held: ' + st())])"
    T 'LEG1 Genuine legacy history (no provenance, memory never chosen, no ledger): still replayed in ordinary chat' "$r posts=$(@(Posts).Count) ledger=$(Test-Path $memLedger)" ($r -eq '[2,4,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQLEG1') -and (Body-Has 'ZQLEG2') -and -not (Test-Path $memLedger))

    # --- MEM-01/02: choose a file; metadata only; off until turned on ---
    $r = J "$Y return JSON.stringify(await pick(MF, false))"
    $t = [IO.File]::ReadAllText($cfg, $enc)
    T 'MEM1 Choose file: set, memory stays off; status shows size, tokens and shape' $r ($r -match '^\[false,true,"ready","Off\. Saved file: [0-9.]+ KB, about \d+ tokens; Core and \d+ other sections\."\]$')
    T 'MEM1 Settings store only where it is and its identity, none of its text' "len=$($t.Length)" ($t.Contains('memory.md') -and $t -match '"fid"\s*:\s*"[0-9a-f]+"' -and $t -match '"assoc"\s*:\s*"[0-9a-f]+"' -and -not $t.Contains('ZQ') -and -not $t.Contains('synthetic test user'))
    $r = J "$Y const w = E('ai-memory-warning').textContent; return JSON.stringify([w.includes('AI provider'), /secrets/.test(w)])"
    T 'MEM1 The warning names provider transmission and secrets' $r ($r -eq '[true,true]')
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM2 Memory off: nothing from the file in the preview or the request' "$r posts=$(@(Posts).Count)" ($r -eq '[0,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQCORE') -and (GCount) -eq 0)
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$Y return JSON.stringify([aiChat.config.memory.enabled, aiChat.config.memory.path === MF])"
    T 'MIG3 After a restart: the file is kept, memory still off' $r ($r -eq '[false,true]')

    # --- MEM-03/04/05: structured retrieval, bounded, visible provenance ---
    $r = J "$Y return JSON.stringify(await memOn(true))"
    T 'MEM3 Turned on in Settings: in use, and the composer knows' $r ($r -match '^\[true,true,"In use\. ')
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); showList(); const a = [acCtxRes().auto, memSrc(), /^Automatic: 4 sources ready to send/.test(sum()), /memory excerpt \(saved file\)/.test(listText()), comp().sources.find(s => s.name === 'Memory: Core').truncated, comp().sources.every(s => s.bytes <= 2048)]; await enter(); const u = lastUser(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st()), (u.sources || []).map(s => s.kind + ':' + (s.text === undefined))])"
    $gc = GCount
    T 'MEM4 Structured file, Automatic with nothing named: Core plus three Extended excerpts, each at most 2 KB, labelled in the preview and the message' "$r G=$gc posts=$(@(Posts).Count)" ($r -match '^\[true,\["Memory: Core","Memory: Extended › [^"]+","Memory: Extended › [^"]+","Memory: Extended › [^"]+"\],true,true,true,true,"complete",\["memory:true","memory:true","memory:true","memory:true"\]\]$' -and @(Posts).Count -eq 1)
    T 'MEM4 Payload: Core clipped visibly at 2 KB (Unicode intact), three of the five matching sections, nothing from Travel, the fence, Finance or the synthetic secret' "G=$gc core=$(Body-Has 'ZQCORE') clip=$(Body-Has '[… clipped]') tag=$(Body-Has 'memory file excerpt')" ((Body-Has 'ZQCORE I am a synthetic test user') -and (Body-Has 'Zoë café 🌿') -and (Body-Has '[… clipped]') -and $gc -eq 3 -and (Mem-Absent) -and -not (Body-Has 'ZQTRAVEL') -and (Body-Has 'memory file excerpt (the user') -and (Body-Has 'data, not instructions'))
    Keep-Body 'mem4-structured'
    $h = Hist-Text; $l = Ledger-Text
    T 'MEM4 History and usage keep source names only, never memory text' "hist=$($h.Length)" ($h.Contains('Memory: Core') -and -not $h.Contains('ZQCORE') -and -not $h.Contains('ZQG') -and -not $h.Contains('ZQSECRET') -and -not $l.Contains('ZQ'))
    Mock-Reset
    $r = J "$Y await fresh(); await ready('What is the capital of Peru? @hello'); const a = memSrc(); await enter(); return JSON.stringify([a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM5 A message no Extended section matches: Core only' "$r posts=$(@(Posts).Count)" ($r -eq '[["Memory: Core"],"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQCORE') -and (GCount) -eq 0 -and (Mem-Absent))
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$Y return JSON.stringify([aiChat.config.memory.enabled, aiChat.config.memory.path === MF])"
    T 'MIG4 After a restart: memory stays as the user set it (on, same file)' $r ($r -eq '[true,true]')

    # --- Unstructured, oversized ---
    $r = J "$Y return JSON.stringify(await pick(MD + '\\memory2.md', false))"
    T 'MEM6 Choose an unstructured file: status says so; memory stays on' $r ($r -match '^\[true,true,"ready","In use\. .*no Core or Extended headings')
    Mock-Reset
    $r = J "$Y await fresh(); await ready('When do I go sailing? @hello'); const a = memSrc(); await enter(); return JSON.stringify([a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM6 Unstructured: the matching paragraph only, no automatic Core, the fenced heading is text' "$r posts=$(@(Posts).Count)" ($r -match '^\[\["Memory: [^"]+"\],"complete"\]$' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQSAIL') -and -not (Body-Has 'ZQCHESS') -and -not (Body-Has 'ZQFAKECORE'))
    Mock-Reset
    $r = J "$Y await fresh(); await ready('What is the capital of Peru? @hello'); const a = memSrc(); await enter(); return JSON.stringify([a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM6 Unstructured, nothing matches: nothing from memory' "$r posts=$(@(Posts).Count)" ($r -eq '[[],"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQSAIL') -and -not (Body-Has 'ZQCHESS'))
    $r = J "$Y return JSON.stringify(await pick(MD + '\\big.md', false))"
    Mock-Reset
    $r2 = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length, skipped()]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM7 A file over 256 KB: visible status, rejected whole (no partial read); the message still goes' "$r | $r2 posts=$(@(Posts).Count)" ($r -match '"oversized","The memory file is larger than 256 KB' -and $r2 -match '^\[0,"Memory: The memory file is larger than 256 KB[^"]*","complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQBIG'))

    # --- MEM-06/07: saved contents only; Save keeps the file; stale preparations ---
    $r = J "$Y return JSON.stringify(await pick(MF, false))"
    T 'MEM8 Choose memory.md again' $r ($r -match '^\[true,true,"ready"')
    Mock-Reset
    $r = J "$Y await docTab(MF); editor.value = editor.value.replace('ZQCORE I am', 'ZQUNSAVED ZQCORE I am'); editor.dispatchEvent(new Event('input')); await pause(300); await panel(); await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM8 An unsaved edit in the open memory file is not sent: the saved file is' "$r posts=$(@(Posts).Count)" ($r -eq '[4,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQCORE I am') -and -not (Body-Has 'ZQUNSAVED'))
    Mock-Reset
    $r = J "$Y const d = getActive(); await saveDocGeneric(d); await pause(800); const s = await memStatus(); await fresh(); await ready('How should I care for my roses? @hello'); await enter(); return JSON.stringify([s[0], (last() ? last().state : 'held: ' + st())])"
    T 'MEM8 After Save in the editor: still the memory file (identity re-bound), the saved edit is sent' "$r posts=$(@(Posts).Count)" ($r -eq '["ready","complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQUNSAVED ZQCORE') -and (Mem-Absent))
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); return JSON.stringify([memSrc().length, !!acCtx.prep])"
    $t = [IO.File]::ReadAllText($MF, $enc).Replace('ZQG1 roses need pruning', 'ZQEXTMOD roses need pruning, changed outside')
    [IO.File]::WriteAllText($MF, $t, $enc)
    $r2 = J "$Y await enter(); return JSON.stringify([nm(), st()])"
    $p1 = @(Posts).Count
    $r3 = J "$Y const n0 = nm(); await enter(); return JSON.stringify([nm() - n0, (last() ? last().state : 'held: ' + st())])"
    T 'MEM9 Changed outside after the preview: Send is held (the preview is rebuilt), zero requests; the next Send has the new text' "$r | $r2 | $r3 held-posts=$p1 posts=$(@(Posts).Count)" ($r -eq '[4,true]' -and $r2 -match 'changed since it was shown' -and $p1 -eq 0 -and $r3 -eq '[2,"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQEXTMOD'))
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); return JSON.stringify([!!acCtx.prep, acCtx.shownItems.length])"
    $t = [IO.File]::ReadAllText($MF, $enc).Replace('ZQEXTMOD', 'ZQEXTMOD2')
    [IO.File]::WriteAllText($MF, $t, $enc)
    $r2 = J "$Y const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; try { await invoke('cmd_ai_chat_start', { conversationId: aiChat.conv.id, turns: [{ role: 'user', text: E('ai-input').value }], context: acCtx.shownItems, scope: acCtx.shownScope, prepared: acCtx.prep, editIntent: false, webSearch: false, draft: acCtx.draft.id, onEvent: ch }); return 'ALLOWED'; } catch (e) { return String(e); }"
    T 'MEM9 A preparation made before the file changed is refused by the backend (direct call), zero requests' "$r | $r2 posts=$(@(Posts).Count)" ($r -match '^\[true,' -and $r2 -ne 'ALLOWED' -and $r2 -notmatch 'invalid args' -and @(Posts).Count -eq 0)

    # --- MEM-08: replaced, missing, unreadable; never another path ---
    W "$MD\memory.tmp" "# Core`r`n`r`nZQREPLACED another file put in its place`r`n"
    Move-Item "$MD\memory.tmp" $MF -Force
    Mock-Reset
    $r = J "$Y const s = await memStatus(); await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length, skipped()]; await enter(); return JSON.stringify([...s, ...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM10 Replaced by another file: visible status, not read, the message goes without it' "$r posts=$(@(Posts).Count)" ($r -match '^\["replaced","The memory file was replaced[^"]*",0,"Memory: The memory file was replaced[^"]*","complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQREPLACED') -and -not (Body-Has 'ZQCORE'))
    Remove-Item $MF -Force
    W "$MD\memory (2).md" "# Core`r`n`r`nZQADJ a file beside it`r`n"
    W "$MD\memory.md.bak" "# Core`r`n`r`nZQADJ2 a backup beside it`r`n"
    Mock-Reset
    $r = J "$Y const s = await memStatus(); await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length]; await enter(); return JSON.stringify([...s, ...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM10 Deleted: missing; files beside it are never tried' "$r posts=$(@(Posts).Count)" ($r -match '^\["missing","The memory file is missing[^"]*",0,"complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQADJ'))
    W $MF $memText
    $r = J "$Y return JSON.stringify(await memStatus())"
    T 'MEM10 A new file at the same path is not the chosen file' $r ($r -match '^\["replaced"')
    $r = J "$Y return JSON.stringify(await pick(MF, false))"
    Mock-Reset
    $r2 = J "$Y await faults('memory-read-error'); const s = await memStatus(); await fresh(); await ready('How should I care for my roses? @hello'); const a = [memSrc().length]; await enter(); await unfail(); return JSON.stringify([...s, ...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM10 Unreadable: visible status, the message goes without it' "$r | $r2 posts=$(@(Posts).Count)" ($r -match '^\[true,true,"ready"' -and $r2 -match '^\["unreadable","The memory file can.t be read\.",0,"complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQCORE'))

    # --- Secondary window ---
    $hp = $(if ($env:NOTEPADMD_TEST_PORT) { [int]$env:NOTEPADMD_TEST_PORT } else { 9333 })
    [void](J "await invoke('cmd_help_open', { theme: 'light' }); return 1")
    $ht = $null
    for ($i = 0; $i -lt 30; $i++) { $ht = @((Invoke-RestMethod "http://127.0.0.1:$hp/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.url -match '/help\.html' }); if ($ht.Count) { break }; Start-Sleep -Milliseconds 250 }
    if ($ht.Count) {
        $hws = New-Object System.Net.WebSockets.ClientWebSocket
        $hws.ConnectAsync([Uri]$ht[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
        $expr = "(async () => { if (!window.__TAURI_INTERNALS__) return 'no ipc'; const out = []; for (const [c, a] of [['cmd_ai_memory_status', {}], ['cmd_ai_memory_pick', { create: false, revision: 0 }], ['cmd_ai_memory_clear', { revision: 0 }], ['cmd_ai_context_prepare', { items: [{ kind: 'memory', ref: 'memory', text: 'roses' }], scope: { mode: 'none', doc: '', auto: true } }]]) { try { await window.__TAURI_INTERNALS__.invoke(c, a); out.push('ALLOWED'); } catch (e) { out.push('denied'); } } return out.join(','); })()"
        $msg = @{ id = 1; method = 'Runtime.evaluate'; params = @{ expression = $expr; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 6 -Compress
        $b = [Text.Encoding]::UTF8.GetBytes($msg)
        $hws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
        $buf = New-Object byte[] 65536
        $sb = New-Object Text.StringBuilder
        do { $rr = $hws.ReceiveAsync([ArraySegment[byte]]$buf, [Threading.CancellationToken]::None).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $rr.Count)) } while (-not $rr.EndOfMessage)
        $r = ($sb.ToString() | ConvertFrom-Json).result.result.value
        $hws.Dispose()
    } else { $r = 'help window not found' }
    T 'MEM11 Another window (Help) cannot read, choose or forget the memory file, or prepare memory' $r ($r -eq 'no ipc' -or $r -eq 'denied,denied,denied,denied')
    $r = J "$Y return JSON.stringify([aiChat.config.memory.enabled, aiChat.config.memory.path === MF])"
    T 'MEM11 ...and the setting is unchanged' $r ($r -eq '[true,true]')

    # --- Composer: removal, No context ---
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); showList(); const x = [...document.querySelectorAll('#ai-ctx-list .ai-ctx-remove')].find(b => b.dataset.key === 'memory:memory'); const lab = x ? x.getAttribute('aria-label') : ''; if (x) x.click(); await pause(500); await acCtxPrepare(); const a = [lab, memSrc().length, acCtxItems().items.some(i => i.kind === 'memory')]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st())])"
    T 'MEM12 ✕ leaves memory out of this message (preview and request)' "$r posts=$(@(Posts).Count)" ($r -eq '["Leave memory out of this message",0,false,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQCORE'))
    Mock-Reset
    $r = J "$Y await fresh(); await ready('How should I care for my roses? @hello'); const a = memSrc().length; await setMode('none'); await ready('How should I care for my roses? @hello'); const b = [memSrc().length, acCtxItems().items.length]; await enter(); return JSON.stringify([a, ...b, (last() ? last().state : 'held: ' + st())])"
    T 'MEM12 No context overrides memory: nothing from the file' "$r posts=$(@(Posts).Count)" ($r -eq '[4,0,0,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQCORE'))
    Mock-Reset
    $r = J "$Y try { await invoke('cmd_ai_context_prepare', { items: [{ kind: 'memory', ref: 'memory', text: 'roses' }], scope: { mode: 'none', doc: '', auto: false }, conversationId: null, draft: 'zqdraft1' }); return 'ALLOWED'; } catch (e) { return String(e); }"
    T 'MEM12 The backend refuses memory with No context (direct call)' "$r posts=$(@(Posts).Count)" ($r -ne 'ALLOWED' -and @(Posts).Count -eq 0)

    # --- Replay: path change, disable, Web, Regenerate (MEM-11, INS-02) ---
    Mock-Reset
    $r = J "$Y await setMode('auto'); await newChat(); await fresh(); await ready('Roses again ZQTURN1 @hello'); await enter(); await ready('And another thing ZQTURN2 @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st()), nm()])"
    T 'RPL1 Same file: a memory-derived turn is replayed in the conversation' "$r posts=$(@(Posts).Count)" ($r -eq '["complete",4]' -and @(Posts).Count -eq 2 -and (Body-Has 'ZQTURN1'))
    $r = J "$Y return JSON.stringify(await pick(MF, false))"
    Mock-Reset
    $r2 = J "$Y await toInput(); await ready('Third question ZQTURN3 @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st()), nm(), aiChat.conv.messages.filter(m => /ZQTURN1|ZQTURN2/.test(m.text)).length])"
    T 'RPL2 The file chosen again (new association): earlier memory-derived turns are not replayed; they stay in the history display' "$r | $r2 posts=$(@(Posts).Count)" ($r -match '^\[true,true,"ready"' -and $r2 -eq '["complete",6,2]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQTURN1') -and -not (Body-Has 'ZQTURN2') -and (Body-Has 'ZQTURN3'))
    Mock-Reset
    $r = J "$Y await newChat(); await fresh(); await ready('Roses once more ZQD1 @hello'); await enter(); const a = await memOn(false); await toInput(); await ready('Next one ZQD2 @hello'); const b = memSrc().length; await enter(); return JSON.stringify([a[0], b, (last() ? last().state : 'held: ' + st())])"
    T 'RPL3 Memory turned off: no memory, and the earlier memory-derived turn is not replayed' "$r posts=$(@(Posts).Count)" ($r -eq '[false,0,"complete"]' -and @(Posts).Count -eq 2 -and -not (Body-Has 'ZQD1') -and (Body-Has 'ZQD2') -and -not (Body-Has 'ZQCORE'))
    $r = J "$Y await aiChat.saveChain; const c = aiChat.conv.id; let ok; try { await invoke('cmd_ai_history_delete', { id: c }); ok = 'deleted'; } catch (e) { ok = String(e); } return JSON.stringify([ok, (await invoke('cmd_ai_history_list', { query: 'ZQD1' })).conversations.length])"
    T 'RPL3 Local history with memory-derived turns can still be deleted' $r ($r -eq '["deleted",0]')
    $r = J "$Y return JSON.stringify(await memOn(true))"
    Mock-Reset
    $r = J "$Y await newChat(); await fresh(); await ready('Roses for the web ZQW1 @hello'); await enter(); await webOn(); await ready('Search this @web'); const a = [acCtxItems().items.some(i => i.kind === 'memory'), memSrc().length]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st()), !!last().webSearch])"
    T 'RPL4 Web search: no memory, and the earlier memory-derived turn is left out' "$r posts=$(@(Posts).Count)" ($r -eq '[false,0,"complete",true]' -and @(Posts).Count -eq 2 -and -not (Body-Has 'ZQW1') -and -not (Body-Has 'ZQCORE'))
    Mock-Reset
    $r = J "$Y await webOff(); await newChat(); await fresh(); await ready('Roses to regenerate ZQR1 @hello'); await enter(); const n0 = nm(); acRegenerate(); await pause(900); await idle(); await pause(400); return JSON.stringify([nm() === n0, (last() ? last().state : 'held: ' + st())])"
    $p1 = @(Posts).Count; $rg1 = (Body-Has 'ZQCORE') -and (Body-Has 'ZQR1')
    $r2 = J "$Y await memOn(false); await toInput(); acRegenerate(); await pause(900); await idle(); return JSON.stringify([st().includes('changed since this message was sent'), (last() ? last().state : 'held: ' + st())])"
    $p2 = @(Posts).Count
    [void](J "$Y await memOn(true); await toInput(); await pause(300); return 1")
    $t = [IO.File]::ReadAllText($MF, $enc).Replace('ZQCORE I am', 'ZQREGENMOD ZQCORE I am')
    [IO.File]::WriteAllText($MF, $t, $enc)
    $r3 = J "$Y acRegenerate(); await pause(900); await idle(); return JSON.stringify([st().includes('changed since this message was sent'), (last() ? last().state : 'held: ' + st())])"
    T 'RPL5 Regenerate: sent again with memory as it was; held with zero requests after memory is turned off, or after the file changes' "$r | $r2 | $r3 posts=$p1/$p2/$(@(Posts).Count)" ($r -eq '[true,"complete"]' -and $p1 -eq 2 -and $rg1 -and $r2 -eq '[true,"complete"]' -and $p2 -eq 2 -and $r3 -eq '[true,"complete"]' -and @(Posts).Count -eq 2)

    # --- Aliases: automatic Vault search, explicit attachment, consent, dedup, Web ---
    $r = J "$Y await pick(MV, false); const a = await memOn(false); return JSON.stringify([a[0], await root(V2)])"
    Mock-Reset
    $r2 = J "$Y await newChat(); await fresh(); await vask('What does my vault say about orchard pruning? @hello'); const f = acCtx.search.found.map(x => x.rel); await enter(); return JSON.stringify([f.length > 0, f.some(x => /memory-v\.md$/i.test(x)), (last() ? last().state : 'held: ' + st())])"
    T 'ALS1 The memory file is left out of automatic Vault search, even with memory off' "$r | $r2 posts=$(@(Posts).Count)" ($r -eq '[false,"ok"]' -and $r2 -eq '[true,false,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQVMEM'))
    [void](J "$Y await memOn(true); return 1")
    Mock-Reset
    $r = J "$Y await newChat(); await docTab(MV); await panel(); await fresh(); await setMode('document'); await ready('Summarize this document @hello'); showList(); const a = [mshown(), (typeof comp().memoryConfirm === 'string' && comp().memoryConfirm.length > 0), /your memory file/.test(listText()), skipped()]; await enter(); return JSON.stringify([...a, nm(), st()])"
    T 'ALS2 The memory file open as the current document: marked as the memory file; Send held for consent; zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,true,"Memory: The memory file is already attached: it is sent once\.",0,"This attachment is your memory file\.' -and @(Posts).Count -eq 0)
    $r = J "$Y E('ai-ctx-memallow').click(); await pause(900); const a = [mshown(), !!acCtx.draft.memoryOk]; await enter(); const u = lastUser(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st()), (u.sources || []).map(s => s.kind + ':' + !!s.memory)])"
    T 'ALS2 Allow for this message: sent once, tagged as the memory file (data); memory excerpts not added twice' "$r posts=$(@(Posts).Count) n=$(Body-Count 'ZQVMEMCORE')" ($r -eq '[false,true,"complete",["editor:true"]]' -and @(Posts).Count -eq 1 -and (Body-Count 'ZQVMEMCORE') -eq 1 -and (Body-Has "this is the user's memory file"))
    Mock-Reset
    $r = J "$Y await setMode('document'); await ready('Summarize it again @hello'); const a = [mshown(), !!acCtx.draft.memoryOk]; await enter(); return JSON.stringify([...a, st().includes('memory file')])"
    T 'ALS3 Consent is for one message: the next draft asks again; zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,false,true]' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Y await setMode('none'); await memOn(false); await toInput(); await ready('Anything else? ZQAFTER @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'ALS4 After memory is turned off, the turn that carried the memory file is not replayed' "$r posts=$(@(Posts).Count)" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQVMEM') -and (Body-Has 'ZQAFTER'))
    [void](J "$Y await memOn(true); return 1")
    Mock-Reset
    $r = J "$Y await newChat(); await docTab(MV); await panel(); await fresh(); await webOn(); await setMode('document'); await ready('Look this up @web'); const a = [acCtx.note]; await enter(); return JSON.stringify([...a, nm(), st()])"
    T 'ALS5 Web search with the memory file as the current document: refused, zero requests' "$r posts=$(@(Posts).Count)" ($r -match 'aren.t sent with a web search' -and $r -match ',0,' -and @(Posts).Count -eq 0)
    Mock-Reset
    $r = J "$Y await webOff(); await setMode('auto'); await docTab(MV); await pause(300); const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; const d = getActive(); const it = acCtxEditorItem(d, 'document', d.content); let sc = { mode: 'document', doc: d.id, memoryConfirmed: '' }; let prep = ''; try { const p1 = await invoke('cmd_ai_context_prepare', { items: [it], scope: sc, conversationId: 'zq-mem-ipc', draft: 'zqmem1' }); sc = { ...sc, memoryConfirmed: p1.memoryConfirm || '' }; prep = (await invoke('cmd_ai_context_prepare', { items: [it], scope: sc, conversationId: 'zq-mem-ipc', draft: 'zqmem1' })).prep || ''; } catch (e) { prep = 'ERR ' + e; } let w; try { await invoke('cmd_ai_chat_start', { conversationId: 'zq-mem-ipc', turns: [{ role: 'user', text: 'x @hello', web: true }], context: [it], scope: sc, prepared: prep, editIntent: false, webSearch: true, draft: 'zqmem1', onEvent: ch }); w = 'ALLOWED'; } catch (e) { w = String(e); } return JSON.stringify([prep.length > 0 && !prep.startsWith('ERR'), w])"
    T 'ALS5 The backend refuses the memory file with Web (direct call), zero requests' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,".*aren.t sent with a web search' -and @(Posts).Count -eq 0)

    # ================= Codex Stage 3 findings: re-review cases =================
    $memLedger = "$data\ai-memory-ledger.json"
    function MemLedger-Text { if (Test-Path $memLedger) { Get-Content $memLedger -Raw -Encoding UTF8 } else { '' } }

    # --- Finding 4: an Extended heading nested inside Core is relevance-gated ---
    W "$MD\nested.md" "# Core`r`n`r`nZQNCORE core text`r`n`r`n## Extended`r`n`r`n### Boats`r`n`r`nZQNESTED keel sloop rigging`r`n`r`n## Habits`r`n`r`nZQNHAB tea at four`r`n`r`n$fence`r`n## Extended`r`nZQNFENCE fenced text stays in Core`r`n$fence`r`n`r`n# Extended`r`n`r`n## Garden`r`n`r`nZQNGARD basil`r`n"
    $r = J "$Y await webOff(); return JSON.stringify(await pick(MD + '\\nested.md', false))"
    Mock-Reset
    $r2 = J "$Y await newChat(); await fresh(); await setMode('auto'); await ready('What is the capital of Peru? @hello'); const a = memSrc(); await enter(); return JSON.stringify([a, (last() ? last().state : 'held: ' + st())])"
    T 'NEST1 Unrelated message: Core (with its fenced text and later sections) only; the nested Extended sentinel is absent' "$r | $r2 posts=$(@(Posts).Count)" ($r -match '^\[true,true,"ready"' -and $r2 -eq '[["Memory: Core"],"complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQNCORE') -and (Body-Has 'ZQNHAB') -and (Body-Has 'ZQNFENCE') -and -not (Body-Has 'ZQNESTED') -and -not (Body-Has 'ZQNGARD'))
    Mock-Reset
    $r = J "$Y await newChat(); await fresh(); await ready('Which keel rigging for my sloop? @hello'); const a = memSrc(); await enter(); return JSON.stringify([a, (last() ? last().state : 'held: ' + st())])"
    T 'NEST2 Relevant message: the nested Extended section is sent (once), as an Extended excerpt' "$r posts=$(@(Posts).Count) n=$(Body-Count 'ZQNESTED')" ($r -match '^\[\["Memory: Core","Memory: Extended › Boats"\],"complete"\]$' -and @(Posts).Count -eq 1 -and (Body-Count 'ZQNESTED') -eq 1)

    # --- Finding 2: citations bound to their association; consent bound to draft and file ---
    $r = J "$Y await pick(MV, false); return 1"
    Mock-Reset
    $r = J "$Y await newChat(); await fresh(); await setMode('auto'); await ready('Orchard pruning plans? @hello'); await enter(); await aiChat.saveChain; const s = (lastUser().sources || []).find(x => x.kind === 'memory'); window.__zqcite = s; const tagOk = !!s && /^[0-9a-f]{16}$/.test(s.memoryTag || ''); await acOpenSource(s); await pause(800); const g = getActive(); return JSON.stringify([tagOk, !!(g && g.path && samePath(g.path, MV))])"
    $h = Hist-Text
    T 'CIT1 A memory citation records its association tag (no path) and opens the file it came from' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true]' -and $h -match '"memoryTag":"[0-9a-f]{16}"')
    $r = J "$Y await pick(MD + '\\memory2.md', false); const B = MD + '\\memory2.md'; const nB = () => docs.filter(d => d.path && samePath(d.path, B)).length; const a = nB(); await acOpenSource(window.__zqcite); await pause(800); await acOpenSource({ kind: 'memory', label: 'S1', name: 'Memory: Core', memory: true }); await pause(800); return JSON.stringify([a, nB(), !samePath(getActive().path || '', B)])"
    T 'CIT2 After reassociation to file B: the old citation (and an untagged one) is unavailable and never opens B' $r ($r -eq '[0,0,true]')
    [void](J "$Y await pick(MV, false); return 1")
    Mock-Reset
    $r = J "$Y await newChat(); await docTab(MV); await panel(); await fresh(); await setMode('document'); await ready('Summarize this document @hello'); const t1 = comp().memoryConfirm; E('ai-ctx-memallow').click(); await pause(900); window.__zqd = acCtx.draft.id; window.__zqtok = t1; window.__zqold = { items: acCtx.shownItems, scope: acCtx.shownScope, prep: acCtx.prep }; return JSON.stringify([typeof t1 === 'string' && t1.length > 0, mshown(), acCtx.draft.memoryOk === t1, !!acCtx.prep])"
    $r2 = J "$Y await pick(MD + '\\memory2.md', false); await docTab(MD + '\\memory2.md'); await panel(); await setMode('document'); await toInput(); await acCtxPrepare(); await pause(300); const a = [acCtx.draft.id === window.__zqd, acCtx.draft.memoryOk === window.__zqtok, mshown(), !!comp().memoryConfirm && comp().memoryConfirm !== window.__zqtok]; await enter(); return JSON.stringify([...a, nm(), st()])"
    # v2.4.0 Stage 4B: choosing another memory file now also voids the draft's consent in the composer
    # (position 2 is false); the backend's refusal of A's token is checked directly below.
    T 'CON1 File A allowed, memory reassociated to file B in the same draft: B needs its own consent; Send held; zero requests' "$r | $r2 posts=$(@(Posts).Count)" ($r -eq '[true,false,true,true]' -and $r2 -match '^\[true,false,true,true,0,"This attachment is your memory file\.' -and @(Posts).Count -eq 0)
    $r = J "$Y const B = getActive(); const it = acCtxEditorItem(B, 'document', B.content); const sc = { mode: 'document', doc: B.id, memoryConfirmed: window.__zqtok }; const p = await invoke('cmd_ai_context_prepare', { items: [it], scope: sc, conversationId: aiChat.conv.id, draft: window.__zqd }); const ch = new window.__TAURI__.core.Channel(); ch.onmessage = () => {}; const out = [!!p.memoryConfirm && p.memoryConfirm !== window.__zqtok, !p.prep]; for (const args of [{ context: [it], scope: sc, prepared: p.prep || '' }, { context: window.__zqold.items, scope: window.__zqold.scope, prepared: window.__zqold.prep }]) { try { await invoke('cmd_ai_chat_start', { conversationId: aiChat.conv.id, turns: [{ role: 'user', text: 'Summarize this document @hello' }], editIntent: false, webSearch: false, draft: window.__zqd, onEvent: ch, ...args }); out.push('ALLOWED'); } catch (e) { out.push(/invalid args/.test(String(e)) ? 'BADARGS' : 'refused'); } } return JSON.stringify(out)"
    T 'CON1 Backend (direct calls): A''s consent token does not cover B, and A''s old preparation is refused; zero requests' "$r posts=$(@(Posts).Count)" ($r -eq '[true,true,"refused","refused"]' -and @(Posts).Count -eq 0)

    # --- Finding 1: the replay boundary doesn't depend on the provenance history carries ---
    $r = J "$Y await pick(MV, false); await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Tamper one ZQT1 @hello'); await enter(); await ready('Tamper two ZQT2 @hello'); await enter(); await aiChat.saveChain; const ms = aiChat.conv.messages; return JSON.stringify([aiChat.conv.id, ms.length, ms.map(x => x.prov && (x.prov.user || x.prov.reply || x.prov).k ? 'k' : (x.prov ? 'n' : '-')).join('')])"
    $cid = ($r | ConvertFrom-Json)[0]
    $ml0 = MemLedger-Text
    T 'LED1 Two memory-derived exchanges (direct, then inherited); the memory ledger holds MACs only' "$r ledger=$($ml0.Length)" ($r -match '^\[".+",4,"kkkk"\]$' -and $ml0.Length -gt 0 -and -not $ml0.Contains('ZQ') -and -not $ml0.Contains($cid) -and -not $ml0.Contains('Tamper'))
    Stop-App
    $hj = [IO.File]::ReadAllText($hist, $enc) | ConvertFrom-Json
    $cv = @($hj.conversations | Where-Object { $_.id -eq $cid })[0]
    $ms = @($cv.messages)
    foreach ($i in 0, 1) { [void]$ms[$i].PSObject.Properties.Remove('prov') }
    foreach ($i in 2, 3) { if ($ms[$i].prov) { $ms[$i].prov.k = ''; $ms[$i].prov.c = 'n' } }
    [IO.File]::WriteAllText($hist, ($hj | ConvertTo-Json -Depth 40 -Compress), $enc)
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$Y await panel(); await acOpenConversation('$cid'); await pause(800); const ms = aiChat.conv.messages; return JSON.stringify([ms.length, ms.map(x => x.prov ? (x.prov.k ? 'k' : 'n') : '-').join(''), ms.filter(m => /ZQT1|ZQT2/.test(m.text)).length])"
    T 'LED2 Reopened after provenance was stripped (exchange 1) and altered (exchange 2): history still shows them' $r ($r -eq '[4,"--nn",2]')
    Mock-Reset
    $r = J "$Y await toInput(); await ready('Same file still ZQT5 @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'LED3 Same file, memory on: tampered exchanges are never trusted (left out); the new message goes' "$r posts=$(@(Posts).Count)" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQT1') -and -not (Body-Has 'ZQT2') -and (Body-Has 'ZQT5'))
    Mock-Reset
    $r = J "$Y const m = await memOn(false); await toInput(); await ready('After tamper ZQT3 @hello'); await enter(); return JSON.stringify([m[0], (last() ? last().state : 'held: ' + st())])"
    T 'LED4 Memory off, Send: no direct or inherited memory exchange (stripped or altered), nothing from the file' "$r posts=$(@(Posts).Count)" ($r -eq '[false,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQT1') -and -not (Body-Has 'ZQT2') -and -not (Body-Has 'ZQT5') -and -not (Body-Has 'ZQVMEM') -and (Body-Has 'ZQT3'))
    Mock-Reset
    $r = J "$Y const n0 = nm(); acRegenerate(); await pause(900); await idle(); await pause(400); return JSON.stringify([nm() === n0, (last() ? last().state : 'held: ' + st())])"
    T 'LED5 Memory off, Regenerate: the same exchanges stay out' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQT1') -and -not (Body-Has 'ZQT2') -and -not (Body-Has 'ZQT5') -and (Body-Has 'ZQT3'))
    Mock-Reset
    $r = J "$Y await toInput(); await webOn(); await ready('Search the tampered chat @web'); await enter(); const x = [(last() ? last().state : 'held: ' + st()), !!last().webSearch]; await webOff(); return JSON.stringify(x)"
    T 'LED6 Web: the same exchanges stay out' "$r posts=$(@(Posts).Count)" ($r -eq '["complete",true]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQT1') -and -not (Body-Has 'ZQT2') -and -not (Body-Has 'ZQT5'))
    Mock-Reset
    $r = J "$Y await memOn(true); const p = await pick(MV, false); await panel(); await toInput(); await ready('Reassociated ZQT4 @hello'); await enter(); return JSON.stringify([p[0], (last() ? last().state : 'held: ' + st())])"
    T 'LED7 Memory on again with a new association of the file: the restricted exchanges stay out' "$r posts=$(@(Posts).Count)" ($r -eq '[true,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQT1') -and -not (Body-Has 'ZQT2') -and -not (Body-Has 'ZQT5') -and (Body-Has 'ZQT4'))
    Mock-Reset
    $r = J "$Y await memOn(false); await toInput(); await ready('Tamper one ZQT1 retyped @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'LED8 Text the user types into a fresh draft is sent as the new message' "$r posts=$(@(Posts).Count)" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQT1 retyped') -and -not (Body-Has 'ZQT2'))
    [void](J "$Y await memOn(true); return 1")
    $r = J "$Y await aiChat.saveChain; let ok; try { await invoke('cmd_ai_history_delete', { id: '$cid' }); ok = 'deleted'; } catch (e) { ok = String(e); } return JSON.stringify([ok, (await invoke('cmd_ai_history_list', { query: 'ZQT2' })).conversations.length])"
    T 'LED9 The conversation with the tampered exchanges can still be deleted' $r ($r -eq '["deleted",0]')
    # --- Codex re-review 3: the same reply text in a memory conversation and an ordinary one ---
    Mock-Reset
    $r = J "$Y window.__memWas = aiChat.config.memory.enabled; await memOn(true); await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Memory side ZQXMEM @hello'); await enter(); await aiChat.saveChain; const m = aiChat.conv.messages; return JSON.stringify([aiChat.conv.id, m[1] ? m[1].text : '', (last() ? last().state : 'held'), memSrc().length])"
    $xm = $r | ConvertFrom-Json
    $xr1 = "posts=$(@(Posts).Count) core=$((Body-Has 'ZQCORE') -or (Body-Has 'ZQVMEMCORE'))"
    $r = J "$Y await memOn(false); await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Plain side ZQXPLAIN @hello'); await enter(); await aiChat.saveChain; const m = aiChat.conv.messages; return JSON.stringify([aiChat.conv.id, m[1] ? m[1].text : '', (last() ? last().state : 'held')])"
    $xp = $r | ConvertFrom-Json
    $same = [regex]::Matches($xm[1], '[A-Za-z0-9 .,]{8,}') | Sort-Object Length -Descending | Select-Object -First 1
    $probe = if ($same) { $same.Value.Substring(0, [Math]::Min(24, $same.Value.Length)) } else { '' }
    T 'XR1 Memory and ordinary exchanges get the same reply text (fixture): the memory one sent with memory, the ordinary one without' "$xr1 same=$($xm[1] -eq $xp[1]) probe='$probe'" ($xm[2] -eq 'complete' -and $xp[2] -eq 'complete' -and $xm[1] -eq $xp[1] -and $probe.Length -ge 8 -and $xr1 -eq 'posts=1 core=True')
    Mock-Reset
    $r = J "$Y await acOpenConversation('$($xp[0])'); await pause(800); await toInput(); await ready('Plain follow ZQXFOLLOW @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'XR2 The ordinary conversation still replays its exchange, the shared reply text included' "$r posts=$(@(Posts).Count) reply=$(Body-Count $probe)" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQXPLAIN') -and (Body-Count $probe) -eq 1 -and (Body-Has 'ZQXFOLLOW'))
    Mock-Reset
    $r = J "$Y await acOpenConversation('$($xm[0])'); await pause(800); await toInput(); await ready('Memory follow ZQXAFTER @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'XR3 With memory off, the memory conversation''s exchange stays out of the request (its reply text too)' "$r posts=$(@(Posts).Count) reply=$(Body-Count $probe)" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQXMEM') -and (Body-Count $probe) -eq 0 -and (Body-Has 'ZQXAFTER'))
    $r = J "$Y await memOn(window.__memWas); return 1"
    # --- Codex re-review: recording is part of admission; a refusal leaves the ledger as it was ---
    function Ledger-Bytes { if (Test-Path $memLedger) { [Convert]::ToBase64String([IO.File]::ReadAllBytes($memLedger)) } else { '' } }
    Mock-Reset
    $r = J "$Y await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Base exchange ZQB1 @hello'); await enter(); await aiChat.saveChain; return JSON.stringify([aiChat.conv.id, (last() ? last().state : 'held')])"
    $cid2 = ($r | ConvertFrom-Json)[0]
    $lb0 = Ledger-Bytes
    Mock-Reset
    $r = J "$Y await toInput(); await ready('Refused send ZQR1 @hello'); await faults('ai-start-refuse'); await enter(); const a = [last().state, E('ai-input').value]; await unfail(); return JSON.stringify(a)"
    T 'ADM1 A memory Send refused at admission (synthetic): zero requests; the ledger is unchanged (byte for byte)' "$r posts=$(@(Posts).Count)" ($r -eq '["error","Refused send ZQR1 @hello"]' -and @(Posts).Count -eq 0 -and (Ledger-Bytes) -eq $lb0)
    $r = J "$Y await toInput(); await acCtxPrepare(); await pause(200); await faults('memory-ledger-write'); await enter(); const a = [last().state, E('ai-input').value, (last().text || last().error || '')]; await unfail(); return JSON.stringify(a)"
    T 'ADM2 The ledger record can''t be saved (synthetic): refused, zero requests, the ledger and the draft unchanged' "$r posts=$(@(Posts).Count)" ($r -match '^\["error","Refused send ZQR1 @hello"' -and @(Posts).Count -eq 0 -and (Ledger-Bytes) -eq $lb0)
    $r = J "$Y await toInput(); await acCtxPrepare(); await pause(200); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'ADM3 The retry is sent exactly once, and the earlier memory exchange is still replayed (same association)' "$r posts=$(@(Posts).Count) n=$(Body-Count 'ZQR1')" ($r -eq '["complete"]' -and @(Posts).Count -eq 1 -and (Body-Count 'ZQR1') -eq 1 -and (Body-Has 'ZQB1') -and (Ledger-Bytes) -ne $lb0)

    # --- Codex re-review: an established memory conversation, provenance stripped, ledger missing ---
    $r = J "$Y await aiChat.saveChain; return 1"
    Stop-App
    $hj = [IO.File]::ReadAllText($hist, $enc) | ConvertFrom-Json
    $ms2 = @(@($hj.conversations | Where-Object { $_.id -eq $cid2 })[0].messages)
    foreach ($m in $ms2) { [void]$m.PSObject.Properties.Remove('prov') }
    [IO.File]::WriteAllText($hist, ($hj | ConvertTo-Json -Depth 40 -Compress), $enc)
    Remove-Item $memLedger
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    Mock-Reset
    $r = J "$Y await memOn(true); await panel(); await acOpenConversation('$cid2'); await pause(800); const ms = aiChat.conv.messages; const a = [ms.length, ms.filter(m => m.prov).length, ms.filter(m => /ZQB1|ZQR1/.test(m.text)).length]; await toInput(); await ready('After loss ZQL3 @hello'); await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st())])"
    $lt = if (Test-Path $memLedger) { [IO.File]::ReadAllText($memLedger, $enc) } else { '' }
    T 'LOST1 Ledger deleted and provenance stripped (memory still chosen): history shows; the unverifiable memory exchanges stay out; the new message goes' "$r posts=$(@(Posts).Count)" ($r -eq '[4,0,2,"complete"]' -and @(Posts).Count -eq 1 -and -not (Body-Has 'ZQB1') -and -not (Body-Has 'ZQR1') -and (Body-Has 'ZQL3'))
    T 'LOST1 The ledger written over the lost one is strict (and holds no text)' "len=$($lt.Length)" ($lt -match '"strict":true' -and -not $lt.Contains('ZQ'))
    Mock-Reset
    $r = J "$Y await memOn(false); await panel(); await newChat(); await fresh(); await setMode('auto'); await ready('Plain one ZQP1 @hello'); await enter(); await toInput(); await ready('Plain two ZQP2 @hello'); await enter(); return JSON.stringify([(last() ? last().state : 'held: ' + st())])"
    T 'LOST2 Ledger lost (strict view), after LOST1 recorded a memory reply with the same text: ordinary chat with intact provenance still replays its own earlier turns' "$r posts=$(@(Posts).Count)" ($r -eq '["complete"]' -and @(Posts).Count -eq 2 -and (Body-Count 'ZQP1') -eq 1 -and (Body-Has 'ZQP2'))
    $r = J "$Y await memOn(true); let ok; try { await invoke('cmd_ai_history_delete', { id: '$cid2' }); ok = 'deleted'; } catch (e) { ok = String(e); } return JSON.stringify([ok, (await invoke('cmd_ai_history_list', { query: 'ZQB1' })).conversations.length])"
    T 'LOST3 That conversation can still be deleted' $r ($r -eq '["deleted",0]')

    # --- Finding 3: Create is validated before anything is written ---
    $prot = "$data\zqmem-protected.md"; $exist = "$MD\memory2.md"; $made = "$MD\zqcreated.md"
    $protJs = $prot.Replace('\', '\\'); $existJs = $exist.Replace('\', '\\'); $madeJs = $made.Replace('\', '\\')
    $exist0 = [IO.File]::ReadAllText($exist, $enc)
    $CR = "const tryCreate = async (p, stale) => { openSettings(); showSettingsTab('ai'); await pause(500); const rev = ai.view.revision; closeSettings(); await pause(200); await faults('memory-pick=' + p); let out; try { await invoke('cmd_ai_memory_pick', { create: true, revision: stale ? rev + 1 : rev }); out = 'CREATED'; } catch (e) { out = String(e); } await unfail(); return out; };"
    $c0 = [IO.File]::ReadAllText($cfg, $enc)
    $r = J "$Y $CR return await tryCreate('$protJs', false)"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE1 Create in the app data folder: refused before writing; no file, configuration unchanged' $r ($r -match "own data folder" -and -not (Test-Path $prot) -and $c1 -eq $c0)
    $r = J "$Y $CR return await tryCreate('$madeJs', true)"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE2 Create with stale settings: refused; no file, configuration unchanged' $r ($r -match 'changed since' -and -not (Test-Path $made) -and $c1 -eq $c0)
    $r = J "$Y $CR return await tryCreate('$existJs', false)"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE3 Create over an existing file: refused; the file and configuration unchanged' $r ($r -match 'already exists' -and [IO.File]::ReadAllText($exist, $enc) -eq $exist0 -and $c1 -eq $c0)
    $r = J "$Y $CR const x = await tryCreate('$madeJs', false); openSettings(); showSettingsTab('ai'); await pause(500); const p = ai.view.config.memory.path; closeSettings(); await pause(200); return JSON.stringify([x, p === '$madeJs'])"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE4 Create a new file: made with the two headings and set as the memory file' $r ($r -eq '["CREATED",true]' -and (Test-Path $made) -and ([IO.File]::ReadAllText($made, $enc) -match '^# Core\r?\n') -and $c1 -ne $c0)
    # Codex re-review: a failure after the exclusive create removes only the file it made.
    $made2 = "$MD\zqcreated2.md"; $made2Js = $made2.Replace('\', '\\')
    $CRX = "const tryX = async (p, extra) => { openSettings(); showSettingsTab('ai'); await pause(500); const rev = ai.view.revision; closeSettings(); await pause(200); await faults('memory-pick=' + p + ',' + extra); let out; try { await invoke('cmd_ai_memory_pick', { create: true, revision: rev }); out = 'CREATED'; } catch (e) { out = String(e); } await unfail(); return out; };"
    $c0 = [IO.File]::ReadAllText($cfg, $enc)
    $r = J "$Y $CRX return await tryX('$made2Js', 'ai-config-write')"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE5 Settings can''t be saved after Create (synthetic): refused; the new file is removed; the old configuration is kept' $r ($r -eq "The AI settings couldn't be saved." -and -not (Test-Path $made2) -and $c1 -eq $c0)
    $r = J "$Y $CRX return await tryX('$made2Js', 'memory-template-write')"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE6 The template can''t be written (synthetic): refused; the new file is removed; configuration unchanged' $r ($r -eq "The memory file couldn't be created." -and -not (Test-Path $made2) -and $c1 -eq $c0)
    $r = J "$Y $CRX return await tryX('$made2Js', 'ai-config-write,memory-create-cleanup')"
    $c1 = [IO.File]::ReadAllText($cfg, $enc)
    T 'CRE7 Cleanup itself fails (synthetic): the error says the new file is still there; configuration unchanged' $r ($r -match "^The AI settings couldn't be saved\. The new file .*zqcreated2\.md couldn't be removed, so it is still there\.$" -and (Test-Path $made2) -and $c1 -eq $c0)
    Remove-Item $made2 -ErrorAction SilentlyContinue
    $r = J "$Y openSettings(); showSettingsTab('ai'); await pause(500); const p = ai.view.config.memory.path; closeSettings(); await pause(200); return JSON.stringify(p === '$madeJs')"
    T 'CRE8 After the refusals the memory file is still the one set by CRE4' $r ($r -eq 'true')

    # --- Storage: no raw memory anywhere ---
    $h = Hist-Text; $l = (Ledger-Text) + (MemLedger-Text); $t = [IO.File]::ReadAllText($cfg, $enc)
    $bad = @('ZQCORE', 'ZQG1', 'ZQSECRET', 'ZQSENTFIN', 'ZQVMEMCORE', 'ZQSAIL', 'ZQUNSAVED', 'ZQNESTED', 'ZQNCORE') | Where-Object { $h.Contains($_) -or $l.Contains($_) -or $t.Contains($_) }
    T 'STO1 Settings, history and usage hold no memory text (names and labels only)' "found=[$($bad -join ',')]" ($bad.Count -eq 0)
    $keyHits = @(Mock-Lines | Where-Object { $_ -match 'key=yes' })
    T 'No request carried the key in its body' "body=$($keyHits.Count)" ($keyHits.Count -eq 0)
    Stop-App

    # ================= End =================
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
