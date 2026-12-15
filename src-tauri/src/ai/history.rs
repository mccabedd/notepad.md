//! Chat history (Stage 2): a versioned, bounded file in the app's data folder (`ai-history.json`),
//! outside every Vault and outside GitHub Sync.
//!
//! - Only the visible transcript is kept: each message's text, role, time and how it ended
//!   (complete, incomplete, cancelled, error and the error's code), plus the conversation's title,
//!   times, provider and model. No key, setting, document text or request body.
//! - History off: nothing is written. What was saved before stays on disk, hidden, until cleared.
//! - Writes are atomic (a temporary file, then a rename) and serialised by one lock that is never
//!   held during a network request. A write that fails leaves the last good file and the last good
//!   state in memory.
//! - A file that can't be read (damaged, or from a newer version) is never overwritten: history is
//!   read-only and reports it until Clear all, which moves the file aside to
//!   `ai-history.damaged.json` and starts empty.
//! - Retention (Settings) is applied when the file is read and whenever it is written.
//! - Bounds: conversations, messages per conversation, message size, title length, file size.
//! - A conversation deleted (or cleared) in this session can't be brought back by a late write.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use serde::{Deserialize, Serialize};

use super::chat::Role;

pub const VERSION: u32 = 1;
pub const MAX_CONVERSATIONS: usize = 500;
pub const MAX_MESSAGES: usize = 400;
pub const MAX_MESSAGE_CHARS: usize = 256 * 1024;
pub const MAX_TITLE_CHARS: usize = 120;
/// The title made from the first message is cut to this.
const AUTO_TITLE_CHARS: usize = 60;
pub const MAX_FILE_BYTES: u64 = 32 * 1024 * 1024;
const MAX_ID_LEN: usize = 64;
const DAY_MS: u64 = 86_400_000;

pub const STATES: [&str; 4] = ["complete", "incomplete", "cancelled", "error"];

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Message {
    pub id: String,
    pub role: Role,
    pub text: String,
    /// Unix milliseconds.
    pub at: u64,
    /// "complete", "incomplete", "cancelled" or "error".
    pub state: String,
    /// The error's code when `state` is "error" or "incomplete".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The model that wrote an assistant message.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// How the reply finished ("stop", "length", "content_filter", "other").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finish: Option<String>,
    /// The sources attached to a user message, or cited by a reply (Stage 3). Never their text:
    /// only what is needed to name them and find them again.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sources: Vec<SourceMeta>,
    /// Stage 5: a web search message, or a reply written with web search.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub web_search: bool,
    /// The web pages such a reply cites: number, address, title, host. Checked again when loaded.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub web: Vec<WebMeta>,
    /// v2.3.0: a reply refused because its model's price isn't known, with the exact provider and
    /// model the request used, so "Enter prices" opens that pair's rates. Kept only when it is
    /// valid as a whole; a doubtful pair is dropped, never shortened, so it can't name other rates.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refused: Option<Refused>,
    /// v2.3.0 Stage 2 (006): what a web search reply came to (`search::OUTCOMES`). Older records
    /// have none, and are never shown as if a search had run.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_outcome: Option<String>,
    /// The searches the stream showed had started (at most 99).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_searches: Option<u32>,
    /// v2.3.0 Stage C: what the message could be derived from, bound to it (see scope.rs). Kept
    /// only when well formed; it is checked again whenever it is used.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prov: Option<super::scope::Prov>,
    /// A web search message: how many earlier messages went with it (at most 99).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_history: Option<u32>,
    /// v2.4.1: a user message sent with a Keyword Alias: what was typed. `text` stays what was
    /// sent (the expansion), which every replay, comparison and Regenerate uses. Present only
    /// when the two differ; an older record has none and is read exactly as before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub typed_text: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Refused {
    /// "price" (the only reason recorded).
    pub reason: String,
    pub provider: String,
    pub model: String,
}

/// A refused pair is usable only if it names a priced provider and a plain model ID.
fn refused_is_valid(r: &Refused) -> bool {
    r.reason == "price"
        && matches!(super::endpoint::Provider::from_id(&r.provider), Some(p) if p != super::endpoint::Provider::Compatible)
        && super::providers::id_is_valid(&r.model)
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WebMeta {
    pub n: u32,
    pub url: String,
    pub title: String,
    pub host: String,
}

/// Keeps only web sources whose address passes the checks, numbered 1..50 and unique.
fn sanitize_web(v: &mut Vec<WebMeta>) {
    let mut seen = std::collections::HashSet::new();
    v.retain_mut(|w| match super::search::safe_url(&w.url) {
        Some(u) if (1..=super::search::MAX_CITATIONS as u32).contains(&w.n) && seen.insert(w.n) => {
            w.host = super::search::host_of(&u);
            w.url = u;
            w.title = super::search::clean_title(&w.title);
            if w.title.is_empty() {
                w.title = w.host.clone();
            }
            true
        }
        _ => false,
    });
    v.truncate(super::search::MAX_CITATIONS);
}

/// A source kept with a message: its label ("S1"...), what it was, and how to find it again.
/// A Vault source keeps the Vault folder's identity, its relative path and the file's identity,
/// all checked again before it is opened. An editor source keeps its tab and, if saved, its path
/// and the file's identity when sent.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SourceMeta {
    pub label: String,
    /// "vault" or "editor".
    pub kind: String,
    pub name: String,
    pub folder: String,
    /// "excerpt", "selection" or "document".
    pub part: String,
    pub unsaved: bool,
    pub hidden: bool,
    pub truncated: bool,
    pub bytes: u64,
    /// v2.4.0 Stage 2: an excerpt from a Vault search that stopped before every note was read.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub partial: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub vault: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub rel: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub fid: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub doc: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub path: String,
    /// v2.4.0 Stage 3: from the memory file (labels only: excerpt text is never stored).
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub memory: bool,
    /// Codex Stage 3 finding 2: the memory association the excerpt came from (scope::mem_tag,
    /// 16 hex), so an old citation never opens a file chosen later. Never a path.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub memory_tag: String,
}

pub const MAX_SOURCES_PER_MESSAGE: usize = 8;

/// Brings a message's sources within bounds; drops any that can't be right.
fn sanitize_sources(v: &mut Vec<SourceMeta>) {
    v.retain(|s| {
        let n = s.label.strip_prefix('S').unwrap_or("");
        (s.kind == "vault" || s.kind == "editor" || s.kind == "memory") && !n.is_empty() && n.len() <= 2 && n.chars().all(|c| c.is_ascii_digit())
    });
    v.truncate(MAX_SOURCES_PER_MESSAGE);
    for s in v.iter_mut() {
        cut_chars(&mut s.name, 200);
        cut_chars(&mut s.folder, 1000);
        if !["excerpt", "selection", "document"].contains(&s.part.as_str()) {
            s.part = "document".into();
        }
        cut_chars(&mut s.vault, 2000);
        cut_chars(&mut s.rel, 2000);
        if s.fid.len() > 32 || !s.fid.chars().all(|c| c.is_ascii_hexdigit()) {
            s.fid.clear();
        }
        if s.doc.len() > 40 || !s.doc.chars().all(|c| c.is_ascii_alphanumeric()) {
            s.doc.clear();
        }
        cut_chars(&mut s.path, 2000);
        if s.memory_tag.len() != 16 || !s.memory_tag.bytes().all(|b| b.is_ascii_hexdigit()) || !(s.memory || s.kind == "memory") {
            s.memory_tag.clear();
        }
        if s.memory && s.kind == "editor" {
            // The memory file attached as a document: no path or identity in history.
            s.doc.clear();
            s.path.clear();
            s.fid.clear();
        }
        if s.kind == "memory" {
            s.memory = true;
            s.part = "excerpt".into();
            s.doc.clear();
            s.path.clear();
            s.vault.clear();
            s.rel.clear();
            s.fid.clear();
        } else if s.kind == "vault" {
            s.doc.clear();
            s.path.clear();
        } else {
            // A saved editor file keeps its identity, checked before a closed tab is reopened.
            s.vault.clear();
            s.rel.clear();
            if s.path.is_empty() {
                s.fid.clear();
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub id: String,
    #[serde(default)]
    pub title: String,
    pub created: u64,
    pub updated: u64,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub messages: Vec<Message>,
}

#[derive(Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Store {
    pub version: u32,
    pub conversations: Vec<Conversation>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pub id: String,
    pub title: String,
    pub created: u64,
    pub updated: u64,
    pub model: String,
    pub message_count: usize,
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

pub fn id_is_valid(id: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_ID_LEN && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// A title: control characters gone, white space collapsed, at most `max` characters ("…" when cut).
pub fn clean_title(s: &str, max: usize) -> String {
    let words: Vec<&str> = s.split(|c: char| c.is_whitespace() || c.is_control()).filter(|w| !w.is_empty()).collect();
    let t = words.join(" ");
    if t.chars().count() > max {
        let mut cut: String = t.chars().take(max.saturating_sub(1)).collect();
        cut = cut.trim_end().to_string();
        cut.push('…');
        cut
    } else {
        t
    }
}

/// The title a conversation gets from its first message of the user's.
pub fn auto_title(c: &Conversation) -> String {
    let first = c.messages.iter().find(|m| m.role == Role::User && !m.text.trim().is_empty());
    match first {
        Some(m) => {
            // Markdown marks say nothing in a title: those at the start of lines, and emphasis and code marks.
            // v2.4.1: what was typed, for a message sent through a Keyword Alias.
            let plain: String = m.typed_text.as_deref().unwrap_or(&m.text).lines().map(|l| l.trim_start_matches(['#', '>', '-', '*', ' '])).collect::<Vec<_>>().join(" ").replace(['*', '`'], "");
            let t = clean_title(&plain, AUTO_TITLE_CHARS);
            if t.is_empty() {
                "New conversation".into()
            } else {
                t
            }
        }
        None => "New conversation".into(),
    }
}

fn cut_chars(s: &mut String, max: usize) {
    if let Some((i, _)) = s.char_indices().nth(max) {
        s.truncate(i);
    }
}

/// Checks a conversation from the page and brings it within bounds. Err: not acceptable at all.
pub fn sanitize(mut c: Conversation) -> Result<Conversation, &'static str> {
    if !id_is_valid(&c.id) {
        return Err("Unknown conversation.");
    }
    c.title = clean_title(&c.title, MAX_TITLE_CHARS);
    cut_chars(&mut c.provider, 40);
    cut_chars(&mut c.model, 200);
    if c.messages.len() > MAX_MESSAGES {
        let extra = c.messages.len() - MAX_MESSAGES;
        c.messages.drain(..extra);
    }
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(c.messages.len());
    for mut m in c.messages {
        if !id_is_valid(&m.id) || !seen.insert(m.id.clone()) {
            continue;
        }
        if !STATES.contains(&m.state.as_str()) {
            m.state = "complete".into();
        }
        cut_chars(&mut m.text, MAX_MESSAGE_CHARS);
        if let Some(e) = &mut m.error {
            e.retain(|ch| ch.is_ascii_alphanumeric() || ch == '_');
            cut_chars(e, 40);
        }
        if let Some(x) = &mut m.model {
            cut_chars(x, 200);
        }
        if let Some(f) = &mut m.finish {
            if !["stop", "length", "content_filter", "other"].contains(&f.as_str()) {
                m.finish = None;
            }
        }
        if m.refused.as_ref().is_some_and(|r| m.role != Role::Assistant || m.state != "error" || !refused_is_valid(r)) {
            m.refused = None;
        }
        sanitize_sources(&mut m.sources);
        sanitize_web(&mut m.web);
        if m.role == Role::User {
            m.web.clear();
        }
        if m.web_outcome.as_deref().is_some_and(|o| m.role != Role::Assistant || !m.web_search || !super::search::OUTCOMES.contains(&o)) {
            m.web_outcome = None;
        }
        if m.role != Role::Assistant || !m.web_search {
            m.web_searches = None;
        }
        if let Some(n) = &mut m.web_searches {
            *n = (*n).min(99);
        }
        if m.prov.as_ref().is_some_and(|p| !p.well_formed()) {
            m.prov = None;
        }
        if m.role != Role::User || !m.web_search {
            m.web_history = None;
        }
        if let Some(n) = &mut m.web_history {
            *n = (*n).min(99);
        }
        if let Some(t) = &mut m.typed_text {
            cut_chars(t, MAX_MESSAGE_CHARS);
        }
        if m.role != Role::User || m.typed_text.as_deref().is_some_and(|t| t.is_empty() || t == m.text) {
            m.typed_text = None;
        }
        out.push(m);
    }
    c.messages = out;
    Ok(c)
}

/// Drops conversations older than the retention (0 = keep) and those past the bounds (oldest first).
pub fn apply_bounds(s: &mut Store, retention_days: u32, now: u64) {
    if retention_days > 0 {
        let cutoff = now.saturating_sub(retention_days as u64 * DAY_MS);
        s.conversations.retain(|c| c.updated >= cutoff);
    }
    s.conversations.sort_by(|a, b| b.updated.cmp(&a.updated).then_with(|| a.id.cmp(&b.id)));
    s.conversations.truncate(MAX_CONVERSATIONS);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Problem {
    /// The file isn't valid history (or is too large).
    Damaged,
    /// The file was written by a newer version of notepad.md.
    Newer,
}

/// Reads the file: Ok(empty) when there is none.
pub fn read(path: &Path, retention_days: u32, now: u64) -> Result<Store, Problem> {
    let meta = match std::fs::metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Store { version: VERSION, conversations: vec![] }),
        Err(_) => return Err(Problem::Damaged),
    };
    if meta.len() > MAX_FILE_BYTES {
        return Err(Problem::Damaged);
    }
    let bytes = std::fs::read(path).map_err(|_| Problem::Damaged)?;
    // A byte order mark (an editor may add one) is not damage.
    let body = bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(&bytes);
    let v: serde_json::Value = serde_json::from_slice(body).map_err(|_| Problem::Damaged)?;
    match v.get("version").and_then(serde_json::Value::as_u64) {
        Some(n) if n == VERSION as u64 => {}
        Some(n) if n > VERSION as u64 => return Err(Problem::Newer),
        _ => return Err(Problem::Damaged),
    }
    let raw: Store = serde_json::from_value(v).map_err(|_| Problem::Damaged)?;
    let mut s = Store { version: VERSION, conversations: Vec::new() };
    let mut ids = HashSet::new();
    for c in raw.conversations {
        if let Ok(c) = sanitize(c) {
            if ids.insert(c.id.clone()) {
                s.conversations.push(c);
            }
        }
    }
    apply_bounds(&mut s, retention_days, now);
    Ok(s)
}

/// Writes the file atomically.
pub fn write(path: &Path, s: &Store) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|_| "The history folder couldn't be created.".to_string())?;
    }
    let bytes = serde_json::to_vec(s).map_err(|_| "The history couldn't be saved.".to_string())?;
    crate::fileio::save_file(path, &bytes).map_err(|_| "The history couldn't be saved.".to_string())
}

/// The conversation as Markdown, for export.
pub fn to_markdown(c: &Conversation) -> String {
    let mut out = format!("# {}\n\n", if c.title.is_empty() { "Conversation" } else { &c.title });
    for m in &c.messages {
        match m.role {
            Role::User => out.push_str("## You\n\n"),
            Role::Assistant => match &m.model {
                Some(model) if !model.is_empty() => out.push_str(&format!("## Assistant ({})\n\n", model)),
                _ => out.push_str("## Assistant\n\n"),
            },
        }
        match m.typed_text.as_deref() {
            // v2.4.1: what was typed, then what was sent in its place.
            Some(t) if m.role == Role::User => {
                out.push_str(t.trim_end());
                out.push_str("\n\n_Sent with a Keyword Alias as:_\n\n");
                for l in m.text.trim_end().lines() {
                    out.push_str(if l.is_empty() { ">" } else { "> " });
                    out.push_str(l);
                    out.push('\n');
                }
            }
            _ => {
                out.push_str(m.text.trim_end());
                out.push('\n');
            }
        }
        if !m.sources.is_empty() {
            let names: Vec<String> = m
                .sources
                .iter()
                .map(|s| if s.folder.is_empty() { format!("[{}] {}", s.label, s.name) } else { format!("[{}] {} ({})", s.label, s.name, s.folder) })
                .collect();
            out.push_str(&format!("\n_Sources: {}_\n", names.join("; ")));
        }
        if !m.web.is_empty() {
            out.push_str("\nWeb sources:\n\n");
            for w in &m.web {
                // The title is page text: kept out of the link's syntax.
                let title = w.title.replace(['[', ']', '<', '>'], " ");
                out.push_str(&format!("- [W{}] {} <{}>\n", w.n, title.trim(), w.url));
            }
        }
        match m.state.as_str() {
            "incomplete" => out.push_str("\n_(incomplete)_\n"),
            "cancelled" => out.push_str("\n_(stopped)_\n"),
            "error" => out.push_str("\n_(failed)_\n"),
            _ => {}
        }
        out.push('\n');
    }
    out
}

/* ---------------- the store in memory ---------------- */

pub struct Hist {
    path: Option<PathBuf>,
    /// None: not read yet.
    loaded: Option<Result<Store, Problem>>,
    /// Ids deleted (or cleared) in this session.
    deleted: HashSet<String>,
}

impl Hist {
    pub fn new(path: Option<PathBuf>) -> Self {
        Hist { path, loaded: None, deleted: HashSet::new() }
    }

    fn ensure(&mut self, retention_days: u32) -> Result<&mut Store, Problem> {
        if self.loaded.is_none() {
            self.loaded = Some(match &self.path {
                Some(p) => read(p, retention_days, now_ms()),
                None => Err(Problem::Damaged),
            });
        }
        match self.loaded.as_mut().unwrap() {
            Ok(s) => {
                apply_bounds(s, retention_days, now_ms());
                Ok(s)
            }
            Err(p) => Err(*p),
        }
    }

    /// The problem with the file, if any.
    #[cfg(test)]
    pub fn problem(&mut self, retention_days: u32) -> Option<Problem> {
        self.ensure(retention_days).err()
    }

    pub fn list(&mut self, retention_days: u32, query: &str) -> Result<Vec<Summary>, Problem> {
        let s = self.ensure(retention_days)?;
        let q = query.trim().to_lowercase();
        Ok(s.conversations
            .iter()
            .filter(|c| q.is_empty() || c.title.to_lowercase().contains(&q) || c.messages.iter().any(|m| m.text.to_lowercase().contains(&q) || m.typed_text.as_deref().is_some_and(|t| t.to_lowercase().contains(&q))))
            .map(|c| Summary {
                id: c.id.clone(),
                title: c.title.clone(),
                created: c.created,
                updated: c.updated,
                model: c.model.clone(),
                message_count: c.messages.len(),
            })
            .collect())
    }

    pub fn count(&mut self, retention_days: u32) -> usize {
        self.ensure(retention_days).map(|s| s.conversations.len()).unwrap_or(0)
    }

    pub fn get(&mut self, retention_days: u32, id: &str) -> Result<Option<Conversation>, Problem> {
        Ok(self.ensure(retention_days)?.conversations.iter().find(|c| c.id == id).cloned())
    }

    /// Applies `change` to a copy; writes it; keeps it only if the write worked.
    fn change(&mut self, retention_days: u32, change: impl FnOnce(&mut Store) -> bool) -> Result<bool, String> {
        let path = self.path.clone().ok_or("The history can't be saved (no data folder).")?;
        let s = self.ensure(retention_days).map_err(problem_message)?;
        let mut next = Store { version: VERSION, conversations: s.conversations.clone() };
        if !change(&mut next) {
            return Ok(false);
        }
        apply_bounds(&mut next, retention_days, now_ms());
        write(&path, &next)?;
        *s = next;
        Ok(true)
    }

    /// Saves a conversation (new or changed). The title is kept if it has one, else made from the
    /// first message. Returns false when it wasn't saved because it was deleted in this session.
    pub fn put(&mut self, retention_days: u32, c: Conversation) -> Result<Option<String>, String> {
        let mut c = sanitize(c).map_err(str::to_string)?;
        if self.deleted.contains(&c.id) {
            return Ok(None);
        }
        let mut title = String::new();
        self.change(retention_days, |s| {
            match s.conversations.iter_mut().find(|x| x.id == c.id) {
                Some(old) => {
                    c.title = if old.title.is_empty() { auto_title(&c) } else { old.title.clone() };
                    c.created = old.created;
                    title = c.title.clone();
                    *old = c;
                }
                None => {
                    c.title = auto_title(&c);
                    title = c.title.clone();
                    s.conversations.push(c);
                }
            }
            true
        })?;
        Ok(Some(title))
    }

    pub fn rename(&mut self, retention_days: u32, id: &str, title: &str) -> Result<String, String> {
        let t = clean_title(title, MAX_TITLE_CHARS);
        if t.is_empty() {
            return Err("Enter a name.".into());
        }
        let found = self.change(retention_days, |s| match s.conversations.iter_mut().find(|c| c.id == id) {
            Some(c) => {
                c.title = t.clone();
                true
            }
            None => false,
        })?;
        if found {
            Ok(t)
        } else {
            Err("The conversation wasn't found.".into())
        }
    }

    pub fn delete(&mut self, retention_days: u32, id: &str) -> Result<(), String> {
        self.deleted.insert(id.to_string());
        self.change(retention_days, |s| {
            let before = s.conversations.len();
            s.conversations.retain(|c| c.id != id);
            s.conversations.len() != before
        })?;
        Ok(())
    }

    /// Deletes all history. A file that couldn't be read is moved aside, not deleted.
    pub fn clear(&mut self) -> Result<(), String> {
        let path = self.path.clone().ok_or("No data folder.")?;
        if let Some(Ok(s)) = &self.loaded {
            self.deleted.extend(s.conversations.iter().map(|c| c.id.clone()));
        }
        let damaged = path.with_file_name("ai-history.damaged.json");
        match &self.loaded {
            Some(Err(_)) => {
                if path.exists() {
                    let _ = std::fs::remove_file(&damaged);
                    std::fs::rename(&path, &damaged).map_err(|_| "The damaged history file couldn't be moved aside.".to_string())?;
                }
            }
            _ => {
                if path.exists() {
                    std::fs::remove_file(&path).map_err(|_| "The history file couldn't be deleted.".to_string())?;
                }
                let _ = std::fs::remove_file(&damaged);
            }
        }
        self.loaded = Some(Ok(Store { version: VERSION, conversations: vec![] }));
        Ok(())
    }
}

pub fn problem_message(p: Problem) -> String {
    match p {
        Problem::Damaged => "The chat history file couldn't be read, so history is read-only. Clear history to start again (the damaged file is kept as ai-history.damaged.json).".into(),
        Problem::Newer => "The chat history was saved by a newer version of notepad.md, so it isn't changed here.".into(),
    }
}

/// The app's history (in the data folder).
pub fn global() -> &'static Mutex<Hist> {
    static H: OnceLock<Mutex<Hist>> = OnceLock::new();
    H.get_or_init(|| Mutex::new(Hist::new(crate::instance::data_dir().map(|d| d.join("ai-history.json")))))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir() -> PathBuf {
        let d = std::env::temp_dir().join(format!("nmd-hist-{}-{}", std::process::id(), now_ms() ^ rand_u64()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn rand_u64() -> u64 {
        use std::hash::{BuildHasher, Hasher};
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u64(1);
        h.finish()
    }

    fn msg(id: &str, role: Role, text: &str) -> Message {
        Message { id: id.into(), role, text: text.into(), at: now_ms(), state: "complete".into(), error: None, model: None, finish: None, sources: vec![], web_search: false, web: vec![], refused: None, web_outcome: None, web_searches: None, prov: None, web_history: None, typed_text: None }
    }

    /// v2.4.1: what was typed is kept beside the text sent, only on a user message and only when
    /// it differs; an older record without it reads as before.
    #[test]
    fn typed_text_is_kept_only_where_it_means_something() {
        let mut c = conv("c-typed", now_ms(), "x");
        let mut u = msg("u1", Role::User, "Summarize: notes");
        u.typed_text = Some("tldr notes".into());
        let mut same = msg("u2", Role::User, "plain");
        same.typed_text = Some("plain".into());
        let mut a = msg("a1", Role::Assistant, "reply");
        a.typed_text = Some("tldr".into());
        let mut big = msg("u3", Role::User, "Expanded");
        big.typed_text = Some("é".repeat(MAX_MESSAGE_CHARS + 3));
        c.messages = vec![u, same, a, big];
        let got = sanitize(c).unwrap();
        assert_eq!(got.messages[0].typed_text.as_deref(), Some("tldr notes"));
        assert_eq!(got.messages[0].text, "Summarize: notes");
        assert_eq!(got.messages[1].typed_text, None);
        assert_eq!(got.messages[2].typed_text, None);
        assert_eq!(got.messages[3].typed_text.as_ref().unwrap().chars().count(), MAX_MESSAGE_CHARS);
        let old: Message = serde_json::from_str(r#"{"id":"m1","role":"user","text":"t","at":1,"state":"complete"}"#).unwrap();
        assert_eq!(old.typed_text, None);
        assert!(!serde_json::to_string(&old).unwrap().contains("typedText"));
    }

    fn conv(id: &str, updated: u64, first: &str) -> Conversation {
        Conversation {
            id: id.into(),
            title: String::new(),
            created: updated,
            updated,
            provider: "openai".into(),
            model: "m".into(),
            messages: vec![msg("m1", Role::User, first), msg("m2", Role::Assistant, "reply")],
        }
    }

    #[test]
    fn sources_keep_only_safe_metadata_never_text() {
        let mut srcs = vec![serde_json::json!({"label":"S1","kind":"vault","name":"plan.md","folder":"Projects","part":"excerpt","bytes":10,
            "vault":"vault-key","rel":"Projects|plan.md","fid":"00ab","doc":"doc3","path":"C:|x.md","text":"SECRET BODY","ref":"v1"})];
        srcs.push(serde_json::json!({"label":"S2","kind":"editor","name":"Untitled","part":"selection","unsaved":true,"doc":"doc7","vault":"x","rel":"y","fid":"ff","text":"SECRET 2"}));
        srcs.push(serde_json::json!({"label":"S3","kind":"vault","name":"bad id","fid":"zz-not-hex","doc":"../x"}));
        srcs.push(serde_json::json!({"label":"X1","kind":"vault","name":"bad label"}));
        srcs.push(serde_json::json!({"label":"S4","kind":"shell","name":"bad kind"}));
        srcs.push(serde_json::json!({"label":"S5","kind":"editor","name":"odd part","part":"<script>","path":"C:|saved.md","fid":"0a1b"}));
        for i in 6..20 {
            srcs.push(serde_json::json!({"label":format!("S{i}"),"kind":"editor","name":"n"}));
        }
        let raw = serde_json::json!({"id":"c1","title":"","created":1,"updated":1,"provider":"openai","model":"m","messages":[
            {"id":"m1","role":"user","text":"q","at":1,"state":"complete","sources":srcs},
            {"id":"m2","role":"assistant","text":"a [S1]","at":2,"state":"complete"}]});
        let c = sanitize(serde_json::from_value(raw).unwrap()).unwrap();
        let s = &c.messages[0].sources;
        assert_eq!(s.len(), MAX_SOURCES_PER_MESSAGE);
        assert_eq!(s.iter().map(|x| x.label.as_str()).collect::<Vec<_>>()[..4], ["S1", "S2", "S3", "S5"]);
        assert_eq!((s[0].rel.as_str(), s[0].fid.as_str(), s[0].doc.as_str(), s[0].path.as_str()), ("Projects|plan.md", "00ab", "", ""));
        assert_eq!((s[1].doc.as_str(), s[1].vault.as_str(), s[1].rel.as_str(), s[1].fid.as_str(), s[1].unsaved), ("doc7", "", "", "", true));
        assert_eq!((s[2].fid.as_str(), s[2].doc.as_str()), ("", ""));
        assert_eq!(s[3].part, "document");
        // A saved editor source keeps its path and identity.
        assert_eq!((s[3].path.as_str(), s[3].fid.as_str()), ("C:|saved.md", "0a1b"));
        let out = serde_json::to_string(&c).unwrap();
        assert!(!out.contains("SECRET") && !out.contains("\"ref\""), "{out}");
        assert!(c.messages[1].sources.is_empty() && !out.contains("\"sources\":[]"));
        assert!(to_markdown(&c).contains("_Sources: [S1] plan.md (Projects);"));
    }

    #[test]
    fn auto_title_drops_emphasis_and_code_marks_and_a_bom_is_not_damage() {
        assert_eq!(auto_title(&conv("c", 1, "Remember the **giraffe** and `code` *now*")), "Remember the giraffe and code now");
        assert_eq!(auto_title(&conv("c", 1, "** `` **")), "New conversation");
        let d = dir();
        let p = d.join("ai-history.json");
        let mut body = b"\xEF\xBB\xBF".to_vec();
        body.extend_from_slice(br#"{"version":1,"conversations":[]}"#);
        std::fs::write(&p, &body).unwrap();
        let mut h = Hist::new(Some(p.clone()));
        assert_eq!(h.list(0, "").unwrap(), vec![]);
        assert_eq!(h.problem(0), None);
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn put_get_list_restart_and_titles() {
        let d = dir();
        let p = d.join("ai-history.json");
        let mut h = Hist::new(Some(p.clone()));
        assert_eq!(h.list(0, "").unwrap(), vec![]);
        assert!(!p.exists(), "reading doesn't create the file");
        let t = h.put(0, conv("c1", now_ms(), "  # Résumé of   the\tplan 日本語 🎉\nline two")).unwrap();
        assert_eq!(t.as_deref(), Some("Résumé of the plan 日本語 🎉 line two"));
        let long = "word ".repeat(40);
        let t = h.put(0, conv("c2", now_ms() + 1, &long)).unwrap().unwrap();
        assert!(t.chars().count() <= 60 && t.ends_with('…'));
        // The title stays when the conversation changes; a rename sticks.
        h.rename(0, "c1", "  My\nname  ").unwrap();
        let mut c = h.get(0, "c1").unwrap().unwrap();
        c.messages.push(msg("m3", Role::User, "more"));
        h.put(0, c).unwrap();
        // Restart: a new store reads the file.
        let mut h2 = Hist::new(Some(p.clone()));
        let l = h2.list(0, "").unwrap();
        assert_eq!(l.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(), vec!["c2", "c1"], "newest first");
        let c1 = h2.get(0, "c1").unwrap().unwrap();
        assert_eq!((c1.title.as_str(), c1.messages.len()), ("My name", 3));
        // Search: title and text, any case, Unicode.
        assert_eq!(h2.list(0, "MY NAME").unwrap().len(), 1);
        assert_eq!(h2.list(0, "日本語").unwrap().len(), 1);
        assert_eq!(h2.list(0, "reply").unwrap().len(), 2);
        assert_eq!(h2.list(0, "nothing-like-this").unwrap().len(), 0);
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn delete_is_final_and_clear_removes_everything() {
        let d = dir();
        let p = d.join("ai-history.json");
        let mut h = Hist::new(Some(p.clone()));
        h.put(0, conv("a", now_ms(), "x")).unwrap();
        h.put(0, conv("b", now_ms(), "y")).unwrap();
        h.delete(0, "a").unwrap();
        // A late write from a request that was still running doesn't bring it back.
        assert_eq!(h.put(0, conv("a", now_ms(), "x")).unwrap(), None);
        assert!(h.get(0, "a").unwrap().is_none());
        assert_eq!(Hist::new(Some(p.clone())).count(0), 1);
        h.clear().unwrap();
        assert!(!p.exists());
        assert_eq!(h.put(0, conv("b", now_ms(), "y")).unwrap(), None, "cleared ids stay gone");
        h.put(0, conv("c", now_ms(), "z")).unwrap();
        assert_eq!(Hist::new(Some(p)).count(0), 1);
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn damaged_and_newer_files_are_never_overwritten() {
        let d = dir();
        let p = d.join("ai-history.json");
        for (content, problem) in
            [("{not json", Problem::Damaged), (r#"{"version":9,"conversations":[]}"#, Problem::Newer), (r#"{"conversations":[]}"#, Problem::Damaged)]
        {
            std::fs::write(&p, content).unwrap();
            let mut h = Hist::new(Some(p.clone()));
            assert_eq!(h.list(0, ""), Err(problem));
            assert!(h.put(0, conv("a", now_ms(), "x")).is_err());
            assert!(h.delete(0, "a").is_err());
            assert_eq!(std::fs::read_to_string(&p).unwrap(), content, "the file is untouched");
        }
        // Clear moves the damaged file aside and starts empty.
        let mut h = Hist::new(Some(p.clone()));
        assert!(h.problem(0).is_some());
        h.clear().unwrap();
        assert!(!p.exists());
        assert!(d.join("ai-history.damaged.json").exists());
        assert!(h.problem(0).is_none());
        h.put(0, conv("n", now_ms(), "fresh")).unwrap();
        assert_eq!(Hist::new(Some(p.clone())).count(0), 1);
        // A bad conversation inside a good file is dropped, the rest kept.
        let good = serde_json::to_string(&conv("ok", now_ms(), "fine")).unwrap();
        std::fs::write(&p, format!(r#"{{"version":1,"conversations":[{good},{{"id":"bad id!","created":1,"updated":1}}]}}"#)).unwrap();
        assert_eq!(Hist::new(Some(p.clone())).list(0, "").unwrap().len(), 1);
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn a_failed_write_keeps_the_last_good_state() {
        let d = dir();
        let p = d.join("ai-history.json");
        let mut h = Hist::new(Some(p.clone()));
        h.put(0, conv("a", now_ms(), "x")).unwrap();
        let before = std::fs::read(&p).unwrap();
        // Make the target unwritable: a directory where the temp file or file should go.
        std::fs::remove_file(&p).unwrap();
        std::fs::create_dir(&p).unwrap();
        assert!(h.put(0, conv("b", now_ms(), "y")).is_err());
        assert!(h.get(0, "b").unwrap().is_none(), "memory isn't ahead of the disk");
        std::fs::remove_dir(&p).unwrap();
        std::fs::write(&p, &before).unwrap();
        assert_eq!(Hist::new(Some(p)).count(0), 1);
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn retention_boundaries() {
        let now = 1_000 * DAY_MS;
        let mut s =
            Store { version: 1, conversations: vec![conv("old", now - 7 * DAY_MS - 1, "a"), conv("edge", now - 7 * DAY_MS, "b"), conv("new", now, "c")] };
        apply_bounds(&mut s, 7, now);
        assert_eq!(s.conversations.iter().map(|c| c.id.as_str()).collect::<Vec<_>>(), vec!["new", "edge"]);
        apply_bounds(&mut s, 0, now + 10_000 * DAY_MS);
        assert_eq!(s.conversations.len(), 2, "0 keeps everything");
        // At load: the file keeps them until the next write; the list doesn't show them.
        let d = dir();
        let p = d.join("ai-history.json");
        let real_now = now_ms();
        write(&p, &Store { version: 1, conversations: vec![conv("x", real_now - 40 * DAY_MS, "a"), conv("y", real_now, "b")] }).unwrap();
        let mut h = Hist::new(Some(p.clone()));
        assert_eq!(h.list(30, "").unwrap().len(), 1);
        h.put(30, conv("z", real_now, "c")).unwrap();
        assert_eq!(Hist::new(Some(p.clone())).count(0), 2, "the write applied retention");
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn bounds_hold_for_large_histories() {
        let d = dir();
        let p = d.join("ai-history.json");
        let mut h = Hist::new(Some(p.clone()));
        let base = now_ms();
        let mut s = Store { version: 1, conversations: vec![] };
        for i in 0..(MAX_CONVERSATIONS + 30) {
            s.conversations.push(conv(&format!("c{i}"), base - i as u64, "q"));
        }
        write(&p, &s).unwrap();
        assert_eq!(h.count(0), MAX_CONVERSATIONS);
        assert!(h.get(0, "c0").unwrap().is_some() && h.get(0, &format!("c{}", MAX_CONVERSATIONS + 1)).unwrap().is_none(), "the oldest go");
        // Messages per conversation and message size.
        let mut c = conv("big", base + 1, "q");
        c.messages = (0..(MAX_MESSAGES + 10)).map(|i| msg(&format!("m{i}"), Role::User, "t")).collect();
        c.messages.push(msg("huge", Role::Assistant, &"é".repeat(MAX_MESSAGE_CHARS + 5)));
        c.messages.push(Message { state: "weird".into(), error: Some("rate_limited<script>".into()), ..msg("odd", Role::Assistant, "x") });
        h.put(0, c).unwrap();
        let got = h.get(0, "big").unwrap().unwrap();
        assert_eq!(got.messages.len(), MAX_MESSAGES);
        let huge = got.messages.iter().find(|m| m.id == "huge").unwrap();
        assert_eq!(huge.text.chars().count(), MAX_MESSAGE_CHARS);
        let odd = got.messages.iter().find(|m| m.id == "odd").unwrap();
        assert_eq!((odd.state.as_str(), odd.error.as_deref()), ("complete", Some("rate_limitedscript")));
        assert!(std::fs::metadata(&p).unwrap().len() < MAX_FILE_BYTES);
        assert!(sanitize(conv("bad/id", 1, "x")).is_err());
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn markdown_export() {
        let mut c = conv("e", 1, "Question **bold**");
        c.title = "Trip — 東京".into();
        c.messages[1].model = Some("gpt-x".into());
        c.messages.push(Message { state: "incomplete".into(), ..msg("m3", Role::Assistant, "half an ans") });
        let md = to_markdown(&c);
        assert!(md.starts_with("# Trip — 東京\n\n## You\n\nQuestion **bold**\n\n## Assistant (gpt-x)\n\nreply\n\n"));
        assert!(md.contains("## Assistant\n\nhalf an ans\n\n_(incomplete)_\n"));
        // v2.4.1: an aliased message: typed, then sent; the title is made from what was typed.
        let mut a = conv("ka", 1, "Summarize this in three bullets:\n\nnotes");
        a.messages[0].typed_text = Some("tldr notes".into());
        let md = to_markdown(&a);
        assert!(md.contains("## You\n\ntldr notes\n\n_Sent with a Keyword Alias as:_\n\n> Summarize this in three bullets:\n>\n> notes\n\n## Assistant"), "{md}");
        assert_eq!(auto_title(&a), "tldr notes");
    }

    /// v2.3.0 Stage 2 (006): a web outcome is kept only on a web reply and only when known; an
    /// older record has none (so it is never shown as if a search had run).
    #[test]
    fn web_outcome_is_kept_only_when_valid() {
        let mut c = conv("w1", 1, "x");
        let o = |s: &str| Some(s.to_string());
        c.messages.push(Message { web_search: true, ..msg("q", Role::User, "q") });
        c.messages.push(Message { web_search: true, web_outcome: o("not_invoked"), web_searches: Some(0), ..msg("a1", Role::Assistant, "x") });
        c.messages.push(Message { web_search: true, web_outcome: o("searched<script>"), web_searches: Some(500), ..msg("a2", Role::Assistant, "x") });
        c.messages.push(Message { web_search: false, web_outcome: o("cited"), web_searches: Some(1), ..msg("a3", Role::Assistant, "x") });
        c.messages.push(Message { web_search: true, web_outcome: o("cited"), web_searches: Some(1), ..msg("u2", Role::User, "x") });
        c.messages.push(Message { web_search: true, ..msg("old", Role::Assistant, "x") });
        let got = sanitize(c).unwrap();
        let f = |id: &str| got.messages.iter().find(|m| m.id == id).map(|m| (m.web_outcome.clone(), m.web_searches)).unwrap();
        assert_eq!(f("a1"), (o("not_invoked"), Some(0)));
        assert_eq!(f("a2"), (None, Some(99)));
        assert_eq!(f("a3"), (None, None));
        assert_eq!(f("u2"), (None, None));
        assert_eq!(f("old"), (None, None));
    }

    #[test]
    fn refused_pair_is_kept_whole_or_dropped() {
        let pair = |provider: &str, model: &str| Some(Refused { reason: "price".into(), provider: provider.into(), model: model.into() });
        let err = |id: &str, r: Option<Refused>| Message { state: "error".into(), error: Some("price".into()), refused: r, ..msg(id, Role::Assistant, "") };
        let mut c = conv("rf", 1, "x");
        c.messages.push(err("ok", pair("openai", "gpt-6-luna")));
        c.messages.push(err("compat", pair("compatible", "m")));
        c.messages.push(err("badprov", pair("nope", "m")));
        c.messages.push(err("badmodel", pair("anthropic", "a b")));
        c.messages.push(err("long", pair("gemini", &"m".repeat(300))));
        c.messages.push(Message { refused: pair("openai", "gpt-x"), ..msg("done", Role::Assistant, "fine") });
        c.messages.push(Message { state: "error".into(), refused: pair("openai", "gpt-x"), ..msg("user", Role::User, "q") });
        let got = sanitize(c).unwrap();
        let r = |id: &str| got.messages.iter().find(|m| m.id == id).unwrap().refused.clone();
        assert_eq!(r("ok"), pair("openai", "gpt-6-luna"));
        for id in ["compat", "badprov", "badmodel", "long", "done", "user"] {
            assert_eq!(r(id), None, "{id}");
        }
        // An older record has no pair at all.
        let old: Message = serde_json::from_str(r#"{"id":"o","role":"assistant","text":"","at":1,"state":"error","error":"start"}"#).unwrap();
        assert_eq!(old.refused, None);
    }

    #[test]
    fn no_path_means_nothing_is_written() {
        let mut h = Hist::new(None);
        assert!(h.put(0, conv("a", 1, "x")).is_err());
    }
}
