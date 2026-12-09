//! Where AI requests may go.
//!
//! - The native providers have fixed hosts, compiled in. Nothing typed in chat or returned by a
//!   provider can change them.
//! - The custom OpenAI-compatible endpoint comes from Settings only. It must be HTTPS, or plain HTTP
//!   to this PC (loopback: localhost, 127.x.x.x, ::1) for local servers such as LM Studio and
//!   Ollama. It is parsed structurally; a user name or password, a fragment or a query string is
//!   refused, as is anything that isn't a plain base URL.
//! - Test builds only (feature `ai-fixture`): NOTEPADMD_AI_FIXTURE_URL=http://127.0.0.1:<port>
//!   replaces the native hosts, so the native adapters can be run against a local fake server.

use tauri::Url;

pub const MAX_URL_LEN: usize = 512;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Provider {
    OpenAi,
    Anthropic,
    Gemini,
    Compatible,
}

impl Provider {
    pub const ALL: [Provider; 4] = [Provider::OpenAi, Provider::Anthropic, Provider::Gemini, Provider::Compatible];

    pub fn id(self) -> &'static str {
        match self {
            Provider::OpenAi => "openai",
            Provider::Anthropic => "anthropic",
            Provider::Gemini => "gemini",
            Provider::Compatible => "compatible",
        }
    }

    pub fn from_id(id: &str) -> Option<Provider> {
        Provider::ALL.into_iter().find(|p| p.id() == id)
    }

    #[allow(dead_code)] // used from Stage 2 (chat header)
    pub fn label(self) -> &'static str {
        match self {
            Provider::OpenAi => "OpenAI",
            Provider::Anthropic => "Anthropic",
            Provider::Gemini => "Google Gemini",
            Provider::Compatible => "OpenAI-compatible endpoint",
        }
    }

    /// The fixed base URL of a native provider (no trailing slash).
    pub fn native_base(self) -> Option<&'static str> {
        match self {
            Provider::OpenAi => Some("https://api.openai.com/v1"),
            Provider::Anthropic => Some("https://api.anthropic.com/v1"),
            Provider::Gemini => Some("https://generativelanguage.googleapis.com/v1beta"),
            Provider::Compatible => None,
        }
    }
}

/// A checked destination: the base URL every request of a profile is built from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Endpoint {
    /// Normalised base URL without a trailing slash, e.g. https://api.openai.com/v1.
    pub base: String,
    /// Plain HTTP to this PC: curl is told to allow only http and to ignore proxies.
    pub loopback_http: bool,
}

impl Endpoint {
    /// The identity a saved key is bound to.
    pub fn identity(&self) -> &str {
        &self.base
    }
}

/// Test builds only: the fake server that stands in for every native host.
fn fixture_base() -> Option<String> {
    if !cfg!(feature = "ai-fixture") {
        return None;
    }
    let u = std::env::var("NOTEPADMD_AI_FIXTURE_URL").ok()?;
    let rest = u.strip_prefix("http://127.0.0.1:")?;
    if rest.is_empty() || !rest.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    Some(u)
}

/// The endpoint of a profile: a native provider's fixed host, or the custom URL from Settings.
pub fn resolve(provider: Provider, custom_base: &str) -> Result<Endpoint, &'static str> {
    if let Some(native) = provider.native_base() {
        if let Some(f) = fixture_base() {
            let path = &native[native.find("/v").unwrap_or(native.len())..];
            return Ok(Endpoint { base: format!("{}{}", f, path), loopback_http: true });
        }
        return Ok(Endpoint { base: native.to_string(), loopback_http: false });
    }
    parse_custom(custom_base)
}

fn is_loopback_host(url: &Url) -> bool {
    let Some(h) = url.host_str() else {
        return false;
    };
    if h.eq_ignore_ascii_case("localhost") {
        return true;
    }
    let h = h.strip_prefix('[').and_then(|x| x.strip_suffix(']')).unwrap_or(h);
    h.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

/// Checks a custom base URL typed in Settings. Returns the normalised endpoint, or the reason.
pub fn parse_custom(s: &str) -> Result<Endpoint, &'static str> {
    const BAD: &str = "Use a base URL such as https://example.com/v1, or http://localhost:1234/v1 for a server on this PC.";
    if s.is_empty() {
        return Err("Enter the endpoint's base URL.");
    }
    if s.len() > MAX_URL_LEN || s.chars().any(|c| c.is_control() || c.is_whitespace() || c == '\\') {
        return Err(BAD);
    }
    let lower = s.to_ascii_lowercase();
    if !(lower.starts_with("https://") || lower.starts_with("http://")) {
        return Err(BAD);
    }
    // The raw text is checked too: the parser drops an empty "?" or "#", and both must be refused.
    if s.contains('?') || s.contains('#') {
        return Err("The URL can't have a query (?...) or a fragment (#...).");
    }
    // Also on the raw text: the parser resolves "/../" and "%2e" before they could be seen.
    if s.contains('%') || s.split('/').skip(3).any(|seg| seg == ".." || seg == ".") {
        return Err(BAD);
    }
    if s.contains('@') {
        return Err("The URL can't contain a user name, password or key. Enter the key in the API key field.");
    }
    let url = Url::parse(s).map_err(|_| BAD)?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err("The URL can't contain a user name, password or key. Enter the key in the API key field.");
    }
    if url.query().is_some() || url.fragment().is_some() {
        return Err("The URL can't have a query (?...) or a fragment (#...).");
    }
    if url.cannot_be_a_base() || url.host_str().is_none_or(str::is_empty) {
        return Err(BAD);
    }
    let loopback = is_loopback_host(&url);
    match url.scheme() {
        "https" => {}
        "http" if loopback => {}
        "http" => return Err("Use https://. Plain http:// is only allowed for a server on this PC (localhost, 127.0.0.1 or [::1])."),
        _ => return Err(BAD),
    }
    if url.port() == Some(0) {
        return Err(BAD);
    }
    let path = url.path();
    if path.split('/').any(|seg| seg == ".." || seg == ".") || path.contains("//") || path.contains('%') {
        return Err(BAD);
    }
    let mut base = url.as_str().to_string();
    while base.ends_with('/') {
        base.pop();
    }
    Ok(Endpoint { base, loopback_http: url.scheme() == "http" })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_hosts_are_fixed() {
        let e = resolve(Provider::OpenAi, "https://evil.example").unwrap();
        assert_eq!(e.base, "https://api.openai.com/v1");
        assert!(!e.loopback_http);
        assert_eq!(resolve(Provider::Anthropic, "").unwrap().base, "https://api.anthropic.com/v1");
        assert_eq!(resolve(Provider::Gemini, "").unwrap().base, "https://generativelanguage.googleapis.com/v1beta");
    }

    #[test]
    fn good_custom_urls_are_normalised() {
        let e = parse_custom("https://llm.example.com/v1/").unwrap();
        assert_eq!(e.base, "https://llm.example.com/v1");
        assert!(!e.loopback_http);
        let e = parse_custom("http://localhost:1234/v1").unwrap();
        assert_eq!(e.base, "http://localhost:1234/v1");
        assert!(e.loopback_http);
        assert!(parse_custom("http://127.0.0.1:11434/v1").unwrap().loopback_http);
        assert!(parse_custom("http://[::1]:11434/v1").unwrap().loopback_http);
        assert!(parse_custom("HTTPS://Example.com:8443").is_ok());
    }

    #[test]
    fn unsafe_custom_urls_are_refused() {
        for bad in [
            "",
            "ftp://example.com",
            "file:///C:/x",
            "http://example.com/v1",
            "http://192.168.1.10:1234/v1",
            "https://user:pass@example.com/v1",
            "https://sk-secret@example.com/v1",
            "https://example.com/v1?key=abc",
            "https://example.com/v1?",
            "https://example.com/v1#frag",
            "https://example.com/v1#",
            "https://example.com/../v1",
            "https://example.com/a/%2e%2e/v1",
            "https://exa mple.com",
            "https://example.com/v1\r\nX-Evil: 1",
            "https://example.com:0/v1",
            "javascript:alert(1)",
            "https://",
            "localhost:1234",
        ] {
            assert!(parse_custom(bad).is_err(), "{bad:?} should be refused");
        }
        assert!(parse_custom(&format!("https://example.com/{}", "a".repeat(600))).is_err());
    }

    #[test]
    fn localhost_lookalikes_are_not_loopback() {
        assert!(parse_custom("http://localhost.evil.com/v1").is_err());
        assert!(parse_custom("http://127.0.0.1.nip.io/v1").is_err());
    }

    #[test]
    fn provider_ids_round_trip() {
        for p in Provider::ALL {
            assert_eq!(Provider::from_id(p.id()), Some(p));
        }
        assert_eq!(Provider::from_id(""), None);
        assert_eq!(Provider::from_id("OpenAI"), None);
    }
}
