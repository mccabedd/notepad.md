/* Wiki links in the Markdown preview: [[Note]], [[Note|Label]], [[Note#Heading]], [[#Heading]].
 *
 * Trust: only spans made by the wiki-link parser during the live preview render become links. Each
 * render takes a fresh random token; the parser writes "<token>:<n>" on its spans and keeps the
 * targets here. After the HTML is cleaned, spans whose token is right are made links and the
 * attribute is removed. Raw HTML in a document can copy the class and attribute, but not a token
 * made after the text was written, so it stays an inert label.
 *
 * Authority: the page sends only the Vault folder, the note's own path and the target as written.
 * The Rust resolver finds the note inside the Vault (no links followed, never outside it), and
 * cmd_vault_open_note checks it again when it is read. File > Open's reader is not used here.
 * Nothing is ever chosen silently, and a missing note is never created. */

let wikiLiveNonce = ''; // set only while the live preview is being built
let wikiLiveTargets = [];
const wikiTargetOf = new WeakMap(); // span -> target as written
let wikiBusy = false;
let wikiLastStatus = ''; // the last message shown, for tests

/** Called by the parser's renderer: the token for a span, or '' outside the live preview. */
function wikiToken(target, raw) {
  if (!wikiLiveNonce) return '';
  wikiLiveTargets.push({ target, raw: raw || '', used: false });
  return wikiLiveNonce + ':' + (wikiLiveTargets.length - 1);
}

/** Runs fn (the Markdown conversion) with live tokens on. */
function wikiLiveParse(fn) {
  const a = new Uint8Array(16);
  crypto.getRandomValues(a);
  wikiLiveNonce = [...a].map((b) => b.toString(16).padStart(2, '0')).join('');
  wikiLiveTargets = [];
  try {
    return fn();
  } finally {
    wikiLiveNonce = '';
  }
}

/** After the cleaned HTML is in place: makes the parser's own spans links, and nothing else. */
function wikiActivateSpans(root, nonceSource) {
  const targets = wikiLiveTargets;
  const nonce = nonceSource;
  wikiLiveTargets = [];
  for (const el of root.querySelectorAll('[data-wiki]')) {
    const v = el.getAttribute('data-wiki') || '';
    el.removeAttribute('data-wiki');
    if (!nonce || el.tagName !== 'SPAN' || !el.classList.contains('wikilink') || !v.startsWith(nonce + ':')) continue;
    const n = Number(v.slice(nonce.length + 1));
    const t = Number.isInteger(n) && n >= 0 && n < targets.length ? targets[n] : null;
    if (!t || t.used) continue;
    t.used = true;
    wikiTargetOf.set(el, t.target);
    el.classList.add('wikilink-live');
    el.setAttribute('role', 'link');
    el.tabIndex = 0;
    el.setAttribute('aria-label', el.textContent + (el.textContent === t.target ? '' : ' (' + t.target + ')') + ', wiki link');
    // An atom in the editable preview: not typed into, and written back as its exact source text.
    if (t.raw) {
      el.setAttribute('data-np-raw', npRawEncode(t.raw));
      el.setAttribute('contenteditable', 'false');
    }
  }
  // A document's own HTML that copies the look of a link is shown as a plain label.
  for (const el of root.querySelectorAll('.wikilink-live')) {
    if (wikiTargetOf.has(el)) continue;
    el.classList.remove('wikilink-live');
    if (el.getAttribute('role') === 'link') el.removeAttribute('role');
    el.removeAttribute('tabindex');
  }
}

/** Markdown to HTML for the live preview: returns { html, nonce } for wikiActivateSpans. */
function wikiLiveMarkdown(text) {
  let nonce = '';
  const html = wikiLiveParse(() => {
    nonce = wikiLiveNonce;
    return marked_.parse(text);
  });
  return { html, nonce };
}

function wikiSay(text, ms = 6000) {
  wikiLastStatus = text;
  if (typeof flashFindStatus === 'function') flashFindStatus(text, ms);
  else showToast(text, ms);
}

function wikiNoteName(path) {
  return basename(path).replace(/\.(md|markdown)$/i, '');
}

/* ---------- following a link ---------- */

let wikiDown = null; // where the mouse went down, to tell a click from a drag

function setupWikiLinks() {
  preview.addEventListener('mousedown', (e) => {
    wikiDown = e.button === 0 ? { x: e.clientX, y: e.clientY } : null;
  });
  // Capture: runs before the preview's own click handler, and only for live wiki links.
  preview.addEventListener(
    'click',
    (e) => {
      const el = wikiLinkAt(e.target);
      if (!el) return;
      e.preventDefault();
      e.stopPropagation();
      if (e.button !== 0) return;
      const down = wikiDown;
      wikiDown = null;
      if (down && Math.hypot(e.clientX - down.x, e.clientY - down.y) > 4) return; // a drag
      const sel = window.getSelection();
      if (sel && !sel.isCollapsed && sel.toString()) return; // selecting text, not following
      followWikiLink(el);
    },
    true
  );
  preview.addEventListener(
    'keydown',
    (e) => {
      if (e.key !== 'Enter' && e.key !== ' ') return;
      if (e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return;
      const el = wikiLinkAt(e.target);
      if (!el || document.activeElement !== el) return;
      e.preventDefault();
      e.stopPropagation();
      followWikiLink(el);
    },
    true
  );
}

function wikiLinkAt(node) {
  const el = node && node.closest ? node.closest('.wikilink-live') : null;
  return el && preview.contains(el) && wikiTargetOf.has(el) ? el : null;
}

/** Follows the link in span el. Never edits the document it is in. */
async function followWikiLink(el) {
  const raw = wikiTargetOf.get(el);
  const doc = getActive();
  if (!raw || !doc || wikiBusy) return;
  const hash = raw.indexOf('#');
  const notePart = hash < 0 ? raw : raw.slice(0, hash);
  const frag = hash < 0 ? null : raw.slice(hash + 1);
  if (!notePart) {
    // [[#Heading]]: a heading in this note.
    if (frag.startsWith('^')) return wikiSay('Block links ([[#^…]]) are not supported.');
    wikiGotoHeading(doc, frag);
    return;
  }
  if (!settings.vaultRoot) {
    wikiSay('Wiki links open notes in your Vault. Choose a Vault folder first (Vault panel).');
    return;
  }
  wikiBusy = true;
  el.setAttribute('aria-busy', 'true');
  let r;
  try {
    r = await vinvoke('cmd_vault_resolve_wikilink', { source: doc.path || null, target: raw });
  } catch (e) {
    r = { status: 'inaccessible', message: String(e), candidates: [] };
  } finally {
    wikiBusy = false;
    el.removeAttribute('aria-busy');
  }
  if (getActive() !== doc) return; // the user moved on meanwhile
  switch (r.status) {
    case 'resolved':
      return wikiOpen(r.path, r, el);
    case 'ambiguous':
    case 'incomplete':
      if (r.candidates && r.candidates.length) {
        const pick = await wikiChoose(r, raw, el);
        if (pick) return wikiOpen(pick, r, el);
        return;
      }
      return wikiSay(r.message || 'The Vault could not be searched completely, so "' + raw + '" was not found.');
    case 'missing':
      await wikiMissing(raw, r, el);
      return;
    default:
      // unsupported, inaccessible
      wikiSay(r.message || 'This wiki link cannot be opened.');
  }
}

async function wikiOpen(path, r, el) {
  let target = docs.find((d) => d.path && samePath(d.path, path));
  if (target) {
    setActiveTab(target.id);
    addRecent(target.path);
  } else {
    let data;
    try {
      data = await vinvoke('cmd_vault_open_note', { path });
    } catch (e) {
      wikiSay('Could not open "' + wikiNoteName(path) + '": ' + e);
      return;
    }
    target = await openPath(path, { data });
  }
  if (!target) return;
  if (r.block) {
    wikiSay('Opened "' + wikiNoteName(path) + '". Block links (#^…) are not supported, so it opened at its current place.');
    wikiFocusDoc();
    return;
  }
  if (r.heading) {
    wikiGotoHeading(target, r.heading);
    return;
  }
  wikiLastStatus = 'opened ' + wikiNoteName(path);
  wikiFocusDoc();
}

function wikiFocusDoc() {
  if (layoutMode === 'preview-only') {
    if (!preview.hasAttribute('tabindex')) preview.tabIndex = -1;
    focusPreviewKeepingPlace();
  } else editor.focus();
}

function wikiHeadingKey(s) {
  return String(s).normalize('NFC').replace(/\s+/g, ' ').trim().toLowerCase();
}

/** Goes to the heading called name in doc (the active tab). Duplicates: the first, with a note. */
function wikiGotoHeading(doc, name) {
  if (getActive() !== doc) return;
  if (name.startsWith('^')) return wikiSay('Block links (#^…) are not supported.');
  const hs = headingsOf(doc.content);
  const want = wikiHeadingKey(name);
  const hits = [];
  hs.forEach((h, i) => {
    if (wikiHeadingKey(h.text) === want) hits.push(i);
  });
  if (!hits.length) {
    wikiSay('There is no heading "' + name + '" in ' + (doc.path ? '"' + wikiNoteName(doc.path) + '"' : 'this note') + '.');
    wikiFocusDoc();
    return;
  }
  showHeading(doc, hs[hits[0]], hits[0]);
  wikiLastStatus = hits.length > 1 ? hits.length + ' headings are called "' + name + '": went to the first.' : 'heading ' + hits[0];
  if (hits.length > 1) wikiSay(wikiLastStatus);
}

/* ---------- the chooser (ambiguous / incomplete) and the missing-note dialog ---------- */

let wikiDlgDone = null;

function wikiDialog() {
  let dlg = document.getElementById('wiki-dlg');
  if (dlg) return dlg;
  dlg = document.createElement('div');
  dlg.id = 'wiki-dlg';
  dlg.className = 'modal hidden';
  dlg.setAttribute('role', 'dialog');
  dlg.setAttribute('aria-modal', 'true');
  dlg.setAttribute('aria-labelledby', 'wiki-dlg-title');
  dlg.setAttribute('aria-describedby', 'wiki-dlg-msg');
  dlg.innerHTML =
    '<div class="modal-panel goto-panel wiki-panel">' +
    '<div class="modal-head"><span id="wiki-dlg-title"></span></div>' +
    '<div class="goto-body"><div id="wiki-dlg-msg" class="goto-msg"></div>' +
    '<select id="wiki-dlg-list" size="8" aria-label="Notes"></select></div>' +
    '<div class="modal-foot"><button id="wiki-dlg-copy">Copy target</button><span class="spacer"></span>' +
    '<button id="wiki-dlg-cancel">Cancel</button><button id="wiki-dlg-open" class="primary">Open</button></div></div>';
  document.body.appendChild(dlg);
  const list = dlg.querySelector('#wiki-dlg-list');
  dlg.querySelector('#wiki-dlg-cancel').addEventListener('click', () => wikiDlgClose(null));
  dlg.querySelector('#wiki-dlg-open').addEventListener('click', () => wikiDlgClose(list.value || null));
  list.addEventListener('dblclick', () => wikiDlgClose(list.value || null));
  dlg.querySelector('#wiki-dlg-copy').addEventListener('click', () => {
    const t = dlg.dataset.target || '';
    clipboard.writeText(t);
    wikiLastStatus = 'copied ' + t;
    document.getElementById('wiki-dlg-msg').textContent = 'Copied "' + t + '" to the clipboard. No note was created.';
  });
  dlg.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      wikiDlgClose(null);
    } else if (e.key === 'Enter' && e.target === list) {
      e.preventDefault();
      e.stopPropagation();
      wikiDlgClose(list.value || null);
    } else if (e.key === 'Tab') {
      // Keep focus inside the dialog.
      const f = [...dlg.querySelectorAll('select, button')].filter((x) => !x.hidden && x.offsetParent);
      const i = f.indexOf(document.activeElement);
      if (e.shiftKey && i <= 0) {
        e.preventDefault();
        f[f.length - 1].focus();
      } else if (!e.shiftKey && i === f.length - 1) {
        e.preventDefault();
        f[0].focus();
      }
    }
  });
  return dlg;
}

function wikiDlgOpen({ title, msg, target, candidates, back }) {
  const dlg = wikiDialog();
  if (wikiDlgDone) wikiDlgClose(null);
  const list = dlg.querySelector('#wiki-dlg-list');
  dlg.querySelector('#wiki-dlg-title').textContent = title;
  dlg.querySelector('#wiki-dlg-msg').textContent = msg;
  dlg.dataset.target = target;
  list.replaceChildren();
  const root = settings.vaultRoot || '';
  for (const p of candidates || []) {
    const o = document.createElement('option');
    o.value = p;
    o.textContent = isUnder(p, root) ? relToRoot(p) : p;
    list.appendChild(o);
  }
  list.hidden = !(candidates && candidates.length);
  dlg.querySelector('#wiki-dlg-open').hidden = list.hidden;
  if (!list.hidden) list.selectedIndex = 0;
  dlg.classList.remove('hidden');
  (list.hidden ? dlg.querySelector('#wiki-dlg-cancel') : list).focus();
  return new Promise((resolve) => {
    wikiDlgDone = { resolve, back };
  });
}

function wikiDlgClose(value) {
  const dlg = document.getElementById('wiki-dlg');
  if (dlg) dlg.classList.add('hidden');
  const d = wikiDlgDone;
  wikiDlgDone = null;
  if (!d) return;
  // Cancelled: focus goes back to the link it came from.
  if (!value && d.back && d.back.isConnected) d.back.focus();
  d.resolve(value);
}

function wikiChoose(r, raw, el) {
  const n = r.candidates.length;
  const msg =
    r.status === 'incomplete'
      ? (r.message || 'The Vault could not be searched completely.') + ' Notes found so far (' + n + '); there may be others. Choose one, or Cancel.'
      : n + ' notes match "' + raw + '". Choose one to open, or Cancel.';
  return wikiDlgOpen({ title: r.status === 'incomplete' ? 'Search incomplete' : 'Which note?', msg, target: raw, candidates: r.candidates, back: el });
}

async function wikiMissing(raw, r, el) {
  wikiLastStatus = 'missing ' + raw;
  await wikiDlgOpen({
    title: 'Note not found',
    msg: (r.message || 'No note called "' + raw + '" was found in the Vault.') + ' Nothing was created.',
    target: raw,
    candidates: [],
    back: el,
  });
}
