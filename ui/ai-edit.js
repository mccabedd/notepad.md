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
}

function aeToggleIntent() {
  aeState.intent = !aeState.intent;
  if (aeState.intent && typeof awOff === 'function') awOff(); // Edit and Web are never on together
  aeSyncToggle();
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
    if (it.kind !== 'editor') return it;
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
  };
  return m.edits;
}

/** After the reply ends: applies what may be applied without asking (Rust decides). */
async function aeAutoApply(m) {
  const c = aiChat.config;
  if (!m.edits || !c || c.approvalRequired || !c.writeEnabled) return;
  for (const p of m.edits.items) if (p.intent && p.status === 'pending') await aeApply(m, p, true);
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
  aeDone(m, p, 'applied', (auto ? 'Applied automatically to "' : 'Applied to "') + tabTitle(doc) + '" (not saved). Undo with the button or Edit > Undo.');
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
  for (const p of m.edits.items) wrap.appendChild(aeCardEl(p));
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

function aeCardEl(p) {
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
  if (p.note) card.appendChild(aeText('div', 'ai-note' + (p.status === 'failed' ? ' error' : ''), p.note));
  const acts = document.createElement('div');
  acts.className = 'ai-actions';
  if (p.status === 'pending' && aeWriteOn()) {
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
