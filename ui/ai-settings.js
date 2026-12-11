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
  spendLimit: { input: 'ai-limit', err: 'ai-limit-err' },
  rates: { input: 'ai-rate-in', err: 'ai-rates-err' },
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
  const el = aiEl('ai-status');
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
  aiEl('ai-limit-on').checked = !!c.spendLimitEnabled;
  aiEl('ai-limit').value = c.spendLimit || '';
  aiSyncRates();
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
  if (mv && mv.fetchedAt) parts.push(`${mv.models.length} models, listed ${aiAge(mv.ageSecs)}${mv.truncated ? ' (the list was cut short)' : ''}.`);
  if (mv && mv.lastError) parts.push(`Last refresh failed: ${mv.lastError.message}`);
  if (mv && mv.selection === 'manual') parts.push('This model was entered by hand and is not checked against the list.');
  if (mv && mv.selection === 'unverified' && model) parts.push('The model could not be checked against a full list yet.');
  st.textContent = parts.join(' ');

  const missing = !!(mv && mv.selection === 'missing');
  aiEl('ai-missing-row').hidden = !missing;
  if (missing) aiEl('ai-missing-desc').textContent = `${model} is no longer listed by the provider. It stays selected; choose another model, or keep it if you know it still works.`;
}

/* The refresh timer runs only while the assistant is on with a provider chosen. */
function aiSyncTimer() {
  const want = !!(ai.view && ai.view.config.enabled && aiProfile());
  if (want && !ai.timer) ai.timer = setInterval(() => aiRefresh(false, true), AI_TICK_MS);
  else if (!want && ai.timer) {
    clearInterval(ai.timer);
    ai.timer = 0;
  }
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
    spendLimitEnabled: aiEl('ai-limit-on').checked,
    spendLimit: aiEl('ai-limit').value.trim(),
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
    aiStatus(typeof e === 'string' ? e : 'The AI settings could not be saved.', true);
    if (typeof e === 'string' && e.includes('changed since')) await refreshAiPage();
    return false;
  }
  const providerChanged = res.view.config.provider !== ai.view.config.provider;
  ai.view = res.view;
  aiChatSync(ai.view.config, ai.view.search);
  const typed = { baseUrl: aiEl('ai-baseurl').value, maxOutputTokens: aiEl('ai-max-tokens').value, customInstructions: aiEl('ai-instructions').value, spendLimit: aiEl('ai-limit').value };
  aiSyncForm();
  aiShowErrors(res.errors);
  // Fields with errors keep their typed text, so it can be corrected.
  for (const k of Object.keys(res.errors || {})) {
    const name = aiFieldName(k);
    if (typed[name] !== undefined) aiEl(AI_FIELDS[name].input).value = typed[name];
  }
  aiStatus('');
  aiUsageLoad();
  if (providerChanged || !ai.models || ai.models.profile !== aiProfile()) await aiLoadModels();
  return true;
}

/* ---------- usage, cost, limit and prices (Stage 5) ----------
 * Figures come from cmd_ai_usage: notepad.md's own record on this PC (no billing or balance API is
 * called, and nothing goes over the network). An unknown cost is shown as unknown, never as $0. */

const AI_MODEL_RATES = ['input', 'cachedInput', 'output', 'searchPer1k'];
const AI_RATE_INPUTS = { input: 'ai-rate-in', cachedInput: 'ai-rate-cached', output: 'ai-rate-out', searchPer1k: 'ai-rate-search' };

function aiRateKey() {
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
  aiEl('ai-rates-model').textContent = k ? k.model : 'the chosen model';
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
    : 'Dollars per million tokens, from the provider\'s pricing page. They replace the built-in prices for this model' + (r ? ' (in use now).' : '.') + ' Web search is dollars per 1,000 searches (empty: the provider\'s listed price).';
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

/** "$0.42 estimated, 12 requests" with held and unknown amounts kept apart, never as $0. */
function aiTotalsText(t) {
  if (!t || !t.requests) return 'No requests.';
  const parts = [];
  const known = t.requests - (t.unknown || 0);
  if (known > 0 || !t.unknown) parts.push(aiUsd(t.estimated + t.held) + ' estimated' + (t.unknown ? ' (at least)' : ''));
  if (t.held) parts.push('of which ' + aiUsd(t.held) + ' is the reserved estimate for stopped, failed or interrupted requests that may have been charged (actual cost unknown; counted toward the monthly limit)');
  if (t.unknown) parts.push(t.unknown + ' request' + (t.unknown === 1 ? '' : 's') + ' of unknown cost');
  return parts.join('; ') + ' · ' + t.requests + ' request' + (t.requests === 1 ? '' : 's') + '.';
}

const AI_COST_KIND = { estimate: 'estimated', held: 'reserved estimate (actual cost unknown; counted toward the monthly limit)', unknown: 'unknown', none: 'not charged (not sent, or refused before any work)' };

function aiLastText(r) {
  if (!r) return 'None yet.';
  const when = new Date(r.at).toLocaleString();
  const tok = [];
  if (typeof r.inputTokens === 'number') tok.push(r.inputTokens.toLocaleString() + ' in');
  if (typeof r.cachedInputTokens === 'number' && r.cachedInputTokens) tok.push(r.cachedInputTokens.toLocaleString() + ' cached');
  if (typeof r.outputTokens === 'number') tok.push(r.outputTokens.toLocaleString() + ' out');
  if (typeof r.reasoningTokens === 'number' && r.reasoningTokens) tok.push(r.reasoningTokens.toLocaleString() + ' reasoning');
  if (typeof r.webSearchCalls === 'number' && r.webSearchCalls) tok.push(r.webSearchCalls + ' web search' + (r.webSearchCalls === 1 ? '' : 'es'));
  const cost = r.costKind === 'unknown' || typeof r.cost !== 'number' ? 'cost unknown' : aiUsd(r.cost) + ' ' + (AI_COST_KIND[r.costKind] || 'estimated');
  return r.model + (r.web ? ' with web search' : '') + ', ' + when + ': ' + (tok.length ? tok.join(', ') + ' tokens; ' : 'tokens not reported; ') + cost + '.';
}

async function aiUsageLoad() {
  if (!ai.view || !ai.view.config.enabled) return;
  let u;
  try {
    u = await invoke('cmd_ai_usage');
  } catch (_) {
    return;
  }
  ai.usage = u;
  const s = u.summary;
  aiEl('ai-usage-last').textContent = aiLastText(s.last);
  aiEl('ai-usage-today').textContent = aiTotalsText(s.today);
  let month = aiTotalsText(s.month);
  if (s.reserved) month += ' ' + aiUsd(s.reserved) + ' is set aside for replies being written.';
  if (typeof s.limit === 'number') {
    month += ' Limit ' + aiUsd(s.limit);
    if (typeof s.remaining !== 'number') {
      if (s.month && s.month.unknown && !s.incomplete) month += ': what is left can\u2019t be worked out while this month has requests of unknown cost.';
      else month += '.';
    } else if (s.remaining <= 0) month += ': reached (estimate). Requests are refused until next month, a higher limit, or a reset.';
    else month += ': about ' + aiUsd(s.remaining) + ' left (estimate).';
  }
  aiEl('ai-usage-month').textContent = month;
  aiEl('ai-usage-credit').textContent = u.dashboard ? "Not available: providers don't report your balance to an API key. Use the billing page." : "Not available: providers don't report your balance to an API key.";
  const warn = [];
  if (s.damaged) warn.push("The usage file couldn't be read, so these figures are incomplete.");
  else if (s.incomplete) warn.push("This month's figures are incomplete (the usage file couldn't be read earlier).");
  if (s.writeFailed) warn.push("The latest figures couldn't be saved.");
  if (s.month && s.month.unknown && !s.incomplete) warn.push('This month has ' + s.month.unknown + ' request' + (s.month.unknown === 1 ? '' : 's') + ' of unknown cost (made while the limit was off, without prices, or interrupted with no reservation).');
  if (warn.length && ai.view.config.spendLimitEnabled) warn.push('While the limit is on, requests are refused until next month or until you reset the figures, which starts a new accounting period.');
  aiEl('ai-usage-warn').textContent = warn.join(' ');
  aiEl('ai-usage-warn').hidden = !warn.length;
  const price = [];
  if (!u.provider) price.push('Choose a provider to see costs.');
  else if (u.provider === 'compatible') price.push("Costs aren't estimated for an OpenAI-compatible endpoint (no published prices).");
  else if (!u.priced) price.push("This model's price isn't known: its cost shows as unknown. Enter its prices below.");
  if (u.provider && u.provider !== 'compatible') price.push('Built-in prices were checked on ' + s.pricingChecked + (s.pricingStale ? ', more than 60 days ago: they may be out of date. Check the pricing page.' : '; providers change them, so check the pricing page.'));
  aiEl('ai-usage-pricing').textContent = price.join(' ');
  aiEl('ai-usage-billing').hidden = !u.dashboard;
  aiEl('ai-usage-prices').hidden = !u.pricingPage;
}

async function aiUsageReset() {
  const ok = await dialogApi.ask(
    'Reset clears every usage figure notepad.md has recorded, this month\u2019s and earlier, and starts a new accounting period now.\n\nRequests made before the reset, including any of unknown cost, are left out of the spending limit even if the provider charged for them. Replies being written now stay reserved.\n\nThis can\u2019t be undone. Your provider\u2019s own billing page is not affected.',
    { title: 'Reset Usage Figures', kind: 'warning', okLabel: 'Reset', cancelLabel: 'Cancel' }
  );
  if (!ok) return;
  try {
    await invoke('cmd_ai_usage_reset');
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The figures could not be reset.', true);
    return;
  }
  aiStatus('Usage figures reset.');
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
    return;
  }
  aiSyncForm();
  aiStatus('Key saved.');
  await aiLoadModels();
}

async function aiClearKey() {
  const p = aiProfile();
  if (!p) return;
  try {
    ai.view = await invoke('cmd_ai_key_clear', { profile: p });
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The key could not be removed.', true);
    return;
  }
  aiSyncForm();
  aiStatus('Key removed.');
  await aiLoadModels();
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

async function refreshAiPage() {
  try {
    ai.view = await invoke('cmd_ai_get');
  } catch (_) {
    return;
  }
  aiChatSync(ai.view.config, ai.view.search);
  ai.keyFor = ''; // reopening Settings starts with an empty key field
  aiShowErrors(null);
  aiStatus('');
  aiSyncForm();
  aiUsageLoad();
  await aiLoadModels();
}

async function resetAi() {
  if (ai.busy && aiProfile()) invoke('cmd_ai_cancel', { profile: aiProfile() }).catch(() => {});
  try {
    ai.view = await invoke('cmd_ai_reset');
    aiChatSync(ai.view.config, ai.view.search);
  } catch (e) {
    aiStatus(typeof e === 'string' ? e : 'The AI settings could not be reset.', true);
    await refreshAiPage();
    return;
  }
  ai.models = null;
  ai.keyFor = '';
  aiEl('ai-key').value = '';
  aiShowErrors(null);
  aiStatus('');
  aiSyncForm();
}

function wireAi() {
  aiEl('ai-enabled').addEventListener('change', () => aiSave());
  aiEl('ai-provider').addEventListener('change', () => {
    const next = aiReadForm();
    next.provider = aiEl('ai-provider').value;
    aiSave(next);
  });
  for (const id of ['ai-context', 'ai-write', 'ai-approval', 'ai-web', 'ai-history', 'ai-retention']) aiEl(id).addEventListener('change', () => aiSave());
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
  aiEl('ai-limit-on').addEventListener('change', () => aiSave());
  aiEl('ai-limit').addEventListener('change', () => aiSave());
  aiEl('ai-limit').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      aiSave();
    }
  });
  aiEl('ai-rates-save').addEventListener('click', () => aiSaveRates(false));
  aiEl('ai-rates-remove').addEventListener('click', () => aiSaveRates(true));
  aiEl('ai-usage-reset').addEventListener('click', aiUsageReset);
  // Official pages only (from the Rust side), opened in the system browser.
  aiEl('ai-usage-billing').addEventListener('click', () => ai.usage && ai.usage.dashboard && invoke('cmd_open_url', { url: ai.usage.dashboard }).catch(() => {}));
  aiEl('ai-usage-prices').addEventListener('click', () => ai.usage && ai.usage.pricingPage && invoke('cmd_open_url', { url: ai.usage.pricingPage }).catch(() => {}));
  aiEl('ai-test').addEventListener('click', aiTest);
}

/* Called once from init(). Reads only whether the assistant is on: no model list, no network.
 * When it is on, the refresh timer starts; its first look is AI_TICK_MS from now. */
async function initAi() {
  wireAi();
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
