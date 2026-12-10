//! Usage and estimated cost (Stage 5), and the optional monthly spending limit.
//!
//! - What is counted: notepad.md's own chat requests on this computer, nothing else. Providers give
//!   no supported way to read an account's balance or spend with an ordinary API key (their usage
//!   and cost APIs need administrator keys), so account-wide figures and credits are never shown;
//!   Settings links to the provider's billing page instead.
//! - Costs are estimates: the tokens the provider reported, times the rates in force — the user's
//!   own rates for the model when entered, else the built-in table (`PRICING_CHECKED`, with each
//!   provider's pricing page). OpenAI-compatible endpoints have no known prices: their usage is
//!   shown, their cost is "not available". A cost that isn't known is never shown as zero.
//! - Money is kept in whole micro-dollars (i64), rounded up.
//! - The ledger (`ai-usage.json` in the data folder) holds no text: time, provider, model, token
//!   counts, the estimate and how it was made, and the outcome. Recent records are capped;
//!   daily and monthly totals are kept for a while.
//! - The spending limit (off by default) is a notepad.md-only estimate, not a provider cap. Before
//!   each request an upper-bound estimate is reserved under one lock, so concurrent requests can't
//!   overshoot it together; the request is refused when prices are unknown, the ledger can't be
//!   written or read, or spend plus reservations plus this estimate would pass the limit.
//!   Reservations are written to the ledger before the request is sent: one left by a crash is
//!   counted in full at the next start. When the request ends the reservation becomes the
//!   estimated cost of the usage reported. It is released (nothing counted) only on positive
//!   evidence that no billable work was done: the request never reached the server (see
//!   `TransportError::before_send`), or the server definitively rejected it with a redirect or a
//!   client-error status (`rejected_status`). Every other outcome is ambiguous — a server error
//!   (5xx), a timeout, a broken connection, a cancel, a cut-off reply, usage not reported — and
//!   keeps the whole reservation ("held": actual cost unknown, the reserved estimate counted),
//!   because the provider may still charge for it.
//! - A request belongs to the month (local time) in which it started.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

use super::chat::{Outcome, Usage};
use super::endpoint::Provider;
use super::search;

pub const PRICING_CHECKED: &str = "2026-12-10";
/// Days after which the built-in prices are flagged as possibly out of date.
pub const PRICING_STALE_DAYS: i64 = 60;
const VERSION: u32 = 1;
const MAX_RECENT: usize = 200;
const KEEP_DAYS: usize = 62;
const KEEP_MONTHS: usize = 24;
/// Most user rates kept.
pub const MAX_RATES: usize = 50;
/// The highest spending limit accepted (USD).
pub const MAX_LIMIT_MICRO: i64 = 100_000 * MICRO;
pub const MICRO: i64 = 1_000_000;

/// Reservation: what one search may add to the prompt (tokens), and the thinking allowance for
/// Gemini, which bills thoughts apart from the response limit.
pub const SEARCH_INPUT_ALLOWANCE: u64 = 30_000;
pub const GEMINI_THINKING_ALLOWANCE: u64 = 32_768;
/// Tokens added to the payload's bytes for the request's framing.
pub const INPUT_OVERHEAD: u64 = 1_000;

pub const OPENAI_PRICING: &str = "https://platform.openai.com/docs/pricing";
pub const ANTHROPIC_PRICING: &str = "https://platform.claude.com/docs/en/about-claude/pricing";
pub const GEMINI_PRICING: &str = "https://ai.google.dev/gemini-api/docs/pricing";

/// The provider's own billing page (credits and account-wide spend are shown only there).
pub fn dashboard(p: Provider) -> Option<&'static str> {
    match p {
        Provider::OpenAi => Some("https://platform.openai.com/account/billing"),
        Provider::Anthropic => Some("https://platform.claude.com/settings/billing"),
        Provider::Gemini => Some("https://aistudio.google.com/billing"),
        Provider::Compatible => None,
    }
}

pub fn pricing_page(p: Provider) -> Option<&'static str> {
    match p {
        Provider::OpenAi => Some(OPENAI_PRICING),
        Provider::Anthropic => Some(ANTHROPIC_PRICING),
        Provider::Gemini => Some(GEMINI_PRICING),
        Provider::Compatible => None,
    }
}

/* ---------------- prices ---------------- */

/// Rates in micro-dollars per million tokens (= dollars per token × 10^12), and per search call.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Price {
    pub input: i64,
    /// Cache reads; None = charged as input (the conservative choice when not published).
    pub cached: Option<i64>,
    /// Cache writes (Anthropic); None = charged as input.
    pub cache_write: Option<i64>,
    pub output: i64,
    /// Per web search call (micro-dollars).
    pub search_call: i64,
    /// Input tokens billed per search call on top of the usage reported (OpenAI's mini models).
    pub search_fixed_input: u64,
    /// Above this many prompt tokens, the long-context rates (input, output) apply.
    pub long: Option<(u64, i64, i64)>,
}

/// Where a price came from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PriceRef {
    /// "built-in" or "user".
    pub source: &'static str,
    /// The date the built-in table was checked, or "" for the user's own rates.
    pub checked: &'static str,
    pub page: Option<&'static str>,
}

const fn m(usd_per_mtok_x1000: i64) -> i64 {
    usd_per_mtok_x1000 * 1000
}

struct Entry {
    p: Provider,
    model: &'static str,
    /// In force from / until (local date, YYYYMMDD inclusive; 0 = open).
    from: u32,
    until: u32,
    price: Price,
}

const fn price(input: i64, cached: i64, output: i64) -> Price {
    Price { input: m(input), cached: Some(m(cached)), cache_write: None, output: m(output), search_call: 0, search_fixed_input: 0, long: None }
}

/// The built-in table (checked `PRICING_CHECKED` against each provider's pricing page). Figures
/// are dollars per million tokens × 1000.
fn table() -> Vec<Entry> {
    use Provider::*;
    let oa = |model: &'static str, i: i64, c: i64, o: i64, fixed: u64| Entry {
        p: OpenAi,
        model,
        from: 0,
        until: 0,
        price: Price { search_call: 10_000, search_fixed_input: fixed, ..price(i, c, o) },
    };
    // Anthropic: cache reads 0.1× input (0.05× on Opus 5.5 and Sonnet 5.5), 5-minute cache writes
    // 1.25× input; $10 per 1,000 searches.
    let an = |model: &'static str, i: i64, o: i64, read_div: i64| Entry {
        p: Anthropic,
        model,
        from: 0,
        until: 0,
        price: Price { input: m(i), cached: Some(m(i) / read_div), cache_write: Some(m(i) * 5 / 4), output: m(o), search_call: 10_000, search_fixed_input: 0, long: None },
    };
    let ge = |model: &'static str, from: u32, until: u32, i: i64, o: i64| Entry {
        p: Gemini,
        model,
        from,
        until,
        price: Price { input: m(i), cached: None, cache_write: None, output: m(o), search_call: 0, search_fixed_input: 0, long: None },
    };
    let mut t = vec![
        oa("gpt-5", 1250, 125, 10_000, 0),
        oa("gpt-5-mini", 250, 25, 2000, 0),
        oa("gpt-5-nano", 50, 5, 400, 0),
        oa("gpt-4.1", 2000, 500, 8000, 0),
        oa("gpt-4.1-mini", 400, 100, 1600, 8000),
        oa("gpt-4o-mini", 150, 75, 600, 8000),
        oa("gpt-5.5", 5000, 500, 30_000, 0),
        oa("gpt-5.6-sol", 5000, 500, 30_000, 0),
        oa("gpt-5.6-terra", 2000, 200, 12_000, 0),
        oa("gpt-5.6-luna", 200, 20, 1200, 0),
        oa("gpt-6.2-astra", 8000, 400, 40_000, 0),
        oa("gpt-6.2-sol", 2000, 100, 10_000, 0),
        an("claude-opus-5-5", 4000, 20_000, 20),
        an("claude-opus-5", 5000, 25_000, 10),
        an("claude-opus-4-8", 5000, 25_000, 10),
        an("claude-opus-4-7", 5000, 25_000, 10),
        an("claude-opus-4-6", 5000, 25_000, 10),
        an("claude-opus-4-5", 5000, 25_000, 10),
        an("claude-sonnet-5-5", 2000, 10_000, 20),
        an("claude-sonnet-5", 2000, 10_000, 10),
        an("claude-sonnet-4-6", 3000, 15_000, 10),
        an("claude-haiku-4-5", 1000, 5000, 10),
        an("claude-fable-5-2", 8000, 40_000, 10),
        an("claude-mythos-5-2", 8000, 40_000, 10),
        ge("gemini-3.8-flash", 0, 20261231, 750, 3750),
        ge("gemini-3.8-flash", 20270101, 0, 1500, 7500),
        ge("gemini-3.6-flash", 0, 20261231, 750, 3750),
        ge("gemini-3.6-flash", 20270101, 0, 1500, 7500),
        ge("gemini-3.1-flash-lite", 0, 0, 250, 1500),
        ge("gemini-3.5-flash-lite", 0, 0, 300, 2500),
        ge("gemini-4-hydrogen", 0, 0, 1500, 7500),
        ge("gemini-4-neon", 0, 0, 3000, 15_000),
        ge("gemini-4-carbon", 0, 0, 4000, 20_000),
    ];
    let mut haiku = an("claude-haiku-5-5", 100, 500, 10);
    haiku.price.long = Some((100_000, m(500), m(2500)));
    t.push(haiku);
    let mut pro = ge("gemini-3.1-pro-preview", 0, 0, 2000, 12_000);
    pro.price.long = Some((200_000, m(4000), m(18_000)));
    t.push(pro);
    t
}

/// A user's own rates for one model (dollars per million tokens, as typed).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct UserRate {
    pub provider: String,
    pub model: String,
    pub input: String,
    /// Optional: cache reads (input rate when empty).
    pub cached_input: String,
    pub output: String,
    /// Optional: dollars per 1,000 web searches.
    pub search_per_1k: String,
}

/// Parses dollars ("1.25", "0.000125", "20") into micro-dollars; at most 6 decimals, no sign.
pub fn parse_usd(s: &str) -> Option<i64> {
    let s = s.trim().trim_start_matches('$');
    if s.is_empty() || s.len() > 20 {
        return None;
    }
    let (whole, frac) = s.split_once('.').unwrap_or((s, ""));
    if whole.is_empty() && frac.is_empty() || !whole.chars().all(|c| c.is_ascii_digit()) || !frac.chars().all(|c| c.is_ascii_digit()) || frac.len() > 6 {
        return None;
    }
    let w: i64 = if whole.is_empty() { 0 } else { whole.parse().ok()? };
    let f: i64 = format!("{frac:0<6}").parse().ok()?;
    w.checked_mul(MICRO)?.checked_add(f)
}

/// Micro-dollars as dollars: "$0.0123" (cents when large, more digits when small).
pub fn fmt_usd(micro: i64) -> String {
    let neg = micro < 0;
    let v = micro.unsigned_abs();
    let s = if v >= 10 * MICRO as u64 {
        let c = v.div_ceil(10_000);
        format!("${}.{:02}", c / 100, c % 100)
    } else {
        let mut f = format!("{:06}", v % MICRO as u64);
        while f.len() > 2 && f.ends_with('0') {
            f.pop();
        }
        format!("${}.{}", v / MICRO as u64, f)
    };
    if neg {
        format!("-{s}")
    } else {
        s
    }
}

pub fn rate_errors(rates: &[UserRate]) -> Option<&'static str> {
    if rates.len() > MAX_RATES {
        return Some("Up to 50 models can have their own rates.");
    }
    let limit = 10_000 * MICRO;
    let ok = |s: &str, optional: bool| (optional && s.trim().is_empty()) || parse_usd(s).is_some_and(|v| v <= limit);
    for r in rates {
        let Some(p) = Provider::from_id(&r.provider) else { return Some("Each rate needs a provider from the list.") };
        if p == Provider::Compatible {
            return Some("Costs aren't estimated for OpenAI-compatible endpoints.");
        }
        if !super::providers::id_is_valid(r.model.trim()) {
            return Some("Each rate needs a model ID (letters, digits and - _ . : / @ + only).");
        }
        if !ok(&r.input, false) || !ok(&r.output, false) || !ok(&r.cached_input, true) || !ok(&r.search_per_1k, true) {
            return Some("Rates are amounts in dollars per million tokens (up to $10,000), like 1.25.");
        }
    }
    let mut seen = std::collections::HashSet::new();
    if !rates.iter().all(|r| seen.insert((r.provider.clone(), r.model.trim().to_ascii_lowercase()))) {
        return Some("Each model can have one set of rates.");
    }
    None
}

fn user_price(p: Provider, r: &UserRate) -> Option<Price> {
    let input = parse_usd(&r.input)?;
    let output = parse_usd(&r.output)?;
    let cached = if r.cached_input.trim().is_empty() { None } else { Some(parse_usd(&r.cached_input)?) };
    let search_call = if r.search_per_1k.trim().is_empty() {
        // No rate given: the provider's documented per-search fee.
        if p == Provider::Gemini {
            0
        } else {
            10_000
        }
    } else {
        (parse_usd(&r.search_per_1k)? as u64).div_ceil(1000) as i64
    };
    Some(Price { input, cached, cache_write: None, output, search_call, search_fixed_input: 0, long: None })
}

fn model_key(model: &str) -> String {
    let m = model.trim().to_ascii_lowercase();
    m.strip_prefix("models/").map(str::to_string).unwrap_or(m)
}

/// The price of `model` on `date` (YYYYMMDD): the user's rates first, then the built-in table.
pub fn price_for(p: Provider, model: &str, rates: &[UserRate], date: u32) -> Option<(Price, PriceRef)> {
    if p == Provider::Compatible {
        return None;
    }
    let key = model_key(model);
    if let Some(r) = rates.iter().find(|r| r.provider == p.id() && model_key(&r.model) == key) {
        return user_price(p, r).map(|x| (x, PriceRef { source: "user", checked: "", page: pricing_page(p) }));
    }
    table()
        .into_iter()
        .find(|e| e.p == p && search::is_base_or_dated(&key, e.model) && (e.from == 0 || date >= e.from) && (e.until == 0 || date <= e.until))
        .map(|e| (e.price, PriceRef { source: "built-in", checked: PRICING_CHECKED, page: pricing_page(p) }))
}

fn mul(tokens: u64, rate: i64) -> u128 {
    tokens as u128 * rate.max(0) as u128
}

/// The estimated cost of what `u` reports, in micro-dollars (rounded up); None unless both the
/// input and the output were reported. `searches_seen`: searches counted in the reply, used when
/// the usage doesn't count them.
pub fn cost(p: Provider, price: &Price, u: &Usage, searches_seen: u64) -> Option<i64> {
    let (input, output) = (u.input_tokens?, u.output_tokens?);
    let cached = u.cached_input_tokens.unwrap_or(0);
    let write = u.cache_write_tokens.unwrap_or(0);
    // Prompt tokens: (uncached, cached reads, cache writes); output tokens billed.
    let (fresh, read, written, out) = match p {
        Provider::Anthropic => (input, cached, write, output),
        Provider::Gemini => {
            let total = input + u.tool_input_tokens.unwrap_or(0);
            let read = cached.min(total);
            (total - read, read, 0, output + u.reasoning_tokens.unwrap_or(0))
        }
        // OpenAI (and compatible): cached tokens and reasoning are already within the counts.
        _ => {
            let read = cached.min(input);
            (input - read, read, 0, output)
        }
    };
    let prompt = fresh + read + written;
    let (rin, rout) = match price.long {
        Some((over, i, o)) if prompt > over => (i, o),
        _ => (price.input, price.output),
    };
    let scale = |r: Option<i64>, base_rate: i64| match (r, price.long) {
        // A long-context tier scales the cache rates the same way.
        (Some(x), Some((over, i, _))) if prompt > over && price.input > 0 => (x as i128 * i as i128 / price.input as i128) as i64,
        (Some(x), _) => x,
        (None, _) => base_rate,
    };
    let calls = u.web_search_calls.unwrap_or(searches_seen);
    let mut total: u128 = mul(fresh, rin) + mul(read, scale(price.cached, rin)) + mul(written, scale(price.cache_write, rin)) + mul(out, rout);
    total += mul(calls * price.search_fixed_input, rin);
    let micro = total.div_ceil(1_000_000) + calls as u128 * price.search_call.max(0) as u128;
    i64::try_from(micro).ok()
}

/// An upper bound for one request before it is sent: every byte of the payload counted as a token
/// (a token is at least one byte of text in practice; plus framing), the full response limit (and
/// Gemini's thinking allowance), and for a search request the most searches with their results.
pub fn estimate(p: Provider, price: &Price, payload_bytes: u64, max_output: u64, web: bool) -> i64 {
    let rin = [Some(price.input), price.cached, price.cache_write, price.long.map(|l| l.1)].into_iter().flatten().max().unwrap_or(price.input);
    let rout = price.output.max(price.long.map(|l| l.2).unwrap_or(0));
    let input = payload_bytes + INPUT_OVERHEAD + if web { search::MAX_SEARCHES as u64 * (SEARCH_INPUT_ALLOWANCE + price.search_fixed_input) } else { 0 };
    let output = max_output + if p == Provider::Gemini { GEMINI_THINKING_ALLOWANCE } else { 0 };
    let calls = if web { search::MAX_SEARCHES as u128 } else { 0 };
    let micro = (mul(input, rin) + mul(output, rout)).div_ceil(1_000_000) + calls * price.search_call.max(0) as u128;
    i64::try_from(micro).unwrap_or(i64::MAX)
}

/* ---------------- the ledger ---------------- */

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Totals {
    /// Requests counted.
    pub requests: u64,
    /// Estimated cost of the requests whose cost is known.
    pub estimated: i64,
    /// Reservations kept for requests whose outcome is unclear (they may have been charged).
    pub held: i64,
    /// Requests whose cost isn't known (no prices, or usage not reported, with no reservation).
    pub unknown: u64,
}

impl Totals {
    fn add(&mut self, r: &Record) {
        self.requests += 1;
        match r.cost_kind.as_str() {
            "estimate" => self.estimated += r.cost.unwrap_or(0),
            "held" => self.held += r.cost.unwrap_or(0),
            "unknown" => self.unknown += 1,
            _ => {}
        }
    }

    /// What counts against the limit.
    pub fn spend(&self) -> i64 {
        self.estimated + self.held
    }
}

/// One request, without any of its text.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Record {
    pub id: String,
    /// Unix milliseconds when it started.
    pub at: u64,
    pub day: String,
    pub month: String,
    pub provider: String,
    pub model: String,
    pub web: bool,
    /// "complete", "incomplete", "cancelled", "error" or "interrupted" (the app stopped).
    pub status: String,
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub cached_input_tokens: Option<u64>,
    pub cache_write_tokens: Option<u64>,
    pub reasoning_tokens: Option<u64>,
    pub tool_input_tokens: Option<u64>,
    pub web_search_calls: Option<u64>,
    /// "estimate" (from the usage), "held" (the reservation, kept: the outcome is unclear),
    /// "unknown" or "none" (refused before it started: not charged).
    pub cost_kind: String,
    pub cost: Option<i64>,
    /// "built-in 2026-12-10", "user" or "" (none).
    pub pricing: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Pending {
    pub id: String,
    pub at: u64,
    pub day: String,
    pub month: String,
    pub provider: String,
    pub model: String,
    pub web: bool,
    pub micro: i64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Data {
    pub version: u32,
    pub recent: Vec<Record>,
    pub days: BTreeMap<String, Totals>,
    pub months: BTreeMap<String, Totals>,
    /// Reservations of requests in flight (persisted so a crash can't lose them).
    pub pending: Vec<Pending>,
    /// Months whose figures are known to be incomplete (the ledger was unreadable).
    pub incomplete: Vec<String>,
}

impl Data {
    fn add(&mut self, r: Record) {
        self.days.entry(r.day.clone()).or_default().add(&r);
        self.months.entry(r.month.clone()).or_default().add(&r);
        self.recent.push(r);
        if self.recent.len() > MAX_RECENT {
            let cut = self.recent.len() - MAX_RECENT;
            self.recent.drain(..cut);
        }
        while self.days.len() > KEEP_DAYS {
            let k = self.days.keys().next().cloned().unwrap_or_default();
            self.days.remove(&k);
        }
        while self.months.len() > KEEP_MONTHS {
            let k = self.months.keys().next().cloned().unwrap_or_default();
            self.months.remove(&k);
        }
    }

    fn reserved(&self, month: &str) -> i64 {
        self.pending.iter().filter(|x| x.month == month).map(|x| x.micro).sum()
    }

    /// Reservations left by an earlier run that stopped mid-request: kept in full.
    fn settle_leftovers(&mut self) -> bool {
        let left = std::mem::take(&mut self.pending);
        let any = !left.is_empty();
        for x in left {
            self.add(Record {
                id: x.id,
                at: x.at,
                day: x.day,
                month: x.month,
                provider: x.provider,
                model: x.model,
                web: x.web,
                status: "interrupted".into(),
                cost_kind: "held".into(),
                cost: Some(x.micro),
                ..Record::default()
            });
        }
        any
    }
}

/// The local date: (YYYY-MM-DD, YYYY-MM, YYYYMMDD).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Day {
    pub day: String,
    pub month: String,
    pub n: u32,
}

impl Day {
    pub fn new(y: u32, mo: u32, d: u32) -> Day {
        Day { day: format!("{y:04}-{mo:02}-{d:02}"), month: format!("{y:04}-{mo:02}"), n: y * 10_000 + mo * 100 + d }
    }
}

#[cfg(windows)]
pub fn today() -> Day {
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    Day::new(t.wYear as u32, t.wMonth as u32, t.wDay as u32)
}

#[cfg(not(windows))]
pub fn today() -> Day {
    Day::new(1970, 1, 1)
}

/// Days between two YYYYMMDD dates (approximate is fine: used only for the staleness note).
fn days_between(a: u32, b: u32) -> i64 {
    let f = |n: u32| (n / 10_000) as i64 * 365 + ((n / 100) % 100) as i64 * 30 + (n % 100) as i64;
    f(b) - f(a)
}

pub fn pricing_stale(today: u32) -> bool {
    days_between(20261210, today) > PRICING_STALE_DAYS
}

pub struct Book {
    path: Option<PathBuf>,
    loaded: bool,
    pub data: Data,
    /// The file couldn't be read (moved aside on Reset); this month is incomplete.
    pub damaged: bool,
    /// The last write failed: figures since are in memory only.
    pub write_failed: bool,
    next: u64,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// An HTTP status that definitively rejects a request before the provider does billable work: a
/// redirect (not followed) or a client error about the request itself (bad request, key refused,
/// payment required, forbidden, not found, method, too large, media type, unprocessable, rate
/// limited). 408 (timeout), other 4xx and every 5xx are ambiguous and keep the reservation.
pub fn rejected_status(s: u16) -> bool {
    (300..400).contains(&s) || matches!(s, 400 | 401 | 402 | 403 | 404 | 405 | 413 | 415 | 422 | 429)
}

impl Book {
    pub fn new(path: Option<PathBuf>) -> Book {
        Book { path, loaded: false, data: Data { version: VERSION, ..Data::default() }, damaged: false, write_failed: false, next: 0 }
    }

    fn load(&mut self, month: &str) {
        if self.loaded {
            return;
        }
        self.loaded = true;
        let Some(path) = &self.path else { return };
        match std::fs::read(path) {
            Ok(bytes) => match serde_json::from_slice::<Data>(&bytes) {
                Ok(d) if d.version <= VERSION => {
                    self.data = d;
                    if self.data.settle_leftovers() {
                        let _ = self.save();
                    }
                }
                _ => {
                    self.damaged = true;
                    if !self.data.incomplete.iter().any(|m| m == month) {
                        self.data.incomplete.push(month.to_string());
                    }
                }
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => {
                self.damaged = true;
                self.data.incomplete.push(month.to_string());
            }
        }
    }

    fn save(&mut self) -> Result<(), String> {
        if self.damaged {
            // Never overwrite a file that couldn't be read: Reset moves it aside first.
            self.write_failed = true;
            return Err("damaged".into());
        }
        let Some(path) = self.path.clone() else {
            self.write_failed = true;
            return Err("no data folder".into());
        };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let json = serde_json::to_vec(&self.data).map_err(|_| "serialise".to_string())?;
        let r = crate::fileio::save_file(&path, &json);
        self.write_failed = r.is_err();
        r
    }

    /// Starts a request: works out its price and, when the limit is on, reserves an upper-bound
    /// estimate (refusing the request when it can't be done safely).
    pub fn begin(&mut self, req: &Begin, limit: Option<i64>, rates: &[UserRate], d: &Day) -> Result<Ticket, String> {
        self.load(&d.month);
        self.next += 1;
        let id = format!("{:x}-{}", now_ms(), self.next);
        let priced = price_for(req.provider, &req.model, rates, d.n);
        let mut t = Ticket {
            id,
            at: now_ms(),
            day: d.day.clone(),
            month: d.month.clone(),
            provider: req.provider,
            model: req.model.clone(),
            web: req.web,
            price: priced.as_ref().map(|x| x.0.clone()),
            pricing: priced.as_ref().map(|x| if x.1.source == "user" { "user".to_string() } else { format!("built-in {}", x.1.checked) }).unwrap_or_default(),
            reserved: 0,
        };
        let Some(limit) = limit else { return Ok(t) };
        let why = |s: &str| format!("Not sent: {s} The monthly spending limit (an estimated notepad.md-only limit) is on, so requests whose cost can't be bounded are refused.");
        if self.damaged || self.data.incomplete.contains(&d.month) {
            return Err(why("this month's usage record is incomplete (the usage file couldn't be read). Reset usage in Settings > AI Assistant to start again."));
        }
        let Some(price) = &t.price else {
            return Err(why("the price of this model isn't known. Enter its rates in Settings > AI Assistant."));
        };
        let est = estimate(req.provider, price, req.payload_bytes, req.max_output, req.web);
        let month = self.data.months.get(&d.month).cloned().unwrap_or_default();
        let committed = month.spend() + self.data.reserved(&d.month);
        if committed.saturating_add(est) > limit {
            return Err(format!(
                "Not sent: this request could cost up to {} (estimated), and with {} already estimated or reserved this month that could pass your notepad.md spending limit of {}. Raise the limit or turn it off in Settings > AI Assistant.",
                fmt_usd(est),
                fmt_usd(committed),
                fmt_usd(limit)
            ));
        }
        self.data.pending.push(Pending { id: t.id.clone(), at: t.at, day: t.day.clone(), month: t.month.clone(), provider: req.provider.id().into(), model: t.model.clone(), web: t.web, micro: est });
        if self.save().is_err() {
            self.data.pending.retain(|x| x.id != t.id);
            return Err(why("the usage file couldn't be updated."));
        }
        t.reserved = est;
        Ok(t)
    }

    /// Ends a request: its cost from the usage reported, or the reservation kept when unclear.
    pub fn finish(&mut self, t: &Ticket, o: &Outcome) -> Cost {
        self.data.pending.retain(|x| x.id != t.id);
        let u = &o.usage;
        let complete = u.input_tokens.is_some() && u.output_tokens.is_some();
        // Released only on positive evidence that nothing billable happened. The error's code is
        // not used: it can come from the reply body, which doesn't establish billing.
        let refused = o.never_sent || (!o.reached && o.status == "error" && o.http_status.is_some_and(rejected_status));
        let computed = t.price.as_ref().and_then(|p| if complete { cost(t.provider, p, u, o.citations.seen) } else { None });
        // A finished request with its usage: the estimate. Usage reported for an unfinished one
        // may not be final, so the larger of it and the reservation is kept.
        let (kind, micro) = if refused {
            ("none", Some(0))
        } else if let (Some(c), "complete") = (computed, o.status) {
            ("estimate", Some(c))
        } else if t.reserved > 0 {
            ("held", Some(t.reserved.max(computed.unwrap_or(0))))
        } else if let Some(c) = computed {
            ("estimate", Some(c))
        } else {
            ("unknown", None)
        };
        let r = Record {
            id: t.id.clone(),
            at: t.at,
            day: t.day.clone(),
            month: t.month.clone(),
            provider: t.provider.id().into(),
            model: t.model.clone(),
            web: t.web,
            status: o.status.into(),
            input_tokens: u.input_tokens,
            output_tokens: u.output_tokens,
            cached_input_tokens: u.cached_input_tokens,
            cache_write_tokens: u.cache_write_tokens,
            reasoning_tokens: u.reasoning_tokens,
            tool_input_tokens: u.tool_input_tokens,
            web_search_calls: u.web_search_calls.or(if t.web && o.citations.seen > 0 { Some(o.citations.seen) } else { None }),
            cost_kind: kind.into(),
            cost: micro,
            pricing: t.pricing.clone(),
        };
        self.data.add(r);
        let saved = self.save().is_ok();
        Cost { kind, micro, pricing: t.pricing.clone(), saved }
    }

    pub fn summary(&mut self, d: &Day, limit: Option<i64>) -> Summary {
        self.load(&d.month);
        let today = self.data.days.get(&d.day).cloned().unwrap_or_default();
        let month = self.data.months.get(&d.month).cloned().unwrap_or_default();
        let reserved = self.data.reserved(&d.month);
        Summary {
            today,
            month: month.clone(),
            reserved,
            last: self.data.recent.last().cloned(),
            incomplete: self.damaged || self.data.incomplete.contains(&d.month),
            damaged: self.damaged,
            write_failed: self.write_failed,
            limit,
            remaining: limit.map(|l| l - month.spend() - reserved),
            pricing_checked: PRICING_CHECKED,
            pricing_stale: pricing_stale(d.n),
            day: d.day.clone(),
            month_key: d.month.clone(),
        }
    }

    /// Clears the figures (in-flight reservations are kept). An unreadable file is moved aside.
    pub fn reset(&mut self, d: &Day) -> Result<(), String> {
        self.load(&d.month);
        if self.damaged {
            if let Some(path) = &self.path {
                let aside = path.with_file_name("ai-usage.damaged.json");
                let _ = std::fs::remove_file(&aside);
                if path.exists() {
                    std::fs::rename(path, &aside).map_err(|_| "The damaged usage file couldn't be moved aside.".to_string())?;
                }
            }
            self.damaged = false;
        }
        let pending = std::mem::take(&mut self.data.pending);
        self.data = Data { version: VERSION, pending, ..Data::default() };
        self.save().map_err(|_| "The usage file couldn't be saved.".to_string())
    }
}

pub struct Begin {
    pub provider: Provider,
    pub model: String,
    pub payload_bytes: u64,
    pub max_output: u64,
    pub web: bool,
}

#[derive(Clone, Debug)]
pub struct Ticket {
    pub id: String,
    pub at: u64,
    pub day: String,
    pub month: String,
    pub provider: Provider,
    pub model: String,
    pub web: bool,
    pub price: Option<Price>,
    pub pricing: String,
    /// The reservation (0 when the limit is off).
    pub reserved: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Cost {
    /// "estimate", "held", "unknown" or "none".
    pub kind: &'static str,
    pub micro: Option<i64>,
    pub pricing: String,
    pub saved: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pub today: Totals,
    pub month: Totals,
    pub reserved: i64,
    pub last: Option<Record>,
    pub incomplete: bool,
    pub damaged: bool,
    pub write_failed: bool,
    pub limit: Option<i64>,
    pub remaining: Option<i64>,
    pub pricing_checked: &'static str,
    pub pricing_stale: bool,
    pub day: String,
    pub month_key: String,
}

/// The app's ledger (in the data folder).
pub fn global() -> &'static Mutex<Book> {
    static B: OnceLock<Mutex<Book>> = OnceLock::new();
    B.get_or_init(|| Mutex::new(Book::new(crate::instance::data_dir().map(|d| d.join("ai-usage.json")))))
}

#[cfg(test)]
mod tests {
    use super::super::chat::ChatError;
    use super::*;

    fn dir() -> PathBuf {
        static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let d = std::env::temp_dir().join(format!("nmd-usage-{}-{}-{}", std::process::id(), now_ms(), n));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn usage(i: u64, o: u64) -> Usage {
        Usage { input_tokens: Some(i), output_tokens: Some(o), ..Usage::default() }
    }

    fn outcome(status: &'static str, u: Usage, reached: bool, err: Option<&str>) -> Outcome {
        Outcome {
            status,
            finish: None,
            usage: u,
            error: err.map(|c| ChatError::new(c, "x")),
            citations: search::Citations::default(),
            reached,
            http_status: None,
            never_sent: false,
        }
    }

    /// A request that ended in an error before any 200 reply: its code, the HTTP status (if a reply
    /// came) and whether there is evidence it was never sent.
    fn failed(code: &str, http_status: Option<u16>, never_sent: bool) -> Outcome {
        Outcome { http_status, never_sent, ..outcome("error", Usage::default(), false, Some(code)) }
    }

    fn begin(p: Provider, model: &str, bytes: u64, out: u64, web: bool) -> Begin {
        Begin { provider: p, model: model.into(), payload_bytes: bytes, max_output: out, web }
    }

    #[test]
    fn money_parses_and_prints() {
        assert_eq!(parse_usd("1.25"), Some(1_250_000));
        assert_eq!(parse_usd("$20"), Some(20 * MICRO));
        assert_eq!(parse_usd(".5"), Some(500_000));
        assert_eq!(parse_usd("0.000001"), Some(1));
        for bad in ["", ".", "-1", "1.0000001", "1e3", "1,5", "abc", "1.2.3"] {
            assert_eq!(parse_usd(bad), None, "{bad}");
        }
        assert_eq!(fmt_usd(1_250_000), "$1.25");
        assert_eq!(fmt_usd(1_234), "$0.001234");
        assert_eq!(fmt_usd(0), "$0.00");
        assert_eq!(fmt_usd(12_345_678), "$12.35");
    }

    #[test]
    fn prices_resolve_by_model_and_date() {
        let (p, r) = price_for(Provider::Anthropic, "claude-haiku-4-5-20251001", &[], 20261210).unwrap();
        assert_eq!((p.input, p.output, r.source), (1_000_000, 5_000_000, "built-in"));
        assert!(price_for(Provider::Compatible, "gpt-5", &[], 20261210).is_none());
        assert!(price_for(Provider::OpenAi, "gpt-unknown", &[], 20261210).is_none());
        assert_eq!(price_for(Provider::Gemini, "models/gemini-3.8-flash", &[], 20261231).unwrap().0.input, 750_000);
        assert_eq!(price_for(Provider::Gemini, "gemini-3.8-flash", &[], 20270101).unwrap().0.input, 1_500_000);
        let rates = vec![UserRate { provider: "openai".into(), model: "GPT-5".into(), input: "2".into(), output: "3".into(), ..UserRate::default() }];
        let (p, r) = price_for(Provider::OpenAi, "gpt-5", &rates, 20261210).unwrap();
        assert_eq!((p.input, p.output, p.search_call, r.source), (2 * MICRO, 3 * MICRO, 10_000, "user"));
        assert!(rate_errors(&rates).is_none());
        let bad = vec![UserRate { provider: "compatible".into(), model: "x".into(), input: "1".into(), output: "1".into(), ..UserRate::default() }];
        assert!(rate_errors(&bad).is_some());
        let bad = vec![UserRate { provider: "openai".into(), model: "x".into(), input: "-1".into(), output: "1".into(), ..UserRate::default() }];
        assert!(rate_errors(&bad).is_some());
    }

    #[test]
    fn costs_follow_each_providers_counting() {
        // OpenAI gpt-5: 1,000 in (200 cached), 500 out (reasoning inside), 2 searches.
        let p = price_for(Provider::OpenAi, "gpt-5", &[], 20261210).unwrap().0;
        let u = Usage { cached_input_tokens: Some(200), reasoning_tokens: Some(100), web_search_calls: Some(2), ..usage(1000, 500) };
        // tokens × (µ$ per million tokens) / 10^6: 800×1.25 + 200×0.125 + 500×10, plus 2 × $0.01.
        assert_eq!(cost(Provider::OpenAi, &p, &u, 0), Some(1000 + 25 + 5000 + 20_000));
        // Anthropic: cache reads and writes are apart from input.
        let p = price_for(Provider::Anthropic, "claude-sonnet-4-6", &[], 20261210).unwrap().0;
        let u = Usage { cached_input_tokens: Some(1000), cache_write_tokens: Some(1000), ..usage(1000, 1000) };
        assert_eq!(cost(Provider::Anthropic, &p, &u, 0), Some(3000 + 300 + 3750 + 15_000));
        // Searches counted in the reply when the usage doesn't count them.
        assert_eq!(cost(Provider::Anthropic, &p, &usage(0, 0), 3), Some(30_000));
        // Gemini: thinking billed as output, tool prompt as input.
        let p = price_for(Provider::Gemini, "gemini-4-neon", &[], 20261210).unwrap().0;
        let u = Usage { reasoning_tokens: Some(1000), tool_input_tokens: Some(1000), ..usage(1000, 1000) };
        assert_eq!(cost(Provider::Gemini, &p, &u, 0), Some(6000 + 30_000));
        // Long-context tier.
        let p = price_for(Provider::Anthropic, "claude-haiku-5-5", &[], 20261210).unwrap().0;
        assert_eq!(cost(Provider::Anthropic, &p, &usage(100_000, 0), 0), Some(10_000));
        assert_eq!(cost(Provider::Anthropic, &p, &usage(100_001, 0), 0), Some(50_001));
        // Unknown usage is unknown, never zero.
        assert_eq!(cost(Provider::OpenAi, &p, &Usage { input_tokens: Some(5), ..Usage::default() }, 0), None);
        // Rounded up.
        let p = price_for(Provider::OpenAi, "gpt-5-nano", &[], 20261210).unwrap().0;
        assert_eq!(cost(Provider::OpenAi, &p, &usage(1, 0), 0), Some(1));
    }

    #[test]
    fn estimate_is_an_upper_bound() {
        let p = price_for(Provider::Anthropic, "claude-sonnet-4-6", &[], 20261210).unwrap().0;
        let e = estimate(Provider::Anthropic, &p, 9000, 4096, false);
        // Input charged at the highest input-side rate (cache writes, 1.25×).
        assert_eq!(e, (10_000 * 3_750_000 + 4096 * 15_000_000) / 1_000_000);
        let w = estimate(Provider::Anthropic, &p, 9000, 4096, true);
        assert_eq!(w - e, 3 * 30_000 * 3_750_000 / 1_000_000 + 30_000);
        let g = price_for(Provider::Gemini, "gemini-4-neon", &[], 20261210).unwrap().0;
        assert!(estimate(Provider::Gemini, &g, 0, 0, false) >= (GEMINI_THINKING_ALLOWANCE as i64) * 15);
    }

    #[test]
    fn limit_reserves_blocks_and_reconciles() {
        let d = dir();
        let path = d.join("ai-usage.json");
        let mut b = Book::new(Some(path.clone()));
        let day = Day::new(2026, 12, 10);
        let req = begin(Provider::OpenAi, "gpt-5-nano", 4000, 4096, false);
        // Unknown prices are refused when the limit is on; allowed (cost unknown) when off.
        let unk = begin(Provider::OpenAi, "gpt-mystery", 10, 10, false);
        assert!(b.begin(&unk, Some(MICRO), &[], &day).unwrap_err().contains("isn't known"));
        let t = b.begin(&unk, None, &[], &day).unwrap();
        let c = b.finish(&t, &outcome("complete", usage(10, 10), true, None));
        assert_eq!((c.kind, c.micro), ("unknown", None));
        // Two concurrent requests: the second can't overshoot.
        let est = estimate(Provider::OpenAi, &price_for(Provider::OpenAi, "gpt-5-nano", &[], day.n).unwrap().0, 4000, 4096, false);
        let limit = est * 3 / 2;
        let t1 = b.begin(&req, Some(limit), &[], &day).unwrap();
        assert_eq!(t1.reserved, est);
        assert!(b.begin(&req, Some(limit), &[], &day).unwrap_err().contains("spending limit"));
        // The reservation is on disk before the request is sent.
        let on_disk: Data = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(on_disk.pending.len(), 1);
        // Finished with usage: the estimate replaces the reservation, freeing room.
        let c = b.finish(&t1, &outcome("complete", usage(100, 100), true, None));
        assert_eq!(c.kind, "estimate");
        let t2 = b.begin(&req, Some(limit), &[], &day).unwrap();
        // Cancelled after the provider accepted it: the reservation is kept (it may be charged).
        let c = b.finish(&t2, &outcome("cancelled", Usage::default(), true, None));
        assert_eq!((c.kind, c.micro), ("held", Some(est)));
        // Refused before it started: not charged.
        let t3 = b.begin(&req, Some(limit * 10), &[], &day).unwrap();
        let c = b.finish(&t3, &failed("auth", Some(401), false));
        assert_eq!((c.kind, c.micro), ("none", Some(0)));
        // A timeout before any reply is unclear: kept.
        let t4 = b.begin(&req, Some(limit * 10), &[], &day).unwrap();
        let c = b.finish(&t4, &failed("timeout", None, false));
        assert_eq!(c.kind, "held");
        let s = b.summary(&day, Some(limit * 10));
        assert_eq!((s.month.requests, s.month.unknown, s.month.held), (5, 1, 2 * est));
        // A new month starts from nothing; the old one is kept.
        let jan = Day::new(2027, 1, 1);
        let s = b.summary(&jan, Some(limit));
        assert_eq!((s.month.requests, s.remaining), (0, Some(limit)));
    }

    #[test]
    fn ambiguous_failures_keep_the_reservation_across_restart() {
        let d = dir();
        let path = d.join("ai-usage.json");
        let day = Day::new(2026, 12, 10);
        let req = begin(Provider::OpenAi, "gpt-5-nano", 4000, 4096, false);
        let (price, _) = price_for(Provider::OpenAi, "gpt-5-nano", &[], day.n).unwrap();
        let est = estimate(Provider::OpenAi, &price, 4000, 4096, false);
        let limit = est * 10;
        {
            let mut b = Book::new(Some(path.clone()));
            // HTTP 5xx: the provider may have done billable work. Kept in full, whatever the body says
            // (a body naming a rate limit doesn't establish that nothing was charged).
            for o in [
                failed("unavailable", Some(500), false),
                failed("rate_limited", Some(503), false),
                failed("http", Some(418), false),
                failed("timeout", Some(408), false),
                // The connection broke after it was made: no evidence it wasn't sent.
                failed("connection", None, false),
            ] {
                let t = b.begin(&req, Some(limit), &[], &day).unwrap();
                let c = b.finish(&t, &o);
                assert_eq!((c.kind, c.micro), ("held", Some(est)), "{:?}", o.http_status);
            }
            // Control: positive evidence it never connected (name lookup or connection refused).
            let t = b.begin(&req, Some(limit), &[], &day).unwrap();
            let c = b.finish(&t, &failed("connection", None, true));
            assert_eq!((c.kind, c.micro), ("none", Some(0)));
            // Definitive rejections before work: released.
            for (code, s) in [("auth", 401), ("rate_limited", 429), ("bad_request", 400), ("redirect", 307), ("model_unavailable", 404)] {
                let t = b.begin(&req, Some(limit), &[], &day).unwrap();
                let c = b.finish(&t, &failed(code, Some(s), false));
                assert_eq!((c.kind, c.micro), ("none", Some(0)), "{s}");
            }
            // A successful request still reconciles to the usage it reported.
            let t = b.begin(&req, Some(limit), &[], &day).unwrap();
            let u = usage(1234, 567);
            let c = b.finish(&t, &outcome("complete", u.clone(), true, None));
            assert_eq!((c.kind, c.micro), ("estimate", cost(Provider::OpenAi, &price, &u, 0)));
            assert!(c.micro.unwrap() < est);
            // The app stops here.
        }
        // After a restart: the five ambiguous failures still count in full toward the limit.
        let mut b = Book::new(Some(path.clone()));
        let spent = cost(Provider::OpenAi, &price, &usage(1234, 567), 0).unwrap();
        let s = b.summary(&day, Some(limit));
        assert_eq!((s.month.requests, s.month.held, s.reserved), (12, 5 * est, 0));
        assert_eq!(s.remaining, Some(limit - 5 * est - spent));
        let held: Vec<_> = b.data.recent.iter().filter(|r| r.cost_kind == "held").map(|r| (r.status.as_str(), r.cost)).collect();
        assert_eq!(held, vec![("error", Some(est)); 5]);
        // A limit that would fit one more request only if the held amounts were released refuses it.
        let tight = 5 * est + spent + est - 1;
        assert!(b.begin(&req, Some(tight), &[], &day).unwrap_err().contains("spending limit"));
        assert!(b.begin(&req, Some(tight + 1), &[], &day).is_ok());
    }

    #[test]
    fn crash_leftovers_and_damage_fail_safe() {
        let d = dir();
        let path = d.join("ai-usage.json");
        let day = Day::new(2026, 12, 10);
        let req = begin(Provider::OpenAi, "gpt-5-nano", 10, 10, true);
        {
            let mut b = Book::new(Some(path.clone()));
            let t = b.begin(&req, Some(MICRO), &[], &day).unwrap();
            assert!(t.reserved > 0);
            // The app stops here.
        }
        let mut b = Book::new(Some(path.clone()));
        let s = b.summary(&day, Some(MICRO));
        assert_eq!((s.month.requests, s.reserved), (1, 0));
        assert!(s.month.held > 0, "a crashed request counts in full");
        assert_eq!(b.data.recent.last().unwrap().status, "interrupted");
        // A damaged file: never overwritten, and the limit refuses until Reset.
        std::fs::write(&path, b"{not json").unwrap();
        let mut b = Book::new(Some(path.clone()));
        assert!(b.begin(&req, Some(MICRO), &[], &day).unwrap_err().contains("incomplete"));
        let t = b.begin(&req, None, &[], &day).unwrap();
        let c = b.finish(&t, &outcome("complete", usage(1, 1), true, None));
        assert!(!c.saved);
        assert_eq!(std::fs::read(&path).unwrap(), b"{not json");
        assert!(b.summary(&day, None).incomplete);
        b.reset(&day).unwrap();
        assert!(d.join("ai-usage.damaged.json").exists());
        assert!(b.begin(&req, Some(MICRO), &[], &day).is_ok());
        // An unwritable ledger refuses a limited request (the reservation couldn't be kept).
        let mut b = Book::new(None);
        assert!(b.begin(&req, Some(MICRO), &[], &day).unwrap_err().contains("couldn't be updated"));
    }

    #[test]
    fn records_hold_no_text() {
        let d = dir();
        let path = d.join("ai-usage.json");
        let mut b = Book::new(Some(path.clone()));
        let day = Day::new(2026, 12, 10);
        let t = b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", 10, 10, false), None, &[], &day).unwrap();
        b.finish(&t, &outcome("complete", usage(1, 1), true, None));
        let s = std::fs::read_to_string(&path).unwrap();
        assert!(s.contains("claude-haiku-4-5") && !s.contains("text"));
        for _ in 0..(MAX_RECENT + 5) {
            let t = b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", 10, 10, false), None, &[], &day).unwrap();
            b.finish(&t, &outcome("complete", usage(1, 1), true, None));
        }
        assert_eq!(b.data.recent.len(), MAX_RECENT);
        assert_eq!(b.data.months["2026-12"].requests, MAX_RECENT as u64 + 6);
    }
}
