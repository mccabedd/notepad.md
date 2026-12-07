// Toolbar > Insert Hyperlink: a small dialog (link text + URL) that writes one Markdown inline
// link, [text](url), as ONE undoable edit. It can also change an existing inline link when the
// caret or selection is inside exactly one. Only http, https and mailto addresses are accepted
// (the same kinds the preview makes clickable); anything else changes nothing.

const HYPERLINK_URL_MAX = 2048;
const HYPERLINK_LABEL_MAX = 1000;
// Control characters, and invisible characters that can hide what an address really is.
const HYPERLINK_HIDDEN_RE = /[\u0000-\u001F\u007F-\u009F\u00AD\u061C\u180E\u200B-\u200F\u2028-\u202E\u2060-\u2069\uFEFF]/;
// One Markdown inline link (not an image): [label](destination "optional title").
// Destination: <...>, or text with balanced (one level) parentheses and no spaces.
const HYPERLINK_INLINE_RE = /(^|[^!\\])\[((?:\\.|[^[\]\\\n])*)\]\((<[^<>\n]*>|(?:\\.|[^\s()\\]|\((?:\\.|[^\s()\\])*\))*)((?:[ \t]+(?:"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'))?)[ \t]*\)/g;

/** Checks an address. Returns { url } (exactly as typed, trimmed; www. gets https://) or { error }. */
function checkHyperlinkUrl(raw) {
  if (typeof raw !== 'string') return { error: 'Type an address.' };
  if (HYPERLINK_HIDDEN_RE.test(raw)) return { error: 'The address contains control or hidden characters. Type it again.' };
  let url = raw.trim();
  if (!url) return { error: 'Type an address, e.g. https://www.google.com.' };
  if (url.length > HYPERLINK_URL_MAX) return { error: 'The address is too long (at most ' + HYPERLINK_URL_MAX + ' characters).' };
  if (/\s/.test(url)) return { error: 'An address can’t contain spaces. Use %20 for a space.' };
  if (/[<>"`]/.test(url)) return { error: 'An address can’t contain < > " or `.' };
  if (/^www\.[^./]+\./i.test(url)) url = 'https://' + url;
  const scheme = /^([A-Za-z][A-Za-z0-9+.-]*):/.exec(url);
  if (!scheme) return { error: 'Type a full address that starts with https://, http:// or mailto:.' };
  const s = scheme[1].toLowerCase();
  if (s === 'http' || s === 'https') {
    if (!/^https?:\/\/[^/?#\\]/i.test(url)) return { error: 'The address needs a site name after ' + s + '://.' };
    try {
      const u = new URL(url);
      if (!u.hostname) throw new Error('no host');
    } catch (e) {
      return { error: 'That is not a valid web address.' };
    }
    return { url };
  }
  if (s === 'mailto') {
    if (!/^mailto:[^@\s/\\]+@[^@\s/\\]+$/i.test(url.split('?')[0])) return { error: 'A mailto: address needs an email address, e.g. mailto:name@example.com.' };
    return { url };
  }
  return { error: 'Only https, http and mailto links can be inserted (not “' + scheme[1].slice(0, 20) + ':”).' };
}

/** Checks link text. Returns { label } or { error }. */
function checkHyperlinkLabel(raw) {
  const t = typeof raw === 'string' ? raw.trim() : '';
  if (!t) return { error: 'Type the link text.' };
  if (/[\r\n]/.test(t)) return { error: 'Link text must be on one line.' };
  if (HYPERLINK_HIDDEN_RE.test(t)) return { error: 'The link text contains control characters.' };
  if (t.length > HYPERLINK_LABEL_MAX) return { error: 'The link text is too long (at most ' + HYPERLINK_LABEL_MAX + ' characters).' };
  return { label: t };
}

/** Link text as Markdown: backslashes and square brackets escaped (other formatting kept). */
function escapeHyperlinkLabel(label) {
  return label.replace(/[\\[\]]/g, (c) => '\\' + c);
}

/** The reverse, for showing an existing link's text in the dialog. */
function unescapeHyperlinkLabel(src) {
  return src.replace(/\\([\\[\]])/g, '$1');
}

/** An address as a Markdown link destination: parentheses and backslashes escaped. */
function escapeHyperlinkUrl(url) {
  return url.replace(/[\\()]/g, (c) => '\\' + c);
}

function unescapeHyperlinkUrl(dest) {
  if (dest.startsWith('<') && dest.endsWith('>')) return dest.slice(1, -1);
  return dest.replace(/\\([!-/:-@[-`{-~])/g, '$1');
}

/** The Markdown for one link. title: the existing link's title part (kept as written), or ''. */
function hyperlinkMarkdown(label, url, title) {
  return '[' + escapeHyperlinkLabel(label) + '](' + escapeHyperlinkUrl(url) + (title || '') + ')';
}

/** The inline links on the lines from..to of text: [{ start, end, label, dest, title }]. */
function inlineLinksAround(text, from, to) {
  const lineStart = text.lastIndexOf('\n', Math.max(0, from - 1)) + 1;
  let lineEnd = text.indexOf('\n', to);
  if (lineEnd < 0) lineEnd = text.length;
  const chunk = text.slice(lineStart, lineEnd);
  const out = [];
  HYPERLINK_INLINE_RE.lastIndex = 0;
  let m;
  while ((m = HYPERLINK_INLINE_RE.exec(chunk))) {
    const start = lineStart + m.index + m[1].length;
    out.push({ start, end: lineStart + m.index + m[0].length, label: m[2], dest: m[3], title: m[4] });
    HYPERLINK_INLINE_RE.lastIndex = m.index + Math.max(1, m[0].length - 1); // links can sit side by side
  }
  return out;
}

/* ---------- checking a link in its context ----------
 * The pattern above only finds text shaped like a link. Whether it IS a link depends on where it is:
 * inside a code span, a fenced or indented code block, an HTML block or the front matter it is just
 * text. So before a source span is used (an existing link to change) or written (a new link), the
 * top-level Markdown block that holds it is rendered with the preview's own parser, once with the
 * link's destination swapped for a one-off probe address, and the result must have exactly one link
 * to the probe, the same other links and the same text. Anything else: nothing is written. */

const HYPERLINK_PROBE = 'https://np-link-probe.invalid/';

/** The top-level Markdown block of text holding [s, e): { start, end } | { gap: true } | { front: true } | null (cannot tell). */
function hyperlinkBlockAt(text, s, e) {
  const md = markdownBody(text);
  if (s < md.offset) return { front: true };
  const body = md.body;
  if (body.indexOf('\r') >= 0) return null;
  let tokens;
  try {
    tokens = marked_.lexer(body);
  } catch (err) {
    return null;
  }
  let c = 0;
  for (const t of tokens) {
    const raw = t.raw || '';
    if (!raw) continue;
    const i = body.indexOf(raw, c);
    if (i < 0) return null;
    c = i + raw.length;
    const bs = md.offset + i;
    const be = md.offset + c;
    const inside = s >= bs && e <= be && (s < be || !raw.endsWith('\n'));
    if (!inside) continue;
    if (t.type === 'space') return { gap: true };
    return { start: bs, end: be };
  }
  return { gap: true };
}

/** Markdown rendered by the preview's parser into a detached document (never shown, never run). */
function hyperlinkRender(src) {
  const html = marked_.parser(marked_.lexer(src));
  return { html, body: new DOMParser().parseFromString('<!doctype html><body>' + html, 'text/html').body };
}

/**
 * Would [labelSrc](dest + title) written over [s, e) of text be exactly one real inline link there,
 * leaving the block's other links and text as they are? Returns '' (yes) or why not.
 */
function hyperlinkProbe(text, s, e, labelSrc, title) {
  if (typeof marked_ === 'undefined') return 'The link could not be checked.';
  const blk = hyperlinkBlockAt(text, s, e);
  if (!blk) return 'The link could not be checked here. Use a new line, or edit the source by hand.';
  if (blk.front) return 'A link can’t go in the Properties (front matter) block.';
  const probe = HYPERLINK_PROBE + pbNonce();
  const linkSrc = '[' + labelSrc + '](' + probe + (title || '') + ')';
  const before = blk.gap ? '' : text.slice(blk.start, s);
  const after = blk.gap ? '' : text.slice(e, blk.end);
  let withLink, plain;
  try {
    withLink = hyperlinkRender(before + linkSrc + after);
    plain = hyperlinkRender(before + labelSrc + after);
  } catch (err) {
    return 'The link could not be checked.';
  }
  const hits = [...withLink.body.querySelectorAll('a')].filter((a) => a.getAttribute('href') === probe);
  const ok = hits.length === 1 && withLink.html.split(probe).length === 2 && withLink.body.querySelectorAll('a').length === plain.body.querySelectorAll('a').length + 1 && withLink.body.textContent === plain.body.textContent;
  return ok ? '' : 'A link can’t go here: this is code, HTML or other text where Markdown links don’t work. Nothing was changed.';
}

/**
 * What the dialog edits for a source selection [s, e) of text:
 * { kind: 'new', start, end, label } | { kind: 'edit', start, end, label, url, title } | { error }.
 * A link-shaped span counts as an existing link only when it is a real link in its context.
 */
function hyperlinkTargetInSource(text, s, e) {
  const links = inlineLinksAround(text, s, e);
  const inside = links.filter((l) => s >= l.start && e <= l.end && !(s === e && (s === l.start || s === l.end)));
  if (inside.length > 1) return { error: 'More than one link is here. Select the one to change.' };
  if (inside.length === 1) {
    const l = inside[0];
    const why = hyperlinkProbe(text, l.start, l.end, l.label, l.title);
    if (why) return { error: 'This looks like a link but isn’t one here (it is in code or HTML, or can’t be checked). Nothing was changed.' };
    return { kind: 'edit', start: l.start, end: l.end, label: unescapeHyperlinkLabel(l.label), rawLabel: l.label, url: unescapeHyperlinkUrl(l.dest), title: l.title };
  }
  if (s !== e && links.some((l) => l.start < e && l.end > s)) return { error: 'The selection has a link in it, or part of one. Select plain text, or put the caret inside one link.' };
  // Spaces at either end of the selection stay outside the link (the link text is trimmed, so they
  // would otherwise be lost from the source).
  while (s < e && /\s/.test(text[s])) s++;
  while (e > s && /\s/.test(text[e - 1])) e--;
  const sel = text.slice(s, e);
  if (/[\r\n]/.test(sel)) return { error: 'Select text on one line to make it a link.' };
  // Code, HTML or front matter here: a link would only be text. Checked with a stand-in label now,
  // and again with the real one before writing.
  const why = hyperlinkProbe(text, s, e, sel ? escapeHyperlinkLabel(sel) : 'link', '');
  if (why) return { error: why };
  return { kind: 'new', start: s, end: e, label: sel };
}

/** An address compared as the preview shows it (percent-encoding aside). */
function hyperlinkSameUrl(a, b) {
  const n = (u) => {
    try {
      return decodeURI(u);
    } catch (err) {
      return u;
    }
  };
  return n(a) === n(b);
}

/** Links in the Markdown body of text: { total, match } where match = links to url showing label. */
function hyperlinkLinkStats(text, url, label) {
  const r = hyperlinkRender(markdownBody(text).body);
  const all = [...r.body.querySelectorAll('a')];
  return { total: all.length, match: all.filter((a) => hyperlinkSameUrl(a.getAttribute('href') || '', url) && a.textContent === label).length };
}

/* ---------- the dialog ---------- */

let hyperlinkPending = null; // what the open dialog will change (captured when it opened)

function hyperlinkEl(id) {
  return document.getElementById(id);
}

/** Why Insert Hyperlink can't run for this document now ('' = it can). */
function hyperlinkBlocker(doc) {
  if (!doc) return 'No document is open.';
  if (!isMarkdownPreview(doc)) return 'Insert Hyperlink works in Markdown documents.';
  return '';
}

function syncHyperlinkButton() {
  const btn = document.querySelector('button[data-cmd="hyperlink"]');
  if (!btn) return;
  const why = hyperlinkBlocker(getActive());
  btn.disabled = !!why;
  btn.classList.toggle('tb-off', !!why);
  btn.title = why ? 'Insert Hyperlink (' + why.replace(/\.$/, '') + ')' : 'Insert Hyperlink';
}

/** What the preview selection covers: same shape as hyperlinkTargetInSource, plus range/anchor. */
function hyperlinkTargetInPreview() {
  const sel = window.getSelection();
  if (!sel || !sel.rangeCount || !preview.contains(sel.anchorNode)) return { kind: 'new', range: null, label: '' };
  const range = sel.getRangeAt(0).cloneRange();
  const anchorOf = (n) => (n && (n.nodeType === 1 ? n : n.parentElement) || null)?.closest('#preview a[href]') || null;
  const a1 = anchorOf(range.startContainer);
  const a2 = anchorOf(range.endContainer);
  if (a1 && a1 === a2) return { kind: 'edit', range, anchor: a1, label: a1.textContent, url: a1.getAttribute('href') || '' };
  if (a1 || a2 || range.cloneContents().querySelector('a')) return { error: 'The selection has a link in it, or part of one. Select plain text, or put the caret inside one link.' };
  // A double-click selects a word and the space after it: spaces at either end stay outside the link
  // (the link text is trimmed, so they would otherwise be lost). Whitespace the trim can't reach
  // (at an element edge) is caught by hyperlinkCheckPreviewWrite, which refuses the write.
  if (!range.collapsed) {
    const sc = range.startContainer;
    const ec = range.endContainer;
    if (ec.nodeType === 3) {
      let e = range.endOffset;
      const low = ec === sc ? range.startOffset : 0;
      while (e > low && /\s/.test(ec.data[e - 1])) e--;
      range.setEnd(ec, e);
    }
    if (sc.nodeType === 3) {
      let s = range.startOffset;
      const high = sc === range.endContainer ? range.endOffset : sc.data.length;
      while (s < high && /\s/.test(sc.data[s])) s++;
      range.setStart(sc, s);
    }
  }
  const text = range.toString();
  if (/[\r\n]/.test(text.trim())) return { error: 'Select text on one line to make it a link.' };
  return { kind: 'new', range, label: text };
}

/** Text compared across the preview and a fresh rendering: runs of white space count as one space. */
function hyperlinkNormText(s) {
  return String(s || '').replace(/\s+/g, ' ').trim();
}

/**
 * Where in the SOURCE a preview edit is allowed to land, worked out when the dialog opens from the
 * block map: { from, to, prefix } (the source range of the one block holding the selection, and the
 * text shown before the selection in that block) or { error }. With no selection in the preview the
 * link goes at the end: the last block onward, no position text.
 */
function hyperlinkPreviewSpan(doc, target) {
  if (!pb || pb.content !== doc.content) return { error: 'This preview can’t be edited here. Use Edit Source to add the link.' };
  const real = pb.blocks.filter((b) => !b.virtual);
  if (!target.range) {
    const last = real[real.length - 1];
    return { from: last ? last.start : markdownBody(doc.content).offset, to: Infinity, prefix: null };
  }
  const startNode = target.kind === 'edit' ? target.anchor : target.range.startContainer;
  const endNode = target.kind === 'edit' ? target.anchor : target.range.endContainer;
  const t1 = pbTopOf(startNode);
  const t2 = pbTopOf(endNode);
  const b = t1 && pb.blockOf.get(t1);
  if (!b || !real.includes(b) || b !== (t2 && pb.blockOf.get(t2)) || b.prot || !b.nodes.length) {
    return { error: 'Select text inside one paragraph, list item or heading to make it a link.' };
  }
  const r = document.createRange();
  r.setStartBefore(b.nodes[0]);
  if (target.kind === 'edit') r.setEndBefore(target.anchor);
  else r.setEnd(target.range.startContainer, target.range.startOffset);
  return { from: b.start, to: b.end, prefix: hyperlinkNormText(r.toString()) };
}

/**
 * Is `text` (the source the preview edit would write) exactly the intended change? Required:
 *  - every byte before p.span.from and after p.span.to is unchanged (other blocks, front matter,
 *    reference definitions, line endings);
 *  - the changed bytes lie inside exactly one inline link that is a real link in its context, shows
 *    `label` and goes to `url`;
 *  - what that link replaced is the selected text (a new link) or the one link being changed;
 *  - the text before the link in its block is the text shown before the selection (so it is the
 *    selected occurrence, not another one with the same words).
 * Returns true or false; never writes.
 */
function hyperlinkCheckPreviewWrite(p, text, label, url) {
  const old = p.content;
  if (typeof text !== 'string' || text === old || !p.span) return false;
  let a = 0;
  while (a < old.length && a < text.length && old.charCodeAt(a) === text.charCodeAt(a)) a++;
  let z = 0;
  while (z < old.length - a && z < text.length - a && old.charCodeAt(old.length - 1 - z) === text.charCodeAt(text.length - 1 - z)) z++;
  const oldEnd = old.length - z;
  const newEnd = text.length - z;
  const fm = markdownBody(old).offset;
  if (a < fm || markdownBody(text).offset !== fm) return false;
  if (a < p.span.from || oldEnd > p.span.to) return false;
  const cands = inlineLinksAround(text, a, newEnd).filter((l) => l.start <= a && l.end >= newEnd);
  if (cands.length !== 1) return false;
  const L = cands[0];
  if (hyperlinkProbe(text, L.start, L.end, L.label, L.title)) return false;
  const shown = hyperlinkRender(text.slice(L.start, L.end)).body.querySelectorAll('a');
  if (shown.length !== 1 || shown[0].textContent !== label || !hyperlinkSameUrl(shown[0].getAttribute('href') || '', url)) return false;
  const oS = L.start;
  const oE = old.length - (text.length - L.end);
  if (oE < oS) return false;
  const was = old.slice(oS, oE);
  if (p.kind === 'edit') {
    if (!inlineLinksAround(old, oS, oE).some((l) => l.start === oS && l.end === oE)) return false;
    const w = hyperlinkRender(was).body;
    const as = w.querySelectorAll('a');
    if (as.length !== 1 || as[0].textContent !== p.label || !hyperlinkSameUrl(as[0].getAttribute('href') || '', p.url) || hyperlinkNormText(w.textContent) !== hyperlinkNormText(as[0].textContent)) return false;
  } else if (was !== was.trim() || hyperlinkNormText(was ? hyperlinkRender(was).body.textContent : '') !== hyperlinkNormText(p.label)) return false; // a space taken into the link would be lost
  if (p.span.prefix !== null) {
    // The block as written, with this link pointed at a probe, rendered with the note's link definitions.
    const be = Number.isFinite(p.span.to) ? p.span.to + (text.length - old.length) : text.length;
    const probe = HYPERLINK_PROBE + pbNonce();
    const src = text.slice(p.span.from, L.start) + '[' + L.label + '](' + probe + (L.title || '') + ')' + text.slice(L.end, be);
    let body;
    try {
      const toks = marked_.lexer(src);
      toks.links = marked_.lexer(markdownBody(text).body).links;
      body = new DOMParser().parseFromString('<!doctype html><body>' + marked_.parser(toks), 'text/html').body;
    } catch (err) {
      return false;
    }
    const at = [...body.querySelectorAll('a')].filter((x) => x.getAttribute('href') === probe);
    if (at.length !== 1) return false;
    const r = body.ownerDocument.createRange();
    r.setStart(body, 0);
    r.setEndBefore(at[0]);
    if (hyperlinkNormText(r.toString()) !== p.span.prefix) return false;
  }
  return true;
}

/** Toolbar command: opens the dialog. Returns 'opened' or 'refused' (for tests). */
function openHyperlinkDialog() {
  const doc = getActive();
  const why = hyperlinkBlocker(doc);
  if (why) {
    showToast(why, 3000);
    return 'refused';
  }
  hideContextMenu();
  let target;
  if (previewTarget()) {
    // Only a preview with a block map writes edits back to the source (see preview-blocks.js).
    if (preview.dataset.cut || preview.dataset.guard || !pbActive(doc)) {
      showToast('This preview can’t be edited here. Use Edit Source to add the link.', 3500);
      return 'refused';
    }
    target = hyperlinkTargetInPreview();
    target.where = 'preview';
    if (!target.error) {
      const span = hyperlinkPreviewSpan(doc, target);
      if (span.error) target.error = span.error;
      else target.span = span;
    }
  } else {
    target = hyperlinkTargetInSource(editor.value, editor.selectionStart, editor.selectionEnd);
    target.where = 'editor';
  }
  if (target.error) {
    showToast(target.error, 3500);
    return 'refused';
  }
  hyperlinkPending = { docId: doc.id, content: doc.content, editorValue: editor.value, pbMap: target.where === 'preview' ? pb : null, ...target, hadSelection:target.kind === 'edit' || !!(target.label && target.label.length) };
  const dlg = hyperlinkEl('hyperlink-dlg');
  hyperlinkEl('hyperlink-title').textContent = target.kind === 'edit' ? 'Edit Hyperlink' : 'Insert Hyperlink';
  hyperlinkEl('hyperlink-go').textContent = target.kind === 'edit' ? 'Change' : 'Insert';
  const label = hyperlinkEl('hyperlink-text');
  const url = hyperlinkEl('hyperlink-url');
  label.value = target.label || '';
  url.value = target.kind === 'edit' ? target.url : '';
  hyperlinkEl('hyperlink-msg').textContent = '';
  label.removeAttribute('aria-invalid');
  url.removeAttribute('aria-invalid');
  dlg.classList.remove('hidden');
  // The address is what is usually missing: start there when there is text already.
  const first = label.value.trim() ? url : label;
  first.focus();
  first.select();
  return 'opened';
}

function closeHyperlinkDialog(refocus) {
  const dlg = hyperlinkEl('hyperlink-dlg');
  if (!dlg || dlg.classList.contains('hidden')) return;
  dlg.classList.add('hidden');
  const p = hyperlinkPending;
  hyperlinkPending = null;
  if (!refocus) return;
  if (p && p.where === 'preview') {
    preview.focus({ preventScroll: true }); // see applyHyperlinkInPreview
    if (p.range && p.range.startContainer.isConnected) {
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(p.range);
    }
  } else editor.focus();
}

/** The dialog's Insert/Change button. Returns 'inserted', 'changed', 'invalid' or 'failed' (for tests). */
function submitHyperlinkDialog() {
  const p = hyperlinkPending;
  if (!p) return 'failed';
  const msg = hyperlinkEl('hyperlink-msg');
  const labelEl = hyperlinkEl('hyperlink-text');
  const urlEl = hyperlinkEl('hyperlink-url');
  labelEl.removeAttribute('aria-invalid');
  urlEl.removeAttribute('aria-invalid');
  const l = checkHyperlinkLabel(labelEl.value);
  if (l.error) {
    msg.textContent = l.error;
    labelEl.setAttribute('aria-invalid', 'true');
    labelEl.focus();
    return 'invalid';
  }
  const u = checkHyperlinkUrl(urlEl.value);
  if (u.error) {
    msg.textContent = u.error;
    urlEl.setAttribute('aria-invalid', 'true');
    urlEl.focus();
    return 'invalid';
  }
  const doc = getActive();
  // Nothing may have changed since the dialog opened: same tab, same text.
  // In the preview, also the same rendered preview (its block map is what maps the edit to the source).
  const stale = !doc || doc.id !== p.docId || doc.content !== p.content || (p.where === 'editor' && editor.value !== p.editorValue) || (p.where === 'preview' && (pb !== p.pbMap || !pbActive(doc) || !!preview.dataset.cut || !!preview.dataset.guard));
  if (stale) {
    closeHyperlinkDialog(false);
    showToast('The document changed while the dialog was open: nothing was changed. Try again.', 3500);
    return 'failed';
  }
  // Changing a link to exactly what it was: nothing to write.
  if (p.kind === 'edit' && l.label === p.label.trim() && u.url === p.url) {
    closeHyperlinkDialog(true);
    return 'unchanged';
  }
  if (p.where === 'editor') {
    const why = hyperlinkProbe(doc.content, p.start, p.end, hyperlinkLabelSource(p, l.label), p.kind === 'edit' ? p.title : '');
    if (why) {
      msg.textContent = why;
      labelEl.setAttribute('aria-invalid', 'true');
      labelEl.focus();
      return 'invalid';
    }
  }
  const done = p.where === 'preview' ? applyHyperlinkInPreview(p, l.label, u.url) : applyHyperlinkInEditor(p, l.label, u.url);
  if (!done) {
    closeHyperlinkDialog(true);
    showToast('The link could not be written: nothing was changed.', 3000);
    return 'failed';
  }
  hyperlinkPending = null;
  hyperlinkEl('hyperlink-dlg').classList.add('hidden');
  return p.kind === 'edit' ? 'changed' : 'inserted';
}

/** The label as it will be written: an unchanged link text keeps its source exactly (formatting included). */
function hyperlinkLabelSource(p, label) {
  return p.kind === 'edit' && label === p.label.trim() ? p.rawLabel : escapeHyperlinkLabel(label);
}

function applyHyperlinkInEditor(p, label, url) {
  const md = '[' + hyperlinkLabelSource(p, label) + '](' + escapeHyperlinkUrl(url) + (p.kind === 'edit' ? p.title || '' : '') + ')';
  editor.focus();
  editor.setSelectionRange(p.start, p.end);
  // One typed-in edit on the editor's undo stack; no whole-text fallback (that would lose undo).
  if (!editorInsertText(md)) return false;
  if (getActive().content !== editor.value) syncFromEditor();
  // Confirm the source is exactly the old text with that one span replaced.
  const want = p.content.slice(0, p.start) + md + p.content.slice(p.end);
  if (getActive().content !== want) {
    hyperlinkRevert(p);
    return false;
  }
  const caret = p.start + md.length;
  editor.setSelectionRange(caret, caret);
  revealInEditor(caret);
  return true;
}

function applyHyperlinkInPreview(p, label, url) {
  const range = p.range ? p.range.cloneRange() : null;
  if (range && !range.startContainer.isConnected) return false;
  if (p.kind === 'edit') {
    if (!p.anchor.isConnected) return false;
    range.selectNode(p.anchor);
  }
  // preventScroll: focusing the preview from the dialog would otherwise put the caret at the top of
  // the document and scroll there before the selection is put back.
  preview.focus({ preventScroll: true });
  const sel = window.getSelection();
  sel.removeAllRanges();
  let where = range;
  if (!where) {
    // No caret in the preview: add at the end of the document's text.
    where = document.createRange();
    where.selectNodeContents(preview);
    where.collapse(false);
  }
  sel.addRange(where);
  const a = document.createElement('a');
  a.setAttribute('href', url);
  if (p.kind === 'edit' && p.anchor.getAttribute('title')) a.setAttribute('title', p.anchor.getAttribute('title'));
  a.textContent = label;
  // The preview only shows the change; the block writer turns it into source. That source is checked
  // BEFORE it reaches the editor (previewWriteGate, renderer.js syncFromPreview): anything but the
  // intended link at the intended place is never written, so a refused edit leaves the source, the
  // tab's dirty state and the undo history exactly as they were.
  // The link is put in with DOM calls, not execCommand('insertHTML'): the browser's insertHTML
  // restructures the block around the insertion in some places (a quote's paragraph was split in
  // two), which the check then rightly refused.
  let approved = null;
  previewWriteGate = (d, text) => {
    const ok = d.id === p.docId && approved === null && hyperlinkCheckPreviewWrite(p, text, label, url);
    if (ok) approved = text;
    return ok;
  };
  let ok = false;
  try {
    if (!editor.isCodeMirror) {
      // The plain (fallback) editor: Undo in the preview is the browser's own, so the change has to go
      // through its editing commands. createLink wraps the selected text in place (the block is left
      // as it is); insertHTML only when the text changes or there is none (as before).
      if (p.kind !== 'edit' && !where.collapsed && where.toString() === label) document.execCommand('createLink', false, url);
      else document.execCommand('insertHTML', false, a.outerHTML);
      if (approved === null) syncFromPreview();
      ok = true;
      if (sel.rangeCount) sel.collapseToEnd();
    } else {
      if (p.kind === 'edit') p.anchor.replaceWith(a);
      else {
        where.deleteContents();
        where.insertNode(a);
      }
      ok = a.isConnected;
      if (ok) {
        const after = document.createRange();
        after.setStartAfter(a);
        after.collapse(true);
        sel.removeAllRanges();
        sel.addRange(after);
        syncFromPreview();
      }
    }
  } catch (e) {
    console.error('hyperlink in preview', e);
    ok = false;
  } finally {
    previewWriteGate = null;
  }
  const doc = getActive();
  if (!ok || approved === null || !doc || doc.id !== p.docId || doc.content !== approved) {
    hyperlinkRevert(p);
    return false;
  }
  return true;
}

/** Puts the source (and the preview) back to what it was when the dialog opened. */
function hyperlinkRevert(p) {
  const doc = docs.find((d) => d.id === p.docId);
  if (!doc) return;
  if (doc.content !== p.content || editor.value !== p.content) {
    editor.value = p.content; // one minimal edit, so the editor's undo still works
    doc.content = p.content;
    markDirty(doc);
    updateLineNumbers();
    updateCharCount();
    scheduleOutline();
  }
  if (previewVisible()) {
    // Drops a link the preview shows but the source doesn't have; the view stays where it was.
    const top = preview.scrollTop;
    renderPreview(doc);
    preview.scrollTop = top;
  }
}

function wireHyperlinkDialog() {
  const dlg = hyperlinkEl('hyperlink-dlg');
  if (!dlg) return;
  hyperlinkEl('hyperlink-go').addEventListener('click', submitHyperlinkDialog);
  hyperlinkEl('hyperlink-cancel').addEventListener('click', () => closeHyperlinkDialog(true));
  dlg.addEventListener('mousedown', (e) => {
    if (e.target === dlg) closeHyperlinkDialog(true);
  });
  dlg.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      closeHyperlinkDialog(true);
    } else if (e.key === 'Enter' && e.target.tagName === 'INPUT') {
      e.preventDefault();
      e.stopPropagation();
      submitHyperlinkDialog();
    }
  });
}
