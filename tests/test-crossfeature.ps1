param(
    # A test-only build with the features ai-fixture,test-hooks,ghsync-fixture (never distribute it):
    # the AI providers are replaced by a fake provider on 127.0.0.1, and GitHub Sync may use a local
    # file:// remote when NOTEPADMD_GHSYNC_FIXTURE=1.
    [string]$Exe = "F:\nmd-regress\target-xf\release\notepad-md.exe"
)
# Cross-feature workflow, end to end through the real window (full regression, 2026-12-17).
# One continuous user journey across features that are otherwise tested apart:
#   open a Vault note -> edit and save it -> switch Edit / Split / Preview -> search across tabs ->
#   an AI Keyword Alias -> approve the generated note -> save it to the Vault -> GitHub Sync to an
#   isolated remote (a local bare repository).
# Then the cancellation and failure variants: AI stop, AI provider error, a rejected proposal,
# a cancelled Save to Vault, a sync refused while a synced tab has unsaved edits, and a sync whose
# remote has gone. Disposable folders in the test directory only, a fake key, a fake Git identity,
# no network. Nothing here touches the owner's Vault, settings, history or GitHub.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 60000))])" }
function JS([string]$s) { return ($s -replace '\\', '\\' -replace "'", "\'") }
$enc = New-Object Text.UTF8Encoding($false)
function W([string]$p, [string]$t) { New-Item -ItemType Directory (Split-Path $p) -Force | Out-Null; [IO.File]::WriteAllText($p, $t, $enc) }
function Read-Utf8([string]$p) { [IO.File]::ReadAllText($p, $enc) }
function G([string]$dir) {
    $out = & git -c user.name=Fixture -c user.email=fixture@example.invalid -c core.autocrlf=false -C $dir @args 2>&1
    if ($LASTEXITCODE) { throw "git $args failed in ${dir}: $out" }
    return $out
}

if (-not (Test-Path $Exe)) {
    T 'Combined fixture build present (ai-fixture,test-hooks,ghsync-fixture)' $Exe $false
    $results | Format-Table -AutoSize | Out-String -Width 300 | Write-Host
    exit 1
}

# ---------- Fixtures ----------
$data = "$sp\appdata"
$root = "$sp\xf"
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $root, "$root\bodies" | Out-Null
foreach ($f in @('ai-config.json', 'ai-models.json', 'ai-keys', 'ai-history.json', 'ai-usage.json', 'ai-provenance.key', 'github-sync.json', 'github-sync')) { Remove-Item "$data\$f" -Recurse -Force -ErrorAction SilentlyContinue }

$remote = "$root\remote.git"
$fileUrl = 'file:///' + $remote.Replace('\', '/')
$work = "$root\work"
G $root init -q --bare -b main remote.git | Out-Null
G $root clone -q $fileUrl work 2>$null | Out-Null
G $work config user.name Fixture | Out-Null
G $work config user.email fixture@example.invalid | Out-Null
G $work config core.autocrlf false | Out-Null
$V = "$work\Notes"
W "$V\Meeting.md" "# Meeting`n`nZQXMEET agenda for the launch`n`n| Item | Owner |`n|------|-------|`n| Budget | Ana |`n"
W "$V\Ideas.md" "# Ideas`n`nZQXIDEA a launch party idea`n"
W "$work\Outside\o.md" "outside the sync folder`n"
G $work add -A | Out-Null
G $work commit -q -m seed | Out-Null
G $work push -q -u origin main 2>$null | Out-Null
$VJ = JS $V
$seedHead = (G $work rev-parse HEAD)

# A copy in the test folder (so Start-App's clean-up finds it), under its own name.
$fx = "$sp\xf-fixture\notepad.md.exe"
New-Item -ItemType Directory (Split-Path $fx) -Force | Out-Null
Copy-Item $Exe $fx -Force

# ---------- The fake provider (OpenAI Responses shape) ----------
# The newest user turn's last "@word" picks the reply: @r the text in reply.txt, @e500 a server
# error, @hang one word then silence; anything else a short reply. Each body is saved.
$SENT = 'sk-TESTSENTINEL-xfeature-000000000000000000'
$mockLog = "$root\mock.log"
function Posts { if (Test-Path $mockLog) { @(Get-Content $mockLog | Where-Object { $_ -match '^POST' }) } else { @() } }
function Mock-Reset { Set-Content $mockLog '' -NoNewline; Get-ChildItem "$root\bodies" -File -ErrorAction SilentlyContinue | Remove-Item -Force }
function Reply([string]$t) { [IO.File]::WriteAllText("$root\reply.txt", $t.Replace("`r`n", "`n"), $enc) }
function Last-Body { $f = @(Get-ChildItem "$root\bodies" -File | Sort-Object Name); if (-not $f.Count) { return '' }; Read-Utf8 $f[$f.Count - 1].FullName }
$port = Get-Random -Minimum 20000 -Maximum 40000
Mock-Reset
$job = Start-Job -ArgumentList $port, $root -ScriptBlock {
    param($port, $work)
    $handler = {
        param($c, $work, $lock)
        $q = $c.Request
        $path = $q.Url.AbsolutePath
        $body = ''
        if ($q.HasEntityBody) { $sr = New-Object IO.StreamReader($q.InputStream, [Text.Encoding]::UTF8); $body = $sr.ReadToEnd(); $sr.Dispose() }
        $newest = $body
        try {
            $o = $body | ConvertFrom-Json
            $arr = $(if ($o.input) { $o.input } elseif ($o.messages) { $o.messages } else { $null })
            if ($arr) { $u = @($arr | Where-Object { $_.role -eq 'user' }); if ($u.Count) { $newest = $u[$u.Count - 1] | ConvertTo-Json -Depth 8 -Compress } }
        } catch {}
        $ms = [regex]::Matches($newest, '@([a-z0-9]+)')
        $scen = if ($ms.Count) { $ms[$ms.Count - 1].Groups[1].Value } else { 'hello' }
        [Threading.Monitor]::Enter($lock)
        try {
            [IO.File]::AppendAllText("$work\mock.log", "$($q.HttpMethod) $path scen=$scen`n")
            if ($q.HttpMethod -eq 'POST') { $n = @(Get-ChildItem "$work\bodies" -File).Count + 1; [IO.File]::WriteAllText(("$work\bodies\{0:D4}.json" -f $n), $body, (New-Object Text.UTF8Encoding($false))) }
        } finally { [Threading.Monitor]::Exit($lock) }
        $r = $c.Response
        if ($path -notlike '*/responses') {
            $b = [Text.Encoding]::UTF8.GetBytes('{"object":"list","data":[{"id":"mock-model","object":"model"}]}')
            $r.ContentType = 'application/json'; $r.OutputStream.Write($b, 0, $b.Length); $r.Close(); return
        }
        if ($scen -eq 'e500') {
            $r.StatusCode = 500
            $b = [Text.Encoding]::UTF8.GetBytes('{"error":{"type":"api_error","message":"Internal server error"}}')
            $r.ContentType = 'application/json'; $r.OutputStream.Write($b, 0, $b.Length); $r.Close(); return
        }
        $r.StatusCode = 200
        $r.ContentType = 'text/event-stream'
        $r.SendChunked = $true
        $out = $r.OutputStream
        $W = { param($s) $b = [Text.Encoding]::UTF8.GetBytes($s); $out.Write($b, 0, $b.Length); $out.Flush() }
        $Ev = { param($name, $json) "event: $name`ndata: $json`n`n" }
        $Text = { param($t) $j = ConvertTo-Json -InputObject ([string]$t) -Compress; & $Ev 'response.output_text.delta' ('{"type":"response.output_text.delta","delta":' + $j + '}') }
        $End = & $Ev 'response.completed' '{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":900,"input_tokens_details":{"cached_tokens":0},"output_tokens":40,"output_tokens_details":{"reasoning_tokens":0}}}}'
        try {
            switch ($scen) {
                'hang' { & $W (& $Text 'Waiting'); Start-Sleep -Seconds 40 }
                'r' { $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8); & $W (& $Text $t); & $W $End }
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
    $deadline = (Get-Date).AddMinutes(20)
    while ((Get-Date) -lt $deadline) {
        $t = $l.GetContextAsync()
        while (-not $t.Wait(500)) { if ((Get-Date) -ge $deadline) { break } }
        if (-not $t.IsCompleted) { break }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($t.Result).AddArgument($work).AddArgument($lock)
        [void]$ps.BeginInvoke()
    }
    $l.Stop()
}
for ($i = 0; $i -lt 40; $i++) { try { Invoke-WebRequest "http://127.0.0.1:$port/v1/models" -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 250 } }
Mock-Reset

# ---------- Page helpers ----------
$wait = "const until = async (f, ms=20000) => { const t=Date.now(); while (!(await f()) && Date.now()-t < ms) await new Promise(r=>setTimeout(r,40)); return await f(); }; const pause = (ms) => new Promise(r=>setTimeout(r,ms)); const E = (id) => document.getElementById(id);"
$set = "const setVal = async (id, v) => { const el = E(id); el.value = v; el.dispatchEvent(new Event('change')); await pause(400); }; const setChk = async (id, v) => { const el = E(id); if (el.checked !== v) { el.checked = v; el.dispatchEvent(new Event('change')); } await pause(400); }; const click = async (id) => { E(id).click(); await pause(150); await until(() => !ai.busy); await pause(300); };"
$chat = "const send = async (text) => { const i = E('ai-input'); i.focus(); i.value = text; i.dispatchEvent(new Event('input')); await pause(300); i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=25000) => until(() => !aiChat.req, ms); const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const lastUser = () => [...aiChat.conv.messages].reverse().find(m => m.role === 'user'); const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(300); } }; const intent = async (on) => { if (!!aeState.intent !== on) E('ai-edit-intent').click(); await pause(100); }; const cardOf = (p) => E('ai-log').querySelector('.ai-edit[data-pid=\x22' + p.id + '\x22]'); const press = async (p, a) => { const c = cardOf(p); const b = c && c.querySelector('button[data-act=\x22' + a + '\x22]'); if (!b) return 'no ' + a; b.click(); await until(() => !p.busy, 10000); await pause(250); return 'ok'; };"
$vault = "const nameBox = async (v) => { await until(() => !E('vault-save-dlg').classList.contains('hidden')); const i = E('vault-save-input'); const shown = i.value; if (v === null) E('vault-save-cancel').click(); else { i.value = v; E('vault-save-go').click(); } await pause(120); return shown; }; const byPath = (p) => docs.find(d => d.path && samePath(d.path, p));"
$gh = "const toastText = () => { const t = E('app-toast'); return t && t.classList.contains('show') ? t.textContent : ''; }; const clearToast = () => { const t = E('app-toast'); if (t) { t.textContent = ''; t.classList.remove('show'); } }; const clickSync = async () => { clearToast(); E('tb-ghsync').click(); const started = ghs.busy; await until(() => !ghs.busy, 60000); await pause(80); return (started ? '' : 'NOT-STARTED ') + toastText(); }; const cfg = () => invoke('cmd_ghsync_get');"
$P = "$wait $set $chat $vault $gh"

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
$env:NOTEPADMD_TEST_HOOKS = '1'
$env:NOTEPADMD_GHSYNC_FIXTURE = '1'
try {
    Start-App $fx $null
    J "dialogApi.message = async (m) => { (window.__msgs = window.__msgs || []).push(String(m)); }; window.__errs = []; window.addEventListener('error', (e) => window.__errs.push(String(e.message))); window.addEventListener('unhandledrejection', (e) => window.__errs.push(String(e.reason))); return 1" | Out-Null

    # ================= Setup: Vault, AI (fake provider, write access, an alias), GitHub Sync =================
    $r = J "$P vaultSetRoot('$VJ'); await until(() => vault.state === 'ok' && document.querySelectorAll('#vault-body .vault-row[data-key]').length > 0); return vault.state"
    T 'XF00 Setup: Vault on the disposable synced folder' $r ($r -eq 'ok')
    $r = J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', 'openai'); if ((ai.view.keys || {}).openai !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', 'gpt-5-mini'); E('ai-model-use').click(); await pause(700); await setChk('ai-write', true); await setChk('ai-approval', true); await setChk('ai-alias-on', true); E('ai-alias-add').click(); await pause(150); const rs = [...E('ai-alias-list').querySelectorAll('.ai-alias-row')]; const row = rs[rs.length - 1]; row.querySelector('.ai-alias-kw').value = 'mkplan'; const t = row.querySelector('.ai-alias-in'); t.value = 'Write a launch plan note @r'; t.dispatchEvent(new Event('change')); await pause(800); const c = ai.view.config; closeSettings(); await pause(300); return JSON.stringify([c.enabled, c.provider, c.writeEnabled, c.approvalRequired, c.aliases.enabled, c.aliases.items.map(x => x.keyword)])"
    T 'XF00 Setup: AI on (fake provider), write access with approval, alias mkplan saved' $r ($r -eq '[true,"openai",true,true,true,["mkplan"]]')
    $r = J "$P const res = await invoke('cmd_ghsync_set', { config: { ...(await cfg()), enabled: true, remoteUrl: '$(JS $fileUrl)', folder: '$VJ', hideSuccess: false, checkOnStartup: false } }); await refreshGhsyncPage(); return JSON.stringify([Object.keys(res.errors), !E('tb-ghsync-group').hidden])"
    T 'XF00 Setup: GitHub Sync on, local bare remote, folder = the Vault folder' $r ($r -eq '[[],true]')
    $cfgText = (Get-ChildItem $data -File -Filter 'ai-config.json' | ForEach-Object { Read-Utf8 $_.FullName }) -join ''
    T 'XF00 The key is not stored in the settings file in plain text' "len=$($cfgText.Length)" (-not $cfgText.Contains($SENT))

    # ================= 1. Open a Vault note, edit it, save it =================
    $MJ = JS "$V\Meeting.md"
    $r = J "$P await vaultOpenFile('$MJ'); await until(() => byPath('$MJ')); const d = byPath('$MJ'); const before = d.content; applyEdit(d, d.content.length, d.content.length, '\nZQXEDIT added in the editor\n'); const dirty = d.dirty; const ok = await saveDocGeneric(d); await pause(200); return JSON.stringify([before.includes('ZQXMEET'), dirty, ok !== false, d.dirty, activeId === d.id])"
    $m = Read-Utf8 "$V\Meeting.md"
    T 'XF01 Vault note opened, edited, saved: the file on disk has the edit, the tab is clean' "$r disk=$($m.Contains('ZQXEDIT'))" ($r -eq '[true,true,true,false,true]' -and $m.Contains('ZQXEDIT') -and $m.Contains('| Budget | Ana |') -and $m.StartsWith('# Meeting'))

    # ================= 2. Switch Edit / Split / Preview: nothing changes in the text =================
    $r = J "$P const d = byPath('$MJ'); const c0 = d.content; const seen = []; for (const mode of ['split', 'preview-only', 'split-pe', 'edit-only', 'split']) { setLayoutMode(mode); await pause(350); seen.push([mode, d.content === c0, !!d.dirty].join(':')); } const cell = preview.querySelector('td'); return JSON.stringify([seen, !!cell, cell ? cell.textContent : ''])"
    $m2 = Read-Utf8 "$V\Meeting.md"
    T 'XF02 Mode switches keep the text byte-for-byte and the tab clean; the table renders in Preview' $r ($r -eq '[["split:true:false","preview-only:true:false","split-pe:true:false","edit-only:true:false","split:true:false"],true,"Budget"]' -and $m2 -ceq $m)

    # ================= 3. Search across tabs =================
    $IJ = JS "$V\Ideas.md"
    $r = J "$P await vaultOpenFile('$IJ'); await until(() => byPath('$IJ')); openFindBar(true); await pause(300); advScope.value = 'all'; advScope.dispatchEvent(new Event('change')); advFind.value = 'launch'; advFind.dispatchEvent(new Event('input')); await pause(700); const files = [...new Set(findState.rows.map(r => tabTitle(r.doc)))].sort(); const n = findState.rows.length; advScope.value = 'tab'; advScope.dispatchEvent(new Event('change')); advFind.value = ''; advFind.dispatchEvent(new Event('input')); await pause(300); return JSON.stringify([files, n])"
    T 'XF03 Advanced find in all tabs finds the word in both Vault notes' $r ($r -match '^\[\["Ideas(\.md)?","Meeting(\.md)?"\],[2-9]\]$')

    # ================= 4. AI alias -> a generated note -> approve -> save to Vault -> sync =================
    Reply ("Here is the plan.`n`n" + '```nmd-new Launch Plan' + "`n# Launch Plan`n`nZQXPLAN step one: budget with Ana`n" + '```' + "`n")
    Mock-Reset
    $r = J "$P await panel(); await intent(true); await send('mkplan for the launch'); await idle(); await pause(400); const m = last(); const u = lastUser(); const p = m.edits && m.edits.items && m.edits.items[0]; window.__xfP = p; return JSON.stringify([m.state, u.text, u.typedText, p ? p.kind : '', p ? p.name : '', p ? p.status : ''])"
    $body = Last-Body
    T 'XF04 Alias expanded once at send; the provider gets the expansion, not the keyword' "$r posts=$(@(Posts).Count)" ($r -eq '["complete","Write a launch plan note @r for the launch","mkplan for the launch","new","Launch Plan","pending"]' -and $body.Contains('Write a launch plan note @r for the launch') -and -not $body.Contains('mkplan for') -and @(Posts).Count -eq 1)
    T 'XF04 No key in the request body' "len=$($body.Length)" (-not $body.Contains($SENT))
    $r = J "$P const p = window.__xfP; const n0 = docs.length; const a = await press(p, 'ae-apply'); const d = getActive(); return JSON.stringify([a, p.status, docs.length - n0, !d.path, d.dirty, tabTitle(d), d.content.includes('ZQXPLAN')])"
    T 'XF05 Approve: the note opens as a new unsaved tab with the generated text' $r ($r -match '^\["ok","applied",1,true,true,"Launch Plan(\.md)?",true\]$')
    $r = J "$P const d = getActive(); const pr = saveDocToVault(d); const shown = await nameBox('Launch Plan.md'); const ok = await pr; await pause(200); return JSON.stringify([shown, ok, d.dirty, !!d.path && samePath(d.path, '$VJ\\Launch Plan.md')])"
    T 'XF06 Save to Vault: suggested name, saved into the Vault folder, tab clean and pointing at the file' "$r exists=$(Test-Path "$V\Launch Plan.md")" ($r -match '^\["Launch Plan(\.md)?",true,false,true\]$' -and (Test-Path "$V\Launch Plan.md") -and (Read-Utf8 "$V\Launch Plan.md").Contains('ZQXPLAN'))
    $r = J "$P await vaultRefresh(); await pause(500); return !!document.querySelector('#vault-body .vault-row[data-key=\x22' + CSS.escape(vkey('$VJ\\Launch Plan.md')) + '\x22]')"
    T 'XF06 The Vault tree lists the new note' $r ($r -eq 'true')

    $headBefore = (G $work rev-parse HEAD)
    $r = J "$P return await clickSync()"
    $head = (G $work rev-parse HEAD)
    $files = @(G $work diff-tree --no-commit-id --name-only -r $headBefore $head) -join ','
    $st = (G $work status --porcelain) -join ','
    T 'XF07 Sync: one commit sent to the isolated remote' $r ($r -eq 'GitHub Sync complete: 1 commit sent to GitHub.')
    T 'XF07 The remote has exactly the edited note and the new note; nothing outside the folder; tree clean' "$files | st=[$st]" ((G $remote rev-parse main) -eq $head -and $files -eq 'Notes/Launch Plan.md,Notes/Meeting.md' -and $st -eq '')
    $remoteText = (& git -C $remote show "main:Notes/Launch Plan.md") -join "`n"
    T 'XF07 The remote copy has the generated text' "len=$($remoteText.Length)" ($remoteText.Contains('ZQXPLAN'))

    # ================= Cancellation and failure variants =================
    # C1 AI: Stop while a reply streams. No proposal; the request is gone; the panel is usable.
    Mock-Reset
    $r = J "$P await send('mkplan slowly @hang'); await until(() => aiChat.req && !E('ai-stop').hidden, 8000); await pause(600); E('ai-stop').click(); await idle(10000); await pause(400); const m = last(); return JSON.stringify([m.role, m.state, !!(m.edits && m.edits.items && m.edits.items.length), !aiChat.req, E('ai-stop').hidden, !E('ai-input').disabled])"
    $active = J "$P return JSON.stringify(await invoke('cmd_ai_chat_active'))"
    T 'XF08 AI stop: the reply is marked stopped, no proposal, no request left running, input usable' "$r active=$active" ($r -match '^\["assistant","(stopped|cancelled|canceled)",false,true,true,true\]$' -and $active -eq '0')

    # C2 AI: provider error. Shown as an error; no proposal; no tab, no file.
    $nDocs = J "$P return docs.length"
    $r = J "$P await send('mkplan again @e500'); await idle(); await pause(400); const m = last(); return JSON.stringify([m.state, !!(m.edits && m.edits.items && m.edits.items.length), docs.length])"
    T 'XF09 AI provider error: an error reply, no proposal, no new tab' $r ($r -eq "[`"error`",false,$nDocs]")

    # C3 AI: a proposal rejected. No tab opens; nothing written.
    Reply ("Another.`n`n" + '```nmd-new Rejected Note' + "`nZQXREJ`n" + '```' + "`n")
    $r = J "$P await send('mkplan a second one'); await idle(); await pause(400); const m = last(); const p = m.edits && m.edits.items && m.edits.items[0]; const n0 = docs.length; const a = p ? await press(p, 'ae-reject') : 'none'; return JSON.stringify([a, p && p.status, docs.length - n0, docs.some(d => d.content.includes('ZQXREJ'))])"
    T 'XF10 Reject: proposal marked rejected, no tab, no text anywhere' $r ($r -eq '["ok","rejected",0,false]')

    # C4 Save to Vault cancelled: the tab stays unsaved, no file is created, sync has nothing to send.
    $r = J "$P const d = makeDoc(null, 'ZQXCANCEL draft', { lang: 'markdown' }); addDocAndActivate(d); markDirty(d); const pr = saveDocToVault(d); await nameBox(null); const ok = await pr; return JSON.stringify([ok, d.dirty, !d.path])"
    $cancelFiles = @(Get-ChildItem $V -File | Where-Object { (Read-Utf8 $_.FullName).Contains('ZQXCANCEL') }).Count
    T 'XF11 Save to Vault cancelled: nothing saved, tab still unsaved, no file in the Vault' "$r files=$cancelFiles" ($r -eq '[false,true,true]' -and $cancelFiles -eq 0)
    $r = J "$P return await clickSync()"
    T 'XF11 Sync after the cancel: nothing to send (the untitled draft is outside the folder)' $r ($r -eq 'GitHub Sync complete. Nothing to send.')

    # C5 A synced note with unsaved edits: the sync is refused before Git runs; nothing changes.
    $h0 = (G $work rev-parse HEAD); $rm0 = (G $remote rev-parse main)
    $r = J "$P const d = byPath('$MJ'); setActiveTab(d.id); applyEdit(d, 0, 0, 'ZQXDIRTY '); const t = await clickSync(); return JSON.stringify([t, d.dirty])"
    T 'XF12 Sync refused while a synced tab has unsaved edits; HEAD and remote unchanged; the edit kept' $r ($r -eq '["GitHub Sync: Save or close edited sync files first.",true]' -and (G $work rev-parse HEAD) -eq $h0 -and (G $remote rev-parse main) -eq $rm0)
    $r = J "$P const d = byPath('$MJ'); const ok = await saveDocGeneric(d); return JSON.stringify([ok !== false, d.dirty])"
    T 'XF12 Saved afterwards: the edit is on disk' $r ($r -eq '[true,false]' -and (Read-Utf8 "$V\Meeting.md").StartsWith('ZQXDIRTY '))

    # C6 The remote has gone: the sync fails in plain words (no path, URL or Git output); the local
    # commit, if made, is kept for the next sync; the files are untouched; nothing is lost.
    Rename-Item $remote "$root\remote-gone.git"
    $disk0 = Read-Utf8 "$V\Meeting.md"
    $r = J "$P return await clickSync()"
    T 'XF13 Remote unavailable: the sync fails with a plain message (no path, URL or Git output)' $r ($r -like 'GitHub Sync*' -and $r -notmatch 'complete' -and $r -notmatch 'remote\.git|file:|fatal|xf\\|NOT-STARTED')
    T 'XF13 The files are untouched; the working tree keeps the change (committed or not)' "" ((Read-Utf8 "$V\Meeting.md") -ceq $disk0)
    Rename-Item "$root\remote-gone.git" $remote
    $r = J "$P return await clickSync()"
    $st = (G $work status --porcelain) -join ','
    T 'XF14 Remote back: the next sync sends the change; remote = HEAD; tree clean' "$r st=[$st]" ($r -like 'GitHub Sync complete*' -and (G $remote rev-parse main) -eq (G $work rev-parse HEAD) -and $st -eq '' -and ((& git -C $remote show 'main:Notes/Meeting.md') -join "`n").StartsWith('ZQXDIRTY '))

    # ================= Integrity, privacy, health =================
    $ghText = (Get-ChildItem $data -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^ai-keys' -and $_.FullName -notmatch '\\(wv2data|EBWebView)\\' } | ForEach-Object { try { Read-Utf8 $_.FullName } catch { '' } }) -join ''
    T 'XF15 No app data file holds the key in plain text' "files scanned" (-not $ghText.Contains($SENT))
    $outside = Read-Utf8 "$work\Outside\o.md"
    T 'XF15 The file outside the sync folder was never touched' $outside ($outside -eq "outside the sync folder`n")
    $r = J "$P return JSON.stringify([(window.__errs || []).length, (window.__msgs || []).length])"
    T 'XF16 No uncaught page errors during the whole journey' $r ($r -match '^\[0,')
    T 'XF17 The suite ran to the end' 'yes' $true
} catch {
    # A script error is a failure, never a silent stop with only the earlier passes counted.
    T 'XF17 The suite ran to the end' "aborted: $($_.Exception.Message) @ line $($_.InvocationInfo.ScriptLineNumber)" $false
} finally {
    Stop-App
    Remove-Item Env:NOTEPADMD_AI_FIXTURE_URL, Env:NOTEPADMD_TEST_HOOKS, Env:NOTEPADMD_GHSYNC_FIXTURE -ErrorAction SilentlyContinue
    Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue
}

$results | Format-Table -AutoSize | Out-String -Width 300 | Write-Host
$fail = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
Write-Host "PASS: $($results.Count - $fail)  FAIL: $fail"
if ($fail) { exit 1 }
