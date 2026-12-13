//! Model discovery for each provider: one bounded, read-only listing request (or a few pages).
//!
//! - OpenAI: GET {base}/models, Bearer key. One page; a `has_more` is recorded, not followed.
//! - Anthropic: GET {base}/models?limit=1000[&after_id=..], x-api-key and anthropic-version; pages
//!   follow `has_more` / `last_id`.
//! - Gemini: GET {base}/models?pageSize=1000[&pageToken=..], x-goog-api-key; pages follow
//!   `nextPageToken`. A model counts as text when it supports `generateContent`.
//! - OpenAI-compatible: GET {base}/models, Bearer key if one is saved. A 404 (or a reply that isn't a
//!   model list) means the server has no listing: the model ID is then entered by hand.
//!
//! Every reply is bounded (pages, bytes, models, string lengths). Errors are classified from the HTTP
//! status and never carry the server's text, which can echo the key.

use std::sync::atomic::AtomicBool;
use std::time::Duration;

use serde::Serialize;
use serde_json::Value;

use super::endpoint::{Endpoint, Provider};
use super::transport::{self, Method, Request, TransportError};

pub const MAX_PAGES: usize = 20;
pub const MAX_MODELS: usize = 2000;
pub const MAX_PAGE_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_ID_LEN: usize = 200;
pub const MAX_NAME_LEN: usize = 200;
const MAX_TOKEN_LEN: usize = 512;
pub const ANTHROPIC_VERSION: &str = "2023-06-01";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    pub id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub display_name: String,
    /// Some(true): a text model. Some(false): not for chat (embeddings, images, audio...). None: unknown.
    #[serde(default)]
    pub text: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_limit: Option<u64>,
}

/// Why the listing stopped (v2.3.0 corrective pass, 001). Only "complete" means the provider
/// reported the end of its list and every entry it sent was examined.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stop {
    /// The provider reported no more pages (or, for a one-reply list, gave no sign of more).
    Complete,
    /// notepad.md's limit of MAX_MODELS kept models was reached while new models were still coming.
    Cap,
    /// MAX_PAGES pages were fetched and the provider still said there were more.
    Pages,
    /// The provider said there were more, but its next-page marker was missing, repeated or not
    /// safe to send.
    Cursor,
    /// A later page failed (the pages before it are kept).
    PageFailed,
    /// A one-reply list (OpenAI, OpenAI-compatible) said `has_more` with no documented way to ask
    /// for the rest: not followed.
    Hint,
}

impl Stop {
    pub fn id(self) -> &'static str {
        match self {
            Stop::Complete => "complete",
            Stop::Cap => "cap",
            Stop::Pages => "pages",
            Stop::Cursor => "cursor",
            Stop::PageFailed => "page_failed",
            Stop::Hint => "hint",
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct Discovery {
    pub models: Vec<Model>,
    /// The listing was cut short (any stop but Complete and Hint).
    pub truncated: bool,
    /// Entries in the pages fetched, before invalid and duplicate IDs were dropped.
    pub received: usize,
    /// The reply said there is more (`has_more`) where the provider documents no way to fetch it
    /// (OpenAI's list is documented as one unpaged reply): the list may be incomplete. Not followed.
    pub more_hint: bool,
    pub stop: Stop,
    /// Pages fetched successfully.
    pub pages: usize,
    /// Entries without a usable ID (missing, empty, too long or unsafe).
    pub unusable: usize,
    /// Entries repeating an ID already kept.
    pub duplicates: usize,
    /// Entries in the fetched pages not examined because the cap was reached.
    pub unexamined: usize,
    /// The failed page's error (Stop::PageFailed).
    pub page_error: Option<DiscoveryError>,
}

#[derive(Default)]
struct Tally {
    received: usize,
    unusable: usize,
    duplicates: usize,
    unexamined: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct DiscoveryError {
    pub code: String,
    pub message: String,
    /// The endpoint has no model listing: the model ID must be entered by hand.
    #[serde(rename = "manualOnly")]
    pub manual_only: bool,
}

impl DiscoveryError {
    fn new(code: &str, message: impl Into<String>) -> Self {
        DiscoveryError { code: code.into(), message: message.into(), manual_only: false }
    }

    fn manual() -> Self {
        DiscoveryError { code: "manual_only".into(), message: "This endpoint doesn't list its models. Enter the model ID by hand.".into(), manual_only: true }
    }

    pub fn from_transport(e: &TransportError) -> Self {
        DiscoveryError::new(e.code(), e.message())
    }
}

/// An HTTP status other than 200, as an error. The reply body is never used.
pub fn classify_status(provider: Provider, status: u16) -> DiscoveryError {
    match status {
        300..=399 => DiscoveryError::new("redirect", "The server answered with a redirect, which isn't followed. Check the address."),
        400 if provider == Provider::Gemini => DiscoveryError::new("auth", "The key was refused (or the request was invalid). Check the key."),
        401 => DiscoveryError::new("auth", "The key was refused. Check that it is correct and still active."),
        403 => DiscoveryError::new("forbidden", "The key isn't allowed to list models (check the key's permissions, project or region)."),
        404 if provider == Provider::Compatible => DiscoveryError::manual(),
        404 => DiscoveryError::new("not_found", "The provider's model list wasn't found."),
        408 => DiscoveryError::new("timeout", "The server didn't answer in time."),
        429 => DiscoveryError::new("rate_limited", "The provider is limiting requests (or the account has no credit). Try again later."),
        500..=599 => DiscoveryError::new("unavailable", format!("The provider had a problem ({}). Try again later.", status)),
        s => DiscoveryError::new("http", format!("The provider refused the request ({}).", s)),
    }
}

/// A model ID is kept only if it is plain: it is later put in a request URL or body.
pub fn id_is_valid(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_LEN
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':' | b'/' | b'@' | b'+'))
        && !id.starts_with('/')
        && !id.split('/').any(|s| s == ".." || s == ".")
}

fn clean_name(s: &str) -> String {
    let t: String = s.chars().filter(|c| !c.is_control()).collect();
    let t = t.trim();
    if t.chars().count() > MAX_NAME_LEN {
        t.chars().take(MAX_NAME_LEN).collect()
    } else {
        t.to_string()
    }
}

/// Names that mark a model that isn't a chat/text model.
fn non_text_hint(id: &str) -> bool {
    let l = id.to_ascii_lowercase();
    const HINTS: [&str; 18] = [
        "embed",
        "whisper",
        "tts",
        "dall-e",
        "moderation",
        "image",
        "audio",
        "realtime",
        "transcribe",
        "sora",
        "imagen",
        "veo",
        "aqa",
        "rerank",
        "babbage",
        "davinci",
        "native-audio",
        "computer-use",
    ];
    HINTS.iter().any(|h| l.contains(h))
}

fn openai_is_text(id: &str) -> Option<bool> {
    if non_text_hint(id) {
        return Some(false);
    }
    let l = id.to_ascii_lowercase();
    let chat = l.starts_with("gpt-") || l.starts_with("chatgpt-") || (l.starts_with('o') && l[1..].starts_with(|c: char| c.is_ascii_digit()));
    if chat {
        Some(true)
    } else {
        None
    }
}

fn num(v: &Value, k: &str) -> Option<u64> {
    v.get(k).and_then(Value::as_u64).filter(|n| *n > 0 && *n < 1 << 40)
}

fn str_of<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
    v.get(k).and_then(Value::as_str)
}

/// A page cursor goes into a query string: only URL-safe characters, bounded.
fn token_ok(t: &str) -> bool {
    !t.is_empty() && t.len() <= MAX_TOKEN_LEN && t.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~'))
}

/// Adds a model from a page, counting unusable and duplicate IDs. Returns false when a new model
/// arrives with MAX_MODELS already kept (the cap). Unusable and repeated entries never hit the cap.
fn push(out: &mut Vec<Model>, t: &mut Tally, m: Option<Model>) -> bool {
    let Some(m) = m.filter(|m| id_is_valid(&m.id)) else {
        t.unusable += 1;
        return true;
    };
    if out.iter().any(|x| x.id == m.id) {
        t.duplicates += 1;
        return true;
    }
    if out.len() >= MAX_MODELS {
        return false;
    }
    out.push(m);
    true
}

/// Pushes a page's entries; on the cap, counts the rest of the page as not examined.
fn push_page<F: Fn(&Value) -> Option<Model>>(out: &mut Vec<Model>, t: &mut Tally, list: &[Value], f: F) -> bool {
    t.received += list.len();
    for (i, v) in list.iter().enumerate() {
        if !push(out, t, f(v)) {
            t.unexamined += list.len() - i;
            return false;
        }
    }
    true
}

/// A later page's error keeps the pages before it; cancellation and the first page's errors don't.
fn later_page(e: DiscoveryError, page: usize) -> Result<Option<DiscoveryError>, DiscoveryError> {
    if page == 0 || e.code == "cancelled" {
        Err(e)
    } else {
        Ok(Some(e))
    }
}

fn headers(provider: Provider, key: Option<&str>) -> Vec<(String, String)> {
    let mut h = vec![("Accept".to_string(), "application/json".to_string())];
    match (provider, key) {
        (Provider::Anthropic, Some(k)) => {
            h.push(("x-api-key".into(), k.into()));
            h.push(("anthropic-version".into(), ANTHROPIC_VERSION.into()));
        }
        (Provider::Anthropic, None) => h.push(("anthropic-version".into(), ANTHROPIC_VERSION.into())),
        (Provider::Gemini, Some(k)) => h.push(("x-goog-api-key".into(), k.into())),
        (_, Some(k)) => h.push(("Authorization".into(), format!("Bearer {}", k))),
        (_, None) => {}
    }
    h
}

fn get(endpoint: &Endpoint, provider: Provider, url: String, key: Option<&str>, timeout: Duration, cancel: &AtomicBool) -> Result<Value, DiscoveryError> {
    let req = Request {
        method: Method::Get,
        url,
        headers: headers(provider, key),
        body: None,
        loopback_http: endpoint.loopback_http,
        timeout,
        connect_timeout: Duration::from_secs(10).min(timeout),
        max_bytes: MAX_PAGE_BYTES,
    };
    let resp = transport::send(&req, cancel, None).map_err(|e| DiscoveryError::from_transport(&e))?;
    if resp.status != 200 {
        return Err(classify_status(provider, resp.status));
    }
    serde_json::from_slice(&resp.body).map_err(|_| {
        if provider == Provider::Compatible {
            DiscoveryError::manual()
        } else {
            DiscoveryError::new("parse", "The provider's model list wasn't understood.")
        }
    })
}

/// Lists the models of `provider` at `endpoint`. A key is required for the native providers.
pub fn discover(provider: Provider, endpoint: &Endpoint, key: Option<&str>, timeout: Duration, cancel: &AtomicBool) -> Result<Discovery, DiscoveryError> {
    if provider != Provider::Compatible && key.is_none() {
        return Err(DiscoveryError::new("no_key", "Enter an API key first."));
    }
    let base = &endpoint.base;
    let mut out: Vec<Model> = Vec::new();
    let mut t = Tally::default();
    let mut stop = Stop::Complete;
    let mut pages = 0usize;
    let mut more_hint = false;
    let mut page_error = None;
    let not_understood = || DiscoveryError::new("parse", "The provider's model list wasn't understood.");
    match provider {
        Provider::OpenAi | Provider::Compatible => {
            let v = get(endpoint, provider, format!("{}/models", base), key, timeout, cancel)?;
            let list = v.get("data").or_else(|| v.get("models")).and_then(Value::as_array);
            let Some(list) = list else {
                return Err(if provider == Provider::Compatible { DiscoveryError::manual() } else { not_understood() });
            };
            pages = 1;
            more_hint = v.get("has_more").and_then(Value::as_bool) == Some(true);
            let full = !push_page(&mut out, &mut t, list, |m| {
                let id = str_of(m, "id").or_else(|| str_of(m, "name"))?;
                let text = if provider == Provider::OpenAi {
                    openai_is_text(id)
                } else if non_text_hint(id) {
                    Some(false)
                } else {
                    None
                };
                Some(Model {
                    id: id.to_string(),
                    display_name: String::new(),
                    text,
                    context_window: num(m, "context_length").or_else(|| num(m, "context_window")).or_else(|| num(m, "max_context_length")),
                    output_limit: None,
                })
            });
            stop = if full {
                Stop::Cap
            } else if more_hint {
                Stop::Hint
            } else {
                Stop::Complete
            };
        }
        Provider::Anthropic => {
            let mut after: Option<String> = None;
            // Every continuation token sent in this run: one seen before is a cycle (A → B → A).
            let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
            loop {
                if pages >= MAX_PAGES {
                    stop = Stop::Pages;
                    break;
                }
                let mut url = format!("{}/models?limit=1000", base);
                if let Some(a) = &after {
                    url.push_str("&after_id=");
                    url.push_str(a);
                }
                let v = match get(endpoint, provider, url, key, timeout, cancel) {
                    Ok(v) => v,
                    Err(e) => {
                        page_error = later_page(e, pages)?;
                        stop = Stop::PageFailed;
                        break;
                    }
                };
                let Some(list) = v.get("data").and_then(Value::as_array) else {
                    page_error = later_page(not_understood(), pages)?;
                    stop = Stop::PageFailed;
                    break;
                };
                pages += 1;
                let more = v.get("has_more").and_then(Value::as_bool) == Some(true);
                let room = push_page(&mut out, &mut t, list, |m| {
                    Some(Model {
                        id: str_of(m, "id")?.to_string(),
                        display_name: clean_name(str_of(m, "display_name").unwrap_or("")),
                        text: Some(true),
                        context_window: num(m, "max_input_tokens"),
                        output_limit: num(m, "max_tokens"),
                    })
                });
                if !room {
                    stop = Stop::Cap;
                    break;
                }
                if !more {
                    break;
                }
                match str_of(&v, "last_id") {
                    Some(l) if token_ok(l) && seen.insert(l.to_string()) => after = Some(l.to_string()),
                    _ => {
                        stop = Stop::Cursor;
                        break;
                    }
                }
            }
        }
        Provider::Gemini => {
            let mut token: Option<String> = None;
            // Every page token sent in this run: one seen before is a cycle (A → B → A).
            let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
            loop {
                if pages >= MAX_PAGES {
                    stop = Stop::Pages;
                    break;
                }
                let mut url = format!("{}/models?pageSize=1000", base);
                if let Some(tk) = &token {
                    url.push_str("&pageToken=");
                    url.push_str(tk);
                }
                let v = match get(endpoint, provider, url, key, timeout, cancel) {
                    Ok(v) => v,
                    Err(e) => {
                        page_error = later_page(e, pages)?;
                        stop = Stop::PageFailed;
                        break;
                    }
                };
                let list = match v.get("models") {
                    Some(Value::Array(a)) => a.as_slice(),
                    None => &[], // an empty project's page has no "models"
                    Some(_) => {
                        page_error = later_page(not_understood(), pages)?;
                        stop = Stop::PageFailed;
                        break;
                    }
                };
                pages += 1;
                let room = push_page(&mut out, &mut t, list, |m| {
                    let name = str_of(m, "name")?;
                    let id = name.strip_prefix("models/").unwrap_or(name);
                    let generates =
                        m.get("supportedGenerationMethods").and_then(Value::as_array).is_some_and(|a| a.iter().any(|x| x.as_str() == Some("generateContent")));
                    Some(Model {
                        id: id.to_string(),
                        display_name: clean_name(str_of(m, "displayName").unwrap_or("")),
                        text: Some(generates && !non_text_hint(id)),
                        context_window: num(m, "inputTokenLimit"),
                        output_limit: num(m, "outputTokenLimit"),
                    })
                });
                if !room {
                    stop = Stop::Cap;
                    break;
                }
                match str_of(&v, "nextPageToken") {
                    None | Some("") => break,
                    Some(tk) if token_ok(tk) && seen.insert(tk.to_string()) => token = Some(tk.to_string()),
                    Some(_) => {
                        stop = Stop::Cursor;
                        break;
                    }
                }
            }
        }
    }
    let truncated = !matches!(stop, Stop::Complete | Stop::Hint);
    Ok(Discovery {
        models: out,
        truncated,
        received: t.received,
        more_hint,
        stop,
        pages,
        unusable: t.unusable,
        duplicates: t.duplicates,
        unexamined: t.unexamined,
        page_error,
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};

    pub const SENTINEL: &str = "sk-SENTINEL-do-not-leak-0123456789abcdef";

    /// A fake HTTP server on 127.0.0.1: answers each connection with the next canned reply (the last
    /// one repeats) and records each request's head.
    pub struct Mock {
        pub base: String,
        pub requests: Arc<Mutex<Vec<String>>>,
    }

    pub fn mock(replies: Vec<String>) -> Mock {
        mock_with_delay(replies, Duration::ZERO)
    }

    pub fn mock_with_delay(replies: Vec<String>, delay: Duration) -> Mock {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let requests = Arc::new(Mutex::new(Vec::new()));
        let rq = requests.clone();
        std::thread::spawn(move || {
            let mut i = 0;
            for s in l.incoming() {
                let Ok(mut s) = s else { continue };
                let mut buf = Vec::new();
                let mut b = [0u8; 4096];
                while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
                    match s.read(&mut b) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => buf.extend_from_slice(&b[..n]),
                    }
                }
                rq.lock().unwrap().push(String::from_utf8_lossy(&buf).to_string());
                std::thread::sleep(delay);
                let r = replies[i.min(replies.len() - 1)].clone();
                i += 1;
                let _ = s.write_all(r.as_bytes());
                let _ = s.flush();
                // Keep-alive: wait for curl to close. Windows' curl.exe can report a reset when the
                // server closes first on loopback, even after a complete reply.
                let _ = s.set_read_timeout(Some(Duration::from_secs(5)));
                while matches!(s.read(&mut b), Ok(n) if n > 0) {}
            }
        });
        Mock { base: format!("http://127.0.0.1:{}/v1", port), requests }
    }

    pub fn reply(status: u16, body: &str) -> String {
        format!("HTTP/1.1 {} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}", status, body.len(), body)
    }

    fn ep(m: &Mock) -> Endpoint {
        Endpoint { base: m.base.clone(), loopback_http: true }
    }

    fn run(p: Provider, m: &Mock, key: Option<&str>) -> Result<Discovery, DiscoveryError> {
        discover(p, &ep(m), key, Duration::from_secs(10), &AtomicBool::new(false))
    }

    #[test]
    fn openai_lists_and_classifies() {
        let m = mock(vec![reply(
            200,
            r#"{"object":"list","data":[{"id":"gpt-5-mini"},{"id":"o4-mini"},{"id":"text-embedding-3-small"},{"id":"whisper-1"},{"id":"gpt-5-mini"},{"id":"bad id"},{"id":"ft:custom"}]}"#,
        )]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        let ids: Vec<_> = d.models.iter().map(|x| (x.id.as_str(), x.text)).collect();
        assert_eq!(
            ids,
            vec![("gpt-5-mini", Some(true)), ("o4-mini", Some(true)), ("text-embedding-3-small", Some(false)), ("whisper-1", Some(false)), ("ft:custom", None)]
        );
        let r = &m.requests.lock().unwrap()[0];
        assert!(r.starts_with("GET /v1/models HTTP/1.1"), "{r}");
        assert!(r.contains(&format!("Authorization: Bearer {}", SENTINEL)));
        // 7 sent, a duplicate and an invalid ID dropped; no continuation hint.
        assert_eq!((d.received, d.models.len(), d.more_hint, d.truncated), (7, 5, false, false));
    }

    /// v2.3.0 (001): OpenAI documents its list as one reply. A `has_more` is recorded as a hint that the
    /// list may be incomplete, and is not followed (no second request, no undocumented cursor).
    #[test]
    fn openai_more_hint_is_recorded_not_followed() {
        let m = mock(vec![reply(200, r#"{"object":"list","data":[{"id":"gpt-5-mini"},{"id":"gpt-6-luna"}],"has_more":true,"last_id":"gpt-6-luna"}"#)]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        assert_eq!((d.received, d.models.len(), d.more_hint, d.truncated), (2, 2, true, false));
        assert_eq!(m.requests.lock().unwrap().len(), 1);
        let plain = mock(vec![reply(200, r#"{"object":"list","data":[{"id":"gpt-5-mini"}],"has_more":false}"#)]);
        assert!(!run(Provider::OpenAi, &plain, Some(SENTINEL)).unwrap().more_hint);
    }

    #[test]
    fn anthropic_follows_pages() {
        let m = mock(vec![
            reply(200, r#"{"data":[{"type":"model","id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5"}],"has_more":true,"last_id":"claude-haiku-4-5"}"#),
            reply(
                200,
                r#"{"data":[{"type":"model","id":"claude-sonnet-4-5","display_name":"Claude Sonnet 4.5","max_input_tokens":200000,"max_tokens":64000}],"has_more":false,"last_id":"claude-sonnet-4-5"}"#,
            ),
        ]);
        let d = run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap();
        assert_eq!(d.models.len(), 2);
        assert_eq!(d.models[1].display_name, "Claude Sonnet 4.5");
        assert_eq!((d.models[1].context_window, d.models[1].output_limit), (Some(200000), Some(64000)));
        let rq = m.requests.lock().unwrap();
        assert!(rq[0].starts_with("GET /v1/models?limit=1000 HTTP/1.1"), "{}", rq[0]);
        assert!(rq[1].starts_with("GET /v1/models?limit=1000&after_id=claude-haiku-4-5 HTTP/1.1"), "{}", rq[1]);
        assert!(rq[0].contains(&format!("x-api-key: {}", SENTINEL)) && rq[0].contains("anthropic-version: 2023-06-01"));
        assert!(!rq[0].contains("Authorization"));
    }

    #[test]
    fn gemini_follows_pages_and_filters_text() {
        let m = mock(vec![
            reply(
                200,
                r#"{"models":[{"name":"models/gemini-2.5-flash","displayName":"Gemini 2.5 Flash","inputTokenLimit":1048576,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent","countTokens"]},{"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]}],"nextPageToken":"abc_DEF-1"}"#,
            ),
            reply(200, r#"{"models":[{"name":"models/gemini-2.5-flash-lite","supportedGenerationMethods":["generateContent"]}]}"#),
        ]);
        let d = run(Provider::Gemini, &m, Some(SENTINEL)).unwrap();
        let ids: Vec<_> = d.models.iter().map(|x| (x.id.as_str(), x.text)).collect();
        assert_eq!(ids, vec![("gemini-2.5-flash", Some(true)), ("text-embedding-004", Some(false)), ("gemini-2.5-flash-lite", Some(true))]);
        let rq = m.requests.lock().unwrap();
        assert!(rq[1].starts_with("GET /v1/models?pageSize=1000&pageToken=abc_DEF-1 HTTP/1.1"), "{}", rq[1]);
        assert!(rq[0].contains(&format!("x-goog-api-key: {}", SENTINEL)));
        assert!(!rq[0].contains("key="), "the key is never in the URL");
    }

    #[test]
    fn a_cursor_that_could_change_the_url_stops_paging() {
        let m = mock(vec![reply(200, r#"{"models":[{"name":"models/a","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"x&key=evil"}"#)]);
        let d = run(Provider::Gemini, &m, Some(SENTINEL)).unwrap();
        assert!(d.truncated);
        assert_eq!(m.requests.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_repeating_cursor_is_bounded() {
        let m = mock(vec![reply(200, r#"{"data":[{"id":"m"}],"has_more":true,"last_id":"m"}"#)]);
        let d = run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap();
        assert!(d.truncated);
        assert!(m.requests.lock().unwrap().len() <= 2);
    }

    /// v2.3.0 stage 1 corrective pass (001): each way a listing stops is reported as itself, with
    /// counts that cover only the pages fetched.
    #[test]
    fn discovery_says_why_it_stopped() {
        let stops = |d: &Discovery| (d.stop, d.truncated, d.pages, d.received, d.models.len(), d.unusable, d.duplicates, d.unexamined);
        // Complete, one-reply list: an empty, a missing and a repeated ID counted apart.
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"},{"id":""},{"object":"model"},{"id":"a"},{"id":"b"}],"has_more":false}"#)]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::Complete, false, 1, 5, 2, 2, 1, 0));
        // Provider hint (OpenAI has_more): recorded, not followed, not "cut short".
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"a"}"#)]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        assert_eq!((stops(&d), d.more_hint), ((Stop::Hint, false, 1, 1, 1, 0, 0, 0), true));
        assert_eq!(m.requests.lock().unwrap().len(), 1);
        // Retention cap: the 2,001st new model stops the list; the rest of the page isn't examined.
        // Repeats and unusable IDs after the cap don't count as hitting it.
        let mut many: Vec<String> = (0..MAX_MODELS).map(|i| format!(r#"{{"id":"m{}"}}"#, i)).collect();
        many.push(r#"{"id":"m0"}"#.into());
        many.push(r#"{"id":""}"#.into());
        let exact = mock(vec![reply(200, &format!(r#"{{"data":[{}]}}"#, many.join(",")))]);
        let d = run(Provider::OpenAi, &exact, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::Complete, false, 1, MAX_MODELS + 2, MAX_MODELS, 1, 1, 0), "exactly the cap, then only a repeat and an empty ID");
        many.extend((0..30).map(|i| format!(r#"{{"id":"n{}"}}"#, i)));
        let m = mock(vec![reply(200, &format!(r#"{{"data":[{}]}}"#, many.join(",")))]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::Cap, true, 1, MAX_MODELS + 32, MAX_MODELS, 1, 1, 30));
        // The cap across pages (Anthropic): paging stops there even though has_more is true.
        let p1: Vec<String> = (0..1500).map(|i| format!(r#"{{"id":"a{}"}}"#, i)).collect();
        let p2: Vec<String> = (0..1000).map(|i| format!(r#"{{"id":"b{}"}}"#, i)).collect();
        let m = mock(vec![
            reply(200, &format!(r#"{{"data":[{}],"has_more":true,"last_id":"a1499"}}"#, p1.join(","))),
            reply(200, &format!(r#"{{"data":[{}],"has_more":true,"last_id":"b999"}}"#, p2.join(","))),
        ]);
        let d = run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::Cap, true, 2, 2500, MAX_MODELS, 0, 0, 500));
        assert_eq!(m.requests.lock().unwrap().len(), 2);
        // Page limit: MAX_PAGES pages, each with a new cursor and has_more, then no 21st request.
        let pages: Vec<String> = (0..MAX_PAGES + 1).map(|i| reply(200, &format!(r#"{{"data":[{{"id":"p{i}"}}],"has_more":true,"last_id":"p{i}"}}"#))).collect();
        let m = mock(pages);
        let d = run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::Pages, true, MAX_PAGES, MAX_PAGES, MAX_PAGES, 0, 0, 0));
        assert_eq!(m.requests.lock().unwrap().len(), MAX_PAGES);
        // Broken continuation: has_more with no last_id; a repeated cursor; an unsafe page token.
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"}],"has_more":true}"#)]);
        assert_eq!(stops(&run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap()), (Stop::Cursor, true, 1, 1, 1, 0, 0, 0));
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"a"}"#), reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"a"}"#)]);
        assert_eq!(stops(&run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap()), (Stop::Cursor, true, 2, 2, 1, 0, 1, 0));
        assert_eq!(m.requests.lock().unwrap().len(), 2);
        let m = mock(vec![reply(200, r#"{"models":[{"name":"models/a","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"x&key=evil"}"#)]);
        assert_eq!(stops(&run(Provider::Gemini, &m, Some(SENTINEL)).unwrap()), (Stop::Cursor, true, 1, 1, 1, 0, 0, 0));
        // Stage 2 carryover 2: a cursor cycle (A → B → A) is a broken continuation. The pages
        // fetched are kept, the list is marked incomplete and no request reuses a token.
        let m = mock(vec![
            reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"A"}"#),
            reply(200, r#"{"data":[{"id":"b"}],"has_more":true,"last_id":"B"}"#),
            reply(200, r#"{"data":[{"id":"c"}],"has_more":true,"last_id":"A"}"#),
            reply(200, r#"{"data":[{"id":"z"}],"has_more":false}"#),
        ]);
        assert_eq!(stops(&run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap()), (Stop::Cursor, true, 3, 3, 3, 0, 0, 0));
        let rq = m.requests.lock().unwrap().clone();
        assert_eq!(rq.len(), 3);
        assert!(rq[1].contains("after_id=A ") && rq[2].contains("after_id=B "), "{rq:?}");
        let g = |id: &str, tk: &str| reply(200, &format!(r#"{{"models":[{{"name":"models/{id}","supportedGenerationMethods":["generateContent"]}}],"nextPageToken":"{tk}"}}"#));
        let m = mock(vec![g("a", "tA"), g("b", "tB"), g("c", "tA"), g("z", "")]);
        assert_eq!(stops(&run(Provider::Gemini, &m, Some(SENTINEL)).unwrap()), (Stop::Cursor, true, 3, 3, 3, 0, 0, 0));
        let rq = m.requests.lock().unwrap().clone();
        assert_eq!(rq.len(), 3);
        assert!(rq[1].contains("pageToken=tA ") && rq[2].contains("pageToken=tB "), "{rq:?}");
        // Distinct tokens are still bounded by the page cap (Gemini).
        let pages: Vec<String> = (0..MAX_PAGES + 1).map(|i| g(&format!("p{i}"), &format!("t{i}"))).collect();
        let m = mock(pages);
        assert_eq!(stops(&run(Provider::Gemini, &m, Some(SENTINEL)).unwrap()), (Stop::Pages, true, MAX_PAGES, MAX_PAGES, MAX_PAGES, 0, 0, 0));
        assert_eq!(m.requests.lock().unwrap().len(), MAX_PAGES);
        // A later page fails: the pages before it are kept, the failure is reported with them.
        let m = mock(vec![reply(200, r#"{"models":[{"name":"models/a","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"t2"}"#), reply(500, "boom")]);
        let d = run(Provider::Gemini, &m, Some(SENTINEL)).unwrap();
        assert_eq!(stops(&d), (Stop::PageFailed, true, 1, 1, 1, 0, 0, 0));
        assert!(d.page_error.is_some());
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"a"}"#), reply(200, r#"{"unexpected":1}"#)]);
        let d = run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap();
        assert_eq!((stops(&d), d.page_error.map(|e| e.code)), ((Stop::PageFailed, true, 1, 1, 1, 0, 0, 0), Some("parse".to_string())));
        // The first page failing is still an error (nothing to keep).
        let m = mock(vec![reply(500, "boom")]);
        assert!(run(Provider::Anthropic, &m, Some(SENTINEL)).is_err());
        // Complete across pages: the last page has has_more false.
        let m = mock(vec![reply(200, r#"{"data":[{"id":"a"}],"has_more":true,"last_id":"a"}"#), reply(200, r#"{"data":[{"id":"b"}],"has_more":false,"last_id":"b"}"#)]);
        assert_eq!(stops(&run(Provider::Anthropic, &m, Some(SENTINEL)).unwrap()), (Stop::Complete, false, 2, 2, 2, 0, 0, 0));
    }

    #[test]
    fn compatible_without_listing_is_manual_only() {
        let m = mock(vec![reply(404, "not here")]);
        let e = run(Provider::Compatible, &m, None).unwrap_err();
        assert!(e.manual_only);
        assert!(!m.requests.lock().unwrap()[0].contains("Authorization"), "no key, no header");
        let m = mock(vec![reply(200, "<html>hello</html>")]);
        assert!(run(Provider::Compatible, &m, None).unwrap_err().manual_only);
        let m = mock(vec![reply(200, r#"{"data":[{"id":"llama3.1:8b"},{"id":"nomic-embed-text"}]}"#)]);
        let d = run(Provider::Compatible, &m, Some(SENTINEL)).unwrap();
        assert_eq!(d.models[0].text, None);
        assert_eq!(d.models[1].text, Some(false));
    }

    #[test]
    fn errors_never_echo_the_reply() {
        let body = format!(r#"{{"error":{{"message":"Incorrect API key provided: {}"}}}}"#, SENTINEL);
        for (p, status, code) in [
            (Provider::OpenAi, 401, "auth"),
            (Provider::Anthropic, 403, "forbidden"),
            (Provider::Gemini, 400, "auth"),
            (Provider::OpenAi, 429, "rate_limited"),
            (Provider::OpenAi, 503, "unavailable"),
            (Provider::OpenAi, 302, "redirect"),
            (Provider::OpenAi, 404, "not_found"),
        ] {
            let m = mock(vec![reply(status, &body)]);
            let e = run(p, &m, Some(SENTINEL)).unwrap_err();
            assert_eq!(e.code, code, "{p:?} {status}");
            let all = serde_json::to_string(&e).unwrap();
            assert!(!all.contains("SENTINEL") && !all.contains("Incorrect"), "{all}");
        }
    }

    #[test]
    fn redirects_are_not_followed() {
        let m = mock(vec!["HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:1/steal\r\nContent-Length: 0\r\n\r\n".into()]);
        assert_eq!(run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap_err().code, "redirect");
        assert_eq!(m.requests.lock().unwrap().len(), 1);
    }

    #[test]
    fn missing_key_sends_nothing() {
        let m = mock(vec![reply(200, "{}")]);
        assert_eq!(run(Provider::OpenAi, &m, None).unwrap_err().code, "no_key");
        assert!(m.requests.lock().unwrap().is_empty());
    }

    #[test]
    fn slow_servers_time_out() {
        let m = mock_with_delay(vec![reply(200, r#"{"data":[]}"#)], Duration::from_secs(5));
        let t = std::time::Instant::now();
        let e = discover(Provider::OpenAi, &ep(&m), Some(SENTINEL), Duration::from_secs(1), &AtomicBool::new(false)).unwrap_err();
        assert_eq!(e.code, "timeout");
        assert!(t.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn cancel_stops_the_request() {
        let m = mock_with_delay(vec![reply(200, r#"{"data":[]}"#)], Duration::from_secs(5));
        let cancel = Arc::new(AtomicBool::new(false));
        let c2 = cancel.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            c2.store(true, std::sync::atomic::Ordering::SeqCst);
        });
        let t = std::time::Instant::now();
        let e = discover(Provider::OpenAi, &ep(&m), Some(SENTINEL), Duration::from_secs(30), &cancel).unwrap_err();
        assert_eq!(e.code, "cancelled");
        assert!(t.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn oversized_replies_are_refused() {
        let big = format!(r#"{{"data":[{{"id":"{}"}}]}}"#, "a".repeat(MAX_PAGE_BYTES + 10));
        let m = mock(vec![reply(200, &big)]);
        assert_eq!(run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap_err().code, "too_large");
    }

    #[test]
    fn model_bounds() {
        let many: Vec<String> = (0..MAX_MODELS + 50).map(|i| format!(r#"{{"id":"m{}"}}"#, i)).collect();
        let m = mock(vec![reply(200, &format!(r#"{{"data":[{}]}}"#, many.join(",")))]);
        let d = run(Provider::OpenAi, &m, Some(SENTINEL)).unwrap();
        assert_eq!(d.models.len(), MAX_MODELS);
        assert!(d.truncated && d.stop == Stop::Cap);
        assert!(!id_is_valid(&"x".repeat(MAX_ID_LEN + 1)));
        assert!(!id_is_valid("../etc") && !id_is_valid("a/../b") && !id_is_valid("/abs") && !id_is_valid("a?b") && !id_is_valid("a b"));
        assert!(id_is_valid("hf.co/org/model:Q4_K_M") && id_is_valid("claude-sonnet-4-5@20250929"));
        assert_eq!(clean_name(&format!("x\u{7}{}", "n".repeat(500))).chars().count(), MAX_NAME_LEN);
    }
}
