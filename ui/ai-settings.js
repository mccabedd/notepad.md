/* ---------- AI Assistant: settings page (Stage 1) ----------
 * Settings, the API key and the model list for the optional AI Assistant. Everything that talks to a
 * provider runs in the Rust side (src-tauri/src/ai); this file shows its settings and reports.
 * The settings live in their own file (not the general settings), so Export and Import never carry
 * them, and keys never reach this page: it only sees whether one is saved.
 * While the assistant is off this file starts no timer and sends no request. */

const ai = {
  view: null, // what the Rust side last returned: { config, revision, keys, endpoints }
  models: null, // the shown profile's models view
  busy: false,
  rateTarget: null, // v2.3.0: the { provider, model } whose prices "Enter prices" opened
  rateOpening: false,
  timer: 0,
  keyFor: '', // the provider the key field was last shown for
};

// How often the page asks whether the model list is due for a refresh (the Rust side decides).
const AI_TICK_MS = 10 * 60 * 1000;

const aiEl = (id) => document.getElementById(id);

const AI_FIELDS = {
  provider: { input: 'ai-provider', err: 'ai-provider-err' },
  baseUrl: { input: 'ai-baseurl', err: 'ai-baseurl-err' },
  model: { input: 'ai-model-manual', err: 'ai-model-err' },
  maxOutputTokens: { input: 'ai-max-tokens', err: 'ai-max-tokens-err' },
  customInstructions: { input: 'ai-instructions', err: 'ai-instructions-err' },
  rates: { input: 'ai-rate-in', err: 'ai-rates-err' },
  aliases: { input: 'ai-alias-list', err: 'ai-aliases-err' },
};

const AI_KEY_TEXT = {
  none: 'No key saved.',
  saved: 'A key is saved for this endpoint.',
  otherEndpoint: 'The saved key was for a different address, so it will not be sent. Save a key for this one, or remove it.',
  unreadable: 'The saved key cannot be read (it may have been saved by another Windows account). Save it again or remove it.',
};

function aiProfile() {
  const c = ai.view && ai.view.config;
  return c && c.provider ? c.provider : '';
}

function aiFieldName(name) {
  if (name.endsWith('.baseUrl')) return 'baseUrl';
  if (name.endsWith('.model')) return 'model';
  return name;
}

function aiShowErrors(errors) {
  const msgs = {};
  for (const [k, v] of Object.entries(errors || {})) msgs[aiFieldName(k)] = v;
  for (const [name, f] of Object.entries(AI_FIELDS)) {
    const el = aiEl(f.err);
    el.textContent = msgs[name] || '';
    el.hidden = !msgs[name];
    aiEl(f.input).setAttribute('aria-invalid', msgs[name] ? 'true' : 'false');
  }
}

function aiStatus(text, isError) {
  const el = aiEl('ai-settings-status');
  el.textContent = text || '';
  el.classList.toggle('error', !!isError);
}

function aiAge(secs) {
  if (secs < 90) return 'just now';
  if (secs < 5400) return `${Math.round(secs / 60)} minutes ago`;
  if (secs < 172800) return `${Math.round(secs / 3600)} hours ago`;
  return `${Math.round(secs / 86400)} days ago`;
}

function aiSyncForm() {
  const v = ai.view;
  if (!v) return;
  const c = v.config;
  const p = aiProfile();
  aiEl('ai-enabled').checked = c.enabled;
  aiEl('ai-fields').disabled = !c.enabled;
  aiEl('ai-warning').hidden = !c.enabled;
  aiEl('ai-provider').value = c.provider;
  aiEl('ai-profile').hidden = !p;
  aiEl('ai-context').value = c.defaultContext;
  aiEl('ai-write').checked = c.writeEnabled;
  aiEl('ai-approval').checked = c.approvalRequired;
  aiEl('ai-approval').disabled = !c.writeEnabled; // it only means something with edits allowed
  aiEl('ai-web').checked = c.webSearch;
  aiEl('ai-max-tokens').value = String(c.maxOutputTokens);
  aiEl('ai-history').checked = c.historyEnabled;
  aiEl('ai-retention').value = String(c.historyRetentionDays);
  aiEl('ai-retention').disabled = !c.historyEnabled;
  aiEl('ai-instructions').value = c.customInstructions;
  aiSyncMemory();
  aiSyncRates();
  aiSyncAliases();
  if (p) {
    const pr = c.profiles[p];
    const compat = p === 'compatible';
    aiEl('ai-baseurl-row').hidden = !compat;
    aiEl('ai-baseurl-note').hidden = !compat;
    aiEl('ai-baseurl').value = pr.baseUrl;
    // A key typed but not saved yet survives other fields saving; it goes with a provider change.
    if (ai.keyFor !== p) aiEl('ai-key').value = '';
    ai.keyFor = p;
    const ks = v.keys[p] || 'none';
    aiEl('ai-key').placeholder = ks === 'saved' ? 'Saved (hidden). Type a new key to replace it' : 'Not saved';
    aiEl('ai-key-clear').disabled = ks === 'none';
    aiEl('ai-key-status').textContent = AI_KEY_TEXT[ks] || '';
    aiEl('ai-model-manual').value = pr.modelManual ? pr.model : '';
  }
  aiSyncModels();
  aiSyncTimer();
}

function aiSyncModels() {
  const sel = aiEl('ai-model');
  const p = aiProfile();
  const mv = ai.models && ai.models.profile === p ? ai.models : null;
  const model = p && ai.view ? ai.view.config.profiles[p].model : '';
  const showAll = aiEl('ai-show-all').checked;
  sel.textContent = '';
  const add = (value, text) => {
    const o = document.createElement('option');
    o.value = value;
    o.textContent = text;
    sel.appendChild(o);
    return o;
  };
  add('', mv && mv.models.length ? 'Choose a model' : 'No models listed yet');
  let shown = false;
  if (mv) {
    for (const m of mv.models) {
      if (!showAll && m.text === false && m.id !== model) continue;
      const label = (m.displayName && m.displayName !== m.id ? `${m.displayName} (${m.id})` : m.id) + (m.recommended ? ' - recommended' : '');
      add(m.id, label);
      if (m.id === model) shown = true;
    }
  }
  // The chosen model stays selected even when it isn't in the list.
  if (model && !shown) add(model, `${model} (not in the list)`);
  sel.value = model;

  const st = aiEl('ai-model-status');
  const parts = [];
  // v2.3.0 (001): what the provider sent, what was kept, and what this list hides, told apart.
  if (mv && mv.fetchedAt) {
    const kept = mv.models.length;
    const hidden = showAll ? 0 : mv.models.filter((m) => m.text === false && m.id !== model).length;
    let s = `${kept} model${kept === 1 ? '' : 's'} listed ${aiAge(mv.ageSecs)}`;
    // Counts cover the pages fetched; what was left out is told apart (corrective pass).
    const pg = mv.pages || 0;
    const left = [];
    if (mv.unusable) left.push(`${mv.unusable} without a usable ID`);
    if (mv.duplicates) left.push(`${mv.duplicates} repeated`);
    if (mv.unexamined) left.push(`${mv.unexamined} not examined after the 2,000-model limit`);
    const from = pg > 1 ? ` in the ${pg} pages fetched` : '';
    if (mv.stop && left.length) s += ` (the provider sent ${mv.received}${from}; left out: ${left.join(', ')})`;
    else if (mv.stop && pg > 1) s += ` (from ${mv.received} entries${from})`;
    else if (!mv.stop) {
      // A list saved before the reason was recorded.
      const dropped = (mv.received || 0) - kept;
      if (dropped > 0) s += ` (the provider sent ${mv.received}; ${dropped} without a usable ID or repeated were left out)`;
    }
    s += '.';
    if (hidden > 0) s += ` ${hidden} not for chat ${hidden === 1 ? 'is' : 'are'} hidden; tick Show all to see ${hidden === 1 ? 'it' : 'them'}.`;
    const only = ' The counts cover only what was fetched.';
    switch (mv.stop) {
      case 'cap': s += ' The list stopped at notepad.md\'s limit of 2,000 models while the provider was still sending new ones.' + only; break;
      case 'pages': s += ` The list stopped after ${pg} pages while the provider still said there were more.` + only; break;
      case 'cursor': s += ' The list stopped because the provider said there were more but its next-page marker was missing, repeated or unusable.' + only; break;
      case 'page_failed': s += ` Page ${pg + 1} of the list failed${mv.pageError ? ` (${mv.pageError.replace(/\.$/, '')})` : ''}; the ${pg === 1 ? 'first page is' : `first ${pg} pages are`} kept.` + only; break;
      case 'hint': s += ' The provider said it has more models than it sent, and documents no way to ask for the rest, so notepad.md does not.' + only; break;
      case 'complete': break;
      default:
        if (mv.truncated) s += ' The list was cut short (the reason was not recorded; refresh to find out).';
        if (mv.moreHint) s += ' The provider said it has more models than it sent, and notepad.md does not ask for the rest.';
    }
    if (mv.truncated || mv.moreHint) s += ' A model not shown can still be entered by hand below.';
    parts.push(s);
  }
  if (mv && mv.lastError) parts.push(`Last refresh failed: ${mv.lastError.message}`);
  if (mv && mv.selection === 'manual') parts.push('This model was entered by hand and is not checked against the list.');
  if (mv && mv.selection === 'unverified' && model) parts.push('The model could not be checked: the list may be incomplete, so it is not marked as unavailable.');
  st.textContent = parts.join(' ');

  const missing = !!(mv && mv.selection === 'missing');
  aiEl('ai-missing-row').hidden = !missing;
  if (missing) aiEl('ai-missing-desc').textContent = `${model} is not in the provider's complete model list for this key. It stays selected; choose another model, or keep it if you know it still works.`;
}

/* The refresh timer runs only while the assistant is on with a provider chosen. */
function aiSyncTimer() {
  const want = !!(ai.view && ai.view.config.enabled && aiProfile());
  if (want && !ai.timer)
    ai.timer = setInterval(() => {
      aiRefresh(false, true);
      aiUsageLoad(); // a new month (rollover) shows without other activity
    }, AI_TICK_MS);
  else if (!want && ai.timer) {
    clearInterval(ai.timer);
    ai.timer = 0;
  }
}

/* ---------- v2.4.1: Keyword Aliases ---------- */

/** The aliases as the rows say (rows with neither a keyword nor an instruction are left out). */
function aiAliasRows() {
  const out = [];
  for (const row of aiEl('ai-alias-list').querySelectorAll('.ai-alias-row')) {
    const keyword = row.querySelector('.ai-alias-kw').value;
    const instruction = row.querySelector('.ai-alias-in').value;
    if (keyword || instruction) out.push({ keyword, instruction });
  }
  return out;
}

let aiAliasSeq = 0;
function aiAliasRow(it) {
  const n = ++aiAliasSeq;
  const row = document.createElement('div');
  row.className = 'ai-alias-row';
  const kw = document.createElement('input');
  kw.type = 'text';
  kw.className = 'ai-alias-kw';
  kw.id = 'ai-alias-kw-' + n;
  kw.maxLength = 64;
  kw.spellcheck = false;
  kw.autocomplete = 'off';
  kw.placeholder = 'Keyword';
  kw.setAttribute('aria-label', 'Keyword');
  kw.value = it.keyword || '';
  const ins = document.createElement('textarea');
  ins.className = 'ai-alias-in';
  ins.id = 'ai-alias-in-' + n;
  ins.rows = 1;
  ins.spellcheck = true;
  ins.placeholder = 'Instruction';
  ins.value = it.instruction || '';
  const rm = document.createElement('button');
  rm.type = 'button';
  rm.className = 'ai-alias-rm';
  rm.textContent = 'Remove';
  const label = () => {
    const k = kw.value.trim();
    ins.setAttribute('aria-label', k ? `Instruction for ${k}` : 'Instruction');
    rm.setAttribute('aria-label', k ? `Remove the alias ${k}` : 'Remove this alias');
  };
  label();
  kw.addEventListener('input', label);
  for (const el of [kw, ins]) el.addEventListener('change', () => aiSave());
  kw.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      aiSave();
    }
  });
  rm.addEventListener('click', () => {
    const rows = [...aiEl('ai-alias-list').querySelectorAll('.ai-alias-row')];
    const at = rows.indexOf(row);
    row.remove();
    const left = aiEl('ai-alias-list').querySelectorAll('.ai-alias-row');
    (left[Math.min(at, left.length - 1)] ? left[Math.min(at, left.length - 1)].querySelector('.ai-alias-kw') : aiEl('ai-alias-add')).focus();
    aiSave();
  });
  row.append(kw, ins, rm);
  return row;
}

/** Shows the saved aliases, unless the rows already say the same (what is being typed, and any
 *  rows not yet filled in, are kept) or a refused change is still being corrected there. */
function aiSyncAliases() {
  const a = (ai.view && ai.view.config.aliases) || { enabled: false, items: [] };
  aiEl('ai-alias-on').checked = !!a.enabled;
  if (ai.aliasPending) return;
  const items = Array.isArray(a.items) ? a.items : [];
  if (JSON.stringify(aiAliasRows()) === JSON.stringify(items.map((x) => ({ keyword: x.keyword, instruction: x.instruction })))) return;
  const list = aiEl('ai-alias-list');
  list.replaceChildren(...items.map(aiAliasRow));
}

/** A refused list stays as typed, with the first problem's field marked (the message says it). */
function aiAliasMark(errors) {
  const list = aiEl('ai-alias-list');
  for (const el of list.querySelectorAll('[aria-invalid]')) el.removeAttribute('aria-invalid');
  const bad = !!(errors && errors.aliases);
  ai.aliasPending = bad;
  if (!bad || typeof akValidate !== 'function') return;
  const rows = [...list.querySelectorAll('.ai-alias-row')].filter((r) => r.querySelector('.ai-alias-kw').value || r.querySelector('.ai-alias-in').value);
  const v = akValidate(aiAliasRows());
  const row = v && rows[Math.min(v.index, rows.length - 1)];
  if (!row) return;
  const el = row.querySelector(v.field === 'keyword' ? '.ai-alias-kw' : '.ai-alias-in');
  el.setAttribute('aria-invalid', 'true');
  el.setAttribute('aria-describedby', 'ai-aliases-err');
}

function aiReadForm() {
  const c = ai.view.config;
  const p = aiProfile();
  const n = aiEl('ai-max-tokens').value.trim();
  const next = {
    ...c,
    profiles: JSON.parse(JSON.stringify(c.profiles)),
    enabled: aiEl('ai-enabled').checked,
    defaultContext: aiEl('ai-context').value,
    writeEnabled: aiEl('ai-write').checked,
    approvalRequired: aiEl('ai-approval').checked,
    webSearch: aiEl('ai-web').checked,
    // Anything that isn't a whole number is sent out of range, so the Rust side refuses it with a message.
    maxOutputTokens: /^\d{1,6}$/.test(n) ? Number(n) : 0,
    historyEnabled: aiEl('ai-history').checked,
    historyRetentionDays: Number(aiEl('ai-retention').value),
    customInstructions: aiEl('ai-instructions').value,
    // Only on or off: the file is set with Choose file… / Create file… (cmd_ai_memory_pick).
    memory: { ...(c.memory || {}), enabled: aiEl('ai-memory-on').checked },
    // v2.4.1: the switch and the rows (rows left wholly blank are not aliases yet).
    aliases: { enabled: aiEl('ai-alias-on').checked, items: aiAliasRows() },
  };
  if (p === 'compatible') next.profiles.compatible.baseUrl = aiEl('ai-baseurl').value.trim();
  return next;
}

/** Saves `next` (or the form). Returns false when nothing was saved. */
async function aiSave(next) {
  if (!ai.view) return false;
  const wanted = next || aiReadForm();
  let res;
  try {
    res = await invoke('cmd_ai_set', { config: wanted, revision: ai.view.revision });
  } catch (e) {
    // Reload first: reloading clears the Settings message, so the error is shown after it.
    if (typeof e === 'string' && e.includes('changed since')) await refreshAiPage();
    aiStatus(typeof e === 'string' ? e : 'The AI settings could not be saved.', true);
    return false;
  }
  const providerChanged = res.view.config.provider !== ai.view.config.provider;
  ai.view = res.view;
  aiChatSync(ai.view.config, ai.view.search);
  const typed = { baseUrl: aiEl('ai-baseurl').value, maxOutputTokens: aiEl('ai-max-tokens').value, customInstructions: aiEl('ai-instructions').value };
  ai.aliasPending = !!(res.errors && res.errors.aliases); // the refused rows stay as typed
  aiSyncForm();
  aiShowErrors(res.errors);
  aiAliasMark(res.errors);
  // Fields with errors keep their typed text, so it can be corrected.
  for (const k of Object.keys(res.errors || {})) {
    const name = aiFieldName(k);
    if (typed[name] !== undefined) aiEl(AI_FIELDS[name].input).value = typed[name];
  }
  aiStatus('');
  // v2.3.0 Stage B: another provider's figure is never shown, even for a moment.
  if (providerChanged) {
    ai.balanceDirty = false;
    ai.balanceEdit = null;
    aiEl('ai-balance-err').hidden = true;
    aiEl('ai-balance').removeAttribute('aria-invalid');
    aiSyncRemaining(ai.usage);
  }
  aiUsageLoad();
  if (providerChanged || !ai.models || ai.models.profile !== aiProfile()) await aiLoadModels();
  return true;
}

/* ---------- usage, cost, limit and prices (Stage 5) ----------
 * Figures come from cmd_ai_usage: notepad.md's own record on this PC (no billing or balance API is
 * called, and nothing goes over the network). An unknown cost is shown as unknown, never as $0. */

const AI_MODEL_RATES = ['input', 'cachedInput', 'output', 'searchPer1k'];
const AI_RATE_INPUTS = { input: 'ai-rate-in', cachedInput: 'ai-rate-cached', output: 'ai-rate-out', searchPer1k: 'ai-rate-search' };

// v2.3.0 corrective: the pair "Enter prices" opened (a refused reply's provider and model). While
// set, the price fields edit that pair only; the chosen provider and model are not changed.
// Cleared when Settings is opened anew, the provider or model is changed, or by the Back button.
const AI_RATE_PROVIDERS = { openai: 'OpenAI', anthropic: 'Anthropic', gemini: 'Google Gemini' };

function aiRateKey() {
  const t = ai.rateTarget;
  if (t && AI_RATE_PROVIDERS[t.provider] && t.model) return { provider: t.provider, model: t.model, target: true };
  const p = aiProfile();
  const model = p && ai.view ? ai.view.config.profiles[p].model : '';
  return p && p !== 'compatible' && model ? { provider: p, model } : null;
}

function aiRateIndex(k) {
  const rates = (ai.view && ai.view.config.rates) || [];
  return k ? rates.findIndex((r) => r.provider === k.provider && r.model.trim().toLowerCase() === k.model.trim().toLowerCase()) : -1;
}

function aiSyncRates() {
  const k = aiRateKey();
  const i = aiRateIndex(k);
  const r = i >= 0 ? ai.view.config.rates[i] : null;
  aiEl('ai-rates-model').textContent = k ? k.model + (k.target ? ' (' + AI_RATE_PROVIDERS[k.provider] + ')' : '') : 'the chosen model';
  aiEl('ai-rates-back').hidden = !(k && k.target);
  for (const f of AI_MODEL_RATES) {
    aiEl(AI_RATE_INPUTS[f]).value = r ? r[f] || '' : '';
    aiEl(AI_RATE_INPUTS[f]).disabled = !k;
  }
  aiEl('ai-rates-save').disabled = !k;
  aiEl('ai-rates-remove').disabled = !r;
  aiEl('ai-rates-note').textContent = !k
    ? aiProfile() === 'compatible'
      ? "Costs aren't estimated for an OpenAI-compatible endpoint: it has no published prices."
      : 'Choose a provider and model first.'
    : (k.target ? 'These are the prices of the model that was refused. The provider and model chosen above are not changed. ' : '') +
      'Dollars per million tokens, from the provider\'s pricing page. They replace the built-in prices for this model' + (r ? ' (in use now).' : '.') + ' Web search is dollars per 1,000 searches (empty: the provider\'s listed price).';
}

async function aiSaveRates(remove) {
  const k = aiRateKey();
  if (!k) return;
  const next = aiReadForm();
  next.rates = (next.rates || []).map((r) => ({ ...r })); // a copy: the shown settings change only when saved
  const i = aiRateIndex(k);
  if (remove) {
    if (i >= 0) next.rates.splice(i, 1);
  } else {
    const r = { provider: k.provider, model: k.model };
    for (const f of AI_MODEL_RATES) r[f] = aiEl(AI_RATE_INPUTS[f]).value.trim().replace(/^\$/, '');
    if (i >= 0) next.rates[i] = r;
    else next.rates.push(r);
  }
  const typed = AI_MODEL_RATES.map((f) => aiEl(AI_RATE_INPUTS[f]).value);
  const ok = await aiSave(next);
  // Prices refused keep their typed text, so they can be corrected.
  if (ok && aiEl('ai-rates-err').hidden === false) AI_MODEL_RATES.forEach((f, j) => (aiEl(AI_RATE_INPUTS[f]).value = typed[j]));
  else if (ok) aiStatus(remove ? 'Built-in prices are used for this model.' : 'Prices saved.');
}

function aiUsd(micro) {
  if (typeof micro !== 'number') return '';
  if (micro === 0) return '$0.00';
  if (micro < 100) return '< $0.0001';
  const d = micro / 1e6;
  return '$' + (d < 0.01 ? d.toFixed(4) : d < 1 ? d.toFixed(3) : d.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 }));
}

/** "$0.42 estimated, 12 requests", with unknown and partly counted requests kept apart, never as $0.
 * Held amounts (version 1 files only) are reservation estimates from an earlier test build: shown
 * as history, never as spend. */
function aiTotalsText(t) {
  if (!t || !t.requests) return 'No requests.';
  const parts = [];
  const known = t.requests - (t.unknown || 0);
  if (known > 0 || !t.unknown) parts.push(aiUsd(t.estimated) + ' estimated' + (t.unknown || t.partial ? ' (at least)' : ''));
  if (t.partial) parts.push(t.partial + ' request' + (t.partial === 1 ? '' : 's') + ' counted from partial usage');
  if (t.unknown) parts.push(t.unknown + ' request' + (t.unknown === 1 ? '' : 's') + ' of unknown cost');
  if (t.held) parts.push(aiUsd(t.held) + ' reserved by an earlier test build for stopped or failed requests (a historical estimate, not a charge)');
  return parts.join('; ') + ' · ' + t.requests + ' request' + (t.requests === 1 ? '' : 's') + '.';
}

const AI_COST_KIND = {
  estimate: 'estimated',
  partial: 'estimated from the usage reported before it stopped (may be incomplete)',
  none: 'not charged (not sent, or a refusal the provider documents as unbilled)',
  held: 'reserved by an earlier test build (a historical estimate, not a charge)',
};
const AI_NO_COST = {
  unknown: "cost unknown (this model's price isn't known)",
  missing: 'cost unknown (the provider reported no usage; it may still have charged)',
};

function aiLastText(r) {
  if (!r) return 'None yet.';
  const when = new Date(r.at).toLocaleString();
  const tok = [];
  if (typeof r.inputTokens === 'number') tok.push(r.inputTokens.toLocaleString() + ' in');
  if (typeof r.cachedInputTokens === 'number' && r.cachedInputTokens) tok.push(r.cachedInputTokens.toLocaleString() + ' cached');
  if (typeof r.outputTokens === 'number') tok.push(r.outputTokens.toLocaleString() + ' out');
  if (typeof r.reasoningTokens === 'number' && r.reasoningTokens) tok.push(r.reasoningTokens.toLocaleString() + ' reasoning');
  if (typeof r.webSearchCalls === 'number' && r.webSearchCalls) tok.push(r.webSearchCalls + ' web search' + (r.webSearchCalls === 1 ? '' : 'es'));
  const cost = typeof r.cost !== 'number' ? AI_NO_COST[r.costKind] || 'cost unknown' : aiUsd(r.cost) + ' ' + (AI_COST_KIND[r.costKind] || 'estimated');
  const bal = r.balance === 'earlier balance' ? ' Not deducted: it started before the balance was last entered.' : '';
  return r.model + (r.web ? ' with web search' : '') + ', ' + when + ': ' + (tok.length ? tok.join(', ') + ' tokens; ' : 'tokens not reported; ') + cost + '.' + bal;
}

const AI_BALANCE_TIP = "This is an estimate, not your provider's actual account balance. Usage outside notepad.md is not included.";
const AI_BALANCE_EXHAUSTED = "Your estimated API balance has been exhausted. Check your provider's billing page and update your balance in Settings.";

/** Why a balance may be incomplete, in words (empty when it isn't). */
function aiBalanceDoubt(b) {
  const why = [];
  if (b.unknown) why.push(b.unknown + ' request' + (b.unknown === 1 ? '' : 's') + ' of unknown cost');
  if (b.partial) why.push(b.partial + ' counted from partial usage');
  if (b.stale) why.push('a request that started before the balance was last entered');
  if (b.degraded) why.push("usage figures that couldn't be saved or read");
  return why.length ? 'May be incomplete: ' + why.join(', ') + '.' : '';
}

/** v2.3.0 Stage B (REF-01, REF-14, REF-15): the status bar's "Estimated usage remaining" for the
 * provider in use, and the panel's exhausted note. Shown only while the AI panel is expanded;
 * collapsing it changes nothing else (requests and accounting go on). Never blocks a send. */
function aiSyncRemaining(u) {
  const el = aiEl('status-ai-remaining');
  const note = aiEl('ai-balance-note');
  if (!el) return;
  const c = ai.view && ai.view.config;
  const b = u && c && c.enabled && u.provider === c.provider && u.balance && u.balance.available ? u.balance : null;
  const open = typeof aiPanelVisible === 'function' && aiPanelVisible();
  if (note) note.hidden = !(b && open && b.exhausted);
  if (!b || !open) {
    el.classList.add('hidden');
    el.textContent = '';
    return;
  }
  const doubt = b.configured && b.uncertain;
  const f = !b.configured
    ? { full: 'Estimated usage remaining: Not configured', short: 'Not configured', min: '$\u2013' }
    : b.exhausted
      ? { full: 'Estimated usage remaining: $0.00 (exhausted)', short: '$0.00 left', min: '$0' }
      : doubt
        ? { full: 'Estimated usage remaining: ~' + b.text + ' (may be incomplete)', short: '~' + b.text + ' left', min: '$?' }
        : { full: 'Estimated usage remaining: ' + b.text, short: b.text + ' left', min: '$' };
  ai.remainingForms = f;
  el.classList.toggle('warn', !!(b.configured && (b.exhausted || doubt)));
  const extra = [];
  if (b.exhausted) extra.push(AI_BALANCE_EXHAUSTED);
  if (doubt) extra.push(aiBalanceDoubt(b));
  if (!b.configured) extra.push('Enter your available API balance in Settings.');
  const label = f.full + '. ' + (extra.length ? extra.join(' ') + ' ' : '') + AI_BALANCE_TIP + ' Click to open the AI settings.';
  el.title = label;
  el.setAttribute('aria-label', label);
  el.classList.remove('hidden');
  aiFitRemaining();
}

/** The status bar's figure, as long as fits: full, then short, then a symbol (the warning colour
 * stays), else none until there is room. It never pushes another status item out: each form is tried until none is pushed outside the bar. */
function aiFitRemaining() {
  const el = aiEl('status-ai-remaining');
  const f = ai.remainingForms;
  if (!el || !f || el.classList.contains('hidden')) return;
  const bar = el.parentElement;
  const items = [...bar.querySelectorAll(':scope > [id^="status-"]')].filter((b) => b !== el);
  // Items outside the bar (buttons and text alike; the character count is the last one).
  const outside = () => {
    const right = bar.getBoundingClientRect().right - 0.5;
    return items.filter((b) => !b.classList.contains('hidden') && b.offsetParent && b.getBoundingClientRect().right > right).length;
  };
  // What is already out without the figure (a very narrow window) is not the figure's doing.
  el.style.display = 'none';
  const before = outside();
  el.style.display = '';
  const fits = () => outside() <= before;
  let form = 'none';
  for (const k of ['full', 'short', 'min']) {
    el.textContent = f[k];
    el.dataset.form = k;
    if (fits()) { form = k; break; }
  }
  if (form === 'none') { el.textContent = f.min; el.dataset.form = 'none'; el.style.display = 'none'; }
  if (ai.sbObserver) ai.sbObserver.takeRecords();
}

/** Refits the figure when the window or anything else in the status bar changes. */
function aiWatchStatusBar() {
  const el = aiEl('status-ai-remaining');
  if (!el || ai.sbObserver) return;
  let queued = false;
  const later = () => {
    if (queued) return;
    queued = true;
    requestAnimationFrame(() => { queued = false; aiFitRemaining(); });
  };
  ai.sbObserver = new MutationObserver((recs) => { if (recs.some((r) => !el.contains(r.target))) later(); });
  ai.sbObserver.observe(el.parentElement, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['class'] });
  window.addEventListener('resize', later);
  el.addEventListener('click', () => {
    openSettings();
    showSettingsTab('ai');
    const u = aiEl('ai-usage');
    if (u) u.scrollIntoView({ block: 'center' });
  });
}

async function aiUsageLoad() {
  // A reply that comes back after a later one is dropped (stale), so the figure never goes back.
  const seq = (ai.usageSeq = (ai.usageSeq || 0) + 1);
  if (!ai.view || !ai.view.config.enabled) return aiSyncRemaining(null);
  let u;
  try {
    u = await invoke('cmd_ai_usage');
  } catch (_) {
    if (seq === ai.usageSeq) aiSyncRemaining(null);
    return;
  }
  if (seq !== ai.usageSeq) return;
  // A result for a provider no longer in use is dropped too (switched while it loaded).
  if (!ai.view || u.provider !== (ai.view.config.provider || '')) return;
  ai.usage = u;
  aiSyncRemaining(u);
  const s = u.summary;
  const b = u.balance || {};
  aiEl('ai-usage-last').textContent = aiLastText(s.last);
  aiEl('ai-usage-today').textContent = aiTotalsText(s.today);
  let month = aiTotalsText(s.month);
  if (s.inFlight) month += ' ' + s.inFlight + ' repl' + (s.inFlight === 1 ? 'y is' : 'ies are') + ' being written.';
  aiEl('ai-usage-month').textContent = month;
  const name = AI_PROVIDERS_TEXT[u.provider] || 'this provider';
  let credit;
  if (!b.available) credit = u.provider === 'compatible' ? "Enter the endpoint's base URL first." : 'Choose a provider first.';
  else if (!b.configured && b.reenter) credit = 'Not configured. The key changed after the balance was entered, so enter the balance again below.';
  else if (!b.configured) credit = 'Not configured. Enter your available API balance below.';
  else {
    credit = b.text + ' of $' + (b.baseline / 1e6).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 }) + ' entered for ' + name + ' (estimate).';
    if (b.exhausted) credit += ' ' + AI_BALANCE_EXHAUSTED;
    const d = aiBalanceDoubt(b);
    if (d) credit += ' ' + d;
    if (u.provider === 'compatible') credit += " Costs aren't estimated for this endpoint, so nothing is deducted.";
  }
  aiEl('ai-usage-credit').textContent = credit;
  aiEl('ai-usage-credit').title = AI_BALANCE_TIP;
  aiEl('ai-balance').disabled = !b.available;
  aiEl('ai-balance-for').textContent = b.available ? 'For ' + name + (u.provider === 'compatible' ? ' at this endpoint' : '') + '. Each provider has its own balance; changing the model keeps it.' : 'Each provider has its own balance.';
  // The field shows the amount entered, unless it is being typed in. v2.3.0 Stage C: while nothing
  // has been typed, a field in focus follows the account too (so an edit starts from what's shown).
  if (!ai.balanceDirty) {
    const want = b.configured ? (b.baseline / 1e6).toFixed(2) : '';
    if (aiEl('ai-balance').value !== want) aiEl('ai-balance').value = want;
    ai.balanceShown = want;
    if (ai.balanceEdit) ai.balanceEdit = { rev: u.balanceRev || '', provider: u.provider };
  }
  const warn = [];
  if (s.damaged) warn.push("The usage file couldn't be read, so these figures are incomplete. Choose Clear usage history to start a new file (the unreadable one is kept beside it).");
  else if (s.incomplete) warn.push("This month's figures are incomplete (the usage file couldn't be read earlier).");
  if (s.writeFailed) warn.push("The latest figures couldn't be saved. They'll be saved with the next change.");
  aiEl('ai-usage-warn').textContent = warn.join(' ');
  aiEl('ai-usage-warn').hidden = !warn.length;
  const price = [];
  if (!u.provider) price.push('Choose a provider to see costs.');
  else if (u.provider === 'compatible') price.push("Costs aren't estimated for an OpenAI-compatible endpoint (no published prices).");
  else if (!u.priced) price.push("This model's price isn't known: its cost shows as unknown, and your messages are still sent. Enter its prices below.");
  if (u.provider && u.provider !== 'compatible') price.push('Built-in prices were checked on ' + s.pricingChecked + (s.pricingStale ? ', more than 60 days ago: they may be out of date. Check the pricing page.' : '; providers change them, so check the pricing page.'));
  if (s.migratedFrom === 1) price.push('Usage recorded by an earlier test build is kept as history and isn\u2019t deducted from any balance.');
  aiEl('ai-usage-pricing').textContent = price.join(' ');
  aiEl('ai-usage-billing').hidden = !u.dashboard;
  aiEl('ai-usage-prices').hidden = !u.pricingPage;
  aiSharedShow(u);
}

/* ---------------- v2.4.0 shared balance (opt-in) ---------------- */

function aiWhen(ms) {
  if (!ms) return 'Never.';
  const secs = Math.max(0, Math.round((Date.now() - ms) / 1000));
  return new Date(ms).toLocaleString() + ' (' + aiAge(secs) + ')';
}

function aiSharedEstimate(sh) {
  const f = sh.figures;
  if (!f) return 'Not merged yet.';
  if (!f.opened) return 'No opening balance found yet.';
  const doubt = sh.messages.length || f.unknown || f.partial || sh.stale;
  const amt = f.balance < 0 ? '-' + aiUsd(-f.balance) : aiUsd(f.balance);
  return (doubt ? '~' : '') + amt + ' (estimate from ' + f.records + ' record' + (f.records === 1 ? '' : 's') + (doubt ? '; may be incomplete' : '') + ').';
}

/** Shows the shared account part of cmd_ai_usage. */
function aiSharedShow(u) {
  const sh = u && u.shared;
  if (!sh) return;
  ai.shared = sh;
  const mode = sh.mode;
  aiEl('ai-shared-mode').textContent = mode === 'shared' ? 'Shared through a folder.' : mode === 'paused' ? 'Paused: the key changed since this PC joined.' : 'This PC only (local).';
  aiEl('ai-shared-account').textContent = sh.account || 'None.';
  aiEl('ai-shared-folder').textContent = sh.folder || 'None.';
  aiEl('ai-shared-estimate').textContent = mode === 'local' ? 'None.' : aiSharedEstimate(sh);
  aiEl('ai-shared-merge').textContent = mode === 'local' ? 'Never.' : aiWhen(sh.lastMerge) + (sh.syncing ? ' Merging now…' : '') + (sh.stale ? ' Older than a day.' : '');
  let pend = sh.outbox ? sh.outbox + ' record' + (sh.outbox === 1 ? '' : 's') + ' queued on this PC.' : 'None.';
  if (sh.outboxFull) pend += ' The queue is full: new records are counted as lost until the folder is available again.';
  else if (sh.outboxWarn) pend += ' The queue is getting long.';
  aiEl('ai-shared-pending').textContent = pend;
  const warn = sh.messages.slice();
  if (sh.error) warn.unshift(sh.error);
  aiEl('ai-shared-warn').textContent = warn.join(' ');
  aiEl('ai-shared-warn').hidden = !warn.length;
  aiEl('ai-shared-notice').textContent = sh.notice || '';
  aiEl('ai-shared-notice').hidden = !sh.notice;
  // The rotation suggestion is a notice the owner can dismiss (per account, on this PC).
  aiEl('ai-shared-rotate-notice').hidden = !(mode === 'shared' && sh.nearLimit && localStorage.getItem('notepadmd.aiSharedRotateDismissed') !== sh.account);
  const avail = !!(u.balance && u.balance.available);
  // In shared mode the balance comes from the shared account (top-up or Set balance change it).
  if (mode === 'shared') {
    aiEl('ai-balance').disabled = true;
    aiEl('ai-balance-for').textContent = 'This profile uses the shared balance below; Use local balance to enter one for this PC only.';
  }
  aiEl('ai-shared-local').hidden = mode !== 'local' || !avail;
  aiEl('ai-shared-linked').hidden = mode !== 'shared';
  aiEl('ai-shared-paused').hidden = mode !== 'paused';
  for (const id of ['ai-shared-topup', 'ai-shared-correct', 'ai-shared-refresh', 'ai-shared-export', 'ai-shared-rotate', 'ai-shared-leave', 'ai-shared-confirm', 'ai-shared-leave2']) aiEl(id).disabled = !!ai.sharedBusy;
  aiSharedPickSync();
  // While a merge runs, the figures follow it (only while Settings is open).
  clearTimeout(ai.sharedPoll);
  if (sh.syncing && !settingsEl.classList.contains('hidden')) ai.sharedPoll = setTimeout(aiUsageLoad, 1500);
  // Opening Settings merges once (no work while idle otherwise).
  if (mode === 'shared' && !ai.sharedRefreshed && !ai.sharedBusy) {
    ai.sharedRefreshed = true;
    aiShared('refresh', {}, true);
  }
}

function aiSharedPickSync() {
  const f = ai.sharedPick || '';
  aiEl('ai-shared-pick-desc').textContent = f || 'Not chosen.';
  const sel = aiEl('ai-shared-join-id');
  const ids = ai.sharedIds || [];
  sel.textContent = '';
  if (!ids.length) sel.append(new Option(f ? 'No accounts found' : 'Choose a folder first', ''));
  for (const id of ids) sel.append(new Option(id, id));
  sel.disabled = !ids.length || !!ai.sharedBusy;
  aiEl('ai-shared-join').disabled = !ids.length || !!ai.sharedBusy;
  aiEl('ai-shared-create').disabled = !f || !!ai.sharedBusy;
  aiEl('ai-shared-pick').disabled = !!ai.sharedBusy;
}

async function aiSharedPick() {
  let picked;
  try {
    picked = await dialogApi.open({ directory: true, multiple: false, title: 'Choose the shared balance folder' });
  } catch (_) {
    return;
  }
  if (!picked || Array.isArray(picked)) return;
  ai.sharedPick = String(picked);
  ai.sharedIds = [];
  aiSharedErr('');
  try {
    ai.sharedIds = await invoke('cmd_ai_shared_accounts', { folder: ai.sharedPick });
  } catch (e) {
    ai.sharedPick = '';
    aiSharedErr(String(e));
  }
  aiSharedPickSync();
}

function aiSharedErr(text) {
  aiEl('ai-shared-err').textContent = text || '';
  aiEl('ai-shared-err').hidden = !text;
}

/** One shared account action at a time; the result is the whole usage view. */
async function aiShared(action, args, quiet) {
  if (ai.sharedBusy) return;
  const u = ai.usage;
  const p = aiProfile();
  if (!u || u.provider !== p) return;
  ai.sharedBusy = true;
  if (!quiet) aiSharedErr('');
  aiSharedShow(u);
  try {
    const v = await invoke('cmd_ai_shared', Object.assign({ profile: p, action, expected: u.balanceRev || '' }, args || {}));
    if (!quiet) {
      aiEl('ai-shared-amount').value = '';
      aiEl('ai-shared-open').value = '';
    }
    if (action === 'create' || action === 'join') {
      ai.sharedPick = '';
      ai.sharedIds = [];
    }
    ai.sharedBusy = false;
    ai.usageSeq = (ai.usageSeq || 0) + 1;
    if (ai.view && v.provider === (ai.view.config.provider || '')) {
      ai.usage = v;
      aiSyncRemaining(v);
    }
    aiUsageLoad();
  } catch (e) {
    ai.sharedBusy = false;
    if (!quiet) aiSharedErr(String(e));
    aiUsageLoad();
  }
}

async function aiSharedCorrect() {
  const sh = ai.shared;
  const amount = aiEl('ai-shared-amount').value.trim();
  if (!amount) return aiSharedErr('Enter the balance shown by the provider.');
  const ok = await dialogApi.ask('Set the shared balance to $' + amount + '?\n\nThis replaces every record merged so far, including spending from the other PCs that reached this folder. Spending that hasn’t reached it yet still counts afterwards.', { title: 'Set shared balance', kind: 'warning' });
  if (ok) aiShared('correct', { amount, head: (sh && sh.figures && sh.figures.head) || '' });
}

async function aiSharedRotate() {
  const sh = ai.shared;
  const ok = await dialogApi.ask('Start a new shared account carrying the current balance?\n\nThe old records stay in the folder. Other PCs have to join the new account.', { title: 'Start new account', kind: 'warning' });
  if (ok) aiShared('rotate', { head: (sh && sh.figures && sh.figures.head) || '' });
}

async function aiSharedExport() {
  let picked;
  try {
    picked = await dialogApi.open({ directory: true, multiple: false, title: 'Export queued records to a folder' });
  } catch (_) {
    return;
  }
  if (picked && !Array.isArray(picked)) aiShared('export', { folder: String(picked) });
}

const AI_PROVIDERS_TEXT = { openai: 'OpenAI', anthropic: 'Anthropic', gemini: 'Google Gemini', compatible: 'the OpenAI-compatible endpoint' };

/** Enters (or, empty, clears) the provider's available API balance: a new starting point, so
 * nothing used before it is deducted again. Kept with the usage records, not the settings. */
/** v2.3.0 Stage C: the account the field is showing, taken when editing begins (focus or the
 * first keystroke). The save is checked against it by the backend. */
function aiBalanceBegin() {
  if (ai.balanceEdit) return;
  const u = ai.usage;
  const p = aiProfile();
  ai.balanceEdit = u && u.provider === p ? { rev: u.balanceRev || '', provider: p } : { rev: '', provider: p };
}

/** Enters (or, empty, clears) the provider's available API balance: a new starting point, so
 * nothing used before it is deducted again. Kept with the usage records, not the settings.
 * One save at a time, and only for an edit not yet saved (Enter and the blur that follows it
 * don't save twice). Bound to the account shown when editing began: if the endpoint or key has
 * changed since, nothing is saved and the field shows the current account again. */
async function aiBalanceSave() {
  const p = aiProfile();
  const input = aiEl('ai-balance');
  const err = aiEl('ai-balance-err');
  const amount = input.value.trim();
  if (!p || input.disabled || ai.balanceSaving) return;
  if (!ai.balanceDirty && amount === (ai.balanceShown || '')) return;
  aiBalanceBegin();
  const edit = ai.balanceEdit;
  const typed = ai.balanceTyped || 0;
  ai.balanceSaving = true;
  let u;
  try {
    u = await invoke('cmd_ai_balance_set', { profile: p, amount, expected: edit.provider === p ? edit.rev : '' });
  } catch (e) {
    ai.balanceSaving = false;
    // Another provider chosen meanwhile: its form isn't touched.
    if (!ai.view || ai.view.config.provider !== edit.provider) return;
    const msg = typeof e === 'string' ? e : 'The balance could not be saved.';
    err.textContent = msg;
    err.hidden = false;
    input.setAttribute('aria-invalid', 'true');
    if (/changed while you were editing/.test(msg)) {
      // Stale form: the amount is dropped (never saved for the account now shown).
      ai.balanceDirty = false;
      ai.balanceEdit = null;
      await aiUsageLoad();
    }
    return;
  }
  ai.balanceSaving = false;
  if (!ai.view || ai.view.config.provider !== edit.provider || u.provider !== edit.provider) return aiUsageLoad();
  err.hidden = true;
  input.removeAttribute('aria-invalid');
  // Typing that went on during the save stays an edit of its own.
  if ((ai.balanceTyped || 0) === typed) {
    ai.balanceDirty = false;
    ai.balanceShown = input.value.trim();
    ai.balanceEdit = null;
    if (document.activeElement === input) input.blur();
  }
  aiStatus(amount ? 'Balance saved.' : 'Balance cleared.');
  await aiUsageLoad();
}

async function aiUsageReset() {
  const ok = await dialogApi.ask(
    'This clears the usage history notepad.md has recorded: the recent requests and the daily and monthly figures.\n\nYour API balances stay as they are, and replies being written are still counted.\n\nThis can\u2019t be undone. Your provider\u2019s own billing page is not affected.',
    { title: 'Clear Usage History', kind: 'warning', okLabel: 'Clear', cancelLabel: 'Cancel' }
  );
  if (!ok) return;
  try {
    await invoke('cmd_ai_usage_reset');
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The usage history could not be cleared.', true);
    return;
  }
  aiStatus('Usage history cleared.');
  await aiUsageLoad();
}

async function aiLoadModels() {
  const p = aiProfile();
  ai.models = null;
  if (p && ai.view.config.enabled) {
    try {
      ai.models = await invoke('cmd_ai_models', { profile: p });
    } catch (_) {
      ai.models = null;
    }
  }
  aiSyncModels();
}

async function aiSelectModel(id, manual) {
  const p = aiProfile();
  if (!p) return;
  ai.rateTarget = null;
  const next = aiReadForm();
  next.profiles[p].model = id;
  next.profiles[p].modelManual = manual;
  if (await aiSave(next)) await aiLoadModels();
}

async function aiSaveKey() {
  const p = aiProfile();
  const input = aiEl('ai-key');
  const key = input.value.trim();
  if (!p || !key) return;
  // Save any base URL change first, so the key is bound to the address shown.
  if (p === 'compatible' && !(await aiSave())) return;
  input.value = '';
  try {
    ai.view = await invoke('cmd_ai_key_set', { profile: p, key });
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The key could not be saved.', true);
    // The key may have been saved even so (a later write failed): show what is true now.
    await aiKeyRefresh();
    return;
  }
  aiSyncForm();
  aiStatus('Key saved.');
  aiUsageLoad();
  await aiLoadModels();
}

async function aiClearKey() {
  const p = aiProfile();
  if (!p) return;
  try {
    ai.view = await invoke('cmd_ai_key_clear', { profile: p });
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The key could not be removed.', true);
    await aiKeyRefresh();
    return;
  }
  aiSyncForm();
  aiStatus('Key removed.');
  aiUsageLoad();
  await aiLoadModels();
}

/** After a key change that reported an error: the key status and balance as they are now. */
async function aiKeyRefresh() {
  try {
    ai.view = await invoke('cmd_ai_get');
  } catch (_) {
    return;
  }
  aiChatSync(ai.view.config, ai.view.search);
  aiSyncForm();
  aiUsageLoad();
}

/** Refresh: `force` from the button; the timer passes false (only when due) and `quiet`. */
async function aiRefresh(force, quiet) {
  const p = aiProfile();
  if (!p || ai.busy || !ai.view || !ai.view.config.enabled) return;
  ai.busy = true;
  aiEl('ai-refresh').disabled = true;
  if (!quiet) aiStatus('Loading the model list...');
  let mv;
  try {
    mv = await invoke('cmd_ai_refresh_models', { profile: p, force });
  } catch (e) {
    if (!quiet) aiStatus(typeof e === 'string' ? e : 'The model list could not be loaded.', true);
    return;
  } finally {
    ai.busy = false;
    aiEl('ai-refresh').disabled = false;
  }
  if (aiProfile() !== p) return;
  ai.models = mv;
  aiSyncModels();
  if (quiet) return;
  if (mv.error && mv.error.manualOnly) aiStatus('This endpoint does not list its models. Enter the model ID by hand.');
  else if (mv.error) aiStatus(mv.error.message, true);
  else aiStatus('');
}

async function aiTest() {
  const p = aiProfile();
  if (!p || ai.busy) return;
  if (!(await aiSave())) return;
  ai.busy = true;
  aiEl('ai-test').disabled = true;
  aiStatus('Testing...');
  let r;
  try {
    r = await invoke('cmd_ai_test_connection', { profile: p });
  } catch (e) {
    r = { ok: false, message: typeof e === 'string' ? e : 'The connection test failed.' };
  } finally {
    ai.busy = false;
    aiEl('ai-test').disabled = false;
  }
  if (r.models && aiProfile() === p) {
    ai.models = r.models;
    aiSyncModels();
  }
  aiStatus(r.message, !r.ok);
}

/** v2.3.0 (001): opens Settings at the prices of the provider and model a reply was refused for
 * (`target`), whatever is chosen now. Nothing else in the settings changes. */
function aiOpenRates(target) {
  if (!target || !AI_RATE_PROVIDERS[target.provider] || !target.model) return;
  ai.rateTarget = { provider: target.provider, model: target.model };
  ai.rateOpening = true;
  openSettings();
  showSettingsTab('ai');
  aiSyncRates();
  const f = aiEl('ai-rate-in');
  f.scrollIntoView({ block: 'center' });
  f.focus();
}

/* ---------- v2.4.0 Stage 3: memory ----------
 * One Markdown file the user chose (anywhere). Settings keeps only where it is and its identity;
 * its text is read (saved contents only) when a message is prepared, and shown in the preview. */

function aiMemoryCfg() {
  return (ai.view && ai.view.config && ai.view.config.memory) || { enabled: false, path: '' };
}

function aiSyncMemory() {
  const m = aiMemoryCfg();
  const has = !!m.path;
  aiEl('ai-memory-on').checked = !!m.enabled && has;
  aiEl('ai-memory-on').disabled = !has;
  aiEl('ai-memory-path').textContent = has ? m.path : 'None chosen';
  aiEl('ai-memory-path').title = has ? m.path : '';
  for (const id of ['ai-memory-open', 'ai-memory-reload', 'ai-memory-clear']) aiEl(id).disabled = !has;
  aiMemoryShow(ai.memoryStatus && ai.memoryStatus.path === m.path ? ai.memoryStatus : null);
}

function aiMemoryShow(st) {
  const el = aiEl('ai-memory-status');
  const m = aiMemoryCfg();
  el.classList.remove('error');
  if (!m.path) {
    el.textContent = 'No memory file. Choose an existing Markdown file, or create one.';
    return;
  }
  if (!st) {
    el.textContent = 'Checking the file…';
    return;
  }
  if (st.state !== 'ready') {
    el.textContent = st.message;
    el.classList.add('error');
    return;
  }
  const kb = st.bytes < 1024 ? st.bytes + ' bytes' : (st.bytes / 1024).toFixed(1) + ' KB';
  const shape = st.structured ? (st.core ? 'Core and ' : 'no Core section, ') + st.sections + ' other section' + (st.sections === 1 ? '' : 's') : 'no Core or Extended headings: the parts that match a message are sent';
  el.textContent = (m.enabled ? 'In use. ' : 'Off. ') + 'Saved file: ' + kb + ', about ' + st.tokens + ' tokens; ' + shape + '.';
}

async function aiMemoryStatus() {
  if (!aiMemoryCfg().path) {
    ai.memoryStatus = null;
    return aiSyncMemory();
  }
  try {
    ai.memoryStatus = await invoke('cmd_ai_memory_status');
  } catch (e) {
    ai.memoryStatus = null;
    aiStatus(typeof e === 'string' ? e : 'The memory file could not be checked.', true);
  }
  aiSyncMemory();
}

/** After a change to the file or its setting: the preview is prepared again (a preparation made
 *  from the earlier file is refused at Send anyway). */
function aiMemoryChanged() {
  if (typeof acCtxSchedule === 'function') acCtxSchedule();
}

async function aiMemoryPick(create) {
  if (!ai.view) return;
  let r;
  try {
    r = await invoke('cmd_ai_memory_pick', { create, revision: ai.view.revision });
  } catch (e) {
    if (typeof e === 'string' && e.includes('changed since')) await refreshAiPage();
    return aiStatus(typeof e === 'string' ? e : 'The memory file could not be set.', true);
  }
  if (!r) return; // cancelled
  ai.view = r.view;
  ai.memoryStatus = r.status;
  aiChatSync(ai.view.config, ai.view.search);
  aiStatus('');
  aiSyncForm();
  aiMemoryChanged();
}

async function aiMemoryClear() {
  if (!ai.view) return;
  try {
    const r = await invoke('cmd_ai_memory_clear', { revision: ai.view.revision });
    ai.view = r.view;
    ai.memoryStatus = null;
  } catch (e) {
    if (typeof e === 'string' && e.includes('changed since')) await refreshAiPage();
    return aiStatus(typeof e === 'string' ? e : 'The memory file could not be forgotten.', true);
  }
  aiChatSync(ai.view.config, ai.view.search);
  aiStatus('');
  aiSyncForm();
  aiMemoryChanged();
}

async function refreshAiPage() {
  // Opening Settings anew shows the chosen model's prices, unless "Enter prices" is opening it.
  if (settingsEl.classList.contains('hidden') && !ai.rateOpening) ai.rateTarget = null;
  ai.rateOpening = false;
  try {
    ai.view = await invoke('cmd_ai_get');
  } catch (_) {
    return;
  }
  aiChatSync(ai.view.config, ai.view.search);
  ai.keyFor = ''; // reopening Settings starts with an empty key field
  aiShowErrors(null);
  aiStatus('');
  ai.sharedRefreshed = false;
  aiSharedErr('');
  ai.aliasPending = false; // reopened or reset: the saved aliases are shown
  aiSyncForm();
  aiAliasMark(null);
  aiUsageLoad();
  aiMemoryStatus();
  await aiLoadModels();
}

async function resetAi() {
  if (ai.busy && aiProfile()) invoke('cmd_ai_cancel', { profile: aiProfile() }).catch(() => {});
  try {
    ai.view = await invoke('cmd_ai_reset');
    aiChatSync(ai.view.config, ai.view.search);
  } catch (e) {
    await refreshAiPage();
    aiStatus(typeof e === 'string' ? e : 'The AI settings could not be reset.', true);
    return;
  }
  ai.models = null;
  ai.keyFor = '';
  aiEl('ai-key').value = '';
  aiShowErrors(null);
  aiStatus('');
  ai.aliasPending = false; // reopened or reset: the saved aliases are shown
  aiSyncForm();
  aiAliasMark(null);
}

function wireAi() {
  aiEl('ai-enabled').addEventListener('change', () => aiSave());
  aiEl('ai-provider').addEventListener('change', () => {
    ai.rateTarget = null;
    const next = aiReadForm();
    next.provider = aiEl('ai-provider').value;
    aiSave(next);
  });
  for (const id of ['ai-context', 'ai-write', 'ai-approval', 'ai-web', 'ai-history', 'ai-retention']) aiEl(id).addEventListener('change', () => aiSave());
  aiEl('ai-memory-on').addEventListener('change', async () => {
    await aiSave();
    aiMemoryStatus();
    aiMemoryChanged();
  });
  aiEl('ai-alias-on').addEventListener('change', () => aiSave());
  aiEl('ai-alias-add').addEventListener('click', () => {
    const row = aiAliasRow({});
    aiEl('ai-alias-list').appendChild(row);
    row.querySelector('.ai-alias-kw').focus();
  });
  aiEl('ai-memory-pick').addEventListener('click', () => aiMemoryPick(false));
  aiEl('ai-memory-create').addEventListener('click', () => aiMemoryPick(true));
  aiEl('ai-memory-reload').addEventListener('click', () => {
    aiMemoryStatus();
    aiMemoryChanged();
  });
  aiEl('ai-memory-clear').addEventListener('click', aiMemoryClear);
  aiEl('ai-memory-open').addEventListener('click', () => {
    const m = aiMemoryCfg();
    if (!m.path) return;
    if (typeof closeSettings === 'function') closeSettings();
    openPath(m.path);
  });
  // Text fields save when you leave them (or press Enter), not on every keystroke.
  for (const id of ['ai-baseurl', 'ai-max-tokens', 'ai-instructions']) aiEl(id).addEventListener('change', () => aiSave());
  for (const id of ['ai-baseurl', 'ai-max-tokens']) {
    aiEl(id).addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        e.preventDefault();
        aiSave();
      }
    });
  }
  aiEl('ai-key').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      aiSaveKey();
    }
  });
  aiEl('ai-key-save').addEventListener('click', aiSaveKey);
  aiEl('ai-key-clear').addEventListener('click', aiClearKey);
  aiEl('ai-model').addEventListener('change', () => {
    const id = aiEl('ai-model').value;
    const p = aiProfile();
    // Re-choosing the model already chosen (shown as "not in the list") changes nothing.
    if (p && id === ai.view.config.profiles[p].model) return;
    aiSelectModel(id, false);
  });
  aiEl('ai-show-all').addEventListener('change', aiSyncModels);
  aiEl('ai-model-use').addEventListener('click', () => {
    const id = aiEl('ai-model-manual').value.trim();
    if (id) aiSelectModel(id, true);
  });
  aiEl('ai-model-manual').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      aiEl('ai-model-use').click();
    }
  });
  aiEl('ai-keep').addEventListener('click', () => {
    const p = aiProfile();
    if (p) aiSelectModel(ai.view.config.profiles[p].model, true);
  });
  aiEl('ai-refresh').addEventListener('click', () => aiRefresh(true, false));
  aiEl('ai-balance').addEventListener('change', aiBalanceSave);
  aiEl('ai-balance').addEventListener('focus', aiBalanceBegin);
  aiEl('ai-balance').addEventListener('input', () => {
    aiBalanceBegin();
    ai.balanceDirty = true;
    ai.balanceTyped = (ai.balanceTyped || 0) + 1;
  });
  aiEl('ai-balance').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      aiBalanceSave();
    }
  });
  aiEl('ai-rates-save').addEventListener('click', () => aiSaveRates(false));
  aiEl('ai-rates-remove').addEventListener('click', () => aiSaveRates(true));
  aiWatchStatusBar();
  aiEl('ai-rates-back').addEventListener('click', () => {
    ai.rateTarget = null;
    aiSyncRates();
    aiEl('ai-rate-in').focus();
  });
  aiEl('ai-usage-reset').addEventListener('click', aiUsageReset);
  aiEl('ai-shared-pick').addEventListener('click', aiSharedPick);
  aiEl('ai-shared-join').addEventListener('click', () => {
    const account = aiEl('ai-shared-join-id').value;
    if (account && ai.sharedPick) aiShared('join', { folder: ai.sharedPick, account });
  });
  aiEl('ai-shared-create').addEventListener('click', () => {
    const amount = aiEl('ai-shared-open').value.trim();
    if (!amount) return aiSharedErr("Enter the account's opening balance.");
    if (ai.sharedPick) aiShared('create', { folder: ai.sharedPick, amount });
  });
  aiEl('ai-shared-topup').addEventListener('click', () => {
    const amount = aiEl('ai-shared-amount').value.trim();
    if (!amount) return aiSharedErr('Enter the top-up amount.');
    aiShared('topup', { amount });
  });
  aiEl('ai-shared-correct').addEventListener('click', aiSharedCorrect);
  aiEl('ai-shared-refresh').addEventListener('click', () => aiShared('refresh'));
  aiEl('ai-shared-export').addEventListener('click', aiSharedExport);
  aiEl('ai-shared-rotate-dismiss').addEventListener('click', () => {
    if (ai.shared && ai.shared.account) localStorage.setItem('notepadmd.aiSharedRotateDismissed', ai.shared.account);
    aiEl('ai-shared-rotate-notice').hidden = true;
  });
  aiEl('ai-shared-rotate').addEventListener('click', aiSharedRotate);
  aiEl('ai-shared-leave').addEventListener('click', () => aiShared('leave'));
  aiEl('ai-shared-leave2').addEventListener('click', () => aiShared('leave'));
  aiEl('ai-shared-confirm').addEventListener('click', () => aiShared('confirm'));
  // Official pages only (from the Rust side), opened in the system browser.
  aiEl('ai-usage-billing').addEventListener('click', () => ai.usage && ai.usage.dashboard && invoke('cmd_open_url', { url: ai.usage.dashboard }).catch(() => {}));
  aiEl('ai-usage-prices').addEventListener('click', () => ai.usage && ai.usage.pricingPage && invoke('cmd_open_url', { url: ai.usage.pricingPage }).catch(() => {}));
  aiEl('ai-test').addEventListener('click', aiTest);
}

/* Called once from init(). Reads only whether the assistant is on: no model list, no network.
 * When it is on, the refresh timer starts; its first look is AI_TICK_MS from now. */
async function initAi() {
  wireAi();
  // v2.3.0 (004): coming back to the window refreshes the remaining estimate (rollover, other changes).
  window.addEventListener('focus', () => ai.view && ai.view.config.enabled && aiUsageLoad());
  let on = false;
  try {
    on = await invoke('cmd_ai_enabled');
  } catch (_) {
    aiChatSync(null);
    return;
  }
  if (on) await refreshAiPage();
  else aiChatSync(null);
}
