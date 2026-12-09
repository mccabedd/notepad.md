//! Model discovery for each provider: one bounded, read-only listing request (or a few pages).
//!
//! - OpenAI: GET {base}/models, Bearer key. One page.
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

#[derive(Debug, PartialEq, Eq)]
pub struct Discovery {
    pub models: Vec<Model>,
    /// The listing went past a bound (pages or models) and was cut short.
    pub truncated: bool,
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

/// Adds models from a page, skipping unusable and duplicate IDs. Returns false once the bound is hit.
fn push(out: &mut Vec<Model>, m: Model) -> bool {
    if out.len() >= MAX_MODELS {
        return false;
    }
    if id_is_valid(&m.id) && !out.iter().any(|x| x.id == m.id) {
        out.push(m);
    }
    true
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
    let mut truncated = false;
    match provider {
        Provider::OpenAi | Provider::Compatible => {
            let v = get(endpoint, provider, format!("{}/models", base), key, timeout, cancel)?;
            let list = v.get("data").or_else(|| v.get("models")).and_then(Value::as_array);
            let Some(list) = list else {
                return Err(if provider == Provider::Compatible {
                    DiscoveryError::manual()
                } else {
                    DiscoveryError::new("parse", "The provider's model list wasn't understood.")
                });
            };
            for m in list {
                let Some(id) = str_of(m, "id").or_else(|| str_of(m, "name")) else { continue };
                let text = if provider == Provider::OpenAi {
                    openai_is_text(id)
                } else if non_text_hint(id) {
                    Some(false)
                } else {
                    None
                };
                let model = Model {
                    id: id.to_string(),
                    display_name: String::new(),
                    text,
                    context_window: num(m, "context_length").or_else(|| num(m, "context_window")).or_else(|| num(m, "max_context_length")),
                    output_limit: None,
                };
                if !push(&mut out, model) {
                    truncated = true;
                    break;
                }
            }
        }
        Provider::Anthropic => {
            let mut after: Option<String> = None;
            for page in 0.. {
                if page >= MAX_PAGES {
                    truncated = true;
                    break;
                }
                let mut url = format!("{}/models?limit=1000", base);
                if let Some(a) = &after {
                    url.push_str("&after_id=");
                    url.push_str(a);
                }
                let v = get(endpoint, provider, url, key, timeout, cancel)?;
                let Some(list) = v.get("data").and_then(Value::as_array) else {
                    return Err(DiscoveryError::new("parse", "The provider's model list wasn't understood."));
                };
                for m in list {
                    let Some(id) = str_of(m, "id") else { continue };
                    let model = Model {
                        id: id.to_string(),
                        display_name: clean_name(str_of(m, "display_name").unwrap_or("")),
                        text: Some(true),
                        context_window: num(m, "max_input_tokens"),
                        output_limit: num(m, "max_tokens"),
                    };
                    if !push(&mut out, model) {
                        truncated = true;
                        break;
                    }
                }
                if truncated || v.get("has_more").and_then(Value::as_bool) != Some(true) {
                    break;
                }
                match str_of(&v, "last_id") {
                    Some(l) if token_ok(l) && after.as_deref() != Some(l) => after = Some(l.to_string()),
                    _ => {
                        truncated = true;
                        break;
                    }
                }
            }
        }
        Provider::Gemini => {
            let mut token: Option<String> = None;
            for page in 0.. {
                if page >= MAX_PAGES {
                    truncated = true;
                    break;
                }
                let mut url = format!("{}/models?pageSize=1000", base);
                if let Some(t) = &token {
                    url.push_str("&pageToken=");
                    url.push_str(t);
                }
                let v = get(endpoint, provider, url, key, timeout, cancel)?;
                let list = match v.get("models") {
                    Some(Value::Array(a)) => a.as_slice(),
                    None => &[], // an empty project's page has no "models"
                    Some(_) => return Err(DiscoveryError::new("parse", "The provider's model list wasn't understood.")),
                };
                for m in list {
                    let Some(name) = str_of(m, "name") else { continue };
                    let id = name.strip_prefix("models/").unwrap_or(name);
                    let generates =
                        m.get("supportedGenerationMethods").and_then(Value::as_array).is_some_and(|a| a.iter().any(|x| x.as_str() == Some("generateContent")));
                    let model = Model {
                        id: id.to_string(),
                        display_name: clean_name(str_of(m, "displayName").unwrap_or("")),
                        text: Some(generates && !non_text_hint(id)),
                        context_window: num(m, "inputTokenLimit"),
                        output_limit: num(m, "outputTokenLimit"),
                    };
                    if !push(&mut out, model) {
                        truncated = true;
                        break;
                    }
                }
                if truncated {
                    break;
                }
                match str_of(&v, "nextPageToken") {
                    None | Some("") => break,
                    Some(t) if token_ok(t) && token.as_deref() != Some(t) => token = Some(t.to_string()),
                    Some(_) => {
                        truncated = true;
                        break;
                    }
                }
            }
        }
    }
    Ok(Discovery { models: out, truncated })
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
        assert!(d.truncated);
        assert!(!id_is_valid(&"x".repeat(MAX_ID_LEN + 1)));
        assert!(!id_is_valid("../etc") && !id_is_valid("a/../b") && !id_is_valid("/abs") && !id_is_valid("a?b") && !id_is_valid("a b"));
        assert!(id_is_valid("hf.co/org/model:Q4_K_M") && id_is_valid("claude-sonnet-4-5@20250929"));
        assert_eq!(clean_name(&format!("x\u{7}{}", "n".repeat(500))).chars().count(), MAX_NAME_LEN);
    }
}
