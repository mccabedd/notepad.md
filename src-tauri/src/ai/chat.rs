//! Chat (Stage 2): building each provider's streaming request and reading its stream.
//!
//! - OpenAI: POST {base}/responses, `stream: true`, `store: false`, `max_output_tokens`, the custom
//!   instructions as `instructions`. Text comes in `response.output_text.delta`; the end is
//!   `response.completed` / `response.incomplete` / `response.failed` (with usage), or `error`.
//! - Anthropic: POST {base}/messages, `stream: true`, `max_tokens`, a top-level `system`. Text comes
//!   in `content_block_delta` (`text_delta`); usage in `message_start` and `message_delta`, where a
//!   counter given again replaces the earlier value (they are snapshots, not increments); the end
//!   is `message_stop`; `error` events are handled.
//! - Gemini: POST {base}/models/{model}:streamGenerateContent?alt=sse, `systemInstruction`,
//!   `generationConfig.maxOutputTokens`, the assistant's role is `model`. Each event is a whole
//!   response: candidate parts (thoughts skipped), `finishReason`, `usageMetadata` (snapshots).
//!   The stream simply ends; it is complete when a finish reason came.
//! - OpenAI-compatible: POST {base}/chat/completions, `stream: true`, `max_tokens`, the
//!   instructions as a system message. Text in `choices[0].delta.content`; usage when sent; the end
//!   is `data: [DONE]` (or a finish reason followed by the end of the stream).
//!
//! Usage counters are optional: missing (never reported), partial (some reported) and a reported
//! zero are kept apart. Errors are typed and never carry the provider's text (it can echo a key or
//! the prompt): only the documented error code/type is read, to tell the cases apart.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use super::endpoint::{Endpoint, Provider};
use super::providers::ANTHROPIC_VERSION;
use super::sse;
use super::transport;

/// The most characters of one reply kept; past it the request is stopped.
pub const MAX_REPLY_CHARS: usize = 400_000;
/// Turns sent at most (after trimming to the token budget).
pub const MAX_TURNS: usize = 200;
/// A rough, conservative characters-per-token figure used for the budget.
pub const CHARS_PER_TOKEN: usize = 3;
/// The input budget (tokens) when the model's context window isn't known.
pub const DEFAULT_INPUT_BUDGET: u64 = 24_000;
/// The input budget is never above this, whatever the model allows.
pub const MAX_INPUT_BUDGET: u64 = 120_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    User,
    Assistant,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Turn {
    pub role: Role,
    pub text: String,
}

/// What is sent: frozen when the request starts.
#[derive(Clone, Debug)]
pub struct ChatRequest {
    pub provider: Provider,
    pub endpoint: Endpoint,
    pub model: String,
    pub system: String,
    pub turns: Vec<Turn>,
    pub max_tokens: u32,
}

/// Turns ready to send: empty turns dropped, the same role in a row merged, starting with the user
/// and ending with the user's message, and within `budget_tokens` (the oldest turns go first; the
/// last user message is always kept, cut if it alone is too long). Returns the turns and how many
/// of the given turns were left out.
pub fn prepare_turns(turns: &[Turn], budget_tokens: u64) -> (Vec<Turn>, usize) {
    let mut merged: Vec<Turn> = Vec::new();
    let mut source_count: Vec<usize> = Vec::new();
    for t in turns {
        if t.text.trim().is_empty() {
            continue;
        }
        match merged.last_mut() {
            Some(last) if last.role == t.role => {
                last.text.push_str("\n\n");
                last.text.push_str(&t.text);
                *source_count.last_mut().unwrap() += 1;
            }
            _ => {
                merged.push(t.clone());
                source_count.push(1);
            }
        }
    }
    // It must end with the user's message.
    while merged.last().is_some_and(|t| t.role != Role::User) {
        merged.pop();
        source_count.pop();
    }
    let budget = (budget_tokens as usize).saturating_mul(CHARS_PER_TOKEN);
    let mut used = 0usize;
    let mut keep_from = merged.len();
    for (i, t) in merged.iter().enumerate().rev() {
        let n = t.text.chars().count();
        if keep_from < merged.len() && (used + n > budget || merged.len() - i > MAX_TURNS) {
            break;
        }
        used += n;
        keep_from = i;
    }
    // It must start with the user's message.
    while keep_from < merged.len() && merged[keep_from].role != Role::User {
        keep_from += 1;
    }
    let kept_sources: usize = source_count[keep_from..].iter().sum();
    let mut out: Vec<Turn> = merged.split_off(keep_from);
    if let Some(last) = out.last_mut() {
        if last.text.chars().count() > budget.max(1) {
            last.text = last.text.chars().take(budget.max(1)).collect();
        }
    }
    let omitted = turns.iter().filter(|t| !t.text.trim().is_empty()).count() - kept_sources;
    (out, omitted)
}

pub struct Built {
    pub url: String,
    /// Without the key: the caller adds it with `auth_headers`.
    pub headers: Vec<(String, String)>,
    pub body: String,
}

pub fn auth_headers(provider: Provider, key: Option<&str>) -> Vec<(String, String)> {
    match (provider, key) {
        (Provider::Anthropic, Some(k)) => vec![("x-api-key".into(), k.into())],
        (Provider::Gemini, Some(k)) => vec![("x-goog-api-key".into(), k.into())],
        (_, Some(k)) => vec![("Authorization".into(), format!("Bearer {}", k))],
        (_, None) => vec![],
    }
}

/// The streaming request for `r`.
pub fn build(r: &ChatRequest) -> Built {
    let base = &r.endpoint.base;
    let mut headers = vec![("Content-Type".to_string(), "application/json".to_string()), ("Accept".to_string(), "text/event-stream".to_string())];
    let role = |t: &Turn, assistant: &'static str| if t.role == Role::User { "user" } else { assistant };
    let (url, body) = match r.provider {
        Provider::OpenAi => {
            let input: Vec<Value> = r.turns.iter().map(|t| json!({ "role": role(t, "assistant"), "content": t.text })).collect();
            let mut b = json!({ "model": r.model, "input": input, "stream": true, "store": false, "max_output_tokens": r.max_tokens });
            if !r.system.is_empty() {
                b["instructions"] = json!(r.system);
            }
            (format!("{}/responses", base), b)
        }
        Provider::Anthropic => {
            headers.push(("anthropic-version".into(), ANTHROPIC_VERSION.into()));
            let messages: Vec<Value> = r.turns.iter().map(|t| json!({ "role": role(t, "assistant"), "content": t.text })).collect();
            let mut b = json!({ "model": r.model, "messages": messages, "stream": true, "max_tokens": r.max_tokens });
            if !r.system.is_empty() {
                b["system"] = json!(r.system);
            }
            (format!("{}/messages", base), b)
        }
        Provider::Gemini => {
            let contents: Vec<Value> = r.turns.iter().map(|t| json!({ "role": role(t, "model"), "parts": [{ "text": t.text }] })).collect();
            let mut b = json!({ "contents": contents, "generationConfig": { "maxOutputTokens": r.max_tokens } });
            if !r.system.is_empty() {
                b["systemInstruction"] = json!({ "parts": [{ "text": r.system }] });
            }
            (format!("{}/models/{}:streamGenerateContent?alt=sse", base, r.model), b)
        }
        Provider::Compatible => {
            let mut messages: Vec<Value> = Vec::new();
            if !r.system.is_empty() {
                messages.push(json!({ "role": "system", "content": r.system }));
            }
            messages.extend(r.turns.iter().map(|t| json!({ "role": role(t, "assistant"), "content": t.text })));
            let b = json!({ "model": r.model, "messages": messages, "stream": true, "max_tokens": r.max_tokens });
            (format!("{}/chat/completions", base), b)
        }
    };
    Built { url, headers, body: body.to_string() }
}

/* ---------------- what the stream yields ---------------- */

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Usage {
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
}

impl Usage {
    /// "missing": nothing reported; "partial": one counter; "complete": both (zero included).
    pub fn state(&self) -> &'static str {
        match (self.input_tokens, self.output_tokens) {
            (None, None) => "missing",
            (Some(_), Some(_)) => "complete",
            _ => "partial",
        }
    }

    /// A newer report: counters it gives replace the old ones; counters it leaves out stay.
    fn update(&mut self, input: Option<u64>, output: Option<u64>) {
        if input.is_some() {
            self.input_tokens = input;
        }
        if output.is_some() {
            self.output_tokens = output;
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ChatError {
    pub code: String,
    pub message: String,
}

impl ChatError {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        ChatError { code: code.into(), message: message.into() }
    }
}

/// How a stream ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum End {
    /// The model finished: "stop", "length" (the response limit), "content_filter" or "other".
    Finished(&'static str),
    /// The provider reported an error in the stream.
    Failed(ChatError),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Piece {
    Text(String),
    End(End),
}

/// Reads one provider's events. Usage is kept here; text and the end are returned.
pub struct Adapter {
    provider: Provider,
    pub usage: Usage,
    /// The finish reason seen so far (Gemini and compatible streams end after it).
    finish: Option<&'static str>,
    pub ended: bool,
}

fn u64_at(v: &Value, path: &[&str]) -> Option<u64> {
    let mut cur = v;
    for k in path {
        cur = cur.get(k)?;
    }
    cur.as_u64()
}

fn str_at<'a>(v: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut cur = v;
    for k in path {
        cur = cur.get(k)?;
    }
    cur.as_str()
}

/// The error's type, code and status fields (whichever are given), lower case, joined by spaces.
/// The generic type "error" (OpenAI and Anthropic stream events) says nothing and is left out.
fn error_kind(e: &Value) -> String {
    ["type", "code", "status"].iter().filter_map(|k| str_at(e, &[k])).filter(|s| *s != "error").map(str::to_ascii_lowercase).collect::<Vec<_>>().join(" ")
}

/// An error a provider reported, typed from its code or type only.
pub fn stream_error(provider: Provider, v: &Value) -> ChatError {
    let e = v.get("error").filter(|x| x.is_object()).unwrap_or(v);
    let kind = error_kind(e);
    let code_num = u64_at(e, &["code"]).unwrap_or(0);
    classify_kind(provider, &kind, code_num as u16)
}

fn classify_kind(provider: Provider, kind: &str, status: u16) -> ChatError {
    let has = |s: &str| kind.contains(s);
    if has("rate_limit") || has("resource_exhausted") || has("insufficient_quota") || status == 429 {
        ChatError::new("rate_limited", "The provider is limiting requests (or the account has no credit). Try again later.")
    } else if has("overloaded") || has("unavailable") || has("server_error") || has("api_error") || has("internal") || status >= 500 {
        ChatError::new("unavailable", "The provider had a problem. Try again later.")
    } else if has("authentication") || has("invalid_api_key") || has("unauthenticated") || has("api_key_invalid") || status == 401 {
        ChatError::new("auth", "The key was refused. Check that it is correct and still active.")
    } else if has("permission") || status == 403 {
        ChatError::new("forbidden", "The key isn't allowed to use this model (check its permissions, project or region).")
    } else if has("model_not_found") || has("not_found") || status == 404 {
        ChatError::new("model_unavailable", "The model isn't available. Choose another in Settings > AI Assistant.")
    } else if has("unsupported") || has("invalid_request") && provider == Provider::Compatible {
        ChatError::new("unsupported", "The endpoint doesn't support this request.")
    } else if has("context_length") || has("too_long") || has("request_too_large") || status == 413 {
        ChatError::new("too_long", "The conversation is too long for this model. Start a new conversation.")
    } else if has("content_filter") || has("safety") || has("blocked") {
        ChatError::new("content_filter", "The provider declined to answer.")
    } else {
        ChatError::new("provider_error", "The provider reported an error.")
    }
}

/// A reply with an HTTP status other than 200: typed from the status and the error's code/type.
pub fn classify_status(provider: Provider, status: u16, body: &[u8]) -> ChatError {
    if (300..400).contains(&status) {
        return ChatError::new("redirect", "The server answered with a redirect, which isn't followed. Check the address.");
    }
    let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    // A JSON body can be a list (Gemini sometimes wraps errors in one).
    let v = v.as_array().and_then(|a| a.first().cloned()).unwrap_or(v);
    let e = v.get("error").filter(|x| x.is_object()).unwrap_or(&v);
    let mut kind = error_kind(e);
    if let Some(details) = e.get("details").and_then(Value::as_array) {
        for d in details {
            if let Some(r) = str_at(d, &["reason"]) {
                kind.push(' ');
                kind.push_str(&r.to_ascii_lowercase());
            }
        }
    }
    match status {
        400 if kind.contains("api_key_invalid") || kind.contains("api_key") => classify_kind(provider, "api_key_invalid", 401),
        400 if kind.contains("unsupported") => ChatError::new("unsupported", "The provider doesn't support this request with this model."),
        400 if kind.contains("context_length") || kind.contains("too_long") => classify_kind(provider, "too_long", 413),
        400 if kind.contains("model") && kind.contains("not") => classify_kind(provider, "model_not_found", 404),
        400 | 422 => ChatError::new("bad_request", format!("The provider refused the request ({}).", status)),
        408 => ChatError::new("timeout", "The server didn't answer in time."),
        404 if provider == Provider::Compatible && kind.is_empty() => {
            ChatError::new("unsupported", "This endpoint has no chat (/chat/completions) service, or the model isn't loaded.")
        }
        529 => classify_kind(provider, "overloaded", 529),
        s => {
            let c = classify_kind(provider, &kind, s);
            if c.code == "provider_error" {
                ChatError::new("http", format!("The provider refused the request ({}).", s))
            } else {
                c
            }
        }
    }
}

impl Adapter {
    pub fn new(provider: Provider) -> Self {
        Adapter { provider, usage: Usage::default(), finish: None, ended: false }
    }

    /// One event from the stream. Unknown events are skipped; an event whose data isn't JSON is
    /// skipped too (it's counted by the caller as malformed only if nothing else came).
    pub fn on_event(&mut self, ev: &sse::Event) -> Result<Vec<Piece>, ()> {
        if self.ended {
            return Ok(vec![]); // anything after the end is ignored
        }
        if self.provider == Provider::Compatible && ev.data.trim() == "[DONE]" {
            self.ended = true;
            return Ok(vec![Piece::End(End::Finished(self.finish.unwrap_or("stop")))]);
        }
        let v: Value = serde_json::from_str(&ev.data).map_err(|_| ())?;
        let mut out = Vec::new();
        match self.provider {
            Provider::OpenAi => self.openai(&ev.name, &v, &mut out),
            Provider::Anthropic => self.anthropic(&ev.name, &v, &mut out),
            Provider::Gemini => self.gemini(&v, &mut out),
            Provider::Compatible => self.compatible(&v, &mut out),
        }
        if out.iter().any(|p| matches!(p, Piece::End(_))) {
            self.ended = true;
        }
        Ok(out)
    }

    /// The stream ended (EOF) without an explicit end event: complete only when the provider's
    /// protocol allows that and a finish reason came.
    pub fn at_eof(&mut self) -> Option<End> {
        if self.ended {
            return None;
        }
        match self.provider {
            Provider::Gemini | Provider::Compatible => self.finish.map(End::Finished),
            _ => None,
        }
    }

    fn openai(&mut self, name: &str, v: &Value, out: &mut Vec<Piece>) {
        let t = str_at(v, &["type"]).unwrap_or(name);
        match t {
            "response.output_text.delta" => {
                if let Some(d) = str_at(v, &["delta"]) {
                    out.push(Piece::Text(d.to_string()));
                }
            }
            "response.completed" | "response.incomplete" | "response.failed" => {
                let r = v.get("response").unwrap_or(&Value::Null);
                if let Some(u) = r.get("usage").filter(|u| u.is_object()) {
                    self.usage.update(u64_at(u, &["input_tokens"]), u64_at(u, &["output_tokens"]));
                }
                out.push(Piece::End(match t {
                    "response.completed" => End::Finished("stop"),
                    "response.incomplete" => match str_at(r, &["incomplete_details", "reason"]) {
                        Some("max_output_tokens") => End::Finished("length"),
                        Some("content_filter") => End::Finished("content_filter"),
                        _ => End::Finished("other"),
                    },
                    _ => End::Failed(stream_error(self.provider, r)),
                }));
            }
            "error" => out.push(Piece::End(End::Failed(stream_error(self.provider, v)))),
            _ => {}
        }
    }

    fn anthropic(&mut self, name: &str, v: &Value, out: &mut Vec<Piece>) {
        let t = str_at(v, &["type"]).unwrap_or(name);
        match t {
            "message_start" => {
                if let Some(u) = v.get("message").and_then(|m| m.get("usage")) {
                    self.usage.update(u64_at(u, &["input_tokens"]), u64_at(u, &["output_tokens"]));
                }
            }
            "content_block_delta" => {
                if str_at(v, &["delta", "type"]) == Some("text_delta") {
                    if let Some(d) = str_at(v, &["delta", "text"]) {
                        out.push(Piece::Text(d.to_string()));
                    }
                }
            }
            "message_delta" => {
                if let Some(u) = v.get("usage") {
                    self.usage.update(u64_at(u, &["input_tokens"]), u64_at(u, &["output_tokens"]));
                }
                if let Some(r) = str_at(v, &["delta", "stop_reason"]) {
                    self.finish = Some(match r {
                        "end_turn" | "stop_sequence" => "stop",
                        "max_tokens" => "length",
                        "refusal" => "content_filter",
                        _ => "other",
                    });
                }
            }
            "message_stop" => out.push(Piece::End(End::Finished(self.finish.unwrap_or("stop")))),
            "error" => out.push(Piece::End(End::Failed(stream_error(self.provider, v)))),
            _ => {} // ping, content_block_start/stop and future events
        }
    }

    fn gemini(&mut self, v: &Value, out: &mut Vec<Piece>) {
        if v.get("error").is_some() {
            out.push(Piece::End(End::Failed(stream_error(self.provider, v))));
            return;
        }
        if let Some(u) = v.get("usageMetadata") {
            self.usage.update(u64_at(u, &["promptTokenCount"]), u64_at(u, &["candidatesTokenCount"]));
        }
        if str_at(v, &["promptFeedback", "blockReason"]).is_some() {
            out.push(Piece::End(End::Finished("content_filter")));
            return;
        }
        let Some(c) = v.get("candidates").and_then(Value::as_array).and_then(|a| a.first()) else { return };
        if let Some(parts) = c.get("content").and_then(|x| x.get("parts")).and_then(Value::as_array) {
            for p in parts {
                if p.get("thought").and_then(Value::as_bool) == Some(true) {
                    continue;
                }
                if let Some(t) = str_at(p, &["text"]) {
                    out.push(Piece::Text(t.to_string()));
                }
            }
        }
        if let Some(r) = str_at(c, &["finishReason"]) {
            self.finish = Some(match r {
                "STOP" => "stop",
                "MAX_TOKENS" => "length",
                "SAFETY" | "RECITATION" | "BLOCKLIST" | "PROHIBITED_CONTENT" | "SPII" | "IMAGE_SAFETY" => "content_filter",
                "FINISH_REASON_UNSPECIFIED" => return,
                _ => "other",
            });
        }
    }

    fn compatible(&mut self, v: &Value, out: &mut Vec<Piece>) {
        if v.get("error").is_some() {
            out.push(Piece::End(End::Failed(stream_error(self.provider, v))));
            return;
        }
        if let Some(u) = v.get("usage").filter(|u| u.is_object()) {
            self.usage.update(u64_at(u, &["prompt_tokens"]), u64_at(u, &["completion_tokens"]));
        }
        let Some(c) = v.get("choices").and_then(Value::as_array).and_then(|a| a.first()) else { return };
        if let Some(t) = str_at(c, &["delta", "content"]) {
            out.push(Piece::Text(t.to_string()));
        }
        if let Some(r) = str_at(c, &["finish_reason"]) {
            self.finish = Some(match r {
                "stop" => "stop",
                "length" => "length",
                "content_filter" => "content_filter",
                _ => "other",
            });
        }
    }
}

/* ---------------- running a request ---------------- */

pub const STREAM_TIMEOUT: Duration = Duration::from_secs(600);
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
pub const MAX_STREAM_BYTES: usize = 16 * 1024 * 1024;
/// The most of an error reply read to type the error.
const MAX_ERROR_BODY: usize = 64 * 1024;

/// How a request ended: exactly one per request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Outcome {
    /// "complete", "incomplete" (the stream stopped before its end), "cancelled" or "error".
    pub status: &'static str,
    /// For "complete": "stop", "length", "content_filter" or "other".
    pub finish: Option<&'static str>,
    pub usage: Usage,
    pub error: Option<ChatError>,
}

/// Sends `r` and streams the reply. `on_text` gets the text of each piece of the stream as it
/// arrives (joined, so one call per network read); it returns false to stop. `cancel` stops it too.
/// curl is stopped (and reaped) before this returns. Nothing is retried.
pub fn stream(r: &ChatRequest, key: Option<&str>, cancel: &AtomicBool, on_text: &mut dyn FnMut(&str) -> bool) -> Outcome {
    let b = build(r);
    let mut headers = b.headers;
    headers.extend(auth_headers(r.provider, key));
    let req = transport::Request {
        method: transport::Method::Post,
        url: b.url,
        headers,
        body: Some(b.body),
        loopback_http: r.endpoint.loopback_http,
        timeout: STREAM_TIMEOUT,
        connect_timeout: CONNECT_TIMEOUT,
        max_bytes: MAX_STREAM_BYTES,
    };
    let mut parser = sse::Parser::new();
    let mut adapter = Adapter::new(r.provider);
    let mut end: Option<End> = None;
    let mut malformed = 0usize;
    let mut got_text = false;
    let mut chars = 0usize;
    let mut too_long = false;
    let mut bad_stream = false;
    let mut consumer_stopped = false;
    let mut error_status: Option<u16> = None;
    let mut error_body: Vec<u8> = Vec::new();

    // Reads events; returns the text they carried. Sets `end` at the first end.
    let take = |events: Vec<sse::Event>, adapter: &mut Adapter, end: &mut Option<End>, malformed: &mut usize| -> String {
        let mut text = String::new();
        for ev in &events {
            match adapter.on_event(ev) {
                Ok(pieces) => {
                    for p in pieces {
                        match p {
                            Piece::Text(t) => {
                                if end.is_none() {
                                    text.push_str(&t)
                                }
                            }
                            Piece::End(e) => {
                                if end.is_none() {
                                    *end = Some(e)
                                }
                            }
                        }
                    }
                }
                Err(()) => *malformed += 1,
            }
        }
        text
    };

    let result = {
        let mut sink = |status: u16, bytes: &[u8]| -> bool {
            if status != 200 {
                error_status = Some(status);
                let room = MAX_ERROR_BODY.saturating_sub(error_body.len());
                error_body.extend_from_slice(&bytes[..bytes.len().min(room)]);
                return error_body.len() < MAX_ERROR_BODY;
            }
            let events = match parser.feed(bytes) {
                Ok(e) => e,
                Err(_) => {
                    bad_stream = true;
                    return false;
                }
            };
            let mut text = take(events, &mut adapter, &mut end, &mut malformed);
            if !text.is_empty() {
                let n = text.chars().count();
                if chars + n > MAX_REPLY_CHARS {
                    text = text.chars().take(MAX_REPLY_CHARS - chars).collect();
                    too_long = true;
                }
                chars += text.chars().count();
                got_text |= !text.is_empty();
                if !text.is_empty() && !cancel.load(Ordering::SeqCst) && !on_text(&text) {
                    consumer_stopped = true;
                    return false;
                }
            }
            // Stop reading once the stream has ended (or grown too long).
            end.is_none() && !too_long
        };
        transport::send(&req, cancel, Some(&mut sink))
    };

    let usage = adapter.usage.clone();
    let out = |status: &'static str, finish: Option<&'static str>, error: Option<ChatError>| Outcome { status, finish, usage: usage.clone(), error };
    if cancel.load(Ordering::SeqCst) || consumer_stopped {
        return out("cancelled", None, None);
    }
    match &result {
        Ok(resp) if resp.status != 200 => {
            let body = &resp.body[..resp.body.len().min(MAX_ERROR_BODY)];
            return out("error", None, Some(classify_status(r.provider, resp.status, body)));
        }
        Err(_) if error_status.is_some() => {
            return out("error", None, Some(classify_status(r.provider, error_status.unwrap_or(0), &error_body)));
        }
        _ => {}
    }
    if bad_stream {
        return out("error", None, Some(ChatError::new("malformed", "The provider's reply couldn't be read.")));
    }
    if too_long {
        return out("incomplete", None, Some(ChatError::new("reply_too_long", "The reply was longer than notepad.md keeps, so it was cut off.")));
    }
    if end.is_none() && result.is_ok() {
        if let Ok(rest) = parser.finish() {
            let text = take(rest, &mut adapter, &mut end, &mut malformed);
            if !text.is_empty() {
                got_text = true;
                if !on_text(&text) {
                    return out("cancelled", None, None);
                }
            }
        }
        if end.is_none() {
            end = adapter.at_eof();
        }
    }
    let usage = adapter.usage.clone();
    let out = |status: &'static str, finish: Option<&'static str>, error: Option<ChatError>| Outcome { status, finish, usage: usage.clone(), error };
    match (end, result) {
        (Some(End::Finished(f)), _) => out("complete", Some(f), None),
        (Some(End::Failed(e)), _) => out("error", None, Some(e)),
        (None, Err(e)) => {
            let status = if got_text { "incomplete" } else { "error" };
            out(status, None, Some(ChatError::new(e.code(), e.message())))
        }
        (None, Ok(_)) if malformed > 0 && !got_text => out("error", None, Some(ChatError::new("malformed", "The provider's reply couldn't be read."))),
        (None, Ok(_)) => out("incomplete", None, Some(ChatError::new("interrupted", "The reply stopped before it was finished."))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ep() -> Endpoint {
        Endpoint { base: "https://api.example.com/v1".into(), loopback_http: false }
    }

    fn req(p: Provider) -> ChatRequest {
        ChatRequest {
            provider: p,
            endpoint: ep(),
            model: "m-1".into(),
            system: "Be brief.".into(),
            turns: vec![
                Turn { role: Role::User, text: "Hi".into() },
                Turn { role: Role::Assistant, text: "Hello".into() },
                Turn { role: Role::User, text: "Again".into() },
            ],
            max_tokens: 4096,
        }
    }

    /// Feeds a recorded stream in pieces of `chunk` bytes; returns the text, the end and the usage.
    fn run(p: Provider, stream: &str, chunk: usize) -> (String, Option<End>, Usage, usize) {
        let mut parser = sse::Parser::new();
        let mut a = Adapter::new(p);
        let mut text = String::new();
        let mut end = None;
        let mut malformed = 0;
        let bytes = stream.as_bytes();
        let mut events = Vec::new();
        for c in bytes.chunks(chunk.max(1)) {
            events.extend(parser.feed(c).unwrap());
        }
        events.extend(parser.finish().unwrap());
        for e in &events {
            match a.on_event(e) {
                Ok(pieces) => {
                    for piece in pieces {
                        match piece {
                            Piece::Text(t) => text.push_str(&t),
                            Piece::End(x) => {
                                if end.is_none() {
                                    end = Some(x)
                                }
                            }
                        }
                    }
                }
                Err(()) => malformed += 1,
            }
        }
        if end.is_none() {
            end = a.at_eof();
        }
        (text, end, a.usage.clone(), malformed)
    }

    const OPENAI: &str = "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"status\":\"in_progress\"}}\n\n\
event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}\n\n\
event: response.output_text.annotation.added\ndata: {\"type\":\"response.output_text.annotation.added\",\"annotation\":{}}\n\n\
event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"lo 世界\"}\n\n\
event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":12,\"output_tokens\":0}}}\n\n";

    const ANTHROPIC: &str = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":25,\"output_tokens\":1}}}\n\n\
event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n\
event: ping\ndata: {\"type\": \"ping\"}\n\n\
event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}\n\n\
event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}\n\n\
event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n\
event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":15}}\n\n\
event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":17}}\n\n\
event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

    const GEMINI: &str = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"thinking\",\"thought\":true},{\"text\":\"Bon\"}],\"role\":\"model\"}}],\"usageMetadata\":{\"promptTokenCount\":9}}\r\n\r\n\
data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"jour\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":9,\"candidatesTokenCount\":3,\"totalTokenCount\":12}}\r\n\r\n";

    const COMPAT: &str = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n\
: keep-alive\n\n\
data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Yes\"}}]}\n\n\
data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n\
data: [DONE]\n\n";

    #[test]
    fn openai_stream() {
        for chunk in [1, 3, 7, 64, 10_000] {
            let (t, e, u, m) = run(Provider::OpenAi, OPENAI, chunk);
            assert_eq!(t, "Hello 世界");
            assert_eq!(e, Some(End::Finished("stop")));
            assert_eq!((u.input_tokens, u.output_tokens, u.state()), (Some(12), Some(0), "complete"), "zero is reported, not missing");
            assert_eq!(m, 0);
        }
        let inc = "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n";
        let (_, e, u, _) = run(Provider::OpenAi, inc, 5);
        assert_eq!((e, u.state()), (Some(End::Finished("length")), "missing"));
        let err = "event: error\ndata: {\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"secret prompt echo\"}\n\n";
        let (_, e, _, _) = run(Provider::OpenAi, err, 5);
        match e {
            Some(End::Failed(c)) => {
                assert_eq!(c.code, "rate_limited");
                assert!(!c.message.contains("secret"));
            }
            other => panic!("{other:?}"),
        }
        // Cut off before response.completed: no end.
        let cut = &OPENAI[..OPENAI.find("event: response.completed").unwrap()];
        let (t, e, _, _) = run(Provider::OpenAi, cut, 4);
        assert_eq!((t.as_str(), e), ("Hello 世界", None));
    }

    #[test]
    fn anthropic_stream_usage_is_snapshots() {
        for chunk in [1, 2, 9, 10_000] {
            let (t, e, u, m) = run(Provider::Anthropic, ANTHROPIC, chunk);
            assert_eq!(t, "Hi there");
            assert_eq!(e, Some(End::Finished("length")));
            // 25 input from message_start; output 17 (the last snapshot), not 1 + 15 + 17.
            assert_eq!((u.input_tokens, u.output_tokens), (Some(25), Some(17)));
            assert_eq!(m, 0);
        }
        let err = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n";
        assert_eq!(run(Provider::Anthropic, err, 3).1, Some(End::Failed(ChatError::new("unavailable", "The provider had a problem. Try again later."))));
        // Partial EOF: no message_stop.
        let cut = &ANTHROPIC[..ANTHROPIC.find("event: message_stop").unwrap()];
        assert_eq!(run(Provider::Anthropic, cut, 3).1, None);
    }

    #[test]
    fn gemini_stream() {
        for chunk in [1, 5, 10_000] {
            let (t, e, u, _) = run(Provider::Gemini, GEMINI, chunk);
            assert_eq!(t, "Bonjour", "thought parts are skipped");
            assert_eq!(e, Some(End::Finished("stop")));
            assert_eq!((u.input_tokens, u.output_tokens), (Some(9), Some(3)));
        }
        // Ends without a finish reason: incomplete.
        let first = &GEMINI[..GEMINI.find("\r\n\r\n").unwrap() + 4];
        let (_, e, u, _) = run(Provider::Gemini, first, 3);
        assert_eq!((e, u.state()), (None, "partial"));
        let blocked = "data: {\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}\n\n";
        assert_eq!(run(Provider::Gemini, blocked, 3).1, Some(End::Finished("content_filter")));
        let maxed = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"x\"}]},\"finishReason\":\"MAX_TOKENS\"}]}\n\n";
        assert_eq!(run(Provider::Gemini, maxed, 3).1, Some(End::Finished("length")));
        let err = "data: {\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"quota\"}}\n\n";
        assert_eq!(run(Provider::Gemini, err, 3).1.map(|e| matches!(e, End::Failed(c) if c.code == "rate_limited")), Some(true));
    }

    #[test]
    fn compatible_stream() {
        for chunk in [1, 4, 10_000] {
            let (t, e, u, m) = run(Provider::Compatible, COMPAT, chunk);
            assert_eq!(t, "Yes");
            assert_eq!(e, Some(End::Finished("stop")));
            assert_eq!(u.state(), "missing", "absent usage is tolerated");
            assert_eq!(m, 0);
        }
        // Usage on the last chunk; a stream that ends after the finish reason without [DONE].
        let s =
            "data: {\"choices\":[{\"delta\":{\"content\":\"a\"},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":1}}\n\n";
        let (_, e, u, _) = run(Provider::Compatible, s, 3);
        assert_eq!((e, u.input_tokens, u.output_tokens), (Some(End::Finished("length")), Some(4), Some(1)));
        // Without a finish reason or [DONE]: incomplete.
        assert_eq!(run(Provider::Compatible, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n", 3).1, None);
    }

    #[test]
    fn malformed_and_unknown_events_are_skipped_and_late_events_ignored() {
        let s = "data: {not json\n\nevent: weird\ndata: {\"type\":\"something.new\"}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"LATE\"}}]}\n\n";
        let (t, e, _, m) = run(Provider::Compatible, s, 2);
        assert_eq!((t.as_str(), e, m), ("ok", Some(End::Finished("stop")), 1));
        let late = format!(
            "{}event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"text_delta\",\"text\":\"LATE\"}}}}\n\n",
            ANTHROPIC
        );
        assert_eq!(run(Provider::Anthropic, &late, 7).0, "Hi there");
    }

    #[test]
    fn requests_match_each_contract() {
        let b = build(&req(Provider::OpenAi));
        let v: Value = serde_json::from_str(&b.body).unwrap();
        assert_eq!(b.url, "https://api.example.com/v1/responses");
        assert_eq!((v["stream"].as_bool(), v["store"].as_bool(), v["max_output_tokens"].as_u64()), (Some(true), Some(false), Some(4096)));
        assert_eq!(v["instructions"], "Be brief.");
        assert_eq!(v["input"][1]["role"], "assistant");

        let b = build(&req(Provider::Anthropic));
        let v: Value = serde_json::from_str(&b.body).unwrap();
        assert_eq!(b.url, "https://api.example.com/v1/messages");
        assert_eq!((v["stream"].as_bool(), v["max_tokens"].as_u64(), v["system"].as_str()), (Some(true), Some(4096), Some("Be brief.")));
        assert!(b.headers.iter().any(|(k, v)| k == "anthropic-version" && v == ANTHROPIC_VERSION));
        assert!(v["messages"].as_array().unwrap().iter().all(|m| m["role"] != "system"));

        let b = build(&req(Provider::Gemini));
        let v: Value = serde_json::from_str(&b.body).unwrap();
        assert_eq!(b.url, "https://api.example.com/v1/models/m-1:streamGenerateContent?alt=sse");
        assert_eq!(v["generationConfig"]["maxOutputTokens"], 4096);
        assert_eq!(v["contents"][1]["role"], "model");
        assert_eq!(v["systemInstruction"]["parts"][0]["text"], "Be brief.");

        let b = build(&req(Provider::Compatible));
        let v: Value = serde_json::from_str(&b.body).unwrap();
        assert_eq!(b.url, "https://api.example.com/v1/chat/completions");
        assert_eq!((v["stream"].as_bool(), v["max_tokens"].as_u64()), (Some(true), Some(4096)));
        assert_eq!(v["messages"][0]["role"], "system");

        // No key anywhere in what build() returns.
        for p in Provider::ALL {
            let b = build(&req(p));
            assert!(!b.headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("authorization") || k.contains("key")));
        }
        let mut r = req(Provider::OpenAi);
        r.system.clear();
        assert!(serde_json::from_str::<Value>(&build(&r).body).unwrap().get("instructions").is_none());
    }

    #[test]
    fn statuses_are_typed_without_the_servers_text() {
        let cases: [(Provider, u16, &str, &str); 11] = [
            (Provider::OpenAi, 401, r#"{"error":{"message":"Incorrect API key sk-abc","code":"invalid_api_key"}}"#, "auth"),
            (Provider::OpenAi, 404, r#"{"error":{"code":"model_not_found"}}"#, "model_unavailable"),
            (Provider::OpenAi, 429, r#"{"error":{"code":"rate_limit_exceeded"}}"#, "rate_limited"),
            (Provider::OpenAi, 400, r#"{"error":{"code":"unsupported_parameter"}}"#, "unsupported"),
            (Provider::Anthropic, 529, r#"{"type":"error","error":{"type":"overloaded_error"}}"#, "unavailable"),
            (Provider::Anthropic, 404, r#"{"type":"error","error":{"type":"not_found_error"}}"#, "model_unavailable"),
            (Provider::Gemini, 400, r#"{"error":{"code":400,"status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#, "auth"),
            (Provider::Gemini, 429, r#"[{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}]"#, "rate_limited"),
            (Provider::Compatible, 404, "not json", "unsupported"),
            (Provider::Compatible, 500, "", "unavailable"),
            (Provider::OpenAi, 302, "", "redirect"),
        ];
        for (p, s, body, code) in cases {
            let e = classify_status(p, s, body.as_bytes());
            assert_eq!(e.code, code, "{p:?} {s} {body}");
            assert!(!e.message.contains("sk-abc"));
        }
    }

    fn t(role: Role, s: &str) -> Turn {
        Turn { role, text: s.into() }
    }

    #[test]
    fn turns_are_prepared_and_budgeted() {
        use Role::*;
        // Empty turns go, same roles merge, a leading assistant turn and a trailing one go.
        let (out, omitted) = prepare_turns(
            &[t(Assistant, "intro"), t(User, "a"), t(User, "b"), t(Assistant, ""), t(Assistant, "c"), t(User, "d"), t(Assistant, "partial")],
            1000,
        );
        assert_eq!(out, vec![t(User, "a\n\nb"), t(Assistant, "c"), t(User, "d")]);
        assert_eq!(omitted, 2);
        // Budget: 10 tokens = 30 chars. The oldest turns go first; the result starts with the user.
        let long = "x".repeat(20);
        let (out, omitted) = prepare_turns(&[t(User, &long), t(Assistant, &long), t(User, "q1"), t(Assistant, "r1"), t(User, "q2")], 10);
        assert_eq!(out, vec![t(User, "q1"), t(Assistant, "r1"), t(User, "q2")]);
        assert_eq!(omitted, 2);
        // The last message alone too long: kept, cut to the budget.
        let (out, _) = prepare_turns(&[t(User, &"y".repeat(100))], 10);
        assert_eq!(out[0].text.len(), 30);
        // Unicode counts characters, not bytes.
        let (out, omitted) = prepare_turns(&[t(User, "日本語"), t(Assistant, "はい"), t(User, "🎉🎉")], 3);
        assert_eq!((out.len(), omitted), (3, 0));
        // At most MAX_TURNS.
        let many: Vec<Turn> = (0..(MAX_TURNS + 50)).map(|i| t(if i % 2 == 0 { User } else { Assistant }, "z")).collect();
        let many = [many, vec![t(User, "end")]].concat();
        let (out, _) = prepare_turns(&many, 1_000_000);
        assert!(out.len() <= MAX_TURNS && out.last().unwrap().text == "end" && out[0].role == User);
        assert!(prepare_turns(&[], 100).0.is_empty());
    }

    /// A one-shot server on 127.0.0.1 that sends `head`, then each piece of `pieces` after `gap`,
    /// then closes (or, with `hang`, waits until the client goes). Returns the base URL and the
    /// request it received.
    fn serve(head: &'static str, pieces: Vec<String>, gap: std::time::Duration, hang: bool) -> (String, std::sync::mpsc::Receiver<String>) {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://127.0.0.1:{}/v1", l.local_addr().unwrap().port());
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = Vec::new();
            let mut b = [0u8; 8192];
            // Read the head and the body (Content-Length).
            loop {
                let n = s.read(&mut b).unwrap_or(0);
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&b[..n]);
                let t = String::from_utf8_lossy(&buf).to_string();
                if let Some(i) = t.find("\r\n\r\n") {
                    let len = t
                        .lines()
                        .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                        .unwrap_or(0);
                    if buf.len() >= i + 4 + len {
                        break;
                    }
                }
            }
            let _ = tx.send(String::from_utf8_lossy(&buf).to_string());
            let _ = s.write_all(head.as_bytes());
            for p in pieces {
                std::thread::sleep(gap);
                let chunk = format!("{:x}\r\n{}\r\n", p.len(), p);
                if s.write_all(chunk.as_bytes()).is_err() {
                    return;
                }
                let _ = s.flush();
            }
            if hang {
                let _ = s.set_read_timeout(Some(std::time::Duration::from_secs(20)));
                while matches!(s.read(&mut b), Ok(n) if n > 0) {}
            } else {
                let _ = s.write_all(b"0\r\n\r\n");
                let _ = s.flush();
                let _ = s.set_read_timeout(Some(std::time::Duration::from_secs(5)));
                while matches!(s.read(&mut b), Ok(n) if n > 0) {}
            }
        });
        (base, rx)
    }

    const SSE_HEAD: &str = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n";

    fn local(p: Provider, base: &str) -> ChatRequest {
        let mut r = req(p);
        r.endpoint = Endpoint { base: base.into(), loopback_http: true };
        r
    }

    #[test]
    fn streams_over_curl_in_pieces() {
        // Split the recorded stream at awkward places (inside a multi-byte character and a CR LF).
        let s = ANTHROPIC.replace("\n", "\r\n");
        let bytes = s.as_bytes();
        let mut pieces = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let mut j = (i + 37).min(bytes.len());
            while !s.is_char_boundary(j) {
                j += 1;
            }
            pieces.push(s[i..j].to_string());
            i = j;
        }
        let (base, rx) = serve(SSE_HEAD, pieces, std::time::Duration::from_millis(2), false);
        let mut got = String::new();
        let mut calls = 0;
        let o = stream(&local(Provider::Anthropic, &base), Some("sk-ant-SENTINEL"), &AtomicBool::new(false), &mut |t| {
            got.push_str(t);
            calls += 1;
            true
        });
        assert_eq!((o.status, o.finish, o.error.clone()), ("complete", Some("length"), None), "{o:?}");
        assert_eq!(got, "Hi there");
        assert!(calls >= 2, "text arrives as it streams");
        assert_eq!((o.usage.input_tokens, o.usage.output_tokens), (Some(25), Some(17)));
        let sent = rx.recv().unwrap();
        assert!(sent.contains("\"stream\":true") && sent.contains("x-api-key: sk-ant-SENTINEL") && sent.contains("anthropic-version: 2023-06-01"));
    }

    #[test]
    fn cancel_stops_curl_quickly_and_reports_cancelled() {
        let pieces: Vec<String> = (0..400).map(|i| format!("data: {{\"choices\":[{{\"delta\":{{\"content\":\"w{} \"}}}}]}}\n\n", i)).collect();
        let (base, _rx) = serve(SSE_HEAD, pieces, std::time::Duration::from_millis(50), true);
        let cancel = std::sync::Arc::new(AtomicBool::new(false));
        let c2 = cancel.clone();
        let mut n = 0;
        let mut at: Option<std::time::Instant> = None;
        let o = stream(&local(Provider::Compatible, &base), None, &cancel, &mut |_| {
            n += 1;
            if n == 3 {
                c2.store(true, Ordering::SeqCst);
                at = Some(std::time::Instant::now());
            }
            true
        });
        let took = at.unwrap().elapsed();
        assert_eq!(o.status, "cancelled");
        assert!(took < std::time::Duration::from_secs(2), "stopped in {took:?}");
        assert!(n <= 4, "no text after the cancel ({n} calls)");
        // The consumer saying stop is a cancel too.
        let (base, _rx) =
            serve(SSE_HEAD, vec!["data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n".into(); 50], std::time::Duration::from_millis(30), true);
        let o = stream(&local(Provider::Compatible, &base), None, &AtomicBool::new(false), &mut |_| false);
        assert_eq!(o.status, "cancelled");
    }

    #[test]
    fn partial_eof_errors_and_bad_bytes() {
        // The stream stops mid-reply: the text so far is kept, the reply is incomplete.
        let (base, _rx) =
            serve(SSE_HEAD, vec!["data: {\"type\":\"response.output_text.delta\",\"delta\":\"half\"}\n\n".into()], std::time::Duration::ZERO, false);
        let mut got = String::new();
        let o = stream(&local(Provider::OpenAi, &base), Some("k"), &AtomicBool::new(false), &mut |t| {
            got.push_str(t);
            true
        });
        assert_eq!((o.status, got.as_str()), ("incomplete", "half"));
        assert_eq!(o.error.unwrap().code, "interrupted");
        // An HTTP error: typed, and the server's text isn't passed on.
        let body = r#"{"error":{"type":"rate_limit_error","message":"slow down, prompt was: SECRET"}}"#;
        let (base, _rx) = serve(
            "HTTP/1.1 429 Too Many\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n",
            vec![body.into()],
            std::time::Duration::ZERO,
            false,
        );
        let o = stream(&local(Provider::Anthropic, &base), Some("k"), &AtomicBool::new(false), &mut |_| true);
        let e = o.error.unwrap();
        assert_eq!((o.status, e.code.as_str()), ("error", "rate_limited"));
        assert!(!e.message.contains("SECRET"));
        // Nothing but garbage: malformed.
        let (base, _rx) = serve(SSE_HEAD, vec!["data: <html>oops</html>\n\n".into()], std::time::Duration::ZERO, false);
        let o = stream(&local(Provider::Gemini, &base), Some("k"), &AtomicBool::new(false), &mut |_| true);
        assert_eq!((o.status, o.error.unwrap().code.as_str()), ("error", "malformed"));
        // Nobody listening: a connection error, typed.
        let o = stream(&local(Provider::Compatible, "http://127.0.0.1:9/v1"), None, &AtomicBool::new(false), &mut |_| true);
        assert_eq!((o.status, o.error.unwrap().code.as_str()), ("error", "connection"));
    }
}
