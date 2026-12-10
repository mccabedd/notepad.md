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
  if (show) {
    aiApplyWidth();
    acRenderAll();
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

function acStateNote(m) {
  if (m.streaming) return '';
  if (m.state === 'cancelled') return 'Stopped.';
  if (m.state === 'incomplete') return m.errorMessage || AC_ERROR_TEXT[m.error] || 'Incomplete: the reply was interrupted.';
  if (m.state === 'error') return m.errorMessage || 'The request failed' + (m.error ? ' (' + m.error + ').' : '.');
  if (m.finish === 'length') return 'The reply reached the length limit.';
  if (m.finish === 'content_filter') return 'The provider stopped the reply (content filter).';
  return '';
}

function acMessageEl(m, index, last) {
  const box = document.createElement('div');
  box.className = 'ai-msg ai-' + m.role + (m.streaming ? ' streaming' : '') + (m.state === 'error' ? ' failed' : '');
  box.dataset.id = m.id;
  const who = document.createElement('div');
  who.className = 'ai-who';
  who.textContent = m.role === 'user' ? 'You' : 'Assistant' + (m.model ? ' · ' + m.model : '');
  box.appendChild(who);
  const body = document.createElement('div');
  body.className = 'ai-body';
  if (m.role === 'user') {
    body.classList.add('ai-plain');
    body.textContent = m.text;
  } else if (m.text) {
    body.appendChild(acReplyFrag(m));
  } else if (m.streaming) {
    body.innerHTML = '<span class="ai-typing">Thinking…</span>';
  }
  box.appendChild(body);
  if (m.role === 'user' && m.sources && m.sources.length) box.appendChild(acSourcesEl(m));
  if (m.role === 'user' && m.editIntent) box.appendChild(aeText('div', 'ai-edit-tag', 'Edit request'));
  if (m.role === 'user' && m.webSearch) box.appendChild(aeText('div', 'ai-web-tag', 'Web search (sent alone)'));
  if (m.role === 'assistant' && m.webSearch && !m.streaming) box.appendChild(awSourcesEl(m));
  const note = acStateNote(m);
  if (note) {
    const n = document.createElement('div');
    n.className = 'ai-note' + (m.state === 'error' ? ' error' : '');
    n.setAttribute('role', m.state === 'error' ? 'alert' : 'note');
    n.textContent = note;
    box.appendChild(n);
  }
  if (m.role === 'assistant' && !m.streaming) {
    const acts = document.createElement('div');
    acts.className = 'ai-actions';
    if (m.text) {
      const copy = document.createElement('button');
      copy.type = 'button';
      copy.dataset.act = 'copy';
      copy.textContent = 'Copy';
      copy.setAttribute('aria-label', 'Copy this reply');
      acts.appendChild(copy);
    }
    if (last && !aiChat.req) {
      const again = document.createElement('button');
      again.type = 'button';
      again.dataset.act = 'regenerate';
      again.textContent = 'Regenerate';
      again.setAttribute('aria-label', 'Write this reply again');
      acts.appendChild(again);
    }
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
  return acLinkCitations(acRender(m.text), m.sources);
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
  const lastAssistant = msgs.map((m) => m.role).lastIndexOf('assistant');
  log.replaceChildren(...msgs.map((m, i) => acMessageEl(m, i, i === lastAssistant)));
  if (!msgs.length) {
    const empty = document.createElement('div');
    empty.className = 'ai-empty';
    empty.textContent = 'Ask a question to start. What you type here is sent, with only the context chosen below (None sends nothing from your documents).';
    log.appendChild(empty);
  }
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
      .filter((m) => !(m.streaming && !m.text))
      .map((m) => {
        const out = { id: m.id, role: m.role, text: m.text, at: m.at, state: m.streaming ? 'incomplete' : m.state };
        if (m.streaming) out.error = 'interrupted';
        else if (m.error) out.error = m.error;
        if (m.model) out.model = m.model;
        if (m.finish) out.finish = m.finish;
        // Which sources were attached (names and references only: never their text).
        if (m.sources && m.sources.length) out.sources = m.sources.map(({ text, ...meta }) => meta);
        // Stage 5: a web search message or reply, and the pages it cites (number, address, title, host).
        if (m.webSearch) out.webSearch = true;
        if (m.webSearch && m.web && m.web.length) out.web = m.web.map((s) => ({ n: s.n, url: s.url, title: s.title, host: s.host }));
        return out;
      }),
  };
}

/** Saves the conversation (in order, one write at a time). Nothing is written with history off. */
function acSave() {
  const conv = aiChat.conv;
  if (!conv || !conv.messages.some((m) => m.role === 'user')) return aiChat.saveChain;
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

function acTurnsUpTo(end) {
  return aiChat.conv.messages
    .slice(0, end)
    .filter((m) => m.text && m.text.trim() && !m.streaming)
    .map((m) => ({ role: m.role, text: m.text, web: m.role === 'assistant' && !!m.webSearch }));
}

let acSending = false;
async function aiSend() {
  if (!aiChat.on || aiChat.req || acSending) return;
  const input = acEl('ai-input');
  if (!input.value.trim()) return;
  acSending = true;
  // Stage 5: a web search message goes alone, so the context isn't checked or sent.
  const web = awState.on && awAllowed() && awSupported();
  let context;
  try {
    context = web ? [] : await acCtxForSend(); // exactly what the preview shows, or null when it changed
  } finally {
    acSending = false;
  }
  if (context === null || aiChat.req || !aiChat.on) return;
  const text = input.value;
  if (!text.trim()) return;
  input.value = '';
  const conv = aiChat.conv;
  const webOn = awTake() && web;
  const intent = webOn ? (aeTakeIntent(), false) : aeTakeIntent();
  conv.messages.push({ id: acId(), role: 'user', text, at: Date.now(), state: 'complete', editIntent: intent || undefined, webSearch: webOn || undefined });
  acCtx.last = context.length ? { convId: conv.id, items: context } : null;
  acStart(webOn ? [] : context, intent, webOn);
}

/** Starts a reply to everything before it, with the context attached to the last message. */
function acStart(context, intent, web) {
  const conv = aiChat.conv;
  const msg = { id: acId(), role: 'assistant', text: '', at: Date.now(), state: 'incomplete', streaming: true, model: acModel(), webSearch: web || undefined };
  const turns = acTurnsUpTo(conv.messages.length);
  conv.messages.push(msg);
  conv.updated = Date.now();
  conv.provider = (aiChat.config && aiChat.config.provider) || '';
  conv.model = msg.model;
  aiChat.notice = '';
  acEl('ai-status').hidden = true;
  const token = ++aiChat.seq;
  const userMsg = conv.messages[conv.messages.length - 2];
  const r = { token, requestId: null, convId: conv.id, msg, userMsg, lastSave: Date.now() };
  aiChat.req = r;
  acRenderAll();
  acSave();
  acAnnounce('The assistant is replying.');
  const channel = new window.__TAURI__.core.Channel();
  channel.onmessage = (ev) => acOnEvent(token, ev);
  // Stage 4: with write access on, each attached tab carries its whole text as it is now.
  const items = web ? null : aeAttachFull(context);
  invoke('cmd_ai_chat_start', { conversationId: conv.id, turns, context: items && items.length ? items : null, editIntent: !!intent && !web, webSearch: !!web, onEvent: channel }).then(
    (id) => {
      if (aiChat.req && aiChat.req.token === token) aiChat.req.requestId = id;
      else invoke('cmd_ai_chat_cancel', { requestId: id }).catch(() => {}); // stopped before it began
    },
    (e) => {
      if (!aiChat.req || aiChat.req.token !== token) return;
      acFinish({ status: 'error', error: { code: 'start', message: typeof e === 'string' ? e : 'The request could not be started.' } });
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
      acRenderAll();
    }
    if (typeof aiUsageLoad === 'function') aiUsageLoad();
    return;
  }
  const r = aiChat.req;
  if (!r || r.token !== token || !ev || typeof ev !== 'object') return; // a late event: dropped
  if (r.requestId !== null && ev.requestId !== r.requestId) return;
  if (ev.type === 'start') {
    if (r.requestId === null) r.requestId = ev.requestId;
    if (ev.model) r.msg.model = ev.model;
    const sources = acCtxSourcesFrom(ev.sources);
    if (sources.length) {
      r.msg.sources = sources;
      if (r.userMsg && r.userMsg.role === 'user') r.userMsg.sources = sources;
      acRenderAll();
    }
    if (Array.isArray(ev.skipped) && ev.skipped.length)
      aiChat.notice = ev.skipped.length + ' source' + (ev.skipped.length === 1 ? ' was' : 's were') + ' left out: ' + ev.skipped.map((k) => k.name + ' (' + k.reason + ')').join('; ');
    if (ev.omittedTurns > 0) aiChat.notice = ev.omittedTurns + ' earlier message' + (ev.omittedTurns === 1 ? ' was' : 's were') + " left out because the conversation is longer than the model's limit.";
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
  m.at = Date.now();
  if (m.state === 'error' && !m.text) m.text = '';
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
  acFinish({ status: 'cancelled' });
}

function acRegenerate() {
  if (aiChat.req) return;
  const msgs = aiChat.conv.messages;
  const i = msgs.map((m) => m.role).lastIndexOf('assistant');
  if (i < 0) return;
  msgs.splice(i);
  if (!msgs.some((m) => m.role === 'user')) return acRenderAll();
  // The same context as when it was asked (this session only; from history, none is attached).
  const last = acCtx.last && acCtx.last.convId === aiChat.conv.id ? acCtx.last.items : null;
  const u = msgs[msgs.length - 1];
  // A web search message is asked again the same way, only while web search is still available.
  if (u && u.role === 'user' && u.webSearch) {
    if (!awAllowed() || !awSupported()) {
      const s = acEl('ai-status');
      s.textContent = 'This message used web search, which is not available now: ' + (awAllowed() ? awReason() : 'it is off in Settings.');
      s.hidden = false;
      return acRenderAll();
    }
    return acStart([], false, true);
  }
  acStart(last, !!(u && u.role === 'user' && u.editIntent && aeWriteOn()));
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
  aiChat.conv = acNewConversation();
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
