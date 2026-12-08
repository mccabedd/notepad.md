// Toolbar > Insert Properties: adds a Properties block (YAML front matter) built from
// Settings > Properties to the top of the active Markdown document, as ONE undoable edit.
// Never touches a document that already has Properties (or a start that only looks like them).

const PROPERTY_TEMPLATE_DEFAULT = Object.freeze(['type', 'status', 'tags']);
const PROPERTY_TEMPLATE_MAX = 6;
const PROPERTY_NAME_RE = /^[A-Za-z][A-Za-z0-9_-]{0,63}$/;
const PROPERTY_NAME_RESERVED = new Set(['__proto__', 'prototype', 'constructor', '<<']);

/** A fresh copy of the default template (never the shared constant). */
function defaultPropertyTemplate() {
  return PROPERTY_TEMPLATE_DEFAULT.slice();
}

/** Checks one name. Returns { name } (trimmed, ASCII lowercase) or { error }. */
function checkPropertyName(raw) {
  if (typeof raw !== 'string') return { error: 'A property name must be text.' };
  const t = raw.trim();
  if (!t) return { error: 'A property name can’t be empty.' };
  // ASCII only: lowercase A-Z, nothing locale-dependent.
  const name = t.replace(/[A-Z]/g, (c) => String.fromCharCode(c.charCodeAt(0) + 32));
  if (PROPERTY_NAME_RESERVED.has(name)) return { error: '“' + t + '” is reserved and can’t be a property name.' };
  if (!PROPERTY_NAME_RE.test(t)) return { error: '“' + t.slice(0, 70) + '” is not a valid property name: start with a letter, then letters, digits, - or _ (at most 64).' };
  return { name };
}

/** Validates a whole template. Returns { ok: true, names } or { ok: false, error, index }. */
function validatePropertyTemplate(arr) {
  if (!Array.isArray(arr)) return { ok: false, error: 'The Properties template must be a list of names.', index: -1 };
  if (arr.length > PROPERTY_TEMPLATE_MAX) return { ok: false, error: 'The Properties template can have at most ' + PROPERTY_TEMPLATE_MAX + ' names.', index: PROPERTY_TEMPLATE_MAX };
  const seen = new Map(); // keyed collection: no prototype keys involved
  const names = [];
  for (let i = 0; i < arr.length; i++) {
    const c = checkPropertyName(arr[i]);
    if (c.error) return { ok: false, error: c.error, index: i };
    if (seen.has(c.name)) return { ok: false, error: '“' + c.name + '” is in the list twice (names ignore upper/lower case).', index: i, other: seen.get(c.name) };
    seen.set(c.name, i);
    names.push(c.name);
  }
  return { ok: true, names };
}

/** For loadSettings: { names, diag } where diag explains a corrupt stored value ('' = fine). */
function loadedPropertyTemplate(saved) {
  if (saved === undefined) return { names: defaultPropertyTemplate(), diag: '' }; // older versions: defaults
  const v = validatePropertyTemplate(saved);
  if (v.ok) return { names: v.names, diag: '' };
  return { names: defaultPropertyTemplate(), diag: 'The saved Properties template could not be used (' + v.error.replace(/\.$/, '') + '), so the defaults are shown. Change them and they are saved again.' };
}

/*
 * Optional starting values (v2.1.8). Stored apart from the names, as [name, value] pairs in
 * settings.propertiesTemplateValues, so older versions keep reading the plain list of names and a
 * template without values behaves exactly as before. A value is printable ASCII (safe in every file
 * encoding), at most PROPERTY_VALUE_MAX characters. Only Insert Properties expands, in a value,
 * exactly {{date}} and <% tp.date.now("YYYY-MM-DD") %> to today's local date (YYYY-MM-DD);
 * anything else stays as typed.
 */
const PROPERTY_VALUE_MAX = 200;
const PROPERTY_DATE_TOKENS = Object.freeze(['{{date}}', '<% tp.date.now("YYYY-MM-DD") %>']);

/** '' when the value can be stored, otherwise why not. */
function propertyValueProblem(v) {
  if (typeof v !== 'string') return 'A value must be text.';
  if (v.length > PROPERTY_VALUE_MAX) return 'A value can be at most ' + PROPERTY_VALUE_MAX + ' characters.';
  if (!/^[\x20-\x7e]*$/.test(v)) return 'A value can use only plain ASCII letters, digits, spaces and punctuation.';
  return '';
}

/** For loadSettings and imports: the stored pairs that still fit the names (others are dropped). */
function loadedPropertyValues(saved, names) {
  const out = [];
  if (!Array.isArray(saved)) return out;
  const want = new Set(names);
  const seen = new Set();
  for (const p of saved.slice(0, PROPERTY_TEMPLATE_MAX * 4)) {
    if (!Array.isArray(p) || p.length !== 2 || typeof p[0] !== 'string') continue;
    const name = p[0];
    if (!want.has(name) || seen.has(name) || p[1] === '' || propertyValueProblem(p[1])) continue;
    seen.add(name);
    out.push([name, p[1]]);
  }
  return out;
}

/** The value stored for one name ('' = none). */
function propertyValueFor(name) {
  const p = (settings.propertiesTemplateValues || []).find((x) => x[0] === name);
  return p ? p[1] : '';
}

/** Today's date from the local calendar, YYYY-MM-DD. */
function localIsoDate(d) {
  const p = (n, w) => String(n).padStart(w, '0');
  return p(d.getFullYear(), 4) + '-' + p(d.getMonth() + 1, 2) + '-' + p(d.getDate(), 2);
}

/** Replaces only the exact date tokens; the result is literal text. */
function expandPropertyValue(v, isoDate) {
  let out = v;
  for (const t of PROPERTY_DATE_TOKENS) out = out.split(t).join(isoDate);
  return out;
}

/** A YAML double-quoted scalar for printable ASCII text. */
function yamlQuoted(v) {
  return '"' + v.replace(/[\\"]/g, (m) => '\\' + m) + '"';
}

/* ---------- Settings > Properties ---------- */

let propertiesTemplateDiag = ''; // set by loadSettings when the stored template was unusable
let propsDraft = []; // what the page shows (may be invalid while typing); settings keep the last valid list
let propsDraftValues = []; // the value box beside each name ('' = none)

function propsEl(id) {
  return document.getElementById(id);
}

/** Saves the draft if it is valid; otherwise shows why and keeps the last valid template. */
function commitPropsDraft() {
  const v = validatePropertyTemplate(propsDraft);
  const err = propsEl('props-error');
  const inputs = propsEl('props-list').querySelectorAll('input.props-name');
  const valueInputs = propsEl('props-list').querySelectorAll('input.props-value');
  inputs.forEach((inp) => inp.removeAttribute('aria-invalid'));
  valueInputs.forEach((inp) => inp.removeAttribute('aria-invalid'));
  if (!v.ok) {
    err.textContent = v.error + ' The last valid list is still in use.';
    err.hidden = false;
    for (const k of [v.index, v.other]) if (k !== undefined && inputs[k]) inputs[k].setAttribute('aria-invalid', 'true');
    return false;
  }
  const bad = propsDraftValues.findIndex((x) => propertyValueProblem(x || ''));
  if (bad >= 0) {
    err.textContent = propertyValueProblem(propsDraftValues[bad]) + ' The last valid list is still in use.';
    err.hidden = false;
    if (valueInputs[bad]) valueInputs[bad].setAttribute('aria-invalid', 'true');
    return false;
  }
  err.textContent = '';
  err.hidden = true;
  const pairs = v.names.map((n, i) => [n, propsDraftValues[i] || '']).filter((p) => p[1] !== '');
  const changed = JSON.stringify(v.names) !== JSON.stringify(settings.propertiesTemplate) || JSON.stringify(pairs) !== JSON.stringify(settings.propertiesTemplateValues);
  settings.propertiesTemplate = v.names;
  settings.propertiesTemplateValues = pairs;
  if (changed) {
    propertiesTemplateDiag = '';
    showPropsDiag();
    scheduleSessionSave();
  }
  syncInsertPropertiesButton();
  return true;
}

function showPropsDiag() {
  const d = propsEl('props-diag');
  if (!d) return;
  d.textContent = propertiesTemplateDiag;
  d.hidden = !propertiesTemplateDiag;
}

function propsButton(label, aria, onClick, disabled) {
  const b = document.createElement('button');
  b.type = 'button';
  b.textContent = label;
  b.setAttribute('aria-label', aria);
  b.disabled = !!disabled;
  b.addEventListener('click', onClick);
  return b;
}

/** Draws the list from propsDraft (text only). focus = { index, what } to put the focus back. */
function renderPropsPage(focus) {
  const list = propsEl('props-list');
  if (!list) return;
  list.replaceChildren();
  const n = propsDraft.length;
  propsDraft.forEach((name, i) => {
    const li = document.createElement('li');
    const row = document.createElement('div');
    row.className = 'props-row';
    const inp = document.createElement('input');
    inp.type = 'text';
    inp.value = name;
    inp.maxLength = 64;
    inp.spellcheck = false;
    inp.autocomplete = 'off';
    inp.className = 'props-name';
    inp.setAttribute('aria-label', 'Property name ' + (i + 1) + ' of ' + n);
    inp.addEventListener('input', () => {
      propsDraft[i] = inp.value;
      commitPropsDraft();
    });
    const val = document.createElement('input');
    val.type = 'text';
    val.className = 'props-value';
    val.value = propsDraftValues[i] || '';
    val.maxLength = PROPERTY_VALUE_MAX;
    val.spellcheck = false;
    val.autocomplete = 'off';
    val.placeholder = name === 'tags' ? '(empty list)' : '(empty)';
    val.title = 'Optional starting value. {{date}} or <% tp.date.now("YYYY-MM-DD") %> becomes the date of the insertion.';
    val.setAttribute('aria-label', 'Starting value for property name ' + (i + 1) + ' (optional)');
    val.addEventListener('input', () => {
      propsDraftValues[i] = val.value;
      commitPropsDraft();
    });
    const move = (d) => () => {
      const j = i + d;
      [propsDraft[i], propsDraft[j]] = [propsDraft[j], propsDraft[i]];
      [propsDraftValues[i], propsDraftValues[j]] = [propsDraftValues[j], propsDraftValues[i]];
      renderPropsPage({ index: j, what: d < 0 ? 'up' : 'down' });
      commitPropsDraft();
    };
    const up = propsButton('Move up', 'Move property name ' + (i + 1) + ' up', move(-1), i === 0);
    up.dataset.what = 'up';
    const down = propsButton('Move down', 'Move property name ' + (i + 1) + ' down', move(1), i === n - 1);
    down.dataset.what = 'down';
    const rm = propsButton('Remove', 'Remove property name ' + (i + 1), () => {
      propsDraft.splice(i, 1);
      propsDraftValues.splice(i, 1);
      renderPropsPage(propsDraft.length ? { index: Math.min(i, propsDraft.length - 1), what: 'input' } : { index: -1, what: 'add' });
      commitPropsDraft();
    });
    row.append(inp, val, up, down, rm);
    li.append(row);
    list.append(li);
  });
  const add = propsEl('props-add');
  add.disabled = n >= PROPERTY_TEMPLATE_MAX;
  add.title = add.disabled ? 'At most ' + PROPERTY_TEMPLATE_MAX + ' names' : 'Add a property name';
  showPropsDiag();
  if (!focus) return;
  if (focus.what === 'add') return add.focus();
  const li = list.children[focus.index];
  if (!li) return add.focus();
  let target = focus.what === 'input' ? li.querySelector('input.props-name') : li.querySelector('button[data-what="' + focus.what + '"]');
  if (!target || target.disabled) target = li.querySelector('input.props-name'); // moved to the end: focus the name
  target.focus();
}

/** Settings opened (or reset / imported): show the saved template. */
function syncPropsPage() {
  propsDraft = settings.propertiesTemplate.slice();
  propsDraftValues = propsDraft.map(propertyValueFor);
  const err = propsEl('props-error');
  if (err) {
    err.textContent = '';
    err.hidden = true;
  }
  renderPropsPage(null);
}

function wirePropsPage() {
  propsEl('props-add').addEventListener('click', () => {
    if (propsDraft.length >= PROPERTY_TEMPLATE_MAX) return;
    propsDraft.push('');
    propsDraftValues.push('');
    renderPropsPage({ index: propsDraft.length - 1, what: 'input' });
    commitPropsDraft(); // an empty name is invalid until typed: the saved list stays
  });
  propsEl('props-reset').addEventListener('click', () => {
    propsDraft = defaultPropertyTemplate();
    propsDraftValues = propsDraft.map(() => '');
    propertiesTemplateDiag = '';
    renderPropsPage({ index: 0, what: 'input' });
    commitPropsDraft();
    scheduleSessionSave();
  });
}

/* ---------- Insert Properties ---------- */

/** The block for these property names: ASCII only, so it is safe in every encoding. */
function propertiesBlockLines(keys, values, isoDate) {
  return keys.map((k) => {
    const raw = values ? values[k] || '' : '';
    const v = raw ? expandPropertyValue(raw, isoDate) : '';
    if (k === 'tags') return v ? 'tags: [' + yamlQuoted(v) + ']' : 'tags: []';
    return k + ': ' + yamlQuoted(v);
  });
}

/** values: { name: stored value } (optional); isoDate: the date for this one insertion. */
function propertiesBlockText(keys, contentIsEmpty, values, isoDate) {
  const lines = propertiesBlockLines(keys, values, isoDate);
  return '---\n' + lines.join('\n') + '\n---\n' + (contentIsEmpty ? '' : '\n');
}

/** Where the caret goes after inserting: at the end of the first value, inside its quotes or brackets. */
function propertiesCaretOffset(keys, values, isoDate) {
  if (!keys.length) return 0;
  return 4 + propertiesBlockLines(keys.slice(0, 1), values, isoDate)[0].length - 1; // '---\n' + line minus '"' or ']'
}

/**
 * Settings > Properties > Automatically insert Properties in new documents: the starting text of a
 * new tab in this language ('' = none). Only new Markdown tabs, only with a valid, non-empty
 * template; the same block, values and date handling as Insert Properties on the toolbar.
 */
function autoPropertiesText(lang) {
  if (settings.autoInsertProperties !== true || lang !== 'markdown') return '';
  const v = validatePropertyTemplate(settings.propertiesTemplate);
  if (!v.ok || !v.names.length) return '';
  const values = {};
  for (const k of v.names) values[k] = propertyValueFor(k);
  return propertiesBlockText(v.names, true, values, localIsoDate(new Date()));
}

/** Why Insert Properties can't run for this document now ('' = it can). */
function insertPropertiesBlocker(doc) {
  if (!doc) return 'No document is open.';
  if (!isMarkdownPreview(doc)) return 'Insert Properties works in Markdown documents.';
  const keys = settings.propertiesTemplate;
  if (!Array.isArray(keys) || !keys.length) return 'The Properties template is empty. Add property names in Settings > Properties.';
  return '';
}

/** Enables the toolbar button only where it can do something. */
function syncInsertPropertiesButton() {
  const btn = document.querySelector('button[data-cmd="insert-properties"]');
  if (!btn) return;
  const why = insertPropertiesBlocker(getActive());
  btn.disabled = !!why;
  btn.classList.toggle('tb-off', !!why);
  btn.title = why ? 'Insert Properties (' + why.replace(/\.$/, '') + ')' : 'Insert Properties';
}

/** The toolbar command. Returns what happened (for tests): 'inserted', 'exists', 'refused' or 'failed'. */
function insertProperties() {
  const doc = getActive();
  const why = insertPropertiesBlocker(doc);
  if (why) {
    showToast(why, 3000);
    return 'refused';
  }
  const keys = settings.propertiesTemplate.slice();
  const fm = frontmatterOf(doc.content);
  if (fm.state === 'recognized') {
    editSourceAt(fm.innerStart);
    showToast('This document already has Properties: nothing was changed.', 3000);
    return 'exists';
  }
  if (fm.state === 'unclosed' || fm.state === 'limit') {
    editSourceAt(0);
    showToast('This document starts with an unfinished Properties block. Fix or remove it first: nothing was changed.', 4000);
    return 'refused';
  }
  // A lone "---" line could be the start of Properties being typed: never guess.
  if (/^---[ \t]*$/.test(doc.content)) {
    editSourceAt(0);
    showToast('This document starts with "---". Finish or remove it first: nothing was changed.', 4000);
    return 'refused';
  }
  const captured = doc.content;
  // Preview Only with CodeMirror: the hidden editor takes the edit (one step on its undo stack) and
  // the layout stays as it is, with the caret back in the preview. Otherwise (the plain editor needs
  // focus to insert, or the editor is already showing) the editor gets focus, as in v2.1.7.
  const stay = layoutMode === 'preview-only' && editor.isCodeMirror;
  if (!stay) editSourceAt(null); // Preview Only -> the editor beside the preview; focus the editor
  // Nothing may have changed while the layout switched: same document, same text, editor in step.
  if (getActive() !== doc || doc.content !== captured || editor.value !== captured) {
    showToast('The document changed: nothing was inserted. Try again.', 3000);
    return 'failed';
  }
  // The values and today's date are read once, for this one insertion.
  const values = {};
  for (const k of keys) values[k] = propertyValueFor(k);
  const isoDate = localIsoDate(new Date());
  const text = propertiesBlockText(keys, captured === '', values, isoDate);
  // The ending for the new lines: the file's only ending if it has one kind (CR files too), else its usual one.
  const kinds = doc.eolMap ? new Set(doc.eolMap) : null;
  const eolLetter = kinds && kinds.size === 1 ? [...kinds][0] : doc.eol === 'crlf' ? 'r' : 'n';
  editor.setSelectionRange(0, 0);
  // One edit through the active editor, on its undo stack. No whole-text fallback here:
  // in the plain editor that would lose undo, so refuse instead.
  if (!editorInsertText(text)) {
    showToast('The editor could not insert Properties: nothing was changed.', 3000);
    return 'failed';
  }
  if (doc.content !== text + captured) syncFromEditor();
  // The new lines take the document's line ending (not the first line's, in a mixed file).
  if (doc.eolMap) {
    trackEolEdits(doc);
    const n = (text.match(/\n/g) || []).length;
    if (doc.eolMap.length >= n) doc.eolMap = eolLetter.repeat(n) + doc.eolMap.slice(n);
  }
  const caret = propertiesCaretOffset(keys, values, isoDate);
  editor.setSelectionRange(caret, caret);
  if (stay) {
    renderPreview(doc);
    previewCaretAfterProperties();
    showToast('Properties inserted. Use Edit in Source to fill in their values.', 3000);
  } else revealInEditor(caret);
  return 'inserted';
}

/** Puts the caret at the start of the first editable part of the preview body, without scrolling. */
function previewCaretAfterProperties() {
  let n = preview.firstChild;
  while (n && (pbIgnorable(n) || (n.nodeType === 1 && n.getAttribute('contenteditable') === 'false'))) n = n.nextSibling;
  preview.focus({ preventScroll: true });
  if (!n) return;
  const r = document.createRange();
  r.setStart(n, 0);
  r.collapse(true);
  const s = window.getSelection();
  s.removeAllRanges();
  s.addRange(r);
}
