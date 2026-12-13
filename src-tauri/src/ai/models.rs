//! The discovered-model cache (`ai-models.json`) and what the page is shown of it.
//!
//! - One entry per profile, scoped by the endpoint and the key generation it was fetched with. An
//!   entry from another scope is never shown or used (it is replaced on the next fetch).
//! - Fresh for 24 hours. After a failure the next automatic try waits 5 min, doubling to 24 h. The
//!   last good list is kept through failures and shown with its age.
//! - A result is applied only if its scope still matches and it started after the stored one
//!   (out-of-order results are dropped).
//! - A refresh never changes the selected model. A selection missing from a good list is shown with
//!   a warning and must be chosen again or kept deliberately.

use std::collections::BTreeMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use super::endpoint::Provider;
use super::providers::{Discovery, DiscoveryError, Model, MAX_MODELS};

pub const FRESH_SECS: u64 = 24 * 3600;
pub const BACKOFF_BASE_SECS: u64 = 5 * 60;
const CACHE_VERSION: u32 = 1;
const MAX_CACHE_BYTES: u64 = 8 * 1024 * 1024;

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct StoredError {
    pub code: String,
    pub message: String,
    pub manual_only: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct Entry {
    pub endpoint: String,
    pub key_generation: u64,
    /// When the last good list was fetched (Unix seconds; 0 = never).
    pub fetched_at: u64,
    pub models: Vec<Model>,
    pub truncated: bool,
    /// Entries the provider sent in the last good list (before invalid and duplicate IDs).
    pub received: u64,
    /// The provider hinted at more models it documents no way to fetch (see `Discovery::more_hint`).
    pub more_hint: bool,
    /// Why the last good list stopped (`providers::Stop::id`); "" in a cache written before v2.3.0
    /// stage 1's corrective pass (the reason wasn't recorded).
    pub stop: String,
    /// Pages fetched, and what was left out of them: entries without a usable ID, repeats, and
    /// entries not examined once the cap was reached.
    pub pages: u64,
    pub unusable: u64,
    pub duplicates: u64,
    pub unexamined: u64,
    /// The failed later page's message (stop "page_failed").
    pub page_error: String,
    /// When the last attempt started, good or not.
    pub last_attempt: u64,
    pub last_error: Option<StoredError>,
    /// Failures in a row since the last good list.
    pub failures: u32,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Cache {
    pub version: u32,
    pub profiles: BTreeMap<String, Entry>,
}

pub fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn path() -> Option<PathBuf> {
    crate::instance::data_dir().map(|d| d.join("ai-models.json"))
}

/// The cache, or an empty one when it is missing, unreadable, oversized or from a newer version.
pub fn load() -> Cache {
    let Some(p) = path() else { return Cache::default() };
    let ok = std::fs::metadata(&p).map(|m| m.is_file() && m.len() <= MAX_CACHE_BYTES).unwrap_or(false);
    if !ok {
        return Cache::default();
    }
    let mut c: Cache = match std::fs::read(&p).ok().and_then(|b| serde_json::from_slice(&b).ok()) {
        Some(c) => c,
        None => return Cache::default(),
    };
    if c.version != CACHE_VERSION {
        return Cache::default();
    }
    c.profiles.retain(|k, _| Provider::from_id(k).is_some());
    for e in c.profiles.values_mut() {
        e.models.retain(|m| super::providers::id_is_valid(&m.id));
        e.models.truncate(MAX_MODELS);
    }
    c
}

pub fn save(c: &Cache) -> Result<(), String> {
    let p = path().ok_or("The app's data folder isn't available.")?;
    let mut out = Cache { version: CACHE_VERSION, profiles: c.profiles.clone() };
    out.version = CACHE_VERSION;
    let bytes = serde_json::to_vec(&out).map_err(|_| "The model list couldn't be saved.".to_string())?;
    if let Some(d) = p.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    crate::fileio::save_file(&p, &bytes).map_err(|_| "The model list couldn't be saved.".to_string())
}

pub fn remove_file() {
    if let Some(p) = path() {
        let _ = std::fs::remove_file(p);
    }
}

/// The entry for a profile, only if it belongs to this endpoint and key generation.
pub fn scoped<'a>(c: &'a Cache, profile: &str, endpoint: &str, key_generation: u64) -> Option<&'a Entry> {
    c.profiles.get(profile).filter(|e| e.endpoint == endpoint && e.key_generation == key_generation)
}

pub fn backoff_secs(failures: u32) -> u64 {
    if failures == 0 {
        return 0;
    }
    BACKOFF_BASE_SECS.saturating_mul(1u64 << (failures - 1).min(20)).min(FRESH_SECS)
}

/// When an automatic refresh of this entry is next due (Unix seconds). 0 = now.
pub fn next_due(e: Option<&Entry>) -> u64 {
    match e {
        None => 0,
        Some(e) if e.failures > 0 => e.last_attempt.saturating_add(backoff_secs(e.failures)),
        Some(e) if e.fetched_at == 0 => 0,
        Some(e) => e.fetched_at.saturating_add(FRESH_SECS),
    }
}

/// Records a fetch that started at `started` for this scope. Returns false (and changes nothing) if
/// a newer attempt has already been recorded for the same scope.
pub fn record(c: &mut Cache, profile: &str, endpoint: &str, key_generation: u64, started: u64, result: &Result<Discovery, DiscoveryError>) -> bool {
    let e = c.profiles.entry(profile.to_string()).or_default();
    let same_scope = e.endpoint == endpoint && e.key_generation == key_generation;
    if same_scope && started < e.last_attempt {
        return false;
    }
    if !same_scope {
        *e = Entry { endpoint: endpoint.to_string(), key_generation, ..Default::default() };
    }
    e.last_attempt = started;
    match result {
        Ok(d) => {
            e.fetched_at = started.max(1);
            e.models = d.models.clone();
            e.truncated = d.truncated;
            e.received = d.received as u64;
            e.more_hint = d.more_hint;
            e.stop = d.stop.id().to_string();
            e.pages = d.pages as u64;
            e.unusable = d.unusable as u64;
            e.duplicates = d.duplicates as u64;
            e.unexamined = d.unexamined as u64;
            e.page_error = d.page_error.as_ref().map(|x| x.message.clone()).unwrap_or_default();
            e.last_error = None;
            e.failures = 0;
        }
        Err(err) => {
            // A cancelled request isn't a failure of the provider.
            if err.code != "cancelled" {
                e.failures = e.failures.saturating_add(1);
            }
            e.last_error = Some(StoredError { code: err.code.clone(), message: err.message.clone(), manual_only: err.manual_only });
        }
    }
    true
}

/// Recommended (economical, general text) tiers, by name. A hint for ordering only.
pub fn recommended(provider: Provider, m: &Model) -> bool {
    if m.text == Some(false) {
        return false;
    }
    let id = m.id.to_ascii_lowercase();
    let unstable = id.contains("preview") || id.contains("-exp") || id.contains("experimental");
    match provider {
        Provider::OpenAi => id.starts_with("gpt-") && id.contains("-mini") && !unstable,
        Provider::Anthropic => id.contains("haiku") || id.contains("sonnet"),
        Provider::Gemini => id.contains("flash") && !unstable && !id.contains("image") && !id.contains("live"),
        Provider::Compatible => false,
    }
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ModelView {
    #[serde(flatten)]
    pub model: Model,
    pub recommended: bool,
}

/// The models in display order: recommended first, then text, unknown, and not-text; newer-looking
/// IDs (higher sort) before older ones within each group.
pub fn ordered(provider: Provider, models: &[Model]) -> Vec<ModelView> {
    let mut v: Vec<ModelView> = models.iter().map(|m| ModelView { model: m.clone(), recommended: recommended(provider, m) }).collect();
    let group = |x: &ModelView| match (x.recommended, x.model.text) {
        (true, _) => 0,
        (false, Some(true)) => 1,
        (false, None) => 2,
        (false, Some(false)) => 3,
    };
    v.sort_by(|a, b| group(a).cmp(&group(b)).then_with(|| b.model.id.cmp(&a.model.id)));
    v
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Selection {
    /// No model chosen.
    None,
    /// In the current list.
    Available,
    /// Not in the last good list: choose another model or keep this one deliberately.
    Missing,
    /// Entered or kept by hand; not checked against a list.
    Manual,
    /// No list to check against yet.
    Unverified,
}

pub fn selection(model: &str, manual: bool, entry: Option<&Entry>) -> Selection {
    if model.is_empty() {
        return Selection::None;
    }
    let listed = entry.filter(|e| e.fetched_at > 0);
    match listed {
        Some(e) if e.models.iter().any(|m| m.id == model) => Selection::Available,
        _ if manual => Selection::Manual,
        // A cut-short list can't prove a model is gone.
        Some(e) if e.truncated || e.more_hint => Selection::Unverified,
        Some(_) => Selection::Missing,
        None => Selection::Unverified,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(id: &str, text: Option<bool>) -> Model {
        Model { id: id.into(), display_name: String::new(), text, context_window: None, output_limit: None }
    }

    fn ok(ids: &[&str]) -> Result<Discovery, DiscoveryError> {
        Ok(Discovery {
            models: ids.iter().map(|i| m(i, Some(true))).collect(),
            truncated: false,
            received: ids.len(),
            more_hint: false,
            stop: crate::ai::providers::Stop::Complete,
            pages: 1,
            unusable: 0,
            duplicates: 0,
            unexamined: 0,
            page_error: None,
        })
    }

    fn err(code: &str) -> Result<Discovery, DiscoveryError> {
        Err(DiscoveryError { code: code.into(), message: "x".into(), manual_only: false })
    }

    #[test]
    fn freshness_and_backoff() {
        assert_eq!(next_due(None), 0);
        let mut c = Cache::default();
        record(&mut c, "openai", "e", 1, 1000, &ok(&["a"]));
        assert_eq!(next_due(scoped(&c, "openai", "e", 1)), 1000 + FRESH_SECS);
        record(&mut c, "openai", "e", 1, 2000, &err("unavailable"));
        record(&mut c, "openai", "e", 1, 3000, &err("unavailable"));
        let e = scoped(&c, "openai", "e", 1).unwrap();
        assert_eq!(e.failures, 2);
        assert_eq!(next_due(Some(e)), 3000 + 2 * BACKOFF_BASE_SECS);
        // The last good list survives failures.
        assert_eq!(e.models.len(), 1);
        assert_eq!(e.fetched_at, 1000);
        assert_eq!(backoff_secs(1), BACKOFF_BASE_SECS);
        assert_eq!(backoff_secs(40), FRESH_SECS);
        // A cancel doesn't count as a failure.
        record(&mut c, "openai", "e", 1, 4000, &err("cancelled"));
        assert_eq!(scoped(&c, "openai", "e", 1).unwrap().failures, 2);
        // Success resets.
        record(&mut c, "openai", "e", 1, 5000, &ok(&["b"]));
        assert_eq!(scoped(&c, "openai", "e", 1).unwrap().failures, 0);
    }

    #[test]
    fn scope_changes_hide_and_replace_the_cache() {
        let mut c = Cache::default();
        record(&mut c, "compatible", "http://localhost:1/v1", 1, 10, &ok(&["a"]));
        assert!(scoped(&c, "compatible", "http://localhost:2/v1", 1).is_none(), "another endpoint");
        assert!(scoped(&c, "compatible", "http://localhost:1/v1", 2).is_none(), "another key");
        assert!(scoped(&c, "openai", "http://localhost:1/v1", 1).is_none(), "another profile");
        record(&mut c, "compatible", "http://localhost:2/v1", 1, 5, &err("auth"));
        let e = scoped(&c, "compatible", "http://localhost:2/v1", 1).unwrap();
        assert!(e.models.is_empty() && e.fetched_at == 0, "the old endpoint's list is not carried over");
    }

    #[test]
    fn out_of_order_results_are_dropped() {
        let mut c = Cache::default();
        assert!(record(&mut c, "gemini", "e", 1, 200, &ok(&["new"])));
        assert!(!record(&mut c, "gemini", "e", 1, 100, &ok(&["old"])));
        assert_eq!(scoped(&c, "gemini", "e", 1).unwrap().models[0].id, "new");
    }

    #[test]
    fn selection_states() {
        let mut c = Cache::default();
        assert_eq!(selection("", false, None), Selection::None);
        assert_eq!(selection("a", false, None), Selection::Unverified);
        record(&mut c, "openai", "e", 1, 10, &ok(&["a", "b"]));
        let e = scoped(&c, "openai", "e", 1);
        assert_eq!(selection("a", false, e), Selection::Available);
        assert_eq!(selection("retired", false, e), Selection::Missing);
        assert_eq!(selection("retired", true, e), Selection::Manual);
        assert_eq!(selection("a", true, e), Selection::Available);
        c.profiles.get_mut("openai").unwrap().truncated = true;
        assert_eq!(selection("retired", false, scoped(&c, "openai", "e", 1)), Selection::Unverified);
        // v2.3.0 (001): a list the provider hinted is incomplete can't show a model as missing.
        c.profiles.get_mut("openai").unwrap().truncated = false;
        c.profiles.get_mut("openai").unwrap().more_hint = true;
        assert_eq!(selection("retired", false, scoped(&c, "openai", "e", 1)), Selection::Unverified);
        // A failed first fetch is no list.
        let mut c = Cache::default();
        record(&mut c, "openai", "e", 1, 10, &err("auth"));
        assert_eq!(selection("x", false, scoped(&c, "openai", "e", 1)), Selection::Unverified);
    }

    #[test]
    fn ordering_prefers_economical_text_tiers() {
        let list = vec![
            m("gpt-5", Some(true)),
            m("text-embedding-3-large", Some(false)),
            m("gpt-5-mini", Some(true)),
            m("gpt-4o-mini", Some(true)),
            m("ft:x", None),
            m("gpt-5-mini-preview", Some(true)),
        ];
        let ids: Vec<_> = ordered(Provider::OpenAi, &list).into_iter().map(|v| (v.model.id, v.recommended)).collect();
        assert_eq!(
            ids,
            vec![
                ("gpt-5-mini".to_string(), true),
                ("gpt-4o-mini".to_string(), true),
                ("gpt-5-mini-preview".to_string(), false),
                ("gpt-5".to_string(), false),
                ("ft:x".to_string(), false),
                ("text-embedding-3-large".to_string(), false),
            ]
        );
        assert!(recommended(Provider::Anthropic, &m("claude-haiku-4-5", Some(true))));
        assert!(!recommended(Provider::Anthropic, &m("claude-opus-4-1", Some(true))));
        assert!(recommended(Provider::Gemini, &m("gemini-2.5-flash-lite", Some(true))));
        assert!(!recommended(Provider::Gemini, &m("gemini-2.5-flash-image", Some(true))));
        assert!(!recommended(Provider::Compatible, &m("llama", None)));
    }

    #[test]
    fn the_cache_round_trips_and_drops_bad_data() {
        crate::ai::secrets::tests::with_data_dir(|d| {
            let mut c = Cache::default();
            record(&mut c, "openai", "e", 1, 10, &ok(&["a"]));
            c.profiles.insert("bogus".into(), Entry::default());
            c.profiles.get_mut("openai").unwrap().models.push(m("bad id", None));
            save(&c).unwrap();
            let l = load();
            assert_eq!(l.profiles.keys().collect::<Vec<_>>(), vec!["openai"]);
            assert_eq!(l.profiles["openai"].models.len(), 1);
            std::fs::write(d.join("ai-models.json"), r#"{"version":99,"profiles":{}}"#).unwrap();
            assert!(load().profiles.is_empty());
            std::fs::write(d.join("ai-models.json"), "not json").unwrap();
            assert!(load().profiles.is_empty());
        });
    }
}
