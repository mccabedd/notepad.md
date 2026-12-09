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

pub mod endpoint;
pub mod models;
pub mod providers;
pub mod secrets;
pub mod transport;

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
pub const CONTEXT_MODES: [&str; 6] = ["none", "selection", "document", "tabs", "vaultFiles", "vaultSearch"];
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
            default_context: "none".into(),
            custom_instructions: String::new(),
            max_output_tokens: DEFAULT_OUTPUT_TOKENS,
            web_search: false,
            history_enabled: true,
            history_retention_days: 0,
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
    /// Serialises read-modify-write of the model cache file.
    cache_lock: Mutex<()>,
}

fn state() -> &'static State {
    static S: OnceLock<State> = OnceLock::new();
    S.get_or_init(|| State {
        cfg: Mutex::new(None),
        revision: AtomicU64::new(1),
        gens: Mutex::new(HashMap::new()),
        inflight: Mutex::new(HashMap::new()),
        cache_lock: Mutex::new(()),
    })
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

fn config_path() -> Result<PathBuf, String> {
    crate::instance::data_dir().map(|d| d.join("ai-config.json")).ok_or_else(|| "The app's data folder isn't available.".to_string())
}

fn load() -> Config {
    let Ok(path) = config_path() else { return Config::default() };
    let ok = std::fs::metadata(&path).map(|m| m.is_file() && m.len() <= 256 * 1024).unwrap_or(false);
    if !ok {
        return Config::default();
    }
    match std::fs::read(&path).ok().and_then(|b| serde_json::from_slice::<Config>(&b).ok()) {
        Some(c) if c.version == CONFIG_VERSION => sanitize(c),
        // Unreadable or from a newer version: the safe defaults (off).
        _ => Config::default(),
    }
}

/// A stored file is trusted no more than the page: invalid values go back to their defaults.
fn sanitize(mut c: Config) -> Config {
    let d = Config::default();
    for (field, _) in field_errors(&c) {
        match field {
            "provider" => c.provider.clear(),
            "defaultContext" => c.default_context = d.default_context.clone(),
            "customInstructions" => c.custom_instructions.clear(),
            "maxOutputTokens" => c.max_output_tokens = d.max_output_tokens,
            "historyRetentionDays" => c.history_retention_days = d.history_retention_days,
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
    c.version = CONFIG_VERSION;
    c
}

fn save(c: &Config) -> Result<(), String> {
    let path = config_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|_| "The AI settings couldn't be saved.".to_string())?;
    }
    let json = serde_json::to_vec_pretty(c).map_err(|_| "The AI settings couldn't be saved.".to_string())?;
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
    e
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
}

fn gen_of(p: Provider) -> u64 {
    lock(&state().gens).get(p.id()).copied().unwrap_or(0)
}

fn cancel_all() {
    for p in Provider::ALL {
        bump_gen(p);
    }
}

/// Applies a settings change: saves it, bumps the revision and cancels what it invalidates.
fn commit(old: &Config, next: Config) -> Result<Config, String> {
    if next == *old {
        return Ok(next);
    }
    save(&next)?;
    *lock(&state().cfg) = Some(next.clone());
    state().revision.fetch_add(1, Ordering::SeqCst);
    if old.enabled && !next.enabled {
        cancel_all();
    } else {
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
    View { config: c, revision: state().revision.load(Ordering::SeqCst), keys, endpoints }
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

fn main_only(window: &tauri::WebviewWindow) -> Result<(), String> {
    if window.label() == "main" {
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
    if revision != state().revision.load(Ordering::SeqCst) {
        return Err("The AI settings changed since this page was loaded. Reopen Settings and try again.".into());
    }
    let old = current();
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
    let next = commit(&old, next)?;
    Ok(SetResult { view: view(next), errors: errors.into_iter().collect() })
}

/// Back to the defaults (off), and every saved AI key and the model list removed.
#[tauri::command]
pub fn cmd_ai_reset(window: tauri::WebviewWindow) -> Result<View, String> {
    main_only(&window)?;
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
    if failed {
        return Err("The AI settings were reset, but a saved key couldn't be removed.".into());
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
    secrets::save(p.id(), ep.identity(), key.trim())?;
    drop(key);
    Ok(view(bump_key_generation(p)?))
}

/// Removes a profile's saved key. Works whether the assistant is on or off.
#[tauri::command]
pub fn cmd_ai_key_clear(window: tauri::WebviewWindow, profile: String) -> Result<View, String> {
    main_only(&window)?;
    let p = provider_arg(&profile)?;
    secrets::clear(p.id())?;
    Ok(view(bump_key_generation(p)?))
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_off_and_unconfigured() {
        let c = Config::default();
        assert!(!c.enabled);
        assert_eq!(c.provider, "");
        assert_eq!(c.profiles, Profiles::default());
        assert!(!c.write_enabled && c.approval_required && !c.web_search && c.history_enabled);
        assert_eq!((c.default_context.as_str(), c.max_output_tokens, c.history_retention_days), ("none", 4096, 0));
        assert!(c.custom_instructions.is_empty());
        assert!(field_errors(&c).is_empty());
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
}
