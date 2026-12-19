param(
    [string]$Exe = "$PSScriptRoot\..\src-tauri\target\release\notepad-md.exe",
    # TY, M, G or empty for all.
    [string]$Only = '',
    # 'before' records the typography as it is (no typography assertions); 'after' asserts the targets.
    [string]$Tag = 'after'
)
# AI Assistant v2.3.0, stage 3, end to end through the real window. Needs a test build (features
# ai-fixture,test-hooks): the provider hosts are replaced by a fake provider on this PC (an
# HttpListener on 127.0.0.1, given in NOTEPADMD_AI_FIXTURE_URL). No request leaves the PC. Files and
# keys are synthetic.
#   TY: AI Assistant typography and spacing: computed styles of every content type, in the
#       streaming, interrupted and restored states, narrow and expanded, both themes, and emulated
#       display scaling (CDP device metrics: emulation, not Windows DPI scaling). Screenshots.
#   M:  context menus (008/009): the selection decides the menu in the preview and the editor; the
#       table menu for unselected text and empty cells; standard items and Translate in the spelling
#       menu; no translation request on hover or opening; keyboard, Escape and focus; screen edges;
#       read-only; clipboard and undo; protected blocks.
#   G:  grouped document changes (011): Apply all / Undo all; a stale or closed target or a blocked
#       group changes no document; Reject all; no per-change Apply in a group.
$sp = . "$PSScriptRoot\testdir.ps1"
. "$PSScriptRoot\harness.ps1"
$results = New-Object System.Collections.ArrayList
function T([string]$name, $actual, [bool]$pass) {
    $res = $(if ($pass) { 'PASS' } else { 'FAIL' })
    [void]$results.Add([pscustomobject]@{ Test = $name; Result = $res; Actual = "$actual" })
    Write-Host "$res  $name  ::  $actual"
}
function J([string]$js) { Eval "Promise.race([(async () => { try { $js } catch (e) { return 'EXC ' + e.message + ' @ ' + (e.stack||'').split('\n')[1]; } })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 45000))])" }
function Run([string]$s) { return (-not $Only) -or ($Only -split ',' -contains $s) }

$data = "$sp\appdata"
$work = "$sp\work-ai230s3"
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $work, "$work\bodies" | Out-Null
$shots = "$sp\results\typo-$Tag"
Remove-Item $shots -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $shots -Force | Out-Null
$hist = "$data\ai-history.json"
$aiFiles = @("$data\ai-config.json", "$data\ai-models.json", "$data\ai-keys", $hist, "$data\ai-history.damaged.json", "$data\ai-history.json.tmp", "$data\ai-usage.json", "$data\ai-usage.damaged.json", "$data\ai-usage.json.tmp")
function Clear-Ai { foreach ($f in $aiFiles) { Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue } }
$mockLog = "$work\mock.log"
function Mock-Reset { Set-Content $mockLog '' -NoNewline; Get-ChildItem "$work\bodies" -File -ErrorAction SilentlyContinue | Remove-Item -Force }
function Hash1([string]$p) { (Get-FileHash $p -Algorithm SHA256).Hash }
function FileCount { @(Get-ChildItem $work -Recurse -File -Force | Where-Object { $_.FullName -notlike "$work\bodies\*" -and $_.Name -notin 'mock.log', 'reply.txt' }).Count }

$SENT = 'sk-TESTSENTINEL-v230-stage3-000000000000000'
$enc = New-Object Text.UTF8Encoding($false)
function W([string]$p, [string]$t) { New-Item -ItemType Directory (Split-Path $p) -Force | Out-Null; [IO.File]::WriteAllText($p, $t, $enc) }
W "$work\doc.md" "# Start`r`n`r`nSynthetic start document.`r`n"
# The table used by the menu checks: English, foreign and mixed text, formatting, a link and an empty cell.
W "$work\table.md" "# Table`r`n`r`n| Lang | Text | Note |`r`n|---|---|---|`r`n| English | Hello world | **strong words** and [a link](https://ex.example/) |`r`n| Icelandic | Þetta er próf |  |`r`n| Mixed | Hello Þetta | ``inline code`` |`r`n`r`nA paragraph after the table.`r`n"
$V = "$work\vault"
W "$V\Projects\plan.md" "- [ ] Buy seeds`r`n- [ ] Build raised bed`r`n"
W "$V\Notes\shop.md" "# Shop`r`n`r`n- milk`r`n- bread`r`n"
$Vjs = $V.Replace('\', '\\')
$Wjs = $work.Replace('\', '\\')
function Reply([string]$t) { [IO.File]::WriteAllText("$work\reply.txt", $t.Replace("`r`n", "`n"), $enc) }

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
        $prov = if ($path -like '*/responses') { 'openai' } else { 'models' }
        $newest = $body
        try {
            $o = $body | ConvertFrom-Json
            $arr = $(if ($o.input) { $o.input } else { $null })
            if ($arr) { $u = @($arr | Where-Object { $_.role -eq 'user' }); if ($u.Count) { $newest = $u[$u.Count - 1] | ConvertTo-Json -Depth 8 -Compress } }
        } catch {}
        $ms = [regex]::Matches($newest, '@([a-z0-9]+)')
        $scen = if ($ms.Count) { $ms[$ms.Count - 1].Groups[1].Value } else { 'hello' }
        [Threading.Monitor]::Enter($lock)
        try {
            [IO.File]::AppendAllText("$work\mock.log", "$($q.HttpMethod) $path prov=$prov scen=$scen`n")
            if ($q.HttpMethod -eq 'POST') { $n = @(Get-ChildItem "$work\bodies" -File).Count + 1; [IO.File]::WriteAllText(("$work\bodies\{0:D4}.json" -f $n), $body, (New-Object Text.UTF8Encoding($false))) }
        } finally { [Threading.Monitor]::Exit($lock) }
        $r = $c.Response
        if ($prov -eq 'models') {
            $b = [Text.Encoding]::UTF8.GetBytes('{"object":"list","data":[{"id":"mock-model","object":"model"}]}')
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
        $Text = { param($t) & $Ev 'response.output_text.delta' ('{"type":"response.output_text.delta","delta":' + (ConvertTo-Json -InputObject ([string]$t) -Compress) + '}') }
        $End = & $Ev 'response.completed' '{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":900,"input_tokens_details":{"cached_tokens":0},"output_tokens":400}}}'
        try {
            switch ($scen) {
                'r' { $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8); & $W (& $Text $t); & $W $End }
                'rf' {
                    $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8)
                    for ($i = 0; $i -lt $t.Length; $i += 3) { & $W (& $Text $t.Substring($i, [Math]::Min(3, $t.Length - $i))) }
                    & $W $End
                }
                'rslow' {
                    # The reply's first half, a pause (the streaming state), then the rest.
                    $t = [IO.File]::ReadAllText("$work\reply.txt", [Text.Encoding]::UTF8)
                    $h = $t.IndexOf('#### ')
                    if ($h -lt 1) { $h = [int]($t.Length / 2) }
                    & $W (& $Text $t.Substring(0, $h))
                    Start-Sleep -Seconds 10
                    & $W (& $Text $t.Substring($h))
                    & $W $End
                }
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
$base = "const E = (id) => document.getElementById(id); const send = async (text) => { const i = E('ai-input'); i.value = text; i.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); await pause(50); }; const idle = async (ms=20000) => until(() => !aiChat.req, ms); const last = () => aiChat.conv.messages[aiChat.conv.messages.length - 1]; const panel = async () => { if (E('ai-panel').classList.contains('hidden')) { E('tb-ai').click(); await pause(300); } }; const lastEl = () => [...E('ai-log').querySelectorAll('.ai-assistant')].pop();"
$P = "$wait $set $base"
$S3 = "const V = '$Vjs'; const W = '$Wjs'; await panel(); const ready = async () => { await pause(350); await acCtxPrepare(); };"
$S4 = "const D = (name) => docs.find(d => d.path && d.path.toLowerCase().endsWith('\\' + name.toLowerCase())); const vfiles = async (paths) => { vaultSetRoot(V); await until(() => vault.state === 'ok' && vault.rows.length > 0); acCtx.files = []; acCtxSetMode('vaultFiles'); await acCtxAddPaths(paths.map(p => V + '\\' + p)); }; const askE = async (text) => { await ready(); await send(text); await idle(); await pause(400); return last(); }; const gb = (act) => lastEl().querySelector('button[data-act=\x22' + act + '\x22]'); const gwait = async (m) => { await until(() => !m.edits.group.busy, 8000); await pause(250); };"
$Q = "$P $S3 $S4"

function Setup-Ai([string]$prov, [string]$model) {
    J "$P openSettings(); showSettingsTab('ai'); await pause(400); await setChk('ai-enabled', true); await setVal('ai-provider', '$prov'); if ((ai.view.keys || {})['$prov'] !== 'saved') { E('ai-key').value = '$SENT'; await click('ai-key-save'); } await setVal('ai-model-manual', '$model'); E('ai-model-use').click(); await pause(700); const c = ai.view.config; closeSettings(); await pause(300); return [c.enabled, c.provider, c.profiles['$prov'].model, aiChat.on].join('|')"
}
function In-Settings([string]$js) { J "$P openSettings(); showSettingsTab('ai'); await pause(500); const __r = await (async () => { $js })(); closeSettings(); await pause(300); return __r;" }
function Set-Write([bool]$w, [bool]$a) {
    $ws = $(if ($w) { 'true' } else { 'false' }); $as = $(if ($a) { 'true' } else { 'false' })
    In-Settings "await setChk('ai-write', $ws); await setChk('ai-approval', $as); return JSON.stringify([ai.view.config.writeEnabled, ai.view.config.approvalRequired])"
}
function Shot([string]$name, [switch]$Panel) {
    $p = @{ format = 'png' }
    if ($Panel) {
        $r = J "const r = document.getElementById('ai-panel').getBoundingClientRect(); return JSON.stringify({ x: r.left, y: r.top, width: r.width, height: r.height, scale: 1 })"
        if ($r -notlike 'EXC*') { $p.clip = ($r | ConvertFrom-Json) }
    }
    $s = Cdp 'Page.captureScreenshot' $p
    if ($s.result.data) { [IO.File]::WriteAllBytes("$shots\$name.png", [Convert]::FromBase64String($s.result.data)) }
}

# ---------- typography measurement (TY) ----------
# Computed styles of every content type of the newest reply, the composer, the title and the
# metadata lines (probes for those not on screen), the gaps between blocks, and overflow.
$TYM = @'
const cs = (el, pseudo) => { if (!el) return null; const s = getComputedStyle(el, pseudo || null); return { fs: s.fontSize, fw: s.fontWeight, lh: s.lineHeight, mt: s.marginTop, mb: s.marginBottom, ff: s.fontFamily.split(',')[0].trim().replace(/"/g, ''), color: s.color }; };
const probe = (cls, tag) => { const el = document.createElement(tag || 'div'); el.className = cls; el.textContent = 'Probe 1.23'; const box = lastEl() || E('ai-log'); box.appendChild(el); const r = cs(el); el.remove(); return r; };
const measure = (msgEl) => {
  const body = msgEl.querySelector('.ai-body');
  const q = (sel) => body.querySelector(sel);
  const o = { state: msgEl.className };
  for (const sel of ['p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'ul', 'ol', 'li', 'li + li', 'li ul', 'table', 'th', 'td', 'blockquote', 'blockquote p', 'a', 'p code', 'pre', 'pre code', 'strong']) o[sel] = cs(q(sel));
  o.first = cs(body.firstElementChild); o.firstTag = body.firstElementChild ? body.firstElementChild.tagName : null;
  o.last = cs(body.lastElementChild); o.lastTag = body.lastElementChild ? body.lastElementChild.tagName : null;
  const kids = [...body.children];
  o.gaps = [];
  for (let i = 1; i < kids.length; i++) { const a = kids[i - 1].getBoundingClientRect(), b = kids[i].getBoundingClientRect(); const ma = parseFloat(getComputedStyle(kids[i - 1]).marginBottom), mb = parseFloat(getComputedStyle(kids[i]).marginTop); o.gaps.push([kids[i - 1].tagName, kids[i].tagName, Math.round((b.top - a.bottom) * 10) / 10, Math.max(ma, mb)]); }
  o.bodyOverflow = body.scrollWidth > body.clientWidth + 1;
  o.msgOverflow = msgEl.scrollWidth > msgEl.clientWidth + 1;
  return o;
};
const all = () => {
  const o = {};
  o.reply = lastEl() ? measure(lastEl()) : null;
  const u = [...E('ai-log').querySelectorAll('.ai-user')].pop();
  o.user = u ? cs(u.querySelector('.ai-body')) : null;
  o.input = cs(E('ai-input')); o.placeholder = cs(E('ai-input'), '::placeholder'); o.title = cs(E('ai-title'));
  o.cost = probe('ai-cost'); o.note = probe('ai-note'); o.noteError = probe('ai-note error'); o.histMeta = probe('ai-hist-meta'); o.unsaved = probe('ai-unsaved', 'span');
  o.webTag = probe('ai-web-tag'); o.editTag = probe('ai-edit-tag'); o.progress = probe('ai-web-progress');
  const st = E('ai-status'); const hid = st.hidden; st.hidden = false; if (!st.textContent) st.textContent = 'Probe'; o.status = cs(st); st.hidden = hid;
  const log = E('ai-log'), pn = E('ai-panel');
  o.panelW = Math.round(pn.getBoundingClientRect().width);
  o.logOverflow = log.scrollWidth > log.clientWidth + 1;
  o.panelOverflow = pn.scrollWidth > pn.clientWidth + 1;
  o.dpr = window.devicePixelRatio; o.vw = innerWidth;
  return o;
};
'@ -replace "`r?`n", ' '

# Stage 3 corrective (004): the sidebar surfaces beyond the conversation text. Real elements where
# they are on screen (Context summary and chip, search fields, buttons, the history status, the web
# note), and probes built inside their real containers for the rest (a Context list item with its
# details, a reply's sources, a proposal card with its review, a failed card), so each takes the
# cascade it has in use. Also how Layout B fits: the strip, the box and the controls.
$TYS = @'
const side = () => {
  const cs = (el) => { if (!el) return null; const s = getComputedStyle(el); return { fs: s.fontSize, lh: s.lineHeight, color: s.color, bc: s.borderTopColor }; };
  const tmp = [];
  const mk = (parent, tag, cls, text) => { const el = document.createElement(tag); if (cls) el.className = cls; if (text != null) el.textContent = text; parent.appendChild(el); return el; };
  const host = lastEl() || E('ai-log');
  const list = E('ai-ctx-list'), ctx = E('ai-ctx'), lh0 = list.hidden, ce0 = ctx.className;
  ctx.classList.remove('ai-ctx-empty'); list.hidden = false;
  const li = mk(list, 'li', 'ai-ctx-item'); tmp.push(li);
  const head = mk(li, 'div', 'ai-ctx-head'); const lab = mk(head, 'span', 'ai-ctx-label', 'S1'); const nm = mk(head, 'span', 'ai-ctx-name', 'plan.md'); const meta = mk(head, 'span', 'ai-ctx-meta', '1.2 KB'); const rm = mk(head, 'button', 'ai-ctx-remove', 'Remove');
  const det = mk(li, 'details'); det.open = true; const sum = mk(det, 'summary', null, 'Show the text'); const ctext = mk(det, 'pre', 'ai-ctx-text', 'excerpt text');
  const sk = mk(list, 'li', 'ai-ctx-item skipped', 'Skipped: too large'); tmp.push(sk);
  const src = mk(host, 'div', 'ai-sources', 'Sources: '); tmp.push(src); const cite = mk(src, 'button', 'ai-cite', 'S1');
  const ws = mk(host, 'div', 'ai-web-sources'); tmp.push(ws); const wc = mk(ws, 'a', 'ai-wcite', '[1]');
  const edits = mk(host, 'div', 'ai-edits'); tmp.push(edits);
  const grp = mk(edits, 'div', 'ai-edit-group pending'); const gh = mk(grp, 'div', 'ai-edit-head', '2 proposed changes from this reply'); const ga = mk(grp, 'div', 'ai-actions'); const gbtn = mk(ga, 'button', null, 'Apply all');
  const card = mk(edits, 'div', 'ai-edit pending'); const eh = mk(card, 'div', 'ai-edit-head', 'Edit plan.md (S1)');
  const rv = mk(card, 'details', 'ai-edit-review'); rv.open = true; const rs = mk(rv, 'summary', null, 'Review the change'); const hk = mk(rv, 'div', 'ai-hunk'); const hl = mk(hk, 'div', 'ai-hunk-line', 'Line 3'); const hp = mk(hk, 'pre', 'ai-del', '- [ ] Buy seeds');
  const ref = mk(edits, 'div', 'ai-edit-refused', '1 proposed change was refused:');
  const failed = mk(edits, 'div', 'ai-edit failed', 'x');
  const note = mk(host, 'div', 'ai-note', 'Not applied. '); tmp.push(note); const nact = mk(note, 'button', 'ai-note-act', 'Retry');
  const ha = mk(host, 'button', 'ai-hist-act', 'Rename'); tmp.push(ha);
  const hc = E('ai-hist-clear'), hcH = hc.hidden; hc.hidden = false;
  const st = E('ai-status'), stH = st.hidden, stT = st.textContent; st.hidden = false; if (!stT) st.textContent = 'Probe';
  /* v2.4.0 Stage 5 (retired UI): no Add file, Vault query or Find controls; the chip is the paperclip button #ai-ctx-pick. */
  const tg = E('ai-ctx-toggle'), tgH = tg.hidden; tg.hidden = false;
  const ei = E('ai-edit-intent'), eiH = ei.hidden; ei.hidden = false;
  const chipSel = E('ai-ctx-pick');
  const o = { primary: {
      ctxLabel: cs(lab), ctxName: cs(nm), ctxRemove: cs(rm), ctxDetails: cs(sum), ctxText: cs(ctext),
      groupHead: cs(gh), editHead: cs(eh), reviewSummary: cs(rs), reviewText: cs(hp), refused: cs(ref),
      btnShow: cs(E('ai-ctx-toggle')), btnAction: cs(gbtn), btnHistAct: cs(ha), btnHistClear: cs(hc), btnNoteAct: cs(nact), histSearch: cs(E('ai-hist-search')) },
    secondary: { ctxSummary: cs(E('ai-ctx-summary')), ctxChip: cs(chipSel), ctxMeta: cs(meta), sources: cs(src), cite: cs(cite), webSources: cs(ws), webCite: cs(wc), hunkLine: cs(hl), histStatus: cs(E('ai-hist-status')), status: cs(st) },
    colours: { status: getComputedStyle(st).color, failedBorder: getComputedStyle(failed).borderTopColor, skipped: getComputedStyle(sk).color, muted: getComputedStyle(meta).color, fg: getComputedStyle(nm).color } };
  /* Layout B: the strip and the box fit; every control is big enough to use and shows its whole label. */
  const strip = E('ai-strip'), box = E('ai-box'), pn = E('ai-panel'), send = E('ai-send');
  const rb = (el) => el.getBoundingClientRect();
  const clipped = [...pn.querySelectorAll('button, select')].filter(b => b.offsetParent && !b.closest('.ai-hist.hidden') && b.textContent.trim() && b.scrollWidth > b.clientWidth + 1).map(b => b.id || b.className || b.textContent.trim().slice(0, 12));
  const small = [E('ai-ctx-chip'), E('ai-web-toggle'), E('ai-send'), gbtn, ha].filter(b => b && b.offsetParent && rb(b).height < 22).map(b => b.id || b.textContent.trim());
  o.fit = { panelW: Math.round(rb(pn).width), stripOverflow: strip.scrollWidth > strip.clientWidth + 1, stripH: Math.round(rb(strip).height), chipW: Math.round(rb(E('ai-ctx-chip')).width), chipInside: rb(E('ai-ctx-chip')).right <= rb(strip).right + 0.5, boxOverflow: box.scrollWidth > box.clientWidth + 1, sendInside: rb(send).right <= rb(box).right + 0.5 && rb(send).bottom <= rb(box).bottom + 0.5, btnH: Math.round(rb(gbtn).height), addH: 0, clipped, small, ctxClipped: ctx.scrollHeight > ctx.clientHeight + 1 && ctx.clientHeight < innerHeight * 0.45 - 2, toggleInside: rb(tg).right <= rb(ctx).right + 0.5 && rb(tg).bottom <= rb(ctx).bottom + 0.5, panelOverflow: pn.scrollWidth > pn.clientWidth + 1 };
  for (const el of tmp) el.remove(); for (const el of [ref, failed]) el.remove();
  list.hidden = lh0; ctx.className = ce0; tg.hidden = tgH; ei.hidden = eiH; hc.hidden = hcH; st.hidden = stH; st.textContent = stT;
  return o;
};
'@ -replace "`r?`n", ' '

$TYREPLY = "# Heading one`n`nIntro paragraph with **strong text**, a [link](https://ex.example/page) and ``inline code``. A long unbroken token follows: https://ex.example/" + ('a' * 140) + "`n`nSecond paragraph of plain text that is long enough to wrap onto more than one line at the narrow panel width.`n`n## Heading two`n`n- Item one`n- Item two`n  - Nested item`n- Item three`n`n### Heading three`n`n1. First`n2. Second`n`n#### Heading four`n`n> A quoted line of text.`n`n##### Heading five`n`n| Column A | Column B |`n|---|---|`n| a1 | b1 |`n| a2 | b2 |`n`n###### Heading six`n`n" + '```js' + "`nconst x = 1; // " + ('long code line ' * 12) + "`n" + '```' + "`n`nClosing paragraph.`n"

$env:NOTEPADMD_AI_FIXTURE_URL = "http://127.0.0.1:$port"
try {
    Clear-Ai
    Start-App $Exe "$work\doc.md"
    Start-Sleep -Seconds 4
    $r = Setup-Ai 'openai' 'gpt-5-mini'
    $r2 = In-Settings "await setChk('ai-history', true); return JSON.stringify([ai.view.config.historyEnabled])"
    T 'Setup: OpenAI gpt-5-mini (fake provider), history on' "$r $r2" ($r -eq 'true|openai|gpt-5-mini|true' -and $r2 -eq '[true]')

    # ================= TY: typography and spacing =================
    if (Run 'TY') {
        Reply $TYREPLY
        $states = [ordered]@{}
        # Streaming: the first half has arrived and the reply is still open.
        J "$P await panel(); themeOverride = 'light'; applyTheme(); acNewConversation(); acSetWidth(360, false); await pause(300); await send('Show me every kind of formatting @rslow'); await until(() => (last().text || '').includes('Heading three'), 15000); await pause(600); return 1" | Out-Null
        $states['streaming'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'streaming-360-light' -Panel
        J "$P await idle(30000); await pause(500); return 1" | Out-Null
        # Complete: narrow and expanded, light and dark.
        $states['complete-360-light'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'complete-360-light' -Panel
        J "$P acSetWidth(260, false); await pause(300); return 1" | Out-Null
        $states['complete-260-light'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'complete-260-light' -Panel
        J "$P acSetWidth(800, false); await pause(300); return 1" | Out-Null
        $states['complete-expanded-light'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'complete-expanded-light' -Panel
        J "$P themeOverride = 'dark'; applyTheme(); acSetWidth(360, false); await pause(400); return 1" | Out-Null
        $states['complete-360-dark'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'complete-360-dark' -Panel
        J "$P acSetWidth(260, false); await pause(300); return 1" | Out-Null
        $states['complete-260-dark'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'complete-260-dark' -Panel
        J "$P themeOverride = 'light'; applyTheme(); acSetWidth(360, false); await pause(400); return 1" | Out-Null
        # Emulated display scaling: the same window in device pixels at a higher scale factor
        # (fewer CSS pixels, more device pixels per CSS pixel). Emulation only, not Windows DPI scaling.
        $vw = J "return JSON.stringify([innerWidth, innerHeight])" | ConvertFrom-Json
        foreach ($s in 1.25, 1.5, 2.0) {
            $w = [int]($vw[0] / $s); $h = [int]($vw[1] / $s)
            Cdp 'Emulation.setDeviceMetricsOverride' @{ width = $w; height = $h; deviceScaleFactor = $s; mobile = $false } | Out-Null
            Start-Sleep -Milliseconds 800
            J "$P acSetWidth(360, false); await pause(300); return 1" | Out-Null
            $k = "scale-$([int]($s * 100))"
            $states[$k] = J "$P $TYM return JSON.stringify(all())"
            Shot $k -Panel
        }
        Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null
        Start-Sleep -Milliseconds 800
        J "$P acSetWidth(360, false); await pause(300); return 1" | Out-Null
        # Interrupted: stopped while streaming.
        J "$P await send('Again please @rslow'); await until(() => (last().text || '').includes('Heading three'), 15000); await pause(400); E('ai-stop').click(); await idle(); await pause(600); return 1" | Out-Null
        $states['interrupted'] = J "$P $TYM return JSON.stringify(all())"
        Shot 'interrupted-360-light' -Panel
        # Restored: the conversation reopened from history.
        J "$P const id = aiChat.conv.id; acNewConversation(); await pause(300); await acOpenConversation(id); await pause(800); const log = E('ai-log'); const msgs = [...log.querySelectorAll('.ai-assistant')]; msgs[0].scrollIntoView(); await pause(200); return 1" | Out-Null
        $states['restored'] = J "$P $TYM const msgs = [...E('ai-log').querySelectorAll('.ai-assistant')]; const o = all(); o.reply = measure(msgs[0]); o.replyInterrupted = measure(msgs[msgs.length - 1]); return JSON.stringify(o)"
        Shot 'restored-360-light' -Panel
        J "$P E('ai-input').value = ''; E('ai-input').dispatchEvent(new Event('input')); return 1" | Out-Null
        Shot 'composer-placeholder' -Panel
        # Sidebar surfaces (004 corrective): narrow (260), default (360) and expanded (800), both themes.
        $sideStates = [ordered]@{}
        foreach ($th in 'light', 'dark') {
            foreach ($wd in 260, 360, 800) {
                J "$P themeOverride = '$th'; applyTheme(); acSetWidth($wd, false); await pause(350); return 1" | Out-Null
                $sideStates["$th-$wd"] = J "$P $TYS return JSON.stringify(side())"
                Shot "side-$th-$wd" -Panel
            }
        }
        J "$P themeOverride = 'light'; applyTheme(); acSetWidth(360, false); await pause(300); return 1" | Out-Null
        $sjson = '{' + (($sideStates.Keys | ForEach-Object { '"' + $_ + '":' + $(if ("$($sideStates[$_])" -like '{*') { $sideStates[$_] } else { ConvertTo-Json -InputObject "$($sideStates[$_])" -Compress }) }) -join ',') + '}'
        [IO.File]::WriteAllText("$sp\results\typo-side-$Tag.json", $sjson, $enc)

        $bad = @($states.Keys | Where-Object { "$($states[$_])" -like 'EXC*' -or "$($states[$_])" -eq 'TIMEOUT' })
        $json = '{' + (($states.Keys | ForEach-Object { '"' + $_ + '":' + $(if ("$($states[$_])" -like '{*') { $states[$_] } else { ConvertTo-Json -InputObject "$($states[$_])" -Compress }) }) -join ',') + '}'
        [IO.File]::WriteAllText("$sp\results\typo-$Tag.json", $json, $enc)
        T "TY00 Computed styles recorded for $($states.Count) states ($Tag): typo-$Tag.json and $(@(Get-ChildItem $shots -File).Count) screenshots" "bad=[$($bad -join ',')]" ($bad.Count -eq 0)

        if ($Tag -eq 'after') {
            $all = $json | ConvertFrom-Json
            $c = $all.'complete-360-light'
            $rp = $c.reply
            $prim = @('p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'li', 'th', 'td', 'blockquote p', 'a', 'p code', 'pre code', 'strong')
            $off = @($prim | Where-Object { $rp.$_.fs -ne '13px' } | ForEach-Object { "$_=$($rp.$_.fs)" })
            foreach ($k in 'input', 'placeholder', 'title', 'user') { if ($c.$k.fs -ne '13px') { $off += "$k=$($c.$k.fs)" } }
            T 'TY01 13px for every primary text: paragraphs, H1-H6, lists, tables, blockquote, links, inline and fenced code, your message, composer, placeholder, title' "off=[$($off -join ', ')]" ($off.Count -eq 0)
            $w = "p=$($rp.p.fw) li=$($rp.li.fw) user=$($c.user.fw) input=$($c.input.fw) title=$($c.title.fw) h1=$($rp.h1.fw) h2=$($rp.h2.fw) h3=$($rp.h3.fw) h4=$($rp.h4.fw) h5=$($rp.h5.fw) h6=$($rp.h6.fw)"
            T 'TY02 Weights: regular message and composer text; semibold title; bold H1-H2; semibold H3-H6' $w ($rp.p.fw -eq '400' -and $rp.li.fw -eq '400' -and $c.user.fw -eq '400' -and $c.input.fw -eq '400' -and $c.title.fw -eq '600' -and $rp.h1.fw -eq '700' -and $rp.h2.fw -eq '700' -and @('h3', 'h4', 'h5', 'h6' | Where-Object { $rp.$_.fw -ne '600' }).Count -eq 0)
            $meta = @('cost', 'note', 'noteError', 'histMeta', 'unsaved', 'webTag', 'editTag', 'progress', 'status')
            $moff = @($meta | Where-Object { $c.$_.fs -ne '11px' -or $c.$_.lh -ne '15.4px' } | ForEach-Object { "$_=$($c.$_.fs)/$($c.$_.lh)" })
            T 'TY03 Line height 1.5 (19.5px) for primary text, composer, code blocks and inline code; secondary metadata, cost and status 11px with 1.4 (15.4px)' "p=$($rp.p.lh) li=$($rp.li.lh) h1=$($rp.h1.lh) pre=$($rp.pre.lh) inline=$($rp.'p code'.lh) input=$($c.input.lh) user=$($c.user.lh) metaOff=[$($moff -join ', ')]" ($rp.p.lh -eq '19.5px' -and $rp.li.lh -eq '19.5px' -and $rp.h1.lh -eq '19.5px' -and $rp.pre.lh -eq '19.5px' -and $rp.'p code'.lh -eq '19.5px' -and $c.input.lh -eq '19.5px' -and $c.user.lh -eq '19.5px' -and $moff.Count -eq 0)
            $muted = @('cost', 'note', 'histMeta', 'progress' | Where-Object { $c.$_.color -ne $c.unsaved.color })
            T 'TY03 Metadata lines are muted (the same colour as the other muted text); errors keep their warning colour' "cost=$($c.cost.color) note=$($c.note.color) error=$($c.noteError.color) status=$($c.status.color) off=[$($muted -join ',')]" ($muted.Count -eq 0 -and $c.noteError.color -ne $c.note.color -and $c.status.color -eq $c.noteError.color)
            $sp1 = "p=$($rp.p.mt)/$($rp.p.mb) h1=$($rp.h1.mt)/$($rp.h1.mb) h3=$($rp.h3.mt)/$($rp.h3.mb) h6=$($rp.h6.mt)/$($rp.h6.mb) ul=$($rp.ul.mt)/$($rp.ul.mb) li+li=$($rp.'li + li'.mt) nested=$($rp.'li ul'.mt)/$($rp.'li ul'.mb) pre=$($rp.pre.mt)/$($rp.pre.mb) bq=$($rp.blockquote.mt)/$($rp.blockquote.mb) table=$($rp.table.mt)/$($rp.table.mb) bq-p=$($rp.'blockquote p'.mb)"
            T 'TY04 Spacing: paragraphs 6px; headings 12px above, 6px below; list items 2px apart, lists 6px above and below; code blocks, blockquotes and tables 8px' $sp1 ($rp.p.mb -eq '6px' -and $rp.h3.mt -eq '12px' -and $rp.h3.mb -eq '6px' -and $rp.h6.mt -eq '12px' -and $rp.h6.mb -eq '6px' -and $rp.ul.mt -eq '6px' -and $rp.ul.mb -eq '6px' -and $rp.'li + li'.mt -eq '2px' -and $rp.pre.mt -eq '8px' -and $rp.pre.mb -eq '8px' -and $rp.blockquote.mt -eq '8px' -and $rp.blockquote.mb -eq '8px' -and $rp.table.mt -eq '8px' -and $rp.table.mb -eq '8px')
            T 'TY05 First and last block margins trimmed (the reply starts and ends flush)' "first=$($rp.firstTag) $($rp.first.mt) last=$($rp.lastTag) $($rp.last.mb)" ($rp.first.mt -eq '0px' -and $rp.last.mb -eq '0px')
            $dbl = @($rp.gaps | Where-Object { [Math]::Abs($_[2] - $_[3]) -gt 1.01 } | ForEach-Object { "$($_[0])>$($_[1])=$($_[2]) (want $($_[3]))" })
            T 'TY06 No doubled gaps: every gap between blocks equals the larger of the two margins' "gaps=$(($rp.gaps | ForEach-Object { "$($_[0])>$($_[1]):$($_[2])" }) -join ' ') off=[$($dbl -join '; ')]" ($dbl.Count -eq 0 -and $rp.gaps.Count -ge 10)
            $fam = @($prim | Where-Object { $_ -notin 'p code', 'pre code' -and $rp.$_.ff -ne $rp.p.ff } | ForEach-Object { "$_=$($rp.$_.ff)" })
            T 'TY07 One font family for message text and headings (code in the monospace family); composer and title the same as the messages' "p=$($rp.p.ff) code=$($rp.'p code'.ff) input=$($c.input.ff) title=$($c.title.ff) off=[$($fam -join ',')]" ($fam.Count -eq 0 -and $c.input.ff -eq $rp.p.ff -and $c.title.ff -eq $rp.p.ff -and $rp.'p code'.ff -eq $rp.'pre code'.ff -and $rp.'p code'.ff -ne $rp.p.ff)
            $ov = @($all.PSObject.Properties | ForEach-Object { $s = $_.Value; $o = @(); if ($s.logOverflow) { $o += 'log' }; if ($s.panelOverflow) { $o += 'panel' }; if ($s.reply -and $s.reply.bodyOverflow) { $o += 'body' }; if ($s.reply -and $s.reply.msgOverflow) { $o += 'msg' }; if ($s.reply -and @($s.reply.gaps | Where-Object { $_[2] -lt 0 }).Count) { $o += 'overlap' }; if ($o.Count) { "$($_.Name):$($o -join '+')" } })
            T 'TY08 No unintended horizontal scroll and no overlap in any state, width, theme or emulated scale (wide code and tables scroll inside themselves)' "states=$(@($all.PSObject.Properties).Count) widths=$(($all.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value.panelW)" }) -join ' ') off=[$($ov -join ', ')]" ($ov.Count -eq 0)
            $same = @('streaming', 'complete-260-light', 'complete-expanded-light', 'complete-360-dark', 'complete-260-dark', 'scale-125', 'scale-150', 'scale-200', 'interrupted', 'restored' | Where-Object { $s = $all.$_.reply; -not $s -or $s.p.fs -ne '13px' -or $s.p.lh -ne '19.5px' -or $s.p.mb -ne '6px' -or $s.h1.fw -ne '700' -or $s.h3.mt -ne '12px' })
            T 'TY09 The same metrics while streaming, interrupted and restored, at every width, in both themes and at every emulated scale' "off=[$($same -join ',')] dpr=$(($all.PSObject.Properties | Where-Object Name -like 'scale-*' | ForEach-Object { $_.Value.dpr }) -join ',')" ($same.Count -eq 0)
            $ri = $all.restored.replyInterrupted
            T 'TY09 The interrupted reply, reopened, renders its Markdown with the same metrics' "state=$($ri.state) p=$($ri.p.fs)/$($ri.p.lh) h1=$($ri.h1.fw)" ($ri.p.fs -eq '13px' -and $ri.p.lh -eq '19.5px' -and $ri.h1.fw -eq '700')
            # ---- 004 corrective: the rest of the sidebar ----
            $side = $sjson | ConvertFrom-Json
            $sbad = @($side.PSObject.Properties | Where-Object { "$($_.Value)" -notlike '@{*' } | ForEach-Object Name)
            $poff = @(); $soff = @()
            foreach ($st in $side.PSObject.Properties) {
                if ($st.Name -in $sbad) { continue }
                foreach ($e in $st.Value.primary.PSObject.Properties) { if ($e.Value.fs -ne '13px' -or $e.Value.lh -ne '19.5px') { $poff += "$($st.Name):$($e.Name)=$($e.Value.fs)/$($e.Value.lh)" } }
                foreach ($e in $st.Value.secondary.PSObject.Properties) { if ($e.Value.fs -ne '11px' -or ($e.Value.lh -ne '15.4px' -and -not ($e.Name -eq 'ctxChip' -and $e.Value.lh -eq 'normal'))) { $soff += "$($st.Name):$($e.Name)=$($e.Value.fs)/$($e.Value.lh)" } }
            }
            $s0 = $side.'light-360'
            T "TY10 Sidebar primary text 13px / 1.5 (19.5px) in both themes at 260, 360 and 800: Vault search query, item label and name, its details and text; proposal headings and review text; refused list; visible control labels ($(@($s0.primary.PSObject.Properties).Count) surfaces x $(@($side.PSObject.Properties).Count) states)" "bad=[$($sbad -join ',')] off=[$($poff -join ', ')]" ($sbad.Count -eq 0 -and $poff.Count -eq 0 -and @($side.PSObject.Properties).Count -eq 6)
            T "TY11 Sidebar secondary metadata and status 11px / 1.4 (15.4px) in both themes at every width (refinement A, REF-05: the Context chip value and the Context explanation are now 11px; the chip is a drop-down list whose line height WebView2 keeps at normal): Context summary, chip, sizes, sources and citation chips (documents and web), review line numbers, history status, status bar of the panel ($(@($s0.secondary.PSObject.Properties).Count) surfaces)" "chip=$($s0.secondary.ctxChip.fs)/$($s0.secondary.ctxChip.lh) off=[$($soff -join ', ')]" ($sbad.Count -eq 0 -and $soff.Count -eq 0)
            $col = @($side.PSObject.Properties | Where-Object { $_.Name -notin $sbad } | ForEach-Object { $c2 = $_.Value.colours; if ($c2.status -ne 'rgb(209, 52, 56)' -or $c2.failedBorder -ne 'rgb(209, 52, 56)' -or $c2.skipped -ne $c2.muted -or $c2.muted -eq $c2.fg) { "$($_.Name)=$($c2.status)/$($c2.failedBorder)/$($c2.skipped)" } })
            T 'TY12 Warning colours kept in both themes: panel status and failed card #d13438; skipped Context items muted' "light=$($side.'light-360'.colours.status)/$($side.'light-360'.colours.failedBorder) dark=$($side.'dark-360'.colours.status)/$($side.'dark-360'.colours.failedBorder) off=[$($col -join ', ')]" ($sbad.Count -eq 0 -and $col.Count -eq 0)
            $foff = @($side.PSObject.Properties | Where-Object { $_.Name -notin $sbad } | ForEach-Object { $f = $_.Value.fit; $o2 = @(); if ($f.stripOverflow) { $o2 += 'strip' }; if (-not $f.chipInside) { $o2 += 'chip' }; if ($f.chipW -lt 60) { $o2 += "chipW=$($f.chipW)" }; if ($f.boxOverflow) { $o2 += 'box' }; if (-not $f.sendInside) { $o2 += 'send' }; if ($f.panelOverflow) { $o2 += 'panel' }; if ($f.stripH -gt 30) { $o2 += "stripH=$($f.stripH)" }; if ($f.addH -gt 28) { $o2 += "addFileWraps=$($f.addH)" }; if ($f.ctxClipped) { $o2 += 'contextSqueezed' }; if (-not $f.toggleInside) { $o2 += 'showHideClipped' }; if (@($f.clipped).Count) { $o2 += "clipped=$($f.clipped -join '|')" }; if (@($f.small).Count) { $o2 += "small=$($f.small -join '|')" }; if ($o2.Count) { "$($_.Name): $($o2 -join ' ')" } })
            T 'TY13 Layout B still fits at 260, 360 and 800 in both themes: strip and box without overflow, chip and Send inside, no control label clipped, controls at least 22px tall; with Add file, Show/Hide and the Edit toggle all shown: the strip stays one row, no label wraps, the Context area is not squeezed below its content' "$(($side.PSObject.Properties | Where-Object { $_.Name -notin $sbad } | ForEach-Object { "$($_.Name) w=$($_.Value.fit.panelW) strip=$($_.Value.fit.stripH) chip=$($_.Value.fit.chipW) add=$($_.Value.fit.addH) btn=$($_.Value.fit.btnH)" }) -join '; ') off=[$($foff -join '; ')]" ($sbad.Count -eq 0 -and $foff.Count -eq 0)
        }
    }

    # ================= M: context menus (008/009) =================
    if (Run 'M') {
        $MH = "const ev = (el, x, y) => { const e = new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: x, clientY: y }); el.dispatchEvent(e); return e; }; const hidden = () => ctxMenu.classList.contains('hidden'); const labels = () => [...ctxMenu.querySelectorAll('.ctx-label')].map(e => e.textContent); const head = () => { const h = ctxMenu.querySelector('.ctx-header'); return h ? h.textContent : ''; }; const close = () => { hideContextMenu(); }; const cell = (r, c) => preview.querySelectorAll('table tr')[r].children[c]; const textIn = (el, word) => { const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT); let n; while ((n = w.nextNode())) { const i = n.data.indexOf(word); if (i >= 0) return [n, i]; } return null; }; const sel = (a, ai, b, bi) => { const r = document.createRange(); r.setStart(a, ai); r.setEnd(b, bi); const s = getSelection(); s.removeAllRanges(); s.addRange(r); return r; }; const selWord = (el, word) => { const [n, i] = textIn(el, word); return sel(n, i, n, i + word.length); }; const mid = (r) => { const c = [...r.getClientRects()].filter(x => x.width > 0)[0]; return [c.left + c.width / 2, c.top + c.height / 2]; }; const wordRect = (el, word) => { const [n, i] = textIn(el, word); const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + word.length); return mid(r); }; const spy = () => { window.__tc = 0; if (!window.__tw) { window.__tw = [translateInEditor, openTranslateChooser]; translateInEditor = (...a) => { window.__tc++; return window.__tw[0](...a); }; openTranslateChooser = (...a) => { window.__tc++; return window.__tw[1](...a); }; } };"
        $M = "$wait $MH"
        J "$M await openPath('$Wjs\\table.md'); await pause(800); setLayoutMode('preview-only'); setSpellLang('en_GB'); await until(() => spell.previewRanges && spell.previewRanges.length > 0, 15000); await pause(400); return 1" | Out-Null
        $r = J "$M return JSON.stringify([getActive().path.endsWith('table.md'), preview.getAttribute('contenteditable'), preview.querySelectorAll('table tr').length, spell.previewRanges.length > 0])"
        T 'M00 table.md open in Preview Only: editable preview, 4 table rows, spelling marks ready' $r ($r -eq '[true,"true",4,true]')

        # Preview: selection under the pointer -> WebView2's own menu; the selection stays.
        $r = J "$M const c = cell(1, 1); selWord(c, 'Hello'); const [x, y] = wordRect(c, 'Hello'); const e = ev(c.firstChild.nodeType === 3 ? c : c, x, y); await pause(150); const out = [e.defaultPrevented, hidden(), getSelection().toString(), labels().includes('Cut')]; close(); return JSON.stringify(out)"
        # v2.4.2 (NMD-241-01): selected text in one editable cell gets the app's standard editing menu
        # (Cut, Copy, Paste, Select All through the cell write-back); WebView2's menu elsewhere.
        T 'M01 Preview Only: right-click inside the selected text of a table cell opens the standard editing menu (v2.4.2: the app''s own, for the cell write-back) and keeps the selection' $r ($r -eq '[true,false,"Hello",true]')
        $r = J "$M const c = cell(1, 1); selWord(c, 'Hello'); const [x, y] = wordRect(c, 'world'); const e = ev(c, x, y); await pause(150); const out = [e.defaultPrevented, hidden(), head().startsWith('TABLE'), getSelection().toString()]; close(); return JSON.stringify(out)"
        T 'M02 Right-click on unselected text of the same cell (outside the selection): the table menu' $r ($r -match '^\[true,false,true,')
        $r = J "$M getSelection().removeAllRanges(); const c = cell(2, 2); const rc = c.getBoundingClientRect(); const e = ev(c, rc.left + rc.width / 2, rc.top + rc.height / 2); await pause(150); const out = [c.textContent.trim(), e.defaultPrevented, hidden(), head().startsWith('TABLE'), labels().includes('Add row above')]; close(); return JSON.stringify(out)"
        T 'M03 Right-click in an empty cell: the table menu with its commands' $r ($r -eq '["",true,false,true,true]')
        $r = J "$M const a = textIn(cell(1, 0), 'English'), b = textIn(cell(2, 1), 'próf'); sel(a[0], 0, b[0], b[1] + 4); const [x, y] = wordRect(cell(2, 0), 'Icelandic'); const e = ev(cell(2, 0), x, y); await pause(150); const out = [e.defaultPrevented, hidden(), getSelection().toString().includes('English') && getSelection().toString().includes('próf')]; return JSON.stringify(out)"
        T 'M04 A selection across several cells: right-click inside it gives the standard menu and keeps the multi-cell selection' $r ($r -eq '[false,true,true]')
        $r = J "$M const c = cell(1, 2); const s1 = (selWord(c, 'strong'), wordRect(c, 'strong')); const e1 = ev(c.querySelector('strong'), s1[0], s1[1]); await pause(100); const s2 = (selWord(c.querySelector('a'), 'link'), wordRect(c.querySelector('a'), 'link')); const e2 = ev(c.querySelector('a'), s2[0], s2[1]); await pause(100); const out = [e1.defaultPrevented, e2.defaultPrevented, hidden(), getSelection().toString()]; getSelection().removeAllRanges(); const s3 = wordRect(c.querySelector('a'), 'link'); const e3 = ev(c.querySelector('a'), s3[0], s3[1]); await pause(100); out.push(e3.defaultPrevented, head().startsWith('TABLE')); close(); return JSON.stringify(out)"
        T 'M05 Formatted text and a link: selected -> the standard editing menu (v2.4.2: the app''s own in a cell), selection kept; unselected link in a cell -> the table menu (unchanged)' $r ($r -eq '[true,true,false,"link",true,true]')
        # Spelling in a cell (foreign word): the spelling menu now carries the standard items; no Translate in the preview (unchanged rule).
        $r = J "$M getSelection().removeAllRanges(); spy(); const rg = spell.previewRanges.find(r => r.toString() === 'Þetta'); const [x, y] = mid(rg); const e = ev(rg.startContainer.parentElement, x, y); await until(() => !labels().includes('Looking up suggestions...'), 8000); await pause(200); const out = [e.defaultPrevented, labels().slice(-6).join('|'), labels().some(l => l.startsWith('Translate')), window.__tc]; close(); return JSON.stringify(out)"
        T 'M06 Unselected misspelt or foreign word in a cell: the spelling menu, then Cut, Copy, Paste, Select All; no Translate in the preview; no translation request' $r ($r -match '^\[true,".*Ignore\|Cut\|Copy\|Paste\|Select All",false,0\]$')
        $r = J "$M const rg = spell.previewRanges.find(r => r.toString() === 'Þetta'); const [x, y] = mid(rg); selWord(rg.startContainer.parentElement, 'Þetta'); const e = ev(rg.startContainer.parentElement, x, y); await pause(150); const out = [e.defaultPrevented, hidden(), getSelection().toString()]; close(); return JSON.stringify(out)"
        T 'M07 The same foreign word selected: the standard editing menu (the selection decides; v2.4.2: the app''s own in a cell), selection kept' $r ($r -eq '[true,false,"Þetta"]')
        $r = J "$M getSelection().removeAllRanges(); const p = [...preview.querySelectorAll('p')].pop(); const [x, y] = wordRect(p, 'paragraph'); const e = ev(p, x, y); await pause(150); return JSON.stringify([e.defaultPrevented, hidden()])"
        T 'M08 Unselected ordinary text outside a table: WebView2''s menu as before' $r ($r -eq '[false,true]')
        # Split View: the same rules in the preview pane.
        $r = J "$M setLayoutMode('split-ep'); await pause(600); const c = cell(1, 1); selWord(c, 'Hello'); const [x, y] = wordRect(c, 'Hello'); const e1 = ev(c, x, y); await pause(100); const a = [e1.defaultPrevented, getSelection().toString()]; getSelection().removeAllRanges(); const e2 = ev(c, x, y); await pause(100); a.push(e2.defaultPrevented, head().startsWith('TABLE')); close(); return JSON.stringify(a)"
        T 'M09 Split View: selected cell text -> the standard editing menu (v2.4.2: the app''s own), selection kept; unselected -> table menu' $r ($r -eq '[true,"Hello",true,true]')

        # Clipboard and undo through the standard items (preview, editable).
        $r = J "$M setLayoutMode('preview-only'); await pause(500); const c = cell(3, 1); selWord(c, 'Hello'); const it = standardEditItems('preview'); const f = (l) => it.find(i => i.label === l); const before = getActive().content; await f('Copy').action(); const cb1 = await clipboard.readText(); selWord(cell(3, 1), 'Hello'); await standardEditItems('preview').find(i => i.label === 'Cut').action(); await pause(500); const cut = getActive().content; const cb2 = await clipboard.readText(); document.execCommand('undo'); await pause(600); return JSON.stringify([it.map(i => i.label + (i.disabled ? '-' : '+')).join(','), cb1, cb2, cut.includes('|  Þetta |') || cut.includes('| Þetta |') || !cut.includes('| Hello Þetta |'), getActive().content === before])"
        T 'M10 Preview Copy and Cut put the selected text on the clipboard; Cut removes it from the document; Undo restores the document' $r ($r -eq '["Cut+,Copy+,Paste+,Select All+","Hello","Hello",true,true]')
        $r = J "$M await clipboard.writeText('ZQPASTE'); const c = cell(1, 1); selWord(c, 'world'); await standardEditItems('preview').find(i => i.label === 'Paste').action(); await pause(500); const a = getActive().content.includes('Hello ZQPASTE'); document.execCommand('undo'); await pause(600); return JSON.stringify([a, getActive().content.includes('Hello world')])"
        T 'M10 Preview Paste replaces the selection with the clipboard text; Undo restores it' $r ($r -eq '[true,true]')
        $r = J "$M getSelection().removeAllRanges(); await pause(100); const it = standardEditItems('preview'); await it.find(i => i.label === 'Select All').action(); return JSON.stringify([it.map(i => i.label + (i.disabled ? '-' : '+')).join(','), getSelection().toString().includes('A paragraph after the table')])"
        T 'M10 With nothing selected: Cut and Copy are disabled; Paste and Select All enabled; Select All selects the preview' $r ($r -eq '["Cut-,Copy-,Paste+,Select All+",true]')

        # Editor: the spelling menu (no selection under the pointer) keeps Cut/Copy/Paste/Select All and puts Translate last.
        $r = J "$M const sd = makeDoc(null, '', { lang: 'markdown', layoutMode: 'edit-only', customTitle: 'Spell' }); addDocAndActivate(sd); window.__spellDoc = sd.id; await pause(400); editor.focus(); editor.value = 'Hello Þetta er próf'; syncFromEditor(); await until(() => [...edLayer().querySelectorAll('.spell-err')].some(s => s.dataset.w === 'Þetta'), 15000); await pause(300); spy(); editor.setSelectionRange(0, 5); const sp = [...edLayer().querySelectorAll('.spell-err')].find(s => s.dataset.w === 'Þetta'); const rc = sp.getClientRects()[0]; window.__focusBefore = document.activeElement; const e = ev(editor.isCodeMirror ? sp : editor, rc.left + 2, rc.top + rc.height / 2); await until(() => !labels().includes('Looking up suggestions...'), 8000); await pause(200); const ls = labels(); const tr = [...ctxMenu.querySelectorAll(':scope > button')].pop(); const seps = [...ctxMenu.children].map(c => c.classList.contains('ctx-sep') ? '|' : 'b').join(''); return JSON.stringify([e.defaultPrevented, ls.slice(-7).join(','), tr.getAttribute('aria-haspopup'), seps.endsWith('|b'), window.__tc])"
        T 'M11 Editor spelling menu: suggestions, Add, Ignore, then Cut, Copy, Paste, Select All, then a separated Translate submenu at the bottom; nothing translated on opening' $r ($r -match '^\[true,".*Ignore,Cut,Copy,Paste,Select All,Translate",' -and $r -match ',"(true|menu)",true,0\]$')
        $r = J "$M const tr = [...ctxMenu.querySelectorAll(':scope > button')].pop(); tr.dispatchEvent(new MouseEvent('mouseenter')); await pause(300); const subs = subMenuEl ? [...subMenuEl.querySelectorAll('.ctx-label')].map(e => e.textContent) : []; await pause(500); return JSON.stringify([subs.join(','), tr.getAttribute('aria-expanded'), window.__tc])"
        T 'M12 Hovering Translate opens its submenu (Translate to English, Choose Language...) and makes no translation request' $r ($r -eq '["Translate to English,Choose Language...","true",0]')
        # Keyboard: arrows, Home/End, Right into the submenu, Left/Escape out, Escape closes and focus returns.
        $r = J "$M const k = (key, sh) => { const e = new KeyboardEvent('keydown', { key, shiftKey: !!sh, bubbles: true, cancelable: true }); (document.activeElement || document.body).dispatchEvent(e); return e.defaultPrevented; }; closeSubMenu(); const mark = () => { const b = ctxMenu.querySelector(':scope > button.kbd'); return b ? b.textContent.trim() : ''; }; const subMark = () => { const b = subMenuEl && subMenuEl.querySelector(':scope > button.kbd'); return b ? b.textContent.trim() : ''; }; const out = []; k('Home'); out.push(mark()); k('End'); out.push(mark()); k('ArrowDown'); out.push(mark()); k('ArrowUp'); out.push(mark()); k('ArrowRight'); out.push(subMark()); k('ArrowDown'); out.push(subMark()); k('ArrowLeft'); out.push(!!(subMenuEl && !subMenuEl.classList.contains('hidden') && subMenuEl.isConnected), mark()); k('Enter'); out.push(subMark()); k('Escape'); out.push(subMark(), hidden()); await pause(300); out.push(window.__tc); k('Escape'); await pause(100); out.push(hidden(), document.activeElement === window.__focusBefore); return JSON.stringify(out)"
        T 'M13 Keyboard: Home/End/arrows move through the items, Right/Enter open Translate, Left/Escape close it, Escape closes the menu and focus returns; no translation request' $r ($r -match '^\["[^"]+","[^"]*Translate[^"]*","[^"]+","[^"]*Translate[^"]*","[^"]*Translate to English[^"]*","[^"]*Choose Language\.\.\.[^"]*",false,"[^"]*Translate[^"]*","[^"]*Translate to English[^"]*","",false,0,true,true\]$')
        $r = J "$M editor.setSelectionRange(6, 11); await pause(100); const sp = [...edLayer().querySelectorAll('.spell-err')].find(s => s.dataset.w === 'Þetta'); const rc = sp.getClientRects()[0]; const e = ev(editor.isCodeMirror ? sp : editor, rc.left + 2, rc.top + rc.height / 2); await pause(200); return JSON.stringify([e.defaultPrevented, hidden(), editor.selectionStart, editor.selectionEnd])"
        T 'M14 Editor: right-click on the selected (misspelt) word gives WebView2''s menu (with Translate at the end, linkmenu.rs) and keeps the selection' $r ($r -eq '[false,true,6,11]')
        # Editor clipboard and undo through the spelling menu's standard items.
        $r = J "$M editor.value = 'Hello Þetta er próf'; syncFromEditor(); await pause(200); editor.setSelectionRange(0, 5); const it = standardEditItems('editor'); await it.find(i => i.label === 'Cut').action(); await pause(300); const a = [editor.value, await clipboard.readText()]; editor.focus(); if (editor.undo) editor.undo(); else document.execCommand('undo'); await pause(300); a.push(editor.value); editor.setSelectionRange(0, 0); await standardEditItems('editor').find(i => i.label === 'Paste').action(); await pause(300); a.push(editor.value); return JSON.stringify(a)"
        T 'M15 Editor Cut (clipboard), Undo, Paste: the text moves through the clipboard and Undo puts it back' $r ($r -eq '[" Þetta er próf","Hello","Hello Þetta er próf","HelloHello Þetta er próf"]')
        # Screen edges: the menu and its submenu stay inside the window.
        $r = J "$M showContextMenu(innerWidth - 3, innerHeight - 3, [{ label: 'One', action: () => {} }, { label: 'Two', action: () => {} }, 'sep', ...translateMenuItems()]); await pause(150); const tr = [...ctxMenu.querySelectorAll(':scope > button')].pop(); tr.dispatchEvent(new MouseEvent('mouseenter')); await pause(250); const a = ctxMenu.getBoundingClientRect(), b = subMenuEl.getBoundingClientRect(); const inside = (r) => r.left >= 0 && r.top >= 0 && r.right <= innerWidth && r.bottom <= innerHeight; const out = [inside(a), inside(b), window.__tc]; hideContextMenu(); return JSON.stringify(out)"
        T 'M16 At the bottom-right corner the menu and the Translate submenu stay inside the window; no translation request' $r ($r -eq '[true,true,0]')
        $shotsOk = $true
        foreach ($th in 'light', 'dark') {
            J "$M themeOverride = '$th'; applyTheme(); await pause(300); setLayoutMode('edit-only'); const sp = [...edLayer().querySelectorAll('.spell-err')].find(s => s.dataset.w === 'Þetta'); editor.setSelectionRange(0, 0); const rc = sp.getClientRects()[0]; ev(editor.isCodeMirror ? sp : editor, rc.left + 2, rc.top + rc.height / 2); await until(() => !labels().includes('Looking up suggestions...'), 8000); const tr = [...ctxMenu.querySelectorAll(':scope > button')].pop(); tr.dispatchEvent(new MouseEvent('mouseenter')); await pause(300); return 1" | Out-Null
            Shot "menu-spell-translate-$th"
            $c = J "$M const a = getComputedStyle(ctxMenu), b = getComputedStyle(subMenuEl); const out = [a.backgroundColor, a.color, b.backgroundColor]; hideContextMenu(); return JSON.stringify(out)"
            if ($c -like 'EXC*') { $shotsOk = $false }
        }
        J "$M themeOverride = 'light'; applyTheme(); return 1" | Out-Null
        T 'M17 Both themes: the spelling menu with the Translate submenu is drawn (screenshots menu-spell-translate-light/dark)' "ok=$shotsOk" $shotsOk
        T 'M18 No translation request at any point of the menu checks (hover, open, keyboard, edges)' (J "return String(window.__tc)") ((J "return String(window.__tc)") -eq '0')
        $r = J "$M translateInEditor = window.__tw[0]; openTranslateChooser = window.__tw[1]; return 'restored'"

        # Read-only preview (a Markdown document over the preview editing limit).
        $r = J "$M const big = '| A | B |\n|---|---|\n| cell one | cell two |\n\n' + 'word '.repeat(230000); const d = makeDoc(null, big, { lang: 'markdown', layoutMode: 'preview-only', customTitle: 'Big' }); addDocAndActivate(d); await until(() => preview.querySelector('table'), 20000); await pause(800); const c = preview.querySelector('td'); getSelection().removeAllRanges(); const rc = c.getBoundingClientRect(); const e = ev(c, rc.left + rc.width / 2, rc.top + rc.height / 2); await pause(150); const a = [preview.getAttribute('contenteditable'), e.defaultPrevented, hidden()]; selWord(c, 'cell'); const it = standardEditItems('preview'); a.push(it.map(i => i.label + (i.disabled ? '-' : '+')).join(',')); const [x, y] = wordRect(c, 'cell'); const e2 = ev(c, x, y); await pause(100); a.push(e2.defaultPrevented, getSelection().toString()); d.dirty = false; removeDoc(d.id); await pause(300); return JSON.stringify(a)"
        T 'M19 Read-only preview: no table menu; the standard items offer Copy and Select All only (Cut and Paste disabled); a selection gives the standard menu' $r ($r -eq '["false",false,true,"Cut-,Copy+,Paste-,Select All+",false,"cell"]')
        # Protected block: its own menu first, whatever is selected.
        $r = J "$M const d = makeDoc(null, '# P\n\nA line with a control character \u0007 in it.\n\nAfter.\n', { lang: 'markdown', layoutMode: 'preview-only', customTitle: 'Prot' }); addDocAndActivate(d); await until(() => preview.querySelector('.np-protected'), 8000); await pause(300); const b = preview.querySelector('.np-protected'); if (!b) { d.dirty = false; removeDoc(d.id); return 'no protected block'; } const rc = b.getBoundingClientRect(); const e = ev(b, rc.left + 5, rc.top + rc.height / 2); await pause(150); const out = [e.defaultPrevented, labels().join(',')]; hideContextMenu(); d.dirty = false; removeDoc(d.id); await pause(200); return JSON.stringify(out)"
        T 'M20 A protected block keeps its own menu (Edit in Source)' $r ($r -match '^\[true,"[^"]*Edit in Source')
        # Table commands still work from the menu.
        $r = J "$M const sd = docs.find(x => x.id === window.__spellDoc); if (sd) { sd.dirty = false; removeDoc(sd.id); } const d = docs.find(x => x.path && x.path.endsWith('table.md')); setActiveTab(d.id); setLayoutMode('preview-only'); await pause(600); getSelection().removeAllRanges(); const c = cell(2, 2); const rc = c.getBoundingClientRect(); ev(c, rc.left + rc.width / 2, rc.top + rc.height / 2); await pause(150); const b = [...ctxMenu.querySelectorAll('button')].find(x => x.textContent.includes('Add row below')); b.click(); await pause(500); const rows = preview.querySelectorAll('table tr').length; runToolbarCommand('undo'); await pause(800); return JSON.stringify([rows, preview.querySelectorAll('table tr').length])"
        T 'M21 Table commands from the table menu still work (Add row below), and Undo removes the row' $r ($r -eq '[5,4]')
        J "$M const d = docs.find(x => x.path && x.path.endsWith('table.md')); if (d) { d.dirty = false; removeDoc(d.id); } setLayoutMode('edit-only'); return 1" | Out-Null
    }

    # ================= G: grouped document changes (011) =================
    if (Run 'G') {
        $r = Set-Write $true $true
        T 'G00 Allow edits on, Ask before applying on' $r ($r -eq '[true,true]')
        $hp = Hash1 "$V\Projects\plan.md"; $hs = Hash1 "$V\Notes\shop.md"
        $fc0 = FileCount
        $TWO = "Both.`n`n" + '```nmd-edit S1' + "`n<<<<<<< FIND`n- [ ] Buy seeds`n======= REPLACE WITH`n- [x] Buy seeds`n>>>>>>> END`n" + '```' + "`n`n" + '```nmd-edit S2' + "`n<<<<<<< FIND`n- milk`n======= REPLACE WITH`n- oat milk`n>>>>>>> END`n" + '```' + "`n"
        Reply $TWO
        $disk = { "plan=$((Hash1 "$V\Projects\plan.md") -eq $hp) shop=$((Hash1 "$V\Notes\shop.md") -eq $hs)" }
        $diskOk = { (Hash1 "$V\Projects\plan.md") -eq $hp -and (Hash1 "$V\Notes\shop.md") -eq $hs }
        # Success: one group card, no per-change buttons, Apply all then Undo all.
        $r = J "$Q acNewConversation(); await pause(300); await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); const cards = [...lastEl().querySelectorAll('.ai-edit')]; const perCard = cards.some(c => c.querySelector('button[data-act=\x22ae-apply\x22], button[data-act=\x22ae-reject\x22]')); const g0 = [m.edits.items.length, m.edits.group.status, !!gb('ae-apply-all'), !!gb('ae-reject-all'), perCard, lastEl().querySelector('.ai-edit-group').getAttribute('role')]; gb('ae-apply-all').click(); await gwait(m); const a = D('plan.md'), s = D('shop.md'); const g1 = [m.edits.group.status, m.edits.items.map(p => p.status).join(','), a.content, s.content, a.dirty, s.dirty, !!gb('ae-undo-all')]; gb('ae-undo-all').click(); await gwait(m); const g2 = [m.edits.group.status, a.content, s.content]; for (const d of [a, s]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify([g0, g1, g2])"
        $o = $r | ConvertFrom-Json
        T 'G01 Two documents, one group: no per-change Apply/Reject; Apply all changes both (unsaved); Undo all restores both; disk unchanged' "$r $(& $disk)" ($o[0][0] -eq 2 -and $o[0][1] -eq 'pending' -and $o[0][2] -and $o[0][3] -and -not $o[0][4] -and $o[0][5] -eq 'group' -and $o[1][0] -eq 'applied' -and $o[1][1] -eq 'applied,applied' -and $o[1][2] -eq "- [x] Buy seeds`n- [ ] Build raised bed`n" -and $o[1][3] -eq "# Shop`n`n- oat milk`n- bread`n" -and $o[1][4] -and $o[1][5] -and $o[1][6] -and $o[2][0] -eq 'undone' -and $o[2][1] -eq "- [ ] Buy seeds`n- [ ] Build raised bed`n" -and $o[2][2] -eq "# Shop`n`n- milk`n- bread`n" -and (& $diskOk))
        # Stale: the second file changes on disk after the proposals arrive -> nothing applied anywhere.
        $n = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); window.__gm = m; return m.edits.items.length"
        W "$V\Notes\shop.md" "# Shop`r`n`r`n- milk`r`n- bread`r`n- eggs`r`n"
        $hs2 = Hash1 "$V\Notes\shop.md"
        $r = J "$Q const m = window.__gm; gb('ae-apply-all').click(); await gwait(m); const a = D('plan.md'), s = D('shop.md'); const out = [m.edits.group.status, m.edits.group.note, m.edits.items.map(p => p.status).join(','), a ? a.content.includes('- [x]') : false, s ? s.content.includes('oat milk') : false, !!gb('ae-apply-all')]; for (const d of [a, s]) if (d) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        $staleDisk = "plan=$((Hash1 "$V\Projects\plan.md") -eq $hp) shop-external-kept=$((Hash1 "$V\Notes\shop.md") -eq $hs2)"
        $staleOk = (Hash1 "$V\Projects\plan.md") -eq $hp -and (Hash1 "$V\Notes\shop.md") -eq $hs2
        W "$V\Notes\shop.md" "# Shop`r`n`r`n- milk`r`n- bread`r`n"
        T 'G02 Stale second target (changed on disk after the proposals): Apply all applies nothing; neither document changes; the outside change is kept' "n=$n $r $staleDisk" ($n -eq '2' -and $r -match '^\["failed","Not applied: [^"]*No document was changed\.[^"]*","failed,failed",false,false,false\]$' -and $staleOk -and (& $diskOk))
        $r = J "$Q const out = []; for (const p of last().edits.items) { try { await invoke('cmd_ai_edit_apply', { id: p.id, doc: p.doc, path: '', text: '', auto: false, root: aeVaultRoot() }); out.push('applied'); } catch (e) { out.push(String(e).slice(0, 40)); } } return JSON.stringify(out)"
        T 'G02 After the failed group, neither proposal can be applied on its own' $r ($r -eq '["This change was already applied or rejec","This change was already applied or rejec"]')
        # A target tab closed before Apply all.
        $r = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); for (const p of m.edits.items) { const t = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() }); await openPath(t.path, { quiet: true, data: t }); p.doc = D(p.label === 'S1' ? 'plan.md' : 'shop.md').id; } await pause(300); const a = D('plan.md'); const aBefore = a.content; const s = D('shop.md'); s.dirty = false; removeDoc(s.id); await pause(200); gb('ae-apply-all').click(); await gwait(m); const out = [m.edits.group.status, m.edits.group.note, a.content === aBefore]; a.dirty = false; removeDoc(a.id); return JSON.stringify(out)"
        T 'G03 A target tab closed before Apply all: nothing applied, the other document unchanged' "$r $(& $disk)" ($r -match '^\["failed","Not applied: the tab for shop\.md \(S2\) was closed\. No document was changed\.[^"]*",true\]$' -and (& $diskOk))
        # Blocked (GitHub Sync busy): the group stays pending and nothing changes; it applies once unblocked.
        $r = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); const keep = ghs.busy; ghs.busy = true; gb('ae-apply-all').click(); await pause(600); const out = [m.edits.group.status, m.edits.group.note, !!D('plan.md'), !!D('shop.md')]; ghs.busy = keep; gb('ae-apply-all').click(); await gwait(m); out.push(m.edits.group.status); for (const n of ['plan.md', 'shop.md']) { const d = D(n); if (d) { d.dirty = false; removeDoc(d.id); } } return JSON.stringify(out)"
        T 'G04 Blocked by GitHub Sync: the group stays pending, no tab opened, nothing changed; it applies once unblocked' "$r $(& $disk)" ($r -match '^\["pending","[^"]*No document was changed\.",false,false,"applied"\]$' -and (& $diskOk))
        # Reject all.
        $r = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); gb('ae-reject-all').click(); await pause(600); const out = [m.edits.group.status, m.edits.items.map(p => p.status).join(','), !!D('plan.md'), !!D('shop.md')]; for (const p of m.edits.items) { try { await invoke('cmd_ai_edit_apply', { id: p.id, doc: null, path: null, text: null, auto: false, root: null }); out.push('applied'); } catch (e) { out.push(String(e).slice(0, 23)); } } return JSON.stringify(out)"
        T 'G05 Reject all: both rejected, nothing opened or changed, and neither can be applied afterwards' "$r $(& $disk)" ($r -eq '["rejected","rejected,rejected",false,false,"This change was already","This change was already"]' -and (& $diskOk))
        # The backend refuses one change of a group applied alone (the page offers no such button).
        $r = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); const p = m.edits.items[0]; const t = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() }); const d = await openPath(t.path, { quiet: true, data: t }); let e1 = ''; try { await invoke('cmd_ai_edit_apply', { id: p.id, doc: d.id, path: d.path, text: d.content, auto: false, root: aeVaultRoot() }); e1 = 'applied'; } catch (e) { e1 = String(e); } const out = [e1, d.content.includes('- [x]'), m.edits.items.map(x => x.status).join(',')]; await aeRejectAll(m); d.dirty = false; removeDoc(d.id); return JSON.stringify(out)"
        T 'G06 One change of a group sent alone to the backend is refused ("use Apply all"); the document is unchanged' "$r $(& $disk)" ($r -match '^\["This change is one of several from the same reply: use Apply all[^"]*",false,"pending,pending"\]$' -and (& $diskOk))
        # Screenshots (004 corrective): a real group card with its review open and the Context list shown, narrow light and default dark.
        $r = J "$Q acNewConversation(); await pause(300); await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); for (const d of lastEl().querySelectorAll('.ai-edit-review')) d.open = true; const t = E('ai-ctx-toggle'); if (!t.hidden && t.getAttribute('aria-expanded') !== 'true') t.click(); window.__gshot = m; themeOverride = 'light'; applyTheme(); acSetWidth(260, false); await pause(400); lastEl().scrollIntoView({ block: 'end' }); return m.edits.items.length"
        Shot 'group-card-light-260' -Panel
        J "$Q themeOverride = 'dark'; applyTheme(); acSetWidth(360, false); await pause(400); lastEl().scrollIntoView({ block: 'end' }); return 1" | Out-Null
        Shot 'group-card-dark-360' -Panel
        $r2 = J "$Q await aeRejectAll(window.__gshot); themeOverride = 'light'; applyTheme(); const t = E('ai-ctx-toggle'); if (t.getAttribute('aria-expanded') === 'true') t.click(); return window.__gshot.edits.group.status"
        T 'G00b Screenshots of a real group card (review open, Context list shown): group-card-light-260, group-card-dark-360; then rejected' "n=$r $r2" ($r -eq '2' -and $r2 -eq 'rejected')
        # ---- 011 corrective: exact group membership through the real command ----
        # Two replies in one conversation (two groups) and a single-change reply; each malformed request is refused and uses nothing up.
        Reply ("One.`n`n" + '```nmd-edit S1' + "`n<<<<<<< FIND`n- [ ] Build raised bed`n======= REPLACE WITH`n- [x] Build raised bed`n>>>>>>> END`n" + '```' + "`n")
        $r = J "$Q acNewConversation(); await pause(300); await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const solo = await askE('Just one @r'); window.__gsolo = solo; return JSON.stringify([solo.edits.items.length, !!solo.edits.group])"
        T 'G07a A reply with one change is not a group (it keeps its own Apply)' $r ($r -eq '[1,false]')
        Reply $TWO
        $r = J "$Q const m1 = await askE('Update both @r'); const m2 = await askE('Update both again @r'); const solo = window.__gsolo; window.__g1 = m1; window.__g2 = m2; const t = {}; for (const m of [m1, m2]) for (const p of m.edits.items) { const x = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() }); const d = D(x.path.split('\\').pop()) || await openPath(x.path, { quiet: true, data: x }); p.doc = d.id; t[p.id] = d; } await pause(300); const it = (p) => ({ id: p.id, doc: t[p.id].id, path: t[p.id].path, text: t[p.id].content }); const tryG = async (g, ps) => { try { await invoke('cmd_ai_edit_apply_group', { group: g, items: ps.map(it), auto: false, root: aeVaultRoot() }); return 'APPLIED'; } catch (e) { return String(e).slice(0, 50); } }; const [a1, b1] = m1.edits.items, [a2, b2] = m2.edits.items; const sp = solo.edits.items[0]; const sx = await invoke('cmd_ai_edit_target', { id: sp.id, root: aeVaultRoot() }); t[sp.id] = D('plan.md'); const out = [m1.edits.group.id !== m2.edits.group.id && /^gp[0-9a-f]+$/.test(m1.edits.group.id)]; out.push(await tryG(m1.edits.group.id, [a1])); out.push(await tryG(m1.edits.group.id, [a1, a1])); out.push(await tryG(m1.edits.group.id, [a1, b2])); out.push(await tryG(m2.edits.group.id, [a1, b2])); out.push(await tryG(m1.edits.group.id, [a1, b1, sp])); out.push(await tryG(m1.edits.group.id, [sp])); out.push(await tryG('g999999', [sp])); out.push(await tryG('', [a1, b1])); const unchanged = D('plan.md').content.includes('- [ ] Buy seeds') && D('shop.md').content.includes('- milk'); out.push(unchanged); return JSON.stringify(out)"
        $NG = 'Not applied: these are not exactly the changes of '
        $o = $r | ConvertFrom-Json
        T 'G07b Exact membership: a single-member subset, a duplicate, members of two replies (under either reply), every member plus a single change, and a single change alone are refused; an unknown or empty group is refused; no document changed' $r ($o.Count -eq 10 -and $o[0] -eq $true -and $o[1] -eq $NG -and $o[2] -eq $NG -and $o[3] -eq $NG -and $o[4] -eq $NG -and $o[5] -eq $NG -and $o[6] -eq $NG -and $o[7] -like 'Not applied: these changes were already applied*' -and $o[8] -like 'These changes have expired*' -and $o[9] -eq $true)
        # Nothing was used up: both groups and the single change still apply (through the page), each once.
        $r = J "$Q const m1 = window.__g1, m2 = window.__g2, solo = window.__gsolo; const out = []; await aeApplyAll(m1); out.push(m1.edits.group.status, m1.edits.items.map(p => p.status).join(',')); const a = D('plan.md'), s = D('shop.md'); out.push(a.content.includes('- [x] Buy seeds'), s.content.includes('oat milk')); await aeUndoAll(m1); out.push(m1.edits.group.status, a.content.includes('- [ ] Buy seeds'), s.content.includes('- milk')); await aeApply(solo, solo.edits.items[0], false); out.push(solo.edits.items[0].status, a.content.includes('- [x] Build raised bed')); aeUndo(solo, solo.edits.items[0]); await pause(200); out.push(a.content.includes('- [ ] Build raised bed')); await aeApplyAll(m2); out.push(m2.edits.group.status); for (const d of [a, s]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        T 'G07c After the refused requests nothing was used up: the first reply applies and undoes as a group, the single change applies, the second reply applies' "$r $(& $disk)" ($r -eq '["applied","applied,applied",true,true,"undone",true,true,"applied",true,true,"applied"]' -and (& $diskOk))

        # ---- stale second target from an intervening UNSAVED editor change ----
        $r = J "$Q await vfiles(['Projects\\plan.md', 'Notes\\shop.md']); const m = await askE('Update both @r'); for (const p of m.edits.items) { const t = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() }); await openPath(t.path, { quiet: true, data: t }); p.doc = D(p.label === 'S1' ? 'plan.md' : 'shop.md').id; } await pause(300); const a = D('plan.md'), s = D('shop.md'); const aBefore = a.content; setActiveTab(s.id); await pause(200); setLayoutMode('edit-only'); await pause(200); editor.setSelectionRange(s.content.length, s.content.length); editor.focus(); window.__gx = { m, aBefore }; return 1"
        Cdp 'Input.insertText' @{ text = "- typed by you`n" } | Out-Null
        $r = J "$Q const { m, aBefore } = window.__gx; await pause(300); syncFromEditor(); const a = D('plan.md'), s = D('shop.md'); const typed = s.content; gb('ae-apply-all').click(); await gwait(m); const out = [typed.includes('typed by you'), s.dirty, m.edits.group.status, m.edits.group.note, a.content === aBefore, s.content === typed, m.edits.items.map(p => p.status).join(',')]; for (const d of [a, s]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        T 'G08 Stale second target (an unsaved edit typed into shop.md after the proposals): Apply all changes nothing; plan.md unchanged; your typing kept; disk unchanged' "$r $(& $disk)" ($r -match '^\[true,true,"failed","Not applied: [^"]*shop\.md[^"]*No document was changed\.[^"]*",true,true,"failed,failed"\]$' -and (& $diskOk))

        # ---- a group with a new note: Apply all, Undo all; refused when the note was edited or saved ----
        $NOTE = '```nmd-edit S1' + "`n<<<<<<< FIND`n- [ ] Buy seeds`n======= REPLACE WITH`n- [x] Buy seeds`n>>>>>>> END`n" + '```' + "`n`n" + '```nmd-new Garden log' + "`nDay one.`n" + '```' + "`n"
        Reply $NOTE
        $askNote = "await vfiles(['Projects\\plan.md']); const m = await askE('Plan and a note @r'); gb('ae-apply-all').click(); await gwait(m); const a = D('plan.md'); const n = docs.find(d => d.id === m.edits.items[1].newDoc);"
        $r = J "$Q $askNote const n0 = docs.length; const g1 = [m.edits.items.map(p => p.kind).join(','), m.edits.group.status, a.content.includes('- [x] Buy seeds'), !!n, n && n.content, n && !n.path, n && n.dirty]; gb('ae-undo-all').click(); await gwait(m); const g2 = [m.edits.group.status, m.edits.items.map(p => p.status).join(','), a.content.includes('- [ ] Buy seeds'), docs.some(d => d.id === n.id), docs.length === n0 - 1, m.edits.group.note]; a.dirty = false; removeDoc(a.id); return JSON.stringify([g1, g2])"
        $o = $r | ConvertFrom-Json
        T 'G09 Group with a new note: Apply all edits plan.md and opens the note (unsaved, no file); Undo all restores plan.md and closes the unchanged note; disk unchanged' "$r $(& $disk)" ($o[0][0] -eq 'edit,new' -and $o[0][1] -eq 'applied' -and $o[0][2] -and $o[0][3] -and $o[0][4] -eq "Day one.`n" -and $o[0][5] -and $o[0][6] -and $o[1][0] -eq 'undone' -and $o[1][1] -eq 'undone,undone' -and $o[1][2] -and -not $o[1][3] -and $o[1][4] -and (& $diskOk))
        # The note edited since: Undo all refuses entirely, names the note, and changes nothing.
        $r = J "$Q $askNote setActiveTab(n.id); await pause(200); editor.setSelectionRange(n.content.length, n.content.length); editor.focus(); window.__gx = { m, a, n }; return 1"
        Cdp 'Input.insertText' @{ text = 'Mine.' } | Out-Null
        $r = J "$Q const { m, a, n } = window.__gx; await pause(300); syncFromEditor(); const mine = n.content; const aAfter = a.content; gb('ae-undo-all').click(); await gwait(m); const out = [m.edits.group.status, m.edits.group.note, a.content === aAfter, docs.some(d => d.id === n.id) && n.content === mine, m.edits.items.map(p => p.status).join(',')]; for (const d of [a, n]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        T 'G10 The new note edited after Apply all: Undo all undoes nothing (plan.md keeps the change, the note keeps your text) and names "Garden log"' "$r $(& $disk)" ($r -match '^\["applied","Not undone: the new note \\"Garden log\\" was edited[^"]*No document was changed\.[^"]*",true,true,"applied,applied"\]$' -and (& $diskOk))
        # The note saved since (a real Save to a disposable folder outside the Vault; the dialog path is preset): refused, the saved file untouched.
        $sv = "$sp\g10-saved"; Remove-Item $sv -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $sv -Force | Out-Null
        $svp = "$sv\Garden log.md"
        $r = J "$Q $askNote n.path = '$($svp.Replace('\','\\'))'; const ok = await saveDocGeneric(n, false); const aAfter = a.content; gb('ae-undo-all').click(); await gwait(m); const out = [ok, n.dirty, m.edits.group.status, m.edits.group.note, a.content === aAfter, docs.some(d => d.id === n.id), m.edits.items.map(p => p.status).join(',')]; for (const d of [a, n]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        $savedOk = (Test-Path -LiteralPath $svp) -and ([IO.File]::ReadAllText($svp) -replace "`r`n", "`n") -eq "Day one.`n"
        T 'G11 The new note saved after Apply all: Undo all undoes nothing, names "Garden log"; the saved file is untouched' "$r saved=$savedOk $(& $disk)" ($r -match '^\[true,false,"applied","Not undone: the new note \\"Garden log(\.md)?\\" was saved\.[^"]*No document was changed\.[^"]*",true,true,"applied,applied"\]$' -and $savedOk -and (& $diskOk))
        Remove-Item $sv -Recurse -Force -ErrorAction SilentlyContinue
        # An edited document changed since: refused before the new note is closed.
        $r = J "$Q $askNote setActiveTab(a.id); await pause(200); setLayoutMode('edit-only'); await pause(200); editor.setSelectionRange(0, 0); editor.focus(); window.__gx = { m, a, n }; return 1"
        Cdp 'Input.insertText' @{ text = 'X' } | Out-Null
        $r = J "$Q const { m, a, n } = window.__gx; await pause(300); syncFromEditor(); gb('ae-undo-all').click(); await gwait(m); const out = [m.edits.group.status, m.edits.group.note, docs.some(d => d.id === n.id), a.content.startsWith('X')]; for (const d of [a, n]) { d.dirty = false; removeDoc(d.id); } return JSON.stringify(out)"
        T 'G12 plan.md edited after Apply all: Undo all undoes nothing and the new note stays open' "$r $(& $disk)" ($r -match '^\["applied","Not undone: plan\.md \(S1\) changed after[^"]*",true,true\]$' -and (& $diskOk))
        T 'G99 After every G check: plan.md and shop.md unchanged on disk; no file created' "$(& $disk) files $fc0 -> $(FileCount)" ((& $diskOk) -and (FileCount) -eq $fc0)
    }
}
finally {
    try { Cdp 'Emulation.clearDeviceMetricsOverride' @{} | Out-Null } catch {}
    Stop-App
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\NOTEPADMD_AI_FIXTURE_URL -ErrorAction SilentlyContinue
}

$pass = @($results | Where-Object Result -eq 'PASS').Count
$fail = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ''
Write-Host "AI v2.3.0 stage 3 ($Tag): $pass passed, $fail failed"
$out = "$sp\results"
New-Item -ItemType Directory $out -Force | Out-Null
$results | Format-Table -AutoSize -Wrap | Out-String -Width 400 | Set-Content "$out\ai-v230-stage3-$Tag.txt" -Encoding UTF8
if ($fail -gt 0) { exit 1 }
