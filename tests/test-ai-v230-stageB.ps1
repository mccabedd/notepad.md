param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant v2.3.0, refinement Stage B (REF-01, REF-11 to REF-16): API balances replace the
# spending limit. Through the real window, with a test build (features ai-fixture,test-hooks): the
# provider hosts are replaced by a fake provider on this PC (an HttpListener on 127.0.0.1). No request
# leaves the PC. Files, keys and amounts are synthetic. This is synthetic fixture evidence only, never
# live provider validation.
#   U:  Settings field, description and tooltip (REF-16); no spending-limit controls or wording
#   S:  status bar "Estimated usage remaining": Not configured, two decimals, panel-only (REF-14)
#   D:  debits from reported usage ($10.00 less $0.125 = $9.87), restart, a new balance (REF-12/13)
#   X:  exhausted and uncertain balances still send, web search too; the REF-15 note
#   P:  per-provider balances, provider switch, stale async results (REF-11)
#   V:  field validation; clearing; Clear usage history keeps balances; a new key clears it
#   M:  migration from a version 1 usage file and an old spending limit in ai-config.json (REF-13)
#   E:  nothing financial in ai-config.json or the settings export; usage file holds no text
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
$work = "$sp\work-ai230sB"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", "$data\ai-history.json", "$data\ai-usage.json", "$data\ai-usage.v1.json", "$data\ai-usage.damaged.json")
foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue }
$SENT = 'sk-TESTSENTINEL-v230-stageB-000000000000000'
$SENT2 = 'sk-TESTSENTINEL-v230-stageB-111111111111111'
$enc = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$work\doc.md", "# Start`r`n`r`nSynthetic start document ZQDOC.`r`n", $enc)
$posts = "$work\posts.txt"

# Fake provider. Every reply reports 100,000 input and 50,000 output tokens (gpt-5-mini: $0.025 +
# $0.100 = $0.125), unless the message says @nousage (no usage reported) or @e500 (HTTP 500).
$port = Get-Random -Minimum 20000 -Maximum 40000
$job = Start-Job -ArgumentList $port, $posts -ScriptBlock {
    param($port, $posts)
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
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $r = $c.Response
        # Markers count only after the last assistant turn (earlier turns are sent again with each request).
        $k = $body.LastIndexOf('"role":"assistant"')
        $tail = $(if ($k -ge 0) { $body.Substring($k) } else { $body })
        try {
            if ($q.HttpMethod -eq 'POST') { Add-Content -Path $posts -Value ("POST " + $q.Url.AbsolutePath + " web=" + [int]($body -match 'web_search')) }
            if ($q.Url.AbsolutePath -like '*/responses') {
                if ($tail -match '@e500') {
                    $r.StatusCode = 500; $r.ContentType = 'application/json'
                    $s = '{"error":{"message":"synthetic server error","type":"server_error"}}'
                } else {
                    $r.ContentType = 'text/event-stream'
                    $usage = $(if ($tail -match '@nousage') { '' } else { ',"usage":{"input_tokens":100000,"output_tokens":50000}' })
                    $s = "event: response.output_text.delta`ndata: {`"type`":`"response.output_text.delta`",`"delta`":`"Mock reply.`"}`n`n" +
                         "event: response.completed`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`"$usage}}`n`n"
                }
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
function Mock-Reset { Remove-Item $posts -ErrorAction SilentlyContinue }
function Posts { if (Test-Path $posts) { @(Get-Content $posts | Where-Object { $_ -match '^POST .*/responses' }) } else { @() } }

$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(500); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$base = "const E = (id) => document.getElementById(id); const idle = async (ms=20000) => until(() => !aiChat.req, ms); const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(400); } }; const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const ask = async (text, web) => { await panel(); if (!!web !== !!awState.on && !E('ai-web-toggle').hidden) { E('ai-web-toggle').click(); await pause(100); } const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(150); await idle(); await until(() => last().cost || last().state === 'error', 5000); await pause(300); return last(); }; const sb = () => E('status-ai-remaining'); const sbState = () => JSON.stringify([sb().classList.contains('hidden'), sb().textContent, sb().classList.contains('warn')]); const bal = async () => (await invoke('cmd_ai_usage')).balance;"
$ASK = "dialogApi.ask = async (m, o) => { (window.__asks = window.__asks || []).push(String(m) + ' | ' + JSON.stringify(o || {})); return window.__askAnswer !== false; };"
$P = "$wait $set $base"
function In-Settings([string]$js) { J "$P openSettings(); showSettingsTab('ai'); await pause(500); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
function Setup-Ai([string]$prov, [string]$model, [string]$key = $SENT) {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', '$prov'); if ((ai.view.keys || {})['$prov'] !== 'saved') { E('ai-key').value = '$key'; await click('ai-key-save'); } await setVal('ai-model-manual', '$model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, c.profiles[c.provider].model].join('|')"
}
$SB = "await panel(); await aiUsageLoad(); await pause(300); return sbState()"
$TIP = "This is an estimate, not your provider's actual account balance. Usage outside notepad.md is not included."
$DESC = "Enter your available API balance. notepad.md estimates the remaining balance based on usage within this application. Update this amount whenever you purchase additional credits or check your provider's balance."
$EXH = "Your estimated API balance has been exhausted. Check your provider's billing page and update your balance in Settings."
function Usage-Json { Get-Content "$data\ai-usage.json" -Raw -Encoding UTF8 }

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    T 'Setup: OpenAI gpt-5-mini (fake provider), assistant on' $r ($r -eq 'true|openai|gpt-5-mini')

    # ================= U: Settings =================
    $r = In-Settings "const f = E('ai-balance'); const lab = document.querySelector('label[for=ai-balance]'); const d = E('ai-balance-desc'); const ids = ['ai-limit', 'ai-limit-on', 'ai-limit-err'].filter(i => E(i)); const txt = E('settings').textContent; return JSON.stringify([lab ? lab.textContent.trim() : '', d ? d.textContent.trim() : '', f.title, f.placeholder, (f.getAttribute('aria-describedby') || '').includes('ai-balance-desc'), f.value, ids, /spending limit|monthly limit|reserved/i.test(txt), E('ai-usage-reset').textContent.trim()])"
    $o = $r | ConvertFrom-Json
    T 'U01 Field "Available API balance (USD)", empty, placeholder "Not configured", described by its description' $r ($o[0] -eq 'Available API balance (USD)' -and $o[3] -eq 'Not configured' -and $o[4] -and $o[5] -eq '')
    T 'U02 Description is the REF-16 text; the tooltip is the REF-16 tooltip' $r ($o[1] -eq $DESC -and $o[2] -eq $TIP)
    T 'U03 No spending-limit controls; no "spending limit", "monthly limit" or "reserved" wording in Settings; "Clear usage history"' $r ($o[6].Count -eq 0 -and $o[7] -eq $false -and $o[8] -eq 'Clear usage history')
    $help = Get-Content "$PSScriptRoot\..\ui\help.html" -Raw -Encoding UTF8
    $hs = [regex]::Replace([regex]::Match($help, '(?s)<h3 id="ai-cost".*?</ul>').Value, '\s+', ' ')
    T 'U04 Help: "Usage, cost and API balances" with the field, the description, the tooltip and the exhausted note; no spending limit to set' "len=$($hs.Length)" ($hs -match 'Usage, cost and API balances' -and $hs.Contains('Available API balance (USD)') -and $hs.Contains("notepad.md estimates the remaining balance based on usage within this application") -and $hs.Contains('Usage outside notepad.md is not included') -and $hs.Contains("Your estimated API balance has been exhausted") -and $hs -notmatch 'spending limit' -and $hs -notmatch 'Reset figures')

    # ================= S: status bar =================
    $r = J "$P $SB"
    T 'S01 No balance entered: "Estimated usage remaining: Not configured" (never $0.00), not a warning' $r ($r -eq '[false,"Estimated usage remaining: Not configured",false]')
    $r = J "$P return JSON.stringify([sb().title.includes(`"$TIP`"), sb().title.includes('Enter your available API balance in Settings'), sb().getAttribute('aria-label') === sb().title || !sb().getAttribute('aria-label')])"
    T 'S02 Its tooltip carries the REF-16 tooltip and says where to enter a balance' $r ($r -match '^\[true,true,')
    $r = J "$P E('ai-close').click(); await pause(400); const a = sbState(); await aiUsageLoad(); await pause(200); const b = sbState(); await panel(); await pause(500); return JSON.stringify([JSON.parse(a), JSON.parse(b), JSON.parse(sbState())[0]])"
    T 'S03 Panel collapsed: the figure is hidden (even after a refresh); expanded: shown again' $r ($r -eq '[[true,"",false],[true,"",false],false]')
    $r = J "$P sb().click(); await pause(700); const r = JSON.stringify([!E('settings').classList.contains('hidden'), settings.settingsTab]); closeSettings(); await pause(300); return r"
    T 'S04 Clicking the figure opens Settings > AI Assistant' $r ($r -eq '[true,"ai"]')

    # ================= D: debits, restart, a new balance =================
    $r = In-Settings "await setVal('ai-balance', '10'); const b = await bal(); return JSON.stringify([E('ai-balance-err').hidden, b.configured, b.baseline, b.spent, E('ai-balance').value, E('ai-usage-credit').textContent])"
    T 'D01 $10 entered: saved as 10,000,000 micro-USD; field shows 10.00; credit line "$10.00 of $10.00 entered for OpenAI"' $r ($r -match '^\[true,true,10000000,0,"10\.00","\$10\.00 of \$10\.00 entered for OpenAI \(estimate\)\.')
    $r = J "$P $SB"
    T 'D01 Status bar: "Estimated usage remaining: $10.00" (two decimals)' $r ($r -eq '[false,"Estimated usage remaining: $10.00",false]')
    Mock-Reset
    $r = J "$P E('ai-new').click(); await pause(300); const m = await ask('First ZQMSG', false); await aiUsageLoad(); await pause(300); const b = await bal(); return JSON.stringify([m.state, (m.cost || {}).kind, (m.cost || {}).micro, b.spent, b.remaining, b.text, sb().textContent])"
    T 'D02 One reply of 100,000 in / 50,000 out on gpt-5-mini: $0.125 debited; $10.00 less $0.125 shows $9.87 (rounded down)' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","estimate",125000,125000,9875000,"$9.87","Estimated usage remaining: $9.87"]' -and @(Posts).Count -eq 1)
    Stop-App
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $r = J "$P $SB"
    $r2 = J "$P const b = await bal(); return JSON.stringify([b.baseline, b.spent, b.text, b.uncertain])"
    T 'D03 After a restart: still $9.87 (baseline and spend kept with the usage records)' "$r $r2" ($r -eq '[false,"Estimated usage remaining: $9.87",false]' -and $r2 -eq '[10000000,125000,"$9.87",false]')
    $r = In-Settings "await setVal('ai-balance', '15'); const b = await bal(); return JSON.stringify([b.baseline, b.spent, b.text])"
    $r2 = J "$P $SB"
    T 'D04 A new balance of $15.00 (credits bought) is a new starting point: $15.00, nothing deducted twice' "$r $r2" ($r -eq '[15000000,0,"$15.00"]' -and $r2 -eq '[false,"Estimated usage remaining: $15.00",false]')

    # ================= X: uncertain and exhausted balances still send =================
    Mock-Reset
    $r = J "$P const m = await ask('No usage @nousage', false); await aiUsageLoad(); await pause(300); const b = await bal(); return JSON.stringify([m.state, (m.cost || {}).kind, b.spent, b.unknown, b.uncertain, JSON.parse(sbState()), (document.querySelector('#ai-log .ai-assistant:last-child .ai-cost') || {}).textContent || ''])"
    T 'X01 A reply with no usage reported: sent; cost unknown (not $0); nothing deducted; the balance is marked "~ (may be incomplete)" as a warning' "$r posts=$(@(Posts).Count)" ($r -match '^\["complete","missing",0,1,true,\[false,"Estimated usage remaining: ~\$15\.00 \(may be incomplete\)",true\]' -and @(Posts).Count -eq 1)
    $r = J "$P return sb().title"
    T 'X01 The tooltip says why it may be incomplete, and keeps the REF-16 tooltip' $r ($r -match 'May be incomplete: 1 request of unknown cost' -and $r.Contains($TIP))
    $r = Setup-Ai 'openai' 'gpt-zz-unpriced'
    Mock-Reset
    $r2 = J "$P const m = await ask('Unpriced model', false); const b = await bal(); return JSON.stringify([m.state, m.errorMessage || '', (m.cost || {}).kind, b.unknown])"
    T 'X02 A model without known prices: sent (never refused); cost unknown; the same OpenAI balance counts it as unknown' "$r $r2 posts=$(@(Posts).Count)" ($r2 -eq '["complete","","unknown",2]' -and @(Posts).Count -eq 1)
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    $r = In-Settings "await setVal('ai-balance', '0.20'); return (await bal()).text"
    Mock-Reset
    $r2 = J "$P E('ai-new').click(); await pause(300); await ask('One', false); await ask('Two', false); await aiUsageLoad(); await pause(300); const b = await bal(); const n = E('ai-balance-note'); return JSON.stringify([b.spent, b.remaining, b.exhausted, b.text, JSON.parse(sbState()), !n.hidden, n.textContent.trim(), n.getAttribute('role')])"
    T 'X03 $0.20 less two replies of $0.125: overage clamped, "$0.00 (exhausted)" as a warning' "$r $r2" ($r -eq '$0.20' -and $r2 -match '^\[250000,-50000,true,"\$0\.00",\[false,"Estimated usage remaining: \$0\.00 \(exhausted\)",true\]')
    T 'X03 The panel shows the REF-15 note (non-modal, role status)' $r2 ($r2 -match (',true,"' + [regex]::Escape($EXH) + '","status"\]$'))
    $r = J "$P const m = await ask('Three, after exhaustion', false); return JSON.stringify([m.state, m.errorMessage || '', E('ai-send').disabled, E('ai-input').disabled])"
    T 'X04 Exhausted: the next message is still sent; Send and the message box stay enabled' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","",false,false]' -and @(Posts).Count -eq 3)
    $r = In-Settings "await setChk('ai-web', true); return String(ai.view.config.webSearch)"
    $r2 = J "$P await panel(); const w = E('ai-web-toggle'); const st = [w.hidden, w.disabled, w.getAttribute('aria-disabled')]; const m = await ask('Search after exhaustion @web', true); return JSON.stringify([st, m.state, m.webSearch, m.errorMessage || ''])"
    $webPosts = @(Get-Content $posts | Where-Object { $_ -match 'web=1' }).Count
    T 'X05 Exhausted: Web stays available and a web search is sent' "$r $r2 webPosts=$webPosts" ($r -eq 'true' -and $r2 -match '^\[\[false,false,(null|"false")\],"complete",true,""\]$' -and $webPosts -eq 1)
    $r = J "$P E('ai-close').click(); await pause(400); const a = E('ai-balance-note').hidden; await panel(); await pause(500); return JSON.stringify([a, E('ai-balance-note').hidden])"
    T 'X06 The note follows the panel: hidden while collapsed, back when expanded' $r ($r -eq '[true,false]')
    # A server error: possibly billed, so unknown; never "Not charged"; nothing deducted.
    Mock-Reset
    $r = J "$P const s0 = (await bal()).spent; const m = await ask('Boom @e500', false); const b = await bal(); return JSON.stringify([m.state, (m.cost || {}).kind, b.spent === s0, (document.querySelector('#ai-log .ai-assistant:last-child .ai-cost') || {}).textContent || ''])"
    T 'X07 HTTP 500: sent once; cost unknown (may have been charged); never "Not charged"; spend unchanged' "$r posts=$(@(Posts).Count)" ($r -match '^\["error","missing",true,"Cost unknown' -and $r -notmatch 'Not charged' -and @(Posts).Count -eq 1)

    # ================= P: per provider; stale results =================
    $r = Setup-Ai 'anthropic' 'claude-haiku-4-5'
    $r2 = J "$P $SB"
    $r3 = In-Settings "await aiUsageLoad(); await pause(200); return JSON.stringify([E('ai-balance').value, E('ai-balance-for').textContent, E('ai-usage-credit').textContent])"
    T 'P01 Anthropic has its own balance: "Not configured"; the field is empty and names Anthropic' "$r $r2 $r3" ($r -eq 'true|anthropic|claude-haiku-4-5' -and $r2 -eq '[false,"Estimated usage remaining: Not configured",false]' -and $r3 -match '^\["","For Anthropic\.' -and $r3 -match 'Not configured')
    $r = In-Settings "await setVal('ai-balance', '3.50'); return (await bal()).text"
    $r2 = J "$P $SB"
    T 'P02 $3.50 for Anthropic shows $3.50; OpenAI is unaffected' "$r $r2" ($r -eq '$3.50' -and $r2 -eq '[false,"Estimated usage remaining: $3.50",false]')
    $r = In-Settings "await setVal('ai-provider', 'openai'); await pause(600); return 1"
    $r2 = J "$P $SB"
    T 'P03 Back to OpenAI: its own exhausted balance again' $r2 ($r2 -eq '[false,"Estimated usage remaining: $0.00 (exhausted)",true]')
    $r = J "$P await panel(); sb().textContent = 'SENTINEL'; const keep = ai.view.config.provider; const p = aiUsageLoad(); ai.view.config.provider = 'anthropic'; await p; const t = sb().textContent; ai.view.config.provider = keep; await aiUsageLoad(); await pause(200); return JSON.stringify([t, sb().textContent])"
    T 'P04 A usage result for a provider switched away from while it loaded is dropped (no stale figure)' $r ($r -eq '["SENTINEL","Estimated usage remaining: $0.00 (exhausted)"]')
    $r = J "$P await panel(); sb().textContent = 'SENTINEL'; const p = aiUsageLoad(); ai.usageSeq += 1; await p; const t = sb().textContent; await aiUsageLoad(); return JSON.stringify([t, sb().textContent.startsWith('Estimated usage remaining: ')])"
    T 'P05 An out-of-order usage result is dropped; the next one updates the figure' $r ($r -eq '["SENTINEL",true]')
    $r = Setup-Ai 'openai' 'gpt-4o-mini'
    $r2 = J "$P const b = await bal(); return JSON.stringify([b.baseline, b.spent > 250000, b.text, b.exhausted])"
    T 'P06 Changing the model keeps the provider''s balance' "$r $r2" ($r2 -eq '[200000,true,"$0.00",true]')
    $r = Setup-Ai 'openai' 'gpt-5-mini'

    # ================= V: validation, clearing, history, keys =================
    foreach ($bad in @('abc', '-1', '1.234', '$', '1e3', '99999999999')) {
        $r = In-Settings "await setVal('ai-balance', '$bad'); const b = await bal(); const r = JSON.stringify([E('ai-balance-err').hidden, E('ai-balance-err').textContent.length > 0, E('ai-balance').getAttribute('aria-invalid'), b.baseline]); ai.balanceDirty = false; await aiUsageLoad(); return r"
        T "V01 '$bad' is refused with a message (aria-invalid); the balance is unchanged" $r ($r -eq '[false,true,"true",200000]')
    }
    $r = In-Settings "await setVal('ai-balance', '`$1,000.50'); const b = await bal(); return JSON.stringify([E('ai-balance-err').hidden, E('ai-balance').getAttribute('aria-invalid'), b.baseline, E('ai-balance').value])"
    T 'V02 "$1,000.50" is accepted (dollar sign and thousands separator); the error clears' $r ($r -eq '[true,null,1000500000,"1000.50"]')
    $r = J "$P $SB"
    T 'V02 Status bar "$1,000.50"' $r ($r -eq '[false,"Estimated usage remaining: $1,000.50",false]')
    $r = In-Settings "$ASK window.__asks = []; window.__askAnswer = true; E('ai-usage-reset').click(); await pause(900); const u = await invoke('cmd_ai_usage'); return JSON.stringify([window.__asks.length, (window.__asks[0] || '').includes('balances stay as they are'), u.summary.month.requests, u.balance.configured, u.balance.baseline])"
    T 'V03 Clear usage history (confirmed): the history is cleared; the balance stays' $r ($r -eq '[1,true,0,true,1000500000]')
    $r = In-Settings "await setVal('ai-balance', ''); const b = await bal(); return JSON.stringify([b.configured, E('ai-balance').value])"
    $r2 = J "$P $SB"
    T 'V04 Clearing the field: Not configured again (not $0.00)' "$r $r2" ($r -eq '[false,""]' -and $r2 -eq '[false,"Estimated usage remaining: Not configured",false]')
    $r = In-Settings "await setVal('ai-balance', '20'); E('ai-key').value = '$SENT2'; await click('ai-key-save'); await pause(300); const b = await bal(); return JSON.stringify([ai.view.keys.openai, b.configured])"
    T 'V05 Saving a new OpenAI key clears its balance (it may be another account)' $r ($r -eq '["saved",false]')
    $r = In-Settings "await setVal('ai-provider', 'anthropic'); await pause(500); const b = await bal(); await setVal('ai-provider', 'openai'); await pause(500); return JSON.stringify([b.configured, b.baseline])"
    T 'V05 The Anthropic balance is unaffected by the OpenAI key' $r ($r -eq '[true,3500000]')

    # ================= E: nothing financial in settings or the export =================
    $cfg = Get-Content "$data\ai-config.json" -Raw -Encoding UTF8
    T 'E01 ai-config.json holds no balance, spending limit or key' "len=$($cfg.Length)" ($cfg -notmatch 'balance' -and $cfg -notmatch 'spendLimit' -and $cfg -notmatch 'baseline' -and -not $cfg.Contains($SENT) -and -not $cfg.Contains($SENT2))
    $r = J "$P return JSON.stringify(exportableSettings())"
    T 'E02 The settings export holds no balance, spend or limit' "len=$($r.Length)" ($r -notmatch 'balance' -and $r -notmatch 'spend' -and $r -notmatch 'baseline' -and $r -notmatch 'aiUsage')
    $u = Usage-Json
    T 'E03 The usage file is version 2 with balances, and holds no text, document or key' "len=$($u.Length)" ($u -match '"version":\s*2' -and $u -match '"balances"' -and $u -match '"anthropic"' -and $u -notmatch 'ZQMSG' -and $u -notmatch 'ZQDOC' -and $u -notmatch 'Mock reply' -and -not $u.Contains($SENT) -and -not $u.Contains($SENT2) -and $u -notmatch 'sk-')

    # ================= M: migration =================
    Stop-App
    $v1 = '{"version":1,"recent":[{"id":"a","at":1765000000000,"day":"2026-12-01","month":"2026-12","provider":"openai","model":"gpt-5-nano","status":"error","costKind":"held","cost":420000,"pricing":"built-in 2026-12-10"},{"id":"b","at":1765000001000,"day":"2026-12-02","month":"2026-12","provider":"openai","model":"gpt-5-nano","status":"complete","costKind":"estimate","cost":1500,"pricing":"built-in 2026-12-10"}],"days":{"2026-12-01":{"requests":1,"estimated":0,"held":420000,"unknown":0}},"months":{"2026-12":{"requests":2,"estimated":1500,"held":420000,"unknown":0}},"pending":[{"id":"c","at":1765000002000,"day":"2026-12-03","month":"2026-12","provider":"anthropic","model":"claude-haiku-4-5","web":false,"micro":777000}],"incomplete":[]}'
    [IO.File]::WriteAllText("$data\ai-usage.json", $v1, $enc)
    Remove-Item "$data\ai-usage.v1.json" -ErrorAction SilentlyContinue
    $c = Get-Content "$data\ai-config.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    $c | Add-Member -NotePropertyName spendLimitEnabled -NotePropertyValue $true -Force
    $c | Add-Member -NotePropertyName spendLimit -NotePropertyValue '25' -Force
    [IO.File]::WriteAllText("$data\ai-config.json", ($c | ConvertTo-Json -Depth 20 -Compress), $enc)
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $r = J "$P $SB"
    $r2 = In-Settings "await aiUsageLoad(); await pause(300); const u = await invoke('cmd_ai_usage'); return JSON.stringify([u.summary.migratedFrom, u.balance.configured, u.summary.month.requests, u.summary.month.held, u.summary.month.unknown, E('ai-usage-month').textContent, E('ai-usage-pricing').textContent])"
    T 'M01 A version 1 file with an old $25 limit: no balance is made from it ("Not configured")' "$r" ($r -eq '[false,"Estimated usage remaining: Not configured",false]')
    T 'M02 Migrated: earlier usage kept as history; the held amount shown as a historical estimate, not a charge; the crash leftover counted once as unknown' $r2 ($r2 -match '^\[1,false,3,420000,1,"' -and $r2 -match 'reserved by an earlier test build for stopped or failed requests \(a historical estimate, not a charge\)' -and $r2 -match 'kept as history')
    $u = Usage-Json
    $bk = Test-Path "$data\ai-usage.v1.json"
    $bkSame = $bk -and ((Get-Content "$data\ai-usage.v1.json" -Raw -Encoding UTF8) -eq $v1)
    T 'M03 The file is now version 2 and the version 1 file is kept beside it unchanged' "backup=$bk same=$bkSame" ($u -match '"version":\s*2' -and $bkSame)
    $cfg = Get-Content "$data\ai-config.json" -Raw -Encoding UTF8
    Mock-Reset
    $r = J "$P E('ai-new').click(); await pause(300); const m = await ask('After migration', false); return JSON.stringify([m.state, m.errorMessage || ''])"
    T 'M04 The old limit fields are ignored: a message is sent; saving settings drops them from ai-config.json' "$r posts=$(@(Posts).Count)" ($r -eq '["complete",""]' -and @(Posts).Count -eq 1)
    $r = In-Settings "await setChk('ai-history', true); await setChk('ai-history', false); return 1"
    $cfg2 = Get-Content "$data\ai-config.json" -Raw -Encoding UTF8
    T 'M04 After a settings change ai-config.json no longer holds spendLimit' "before=$($cfg.Contains('spendLimit')) after=$($cfg2.Contains('spendLimit'))" (-not $cfg2.Contains('spendLimit'))
    Stop-App
    $u1 = Usage-Json
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
    $r = J "$P const u = await invoke('cmd_ai_usage'); return JSON.stringify([u.summary.migratedFrom || null, u.summary.month.unknown, u.summary.month.held])"
    T 'M05 Idempotent: a second start migrates nothing again (unknown and held unchanged)' $r ($r -match '^\[(null|1),1,420000\]$')
    $r = J "$P return awCostText({ cost: { kind: 'held', micro: 420000 } })"
    T 'M06 A reply saved with a held cost reads as a historical estimate, never a limit' $r ($r -match 'reserved by an earlier test build' -and $r -notmatch 'limit')

    Stop-App
} finally {
    Stop-App
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
}
$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ''
Write-Host "Stage B: $pass passed, $fail failed"
$results | Where-Object Result -eq 'FAIL' | ForEach-Object { Write-Host "FAIL: $($_.Test) :: $($_.Actual)" }
if ($fail) { exit 1 }
