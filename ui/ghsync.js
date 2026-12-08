/* ---------- GitHub Sync (stage 2: status and push) ----------
 * The settings page, the toolbar Sync button and the start-up status check. Everything Git-related
 * runs in the Rust side (src-tauri/src/ghsync); this file only shows its settings and its reports.
 * The settings live in their own file there (not in the general settings), so nothing here is saved
 * with them. Nothing here saves documents: a sync refuses while an edited tab is in the folder. */

const ghs = {
  cfg: null, // the saved config, as the Rust side last returned it
  busy: false,
  startupTimer: 0,
};

const ghsEl = (id) => document.getElementById(id);

const GHS_FIELDS = {
  remoteUrl: { input: 'ghs-url', err: 'ghs-url-err' },
  gitPath: { input: 'ghs-git', err: 'ghs-git-err' },
  folder: { input: 'ghs-folder', err: 'ghs-folder-err' },
  intervalMinutes: { input: 'ghs-interval', err: 'ghs-interval-err' },
};

function ghsShowErrors(errors) {
  for (const [name, f] of Object.entries(GHS_FIELDS)) {
    const el = ghsEl(f.err);
    const msg = errors && errors[name];
    el.textContent = msg || '';
    el.hidden = !msg;
    ghsEl(f.input).setAttribute('aria-invalid', msg ? 'true' : 'false');
  }
}

function ghsSyncForm() {
  const c = ghs.cfg;
  if (!c) return;
  ghsEl('ghs-enabled').checked = c.enabled;
  ghsEl('ghs-url').value = c.remoteUrl;
  ghsEl('ghs-git').value = c.gitPath;
  ghsEl('ghs-folder').value = c.folder;
  ghsEl('ghs-hide-success').checked = c.hideSuccess;
  ghsEl('ghs-check-startup').checked = c.checkOnStartup;
  ghsEl('ghs-auto-startup').checked = c.autoSyncOnStartup;
  ghsEl('ghs-interval').value = String(c.intervalMinutes);
  ghsEl('ghs-fields').disabled = !c.enabled;
  ghsEl('ghs-warning').hidden = !c.enabled;
  ghsSyncToolbar();
}

function ghsSyncToolbar() {
  const on = !!(ghs.cfg && ghs.cfg.enabled);
  ghsEl('tb-ghsync-group').hidden = !on;
  const b = ghsEl('tb-ghsync');
  b.classList.toggle('busy', ghs.busy);
  b.setAttribute('aria-busy', String(ghs.busy));
}

/* An interrupted sync left a journal: shown until the user clears it. */
function ghsShowRecovery(r) {
  if (r && r.code === 'recovery_required') ghsEl('ghs-recovery-row').hidden = false;
  else if (r && r.ok) ghsEl('ghs-recovery-row').hidden = true;
}

async function ghsClearRecovery() {
  try {
    await invoke('cmd_ghsync_clear_recovery');
  } catch (_) {
    ghsStatus('The recovery note could not be cleared.', true);
    return;
  }
  ghsEl('ghs-recovery-row').hidden = true;
  ghsStatus('Recovery cleared. Sync again when the repository is ready.');
}

function ghsReadForm() {
  const n = ghsEl('ghs-interval').value.trim();
  return {
    ...ghs.cfg,
    enabled: ghsEl('ghs-enabled').checked,
    remoteUrl: ghsEl('ghs-url').value.trim(),
    gitPath: ghsEl('ghs-git').value.trim(),
    folder: ghsEl('ghs-folder').value,
    hideSuccess: ghsEl('ghs-hide-success').checked,
    checkOnStartup: ghsEl('ghs-check-startup').checked,
    autoSyncOnStartup: ghsEl('ghs-auto-startup').checked,
    // Anything that isn't a whole number is sent out of range, so the Rust side refuses it with a message.
    intervalMinutes: /^\d{1,6}$/.test(n) ? Number(n) : n === '' ? 0 : 4294967295,
  };
}

async function ghsSave() {
  if (!ghs.cfg) return;
  const wanted = ghsReadForm();
  let res;
  try {
    res = await invoke('cmd_ghsync_set', { config: wanted });
  } catch (_) {
    ghsStatus('The GitHub Sync settings could not be saved.', true);
    return;
  }
  ghs.cfg = res.config;
  ghsShowErrors(res.errors);
  // Fields with errors keep their typed text (so it can be corrected); the rest show what was saved.
  const keep = new Set(Object.keys(res.errors || {}));
  const typed = { remoteUrl: wanted.remoteUrl, gitPath: wanted.gitPath, folder: wanted.folder, intervalMinutes: ghsEl('ghs-interval').value };
  ghsSyncForm();
  for (const name of keep) {
    if (name === 'intervalMinutes') ghsEl('ghs-interval').value = typed.intervalMinutes;
    else if (GHS_FIELDS[name]) ghsEl(GHS_FIELDS[name].input).value = typed[name];
  }
  ghsStatus('');
}

function ghsStatus(text, isError) {
  const el = ghsEl('ghs-status');
  el.textContent = text || '';
  el.classList.toggle('error', !!isError);
}

async function refreshGhsyncPage() {
  try {
    ghs.cfg = await invoke('cmd_ghsync_get');
  } catch (_) {
    return;
  }
  ghsShowErrors(null);
  ghsStatus('');
  ghsSyncForm();
}

async function resetGhsync() {
  try {
    ghs.cfg = await invoke('cmd_ghsync_reset');
  } catch (_) {
    return;
  }
  ghsShowErrors(null);
  ghsStatus('');
  ghsSyncForm();
}

function ghsScopeText(r) {
  const where = r.scope ? `the ${r.scope.replace(/\/$/, '')} folder` : 'the whole repository';
  const parts = [];
  if (r.branch) parts.push(`Branch ${r.branch}`);
  if (r.remoteName && r.remoteBranch) parts.push(`tracking ${r.remoteName}/${r.remoteBranch}`);
  return `${parts.join(', ')}${parts.length ? '; ' : ''}checking ${where}.`;
}

async function ghsValidate() {
  if (ghs.busy) return;
  await ghsSave();
  ghs.busy = true;
  ghsSyncToolbar();
  ghsEl('ghs-test').disabled = true;
  ghsStatus('Checking...');
  let r;
  try {
    r = await invoke('cmd_ghsync_validate');
  } catch (_) {
    r = { ok: false, message: 'The check failed.' };
  } finally {
    ghs.busy = false;
    ghsSyncToolbar();
    ghsEl('ghs-test').disabled = false;
  }
  ghsShowRecovery(r);
  if (r.stale) return ghsStatus('The settings changed during the check. Try again.');
  if (r.ok) ghsStatus(`${r.message} ${ghsScopeText(r)}`);
  else ghsStatus(r.message, true);
}

/* The status check: from the toolbar button, or once at start-up. `quiet` (start-up) stays silent
 * unless there's something worth knowing (GitHub has changes) or something is wrong. */
async function ghsCheck(quiet) {
  if (!ghs.cfg || !ghs.cfg.enabled) return;
  if (ghs.busy) return;
  ghs.busy = true;
  ghsSyncToolbar();
  let r;
  try {
    r = await invoke('cmd_ghsync_check');
  } catch (_) {
    r = { ok: false, code: 'failed', message: 'The GitHub Sync check failed.' };
  } finally {
    ghs.busy = false;
    ghsSyncToolbar();
  }
  ghsShowRecovery(r);
  if (r.stale || r.code === 'disabled' || r.code === 'cancelled') return;
  if (!r.ok) {
    showToast(`GitHub Sync: ${r.message}`, 5000);
    return;
  }
  const nothingToDo = r.state === 'equal' && !r.changes;
  if (nothingToDo && (quiet || ghs.cfg.hideSuccess)) return;
  if (quiet && r.state !== 'behind' && r.state !== 'diverged') return;
  showToast(`GitHub Sync: ${r.message}`, nothingToDo ? 2500 : 5000);
}

/* The sync: commits the folder's saved changes and pushes them. Open tabs with unsaved changes are
 * passed along; if any is inside the folder, nothing runs (the app never saves for you). */
async function ghsSync() {
  if (!ghs.cfg || !ghs.cfg.enabled) return;
  if (ghs.busy) return;
  clearTimeout(ghs.startupTimer);
  const dirtyPaths = docs.filter((d) => d.dirty && d.path).map((d) => d.path);
  ghs.busy = true;
  ghsSyncToolbar();
  showToast('GitHub Sync: Synchronising...', 60000);
  let r;
  try {
    r = await invoke('cmd_ghsync_sync', { dirtyPaths });
  } catch (_) {
    r = { ok: false, code: 'failed', message: 'The sync failed.' };
  } finally {
    ghs.busy = false;
    ghsSyncToolbar();
  }
  ghsShowRecovery(r);
  // Files a pull wrote: open tabs without edits show the new text.
  if (Array.isArray(r.updated) && r.updated.length) {
    for (const d of docs) {
      if (d.path && !d.dirty && r.updated.some((p) => samePath(p, d.path))) await reloadFromDisk(d, { quiet: true });
    }
  }
  if (r.code === 'disabled' || r.code === 'cancelled') {
    showToast('GitHub Sync: Stopped.', 1500);
    return;
  }
  if (!r.ok) {
    showToast(`GitHub Sync: ${r.message}`, 7000);
    return;
  }
  if (ghs.cfg.hideSuccess) {
    const t = document.getElementById('app-toast');
    if (t) t.classList.remove('show');
    return;
  }
  showToast(r.code === 'up_to_date' ? 'GitHub Sync complete. Nothing to send.' : `${r.message}`, 3000);
}

async function ghsBrowse() {
  let picked;
  try {
    picked = await dialogApi.open({ directory: true, multiple: false, title: 'Choose the local repository folder' });
  } catch (_) {
    return;
  }
  if (!picked || Array.isArray(picked)) return;
  ghsEl('ghs-folder').value = picked;
  await ghsSave();
}

function wireGhsync() {
  ghsEl('ghs-enabled').addEventListener('change', ghsSave);
  for (const id of ['ghs-hide-success', 'ghs-check-startup', 'ghs-auto-startup']) ghsEl(id).addEventListener('change', ghsSave);
  // Text fields save when you leave them (or press Enter), not on every keystroke.
  for (const id of ['ghs-url', 'ghs-git', 'ghs-interval']) {
    const el = ghsEl(id);
    el.addEventListener('change', ghsSave);
    el.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        e.preventDefault();
        ghsSave();
      }
    });
  }
  ghsEl('ghs-browse').addEventListener('click', ghsBrowse);
  ghsEl('ghs-test').addEventListener('click', ghsValidate);
  ghsEl('tb-ghsync').addEventListener('click', ghsSync);
  ghsEl('ghs-clear-recovery').addEventListener('click', ghsClearRecovery);
}

/* Called once from init(): loads the settings, shows the toolbar button if sync is on, and (if
 * asked for) checks a few seconds later, so start-up itself never waits on Git or the network. */
async function initGhsync() {
  wireGhsync();
  await refreshGhsyncPage();
  if (ghs.cfg && ghs.cfg.enabled && ghs.cfg.checkOnStartup) {
    ghs.startupTimer = setTimeout(() => ghsCheck(true), 4000);
  }
}
