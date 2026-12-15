//! Usage, estimated cost, and the estimated available API balance (v2.3.0 Stage B, REF-11–16).
//!
//! - What is counted: notepad.md's own chat requests on this computer, nothing else. Providers give
//!   no supported way to read an account's balance or spend with an ordinary API key (their usage
//!   and cost APIs need administrator keys), so no billing API is called; Settings links to the
//!   provider's billing page instead.
//! - Costs are estimates: the tokens the provider reported, times the rates in force — the user's
//!   own rates for the model when entered, else the built-in table (`PRICING_CHECKED`, with each
//!   provider's pricing page). OpenAI-compatible endpoints have no known prices: their usage is
//!   shown, their cost is "not available". A cost that isn't known is never shown or counted as
//!   zero, and never stops a request.
//! - Money is kept in whole micro-dollars (i64), rounded up per request; figures are rounded only
//!   for display (the remaining balance down to whole cents, clamped at $0.00).
//! - Outcomes (`Record::cost_kind`): confirmed zero ("none": never sent, or a rejection the
//!   provider documents as unbilled), a known estimate, a partial amount (a request that stopped,
//!   failed or was cut off after reporting usage: counted, possibly short), an unknown cost (usage
//!   reported, no price) and missing usage. Zero needs affirmative evidence.
//! - Balances (`Data::balances`): the owner enters the available API balance per billing identity
//!   (one per native provider; an OpenAI-compatible profile per normalised endpoint; see
//!   `identity`). Each request captures its identity and the balance generation when it is
//!   submitted, and is recorded in flight (`Data::pending`, the idempotency boundary) before it is
//!   sent. When it ends, under the one `global()` lock, the pending entry is removed once and a
//!   same-generation estimate is added to the spend (checked arithmetic); unknown or missing costs
//!   and partial amounts mark the estimate uncertain. Entering a new amount starts a new
//!   generation: spend and uncertainty start again, and a request from the earlier generation that
//!   finishes later is kept in history only, flagging the estimate as possibly incomplete. Leftover
//!   pending entries after a crash are settled once at the next start as interrupted (missing
//!   usage), never replayed. A key replaced or removed sets that identity's balance back to not
//!   configured; the history stays. No key or key-derived value is stored.
//! - A balance never refuses a request: not configured, unknown or exhausted, the request is sent.
//!   Exhaustion is a non-modal warning only.
//! - The ledger (`ai-usage.json` in the data folder) holds no text: time, provider, model, token
//!   counts, the estimate and how it was made, the outcome, and the balances. Recent records are
//!   capped and daily and monthly totals kept for a while, as history only: nothing is reset or
//!   admitted by date, and balances are never worked out from the history. It is not part of the
//!   portable settings export (`ai-config.json` isn't either).
//! - Version 2 replaces version 1 (the retired monthly spending limit). Migration keeps old records
//!   and totals as history ("held" amounts there are historical reservation estimates, never
//!   expenditure), creates no balance, settles version 1 leftovers as interrupted, and keeps the
//!   version 1 file beside it as `ai-usage.v1.json`. An older build reads a version 2 file as
//!   unreadable and doesn't overwrite it; its Reset figures moves it aside.
//! - Billing rules vs rates: the user's own rates replace the rates only. The provider's billing
//!   rules for the model — OpenAI's fixed 8,000 input tokens per web search on gpt-4o-mini and
//!   gpt-4.1-mini, Anthropic's cache-write multiplier, OpenAI's cache writes (GPT-5.6 and later),
//!   a long-context threshold — still apply. A long-context tier the user's rates don't price
//!   makes a cost above it unknown. An OpenAI model not in the table has no known rules (OpenAI
//!   sets them model by model): its cost is unknown.
//! - A request belongs to the day and month (local time) in which it started (history only).
//! - v2.4.0 shared accounting (opt-in, see `shared`): a billing identity linked to a shared account
//!   under its current credential tag captures the account, folder and a random event ID at
//!   submission (`Pending::share_*`). The settlement's shared spend event (or an unknown-usage
//!   marker) is queued in `Data::shared_outbox` in the same save as the local record, so the
//!   ledger and the outbox can't disagree. Publishing happens later, outside this lock.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

use super::chat::{Outcome, Usage};
use super::endpoint::Provider;
use super::search;
use super::shared;

pub const PRICING_CHECKED: &str = "2026-12-10";
/// OpenAI's long-context threshold (input tokens) for the models that have a long-context tier.
const OPENAI_LONG_OVER: u64 = 272_000;
/// Days after which the built-in prices are flagged as possibly out of date.
pub const PRICING_STALE_DAYS: i64 = 60;
const VERSION: u32 = 2;
const MAX_RECENT: usize = 200;
const KEEP_DAYS: usize = 62;
const KEEP_MONTHS: usize = 24;
/// Most user rates kept.
pub const MAX_RATES: usize = 50;
/// The highest balance accepted (USD).
pub const MAX_BALANCE_MICRO: i64 = 1_000_000 * MICRO;
/// The most spend a balance keeps (beyond it a cost is counted as unknown, never wrapped).
const MAX_SPENT_MICRO: i64 = 1_000_000_000 * MICRO;
/// Compatible endpoints with a balance kept.
const MAX_ENDPOINT_BALANCES: usize = 16;
pub const BALANCE_RANGE: &str = "Enter an amount in US dollars from $0 to $1,000,000, with at most two decimal places, or leave it empty.";
pub const MICRO: i64 = 1_000_000;

/// Input tokens OpenAI bills per web search call on gpt-4o-mini and gpt-4.1-mini ("search content
/// tokens are billed as a fixed block of 8,000 input tokens per call").
pub const OPENAI_FIXED_SEARCH_TOKENS: u64 = 8_000;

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
    /// Cache writes (Anthropic; OpenAI's GPT-5.6 and later, 30-minute writes); None = no write charge.
    pub cache_write: Option<i64>,
    pub output: i64,
    /// Per web search call (micro-dollars).
    pub search_call: i64,
    /// Input tokens billed per search call on top of the usage reported (OpenAI's mini models).
    pub search_fixed_input: u64,
    /// Above this many prompt tokens, the long-context rates (input, output) apply.
    pub long: Option<(u64, i64, i64)>,
    /// Above this many prompt tokens a long-context tier applies whose rates aren't known (the
    /// user's own rates don't include them): the cost there is unknown.
    pub long_unpriced: Option<u64>,
    /// The provider's billing rules for this model aren't known (an OpenAI model outside the
    /// built-in table, priced with the user's base rates only): whether it charges cache writes and
    /// at what rate, and whether it has a long-context tier and from what prompt size. No upper
    /// bound can be given and a computed cost could understate the bill, so its cost is unknown.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub rules_unknown: bool,
}

/// Where a price came from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PriceRef {
    /// "built-in" or "user".
    pub source: &'static str,
    /// The date the built-in entry was checked, or "" for the user's own rates.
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
    /// The date this entry was checked against the provider's pricing page.
    checked: &'static str,
    price: Price,
}

const fn price(input: i64, cached: i64, output: i64) -> Price {
    Price { input: m(input), cached: Some(m(cached)), cache_write: None, output: m(output), search_call: 0, search_fixed_input: 0, long: None, long_unpriced: None, rules_unknown: false }
}

/// The provider's fixed per-search input block for a model (0 when it has none).
pub fn fixed_search_tokens(p: Provider, model: &str) -> u64 {
    let key = model_key(model);
    if p == Provider::OpenAi && ["gpt-4.1-mini", "gpt-4o-mini"].iter().any(|b| search::is_base_or_dated(&key, b)) {
        OPENAI_FIXED_SEARCH_TOKENS
    } else {
        0
    }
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
        checked: PRICING_CHECKED,
        price: Price { search_call: 10_000, search_fixed_input: fixed, ..price(i, c, o) },
    };
    // Anthropic: cache reads 0.1× input (0.05× on Opus 5.5 and Sonnet 5.5), 5-minute cache writes
    // 1.25× input; $10 per 1,000 searches.
    let an = |model: &'static str, i: i64, o: i64, read_div: i64| Entry {
        p: Anthropic,
        model,
        from: 0,
        until: 0,
        checked: PRICING_CHECKED,
        price: Price { input: m(i), cached: Some(m(i) / read_div), cache_write: Some(m(i) * 5 / 4), output: m(o), search_call: 10_000, search_fixed_input: 0, long: None, long_unpriced: None, rules_unknown: false },
    };
    let ge = |model: &'static str, from: u32, until: u32, i: i64, o: i64| Entry {
        p: Gemini,
        model,
        from,
        until,
        checked: PRICING_CHECKED,
        price: Price { input: m(i), cached: None, cache_write: None, output: m(o), search_call: 0, search_fixed_input: 0, long: None, long_unpriced: None, rules_unknown: false },
    };
    let mut t = vec![
        oa("gpt-5", 1250, 125, 10_000, 0),
        oa("gpt-5-mini", 250, 25, 2000, 0),
        oa("gpt-5-nano", 50, 5, 400, 0),
        oa("gpt-4.1", 2000, 500, 8000, 0),
        oa("gpt-4.1-mini", 400, 100, 1600, OPENAI_FIXED_SEARCH_TOKENS),
        oa("gpt-4o-mini", 150, 75, 600, OPENAI_FIXED_SEARCH_TOKENS),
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
    // gpt-6-luna: added 2026-12-11 from OpenAI's pricing page (Standard: $0.10 in, $0.01 cached,
    // $0.125 30-minute cache write, $0.50 out; above 272K input tokens $0.20 / $0.02 / $0.25 / $0.75).
    t.push(oa("gpt-6-luna", 100, 10, 500, 0));
    // Corrective (2026-12-11, OpenAI's pricing page and prompt caching guide): GPT-5.6 and later
    // cache prompts by default and charge 30-minute cache writes at 1.25× the uncached input rate
    // (the page's "30m write" column); above 272K input tokens input, cached input and writes
    // double and output is 1.5×. gpt-5.5 has the same long-context tier and no write charge. The
    // 12-hour write (2.5×) is charged only when a request asks for it; notepad.md never does.
    for e in t.iter_mut().filter(|e| e.p == OpenAi) {
        let writes = ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6-luna"].contains(&e.model);
        if writes || e.model == "gpt-5.5" {
            let pr = &mut e.price;
            pr.long = Some((OPENAI_LONG_OVER, pr.input * 2, pr.output * 3 / 2));
            if writes {
                pr.cache_write = Some(pr.input * 5 / 4);
            }
            e.checked = "2026-12-11";
        }
    }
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

/// The balance as typed: empty = not configured; else dollars with at most two decimal places
/// ("16.15", "$1,000"), from $0 to `MAX_BALANCE_MICRO`.
pub fn parse_balance(s: &str) -> Result<Option<i64>, &'static str> {
    if s.trim().is_empty() {
        return Ok(None);
    }
    let t: String = s.trim().trim_start_matches('$').chars().filter(|c| *c != ',').collect();
    if t.split_once('.').is_some_and(|(_, f)| f.len() > 2) {
        return Err(BALANCE_RANGE);
    }
    match parse_usd(t.trim()) {
        Some(v) if v <= MAX_BALANCE_MICRO => Ok(Some(v)),
        _ => Err(BALANCE_RANGE),
    }
}

/// Micro-dollars as dollars: "$0.0123" (cents when large, more digits when small).
#[cfg(test)] // v2.3.0 Stage B: only the refusal messages used it outside the tests.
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

/// The user's rates for a model, with the provider's billing rules for it kept: the fixed search
/// block, Anthropic's cache-write multiplier (1.25× the input rate) and, from the built-in entry, a
/// long-context threshold (whose rates the user's entry doesn't give, so cost above it is unknown).
fn user_price(p: Provider, model: &str, r: &UserRate, builtin: Option<&Price>) -> Option<Price> {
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
    // OpenAI publishes its cache-write charge and long-context tier per model (pricing page, "30m
    // write" column and the "above 272K" rows), not as a rule for every model. The built-in entry
    // carries them for the models it lists (the multiplier is applied to the user's input rate, as
    // the published write rate is 1.25× the published input rate for each of them). For a model not
    // in the table the rates entered don't establish either rule, so none is assumed: the model's
    // rules are marked unknown, which refuses it while the limit is on and leaves its cost unknown
    // (Stage 2 corrective; the Stage 1 build assumed 1.25× writes and a 272K threshold).
    let rules_unknown = p == Provider::OpenAi && builtin.is_none();
    let writes = match p {
        Provider::Anthropic => true,
        Provider::OpenAi => builtin.is_some_and(|b| b.cache_write.is_some()),
        _ => false,
    };
    let cache_write = if writes { Some(input.saturating_mul(5) / 4) } else { None };
    let long_unpriced = builtin.and_then(|b| b.long.map(|l| l.0).or(b.long_unpriced));
    Some(Price { input, cached, cache_write, output, search_call, search_fixed_input: fixed_search_tokens(p, model), long: None, long_unpriced, rules_unknown })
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
    let builtin = table()
        .into_iter()
        .find(|e| e.p == p && search::is_base_or_dated(&key, e.model) && (e.from == 0 || date >= e.from) && (e.until == 0 || date <= e.until))
        .map(|e| (e.price, e.checked));
    if let Some(r) = rates.iter().find(|r| r.provider == p.id() && model_key(&r.model) == key) {
        return user_price(p, &key, r, builtin.as_ref().map(|b| &b.0)).map(|x| (x, PriceRef { source: "user", checked: "", page: pricing_page(p) }));
    }
    builtin.map(|(x, checked)| (x, PriceRef { source: "built-in", checked, page: pricing_page(p) }))
}

fn mul(tokens: u64, rate: i64) -> u128 {
    tokens as u128 * rate.max(0) as u128
}

/// The estimated cost of what `u` reports, in micro-dollars (rounded up); None unless both the
/// input and the output were reported, or when the prompt passes a long-context threshold whose
/// rates aren't known. `searches_seen`: searches counted in the reply, used when the usage doesn't
/// count them. Each component is counted once: the search fee per call (from the usage, else from
/// the reply, never both); OpenAI's fixed search block per call on top of the reported input (OpenAI
/// doesn't say whether the block is inside `input_tokens`, so it is added: an overstatement of at
/// most 8,000 tokens per search, never an understatement); Gemini's tool-use prompt and thinking,
/// which its usage reports apart from the prompt and the response.
pub fn cost(p: Provider, price: &Price, u: &Usage, searches_seen: u64) -> Option<i64> {
    if price.rules_unknown {
        return None;
    }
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
        // OpenAI with a cache-write rate (GPT-5.6 and later, and user rates). The pricing page: cache
        // writes are "not an additive fee": each input token is billed at the uncached, cached or
        // cache-write rate. So reads and writes are parts of `input_tokens`; a write count above
        // what is left is kept whole (never priced lower). OpenAI reports writes
        // (`input_tokens_details.cache_write_tokens`) "when available": when they aren't
        // reported, all the uncached input is priced as written.
        Provider::OpenAi if price.cache_write.is_some() => {
            let read = cached.min(input);
            match u.cache_write_tokens {
                Some(w) => ((input - read).saturating_sub(w), read, w, output),
                None => (0, read, input - read, output),
            }
        }
        // OpenAI without cache writes (and compatible): cached tokens and reasoning are within the counts.
        _ => {
            let read = cached.min(input);
            (input - read, read, 0, output)
        }
    };
    // The long-context threshold is on the input tokens sent (OpenAI: `input_tokens`, which
    // doesn't depend on how the writes are counted above).
    let prompt = if p == Provider::OpenAi { input } else { fresh + read + written };
    if price.long_unpriced.is_some_and(|over| prompt > over) {
        return None;
    }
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

/* ---------------- the ledger ---------------- */

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Totals {
    /// Requests counted.
    pub requests: u64,
    /// Estimated cost of the requests whose cost is known, in full or in part.
    pub estimated: i64,
    /// Version 1 only: reservations kept under the retired spending limit. Historical reservation
    /// estimates, never actual expenditure; nothing new is added here.
    pub held: i64,
    /// Requests that may have been billed whose cost isn't known (no prices, or usage not reported).
    pub unknown: u64,
    /// Requests whose usage was counted in part only (stopped, cut off or failed after a reply began).
    pub partial: u64,
}

impl Totals {
    fn add(&mut self, r: &Record) {
        self.requests += 1;
        match r.cost_kind.as_str() {
            "estimate" => self.estimated = self.estimated.saturating_add(r.cost.unwrap_or(0)),
            "partial" => {
                self.estimated = self.estimated.saturating_add(r.cost.unwrap_or(0));
                self.partial += 1;
            }
            "held" => self.held = self.held.saturating_add(r.cost.unwrap_or(0)),
            "unknown" | "missing" => self.unknown += 1,
            _ => {}
        }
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
    /// "none" (confirmed zero: never sent, or a documented unbilled rejection), "estimate" (complete
    /// usage, priced), "partial" (the usage of a request that didn't finish: counted, possibly
    /// short of the bill), "unknown" (usage reported, no price), "missing" (usage not reported).
    /// Version 1 records may also say "held" (a retired reservation, never actual expenditure).
    pub cost_kind: String,
    pub cost: Option<i64>,
    /// "built-in 2026-12-10", "user" or "" (none).
    pub pricing: String,
    /// What happened to the balance: "debited", "earlier balance" (it started before the balance
    /// was replaced: kept here only), "" (no balance configured, or nothing to count).
    pub balance: String,
}

/// A request in flight: the idempotency boundary. Written before the request is sent; removed
/// exactly once, when it is settled. One left by a crash is settled once, at the next start, as
/// interrupted with an unknown cost (never replayed).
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
    /// The billing identity and the balance generation when the request was submitted.
    pub identity: String,
    pub generation: u64,
    /// v2.3.0 Stage C: the credential tag in force at submission (see `Balance::cred`).
    pub cred: String,
    /// v2.4.0: the shared account, folder and event ID captured at submission (empty: local only).
    pub share_account: String,
    pub share_folder: String,
    pub share_id: String,
}

/// The available API balance of one billing identity, as the owner last entered it, and the
/// estimated spend since. An estimate of usage within notepad.md, not the provider's balance.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Balance {
    /// Micro-dollars entered; None = not configured.
    pub baseline: Option<i64>,
    /// Raised on every replacement or removal: a request settles against the balance only when its
    /// generation is still current.
    pub generation: u64,
    /// Known estimated spend since the baseline (estimates and partial amounts).
    pub spent: i64,
    /// Requests since the baseline that may have been billed at an unknown cost.
    pub unknown: u64,
    /// Requests since the baseline counted in part only.
    pub partial: u64,
    /// A request from before the latest replacement finished afterwards and may have been
    /// billed: the figure may be incomplete until the owner enters the balance again.
    pub stale: bool,
    /// Unix milliseconds of the last change by the owner.
    pub set_at: u64,
    /// v2.3.0 Stage C: the profile's credential tag when the balance was entered. The tag is a
    /// random value kept inside the encrypted key record and replaced, in the same atomic write,
    /// whenever the key is saved or removed; it is never derived from the key. A balance is used
    /// only while its tag is still the profile's current one, so a key change can't bring back an
    /// earlier account's balance even if this file wasn't written. "" = entered before Stage C.
    pub cred: String,
}

impl Balance {
    fn valid(&self) -> bool {
        self.baseline.is_none_or(|b| (0..=MAX_BALANCE_MICRO).contains(&b)) && (0..=MAX_SPENT_MICRO).contains(&self.spent)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Data {
    pub version: u32,
    pub recent: Vec<Record>,
    /// Usage history by day and month (diagnostics only: nothing is reset or admitted by date).
    pub days: BTreeMap<String, Totals>,
    pub months: BTreeMap<String, Totals>,
    /// Requests in flight (persisted so a crash can't lose them).
    pub pending: Vec<Pending>,
    /// Months whose figures are known to be incomplete (the ledger was unreadable).
    pub incomplete: Vec<String>,
    /// Balances by billing identity: "openai", "anthropic", "gemini", "compatible|<endpoint>".
    pub balances: BTreeMap<String, Balance>,
    /// The version this file was migrated from (1), kept for the record.
    pub migrated_from: Option<u32>,
    /// v2.4.0 shared accounting: links by billing identity (see `shared::Link`).
    pub shared_links: BTreeMap<String, shared::Link>,
    /// Shared events written here first and published later (the durable outbox). Each stays bound
    /// to the account and folder it was made for.
    pub shared_outbox: Vec<shared::Queued>,
    /// By shared account: settlements that couldn't be queued (the outbox was full). Their spend
    /// is missing from the shared estimate, which reads as incomplete.
    pub shared_lost: BTreeMap<String, u64>,
    /// By shared account: the value of `shared_seq` when this PC last queued a record for it or
    /// counted one as lost. Kept when the record leaves the queue, so a correction or rotation can
    /// tell that a settlement was made since its merge even after that settlement was delivered.
    pub shared_rev: BTreeMap<String, u64>,
    /// Only ever increases: the source of `shared_rev` values.
    pub shared_seq: u64,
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

    /// Requests left by an earlier run that stopped mid-request: settled once as interrupted, cost
    /// unknown, and marked uncertain on a balance they still belong to. Never replayed.
    fn settle_leftovers(&mut self) -> bool {
        let left = std::mem::take(&mut self.pending);
        let any = !left.is_empty();
        for x in left {
            if let Some(t) = shared::Target::from_pending(&x) {
                shared::queue_spend(self, &t, "missing", None, now_ms());
            }
            let mut how = String::new();
            if let Some(b) = self.balances.get_mut(&x.identity) {
                if b.baseline.is_some() && b.cred == x.cred {
                    if b.generation == x.generation {
                        b.unknown += 1;
                        how = "debited".into();
                    } else {
                        b.stale = true;
                        how = "earlier balance".into();
                    }
                }
            }
            self.add(Record {
                id: x.id,
                at: x.at,
                day: x.day,
                month: x.month,
                provider: x.provider,
                model: x.model,
                web: x.web,
                status: "interrupted".into(),
                cost_kind: "missing".into(),
                cost: None,
                balance: how,
                ..Record::default()
            });
        }
        any
    }

    /// Version 1 → 2. Old monthly figures are kept as history; no balance is created (old
    /// monthly amounts never become balances); reservations of requests a version 1 run left in
    /// flight become interrupted records with an unknown cost (the reservation isn't counted).
    /// Idempotent: a version 2 file is left as it is.
    fn migrate(&mut self) -> bool {
        if self.version >= VERSION {
            return false;
        }
        self.migrated_from = Some(self.version);
        self.version = VERSION;
        self.balances.clear();
        for p in &mut self.pending {
            p.identity.clear();
        }
        self.settle_leftovers();
        true
    }

    /// Stored values checked: a balance that is out of range is set back to not configured (the
    /// owner enters it again); the cap on endpoints kept.
    fn validate(&mut self) -> bool {
        let mut changed = false;
        self.balances.retain(|k, _| identity_ok(k));
        changed |= shared::validate(self);
        for b in self.balances.values_mut() {
            if !b.valid() {
                *b = Balance { generation: b.generation.wrapping_add(1), ..Balance::default() };
                changed = true;
            }
        }
        changed | self.cap_endpoints()
    }

    /// At most `MAX_ENDPOINT_BALANCES` compatible endpoints: unconfigured ones go first, then the
    /// oldest.
    fn cap_endpoints(&mut self) -> bool {
        let mut changed = false;
        loop {
            let mut eps: Vec<(bool, u64, String)> = self.balances.iter().filter(|(k, _)| k.starts_with("compatible|")).map(|(k, b)| (b.baseline.is_some(), b.set_at, k.clone())).collect();
            if eps.len() <= MAX_ENDPOINT_BALANCES {
                return changed;
            }
            eps.sort();
            self.balances.remove(&eps[0].2);
            changed = true;
        }
    }
}

/// Stands for "no readable credential tag": never equal to a stored one.
pub const NO_TAG: &str = "-";

/// The billing identity of a profile: one per native provider; an OpenAI-compatible profile is
/// scoped by its normalised endpoint (`Endpoint::identity`, which has no user name, password,
/// query or fragment). Never derived from a key.
pub fn identity(p: Provider, endpoint: &str) -> String {
    match p {
        Provider::Compatible => format!("compatible|{endpoint}"),
        _ => p.id().to_string(),
    }
}

fn identity_ok(k: &str) -> bool {
    matches!(k, "openai" | "anthropic" | "gemini") || k.strip_prefix("compatible|").is_some_and(|e| !e.is_empty() && e.len() <= 2048)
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
    /// The file couldn't be read (moved aside by Clear usage history); this month is incomplete.
    pub damaged: bool,
    /// The last write failed: figures since are in memory only (retried on the next write).
    pub write_failed: bool,
    next: u64,
}

pub(crate) fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// A rejection the provider documents as not billed. Only Google does: "Am I charged for failed,
/// blocked, or canceled requests?" (aistudio.google.com/docs/billing) lists an HTTP 4xx or 5xx
/// error as not billed. A Gemini profile always goes to Google's own host (no custom address), so
/// the status can't come from a gateway. 4xx only: 5xx stays possibly billable, as for every other
/// provider. OpenAI and Anthropic don't say whether failed requests are billed, and an
/// OpenAI-compatible endpoint can be a gateway that forwarded the request.
fn documented_unbilled(p: Provider, o: &Outcome) -> bool {
    p == Provider::Gemini && !o.reached && o.status == "error" && o.http_status.is_some_and(|s| (400..500).contains(&s))
}

impl Book {
    pub fn new(path: Option<PathBuf>) -> Book {
        Book { path, loaded: false, data: Data { version: VERSION, ..Data::default() }, damaged: false, write_failed: false, next: 0 }
    }

    pub(super) fn load(&mut self, month: &str) {
        if self.loaded {
            return;
        }
        self.loaded = true;
        let Some(path) = self.path.clone() else { return };
        match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice::<Data>(&bytes) {
                Ok(d) if d.version <= VERSION => {
                    self.data = d;
                    let migrating = self.data.version < VERSION;
                    if migrating {
                        // Non-destructive: the version 1 file is kept beside it, once.
                        let keep = path.with_file_name("ai-usage.v1.json");
                        if !keep.exists() {
                            let _ = std::fs::write(&keep, &bytes);
                        }
                    }
                    let changed = self.data.migrate() | self.data.settle_leftovers() | self.data.validate();
                    if changed {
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

    pub(super) fn save(&mut self) -> Result<(), String> {
        if self.damaged {
            // Never overwrite a file that couldn't be read: Clear usage history moves it aside first.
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

    /// Starts a request: works out its price and records it in flight with its billing identity
    /// and the balance generation. Never refuses: a balance, known or not, never stops a request.
    /// If the ledger can't be written the request still goes; the figures are then marked
    /// degraded and written with the next successful save.
    #[cfg(test)]
    pub fn begin(&mut self, req: &Begin, identity: &str, rates: &[UserRate], d: &Day) -> Ticket {
        self.begin_tagged(req, identity, Some(""), rates, d)
    }

    /// `cred`: the profile's credential tag now (None: it can't be read, so no balance applies).
    pub fn begin_tagged(&mut self, req: &Begin, identity: &str, cred: Option<&str>, rates: &[UserRate], d: &Day) -> Ticket {
        self.load(&d.month);
        let cred = cred.unwrap_or(NO_TAG).to_string();
        self.next += 1;
        let id = format!("{:x}-{}", now_ms(), self.next);
        let priced = price_for(req.provider, &req.model, rates, d.n);
        let generation = self.data.balances.get(identity).map(|b| b.generation).unwrap_or(0);
        // v2.4.0: a linked identity whose link is for this exact credential tag. Never refuses.
        let share = shared::target_for(&self.data, identity, &cred);
        let t = Ticket {
            id,
            at: now_ms(),
            day: d.day.clone(),
            month: d.month.clone(),
            provider: req.provider,
            model: req.model.clone(),
            web: req.web,
            price: priced.as_ref().map(|x| x.0.clone()),
            pricing: priced.as_ref().map(|x| if x.1.source == "user" { "user".to_string() } else { format!("built-in {}", x.1.checked) }).unwrap_or_default(),
            identity: identity.to_string(),
            generation,
            cred: cred.clone(),
            share: share.clone(),
        };
        self.data.pending.push(Pending {
            id: t.id.clone(),
            at: t.at,
            day: t.day.clone(),
            month: t.month.clone(),
            provider: req.provider.id().into(),
            model: t.model.clone(),
            web: t.web,
            identity: t.identity.clone(),
            generation,
            cred,
            share_account: share.as_ref().map(|s| s.account.clone()).unwrap_or_default(),
            share_folder: share.as_ref().map(|s| s.folder.clone()).unwrap_or_default(),
            share_id: share.as_ref().map(|s| s.id.clone()).unwrap_or_default(),
        });
        let _ = self.save();
        t
    }

    /// Ends a request, once: its cost from the usage reported, then the balance it belongs to.
    /// A second call for the same request changes nothing (kind "duplicate").
    pub fn finish(&mut self, t: &Ticket, o: &Outcome) -> Cost {
        let before = self.data.pending.len();
        self.data.pending.retain(|x| x.id != t.id);
        if self.data.pending.len() == before {
            return Cost { kind: "duplicate", micro: None, pricing: t.pricing.clone(), saved: !self.write_failed };
        }
        let u = &o.usage;
        let complete = u.input_tokens.is_some() && u.output_tokens.is_some();
        // Confirmed zero only on positive evidence that nothing billable happened. Neither the
        // error's code (it can come from the reply body) nor an HTTP status alone establishes it.
        let unbilled = o.never_sent || documented_unbilled(t.provider, o);
        let computed = t.price.as_ref().and_then(|p| if complete { cost(t.provider, p, u, o.citations.seen) } else { None });
        let (kind, micro) = if unbilled {
            ("none", Some(0))
        } else if let Some(c) = computed {
            (if o.status == "complete" { "estimate" } else { "partial" }, Some(c))
        } else if complete {
            ("unknown", None)
        } else {
            ("missing", None)
        };
        let mut how = String::new();
        if kind != "none" {
            if let Some(b) = self.data.balances.get_mut(&t.identity) {
                // Another key's balance (or one entered under it) is never touched.
                if b.baseline.is_some() && b.cred == t.cred {
                    if b.generation == t.generation {
                        how = "debited".into();
                        match micro.and_then(|m| b.spent.checked_add(m)).filter(|s| *s <= MAX_SPENT_MICRO) {
                            Some(s) if micro.is_some() => {
                                b.spent = s;
                                if kind == "partial" {
                                    b.partial += 1;
                                }
                            }
                            // No figure (or one that can't be added): uncertain, never an invented number.
                            _ => b.unknown += 1,
                        }
                    } else {
                        // Started before the balance was replaced: kept in history only.
                        b.stale = true;
                        how = "earlier balance".into();
                    }
                }
            }
        }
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
            balance: how,
        };
        self.data.add(r);
        // v2.4.0: the shared settlement goes into the outbox in this same save.
        if let Some(s) = &t.share {
            shared::queue_spend(&mut self.data, s, kind, micro, now_ms());
        }
        let saved = self.save().is_ok();
        Cost { kind, micro, pricing: t.pricing.clone(), saved }
    }

    /// Enters the available balance for a billing identity (None = not configured). Starts a new
    /// generation: spend and uncertainty start again from this amount; requests in flight from the
    /// earlier generation are kept in history only. Nothing changes unless it is saved.
    #[cfg(test)]
    pub fn set_balance(&mut self, identity: &str, amount: Option<i64>, d: &Day) -> Result<(), String> {
        self.set_balance_tagged(identity, "", amount, d)
    }

    /// `cred`: the credential tag the amount is entered under (the caller has checked it is the
    /// profile's current one, under the account lock).
    pub fn set_balance_tagged(&mut self, identity: &str, cred: &str, amount: Option<i64>, d: &Day) -> Result<(), String> {
        self.load(&d.month);
        if !identity_ok(identity) {
            return Err("This profile has no billing identity.".into());
        }
        if amount.is_some_and(|a| !(0..=MAX_BALANCE_MICRO).contains(&a)) {
            return Err(BALANCE_RANGE.into());
        }
        if self.damaged {
            return Err("The usage file couldn't be read. Choose Clear usage history in Settings > AI Assistant first.".into());
        }
        let before = self.data.balances.clone();
        let generation = before.get(identity).map(|b| b.generation.wrapping_add(1)).unwrap_or(1);
        self.data.balances.insert(identity.to_string(), Balance { baseline: amount, generation, set_at: now_ms(), cred: cred.to_string(), ..Balance::default() });
        self.data.cap_endpoints();
        if self.save().is_err() {
            self.data.balances = before;
            return Err("The usage file couldn't be saved, so the balance wasn't changed.".into());
        }
        Ok(())
    }

    /// A key replaced or removed: the identity's balance becomes not configured (history kept).
    /// Tidying only: the credential tag already keeps the old balance out, so an error here (the
    /// file couldn't be written) is reported but never undoes the key change.
    pub fn forget_balance(&mut self, identity: &str, d: &Day) -> Result<(), String> {
        self.load(&d.month);
        match self.data.balances.get_mut(identity) {
            Some(b) if b.baseline.is_some() => {
                *b = Balance { generation: b.generation.wrapping_add(1), set_at: now_ms(), ..Balance::default() };
                self.save()
            }
            _ => Ok(()),
        }
    }

    /// Every balance not configured (Reset of the AI settings, which removes every key). Shared
    /// links go too; queued shared events stay bound to their accounts and are still published.
    pub fn forget_all(&mut self, d: &Day) -> Result<(), String> {
        self.load(&d.month);
        let mut r = Ok(());
        if !self.data.shared_links.is_empty() {
            self.data.shared_links.clear();
            r = self.save();
        }
        let ids: Vec<String> = self.data.balances.keys().cloned().collect();
        for id in ids {
            if let Err(e) = self.forget_balance(&id, d) {
                r = Err(e);
            }
        }
        r
    }

    /// Stage C migration: when a balance entered before credential tags (it9) is still waiting to
    /// be bound, the time it was entered (None: nothing to bind).
    pub fn legacy_balance(&mut self, identity: &str, d: &Day) -> Option<u64> {
        self.load(&d.month);
        self.data.balances.get(identity).filter(|b| b.baseline.is_some() && b.cred.is_empty()).map(|b| b.set_at)
    }

    /// Binds a balance entered before credential tags to the tag its key record now carries.
    pub fn bind_legacy(&mut self, identity: &str, cred: &str, d: &Day) -> Result<(), String> {
        self.load(&d.month);
        match self.data.balances.get_mut(identity) {
            Some(b) if b.baseline.is_some() && b.cred.is_empty() => {
                b.cred = cred.to_string();
                self.save()
            }
            _ => Ok(()),
        }
    }

    pub fn summary(&mut self, d: &Day) -> Summary {
        self.load(&d.month);
        // A failed write is retried whenever the figures are looked at.
        if self.write_failed && !self.damaged {
            let _ = self.save();
        }
        let today = self.data.days.get(&d.day).cloned().unwrap_or_default();
        let month = self.data.months.get(&d.month).cloned().unwrap_or_default();
        Summary {
            today,
            month,
            in_flight: self.data.pending.len() as u64,
            last: self.data.recent.last().cloned(),
            incomplete: self.damaged || self.data.incomplete.contains(&d.month),
            damaged: self.damaged,
            write_failed: self.write_failed,
            migrated_from: self.data.migrated_from,
            pricing_checked: PRICING_CHECKED,
            pricing_stale: pricing_stale(d.n),
            day: d.day.clone(),
            month_key: d.month.clone(),
        }
    }

    /// The estimate for one billing identity (None: no identity, e.g. a compatible profile
    /// without an endpoint).
    #[cfg(test)]
    pub fn balance(&mut self, identity: Option<&str>, d: &Day) -> BalanceView {
        self.balance_tagged(identity, Some(""), d)
    }

    /// `cred`: the profile's credential tag now. A balance entered under another tag (another key,
    /// a removed key, or a key that can't be read) reads as not configured, with `reenter` set.
    pub fn balance_tagged(&mut self, identity: Option<&str>, cred: Option<&str>, d: &Day) -> BalanceView {
        self.load(&d.month);
        let b = identity.and_then(|i| self.data.balances.get(i)).cloned().unwrap_or_default();
        let in_flight = identity.map(|i| self.data.pending.iter().filter(|x| x.identity == i).count() as u64).unwrap_or(0);
        let degraded = self.damaged || self.write_failed;
        let current = cred.is_some_and(|c| c == b.cred);
        let reenter = b.baseline.is_some() && !current;
        let Some(base) = b.baseline.filter(|_| current) else {
            return BalanceView { available: identity.is_some(), text: "Not configured".into(), degraded, in_flight, reenter, ..BalanceView::default() };
        };
        let remaining = base - b.spent;
        let shown = remaining.max(0) / 10_000 * 10_000;
        let uncertain = b.unknown > 0 || b.partial > 0 || b.stale || degraded;
        BalanceView {
            available: true,
            configured: true,
            baseline: Some(base),
            spent: b.spent,
            remaining: Some(remaining),
            text: fmt_cents(shown),
            exhausted: shown == 0,
            uncertain,
            unknown: b.unknown,
            partial: b.partial,
            stale: b.stale,
            degraded,
            in_flight,
            reenter: false,
            shared: false,
        }
    }

    /// Clears the usage history (every month's figures and records). Balances, their spend and
    /// requests in flight are kept: the balance is never worked out from the history. An
    /// unreadable file is moved aside (its balances can't be read, so they start not configured).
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
        let balances = std::mem::take(&mut self.data.balances);
        let migrated_from = self.data.migrated_from;
        // v2.4.0: shared links, the outbox and lost counts are not history: kept.
        let shared_links = std::mem::take(&mut self.data.shared_links);
        let shared_outbox = std::mem::take(&mut self.data.shared_outbox);
        let shared_lost = std::mem::take(&mut self.data.shared_lost);
        let shared_rev = std::mem::take(&mut self.data.shared_rev);
        let shared_seq = self.data.shared_seq;
        self.data = Data { version: VERSION, pending, balances, migrated_from, shared_links, shared_outbox, shared_lost, shared_rev, shared_seq, ..Data::default() };
        self.save().map_err(|_| "The usage file couldn't be saved.".to_string())
    }
}

/// "$9.87": whole cents (the caller rounds).
pub fn fmt_cents(micro: i64) -> String {
    let c = micro.max(0) / 10_000;
    // Thousands separated, as in Settings ("$1,000.50").
    let d = (c / 100).to_string();
    let mut g = String::new();
    for (i, ch) in d.chars().enumerate() {
        if i > 0 && (d.len() - i) % 3 == 0 {
            g.push(',');
        }
        g.push(ch);
    }
    format!("${}.{:02}", g, c % 100)
}

pub struct Begin {
    pub provider: Provider,
    pub model: String,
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
    /// The billing identity, balance generation and credential tag captured at submission.
    pub identity: String,
    pub generation: u64,
    pub cred: String,
    /// v2.4.0: where the shared settlement goes (None: local only).
    pub share: Option<shared::Target>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Cost {
    /// "estimate", "partial", "unknown", "missing", "none" or "duplicate".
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
    pub in_flight: u64,
    pub last: Option<Record>,
    pub incomplete: bool,
    pub damaged: bool,
    pub write_failed: bool,
    pub migrated_from: Option<u32>,
    pub pricing_checked: &'static str,
    pub pricing_stale: bool,
    pub day: String,
    pub month_key: String,
}

/// What the page shows for the active profile's balance. No key or key-derived value.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BalanceView {
    /// The profile has a billing identity (a compatible profile needs its endpoint first).
    pub available: bool,
    pub configured: bool,
    pub baseline: Option<i64>,
    pub spent: i64,
    /// Baseline minus spend; negative after an overage (kept, shown as $0.00).
    pub remaining: Option<i64>,
    /// "Not configured", or the remaining estimate in whole cents rounded down, clamped at $0.00.
    pub text: String,
    pub exhausted: bool,
    /// The estimate may be incomplete (unknown, partial, an earlier-balance request, or the
    /// ledger damaged or not written).
    pub uncertain: bool,
    pub unknown: u64,
    pub partial: u64,
    pub stale: bool,
    pub degraded: bool,
    pub in_flight: u64,
    /// A balance is on file, but it was entered under a different key (or before the key could be
    /// identified): it must be entered again. Not used for anything else.
    pub reenter: bool,
    /// v2.4.0: the figure is the linked shared account's estimate (informational).
    pub shared: bool,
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

    fn begin(p: Provider, model: &str, web: bool) -> Begin {
        Begin { provider: p, model: model.into(), web }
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
    fn gpt_6_luna_has_its_own_dated_price() {
        // v2.3.0 (001): reviewed against OpenAI's pricing page on 2026-12-11, and labelled with that
        // date rather than the date the rest of the table was checked.
        let (p, r) = price_for(Provider::OpenAi, "gpt-6-luna", &[], 20261211).unwrap();
        assert_eq!((p.input, p.cached, p.output, p.long, p.search_call), (100_000, Some(10_000), 500_000, Some((272_000, 200_000, 750_000)), 10_000));
        assert_eq!((r.source, r.checked), ("built-in", "2026-12-11"));
        assert_eq!(price_for(Provider::OpenAi, "gpt-5", &[], 20261211).unwrap().1.checked, PRICING_CHECKED);
        // The user's own rates still take precedence.
        let rates = vec![UserRate { provider: "openai".into(), model: "gpt-6-luna".into(), input: "1".into(), output: "2".into(), ..UserRate::default() }];
        let (p, r) = price_for(Provider::OpenAi, "gpt-6-luna", &rates, 20261211).unwrap();
        assert_eq!((p.input, p.output, r.source, r.checked), (MICRO, 2 * MICRO, "user", ""));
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
    fn openai_cache_writes_are_priced() {
        let day = 20261211;
        let luna = price_for(Provider::OpenAi, "gpt-6-luna", &[], day).unwrap().0;
        // OpenAI's Standard rates: $0.10 in, $0.01 cached, $0.125 30m write, $0.50 out; >272K doubled (output 1.5×).
        assert_eq!((luna.input, luna.cached, luna.cache_write, luna.output, luna.long), (100_000, Some(10_000), Some(125_000), 500_000, Some((272_000, 200_000, 750_000))));
        // Writes reported: counted on top of the uncached input (never under the bill).
        let u = Usage { cached_input_tokens: Some(2000), cache_write_tokens: Some(6000), ..usage(10_000, 1000) };
        // Writes are part of the input: 2,000 uncached × 0.10 + 2,000 × 0.01 + 6,000 × 0.125 + 1,000 × 0.50 ($/M)
        assert_eq!(cost(Provider::OpenAi, &luna, &u, 0), Some((2000 * 100_000_u64 + 2000 * 10_000 + 6000 * 125_000 + 1000 * 500_000).div_ceil(1_000_000) as i64));
        // A write count above the uncached input is kept whole (never priced lower).
        let u = Usage { cached_input_tokens: Some(2000), cache_write_tokens: Some(9000), ..usage(10_000, 1000) };
        assert_eq!(cost(Provider::OpenAi, &luna, &u, 0), Some((2000 * 10_000_u64 + 9000 * 125_000 + 1000 * 500_000).div_ceil(1_000_000) as i64));
        // Writes not reported: all uncached input priced as written.
        let u = Usage { cached_input_tokens: Some(2000), ..usage(10_000, 1000) };
        assert_eq!(cost(Provider::OpenAi, &luna, &u, 0), Some((2000 * 10_000_u64 + 8000 * 125_000 + 1000 * 500_000).div_ceil(1_000_000) as i64));
        // Zero writes reported: no write charge.
        let u = Usage { cache_write_tokens: Some(0), ..usage(10_000, 1000) };
        assert_eq!(cost(Provider::OpenAi, &luna, &u, 0), Some((10_000 * 100_000_u64 + 1000 * 500_000).div_ceil(1_000_000) as i64));
        // Long context (over 272K input tokens): every input-side rate doubles, output 1.5×.
        let u = Usage { cache_write_tokens: Some(100_000), ..usage(300_000, 1000) };
        assert_eq!(cost(Provider::OpenAi, &luna, &u, 0), Some((200_000 * 200_000_u64 + 100_000 * 250_000 + 1000 * 750_000).div_ceil(1_000_000) as i64));
        // The other GPT-5.6 and later rows write too; gpt-5.5 has the long tier, no writes; older rows neither.
        for (model, write) in [("gpt-5.6-sol", 6_250_000), ("gpt-5.6-terra", 2_500_000), ("gpt-5.6-luna", 250_000), ("gpt-6.2-astra", 10_000_000), ("gpt-6.2-sol", 2_500_000)] {
            let pr = price_for(Provider::OpenAi, model, &[], day).unwrap().0;
            assert_eq!((pr.cache_write, pr.long.map(|l| (l.0, l.1, l.2))), (Some(write), Some((272_000, pr.input * 2, pr.output * 3 / 2))), "{model}");
        }
        let g55 = price_for(Provider::OpenAi, "gpt-5.5", &[], day).unwrap().0;
        assert_eq!((g55.cache_write, g55.long), (None, Some((272_000, 10_000_000, 45_000_000))));
        let old = price_for(Provider::OpenAi, "gpt-4.1-mini", &[], day).unwrap().0;
        assert_eq!((old.cache_write, old.long), (None, None));
        // User rates: the built-in entry's write rule and long-context threshold are kept.
        let rate = |m: &str| vec![UserRate { provider: "openai".into(), model: m.into(), input: "1".into(), output: "2".into(), ..UserRate::default() }];
        let ul = price_for(Provider::OpenAi, "gpt-6-luna", &rate("gpt-6-luna"), day).unwrap().0;
        assert_eq!((ul.cache_write, ul.long_unpriced, ul.rules_unknown), (Some(1_250_000), Some(272_000), false));
        let u41 = price_for(Provider::OpenAi, "gpt-4.1", &rate("gpt-4.1"), day).unwrap().0;
        assert_eq!((u41.cache_write, u41.long_unpriced, u41.rules_unknown), (None, None, false));
    }

    /// Stage 2 carryover 1: an OpenAI model outside the table, priced with the user's base rates,
    /// has no assumed cache-write multiplier or long-context threshold.
    #[test]
    fn unlisted_openai_models_have_no_assumed_rules() {
        let day = 20261211;
        let rate = |m: &str| vec![UserRate { provider: "openai".into(), model: m.into(), input: "1".into(), cached_input: "0.1".into(), output: "2".into(), ..UserRate::default() }];
        let rates = rate("gpt-zz-unlisted");
        let (new, r) = price_for(Provider::OpenAi, "gpt-zz-unlisted", &rates, day).unwrap();
        // Manual entry and the user's rates are kept (the route to the rates still works); no rule is invented.
        assert_eq!((r.source, new.input, new.cached, new.output), ("user", MICRO, Some(100_000), 2 * MICRO));
        assert_eq!((new.cache_write, new.long, new.long_unpriced, new.rules_unknown), (None, None, None, true));
        // Settlement: the cost is unknown whether writes are reported or not, short or long.
        for u in [
            Usage { cache_write_tokens: Some(0), ..usage(1000, 100) },
            Usage { cache_write_tokens: Some(500), ..usage(1000, 100) },
            usage(1000, 100),
            usage(300_000, 100),
        ] {
            assert_eq!(cost(Provider::OpenAi, &new, &u, 0), None, "{u:?}");
        }
        // Sent (never refused); with complete usage the cost is still unknown (never a figure that could understate).
        let dir = dir();
        let d = Day::new(2026, 12, 11);
        let mut b = Book::new(Some(dir.join("u.json")));
        b.set_balance("openai", Some(5 * MICRO), &d).unwrap();
        for web in [false, true] {
            let t = b.begin(&begin(Provider::OpenAi, "gpt-zz-unlisted", web), "openai", &rates, &d);
            let c = b.finish(&t, &outcome("complete", Usage { cache_write_tokens: Some(0), ..usage(1000, 100) }, true, None));
            assert_eq!((c.kind, c.micro), ("unknown", None));
        }
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.unknown, v.uncertain), ("$5.00", 0, 2, true));
        // Documented models settle on their usage, writes reported or not.
        for (model, rs) in [("gpt-6-luna", vec![]), ("gpt-6-luna", rate("gpt-6-luna")), ("gpt-4.1", rate("gpt-4.1"))] {
            for w in [None, Some(0), Some(400)] {
                let t = b.begin(&begin(Provider::OpenAi, model, false), "openai", &rs, &d);
                let c = b.finish(&t, &outcome("complete", Usage { cached_input_tokens: Some(100), cache_write_tokens: w, ..usage(1500, 100) }, true, None));
                assert_eq!(c.kind, "estimate", "{model} {w:?}");
            }
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn custom_rates_keep_the_providers_billing_rules() {
        let day = 20261210;
        // gpt-4.1-mini with the user's own rates: the fixed 8,000-token search block still applies
        // in the cost.
        let rates = vec![UserRate { provider: "openai".into(), model: "gpt-4.1-mini-2025-04-14".into(), input: "1".into(), output: "2".into(), ..UserRate::default() }];
        let (p, r) = price_for(Provider::OpenAi, "gpt-4.1-mini-2025-04-14", &rates, day).unwrap();
        assert_eq!((r.source, p.input, p.search_fixed_input, p.search_call), ("user", MICRO, OPENAI_FIXED_SEARCH_TOKENS, 10_000));
        // Complete usage, 2 searches reported by the usage and 2 seen in the reply: counted once.
        let u = Usage { web_search_calls: Some(2), ..usage(1000, 100) };
        // (1000 + 2 × 8000) × $1/M + 100 × $2/M + 2 × $0.01
        assert_eq!(cost(Provider::OpenAi, &p, &u, 2), Some(17_000 + 200 + 20_000));
        // Searches seen in the reply only (the usage doesn't count them): the same.
        assert_eq!(cost(Provider::OpenAi, &p, &usage(1000, 100), 2), Some(17_000 + 200 + 20_000));
        // Missing required usage: unknown, never zero.
        assert_eq!(cost(Provider::OpenAi, &p, &Usage { input_tokens: Some(1000), ..Usage::default() }, 2), None);
        // Other models get no block from a user rate.
        let rates5 = vec![UserRate { provider: "openai".into(), model: "gpt-5".into(), input: "1".into(), output: "2".into(), ..UserRate::default() }];
        assert_eq!(price_for(Provider::OpenAi, "gpt-5", &rates5, day).unwrap().0.search_fixed_input, 0);
        // Anthropic: cache writes stay 1.25× the user's input rate; reads default to the input rate.
        let ra = vec![UserRate { provider: "anthropic".into(), model: "claude-sonnet-4-6".into(), input: "4".into(), output: "8".into(), ..UserRate::default() }];
        let pa = price_for(Provider::Anthropic, "claude-sonnet-4-6", &ra, day).unwrap().0;
        assert_eq!((pa.cache_write, pa.cached), (Some(5 * MICRO), None));
        let u = Usage { cached_input_tokens: Some(1000), cache_write_tokens: Some(1000), ..usage(1000, 1000) };
        assert_eq!(cost(Provider::Anthropic, &pa, &u, 0), Some(4000 + 4000 + 5000 + 8000));
        // A long-context tier the user's rates don't price: cost above it is unknown.
        let rh = vec![UserRate { provider: "anthropic".into(), model: "claude-haiku-5-5".into(), input: "1".into(), output: "2".into(), ..UserRate::default() }];
        let ph = price_for(Provider::Anthropic, "claude-haiku-5-5", &rh, day).unwrap().0;
        assert_eq!((ph.long, ph.long_unpriced), (None, Some(100_000)));
        assert_eq!(cost(Provider::Anthropic, &ph, &usage(100_000, 0), 0), Some(100_000));
        assert_eq!(cost(Provider::Anthropic, &ph, &usage(100_001, 0), 0), None);
        // The same rules on the built-in prices (the table and the rule agree).
        for m in ["gpt-4.1-mini", "gpt-4o-mini", "gpt-4o-mini-2024-07-18"] {
            assert_eq!(price_for(Provider::OpenAi, m, &[], day).unwrap().0.search_fixed_input, OPENAI_FIXED_SEARCH_TOKENS, "{m}");
            assert_eq!(fixed_search_tokens(Provider::OpenAi, m), OPENAI_FIXED_SEARCH_TOKENS);
        }
        assert_eq!(fixed_search_tokens(Provider::OpenAi, "gpt-4.1"), 0);
        assert_eq!(fixed_search_tokens(Provider::Compatible, "gpt-4o-mini"), 0);
    }

    /* ---- v2.3.0 Stage B: the balance ledger (package 21.2) ---- */

    /// gpt-4.1 at the user's $1 per million input tokens: `n` input tokens cost exactly `n` micro-dollars.
    fn flat() -> Vec<UserRate> {
        vec![UserRate { provider: "openai".into(), model: "gpt-4.1".into(), input: "1".into(), output: "1".into(), ..UserRate::default() }]
    }

    /// One request to completion: OpenAI gpt-4.1 at `flat()` rates, costing `micro`.
    fn spend(b: &mut Book, d: &Day, micro: u64) -> Cost {
        let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), d);
        b.finish(&t, &outcome("complete", usage(micro, 0), true, None))
    }

    #[test]
    fn a_balance_is_used_only_under_the_credential_tag_it_was_entered_with() {
        let path = dir().join("ai-usage.json");
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(path.clone()));
        b.set_balance_tagged("openai", "tag-a", Some(10 * MICRO), &d).unwrap();
        assert_eq!(b.balance_tagged(Some("openai"), Some("tag-a"), &d).text, "$10.00");
        for other in [Some("tag-b"), Some(""), Some("none"), None] {
            let v = b.balance_tagged(Some("openai"), other, &d);
            assert_eq!((v.text.as_str(), v.configured, v.reenter, v.remaining), ("Not configured", false, true, None), "{other:?}");
        }
        // Submitted under key A; the key is replaced (tag B) and a new balance entered before it ends.
        let t = b.begin_tagged(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", Some("tag-a"), &flat(), &d);
        let unreadable = b.begin_tagged(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", None, &flat(), &d);
        b.set_balance_tagged("openai", "tag-b", Some(5 * MICRO), &d).unwrap();
        b.finish(&t, &outcome("complete", usage(40_000, 0), true, None));
        b.finish(&unreadable, &outcome("complete", usage(40_000, 0), true, None));
        let v = b.balance_tagged(Some("openai"), Some("tag-b"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.stale, v.uncertain), ("$5.00", 0, false, false), "key A's request isn't charged to key B's balance");
        assert_eq!(b.data.recent.len(), 2, "both requests are kept in the history");
        // Same key, balance re-entered meanwhile: the request is settled as before (an earlier balance).
        let t = b.begin_tagged(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", Some("tag-b"), &flat(), &d);
        b.set_balance_tagged("openai", "tag-b", Some(4 * MICRO), &d).unwrap();
        b.finish(&t, &outcome("complete", usage(40_000, 0), true, None));
        assert!(b.balance_tagged(Some("openai"), Some("tag-b"), &d).stale);
        // A request left in flight at exit under key A is settled at the next start: never against B.
        let left = b.begin_tagged(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", Some("tag-a"), &flat(), &d);
        let _ = left;
        b.set_balance_tagged("openai", "tag-b", Some(3 * MICRO), &d).unwrap();
        drop(b);
        let mut b = Book::new(Some(path.clone()));
        let v = b.balance_tagged(Some("openai"), Some("tag-b"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.unknown), ("$3.00", 0, 0));
        // Ledger written without tags by it9 (unknown fields dropped): the tags are gone, so nothing
        // tagged matches until the balance is bound again.
        let raw = std::fs::read_to_string(&path).unwrap();
        assert!(raw.contains("\"cred\":\"tag-b\""));
        std::fs::write(&path, raw.replace("\"cred\":\"tag-b\"", "\"cred\":\"\"")).unwrap();
        let mut b = Book::new(Some(path));
        assert!(b.balance_tagged(Some("openai"), Some("tag-b"), &d).reenter);
        assert!(b.legacy_balance("openai", &d).is_some());
        b.bind_legacy("openai", "tag-b", &d).unwrap();
        assert_eq!(b.balance_tagged(Some("openai"), Some("tag-b"), &d).text, "$3.00");
        assert_eq!(b.legacy_balance("openai", &d), None);
    }

    #[test]
    fn balances_parse_with_two_decimals_and_show_whole_cents() {
        assert_eq!(parse_balance(""), Ok(None));
        assert_eq!(parse_balance("  "), Ok(None));
        assert_eq!(parse_balance("10"), Ok(Some(10 * MICRO)));
        assert_eq!(parse_balance("$16.15"), Ok(Some(16_150_000)));
        assert_eq!(parse_balance("1,000.5"), Ok(Some(1_000_500_000)));
        assert_eq!(parse_balance("0"), Ok(Some(0)));
        for bad in ["-1", "1.234", "abc", "1e3", "1000001", "$"] {
            assert_eq!(parse_balance(bad), Err(BALANCE_RANGE), "{bad}");
        }
        assert_eq!(parse_balance("1000000"), Ok(Some(MAX_BALANCE_MICRO)));
        assert_eq!((fmt_cents(9_870_000), fmt_cents(0), fmt_cents(-5), fmt_cents(10 * MICRO)), ("$9.87".into(), "$0.00".into(), "$0.00".into(), "$10.00".into()));
    }

    #[test]
    fn none_configured_then_ten_dollars_deducted_to_sub_cent_precision_across_restart() {
        let dir = dir();
        let path = dir.join("ai-usage.json");
        let d = Day::new(2026, 12, 12);
        {
            let mut b = Book::new(Some(path.clone()));
            // None configured: "Not configured", never $0.00; requests still go and are recorded.
            let v = b.balance(Some("openai"), &d);
            assert_eq!((v.available, v.configured, v.text.as_str(), v.exhausted, v.uncertain), (true, false, "Not configured", false, false));
            assert_eq!(spend(&mut b, &d, 5000).kind, "estimate");
            assert_eq!(b.balance(Some("openai"), &d).text, "Not configured");
            // $10 entered: a fresh baseline (the earlier request isn't deducted).
            b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
            assert_eq!(b.balance(Some("openai"), &d).text, "$10.00");
            // The owner's example: $10 − $0.1234 − $0.0066 = $9.87, kept to the micro-dollar.
            assert_eq!(spend(&mut b, &d, 123_400).micro, Some(123_400));
            assert_eq!(spend(&mut b, &d, 6_600).micro, Some(6_600));
            let v = b.balance(Some("openai"), &d);
            assert_eq!((v.text.as_str(), v.spent, v.remaining, v.uncertain), ("$9.87", 130_000, Some(9_870_000), false));
            // Sub-cent spend: kept exactly, shown rounded down (never overstating what is left).
            spend(&mut b, &d, 1);
            let v = b.balance(Some("openai"), &d);
            assert_eq!((v.text.as_str(), v.spent), ("$9.86", 130_001));
            // The app stops here.
        }
        let mut b = Book::new(Some(path.clone()));
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.spent), ("$9.86", 130_001));
        // Replaced with $15.00: no re-deduction, before or after another restart.
        b.set_balance("openai", Some(15 * MICRO), &d).unwrap();
        assert_eq!(b.balance(Some("openai"), &d).text, "$15.00");
        let mut b = Book::new(Some(path.clone()));
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.uncertain), ("$15.00", 0, false));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn replacement_is_the_new_baseline_with_no_double_deduction() {
        // Package 8.2: $10 → $6.42 → the owner enters $16.15 after buying credits.
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("anthropic", Some(10 * MICRO), &d).unwrap();
        let t = b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", false), "anthropic", &[], &d);
        let (price, _) = price_for(Provider::Anthropic, "claude-haiku-4-5", &[], d.n).unwrap();
        // 3,580,000 micro-dollars of output at Haiku's rate.
        let out = (3_580_000 * MICRO as u64) / price.output as u64;
        let c = b.finish(&t, &outcome("complete", usage(0, out), true, None));
        assert_eq!(c.micro, Some(3_580_000));
        assert_eq!(b.balance(Some("anthropic"), &d).text, "$6.42");
        b.set_balance("anthropic", Some(16_150_000), &d).unwrap();
        let v = b.balance(Some("anthropic"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.baseline), ("$16.15", 0, Some(16_150_000)));
        assert_eq!(b.data.balances["anthropic"].generation, 2);
        // Cleared (empty): not configured again, the generation moves on, history kept.
        b.set_balance("anthropic", None, &d).unwrap();
        assert_eq!(b.balance(Some("anthropic"), &d).text, "Not configured");
        assert_eq!(b.data.recent.len(), 1);
        // Out of range: refused, nothing changed.
        assert!(b.set_balance("anthropic", Some(-1), &d).is_err());
        assert!(b.set_balance("anthropic", Some(MAX_BALANCE_MICRO + 1), &d).is_err());
        assert!(b.set_balance("not-a-provider", Some(MICRO), &d).is_err());
        assert_eq!(b.data.balances["anthropic"].generation, 3);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn model_switch_shares_and_providers_and_endpoints_are_independent() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        let ep1 = identity(Provider::Compatible, "http://127.0.0.1:11434/v1");
        let ep2 = identity(Provider::Compatible, "https://gateway.example/v1");
        assert_eq!((identity(Provider::OpenAi, "https://api.openai.com/v1"), ep1.as_str()), ("openai".to_string(), "compatible|http://127.0.0.1:11434/v1"));
        for (id, amount) in [("openai", 10), ("anthropic", 20), ("gemini", 30)] {
            b.set_balance(id, Some(amount * MICRO), &d).unwrap();
        }
        b.set_balance(&ep1, Some(5 * MICRO), &d).unwrap();
        // Two OpenAI models: one balance, each at its own price.
        let rates = flat();
        for (model, rs) in [("gpt-4.1", rates.clone()), ("gpt-5-nano", vec![])] {
            let t = b.begin(&begin(Provider::OpenAi, model, false), "openai", &rs, &d);
            b.finish(&t, &outcome("complete", usage(100_000, 1000), true, None));
        }
        let (nano, _) = price_for(Provider::OpenAi, "gpt-5-nano", &[], d.n).unwrap();
        let both = 100_000 + 1000 + cost(Provider::OpenAi, &nano, &usage(100_000, 1000), 0).unwrap();
        assert_eq!(b.balance(Some("openai"), &d).spent, both);
        // The others untouched.
        for id in ["anthropic", "gemini", ep1.as_str()] {
            assert_eq!(b.balance(Some(id), &d).spent, 0, "{id}");
        }
        // A Gemini request debits Gemini only.
        let t = b.begin(&begin(Provider::Gemini, "gemini-4-neon", false), "gemini", &[], &d);
        b.finish(&t, &outcome("complete", usage(1000, 1000), true, None));
        assert!(b.balance(Some("gemini"), &d).spent > 0);
        assert_eq!(b.balance(Some("openai"), &d).spent, both);
        // Compatible: no prices, so the cost is unknown: nothing invented, the estimate marked
        // uncertain; another endpoint has its own (unconfigured) balance; a profile with no
        // endpoint has no identity at all.
        let t = b.begin(&begin(Provider::Compatible, "llama", false), &ep1, &[], &d);
        assert_eq!(b.finish(&t, &outcome("complete", usage(10, 10), true, None)).kind, "unknown");
        let v = b.balance(Some(&ep1), &d);
        assert_eq!((v.text.as_str(), v.spent, v.unknown, v.uncertain), ("$5.00", 0, 1, true));
        assert_eq!(b.balance(Some(&ep2), &d).text, "Not configured");
        assert!(!b.balance(None, &d).available);
        // At most 16 endpoints kept: unconfigured first, then the oldest.
        for i in 0..20 {
            b.set_balance(&identity(Provider::Compatible, &format!("http://h{i}.example/v1")), Some(MICRO), &d).unwrap();
        }
        let eps = b.data.balances.keys().filter(|k| k.starts_with("compatible|")).count();
        assert_eq!(eps, MAX_ENDPOINT_BALANCES);
        assert!(b.data.balances.contains_key("openai") && b.data.balances.contains_key("compatible|http://h19.example/v1"));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn no_calendar_reset_and_no_reconstruction_from_history() {
        let dir = dir();
        let path = dir.join("ai-usage.json");
        let mut b = Book::new(Some(path.clone()));
        let dec = Day::new(2026, 12, 31);
        let jan = Day::new(2027, 1, 1);
        b.set_balance("openai", Some(MICRO), &dec).unwrap();
        spend(&mut b, &dec, 100_000);
        spend(&mut b, &jan, 100_000);
        assert_eq!(b.balance(Some("openai"), &jan).text, "$0.80");
        assert_eq!((b.summary(&jan).month.requests, b.summary(&dec).month.requests), (1, 1));
        // Clearing the usage history (the records, the daily and monthly totals) leaves the balance.
        b.reset(&jan).unwrap();
        assert_eq!(b.summary(&jan).month.requests, 0);
        assert_eq!(b.balance(Some("openai"), &jan).text, "$0.80");
        // More requests than the recent ring holds: the balance counts every one.
        for _ in 0..(MAX_RECENT + 10) {
            spend(&mut b, &jan, 1000);
        }
        assert_eq!(b.data.recent.len(), MAX_RECENT);
        let spent = 200_000 + (MAX_RECENT as i64 + 10) * 1000;
        assert_eq!(Book::new(Some(path)).balance(Some("openai"), &jan).spent, spent);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn outcomes_partial_unknown_missing_and_confirmed_zero() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
        let go = |b: &mut Book, o: Outcome| {
            let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d);
            b.finish(&t, &o)
        };
        // Cancelled, cut off or failed after usage arrived: that usage counted, marked partial.
        for st in ["cancelled", "incomplete", "error"] {
            let c = go(&mut b, outcome(st, usage(10_000, 0), true, None));
            assert_eq!((c.kind, c.micro), ("partial", Some(10_000)), "{st}");
        }
        // Cancelled or failed with no usage: missing (possibly billed), never zero.
        for o in [outcome("cancelled", Usage::default(), true, None), failed("unavailable", Some(500), false), failed("timeout", None, false), failed("connection", None, false)] {
            assert_eq!(go(&mut b, o).kind, "missing");
        }
        // Usage without the output count: missing too.
        assert_eq!(go(&mut b, outcome("complete", Usage { input_tokens: Some(5), ..Usage::default() }, true, None)).kind, "missing");
        // Never sent: confirmed zero, and no uncertainty.
        let c = go(&mut b, failed("connection", None, true));
        assert_eq!((c.kind, c.micro), ("none", Some(0)));
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.spent, v.partial, v.unknown, v.uncertain, v.text.as_str()), (30_000, 3, 5, true, "$9.97"));
        // Gemini's documented unbilled 4xx: zero; its 5xx: missing.
        b.set_balance("gemini", Some(MICRO), &d).unwrap();
        for (s, kind) in [(400, "none"), (429, "none"), (500, "missing")] {
            let t = b.begin(&begin(Provider::Gemini, "gemini-4-neon", false), "gemini", &[], &d);
            assert_eq!(b.finish(&t, &failed("x", Some(s), false)).kind, kind, "{s}");
        }
        let g = b.balance(Some("gemini"), &d);
        assert_eq!((g.unknown, g.spent), (1, 0));
        // An OpenAI-compatible gateway's 429 isn't evidence of no charge.
        let ep = identity(Provider::Compatible, "https://gw.example/v1");
        let t = b.begin(&begin(Provider::Compatible, "x", false), &ep, &[], &d);
        assert_eq!(b.finish(&t, &failed("rate_limited", Some(429), false)).kind, "missing");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn web_search_charges_are_debited() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
        let (price, _) = price_for(Provider::OpenAi, "gpt-4o-mini", &[], d.n).unwrap();
        let u = Usage { web_search_calls: Some(2), ..usage(500, 40) };
        let t = b.begin(&begin(Provider::OpenAi, "gpt-4o-mini", true), "openai", &[], &d);
        let c = b.finish(&t, &outcome("complete", u.clone(), true, None));
        let expect = cost(Provider::OpenAi, &price, &u, 0).unwrap();
        // The per-call fee and the 8,000-token block per call, once each.
        assert_eq!(expect, ((500 + 2 * 8000) as i64 * price.input + 40 * price.output + 999_999) / 1_000_000 + 2 * price.search_call);
        assert_eq!((c.kind, c.micro), ("estimate", Some(expect)));
        assert_eq!(b.balance(Some("openai"), &d).spent, expect);
        assert_eq!(b.data.recent.last().unwrap().web_search_calls, Some(2));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn duplicate_and_concurrent_completions_settle_once() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let book = std::sync::Arc::new(Mutex::new(Book::new(Some(dir.join("ai-usage.json")))));
        book.lock().unwrap().set_balance("openai", Some(10 * MICRO), &d).unwrap();
        let tickets: Vec<Ticket> = (0..16).map(|_| book.lock().unwrap().begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d)).collect();
        assert_eq!(book.lock().unwrap().data.pending.len(), 16);
        // Every ticket finished twice, from two threads at once.
        let mut hs = Vec::new();
        for t in tickets.iter().chain(tickets.iter()).cloned() {
            let b = book.clone();
            hs.push(std::thread::spawn(move || b.lock().unwrap().finish(&t, &outcome("complete", usage(10_000, 0), true, None)).kind));
        }
        let kinds: Vec<&str> = hs.into_iter().map(|h| h.join().unwrap()).collect();
        assert_eq!((kinds.iter().filter(|k| **k == "estimate").count(), kinds.iter().filter(|k| **k == "duplicate").count()), (16, 16));
        let mut b = book.lock().unwrap();
        assert_eq!(b.balance(Some("openai"), &d).spent, 160_000);
        assert!(b.data.pending.is_empty());
        assert_eq!(b.data.recent.len(), 16);
        drop(b);
        // Restart: the same figures, nothing replayed.
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        assert_eq!((b.balance(Some("openai"), &d).spent, b.data.recent.len()), (160_000, 16));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_balance_update_during_a_request_keeps_it_out_and_flags_the_estimate() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
        let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d);
        assert_eq!((t.identity.as_str(), t.generation), ("openai", 1));
        // The owner checks the provider and enters $8.00 while it runs.
        b.set_balance("openai", Some(8 * MICRO), &d).unwrap();
        let c = b.finish(&t, &outcome("complete", usage(250_000, 0), true, None));
        assert_eq!(c.kind, "estimate");
        // Not deducted from the new amount (it may already be in it), kept in history, flagged.
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.spent, v.stale, v.uncertain), ("$8.00", 0, true, true));
        assert_eq!(b.data.recent.last().unwrap().balance, "earlier balance");
        // Entering the balance again clears the flag.
        b.set_balance("openai", Some(8 * MICRO), &d).unwrap();
        assert!(!b.balance(Some("openai"), &d).uncertain);
        // A request with no balance configured at submission, and one set before it ends: the same.
        b.set_balance("openai", None, &d).unwrap();
        let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d);
        b.set_balance("openai", Some(2 * MICRO), &d).unwrap();
        b.finish(&t, &outcome("complete", usage(1, 0), true, None));
        assert!(b.balance(Some("openai"), &d).stale);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn exhausted_is_clamped_shown_and_never_blocks() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(100_000), &d).unwrap();
        spend(&mut b, &d, 95_000);
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.exhausted), ("$0.00", true));
        // Overage: kept internally, shown as $0.00.
        spend(&mut b, &d, 50_000);
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.text.as_str(), v.remaining, v.exhausted), ("$0.00", Some(-45_000), true));
        assert_eq!((fmt_cents(1_000_500_000), fmt_cents(999_999_999), fmt_cents(1_000_000 * MICRO)), ("$1,000.50".to_string(), "$999.99".to_string(), "$1,000,000.00".to_string()));
        // Still sent and recorded after exhaustion, web search included.
        for web in [false, true] {
            let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", web), "openai", &flat(), &d);
            assert_eq!(b.data.pending.last().unwrap().id, t.id);
            b.finish(&t, &outcome("complete", usage(1000, 0), true, None));
        }
        assert_eq!(b.balance(Some("openai"), &d).remaining, Some(-47_000));
        // A balance of zero entered: zero, exhausted, distinct from not configured.
        b.set_balance("anthropic", Some(0), &d).unwrap();
        let z = b.balance(Some("anthropic"), &d);
        assert_eq!((z.configured, z.text.as_str(), z.exhausted), (true, "$0.00", true));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn crash_leftovers_are_settled_once_as_uncertain() {
        let dir = dir();
        let path = dir.join("ai-usage.json");
        let d = Day::new(2026, 12, 12);
        {
            let mut b = Book::new(Some(path.clone()));
            b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
            b.begin(&begin(Provider::OpenAi, "gpt-4.1", true), "openai", &flat(), &d);
            b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", false), "anthropic", &[], &d);
            // The in-flight entries are on disk before the requests are sent.
            let on_disk: Data = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            assert_eq!(on_disk.pending.len(), 2);
            // The app stops here.
        }
        for _ in 0..2 {
            let mut b = Book::new(Some(path.clone()));
            let v = b.balance(Some("openai"), &d);
            assert_eq!((v.text.as_str(), v.unknown, v.uncertain), ("$10.00", 1, true));
            assert!(b.data.pending.is_empty());
            let st: Vec<_> = b.data.recent.iter().map(|r| (r.status.as_str(), r.cost_kind.as_str(), r.cost)).collect();
            assert_eq!(st, vec![("interrupted", "missing", None); 2]);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn key_replacement_or_removal_unconfigures_and_keeps_history() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(10 * MICRO), &d).unwrap();
        b.set_balance("gemini", Some(10 * MICRO), &d).unwrap();
        spend(&mut b, &d, 1000);
        b.forget_balance("openai", &d).unwrap();
        assert_eq!(b.balance(Some("openai"), &d).text, "Not configured");
        assert_eq!(b.balance(Some("gemini"), &d).text, "$10.00");
        assert_eq!(b.data.recent.len(), 1);
        b.forget_all(&d).unwrap();
        assert_eq!(b.balance(Some("gemini"), &d).text, "Not configured");
        // Nothing in the ledger comes from a key.
        let s = std::fs::read_to_string(dir.join("ai-usage.json")).unwrap();
        assert!(!s.contains("sk-") && !s.contains("key"), "{s}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn legacy_version_1_migrates_once_without_importing_spend() {
        let dir = dir();
        let path = dir.join("ai-usage.json");
        let d = Day::new(2026, 12, 12);
        let v1 = r#"{"version":1,"recent":[{"id":"a","at":1,"day":"2026-12-01","month":"2026-12","provider":"openai","model":"gpt-5-nano","status":"error","costKind":"held","cost":420000,"pricing":"built-in 2026-12-10"},{"id":"b","at":2,"day":"2026-12-02","month":"2026-12","provider":"openai","model":"gpt-5-nano","status":"complete","costKind":"estimate","cost":1500,"pricing":"built-in 2026-12-10"}],"days":{"2026-12-01":{"requests":1,"estimated":0,"held":420000,"unknown":0}},"months":{"2026-12":{"requests":2,"estimated":1500,"held":420000,"unknown":0}},"pending":[{"id":"c","at":3,"day":"2026-12-03","month":"2026-12","provider":"anthropic","model":"claude-haiku-4-5","web":false,"micro":777000}],"incomplete":[],"spendLimit":"25"}"#;
        std::fs::write(&path, v1).unwrap();
        let mut b = Book::new(Some(path.clone()));
        // No balance from the old monthly figures; old usage kept as history only.
        for id in ["openai", "anthropic", "gemini"] {
            assert_eq!(b.balance(Some(id), &d).text, "Not configured");
        }
        assert_eq!((b.data.version, b.data.migrated_from), (2, Some(1)));
        let m = b.summary(&d).month;
        assert_eq!((m.requests, m.estimated, m.held, m.unknown), (3, 1500, 420_000, 1));
        // The v1 reservation in flight became an interrupted record with no figure.
        let last = b.data.recent.last().unwrap();
        assert_eq!((last.id.as_str(), last.status.as_str(), last.cost_kind.as_str(), last.cost), ("c", "interrupted", "missing", None));
        assert!(b.data.pending.is_empty());
        // The version 1 file kept beside it, byte for byte.
        assert_eq!(std::fs::read_to_string(dir.join("ai-usage.v1.json")).unwrap(), v1);
        // Idempotent: loaded again, nothing more is added.
        let saved = std::fs::read(&path).unwrap();
        let mut b = Book::new(Some(path.clone()));
        assert_eq!(b.summary(&d).month.requests, 3);
        assert_eq!(std::fs::read(&path).unwrap(), saved);
        // A balance entered after migration starts from that amount.
        b.set_balance("openai", Some(12 * MICRO), &d).unwrap();
        assert_eq!(b.balance(Some("openai"), &d).text, "$12.00");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn corrupted_missing_or_newer_values_fail_safe() {
        let dir = dir();
        let path = dir.join("ai-usage.json");
        let d = Day::new(2026, 12, 12);
        // Out-of-range stored values: that balance back to not configured; unknown identities dropped.
        std::fs::write(&path, r#"{"version":2,"balances":{"openai":{"baseline":-5,"generation":4},"gemini":{"baseline":1000000,"spent":-1},"anthropic":{"baseline":2000000,"spent":500000,"generation":2},"sk-abc":{"baseline":1}}}"#).unwrap();
        let mut b = Book::new(Some(path.clone()));
        assert_eq!(b.balance(Some("openai"), &d).text, "Not configured");
        assert_eq!(b.data.balances["openai"].generation, 5);
        assert_eq!(b.balance(Some("gemini"), &d).text, "Not configured");
        assert_eq!(b.balance(Some("anthropic"), &d).text, "$1.50");
        assert!(!b.data.balances.contains_key("sk-abc"));
        // Missing fields read as defaults (not configured).
        std::fs::write(&path, r#"{"version":2,"balances":{"openai":{}}}"#).unwrap();
        assert_eq!(Book::new(Some(path.clone())).balance(Some("openai"), &d).text, "Not configured");
        // Unreadable or from a newer version: never overwritten; requests still go; the balance
        // can't be entered until the history is cleared (which moves the file aside).
        for bad in [&b"{not json"[..], br#"{"version":3}"#] {
            std::fs::write(&path, bad).unwrap();
            let mut b = Book::new(Some(path.clone()));
            let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d);
            assert!(!b.finish(&t, &outcome("complete", usage(1, 0), true, None)).saved);
            assert_eq!(std::fs::read(&path).unwrap(), bad);
            assert!(b.summary(&d).incomplete);
            assert!(b.balance(Some("openai"), &d).degraded);
            assert!(b.set_balance("openai", Some(MICRO), &d).unwrap_err().contains("Clear usage history"));
            b.reset(&d).unwrap();
            assert!(dir.join("ai-usage.damaged.json").exists());
            b.set_balance("openai", Some(MICRO), &d).unwrap();
            assert_eq!(b.balance(Some("openai"), &d).text, "$1.00");
        }
        // No data folder: requests still go, the figures are marked degraded, a balance can't be kept.
        let mut b = Book::new(None);
        let t = b.begin(&begin(Provider::OpenAi, "gpt-4.1", false), "openai", &flat(), &d);
        assert!(!b.finish(&t, &outcome("complete", usage(1, 0), true, None)).saved);
        assert!(b.summary(&d).write_failed);
        assert!(b.set_balance("openai", Some(MICRO), &d).is_err());
        assert_eq!(b.balance(Some("openai"), &d).text, "Not configured");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn overflow_is_uncertain_never_wrapped() {
        let dir = dir();
        let d = Day::new(2026, 12, 12);
        let mut b = Book::new(Some(dir.join("ai-usage.json")));
        b.set_balance("openai", Some(MICRO), &d).unwrap();
        b.data.balances.get_mut("openai").unwrap().spent = MAX_SPENT_MICRO - 10;
        spend(&mut b, &d, 1000);
        let v = b.balance(Some("openai"), &d);
        assert_eq!((v.spent, v.unknown, v.uncertain), (MAX_SPENT_MICRO - 10, 1, true));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn records_hold_no_text() {
        let d = dir();
        let path = d.join("ai-usage.json");
        let mut b = Book::new(Some(path.clone()));
        let day = Day::new(2026, 12, 10);
        let t = b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", false), "anthropic", &[], &day);
        b.finish(&t, &outcome("complete", usage(1, 1), true, None));
        let s = std::fs::read_to_string(&path).unwrap();
        assert!(s.contains("claude-haiku-4-5") && !s.contains("text"));
        for _ in 0..(MAX_RECENT + 5) {
            let t = b.begin(&begin(Provider::Anthropic, "claude-haiku-4-5", false), "anthropic", &[], &day);
            b.finish(&t, &outcome("complete", usage(1, 1), true, None));
        }
        assert_eq!(b.data.recent.len(), MAX_RECENT);
        assert_eq!(b.data.months["2026-12"].requests, MAX_RECENT as u64 + 6);
    }
}
