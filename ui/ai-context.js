/* ---------- AI Assistant: document context and sources (Stage 3) ----------
 * What the composer attaches to a message, chosen in the picker above it (None by default):
 *
 * - Current document / Open tabs: a snapshot of the editor text as it is now, saved or not
 *   (labelled "unsaved" when it differs from the file).
 * - v2.3.0 Stage C (REF-17/18): with Current document, a selection in it is marked inside the
 *   document sent (not sent twice); "Include selected text only" sends just the selected text.
 *   The selection is captured with its document, position and the document's text at that moment
 *   (in Edit, Preview or Split), so moving to the chat box keeps it. If the selection goes, can't
 *   be placed exactly, or the document changes or closes, it is dropped: selected text only then
 *   waits for a new selection (or for the box to be cleared), never sending the whole document.
 * - Chosen Vault files: files picked with "Add file..." or the Vault's "Attach to AI chat". The Rust
 *   side reads them (checked against the Vault folder: no links, nothing outside it) and keeps the
 *   text under an opaque reference; the page only ever sends the reference back.
 * - Vault search: the Vault's own search, run separately (it can't stop the Vault panel's search,
 *   and that can't stop it), leaving out hidden folders and dot folders; the top 8 files are
 *   attached as excerpts around the matching lines.
 *
 * The preview shows exactly what will be sent (cmd_ai_context_prepare applies the limits); Send
 * sends that and nothing else: if the context changed since it was shown, the preview is updated
 * and the message waits for another Send.
 *
 * Replies cite sources as [S1]. A citation becomes a button only when that label was attached to
 * this message; it opens the source in the main editor after the Rust side checks it again
 * (same Vault, same file, still inside it). Nothing is ever rendered as markup from a document,
 * and nothing here can change a document.
 */

const AC_CTX_PREVIEW_MS = 250;
const AC_CTX_MAX_CHARS = 32768; // per editor snapshot sent for preparing (more than a source can hold)
const AC_CTX_MAX_TABS = 16;
const AC_CTX_MAX_FILES = 8;
const AC_CTX_LIMIT = 64 * 1024;

const acCtx = {
  mode: 'none',
  files: [], // Found (chosen Vault files)
  search: { gen: 0, running: false, query: '', found: [], note: '' },
  root: '', // vkey of the Vault folder the files and results came from
  comp: null, // the Composition shown
  shownKey: '', // the items behind it
  shownItems: [],
  note: '',
  timer: 0,
  seq: 0,
  // The selection last made in a document: its tab, text, UTF-16 position in the document text
  // (-1 when it can't be placed exactly), and the document text it was made in.
  sel: { doc: null, text: '', start: -1, end: -1, content: null },
  // Corrective 013: after an explicit clear the editor's selection is not read again (held) until
  // a new one is made; heldAt keeps, per document, the selection that was forgotten.
  held: false,
  heldAt: {},
  selOnly: false, // Current document: Include selected text only
  open: false,
  wired: false,
  last: null, // { convId, items, scope, prep, comp } of the last message sent (Regenerate reuses it)
  prep: '', // corrective A2: the backend's sealed handle for the preview shown
  prepAt: 0,
};

/** Corrective A2: a preparation is good only for the conversation, provider and model it was made
 *  for; any change makes the shown preview stale, so it is prepared (and shown) again. */
function acCtxFor() {
  const conv = typeof aiChat !== 'undefined' && aiChat.conv ? aiChat.conv.id : '';
  const cfg = (typeof aiChat !== 'undefined' && aiChat.config) || {};
  // 018: hiding or unhiding a Vault item also makes a shown preview stale.
  return { conv, provider: cfg.provider || '', model: typeof acModel === 'function' ? acModel() : '', hid: acCtx.hiddenGen || 0 };
}

/** Corrective 018: what is hidden in the Vault changed. A Vault search (running or shown) is run
 *  again so it leaves the newly hidden files out, and a shown preview is prepared again. */
function acCtxHiddenChanged() {
  acCtx.hiddenGen = (acCtx.hiddenGen || 0) + 1;
  if (typeof aiChat === 'undefined' || !aiChat.on) return;
  if (acCtx.mode === 'search' && acCtx.search.query) {
    if (acCtx.search.running) {
      invoke('cmd_ai_context_cancel', { gen: acCtx.search.gen }).catch(() => {});
      acCtx.search.gen++;
      acCtx.search.running = false;
    }
    const q = acEl('ai-ctx-query');
    if (q && !q.value.trim()) q.value = acCtx.search.query;
    acCtx.search.found = [];
    acCtxSearch();
    return;
  }
  acCtxSchedule();
}

/** The composition as shown, without its handle: what a re-preparation must reproduce. */
function acCtxCompKey(c) {
  return c ? JSON.stringify(Object.assign({}, c, { prep: '' })) : '';
}

const AC_CTX_PREP_REFRESH_MS = 8 * 60 * 1000; // the backend accepts a handle for 10 minutes

/* ---------- what is attached ---------- */

/** At most n UTF-16 units, never splitting a surrogate pair. */
function acCtxCut(s, n) {
  if (s.length <= n) return s;
  let t = s.slice(0, n);
  const c = t.charCodeAt(t.length - 1);
  if (c >= 0xd800 && c <= 0xdbff) t = t.slice(0, -1);
  return t;
}

function acCtxEditorItem(doc, part, text) {
  // path: the saved file, whose identity is recorded when the message is sent.
  return { kind: 'editor', ref: doc.id, label: tabTitle(doc), text: acCtxCut(String(text || ''), AC_CTX_MAX_CHARS), unsaved: !!doc.dirty || !doc.path, part, path: doc.path || '' };
}

function acCtxDocText(doc) {
  return typeof doc.content === 'string' ? doc.content : '';
}

function acCtxVaultKey() {
  return settings.vaultRoot ? vkey(settings.vaultRoot) : '';
}

/** Vault files and results belong to the Vault folder they came from. */
function acCtxCheckRoot() {
  if (!acCtx.root || acCtx.root === acCtxVaultKey()) return '';
  acCtx.files = [];
  acCtx.search.found = [];
  acCtx.search.note = '';
  acCtx.root = '';
  return 'The Vault folder changed: choose files or search again.';
}

/** Where the selected text is in the document text: its position when it occurs exactly once
 *  (the preview shows rendered text, which may not occur as it is), otherwise -1. */
function acCtxPlace(content, text) {
  const i = content.indexOf(text);
  return i >= 0 && content.indexOf(text, i + 1) < 0 ? i : -1;
}

/** The page's selection when it lies in the preview (anchor and focus both inside), else null.
 *  Corrective 013: a preview that can't be edited (a large or unmapped document) never takes the
 *  focus, so its selection is found by where it is, not by what has focus. */
function acCtxPreviewSel() {
  const s = window.getSelection();
  return s && s.rangeCount && preview.contains(s.anchorNode) && preview.contains(s.focusNode) ? s : null;
}

/** Corrective 013: the one remembered selection (per window) is cleared only by an explicit act:
 *  a new, collapsed selection in the document itself (a click there), an edit, another tab, another
 *  context, turning off selected text only, or closing the panel. Focus moving to the chat box (or
 *  anywhere else) only hides it on screen and keeps it. */
/** Whether the focus is in the editor. The editor is a facade over CodeMirror (or the plain
 *  textarea), never document.activeElement itself: ask it whether it holds the focused node. */
function acCtxInEditor(a) {
  return !!a && a !== document.body && typeof editor.contains === 'function' && editor.contains(a);
}

function acCtxClearSel() {
  // Remember what is being forgotten: the remembered range in its own document (a tab switch
  // clears after the other tab is shown) and the editor's current range in the shown one.
  const s = acCtx.sel;
  if (s && s.doc != null && s.end > s.start) acCtx.heldAt[s.doc] = s.start + ':' + s.end;
  const d = typeof getActive === 'function' ? getActive() : null;
  if (d && editor.selectionEnd > editor.selectionStart) acCtx.heldAt[d.id] = editor.selectionStart + ':' + editor.selectionEnd;
  acCtx.sel = { doc: null, text: '', start: -1, end: -1, content: null };
  // The editor keeps its (now hidden) selection: it is not read again until a new selection is
  // made in the document.
  acCtx.held = true;
}

/** Which of the two had the selection last ('editor' or 'preview'): in Split View the remembered
 *  selection comes from that one. */
function acCtxSurface() {
  return acCtx.surface || (typeof lastFocused !== 'undefined' ? lastFocused : 'editor');
}

/** Remembers the selection as it is now in the active document (editor or preview). */
function acCtxCapture() {
  const d = typeof getActive === 'function' ? getActive() : null;
  if (!d) return;
  const a = document.activeElement;
  const inPreview = a === preview || (a && preview.contains(a));
  const ps = acCtxPreviewSel();
  const content = acCtxDocText(d);
  // The editor keeps its selection while the chat box has focus: it counts when the editor was
  // the last of the two with a selection. In Preview mode the editor is hidden, so its (old)
  // selection never counts; in Edit mode the preview's never does.
  const edVisible = typeof layoutMode === 'undefined' || layoutMode !== 'preview-only';
  const pvVisible = typeof layoutMode === 'undefined' || layoutMode !== 'edit-only';
  if (acCtxInEditor(a) || (!acCtx.held && !inPreview && !ps && edVisible && acCtxSurface() === 'editor')) {
    const st = editor.selectionStart;
    const en = editor.selectionEnd;
    // The editor gives a document its old selection back when it gets the focus again (the tab
    // shown again, the panel closed): that is not a new selection, so it stays forgotten.
    // An empty selection (a caret) changes nothing either, but after it the same range selected
    // again is a new selection.
    if (acCtx.held) {
      if (en <= st) {
        delete acCtx.heldAt[d.id];
        return;
      }
      if (acCtx.heldAt[d.id] === st + ':' + en) return;
    }
    acCtx.held = false;
    acCtx.heldAt = {};
    const text = editor.value.slice(st, en);
    const ok = en > st && content.slice(st, en) === text;
    acCtx.sel = { doc: d.id, text, start: ok ? st : -1, end: ok ? en : -1, content };
    acCtx.surface = 'editor';
  } else if ((inPreview || ps) && pvVisible) {
    acCtx.held = false;
    acCtx.heldAt = {};
    const text = ps ? ps.toString() : '';
    const at = text ? acCtxPlace(content, text) : -1;
    acCtx.sel = { doc: d.id, text, start: at, end: at < 0 ? -1 : at + text.length, content };
    acCtx.surface = 'preview';
  }
}

/** The selection in the active document, while it is still valid: the same tab, text not blank,
 *  and the document unchanged since it was made. `placed`: its position is known exactly. */
function acCtxSelection(d) {
  const s = acCtx.sel;
  if (!d || s.doc !== d.id || !s.text || !s.text.trim() || s.content !== acCtxDocText(d)) return null;
  const placed = s.start >= 0 && s.content.slice(s.start, s.end) === s.text;
  return { text: s.text, start: placed ? s.start : -1, end: placed ? s.end : -1, placed };
}

/** The context the composer names to the backend: its mode (selected text only is "selection"). */
function acCtxScopeMode() {
  return acCtx.mode === 'document' && acCtx.selOnly ? 'selection' : acCtx.mode;
}

/** The items for the mode chosen, the scope they are sent under, a note when there are none, and
 *  `blocked` when nothing may be sent (selected text only, without a valid selection). */
function acCtxItems() {
  const r = acCtxItemsFor();
  const d = typeof getActive === 'function' ? getActive() : null;
  r.scope = { mode: acCtxScopeMode(), doc: d && (acCtx.mode === 'document') ? d.id : '' };
  return r;
}

function acCtxItemsFor() {
  const changed = acCtxCheckRoot();
  const d = typeof getActive === 'function' ? getActive() : null;
  switch (acCtx.mode) {
    case 'document': {
      if (!d) return { items: [], note: 'No document is open.', blocked: acCtx.selOnly };
      // The editor's selection is read as it is now (a collapsed one means there is none).
      if (acCtxSurface() === 'editor' && layoutMode !== 'preview-only') acCtxCapture();
      const sel = acCtxSelection(d);
      if (acCtx.selOnly) {
        if (!sel) return { items: [], note: 'Select text in the document, or turn off Include selected text only.', blocked: true };
        return { items: [acCtxEditorItem(d, 'selection', sel.text)], note: '' };
      }
      const item = acCtxEditorItem(d, 'document', acCtxDocText(d));
      if (sel && sel.placed) item.sel = [sel.start, sel.end];
      return { items: [item], note: sel && !sel.placed ? 'The selection can\u2019t be placed exactly in the document text, so it isn\u2019t marked.' : '' };
    }
    case 'tabs': {
      const order = d ? [d, ...docs.filter((x) => x !== d)] : docs.slice();
      const items = order.slice(0, AC_CTX_MAX_TABS).map((x) => acCtxEditorItem(x, 'document', acCtxDocText(x)));
      const more = order.length - items.length;
      return { items, note: more > 0 ? more + ' more tab' + (more === 1 ? ' is' : 's are') + ' not offered (only 8 sources fit).' : '' };
    }
    case 'vaultFiles':
      if (!acCtx.files.length) return { items: [], note: changed || 'Choose files with Add file… or right-click a file in the Vault > Attach to AI chat.' };
      return { items: acCtx.files.map((f) => ({ kind: 'vault', ref: f.ref })), note: changed };
    case 'vaultSearch':
      if (!acCtx.search.found.length) return { items: [], note: changed || acCtx.search.note || 'Search the Vault: the best matching files are attached as excerpts.' };
      return { items: acCtx.search.found.map((f) => ({ kind: 'vault', ref: f.ref })), note: changed || acCtx.search.note };
    default:
      return { items: [], note: '' };
  }
}

function acCtxKey(items) {
  return JSON.stringify(items);
}

/** Works out what would be sent now and shows it. Resolves to true when it is shown. */
async function acCtxPrepare() {
  clearTimeout(acCtx.timer);
  acCtx.timer = 0;
  const seq = ++acCtx.seq;
  const { items, note, scope } = acCtxItems();
  const at = acCtxFor();
  const key = acCtxKey({ items, scope, at });
  let comp = null;
  let problem = '';
  if (items.length) {
    try {
      comp = await invoke('cmd_ai_context_prepare', { items, scope, conversationId: at.conv || null });
    } catch (e) {
      problem = typeof e === 'string' ? e : 'The context could not be prepared.';
    }
  }
  if (seq !== acCtx.seq) return false; // a newer one is on its way
  acCtx.comp = comp;
  acCtx.prep = (comp && comp.prep) || '';
  acCtx.prepAt = Date.now();
  acCtx.shownKey = comp || !items.length ? key : '';
  acCtx.shownItems = comp ? items : [];
  acCtx.shownScope = scope;
  acCtx.note = problem || note;
  acCtxRender();
  return true;
}

function acCtxSchedule() {
  if (!aiChat.on) return;
  if (acCtx.mode === 'none') return awSyncToggle();
  clearTimeout(acCtx.timer);
  acCtx.timer = setTimeout(acCtxPrepare, AC_CTX_PREVIEW_MS);
}

/**
 * The context to send with a message: exactly what the preview shows. Returns null (and updates
 * the preview) when it changed since it was shown, so the user sees it before it is sent.
 */
async function acCtxForSend() {
  if (acCtx.mode === 'none') return { items: [], scope: { mode: 'none', doc: '' }, prep: '' };
  const { items, scope, blocked, note } = acCtxItems();
  const key = acCtxKey({ items, scope, at: acCtxFor() });
  const s = acEl('ai-status');
  if (blocked) {
    await acCtxPrepare();
    acAnnounce(note);
    s.textContent = note;
    s.hidden = false;
    return null;
  }
  if (key === acCtx.shownKey && !acCtx.timer) {
    // An old handle is renewed only when the preparation reproduces exactly what is shown.
    if (items.length && Date.now() - acCtx.prepAt > AC_CTX_PREP_REFRESH_MS) {
      const was = acCtxCompKey(acCtx.comp);
      if ((await acCtxPrepare()) && acCtx.shownKey === key && acCtxCompKey(acCtx.comp) === was) return { items: acCtx.shownItems, scope, prep: acCtx.prep, comp: acCtx.comp };
    } else return { items: acCtx.shownItems, scope, prep: acCtx.prep, comp: acCtx.comp };
  }
  await acCtxPrepare();
  acAnnounce('The attached context changed. Check it, then press Send again.');
  s.textContent = 'The attached context changed since it was shown. Check it, then press Send again.';
  s.hidden = false;
  return null;
}

/* ---------- the preview ---------- */

function acCtxSize(n) {
  return n < 1024 ? n + ' bytes' : (n / 1024).toFixed(n < 10240 ? 1 : 0) + ' KB';
}

function acCtxTags(s) {
  const t = [];
  if (s.kind === 'vault') t.push(s.part === 'excerpt' ? 'excerpt' : 'Vault file');
  else t.push(s.part === 'selection' ? 'selected text only' : 'document');
  if (s.hidden) t.push('hidden folder');
  if (s.unsaved) t.push('unsaved');
  if (s.truncated) t.push('cut to fit');
  if (s.selection === 'marked') t.push('selection marked (' + s.selLines + ')');
  if (s.selection === 'cut') t.push('selection not marked: it is in the part cut off');
  return t;
}

function acCtxRender() {
  const box = acEl('ai-ctx');
  if (!box) return;
  const mode = acCtx.mode;
  acEl('ai-ctx-mode').value = mode;
  // "Include selected text only": with Current document, while there is a valid selection (or the
  // box is ticked, so it can be cleared).
  const d = typeof getActive === 'function' ? getActive() : null;
  const so = acEl('ai-ctx-selonly-row');
  if (so) {
    so.hidden = !(mode === 'document' && (acCtx.selOnly || acCtxSelection(d)));
    acEl('ai-ctx-selonly').checked = acCtx.selOnly;
  }
  if (typeof awSyncToggle === 'function') awSyncToggle();
  acEl('ai-ctx-add').hidden = mode !== 'vaultFiles';
  acEl('ai-ctx-search').hidden = mode !== 'vaultSearch';
  acEl('ai-ctx-find').hidden = acCtx.search.running;
  acEl('ai-ctx-cancel').hidden = !acCtx.search.running;
  const c = mode === 'none' ? null : acCtx.comp;
  const sum = acEl('ai-ctx-summary');
  const toggle = acEl('ai-ctx-toggle');
  const list = acEl('ai-ctx-list');
  if (mode === 'none') {
    sum.textContent = 'Nothing from your documents is sent.';
  } else if (c && c.sources.length) {
    sum.textContent =
      'Sending ' + c.sources.length + ' source' + (c.sources.length === 1 ? '' : 's') + ' · ' + acCtxSize(c.bytes) + ' of ' + acCtxSize(c.limit) +
      (c.skipped.length ? ' · ' + c.skipped.length + ' left out' : '') + (acCtx.note ? ' · ' + acCtx.note : '');
  } else {
    sum.textContent = acCtx.note || (c && c.skipped.length ? 'Nothing can be attached: see the details.' : 'Nothing is attached.');
  }
  const has = !!(c && (c.sources.length || c.skipped.length));
  // v2.3.0 (005): with None the chip says so and the line below is noise; it stays the select's description.
  acEl('ai-ctx-sumrow').hidden = mode === 'none';
  box.classList.toggle('ai-ctx-empty', mode === 'none');
  acEl('ai-ctx-chip').title = 'Context: ' + sum.textContent;
  toggle.hidden = !has;
  toggle.setAttribute('aria-expanded', acCtx.open && has ? 'true' : 'false');
  toggle.textContent = acCtx.open && has ? 'Hide' : 'Show';
  list.hidden = !(acCtx.open && has);
  if (list.hidden) return list.replaceChildren();
  const rows = [];
  for (const s of c.sources) {
    const li = document.createElement('li');
    li.className = 'ai-ctx-item';
    const head = document.createElement('div');
    head.className = 'ai-ctx-head';
    const lab = document.createElement('span');
    lab.className = 'ai-ctx-label';
    lab.textContent = s.label;
    const name = document.createElement('span');
    name.className = 'ai-ctx-name';
    name.textContent = s.name + (s.folder ? ' (' + s.folder + ')' : '');
    name.title = name.textContent;
    const meta = document.createElement('span');
    meta.className = 'ai-ctx-meta';
    meta.textContent = acCtxTags(s).join(', ') + ' · ' + acCtxSize(s.bytes);
    head.append(lab, name, meta);
    if (mode === 'vaultFiles' && s.ref) {
      const rm = document.createElement('button');
      rm.type = 'button';
      rm.className = 'ai-ctx-remove';
      rm.dataset.ref = s.ref;
      rm.textContent = '✕';
      rm.title = 'Remove';
      rm.setAttribute('aria-label', 'Remove ' + s.name);
      head.appendChild(rm);
    }
    li.appendChild(head);
    const det = document.createElement('details');
    const ds = document.createElement('summary');
    ds.textContent = 'Text sent';
    const pre = document.createElement('pre');
    pre.className = 'ai-ctx-text';
    // Text only, never markup. A marked selection is shown highlighted where it is.
    const f = Number.isInteger(s.selFrom) && Number.isInteger(s.selTo) && s.selFrom < s.selTo && s.selTo <= s.text.length ? [s.selFrom, s.selTo] : null;
    if (f) {
      const mark = document.createElement('mark');
      mark.className = 'ai-ctx-sel';
      mark.textContent = s.text.slice(f[0], f[1]);
      pre.append(document.createTextNode(s.text.slice(0, f[0])), mark, document.createTextNode(s.text.slice(f[1])));
    } else pre.textContent = s.text;
    det.append(ds, pre);
    li.appendChild(det);
    rows.push(li);
  }
  for (const k of c.skipped) {
    const li = document.createElement('li');
    li.className = 'ai-ctx-item skipped';
    li.textContent = 'Left out: ' + k.name + ': ' + k.reason;
    rows.push(li);
  }
  list.replaceChildren(...rows);
}

function acCtxSetMode(mode) {
  // A legacy "Selection" (Settings' default, or a saved choice) is Current document with selected
  // text only: never wider than before.
  if (mode === 'selection') {
    mode = 'document';
    acCtx.selOnly = true;
  }
  const was = acCtx.mode;
  acCtx.mode = ['none', 'document', 'tabs', 'vaultFiles', 'vaultSearch'].includes(mode) ? mode : 'none';
  if (was !== acCtx.mode) acCtxClearSel(); // 013: another context
  acCtx.comp = null;
  acCtx.shownKey = '';
  acCtx.shownItems = [];
  if (acCtx.mode === 'none') {
    acCtx.note = '';
    acCtxRender();
  } else acCtxPrepare();
}

/* ---------- Vault files and search ---------- */

function acCtxMerge(found) {
  const have = new Set(acCtx.files.map((f) => f.rel.toLowerCase()));
  for (const f of found) {
    if (acCtx.files.length >= AC_CTX_MAX_FILES) break;
    if (have.has(f.rel.toLowerCase())) continue;
    have.add(f.rel.toLowerCase());
    acCtx.files.push(f);
  }
}

/** Reads Vault files for the chat (checked on the Rust side) and adds them to the chosen files. */
async function acCtxAddPaths(paths) {
  if (!settings.vaultRoot) {
    showToast('Open a Vault folder first.', 3000);
    return;
  }
  acCtxCheckRoot();
  let r;
  try {
    r = await invoke('cmd_ai_context_files', { root: vNorm(settings.vaultRoot), paths: paths.map(vNorm), hidden: settings.vaultHidden || [], hiddenFiles: settings.vaultHiddenFiles || [] });
  } catch (e) {
    showToast(typeof e === 'string' ? e : 'The files could not be read.', 4000);
    return;
  }
  if (r.error) {
    showToast(r.error, 4000);
    return;
  }
  acCtx.root = acCtxVaultKey();
  const before = acCtx.files.length;
  acCtxMerge(r.found);
  const added = acCtx.files.length - before;
  const left = r.skipped.map((s) => s.name + ' (' + s.reason + ')');
  if (r.found.length > added) left.push(r.found.length - added + ' already chosen or over the limit of ' + AC_CTX_MAX_FILES);
  if (left.length) showToast('Not attached: ' + left.join('; '), 5000);
  if (acCtx.mode !== 'vaultFiles') acCtxSetMode('vaultFiles');
  else acCtxPrepare();
}

async function acCtxPickFiles() {
  if (!settings.vaultRoot) {
    showToast('Open a Vault folder first.', 3000);
    return;
  }
  let picked;
  try {
    picked = await dialogApi.open({ multiple: true, defaultPath: vNorm(settings.vaultRoot), title: 'Attach Vault files to the AI chat' });
  } catch (_) {
    return;
  }
  if (!picked) return;
  const paths = (Array.isArray(picked) ? picked : [picked]).map((p) => (typeof p === 'string' ? p : p && p.path)).filter(Boolean);
  if (paths.length) await acCtxAddPaths(paths);
}

/** The Vault's "Attach to AI chat" (a file row). Opens the panel to show what is attached. */
function aiAttachVaultFile(path) {
  if (!aiChat.on) return;
  if (!aiPanelVisible()) aiOpenPanel(false);
  acCtxAddPaths([path]);
}

async function acCtxSearch() {
  const q = acEl('ai-ctx-query').value.trim();
  if (!q) return;
  if (!settings.vaultRoot) {
    acCtx.search.note = 'Open a Vault folder first.';
    return acCtxPrepare();
  }
  acCtxCheckRoot();
  const gen = ++acCtx.search.gen;
  acCtx.search.running = true;
  acCtx.search.query = q;
  acCtx.search.found = [];
  acCtx.search.note = 'Searching…';
  acCtxRender();
  let r = null;
  let err = '';
  try {
    r = await invoke('cmd_ai_context_search', { root: vNorm(settings.vaultRoot), query: q, hidden: settings.vaultHidden || [], hiddenFiles: settings.vaultHiddenFiles || [], gen });
  } catch (e) {
    err = typeof e === 'string' ? e : 'The search failed.';
  }
  if (gen !== acCtx.search.gen) return; // replaced or stopped
  acCtx.search.running = false;
  if (err || (r && r.error)) {
    acCtx.search.note = err || r.error;
  } else {
    acCtx.root = acCtxVaultKey();
    acCtx.search.found = r.found;
    const bits = [];
    if (r.cancelled) bits.push('stopped');
    if (r.timedOut) bits.push('stopped at the time limit');
    if (r.incomplete) bits.push('some files were not searched');
    if (r.hiddenLeftOut) bits.push('hidden items left out');
    acCtx.search.note = r.matched
      ? r.matched + ' file' + (r.matched === 1 ? '' : 's') + ' matched' + (r.matched > r.found.length ? ', top ' + r.found.length + ' attached' : '') + (bits.length ? ' (' + bits.join(', ') + ')' : '')
      : 'No files match' + (bits.length ? ' (' + bits.join(', ') + ')' : '') + '.';
  }
  acAnnounce(acCtx.search.note);
  acCtxPrepare();
}

function acCtxStopSearch() {
  const gen = acCtx.search.gen;
  acCtx.search.gen++;
  acCtx.search.running = false;
  acCtx.search.note = 'Search stopped.';
  invoke('cmd_ai_context_cancel', { gen }).catch(() => {});
  acCtxPrepare();
}

/* ---------- sources on messages, and citations ---------- */

/** The start event's sources, without text. A saved editor source carries its path and file
 *  identity from the backend (recorded when sent), never a path added here. */
function acCtxSourcesFrom(list) {
  if (!Array.isArray(list)) return [];
  return list.slice(0, 8).map((s) => {
    const o = Object.assign({}, s);
    delete o.text;
    return o;
  });
}

function acCiteButton(s) {
  const b = document.createElement('button');
  b.type = 'button';
  b.className = 'ai-cite';
  b.dataset.act = 'cite';
  b.dataset.label = s.label;
  b.textContent = s.label;
  const where = s.kind === 'vault' ? s.rel || s.name : s.path || s.name;
  b.title = 'Open ' + where;
  b.setAttribute('aria-label', 'Source ' + s.label + ': open ' + s.name);
  return b;
}

/**
 * Turns [S1] in a rendered reply into source buttons, for the labels attached to that message
 * only; any other [S...] stays plain text. Code is left as it is.
 */
function acLinkCitations(frag, sources) {
  if (!sources || !sources.length) return frag;
  const known = new Map(sources.map((s) => [s.label, s]));
  const walker = document.createTreeWalker(frag, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) => (n.parentElement && n.parentElement.closest('code, pre, a') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
  });
  const nodes = [];
  while (walker.nextNode()) if (/\[S\d{1,2}\]/.test(walker.currentNode.nodeValue)) nodes.push(walker.currentNode);
  for (const node of nodes) {
    const parts = node.nodeValue.split(/(\[S\d{1,2}\])/);
    const out = document.createDocumentFragment();
    for (const p of parts) {
      const m = /^\[(S\d{1,2})\]$/.exec(p);
      if (m && known.has(m[1])) out.appendChild(acCiteButton(known.get(m[1])));
      else if (p) out.appendChild(document.createTextNode(p));
    }
    node.replaceWith(out);
  }
  return frag;
}

function acSourceProblem(s, e) {
  const why = typeof e === 'string' ? e : 'It can’t be opened.';
  acAnnounce(why);
  showToast(why, 5000);
}

/** Opens a cited source in the main editor (focusing its tab if it's open), after checking it.
 *  The file's identity recorded with the citation is carried into the check: a Vault source is
 *  checked even when its tab is open (then focused, keeping any unsaved changes); a closed one is
 *  read through the handle that was checked, so a file put in its place is refused, not opened. */
async function acOpenSource(s) {
  if (!s) return;
  const root = settings.vaultRoot ? vNorm(settings.vaultRoot) : '';
  const check = (source, read) => invoke('cmd_ai_source_open', { root, source, read });
  // Its tab, if open: focused as it is (openPath doesn't reload an open tab).
  const focusOpen = (path) => (docs.some((x) => x.path && samePath(x.path, path)) ? openPath(path) : null);
  const readAndOpen = async (source) => {
    let o;
    try {
      o = await check(source, true);
    } catch (e) {
      return acSourceProblem(s, e);
    }
    // A tab opened for it meanwhile is focused, never duplicated (openPath checks again too).
    return (await focusOpen(o.path)) || openPath(o.path, { data: o.data });
  };
  if (s.kind === 'vault') {
    if (!root) return acSourceProblem(s, '"' + s.name + '" is in a Vault folder, and no Vault folder is open.');
    const source = { kind: 'vault', ref: s.ref || '', vault: s.vault || '', rel: s.rel || '', fid: s.fid || '' };
    let o;
    try {
      o = await check(source, false);
    } catch (e) {
      return acSourceProblem(s, e);
    }
    return (await focusOpen(o.path)) || readAndOpen(source);
  }
  if (s.kind !== 'editor') return;
  // A saved document: its tab if open, otherwise the original file, checked by identity first
  // (and by the Vault rules when it is in the Vault). An unsaved one: its tab, only while that
  // same tab is still open.
  let d = s.path ? docs.find((x) => x.path && samePath(x.path, s.path)) : null;
  if (!d && s.doc) d = docs.find((x) => x.id === s.doc && (s.path ? !x.path || samePath(x.path, s.path) : tabTitle(x) === s.name));
  if (d) {
    setActiveTab(d.id);
    return d;
  }
  if (!s.path) return acSourceProblem(s, '"' + s.name + '" was an unsaved document that is no longer open.');
  return readAndOpen({ kind: 'editor', path: s.path, fid: s.fid || '' });
}

/* ---------- wiring ---------- */

function acCtxWire() {
  if (acCtx.wired) return;
  acCtx.wired = true;
  acEl('ai-ctx-mode').addEventListener('change', (e) => acCtxSetMode(e.target.value));
  acEl('ai-ctx-add').addEventListener('click', acCtxPickFiles);
  acEl('ai-ctx-toggle').addEventListener('click', () => {
    acCtx.open = !acCtx.open;
    acCtxRender();
  });
  acEl('ai-ctx-find').addEventListener('click', acCtxSearch);
  acEl('ai-ctx-cancel').addEventListener('click', acCtxStopSearch);
  acEl('ai-ctx-query').addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.isComposing) {
      e.preventDefault();
      acCtxSearch();
    } else if (e.key === 'Escape' && acCtx.search.running) {
      e.preventDefault();
      e.stopPropagation();
      acCtxStopSearch();
    }
  });
  acEl('ai-ctx-list').addEventListener('click', (e) => {
    const b = e.target.closest('.ai-ctx-remove');
    if (!b) return;
    acCtx.files = acCtx.files.filter((f) => f.ref !== b.dataset.ref);
    acCtxPrepare();
  });
  acEl('ai-ctx-selonly').addEventListener('change', (e) => {
    acCtx.selOnly = !!e.target.checked;
    if (!acCtx.selOnly) acCtxClearSel(); // 013: turning it off forgets the selection
    acCtxPrepare();
  });
  // The selection is remembered as it changes, with where it is (the editor's is lost when the
  // chat box takes focus; the chat box's own selection never counts).
  document.addEventListener('selectionchange', () => {
    const a = document.activeElement;
    if (!(acCtxInEditor(a) || a === preview || (a && preview.contains(a)) || acCtxPreviewSel())) return;
    acCtxCapture();
    if (acCtx.mode === 'document') acCtxSchedule();
  });
  // 013: where the selection is being made (a preview that can't be edited takes no focus).
  editor.addEventListener('focus', () => (acCtx.surface = 'editor'));
  preview.addEventListener('mousedown', () => (acCtx.surface = 'preview'));
  preview.addEventListener('focus', () => (acCtx.surface = 'preview'));
  // Typing in a document, or switching tabs, updates what Current document / Open tabs would send.
  // An edit to the document also forgets the remembered selection (013).
  for (const el of [editor, preview])
    el.addEventListener('input', () => {
      if (el === preview || !acCtxInEditor(document.activeElement)) acCtxClearSel();
      if (acCtx.mode !== 'none') acCtxSchedule();
    });
  editor.addEventListener('select', () => {
    acCtxCapture();
    if (acCtx.mode === 'document') acCtxSchedule();
  });
  acEl('ai-input').addEventListener('focus', () => acCtx.mode !== 'none' && acCtxPrepare());
  const tabs = document.getElementById('tabbar');
  if (tabs) tabs.addEventListener('click', () => acCtx.mode !== 'none' && acCtxSchedule());
}

/** Settings were read or saved: the picker starts at Settings' default context. */
function acCtxSync(config) {
  acCtxWire();
  const on = !!(config && config.enabled);
  if (!on) {
    // The Rust side forgets every Vault source when the assistant is turned off.
    acCtx.files = [];
    acCtx.search = { gen: acCtx.search.gen + 1, running: false, query: '', found: [], note: '' };
    acCtx.last = null;
    acCtx.mode = 'none';
    acCtx.selOnly = false;
    acCtx.comp = null;
    acCtx.shownKey = '';
    acCtx.shownItems = [];
    acCtx.inited = false;
    acCtxRender();
    return;
  }
  if (!acCtx.inited) {
    acCtx.inited = true;
    acCtx.selOnly = false;
    acCtxSetMode((config && config.defaultContext) || 'none');
  }
}
