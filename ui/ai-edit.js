/* ---------- AI Assistant: proposed changes (Stage 4) ----------
 * With Settings > AI Assistant > Allow edits on, a reply may propose changes to the open tabs
 * attached to the message, to Vault files the user chose by name (even with no tab open), or new
 * notes. A Vault search result or excerpt is never a target. The Rust side (ai/edit.rs) parses the reply, binds each
 * proposal to its tab, file identity and text, and keeps it; the page shows it here.
 *
 * - Apply: the page sends the tab as it is now; Rust checks it is still the same tab, file and text
 *   and uses the proposal up (once, whatever the outcome). The page checks again that nothing
 *   changed while it waited, then makes the change in the editor as one undo step. Nothing is
 *   saved: the tab becomes unsaved, and only Save writes it to disk.
 * - A chosen Vault file: Rust first checks it again (the same Vault, still inside it without links,
 *   the same file, the same bytes as when it was chosen and sent), then the page reuses its tab or
 *   opens one from the bytes Rust checked, and applies as above. If the tab was edited meanwhile,
 *   its text is kept and the change refused.
 * - A new note opens as a new unsaved Markdown tab (it has no file until you save it).
 * - With "Ask before applying changes" off, a change is applied when the reply ends only if you
 *   pressed Edit for that message (your request to change it); every other check still applies.
 * - Proposals live in this page only: they are not saved with history, and opening another
 *   conversation forgets them.
 * - v2.3.0 Stage 3 (011): a reply that proposes two or more changes is one group. Each change is
 *   reviewed on its own card, but they are applied, rejected and undone together: Apply checks
 *   every target (here, then in Rust) before any document changes, and if any is stale or blocked
 *   no document changes. Rust accepts Apply all only for exactly the reply's group (its identity
 *   and every member, nothing else). Undo all puts every document back and closes the new notes,
 *   only if every one of them can still be undone safely; otherwise nothing is undone.
 */

const aeState = { intent: false };

function aeWriteOn() {
  return !!(aiChat.config && aiChat.config.enabled && aiChat.config.writeEnabled);
}

/** The composer's Edit toggle: shown only with write access on; reset after each message. */
function aeSyncToggle() {
  const b = acEl('ai-edit-intent');
  if (!b) return;
  const on = aeWriteOn();
  b.hidden = !on;
  if (!on) aeState.intent = false;
  b.setAttribute('aria-pressed', aeState.intent ? 'true' : 'false');
  b.classList.toggle('on', aeState.intent);
  b.title = aiChat.config && !aiChat.config.approvalRequired ? 'Edit: changes the assistant proposes for this message are applied without asking' : 'Edit: ask the assistant to change the attached document (you review each change)';
  if (typeof awSyncToggle === 'function') awSyncToggle(); // Edit pauses Web for this message
}

function aeToggleIntent() {
  aeState.intent = !aeState.intent;
  aeSyncToggle(); // Edit and Web are never on together: Web pauses for this message (kept on)
  if (aeState.intent && typeof awPaused === 'function' && awPaused() === 'edit') acAnnounce('Edit on. Web search is paused for this message.');
}

/** Takes the Edit toggle for the message being sent (and resets it). */
function aeTakeIntent() {
  const v = aeWriteOn() && aeState.intent;
  aeState.intent = false;
  aeSyncToggle();
  return v;
}

/**
 * With write access on, each attached tab also carries its whole text as it is now: what a
 * proposal is checked against. Not shown, not stored, and never sent to the provider.
 */
function aeAttachFull(items) {
  if (!items || !items.length || !aeWriteOn()) return items;
  return items.map((it) => {
    if (it.kind !== 'editor' || it.scan) return it;
    const d = docs.find((x) => x.id === it.ref);
    return d && typeof d.content === 'string' ? { ...it, full: d.content } : it;
  });
}

/** Stores what the finished reply proposed on the message (never saved with history). */
function aeTakeFinish(m, ev) {
  const ps = Array.isArray(ev.proposals) ? ev.proposals : [];
  const refused = Array.isArray(ev.refused) ? ev.refused : [];
  if (!ps.length && !refused.length) return null;
  m.edits = {
    items: ps.map((p) => ({ ...p, status: 'pending', note: '' })),
    refused: refused.map((r) => ({ label: String(r.label || ''), reason: String(r.reason || '') })),
    // Two or more proposals: one group (see the header). status: pending, busy, applied, undone, rejected, failed.
    group: ps.length > 1 ? { id: String(ps[0].group || ''), status: 'pending', note: '' } : null,
  };
  return m.edits;
}

/** After the reply ends: applies what may be applied without asking (Rust decides). */
async function aeAutoApply(m) {
  const c = aiChat.config;
  if (!m.edits || !c || c.approvalRequired || !c.writeEnabled) return;
  if (m.edits.group) {
    if (m.edits.items.every((p) => p.intent)) await aeApplyAll(m, true);
    return;
  }
  // v2.4.0 Stage 4A: a change to the memory file is never applied without your review.
  for (const p of m.edits.items) if (p.intent && !p.memory && p.status === 'pending') await aeApply(m, p, true);
}

function aeFindDoc(p) {
  return p.kind === 'edit' && p.doc ? docs.find((d) => d.id === p.doc) || null : null;
}

function aeVaultRoot() {
  return typeof settings !== 'undefined' && settings.vaultRoot ? vNorm(settings.vaultRoot) : '';
}

/**
 * A Vault file's proposal: Rust checks the file again (nothing used up if it passes), then its tab
 * is reused or opened from the bytes Rust read. Returns the tab, or null (the proposal was refused
 * and the card says why).
 */
async function aeOpenVaultTarget(m, p) {
  let data;
  try {
    data = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() });
  } catch (e) {
    aeDone(m, p, 'failed', typeof e === 'string' ? e : 'The change could not be applied.');
    return null;
  }
  let d = docs.find((x) => x.path && samePath(x.path, data.path));
  if (!d) d = await openPath(data.path, { quiet: true, data });
  if (!d) {
    aeConsume(m, p, 'Not applied: the file could not be opened. Ask again for a new proposal.');
    return null;
  }
  p.doc = d.id;
  return d;
}

function aeBlocked(doc) {
  if (typeof ghs !== 'undefined' && ghs.busy) return 'GitHub Sync is running. Apply the change when it has finished.';
  if (!doc) return '';
  if (doc.saving) return 'The document is being saved. Try again in a moment.';
  if (doc.conflict || doc.missing) return 'The file changed on disk or was removed.';
  return '';
}

async function aeApply(m, p, auto) {
  if (p.status !== 'pending' || p.busy) return;
  if (!aeWriteOn()) return aeDone(m, p, 'failed', 'Write access is off in Settings > AI Assistant.');
  if (p.vault && !p.doc) {
    if (aeBlocked(null)) {
      p.note = aeBlocked(null);
      return aeRender(m);
    }
    p.busy = true;
    aeRender(m);
    const opened = await aeOpenVaultTarget(m, p);
    p.busy = false;
    if (!opened) return;
  }
  const doc = aeFindDoc(p);
  if (p.kind === 'edit' && !doc) return aeConsume(m, p, 'Not applied: the tab was closed. Ask again for a new proposal.');
  const why = aeBlocked(doc);
  if (why) {
    if (doc && (doc.conflict || doc.missing)) return aeConsume(m, p, 'Not applied: ' + why.charAt(0).toLowerCase() + why.slice(1) + ' Ask again for a new proposal.');
    p.note = why; // still pending: it can be applied later
    return aeRender(m);
  }
  p.busy = true;
  aeRender(m);
  const snap = doc ? doc.content : null;
  let res;
  try {
    res = await invoke('cmd_ai_edit_apply', { id: p.id, doc: doc ? doc.id : null, path: doc ? doc.path || '' : null, text: snap, auto: !!auto, root: p.vault ? aeVaultRoot() : null });
  } catch (e) {
    p.busy = false;
    const msg = typeof e === 'string' ? e : 'The change could not be applied.';
    if (msg === 'This change needs your review.') {
      p.note = msg; // left for the user to review
      return aeRender(m);
    }
    return aeDone(m, p, 'failed', msg);
  }
  p.busy = false;
  if (res.kind === 'new') {
    const d = makeDoc(null, res.text, { lang: 'markdown', layoutMode: 'edit-only', customTitle: res.name || 'New note' });
    addDocAndActivate(d);
    markDirty(d);
    p.newDoc = d.id;
    return aeDone(m, p, 'applied', 'Opened as a new unsaved tab, "' + tabTitle(d) + '". Save it to keep it.');
  }
  // While Rust checked it, the tab could have changed, closed, or started saving or syncing.
  if (!docs.includes(doc) || doc.content !== snap || aeBlocked(doc)) return aeDone(m, p, 'failed', 'Not applied: the document changed while the change was being checked. Ask again for a new proposal.');
  if (activeId !== doc.id) setActiveTab(doc.id);
  aeSetText(doc, res.text);
  p.after = res.text;
  p.before = snap;
  if (p.memory) return aeDone(m, p, 'applied', 'Applied to your memory file\u2019s tab, "' + tabTitle(doc) + '" (not saved). Save the tab to write it to the file; Undo puts it back.');
  aeDone(m, p, 'applied', (auto ? 'Applied automatically to "' : 'Applied to "') + tabTitle(doc) + '" (not saved). Undo with the button or Edit > Undo.');
}

/* ---------- grouped proposals (011) ---------- */

function aeGroupDone(m, status, note) {
  const g = m.edits.group;
  g.status = status;
  g.note = note;
  g.busy = false;
  aeRender(m);
  acAnnounce(note);
}

/** Every proposal of the group used up without a change (a target went stale here). */
function aeGroupConsume(m, note) {
  for (const p of m.edits.items) {
    if (p.status !== 'pending') continue;
    invoke('cmd_ai_edit_reject', { id: p.id }).catch(() => {});
    p.status = 'failed';
    p.note = '';
  }
  aeGroupDone(m, 'failed', note);
}

/**
 * Applies every proposal of the group, or none. Order: (1) nothing may block (GitHub Sync, a save:
 * the group stays pending); (2) chosen Vault files are checked and their tabs opened (no text
 * changes); (3) every target tab must exist and be unchanged on disk; (4) Rust checks every target
 * and uses them all up only if all pass; (5) every tab is checked again; (6) only then are the
 * documents changed, each as one undo step, unsaved.
 */
async function aeApplyAll(m, auto) {
  const g = m.edits && m.edits.group;
  if (!g || g.status !== 'pending' || g.busy) return;
  const items = m.edits.items.filter((p) => p.status === 'pending');
  if (!items.length) return;
  if (!aeWriteOn()) return aeGroupConsume(m, 'Not applied: write access is off in Settings > AI Assistant. No document was changed.');
  const blockedNow = () => {
    if (aeBlocked(null)) return aeBlocked(null);
    for (const p of items) {
      const d = aeFindDoc(p);
      if (d && d.saving) return aeBlocked(d);
    }
    return '';
  };
  let why = blockedNow();
  if (why) {
    g.note = why + ' No document was changed.'; // still pending: it can be applied later
    return aeRender(m);
  }
  g.busy = true;
  aeRender(m);
  for (const p of items) {
    if (!(p.vault && !p.doc)) continue;
    let data;
    try {
      data = await invoke('cmd_ai_edit_target', { id: p.id, root: aeVaultRoot() });
    } catch (e) {
      return aeGroupConsume(m, (typeof e === 'string' ? e.replace(/ Ask again for a new proposal\.$/, '') : 'Not applied: a Vault file could not be checked.') + ' No document was changed. Ask again for new proposals.');
    }
    let d = docs.find((x) => x.path && samePath(x.path, data.path));
    if (!d) d = await openPath(data.path, { quiet: true, data });
    if (!d) return aeGroupConsume(m, 'Not applied: ' + p.name + ' could not be opened. No document was changed. Ask again for new proposals.');
    p.doc = d.id;
  }
  const targets = [];
  for (const p of items) {
    const d = aeFindDoc(p);
    if (p.kind === 'edit' && !d) return aeGroupConsume(m, 'Not applied: the tab for ' + p.name + ' (' + p.label + ') was closed. No document was changed. Ask again for new proposals.');
    if (d && (d.conflict || d.missing)) return aeGroupConsume(m, 'Not applied: ' + p.name + ' (' + p.label + ') changed on disk or was removed. No document was changed. Ask again for new proposals.');
    targets.push({ p, d, snap: d ? d.content : null });
  }
  why = blockedNow();
  if (why) {
    g.busy = false;
    g.note = why + ' No document was changed.';
    return aeRender(m);
  }
  let res;
  try {
    res = await invoke('cmd_ai_edit_apply_group', {
      group: g.id,
      items: targets.map((t) => ({ id: t.p.id, doc: t.d ? t.d.id : null, path: t.d ? t.d.path || '' : null, text: t.snap })),
      auto: !!auto,
      root: items.some((p) => p.vault) ? aeVaultRoot() : null,
    });
  } catch (e) {
    const msg = typeof e === 'string' ? e : 'These changes could not be applied. No document was changed.';
    if (msg === 'This change needs your review.') {
      g.busy = false;
      g.note = 'These changes need your review.';
      return aeRender(m);
    }
    for (const p of items) if (p.status === 'pending') p.status = 'failed'; // Rust used them all up
    return aeGroupDone(m, 'failed', msg);
  }
  // While Rust checked them, a tab could have changed, closed, or started saving or syncing.
  if (!Array.isArray(res) || res.length !== targets.length || targets.some((t) => t.d && (!docs.includes(t.d) || t.d.content !== t.snap || aeBlocked(t.d)))) {
    for (const p of items) p.status = 'failed';
    return aeGroupDone(m, 'failed', 'Not applied: a document changed while the changes were being checked. No document was changed. Ask again for new proposals.');
  }
  const back = activeId;
  targets.forEach((t, i) => {
    const r = res[i];
    if (r.kind === 'new') {
      const d = makeDoc(null, r.text, { lang: 'markdown', layoutMode: 'edit-only', customTitle: r.name || 'New note' });
      addDocAndActivate(d);
      markDirty(d);
      t.p.newDoc = d.id;
      t.p.after = r.text;
    } else {
      if (activeId !== t.d.id) setActiveTab(t.d.id);
      aeSetText(t.d, r.text);
      t.p.before = t.snap;
      t.p.after = r.text;
    }
    t.p.status = 'applied';
    t.p.note = '';
  });
  if (back && docs.some((d) => d.id === back) && !targets.some((t) => t.p.kind === 'new')) setActiveTab(back);
  const n = targets.length;
  aeGroupDone(m, 'applied', 'Applied all ' + n + ' changes' + (auto ? ' automatically' : '') + ' (not saved). Undo all puts every document back.');
}

async function aeRejectAll(m) {
  const g = m.edits && m.edits.group;
  if (!g || g.status !== 'pending' || g.busy) return;
  for (const p of m.edits.items) {
    if (p.status !== 'pending') continue;
    try {
      await invoke('cmd_ai_edit_reject', { id: p.id });
    } catch (_) {}
    p.status = 'rejected';
    p.note = '';
  }
  aeGroupDone(m, 'rejected', 'Rejected all ' + m.edits.items.length + ' changes.');
}

/**
 * Undo all (011): puts every document of the group back, or none. An edited document must still be
 * open, not being saved or synced, and hold exactly what was applied. A new note must still be
 * open, never saved, and unchanged: its tab is then closed without asking (nothing of yours is in
 * it; Ctrl+Shift+T reopens it). If any member can't be undone safely, nothing is undone and the
 * note names the one that blocked it. Nothing is written to disk.
 */
function aeUndoAll(m) {
  const g = m.edits && m.edits.group;
  if (!g || g.status !== 'applied' || g.busy) return;
  const applied = m.edits.items.filter((p) => p.status === 'applied');
  const refuse = (why) => {
    g.note = 'Not undone: ' + why + ' No document was changed. Use Edit > Undo in each tab, and close the new note yourself, to undo by hand.';
    aeRender(m);
    acAnnounce(g.note);
  };
  if (aeBlocked(null)) return refuse(aeBlocked(null));
  const plan = [];
  for (const p of applied) {
    if (p.kind === 'new') {
      const d = docs.find((x) => x.id === p.newDoc);
      const title = '"' + (d ? tabTitle(d) : p.name || 'New note') + '"';
      if (!d) return refuse('the new note ' + title + ' was closed.');
      if (d.path || d.saving) return refuse('the new note ' + title + ' was saved.');
      if (d.content !== p.after) return refuse('the new note ' + title + ' was edited after the changes were applied.');
      plan.push({ p, d });
    } else {
      const d = docs.find((x) => x.id === p.doc);
      if (!d) return refuse(p.name + ' (' + p.label + ') was closed.');
      if (aeBlocked(d)) return refuse(p.name + ' (' + p.label + '): ' + aeBlocked(d));
      if (d.content !== p.after) return refuse(p.name + ' (' + p.label + ') changed after the changes were applied.');
      plan.push({ p, d });
    }
  }
  const back = activeId;
  for (const { p, d } of plan) {
    if (p.kind !== 'edit') continue;
    if (activeId !== d.id) setActiveTab(d.id);
    if (editor.undo) editor.undo();
    syncFromEditor();
    if (d.content !== p.before) aeSetText(d, p.before); // the undo history was reset (tab switch): put it back as a new step
    p.status = 'undone';
  }
  let closed = 0;
  for (const { p, d } of plan) {
    if (p.kind !== 'new') continue;
    if (typeof rememberClosedTab === 'function') rememberClosedTab(d);
    removeDoc(d.id);
    p.status = 'undone';
    closed++;
  }
  if (back && docs.some((d) => d.id === back)) setActiveTab(back);
  aeGroupDone(
    m,
    'undone',
    'Undone in every document' +
      (closed ? (closed === 1 ? ', and the new note was closed (Ctrl+Shift+T reopens it)' : ', and the ' + closed + ' new notes were closed (Ctrl+Shift+T reopens them)') : '') +
      '. Edit > Redo in each edited tab puts its change back.'
  );
}

/** Puts text in the active tab's editor as one undo step of its own. */
function aeSetText(doc, text) {
  if (editor.setValueIsolated) editor.setValueIsolated(text);
  else editor.value = text;
  syncFromEditor();
  if (doc.content !== text) {
    doc.content = text;
    markDirty(doc);
  }
}

function aeUndo(m, p) {
  if (p.kind === 'new') {
    const d = docs.find((x) => x.id === p.newDoc);
    if (!d) return aeDone(m, p, 'applied', 'The new tab was already closed.');
    setActiveTab(d.id);
    return acAnnounce('Close the tab to discard the new note.');
  }
  const doc = docs.find((d) => d.id === p.doc);
  if (!doc || doc.content !== p.after) return aeDone(m, p, 'applied', 'The document changed after the change was applied: use Edit > Undo in the tab instead.');
  if (activeId !== doc.id) setActiveTab(doc.id);
  if (editor.undo) editor.undo();
  syncFromEditor();
  if (doc.content !== p.before) aeSetText(doc, p.before); // the undo history was reset (tab switch): put it back as a new step
  aeDone(m, p, 'undone', 'Undone. Edit > Redo puts the change back.');
}

async function aeReject(m, p) {
  if (p.status !== 'pending' || p.busy) return;
  try {
    await invoke('cmd_ai_edit_reject', { id: p.id });
  } catch (_) {}
  aeDone(m, p, 'rejected', 'Rejected.');
}

/** Uses a proposal up without applying it (it went stale on this side). */
function aeConsume(m, p, note) {
  invoke('cmd_ai_edit_reject', { id: p.id }).catch(() => {});
  aeDone(m, p, 'failed', note);
}

function aeDone(m, p, status, note) {
  p.status = status;
  p.note = note;
  aeRender(m);
  acAnnounce(note);
}

/** Called when the conversation changes (new, opened, deleted): its proposals are forgotten. */
function aeForget(conv) {
  if (!conv) return;
  invoke('cmd_ai_edit_forget', { conversationId: conv.id }).catch(() => {});
}

/* ---------- the cards under a reply ---------- */

function aeRender(m) {
  const log = acEl('ai-log');
  const box = log && log.querySelector('.ai-msg[data-id="' + m.id + '"]');
  if (!box) return;
  const old = box.querySelector('.ai-edits');
  const el = aeCardsEl(m);
  if (old) old.replaceWith(el);
  else box.appendChild(el);
}

function aeText(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  e.textContent = text;
  return e;
}

function aeButton(act, pid, label, aria) {
  const b = aeText('button', '', label);
  b.type = 'button';
  b.dataset.act = act;
  b.dataset.pid = pid;
  if (aria) b.setAttribute('aria-label', aria);
  return b;
}

function aeCardsEl(m) {
  const wrap = document.createElement('div');
  wrap.className = 'ai-edits';
  const g = m.edits.group;
  if (g) wrap.appendChild(aeGroupEl(m, g));
  for (const p of m.edits.items) wrap.appendChild(aeCardEl(p, !!g));
  if (m.edits.refused.length) {
    const r = document.createElement('div');
    r.className = 'ai-edit-refused';
    r.setAttribute('role', 'note');
    r.appendChild(aeText('div', 'ai-edit-head', m.edits.refused.length + (m.edits.refused.length === 1 ? ' proposed change was' : ' proposed changes were') + ' refused:'));
    const ul = document.createElement('ul');
    for (const x of m.edits.refused) ul.appendChild(aeText('li', '', (x.label ? x.label + ': ' : '') + x.reason));
    r.appendChild(ul);
    wrap.appendChild(r);
  }
  return wrap;
}

/** The group's bar: what it covers, and one Apply / Reject / Undo for all of it. */
function aeGroupEl(m, g) {
  const el = document.createElement('div');
  el.className = 'ai-edit-group ' + g.status;
  el.setAttribute('role', 'group');
  const docsN = new Set(m.edits.items.map((p) => (p.kind === 'new' ? 'new:' + p.id : p.label))).size;
  const head = m.edits.items.length + ' changes to ' + docsN + (docsN === 1 ? ' document' : ' documents') + ', applied together';
  el.setAttribute('aria-label', head);
  el.appendChild(aeText('div', 'ai-edit-head', head));
  if (g.status === 'pending') el.appendChild(aeText('div', 'ai-note', 'Review each change below. Apply all changes every document, or none if any of them changed.'));
  if (g.note) el.appendChild(aeText('div', 'ai-note' + (g.status === 'failed' ? ' error' : ''), g.note));
  const acts = document.createElement('div');
  acts.className = 'ai-actions';
  if (g.status === 'pending' && aeWriteOn()) {
    const a = aeButton('ae-apply-all', '', g.busy ? 'Applying…' : 'Apply all', 'Apply all ' + m.edits.items.length + ' changes');
    a.disabled = !!g.busy;
    acts.appendChild(a);
    const r = aeButton('ae-reject-all', '', 'Reject all', 'Reject all ' + m.edits.items.length + ' changes');
    r.disabled = !!g.busy;
    acts.appendChild(r);
  } else if (g.status === 'applied' && m.edits.items.some((p) => p.kind === 'edit')) {
    acts.appendChild(aeButton('ae-undo-all', '', 'Undo all', 'Undo all ' + m.edits.items.length + ' changes'));
  }
  if (acts.childNodes.length) el.appendChild(acts);
  return el;
}

function aeCardEl(p, grouped) {
  const card = document.createElement('div');
  card.className = 'ai-edit ' + p.status;
  card.dataset.pid = p.id;
  const title = p.kind === 'new' ? 'New note: ' + p.name : 'Change to ' + p.name + ' (' + p.label + ')';
  card.appendChild(aeText('div', 'ai-edit-head', title));
  const det = document.createElement('details');
  det.className = 'ai-edit-review';
  det.open = p.status === 'pending';
  const n = p.hunks.length;
  det.appendChild(aeText('summary', '', p.kind === 'new' ? 'Review the note' : 'Review ' + n + (n === 1 ? ' change' : ' changes')));
  for (const h of p.hunks) {
    const hk = document.createElement('div');
    hk.className = 'ai-hunk';
    if (p.kind !== 'new') hk.appendChild(aeText('div', 'ai-hunk-line', 'Line ' + h.line));
    if (p.kind !== 'new') hk.appendChild(aeText('pre', 'ai-del', h.before === '' ? '(nothing)' : h.before)).setAttribute('aria-label', 'Before');
    hk.appendChild(aeText('pre', 'ai-ins', h.after === '' ? '(removed)' : h.after)).setAttribute('aria-label', p.kind === 'new' ? 'Text' : 'After');
    det.appendChild(hk);
  }
  card.appendChild(det);
  // v2.4.0 Stage 4A: review and saving are two steps.
  if (p.memory && p.status === 'pending') card.appendChild(aeText('div', 'ai-note ai-mem-note', 'This changes your AI memory file. Apply puts the change in its tab only; nothing is written until you save that tab. Reject leaves the file as it is.'));
  if (p.note) card.appendChild(aeText('div', 'ai-note' + (p.status === 'failed' ? ' error' : ''), p.note));
  const acts = document.createElement('div');
  acts.className = 'ai-actions';
  if (grouped) {
    if (p.status === 'applied' && p.kind === 'new') acts.appendChild(aeButton('ae-show', p.id, 'Show tab', 'Show the new tab'));
  } else if (p.status === 'pending' && aeWriteOn()) {
    const a = aeButton('ae-apply', p.id, p.busy ? 'Applying…' : 'Apply', 'Apply: ' + title);
    a.disabled = !!p.busy;
    acts.appendChild(a);
    acts.appendChild(aeButton('ae-reject', p.id, 'Reject', 'Reject: ' + title));
  } else if (p.status === 'applied' && p.kind === 'edit') {
    acts.appendChild(aeButton('ae-undo', p.id, 'Undo', 'Undo: ' + title));
  } else if (p.status === 'applied' && p.kind === 'new') {
    acts.appendChild(aeButton('ae-show', p.id, 'Show tab', 'Show the new tab'));
  }
  if (acts.childNodes.length) card.appendChild(acts);
  return card;
}

/** A click on a card's button (wired by ai-chat.js). */
function aeAct(b, box) {
  const m = aiChat.conv.messages.find((x) => x.id === box.dataset.id);
  if (m && m.edits && m.edits.group) {
    if (b.dataset.act === 'ae-apply-all') return aeApplyAll(m, false);
    if (b.dataset.act === 'ae-reject-all') return aeRejectAll(m);
    if (b.dataset.act === 'ae-undo-all') return aeUndoAll(m);
    if (b.dataset.act === 'ae-apply' || b.dataset.act === 'ae-reject' || b.dataset.act === 'ae-undo') return; // a group is never applied in part
  }
  const p = m && m.edits ? m.edits.items.find((x) => x.id === b.dataset.pid) : null;
  if (!p) return;
  if (b.dataset.act === 'ae-apply') aeApply(m, p, false);
  else if (b.dataset.act === 'ae-reject') aeReject(m, p);
  else if (b.dataset.act === 'ae-undo') aeUndo(m, p);
  else if (b.dataset.act === 'ae-show') {
    const d = docs.find((x) => x.id === p.newDoc);
    if (d) setActiveTab(d.id);
  }
}
