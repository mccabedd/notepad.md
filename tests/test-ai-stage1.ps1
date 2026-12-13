param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe",
    # A test-only build (cargo feature ai-fixture) that sends the native providers' requests to
    # NOTEPADMD_AI_FIXTURE_URL (a loopback address) instead. Part B is skipped when it isn't there.
    # Never distribute it.
    [string]$FixtureExe = "F:\nmd-ai-fixture-target\release\notepad-md.exe"
)
# AI Assistant, stage 1: settings, keys, provider foundation and model discovery, end to end
# through the real Settings page. Discovery, endpoint checks, key records and the model cache are
# tested in Rust (src-tauri/src/ai). Everything here talks to a fake provider on this PC (an
# HttpListener on 127.0.0.1); no request leaves it. The key is a synthetic sentinel, never a real one.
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
$work = "$sp\work-ai"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work | Out-Null
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
function Ai-Files { @($aiFiles | Where-Object { Test-Path $_ } | ForEach-Object { Split-Path $_ -Leaf }) -join ',' }
$mockLog = "$work\mock.log"
function Mock-Lines { if (Test-Path $mockLog) { @(Get-Content $mockLog) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline }

# Synthetic keys: never real, and long enough to find anywhere they might leak.
$SENT = 'sk-TESTSENTINEL-7f3a9c1e-ai-stage1-0000000000'
$SENT2 = 'sk-TESTSENTINEL-second-key-b81d44-1111111111'

# ---------- the fake provider (stopped at the end, and by itself after 15 minutes) ----------
$port = Get-Random -Minimum 20000 -Maximum 40000
Set-Content "$work\compat-models.txt" 'model-alpha,model-beta,text-embedding-small'
Mock-Reset
$job = Start-Job -ArgumentList $port, $work, $SENT -ScriptBlock {
    param($port, $work, $key)
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$port/")
    $l.Start()
    $deadline = (Get-Date).AddMinutes(15)
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $c = $t.Result
        $q = $c.Request
        $h = $q.Headers
        $kind = if ($h['x-goog-api-key']) { 'goog' } elseif ($h['x-api-key']) { 'xapi' } elseif ($h['Authorization']) { 'bearer' } else { 'none' }
        $val = switch ($kind) { 'goog' { $h['x-goog-api-key'] } 'xapi' { $h['x-api-key'] } 'bearer' { $h['Authorization'] -replace '^Bearer ', '' } default { '' } }
        # The log never holds the key: only whether it matched the expected sentinel.
        $auth = if ($kind -eq 'none') { 'none' } elseif ($val -eq $key) { 'ok' } else { 'other' }
        $path = $q.Url.AbsolutePath
        $query = $q.Url.Query
        Add-Content "$work\mock.log" "$($q.HttpMethod) $path$query kind=$kind auth=$auth ver=$($h['anthropic-version'])"
        $status = 200
        $body = '{}'
        if ($path -eq '/manual/v1/models') { $status = 404; $body = '{"error":"not here"}' }
        elseif ($path -eq '/v1beta/models') {
            if ($kind -ne 'goog' -or $auth -ne 'ok') { $status = 400; $body = '{"error":{"message":"API key not valid"}}' }
            elseif ($query -notmatch 'pageToken=') { $body = '{"models":[{"name":"models/gemini-2.5-flash","displayName":"Gemini 2.5 Flash","supportedGenerationMethods":["generateContent","countTokens"],"inputTokenLimit":1048576,"outputTokenLimit":65536},{"name":"models/text-embedding-004","displayName":"Embedding","supportedGenerationMethods":["embedContent"]}],"nextPageToken":"page2"}' }
            else { $body = '{"models":[{"name":"models/gemini-2.5-pro","displayName":"Gemini 2.5 Pro","supportedGenerationMethods":["generateContent"]}]}' }
        }
        elseif ($path -eq '/v1/models' -and $kind -eq 'xapi') {
            if ($auth -ne 'ok') { $status = 401; $body = '{"type":"error","error":{"type":"authentication_error"}}' }
            elseif ($query -notmatch 'after_id=') { $body = '{"data":[{"type":"model","id":"claude-sonnet-4-5","display_name":"Claude Sonnet 4.5"}],"has_more":true,"first_id":"claude-sonnet-4-5","last_id":"claude-sonnet-4-5"}' }
            else { $body = '{"data":[{"type":"model","id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5"}],"has_more":false,"first_id":"claude-haiku-4-5","last_id":"claude-haiku-4-5"}' }
        }
        elseif ($path -eq '/v1/models' -or $path -eq '/other/v1/models') {
            if ($kind -eq 'bearer' -and $auth -ne 'ok' -and $path -eq '/v1/models') { $status = 401; $body = '{"error":{"message":"Incorrect API key provided"}}' }
            else {
                $ids = (Get-Content "$work\compat-models.txt" -Raw).Trim().Split(',') | Where-Object { $_ }
                $body = '{"object":"list","data":[' + (($ids | ForEach-Object { '{"id":"' + $_ + '","object":"model"}' }) -join ',') + ']}'
            }
        }
        else { $status = 404; $body = '{"error":"unknown"}' }
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $c.Response.StatusCode = $status
        $c.Response.ContentType = 'application/json'
        $c.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $c.Response.Close()
    }
    $l.Stop()
}
for ($i = 0; $i -lt 40; $i++) {
    try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 }
}
Mock-Reset
$base = "http://127.0.0.1:$port/v1"

# Helpers in the page: wait for a condition; set a field as a person would (value + change).
$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms));"
$set = "const setVal = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = document.getElementById(id); el.checked = v; el.dispatchEvent(new Event('change')); await pause(400); }; const click = async (id) => { document.getElementById(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); }; const st = () => document.getElementById('ai-settings-status').textContent;"
$P = "$wait $set"

# Every file under the data folder, searched for a key in UTF-8 and UTF-16.
function Find-Key([string]$k, [string]$dir) {
    $hits = @()
    $u8 = [Text.Encoding]::UTF8.GetBytes($k)
    $u16 = [Text.Encoding]::Unicode.GetBytes($k)
    foreach ($f in Get-ChildItem $dir -Recurse -File -ErrorAction SilentlyContinue) {
        if ($f.Length -gt 64MB) { continue }
        try { $b = [IO.File]::ReadAllBytes($f.FullName) } catch { continue }
        $s1 = [Text.Encoding]::Default.GetString($b)
        if ($s1.Contains([Text.Encoding]::Default.GetString($u8)) -or $s1.Contains([Text.Encoding]::Default.GetString($u16))) { $hits += $f.FullName.Substring($dir.Length) }
    }
    return ($hits -join ',')
}

try {
    # ================= A: the normal build =================
    Clear-Ai
    Start-App $Exe $null
    Start-Sleep -Seconds 3

    # A01 Off by default: nothing written, no timer, no request.
    $r = J "$P return JSON.stringify([await invoke('cmd_ai_enabled'), ai.timer, ai.view === null])"
    T 'A01 Fresh start: off, no refresh timer, settings not even loaded' $r ($r -eq '[false,0,true]')
    T 'A01 Fresh start writes no AI file' (Ai-Files) ((Ai-Files) -eq '')

    # A02 The page while off: everything below the switch is disabled; key and network refused.
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(500); return JSON.stringify([document.getElementById('ai-enabled').checked, document.getElementById('ai-fields').disabled, document.getElementById('ai-page').hidden])"
    T 'A02 AI page shown, switch off, fields disabled' $r ($r -eq '[false,true,false]')
    $r = J "$P const out = []; for (const [c, a] of [['cmd_ai_key_set', { profile: 'compatible', key: '$SENT' }], ['cmd_ai_models', { profile: 'openai' }], ['cmd_ai_refresh_models', { profile: 'openai', force: true }], ['cmd_ai_test_connection', { profile: 'openai' }]]) { try { await invoke(c, a); out.push('ALLOWED'); } catch (e) { out.push('refused'); } } return out.join(',')"
    T 'A02 While off: saving a key, the model list, refresh and test are all refused' $r ($r -eq 'refused,refused,refused,refused')
    T 'A02 Opening the page while off still writes no AI file' (Ai-Files) ((Ai-Files) -eq '')
    T 'A02 No request reached the fake provider' ((Mock-Lines) -join ' | ') ((Mock-Lines).Count -eq 0)

    # A03 Turn on, choose the compatible endpoint; unsafe URLs are refused with a message.
    $r = J "$P await setChk('ai-enabled', true); await setVal('ai-provider', 'compatible'); return JSON.stringify([ai.view.config.enabled, ai.view.config.provider, ai.timer !== 0, document.getElementById('ai-baseurl-row').hidden])"
    T 'A03 Turned on with the compatible endpoint: timer starts, base URL shown' $r ($r -eq '[true,"compatible",true,false]')
    $bad = @('http://example.com/v1', 'https://user:pw@example.com/v1', 'https://example.com/v1?key=x', 'https://example.com/a/../v1', 'file:///C:/x')
    $errs = foreach ($u in $bad) { J "$P await setVal('ai-baseurl', '$u'); return (document.getElementById('ai-baseurl-err').hidden ? 'none' : 'err') + ':' + ai.view.config.profiles.compatible.baseUrl" }
    T 'A03 Plain HTTP off this PC, user info, query, dot segments and file: are refused, nothing saved' ($errs -join ' ') (@($errs | Where-Object { $_ -ne 'err:' }).Count -eq 0)
    $r = J "$P await setVal('ai-baseurl', '$base'); return [document.getElementById('ai-baseurl-err').hidden, ai.view.config.profiles.compatible.baseUrl].join('|')"
    T 'A03 A loopback HTTP base URL is accepted' $r ($r -eq "true|$base")

    # A04 No key: the compatible endpoint may still list models, without an Authorization header.
    Mock-Reset
    $r = J "$P await click('ai-test'); return st()"
    T 'A04 Test connection without a key lists the models' $r ($r -eq 'Connected. 3 models listed.')
    $l = (Mock-Lines) -join ' | '
    T 'A04 ...and sends no key' $l ($l -eq 'GET /v1/models kind=none auth=none ver=')

    # A05 Save the key through the page: field cleared, status only, never echoed.
    $r = J "$P document.getElementById('ai-key').value = '$SENT'; await click('ai-key-save'); return JSON.stringify([document.getElementById('ai-key').value, ai.view.keys.compatible, st(), document.getElementById('ai-key-status').textContent])"
    T 'A05 Key saved: input cleared, status "saved"' $r ($r -eq '["","saved","Key saved.","A key is saved for this endpoint."]')
    Mock-Reset
    $r = J "$P await click('ai-test'); return st()"
    $l = (Mock-Lines) -join ' | '
    T 'A05 Test connection sends the saved key as a Bearer header' "$r / $l" ($r -eq 'Connected. 3 models listed.' -and $l -eq 'GET /v1/models kind=bearer auth=ok ver=')

    # A06 The key is nowhere the page, the settings or the cache can reach.
    $r = J "$P const s = JSON.stringify([await invoke('cmd_ai_get'), await invoke('cmd_ai_models', { profile: 'compatible' }), exportableSettings(), localStorage, sessionStorage, document.documentElement.outerHTML]); return s.includes('$SENT') ? 'LEAK' : 'clean'"
    T 'A06 Key absent from IPC replies, export, storage and the DOM' $r ($r -eq 'clean')
    $hits = Find-Key $SENT $data
    T 'A06 Key absent (as text) from every file in the data folder (only the encrypted record exists)' $hits ($hits -eq '' -and (Test-Path "$data\ai-keys\compatible.bin"))
    $cfgText = Get-Content "$data\ai-config.json" -Raw
    T 'A06 ai-config.json holds no key field' ($cfgText -match '"(apiKey|key)"') (-not ($cfgText -match '"(apiKey|key)"'))

    # A07 Choose a model; the provider drops it; it stays selected with a warning; Keep anyway.
    $r = J "$P const opts = [...document.getElementById('ai-model').options].map(o => o.value).join(','); await setVal('ai-model', 'model-beta'); return [opts, ai.view.config.profiles.compatible.model, ai.models.selection].join('|')"
    T 'A07 Listed models offered; choosing one saves it' $r ($r -eq ',model-beta,model-alpha|model-beta|available')
    $r = J "$P document.getElementById('ai-show-all').checked = true; document.getElementById('ai-show-all').dispatchEvent(new Event('change')); const n = document.getElementById('ai-model').options.length; document.getElementById('ai-show-all').checked = false; aiSyncModels(); return n"
    T 'A07 Show all adds the non-text model' $r ($r -eq '4')
    Set-Content "$work\compat-models.txt" 'model-alpha,model-gamma'
    $r = J "$P await click('ai-refresh'); return JSON.stringify([ai.view.config.profiles.compatible.model, document.getElementById('ai-model').value, ai.models.selection, document.getElementById('ai-missing-row').hidden])"
    T 'A07 Missing model stays selected with a warning row' $r ($r -eq '["model-beta","model-beta","missing",false]')
    $r = J "$P await click('ai-keep'); return JSON.stringify([ai.view.config.profiles.compatible.model, ai.view.config.profiles.compatible.modelManual, ai.models.selection, document.getElementById('ai-missing-row').hidden])"
    T 'A07 Keep anyway keeps it as a hand-entered model' $r ($r -eq '["model-beta",true,"manual",true]')

    # A08 The timer refresh is a no-op while the list is fresh (no request).
    Mock-Reset
    $r = J "$P await aiRefresh(false, true); return ai.models.models.length"
    T 'A08 A refresh that is not due sends nothing' "$r / $((Mock-Lines) -join ' | ')" ((Mock-Lines).Count -eq 0)

    # A09 A different address: the saved key is not sent there.
    Mock-Reset
    $r = J "$P await setVal('ai-baseurl', 'http://127.0.0.1:$port/other/v1'); const ks = ai.view.keys.compatible; await click('ai-refresh'); return [ks, ai.models.models.length].join('|')"
    $l = (Mock-Lines) -join ' | '
    T 'A09 After the base URL changes, the key is marked for the other address and not sent' "$r / $l" ($r -eq 'otherEndpoint|2' -and $l -eq 'GET /other/v1/models kind=none auth=none ver=')

    # A10 Manual-only endpoint: reported clearly, and a model ID can be entered by hand.
    $r = J "$P await setVal('ai-baseurl', 'http://127.0.0.1:$port/manual/v1'); await click('ai-test'); const t = st(); await setVal('ai-model-manual', 'my-local-model'); document.getElementById('ai-model-use').click(); await pause(600); return [t, ai.view.config.profiles.compatible.model, ai.view.config.profiles.compatible.modelManual].join('|')"
    T 'A10 An endpoint that does not list models is reported as manual-only; a typed ID is kept' $r ($r -eq "Connected, but this endpoint doesn't list its models. Enter the model ID by hand.|my-local-model|true")
    $r = J "$P await setVal('ai-model-manual', '../etc/passwd'); document.getElementById('ai-model-use').click(); await pause(600); return [document.getElementById('ai-model-err').hidden, ai.view.config.profiles.compatible.model].join('|')"
    T 'A10 An invalid model ID is refused with a message' $r ($r -eq 'false|my-local-model')

    # A11 Other settings validate; a stale page can't overwrite newer settings.
    $r = J "$P await setVal('ai-max-tokens', '10'); const e = !document.getElementById('ai-max-tokens-err').hidden; const v = ai.view.config.maxOutputTokens; await setVal('ai-max-tokens', '8192'); return [e, v, ai.view.config.maxOutputTokens].join('|')"
    T 'A11 An out-of-range response limit is refused; a valid one saved' $r ($r -eq 'true|4096|8192')
    $r = J "$P try { await invoke('cmd_ai_set', { config: ai.view.config, revision: ai.view.revision - 1 }); return 'ALLOWED'; } catch (e) { return 'refused'; }"
    T 'A11 A save from an out-of-date page is refused' $r ($r -eq 'refused')
    $r = J "$P const c = JSON.parse(JSON.stringify(ai.view.config)); c.profiles.compatible.keyGeneration = 999; const res = await invoke('cmd_ai_set', { config: c, revision: ai.view.revision }); ai.view = res.view; return res.view.config.profiles.compatible.keyGeneration === 999 ? 'TAKEN' : 'ignored'"
    T 'A11 The page cannot set key generations' $r ($r -eq 'ignored')

    # A12 Import and export never carry AI settings or keys.
    $r = J "$P const s = JSON.stringify(exportableSettings()); return /\bai[A-Z]|ai-|$SENT/.test(s) ? 'HAS AI' : 'none'"
    T 'A12 Export has no AI settings or key' $r ($r -eq 'none')
    $r = J "$P await setChk('ai-enabled', false); applyImportedSettings({ kind: 'settings', settings: { aiEnabled: true, ai: { enabled: true, provider: 'openai' } } }); await pause(300); return JSON.stringify([await invoke('cmd_ai_enabled'), ai.timer])"
    T 'A12 Importing a file with AI-like keys does not turn the assistant on' $r ($r -eq '[false,0]')
    $r = J "$P try { await invoke('cmd_ai_key_clear', { profile: 'compatible' }); } catch (e) { return 'refused: ' + e; } const v = await invoke('cmd_ai_get'); return v.keys.compatible"
    T 'A12 While off a key can still be removed' $r ($r -eq 'none')
    # v2.3.0 Stage C: removal replaces the record with a key-less one (a new credential tag, so a balance
    # entered with the old key can't come back); the key state above reads none. Rust tests prove it holds no key.
    T 'A12 The key is gone (no record, or a key-less removal record)' (Test-Path "$data\ai-keys\compatible.bin") ((-not (Test-Path "$data\ai-keys\compatible.bin")) -or (Get-Item "$data\ai-keys\compatible.bin").Length -lt 4096)

    # A13 Off and restarted: no request, no timer, nothing loaded beyond the on/off flag.
    Stop-App
    Mock-Reset
    Start-App $Exe $null -KeepSession
    Start-Sleep -Seconds 5
    $r = J "$P return JSON.stringify([await invoke('cmd_ai_enabled'), ai.timer, ai.view === null])"
    T 'A13 Disabled start-up: off, no timer, nothing loaded' $r ($r -eq '[false,0,true]')
    T 'A13 Disabled start-up sends nothing' ((Mock-Lines) -join ' | ') ((Mock-Lines).Count -eq 0)

    # A14 On and restarted: still no request at start-up (the timer's first look is minutes away).
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); document.getElementById('ai-key').value = '$SENT2'; await setVal('ai-baseurl', '$base'); const kept = document.getElementById('ai-key').value === '$SENT2'; await click('ai-key-save'); document.getElementById('ai-key').value = 'typed-not-saved'; closeSettings(); return kept + '|' + ai.view.keys.compatible + '|' + (document.getElementById('ai-key').value === '')"
    T 'A14 A typed key survives another field saving; then saved for the loopback endpoint; closing Settings clears an unsaved one' $r ($r -eq 'true|saved|true')
    Stop-App
    Mock-Reset
    Start-App $Exe $null -KeepSession
    Start-Sleep -Seconds 5
    $r = J "$P return JSON.stringify([await invoke('cmd_ai_enabled'), ai.timer !== 0])"
    T 'A14 Enabled start-up: on with its timer' $r ($r -eq '[true,true]')
    T 'A14 Enabled start-up sends nothing at once' ((Mock-Lines) -join ' | ') ((Mock-Lines).Count -eq 0)

    # A15 Another window (Help) can't reach the AI commands.
    $hp = $(if ($env:NOTEPADMD_TEST_PORT) { [int]$env:NOTEPADMD_TEST_PORT } else { 9333 })
    [void](J "await invoke('cmd_help_open', { theme: 'light' }); return 1")
    $ht = $null
    for ($i = 0; $i -lt 30; $i++) { $ht = @((Invoke-RestMethod "http://127.0.0.1:$hp/json" -TimeoutSec 3) | Where-Object { $_.type -eq 'page' -and $_.url -match '/help\.html' }); if ($ht.Count) { break }; Start-Sleep -Milliseconds 250 }
    if ($ht.Count) {
        $hws = New-Object System.Net.WebSockets.ClientWebSocket
        $hws.ConnectAsync([Uri]$ht[0].webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
        $expr = "(async () => { if (!window.__TAURI_INTERNALS__) return 'no ipc'; const out = []; for (const c of ['cmd_ai_enabled', 'cmd_ai_get', 'cmd_ai_reset']) { try { await window.__TAURI_INTERNALS__.invoke(c, {}); out.push('ALLOWED'); } catch (e) { out.push('denied'); } } return out.join(','); })()"
        $msg = @{ id = 1; method = 'Runtime.evaluate'; params = @{ expression = $expr; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 6 -Compress
        $b = [Text.Encoding]::UTF8.GetBytes($msg)
        $hws.SendAsync([ArraySegment[byte]]$b, 'Text', $true, [Threading.CancellationToken]::None).Wait()
        $buf = New-Object byte[] 65536
        $sb = New-Object Text.StringBuilder
        do { $rr = $hws.ReceiveAsync([ArraySegment[byte]]$buf, [Threading.CancellationToken]::None).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $rr.Count)) } while (-not $rr.EndOfMessage)
        $r = ($sb.ToString() | ConvertFrom-Json).result.result.value
        $hws.Dispose()
    } else { $r = 'help window not found' }
    T 'A15 The Help window cannot call the AI commands' $r ($r -eq 'no ipc' -or $r -eq 'denied,denied,denied')
    $r = J "$P return (await invoke('cmd_ai_get')).config.enabled"
    T 'A15 ...and the settings are unchanged' $r ($r -eq $true)

    # A16 Reset to defaults: off, keys and model lists removed.
    $r = J "$P resetSettings(); await pause(800); return JSON.stringify([await invoke('cmd_ai_enabled'), ai.timer, ai.view.keys.compatible])"
    T 'A16 Reset turns the assistant off and stops its timer' $r ($r -eq '[false,0,"none"]')
    $left = @(Get-ChildItem "$data\ai-keys" -File -ErrorAction SilentlyContinue).Count
    # v2.3.0 Stage C: a removed key leaves a key-less removal record (new credential tag), so every
    # profile's key state must read none; the records themselves hold no key (Rust secrets tests).
    $ks = J "$P const k = (await invoke('cmd_ai_get')).keys; return Object.keys(k).sort().map(p => p + '=' + k[p]).join(',')"
    T 'A16 Reset removed every key (key states none; only key-less removal records left) and the model cache' "keys=$left states=$ks models=$(Test-Path "$data\ai-models.json")" ($ks -notmatch '=saved' -and $ks -match '=none' -and -not (Test-Path "$data\ai-models.json"))
    $hits = (Find-Key $SENT $data) + (Find-Key $SENT2 $data)
    T 'A16 Neither key is anywhere in the data folder' $hits ($hits -eq '')
    Stop-App

    # ================= B: native adapters (fixture build) =================
    if (-not (Test-Path $FixtureExe)) {
        T 'B00 Fixture build present (part B)' 'not built: part B NOT RUN' $false
    } else {
        Clear-Ai
        $env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
        Start-App $FixtureExe $null
        $r = J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); return ai.view.config.enabled"
        T 'B00 Fixture build: assistant turned on' $r ($r -eq $true)
        $expect = @{
            openai    = @{ rec = 'gpt-5-mini|dall-e-3'; msg = 'Connected. 3 models listed.'; log = 'GET /v1/models kind=bearer auth=ok ver=' }
            anthropic = @{ rec = 'claude-sonnet-4-5,claude-haiku-4-5|'; msg = 'Connected. 2 models listed.'; log = 'GET /v1/models?limit=1000 kind=xapi auth=ok ver=2023-06-01 | GET /v1/models?limit=1000&after_id=claude-sonnet-4-5 kind=xapi auth=ok ver=2023-06-01' }
            gemini    = @{ rec = 'gemini-2.5-flash|text-embedding-004'; msg = 'Connected. 3 models listed.'; log = 'GET /v1beta/models?pageSize=1000 kind=goog auth=ok ver= | GET /v1beta/models?pageSize=1000&pageToken=page2 kind=goog auth=ok ver=' }
        }
        Set-Content "$work\compat-models.txt" 'gpt-5-mini,gpt-5,dall-e-3'
        foreach ($prov in 'openai', 'anthropic', 'gemini') {
            Mock-Reset
            $r = J "$P await setVal('ai-provider', '$prov'); await click('ai-refresh'); return st()"
            T "B01 $prov without a key: refused before any request" "$r / $((Mock-Lines) -join ' | ')" ($r -eq 'Enter an API key first.' -and (Mock-Lines).Count -eq 0)
            $r = J "$P document.getElementById('ai-key').value = '$SENT'; await click('ai-key-save'); await click('ai-test'); return st()"
            $l = (Mock-Lines) -join ' | '
            T "B02 $prov discovers models with its own auth header and paging" "$r / $l" ($r -eq $expect[$prov].msg -and $l -eq $expect[$prov].log)
            $r = J "$P return ai.models.models.filter(m => m.recommended).map(m => m.id).join(',') + '|' + ai.models.models.filter(m => m.text === false).map(m => m.id).join(',')"
            T "B03 $prov recommended and non-text models" $r ($r -eq $expect[$prov].rec)
        }
        # Keys are kept per provider: replacing OpenAI's leaves the others alone.
        $r = J "$P await setVal('ai-provider', 'openai'); document.getElementById('ai-key').value = '$SENT2'; await click('ai-key-save'); await click('ai-test'); const t = st(); const v = await invoke('cmd_ai_get'); return [t, v.keys.openai, v.keys.anthropic, v.keys.gemini].join('|')"
        T 'B04 Replacing one provider''s key leaves the others; the wrong key is reported' $r ($r -match '\|saved\|saved\|saved$' -and $r -notmatch '^Connected')
        Mock-Reset
        $r = J "$P await setVal('ai-provider', 'anthropic'); await click('ai-test'); return st()"
        T 'B04 Anthropic still uses its own key' "$r / $((Mock-Lines) -join ' | ')" ($r -eq 'Connected. 2 models listed.')
        $r = J "$P resetSettings(); await pause(800); return String(await invoke('cmd_ai_enabled'))"
        T 'B05 Reset after the fixture run' $r ($r -eq 'false')
        Stop-App
        Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL
    }
} finally {
    try { Stop-App } catch {}
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
    Clear-Ai
}

$results | Format-Table -AutoSize -Wrap | Out-String -Width 260
"PASS: $(@($results | Where-Object Result -eq 'PASS').Count)  FAIL: $(@($results | Where-Object Result -eq 'FAIL').Count)"
