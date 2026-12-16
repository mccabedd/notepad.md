/* ---------- AI Assistant: the chat panel (Stage 2) ----------
 * A panel on the right (opposite the Vault) for a chat with the provider chosen in Settings > AI
 * Assistant. A request carries the conversation typed here, the custom instructions from Settings
 * and, only when chosen in the composer's context picker (None by default), the document context
 * shown in its preview (ai-context.js).
 *
 * - The toolbar button and the panel exist only while the assistant is on.
 * - One reply at a time per conversation. Each request gets its own token; events from a request
 *   that was stopped, replaced or belongs to another conversation are dropped.
 * - Stop, New, opening another conversation, turning the assistant off, changing provider and
 *   closing or reloading the window all stop the reply (the Rust side ends the transfer too).
 * - Replies are shown as Markdown, restricted: no HTML, no images (shown as links), and links open
 *   in the system browser.
 * - History (ai/history.rs) is saved only while Settings > Keep conversation history is on;
 *   otherwise the conversation lives in this page only ("Not saved").
 */

const AI_WIDTH_DEFAULT = 360;
const AI_WIDTH_MIN = 260;
const AI_MIN_EDITOR = 300;
// v2.3.0 refinement A (REF-06/07): the message box's height. settings.aiComposerH is the height you
// chose (CSS pixels; 0 = the compact default); the box is shown shorter for now when the panel has
// no room, keeping at least AI_COMPOSER_LOG_MIN of conversation in view.
const AI_COMPOSER_MIN = 40;
const AI_COMPOSER_MAX = 2000;
const AI_COMPOSER_LOG_MIN = 96;
// While a reply streams, the partial text is saved (tagged incomplete) this often, so closing the
// window mid-reply still leaves it in history.
const AI_PARTIAL_SAVE_MS = 5000;
const AI_RENDER_MS = 80;

const aiChat = {
  on: false,
  config: null, // the AI config from Settings (cmd_ai_get), or null
  conv: null, // { id, title, created, updated, provider, model, messages: [] }
  req: null, // { token, requestId, convId, msg, lastSave }
  stopped: null, // { token, msg }: the reply last stopped here, waiting for its cost
  seq: 0,
  saveChain: Promise.resolve(),
  renderTimer: 0,
  returnFocus: null,
  histOpen: false,
  histQuery: '',
  histTimer: 0,
  wired: false,
  notice: '', // a note under the conversation (e.g. earlier messages left out)
};

const acEl = (id) => document.getElementById(id);

function acId() {
  const a = new Uint8Array(12);
  crypto.getRandomValues(a);
  return [...a].map((b) => b.toString(16).padStart(2, '0')).join('');
}

function acNewConversation() {
  const now = Date.now();
  return { id: acId(), title: '', created: now, updated: now, provider: '', model: '', messages: [] };
}

function acHistoryOn() {
  return !!(aiChat.config && aiChat.config.historyEnabled);
}

function acModel() {
  const c = aiChat.config;
  const p = c && c.provider;
  return (p && c.profiles && c.profiles[p] && c.profiles[p].model) || '';
}

/* ---------- Markdown, restricted ---------- */

let acMarked = null;

function acEscape(s) {
  return String(s).replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[ch]);
}

function acMarkdown() {
  if (acMarked || !window.marked || !marked.Marked) return acMarked;
  acMarked = new marked.Marked({ gfm: true, breaks: true });
  acMarked.use({
    renderer: {
      // HTML in a reply is shown as text, never as markup.
      html(token) {
        return acEscape(token.text || token.raw || '');
      },
      // No remote images: a link to the image instead.
      image(token) {
        const label = token.text || token.href || 'image';
        return '<a href="' + acEscape(token.href || '') + '">' + acEscape('[image: ' + label + ']') + '</a>';
      },
    },
  });
  return acMarked;
}

const AC_TAGS = ['p', 'br', 'hr', 'strong', 'em', 'del', 's', 'code', 'pre', 'blockquote', 'ul', 'ol', 'li', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'a', 'table', 'thead', 'tbody', 'tr', 'th', 'td', 'span'];

/** The reply as a DocumentFragment of restricted Markdown (or plain text without a sanitiser). */
function acRender(text) {
  const md = acMarkdown();
  if (!md || !window.DOMPurify || !DOMPurify.isSupported) {
    const frag = document.createDocumentFragment();
    const p = document.createElement('p');
    p.className = 'ai-plain';
    p.textContent = text;
    frag.appendChild(p);
    return frag;
  }
  if (typeof sanitizeHtml === 'function') sanitizeHtml(''); // sets up the app's shared sanitiser hooks first
  let html;
  try {
    html = md.parse(text);
  } catch (_) {
    html = '<p>' + acEscape(text) + '</p>';
  }
  const frag = DOMPurify.sanitize(html, {
    ALLOWED_TAGS: AC_TAGS,
    ALLOWED_ATTR: ['href', 'title', 'start', 'align', 'class'],
    ALLOW_DATA_ATTR: false,
    ALLOWED_URI_REGEXP: /^(?:https?:|mailto:)/i,
    RETURN_DOM_FRAGMENT: true,
  });
  for (const a of frag.querySelectorAll('a')) {
    const href = a.getAttribute('href') || '';
    if (!/^(https?:|mailto:)/i.test(href)) a.removeAttribute('href');
    else a.title = href;
  }
  for (const el of frag.querySelectorAll('[class]')) {
    if (!/^language-[\w+#-]+$/.test(el.getAttribute('class'))) el.removeAttribute('class');
  }
  return frag;
}

/* ---------- the panel: show, hide, width ---------- */

function aiPanelMaxWidth() {
  const nav = acEl('nav');
  const navW = nav && !nav.classList.contains('hidden') ? nav.offsetWidth : 0;
  const side = acEl('sidebar');
  const sideW = side && !side.classList.contains('hidden') ? side.offsetWidth : 0;
  return Math.max(AI_WIDTH_MIN, window.innerWidth - AI_MIN_EDITOR - navW - sideW);
}

function aiPanelWidth() {
  return Math.round(Math.max(AI_WIDTH_MIN, Math.min(settings.aiWidth || AI_WIDTH_DEFAULT, aiPanelMaxWidth())));
}

function aiApplyWidth() {
  const panel = acEl('ai-panel');
  if (!panel || panel.classList.contains('hidden')) return;
  const w = aiPanelWidth();
  panel.style.width = w + 'px';
  const bar = acEl('ai-splitter');
  bar.setAttribute('aria-valuemin', String(AI_WIDTH_MIN));
  bar.setAttribute('aria-valuemax', String(Math.round(aiPanelMaxWidth())));
  bar.setAttribute('aria-valuenow', String(w));
  // The left panel is clamped against this one too.
  if (typeof applyNavWidth === 'function' && settings.navOpen) applyNavWidth();
}

function aiPanelVisible() {
  const p = acEl('ai-panel');
  return !!p && !p.classList.contains('hidden');
}

function aiSyncPanel() {
  const show = aiChat.on && settings.aiOpen;
  acEl('ai-panel').classList.toggle('hidden', !show);
  const b = acEl('tb-ai');
  if (b) {
    b.setAttribute('aria-pressed', show ? 'true' : 'false');
    b.classList.toggle('active', show);
  }
  // v2.3.0 Stage B (REF-01): the balance shows only while the panel is expanded. Collapsing it
  // changes the presentation only: replies, accounting and the figures go on as before.
  if (typeof aiSyncRemaining === 'function') aiSyncRemaining(typeof ai === 'object' ? ai.usage : null);
  if (show && typeof aiUsageLoad === 'function') aiUsageLoad();
  if (show) {
    aiApplyWidth();
    acRenderAll();
    acApplyComposerHeight();
  } else if (typeof applyNavWidth === 'function' && settings.navOpen) {
    applyNavWidth();
  }
  if (typeof updateTabScrollButtons === 'function') updateTabScrollButtons();
}

function aiOpenPanel(focus) {
  if (!aiChat.on) return;
  if (!settings.aiOpen) {
    aiChat.returnFocus = document.activeElement;
    settings.aiOpen = true;
    scheduleSessionSave();
  }
  aiSyncPanel();
  if (focus) acEl('ai-input').focus();
}

function aiClosePanel() {
  const panel = acEl('ai-panel');
  if (typeof acCtxClearSel === 'function') acCtxClearSel(); // corrective 013
  const hadFocus = panel.contains(document.activeElement);
  settings.aiOpen = false;
  scheduleSessionSave();
  aiSyncPanel();
  if (hadFocus) {
    const back = aiChat.returnFocus;
    aiChat.returnFocus = null;
    if (back && back !== document.body && document.contains(back) && !panel.contains(back) && typeof back.focus === 'function') back.focus();
    else if (typeof focusForTyping === 'function') focusForTyping();
  }
}

function aiTogglePanel() {
  if (aiPanelVisible()) aiClosePanel();
  else aiOpenPanel(true);
}

function acSetWidth(w, save) {
  settings.aiWidth = Math.round(Math.max(AI_WIDTH_MIN, Math.min(w, aiPanelMaxWidth())));
  aiApplyWidth();
  if (save) scheduleSessionSave();
}

function acWireSplitter() {
  const panel = acEl('ai-panel');
  const bar = acEl('ai-splitter');
  bar.addEventListener('mousedown', (e) => {
    if (e.button !== 0) return;
    e.preventDefault();
    const startX = e.clientX;
    const startW = panel.getBoundingClientRect().width;
    let w = startW;
    bar.classList.add('dragging');
    document.body.classList.add('nav-resizing');
    const move = (ev) => {
      // The panel is on the right: dragging its edge left makes it wider.
      w = Math.round(Math.max(AI_WIDTH_MIN, Math.min(startW - (ev.clientX - startX), aiPanelMaxWidth())));
      panel.style.width = w + 'px';
      bar.setAttribute('aria-valuenow', String(w));
    };
    const up = () => {
      window.removeEventListener('mousemove', move, true);
      window.removeEventListener('mouseup', up, true);
      bar.classList.remove('dragging');
      document.body.classList.remove('nav-resizing');
      if (w !== Math.round(startW)) acSetWidth(w, true); // saved once, when the drag ends
    };
    window.addEventListener('mousemove', move, true);
    window.addEventListener('mouseup', up, true);
  });
  bar.addEventListener('dblclick', () => acSetWidth(AI_WIDTH_DEFAULT, true));
  bar.addEventListener('keydown', (e) => {
    const cur = panel.getBoundingClientRect().width;
    const step = e.shiftKey ? 64 : 16;
    let w = null;
    if (e.key === 'ArrowLeft') w = cur + step;
    else if (e.key === 'ArrowRight') w = cur - step;
    else if (e.key === 'Home') w = AI_WIDTH_MIN;
    else if (e.key === 'End') w = aiPanelMaxWidth();
    if (w === null) return;
    e.preventDefault();
    acSetWidth(w, true);
  });
  window.addEventListener('resize', () => {
    if (aiPanelVisible()) aiApplyWidth(); // narrowed for now; the preferred width is kept
  });
}

/* ---------- the message box's height (REF-06/07) ---------- */

/** The tallest the box can be shown now: its height plus the conversation's room above the minimum. */
function acComposerMax(ta) {
  const log = acEl('ai-log');
  if (!log || log.classList.contains('hidden') || !log.offsetParent) return null; // History is showing: keep it as it is
  const max = ta.getBoundingClientRect().height + log.clientHeight - AI_COMPOSER_LOG_MIN;
  return Math.max(AI_COMPOSER_MIN, Math.floor(max));
}

/** Shows the chosen height, as tall as fits for now. Never changes the saved choice. */
function acApplyComposerHeight() {
  const ta = acEl('ai-input');
  if (!ta || !aiPanelVisible() || aiChat.gripDrag) return;
  const pref = settings.aiComposerH || 0;
  const grip = acEl('ai-grip');
  if (!pref) {
    if (ta.style.height) ta.style.height = '';
  } else {
    const max = acComposerMax(ta);
    if (max === null) return;
    const h = Math.max(AI_COMPOSER_MIN, Math.min(pref, max));
    if (ta.style.height !== h + 'px') ta.style.height = h + 'px';
  }
  if (grip) {
    const max = acComposerMax(ta);
    grip.setAttribute('aria-valuemin', String(AI_COMPOSER_MIN));
    if (max !== null) grip.setAttribute('aria-valuemax', String(max));
    grip.setAttribute('aria-valuenow', String(Math.round(ta.getBoundingClientRect().height)));
  }
}

/** Saves a height you set (a finished drag or a key), shown as tall as fits. */
function acSetComposerHeight(h) {
  const ta = acEl('ai-input');
  const max = acComposerMax(ta);
  const v = Math.round(Math.max(AI_COMPOSER_MIN, Math.min(h, max === null ? AI_COMPOSER_MAX : max, AI_COMPOSER_MAX)));
  settings.aiComposerH = v;
  acApplyComposerHeight();
  scheduleSessionSave();
}

function acWireComposerGrip() {
  const grip = acEl('ai-grip');
  const ta = acEl('ai-input');
  if (!grip || !ta) return;
  grip.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 || aiChat.gripDrag) return;
    e.preventDefault(); // no text selection, and the focus stays where it is (the text is untouched)
    const d = { id: e.pointerId, startY: e.clientY, startH: ta.getBoundingClientRect().height, h: null, done: false };
    d.h = d.startH;
    aiChat.gripDrag = d;
    try { grip.setPointerCapture(e.pointerId); } catch (_) { /* the pointer is already gone */ }
    grip.classList.add('dragging');
    document.body.classList.add('ai-grip-dragging');
    d.esc = (ev) => {
      if (ev.key !== 'Escape') return;
      ev.preventDefault();
      ev.stopPropagation();
      end(false); // Escape during a drag puts the box back
    };
    window.addEventListener('keydown', d.esc, true);
  });
  grip.addEventListener('pointermove', (e) => {
    const d = aiChat.gripDrag;
    if (!d || d.done || e.pointerId !== d.id) return;
    // The box's bottom stays put: dragging up (a smaller clientY) makes it taller. The limits are
    // worked out on every move, so a window resized during the drag is respected.
    const room = ta.getBoundingClientRect().height + acEl('ai-log').clientHeight - AI_COMPOSER_LOG_MIN;
    d.h = Math.round(Math.max(AI_COMPOSER_MIN, Math.min(d.startH + d.startY - e.clientY, Math.max(AI_COMPOSER_MIN, room), AI_COMPOSER_MAX)));
    ta.style.height = d.h + 'px';
    grip.setAttribute('aria-valuenow', String(d.h));
  });
  const end = (commit) => {
    const d = aiChat.gripDrag;
    if (!d || d.done) return;
    d.done = true;
    aiChat.gripDrag = null;
    window.removeEventListener('keydown', d.esc, true);
    grip.classList.remove('dragging');
    document.body.classList.remove('ai-grip-dragging');
    try { if (grip.hasPointerCapture(d.id)) grip.releasePointerCapture(d.id); } catch (_) { /* released already */ }
    if (commit && Math.round(d.h) !== Math.round(d.startH)) acSetComposerHeight(d.h); // saved once, when the drag ends
    else acApplyComposerHeight(); // cancelled (or not moved): back to the chosen height
  };
  grip.addEventListener('pointerup', (e) => { if (aiChat.gripDrag && e.pointerId === aiChat.gripDrag.id) end(true); });
  grip.addEventListener('pointercancel', () => end(false));
  grip.addEventListener('lostpointercapture', () => end(true));
  grip.addEventListener('dblclick', () => {
    settings.aiComposerH = 0;
    acApplyComposerHeight();
    scheduleSessionSave();
  });
  grip.addEventListener('keydown', (e) => {
    if (aiChat.gripDrag) return;
    const cur = ta.getBoundingClientRect().height;
    const step = e.shiftKey ? 64 : 16;
    let h = null;
    if (e.key === 'ArrowUp') h = cur + step;
    else if (e.key === 'ArrowDown') h = cur - step;
    else if (e.key === 'Home') h = AI_COMPOSER_MIN;
    else if (e.key === 'End') h = AI_COMPOSER_MAX;
    if (h === null) return;
    e.preventDefault();
    acSetComposerHeight(h);
  });
  // Window size, the context list growing, History closing: the box is refitted (never saved).
  let queued = false;
  const later = () => {
    if (queued) return;
    queued = true;
    requestAnimationFrame(() => { queued = false; acApplyComposerHeight(); });
  };
  window.addEventListener('resize', later);
  if (typeof ResizeObserver === 'function') new ResizeObserver(later).observe(acEl('ai-log'));
}

/* ---------- announcing ---------- */

function acAnnounce(text) {
  const live = acEl('ai-live');
  live.textContent = '';
  // A fresh node each time, so the same words are announced again.
  setTimeout(() => {
    live.textContent = text;
  }, 30);
}

/* ---------- the transcript ---------- */

const AC_ERROR_TEXT = {
  interrupted: 'The reply stopped before it finished.',
  reply_too_long: 'The reply was too long and was cut off.',
};

const AC_PROVIDER_NAMES = { openai: 'OpenAI', anthropic: 'Anthropic', gemini: 'Google Gemini' };
const AC_MODEL_ID = /^(?!\/)(?!.*(^|\/)\.\.?(\/|$))[A-Za-z0-9\-_.:/@+]{1,200}$/;

/** v2.3.0: the provider and model a refused reply named, if valid as a whole (else null). */
function acRefusedPair(m) {
  const r = m && m.refused;
  if (!r || typeof r !== 'object' || m.role !== 'assistant' || m.state !== 'error') return null;
  if (!Object.prototype.hasOwnProperty.call(AC_PROVIDER_NAMES, r.provider) || typeof r.model !== 'string' || !AC_MODEL_ID.test(r.model)) return null;
  return { provider: r.provider, model: r.model };
}

function acStateNote(m) {
  if (m.streaming) return '';
  if (m.state === 'cancelled') return 'Stopped.';
  if (m.state === 'incomplete') return m.errorMessage || AC_ERROR_TEXT[m.error] || 'Incomplete: the reply was interrupted.';
  if (m.state === 'error' && !m.errorMessage && acRefusedPair(m)) return 'Not sent: the price of ' + m.refused.model + ' (' + AC_PROVIDER_NAMES[m.refused.provider] + ") isn't known.";
  if (m.state === 'error') return m.errorMessage || 'The request failed' + (m.error ? ' (' + m.error + ').' : '.');
  if (m.finish === 'length') return 'The reply reached the length limit.';
  if (m.finish === 'content_filter') return 'The provider stopped the reply (content filter).';
  return '';
}

// v2.3.0 (003): compact icon buttons (constant markup; the name is the button's label and tooltip).
const AC_ICON_COPY = '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round"><rect x="5.5" y="5.5" width="8" height="8.5" rx="1.2"/><path d="M10.5 3.5V3a1 1 0 0 0-1-1H3a1 1 0 0 0-1 1v7a1 1 0 0 0 1 1h.5"/></svg>';
const AC_ICON_REGENERATE = '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><path d="M13.4 8A5.4 5.4 0 1 1 11.8 4.2"/><path d="M13.6 1.8v3h-3"/></svg>';

function acIconBtn(act, label, svg) {
  const b = document.createElement('button');
  b.type = 'button';
  b.className = 'ai-icon-btn';
  b.dataset.act = act;
  b.title = label;
  b.setAttribute('aria-label', label);
  b.innerHTML = svg;
  return b;
}

function acMessageEl(m, index, last) {
  const box = document.createElement('div');
  box.className = 'ai-msg ai-' + m.role + (m.streaming ? ' streaming' : '') + (m.state === 'error' ? ' failed' : '');
  box.dataset.id = m.id;
  // v2.3.0 (003/007): who is speaking is told to screen readers only (the layout shows it: your
  // messages on the right, replies full width); the model's name is no longer shown.
  const who = document.createElement('div');
  who.className = 'ai-who';
  who.textContent = m.role === 'user' ? 'You said:' : 'The assistant replied:';
  box.setAttribute('aria-label', m.role === 'user' ? 'Your message' : 'Assistant reply');
  box.setAttribute('role', 'article');
  box.appendChild(who);
  const body = document.createElement('div');
  body.className = 'ai-body';
  if (m.role === 'user') {
    body.classList.add('ai-plain');
    // v2.4.1: a message sent through a Keyword Alias shows what was typed; what was sent in its
    // place is one click (or Enter) away.
    const typed = typeof m.typedText === 'string' && m.typedText && m.typedText !== m.text ? m.typedText : '';
    body.textContent = typed || m.text;
  } else if (m.text) {
    body.appendChild(acReplyFrag(m));
  } else if (m.streaming) {
    body.innerHTML = '<span class="ai-typing">Thinking…</span>';
    // v2.3.0 Stage 2 (006): only when the provider's events showed a search began.
    if (awProgressText(m)) body.firstChild.textContent = awProgressText(m);
  }
  box.appendChild(body);
  if (m.role === 'user' && typeof m.typedText === 'string' && m.typedText && m.typedText !== m.text) {
    const det = document.createElement('details');
    det.className = 'ai-alias-sent';
    const sum = document.createElement('summary');
    sum.textContent = 'Sent with a Keyword Alias';
    det.appendChild(sum);
    det.appendChild(aeText('div', 'ai-alias-text', m.text));
    box.appendChild(det);
  }
  if (m.role === 'assistant' && m.streaming && m.text && awProgressText(m)) box.appendChild(aeText('div', 'ai-web-progress', awProgressText(m)));
  // Corrective 012: no visible list of attached sources under your message; they stay recorded
  // (m.sources) for the reply's [S1] citations, the preview, history and Regenerate.
  if (m.role === 'user' && m.editIntent) box.appendChild(aeText('div', 'ai-edit-tag', 'Edit request'));
  if (m.role === 'user' && m.webSearch) box.appendChild(aeText('div', 'ai-web-tag', awTagText(aiChat.conv && aiChat.conv.messages[index + 1], m)));
  if (m.role === 'assistant' && m.webSearch && !m.streaming) box.appendChild(awSourcesEl(m));
  const note = acStateNote(m);
  if (note) {
    const n = document.createElement('div');
    n.className = 'ai-note' + (m.state === 'error' ? ' error' : '');
    n.setAttribute('role', m.state === 'error' ? 'alert' : 'note');
    n.textContent = note;
    // v2.3.0 (001): a refusal for an unpriced model leads straight to the rates of the exact
    // provider and model refused. A record without a valid pair (older ones) offers nothing,
    // so it can never open another model's rates.
    const rf = acRefusedPair(m);
    if (rf) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'ai-note-act';
      b.dataset.act = 'rates';
      b.textContent = 'Enter prices';
      b.title = 'Prices for ' + rf.model + ' (' + AC_PROVIDER_NAMES[rf.provider] + ')';
      b.setAttribute('aria-label', 'Enter prices for ' + rf.model + ' (' + AC_PROVIDER_NAMES[rf.provider] + ') in Settings');
      n.appendChild(document.createTextNode(' '));
      n.appendChild(b);
    }
    box.appendChild(n);
  }
  if (m.role === 'assistant' && !m.streaming) {
    const acts = document.createElement('div');
    acts.className = 'ai-actions';
    if (m.text) acts.appendChild(acIconBtn('copy', 'Copy this reply', AC_ICON_COPY));
    if (last && !aiChat.req) acts.appendChild(acIconBtn('regenerate', 'Regenerate: write this reply again', AC_ICON_REGENERATE));
    if (acts.childNodes.length) box.appendChild(acts);
    const cost = awCostEl(m);
    if (cost) box.appendChild(cost);
    if (m.edits) box.appendChild(aeCardsEl(m));
  }
  box.dataset.index = String(index);
  return box;
}

/** A reply as rendered: Vault [S1] buttons, or for a web search reply [W1] links to its pages. */
function acReplyFrag(m) {
  if (m.webSearch) return awLinkCitations(acRender(m.streaming ? m.text : awMarkText(m.text, m.webMarks, m.web)), m.web);
  return acLinkCitations(acRender(acReplyShown(m)), m.sources);
}

/** v2.4.2 (NMD-241-10): the reply as shown. A block the backend accepted as a proposal is shown by
 *  its panel below the reply, so exactly that block (its fence lines, as the backend found them in
 *  this finished reply) is left out here; the stored reply keeps it (history, copy, export). Any
 *  doubt (a reply still streaming, a web search reply, whose marks point into the whole text, a
 *  refused block, a record without the block's place, lines that do not match) shows the reply
 *  whole, as before. */
function acReplyShown(m) {
  const t = m.text;
  if (m.streaming || !m.edits || !Array.isArray(m.edits.items) || typeof t !== 'string') return t;
  try {
    const lines = t.split('\n');
    const drop = new Set();
    for (const p of m.edits.items) {
      const b = p.block;
      if (!b) continue;
      const head = (lines[b.start] || '').replace(/\r$/, '');
      const ticks = (/^ {0,3}(`{3,})/.exec(head) || [])[1] || '';
      const close = (lines[b.end] || '').replace(/\r$/, '');
      const closes = ticks && new RegExp('^ {0,3}`{' + ticks.length + ',}\\s*$').test(close);
      if (b.lines !== lines.length || head !== b.head || !/^ {0,3}`{3,}nmd-/.test(head) || !closes || !(b.end > b.start)) return t;
      for (let k = b.start; k <= b.end; k++) {
        if (drop.has(k)) return t;
        drop.add(k);
      }
    }
    if (!drop.size) return t;
    return lines.filter((_, k) => !drop.has(k)).join('\n');
  } catch (e) {
    return t;
  }
}

function acNearBottom(log) {
  return log.scrollHeight - log.scrollTop - log.clientHeight < 32;
}

function acRenderAll() {
  if (!aiPanelVisible()) return;
  const log = acEl('ai-log');
  const stick = acNearBottom(log);
  const keepTop = log.scrollTop;
  const msgs = aiChat.conv.messages;
  const lastAssistant = msgs.map((m) => (m.local ? '' : m.role)).lastIndexOf('assistant');
  log.replaceChildren(...msgs.map((m, i) => acMessageEl(m, i, i === lastAssistant)));
  // v2.3.0 refinement A (REF-08): an empty conversation shows no introduction; the Context chip's
  // tooltip and Help say what is sent.
  if (aiChat.notice) {
    const n = document.createElement('div');
    n.className = 'ai-note';
    n.textContent = aiChat.notice;
    log.appendChild(n);
  }
  log.scrollTop = stick ? log.scrollHeight : keepTop;
  acSyncHeader();
  acSyncComposer();
}

/** Re-renders only the reply being written (batched). */
function acScheduleStreamRender() {
  if (aiChat.renderTimer) return;
  aiChat.renderTimer = setTimeout(() => {
    aiChat.renderTimer = 0;
    requestAnimationFrame(acRenderStream);
  }, AI_RENDER_MS);
}

function acRenderStream() {
  const r = aiChat.req;
  if (!r || !aiPanelVisible()) return;
  const log = acEl('ai-log');
  const box = log.querySelector('.ai-msg[data-id="' + r.msg.id + '"] .ai-body');
  if (!box) return acRenderAll();
  const stick = acNearBottom(log);
  box.replaceChildren(acReplyFrag(r.msg));
  // v2.3.0 Stage 2 (006): keep the search progress line once reply text has started (only the body is redrawn here).
  const pt = r.msg.text ? awProgressText(r.msg) : '';
  let pr = box.parentElement.querySelector(':scope > .ai-web-progress');
  if (pt && !pr) box.after(aeText('div', 'ai-web-progress', pt));
  else if (pt) pr.textContent = pt;
  else if (pr) pr.remove();
  if (stick) log.scrollTop = log.scrollHeight; // a reader who scrolled up keeps their place
}

function acSyncHeader() {
  const c = aiChat.conv;
  acEl('ai-title').textContent = (c && c.title) || 'AI Assistant';
  acEl('ai-unsaved').hidden = acHistoryOn() || !c || !c.messages.length;
}

function acSyncComposer() {
  const busy = !!aiChat.req;
  acEl('ai-send').hidden = busy;
  acEl('ai-stop').hidden = !busy;
  acEl('ai-panel').setAttribute('aria-busy', busy ? 'true' : 'false');
}

/* ---------- saving ---------- */

function acForStore(conv) {
  return {
    id: conv.id,
    title: conv.title || '',
    created: conv.created,
    updated: conv.updated,
    provider: conv.provider || '',
    model: conv.model || '',
    messages: conv.messages
      .filter((m) => !m.local && !m.pending && !(m.streaming && !m.text))
      .map((m) => {
        const out = { id: m.id, role: m.role, text: m.text, at: m.at, state: m.streaming ? 'incomplete' : m.state };
        if (m.streaming) out.error = 'interrupted';
        else if (m.error) out.error = m.error;
        if (m.model) out.model = m.model;
        if (m.finish) out.finish = m.finish;
        const rf = acRefusedPair(m);
        if (rf) out.refused = { reason: 'price', provider: rf.provider, model: rf.model };
        // Which sources were attached (names and references only: never their text).
        if (m.sources && m.sources.length) out.sources = m.sources.map(({ text, ...meta }) => meta);
        // Stage 5: a web search message or reply, and the pages it cites (number, address, title, host).
        if (m.webSearch) out.webSearch = true;
        if (m.webSearch && m.web && m.web.length) out.web = m.web.map((s) => ({ n: s.n, url: s.url, title: s.title, host: s.host }));
        // v2.3.0 Stage 2: what the search came to, so a reopened conversation says the same.
        if (m.webSearch && m.role === 'assistant' && !m.streaming && AW_OUTCOMES.includes(awOutcome(m))) out.webOutcome = awOutcome(m);
        if (m.webSearch && m.role === 'assistant' && awStarted(m) > 0) out.webSearches = Math.min(99, awStarted(m));
        // v2.3.0 Stage C (REF-20): what the message could be derived from (checked by the backend
        // whenever it is used), and how many earlier messages went with a web search.
        if (m.prov && typeof m.prov === 'object') out.prov = m.prov;
        if (m.webSearch && m.role === 'user' && Number.isInteger(m.webHistory)) out.webHistory = Math.min(99, m.webHistory);
        // v2.4.1: a message sent through a Keyword Alias keeps what was typed beside what was sent.
        if (m.role === 'user' && typeof m.typedText === 'string' && m.typedText && m.typedText !== m.text) out.typedText = m.typedText;
        return out;
      }),
  };
}

/** Saves the conversation (in order, one write at a time). Nothing is written with history off. */
function acSave() {
  const conv = aiChat.conv;
  if (!conv || !conv.messages.some((m) => m.role === 'user' && !m.local && !m.pending)) return aiChat.saveChain;
  if (!acHistoryOn()) {
    acSyncHeader();
    return aiChat.saveChain;
  }
  const snapshot = acForStore(conv);
  aiChat.saveChain = aiChat.saveChain.then(async () => {
    try {
      const r = await invoke('cmd_ai_history_put', { conversation: snapshot });
      if (r && r.title && aiChat.conv && aiChat.conv.id === snapshot.id) {
        aiChat.conv.title = r.title;
        acSyncHeader();
      }
    } catch (e) {
      acAnnounce('The conversation could not be saved.');
      const n = acEl('ai-status');
      n.textContent = typeof e === 'string' ? e : 'The conversation could not be saved.';
      n.hidden = false;
    }
  });
  return aiChat.saveChain;
}

/* ---------- sending, streaming, stopping ---------- */

/** The turns a request replays: never a message that was not sent (local), nor one still waiting
 *  for admission other than `own`, the message this request carries (Codex re-review 4). */
function acTurnsUpTo(end, own) {
  return aiChat.conv.messages
    .slice(0, end)
    .filter((m) => m.text && m.text.trim() && !m.streaming && !m.local && (!m.pending || m === own))
    .map((m) => ({ role: m.role, text: m.text, web: m.role === 'assistant' && !!m.webSearch, prov: m.prov && typeof m.prov === 'object' ? m.prov : undefined }));
}

let acSending = false;
async function aiSend() {
  if (!aiChat.on || aiChat.req || acSending) return;
  const input = acEl('ai-input');
  if (!input.value.trim()) return;
  acSending = true;
  // v2.3.0 Stage C: a web search message carries the context too (None, Current document or
  // selected text only); whether it is one is decided now and must still hold after the check.
  const web = awEffective();
  let ctx;
  try {
    ctx = await acCtxForSend(); // exactly what the preview shows, or null when it changed
  } finally {
    acSending = false;
  }
  if (aiChat.req || !aiChat.on) return;
  // Held either way; a change of Web availability is the explanation shown first (v2.3.0).
  if (awEffective() !== web) {
    awSyncToggle();
    const s = acEl('ai-status');
    s.textContent = 'Web search availability changed. Check the Web button, then press Send again.';
    s.hidden = false;
    acAnnounce(s.textContent);
    return;
  }
  if (ctx === null) return;
  const raw = input.value;
  if (!raw.trim()) return;
  // v2.4.0: the context was resolved for this exact text (with Automatic, from it).
  // v2.4.1: for the text as typed, under the same Keyword Aliases; what is sent is the message as
  // expanded (ctx.text), once, here.
  const aliasesNow = typeof akKey === 'function' ? akKey(aiChat.config && aiChat.config.aliases) : '';
  if (ctx.raw !== raw || (ctx.aliasKey || '') !== aliasesNow) {
    const s = acEl('ai-status');
    s.textContent = 'The message changed while its context was checked. Press Send again.';
    s.hidden = false;
    acAnnounce(s.textContent);
    return;
  }
  const text = ctx.text;
  const typed = typeof ctx.typed === 'string' ? ctx.typed : null;
  input.value = '';
  const conv = aiChat.conv;
  const webOn = awTake() && web;
  const intent = aeTakeIntent() && !webOn; // never both: Web is paused while Edit is on
  // Codex re-review 4: a refused message shown as not sent goes now (its text was given back to
  // the composer); the new one waits outside history (pending) until the backend admits it.
  acDropLocal(conv);
  const um = { id: acId(), role: 'user', text, at: Date.now(), state: 'complete', editIntent: intent || undefined, webSearch: webOn || undefined, pending: true };
  if (typed !== null && typed !== text) um.typedText = typed; // v2.4.1: what was typed, shown with it
  conv.messages.push(um);
  acCtx.last = { convId: conv.id, msgId: um.id, items: ctx.items, scope: ctx.scope, prep: ctx.prep || '', comp: ctx.comp || null, removed: ctx.removed || [] };
  // Codex re-review 4: the draft (its choice, attachments and removals) lasts until the backend
  // admits the message. Admitted: its grants end, unless a newer draft has begun. Refused: the
  // refusal is shown as before, the draft is kept, and the text comes back to the composer when
  // nothing newer was typed there meanwhile (and the same conversation is on screen).
  acStart(ctx.items, intent, webOn, ctx.scope, ctx.prep, ctx.draft, {
    // Whenever it expanded (even to the same text), so the backend checks it as prepared.
    typed,
    aliasRev: typed === null ? null : ctx.aliasRev,
    onAdmit: () => {
      if (typeof acCtxAdmitted === 'function' && acCtx.draft && acCtx.draft.id === ctx.draft) acCtxAdmitted();
    },
    onRefuse: () => {
      if (aiChat.conv !== conv) return;
      if (!input.value) input.value = raw; // v2.4.1: as typed, never the expansion
      // v2.4.1: refused after expanding (the aliases may have changed): the next Send is checked
      // against the settings as they are now.
      if (typed !== null && typeof aiKeyRefresh === 'function') aiKeyRefresh();
      if (intent && typeof aeState !== 'undefined' && aeWriteOn()) {
        aeState.intent = true;
        aeSyncToggle();
      }
      if (typeof acCtxRender === 'function') acCtxRender();
    },
  });
}

/** Removes the messages shown as not sent (never saved, never replayed). */
function acDropLocal(conv) {
  for (let k = conv.messages.length - 1; k >= 0; k--) if (conv.messages[k].local) conv.messages.splice(k, 1);
}

/** A request that was never admitted: its message and reply stay on screen as not sent, outside
 *  saved and replayed history (Codex re-review 4). */
function acNotAdmitted(r) {
  if (r.admitted) return;
  for (const m of [r.msg, r.userMsg]) {
    if (m && (m === r.msg || m.pending)) {
      delete m.pending;
      m.local = true;
    }
  }
}

/** Starts a reply to everything before it, with the context attached to the last message.
 *  opts (Codex re-review 4): onAdmit / onRefuse run once, when the backend admits the request
 *  (its start event or its id, whichever comes first) or refuses it; regenAt: Regenerate of the
 *  reply at that index, which stays in the conversation until the replacement is admitted (a
 *  refusal then leaves the conversation exactly as it was, with the reason in the status line). */
function acStart(context, intent, web, scope, prep, draft, opts) {
  const o = opts || {};
  const conv = aiChat.conv;
  const regen = Number.isInteger(o.regenAt) ? o.regenAt : -1;
  const msg = { id: acId(), role: 'assistant', text: '', at: Date.now(), state: 'incomplete', streaming: true, model: acModel(), webSearch: web || undefined, pending: regen < 0 || undefined };
  const upTo = regen >= 0 ? regen : conv.messages.length;
  const userMsg = conv.messages[upTo - 1];
  const turns = acTurnsUpTo(upTo, userMsg);
  if (regen < 0) conv.messages.push(msg);
  aiChat.notice = '';
  acEl('ai-status').hidden = true;
  const token = ++aiChat.seq;
  const r = { token, requestId: null, convId: conv.id, msg, userMsg, lastSave: Date.now(), admitted: false, regen: regen >= 0, onRefuse: o.onRefuse };
  r.admit = () => {
    if (r.admitted) return;
    r.admitted = true;
    delete msg.pending;
    if (userMsg) delete userMsg.pending;
    if (regen >= 0 && aiChat.conv === conv && !conv.messages.includes(msg)) {
      conv.messages.splice(regen);
      conv.messages.push(msg);
    }
    conv.updated = Date.now();
    conv.provider = (aiChat.config && aiChat.config.provider) || '';
    conv.model = msg.model;
    acRenderAll();
    if (aiChat.conv === conv) acSave();
    if (o.onAdmit) o.onAdmit();
  };
  aiChat.req = r;
  acRenderAll();
  acAnnounce('The assistant is replying.');
  const channel = new window.__TAURI__.core.Channel();
  channel.onmessage = (ev) => acOnEvent(token, ev);
  // Stage 4: with write access on, each attached tab carries its whole text as it is now.
  // Stage 4: with write access on, each attached tab carries its whole text (never with web search).
  const items = web ? context : aeAttachFull(context);
  const sc = scope && typeof scope === 'object' ? scope : { mode: 'none', doc: '' };
  invoke('cmd_ai_chat_start', { conversationId: conv.id, turns, context: items && items.length ? items : null, editIntent: !!intent && !web, webSearch: !!web, scope: sc, prepared: prep || null, draft: draft || null, typed: o.typed || null, aliasRev: Number.isInteger(o.aliasRev) ? o.aliasRev : null, onEvent: channel }).then(
    (id) => {
      if (aiChat.req && aiChat.req.token === token) {
        aiChat.req.requestId = id;
        r.admit();
      } else invoke('cmd_ai_chat_cancel', { requestId: id }).catch(() => {}); // stopped before it began
    },
    (e) => {
      // Refused: the message and its reply were never admitted, so they never enter history
      // (shown as not sent, then gone with the next Send); a Regenerate replaced nothing.
      if (regen < 0) acNotAdmitted(r);
      if (!aiChat.req || aiChat.req.token !== token) return;
      // v2.3.0: a refusal for an unknown price names the exact provider and model refused.
      const obj = e && typeof e === 'object' ? e : null;
      const message = typeof e === 'string' ? e : obj && typeof obj.message === 'string' ? obj.message : 'The request could not be started.';
      if (regen >= 0) {
        // Regenerate refused: nothing was replaced. The earlier reply stays; the reason is shown.
        aiChat.req = null;
        acRenderAll();
        if (aiChat.conv === conv) {
          const s = acEl('ai-status');
          s.textContent = message;
          s.hidden = false;
        }
        acAnnounce(message);
      } else acFinish({ status: 'error', error: { code: obj && obj.refused ? 'price' : 'start', message, refused: obj ? obj.refused : undefined } });
      if (o.onRefuse) o.onRefuse(message);
    }
  );
}

function acOnEvent(token, ev) {
  // A reply stopped here ends at once; its request's final event still says what it cost.
  const st = aiChat.stopped;
  if (st && st.token === token && ev && typeof ev === 'object' && ev.type === 'done') {
    aiChat.stopped = null;
    if (ev.cost && typeof ev.cost === 'object') {
      st.msg.cost = ev.cost;
      if (ev.usage && typeof ev.usage === 'object') st.msg.usage = ev.usage;
    }
    // v2.3.0 Stage 2: a stopped web search reply takes what the provider's events showed.
    if (st.msg.webSearch) awTakeFinish(st.msg, { webOutcome: ev.webOutcome, citations: ev.citations, status: 'cancelled' });
    acRenderAll();
    if (aiChat.conv && aiChat.conv.messages.includes(st.msg)) acSave();
    if (typeof aiUsageLoad === 'function') aiUsageLoad();
    return;
  }
  const r = aiChat.req;
  if (!r || r.token !== token || !ev || typeof ev !== 'object') return; // a late event: dropped
  if (r.requestId !== null && ev.requestId !== r.requestId) return;
  if (ev.type === 'start') {
    if (r.requestId === null) r.requestId = ev.requestId;
    if (r.admit) r.admit(); // the backend sends this only once the request is admitted
    if (typeof aiUsageLoad === 'function') aiUsageLoad(); // v2.3.0 Stage B: the reply in flight shows in the usage figures
    if (ev.model) r.msg.model = ev.model;
    // REF-20: what this message could be derived from, as the backend assembled it. The reply's
    // binding comes with 'done', for its exact final text (corrective A1).
    if (ev.prov && typeof ev.prov === 'object' && r.userMsg && r.userMsg.role === 'user') r.userMsg.prov = ev.prov.user;
    if (ev.webSearch && r.userMsg && r.userMsg.role === 'user' && Number.isInteger(ev.webHistory)) r.userMsg.webHistory = ev.webHistory;
    const sources = acCtxSourcesFrom(ev.sources);
    if (sources.length) {
      r.msg.sources = sources;
      if (r.userMsg && r.userMsg.role === 'user') r.userMsg.sources = sources;
      acRenderAll();
    }
    if (Array.isArray(ev.skipped) && ev.skipped.length)
      aiChat.notice = ev.skipped.length + ' source' + (ev.skipped.length === 1 ? ' was' : 's were') + ' left out: ' + ev.skipped.map((k) => k.name + ' (' + k.reason + ')').join('; ');
    if (ev.omittedTurns > 0) aiChat.notice = ev.omittedTurns + ' earlier message' + (ev.omittedTurns === 1 ? ' was' : 's were') + " left out because the conversation is longer than the model's limit.";
  } else if (ev.type === 'search' && Number.isInteger(ev.started) && ev.started > 0) {
    // v2.3.0 Stage 2 (006): the provider's events showed a search began.
    if (r.msg.webSearch) {
      r.msg.webStarted = Math.min(99, ev.started);
      acRenderAll();
      acAnnounce('Searching the web.');
    }
  } else if (ev.type === 'delta' && typeof ev.text === 'string') {
    r.msg.text += ev.text;
    acScheduleStreamRender();
    if (Date.now() - r.lastSave > AI_PARTIAL_SAVE_MS) {
      r.lastSave = Date.now();
      acSave();
    }
  } else if (ev.type === 'done') {
    acFinish(ev);
  }
}

/** Ends the current reply with the given outcome (from the Rust side, or a local stop). */
function acFinish(ev) {
  const r = aiChat.req;
  if (!r) return;
  aiChat.req = null;
  clearTimeout(aiChat.renderTimer);
  aiChat.renderTimer = 0;
  const m = r.msg;
  m.streaming = false;
  m.state = ['complete', 'incomplete', 'cancelled', 'error'].includes(ev.status) ? ev.status : 'incomplete';
  m.finish = ev.finish || undefined;
  m.error = ev.error && ev.error.code ? String(ev.error.code) : undefined;
  m.errorMessage = ev.error && ev.error.message ? String(ev.error.message) : undefined;
  m.refused = m.state === 'error' && ev.error ? acRefusedPair({ state: 'error', role: 'assistant', refused: ev.error.refused }) || undefined : undefined;
  m.at = Date.now();
  if (m.state === 'error' && !m.text) m.text = '';
  // A1: only a complete reply carries a binding, issued by the backend for the text it streamed.
  m.prov = m.state === 'complete' && ev.prov && typeof ev.prov === 'object' && ev.prov.reply && typeof ev.prov.reply === 'object' ? ev.prov.reply : undefined;
  const conv = aiChat.conv && aiChat.conv.id === r.convId ? aiChat.conv : null;
  if (conv) conv.updated = Date.now();
  awTakeFinish(m, ev);
  const edits = conv ? aeTakeFinish(m, ev) : null;
  acRenderAll();
  if (edits) aeAutoApply(m);
  if (conv) acSave();
  const note = m.state === 'complete' ? 'Reply finished.' : acStateNote(m);
  acAnnounce(note || 'Reply finished.');
  if (typeof aiUsageLoad === 'function') aiUsageLoad(); // the usage figures in Settings (local only)
}

/** Stops the reply being written; the partial text is kept (tagged Stopped). */
function aiStop() {
  const r = aiChat.req;
  if (!r) return;
  if (r.requestId !== null) invoke('cmd_ai_chat_cancel', { requestId: r.requestId }).catch(() => {});
  aiChat.stopped = { token: r.token, msg: r.msg };
  // Stopped before the backend admitted it (Codex re-review 4): treated as not sent, like a refusal
  // (a start that is admitted after this is cancelled at once and its events dropped).
  const early = !r.admitted && !r.regen;
  if (early) acNotAdmitted(r);
  acFinish({ status: 'cancelled' });
  if (early && r.onRefuse) r.onRefuse('Stopped before it was sent.');
}

/** Fix of the Web Regenerate freshness gap: Regenerate of a web search message with an attachment
 *  is held (the reply stays) with this explanation whenever the attachment can't be shown to be
 *  the document or selection it was asked about, exactly as it is now. */
const AC_REGEN_STALE = 'The context changed since this message was sent (or can\u2019t be checked any more). Nothing was sent. Review the context, then send the message again.';

const AC_REGEN_WEBMEM = 'A memory excerpt went with this message\u2019s web search, allowed for that message only. Nothing was sent. To use it again, send the message again and allow it.';

function acRegenHold(conv, msg) {
  if (aiChat.conv !== conv) return;
  const s = acEl('ai-status');
  s.textContent = msg || AC_REGEN_STALE;
  s.hidden = false;
  acAnnounce(msg || AC_REGEN_STALE);
}

/** Whether the original message's scope would attach exactly `last` now (same scope: mode, tab;
 *  same bounded items: document text or selected text, and where the selection is), read with the
 *  same capture as Send. v2.4.0: the scope is the one it was sent under, whatever the picker shows
 *  now (its grant ended with that message), except that No context chosen since holds it. */
function acRegenFresh(last) {
  if (typeof acCtxItemsForScope !== 'function') return false;
  if (acCtx.manual && acCtx.mode === 'none') return false;
  const cur = acCtxItemsForScope(last);
  if (cur.blocked || !cur.items.length) return false;
  return acCtxKey(cur.scope) === acCtxKey(last.scope) && acCtxKey(cur.items) === acCtxKey(last.items);
}

function acRegenerate() {
  if (aiChat.req || aiChat.regenBusy) return;
  const msgs = aiChat.conv.messages;
  const i = msgs.map((m) => (m.local ? '' : m.role)).lastIndexOf('assistant');
  if (i < 0) return;
  const u0 = msgs.slice(0, i).reverse().find((m) => m.role === 'user' && !m.local);
  if (!u0) {
    msgs.splice(i);
    return acRenderAll();
  }
  if (u0.webSearch) {
    // A web search message is asked again only while web search is still available. When it is
    // not, the reply and the conversation stay exactly as they are and nothing is sent (never as
    // ordinary chat, never without its attachment).
    if (!awAllowed() || !awSupported()) {
      const s = acEl('ai-status');
      s.textContent = 'This message used web search, which is not available now: ' + (awAllowed() ? awReason() : 'it is off in Settings.');
      s.hidden = false;
      acAnnounce(s.textContent);
      return;
    }
  }
  return acRegenerateWith(i, u0, !!u0.webSearch);
}

/**
 * Regenerate (v2.4.0: with web search or without). The reply at `i` stays until every check has
 * passed:
 * - asked with no attachment (none recorded in this session, no sources saved with it): asked again
 *   with none;
 * - asked with one: only in this session (from history the attachment can't be checked), only
 *   while the original scope attaches exactly that now, prepared again by the backend (a fresh
 *   authorization: reading a source again is never implied) to the same composition, and still
 *   the same after that preparation. Otherwise held, with nothing sent: never the new selection,
 *   never the whole document, never without it.
 */
async function acRegenerateWith(i, u, web) {
  const conv = aiChat.conv;
  const msgs = conv.messages;
  const mine = acCtx.last && acCtx.last.convId === conv.id && acCtx.last.msgId === u.id ? acCtx.last : null;
  const attached = mine ? mine.items.length > 0 : Array.isArray(u.sources) && u.sources.length > 0;
  const intent = !web && !!(u.editIntent && aeWriteOn());
  if (!attached) return acStart([], intent, web, { mode: 'none', doc: '' }, '', '', { regenAt: i });
  // v2.4.0 Stage 4B (WEB-02): a memory excerpt went with this message's web search on the consent
  // given for it; Regenerate can't reuse that consent, so it waits and the reply stays.
  if (mine && mine.scope && mine.scope.webMemory) return acRegenHold(conv, AC_REGEN_WEBMEM);
  if (!mine || !acRegenFresh(mine)) return acRegenHold(conv);
  const { items, scope } = mine;
  const draft = 'r' + Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
  let comp = null;
  aiChat.regenBusy = true;
  try {
    comp = await invoke('cmd_ai_context_prepare', { items: acCtxPrepItems(items, scope), scope, conversationId: conv.id, draft });
  } catch (_) {
    comp = null;
  } finally {
    aiChat.regenBusy = false;
  }
  if (aiChat.req || aiChat.conv !== conv || msgs[i] === undefined || msgs[i].role !== 'assistant') return;
  // Rechecked after the preparation: the document, the selection, the tab and the mode may have
  // changed while it ran; the backend's handle must reproduce what was sent.
  if (!comp || !comp.prep || acCtxCompKey(comp) !== acCtxCompKey(mine.comp) || !acRegenFresh(mine) || (web && (!awAllowed() || !awSupported()))) return acRegenHold(conv);
  mine.prep = comp.prep;
  acStart(items, intent, web, scope, comp.prep, draft, { regenAt: i });
}

async function acCopy(id) {
  const m = aiChat.conv.messages.find((x) => x.id === id);
  if (!m) return;
  try {
    await clipboard.writeText(m.text);
    acAnnounce('Copied.');
  } catch (_) {
    acAnnounce('Could not copy.');
  }
}

/** Starts a new, empty conversation (stopping any reply). */
function aiNewConversation() {
  aiStop();
  aeForget(aiChat.conv);
  // v2.4.2 (NMD-241-09): the message box is emptied first, so nothing is worked out from the
  // abandoned text; the draft's context state is then reset (acCtxAbandonDraft).
  acEl('ai-input').value = '';
  aiChat.conv = acNewConversation();
  if (typeof acCtxConvChanged === 'function') acCtxConvChanged();
  aiChat.notice = '';
  acEl('ai-status').hidden = true;
  acShowHistory(false);
  acRenderAll();
  acEl('ai-input').focus();
}

/* ---------- history ---------- */

function acShowHistory(open) {
  aiChat.histOpen = open;
  acEl('ai-hist').classList.toggle('hidden', !open);
  acEl('ai-log').classList.toggle('hidden', open);
  acEl('ai-composer').classList.toggle('hidden', open);
  acEl('ai-ctx').classList.toggle('hidden', open);
  const b = acEl('ai-history-btn');
  b.setAttribute('aria-pressed', open ? 'true' : 'false');
  if (open) {
    acLoadHistory();
    acEl('ai-hist-search').focus();
  }
}

async function acLoadHistory() {
  const list = acEl('ai-hist-list');
  const status = acEl('ai-hist-status');
  let r;
  try {
    r = await invoke('cmd_ai_history_list', { query: aiChat.histQuery });
  } catch (e) {
    status.textContent = typeof e === 'string' ? e : 'History could not be read.';
    list.replaceChildren();
    return;
  }
  acEl('ai-hist-search').disabled = !r.enabled || !!r.problem;
  if (!r.enabled) {
    status.textContent =
      'History is off (Settings > AI Assistant), so conversations are not saved.' +
      (r.hiddenCount ? ' ' + r.hiddenCount + ' conversation' + (r.hiddenCount === 1 ? ' saved earlier is' : 's saved earlier are') + ' hidden until you clear history.' : '');
  } else if (r.problem) {
    status.textContent = r.problem;
  } else if (!r.conversations.length) {
    status.textContent = aiChat.histQuery ? 'No conversations match.' : 'No saved conversations.';
  } else {
    status.textContent = r.conversations.length + ' conversation' + (r.conversations.length === 1 ? '' : 's') + '.';
  }
  acEl('ai-hist-clear').hidden = !(r.conversations.length || r.hiddenCount || r.problem || aiChat.histQuery);
  list.replaceChildren(
    ...r.conversations.map((c) => {
      const li = document.createElement('li');
      li.className = 'ai-hist-item' + (aiChat.conv && aiChat.conv.id === c.id ? ' current' : '');
      li.dataset.id = c.id;
      const open = document.createElement('button');
      open.type = 'button';
      open.className = 'ai-hist-open';
      open.dataset.act = 'open';
      const t = document.createElement('span');
      t.className = 'ai-hist-title';
      t.textContent = c.title || 'Untitled';
      const meta = document.createElement('span');
      meta.className = 'ai-hist-meta';
      meta.textContent = new Date(c.updated).toLocaleString() + ' · ' + c.messageCount + ' message' + (c.messageCount === 1 ? '' : 's');
      open.append(t, meta);
      li.appendChild(open);
      for (const [act, label, aria] of [
        ['rename', 'Rename', 'Rename'],
        ['export', 'Export', 'Export as Markdown'],
        ['delete', 'Delete', 'Delete'],
      ]) {
        const b = document.createElement('button');
        b.type = 'button';
        b.className = 'ai-hist-act';
        b.dataset.act = act;
        b.textContent = label;
        b.setAttribute('aria-label', aria + ': ' + (c.title || 'Untitled'));
        li.appendChild(b);
      }
      return li;
    })
  );
}

async function acOpenConversation(id) {
  let c;
  try {
    c = await invoke('cmd_ai_history_get', { id });
  } catch (e) {
    acEl('ai-hist-status').textContent = typeof e === 'string' ? e : 'The conversation could not be opened.';
    return;
  }
  if (!c) return acLoadHistory();
  aiStop();
  aeForget(aiChat.conv);
  aiChat.conv = c;
  if (typeof acCtxConvChanged === 'function') acCtxConvChanged();
  aiChat.notice = '';
  acShowHistory(false);
  acRenderAll();
  acEl('ai-log').scrollTop = acEl('ai-log').scrollHeight;
  acEl('ai-input').focus();
}

function acRename(li) {
  const id = li.dataset.id;
  const title = li.querySelector('.ai-hist-title');
  const input = document.createElement('input');
  input.type = 'text';
  input.className = 'ai-hist-rename';
  input.value = title.textContent;
  input.maxLength = 120;
  input.setAttribute('aria-label', 'New name');
  li.querySelector('.ai-hist-open').replaceWith(input);
  input.focus();
  input.select();
  let done = false;
  const finish = async (save) => {
    if (done) return;
    done = true;
    if (save && input.value.trim()) {
      try {
        const t = await invoke('cmd_ai_history_rename', { id, title: input.value });
        if (aiChat.conv && aiChat.conv.id === id) aiChat.conv.title = t;
        acSyncHeader();
      } catch (e) {
        acEl('ai-hist-status').textContent = typeof e === 'string' ? e : 'The conversation could not be renamed.';
      }
    }
    await acLoadHistory();
    const again = acEl('ai-hist-list').querySelector('li[data-id="' + id + '"] [data-act="rename"]');
    if (again) again.focus();
  };
  input.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      finish(true);
    } else if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      finish(false);
    }
  });
  input.addEventListener('blur', () => finish(true));
}

async function acExport(id) {
  try {
    const path = await invoke('cmd_ai_history_export', { id });
    if (path) acEl('ai-hist-status').textContent = 'Exported to ' + path;
  } catch (e) {
    acEl('ai-hist-status').textContent = typeof e === 'string' ? e : 'The conversation could not be exported.';
  }
}

async function acDelete(li) {
  const id = li.dataset.id;
  const name = li.querySelector('.ai-hist-title') ? li.querySelector('.ai-hist-title').textContent : 'this conversation';
  if (!(await appAsk('Delete "' + name + '" from history? This cannot be undone.', { title: 'Delete Conversation', kind: 'warning' }))) return;
  if (aiChat.conv && aiChat.conv.id === id) {
    aiStop();
    aeForget(aiChat.conv);
    aiChat.conv = acNewConversation();
    acRenderAll();
  }
  try {
    await invoke('cmd_ai_history_delete', { id });
  } catch (e) {
    acEl('ai-hist-status').textContent = typeof e === 'string' ? e : 'The conversation could not be deleted.';
  }
  await acLoadHistory();
  acEl('ai-hist-search').focus();
}

async function acClearAll() {
  if (!(await appAsk('Delete all saved AI conversations from this PC? This cannot be undone.', { title: 'Clear History', kind: 'warning' }))) return;
  aiStop();
  aeForget(aiChat.conv);
  try {
    await invoke('cmd_ai_history_clear');
  } catch (e) {
    acEl('ai-hist-status').textContent = typeof e === 'string' ? e : 'History could not be cleared.';
    return;
  }
  aiChat.conv = acNewConversation();
  aiChat.histQuery = '';
  acEl('ai-hist-search').value = '';
  acRenderAll();
  await acLoadHistory();
  acAnnounce('History cleared.');
}

/* ---------- wiring and settings ---------- */

function acWire() {
  if (aiChat.wired) return;
  aiChat.wired = true;
  acWireSplitter();
  acWireComposerGrip();
  acEl('tb-ai').addEventListener('click', aiTogglePanel);
  acEl('ai-close').addEventListener('click', aiClosePanel);
  acEl('ai-new').addEventListener('click', aiNewConversation);
  acEl('ai-history-btn').addEventListener('click', () => acShowHistory(!aiChat.histOpen));
  acEl('ai-send').addEventListener('click', aiSend);
  acEl('ai-edit-intent').addEventListener('click', aeToggleIntent);
  acEl('ai-web-toggle').addEventListener('click', awToggle);
  acEl('ai-stop').addEventListener('click', () => {
    aiStop();
    acEl('ai-input').focus();
  });
  acEl('ai-input').addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      aiSend();
    }
  });
  acEl('ai-log').addEventListener('click', (e) => {
    const a = e.target.closest('a');
    if (a) {
      e.preventDefault();
      const href = a.getAttribute('href') || '';
      if (/^(https?:|mailto:)/i.test(href)) invoke('cmd_open_url', { url: href }).catch(() => {});
      return;
    }
    const b = e.target.closest('button[data-act]');
    if (!b) return;
    const box = b.closest('.ai-msg');
    if (b.dataset.act === 'cite') {
      const m = aiChat.conv.messages.find((x) => x.id === box.dataset.id);
      const src = m && m.sources ? m.sources.find((s) => s.label === b.dataset.label) : null;
      acOpenSource(src);
      return;
    }
    if (b.dataset.act.startsWith('ae-')) return aeAct(b, box);
    if (b.dataset.act === 'copy') acCopy(box.dataset.id);
    else if (b.dataset.act === 'regenerate') acRegenerate();
    else if (b.dataset.act === 'rates') {
      const m = aiChat.conv.messages.find((x) => x.id === box.dataset.id);
      const rf = m && acRefusedPair(m);
      if (rf) aiOpenRates(rf);
    }
  });
  acEl('ai-hist-search').addEventListener('input', () => {
    clearTimeout(aiChat.histTimer);
    aiChat.histTimer = setTimeout(() => {
      aiChat.histQuery = acEl('ai-hist-search').value;
      acLoadHistory();
    }, 200);
  });
  acEl('ai-hist-clear').addEventListener('click', acClearAll);
  acEl('ai-hist-list').addEventListener('click', (e) => {
    const b = e.target.closest('button[data-act]');
    if (!b) return;
    const li = b.closest('li');
    if (b.dataset.act === 'open') acOpenConversation(li.dataset.id);
    else if (b.dataset.act === 'rename') acRename(li);
    else if (b.dataset.act === 'export') acExport(li.dataset.id);
    else if (b.dataset.act === 'delete') acDelete(li);
  });
  acEl('ai-panel').addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && aiChat.histOpen) {
      e.preventDefault();
      acShowHistory(false);
      acEl('ai-history-btn').focus();
    }
  });
  // Closing or reloading the window stops every reply (the Rust side does too, on close).
  window.addEventListener('beforeunload', () => {
    if (aiChat.req) acSave();
    invoke('cmd_ai_chat_cancel_all').catch(() => {});
  });
}

/**
 * Called by Settings > AI Assistant whenever its settings are read or saved (null when they can't
 * be read). Turning the assistant off, or changing the provider, stops the reply being written.
 */
function aiChatSync(config, search) {
  const on = !!(config && config.enabled);
  const providerChanged = !!(aiChat.config && config && aiChat.config.provider !== config.provider);
  const historyChanged = !!(aiChat.config && config && aiChat.config.historyEnabled !== config.historyEnabled);
  aiChat.config = config || null;
  if ((!on || providerChanged) && aiChat.req) aiStop();
  aiChat.on = on;
  if (!aiChat.conv) aiChat.conv = acNewConversation();
  acWire();
  acCtxSync(config);
  aeSyncToggle();
  awSync(config ? search : null);
  acEl('tb-ai').hidden = !on;
  aiSyncPanel();
  if (on && historyChanged && acHistoryOn()) acSave(); // turning history on saves the open conversation
  if (aiChat.histOpen && on) acLoadHistory();
}
