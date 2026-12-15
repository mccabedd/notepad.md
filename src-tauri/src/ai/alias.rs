//! v2.4.1: user-defined Keyword Aliases. A message whose first word (after optional leading
//! whitespace) is a keyword the user defined is sent with that word replaced by its instruction.
//! The page expands it once at the composer (ui/ai-alias.js, the same rules); the backend checks
//! the expansion against the saved settings when a request is prepared and admitted. An alias
//! supplies text only: it never turns on web search, grants write access or allows memory.
//!
//! Local to this machine: kept in ai-config.json with the other AI settings (never in the
//! settings export), off and empty by default.

use serde::{Deserialize, Serialize};

/// At most this many aliases.
pub const MAX_ALIASES: usize = 128;
/// A keyword: 1 to 64 characters (Unicode scalar values), no whitespace or control characters.
pub const MAX_KEYWORD_CHARS: usize = 64;
/// An instruction: up to 4 KiB of UTF-8.
pub const MAX_INSTRUCTION_BYTES: usize = 4096;
/// All instructions together: up to 128 KiB of UTF-8, so the settings file (read up to
/// CONFIG_MAX_BYTES, mod.rs) always holds them with every other setting, escaping included.
pub const MAX_TOTAL_BYTES: usize = 128 * 1024;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Alias {
    pub keyword: String,
    pub instruction: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Aliases {
    /// Whether aliases are expanded. Off keeps the list (nothing is expanded).
    pub enabled: bool,
    pub items: Vec<Alias>,
}

/// Whitespace as the page's composer sees it: exactly JavaScript's `\s` (WhiteSpace and
/// LineTerminator), so the backend splits the first word where the page does.
pub fn is_ws(c: char) -> bool {
    matches!(c, '\t' | '\n' | '\u{b}' | '\u{c}' | '\r' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'..='\u{200a}' | '\u{2028}' | '\u{2029}' | '\u{202f}' | '\u{205f}' | '\u{3000}' | '\u{feff}')
}

/// Quotation marks, straight and curly (and the low, angle and back quotes): a first word that
/// starts with one is quoted, so it is sent as typed, never expanded (Codex v2.4.1 review 2).
/// The page's AK_QUOTE_RE lists the same characters.
pub fn is_quote(c: char) -> bool {
    matches!(c, '"' | '\'' | '`' | '\u{2018}' | '\u{2019}' | '\u{201a}' | '\u{201b}' | '\u{201c}' | '\u{201d}' | '\u{201e}' | '\u{201f}' | '\u{ab}' | '\u{bb}' | '\u{2039}' | '\u{203a}')
}

/// The lookup form of a keyword or word: full Unicode lowercase (as JavaScript's toLowerCase),
/// with final sigma read as sigma, so a word's case never decides whether it matches.
pub fn fold(s: &str) -> String {
    s.to_lowercase().replace('\u{3c2}', "\u{3c3}")
}

/// Why a keyword can't be used, or None.
pub fn keyword_error(k: &str) -> Option<&'static str> {
    if k.is_empty() {
        return Some("Enter a keyword for each alias.");
    }
    if k.chars().count() > MAX_KEYWORD_CHARS {
        return Some("A keyword can be up to 64 characters.");
    }
    if k.chars().any(|c| is_ws(c) || c.is_whitespace() || c.is_control()) {
        return Some("A keyword is one word: no spaces or line breaks.");
    }
    // A quoted first word is never expanded, so a keyword that starts with a quotation mark could
    // never be used: refused when saved, and left out when read from the settings file.
    if k.starts_with(is_quote) {
        return Some("A keyword can't start with a quotation mark: a quoted word is always sent as typed.");
    }
    None
}

/// Why an instruction can't be used, or None. Line breaks and tabs are kept; other control
/// characters are refused.
pub fn instruction_error(i: &str) -> Option<&'static str> {
    if i.trim_matches(is_ws).is_empty() {
        return Some("Enter an instruction for each alias.");
    }
    if i.len() > MAX_INSTRUCTION_BYTES {
        return Some("An instruction can be up to 4 KB.");
    }
    if i.chars().any(|c| c.is_control() && c != '\n' && c != '\t') {
        return Some("An instruction can't contain control characters.");
    }
    None
}

/// The whole list, checked before anything is replaced: the first problem, or None.
pub fn validate(a: &Aliases) -> Option<&'static str> {
    if a.items.len() > MAX_ALIASES {
        return Some("You can have up to 128 aliases.");
    }
    let mut seen = std::collections::HashSet::new();
    let mut total = 0usize;
    for it in &a.items {
        if let Some(m) = keyword_error(&it.keyword).or_else(|| instruction_error(&it.instruction)) {
            return Some(m);
        }
        if !seen.insert(fold(&it.keyword)) {
            return Some("Each keyword can be used once (capitals don't make a different keyword).");
        }
        total += it.instruction.len();
    }
    if total > MAX_TOTAL_BYTES {
        return Some("All instructions together can be up to 128 KB.");
    }
    None
}

/// Saved alias data as it is read from the settings file: anything malformed is left out (an
/// entry that isn't valid, a repeated keyword, entries past the limits) without touching the
/// other settings, which are read separately.
pub fn from_saved(v: Option<serde_json::Value>) -> Aliases {
    let Some(serde_json::Value::Object(o)) = v else { return Aliases::default() };
    let enabled = o.get("enabled").and_then(|e| e.as_bool()).unwrap_or(false);
    let mut out = Aliases { enabled, items: Vec::new() };
    let mut seen = std::collections::HashSet::new();
    let mut total = 0usize;
    if let Some(serde_json::Value::Array(list)) = o.get("items") {
        for x in list {
            if out.items.len() == MAX_ALIASES {
                break;
            }
            let (Some(k), Some(i)) = (x.get("keyword").and_then(|k| k.as_str()), x.get("instruction").and_then(|i| i.as_str())) else { continue };
            if keyword_error(k).is_some() || instruction_error(i).is_some() || total + i.len() > MAX_TOTAL_BYTES || !seen.insert(fold(k)) {
                continue;
            }
            total += i.len();
            out.items.push(Alias { keyword: k.to_string(), instruction: i.to_string() });
        }
    }
    out
}

/// The message as it is sent: with aliases on and its first word a keyword, that word replaced by
/// the keyword's instruction (once); everything else, leading whitespace included, exactly as
/// typed. The word ends at the first whitespace, which stays, so no separator is ever added.
/// None: nothing to expand (off, no word, or no keyword matches).
pub fn resolve(text: &str, a: &Aliases) -> Option<String> {
    if !a.enabled || a.items.is_empty() {
        return None;
    }
    let rest = text.trim_start_matches(is_ws);
    let lead = &text[..text.len() - rest.len()];
    let end = rest.find(is_ws).unwrap_or(rest.len());
    let (word, tail) = rest.split_at(end);
    // A quoted first word is literal, whatever the saved list holds (even a hand-edited keyword
    // that starts with a quotation mark).
    if word.is_empty() || word.starts_with(is_quote) {
        return None;
    }
    let w = fold(word);
    let it = a.items.iter().find(|it| fold(&it.keyword) == w)?;
    Some(format!("{lead}{}{tail}", it.instruction))
}

/// Admission (prepare and chat start): `typed`, expanded under the saved aliases, must give
/// exactly `effective`. Err: the message or the aliases changed since the page expanded it.
pub fn check(typed: &str, effective: &str, a: &Aliases) -> Result<(), &'static str> {
    match resolve(typed, a) {
        Some(e) if e == effective => Ok(()),
        _ => Err(STALE),
    }
}

pub const STALE: &str = "Your Keyword Aliases changed while this message was prepared. Nothing was sent. Check the message, then press Send again.";

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    const VECTORS: &str = include_str!("../../../tests/alias-vectors.json");

    fn aliases(v: &Value) -> Aliases {
        serde_json::from_value(v.clone()).unwrap()
    }

    /// The vectors the page's tests read too (tests/check-alias.js): one meaning on both sides.
    #[test]
    fn shared_vectors_resolve() {
        let v: Value = serde_json::from_str(VECTORS).unwrap();
        let mut n = 0;
        for case in v["resolve"].as_array().unwrap() {
            let a = aliases(&case["aliases"]);
            let got = resolve(case["text"].as_str().unwrap(), &a);
            let want = case["effective"].as_str().map(str::to_string);
            assert_eq!(got, want, "case {}", case["name"]);
            n += 1;
        }
        assert!(n >= 20);
    }

    #[test]
    fn shared_vectors_validate() {
        let v: Value = serde_json::from_str(VECTORS).unwrap();
        for case in v["validate"].as_array().unwrap() {
            let a = aliases(&case["aliases"]);
            assert_eq!(validate(&a).is_none(), case["ok"].as_bool().unwrap(), "case {}", case["name"]);
        }
    }

    /// Codex v2.4.1 review 2: what the settings file keeps, from the same vectors as the page.
    #[test]
    fn shared_vectors_sanitize() {
        let v: Value = serde_json::from_str(VECTORS).unwrap();
        for case in v["sanitize"].as_array().unwrap() {
            let a = from_saved(Some(case["saved"].clone()));
            let kept: Vec<&str> = case["kept"].as_array().unwrap().iter().map(|k| k.as_str().unwrap()).collect();
            assert_eq!(a.items.iter().map(|i| i.keyword.as_str()).collect::<Vec<_>>(), kept, "case {}", case["name"]);
            assert_eq!(a.enabled, case["enabled"].as_bool().unwrap(), "case {}", case["name"]);
            // Every kept keyword can be invoked (with the switch on): its own word expands to its
            // instruction.
            let mut on = a.clone();
            on.enabled = true;
            for it in &a.items {
                assert_eq!(resolve(&format!("{} x", it.keyword), &on), Some(format!("{} x", it.instruction)), "case {}", case["name"]);
            }
        }
    }

    #[test]
    fn quoted_first_word_is_literal() {
        for q in ['"', '\'', '`', '\u{2018}', '\u{2019}', '\u{201c}', '\u{201d}', '\u{201e}', '\u{ab}', '\u{bb}', '\u{2039}', '\u{203a}'] {
            let k = format!("{q}tldr");
            assert!(keyword_error(&k).is_some(), "{k}");
            // Even a hand-edited list holding it never expands it.
            let a = Aliases { enabled: true, items: vec![Alias { keyword: k.clone(), instruction: "WRONG".into() }] };
            assert_eq!(resolve(&format!("{k} x"), &a), None);
        }
        assert!(keyword_error("tldr\u{201d}").is_none());
    }

    #[test]
    fn limits() {
        let item = |k: String, i: String| Alias { keyword: k, instruction: i };
        let mut a = Aliases { enabled: true, items: (0..MAX_ALIASES).map(|n| item(format!("k{n}"), "x".repeat(900))).collect() }; // under the 128 KB total throughout
        assert_eq!(validate(&a), None);
        a.items.push(item("extra".into(), "x".into()));
        assert!(validate(&a).is_some());
        a.items.pop();
        a.items[0].instruction = "é".repeat(2048); // 4096 bytes
        assert_eq!(validate(&a), None);
        a.items[0].instruction.push('x');
        assert!(validate(&a).is_some());
        let big = Aliases { enabled: true, items: (0..40).map(|n| item(format!("k{n}"), "x".repeat(4000))).collect() };
        assert_eq!(validate(&big), Some("All instructions together can be up to 128 KB."));
        assert!(keyword_error(&"a".repeat(64)).is_none());
        assert!(keyword_error(&"a".repeat(65)).is_some());
        assert!(keyword_error("a\u{85}b").is_some());
        assert!(keyword_error("a\u{feff}b").is_some());
        assert!(instruction_error("line\nbreak\ttab").is_none());
        assert!(instruction_error("bad\u{0}").is_some());
        assert!(instruction_error("bad\r\n").is_some());
    }

    #[test]
    fn saved_data_is_sanitized_entry_by_entry() {
        let v: Value = serde_json::json!({ "enabled": true, "items": [
            { "keyword": "ok", "instruction": "Fine." },
            { "keyword": "two words", "instruction": "x" },
            { "keyword": "OK", "instruction": "duplicate" },
            { "keyword": "num", "instruction": 5 },
            "not an object",
            { "keyword": "fine2", "instruction": "Also fine." }
        ]});
        let a = from_saved(Some(v));
        assert!(a.enabled);
        assert_eq!(a.items.iter().map(|i| i.keyword.as_str()).collect::<Vec<_>>(), ["ok", "fine2"]);
        assert_eq!(from_saved(Some(serde_json::json!("garbage"))), Aliases::default());
        assert_eq!(from_saved(Some(serde_json::json!({ "enabled": "yes", "items": {} }))), Aliases::default());
        assert_eq!(from_saved(None), Aliases::default());
    }

    #[test]
    fn check_binds_typed_and_effective() {
        let a = Aliases { enabled: true, items: vec![Alias { keyword: "tldr".into(), instruction: "Summarize:".into() }] };
        assert!(check("tldr  x", "Summarize:  x", &a).is_ok());
        assert!(check("tldr x", "Summarize: y", &a).is_err());
        assert!(check("plain", "plain", &a).is_err()); // nothing expands: not an expanded request
        let off = Aliases { enabled: false, ..a.clone() };
        assert!(check("tldr x", "Summarize: x", &off).is_err());
        let changed = Aliases { enabled: true, items: vec![Alias { keyword: "tldr".into(), instruction: "Briefly:".into() }] };
        assert!(check("tldr x", "Summarize: x", &changed).is_err());
    }
}
