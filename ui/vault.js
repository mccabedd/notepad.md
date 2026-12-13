/* Pack #1: the Vault — a folder of notes in the left panel, beside the Outline.
 *
 * The left panel (#nav) holds two views that share one width: Vault (this file) and Outline
 * (extras.js). settings.navOpen / navView say what is shown; settings.outline stays in step so the
 * existing Outline shortcut, menu tick and Settings box keep working (see applyOutlineVisibility).
 *
 * The filesystem is the only record of what is in the Vault: the tree below is a cache of the
 * folders that have been opened, read on demand through the cmd_vault_* commands (vault.rs).
 * Open documents stay in `docs` (renderer.js); renames, moves and deletes made here update them.
 *
 * Loaded before renderer.js: renderer globals are only used inside functions. */

const VAULT_ROW_H = 22; // every tree row is this tall: the tree only builds the rows in view
const VAULT_MAX_EXPANDED = 300; // remembered open folders
const VAULT_SEARCH_DELAY = 250;
const VAULT_MAX_BOOKMARKS = 200;
const NAV_MIN_WIDTH = 180;
const NAV_MIN_EDITOR = 300; // the editor area keeps at least this much of the window

const vault = {
  inited: false,
  state: 'none', // none | loading | ok | unavailable
  rootKey: '',
  root: null, // the root node
  loadGen: 0,
  nodes: new Map(), // vkey -> { key, path, name, dir, depth, children: [keys] | null, loading, error, truncated, link }
  expanded: new Map(), // vkey -> path, oldest first
  rows: [], // the tree, flattened to what is shown
  selKey: null,
  edit: null, // { kind: 'rename' | 'note' | 'folder', key | parentKey, input, busy }
  rendering: false,
  bmMissing: new Set(),
  bmCollapsed: false,
  scope: null, // { path, name } for "Search in folder"
  search: { gen: 0, active: false, running: false, query: '', mode: 'names', hits: [], done: null, error: '' },
  qkind: null, // { q, r }: what the search box holds (cmd_vault_parse_query), for the last text checked
  qseq: 0, // bumped by each query change and each search, so a late answer never undoes a newer step
  pendingNote: null, // { text, isError, title }: "press Enter" / why the query can't run
  drag: null,
  extTarget: null,
};

/* ---------- paths ---------- */

/** Backslashes, no trailing separator (a drive root keeps its "C:\"). */
function vNorm(p) {
  let s = String(p || '').replace(/\//g, '\\');
  while (s.length > 3 && s.endsWith('\\') && !/^\\\\[^\\]+\\[^\\]+\\$/.test(s)) s = s.slice(0, -1);
  if (/^[A-Za-z]:$/.test(s)) s += '\\';
  return s;
}
/** Comparison key: Windows paths ignore case. */
function vkey(p) {
  return vNorm(p).toLowerCase();
}
function vJoin(dir, name) {
  const d = vNorm(dir);
  return d.endsWith('\\') ? d + name : d + '\\' + name;
}
function vParent(p) {
  const n = vNorm(p);
  const i = n.lastIndexOf('\\');
  if (i < 0) return '';
  if (i === 2 && n[1] === ':') return i + 1 === n.length ? '' : n.slice(0, 3);
  return n.slice(0, i);
}
/** p is dir itself or somewhere inside it. */
function isUnder(p, dir) {
  if (!p || !dir) return false;
  const kp = vkey(p);
  const kd = vkey(dir);
  return kp === kd || kp.startsWith(kd.endsWith('\\') ? kd : kd + '\\');
}
function relToRoot(p) {
  const root = settings.vaultRoot;
  if (!root || !isUnder(p, root)) return vNorm(p);
  return vNorm(p).slice(vNorm(root).length).replace(/^\\/, '');
}
/** Calls a cmd_vault_* command with the Vault folder, so the Rust side can enforce the Vault rules
 * (links are never followed, nothing outside the Vault is touched unless picked as a destination). */
function vinvoke(cmd, args) {
  return invoke(cmd, Object.assign({ root: vNorm(settings.vaultRoot || '') }, args));
}

/** Where p is after `from` became `to`, or null when p is not affected. */
function retargetPath(p, from, to) {
  if (!p || !isUnder(p, from)) return null;
  return vNorm(to) + vNorm(p).slice(vNorm(from).length);
}

/* ---------- the panel: show / hide, Vault or Outline, width ---------- */

function applyNavLayout() {
  const nav = document.getElementById('nav');
  if (!nav) return;
  const open = !!settings.navOpen;
  const view = settings.navView === 'outline' ? 'outline' : 'vault';
  nav.classList.toggle('hidden', !open);
  document.getElementById('vault').classList.toggle('hidden', view !== 'vault');
  document.getElementById('outline').classList.toggle('hidden', !(open && view === 'outline'));
  for (const b of nav.querySelectorAll('.nav-tab')) {
    const on = b.dataset.view === view;
    b.classList.toggle('active', on);
    b.setAttribute('aria-selected', on ? 'true' : 'false');
  }
  document.getElementById('vault-refresh').classList.toggle('hidden', view !== 'vault');
  const t = document.getElementById('nav-toggle');
  if (t) {
    t.classList.toggle('open', open);
    t.setAttribute('aria-expanded', open ? 'true' : 'false');
    t.title = open ? 'Hide the side panel (Vault and Outline)' : 'Show the side panel (Vault and Outline)';
  }
  if (open) applyNavWidth();
  if (open && view === 'vault' && vault.inited) vaultEnsureLoaded();
  if (typeof updateTabScrollButtons === 'function') updateTabScrollButtons();
}

function navMaxWidth() {
  const side = document.getElementById('sidebar');
  const sideW = side && !side.classList.contains('hidden') ? side.offsetWidth : 0;
  const ai = document.getElementById('ai-panel');
  const aiW = ai && !ai.classList.contains('hidden') ? ai.offsetWidth : 0;
  return window.innerWidth - NAV_MIN_EDITOR - sideW - aiW;
}

/** The width shown: the preferred one, narrowed only while the window is too small for it. */
function navRenderedWidth(pref) {
  return Math.round(Math.max(NAV_MIN_WIDTH, Math.min(pref, navMaxWidth())));
}

function applyNavWidth() {
  const nav = document.getElementById('nav');
  if (nav) nav.style.width = navRenderedWidth(settings.navWidth) + 'px';
}

/** Opens / closes the panel and picks its view, keeping settings.outline in step. */
function setNav(open, view) {
  if (view) settings.navView = view;
  settings.navOpen = !!open;
  settings.outline = settings.navOpen && settings.navView === 'outline';
  applySettings();
  scheduleSessionSave();
  if (typeof settingsEl !== 'undefined' && !settingsEl.classList.contains('hidden')) syncSettingsForm();
}

/**
 * Ctrl+Shift+J and View > Vault: closed -> open on the Vault; showing the Vault -> close; showing
 * the Outline -> switch to the Vault. The width, the tree and the open document are not touched.
 */
function toggleVaultPanel() {
  if (typeof debounceAction === 'function' && !debounceAction('toggle-vault')) return;
  const nav = document.getElementById('nav');
  if (settings.navOpen && settings.navView === 'vault') {
    const hadFocus = nav && nav.contains(document.activeElement);
    setNav(false);
    if (hadFocus && typeof focusForTyping === 'function') focusForTyping();
    return;
  }
  setNav(true, 'vault');
  if (vault.state === 'ok') document.getElementById('vault-body').focus({ preventScroll: true });
}

function toggleNav() {
  setNav(!settings.navOpen);
  if (settings.navOpen && settings.navView === 'vault' && vault.state === 'ok') document.getElementById('vault-body').focus({ preventScroll: true });
}

function wireNavSplitter() {
  const nav = document.getElementById('nav');
  const bar = document.getElementById('nav-splitter');
  bar.addEventListener('mousedown', (e) => {
    if (e.button !== 0) return;
    e.preventDefault();
    const startX = e.clientX;
    const startW = nav.getBoundingClientRect().width;
    let w = startW;
    bar.classList.add('dragging');
    document.body.classList.add('nav-resizing');
    const move = (ev) => {
      w = Math.round(Math.max(NAV_MIN_WIDTH, Math.min(startW + ev.clientX - startX, navMaxWidth())));
      nav.style.width = w + 'px'; // the tree is not rebuilt while dragging
    };
    const up = () => {
      window.removeEventListener('mousemove', move, true);
      window.removeEventListener('mouseup', up, true);
      bar.classList.remove('dragging');
      document.body.classList.remove('nav-resizing');
      if (w !== Math.round(startW)) {
        settings.navWidth = w; // saved once, when the drag ends
        scheduleSessionSave();
      }
      vaultRenderWindow();
    };
    window.addEventListener('mousemove', move, true);
    window.addEventListener('mouseup', up, true);
  });
  bar.addEventListener('dblclick', () => {
    settings.navWidth = 240;
    applyNavWidth();
    scheduleSessionSave();
  });
  let resizeTimer = null;
  window.addEventListener('resize', () => {
    if (!settings.navOpen) return;
    applyNavWidth(); // narrowed for now; the preferred width is not changed
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(vaultRenderWindow, 50);
  });
}

/* ---------- the tree ---------- */

function vNode(path, name, dir, depth) {
  const p = vNorm(path);
  return { key: vkey(p), path: p, name, dir: !!dir, depth, children: null, loading: false, error: '', truncated: false, link: false };
}

function vaultEnsureLoaded() {
  if (!settings.vaultRoot) {
    if (vault.state !== 'none') {
      vault.state = 'none';
      vault.root = null;
      vault.rootKey = '';
      vault.nodes = new Map();
    }
    renderVault();
    return;
  }
  if (vault.rootKey !== vkey(settings.vaultRoot) || vault.state === 'none') vaultLoadRoot();
}

async function vaultLoadRoot() {
  const root = vNorm(settings.vaultRoot);
  const gen = ++vault.loadGen;
  vault.rootKey = vkey(root);
  vault.state = 'loading';
  renderVault();
  let kind = null;
  try {
    [kind] = await invoke('cmd_vault_kinds', { root: null, paths: [root] });
  } catch (e) {
    kind = null;
  }
  if (gen !== vault.loadGen) return;
  if (kind === 'link') {
    // The Vault never follows links, its own folder included: choose the real folder instead.
    vault.state = 'linkroot';
    vault.root = null;
    renderVault();
    return;
  }
  if (kind !== 'dir') {
    // Kept as it is: the drive may come back (a network share, a USB stick).
    vault.state = 'unavailable';
    vault.root = null;
    renderVault();
    return;
  }
  vault.nodes = new Map();
  const rn = vNode(root, basename(root.replace(/\\$/, '')) || root, true, -1);
  vault.nodes.set(rn.key, rn);
  vault.root = rn;
  vault.state = 'ok';
  await vaultLoadChildren(rn);
  if (gen !== vault.loadGen) return;
  renderVault();
  await vaultRestoreExpanded(rn, gen);
  if (gen !== vault.loadGen) return;
  if (vault.selKey && !vault.nodes.has(vault.selKey)) vault.selKey = null;
  renderVault();
  vaultCheckBookmarks();
}

/** Reads one folder. Nodes that have gone are forgotten; the ones still there keep their state. */
async function vaultLoadChildren(node) {
  node.loading = true;
  let res;
  try {
    res = await vinvoke('cmd_vault_list', { path: node.path });
  } catch (e) {
    node.loading = false;
    node.error = String(e).replace(/^LINKROOT:/, '');
    if (node.children) for (const k of node.children) vaultForget(k);
    node.children = [];
    node.truncated = false;
    return false;
  }
  node.loading = false;
  node.error = '';
  const old = node.children;
  node.children = res.entries.map((en) => {
    const k = vkey(en.path);
    let n = vault.nodes.get(k);
    if (!n || n.dir !== !!en.dir) {
      if (n) vaultForget(k);
      n = vNode(en.path, en.name, en.dir, node.depth + 1);
      vault.nodes.set(k, n);
    } else {
      n.name = en.name;
      n.path = vNorm(en.path);
      n.depth = node.depth + 1;
    }
    n.link = !!en.link;
    return k;
  });
  if (old) {
    const now = new Set(node.children);
    for (const k of old) if (!now.has(k)) vaultForget(k);
  }
  node.truncated = !!res.truncated;
  node.listErrors = res.errors || 0;
  node.firstError = res.first_error || '';
  return true;
}

function vaultForget(key) {
  const n = vault.nodes.get(key);
  if (!n) return;
  vault.nodes.delete(key);
  if (n.children) for (const k of n.children) vaultForget(k);
}

/** Opens again the folders that were open (they are read only when their parent is shown open). */
async function vaultRestoreExpanded(node, gen) {
  if (!node.children) return;
  const open = node.children.map((k) => vault.nodes.get(k)).filter((c) => c && c.dir && !c.link && vault.expanded.has(c.key));
  await Promise.all(
    open.map(async (c) => {
      if (c.children === null) await vaultLoadChildren(c);
      if (gen !== vault.loadGen) return;
      await vaultRestoreExpanded(c, gen);
    })
  );
}

/** Reads the open folders again, keeping the open folders and the selection that still exist. */
async function vaultRefresh() {
  if (!settings.vaultRoot) return;
  if (vault.state !== 'ok' || vault.rootKey !== vkey(settings.vaultRoot)) return vaultLoadRoot();
  const gen = vault.loadGen;
  let kind = null;
  try {
    [kind] = await invoke('cmd_vault_kinds', { root: null, paths: [vault.root.path] });
  } catch (e) {
    kind = null;
  }
  if (gen !== vault.loadGen) return;
  if (kind !== 'dir') return vaultLoadRoot();
  const walk = async (n) => {
    if (!(await vaultLoadChildren(n)) || gen !== vault.loadGen) return;
    await Promise.all(
      n.children
        .map((k) => vault.nodes.get(k))
        .filter((c) => c && c.dir && !c.link && vault.expanded.has(c.key))
        .map((c) => walk(c))
    );
  };
  await walk(vault.root);
  if (gen !== vault.loadGen) return;
  // A remembered open folder whose parent was read and no longer lists it has gone.
  let pruned = false;
  for (const k of [...vault.expanded.keys()]) {
    const parent = vault.nodes.get(vkey(vParent(k)));
    if (parent && parent.children && !parent.children.includes(k)) {
      vault.expanded.delete(k);
      pruned = true;
    }
  }
  if (pruned) vaultSaveExpanded();
  if (vault.selKey && !vault.nodes.has(vault.selKey)) vault.selKey = null;
  renderVault();
  vaultCheckBookmarks();
}

/** Reads one folder again (after a change made here), if it has been read before. */
async function vaultReloadDir(dirPath) {
  if (vault.state !== 'ok') return;
  const n = vault.nodes.get(vkey(dirPath));
  if (!n || n.children === null) return;
  await vaultLoadChildren(n);
  await vaultRestoreExpanded(n, vault.loadGen);
  renderVault();
}

function vaultSaveExpanded() {
  while (vault.expanded.size > VAULT_MAX_EXPANDED) vault.expanded.delete(vault.expanded.keys().next().value);
  settings.vaultExpanded = [...vault.expanded.values()];
  scheduleSessionSave();
}

async function vaultSetExpanded(node, open) {
  if (!node || !node.dir) return;
  if (open && node.link) {
    showToast('"' + node.name + '" is a link: the Vault doesn’t open links. Use Show in system explorer to see where it points.', 4000);
    return;
  }
  if (open) {
    vault.expanded.delete(node.key);
    vault.expanded.set(node.key, node.path);
    vaultSaveExpanded();
    // A read already under way is not started again. When it ends, the row shows whatever the
    // user chose meanwhile: a folder closed while its contents were still loading stays closed.
    if (node.children === null && !node.loading) {
      node.loading = true;
      renderVault();
      await vaultLoadChildren(node);
      if (vault.expanded.has(node.key)) await vaultRestoreExpanded(node, vault.loadGen);
    }
  } else {
    vault.expanded.delete(node.key);
    vaultSaveExpanded();
  }
  renderVault();
}

function vaultFlatten() {
  const rows = [];
  const show = !!settings.vaultShowHidden;
  const walk = (n, dim) => {
    if (vault.edit && vault.edit.kind !== 'rename' && vault.edit.parentKey === n.key) rows.push({ kind: 'new', depth: n.depth + 1 });
    if (n.loading && !n.children) rows.push({ kind: 'note', depth: n.depth + 1, text: 'Loading...' });
    if (n.error) rows.push({ kind: 'note', error: true, depth: n.depth + 1, text: n.error });
    if (!n.children) return;
    for (const k of n.children) {
      const c = vault.nodes.get(k);
      if (!c) continue;
      const hid = vaultIsHiddenFolder(c) || vaultIsHiddenFile(c);
      if (hid && !show) continue;
      rows.push({ kind: 'node', key: k, depth: c.depth, dim: dim || hid });
      if (c.dir && !c.link && vault.expanded.has(k)) walk(c, dim || hid);
    }
    if (n.truncated) rows.push({ kind: 'note', depth: n.depth + 1, text: 'Only the first 20,000 items are listed.' });
    if (n.listErrors)
      rows.push({ kind: 'note', error: true, depth: n.depth + 1, text: n.listErrors + (n.listErrors === 1 ? ' item' : ' items') + ' could not be read' + (n.firstError ? ': ' + n.firstError : '.') });
    if (n === vault.root && !n.children.length && !n.error && !(vault.edit && vault.edit.parentKey === n.key))
      rows.push({ kind: 'note', depth: 0, text: 'This folder is empty.' });
  };
  if (vault.root) walk(vault.root, false);
  vault.rows = rows;
}

/* Folder icons are the packaged images ui/icons/folder-closed.svg and folder-open.svg, kept byte
 * for byte as supplied. They are drawn as a CSS mask (styles.css, .vault-folder), never put into the
 * page as markup, so their shape comes from the file and their colour from the theme. */
const VAULT_ICON_FILE =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path d="M3.5 1.5h6l3 3v10h-9z" fill="none" stroke="currentColor" stroke-width="1.1" stroke-linejoin="round"/><path d="M9.5 1.5v3h3M5.5 8h5M5.5 10.5h5" fill="none" stroke="currentColor" stroke-width="1.1"/></svg>';

/** Gives an icon span its picture: a folder (closed or open) or a file. */
function vaultSetIcon(ico, dir, open) {
  if (dir) {
    ico.textContent = '';
    ico.classList.add('vault-folder');
    ico.classList.toggle('open', !!open);
    ico.dataset.icon = open ? 'folder-open' : 'folder-closed';
  } else ico.innerHTML = VAULT_ICON_FILE;
}

function vaultActiveKey() {
  const d = typeof getActive === 'function' ? getActive() : null;
  return d && d.path ? vkey(d.path) : '';
}

/** One row of the tree (or of the Bookmarks list). */
function vaultRowEl(node, depth, opts = {}) {
  const row = document.createElement('div');
  row.className = 'vault-row' + (node.dir ? ' dir' : '') + (node.link ? ' link' : '');
  row.dataset.key = node.key;
  row.setAttribute('role', 'treeitem');
  row.style.paddingLeft = 4 + depth * 14 + 'px';
  const chev = document.createElement('span');
  chev.className = 'vault-chev';
  if (node.dir && !opts.flat && !node.link) {
    const open = vault.expanded.has(node.key);
    chev.textContent = open ? '▾' : '▸';
    row.setAttribute('aria-expanded', open ? 'true' : 'false');
  }
  const ico = document.createElement('span');
  ico.className = 'vault-ico';
  vaultSetIcon(ico, node.dir, node.dir && !opts.flat && !node.link && vault.expanded.has(node.key));
  row.append(chev, ico);
  if (vault.edit && vault.edit.kind === 'rename' && vault.edit.key === node.key && !opts.flat) {
    row.append(vault.edit.input);
  } else {
    const name = document.createElement('span');
    name.className = 'vault-name';
    name.textContent = node.name;
    row.append(name);
  }
  if (node.link) {
    const lk = document.createElement('span');
    lk.className = 'vault-link-badge';
    lk.textContent = '↗';
    lk.setAttribute('aria-label', 'link');
    row.append(lk);
    row.setAttribute('aria-description', 'link, not followed');
  }
  row.title = node.link ? node.path + '\n(a link: the Vault does not follow it)' : node.path;
  return row;
}

function renderVault() {
  if (!vault.inited) return;
  const body = document.getElementById('vault-body');
  const q = document.getElementById('vault-query');
  q.disabled = vault.state !== 'ok';
  document.getElementById('nav-tab-vault').title = (settings.vaultRoot ? 'Vault: ' + settings.vaultRoot : 'Vault: choose a folder of notes') + ' (Ctrl+Shift+J)';
  if (vault.state !== 'ok') {
    vaultRenderState(body);
    vaultRenderBookmarks();
    return;
  }
  vaultFlatten();
  if (!body._spacer) {
    body.replaceChildren();
    const spacer = document.createElement('div');
    spacer.className = 'vault-spacer';
    spacer.style.position = 'relative';
    const inner = document.createElement('div');
    inner.className = 'vault-rows';
    spacer.append(inner);
    body.append(spacer);
    body._spacer = spacer;
    body._inner = inner;
  }
  body._spacer.style.height = vault.rows.length * VAULT_ROW_H + 'px';
  vaultRenderWindow();
  vaultRenderBookmarks();
}

/** Builds only the rows in view (plus a margin), so a folder of thousands of files stays quick. */
function vaultRenderWindow() {
  const body = document.getElementById('vault-body');
  if (!body || !body._inner || vault.state !== 'ok') return;
  const h = body.clientHeight || 600;
  const first = Math.max(0, Math.floor(body.scrollTop / VAULT_ROW_H) - 10);
  const last = Math.min(vault.rows.length, Math.ceil((body.scrollTop + h) / VAULT_ROW_H) + 10);
  const active = vaultActiveKey();
  const frag = document.createDocumentFragment();
  for (let i = first; i < last; i++) {
    const r = vault.rows[i];
    let el;
    if (r.kind === 'node') {
      const n = vault.nodes.get(r.key);
      el = vaultRowEl(n, r.depth);
      if (r.dim) {
        el.classList.add('vault-hidden');
        if (vaultIsHiddenFolder(n)) el.title = 'Hidden folder (shown because Show Hidden Folders is on)';
        else if (vaultIsHiddenFile(n)) el.title = 'Hidden file (shown because Show Hidden Folders is on)';
      }
      if (n.key === vault.selKey) {
        el.classList.add('selected');
        el.setAttribute('aria-selected', 'true');
      }
      if (!n.dir && n.key === active) el.classList.add('active-file');
      if (vault.drag && vault.drag.active && vault.drag.key === n.key) el.classList.add('dragging');
      if (vault.drag && vault.drag.targetKey === n.key) el.classList.add(vault.drag.valid ? 'drop-target' : 'drop-invalid');
      if (vault.extTarget === n.key) el.classList.add('drop-target');
    } else if (r.kind === 'new') {
      el = document.createElement('div');
      el.className = 'vault-row' + (vault.edit.kind === 'folder' ? ' dir' : '');
      el.style.paddingLeft = 4 + r.depth * 14 + 'px';
      const chev = document.createElement('span');
      chev.className = 'vault-chev';
      const ico = document.createElement('span');
      ico.className = 'vault-ico';
      vaultSetIcon(ico, vault.edit.kind === 'folder', false);
      el.append(chev, ico, vault.edit.input);
    } else {
      el = document.createElement('div');
      el.className = 'vault-row vault-note' + (r.error ? ' error' : '');
      el.style.paddingLeft = 24 + r.depth * 14 + 'px';
      el.textContent = r.text;
      el.title = r.text;
    }
    el.style.height = VAULT_ROW_H + 'px';
    frag.append(el);
  }
  const editFocused = vault.edit && document.activeElement === vault.edit.input;
  vault.rendering = true;
  try {
    body._inner.style.transform = 'translateY(' + first * VAULT_ROW_H + 'px)';
    body._inner.replaceChildren(frag);
  } finally {
    vault.rendering = false;
  }
  if (editFocused && vault.edit && vault.edit.input.isConnected) vault.edit.input.focus({ preventScroll: true });
}

/** No folder chosen, the folder can't be reached, or it is being read. */
function vaultRenderState(body) {
  body._spacer = null;
  body._inner = null;
  const box = document.createElement('div');
  box.className = 'vault-empty';
  const p = (text, cls) => {
    const el = document.createElement('p');
    if (cls) el.className = cls;
    el.textContent = text;
    box.append(el);
    return el;
  };
  const btn = (label, fn, primary) => {
    const b = document.createElement('button');
    b.type = 'button';
    b.textContent = label;
    if (primary) b.className = 'primary';
    b.addEventListener('click', fn);
    box.append(b);
    return b;
  };
  if (vault.state === 'loading') {
    p('Reading the folder...');
  } else if (vault.state === 'unavailable') {
    p('Vault folder unavailable', 'vault-empty-title');
    p('This folder can\u2019t be reached right now:');
    p(settings.vaultRoot, 'vault-empty-path');
    btn('Retry', () => vaultLoadRoot(), true).id = 'vault-retry';
    btn('Change Folder...', () => vaultChooseRoot()).id = 'vault-change';
    btn('Disable Vault', () => vaultDisable()).id = 'vault-disable';
  } else if (vault.state === 'linkroot') {
    p('The Vault folder is a link', 'vault-empty-title');
    p('This folder is a junction or symbolic link, and the Vault never follows links:');
    p(settings.vaultRoot, 'vault-empty-path');
    p('Choose the real folder it points to instead. Nothing in it has been read or changed.');
    btn('Change Folder...', () => vaultChooseRoot(), true).id = 'vault-change';
    btn('Disable Vault', () => vaultDisable()).id = 'vault-disable';
  } else {
    p('Vault', 'vault-empty-title');
    p('No folder selected.');
    p('Pick a folder of notes to browse, search and organise it here. Nothing in it changes until you do something.');
    btn('Choose Vault Folder', () => vaultChooseRoot(), true).id = 'vault-choose';
  }
  body.replaceChildren(box);
  if (vault.search.active) vaultClearSearch();
}

async function vaultChooseRoot() {
  let picked;
  try {
    picked = await dialogApi.open({ directory: true, multiple: false, title: 'Choose Vault Folder', defaultPath: settings.vaultRoot || undefined });
  } catch (e) {
    picked = null;
  }
  if (!picked) return;
  vaultSetRoot(Array.isArray(picked) ? picked[0] : picked);
}

function vaultSetRoot(path) {
  const p = vNorm(path);
  if (vkey(p) !== vkey(settings.vaultRoot || '')) {
    vault.expanded = new Map();
    settings.vaultExpanded = [];
    vault.selKey = null;
    vault.scope = null;
    vaultUpdateScope();
  }
  settings.vaultRoot = p;
  scheduleSessionSave();
  vault.state = 'none';
  if (vault.search.active) vaultClearSearch();
  vaultLoadRoot();
}

function vaultDisable() {
  settings.vaultRoot = '';
  vault.loadGen++;
  vault.state = 'none';
  vault.root = null;
  vault.rootKey = '';
  vault.nodes = new Map();
  scheduleSessionSave();
  renderVault();
}

/* ---------- selection and keyboard ---------- */

function vaultSelect(key, { scroll = true } = {}) {
  vault.selKey = key;
  if (scroll) vaultScrollToKey(key);
  vaultRenderWindow();
}

function vaultScrollToKey(key) {
  const body = document.getElementById('vault-body');
  const i = vault.rows.findIndex((r) => r.kind === 'node' && r.key === key);
  if (i < 0 || !body) return;
  const top = i * VAULT_ROW_H;
  if (top < body.scrollTop) body.scrollTop = top;
  else if (top + VAULT_ROW_H > body.scrollTop + body.clientHeight) body.scrollTop = top + VAULT_ROW_H - body.clientHeight;
}

function vaultSelectedNode() {
  return vault.selKey ? vault.nodes.get(vault.selKey) : null;
}

function vaultParentNode(n) {
  return vault.nodes.get(vkey(vParent(n.path))) || vault.root;
}

function vaultKeydown(e) {
  if (vault.state !== 'ok' || e.target !== e.currentTarget) return;
  const nodeRows = vault.rows.filter((r) => r.kind === 'node');
  const idx = nodeRows.findIndex((r) => r.key === vault.selKey);
  const n = vaultSelectedNode();
  const noMods = !e.ctrlKey && !e.altKey && !e.metaKey;
  let handled = true;
  if (e.key === 'ArrowDown' && noMods) {
    const next = nodeRows[Math.min(nodeRows.length - 1, idx + 1)];
    if (next) vaultSelect(next.key);
  } else if (e.key === 'ArrowUp' && noMods) {
    const prev = nodeRows[Math.max(0, idx < 0 ? 0 : idx - 1)];
    if (prev) vaultSelect(prev.key);
  } else if (e.key === 'Home' && noMods) {
    if (nodeRows[0]) vaultSelect(nodeRows[0].key);
  } else if (e.key === 'End' && noMods) {
    if (nodeRows.length) vaultSelect(nodeRows[nodeRows.length - 1].key);
  } else if (e.key === 'ArrowRight' && noMods && n) {
    if (n.dir && !vault.expanded.has(n.key)) vaultSetExpanded(n, true);
    else if (n.dir && n.children && n.children.length) vaultSelect(n.children[0]);
  } else if (e.key === 'ArrowLeft' && noMods && n) {
    if (n.dir && vault.expanded.has(n.key)) vaultSetExpanded(n, false);
    else {
      const p = vaultParentNode(n);
      if (p && p !== vault.root) vaultSelect(p.key);
    }
  } else if (e.key === 'Enter' && noMods && n) {
    if (n.dir) vaultSetExpanded(n, !vault.expanded.has(n.key));
    else vaultOpenNode(n);
  } else if (e.key === 'F2' && noMods && n) {
    vaultStartRename(n);
  } else if (e.key === 'Delete' && noMods && !e.shiftKey && n) {
    vaultDelete(n);
  } else if ((e.key === 'ContextMenu' || (e.key === 'F10' && e.shiftKey)) && !e.ctrlKey && !e.altKey) {
    const row = n && document.querySelector('#vault-body .vault-row[data-key="' + CSS.escape(n.key) + '"]');
    const r = (row || e.currentTarget).getBoundingClientRect();
    if (n) vaultShowMenu(n, r.left + 24, r.bottom);
    else vaultShowRootMenu(r.left + 24, r.top + 24);
  } else handled = false;
  if (handled) {
    e.preventDefault();
    e.stopPropagation();
  }
}

/* ---------- inline names: rename, new note, new folder ---------- */

function vaultMakeInput(value, onCommit) {
  const input = document.createElement('input');
  input.type = 'text';
  input.className = 'vault-rename';
  input.spellcheck = false;
  input.value = value;
  const stop = (e) => e.stopPropagation();
  input.addEventListener('mousedown', stop);
  input.addEventListener('click', stop);
  input.addEventListener('dblclick', stop);
  input.addEventListener('contextmenu', stop);
  input.addEventListener('keydown', (e) => {
    e.stopPropagation(); // F2, Delete, arrows ... belong to the text box here
    if (e.key === 'Enter') {
      e.preventDefault();
      onCommit(input.value);
    } else if (e.key === 'Escape') {
      e.preventDefault();
      vaultEndEdit(true);
    }
  });
  input.addEventListener('blur', () => {
    if (vault.rendering) return;
    // Clicking elsewhere commits the name. Decided a moment later: re-drawing the tree moves the box
    // (a blur that is not the user's), and an error dialog takes the focus while it is shown.
    setTimeout(() => {
      if (!vault.edit || vault.edit.input !== input || vault.edit.busy || !input.isConnected) return;
      if (document.activeElement === input || document.getElementById('save-ask').contains(document.activeElement)) return;
      onCommit(input.value);
    }, 0);
  });
  return input;
}

function vaultEndEdit(refocus) {
  vault.edit = null;
  renderVault();
  if (refocus) document.getElementById('vault-body').focus({ preventScroll: true });
}

function vaultFocusEdit(selectStem) {
  const input = vault.edit && vault.edit.input;
  if (!input) return;
  vaultRenderWindow();
  input.focus();
  const dot = input.value.lastIndexOf('.');
  if (selectStem && dot > 0) input.setSelectionRange(0, dot);
  else input.select();
}

function vaultStartRename(n) {
  if (!n || n === vault.root) return;
  if (vault.search.active) vaultClearSearch();
  const input = vaultMakeInput(n.name, (v) => vaultCommitRename(n, v));
  vault.edit = { kind: 'rename', key: n.key, input, busy: false };
  vault.selKey = n.key;
  renderVault();
  vaultScrollToKey(n.key);
  vaultFocusEdit(!n.dir);
}

async function vaultCommitRename(n, value) {
  const edit = vault.edit;
  const name = value.trim();
  if (!edit || edit.busy) return;
  if (!name || name === n.name) return vaultEndEdit(true);
  edit.busy = true;
  let newPath;
  try {
    newPath = await vaultMutate(async () => {
      const p = await vinvoke('cmd_vault_rename', { path: n.path, name });
      await vaultRetarget(n.path, p);
      return p;
    });
  } catch (e) {
    await appMessage(String(e), { title: 'Rename', kind: 'error' });
    edit.busy = false;
    if (vault.edit === edit) vaultFocusEdit(!n.dir);
    return;
  }
  vault.edit = null;
  await vaultReloadDir(vParent(newPath));
  vaultSelect(vkey(newPath));
  document.getElementById('vault-body').focus({ preventScroll: true });
}

async function vaultNewItem(dirNode, kind) {
  if (!dirNode || !dirNode.dir || vault.state !== 'ok') return;
  if (vault.search.active) vaultClearSearch();
  if (dirNode !== vault.root && !vault.expanded.has(dirNode.key)) await vaultSetExpanded(dirNode, true);
  const input = vaultMakeInput(kind === 'note' ? 'Untitled.md' : 'New folder', (v) => vaultCommitNew(dirNode, kind, v));
  vault.edit = { kind, parentKey: dirNode.key, input, busy: false };
  renderVault();
  const i = vault.rows.findIndex((r) => r.kind === 'new');
  const body = document.getElementById('vault-body');
  if (i >= 0 && (i * VAULT_ROW_H < body.scrollTop || (i + 1) * VAULT_ROW_H > body.scrollTop + body.clientHeight)) body.scrollTop = Math.max(0, i * VAULT_ROW_H - 40);
  vaultFocusEdit(kind === 'note');
}

async function vaultCommitNew(dirNode, kind, value) {
  const edit = vault.edit;
  const name = value.trim();
  if (!edit || edit.busy) return;
  if (!name) return vaultEndEdit(true);
  edit.busy = true;
  let path;
  try {
    path = await vaultMutate(() => vinvoke(kind === 'note' ? 'cmd_vault_create_note' : 'cmd_vault_create_folder', { dir: dirNode.path, name }));
  } catch (e) {
    await appMessage(String(e), { title: kind === 'note' ? 'New Note' : 'New Folder', kind: 'error' });
    edit.busy = false;
    if (vault.edit === edit) vaultFocusEdit(kind === 'note');
    return;
  }
  vault.edit = null;
  await vaultReloadDir(dirNode.path);
  vaultSelect(vkey(path));
  if (kind === 'note') await vaultOpenFile(path, { title: 'New Note' });
  else document.getElementById('vault-body').focus({ preventScroll: true });
}

/* ---------- changes on disk, and the open documents they touch ---------- */

/** Runs a filesystem change while the "changed by another program" check is held off, so the
 * check never sees a file half-way through a rename or move. */
async function vaultMutate(fn) {
  for (let i = 0; i < 30 && diskCheckBusy; i++) await new Promise((r) => setTimeout(r, 100));
  const took = !diskCheckBusy;
  if (took) diskCheckBusy = true;
  try {
    return await fn();
  } finally {
    if (took) diskCheckBusy = false;
  }
}

/** After `from` was renamed or moved to `to`: tabs (with any unsaved edits), Recent Files, closed
 * tabs, bookmarks, open folders, the selection and the search scope all follow it. */
async function vaultRetarget(from, to, only) {
  // `only(oldPath)`: after a partial move, just the items that really left the old place follow.
  const rt = only ? (p, f, t) => (p && only(p) ? retargetPath(p, f, t) : null) : retargetPath;
  const touched = [];
  const active = getActive();
  let activeLangChanged = false;
  for (const d of docs) {
    const np = rt(d.path, from, to);
    if (np === null) continue;
    d.path = np;
    d.missing = false;
    if (!d.langOverride) {
      const lang = langForPath(np);
      if (lang !== d.lang) {
        d.lang = lang;
        if (d === active) activeLangChanged = true;
      }
    }
    touched.push(d);
  }
  let recentChanged = false;
  recentFiles = recentFiles.map((p) => {
    const np = rt(p, from, to);
    if (np !== null) recentChanged = true;
    return np === null ? p : np;
  });
  if (recentChanged) pushRecentMenu();
  for (const t of closedTabs) {
    const np = t && rt(t.path, from, to);
    if (np) t.path = np;
  }
  let bmChanged = false;
  for (const b of settings.vaultBookmarks) {
    const np = rt(b.path, from, to);
    if (np !== null) {
      b.path = np;
      bmChanged = true;
    }
  }
  const exp = new Map();
  for (const [k, p] of vault.expanded) {
    const np = rt(p, from, to);
    if (np === null) exp.set(k, p);
    else exp.set(vkey(np), np);
  }
  vault.expanded = exp;
  vaultSaveExpanded();
  if (vault.selKey) {
    const np = rt(vault.selKey, from, to);
    if (np !== null) vault.selKey = vkey(np);
  }
  if (vault.scope) {
    const np = rt(vault.scope.path, from, to);
    if (np !== null) {
      vault.scope = { path: np, name: basename(np) };
      vaultUpdateScope();
    }
  }
  if (!only) vaultForget(vkey(from));
  if (touched.length) {
    // Same file, new name: keep the stored size/time so it isn't taken for an outside change.
    try {
      const st = await invoke('cmd_file_stat', { paths: touched.map((d) => d.path) });
      touched.forEach((d, i) => {
        if (st[i] && d.disk && st[i].size === d.disk.size) setDiskStat(d, st[i]);
      });
    } catch (e) {
      /* the next check compares again */
    }
    if (activeLangChanged) {
      saveDocView(active);
      loadActiveDocIntoPanes();
    }
    renderTabs();
    updateStatusBar();
    updateDiskNotice();
  }
  if (bmChanged) vaultRenderBookmarks();
  scheduleSessionSave();
}

/** After a move: open tabs, Recent Files, closed tabs, bookmarks and the tree follow only what
 * really left the old place. "moved": everything follows. "copied" (the original could not be
 * removed): nothing follows, the tabs stay on the original. "partial": each path follows only if
 * it is gone from the old place; the rest stays where it still is. */
async function vaultFollowMove(src, r) {
  if (r.outcome === 'moved' || !r.outcome) return vaultRetarget(src, r.path);
  if (r.outcome !== 'partial') return;
  const cands = new Set();
  const add = (p) => {
    if (p && isUnder(p, src)) cands.add(vNorm(p));
  };
  docs.forEach((d) => add(d.path));
  recentFiles.forEach(add);
  closedTabs.forEach((t) => t && add(t.path));
  settings.vaultBookmarks.forEach((b) => add(b.path));
  for (const p of vault.expanded.values()) add(p);
  if (vault.scope) add(vault.scope.path);
  const list = [...cands];
  let kinds = [];
  try {
    kinds = list.length ? await invoke('cmd_vault_kinds', { root: null, paths: list }) : [];
  } catch (e) {
    return; // unsure what is where: nothing follows, nothing is lost
  }
  const gone = new Set(list.filter((p, i) => !kinds[i]).map(vkey));
  await vaultRetarget(src, r.path, (p) => gone.has(vkey(p)));
}

async function vaultCopy(n) {
  if (n.link) return showToast('Links are not copied: the Vault never follows links.', 3000);
  vaultStatus('Copying "' + n.name + '"...');
  let res;
  try {
    res = await vaultMutate(() => vinvoke('cmd_vault_copy', { src: n.path, destDir: vParent(n.path) }));
  } catch (e) {
    vaultStatus('');
    await appMessage(String(e), { title: 'Make a Copy', kind: 'error' });
    return;
  }
  vaultStatus('');
  await vaultReloadDir(vParent(res.path));
  vaultSelect(vkey(res.path));
  showToast('Copied as "' + basename(res.path) + '"');
  await vaultReportOp(res, 'Make a Copy');
}

async function vaultReportOp(res, title) {
  const notes = [];
  if (res.skipped) notes.push(res.skipped + (res.skipped === 1 ? ' link was' : ' links were') + ' left out (links are not followed).');
  if (res.streams) notes.push(res.streams + (res.streams === 1 ? ' alternate data stream was' : ' alternate data streams were') + ' left out (extra hidden data attached to a file, such as a "downloaded from the internet" mark).');
  if (res.warning) notes.push(res.warning);
  if (res.outcome === 'copied' && title.startsWith('Move')) notes.push('Open tabs still show the original. Nothing was lost: you can delete one of the two copies yourself.');
  if (res.outcome === 'partial') notes.push('Open tabs for files that were moved now show the new place; the others still show the old place. Unsaved changes are kept in every tab.');
  if (notes.length) await appMessage(notes.join('\n\n'), { title, kind: 'warning' });
}

async function vaultMovePrompt(n) {
  let dest;
  try {
    dest = await dialogApi.open({ directory: true, multiple: false, title: 'Move "' + n.name + '" to', defaultPath: settings.vaultRoot || vParent(n.path) });
  } catch (e) {
    dest = null;
  }
  if (!dest) return;
  await vaultMove(n.path, Array.isArray(dest) ? dest[0] : dest, n.dir ? 'Move Folder' : 'Move File');
}

/** Moves a file or folder into destDir. Asks before giving it a new name when the name is taken. */
async function vaultMove(src, destDir, title = 'Move') {
  const name = basename(src);
  let keepBoth = false;
  for (;;) {
    try {
      if (vault.search.running) vaultStopSearch();
      const res = await vaultMutate(async () => {
        const r = await vinvoke('cmd_vault_move', { src, destDir, keepBoth });
        await vaultFollowMove(src, r);
        return r;
      });
      await vaultReloadDir(vParent(src));
      await vaultReloadDir(destDir);
      if (res.outcome === 'moved' && vault.nodes.has(vkey(res.path))) vaultSelect(vkey(res.path));
      const where = '"' + (basename(vNorm(destDir).replace(/\\$/, '')) || destDir) + '"';
      if (res.outcome === 'moved') showToast('Moved "' + name + '" to ' + where);
      else if (res.outcome === 'copied') showToast('Copied "' + name + '" to ' + where + ': the original is still in its place', 4000);
      else showToast('Moved "' + name + '" to ' + where + ' only in part: see the message', 4000);
      await vaultReportOp(res, title);
      return true;
    } catch (e) {
      const msg = String(e);
      if (msg.startsWith('EXISTS:') && !keepBoth) {
        const ans = await showAppDialog({
          title,
          kind: 'question',
          text: '"' + msg.slice(7) + '" already exists in\n' + vNorm(destDir) + '\n\nNothing will be overwritten. Keep both? The one you are moving gets a new name ending in "copy".',
          buttons: [
            { answer: 'both', label: 'Keep both', key: 'k', primary: true },
            { answer: 'cancel', label: 'Cancel' },
          ],
          escape: 'cancel',
        });
        if (ans !== 'both') return false;
        keepBoth = true;
        continue;
      }
      await appMessage(msg, { title, kind: 'error' });
      return false;
    }
  }
}

/** Removes a link itself. What it points to is never touched (the Rust side checks it is still a link). */
async function vaultRemoveLink(n) {
  const ans = await showAppDialog({
    title: 'Remove Link',
    kind: 'warning',
    text:
      'Remove this link?\n\n' + n.path +
      '\n\nOnly the link itself is removed. ' + (n.dir ? 'The folder it points to, and everything in it, are' : 'The file it points to is') + ' not touched. A link does not go to the Recycle Bin.',
    buttons: [
      { answer: 'remove', label: 'Remove link', key: 'r', primary: true },
      { answer: 'cancel', label: 'Cancel' },
    ],
    escape: 'cancel',
  });
  if (ans !== 'remove') return;
  let how;
  try {
    how = await vaultMutate(() => vinvoke('cmd_vault_delete', { path: n.path, permanent: false }));
  } catch (e) {
    if (String(e) !== 'CANCELLED') await appMessage(String(e), { title: 'Remove Link', kind: 'error' });
    return;
  }
  if (vault.selKey === n.key) vault.selKey = null;
  await vaultReloadDir(vParent(n.path));
  vaultCheckBookmarks();
  showToast(how === 'unlinked' ? 'Removed the link "' + n.name + '"' : 'Done');
}

async function vaultDelete(n) {
  if (!n || n === vault.root) return;
  if (n.link) return vaultRemoveLink(n);
  const affected = docs.filter((d) => d.path && isUnder(d.path, n.path));
  const dirty = affected.filter((d) => d.dirty);
  let text = n.dir ? 'Delete this folder and everything in it?\n\n' + n.path : 'Delete this file?\n\n' + n.path;
  text += '\n\nIt goes to the Recycle Bin, where you can restore it.';
  if (dirty.length)
    text +=
      '\n\nThese open tabs have unsaved changes. They stay open with your text, marked as deleted, so you can still save them:\n' +
      dirty.map((d) => '  ' + tabTitle(d)).join('\n');
  const title = n.dir ? 'Delete Folder' : 'Delete File';
  const ans = await showAppDialog({
    title,
    kind: 'warning',
    text,
    buttons: [
      { answer: 'recycle', label: 'Move to Recycle Bin', key: 'm', primary: true },
      { answer: 'cancel', label: 'Cancel' },
    ],
    escape: 'cancel',
  });
  if (ans !== 'recycle') return;
  let how;
  try {
    how = await vaultMutate(() => vinvoke('cmd_vault_delete', { path: n.path, permanent: false }));
  } catch (e) {
    const msg = String(e);
    if (msg === 'CANCELLED') return;
    if (msg !== 'NO_RECYCLE') {
      await appMessage(msg, { title, kind: 'error' });
      return;
    }
    const again = await showAppDialog({
      title,
      kind: 'warning',
      text:
        'This drive has no Recycle Bin (a network or removable drive), so it can only be deleted permanently. It cannot be recovered.' +
        (n.dir ? ' Everything in the folder is deleted too.' : '') +
        '\n\n' +
        n.path +
        '\n\nDelete it permanently?',
      buttons: [
        { answer: 'cancel', label: 'Cancel', primary: true },
        { answer: 'permanent', label: 'Delete permanently', key: 'd' },
      ],
      escape: 'cancel',
    });
    if (again !== 'permanent') return;
    try {
      how = await vaultMutate(() => vinvoke('cmd_vault_delete', { path: n.path, permanent: true }));
    } catch (e2) {
      if (String(e2) !== 'CANCELLED') await appMessage(String(e2), { title, kind: 'error' });
      return;
    }
  }
  // Tabs without unsaved changes close; the others keep their text as unsaved.
  for (const d of affected) {
    if (!docs.includes(d)) continue;
    if (d.dirty) {
      d.missing = true;
      d.conflict = null;
      d.savedContent = null;
      markDirty(d);
    } else removeDoc(d.id);
  }
  renderTabs();
  updateDiskNotice();
  for (const k of [...vault.expanded.keys()]) if (isUnder(k, n.path)) vault.expanded.delete(k);
  vaultSaveExpanded();
  if (vault.selKey && isUnder(vault.selKey, n.path)) vault.selKey = null;
  if (vault.scope && isUnder(vault.scope.path, n.path)) vaultSetScope(null);
  await vaultReloadDir(vParent(n.path));
  vaultCheckBookmarks();
  showToast(how === 'deleted' ? 'Deleted "' + n.name + '"' : how === 'unlinked' ? 'Removed the link "' + n.name + '"' : 'Moved "' + n.name + '" to the Recycle Bin');
}

/** Appends one whole file to the end of another, in the editor; nothing is saved by itself. */
async function vaultMerge(n) {
  let other;
  try {
    other = await dialogApi.open({ multiple: false, title: 'Merge "' + n.name + '" with', defaultPath: vParent(n.path) });
  } catch (e) {
    other = null;
  }
  if (!other) return;
  const b = vNorm(Array.isArray(other) ? other[0] : other);
  const a = n.path;
  if (samePath(a, b)) {
    await appMessage('Pick a different file to merge with.', { title: 'Merge Files', kind: 'info' });
    return;
  }
  const ans = await showAppDialog({
    title: 'Merge Files',
    kind: 'question',
    text:
      'A: ' + a + '\nB: ' + b +
      '\n\nWhich file receives the combined text? The other one is added to its end, starting on a new line.' +
      '\n\nThe result opens in a tab and is not saved until you save it. The file added is not changed.',
    buttons: [
      { answer: 'a', label: 'Add B to the end of A', primary: true },
      { answer: 'b', label: 'Add A to the end of B' },
      { answer: 'cancel', label: 'Cancel' },
    ],
    escape: 'cancel',
  });
  if (ans !== 'a' && ans !== 'b') return;
  const [target, source] = ans === 'a' ? [a, b] : [b, a];
  // The source as shown in its tab if it is open (that is what you see), else as on disk.
  let srcText;
  const open = docs.find((d) => d.path && samePath(d.path, source));
  if (open) srcText = open.content;
  else {
    try {
      const data = await vaultReadFile(source);
      srcText = normalizeEol(data.content).text;
    } catch (e) {
      await appMessage('Could not read "' + basename(source) + '":\n' + e, { title: 'Merge Files', kind: 'error' });
      return;
    }
  }
  const doc = await vaultOpenFile(target, { title: 'Merge Files' });
  if (!doc) return;
  const end = doc.content.length;
  const sep = end && !doc.content.endsWith('\n') ? '\n' : '';
  applyEdit(doc, end, end, sep + srcText);
  revealRange(doc, end + sep.length, end + sep.length, true);
  await appMessage('"' + basename(source) + '" was added to the end of "' + basename(target) + '". Review it, then save (Ctrl+S): nothing has been saved yet.', {
    title: 'Merge Files',
    kind: 'info',
  });
}

async function vaultReveal(path) {
  try {
    await invoke('cmd_vault_reveal', { path });
  } catch (e) {
    await appMessage(String(e), { title: 'Show in System Explorer', kind: 'error' });
  }
}

function vaultCopyText(text, what) {
  clipboard.writeText(text).then(
    () => showToast(what + ' copied'),
    () => showToast('Could not copy')
  );
}

function vaultCopyPathMenu(path) {
  const inVault = !!settings.vaultRoot && isUnder(path, settings.vaultRoot);
  return [
    { label: 'Copy absolute path', action: () => vaultCopyText(vNorm(path), 'Path') },
    { label: 'Copy path relative to Vault', disabled: !inVault, action: () => vaultCopyText(relToRoot(path), 'Relative path') },
    { label: 'Copy filename', action: () => vaultCopyText(basename(vNorm(path).replace(/\\$/, '')), 'Name') },
  ];
}

/* ---------- context menus ---------- */

const VAULT_LINK_NOTE = 'The Vault never follows links (junctions and symbolic links).';

/**
 * Opens a file from the Vault tree, Vault search, a Vault bookmark or a merge. An open tab for the
 * path is reused without reading anything. Otherwise the file is read by cmd_vault_open_file, which
 * opens it once, checks on that handle that it is inside the Vault (and inside `scope`, the folder
 * a search was limited to) and reached without any link, and reads it through the same handle. If
 * the check fails (moved, deleted, or a folder on the way was replaced by a link) nothing is
 * opened, the open tabs stay as they were and the reason is shown. File > Open, Recent Files, drag
 * from Windows and files passed on the command line still use openPath's ordinary reader.
 */
async function vaultOpenFile(path, { scope = null, title = 'Vault' } = {}) {
  if (docs.find((d) => d.path && samePath(d.path, path))) return openPath(path);
  let data;
  try {
    data = await vaultReadFile(path, scope);
  } catch (e) {
    await appMessage('Could not open "' + basename(path) + '":\n' + e, { title, kind: 'error' });
    return null;
  }
  return openPath(path, { data });
}

/** The checked read behind vaultOpenFile (throws the reason as a string). */
function vaultReadFile(path, scope = null) {
  if (!settings.vaultRoot) return Promise.reject('No Vault folder is set.');
  return vinvoke('cmd_vault_open_file', { path: vNorm(path), scope: scope ? vNorm(scope) : null });
}

/** Opens a file row; a link is not followed. */
function vaultOpenNode(n) {
  if (n.link) {
    showToast('"' + n.name + '" is a link: the Vault doesn’t open links. ' + 'Use Show in system explorer to see where it points.', 4000);
    return null;
  }
  return vaultOpenFile(n.path);
}

/** A link row: only what acts on the link itself, never on what it points to. */
function vaultShowLinkMenu(n, x, y) {
  const off = { disabled: true, title: VAULT_LINK_NOTE };
  showContextMenu(x, y, [
    { label: n.dir ? 'Linked folder (not followed)' : 'Linked file (not followed)', disabled: true },
    'sep',
    { label: 'Move link to...', action: () => vaultMovePrompt(n) },
    { label: 'Copy path', submenu: vaultCopyPathMenu(n.path) },
    { label: 'Show in system explorer', action: () => vaultReveal(n.path) },
    'sep',
    Object.assign({ label: 'Search in folder', icon: '⌕' }, off),
    Object.assign({ label: 'Bookmark...', icon: '☆' }, off),
    'sep',
    { label: 'Rename link', gesture: 'F2', action: () => vaultStartRename(n) },
    { label: 'Remove link', icon: '✕', gesture: 'Del', action: () => vaultRemoveLink(n) },
  ]);
}

function vaultShowMenu(n, x, y) {
  if (n === vault.root) return vaultShowRootMenu(x, y);
  if (n.link) return vaultShowLinkMenu(n, x, y);
  const marked = vaultIsBookmarked(n.path);
  const bm = { label: marked ? 'Remove bookmark' : 'Bookmark...', icon: marked ? '★' : '☆', action: () => vaultToggleBookmark(n.path, n.dir) };
  const items = n.dir
    ? [
        { label: 'New note', icon: '+', action: () => vaultNewItem(n, 'note') },
        { label: 'New folder', action: () => vaultNewItem(n, 'folder') },
        'sep',
        { label: 'Make a copy', action: () => vaultCopy(n) },
        { label: 'Move folder to...', action: () => vaultMovePrompt(n) },
        { label: 'Search in folder', icon: '⌕', action: () => vaultSearchIn(n) },
        bm,
        { label: 'Copy path', submenu: vaultCopyPathMenu(n.path) },
        'sep',
        { label: 'Show in system explorer', action: () => vaultReveal(n.path) },
        'sep',
        vaultHideMenuItem(n),
        vaultShowHiddenMenuItem(),
        'sep',
        { label: 'Rename...', gesture: 'F2', action: () => vaultStartRename(n) },
        { label: 'Delete', icon: '✕', gesture: 'Del', action: () => vaultDelete(n) },
      ]
    : [
        { label: 'Open in new tab', action: () => vaultOpenFile(n.path) },
        { label: 'Open to the left', action: () => vaultOpenLeft(n.path) },
        ...(typeof aiAttachVaultFile === 'function' && aiChat.on ? [{ label: 'Attach to AI chat', action: () => aiAttachVaultFile(n.path) }] : []),
        'sep',
        { label: 'Make a copy', action: () => vaultCopy(n) },
        { label: 'Move file to...', action: () => vaultMovePrompt(n) },
        bm,
        { label: 'Merge entire file with...', action: () => vaultMerge(n) },
        { label: 'Copy path', submenu: vaultCopyPathMenu(n.path) },
        'sep',
        { label: 'Show in system explorer', action: () => vaultReveal(n.path) },
        'sep',
        vaultHideFileMenuItem(n),
        vaultShowHiddenMenuItem(),
        'sep',
        { label: 'Rename', gesture: 'F2', action: () => vaultStartRename(n) },
        { label: 'Delete', icon: '✕', gesture: 'Del', action: () => vaultDelete(n) },
      ];
  showContextMenu(x, y, items);
}

/** The menu for the empty part of the tree: the Vault folder itself. */
function vaultShowRootMenu(x, y) {
  const r = vault.root;
  const items = [];
  if (r) {
    items.push(
      { label: 'New note', icon: '+', action: () => vaultNewItem(r, 'note') },
      { label: 'New folder', action: () => vaultNewItem(r, 'folder') },
      'sep',
      { label: 'Show in system explorer', action: () => vaultReveal(r.path) },
      { label: 'Copy path', submenu: vaultCopyPathMenu(r.path) },
      { label: 'Refresh', icon: '⟳', action: () => vaultRefresh() },
      vaultShowHiddenMenuItem(),
      'sep'
    );
  }
  items.push({ label: settings.vaultRoot ? 'Change Vault Folder...' : 'Choose Vault Folder...', action: () => vaultChooseRoot() });
  if (settings.vaultRoot) items.push({ label: 'Close Vault', action: () => vaultDisable() });
  showContextMenu(x, y, items);
}

/** Opens in progress through Open to the left, by file key, so two quick requests make one tab. */
const vaultOpeningLeft = new Map();

/**
 * Open to the left: opens a file (or finds its tab, by the usual same-file rule) and puts the tab
 * first among the unpinned tabs, i.e. at index 0 when nothing is pinned, otherwise just after the
 * last pinned tab. A tab that is pinned stays where it is. The tab is activated through the
 * normal path and the keyboard goes to its editor; the split layout is not touched. When the file
 * cannot be opened, openPath reports it and the tab order and selection stay as they were.
 */
function vaultOpenLeft(path, scope = null) {
  const k = vkey(path);
  if (vaultOpeningLeft.has(k)) return vaultOpeningLeft.get(k);
  const job = (async () => {
    const doc = await vaultOpenFile(path, { scope });
    if (!doc || !docs.includes(doc)) return null;
    if (!doc.pinned) {
      const rest = docs.filter((d) => d !== doc);
      let at = 0;
      rest.forEach((d, i) => {
        if (d.pinned) at = i + 1;
      });
      rest.splice(at, 0, doc);
      docs.splice(0, docs.length, ...rest);
    }
    if (activeId !== doc.id) setActiveTab(doc.id);
    renderTabs();
    scheduleSessionSave();
    focusActivePane();
    return doc;
  })();
  vaultOpeningLeft.set(k, job);
  job.finally(() => vaultOpeningLeft.delete(k));
  return job;
}

/* ---------- mouse in the tree ---------- */

function vaultRowFromEvent(e) {
  const row = e.target.closest && e.target.closest('#vault-body .vault-row[data-key]');
  return row ? vault.nodes.get(row.dataset.key) : null;
}

function wireVaultTree() {
  const body = document.getElementById('vault-body');
  body.addEventListener('scroll', () => vaultRenderWindow(), { passive: true });
  body.addEventListener('keydown', vaultKeydown);
  body.addEventListener('click', (e) => {
    const n = vaultRowFromEvent(e);
    if (!n) return;
    vault.selKey = n.key;
    if (n.dir) {
      // One primary click anywhere on a folder row (the disclosure arrow included) toggles it
      // once. This is the only toggle for mouse clicks; there is no separate arrow handler and
      // double-click does not toggle again. A link folder is not opened (vaultSetExpanded says why).
      if (e.button === 0 && !n.link && !e.target.closest('input')) vaultSetExpanded(n, !vault.expanded.has(n.key));
      else vaultRenderWindow();
    } else {
      vaultRenderWindow();
      vaultOpenNode(n);
    }
  });
  body.addEventListener('contextmenu', (e) => {
    e.preventDefault();
    e.stopPropagation();
    if (vault.state !== 'ok') return;
    const n = vaultRowFromEvent(e);
    if (n) {
      vault.selKey = n.key;
      vaultRenderWindow();
      vaultShowMenu(n, e.clientX, e.clientY);
    } else vaultShowRootMenu(e.clientX, e.clientY);
  });
  body.addEventListener('mousedown', (e) => {
    if (e.button !== 0 || e.target.closest('input')) return;
    const n = vaultRowFromEvent(e);
    if (n) vault.drag = { key: n.key, x: e.clientX, y: e.clientY, active: false, targetKey: null, valid: false, open: false };
  });
  window.addEventListener('mousemove', vaultDragMove, true);
  window.addEventListener('mouseup', vaultDragEnd, true);
  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && vault.drag && vault.drag.active) {
      e.preventDefault();
      e.stopPropagation();
      vaultDragCleanup();
    }
  }, true);
}

/* ---------- dragging inside the window (a small pointer controller, not HTML5 drag) ---------- */

/** What is under the pointer: a folder to move into, the editor / tab strip to open in, or nothing. */
function vaultDragTarget(x, y) {
  const d = vault.drag;
  const src = vault.nodes.get(d.key);
  const el = document.elementFromPoint(x, y);
  if (!el || !src) return { kind: 'none' };
  const row = el.closest('#vault-body .vault-row[data-key]');
  const inBody = el.closest('#vault-body');
  if (row || inBody) {
    let dest = row ? vault.nodes.get(row.dataset.key) : vault.root;
    if (dest && (!dest.dir || dest.link)) dest = vaultParentNode(dest); // links are never drop targets
    if (!dest) return { kind: 'none' };
    const valid = !isUnder(dest.path, src.path) && vkey(vParent(src.path)) !== dest.key;
    return { kind: 'folder', dest, valid };
  }
  if (!src.dir && !src.link && (el.closest('#workspace') || el.closest('#tabbar'))) return { kind: 'open', el: el.closest('#workspace') || el.closest('#tabbar') };
  return { kind: 'none' };
}

function vaultDragMove(e) {
  const d = vault.drag;
  if (!d) return;
  if (!d.active) {
    if (Math.abs(e.clientX - d.x) + Math.abs(e.clientY - d.y) < 6) return;
    const src = vault.nodes.get(d.key);
    if (!src) {
      vault.drag = null;
      return;
    }
    d.active = true;
    hideContextMenu();
    document.body.classList.add('vault-dragging');
    const ghost = document.createElement('div');
    ghost.className = 'vault-drag-ghost';
    ghost.textContent = (src.dir ? '\u{1F4C1} ' : '') + src.name;
    document.body.append(ghost);
    d.ghost = ghost;
  }
  e.preventDefault();
  d.ghost.style.left = e.clientX + 12 + 'px';
  d.ghost.style.top = e.clientY + 8 + 'px';
  const t = vaultDragTarget(e.clientX, e.clientY);
  d.target = t;
  const tk = t.kind === 'folder' && t.dest !== vault.root ? t.dest.key : null;
  if (tk !== d.targetKey || d.valid !== !!t.valid) {
    d.targetKey = tk;
    d.valid = !!t.valid;
    vaultRenderWindow();
  }
  document.body.classList.toggle('vault-drop-no', t.kind === 'none' || (t.kind === 'folder' && !t.valid));
  document.getElementById('workspace').classList.toggle('vault-drop-open', t.kind === 'open' && t.el.id === 'workspace');
  document.getElementById('tabbar').classList.toggle('vault-drop-open', t.kind === 'open' && t.el.id === 'tabbar');
  const body = document.getElementById('vault-body');
  const r = body.getBoundingClientRect();
  if (t.kind === 'folder') {
    if (e.clientY < r.top + 20) body.scrollTop -= 10;
    else if (e.clientY > r.bottom - 20) body.scrollTop += 10;
  }
}

function vaultDragCleanup() {
  const d = vault.drag;
  vault.drag = null;
  if (!d || !d.active) return d;
  if (d.ghost) d.ghost.remove();
  document.body.classList.remove('vault-dragging', 'vault-drop-no');
  document.getElementById('workspace').classList.remove('vault-drop-open');
  document.getElementById('tabbar').classList.remove('vault-drop-open');
  vaultRenderWindow();
  return d;
}

function vaultDragEnd() {
  const d = vaultDragCleanup();
  if (!d || !d.active) return;
  // The click that ends the drag must not count as a click on a row.
  const eat = (ev) => ev.stopPropagation();
  window.addEventListener('click', eat, true);
  setTimeout(() => window.removeEventListener('click', eat, true), 0);
  const src = vault.nodes.get(d.key);
  const t = d.target;
  if (!src || !t) return;
  if (t.kind === 'open') vaultOpenFile(src.path);
  else if (t.kind === 'folder') {
    if (t.valid) vaultMove(src.path, t.dest.path, src.dir ? 'Move Folder' : 'Move File');
    else if (vkey(vParent(src.path)) === t.dest.key) showToast('"' + src.name + '" is already in that folder');
    else showToast('A folder can\u2019t be moved into itself');
  }
}

/* ---------- files dropped from Windows Explorer ---------- */

/** The Vault folder under a native drop position (physical pixels), or null when not over the Vault. */
function vaultExternalTargetAt(pos) {
  if (!pos || !settings.navOpen || settings.navView !== 'vault' || vault.state !== 'ok') return null;
  const dpr = window.devicePixelRatio || 1;
  const els = document.elementsFromPoint(pos.x / dpr, pos.y / dpr);
  const vEl = document.getElementById('vault');
  if (!els.some((el) => vEl.contains(el))) return null;
  if (vault.search.active) return vault.scope ? { path: vault.scope.path, key: vkey(vault.scope.path) } : vault.root;
  const rowEl = els.find((el) => el.closest && el.closest('#vault-body .vault-row[data-key]'));
  let dest = rowEl ? vault.nodes.get(rowEl.closest('.vault-row[data-key]').dataset.key) : vault.root;
  if (dest && (!dest.dir || dest.link)) dest = vaultParentNode(dest); // links are never drop targets
  return dest || vault.root;
}

/** drag-enter / drag-over: true when the drop would land in the Vault (the "open" overlay is then hidden). */
function vaultExternalDragOver(payload) {
  const dest = vaultExternalTargetAt(payload && payload.position);
  const key = dest && dest !== vault.root ? dest.key : null;
  if (key !== vault.extTarget) {
    vault.extTarget = key;
    vaultRenderWindow();
  }
  return !!dest;
}

function vaultExternalDragEnd() {
  if (vault.extTarget !== null) {
    vault.extTarget = null;
    vaultRenderWindow();
  }
}

/** drop: copies the files into the Vault folder under the pointer. False when not over the Vault. */
async function vaultExternalDrop(payload) {
  const dest = vaultExternalTargetAt(payload && payload.position);
  vaultExternalDragEnd();
  if (!dest) return false;
  const paths = (payload && payload.paths) || [];
  if (!paths.length) return true;
  const failed = [];
  const renamed = [];
  const notes = [];
  let done = 0;
  vaultStatus('Copying ' + paths.length + (paths.length === 1 ? ' item' : ' items') + '...');
  for (const p of paths) {
    try {
      const res = await vaultMutate(() => vinvoke('cmd_vault_copy', { src: p, destDir: dest.path }));
      done++;
      if (basename(res.path) !== basename(vNorm(p))) renamed.push(basename(vNorm(p)) + ' \u2192 ' + basename(res.path));
      if (res.skipped || res.warning) notes.push(basename(vNorm(p)) + ': ' + (res.warning || res.skipped + ' links left out'));
    } catch (e) {
      failed.push(basename(vNorm(p)) + ': ' + e);
    }
  }
  vaultStatus('');
  const node = vault.nodes.get(vkey(dest.path));
  if (node && node !== vault.root && !vault.expanded.has(node.key)) await vaultSetExpanded(node, true);
  await vaultReloadDir(dest.path);
  if (done) showToast('Copied ' + done + (done === 1 ? ' item' : ' items') + ' into "' + (basename(dest.path.replace(/\\$/, '')) || dest.path) + '"', 3000);
  const parts = [];
  if (renamed.length) parts.push('A file of the same name was already there, so these got a new name:\n' + renamed.join('\n'));
  if (notes.length) parts.push(notes.join('\n'));
  if (failed.length) parts.push('Not copied:\n' + failed.join('\n'));
  if (parts.length) await appMessage(parts.join('\n\n'), { title: 'Copy into Vault', kind: failed.length ? 'error' : 'info' });
  return true;
}

/* ---------- search ---------- */

function vaultStatus(text, isError) {
  const el = document.getElementById('vault-status');
  el.textContent = text || '';
  el.classList.toggle('hidden', !text);
  el.classList.toggle('error', !!isError);
  el.classList.remove('incomplete', 'compact');
}

function vaultUpdateModeButtons() {
  for (const b of document.querySelectorAll('#vault .vault-mode button')) {
    const on = b.dataset.mode === settings.vaultSearchMode;
    b.classList.toggle('active', on);
    b.setAttribute('aria-checked', on ? 'true' : 'false');
  }
  const contents = settings.vaultSearchMode === 'contents';
  document.getElementById('vault-query').placeholder = contents ? 'Search inside notes (Enter)...' : 'Search notes...';
  vaultUpdateGoButton();
}

/** The Search button: shown in Contents, and in Names while the box holds a property query. */
function vaultUpdateGoButton() {
  const k = vault.qkind && vault.qkind.q === document.getElementById('vault-query').value.trim() ? vault.qkind.r.kind : 'plain';
  const propsQuery = k === 'props' || k === 'error';
  const go = document.getElementById('vault-search-go');
  go.classList.toggle('hidden', settings.vaultSearchMode !== 'contents' && !propsQuery);
  go.title = propsQuery ? 'Search saved Markdown properties (Enter)' : 'Search inside the files (Enter)';
}

// v2.1.9: kept short. The full rules (lists, quoting, phrases, \:, limits) are in Help > Vault.
const VAULT_PROPS_HELP = 'Search filenames, contents or Properties. Example: tags:unicodes. Press Enter to search.';

/**
 * What the search box holds: { kind: 'empty' | 'plain' | 'props' | 'error', message?, filters?, phrase? }.
 * The Rust side decides (the same parser the search uses; it reads nothing). A query with no colon or
 * quote can only be plain text, so it is answered here without asking.
 */
function vaultClassifyNow(q) {
  if (!q) return { kind: 'empty' };
  if (!/[:"]/.test(q) && q.length <= 1000) return { kind: 'plain' };
  if (vault.qkind && vault.qkind.q === q) return vault.qkind.r;
  return null;
}

async function vaultClassify(q) {
  const now = vaultClassifyNow(q);
  if (now) return now;
  let r;
  try {
    r = await invoke('cmd_vault_parse_query', { query: q });
  } catch (e) {
    r = { kind: 'error', message: String(e) };
  }
  vault.qkind = { q, r };
  return r;
}

/** A note about the text in the box (press Enter / why it can't run). Late redraws of the previous
 *  results keep it until a search runs or the box is cleared. */
function vaultPendingNote(text, isError, title) {
  vault.pendingNote = { text, isError: !!isError, title: title || '' };
  vaultStatus(text, isError);
  document.getElementById('vault-status').title = title || '';
}

function vaultDescribeFilters(r) {
  return (r.filters || []).map(([k, v]) => k + ' = ' + (v === '' ? '(empty)' : v)).join(', ');
}

/**
 * Called when the query, the folder or the mode changes (not Enter): plain text searches as before
 * (Names as you type, Contents on Enter); a property query or a bad one never runs by itself.
 */
async function vaultQueryChanged(immediate) {
  const box = document.getElementById('vault-query');
  const q = box.value.trim();
  const seq = ++vault.qseq;
  // Plain text is answered at once (the old order of events); only a colon or quote asks Rust.
  let r = vaultClassifyNow(q);
  if (!r) {
    r = await vaultClassify(q);
    // Typed on, changed again or a search started meanwhile: that newer step wins.
    if (seq !== vault.qseq || box.value.trim() !== q) return;
  }
  vault.qkind = { q, r };
  vaultUpdateGoButton();
  clearTimeout(vault.searchTimer);
  vault.searchTimer = null;
  if (r.kind === 'props' || r.kind === 'error') {
    vaultStopSearch();
    if (vault.search.active && vault.search.done) vault.search.stale = true;
    if (r.kind === 'error') vaultPendingNote(r.message || 'This search can’t be run.', true, VAULT_PROPS_HELP);
    else {
      const ph = r.phrase ? (settings.vaultSearchMode === 'contents' ? ', with “' + r.phrase + '” in the note text' : ', with “' + r.phrase + '” in the file name') : '';
      vaultPendingNote('Press Enter to search saved Markdown properties (' + (settings.vaultSearchMode === 'contents' ? 'Contents' : 'Names') + '): ' + vaultDescribeFilters(r) + ph, false, VAULT_PROPS_HELP);
    }
    return;
  }
  vault.pendingNote = null;
  document.getElementById('vault-status').title = '';
  if (settings.vaultSearchMode === 'contents') vaultContentsPending();
  else if (r.kind === 'empty' || immediate) vaultRunSearch();
  else
    vault.searchTimer = setTimeout(() => {
      if (box.value.trim() === q) vaultRunSearch();
    }, VAULT_SEARCH_DELAY);
}

function vaultUpdateScope() {
  const chip = document.getElementById('vault-scope');
  chip.classList.toggle('hidden', !vault.scope);
  if (vault.scope) {
    document.getElementById('vault-scope-name').textContent = vault.scope.name;
    chip.title = 'Searching in ' + vault.scope.path;
  }
}

function vaultSetScope(scope) {
  vault.scope = scope;
  vaultUpdateScope();
  if (!document.getElementById('vault-query').value.trim()) return;
  vaultQueryChanged(true);
}

function vaultSearchIn(n) {
  vaultSetScope({ path: n.path, name: n.name });
  const q = document.getElementById('vault-query');
  q.focus();
  q.select();
}

function vaultClearSearch() {
  const q = document.getElementById('vault-query');
  q.value = '';
  document.getElementById('vault-query-clear').classList.add('hidden');
  clearTimeout(vault.searchTimer);
  vaultStopSearch();
  vault.pendingNote = null;
  vault.search.active = false;
  vault.search.hits = [];
  document.getElementById('vault-results').classList.add('hidden');
  document.getElementById('vault-results').replaceChildren();
  document.getElementById('vault-body').classList.remove('hidden');
  vaultStatus('');
  vaultRenderWindow();
}

function vaultStopSearch() {
  const old = vault.search.gen;
  vault.search.gen++; // later batches of the old search are ignored
  if (vault.search.running) invoke('cmd_vault_search_cancel', { gen: old }).catch(() => {});
  vault.search.running = false;
}

/** Contents mode: typing only says to press Enter; nothing reads the disk until then. */
function vaultContentsPending() {
  const q = document.getElementById('vault-query').value.trim();
  vaultStopSearch();
  if (!q) {
    vault.pendingNote = null;
    if (vault.search.active) vaultClearSearch();
    else vaultStatus('');
    return;
  }
  if (vault.search.active && vault.search.done) vault.search.stale = true;
  vaultPendingNote('Press Enter to search inside the files for “' + q + '”');
}

async function vaultRunSearch() {
  clearTimeout(vault.searchTimer);
  vault.searchTimer = null;
  const query = document.getElementById('vault-query').value.trim();
  vaultStopSearch();
  if (!query || vault.state !== 'ok') {
    if (vault.search.active) vaultClearSearch();
    return;
  }
  const gen = vault.search.gen;
  vault.pendingNote = null;
  vault.qseq++; // a query check still waiting for its answer must not stop this search
  const mode = settings.vaultSearchMode === 'contents' ? 'contents' : 'names';
  Object.assign(vault.search, { active: true, running: true, query, mode, hits: [], done: null, error: '', sel: null, stale: false, detailsOpen: false });
  document.getElementById('vault-body').classList.add('hidden');
  document.getElementById('vault-results').classList.remove('hidden');
  vaultStatus('Searching...');
  vaultRenderResults();
  const scope = vault.scope ? vault.scope.path : vault.root.path;
  // Results are opened only inside the folder this search looked in (see vaultOpenFile).
  vault.search.scope = scope;
  try {
    const hide = !settings.vaultShowHidden;
    const done = await vinvoke('cmd_vault_search', { scope, query, mode, gen, hidden: hide ? settings.vaultHidden : [], hideDots: hide && !!settings.vaultHideDots, hiddenFiles: hide ? settings.vaultHiddenFiles || [] : [] });
    if (gen !== vault.search.gen) return;
    vault.search.done = done;
    if (done && done.query_error) vault.search.error = done.error || 'This search can’t be run.';
  } catch (e) {
    if (gen !== vault.search.gen) return;
    vault.search.error = String(e);
  }
  vault.search.running = false;
  vaultRenderResults();
}

function vaultOnSearchBatch(payload) {
  if (!payload || payload.gen !== vault.search.gen || !vault.search.active) return;
  vault.search.hits.push(...(payload.hits || []));
  if (!vault.resultsQueued) {
    vault.resultsQueued = true;
    requestAnimationFrame(() => {
      vault.resultsQueued = false;
      vaultRenderResults();
    });
  }
}

/** Why a finished search may be incomplete, in words (empty when it looked at everything). */
function vaultSearchGaps(d, mode) {
  const out = [];
  const many = (n, one, more) => n + ' ' + (n === 1 ? one : more);
  if (d.result_limited) out.push(mode === 'contents' ? 'stopped at the first ' + (d.hits_limit || 300) + ' files with matches: type more to narrow it down' : 'stopped at the first 500 matches: type more to narrow it down');
  if (d.visit_limited) out.push('stopped after looking at ' + d.visited.toLocaleString() + ' files and folders (the most one search looks at)');
  if (d.dir_limited) out.push(many(d.dir_limited, 'folder has', 'folders have') + ' more than ' + (d.limit_list || 20000).toLocaleString() + ' items: only the first ones were searched');
  if (d.too_big) out.push(many(d.too_big, 'file is', 'files are') + ' bigger than ' + Math.round((d.limit_file_bytes || 20971520) / 1048576) + ' MB and ' + (d.too_big === 1 ? 'was' : 'were') + ' not searched inside');
  if (d.not_text) out.push(many(d.not_text, 'file is', 'files are') + ' not text and ' + (d.not_text === 1 ? 'was' : 'were') + ' left out');
  if (d.links) out.push(many(d.links, 'link was', 'links were') + ' not followed');
  if (d.bad_names) out.push(many(d.bad_names, 'name', 'names') + ' could not be read and ' + (d.bad_names === 1 ? 'was' : 'were') + ' left out');
  if (d.errors) out.push(many(d.errors, 'item', 'items') + ' could not be read' + (d.first_error ? ' (' + d.first_error + ')' : ''));
  if (d.meta_invalid) out.push(many(d.meta_invalid, 'note has', 'notes have') + ' Properties that could not be read and ' + (d.meta_invalid === 1 ? 'was' : 'were') + ' left out' + (d.meta_first ? ' (' + d.meta_first + ')' : ''));
  if (d.prop_stop === 'time') out.push('stopped after ' + Math.round((d.limit_prop_ms || 60000) / 1000) + ' seconds (the longest one property search runs)');
  else if (d.prop_stop === 'bytes') out.push('stopped after reading ' + Math.round((d.limit_prop_bytes || 536870912) / 1048576) + ' MB of notes (the most one property search reads)');
  return out;
}

/** The same gaps as vaultSearchGaps, each as a few words for the one-line warning (v2.1.9). */
function vaultSearchGapLabels(d, mode) {
  const out = [];
  const many = (n, one, more) => n.toLocaleString() + ' ' + (n === 1 ? one : more);
  if (d.result_limited) out.push('first ' + (mode === 'contents' ? d.hits_limit || 300 : 500) + ' shown');
  if (d.visit_limited) out.push('scan limit reached');
  if (d.dir_limited) out.push(many(d.dir_limited, 'large folder', 'large folders') + ' cut short');
  if (d.too_big) out.push(many(d.too_big, 'file', 'files') + ' too large');
  if (d.not_text) out.push(many(d.not_text, 'file', 'files') + ' not text');
  if (d.links) out.push(many(d.links, 'link', 'links') + ' skipped');
  if (d.bad_names) out.push(many(d.bad_names, 'name', 'names') + ' unreadable');
  if (d.errors) out.push(many(d.errors, 'read error', 'read errors'));
  if (d.meta_invalid) out.push(d.meta_invalid.toLocaleString() + ' unreadable');
  if (d.prop_stop === 'time') out.push('time limit reached');
  else if (d.prop_stop === 'bytes') out.push('size limit reached');
  return out;
}

/**
 * A finished property search, compact (v2.1.9): "3 notes found · 48 scanned", and when something was
 * left out one warning line ("Partial results · 24 links skipped · 10 unreadable") that opens to the
 * full reasons, paths included. Text only (textContent), never markup from a note or the query.
 */
function vaultRenderPropsStatus(st, s, d, gaps, labels) {
  const n = s.hits.length;
  let t;
  if (d.cancelled) t = 'Search stopped' + (n ? ' · ' + n.toLocaleString() + (n === 1 ? ' note' : ' notes') + ' found' : '');
  else if (n) t = n.toLocaleString() + (n === 1 ? ' note' : ' notes') + ' found';
  else t = gaps.length ? 'No notes found in what was searched' : 'No notes found'; // never a flat "none" when incomplete
  if (d.searched != null) t += ' · ' + d.searched.toLocaleString() + ' scanned';
  const line = document.createElement('span');
  line.className = 'vault-status-line';
  line.textContent = t;
  const where = vault.scope ? 'the folder' : 'the Vault';
  const r = vault.qkind && vault.qkind.q === s.query && vault.qkind.r.kind === 'props' ? vault.qkind.r : null;
  if (!gaps.length && !d.cancelled) line.title = 'Every Markdown note in ' + where + (s.mode === 'contents' || !(r && r.phrase) ? '' : ' with the phrase in its name') + ' was checked.';
  else line.title = t;
  st.replaceChildren(line);
  st.classList.remove('hidden', 'error', 'incomplete');
  st.classList.add('compact');
  if (!gaps.length) return;
  st.classList.add('incomplete');
  const more = document.createElement('details');
  more.className = 'vault-status-more';
  more.open = !!s.detailsOpen;
  const sum = document.createElement('summary');
  sum.textContent = ['Partial results', ...labels].join(' · ');
  sum.title = 'Show what was left out';
  const list = document.createElement('ul');
  for (const g of gaps) {
    const li = document.createElement('li');
    li.textContent = g.charAt(0).toUpperCase() + g.slice(1) + '.';
    list.append(li);
  }
  more.append(sum, list);
  more.addEventListener('toggle', () => {
    s.detailsOpen = more.open;
  });
  st.append(more);
}

function vaultResultItems() {
  return [...document.querySelectorAll('#vault-results .vault-hit, #vault-results .vault-line')];
}

function vaultResultKey(el) {
  return el.dataset.j != null ? el.dataset.i + ':' + el.dataset.j : el.dataset.i;
}

/** Marks the chosen result (aria-activedescendant); the focus itself never moves when batches arrive. */
function vaultSelectResult(key, scroll) {
  const box = document.getElementById('vault-results');
  vault.search.sel = key;
  let chosen = null;
  for (const el of vaultResultItems()) {
    const on = vaultResultKey(el) === key;
    el.classList.toggle('selected', on);
    el.setAttribute('aria-selected', on ? 'true' : 'false');
    if (on) chosen = el;
  }
  if (chosen) {
    box.setAttribute('aria-activedescendant', chosen.id);
    if (scroll) chosen.scrollIntoView({ block: 'nearest' });
  } else box.removeAttribute('aria-activedescendant');
}

function vaultActivateResult(el) {
  const h = vault.search.hits[+el.dataset.i];
  if (!h) return;
  if (el.classList.contains('vault-line')) {
    const ln = h.lines[+el.dataset.j];
    vaultOpenAt(h.path, ln.line, ln.col, ln.hit.length, ln.hit);
  } else if (h.link) showToast('"' + h.name + '" is a link: the Vault doesn’t follow links.', 3000);
  else if (h.dir) vaultRevealInTree(h.path);
  else if (vault.search.mode === 'contents' && h.lines && h.lines[0]) vaultOpenAt(h.path, h.lines[0].line, h.lines[0].col, h.lines[0].hit.length, h.lines[0].hit);
  else vaultOpenResult(h.path);
}

/** Opens a search result, only inside the folder that search looked in. */
function vaultOpenResult(path) {
  return vaultOpenFile(path, { scope: vault.search.scope || null, title: 'Vault Search' });
}

function vaultResultsKeydown(e) {
  const items = vaultResultItems();
  const q = document.getElementById('vault-query');
  const i = items.findIndex((el) => vaultResultKey(el) === vault.search.sel);
  const go = (k) => {
    const el = items[Math.max(0, Math.min(items.length - 1, k))];
    if (el) vaultSelectResult(vaultResultKey(el), true);
  };
  let handled = true;
  if (e.key === 'ArrowDown') go(i < 0 ? 0 : i + 1);
  else if (e.key === 'ArrowUp') {
    if (i <= 0) q.focus();
    else go(i - 1);
  } else if (e.key === 'Home') go(0);
  else if (e.key === 'End') go(items.length - 1);
  else if (e.key === 'PageDown') go((i < 0 ? 0 : i) + 10);
  else if (e.key === 'PageUp') go((i < 0 ? 0 : i) - 10);
  else if (e.key === 'Enter') {
    if (i >= 0) vaultActivateResult(items[i]);
  } else if (e.key === 'Escape') q.focus();
  else handled = false;
  if (handled) {
    e.preventDefault();
    e.stopPropagation();
  }
}

function vaultRenderResults() {
  const s = vault.search;
  const box = document.getElementById('vault-results');
  if (!s.active) return;
  const frag = document.createDocumentFragment();
  s.hits.forEach((h, i) => {
    const head = document.createElement('div');
    head.className = 'vault-hit' + (h.dir ? ' dir' : '') + (h.link ? ' link' : '');
    head.dataset.i = i;
    head.id = 'vault-r-' + i;
    head.setAttribute('role', 'option');
    head.title = h.link ? h.path + '\n(a link: not followed)' : h.path;
    const ico = document.createElement('span');
    ico.className = 'vault-ico';
    vaultSetIcon(ico, h.dir, false);
    const name = document.createElement('span');
    name.className = 'vault-name';
    name.textContent = h.name;
    const sub = document.createElement('span');
    sub.className = 'vault-sub';
    sub.textContent = relToRoot(vParent(h.path)) || '';
    head.append(ico, name, sub);
    if (s.mode === 'contents' && h.count) {
      const c = document.createElement('span');
      c.className = 'vault-hit-count';
      c.textContent = String(h.count);
      head.append(c);
    }
    frag.append(head);
    if (s.mode !== 'contents') return;
    (h.lines || []).forEach((ln, j) => {
      const row = document.createElement('div');
      row.className = 'vault-line';
      row.dataset.i = i;
      row.dataset.j = j;
      row.id = 'vault-r-' + i + '-' + j;
      row.setAttribute('role', 'option');
      const num = document.createElement('span');
      num.className = 'vault-ln';
      num.textContent = ln.line + ':';
      const snip = document.createElement('span');
      snip.className = 'vault-snip';
      const mark = document.createElement('mark');
      mark.textContent = ln.hit;
      snip.append(document.createTextNode(ln.before), mark, document.createTextNode(ln.after));
      row.append(num, snip);
      row.title = 'Line ' + ln.line;
      frag.append(row);
    });
    const more = (h.count || 0) - (h.lines || []).length;
    if (more > 0) {
      const m = document.createElement('div');
      m.className = 'vault-more';
      m.textContent = '+' + more + ' more in this file';
      frag.append(m);
    }
  });
  box.replaceChildren(frag);
  // Re-drawing keeps the chosen result (and never moves the focus).
  if (s.sel != null) vaultSelectResult(s.sel, false);
  // The line under the search box: progress, then what was found and what was left out.
  const st = document.getElementById('vault-status');
  const pn = vault.pendingNote;
  if (pn) {
    vaultStatus(pn.text, pn.isError);
    st.title = pn.title;
    return;
  }
  st.title = '';
  if (s.error) {
    vaultStatus(s.error.replace(/^LINKROOT:/, ''), true);
    if (s.done && s.done.query_error) st.title = VAULT_PROPS_HELP;
    return;
  }
  if (s.running) return vaultStatus('Searching... ' + (s.hits.length ? s.hits.length + (s.mode === 'contents' ? ' files' : ' found') : ''));
  const d = s.done || {};
  const n = s.hits.length;
  const gaps = vaultSearchGaps(d, s.mode);
  const incomplete = !!(d.truncated || d.result_limited || d.visit_limited || d.dir_limited || d.too_big || d.not_text || d.links || d.bad_names || d.errors || d.cancelled || d.meta_invalid || d.prop_stop);
  if (d.props) {
    // A property query: one short line; anything left out is a warning line that opens to the
    // details (never "every note" unless nothing was left out).
    vaultRenderPropsStatus(st, s, d, gaps, vaultSearchGapLabels(d, s.mode));
    st.title = VAULT_PROPS_HELP;
    return;
  }
  let text;
  if (d.cancelled) text = 'Search stopped.';
  else if (n) text = s.mode === 'contents' ? n + (n === 1 ? ' file' : ' files') + ' with matches' : n + (n === 1 ? ' match' : ' matches');
  else text = incomplete ? 'No matches in what was searched.' : 'No matches.';
  if (s.mode === 'contents' && d.searched != null) text += ' \u00b7 ' + d.searched.toLocaleString() + (d.searched === 1 ? ' file' : ' files') + ' searched';
  if (gaps.length) text += ' \u00b7 Incomplete: ' + gaps.join('; ') + '.';
  else if (!d.cancelled) text += n ? '' : s.mode === 'contents' ? ' Every text file in ' + (vault.scope ? 'the folder' : 'the Vault') + ' was searched.' : ' Every name in ' + (vault.scope ? 'the folder' : 'the Vault') + ' was checked.';
  vaultStatus(text, false);
  st.classList.toggle('incomplete', gaps.length > 0);
  st.title =
    s.mode === 'contents'
      ? 'Contents searches text files (.md, .txt, .log, .json, .csv, .xml, .html, code and similar) up to ' + Math.round((d.limit_file_bytes || 20971520) / 1048576) + ' MB each, as saved on disk. Links are not followed.'
      : 'Names searches every file and folder name. Links are listed but not followed.';
}

/** Opens a file at a line and column from a content match (col counts UTF-16 units, like JS). */
async function vaultOpenAt(path, line, col, len, hitText) {
  const doc = await vaultOpenResult(path);
  if (!doc) return;
  const c = lineIndex(doc);
  const li = Math.min(Math.max(line - 1, 0), c.starts.length - 1);
  const lineLen = c.lines[li].length;
  const s = c.starts[li] + Math.min(col, lineLen);
  const e = Math.min(s + len, c.starts[li] + lineLen);
  // The search read the file as saved. If the tab has unsaved changes, select only text that still
  // matches; otherwise just go to the line and say the result describes the saved file.
  const q = vault.search.query || '';
  const found = doc.content.slice(s, s + len);
  const same = hitText != null ? found === hitText : found.toLowerCase() === q.toLowerCase();
  if (doc.dirty && (e - s !== len || !same)) {
    findState.navLine = { docId: doc.id, line: li };
    revealRange(doc, c.starts[li], c.starts[li], true);
    if (typeof scheduleOverlay === 'function') scheduleOverlay();
    showToast('This tab has unsaved changes: the search result describes the saved file, and that text is no longer at line ' + line + '.', 5000);
    return;
  }
  findState.navLine = { docId: doc.id, line: li };
  revealRange(doc, s, e, true);
  if (typeof scheduleOverlay === 'function') scheduleOverlay();
}

/** Shows a path in the tree: opens its parent folders, selects it and scrolls to it. */
async function vaultRevealInTree(path) {
  if (vault.state !== 'ok' || !isUnder(path, vault.root.path)) return false;
  if (vault.search.active) vaultClearSearch();
  const chain = [];
  for (let p = vParent(path); p && isUnder(p, vault.root.path) && vkey(p) !== vault.root.key; p = vParent(p)) chain.unshift(p);
  let parent = vault.root;
  for (const p of chain) {
    if (parent.children === null) await vaultLoadChildren(parent);
    const n = vault.nodes.get(vkey(p));
    if (!n || n.link) return false; // never opened through a link
    if (!vault.expanded.has(n.key)) {
      vault.expanded.set(n.key, n.path);
      if (n.children === null) await vaultLoadChildren(n);
    }
    parent = n;
  }
  if (parent.children === null) await vaultLoadChildren(parent);
  vaultSaveExpanded();
  renderVault();
  if (!vault.nodes.has(vkey(path))) return false;
  vaultSelect(vkey(path));
  document.getElementById('vault-body').focus({ preventScroll: true });
  return true;
}

function wireVaultSearch() {
  const q = document.getElementById('vault-query');
  const clear = document.getElementById('vault-query-clear');
  q.addEventListener('input', () => {
    clear.classList.toggle('hidden', !q.value);
    clearTimeout(vault.searchTimer);
    vault.searchTimer = null;
    // Names: as you type (debounced). Contents and property queries: only on Enter or the Search button.
    vaultQueryChanged(false);
  });
  q.addEventListener('keydown', (e) => {
    const results = document.getElementById('vault-results');
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      if (vault.search.running) {
        vaultStopSearch();
        vault.search.done = { cancelled: true };
        vaultRenderResults();
      } else if (q.value) vaultClearSearch();
      else if (vault.scope) vaultSetScope(null);
      else document.getElementById('vault-body').focus({ preventScroll: true });
    } else if (e.key === 'Enter') {
      e.preventDefault();
      e.stopPropagation();
      const pending = vault.searchTimer || vault.search.stale || !vault.search.active || vault.search.query !== q.value.trim() || vault.search.mode !== settings.vaultSearchMode;
      if (pending) return vaultRunSearch();
      const items = vaultResultItems();
      if (items[0]) vaultActivateResult(items[0]);
    } else if (e.key === 'ArrowDown' && !e.altKey && !e.ctrlKey) {
      e.preventDefault();
      if (!vault.search.active) return document.getElementById('vault-body').focus();
      const items = vaultResultItems();
      if (!items.length) return;
      if (!items.some((el) => vaultResultKey(el) === vault.search.sel)) vaultSelectResult(vaultResultKey(items[0]), true);
      results.focus({ preventScroll: true });
    }
  });
  clear.addEventListener('click', () => {
    vaultClearSearch();
    q.focus();
  });
  document.getElementById('vault-search-go').addEventListener('click', () => {
    vaultRunSearch();
    q.focus();
  });
  for (const b of document.querySelectorAll('#vault .vault-mode button')) {
    b.addEventListener('click', () => {
      if (settings.vaultSearchMode === b.dataset.mode) return;
      settings.vaultSearchMode = b.dataset.mode;
      scheduleSessionSave();
      vaultUpdateModeButtons();
      if (!q.value.trim()) return;
      vaultQueryChanged(true);
    });
  }
  document.getElementById('vault-scope-clear').addEventListener('click', () => vaultSetScope(null));
  const resultsBox = document.getElementById('vault-results');
  resultsBox.addEventListener('keydown', vaultResultsKeydown);
  resultsBox.addEventListener('click', (e) => {
    const el = e.target.closest('.vault-line, .vault-hit');
    if (!el) return;
    vaultSelectResult(vaultResultKey(el), false);
    vaultActivateResult(el);
  });
  document.getElementById('vault-results').addEventListener('contextmenu', (e) => {
    const el = e.target.closest('.vault-line, .vault-hit');
    e.preventDefault();
    e.stopPropagation();
    if (!el) return;
    const h = vault.search.hits[+el.dataset.i];
    if (!h) return;
    const items = h.link
      ? [{ label: 'Show in tree', action: () => vaultRevealInTree(h.path) }]
      : h.dir
      ? [{ label: 'Show in tree', action: () => vaultRevealInTree(h.path) }, { label: 'Search in folder', action: () => vaultSearchIn({ path: vNorm(h.path), name: h.name }) }]
      : [{ label: 'Open in new tab', action: () => vaultOpenResult(h.path) }, { label: 'Open to the left', action: () => vaultOpenLeft(h.path, vault.search.scope || null) },{ label: 'Show in tree', action: () => vaultRevealInTree(h.path) }];
    items.push({ label: 'Copy path', submenu: vaultCopyPathMenu(h.path) }, 'sep', { label: 'Show in system explorer', action: () => vaultReveal(h.path) });
    showContextMenu(e.clientX, e.clientY, items);
  });
  listen('vault-search', (event) => vaultOnSearchBatch(event.payload));
}

/* ---------- Hidden folders (v2.2.2) ----------
 * Folders the user chose to hide (right-click > Hide Folder), and, with Settings > General > Hide
 * folders starting with a dot, every folder named ".something". They are left out of the tree and of
 * Vault search unless Show Hidden Folders is on, when they are shown dimmed. Nothing on disk changes:
 * the list is kept in notepad.md's own settings (full paths, so each Vault keeps its own). */

let vaultHiddenKeys = null; // Set of vkey(path), rebuilt when settings.vaultHidden changes
let vaultHiddenFrom = null;

function vaultHiddenSet() {
  if (vaultHiddenFrom !== settings.vaultHidden) {
    vaultHiddenFrom = settings.vaultHidden;
    vaultHiddenKeys = new Set((settings.vaultHidden || []).map((p) => vkey(vNorm(p))));
  }
  return vaultHiddenKeys;
}

/** A folder hidden by itself (not one inside a hidden folder). The Vault folder is never hidden. */
function vaultIsHiddenFolder(n) {
  if (!n || !n.dir || n === vault.root) return false;
  if (settings.vaultHideDots && n.name.startsWith('.')) return true;
  return vaultHiddenSet().has(n.key);
}

/** Hidden by the dot setting alone: Unhide Folder can't show it, the setting must be turned off. */
function vaultHiddenByDot(n) {
  return !!settings.vaultHideDots && n.name.startsWith('.') && !vaultHiddenSet().has(n.key);
}

function vaultHideMenuItem(n) {
  if (vaultIsHiddenFolder(n)) {
    if (vaultHiddenByDot(n))
      return { label: 'Unhide Folder', disabled: true, title: 'Hidden because its name starts with a dot: turn off Settings > General > Vault > Hide folders starting with a dot to show it.' };
    return { label: 'Unhide Folder', action: () => vaultSetHidden(n, false) };
  }
  return { label: 'Hide Folder', action: () => vaultSetHidden(n, true) };
}

function vaultShowHiddenMenuItem() {
  const on = !!settings.vaultShowHidden;
  const n = (settings.vaultHidden || []).length + (settings.vaultHiddenFiles || []).length;
  return {
    label: 'Show Hidden Folders',
    icon: on ? '✓' : '',
    title: on ? 'Hidden folders and files are shown dimmed; click to hide them again' : 'Show the folders and files you hid, dimmed' + (n ? ' (' + n + ' hidden)' : ''),
    action: () => vaultSetShowHidden(!on),
  };
}

function vaultSetHidden(n, hide) {
  const list = (settings.vaultHidden || []).filter((p) => vkey(vNorm(p)) !== n.key);
  if (hide) list.push(n.path);
  settings.vaultHidden = list;
  scheduleSessionSave();
  if (hide && !settings.vaultShowHidden) {
    // The selection goes with it when it was the folder or inside it.
    if (vault.selKey && (vault.selKey === n.key || isUnder(vault.selKey, n.key))) vault.selKey = null;
    showToast('"' + n.name + '" is hidden. Right-click the tree and choose Show Hidden Folders to see it again.', 4000);
  }
  vaultHiddenChanged();
}

function vaultSetShowHidden(on) {
  settings.vaultShowHidden = !!on;
  scheduleSessionSave();
  vaultHiddenChanged();
}

/* ---------- hidden files (v2.3.0 018) ----------
 * Single files hidden the same way as folders: left out of the tree, Vault search and the AI's
 * Vault search unless Show Hidden Folders is on (then dimmed). Matched by exact full path (case and
 * slashes aside), never by name, prefix or pattern. Kept in notepad.md's settings only: nothing on
 * disk, in Git, .gitignore or GitHub Sync changes. A file chosen for the AI by name is still
 * allowed, labelled hidden. */

let vaultHiddenFileKeys = null;
let vaultHiddenFilesFrom = null;

function vaultHiddenFileSet() {
  if (vaultHiddenFilesFrom !== settings.vaultHiddenFiles) {
    vaultHiddenFilesFrom = settings.vaultHiddenFiles;
    vaultHiddenFileKeys = new Set((settings.vaultHiddenFiles || []).map((p) => vkey(vNorm(p))));
  }
  return vaultHiddenFileKeys;
}

function vaultIsHiddenFile(n) {
  return !!n && !n.dir && vaultHiddenFileSet().has(n.key);
}

function vaultHideFileMenuItem(n) {
  if (vaultIsHiddenFile(n)) return { label: 'Unhide File', action: () => vaultSetHiddenFile(n.path, false) };
  return { label: 'Hide File', action: () => vaultSetHiddenFile(n.path, true) };
}

function vaultSetHiddenFile(path, hide) {
  const k = vkey(vNorm(path));
  const list = (settings.vaultHiddenFiles || []).filter((p) => vkey(vNorm(p)) !== k);
  if (hide) list.push(vNorm(path));
  settings.vaultHiddenFiles = list;
  scheduleSessionSave();
  if (hide && !settings.vaultShowHidden) {
    if (vault.selKey === k) vault.selKey = null;
    const name = vNorm(path).split('\\').pop();
    showToast('"' + name + '" is hidden. Right-click the tree and choose Show Hidden Folders to see it again.', 4000);
  }
  vaultHiddenChanged();
  vaultRenderHiddenFiles();
}

/** Settings > General > Vault: the hidden files, each with Unhide; ones no longer there say so. */
function vaultRenderHiddenFiles() {
  const box = document.getElementById('vault-hidden-files');
  if (!box) return;
  box.textContent = '';
  const list = settings.vaultHiddenFiles || [];
  const head = document.getElementById('vault-hidden-files-head');
  if (head) head.textContent = list.length ? 'Hidden files (' + list.length + ')' : 'Hidden files: none';
  const states = [];
  for (const p of list) {
    const row = document.createElement('li');
    const name = document.createElement('span');
    name.className = 'vault-hidden-file-path';
    name.textContent = p;
    name.title = p;
    row.appendChild(name);
    const st = document.createElement('span');
    st.className = 'note vault-hidden-file-state';
    row.appendChild(st);
    states.push(st);
    const b = document.createElement('button');
    b.type = 'button';
    b.textContent = 'Unhide';
    b.setAttribute('aria-label', 'Unhide ' + p);
    b.addEventListener('click', () => vaultSetHiddenFile(p, false));
    row.appendChild(b);
    box.appendChild(row);
  }
  if (list.length)
    invoke('cmd_file_stat', { paths: list.map(vNorm) })
      .then((r) => (r || []).forEach((s, i) => { if (!s && states[i] && states[i].isConnected) states[i].textContent = '(not found: moved or deleted)'; }))
      .catch(() => {});
}

/** The tree (and a search already shown, which is run again) follow a change to what is hidden. */
function vaultHiddenChanged() {
  if (typeof acCtxHiddenChanged === 'function') acCtxHiddenChanged();
  if (vault.state !== 'ok') return;
  renderVault();
  // A search still running was started with the old list: it is stopped and run again (018).
  if (vault.search.active && vault.search.query) vaultRunSearch();
}

/* ---------- Vault bookmarks (files and folders, not line bookmarks) ---------- */

function vaultIsBookmarked(path) {
  return settings.vaultBookmarks.some((b) => samePath(b.path, path));
}

function vaultToggleBookmark(path, dir) {
  const p = vNorm(path);
  if (vaultIsBookmarked(p)) {
    settings.vaultBookmarks = settings.vaultBookmarks.filter((b) => !samePath(b.path, p));
    showToast('Bookmark removed');
  } else {
    const node = vault.nodes.get(vkey(p));
    if (node && node.link) {
      showToast('Links can’t be bookmarked: the Vault never follows links.', 3000);
      return;
    }
    if (settings.vaultBookmarks.length >= VAULT_MAX_BOOKMARKS) {
      // Existing bookmarks are never dropped to make room.
      appMessage(
        'You have ' + settings.vaultBookmarks.length + ' bookmarks, the most there can be. To add this one, first remove one you no longer need: right-click it in the Bookmarks list under the tree and choose Remove bookmark.',
        { title: 'Vault Bookmarks', kind: 'info' }
      );
      return;
    }
    settings.vaultBookmarks = [...settings.vaultBookmarks, { path: p, dir: !!dir }];
    showToast('Bookmarked "' + basename(p) + '"');
  }
  scheduleSessionSave();
  vaultRenderBookmarks();
}

/** Marks bookmarks whose file or folder has gone (they are kept, not forgotten). */
async function vaultCheckBookmarks() {
  const list = settings.vaultBookmarks;
  if (!list.length) return;
  let kinds;
  try {
    kinds = await vinvoke('cmd_vault_kinds', { root: settings.vaultRoot ? vNorm(settings.vaultRoot) : null, paths: list.map((b) => b.path) });
  } catch (e) {
    return;
  }
  const missing = new Set();
  list.forEach((b, i) => {
    if (!kinds[i]) missing.add(vkey(b.path));
  });
  vault.bmMissing = missing;
  vaultRenderBookmarks();
}

function vaultRenderBookmarks() {
  if (!vault.inited) return;
  const box = document.getElementById('vault-bookmarks');
  const list = document.getElementById('vault-bm-list');
  const marks = settings.vaultBookmarks;
  box.classList.toggle('hidden', !marks.length);
  if (!marks.length) return;
  const head = document.getElementById('vault-bm-head');
  head.textContent = (vault.bmCollapsed ? '\u25B8' : '\u25BE') + ' \u2606 Bookmarks (' + marks.length + ')';
  head.setAttribute('aria-expanded', vault.bmCollapsed ? 'false' : 'true');
  list.classList.toggle('hidden', vault.bmCollapsed);
  const active = vaultActiveKey();
  const frag = document.createDocumentFragment();
  marks.forEach((b, i) => {
    const node = { key: vkey(b.path), path: vNorm(b.path), name: basename(vNorm(b.path).replace(/\\$/, '')) || b.path, dir: b.dir };
    const row = vaultRowEl(node, 0, { flat: true });
    row.removeAttribute('data-key');
    row.dataset.bm = i;
    row.setAttribute('role', 'listitem');
    if (vault.bmMissing.has(node.key)) {
      row.classList.add('missing');
      row.title = node.path + '\n(not found)';
    }
    if (!b.dir && node.key === active) row.classList.add('active-file');
    const sub = document.createElement('span');
    sub.className = 'vault-sub';
    sub.textContent = relToRoot(vParent(node.path));
    row.append(sub);
    frag.append(row);
  });
  list.replaceChildren(frag);
}

async function vaultOpenBookmark(b) {
  const kinds = await invoke('cmd_vault_kinds', { root: settings.vaultRoot ? vNorm(settings.vaultRoot) : null, paths: [b.path] }).catch(() => [null]);
  if (kinds[0] === 'link') {
    await appMessage('"' + b.path + '" is a link, or is reached through one. The Vault never follows links, so this bookmark can’t be opened from here. Remove it, or open the real file or folder it points to.', {
      title: 'Vault Bookmarks',
      kind: 'warning',
    });
    return;
  }
  if (!kinds[0]) {
    vault.bmMissing.add(vkey(b.path));
    vaultRenderBookmarks();
    const ans = await showAppDialog({
      title: 'Vault Bookmarks',
      kind: 'warning',
      text: '"' + b.path + '" can\u2019t be found. It may have been moved, renamed or deleted outside notepad.md, or its drive is not connected.',
      buttons: [
        { answer: 'keep', label: 'Keep bookmark', primary: true },
        { answer: 'remove', label: 'Remove bookmark' },
      ],
      escape: 'keep',
    });
    if (ans === 'remove') vaultToggleBookmark(b.path, b.dir);
    return;
  }
  vault.bmMissing.delete(vkey(b.path));
  if (kinds[0] === 'dir') {
    if (!(await vaultRevealInTree(b.path))) await vaultReveal(b.path);
  } else if (settings.vaultRoot && isUnder(b.path, settings.vaultRoot)) await vaultOpenFile(b.path, { title: 'Vault Bookmarks' });
  // A bookmark outside the Vault folder (kept from an earlier Vault) opens as File > Open would.
  else await openPath(b.path);
}

function wireVaultBookmarks() {
  const list = document.getElementById('vault-bm-list');
  document.getElementById('vault-bm-head').addEventListener('click', () => {
    vault.bmCollapsed = !vault.bmCollapsed;
    vaultRenderBookmarks();
  });
  list.addEventListener('click', (e) => {
    const row = e.target.closest('.vault-row[data-bm]');
    const b = row && settings.vaultBookmarks[+row.dataset.bm];
    if (b) vaultOpenBookmark(b);
  });
  list.addEventListener('contextmenu', (e) => {
    e.preventDefault();
    e.stopPropagation();
    const row = e.target.closest('.vault-row[data-bm]');
    const b = row && settings.vaultBookmarks[+row.dataset.bm];
    if (!b) return;
    const inVault = vault.state === 'ok' && isUnder(b.path, vault.root.path);
    showContextMenu(e.clientX, e.clientY, [
      { label: b.dir ? 'Show in tree' : 'Open', action: () => vaultOpenBookmark(b) },
      !b.dir ? { label: 'Show in tree', disabled: !inVault, action: () => vaultRevealInTree(b.path) } : null,
      { label: 'Remove bookmark', icon: '☆', action: () => vaultToggleBookmark(b.path, b.dir) },
      { label: 'Copy path', submenu: vaultCopyPathMenu(b.path) },
      'sep',
      { label: 'Show in system explorer', action: () => vaultReveal(b.path) },
    ].filter(Boolean));
  });
}

/* ---------- hooks for the rest of the app ---------- */

/** renderTabs() calls this: the open file's row is highlighted. Cheap: only rows in view. */
function vaultOnTabsChanged() {
  if (!vault.inited || !settings.navOpen || settings.navView !== 'vault') return;
  if (vault.tabsQueued) return;
  vault.tabsQueued = true;
  requestAnimationFrame(() => {
    vault.tabsQueued = false;
    const k = vaultActiveKey();
    for (const row of document.querySelectorAll('#vault-body .vault-row[data-key]')) row.classList.toggle('active-file', !row.classList.contains('dir') && row.dataset.key === k);
    for (const row of document.querySelectorAll('#vault-bm-list .vault-row[data-bm]')) {
      const b = settings.vaultBookmarks[+row.dataset.bm];
      row.classList.toggle('active-file', !!b && !b.dir && vkey(b.path) === k);
    }
  });
}

function initVault() {
  if (vault.inited) return;
  vault.inited = true;
  vault.expanded = new Map();
  for (const p of settings.vaultExpanded || []) vault.expanded.set(vkey(p), vNorm(p));
  document.getElementById('nav-toggle').addEventListener('click', () => toggleNav());
  document.getElementById('nav-close').addEventListener('click', () => setNav(false));
  for (const b of document.querySelectorAll('#nav .nav-tab'))
    b.addEventListener('click', () => {
      if (settings.navView !== b.dataset.view || !settings.navOpen) setNav(true, b.dataset.view);
    });
  document.getElementById('vault-refresh').addEventListener('click', () => vaultRefresh());
  wireNavSplitter();
  wireVaultTree();
  wireVaultSearch();
  wireVaultBookmarks();
  vaultUpdateModeButtons();
  // Back in the window: what changed meanwhile shows up (no folder watching in the background).
  let lastFocusRefresh = 0;
  window.addEventListener('focus', () => {
    if (!settings.navOpen || settings.navView !== 'vault' || vault.state === 'loading' || vault.edit || vault.drag) return;
    if (Date.now() - lastFocusRefresh < 2000) return;
    lastFocusRefresh = Date.now();
    if (vault.state === 'ok') vaultRefresh();
  });
  applyNavLayout();
  renderVault();
}

/* ---------- Save to Vault ---------- */

/** Asks for a file name in the Vault folder. Resolves the name typed, or null when cancelled. */
function vaultAskSaveName(initial, message) {
  const dlg = document.getElementById('vault-save-dlg');
  const input = document.getElementById('vault-save-input');
  const msg = document.getElementById('vault-save-msg');
  const go = document.getElementById('vault-save-go');
  const cancel = document.getElementById('vault-save-cancel');
  return new Promise((resolve) => {
    const prevFocus = document.activeElement;
    const done = (v) => {
      dlg.classList.add('hidden');
      go.onclick = cancel.onclick = input.onkeydown = dlg.onkeydown = null;
      vaultSaveDlgOpen = null;
      if (prevFocus && prevFocus.focus) prevFocus.focus({ preventScroll: true });
      resolve(v);
    };
    if (vaultSaveDlgOpen) vaultSaveDlgOpen(null);
    vaultSaveDlgOpen = done;
    input.value = initial || '';
    msg.textContent = message || '';
    dlg.classList.remove('hidden');
    input.focus();
    const dot = input.value.lastIndexOf('.');
    input.setSelectionRange(0, dot > 0 ? dot : input.value.length);
    go.onclick = () => {
      const v = input.value.trim();
      if (!v) {
        msg.textContent = 'Type a name.';
        return;
      }
      done(v);
    };
    cancel.onclick = () => done(null);
    dlg.onkeydown = (e) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        done(null);
      } else if (e.key === 'Enter' && e.target === input) {
        e.preventDefault();
        go.onclick();
      }
    };
  });
}
let vaultSaveDlgOpen = null;

/**
 * Save to Vault (File menu: the active tab; tab menu: the tab clicked). Saves the tab's text as a
 * new file directly in the Vault folder, with Save As semantics: the tab then points to the new
 * file and the old file stays on disk as it was. A tab whose file is already directly in the Vault
 * folder gets an ordinary Save. Nothing replaces an existing file, a folder or a file open in
 * another tab: the name is asked again. On cancel or any failure the tab keeps its path, text and
 * unsaved state; only the text actually written counts as saved.
 */
async function saveDocToVault(doc) {
  if (!doc || !docs.includes(doc)) return false;
  const title = 'Save to Vault';
  const tell = async (m) => {
    await appMessage(m + '\n\n"' + tabTitle(doc) + '" was not saved and is unchanged.', { title, kind: 'error' });
    return false;
  };
  const root = settings.vaultRoot ? vNorm(settings.vaultRoot) : '';
  if (!root) return tell('No Vault folder is chosen. Choose one in the Vault panel (Choose Vault Folder...), then try again.');
  let kind = null;
  try {
    [kind] = await invoke('cmd_vault_kinds', { root: null, paths: [root] });
  } catch (e) {
    kind = null;
  }
  if (kind === 'link') return tell('The Vault folder "' + root + '" is a link, which the Vault does not follow.');
  if (kind !== 'dir') return tell('The Vault folder "' + root + '" is not available: it is missing, or its drive or network share is disconnected.');
  if (doc.path && samePath(vParent(doc.path), root)) return saveDocGeneric(doc);

  let name = doc.path ? basename(doc.path) : /\.[A-Za-z0-9]{1,8}$/.test(tabTitle(doc)) ? tabTitle(doc) : tabTitle(doc) + '.' + langInfo(doc).exts[0];
  let note = '';
  let encoding = doc.encoding;
  let askName = true;
  for (;;) {
    if (askName) name = await vaultAskSaveName(name, note);
    askName = true;
    if (name === null || !docs.includes(doc)) return false;
    const target = vJoin(root, name);
    const other = docs.find((d) => d !== doc && d.path && samePath(d.path, target));
    if (other) {
      note = '"' + name + '" is open in another tab. Choose another name.';
      continue;
    }
    const snap = doc.content;
    let out;
    try {
      out = textForDisk(doc, snap); // each line keeps its own ending
    } catch (err) {
      return tell(err.message || String(err));
    }
    const snapMap = doc.eolMap;
    let res;
    doc.saving = true;
    try {
      res = await invoke('cmd_vault_save_new', { root, name, content: out, encoding });
    } catch (err) {
      doc.saving = false;
      const m = String(err);
      if (m === 'NEEDS_CONVERSION') {
        // ANSI can't hold some characters now in the text: ask, never switch silently.
        if (!docs.includes(doc) || !(await askSaveAsUtf8(doc))) return false;
        encoding = 'utf8';
        askName = false; // same name, now as UTF-8
        continue;
      }
      if (m.startsWith('EXISTS:')) {
        note = m.slice(7) + ' Choose another name.';
        continue;
      }
      if (/^(Type a name|That name|Names can|.*reserved by Windows|That name is too long)/.test(m)) {
        note = m;
        continue;
      }
      return tell('Could not save to the Vault folder:\n' + m);
    }
    doc.saving = false;
    const [path, used] = res;
    doc.encoding = used || encoding;
    const langChanged = !doc.langOverride && langForPath(path) !== doc.lang;
    doc.path = path;
    doc.savedContent = snap;
    doc.savedEolMap = snapMap;
    doc.dirty = doc.content !== snap;
    let st = null;
    try {
      [st] = await invoke('cmd_file_stat', { paths: [path] });
    } catch (e) {
      st = null;
    }
    setDiskStat(doc, st);
    doc.conflict = null;
    doc.missing = false;
    doc.ignoredDisk = null;
    if (langChanged) doc.lang = langForPath(path);
    addRecent(path);
    updateDiskNotice();
    renderTabs();
    if (langChanged && doc.id === activeId) loadActiveDocIntoPanes();
    updateStatusBar();
    scheduleSessionSave();
    if (vault.state === 'ok') vaultRefresh();
    showToast('Saved to the Vault: ' + basename(path), 2500);
    return true;
  }
}

/**
 * A tag chip in Properties (Preview or Outline) was clicked: show the Vault and run the property
 * search tags:<tag> through the same path as typing it and pressing Enter (Names or Contents, the
 * current folder scope cleared). It never opens a file and never moves the keyboard focus. With no
 * Vault folder the panel shows its usual "choose a folder" state and the status bar says why.
 */
let vaultTagSeq = 0;
async function vaultSearchTag(tag) {
  const q = tagSearchQuery(tag);
  if (!q) {
    flashFindStatus('This tag is too long to search for.');
    return false;
  }
  const seq = ++vaultTagSeq;
  setNav(true, 'vault');
  // The panel may still be reading the folder it was showing: wait a little for it.
  for (let i = 0; i < 50 && vault.state === 'loading'; i++) await new Promise((r) => setTimeout(r, 100));
  if (seq !== vaultTagSeq) return false; // another tag was clicked meanwhile
  if (vault.state !== 'ok') {
    flashFindStatus(settings.vaultRoot ? 'The Vault folder can’t be read, so tags can’t be searched.' : 'Choose a Vault folder to search its notes by tag.');
    return false;
  }
  const box = document.getElementById('vault-query');
  if (vault.scope) {
    vault.scope = null;
    vaultUpdateScope();
  }
  box.value = q;
  document.getElementById('vault-query-clear').classList.remove('hidden');
  const r = await vaultClassify(q);
  if (seq !== vaultTagSeq || box.value !== q) return false;
  vault.qkind = { q, r };
  vaultUpdateGoButton();
  if (r.kind !== 'props') {
    // Can't happen for a value tagSearchQuery quoted, but never run anything else.
    vaultPendingNote(r.message || 'This search can’t be run.', true, VAULT_PROPS_HELP);
    return false;
  }
  await vaultRunSearch();
  return true;
}
