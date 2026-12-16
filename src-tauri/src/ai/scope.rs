//! What a request may carry (v2.3.0 Stage C: REF-17–20).
//!
//! - **Scope.** Every request names the context the user chose in the composer: `none`,
//!   `document` (the current document), `selection` (its selected text only), `tabs`,
//!   `vaultFiles` or `vaultSearch`. The attached items must be exactly what that scope allows
//!   (kinds, how many, which tab), or the request is refused before anything is sent. A web
//!   search request is allowed only with None, Current document or selected text only.
//! - **Provenance.** Each message the user sends, and the reply to it, is given a provenance
//!   class here when the request is assembled: what it could have been derived from. `n`: no
//!   document context; `d`: one document; `s`: one selection of one document; `x`: anything wider
//!   (open tabs, Vault files or search, more than one document) or not known. A reply inherits
//!   everything sent with its request, earlier messages included, so a later message after a
//!   Vault question is `x` even with None.
//! - The class is bound to the message by a keyed hash (the key is a random value kept in the
//!   app's data folder), so the page carries it, history saves it, and a class that doesn't match
//!   its message (changed text, copied between messages, written by an older version, or a key
//!   that was lost) reads as `x`. A reply is bound only when it completes, to its exact final text
//!   (a stopped, failed or over-long reply gets no binding and is never replayed). The document and selection are named by keyed hashes too: no
//!   path or text is kept in the class.
//! - **Web history.** A web search request sends the newest run of earlier messages whose class
//!   the current scope allows (None: `n`; Current document: `n`, and `d`/`s` of the same
//!   document; selected text only: `n`, and `s` of the same selection), at most WEB_TURNS of
//!   them and WEB_TEXT_BYTES of text, stopping at the first one it doesn't allow. The message
//!   just typed is always sent. Messages without a valid class (from before v2.3.0 Stage C) are
//!   never sent with a web search.
//! - This guards what the app attaches and what it knows replies were derived from. It can't
//!   know where text the user typed or pasted came from.

use std::hash::Hasher;
use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

use super::chat::{Role, Turn};
use super::context::{self, ItemIn};

/// Earlier messages a web search request may carry, at most.
pub const WEB_TURNS: usize = 16;
/// And at most this much of their text (UTF-8 bytes).
pub const WEB_TEXT_BYTES: usize = 8 * 1024;
const MAX_TABS: usize = 16;
/// v2.4.2: open tabs an Open Tabs question may scan (the most items a request may carry).
pub const MAX_SCAN_TABS: usize = 64;

/// v2.4.0 Stage 1: `mixed` is an explicitly authorized combination (CTX-07): editor documents
/// (distinct tabs), at most one selection-bearing current-document source, and Vault sources,
/// together at most context::MAX_SOURCES. Never with a web search; its class is always `x`.
pub const MODES: [&str; 7] = ["none", "document", "selection", "tabs", "vaultFiles", "vaultSearch", "mixed"];

/// The context the composer showed when the message was sent.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Scope {
    pub mode: String,
    /// The editor tab ("doc12") for document and selection.
    pub doc: String,
    /// v2.4.0 Stage 3: the user allowed, for this message, an attachment that is the memory file:
    /// the consent token the preview offered (see consent_key), "" without consent. Codex Stage 3
    /// finding 2: it names the draft, the memory file's association and the attached file's
    /// identity, so it is void once any of them changes.
    pub memory_confirmed: String,
    /// v2.4.0 Stage 3: chosen by Automatic (from the message), not picked. None picked in the
    /// composer is the no-context override: nothing at all, memory included.
    pub auto: bool,
    /// v2.4.0 Stage 4A (MEM-09/10): the message asks to change the memory file (Automatic found a
    /// clear remember / update / forget request). Only with mode "document" on the memory file's
    /// tab, and only with an edit consent (consent_key with the edit marker) for this draft.
    pub memory_edit: bool,
    /// v2.4.0 Stage 4B (WEB-01): with a web search, the user asked, for this draft only, for one
    /// relevant memory excerpt to go with it. The excerpt goes only with the consent the preview
    /// offered for it (memory_confirmed: web_memory_key). Never without a web search.
    pub web_memory: bool,
    /// v2.4.2 (NMD-241-03): Open Tabs with a question: what to look for. Every open tab the page
    /// could send is scanned and only the best matches go, as excerpts.
    pub query: String,
    /// v2.4.2: tabs open in the window when it was prepared (the scan is complete only when every
    /// one of them was sent in full).
    pub open: usize,
}

pub fn web_allowed(mode: &str) -> bool {
    matches!(mode, "none" | "document" | "selection")
}

pub const WEB_CONTEXT: &str = "Web search is unavailable with this context selection. Choose None or Current document.";

/// The items must be exactly what the scope allows; a web search only with None, Current document
/// or selected text only. Nothing is narrowed or widened here: a mismatch is refused.
pub fn check(scope: &Scope, items: &[ItemIn], web: bool) -> Result<(), String> {
    const STALE: &str = "The attached context changed while the message was being sent. Check it, then send again.";
    if !MODES.contains(&scope.mode.as_str()) {
        return Err("Choose a context for the message.".into());
    }
    if web && !web_allowed(&scope.mode) {
        return Err(WEB_CONTEXT.into());
    }
    let editor = |i: &ItemIn, part: &str| i.kind == "editor" && i.part == part;
    let ok = match scope.mode.as_str() {
        "none" => items.is_empty(),
        // No document open: nothing attached.
        "document" => items.is_empty() || (items.len() == 1 && editor(&items[0], "document") && context::is_tab_id(&scope.doc) && items[0].reference == scope.doc),
        "selection" => {
            if items.is_empty() {
                return Err("Select text in the document, or turn off Include selected text only.".into());
            }
            items.len() == 1 && editor(&items[0], "selection") && context::is_tab_id(&scope.doc) && items[0].reference == scope.doc && items[0].sel.is_none()
        }
        "tabs" => {
            let mut seen = std::collections::HashSet::new();
            let max = if scope.query.is_empty() { MAX_TABS } else { MAX_SCAN_TABS };
            items.len() <= max && scope.query.len() <= context::MAX_QUERY_CHARS * 4 && items.iter().all(|i| editor(i, "document") && i.sel.is_none() && context::is_tab_id(&i.reference) && seen.insert(i.reference.clone()))
        }
        "mixed" => mixed_ok(scope, items),
        _ => items.len() <= context::MAX_SOURCES && items.iter().all(|i| i.kind == "vault"),
    };
    if ok { Ok(()) } else { Err(STALE.into()) }
}

/// An explicit combination: 1..=MAX_SOURCES items; editor documents of distinct tabs; at most one
/// source carrying a selection (a selection item, or the current document with its selection
/// marked), which must be the scope's document; Vault items as read by the checked reader.
fn mixed_ok(scope: &Scope, items: &[ItemIn]) -> bool {
    if items.is_empty() || items.len() > context::MAX_SOURCES {
        return false;
    }
    let mut seen = std::collections::HashSet::new();
    let mut selections = 0;
    for i in items {
        match i.kind.as_str() {
            "editor" => {
                if !(i.part == "document" || i.part == "selection") || !context::is_tab_id(&i.reference) || !seen.insert(i.reference.clone()) {
                    return false;
                }
                if i.part == "selection" || i.sel.is_some() {
                    selections += 1;
                    if !context::is_tab_id(&scope.doc) || i.reference != scope.doc || (i.part == "selection" && i.sel.is_some()) {
                        return false;
                    }
                }
            }
            "vault" => {}
            _ => return false,
        }
    }
    selections <= 1
}

/* ---------------- prepared previews (corrective A2) ---------------- */

/// How long a prepared preview may be sent (v2.4.0 Stage 1: any request with an attachment).
pub const PREP_TTL_MS: u64 = 10 * 60 * 1000;
pub const PREP_STALE: &str = "The attached context is not the one prepared for this message. Review the context preview, then send again.";

/// What a preparation is bound to: the window, the conversation, the composer draft it was made
/// for, the settings revision it was made under (policy inputs: write access, web search, the
/// profile), the context chosen (its mode and document), the provider and model (which set the
/// limit), and the exact composition shown (read-only form: what the model reads).
pub struct PrepFor<'a> {
    pub window: &'a str,
    pub conv: &'a str,
    pub draft: &'a str,
    pub policy: u64,
    pub scope: &'a Scope,
    pub provider: &'a str,
    pub model: &'a str,
    pub comp: &'a context::Composition,
    /// v2.4.0 Stage 3: the memory file as read for it (association, identity, content hash), or "".
    pub memory: &'a str,
    /// v2.4.1: an expanded message (Keyword Aliases): its exact text as sent, or "" for a message
    /// sent as typed. A handle prepared for one is admitted only with the same expansion.
    pub alias: &'a str,
}

fn prep_mac(f: &PrepFor, at: u64) -> Option<String> {
    let k = key()?;
    let comp = serde_json::to_string(&context::Composition { prep: String::new(), over: false, memory_confirm: String::new(), ..f.comp.clone() }).ok()?;
    let at = at.to_string();
    let policy = f.policy.to_string();
    let auto = if f.scope.auto { "1" } else { "0" };
    let medit = if f.scope.memory_edit { "1" } else { "0" };
    let wmem = if f.scope.web_memory { "1" } else { "0" };
    Some(mac128(k, &["prep6", f.window, f.conv, f.draft, f.alias, &policy, &f.scope.mode, &f.scope.doc, auto, medit, wmem, &f.scope.memory_confirmed, f.memory, f.provider, f.model, &comp, &at]))
}

/// A composer draft id as the page makes them: short, ASCII letters, digits, '-' and '_'.
pub fn draft_id_ok(d: &str) -> bool {
    d.len() <= 40 && d.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// A sealed handle for this preview: "p1.<issued ms>.<mac>". Nothing is kept here.
pub fn prep_seal(f: &PrepFor, now: u64) -> String {
    prep_mac(f, now).map(|m| format!("p1.{now}.{m}")).unwrap_or_default()
}

/// The handle must have been issued for exactly this (recomposed) attachment, recently.
pub fn prep_check(handle: Option<&str>, f: &PrepFor, now: u64) -> Result<(), String> {
    let h = handle.filter(|h| !h.is_empty() && h.len() < 64).ok_or(PREP_STALE)?;
    let mut it = h.splitn(3, '.');
    let (Some("p1"), Some(at), Some(m)) = (it.next(), it.next(), it.next()) else { return Err(PREP_STALE.into()) };
    let at: u64 = at.parse().map_err(|_| PREP_STALE)?;
    if at > now.saturating_add(60_000) || now.saturating_sub(at) > PREP_TTL_MS {
        return Err("The context preview has expired. Review it, then send again.".into());
    }
    match prep_mac(f, at) {
        Some(want) if want == m => Ok(()),
        _ => Err(PREP_STALE.into()),
    }
}

/// v2.4.0 Stage 1, Codex re-review 3: a prepared attachment is good for one admitted request.
pub const PREP_USED: &str = "This attached context was already sent. Review the context preview, then send again.";

/// One grant per draft (Codex re-review 4): the key of a draft in this window and conversation.
pub fn draft_key(window: &str, conv: &str, draft: &str) -> String {
    format!("{window}\u{1f}{conv}\u{1f}{draft}")
}

/// The drafts that have had their one admitted request, by window, conversation and draft id, with
/// the time they were consumed. Every seal is still checked on its own (signature, composition,
/// policy, expiry): this ledger only stops a second seal for the same draft (or the same seal
/// twice) being admitted. Preparation checks the ledger and issues its seal under the ledger's
/// lock (`seal_unless_consumed`), so every seal for a draft was issued no later than the draft was
/// consumed; a record is forgotten only once all of them have expired, so forgetting can't reopen it.
#[derive(Default)]
pub struct PrepLedger {
    used: std::collections::HashMap<String, u64>,
}

impl PrepLedger {
    fn prune(&mut self, now: u64) {
        let keep = PREP_TTL_MS + 120_000;
        self.used.retain(|_, at| now.saturating_sub(*at) <= keep);
    }

    /// The draft already had its request.
    pub fn consumed(&mut self, key: &str, now: u64) -> bool {
        self.prune(now);
        self.used.contains_key(key)
    }

    /// Preparation: a seal for the draft, unless it was already consumed (then PREP_USED). Called
    /// with the ledger locked, `now` read under that lock.
    pub fn seal_unless_consumed(&mut self, key: &str, now: u64, seal: impl FnOnce(u64) -> String) -> Result<String, String> {
        if self.consumed(key, now) {
            return Err(PREP_USED.to_string());
        }
        Ok(seal(now))
    }

    /// Admits a request in one step: refused when its draft was already consumed; otherwise
    /// `admit` runs and the draft is consumed only when it succeeds, so a refused start leaves the
    /// draft (and its seal, within its expiry) usable. `draft`: its key, or None for a request
    /// that attaches nothing. The caller holds the ledger's lock across both.
    pub fn admit<T, E: From<String>>(&mut self, draft: Option<&str>, now: u64, admit: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
        self.prune(now);
        if let Some(k) = draft {
            if self.used.contains_key(k) {
                return Err(E::from(PREP_USED.to_string()));
            }
        }
        let out = admit()?;
        if let Some(k) = draft {
            self.used.insert(k.to_string(), now);
        }
        Ok(out)
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.used.len()
    }
}

/* ---------------- provenance ---------------- */

/// A message's provenance class, bound to it (see the module notes).
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Prov {
    /// "n", "d", "s" or "x".
    pub c: String,
    /// The document (d, s): a keyed hash, 16 hex.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub d: String,
    /// The selection (s): a keyed hash of its text, 16 hex.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub s: String,
    /// v2.4.0 Stage 3: derived from the memory file (directly, or from earlier messages that
    /// were): a keyed tag of the file's association, 16 hex. Part of the binding when present.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub k: String,
    /// The binding: 32 hex.
    pub m: String,
}

impl Prov {
    /// Plausible shape (history keeps only these).
    pub fn well_formed(&self) -> bool {
        let hex = |s: &str, n: usize| s.len() == n && s.bytes().all(|b| b.is_ascii_hexdigit());
        let parts = match self.c.as_str() {
            "n" | "x" => self.d.is_empty() && self.s.is_empty(),
            "d" => hex(&self.d, 16) && self.s.is_empty(),
            "s" => hex(&self.d, 16) && hex(&self.s, 16),
            _ => false,
        };
        parts && hex(&self.m, 32) && (self.k.is_empty() || hex(&self.k, 16))
    }
}

/// A class without its binding.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Class {
    None,
    Doc(String),
    Sel(String, String),
    Wide,
}

impl Class {
    fn parts(&self) -> (&'static str, &str, &str) {
        match self {
            Class::None => ("n", "", ""),
            Class::Doc(d) => ("d", d, ""),
            Class::Sel(d, s) => ("s", d, s),
            Class::Wide => ("x", "", ""),
        }
    }

    /// What a reply derived from both could contain.
    pub fn join(self, o: &Class) -> Class {
        match (self, o) {
            (Class::Wide, _) | (_, Class::Wide) => Class::Wide,
            (Class::None, o) => o.clone(),
            (s, Class::None) => s,
            (Class::Doc(a), Class::Doc(b)) | (Class::Doc(a), Class::Sel(b, _)) | (Class::Sel(a, _), Class::Doc(b)) => {
                if a == *b { Class::Doc(a) } else { Class::Wide }
            }
            (Class::Sel(a, x), Class::Sel(b, y)) => {
                if a != *b {
                    Class::Wide
                } else if x == *y {
                    Class::Sel(a, x)
                } else {
                    Class::Doc(a)
                }
            }
        }
    }

    /// Whether an earlier message of this class may be sent with a web search whose own scope is `now`.
    pub fn allowed_with(&self, now: &Class) -> bool {
        match (self, now) {
            (Class::None, Class::None | Class::Doc(_) | Class::Sel(..)) => true,
            (Class::Doc(a), Class::Doc(b)) | (Class::Sel(a, _), Class::Doc(b)) => a == b,
            (Class::Sel(a, x), Class::Sel(b, y)) => a == b && x == y,
            _ => false,
        }
    }
}

struct Key {
    k0: u64,
    k1: u64,
    /// Unsaved tabs are named per run: they never match after a restart.
    session: u64,
}

fn key() -> Option<&'static Key> {
    static K: OnceLock<Option<Key>> = OnceLock::new();
    K.get_or_init(|| {
        let (k0, k1) = load_key()?;
        Some(Key { k0, k1, session: context::random_u64() })
    })
    .as_ref()
}

const KEY_FILE: &str = "ai-provenance.key";

/// The binding key: 32 hex in the data folder, made once. None if it can't be read or made
/// (then every class reads as x, and nothing earlier goes with a web search).
fn load_key() -> Option<(u64, u64)> {
    let dir = crate::instance::data_dir()?;
    let path = dir.join(KEY_FILE);
    let parse = |s: &str| {
        let s = s.trim();
        (s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit())).then(|| (u64::from_str_radix(&s[..16], 16).ok(), u64::from_str_radix(&s[16..], 16).ok()))
    };
    if let Ok(s) = std::fs::read_to_string(&path) {
        return match parse(&s) {
            Some((Some(a), Some(b))) => Some((a, b)),
            _ => None, // damaged: left as it is, and nothing is trusted
        };
    }
    let (a, b) = (context::random_u64(), context::random_u64() ^ 0x5DEE_CE66_D1CE_4E5B);
    std::fs::create_dir_all(&dir).ok()?;
    crate::fileio::save_file(&path, format!("{a:016x}{b:016x}").as_bytes()).ok()?;
    // Read back: two instances starting together agree on whichever was written last.
    match parse(&std::fs::read_to_string(&path).ok()?) {
        Some((Some(a), Some(b))) => Some((a, b)),
        _ => None,
    }
}

#[allow(deprecated)]
fn mac64(k: &Key, salt: u64, parts: &[&str]) -> u64 {
    let mut h = std::hash::SipHasher::new_with_keys(k.k0 ^ salt, k.k1);
    for p in parts {
        h.write_usize(p.len());
        h.write(p.as_bytes());
    }
    h.finish()
}

fn mac128(k: &Key, parts: &[&str]) -> String {
    format!("{:016x}{:016x}", mac64(k, 1, parts), mac64(k, 2, parts))
}

/// The document an attached item came from: its file identity when saved, else its tab (this run).
pub fn doc_key(fid: &str, tab: &str) -> String {
    match key() {
        Some(k) if !fid.is_empty() => format!("{:016x}", mac64(k, 3, &["file", fid])),
        Some(k) => format!("{:016x}", mac64(k, 3, &["tab", &k.session.to_string(), tab])),
        None => String::new(),
    }
}

pub fn sel_key(doc: &str, text: &str) -> String {
    key().map(|k| format!("{:016x}", mac64(k, 4, &["sel", doc, text]))).unwrap_or_default()
}

/// The class of what a request newly attaches (from its composition, so it names what was really sent).
/// v2.4.0 Stage 4B: with a web search that carries a memory excerpt (Scope.web_memory), the
/// excerpt is not part of it: the exchange is marked memory-derived by the memory tag
/// (bind_user_mem), which keeps it out of later web searches on its own. Otherwise unchanged.
pub fn own_class(scope: &Scope, comp: &context::Composition) -> Class {
    if key().is_none() {
        return Class::Wide;
    }
    let sources: Vec<&context::Prepared> = comp.sources.iter().filter(|s| !(scope.web_memory && s.kind == "memory")).collect();
    let editor = sources.iter().all(|s| s.kind == "editor" && !s.memory);
    match (scope.mode.as_str(), sources.as_slice()) {
        (_, []) if comp.coverage.is_none() => Class::None,
        ("document", [s]) if editor => Class::Doc(doc_key(&s.fid, &s.reference)),
        ("selection", [s]) if editor => {
            let d = doc_key(&s.fid, &s.reference);
            let h = sel_key(&d, &s.text);
            Class::Sel(d, h)
        }
        _ => Class::Wide,
    }
}

/// Binds a class to a user message (by its text).
#[cfg_attr(not(test), allow(dead_code))]
pub fn bind_user(c: &Class, text: &str) -> Prov {
    bind_user_mem(c, "", text)
}

/// As bind_user, for a request derived from the memory file whose tag is `k` (see mem_tag).
pub fn bind_user_mem(c: &Class, k: &str, text: &str) -> Prov {
    bind(c, "u", k, &[text])
}

/// Codex Stage 3 finding 2: the consent token for attaching the memory file to one draft
/// (`draft`: draft_key), for one association (`tag`, mem_tag) and the exact files attached
/// (`ids`, their identities). "" without the binding key.
pub fn consent_key(draft: &str, tag: &str, ids: &[String]) -> String {
    let mut ids = ids.to_vec();
    ids.sort();
    let ids = ids.join("\u{1f}");
    key().map(|k| mac128(k, &["consent1", draft, tag, &ids])).unwrap_or_default()
}

/// v2.4.0 Stage 4B (WEB-01/02): the consent token for sending one memory excerpt with a web
/// search: for one draft (`draft`: draft_key) and its exact text, one association (`tag`), the
/// memory file as read (`stamp`: association, identity, content hash), the exact excerpt, and the
/// provider, model and endpoint it goes to (`peer`), and the memory authorization epoch (`epoch`:
/// mod.rs mem_epoch, changed when memory is turned off or on or its file changes; Codex 4B
/// finding 1). Any change makes it void. "" without the binding key, a stamp or a peer.
pub fn web_memory_key(draft: &str, text: &str, tag: &str, stamp: &str, excerpt: &str, peer: &str, epoch: u64) -> String {
    if tag.is_empty() || stamp.is_empty() || peer.is_empty() {
        return String::new();
    }
    key().map(|k| mac128(k, &["webmem2", draft, text, tag, stamp, excerpt, peer, &format!("{epoch:x}")])).unwrap_or_default()
}

/// The tag of a memory file association ("" without the binding key: then memory isn't used).
pub fn mem_tag(assoc: &str) -> String {
    match key() {
        Some(k) if !assoc.is_empty() => format!("{:016x}", mac64(k, 5, &["mem", assoc])),
        _ => String::new(),
    }
}

/// Binds a class to a reply: its exact final text, the assistant role, and the binding of the user
/// message it answers (corrective stage A1). Issued only when the backend has the whole reply as it
/// was streamed to the page, so a reply whose saved text changes later no longer checks out.
pub fn bind_reply(c: &Class, user: &Prov, text: &str) -> Prov {
    // A reply is memory-derived exactly when the message it answers was.
    bind(c, "a2", &user.k, &[&user.m, text])
}

fn bind(c: &Class, role: &str, k: &str, rest: &[&str]) -> Prov {
    let (cl, d, s) = c.parts();
    let mut parts = vec![role, cl, d, s];
    // Bindings made before Stage 3 (no tag) are unchanged.
    if !k.is_empty() {
        parts.extend_from_slice(&["k", k]);
    }
    parts.extend_from_slice(rest);
    let m = key().map(|key| mac128(key, &parts)).unwrap_or_default();
    Prov { c: cl.into(), d: d.into(), s: s.into(), k: k.into(), m }
}

/// The class a turn's provenance claims, if its binding checks out (a reply against the user
/// message before it).
fn verified(t: &Turn, last_user: Option<&Prov>) -> Option<Class> {
    let p = t.prov.as_ref().filter(|p| p.well_formed())?;
    key()?;
    let class = match p.c.as_str() {
        "n" => Class::None,
        "d" => Class::Doc(p.d.clone()),
        "s" => Class::Sel(p.d.clone(), p.s.clone()),
        _ => Class::Wide,
    };
    let expect = match t.role {
        Role::User => Some(bind_user_mem(&class, &p.k, &t.text)),
        Role::Assistant => last_user.map(|u| bind_reply(&class, u, &t.text)),
    };
    (expect.as_ref() == Some(p)).then_some(class)
}

/// The class of each turn, checked: a user message by its text, a reply by the message before it.
/// Anything that doesn't check out is Wide.
pub fn classes(turns: &[Turn]) -> Vec<Class> {
    let mut out = Vec::with_capacity(turns.len());
    let mut last_user: Option<Prov> = None;
    for t in turns {
        let c = match verified(t, last_user.as_ref()) {
            // v2.4.0 Stage 3: memory-derived material never goes with a web search.
            Some(_) if t.prov.as_ref().is_some_and(|p| !p.k.is_empty()) => Class::Wide,
            Some(c) => c,
            None => Class::Wide,
        };
        if t.role == Role::User {
            last_user = t.prov.clone().filter(|_| c != Class::Wide);
        }
        out.push(c);
    }
    out
}

/// What a web search request sends: the newest allowed run of earlier turns (bounded), then the
/// message just typed (the last turn, always). Returns the turns and how many earlier ones went.
pub fn web_turns(turns: &[Turn], now: &Class) -> (Vec<Turn>, usize) {
    let Some((last, earlier)) = turns.split_last() else { return (Vec::new(), 0) };
    let cls = classes(earlier);
    let mut keep: Vec<Turn> = Vec::new();
    let mut bytes = 0usize;
    for (t, c) in earlier.iter().zip(cls.iter()).rev() {
        if t.text.trim().is_empty() {
            continue;
        }
        if !c.allowed_with(now) || keep.len() >= WEB_TURNS || bytes + t.text.len() > WEB_TEXT_BYTES {
            break;
        }
        bytes += t.text.len();
        keep.push(t.clone());
    }
    // A reply without the message it answers is left out (the run starts with a user message).
    while keep.last().is_some_and(|t| t.role != Role::User) {
        keep.pop();
    }
    keep.reverse();
    let n = keep.len();
    keep.push(last.clone());
    (keep, n)
}

/// Codex Stage 3 finding 1: the key a memory-derived turn is recorded under in the memory ledger
/// (memory::ledger), independent of the provenance the turn carries. A user message is keyed by
/// its conversation and text. Codex Stage 3 re-review 3: a reply by its conversation, the message
/// it answers (`answered`, "" before any) and its own text, so the same reply text elsewhere is
/// never taken for it. "" without the binding key.
pub fn turn_key(conv: &str, t: &Turn, answered: &str) -> String {
    let Some(k) = key() else { return String::new() };
    match t.role {
        Role::User => mac128(k, &["mt1", "u", conv, &t.text]),
        Role::Assistant => mac128(k, &["mt2", "a", conv, answered, &t.text]),
    }
}

/// The ledger key of a conversation that has had a memory-derived exchange. "" without the key.
pub fn conv_key(conv: &str) -> String {
    key().map(|k| mac128(k, &["mt1", "c", conv])).unwrap_or_default()
}

/// What the memory ledger knows about a conversation: whether it has had a memory-derived
/// exchange, and the association tag each recorded turn came from.
pub trait MemoryKnown {
    fn marked(&self) -> bool;
    /// `answered`: the text of the user message a reply answers ("" before any; unused for a
    /// user message).
    fn tag_of(&self, t: &Turn, answered: &str) -> Option<String>;
}

/// v2.4.0 Stage 3 (ordinary Send, Regenerate, and Web with `active` ""): the earlier turns that
/// may be sent with the memory file whose tag is `active` ("" = memory off, no file, or a web
/// search). Codex Stage 3 finding 1: the boundary doesn't depend on the provenance a turn carries.
/// A turn is restricted when
/// - the ledger recorded it as memory-derived (whatever its provenance says now), unless its tag
///   is the active one;
/// - its provenance claims memory and doesn't check out, or names another tag;
/// - its conversation has had a memory-derived exchange and its provenance is missing or doesn't
///   check out (stripped or altered: fail closed).
/// A restricted turn takes its whole exchange (the user message and every reply to it) out.
/// History written before Stage 3 in a conversation never used with memory is sent as before.
/// Returns the turns kept, how many were left out, and whether a kept one is memory-derived.
pub fn memory_turns(earlier: &[Turn], active: &str, known: &dyn MemoryKnown) -> (Vec<Turn>, usize, bool) {
    let marked = known.marked();
    // Pass 1: each turn's verdict (restricted or not, memory-derived or not).
    let mut verdict = Vec::with_capacity(earlier.len());
    let mut last_user: Option<Prov> = None;
    let mut answered = "";
    for t in earlier {
        let ok = verified(t, last_user.as_ref()).is_some();
        let claimed = t.prov.as_ref().filter(|p| !p.k.is_empty()).map(|p| p.k.clone());
        let recorded = known.tag_of(t, answered);
        let derived = recorded.is_some() || claimed.is_some();
        let mut restricted = false;
        if let Some(tag) = &recorded {
            restricted |= active.is_empty() || tag != active;
        }
        if let Some(k) = &claimed {
            restricted |= active.is_empty() || k != active || !ok;
        }
        if marked && !ok {
            restricted = true;
        }
        if t.role == Role::User {
            last_user = t.prov.clone();
            answered = &t.text;
        }
        verdict.push((restricted, derived));
    }
    // Pass 2: whole exchanges. Replies before the first user message form their own exchange.
    let mut out = Vec::with_capacity(earlier.len());
    let (mut omitted, mut derived) = (0, false);
    let mut i = 0;
    while i < earlier.len() {
        let mut j = i + 1;
        while j < earlier.len() && earlier[j].role != Role::User {
            j += 1;
        }
        if verdict[i..j].iter().any(|v| v.0) {
            omitted += j - i;
        } else {
            derived |= verdict[i..j].iter().any(|v| v.1);
            out.extend_from_slice(&earlier[i..j]);
        }
        i = j;
    }
    (out, omitted, derived)
}

/// The class of a request's message and reply: what it attaches, joined with every earlier turn sent.
pub fn request_class(own: Class, sent_earlier: &[Turn]) -> Class {
    classes(sent_earlier).iter().fold(own, |acc, c| acc.join(c))
}

#[cfg(test)]
pub(crate) fn with_key<R>(f: impl FnOnce() -> R) -> R {
    // The key comes from the data folder of the first test that asks; any folder works.
    let _ = key();
    f()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(kind: &str, part: &str, r: &str) -> ItemIn {
        ItemIn { kind: kind.into(), part: part.into(), reference: r.into(), text: "t".into(), ..Default::default() }
    }
    fn sc(mode: &str, doc: &str) -> Scope {
        Scope { mode: mode.into(), doc: doc.into(), ..Scope::default() }
    }
    struct Known(bool, Vec<(String, String)>);
    impl MemoryKnown for Known {
        fn marked(&self) -> bool {
            self.0
        }
        fn tag_of(&self, t: &Turn, answered: &str) -> Option<String> {
            let key = turn_key("c1", t, answered);
            self.1.iter().find(|(k, _)| *k == key).map(|(_, v)| v.clone())
        }
    }

    fn turn(role: Role, text: &str, prov: Option<Prov>) -> Turn {
        Turn { role, text: text.into(), web: false, prov }
    }

    #[test]
    fn each_scope_accepts_only_its_own_items_and_web_only_the_compatible_ones() {
        let doc = item("editor", "document", "doc1");
        let sel = item("editor", "selection", "doc1");
        let vault = item("vault", "", "v1");
        for web in [false, true] {
            assert!(check(&sc("none", ""), &[], web).is_ok());
            assert!(check(&sc("none", ""), &[doc.clone()], web).is_err());
            assert!(check(&sc("document", "doc1"), &[doc.clone()], web).is_ok());
            assert!(check(&sc("document", "doc2"), &[doc.clone()], web).is_err(), "another tab than the one pinned");
            assert!(check(&sc("document", "doc1"), &[sel.clone()], web).is_err());
            assert!(check(&sc("document", "doc1"), &[doc.clone(), doc.clone()], web).is_err());
            assert!(check(&sc("document", "doc1"), &[vault.clone()], web).is_err());
            assert!(check(&sc("selection", "doc1"), &[sel.clone()], web).is_ok());
            assert!(check(&sc("selection", "doc1"), &[doc.clone()], web).is_err(), "a whole document under selection only");
            assert!(check(&sc("selection", "doc1"), &[], web).is_err());
            let mut marked = sel.clone();
            marked.sel = Some([0, 1]);
            assert!(check(&sc("selection", "doc1"), &[marked], web).is_err());
            assert!(check(&sc("bogus", ""), &[], web).is_err());
        }
        assert!(check(&sc("tabs", ""), &[doc.clone(), item("editor", "document", "doc2")], false).is_ok());
        assert!(check(&sc("tabs", ""), &[doc.clone(), doc.clone()], false).is_err());
        assert!(check(&sc("tabs", ""), &[doc.clone()], true).unwrap_err().contains("unavailable with this context"));
        assert!(check(&sc("vaultFiles", ""), &[vault.clone()], false).is_ok());
        assert!(check(&sc("vaultFiles", ""), &[doc.clone()], false).is_err());
        assert!(check(&sc("vaultSearch", ""), &[], true).is_err());
        assert!(check(&sc("vaultSearch", ""), &[vault], true).is_err());
    }

    #[test]
    fn classes_join_to_what_a_reply_could_contain() {
        let a = || Class::Doc("a".into());
        let b = || Class::Doc("b".into());
        let s1 = || Class::Sel("a".into(), "1".into());
        let s2 = || Class::Sel("a".into(), "2".into());
        assert_eq!(Class::None.join(&a()), a());
        assert_eq!(a().join(&s1()), a());
        assert_eq!(s1().join(&s1()), s1());
        assert_eq!(s1().join(&s2()), a());
        assert_eq!(a().join(&b()), Class::Wide);
        assert_eq!(Class::None.join(&Class::Wide), Class::Wide);
        // Allowed with a web search.
        assert!(Class::None.allowed_with(&Class::None) && Class::None.allowed_with(&a()) && Class::None.allowed_with(&s1()));
        assert!(!a().allowed_with(&Class::None) && !s1().allowed_with(&Class::None));
        assert!(a().allowed_with(&a()) && s1().allowed_with(&a()) && !b().allowed_with(&a()));
        assert!(s1().allowed_with(&s1()) && !s2().allowed_with(&s1()) && !a().allowed_with(&s1()), "selection only: no whole-document turns, no other selection");
        assert!(!Class::Wide.allowed_with(&a()) && !Class::Wide.allowed_with(&Class::None));
    }

    #[test]
    fn web_history_keeps_the_newest_allowed_run_and_always_the_new_message() {
        super::super::secrets::tests::with_data_dir(|_| {
            with_key(|| {
                let n = Class::None;
                let d = Class::Doc(doc_key("", "doc1"));
                let u = |text: &str, c: &Class| turn(Role::User, text, Some(bind_user(c, text)));
                let a = |text: &str, c: &Class, q: &Turn| turn(Role::Assistant, text, Some(bind_reply(c, q.prov.as_ref().unwrap(), text)));
                let q0 = turn(Role::User, "LEGACY-SENTINEL question", None);
                let r0 = turn(Role::Assistant, "LEGACY-SENTINEL answer", None);
                let q1 = u("VAULT-SENTINEL question", &Class::Wide);
                let r1 = a("VAULT-SENTINEL answer", &Class::Wide, &q1);
                let q2 = u("What is the weather like in Reykjavik just now?", &n);
                let r2 = a("Reykjavik is foggy and about 1 C.", &n, &q2);
                let q3 = u("What about tomorrow morning?", &n);
                let all = vec![q0, r0, q1, r1, q2.clone(), r2.clone(), q3.clone()];
                let (t, k) = web_turns(&all, &n);
                assert_eq!(k, 2);
                assert_eq!(t.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), [q2.text.as_str(), r2.text.as_str(), q3.text.as_str()]);
                // A changed text, a class moved to another message, a reply bound to another question.
                let mut forged = q2.clone();
                forged.text = "VAULT-SENTINEL swapped in".into();
                assert_eq!(web_turns(&[forged, r2.clone(), q3.clone()], &n).1, 0);
                let moved = turn(Role::User, "DOC-SENTINEL", q2.prov.clone());
                assert_eq!(web_turns(&[moved, q3.clone()], &n).1, 0);
                let other = u("another question", &n);
                let stray = turn(Role::Assistant, "stray", r2.prov.clone());
                assert_eq!(web_turns(&[other.clone(), stray, q3.clone()], &n).1, 0, "the reply belongs to q2");
                // Document turns go only with that document; None never takes them.
                let qd = u("Summarise this document.", &d);
                let rd = a("DOC-SENTINEL summary", &d, &qd);
                assert_eq!(web_turns(&[qd.clone(), rd.clone(), q3.clone()], &d).1, 2);
                assert_eq!(web_turns(&[qd.clone(), rd.clone(), q3.clone()], &n).1, 0);
                assert_eq!(web_turns(&[qd.clone(), rd.clone(), q3.clone()], &Class::Doc(doc_key("", "doc2"))).1, 0);
                // Bounded.
                let mut long = Vec::new();
                for i in 0..20 {
                    let q = u(&format!("q{i}"), &n);
                    let r = a(&format!("r{i}"), &n, &q);
                    long.push(q);
                    long.push(r);
                }
                long.push(q3.clone());
                assert_eq!(web_turns(&long, &n).1, WEB_TURNS);
                // Inheritance: after a Vault turn, a None message's reply is wide.
                let joined = request_class(Class::None, &[q1_like(&u), q2.clone()]);
                assert_eq!(joined, Class::Wide);
                assert_eq!(request_class(Class::None, &[q2, r2]), Class::None);
            })
        });
    }

    #[test]
    fn a_reply_is_bound_to_its_exact_final_text_and_both_caps_hold() {
        super::super::secrets::tests::with_data_dir(|_| {
            with_key(|| {
                let n = Class::None;
                let u = |text: &str| turn(Role::User, text, Some(bind_user(&n, text)));
                let a = |text: &str, q: &Turn| turn(Role::Assistant, text, Some(bind_reply(&n, q.prov.as_ref().unwrap(), text)));
                let q = u("What is the weather like in Reykjavik just now?");
                let r = a("Reykjavik is foggy and about 1 C.", &q);
                let next = u("What about tomorrow morning?");
                assert_eq!(web_turns(&[q.clone(), r.clone(), next.clone()], &n).1, 2);
                // Saved text changed, metadata and the question unchanged: the reply (and so the
                // run) is left out; the new message still goes.
                let mut changed = r.clone();
                changed.text = "CHANGED-SENTINEL pasted from the Vault".into();
                let (t, k) = web_turns(&[q.clone(), changed, next.clone()], &n);
                assert_eq!(k, 0);
                assert_eq!(t.len(), 1);
                assert_eq!(t[0].text, next.text);
                // An it10 binding (role "a", anchored to the question only) no longer checks out.
                let legacy = turn(Role::Assistant, &r.text, Some(bind(&n, "a", "", &[&q.prov.as_ref().unwrap().m])));
                assert_eq!(web_turns(&[q.clone(), legacy, next.clone()], &n).1, 0);
                // Missing binding (a stopped or failed reply gets none).
                assert_eq!(web_turns(&[q.clone(), turn(Role::Assistant, &r.text, None), next.clone()], &n).1, 0);
                // Turn cap: 16 earlier messages at most.
                let mut many = Vec::new();
                for i in 0..12 {
                    let q = u(&format!("q{i}"));
                    many.push(a(&format!("r{i}"), &q));
                    many.insert(many.len() - 1, q);
                }
                many.push(next.clone());
                assert_eq!(web_turns(&many, &n).1, 16);
                assert_eq!(WEB_TURNS, 16);
                // Byte cap on its own (few turns, multibyte text): 4 turns of 3000 bytes each.
                let big = "\u{00E9}".repeat(1500); // 2 bytes each
                assert_eq!(big.len(), 3000);
                let mut heavy = Vec::new();
                for _ in 0..2 {
                    let q = u(&big);
                    heavy.push(q.clone());
                    heavy.push(a(&big, &q));
                }
                heavy.push(next.clone());
                let (t, k) = web_turns(&heavy, &n);
                assert_eq!(k, 2, "8 KB holds two 3000-byte turns, not three");
                assert!(t[..k].iter().map(|t| t.text.len()).sum::<usize>() <= WEB_TEXT_BYTES);
            })
        });
    }

    #[test]
    fn a_web_attachment_must_be_the_one_prepared() {
        super::super::secrets::tests::with_data_dir(|_| {
            with_key(|| {
                let it = |text: &str| ItemIn { kind: "editor".into(), part: "document".into(), reference: "doc1".into(), text: text.into(), ..Default::default() };
                let comp = |items: &[ItemIn]| context::compose(items, 65536).read_only();
                let s = sc("document", "doc1");
                let shown = comp(&[it("PREVIEWED text")]);
                let f = |c: &'static str, m: &'static str, sc: &'static Scope, co: &'static context::Composition| PrepFor { window: "main", conv: c, draft: "d1", policy: 7, scope: sc, provider: "openai", model: m, comp: co, memory: "", alias: "" };
                let s: &'static Scope = Box::leak(Box::new(s));
                let shown: &'static context::Composition = Box::leak(Box::new(shown));
                let now = 1_800_000_000_000u64;
                let h = prep_seal(&f("c1", "m1", s, shown), now);
                assert!(h.starts_with("p1."));
                assert!(prep_check(Some(&h), &f("c1", "m1", s, shown), now + 1000).is_ok());
                // Altered text under the same tab id, an extra attachment, nothing prepared.
                let altered: &'static context::Composition = Box::leak(Box::new(comp(&[it("ALTERED text")])));
                assert!(prep_check(Some(&h), &f("c1", "m1", s, altered), now).is_err());
                let extra: &'static context::Composition = Box::leak(Box::new(comp(&[it("PREVIEWED text"), ItemIn { reference: "doc2".into(), ..it("x") }])));
                assert!(prep_check(Some(&h), &f("c1", "m1", s, extra), now).is_err());
                assert!(prep_check(None, &f("c1", "m1", s, shown), now).is_err());
                assert!(prep_check(Some(""), &f("c1", "m1", s, shown), now).is_err());
                // Another conversation, model, scope; a forged or expired handle.
                assert!(prep_check(Some(&h), &f("c2", "m1", s, shown), now).is_err());
                assert!(prep_check(Some(&h), &f("c1", "m2", s, shown), now).is_err());
                let other: &'static Scope = Box::leak(Box::new(sc("selection", "doc1")));
                assert!(prep_check(Some(&h), &f("c1", "m1", other, shown), now).is_err());
                let forged = format!("p1.{}.{}", now, "0".repeat(32));
                assert!(prep_check(Some(&forged), &f("c1", "m1", s, shown), now).is_err());
                let late = prep_check(Some(&h), &f("c1", "m1", s, shown), now + PREP_TTL_MS + 1).unwrap_err();
                assert!(late.contains("expired"));
                let moved = h.replacen(&now.to_string(), &(now + 5).to_string(), 1);
                assert!(prep_check(Some(&moved), &f("c1", "m1", s, shown), now + 10).is_err(), "the time is sealed too");
                // v2.4.0 Stage 1: another draft or another settings revision is not the one prepared.
                let g = |draft: &'static str, policy: u64| PrepFor { window: "main", conv: "c1", draft, policy, scope: s, provider: "openai", model: "m1", comp: shown, memory: "", alias: "" };
                assert!(prep_check(Some(&h), &g("d1", 7), now).is_ok());
                assert!(prep_check(Some(&h), &g("d2", 7), now).is_err());
                assert!(prep_check(Some(&h), &g("d1", 8), now).is_err());
                let w = PrepFor { window: "vault-1", ..g("d1", 7) };
                assert!(prep_check(Some(&h), &w, now).is_err());
            })
        });
    }

    #[test]
    fn a_draft_admits_one_request_whatever_seals_it_was_given() {
        let mut l = PrepLedger::default();
        let now = 10_000_000u64;
        let a = draft_key("main", "c1", "dA1");
        // Two seals issued for the same draft (sequential submission): the first is admitted, the
        // second refused, and the consumed draft gets no new seal either.
        let s1 = l.seal_unless_consumed(&a, now, |t| format!("p1.{t}.x"));
        let s2 = l.seal_unless_consumed(&a, now + 5, |t| format!("p1.{t}.y"));
        assert!(s1.is_ok() && s2.is_ok() && s1 != s2);
        let first: Result<u32, String> = l.admit(Some(&a), now + 10, || Ok(1));
        assert_eq!(first, Ok(1));
        let second: Result<u32, String> = l.admit(Some(&a), now + 20, || Ok(2));
        assert_eq!(second, Err(PREP_USED.to_string()));
        assert_eq!(l.seal_unless_consumed(&a, now + 30, |t| format!("p1.{t}.z")), Err(PREP_USED.to_string()));
        // The same draft id in another conversation or window is another draft.
        assert!(!l.consumed(&draft_key("main", "c2", "dA1"), now + 30));
        assert!(!l.consumed(&draft_key("other", "c1", "dA1"), now + 30));
        // A refused start consumes nothing: the draft can be sent again.
        let b = draft_key("main", "c1", "dB1");
        let refused: Result<u32, String> = l.admit(Some(&b), now + 40, || Err("Too many replies".to_string()));
        assert!(refused.is_err());
        let retried: Result<u32, String> = l.admit(Some(&b), now + 50, || Ok(3));
        assert_eq!(retried, Ok(3));
        // None attaches nothing and consumes nothing.
        let none: Result<u32, String> = l.admit(None, now + 60, || Ok(4));
        assert_eq!(none, Ok(4));
        assert_eq!(l.len(), 2);
        // Kept while any seal issued for the draft (all at or before now + 10) could still pass
        // prep_check's expiry ...
        let edge = now + 10 + PREP_TTL_MS + 120_000;
        let reopened: Result<u32, String> = l.admit(Some(&a), edge, || Ok(5));
        assert_eq!(reopened, Err(PREP_USED.to_string()));
        // ... and forgotten only after that, when every one of them has expired.
        let gone = edge + 1;
        assert!(gone - (now + 5) > PREP_TTL_MS);
        assert!(!l.consumed(&a, gone));
        assert_eq!(l.len(), 1);
    }

    #[test]
    fn concurrent_submissions_of_two_seals_for_one_draft_admit_exactly_one() {
        use std::sync::{Arc, Barrier, Mutex};
        let ledger = Arc::new(Mutex::new(PrepLedger::default()));
        let admitted = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let gate = Arc::new(Barrier::new(16));
        let key = draft_key("main", "c1", "dC1");
        let hs: Vec<_> = (0..16)
            .map(|_| {
                let (ledger, admitted, gate, key) = (ledger.clone(), admitted.clone(), gate.clone(), key.clone());
                std::thread::spawn(move || {
                    gate.wait();
                    let r: Result<(), String> = ledger.lock().unwrap().admit(Some(&key), 5_000, || {
                        admitted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                        Ok(())
                    });
                    r.is_ok()
                })
            })
            .collect();
        let oks = hs.into_iter().map(|h| h.join().unwrap()).filter(|ok| *ok).count();
        assert_eq!(oks, 1);
        assert_eq!(admitted.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn an_explicit_combination_is_checked_exactly() {
        let ed = |r: &str, part: &str| ItemIn { kind: "editor".into(), part: part.into(), reference: r.into(), text: "t".into(), ..Default::default() };
        let va = |r: &str| ItemIn { kind: "vault".into(), reference: r.into(), ..Default::default() };
        let m = sc("mixed", "doc1");
        // Selection plus an open tab plus a Vault file: allowed.
        assert!(check(&m, &[ed("doc1", "selection"), ed("doc2", "document"), va("v1")], false).is_ok());
        // Current document with its selection marked, plus another tab.
        let marked = ItemIn { sel: Some([0, 1]), ..ed("doc1", "document") };
        assert!(check(&m, &[marked.clone(), ed("doc3", "document")], false).is_ok());
        // Never with a web search; never empty; never the same tab twice; one selection at most,
        // and only of the scope's document; nothing but editor and Vault items; at most 8.
        assert_eq!(check(&m, &[ed("doc1", "selection")], true).unwrap_err(), WEB_CONTEXT);
        assert!(check(&m, &[], false).is_err());
        assert!(check(&m, &[ed("doc2", "document"), ed("doc2", "document")], false).is_err());
        assert!(check(&m, &[ed("doc1", "selection"), ItemIn { sel: Some([0, 1]), ..ed("doc2", "document") }], false).is_err());
        assert!(check(&m, &[ed("doc2", "selection")], false).is_err());
        assert!(check(&m, &[ItemIn { kind: "web".into(), ..va("v") }], false).is_err());
        let many: Vec<ItemIn> = (0..9).map(|i| va(&format!("v{i}"))).collect();
        assert!(check(&m, &many, false).is_err());
        assert!(check(&m, &many[..8], false).is_ok());
        assert!(!web_allowed("mixed"));
    }

    #[test]
    fn memory_derived_turns_replay_only_with_their_file_and_never_with_web() {
        super::super::secrets::tests::with_data_dir(|_| {
            let k = mem_tag("0123456789abcdef0123456789abcdef");
            let other = mem_tag("fedcba9876543210fedcba9876543210");
            assert_eq!(k.len(), 16);
            assert_ne!(k, other);
            assert!(mem_tag("").is_empty());
            // An exchange derived from memory, one ordinary exchange, one legacy (no provenance).
            let mu = bind_user_mem(&Class::Wide, &k, "what do I like?");
            let mr = bind_reply(&Class::Wide, &mu, "MEMREPLY-SENTINEL");
            assert_eq!(mr.k, k, "a reply inherits the tag of the message it answers");
            let ou = bind_user(&Class::None, "hello");
            let or = bind_reply(&Class::None, &ou, "hi");
            assert!(ou.k.is_empty() && or.k.is_empty());
            let turns = vec![
                turn(Role::User, "legacy", None),
                turn(Role::Assistant, "legacy reply", None),
                turn(Role::User, "what do I like?", Some(mu.clone())),
                turn(Role::Assistant, "MEMREPLY-SENTINEL", Some(mr.clone())),
                turn(Role::User, "hello", Some(ou.clone())),
                turn(Role::Assistant, "hi", Some(or.clone())),
            ];
            // Same file, memory on: everything kept, and the request is memory-derived.
            let none = Known(false, Vec::new());
            let (kept, n, d) = memory_turns(&turns, &k, &none);
            assert_eq!((kept.len(), n, d), (6, 0, true));
            // Memory off, or another file: the derived exchange is left out, the rest kept.
            for active in ["", other.as_str()] {
                let (kept, n, d) = memory_turns(&turns, active, &none);
                assert_eq!((kept.len(), n, d), (4, 2, false));
                assert!(kept.iter().all(|t| !t.text.contains("MEMREPLY-SENTINEL") && t.text != "what do I like?"));
            }
            // A forged tag (binding doesn't check out) is never replayed.
            let forged = Prov { k: k.clone(), ..ou.clone() };
            let (kept, n, _) = memory_turns(&[turn(Role::User, "hello", Some(forged.clone())), turn(Role::Assistant, "hi", Some(or.clone()))], &k, &none);
            assert_eq!((kept.len(), n), (0, 2));
            // Codex Stage 3 finding 1: the ledger, not the turn's provenance, decides. Recorded:
            // the derived message and its reply (and an inherited later exchange).
            let iu = bind_user_mem(&Class::None, &k, "and then?");
            let ir = bind_reply(&Class::None, &iu, "INHERITED-SENTINEL");
            let mut all = turns.clone();
            all.push(turn(Role::User, "and then?", Some(iu)));
            all.push(turn(Role::Assistant, "INHERITED-SENTINEL", Some(ir)));
            let ledger = Known(true, vec![(turn_key("c1", &all[2], ""), k.clone()), (turn_key("c1", &all[3], &all[2].text), k.clone()), (turn_key("c1", &all[6], ""), k.clone()), (turn_key("c1", &all[7], &all[6].text), k.clone())]);
            let strip = |t: &Turn| Turn { prov: None, ..t.clone() };
            let alter = |t: &Turn| Turn { prov: t.prov.clone().map(|p| Prov { k: String::new(), c: "n".into(), ..p }), ..t.clone() };
            for change in [&strip as &dyn Fn(&Turn) -> Turn, &alter] {
                let tampered: Vec<Turn> = all.iter().enumerate().map(|(i, t)| if [2, 3, 6, 7].contains(&i) { change(t) } else { t.clone() }).collect();
                for active in ["", other.as_str()] {
                    let (kept, n, d) = memory_turns(&tampered, active, &ledger);
                    assert!(!d && kept.iter().all(|t| !t.text.contains("SENTINEL") && t.text != "what do I like?" && t.text != "and then?"), "{kept:?}");
                    // The legacy exchange in a memory conversation has no provenance: it is left
                    // out too (fail closed); the verified ordinary exchange stays.
                    assert_eq!((kept.len(), n), (2, 6));
                    assert_eq!(kept[0].text, "hello");
                }
                // Even with the recorded file active, tampered provenance is never trusted.
                let (kept, _, _) = memory_turns(&tampered, &k, &ledger);
                assert_eq!(kept.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["hello", "hi"]);
            }
            // Intact, with the recorded file active: the derived exchanges go again.
            let (kept, n, d) = memory_turns(&all, &k, &ledger);
            assert!(d && n == 2 && kept.iter().any(|t| t.text.contains("INHERITED-SENTINEL")));
            // A conversation never used with memory keeps its legacy history as before.
            let (kept, n, _) = memory_turns(&turns[..2], "", &none);
            assert_eq!((kept.len(), n), (2, 0));
            // Stripping the tag breaks the binding: the turn reads as unverifiable (Wide).
            let stripped = Prov { k: String::new(), ..mu.clone() };
            assert_eq!(classes(&[turn(Role::User, "what do I like?", Some(stripped))])[0], Class::Wide);
            // Never with a web search: a derived turn is Wide, so web_turns stops before it.
            let cls = classes(&turns);
            assert_eq!(cls[2], Class::Wide);
            assert_eq!(cls[3], Class::Wide);
            assert_eq!(cls[4], Class::None);
            let mut with_new = turns.clone();
            with_new.push(turn(Role::User, "now", None));
            let (sent, _) = web_turns(&with_new, &Class::None);
            assert!(sent.iter().all(|t| !t.text.contains("MEMREPLY-SENTINEL") && t.text != "what do I like?"));
            // A malformed tag fails well-formedness.
            assert!(!Prov { k: "zz".into(), ..mu.clone() }.well_formed());
            // Bindings without a tag are unchanged from before Stage 3.
            assert_eq!(bind_user(&Class::None, "x"), bind_user_mem(&Class::None, "", "x"));
        });
    }

    fn q1_like(u: &dyn Fn(&str, &Class) -> Turn) -> Turn {
        u("from the Vault", &Class::Wide)
    }
}
