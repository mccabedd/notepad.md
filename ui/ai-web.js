/* ---------- AI Assistant: web search and cost (Stage 5) ----------
 * The composer's Web toggle, the web sources of a reply and the cost line under it.
 *
 * - Web is shown only with Settings > AI Assistant > Web search on, and works only where the
 *   provider documents a web search tool for the chosen model (the Rust side decides: ai/search.rs).
 *   Elsewhere it stays visible but unavailable, with the reason. No other model or provider is used.
 * - It is for one message: it turns itself off after sending. That message goes alone: no
 *   documents, no attached context, no earlier messages and no custom instructions, so nothing
 *   private is turned into a search query. The Edit toggle can't be on at the same time.
 * - Web sources are links the provider reported, checked again here (http/https only, no user
 *   name or password in them) and opened in the system browser. Nothing from a web page can
 *   propose a change: a web search reply never carries edits.
 * - The cost line is notepad.md's own estimate from the usage the provider reported, never the
 *   bill. An unknown cost is shown as unknown, never as $0.
 */

const awState = { on: false, search: null };

function awAllowed() {
  return !!(aiChat.config && aiChat.config.enabled && aiChat.config.webSearch);
}

function awSupported() {
  return !!(awState.search && awState.search.supported);
}

function awReason() {
  return (awState.search && awState.search.reason) || 'Web search is not available for this provider or model.';
}

/** Called from aiChatSync with the support Settings reported (undefined keeps the last). */
function awSync(search) {
  if (search !== undefined) awState.search = search || null;
  awSyncToggle();
}

function awSyncToggle() {
  const b = acEl('ai-web-toggle');
  if (!b) return;
  const show = awAllowed();
  b.hidden = !show;
  if (!show || !awSupported()) awState.on = false;
  b.setAttribute('aria-pressed', awState.on ? 'true' : 'false');
  b.setAttribute('aria-disabled', show && !awSupported() ? 'true' : 'false');
  b.classList.toggle('on', awState.on);
  b.title = awSupported() ? 'Web: search the web for this message only (sent alone, without your documents or earlier messages)' : 'Web search is not available: ' + awReason();
  const note = acEl('ai-web-note');
  if (note) note.hidden = !awState.on;
  const panel = acEl('ai-panel');
  if (panel) panel.classList.toggle('ai-web-on', awState.on);
}

function awToggle() {
  if (!awSupported()) {
    acAnnounce(awReason());
    const s = acEl('ai-status');
    s.textContent = 'Web search is not available: ' + awReason();
    s.hidden = false;
    return;
  }
  awState.on = !awState.on;
  if (awState.on && aeState.intent) {
    aeState.intent = false;
    aeSyncToggle();
  }
  awSyncToggle();
  acAnnounce(awState.on ? 'Web search on for the next message. It is sent alone, without your documents or earlier messages.' : 'Web search off.');
}

/** Turns the toggle off (the Edit toggle was turned on). */
function awOff() {
  if (!awState.on) return;
  awState.on = false;
  awSyncToggle();
}

/** Takes the Web toggle for the message being sent (and resets it). */
function awTake() {
  const v = awState.on && awAllowed() && awSupported();
  awState.on = false;
  awSyncToggle();
  return v;
}

/* ---------- web sources ---------- */

/** A link the page will open: http/https only, no user name or password, at most 2048 characters. */
function awSafeUrl(u) {
  if (typeof u !== 'string' || u.length > 2048 || !/^https?:\/\//i.test(u) || /[\s<>"]/.test(u)) return null;
  try {
    const p = new URL(u);
    if ((p.protocol !== 'https:' && p.protocol !== 'http:') || p.username || p.password || !p.hostname) return null;
    return { url: u, host: p.hostname };
  } catch (_) {
    return null;
  }
}

/** The sources as kept with a message: checked again, numbered 1..50, without anything else. */
function awSources(list) {
  if (!Array.isArray(list)) return [];
  const out = [];
  const seen = new Set();
  for (const s of list) {
    if (!s || typeof s !== 'object' || !Number.isInteger(s.n) || s.n < 1 || s.n > 50 || seen.has(s.n)) continue;
    const ok = awSafeUrl(s.url);
    if (!ok) continue;
    seen.add(s.n);
    const title = typeof s.title === 'string' ? s.title.replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, 300) : '';
    out.push({ n: s.n, url: ok.url, title, host: ok.host });
    if (out.length >= 50) break;
  }
  return out;
}

/** The reply text with [W1] markers where the provider placed its citations (UTF-16 offsets). */
function awMarkText(text, marks, sources) {
  if (!Array.isArray(marks) || !marks.length || !sources || !sources.length) return text;
  const known = new Set(sources.map((s) => s.n));
  const at = new Map();
  for (const m of marks) {
    if (!m || !known.has(m.n) || !Number.isInteger(m.at) || m.at < 0 || m.at > text.length) continue;
    let pos = m.at;
    // Never between the two halves of a surrogate pair.
    if (pos > 0 && pos < text.length && /[\ud800-\udbff]/.test(text[pos - 1])) pos++;
    if (!at.has(pos)) at.set(pos, []);
    if (!at.get(pos).includes(m.n)) at.get(pos).push(m.n);
  }
  let out = text;
  for (const pos of [...at.keys()].sort((a, b) => b - a)) {
    const tag = at
      .get(pos)
      .filter((n) => !out.slice(Math.max(0, pos - 12), pos + 12).includes('[W' + n + ']'))
      .map((n) => '[W' + n + ']')
      .join('');
    if (tag) out = out.slice(0, pos) + tag + out.slice(pos);
  }
  return out;
}

function awCiteLink(s) {
  const a = document.createElement('a');
  a.className = 'ai-wcite';
  a.href = s.url;
  a.textContent = '[W' + s.n + ']';
  a.title = s.url;
  a.setAttribute('aria-label', 'Web source ' + s.n + ': ' + (s.title || s.host) + ' (opens in your browser)');
  return a;
}

/** Turns [W1] in a rendered reply into links, for that reply's own sources only. Code is left as it is. */
function awLinkCitations(frag, web) {
  if (!web || !web.length) return frag;
  const known = new Map(web.map((s) => [s.n, s]));
  const walker = document.createTreeWalker(frag, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) => (n.parentElement && n.parentElement.closest('code, pre, a') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
  });
  const nodes = [];
  while (walker.nextNode()) if (/\[W\d{1,2}\]/.test(walker.currentNode.nodeValue)) nodes.push(walker.currentNode);
  for (const node of nodes) {
    const out = document.createDocumentFragment();
    for (const p of node.nodeValue.split(/(\[W\d{1,2}\])/)) {
      const m = /^\[W(\d{1,2})\]$/.exec(p);
      if (m && known.has(Number(m[1]))) out.appendChild(awCiteLink(known.get(Number(m[1]))));
      else if (p) out.appendChild(document.createTextNode(p));
    }
    node.replaceWith(out);
  }
  return frag;
}

const AW_SEARCH_ERRORS = {
  too_many_requests: 'the provider limited the searches',
  invalid_tool_input: 'a search was refused',
  max_uses_exceeded: 'the search limit for one message (3) was reached',
  query_too_long: 'a search was too long',
  request_too_large: 'the search request was too large',
  unavailable: 'web search was unavailable',
  other: 'a search failed',
};

/** "Web sources" under a reply: links to the pages it cites, what was searched, and any problems. */
function awSourcesEl(m) {
  const box = document.createElement('div');
  box.className = 'ai-web-sources';
  const head = document.createElement('div');
  head.className = 'ai-web-head';
  head.textContent = m.web && m.web.length ? 'Web sources (from the web: check them before relying on them)' : 'Web search: no sources were cited.';
  box.appendChild(head);
  if (m.web && m.web.length) {
    const ul = document.createElement('ul');
    for (const s of m.web) {
      const li = document.createElement('li');
      li.appendChild(awCiteLink(s));
      const t = document.createElement('span');
      t.className = 'ai-web-title';
      t.textContent = ' ' + (s.title || s.host);
      li.appendChild(t);
      const h = document.createElement('span');
      h.className = 'ai-web-host';
      h.textContent = ' · ' + s.host;
      li.appendChild(h);
      ul.appendChild(li);
    }
    box.appendChild(ul);
  }
  const extra = [];
  if (m.webQueries && m.webQueries.length) extra.push('Searched: ' + m.webQueries.map((q) => '“' + q + '”').join(', '));
  if (m.webRejected) extra.push(m.webRejected + ' citation' + (m.webRejected === 1 ? ' was' : 's were') + ' left out (unsafe or unusable links).');
  if (m.webErrors && m.webErrors.length) extra.push('Search problems: ' + [...new Set(m.webErrors.map((e) => AW_SEARCH_ERRORS[e] || AW_SEARCH_ERRORS.other))].join('; ') + '.');
  for (const x of extra) {
    const d = document.createElement('div');
    d.className = 'ai-web-extra';
    d.textContent = x;
    box.appendChild(d);
  }
  return box;
}

/* ---------- cost ---------- */

/** Micro-dollars as dollars: "$0.0031", "$1.25", "< $0.0001". */
function awUsd(micro) {
  if (typeof micro !== 'number' || !Number.isFinite(micro)) return '';
  if (micro === 0) return '$0.00';
  if (micro < 100) return '< $0.0001';
  const d = micro / 1e6;
  if (d < 0.01) return '$' + d.toFixed(4);
  if (d < 1) return '$' + d.toFixed(3);
  return '$' + d.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function awNum(n) {
  return typeof n === 'number' ? n.toLocaleString() : '';
}

/** Tokens and searches as reported ("1,234 in, 56 out, 1 web search"), or '' when not reported. */
function awUsageText(u) {
  if (!u || typeof u !== 'object') return '';
  const parts = [];
  if (typeof u.inputTokens === 'number') parts.push(awNum(u.inputTokens) + ' in');
  if (typeof u.cachedInputTokens === 'number' && u.cachedInputTokens) parts.push(awNum(u.cachedInputTokens) + ' cached');
  if (typeof u.outputTokens === 'number') parts.push(awNum(u.outputTokens) + ' out');
  if (typeof u.reasoningTokens === 'number' && u.reasoningTokens) parts.push(awNum(u.reasoningTokens) + ' reasoning');
  if (typeof u.webSearchCalls === 'number' && u.webSearchCalls) parts.push(awNum(u.webSearchCalls) + ' web search' + (u.webSearchCalls === 1 ? '' : 'es'));
  return parts.length ? 'Tokens: ' + parts.join(', ') : '';
}

/** The cost line under a reply (this session only: it isn't kept in history). */
function awCostText(m) {
  const c = m.cost;
  if (!c || typeof c !== 'object') return '';
  const price = c.pricing === 'user' ? 'your rates' : c.pricing ? 'prices ' + c.pricing.replace('built-in ', 'checked ') : '';
  let s;
  if (c.kind === 'estimate' && typeof c.micro === 'number') s = 'Estimated cost ' + awUsd(c.micro) + (price ? ' (' + price + ')' : '');
  else if (c.kind === 'held' && typeof c.micro === 'number') s = 'Actual cost unknown: the provider may have charged for it, so the reserved estimate of ' + awUsd(c.micro) + ' counts toward notepad.md\u2019s monthly limit';
  else if (c.kind === 'none') s = 'Not charged: the request wasn\u2019t sent, or the provider refused it before doing any work';
  else s = 'Cost unknown' + (c.pricing ? ' (no usage reported)' : ' (no prices for this model)');
  const u = awUsageText(m.usage);
  return [u, s + (c.saved === false ? '. It could not be recorded in the usage figures.' : '.')].filter(Boolean).join(' · ');
}

function awCostEl(m) {
  const t = awCostText(m);
  if (!t) return null;
  const d = document.createElement('div');
  d.className = 'ai-cost';
  d.textContent = t;
  return d;
}

/** Takes what a finished web reply reports (and its cost) into the message. */
function awTakeFinish(m, ev) {
  if (ev.cost && typeof ev.cost === 'object') m.cost = ev.cost;
  if (ev.usage && typeof ev.usage === 'object') m.usage = ev.usage;
  if (!m.webSearch || !ev.citations || typeof ev.citations !== 'object') return;
  const c = ev.citations;
  m.web = awSources(c.sources);
  m.webMarks = Array.isArray(c.marks) ? c.marks.filter((k) => k && Number.isInteger(k.n) && Number.isInteger(k.at)).slice(0, 1000) : [];
  m.webQueries = Array.isArray(c.queries) ? c.queries.filter((q) => typeof q === 'string').map((q) => q.slice(0, 200)).slice(0, 10) : [];
  m.webErrors = Array.isArray(c.errors) ? c.errors.filter((e) => typeof e === 'string').slice(0, 10) : [];
  m.webRejected = Number.isInteger(c.rejected) && c.rejected > 0 ? c.rejected : 0;
}
