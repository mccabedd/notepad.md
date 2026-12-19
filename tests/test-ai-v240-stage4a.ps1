param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant, v2.4.0 Stage 4A, end to end through the real window: explicit changes to the memory
# file (MEM-09..10) with the applicable SEC-01..05 controls. A clear remember / update / forget
# request, made from the memory file's own tab with memory on and edits allowed, is sent with that
# file alone after per-message consent; the reply can only propose FIND / REPLACE WITH changes to
# it, for review. Apply changes the unsaved tab; only the ordinary Save writes. Checked: incidental
# mentions, missing or unclear targets, Web exclusion, write access, disablement, unsaved tabs,
# removal and No context (all without a provider request), Rust refusals with the composer bypassed,
# malformed and alternate blocks, and Apply after a changed buffer, an external change, lost write
# permission, disablement, reassociation or a closed tab. Needs a test build (features
# ai-fixture,test-hooks); the provider is a fake on this PC. All files are synthetic.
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

$Evidence = $env:NMD_V240S4A_EVIDENCE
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

    # ================= Stage 4A: changes to the memory file (MEM-09/10, SEC-01..05) =================
    $M4 = "$work\mem4"
    $MF4 = "$M4\memory.md"
    $MO4 = "$M4\other.md"
    $PL4 = "$work\plain4.md"
    $mem4Text = "# Core`n`nZQM1 I like tea.`n`n# Extended`n`n## Food`n`nZQM2 vegetarian`n"
    W $MF4 $mem4Text
    W $MO4 "# Core`n`nZQOTHER another memory file`n"
    W $PL4 "# Plain`n`nZQPLAIN ordinary document line`n"
    $MF4js = $MF4.Replace('\', '\\'); $MO4js = $MO4.Replace('\', '\\'); $PL4js = $PL4.Replace('\', '\\')
    function Edit1([string]$find, [string]$repl) { "Proposed:`n`n" + '```nmd-edit S1' + "`n<<<<<<< FIND`n$find`n======= REPLACE WITH`n$repl`n>>>>>>> END`n" + '```' + "`n" }
    function Disk4 { [IO.File]::ReadAllText($MF4, $enc) }
    $RULES = 'The user asked to change their memory file'
    $S4 = "const MF4 = '$MF4js'; const MO4 = '$MO4js'; const PL4 = '$PL4js'; const D4 = () => docs.find(d => d.path && vkey(d.path) === vkey(MF4)); const DP = () => docs.find(d => d.path && vkey(d.path) === vkey(PL4)); const cardOf = (p) => E('ai-log').querySelector('.ai-edit[data-pid=\x22' + p.id + '\x22]'); const btn = (p, a) => { const c = cardOf(p); return c ? c.querySelector('button[data-act=\x22' + a + '\x22]') : null; }; const press = async (p, a) => { const b = btn(p, a); if (!b) return 'no ' + a; b.click(); await until(() => !p.busy, 8000); await pause(300); return 'ok'; }; const tryApply = async (p, d, auto) => { try { await invoke('cmd_ai_edit_apply', { id: p.id, doc: d ? d.id : null, path: d ? d.path || '' : null, text: d ? d.content : null, auto: !!auto }); return 'ALLOWED'; } catch (x) { return String(x); } }; const res = () => acCtxRes(); const mo = () => !E('ai-ctx-memopen-row').hidden; const allow = async () => { E('ai-ctx-memallow').click(); await pause(500); await acCtxPrepare(); await pause(200); }; const props = () => { const m = last(); return m && m.edits ? m.edits.items : []; }; const refusedN = () => { const m = last(); return m && m.edits ? m.edits.refused.length : 0; }; const memTab = async () => { await docTab(MF4); await panel(); }; const clean = async () => { const d = D4(); if (d && d.dirty) { await saveDocGeneric(d); await pause(700); } }; const prep = async (t) => { await memTab(); await fresh(); await setMode('auto'); await ready(t); }; const askMem = async (t) => { await prep(t); const a = [!!res().memEdit, mshown(), E('ai-ctx-memallow').textContent]; await allow(); await enter(); window.__p = props()[0] || null; return a; }; const pinfo = () => { const p = window.__p; return p ? [p.memory === true, p.status, p.kind, p.label] : ['none']; };"
    $Z = "$Y $S4"
    function Held([string]$r) { $r -match 'held' }

    # --- setup: a memory file chosen and on, edits on, approval on ---
    $r = J "$Z return JSON.stringify(await pick(MF4, false))"
    $r2 = J "$Z return JSON.stringify(await memOn(true))"
    $r3 = In-Settings "await setChk('ai-write', true); await setChk('ai-approval', true); return JSON.stringify([ai.view.config.writeEnabled, ai.view.config.approvalRequired])"
    T 'A4-0 Setup: memory4 chosen and on; Allow edits on; Ask before applying on' "$r | $r2 | $r3" ($r -match '^\[(true|false),true,"ready"' -and $r2 -match '^\[true,true,' -and $r3 -eq '[true,true]')
    $h0 = Hash1 $MF4

    # --- incidental mention: no write authority ---
    Mock-Reset
    $r = J "$Z await prep('My memory is terrible lately, any tips? @hello'); const a = [!!res().memEdit, res().mode]; await enter(); return JSON.stringify([...a, (last() ? last().state : 'held: ' + st()), props().length])"
    T 'A4-1 An incidental mention of memory in the memory tab: no change request, no edit rules, no proposals' "$r posts=$(@(Posts).Count)" ($r -match '^\[false,' -and $r -match '"complete",0\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has $RULES))

    # --- missing target: the memory file is not the document in front of you ---
    Reply (Edit1 'ZQM2 vegetarian' "ZQM2 vegetarian`nZQM3 likes jazz")
    Mock-Reset
    $r = J "$Z await docTab(PL4); await panel(); await fresh(); await setMode('auto'); await ready('Remember that I like jazz @r'); const a = [!!res().blocked, !!res().memOpen, mo()]; const n0 = nm(); await enter(); return JSON.stringify([...a, nm() === n0, st()])"
    T 'A4-2 Missing target (another tab active): held, Open memory file offered, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,true,true,"To change your memory file, open it' -and @(Posts).Count -eq 0)
    $r = J "$Z E('ai-ctx-memopen').click(); await pause(1500); await acCtxPrepare(); await pause(300); const a = [getActive() === D4(), !!res().memEdit, mo(), mshown(), E('ai-ctx-memallow').textContent, E('ai-ctx-memconfirm-text').textContent.includes('nothing is written until you save it')]; const n0 = nm(); await enter(); return JSON.stringify([...a, nm() === n0, st()])"
    T 'A4-3 Open memory file: the ordinary editor opens it; the exact grant is shown and needs Allow changes for this message' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,false,true,"Allow changes for this message",true,true,"This message asks to change your memory file' -and @(Posts).Count -eq 0)
    # v2.4.7: the button opens the file in Preview Only (the default), and the request stands in every view, whichever pane was used last.
    $r = J "$Z const out = [layoutMode]; const d = getActive(); for (const v of ['split-ep', 'edit-only', 'preview-only']) { setLayoutMode(v); await pause(250); if (v !== 'edit-only') preview.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })); await acCtxPrepare(); await pause(150); out.push(layoutMode + ':' + acCtx.surface + ':' + !!res().memEdit + ':' + mshown()); } return JSON.stringify([...out, getActive() === d, d.dirty])"
    T 'A4-3b Memory tab in Preview Only, Split (preview used last) and Edit: the request stands in each and still needs Allow; document untouched' "$r posts=$(@(Posts).Count)" ($r -match '^\["preview-only","split-ep:preview:true:true","edit-only:\w+:true:true","preview-only:preview:true:true",true,false\]$' -and @(Posts).Count -eq 0 -and (Hash1 $MF4) -eq $h0)

    # --- Add: proposal, review, Apply to the buffer, Undo; nothing written ---
    Mock-Reset
    $r = J "$Z const a = await askMem('Remember that I like jazz @r'); const p = window.__p; const c = p ? cardOf(p) : null; return JSON.stringify([...a, ...pinfo(), c ? (c.querySelector('.ai-mem-note') || {}).textContent || '' : 'nocard', D4().content.includes('ZQM3'), D4().dirty, !!(p && btn(p, 'ae-apply')), !!(p && btn(p, 'ae-reject'))])"
    T 'A4-4 Add: one request with the memory file alone and the edit rules; a memory proposal for review (not applied), card explains Apply then Save' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h0)" ($r -match '^\[true,true,"Allow changes for this message",true,"pending","edit","S1","This changes your AI memory file\. Apply puts the change in its tab only; nothing is written until you save that tab\.' -and $r -match 'false,false,true,true\]$' -and @(Posts).Count -eq 1 -and (Body-Has $RULES) -and (Body-Has 'ZQM1 I like tea.') -and (Body-Has 'ZQM2 vegetarian') -and -not (Body-Has 'ZQPLAIN') -and (Hash1 $MF4) -eq $h0)
    Keep-Body 'a4-add'
    $r = J "$Z const p = window.__p; await press(p, 'ae-apply'); return JSON.stringify([p.status, D4().content.includes('ZQM2 vegetarian\nZQM3 likes jazz'), D4().dirty, p.note])"
    T 'A4-5 Apply: the change is in the memory tab, unsaved; the note says to save it; disk unchanged' "$r disk=$((Hash1 $MF4) -eq $h0)" ($r -match '^\["applied",true,true,"Applied to your memory file.s tab, .* \(not saved\)\. Save the tab to write it to the file; Undo puts it back\."\]$' -and (Hash1 $MF4) -eq $h0)
    $r = J "$Z const p = window.__p; await press(p, 'ae-undo'); const a = [p.status, D4().content.includes('ZQM3')]; await clean(); return JSON.stringify(a)"
    T 'A4-6 Undo: the tab is put back; disk unchanged' "$r disk=$((Hash1 $MF4) -eq $h0)" ($r -match '^\["undone",false\]$' -and (Hash1 $MF4) -eq $h0)

    # --- Update, then the ordinary Save ---
    Reply (Edit1 'ZQM1 I like tea.' 'ZQM1 I like coffee.')
    Mock-Reset
    $r = J "$Z const a = await askMem('Update my memory file: I now prefer coffee @r'); const p = window.__p; await press(p, 'ae-apply'); return JSON.stringify([...a, ...pinfo(), D4().content.includes('ZQM1 I like coffee.'), D4().dirty])"
    T 'A4-7 Update: proposed, applied to the buffer only' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h0)" ($r -eq '[true,true,"Allow changes for this message",true,"applied","edit","S1",true,true]' -and @(Posts).Count -eq 1 -and (Hash1 $MF4) -eq $h0)
    $r = J "$Z await saveDocGeneric(D4()); await pause(900); const s = await memStatus(); return JSON.stringify([D4().dirty, s[0]])"
    $d = Disk4
    T 'A4-8 Ordinary Save writes it; still your memory file' "$r" ($r -eq '[false,"ready"]' -and $d.Contains('ZQM1 I like coffee.') -and -not $d.Contains('ZQM1 I like tea.'))
    $h1 = Hash1 $MF4

    # --- Forget, then Reject ---
    Reply (Edit1 'ZQM2 vegetarian' '')
    Mock-Reset
    $r = J "$Z const a = await askMem('Remove the vegetarian line from my memory file @r'); const p = window.__p; const c = D4().content; await press(p, 'ae-reject'); const again = await tryApply(p, D4(), false); return JSON.stringify([...a, ...pinfo(), D4().content === c, D4().dirty, again !== 'ALLOWED'])"
    T 'A4-9 Forget: proposed; Reject leaves tab and disk as they were; a rejected proposal cannot be applied' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h1)" ($r -eq '[true,true,"Allow changes for this message",true,"rejected","edit","S1",true,false,true]' -and @(Posts).Count -eq 1 -and (Hash1 $MF4) -eq $h1)

    # --- Stop ---
    Mock-Reset
    $r = J "$Z await prep('Remember that I like jazz @hang'); await allow(); E('ai-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await until(() => last() && last().text && last().text.includes('Waiting'), 10000); await pause(300); aiStop(); await idle(); await pause(400); return JSON.stringify([last().state, props().length, D4().dirty])"
    T 'A4-10 Stop while the answer comes: no proposal, nothing changed' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h1)" ($r -match '^\["(stopped|cancelled|canceled)",0,false\]$' -and @(Posts).Count -eq 1 -and (Hash1 $MF4) -eq $h1)

    # --- unclear and mixed requests are clarified, not sent ---
    Mock-Reset
    $r = J "$Z await prep('Forget that I said that. @r'); const a = [!!res().blocked, !!res().memEdit]; const n0 = nm(); await enter(); const b = [nm() === n0, st()]; await prep('Add the selected text to my memory file @r'); const c = [!!res().blocked, !!res().memEdit]; await enter(); return JSON.stringify([...a, ...b, ...c, st()])"
    T 'A4-11 Ambiguous (forget without naming memory) and mixed (another context named) requests ask, and send nothing' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,false,true,"Do you want something removed from your memory file\?.*",true,false,"A change to your memory file is made with that file alone\.' -and @(Posts).Count -eq 0)

    # --- composer refusals: zero requests ---
    Mock-Reset
    $r = J "$Z await prep('Remember that I like jazz @r'); await webOn(); await acCtxSchedule(); await pause(500); await acCtxPrepare(); const a = [!!res().blocked]; const n0 = nm(); await enter(); const b = [nm() === n0, st()]; await webOff(); return JSON.stringify([...a, ...b])"
    T 'A4-12 Web and a memory change are exclusive: held, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,"A change to your memory file can.t be asked for with a web search' -and @(Posts).Count -eq 0)
    $r0 = In-Settings "await setChk('ai-write', false); return String(ai.view.config.writeEnabled)"
    $r = J "$Z await prep('Remember that I like jazz @r'); const n0 = nm(); await enter(); return JSON.stringify([!!res().blocked, nm() === n0, st()])"
    $r1 = In-Settings "await setChk('ai-write', true); return String(ai.view.config.writeEnabled)"
    T 'A4-13 Allow edits off: held, no request' "$r0 $r $r1 posts=$(@(Posts).Count)" ($r0 -eq 'false' -and $r -match '^\[true,true,"Write access is off in Settings > AI Assistant' -and $r1 -eq 'true' -and @(Posts).Count -eq 0)
    $r = J "$Z await memOn(false); await prep('Remember that I like jazz @r'); const n0 = nm(); await enter(); const a = [!!res().blocked, nm() === n0, st()]; await memOn(true); return JSON.stringify(a)"
    T 'A4-14 Memory off: held, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,"Memory is off\.' -and @(Posts).Count -eq 0)
    # Codex 4A finding 2: unsaved work in the memory tab: the proposal is made against the buffer
    Reply (Edit1 'ZQM2 vegetarian' "ZQM2 vegetarian`nZQM3 likes jazz")
    Mock-Reset
    $r = J "$Z await memTab(); const d = D4(); window.__orig = d.content; editor.value = d.content + 'ZQDIRTY\n'; editor.dispatchEvent(new Event('input')); await pause(300); const pre = d.content; const a = await askMem('Remember that I like jazz @r'); const p = window.__p; if (!p) return JSON.stringify([...a, 'none']); const b = [d.dirty, ...pinfo()]; await press(p, 'ae-apply'); const c = [p.status, d.content.includes('ZQDIRTY'), d.content.includes('ZQM2 vegetarian\nZQM3 likes jazz'), d.dirty]; await press(p, 'ae-undo'); return JSON.stringify([...a, ...b, ...c, p.status, d.content === pre, d.dirty])"
    T 'A4-15 Unsaved work in the memory tab: one request with the buffer; Apply keeps the unsaved work; Undo restores the buffer with it; disk unchanged' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h1)" ($r -eq '[true,true,"Allow changes for this message",true,true,"pending","edit","S1","applied",true,true,true,"undone",true,true]' -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDIRTY') -and (Body-Has $RULES) -and (Hash1 $MF4) -eq $h1 -and -not (Disk4).Contains('ZQDIRTY'))
    Mock-Reset
    $r = J "$Z const d = D4(); const a = await askMem('Remember that I like jazz @r'); const p = window.__p; if (!p) return JSON.stringify([...a, 'none']); await press(p, 'ae-apply'); const b = [p.status, d.dirty, d.content.includes('ZQDIRTY')]; return JSON.stringify([...a, ...b])"
    $mid = (Hash1 $MF4) -eq $h1
    $r2 = J "$Z const d = D4(); await saveDocGeneric(d); await pause(900); const s = await memStatus(); return JSON.stringify([d.dirty, s[0]])"
    $d = Disk4
    $ok = $d.Contains('ZQDIRTY') -and $d.Contains("ZQM2 vegetarian`nZQM3 likes jazz")
    $r3 = J "$Z const d = D4(); await memTab(); editor.value = window.__orig; editor.dispatchEvent(new Event('input')); await pause(300); await clean(); return JSON.stringify([d.dirty, d.content === window.__orig])"
    T 'A4-15b Unsaved work kept through a second Apply; disk unchanged until the explicit Save, which writes both; then put back' "$r | mid=$mid | $r2 | $r3 posts=$(@(Posts).Count)" ($r -eq '[true,true,"Allow changes for this message","applied",true,true]' -and $mid -and @(Posts).Count -eq 1 -and (Body-Has 'ZQDIRTY') -and $r2 -eq '[false,"ready"]' -and $ok -and $r3 -eq '[false,true]' -and -not (Disk4).Contains('ZQDIRTY'))
    # Codex 4A re-review: the prepared grant is sealed with the whole buffer and the disk baseline
    function Fid([string]$p) { ((fsutil file queryfileid $p) -join '').Trim() }
    $STALE = 'The attached context is not the one prepared for this message'
    $CHG = 'The attached context changed since it was shown'
    $G = "$Z const gate = (mut) => { if (!window.__acfs) window.__acfs = acCtxForSend; window.__go = false; window.__ctxok = undefined; acCtxForSend = async () => { const c = await window.__acfs(); window.__ctxok = !!c; if (mut) mut(); await until(() => window.__go, 30000); return c; }; }; const ungate = () => { if (window.__acfs) acCtxForSend = window.__acfs; window.__acfs = null; }; const big = () => { const d = D4(); return window.__orig + 'ZQFILL ' + 'x'.repeat(40000) + '\n'; }; const why = () => { const L = last(); return [!!L.local, L.errorMessage || st()]; }; const setBuf = async (t) => { await memTab(); editor.value = t; editor.dispatchEvent(new Event('input')); await pause(300); };"
    Reply (Edit1 'ZQM2 vegetarian' "ZQM2 vegetarian`nZQM3 likes jazz")
    Mock-Reset
    $h0 = Hash1 $MF4
    $base15 = Disk4
    # 1. Typed past the previewed prefix (the buffer is longer than a preview holds)
    $r = J "$G await memTab(); window.__orig = D4().content; await setBuf(big()); await prep('Remember that I like jazz @r'); await allow(); const it = acCtxItems().items.find(x => x.ref === D4().id); const cut = [it.text.length < D4().content.length, !it.text.includes('ZQTAIL')]; const tail = () => { editor.value = editor.value + 'ZQTAIL\n'; editor.dispatchEvent(new Event('input')); }; gate(tail); const n0 = nm(); enter(); await until(() => window.__ctxok !== undefined); const sent = acCtxItems().items.find(x => x.ref === D4().id); const same = sent.text === it.text; window.__go = true; await idle(); await pause(600); ungate(); return JSON.stringify([...cut, window.__ctxok, same, D4().content.endsWith('ZQTAIL\n'), props().length, ...why()])"
    T 'A4-15c Buffer edited past the previewed prefix after the preview: Send refused before recording, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,true,true,true,0,true,"The attached context is not the one prepared for this message' -and @(Posts).Count -eq 0 -and (Hash1 $MF4) -eq $h0)
    # (the same edit seen by the composer's own check at Send: held there)
    $r = J "$G await prep('Remember that I like jazz @r'); await allow(); editor.value = editor.value + 'ZQTAIL2\n'; editor.dispatchEvent(new Event('input')); const n0 = nm(); await enter(); return JSON.stringify([nm() === n0, st()])"
    T 'A4-15c2 The same edit caught by the composer at Send: held, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,"(The attached context changed since it was shown|The attached context is not the one prepared)' -and @(Posts).Count -eq 0)
    # 2. The file edited in place on disk (same file identity) after the preview
    $r = J "$G await setBuf(window.__orig); await clean(); await prep('Remember that I like jazz @r'); await allow(); gate(null); enter(); await until(() => window.__ctxok !== undefined); return String(window.__ctxok)"
    $fid0 = Fid $MF4
    [IO.File]::WriteAllText($MF4, (Disk4) + "ZQDISK changed in place`n", $enc)
    $fid1 = Fid $MF4
    $r2 = J "$G window.__go = true; await idle(); await pause(600); ungate(); return JSON.stringify([props().length, ...why()])"
    T 'A4-15d Memory file rewritten in place on disk (same identity) after the preview: Send refused before recording, no request' "$r $r2 fid=$($fid0 -eq $fid1) posts=$(@(Posts).Count)" ($r -eq 'true' -and $fid0 -ne '' -and $fid0 -eq $fid1 -and $r2 -match '^\[0,true,"The attached context is not the one prepared for this message' -and @(Posts).Count -eq 0 -and (Disk4).Contains('ZQDISK'))
    # (the composer's own check at Send, re-preparing, sees the new disk baseline: held)
    $r = J "$G await prep('Remember that I like jazz @r'); await allow(); return 'ok'"
    [IO.File]::WriteAllText($MF4, (Disk4) + "ZQDISK2`n", $enc)
    $r2 = J "$G const n0 = nm(); await enter(); return JSON.stringify([nm() === n0, st()])"
    T 'A4-15d2 The same disk edit caught by the composer at Send: held, no request' "$r $r2 fid=$((Fid $MF4) -eq $fid0) posts=$(@(Posts).Count)" ($r -eq 'ok' -and $r2 -match '^\[true,"(The attached context changed since it was shown|The attached context is not the one prepared)' -and (Fid $MF4) -eq $fid0 -and @(Posts).Count -eq 0)
    # 3. Prepared again for the current state: one request; the dirty-buffer Apply / Undo / Save workflow holds
    $r = J "$G await memTab(); await checkExternalChanges(); await pause(600); const d = D4(); const disk = d.content; await setBuf(disk + 'ZQDIRTY2\n'); const pre = d.content; const a = await askMem('Remember that I like jazz @r'); const p = window.__p; if (!p) return JSON.stringify([...a, 'none', st()]); const b = [disk.includes('ZQDISK2'), d.dirty, ...pinfo()]; await press(p, 'ae-apply'); const c = [p.status, d.content.includes('ZQDIRTY2'), d.content.includes('ZQM2 vegetarian\nZQM3 likes jazz'), d.dirty]; await press(p, 'ae-undo'); const u = [p.status, d.content === pre]; const a2 = await askMem('Remember that I like jazz @r'); const p2 = window.__p; if (!p2 || p2 === p) return JSON.stringify([...a, ...b, ...c, ...u, 'none2', st()]); await press(p2, 'ae-apply'); return JSON.stringify([...a, ...b, ...c, ...u, a2[0], p2.status, d.dirty, d.content.includes('ZQDIRTY2')])"
    $mid = -not (Disk4).Contains('ZQDIRTY2')
    $r2 = J "$G const d = D4(); await saveDocGeneric(d); await pause(900); return JSON.stringify([d.dirty])"
    $d = Disk4
    $ok = $d.Contains('ZQDIRTY2') -and $d.Contains("ZQM2 vegetarian`nZQM3 likes jazz") -and $d.Contains('ZQDISK2')
    T 'A4-15e Prepared again for the current state: admitted (one request each); Apply keeps unsaved work, Undo restores it, a second Apply then Save writes both' "$r | mid=$mid | $r2 posts=$(@(Posts).Count)" ($r -eq '[true,true,"Allow changes for this message",true,true,true,"pending","edit","S1","applied",true,true,true,"undone",true,true,"applied",true,true]' -and $mid -and $r2 -eq '[false]' -and $ok -and @(Posts).Count -eq 2 -and (Body-Has 'ZQDIRTY2') -and (Body-Has $RULES))
    # put the memory file and its tab back
    W $MF4 $base15
    $r = J "$G await memTab(); await checkExternalChanges(); await pause(800); const d = D4(); const re = d.content === window.__orig; if (!re) { await setBuf(window.__orig); await clean(); } return JSON.stringify([d.dirty, d.content === window.__orig, re])"
    T 'A4-15f Memory file and its tab put back' "$r disk=$((Disk4) -eq $base15)" ($r -match '^\[false,true,(true|false)\]$' -and (Disk4) -eq $base15)
    $h1 = Hash1 $MF4
    Mock-Reset
    $r = J "$Z await prep('Remember that I like jazz @r'); acCtxDraft().removed.add('editor:' + D4().id); acCtxRender(); await acCtxPrepare(); const n0 = nm(); await enter(); return JSON.stringify([!!res().blocked, nm() === n0, st()])"
    T 'A4-16 The memory file removed from this message: held, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,true,"You removed your memory file from this message' -and @(Posts).Count -eq 0)
    $r = J "$Z await prep('Remember that I like jazz @r'); acCtxSetMode('none', true); await pause(300); await acCtxPrepare(); const a = [!!res().memEdit, res().mode]; return JSON.stringify(a)"
    T 'A4-17 No context for this draft: no change request (memory stays read-only)' $r ($r -eq '[false,"none"]')

    # --- Rust refuses on its own when the composer is bypassed: zero requests ---
    Mock-Reset
    $r = J "$Z const ow = acMemWeb; acMemWeb = () => false; try { await prep('Remember that I like jazz @r'); await webOn(); await acCtxSchedule(); await pause(400); await acCtxPrepare(); await allow(); const n0 = nm(); await enter(); return JSON.stringify([nm() - n0, (last() || {}).state || '', st(), (last() || {}).error || '']); } finally { acMemWeb = ow; await webOff(); }"
    T 'A4-18 Bypassed composer, Web on with a change request: refused by Rust, no request' "$r posts=$(@(Posts).Count)" ($r -match 'web search' -and @(Posts).Count -eq 0)
    $r0 = In-Settings "await setChk('ai-write', false); return String(ai.view.config.writeEnabled)"
    $r = J "$Z const ow = aeWriteOn; aeWriteOn = () => true; try { await prep('Remember that I like jazz @r'); await allow(); await enter(); return JSON.stringify([(last() || {}).state || '', st(), (last() || {}).error || '']); } finally { aeWriteOn = ow; }"
    $r1 = In-Settings "await setChk('ai-write', true); return String(ai.view.config.writeEnabled)"
    T 'A4-19 Bypassed composer, Allow edits off: refused by Rust, no request' "$r0 $r $r1 posts=$(@(Posts).Count)" ($r -match 'Write access is off' -and @(Posts).Count -eq 0)
    $r = J "$Z await memOn(false); aiChat.config.memory.enabled = true; try { await prep('Remember that I like jazz @r'); const a = [!!res().memEdit]; await allow(); await enter(); return JSON.stringify([...a, (last() || {}).state || '', st(), (last() || {}).error || '']); } finally { await memOn(true); }"
    T 'A4-20 Bypassed composer, memory off in Rust: refused, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,' -and $r -match 'Memory is off, or no memory file is chosen|memory file can.t be changed|isn.t on' -and @(Posts).Count -eq 0)
    $r = J "$Z const om = acMemRes; acMemRes = (mi) => mi.note ? om(mi) : ({ mode: 'document', why: 'memory-add', memEdit: true, op: 'add' }); try { await docTab(PL4); await panel(); await fresh(); await setMode('auto'); await ready('Remember that I like jazz @r'); const a = [!!res().memEdit, mshown()]; await enter(); return JSON.stringify([...a, (last() || {}).state || '', st(), (last() || {}).error || '']); } finally { acMemRes = om; }"
    T 'A4-21 Bypassed composer, another file as the target: refused by Rust, no request' "$r posts=$(@(Posts).Count)" ($r -match '^\[true,false,' -and $r -match 'open it in a tab and send the request from there' -and @(Posts).Count -eq 0)

    # --- malformed and alternate proposals in a memory reply ---
    Reply ("Here:`n`n" + '```nmd-new' + "`nname: ZQNEW.md`n# ZQNEW note`n" + '```' + "`n`n" + '```nmd-edit S2' + "`n<<<<<<< FIND`nZQPLAIN ordinary document line`n======= REPLACE WITH`nPWNED`n>>>>>>> END`n" + '```' + "`n`n" + '```nmd-replace S1' + "`nPWNED whole file`n" + '```' + "`n`n" + '```nmd-edit S1' + "`n<<<<<<< FIND`nZQNOTTHERE`n======= REPLACE WITH`nPWNED`n>>>>>>> END`n" + '```' + "`n")
    Mock-Reset
    $r = J "$Z const a = await askMem('Remember that I like jazz @r'); return JSON.stringify([...a, props().length, refusedN(), D4().content.includes('PWNED'), docs.some(d => d.content && d.content.includes('ZQNEW'))])"
    T 'A4-22 Malformed and alternate blocks (new note, another source, whole-file replace, FIND not found): all refused, nothing changed' "$r posts=$(@(Posts).Count) disk=$((Hash1 $MF4) -eq $h1)" ($r -match '^\[true,true,"Allow changes for this message",0,4,false,false\]$' -and @(Posts).Count -eq 1 -and (Hash1 $MF4) -eq $h1)
    Reply ((Edit1 'ZQM2 vegetarian' "ZQM2 vegetarian`nZQM3 likes jazz") + "`n" + '```nmd-new' + "`nname: ZQNEW2.md`n# ZQNEW2`n" + '```' + "`n")
    Mock-Reset
    $r = J "$Z await askMem('Remember that I like jazz @r'); return JSON.stringify([props().length, refusedN(), ...pinfo()])"
    T 'A4-23 A memory reply with a valid change and a new note: only the memory change is offered' "$r" ($r -eq '[1,1,true,"pending","edit","S1"]')

    # --- generic edit authority cannot target the memory file; ordinary edits still work ---
    Reply (Edit1 'ZQM1 I like coffee.' 'ZQM1 PWNED')
    Mock-Reset
    $r = J "$Z await memTab(); await fresh(); if (!aeState.intent) E('ai-edit-intent').click(); await setMode('document'); await ready('Change the first line @r'); if (mshown()) await allow(); await enter(); return JSON.stringify([props().length, refusedN() + (last() && last().edits ? 0 : 0), D4().content.includes('PWNED'), (last() || {}).state])"
    T 'A4-24 Edit with the memory tab attached the ordinary way (no change request): no proposal for the memory file' "$r posts=$(@(Posts).Count)" ($r -match '^\[0,' -and $r -match 'false,"complete"\]$' -and @(Posts).Count -eq 1 -and -not (Body-Has $RULES))
    Reply (Edit1 'ZQPLAIN ordinary document line' 'ZQPLAIN ordinary document line, edited')
    $r = J "$Z await docTab(PL4); await panel(); await fresh(); if (!aeState.intent) E('ai-edit-intent').click(); await setMode('document'); await ready('Edit that line @r'); await enter(); const p = props()[0]; if (!p) return 'none'; await press(p, 'ae-apply'); const a = [p.memory === true, p.status, DP().content.includes('edited')]; await press(p, 'ae-undo'); return JSON.stringify([...a, p.status])"
    T 'A4-25 Ordinary document edits are unchanged (apply, undo)' $r ($r -eq '[false,"applied",true,"undone"]')

    # --- Apply refused when anything changed since the message ---
    Reply (Edit1 'ZQM2 vegetarian' "ZQM2 vegetarian`nZQM3 likes jazz")
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; await memTab(); const d = D4(); const orig = d.content; editor.value = orig + 'ZQTYPED\n'; editor.dispatchEvent(new Event('input')); await pause(300); await press(p, 'ae-apply'); const a = [p.status, d.content.includes('ZQM3')]; editor.value = orig; editor.dispatchEvent(new Event('input')); await pause(300); await clean(); return JSON.stringify(a)"
    T 'A4-26 Apply after the buffer changed: refused' "$r disk=$((Hash1 $MF4) -eq $h1)" ($r -match '^\["(failed|pending)",false\]$' -and (Hash1 $MF4) -eq $h1)
    $r = J "$Z await askMem('Remember that I like jazz @r'); return JSON.stringify(pinfo())"
    $t = Disk4
    [IO.File]::WriteAllText($MF4, $t + "ZQEXT changed outside`n", $enc)
    $r2 = J "$Z const p = window.__p; await checkExternalChanges(); await pause(500); const d = D4(); const c = d.content; await press(p, 'ae-apply'); const a = [p.status, d.content === c, p.note]; d.conflict = null; d.missing = false; removeDoc(d.id); await pause(300); return JSON.stringify(a)"
    [IO.File]::WriteAllText($MF4, $t, $enc)
    T 'A4-27 Apply after the file changed on disk: refused, the tab unchanged' "$r | $r2" ($r -match '"pending"' -and $r2 -match '^\["failed",true,')
    $h1 = Hash1 $MF4
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; await faults('memory-readonly'); await press(p, 'ae-apply'); const a = [p.status, D4().content.includes('ZQM3'), p.note]; await unfail(); return JSON.stringify(a)"
    T 'A4-28 Apply when the file cannot be written (simulated): refused' "$r disk=$((Hash1 $MF4) -eq $h1)" ($r -match '^\["failed",false,.*can.t be written' -and (Hash1 $MF4) -eq $h1)
    $r = J "$Z await askMem('Remember that I like jazz @r'); return JSON.stringify(pinfo())"
    Set-ItemProperty $MF4 -Name IsReadOnly -Value $true
    $r2 = J "$Z const p = window.__p; await press(p, 'ae-apply'); return JSON.stringify([p.status, D4().content.includes('ZQM3'), p.note])"
    Set-ItemProperty $MF4 -Name IsReadOnly -Value $false
    T 'A4-29 Apply when the file became read-only (real attribute): refused' "$r | $r2 disk=$((Hash1 $MF4) -eq $h1)" ($r -match '"pending"' -and $r2 -match '^\["failed",false,.*can.t be written' -and (Hash1 $MF4) -eq $h1)
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; await memOn(false); await press(p, 'ae-apply'); const a = [p.status, D4().content.includes('ZQM3'), p.note]; await memOn(true); return JSON.stringify(a)"
    T 'A4-30 Apply after memory was turned off: refused' "$r" ($r -match '^\["failed",false,.*memory is off')
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; const x = await pick(MO4, false); const y = await pick(MF4, false); await memTab(); await press(p, 'ae-apply'); return JSON.stringify([x[2], y[2], p.status, D4().content.includes('ZQM3'), p.note])"
    T 'A4-31 Apply after the memory file was chosen again (new association): refused' "$r" ($r -match '^\["ready","ready","failed",false,.*a different memory file was chosen')
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; const id = D4().id; await closeTab(id); await pause(400); await press(p, 'ae-apply'); const a = [p.status, p.note]; await memTab(); const again = await tryApply(p, D4(), false); return JSON.stringify([...a, again !== 'ALLOWED', D4().content.includes('ZQM3')])"
    T 'A4-32 Apply after the memory tab was closed: refused, also against the reopened tab' "$r" ($r -match '^\["failed","Not applied: the tab was closed\. .*",true,false\]$')
    $r = J "$Z await askMem('Remember that I like jazz @r'); const p = window.__p; return JSON.stringify([await tryApply(p, D4(), true), p.status, D4().content.includes('ZQM3')])"
    T 'A4-33 Rust never applies a memory change without review (auto refused)' "$r" ($r -match '^\["[^"]*review[^"]*","pending",false\]$')
    $r0 = In-Settings "await setChk('ai-approval', false); return String(ai.view.config.approvalRequired)"
    $r = J "$Z if (!aeState.intent) E('ai-edit-intent').click(); await askMem('Remember that I like jazz @r'); return JSON.stringify([...pinfo(), D4().content.includes('ZQM3'), D4().dirty])"
    $r1 = In-Settings "await setChk('ai-approval', true); return String(ai.view.config.approvalRequired)"
    T 'A4-34 Ask before applying off, Edit on: a memory change still waits for review' "$r0 $r $r1" ($r0 -eq 'false' -and $r -eq '[true,"pending","edit","S1",false,false]' -and $r1 -eq 'true')

    $d = Disk4
    T 'A4-35 Disk: only the explicit Save wrote a change (coffee), nothing else' "len=$($d.Length)" ($d.Contains('ZQM1 I like coffee.') -and $d.Contains('ZQM2 vegetarian') -and -not $d.Contains('ZQM3') -and -not $d.Contains('PWNED') -and -not $d.Contains('ZQDIRTY') -and -not $d.Contains('ZQTYPED') -and -not $d.Contains('ZQEXT'))
    # --- Stage 3 replay restriction holds for a change request: off means the turn is not replayed ---
    Mock-Reset
    $r = J "$Z await askMem('Remember that I like jazz @r'); await aiChat.saveChain; const cid = aiChat.conv.id; await memOn(false); await panel(); await toInput(); await ready('Thanks, anything else? @hello'); await enter(); const a = [aiChat.conv.id === cid, (last() || {}).state || 'held: ' + st()]; await memOn(true); return JSON.stringify(a)"
    $p1 = @(Posts).Count
    T 'A4-36 After memory is turned off, the earlier change request and its reply are not replayed' "$r posts=$p1" ($p1 -eq 2 -and $r -match '^\[true,' -and -not (Body-Has 'ZQM1') -and -not (Body-Has 'ZQM2') -and -not (Body-Has $RULES) -and -not (Body-Has 'Remember that I like jazz'))
    $h = Hist-Text; $l = Ledger-Text
    $hj = $h | ConvertFrom-Json
    $userTxt = (@($hj.conversations | ForEach-Object { $_.messages } | Where-Object { $_.role -eq 'user' }) | ConvertTo-Json -Depth 20 -Compress)
    T 'A4-37 History: messages and their sources keep no memory text (names only); usage none' "hist=$($h.Length)" ($userTxt.Length -gt 0 -and -not $userTxt.Contains('ZQM1') -and -not $userTxt.Contains('ZQM2') -and -not $l.Contains('ZQM'))
    T 'A4-38 plain4.md unchanged on disk' '' ([IO.File]::ReadAllText($PL4, $enc) -eq "# Plain`n`nZQPLAIN ordinary document line`n")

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
