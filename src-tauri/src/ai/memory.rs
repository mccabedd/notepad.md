//! v2.4.0 Stage 3: the AI memory file (MEM-01–08, MEM-11, INS-01–02, MIG-02).
//!
//! - **One file, chosen by the user.** Settings keeps only metadata: whether memory is used, the
//!   file's path, its identity (volume and file index, hex) when it was chosen or last saved by
//!   this app, and a random association id made at each choice. The file's text is never kept in
//!   the settings, the history or a log. Memory is off by default, also for older settings files.
//! - **Strict identity.** The file is read through a handle whose identity must be the one
//!   recorded: a file put in its place (moved, replaced, restored) is "replaced" and not read until
//!   the user chooses it again (a new association). Nothing next to it is ever looked at. The
//!   app's own Save replaces the file too, so a save through the editor records the new identity
//!   (`after_save`).
//! - **Bounded reading.** Saved contents only, at most MAX_FILE_BYTES (a larger file is refused
//!   with a status, never cut). Core (at most CORE_BYTES) goes with every message; up to
//!   MAX_EXTENDED Extended sections that share words with the message (EXCERPT_BYTES each). A file
//!   without Core or Extended headings gives up to MAX_EXTENDED sections or paragraphs that share
//!   words with the message, and no Core. Clipped text says so. There is no whole-file fallback and
//!   no cache: every preparation and every admission reads the file again.

use serde::{Deserialize, Serialize};

use super::context;
use crate::vault;

pub const MAX_FILE_BYTES: u64 = 256 * 1024;
pub const CORE_BYTES: usize = 2 * 1024;
pub const EXCERPT_BYTES: usize = 2 * 1024;
pub const MAX_EXTENDED: usize = 3;
pub const CLIP_MARK: &str = "\n[\u{2026} clipped]";

/// What the settings keep about the memory file (metadata only).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MemoryConfig {
    /// Memory is used with messages (off by default).
    pub enabled: bool,
    /// The file chosen ("" = none).
    pub path: String,
    /// Its identity when chosen, or when this app last saved it (hex).
    pub fid: String,
    /// A random id made at each choice: what earlier messages derived from it are bound to.
    pub assoc: String,
    /// The memory ledger's id (see `ledger`), made when a file is first chosen and kept through
    /// later choices, Clear and settings saves: the witness that this profile has used memory,
    /// so a ledger that is then missing, unreadable or replaced is not taken for a fresh one.
    pub ledger: String,
}

impl MemoryConfig {
    /// Stored values that can't be right are dropped (the file must be chosen again).
    pub fn sanitized(mut self) -> MemoryConfig {
        let hex = |s: &str, max: usize| !s.is_empty() && s.len() <= max && s.bytes().all(|b| b.is_ascii_hexdigit());
        let ok = !self.path.is_empty() && self.path.len() <= 2000 && std::path::Path::new(&self.path).is_absolute() && hex(&self.fid, 32) && hex(&self.assoc, 32);
        // The ledger witness outlives the file's settings (a malformed one is kept as a non-empty
        // marker, so a damaged value never reads as "memory never used").
        let ledger = match self.ledger.as_str() {
            "" => String::new(),
            l if hex(l, 32) => l.to_string(),
            _ => "0".repeat(32),
        };
        if !ok {
            self = MemoryConfig::default();
        }
        self.ledger = ledger;
        self
    }

    pub fn configured(&self) -> bool {
        !self.path.is_empty()
    }
}

/* ---------------- reading ---------------- */

/// Why the memory file can't be used now (shown in Settings and in the composer).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Problem {
    NotSet,
    Missing,
    Replaced,
    Unreadable,
    Oversized,
    NotText,
}

impl Problem {
    pub fn code(self) -> &'static str {
        match self {
            Problem::NotSet => "notSet",
            Problem::Missing => "missing",
            Problem::Replaced => "replaced",
            Problem::Unreadable => "unreadable",
            Problem::Oversized => "oversized",
            Problem::NotText => "notText",
        }
    }

    pub fn message(self) -> &'static str {
        match self {
            Problem::NotSet => "No memory file is chosen.",
            Problem::Missing => "The memory file is missing (moved, renamed or deleted). Choose it again.",
            Problem::Replaced => "The memory file was replaced by another file since it was chosen. Choose it again to use it.",
            Problem::Unreadable => "The memory file can't be read.",
            Problem::Oversized => "The memory file is larger than 256 KB, so it isn't used. Shorten it.",
            Problem::NotText => "The memory file isn't a text file.",
        }
    }
}

/// The saved file as read now.
pub struct Loaded {
    pub text: String,
    pub bytes: u64,
    /// Identity, content hash and association: what a preparation is bound to.
    pub stamp: String,
}

/// Reads the chosen file (saved contents) through a handle whose identity is the recorded one.
pub fn read(c: &MemoryConfig) -> Result<Loaded, Problem> {
    if !c.configured() {
        return Err(Problem::NotSet);
    }
    #[cfg(any(test, feature = "test-hooks"))]
    if vault::fault("memory-read-error").is_some() {
        return Err(Problem::Unreadable);
    }
    let f = match std::fs::File::open(&c.path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(Problem::Missing),
        Err(_) => return Err(Problem::Unreadable),
    };
    let meta = f.metadata().map_err(|_| Problem::Unreadable)?;
    if !meta.is_file() {
        return Err(Problem::Missing);
    }
    let id = vault::file_identity(&f);
    if id == 0 || format!("{id:x}") != c.fid.to_ascii_lowercase() {
        return Err(Problem::Replaced);
    }
    if meta.len() > MAX_FILE_BYTES {
        return Err(Problem::Oversized);
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    use std::io::Read;
    (&f).take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes).map_err(|_| Problem::Unreadable)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(Problem::Oversized);
    }
    let (text, _) = crate::fileio::decode(&bytes).map_err(|_| Problem::NotText)?;
    if text.contains('\0') {
        return Err(Problem::NotText);
    }
    let hash = context::sha256(&bytes).ok_or(Problem::Unreadable)?;
    let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
    Ok(Loaded { text, bytes: bytes.len() as u64, stamp: format!("{}:{}:{}", c.assoc, c.fid.to_ascii_lowercase(), hex) })
}

/// The identity of the file at `path` now (hex), if any.
pub fn identity_at(path: &str) -> Option<String> {
    context::saved_identity(path).map(|id| format!("{id:x}"))
}

/* ---------------- v2.4.0 Stage 4A: changes to the memory file ---------------- */

/// What a change to the memory file is bound to: the association it was allowed under, the file's
/// path (vault::key_of) and its identity when the message was sent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MemBind {
    pub assoc: String,
    pub key: String,
    pub fid: u128,
}

pub const NOT_WRITABLE: &str = "Your memory file can't be written now (it is read-only, or access to it is denied).";
pub const EDIT_WEB: &str = "A change to your memory file can't be asked for with a web search. Turn off Search the web.";
pub const EDIT_OFF: &str = "Memory is off, or no memory file is chosen: your memory file can't be changed now.";
pub const EDIT_TARGET: &str = "To change your memory file, open it in a tab and send the request from there, with only that file attached.";
/// The memory file's tab could not be bound for a change (no whole text, not the file the grant
/// names, or its file on disk can't be checked): refused at admission, before anything is sent.
pub const EDIT_UNUSABLE: &str = "Your memory file can't be changed from this tab now. Open it again from Settings > AI Assistant, then ask again.";

/// Whether the file at `path` can be opened for writing now (nothing is written; its time is
/// not changed). Test builds: the `memory-readonly` fault says no.
pub fn writable(path: &str) -> bool {
    #[cfg(any(test, feature = "test-hooks"))]
    if vault::fault("memory-readonly").is_some() {
        return false;
    }
    match std::fs::metadata(path) {
        Ok(m) if m.is_file() && !m.permissions().readonly() => std::fs::OpenOptions::new().write(true).open(path).is_ok(),
        _ => false,
    }
}

/// Whether a change bound to `b` may be applied to the tab holding `tab_path` now: memory on, the
/// same association, the configured file at the same path with the same identity, and writable.
/// Err: why not (for "Not applied: ...").
pub fn edit_bound(b: &MemBind, tab_path: &str) -> Result<(), &'static str> {
    edit_bound_with(&super::current().memory, b, tab_path)
}

/// `edit_bound` against the settings `cfg`.
pub fn edit_bound_with(cfg: &MemoryConfig, b: &MemBind, tab_path: &str) -> Result<(), &'static str> {
    if !cfg.enabled || !cfg.configured() {
        return Err("memory is off, or no memory file is chosen.");
    }
    if cfg.assoc != b.assoc {
        return Err("a different memory file was chosen since the message was sent.");
    }
    if vault::key_of(&cfg.path) != b.key || vault::key_of(tab_path) != b.key {
        return Err("the tab no longer holds your memory file.");
    }
    if context::saved_identity(&cfg.path) != Some(b.fid) {
        return Err("your memory file was renamed, replaced or removed since the message was sent.");
    }
    if !writable(&cfg.path) {
        return Err("your memory file can't be written now (it is read-only, or access to it is denied).");
    }
    Ok(())
}

/* ---------------- what counts as the memory file ---------------- */

/// The configured file, by path and identity: kept out of automatic Vault retrieval, and an
/// explicit attachment of it is memory (needs confirmation; never with a web search). Applies
/// whenever a file is chosen, memory on or off.
#[derive(Clone, Debug, Default)]
pub struct Alias {
    pub key: String,
    pub fids: Vec<String>,
}

impl Alias {
    pub fn of(c: &MemoryConfig) -> Alias {
        if !c.configured() {
            return Alias::default();
        }
        let mut fids = vec![c.fid.to_ascii_lowercase()];
        if let Some(now) = identity_at(&c.path) {
            if !fids.contains(&now) {
                fids.push(now);
            }
        }
        Alias { key: vault::key_of(&c.path), fids }
    }

    pub fn is_empty(&self) -> bool {
        self.key.is_empty()
    }

    /// `path` (as given) or `fid` (hex) is the memory file.
    pub fn matches(&self, path: &str, fid: &str) -> bool {
        if self.is_empty() {
            return false;
        }
        (!path.is_empty() && vault::key_of(path) == self.key) || (!fid.is_empty() && self.fids.iter().any(|f| f.eq_ignore_ascii_case(fid)))
    }
}

/* ---------------- Markdown structure ---------------- */

/// A section or paragraph that may be sent: where it is in the file and what it is called.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Chunk {
    /// "Core", "Extended › Projects", "Section: Travel", "Paragraph 3"...
    pub label: String,
    /// Core (always sent in a structured file) or not.
    pub core: bool,
    /// Its heading's text (ranked with more weight), "" for a paragraph.
    pub heading: String,
    pub text: String,
}

struct Heading {
    level: usize,
    text: String,
    /// Byte offset of its line, and of the line after it.
    start: usize,
    body: usize,
}

/// ATX headings outside front matter and fenced code.
fn headings(text: &str) -> (Vec<Heading>, usize) {
    let mut out = Vec::new();
    let mut pos = 0;
    let mut fence: Option<(char, usize)> = None;
    let mut front_end = 0;
    let mut first = true;
    let mut in_front = false;
    for line in text.split_inclusive('\n') {
        let start = pos;
        pos += line.len();
        let l = line.trim_end_matches(['\n', '\r']);
        if first {
            first = false;
            if l.trim_start_matches('\u{feff}') == "---" {
                in_front = true;
                continue;
            }
        }
        if in_front {
            if l == "---" || l == "..." {
                in_front = false;
                front_end = pos;
            }
            continue;
        }
        let t = l.trim_start_matches(' ');
        let indent = l.len() - t.len();
        if indent <= 3 {
            let ch = t.chars().next().unwrap_or(' ');
            if ch == '`' || ch == '~' {
                let n = t.chars().take_while(|&c| c == ch).count();
                if n >= 3 {
                    match fence {
                        None => {
                            fence = Some((ch, n));
                            continue;
                        }
                        Some((fc, fnum)) if fc == ch && n >= fnum && t[n..].trim().is_empty() => {
                            fence = None;
                            continue;
                        }
                        _ => {}
                    }
                }
            }
        }
        if fence.is_some() || indent > 3 {
            continue;
        }
        let level = t.chars().take_while(|&c| c == '#').count();
        if (1..=6).contains(&level) && (t.len() == level || t[level..].starts_with([' ', '\t'])) {
            let mut h = t[level..].trim();
            // A closing run of #s preceded by a space is not part of the text.
            let stripped = h.trim_end_matches('#');
            if stripped.len() < h.len() && (stripped.is_empty() || stripped.ends_with([' ', '\t'])) {
                h = stripped.trim_end();
            }
            out.push(Heading { level, text: h.to_string(), start, body: pos });
        }
    }
    // Front matter that never closes is not front matter.
    if in_front {
        return headings_without_front(text);
    }
    (out, front_end)
}

fn headings_without_front(text: &str) -> (Vec<Heading>, usize) {
    // Re-run with the first line hidden from the front-matter rule.
    let (mut hs, _) = headings(&format!("\n{text}"));
    for h in &mut hs {
        h.start -= 1;
        h.body -= 1;
    }
    (hs, 0)
}

fn kind_of(h: &str) -> Option<bool> {
    let k = h.trim().trim_end_matches(':').trim().to_lowercase();
    match k.as_str() {
        "core" | "core memory" => Some(true),
        "extended" | "extended memory" => Some(false),
        _ => None,
    }
}

fn nonblank(s: &str) -> bool {
    !s.trim().is_empty()
}

/// An Extended section (heading `i`, ending at `end`): its heading's own text, then every heading
/// inside it (its own text), labelled by its heading path. Never Core.
fn extended_into(text: &str, hs: &[Heading], i: usize, end: usize, out: &mut Vec<Chunk>) {
    let own_end = |k: usize| -> usize { hs.get(k + 1).map(|h| h.start).unwrap_or(text.len()).min(end) };
    let own = &text[hs[i].body..own_end(i)];
    if nonblank(own) {
        out.push(Chunk { label: "Extended".into(), core: false, heading: String::new(), text: own.trim_matches(['\n', '\r']).to_string() });
    }
    let mut path: Vec<(usize, String)> = Vec::new();
    let mut j = i + 1;
    while j < hs.len() && hs[j].start < end {
        while path.last().is_some_and(|(l, _)| *l >= hs[j].level) {
            path.pop();
        }
        path.push((hs[j].level, hs[j].text.clone()));
        let body = &text[hs[j].body..own_end(j)];
        if nonblank(body) {
            let names: Vec<&str> = path.iter().map(|(_, n)| n.as_str()).collect();
            out.push(Chunk {
                label: format!("Extended \u{203a} {}", names.join(" \u{203a} ")),
                core: false,
                heading: names.join(" "),
                text: text[hs[j].start..own_end(j)].trim_matches(['\n', '\r']).to_string(),
            });
        }
        j += 1;
    }
}

/// The file's chunks. Structured (some Core or Extended heading, any level, duplicates allowed):
/// Core chunks (each Core section whole) and Extended chunks (each heading's own text under an
/// Extended section, labelled by its heading path); an Extended heading inside Core is cut out of
/// Core and gated like any Extended section, and any other Core or Extended heading inside
/// another is just a subsection of it. Otherwise: each heading's own text, or with no headings, paragraphs.
pub fn chunks(text: &str) -> (bool, Vec<Chunk>) {
    let (hs, front_end) = headings(text);
    let end_of = |i: usize| -> usize {
        let lvl = hs[i].level;
        hs[i + 1..].iter().find(|h| h.level <= lvl).map(|h| h.start).unwrap_or(text.len())
    };
    let own_end = |i: usize| -> usize { hs.get(i + 1).map(|h| h.start).unwrap_or(text.len()) };
    let mut out = Vec::new();
    let mut structured = false;
    let mut i = 0;
    while i < hs.len() {
        let Some(core) = kind_of(&hs[i].text) else {
            i += 1;
            continue;
        };
        structured = true;
        let end = end_of(i);
        if core {
            // A Core section is sent whole, except an Extended section inside it (at any depth):
            // that is cut out of Core and, like any Extended section, sent only when it matches.
            let mut core_text = String::new();
            let mut nested = Vec::new();
            let mut from = hs[i].body;
            let mut j = i + 1;
            while j < hs.len() && hs[j].start < end {
                if kind_of(&hs[j].text) == Some(false) {
                    core_text.push_str(&text[from..hs[j].start]);
                    let e = end_of(j).min(end);
                    nested.push((j, e));
                    from = e;
                    while j < hs.len() && hs[j].start < e {
                        j += 1;
                    }
                    continue;
                }
                j += 1;
            }
            core_text.push_str(&text[from..end]);
            if nonblank(&core_text) {
                out.push(Chunk { label: "Core".into(), core: true, heading: String::new(), text: core_text.trim_matches(['\n', '\r']).to_string() });
            }
            for (j, e) in nested {
                extended_into(text, &hs, j, e, &mut out);
            }
        } else {
            extended_into(text, &hs, i, end, &mut out);
        }
        // Skip what this section contains.
        while i < hs.len() && hs[i].start < end {
            i += 1;
        }
    }
    if structured {
        return (true, out);
    }
    if !hs.is_empty() {
        let lead = &text[front_end..hs[0].start];
        if nonblank(lead) {
            out.push(Chunk { label: "Opening text".into(), core: false, heading: String::new(), text: lead.trim_matches(['\n', '\r']).to_string() });
        }
        for (i, h) in hs.iter().enumerate() {
            let body = &text[h.body..own_end(i)];
            if nonblank(body) {
                out.push(Chunk { label: format!("Section: {}", h.text), core: false, heading: h.text.clone(), text: text[h.start..own_end(i)].trim_matches(['\n', '\r']).to_string() });
            }
        }
        return (false, out);
    }
    // Paragraphs: blank-line separated, a fenced block kept whole.
    let body = &text[front_end..];
    let mut para = String::new();
    let mut fence: Option<(char, usize)> = None;
    let mut n = 0;
    let mut flush = |p: &mut String, out: &mut Vec<Chunk>| {
        if nonblank(p) {
            n += 1;
            out.push(Chunk { label: format!("Paragraph {n}"), core: false, heading: String::new(), text: p.trim_matches(['\n', '\r']).to_string() });
        }
        p.clear();
    };
    for line in body.split_inclusive('\n') {
        let t = line.trim();
        let ch = t.chars().next().unwrap_or(' ');
        if (ch == '`' || ch == '~') && t.chars().take_while(|&c| c == ch).count() >= 3 {
            let k = t.chars().take_while(|&c| c == ch).count();
            fence = match fence {
                None => Some((ch, k)),
                Some((fc, fk)) if fc == ch && k >= fk => None,
                f => f,
            };
        }
        if fence.is_none() && t.is_empty() {
            flush(&mut para, &mut out);
        } else {
            para.push_str(line);
        }
    }
    flush(&mut para, &mut out);
    (false, out)
}

/* ---------------- choosing what to send ---------------- */

const STOP: [&str; 48] = [
    "a", "an", "the", "and", "or", "but", "if", "of", "to", "in", "on", "at", "for", "by", "with", "about", "from", "into", "is", "are", "was", "were", "be", "it", "its", "this",
    "that", "these", "those", "what", "which", "who", "how", "why", "when", "where", "do", "does", "did", "can", "could", "would", "should", "me", "my", "you", "your", "please",
];

/// Lower-case words (letters and digits, any script), without the commonest English ones.
pub fn words(s: &str) -> Vec<String> {
    s.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(|w| w.to_lowercase())
        .filter(|w| (w.chars().count() >= 2 || !w.is_ascii()) && !STOP.contains(&w.as_str()))
        .collect()
}

/// How much a chunk shares with the message: per distinct word of the message, up to 3 for its
/// occurrences in the text, and 3 more when its heading has it.
fn score(c: &Chunk, terms: &[String]) -> usize {
    if terms.is_empty() {
        return 0;
    }
    let body = words(&c.text);
    let head = words(&c.heading);
    let mut s = 0;
    for t in terms {
        let hit = |w: &String| w == t || (t.chars().count() >= 4 && w.starts_with(t.as_str()));
        s += body.iter().filter(|w| hit(w)).count().min(3);
        if head.iter().any(hit) {
            s += 3;
        }
    }
    s
}

/// At most `max` bytes, cut at a character boundary, the cut said in the text.
pub fn clip(s: &str, max: usize) -> (String, bool) {
    if s.len() <= max {
        return (s.to_string(), false);
    }
    let (t, _) = context::cut_bytes(s, max.saturating_sub(CLIP_MARK.len()));
    (format!("{}{CLIP_MARK}", t.trim_end()), true)
}

/// One part of the memory file to send.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Excerpt {
    pub label: String,
    pub text: String,
    pub clipped: bool,
}

/// What goes with `message`: Core (structured files) clipped to CORE_BYTES, then up to
/// MAX_EXTENDED other chunks that share words with it, best first (ties: in file order), each
/// clipped to EXCERPT_BYTES. Identical text is sent once.
pub fn retrieve(text: &str, message: &str) -> Vec<Excerpt> {
    let (_, all) = chunks(text);
    let mut out: Vec<Excerpt> = Vec::new();
    let core: Vec<&str> = all.iter().filter(|c| c.core).map(|c| c.text.as_str()).collect();
    if !core.is_empty() {
        let (t, clipped) = clip(&core.join("\n\n"), CORE_BYTES);
        out.push(Excerpt { label: "Core".into(), text: t, clipped });
    }
    let terms: Vec<String> = {
        let mut seen = std::collections::HashSet::new();
        words(message).into_iter().filter(|w| seen.insert(w.clone())).take(32).collect()
    };
    let mut ranked: Vec<(usize, usize, &Chunk)> = all.iter().enumerate().filter(|(_, c)| !c.core).map(|(i, c)| (score(c, &terms), i, c)).filter(|(s, _, _)| *s > 0).collect();
    ranked.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    let mut seen: Vec<String> = Vec::new();
    for (_, _, c) in ranked {
        if out.iter().filter(|e| e.label != "Core").count() >= MAX_EXTENDED {
            break;
        }
        let norm = c.text.split_whitespace().collect::<Vec<_>>().join(" ");
        if seen.contains(&norm) {
            continue;
        }
        seen.push(norm);
        let (t, clipped) = clip(&c.text, EXCERPT_BYTES);
        out.push(Excerpt { label: c.label.chars().take(160).collect(), text: t, clipped });
    }
    out
}

/// v2.4.0 Stage 4B (WEB-01): what may go with a web search when the user asks for it: the one
/// best-matching chunk that is not Core and not the whole file (a file with no sections or with
/// one paragraph is never sent whole), clipped to EXCERPT_BYTES. None when nothing matches.
pub fn retrieve_web(text: &str, message: &str) -> Option<Excerpt> {
    let (_, all) = chunks(text);
    let whole = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let terms: Vec<String> = {
        let mut seen = std::collections::HashSet::new();
        words(message).into_iter().filter(|w| seen.insert(w.clone())).take(32).collect()
    };
    let mut ranked: Vec<(usize, usize, &Chunk)> = all
        .iter()
        .enumerate()
        .filter(|(_, c)| !c.core && c.text.split_whitespace().collect::<Vec<_>>().join(" ") != whole)
        .map(|(i, c)| (score(c, &terms), i, c))
        .filter(|(s, _, _)| *s > 0)
        .collect();
    ranked.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    let c = ranked.first()?.2;
    let (t, clipped) = clip(&c.text, EXCERPT_BYTES);
    Some(Excerpt { label: c.label.chars().take(160).collect(), text: t, clipped })
}

/// Settings' view of the file now.
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub enabled: bool,
    pub path: String,
    pub name: String,
    /// "ready" or a Problem code ("notSet", "missing"...).
    pub state: String,
    pub message: String,
    pub bytes: u64,
    /// About a quarter of the bytes.
    pub tokens: u64,
    /// Core or Extended headings were found.
    pub structured: bool,
    pub core: bool,
    pub sections: usize,
}

pub fn status(c: &MemoryConfig) -> Status {
    let name = std::path::Path::new(&c.path).file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let mut s = Status { enabled: c.enabled, path: c.path.clone(), name, ..Default::default() };
    match read(c) {
        Ok(l) => {
            let (structured, ch) = chunks(&l.text);
            s.state = "ready".into();
            s.bytes = l.bytes;
            s.tokens = l.bytes.div_ceil(4);
            s.structured = structured;
            s.core = ch.iter().any(|c| c.core);
            s.sections = ch.iter().filter(|c| !c.core).count();
        }
        Err(p) => {
            s.state = p.code().into();
            s.message = p.message().into();
        }
    }
    s
}

/// A new association id (hex).
pub fn new_assoc() -> String {
    format!("{:016x}{:016x}", context::random_u64(), context::random_u64() ^ 0x9E37_79B9_7F4A_7C15)
}

/// Whether a real path (comparison key) is the app's own data folder or inside it.
fn in_data_dir(real: &str) -> bool {
    let Some(d) = crate::instance::data_dir() else { return false };
    let dk = std::fs::canonicalize(&d).map(|x| vault::key_of(&x.to_string_lossy())).unwrap_or_else(|_| vault::key_of(&d.to_string_lossy()));
    let raw = vault::key_of(&d.to_string_lossy());
    [dk, raw].iter().any(|k| real == k.as_str() || real.starts_with(&format!("{k}\\")))
}

pub const DATA_DIR_REFUSED: &str = "A file in notepad.md's own data folder can't be the memory file.";
pub const CREATE_EXISTS: &str = "A file with that name already exists, and it was left as it is. To use it, choose it with Choose file\u{2026}; to create a new one, give another name.";

/// What the user chose, checked: an absolute path to a file outside the app's data folder, read
/// through a handle (its identity is recorded). `create` (Codex Stage 3 finding 3): the folder it
/// goes in is checked against the data folder before anything is written, and the file is made
/// with exclusive creation (the two headings), so an existing file, or one another program
/// creates first, is never written to: that is refused. A file made here that turns out to be in
/// the data folder after all (a link in its folder) is removed again.
pub fn authorize(path: &str, create: bool) -> Result<MemoryConfig, String> {
    let p = std::path::Path::new(path);
    if path.is_empty() || path.len() > 2000 || !p.is_absolute() {
        return Err("Choose a file for the memory.".into());
    }
    if create {
        // Callers that don't commit settings keep the file at once (tests).
        return self::create(path).map(|(c, made)| {
            made.keep();
            c
        });
    }
    let f = std::fs::File::open(p).map_err(|_| "The memory file can't be opened.".to_string())?;
    if !f.metadata().map(|m| m.is_file()).unwrap_or(false) {
        return Err("Choose a file, not a folder.".into());
    }
    let id = vault::file_identity(&f);
    if id == 0 {
        return Err("The memory file can't be identified on this drive.".into());
    }
    // The app's own data folder (settings, keys, history) is never memory.
    if vault::final_key(&f).map(|k| in_data_dir(&k)).unwrap_or(false) {
        return Err(DATA_DIR_REFUSED.into());
    }
    Ok(MemoryConfig { enabled: false, path: path.to_string(), fid: format!("{id:x}"), assoc: new_assoc(), ledger: String::new() })
}

/// Create: the folder is checked, the file is made exclusively (an existing file, or one a
/// competing writer made first, is left as it is), checked and given the template. The handle
/// that made it is returned open (`Created`) until the settings are committed. Codex Stage 3
/// re-review 3: any failure after the file was made removes it through that handle, so only the
/// file this attempt made can be removed, never whatever is at the path by then.
pub fn create(path: &str) -> Result<(MemoryConfig, Created), String> {
    let p = std::path::Path::new(path);
    if path.is_empty() || path.len() > 2000 || !p.is_absolute() {
        return Err("Choose a file for the memory.".into());
    }
    let (Some(parent), Some(_)) = (p.parent(), p.file_name()) else { return Err("Choose a file for the memory.".into()) };
    let real_parent = std::fs::canonicalize(parent).map_err(|_| "The folder for the memory file can't be opened.".to_string())?;
    if !real_parent.is_dir() {
        return Err("The folder for the memory file can't be opened.".into());
    }
    if in_data_dir(&vault::key_of(&real_parent.to_string_lossy())) || in_data_dir(&vault::key_of(path)) {
        return Err(DATA_DIR_REFUSED.into());
    }
    use std::os::windows::fs::OpenOptionsExt;
    // GENERIC_READ | GENERIC_WRITE | DELETE: the handle itself can remove the file. The default
    // sharing is kept (a concurrent replacement isn't blocked; it is never what gets removed).
    const ACCESS: u32 = 0x8000_0000 | 0x4000_0000 | 0x0001_0000;
    let f = std::fs::OpenOptions::new().read(true).write(true).create_new(true).access_mode(ACCESS).open(p).map_err(|e| {
        if e.kind() == std::io::ErrorKind::AlreadyExists { CREATE_EXISTS.to_string() } else { "The memory file couldn't be created.".to_string() }
    })?;
    let mut made = Created { f: Some(f), path: path.to_string() };
    let id = made.f.as_ref().map(vault::file_identity).unwrap_or(0);
    let checked = (|| -> Result<(), String> {
        let f = made.f.as_mut().ok_or("The memory file couldn't be created.")?;
        if id == 0 {
            return Err("The memory file can't be identified on this drive.".into());
        }
        if vault::final_key(f).map(|k| in_data_dir(&k)).unwrap_or(true) {
            return Err(DATA_DIR_REFUSED.into());
        }
        #[cfg(any(test, feature = "test-hooks"))]
        if vault::fault("memory-template-write").is_some() {
            return Err("The memory file couldn't be created.".into());
        }
        use std::io::Write;
        f.write_all(b"# Core\n\n\n# Extended\n\n").and_then(|_| f.sync_all()).map_err(|_| "The memory file couldn't be created.".to_string())
    })();
    match checked {
        Ok(()) => Ok((MemoryConfig { enabled: false, path: path.to_string(), fid: format!("{id:x}"), assoc: new_assoc(), ledger: String::new() }, made)),
        Err(why) => Err(made.discard(&why)),
    }
}

/// The file Create made, held by the handle that made it. `keep` closes it; `discard` removes
/// it through the handle (dropped without either, the file stays).
pub struct Created {
    f: Option<std::fs::File>,
    path: String,
}

#[cfg(test)]
thread_local! {
    /// Runs when a discard begins (before anything is removed): tests replace the file here.
    pub(crate) static BEFORE_DISCARD: std::cell::RefCell<Option<Box<dyn FnOnce()>>> = std::cell::RefCell::new(None);
}

impl Created {
    pub fn keep(mut self) {
        self.f.take();
    }

    /// `why`, plus what became of the file made for it.
    pub fn discard(mut self, why: &str) -> String {
        match self.remove() {
            Ok(()) => why.to_string(),
            Err(left) => format!("{why} {left}"),
        }
    }

    fn remove(&mut self) -> Result<(), String> {
        #[cfg(test)]
        if let Some(hook) = BEFORE_DISCARD.with(|h| h.borrow_mut().take()) {
            hook();
        }
        let left = created_remains(&self.path);
        let Some(f) = self.f.take() else { return Err(left) };
        #[cfg(any(test, feature = "test-hooks"))]
        if vault::fault("memory-create-cleanup").is_some() {
            return Err(left);
        }
        // Removed by the handle, never by path: if another program has put a file at the path
        // since, that file is untouched (ours was already unlinked by the replacement).
        if delete_by_handle(&f) || unlinked(&f) {
            Ok(())
        } else {
            Err(left)
        }
    }
}

/// Marks the handle's own file for deletion (POSIX semantics where the drive allows them: the
/// name goes at once; otherwise when the handle closes, which happens on return).
fn delete_by_handle(f: &std::fs::File) -> bool {
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{FileDispositionInfo, FileDispositionInfoEx, SetFileInformationByHandle, FILE_DISPOSITION_FLAG_DELETE, FILE_DISPOSITION_FLAG_POSIX_SEMANTICS, FILE_DISPOSITION_INFO, FILE_DISPOSITION_INFO_EX, FILE_DISPOSITION_INFO_EX_FLAGS};
    let h = HANDLE(f.as_raw_handle());
    let ex = FILE_DISPOSITION_INFO_EX { Flags: FILE_DISPOSITION_INFO_EX_FLAGS(FILE_DISPOSITION_FLAG_DELETE.0 | FILE_DISPOSITION_FLAG_POSIX_SEMANTICS.0) };
    if unsafe { SetFileInformationByHandle(h, FileDispositionInfoEx, &ex as *const _ as *const _, std::mem::size_of_val(&ex) as u32) }.is_ok() {
        return true;
    }
    let old = FILE_DISPOSITION_INFO { DeleteFile: true };
    unsafe { SetFileInformationByHandle(h, FileDispositionInfo, &old as *const _ as *const _, std::mem::size_of_val(&old) as u32) }.is_ok()
}

/// The handle's file has no name left (a replacement unlinked it) or is already being deleted.
fn unlinked(f: &std::fs::File) -> bool {
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{FileStandardInfo, GetFileInformationByHandleEx, FILE_STANDARD_INFO};
    let mut i = FILE_STANDARD_INFO::default();
    let ok = unsafe { GetFileInformationByHandleEx(HANDLE(f.as_raw_handle()), FileStandardInfo, &mut i as *mut _ as *mut _, std::mem::size_of_val(&i) as u32) }.is_ok();
    ok && (i.NumberOfLinks == 0 || i.DeletePending)
}

fn created_remains(path: &str) -> String {
    format!("The new file {path} couldn't be removed, so it is still there.")
}

/* ---------------- composition (preview and admission alike) ---------------- */

/// The memory item the composer adds ("memory", ref "memory", the message as its text), split
/// from the other items. At most one.
pub fn split(items: Vec<context::ItemIn>) -> Result<(Vec<context::ItemIn>, Option<context::ItemIn>), String> {
    let (mem, others): (Vec<_>, Vec<_>) = items.into_iter().partition(|i| i.kind == "memory");
    if mem.len() > 1 || mem.iter().any(|m| m.reference != "memory" || m.full.is_some() || m.sel.is_some()) {
        return Err("The attached context changed while the message was being sent. Check it, then send again.".into());
    }
    Ok((others, mem.into_iter().next()))
}

/// What a message carries, memory included.
#[derive(Debug, Default)]
pub struct Assembled {
    pub comp: context::Composition,
    /// The memory file as read for it, or "": part of the seal.
    pub stamp: String,
    /// An attachment is the memory file, and the user hasn't allowed that for this message.
    pub needs_confirm: bool,
    /// Derived from the memory file (excerpts sent, or the file attached).
    pub derived: bool,
    /// The association's tag (see scope::mem_tag), "" without a file.
    pub tag: String,
    /// The consent token for the memory file attached here (scope::consent_key), "" when none is.
    pub consent: String,
    /// v2.4.0 Stage 4A: the edit grant (Scope.memory_edit, allowed for this message): what a change
    /// to the memory file is bound to. None: the memory file is read-only context.
    pub edit: Option<MemBind>,
    /// v2.4.0 Stage 4B (Codex 4B finding 2): the draft asked for a memory excerpt with its web
    /// search and none may go (WEB_HOLD): nothing is sent until the draft changes or the user
    /// turns the request off. "" otherwise.
    pub web_hold: String,
}

pub const WEB_REFUSED: &str = "Memory and the memory file aren't sent with a web search. Remove them, or turn off Search the web.";
/// v2.4.0 Stage 4B: shown in the preview when no part of the memory file may go with the search.
pub const WEB_NO_EXCERPT: &str = "No part of your memory file matches this message closely enough to go with a web search.";
/// The hold for a draft that asked for a memory excerpt with its web search when none may go.
pub const WEB_HOLD: &str = "No part of your memory file can go with this web search. Nothing was sent. Change the message, or untick Use a memory excerpt to search without memory.";
pub const WEB_ALLOW: &str = "A memory excerpt goes with this web search only if you allow it for this message. Allow it, or remove it.";

/// As assemble_for, without a provider to send to (a web search then sends no memory excerpt).
/// Tests only: the commands pass the provider (Stage 4B).
#[cfg(test)]
pub fn assemble(others: &[context::ItemIn], mem: Option<&context::ItemIn>, cfg: &MemoryConfig, scope: &super::scope::Scope, draft: &str, web: bool, limit: usize, fits: impl Fn(&context::Composition) -> bool) -> Result<Assembled, String> {
    assemble_for(others, mem, cfg, scope, draft, if web { Some("") } else { None }, limit, fits)
}

/// Composes `others` as context::compose does, then the memory excerpts for the message after
/// them, in the room and slots left (explicit attachments keep their place). `fits`: whether a
/// composition fits the model's input budget with the message; if the excerpts make it not fit,
/// they are left out. An explicit attachment of the memory file (by path or identity: the current
/// document, an open tab, a Vault file) is memory: it needs the user's consent for this message,
/// is never sent with a web search, and makes memory excerpts redundant.
/// `web`: Some(peer) for a web search request to `peer` (provider, model and endpoint, see
/// mod.rs web_peer), None otherwise. v2.4.0 Stage 4B: with a web search the memory item goes only
/// when the user asked for it for this draft (Scope.web_memory), as one excerpt (retrieve_web),
/// and only with the consent the preview offered for exactly it (scope::web_memory_key).
/// Codex 4B finding 2: a draft that asked for the excerpt (Scope.web_memory) and has none that may
/// go (no memory item, memory off, the file unreadable, no match, no room) gets `web_hold`.
/// The consent is also bound to the memory authorization epoch (mod.rs mem_epoch).
pub fn assemble_for(others: &[context::ItemIn], mem: Option<&context::ItemIn>, cfg: &MemoryConfig, scope: &super::scope::Scope, draft: &str, web: Option<&str>, limit: usize, fits: impl Fn(&context::Composition) -> bool) -> Result<Assembled, String> {
    assemble_in(others, mem, cfg, scope, draft, web, super::mem_epoch(), limit, fits)
}

#[allow(clippy::too_many_arguments)]
fn assemble_in(others: &[context::ItemIn], mem: Option<&context::ItemIn>, cfg: &MemoryConfig, scope: &super::scope::Scope, draft: &str, web: Option<&str>, epoch: u64, limit: usize, fits: impl Fn(&context::Composition) -> bool) -> Result<Assembled, String> {
    let mut a = compose_mem(others, mem, cfg, scope, draft, web, epoch, limit, fits)?;
    if web.is_some() && scope.web_memory && !a.comp.sources.iter().any(|s| s.kind == "memory") {
        a.web_hold = WEB_HOLD.into();
    }
    Ok(a)
}

#[allow(clippy::too_many_arguments)]
fn compose_mem(others: &[context::ItemIn], mem: Option<&context::ItemIn>, cfg: &MemoryConfig, scope: &super::scope::Scope, draft: &str, web: Option<&str>, epoch: u64, limit: usize, fits: impl Fn(&context::Composition) -> bool) -> Result<Assembled, String> {
    let peer = web.unwrap_or("");
    let web = web.is_some();
    // v2.4.2 (NMD-241-03): an Open Tabs question scans every tab sent; the best go as excerpts.
    let scan = (scope.mode == "tabs" && !scope.query.is_empty()).then(|| context::scan_tabs(others, &scope.query, scope.open));
    let others = scan.as_ref().map_or(others, |(items, _)| items.as_slice());
    let mut a = Assembled { comp: context::compose(others, limit), ..Default::default() };
    if let Some((_, cov)) = scan {
        a.comp.coverage = Some(cov);
    }
    let alias = Alias::of(cfg);
    let mut aliased = Vec::new();
    let mut ids = Vec::new();
    for s in &mut a.comp.sources {
        if alias.matches(&s.path, &s.fid) || alias.matches(&s.origin_key, &s.origin_fid) {
            s.memory = true;
            aliased.push(s.name.clone());
            ids.push(format!("{}|{}|{}|{}", vault::key_of(&s.path), s.fid.to_lowercase(), vault::key_of(&s.origin_key), s.origin_fid.to_lowercase()));
        }
    }
    if web && scope.memory_edit {
        return Err(EDIT_WEB.into());
    }
    // Stage 4B: the memory file attached as a document, or memory without the user's request for
    // this draft, is never sent with a web search; the request itself never without one.
    if web && (!aliased.is_empty() || (mem.is_some() && !scope.web_memory)) {
        return Err(WEB_REFUSED.into());
    }
    if scope.web_memory && !web {
        return Err("The attached context changed while the message was being sent. Check it, then send again.".into());
    }
    // v2.4.0 Stage 4A (MEM-09/10): an explicit request to change the memory file, found by
    // Automatic, sends that file's tab alone (its buffer, unsaved changes included), while memory is on; the user allows it for
    // this message with an edit consent (a different token from the read consent).
    let mut edit = None;
    if scope.memory_edit {
        if !cfg.enabled || !cfg.configured() || cfg.assoc.is_empty() {
            return Err(EDIT_OFF.into());
        }
        let s = match a.comp.sources.as_slice() {
            [s] if scope.auto && scope.mode == "document" && s.kind == "editor" && s.part == "document" && s.reference == scope.doc && s.memory => s,
            _ => return Err(EDIT_TARGET.into()),
        };
        let fid = u128::from_str_radix(&s.fid, 16).unwrap_or(0);
        if vault::key_of(&s.path) != vault::key_of(&cfg.path) || fid == 0 || context::saved_identity(&cfg.path) != Some(fid) {
            return Err(EDIT_TARGET.into());
        }
        // Codex 4A finding 2: unsaved changes in the tab are allowed. The proposal is made from the
        // tab's text as sent (the buffer) and bound separately to the file's disk baseline;
        // Apply checks both (edit::check).
        ids.push("edit".into());
        edit = Some(MemBind { assoc: cfg.assoc.clone(), key: vault::key_of(&cfg.path), fid });
    }
    // None picked in the composer sends nothing; Automatic finding nothing named still has memory.
    if mem.is_some() && scope.mode == "none" && !scope.auto {
        return Err("The attached context changed while the message was being sent. Check it, then send again.".into());
    }
    a.tag = super::scope::mem_tag(&cfg.assoc);
    if !aliased.is_empty() {
        if a.tag.is_empty() {
            return Err("The memory file can't be attached now.".into());
        }
        // Consent is for this draft, this association and these files (Codex Stage 3 finding 2).
        a.consent = super::scope::consent_key(draft, &a.tag, &ids);
        a.needs_confirm = a.consent.is_empty() || scope.memory_confirmed != a.consent;
        a.derived = true;
    }
    a.edit = edit;
    let Some(m) = mem else { return Ok(a) };
    let skip = |a: &mut Assembled, why: &str| a.comp.skipped.push(context::Skipped { name: "Memory".into(), reason: why.into() });
    if !aliased.is_empty() {
        skip(&mut a, "The memory file is already attached: it is sent once.");
        return Ok(a);
    }
    if !cfg.enabled {
        skip(&mut a, "Memory is off.");
        return Ok(a);
    }
    if a.tag.is_empty() {
        skip(&mut a, "Memory can't be used now.");
        return Ok(a);
    }
    let l = match read(cfg) {
        Ok(l) => l,
        Err(p) => {
            a.stamp = p.code().into();
            skip(&mut a, p.message());
            return Ok(a);
        }
    };
    a.stamp = l.stamp;
    let first = a.comp.sources.len();
    let found = if web {
        let one = retrieve_web(&l.text, &m.text);
        if one.is_none() {
            skip(&mut a, WEB_NO_EXCERPT);
        }
        one.into_iter().collect()
    } else {
        retrieve(&l.text, &m.text)
    };
    for e in found {
        let name: String = format!("Memory: {}", e.label);
        if a.comp.sources.len() >= context::MAX_SOURCES {
            a.comp.skipped.push(context::Skipped { name, reason: format!("Only {} sources can be attached.", context::MAX_SOURCES) });
            continue;
        }
        let room = limit.saturating_sub(a.comp.bytes).min(context::MAX_SOURCE_BYTES);
        if room < context::MIN_SOURCE_BYTES.min(e.text.len()) {
            a.comp.skipped.push(context::Skipped { name, reason: "Over the size limit for one message.".into() });
            continue;
        }
        let (text, cut) = clip(&e.text, room);
        a.comp.bytes += text.len();
        a.comp.sources.push(context::Prepared {
            label: format!("S{}", a.comp.sources.len() + 1),
            kind: "memory".into(),
            name,
            folder: String::new(),
            reference: String::new(),
            part: "excerpt".into(),
            unsaved: false,
            hidden: false,
            truncated: e.clipped || cut,
            partial: false,
            bytes: text.len(),
            text,
            path: String::new(),
            fid: String::new(),
            full: None,
            file: None,
            selection: String::new(),
            sel_from: None,
            sel_to: None,
            sel_lines: String::new(),
            sel: None,
            origin_key: String::new(),
            origin_fid: String::new(),
            memory: true,
        });
    }
    if a.comp.sources.len() > first && !fits(&a.comp) {
        let dropped: usize = a.comp.sources.drain(first..).map(|s| s.bytes).sum();
        a.comp.bytes -= dropped;
        skip(&mut a, "Left out: the message and its other attachments fill the model's input budget.");
    }
    a.derived = a.comp.sources.iter().any(|s| s.memory);
    // Stage 4B (WEB-02): the excerpt goes only with consent for exactly this draft and text, this
    // memory file as read, this excerpt and this provider, model and endpoint.
    if web {
        if let Some(e) = a.comp.sources.get(first) {
            a.consent = super::scope::web_memory_key(draft, &m.text, &a.tag, &a.stamp, &e.text, peer, epoch);
            a.needs_confirm = a.consent.is_empty() || scope.memory_confirmed != a.consent;
        }
    }
    Ok(a)
}

/* ---------------- commands (main window only) ---------------- */

use super::{current, lock, main_only, state};
use std::sync::atomic::Ordering;

/// Settings after a choice, and the file's status.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Picked {
    view: super::View,
    status: Status,
}

fn ask_path(window: &tauri::WebviewWindow, create: bool) -> Option<String> {
    use tauri_plugin_dialog::DialogExt;
    let d = window.dialog().file().set_parent(window).add_filter("Markdown", &["md", "markdown", "txt"]).add_filter("All files", &["*"]);
    let f = if create { d.set_title("Create the memory file").set_file_name("AI memory.md").blocking_save_file() } else { d.set_title("Choose the memory file").blocking_pick_file() };
    f.and_then(|p| p.into_path().ok()).map(|p| p.to_string_lossy().to_string())
}

/// Choose (or create) the memory file: the user picks it in a dialog the backend opens, so only
/// that exact file is authorized. A new choice is a new association: what earlier messages took
/// from another file (or an earlier choice) is not sent again. Whether memory is used stays as
/// it was (off by default). Cancelled: None.
#[tauri::command]
pub async fn cmd_ai_memory_pick(window: tauri::WebviewWindow, create: bool, revision: u64) -> Result<Option<Picked>, String> {
    main_only(&window)?;
    if revision != state().revision.load(Ordering::SeqCst) {
        return Err("The AI settings changed since this page was loaded. Reopen Settings and try again.".into());
    }
    #[cfg(feature = "test-hooks")]
    let test = vault::fault("memory-pick").filter(|p| !p.is_empty());
    #[cfg(not(feature = "test-hooks"))]
    let test: Option<String> = None;
    let path = match test {
        Some(p) => Some(p),
        None => {
            let w = window.clone();
            tauri::async_runtime::spawn_blocking(move || ask_path(&w, create)).await.map_err(|_| "The file dialog failed.".to_string())?
        }
    };
    let Some(path) = path else { return Ok(None) };
    // Codex Stage 3 finding 3: after the dialog, the settings revision is checked again, and the
    // file is checked (and, for Create, made) and recorded under the settings lock, so nothing is
    // written for settings that changed meanwhile.
    tauri::async_runtime::spawn_blocking(move || {
        let _account = lock(&state().account);
        if revision != state().revision.load(Ordering::SeqCst) {
            return Err("The AI settings changed since this page was loaded. Reopen Settings and try again.".to_string());
        }
        let (picked, made) = if create {
            let (c, made) = self::create(&path)?;
            (c, Some(made))
        } else {
            (authorize(&path, false)?, None)
        };
        let old = current();
        // The ledger witness: made with the first file chosen, then kept.
        let ledger = if old.memory.ledger.is_empty() { new_assoc() } else { old.memory.ledger.clone() };
        let next = super::Config { memory: MemoryConfig { enabled: old.memory.enabled, ledger, ..picked }, ..old.clone() };
        // Settings that can't be saved leave the old ones in force; a file made for them by
        // Create is removed (only that file).
        let next = match (super::commit(&old, next), made) {
            (Ok(next), made) => {
                made.map(Created::keep);
                next
            }
            (Err(e), Some(made)) => return Err(made.discard(&e)),
            (Err(e), None) => return Err(e),
        };
        if old.memory.ledger.is_empty() {
            let _ = ledger::init(&next.memory.ledger);
        }
        let st = status(&next.memory);
        Ok(Some(Picked { view: super::view(next), status: st }))
    })
    .await
    .map_err(|_| "The memory file couldn't be checked.".to_string())?
}

/* ---------------- the memory ledger (Codex Stage 3 finding 1) ---------------- */

/// Which turns were derived from the memory file, and from which association, recorded by the
/// backend when they are admitted and answered: the replay boundary for later requests, whatever
/// provenance the history file carries. Only keyed MACs and association tags are stored (no
/// text, conversation ids or paths), in `ai-memory-ledger.json` in the data folder; deleting
/// history leaves it as it is.
///
/// Codex Stage 3 re-review: the ledger carries the id kept in the settings (`MemoryConfig::ledger`,
/// the witness, made when a memory file is first chosen). With no witness and no ledger the
/// profile never used memory (genuine pre-Stage-3 history: trusted as before). With a witness, a
/// ledger that is missing, unreadable or not the one the witness names makes the view strict:
/// every conversation counts as marked, so a turn whose provenance doesn't verify is not
/// replayed (ordinary turns with intact provenance and the message typed now still go). A new
/// ledger written over a lost one stays strict.
pub mod ledger {
    use super::super::chat::Turn;
    use super::super::scope;
    use serde::{Deserialize, Serialize};
    use std::collections::HashMap;
    use std::path::Path;
    use std::sync::Mutex;

    /// The most turns recorded; the oldest go first.
    pub const MAX: usize = 50_000;
    pub const UNREADABLE: &str = "The record of messages written with the memory file can't be read, so nothing was sent.";
    pub const UNSAVED: &str = "The record of messages written with the memory file couldn't be saved, so nothing was sent.";

    #[derive(Default, Serialize, Deserialize)]
    struct File {
        v: u32,
        /// The witness this ledger was written for.
        #[serde(default)]
        id: String,
        /// Written over a lost ledger: every conversation counts as marked.
        #[serde(default)]
        strict: bool,
        #[serde(default)]
        convs: Vec<String>,
        #[serde(default)]
        turns: Vec<(String, String)>,
    }

    static LOCK: Mutex<()> = Mutex::new(());

    fn path() -> Option<std::path::PathBuf> {
        crate::instance::data_dir().map(|d| d.join("ai-memory-ledger.json"))
    }

    /// The ledger for `witness`, as it can be written: Err when it can't be read (nothing may be
    /// recorded over it), strict when it is missing or another one while a witness exists.
    fn load(p: &Path, witness: &str) -> Result<File, String> {
        match std::fs::read(p) {
            Ok(b) => {
                let mut f = serde_json::from_slice::<File>(&b).ok().filter(|f| f.v == 1).ok_or_else(|| UNREADABLE.to_string())?;
                if f.id != witness {
                    f.strict = true;
                    f.id = witness.to_string();
                }
                Ok(f)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(File { v: 1, id: witness.to_string(), strict: !witness.is_empty(), ..Default::default() }),
            Err(_) => Err(UNREADABLE.into()),
        }
    }

    /// What the ledger knows for one conversation.
    pub struct View {
        conv: String,
        marked: bool,
        tags: HashMap<String, String>,
    }

    impl scope::MemoryKnown for View {
        fn marked(&self) -> bool {
            self.marked
        }
        fn tag_of(&self, t: &Turn, answered: &str) -> Option<String> {
            self.tags.get(&scope::turn_key(&self.conv, t, answered)).cloned()
        }
    }

    /// The view for conversation `conv`; never refuses: a ledger that can't be read gives the
    /// strict view (nothing unverifiable is replayed).
    pub fn view(conv: &str, witness: &str) -> View {
        match path() {
            Some(p) => view_at(&p, conv, witness),
            None => View { conv: conv.to_string(), marked: true, tags: HashMap::new() },
        }
    }

    pub(crate) fn view_at(p: &Path, conv: &str, witness: &str) -> View {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let ck = scope::conv_key(conv);
        match load(p, witness) {
            Ok(f) => View { conv: conv.to_string(), marked: f.strict || (!ck.is_empty() && f.convs.contains(&ck)), tags: f.turns.into_iter().collect() },
            Err(_) => View { conv: conv.to_string(), marked: true, tags: HashMap::new() },
        }
    }

    /// Starts the ledger for a witness just made (the first memory file chosen), so a profile
    /// that has chosen a file but sent nothing with it yet still trusts its older history. An
    /// existing file is left as it is. If this fails the view is strict (the safe side).
    pub fn init(witness: &str) -> Result<(), String> {
        init_at(&path().ok_or(UNSAVED)?, witness)
    }

    pub(crate) fn init_at(p: &Path, witness: &str) -> Result<(), String> {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        if p.exists() || witness.is_empty() {
            return Ok(());
        }
        let bytes = serde_json::to_vec(&File { v: 1, id: witness.to_string(), ..Default::default() }).map_err(|_| UNSAVED.to_string())?;
        crate::fileio::save_file(p, &bytes).map_err(|_| UNSAVED.to_string())
    }

    /// Records `turn` of conversation `conv` as derived from the association tagged `tag`, in the
    /// ledger for `witness`; a reply with the text of the message it answers (`answered`).
    /// Nothing is changed when this fails.
    pub fn record(conv: &str, turn: &Turn, answered: &str, tag: &str, witness: &str) -> Result<(), String> {
        record_at(&path().ok_or(UNSAVED)?, conv, turn, answered, tag, witness)
    }

    pub(crate) fn record_at(p: &Path, conv: &str, turn: &Turn, answered: &str, tag: &str, witness: &str) -> Result<(), String> {
        let (ck, tk) = (scope::conv_key(conv), scope::turn_key(conv, turn, answered));
        if ck.is_empty() || tk.is_empty() || tag.is_empty() {
            return Err(UNSAVED.into());
        }
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut f = load(p, witness)?;
        if !f.convs.contains(&ck) {
            f.convs.push(ck);
        }
        f.turns.retain(|(k, _)| *k != tk);
        f.turns.push((tk, tag.to_string()));
        if f.turns.len() > MAX {
            let cut = f.turns.len() - MAX;
            f.turns.drain(..cut);
        }
        if f.convs.len() > MAX {
            let cut = f.convs.len() - MAX;
            f.convs.drain(..cut);
        }
        #[cfg(any(test, feature = "test-hooks"))]
        if crate::vault::fault("memory-ledger-write").is_some() {
            return Err(UNSAVED.into());
        }
        let bytes = serde_json::to_vec(&f).map_err(|_| UNSAVED.to_string())?;
        crate::fileio::save_file(p, &bytes).map_err(|_| UNSAVED.to_string())
    }
}

pub const SOURCE_UNAVAILABLE: &str = "This came from a memory file that is no longer the one set in Settings > AI Assistant, so it can't be opened from here.";

/// The memory file a citation came from, when it is still the same association (`tag`, recorded
/// with the citation; see scope::mem_tag) and the same file. Codex Stage 3 finding 2: an old
/// citation never opens a file chosen later, even at the same path; a citation without a tag
/// (or one that can't be checked) is unavailable. History keeps only the tag, never the path.
pub fn source_for(c: &MemoryConfig, tag: &str) -> Result<String, String> {
    let ok = c.configured()
        && tag.len() == 16
        && tag.bytes().all(|b| b.is_ascii_hexdigit())
        && super::scope::mem_tag(&c.assoc) == tag.to_ascii_lowercase()
        && identity_at(&c.path).is_some_and(|id| id.eq_ignore_ascii_case(&c.fid));
    if ok { Ok(c.path.clone()) } else { Err(SOURCE_UNAVAILABLE.into()) }
}

#[tauri::command]
pub async fn cmd_ai_memory_source(window: tauri::WebviewWindow, tag: String) -> Result<String, String> {
    main_only(&window)?;
    let c = current().memory;
    tauri::async_runtime::spawn_blocking(move || source_for(&c, &tag)).await.map_err(|_| SOURCE_UNAVAILABLE.to_string())?
}

/// The memory file's status now (Reload reads it again; nothing is cached).
#[tauri::command]
pub async fn cmd_ai_memory_status(window: tauri::WebviewWindow) -> Result<Status, String> {
    main_only(&window)?;
    let c = current().memory;
    tauri::async_runtime::spawn_blocking(move || status(&c)).await.map_err(|_| "The memory file couldn't be checked.".to_string())
}

/// No memory file (memory off). The file itself is not touched.
#[tauri::command]
pub fn cmd_ai_memory_clear(window: tauri::WebviewWindow, revision: u64) -> Result<Picked, String> {
    main_only(&window)?;
    let _account = lock(&state().account);
    if revision != state().revision.load(Ordering::SeqCst) {
        return Err("The AI settings changed since this page was loaded. Reopen Settings and try again.".into());
    }
    let old = current();
    let next = super::commit(&old, super::Config { memory: MemoryConfig { ledger: old.memory.ledger.clone(), ..MemoryConfig::default() }, ..old.clone() })?;
    let st = status(&next.memory);
    Ok(Picked { view: super::view(next), status: st })
}

/// Before the editor saves `path`: whether it is the memory file as chosen (so the identity the
/// save gives it is recorded). The editor's Save replaces the file, which changes its identity.
pub fn before_save(path: &str) -> bool {
    let c = current().memory;
    c.configured() && vault::key_of(path) == vault::key_of(&c.path) && identity_at(path).is_some_and(|id| id.eq_ignore_ascii_case(&c.fid))
}

/// After the editor saved the memory file: its new identity is recorded (same association, no
/// settings revision: the page's settings stay current; preparations made before are stale by
/// their content stamp).
pub fn after_save(path: &str, was_memory: bool) {
    if !was_memory {
        return;
    }
    let _account = lock(&state().account);
    let old = current();
    if vault::key_of(path) != vault::key_of(&old.memory.path) {
        return;
    }
    if let Some(id) = identity_at(path) {
        let next = super::Config { memory: MemoryConfig { fid: id, ..old.memory.clone() }, ..old.clone() };
        if next != old && super::save(&next).is_ok() {
            *lock(&state().cfg) = Some(next);
        }
    }
}

#[cfg(test)]
mod tests;
