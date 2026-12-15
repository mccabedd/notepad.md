//! Shared API-balance accounting (v2.4.0, opt-in). Local stays the default.
//!
//! - A billing identity (profile + endpoint, see `usage::identity`) can be linked to a shared
//!   account: an opaque random ID in a folder the owner chooses (typically one a sync tool
//!   replicates). The link is bound to the profile's credential tag when it was made; after a key
//!   replacement, requests count locally only until the owner confirms the link again. Distinct
//!   credentials may join the same account. Joining adds no balance and no local history.
//! - The account is a set of small immutable event files, one per event
//!   (`<folder>/notepadmd-ai-accounting/<account>/<id>.json`), never a shared mutable balance. An
//!   event is written to an exclusively created temporary file, linked (or, without hard links,
//!   moved without the replace flag) into place so nothing is ever replaced, and read back. Every
//!   folder and file is checked beneath the chosen folder where it is used: links and junctions
//!   leading elsewhere are refused. A local lock never protects the shared folder: two
//!   installations only ever create distinct files.
//! - Settlement: `usage::Book::finish` queues the spend event (or an unknown-usage marker) in the
//!   ledger's own outbox (`usage::Data::shared_outbox`) in the same save as the local record.
//!   Publication runs later on a coalesced worker (`kick`), outside admission and the ledger lock,
//!   with bounded I/O per pass and bounded retries. AI admission never waits for or depends on it.
//! - Merge (`figure`): deterministic over the set of valid events, whatever order they arrive in.
//!   Identical copies of one ID (sync conflict copies included) count once; an unknown-usage marker
//!   gives way to the one final settlement under its ID; other different contents for one ID,
//!   malformed files, records seen earlier that disappear, unread backlog, the scan limit
//!   and spend that couldn't be queued all mark the estimate incomplete. The last complete figures
//!   and the outbox are kept.
//! - Adjustments: one `open` event per account sets the opening balance; `topup` events sum. A
//!   `correct` event is an absolute balance made after a fresh full merge: it names the correction
//!   heads it replaces and the exact event IDs it covers; later uncovered events count once.
//!   Correction branches (none covering the other) mark the estimate incomplete until a correction
//!   covers them all. An uncovered event dated before the correction is "late": its inclusion is
//!   uncertain, so the estimate is incomplete. A `rotate` event moves the account to a new one with
//!   exactly the reconciled balance and names the old events it includes; anything else arriving
//!   in the old account is flagged. The old account's files stay. No automatic compaction.
//! - Shared records hold the minimum: schema, event and account IDs, kind, amount in micro-USD,
//!   currency, time, and for corrections the covered IDs. No key, tag, prompt, memory, document,
//!   machine or user identifier, model, provider or setting.
//! - Balances stay informational: nothing here refuses or delays a request.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use super::usage::{self, Book, Data, Day, MAX_BALANCE_MICRO};

/// Shared record schema version.
pub const SCHEMA: u32 = 1;
/// The folder inside the owner's chosen folder that holds the accounts.
pub const DIR: &str = "notepadmd-ai-accounting";

// Limits, from measurements of synthetic accounts (docs/V240-SHARED-ACCOUNTING-REPORT.md): an
// event is 159–202 bytes; listing 10,000 files takes ~17 ms, but the first read of each file costs
// ~5 ms on this hardware (cached reads ~0.15 ms), so files are read once and cached by name, size
// and time.
/// Largest ordinary event file.
pub const MAX_EVENT_BYTES: u64 = 1024;
/// Largest correction file (5,000 covered IDs is ~175 KB).
pub const MAX_CORRECTION_BYTES: u64 = 256 * 1024;
/// Most event files read per account (and IDs one correction may cover).
pub const MAX_ACCOUNT_FILES: usize = 5_000;
/// From here on, Settings suggests rotating the account.
pub const WARN_ACCOUNT_FILES: usize = 4_000;
/// Most bytes read per account.
pub const MAX_ACCOUNT_BYTES: u64 = 8 * 1024 * 1024;
pub const MAX_COVERS: usize = MAX_ACCOUNT_FILES;
pub const MAX_HEADS: usize = 16;
/// New files read per pass (~2.5 s cold), and passes per worker run.
pub const MAX_READ_PER_PASS: usize = 500;
pub const MAX_PASSES: usize = 12;
/// Local outbox: records and bytes; Settings warns from `WARN_OUTBOX` on.
pub const MAX_OUTBOX: usize = 500;
pub const MAX_OUTBOX_BYTES: usize = 512 * 1024;
pub const WARN_OUTBOX: usize = 100;
/// Files published per pass.
pub const PUBLISH_PER_PASS: usize = 64;
/// A correction or rotation needs a full merge at most this old (it runs one itself).
pub const RECENT_MERGE_MS: u64 = 10 * 60 * 1000;
/// A merge older than this is shown as out of date.
pub const STALE_MS: u64 = 24 * 60 * 60 * 1000;
/// Linked identities and accounts merged per run.
pub const MAX_LINKS: usize = 32;
/// Rotations followed back from the active account. Late records reaching any of them show on
/// the active account; beyond this the estimate is incomplete and no further rotation is allowed.
pub const MAX_CHAIN: usize = 4;
pub const MAX_ACCOUNTS: usize = 8;
/// Retry delays after a publication or folder failure; then nothing until the next trigger.
const RETRY_MS: [u64; 3] = [2_000, 10_000, 30_000];
/// Year 3000 in Unix ms: later times are malformed.
const MAX_AT: u64 = 32_503_680_000_000;

/// One shared accounting event. Immutable once written. Unknown fields are refused.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Event {
    pub v: u32,
    pub id: String,
    pub account: String,
    /// "open", "topup", "spend", "correct" or "rotate".
    pub kind: String,
    /// Micro-USD, never negative: an opening balance, a top-up, a spend, the corrected balance,
    /// or the balance carried over by a rotation.
    pub micro: i64,
    pub cur: String,
    /// Unix ms when the event was made.
    pub at: u64,
    /// Spend only: "estimate", "partial" (at least this much) or "unknown" (micro 0).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub q: String,
    /// Rotate: the new account; open: the account it was rotated from.
    #[serde(default, rename = "ref", skip_serializing_if = "String::is_empty")]
    pub to: String,
    /// Correct: the correction heads it replaces (sorted), all also in `covers`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub heads: Vec<String>,
    /// Correct: the exact event IDs it accounts for; rotate: the old account's events the
    /// rollover's balance includes (sorted, unique).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub covers: Vec<String>,
    /// Correct and rotate: the IDs in `covers` that were only an unknown-usage marker when it was
    /// made (sorted). A final settlement that later arrives under one of them was not accounted
    /// for, and is shown as still to reconcile.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub marks: Vec<String>,
}

pub fn hex32(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn sorted_ids(v: &[String], max: usize) -> bool {
    v.len() <= max && v.iter().all(|x| hex32(x)) && v.windows(2).all(|w| w[0] < w[1])
}

impl Event {
    /// Schema, IDs, account, currency, amount, time and kind-specific fields.
    pub fn check(&self, account: &str) -> bool {
        let base = self.v == SCHEMA && hex32(&self.id) && hex32(account) && self.account == account && self.cur == "USD" && self.at > 0 && self.at < MAX_AT;
        let amount = (0..=MAX_BALANCE_MICRO).contains(&self.micro);
        let plain = self.q.is_empty() && self.heads.is_empty() && self.covers.is_empty();
        let marks = sorted_ids(&self.marks, MAX_COVERS) && self.marks.iter().all(|m| self.covers.binary_search(m).is_ok());
        base && amount && marks
            && (self.marks.is_empty() || matches!(self.kind.as_str(), "correct" | "rotate"))
            && match self.kind.as_str() {
                "open" => plain && (self.to.is_empty() || (hex32(&self.to) && self.to != self.account)),
                "topup" => plain && self.to.is_empty() && self.micro > 0,
                "spend" => {
                    self.to.is_empty() && self.heads.is_empty() && self.covers.is_empty() && matches!(self.q.as_str(), "estimate" | "partial" | "unknown") && (self.q != "unknown" || self.micro == 0)
                }
                "correct" => {
                    self.q.is_empty() && self.to.is_empty() && sorted_ids(&self.heads, MAX_HEADS) && sorted_ids(&self.covers, MAX_COVERS) && self.heads.iter().all(|h| self.covers.binary_search(h).is_ok()) && self.covers.binary_search(&self.id).is_err()
                }
                "rotate" => {
                    self.q.is_empty() && self.heads.is_empty() && hex32(&self.to) && self.to != self.account && sorted_ids(&self.covers, MAX_COVERS) && self.covers.binary_search(&self.id).is_err()
                }
                _ => false,
            }
    }

    pub fn bytes(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    /// The unknown-usage marker an interrupted request leaves: a restored or retried request that
    /// has since published its real settlement under the same ID supersedes it.
    fn marker(&self) -> bool {
        self.kind == "spend" && self.q == "unknown" && self.micro == 0
    }

    fn new(account: &str, kind: &str, micro: i64, at: u64) -> Event {
        Event { v: SCHEMA, id: new_id(), account: account.into(), kind: kind.into(), micro, cur: "USD".into(), at, ..Event::default() }
    }
}

/// An identity's link to a shared account (local only, in the usage file).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Link {
    pub account: String,
    pub folder: String,
    /// The credential tag the link was made or last confirmed under.
    pub cred: String,
    pub at: u64,
}

/// An event waiting to be published, bound to the folder it was made for.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Queued {
    pub folder: String,
    pub event: Event,
    /// Written to the folder and read back, but not yet seen there by a stored merge of its
    /// account: kept (and still counted, once) until it is, so the estimate never drops it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub sent: bool,
}

/// Where a request's shared settlement goes, captured at submission.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub account: String,
    pub folder: String,
    pub id: String,
}

impl Target {
    pub fn from_pending(p: &usage::Pending) -> Option<Target> {
        (hex32(&p.share_account) && hex32(&p.share_id) && !p.share_folder.is_empty()).then(|| Target { account: p.share_account.clone(), folder: p.share_folder.clone(), id: p.share_id.clone() })
    }
}

/// A new random 128-bit ID (std's hasher keys are random per process and per use).
pub fn new_id() -> String {
    use std::hash::{BuildHasher, Hasher};
    static N: AtomicU64 = AtomicU64::new(0);
    let n = N.fetch_add(1, Ordering::SeqCst);
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let mut s = String::with_capacity(32);
    for i in 0..2u64 {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u128(nanos);
        h.write_u64(n);
        h.write_u64(i);
        h.write_u32(std::process::id());
        s.push_str(&format!("{:016x}", h.finish()));
    }
    s
}

/// The target for a request now, if the identity is linked under exactly this credential tag.
pub fn target_for(d: &Data, identity: &str, cred: &str) -> Option<Target> {
    let l = d.shared_links.get(identity)?;
    (cred != usage::NO_TAG && l.cred == cred).then(|| Target { account: l.account.clone(), folder: l.folder.clone(), id: new_id() })
}

fn outbox_bytes(d: &Data) -> usize {
    d.shared_outbox.iter().map(|q| q.event.bytes().len() + q.folder.len()).sum()
}

/// Queues an event if the outbox has room (idempotent by ID). False: no room.
pub fn try_queue(d: &mut Data, folder: &str, ev: Event) -> bool {
    if d.shared_outbox.iter().any(|q| q.event.id == ev.id) {
        return true;
    }
    if d.shared_outbox.len() >= MAX_OUTBOX || outbox_bytes(d) + ev.bytes().len() + folder.len() > MAX_OUTBOX_BYTES {
        return false;
    }
    touch(d, &ev.account);
    d.shared_outbox.push(Queued { folder: folder.to_string(), event: ev, sent: false });
    true
}

/// Records a change this PC made to an account's figures (see `Data::shared_rev`).
fn touch(d: &mut Data, account: &str) {
    d.shared_seq += 1;
    d.shared_rev.insert(account.to_string(), d.shared_seq);
    // Bounded: the oldest go first. A correction merged before one is dropped then sees a
    // different value (none) and asks for a refresh: never a wrong commit.
    while d.shared_rev.len() > MAX_LINKS * 8 {
        let k = d.shared_rev.iter().min_by_key(|(_, v)| **v).map(|(k, _)| k.clone()).unwrap_or_default();
        d.shared_rev.remove(&k);
    }
}

fn rev(d: &Data, account: &str) -> u64 {
    d.shared_rev.get(account).copied().unwrap_or(0)
}

/// A settlement's shared event: the estimate, a partial amount, or an unknown-usage marker. A
/// confirmed zero ("none") isn't shared. No room: counted as lost (the estimate is incomplete).
pub fn queue_spend(d: &mut Data, t: &Target, kind: &str, micro: Option<i64>, at: u64) {
    let (q, m) = match (kind, micro) {
        ("none", _) => return,
        ("estimate", Some(m)) if (0..=MAX_BALANCE_MICRO).contains(&m) => ("estimate", m),
        ("partial", Some(m)) if (0..=MAX_BALANCE_MICRO).contains(&m) => ("partial", m),
        _ => ("unknown", 0),
    };
    let ev = Event { v: SCHEMA, id: t.id.clone(), account: t.account.clone(), kind: "spend".into(), micro: m, cur: "USD".into(), at, q: q.into(), ..Event::default() };
    if !try_queue(d, &t.folder, ev) {
        *d.shared_lost.entry(t.account.clone()).or_default() += 1;
        touch(d, &t.account);
    }
}

/// Stored shared state checked on load. Invalid links and records are dropped (never published).
pub fn validate(d: &mut Data) -> bool {
    let (l, o, x) = (d.shared_links.len(), d.shared_outbox.len(), d.shared_lost.len());
    d.shared_links.retain(|_, v| hex32(&v.account) && !v.folder.is_empty());
    while d.shared_links.len() > MAX_LINKS {
        let k = d.shared_links.keys().next().cloned().unwrap_or_default();
        d.shared_links.remove(&k);
    }
    d.shared_outbox.retain(|q| !q.folder.is_empty() && q.event.check(&q.event.account));
    d.shared_lost.retain(|k, _| hex32(k));
    d.shared_rev.retain(|k, _| hex32(k));
    (l, o, x) != (d.shared_links.len(), d.shared_outbox.len(), d.shared_lost.len())
}

/* ---------------- folders and files ---------------- */

pub fn account_dir(folder: &str, account: &str) -> PathBuf {
    Path::new(folder).join(DIR).join(account)
}

/// "\\?\C:\x" → "C:\x"; "\\?\UNC\s\x" → "\\s\x".
fn plain(p: PathBuf) -> String {
    let s = p.to_string_lossy().to_string();
    if let Some(r) = s.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{r}")
    } else if let Some(r) = s.strip_prefix(r"\\?\") {
        r.to_string()
    } else {
        s
    }
}

/// The owner's chosen folder: an existing directory (not a link), outside notepad.md's data folder.
pub fn check_folder(folder: &str) -> Result<String, String> {
    let p = Path::new(folder.trim());
    if folder.trim().is_empty() || !p.is_absolute() {
        return Err("Choose a folder for the shared account.".into());
    }
    match std::fs::symlink_metadata(p) {
        Ok(m) if m.is_dir() => {}
        _ => return Err("That folder can't be found.".into()),
    }
    let canon = std::fs::canonicalize(p).map_err(|_| "That folder can't be opened.".to_string())?;
    if let Some(data) = crate::instance::data_dir().and_then(|d| std::fs::canonicalize(d).ok()) {
        if canon.starts_with(&data) || data.starts_with(&canon) {
            return Err("Choose a folder outside notepad.md's own data folder.".into());
        }
    }
    Ok(plain(canon))
}

// Why a folder operation stopped; `reason` gives the plain words.
const UNAVAILABLE: &str = "unavailable";
const UNWRITABLE: &str = "unwritable";
const REDIRECTED: &str = "redirected";
const UNSAFE: &str = "unsafe";

/// Plain words for a folder failure. Queued records are always kept.
pub fn reason(e: &str) -> String {
    match e {
        UNAVAILABLE => "The shared folder can't be found. Queued records are kept and sent when it's back.",
        REDIRECTED => "The shared folder holds a link or junction that leads outside it, so nothing was read or written there. Queued records are kept.",
        UNSAFE => "This drive or system can't add records without the risk of replacing one or writing outside the shared folder, so nothing was written. Queued records are kept: choose a folder on another drive, or export them.",
        _ => "The shared folder couldn't be written to. Queued records are kept.",
    }
    .into()
}

fn same_path(a: &Path, b: &Path) -> bool {
    a.as_os_str().to_string_lossy().eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
}

/// The accounting folder (with `account`, that account's folder) beneath the chosen folder,
/// checked at the point of use: every level must be a real directory (not a link or junction)
/// whose resolved path is exactly the expected one beneath the chosen folder, so a folder replaced
/// by a redirection is refused. `create` makes missing levels one at a time, never through a link.
fn inside(folder: &str, account: Option<&str>, create: bool) -> Result<PathBuf, &'static str> {
    let top = Path::new(folder);
    if folder.is_empty() || !top.is_absolute() || !std::fs::symlink_metadata(top).is_ok_and(|m| m.is_dir()) {
        return Err(UNAVAILABLE);
    }
    let root = std::fs::canonicalize(top).map_err(|_| UNAVAILABLE)?;
    let mut p = root;
    for part in std::iter::once(DIR).chain(account) {
        p.push(part);
        if create && std::fs::symlink_metadata(&p).is_err() {
            match std::fs::create_dir(&p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(_) => return Err(UNWRITABLE),
            }
        }
        // symlink_metadata never follows: a link or junction isn't a directory here.
        match std::fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => return Err(REDIRECTED),
            Err(_) => return Err(UNAVAILABLE),
        }
        if !std::fs::canonicalize(&p).is_ok_and(|c| same_path(&c, &p)) {
            return Err(REDIRECTED);
        }
    }
    Ok(p)
}

/// The path the open handle really refers to.
#[cfg(windows)]
fn final_path(f: &std::fs::File) -> Option<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{GetFinalPathNameByHandleW, FILE_NAME_NORMALIZED};
    let mut buf = vec![0u16; 512];
    for _ in 0..2 {
        let n = unsafe { GetFinalPathNameByHandleW(HANDLE(f.as_raw_handle()), &mut buf, FILE_NAME_NORMALIZED) } as usize;
        if n == 0 {
            return None;
        }
        if n < buf.len() {
            return Some(PathBuf::from(std::ffi::OsString::from_wide(&buf[..n])));
        }
        buf = vec![0u16; n + 1];
    }
    None
}

#[cfg(not(windows))]
fn final_path(_: &std::fs::File) -> Option<PathBuf> {
    None
}

/// Opens a record for reading only if the handle resolves to exactly `path` (inside a checked
/// folder): a link, or a name swapped for one after the folder was checked, is refused.
fn open_inside(path: &Path) -> Option<std::fs::File> {
    if !std::fs::symlink_metadata(path).is_ok_and(|m| m.is_file()) {
        return None;
    }
    let f = std::fs::File::open(path).ok()?;
    let ok = f.metadata().is_ok_and(|m| m.is_file()) && (cfg!(not(windows)) || final_path(&f).is_some_and(|r| same_path(&r, path)));
    ok.then_some(f)
}

/// An account's folder held open for the whole of a write. On Windows each level is opened
/// without following a link or junction and without sharing delete, then checked by its handle
/// (a real directory whose resolved path is exactly the expected one). While the handle is open
/// the folder and every folder above it can't be renamed, removed or replaced, so the temporary
/// file, the placement and the clean-up that follow can only happen inside the chosen folder.
/// Where that can't be guaranteed (no such handles on this platform) nothing is written.
struct Pinned {
    path: PathBuf,
    _held: Vec<std::fs::File>,
}

// A test's chance to change the folders at a fixed point: 1 after a level is checked but before
// it is held, 2 after the account's folder is held but before anything is written.
#[cfg(test)]
thread_local! {
    pub static PIN_HOOK: std::cell::RefCell<Option<Box<dyn FnMut(u8, &Path)>>> = std::cell::RefCell::new(None);
}

fn pin_hook(_stage: u8, _p: &Path) {
    #[cfg(test)]
    PIN_HOOK.with(|h| {
        if let Some(f) = h.borrow_mut().as_mut() {
            f(_stage, _p)
        }
    });
}

#[cfg(windows)]
fn hold_dir(p: &Path) -> Result<std::fs::File, &'static str> {
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    use windows::Win32::Storage::FileSystem::{FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE};
    let f = std::fs::OpenOptions::new()
        .access_mode(FILE_LIST_DIRECTORY.0 | FILE_READ_ATTRIBUTES.0)
        .share_mode(FILE_SHARE_READ.0 | FILE_SHARE_WRITE.0)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0 | FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(p)
        .map_err(|_| UNAVAILABLE)?;
    let a = f.metadata().map_err(|_| UNAVAILABLE)?.file_attributes();
    if a & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 || a & FILE_ATTRIBUTE_DIRECTORY.0 == 0 {
        return Err(REDIRECTED);
    }
    if !final_path(&f).is_some_and(|r| same_path(&r, p)) {
        return Err(REDIRECTED);
    }
    Ok(f)
}

/// The account's folder beneath the chosen folder, held (see `Pinned`). `create` makes missing
/// levels one at a time, each inside a level already held.
#[cfg(windows)]
fn pin(folder: &str, account: &str, create: bool) -> Result<Pinned, &'static str> {
    let top = Path::new(folder);
    if folder.is_empty() || !top.is_absolute() || !std::fs::symlink_metadata(top).is_ok_and(|m| m.is_dir()) {
        return Err(UNAVAILABLE);
    }
    let mut p = std::fs::canonicalize(top).map_err(|_| UNAVAILABLE)?;
    let mut held = vec![hold_dir(&p)?];
    for part in [DIR, account] {
        p.push(part);
        if create && std::fs::symlink_metadata(&p).is_err() {
            match std::fs::create_dir(&p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(_) => return Err(UNWRITABLE),
            }
        }
        match std::fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => return Err(REDIRECTED),
            Err(_) => return Err(UNAVAILABLE),
        }
        pin_hook(1, &p);
        held.push(hold_dir(&p)?);
    }
    Ok(Pinned { path: p, _held: held })
}

#[cfg(not(windows))]
fn pin(_folder: &str, _account: &str, _create: bool) -> Result<Pinned, &'static str> {
    Err(UNSAFE)
}

/// Creates the folder for a new account (or a rotation's new account). Returns its ID.
pub fn prepare_account(folder: &str) -> Result<String, String> {
    let account = new_id();
    pin(folder, &account, true).map_err(reason)?;
    Ok(account)
}

/// Accounts found in a folder (directory names only; nothing is read).
pub fn list_accounts(folder: &str) -> Vec<String> {
    let mut v = Vec::new();
    if let Ok(rd) = inside(folder, None, false).and_then(|d| std::fs::read_dir(d).map_err(|_| UNAVAILABLE)) {
        for e in rd.flatten().take(1024) {
            let n = e.file_name().to_string_lossy().to_string();
            if hex32(&n) && e.file_type().is_ok_and(|t| t.is_dir()) {
                v.push(n);
            }
        }
    }
    v.sort();
    v.truncate(64);
    v
}

fn read_event_file(path: &Path, limit: u64) -> Option<Vec<u8>> {
    let f = open_inside(path)?;
    let mut buf = Vec::new();
    f.take(limit + 1).read_to_end(&mut buf).ok()?;
    (buf.len() as u64 <= limit).then_some(buf)
}

fn parse(bytes: &[u8], account: &str) -> Option<Event> {
    let e: Event = serde_json::from_slice(bytes).ok()?;
    (e.check(account) && (bytes.len() as u64 <= MAX_EVENT_BYTES || matches!(e.kind.as_str(), "correct" | "rotate"))).then_some(e)
}

#[derive(Debug, PartialEq, Eq)]
pub enum Wrote {
    /// Written and read back.
    New,
    /// Already there with the same contents.
    Same,
    /// Ours was an unknown-usage marker; the folder holds the real settlement for that ID.
    Superseded,
    /// Different contents under this ID: left as it is, the estimate is incomplete.
    Conflict,
}

// How a temporary file is placed under its final name in tests: 0 as in use, 1 as on a drive
// without hard links (the fallback), 2 as on a drive with no safe way at all.
#[cfg(test)]
thread_local! {
    pub static PLACE_MODE: std::cell::Cell<u8> = const { std::cell::Cell::new(0) };
}

fn place_mode() -> u8 {
    #[cfg(test)]
    {
        PLACE_MODE.with(|m| m.get())
    }
    #[cfg(not(test))]
    {
        0
    }
}

enum Placed {
    Done,
    /// Something already has the final name: nothing was replaced.
    Exists,
    Failed,
    Unsafe,
}

/// Gives the temporary file its final name without ever replacing a file: a hard link (fails if
/// the name exists), or where hard links aren't supported (FAT, some network shares) a move
/// without the replace flag, which also fails if the name exists.
fn place(tmp: &Path, fin: &Path) -> Placed {
    let mode = place_mode();
    if mode == 0 {
        match std::fs::hard_link(tmp, fin) {
            Ok(()) => return Placed::Done,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => return Placed::Exists,
            Err(_) if std::fs::symlink_metadata(fin).is_ok() => return Placed::Exists,
            Err(_) => {}
        }
    }
    if mode == 2 {
        return Placed::Unsafe;
    }
    move_no_replace(tmp, fin)
}

#[cfg(windows)]
fn move_no_replace(tmp: &Path, fin: &Path) -> Placed {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_WRITE_THROUGH};
    let wide = |p: &Path| -> Vec<u16> { p.as_os_str().encode_wide().chain(std::iter::once(0)).collect() };
    let (a, b) = (wide(tmp), wide(fin));
    // No MOVEFILE_REPLACE_EXISTING: the move fails when the name exists.
    match unsafe { MoveFileExW(PCWSTR(a.as_ptr()), PCWSTR(b.as_ptr()), MOVEFILE_WRITE_THROUGH) } {
        Ok(()) => Placed::Done,
        Err(_) if std::fs::symlink_metadata(fin).is_ok() => Placed::Exists,
        Err(_) => Placed::Failed,
    }
}

/// std's rename replaces an existing file, so there is no safe fallback here.
#[cfg(not(windows))]
fn move_no_replace(_: &Path, _: &Path) -> Placed {
    Placed::Unsafe
}

/// What a file already published under `fin` means for `ev`.
fn compare(fin: &Path, ev: &Event) -> Result<Wrote, String> {
    if std::fs::symlink_metadata(fin).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(REDIRECTED.into());
    }
    let b = read_event_file(fin, MAX_CORRECTION_BYTES).ok_or(UNWRITABLE)?;
    Ok(match parse(&b, &ev.account) {
        Some(x) if x == *ev => Wrote::Same,
        Some(x) if ev.marker() && x.id == ev.id && x.kind == "spend" => Wrote::Superseded,
        _ => Wrote::Conflict,
    })
}

/// One file under one name: an exclusively created temporary file, placed without replacing
/// anything, then read back.
fn publish(dir: &Path, fin: &Path, ev: &Event) -> Result<Wrote, String> {
    if std::fs::symlink_metadata(fin).is_ok() {
        return compare(fin, ev);
    }
    let tmp = dir.join(format!(".{}.{}.tmp", ev.id, &new_id()[..8]));
    let mut created = false;
    let wrote = (|| -> std::io::Result<()> {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        created = true;
        f.write_all(&ev.bytes())?;
        f.sync_all()
    })();
    if wrote.is_err() {
        if created {
            let _ = std::fs::remove_file(&tmp);
        }
        return Err(UNWRITABLE.into());
    }
    let placed = place(&tmp, fin);
    // After a link the temporary name is still ours; after a move it is gone.
    let _ = std::fs::remove_file(&tmp);
    match placed {
        Placed::Done => {}
        Placed::Exists => return compare(fin, ev),
        Placed::Failed => return Err(UNWRITABLE.into()),
        Placed::Unsafe => return Err(UNSAFE.into()),
    }
    match compare(fin, ev)? {
        Wrote::Same => Ok(Wrote::New),
        other => Ok(other),
    }
}

/// Publishes one event in the account's folder (checked and, if needed, created beneath the
/// chosen folder; never the chosen folder itself). A final settlement whose ID already holds this
/// request's unknown-usage marker goes next to it as `<id>.final.json` (the marker is never
/// replaced); the merge counts the settlement once. Errors are `reason` codes.
pub fn write_event(folder: &str, ev: &Event) -> Result<Wrote, String> {
    let pinned = pin(folder, &ev.account, true).map_err(String::from)?;
    pin_hook(2, &pinned.path);
    let dir = pinned.path.clone();
    let main = dir.join(format!("{}.json", ev.id));
    match publish(&dir, &main, ev)? {
        Wrote::Conflict if ev.kind == "spend" && !ev.marker() && read_event_file(&main, MAX_EVENT_BYTES).and_then(|b| parse(&b, &ev.account)).is_some_and(|x| x.id == ev.id && x.marker()) => {
            publish(&dir, &dir.join(format!("{}.final.json", ev.id)), ev)
        }
        w => Ok(w),
    }
}

/* ---------------- merge ---------------- */

/// The merged figures of one account. `issues` lists why the estimate is incomplete (empty: it
/// is complete).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Figures {
    pub opened: bool,
    /// Estimated remaining balance in micro-USD (may be negative after an overage).
    pub balance: i64,
    pub added: i64,
    pub spent: i64,
    pub records: u64,
    pub unknown: u64,
    pub partial: u64,
    pub late: u64,
    pub conflicts: u64,
    pub opens: u64,
    pub after_rotation: u64,
    /// Final settlements that arrived under an ID a correction or this account's rotation covered
    /// only as an unknown-usage marker: not deducted, shown as still to reconcile.
    pub unreconciled: u64,
    pub unreconciled_micro: i64,
    /// Rotated accounts: the records its rotation's balance doesn't account for (arrived after
    /// it, or unreconciled finals), by ID, with the spend each one is (0 for anything else).
    pub flagged: BTreeMap<String, i64>,
    /// From the account this one was rotated from: its flagged records that no correction here
    /// accounts for yet, and their spend.
    pub prior: u64,
    pub prior_micro: i64,
    #[serde(skip)]
    prior_ids: BTreeSet<String>,
    /// IDs whose copies resolve to an unknown-usage marker only (a correction or rotation made
    /// now names them in `marks`).
    #[serde(skip)]
    marks: BTreeSet<String>,
    /// The latest correction heads (more than one: branches).
    pub heads: Vec<String>,
    pub rotated_to: String,
    pub rotated_from: String,
    /// Scan state folded in by `finish_figures`.
    pub malformed: u64,
    pub missing: u64,
    pub backlog: u64,
    pub lost: u64,
    pub pending: u64,
    pub files: u64,
    /// Bytes of the account's files (Settings suggests rotating from 80% of the byte cap).
    pub bytes: u64,
    pub limit: bool,
    pub unreadable: bool,
    pub issues: Vec<String>,
    /// A token for exactly these figures: every record's contents, conflicting copies, this PC's
    /// queue and lost count, and the incomplete state (corrections and rotations check it).
    pub head: String,
    pub at: u64,
}

impl Figures {
    pub fn complete(&self) -> bool {
        self.issues.is_empty()
    }
}

/// A token over an account's records by ID (every distinct copy's exact bytes) and `extra`.
fn fingerprint<'a>(account: &str, copies: impl Iterator<Item = (&'a String, Vec<&'a Event>)>, extra: impl std::hash::Hash) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    account.hash(&mut h);
    let mut n = 0u64;
    for (id, v) in copies {
        id.hash(&mut h);
        let mut b: Vec<Vec<u8>> = v.iter().map(|e| e.bytes()).collect();
        b.sort();
        b.dedup();
        b.hash(&mut h);
        n += 1;
    }
    extra.hash(&mut h);
    format!("{:016x}-{}", h.finish(), n)
}

/// One ID's copies resolved: identical copies count once; an unknown-usage marker gives way to the
/// one final settlement made under its ID (whichever arrived first); different final contents,
/// or a marker beside anything but a spend, are a conflict (None).
fn resolve<'a>(copies: &[&'a Event]) -> Option<&'a Event> {
    let markers = copies.iter().any(|e| e.marker());
    let mut finals: Vec<&Event> = copies.iter().copied().filter(|e| !e.marker()).collect();
    finals.sort_by_key(|e| e.bytes());
    finals.dedup();
    match finals.len() {
        // Markers only (a restarted request may leave more than one): they all count nothing.
        0 => copies.iter().copied().min_by_key(|e| (e.at, e.bytes())),
        1 if !markers || finals[0].kind == "spend" => Some(finals[0]),
        _ => None,
    }
}

/// Deterministic figures from a set of valid events (by ID) and the IDs with conflicting contents
/// (excluded unless a correction covers them). Order of arrival never matters.
pub fn figure(account: &str, evs: &BTreeMap<String, Event>, conflicts: &BTreeSet<String>) -> Figures {
    let mut f = Figures { records: evs.len() as u64, ..Figures::default() };
    let covered_any: BTreeSet<&str> = evs.values().filter(|e| e.kind == "correct").flat_map(|e| e.covers.iter().map(String::as_str)).collect();
    let tips: Vec<&Event> = evs.values().filter(|e| e.kind == "correct" && !covered_any.contains(e.id.as_str())).collect();
    f.heads = tips.iter().map(|e| e.id.clone()).collect();
    let chosen = tips.iter().max_by(|a, b| (a.at, &a.id).cmp(&(b.at, &b.id))).copied();
    let covers: BTreeSet<&str> = chosen.map(|c| c.covers.iter().map(String::as_str).collect()).unwrap_or_default();
    let marked: BTreeSet<&str> = chosen.map(|c| c.marks.iter().map(String::as_str).collect()).unwrap_or_default();
    // A final settlement under an ID covered only as a marker: accounted for by nobody yet.
    let mut unrec: BTreeMap<&str, i64> = BTreeMap::new();
    let mut bal: i128 = chosen.map(|c| c.micro as i128).unwrap_or(0);
    let mut rotate: Option<&Event> = None;
    for e in evs.values() {
        if e.kind == "open" && !e.to.is_empty() {
            f.rotated_from = e.to.clone();
        }
        if e.kind == "rotate" {
            match rotate {
                Some(r) if r.to != e.to => f.issues.push("rotations".into()),
                _ => {}
            }
            if rotate.is_none_or(|r| (e.at, &e.id) > (r.at, &r.id)) {
                rotate = Some(e);
            }
        }
    }
    if let Some(r) = rotate {
        f.rotated_to = r.to.clone();
        // Everything outside the rotation's snapshot arrived after it, whatever its time says.
        let snap: BTreeSet<&str> = r.covers.iter().map(String::as_str).collect();
        let rmarks: BTreeSet<&str> = r.marks.iter().map(String::as_str).collect();
        f.after_rotation = (evs.values().filter(|e| e.kind != "rotate" && !snap.contains(e.id.as_str())).count() + conflicts.iter().filter(|c| !snap.contains(c.as_str())).count()) as u64;
        for e in evs.values().filter(|e| e.kind != "rotate") {
            let spend = if e.kind == "spend" { e.micro } else { 0 };
            if !snap.contains(e.id.as_str()) {
                f.flagged.insert(e.id.clone(), spend);
            } else if rmarks.contains(e.id.as_str()) && !e.marker() {
                unrec.insert(&e.id, spend);
            }
        }
        for c in conflicts.iter().filter(|c| !snap.contains(c.as_str()) || rmarks.contains(c.as_str())) {
            f.flagged.insert(c.clone(), 0);
        }
    }
    for e in evs.values() {
        if e.kind == "correct" {
            continue;
        }
        if covers.contains(e.id.as_str()) {
            if marked.contains(e.id.as_str()) && !e.marker() {
                unrec.insert(&e.id, if e.kind == "spend" { e.micro } else { 0 });
            }
            continue;
        }
        if let Some(c) = chosen {
            if e.at < c.at && e.kind != "rotate" {
                f.late += 1;
            }
        }
        match e.kind.as_str() {
            "open" => {
                f.opens += 1;
                bal += e.micro as i128;
                f.added = f.added.saturating_add(e.micro);
            }
            "topup" => {
                bal += e.micro as i128;
                f.added = f.added.saturating_add(e.micro);
            }
            "spend" => {
                bal -= e.micro as i128;
                f.spent = f.spent.saturating_add(e.micro);
                match e.q.as_str() {
                    "partial" => f.partial += 1,
                    "unknown" => f.unknown += 1,
                    _ => {}
                }
            }
            _ => {}
        }
    }
    f.opened = chosen.is_some() || f.opens > 0;
    f.conflicts = conflicts.iter().filter(|c| !covers.contains(c.as_str()) || marked.contains(c.as_str())).count() as u64;
    f.unreconciled = unrec.len() as u64;
    f.unreconciled_micro = unrec.values().fold(0i64, |a, m| a.saturating_add(*m));
    if !f.rotated_to.is_empty() {
        f.flagged.extend(unrec.iter().map(|(id, m)| (id.to_string(), *m)));
    }
    let lim = 1_000_000_000i128 * usage::MICRO as i128;
    if bal > lim || bal < -lim {
        f.issues.push("range".into());
        bal = bal.clamp(-lim, lim);
    }
    f.balance = bal as i64;
    if tips.len() > 1 {
        f.issues.push("branches".into());
    }
    if f.late > 0 {
        f.issues.push("late".into());
    }
    if f.conflicts > 0 {
        f.issues.push("conflict".into());
    }
    if chosen.is_none() && f.opens == 0 {
        f.issues.push("noopen".into());
    }
    if (chosen.is_none() && f.opens > 1) || (chosen.is_some() && f.opens > 0) {
        f.issues.push("opens".into());
    }
    if f.after_rotation > 0 {
        f.issues.push("afterRotation".into());
    }
    if f.unreconciled > 0 {
        f.issues.push("unreconciled".into());
    }
    f.head = fingerprint(account, evs.iter().map(|(k, e)| (k, vec![e])), conflicts);
    f
}

/* ---------------- the local cache of what has been read ---------------- */

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct FileSeen {
    len: u64,
    mtime: u64,
    /// None: not a valid record.
    ev: Option<Event>,
}

/// What this installation has read of one account in one folder.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Seen {
    folder: String,
    account: String,
    files: BTreeMap<String, FileSeen>,
    /// Every ID ever read here: one that disappears is reported missing.
    known: BTreeSet<String>,
    backlog: u64,
    limit: bool,
    unreadable: bool,
    /// Why the folder couldn't be read (a `reason` code), "" otherwise.
    why: String,
    bytes: u64,
    /// Last full read of the folder (no backlog, no error), and the last attempt.
    pub last_merge: u64,
    pub last_try: u64,
    /// The last complete figures, kept when later merges are incomplete.
    pub verified: Option<Figures>,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Cache {
    v: u32,
    accounts: BTreeMap<String, Seen>,
}

fn key(account: &str, folder: &str) -> String {
    format!("{account}|{folder}")
}

pub struct Store {
    path: Option<PathBuf>,
    loaded: bool,
    cache: Cache,
    /// The last publication or folder error (plain words), "" when the last run succeeded.
    pub error: String,
    /// Tests: saving the cache fails.
    #[cfg(test)]
    fail_save: bool,
}

impl Store {
    fn load(&mut self) {
        if self.loaded {
            return;
        }
        self.loaded = true;
        if let Some(c) = self.path.as_ref().and_then(|p| std::fs::read(p).ok()).and_then(|b| serde_json::from_slice::<Cache>(&b).ok()) {
            self.cache = c;
            // Cached records are checked again (the file may have been edited).
            for s in self.cache.accounts.values_mut() {
                let acc = s.account.clone();
                for f in s.files.values_mut() {
                    if f.ev.as_ref().is_some_and(|e| !e.check(&acc)) {
                        f.ev = None;
                    }
                }
            }
        }
    }

    /// True once the cache is on disk (or there is no file to keep it in).
    fn save(&self) -> bool {
        #[cfg(test)]
        if self.fail_save {
            return false;
        }
        match &self.path {
            Some(p) => serde_json::to_vec(&self.cache).is_ok_and(|b| crate::fileio::save_file(p, &b).is_ok()),
            None => true,
        }
    }

}

pub struct Engine {
    pub store: Mutex<Store>,
    /// One scan at a time (the worker, or a correction's own merge).
    scan: Mutex<()>,
    running: AtomicBool,
    again: AtomicBool,
    /// Where the next pass starts in the list of account/folder pairs (fair turns beyond
    /// `MAX_ACCOUNTS`).
    cursor: std::sync::atomic::AtomicUsize,
    /// Queued IDs found clashing in this process: tried after the others, so they never use up a
    /// pass's publication budget.
    clashed: Mutex<BTreeSet<String>>,
}

impl Engine {
    pub fn new(path: Option<PathBuf>) -> Engine {
        Engine { store: Mutex::new(Store { path, loaded: false, cache: Cache::default(), error: String::new(), #[cfg(test)] fail_save: false }), scan: Mutex::new(()), running: AtomicBool::new(false), again: AtomicBool::new(false), cursor: Default::default(), clashed: Mutex::new(BTreeSet::new()) }
    }

    pub fn syncing(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }
}

pub fn engine() -> &'static Engine {
    static E: OnceLock<Engine> = OnceLock::new();
    E.get_or_init(|| Engine::new(crate::instance::data_dir().map(|d| d.join("ai-shared-cache.json"))))
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn mtime(m: &std::fs::Metadata) -> u64 {
    m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// Reads what is new or changed in one account folder, at most `budget` files. Bounded: at most
/// `MAX_ACCOUNT_FILES` files and `MAX_ACCOUNT_BYTES` bytes are considered.
/// Reads the account's folder. Unchanged files (same length and time) are taken from the cache,
/// except when `fresh`: a correction's or rotation's merge reads every record again, since a file
/// can be replaced with one of the same length and time.
fn scan(s: &mut Seen, budget: &mut usize, fresh: bool) {
    s.unreadable = false;
    s.why.clear();
    s.limit = false;
    s.backlog = 0;
    // Checked here, at the point of use: a redirected account folder is never read.
    let rd = match inside(&s.folder, Some(&s.account), false).and_then(|d| std::fs::read_dir(&d).map(|r| (d, r)).map_err(|_| UNAVAILABLE)) {
        Ok(r) => r,
        Err(e) => {
            s.unreadable = true;
            s.why = e.into();
            return;
        }
    };
    let (dir, rd) = rd;
    // (name, length, modified, regular file)
    let mut names: Vec<(String, u64, u64, bool)> = Vec::new();
    for e in rd {
        let Ok(e) = e else {
            s.unreadable = true;
            continue;
        };
        let name = e.file_name().to_string_lossy().to_string();
        if name.starts_with('.') || !name.ends_with(".json") {
            continue;
        }
        // Links and folders named like records are never followed: counted as malformed.
        match e.metadata() {
            Ok(m) => names.push((name, m.len(), mtime(&m), m.file_type().is_file())),
            Err(_) => names.push((name, 0, 0, false)),
        }
    }
    names.sort_by(|a, b| a.0.cmp(&b.0));
    if names.len() > MAX_ACCOUNT_FILES {
        s.limit = true;
        names.truncate(MAX_ACCOUNT_FILES);
    }
    let mut keep = BTreeMap::new();
    let mut bytes = 0u64;
    for (name, len, mt, file) in names {
        bytes += len;
        if bytes > MAX_ACCOUNT_BYTES {
            s.limit = true;
            break;
        }
        if !file {
            keep.insert(name, FileSeen { len, mtime: mt, ev: None });
            continue;
        }
        if let Some(f) = s.files.get(&name).filter(|f| !fresh && f.len == len && f.mtime == mt) {
            keep.insert(name, f.clone());
            continue;
        }
        if *budget == 0 {
            s.backlog += 1;
            continue;
        }
        *budget -= 1;
        let ev = if len > MAX_CORRECTION_BYTES { None } else { read_event_file(&dir.join(&name), MAX_CORRECTION_BYTES).and_then(|b| parse(&b, &s.account)) };
        // The file's name must start with its ID (sync tools' conflict copies keep it).
        let ev = ev.filter(|e| name.starts_with(&e.id));
        if let Some(e) = &ev {
            if s.known.len() < MAX_ACCOUNT_FILES * 2 {
                s.known.insert(e.id.clone());
            }
        }
        keep.insert(name, FileSeen { len, mtime: mt, ev });
    }
    s.files = keep;
    s.bytes = bytes.min(MAX_ACCOUNT_BYTES + MAX_CORRECTION_BYTES);
}

/// Figures from what has been read plus this installation's own queued events for the account.
/// Every copy of an ID (files, sync tools' conflict copies, this PC's queue) goes through
/// `resolve`, so the result never depends on the order or the replica records arrived through.
fn compose(s: &Seen, outbox: &[Queued], lost: u64, prior: &Prior) -> Figures {
    let mut copies: BTreeMap<&String, Vec<&Event>> = BTreeMap::new();
    let mut malformed = 0u64;
    for f in s.files.values() {
        match &f.ev {
            None => malformed += 1,
            Some(e) => copies.entry(&e.id).or_default().push(e),
        }
    }
    let present: BTreeSet<String> = copies.keys().map(|k| (*k).clone()).collect();
    let mut pending = 0u64;
    for q in outbox.iter().filter(|q| q.event.account == s.account) {
        let e = &q.event;
        let v = copies.entry(&e.id).or_default();
        // Waiting to publish: not in the folder as it is, and not a marker already superseded.
        if !v.contains(&e) && !(e.marker() && !v.is_empty()) {
            pending += 1;
        }
        v.push(e);
    }
    let mut evs: BTreeMap<String, Event> = BTreeMap::new();
    let mut conflicts = BTreeSet::new();
    let mut marks = BTreeSet::new();
    for (id, v) in &copies {
        match resolve(v) {
            Some(e) => {
                if e.marker() {
                    marks.insert((*id).clone());
                }
                evs.insert((*id).clone(), e.clone());
            }
            None => {
                conflicts.insert((*id).clone());
            }
        }
    }
    let mut f = figure(&s.account, &evs, &conflicts);
    // Records read earlier that have gone, unless the latest correction accounts for them.
    let chosen = f.heads.iter().filter_map(|h| evs.get(h)).max_by(|a, b| (a.at, &a.id).cmp(&(b.at, &b.id)));
    let missing = s.known.iter().filter(|k| !present.contains(*k) && chosen.is_none_or(|c| c.covers.binary_search(k).is_err())).count() as u64;
    // What reached the account this one replaced after its rotation, until a correction here
    // names it.
    // A replaced account that can't be checked makes the estimate incomplete.
    match prior {
        Prior::Known(p) if !f.rotated_from.is_empty() => {
            let mut carried = BTreeMap::new();
            for (id, m) in &p.flagged {
                if chosen.is_none_or(|c| c.covers.binary_search(id).is_err()) {
                    f.prior += 1;
                    f.prior_micro = f.prior_micro.saturating_add(*m);
                    f.prior_ids.insert(id.clone());
                    carried.insert(id.clone(), *m);
                }
            }
            if f.prior > 0 {
                f.issues.push("previous".into());
            }
            // Rotated in turn: they pass on to the next account (its rotation needed them
            // covered, so any left arrived after it).
            if !f.rotated_to.is_empty() {
                f.flagged.extend(carried);
            }
        }
        Prior::Unverified(code) if !f.rotated_from.is_empty() => f.issues.push((*code).into()),
        _ if !f.rotated_from.is_empty() => f.issues.push("predecessor".into()),
        _ => {}
    }
    f.marks = marks;
    f.malformed = malformed;
    f.missing = missing;
    f.backlog = s.backlog;
    f.limit = s.limit;
    f.unreadable = s.unreadable;
    f.lost = lost;
    f.pending = pending;
    f.files = s.files.len() as u64;
    f.bytes = s.bytes;
    for (on, code) in [(malformed > 0, "malformed"), (missing > 0, "missing"), (s.backlog > 0, "backlog"), (s.limit, "limit"), (s.unreadable, "unreadable"), (lost > 0, "lost")] {
        if on {
            f.issues.push(code.into());
        }
    }
    f.head = fingerprint(&s.account, copies.into_iter(), (&f.issues, lost, pending, missing, malformed, s.backlog, s.limit, s.unreadable, &f.prior_ids, f.prior_micro));
    f
}

/// The account a rotation replaced with this one (its opening balance names it), if any.
fn predecessor(s: &Seen, outbox: &[Queued]) -> Option<String> {
    let mine = outbox.iter().filter(|q| q.event.account == s.account).map(|q| &q.event);
    s.files.values().filter_map(|f| f.ev.as_ref()).chain(mine).find(|e| e.kind == "open" && hex32(&e.to)).map(|e| e.to.clone())
}

/// What is known of the account a rotation replaced with this one.
pub(crate) enum Prior {
    /// Not a rotated-to account.
    No,
    /// Rotated to, but the account it replaced (or one before that) hasn't been read completely,
    /// doesn't name this one as its successor, or is beyond `MAX_CHAIN`: the reason code.
    Unverified(&'static str),
    /// Its figures (composed with its own predecessor), naming this account as its successor.
    Known(Figures),
}

/// The account this one replaced, checked back along the chain of rotations, from what has been
/// read (the cache).
fn prior_figures(cache: &Cache, s: &Seen, outbox: &[Queued]) -> Prior {
    prior_at(cache, s, outbox, 0)
}

fn prior_at(cache: &Cache, s: &Seen, outbox: &[Queued], depth: usize) -> Prior {
    let Some(p) = predecessor(s, outbox) else {
        return Prior::No;
    };
    if depth >= MAX_CHAIN {
        return Prior::Unverified("chain");
    }
    let Some(ps) = cache.accounts.get(&key(&p, &s.folder)) else {
        return Prior::Unverified("predecessor");
    };
    if ps.unreadable || ps.backlog > 0 || ps.limit || ps.last_merge == 0 {
        return Prior::Unverified("predecessor");
    }
    let pp = prior_at(cache, ps, outbox, depth + 1);
    if let Prior::Unverified(code) = pp {
        return Prior::Unverified(code);
    }
    let f = compose(ps, outbox, 0, &pp);
    if f.rotated_to != s.account {
        return Prior::Unverified("predecessor");
    }
    Prior::Known(f)
}

/// The accounts this one replaced, nearest first, as far as the cache knows them (at most
/// `MAX_CHAIN`).
fn chain(cache: &Cache, s: &Seen, outbox: &[Queued]) -> Vec<String> {
    let mut v = Vec::new();
    let mut cur = predecessor(s, outbox);
    while let Some(p) = cur.filter(|p| v.len() < MAX_CHAIN && !v.contains(p) && *p != s.account) {
        cur = cache.accounts.get(&key(&p, &s.folder)).and_then(|ps| predecessor(ps, outbox));
        v.push(p);
    }
    v
}

/// All IDs a correction made now would cover: records read (conflicting ones included), records
/// read earlier that have since gone, and this installation's own queue for the account.
fn ids_now(s: &Seen, outbox: &[Queued], f: &Figures) -> BTreeSet<String> {
    let mut v: BTreeSet<String> = s.files.values().filter_map(|f| f.ev.as_ref().map(|e| e.id.clone())).collect();
    // A correction here also accounts for what reached the replaced account after its rotation.
    v.extend(f.prior_ids.iter().cloned());
    v.extend(s.known.iter().cloned());
    v.extend(outbox.iter().filter(|q| q.event.account == s.account).map(|q| q.event.id.clone()));
    v
}

/* ---------------- publishing and merging ---------------- */

#[derive(Debug, Default)]
pub struct Run {
    pub failed: bool,
    pub backlog: bool,
    /// Publishable records were left for another pass.
    pub more: bool,
    /// Passes needed to give every account/folder pair a turn (more than one beyond `MAX_ACCOUNTS`).
    pub cycle: usize,
}

/// One pass: publish up to `PUBLISH_PER_PASS` queued events, then merge up to `MAX_ACCOUNTS`
/// linked or queued accounts, starting where the last pass stopped. A folder that fails is skipped
/// for the rest of the pass, so it never holds back records for another folder. Takes the ledger
/// lock only to read and to update the outbox; never during I/O.
pub fn run_once(book: &Mutex<Book>, eng: &Engine, d: &Day) -> Run {
    let _scan = lock(&eng.scan);
    let mut run = Run::default();
    let mut queued: Vec<Queued> = {
        let mut b = lock(book);
        b.load(&d.month);
        b.data.shared_outbox.clone()
    };
    {
        let known = lock(&eng.clashed);
        queued.sort_by_key(|q| known.contains(&q.event.id));
    }
    let mut done: Vec<Event> = Vec::new();
    let mut clashed: Vec<Event> = Vec::new();
    let mut blocked: BTreeSet<String> = BTreeSet::new();
    let mut tried = 0usize;
    let mut error = String::new();
    for q in &queued {
        // Already written and read back: waits for a merge of its account to see it there.
        if q.sent || blocked.contains(&q.folder) {
            continue;
        }
        if tried == PUBLISH_PER_PASS {
            run.more = true;
            break;
        }
        tried += 1;
        match write_event(&q.folder, &q.event) {
            Ok(Wrote::New | Wrote::Same | Wrote::Superseded) => done.push(q.event.clone()),
            Ok(Wrote::Conflict) => clashed.push(q.event.clone()),
            Err(e) => {
                run.failed = true;
                blocked.insert(q.folder.clone());
                error = reason(&e);
            }
        }
    }
    lock(&eng.clashed).extend(clashed.iter().map(|e| e.id.clone()));
    // Published records leave the queue only once a stored merge of their own account and folder
    // has found them there, so the figures never miss a record in between, whichever accounts this
    // pass reads and however much of a folder is left to read (a record in both places counts once).
    let (pairs, outbox, lost) = {
        let mut b = lock(book);
        b.load(&d.month);
        let mut all: BTreeSet<(String, String)> = b.data.shared_links.values().map(|l| (l.account.clone(), l.folder.clone())).collect();
        all.extend(b.data.shared_outbox.iter().map(|q| (q.event.account.clone(), q.folder.clone())));
        // The account each linked one replaced, if any: read too, so what reaches it after the
        // rotation shows here.
        {
            let mut st = lock(&eng.store);
            st.load();
            let prev: Vec<(String, String)> = b.data.shared_links.values().filter_map(|l| st.cache.accounts.get(&key(&l.account, &l.folder)).map(|s| (s, &l.folder))).flat_map(|(s, f)| chain(&st.cache, s, &b.data.shared_outbox).into_iter().map(move |p| (p, f.clone()))).collect();
            all.extend(prev);
        }
        let all: Vec<(String, String)> = all.into_iter().collect();
        let n = all.len();
        run.cycle = n.div_ceil(MAX_ACCOUNTS);
        let start = if n > MAX_ACCOUNTS { eng.cursor.fetch_add(MAX_ACCOUNTS, Ordering::SeqCst) % n } else { 0 };
        let pairs: Vec<(String, String)> = (0..n.min(MAX_ACCOUNTS)).map(|i| all[(start + i) % n].clone()).collect();
        (pairs, b.data.shared_outbox.clone(), b.data.shared_lost.clone())
    };
    let mut budget = MAX_READ_PER_PASS;
    let mut delivered: Vec<Event> = Vec::new();
    let now = usage::now_ms();
    let snapshot: Vec<Seen> = {
        let mut st = lock(&eng.store);
        st.load();
        pairs.iter().map(|(a, f)| st.cache.accounts.get(&key(a, f)).cloned().unwrap_or(Seen { folder: f.clone(), account: a.clone(), ..Seen::default() })).collect()
    };
    let mut results = Vec::new();
    let known_clash = lock(&eng.clashed).clone();
    let mut absent: Vec<Event> = Vec::new();
    for mut s in snapshot {
        scan(&mut s, &mut budget, false);
        s.last_try = now;
        if s.unreadable {
            run.failed = true;
            if error.is_empty() {
                error = if s.why.is_empty() || s.why == UNAVAILABLE { "The shared folder can't be read.".into() } else { reason(&s.why) };
            }
        }
        if s.backlog > 0 {
            run.backlog = true;
        }
        if !s.unreadable && s.backlog == 0 {
            s.last_merge = now;
            let prior = {
                let st = lock(&eng.store);
                prior_figures(&st.cache, &s, &outbox)
            };
            let f = compose(&s, &outbox, lost.get(&s.account).copied().unwrap_or(0), &prior);
            if f.complete() {
                s.verified = Some(Figures { at: now, ..f });
            }
        }
        let whole = !s.unreadable && s.backlog == 0 && !s.limit;
        for q in outbox.iter().filter(|q| q.event.account == s.account && q.folder == s.folder) {
            if delivered_in(&s, &q.event, &known_clash) {
                delivered.push(q.event.clone());
            } else if q.sent && whole {
                // Written earlier but not in the folder now (removed there): published again.
                absent.push(q.event.clone());
            }
        }
        results.push(s);
    }
    {
        let mut st = lock(&eng.store);
        st.load();
        for s in results {
            st.cache.accounts.insert(key(&s.account, &s.folder), s);
        }
        // Accounts no longer linked or queued are forgotten after a while (bounded cache).
        while st.cache.accounts.len() > MAX_LINKS * 2 {
            let oldest = st.cache.accounts.iter().min_by_key(|(_, s)| s.last_try).map(|(k, _)| k.clone()).unwrap_or_default();
            st.cache.accounts.remove(&oldest);
        }
        // Delivered records leave the queue only once the merge that found them is on disk:
        // otherwise, after a restart, neither the cache nor the queue would hold them.
        if !st.save() {
            run.failed = true;
            if error.is_empty() {
                error = CACHE_UNSAVED.into();
            }
            done.extend(delivered.drain(..));
        }
        st.error = error;
    }
    if !delivered.is_empty() || !done.is_empty() || !absent.is_empty() {
        let mut b = lock(book);
        b.load(&d.month);
        b.data.shared_outbox.retain(|q| !delivered.contains(&q.event));
        for q in b.data.shared_outbox.iter_mut() {
            if done.contains(&q.event) {
                q.sent = true;
            } else if absent.contains(&q.event) {
                q.sent = false;
            }
        }
        let _ = b.save();
        let mut c = lock(&eng.clashed);
        for e in &delivered {
            c.remove(&e.id);
        }
    }
    if !absent.is_empty() {
        run.more = true;
    }
    run
}

/// A queued event the folder (as read) already holds: identical; or this PC's unknown-usage
/// marker where the folder has the final settlement under its ID; or contents that clash under
/// its ID once a correction there accounts for that ID.
fn delivered_in(s: &Seen, ev: &Event, known_clash: &BTreeSet<String>) -> bool {
    let evs = || s.files.values().filter_map(|f| f.ev.as_ref());
    evs().any(|e| e == ev)
        || (ev.marker() && evs().any(|e| e.id == ev.id && e.kind == "spend" && !e.marker()))
        || (known_clash.contains(&ev.id) && evs().any(|e| e.kind == "correct" && e.covers.binary_search(&ev.id).is_ok()))
}

/// Asks for publication and a merge. Coalesced: one worker at a time; a request while it runs
/// makes it run once more. Further bounded passes follow while records or accounts are left over
/// (`MAX_PASSES`); retries after a failure are bounded (`RETRY_MS`); then nothing runs until the
/// next settlement, settings change, visit to Settings or refresh. No idle work.
pub fn kick() {
    kick_in(usage::global(), engine());
}

fn kick_in(book: &'static Mutex<Book>, eng: &'static Engine) {
    if eng.running.swap(true, Ordering::SeqCst) {
        eng.again.store(true, Ordering::SeqCst);
        return;
    }
    std::thread::spawn(move || work(book, eng, &mut |ms| std::thread::sleep(std::time::Duration::from_millis(ms))));
}

/// The worker's loop (`sleep` waits between retries). Returns the passes run.
fn work(book: &'static Mutex<Book>, eng: &'static Engine, sleep: &mut dyn FnMut(u64)) -> usize {
    let mut tries = 0usize;
    let mut passes = 0usize;
    loop {
        eng.again.store(false, Ordering::SeqCst);
        let r = run_once(book, eng, &usage::today());
        passes += 1;
        if (r.backlog || r.more || passes < r.cycle) && passes < MAX_PASSES {
            continue;
        }
        if r.failed && tries < RETRY_MS.len() {
            sleep(RETRY_MS[tries]);
            tries += 1;
            continue;
        }
        if eng.again.swap(false, Ordering::SeqCst) && passes < MAX_PASSES * 2 {
            continue;
        }
        break;
    }
    eng.running.store(false, Ordering::SeqCst);
    if eng.again.swap(false, Ordering::SeqCst) {
        kick_in(book, eng);
    }
    passes
}

/// What a correction or rotation is checked against: the merged figures, the IDs it would cover,
/// and this PC's queue and lost count for the account when the merge began.
#[derive(Clone, Debug)]
pub struct Merged {
    pub figures: Figures,
    pub ids: BTreeSet<String>,
    queued: BTreeSet<String>,
    lost: u64,
    /// This PC's revision of the account (`Data::shared_rev`) when the merge began.
    rev: u64,
}

impl Merged {
    /// False when this PC queued a record for the account, or counted one as lost, since the
    /// merge began: checked against the durable revision, so a settlement already published and
    /// gone from the queue again still counts as a change.
    fn local_unchanged(&self, d: &Data, account: &str) -> bool {
        rev(d, account) == self.rev && d.shared_outbox.iter().filter(|q| q.event.account == account).all(|q| self.queued.contains(&q.event.id)) && d.shared_lost.get(account).copied().unwrap_or(0) == self.lost
    }

    /// The IDs to name in `marks`: covered while only an unknown-usage marker.
    fn marks(&self) -> Vec<String> {
        self.figures.marks.iter().filter(|m| self.ids.contains(*m)).cloned().collect()
    }
}

/// A full merge of one account now (for a correction or rotation): reads everything new, up to
/// the account limit. Err when the folder couldn't be read completely.
pub fn merge_now(book: &Mutex<Book>, eng: &Engine, account: &str, folder: &str, d: &Day) -> Result<Merged, String> {
    let _scan = lock(&eng.scan);
    let (outbox, lost, rev0) = {
        let mut b = lock(book);
        b.load(&d.month);
        (b.data.shared_outbox.clone(), b.data.shared_lost.get(account).copied().unwrap_or(0), rev(&b.data, account))
    };
    let blank = |a: &str| Seen { folder: folder.into(), account: a.into(), ..Seen::default() };
    let mut s = {
        let mut st = lock(&eng.store);
        st.load();
        st.cache.accounts.get(&key(account, folder)).cloned().unwrap_or_else(|| blank(account))
    };
    let mut budget = MAX_ACCOUNT_FILES;
    scan(&mut s, &mut budget, true);
    let now = usage::now_ms();
    s.last_try = now;
    // The accounts this one replaced are read again too, back along the chain: what reached them
    // after their rotation counts here until a correction names it.
    let mut prev: Vec<Seen> = Vec::new();
    let mut cur = predecessor(&s, &outbox);
    while let Some(p) = cur.filter(|p| prev.len() < MAX_CHAIN && *p != account && prev.iter().all(|x| x.account != *p)) {
        let mut ps = lock(&eng.store).cache.accounts.get(&key(&p, folder)).cloned().unwrap_or_else(|| blank(&p));
        let mut budget = MAX_ACCOUNT_FILES;
        scan(&mut ps, &mut budget, true);
        ps.last_try = now;
        if !ps.unreadable && ps.backlog == 0 {
            ps.last_merge = now;
        }
        cur = predecessor(&ps, &outbox);
        prev.push(ps);
    }
    let prior = {
        let mut st = lock(&eng.store);
        for ps in &prev {
            st.cache.accounts.insert(key(&ps.account, folder), ps.clone());
        }
        prior_figures(&st.cache, &s, &outbox)
    };
    let ok = !s.unreadable && s.backlog == 0 && !s.limit;
    let (why, limit) = (s.why.clone(), s.limit);
    if !s.unreadable && s.backlog == 0 {
        s.last_merge = now;
    }
    let f = compose(&s, &outbox, lost, &prior);
    if f.complete() {
        s.verified = Some(Figures { at: now, ..f.clone() });
    }
    let ids = ids_now(&s, &outbox, &f);
    let known_clash = lock(&eng.clashed).clone();
    let delivered: Vec<Event> = outbox.iter().filter(|q| q.event.account == account && q.folder == folder && delivered_in(&s, &q.event, &known_clash)).map(|q| q.event.clone()).collect();
    let saved = {
        let mut st = lock(&eng.store);
        st.cache.accounts.insert(key(account, folder), s);
        let ok = st.save();
        if !ok {
            st.error = CACHE_UNSAVED.into();
        }
        ok
    };
    // Records this merge found in the folder leave the queue once the merge is on disk; until
    // then they stay, marked as written.
    if !delivered.is_empty() {
        let mut b = lock(book);
        b.load(&d.month);
        if saved {
            b.data.shared_outbox.retain(|q| !delivered.contains(&q.event));
        } else {
            for q in b.data.shared_outbox.iter_mut().filter(|q| delivered.contains(&q.event)) {
                q.sent = true;
            }
        }
        let _ = b.save();
    }
    if !ok {
        if why == REDIRECTED {
            return Err(reason(REDIRECTED));
        }
        if limit {
            return Err(AT_LIMIT.into());
        }
        return Err("The shared folder couldn't be read completely, so nothing was changed. Check the folder and try again.".into());
    }
    let queued = outbox.iter().filter(|q| q.event.account == account).map(|q| q.event.id.clone()).collect();
    Ok(Merged { figures: f, ids, queued, lost, rev: rev0 })
}

/* ---------------- owner actions (called under the account lock) ---------------- */

/// The read cache couldn't be saved: delivered records stay queued (and counted once) until it is.
const CACHE_UNSAVED: &str = "This PC couldn't save what it has read of the shared folder, so records it sent stay in its queue until it can. The estimate still counts each one once.";
const STALE_VIEW: &str = "The shared figures changed since you looked at them, so nothing was changed. Check the estimate (it has been refreshed) and try again.";
/// At the read limit nothing can be reconciled in the account itself.
const AT_LIMIT: &str = "This account has more records than notepad.md reads, so it can't be corrected or rotated. Choose Use local balance, then create a new account in the folder with the balance shown on the provider's billing page.";

fn rollback(b: &mut Book, before: &Data) -> Result<(), String> {
    if b.save().is_err() {
        b.data = before.clone();
        return Err("The usage file couldn't be saved, so nothing was changed.".into());
    }
    Ok(())
}

/// Creates a shared account (its folder already made by `prepare_account`) with an opening
/// balance, and links the identity to it.
pub fn create(b: &mut Book, identity: &str, cred: &str, folder: &str, account: &str, amount: i64, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    if cred == usage::NO_TAG || !hex32(account) || !(0..=MAX_BALANCE_MICRO).contains(&amount) {
        return Err(usage::BALANCE_RANGE.into());
    }
    let before = b.data.clone();
    let ev = Event::new(account, "open", amount, usage::now_ms());
    if !try_queue(&mut b.data, folder, ev) {
        return Err(FULL.into());
    }
    b.data.shared_links.insert(identity.into(), Link { account: account.into(), folder: folder.into(), cred: cred.into(), at: usage::now_ms() });
    rollback(b, &before)
}

const FULL: &str = "The queue of records waiting for the shared folder is full. Make the folder available (or export the queued records) first.";

/// Links the identity to an existing account. Nothing is written to the shared folder: joining
/// brings no balance and no local history.
pub fn join(b: &mut Book, identity: &str, cred: &str, folder: &str, account: &str, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    if cred == usage::NO_TAG || !hex32(account) {
        return Err("Choose a shared account to join.".into());
    }
    match inside(folder, Some(account), false) {
        Ok(_) => {}
        Err(REDIRECTED) => return Err(reason(REDIRECTED)),
        Err(_) => return Err("That shared account isn't in this folder.".into()),
    }
    let before = b.data.clone();
    if b.data.shared_links.len() >= MAX_LINKS && !b.data.shared_links.contains_key(identity) {
        return Err("Too many shared links.".into());
    }
    b.data.shared_links.insert(identity.into(), Link { account: account.into(), folder: folder.into(), cred: cred.into(), at: usage::now_ms() });
    rollback(b, &before)
}

/// Back to the local balance. The local ledger was kept all along; queued events stay bound to
/// their account and are still published.
pub fn leave(b: &mut Book, identity: &str, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    let before = b.data.clone();
    if b.data.shared_links.remove(identity).is_none() {
        return Ok(());
    }
    rollback(b, &before)
}

/// After a key replacement: the owner confirms the new key belongs to the same shared account.
pub fn confirm(b: &mut Book, identity: &str, cred: &str, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    if cred == usage::NO_TAG {
        return Err("The saved key can't be read. Enter the key again first.".into());
    }
    let before = b.data.clone();
    let l = b.data.shared_links.get_mut(identity).ok_or("This profile isn't linked to a shared account.")?;
    l.cred = cred.into();
    l.at = usage::now_ms();
    rollback(b, &before)
}

fn linked<'a>(b: &'a Book, identity: &str, cred: &str) -> Result<&'a Link, String> {
    match b.data.shared_links.get(identity) {
        Some(l) if l.cred == cred && cred != usage::NO_TAG => Ok(l),
        Some(_) => Err("The key changed: confirm the shared account first.".into()),
        None => Err("This profile isn't linked to a shared account.".into()),
    }
}

/// Adds a top-up (top-ups from any installation sum).
pub fn topup(b: &mut Book, identity: &str, cred: &str, amount: i64, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    if !(1..=MAX_BALANCE_MICRO).contains(&amount) {
        return Err("Enter a top-up from $0.01 to $1,000,000, with at most two decimal places.".into());
    }
    let l = linked(b, identity, cred)?.clone();
    let before = b.data.clone();
    if !try_queue(&mut b.data, &l.folder, Event::new(&l.account, "topup", amount, usage::now_ms())) {
        return Err(FULL.into());
    }
    rollback(b, &before)
}

/// An absolute correction after `merge_now` (`m`). `seen`: the figures' head token the owner was
/// looking at; it must equal the merge's (record contents, conflicts and incomplete state), and
/// nothing may have been queued or lost on this PC since the merge. Covers exactly the IDs the
/// merge accounted for.
pub fn correct(b: &mut Book, identity: &str, cred: &str, amount: i64, seen: &str, m: &Merged, merged_at: u64, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    if !(0..=MAX_BALANCE_MICRO).contains(&amount) {
        return Err(usage::BALANCE_RANGE.into());
    }
    let l = linked(b, identity, cred)?.clone();
    if usage::now_ms().saturating_sub(merged_at) > RECENT_MERGE_MS {
        return Err("The shared figures are out of date. Refresh, then enter the correction again.".into());
    }
    if m.figures.head != seen || !m.local_unchanged(&b.data, &l.account) {
        return Err(STALE_VIEW.into());
    }
    let covers = &m.ids;
    if covers.len() > MAX_COVERS {
        return Err("This account has too many records to correct. Rotate it to a new account instead.".into());
    }
    let mut ev = Event::new(&l.account, "correct", amount, usage::now_ms());
    ev.heads = m.figures.heads.clone();
    ev.heads.retain(|h| covers.contains(h));
    ev.covers = covers.iter().cloned().collect();
    ev.marks = m.marks();
    if ev.bytes().len() as u64 > MAX_CORRECTION_BYTES {
        return Err("This account has too many records to correct. Rotate it to a new account instead.".into());
    }
    if !ev.check(&l.account) {
        return Err("The correction couldn't be made.".into());
    }
    let before = b.data.clone();
    if !try_queue(&mut b.data, &l.folder, ev) {
        return Err(FULL.into());
    }
    // The owner has reconciled: requests this PC couldn't queue are accounted for.
    b.data.shared_lost.remove(&l.account);
    rollback(b, &before)
}

/// Rotation: the old account gets a `rotate` event naming the new one and the exact old-account
/// events its balance includes (anything outside that snapshot is flagged as arriving after it);
/// the new one (folder made by `prepare_account`) an opening balance of exactly the reconciled
/// estimate. Needs complete figures, a balance a new account can start with (zero or more), and
/// room in the old account for the rotation record, so other PCs can still read it. Every link of
/// this installation to the old account moves; the old account's files stay.
pub fn rotate(b: &mut Book, identity: &str, cred: &str, seen: &str, m: &Merged, merged_at: u64, new_account: &str, d: &Day) -> Result<(), String> {
    b.load(&d.month);
    let l = linked(b, identity, cred)?.clone();
    let merged = &m.figures;
    if usage::now_ms().saturating_sub(merged_at) > RECENT_MERGE_MS || merged.head != seen || !m.local_unchanged(&b.data, &l.account) {
        return Err(STALE_VIEW.into());
    }
    if !merged.complete() {
        return Err("The shared estimate is incomplete. Reconcile it with a correction before rotating.".into());
    }
    if !merged.rotated_to.is_empty() {
        return Err("This account has already been rotated.".into());
    }
    if b.data.shared_outbox.iter().any(|q| q.event.account == l.account) {
        return Err("Records for this account are still waiting to be sent. Refresh once they've been sent, then rotate.".into());
    }
    if merged.balance < 0 {
        return Err("The shared balance is below zero, and a new account can't start below zero. Add a top-up, or use Set balance with the amount on the provider's billing page, then start the new account.".into());
    }
    if merged.balance > MAX_BALANCE_MICRO {
        return Err("The shared balance is above $1,000,000, which a new account can't start with. Use Set balance with the amount on the provider's billing page first.".into());
    }
    if m.ids.len() > MAX_COVERS {
        return Err(AT_LIMIT.into());
    }
    let carried = merged.balance;
    let at = usage::now_ms();
    let mut r = Event::new(&l.account, "rotate", carried, at);
    r.to = new_account.into();
    r.covers = m.ids.iter().cloned().collect();
    r.marks = m.marks();
    if r.bytes().len() as u64 > MAX_CORRECTION_BYTES {
        return Err(AT_LIMIT.into());
    }
    if merged.files as usize + 1 > MAX_ACCOUNT_FILES || merged.bytes + r.bytes().len() as u64 > MAX_ACCOUNT_BYTES {
        return Err(AT_LIMIT.into());
    }
    let mut o = Event::new(new_account, "open", carried, at);
    o.to = l.account.clone();
    if !r.check(&l.account) || !o.check(new_account) {
        return Err("The new account couldn't be started.".into());
    }
    let before = b.data.clone();
    if !(try_queue(&mut b.data, &l.folder, r) && try_queue(&mut b.data, &l.folder, o)) {
        b.data = before;
        return Err(FULL.into());
    }
    for v in b.data.shared_links.values_mut() {
        if v.account == l.account && v.folder == l.folder {
            v.account = new_account.into();
        }
    }
    rollback(b, &before)
}

/// Writes every queued record into `dest` with the shared layout, for moving by hand (recovery).
/// The queue is kept; a record later found in the account's folder leaves it.
pub fn export(book: &Mutex<Book>, dest: &str, d: &Day) -> Result<u64, String> {
    let dest = check_folder(dest)?;
    let q = {
        let mut b = lock(book);
        b.load(&d.month);
        b.data.shared_outbox.clone()
    };
    let mut n = 0u64;
    for x in &q {
        match write_event(&dest, &x.event) {
            Ok(Wrote::New | Wrote::Same) => n += 1,
            Ok(_) => {}
            Err(e) if e == REDIRECTED || e == UNSAFE => return Err(reason(&e)),
            Err(_) => return Err("The queued records couldn't all be written to that folder.".into()),
        }
    }
    Ok(n)
}

/* ---------------- status ---------------- */

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    /// "local", "shared", or "paused" (linked, but the key changed since).
    pub mode: &'static str,
    pub account: String,
    pub folder: String,
    /// Figures from what has been read plus this PC's queue (None before the first merge).
    pub figures: Option<Figures>,
    pub verified: Option<Figures>,
    pub last_merge: u64,
    pub last_try: u64,
    pub stale: bool,
    pub syncing: bool,
    pub error: String,
    /// All queued records (every account) and whether the queue is near or at its limit.
    pub outbox: u64,
    pub outbox_warn: bool,
    pub outbox_full: bool,
    /// The account has reached 4,000 files or 80% of the byte cap: Settings suggests rotating.
    pub near_limit: bool,
    /// Plain-words reasons the estimate is incomplete.
    pub messages: Vec<String>,
    /// The result of an action that has nothing else to show (export).
    pub notice: String,
}

fn n_records(n: u64) -> String {
    if n == 1 { "1 record".into() } else { format!("{n} records") }
}

pub fn messages(f: &Figures) -> Vec<String> {
    let mut m = Vec::new();
    for i in &f.issues {
        m.push(match i.as_str() {
            "conflict" => format!("{} share an ID with different contents. They aren't counted until a correction covers them.", n_records(f.conflicts)),
            "malformed" => format!("{} in the account's folder couldn't be read as accounting records.", if f.malformed == 1 { "1 file".to_string() } else { format!("{} files", f.malformed) }),
            "missing" => format!("{} read earlier {} no longer in the folder.", n_records(f.missing), if f.missing == 1 { "is" } else { "are" }),
            "backlog" => format!("{} still to be read.", n_records(f.backlog)),
            "limit" => AT_LIMIT.into(),
            "unreadable" => "The shared folder can't be read.".into(),
            "lost" => format!("{} on this PC couldn't be added to the shared account (the queue was full).", if f.lost == 1 { "1 request".to_string() } else { format!("{} requests", f.lost) }),
            "branches" => "Corrections were made on different PCs without seeing each other. Enter a correction to reconcile them.".into(),
            "late" => format!("{} made before the latest correction arrived after it. Enter a correction if the balance you entered already included them.", n_records(f.late)),
            "noopen" => "The account's opening balance hasn't arrived yet.".into(),
            "opens" => "The account has more than one opening balance. Enter a correction to reconcile it.".into(),
            "afterRotation" => format!("{} {} added after this account was replaced.", n_records(f.after_rotation), if f.after_rotation == 1 { "was" } else { "were" }),
            "rotations" => "The account was replaced more than once.".into(),
            "unreconciled" => format!(
                "{} arrived after a correction or rotation that counted {} as unknown usage ({} of spending). {} deducted: check the balance on the provider's billing page and enter a correction.",
                if f.unreconciled == 1 { "1 final settlement".to_string() } else { format!("{} final settlements", f.unreconciled) },
                if f.unreconciled == 1 { "it" } else { "them" },
                usage::fmt_cents(f.unreconciled_micro),
                if f.unreconciled == 1 { "It isn't" } else { "They aren't" }
            ),
            "predecessor" => "The account this one replaced hasn't been read completely, or doesn't name this one as its new account, so records that reach it late can't be shown here. Make sure the shared folder is available and Refresh. Starting another new account waits until it can be checked.".into(),
            "chain" => format!("This account follows more than {MAX_CHAIN} replacements in this folder, and the oldest is no longer checked for late records. Use local balance, then create a new account with the provider's figure."),
            "previous" => format!(
                "{} reached the account this one replaced after it was rotated ({} of spending). {} deducted here: check the balance on the provider's billing page and enter a correction.",
                n_records(f.prior),
                usage::fmt_cents(f.prior_micro),
                if f.prior == 1 { "It isn't" } else { "They aren't" }
            ),
            "range" => "The figures are out of range.".into(),
            _ => "The estimate is incomplete.".into(),
        });
    }
    m
}

/// The status of an identity's shared link. Takes the store lock under the ledger lock (that
/// order everywhere).
pub fn view(b: &mut Book, eng: &Engine, identity: Option<&str>, cred: Option<&str>, d: &Day) -> View {
    b.load(&d.month);
    let outbox = b.data.shared_outbox.len() as u64;
    let mut v = View {
        mode: "local",
        syncing: eng.syncing(),
        outbox,
        outbox_warn: outbox >= WARN_OUTBOX as u64,
        outbox_full: outbox >= MAX_OUTBOX as u64 || outbox_bytes(&b.data) + 4 * MAX_EVENT_BYTES as usize > MAX_OUTBOX_BYTES,
        ..View::default()
    };
    let Some(l) = identity.and_then(|i| b.data.shared_links.get(i)).cloned() else {
        v.error = lock(&eng.store).error.clone();
        return v;
    };
    v.mode = if cred.is_some_and(|c| c == l.cred && c != usage::NO_TAG) { "shared" } else { "paused" };
    v.account = l.account.clone();
    v.folder = l.folder.clone();
    let lost = b.data.shared_lost.get(&l.account).copied().unwrap_or(0);
    let mut st = lock(&eng.store);
    st.load();
    v.error = st.error.clone();
    let s = st.cache.accounts.get(&key(&l.account, &l.folder)).cloned().unwrap_or(Seen { folder: l.folder.clone(), account: l.account.clone(), ..Seen::default() });
    let prior = prior_figures(&st.cache, &s, &b.data.shared_outbox);
    drop(st);
    let f = compose(&s, &b.data.shared_outbox, lost, &prior);
    v.near_limit = f.files as usize >= WARN_ACCOUNT_FILES || f.bytes * 5 >= MAX_ACCOUNT_BYTES * 4;
    v.last_merge = s.last_merge;
    v.last_try = s.last_try;
    v.stale = s.last_merge == 0 || usage::now_ms().saturating_sub(s.last_merge) > STALE_MS;
    v.verified = s.verified.clone();
    v.messages = messages(&f);
    if s.last_merge == 0 && s.files.is_empty() {
        // Not read yet: nothing to show but this PC's own queue.
        v.messages = vec!["Not merged yet.".into()];
    }
    v.figures = Some(f);
    v
}

/// The shared estimate as the status bar's balance (informational; never refuses anything).
pub fn as_balance(v: &View, local: &usage::BalanceView) -> Option<usage::BalanceView> {
    let f = v.figures.as_ref().filter(|_| v.mode == "shared")?;
    let base = usage::BalanceView { available: true, shared: true, degraded: local.degraded, in_flight: local.in_flight, ..usage::BalanceView::default() };
    if !f.opened {
        return Some(usage::BalanceView { text: "Not configured".into(), uncertain: true, ..base });
    }
    let shown = f.balance.max(0) / 10_000 * 10_000;
    Some(usage::BalanceView {
        configured: true,
        spent: f.spent,
        remaining: Some(f.balance),
        text: usage::fmt_cents(shown),
        exhausted: shown == 0,
        uncertain: !f.complete() || f.unknown > 0 || f.partial > 0 || v.stale || local.degraded,
        unknown: f.unknown,
        partial: f.partial,
        stale: v.stale,
        ..base
    })
}

#[cfg(test)]
mod tests;
