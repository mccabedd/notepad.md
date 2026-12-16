/* Source-aware editing of the Markdown preview ("block mode").
 *
 * v2.1.5 wrote a preview edit back by turning the WHOLE preview into Markdown, which rewrote
 * formatting nobody touched; so notes with metadata, control characters or [[wiki links]] had a
 * read-only preview. Here each top-level block of the preview knows the exact source range it was
 * rendered from (marked's own tokens), and an edit replaces only the edited part of that range:
 *
 *   R      the block's source text
 *   T_old  the block as Markdown when it was rendered (Turndown of a pristine copy)
 *   T_new  the block as Markdown now
 *
 * The edit is the part between the common prefix and suffix of T_old and T_new; a character diff of
 * R against T_old maps it into R (widened only over a stretch where Turndown's form differs from the
 * source, such as "_" for "*"). Everything outside that stretch keeps its bytes: front matter,
 * reference definitions, other blocks, line endings (the editor gets a minimal change).
 *
 * Protected blocks (in notes v2.1.5 made read-only: HTML, code, nested lists and quotes,
 * inline HTML; in every note: control characters) cannot be edited in the preview; double-click or
 * the context menu's "Edit in Source" goes to them in the editor. Wiki links are atoms that carry
 * their exact source text. Anything unexpected is refused (fail safe): an edit that cannot be
 * matched to the source exactly is not written, and a note without a block map (over PB_MAX_CHARS,
 * or not mappable) has a read-only preview with Edit Source. Nothing is ever written back by
 * converting the whole preview to Markdown. Tables (v2.4.2) are edited cell by cell, each cell a
 * splice of its own source span; a table that cannot be mapped that way is protected.
 * Loaded before renderer.js; only touches renderer globals inside functions. */

const PB_MAX_CHARS = 1024 * 1024; // bigger notes: read-only preview (the pristine copy doubles the DOM)
const PB_DIFF_MAX_D = 2000; // character-diff budget (edits) between a block's source and its Markdown
const PB_DIFF_MAX_LEN = 200000;
const PB_CONTROL = /[\0-\x08\x0B\x0C\x0E-\x1F\x7F]/;

let pb = null; // the block map of the preview now shown, or null (a Markdown preview is then read-only)
let pbStats = { renders: 0, splices: 0, refused: 0, noops: 0, lastMs: 0, lastReason: '' }; // for tests

/* ---------- rendering ---------- */

/** Splits the body into top-level tokens with exact source ranges, or null if it cannot. */
function pbPlan(doc, text, offset) {
  if (doc.content.length > PB_MAX_CHARS || text.indexOf('\r') >= 0) return null;
  if (doc.content.slice(offset, offset + text.length) !== text) return null;
  let tokens;
  try {
    tokens = marked_.lexer(text);
  } catch (e) {
    return null;
  }
  const items = [];
  let c = 0;
  for (const t of tokens) {
    const raw = t.raw || '';
    if (!raw) continue;
    const i = text.indexOf(raw, c);
    if (i < 0) return null;
    // Text the lexer keeps out of the tokens (reference definitions) is a gap: never written.
    c = i + raw.length;
    if (t.type === 'space') continue;
    items.push({ tok: t, start: offset + i, end: offset + c });
  }
  return { tokens, items, nonce: pbNonce() };
}

function pbNonce() {
  const a = new Uint8Array(8);
  crypto.getRandomValues(a);
  return [...a].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/** The HTML of the plan: each token's own HTML after a marker naming it. */
function pbHtml(plan) {
  let out = '';
  plan.items.forEach((it, i) => {
    const one = [it.tok];
    one.links = plan.tokens.links;
    out += '<wbr data-np-b="' + plan.nonce + ':' + i + '">' + marked_.parser(one);
  });
  return out;
}

/**
 * After the cleaned HTML is in the preview: finds the markers, maps the top-level nodes to blocks
 * and removes the markers. Returns the block list, or null (the markers are removed either way).
 */
function pbAttach(plan, root) {
  const markers = [...root.querySelectorAll('wbr[data-np-b]')];
  const top = [];
  for (const m of markers) {
    const v = m.getAttribute('data-np-b') || '';
    if (m.parentNode === root && v.startsWith(plan.nonce + ':')) top.push({ m, i: Number(v.slice(plan.nonce.length + 1)) });
  }
  // An empty body (a new tab, or only front matter) has no blocks: a map with none, so what is typed
  // becomes a new block where the body starts.
  if (!plan.items.length) {
    for (const m of markers) m.remove();
    return markers.length ? null : { blocks: [], blockOf: new WeakMap() };
  }
  let ok = top.length > 0 && top[0].i === 0 && top[0].m === firstSignificant(root);
  for (let k = 1; ok && k < top.length; k++) if (!(top[k].i > top[k - 1].i)) ok = false;
  const blocks = [];
  const blockOf = new WeakMap();
  if (ok) {
    for (let k = 0; k < top.length; k++) {
      const from = top[k].i;
      const to = k + 1 < top.length ? top[k + 1].i : plan.items.length;
      const its = plan.items.slice(from, to);
      const b = { start: its[0].start, end: its[its.length - 1].end, toks: its.map((x) => x.tok), merged: its.length > 1, prot: '', nodes: [], md: null, pristine: null };
      for (let n = top[k].m.nextSibling; n && n !== (top[k + 1] && top[k + 1].m); n = n.nextSibling) {
        b.nodes.push(n);
        blockOf.set(n, b);
      }
      blocks.push(b);
    }
  }
  for (const m of markers) m.remove();
  return ok ? { blocks, blockOf } : null;
}

function firstSignificant(root) {
  for (let n = root.firstChild; n; n = n.nextSibling) if (!(n.nodeType === 3 && !n.data.trim())) return n;
  return null;
}

/** Why a block is protected in the preview, or ''. Control characters: in every note. */
function pbProtectReason(b, content, strict) {
  if (PB_CONTROL.test(content.slice(b.start, b.end))) return 'it contains control characters';
  if (!strict) return '';
  if (b.merged) return 'it is HTML';
  const t = b.toks[0];
  if (t.type === 'html') return 'it is HTML';
  if (t.type === 'table') return 'it is a table';
  if (t.type === 'code') return 'it is a code block';
  if (t.type === 'list' && t.items.some((it) => (it.tokens || []).some((x) => ['list', 'code', 'blockquote', 'table', 'html'].includes(x.type)))) return 'it is a nested list';
  if (t.type === 'blockquote' && (t.tokens || []).some((x) => x.type !== 'paragraph' && x.type !== 'space')) return 'it is a nested quote';
  if (pbHasHtml(t)) return 'it contains HTML';
  return '';
}

function pbHasHtml(t) {
  if (!t || typeof t !== 'object') return false;
  if (t.type === 'html') return true;
  for (const k of ['tokens', 'items']) if (Array.isArray(t[k]) && t[k].some(pbHasHtml)) return true;
  return false;
}

/**
 * Called by renderPreview once the preview's post-processing is done. strict: the note is one that
 * v2.1.5 made read-only (the stricter protection set applies).
 */
function pbStart(doc, att, strict) {
  pbStop();
  if (!att) return null;
  const t0 = performance.now();
  for (const b of att.blocks) {
    b.prot = pbProtectReason(b, doc.content, strict);
    // v2.4.2 (01): a table whose every cell maps to its source span is edited cell by cell; one that
    // does not map is protected (never rewritten as converted Markdown). A note with the stricter
    // protection set (v2.1.5) keeps its tables protected, as before.
    if (!b.prot && b.toks[0] && b.toks[0].type === 'table' && !b.merged) {
      const m = pbTableMap(b, doc.content);
      if (m) {
        b.table = m.table;
        b.cells = m.cells;
        pbMarkCells(b);
      } else b.prot = 'its table cells could not be matched to the source';
    }
    if (b.prot) pbMarkProtected(b);
  }
  // Nodes the app added after rendering (the empty paragraph after a closing table or code block):
  // a place to type that has no source yet.
  pbAdoptOrphans(att, markdownBody(doc.content).offset);
  for (const b of att.blocks) b.pristine = b.nodes.map((n) => n.cloneNode(true));
  const observer = new MutationObserver((recs) => {
    if (pb && pb.observer === observer) pb.pending.push(...recs);
  });
  observer.observe(preview, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['href', 'src', 'data-md-src', 'alt', 'start', 'checked', 'align', 'data-np-raw'] });
  pb = { docId: doc.id, content: doc.content, strict, blocks: att.blocks, blockOf: att.blockOf, observer, pending: [], touched: new Set() };
  pbStats.renders++;
  pbStats.lastMs = performance.now() - t0;
  return pb;
}

function pbStop() {
  if (!pb) return null;
  pb.observer.disconnect();
  const old = pb;
  pb = null;
  return old;
}

/** Puts back the block map of a preview restored from the tab stash. */
function pbResume(old, doc) {
  pbStop();
  if (!old || old.docId !== doc.id || old.content !== doc.content) return;
  const observer = new MutationObserver((recs) => {
    if (pb && pb.observer === observer) pb.pending.push(...recs);
  });
  observer.observe(preview, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['href', 'src', 'data-md-src', 'alt', 'start', 'checked', 'align', 'data-np-raw'] });
  pb = { ...old, observer, pending: [], touched: new Set() };
}

function pbActive(doc) {
  return !!pb && !!doc && pb.docId === doc.id;
}

function pbMarkProtected(b) {
  for (const n of b.nodes) {
    if (n.nodeType !== 1) continue;
    n.setAttribute('contenteditable', 'false');
    n.classList.add('np-protected');
    n.title = 'Not editable in the preview because ' + b.prot + '. Double-click, or right-click > Edit in Source, to edit it in the source.';
  }
}

function pbIgnorable(n) {
  return (n.nodeType === 3 && !n.data.trim()) || (n.nodeType === 1 && (n.classList.contains('preview-props') || n.classList.contains('preview-inline-title') || n.classList.contains('preview-cut-note')));
}

/** Gives each top-level node without a block one: a new, empty ("virtual") block where it stands. */
function pbAdoptOrphans(att, bodyStart) {
  let prev = null;
  const fresh = [];
  for (let n = preview.firstChild; n; n = n.nextSibling) {
    if (pbIgnorable(n)) continue;
    const b = att.blockOf.get(n);
    if (b) {
      prev = b;
      continue;
    }
    if (prev && prev.virtual && fresh.includes(prev)) {
      prev.nodes.push(n);
      att.blockOf.set(n, prev);
      continue;
    }
    const at = prev ? prev.end : att.blocks.length ? att.blocks[0].start : bodyStart;
    const v = { start: at, end: at, toks: [], merged: false, prot: '', nodes: [n], md: '', pristine: null, virtual: true };
    att.blockOf.set(n, v);
    att.blocks.splice(prev ? att.blocks.indexOf(prev) + 1 : 0, 0, v);
    fresh.push(v);
    prev = v;
  }
}

/* ---------- writing an edit back ---------- */

/** The top-level node of the preview that holds n, or null. */
function pbTopOf(n) {
  while (n && n.parentNode && n.parentNode !== preview) n = n.parentNode;
  return n && n.parentNode === preview ? n : null;
}

/** For the checkbox handler: its change makes no DOM mutation. */
function pbTouch(n) {
  if (!pb) return;
  const t = pbTopOf(n);
  if (t) pb.touched.add(t);
}

/**
 * Markdown of a list of preview nodes. SVG and MathML have no Markdown form and the converter can't
 * walk into MathML, so each is handed over as a placeholder carrying its original HTML.
 */
function pbMarkdownOf(nodes) {
  const box = document.createElement('div');
  for (const n of nodes) box.appendChild(n.cloneNode(true));
  box.querySelectorAll('svg, math').forEach((el) => {
    if (!box.contains(el)) return;
    const w = document.createElement('wbr');
    w.setAttribute('data-np-raw', el.outerHTML);
    w.setAttribute('data-np-block', '');
    el.replaceWith(w);
  });
  return turndownService.turndown(box.innerHTML);
}

/**
 * Works out the new source text for the changes since the last call. Returns
 * { text } to write, { none: true } for no Markdown change, or { refused: reason }.
 */
function pbCompute(doc) {
  const recs = pb.pending.concat(pb.observer.takeRecords());
  pb.pending = [];
  const touched = pb.touched;
  pb.touched = new Set();
  if (doc.content !== pb.content) return { refused: 'the source changed since the preview was shown' };
  const dirty = new Set();
  for (const r of recs) {
    if (r.target === preview) {
      for (const n of r.removedNodes) {
        const b = pb.blockOf.get(n);
        if (b) dirty.add(b);
      }
      for (const n of r.addedNodes) touched.add(n);
    } else {
      const t = pbTopOf(r.target);
      if (t) touched.add(t);
    }
  }
  // Assign every top-level node now in the preview to a block, in order.
  const order = [];
  let prev = null;
  const pendingOrphans = [];
  for (let n = preview.firstChild; n; n = n.nextSibling) {
    if (pbIgnorable(n)) continue;
    let b = pb.blockOf.get(n);
    if (b && !pb.blocks.includes(b)) b = null;
    if (!b) {
      pendingOrphans.push(n);
      continue;
    }
    if (prev && pb.blocks.indexOf(b) < pb.blocks.indexOf(prev)) return { refused: 'blocks were moved' };
    // Orphans before this block belong to the block before them, or to this one when that one is
    // protected (or there is none). Both editable: the one before (Enter at the end of a paragraph).
    for (const o of pendingOrphans) order.push([o, prev && !prev.prot ? prev : b.prot ? null : b, prev]);
    pendingOrphans.length = 0;
    order.push([n, b]);
    prev = b;
  }
  for (const o of pendingOrphans) order.push([o, prev && !prev.prot ? prev : null, prev]);
  // Orphans that have no editable block to join get a new virtual block where they stand.
  for (const e of order) {
    if (e[1]) continue;
    const after = e[2];
    const at = after ? after.end : pb.blocks.length ? pb.blocks[0].start : markdownBody(doc.content).offset;
    const v = { start: at, end: at, toks: [], merged: false, prot: '', nodes: [], md: '', pristine: [], virtual: true };
    pb.blocks.splice(after ? pb.blocks.indexOf(after) + 1 : 0, 0, v);
    e[1] = v;
    // Neighbouring orphans share it.
    for (const f of order) if (!f[1] && f[2] === after) f[1] = v;
  }
  const blockAt = new Map(order.map((e) => [e[0], e[1]]));
  for (const n of touched) {
    const b = blockAt.get(n) || pb.blockOf.get(n);
    if (b && pb.blocks.includes(b)) dirty.add(b);
  }
  for (const e of order) if (!pb.blockOf.has(e[0]) || pb.blockOf.get(e[0]) !== e[1]) dirty.add(e[1]);
  if (!dirty.size) return { none: true };
  let lo = Infinity;
  let hi = -1;
  for (const b of dirty) {
    const i = pb.blocks.indexOf(b);
    if (i < 0) continue;
    lo = Math.min(lo, i);
    hi = Math.max(hi, i);
  }
  if (hi < 0) return { none: true };
  const range = pb.blocks.slice(lo, hi + 1);
  const nodes = order.filter((e) => range.includes(e[1])).map((e) => e[0]);
  // v2.4.2 (01): an edit inside a mapped table is a splice of one cell's source span. A structural
  // change (rows, columns, alignment, a deleted table) goes through the block path below.
  const cellTable = range.find((b) => b.cells);
  if (cellTable) {
    const r = range.length === 1 ? pbCellCompute(doc, cellTable, nodes) : null;
    if (r) return r;
    if (range.length > 1 && preview.contains(cellTable.table)) return { refused: 'the change spans a table and other text', at: cellTable.start };
  }
  // T_old: the range as Markdown when it was rendered (or last written).
  const parts = range.filter((b) => !b.virtual || b.md);
  const tOld = range.length === 1 ? pbBlockMd(range[0]) : parts.map(pbBlockMd).filter((s) => s !== '').join('\n\n');
  let tNew;
  try {
    tNew = pbMarkdownOf(nodes);
    // The browser writes a non-breaking space where an edit leaves two spaces or a space at the
    // edge of a text node (typing a space, deleting a wiki atom). The source never had it, so when
    // the block had none it is written as the plain space the user typed or left.
    if (tNew.includes(' ') && !tOld.includes(' ')) tNew = tNew.replace(/ /g, ' ');
  } catch (e) {
    return { refused: 'this part of the preview could not be turned back into Markdown' };
  }
  if (tNew === tOld) {
    // Nothing changed in Markdown terms (a copy button, colours...): the nodes now belong here.
    pbRebind(range, nodes, tNew, 0);
    return { none: true };
  }
  const prot = range.find((b) => b.prot);
  if (prot) return { refused: 'that part of the preview is protected (' + prot.prot + ')', at: prot.start };
  const start = range[0].start;
  const end = range[range.length - 1].end;
  const R = doc.content.slice(start, end);
  for (let k = 0; k + 1 < range.length; k++) {
    if (doc.content.slice(range[k].end, range[k + 1].start).trim()) return { refused: 'the change spans a link definition', at: range[k].end };
  }
  let mid;
  let a0;
  let b0;
  if (!tNew.trim()) {
    // The whole range was deleted: its source goes, with the blank lines after it.
    a0 = 0;
    b0 = R.length;
    mid = '';
  } else if (!R) {
    // New text where there was none (a new paragraph after a table): blank lines round it.
    const before = doc.content.slice(0, start);
    const after = doc.content.slice(start);
    const lead = !before || /\n\n$/.test(before) ? '' : /\n$/.test(before) ? '\n' : '\n\n';
    const trail = !after ? '\n' : /^\n\n/.test(after) ? '' : /^\n/.test(after) ? '\n' : '\n\n';
    a0 = 0;
    b0 = 0;
    mid = lead + tNew + trail;
  } else {
    const m = pbMapEdit(R, tOld, tNew, pbCaretAtBlockEnd());
    // No exact match: refused in every note (never rewritten as converted Markdown).
    if (!m) return { refused: 'the change could not be matched to the source exactly', at: start };
    ({ a0, b0, mid } = m);
  }
  const text = doc.content.slice(0, start + a0) + mid + doc.content.slice(start + b0);
  // The front matter is never changed by an edit in the preview (it is not in any block; this is a
  // second check that the new text does not change how it is read either).
  const fmOld = frontmatterOf(doc.content);
  const fmNew = frontmatterOf(text);
  if (fmOld.state !== fmNew.state || (fmOld.state === 'recognized' && doc.content.slice(0, fmOld.bodyStart) !== text.slice(0, fmNew.bodyStart))) {
    return { refused: 'the change would alter the Properties block', at: 0 };
  }
  const delta = text.length - doc.content.length;
  return { text, apply: () => pbAfterSplice(range, nodes, tNew, delta, start, end + delta, text, !R && !!tNew.trim(), mid) };
}

function pbBlockMd(b) {
  if (b.md === null) b.md = b.pristine && b.pristine.length ? pbMarkdownOf(b.pristine) : '';
  return b.md;
}

/** After a write: the range becomes one block with the new text and a new pristine copy. */
function pbAfterSplice(range, nodes, tNew, delta, start, end, text, inserted, mid) {
  const i = pb.blocks.indexOf(range[0]);
  let s = start;
  let e = end;
  if (inserted) {
    // Only the text itself (not the blank lines put round it) is the block.
    const lead = mid.length - mid.trimStart().length;
    s = start + lead;
    e = s + tNew.length;
  }
  const b = { start: s, end: e, toks: [], merged: false, prot: '', nodes, md: tNew, pristine: nodes.map((n) => n.cloneNode(true)), virtual: false };
  pb.blocks.splice(i, range.length, b);
  for (const n of nodes) pb.blockOf.set(n, b);
  for (let k = i + 1; k < pb.blocks.length; k++) {
    pb.blocks[k].start += delta;
    pb.blocks[k].end += delta;
  }
  pb.content = text;
  pbStats.splices++;
}

function pbRebind(range, nodes, md, delta) {
  if (range.length === 1) {
    const b = range[0];
    b.nodes = nodes;
    for (const n of nodes) pb.blockOf.set(n, b);
    if (!b.virtual) b.pristine = nodes.map((n) => n.cloneNode(true));
    b.md = md;
  }
  pbStats.noops++;
}

/**
 * Maps the edit between tOld and tNew into R. Returns { a0, b0, mid } (replace R[a0:b0] by mid),
 * or null when R and tOld are too different to match within the budget.
 */
function pbMapEdit(R, tOld, tNew, atEnd = false) {
  let p = 0;
  const mn = Math.min(tOld.length, tNew.length);
  while (p < mn && tOld.charCodeAt(p) === tNew.charCodeAt(p)) p++;
  let s = 0;
  while (s < mn - p && tOld.charCodeAt(tOld.length - 1 - s) === tNew.charCodeAt(tNew.length - 1 - s)) s++;
  let a = p;
  let b = tOld.length - s;
  if (R.length + tOld.length > PB_DIFF_MAX_LEN) return null;
  const ops = pbDiff(R, tOld, PB_DIFF_MAX_D);
  if (!ops) return null;
  let ra;
  let rb;
  if (a === b) {
    const eq = ops.find((o) => o.eq && o.t0 <= a && a <= o.t1);
    if (eq) ra = rb = eq.r0 + (a - eq.t0);
    else {
      const ne = ops.find((o) => !o.eq && o.t0 < a && a < o.t1);
      if (!ne) return null;
      a = ne.t0;
      b = ne.t1;
      ra = ne.r0;
      rb = ne.r1;
    }
  } else {
    const ea = ops.find((o) => o.eq && o.t0 <= a && a < o.t1);
    if (ea) ra = ea.r0 + (a - ea.t0);
    else {
      const na = ops.find((o) => !o.eq && o.t0 <= a && a < o.t1);
      if (!na) return null;
      a = na.t0;
      ra = na.r0;
    }
    const eb = ops.find((o) => o.eq && o.t0 < b && b <= o.t1);
    if (eb) rb = eb.r0 + (b - eb.t0);
    else {
      const nb = ops.find((o) => !o.eq && o.t0 < b && b <= o.t1);
      if (!nb) return null;
      b = nb.t1;
      rb = nb.r1;
    }
  }
  if (rb < ra) return null;
  let mid = tNew.slice(a, tNew.length - (tOld.length - b));
  if (ra === rb) {
    ra = rb = pbInsertAt(R, ra, mid, atEnd);
    mid = pbTrimAgainstCollapsed(R, ra, tOld, a, b, mid);
  }
  return { a0: ra, b0: rb, mid };
}

/**
 * Where a pure insertion at R[at] goes when it touches whitespace the preview does not show.
 * A paragraph's trailing spaces or tabs are dropped when it is rendered, so the caret at the end of
 * its visible text stands for the end of the source line: the text goes after that whitespace and
 * before the line break ("See |" + URL gives "See URL", which stays a link; Enter there gives
 * "See \n\nNew", the line keeping its own whitespace). The same holds at the end of a list item,
 * heading or cell. Text that itself starts with a space or tab stays before it (no doubled space).
 * Whitespace inside a line, or before a soft line break with more text after the caret: unchanged.
 */
function pbInsertAt(R, at, mid, atEnd) {
  if (!mid || /^[ \t]/.test(mid)) return at;
  const tail = R.slice(at);
  // Only whitespace that ends a source line (the preview drops it; inside a line it shows).
  const ws = /^[ \t]+(?=\r?\n|\r|$)/.exec(tail);
  if (!ws) return at;
  // At the end of the visible text of its paragraph, list item, heading or cell (atEnd, read from
  // the caret), or with nothing but whitespace after it in the range.
  if (!atEnd && /\S/.test(tail)) return at;
  return at + ws[0].length;
}

/**
 * Typing next to whitespace the preview collapses ("one  two" shows one space) makes the browser
 * write that run out visibly ("oneX&nbsp; two"), so the insertion arrives with a space the user did
 * not type. Where the source has more whitespace at that spot than the rendered text (proof the
 * run is collapsed, so it is not code), spaces at the edge of the insertion that touch the source's
 * own whitespace are dropped: the rendered result is the same and the source keeps its spacing.
 */
function pbTrimAgainstCollapsed(R, ra, tOld, a, b, mid) {
  if (!mid.trim()) return mid;
  const rBefore = /[ \t]*$/.exec(R.slice(0, ra))[0].length;
  const rAfter = /^[ \t]*/.exec(R.slice(ra))[0].length;
  const tBefore = /[ \t]*$/.exec(tOld.slice(0, a))[0].length;
  const tAfter = /^[ \t]*/.exec(tOld.slice(b))[0].length;
  if (rBefore + rAfter <= tBefore + tAfter) return mid;
  if (rAfter) mid = mid.replace(/[ \t]+$/, '');
  if (rBefore) mid = mid.replace(/^[ \t]+/, '');
  return mid;
}

/** True when the caret is collapsed and no visible text follows it in its paragraph, item, heading or cell. */
function pbCaretAtBlockEnd() {
  const sel = getSelection();
  if (!sel || !sel.rangeCount || !sel.isCollapsed) return false;
  const r = sel.getRangeAt(0);
  const el = r.endContainer.nodeType === 1 ? r.endContainer : r.endContainer.parentElement;
  const blk = el && el.closest('p,li,h1,h2,h3,h4,h5,h6,td,th');
  if (!blk || !preview.contains(blk)) return false;
  const after = document.createRange();
  after.setStart(r.endContainer, r.endOffset);
  after.setEnd(blk, blk.childNodes.length);
  return !after.toString().trim();
}

/**
 * Character diff of r against t (Myers, O((N+M)D)), common prefix and suffix trimmed first.
 * Returns ops { eq, r0, r1, t0, t1 } in order (neighbouring changes merged), or null over budget.
 */
function pbDiff(r, t, maxD) {
  let p = 0;
  const mn = Math.min(r.length, t.length);
  while (p < mn && r.charCodeAt(p) === t.charCodeAt(p)) p++;
  let s = 0;
  while (s < mn - p && r.charCodeAt(r.length - 1 - s) === t.charCodeAt(t.length - 1 - s)) s++;
  const A = r.slice(p, r.length - s);
  const B = t.slice(p, t.length - s);
  const segs = pbMyers(A, B, maxD);
  if (!segs) return null;
  const ops = [];
  const push = (eq, r0, r1, t0, t1) => {
    if (r0 === r1 && t0 === t1) return;
    const last = ops[ops.length - 1];
    if (last && last.eq === eq) {
      last.r1 = r1;
      last.t1 = t1;
    } else ops.push({ eq, r0, r1, t0, t1 });
  };
  push(true, 0, p, 0, p);
  for (const g of segs) push(g.eq, g.a0 + p, g.a1 + p, g.b0 + p, g.b1 + p);
  push(true, r.length - s, r.length, t.length - s, t.length);
  return ops;
}

function pbMyers(A, B, maxD) {
  const N = A.length;
  const M = B.length;
  if (N + M === 0) return [];
  const lim = Math.min(N + M, maxD);
  const off = lim + 1;
  const V = new Int32Array(2 * lim + 3);
  const trace = [];
  for (let d = 0; d <= lim; d++) {
    trace.push(V.slice(off - d - 1, off + d + 2));
    for (let k = -d; k <= d; k += 2) {
      let x = k === -d || (k !== d && V[off + k - 1] < V[off + k + 1]) ? V[off + k + 1] : V[off + k - 1] + 1;
      let y = x - k;
      while (x < N && y < M && A.charCodeAt(x) === B.charCodeAt(y)) {
        x++;
        y++;
      }
      V[off + k] = x;
      if (x >= N && y >= M) return pbBacktrack(trace, N, M, d);
    }
  }
  return null;
}

function pbBacktrack(trace, N, M, D) {
  const segs = [];
  let x = N;
  let y = M;
  for (let d = D; d > 0; d--) {
    const Vp = trace[d];
    const get = (k) => Vp[k + d + 1];
    const k = x - y;
    const pk = k === -d || (k !== d && get(k - 1) < get(k + 1)) ? k + 1 : k - 1;
    const px = get(pk);
    const py = px - pk;
    const sx = pk === k + 1 ? px : px + 1;
    const sy = sx - k;
    if (x > sx) segs.push({ eq: true, a0: sx, a1: x, b0: sy, b1: y });
    segs.push({ eq: false, a0: px, a1: sx, b0: py, b1: sy });
    x = px;
    y = py;
  }
  if (x > 0) segs.push({ eq: true, a0: 0, a1: x, b0: 0, b1: y });
  return segs.reverse();
}

/**
 * The new source text for the preview's changes, for syncFromPreview: a string, '' meaning
 * "nothing to write", or null when the change was refused (the preview is rebuilt from the source).
 */
function pbSync(doc) {
  const t0 = performance.now();
  let r;
  try {
    r = pbCompute(doc);
  } catch (e) {
    console.error('preview block write-back', e);
    r = { refused: 'this change could not be written back exactly' };
  }
  pbStats.lastMs = performance.now() - t0;
  if (r.none) return '';
  if (r.refused) {
    pbStats.refused++;
    pbStats.lastReason = r.refused;
    flashFindStatus('Not changed: ' + r.refused + '. The preview shows the source again; use Edit in Source for this part.', 6000);
    const caret = pbCaret();
    renderPreview(doc);
    pbPutCaret(caret);
    return null;
  }
  r.apply();
  return r.text;
}

/* ---------- v2.4.2 (01): table cells edited in place ----------
 * Each header and body cell of a table is mapped to the exact source span of its text (between its
 * pipes, without the padding). The table itself is not editable and each cell is its own editing
 * host, so the browser cannot merge cells or touch the pipes, separator row or padding. An edit is
 * mapped into that one span (pbMapEdit, as for a block), a new pipe is escaped, and the table is
 * parsed again before anything is written: the same shape and every other cell unchanged, or it is
 * refused and the preview shows the source again. */

const PB_MAX_CELLS = 4000;

/** The cell spans of one source row (offsets in the line), as marked splits it, or []. */
function pbRowCells(line) {
  const pipes = [];
  let bs = 0;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (ch === '|' && bs % 2 === 0) pipes.push(i);
    bs = ch === '\\' ? bs + 1 : 0;
  }
  const bounds = [-1, ...pipes, line.length];
  const segs = [];
  for (let k = 0; k + 1 < bounds.length; k++) segs.push([bounds[k] + 1, bounds[k + 1]]);
  if (segs.length && !line.slice(segs[0][0], segs[0][1]).trim()) segs.shift();
  if (segs.length && !line.slice(segs[segs.length - 1][0], segs[segs.length - 1][1]).trim()) segs.pop();
  return segs;
}

/** Maps every rendered cell of a table block to its source span, or null (the table stays protected). */
function pbTableMap(b, content) {
  const tok = b.toks[0];
  if (b.merged || !tok || tok.type !== 'table' || pbHasHtml(tok) || !Array.isArray(tok.header)) return null;
  const els = b.nodes.filter((n) => n.nodeType === 1);
  if (els.length !== 1 || els[0].tagName !== 'TABLE' || b.nodes.some((n) => n.nodeType === 3 && n.data.trim())) return null;
  const table = els[0];
  const raw = content.slice(b.start, b.end);
  const lines = [];
  for (let i = 0; i <= raw.length; ) {
    let j = raw.indexOf('\n', i);
    if (j < 0) j = raw.length;
    if (raw.slice(i, j).trim()) lines.push([i, j]);
    i = j + 1;
  }
  const want = [tok.header, ...tok.rows];
  const n = tok.header.length;
  const rows = [...table.rows];
  if (lines.length !== want.length + 1 || rows.length !== want.length || want.length * n > PB_MAX_CELLS) return null;
  const cells = [];
  for (let r = 0; r < want.length; r++) {
    const [ls, le] = lines[r === 0 ? 0 : r + 1];
    const line = raw.slice(ls, le);
    const segs = pbRowCells(line);
    const tds = [...rows[r].cells];
    if (segs.length !== n || want[r].length !== n || tds.length !== n) return null;
    for (let c = 0; c < n; c++) {
      const [a, z] = segs[c];
      let s = a;
      let e = z;
      while (s < e && /\s/.test(line[s])) s++;
      while (e > s && /\s/.test(line[e - 1])) e--;
      if (s === e) s = e = Math.min(a + 1, z);
      if (line.slice(s, e).replace(/\\\|/g, '|') !== want[r][c].text) return null;
      cells.push({ el: tds[c], s: b.start + ls + s, e: b.start + ls + e, md: null, align: tds[c].getAttribute('align') || '' });
    }
  }
  return { table, cells };
}

// The cells stay part of the preview's one editing area (not editing hosts of their own), so a
// selection can still run across cells and out of the table; a change to more than one cell is
// refused by pbCellCompute.
function pbMarkCells(b) {
  b.table.classList.add('np-cells');
  for (const c of b.cells) {
    c.el.classList.add('np-cell');
    c.md = pbMarkdownOf([...c.el.childNodes]);
  }
}

/** The mapped cell holding node n, or null. */
function pbCellOf(n) {
  const el = n && (n.nodeType === 1 ? n : n.parentElement);
  const cell = el && el.closest ? el.closest('td.np-cell, th.np-cell') : null;
  return cell && preview.contains(cell) && pb ? cell : null;
}

/** Escapes each pipe that would end the cell (one not already escaped). */
function pbEscapePipes(s) {
  let out = '';
  let bs = 0;
  for (const ch of s) {
    if (ch === '|' && bs % 2 === 0) out += '\\';
    out += ch;
    bs = ch === '\\' ? bs + 1 : 0;
  }
  return out;
}

/** The new table source parses as the same table with only cell ci changed: its token, or null. */
function pbSameTable(src, b, ci) {
  let toks;
  try {
    toks = marked_.lexer(src).filter((t) => t.type !== 'space');
  } catch (e) {
    return null;
  }
  const old = b.toks[0];
  const t = toks[0];
  if (toks.length !== 1 || t.type !== 'table' || t.header.length !== old.header.length || t.rows.length !== old.rows.length) return null;
  if (JSON.stringify(t.align) !== JSON.stringify(old.align)) return null;
  const a = [old.header, ...old.rows].flat();
  const z = [t.header, ...t.rows].flat();
  if (a.length !== z.length) return null;
  for (let k = 0; k < a.length; k++) if (k !== ci && a[k].text !== z[k].text) return null;
  return t;
}

/**
 * An edit in a mapped table: { text, apply } for one cell, { none }, { refused }, or null when the
 * table's structure changed (the block path handles that).
 */
function pbCellCompute(doc, b, nodes) {
  const els = nodes.filter((n) => n.nodeType === 1);
  if (els.length !== 1 || els[0] !== b.table || nodes.some((n) => n.nodeType === 3 && n.data.trim())) return null;
  const now = [...b.table.rows].flatMap((r) => [...r.cells]);
  if (now.length !== b.cells.length || now.some((el, i) => el !== b.cells[i].el || (el.getAttribute('align') || '') !== b.cells[i].align)) return null;
  const changed = [];
  for (const c of b.cells) {
    let md = pbMarkdownOf([...c.el.childNodes]);
    if (md.includes(' ') && !c.md.includes(' ')) md = md.replace(/ /g, ' ');
    if (md !== c.md) changed.push([c, md]);
  }
  if (!changed.length) return { none: true };
  if (changed.length > 1) return { refused: 'more than one table cell changed at once', at: b.start };
  const [c, tNew] = changed[0];
  if (/[\r\n]/.test(tNew)) return { refused: 'a table cell holds a single line', at: c.s };
  const R = doc.content.slice(c.s, c.e);
  const m = R ? pbMapEdit(R, c.md, tNew) : { a0: 0, b0: 0, mid: tNew };
  if (!m) return { refused: 'the change could not be matched to the source exactly', at: c.s };
  const cellNew = pbEscapePipes(R.slice(0, m.a0) + m.mid + R.slice(m.b0));
  if (/[\r\n]/.test(cellNew)) return { refused: 'a table cell holds a single line', at: c.s };
  const text = doc.content.slice(0, c.s) + cellNew + doc.content.slice(c.e);
  const delta = cellNew.length - R.length;
  const tok = pbSameTable(text.slice(b.start, b.end + delta), b, b.cells.indexOf(c));
  if (!tok) return { refused: 'the change would alter the table structure', at: c.s };
  return { text, apply: () => pbAfterCell(b, c, tNew, delta, text, tok) };
}

function pbAfterCell(b, c, md, delta, text, tok) {
  const i = b.cells.indexOf(c);
  c.e += delta;
  c.md = md;
  for (let k = i + 1; k < b.cells.length; k++) {
    b.cells[k].s += delta;
    b.cells[k].e += delta;
  }
  b.end += delta;
  b.toks = [tok];
  b.md = null;
  b.pristine = b.nodes.map((n) => n.cloneNode(true));
  const j = pb.blocks.indexOf(b);
  for (let k = j + 1; k < pb.blocks.length; k++) {
    pb.blocks[k].start += delta;
    pb.blocks[k].end += delta;
  }
  pb.content = text;
  pbStats.splices++;
  pbStats.cells = (pbStats.cells || 0) + 1;
}

/* ---------- undo, caret, protected blocks ---------- */

/** Where the caret is: { block index, text offset in it }, or null. */
function pbCaret() {
  if (!pb) return null;
  const sel = window.getSelection();
  if (!sel || !sel.rangeCount || !preview.contains(sel.anchorNode)) return null;
  const top = pbTopOf(sel.anchorNode);
  const b = top && pb.blockOf.get(top);
  const i = b ? pb.blocks.filter((x) => !x.virtual).indexOf(b) : -1;
  if (i < 0) return null;
  const r = document.createRange();
  r.setStartBefore(b.nodes[0]);
  try {
    r.setEnd(sel.anchorNode, sel.anchorOffset);
  } catch (e) {
    return { i, off: 0 };
  }
  return { i, off: r.toString().length };
}

function pbPutCaret(c) {
  if (!c || !pb) return;
  const b = pb.blocks.filter((x) => !x.virtual)[c.i];
  if (!b || !b.nodes.length) return;
  let left = c.off;
  for (const top of b.nodes) {
    const w = document.createTreeWalker(top, NodeFilter.SHOW_TEXT);
    for (let n = top.nodeType === 3 ? top : w.nextNode(); n; n = top.nodeType === 3 ? null : w.nextNode()) {
      if (left <= n.data.length) {
        const s = window.getSelection();
        const r = document.createRange();
        r.setStart(n, left);
        r.collapse(true);
        s.removeAllRanges();
        s.addRange(r);
        return;
      }
      left -= n.data.length;
    }
  }
}

/**
 * Undo/redo while the preview has the focus: the editor's history (exact source bytes), then the
 * preview is rebuilt from the source with the caret back in the same block. Returns false when
 * block mode is off (the browser's own undo is used, as before).
 */
function pbUndo(redo) {
  const doc = getActive();
  if (!pbActive(doc) || !editor.isCodeMirror) return false;
  const caret = pbCaret();
  pbCompute(doc); // drop pending records: the undo replaces this preview anyway
  const before = doc.content;
  const ok = redo ? editor.redo() : editor.undo();
  if (getActive() === doc && doc.content === before && editor.value !== before) syncFromEditor();
  if (getActive() === doc && pbActive(doc) && pb.content === doc.content) {
    /* no change: nothing to undo */
  } else if (getActive() === doc) renderPreview(doc);
  preview.focus({ preventScroll: true });
  pbPutCaret(caret);
  return ok !== false;
}

/** The source offset of the block holding node n (for Edit in Source), or null. */
function pbSourceAt(n) {
  if (!pb) return null;
  const top = pbTopOf(n);
  const b = top && pb.blockOf.get(top);
  return b ? b.start : null;
}

function pbWire() {
  // Ctrl+Z / Ctrl+Y / Ctrl+Shift+Z: the browser sends its historyUndo/historyRedo beforeinput only
  // while ITS OWN undo/redo stack has something (and its redo stack stays empty, because each undo
  // below is cancelled), so Ctrl+Y never arrived and a command that edits the preview without the
  // browser's editing commands (Insert Hyperlink) had no Ctrl+Z either. The keys go straight to the
  // editor's history instead; in block mode the browser's own undo of the preview never runs.
  preview.addEventListener('keydown', (e) => {
    if (!e.ctrlKey || e.altKey || e.metaKey || e.isComposing) return;
    const k = e.key.toLowerCase();
    const redo = (k === 'y' && !e.shiftKey) || (k === 'z' && e.shiftKey);
    if (!redo && !(k === 'z' && !e.shiftKey)) return;
    if (!pbActive(getActive()) || !editor.isCodeMirror) return; // the browser's own undo, as before
    if (!preview.contains(e.target) || (e.target.closest && e.target.closest('input, textarea'))) return;
    e.preventDefault();
    pbUndo(redo);
  });
  preview.addEventListener('beforeinput', (e) => {
    if (e.inputType !== 'historyUndo' && e.inputType !== 'historyRedo') return;
    if (pbUndo(e.inputType === 'historyRedo')) e.preventDefault();
  });
  // A task box: its ticked state is a property, which the HTML handed to the Markdown converter does
  // not carry; mirrored into the attribute here (before the click handler writes back), which also
  // tells the block map which block changed.
  preview.addEventListener(
    'click',
    (e) => {
      const cb = e.target;
      if (!cb || !cb.matches || !cb.matches('input[type="checkbox"]') || !preview.contains(cb)) return;
      cb.toggleAttribute('checked', cb.checked);
      pbTouch(cb);
    },
    true
  );
  // v2.4.2 (01): a mapped table cell takes one line of plain text. Paste goes in as text (several
  // lines are refused); drag and drop, and line breaks, never reach the cell.
  preview.addEventListener(
    'paste',
    (e) => {
      if (!pbCellOf(e.target) || !e.clipboardData) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      const t = (e.clipboardData.getData('text/plain') || '').replace(/\r?\n$/, '');
      if (/[\r\n]/.test(t)) {
        flashFindStatus('Not pasted: a table cell holds a single line. Use Edit in Source to paste several lines.', 6000);
        return;
      }
      if (t) document.execCommand('insertText', false, t);
    },
    true
  );
  preview.addEventListener(
    'beforeinput',
    (e) => {
      if (!pbCellOf(e.target)) return;
      if (['insertParagraph', 'insertLineBreak', 'insertFromDrop', 'deleteByDrag', 'insertFromPasteAsQuotation'].includes(e.inputType)) e.preventDefault();
    },
    true
  );
  preview.addEventListener(
    'drop',
    (e) => {
      if (pbCellOf(e.target)) e.preventDefault();
    },
    true
  );
  preview.addEventListener('dblclick', (e) => {
    const el = e.target.closest && e.target.closest('.np-protected');
    if (!el || !preview.contains(el)) return;
    e.preventDefault();
    editSourceAt(pbSourceAt(el));
  });
}

/** Context-menu items for a protected block under the pointer, or null. */
function pbContextItems(target) {
  const el = target && target.closest && target.closest('.np-protected');
  if (!el || !preview.contains(el) || !pb) return null;
  const at = pbSourceAt(el);
  return [{ label: 'Edit in Source', icon: '✎', action: () => editSourceAt(at) }];
}

/* ---------- the Properties section at the top of the preview ---------- */

/**
 * A read-only view of the note's metadata block: never part of the text (it is in no block and is
 * dropped by the Markdown converter), not selectable (so not copied), and not exported (exports are
 * built from the source). Same reader and rows as the Outline's Properties.
 */
function previewPropsBox(doc, fm) {
  if (!fm || fm.state === 'none') return null;
  const d = document.createElement('details');
  d.className = 'preview-props';
  d.setAttribute('contenteditable', 'false');
  // v2.1.8: collapsed unless Settings > Markdown > Expand Properties by Default, or this tab's own
  // last choice (doc.propsOpen), which survives tab and view switches. The old global previewProps
  // was written on every toggle, so it says nothing about a preference and is not read any more.
  d.open = typeof doc.propsOpen === 'boolean' ? doc.propsOpen : settings.propsExpandDefault === true;
  const s = document.createElement('summary');
  s.className = 'preview-props-head';
  s.tabIndex = 0;
  s.setAttribute('aria-expanded', String(d.open));
  const chev = document.createElement('span');
  chev.className = 'preview-props-chev';
  chev.setAttribute('aria-hidden', 'true');
  s.append(chev, 'Properties');
  if (fm.state === 'recognized') {
    const res = propertiesOf(fm);
    if (res.ok && res.rows.length) {
      const c = document.createElement('span');
      c.className = 'preview-props-count';
      c.textContent = ' (' + res.rows.length + ')';
      s.appendChild(c);
    }
  }
  const body = document.createElement('div');
  body.className = 'preview-props-body';
  body.append(...propertiesNodes(doc, fm));
  d.append(s, body);
  d.addEventListener('toggle', () => {
    s.setAttribute('aria-expanded', String(d.open));
    doc.propsOpen = d.open;
    // Closed with the focus on a control inside (a tag chip, Edit in Source): keep it on the heading
    // instead of letting it fall back to the page.
    // (The browser may already have moved a hidden control's focus to the page body.)
    const a = document.activeElement;
    if (!d.open && focusInside && (!a || a === document.body || body.contains(a))) s.focus({ preventScroll: true });
    focusInside = false;
  });
  let focusInside = false;
  body.addEventListener('focusin', () => (focusInside = true));
  body.addEventListener('focusout', (e) => {
    if (!body.contains(e.relatedTarget)) focusInside = d.open ? false : focusInside;
  });
  // The preview is contenteditable, so its own key handling would get Enter/Space first.
  s.addEventListener('keydown', (e) => {
    if ((e.key === 'Enter' || e.key === ' ') && !e.ctrlKey && !e.altKey && !e.metaKey) {
      e.preventDefault();
      e.stopPropagation();
      d.open = !d.open;
    }
  });
  return d;
}
