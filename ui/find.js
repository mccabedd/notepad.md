/* Find bar (bottom of the window), the Advanced pane (a Timeline-style list of lines with
 * Find/Hide/From/To filters, coloured bookmarks and a context menu) and line bookmarks.
 *
 * Loaded BEFORE renderer.js: everything here only touches renderer globals (docs, getActive,
 * editor, preview, ...) inside functions, never at load time. */

const findBar = document.getElementById('find-bar');
const findInput = document.getElementById('find-input');
const replaceInput = document.getElementById('replace-input');
const findPrevBtn = document.getElementById('find-prev');
const findNextBtn = document.getElementById('find-next');
const replaceOneBtn = document.getElementById('replace-one');
const replaceAllBtn = document.getElementById('replace-all');
const findStatus = document.getElementById('find-status');
const findCloseBtn = document.getElementById('find-close');
const advToggle = document.getElementById('find-advanced');

const advPane = document.getElementById('adv-pane');
const advSplitter = document.getElementById('adv-splitter');
const advFrom = document.getElementById('adv-from');
const advTo = document.getElementById('adv-to');
const advFind = document.getElementById('adv-find');
const advHide = document.getElementById('adv-hide');
const advCase = document.getElementById('adv-case');
const advWord = document.getElementById('adv-word');
const advRegex = document.getElementById('adv-regex');
const advWild = document.getElementById('adv-wild');
const advScope = document.getElementById('adv-scope');
const advAddBm = document.getElementById('adv-add-bm');
const advAddBmLabel = document.getElementById('adv-add-bm-label');
const advPrevBm = document.getElementById('adv-prev-bm');
const advNextBm = document.getElementById('adv-next-bm');
const advStatus = document.getElementById('adv-status');
const advClearFilters = document.getElementById('adv-clear-filters');
const advReset = document.getElementById('adv-reset');
const advMax = document.getElementById('adv-max');
const advGrid = document.getElementById('adv-grid');
const advHeader = document.getElementById('adv-header');
const advBody = document.getElementById('adv-body');
const advSpacer = document.getElementById('adv-spacer');
const advRows = document.getElementById('adv-rows');
const advLevelsBtn = document.getElementById('adv-levels');
const advLevelsPop = document.getElementById('adv-levels-pop');
const advReadable = document.getElementById('adv-readable');
const advLogSummary = document.getElementById('adv-log-summary');

const BOOKMARK_COLOURS = ['Green', 'Orange', 'Red'];
const ADV_ROW_HEIGHT = 22;

const findState = {
  matches: [], // [{s, e}] in the active document
  index: -1,
  rows: [], // Advanced pane rows: { doc, line (0-based), key }
  total: 0,
  selected: new Set(), // row keys
  anchor: -1,
  current: -1,
  sortKey: 'line',
  sortDir: 1,
  addBookmarks: false,
  paneHeight: 260,
  maximised: false,
  navLine: null, // { docId, line } briefly highlighted in the editor after jumping to a row
  colWidths: { line: 70, time: 170, file: 160, level: 90, source: 190, review: 175 },
  levels: new Set(['All']), // log view: the ticked entries of "Choose levels" (this tab)
  readableTime: false, // log view: show compact times (20261029T100158) as 2026-10-29 10:01:58 (this tab)
  inSel: null, // { docId, s, e }: "In selection" is on, and this is the text it searches
  history: { find: [], replace: [] }, // most recent first
};

/* ---------- line index (per document, cached by content) ---------- */

const lineCache = new WeakMap();

function lineIndex(doc) {
  let c = lineCache.get(doc);
  if (c && c.content === doc.content) return c;
  const lines = doc.content.split('\n');
  const starts = new Array(lines.length);
  let pos = 0;
  for (let i = 0; i < lines.length; i++) {
    starts[i] = pos;
    pos += lines[i].length + 1;
  }
  c = { content: doc.content, lines, starts, times: null, stamps: null, firstDay: null };
  lineCache.set(doc, c);
  return c;
}

function lineOf(c, pos) {
  let lo = 0;
  let hi = c.starts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (c.starts[mid] <= pos) lo = mid;
    else hi = mid - 1;
  }
  return lo;
}

/* ---------- timestamps (for the Time column and time-based From/To) ---------- */

const TS_ISO = /(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,6}))?)?/;
const TS_COMPACT = /\b(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})(?:[.,](\d{1,6}))?\b/;
const TS_TIME = /^[\s\[(]{0,3}(\d{2}):(\d{2}):(\d{2})(?:[.,](\d{1,6}))?\b/;
const DAY_MS = 86400000;

function msOf(y, mo, d, h, mi, s, frac) {
  const ms = frac ? Math.round(Number('0.' + frac) * 1000) : 0;
  return Date.UTC(+y, +mo - 1, +d, +h || 0, +mi || 0, +s || 0, ms);
}

/** Effective time per line: lines without their own timestamp inherit the previous one (log continuations). */
function lineTimes(doc) {
  const c = lineIndex(doc);
  if (c.times) return c;
  const n = c.lines.length;
  c.times = new Array(n);
  c.stamps = new Array(n);
  let last = null;
  let day = null;
  let lastTimeOnly = null;
  for (let i = 0; i < n; i++) {
    const head = c.lines[i].length > 120 ? c.lines[i].slice(0, 120) : c.lines[i];
    let m = TS_ISO.exec(head) || TS_COMPACT.exec(head);
    if (m) {
      const t = msOf(m[1], m[2], m[3], m[4], m[5], m[6], m[7]);
      if (!isNaN(t)) {
        last = t;
        day = t - (t % DAY_MS);
        lastTimeOnly = null;
        if (c.firstDay === null) c.firstDay = day;
        c.stamps[i] = m[0];
        c.times[i] = t;
        continue;
      }
    }
    m = TS_TIME.exec(head);
    if (m) {
      let base = day === null ? 0 : day;
      let t = base + ((+m[1] * 60 + +m[2]) * 60 + +m[3]) * 1000 + (m[4] ? Math.round(Number('0.' + m[4]) * 1000) : 0);
      // Time-only logs: a jump backwards of more than 12 hours means midnight passed.
      if (lastTimeOnly !== null && t < lastTimeOnly - DAY_MS / 2) {
        day = base + DAY_MS;
        t += DAY_MS;
      }
      if (day === null) day = base;
      if (c.firstDay === null) c.firstDay = day;
      lastTimeOnly = t;
      last = t;
      c.stamps[i] = m[0].trim();
      c.times[i] = t;
      continue;
    }
    c.stamps[i] = null;
    c.times[i] = last;
  }
  return c;
}

/* ---------- log view: levels, sources and review flags ---------- */

// The same line formats as the Noxturnal monitoring tool:
//   20261029T100158 sys:info Logger : Started.                       (recording LOG.TXT)
//   CODE;20261029T100158;event message                               (recording LOG.TXT events)
//   2026-10-29 10:01:58,123 [thread] INFO Logger.Name - message      (detailed application log)
// Other logs: a level word near the start of a line that has a time stamp.
const LOG_STANDARD = /^\s*(\d{8}T\d{6})\s+([\w-]+):(info|debug|warning|error|fatal|critical)\s+(.*)$/i;
const LOG_EVENT = /^\s*([^;]+);(\d{8}T\d{6});(event)(?:;|[ \t]+)?(.*)$/i;
const LOG_DETAILED = /^\s*(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2},\d{3}) \[([^\]]+)\]\s+(trace|debug|info|warn|warning|error|fatal|critical)\s+(\S+)\s+-\s+(.*)$/i;
const LOG_GENERIC_LEVEL = /(?:^|[\s[|:(<])(trace|debug|info|information|notice|warn|warning|error|err|fatal|critical|crit)(?=[\s\]|:)>]|$)/i;
const LOG_REVIEW_WORDS = /\b(error|failed|failure|exception|fault|reset reason|not found|missing|calibration required)\b/i;
const LOG_SEVERE = new Set(['warning', 'error', 'fatal', 'critical']);

/** True for .log files, and .txt files with "log" in the name: Advanced Find shows them as a log. */
function isLogDoc(doc) {
  const name = ((doc && doc.path) || '').split(/[\\/]/).pop().toLowerCase();
  return /\.log$/.test(name) || (/\.txt$/.test(name) && name.includes('log'));
}

/** The log view is on when the Advanced pane is open on a log file. */
function logMode() {
  return isLogDoc(getActive());
}

function normaliseLevel(w) {
  w = w.toLowerCase();
  if (w === 'warn') return 'warning';
  if (w === 'err') return 'error';
  if (w === 'crit') return 'critical';
  if (w === 'information' || w === 'notice') return 'info';
  return w;
}

/** Per line: time as logged, level, source and review flag (cached with the line index). */
function logInfo(doc) {
  const c = lineTimes(doc);
  if (c.log) return c.log;
  const n = c.lines.length;
  const stamp = new Array(n);
  const level = new Array(n);
  const source = new Array(n);
  const review = new Array(n);
  const counts = { error: 0, warning: 0, info: 0, debug: 0, trace: 0, event: 0, other: 0, review: 0 };
  let detailed = 0;
  for (let i = 0; i < n; i++) {
    const line = c.lines[i];
    if (!line.trim()) {
      stamp[i] = level[i] = source[i] = review[i] = '';
      continue;
    }
    const head = line.length > 4000 ? line.slice(0, 4000) : line;
    let ts = '';
    let lv = 'other';
    let src = 'Unclassified log line';
    let msg = head.trim();
    let m;
    if ((m = LOG_STANDARD.exec(head))) {
      ts = m[1];
      src = m[2];
      lv = m[3].toLowerCase();
      msg = m[4];
    } else if ((m = LOG_EVENT.exec(head))) {
      ts = m[2];
      src = 'Event code ' + m[1].trim() + ' · ' + m[3];
      lv = 'event';
      msg = m[4];
    } else if ((m = LOG_DETAILED.exec(head))) {
      ts = m[1];
      lv = normaliseLevel(m[3]);
      src = m[4];
      msg = m[5];
      detailed++;
    } else if (c.stamps[i]) {
      ts = c.stamps[i];
      const g = LOG_GENERIC_LEVEL.exec(head.slice(0, 160));
      if (g) {
        lv = normaliseLevel(g[1]);
        src = '';
      }
    }
    const rv = LOG_SEVERE.has(lv) ? 'Explicit log severity' : LOG_REVIEW_WORDS.test(msg) ? 'Review keyword' : '';
    stamp[i] = ts;
    level[i] = lv;
    source[i] = src;
    review[i] = rv;
    if (lv === 'fatal' || lv === 'critical') counts.error++;
    else counts[lv] = (counts[lv] || 0) + 1;
    if (rv) counts.review++;
  }
  // A file that ends with a line break has an empty last "line": not an entry.
  const entries = n && c.lines[n - 1] === '' ? n - 1 : n;
  c.log = { stamp, level, source, review, counts, entries, detailed: detailed > 0 };
  return c.log;
}

/** "Choose levels" entries: [key, label]. Detailed logs have Trace where recording logs have Events. */
function logLevelOptions(info) {
  return [
    ['All', 'All levels'],
    ['Errors', 'Errors'],
    ['Warnings', 'Warnings'],
    ['Info', 'Info'],
    ['Debug', 'Debug'],
    info && info.detailed ? ['Trace', 'Trace'] : ['Events', 'Events'],
    ['Other', 'Other / unparsed'],
    ['Review', 'Review prompts'],
    ['Bookmarks', 'Bookmarks'],
  ];
}

function logLevelCount(info, key, doc) {
  const k = info.counts;
  switch (key) {
    case 'Errors': return k.error;
    case 'Warnings': return k.warning;
    case 'Info': return k.info;
    case 'Debug': return k.debug;
    case 'Trace': return k.trace;
    case 'Events': return k.event;
    case 'Other': return k.other;
    case 'Review': return k.review;
    case 'Bookmarks': return Object.keys((doc && doc.bookmarks) || {}).length;
    default: return info.entries;
  }
}

/** Whether a line passes "Choose levels" (empty lines only show with All levels, as in the monitoring tool). */
function logLevelMatches(info, i, bookmarked) {
  const sel = findState.levels;
  if (!sel.size || sel.has('All')) return true;
  const lv = info.level[i];
  for (const key of sel) {
    if (key === 'Bookmarks' && bookmarked) return true;
    if (key === 'Errors' && (lv === 'error' || lv === 'fatal' || lv === 'critical')) return true;
    if (key === 'Warnings' && lv === 'warning') return true;
    if (key === 'Info' && lv === 'info') return true;
    if (key === 'Debug' && lv === 'debug') return true;
    if (key === 'Trace' && lv === 'trace') return true;
    if (key === 'Events' && lv === 'event') return true;
    if (key === 'Other' && lv === 'other') return true;
    if (key === 'Review' && info.review[i]) return true;
  }
  return false;
}

/** Readable time: 20261029T100158 -> 2026-10-29 10:01:58 (other formats are already readable). */
function readableStamp(s) {
  if (!s || !findState.readableTime) return s || '';
  const m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})([.,]\d{1,6})?$/.exec(s);
  return m ? m[1] + '-' + m[2] + '-' + m[3] + ' ' + m[4] + ':' + m[5] + ':' + m[6] + (m[7] ? ',' + m[7].slice(1) : '') : s;
}

/** Time column text: in the log view the time as logged (or readable), otherwise the stamp found. */
function timeCellText(r) {
  if (logMode()) return readableStamp(logInfo(r.doc).stamp[r.line] || lineTimes(r.doc).stamps[r.line] || '');
  return lineTimes(r.doc).stamps[r.line] || '';
}

function updateLogSummary() {
  const doc = getActive();
  const on = advancedActive() && logMode();
  advPane.querySelectorAll('.adv-log-only').forEach((el) => el.classList.toggle('hidden', !on));
  advGrid.classList.toggle('log-mode', on);
  if (!on) {
    hideLevelsPopup();
    return;
  }
  const info = logInfo(doc);
  const k = info.counts;
  const name = tabTitle(doc);
  const s = info.detailed
    ? name + ' · ' + fmtCount(info.entries) + ' entries: ' + fmtCount(k.error) + ' errors, ' + fmtCount(k.warning) + ' warnings, ' + fmtCount(k.info) + ' info, ' + fmtCount(k.debug) + ' debug, ' + fmtCount(k.trace) + ' trace, ' + fmtCount(k.other + k.event) + ' other.'
    : name + ' · ' + fmtCount(info.entries) + ' entries: ' + fmtCount(k.error) + ' errors, ' + fmtCount(k.warning) + ' warnings, ' + fmtCount(k.info) + ' info, ' + fmtCount(k.debug + k.trace) + ' debug, ' + fmtCount(k.event + k.other) + ' events/other.';
  advLogSummary.textContent = s + ' Explicit error and warning levels are not a diagnosis.';
  advLogSummary.title = advLogSummary.textContent;
  const sel = findState.levels;
  advLevelsBtn.textContent = (sel.has('All') ? 'Choose levels' : [...sel].map((key) => (logLevelOptions(info).find((o) => o[0] === key) || [key, key])[1]).join(', ')) + ' ▾';
}

function hideLevelsPopup() {
  if (advLevelsPop.classList.contains('hidden')) return;
  advLevelsPop.classList.add('hidden');
  advLevelsBtn.setAttribute('aria-expanded', 'false');
}

function renderLevelsPopup() {
  const doc = getActive();
  const info = logInfo(doc);
  advLevelsPop.innerHTML = logLevelOptions(info)
    .map(([key, label]) =>
      '<label class="' + (key === 'All' ? 'all' : '') + '" role="menuitemcheckbox"><input type="checkbox" data-level="' + key + '"' + (findState.levels.has(key) ? ' checked' : '') + ' /> ' + escapeHtml(label) + '<span class="count">' + fmtCount(logLevelCount(info, key, doc)) + '</span></label>'
    )
    .join('');
}

function showLevelsPopup() {
  renderLevelsPopup();
  advLevelsPop.classList.remove('hidden');
  advLevelsBtn.setAttribute('aria-expanded', 'true');
  const b = advLevelsBtn.getBoundingClientRect();
  const h = advLevelsPop.offsetHeight;
  const below = b.bottom + 2;
  advLevelsPop.style.left = Math.max(4, Math.min(b.left, paneWin().innerWidth - advLevelsPop.offsetWidth - 4)) + 'px';
  advLevelsPop.style.top = (below + h > paneWin().innerHeight - 4 ? Math.max(4, b.top - h - 2) : below) + 'px';
}

function setLogLevel(key, on) {
  const sel = findState.levels;
  if (key === 'All') {
    sel.clear();
    sel.add('All');
  } else {
    sel.delete('All');
    if (on) sel.add(key);
    else sel.delete(key);
    if (!sel.size) sel.add('All');
  }
  renderLevelsPopup();
  refreshFind(false);
  scheduleSessionSave();
}

/* ---------- From / To range ---------- */

function fmtTime(t) {
  const d = new Date(t);
  const p = (n, w = 2) => String(n).padStart(w, '0');
  return d.getUTCFullYear() + '-' + p(d.getUTCMonth() + 1) + '-' + p(d.getUTCDate()) + ' ' + p(d.getUTCHours()) + ':' + p(d.getUTCMinutes()) + ':' + p(d.getUTCSeconds());
}

/** Parses one From/To value. To is inclusive to the precision typed (a minute covers the whole minute). */
function parseBound(text, isTo, c) {
  const s = (text || '').trim();
  if (!s) return null;
  let m;
  if ((m = /^#(\d+)$/.exec(s)) || (m = /^(\d{1,7})$/.exec(s))) {
    const line = Number(m[1]);
    if (line < 1) return { error: 'Line numbers start at 1.' };
    return { kind: 'line', line, label: 'line ' + line.toLocaleString('en-GB') };
  }
  let start = null;
  let unit = 0;
  let timeOnly = false;
  if ((m = /^(\d{4})(\d{2})(\d{2})$/.exec(s)) || (m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s))) {
    start = msOf(m[1], m[2], m[3]);
    unit = DAY_MS;
  } else if ((m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})?$/.exec(s))) {
    start = msOf(m[1], m[2], m[3], m[4], m[5], m[6]);
    unit = m[6] ? 1000 : 60000;
  } else if ((m = /^(\d{4})-(\d{2})-(\d{2})[ T](\d{1,2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,3}))?)?$/.exec(s))) {
    start = msOf(m[1], m[2], m[3], m[4], m[5], m[6], m[7]);
    unit = m[7] ? 1 : m[6] ? 1000 : 60000;
  } else if ((m = /^(\d{1,2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,3}))?)?$/.exec(s))) {
    if (c.firstDay === null) return { error: 'A time on its own (' + s + ') needs timestamps in the file, and none were found.' };
    start = c.firstDay + ((+m[1] * 60 + +m[2]) * 60 + (+m[3] || 0)) * 1000 + (m[4] ? Math.round(Number('0.' + m[4]) * 1000) : 0);
    unit = m[4] ? 1 : m[3] ? 1000 : 60000;
    timeOnly = true;
  }
  if (start === null || isNaN(start)) {
    return { error: 'Could not read “' + s + '” as a line number (e.g. 120 or #120) or a time (e.g. 14:30, 2024-10-14 14:30:05, 20241014).' };
  }
  return { kind: 'time', time: isTo ? start + unit - 1 : start, timeOnly, unit, label: s };
}

function parseRange(fromText, toText, c) {
  const from = parseBound(fromText, false, c);
  const to = parseBound(toText, true, c);
  const res = { active: false, error: null, note: '', desc: '', matches: () => true };
  if (from && from.error) return { ...res, error: from.error };
  if (to && to.error) return { ...res, error: to.error };
  if (!from && !to) return res;
  // Overnight: two times of day where To is earlier than From roll To to the next day.
  if (from && to && from.kind === 'time' && to.kind === 'time' && from.timeOnly && to.timeOnly && to.time < from.time) {
    to.time += DAY_MS;
    res.note = '(To rolls over to the next day.)';
  }
  if (from && to && from.kind === to.kind) {
    const a = from.kind === 'line' ? from.line : from.time;
    const b = to.kind === 'line' ? to.line : to.time;
    if (a > b) return { ...res, error: 'From (' + from.label + ') is after To (' + to.label + ').' };
  }
  res.active = true;
  res.desc = [from ? 'From ' + from.label : '', to ? 'To ' + to.label : ''].filter(Boolean).join(' · ');
  res.matches = (lineNo, time) => {
    for (const [b, isTo] of [[from, false], [to, true]]) {
      if (!b) continue;
      if (b.kind === 'line') {
        if (isTo ? lineNo > b.line : lineNo < b.line) return false;
      } else {
        if (time === null || time === undefined) return false;
        if (isTo ? time > b.time : time < b.time) return false;
      }
    }
    return true;
  };
  return res;
}

/* ---------- matching ---------- */

function splitTerms(s) {
  return (s || '')
    .split(',')
    .map((t) => t.trim())
    .filter(Boolean);
}

function advancedOn() {
  return advToggle.checked;
}

function advancedActive() {
  return !findBar.classList.contains('hidden') && advToggle.checked;
}

let matcherCache = { key: null, value: null };

/** Wildcard term: * stands for any run of characters within a line (a * at either end changes nothing). */
function wildcardSource(term) {
  const core = term.replace(/^\*+|\*+$/g, '');
  return core ? core.split(/\*+/).map(escapeRegExp).join('.*?') : '';
}

/** Hide box terms (lower case); with Wildcard ticked, a term with * in it becomes a pattern. */
function hideMatchers() {
  const wild = advWild.checked && !advRegex.checked;
  return splitTerms(advHide.value)
    .map((t) => t.toLowerCase())
    .map((t) => (wild && t.includes('*') ? (wildcardSource(t) ? { re: new RegExp(wildcardSource(t)) } : null) : t))
    .filter(Boolean);
}

/**
 * Basic mode: the Find text as one term (or a regular expression).
 * Advanced mode: comma-separated terms (any of them), wildcards, or a regular expression.
 * Match case / Whole word / Regex apply in both (the Aa / ab / .* buttons on the find bar are the
 * same settings as the checkboxes in the Advanced pane).
 */
function buildMatcher() {
  const adv = advancedOn();
  const o = { text: findInput.value, adv, mc: advCase.checked, ww: advWord.checked, re: advRegex.checked, wc: adv && !advRegex.checked && advWild.checked };
  const key = JSON.stringify(o);
  if (matcherCache.key === key) return matcherCache.value;
  let value = null;
  if (o.text) {
    let source = o.re ? o.text : (adv ? splitTerms(o.text) : [o.text]).map(o.wc ? wildcardSource : escapeRegExp).filter(Boolean).join('|');
    if (source) {
      if (o.ww) source = '\\b(?:' + source + ')\\b';
      try {
        value = { re: new RegExp(source, 'gm' + (o.mc ? '' : 'i')), regexMode: o.re, error: null };
      } catch (e) {
        value = { re: null, regexMode: o.re, error: 'Invalid regular expression: ' + e.message };
      }
    }
  }
  matcherCache = { key, value };
  return value;
}

function findAllIn(text, re, limit = 50000) {
  const out = [];
  re.lastIndex = 0;
  let m;
  while ((m = re.exec(text))) {
    if (m[0].length === 0) {
      re.lastIndex++;
      continue;
    }
    out.push({ s: m.index, e: m.index + m[0].length });
    if (out.length >= limit) break;
  }
  return out;
}

/* ---------- Advanced pane rows ---------- */

function scopeDocs() {
  if (advScope.value === 'all') return docs.slice();
  const d = getActive();
  return d ? [d] : [];
}

function removedSet(doc) {
  if (!doc.removedLines) doc.removedLines = new Set();
  return doc.removedLines;
}

let lastRangeInfo = { error: null, desc: '', note: '' };

function computeRows() {
  const m = buildMatcher();
  const hide = hideMatchers();
  const rows = [];
  let total = 0;
  lastRangeInfo = { error: null, desc: '', note: '' };
  const log = logMode();
  const levelsOn = log && !findState.levels.has('All');
  for (const doc of scopeDocs()) {
    const c = lineTimes(doc);
    const info = levelsOn ? logInfo(doc) : null;
    // Log view: the empty "line" after a file's last line break is not an entry.
    const n = log && c.lines.length > 1 && c.lines[c.lines.length - 1] === '' ? c.lines.length - 1 : c.lines.length;
    total += n;
    const range = parseRange(advFrom.value, advTo.value, c);
    if (range.error) lastRangeInfo.error = range.error;
    else if (range.active) {
      lastRangeInfo.desc = range.desc;
      if (range.note) lastRangeInfo.note = range.note;
    }
    const useRange = !range.error && range.active;
    let matchLines = null;
    if (m && m.re) {
      matchLines = new Set();
      for (const hit of findAllIn(doc.content, m.re, 200000)) matchLines.add(lineOf(c, hit.s));
    } else if (m && m.error) matchLines = new Set();
    const bms = doc.bookmarks || {};
    const removed = removedSet(doc);
    for (let i = 0; i < n; i++) {
      if (removed.has(i)) continue;
      let ok = true;
      if (useRange && !range.matches(i + 1, c.times[i])) ok = false;
      if (ok && matchLines && !matchLines.has(i)) ok = false;
      if (ok && info && !logLevelMatches(info, i, !!bms[i])) ok = false;
      if (ok && hide.length) {
        const low = c.lines[i].toLowerCase();
        if (hide.some((h) => (h.re ? h.re.test(low) : low.includes(h)))) ok = false;
      }
      // "Add Bookmarks" (as in the Timeline): bookmarked lines are always listed.
      if (!ok && findState.addBookmarks && bms[i]) ok = true;
      if (ok) rows.push({ doc, line: i, key: doc.id + ':' + i });
    }
  }
  sortRows(rows);
  return { rows, total, matcher: m };
}

function sortRows(rows) {
  const k = findState.sortKey;
  const d = findState.sortDir;
  const order = new Map(docs.map((x, i) => [x.id, i]));
  const byDocLine = (a, b) => order.get(a.doc.id) - order.get(b.doc.id) || a.line - b.line;
  let cmp;
  if (k === 'time') {
    cmp = (a, b) => {
      const ta = lineTimes(a.doc).times[a.line];
      const tb = lineTimes(b.doc).times[b.line];
      if (ta == null && tb == null) return byDocLine(a, b);
      if (ta == null) return 1;
      if (tb == null) return -1;
      return (ta - tb) * d || byDocLine(a, b);
    };
  } else if (k === 'file') {
    cmp = (a, b) => tabTitle(a.doc).localeCompare(tabTitle(b.doc)) * d || a.line - b.line;
  } else if (k === 'level' || k === 'source' || k === 'review') {
    cmp = (a, b) => (logInfo(a.doc)[k][a.line] || '').localeCompare(logInfo(b.doc)[k][b.line] || '') * d || byDocLine(a, b);
  } else if (k === 'text') {
    cmp = (a, b) => lineIndex(a.doc).lines[a.line].localeCompare(lineIndex(b.doc).lines[b.line]) * d || byDocLine(a, b);
  } else {
    cmp = (a, b) => byDocLine(a, b) * d;
  }
  rows.sort(cmp);
}

function fmtCount(n) {
  return n.toLocaleString('en-GB');
}

function refreshAdvanced() {
  if (!advancedActive()) return;
  const prevCurrentKey = findState.rows[findState.current] ? findState.rows[findState.current].key : null;
  const { rows, total, matcher } = computeRows();
  findState.rows = rows;
  findState.total = total;
  const keys = new Set(rows.map((r) => r.key));
  for (const k of [...findState.selected]) if (!keys.has(k)) findState.selected.delete(k);
  findState.current = prevCurrentKey ? rows.findIndex((r) => r.key === prevCurrentKey) : -1;
  updateLogSummary();
  updateAdvancedStatus(matcher);
  renderGrid();
  renderHeader();
}

function updateAdvancedStatus(matcher) {
  const shown = findState.rows.length;
  const total = findState.total;
  const unit = logMode() ? ' entries.' : ' lines.';
  let s;
  if (matcher && matcher.error) s = '⚠ ' + matcher.error;
  else if (lastRangeInfo.error) s = '⚠ ' + lastRangeInfo.error + '  The range is not applied; showing ' + fmtCount(shown) + ' of ' + fmtCount(total) + unit;
  else
    s = 'Showing ' + fmtCount(shown) + ' of ' + fmtCount(total) + unit + (lastRangeInfo.desc ? '  ' + lastRangeInfo.desc : '') + (lastRangeInfo.note ? ' ' + lastRangeInfo.note : '');
  const removed = scopeDocs().reduce((n, d) => n + removedSet(d).size, 0);
  if (removed) s += '  ' + fmtCount(removed) + ' removed (Reset brings them back).';
  advStatus.textContent = s;
  advStatus.title = s;
}

/* ---------- grid rendering (virtualised: only visible rows exist in the DOM) ---------- */

function highlightLineHtml(text, matcher) {
  const shown = text.length > 2000 ? text.slice(0, 2000) : text;
  if (!matcher || !matcher.re) return escapeHtml(shown);
  const hits = findAllIn(shown, matcher.re, 200);
  if (!hits.length) return escapeHtml(shown);
  let out = '';
  let last = 0;
  for (const h of hits) {
    out += escapeHtml(shown.slice(last, h.s)) + '<mark>' + escapeHtml(shown.slice(h.s, h.e)) + '</mark>';
    last = h.e;
  }
  return out + escapeHtml(shown.slice(last));
}

let gridFrame = 0;
function scheduleGridRender() {
  if (gridFrame) return;
  gridFrame = paneWin().requestAnimationFrame(() => {
    gridFrame = 0;
    renderGrid();
  });
}

function renderGrid() {
  if (advPane.classList.contains('hidden')) return;
  const rows = findState.rows;
  advSpacer.style.height = rows.length * ADV_ROW_HEIGHT + 'px';
  const top = advBody.scrollTop;
  const h = advBody.clientHeight || 200;
  const first = Math.max(0, Math.floor(top / ADV_ROW_HEIGHT) - 5);
  const last = Math.min(rows.length, Math.ceil((top + h) / ADV_ROW_HEIGHT) + 5);
  advRows.style.transform = 'translateY(' + first * ADV_ROW_HEIGHT + 'px)';
  const matcher = buildMatcher();
  const showFile = advScope.value === 'all';
  const log = logMode();
  advGrid.classList.toggle('show-file', showFile);
  let html = '';
  for (let i = first; i < last; i++) {
    const r = rows[i];
    const c = lineTimes(r.doc);
    const bm = (r.doc.bookmarks || {})[r.line];
    const text = c.lines[r.line];
    let cls = 'adv-row' + (i % 2 ? ' alt' : '');
    if (findState.selected.has(r.key)) cls += ' selected';
    if (i === findState.current) cls += ' current';
    if (bm) cls += ' bm bm-' + bm.toLowerCase();
    let logCells = '';
    if (log) {
      const info = logInfo(r.doc);
      const lv = info.level[r.line] || '';
      const lvCls = lv === 'error' || lv === 'fatal' || lv === 'critical' ? ' lv-error' : lv === 'warning' ? ' lv-warning' : '';
      logCells =
        '<span class="c c-level' + lvCls + '">' + escapeHtml(lv) + '</span>' +
        '<span class="c c-source">' + escapeHtml(info.source[r.line] || '') + '</span>' +
        '<span class="c c-review">' + escapeHtml(info.review[r.line] || '') + '</span>';
    }
    html +=
      '<div class="' + cls + '" data-i="' + i + '">' +
      '<span class="c c-line">' + (r.line + 1) + '</span>' +
      '<span class="c c-time">' + escapeHtml(timeCellText(r)) + '</span>' +
      (showFile ? '<span class="c c-file">' + escapeHtml(tabTitle(r.doc)) + '</span>' : '') +
      logCells +
      '<span class="c c-text" title="' + escapeHtml(text.slice(0, 500)).replace(/"/g, '&quot;') + '">' + highlightLineHtml(text, matcher) + '</span>' +
      '</div>';
  }
  advRows.innerHTML = html;
  if (!rows.length) {
    advRows.innerHTML = '<div class="adv-empty">' + (findInput.value || advFrom.value || advTo.value || advHide.value || (log && !findState.levels.has('All')) ? 'No lines match the filters.' : 'This document is empty.') + '</div>';
  }
}

const COLUMNS = [
  { key: 'line', label: 'Line #', cls: 'c-line' },
  { key: 'time', label: 'Time', cls: 'c-time' },
  { key: 'file', label: 'File', cls: 'c-file' },
  { key: 'text', label: 'Text', cls: 'c-text' },
];

// Log view: the columns of the monitoring tool's LOG.TXT tab.
const LOG_COLUMNS = [
  { key: 'line', label: 'Line #', cls: 'c-line' },
  { key: 'time', label: 'Time (as logged)', cls: 'c-time' },
  { key: 'file', label: 'File', cls: 'c-file' },
  { key: 'level', label: 'Level', cls: 'c-level' },
  { key: 'source', label: 'Source', cls: 'c-source' },
  { key: 'review', label: 'Review flag', cls: 'c-review' },
  { key: 'text', label: 'Original log line', cls: 'c-text' },
];

function renderHeader() {
  const log = logMode();
  if (!log && ['level', 'source', 'review'].includes(findState.sortKey)) {
    findState.sortKey = 'line';
    findState.sortDir = 1;
  }
  advHeader.innerHTML = (log ? LOG_COLUMNS : COLUMNS).map((col) => {
    const arrow = findState.sortKey === col.key ? (findState.sortDir > 0 ? ' ▲' : ' ▼') : '';
    const resizer = col.key === 'text' ? '' : '<span class="col-resize" data-col="' + col.key + '"></span>';
    return '<span class="c ' + col.cls + '" data-sort="' + col.key + '">' + col.label + arrow + resizer + '</span>';
  }).join('');
  applyColumnWidths();
}

let measureCtx = null;
/** Width a column needs for its header and its longest cell (every listed row, not just the visible ones). */
function autoFitColumn(col) {
  if (!col || col === 'text') return;
  if (!measureCtx) measureCtx = document.createElement('canvas').getContext('2d');
  const sample = advRows.querySelector('.adv-row .c') || null;
  const cellFont = sample ? paneWin().getComputedStyle(sample).font : '12px Consolas, monospace';
  const headEl = advHeader.querySelector('.c-' + col);
  const headFont = headEl ? paneWin().getComputedStyle(headEl).font : '600 12.5px Segoe UI, sans-serif';
  measureCtx.font = headFont;
  let max = headEl ? measureCtx.measureText(headEl.textContent).width + 14 : 0; // + room for the sort arrow
  measureCtx.font = cellFont;
  const seen = new Set();
  const rows = findState.rows.length > 100000 ? findState.rows.slice(0, 100000) : findState.rows;
  for (const r of rows) {
    const t = cellTextFor(r, col, null);
    if (!t || seen.has(t)) continue;
    seen.add(t);
    const w = measureCtx.measureText(t).width;
    if (w > max) max = w;
  }
  findState.colWidths[col] = Math.round(Math.max(40, Math.min(1000, max + 18))); // padding 8 + 8, border
  applyColumnWidths();
  scheduleSessionSave();
}

function applyColumnWidths() {
  for (const [k, w] of Object.entries(findState.colWidths)) advGrid.style.setProperty('--col-' + k, w + 'px');
}

/* ---------- selection & navigation ---------- */

function selectOnly(i) {
  findState.selected.clear();
  if (findState.rows[i]) findState.selected.add(findState.rows[i].key);
  findState.anchor = i;
  findState.current = i;
}

function selectRange(a, b, additive) {
  if (!additive) findState.selected.clear();
  const [lo, hi] = a < b ? [a, b] : [b, a];
  for (let i = lo; i <= hi; i++) if (findState.rows[i]) findState.selected.add(findState.rows[i].key);
  findState.current = b;
}

function selectedRows() {
  const rows = findState.rows.filter((r) => findState.selected.has(r.key));
  if (!rows.length && findState.rows[findState.current]) rows.push(findState.rows[findState.current]);
  return rows;
}

function scrollRowIntoView(i) {
  const top = i * ADV_ROW_HEIGHT;
  if (top < advBody.scrollTop) advBody.scrollTop = top;
  else if (top + ADV_ROW_HEIGHT > advBody.scrollTop + advBody.clientHeight) advBody.scrollTop = top + ADV_ROW_HEIGHT - advBody.clientHeight;
}

/** Shows a document position in the editor (and preview) without necessarily moving keyboard focus. */
function revealRange(doc, s, e, focusEditor) {
  if (doc.id !== activeId) setActiveTab(doc.id);
  const editorShown = layoutMode !== 'preview-only';
  if (editorShown) {
    if (focusEditor) editor.focus();
    editor.setSelectionRange(s, e);
    renderEditorOverlay();
    scrollEditorToOffset(s);
  }
  if (previewVisible()) scrollPreviewToOffset(doc, s);
}

function revealRow(i, focusEditor) {
  const r = findState.rows[i];
  if (!r) return;
  const c = lineIndex(r.doc);
  findState.navLine = { docId: r.doc.id, line: r.line };
  const s = c.starts[r.line];
  revealRange(r.doc, s, s + c.lines[r.line].length, focusEditor);
  scheduleOverlay();
}

function rangeAtTextOffset(root, pos) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let n;
  let base = 0;
  while ((n = walker.nextNode())) {
    const len = n.nodeValue.length;
    if (pos <= base + len) {
      const r = document.createRange();
      r.setStart(n, Math.max(0, pos - base));
      r.collapse(true);
      return r;
    }
    base += len;
  }
  return null;
}

function scrollEditorToOffset(pos) {
  if (editor.isCodeMirror) {
    editor.api.scrollToOffset(pos);
    return;
  }
  let y = null;
  if (!editorHighlight.classList.contains('hidden')) {
    const r = rangeAtTextOffset(editorHighlight, pos);
    if (r) {
      const rect = r.getClientRects()[0] || r.getBoundingClientRect();
      const base = editorHighlight.getBoundingClientRect();
      y = rect.top - base.top + editorHighlight.scrollTop;
    }
  }
  // No coloured layer (a huge file): where the line is, with word-wrapped lines worked out.
  if (y === null) y = editorYForOffset(pos);
  const visibleTop = editor.scrollTop;
  if (y < visibleTop + 20 || y > visibleTop + editor.clientHeight - 40) {
    editor.scrollTop = Math.max(0, y - editor.clientHeight / 3);
  }
  editorHighlight.scrollTop = editor.scrollTop;
  if (lineNumbersVisible) renderGutter();
}

function scrollPreviewToOffset(doc, pos) {
  if (preview.classList.contains('code-view')) {
    const code = preview.querySelector('code');
    const r = code && rangeAtTextOffset(code, pos);
    if (r) {
      const rect = r.getClientRects()[0] || r.getBoundingClientRect();
      const base = preview.getBoundingClientRect();
      const y = rect.top - base.top + preview.scrollTop;
      if (y < preview.scrollTop + 20 || y > preview.scrollTop + preview.clientHeight - 40) preview.scrollTop = Math.max(0, y - preview.clientHeight / 3);
      return;
    }
  }
  // Rendered Markdown/BBCode has no exact line mapping: scroll proportionally.
  const ratio = doc.content.length ? pos / doc.content.length : 0;
  preview.scrollTop = ratio * Math.max(0, preview.scrollHeight - preview.clientHeight);
}

/* ---------- bookmarks ---------- */

function bookmarkOf(doc, line) {
  return (doc.bookmarks || {})[line] || null;
}

function setBookmarks(doc, lines, colour) {
  if (!doc.bookmarks) doc.bookmarks = {};
  for (const l of lines) {
    if (colour) doc.bookmarks[l] = colour;
    else delete doc.bookmarks[l];
  }
  bookmarksChanged();
}

function bookmarksChanged() {
  updateLineNumbers();
  scheduleOverlay();
  scheduleSessionSave();
  if (advancedActive()) {
    if (findState.addBookmarks || (logMode() && findState.levels.has('Bookmarks'))) refreshAdvanced();
    else renderGrid();
  }
}

/** Ctrl+Shift+B in the grid: bookmark the selection (current bookmark colour), or remove if every selected row already is one. */
function toggleSelectedBookmarks() {
  const rows = selectedRows();
  if (!rows.length) return;
  const all = rows.every((r) => bookmarkOf(r.doc, r.line));
  setRowsBookmark(rows, all ? null : settings.bookmarkColour);
}

function setRowsBookmark(rows, colour) {
  const byDoc = new Map();
  for (const r of rows) {
    if (!byDoc.has(r.doc)) byDoc.set(r.doc, []);
    byDoc.get(r.doc).push(r.line);
  }
  for (const [doc, lines] of byDoc) setBookmarks(doc, lines, colour);
}

async function clearAllBookmarks(doc) {
  const n = Object.keys(doc.bookmarks || {}).length;
  if (!n) return;
  const ok = await dialogApi.ask('Remove all ' + n + ' bookmark(s) in "' + tabTitle(doc) + '"?', { title: 'Clear Bookmarks', kind: 'warning' });
  if (!ok) return;
  doc.bookmarks = {};
  bookmarksChanged();
}

function caretLine(doc) {
  return lineOf(lineIndex(doc), editor.selectionStart);
}

function toggleBookmarkAtCaret() {
  const doc = getActive();
  if (!doc) return;
  const line = caretLine(doc);
  setBookmarks(doc, [line], bookmarkOf(doc, line) ? null : settings.bookmarkColour);
}

/** Right-click in the bookmark margin: the colour picked also becomes the one a click gives. */
function showBookmarkMarginMenu(x, y, doc, line) {
  const cur = bookmarkOf(doc, line);
  const items = [{ label: 'LINE ' + fmtCount(line + 1), header: true }];
  for (const col of BOOKMARK_COLOURS) {
    items.push({
      label: col,
      dot: col.toLowerCase(),
      checked: cur === col,
      gesture: col === settings.bookmarkColour ? 'Click' : '',
      action: () => {
        setBookmarkColour(col);
        setBookmarks(doc, [line], col);
      },
    });
  }
  items.push('sep');
  items.push({ label: 'Remove bookmark', icon: '✕', disabled: !cur, action: () => setBookmarks(doc, [line], null) });
  items.push({ label: 'Clear all bookmarks in this tab…', icon: '⌫', disabled: !Object.keys(doc.bookmarks || {}).length, action: () => clearAllBookmarks(doc) });
  showContextMenu(x, y, items);
}

/**
 * Search > Bookmark: cut, copy, paste to (replace), remove, remove the others, inverse.
 * Every change to the text is one undo step; bookmarks follow their lines.
 */
async function bookmarkedLinesAction(kind) {
  const doc = getActive();
  if (!doc) return;
  const c = lineIndex(doc);
  const lines = c.lines;
  const n = lines.length;
  const bms = doc.bookmarks || {};
  if (kind === 'inverse') {
    const out = {};
    for (let i = 0; i < n; i++) if (!bms[i]) out[i] = settings.bookmarkColour;
    doc.bookmarks = out;
    bookmarksChanged();
    flashFindStatus(fmtCount(Object.keys(out).length) + ' line(s) bookmarked.');
    return;
  }
  const marked = Object.keys(bms).map(Number).filter((l) => l < n).sort((a, b) => a - b);
  if (!marked.length) {
    flashFindStatus('No bookmarks in this tab. Click in the margin beside a line number, or press Ctrl+F2, to bookmark a line.');
    return;
  }
  const isMarked = new Set(marked);
  const eol = doc.eol === 'crlf' ? '\r\n' : '\n';
  if (kind === 'copy' || kind === 'cut') {
    await clipboard.writeText(marked.map((l) => lines[l] + eol).join(''));
    if (kind === 'copy') {
      flashFindStatus('Copied ' + fmtCount(marked.length) + ' bookmarked line(s).');
      return;
    }
  }
  let clip = '';
  if (kind === 'paste') {
    try {
      clip = ((await clipboard.readText()) || '').replace(/\r\n?/g, '\n');
    } catch (e) {
      clip = '';
    }
  }
  const outLines = [];
  const outBms = {};
  for (let i = 0; i < n; i++) {
    if (kind === 'paste' && isMarked.has(i)) {
      outBms[outLines.length] = bms[i];
      outLines.push(...clip.split('\n'));
    } else if ((kind === 'cut' || kind === 'remove') && isMarked.has(i)) {
      continue;
    } else if (kind === 'remove-others' && !isMarked.has(i)) {
      continue;
    } else {
      if (bms[i]) outBms[outLines.length] = bms[i];
      outLines.push(lines[i]);
    }
  }
  const oldText = doc.content;
  const newText = outLines.join('\n');
  if (newText !== oldText) {
    // Replace only the part that changed, as one edit (one undo step).
    let p = 0;
    const min = Math.min(oldText.length, newText.length);
    while (p < min && oldText.charCodeAt(p) === newText.charCodeAt(p)) p++;
    let so = oldText.length;
    let sn = newText.length;
    while (so > p && sn > p && oldText.charCodeAt(so - 1) === newText.charCodeAt(sn - 1)) {
      so--;
      sn--;
    }
    applyEdit(doc, p, so, newText.slice(p, sn));
  }
  doc.bookmarks = outBms;
  bookmarksChanged();
  const what = { cut: 'Cut', paste: 'Replaced', remove: 'Removed', 'remove-others': 'Kept' }[kind];
  flashFindStatus(what + ' ' + fmtCount(marked.length) + ' bookmarked line(s)' + (kind === 'remove-others' ? ' and removed the rest.' : '.'));
}

/** F2 / Shift+F2 in the editor: jump to the next/previous bookmarked line (wrapping). */
function gotoBookmark(dir) {
  const doc = getActive();
  if (!doc) return;
  const lines = Object.keys(doc.bookmarks || {}).map(Number).sort((a, b) => a - b);
  if (!lines.length) {
    flashFindStatus('No bookmarks in this tab. Ctrl+F2 bookmarks the current line.');
    return;
  }
  const cur = caretLine(doc);
  let target = dir > 0 ? lines.find((l) => l > cur) : [...lines].reverse().find((l) => l < cur);
  if (target === undefined) target = dir > 0 ? lines[0] : lines[lines.length - 1];
  const c = lineIndex(doc);
  findState.navLine = { docId: doc.id, line: target };
  revealRange(doc, c.starts[target], c.starts[target], true);
  scheduleOverlay();
  flashFindStatus('Bookmark at line ' + fmtCount(target + 1) + ' (' + bookmarkOf(doc, target) + ').');
}

/** Timeline-style Previous/Next: moves between blocks of consecutive bookmarked lines that are visible in the list. */
function navigateBookmarkBlock(dir) {
  const visible = new Map(findState.rows.map((r, i) => [r.key, i]));
  const groups = [];
  for (const doc of scopeDocs()) {
    const lines = Object.keys(doc.bookmarks || {}).map(Number).sort((a, b) => a - b);
    let g = null;
    for (const l of lines) {
      if (!g || g.doc !== doc || g.lines[g.lines.length - 1] + 1 !== l) {
        g = { doc, lines: [] };
        groups.push(g);
      }
      g.lines.push(l);
    }
  }
  if (!groups.length) {
    advStatus.textContent = 'No bookmarks yet. Right-click a row (or press Ctrl+Shift+B) to bookmark it.';
    return;
  }
  const cur = findState.rows[findState.current];
  let curGroup = cur ? groups.findIndex((g) => g.doc === cur.doc && g.lines.includes(cur.line)) : -1;
  const order = [];
  if (curGroup >= 0) {
    for (let k = 1; k < groups.length; k++) order.push((((curGroup + dir * k) % groups.length) + groups.length) % groups.length);
  } else if (cur) {
    const docOrder = new Map(docs.map((x, i) => [x.id, i]));
    const pos = (g) => docOrder.get(g.doc.id) * 1e9 + g.lines[0];
    const here = docOrder.get(cur.doc.id) * 1e9 + cur.line;
    let first = dir > 0 ? groups.findIndex((g) => pos(g) > here) : groups.map(pos).map((p, i) => [p, i]).filter(([p]) => p < here).map(([, i]) => i).pop();
    if (first === undefined || first < 0) first = dir > 0 ? 0 : groups.length - 1;
    for (let k = 0; k < groups.length; k++) order.push((first + dir * k + groups.length * 2) % groups.length);
  } else {
    for (let k = 0; k < groups.length; k++) order.push(dir > 0 ? k : groups.length - 1 - k);
  }
  for (const gi of order) {
    const g = groups[gi];
    const target = g.lines.find((l) => visible.has(g.doc.id + ':' + l));
    if (target === undefined) continue;
    const i = visible.get(g.doc.id + ':' + target);
    selectOnly(i);
    scrollRowIntoView(i);
    renderGrid();
    revealRow(i, false);
    advBody.focus();
    advStatus.textContent =
      g.lines.length === 1
        ? 'Bookmark at line ' + fmtCount(target + 1) + '.'
        : 'Bookmarked block: lines ' + fmtCount(g.lines[0] + 1) + '–' + fmtCount(g.lines[g.lines.length - 1] + 1) + ' (' + g.lines.length + ' rows).';
    return;
  }
  advStatus.textContent =
    curGroup >= 0 && groups.length === 1
      ? 'Only one bookmarked block.'
      : curGroup >= 0
      ? 'No other bookmarked blocks are visible with the current filters.'
      : 'No bookmarked rows are visible with the current filters.';
}

/** Keeps bookmarks (and removed rows) on the same text when lines are inserted or deleted above them. */
/**
 * Moves find matches along with an edit (old text [from, to) replaced, length change `delta`)
 * until find runs again, so the highlights stay on their words and, in big files, only the
 * edited line is redrawn. Matches touching the edit are dropped (find re-checks them shortly).
 */
function shiftFindMatches(from, to, delta) {
  const cur = findState.matches[findState.index];
  const out = [];
  for (const m of findState.matches) {
    if (m.e <= from) out.push(m);
    else if (m.s >= to) {
      m.s += delta;
      m.e += delta;
      out.push(m);
    }
  }
  findState.matches = out;
  const i = cur ? out.indexOf(cur) : -1;
  findState.index = i >= 0 ? i : Math.min(findState.index, out.length - 1);
}

function adjustLineAnchors(doc, oldText, newText) {
  const hasBm = doc.bookmarks && Object.keys(doc.bookmarks).length;
  const hasRemoved = doc.removedLines && doc.removedLines.size;
  const hasMatches = doc.id === activeId && findState.matches.length > 0;
  const hasDiag = !!(doc.diag && doc.diag.list.length);
  const hasSel = !!(findState.inSel && findState.inSel.docId === doc.id);
  if (!hasBm && !hasRemoved && !hasMatches && !hasDiag && !hasSel) return;
  let p = 0;
  const min = Math.min(oldText.length, newText.length);
  while (p < min && oldText.charCodeAt(p) === newText.charCodeAt(p)) p++;
  let so = oldText.length;
  let sn = newText.length;
  while (so > p && sn > p && oldText.charCodeAt(so - 1) === newText.charCodeAt(sn - 1)) {
    so--;
    sn--;
  }
  if (hasMatches) shiftFindMatches(p, so, sn - so);
  if (hasSel) shiftInSelection(p, so, sn - so);
  if (hasDiag) shiftDiagnostics(doc, p, so, sn - so);
  if (!hasBm && !hasRemoved) return;
  const countNl = (t, a, b) => {
    let n = 0;
    for (let i = a; i < b; i++) if (t.charCodeAt(i) === 10) n++;
    return n;
  };
  const oldNl = countNl(oldText, p, so);
  const newNl = countNl(newText, p, sn);
  const delta = newNl - oldNl;
  if (!delta) return;
  let startLine = countNl(oldText, 0, p);
  // Text inserted at the very start of a line pushes that line down rather than splitting it.
  if (p === 0 || oldText.charCodeAt(p - 1) === 10) startLine -= 1;
  const remap = (l) => (l <= startLine ? l : l > startLine + oldNl ? l + delta : l <= startLine + newNl ? l : null);
  if (hasBm) {
    const out = {};
    for (const [k, v] of Object.entries(doc.bookmarks)) {
      const nl = remap(Number(k));
      if (nl !== null && nl >= 0) out[nl] = v;
    }
    doc.bookmarks = out;
  }
  if (hasRemoved) {
    const out = new Set();
    for (const l of doc.removedLines) {
      const nl = remap(l);
      if (nl !== null && nl >= 0) out.add(nl);
    }
    doc.removedLines = out;
  }
}

/* ---------- editor decorations (consumed by renderEditorOverlay in renderer.js) ---------- */

/** Non-overlapping, sorted range lists: find hits, bookmarked lines, and the line just navigated to. */
function editorDecorations(doc) {
  const lists = [];
  if (!findBar.classList.contains('hidden') && findState.matches.length) {
    const cur = findState.matches[findState.index];
    lists.push(findState.matches.slice(0, 5000).map((h) => ({ s: h.s, e: h.e, cls: h === cur ? 'find-hit find-current' : 'find-hit' })));
  }
  const bms = doc.bookmarks || {};
  const bmLines = Object.keys(bms).map(Number).sort((a, b) => a - b);
  if (bmLines.length) {
    const c = lineIndex(doc);
    lists.push(
      bmLines
        .filter((l) => l < c.lines.length && c.lines[l].length)
        .map((l) => ({ s: c.starts[l], e: c.starts[l] + c.lines[l].length, cls: 'bm-line bm-' + bms[l].toLowerCase() }))
    );
  }
  if (findState.navLine && findState.navLine.docId === doc.id) {
    const c = lineIndex(doc);
    const l = findState.navLine.line;
    if (l < c.lines.length && c.lines[l].length) lists.push([{ s: c.starts[l], e: c.starts[l] + c.lines[l].length, cls: 'nav-line' }]);
  }
  const diags = typeof diagnosticDecorations === 'function' ? diagnosticDecorations(doc) : [];
  if (diags.length) lists.push(diags);
  return lists.filter((l) => l.length);
}

/* ---------- find bar ---------- */

let flashTimer = 0;
function flashFindStatus(text, ms = 3000) {
  if (findBar.classList.contains('hidden')) {
    statusDirty.textContent = text;
    statusDirty.title = text;
    clearTimeout(flashTimer);
    flashTimer = setTimeout(() => {
      statusDirty.title = '';
      updateStatusBar();
    }, ms);
  } else {
    findStatus.textContent = text;
  }
}

function openFindBar(advanced) {
  findBar.classList.remove('hidden');
  if (advanced !== undefined && advanced !== advToggle.checked) {
    advToggle.checked = advanced;
    applyAdvancedVisibility();
  }
  const selected = lastFocused === 'editor' ? editor.value.slice(editor.selectionStart, editor.selectionEnd) : '';
  if (selected && !selected.includes('\n')) {
    findInput.value = selected;
    advFind.value = selected;
  }
  findInput.focus();
  findInput.select();
  refreshFind(true);
  scheduleSessionSave();
}

function closeFindBar() {
  rememberSearch();
  setInSelection(null);
  findBar.classList.add('hidden');
  applyAdvancedVisibility();
  findState.matches = [];
  findState.index = -1;
  findState.navLine = null;
  clearPreviewFindHighlights();
  scheduleOverlay();
  scheduleSessionSave();
  if (layoutMode === 'preview-only') preview.focus();
  else editor.focus();
}

function applyAdvancedVisibility() {
  const show = advancedActive();
  const out = advPoppedOut();
  advPane.classList.toggle('hidden', !show);
  advSplitter.classList.toggle('hidden', !show || findState.maximised || out);
  document.body.classList.toggle('adv-maximised', show && findState.maximised && !out);
  advFind.parentElement.classList.toggle('hidden', !show);
  advPane.style.height = out ? '' : findState.paneHeight + 'px';
  if (show) {
    renderHeader();
    refreshAdvanced();
  } else updateLogSummary();
  matcherCache.key = null;
}

let findTimer = 0;
/** Debounced: recompute the Advanced rows, then the matches in the active tab. */
function scheduleFindRefresh(reveal = false, delay = 120) {
  if (findBar.classList.contains('hidden')) return;
  clearTimeout(findTimer);
  findTimer = setTimeout(() => refreshFind(reveal), delay);
}

function refreshFind(reveal) {
  clearTimeout(findTimer);
  if (advancedActive()) refreshAdvanced();
  recomputeMatches(reveal);
}

function recomputeMatches(reveal) {
  const doc = getActive();
  const m = buildMatcher();
  let list = [];
  if (findState.inSel && (!doc || findState.inSel.docId !== doc.id)) setInSelection(null); // another tab
  if (doc && m && m.re && !findBar.classList.contains('hidden')) {
    list = inSelectionOnly(doc, findAllIn(doc.content, m.re, 20000));
    if (advancedActive()) {
      // In Advanced mode, Up/Down and Replace only visit lines that are listed (From/To/Hide/removed apply).
      const allowed = new Set(findState.rows.filter((r) => r.doc === doc).map((r) => r.line));
      const c = lineIndex(doc);
      list = list.filter((h) => allowed.has(lineOf(c, h.s)));
    }
  }
  findState.matches = list;
  if (reveal) {
    const caret = layoutMode === 'preview-only' ? 0 : editor.selectionStart;
    const idx = list.findIndex((h) => h.s >= caret);
    findState.index = list.length ? (idx >= 0 ? idx : 0) : -1;
  } else if (findState.index >= list.length) findState.index = list.length ? 0 : -1;
  else if (list.length && findState.index < 0) findState.index = 0;
  updateFindStatus(m);
  if (reveal) highlightCurrentMatch();
  else {
    scheduleOverlay();
    refreshPreviewFindHighlights(false);
  }
}

function updateFindStatus(m) {
  const where = findState.inSel ? ' in selection' : '';
  if (m && m.error) findStatus.textContent = '⚠ Invalid regex';
  else if (findState.matches.length) findStatus.textContent = findState.index + 1 + ' of ' + fmtCount(findState.matches.length) + where;
  else findStatus.textContent = findInput.value ? 'No matches' + where : '';
}

/* ---------- In selection ---------- */

/** Only the hits inside the "In selection" text, when that is on for this tab. */
function inSelectionOnly(doc, hits) {
  const r = findState.inSel;
  if (!r || r.docId !== doc.id) return hits;
  return hits.filter((h) => h.s >= r.s && h.e <= r.e);
}

function setInSelection(range) {
  findState.inSel = range;
  document.getElementById('find-insel').setAttribute('aria-pressed', range ? 'true' : 'false');
}

/** The In selection button: on = remember the editor's selection now (moving to a match changes it later). */
function toggleInSelection() {
  if (findState.inSel) {
    setInSelection(null);
  } else {
    const doc = getActive();
    if (!doc) return;
    if (layoutMode === 'preview-only') {
      flashFindStatus('In selection works on the editor text: switch to Edit or Split view, select some text, then try again.');
      return;
    }
    const s = editor.selectionStart;
    const e = editor.selectionEnd;
    if (e <= s) {
      flashFindStatus('Select some text in the editor first, then click In selection.');
      return;
    }
    setInSelection({ docId: doc.id, s, e });
  }
  refreshFind(true);
}

/** Keeps the In selection range on the same text while it is edited (e.g. by Replace All). */
function shiftInSelection(from, to, delta) {
  const r = findState.inSel;
  if (to <= r.s) {
    r.s += delta;
    r.e += delta;
  } else if (from < r.e) {
    if (from < r.s) r.s = from;
    r.e = to > r.e ? to + delta : r.e + delta;
    if (r.e < r.s) r.e = r.s;
  }
}

/* ---------- Bookmark All ---------- */

/** Bookmarks every line with a match (Advanced filters and In selection apply), in the current colour. */
function bookmarkAllMatches() {
  const doc = getActive();
  const m = buildMatcher();
  if (findBar.classList.contains('hidden') || !doc || !m || !m.re) {
    flashFindStatus('Type something to find first.');
    return;
  }
  rememberSearch();
  let hits = inSelectionOnly(doc, findAllIn(doc.content, m.re, 1000000));
  const c = lineIndex(doc);
  if (advancedActive()) {
    const allowed = new Set(findState.rows.filter((r) => r.doc === doc).map((r) => r.line));
    hits = hits.filter((h) => allowed.has(lineOf(c, h.s)));
  }
  const lines = [...new Set(hits.map((h) => lineOf(c, h.s)))];
  if (!lines.length) {
    flashFindStatus('No matches to bookmark.');
    return;
  }
  setBookmarks(doc, lines, settings.bookmarkColour);
  flashFindStatus('Bookmarked ' + fmtCount(lines.length) + ' line' + (lines.length === 1 ? '' : 's') + ' (' + settings.bookmarkColour.toLowerCase() + ')');
}

/* ---------- recent searches ---------- */

const FIND_HISTORY_MAX = 20;

function pushHistory(list, value) {
  if (!value) return;
  const i = list.indexOf(value);
  if (i === 0) return;
  if (i > 0) list.splice(i, 1);
  list.unshift(value);
  if (list.length > FIND_HISTORY_MAX) list.length = FIND_HISTORY_MAX;
  scheduleSessionSave();
}

/** Called when a search is really used (Enter, F3, Replace, Bookmark All, closing the bar). */
function rememberSearch(withReplace) {
  pushHistory(findState.history.find, findInput.value);
  if (withReplace) pushHistory(findState.history.replace, replaceInput.value);
}

function showFindHistory(kind) {
  const input = kind === 'find' ? findInput : replaceInput;
  const list = findState.history[kind];
  const short = (v) => {
    const one = v.replace(/\s+/g, ' ');
    return one.length > 70 ? one.slice(0, 69) + '…' : one;
  };
  const items = list.length
    ? list.map((v) => ({
        label: short(v),
        checked: v === input.value,
        action: () => {
          input.value = v;
          input.dispatchEvent(new Event('input'));
          input.focus();
          input.select();
        },
      }))
    : [{ label: kind === 'find' ? 'No recent searches' : 'No recent replacements', disabled: true }];
  if (list.length)
    items.push('sep', {
      label: 'Clear this list',
      action: () => {
        findState.history[kind] = [];
        scheduleSessionSave();
      },
    });
  const box = input.parentElement.getBoundingClientRect();
  showContextMenu(box.left, box.top, items);
  // The find bar is at the bottom of the window: open the list upwards, above the box.
  ctxMenu.style.top = Math.max(4, box.top - ctxMenu.offsetHeight - 2) + 'px';
}

function stepMatch(dir) {
  if (findBar.classList.contains('hidden')) {
    openFindBar();
    return;
  }
  rememberSearch();
  if (!findState.matches.length) return;
  findState.index = (findState.index + dir + findState.matches.length) % findState.matches.length;
  updateFindStatus(buildMatcher());
  highlightCurrentMatch();
}

function highlightCurrentMatch() {
  const doc = getActive();
  const hit = findState.matches[findState.index];
  findState.navLine = null;
  if (doc && hit) {
    if (layoutMode !== 'preview-only') {
      editor.setSelectionRange(hit.s, hit.e);
      renderEditorOverlay();
      scrollEditorToOffset(hit.s);
    }
    // Keep the matching row selected in the Advanced list.
    if (advancedActive()) {
      const line = lineOf(lineIndex(doc), hit.s);
      const i = findState.rows.findIndex((r) => r.doc === doc && r.line === line);
      if (i >= 0) {
        selectOnly(i);
        scrollRowIntoView(i);
        renderGrid();
      }
    }
  } else scheduleOverlay();
  refreshPreviewFindHighlights(true);
}

function clearPreviewFindHighlights() {
  if (window.CSS && CSS.highlights) {
    CSS.highlights.delete('find');
    CSS.highlights.delete('find-current');
  }
}

/** All matches in the preview get a soft highlight, the current one a strong one (no DOM changes). */
function refreshPreviewFindHighlights(scrollToCurrent) {
  clearPreviewFindHighlights();
  if (!window.CSS || !CSS.highlights || findBar.classList.contains('hidden') || !previewVisible()) return;
  const m = buildMatcher();
  if (!m || !m.re) return;
  const ranges = [];
  const walker = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) => (n.parentElement && n.parentElement.closest('.code-copy-btn') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
  });
  let node;
  while ((node = walker.nextNode()) && ranges.length < 5000) {
    for (const h of findAllIn(node.nodeValue, m.re, 1000)) {
      const r = document.createRange();
      r.setStart(node, h.s);
      r.setEnd(node, h.e);
      ranges.push(r);
    }
  }
  if (!ranges.length) return;
  CSS.highlights.set('find', new Highlight(...ranges));
  if (findState.index >= 0) {
    // Best effort: the n-th match in the source is usually the n-th in the rendered text.
    const cur = ranges[Math.min(findState.index, ranges.length - 1)];
    CSS.highlights.set('find-current', new Highlight(cur));
    if (scrollToCurrent && layoutMode === 'preview-only') {
      const rect = cur.getBoundingClientRect();
      const base = preview.getBoundingClientRect();
      if (rect.top < base.top || rect.bottom > base.bottom) preview.scrollTop += rect.top - base.top - preview.clientHeight / 3;
    }
  }
}

function replacementFor(matchText, m) {
  if (!m.regexMode) return replaceInput.value;
  return matchText.replace(new RegExp(m.re.source, m.re.flags.replace('g', '')), replaceInput.value);
}

/** Applies a change to a document, keeping the editor's undo history when it is the active one. */
function applyEdit(doc, start, end, text) {
  if (doc.id === activeId) {
    const keepFocus = document.activeElement;
    // Only go through execCommand (which keeps undo) when the editor can really take focus:
    // otherwise insertText would type into whatever else has focus, e.g. the Replace box.
    let done = false;
    if (editor.isCodeMirror) {
      // CodeMirror takes the edit without the focus (the Replace box keeps it), on its undo stack.
      editor.setSelectionRange(start, end);
      done = editor.insertText(text);
    } else if (layoutMode !== 'preview-only') {
      editor.focus();
      if (document.activeElement === editor) {
        editor.setSelectionRange(start, end);
        done = document.execCommand('insertText', false, text);
      }
    }
    if (!done) {
      editor.value = editor.value.slice(0, start) + text + editor.value.slice(end);
      syncFromEditor();
    }
    if (keepFocus && keepFocus !== editor && keepFocus.focus) keepFocus.focus();
  } else {
    doc.content = doc.content.slice(0, start) + text + doc.content.slice(end);
    markDirty(doc);
  }
}

function replaceCurrent() {
  const doc = getActive();
  const m = buildMatcher();
  const hit = findState.matches[findState.index];
  if (!doc || !m || !m.re || !hit) return;
  rememberSearch(true);
  const keepIndex = findState.index;
  applyEdit(doc, hit.s, hit.e, replacementFor(doc.content.slice(hit.s, hit.e), m));
  refreshFind(false);
  findState.index = findState.matches.length ? Math.min(keepIndex, findState.matches.length - 1) : -1;
  updateFindStatus(m);
  highlightCurrentMatch();
}

/** Replace All: the whole active tab, or in Advanced mode every listed line in scope (current tab or all tabs). */
function replaceAll() {
  const m = buildMatcher();
  if (!m || !m.re) return;
  rememberSearch(true);
  const targets = advancedActive() ? scopeDocs() : [getActive()].filter(Boolean);
  let count = 0;
  let tabs = 0;
  for (const doc of targets) {
    let hits = inSelectionOnly(doc, findAllIn(doc.content, m.re, 1000000));
    if (advancedActive()) {
      const allowed = new Set(findState.rows.filter((r) => r.doc === doc).map((r) => r.line));
      const c = lineIndex(doc);
      hits = hits.filter((h) => allowed.has(lineOf(c, h.s)));
    }
    if (!hits.length) continue;
    let out = '';
    let last = 0;
    for (const h of hits) {
      out += doc.content.slice(last, h.s) + replacementFor(doc.content.slice(h.s, h.e), m);
      last = h.e;
    }
    out += doc.content.slice(last);
    applyEdit(doc, 0, doc.content.length, out);
    count += hits.length;
    tabs++;
  }
  refreshFind(false);
  findStatus.textContent = 'Replaced ' + fmtCount(count) + (tabs > 1 ? ' in ' + tabs + ' tabs' : '');
}

/* ---------- context menu & keyboard for the Advanced list ---------- */

function appendTerm(box, value) {
  const v = value.replace(/,/g, ' ').trim();
  if (!v) return;
  box.value = box.value.trim() ? box.value.replace(/[,\s]+$/, '') + ', ' + v : v;
  box.dispatchEvent(new Event('input'));
}

function rangeValueFor(r) {
  const stamp = lineTimes(r.doc).stamps[r.line];
  return stamp || '#' + (r.line + 1);
}

function copyRows(rows, what) {
  const text = rows
    .map((r) => {
      const c = lineTimes(r.doc);
      if (what === 'numbers') return String(r.line + 1);
      if (what === 'table') {
        if (logMode()) {
          const info = logInfo(r.doc);
          return [r.line + 1, timeCellText(r), tabTitle(r.doc), info.level[r.line], info.source[r.line], info.review[r.line], c.lines[r.line]].join('\t');
        }
        return [r.line + 1, c.stamps[r.line] || '', tabTitle(r.doc), c.lines[r.line]].join('\t');
      }
      return c.lines[r.line];
    })
    .join('\n');
  clipboard.writeText(text);
  advStatus.textContent = 'Copied ' + fmtCount(rows.length) + (what === 'numbers' ? ' line number(s).' : ' line(s).');
}

function removeRows(rows) {
  for (const r of rows) removedSet(r.doc).add(r.line);
  findState.selected.clear();
  refreshAdvanced();
  recomputeMatches(false);
}

function cellTextFor(r, col, rowEl) {
  const c = lineTimes(r.doc);
  if (col === 'line') return String(r.line + 1);
  if (col === 'time') return timeCellText(r);
  if (col === 'file') return tabTitle(r.doc);
  if (col === 'level' || col === 'source' || col === 'review') return logInfo(r.doc)[col][r.line] || '';
  const sel = paneWin().getSelection();
  const selText = sel && rowEl && rowEl.contains(sel.anchorNode) ? sel.toString().trim() : '';
  return selText || c.lines[r.line].trim();
}

function quoteLabel(v) {
  v = v.replace(/\s+/g, ' ');
  return '“' + (v.length > 40 ? v.slice(0, 39) + '…' : v) + '”';
}

function showRowMenu(x, y, rowEl, col) {
  const rows = selectedRows();
  if (!rows.length) return;
  const many = rows.length > 1;
  const r = findState.rows[Number(rowEl.dataset.i)] || rows[0];
  const c = lineTimes(r.doc);
  const common = rows.map((x) => bookmarkOf(x.doc, x.line)).reduce((a, b) => (a === b ? a : undefined));
  const title = many
    ? fmtCount(rows.length) + ' ROWS SELECTED'
    : ['LINE ' + fmtCount(r.line + 1), c.stamps[r.line], advScope.value === 'all' ? tabTitle(r.doc) : null].filter(Boolean).join(' · ').toUpperCase();
  const cell = many ? '' : cellTextFor(r, col, rowEl);
  const rv = many ? null : rangeValueFor(r);
  const items = [{ label: title, header: true }];
  items.push({
    label: common ? 'Bookmark  ·  ' + common : 'Bookmark',
    icon: '⚑',
    submenu: [
      ...BOOKMARK_COLOURS.map((col2) => ({ label: col2, dot: col2.toLowerCase(), checked: common === col2, gesture: col2 === settings.bookmarkColour ? 'Ctrl+Shift+B' : '', action: () => { setBookmarkColour(col2); setRowsBookmark(rows, col2); } })),
      'sep',
      { label: many ? 'Remove bookmarks from selection' : 'Remove bookmark', icon: '✕', disabled: !many && !common, action: () => setRowsBookmark(rows, null) },
      { label: 'Clear all bookmarks in this file…', icon: '⌫', disabled: !Object.keys(r.doc.bookmarks || {}).length, action: () => clearAllBookmarks(r.doc) },
    ],
  });
  items.push({ label: many ? 'Remove ' + fmtCount(rows.length) + ' rows from the list' : 'Remove from the list', icon: '✕', gesture: 'Delete', action: () => removeRows(rows) });
  items.push('sep');
  if (cell) items.push({ label: 'Copy ' + quoteLabel(cell), icon: '⧉', action: () => clipboard.writeText(cell) });
  items.push({ label: many ? 'Copy ' + fmtCount(rows.length) + ' lines' : 'Copy line', icon: '⧉', gesture: 'Ctrl+C', action: () => copyRows(rows, 'text') });
  items.push({ label: many ? 'Copy line numbers' : 'Copy line number', icon: '#', gesture: 'Ctrl+Shift+C', action: () => copyRows(rows, 'numbers') });
  items.push({ label: logMode() ? 'Copy as table (line, time, file, level, source, review flag, text)' : 'Copy as table (line, time, file, text)', icon: '⧉', action: () => copyRows(rows, 'table') });
  items.push('sep');
  if (rv) {
    items.push({ label: 'Show from here   (' + rv + ')', icon: '↓', action: () => setFilterBox(advFrom, rv) });
    items.push({ label: 'Show up to here   (' + rv + ')', icon: '↑', action: () => setFilterBox(advTo, rv) });
  }
  if (cell && cell.length <= 120) {
    items.push({
      label: 'Filter by ' + quoteLabel(cell),
      icon: '⎽',
      submenu: [
        { label: 'Show only rows containing this', icon: '◉', disabled: advRegex.checked, action: () => appendTerm(advFind, cell) },
        { label: 'Hide rows containing this', icon: '◌', action: () => appendTerm(advHide, cell) },
      ],
    });
  }
  items.push('sep');
  items.push({ label: 'Go to line', icon: '↵', gesture: 'Enter', disabled: many, action: () => revealRow(Number(rowEl.dataset.i), true) });
  items.push({ label: 'Select all listed rows', icon: '☷', gesture: 'Ctrl+A', action: selectAllRows });
  showContextMenu(x, y, items, advPane.ownerDocument);
}

function setFilterBox(box, value) {
  box.value = value;
  box.dispatchEvent(new Event('input'));
}

function selectAllRows() {
  findState.rows.forEach((r) => findState.selected.add(r.key));
  renderGrid();
}

function onGridKeyDown(e) {
  const n = findState.rows.length;
  const ctrl = e.ctrlKey || e.metaKey;
  let handled = true;
  const move = (to) => {
    to = Math.max(0, Math.min(n - 1, to));
    if (e.shiftKey) selectRange(findState.anchor < 0 ? to : findState.anchor, to, false);
    else selectOnly(to);
    scrollRowIntoView(to);
    renderGrid();
    revealRow(to, false);
  };
  const page = Math.max(1, Math.floor(advBody.clientHeight / ADV_ROW_HEIGHT) - 1);
  if (!n && !ctrl) return;
  if (e.key === 'ArrowDown') move(findState.current + 1);
  else if (e.key === 'ArrowUp') move(findState.current - 1);
  else if (e.key === 'PageDown') move(findState.current + page);
  else if (e.key === 'PageUp') move(findState.current - page);
  else if (e.key === 'Home' && ctrl) move(0);
  else if (e.key === 'End' && ctrl) move(n - 1);
  else if (e.key === 'Enter') revealRow(findState.current, true);
  else if (e.key === 'Delete' && !ctrl) removeRows(selectedRows());
  else if (ctrl && !e.shiftKey && !e.altKey && e.code === 'KeyA') selectAllRows();
  else if (ctrl && !e.altKey && e.code === 'KeyC') copyRows(selectedRows(), e.shiftKey ? 'numbers' : 'text');
  else if (ctrl && e.shiftKey && !e.altKey && e.code === 'KeyB') toggleSelectedBookmarks();
  else if (e.key === 'Escape') {
    if (layoutMode === 'preview-only') preview.focus();
    else editor.focus();
  } else handled = false;
  if (handled) {
    e.preventDefault();
    e.stopPropagation();
  }
}

/* ---------- remembered state ---------- */

/* ---------- pop-out window ---------- */

// The pop-out button moves the Advanced Find pane itself (the same elements, with all their
// handlers) into a window of its own, and back. The window is opened by this page, so the code
// here keeps running it: filters, rows, bookmarks and jumping to a line all work as before.
const advPopBtn = document.getElementById('adv-popout');
let advPopup = null; // the pop-out window while the pane is in it
let advPopTimer = 0;
let advPopObserver = null;

/** The window the Advanced pane is in now. */
function paneWin() {
  return advPane.ownerDocument.defaultView || window;
}

function advPoppedOut() {
  return !!advPopup;
}

/** The page's styles, as text (the pop-out window doesn't load files of its own). */
function pageCssText() {
  let css = '';
  for (const sheet of document.styleSheets) {
    try {
      for (const rule of sheet.cssRules) css += rule.cssText + '\n';
    } catch (e) {
      /* not readable: skip */
    }
  }
  return css;
}

/** Theme, colours and settings classes follow the main window. */
function syncPopupLook() {
  const w = advPopup;
  if (!w || w.closed) return;
  const d = w.document;
  for (const a of document.documentElement.attributes) d.documentElement.setAttribute(a.name, a.value);
  d.body.className = document.body.className.replace(/\badv-maximised\b/g, '') + ' adv-popout-body';
  d.body.style.cssText = document.body.style.cssText;
}

function updatePopButton() {
  const out = advPoppedOut();
  advPopBtn.classList.toggle('popped', out);
  advPopBtn.title = out ? 'Put Advanced Find back into the main window' : 'Pop out: move Advanced Find into its own window';
  advPopBtn.setAttribute('aria-label', out ? 'Put Advanced Find back' : 'Pop out Advanced Find');
  advMax.classList.toggle('hidden', out);
}

function popOutAdvanced() {
  if (advPopup) return;
  // Open it over the main window, a little smaller.
  const width = Math.max(700, Math.min(1200, Math.round(window.outerWidth * 0.85)));
  const height = Math.max(360, Math.min(800, Math.round(window.outerHeight * 0.6)));
  const left = Math.round(window.screenX + (window.outerWidth - width) / 2);
  const top = Math.round(window.screenY + (window.outerHeight - height) / 3);
  let w = null;
  try {
    w = window.open('', 'notepadmd-advanced-find', 'popup,width=' + width + ',height=' + height + ',left=' + left + ',top=' + top);
  } catch (e) {
    w = null;
  }
  if (!w) {
    flashFindStatus('The Advanced Find window could not be opened.');
    return;
  }
  advPopup = w;
  const d = w.document;
  d.title = 'Advanced Find - notepad.md';
  const style = d.createElement('style');
  style.textContent = pageCssText();
  d.head.appendChild(style);
  const empty = d.createElement('div');
  empty.className = 'adv-pop-empty';
  empty.innerHTML = '<p>Advanced Find isn\'t open in this tab.</p>';
  const openBtn = d.createElement('button');
  openBtn.textContent = 'Open Advanced Find in this tab';
  openBtn.addEventListener('click', () => openFindBar(true));
  const backBtn = d.createElement('button');
  backBtn.textContent = 'Put this window back';
  backBtn.addEventListener('click', dockAdvanced);
  empty.append(openBtn, ' ', backBtn);
  d.body.appendChild(empty);
  syncPopupLook();
  advPopObserver = new MutationObserver(syncPopupLook);
  advPopObserver.observe(document.documentElement, { attributes: true });
  advPopObserver.observe(document.body, { attributes: true, attributeFilter: ['class', 'style'] });
  hideContextMenu();
  hideLevelsPopup();
  d.body.insertBefore(advPane, empty); // moves the pane, with everything wired to it
  // Menus and popups close on a click elsewhere or Esc, as in the main window.
  d.addEventListener('mousedown', (e) => {
    if (!ctxMenu.classList.contains('hidden') && !contextMenuContains(e.target)) hideContextMenu();
    if (!advLevelsPop.classList.contains('hidden') && !advLevelsPop.contains(e.target) && e.target !== advLevelsBtn) hideLevelsPopup();
  });
  d.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    if (!ctxMenu.classList.contains('hidden')) hideContextMenu();
    else if (!advLevelsPop.classList.contains('hidden')) hideLevelsPopup();
  });
  w.addEventListener('resize', () => {
    hideLevelsPopup();
    scheduleGridRender();
  });
  w.addEventListener('blur', hideContextMenu);
  // Closing the window (its X, or the app closing) puts the pane back.
  w.addEventListener('pagehide', dockAdvanced);
  advPopTimer = setInterval(() => {
    if (advPopup && advPopup.closed) dockAdvanced();
  }, 500);
  updatePopButton();
  applyAdvancedVisibility();
  scheduleGridRender();
  try {
    w.focus();
  } catch (e) {
    /* ignore */
  }
}

/** Puts the Advanced pane back under the editor and closes the pop-out window. */
function dockAdvanced() {
  const w = advPopup;
  if (!w) return;
  advPopup = null;
  clearInterval(advPopTimer);
  if (advPopObserver) advPopObserver.disconnect();
  advPopObserver = null;
  hideContextMenu();
  hideLevelsPopup();
  if (ctxMenu.ownerDocument !== document) document.body.appendChild(ctxMenu);
  findBar.parentNode.insertBefore(advPane, findBar);
  try {
    if (!w.closed) w.close();
  } catch (e) {
    /* already gone */
  }
  invoke('cmd_close_popouts').catch(() => {});
  updatePopButton();
  applyAdvancedVisibility();
  scheduleGridRender();
}

function toggleAdvancedPopout() {
  if (advPoppedOut()) dockAdvanced();
  else popOutAdvanced();
}

/* ---------- per-tab find bar ---------- */

// Each tab has its own find bar: open or closed, Advanced or not, and its own Find / Replace /
// Hide / From / To text, levels and Readable time. Match case, Whole word, Regex, Wildcard, In,
// the pane's size and columns, and the recent searches are shared by all tabs.
let findOwnerId = null; // the tab whose find bar is on screen

function snapshotTabFind() {
  return {
    open: !findBar.classList.contains('hidden'),
    advanced: advToggle.checked,
    find: findInput.value,
    replace: replaceInput.value,
    from: advFrom.value,
    to: advTo.value,
    hide: advHide.value,
    addBookmarks: findState.addBookmarks,
    levels: [...findState.levels],
    readableTime: findState.readableTime,
  };
}

function cleanTabFind(s) {
  if (!s || typeof s !== 'object') return null;
  const str = (v) => (typeof v === 'string' ? v : '');
  const levels = Array.isArray(s.levels) ? s.levels.filter((v) => typeof v === 'string') : [];
  return {
    open: !!s.open,
    advanced: !!s.advanced,
    find: str(s.find),
    replace: str(s.replace),
    from: str(s.from),
    to: str(s.to),
    hide: str(s.hide),
    addBookmarks: !!s.addBookmarks,
    levels: levels.length ? levels : ['All'],
    readableTime: !!s.readableTime,
  };
}

/** What a tab's find bar needs in session.json (nothing for a tab that never used it). */
function tabFindForSession(doc) {
  const s = doc.id === findOwnerId ? snapshotTabFind() : doc.findUi;
  if (!s) return undefined;
  const used = s.open || s.find || s.replace || s.from || s.to || s.hide || s.addBookmarks || s.readableTime || (s.levels && !(s.levels.length === 1 && s.levels[0] === 'All'));
  return used ? s : undefined;
}

function applyTabFind(s) {
  s = cleanTabFind(s) || cleanTabFind({});
  hideLevelsPopup();
  findInput.value = advFind.value = s.find;
  replaceInput.value = s.replace;
  advFrom.value = s.from;
  advTo.value = s.to;
  advHide.value = s.hide;
  findState.addBookmarks = s.addBookmarks;
  advAddBm.checked = s.addBookmarks;
  advAddBmLabel.textContent = s.addBookmarks ? 'Remove Bookmarks' : 'Add Bookmarks';
  findState.levels = new Set(s.levels);
  findState.readableTime = s.readableTime;
  advReadable.checked = s.readableTime;
  advToggle.checked = s.advanced;
  findState.rows = [];
  findState.selected.clear();
  findState.anchor = -1;
  findState.current = -1;
  findState.matches = [];
  findState.index = -1;
  findState.navLine = null;
  setInSelection(null);
  clearTimeout(findTimer);
  matcherCache.key = null;
  findBar.classList.toggle('hidden', !s.open);
  applyAdvancedVisibility();
  if (s.open) refreshFind(false);
  else {
    clearPreviewFindHighlights();
    scheduleOverlay();
  }
}

/** Called whenever a tab is shown: puts the old tab's find bar away and brings out the new one's. */
function syncFindToActiveTab() {
  if (findOwnerId === activeId) return;
  const prev = findOwnerId !== null ? docs.find((d) => d.id === findOwnerId) : null;
  if (prev) prev.findUi = snapshotTabFind();
  findOwnerId = activeId;
  const doc = getActive();
  applyTabFind(doc && doc.findUi);
}

function captureFindState() {
  return {
    matchCase: advCase.checked,
    wholeWord: advWord.checked,
    regex: advRegex.checked,
    wildcard: advWild.checked,
    scope: advScope.value,
    paneHeight: findState.paneHeight,
    maximised: findState.maximised,
    sortKey: findState.sortKey,
    sortDir: findState.sortDir,
    colWidths: findState.colWidths,
    findHistory: findState.history.find,
    replaceHistory: findState.history.replace,
  };
}

/** Shared settings from session.json, then the active tab's own find bar. */
function restoreFindState(s) {
  if (s) restoreSharedFindState(s);
  // Sessions from v2.0.5 and earlier had one find bar for all tabs: it becomes the active tab's.
  const active = getActive();
  if (s && active && !docs.some((d) => d.findUi) && ('open' in s || 'find' in s)) active.findUi = cleanTabFind(s);
  findOwnerId = null;
  syncFindToActiveTab();
}

function restoreSharedFindState(s) {
  advCase.checked = !!s.matchCase;
  advWord.checked = !!s.wholeWord;
  advRegex.checked = !!s.regex;
  advWild.checked = !s.regex && !!s.wildcard;
  advScope.value = s.scope === 'all' ? 'all' : 'tab';
  advFind.placeholder = advRegex.checked ? 'regular expression' : advWild.checked ? 'term*, *term, ...' : 'term, term, ...';
  if (s.paneHeight >= 100) findState.paneHeight = s.paneHeight;
  findState.maximised = !!s.maximised;
  advMax.textContent = findState.maximised ? 'Restore' : 'Maximize';
  if (s.sortKey) findState.sortKey = s.sortKey;
  if (s.sortDir) findState.sortDir = s.sortDir;
  if (s.colWidths) findState.colWidths = { ...findState.colWidths, ...s.colWidths };
  const strings = (a) => (Array.isArray(a) ? a.filter((v) => typeof v === 'string' && v).slice(0, FIND_HISTORY_MAX) : []);
  findState.history = { find: strings(s.findHistory), replace: strings(s.replaceHistory) };
  syncFindToggles();
  matcherCache.key = null;
}

/** Shows the Match case / Whole word / Regex settings on the find bar's buttons. */
function syncFindToggles() {
  for (const [id, box] of [['find-case', advCase], ['find-word', advWord], ['find-regex', advRegex]]) document.getElementById(id).setAttribute('aria-pressed', box.checked ? 'true' : 'false');
}

/* ---------- wiring ---------- */

function wireFind() {
  const onFindText = (src) => {
    if (src === findInput) advFind.value = findInput.value;
    else findInput.value = advFind.value;
    matcherCache.key = null;
    scheduleFindRefresh(true, 60);
    scheduleSessionSave();
  };
  findInput.addEventListener('input', () => onFindText(findInput));
  advFind.addEventListener('input', () => onFindText(advFind));
  [advFrom, advTo, advHide].forEach((el) =>
    el.addEventListener('input', () => {
      scheduleFindRefresh(false, 150);
      scheduleSessionSave();
    })
  );
  [advCase, advWord, advRegex, advWild, advScope].forEach((el) =>
    el.addEventListener('change', () => {
      // Regex and Wildcard are either/or.
      if (el === advRegex && advRegex.checked) advWild.checked = false;
      if (el === advWild && advWild.checked) advRegex.checked = false;
      matcherCache.key = null;
      advFind.placeholder = advRegex.checked ? 'regular expression' : advWild.checked ? 'term*, *term, ...' : 'term, term, ...';
      syncFindToggles();
      refreshFind(false);
      scheduleSessionSave();
    })
  );
  advToggle.addEventListener('change', () => {
    applyAdvancedVisibility();
    refreshFind(false);
    scheduleSessionSave();
  });
  advAddBm.addEventListener('change', () => {
    findState.addBookmarks = advAddBm.checked;
    const n = scopeDocs().reduce((k, d) => k + Object.keys(d.bookmarks || {}).length, 0);
    if (findState.addBookmarks && !n) {
      findState.addBookmarks = false;
      advAddBm.checked = false;
      advStatus.textContent = 'No bookmarks are available to add.';
      return;
    }
    advAddBmLabel.textContent = findState.addBookmarks ? 'Remove Bookmarks' : 'Add Bookmarks';
    refreshFind(false);
    if (findState.addBookmarks) advStatus.textContent += '  Bookmarked lines (' + n + ') are always listed.';
    scheduleSessionSave();
  });
  advPrevBm.addEventListener('click', () => navigateBookmarkBlock(-1));
  advNextBm.addEventListener('click', () => navigateBookmarkBlock(1));
  // Log view: Choose levels (stays open while ticking; closes on a click elsewhere or Esc) and Readable time.
  advLevelsBtn.addEventListener('click', (e) => {
    e.stopPropagation();
    if (advLevelsPop.classList.contains('hidden')) showLevelsPopup();
    else hideLevelsPopup();
  });
  advLevelsPop.addEventListener('change', (e) => {
    const box = e.target.closest('input[data-level]');
    if (box) setLogLevel(box.dataset.level, box.checked);
  });
  document.addEventListener(
    'mousedown',
    (e) => {
      if (!advLevelsPop.classList.contains('hidden') && !advLevelsPop.contains(e.target) && e.target !== advLevelsBtn) hideLevelsPopup();
    },
    true
  );
  document.addEventListener(
    'keydown',
    (e) => {
      if (e.key === 'Escape' && !advLevelsPop.classList.contains('hidden')) {
        e.stopPropagation();
        hideLevelsPopup();
        advLevelsBtn.focus();
      }
    },
    true
  );
  window.addEventListener('resize', hideLevelsPopup);
  advReadable.addEventListener('change', () => {
    findState.readableTime = advReadable.checked;
    renderGrid();
    scheduleSessionSave();
  });
  advClearFilters.addEventListener('click', () => {
    advFrom.value = advTo.value = advHide.value = '';
    findInput.value = advFind.value = '';
    findState.levels = new Set(['All']);
    matcherCache.key = null;
    refreshFind(false);
    scheduleSessionSave();
  });
  advReset.addEventListener('click', () => {
    advFrom.value = advTo.value = advHide.value = '';
    findInput.value = advFind.value = '';
    for (const d of docs) d.removedLines = new Set();
    findState.levels = new Set(['All']);
    findState.addBookmarks = false;
    advAddBm.checked = false;
    advAddBmLabel.textContent = 'Add Bookmarks';
    findState.selected.clear();
    matcherCache.key = null;
    refreshFind(false);
    scheduleSessionSave();
  });
  advMax.addEventListener('click', () => {
    findState.maximised = !findState.maximised;
    advMax.textContent = findState.maximised ? 'Restore' : 'Maximize';
    applyAdvancedVisibility();
    scheduleSessionSave();
  });
  advPopBtn.addEventListener('click', toggleAdvancedPopout);
  // X: close the Advanced pane completely (same as unticking "Advanced"; the find bar stays).
  document.getElementById('adv-close').addEventListener('click', () => {
    dockAdvanced(); // in the pop-out: the window closes too
    advToggle.checked = false;
    applyAdvancedVisibility();
    refreshFind(false);
    findInput.focus();
    scheduleSessionSave();
  });

  // Aa / ab / .* on the find bar: the same settings as the Advanced pane's checkboxes.
  for (const [id, box] of [['find-case', advCase], ['find-word', advWord], ['find-regex', advRegex]]) {
    const btn = document.getElementById(id);
    btn.addEventListener('mousedown', (e) => e.preventDefault()); // keep typing in the Find box
    btn.addEventListener('click', () => {
      box.checked = !box.checked;
      box.dispatchEvent(new Event('change'));
    });
  }
  const inSelBtn = document.getElementById('find-insel');
  inSelBtn.addEventListener('mousedown', (e) => e.preventDefault()); // keep the editor's selection
  inSelBtn.addEventListener('click', toggleInSelection);
  document.getElementById('find-clear').addEventListener('click', () => {
    rememberSearch();
    findInput.value = '';
    findInput.dispatchEvent(new Event('input'));
    findInput.focus();
  });
  document.getElementById('find-bookmark').addEventListener('click', bookmarkAllMatches);
  for (const kind of ['find', 'replace']) {
    const btn = document.getElementById(kind + '-hist');
    btn.addEventListener('mousedown', (e) => e.preventDefault());
    btn.addEventListener('click', (e) => {
      e.stopPropagation();
      showFindHistory(kind);
    });
  }
  findNextBtn.addEventListener('click', () => stepMatch(1));
  findPrevBtn.addEventListener('click', () => stepMatch(-1));
  replaceOneBtn.addEventListener('click', replaceCurrent);
  replaceAllBtn.addEventListener('click', replaceAll);
  findCloseBtn.addEventListener('click', closeFindBar);
  [findInput, replaceInput, advFind, advFrom, advTo, advHide].forEach((el) =>
    el.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        e.preventDefault();
        stepMatch(e.shiftKey ? -1 : 1);
      } else if (e.key === 'Escape') {
        closeFindBar();
      }
    })
  );
  replaceInput.addEventListener('input', () => scheduleSessionSave());

  // Grid
  advBody.addEventListener('scroll', () => {
    scheduleGridRender();
    hideContextMenu();
  });
  advBody.addEventListener('keydown', onGridKeyDown);
  advRows.addEventListener('mousedown', (e) => {
    const rowEl = e.target.closest('.adv-row');
    if (!rowEl) return;
    const i = Number(rowEl.dataset.i);
    const key = findState.rows[i] && findState.rows[i].key;
    if (e.button === 2) {
      if (!findState.selected.has(key)) selectOnly(i);
      renderGrid();
      return;
    }
    if (e.button !== 0) return;
    // The first click redraws the rows, so the browser never sends a dblclick: catch the second press here.
    if (e.detail === 2 && !e.shiftKey && !e.ctrlKey && !e.metaKey) {
      e.preventDefault(); // don't select a word
      onRowDoubleClick(e, rowEl);
      return;
    }
    if (e.shiftKey && findState.anchor >= 0) selectRange(findState.anchor, i, e.ctrlKey);
    else if (e.ctrlKey || e.metaKey) {
      if (findState.selected.has(key)) findState.selected.delete(key);
      else findState.selected.add(key);
      findState.anchor = i;
      findState.current = i;
    } else selectOnly(i);
    advBody.focus({ preventScroll: true });
    renderGrid();
    if (!e.shiftKey && !e.ctrlKey) revealRow(i, false);
  });
  // Double-click: on the Time or Text cell, copy that cell; elsewhere, go and edit there.
  const onRowDoubleClick = (e, rowEl) => {
    const i = Number(rowEl.dataset.i);
    const r = findState.rows[i];
    const cellEl = e.target.closest('.c');
    const col = cellEl ? (cellEl.className.match(/c-(line|time|file|level|source|review|text)/) || [])[1] : null;
    if (r && (col === 'time' || col === 'text')) {
      const c = lineTimes(r.doc);
      const value = col === 'time' ? timeCellText(r) : c.lines[r.line];
      const sel = paneWin().getSelection();
      if (sel) sel.removeAllRanges(); // the double-click selected a word
      if (!value) {
        advStatus.textContent = 'This line has no time to copy.';
        return;
      }
      clipboard.writeText(value);
      advStatus.textContent = 'Copied the ' + (col === 'time' ? 'time ' + value : 'text of line ' + fmtCount(r.line + 1)) + ' to the clipboard.';
      return;
    }
    revealRow(i, true);
  };
  advRows.addEventListener('contextmenu', (e) => {
    const rowEl = e.target.closest('.adv-row');
    if (!rowEl) return;
    e.preventDefault();
    const cellEl = e.target.closest('.c');
    const col = cellEl ? (cellEl.className.match(/c-(line|time|file|level|source|review|text)/) || [])[1] : 'text';
    showRowMenu(e.clientX, e.clientY, rowEl, col || 'text');
  });

  // Header: sort on click, resize columns by dragging the edge.
  advHeader.addEventListener('click', (e) => {
    if (e.target.closest('.col-resize')) return;
    const h = e.target.closest('[data-sort]');
    if (!h) return;
    const k = h.dataset.sort;
    if (findState.sortKey === k) findState.sortDir = -findState.sortDir;
    else {
      findState.sortKey = k;
      findState.sortDir = 1;
    }
    refreshAdvanced();
    scheduleSessionSave();
  });
  // Double-click a column edge: make the column as wide as its longest text.
  advHeader.addEventListener('dblclick', (e) => {
    const handle = e.target.closest('.col-resize');
    if (!handle) return;
    e.preventDefault();
    e.stopPropagation();
    autoFitColumn(handle.dataset.col);
  });
  advHeader.addEventListener('mousedown', (e) => {
    const handle = e.target.closest('.col-resize');
    if (!handle) return;
    e.preventDefault();
    const col = handle.dataset.col;
    const startX = e.clientX;
    const startW = findState.colWidths[col];
    const win = paneWin(); // the main window, or the pop-out
    const onMove = (ev) => {
      findState.colWidths[col] = Math.max(40, Math.min(1000, startW + ev.clientX - startX));
      applyColumnWidths();
    };
    const onUp = () => {
      win.removeEventListener('mousemove', onMove);
      win.removeEventListener('mouseup', onUp);
      scheduleSessionSave();
    };
    win.addEventListener('mousemove', onMove);
    win.addEventListener('mouseup', onUp);
  });

  // Splitter between the editor and the Advanced pane.
  advSplitter.addEventListener('mousedown', (e) => {
    e.preventDefault();
    advSplitter.classList.add('dragging');
    const startY = e.clientY;
    const startH = advPane.offsetHeight;
    const onMove = (ev) => {
      const max = window.innerHeight - 220;
      findState.paneHeight = Math.max(110, Math.min(max, startH + startY - ev.clientY));
      advPane.style.height = findState.paneHeight + 'px';
      scheduleGridRender();
    };
    const onUp = () => {
      advSplitter.classList.remove('dragging');
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
      scheduleSessionSave();
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  });
  window.addEventListener('resize', scheduleGridRender);
}
