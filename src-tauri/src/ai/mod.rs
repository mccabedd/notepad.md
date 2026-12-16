//! The optional AI Assistant: settings, keys and model discovery (Stage 1).
//!
//! - Off by default. Its settings are kept in their own `ai-config.json`, so importing or
//!   resetting the app's ordinary settings can't turn it on, and its keys (ai-keys\, DPAPI) are
//!   never in the settings export.
//! - While it is off nothing is scheduled or sent: refresh and test commands are refused, and the
//!   page starts no timer. Turning it off cancels any request in flight.
//! - Every command is for the main window only.
//! - The page sees keys only as a status. A key is bound to its profile and exact endpoint.
//! - No lock is held during a network request. A result is applied only if the profile's settings
//!   (endpoint, key) are still the ones it was sent with.

pub mod alias;
pub mod chat;
pub mod context;
pub mod edit;
pub mod endpoint;
pub mod history;
pub mod memory;
pub mod models;
pub mod providers;
pub mod relevance;
pub mod scope;
pub mod search;
pub mod secrets;
pub mod shared;
pub mod sse;
pub mod transport;
pub mod usage;

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use endpoint::{Endpoint, Provider};
use providers::DiscoveryError;

pub const CONFIG_VERSION: u32 = 1;
pub const MAX_INSTRUCTIONS: usize = 4000;
pub const DEFAULT_OUTPUT_TOKENS: u32 = 4096;
pub const MIN_OUTPUT_TOKENS: u32 = 256;
pub const MAX_OUTPUT_TOKENS: u32 = 65536;
/// v2.4.0 Stage 1 (MIG-01): the default context is `auto` (the composer resolves each draft on its
/// own, nothing standing), `none` (no document context until the user opts in) or `selection`
/// (selected text only, kept narrow). The former broad defaults are accepted from an older file
/// only to be normalized (see `legacy_context`): they convey no standing grant any more.
pub const CONTEXT_MODES: [&str; 3] = ["auto", "none", "selection"];
const LEGACY_BROAD_CONTEXTS: [&str; 4] = ["document", "tabs", "vaultFiles", "vaultSearch"];

/// MIG-01: an older file's broad default context becomes `auto`; everything else is unchanged.
/// Idempotent: a normalized value normalizes to itself.
fn legacy_context(c: &mut Config) {
    if LEGACY_BROAD_CONTEXTS.contains(&c.default_context.as_str()) {
        c.default_context = "auto".into();
    }
}
/// 0 = keep until deleted.
pub const RETENTION_DAYS: [u32; 5] = [0, 7, 30, 90, 365];
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Profile {
    /// The chosen model ID ("" = none).
    pub model: String,
    /// The model was entered or kept by hand, not picked from the list.
    pub model_manual: bool,
    /// The compatible endpoint's base URL (unused by the native providers).
    pub base_url: String,
    /// Bumped whenever this profile's key is saved or cleared; scopes the model cache.
    pub key_generation: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Profiles {
    pub openai: Profile,
    pub anthropic: Profile,
    pub gemini: Profile,
    pub compatible: Profile,
}

impl Profiles {
    pub fn get(&self, p: Provider) -> &Profile {
        match p {
            Provider::OpenAi => &self.openai,
            Provider::Anthropic => &self.anthropic,
            Provider::Gemini => &self.gemini,
            Provider::Compatible => &self.compatible,
        }
    }

    pub fn get_mut(&mut self, p: Provider) -> &mut Profile {
        match p {
            Provider::OpenAi => &mut self.openai,
            Provider::Anthropic => &mut self.anthropic,
            Provider::Gemini => &mut self.gemini,
            Provider::Compatible => &mut self.compatible,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    pub version: u32,
    pub enabled: bool,
    /// The active provider's id ("" = not configured).
    pub provider: String,
    pub profiles: Profiles,
    pub write_enabled: bool,
    pub approval_required: bool,
    pub default_context: String,
    pub custom_instructions: String,
    pub max_output_tokens: u32,
    pub web_search: bool,
    pub history_enabled: bool,
    pub history_retention_days: u32,
    // v2.3.0 Stage B: the Stage 5 monthly spending limit (`spendLimitEnabled`, `spendLimit`) is
    // gone. An older file's fields are ignored on load and dropped at the next save; the API
    // balances live in the usage file (usage.rs), never here, so they stay out of the export.
    /// Rates the user entered for models the built-in table doesn't cover, or to override it.
    pub rates: Vec<usage::UserRate>,
    /// v2.4.0 Stage 3: the memory file (metadata only; off by default, also for older files).
    pub memory: memory::MemoryConfig,
    /// v2.4.1: Keyword Aliases (off and empty by default, also for older files). Read from the
    /// file leniently (alias::from_saved), so a malformed entry can't cost the other settings.
    pub aliases: alias::Aliases,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            version: CONFIG_VERSION,
            enabled: false,
            provider: String::new(),
            profiles: Profiles::default(),
            write_enabled: false,
            approval_required: true,
            default_context: "auto".into(),
            custom_instructions: String::new(),
            max_output_tokens: DEFAULT_OUTPUT_TOKENS,
            web_search: false,
            history_enabled: true,
            history_retention_days: 0,
            rates: Vec::new(),
            memory: memory::MemoryConfig::default(),
            aliases: alias::Aliases::default(),
        }
    }
}

struct State {
    cfg: Mutex<Option<Config>>,
    /// Bumped on every settings or key change; the page sends it back with each change.
    revision: AtomicU64,
    /// Per profile: bumped when its endpoint or key changes, or AI is turned off; a request that
    /// started under an older value is dropped.
    gens: Mutex<HashMap<&'static str, u64>>,
    /// Per profile: the cancel flag of the discovery request in flight (at most one per profile).
    inflight: Mutex<HashMap<&'static str, Arc<AtomicBool>>>,
    /// Chat requests in flight, by request id.
    chats: Mutex<HashMap<u64, ChatEntry>>,
    next_chat: AtomicU64,
    /// v2.4.0 Stage 1 (Codex re-review 3): prepared attachments already admitted. Locked inside
    /// `chats`, so checking, admitting and spending a handle is one step.
    preps: Mutex<scope::PrepLedger>,
    /// Serialises read-modify-write of the model cache file.
    cache_lock: Mutex<()>,
    /// v2.3.0 Stage C: held while a key, an endpoint or a balance changes (and while a balance's
    /// account is checked), so a balance can't be saved for an account that changed meanwhile.
    /// Order: this lock, then the usage ledger's.
    account: Mutex<()>,
    /// v2.4.0 Stage 4B (Codex 4B finding 1): the memory authorization epoch. Random at start and
    /// changed whenever memory is turned on or off or its file association changes (or AI is
    /// reset): a Web-memory consent is bound to it, so revoking memory voids every consent given
    /// before, even when the same unchanged file is turned back on.
    mem_epoch: AtomicU64,
}

/// The memory authorization epoch now (see State::mem_epoch).
pub fn mem_epoch() -> u64 {
    state().mem_epoch.load(Ordering::SeqCst)
}

pub(crate) fn bump_mem_epoch() {
    state().mem_epoch.fetch_add(1 + (context::random_u64() & 0xffff), Ordering::SeqCst);
}

fn state() -> &'static State {
    static S: OnceLock<State> = OnceLock::new();
    S.get_or_init(|| State {
        cfg: Mutex::new(None),
        revision: AtomicU64::new(1),
        gens: Mutex::new(HashMap::new()),
        inflight: Mutex::new(HashMap::new()),
        chats: Mutex::new(HashMap::new()),
        next_chat: AtomicU64::new(1),
        preps: Mutex::new(scope::PrepLedger::default()),
        cache_lock: Mutex::new(()),
        account: Mutex::new(()),
        mem_epoch: AtomicU64::new(context::random_u64()),
    })
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

fn config_path() -> Result<PathBuf, String> {
    crate::instance::data_dir().map(|d| d.join("ai-config.json")).ok_or_else(|| "The app's data folder isn't available.".to_string())
}

/// The largest settings file read (and written). v2.4.1: raised from 256 KiB so the alias limits
/// (alias::MAX_TOTAL_BYTES, escaping included) always fit with every other setting.
const CONFIG_MAX_BYTES: u64 = 1024 * 1024;

fn load() -> Config {
    let Ok(path) = config_path() else { return Config::default() };
    let ok = std::fs::metadata(&path).map(|m| m.is_file() && m.len() <= CONFIG_MAX_BYTES).unwrap_or(false);
    if !ok {
        return Config::default();
    }
    std::fs::read(&path).ok().map(|b| parse_saved(&b)).unwrap_or_default()
}

/// The settings file's bytes as settings. The aliases are read apart from the rest, entry by
/// entry (v2.4.1), so malformed alias data never resets the other settings.
fn parse_saved(b: &[u8]) -> Config {
    let Ok(serde_json::Value::Object(mut o)) = serde_json::from_slice::<serde_json::Value>(b) else { return Config::default() };
    let aliases = o.remove("aliases");
    match serde_json::from_value::<Config>(serde_json::Value::Object(o)) {
        Ok(mut c) if c.version == CONFIG_VERSION => {
            c.aliases = alias::from_saved(aliases);
            sanitize(c)
        }
        // Unreadable or from a newer version: the safe defaults (off).
        _ => Config::default(),
    }
}

/// A stored file is trusted no more than the page: invalid values go back to their defaults.
fn sanitize(mut c: Config) -> Config {
    let d = Config::default();
    legacy_context(&mut c);
    for (field, _) in field_errors(&c) {
        match field {
            "provider" => c.provider.clear(),
            "defaultContext" => c.default_context = d.default_context.clone(),
            "customInstructions" => c.custom_instructions.clear(),
            "maxOutputTokens" => c.max_output_tokens = d.max_output_tokens,
            "historyRetentionDays" => c.history_retention_days = d.history_retention_days,
            "rates" => c.rates.clear(),
            "aliases" => c.aliases = alias::Aliases::default(),
            f => {
                if let Some(p) = profile_field(f) {
                    let pr = c.profiles.get_mut(p);
                    if f.ends_with(".baseUrl") {
                        pr.base_url.clear();
                    } else {
                        pr.model.clear();
                        pr.model_manual = false;
                    }
                }
            }
        }
    }
    c.memory = c.memory.sanitized();
    c.version = CONFIG_VERSION;
    c
}

fn save(c: &Config) -> Result<(), String> {
    // Test builds only: the settings file can't be written (nothing is changed).
    #[cfg(any(test, feature = "test-hooks"))]
    if crate::vault::fault("ai-config-write").is_some() {
        return Err("The AI settings couldn't be saved.".into());
    }
    let path = config_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|_| "The AI settings couldn't be saved.".to_string())?;
    }
    let json = serde_json::to_vec_pretty(c).map_err(|_| "The AI settings couldn't be saved.".to_string())?;
    // Never written larger than it can be read back (that would reset every setting).
    if json.len() as u64 > CONFIG_MAX_BYTES {
        return Err("The AI settings are too large to save.".into());
    }
    crate::fileio::save_file(&path, &json).map_err(|_| "The AI settings couldn't be saved.".to_string())
}

pub fn current() -> Config {
    let mut g = lock(&state().cfg);
    if g.is_none() {
        *g = Some(load());
    }
    g.clone().unwrap_or_default()
}

fn profile_field(f: &str) -> Option<Provider> {
    let (p, _) = f.strip_prefix("profiles.")?.split_once('.')?;
    Provider::from_id(p)
}

/// Field name -> message for every invalid value.
pub fn field_errors(c: &Config) -> Vec<(&'static str, &'static str)> {
    let mut e = Vec::new();
    if !c.provider.is_empty() && Provider::from_id(&c.provider).is_none() {
        e.push(("provider", "Choose a provider from the list."));
    }
    for p in Provider::ALL {
        let pr = c.profiles.get(p);
        if !pr.model.is_empty() && !providers::id_is_valid(&pr.model) {
            e.push((model_field(p), "A model ID has letters, digits and - _ . : / @ + only (up to 200)."));
        }
        if p == Provider::Compatible && !pr.base_url.is_empty() {
            if let Err(m) = endpoint::parse_custom(&pr.base_url) {
                e.push(("profiles.compatible.baseUrl", m));
            }
        }
    }
    if !CONTEXT_MODES.contains(&c.default_context.as_str()) {
        e.push(("defaultContext", "Choose a context from the list."));
    }
    if c.custom_instructions.chars().count() > MAX_INSTRUCTIONS || c.custom_instructions.contains('\0') {
        e.push(("customInstructions", "Custom instructions can be up to 4,000 characters."));
    }
    if !(MIN_OUTPUT_TOKENS..=MAX_OUTPUT_TOKENS).contains(&c.max_output_tokens) {
        e.push(("maxOutputTokens", "The response limit must be between 256 and 65,536 tokens."));
    }
    if !RETENTION_DAYS.contains(&c.history_retention_days) {
        e.push(("historyRetentionDays", "Choose a retention period from the list."));
    }
    if let Some(m) = usage::rate_errors(&c.rates) {
        e.push(("rates", m));
    }
    if let Some(m) = alias::validate(&c.aliases) {
        e.push(("aliases", m));
    }
    e
}

/// The balance a provider's requests count against (v2.3.0 Stage B): one per provider, and one
/// per normalized endpoint for an OpenAI-compatible profile (none until it has an endpoint).
/// Never derived from a key.
fn billing_identity(c: &Config, p: Provider) -> Option<String> {
    profile_endpoint(c, p).ok().map(|ep| usage::identity(p, ep.identity()))
}

/// The credential tag a profile's balance is bound to now (v2.3.0 Stage C), or None when no
/// balance may be used (the key record can't be read). `ep_identity`: the profile's endpoint.
///
/// A key record written before Stage C has no tag. A balance entered under it (also untagged) is
/// carried over only when the record is for this endpoint and wasn't written after the balance was
/// entered: then the record gets a tag and the balance is bound to it. Otherwise the balance reads
/// as not configured (its usage history is kept) and must be entered again.
fn account_cred(p: Provider, ep_identity: &str, epoch: secrets::Epoch, book: &mut usage::Book, d: &usage::Day) -> Option<String> {
    let id = usage::identity(p, ep_identity);
    match epoch {
        secrets::Epoch::Absent => Some("none".into()),
        secrets::Epoch::Tagged(t) => Some(t),
        secrets::Epoch::Unreadable => None,
        secrets::Epoch::Legacy { modified_ms, endpoint } => {
            let set_at = book.legacy_balance(&id, d)?;
            if endpoint != ep_identity || modified_ms > set_at {
                return None;
            }
            let tag = secrets::adopt(p.id()).ok()?;
            // If this write fails, the balance stays untagged and the record is now tagged: it reads
            // as not configured from here on (never as another account's balance).
            let _ = book.bind_legacy(&id, &tag, d);
            Some(tag)
        }
    }
}

/// An opaque token for the account a balance field is showing: the billing identity and the
/// credential tag, hashed with a key that is new each run. The tag itself never leaves the backend.
fn balance_rev(identity: &str, cred: Option<&str>) -> String {
    use std::hash::{BuildHasher, Hasher};
    static SALT: OnceLock<std::collections::hash_map::RandomState> = OnceLock::new();
    let mut h = SALT.get_or_init(std::collections::hash_map::RandomState::new).build_hasher();
    h.write(identity.as_bytes());
    h.write_u8(0xff);
    h.write(cred.unwrap_or(usage::NO_TAG).as_bytes());
    format!("{:016x}", h.finish())
}

/// After a key record has been replaced or removed (`what`: "saved" or "removed"): the earlier
/// balance is tidied away and the key generation moves on. The record's new tag already keeps the
/// old balance out, so a failure here is reported as it is and never as the key change undone.
fn after_key_change(p: Provider, identity: Option<&str>, book: &Mutex<usage::Book>, bump: impl FnOnce() -> Result<Config, String>, what: &str) -> Result<Config, String> {
    let forgot = match identity {
        Some(id) => lock(book).forget_balance(id, &usage::today()),
        None => Ok(()),
    };
    let bumped = bump();
    if bumped.is_err() {
        // Requests under the earlier key still stop, even though the settings file wasn't updated.
        bump_gen(p);
    }
    match (forgot, bumped) {
        (Ok(()), Ok(c)) => Ok(c),
        (Err(_), Ok(_)) => Err(format!("The key was {what}, but the usage file couldn't be updated. The earlier balance won't be used; enter the balance again if you track one.")),
        (Ok(()), Err(_)) => Err(format!("The key was {what}, but the AI settings file couldn't be updated. Refresh the model list before choosing a model.")),
        (Err(_), Err(_)) => Err(format!("The key was {what}, but neither the usage file nor the AI settings file could be updated. The earlier balance won't be used.")),
    }
}

/// Sets a balance for the account the form was showing (`expected`, from `balance_rev`). Called
/// with the account lock held, so the endpoint and key can't change between the check and the write.
fn set_balance_checked(p: Provider, c: &Config, book: &mut usage::Book, amount: Option<i64>, expected: &str, d: &usage::Day) -> Result<(), String> {
    const STALE: &str = "The provider's endpoint or key changed while you were editing, so the balance wasn't saved. Check the account shown and enter it again.";
    let ep = profile_endpoint(c, p).map_err(|_| STALE.to_string())?;
    let id = usage::identity(p, ep.identity());
    let mut cred = account_cred(p, ep.identity(), secrets::epoch(p.id()), book, d);
    if expected != balance_rev(&id, cred.as_deref()) {
        return Err(STALE.into());
    }
    if cred.is_none() {
        // A key record from an earlier build with no balance to carry over: tag it now.
        if let secrets::Epoch::Legacy { .. } = secrets::epoch(p.id()) {
            cred = secrets::adopt(p.id()).ok();
        }
    }
    let cred = cred.ok_or_else(|| "The saved key can't be read. Enter the key again before setting a balance.".to_string())?;
    book.set_balance_tagged(&id, &cred, amount, d)
}

fn model_field(p: Provider) -> &'static str {
    match p {
        Provider::OpenAi => "profiles.openai.model",
        Provider::Anthropic => "profiles.anthropic.model",
        Provider::Gemini => "profiles.gemini.model",
        Provider::Compatible => "profiles.compatible.model",
    }
}

/// The checked endpoint of a profile under `c`, or why there is none.
/// v2.4.0 Stage 4B: who a web search request with a memory excerpt goes to (the provider, model
/// and endpoint now), part of the excerpt's consent. "" without a provider or endpoint.
fn web_peer(c: &Config) -> String {
    let Some(p) = Provider::from_id(&c.provider) else { return String::new() };
    let model = &c.profiles.get(p).model;
    match profile_endpoint(c, p) {
        Ok(ep) if !model.is_empty() => format!("{}\u{1f}{}\u{1f}{}", p.id(), model, ep.identity()),
        _ => String::new(),
    }
}

fn profile_endpoint(c: &Config, p: Provider) -> Result<Endpoint, &'static str> {
    let base = &c.profiles.get(p).base_url;
    if p == Provider::Compatible && base.is_empty() {
        return Err("Enter the endpoint's base URL first.");
    }
    endpoint::resolve(p, base)
}

/* ---------------- cancellation and staleness ---------------- */

fn bump_gen(p: Provider) {
    *lock(&state().gens).entry(p.id()).or_insert(0) += 1;
    if let Some(c) = lock(&state().inflight).get(p.id()) {
        c.store(true, Ordering::SeqCst);
    }
    cancel_chats(|e| e.provider == p);
}

fn gen_of(p: Provider) -> u64 {
    lock(&state().gens).get(p.id()).copied().unwrap_or(0)
}

fn cancel_all() {
    for p in Provider::ALL {
        bump_gen(p);
    }
    context::clear();
    edit::clear();
}

/// Applies a settings change: saves it, bumps the revision and cancels what it invalidates.
fn commit(old: &Config, next: Config) -> Result<Config, String> {
    if next == *old {
        return Ok(next);
    }
    save(&next)?;
    *lock(&state().cfg) = Some(next.clone());
    state().revision.fetch_add(1, Ordering::SeqCst);
    // Memory turned on or off, or another file association: no Web-memory consent given before
    // holds any more (Codex 4B finding 1).
    if (old.memory.enabled, &old.memory.path, &old.memory.assoc) != (next.memory.enabled, &next.memory.path, &next.memory.assoc) {
        bump_mem_epoch();
    }
    if old.enabled && !next.enabled {
        cancel_all();
    } else {
        // Write access off: no proposal made while it was on can be applied any more.
        if old.write_enabled && !next.write_enabled {
            edit::clear();
        }
        if old.provider != next.provider {
            cancel_chats(|_| true);
        }
        for p in Provider::ALL {
            let (a, b) = (old.profiles.get(p), next.profiles.get(p));
            if a.base_url != b.base_url || a.key_generation != b.key_generation {
                bump_gen(p);
            }
        }
    }
    Ok(next)
}

/* ---------------- what the page sees ---------------- */

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    config: Config,
    revision: u64,
    /// Profile id -> key status. Never the key.
    keys: BTreeMap<&'static str, secrets::KeyStatus>,
    /// Profile id -> the endpoint requests go to, or "" when there is none yet.
    endpoints: BTreeMap<&'static str, String>,
    /// Whether the active provider and model support web search, and if not, why (Stage 5).
    search: SearchSupport,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchSupport {
    supported: bool,
    reason: &'static str,
}

fn search_support(c: &Config) -> SearchSupport {
    let Some(p) = Provider::from_id(&c.provider) else { return SearchSupport { supported: false, reason: "Choose a provider first." } };
    let model = &c.profiles.get(p).model;
    // A provider without search says so whatever the model; otherwise the model decides.
    match (model.is_empty(), search::support(p, model)) {
        (_, Err(("provider", why))) => SearchSupport { supported: false, reason: why },
        (true, _) => SearchSupport { supported: false, reason: "Choose a model first." },
        (false, Ok(_)) => SearchSupport { supported: true, reason: "" },
        (false, Err((_, why))) => SearchSupport { supported: false, reason: why },
    }
}

fn view(c: Config) -> View {
    let mut keys = BTreeMap::new();
    let mut endpoints = BTreeMap::new();
    for p in Provider::ALL {
        let ep = profile_endpoint(&c, p).ok();
        let status = match &ep {
            Some(e) => secrets::status(p.id(), e.identity()),
            // No endpoint yet: a saved key can't be for it.
            None => match secrets::status(p.id(), "") {
                secrets::KeyStatus::None => secrets::KeyStatus::None,
                secrets::KeyStatus::Unreadable => secrets::KeyStatus::Unreadable,
                _ => secrets::KeyStatus::OtherEndpoint,
            },
        };
        keys.insert(p.id(), status);
        endpoints.insert(p.id(), ep.map(|e| e.base).unwrap_or_default());
    }
    let search = search_support(&c);
    View { config: c, revision: state().revision.load(Ordering::SeqCst), keys, endpoints, search }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelsView {
    profile: &'static str,
    models: Vec<models::ModelView>,
    /// Unix seconds of the last good list (0 = none) and its age.
    fetched_at: u64,
    age_secs: u64,
    truncated: bool,
    /// Entries the provider sent (before invalid and duplicate IDs were dropped).
    received: u64,
    more_hint: bool,
    /// Why the list stopped, the pages fetched and what was left out of them (see `models::Entry`).
    stop: String,
    pages: u64,
    unusable: u64,
    duplicates: u64,
    unexamined: u64,
    page_error: String,
    last_error: Option<models::StoredError>,
    failures: u32,
    next_refresh_at: u64,
    selected_model: String,
    selection: models::Selection,
    /// The error of this call, when it sent nothing or its result was dropped.
    error: Option<DiscoveryError>,
}

fn models_view(c: &Config, p: Provider, error: Option<DiscoveryError>) -> ModelsView {
    let pr = c.profiles.get(p);
    let cache = {
        let _g = lock(&state().cache_lock);
        models::load()
    };
    let ep = profile_endpoint(c, p).ok();
    let entry = ep.as_ref().and_then(|e| models::scoped(&cache, p.id(), e.identity(), pr.key_generation));
    let now = models::now();
    ModelsView {
        profile: p.id(),
        models: entry.map(|e| models::ordered(p, &e.models)).unwrap_or_default(),
        fetched_at: entry.map(|e| e.fetched_at).unwrap_or(0),
        age_secs: entry.filter(|e| e.fetched_at > 0).map(|e| now.saturating_sub(e.fetched_at)).unwrap_or(0),
        truncated: entry.is_some_and(|e| e.truncated),
        received: entry.map(|e| e.received).unwrap_or(0),
        more_hint: entry.is_some_and(|e| e.more_hint),
        stop: entry.map(|e| e.stop.clone()).unwrap_or_default(),
        pages: entry.map(|e| e.pages).unwrap_or(0),
        unusable: entry.map(|e| e.unusable).unwrap_or(0),
        duplicates: entry.map(|e| e.duplicates).unwrap_or(0),
        unexamined: entry.map(|e| e.unexamined).unwrap_or(0),
        page_error: entry.map(|e| e.page_error.clone()).unwrap_or_default(),
        last_error: entry.and_then(|e| e.last_error.clone()),
        failures: entry.map(|e| e.failures).unwrap_or(0),
        next_refresh_at: models::next_due(entry),
        selected_model: pr.model.clone(),
        selection: models::selection(&pr.model, pr.model_manual, entry),
        error,
    }
}

/* ---------------- discovery ---------------- */

fn err(code: &str, message: &str) -> DiscoveryError {
    DiscoveryError { code: code.into(), message: message.into(), manual_only: false }
}

/// Fetches `p`'s model list unless one is fresh (`force` skips the freshness check, not the
/// one-at-a-time rule). Overlapping calls for a profile share the one request.
fn refresh(p: Provider, force: bool) -> ModelsView {
    let c = current();
    if !c.enabled {
        return models_view(&c, p, Some(err("disabled", "The AI Assistant is off.")));
    }
    let ep = match profile_endpoint(&c, p) {
        Ok(e) => e,
        Err(m) => return models_view(&c, p, Some(err("no_endpoint", m))),
    };
    let key = secrets::load(p.id(), ep.identity());
    if p != Provider::Compatible && key.is_none() {
        return models_view(&c, p, Some(err("no_key", "Enter an API key first.")));
    }
    let key_generation = c.profiles.get(p).key_generation;
    // One request per profile: a second caller waits for the first and shares its result.
    let cancel = {
        let mut inflight = lock(&state().inflight);
        if let Some(existing) = inflight.get(p.id()).cloned() {
            drop(inflight);
            let deadline = std::time::Instant::now() + DISCOVERY_TIMEOUT * (providers::MAX_PAGES as u32 + 1);
            while lock(&state().inflight).get(p.id()).is_some_and(|f| Arc::ptr_eq(f, &existing)) && std::time::Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(50));
            }
            return models_view(&current(), p, None);
        }
        if !force {
            let cache = {
                let _g = lock(&state().cache_lock);
                models::load()
            };
            if models::next_due(models::scoped(&cache, p.id(), ep.identity(), key_generation)) > models::now() {
                drop(inflight);
                return models_view(&c, p, None);
            }
        }
        let f = Arc::new(AtomicBool::new(false));
        inflight.insert(p.id(), f.clone());
        f
    };
    let generation = gen_of(p);
    let started = models::now();
    let result = providers::discover(p, &ep, key.as_deref(), DISCOVERY_TIMEOUT, &cancel);
    drop(key);
    lock(&state().inflight).remove(p.id());
    // Drop the result if the profile changed (endpoint, key, AI turned off) while it ran.
    let now_cfg = current();
    let still = now_cfg.enabled
        && gen_of(p) == generation
        && profile_endpoint(&now_cfg, p).is_ok_and(|e| e == ep)
        && now_cfg.profiles.get(p).key_generation == key_generation;
    if !still {
        return models_view(&now_cfg, p, Some(err("stale", "The settings changed while the list was loading, so it wasn't used.")));
    }
    let this_error = result.as_ref().err().cloned();
    {
        let _g = lock(&state().cache_lock);
        let mut cache = models::load();
        if models::record(&mut cache, p.id(), ep.identity(), key_generation, started, &result) {
            let _ = models::save(&cache);
        }
    }
    models_view(&now_cfg, p, this_error)
}

/* ---------------- commands (main window only) ---------------- */

/// Which windows may use the AI Assistant: the main window only. Not the Help window, and not an
/// Advanced Find pop-out either, though the app-wide check (`help::invoke_allowed`) lets those in.
fn ai_window_allowed(label: &str) -> bool {
    label == "main"
}

fn main_only(window: &tauri::WebviewWindow) -> Result<(), String> {
    if ai_window_allowed(window.label()) {
        Ok(())
    } else {
        Err("The AI Assistant is only available in the main window.".into())
    }
}

fn provider_arg(profile: &str) -> Result<Provider, String> {
    Provider::from_id(profile).ok_or_else(|| "Unknown provider.".to_string())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SetResult {
    view: View,
    /// Field name -> message. Fields with errors keep their previous value.
    errors: BTreeMap<&'static str, &'static str>,
}

/// Whether the assistant is on. Reads the settings file only; starts nothing.
#[tauri::command]
pub fn cmd_ai_enabled(window: tauri::WebviewWindow) -> Result<bool, String> {
    main_only(&window)?;
    Ok(current().enabled)
}

#[tauri::command]
pub fn cmd_ai_get(window: tauri::WebviewWindow) -> Result<View, String> {
    main_only(&window)?;
    Ok(view(current()))
}

#[tauri::command]
pub fn cmd_ai_set(window: tauri::WebviewWindow, config: Config, revision: u64) -> Result<SetResult, String> {
    main_only(&window)?;
    let _account = lock(&state().account);
    if revision != state().revision.load(Ordering::SeqCst) {
        return Err("The AI settings changed since this page was loaded. Reopen Settings and try again.".into());
    }
    let old = current();
    let mut config = config;
    legacy_context(&mut config); // MIG-01: an imported older value, normalized as on load
    let errors = field_errors(&config);
    let mut next = config;
    next.version = CONFIG_VERSION;
    for p in Provider::ALL {
        // Key generations are the backend's own.
        next.profiles.get_mut(p).key_generation = old.profiles.get(p).key_generation;
    }
    for (f, _) in &errors {
        match *f {
            "provider" => next.provider = old.provider.clone(),
            "defaultContext" => next.default_context = old.default_context.clone(),
            "customInstructions" => next.custom_instructions = old.custom_instructions.clone(),
            "maxOutputTokens" => next.max_output_tokens = old.max_output_tokens,
            "historyRetentionDays" => next.history_retention_days = old.history_retention_days,
            "rates" => next.rates = old.rates.clone(),
            // v2.4.1: the whole list is checked first; with any problem, none of it is replaced.
            "aliases" => next.aliases = old.aliases.clone(),
            f => {
                if let Some(p) = profile_field(f) {
                    let (o, n) = (old.profiles.get(p).clone(), next.profiles.get_mut(p));
                    if f.ends_with(".baseUrl") {
                        n.base_url = o.base_url;
                    } else {
                        n.model = o.model;
                        n.model_manual = o.model_manual;
                    }
                }
            }
        }
    }
    // v2.4.0 Stage 3: the file, its identity and association are set only by choosing it
    // (cmd_ai_memory_pick); the page decides only whether memory is used, and only with a file.
    next.memory = memory::MemoryConfig { enabled: next.memory.enabled && old.memory.configured(), ..old.memory.clone() };
    let next = commit(&old, next)?;
    Ok(SetResult { view: view(next), errors: errors.into_iter().collect() })
}

/// Back to the defaults (off), and every saved AI key and the model list removed.
#[tauri::command]
pub fn cmd_ai_reset(window: tauri::WebviewWindow) -> Result<View, String> {
    main_only(&window)?;
    let _account = lock(&state().account);
    cancel_all();
    let mut failed = false;
    for p in Provider::ALL {
        failed |= secrets::clear(p.id()).is_err();
    }
    {
        let _g = lock(&state().cache_lock);
        models::remove_file();
    }
    let d = Config::default();
    save(&d)?;
    *lock(&state().cfg) = Some(d.clone());
    state().revision.fetch_add(1, Ordering::SeqCst);
    bump_mem_epoch();
    // Every key gone: every balance back to not configured (the usage history is kept). The new
    // key records' tags already keep the old balances out if this can't be written.
    let forgot = lock(usage::global()).forget_all(&usage::today());
    if failed {
        return Err("The AI settings were reset, but a saved key couldn't be removed.".into());
    }
    if forgot.is_err() {
        return Err("The AI settings were reset, but the usage file couldn't be updated. Earlier balances won't be used.".into());
    }
    Ok(view(d))
}

fn bump_key_generation(p: Provider) -> Result<Config, String> {
    let old = current();
    let mut next = old.clone();
    let pr = next.profiles.get_mut(p);
    pr.key_generation = pr.key_generation.wrapping_add(1);
    commit(&old, next)
}

#[tauri::command]
pub fn cmd_ai_key_set(window: tauri::WebviewWindow, profile: String, key: String) -> Result<View, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    let c = current();
    if !c.enabled {
        return Err("Turn on the AI Assistant first.".into());
    }
    let ep = profile_endpoint(&c, p).map_err(str::to_string)?;
    let _account = lock(&state().account);
    // One atomic write replaces the key and its credential tag: from here on no balance entered
    // under the earlier key is used, whatever happens to the writes below.
    secrets::save(p.id(), ep.identity(), key.trim())?;
    drop(key);
    // A new key may be another account: its balance is unknown until entered again.
    let id = usage::identity(p, ep.identity());
    Ok(view(after_key_change(p, Some(&id), usage::global(), || bump_key_generation(p), "saved")?))
}

/// Removes a profile's saved key. Works whether the assistant is on or off.
#[tauri::command]
pub fn cmd_ai_key_clear(window: tauri::WebviewWindow, profile: String) -> Result<View, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    let _account = lock(&state().account);
    secrets::clear(p.id())?;
    let id = billing_identity(&current(), p);
    Ok(view(after_key_change(p, id.as_deref(), usage::global(), || bump_key_generation(p), "removed")?))
}

/// The cached model list of a profile. No network.
#[tauri::command]
pub fn cmd_ai_models(window: tauri::WebviewWindow, profile: String) -> Result<ModelsView, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    let c = current();
    if !c.enabled {
        return Err("The AI Assistant is off.".into());
    }
    Ok(models_view(&c, p, None))
}

/// Refreshes a profile's model list (Refresh button: `force`; the page's timer: when due).
#[tauri::command]
pub async fn cmd_ai_refresh_models(window: tauri::WebviewWindow, profile: String, force: bool) -> Result<ModelsView, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    if !current().enabled {
        return Err("The AI Assistant is off.".into());
    }
    tauri::async_runtime::spawn_blocking(move || refresh(p, force)).await.map_err(|_| "The model list couldn't be loaded.".to_string())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TestResult {
    ok: bool,
    code: String,
    message: String,
    manual_only: bool,
    model_count: usize,
    models: ModelsView,
}

/// Test connection: lists the profile's models now (read-only; nothing is generated or billed).
#[tauri::command]
pub async fn cmd_ai_test_connection(window: tauri::WebviewWindow, profile: String) -> Result<TestResult, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    if !current().enabled {
        return Err("The AI Assistant is off.".into());
    }
    let mv = tauri::async_runtime::spawn_blocking(move || refresh(p, true)).await.map_err(|_| "The connection test failed.".to_string())?;
    let (ok, code, message, manual_only) = match &mv.error {
        None => (true, "ok".to_string(), format!("Connected. {} models listed.", mv.models.len()), false),
        Some(e) if e.manual_only => (true, e.code.clone(), "Connected, but this endpoint doesn't list its models. Enter the model ID by hand.".into(), true),
        Some(e) => (false, e.code.clone(), e.message.clone(), false),
    };
    Ok(TestResult { ok, code, message, manual_only, model_count: mv.models.len(), models: mv })
}

/// Cancels a profile's model request in flight, if any.
#[tauri::command]
pub fn cmd_ai_cancel(window: tauri::WebviewWindow, profile: String) -> Result<(), String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    if let Some(c) = lock(&state().inflight).get(p.id()) {
        c.store(true, Ordering::SeqCst);
    }
    Ok(())
}

/* ---------------- usage and cost (Stage 5) ---------------- */

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageView {
    summary: usage::Summary,
    /// The active provider's estimated balance (v2.3.0 Stage B).
    balance: usage::BalanceView,
    /// The provider in use, its billing page and pricing page (official links only).
    provider: String,
    dashboard: Option<&'static str>,
    pricing_page: Option<&'static str>,
    /// Cost can't be estimated for an OpenAI-compatible endpoint (no published prices).
    priced: bool,
    /// v2.3.0 Stage C: the account the balance belongs to (opaque; see `balance_rev`). The page
    /// sends it back with a balance it saves; empty when there's no account (no endpoint).
    balance_rev: String,
    /// v2.4.0: the shared account this identity is linked to, if any (`balance` then shows the
    /// shared estimate), and the state of the local queue of records waiting to be published.
    shared: shared::View,
}

/// Publication and merging start once a session when there's anything shared (later: after each
/// settlement, settings change, visit to Settings or refresh). Never on a timer.
static SHARED_STARTED: AtomicBool = AtomicBool::new(false);

/// notepad.md's own usage figures. Local only: no billing or balance API is called.
#[tauri::command]
pub fn cmd_ai_usage(window: tauri::WebviewWindow) -> Result<UsageView, String> {
    main_only(&window)?;
    let _account = lock(&state().account);
    let c = current();
    let p = Provider::from_id(&c.provider);
    let ep = p.and_then(|p| profile_endpoint(&c, p).ok().map(|ep| (p, ep)));
    let id = ep.as_ref().map(|(p, ep)| usage::identity(*p, ep.identity()));
    let (summary, balance, balance_rev, shared, any) = {
        let mut b = lock(usage::global());
        let today = usage::today();
        let cred = ep.as_ref().and_then(|(p, ep)| account_cred(*p, ep.identity(), secrets::epoch(p.id()), &mut b, &today));
        let rev = id.as_deref().map(|i| self::balance_rev(i, cred.as_deref())).unwrap_or_default();
        let local = b.balance_tagged(id.as_deref(), cred.as_deref(), &today);
        let sv = shared::view(&mut b, shared::engine(), id.as_deref(), cred.as_deref(), &today);
        let balance = shared::as_balance(&sv, &local).unwrap_or(local);
        let any = !b.data.shared_links.is_empty() || !b.data.shared_outbox.is_empty();
        (b.summary(&today), balance, rev, sv, any)
    };
    if any && !SHARED_STARTED.swap(true, Ordering::SeqCst) {
        shared::kick();
    }
    let priced = p.is_some_and(|p| {
        let m = &c.profiles.get(p).model;
        !m.is_empty() && usage::price_for(p, m, &c.rates, usage::today().n).is_some()
    });
    Ok(UsageView {
        summary,
        balance,
        provider: p.map(|p| p.id().to_string()).unwrap_or_default(),
        dashboard: p.and_then(usage::dashboard),
        pricing_page: p.and_then(usage::pricing_page),
        priced,
        balance_rev,
        shared,
    })
}

/// Clears the usage history (records and totals). Balances and requests in flight are kept.
#[tauri::command]
pub fn cmd_ai_usage_reset(window: tauri::WebviewWindow) -> Result<UsageView, String> {
    main_only(&window)?;
    lock(usage::global()).reset(&usage::today())?;
    cmd_ai_usage(window)
}

/// Sets (or clears, with an empty amount) a provider's available API balance: a new baseline,
/// so nothing used before it is deducted again. Not a setting: kept in the usage file only.
/// `expected`: the account the form was showing when editing began (`UsageView::balance_rev`).
/// If the endpoint or key changed since, nothing is saved (for either account).
#[tauri::command]
pub fn cmd_ai_balance_set(window: tauri::WebviewWindow, profile: String, amount: String, expected: String) -> Result<UsageView, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    let amount = usage::parse_balance(&amount).map_err(str::to_string)?;
    {
        let _account = lock(&state().account);
        let c = current();
        if c.provider != p.id() {
            return Err("The provider changed while you were editing, so the balance wasn't saved.".into());
        }
        profile_endpoint(&c, p).map_err(|_| "Enter the endpoint's base URL first.".to_string())?;
        let mut b = lock(usage::global());
        set_balance_checked(p, &c, &mut b, amount, &expected, &usage::today())?;
    }
    cmd_ai_usage(window)
}

/* ---------------- shared accounting (v2.4.0) ---------------- */

/// The billing identity and credential tag of the account the form was showing (`expected`, from
/// `balance_rev`). Called with the account lock held.
fn shared_ctx(p: Provider, c: &Config, b: &mut usage::Book, expected: &str, d: &usage::Day) -> Result<(String, String), String> {
    const STALE: &str = "The provider's endpoint or key changed while you were editing, so nothing was changed. Check the account shown and try again.";
    if c.provider != p.id() {
        return Err(STALE.into());
    }
    let ep = profile_endpoint(c, p).map_err(|_| "Enter the endpoint's base URL first.".to_string())?;
    let id = usage::identity(p, ep.identity());
    let cred = account_cred(p, ep.identity(), secrets::epoch(p.id()), b, d);
    if expected != balance_rev(&id, cred.as_deref()) {
        return Err(STALE.into());
    }
    let cred = cred.ok_or_else(|| "The saved key can't be read. Enter the key again first.".to_string())?;
    Ok((id, cred))
}

fn shared_amount(s: &str, empty: &str) -> Result<i64, String> {
    usage::parse_balance(s).map_err(str::to_string)?.ok_or_else(|| empty.to_string())
}

/// Shared balance actions (opt-in; Local stays the default). `action`: "create" (a new account in
/// `folder` with the opening balance `amount`), "join" (`account` in `folder`), "leave" (back to
/// the local balance), "confirm" (after a key replacement), "topup" (`amount`), "correct" (the
/// absolute balance `amount`; `head`: the figures the owner was looking at), "rotate" (`head`),
/// "refresh", or "export" (queued records into `folder`). `expected`: `UsageView::balance_rev`.
/// Folder I/O runs here, off the main thread, and never under the ledger lock.
#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn cmd_ai_shared(
    window: tauri::WebviewWindow,
    profile: String,
    action: String,
    folder: Option<String>,
    account: Option<String>,
    amount: Option<String>,
    expected: Option<String>,
    head: Option<String>,
) -> Result<UsageView, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    let (folder, account, amount, expected, head) = (folder.unwrap_or_default(), account.unwrap_or_default(), amount.unwrap_or_default(), expected.unwrap_or_default(), head.unwrap_or_default());
    let d = usage::today();
    let book = usage::global();
    let eng = shared::engine();
    let mut notice = String::new();
    // Runs `f` with the account lock, the ledger lock and the checked identity and credential.
    let with = |f: &mut dyn FnMut(&mut usage::Book, &str, &str) -> Result<(), String>| -> Result<(), String> {
        let _account = lock(&state().account);
        let c = current();
        let mut b = lock(book);
        let (id, cred) = shared_ctx(p, &c, &mut b, &expected, &d)?;
        f(&mut b, &id, &cred)
    };
    // The linked account and folder (for actions that merge first).
    let link = || -> Result<shared::Link, String> {
        let mut l = None;
        with(&mut |b, id, _| {
            l = b.data.shared_links.get(id).cloned();
            Ok(())
        })?;
        l.ok_or_else(|| "This profile isn't linked to a shared account.".to_string())
    };
    match action.as_str() {
        "create" => {
            let amount = shared_amount(&amount, "Enter the account's opening balance.")?;
            let folder = shared::check_folder(&folder)?;
            let acct = shared::prepare_account(&folder)?;
            let r = with(&mut |b, id, cred| shared::create(b, id, cred, &folder, &acct, amount, &d));
            if r.is_err() {
                let _ = std::fs::remove_dir(shared::account_dir(&folder, &acct));
            }
            r?;
        }
        "join" => {
            let folder = shared::check_folder(&folder)?;
            with(&mut |b, id, cred| shared::join(b, id, cred, &folder, &account, &d))?;
        }
        "leave" => with(&mut |b, id, _| shared::leave(b, id, &d))?,
        "confirm" => with(&mut |b, id, cred| shared::confirm(b, id, cred, &d))?,
        "topup" => {
            let amount = shared_amount(&amount, "Enter the top-up amount.")?;
            with(&mut |b, id, cred| shared::topup(b, id, cred, amount, &d))?;
        }
        "correct" => {
            let amount = shared_amount(&amount, "Enter the balance shown by the provider.")?;
            let l = link()?;
            let merged = shared::merge_now(book, eng, &l.account, &l.folder, &d)?;
            let at = usage::now_ms();
            with(&mut |b, id, cred| {
                if b.data.shared_links.get(id) != Some(&l) {
                    return Err("The shared account changed while you were editing, so nothing was changed.".into());
                }
                shared::correct(b, id, cred, amount, &head, &merged, at, &d)
            })?;
        }
        "rotate" => {
            let l = link()?;
            let merged = shared::merge_now(book, eng, &l.account, &l.folder, &d)?;
            let at = usage::now_ms();
            let acct = shared::prepare_account(&l.folder)?;
            let r = with(&mut |b, id, cred| {
                if b.data.shared_links.get(id) != Some(&l) {
                    return Err("The shared account changed while you were editing, so nothing was changed.".into());
                }
                shared::rotate(b, id, cred, &head, &merged, at, &acct, &d)
            });
            if r.is_err() {
                let _ = std::fs::remove_dir(shared::account_dir(&l.folder, &acct));
            }
            r?;
        }
        "refresh" => {}
        "export" => {
            let n = shared::export(book, &folder, &d)?;
            notice = match n {
                0 => "There were no queued records to export.".into(),
                1 => "1 queued record was exported.".into(),
                n => format!("{n} queued records were exported."),
            };
        }
        _ => return Err("Unknown shared account action.".into()),
    }
    SHARED_STARTED.store(true, Ordering::SeqCst);
    shared::kick();
    let mut v = cmd_ai_usage(window)?;
    v.shared.notice = notice;
    Ok(v)
}

/// The shared accounts in a folder (their IDs only; nothing is read).
#[tauri::command]
pub async fn cmd_ai_shared_accounts(window: tauri::WebviewWindow, folder: String) -> Result<Vec<String>, String> {
    main_only(&window)?;
    let folder = shared::check_folder(&folder)?;
    Ok(shared::list_accounts(&folder))
}

/* ---------------- chat (Stage 2) ---------------- */

/// The most turns and text the page may send with one request (before trimming to the budget).
const MAX_CHAT_TURNS_IN: usize = 2000;
const MAX_CHAT_TEXT_IN: usize = 8 * 1024 * 1024;
/// Chat requests in flight at once (all conversations).
const MAX_CHATS: usize = 4;

struct ChatEntry {
    cancel: Arc<AtomicBool>,
    provider: Provider,
    conversation: String,
}

/// Cancels the chat requests that match. Their workers stop curl and send a final "cancelled".
fn cancel_chats(matches: impl Fn(&ChatEntry) -> bool) {
    for e in lock(&state().chats).values() {
        if matches(e) {
            e.cancel.store(true, Ordering::SeqCst);
        }
    }
}

/// Cancels every chat request (the main window is closing, or the page is unloading).
pub fn cancel_all_chats() {
    cancel_chats(|_| true);
}

/// Cancels the chat requests of a conversation (it was deleted, or the page switched away).
pub fn cancel_conversation(conversation: &str) {
    cancel_chats(|e| e.conversation == conversation);
}

fn conversation_id_is_valid(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// The input budget (tokens) for `model`: what its context window leaves after the reply, capped.
fn input_budget(c: &Config, p: Provider, ep: &Endpoint, model: &str, max_out: u32) -> (u64, u32) {
    let cache = {
        let _g = lock(&state().cache_lock);
        models::load()
    };
    let m = models::scoped(&cache, p.id(), ep.identity(), c.profiles.get(p).key_generation).and_then(|e| e.models.iter().find(|m| m.id == model).cloned());
    let max_out = match m.as_ref().and_then(|m| m.output_limit) {
        Some(l) if l > 0 && l < max_out as u64 => l as u32,
        _ => max_out,
    };
    let budget = match m.and_then(|m| m.context_window) {
        Some(w) if w > max_out as u64 + 1000 => (w - max_out as u64 - 1000).min(chat::MAX_INPUT_BUDGET),
        _ => chat::DEFAULT_INPUT_BUDGET,
    };
    (budget, max_out)
}

/// The context limit (bytes) for the current provider and model, and the input budget it came from.
fn context_limit(c: &Config) -> (usize, u64) {
    let budget = Provider::from_id(&c.provider)
        .and_then(|p| {
            let model = c.profiles.get(p).model.clone();
            let ep = profile_endpoint(c, p).ok()?;
            Some(input_budget(c, p, &ep, &model, c.max_output_tokens).0)
        })
        .unwrap_or(chat::DEFAULT_INPUT_BUDGET);
    (context::limit_for(budget), budget)
}

/// Checks the page's context items before anything is composed from them.
fn check_items(items: &[context::ItemIn]) -> Result<(), String> {
    if items.len() > 64 || items.iter().any(|i| i.text.len() > context::MAX_EDITOR_IN || i.label.len() > 4096 || i.reference.len() > 64) {
        return Err("The attached context is too large to prepare.".into());
    }
    if items.iter().filter_map(|i| i.full.as_ref()).map(|f| f.len()).sum::<usize>() > 8 * edit::MAX_TARGET_BYTES {
        return Err("The attached documents are too large to prepare.".into());
    }
    Ok(())
}

/// The system text a request is sent with (v2.4.0 Stage 1: one assembly, used for the budget plan
/// at preparation and admission, and for the request itself). A web search has a fixed text: the
/// custom instructions and edit rules never go with a search.
fn system_text(c: &Config, web: bool, write: bool, sources: bool, marked: bool, earlier_web: bool) -> String {
    let mut parts: Vec<&str> = Vec::new();
    if web {
        parts.push(search::SYSTEM);
        if sources {
            parts.push(context::PREAMBLE);
        }
        if marked {
            parts.push(context::SELECTION_NOTE);
        }
        if earlier_web {
            parts.push(search::EARLIER_TURNS);
        }
        return parts.join("\n\n");
    }
    if !sources && !write {
        return c.custom_instructions.clone();
    }
    if sources {
        parts.push(if write { context::PREAMBLE_WRITE } else { context::PREAMBLE });
    }
    if marked {
        parts.push(context::SELECTION_NOTE);
    }
    if write {
        parts.push(edit::RULES);
    }
    if !c.custom_instructions.trim().is_empty() {
        parts.push(&c.custom_instructions);
    }
    parts.join("\n\n")
}

/// The fixed characters a request with `comp` carries besides the message: its system text and the
/// rendered context (the nonce has a fixed length, so any nonce measures it). `mem_edit`: the
/// request carries a memory edit grant, so the memory edit rules go with its system text (Codex
/// 4A finding 1: the preview plans them as admission does).
fn fixed_chars(c: &Config, comp: &context::Composition, web: bool, write: bool, earlier_web: bool, mem_edit: bool) -> usize {
    let marked = comp.sources.iter().any(|s| s.selection == "marked");
    let block = if !context::has_block(comp) { 0 } else { context::render(comp, &context::nonce()).chars().count() };
    system_text(c, web, write, context::has_block(comp), marked, earlier_web).chars().count() + mem_rules(mem_edit).chars().count() + block
}

/// v2.4.0 Stage 4A: the rules added to the system text of a request with a memory edit grant.
fn mem_rules(mem_edit: bool) -> &'static str {
    if mem_edit {
        edit::MEMORY_RULES
    } else {
        ""
    }
}

/// v2.4.0 Stage 3: whether a composition with memory excerpts still fits the input budget with
/// the message (`mem`'s text), by the plan admission uses: excerpts that don't fit are left out.
fn memory_fits<'a>(c: &'a Config, budget: u64, web: bool, mem: Option<&'a context::ItemIn>) -> impl Fn(&context::Composition) -> bool + 'a {
    let write = c.write_enabled && !web;
    let n = mem.map(|m| m.text.chars().count()).unwrap_or(0);
    move |comp: &context::Composition| {
        let planned = if write { comp.clone() } else { comp.clone().read_only() };
        chat::plan(budget, fixed_chars(c, &planned, web, write, false, false), n, web).is_ok()
    }
}

/// Exactly what would be attached to a message now (the preview): the same composition
/// cmd_ai_chat_start makes from the same items. v2.4.0 Stage 1 (SEC-01/02): any non-empty
/// attachment gets a sealed handle bound to this window, conversation and composer draft, the
/// settings revision, the scope, provider, model and exact composition; cmd_ai_chat_start admits
/// an attachment only with it. With `draft_chars` (the message's length in characters) the
/// preview says when the message and its context exceed the model's input budget (`over`),
/// by the same plan admission uses (`web`: planned as a web search request).
#[tauri::command]
pub fn cmd_ai_context_prepare(
    window: tauri::WebviewWindow,
    items: Vec<context::ItemIn>,
    scope: Option<scope::Scope>,
    conversation_id: Option<String>,
    draft: Option<String>,
    draft_chars: Option<u64>,
    web: Option<bool>,
    typed: Option<String>,
) -> Result<context::Composition, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    let policy = state().revision.load(Ordering::SeqCst);
    check_items(&items)?;
    // v2.4.1: a message the page expanded (Keyword Aliases) is prepared for its expansion under
    // the saved aliases, which also gives its length; with no expansion now, it is stale.
    let expanded = match typed.as_deref() {
        Some(t) if t.len() <= MAX_CHAT_TEXT_IN => Some(alias::resolve(t, &c.aliases).ok_or(alias::STALE)?),
        Some(_) => return Err("The message is too long to send.".into()),
        None => None,
    };
    let draft_chars = match &expanded {
        Some(e) => Some(e.chars().count() as u64),
        None => draft_chars,
    };
    // `web` only plans the budget as a web search request would (its tool reserve, its fixed
    // system text); the preview itself is the one it always was.
    let web = web == Some(true);
    // v2.4.0 Stage 3: the memory item is not a source the scope names; it is composed after them.
    let (items, mem) = memory::split(items)?;
    if let (Some(e), Some(m)) = (&expanded, &mem) {
        if m.text != *e {
            return Err(alias::STALE.into());
        }
    }
    if let Some(s) = &scope {
        scope::check(s, &items, false)?;
        // v2.4.0 Stage 4A: shown in the preview as at Send.
        if s.memory_edit && !web && !c.write_enabled {
            return Err("Write access is off in Settings > AI Assistant: your memory file can't be changed.".into());
        }
    }
    let draft = draft.unwrap_or_default();
    if !scope::draft_id_ok(&draft) {
        return Err("Unknown message draft.".into());
    }
    let (limit, budget) = context_limit(&c);
    let none = scope::Scope::default();
    let consent_for = scope::draft_key(window.label(), conversation_id.as_deref().unwrap_or(""), &draft);
    let peer = web_peer(&c);
    let a = memory::assemble_for(&items, mem.as_ref(), &c.memory, scope.as_ref().unwrap_or(&none), &consent_for, web.then_some(peer.as_str()), limit, memory_fits(&c, budget, web, mem.as_ref()))?;
    let mem_edit = a.edit.is_some();
    let mut comp = a.comp;
    // v2.4.0 Stage 4A (Codex re-review): a memory edit grant is sealed with the tab's whole text
    // and the file's disk baseline as they are now (a digest; the text is not in the preview).
    if let Some(b) = &a.edit {
        comp.edit_base = edit::memory_edit_base(&comp, b)?;
    }
    let mut out = if c.write_enabled { comp.clone() } else { comp.clone().read_only() };
    out.memory_confirm = if a.needs_confirm { a.consent.clone() } else { String::new() };
    // Stage 4B (Codex 4B finding 2): a draft that asked for a memory excerpt with its web search
    // and has none that may go waits (shown in the preview; nothing is sealed for it).
    out.web_memory_hold = a.web_hold.clone();
    if let Some(n) = draft_chars {
        let write = c.write_enabled && !web;
        let planned = if write { comp.clone() } else { comp.clone().read_only() };
        out.over = chat::plan(budget, fixed_chars(&c, &planned, web, write, false, write && mem_edit), n.min(u32::MAX as u64) as usize, web).is_err();
    }
    if let (Some(s), Some(conv), Some(p)) = (&scope, conversation_id.as_deref(), Provider::from_id(&c.provider)) {
        // An attachment is sealed only for a named draft (Codex re-review 3): Send requires one.
        // An attachment of the memory file the user hasn't allowed for this message is not sealed.
        // v2.4.1 (Codex review 1): so is every message the page expanded, attachment or not: the
        // seal binds this expansion, the settings revision and the draft, and Send requires it.
        if (!items.is_empty() || mem.is_some() || expanded.is_some()) && !draft.is_empty() && conversation_id_is_valid(conv) && !a.needs_confirm && a.web_hold.is_empty() {
            let model = c.profiles.get(p).model.clone();
            let canon = comp.read_only();
            let f = scope::PrepFor { window: window.label(), conv, draft: &draft, policy, scope: s, provider: p.id(), model: &model, comp: &canon, memory: &a.stamp, alias: expanded.as_deref().unwrap_or("") };
            // One request per draft (Codex re-review 4): a consumed draft gets no new seal, and the
            // check and the seal happen under the ledger's lock, so no seal postdates consumption.
            let key = scope::draft_key(window.label(), conv, &draft);
            out.prep = lock(&state().preps).seal_unless_consumed(&key, history::now_ms(), |now| scope::prep_seal(&f, now))?;
        }
    }
    Ok(out)
}

/// Reads Vault files the user chose, through the checked Vault reader. `hidden`: the Vault
/// panel's hidden folders (a chosen file in one is accepted but labelled hidden).
#[tauri::command]
pub async fn cmd_ai_context_files(window: tauri::WebviewWindow, root: String, paths: Vec<String>, hidden: Vec<String>, hidden_files: Option<Vec<String>>) -> Result<context::FoundList, String> {
    main_only(&window)?;
    require_enabled()?;
    let hidden_files = hidden_files.unwrap_or_default();
    if paths.len() > 64 || hidden.len() > 10_000 || hidden_files.len() > 10_000 {
        return Err("Too many files.".into());
    }
    tauri::async_runtime::spawn_blocking(move || context::files(std::path::Path::new(&root), &paths, &hidden, &hidden_files)).await.map_err(|e| e.to_string())
}

/// Searches the Vault for context (AI only: the Vault panel's search is not touched). Hidden and
/// dot folders are always left out.
#[tauri::command]
pub async fn cmd_ai_context_search(window: tauri::WebviewWindow, root: String, query: String, hidden: Vec<String>, gen: u64, hidden_files: Option<Vec<String>>, by_name: Option<bool>) -> Result<context::FoundList, String> {
    main_only(&window)?;
    require_enabled()?;
    let hidden_files = hidden_files.unwrap_or_default();
    if hidden.len() > 10_000 || hidden_files.len() > 10_000 {
        return Err("Too many hidden folders.".into());
    }
    let exclude = memory::Alias::of(&current().memory);
    tauri::async_runtime::spawn_blocking(move || context::search_ex(std::path::Path::new(&root), &query, by_name.unwrap_or(false), &hidden, &hidden_files, gen, &exclude)).await.map_err(|e| e.to_string())
}

/// Stops an AI Vault search.
#[tauri::command]
pub fn cmd_ai_context_cancel(window: tauri::WebviewWindow, gen: u64) -> Result<(), String> {
    main_only(&window)?;
    context::cancel(gen);
    Ok(())
}

/// Opens a cited source, checked again now (see context::open): its path, and with `read` the
/// file's text read through the handle whose identity was checked (as cmd_vault_open_file gives
/// it). Works with the assistant off (it only opens a file in the editor, nothing is sent).
#[tauri::command]
pub async fn cmd_ai_source_open(window: tauri::WebviewWindow, root: String, source: context::SavedRef, read: bool) -> Result<serde_json::Value, String> {
    main_only(&window)?;
    tauri::async_runtime::spawn_blocking(move || {
        let o = context::open(std::path::Path::new(&root), &source, read, crate::MAX_FILE_BYTES)?;
        let data = match o.file {
            Some(f) => {
                let (content, encoding) = crate::fileio::decode(&f.bytes)?;
                serde_json::json!({ "path": o.path, "content": content, "encoding": encoding, "mtime": f.mtime, "size": f.size })
            }
            None => serde_json::Value::Null,
        };
        Ok(serde_json::json!({ "path": o.path, "data": data }))
    })
    .await
    .map_err(|e| e.to_string())?
}

/// What a message's sources are kept as (no text): shown with the message, saved with history.
fn source_meta(c: &context::Composition, mem_tag: &str) -> serde_json::Value {
    serde_json::Value::Array(
        c.sources
            .iter()
            .map(|s| {
                let mut m = serde_json::json!({
                    "label": s.label, "kind": s.kind, "name": s.name, "folder": s.folder, "part": s.part,
                    "unsaved": s.unsaved, "hidden": s.hidden, "truncated": s.truncated, "bytes": s.bytes,
                });
                if s.partial {
                    m["partial"] = true.into();
                }
                if s.memory {
                    // Codex Stage 3 finding 2: the association it came from, never its path.
                    m["memory"] = true.into();
                    m["memoryTag"] = mem_tag.into();
                    return m;
                }
                if s.kind == "editor" && context::is_tab_id(&s.reference) {
                    m["doc"] = s.reference.clone().into();
                }
                if s.kind == "editor" && !s.fid.is_empty() {
                    m["path"] = s.path.clone().into();
                    m["fid"] = s.fid.clone().into();
                }
                if s.kind == "vault" {
                    if let Some((v, rel, fid)) = context::fid_hex(&s.reference) {
                        m["ref"] = s.reference.clone().into();
                        m["vault"] = v.into();
                        m["rel"] = rel.into();
                        m["fid"] = fid.into();
                    }
                }
                m
            })
            .collect(),
    )
}

/// Starts a chat request: returns its id at once and streams events on `on_event`:
/// `start`, any number of `delta`, then exactly one `done`. The conversation's own messages are
/// sent, and with the last one the context the user attached (`context`, see context::compose:
/// editor snapshots, and Vault sources by reference), within the limits. `start` lists the
/// sources actually attached and any left out.
#[tauri::command]
pub fn cmd_ai_chat_start(
    window: tauri::WebviewWindow,
    conversation_id: String,
    turns: Vec<chat::Turn>,
    context: Option<Vec<context::ItemIn>>,
    edit_intent: Option<bool>,
    web_search: Option<bool>,
    scope: Option<scope::Scope>,
    prepared: Option<String>,
    draft: Option<String>,
    typed: Option<String>,
    alias_rev: Option<u64>,
    on_event: tauri::ipc::Channel<serde_json::Value>,
) -> Result<u64, serde_json::Value> {
    // Errors are text, except a refusal for an unknown price: an object naming the exact provider
    // and model that were refused, so the page can open that pair's rates (v2.3.0 corrective).
    main_only(&window)?;
    let c = current();
    // The settings revision this request is admitted under (SEC-02): read after the settings, so a
    // change between the two reads refuses the attachment rather than admitting it stale.
    let policy = state().revision.load(Ordering::SeqCst);
    let web = web_search == Some(true);
    let draft = draft.unwrap_or_default();
    if !scope::draft_id_ok(&draft) {
        return Err("Unknown message draft.".into());
    }
    if !c.enabled {
        return Err("The AI Assistant is off.".into());
    }
    if !conversation_id_is_valid(&conversation_id) {
        return Err("Unknown conversation.".into());
    }
    if turns.len() > MAX_CHAT_TURNS_IN || turns.iter().map(|t| t.text.len()).sum::<usize>() > MAX_CHAT_TEXT_IN {
        return Err("The conversation is too long to send. Start a new conversation.".into());
    }
    let p = Provider::from_id(&c.provider).ok_or("Choose a provider in Settings > AI Assistant first.")?;
    let model = c.profiles.get(p).model.clone();
    if model.is_empty() {
        return Err("Choose a model in Settings > AI Assistant first.".into());
    }
    let ep = profile_endpoint(&c, p).map_err(str::to_string)?;
    // The key and the credential state come from one read: the request's balance is the one
    // entered under this key record (Stage C).
    let (key, key_epoch) = secrets::load_with_epoch(p.id(), ep.identity());
    let billing = usage::identity(p, ep.identity());
    let billing_ep = ep.identity().to_string();
    if p != Provider::Compatible && key.is_none() {
        return Err("Enter an API key in Settings > AI Assistant first.".into());
    }
    let (budget, max_tokens) = input_budget(&c, p, &ep, &model, c.max_output_tokens);
    // v2.3.0 Stage C (REF-19): the request names the context the user chose, and carries exactly
    // what that context allows, checked here before anything is sent. A web search request is
    // allowed only with None, Current document or selected text only (REF-09).
    let scope = scope.ok_or("Choose a context for the message.")?;
    let items = context.unwrap_or_default();
    check_items(&items)?;
    // v2.4.0 Stage 3: the memory item is composed after the sources the scope names.
    let (mut items, mem) = memory::split(items)?;
    // v2.4.0 Stage 4B: memory goes with a web search only when asked for this draft (one excerpt,
    // with its own consent, checked below); never memory edit authority.
    if web && mem.is_some() && !scope.web_memory {
        return Err(memory::WEB_REFUSED.into());
    }
    scope::check(&scope, &items, web)?;
    let last_user = turns.last().filter(|t| t.role == chat::Role::User).ok_or("There is no message to send.")?.text.clone();
    // v2.4.1: a message the page expanded (Keyword Aliases) is admitted only under the settings
    // revision it was expanded with, and only when the saved aliases expand what was typed to
    // exactly the text sent. Checked once, here; nothing is expanded again. The alias supplies
    // text only: web search, write access and memory are decided as for any message.
    if let Some(t) = &typed {
        if t.len() > MAX_CHAT_TEXT_IN || alias_rev != Some(policy) {
            return Err(alias::STALE.into());
        }
        alias::check(t, &last_user, &c.aliases)?;
    }
    let expanded = if typed.is_some() { last_user.as_str() } else { "" };
    if mem.as_ref().is_some_and(|m| m.text != last_user) {
        return Err(scope::PREP_STALE.into());
    }
    let tool = if web {
        if !c.web_search {
            return Err("Web search is off. Turn it on in Settings > AI Assistant.".into());
        }
        let tool = search::support(p, &model).map_err(|(_, why)| why.to_string())?;
        search::check_query(&last_user)?;
        Some(tool)
    } else {
        None
    };
    // Web search requests never carry edit authority (Stage 5): no write rules, no whole texts.
    let write = c.write_enabled && !web;
    // v2.4.0 Stage 4A: a request to change the memory file needs write access and no web search
    // (refused here, before anything is prepared or sent).
    if scope.memory_edit && web {
        return Err(memory::EDIT_WEB.into());
    }
    if scope.memory_edit && !write {
        return Err("Write access is off in Settings > AI Assistant: your memory file can't be changed.".into());
    }
    if !write {
        // Read-only: the whole texts are not kept at all.
        for i in &mut items {
            i.full = None;
        }
    }
    let peer = format!("{}\u{1f}{}\u{1f}{}", p.id(), model, ep.identity());
    let a = memory::assemble_for(&items, mem.as_ref(), &c.memory, &scope, &scope::draft_key(window.label(), &conversation_id, &draft), web.then_some(peer.as_str()), context::limit_for(budget), memory_fits(&c, budget, web, mem.as_ref()))?;
    // Stage 4B (Codex 4B finding 2): an opted-in request goes only with its one excerpt.
    if !a.web_hold.is_empty() {
        return Err(a.web_hold.into());
    }
    if a.needs_confirm {
        return Err(if web { memory::WEB_ALLOW } else { "This attachment is your memory file. Allow it for this message, or remove it." }.into());
    }
    let cite_tag = a.tag.clone();
    let mem_edit = a.edit.clone();
    if scope.memory_edit && mem_edit.is_none() {
        return Err(memory::EDIT_TARGET.into());
    }
    let mut comp = a.comp;
    // v2.4.0 Stage 4A (Codex re-review): the memory tab's whole text and the file's disk baseline
    // now, digested as at preparation: the seal below admits it only if neither has changed.
    if let Some(b) = &mem_edit {
        comp.edit_base = edit::memory_edit_base(&comp, b)?;
    }
    // v2.4.0 Stage 1 (SEC-01/02, extending corrective A2 to every attachment): a request carries
    // only the attachment that was prepared (and shown) for this window, conversation, draft,
    // settings revision, context, provider and model, compared in the read-only form the model
    // reads; checked before anything is sent. None attaches nothing and needs no preparation.
    let attached = !items.is_empty() || mem.is_some();
    // v2.4.1 (Codex review 1): an expanded message needs its prepared grant even with nothing
    // attached (alias only, or a memory request with no excerpt to send), and consumes it.
    let sealed = attached || typed.is_some();
    if sealed {
        // Codex re-review 3: an attachment is granted to one named draft, for one request.
        if draft.is_empty() {
            return Err(scope::PREP_STALE.into());
        }
        let canon = comp.clone().read_only();
        let f = scope::PrepFor { window: window.label(), conv: &conversation_id, draft: &draft, policy, scope: &scope, provider: p.id(), model: &model, comp: &canon, memory: &a.stamp, alias: expanded };
        // With nothing attached, the only grant is the alias's: its refusal says so.
        scope::prep_check(prepared.as_deref(), &f, history::now_ms()).map_err(|e| if attached { e } else { alias::STALE.to_string() })?;
    }
    let comp = if write { comp } else { comp.read_only() };
    // REF-20: what this message and its reply could be derived from. A web search request sends
    // only the newest earlier turns this context allows (none from before Stage C, nothing from
    // Vault files, Vault search, open tabs or another document), and always the message just typed.
    let own = scope::own_class(&scope, &comp);
    let (turns, web_history) = if web { scope::web_turns(&turns, &own) } else { (turns, 0) };
    // v2.4.0 Stage 3: earlier memory-derived messages (and their replies) go again only with the
    // memory file they came from, verified, while memory is on; never with a web search.
    let active = if c.memory.enabled && c.memory.configured() { a.tag.as_str() } else { "" };
    let (mut turns, memory_omitted, derived_before) = {
        let (last, earlier) = turns.split_last().ok_or("There is no message to send.")?;
        // Codex Stage 3 finding 1: decided by the backend's own record, not the turns' provenance.
        let known = memory::ledger::view(&conversation_id, &c.memory.ledger);
        let (mut kept, n, d) = scope::memory_turns(earlier, if web { "" } else { active }, &known);
        kept.push(last.clone());
        (kept, n, d)
    };
    let class = scope::request_class(own, &turns[..turns.len() - 1]);
    let mem_k = if a.derived || derived_before { a.tag.clone() } else { String::new() };
    let prov_user = scope::bind_user_mem(&class, &mem_k, &last_user);
    // The memory ledger is written at admission (below), after every other check.
    let witness = c.memory.ledger.clone();
    let marked = comp.sources.iter().any(|s| s.selection == "marked");
    let block = context::render(&comp, &context::nonce());
    // Stage 4: what a proposal in the reply may be bound to (nothing in read-only mode).
    // v2.4.0 Stage 4A: under a memory edit grant, the memory file's tab is the only target.
    let targets = if write { edit::targets(&comp, mem_edit.as_ref()) } else { Vec::new() };
    // Codex 4A finding 1: a memory edit is admitted only with exactly one usable memory target
    // (its whole text, its disk baseline): refused here, before anything is recorded or sent.
    if let Some(b) = &mem_edit {
        edit::memory_admit(&targets, b, &comp.edit_base)?;
    }
    let memory_mode = mem_edit.is_some();
    let intent = write && (edit_intent == Some(true) || memory_mode);
    let mem_rules = mem_rules(memory_mode);
    // v2.4.0 Stage 1 (CTX-09): one plan with the preview's. The system text and instructions, the
    // rendered context, the message being sent and the tool reserve come first; earlier turns get
    // the rest (no floor). Fixed parts beyond the budget are refused here, before transport.
    let block_chars = if !context::has_block(&comp) { 0 } else { block.chars().count() };
    let planned = system_text(&c, web, write, context::has_block(&comp), marked, web_history > 0).chars().count() + mem_rules.chars().count() + block_chars;
    let history_tokens = chat::plan(budget, planned, chat::last_user_chars(&turns), tool.is_some())?;
    let (prepared_turns, omitted) = chat::prepare_turns(&turns, history_tokens);
    turns = prepared_turns;
    let omitted = omitted + memory_omitted;
    if turns.is_empty() {
        return Err("There is no message to send.".into());
    }
    let web_history = web_history.min(turns.len() - 1);
    if context::has_block(&comp) {
        if let Some(last) = turns.last_mut() {
            last.text = format!("{block}{}", last.text);
        }
    }
    let system = system_text(&c, web, write, context::has_block(&comp), marked, web_history > 0) + mem_rules;
    let sources = source_meta(&comp, &cite_tag);
    let skipped = serde_json::to_value(&comp.skipped).unwrap_or_default();
    let request = chat::ChatRequest { provider: p, endpoint: ep, model: model.clone(), system, turns, max_tokens, web_search: tool };
    let conv_for_edits = conversation_id.clone();
    let cancel = Arc::new(AtomicBool::new(false));
    // Admission (Codex re-review 3): with `chats` and then the ledger locked, a draft already
    // consumed is refused, the request limit is checked, and only then is anything changed:
    // the same conversation's request cancelled, this one entered, its draft consumed. A refusal
    // here changes nothing, so the user can send the same prepared attachment again.
    // Test builds only (feature test-hooks, process started with NOTEPADMD_TEST_HOOKS): refuse the
    // start here, after every check and before admission, optionally after a delay in ms, so the UI
    // can be tested against a backend refusal that follows a successful preparation.
    #[cfg(any(test, feature = "test-hooks"))]
    if let Some(v) = crate::vault::fault("ai-start-refuse") {
        if let Ok(ms) = v.parse::<u64>() {
            std::thread::sleep(std::time::Duration::from_millis(ms.min(5_000)));
        }
        return Err("ZQSYNTH refused start".into());
    }
    // Codex re-review 4: what is consumed is the draft (window, conversation, draft id), not the
    // seal, so a second seal prepared for the same draft is refused like the same seal twice.
    let spend_key = scope::draft_key(window.label(), &conversation_id, &draft);
    let spend = if sealed { Some(spend_key.as_str()) } else { None };
    let id = {
        let mut chats = lock(&state().chats);
        let mut preps = lock(&state().preps);
        preps.admit(spend, history::now_ms(), || -> Result<u64, String> {
            // One request per conversation: a newer one replaces it (so it isn't counted here).
            let busy = chats.values().filter(|e| e.conversation != conversation_id && !e.cancel.load(Ordering::SeqCst)).count();
            if busy >= MAX_CHATS {
                return Err("Too many replies are being written at once. Wait for one to finish.".into());
            }
            // Codex Stage 3 re-review: a memory-derived message is recorded as the last check of
            // admission, before anything is changed or sent. A refusal earlier leaves the ledger
            // as it was; a record that can't be written refuses the request and changes nothing.
            if !mem_k.is_empty() {
                memory::ledger::record(&conversation_id, &chat::Turn { role: chat::Role::User, text: last_user.clone(), web: false, prov: None }, "", &mem_k, &witness)?;
            }
            for e in chats.values() {
                if e.conversation == conversation_id {
                    e.cancel.store(true, Ordering::SeqCst);
                }
            }
            let id = state().next_chat.fetch_add(1, Ordering::SeqCst);
            chats.insert(id, ChatEntry { cancel: cancel.clone(), provider: p, conversation: conversation_id.clone() });
            Ok(id)
        })?
    };
    // Proposals belong to the conversation on screen: a message here retires the others' for good.
    edit::forget_other_conversations(&conv_for_edits);
    // Usage (v2.3.0 Stage B): recorded as in flight, never refused for its cost. Unknown pricing
    // or an exhausted balance doesn't stop a request; the cost is settled once, when it ends.
    let begin = usage::Begin { provider: p, model: model.clone(), web };
    let ticket = {
        let mut b = lock(usage::global());
        let today = usage::today();
        let cred = account_cred(p, billing_ep.as_str(), key_epoch, &mut b, &today);
        b.begin_tagged(&begin, &billing, cred.as_deref(), &c.rates, &today)
    };
    let generation = gen_of(p);
    let _ = on_event.send(serde_json::json!({ "type": "start", "requestId": id, "provider": p.id(), "model": model, "omittedTurns": omitted, "sources": sources, "skipped": skipped, "webSearch": web, "webHistory": web_history, "prov": { "user": prov_user } }));
    std::thread::spawn(move || {
        // Text is passed on only while the request is current: not cancelled, and the profile's
        // endpoint and key unchanged since it started.
        let live = |cancel: &AtomicBool| !cancel.load(Ordering::SeqCst) && gen_of(p) == generation;
        // The reply is kept (bounded) only when it may hold proposals.
        let mut reply = String::new();
        // Corrective A1: the exact text the page received, for the reply's provenance binding.
        // Bounded by what a web search could ever replay; a longer reply gets no binding.
        let mut said = String::new();
        let mut said_whole = true;
        // Codex Stage 3 finding 1: a memory-derived reply's whole text, whatever its outcome.
        let mut mem_said = String::new();
        let mut on_text = |t: &str| -> bool {
            if !live(&cancel) {
                return false;
            }
            if write && reply.len() + t.len() <= edit::MAX_REPLY_BYTES {
                reply.push_str(t);
            }
            let sent = on_event.send(serde_json::json!({ "type": "delta", "requestId": id, "text": t })).is_ok();
            if sent && !mem_k.is_empty() {
                mem_said.push_str(t);
            }
            if sent && said_whole {
                if said.len() + t.len() <= scope::WEB_TEXT_BYTES {
                    said.push_str(t);
                } else {
                    said_whole = false;
                    said = String::new();
                }
            }
            sent
        };
        // v2.3.0 Stage 2: "Searching the web…" only when the stream shows a search began.
        let progress = on_event.clone();
        let mut on_search = |n: u64| {
            if live(&cancel) {
                let _ = progress.send(serde_json::json!({ "type": "search", "requestId": id, "started": n }));
            }
        };
        let mut outcome = chat::stream_with(&request, key.as_deref(), &cancel, &mut on_text, &mut on_search);
        drop(key);
        if !live(&cancel) {
            outcome = chat::Outcome { status: "cancelled", finish: None, error: None, ..outcome };
        }
        // A search the provider won't run for this model: said plainly, never retried another way.
        if web && outcome.status == "error" && outcome.error.as_ref().is_some_and(|e| matches!(e.code.as_str(), "bad_request" | "unsupported" | "forbidden")) {
            outcome.error = Some(chat::ChatError::new(
                "search_unsupported",
                "The provider refused web search for this model or key. Nothing else was tried: send the message without web search, or choose another model.",
            ));
        }
        let cost = lock(usage::global()).finish(&ticket, &outcome);
        if ticket.share.is_some() {
            // Published later, off this thread's locks; the reply never waits for it.
            shared::kick();
        }
        lock(&state().chats).remove(&id);
        // Proposals: only from a complete reply, and only while write access is still on.
        let (mut shown, mut refused) = (Vec::new(), Vec::new());
        if write && outcome.status == "complete" && reply.len() < edit::MAX_REPLY_BYTES {
            let now = current();
            if now.enabled && now.write_enabled {
                // v2.3.0 Stage 3 (011): several proposals form one group (`edit::parse`), applied
                // together or not at all.
                let (ps, r) = edit::parse_in(&reply, &targets, &conv_for_edits, intent, memory_mode);
                shown = ps.iter().map(edit::Proposal::shown).collect();
                refused = r;
                edit::keep(ps);
            }
        }
        drop(reply);
        drop(targets);
        // A1: only a complete reply, whole, is bound (to its exact text); a stopped, failed or
        // over-long one is never replayed with a web search.
        let prov_reply = (outcome.status == "complete" && said_whole && !said.trim().is_empty()).then(|| scope::bind_reply(&class, &prov_user, &said));
        drop(said);
        if !mem_k.is_empty() && !mem_said.is_empty() {
            // If this fails, the message it answers is recorded, which takes the exchange out.
            let _ = memory::ledger::record(&conversation_id, &chat::Turn { role: chat::Role::Assistant, text: std::mem::take(&mut mem_said), web: false, prov: None }, &last_user, &mem_k, &witness);
        }
        let _ = on_event.send(serde_json::json!({
            "type": "done",
            "requestId": id,
            "status": outcome.status,
            "finish": outcome.finish,
            "usage": outcome.usage,
            "usageState": outcome.usage.state(),
            "error": outcome.error,
            "proposals": shown,
            "refused": refused,
            "editIntent": intent,
            "webSearch": web,
            "citations": if web { serde_json::to_value(&outcome.citations).unwrap_or_default() } else { serde_json::Value::Null },
            "webOutcome": if web { serde_json::json!(outcome.web_outcome()) } else { serde_json::Value::Null },
            "cost": cost,
            "prov": prov_reply.map(|r| serde_json::json!({ "reply": r })),
        }));
    });
    Ok(id)
}

/// Applies a proposal (Stage 4): it is used up whatever the outcome. `doc`, `path`, `text`: the
/// target tab as it is now (the page's own state, after any pending edit was taken in). Returns the
/// text to put in the tab, or the new note; nothing is written to disk.
#[tauri::command]
pub fn cmd_ai_edit_apply(
    window: tauri::WebviewWindow,
    id: String,
    doc: Option<String>,
    path: Option<String>,
    text: Option<String>,
    auto: bool,
    root: Option<String>,
) -> Result<edit::Applied, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    if !c.write_enabled {
        edit::clear();
        return Err("Write access is off in Settings > AI Assistant.".into());
    }
    if id.len() > 64 || text.as_ref().is_some_and(|t| t.len() > edit::MAX_TARGET_BYTES) {
        return Err("This change has expired.".into());
    }
    let now = match (&doc, &text) {
        (Some(d), Some(t)) => Some(edit::Now { doc: d, path: path.as_deref().unwrap_or(""), text: t }),
        _ => None,
    };
    edit::apply(&id, now, auto, c.approval_required, root.as_deref())
}

/// One proposal of a grouped Apply and its target tab now (see `cmd_ai_edit_apply_group`).
#[derive(serde::Deserialize)]
pub struct GroupArg {
    pub id: String,
    pub doc: Option<String>,
    pub path: Option<String>,
    pub text: Option<String>,
}

/// v2.3.0 Stage 3 (011): applies the proposals of one reply as one operation. `group`: the
/// identity the reply's proposals were given; `items` must be exactly its members (see
/// `edit::apply_group`). Every target is checked first; only when all pass are they used up and
/// their texts returned (in order). When one fails, nothing is returned, no document is changed and
/// the group's members are used up. Nothing is written to disk.
#[tauri::command]
pub fn cmd_ai_edit_apply_group(
    window: tauri::WebviewWindow,
    group: String,
    items: Vec<GroupArg>,
    auto: bool,
    root: Option<String>,
) -> Result<Vec<edit::Applied>, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    if !c.write_enabled {
        edit::clear();
        return Err("Write access is off in Settings > AI Assistant.".into());
    }
    if items.is_empty()
        || items.len() > edit::MAX_GROUP
        || items.iter().any(|i| i.id.len() > 64 || i.text.as_ref().is_some_and(|t| t.len() > edit::MAX_TARGET_BYTES))
    {
        return Err("These changes have expired.".into());
    }
    let items_now: Vec<edit::GroupItem> = items
        .iter()
        .map(|i| edit::GroupItem {
            id: &i.id,
            now: match (&i.doc, &i.text) {
                (Some(d), Some(t)) => Some(edit::Now { doc: d, path: i.path.as_deref().unwrap_or(""), text: t }),
                _ => None,
            },
        })
        .collect();
    edit::apply_group(&group, &items_now, auto, c.approval_required, root.as_deref())
}

/// A proposal for a Vault file chosen by name: checks the file again (same Vault as `root`, the
/// folder now; still inside it without links; same file and bytes) and returns it read through
/// that check, for the page to open (or reuse) its tab before applying. Nothing is written.
#[tauri::command]
pub async fn cmd_ai_edit_target(window: tauri::WebviewWindow, id: String, root: Option<String>) -> Result<serde_json::Value, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    if !c.write_enabled {
        edit::clear();
        return Err("Write access is off in Settings > AI Assistant.".into());
    }
    if id.len() > 64 {
        return Err("This change has expired.".into());
    }
    tauri::async_runtime::spawn_blocking(move || {
        let (path, bytes, st) = edit::vault_target(&id, root.as_deref())?;
        let (content, encoding) = crate::fileio::decode(&bytes)?;
        Ok(serde_json::json!({ "path": path, "content": content, "encoding": encoding, "mtime": st.mtime, "size": st.size }))
    })
    .await
    .map_err(|e| e.to_string())?
}

/// Rejects a proposal (it can't be applied afterwards).
#[tauri::command]
pub fn cmd_ai_edit_reject(window: tauri::WebviewWindow, id: String) -> Result<bool, String> {
    main_only(&window)?;
    Ok(edit::reject(&id))
}

/// Forgets a conversation's proposals (a new or another conversation was opened, or it was deleted).
#[tauri::command]
pub fn cmd_ai_edit_forget(window: tauri::WebviewWindow, conversation_id: String) -> Result<usize, String> {
    main_only(&window)?;
    edit::forget_conversation(&conversation_id);
    Ok(edit::pending())
}

/// Stops a chat request. Its final event says "cancelled".
#[tauri::command]
pub fn cmd_ai_chat_cancel(window: tauri::WebviewWindow, request_id: u64) -> Result<(), String> {
    main_only(&window)?;
    if let Some(e) = lock(&state().chats).get(&request_id) {
        e.cancel.store(true, Ordering::SeqCst);
    }
    Ok(())
}

/// Stops every chat request (the page is unloading).
#[tauri::command]
pub fn cmd_ai_chat_cancel_all(window: tauri::WebviewWindow) -> Result<(), String> {
    main_only(&window)?;
    cancel_all_chats();
    Ok(())
}

/// How many chat requests are still running (their workers haven't finished). For tests.
#[tauri::command]
pub fn cmd_ai_chat_active(window: tauri::WebviewWindow) -> Result<usize, String> {
    main_only(&window)?;
    Ok(lock(&state().chats).len())
}

/* ---------------- chat history (Stage 2) ---------------- */

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryList {
    /// History is on in Settings.
    enabled: bool,
    /// History is off: how many saved conversations are hidden (until cleared).
    hidden_count: usize,
    /// The file can't be read: why (history is read-only until cleared).
    problem: Option<String>,
    conversations: Vec<history::Summary>,
}

fn require_enabled() -> Result<Config, String> {
    let c = current();
    if !c.enabled {
        return Err("The AI Assistant is off.".into());
    }
    Ok(c)
}

fn require_history() -> Result<Config, String> {
    let c = require_enabled()?;
    if !c.history_enabled {
        return Err("Chat history is off in Settings > AI Assistant.".into());
    }
    Ok(c)
}

/// The saved conversations, newest first, matching `query` (title or text) when given.
#[tauri::command]
pub fn cmd_ai_history_list(window: tauri::WebviewWindow, query: String) -> Result<HistoryList, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    let mut h = lock(history::global());
    let days = c.history_retention_days;
    if !c.history_enabled {
        return Ok(HistoryList { enabled: false, hidden_count: h.count(days), problem: None, conversations: vec![] });
    }
    match h.list(days, &query) {
        Ok(conversations) => Ok(HistoryList { enabled: true, hidden_count: 0, problem: None, conversations }),
        Err(p) => Ok(HistoryList { enabled: true, hidden_count: 0, problem: Some(history::problem_message(p)), conversations: vec![] }),
    }
}

#[tauri::command]
pub fn cmd_ai_history_get(window: tauri::WebviewWindow, id: String) -> Result<Option<history::Conversation>, String> {
    main_only(&window)?;
    let c = require_history()?;
    // A conversation reopened from history shows its replies as text only: proposals made in it
    // earlier are retired, whatever the page does.
    edit::forget_conversation(&id);
    lock(history::global()).get(c.history_retention_days, &id).map_err(history::problem_message)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PutResult {
    saved: bool,
    title: Option<String>,
}

/// Saves a conversation. With history off nothing is written ({saved: false}).
#[tauri::command]
pub fn cmd_ai_history_put(window: tauri::WebviewWindow, conversation: history::Conversation) -> Result<PutResult, String> {
    main_only(&window)?;
    let c = require_enabled()?;
    if !c.history_enabled {
        return Ok(PutResult { saved: false, title: None });
    }
    let title = lock(history::global()).put(c.history_retention_days, conversation)?;
    Ok(PutResult { saved: title.is_some(), title })
}

#[tauri::command]
pub fn cmd_ai_history_rename(window: tauri::WebviewWindow, id: String, title: String) -> Result<String, String> {
    main_only(&window)?;
    let c = require_history()?;
    lock(history::global()).rename(c.history_retention_days, &id, &title)
}

/// Deletes a conversation, stopping its reply first if one is being written.
#[tauri::command]
pub fn cmd_ai_history_delete(window: tauri::WebviewWindow, id: String) -> Result<(), String> {
    main_only(&window)?;
    let c = require_history()?;
    cancel_conversation(&id);
    edit::forget_conversation(&id);
    lock(history::global()).delete(c.history_retention_days, &id)
}

/// Deletes all chat history (works with history or the assistant off). Stops replies in progress.
#[tauri::command]
pub fn cmd_ai_history_clear(window: tauri::WebviewWindow) -> Result<(), String> {
    main_only(&window)?;
    cancel_all_chats();
    edit::clear();
    lock(history::global()).clear()
}

/// Exports a conversation as Markdown to a file the user picks. Returns the path, or None when the
/// dialog was cancelled.
#[tauri::command]
pub async fn cmd_ai_history_export(window: tauri::WebviewWindow, id: String) -> Result<Option<String>, String> {
    main_only(&window)?;
    let c = require_history()?;
    let conv = lock(history::global()).get(c.history_retention_days, &id).map_err(history::problem_message)?.ok_or("The conversation wasn't found.")?;
    let md = history::to_markdown(&conv);
    let name: String = conv.title.chars().map(|ch| if r#"\/:*?"<>|"#.contains(ch) || ch.is_control() { ' ' } else { ch }).collect();
    let name = format!("{}.md", name.trim().trim_end_matches('.').chars().take(80).collect::<String>().trim());
    let name = if name == ".md" { "Conversation.md".to_string() } else { name };
    let path = match fixture_export_path() {
        Some(p) => Some(p),
        None => crate::savedialog::cmd_save_dialog(window, vec![crate::savedialog::Filter::new("Markdown", &["md"])], Some(name)).await?,
    };
    let Some(path) = path else { return Ok(None) };
    crate::fileio::save_file(std::path::Path::new(&path), md.as_bytes())?;
    Ok(Some(path))
}

/// Test builds only: export writes here instead of asking (the e2e suite can't drive the dialog).
fn fixture_export_path() -> Option<String> {
    if !cfg!(feature = "ai-fixture") {
        return None;
    }
    std::env::var("NOTEPADMD_AI_EXPORT_PATH").ok().filter(|p| !p.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    const EP: &str = "https://api.openai.com/v1";
    const KEY_A: &str = "sk-synthetic-account-A-0000000000";
    const KEY_B: &str = "sk-synthetic-account-B-1111111111";

    fn set_ro(p: &std::path::Path, ro: bool) {
        let mut perm = std::fs::metadata(p).unwrap().permissions();
        perm.set_readonly(ro);
        std::fs::set_permissions(p, perm).unwrap();
    }

    /// Codex 4A finding 1: the preview and admission plan the memory edit rules the same way.
    #[test]
    fn memory_edit_rules_are_planned_in_the_budget() {
        let c = openai_config();
        let comp = context::Composition::default();
        let with = fixed_chars(&c, &comp, false, true, false, true);
        let without = fixed_chars(&c, &comp, false, true, false, false);
        assert_eq!(with - without, edit::MEMORY_RULES.chars().count());
        assert_eq!(mem_rules(true), edit::MEMORY_RULES);
        assert_eq!(mem_rules(false), "");
    }

    fn openai_config() -> Config {
        let mut c = Config::default();
        c.enabled = true;
        c.provider = "openai".into();
        c.profiles.openai.model = "gpt-4.1".into();
        c
    }

    /// The balance view and form token for a profile now, as `cmd_ai_usage` works them out.
    fn shown(p: Provider, c: &Config, book: &mut usage::Book) -> (usage::BalanceView, String) {
        let d = usage::today();
        let ep = profile_endpoint(c, p).unwrap();
        let id = usage::identity(p, ep.identity());
        let cred = account_cred(p, ep.identity(), secrets::epoch(p.id()), book, &d);
        (book.balance_tagged(Some(&id), cred.as_deref(), &d), balance_rev(&id, cred.as_deref()))
    }

    fn enter(p: Provider, c: &Config, book: &Mutex<usage::Book>, amount: i64) {
        let rev = shown(p, c, &mut lock(book)).1;
        set_balance_checked(p, c, &mut lock(book), Some(amount * usage::MICRO), &rev, &usage::today()).unwrap();
    }

    #[test]
    fn a_failed_ledger_write_after_a_key_change_never_brings_back_the_earlier_balance() {
        secrets::tests::with_data_dir(|d| {
            let path = d.join("ai-usage.json");
            let c = openai_config();
            let id = usage::identity(Provider::OpenAi, EP);
            for removal in [false, true] {
                let book = Mutex::new(usage::Book::new(Some(path.clone())));
                secrets::save("openai", EP, KEY_A).unwrap();
                enter(Provider::OpenAi, &c, &book, 10);
                assert_eq!(shown(Provider::OpenAi, &c, &mut lock(&book)).0.text, "$10.00");
                // The ledger can't be written; the key is replaced (or removed); the app then exits.
                set_ro(&path, true);
                if removal {
                    secrets::clear("openai").unwrap();
                } else {
                    secrets::save("openai", EP, KEY_B).unwrap();
                }
                let what = if removal { "removed" } else { "saved" };
                let e = after_key_change(Provider::OpenAi, Some(&id), &book, || Ok(c.clone()), what).unwrap_err();
                assert!(e.starts_with(&format!("The key was {what}, but the usage file")) && !e.contains("rolled back"), "{e}");
                drop(book);
                set_ro(&path, false);
                // Next launch: the old balance is still in the file, and can't be used.
                let raw = std::fs::read_to_string(&path).unwrap();
                assert!(raw.contains("10000000"), "the write really failed");
                let mut b = usage::Book::new(Some(path.clone()));
                let (v, _) = shown(Provider::OpenAi, &c, &mut b);
                assert_eq!((v.text.as_str(), v.configured, v.reenter, v.remaining), ("Not configured", false, true, None), "removal={removal}");
                for k in [KEY_A, KEY_B] {
                    assert!(!raw.contains(k), "no key in the ledger");
                }
                let _ = std::fs::remove_file(&path);
            }
        });
    }

    #[test]
    fn key_replacement_and_removal_unconfigure_the_balance_and_report_each_failed_write() {
        secrets::tests::with_data_dir(|d| {
            let path = d.join("ai-usage.json");
            let c = openai_config();
            let id = usage::identity(Provider::OpenAi, EP);
            let book = Mutex::new(usage::Book::new(Some(path.clone())));
            secrets::save("openai", EP, KEY_A).unwrap();
            enter(Provider::OpenAi, &c, &book, 10);
            // Success: replaced, the ledger tidied (baseline gone on disk too).
            secrets::save("openai", EP, KEY_B).unwrap();
            after_key_change(Provider::OpenAi, Some(&id), &book, || Ok(c.clone()), "saved").unwrap();
            assert_eq!(shown(Provider::OpenAi, &c, &mut lock(&book)).0.text, "Not configured");
            assert!(!shown(Provider::OpenAi, &c, &mut lock(&book)).0.reenter);
            assert!(!std::fs::read_to_string(&path).unwrap().contains("10000000"));
            // A balance under key B; a model-only switch keeps it (same account and form token).
            enter(Provider::OpenAi, &c, &book, 7);
            let before = shown(Provider::OpenAi, &c, &mut lock(&book));
            let mut c2 = c.clone();
            c2.profiles.openai.model = "gpt-4o-mini".into();
            c2.profiles.openai.model_manual = true;
            let after = shown(Provider::OpenAi, &c2, &mut lock(&book));
            assert_eq!((after.0.text.as_str(), &after.1), ("$7.00", &before.1));
            // The key is saved, then the settings file can't be written: reported as such, the
            // key change stands, and the old balance is gone.
            secrets::save("openai", EP, KEY_A).unwrap();
            let e = after_key_change(Provider::OpenAi, Some(&id), &book, || Err("x".into()), "saved").unwrap_err();
            assert!(e.contains("key was saved") && e.contains("AI settings file"), "{e}");
            assert_eq!(secrets::load("openai", EP).as_deref(), Some(KEY_A));
            assert_eq!(shown(Provider::OpenAi, &c, &mut lock(&book)).0.text, "Not configured");
            // Both writes fail.
            enter(Provider::OpenAi, &c, &book, 3);
            set_ro(&path, true);
            secrets::clear("openai").unwrap();
            let e = after_key_change(Provider::OpenAi, Some(&id), &book, || Err("x".into()), "removed").unwrap_err();
            set_ro(&path, false);
            assert!(e.contains("key was removed") && e.contains("neither"), "{e}");
            drop(book);
            let mut b = usage::Book::new(Some(path.clone()));
            assert_eq!(shown(Provider::OpenAi, &c, &mut b).0.text, "Not configured");
            // A crash right after the key write (nothing else written) reads the same way.
            secrets::save("openai", EP, KEY_B).unwrap();
            let book = Mutex::new(b);
            enter(Provider::OpenAi, &c, &book, 9);
            drop(book);
            secrets::save("openai", EP, KEY_A).unwrap();
            assert_eq!(shown(Provider::OpenAi, &c, &mut usage::Book::new(Some(path))).0.text, "Not configured");
        });
    }

    #[test]
    fn a_stale_balance_form_saves_nothing_for_either_account() {
        secrets::tests::with_data_dir(|d| {
            let path = d.join("ai-usage.json");
            let day = usage::today();
            let mut a = Config::default();
            a.enabled = true;
            a.provider = "compatible".into();
            a.profiles.compatible.base_url = "https://a.example/v1".into();
            a.profiles.compatible.model = "m".into();
            let mut bcfg = a.clone();
            bcfg.profiles.compatible.base_url = "https://b.example/v1".into();
            let book = Mutex::new(usage::Book::new(Some(path.clone())));
            let p = Provider::Compatible;
            enter(p, &a, &book, 4);
            enter(p, &bcfg, &book, 6);
            // Editing began on endpoint A; the endpoint is now B.
            let rev_a = shown(p, &a, &mut lock(&book)).1;
            let e = set_balance_checked(p, &bcfg, &mut lock(&book), Some(99 * usage::MICRO), &rev_a, &day).unwrap_err();
            assert!(e.contains("changed while you were editing"), "{e}");
            assert_eq!(shown(p, &a, &mut lock(&book)).0.text, "$4.00");
            assert_eq!(shown(p, &bcfg, &mut lock(&book)).0.text, "$6.00");
            // Unchanged endpoint: saved to A only.
            set_balance_checked(p, &a, &mut lock(&book), Some(5 * usage::MICRO), &rev_a, &day).unwrap();
            assert_eq!(shown(p, &a, &mut lock(&book)).0.text, "$5.00");
            assert_eq!(shown(p, &bcfg, &mut lock(&book)).0.text, "$6.00");
            // The key changes while editing (A, keyless until now): stale too, nothing saved.
            let rev_a = shown(p, &a, &mut lock(&book)).1;
            secrets::save("compatible", "https://a.example/v1", KEY_A).unwrap();
            assert!(set_balance_checked(p, &a, &mut lock(&book), Some(MICRO_TEST), &rev_a, &day).is_err());
            let ida = usage::identity(p, "https://a.example/v1");
            let raw = std::fs::read_to_string(&path).unwrap();
            assert!(raw.contains("5000000") && raw.contains("6000000") && !raw.contains(&MICRO_TEST.to_string()));
            assert!(raw.contains(&ida));
            // A model-only change keeps the form current.
            let mut a2 = a.clone();
            a2.profiles.compatible.model = "other".into();
            let rev = shown(p, &a, &mut lock(&book)).1;
            set_balance_checked(p, &a2, &mut lock(&book), Some(2 * usage::MICRO), &rev, &day).unwrap();
            assert_eq!(shown(p, &a, &mut lock(&book)).0.text, "$2.00");
            // A made-up token (direct call) is refused.
            assert!(set_balance_checked(p, &a, &mut lock(&book), Some(MICRO_TEST), "0000", &day).is_err());
            assert!(set_balance_checked(p, &a, &mut lock(&book), Some(MICRO_TEST), "", &day).is_err());
        });
    }
    const MICRO_TEST: i64 = 1_234_560_000;

    #[test]
    fn it9_balances_carry_over_only_when_the_key_record_is_older_than_the_balance() {
        secrets::tests::with_data_dir(|d| {
            let path = d.join("ai-usage.json");
            let c = openai_config();
            let day = usage::today();
            let id = usage::identity(Provider::OpenAi, EP);
            // it9: key saved, then a balance entered (untagged ledger entry).
            secrets::tests::save_untagged("openai", EP, KEY_A);
            std::thread::sleep(std::time::Duration::from_millis(30));
            usage::Book::new(Some(path.clone())).set_balance_tagged(&id, "", Some(8 * usage::MICRO), &day).unwrap();
            let mut b = usage::Book::new(Some(path.clone()));
            assert_eq!(shown(Provider::OpenAi, &c, &mut b).0.text, "$8.00", "carried over");
            assert!(matches!(secrets::epoch("openai"), secrets::Epoch::Tagged(_)), "record adopted");
            assert_eq!(secrets::load("openai", EP).as_deref(), Some(KEY_A));
            drop(b);
            assert_eq!(shown(Provider::OpenAi, &c, &mut usage::Book::new(Some(path.clone()))).0.text, "$8.00", "bound on disk");
            let _ = std::fs::remove_file(&path);
            // it9: balance entered, then the key replaced and the ledger write lost: key newer.
            usage::Book::new(Some(path.clone())).set_balance_tagged(&id, "", Some(8 * usage::MICRO), &day).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(30));
            secrets::tests::save_untagged("openai", EP, KEY_B);
            let mut b = usage::Book::new(Some(path.clone()));
            let v = shown(Provider::OpenAi, &c, &mut b).0;
            assert_eq!((v.text.as_str(), v.reenter), ("Not configured", true));
            assert!(matches!(secrets::epoch("openai"), secrets::Epoch::Legacy { .. }), "left as it was");
            // A new balance can be entered: the record is tagged then.
            let rev = shown(Provider::OpenAi, &c, &mut b).1;
            set_balance_checked(Provider::OpenAi, &c, &mut b, Some(2 * usage::MICRO), &rev, &day).unwrap();
            assert_eq!(shown(Provider::OpenAi, &c, &mut b).0.text, "$2.00");
            let _ = std::fs::remove_file(&path);
            // it9: key removed (file deleted) with the ledger write lost: no carry-over.
            secrets::tests::save_untagged("openai", EP, KEY_A);
            std::thread::sleep(std::time::Duration::from_millis(30));
            usage::Book::new(Some(path.clone())).set_balance_tagged(&id, "", Some(8 * usage::MICRO), &day).unwrap();
            std::fs::remove_file(d.join("ai-keys").join("openai.bin")).unwrap();
            assert_eq!(shown(Provider::OpenAi, &c, &mut usage::Book::new(Some(path.clone()))).0.text, "Not configured");
            let _ = std::fs::remove_file(&path);
            // Compatible: a record for another endpoint doesn't carry over this endpoint's balance.
            let mut cc = Config::default();
            cc.enabled = true;
            cc.provider = "compatible".into();
            cc.profiles.compatible.base_url = "https://b.example/v1".into();
            secrets::tests::save_untagged("compatible", "https://a.example/v1", KEY_A);
            std::thread::sleep(std::time::Duration::from_millis(30));
            let idb = usage::identity(Provider::Compatible, "https://b.example/v1");
            usage::Book::new(Some(path.clone())).set_balance_tagged(&idb, "", Some(8 * usage::MICRO), &day).unwrap();
            assert_eq!(shown(Provider::Compatible, &cc, &mut usage::Book::new(Some(path.clone()))).0.text, "Not configured");
            // An unreadable record: no balance, and none can be entered.
            std::fs::write(d.join("ai-keys").join("openai.bin"), b"garbage").unwrap();
            let mut b = usage::Book::new(Some(path.clone()));
            let rev = shown(Provider::OpenAi, &c, &mut b).1;
            let e = set_balance_checked(Provider::OpenAi, &c, &mut b, Some(MICRO_TEST), &rev, &day).unwrap_err();
            assert!(e.contains("can't be read"), "{e}");
        });
    }

    #[test]
    fn defaults_are_off_and_unconfigured() {
        let c = Config::default();
        assert!(!c.enabled);
        assert_eq!(c.provider, "");
        assert_eq!(c.profiles, Profiles::default());
        assert!(!c.write_enabled && c.approval_required && !c.web_search && c.history_enabled);
        assert_eq!((c.default_context.as_str(), c.max_output_tokens, c.history_retention_days), ("auto", 4096, 0));
        assert!(c.custom_instructions.is_empty());
        assert!(field_errors(&c).is_empty());
    }

    /// MIG-01 (v2.4.0 Stage 1): an older default context is normalized once and idempotently. None
    /// keeps its document exclusion, Selection stays narrow, the former broad defaults convey no
    /// standing grant (they become `auto`), anything unknown goes to the default; nothing else in
    /// the file changes.
    #[test]
    fn legacy_default_context_is_normalized_idempotently() {
        for (old, want) in [("none", "none"), ("selection", "selection"), ("auto", "auto"), ("document", "auto"), ("tabs", "auto"), ("vaultFiles", "auto"), ("vaultSearch", "auto"), ("everything", "auto"), ("", "auto")] {
            let c = Config { default_context: old.into(), custom_instructions: "keep me".into(), max_output_tokens: 2048, web_search: true, ..Config::default() };
            let once = sanitize(c.clone());
            assert_eq!(once.default_context, want, "{old}");
            assert_eq!((once.custom_instructions.as_str(), once.max_output_tokens, once.web_search), ("keep me", 2048, true), "{old}: other settings kept");
            assert_eq!(sanitize(once.clone()), once, "{old}: idempotent");
            assert!(field_errors(&once).is_empty());
        }
        // The page may no longer save a broad default; the legacy values are normalized first.
        for m in LEGACY_BROAD_CONTEXTS {
            assert!(!CONTEXT_MODES.contains(&m));
            let mut c = Config { default_context: m.into(), ..Config::default() };
            legacy_context(&mut c);
            assert_eq!(c.default_context, "auto");
        }
    }

    #[test]
    fn invalid_values_are_reported_and_sanitised() {
        let mut c = Config {
            provider: "evil".into(),
            default_context: "everything".into(),
            max_output_tokens: 10,
            history_retention_days: 3,
            custom_instructions: "x".repeat(MAX_INSTRUCTIONS + 1),
            ..Config::default()
        };
        c.profiles.compatible.base_url = "http://192.168.0.2/v1".into();
        c.profiles.openai.model = "bad model".into();
        let fields: Vec<_> = field_errors(&c).into_iter().map(|(f, _)| f).collect();
        for f in [
            "provider",
            "defaultContext",
            "maxOutputTokens",
            "historyRetentionDays",
            "customInstructions",
            "profiles.compatible.baseUrl",
            "profiles.openai.model",
        ] {
            assert!(fields.contains(&f), "{f} in {fields:?}");
        }
        let s = sanitize(c);
        assert!(field_errors(&s).is_empty());
        assert_eq!(s.provider, "");
        assert_eq!(s.profiles.compatible.base_url, "");
        assert_eq!(s.profiles.openai.model, "");
    }

    #[test]
    fn a_newer_or_broken_file_loads_as_off() {
        secrets::tests::with_data_dir(|d| {
            let p = d.join("ai-config.json");
            std::fs::write(&p, r#"{"version":2,"enabled":true,"provider":"openai"}"#).unwrap();
            assert!(!load().enabled);
            std::fs::write(&p, "{not json").unwrap();
            assert!(!load().enabled);
            std::fs::write(&p, r#"{"version":1,"enabled":true,"provider":"gemini","maxOutputTokens":999999}"#).unwrap();
            let c = load();
            assert!(c.enabled);
            assert_eq!(c.provider, "gemini");
            assert_eq!(c.max_output_tokens, DEFAULT_OUTPUT_TOKENS);
            assert!(!c.write_enabled && c.approval_required, "missing fields take the safe defaults");
        });
    }

    /// v2.4.1: Keyword Aliases are off and empty in an older file; malformed alias data loses only
    /// the entries that are malformed, never another setting; the largest valid list saves and
    /// loads back whole.
    #[test]
    fn keyword_aliases_load_save_and_sanitize() {
        secrets::tests::with_data_dir(|d| {
            let p = d.join("ai-config.json");
            std::fs::write(&p, r#"{"version":1,"enabled":true,"provider":"gemini"}"#).unwrap();
            let c = load();
            assert!(c.enabled && c.aliases == alias::Aliases::default());
            std::fs::write(&p, r#"{"version":1,"enabled":true,"provider":"gemini","customInstructions":"Be brief.","aliases":{"enabled":true,"items":[{"keyword":"ok","instruction":"Fine."},{"keyword":"bad word","instruction":"x"},7]}}"#).unwrap();
            let c = load();
            assert!(c.enabled);
            assert_eq!(c.provider, "gemini");
            assert_eq!(c.custom_instructions, "Be brief.");
            assert!(c.aliases.enabled);
            assert_eq!(c.aliases.items.len(), 1);
            std::fs::write(&p, r#"{"version":1,"enabled":true,"provider":"gemini","aliases":"garbage"}"#).unwrap();
            let c = load();
            assert!(c.enabled && c.aliases == alias::Aliases::default());
            // The largest list the limits allow, every character escaped: written and read back.
            let inst = "\"\n".repeat(alias::MAX_TOTAL_BYTES / alias::MAX_ALIASES / 2);
            let items = (0..alias::MAX_ALIASES).map(|n| alias::Alias { keyword: format!("{}{n}", "ä".repeat(60)), instruction: inst.clone() }).collect();
            let big = Config { enabled: true, custom_instructions: "\"".repeat(MAX_INSTRUCTIONS), aliases: alias::Aliases { enabled: true, items }, ..Config::default() };
            assert!(field_errors(&big).is_empty());
            save(&big).unwrap();
            assert_eq!(load(), big);
            // A list over the limits is refused as a whole by the settings check.
            let mut over = big.clone();
            over.aliases.items[1].keyword = over.aliases.items[0].keyword.to_uppercase();
            assert!(field_errors(&over).iter().any(|(f, _)| *f == "aliases"));
        });
    }

    #[test]
    fn the_config_file_never_holds_a_key() {
        secrets::tests::with_data_dir(|d| {
            let c = Config { enabled: true, provider: "openai".into(), ..Config::default() };
            save(&c).unwrap();
            secrets::save("openai", "https://api.openai.com/v1", providers::tests::SENTINEL).unwrap();
            let text = std::fs::read_to_string(d.join("ai-config.json")).unwrap();
            assert!(!text.contains("SENTINEL"));
            let v = serde_json::to_string(&view(c)).unwrap();
            assert!(!v.contains("SENTINEL"), "{v}");
            assert!(v.contains(r#""openai":"saved""#), "{v}");
        });
    }

    #[test]
    fn only_the_main_window_may_use_the_assistant() {
        assert!(ai_window_allowed("main"));
        for label in ["popout-0", "popout-17", "help", "", "Main", "main2", " main"] {
            assert!(!ai_window_allowed(label), "{label}");
        }
        // Independent of the app-wide check, which lets the Advanced Find pop-outs in.
        assert!(crate::help::invoke_allowed("popout-0"));
        assert!(!crate::help::invoke_allowed("help"));
    }
}
