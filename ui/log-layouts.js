/* Your own log layouts: the New / Edit layout dialog, and import / export of layouts.
 * Opened from Advanced Find > Layout. The layouts are read by find.js (compileLayout,
 * parseCustomLine) and kept in settings.logLayouts, so they are saved with the other settings. */

const LAYOUT_TIME_FORMATS = [
  'yyyy-MM-dd HH:mm:ss',
  'yyyy-MM-dd HH:mm:ss.fff',
  "yyyyMMdd'T'HHmmss",
  'dd/MM/yyyy HH:mm:ss',
  'MM/dd/yyyy h:mm:ss tt',
  'dd-MMM-yyyy HH:mm:ss',
  'dd.MM.yy HH:mm',
  'epoch',
  'epoch ms',
];

let layoutDlg = null; // the open dialog: { root, editing, timer }

function newLayoutId() {
  return 'u:' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
}

/** A layout as stored: only the known fields, as text. */
function cleanLayout(d, id) {
  const str = (v, max) => (typeof v === 'string' ? v.slice(0, max) : '');
  return {
    id: id || (typeof d.id === 'string' && d.id.startsWith('u:') ? d.id : newLayoutId()),
    name: str(d.name, 80).trim(),
    pattern: str(d.pattern, 2000),
    timeFormat: str(d.timeFormat, 100).trim(),
    levels: str(d.levels, 1000).trim(),
    unmatched: d.unmatched === 'own' ? 'own' : 'continue',
    files: str(d.files, 500).trim(),
  };
}

function setCustomLayouts(list) {
  settings.logLayouts = list.map((d) => cleanLayout(d, d.id));
  layoutsVersion++;
  scheduleSessionSave();
}

/** The first few lines of a tab that have text in them (header lines of IIS logs left out). */
function layoutSampleLines(doc, n = 8) {
  const out = [];
  if (!doc) return out;
  for (const line of doc.content.split('\n')) {
    const t = line.replace(/\r$/, '');
    if (!t.trim() || /^#/.test(t)) continue;
    out.push(t.length > 400 ? t.slice(0, 400) : t);
    if (out.length >= n) break;
  }
  return out;
}

/** A first guess at a pattern for a line: {time} where its time stamp is, {level} for a level word, {message} after. */
function suggestLayoutPattern(line) {
  if (!line) return '{time} {level} {message}';
  const lit = (s) => s.replace(/[{}]/g, '');
  const st = findStamp(line, { lines: [line] });
  let out = '';
  let rest = line;
  if (st && st.i <= 3) {
    out = lit(line.slice(0, st.i)) + '{time}';
    rest = line.slice(st.i + st.s.length);
  } else {
    const tm = TS_TIME.exec(line); // a time of day at the start, perhaps after [ or (
    if (tm) {
      const at = tm[0].length - tm[0].replace(/^[\s[(]+/, '').length;
      out = lit(line.slice(0, at)) + '{time}';
      rest = line.slice(tm[0].length);
    }
  }
  const lv = LOG_GENERIC_LEVEL.exec(rest.slice(0, 120));
  let hasSource = false;
  if (lv) {
    const at = lv.index + lv[0].length - lv[1].length;
    let k = 0;
    const before = lit(rest.slice(0, at))
      .replace(/\[[^\]]+\]/, '[{thread}]')
      .replace(/[^\s[\]():|;,<>{}]+(?![^{]*\})/g, () => (k++ ? '{*}' : '{source}'));
    hasSource = k > 0;
    out += before + '{level}';
    rest = rest.slice(at + lv[1].length);
  }
  const logger = !hasSource && /^(\]?\s+)(\S+)(\s+-\s+)/.exec(rest); // ... INFO  com.example.Thing - message
  if (logger) return (out + logger[1] + '{source}' + logger[3] + '{message}').replace(/^\s+/, '');
  const sep = /^[\s\]|:)>-]*/.exec(rest)[0];
  return (out + lit(sep) + '{message}').replace(/^\s+/, '');
}

/** Sample lines read with the layout being written (vals: each line's fields from layout-worker.js): what the preview shows. */
function previewLayoutLines(def, lines, vals) {
  const rows = [];
  let entry = false;
  lines.forEach((line, i) => {
    const e = vals ? parseCustomLine(def, line, vals.at(i)) : null;
    if (e) {
      entry = true;
      rows.push({ ok: true, e, line });
    } else rows.push({ ok: false, cont: entry && def.unmatched !== 'own' && !findStamp(line, { lines: [line] }), line });
  });
  return rows;
}

/** The preview: the pattern runs over the sample lines in layout-worker.js (it may be one that never ends). */
function renderLayoutPreview() {
  if (!layoutDlg) return;
  const q = (s) => layoutDlg.root.querySelector(s);
  const def = layoutFromDialog();
  const lines = q('#ld-sample').value.split(/\r?\n/).filter((l) => l.trim()).slice(0, 30);
  const k = compileLayout(def);
  if (layoutDlg.job && layoutDlg.job.cancel) layoutDlg.job.cancel();
  layoutDlg.job = null;
  if (!k.re || !lines.length) {
    drawLayoutPreview(def, lines, k, null, '');
    return;
  }
  const dlg = layoutDlg;
  const fit = q('#ld-fit');
  const wait = setTimeout(() => {
    if (layoutDlg === dlg && dlg.job === job) fit.textContent = 'Reading the sample lines…';
  }, 300);
  const job = runLayoutJob(k, lines, 'groups', (j) => {
    clearTimeout(wait);
    if (layoutDlg !== dlg || dlg.job !== j || j.status === 'cancelled') return;
    dlg.job = null;
    if (j.status === 'done') {
      dlg.stopped = null;
      drawLayoutPreview(def, lines, k, j.out, '');
    } else {
      dlg.stopped = { key: k.key, reason: j.reason };
      drawLayoutPreview(def, lines, k, null, 'The pattern was stopped: ' + j.reason + ' on the sample lines. Patterns with a repeat inside a repeat, such as (\\w+\\s?)*, can take that long; make the repeated part simpler.');
    }
  });
  dlg.job = job;
}

function drawLayoutPreview(def, lines, k, vals, stopped) {
  const q = (s) => layoutDlg.root.querySelector(s);
  const rows = previewLayoutLines(def, lines, vals);
  const err = q('#ld-error');
  const msg = k.error || stopped;
  err.textContent = msg ? '⚠ ' + msg : '';
  err.classList.toggle('hidden', !msg);
  const names = [];
  for (const r of rows) if (r.ok) for (const nm of Object.keys(r.e.f)) if (!names.includes(nm)) names.push(nm);
  const fits = rows.filter((r) => r.ok).length;
  q('#ld-fit').textContent = lines.length ? fits + ' of ' + lines.length + ' sample lines fit the pattern' + (rows.some((r) => r.cont) ? '; lines that don’t fit join the entry above them.' : '.') : 'Paste a few lines of the log above to see how they are read.';
  const head = ['', 'Time', 'Level', 'Source'].concat(names, ['Message']);
  let html = '<table><thead><tr>' + head.map((h) => '<th>' + escapeHtml(h) + '</th>').join('') + '</tr></thead><tbody>';
  rows.forEach((r, n) => {
    if (!r.ok) {
      html += '<tr class="' + (r.cont ? 'cont' : 'nofit') + '"><td>' + (n + 1) + '</td><td colspan="' + (head.length - 1) + '">' + (r.cont ? '↳ part of the entry above: ' : '✕ doesn’t fit: ') + escapeHtml(r.line) + '</td></tr>';
      return;
    }
    const e = r.e;
    let time = e.ts;
    if (e.t !== undefined && e.t !== null) time = fmtTime(e.t) + (/[.,]\d/.test(e.ts) ? ',' + String(new Date(e.t).getUTCMilliseconds()).padStart(3, '0') : '');
    else if (e.ts && def.timeFormat) time = e.ts + '  ⚠ not in the time format';
    else if (e.ts) {
      const st = findStamp(e.ts, { lines });
      if (st) time = fmtTime(st.t) + (/[.,]\d/.test(st.s) ? ',' + String(new Date(st.t).getUTCMilliseconds()).padStart(3, '0') : '');
    }
    const lvCls = e.lv === 'error' || e.lv === 'fatal' || e.lv === 'critical' ? 'lv-error' : e.lv === 'warning' ? 'lv-warning' : '';
    const cells = [String(n + 1), time, e.lv, e.src].concat(names.map((nm) => (e.f[nm] === undefined ? '' : e.f[nm])), [e.msg]);
    html += '<tr>' + cells.map((v, x) => '<td' + (x === 2 && lvCls ? ' class="' + lvCls + '"' : '') + '>' + escapeHtml(String(v)) + '</td>').join('') + '</tr>';
  });
  html += '</tbody></table>';
  q('#ld-preview').innerHTML = html;
}

function layoutFromDialog() {
  const q = (s) => layoutDlg.root.querySelector(s);
  return {
    name: q('#ld-name').value,
    pattern: q('#ld-pattern').value,
    timeFormat: q('#ld-time').value,
    levels: q('#ld-levels').value,
    unmatched: q('#ld-unmatched').value,
    files: q('#ld-files').value,
  };
}

/** New layout (id null) or edit one of yours. The sample lines come from the tab on screen. */
function openLayoutDialog(id) {
  closeLayoutDialog();
  const editing = id ? customLayouts().find((d) => d.id === id) || null : null;
  const doc = getActive();
  const sample = layoutSampleLines(doc);
  const ownerDoc = advPane.ownerDocument;
  const root = ownerDoc.createElement('div');
  root.className = 'modal layout-dlg';
  root.setAttribute('role', 'dialog');
  root.setAttribute('aria-modal', 'true');
  root.setAttribute('aria-labelledby', 'ld-title');
  const help = (t) => '<div class="ld-help">' + t + '</div>';
  root.innerHTML =
    '<div class="modal-panel layout-panel">' +
    '<div class="modal-head"><span id="ld-title">' + (editing ? 'Edit log layout' : 'New log layout') + '</span></div>' +
    '<div class="modal-body">' +
    '<div class="ld-grid">' +
    '<label for="ld-name">Name</label><div><input id="ld-name" type="text" placeholder="e.g. Recorder device log" /></div>' +
    '<label for="ld-pattern">Pattern</label><div><input id="ld-pattern" type="text" class="mono" spellcheck="false" />' +
    help('Describe one line. <b>{time}</b>, <b>{level}</b>, <b>{source}</b> and <b>{message}</b> fill those columns; any other name, such as <b>{thread}</b> or <b>{device}</b>, becomes a column of its own; <b>{*}</b> skips text. Everything else must be in the line as written, e.g. <code>{time} [{thread}] {level} {source} - {message}</code>. For anything harder, a regular expression in slashes with named groups: <code>/^(?&lt;time&gt;\\S+) (?&lt;level&gt;\\w)/</code>') +
    '</div>' +
    '<label for="ld-time">Time format</label><div><input id="ld-time" type="text" class="mono" list="ld-time-list" placeholder="Automatic" spellcheck="false" /><datalist id="ld-time-list">' + LAYOUT_TIME_FORMATS.map((f) => '<option value="' + escapeAttr(f) + '"></option>').join('') + '</datalist>' +
    help('Leave empty for the usual formats. Otherwise yyyy, MM, MMM (Dec), dd, HH, hh + tt (AM/PM), mm, ss, fff (fractions), text in quotes as written, e.g. <code>yyyyMMdd\'T\'HHmmss</code>; or <b>epoch</b> / <b>epoch ms</b> for seconds / milliseconds since 1970.') +
    '</div>' +
    '<label for="ld-levels">Level words</label><div><input id="ld-levels" type="text" class="mono" placeholder="E=error, W=warning, I=info, D=debug" spellcheck="false" />' +
    help('Words this log uses for its levels. Words not listed are read as usual (warn, ERR, fatal...); anything else counts as Info.') +
    '</div>' +
    '<label for="ld-unmatched">Other lines</label><div><select id="ld-unmatched"><option value="continue">belong to the entry above (stack traces, long messages)</option><option value="own">are lines of their own (level Other)</option></select></div>' +
    '<label for="ld-files">Use for files</label><div><input id="ld-files" type="text" class="mono" placeholder="*_device.log; recorder*.txt" spellcheck="false" />' +
    help('Optional: files with these names (* and ? as wildcards, ; between names) open as logs with this layout. Other files use it when it fits them best.') +
    '</div>' +
    '</div>' +
    '<h3>Sample lines <span class="ld-note">(from ' + escapeHtml(doc ? tabTitle(doc) : 'this tab') + '; change them as you like)</span></h3>' +
    '<textarea id="ld-sample" class="mono" rows="5" spellcheck="false" wrap="off"></textarea>' +
    '<div id="ld-error" class="ld-error hidden"></div>' +
    '<h3>Preview <span id="ld-fit" class="ld-note"></span></h3>' +
    '<div id="ld-preview" class="ld-preview"></div>' +
    '</div>' +
    '<div class="modal-foot">' +
    (editing ? '<button id="ld-delete">Delete</button>' : '') +
    '<span class="spacer"></span><button id="ld-cancel">Cancel</button><button id="ld-save" class="primary">Save</button>' +
    '</div></div>';
  ownerDoc.body.appendChild(root);
  layoutDlg = { root, editing, timer: 0, job: null, stopped: null };
  const q = (s) => root.querySelector(s);
  const src = editing || { name: '', pattern: suggestLayoutPattern(sample[0]), timeFormat: '', levels: '', unmatched: 'continue', files: '' };
  q('#ld-name').value = src.name;
  q('#ld-pattern').value = src.pattern;
  q('#ld-time').value = src.timeFormat || '';
  q('#ld-levels').value = src.levels || '';
  q('#ld-unmatched').value = src.unmatched === 'own' ? 'own' : 'continue';
  q('#ld-files').value = src.files || '';
  q('#ld-sample').value = sample.join('\n');
  const later = () => {
    clearTimeout(layoutDlg.timer);
    layoutDlg.timer = setTimeout(renderLayoutPreview, 150);
  };
  root.addEventListener('input', later);
  root.addEventListener('change', later);
  q('#ld-cancel').addEventListener('click', closeLayoutDialog);
  q('#ld-save').addEventListener('click', saveLayoutDialog);
  if (editing) q('#ld-delete').addEventListener('click', () => deleteLayout(editing.id));
  root.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      closeLayoutDialog();
    } else if (e.key === 'Enter' && e.target.tagName === 'INPUT') {
      e.preventDefault();
      saveLayoutDialog();
    }
  });
  renderLayoutPreview();
  (editing ? q('#ld-pattern') : q('#ld-name')).focus();
}

function closeLayoutDialog() {
  if (!layoutDlg) return;
  clearTimeout(layoutDlg.timer);
  if (layoutDlg.job && layoutDlg.job.cancel) layoutDlg.job.cancel();
  layoutDlg.root.remove();
  layoutDlg = null;
}

function layoutDialogMessage(text) {
  const err = layoutDlg.root.querySelector('#ld-error');
  err.textContent = '⚠ ' + text;
  err.classList.remove('hidden');
}

function saveLayoutDialog() {
  if (!layoutDlg) return;
  const def = layoutFromDialog();
  const k = compileLayout(def);
  if (!def.name.trim()) {
    layoutDialogMessage('Give the layout a name.');
    layoutDlg.root.querySelector('#ld-name').focus();
    return;
  }
  if (k.error) {
    layoutDialogMessage(k.error);
    return;
  }
  if (layoutDlg.stopped && layoutDlg.stopped.key === k.key) {
    layoutDialogMessage('This pattern was stopped on the sample lines (' + layoutDlg.stopped.reason + '). Make it simpler before saving it.');
    return;
  }
  const id = layoutDlg.editing ? layoutDlg.editing.id : newLayoutId();
  const others = customLayouts().filter((d) => d.id !== id);
  if (others.some((d) => d.name.trim().toLowerCase() === def.name.trim().toLowerCase())) {
    layoutDialogMessage('You already have a layout called “' + def.name.trim() + '”.');
    return;
  }
  const list = customLayouts().slice();
  const at = list.findIndex((d) => d.id === id);
  const saved = cleanLayout(def, id);
  if (at >= 0) list[at] = saved;
  else list.push(saved);
  setCustomLayouts(list);
  closeLayoutDialog();
  findState.logLayout = id; // read this tab with it
  refreshAdvanced();
  scheduleSessionSave();
  flashFindStatus('Saved the layout “' + saved.name + '”.');
}

async function deleteLayout(id) {
  const d = customLayouts().find((x) => x.id === id);
  if (!d) return;
  const ok = await dialogApi.ask('Delete the layout “' + d.name + '”? Tabs read with it go back to Auto.', { title: 'Delete layout', kind: 'warning' });
  if (!ok) return;
  setCustomLayouts(customLayouts().filter((x) => x.id !== id));
  if (findState.logLayout === id) findState.logLayout = 'auto';
  for (const doc of docs) if (doc.findUi && doc.findUi.logLayout === id) doc.findUi.logLayout = 'auto';
  delete findState.colPrefs[id];
  closeLayoutDialog();
  refreshAdvanced();
  scheduleSessionSave();
}

async function exportLayouts() {
  const list = customLayouts();
  if (!list.length) return;
  const path = await dialogApi.save({ filters: [{ name: 'notepad.md log layouts', extensions: ['json'] }], defaultPath: 'notepad.md-log-layouts.json' });
  if (!path) return;
  try {
    await invoke('cmd_write_file', { path, content: JSON.stringify({ kind: 'notepad.md log layouts', version: 1, layouts: list.map((d) => cleanLayout(d, d.id)) }, null, 2) + '\n' });
    flashFindStatus('Exported ' + list.length + ' layout' + (list.length === 1 ? '' : 's') + ' to ' + basename(path) + '.');
  } catch (e) {
    flashFindStatus('Export failed: ' + e);
  }
}

// Limits on layouts (a layouts file is untrusted: it may come from anyone).
const LAYOUT_IMPORT_MAX_BYTES = 1024 * 1024;
const LAYOUT_MAX_COUNT = 200;

/**
 * Adds layouts from a file; one with the same name as one of yours replaces it. Nothing changes
 * unless at least one can be used; items that can't (wrong types, a bad pattern or time format,
 * over the limit) are left out and counted. Returns { added, skipped }; throws when none can be used.
 */
function applyImportedLayouts(data) {
  const raw = Array.isArray(data) ? data : data && typeof data === 'object' && Array.isArray(data.layouts) ? data.layouts : data && typeof data === 'object' && typeof data.pattern === 'string' ? [data] : null;
  if (!raw) throw new Error('This is not a notepad.md log layouts file.');
  const list = customLayouts().slice();
  let n = 0;
  let skipped = 0;
  let full = false;
  for (const item of raw) {
    if (!item || typeof item !== 'object' || Array.isArray(item) || typeof item.pattern !== 'string' || typeof item.name !== 'string' || !item.name.trim()) {
      skipped++;
      continue;
    }
    const clean = cleanLayout(item, 'u:import'); // cut to the stored lengths first, then checked as stored
    if (clean.pattern !== item.pattern || compileLayout(clean).error) {
      skipped++;
      continue;
    }
    const same = list.findIndex((d) => d.name.trim().toLowerCase() === clean.name.toLowerCase());
    if (same < 0 && list.length >= LAYOUT_MAX_COUNT) {
      skipped++;
      full = true;
      continue;
    }
    if (same >= 0) list[same] = cleanLayout(clean, list[same].id);
    else list.push(cleanLayout(clean, newLayoutId()));
    n++;
  }
  if (!n) throw new Error(full ? 'You already have ' + LAYOUT_MAX_COUNT + ' layouts, the most there can be.' : 'The file has no layouts that can be used.');
  setCustomLayouts(list);
  return { added: n, skipped, full };
}

async function importLayouts() {
  const sel = await dialogApi.open({ multiple: false, filters: [{ name: 'notepad.md log layouts', extensions: ['json'] }, { name: 'All Files', extensions: ['*'] }] });
  if (!sel) return;
  const path = Array.isArray(sel) ? sel[0] : sel;
  try {
    const file = await invoke('cmd_read_file', { path });
    const text = String((file && file.content) || '');
    if (text.length > LAYOUT_IMPORT_MAX_BYTES) throw new Error('The file is over 1 MB: a layouts file is much smaller than that.');
    let data;
    try {
      data = JSON.parse(text.replace(/^﻿/, ''));
    } catch {
      throw new Error('This is not a notepad.md log layouts file (it is not valid JSON).');
    }
    const r = applyImportedLayouts(data);
    refreshAdvanced();
    flashFindStatus(
      'Imported ' + r.added + ' layout' + (r.added === 1 ? '' : 's') + ' from ' + basename(path) + '.' +
        (r.skipped ? ' Left out ' + r.skipped + ' that could not be used' + (r.full ? ' (you have ' + LAYOUT_MAX_COUNT + ' layouts, the most there can be)' : '') + '.' : '')
    );
  } catch (e) {
    flashFindStatus('Import failed: ' + (e && e.message ? e.message : e) + ' Your layouts have not changed.');
  }
}
