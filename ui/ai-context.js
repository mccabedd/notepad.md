/* ---------- AI Assistant: document context and sources (Stage 3) ----------
 * What the composer attaches to a message, chosen in the picker above it (None by default):
 *
 * - Selection / Current document / Open tabs: a snapshot of the editor text as it is now, saved or
 *   not (labelled "unsaved" when it differs from the file).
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
  sel: { doc: null, text: '' },
  open: false,
  wired: false,
  last: null, // { convId, items } of the last message sent with context (Regenerate reuses it)
};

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

/** The items for the mode chosen, and a note when there are none. */
function acCtxItems() {
  const changed = acCtxCheckRoot();
  const d = typeof getActive === 'function' ? getActive() : null;
  switch (acCtx.mode) {
    case 'selection': {
      // The editor keeps its selection when the chat box takes focus; the preview's is remembered.
      let t = '';
      if (d && lastFocused === 'editor' && editor.selectionEnd > editor.selectionStart) t = editor.value.slice(editor.selectionStart, editor.selectionEnd);
      else if (d && acCtx.sel.doc === d.id) t = acCtx.sel.text;
      if (!d || !t.trim()) return { items: [], note: 'Select some text in the editor first.' };
      return { items: [acCtxEditorItem(d, 'selection', t)], note: '' };
    }
    case 'document':
      if (!d) return { items: [], note: 'No document is open.' };
      return { items: [acCtxEditorItem(d, 'document', acCtxDocText(d))], note: '' };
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
  const { items, note } = acCtxItems();
  const key = acCtxKey(items);
  let comp = null;
  let problem = '';
  if (items.length) {
    try {
      comp = await invoke('cmd_ai_context_prepare', { items });
    } catch (e) {
      problem = typeof e === 'string' ? e : 'The context could not be prepared.';
    }
  }
  if (seq !== acCtx.seq) return false; // a newer one is on its way
  acCtx.comp = comp;
  acCtx.shownKey = comp ? key : acCtxKey([]);
  acCtx.shownItems = comp ? items : [];
  acCtx.note = problem || note;
  acCtxRender();
  return true;
}

function acCtxSchedule() {
  if (!aiChat.on || acCtx.mode === 'none') return;
  clearTimeout(acCtx.timer);
  acCtx.timer = setTimeout(acCtxPrepare, AC_CTX_PREVIEW_MS);
}

/**
 * The context to send with a message: exactly what the preview shows. Returns null (and updates
 * the preview) when it changed since it was shown, so the user sees it before it is sent.
 */
async function acCtxForSend() {
  if (acCtx.mode === 'none') return [];
  const { items } = acCtxItems();
  if (acCtxKey(items) === acCtx.shownKey && !acCtx.timer) return acCtx.shownItems;
  await acCtxPrepare();
  acAnnounce('The attached context changed. Check it, then press Send again.');
  const s = acEl('ai-status');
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
  else t.push(s.part === 'selection' ? 'selection' : 'document');
  if (s.hidden) t.push('hidden folder');
  if (s.unsaved) t.push('unsaved');
  if (s.truncated) t.push('cut to fit');
  return t;
}

function acCtxRender() {
  const box = acEl('ai-ctx');
  if (!box) return;
  const mode = acCtx.mode;
  acEl('ai-ctx-mode').value = mode;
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
    pre.textContent = s.text; // text only: never markup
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
  acCtx.mode = ['none', 'selection', 'document', 'tabs', 'vaultFiles', 'vaultSearch'].includes(mode) ? mode : 'none';
  acCtx.comp = null;
  acCtx.shownKey = acCtxKey([]);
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
    r = await invoke('cmd_ai_context_files', { root: vNorm(settings.vaultRoot), paths: paths.map(vNorm), hidden: settings.vaultHidden || [] });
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
    r = await invoke('cmd_ai_context_search', { root: vNorm(settings.vaultRoot), query: q, hidden: settings.vaultHidden || [], gen });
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
    if (r.hiddenLeftOut) bits.push('hidden folders left out');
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

/** "Sources: [S1] name..." under a message (app-made buttons only). */
function acSourcesEl(m) {
  const box = document.createElement('div');
  box.className = 'ai-sources';
  box.appendChild(document.createTextNode('Sources: '));
  m.sources.forEach((s, i) => {
    if (i) box.appendChild(document.createTextNode(' '));
    box.appendChild(acCiteButton(s));
    const n = document.createElement('span');
    n.className = 'ai-source-name';
    n.textContent = ' ' + s.name + (s.folder ? ' (' + s.folder + ')' : '') + (s.truncated ? ', cut to fit' : '');
    box.appendChild(n);
  });
  return box;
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
  // The selection is remembered as it changes (the editor's is lost when the chat box takes focus).
  document.addEventListener('selectionchange', () => {
    const d = getActive();
    if (!d) return;
    const a = document.activeElement;
    if (a === editor) acCtx.sel = { doc: d.id, text: editor.value.slice(editor.selectionStart, editor.selectionEnd) };
    else if (a === preview || (a && preview.contains(a))) {
      const s = window.getSelection();
      acCtx.sel = { doc: d.id, text: s && preview.contains(s.anchorNode) ? s.toString() : '' };
    } else return;
    if (acCtx.mode === 'selection') acCtxSchedule();
  });
  // Typing in a document, or switching tabs, updates what Current document / Open tabs would send.
  for (const el of [editor, preview]) el.addEventListener('input', () => acCtx.mode !== 'none' && acCtxSchedule());
  editor.addEventListener('select', () => acCtx.mode === 'selection' && acCtxSchedule());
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
    acCtx.comp = null;
    acCtx.shownKey = acCtxKey([]);
    acCtx.shownItems = [];
    acCtx.inited = false;
    acCtxRender();
    return;
  }
  if (!acCtx.inited) {
    acCtx.inited = true;
    acCtxSetMode((config && config.defaultContext) || 'none');
  }
}
