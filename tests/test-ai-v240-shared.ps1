param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe"
)
# AI Assistant v2.4.0, shared accounting gate (ACC-01 to ACC-14): an opt-in shared balance kept as
# immutable records in a folder the owner chooses. Through the real window, with a test build
# (features ai-fixture,test-hooks) and the fake provider on 127.0.0.1 from test-ai-v230-stageB.ps1.
# Three installations are three disposable data folders swapped in turn under the one test profile
# (one app runs at a time), all linked to one account in one shared folder (direct shared access).
# Shuffled replicated delivery, simultaneous settlement and the merge rules are covered by the Rust
# tests (ai::shared). Keys, amounts and files are synthetic: synthetic fixture evidence only.
#   L:  Local is the default; the section, its notes; nothing shared before opting in
#   A:  install A creates an account (opening balance), a request is published, the estimate debits
#   B:  install B joins (adds nothing), spends; C joins, spends; A merges all of it (exact total)
#   K:  key replacement pauses the link (local only) until confirmed
#   O:  folder unavailable: requests still sent, records queued; folder back: published
#   R:  restart keeps the link and the queue; refresh merges
#   X:  Set balance (correction), top-up, a malformed file marks the estimate incomplete
#   S:  status bar shows the shared estimate; Use local balance returns to Local
#   N:  at 4,000 records a dismissible notice suggests a new account
#   E:  shared files hold only amounts, times and IDs: no key, model, message or path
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
$work = "$sp\work-ai240shared"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$shared = "$work\shared"
New-Item -ItemType Directory $shared | Out-Null
$fjs = $shared.Replace('\', '\\')
$SENTA = 'sk-TESTSENTINEL-v240-shared-AAAAAAAAAAAAAAA'
$SENTB = 'sk-TESTSENTINEL-v240-shared-BBBBBBBBBBBBBBB'
$SENTC = 'sk-TESTSENTINEL-v240-shared-CCCCCCCCCCCCCCC'
$SENTA2 = 'sk-TESTSENTINEL-v240-shared-DDDDDDDDDDDDDDD'
$enc = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$work\doc.md", "# Start`r`n`r`nSynthetic start document ZQDOC.`r`n", $enc)
$posts = "$work\posts.txt"

# Fake provider: every reply reports 100,000 input and 50,000 output tokens (gpt-5-mini: $0.125).
$port = Get-Random -Minimum 20000 -Maximum 40000
$job = Start-Job -ArgumentList $port, $posts -ScriptBlock {
    param($port, $posts)
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$port/")
    $l.Start()
    $deadline = (Get-Date).AddMinutes(25)
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $c = $t.Result
        $q = $c.Request
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $r = $c.Response
        try {
            if ($q.HttpMethod -eq 'POST') { Add-Content -Path $posts -Value ("POST " + $q.Url.AbsolutePath) }
            if ($q.Url.AbsolutePath -like '*/responses') {
                $r.ContentType = 'text/event-stream'
                $s = "event: response.output_text.delta`ndata: {`"type`":`"response.output_text.delta`",`"delta`":`"Mock reply.`"}`n`n" +
                     "event: response.completed`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`",`"usage`":{`"input_tokens`":100000,`"output_tokens`":50000}}}`n`n"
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
function Posts { if (Test-Path $posts) { @(Get-Content $posts | Where-Object { $_ -match '^POST .*/responses' }) } else { @() } }

$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(500); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$base = "const E = (id) => document.getElementById(id); const idle = async (ms=20000) => until(() => !aiChat.req, ms); const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(400); } }; const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const ask = async (text) => { await panel(); const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(150); await idle(); await until(() => last().cost || last().state === 'error', 5000); await pause(300); return last(); }; const sb = () => E('status-ai-remaining'); const U = async () => invoke('cmd_ai_usage'); const shBtn = async (id) => { E(id).click(); await pause(150); await until(() => !ai.sharedBusy); await pause(400); }; const synced = async () => { await until(async () => { const s = (await U()).shared; return !s.syncing && !s.outbox; }, 15000); return (await U()).shared; };"
$STUB = "dialogApi.open = async () => '$fjs'; dialogApi.ask = async (m, o) => { (window.__asks = window.__asks || []).push(String(m)); return true; };"
$P = "$wait $set $base $STUB"
function In-Settings([string]$js) { J "$P openSettings(); showSettingsTab('ai'); await pause(700); await until(() => !ai.sharedBusy); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
function Setup-Ai([string]$key) {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', 'openai'); if ((ai.view.keys || {})['openai'] !== 'saved') { E('ai-key').value = '$key'; await click('ai-key-save'); } await setVal('ai-model-manual', 'gpt-5-mini'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, c.profiles[c.provider].model].join('|')"
}
function Files { @(Get-ChildItem "$shared\notepadmd-ai-accounting" -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { -not $_.Name.StartsWith('.') }) }
function Wait-Files([int]$n) { for ($i = 0; $i -lt 60 -and (Files).Count -lt $n; $i++) { Start-Sleep -Milliseconds 250 }; (Files).Count }
$EST = "const s = (await U()).shared; return JSON.stringify([s.mode, s.figures ? s.figures.balance : null, s.messages, s.outbox, s.error])"

# Installations: each is a data folder swapped in as the test profile's appdata.
$orig = "$work\orig-appdata"
if (Test-Path $data) { Move-Item $data $orig }
$script:inst = ''
function Use-Install([string]$name) {
    Stop-App
    Start-Sleep -Milliseconds 500
    if ($script:inst) { Move-Item $data "$work\inst-$($script:inst)" }
    if (Test-Path "$work\inst-$name") { Move-Item "$work\inst-$name" $data } else { New-Item -ItemType Directory $data | Out-Null }
    $script:inst = $name
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 3
}

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Use-Install 'A'
    $r = Setup-Ai $SENTA
    T 'Setup A: OpenAI gpt-5-mini (fake provider), assistant on' $r ($r -eq 'true|openai|gpt-5-mini')

    # ================= L: Local default =================
    $r = In-Settings "const s = (await U()).shared; return JSON.stringify([s.mode, E('ai-shared-mode').textContent, !E('ai-shared-local').hidden, E('ai-shared-linked').hidden, E('ai-shared-paused').hidden, E('ai-shared-create').disabled, E('ai-shared-join').disabled, E('ai-shared-limits').textContent])"
    $o = $r | ConvertFrom-Json
    T 'L01 Local is the default: "This PC only (local)"; create and join wait for a folder' $r ($o[0] -eq 'local' -and $o[1] -eq 'This PC only (local).' -and $o[2] -and $o[3] -and $o[4] -and $o[5] -and $o[6])
    T 'L02 The notes say other spending is excluded and a merge cannot show peers received the records' $r ($o[7] -match "Spending from other apps" -and $o[7] -match "can't show whether the other PCs have received")
    T 'L03 Nothing shared before opting in: no accounting folder, no link in the usage file' "files=$((Files).Count)" (-not (Test-Path "$shared\notepadmd-ai-accounting") -and -not ((Get-Content "$data\ai-usage.json" -Raw -ErrorAction SilentlyContinue) -match '"sharedLinks":\{"'))

    # ================= A: create, spend, publish =================
    $r = In-Settings "await shBtn('ai-shared-pick'); await pause(300); const pick = E('ai-shared-pick-desc').textContent; E('ai-shared-open').value = '20'; await shBtn('ai-shared-create'); const s = await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([pick, s.mode, s.account, s.figures && s.figures.balance, E('ai-shared-err').hidden, E('ai-shared-err').textContent, E('ai-shared-estimate').textContent, E('ai-balance').disabled])"
    $o = $r | ConvertFrom-Json
    $acct = $o[2]
    T 'A01 Choose folder, opening balance $20, Create: shared mode, a 32-character account ID, estimate $20.00' $r ($o[0] -eq $shared -and $o[1] -eq 'shared' -and $o[2] -match '^[0-9a-f]{32}$' -and $o[3] -eq 20000000 -and $o[4] -and $o[6] -match '^\$20\.00 ' -and $o[7])
    T 'A02 One record (the opening balance) in the account folder' "files=$((Files).Count)" ((Files).Count -eq 1)
    $r = J "$P E('ai-new').click(); await pause(300); const m = await ask('First ZQMSG'); const s = await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([m.state, (m.cost||{}).micro, s.figures.balance, s.messages, sb().textContent])"
    T 'A03 A request ($0.125) is published: estimate $19.875; status bar "Estimated usage remaining: $19.87"' "$r files=$(Wait-Files 2)" ($r -eq '["complete",125000,19875000,[],"Estimated usage remaining: $19.87"]' -and (Files).Count -eq 2)

    # ================= B and C: join, spend =================
    Use-Install 'B'
    $r = Setup-Ai $SENTB
    T 'Setup B (a second installation, its own key and data folder)' $r ($r -eq 'true|openai|gpt-5-mini')
    $r = In-Settings "await shBtn('ai-shared-pick'); await pause(300); const opts = [...E('ai-shared-join-id').options].map(o => o.value); await shBtn('ai-shared-join'); const s = await synced(); return JSON.stringify([opts, s.mode, s.account, s.figures && s.figures.balance, s.messages])"
    $o = $r | ConvertFrom-Json
    T 'B01 B lists the account in the folder and joins it: same account, estimate $19.875' $r ($o[0].Count -eq 1 -and $o[0][0] -eq $acct -and $o[1] -eq 'shared' -and $o[2] -eq $acct -and $o[3] -eq 19875000)
    T 'B02 Joining adds no balance and no history (still 2 records)' "files=$((Files).Count)" ((Files).Count -eq 2)
    $r = J "$P E('ai-new').click(); await pause(300); await ask('From B ZQMSG'); const s = await synced(); return JSON.stringify([s.figures.balance, s.outbox])"
    T 'B03 B spends $0.125: estimate $19.75' "$r files=$(Wait-Files 3)" ($r -eq '[19750000,0]' -and (Files).Count -eq 3)

    Use-Install 'C'
    $r = Setup-Ai $SENTC
    $r = In-Settings "await shBtn('ai-shared-pick'); await pause(300); await shBtn('ai-shared-join'); const s = await synced(); return JSON.stringify([s.mode, s.account])"
    T 'C01 A third installation joins the same account' $r ($r -eq "[`"shared`",`"$acct`"]")
    $r = J "$P E('ai-new').click(); await pause(300); await ask('C one'); await ask('C two'); const s = await synced(); return JSON.stringify([s.figures.balance, s.figures.records])"
    T 'C02 C spends twice: estimate $19.50 from 5 records' "$r files=$(Wait-Files 5)" ($r -eq '[19500000,5]')

    # ================= R: restart, merge =================
    Use-Install 'A'
    $r = In-Settings "const s = await synced(); return JSON.stringify([s.mode, s.figures.balance, s.figures.records, s.messages, E('ai-shared-merge').textContent])"
    $o = $r | ConvertFrom-Json
    T 'R01 A restarts: still linked; opening Settings merges B and C (exact total $19.50, 5 records, complete)' $r ($o[0] -eq 'shared' -and $o[1] -eq 19500000 -and $o[2] -eq 5 -and $o[3].Count -eq 0 -and $o[4] -notmatch '^Never')

    # ================= K: key replacement =================
    $r = In-Settings "E('ai-key').value = '$SENTA2'; await click('ai-key-save'); await pause(500); const s = (await U()).shared; return JSON.stringify([s.mode, !E('ai-shared-paused').hidden])"
    T 'K01 A new key pauses the link (Confirm / Use local balance shown)' $r ($r -eq '["paused",true]')
    $n = (Files).Count
    $r = J "$P E('ai-new').click(); await pause(300); const m = await ask('Paused ZQMSG'); await pause(1500); const s = (await U()).shared; return JSON.stringify([m.state, s.mode, s.outbox])"
    T 'K02 A request while paused is sent and counted on this PC only (nothing queued or published)' "$r files=$((Files).Count)" ($r -eq '["complete","paused",0]' -and (Files).Count -eq $n)
    $r = In-Settings "await shBtn('ai-shared-confirm'); const s = await synced(); return JSON.stringify([s.mode, s.figures.balance])"
    T 'K03 Confirm same account: linked again; the paused request is not in the shared estimate' $r ($r -eq '["shared",19500000]')

    # ================= O: folder unavailable =================
    Rename-Item $shared "$work\shared-away"
    $r = J "$P E('ai-new').click(); await pause(300); const m = await ask('Offline ZQMSG'); await pause(2500); const s = (await U()).shared; return JSON.stringify([m.state, s.outbox, !!s.error])"
    T 'O01 Folder gone: the request is still sent; its record is queued; an error is shown' $r ($r -eq '["complete",1,true]')
    T 'O02 The chosen folder is never recreated' "exists=$(Test-Path $shared)" (-not (Test-Path $shared))
    Use-Install 'A'
    $r = J "$P const s = (await U()).shared; return JSON.stringify([s.mode, s.outbox])"
    T 'O03 Restart while the folder is away: the queue is kept' $r ($r -eq '["shared",1]')
    Rename-Item "$work\shared-away" $shared
    $r = In-Settings "await shBtn('ai-shared-refresh'); const s = await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([s.outbox, s.figures.balance, s.error, E('ai-shared-pending').textContent])"
    T 'O04 Folder back, Refresh now: published; estimate $19.375; no error' "$r files=$((Files).Count)" ($r -eq '[0,19375000,"","None."]' -and (Files).Count -eq 6)

    # ================= X: correction, top-up, malformed =================
    $r = In-Settings "window.__asks = []; E('ai-shared-amount').value = '15'; await shBtn('ai-shared-correct'); const s = await synced(); return JSON.stringify([s.figures.balance, s.messages, window.__asks.length, E('ai-shared-err').textContent])"
    T 'X01 Set balance $15 (confirmed): estimate $15.00, complete' $r ($r -eq '[15000000,[],1,""]')
    $r = In-Settings "E('ai-shared-amount').value = '5'; await shBtn('ai-shared-topup'); const s = await synced(); return JSON.stringify([s.figures.balance, s.messages])"
    T 'X02 Top-up $5: estimate $20.00' $r ($r -eq '[20000000,[]]')
    [IO.File]::WriteAllText("$shared\notepadmd-ai-accounting\$acct\0123456789abcdef0123456789abcdef.json", '{not json', $enc)
    $r = In-Settings "await shBtn('ai-shared-refresh'); const s = await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([s.figures.balance, s.messages, E('ai-shared-warn').hidden, E('ai-shared-estimate').textContent])"
    $o = $r | ConvertFrom-Json
    T 'X03 A malformed file: estimate unchanged but marked incomplete, with the reason' $r ($o[0] -eq 20000000 -and $o[1][0] -match "couldn't be read as accounting records" -and -not $o[2] -and $o[3] -match '^~\$20\.00 .*may be incomplete')
    Remove-Item "$shared\notepadmd-ai-accounting\$acct\0123456789abcdef0123456789abcdef.json"
    $r = J "$P await panel(); await aiUsageLoad(); await pause(300); const b = (await U()).balance; return JSON.stringify([b.shared, sb().textContent])"
    T 'S01 The status bar figure is the shared estimate' $r ($r -match '^\[true,"Estimated usage remaining: ~?\$20\.00')

    # ================= N: rotation notice =================
    $adir = "$shared\notepadmd-ai-accounting\$acct"
    $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    for ($i = 0; $i -lt 4000; $i++) {
        $id = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText("$adir\$id.json", "{`"v`":1,`"id`":`"$id`",`"account`":`"$acct`",`"kind`":`"spend`",`"micro`":0,`"cur`":`"USD`",`"at`":$($t0 + $i),`"q`":`"estimate`"}", $enc)
    }
    $r = In-Settings "await shBtn('ai-shared-refresh'); const s = await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([s.nearLimit, s.figures.balance, s.figures.files, s.messages, !E('ai-shared-rotate-notice').hidden, E('ai-shared-rotate-notice').textContent, E('ai-shared-warn').hidden])"
    $o = $r | ConvertFrom-Json
    T 'N01 At 4,000 records Settings shows the rotation suggestion as a notice (not a warning); estimate unchanged' $r ($o[0] -and $o[1] -eq 20000000 -and $o[2] -ge 4000 -and $o[3].Count -eq 0 -and $o[4] -and $o[5] -match 'Start new account' -and $o[6])
    $r = In-Settings "E('ai-shared-rotate-dismiss').click(); await pause(300); return JSON.stringify([E('ai-shared-rotate-notice').hidden])"
    $r2 = In-Settings "await shBtn('ai-shared-refresh'); await synced(); await aiUsageLoad(); await pause(300); return JSON.stringify([(await U()).shared.nearLimit, E('ai-shared-rotate-notice').hidden])"
    T 'N02 Dismiss hides the notice, and it stays hidden after reopening Settings' "$r $r2" ($r -eq '[true]' -and $r2 -eq '[true,true]')
    Get-ChildItem $adir -File -Filter '*.json' | Where-Object { (Get-Content $_.FullName -Raw) -match '"micro":0,"cur":"USD","at":\d+,"q":"estimate"' } | Remove-Item

    # ================= S: back to Local =================
    $r = In-Settings "await shBtn('ai-shared-leave'); const u = await U(); return JSON.stringify([u.shared.mode, u.balance.shared, E('ai-balance').disabled, !E('ai-shared-local').hidden])"
    T 'S02 Use local balance: Local again, the local balance field is back' $r ($r -eq '["local",false,false,true]')

    # ================= E: shared file contents =================
    $all = (Files | ForEach-Object { Get-Content $_.FullName -Raw }) -join "`n"
    $bad = @('TESTSENTINEL', 'gpt-5', 'ZQMSG', 'ZQDOC', 'openai', $sp, 'Mock reply') | Where-Object { $all.Contains($_) }
    T 'E01 Shared records hold no key, model, provider, message, document text or local path' "files=$((Files).Count) found=$($bad -join ',')" ($bad.Count -eq 0 -and (Files).Count -ge 8)
    $keys = (Files | ForEach-Object { (Get-Content $_.FullName -Raw | ConvertFrom-Json).PSObject.Properties.Name }) | Sort-Object -Unique
    $extra = @($keys | Where-Object { $_ -notin @('v', 'id', 'account', 'kind', 'micro', 'cur', 'at', 'q', 'ref', 'heads', 'covers', 'marks') })
    T 'E02 Record fields are only v, id, account, kind, micro, cur, at, q, ref, heads, covers, marks' ($keys -join ',') ($extra.Count -eq 0)
    T 'E03 Each install made one exchange per request (6 requests in all: A 1, B 1, C 2, A paused 1, A offline 1)' "posts=$(@(Posts).Count)" (@(Posts).Count -eq 6)
} finally {
    Stop-App
    Start-Sleep -Milliseconds 500
    if ($script:inst -and (Test-Path $data)) { Move-Item $data "$work\inst-$($script:inst)" }
    if (Test-Path $orig) { Move-Item $orig $data }
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
}
$pass = @($results | Where-Object { $_.Result -eq 'PASS' }).Count
$fail = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
"PASS: $pass FAIL: $fail"
