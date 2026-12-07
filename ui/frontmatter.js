/* Markdown documents that start with a metadata block ("frontmatter"):
 *
 *   ---
 *   title: Notes
 *   tags: [a, b]
 *   ---
 *   # The document itself
 *
 * - frontmatterOf(text): is there such a block, and where does it end? (bounded: at most 64 KiB and
 *   2,048 lines are looked at, line by line, with no whole-document regular expression).
 * - markdownBody(text): the part after the block. The preview, Outline, print and export all show
 *   this same part; offsets into it are rebased onto the whole text with `offset`.
 * - headingsOf(text): the Outline, from marked's own tokens (so it matches the preview exactly and a
 *   metadata delimiter can never be taken for a heading underline).
 * - wiki links: [[Note]] and [[Note|Label]] are shown as inert labels (no navigation in this version).
 * - propertiesOf(block): a narrow, bounded reading of simple metadata for the Properties section.
 *
 * Nothing here changes the document: the text on disk and in the editor stays exactly as it was.
 * Loaded before extras.js, position-sync.js and renderer.js. */

const FM_MAX_UNITS = 65536; // UTF-16 units of the document looked at (64 KiB of UTF-8 text or more)
const FM_MAX_LINES = 2048;
const FM_NONE = Object.freeze({ state: 'none', bodyStart: 0 });

let fmCache = { text: null, result: FM_NONE };

/**
 * The metadata block at the start of a Markdown text (already decoded: no BOM, \n line ends).
 * state: 'none' (no block: all of it is Markdown), 'recognized' (a block, start..end, body from
 * bodyStart; `invalid` when it looks like metadata but can't be read), 'unclosed' (a --- line with no
 * closing line: shown as Markdown) or 'limit' (too big to look at: shown as Markdown).
 */
function frontmatterOf(text) {
  if (typeof text !== 'string') return FM_NONE;
  if (fmCache.text === text) return fmCache.result;
  const result = findFrontmatter(text);
  fmCache = { text, result };
  return result;
}

function findFrontmatter(text) {
  // The opening line: exactly "---" in column 0 on the very first line, then spaces/tabs only.
  if (text.charCodeAt(0) !== 45 || !text.startsWith('---')) return FM_NONE;
  const head = text.length > FM_MAX_UNITS ? text.slice(0, FM_MAX_UNITS) : text;
  const first = head.indexOf('\n');
  if (first < 0) return FM_NONE; // "---" alone (or a first line past the limit): Markdown
  if (!/^---[ \t]*$/.test(head.slice(0, first))) return FM_NONE;
  let pos = first + 1;
  let lines = 0;
  for (;;) {
    if (++lines > FM_MAX_LINES) return { state: 'limit', bodyStart: 0, diag: { from: 0, to: first, message: 'The metadata block is longer than ' + FM_MAX_LINES + ' lines, so it is shown as Markdown.' } };
    let e = head.indexOf('\n', pos);
    const last = e < 0;
    if (last) {
      if (head.length < text.length) return { state: 'limit', bodyStart: 0, diag: { from: 0, to: first, message: 'The metadata block is bigger than 64 KiB, so it is shown as Markdown.' } };
      e = head.length;
    }
    const line = head.slice(pos, e);
    if (/^(?:---|\.\.\.)[ \t]*$/.test(line)) {
      const inner = head.slice(first + 1, pos);
      const bodyStart = last ? e : e + 1;
      if (!qualifiesAsMetadata(inner)) return FM_NONE; // prose between two rules: Markdown
      return { state: 'recognized', start: 0, end: bodyStart, innerStart: first + 1, innerEnd: pos, closeStart: pos, bodyStart, inner };
    }
    if (last) return { state: 'unclosed', bodyStart: 0, diag: { from: 0, to: first, message: 'This --- line has no closing --- line, so the text is shown as Markdown.' } };
    pos = e + 1;
  }
}

/** A closed block is metadata if it is empty / comments only, or has a top-level "key:" line. */
function qualifiesAsMetadata(inner) {
  let content = false;
  let start = 0;
  while (start < inner.length) {
    let e = inner.indexOf('\n', start);
    if (e < 0) e = inner.length;
    const l = inner.slice(start, e);
    start = e + 1;
    if (/^[ \t]*(#.*)?$/.test(l)) continue;
    content = true;
    if (FM_KEY_RE.test(l)) return true;
  }
  return !content;
}

// A top-level mapping key in column 0: plain, or quoted, followed by ":" and a space or the line end.
const FM_KEY_RE = /^(?:"(?:[^"\\\n]|\\.){0,1024}"|'(?:[^'\n]|''){0,1024}'|[^\s#:\-?[\]{},&*!|>'"%@`][^\n]{0,1024}?|-[^\s\-][^\n]{0,1024}?)[ \t]*:(?=[ \t]|$)/;

/** The Markdown part of a text: after a recognized metadata block, else all of it. */
function markdownBody(text) {
  const fm = frontmatterOf(text);
  if (fm.state !== 'recognized') return { fm, body: text, offset: 0 };
  return { fm, body: text.slice(fm.bodyStart), offset: fm.bodyStart };
}

/* ---------- wiki links ---------- */

const WIKI_MAX = 512;
let wikiSeen = 0; // wiki links rendered since the last reset (renderPreview resets it)

/** [[target]] or [[target|label]] at the start of src, or null. Bounded to WIKI_MAX units. */
function scanWikiLink(src) {
  if (!src.startsWith('[[')) return null;
  const max = Math.min(src.length - 1, WIKI_MAX + 2);
  let i = 2;
  for (; i < max; i++) {
    const c = src.charCodeAt(i);
    if (c === 10 || c === 13 || c === 91) return null; // a new line or a nested [ : not a link
    if (c === 93) break; // ]
    if (c === 92) i++; // \x: an escaped character
  }
  if (i >= max || src.charCodeAt(i) !== 93 || src.charCodeAt(i + 1) !== 93) return null;
  const next = src.charCodeAt(i + 2);
  if (next === 40 || next === 91) return null; // [[x]](url) / [[x]][ref]: a Markdown link
  const inner = src.slice(2, i);
  // One unescaped | splits target and label; two is not a link.
  const pipes = [];
  for (let k = 0; k < inner.length; k++) {
    if (inner.charCodeAt(k) === 92) k++;
    else if (inner.charCodeAt(k) === 124) pipes.push(k);
  }
  if (pipes.length > 1) return null;
  const trim = (s) => s.replace(/^[ \t]+|[ \t]+$/g, '');
  const target = trim(pipes.length ? inner.slice(0, pipes[0]) : inner).replace(/\\\|/g, '|');
  const alias = pipes.length ? trim(inner.slice(pipes[0] + 1)).replace(/\\\|/g, '|') : null;
  if (!target || alias === '') return null;
  // [[Note#Heading]], [[#Heading]] and [[Note#^block]]: the note part ends at the first #.
  const hash = target.indexOf('#');
  const note = hash < 0 ? target : target.slice(0, hash);
  const frag = hash < 0 ? null : target.slice(hash + 1);
  if (frag !== null && (!frag.trim() || frag === '^')) return null;
  // Out of scope here: URIs, absolute, parent or backslash paths, and ^ outside a #^block. They
  // stay literal. (The Rust resolver checks every target again; this only keeps them inert.)
  if (/\^/.test(note) || /^[a-z][a-z0-9+.-]*:/i.test(note) || /^[\\/]/.test(note) || /(^|[\\/])\.\.([\\/]|$)/.test(note) || /\\/.test(target)) return null;
  return { raw: src.slice(0, i + 2), target, label: alias || target };
}

const wikiLinkExtensions = [
  {
    // ![[...]]: embeds are not supported; the text stays literal (and is not a wiki link).
    name: 'wikiEmbed',
    level: 'inline',
    start(src) {
      const i = src.indexOf('![[');
      return i < 0 ? undefined : i;
    },
    tokenizer(src) {
      if (!src.startsWith('![[')) return undefined;
      const w = scanWikiLink(src.slice(1));
      if (!w) return undefined;
      return { type: 'wikiEmbed', raw: '!' + w.raw, text: '!' + w.raw };
    },
    renderer(t) {
      return escapeHtmlText(t.text);
    },
  },
  {
    name: 'wikiLink',
    level: 'inline',
    start(src) {
      const i = src.indexOf('[[');
      return i < 0 ? undefined : i;
    },
    tokenizer(src) {
      if (this.lexer && this.lexer.state && this.lexer.state.inLink) return undefined; // inside a link label
      const w = scanWikiLink(src);
      if (!w) return undefined;
      return { type: 'wikiLink', raw: w.raw, target: w.target, label: w.label };
    },
    renderer(t) {
      wikiSeen++;
      // In the live preview the span carries a one-render token (wikilinks.js); anywhere else
      // (export, print, Outline labels) it stays an inert label.
      const tok = typeof wikiToken === 'function' ? wikiToken(t.target, t.raw) : '';
      return '<span class="wikilink"' + (tok ? ' data-wiki="' + escapeHtmlText(tok) + '"' : '') + ' title="' + escapeHtmlText('Wiki link: ' + t.target) + '">' + escapeHtmlText(t.label) + '</span>';
    },
  },
];

function escapeHtmlText(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
}

/* ---------- Outline ---------- */

const OUTLINE_MAX = 2000;
let headingLabelBox = null;

/** The plain text of a heading's inline Markdown, as the preview shows it. */
function headingLabel(t) {
  let html;
  try {
    html = marked_.parseInline(t.text || '');
  } catch (e) {
    return (t.text || '').trim();
  }
  if (!headingLabelBox) headingLabelBox = document.createElement('template'); // inert: nothing loads
  headingLabelBox.innerHTML = html;
  return headingLabelBox.content.textContent.replace(/\s+/g, ' ').trim();
}

/**
 * The headings of a Markdown text, in preview order: { level, text, offset, line } with the offset
 * and line in the whole text (after any metadata block). Headings in quotes and lists count too, as
 * the preview shows them as headings.
 */
function headingsOf(text) {
  const { body, offset } = markdownBody(text);
  let tokens;
  try {
    tokens = marked_.lexer(body);
  } catch (e) {
    return [];
  }
  const found = [];
  const visit = (toks, from, depth) => {
    let cur = from;
    for (const t of toks) {
      if (found.length >= OUTLINE_MAX) return;
      const raw = t.raw || '';
      let at = cur;
      if (raw && !body.startsWith(raw, cur)) {
        const k = body.indexOf(raw, cur);
        at = k >= 0 ? k : cur;
      }
      if (t.type === 'heading') found.push({ level: t.depth, text: headingLabel(t), at });
      else if (depth < 16 && t.type === 'blockquote' && t.tokens) visit(t.tokens, at, depth + 1);
      else if (depth < 16 && t.type === 'list' && t.items) visit(t.items, at, depth + 1);
      else if (depth < 16 && t.type === 'list_item' && t.tokens) visit(t.tokens, at, depth + 1);
      if (at !== cur || body.startsWith(raw, cur)) cur = at + raw.length;
    }
  };
  visit(tokens, 0, 0);
  // Line numbers in the whole text (one pass, the offsets only go forward).
  let line = 0;
  for (let i = text.indexOf('\n'); i !== -1 && i < offset; i = text.indexOf('\n', i + 1)) line++;
  let p = offset;
  return found.map((h) => {
    const abs = offset + h.at;
    if (abs > p) {
      for (let i = text.indexOf('\n', p); i !== -1 && i < abs; i = text.indexOf('\n', i + 1)) line++;
      p = abs;
    }
    return { level: h.level, text: h.text, offset: abs, line };
  });
}

/* ---------- Properties: a narrow, bounded reading of simple metadata ---------- */

const PROP_MAX_ROWS = 128;
const PROP_MAX_ITEMS = 128;
const PROP_MAX_SCALAR = 4096;
const PROP_MAX_TOTAL = 16384;
const PROP_DANGEROUS = new Set(['__proto__', 'constructor', 'prototype']);

/**
 * The rows of a recognized metadata block, or a reason it can't be shown. Supported: top-level
 * "key: value" with plain or quoted text, numbers, true/false, null, dates (all kept as written),
 * [flow, lists] and block lists ("- item"), and | or > text. Anything else (nested maps, anchors,
 * aliases, tags, directives, complex or duplicate keys) is reported, not guessed at.
 * Returns { ok: true, rows: [{ key, value?, items?, line }] } or { ok: false, line, message }.
 */
function propertiesOf(fm) {
  const lines = fm.inner.split('\n');
  if (lines.length && lines[lines.length - 1] === '') lines.pop();
  const rows = [];
  const keys = new Map();
  let total = 0;
  const fail = (i, message) => ({ ok: false, line: i, message });
  const clip = (s) => {
    const v = s.length > PROP_MAX_SCALAR ? s.slice(0, PROP_MAX_SCALAR) + '…' : s;
    total += v.length;
    return v;
  };
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    if (/^[ \t]*(#.*)?$/.test(l)) continue;
    if (/^[ \t]/.test(l)) return fail(i, 'An indented line that does not belong to a list.');
    if (l[0] === '%') return fail(i, 'YAML directives are not supported.');
    if (l[0] === '?') return fail(i, 'Complex keys are not supported.');
    const k = readKey(l);
    if (!k) return fail(i, 'This line is not a "key: value" pair.');
    if (k.key === '<<') return fail(i, 'Merge keys are not supported.');
    if (PROP_DANGEROUS.has(k.key)) return fail(i, 'The key "' + k.key + '" is not allowed.');
    if (keys.has(k.key)) return fail(i, 'The key "' + k.key + '" appears twice.');
    keys.set(k.key, true);
    if (rows.length >= PROP_MAX_ROWS) return fail(i, 'More than ' + PROP_MAX_ROWS + ' properties.');
    const rest = stripComment(l.slice(k.end)).trim();
    const row = { key: clip(k.key), line: i };
    if (rest === '') {
      // A block list may follow (indented or not, "- item" lines); else the value is empty.
      const items = [];
      let j = i + 1;
      for (; j < lines.length; j++) {
        const m = /^([ \t]*)-(?:[ \t]+(.*)|)$/.exec(lines[j]);
        if (m) {
          if (items.length >= PROP_MAX_ITEMS) return fail(j, 'More than ' + PROP_MAX_ITEMS + ' items in a list.');
          const v = readScalar(stripComment(m[2] || '').trim());
          if (!v.ok) return fail(j, v.message);
          items.push(clip(v.value));
          continue;
        }
        if (/^[ \t]*(#.*)?$/.test(lines[j])) continue;
        if (/^[ \t]/.test(lines[j])) return fail(j, 'Nested values are not supported.');
        break;
      }
      if (items.length) {
        row.items = items;
        i = j - 1;
      } else row.value = '';
    } else if (/^[|>][+-]?[1-9]?$/.test(rest)) {
      const fold = rest[0] === '>';
      const body = [];
      let j = i + 1;
      let indent = null;
      for (; j < lines.length; j++) {
        if (lines[j].trim() === '') {
          body.push('');
          continue;
        }
        const m = /^([ \t]+)/.exec(lines[j]);
        if (!m) break;
        if (indent === null) indent = m[1].length;
        body.push(lines[j].slice(Math.min(indent, m[1].length)));
      }
      while (body.length && body[body.length - 1] === '') body.pop();
      row.value = clip(fold ? body.join(' ') : body.join('\n'));
      i = j - 1;
    } else if (rest[0] === '[') {
      const v = readFlowList(rest);
      if (!v.ok) return fail(i, v.message);
      row.items = v.items.map(clip);
    } else {
      const v = readScalar(rest);
      if (!v.ok) return fail(i, v.message);
      row.value = clip(v.value);
    }
    if (total > PROP_MAX_TOTAL) return fail(i, 'The properties are too long to show.');
    rows.push(row);
  }
  return { ok: true, rows };
}

function readKey(l) {
  let m = /^"((?:[^"\\]|\\.){0,1024})"[ \t]*:(?=[ \t]|$)/.exec(l);
  if (m) {
    const v = unescapeDouble(m[1]);
    return v === null ? null : { key: v, end: m[0].length };
  }
  m = /^'((?:[^']|''){0,1024})'[ \t]*:(?=[ \t]|$)/.exec(l);
  if (m) return { key: m[1].replace(/''/g, "'"), end: m[0].length };
  m = /^([^\s#:\-?[\]{},&*!|>'"%@`](?:[^:#\n]|:(?![ \t]|$)|(?<![ \t])#){0,1024}?)[ \t]*:(?=[ \t]|$)/.exec(l);
  if (m) return { key: m[1], end: m[0].length };
  return null;
}

/** A value without its " # comment" (not inside quotes). */
function stripComment(s) {
  let q = null;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q) {
      if (c === '\\' && q === '"') i++;
      else if (c === q) q = null;
    } else if (c === '"' || c === "'") {
      if (i === 0 || /[\s,[]/.test(s[i - 1])) q = c;
    } else if (c === '#' && (i === 0 || /\s/.test(s[i - 1]))) return s.slice(0, i);
  }
  return s;
}

function unescapeDouble(s) {
  let bad = false;
  const out = s.replace(/\\(u[0-9a-fA-F]{4}|x[0-9a-fA-F]{2}|.)/g, (m, e) => {
    if (e[0] === 'u' && e.length === 5) return String.fromCharCode(parseInt(e.slice(1), 16));
    if (e[0] === 'x' && e.length === 3) return String.fromCharCode(parseInt(e.slice(1), 16));
    const map = { n: '\n', t: '\t', r: '\r', '"': '"', '\\': '\\', '/': '/', '0': '\0', ' ': ' ' };
    if (e in map) return map[e];
    bad = true;
    return m;
  });
  return bad ? null : out;
}

/** One scalar: quoted text (decoded), or plain text kept exactly as written. */
function readScalar(s) {
  if (s === '') return { ok: true, value: '' };
  const c = s[0];
  if (c === '"') {
    const m = /^"((?:[^"\\]|\\.)*)"$/.exec(s);
    const v = m && unescapeDouble(m[1]);
    return v === null || v === undefined ? { ok: false, message: 'A quoted value is not closed or has an unknown escape.' } : { ok: true, value: v };
  }
  if (c === "'") {
    const m = /^'((?:[^']|'')*)'$/.exec(s);
    return m ? { ok: true, value: m[1].replace(/''/g, "'") } : { ok: false, message: 'A quoted value is not closed.' };
  }
  if (c === '&' || c === '*') return { ok: false, message: 'YAML anchors and aliases are not supported.' };
  if (c === '!') return { ok: false, message: 'YAML tags are not supported.' };
  if (c === '{') return { ok: false, message: 'Nested values are not supported.' };
  if (c === '[') return { ok: false, message: 'Nested lists are not supported.' };
  if (c === '|' || c === '>' || c === '%' || c === '@' || c === '`') return { ok: false, message: 'This value is not supported.' };
  if (/:[ \t]/.test(s)) return { ok: false, message: 'Nested values are not supported.' };
  return { ok: true, value: s };
}

/** [a, "b, c", 'd'] -> items; nesting and anything unusual is reported. */
function readFlowList(s) {
  if (s[s.length - 1] !== ']') return { ok: false, message: 'A [list] is not closed on its line.' };
  const inner = s.slice(1, -1);
  const items = [];
  let cur = '';
  let q = null;
  for (let i = 0; i < inner.length; i++) {
    const c = inner[i];
    if (q) {
      cur += c;
      if (c === '\\' && q === '"' && i + 1 < inner.length) cur += inner[++i];
      else if (c === q) {
        if (q === "'" && inner[i + 1] === "'") cur += inner[++i];
        else q = null;
      }
      continue;
    }
    if (c === '"' || c === "'") {
      q = c;
      cur += c;
    } else if (c === ',') {
      items.push(cur.trim());
      cur = '';
      if (items.length > PROP_MAX_ITEMS) return { ok: false, message: 'More than ' + PROP_MAX_ITEMS + ' items in a list.' };
    } else if (c === '[' || c === '{') return { ok: false, message: 'Nested lists are not supported.' };
    else cur += c;
  }
  if (q) return { ok: false, message: 'A quoted value is not closed.' };
  if (cur.trim() !== '' || items.length) items.push(cur.trim());
  if (items.length > PROP_MAX_ITEMS) return { ok: false, message: 'More than ' + PROP_MAX_ITEMS + ' items in a list.' };
  const out = [];
  for (const it of items) {
    if (it === '') continue; // [a, ] trailing comma
    const v = readScalar(it);
    if (!v.ok) return v;
    out.push(v.value);
  }
  return { ok: true, items: out };
}

/** Why the Markdown preview of this document is read-only, or '' (editable). */
function previewGuardReason(doc, fm, wikiCount) {
  if (fm && fm.state === 'recognized') return 'metadata';
  if (/[\0-\x08\x0B\x0C\x0E-\x1F\x7F]/.test(doc.content)) return 'control';
  if (wikiCount) return 'wikilink';
  return '';
}

const PREVIEW_GUARD_TEXT = {
  metadata: 'This document starts with a metadata (Properties) block, so the preview is read-only: editing it here could change the metadata. Edit the text in the editor.',
  control: 'This document contains control characters (such as NUL) that the preview cannot show, so the preview is read-only: editing it here could lose them. Edit the text in the editor.',
  wikilink: 'This document contains [[wiki links]], so the preview is read-only: editing it here could change their syntax. Edit the text in the editor.',
  // No block map (preview-blocks.js): the preview cannot tell which source an edit belongs to.
  large: 'This document is over 1 MB, too big for the preview to keep track of where each part comes from in the source, so the preview is read-only: editing it here could change formatting you did not touch. Edit the text in the editor.',
  unmapped: 'The preview could not match the parts of this document to its source exactly, so the preview is read-only: editing it here could change formatting you did not touch. Edit the text in the editor.',
};

/* ---------- tags (v2.1.8: tagged notes open in Preview; tag chips search the Vault) ---------- */

/** A value that says something: not empty, not null / ~ (the Vault search never matches those either). */
function propMeaningful(v) {
  if (typeof v !== 'string') return false;
  const t = v.trim();
  return t !== '' && !/^(null|~)$/i.test(t);
}

/** True for the tags row (keys compare in lower case, as in the Vault property search). */
function isTagsKey(key) {
  return typeof key === 'string' && key.toLowerCase() === 'tags';
}

/**
 * The meaningful tags in a Markdown text's metadata block (scalar, [flow] or block list), read with
 * the same bounded reader as Properties. Malformed, unsupported, too big or no block: [].
 * Hashtags in the body never count.
 */
function tagValuesOf(text) {
  const fm = frontmatterOf(text);
  if (!fm || fm.state !== 'recognized') return [];
  const res = propertiesOf(fm);
  if (!res.ok) return [];
  const row = res.rows.find((r) => isTagsKey(r.key));
  if (!row) return [];
  const vals = row.items ? row.items : [row.value];
  return vals.filter(propMeaningful);
}

/** The Vault search for one tag: tags:value, quoted when the value needs it. '' when too long. */
const TAG_QUERY_MAX = 1000; // the search box takes 1024 UTF-16 units (vault/props.rs MAX_QUERY_UNITS)
function tagNeedsQuotes(v) {
  for (const ch of v) {
    const c = ch.codePointAt(0);
    if (c <= 32 || (c >= 127 && c <= 160) || ch === '"' || ch === ':' || ch === '\\' || /\s/.test(ch)) return true;
  }
  return false;
}
function tagSearchQuery(tag) {
  const v = String(tag).trim();
  if (!v) return '';
  // Unquoted only when nothing in it could be read as anything but the value: no space (Rust also
  // splits words on U+0085), quote, backslash, colon or control character. Otherwise quoted, with
  // backslash and quote escaped (the only escapes inside quotes besides the colon).
  const q = tagNeedsQuotes(v) ? 'tags:"' + v.replace(/[\\"]/g, (m) => '\\' + m) + '"' : 'tags:' + v;
  return q.length > TAG_QUERY_MAX ? '' : q;
}
