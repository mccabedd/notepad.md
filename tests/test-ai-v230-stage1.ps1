param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant v2.3.0, stage 1 (backlog 001, 002, 003, 004, 005, 007, 010), end to end through the real window.
# Needs a test build (features ai-fixture,test-hooks): the provider hosts are replaced by a fake
# provider on this PC (an HttpListener on 127.0.0.1, given in NOTEPADMD_AI_FIXTURE_URL). No request
# leaves the PC. Files and keys are synthetic.
#   D: model discovery counts and wording, the "Enter prices" route, gpt-6-luna priced (001)
#   S: the status bar's "Estimated usage remaining" (004)
#   T: transcript and header (003, 007)
#   C: composer and Context, layout B (002, 005)
#   R: the custom price fields at DPI 100-200%, three widths, with and without a scrollbar (010)
#   Corrective pass: D06-D10 Enter prices routing, D11 OpenAI cache writes, D12-D17 discovery stop
#   reasons, N the status bar at the 480 px minimum (real window at 100%; 125-200% emulated)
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
$work = "$sp\work-ai230"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$ledger = "$data\ai-usage.json"
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", "$data\ai-history.json", "$data\ai-history.damaged.json", "$data\ai-history.json.tmp", $ledger, "$data\ai-usage.damaged.json", "$data\ai-usage.json.tmp")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
$mockLog = "$work\mock.log"
function Mock-Lines { if (Test-Path $mockLog) { @(Get-Content $mockLog | Where-Object { $_ }) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline }
function Posts { @(Mock-Lines | Where-Object { $_ -match '^POST' }) }

$SENT = 'sk-TESTSENTINEL-v230-stage1-000000000000000'
$enc = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$work\doc.md", "# Test`r`n`r`nSynthetic text only.`r`n", $enc)
# A reply with a long URL, a table and a code block (narrow-width checks).
$LONG = "See https://example.test/" + ('averyveryverylongpathsegment' * 6) + "?q=1`n`n| Column one | Column two | Column three | Column four |`n|---|---|---|---|`n| " + ('cell ' * 12) + "| b | c | d |`n`n" + '```' + "`nfn main() { let a_very_long_identifier_name_for_testing = 1234567890; println!(`"{}`", a_very_long_identifier_name_for_testing); }`n" + '```' + "`n"
[IO.File]::WriteAllText("$work\long.txt", $LONG, $enc)

$port = Get-Random -Minimum 20000 -Maximum 40000
Mock-Reset
$job = Start-Job -ArgumentList $port, $work -ScriptBlock {
    param($port, $work)
    $handler = {
        param($c, $work, $lock)
        $q = $c.Request
        $path = $q.Url.AbsolutePath
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream, [Text.Encoding]::UTF8); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $ms = [regex]::Matches($body, '@([a-z0-9]+)')
        $scen = if ($ms.Count) { $ms[$ms.Count - 1].Groups[1].Value } else { 'hello' }
        [Threading.Monitor]::Enter($lock)
        try { [IO.File]::AppendAllText("$work\mock.log", "$($q.HttpMethod) $path scen=$scen`n") } finally { [Threading.Monitor]::Exit($lock) }
        $r = $c.Response
        if ($path -like '*/models') {
            # 8 entries sent: one repeated, one without an ID; 3 not for chat; and an (undocumented) has_more.
            $j = '{"object":"list","has_more":true,"data":[{"id":"gpt-6-luna"},{"id":"gpt-6-luna"},{"id":""},{"id":"gpt-5-mini"},{"id":"text-embedding-3-small"},{"id":"dall-e-3"},{"id":"whisper-1"},{"id":"gpt-5-nano"}]}'
            # Stopping conditions (corrective pass), chosen by models-mode.txt.
            $mode = if (Test-Path "$work\models-mode.txt") { ([IO.File]::ReadAllText("$work\models-mode.txt")).Trim() } else { '' }
            $qs = $q.Url.Query
            switch ($mode) {
                'complete' { $j = '{"object":"list","has_more":false,"data":[{"id":"gpt-6-luna"},{"id":"gpt-5-mini"}]}' }
                'cap' { $j = '{"object":"list","data":[' + ((0..2002 | ForEach-Object { '{"id":"gpt-m' + $_ + '"}' }) -join ',') + ']}' }
                'cursor' { $j = '{"data":[{"type":"model","id":"claude-a"}],"has_more":true}' }
                'pages' {
                    $n = 0; if ($qs -match 'after_id=p(\d+)') { $n = [int]$Matches[1] + 1 }
                    $j = '{"data":[{"type":"model","id":"p' + $n + '"}],"has_more":true,"last_id":"p' + $n + '"}'
                }
                'failed' {
                    if ($qs -match 'after_id=') { $c.Response.StatusCode = 500; $c.Response.Close(); return }
                    $j = '{"data":[{"type":"model","id":"claude-a"},{"type":"model","id":"claude-a"}],"has_more":true,"last_id":"claude-a"}'
                }
            }
            $b = [Text.Encoding]::UTF8.GetBytes($j)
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
        $Text = { param($t) $j = ConvertTo-Json -InputObject ([string]$t) -Compress; "event: response.output_text.delta`ndata: {`"type`":`"response.output_text.delta`",`"delta`":$j}`n`n" }
        $End = "event: response.completed`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`",`"usage`":{`"input_tokens`":9000,`"input_tokens_details`":{`"cached_tokens`":100},`"output_tokens`":40}}}`n`n"
        try {
            switch ($scen) {
                'hang' { & $W (& $Text 'Waiting'); Start-Sleep -Seconds 40 }
                'long' { & $W (& $Text ([IO.File]::ReadAllText("$work\long.txt", [Text.Encoding]::UTF8))); & $W $End }
                'write' { & $W (& $Text 'Mock reply.'); & $W $End.Replace('{"cached_tokens":100}', '{"cached_tokens":100,"cache_write_tokens":5000}') }
                default { & $W (& $Text 'Mock reply.'); & $W $End }
            }
        } catch {}
        try { $r.Close() } catch {}
    }
    $lock = New-Object object
    $pool = [runspacefactory]::CreateRunspacePool(1, 16)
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
        [void]$ps.AddScript($handler).AddArgument($t.Result).AddArgument($work).AddArgument($lock)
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
$chat = "const E = (id) => document.getElementById(id); const send = async (text) => { const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=20000) => until(() => !aiChat.req, ms); const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(300); } }; const lastEl = () => [...E('ai-log').querySelectorAll('.ai-assistant')].pop(); const ask = async (text) => { await panel(); await send(text); await idle(); await pause(400); return last(); }; const sb = () => E('status-ai-remaining'); const sbState = () => JSON.stringify([sb().classList.contains('hidden'), sb().textContent, sb().classList.contains('warn')]);"
$P = "$wait $set $chat"

function Setup-Ai([string]$prov, [string]$model) {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', '$prov'); if ((ai.view.keys || {})['$prov'] !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', '$model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, c.profiles['$prov'].model, aiChat.on].join('|')"
}
function In-Settings([string]$js) { J "$P openSettings(); showSettingsTab('ai'); await pause(500); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
$ASK = "dialogApi.ask = async (m, o) => true;"

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4

    # ================= S01: AI off =================
    $r = J "$P return sbState()"
    T 'S01 AI off: no remaining-usage figure in the status bar' $r ($r -match '^\[true,"",')

    $r = Setup-Ai 'openai' 'gpt-5-mini'
    T 'Setup: OpenAI with gpt-5-mini (fake provider)' $r ($r -eq 'true|openai|gpt-5-mini|true')

    # ================= D: discovery (001) =================
    $r = In-Settings "await click('ai-refresh'); await pause(300); const mv = ai.models; return JSON.stringify([mv.received, mv.models.length, mv.moreHint, mv.truncated, mv.selection, [...E('ai-model').options].map(o => o.value).filter(Boolean), E('ai-model-status').textContent])"
    T 'D01 The provider sent 8 entries; 6 kept (a repeat and an empty ID left out); has_more is recorded' $r ($r -match '^\[8,6,true,false,')
    T 'D01 Not-for-chat models are hidden from the list (Show all off); chat models are listed' $r ($r -match '"gpt-6-luna"' -and $r -match '"gpt-5-nano"' -and $r -notmatch '"dall-e-3"' -and $r -notmatch '"whisper-1"' -and $r -notmatch '"text-embedding-3-small"')
    T 'D01 The status says what was listed, what was left out and what is hidden, and that more may exist' $r ($r -match '6 models listed' -and $r -match 'the provider sent 8; left out: 1 without a usable ID, 1 repeated' -and $r -match '3 not for chat are hidden; tick Show all' -and $r -match 'has more models than it sent' -and $r -match 'counts cover only what was fetched' -and $r -match 'entered by hand')
    $r = In-Settings "await setChk('ai-show-all', true); const n = [...E('ai-model').options].filter(o => o.value).length; const t = E('ai-model-status').textContent; await setChk('ai-show-all', false); return JSON.stringify([n, t.includes('hidden')])"
    T 'D02 Show all lists every kept model and no longer counts any as hidden' $r ($r -eq '[6,false]')
    # A model not in an incomplete list is "could not be checked", never "not listed / unavailable".
    $r = In-Settings "await setVal('ai-model-manual', 'gpt-zz-unlisted'); E('ai-model-use').click(); await pause(700); await aiLoadModels(); await pause(200); return JSON.stringify([ai.models.selection, E('ai-missing-row').hidden, E('ai-model-status').textContent])"
    T 'D03 With has_more, a model not in the list is unverified (not marked unavailable); manual entry kept' $r ($r -match '^\["(manual|unverified)",true,' -and $r -notmatch 'not in the provider')

    # ===== D12-D17 (corrective pass, fix 4): why discovery stopped, and counts that say what they cover =====
    function Models-Mode([string]$m) { [IO.File]::WriteAllText("$work\models-mode.txt", $m, $enc) }
    $MV = "await click('ai-refresh'); await pause(400); const mv = ai.models; return JSON.stringify([mv.stop, mv.truncated, mv.pages, mv.received, mv.models.length, mv.unusable, mv.duplicates, mv.unexamined, E('ai-model-status').textContent])"
    Models-Mode 'complete'
    $r = In-Settings $MV
    T 'D12 Complete list: stop "complete"; no incomplete warning' $r ($r -match '^\["complete",false,1,2,2,0,0,0,' -and $r -notmatch 'cover only' -and $r -notmatch 'can still be entered by hand' -and $r -notmatch 'left out')
    Models-Mode 'cap'
    $r = In-Settings $MV
    T 'D13 Retention cap: 2,000 kept, 3 not examined, reported as the 2,000-model limit' $r ($r -match '^\["cap",true,1,2003,2000,0,0,3,' -and $r -match '3 not examined after the 2,000-model limit' -and $r -match 'stopped at notepad.md.s limit of 2,000 models' -and $r -match 'counts cover only what was fetched' -and $r -match 'entered by hand')
    $r = In-Settings "await setVal('ai-provider', 'anthropic'); if ((ai.view.keys || {}).anthropic !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } return ai.view.config.provider"
    Models-Mode 'cursor'
    $r = In-Settings $MV
    T 'D14 Broken continuation (has_more, no last_id): stop "cursor", counts cover the one page' $r ($r -match '^\["cursor",true,1,1,1,0,0,0,' -and $r -match 'next-page marker was missing, repeated or unusable' -and $r -match 'counts cover only what was fetched')
    Models-Mode 'pages'
    $r = In-Settings $MV
    T 'D15 Page limit: 20 pages fetched, the provider still had more; stop "pages"' "$r requests=$(@(Mock-Lines | Where-Object { $_ -match '/models' }).Count)" ($r -match '^\["pages",true,20,20,20,0,0,0,' -and $r -match 'stopped after 20 pages')
    Models-Mode 'failed'
    $r = In-Settings $MV
    T 'D16 A later page fails: page 1 kept (a repeat counted apart), the failure reported' $r ($r -match '^\["page_failed",true,1,2,1,0,1,0,' -and $r -match 'Page 2 of the list failed' -and $r -match 'first page is kept' -and $r -match 'left out: 1 repeated')
    $r = In-Settings "await setVal('ai-model-manual', 'claude-zz-unlisted'); E('ai-model-use').click(); await pause(700); await setVal('ai-model-manual', ''); await setVal('ai-model', 'claude-a'); await pause(500); const opts = [...E('ai-model').options].map(o => o.value); await setChk('ai-show-all', true); const all = [...E('ai-model').options].length; await setChk('ai-show-all', false); return JSON.stringify([ai.models.selection, opts.includes('claude-a'), all > 0, E('ai-model-manual') !== null])"
    T 'D17 With an incomplete list, listed models stay selectable; Show all and manual entry remain' $r ($r -match '^\["available",true,true,true\]$')
    Remove-Item "$work\models-mode.txt" -ErrorAction SilentlyContinue
    $r = In-Settings "await setVal('ai-provider', 'openai'); await click('ai-refresh'); return ai.view.config.provider + '|' + ai.models.stop"
    T 'D12-17 back to OpenAI with the default list (has_more: stop "hint")' $r ($r -eq 'openai|hint')

    # D04 v2.3.0 Stage B: an unpriced model is no longer refused. It is sent; its cost is unknown.
    Mock-Reset
    $r = J "$P const m = await ask('Hi'); const b = lastEl().querySelector('button[data-act=rates]'); return JSON.stringify([m.state, (m.cost || {}).kind, m.refused || null, !!b])"
    T 'D04 Stage B: unpriced model: sent (never refused); its cost is unknown; no refusal recorded' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","unknown",null,false]' -and @(Posts).Count -eq 1)

    # ===== D06-D10 (corrective pass, fix 1): Enter prices edits the refused provider and model =====
    $RATES = "const rates = () => JSON.stringify(ai.view.config.rates || []); const cfg = () => [ai.view.config.provider, ai.view.config.profiles.openai.model, ai.view.config.profiles.anthropic.model].join('|'); const enter = async () => { const b = [...E('ai-log').querySelectorAll('button[data-act=rates]')].pop(); b.click(); await pause(900); };"
    $r = In-Settings "await setChk('ai-history', true); await setVal('ai-model-manual', 'gpt-zz-refused'); E('ai-model-use').click(); await pause(700); return [ai.view.config.historyEnabled, ai.view.config.profiles.openai.model].join('|')"
    # Stage B: no new refusals happen, so the refusal is a record saved by an earlier test build.
    Mock-Reset
    $r = J "$P E('ai-new').click(); await pause(300); const c = aiChat.conv; const now = Date.now(); c.messages.push({ id: acId(), role: 'user', text: 'Hi', at: now, state: 'complete' }, { id: acId(), role: 'assistant', text: '', at: now, state: 'error', error: 'price', refused: { provider: 'openai', model: 'gpt-zz-refused' } }); acRenderAll(); await acSave(); await pause(300); const g = await invoke('cmd_ai_history_get', { id: c.id }); const m = g.messages.find(x => x.role === 'assistant'); return JSON.stringify([m.state, m.refused, c.id])"
    $convId = ($r | ConvertFrom-Json)[2]
    T 'D06 An earlier build''s price refusal keeps the provider and exact model it was for (history record; Stage B sends no request)' "$r posts=$(@(Posts).Count)" ($r -match '^\["error",\{"reason":"price","provider":"openai","model":"gpt-zz-refused"\}' -and @(Posts).Count -eq 0)
    # Model switch: the chosen model changes; Enter prices still edits the refused one.
    $r = In-Settings "await setVal('ai-model-manual', 'gpt-zz-other'); E('ai-model-use').click(); await pause(700); return ai.view.config.profiles.openai.model"
    $r = J "$P $RATES const before = rates(); const c0 = cfg(); await enter(); const shown = [E('ai-rates-model').textContent, E('ai-rates-back').hidden, document.activeElement && document.activeElement.id, E('ai-provider').value]; E('ai-rate-in').value = '0.5'; E('ai-rate-cached').value = '0.05'; E('ai-rate-out').value = '2'; E('ai-rate-search').value = ''; E('ai-rates-save').click(); await pause(900); const after = JSON.parse(rates()); const c1 = cfg(); closeSettings(); await pause(300); return JSON.stringify([shown, c0, c1, JSON.parse(before).length, after.map(x => [x.provider, x.model, x.input, x.cachedInput, x.output])])"
    T 'D07 After a model switch, Enter prices opens the refused model (gpt-zz-refused, OpenAI), not the chosen one' $r ($r -match '^\[\["gpt-zz-refused \(OpenAI\)",false,"ai-rate-in","openai"\]')
    T 'D07 Saving changes only that pair; the chosen provider and model are unchanged' $r ($r -match '"openai\|gpt-zz-other\|[^"]*","openai\|gpt-zz-other\|[^"]*"' -and $r -match '\["openai","gpt-zz-refused","0.5","0.05","2"\]' -and $r -notmatch 'gpt-zz-other","0' -and (($r | ConvertFrom-Json)[4].Count -eq ($r | ConvertFrom-Json)[3] + 1))
    # Provider switch: Anthropic chosen; Enter prices still edits OpenAI's gpt-zz-refused.
    $r = In-Settings "await setVal('ai-provider', 'anthropic'); return ai.view.config.provider"
    $r = J "$P $RATES const before = JSON.parse(rates()); const c0 = cfg(); await enter(); const shown = [E('ai-rates-model').textContent, E('ai-rate-in').value, E('ai-provider').value]; E('ai-rate-in').value = '0.75'; E('ai-rates-save').click(); await pause(900); const after = JSON.parse(rates()); const c1 = cfg(); closeSettings(); await pause(300); const same = before.filter(x => !(x.provider === 'openai' && x.model === 'gpt-zz-refused')); const same2 = after.filter(x => !(x.provider === 'openai' && x.model === 'gpt-zz-refused')); return JSON.stringify([shown, c0 === c1, c1.split('|')[0], JSON.stringify(same) === JSON.stringify(same2), after.filter(x => x.model === 'gpt-zz-refused').map(x => [x.provider, x.input])])"
    T 'D08 After a provider switch, Enter prices opens OpenAI gpt-zz-refused with its saved prices; saving changes only that pair' $r ($r -eq '[["gpt-zz-refused (OpenAI)","0.5","anthropic"],true,"anthropic",true,[["openai","0.75"]]]')
    # Opening Settings normally shows the chosen model's prices again (the target isn't sticky).
    $r = In-Settings "return JSON.stringify([E('ai-rates-model').textContent, E('ai-rates-back').hidden])"
    T 'D08 Opening Settings normally shows the chosen provider and model, not the refused one' $r ($r -notmatch 'gpt-zz-refused' -and $r -match ',true\]$')
    # Reopened history: restart the app, open the saved conversation, Enter prices.
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = J "$P $RATES await panel(); await acOpenConversation('$convId'); await pause(500); const m = aiChat.conv.messages.find(x => x.role === 'assistant'); const n = lastEl().querySelector('.ai-note'); const c0 = cfg(); await enter(); const shown = [E('ai-rates-model').textContent, E('ai-rate-in').value]; closeSettings(); await pause(300); return JSON.stringify([m.refused, n ? n.textContent : '', shown, c0 === cfg()])"
    T 'D09 A reopened conversation (after a restart) keeps the pair; Enter prices opens OpenAI gpt-zz-refused while Anthropic stays chosen' $r ($r -match '^\[\{"reason":"price","provider":"openai","model":"gpt-zz-refused"\},"[^"]*gpt-zz-refused[^"]*",' -and $r -match '\["gpt-zz-refused \(OpenAI\)","0.75"\],true\]$')
    # Older records (no pair) and damaged pairs offer no button, so they can't edit the wrong rates.
    $r = J "$P await panel(); const keep = aiChat.conv; const mk = (refused) => ({ id: acId(), role: 'assistant', state: 'error', text: '', errorMessage: 'Not sent: the price of gpt-zz-refused isn\'t known.', refused }); aiChat.conv = { ...acNewConversation(), messages: [mk(undefined), mk({ provider: 'compatible', model: 'x' }), mk({ provider: 'openai', model: '../x y' }), mk({ provider: 'nope', model: 'gpt-5' })] }; acRenderAll(); await pause(200); const n = E('ai-log').querySelectorAll('button[data-act=rates]').length; const notes = E('ai-log').querySelectorAll('.ai-note').length; aiChat.conv = keep; acRenderAll(); return JSON.stringify([n, notes])"
    T 'D10 An older record without a reliable provider and model (or a damaged pair) shows its note but no Enter prices button' $r ($r -eq '[0,4]')
    $r = In-Settings "await setVal('ai-provider', 'openai'); await setChk('ai-history', false); E('ai-new').click(); return ai.view.config.provider"
    # D05 gpt-6-luna has a dated built-in price: it is sent and estimated.
    $r = In-Settings "await setVal('ai-model-manual', ''); await setVal('ai-model', 'gpt-6-luna'); await pause(600); return ai.view.config.profiles.openai.model"
    Mock-Reset
    $r = J "$P const m = await ask('Hi'); return JSON.stringify([m.state, (m.cost || {}).kind, (m.cost || {}).pricing])"
    T 'D05 gpt-6-luna (built-in price checked 2026-12-11) is sent and its cost estimated' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","estimate","built-in 2026-12-11"]' -and @(Posts).Count -eq 1)
    # D11 (fix 3) OpenAI cache writes. Without cache_write_tokens the uncached input is priced as written
    # (100 cached x $0.01 + 8,900 x $0.125 + 40 out x $0.50 per M = 1,134 micro-dollars, rounded up);
    # with 5,000 reported: 3,900 x $0.10 + 100 x $0.01 + 5,000 x $0.125 + 40 x $0.50 = 1,036.
    $r = J "$P const a = await ask('Hi'); const b = await ask('Hi @write'); return JSON.stringify([[a.cost.kind, a.cost.micro], [b.cost.kind, b.cost.micro]])"
    T 'D11 gpt-6-luna cache writes: priced as written when not reported (1134), at the reported count when reported (1036)' $r ($r -eq '[["estimate",1134],["estimate",1036]]')
    $r = J "$P E('ai-new').click(); await pause(300); return aiChat.conv.messages.length"

    # ================= S: status bar (004) =================
    # v2.3.0 Stage B: the active provider's balance, shown only while the AI panel is open.
    $SB = "await panel(); await aiUsageLoad(); await pause(300); return sbState()"
    $r = In-Settings "$ASK E('ai-usage-reset').click(); await pause(800); return 1"
    $r = J "$P $SB"
    T 'S02 Stage B: no balance entered: "Estimated usage remaining: Not configured" (never $0.00), not a warning' $r ($r -eq '[false,"Estimated usage remaining: Not configured",false]')
    $r = In-Settings "await setVal('ai-balance', '10'); return E('ai-balance-err').hidden"
    $r2 = J "$P $SB"
    T 'S03 A $10 balance entered in Settings: "$10.00", two decimals' "$r $r2" ($r -eq 'true' -and $r2 -eq '[false,"Estimated usage remaining: $10.00",false]')
    $r = J "$P await ask('Hi'); await pause(300); const u = await invoke('cmd_ai_usage'); return JSON.stringify([sb().textContent, u.balance.text, u.balance.spent, u.balance.remaining])"
    T 'S03 After a reply the figure is the backend remaining, rounded down to the cent' $r ($r -match '^\["Estimated usage remaining: \$9\.99","\$9\.99",[1-9]\d*,99\d{5}\]$')
    # S04 A reply in progress doesn't change the figure; Stop updates it again (possibly billed: uncertain).
    $r = J "$P await panel(); await send('Wait @hang'); await until(() => last().text && last().text.includes('Waiting'), 10000); await pause(500); const u = await invoke('cmd_ai_usage'); const during = [sb().textContent, u.balance.inFlight]; E('ai-stop').click(); await idle(); await until(() => last().cost, 8000); await pause(800); const u2 = await invoke('cmd_ai_usage'); return JSON.stringify([during, [sb().textContent, u2.balance.inFlight, u2.balance.uncertain, sb().classList.contains('warn')]])"
    T 'S04 During a reply nothing is reserved (one in flight); after Stop the figure is marked as possibly incomplete' $r ($r -match '^\[\["Estimated usage remaining: \$9\.99",1\],\["Estimated usage remaining: ~\$9\.99 \(may be incomplete\)",0,true,true\]\]$')
    # S05 A stale reply (one that comes back after a newer request) doesn't change the figure.
    $r = J "$P sb().textContent = 'SENTINEL'; const p = aiUsageLoad(); ai.usageSeq += 1; await p; await pause(100); const t = sb().textContent; await aiUsageLoad(); return JSON.stringify([t, sb().textContent.startsWith('Estimated usage remaining: ')])"
    T 'S05 A stale usage reply is dropped; the next one updates the figure' $r ($r -eq '["SENTINEL",true]')
    # S06 Entering a new balance (after buying credits) updates it at once and starts again from it.
    $r = In-Settings "await setVal('ai-balance', '5'); return 1"
    $r = J "$P $SB"
    T 'S06 A new balance ($5) is a new starting point: "$5.00", no longer uncertain' $r ($r -eq '[false,"Estimated usage remaining: $5.00",false]')
    # S07 Exhausted ($0 entered, then a reply): $0.00, a warning and the panel note; nothing is blocked.
    $r = In-Settings "await setVal('ai-balance', '0'); return [E('ai-balance-err').hidden, (await invoke('cmd_ai_usage')).balance.baseline].join('|')"
    Mock-Reset
    $r = J "$P E('ai-new').click(); await pause(300); await ask('Hi'); await pause(300); await aiUsageLoad(); await pause(300); const n = E('ai-balance-note'); return JSON.stringify([JSON.parse(sbState()), !n.hidden, n.textContent, last().state])"
    T 'S07 Exhausted: "$0.00 (exhausted)" as a warning, with the note; the message was still sent' "$r posts=$(@(Posts).Count)" ($r -eq '[[false,"Estimated usage remaining: $0.00 (exhausted)",true],true,"Your estimated API balance has been exhausted. Check your provider''s billing page and update your balance in Settings.","complete"]' -and @(Posts).Count -eq 1)
    # S08 Collapsing the panel hides the figure and the note; reopening shows them again.
    $r = J "$P E('ai-close').click(); await pause(400); const a = [JSON.parse(sbState())[0], E('ai-balance-note').hidden]; await panel(); await pause(600); return JSON.stringify([a, JSON.parse(sbState())[0], E('ai-balance-note').hidden])"
    T 'S08 Panel collapsed: figure and note hidden; expanded again: shown' $r ($r -eq '[[true,true],false,false]')
    # S08b Clear usage history keeps the balance (only the history is cleared).
    $r = In-Settings "$ASK E('ai-usage-reset').click(); await pause(800); const u = await invoke('cmd_ai_usage'); return JSON.stringify([u.balance.configured, u.balance.baseline, u.summary.month.requests])"
    T 'S08b Clear usage history keeps the entered balance' $r ($r -eq '[true,0,0]')
    $r = In-Settings "await setVal('ai-balance', ''); return 1"
    # S09 Turning the assistant off hides it.
    $r = In-Settings "await setChk('ai-enabled', false); await pause(300); const a = sbState(); await setChk('ai-enabled', true); await pause(600); return a"
    T 'S09 Turning the AI Assistant off hides the figure' $r ($r -match '^\[true,"",')

    # ================= T: transcript and header (003, 007) =================
    $r = In-Settings "await setVal('ai-model-manual', ''); await setVal('ai-model', 'gpt-6-luna'); await pause(600); return ai.view.config.profiles.openai.model"
    T 'Setup: gpt-6-luna chosen again for the transcript checks' $r ($r -eq 'gpt-6-luna')
    $r = J "$P aiNewConversation(); await pause(200); await ask('Hello there'); const log = E('ai-log'); const vis = log.innerText; const u = log.querySelector('.ai-user'); const a = lastEl(); const ub = u.querySelector('.ai-body').getBoundingClientRect(); const lb = log.getBoundingClientRect(); const ab = a.querySelector('.ai-body').getBoundingClientRect(); const cs = getComputedStyle(log); const inner = lb.width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight) - (log.offsetWidth - log.clientWidth); return JSON.stringify({ text: a.querySelector('.ai-body').textContent, you: /(^|\n)You(\n|$)/.test(vis), asst: /(^|\n)Assistant/.test(vis), model: vis.includes('gpt-6-luna'), cost: !!log.querySelector('.ai-cost'), tokens: /Tokens:|Estimated cost/.test(vis), who: [...log.querySelectorAll('.ai-who')].map(w => w.textContent), whoW: log.querySelector('.ai-who').getBoundingClientRect().width, labels: [u.getAttribute('aria-label'), a.getAttribute('aria-label')], uRight: Math.round(lb.right - parseFloat(cs.paddingRight) - (log.offsetWidth - log.clientWidth) - ub.right), uFrac: ub.width / inner, aFrac: ab.width / inner, acts: [...a.querySelectorAll('.ai-actions button')].map(b => [b.dataset.act, b.getAttribute('aria-label'), b.textContent.trim(), !!b.querySelector('svg')]) })"
    $o = $r | ConvertFrom-Json
    T 'T01 No visible You/Assistant labels, no model name, no per-reply token or cost line' $r ($o.text.Trim() -eq 'Mock reply.' -and -not $o.you -and -not $o.asst -and -not $o.model -and -not $o.cost -and -not $o.tokens)
    T 'T01 Speaker identity stays for screen readers (visually hidden text and labelled messages)' $r ($o.who[0] -eq 'You said:' -and $o.who[1] -eq 'The assistant replied:' -and $o.whoW -le 1 -and $o.labels[0] -eq 'Your message' -and $o.labels[1] -eq 'Assistant reply')
    T 'T02 Your message is a right-aligned bubble (at most 85% wide); the reply is full width' "uRight=$($o.uRight) uFrac=$([math]::Round($o.uFrac,3)) aFrac=$([math]::Round($o.aFrac,3))" ([math]::Abs($o.uRight) -le 1 -and $o.uFrac -le 0.851 -and $o.aFrac -ge 0.98)
    T 'T03 Copy and Regenerate are icon buttons with accessible names and tooltips' $r (@($o.acts).Count -eq 2 -and $o.acts[0][0] -eq 'copy' -and $o.acts[0][1] -eq 'Copy this reply' -and $o.acts[0][2] -eq '' -and $o.acts[0][3] -and $o.acts[1][0] -eq 'regenerate' -and $o.acts[1][2] -eq '' -and $o.acts[1][3])
    $r = J "$P return JSON.stringify(['ai-history-btn', 'ai-new', 'ai-close'].map(id => [id, E(id).getAttribute('aria-label'), E(id).title, E(id).textContent.trim(), !!E(id).querySelector('svg')]))"
    T 'T04 History, New chat and Close are icon buttons with names and tooltips' $r ($r -eq '[["ai-history-btn","History: saved conversations","History: saved conversations","",true],["ai-new","New chat","New chat","",true],["ai-close","Close the AI Assistant","Close the AI Assistant","",true]]')
    $r = J "$P E('ai-history-btn').click(); await pause(400); const p = E('ai-history-btn').getAttribute('aria-pressed'); const h = !E('ai-hist').classList.contains('hidden'); E('ai-history-btn').click(); await pause(300); const n0 = aiChat.conv.messages.length; E('ai-new').click(); await pause(300); return JSON.stringify([p, h, n0 > 0, aiChat.conv.messages.length])"
    T 'T04 History still opens and closes (pressed state); New chat starts an empty conversation' $r ($r -eq '["true",true,true,0]')
    # T05 Long URL, table and code at a narrow panel, in both themes: nothing widens the transcript.
    foreach ($theme in @('light', 'dark')) {
        $r = J "$P themeOverride = '$theme'; applyTheme(); await panel(); E('ai-panel').style.width = '280px'; await pause(200); aiNewConversation(); await pause(200); await ask('Show me @long'); await pause(300); const log = E('ai-log'); const a = lastEl(); const pre = a.querySelector('pre'); const tbl = a.querySelector('table'); const u = log.querySelector('.ai-user .ai-body'); const bg = getComputedStyle(u).backgroundColor; const pbg = getComputedStyle(E('ai-panel')).backgroundColor; return JSON.stringify([log.scrollWidth <= log.clientWidth + 1, !!pre && pre.scrollWidth > pre.clientWidth, !!tbl && tbl.scrollWidth >= tbl.clientWidth, a.getBoundingClientRect().width <= log.clientWidth + 1, bg !== pbg, document.documentElement.getAttribute('data-theme')])"
        T "T05 ($theme) 280px panel: long URL wraps; table and code scroll inside themselves; bubble is distinct from the panel" $r ($r -eq "[true,true,true,true,true,`"$theme`"]")
    }
    $r = J "$P themeOverride = null; applyTheme(); E('ai-panel').style.width = ''; await pause(200); return 1"

    # ================= C: composer and Context, layout B (002, 005) =================
    $r = In-Settings "await setChk('ai-write', true); await setChk('ai-web', true); await pause(300); return JSON.stringify([ai.view.config.writeEnabled, ai.view.config.webSearch])"
    T 'Setup: edits and web search allowed, so the Edit and Web buttons show' $r ($r -eq '[true,true]')
    $r = J "$P await panel(); aiNewConversation(); await pause(200); acCtxSetMode('none', true); await pause(300); const st = E('ai-strip'), bx = E('ai-box'), i = E('ai-input'); const ids = (el) => [...el.querySelectorAll('select,button,textarea')].filter(e => !e.hidden && !e.closest('[hidden]')).map(e => e.id); const sr = st.getBoundingClientRect(), bb = bx.getBoundingClientRect(); const desc = (i.getAttribute('aria-describedby') || '').split(' ').map(id => E(id) && E(id).textContent).join(' '); return JSON.stringify({ strip: ids(st), box: ids(bx), above: sr.bottom <= bb.top + 0.5, ph: i.placeholder, desc, title: i.title, multi: i.tagName, stripH: Math.round(sr.height) })"
    $o = try { $r | ConvertFrom-Json } catch { $null }
    # v2.4.0 Stage 5 (retired UI): the Context drop-down is the paperclip button #ai-ctx-pick; its closed menu is not part of the strip; No context chosen for this draft shows its ✕ (back to Automatic).
    T 'C01 One strip (Context chip, Web, Edit) above the box (text and Send); placeholder "Ask anything…"; key hints are a tooltip and the description' $r (($o.strip -join ',') -eq 'ai-ctx-pick,ai-ctx-unpick,ai-web-toggle,ai-edit-intent' -and ($o.box -join ',') -eq 'ai-input,ai-send' -and $o.above -and $o.ph -eq 'Ask anything…' -and $o.desc -match 'Enter sends\. Shift\+Enter adds a new line\.' -and $o.title -match 'Shift\+Enter' -and $o.multi -eq 'TEXTAREA' -and $o.stripH -le 30)
    $r = J "$P return JSON.stringify(['ai-send', 'ai-stop', 'ai-web-toggle', 'ai-edit-intent'].map(id => [id, E(id).getAttribute('aria-label'), E(id).textContent.trim(), !!E(id).querySelector('svg'), !!E(id).title]))"
    T 'C02 Send, Stop, Web and Edit are icons with accessible names and tooltips, no visible words' $r ($r -eq '[["ai-send","Send","",true,true],["ai-stop","Stop the reply","",true,true],["ai-web-toggle","Web search","",true,true],["ai-edit-intent","Edit","",true,true]]')
    $r = J "$P const r0 = E('ai-send').getBoundingClientRect(); const i = E('ai-input'); i.value = 'Please @hang'; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await until(() => !E('ai-stop').hidden, 5000); const r1 = E('ai-stop').getBoundingClientRect(); const both = !E('ai-send').hidden; E('ai-stop').click(); await idle(); await pause(400); const r2 = E('ai-send').getBoundingClientRect(); const same = (a, b) => Math.abs(a.left - b.left) < 0.5 && Math.abs(a.top - b.top) < 0.5 && Math.abs(a.width - b.width) < 0.5; return JSON.stringify([same(r0, r1), same(r0, r2), both, E('ai-stop').hidden, last().state, document.activeElement.id])"
    T 'C03 Stop takes Send''s exact place while a reply is written (never both); Stop ends it and Send returns' $r ($r -eq '[true,true,false,true,"cancelled","ai-input"]')
    $r = J "$P aiNewConversation(); await pause(200); const i = E('ai-input'); i.value = 'line one'; const ev = new KeyboardEvent('keydown', { key: 'Enter', shiftKey: true, bubbles: true, cancelable: true }); i.dispatchEvent(ev); await pause(300); const kept = [ev.defaultPrevented, !!aiChat.req, i.value]; i.value = ''; return JSON.stringify(kept)"
    T 'C04 Shift+Enter does not send (the new line is left to the text box); Enter sends (C03)' $r ($r -eq '[false,false,"line one"]')
    $r = J "$P const m = E('ai-ctx-pick'); const opts = [...E('ai-ctx-menu').querySelectorAll('[data-mode]')].map(o => o.dataset.mode + '=' + o.firstChild.textContent.trim()); acCtxSetMode('none', true); await pause(300); const none = [E('ai-ctx').offsetParent === null, E('ai-ctx-summary').textContent, m.getAttribute('aria-label'), m.getAttribute('aria-describedby')]; acCtxSetMode('document', true); await pause(800); const doc = [E('ai-ctx').offsetParent !== null, E('ai-ctx-summary').textContent, E('ai-ctx-toggle').hidden, E('ai-ctx-chip').title]; E('ai-ctx-toggle').click(); await pause(400); const it = E('ai-ctx-list').querySelector('.ai-ctx-item'); const pre = it && it.querySelector('pre'); const shown = [it && it.querySelector('.ai-ctx-name').textContent, pre && pre.textContent]; E('ai-ctx-toggle').click(); await pause(200); acCtxSetMode('none', true); await pause(300); return JSON.stringify({ opts, none, doc, shown })"
    $o = try { $r | ConvertFrom-Json } catch { $null }
    # v2.4.0 Stage 5 (retired UI): the modes are the paperclip menu items (Stage 2); Vault search is Automatic.
    T 'C05 The context choices are the paperclip menu (v2.4.0 Stage 2); No context hides the line (the button keeps the line as its description)' $r (($o.opts -join '|') -eq 'auto=Automatic|selection=Selected text|document=Current document|tabs=Open tabs|vaultFiles=Vault files…|none=No context' -and $o.none[0] -eq $true -and $o.none[1] -eq 'Nothing from your documents is sent.' -and $o.none[2] -eq 'Context' -and $o.none[3] -eq 'ai-ctx-summary')
    T 'C05 Current document: the line says what is sent; Show lists the exact text' $r ($o.doc[0] -eq $true -and $o.doc[1] -match '^1 source ready to send' -and $o.doc[2] -eq $false -and $o.doc[3] -match '^Context: 1 source ready to send' -and $o.shown[0] -match 'doc\.md' -and $o.shown[1] -match 'Synthetic text only\.')
    $r = J "$P const w = E('ai-web-toggle'), e = E('ai-edit-intent'); e.click(); await pause(200); const a = [e.getAttribute('aria-pressed'), e.classList.contains('on')]; let b = null; if (w.getAttribute('aria-disabled') !== 'true') { w.click(); await pause(200); b = [w.getAttribute('aria-pressed'), e.getAttribute('aria-pressed'), /recent messages/.test(E('ai-web-desc').textContent), getComputedStyle(E('ai-ctx-chip')).opacity]; w.click(); await pause(200); } else { b = ['unsupported', w.title]; } if (e.getAttribute('aria-pressed') === 'true') e.click(); await pause(200); return JSON.stringify([a, b, w.getAttribute('aria-pressed'), e.getAttribute('aria-pressed'), !E('ai-web-note')])"
    T 'C06 Edit and Web are pressed-state toggles; never both on; the disclosure of what a search sends is in the Web control''s description (Stage C wording, context not dimmed); no permanent note (refinement A)' $r ($r -match '^\[\["true",true\],' -and ($r -match '\["true","false",true,"1"\]' -or $r -match '"unsupported","Web search is not available') -and $r -match ',"false","false",true\]$')
    $r = J "$P const f = [...E('ai-composer').querySelectorAll('select,button,textarea')].filter(e => !e.hidden && !e.closest('[hidden]') && e.tabIndex >= 0).map(e => e.id); return JSON.stringify(f)"
    T 'C07 Keyboard order: Context, Web, Edit, message, Send' $r ($r -eq '["ai-ctx-pick","ai-ctx-unpick","ai-web-toggle","ai-edit-intent","ai-input","ai-send"]')
    foreach ($theme in @('light', 'dark')) {
        foreach ($pw in @(280, 460)) {
            $r = J "$P themeOverride = '$theme'; applyTheme(); await panel(); E('ai-panel').style.width = '${pw}px'; acCtxSetMode('document'); await pause(500); const c = E('ai-composer'); const st = [...E('ai-strip').children].filter(e => !e.hidden && e.offsetParent); const tops = st.map(e => Math.round(e.getBoundingClientRect().top + e.getBoundingClientRect().height / 2)); const oneLine = Math.max(...tops) - Math.min(...tops) <= 2; const cb = c.getBoundingClientRect(); const ib = E('ai-input').getBoundingClientRect(); const out = [...c.querySelectorAll('*')].filter(e => e.offsetParent && (e.getBoundingClientRect().right > cb.right + 0.5 || e.getBoundingClientRect().left < cb.left - 0.5)).length; const sendC = getComputedStyle(E('ai-send')); const r = JSON.stringify([oneLine, out, Math.round(ib.width / cb.width * 100), c.scrollWidth <= c.clientWidth + 1, sendC.color !== sendC.backgroundColor]); acCtxSetMode('none'); await pause(200); return r"
            $o = try { $r | ConvertFrom-Json } catch { $null }
            T "C08 ($theme, ${pw}px panel) strip on one line, nothing outside the composer, text box at least 70% wide" $r ($o[0] -eq $true -and $o[1] -eq 0 -and $o[2] -ge 70 -and $o[3] -eq $true -and $o[4] -eq $true)
        }
    }
    $r = J "$P themeOverride = null; applyTheme(); E('ai-panel').style.width = ''; await pause(200); E('ai-history-btn').click(); await pause(300); const h = [E('ai-composer').offsetParent === null, E('ai-ctx').offsetParent === null]; E('ai-history-btn').click(); await pause(300); return JSON.stringify([h, E('ai-composer').offsetParent !== null])"
    T 'C09 History hides the strip and the box; closing it brings them back' $r ($r -eq '[[true,true],true]')

    # ================= R: custom price fields (010) =================
    # DPI is emulated with the window's device scale (CSS width = physical width / scale).
    $check = "const g = E('ai-rates'); const els = [...g.children].filter(e => e.offsetParent); const rs = els.map(e => e.getBoundingClientRect()); let ov = 0; for (let i = 0; i < rs.length; i++) for (let j = i + 1; j < rs.length; j++) { const a = rs[i], b = rs[j]; if (a.left < b.right - 0.5 && b.left < a.right - 0.5 && a.top < b.bottom - 0.5 && b.top < a.bottom - 0.5) ov++; } const gb = g.getBoundingClientRect(); const out = rs.filter(r => r.right > gb.right + 0.5 || r.left < gb.left - 0.5).length; const ins = [...g.querySelectorAll('input')].map(i => Math.round(i.getBoundingClientRect().width)); const body = E('settings-body'); return JSON.stringify([innerWidth, ov, out, Math.min(...ins), getComputedStyle(g).gridTemplateColumns.split(' ').length, body.scrollHeight > body.clientHeight || getComputedStyle(body).overflowY === 'scroll']);"
    foreach ($scale in @(1, 1.25, 1.5, 1.75, 2)) {
        foreach ($phys in @(800, 1280, 1920)) {
            foreach ($bar in @('scroll', 'hidden')) {
                $w = [int][math]::Floor($phys / $scale)
                [void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = [int][math]::Floor(900 / $scale); deviceScaleFactor = $scale; mobile = $false })
                $r = J "$P openSettings(); showSettingsTab('ai'); await pause(300); E('settings-body').style.overflowY = '$bar'; E('ai-rates').scrollIntoView(); await pause(150); const __r = (() => { $check })(); E('settings-body').style.overflowY = ''; closeSettings(); await pause(150); return __r;"
                $o = $r | ConvertFrom-Json
                T "R01 $([int]($scale * 100))% ${phys}px ($w CSS px) scrollbar=$bar : no overlap, inside the grid, boxes usable" $r ($o[1] -eq 0 -and $o[2] -eq 0 -and $o[3] -ge 48)
            }
        }
    }
    [void](Cdp 'Emulation.clearDeviceMetricsOverride' @{})
    # R02 Values, decimals, validation and saving are unchanged.
    $r = In-Settings "await setVal('ai-model-manual', 'gpt-zz-unlisted'); E('ai-model-use').click(); await pause(700); E('ai-rate-in').value = '0.125'; E('ai-rate-cached').value = '0.0125'; E('ai-rate-out').value = '1.5'; E('ai-rate-search').value = '10'; E('ai-rates-save').click(); await pause(800); return JSON.stringify([E('ai-rates-err').hidden, (ai.view.config.rates || []).map(x => [x.model, x.input, x.cachedInput, x.output, x.searchPer1k])])"
    $r2 = In-Settings "return JSON.stringify([E('ai-rate-in').value, E('ai-rate-cached').value, E('ai-rate-out').value, E('ai-rate-search').value, [...E('ai-rates').querySelectorAll('input')].map(i => i.id)])"
    T 'R02 Prices with decimals save and show again on reopening; tab order is Input, Cached, Output, Web search' "$r $r2" ($r -match '^\[true,' -and $r -match 'gpt-zz-unlisted' -and $r2 -eq '["0.125","0.0125","1.5","10",["ai-rate-in","ai-rate-cached","ai-rate-out","ai-rate-search"]]')
    $r = In-Settings "E('ai-rate-in').value = '1.2.3'; E('ai-rates-save').click(); await pause(800); return JSON.stringify([E('ai-rates-err').hidden, document.activeElement && document.activeElement.id])"
    T 'R03 An invalid price is refused with a message' $r ($r -match '^\[false,')

    # ================= N: the status bar at the 480 px minimum (corrective pass, fix 2) =================
    # A diagnostic (bad JSON), overtype and follow make every status control visible; the AI figure is
    # given known, unknown and exhausted summaries. N01 is the real window at the display's own scale
    # (this PC: 100%); N02 emulates 125-200% at 480 CSS px.
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class Win480 {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int w, int ht, uint f);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
}
"@ -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText("$work\bad.json", "{`"a`": }`r`n", $enc)
    Stop-App
    Start-App $Exe "$work\bad.json"
    Start-Sleep -Seconds 4
    $h = [KB]::MainWin([uint32]$script:proc.Id)
    [void][Win480]::ShowWindow($h, 9)
    $cr = New-Object Win480+RECT; $wr = New-Object Win480+RECT
    [void][Win480]::GetWindowRect($h, [ref]$wr); [void][Win480]::GetClientRect($h, [ref]$cr)
    $frame = ($wr.R - $wr.L) - ($cr.R - $cr.L)
    $NPROBE = @'
const pause = (ms) => new Promise(r => setTimeout(r, ms));
setOvertype(true); const d = getActive(); d.follow = true; updateFollowStatus(); await pause(1200);
ai.view = ai.view || { config: {} }; ai.view.config.enabled = true;
if (document.getElementById('ai-panel').classList.contains('hidden')) { document.getElementById('tb-ai').click(); }
await pause(900);
const P0 = ai.view.config.provider;
const B = (o) => ({ provider: P0, balance: Object.assign({ available: true, configured: true, text: '$9.87', exhausted: false, uncertain: false, unknown: 0, partial: 0, stale: false, degraded: false }, o) });
const out = { inner: innerWidth, dpr: devicePixelRatio, cases: [] };
for (const [name, u] of [['known', B({})], ['unknown', B({ uncertain: true, unknown: 1 })], ['exhausted', B({ text: '$0.00', exhausted: true })]]) {
  aiSyncRemaining(u); await pause(250);
  const bar = document.querySelector('.statusbar').getBoundingClientRect();
  const el = document.getElementById('status-ai-remaining');
  const btns = [...document.querySelectorAll('.statusbar > button.status-btn')].filter(e => !e.classList.contains('hidden') && e.offsetParent);
  const bad = btns.filter(e => { const r = e.getBoundingClientRect(); const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2); return !(r.width > 0 && r.right <= bar.right + 0.5 && hit && (hit === e || e.contains(hit))); }).map(e => e.id);
  out.cases.push({ name, form: el.dataset.form, text: el.textContent, label: el.getAttribute('aria-label'), warn: el.classList.contains('warn'), visible: btns.length, ids: btns.map(e => e.id).join(','), bad });
}
return JSON.stringify(out);
'@
    function N-Check([string]$tag, [string]$r) {
        $o = $r | ConvertFrom-Json
        foreach ($c in $o.cases) {
            $want = @{ known = 'remaining: \$9\.87'; unknown = '~\$9\.87 \(may be incomplete\)'; exhausted = '\$0\.00 \(exhausted\)' }[$c.name]
            $why = @{ known = 'Click to open the AI settings'; unknown = 'May be incomplete: 1 request of unknown cost'; exhausted = 'has been exhausted' }[$c.name]
            T "$tag $($c.name): every visible status control inside the bar and hit-testable; the figure compact ($($c.form))" "$($c.form) '$($c.text)' bad=[$($c.bad -join ',')] ids=$($c.ids)" ($c.bad.Count -eq 0 -and $c.ids -match 'status-zoom' -and $c.ids -match 'status-lang' -and $c.ids -match 'status-ai-remaining')
            T "$tag $($c.name): the accessible name keeps the full amount and the explanation; warning kept" "$($c.label) warn=$($c.warn)" ($c.label -match $want -and $c.label -match $why -and $c.warn -eq ($c.name -ne 'known'))
        }
    }
    [void][Win480]::SetWindowPos($h, [IntPtr]::Zero, 40, 40, 480 + $frame, 760, 0x0014)
    Start-Sleep -Milliseconds 900
    $r = J $NPROBE
    $o = $r | ConvertFrom-Json
    T "N01 Real window at the display's scale: inner width 480 CSS px (dpr $($o.dpr))" "inner=$($o.inner) dpr=$($o.dpr) frame=$frame" ($o.inner -eq 480)
    N-Check 'N01' $r
    # Clicking the compact figure still opens the usage figures.
    $r = J "$wait document.getElementById('status-ai-remaining').click(); await pause(700); const r = JSON.stringify([!document.getElementById('settings').classList.contains('hidden'), settings.settingsTab]); closeSettings(); await pause(300); return r"
    T 'N01 Clicking the compact figure opens Settings > AI Assistant (usage figures)' $r ($r -eq '[true,"ai"]')
    # Wide again: the full wording returns.
    [void][Win480]::SetWindowPos($h, [IntPtr]::Zero, 40, 40, 1400 + $frame, 760, 0x0014)
    Start-Sleep -Milliseconds 900
    $r = J "$wait aiSyncRemaining({ provider: ai.view.config.provider, balance: { available: true, configured: true, text: '`$9.87' } }); await pause(300); const e = document.getElementById('status-ai-remaining'); return JSON.stringify([innerWidth, e.dataset.form, e.textContent])"
    T 'N01 At 1400 px the full wording is shown again' $r ($r -match '^\[1400,"full","Estimated usage remaining: \$9\.87"\]$')
    foreach ($scale in @(1.25, 1.5, 1.75, 2)) {
        [void](Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 480; height = 700; deviceScaleFactor = $scale; mobile = $false })
        Start-Sleep -Milliseconds 500
        $r = J $NPROBE
        $o = $r | ConvertFrom-Json
        T "N02 Emulated $([int]($scale * 100))%: 480 CSS px" "inner=$($o.inner) dpr=$($o.dpr)" ($o.inner -eq 480 -and [double]$o.dpr -eq $scale)
        N-Check "N02 $([int]($scale * 100))%" $r
    }
    [void](Cdp 'Emulation.clearDeviceMetricsOverride' @{})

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
