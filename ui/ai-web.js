/* ---------- AI Assistant: web search and cost (Stage 5) ----------
 * The composer's Web toggle, the web sources of a reply and the cost warning under it.
 *
 * - Web is shown only with Settings > AI Assistant > Web search on, and works only where the
 *   provider documents a web search tool for the chosen model (the Rust side decides: ai/search.rs).
 *   Elsewhere it stays visible but unavailable, with the reason. No other model or provider is used.
 * - v2.3.0 Stage C (REF-09/19): Web is a preference for this session. It starts off when the
 *   app starts and stays as set across sending, replies, failures, Stop, collapsing the panel and
 *   other conversations, until you turn it off. Whether it applies to a message also depends on
 *   the context: it works with None, Current document and selected text only, and is paused
 *   (not cleared) with Open tabs, Chosen Vault files or Vault search; on the provider and model;
 *   and on Edit: Web and edits never go together, so Edit pauses it for that message, and
 *   turning Web on turns Edit off.
 * - What a web search message carries (REF-20, ai/scope.rs): the message, the context chosen, and
 *   the newest earlier messages that came only from that context (none from Vault files, Vault
 *   search, open tabs, another document, or from before this version). No custom instructions.
 * - Web sources are links the provider reported, checked again here (http/https only, no user
 *   name or password in them) and opened in the system browser. Nothing from a web page can
 *   propose a change: a web search reply never carries edits.
 * - The cost line is notepad.md's own estimate from the usage the provider reported, never the
 *   bill. An unknown cost is shown as unknown, never as $0.
 */

const awState = { requested: false, search: null };

function awAllowed() {
  return !!(aiChat.config && aiChat.config.enabled && aiChat.config.webSearch);
}

function awSupported() {
  return !!(awState.search && awState.search.supported);
}

function awReason() {
  return (awState.search && awState.search.reason) || 'Web search is not available for this provider or model.';
}

/** The composer's context allows a web search: None, Current document or selected text only. */
function awContextOk() {
  const m = typeof acCtxScopeMode === 'function' ? acCtxScopeMode() : 'none';
  return m === 'none' || m === 'document' || m === 'selection';
}

/** Why a requested search won't apply to the next message: '', 'provider', 'context' or 'edit'. */
function awPaused() {
  if (!awState.requested || !awAllowed()) return '';
  if (!awSupported()) return 'provider';
  if (!awContextOk()) return 'context';
  if (typeof aeState !== 'undefined' && aeState.intent) return 'edit';
  return '';
}

/** Whether the next message is a web search request. */
function awEffective() {
  return awState.requested && awAllowed() && awPaused() === '';
}

/** Called from aiChatSync with the support Settings reported (undefined keeps the last). */
function awSync(search) {
  if (search !== undefined) awState.search = search || null;
  awSyncToggle();
}

const AW_CHARGES = 'The provider may charge for each search.';

/** Corrective 016: the button's tooltip is short and says the state; the details are in the
 *  accessible description (awTip), Help and Settings > AI Assistant. */
function awShortTip() {
  if (!awSupported() && !awState.requested) return 'Web search is not available for this provider or model.';
  switch (awPaused()) {
    case 'provider':
      return 'Web search paused: not available for this provider or model.';
    case 'context':
      return 'Web search paused: unavailable with this context. Choose None or Current document.';
    case 'edit':
      return 'Web search paused for this message: Edit is on.';
  }
  return awState.requested ? 'Web search enabled until turned off.' : 'Enable web search.';
}

function awTip() {
  if (!awSupported() && !awState.requested) return 'Web search is not available: ' + awReason();
  switch (awPaused()) {
    case 'provider':
      return 'Web search is on, but not available for this provider or model: ' + awReason() + ' It resumes when you choose one that supports it.';
    case 'context':
      return 'Web search is on, but paused: it is unavailable with this context selection (Open tabs, Chosen Vault files or Vault search). Choose None or Current document to resume it.';
    case 'edit':
      return 'Web search is on, but paused for this message because Edit is on. It resumes after this message.';
  }
  const what =
    'Your message is sent with the context you choose (None, Current document, or selected text only) and recent messages of this conversation that used only that context; messages that used open tabs, Vault files, Vault search or other documents are left out. ' +
    AW_CHARGES;
  return awState.requested ? 'Web search is on for your messages until you turn it off. ' + what : 'Web search is off. Turn it on to let the provider search the web for your messages. ' + what;
}

function awSyncToggle() {
  const b = acEl('ai-web-toggle');
  if (!b) return;
  const show = awAllowed();
  b.hidden = !show;
  const eff = awEffective();
  const paused = awPaused();
  b.setAttribute('aria-pressed', awState.requested && show ? 'true' : 'false');
  b.setAttribute('aria-disabled', show && !awSupported() ? 'true' : 'false');
  b.classList.toggle('on', eff);
  b.classList.toggle('suspended', show && !!paused);
  // v2.3.0 refinement A (REF-10): no permanent note under the conversation; the tooltip and the
  // accessible description describes what is actually sent. Corrective 016: the tooltip itself is
  // short; the full text stays in the accessible description.
  b.title = awShortTip();
  const desc = acEl('ai-web-desc');
  if (desc) desc.textContent = awTip() + ' More in Help, under AI Assistant.';
  const panel = acEl('ai-panel');
  if (panel) panel.classList.toggle('ai-web-on', eff);
}

function awToggle() {
  if (!awState.requested && !awSupported()) {
    acAnnounce(awReason());
    const s = acEl('ai-status');
    s.textContent = 'Web search is not available: ' + awReason();
    s.hidden = false;
    return;
  }
  awState.requested = !awState.requested;
  let msg = awState.requested ? 'Web search on.' : 'Web search off.';
  // Web and edits never go together: turning Web on turns Edit off (for this message) visibly.
  if (awState.requested && aeState.intent && awSupported() && awContextOk()) {
    aeState.intent = false;
    aeSyncToggle();
    msg += ' Edit turned off: web search and edits can\u2019t be used for the same message.';
  }
  awSyncToggle();
  const why = awPaused();
  if (why === 'context') msg += ' It is paused with this context selection: choose None or Current document.';
  else if (why === 'provider') msg += ' It is not available for this provider or model.';
  acAnnounce(msg);
}

/** Edit was turned on: Web is paused for this message (the preference is kept). */
function awOff() {
  awSyncToggle();
}

/** Whether the message being sent is a web search request. The preference stays as it is. */
function awTake() {
  return awEffective();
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

/* v2.3.0 Stage 2 (006): what a web search request came to, from the provider's events (ai/search.rs
 * OUTCOMES), so a reply never claims a search the evidence doesn't show:
 *   not_sent        refused before it was sent (or never left this computer)
 *   rejected        sent, and the provider refused or failed it
 *   no_reply        no reply arrived; whether it was sent isn't known
 *   not_invoked     the provider replied without searching
 *   search_started  a search began; the reply stopped before its results
 *   search_failed   every search failed
 *   no_citations    searched; the reply cites no page
 *   cited           the reply cites web pages
 * An older record has no outcome: it says only that a search was asked for ("legacy"). */
const AW_OUTCOMES = ['not_sent', 'rejected', 'no_reply', 'not_invoked', 'search_started', 'search_failed', 'no_citations', 'cited'];

function awOutcome(m) {
  if (!m || !m.webSearch) return '';
  if (AW_OUTCOMES.includes(m.webOutcome)) return m.webOutcome;
  if (m.web && m.web.length) return 'cited'; // cited pages are evidence of a search
  if (m.streaming) return '';
  // Stopped or interrupted with no final report (yet): only what the events showed is claimed.
  if (m.state === 'cancelled' || m.state === 'incomplete') return awStarted(m) > 0 ? 'search_started' : 'unknown';
  return 'legacy';
}

/** Searches the stream showed had started (live, or as kept in history). */
function awStarted(m) {
  return Math.max(Number.isInteger(m.webStarted) ? m.webStarted : 0, Number.isInteger(m.webSearches) ? m.webSearches : 0);
}

/** The first line under a web search reply, for its outcome. */
function awOutcomeText(m) {
  const o = awOutcome(m);
  const stopped = m.state === 'cancelled' || m.state === 'incomplete';
  switch (o) {
    case 'not_sent': return 'Web search: not sent, so no search ran.';
    case 'rejected': return 'Web search: the provider refused or failed the request; no search is known to have run.';
    case 'no_reply': return 'Web search: no reply arrived, so it isn\u2019t known whether a search ran.';
    case 'not_invoked': return stopped ? 'Web search: no search was reported before the reply stopped.' : 'Web search: the model answered without searching the web, so this reply is not based on a web search.';
    case 'search_started': return 'Web search: a search started, but the reply stopped before its results arrived.';
    case 'search_failed': return 'Web search: the search failed, so this reply is not based on web results.';
    case 'no_citations': return 'Web search: the web was searched, but the reply cites no sources.';
    case 'cited': return 'Web sources (from the web: check them before relying on them)';
    case 'unknown': return 'Web search: the reply stopped before the provider said whether a search ran.';
    default: return 'Web search was asked for. This older record doesn\u2019t show whether a search ran.';
  }
}

/** "Searching the web…" while a reply streams, only after the provider's events showed a search. */
function awProgressText(m) {
  if (!m || !m.webSearch || !m.streaming || !(m.webStarted > 0)) return '';
  return m.webStarted === 1 ? 'Searching the web…' : 'Searching the web (' + m.webStarted + ' searches)…';
}

/** The tag under a web search message: what went with it, or that it wasn't sent (from its
 *  reply). Whether a search actually ran is said under the reply. */
function awTagText(next, m) {
  if (next && next.role === 'assistant' && awOutcome(next) === 'not_sent') return 'Web search requested (not sent)';
  const src = m && Array.isArray(m.sources) && m.sources.length ? m.sources[0] : null;
  const n = m && Number.isInteger(m.webHistory) ? m.webHistory : null;
  if (n === null && !src) return 'Web search requested';
  const parts = [];
  if (src) parts.push(src.part === 'selection' ? 'the selected text' : 'the current document');
  if (n) parts.push(n + ' earlier message' + (n === 1 ? '' : 's'));
  return 'Web search requested: sent with ' + (parts.length ? parts.join(' and ') : 'this message only');
}

/** "Web sources" under a reply: what the request came to, links to the pages it cites, what was
 * searched, and any problems. */
function awSourcesEl(m) {
  const box = document.createElement('div');
  box.className = 'ai-web-sources';
  box.dataset.outcome = awOutcome(m) || 'legacy';
  const head = document.createElement('div');
  head.className = 'ai-web-head';
  head.textContent = awOutcomeText(m);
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
  // Corrective 017: the search terms stay recorded (m.webQueries) but are not shown.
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

/** v2.3.0 (004, Stage B): only what needs attention stays under a reply (cost unknown or partial,
 * not charged, not recorded). Routine figures (tokens, an estimated cost) are in Settings (Last
 * request) and the status bar's estimated usage remaining. A "held" cost is from a conversation
 * saved before Stage B: a historical reservation estimate, never a charge. */
function awCostText(m) {
  const c = m.cost;
  if (!c || typeof c !== 'object') return '';
  let s = '';
  if (c.kind === 'held' && typeof c.micro === 'number') s = 'Actual cost unknown: the provider may have charged for it (' + awUsd(c.micro) + ' was reserved by an earlier test build, as an estimate)';
  else if (c.kind === 'none') s = 'Not charged: the request wasn\u2019t sent, or the provider refused it before doing any work';
  else if (c.kind === 'partial' && typeof c.micro === 'number') s = 'Cost partly known: ' + awUsd(c.micro) + ' estimated from the usage reported before it stopped; the provider may have charged more';
  else if (c.kind === 'missing') s = 'Cost unknown: the provider reported no usage, and may still have charged for it';
  else if (c.kind !== 'estimate' && c.kind !== 'duplicate') s = 'Cost unknown' + (c.pricing ? ' (no usage reported)' : ' (no prices for this model)');
  if (c.saved === false) s = (s ? s + '. ' : '') + 'It could not be recorded in the usage figures';
  return s ? s + '.' : '';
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
  if (!m.webSearch) return;
  // Not sent: refused here before sending (an unbounded cost, an unknown price, a start error).
  if (AW_OUTCOMES.includes(ev.webOutcome)) m.webOutcome = ev.webOutcome;
  else if (ev.status === 'error' && ev.error && (ev.error.code === 'price' || ev.error.code === 'start')) m.webOutcome = 'not_sent';
  if (!ev.citations || typeof ev.citations !== 'object') return;
  const c = ev.citations;
  if (Number.isInteger(c.started) && c.started >= 0) m.webStarted = Math.min(99, Math.max(m.webStarted || 0, c.started));
  m.web = awSources(c.sources);
  m.webMarks = Array.isArray(c.marks) ? c.marks.filter((k) => k && Number.isInteger(k.n) && Number.isInteger(k.at)).slice(0, 1000) : [];
  m.webQueries = Array.isArray(c.queries) ? c.queries.filter((q) => typeof q === 'string').map((q) => q.slice(0, 200)).slice(0, 10) : [];
  m.webErrors = Array.isArray(c.errors) ? c.errors.filter((e) => typeof e === 'string').slice(0, 10) : [];
  m.webRejected = Number.isInteger(c.rejected) && c.rejected > 0 ? c.rejected : 0;
}
