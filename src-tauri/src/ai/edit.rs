//! Stage 4: controlled document modification.
//!
//! The model never changes anything itself. When write access is on, a finished reply may hold
//! proposal blocks; they are parsed here, on the Rust side, and each becomes a single-use proposal:
//!
//! - ```` ```nmd-edit S1 ```` with FIND / REPLACE WITH pairs: each FIND must be text the model was
//!   shown in that source and must occur exactly once in the tab's whole text.
//! - ```` ```nmd-replace S1 ````: the whole document (only when it was sent in full), or for a
//!   selection source, the selected text (which must occur once in the tab).
//! - ```` ```nmd-new Title ````: a new, unsaved tab. A title only: never a path.
//!
//! A target is only a source attached to that message, by its label: an open editor tab, or a
//! Vault file the user chose by name (its tab may be closed). Never a Vault search excerpt, a path
//! or anything named in the text. The proposal keeps the text it was made from (in memory only),
//! the result, the tab or Vault file, and the on-disk baseline: the saved file's identity, size,
//! time and a SHA-256 of its bytes, read through one handle when the message was sent (for a Vault
//! file, checked against what was read when it was chosen). The baseline is the file, not the
//! editor's text, which may hold unsaved changes. Apply takes the proposal out of the list first
//! (it is never applied twice), then checks write access, the tab, the Vault folder and scope, the
//! file (same file, same bytes on disk) and that the tab's text is still exactly what the proposal
//! was made from. Anything that differs or can't be checked refuses it: an older proposal never
//! overwrites newer text. The page then puts the result in the editor as one undo step; nothing is
//! saved to disk here or there.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::io::Read;
use std::path::Path;
use std::time::UNIX_EPOCH;

use serde::Serialize;

use super::context::{self, Composition, DiskBase, VaultFile};
use crate::vault;

/// Proposals taken from one reply; more are refused.
pub const MAX_PER_REPLY: usize = 8;
/// The largest proposal (its new text, or the whole result).
pub const MAX_PROPOSAL_BYTES: usize = 512 * 1024;
/// The largest tab that can be changed (its whole text is kept with the proposal).
pub const MAX_TARGET_BYTES: usize = 2 * 1024 * 1024;
/// FIND / REPLACE pairs in one block.
const MAX_PAIRS: usize = 32;
/// Proposals kept at once (the oldest are dropped).
const MAX_KEPT: usize = 32;
/// The reply text kept for parsing.
pub const MAX_REPLY_BYTES: usize = 4 * 1024 * 1024;
const MAX_TITLE_CHARS: usize = 80;
/// The largest file read to check its baseline (a 2 MB text can take 4 MB as UTF-16, plus a mark).
const MAX_DISK_BYTES: u64 = 2 * MAX_TARGET_BYTES as u64 + 16;

const FIND: &str = "<<<<<<< FIND";
const WITH: &str = "======= REPLACE WITH";
const END: &str = ">>>>>>> END";

/// The rules added to the system text when write access is on.
pub const RULES: &str = "Write access is on: you may propose changes, which the app shows the user to review. \
Nothing is saved to disk. Only sources from open editor tabs (labelled document or selection) and Vault files \
the user chose (labelled Vault file) can be changed; Vault excerpts cannot. To change text in a source, write a block like this:\n\
```nmd-edit S1\n<<<<<<< FIND\nexact text copied from the source\n======= REPLACE WITH\nthe new text\n>>>>>>> END\n```\n\
Each FIND must be copied exactly from that source and occur only once in it: include enough of the \
surrounding text to make it unique. A block may hold several FIND / REPLACE WITH pairs. To replace a whole \
document (not when it is marked truncated) or a whole selection, write ```nmd-replace S1 and then the complete \
new text. To create a new unsaved note, write ```nmd-new and a short title, then its text. If the text holds \
lines of backticks, use a longer fence such as ````. You cannot save, delete, rename or move files, run \
commands, change settings or reach anything else; do not claim to have done so.";

/// What a source looked like when the message was sent: enough to bind a proposal to it.
#[derive(Clone, Debug)]
pub struct Target {
    pub label: String,
    pub name: String,
    /// The editor tab ("doc12"); empty for a Vault file.
    pub doc: String,
    pub part: String,
    /// The tab's (or the Vault file's) whole text when sent.
    pub full: String,
    /// The text the model was shown (part of `full`).
    pub shown: String,
    pub truncated: bool,
    pub path: String,
    /// The saved file's identity when sent (0: an untitled tab, or not known).
    pub fid: u128,
    /// The file on disk when sent (None: not saved, or it could not be read to check it later).
    pub base: Option<DiskBase>,
    /// A Vault file chosen by name (no tab is bound).
    pub file: Option<VaultFile>,
    /// Why no change to it can be accepted (it could not be checked when the message was sent).
    pub unusable: Option<String>,
}

/// The sources of a composition that can be changed: open editor tabs, and Vault files the user
/// chose by name (read again now, through the Vault checks, and compared with what was read then).
pub fn targets(c: &Composition) -> Vec<Target> {
    c.sources
        .iter()
        .filter_map(|s| {
            if s.kind == "editor" && context::is_tab_id(&s.reference) {
                let full = s.full.clone()?;
                if full.len() > MAX_TARGET_BYTES {
                    return None;
                }
                let fid = u128::from_str_radix(&s.fid, 16).unwrap_or(0);
                let base = if fid != 0 { disk_base(&s.path).filter(|b| b.fid == fid) } else { None };
                Some(Target {
                    label: s.label.clone(),
                    name: s.name.clone(),
                    doc: s.reference.clone(),
                    part: s.part.clone(),
                    full,
                    shown: s.text.clone(),
                    truncated: s.truncated,
                    path: if fid != 0 { s.path.clone() } else { String::new() },
                    fid,
                    base,
                    file: None,
                    unusable: (fid != 0 && base.is_none()).then(|| "The file on disk could not be read to check it.".to_string()),
                })
            } else if s.kind == "vault" {
                let f = s.file.clone()?;
                let mut t = Target {
                    label: s.label.clone(),
                    name: s.name.clone(),
                    doc: String::new(),
                    part: "file".into(),
                    full: String::new(),
                    shown: lf_all(&s.text),
                    truncated: s.truncated,
                    path: f.path.clone(),
                    fid: f.base.fid,
                    base: None,
                    file: None,
                    unusable: None,
                };
                match vault_read(&f, &f.root) {
                    Err(why) => t.unusable = Some(why),
                    Ok((b, _)) if b != f.base => t.unusable = Some("The file changed on disk after it was chosen: choose it again.".into()),
                    Ok((b, bytes)) => match crate::fileio::decode(&bytes) {
                        Err(_) => t.unusable = Some("It is not a text file that can be changed.".into()),
                        Ok((text, _)) => {
                            let full = lf_all(&text);
                            if full.len() > MAX_TARGET_BYTES {
                                t.unusable = Some("It is too large to change.".into());
                            } else if !full.starts_with(t.shown.as_str()) {
                                t.unusable = Some("The file no longer holds the text that was sent.".into());
                            } else {
                                t.full = full;
                                t.base = Some(b);
                            }
                        }
                    },
                }
                t.file = Some(f);
                Some(t)
            } else {
                None
            }
        })
        .collect()
}

/// A saved editor file's baseline: identity, size, time and SHA-256 of its bytes, all from one
/// handle. None: not a readable file of at most MAX_DISK_BYTES, or no identity.
pub(crate) fn disk_base(path: &str) -> Option<DiskBase> {
    let p = Path::new(path);
    if path.is_empty() || path.len() > 2000 || !p.is_absolute() {
        return None;
    }
    let mut f = std::fs::File::open(p).ok()?;
    let m = f.metadata().ok()?;
    if !m.is_file() || m.len() > MAX_DISK_BYTES {
        return None;
    }
    let fid = vault::file_identity(&f);
    if fid == 0 {
        return None;
    }
    let mut bytes = Vec::with_capacity(m.len() as usize);
    (&mut f).take(MAX_DISK_BYTES + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 != m.len() {
        return None;
    }
    let mtime = m.modified().ok()?.duration_since(UNIX_EPOCH).ok()?.as_millis() as u64;
    Some(DiskBase { fid, size: m.len(), mtime, hash: context::sha256(&bytes)? })
}

/// Reads a chosen Vault file again through the Vault checks: `root` (the Vault folder now) must be
/// the same Vault, and the file still inside it, reached without links. Its baseline and bytes.
fn vault_read(f: &VaultFile, root: &str) -> Result<(DiskBase, Vec<u8>), String> {
    let v = vault::Vault::open(Path::new(root)).map_err(|_| "the Vault folder can't be opened.".to_string())?;
    if v.key() != f.key {
        return Err("the Vault folder is not the one the file was chosen from.".into());
    }
    let path = Path::new(&f.path);
    if context::rel_of(v.root(), path).as_deref() != Some(f.rel.as_str()) {
        return Err("the file is not where it was in the Vault folder.".into());
    }
    let o = vault::read_file(&v, Some(v.root()), path, MAX_DISK_BYTES)
        .map_err(|_| "the file is no longer in the Vault folder, or it can't be read.".to_string())?;
    let hash = context::sha256(&o.bytes).ok_or("the file could not be checked.")?;
    Ok((DiskBase { fid: o.id, size: o.size, mtime: o.mtime, hash }, o.bytes))
}

/// Line breaks as the editor keeps them (CRLF and CR become LF).
fn lf_all(s: &str) -> String {
    s.replace("\r\n", "\n").replace('\r', "\n")
}

/// Why the file now differs from its baseline, if it does.
fn differs(want: &DiskBase, now: &DiskBase) -> Option<&'static str> {
    if now.fid != want.fid {
        Some("the file was renamed, replaced or removed since the message was sent.")
    } else if now.size != want.size || now.mtime != want.mtime {
        Some("the file changed on disk since the message was sent.")
    } else if now.hash != want.hash {
        Some("the file's contents changed on disk since the message was sent.")
    } else {
        None
    }
}

/// One changed part, as shown for review: the whole lines before and after, from `line` (1-based).
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Hunk {
    pub line: usize,
    pub before: String,
    pub after: String,
}

#[derive(Clone, Debug)]
pub struct Proposal {
    pub id: String,
    /// "edit" or "new".
    pub kind: &'static str,
    pub conversation: String,
    pub label: String,
    pub name: String,
    pub doc: String,
    pub path: String,
    pub fid: u128,
    /// The file on disk when the message was sent (see `Target::base`).
    pub base: Option<DiskBase>,
    /// A Vault file chosen by name: Apply checks the Vault again and accepts any tab holding it.
    pub file: Option<VaultFile>,
    pub before: String,
    pub after: String,
    pub hunks: Vec<Hunk>,
    /// The user's message asked for a change (the composer's Edit switch).
    pub intent: bool,
}

/// A proposal as the page sees it (for review): no stored baseline.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Shown {
    pub id: String,
    pub kind: &'static str,
    pub label: String,
    /// The tab's title, or the new note's title.
    pub name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub doc: String,
    /// A Vault file chosen by name: the page opens (or reuses) its tab before applying.
    pub vault: bool,
    pub hunks: Vec<Hunk>,
    pub intent: bool,
}

/// A block that was not accepted, and why (shown under the reply).
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Refused {
    pub label: String,
    pub reason: String,
}

impl Proposal {
    pub fn shown(&self) -> Shown {
        Shown {
            id: self.id.clone(),
            kind: self.kind,
            label: self.label.clone(),
            name: self.name.clone(),
            doc: self.doc.clone(),
            vault: self.file.is_some(),
            hunks: self.hunks.clone(),
            intent: self.intent,
        }
    }
}

/* ---------------- parsing ---------------- */

struct Block {
    lang: String,
    arg: String,
    lines: Vec<String>,
    /// False: the reply ended inside it.
    closed: bool,
}

/// The fenced blocks whose language starts with "nmd-" (closing fence: the same character, at least
/// as long, nothing else on the line). In an nmd-edit block, lines inside a FIND or REPLACE WITH part
/// are text, so a fence there does not end it.
fn blocks(reply: &str) -> Vec<Block> {
    let lines: Vec<&str> = reply.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        let l = lines[i];
        let t = l.trim_start_matches(' ');
        let indent = l.len() - t.len();
        let n = t.chars().take_while(|&c| c == '`').count();
        if indent > 3 || n < 3 {
            i += 1;
            continue;
        }
        let info = t[n..].trim();
        if info.contains('`') {
            i += 1;
            continue;
        }
        let (lang, arg) = info.split_once(char::is_whitespace).map(|(a, b)| (a, b.trim())).unwrap_or((info, ""));
        let closes = |s: &str| {
            let s = s.trim_start_matches(' ');
            let m = s.chars().take_while(|&c| c == '`').count();
            m >= n && s[m..].trim().is_empty()
        };
        let edit = lang == "nmd-edit";
        let mut body = Vec::new();
        let mut inside = false;
        let mut j = i + 1;
        while j < lines.len() {
            let x = lines[j];
            if edit {
                if x == FIND || x == WITH {
                    inside = true;
                } else if x == END {
                    inside = false;
                }
            }
            if !inside && closes(x) {
                break;
            }
            body.push(x.to_string());
            j += 1;
        }
        let closed = j < lines.len();
        if lang.starts_with("nmd-") {
            // An unclosed block is incomplete: it is refused, not guessed at.
            out.push(Block { lang: lang.to_string(), arg: arg.to_string(), lines: body, closed });
        }
        i = j + 1;
    }
    out
}

/// FIND / REPLACE WITH pairs of an nmd-edit block.
fn pairs(lines: &[String]) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        if lines[i].trim().is_empty() {
            i += 1;
            continue;
        }
        if lines[i] != FIND {
            return Err("It is not in the FIND / REPLACE WITH form.".into());
        }
        let w = (i + 1..lines.len()).find(|&k| lines[k] == WITH).ok_or("A FIND has no REPLACE WITH.")?;
        let e = (w + 1..lines.len()).find(|&k| lines[k] == END).ok_or("A REPLACE WITH has no END.")?;
        if lines[i + 1..w].iter().any(|l| l == FIND || l == END) || lines[w + 1..e].iter().any(|l| l == FIND || l == WITH) {
            return Err("It is not in the FIND / REPLACE WITH form.".into());
        }
        out.push((lines[i + 1..w].join("\n"), lines[w + 1..e].join("\n")));
        if out.len() > MAX_PAIRS {
            return Err(format!("More than {MAX_PAIRS} changes in one block."));
        }
        i = e + 1;
    }
    if out.is_empty() {
        return Err("It holds no change.".into());
    }
    Ok(out)
}

fn once(hay: &str, needle: &str) -> Option<usize> {
    let p = hay.find(needle)?;
    // A second match starting inside the first counts too: look again from the next character.
    let next = p + hay[p..].chars().next().map_or(1, char::len_utf8);
    if hay[next..].contains(needle) {
        return None;
    }
    Some(p)
}

/// Whole lines around `[a, b)` of `text`: the 1-based number of the first and the byte range.
fn line_span(text: &str, a: usize, b: usize) -> (usize, usize, usize) {
    let s = text[..a].rfind('\n').map(|p| p + 1).unwrap_or(0);
    let e = if b > a && text.as_bytes()[b - 1] == b'\n' { b - 1 } else { text[b..].find('\n').map(|p| b + p).unwrap_or(text.len()) };
    let e = e.max(s);
    (text[..s].matches('\n').count() + 1, s, e)
}

/// Splices non-overlapping replacements `(start, end, new)` into `text`; also the review hunks.
fn splice(text: &str, mut parts: Vec<(usize, usize, String)>) -> Result<(String, Vec<Hunk>), String> {
    parts.sort_by_key(|p| p.0);
    for w in parts.windows(2) {
        if w[1].0 < w[0].1 {
            return Err("Two of its changes overlap.".into());
        }
    }
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    for (a, b, new) in &parts {
        out.push_str(&text[at..*a]);
        out.push_str(new);
        at = *b;
    }
    out.push_str(&text[at..]);
    // Hunks: each change widened to whole lines (changes on neighbouring lines are shown together).
    let mut spans: Vec<(usize, usize, Vec<usize>)> = Vec::new();
    for (k, (a, b, _)) in parts.iter().enumerate() {
        let (_, s, e) = line_span(text, *a, *b);
        match spans.last_mut() {
            Some(l) if s <= l.1 + 1 => {
                l.1 = l.1.max(e);
                l.2.push(k);
            }
            _ => spans.push((s, e, vec![k])),
        }
    }
    let mut hunks = Vec::new();
    for (s, e, ks) in spans {
        let mut after = String::new();
        let mut p = s;
        for k in ks {
            let (a, b, new) = &parts[k];
            after.push_str(&text[p..*a]);
            after.push_str(new);
            p = *b;
        }
        let e2 = e.max(p);
        after.push_str(&text[p..e2]);
        hunks.push(Hunk { line: text[..s].matches('\n').count() + 1, before: text[s..e2].to_string(), after });
    }
    Ok((out, hunks))
}

/// A whole-text replacement as one hunk: the lines that differ (common leading and trailing lines
/// left out).
fn whole_hunk(before: &str, after: &str) -> Vec<Hunk> {
    if before == after {
        return Vec::new();
    }
    let a: Vec<&str> = before.split('\n').collect();
    let b: Vec<&str> = after.split('\n').collect();
    let mut p = 0;
    while p < a.len() && p < b.len() && a[p] == b[p] {
        p += 1;
    }
    let mut s = 0;
    while s < a.len() - p && s < b.len() - p && a[a.len() - 1 - s] == b[b.len() - 1 - s] {
        s += 1;
    }
    vec![Hunk { line: p + 1, before: a[p..a.len() - s].join("\n"), after: b[p..b.len() - s].join("\n") }]
}

/// The model's line breaks as the editor keeps them.
fn lf(s: &str) -> String {
    s.replace("\r\n", "\n")
}

fn clean_title(s: &str) -> String {
    let t: String = s.chars().map(|c| if c.is_control() || "\\/:*?\"<>|[]`".contains(c) { ' ' } else { c }).collect();
    // Words that are only dots ("..") go, and a title never ends in what looks like a file
    // extension (it is dropped): an untitled tab's title is offered as the file name when it is
    // first saved, where the app adds its own.
    let t = t.split_whitespace().filter(|w| !w.chars().all(|c| c == '.')).collect::<Vec<_>>().join(" ");
    let mut t: String = t.trim_matches('.').chars().take(MAX_TITLE_CHARS).collect();
    if let Some(i) = t.rfind('.') {
        let ext = &t[i + 1..];
        if (1..=8).contains(&ext.len()) && ext.chars().all(|c| c.is_ascii_alphanumeric()) {
            t.truncate(i);
        }
    }
    let t = t.trim().to_string();
    if t.is_empty() {
        "New note".into()
    } else {
        t
    }
}

fn edit_of(b: &Block, t: &Target) -> Result<(String, Vec<Hunk>), String> {
    let full = &t.full;
    match b.lang.as_str() {
        "nmd-edit" => {
            let mut parts = Vec::new();
            for (find, new) in pairs(&b.lines)? {
                let (find, new) = (lf(&find), lf(&new));
                if find.is_empty() {
                    return Err("A FIND is empty.".into());
                }
                if new.len() > MAX_PROPOSAL_BYTES {
                    return Err("The new text is too large.".into());
                }
                // Only text the model was shown in this source can be changed.
                if !t.shown.contains(find.as_str()) {
                    return Err(format!("A FIND is not text from {} ({}).", t.name, t.label));
                }
                let p = once(full, &find).ok_or_else(|| {
                    if full.contains(find.as_str()) {
                        "A FIND occurs more than once in the document.".to_string()
                    } else {
                        "A FIND is not in the document.".to_string()
                    }
                })?;
                parts.push((p, p + find.len(), new));
            }
            let (after, hunks) = splice(full, parts)?;
            Ok((after, hunks))
        }
        "nmd-replace" => {
            let mut new = lf(&b.lines.join("\n"));
            if new.len() > MAX_PROPOSAL_BYTES {
                return Err("The new text is too large.".into());
            }
            if t.part == "selection" {
                let p = once(full, &t.shown).ok_or("The selected text occurs more than once in the document (or is gone), so it can't be replaced as a whole.")?;
                let (after, hunks) = splice(full, vec![(p, p + t.shown.len(), new)])?;
                return Ok((after, hunks));
            }
            if t.truncated || t.shown.len() != full.len() {
                return Err(format!("{} ({}) was not sent in full, so it can't be replaced as a whole.", t.name, t.label));
            }
            // The document's final line break is kept (a fenced block can't end with one).
            if full.ends_with('\n') && !new.ends_with('\n') && !new.is_empty() {
                new.push('\n');
            }
            let hunks = whole_hunk(full, &new);
            Ok((new, hunks))
        }
        _ => Err("Not supported.".into()),
    }
}

fn next_id() -> String {
    static N: AtomicU64 = AtomicU64::new(1);
    let n = N.fetch_add(1, Ordering::SeqCst);
    format!("p{n:x}{:08x}", (context::nonce().get(..8).and_then(|h| u32::from_str_radix(h, 16).ok()).unwrap_or(0)))
}

/// The proposals in a finished reply. `targets`: the sources attached to its message.
pub fn parse(reply: &str, targets: &[Target], conversation: &str, intent: bool) -> (Vec<Proposal>, Vec<Refused>) {
    let mut out = Vec::new();
    let mut refused = Vec::new();
    for b in blocks(reply) {
        let arg = b.arg.split_whitespace().next().unwrap_or("").to_string();
        let label = match b.lang.as_str() {
            "nmd-new" => "new note".to_string(),
            _ => arg.clone(),
        };
        if !b.closed {
            refused.push(Refused { label, reason: "The block is not finished.".into() });
            continue;
        }
        if out.len() >= MAX_PER_REPLY {
            refused.push(Refused { label, reason: format!("Only {MAX_PER_REPLY} changes are taken from one reply.") });
            continue;
        }
        match b.lang.as_str() {
            "nmd-new" => {
                let text = lf(&b.lines.join("\n"));
                if text.len() > MAX_PROPOSAL_BYTES {
                    refused.push(Refused { label, reason: "The note is too large.".into() });
                    continue;
                }
                let name = clean_title(&b.arg);
                let mut text = text;
                if !text.is_empty() && !text.ends_with('\n') {
                    text.push('\n');
                }
                let hunks = vec![Hunk { line: 1, before: String::new(), after: text.clone() }];
                out.push(Proposal {
                    id: next_id(),
                    kind: "new",
                    conversation: conversation.to_string(),
                    label: String::new(),
                    name,
                    doc: String::new(),
                    path: String::new(),
                    fid: 0,
                    base: None,
                    file: None,
                    before: String::new(),
                    after: text,
                    hunks,
                    intent,
                });
            }
            "nmd-edit" | "nmd-replace" => {
                let Some(t) = targets.iter().find(|t| t.label == arg) else {
                    refused.push(Refused {
                        label,
                        reason: "That is not a document attached to this message from an open tab or a chosen Vault file (Vault excerpts can't be changed).".into(),
                    });
                    continue;
                };
                if let Some(why) = &t.unusable {
                    refused.push(Refused { label, reason: why.clone() });
                    continue;
                }
                match edit_of(&b, t) {
                    Ok((after, _)) if after == t.full => refused.push(Refused { label, reason: "It changes nothing.".into() }),
                    Ok((after, _)) if after.len() > MAX_TARGET_BYTES => refused.push(Refused { label, reason: "The result is too large.".into() }),
                    Ok((after, hunks)) => out.push(Proposal {
                        id: next_id(),
                        kind: "edit",
                        conversation: conversation.to_string(),
                        label: t.label.clone(),
                        name: t.name.clone(),
                        doc: t.doc.clone(),
                        path: t.path.clone(),
                        fid: t.fid,
                        base: t.base,
                        file: t.file.clone(),
                        before: t.full.clone(),
                        after,
                        hunks,
                        intent,
                    }),
                    Err(reason) => refused.push(Refused { label, reason }),
                }
            }
            _ => refused.push(Refused {
                label: b.lang.clone(),
                reason: "Not supported: the assistant can only propose changes to attached documents and new unsaved notes.".into(),
            }),
        }
    }
    (out, refused)
}

/* ---------------- the proposals kept ---------------- */

fn kept() -> &'static Mutex<VecDeque<Proposal>> {
    static K: OnceLock<Mutex<VecDeque<Proposal>>> = OnceLock::new();
    K.get_or_init(|| Mutex::new(VecDeque::new()))
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn keep(ps: Vec<Proposal>) {
    let mut k = lock(kept());
    for p in ps {
        k.push_back(p);
        while k.len() > MAX_KEPT {
            k.pop_front();
        }
    }
}

/// Forgets every proposal (write access turned off, the assistant off, or a test).
pub fn clear() {
    lock(kept()).clear();
}

/// Forgets one proposal (rejected). True if it was there.
pub fn reject(id: &str) -> bool {
    let mut k = lock(kept());
    let n = k.len();
    k.retain(|p| p.id != id);
    k.len() != n
}

/// Forgets the proposals of a conversation (closed, cleared or replaced).
pub fn forget_conversation(conv: &str) {
    lock(kept()).retain(|p| p.conversation != conv);
}

/// Forgets the proposals of every other conversation: a message in `conv` means the others are
/// no longer the one on screen, whatever the page did. Their edit blocks can't be applied later.
pub fn forget_other_conversations(conv: &str) {
    lock(kept()).retain(|p| p.conversation == conv);
}

pub fn pending() -> usize {
    lock(kept()).len()
}

/// The tab as the page has it now.
pub struct Now<'a> {
    pub doc: &'a str,
    pub path: &'a str,
    pub text: &'a str,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Applied {
    pub kind: &'static str,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub doc: String,
    pub name: String,
    pub text: String,
}

/// Why an automatic apply was not allowed (the proposal stays, for review).
pub const NOT_AUTO: &str = "This change needs your review.";

/// Takes a proposal out (it can never be used again) and checks it against the tab now.
/// `auto`: applied without a click, allowed only when approval is off and the message asked for
/// a change; otherwise the proposal is left for review. `root`: the Vault folder now (Vault files).
pub fn apply(id: &str, now: Option<Now>, auto: bool, approval_required: bool, root: Option<&str>) -> Result<Applied, String> {
    let p = {
        let mut k = lock(kept());
        let i = k.iter().position(|p| p.id == id).ok_or("This change was already applied or rejected, or has expired.")?;
        if auto && (approval_required || !k[i].intent) {
            return Err(NOT_AUTO.into());
        }
        k.remove(i).ok_or("This change has expired.")?
    };
    if p.kind == "new" {
        return Ok(Applied { kind: "new", doc: String::new(), name: p.name, text: p.after });
    }
    let n = now.ok_or("The document is not open.")?;
    check(&p, &n, root)?;
    Ok(Applied { kind: "edit", doc: n.doc.to_string(), name: p.name, text: p.after })
}

/// The file a Vault proposal is for, as it is now, checked again before its tab is opened: the
/// same Vault (`root`, the folder now), still inside it without links, the same file and the same
/// bytes. Returns its path, bytes and state (the page opens the tab from them). A failed check uses the
/// proposal up, like a refused Apply. Nothing is written.
pub fn vault_target(id: &str, root: Option<&str>) -> Result<(String, Vec<u8>, DiskBase), String> {
    let stale = |why: &str| format!("Not applied: {why} Ask again for a new proposal.");
    let (f, base) = {
        let k = lock(kept());
        let p = k.iter().find(|p| p.id == id).ok_or("This change was already applied or rejected, or has expired.")?;
        match (&p.file, p.base) {
            (Some(f), Some(b)) => (f.clone(), b),
            _ => return Err("This change is not for a Vault file.".into()),
        }
    };
    let res = match vault_read(&f, root.unwrap_or("")) {
        Err(why) => Err(stale(&why)),
        Ok((now, _)) if differs(&base, &now).is_some() => Err(stale(differs(&base, &now).unwrap_or(""))),
        Ok((now, bytes)) => Ok((f.path.clone(), bytes, now)),
    };
    if res.is_err() {
        reject(id);
    }
    res
}

fn check(p: &Proposal, n: &Now, root: Option<&str>) -> Result<(), String> {
    let stale = |why: &str| Err(format!("Not applied: {why} Ask again for a new proposal."));
    if let Some(f) = &p.file {
        // A Vault file: whichever tab holds it now (it may have been opened for this), but the
        // Vault, its place in it, the file and its bytes must all be as they were.
        if n.path.is_empty() || !vault::key_of(n.path).eq(&vault::key_of(&f.path)) {
            return stale("the tab holds a different file.");
        }
        let Some(base) = p.base else { return stale("the file on disk could not be checked.") };
        match vault_read(f, root.unwrap_or("")) {
            Err(why) => return stale(&why),
            Ok((now, _)) => {
                if let Some(why) = differs(&base, &now) {
                    return stale(why);
                }
            }
        }
    } else {
        if n.doc != p.doc {
            return stale("it was made for another tab.");
        }
        if !vault::key_of(n.path).eq(&vault::key_of(&p.path)) {
            return stale("the tab now holds a different file.");
        }
        if p.fid != 0 {
            let Some(base) = p.base else { return stale("the file on disk could not be checked.") };
            match disk_base(&p.path) {
                None if context::saved_identity(&p.path) != Some(p.fid) => {
                    return stale("the file was renamed, replaced or removed since the message was sent.")
                }
                None => return stale("the file on disk could not be checked."),
                Some(now) => {
                    if let Some(why) = differs(&base, &now) {
                        return stale(why);
                    }
                }
            }
        }
    }
    if n.text != p.before {
        return stale("the document changed since the message was sent.");
    }
    Ok(())
}

#[cfg(test)]
mod tests;
