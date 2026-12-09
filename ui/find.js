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
// Its whole text as the tooltip (a long message is cut short beside the Find box).
new MutationObserver(() => (findStatus.title = findStatus.textContent)).observe(findStatus, { childList: true, characterData: true, subtree: true });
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
const advLayout = document.getElementById('adv-layout');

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
  colManual: {}, // columns sized by dragging (the rest fit their text)
  textWidth: 0, // the Text column's width: its longest line
  levels: new Set(['All']), // log view: the ticked entries of "Choose levels" (this tab)
  readableTime: false, // log view: show every logged time as 2026-10-29 10:01:58 (this tab)
  logLayout: 'auto', // log view: how the lines are read, 'auto' or a layout key (this tab)
  colFilters: [], // log view: [{ key, label, value, not }] column filters (this tab)
  colPrefs: {}, // log view: per layout, the columns shown ({ show, hide, message }); all tabs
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
const TS_MON = '(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)';
// 04/Dec/2026:08:01:12 (web server access logs)
const TS_WEB = new RegExp('\\b(\\d{1,2})/' + TS_MON + '/(\\d{4}):(\\d{2}):(\\d{2}):(\\d{2})', 'i');
// Dec  4 08:14:02 (syslog: no year) at the start of the line
const TS_SYSLOG = new RegExp('^' + TS_MON + '\\s+(\\d{1,2}) (\\d{2}):(\\d{2}):(\\d{2})(?:[.,](\\d{1,6}))?');
// 04-12-2026 08:00:00.120, 12/4/2026 8:00:01 AM, 04.12.2026 08:00 (day or month first: see numericDayFirst)
const TS_NUMDATE = /(?<!\d)(\d{1,2})([/.-])(\d{1,2})\2(\d{4})[ T,]+(\d{1,2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,6}))?)?(?:\s*([AaPp])\.?[Mm]\.?)?(?!\d)/;
const MONTH_NO = { jan: 1, feb: 2, mar: 3, apr: 4, may: 5, jun: 6, jul: 7, aug: 8, sep: 9, oct: 10, nov: 11, dec: 12 };
const DAY_MS = 86400000;

/**
 * A time stamp in ms (UTC), or NaN when a part is out of range: 2026-02-30, 25:00 or 12:61 are
 * not dates, and Date.UTC would quietly roll them over into a real one (2026-03-02) instead.
 * A leap second (:60) is read as :59.
 */
function msOf(y, mo, d, h, mi, s, frac) {
  y = +y;
  mo = +mo;
  d = +d;
  h = +h || 0;
  mi = +mi || 0;
  s = +s || 0;
  if (!(mo >= 1 && mo <= 12 && d >= 1 && d <= 31 && h >= 0 && h <= 23 && mi >= 0 && mi <= 59 && s >= 0 && s <= 60)) return NaN;
  if (s === 60) s = 59;
  const ms = frac ? Math.min(999, Math.round(Number('0.' + frac) * 1000)) : 0;
  const t = Date.UTC(y, mo - 1, d, h, mi, s, ms);
  const back = new Date(t);
  // Date.UTC maps years 0-99 to 1900-1999; logs don't have those years, so no fix-up is needed.
  return back.getUTCDate() === d && back.getUTCMonth() === mo - 1 ? t : NaN;
}

/** A time of day (no date) in ms, or NaN when out of range. */
function timeOfDayMs(h, mi, s, frac) {
  h = +h;
  mi = +mi;
  s = +s;
  if (!(h <= 23 && mi <= 59 && s <= 60)) return NaN;
  return ((h * 60 + mi) * 60 + Math.min(s, 59)) * 1000 + (frac ? Math.min(999, Math.round(Number('0.' + frac) * 1000)) : 0);
}

/**
 * Dates like 03/04/2026: day first or month first? Decided once per file. A first number over 12
 * means day first and a second number over 12 means month first. Otherwise AM/PM times suggest
 * US-style month first, and anything else is read day first.
 */
function numericDayFirst(lines) {
  let ampm = false;
  for (let i = 0, seen = 0; i < lines.length && seen < 3000; i++) {
    const m = TS_NUMDATE.exec(lines[i].length > 160 ? lines[i].slice(0, 160) : lines[i]);
    if (!m) continue;
    seen++;
    if (+m[1] > 12) return true;
    if (+m[3] > 12) return false;
    if (m[9]) ampm = true;
  }
  return !ampm;
}

/** The time stamp nearest the start of a line, in any format above: { s: as logged, t: ms } or null. */
function findStamp(head, c) {
  let best = null;
  const take = (m, t) => {
    if (m && !isNaN(t) && (!best || m.index < best.i)) best = { i: m.index, s: m[0].trim(), t };
  };
  let m = TS_ISO.exec(head);
  take(m, m && msOf(m[1], m[2], m[3], m[4], m[5], m[6], m[7]));
  m = TS_COMPACT.exec(head);
  take(m, m && msOf(m[1], m[2], m[3], m[4], m[5], m[6], m[7]));
  if (best && best.i <= 2) return best;
  m = TS_SYSLOG.exec(head);
  if (m) {
    const mo = MONTH_NO[m[1].toLowerCase()];
    // No year in syslog: this year, and the next one after December.
    if (c.sysYear === undefined) c.sysYear = new Date().getUTCFullYear();
    if (c.sysMonth && mo < c.sysMonth - 6) c.sysYear++;
    c.sysMonth = mo;
    take(m, msOf(c.sysYear, mo, m[2], m[3], m[4], m[5], m[6]));
  }
  m = TS_WEB.exec(head);
  take(m, m && msOf(m[3], MONTH_NO[m[2].toLowerCase()], m[1], m[4], m[5], m[6]));
  m = TS_NUMDATE.exec(head);
  if (m) {
    if (c.dayFirst === undefined) c.dayFirst = numericDayFirst(c.lines);
    const d = c.dayFirst ? m[1] : m[3];
    const mo = c.dayFirst ? m[3] : m[1];
    let h = +m[5];
    if (m[9]) h = (h % 12) + (/p/i.test(m[9]) ? 12 : 0);
    if (+mo >= 1 && +mo <= 12 && +d >= 1 && +d <= 31) take(m, msOf(m[4], mo, d, h, m[6], m[7], m[8]));
  }
  return best;
}

/** Effective time per line: lines without their own timestamp inherit the previous one (log continuations). */
function lineTimes(doc) {
  const c = lineIndex(doc);
  if (c.times) return c;
  const n = c.lines.length;
  c.times = new Array(n);
  c.stamps = new Array(n);
  c.dated = new Array(n); // the line's own stamp has a date (not just a time of day)
  let last = null;
  let day = null;
  let lastTimeOnly = null;
  for (let i = 0; i < n; i++) {
    const head = c.lines[i].length > 120 ? c.lines[i].slice(0, 120) : c.lines[i];
    const st = findStamp(head, c);
    if (st) {
      const t = st.t;
      last = t;
      day = t - (t % DAY_MS);
      lastTimeOnly = null;
      if (c.firstDay === null) c.firstDay = day;
      c.stamps[i] = st.s;
      c.times[i] = t;
      c.dated[i] = true;
      continue;
    }
    const m = TS_TIME.exec(head);
    const tod = m ? timeOfDayMs(m[1], m[2], m[3], m[4]) : NaN;
    if (m && !isNaN(tod)) {
      let base = day === null ? 0 : day;
      let t = base + tod;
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

// Each log is read with one layout, picked from its first few hundred lines (Auto) or chosen
// under Layout. Lines that don't fit the layout but carry on the entry above (stack traces,
// multi-line messages) belong to that entry: same level, Source "↳ part of line N".
//   recording   20261029T100158 sys:info Logger : Started.   /   CODE;20261029T100158;event message
//   java        <time> [thread] LEVEL logger - message           (log4j, logback, NLog...)
//   syslog      Dec  4 08:14:02 host program[pid]: message      (<3>-style priorities or level words)
//   web         192.0.2.10 - user [04/Dec/2026:08:01:12 +0000] "GET /path HTTP/1.1" 200 5123 ...
//   json        {"ts":"...","level":"info","logger":"...","msg":"..."} on each line
//   w3c         #Fields: date time ... sc-status ... (IIS), the columns named by the #Fields line
//   csv         a header row with Level and Date/Time columns (Event Viewer exports and others)
//   generic     anything else: a level word near the time stamp
const LOG_STANDARD = /^\s*(\d{8}T\d{6})\s+([\w-]+):(info|debug|warning|error|fatal|critical)\s+(.*)$/i;
const LOG_EVENT = /^\s*([^;]+);(\d{8}T\d{6});(event)(?:;|[ \t]+)?(.*)$/i;
const LOG_JAVA = /^\s*(.+?)\s+\[([^\]]+)\]\s+(trace|debug|info|warn|warning|error|fatal|critical)\s+(\S+)\s+-\s?(.*)$/i;
const LOG_SYSLOG = /^((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2} \d{2}:\d{2}:\d{2}(?:[.,]\d+)?)\s+(\S+)\s+([^\s:[\]]+)(?:\[(\d+)\])?:\s?(.*)$/;
const LOG_WEB = /^(\S+) (\S+) (\S+) \[([^\]]+)\] "([^"]*)" (\d{3}|-) (\S+)(?: "([^"]*)" "([^"]*)")?(?: (\S+))?/;
const LOG_CONTINUES = /^(?:\s+\S|Caused by:|\.\.\. \d+ (?:more|common)|Traceback \(most recent|During handling of)/;
const LOG_SYSLOG_WORDS = [
  [/\b(?:emerg|emergency|panic|alert|crit|critical|fatal)\b/i, 'critical'],
  [/\b(?:err|error|errors|fail|failed|failure)\b/i, 'error'],
  [/\b(?:warn|warning)\b/i, 'warning'],
  [/\bdebug\b/i, 'debug'],
];
// fields: the extra columns shown at first (the others can be ticked on a right-click of the
// column headings); null: the fields that most lines have.
const LOG_LAYOUTS = {
  recording: { label: 'Recording Log', fields: [] },
  java: { label: 'Application Log', multiline: true, fields: ['thread'] },
  syslog: { label: 'Syslog', fields: ['host', 'pid'] },
  web: { label: 'Web Server Access Log', fields: ['method', 'url', 'status', 'bytes'] },
  json: { label: 'JSON Lines', fields: null },
  w3c: { label: 'IIS / W3C Extended Log', fields: ['cs-method', 'cs-uri-stem', 'sc-status', 'time-taken'] },
  csv: { label: 'CSV', fields: null },
  generic: { label: 'Other', fields: [] },
};
const FIELD_LABELS = {
  host: 'Host', pid: 'PID', program: 'Program', thread: 'Thread', client: 'Client', user: 'User', method: 'Method', url: 'URL',
  protocol: 'Protocol', status: 'Status', bytes: 'Bytes', referrer: 'Referrer', agent: 'User agent', duration: 'Duration',
};
const LOG_GENERIC_LEVEL = /(?:^|[\s[|:(<])(trace|debug|info|information|notice|warn|warning|error|err|fatal|critical|crit)(?=[\s\]|:)>]|$)/i;
const LOG_REVIEW_WORDS = /\b(error|failed|failure|exception|fault|reset reason|not found|missing|calibration required)\b/i;
const LOG_SEVERE = new Set(['warning', 'error', 'fatal', 'critical']);

/** True for .log files, .txt files with "log" or "logs" as a word of the name, and tabs shown
 * as Log File: Advanced Find shows them as a log. */
function isLogDoc(doc) {
  const name = ((doc && doc.path) || '').split(/[\\/]/).pop();
  return (!!doc && doc.lang === 'log') || /\.log$/i.test(name) || (/\.txt$/i.test(name) && isLogFileName(name)) || (!!name && !!layoutForFile(name));
}

/** The log view is on when the Advanced pane is open on a log file. */
function logMode() {
  return isLogDoc(getActive());
}

const LEVEL_WORDS = {
  trace: 'trace', finest: 'trace', finer: 'trace',
  debug: 'debug', fine: 'debug', verbose: 'debug', dbg: 'debug',
  info: 'info', information: 'info', informational: 'info', notice: 'info', inf: 'info', 'audit success': 'info',
  warn: 'warning', warning: 'warning', wrn: 'warning', 'audit failure': 'warning',
  error: 'error', err: 'error', severe: 'error', eror: 'error',
  fatal: 'fatal', critical: 'critical', crit: 'critical', emerg: 'critical', emergency: 'critical', alert: 'critical', panic: 'critical',
  event: 'event',
};

/** A level as written in a log -> trace, debug, info, warning, error, fatal, critical, event or other. */
function normaliseLevel(w) {
  if (typeof w === 'number') return w >= 60 ? 'fatal' : w >= 50 ? 'error' : w >= 40 ? 'warning' : w >= 30 ? 'info' : w >= 20 ? 'debug' : 'trace'; // pino / bunyan numbers
  return LEVEL_WORDS[String(w).trim().toLowerCase()] || 'other';
}

/** An HTTP status as a level: 5xx error, 4xx warning, anything else info. */
function statusLevel(s) {
  return /^5\d\d$/.test(s) ? 'error' : /^4\d\d$/.test(s) ? 'warning' : /^\d{3}$/.test(s) ? 'info' : 'other';
}

/** One line of a JSON-lines log as an object, or null. */
function jsonLine(line) {
  const t = line.trim();
  if (t[0] !== '{' || t[t.length - 1] !== '}') return null;
  try {
    const o = JSON.parse(t);
    return o && typeof o === 'object' && !Array.isArray(o) ? o : null;
  } catch {
    return null;
  }
}

function firstField(o, names) {
  for (const k of names) if (o[k] !== undefined && o[k] !== null && o[k] !== '') return o[k];
  return undefined;
}

/** A CSV line's cells, and whether a quoted cell runs on to the next line. */
function splitCsv(line) {
  const cells = [];
  let cur = '';
  let q = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (q) {
      if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++; }
      else if (ch === '"') q = false;
      else cur += ch;
    } else if (ch === '"') q = true;
    else if (ch === ',') { cells.push(cur); cur = ''; }
    else cur += ch;
  }
  cells.push(cur);
  return { cells, open: q };
}

/** Column numbers of a CSV log's header row, or null when it isn't one. */
function csvColumns(cells) {
  const find = (re) => cells.findIndex((h) => re.test(h.trim()));
  const col = {
    level: find(/^(level|severity|type|entry ?type|log ?level|level ?name)$/i),
    time: find(/date|time|timestamp/i),
    source: find(/^(source|provider|provider ?name|logger|component|module|application|category|service)$/i),
    id: find(/^(event ?id|id)$/i),
    message: find(/^(message|description|text|details?)$/i),
  };
  return cells.length >= 3 && col.level >= 0 && col.time >= 0 ? col : null;
}

function quoteCount(s) {
  let n = 0;
  for (let i = s.indexOf('"'); i !== -1; i = s.indexOf('"', i + 1)) n++;
  return n;
}

/**
 * The layout that fits a file best, from its first few hundred lines. One of your layouts wins when
 * the file name matches its "Use for files named", and on a tie with a built-in layout.
 */
function detectLogLayout(c, doc) {
  const byName = doc && layoutForFile(doc.path);
  if (byName) return byName;
  const sample = [];
  for (let i = 0; i < c.lines.length && sample.length < 300; i++) if (c.lines[i].trim()) sample.push(i);
  if (!sample.length) return 'generic';
  const head = (i) => (c.lines[i].length > 4000 ? c.lines[i].slice(0, 4000) : c.lines[i]);
  if (sample.slice(0, 20).some((i) => /^#Fields:/i.test(c.lines[i]))) return 'w3c';
  if (csvColumns(splitCsv(c.lines[sample[0]]).cells)) return 'csv';
  // Your layouts: how many sample lines fit, counted by layout-worker.js (see layoutRun). Until
  // that is known the built-in layouts decide; the log is read again when it is.
  const scores = {};
  c.detPending = '';
  for (const d of customLayouts()) {
    const k = compileLayout(d);
    if (!k.re) continue;
    const run = layoutRun(c, doc, d, k, 'test', sample.map((i) => c.lines[i]));
    if (run.status === 'done') scores[d.id] = run.hits / sample.length;
    else if (run.status === 'running') c.detPending = c.detPending || d.name;
  }
  const tests = {};
  Object.assign(tests, {
    recording: (i) => LOG_STANDARD.test(head(i)) || LOG_EVENT.test(head(i)),
    java: (i) => !!c.stamps[i] && LOG_JAVA.test(head(i)),
    syslog: (i) => LOG_SYSLOG.test(head(i)),
    web: (i) => LOG_WEB.test(head(i)),
    json: (i) => jsonLine(head(i)) !== null,
  });
  let best = 'generic';
  let bestScore = 0.3; // at least 30% of the lines must fit
  for (const [id, test] of [...Object.entries(scores), ...Object.entries(tests)]) {
    let score = test;
    if (typeof test === 'function') {
      let hits = 0;
      for (const i of sample) if (test(i)) hits++;
      score = hits / sample.length;
    }
    if (score > bestScore) {
      best = id;
      bestScore = score;
    }
  }
  return best;
}

/** The layout a tab is read with: the one chosen under Layout, or the one detected. */
function logLayoutChoice(doc) {
  const s = doc.id === findOwnerId ? findState.logLayout : doc.findUi && doc.findUi.logLayout;
  return s && layoutDef(s) ? s : 'auto';
}

/** Recording and application lines (any layout falls back to these and to a level word). */
function parseCommonLine(head, i, c) {
  let m;
  if ((m = LOG_STANDARD.exec(head))) return { ts: m[1], src: m[2], lv: m[3].toLowerCase(), msg: m[4] };
  if ((m = LOG_EVENT.exec(head))) return { ts: m[2], src: 'Event code ' + m[1].trim() + ' · ' + m[3], lv: 'event', msg: m[4] };
  if (c.stamps[i] && (m = LOG_JAVA.exec(head))) return { ts: m[1].trim(), lv: normaliseLevel(m[3]), src: m[4], msg: m[5], f: { thread: m[2] } };
  return null;
}

function parseSyslogLine(head) {
  const m = LOG_SYSLOG.exec(head);
  if (!m) return null;
  let msg = m[5];
  let lv = '';
  const p = /^<(\d)>/.exec(msg);
  if (p) {
    lv = ['critical', 'critical', 'critical', 'error', 'warning', 'info', 'info', 'debug'][+p[1]];
    msg = msg.slice(p[0].length);
  } else {
    for (const [re, l] of LOG_SYSLOG_WORDS) if (re.test(msg)) { lv = l; break; }
  }
  return { ts: m[1], lv: lv || 'info', src: m[3], msg, f: { host: m[2], pid: m[4] || '' } };
}

function parseWebLine(head) {
  const m = LOG_WEB.exec(head);
  if (!m) return null;
  const req = m[5].split(' ');
  const dash = (v) => (v === undefined || v === '-' ? '' : v);
  return {
    ts: m[4],
    lv: statusLevel(m[6]),
    src: m[1] + (m[3] !== '-' ? ' · ' + m[3] : ''),
    msg: m[5] + ' ' + m[6],
    f: {
      client: m[1], user: dash(m[3]), method: req.length > 1 ? req[0] : '', url: req.length > 1 ? req[1] : m[5], protocol: req[2] || '',
      status: dash(m[6]), bytes: dash(m[7]), referrer: dash(m[8]), agent: dash(m[9]), duration: dash(m[10]),
    },
  };
}

const JSON_TIME_KEYS = ['ts', 'time', 'timestamp', '@timestamp', '@t', 'datetime', 'date', 't'];
const JSON_LEVEL_KEYS = ['level', 'lvl', 'severity', 'levelname', 'loglevel', 'log.level', '@l', 'level_name'];
const JSON_SOURCE_KEYS = ['logger', 'logger_name', 'name', 'module', 'component', 'source', 'service', 'category', 'SourceContext'];
const JSON_MSG_KEYS = ['msg', 'message', '@m', '@mt', 'text'];

function parseJsonLine(head) {
  const o = jsonLine(head);
  if (!o) return null;
  const tv = firstField(o, JSON_TIME_KEYS);
  const lvRaw = firstField(o, JSON_LEVEL_KEYS);
  const src = firstField(o, JSON_SOURCE_KEYS);
  const msg = firstField(o, JSON_MSG_KEYS);
  const err = firstField(o, ['error', 'err', 'exception', '@x']);
  let t = null;
  if (typeof tv === 'number') t = tv < 1e12 ? tv * 1000 : tv; // seconds or milliseconds since 1970
  const lv = lvRaw === undefined ? 'info' : normaliseLevel(typeof lvRaw === 'string' && /^\d+$/.test(lvRaw) ? +lvRaw : lvRaw);
  // Every other key is a field (objects as JSON text).
  const keyOf = (names, v) => (v === undefined ? null : names.find((k) => o[k] === v));
  const used = new Set([keyOf(JSON_TIME_KEYS, tv), keyOf(JSON_LEVEL_KEYS, lvRaw), keyOf(JSON_SOURCE_KEYS, src), keyOf(JSON_MSG_KEYS, msg)]);
  const f = {};
  for (const [k, v] of Object.entries(o)) if (!used.has(k) && v !== null && v !== undefined) f[k] = typeof v === 'object' ? JSON.stringify(v) : String(v);
  return {
    f,
    ts: tv === undefined ? '' : String(tv),
    t,
    lv,
    src: src === undefined ? '' : String(src),
    msg: String(msg === undefined ? '' : msg) + (err ? ' ' + (typeof err === 'object' ? JSON.stringify(err) : String(err)) : ''),
  };
}

/* ---------- your own layouts (Layout > New layout...) ---------- */

// A layout is a pattern such as "{time} {source}:{level} {message}": {time}, {level}, {source} and
// {message} fill those columns, any other {name} becomes a column of its own, {*} skips text.
// A pattern in slashes is a regular expression with named groups: /^(?<time>\S+) (?<level>\w+)/.
// Settings keep them in settings.logLayouts: { id: 'u:...', name, pattern, timeFormat, levels,
// unmatched: 'continue' | 'own', files }.

let layoutsVersion = 0; // goes up when a layout is added, changed or deleted: open logs are read again
const layoutCompileCache = new Map();

/** Your layouts from the settings (anything malformed is left out). */
function customLayouts() {
  const list = typeof settings !== 'undefined' && Array.isArray(settings.logLayouts) ? settings.logLayouts : [];
  return list.filter((d) => d && typeof d === 'object' && typeof d.id === 'string' && d.id.startsWith('u:') && typeof d.name === 'string' && typeof d.pattern === 'string');
}

/** A layout by key: a built-in one, or one of yours ({ label, custom, multiline }). */
function layoutDef(id) {
  if (Object.prototype.hasOwnProperty.call(LOG_LAYOUTS, id)) return LOG_LAYOUTS[id];
  if (typeof id !== 'string' || !id.startsWith('u:')) return null;
  const d = customLayouts().find((x) => x.id === id);
  return d ? { label: d.name, custom: d, multiline: d.unmatched !== 'own', fields: null } : null;
}

/**
 * A file name against a glob (* any run, ? one character; case ignored). No regular expression:
 * a regex built from a glob such as *a*a*a*a*b backtracks exponentially on a long name (60
 * characters took over a minute), and the names come from the disk. This is the usual greedy
 * matcher that only ever goes back to the last *, so it takes at most name x glob steps.
 */
function globMatch(glob, name) {
  const g = glob.toLowerCase();
  const s = name.toLowerCase();
  let gi = 0;
  let si = 0;
  let star = -1;
  let mark = 0;
  while (si < s.length) {
    if (gi < g.length && (g[gi] === '?' || g[gi] === s[si])) {
      gi++;
      si++;
    } else if (gi < g.length && g[gi] === '*') {
      star = gi++;
      mark = si;
    } else if (star >= 0) {
      gi = star + 1;
      si = ++mark;
    } else return false;
  }
  while (gi < g.length && g[gi] === '*') gi++;
  return gi === g.length;
}

/** Your layout whose "Use for files named" matches a file's name, or null. */
function layoutForFile(path) {
  const name = String(path || '').split(/[\\/]/).pop();
  if (!name) return null;
  for (const d of customLayouts()) {
    const globs = String(d.files || '').split(/[;,]+/).map((g) => g.trim()).filter(Boolean);
    if (globs.some((g) => globMatch(g, name))) return d.id;
  }
  return null;
}

// {time} without a time format: any of the usual time stamps.
const TIME_ANY =
  '\\d{4}-\\d{2}-\\d{2}[ T]\\d{1,2}:\\d{2}(?::\\d{2})?(?:[.,]\\d+)?(?:Z|[+-]\\d{2}:?\\d{2})?' +
  '|\\d{8}T\\d{6}(?:[.,]\\d+)?' +
  '|\\d{1,2}[/.-]\\d{1,2}[/.-]\\d{2,4}[ T,]+\\d{1,2}:\\d{2}(?::\\d{2})?(?:[.,]\\d+)?(?:\\s*[AaPp]\\.?[Mm]\\.?)?' +
  '|[A-Z][a-z]{2}\\s+\\d{1,2} \\d{2}:\\d{2}:\\d{2}(?:[.,]\\d+)?' +
  '|\\d{1,2}/[A-Za-z]{3}/\\d{4}:\\d{2}:\\d{2}:\\d{2}(?: [+-]\\d{4})?' +
  '|\\d{1,2}:\\d{2}:\\d{2}(?:[.,]\\d+)?' +
  '|\\d{10,13}(?:\\.\\d+)?';

const TIME_TOKENS = {
  yyyy: ['(\\d{4})', 'y'], yy: ['(\\d{2})', 'y2'], MMMM: ['([A-Za-z]{3,9})', 'mon'], MMM: ['([A-Za-z]{3})', 'mon'], MM: ['(\\d{2})', 'mo'], M: ['(\\d{1,2})', 'mo'],
  dd: ['(\\d{2})', 'd'], d: ['(\\d{1,2})', 'd'], HH: ['(\\d{2})', 'h'], H: ['(\\d{1,2})', 'h'], hh: ['(\\d{2})', 'h'], h: ['(\\d{1,2})', 'h'],
  mm: ['(\\d{2})', 'mi'], m: ['(\\d{1,2})', 'mi'], ss: ['(\\d{2})', 's'], s: ['(\\d{1,2})', 's'], tt: ['([AaPp]\\.?[Mm]\\.?)', 'ap'], a: ['([AaPp]\\.?[Mm]\\.?)', 'ap'],
  zzz: ['(?:Z|[+-]\\d{2}:?\\d{2})', null], zz: ['(?:Z|[+-]\\d{2}:?\\d{2})', null], z: ['(?:Z|[+-]\\d{2}:?\\d{2})', null], Z: ['(?:Z|[+-]\\d{2}:?\\d{2})', null],
};

/**
 * A time format such as yyyy-MM-dd HH:mm:ss.fff, dd/MM/yy h:mm tt or yyyyMMdd'T'HHmmss, or
 * "epoch" / "epoch ms" (seconds / milliseconds since 1970): { src, parse(text) -> ms or null }.
 */
function compileTimeFormat(fmt) {
  fmt = String(fmt || '').trim();
  if (!fmt) return null;
  if (/^epoch(\s*s|\s*seconds)?$/i.test(fmt)) return { src: '\\d{9,10}(?:\\.\\d+)?', parse: (v) => (isFinite(+v) ? Math.round(+v * 1000) : null) };
  if (/^epoch\s*ms$/i.test(fmt)) return { src: '\\d{12,13}', parse: (v) => (isFinite(+v) ? +v : null) };
  const roles = [];
  let src = ''; // with a group for each part, to read the time
  let emb = ''; // without groups, to go inside a layout's pattern
  const tok = /yyyy|yy|MMMM|MMM|MM|M|dd|d|HH|H|hh|h|mm|m|ss|s|f+|F+|S+|tt|a|zzz|zz|z|Z|'[^']*'|\s+|./g;
  const add = (s) => {
    src += s;
    emb += s.replace(/^\((?!\?)/, '(?:');
  };
  let m;
  let any = false;
  while ((m = tok.exec(fmt))) {
    const t = m[0];
    if (TIME_TOKENS[t]) {
      add(TIME_TOKENS[t][0]);
      if (TIME_TOKENS[t][1]) roles.push(TIME_TOKENS[t][1]);
      any = true;
    } else if (/^[fFS]+$/.test(t)) {
      add('(\\d{1,' + t.length + '})');
      roles.push('frac');
    } else if (t[0] === "'") add(escapeRegExp(t.slice(1, -1)));
    else if (/^\s+$/.test(t)) add('\\s+');
    else add(escapeRegExp(t));
  }
  if (!any) return { error: 'The time format has no parts of a date or time in it (yyyy, MM, dd, HH, mm, ss...).' };
  const re = new RegExp('^' + src + '$');
  return {
    src: emb,
    parse: (text) => {
      const x = re.exec(String(text).trim());
      if (!x) return null;
      const v = {};
      roles.forEach((r, k) => (v[r] = x[k + 1]));
      let y = v.y !== undefined ? +v.y : v.y2 !== undefined ? 2000 + +v.y2 : null;
      let mo = v.mo !== undefined ? +v.mo : v.mon !== undefined ? MONTH_NO[v.mon.slice(0, 3).toLowerCase()] : null;
      const d = v.d !== undefined ? +v.d : null;
      if (y === null && mo !== null && d !== null) y = new Date().getUTCFullYear(); // no year: this year
      if (y === null || !mo || d === null) return null; // a time of day only
      let h = +(v.h || 0);
      if (v.ap) h = (h % 12) + (/p/i.test(v.ap) ? 12 : 0);
      const t = msOf(y, mo, d, h, v.mi, v.s, v.frac);
      return isNaN(t) ? null : t;
    },
  };
}

const LEVEL_TARGETS = ['trace', 'debug', 'info', 'warning', 'error', 'fatal', 'critical', 'event', 'other'];

/** A layout's pattern as { re, names, named, time, levels, error }. Cached. */
function compileLayout(def) {
  const key = JSON.stringify([def.pattern, def.timeFormat || '', def.levels || '']);
  let k = layoutCompileCache.get(key);
  if (k) return k;
  k = { key, re: null, names: [], named: false, time: null, levels: {}, error: '' };
  try {
    for (const part of String(def.levels || '').split(/[,;\n]+/)) {
      if (!part.trim()) continue;
      const m = /^\s*(.+?)\s*=\s*(.+?)\s*$/.exec(part);
      if (!m) throw new Error('Write level words as word=level, for example E=error, W=warning.');
      const lv = normaliseLevel(m[2]);
      if (!LEVEL_TARGETS.includes(lv) || (lv === 'other' && m[2].trim().toLowerCase() !== 'other')) throw new Error('"' + m[2] + '" is not a level: use trace, debug, info, warning, error, fatal or critical.');
      k.levels[m[1].toLowerCase()] = lv;
    }
    const tf = compileTimeFormat(def.timeFormat);
    if (tf && tf.error) throw new Error(tf.error);
    k.time = tf;
    const p = String(def.pattern || '').trim();
    if (!p) throw new Error('Type a pattern, for example {time} {level} {message}.');
    if (p.length > 2 && p[0] === '/' && p[p.length - 1] === '/') {
      k.re = new RegExp(p.slice(1, -1));
      k.names = [...p.matchAll(/\(\?<([A-Za-z_]\w*)>/g)].map((m) => m[1]);
      k.named = true;
      if (!k.names.length) throw new Error('A regular expression needs named groups, such as (?<time>...) and (?<level>...).');
    } else {
      const pieces = p.split(/(\{[^{}]*\})/);
      let src = '^\\s*';
      const seen = new Set();
      for (let j = 0; j < pieces.length; j++) {
        const piece = pieces[j];
        if (j % 2 === 0) {
          src += piece.split(/\s+/).map(escapeRegExp).join('\\s+');
          continue;
        }
        const name = piece.slice(1, -1).trim();
        if (!/^(\*|[A-Za-z_][\w.-]*)$/.test(name)) throw new Error('"' + piece + '" is not a field: use letters, digits and _ (for example {time}, {thread_id}), or {*} to skip text.');
        const low = name.toLowerCase();
        if (name !== '*') {
          if (seen.has(low)) throw new Error('{' + name + '} is in the pattern twice.');
          seen.add(low);
        }
        const next = pieces[j + 1] || '';
        const atEnd = j + 1 === pieces.length - 1 && !next.trim();
        let g;
        if (low === 'time') g = tf ? tf.src : TIME_ANY;
        else if (atEnd) g = '.*';
        else if (low === 'message' || low === 'msg') g = '.*?';
        else if (!next || /^\s/.test(next)) g = next ? '\\S+' : '.*?';
        else g = '.*?';
        if (name === '*') src += '(?:' + g + ')';
        else {
          src += '(' + g + ')';
          k.names.push(name);
        }
      }
      if (!k.names.length) throw new Error('Put at least one {field} in the pattern, for example {time} {level} {message}.');
      k.re = new RegExp(src);
    }
    if (k.names.some((nm) => nm === '__proto__')) throw new Error('__proto__ cannot be the name of a field.');
    if (k.names.length > LAYOUT_MAX_FIELDS) throw new Error('A layout can have up to ' + LAYOUT_MAX_FIELDS + ' fields.');
  } catch (e) {
    k.re = null;
    k.error = e.message || String(e);
  }
  layoutCompileCache.set(key, k);
  return k;
}

/* Your layouts' patterns never run on this thread: a JavaScript regular expression cannot be
 * stopped once it starts, and a pattern such as /^(\w+\s?)*$/ backtracks for minutes on one line
 * that almost fits. layout-worker.js runs them; runLayoutJob terminates the worker when it stops
 * sending heartbeats (one line stuck in the pattern) or runs too long overall, and the log is
 * then read as Other, with a note in the summary line saying why. */
const LAYOUT_MAX_FIELDS = 50;
const LAYOUT_STALL_MS = 2000; // no heartbeat this long: stopped
const LAYOUT_TOTAL_MS = 60000; // a whole file, at most
const LAYOUT_TICK_MS = 250; // how often the watchdog looks
const stoppedLayouts = new Map(); // doc id + layout key -> why it was stopped (until the layouts change)
let stoppedLayoutsVer = -1;
const layoutRunText = new WeakMap(); // tab -> the line index its layout runs were started for

/**
 * A worker's 'groups' result as fields per line: at(i) is null when line i doesn't fit, otherwise
 * its fields { name: text } (an object without a prototype, so a field named __proto__ is just a field).
 */
function layoutFields(names, start, vals) {
  return {
    at(i) {
      const s = start[i];
      if (s === undefined || s < 0) return null;
      const o = Object.create(null);
      for (let x = 0; x < names.length; x++) o[names[x]] = vals[s + x];
      return o;
    },
  };
}

/** Runs a compiled layout over lines in a worker:{ status: 'running' | 'done' | 'stopped' | 'error', hits, out, reason, cancel }. */
function runLayoutJob(k, lines, mode, onEnd) {
  const job = { status: 'running', hits: 0, out: null, reason: '', cancel: null };
  let worker;
  try {
    worker = new Worker('layout-worker.js');
  } catch (e) {
    job.status = 'error';
    job.reason = 'could not start: ' + ((e && e.message) || e);
    setTimeout(() => onEnd(job), 0);
    return job;
  }
  const start = Date.now();
  const finish = (status, reason) => {
    if (job.status !== 'running') return;
    clearInterval(watch);
    worker.terminate();
    job.status = status;
    job.reason = reason || '';
    onEnd(job);
  };
  // Silence is counted only while this (UI) thread could hear the worker: when this thread is busy,
  // the worker's start and its heartbeats wait behind it, so a late tick counts as one interval,
  // not the whole gap. A hung worker is still stopped after 2 s of silence even if this thread
  // stays busy (each tick adds at least one interval), and the 60 s limit is unchanged.
  let tick = start;
  let silent = 0;
  const watch = setInterval(() => {
    const now = Date.now();
    const gap = now - tick;
    tick = now;
    silent += gap > LAYOUT_TICK_MS * 2 ? LAYOUT_TICK_MS : gap;
    if (silent > LAYOUT_STALL_MS) finish('stopped', 'one line took over ' + LAYOUT_STALL_MS / 1000 + ' seconds');
    else if (now - start > LAYOUT_TOTAL_MS) finish('stopped', 'the file took over ' + LAYOUT_TOTAL_MS / 1000 + ' seconds');
  }, LAYOUT_TICK_MS);
  worker.onmessage = (ev) => {
    const d = ev.data || {};
    silent = 0;
    tick = Date.now();
    if (d.error) finish('error', d.error);
    else if (d.done) {
      job.hits = d.hits;
      job.out = d.start ? layoutFields(k.names, d.start, d.vals) : null;
      finish('done');
    }
  };
  worker.onerror = (ev) => {
    ev.preventDefault();
    finish('error', ev.message || 'the worker failed');
  };
  job.cancel = () => finish('cancelled');
  worker.postMessage({ source: k.re.source, flags: k.re.flags, names: k.names, named: k.named, lines, mode, max: 4000 });
  return job;
}

/**
 * The result of a layout's pattern over a tab's lines (mode 'groups': every line, for reading the
 * log; 'test': the sample lines detection looks at). Started on first use and cached with the line
 * index, so an edit to the tab starts again; while it runs the log is read without it, and when it
 * ends the tab's log view is read again.
 */
function layoutRun(c, doc, d, k, mode, lines) {
  if (stoppedLayoutsVer !== layoutsVersion) {
    stoppedLayouts.clear();
    stoppedLayoutsVer = layoutsVersion;
  }
  const prev = layoutRunText.get(doc);
  if (prev && prev !== c) cancelLayoutRuns(doc); // the tab's text has changed: its old runs are no use
  layoutRunText.set(doc, c);
  if (!c.layoutRuns) c.layoutRuns = new Map();
  const key = mode + '\u0000' + k.key;
  let job = c.layoutRuns.get(key);
  if (job) return job;
  const why = stoppedLayouts.get(doc.id + '\u0000' + k.key);
  if (why) {
    job = { status: 'stopped', reason: why, hits: 0, out: null };
    c.layoutRuns.set(key, job);
    return job;
  }
  job = runLayoutJob(k, lines, mode, (j) => {
    if (j.status === 'cancelled') {
      if (c.layoutRuns.get(key) === j) c.layoutRuns.delete(key);
      return;
    }
    if (j.status === 'stopped') {
      stoppedLayouts.set(doc.id + '\u0000' + k.key, j.reason);
      flashFindStatus('Layout “' + d.name + '” was stopped: ' + j.reason + ' in ' + tabTitle(doc) + '. Lines are read as Other.');
    }
    if (lineCache.get(doc) !== c) return; // the tab has changed since
    // A detection check that leaves the same layout detected doesn't need the log read again
    // (reading a large log is the costly part): only the summary's "checking…" note changes.
    if (mode === 'test' && c.log && c.log.detected && c.detVer === layoutsVersion) {
      const before = c.log.detected;
      c.detected = detectLogLayout(c, doc);
      if (c.detected === before) {
        c.log.detected = c.detected;
        if (/^checking your layout/.test(c.log.note)) c.log.note = c.detPending ? 'checking your layout “' + c.detPending + '”…' : '';
        // The rows are the same: only the summary line (its note) needs drawing again.
        if (getActive() === doc && advancedActive()) {
          updateLogSummary();
          updateAdvancedMinHeight();
        }
        return;
      }
    }
    c.log = null;
    c.detected = null;
    if (getActive() === doc && advancedActive()) refreshAdvanced();
  });
  c.layoutRuns.set(key, job);
  return job;
}

/** The tab's log reading once its layout workers have finished (or after timeoutMs). */
async function layoutRunsSettled(doc, timeoutMs = 70000) {
  const end = Date.now() + timeoutMs;
  for (;;) {
    const info = logInfo(doc);
    const c = layoutRunText.get(doc);
    const busy = !!c && !!c.layoutRuns && [...c.layoutRuns.values()].some((j) => j.status === 'running');
    if (!busy || Date.now() > end) return info;
    await new Promise((r) => setTimeout(r, 25));
  }
}

/** Stops a tab's running layout workers (its text changed, or it closed). */
function cancelLayoutRuns(doc) {
  const c = layoutRunText.get(doc);
  if (c && c.layoutRuns) for (const j of [...c.layoutRuns.values()]) if (j.cancel && j.status === 'running') j.cancel();
}

/** One line read with one of your layouts, from its fields as the worker found them (vals), or null when it doesn't fit. */
function parseCustomLine(def, head, vals) {
  const k = compileLayout(def);
  if (!k.re || !vals) return null;
  let ts = '';
  let lvRaw;
  let src = '';
  let msg;
  const f = {};
  for (const [nm, raw] of Object.entries(vals)) {
    const v = (raw || '').trim();
    const low = nm.toLowerCase();
    if (low === 'time') ts = v;
    else if (low === 'level') lvRaw = v;
    else if (low === 'source') src = v;
    else if (low === 'message' || low === 'msg') msg = v;
    else f[nm] = v;
  }
  let lv;
  if (lvRaw !== undefined) {
    lv = k.levels[lvRaw.toLowerCase()] || normaliseLevel(lvRaw);
    if (lv === 'other' && !k.levels[lvRaw.toLowerCase()]) lv = 'info'; // words you haven't listed count as Info
  } else {
    const g = LOG_GENERIC_LEVEL.exec(head.slice(0, 160));
    lv = g ? normaliseLevel(g[1]) : 'info';
  }
  const t = ts && k.time ? k.time.parse(ts) : undefined;
  return { ts, t: t === null ? undefined : t, lv, src, msg: msg === undefined ? head.trim() : msg, f };
}

/** The column key of a field: f_ and the name, as a CSS name. */
function fieldColKey(name) {
  return 'f_' + String(name).replace(/[^A-Za-z0-9_-]/g, '_');
}

/**
 * Per line: time as logged, level, source, review flag and kind (cached with the line index).
 * kind: 'entry', 'cont' (carries on the entry above), 'head' (a header line, not an entry) or ''.
 * Also each entry's own fields (fields[i], an object or null), message, and the time From / To use.
 */
function logInfo(doc) {
  const c = lineTimes(doc);
  const want = logLayoutChoice(doc);
  if (c.log && c.logWant === want && c.logVer === layoutsVersion) return c.log;
  if (!c.detected || c.detVer !== layoutsVersion) {
    c.detected = detectLogLayout(c, doc);
    c.detVer = layoutsVersion;
  }
  let id = want !== 'auto' ? want : c.detected;
  let def = layoutDef(id) || LOG_LAYOUTS.generic;
  // Your layouts: each line's fields come from layout-worker.js. While it runs, or if it was
  // stopped, the log is read as Other and the summary line says so (note).
  let customVals = null;
  let customId = '';
  let note = c.detPending && want === 'auto' ? 'checking your layout “' + c.detPending + '”…' : '';
  if (def.custom) {
    customId = id;
    const k = compileLayout(def.custom);
    const run = k.re ? layoutRun(c, doc, def.custom, k, 'groups', c.lines) : { status: 'error', reason: k.error };
    if (run.status === 'done') customVals = run.out;
    else {
      note = run.status === 'running' ? 'reading with “' + def.custom.name + '”…' : '“' + def.custom.name + '” was stopped: ' + run.reason + '; read as Other';
      id = 'generic';
      def = LOG_LAYOUTS.generic;
    }
  }
  const multiline = !!def.multiline;
  const n = c.lines.length;
  const fields = new Array(n);
  const msgs = new Array(n);
  const parentOf = new Array(n);
  const ftime = new Array(n);
  const fieldSeen = new Map(); // name -> entries that have it, in order of first appearance
  let csvHeader = null;
  const stamp = new Array(n);
  const time = new Array(n);
  const level = new Array(n);
  const source = new Array(n);
  const review = new Array(n);
  const kind = new Array(n);
  const counts = { error: 0, warning: 0, info: 0, debug: 0, trace: 0, event: 0, other: 0, review: 0 };
  let entries = 0;
  let parent = -1; // the entry that continuation lines belong to
  let w3cFields = null;
  let csvCols = null;
  let csvOpen = false; // inside a quoted CSV cell that runs over several lines
  const cont = (i) => {
    stamp[i] = '';
    level[i] = level[parent];
    source[i] = '↳ part of line ' + (parent + 1);
    review[i] = review[parent];
    kind[i] = 'cont';
    parentOf[i] = parent;
    fields[i] = null;
    msgs[i] = c.lines[i];
    ftime[i] = ftime[parent];
  };
  const skip = (i, k) => {
    stamp[i] = level[i] = source[i] = review[i] = '';
    kind[i] = k;
    parentOf[i] = -1;
    fields[i] = null;
    msgs[i] = c.lines[i];
    ftime[i] = c.times[i];
  };
  for (let i = 0; i < n; i++) {
    const line = c.lines[i];
    if (id === 'csv' && csvOpen && parent >= 0) {
      cont(i);
      if (quoteCount(line) % 2) csvOpen = false;
      continue;
    }
    if (!line.trim()) {
      skip(i, '');
      if (i < n - 1 || line !== '') entries++; // empty lines count, as before (not the one after the last line break)
      continue;
    }
    const head = line.length > 4000 ? line.slice(0, 4000) : line;
    let e = null;
    if (id === 'w3c' && line[0] === '#') {
      if (/^#Fields:/i.test(line)) w3cFields = line.replace(/^#Fields:\s*/i, '').trim().split(/\s+/);
      skip(i, 'head');
      continue;
    }
    if (id === 'csv') {
      const { cells, open } = splitCsv(head);
      if (!csvCols) {
        csvCols = csvColumns(cells);
        if (csvCols) {
          csvHeader = cells.map((h) => h.trim());
          skip(i, 'head');
          continue;
        }
      } else {
        const get = (k) => (csvCols[k] >= 0 ? (cells[csvCols[k]] || '').trim() : '');
        const f = {};
        const used = new Set([csvCols.level, csvCols.time, csvCols.source, csvCols.message]);
        csvHeader.forEach((h, x) => {
          if (!used.has(x) && h && cells[x] !== undefined) f[h] = cells[x].trim();
        });
        e = { ts: get('time'), lv: normaliseLevel(get('level')), src: get('source') + (get('id') ? ' · ' + get('id') : ''), msg: get('message') || head, f };
        csvOpen = open;
      }
    } else if (id === 'w3c' && w3cFields) {
      const cells = head.split(' ');
      const get = (k) => {
        const x = w3cFields.indexOf(k);
        return x >= 0 && cells[x] !== undefined && cells[x] !== '-' ? cells[x] : '';
      };
      if (cells.length >= Math.min(3, w3cFields.length)) {
        const st = get('sc-status');
        const f = {};
        for (const k of w3cFields) if (k !== 'date' && k !== 'time') f[k] = get(k);
        e = {
          ts: [get('date'), get('time')].filter(Boolean).join(' '),
          lv: st ? statusLevel(st) : 'info',
          src: get('c-ip') + (get('cs-username') ? ' · ' + get('cs-username') : ''),
          msg: [get('cs-method'), get('cs-uri-stem'), st].filter(Boolean).join(' '),
          f,
        };
      }
    } else if (id === 'syslog') e = parseSyslogLine(head);
    else if (id === 'web') e = parseWebLine(head);
    else if (id === 'json') e = parseJsonLine(head);
    else if (def.custom) e = parseCustomLine(def.custom, head, customVals.at(i));
    if (!e) e = parseCommonLine(head, i, c);
    if (!e && parent >= 0 && !c.stamps[i] && (multiline || LOG_CONTINUES.test(line))) {
      cont(i);
      continue;
    }
    if (!e && c.stamps[i]) {
      const g = LOG_GENERIC_LEVEL.exec(head.slice(0, 160));
      e = g ? { ts: c.stamps[i], lv: normaliseLevel(g[1]), src: '', msg: head } : { ts: c.stamps[i], lv: 'other', src: 'Unclassified log line', msg: head };
    }
    if (!e) e = { ts: '', lv: 'other', src: 'Unclassified log line', msg: head.trim() };
    const lv = e.lv || 'other';
    const rv = LOG_SEVERE.has(lv) ? 'Explicit log severity' : LOG_REVIEW_WORDS.test(e.msg || '') ? 'Review keyword' : '';
    stamp[i] = e.ts || '';
    time[i] = e.t === undefined ? null : e.t;
    level[i] = lv;
    source[i] = e.src || '';
    review[i] = rv;
    kind[i] = 'entry';
    parentOf[i] = i;
    fields[i] = e.f || null;
    msgs[i] = e.msg === undefined ? line : String(e.msg);
    ftime[i] = time[i] !== null ? time[i] : c.times[i];
    if (e.f) for (const k of Object.keys(e.f)) fieldSeen.set(k, (fieldSeen.get(k) || 0) + 1);
    parent = i;
    entries++;
    if (lv === 'fatal' || lv === 'critical') counts.error++;
    else counts[lv] = (counts[lv] || 0) + 1;
    if (rv) counts.review++;
  }
  const detailed = counts.trace > 0 || (id !== 'recording' && id !== 'generic');
  // The extra columns: every field seen; the layout says which are shown at first (JSON and CSV:
  // up to 4 that at least 30% of the entries have; your layouts: all of them).
  const names = [...fieldSeen.keys()];
  const withFields = Math.max(1, ...fieldSeen.values());
  const shown = def.custom ? names : def.fields ? def.fields.filter((k) => fieldSeen.has(k)) : names.filter((k) => fieldSeen.get(k) >= withFields * 0.3).slice(0, 4);
  const keys = new Set();
  const fieldCols = [];
  for (const name of names) {
    let key = fieldColKey(name);
    while (keys.has(key)) key += '_';
    keys.add(key);
    fieldCols.push({ key, name, label: FIELD_LABELS[name] || name, def: shown.includes(name) });
  }
  const colByKey = new Map(fieldCols.map((x) => [x.key, x]));
  c.log = { stamp, time, level, source, review, kind, counts, entries, detailed, layout: id, customId, note, detected: c.detected, fields, msgs, parentOf, ftime, fieldCols, colByKey };
  c.logWant = want;
  c.logVer = layoutsVersion;
  return c.log;
}

/** A log column's value on a line (continuation lines: their entry's). */
function logCellValue(doc, i, key) {
  const info = logInfo(doc);
  const p = info.parentOf[i];
  if (key === 'level' || key === 'source' || key === 'review') return info[key][p >= 0 ? p : i] || '';
  if (key === 'message') return info.msgs[i] || '';
  const col = info.colByKey.get(key);
  if (!col) return '';
  const f = p >= 0 ? info.fields[p] : null;
  return f && f[col.name] !== undefined ? f[col.name] : '';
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

/**
 * Readable time: any logged time as yyyy-MM-dd HH:mm:ss (,mmm when the log has fractions), e.g.
 * 20261029T100158, Dec  4 08:14:02, 04/Dec/2026:08:01:12 +0000, 12/4/2026 8:00:01 AM.
 * t: the time in ms when known. Times of day without a date stay as they are.
 */
function readableStamp(s, t) {
  if (!s || !findState.readableTime) return s || '';
  const m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})([.,]\d{1,6})?$/.exec(s);
  if (m) return m[1] + '-' + m[2] + '-' + m[3] + ' ' + m[4] + ':' + m[5] + ':' + m[6] + (m[7] ? ',' + m[7].slice(1) : '');
  if (t === null || t === undefined || !isFinite(t)) return s;
  const d = new Date(t);
  if (isNaN(d.getTime())) return s;
  const p = (v, w = 2) => String(v).padStart(w, '0');
  const frac = /:\d{2}[.,]\d/.test(s) || (/^\d{12,}$/.test(s) && d.getUTCMilliseconds());
  return d.getUTCFullYear() + '-' + p(d.getUTCMonth() + 1) + '-' + p(d.getUTCDate()) + ' ' + p(d.getUTCHours()) + ':' + p(d.getUTCMinutes()) + ':' + p(d.getUTCSeconds()) + (frac ? ',' + p(d.getUTCMilliseconds(), 3) : '');
}

/** Time column text: in the log view the time as logged (or readable), otherwise the stamp found. */
function timeCellText(r) {
  const c = lineTimes(r.doc);
  if (!logMode()) return c.stamps[r.line] || '';
  const info = logInfo(r.doc);
  const s = info.stamp[r.line] || c.stamps[r.line] || '';
  const own = info.time[r.line];
  return readableStamp(s, own !== null && own !== undefined ? own : c.dated[r.line] ? c.times[r.line] : null);
}

function escapeAttr(s) {
  return escapeHtml(String(s)).replace(/"/g, '&quot;');
}

/** The Layout list: Auto (the summary line names what it found), every built-in layout, your layouts, then New / Edit / Import / Export. */
function syncLayoutSelect(info) {
  const want = findState.logLayout || 'auto';
  const opt = ([k, l]) => '<option value="' + escapeAttr(k) + '">' + escapeHtml(l) + '</option>';
  const mine = customLayouts();
  const current = layoutDef(info.customId || info.layout);
  const actions = [['__new', 'New layout…']];
  if (current && current.custom) actions.push(['__edit', 'Edit “' + current.label + '”…']);
  actions.push(['__import', 'Import layouts…']);
  if (mine.length) actions.push(['__export', 'Export your layouts…']);
  const html =
    opt(['auto', 'Auto']) +
    Object.entries(LOG_LAYOUTS).map(([k, v]) => opt([k, v.label])).join('') +
    (mine.length ? '<optgroup label="Your layouts">' + mine.map((d) => opt([d.id, d.name])).join('') + '</optgroup>' : '') +
    '<optgroup label="────────">' + actions.map(opt).join('') + '</optgroup>';
  if (advLayout.dataset.html !== html) {
    advLayout.innerHTML = html;
    advLayout.dataset.html = html;
  }
  advLayout.value = want;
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
  const name = tabTitle(doc) + ' · ' + (layoutDef(info.layout) || LOG_LAYOUTS.generic).label;
  syncLayoutSelect(info);
  const s = info.detailed
    ? name + ' · ' + fmtCount(info.entries) + ' entries: ' + fmtCount(k.error) + ' errors, ' + fmtCount(k.warning) + ' warnings, ' + fmtCount(k.info) + ' info, ' + fmtCount(k.debug) + ' debug, ' + fmtCount(k.trace) + ' trace, ' + fmtCount(k.other + k.event) + ' other.'
    : name + ' · ' + fmtCount(info.entries) + ' entries: ' + fmtCount(k.error) + ' errors, ' + fmtCount(k.warning) + ' warnings, ' + fmtCount(k.info) + ' info, ' + fmtCount(k.debug + k.trace) + ' debug, ' + fmtCount(k.event + k.other) + ' events/other.';
  advLogSummary.textContent = (info.note ? '(' + info.note + ') ' : '') + s + ' Explicit error and warning levels are not a diagnosis.';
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
    start = c.firstDay + timeOfDayMs(m[1], m[2], m[3] || 0, m[4]);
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
  // Column filters (log view): rows whose column is one of the values asked for, in every column
  // that has some; none whose column has a value hidden.
  const colIs = new Map();
  const colNot = [];
  if (log) {
    for (const f of findState.colFilters) {
      if (f.not) colNot.push(f);
      else {
        if (!colIs.has(f.key)) colIs.set(f.key, new Set());
        colIs.get(f.key).add(f.value);
      }
    }
  }
  const colsOn = colIs.size > 0 || colNot.length > 0;
  for (const doc of scopeDocs()) {
    const c = lineTimes(doc);
    const linfo = log ? logInfo(doc) : null;
    const info = levelsOn ? linfo : null;
    const times = linfo ? linfo.ftime : c.times;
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
      if (useRange && !range.matches(i + 1, times[i])) ok = false;
      if (ok && matchLines && !matchLines.has(i)) ok = false;
      if (ok && info && !logLevelMatches(info, i, !!bms[i])) ok = false;
      if (ok && colsOn) {
        for (const [key, values] of colIs) if (!values.has(logCellValue(doc, i, key))) ok = false;
        if (ok && colNot.some((f) => logCellValue(doc, i, f.key) === f.value)) ok = false;
      }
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
  const log = logMode();
  const timeOf = (r) => (log ? logInfo(r.doc).ftime[r.line] : lineTimes(r.doc).times[r.line]);
  if (k === 'time') {
    cmp = (a, b) => {
      const ta = timeOf(a);
      const tb = timeOf(b);
      if (ta == null && tb == null) return byDocLine(a, b);
      if (ta == null) return 1;
      if (tb == null) return -1;
      return (ta - tb) * d || byDocLine(a, b);
    };
  } else if (k === 'file') {
    cmp = (a, b) => tabTitle(a.doc).localeCompare(tabTitle(b.doc)) * d || a.line - b.line;
  } else if (log && (k === 'level' || k === 'source' || k === 'review' || k.startsWith('f_'))) {
    // Numbers in order (2 before 10); empty values last either way.
    const coll = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });
    const vals = new Map(rows.map((r) => [r.key, logCellValue(r.doc, r.line, k)]));
    cmp = (a, b) => {
      const va = vals.get(a.key);
      const vb = vals.get(b.key);
      if (!va !== !vb) return va ? -1 : 1;
      return coll.compare(va, vb) * d || byDocLine(a, b);
    };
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
  renderColumnFilters();
  updateAdvancedMinHeight();
  renderGrid();
  autoFitColumns();
  renderHeader();
}

/**
 * The pane is never shorter than its heading, summary, filters and status lines plus a few rows of
 * the list, so those lines are never squashed; any taller is up to the splitter. (A CSS min-height
 * of min-content can't do this: in height it means the whole list.)
 */
function updateAdvancedMinHeight() {
  if (advPane.classList.contains('hidden')) return;
  const win = paneWin();
  const cs = win.getComputedStyle(advPane);
  let h = parseFloat(cs.paddingTop) + parseFloat(cs.paddingBottom) + parseFloat(cs.borderTopWidth) + parseFloat(cs.borderBottomWidth);
  const gap = parseFloat(cs.rowGap) || 0;
  let n = 0;
  for (const el of advPane.children) {
    const s = win.getComputedStyle(el);
    if (s.display === 'none' || s.position === 'absolute' || s.position === 'fixed') continue;
    h += el === advGrid ? 84 : el.offsetHeight; // the list: its headings and about three rows
    n++;
  }
  h += gap * Math.max(0, n - 1);
  advPane.style.minHeight = Math.ceil(h) + 'px';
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
  const cols = gridColumns();
  const msgOnly = log && logColPrefs(logInfo(getActive()).layout).message;
  let html = '';
  for (let i = first; i < last; i++) {
    const r = rows[i];
    const c = lineTimes(r.doc);
    const bm = (r.doc.bookmarks || {})[r.line];
    const text = c.lines[r.line];
    const info = log ? logInfo(r.doc) : null;
    let cls = 'adv-row' + (i % 2 ? ' alt' : '');
    if (findState.selected.has(r.key)) cls += ' selected';
    if (i === findState.current) cls += ' current';
    if (bm) cls += ' bm bm-' + bm.toLowerCase();
    html += '<div class="' + cls + '" data-i="' + i + '">';
    for (const col of cols) {
      if (col.key === 'file' && !showFile) continue;
      if (col.key === 'text') {
        const shown = msgOnly && info.kind[r.line] === 'entry' ? info.msgs[r.line] : text;
        html += '<span class="c c-text" data-col="text" title="' + escapeAttr(text.slice(0, 500)) + '">' + highlightLineHtml(shown, matcher) + '</span>';
        continue;
      }
      let v;
      let extra = '';
      if (col.key === 'line') v = String(r.line + 1);
      else if (col.key === 'time') v = timeCellText(r);
      else if (col.key === 'file') v = tabTitle(r.doc);
      else if (col.key === 'level' || col.key === 'source' || col.key === 'review') {
        v = info[col.key][r.line] || '';
        if (col.key === 'level') extra = v === 'error' || v === 'fatal' || v === 'critical' ? ' lv-error' : v === 'warning' ? ' lv-warning' : '';
      } else v = info.kind[r.line] === 'entry' ? fieldValue(info, r.line, col.name) : '';
      html += '<span class="c ' + col.cls + extra + '" data-col="' + escapeAttr(col.key) + '"' + (col.field ? ' style="width:var(--col-' + col.key + ',120px)" title="' + escapeAttr(v.slice(0, 500)) + '"' : '') + '>' + escapeHtml(v) + '</span>';
    }
    html += '</div>';
  }
  advRows.innerHTML = html;
  if (!rows.length) {
    advRows.innerHTML = '<div class="adv-empty">' + (findInput.value || advFrom.value || advTo.value || advHide.value || (log && (!findState.levels.has('All') || findState.colFilters.length)) ? 'No lines match the filters.' : 'This document is empty.') + '</div>';
  }
}

/** An entry's field by name ('' when it has none). */
function fieldValue(info, i, name) {
  const f = info.fields[i];
  return f && f[name] !== undefined ? String(f[name]) : '';
}

const COLUMNS = [
  { key: 'line', label: 'Line #', cls: 'c-line' },
  { key: 'time', label: 'Time', cls: 'c-time' },
  { key: 'file', label: 'File', cls: 'c-file' },
  { key: 'text', label: 'Text', cls: 'c-text' },
];

// Log view columns that can be switched off (Line # and the text can't).
const LOG_OPTIONAL_COLUMNS = [
  ['time', 'Time (as logged)'],
  ['level', 'Level'],
  ['source', 'Source'],
  ['review', 'Review flag'],
];

/** The column settings of a layout: { show: [keys], hide: [keys], message: bool }. */
function logColPrefs(layout) {
  const p = findState.colPrefs[layout];
  return p && typeof p === 'object' ? p : {};
}

/**
 * Log view columns for the active tab's layout: Line #, Time, File, Level, Source, Review flag,
 * the layout's own fields, then the line (or only its message). A right-click on the headings
 * shows / hides them; each layout remembers its choice.
 */
function logColumns(info) {
  const p = logColPrefs(info.layout);
  const on = (key, d) => ((p.show || []).includes(key) ? true : (p.hide || []).includes(key) ? false : d);
  const cols = [{ key: 'line', label: 'Line #', cls: 'c-line' }];
  if (on('time', true)) cols.push({ key: 'time', label: 'Time (as logged)', cls: 'c-time' });
  cols.push({ key: 'file', label: 'File', cls: 'c-file' });
  for (const [key, label] of LOG_OPTIONAL_COLUMNS.slice(1)) if (on(key, true)) cols.push({ key, label, cls: 'c-' + key });
  for (const f of info.fieldCols) if (on(f.key, f.def)) cols.push({ key: f.key, label: f.label, name: f.name, cls: 'c-field', field: true });
  cols.push({ key: 'text', label: p.message ? 'Message' : 'Original log line', cls: 'c-text' });
  return cols;
}

function gridColumns() {
  return logMode() ? logColumns(logInfo(getActive())) : COLUMNS;
}

function setLogColumn(layout, key, on) {
  const p = { show: [], hide: [], ...logColPrefs(layout) };
  p.show = p.show.filter((k) => k !== key);
  p.hide = p.hide.filter((k) => k !== key);
  (on ? p.show : p.hide).push(key);
  findState.colPrefs = { ...findState.colPrefs, [layout]: p };
  if (!on && findState.sortKey === key) {
    findState.sortKey = 'line';
    findState.sortDir = 1;
  }
  refreshAdvanced();
  scheduleSessionSave();
}

/** Right-click on the column headings: tick the columns to show. */
function showColumnsMenu(x, y) {
  if (!logMode()) return;
  const info = logInfo(getActive());
  const layout = info.layout;
  const shown = new Set(logColumns(info).map((c) => c.key));
  const p = logColPrefs(layout);
  const item = (key, label) => ({ label, checked: shown.has(key), action: () => setLogColumn(layout, key, !shown.has(key)) });
  const items = [{ label: 'COLUMNS · ' + (layoutDef(layout) || LOG_LAYOUTS.generic).label.toUpperCase(), header: true }];
  for (const [key, label] of LOG_OPTIONAL_COLUMNS) items.push(item(key, label));
  if (info.fieldCols.length) {
    items.push('sep');
    const many = info.fieldCols.length > 14;
    const fieldItems = info.fieldCols.map((f) => item(f.key, f.label));
    if (many) items.push({ label: 'Fields of this log', submenu: fieldItems });
    else items.push(...fieldItems);
  }
  items.push('sep');
  items.push({
    label: 'Last column: the message only',
    checked: !!p.message,
    action: () => {
      findState.colPrefs = { ...findState.colPrefs, [layout]: { show: [], hide: [], ...p, message: !p.message } };
      refreshAdvanced();
      scheduleSessionSave();
    },
  });
  items.push({
    label: 'Columns this layout starts with',
    icon: '↺',
    disabled: !findState.colPrefs[layout],
    action: () => {
      const next = { ...findState.colPrefs };
      delete next[layout];
      findState.colPrefs = next;
      refreshAdvanced();
      scheduleSessionSave();
    },
  });
  showContextMenu(x, y, items, advPane.ownerDocument);
}

/* ---------- column filters (log view: "Status = 500", "Program ≠ kernel") ---------- */

const advColFilters = document.getElementById('adv-col-filters');

function addColumnFilter(key, label, value, not) {
  if (findState.colFilters.some((f) => f.key === key && f.value === value && f.not === not)) return;
  findState.colFilters = findState.colFilters.filter((f) => !(f.key === key && f.value === value)).concat([{ key, label, value, not }]);
  refreshFind(false);
  scheduleSessionSave();
}

function removeColumnFilter(n) {
  findState.colFilters = findState.colFilters.filter((_, k) => k !== n);
  refreshFind(false);
  scheduleSessionSave();
}

function renderColumnFilters() {
  const on = advancedActive() && logMode() && findState.colFilters.length > 0;
  advColFilters.classList.toggle('hidden', !on);
  if (!on) return;
  advColFilters.innerHTML =
    '<span class="adv-chips-label">Column filters:</span>' +
    findState.colFilters
      .map((f, n) => '<span class="adv-chip' + (f.not ? ' not' : '') + '" title="' + (f.not ? 'Hiding rows where ' : 'Showing rows where ') + escapeAttr(f.label) + ' is ' + escapeAttr(f.value ? '“' + f.value + '”' : 'empty') + '">' + escapeHtml(f.label) + (f.not ? ' ≠ ' : ' = ') + escapeHtml(f.value ? quoteLabel(f.value) : '(empty)') + '<button data-n="' + n + '" title="Remove this filter" aria-label="Remove this filter">✕</button></span>')
      .join('');
}

function renderHeader() {
  const log = logMode();
  if (!log && !['line', 'time', 'file', 'text'].includes(findState.sortKey)) {
    findState.sortKey = 'line';
    findState.sortDir = 1;
  }
  advHeader.innerHTML = gridColumns().map((col) => {
    const arrow = findState.sortKey === col.key ? (findState.sortDir > 0 ? ' ▲' : ' ▼') : '';
    const resizer = col.key === 'text' ? '' : '<span class="col-resize" data-col="' + escapeAttr(col.key) + '"></span>';
    const style = col.field ? ' style="width:var(--col-' + col.key + ',120px)"' : '';
    return '<span class="c ' + col.cls + '" data-sort="' + escapeAttr(col.key) + '"' + style + ' title="' + escapeAttr(col.label + (log ? ' · click to sort, right-click to choose the columns' : ' · click to sort')) + '">' + escapeHtml(col.label) + arrow + resizer + '</span>';
  }).join('');
  applyColumnWidths();
}

let measureCtx = null;
const FIT_SAMPLE = 20000; // rows looked at for a column's width (evenly spread over the list)

function fitFonts() {
  if (!measureCtx) measureCtx = document.createElement('canvas').getContext('2d');
  const sample = advRows.querySelector('.adv-row .c');
  return {
    cell: sample ? paneWin().getComputedStyle(sample).font : '12px Consolas, "Cascadia Code", monospace',
    head: advHeader.querySelector('.c') ? paneWin().getComputedStyle(advHeader.querySelector('.c')).font : '600 12.5px "Segoe UI", sans-serif',
  };
}

/** Width of the widest of some texts: the longest few by length are measured. */
function widestText(texts, font) {
  measureCtx.font = font;
  const top = [];
  for (const t of texts) {
    if (!t) continue;
    if (top.length < 24) top.push(t);
    else {
      let k = 0;
      for (let j = 1; j < top.length; j++) if (top[j].length < top[k].length) k = j;
      if (t.length > top[k].length) top[k] = t;
    }
  }
  let max = 0;
  for (const t of top) max = Math.max(max, measureCtx.measureText(t).width);
  return max;
}

function* fitRows() {
  const rows = findState.rows;
  const step = rows.length > FIT_SAMPLE ? rows.length / FIT_SAMPLE : 1;
  for (let x = 0; x < rows.length; x += step) yield rows[Math.floor(x)];
}

/** Width a column needs for its heading and its longest cell. */
function columnFitWidth(col, fonts) {
  const label = (gridColumns().find((c) => c.key === col) || {}).label || '';
  measureCtx.font = fonts.head;
  const head = measureCtx.measureText(label).width + 14; // + room for the sort arrow
  const texts = (function* () { for (const r of fitRows()) yield cellTextFor(r, col, null); })();
  const w = Math.max(head, widestText(texts, fonts.cell));
  return Math.round(Math.max(40, Math.min(1000, w + 18))); // padding 8 + 8, border
}

/** Double-click a column edge: fit it to its text again (and keep fitting it). */
function autoFitColumn(col) {
  if (!col || col === 'text') return;
  delete findState.colManual[col];
  findState.colWidths[col] = columnFitWidth(col, fitFonts());
  applyColumnWidths();
  scheduleSessionSave();
}

/**
 * Every column the user has not sized by dragging is as wide as its longest text; the Text column is
 * as wide as its longest line, so long lines scroll sideways rather than being cut.
 */
function autoFitColumns() {
  const fonts = fitFonts();
  const showFile = advScope.value === 'all';
  for (const col of gridColumns()) {
    if (col.key === 'text' || (col.key === 'file' && !showFile) || findState.colManual[col.key]) continue;
    findState.colWidths[col.key] = columnFitWidth(col.key, fonts);
  }
  const msgOnly = logMode() && logColPrefs(logInfo(getActive()).layout).message;
  const texts = (function* () {
    for (const r of fitRows()) {
      const t = msgOnly && logInfo(r.doc).kind[r.line] === 'entry' ? logInfo(r.doc).msgs[r.line] : lineTimes(r.doc).lines[r.line];
      yield t && t.length > 2000 ? t.slice(0, 2000) : t;
    }
  })();
  findState.textWidth = Math.ceil(Math.min(30000, widestText(texts, fonts.cell) + 24));
}

function applyColumnWidths() {
  for (const [k, w] of Object.entries(findState.colWidths)) advGrid.style.setProperty('--col-' + k, w + 'px');
  // The list is as wide as its columns and its longest text, and scrolls sideways when the pane is
  // narrower; the headings move with it.
  const showFile = advScope.value === 'all';
  let w = 4 + 2 + Math.max(120, findState.textWidth || 0);
  for (const col of gridColumns()) {
    if (col.key === 'text' || (col.key === 'file' && !showFile)) continue;
    w += findState.colWidths[col.key] || 120;
  }
  advGrid.style.setProperty('--grid-min', w + 'px');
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
  const wasHidden = findBar.classList.contains('hidden');
  findBar.classList.remove('hidden');
  const modeChanges = advanced !== undefined && advanced !== advToggle.checked;
  if (modeChanges) advToggle.checked = advanced;
  // Closing the bar hides the Advanced pane but leaves the checkbox as it was, so a bar that was
  // hidden always needs its pane put back in step, even when the mode itself is unchanged.
  if (modeChanges || wasHidden) applyAdvancedVisibility(true); // refreshFind below reads the rows once, with the final find text
  const selected = lastFocused === 'editor' ? editor.value.slice(editor.selectionStart, editor.selectionEnd) : '';
  if (selected && !selected.includes('\n')) {
    findInput.value = selected;
    advFind.value = selected;
  }
  findInput.focus();
  findInput.select();
  refreshFind(true);
  scheduleSessionSave();
  syncToolbarFindButtons();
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
  if (layoutMode === 'preview-only') focusPreviewKeepingPlace();
  else editor.focus();
}

/** Shows or hides the Advanced pane; skipRefresh: the caller reads the rows itself straight after. */
function applyAdvancedVisibility(skipRefresh) {
  syncToolbarFindButtons();
  const show = advancedActive();
  const out = advPoppedOut();
  advPane.classList.toggle('hidden', !show);
  advSplitter.classList.toggle('hidden', !show || findState.maximised || out);
  document.body.classList.toggle('adv-maximised', show && findState.maximised && !out);
  advFind.parentElement.classList.toggle('hidden', !show);
  advPane.style.height = out ? '' : findState.paneHeight + 'px';
  if (show) {
    renderHeader();
    if (!skipRefresh) refreshAdvanced();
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
        // Log view: the columns shown (and File), the whole line last.
        if (logMode()) return gridColumns().map((col) => (col.key === 'text' ? c.lines[r.line] : cellTextFor(r, col.key, null))).join('\t');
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
  if (col.startsWith('f_')) return logInfo(r.doc).kind[r.line] === 'entry' ? logCellValue(r.doc, r.line, col) : '';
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
  items.push({ label: logMode() ? 'Copy as table (the columns shown, and the file)' : 'Copy as table (line, time, file, text)', icon: '⧉', action: () => copyRows(rows, 'table') });
  items.push('sep');
  if (rv) {
    items.push({ label: 'Show from here   (' + rv + ')', icon: '↓', action: () => setFilterBox(advFrom, rv) });
    items.push({ label: 'Show up to here   (' + rv + ')', icon: '↑', action: () => setFilterBox(advTo, rv) });
  }
  // Log view, on a Level, Source, Review flag or field cell: filter on that column's value.
  const colDef = logMode() && !many ? gridColumns().find((x) => x.key === col && (x.field || ['level', 'source', 'review'].includes(x.key))) : null;
  const colValue = colDef ? logCellValue(r.doc, r.line, col) : null;
  if ((cell && cell.length <= 120) || colDef) {
    const sub = [];
    if (colDef && colValue.length <= 200) {
      const what = colDef.label + ' = ' + (colValue ? quoteLabel(colValue) : '(empty)');
      sub.push({ label: 'Show only rows where ' + what, icon: '◉', action: () => addColumnFilter(colDef.key, colDef.label, colValue, false) });
      sub.push({ label: 'Hide rows where ' + what, icon: '◌', action: () => addColumnFilter(colDef.key, colDef.label, colValue, true) });
      if (cell && cell.length <= 120) sub.push('sep');
    }
    if (cell && cell.length <= 120) {
      sub.push({ label: 'Show only rows containing this', icon: '◉', disabled: advRegex.checked, action: () => appendTerm(advFind, cell) });
      sub.push({ label: 'Hide rows containing this', icon: '◌', action: () => appendTerm(advHide, cell) });
    }
    items.push({ label: 'Filter by ' + (colDef ? colDef.label + ' ' + (colValue ? quoteLabel(colValue) : '(empty)') : quoteLabel(cell)), icon: '⎽', submenu: sub });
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
    if (layoutMode === 'preview-only') focusPreviewKeepingPlace();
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
  endSideBySide(false); // the editor gets its old size back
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

/** Side by side: Advanced Find in its own window on the right half of the screen, the editor on the left. */
let sideBySide = null; // { wasOut } while the windows are side by side
async function tileSideBySide() {
  if (sideBySide) {
    endSideBySide(true); // a second click: back to how it was
    return;
  }
  const wasOut = advPoppedOut();
  if (!wasOut) popOutAdvanced();
  if (!advPoppedOut()) return;
  // The pop-out window is made by the app a moment after window.open: wait for it.
  for (let k = 0; k < 20; k++) {
    try {
      await invoke('cmd_tile_side_by_side', { popWasOut: wasOut });
      sideBySide = { wasOut };
      updateTileButton();
      return;
    } catch (e) {
      if (k === 19) flashFindStatus('The windows could not be put side by side.');
      await new Promise((r) => setTimeout(r, 100));
    }
  }
}

/** Side by side ends: the windows go back to their places; `dock`: put Advanced Find back too if it wasn't popped out before. */
function endSideBySide(dock) {
  const s = sideBySide;
  if (!s) return;
  sideBySide = null;
  updateTileButton();
  invoke('cmd_untile_side_by_side').catch((e) => console.error('side by side', e));
  if (dock && !s.wasOut) dockAdvanced();
}

function updateTileButton() {
  const b = advPane.querySelector('#adv-tile'); // in the pop-out window while Advanced Find is there
  b.classList.toggle('active', !!sideBySide);
  b.setAttribute('aria-pressed', sideBySide ? 'true' : 'false');
  b.title = sideBySide
    ? 'Side by side is on: click to put the windows back as they were'
    : 'Side by side: the editor fills the left half of the screen and Advanced Find, in its own window, the right half';
}

/* ---------- toolbar Find / Advanced Find: click to show, click again to hide ---------- */

let advOpenedFindBar = false; // the toolbar's Advanced Find opened the find bar too (so it closes it too)
function toggleFindFromToolbar() {
  if (!findBar.classList.contains('hidden') && !advToggle.checked) closeFindBar();
  else openFindBar(false);
}

function toggleAdvancedFromToolbar() {
  if (advancedActive()) {
    if (advOpenedFindBar) {
      advOpenedFindBar = false;
      dockAdvanced();
      closeFindBar();
    } else advPane.querySelector('#adv-close').click(); // the find bar stays, as it was
    return;
  }
  advOpenedFindBar = findBar.classList.contains('hidden');
  openFindBar(true);
}

/** Ctrl+Shift+F (menu accelerator): opens Advanced Find; a later toolbar click closes what it opened. */
function openAdvancedFromShortcut() {
  if (!advancedActive()) advOpenedFindBar = findBar.classList.contains('hidden');
  openFindBar(true);
}

/** The toolbar's Find and Advanced Find buttons look pressed while what they show is showing. */
function syncToolbarFindButtons() {
  const open = !findBar.classList.contains('hidden');
  for (const [cmd, on] of [['find-replace', open && !advToggle.checked], ['find-advanced', open && advToggle.checked]]) {
    const b = document.querySelector('.toolbar [data-cmd="' + cmd + '"]');
    if (!b) continue;
    b.classList.toggle('active', on);
    b.setAttribute('aria-pressed', on ? 'true' : 'false');
  }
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
    advOpened: advOpenedFindBar,
    find: findInput.value,
    replace: replaceInput.value,
    from: advFrom.value,
    to: advTo.value,
    hide: advHide.value,
    addBookmarks: findState.addBookmarks,
    levels: [...findState.levels],
    readableTime: findState.readableTime,
    logLayout: findState.logLayout,
    colFilters: findState.colFilters.map((f) => ({ ...f })),
  };
}

function cleanTabFind(s) {
  if (!s || typeof s !== 'object') return null;
  const str = (v) => (typeof v === 'string' ? v : '');
  const levels = Array.isArray(s.levels) ? s.levels.filter((v) => typeof v === 'string') : [];
  return {
    open: !!s.open,
    advanced: !!s.advanced,
    advOpened: !!s.advOpened,
    find: str(s.find),
    replace: str(s.replace),
    from: str(s.from),
    to: str(s.to),
    hide: str(s.hide),
    addBookmarks: !!s.addBookmarks,
    levels: levels.length ? levels : ['All'],
    readableTime: !!s.readableTime,
    logLayout: typeof s.logLayout === 'string' && (LOG_LAYOUTS[s.logLayout] || s.logLayout.startsWith('u:')) ? s.logLayout : 'auto',
    colFilters: (Array.isArray(s.colFilters) ? s.colFilters : []).filter((f) => f && typeof f.key === 'string' && typeof f.label === 'string' && typeof f.value === 'string').map((f) => ({ key: f.key, label: f.label, value: f.value, not: !!f.not })),
  };
}

/** What a tab's find bar needs in session.json (nothing for a tab that never used it). */
function tabFindForSession(doc) {
  const s = doc.id === findOwnerId ? snapshotTabFind() : doc.findUi;
  if (!s) return undefined;
  const used = s.open || s.find || s.replace || s.from || s.to || s.hide || s.addBookmarks || s.readableTime || (s.logLayout && s.logLayout !== 'auto') || (s.colFilters && s.colFilters.length) || (s.levels && !(s.levels.length === 1 && s.levels[0] === 'All'));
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
  findState.logLayout = s.logLayout;
  findState.colFilters = s.colFilters;
  advToggle.checked = s.advanced;
  advOpenedFindBar = s.open && s.advanced && s.advOpened; // whether this tab's Advanced Find opened its bar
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
  syncToolbarFindButtons();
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
    colManual: findState.colManual,
    colPrefs: findState.colPrefs,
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

const MAX_ICON = '<svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><rect x="0.5" y="0.5" width="9" height="9" fill="none" stroke="currentColor"/></svg>';
const RESTORE_ICON = '<svg viewBox="0 0 10 10" width="10" height="10" aria-hidden="true"><rect x="0.5" y="2.5" width="7" height="7" fill="none" stroke="currentColor"/><path d="M2.5 2.5V0.5h7v7h-2" fill="none" stroke="currentColor"/></svg>';
/** Maximize / Restore: the Windows title-bar icons (one square, two overlapping squares). */
function setMaxButton() {
  advMax.innerHTML = findState.maximised ? RESTORE_ICON : MAX_ICON;
  advMax.title = findState.maximised ? 'Restore: give the editor its space back' : 'Maximize: make the list fill the window';
  advMax.setAttribute('aria-label', findState.maximised ? 'Restore' : 'Maximize');
}

function restoreSharedFindState(s) {  advCase.checked = !!s.matchCase;
  advWord.checked = !!s.wholeWord;
  advRegex.checked = !!s.regex;
  advWild.checked = !s.regex && !!s.wildcard;
  advScope.value = s.scope === 'all' ? 'all' : 'tab';
  advFind.placeholder = advRegex.checked ? 'regular expression' : advWild.checked ? 'term*, *term, ...' : 'term, term, ...';
  if (s.paneHeight >= 100) findState.paneHeight = s.paneHeight;
  findState.maximised = !!s.maximised;
  setMaxButton();
  if (s.sortKey) findState.sortKey = s.sortKey;
  if (s.sortDir) findState.sortDir = s.sortDir;
  if (s.colWidths) findState.colWidths = { ...findState.colWidths, ...s.colWidths };
  if (s.colManual && typeof s.colManual === 'object' && !Array.isArray(s.colManual)) findState.colManual = s.colManual;
  if (s.colPrefs && typeof s.colPrefs === 'object' && !Array.isArray(s.colPrefs)) findState.colPrefs = s.colPrefs;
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
  advLayout.addEventListener('change', () => {
    const v = advLayout.value;
    if (v.startsWith('__')) {
      advLayout.value = findState.logLayout || 'auto'; // an action, not a layout
      const info = logInfo(getActive());
      if (v === '__new') openLayoutDialog(null);
      else if (v === '__edit') openLayoutDialog(info.customId || info.layout);
      else if (v === '__import') importLayouts();
      else if (v === '__export') exportLayouts();
      return;
    }
    findState.logLayout = layoutDef(v) ? v : 'auto';
    refreshAdvanced();
    scheduleSessionSave();
  });
  advColFilters.addEventListener('click', (e) => {
    const b = e.target.closest('button[data-n]');
    if (b) removeColumnFilter(Number(b.dataset.n));
  });
  advHeader.addEventListener('contextmenu', (e) => {
    if (!logMode()) return;
    e.preventDefault();
    showColumnsMenu(e.clientX, e.clientY);
  });
  advClearFilters.addEventListener('click', () => {
    advFrom.value = advTo.value = advHide.value = '';
    findInput.value = advFind.value = '';
    findState.levels = new Set(['All']);
    findState.colFilters = [];
    matcherCache.key = null;
    refreshFind(false);
    scheduleSessionSave();
  });
  advReset.addEventListener('click', () => {
    advFrom.value = advTo.value = advHide.value = '';
    findInput.value = advFind.value = '';
    for (const d of docs) d.removedLines = new Set();
    findState.levels = new Set(['All']);
    findState.colFilters = [];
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
    setMaxButton();
    applyAdvancedVisibility();
    scheduleSessionSave();
  });
  advPopBtn.addEventListener('click', toggleAdvancedPopout);
  document.getElementById('adv-tile').addEventListener('click', tileSideBySide);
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
    advHeader.style.transform = advBody.scrollLeft ? 'translateX(' + -advBody.scrollLeft + 'px)' : '';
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
    const col = cellEl ? cellEl.dataset.col || null : null;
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
    const col = cellEl ? cellEl.dataset.col || 'text' : 'text';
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
    const startW = findState.colWidths[col] || (handle.parentElement ? handle.parentElement.offsetWidth : 120);
    const win = paneWin(); // the main window, or the pop-out
    const onMove = (ev) => {
      findState.colWidths[col] = Math.max(40, Math.min(1000, startW + ev.clientX - startX));
      findState.colManual[col] = true;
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
  window.addEventListener('resize', () => {
    scheduleGridRender();
    updateAdvancedMinHeight(); // the filters may wrap onto more lines
  });
}
