//! The Vault: one folder the user picked, shown as a tree at the left. Everything here works on
//! ordinary files and folders; there is no index, database or settings folder inside the Vault.
//!
//! Safety rules used by every command below (docs/VAULT_SAFETY.md explains them for users):
//! - Nothing is ever overwritten: creating, renaming, copying and moving all fail (or pick a free
//!   "X copy" name when asked to) if the target name is taken. Renames and moves go through
//!   MoveFileExW without MOVEFILE_REPLACE_EXISTING, so even a file that appears between the check
//!   and the move is not replaced.
//! - Links are never followed. A link is a reparse point whose tag is a "name surrogate": symbolic
//!   links, junctions and volume mount points. (Other reparse points, such as OneDrive
//!   placeholders, are ordinary files and folders.) Every command that works inside the Vault opens
//!   the folder it works in and asks Windows for that open folder's real path
//!   (GetFinalPathNameByHandleW). If that is not the Vault folder's own real path plus the expected
//!   names, the path runs through a link somewhere, and the command refuses. The open handle does
//!   not let anyone else rename or delete the folder, so it can't be swapped for a link while the
//!   command uses it.
//! - Cross-drive moves copy into a private staging name, compare every file byte for byte, every
//!   folder and every name, and only then remove the original. The original's files are held
//!   open with write and delete sharing denied from the first read until they are removed, so
//!   nothing can change them in between. Anything that can't be carried over exactly (links,
//!   alternate data streams, hard links, encrypted files) makes the move refuse before anything is
//!   written. The result says exactly what happened: moved, copied (original kept) or partly
//!   removed.
//! - Copies are built under a temporary hidden name and only renamed into place once complete and
//!   checked, so a failed copy never leaves a half-copied folder that looks finished.
//! - Delete goes to the Recycle Bin. Where a drive has none (network shares, USB sticks) the page is
//!   told so and asks for an explicit "delete permanently" first. A link is removed on its own
//!   (the folder or file it points to is not touched).

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::AsRawHandle;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use tauri::Emitter;

use crate::fileio::friendly_error;

const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
const FILE_ATTRIBUTE_SYSTEM: u32 = 0x4;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
const FILE_ATTRIBUTE_ARCHIVE: u32 = 0x20;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const FILE_ATTRIBUTE_NOT_CONTENT_INDEXED: u32 = 0x2000;
const FILE_ATTRIBUTE_ENCRYPTED: u32 = 0x4000;
/// Reparse tags with this bit stand for another name (links, junctions, mount points).
const IO_REPARSE_TAG_NAME_SURROGATE: u32 = 0x2000_0000;
const ERROR_NOT_SAME_DEVICE: i32 = 17;

/// Most entries one folder listing returns (the rest are reported as cut off).
const MAX_LIST: usize = 20_000;
/// Searches stop after looking at this many files and folders.
const MAX_VISIT: usize = 300_000;
const MAX_NAME_RESULTS: usize = 500;
const MAX_CONTENT_FILES: usize = 300;
const MAX_LINES_PER_FILE: usize = 5;
/// Files bigger than this are not searched inside (they still open normally). Enforced while
/// reading too, so a file that grows after it was listed can't take more.
const MAX_SEARCH_FILE_BYTES: u64 = 20 * 1024 * 1024;
/// Very long lines are matched in pieces of this many characters (plus an overlap), so one huge
/// line never needs more than this much working memory. Columns stay exact.
const LINE_CHUNK: usize = 64 * 1024;
/// At most this many searches read the disk at the same time; newer ones wait (older ones are
/// always cancelled first, so the wait is short).
const MAX_SEARCH_WORKERS: usize = 2;
/// A cross-drive move or a copy of more items than this is refused (use Explorer instead).
const MAX_TREE_ITEMS: usize = 50_000;

/// Text files whose contents Search > Contents looks in (lower case, without the dot).
const TEXT_EXTS: &[&str] = &[
    "md", "markdown", "mdown", "mkd", "txt", "text", "log", "bbcode", "bb", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "xml",
    "ini", "cfg", "conf", "properties", "env", "csv", "tsv", "html", "htm", "css", "js", "mjs", "ts", "py", "rs", "ps1", "psm1", "bat",
    "cmd", "sh", "sql", "c", "h", "cpp", "hpp", "cs", "java", "go", "rb", "php", "lua", "reg", "tex", "rst", "adoc", "org",
];

const LINK_MSG: &str = "That is a link (a junction or symbolic link), or it is reached through one. The Vault never follows links.";
const OUTSIDE_MSG: &str = "That is not inside the Vault folder.";

mod win {
    use std::ffi::c_void;
    pub const FILE_READ_DATA: u32 = 0x1;
    pub const FILE_READ_ATTRIBUTES: u32 = 0x80;
    pub const FILE_WRITE_ATTRIBUTES: u32 = 0x100;
    pub const DELETE: u32 = 0x1_0000;
    pub const SYNCHRONIZE: u32 = 0x10_0000;
    pub const GENERIC_READ: u32 = 0x8000_0000;
    pub const SHARE_READ: u32 = 1;
    pub const SHARE_WRITE: u32 = 2;
    pub const SHARE_DELETE: u32 = 4;
    pub const FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
    pub const FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
    pub const FILE_BASIC_INFO_CLASS: i32 = 0;
    pub const FILE_DISPOSITION_INFO_CLASS: i32 = 4;
    pub const FILE_ATTRIBUTE_TAG_INFO_CLASS: i32 = 9;
    pub const FILE_DISPOSITION_INFO_EX_CLASS: i32 = 21;

    #[repr(C)]
    #[derive(Default)]
    pub struct ByHandleInfo {
        pub attrs: u32,
        pub ctime: [u32; 2],
        pub atime: [u32; 2],
        pub mtime: [u32; 2],
        pub volume: u32,
        pub size_hi: u32,
        pub size_lo: u32,
        pub links: u32,
        pub index_hi: u32,
        pub index_lo: u32,
    }
    #[repr(C)]
    #[derive(Default)]
    pub struct AttrTag {
        pub attrs: u32,
        pub tag: u32,
    }
    #[repr(C)]
    pub struct FindStreamData {
        pub size: i64,
        pub name: [u16; 296],
    }
    #[repr(C)]
    #[derive(Default)]
    pub struct BasicInfo {
        pub ctime: i64,
        pub atime: i64,
        pub mtime: i64,
        pub change: i64,
        pub attrs: u32,
    }

    #[link(name = "kernel32")]
    extern "system" {
        pub fn MoveFileExW(existing: *const u16, new: *const u16, flags: u32) -> i32;
        pub fn GetDriveTypeW(root: *const u16) -> u32;
        pub fn GetFileInformationByHandle(h: isize, info: *mut ByHandleInfo) -> i32;
        pub fn GetFileInformationByHandleEx(h: isize, class: i32, info: *mut c_void, size: u32) -> i32;
        pub fn SetFileInformationByHandle(h: isize, class: i32, info: *const c_void, size: u32) -> i32;
        pub fn GetFinalPathNameByHandleW(h: isize, buf: *mut u16, len: u32, flags: u32) -> u32;
        pub fn FindFirstStreamW(path: *const u16, level: i32, data: *mut FindStreamData, flags: u32) -> isize;
        pub fn FindNextStreamW(h: isize, data: *mut FindStreamData) -> i32;
        pub fn FindClose(h: isize) -> i32;
        pub fn SetFileAttributesW(path: *const u16, attrs: u32) -> i32;
    }
    #[link(name = "shlwapi")]
    extern "system" {
        pub fn StrCmpLogicalW(a: *const u16, b: *const u16) -> i32;
    }
}

fn wide(s: &std::ffi::OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

/// `\\?\` form of an absolute path, so long paths work in the raw Windows calls below.
fn wide_long(p: &Path) -> Vec<u16> {
    let s = p.as_os_str().to_string_lossy();
    let v = if s.starts_with(r"\\?\") {
        s.into_owned()
    } else if let Some(r) = s.strip_prefix(r"\\") {
        format!(r"\\?\UNC\{r}")
    } else if s.len() > 2 && s.as_bytes()[1] == b':' {
        format!(r"\\?\{}", s.replace('/', "\\"))
    } else {
        s.into_owned()
    };
    wide(v.as_ref())
}

/// Windows Explorer's order: "file2" before "file10", case ignored.
fn natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    let (wa, wb) = (wide(a.as_ref()), wide(b.as_ref()));
    unsafe { win::StrCmpLogicalW(wa.as_ptr(), wb.as_ptr()) }.cmp(&0)
}

/// Rename / move that never replaces an existing item.
fn move_no_replace(from: &Path, to: &Path) -> std::io::Result<()> {
    let ok = unsafe { win::MoveFileExW(wide(from.as_os_str()).as_ptr(), wide(to.as_os_str()).as_ptr(), 0) };
    if ok != 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

fn h(f: &fs::File) -> isize {
    f.as_raw_handle() as isize
}

fn open_raw(p: &Path, access: u32, share: u32, extra_flags: u32) -> std::io::Result<fs::File> {
    fs::OpenOptions::new().access_mode(access).share_mode(share).custom_flags(win::FLAG_BACKUP_SEMANTICS | extra_flags).open(p)
}

fn attr_tag(f: &fs::File) -> std::io::Result<win::AttrTag> {
    let mut t = win::AttrTag::default();
    let ok = unsafe {
        win::GetFileInformationByHandleEx(h(f), win::FILE_ATTRIBUTE_TAG_INFO_CLASS, &mut t as *mut _ as *mut _, std::mem::size_of::<win::AttrTag>() as u32)
    };
    if ok == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(t)
}

fn is_link_tag(t: &win::AttrTag) -> bool {
    t.attrs & FILE_ATTRIBUTE_REPARSE_POINT != 0 && t.tag & IO_REPARSE_TAG_NAME_SURROGATE != 0
}

/// Whether `p` itself is a link (symbolic link, junction, mount point). Not followed.
pub(crate) fn link_kind(p: &Path) -> std::io::Result<bool> {
    let f = open_raw(p, win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE, win::FLAG_OPEN_REPARSE_POINT)?;
    Ok(is_link_tag(&attr_tag(&f)?))
}

/// Lower-case comparison key of a path: no `\\?\` prefix, backslashes, no trailing backslash.
pub(crate) fn key_of(s: &str) -> String {
    let s = s.replace('/', "\\");
    let s = if let Some(r) = s.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{r}")
    } else if let Some(r) = s.strip_prefix(r"\\?\") {
        r.to_string()
    } else {
        s
    };
    s.trim_end_matches('\\').to_lowercase()
}

/// The real path of what `f` has open (links resolved), as a comparison key.
pub(crate) fn final_key(f: &fs::File) -> std::io::Result<String> {
    let mut buf = vec![0u16; 512];
    loop {
        let n = unsafe { win::GetFinalPathNameByHandleW(h(f), buf.as_mut_ptr(), buf.len() as u32, 0) } as usize;
        if n == 0 {
            return Err(std::io::Error::last_os_error());
        }
        if n < buf.len() {
            buf.truncate(n);
            break;
        }
        buf.resize(n + 1, 0);
    }
    Ok(key_of(&String::from_utf16_lossy(&buf)))
}

fn lower_name(n: &std::ffi::OsStr) -> String {
    n.to_string_lossy().to_lowercase()
}

/// The names below `root` that lead to `p` (lower case), or None when `p` is not inside `root`.
/// Only plain names are accepted below the root: no "..", no ".".
fn rel_parts(root: &Path, p: &Path) -> Option<Vec<String>> {
    let comps = |x: &Path| x.components().filter(|c| !matches!(c, Component::CurDir)).map(|c| lower_name(c.as_os_str())).collect::<Vec<_>>();
    let rk = comps(root);
    let mut pc = p.components().filter(|c| !matches!(c, Component::CurDir));
    for r in &rk {
        if lower_name(pc.next()?.as_os_str()) != *r {
            return None;
        }
    }
    let mut out = Vec::new();
    for c in pc {
        match c {
            Component::Normal(n) => out.push(lower_name(n)),
            _ => return None,
        }
    }
    Some(out)
}

fn not_found_or(e: &std::io::Error, p: &Path) -> String {
    if matches!(e.raw_os_error(), Some(2) | Some(3)) {
        if link_kind(p).unwrap_or(false) {
            return LINK_MSG.into(); // a link whose target is gone
        }
        "It no longer exists.".into()
    } else {
        friendly_error(e)
    }
}

/// Opens `p` (following links) and checks that its real path is `expected`: if it is not, `p` is
/// a link or is reached through one. The handle does not share delete access, so while it is held
/// nobody can rename, delete or replace `p` (or, on NTFS, any folder above it).
fn pin_expect(p: &Path, expected: &str) -> Result<fs::File, String> {
    let f = open_raw(p, win::FILE_READ_DATA | win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE, 0)
        .map_err(|e| not_found_or(&e, p))?;
    let k = final_key(&f).map_err(|e| friendly_error(&e))?;
    if k != expected {
        return Err(LINK_MSG.into());
    }
    Ok(f)
}

/// The Vault folder, checked: it exists, is a folder and is not itself a link.
pub struct Vault {
    root: PathBuf,
    key: String,
}

impl Vault {
    pub fn open(root: &Path) -> Result<Vault, String> {
        if link_kind(root).map_err(|e| not_found_or(&e, root))? {
            return Err(format!("LINKROOT:{}", root.display()));
        }
        let f = open_raw(root, win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE, 0)
            .map_err(|e| not_found_or(&e, root))?;
        if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY == 0 {
            return Err("The Vault folder is not a folder.".into());
        }
        Ok(Vault { root: root.to_path_buf(), key: final_key(&f).map_err(|e| friendly_error(&e))? })
    }

    pub(crate) fn contains(&self, p: &Path) -> bool {
        rel_parts(&self.root, p).is_some()
    }

    /// The Vault folder as it was given.
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// The Vault folder's real path (links resolved) as a comparison key: what identifies this
    /// Vault (AI Assistant source references are only resolved against the same one).
    pub fn key(&self) -> &str {
        &self.key
    }

    /// The real path `p` must have if no link is involved.
    fn expected(&self, p: &Path) -> Option<String> {
        let parts = rel_parts(&self.root, p)?;
        let mut k = self.key.clone();
        for n in parts {
            k.push('\\');
            k.push_str(&n);
        }
        Some(k)
    }

    /// Holds a folder or file inside the Vault that is reached without any link.
    fn pin(&self, p: &Path) -> Result<fs::File, String> {
        let exp = self.expected(p).ok_or(OUTSIDE_MSG)?;
        pin_expect(p, &exp)
    }

    fn pin_dir(&self, p: &Path) -> Result<fs::File, String> {
        let f = self.pin(p)?;
        if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY == 0 {
            return Err("That is not a folder.".into());
        }
        Ok(f)
    }

    /// The folder `p` is in, held (the Vault folder itself is refused).
    fn pin_parent(&self, p: &Path) -> Result<fs::File, String> {
        match rel_parts(&self.root, p) {
            None => Err(OUTSIDE_MSG.into()),
            Some(v) if v.is_empty() => Err("The Vault folder itself can't be changed from here.".into()),
            Some(_) => self.pin_dir(p.parent().ok_or(OUTSIDE_MSG)?),
        }
    }

    /// A destination folder: inside the Vault it must be reached without links; outside (a folder
    /// the user picked in Windows' own dialog) it must not be a link itself.
    fn pin_dest(&self, p: &Path) -> Result<fs::File, String> {
        if self.contains(p) {
            return self.pin_dir(p).map_err(|e| if e == LINK_MSG { "Links can't be used as a destination: the Vault never follows links.".into() } else { e });
        }
        if link_kind(p).map_err(|e| not_found_or(&e, p))? {
            return Err("Links can't be used as a destination: the Vault never follows links.".into());
        }
        let f = open_raw(p, win::FILE_READ_DATA | win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE, 0)
            .map_err(|e| not_found_or(&e, p))?;
        if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY == 0 {
            return Err("The destination folder no longer exists.".into());
        }
        Ok(f)
    }
}

/* ---------------- opening a file from the tree or search ---------------- */

pub const SCOPE_MSG: &str = "That is not inside the folder that was searched.";

/// A file opened from the Vault tree or from Vault search: its bytes, last-modified time (ms since
/// 1970) and size, all taken from one handle.
#[derive(Debug)]
pub struct OpenedFile {
    pub bytes: Vec<u8>,
    pub mtime: u64,
    pub size: u64,
    /// The file's identity on its volume (volume serial and file index, from the same handle), or
    /// 0 when Windows doesn't report it: tells a file replaced under the same name from the original.
    pub id: u128,
}

/// Reads a file the Vault tree or Vault search pointed at. `p` must be inside the Vault and, when
/// `scope` is given (a search limited to one folder), inside that folder too. The file is opened
/// once, its real path is checked on that handle (no link anywhere on the way, see `Vault::pin`),
/// and the bytes, time and size come from the same handle. While it is held the file and the
/// folders above it can't be renamed, deleted or replaced, so the check and the read can't be
/// separated by a swap. Any file type is accepted: decoding decides whether it can be shown.
pub fn read_file(v: &Vault, scope: Option<&Path>, p: &Path, max: u64) -> Result<OpenedFile, String> {
    match rel_parts(&v.root, p) {
        Some(r) if !r.is_empty() => {}
        _ => return Err(OUTSIDE_MSG.into()),
    }
    if let Some(s) = scope {
        if !v.contains(s) {
            return Err(SCOPE_MSG.into());
        }
        match rel_parts(s, p) {
            Some(r) if !r.is_empty() => {}
            _ => return Err(SCOPE_MSG.into()),
        }
    }
    let mut f = v.pin(p)?;
    if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY != 0 {
        return Err("That is a folder, not a file".into());
    }
    #[cfg(any(test, feature = "test-hooks"))]
    if fault("open-swap").is_some() {
        // Simulated: the note's folder is moved away (to be replaced by a junction) after the
        // check. The held handle must make that fail; if it ever succeeds, say so loudly.
        if let (Some(dir), Some(name)) = (p.parent(), p.parent().and_then(|d| d.file_name())) {
            let moved = dir.with_file_name(format!("{}-swapped", name.to_string_lossy()));
            if fs::rename(dir, &moved).is_ok() {
                let _ = fs::rename(&moved, dir);
                return Err("TEST: the folder was renamed while the file was held".into());
            }
        }
    }
    let m = f.metadata().map_err(|e| friendly_error(&e))?;
    if m.len() > max {
        return Err("File is too large to open (over 100 MB)".into());
    }
    let mut bytes = Vec::with_capacity(m.len() as usize);
    (&mut f).take(max + 1).read_to_end(&mut bytes).map_err(|e| friendly_error(&e))?;
    if bytes.len() as u64 > max {
        return Err("File is too large to open (over 100 MB)".into());
    }
    let mtime = m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis() as u64).unwrap_or(0);
    Ok(OpenedFile { bytes, mtime, size: m.len(), id: file_identity(&f) })
}

/// Checks that `p` is a file inside the Vault reached without links, without reading it, and
/// returns its identity (see `OpenedFile::id`). Used to revalidate an AI Assistant source reference
/// before it is opened.
pub fn check_file(v: &Vault, p: &Path) -> Result<u128, String> {
    match rel_parts(&v.root, p) {
        Some(r) if !r.is_empty() => {}
        _ => return Err(OUTSIDE_MSG.into()),
    }
    let f = v.pin(p)?;
    if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY != 0 {
        return Err("That is a folder, not a file".into());
    }
    Ok(file_identity(&f))
}

/* ---------------- test hooks ---------------- */

// Fault injection and lower limits for tests. They exist only in test builds: unit tests set them
// per thread, and an app built with the `test-hooks` feature honours them when the process was
// started with NOTEPADMD_TEST_HOOKS set (the desktop test harness does that). A distribution build
// (no `test-hooks`) ignores the variable entirely, so no fault — saving, searching, removing or
// anything else — can be switched on there. Every use is labelled "simulated" in the test reports.
#[cfg(test)]
thread_local! {
    static TEST_FAULTS: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}
#[cfg(not(test))]
static TEST_FAULTS: Mutex<String> = Mutex::new(String::new());

fn hooks_enabled() -> bool {
    cfg!(test) || (cfg!(feature = "test-hooks") && std::env::var_os("NOTEPADMD_TEST_HOOKS").is_some())
}

fn faults() -> String {
    #[cfg(test)]
    {
        TEST_FAULTS.with(|f| f.borrow().clone())
    }
    #[cfg(not(test))]
    {
        if hooks_enabled() {
            TEST_FAULTS.lock().map(|s| s.clone()).unwrap_or_default()
        } else {
            String::new()
        }
    }
}

#[cfg(test)]
pub(crate) fn set_faults(s: &str) {
    TEST_FAULTS.with(|f| *f.borrow_mut() = s.to_string());
}

/// The value of fault `name` ("" for a flag), or None when it is not set.
pub(crate) fn fault(name: &str) -> Option<String> {
    let all = faults();
    all.split(',').find_map(|f| {
        let (k, v) = f.split_once('=').unwrap_or((f, ""));
        (k.trim() == name).then(|| v.trim().to_string())
    })
}

/// Faults that change, replace or delete files (in the Vault or beside it). These are compiled only
/// into test builds (feature `test-hooks`, or unit tests): in a distribution build the code that
/// would do it is not there, so no environment variable can turn it on.
pub(crate) const DESTRUCTIVE_FAULTS: [&str; 8] = ["open-swap", "save_race", "copy-corrupt", "source-write", "source-add", "place-taken", "wiki-swap", "ai-source-swap"];

/// Test only: sets the simulated faults and limits ("" clears them). Refused in a build without the
/// `test-hooks` feature (whatever the environment says), and in a hooks build unless the process was
/// started with NOTEPADMD_TEST_HOOKS. The destructive-fault check below is a second line of defence.
#[tauri::command]
pub fn cmd_vault_test_faults(faults: String) -> Result<(), String> {
    if !hooks_enabled() {
        return Err("Test hooks are off.".into());
    }
    if !cfg!(any(test, feature = "test-hooks")) {
        for f in faults.split(',') {
            let k = f.split_once('=').map(|(k, _)| k).unwrap_or(f).trim();
            if DESTRUCTIVE_FAULTS.contains(&k) {
                return Err(format!("The test hook {k} is not in this build."));
            }
        }
    }
    #[cfg(not(test))]
    {
        *TEST_FAULTS.lock().map_err(|e| e.to_string())? = faults;
    }
    #[cfg(test)]
    set_faults(&faults);
    Ok(())
}

#[derive(Clone, Copy, Debug)]
pub struct Limits {
    list: usize,
    visit: usize,
    names: usize,
    files: usize,
    file_bytes: u64,
    /// A property search reads every Markdown note in scope: at most this much in all...
    prop_bytes: u64,
    /// ...and for at most this long (ms).
    prop_ms: u64,
}

/// Property searches: the most note text read in all, and the longest one may run.
const MAX_PROP_BYTES: u64 = 512 * 1024 * 1024;
const MAX_PROP_MS: u64 = 60_000;

impl Default for Limits {
    fn default() -> Self {
        Limits {
            list: MAX_LIST,
            visit: MAX_VISIT,
            names: MAX_NAME_RESULTS,
            files: MAX_CONTENT_FILES,
            file_bytes: MAX_SEARCH_FILE_BYTES,
            prop_bytes: MAX_PROP_BYTES,
            prop_ms: MAX_PROP_MS,
        }
    }
}

/// The limits in force (tests may lower them).
pub(crate) fn limits() -> Limits {
    let mut l = Limits::default();
    let num = |n: &str| fault(n).and_then(|v| v.parse::<u64>().ok());
    if let Some(v) = num("limit-list") {
        l.list = v as usize;
    }
    if let Some(v) = num("limit-visit") {
        l.visit = v as usize;
    }
    if let Some(v) = num("limit-names") {
        l.names = v as usize;
    }
    if let Some(v) = num("limit-files") {
        l.files = v as usize;
    }
    if let Some(v) = num("limit-file-bytes") {
        l.file_bytes = v;
    }
    if let Some(v) = num("limit-prop-bytes") {
        l.prop_bytes = v;
    }
    if let Some(v) = num("limit-prop-ms") {
        l.prop_ms = v;
    }
    l
}

/* ---------------- small helpers ---------------- */

/// Our own temporary files (safe saves, copies in progress) never show in the tree or in searches.
fn is_own_temp(name: &str) -> bool {
    name.starts_with('.') && name.contains(".notepadmd-")
}

fn exists(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}

fn name_of(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.to_string_lossy().into_owned())
}

/// Checks a file or folder name against Windows' rules. Returns the trimmed name.
pub fn validate_name(name: &str) -> Result<String, String> {
    let n = name.trim_start();
    if n.is_empty() {
        return Err("Type a name.".into());
    }
    if n == "." || n == ".." {
        return Err("That name is not allowed.".into());
    }
    if n.chars().count() > 255 {
        return Err("That name is too long (255 characters at most).".into());
    }
    if let Some(c) = n.chars().find(|c| "<>:\"/\\|?*".contains(*c) || (*c as u32) < 32) {
        return Err(if (c as u32) < 32 {
            "Names can't contain control characters.".into()
        } else {
            format!("Names can't contain {c}  (not allowed: < > : \" / \\ | ? *)")
        });
    }
    if n.ends_with(' ') || n.ends_with('.') {
        return Err("Names can't end with a space or a full stop.".into());
    }
    let base = n.split('.').next().unwrap_or("").trim_end().to_ascii_uppercase();
    let reserved = matches!(base.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$")
        || ((base.starts_with("COM") || base.starts_with("LPT"))
            && base.chars().count() == 4
            && base.chars().nth(3).map(|c| ('1'..='9').contains(&c) || "¹²³".contains(c)).unwrap_or(false));
    if reserved {
        return Err(format!("\"{}\" is reserved by Windows and can't be used as a name.", n.split('.').next().unwrap_or(n)));
    }
    Ok(n.to_string())
}

/// `name`, or "name copy.ext", "name copy 2.ext"... whichever is free in `dir`.
/// `always_copy`: start at "copy" even if `name` itself is free (Make a copy in the same folder).
fn free_name(dir: &Path, name: &str, is_dir: bool, always_copy: bool) -> Result<String, String> {
    if !always_copy && !exists(&dir.join(name)) {
        return Ok(name.to_string());
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if !is_dir && i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    for n in 1..10_000 {
        let candidate = if n == 1 { format!("{stem} copy{ext}") } else { format!("{stem} copy {n}{ext}") };
        if !exists(&dir.join(&candidate)) {
            return Ok(candidate);
        }
    }
    Err("Could not find a free name for the copy.".into())
}

/// True when `inner` is `outer` or somewhere inside it (both must exist).
fn is_within(inner: &Path, outer: &Path) -> Result<bool, String> {
    let i = fs::canonicalize(inner).map_err(|e| friendly_error(&e))?;
    let o = fs::canonicalize(outer).map_err(|e| friendly_error(&e))?;
    // Windows paths ignore case: compare the components case-insensitively.
    let lower = |p: &Path| PathBuf::from(p.to_string_lossy().to_lowercase());
    Ok(lower(&i).starts_with(lower(&o)))
}

fn same_dir(a: &Path, b: &Path) -> bool {
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(x), Ok(y)) => x.to_string_lossy().to_lowercase() == y.to_string_lossy().to_lowercase(),
        _ => false,
    }
}

/// Runs blocking file-system work off the async runtime's threads.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Result<T, String> + Send + 'static) -> Result<T, String> {
    tauri::async_runtime::spawn_blocking(f).await.map_err(|e| e.to_string())?
}

/* ---------------- listing ---------------- */

#[derive(serde::Serialize, Clone, Debug)]
pub struct Entry {
    name: String,
    path: String,
    dir: bool,
    /// A symbolic link, junction or mount point: shown, never opened as a folder.
    link: bool,
    size: u64,
    mtime: u64,
}

#[derive(serde::Serialize, Debug, Default)]
pub struct Listing {
    entries: Vec<Entry>,
    /// More entries than the limit: only the first ones are listed.
    truncated: bool,
    /// Names that aren't valid Unicode (can't be shown or opened safely), left out.
    skipped: usize,
    /// Entries Windows could not read (left out).
    errors: usize,
    first_error: Option<String>,
}

fn entry_for(path: PathBuf, m: &fs::Metadata, link: bool) -> Option<Entry> {
    let name = path.file_name()?.to_str()?.to_string();
    let path_s = path.to_str()?.to_string();
    // A link to a folder reports itself as a folder (directory attribute) without being opened.
    let dir = m.file_attributes() & FILE_ATTRIBUTE_DIRECTORY != 0;
    let mtime = m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis() as u64).unwrap_or(0);
    Some(Entry { name, path: path_s, dir, link, size: if dir { 0 } else { m.len() }, mtime })
}

/// Hidden and system items stay hidden, like in Explorer's default view.
fn listable(name: &str, m: &fs::Metadata) -> bool {
    m.file_attributes() & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM) == 0 && !is_own_temp(name)
}

fn sort_entries(v: &mut [Entry]) {
    v.sort_by(|a, b| b.dir.cmp(&a.dir).then_with(|| natural_cmp(&a.name, &b.name)));
}

/// Reads a folder that the caller holds open (pinned). Entries are not followed: a link is
/// reported as one. Read errors are counted, not hidden.
fn read_listing(dir: &Path, max: usize) -> Result<Listing, String> {
    // Test-only: a folder whose path contains the value can't be read (deterministic read errors).
    if let Some(m) = fault("list-error").filter(|m| !m.is_empty()) {
        if dir.to_string_lossy().contains(m.as_str()) {
            return Err("Access is denied (test fault).".into());
        }
    }
    let mut l = Listing::default();
    for item in fs::read_dir(dir).map_err(|e| friendly_error(&e))? {
        let item = match item {
            Ok(i) => i,
            Err(e) => {
                l.errors += 1;
                l.first_error.get_or_insert_with(|| format!("{}: {}", dir.display(), friendly_error(&e)));
                continue;
            }
        };
        // On Windows this comes from the folder listing itself: links are not followed.
        let m = match item.metadata() {
            Ok(m) => m,
            Err(e) => {
                l.errors += 1;
                l.first_error.get_or_insert_with(|| format!("{}: {}", item.path().display(), friendly_error(&e)));
                continue;
            }
        };
        let Some(name) = item.file_name().to_str().map(String::from) else {
            l.skipped += 1;
            continue;
        };
        if !listable(&name, &m) {
            continue;
        }
        if l.entries.len() >= max {
            l.truncated = true;
            break;
        }
        let link = m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 && link_kind(&item.path()).unwrap_or(true);
        match entry_for(item.path(), &m, link) {
            Some(e) => l.entries.push(e),
            None => l.skipped += 1,
        }
    }
    sort_entries(&mut l.entries);
    Ok(l)
}

/// Lists a folder (not a link). For tests and callers without a Vault.
pub fn list_dir(dir: &Path) -> Result<Listing, String> {
    if link_kind(dir).map_err(|e| not_found_or(&e, dir))? {
        return Err(LINK_MSG.into());
    }
    let f = open_raw(dir, win::FILE_READ_DATA | win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE, 0)
        .map_err(|e| not_found_or(&e, dir))?;
    if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY == 0 {
        return Err("That is not a folder.".into());
    }
    read_listing(dir, limits().list)
}

/// Lists a folder inside the Vault, refusing links anywhere on the way.
pub fn list_in(v: &Vault, dir: &Path) -> Result<Listing, String> {
    let _pin = v.pin_dir(dir)?;
    read_listing(dir, limits().list)
}

#[tauri::command]
pub async fn cmd_vault_list(root: String, path: String) -> Result<Listing, String> {
    blocking(move || list_in(&Vault::open(Path::new(&root))?, Path::new(&path))).await
}

/// "file", "dir", "link" (a link, or reached through one) or None (gone / unreadable).
fn kind_of(v: Option<&Vault>, p: &Path) -> Option<&'static str> {
    if link_kind(p).ok()? {
        return Some("link");
    }
    if let Some(v) = v.filter(|v| v.contains(p)) {
        match v.pin(p) {
            Err(e) if e == LINK_MSG => return Some("link"),
            Err(_) => return None,
            Ok(_) => {}
        }
    }
    let m = fs::symlink_metadata(p).ok()?;
    Some(if m.is_dir() { "dir" } else { "file" })
}

/// For each path: "file", "dir", "link" or null (gone). Used for bookmarks and the Vault folder.
#[tauri::command]
pub async fn cmd_vault_kinds(root: Option<String>, paths: Vec<String>) -> Vec<Option<&'static str>> {
    blocking(move || {
        let v = root.and_then(|r| Vault::open(Path::new(&r)).ok());
        Ok(paths.iter().map(|p| kind_of(v.as_ref(), Path::new(p))).collect())
    })
    .await
    .unwrap_or_default()
}

/* ---------------- creating ---------------- */

/// New empty note. A name without an extension gets ".md".
pub fn create_note(v: &Vault, dir: &Path, name: &str) -> Result<PathBuf, String> {
    let mut n = validate_name(name)?;
    let has_ext = n.rfind('.').map(|i| i > 0 && i < n.len() - 1).unwrap_or(false);
    if !has_ext {
        n.push_str(".md");
    }
    let _pin = v.pin_dir(dir).map_err(|e| if e.starts_with("It no longer") { "The folder no longer exists.".into() } else { e })?;
    let p = dir.join(&n);
    fs::OpenOptions::new().write(true).create_new(true).open(&p).map_err(|e| {
        if e.kind() == std::io::ErrorKind::AlreadyExists {
            format!("\"{n}\" already exists in that folder.")
        } else {
            friendly_error(&e)
        }
    })?;
    Ok(p)
}

pub fn create_folder(v: &Vault, dir: &Path, name: &str) -> Result<PathBuf, String> {
    let n = validate_name(name)?;
    let _pin = v.pin_dir(dir).map_err(|e| if e.starts_with("It no longer") { "The folder no longer exists.".into() } else { e })?;
    let p = dir.join(&n);
    fs::create_dir(&p).map_err(|e| {
        if e.kind() == std::io::ErrorKind::AlreadyExists {
            format!("\"{n}\" already exists in that folder.")
        } else {
            friendly_error(&e)
        }
    })?;
    Ok(p)
}

/* ---------------- save to vault ---------------- */

/// Save to Vault: writes a document as a NEW file directly in the Vault folder. The bytes go to a
/// staging file first (created new, written and flushed), which is then renamed to the chosen name
/// without replacing anything, so a file that appears under that name in the meantime is kept and
/// the staging file is removed. An error that starts with "EXISTS:" means the name is taken.
pub fn save_new_in_root(v: &Vault, name: &str, bytes: &[u8]) -> Result<PathBuf, String> {
    let n = validate_name(name)?;
    let root = v.root.clone();
    let _pin = v.pin_dir(&root).map_err(|e| if e.starts_with("It no longer") { "The Vault folder is not available.".into() } else { e })?;
    let target = root.join(&n);
    if exists(&target) {
        return Err(format!("EXISTS:\"{n}\" already exists in the Vault folder."));
    }
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let stage = root.join(format!(".notepadmd-save-{}-{:x}.tmp", std::process::id(), nanos));
    let write = || -> std::io::Result<()> {
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&stage)?;
        if fault("save_write_fail").is_some() {
            return Err(std::io::Error::other("simulated write failure"));
        }
        f.write_all(bytes)?;
        f.sync_all()
    };
    if let Err(e) = write() {
        let _ = fs::remove_file(&stage);
        return Err(friendly_error(&e));
    }
    #[cfg(any(test, feature = "test-hooks"))]
    if fault("save_race").is_some() {
        // Simulated: another program creates the target between the check and the commit.
        let _ = fs::write(&target, b"created by someone else");
    }
    if let Err(e) = move_no_replace(&stage, &target) {
        let _ = fs::remove_file(&stage);
        // 80 / 183: ERROR_FILE_EXISTS / ERROR_ALREADY_EXISTS
        if e.kind() == std::io::ErrorKind::AlreadyExists || matches!(e.raw_os_error(), Some(80) | Some(183)) {
            return Err(format!("EXISTS:\"{n}\" was created in the Vault folder just now by something else; it was not replaced."));
        }
        return Err(friendly_error(&e));
    }
    Ok(target)
}

#[tauri::command]
pub async fn cmd_vault_save_new(root: String, name: String, content: String, encoding: Option<String>) -> Result<(String, &'static str), String> {
    blocking(move || {
        let (bytes, used) = crate::fileio::encode(&content, encoding.as_deref().unwrap_or("utf8"))?;
        save_new_in_root(&Vault::open(Path::new(&root))?, &name, &bytes).map(|p| (p.to_string_lossy().into_owned(), used))
    })
    .await
}

#[tauri::command]
pub async fn cmd_vault_create_note(root: String, dir: String, name: String) -> Result<String, String> {
    blocking(move || create_note(&Vault::open(Path::new(&root))?, Path::new(&dir), &name).map(|p| p.to_string_lossy().into_owned())).await
}

#[tauri::command]
pub async fn cmd_vault_create_folder(root: String, dir: String, name: String) -> Result<String, String> {
    blocking(move || create_folder(&Vault::open(Path::new(&root))?, Path::new(&dir), &name).map(|p| p.to_string_lossy().into_owned())).await
}

/* ---------------- rename ---------------- */

/// Renames a file or folder. A link is renamed itself (what it points to is not touched).
pub fn rename(v: &Vault, path: &Path, new_name: &str) -> Result<PathBuf, String> {
    let n = validate_name(new_name)?;
    let _pin = v.pin_parent(path)?;
    if !exists(path) {
        return Err("It no longer exists.".into());
    }
    let parent = path.parent().ok_or("A drive can't be renamed here.")?;
    let target = parent.join(&n);
    if target == path {
        return Ok(target);
    }
    // A change of case only ("notes.md" -> "Notes.md") is the same item on Windows.
    let case_only = name_of(path).to_lowercase() == n.to_lowercase();
    if exists(&target) && !case_only {
        return Err(format!("\"{n}\" already exists in that folder."));
    }
    move_no_replace(path, &target).map_err(|e| friendly_error(&e))?;
    Ok(target)
}

#[tauri::command]
pub async fn cmd_vault_rename(root: String, path: String, name: String) -> Result<String, String> {
    blocking(move || rename(&Vault::open(Path::new(&root))?, Path::new(&path), &name).map(|p| p.to_string_lossy().into_owned())).await
}

/* ---------------- copy & move ---------------- */

#[derive(serde::Serialize, Default, Debug)]
pub struct OpResult {
    path: String,
    /// "moved", "copied" (a copy now exists and the original is untouched) or "partial" (a move
    /// whose copy is complete, but part of the original could not be removed).
    outcome: &'static str,
    /// Links that were left out of a copy (they are never followed).
    skipped: usize,
    /// Files whose alternate data streams were left out of a copy.
    streams: usize,
    /// After "copied" or "partial": how many items of the original are still there.
    left: usize,
    /// Something to tell the user about the result.
    warning: Option<String>,
}

static NEXT_TMP: AtomicU64 = AtomicU64::new(0);

fn staging_path(dir: &Path, name: &str, what: &str) -> PathBuf {
    let n = NEXT_TMP.fetch_add(1, Ordering::Relaxed);
    dir.join(format!(".{}.notepadmd-{}-{}-{}", name, what, std::process::id(), n))
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Mode {
    /// Source items are held with write and delete sharing denied, and removed at the end.
    Move,
    /// Source items stay shared; links are left out (and counted) instead of refusing.
    Copy,
}

/// One file or folder of a tree being copied, held open from the scan to the end.
struct Node {
    rel: PathBuf,
    dir: bool,
    attrs: u32,
    mtime: Option<std::time::SystemTime>,
    handle: Option<fs::File>,
}

struct Tree {
    nodes: Vec<Node>,
    /// Links left out (copy only).
    omitted_links: usize,
    /// Files with alternate data streams whose extra streams are left out (copy only).
    dropped_streams: usize,
}

/// True when the file has data streams besides its main one (e.g. "downloaded from the
/// internet" markers).
fn has_extra_streams(p: &Path) -> std::io::Result<bool> {
    let w = wide_long(p);
    let mut d = win::FindStreamData { size: 0, name: [0; 296] };
    let hf = unsafe { win::FindFirstStreamW(w.as_ptr(), 0, &mut d, 0) };
    if hf == -1 {
        let e = std::io::Error::last_os_error();
        // ERROR_HANDLE_EOF: no streams at all (folders); not supported: FAT drives (no streams).
        return if matches!(e.raw_os_error(), Some(38) | Some(50) | Some(1) | Some(87)) { Ok(false) } else { Err(e) };
    }
    let mut extra = false;
    loop {
        let len = d.name.iter().position(|&c| c == 0).unwrap_or(d.name.len());
        let name = String::from_utf16_lossy(&d.name[..len]);
        if !name.eq_ignore_ascii_case("::$DATA") {
            extra = true;
            break;
        }
        if unsafe { win::FindNextStreamW(hf, &mut d) } == 0 {
            break;
        }
    }
    unsafe { win::FindClose(hf) };
    Ok(extra)
}

/// Volume serial and file index of what `f` has open (0 when not reported).
pub(crate) fn file_identity(f: &fs::File) -> u128 {
    let mut i = win::ByHandleInfo::default();
    if unsafe { win::GetFileInformationByHandle(h(f), &mut i) } == 0 {
        return 0;
    }
    ((i.volume as u128) << 64) | ((i.index_hi as u128) << 32) | i.index_lo as u128
}

pub(crate) fn file_links(f: &fs::File) -> u32 {
    let mut i = win::ByHandleInfo::default();
    if unsafe { win::GetFileInformationByHandle(h(f), &mut i) } == 0 {
        return 1;
    }
    i.links
}

fn shown(rel: &Path, src: &Path) -> String {
    if rel.as_os_str().is_empty() {
        name_of(src)
    } else {
        Path::new(&name_of(src)).join(rel).display().to_string()
    }
}

/// Walks `src` and opens every item. Move: anything that can't be carried over exactly refuses
/// the whole move here, before anything is written.
fn scan(src: &Path, src_key: &str, mode: Mode) -> Result<Tree, String> {
    let mut t = Tree { nodes: Vec::new(), omitted_links: 0, dropped_streams: 0 };
    let mut stack = vec![(src.to_path_buf(), PathBuf::new(), src_key.to_string())];
    let what = if mode == Mode::Move { "Nothing was moved." } else { "Nothing was copied." };
    while let Some((path, rel, key)) = stack.pop() {
        let link = link_kind(&path).map_err(|e| format!("\"{}\": {} {what}", shown(&rel, src), friendly_error(&e)))?;
        if link {
            if mode == Mode::Move {
                return Err(format!(
                    "\"{}\" is a link (a junction or symbolic link). Links can't be moved to another drive, so nothing was moved.",
                    shown(&rel, src)
                ));
            }
            t.omitted_links += 1;
            continue;
        }
        let pre = fs::symlink_metadata(&path).map_err(|e| format!("\"{}\": {} {what}", shown(&rel, src), friendly_error(&e)))?;
        let dir = pre.is_dir();
        let (access, share) = match (mode, dir) {
            (Mode::Move, true) => (win::FILE_READ_DATA | win::FILE_READ_ATTRIBUTES | win::FILE_WRITE_ATTRIBUTES | win::DELETE | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE),
            // Files of a move: nobody else may write to, rename or delete them until we are done.
            (Mode::Move, false) => (win::GENERIC_READ | win::FILE_WRITE_ATTRIBUTES | win::DELETE, win::SHARE_READ),
            (Mode::Copy, true) => (win::FILE_READ_DATA | win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE),
            (Mode::Copy, false) => (win::GENERIC_READ, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE),
        };
        let f = open_raw(&path, access, share, 0).map_err(|e| format!("\"{}\": {} {what}", shown(&rel, src), friendly_error(&e)))?;
        // Replaced by a link since the check above? The real path tells.
        if final_key(&f).map_err(|e| friendly_error(&e))? != key {
            if mode == Mode::Move {
                return Err(format!("\"{}\" changed into a link while it was being moved. Nothing was moved.", shown(&rel, src)));
            }
            t.omitted_links += 1;
            continue;
        }
        let m = f.metadata().map_err(|e| friendly_error(&e))?;
        let attrs = m.file_attributes();
        if attrs & FILE_ATTRIBUTE_ENCRYPTED != 0 {
            return Err(format!("\"{}\" is encrypted (EFS). The Vault does not copy or move encrypted files. {what}", shown(&rel, src)));
        }
        if !dir && mode == Mode::Move && file_links(&f) > 1 {
            return Err(format!(
                "\"{}\" has more than one name (hard links). Moving it to another drive would split them, so nothing was moved.",
                shown(&rel, src)
            ));
        }
        if has_extra_streams(&path).unwrap_or(true) {
            if mode == Mode::Move {
                return Err(format!(
                    "\"{}\" has extra data attached (an alternate data stream, such as a \"downloaded from the internet\" marker). The Vault can't check that this arrives intact on another drive, so nothing was moved. Use Make a copy, or move it with Explorer.",
                    shown(&rel, src)
                ));
            }
            t.dropped_streams += 1;
        }
        t.nodes.push(Node { rel: rel.clone(), dir, attrs, mtime: m.modified().ok(), handle: Some(f) });
        if t.nodes.len() > MAX_TREE_ITEMS {
            return Err(format!("There are more than {MAX_TREE_ITEMS} items. {what} Use Explorer for something this big."));
        }
        if dir {
            let mut kids: Vec<_> = Vec::new();
            for item in fs::read_dir(&path).map_err(|e| format!("\"{}\": {} {what}", shown(&rel, src), friendly_error(&e)))? {
                let item = item.map_err(|e| format!("\"{}\": {} {what}", shown(&rel, src), friendly_error(&e)))?;
                let name = item.file_name();
                kids.push((path.join(&name), rel.join(&name), format!("{key}\\{}", lower_name(&name))));
            }
            stack.extend(kids.into_iter().rev());
        }
    }
    Ok(t)
}

const KEEP_ATTRS: u32 = FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_ARCHIVE | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED;
/// What the check compares (archive and not-indexed are not kept by every file system).
const CHECK_ATTRS: u32 = FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM;

fn at(stage: &Path, rel: &Path) -> PathBuf {
    if rel.as_os_str().is_empty() {
        stage.to_path_buf()
    } else {
        stage.join(rel)
    }
}

/// Writes the tree into `stage` (which must not exist: everything is created exclusively).
fn write_out(t: &mut Tree, stage: &Path) -> Result<(), String> {
    let corrupt = cfg!(any(test, feature = "test-hooks")) && fault("copy-corrupt").is_some();
    for n in t.nodes.iter_mut() {
        let dst = at(stage, &n.rel);
        if n.dir {
            fs::create_dir(&dst).map_err(|e| format!("{}: {}", dst.display(), friendly_error(&e)))?;
            continue;
        }
        let src = n.handle.as_mut().expect("held");
        src.seek(SeekFrom::Start(0)).map_err(|e| friendly_error(&e))?;
        let mut out = fs::OpenOptions::new().write(true).create_new(true).open(&dst).map_err(|e| format!("{}: {}", dst.display(), friendly_error(&e)))?;
        std::io::copy(src, &mut out).map_err(|e| format!("{}: {}", dst.display(), friendly_error(&e)))?;
        if corrupt {
            // Simulated: one byte arrives wrong.
            out.seek(SeekFrom::Start(0)).ok();
            out.write_all(b"\x00").ok();
        }
        if let Some(t) = n.mtime {
            let _ = out.set_modified(t);
        }
        out.sync_all().map_err(|e| format!("{}: {}", dst.display(), friendly_error(&e)))?;
    }
    // Attributes last (a read-only folder could not receive its files otherwise).
    for n in t.nodes.iter().rev() {
        let want = n.attrs & KEEP_ATTRS;
        if want & !FILE_ATTRIBUTE_ARCHIVE != 0 {
            let dst = at(stage, &n.rel);
            if unsafe { win::SetFileAttributesW(wide_long(&dst).as_ptr(), want) } == 0 {
                return Err(format!("{}: {}", dst.display(), friendly_error(&std::io::Error::last_os_error())));
            }
        }
    }
    Ok(())
}

/// Every name, file and folder below `p`, not following links: rel path -> (is folder, is link, attributes).
fn inventory(p: &Path) -> std::io::Result<HashMap<PathBuf, (bool, bool, u32)>> {
    let mut out = HashMap::new();
    let mut stack = vec![PathBuf::new()];
    while let Some(rel) = stack.pop() {
        let full = at(p, &rel);
        let m = fs::symlink_metadata(&full)?;
        let link = m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0;
        out.insert(rel.clone(), (m.is_dir(), link, m.file_attributes()));
        if m.is_dir() && !link {
            for item in fs::read_dir(&full)? {
                stack.push(rel.join(item?.file_name()));
            }
        }
    }
    Ok(out)
}

fn same_bytes(a: &mut fs::File, b: &mut fs::File) -> std::io::Result<bool> {
    a.seek(SeekFrom::Start(0))?;
    let (mut ba, mut bb) = (vec![0u8; 64 * 1024], vec![0u8; 64 * 1024]);
    loop {
        let na = read_full(a, &mut ba)?;
        let nb = read_full(b, &mut bb)?;
        if na != nb || ba[..na] != bb[..nb] {
            return Ok(false);
        }
        if na == 0 {
            return Ok(true);
        }
    }
}

fn read_full(f: &mut fs::File, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut n = 0;
    while n < buf.len() {
        match f.read(&mut buf[n..])? {
            0 => break,
            k => n += k,
        }
    }
    Ok(n)
}

/// Checks the staged copy against the original: the same names, the same kinds (file / folder,
/// empty folders included), no links, the same attributes and the same bytes in every file.
fn verify(t: &mut Tree, stage: &Path) -> Result<(), String> {
    let bad = |what: String| format!("The copy did not match the original ({what}). Nothing was changed.");
    let inv = inventory(stage).map_err(|e| bad(friendly_error(&e)))?;
    if inv.len() != t.nodes.len() {
        return Err(bad(format!("{} items instead of {}", inv.len(), t.nodes.len())));
    }
    for n in t.nodes.iter_mut() {
        let Some(&(dir, link, attrs)) = inv.get(&n.rel) else {
            return Err(bad(format!("\"{}\" is missing", n.rel.display())));
        };
        if dir != n.dir || link {
            return Err(bad(format!("\"{}\" is a different kind of item", n.rel.display())));
        }
        if attrs & CHECK_ATTRS != n.attrs & CHECK_ATTRS {
            return Err(bad(format!("\"{}\" lost its read-only, hidden or system setting", n.rel.display())));
        }
        if !n.dir {
            let mut copy = fs::File::open(at(stage, &n.rel)).map_err(|e| bad(friendly_error(&e)))?;
            let src = n.handle.as_mut().expect("held");
            if !same_bytes(src, &mut copy).map_err(|e| bad(friendly_error(&e)))? {
                return Err(bad(format!("\"{}\" has different contents", n.rel.display())));
            }
        }
    }
    Ok(())
}

/// Removes a staged copy again (it is ours: clear read-only first, never follow links).
fn remove_stage(stage: &Path) {
    if let Ok(inv) = inventory(stage) {
        for (rel, (_, _, attrs)) in inv {
            if attrs & FILE_ATTRIBUTE_READONLY != 0 {
                unsafe { win::SetFileAttributesW(wide_long(&at(stage, &rel)).as_ptr(), without_readonly(attrs)) };
            }
        }
    }
    let _ = remove_any(stage);
}

/// The same attributes without read-only (NORMAL when nothing is left: 0 would mean "no change").
fn without_readonly(attrs: u32) -> u32 {
    match attrs & KEEP_ATTRS & !FILE_ATTRIBUTE_READONLY {
        0 => FILE_ATTRIBUTE_NORMAL,
        a => a,
    }
}

fn remove_any(p: &Path) -> std::io::Result<()> {
    let m = fs::symlink_metadata(p)?;
    if m.is_dir() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0 {
        // std's remove_dir_all does not follow links or junctions inside the folder.
        fs::remove_dir_all(p)
    } else if m.is_dir() {
        fs::remove_dir(p) // a folder link: only the link goes
    } else {
        fs::remove_file(p)
    }
}

/// Deletes what `f` has open, through that handle (so it can only be that item).
fn dispose(f: &fs::File, attrs: u32) -> std::io::Result<()> {
    // POSIX semantics (the name goes at once) and read-only ignored: NTFS on Windows 10 1709+.
    let flags: u32 = 0x1 | 0x2 | 0x10;
    let ok = unsafe { win::SetFileInformationByHandle(h(f), win::FILE_DISPOSITION_INFO_EX_CLASS, &flags as *const _ as *const _, 4) };
    if ok != 0 {
        return Ok(());
    }
    if attrs & FILE_ATTRIBUTE_READONLY != 0 {
        let b = win::BasicInfo { attrs: without_readonly(attrs), ..Default::default() };
        unsafe { win::SetFileInformationByHandle(h(f), win::FILE_BASIC_INFO_CLASS, &b as *const _ as *const _, std::mem::size_of::<win::BasicInfo>() as u32) };
    }
    let del: u8 = 1;
    let ok = unsafe { win::SetFileInformationByHandle(h(f), win::FILE_DISPOSITION_INFO_CLASS, &del as *const _ as *const _, 1) };
    if ok != 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// How the final name is picked when the staged copy is put in place.
enum Naming {
    /// This name or fail with EXISTS (a move the user did not ask to "keep both" for).
    Exact(String),
    /// The first free one ("X", "X copy", "X copy 2"...).
    Free { name: String, always_copy: bool },
}

/// Copies `src` (real path `src_key`) into `dest_dir`: staged, checked, then put in place.
/// Move: then removes the original through the handles held since the scan.
fn copy_checked(src: &Path, src_key: &str, dest_dir: &Path, naming: Naming, mode: Mode) -> Result<OpResult, String> {
    let mut t = scan(src, src_key, mode)?;
    let is_dir = t.nodes.first().map(|n| n.dir).unwrap_or(false);
    let stage = staging_path(dest_dir, &name_of(src), if mode == Mode::Move { "move" } else { "copy" });
    let fail = |e: String| {
        remove_stage(&stage);
        e
    };
    write_out(&mut t, &stage).map_err(fail)?;
    #[cfg(any(test, feature = "test-hooks"))]
    if fault("source-write").is_some() {
        // Simulated: another program rewrites the first file with different bytes of the same
        // size after it was copied. In a move this is refused by Windows (the file is held).
        if let Some(n) = t.nodes.iter().find(|n| !n.dir) {
            let p = at(src, &n.rel);
            if let Ok(len) = fs::metadata(&p).map(|m| m.len()) {
                if let Ok(mut w) = fs::OpenOptions::new().write(true).open(&p) {
                    let _ = w.write_all(&vec![b'#'; len as usize]);
                }
            }
        }
    }
    verify(&mut t, &stage).map_err(fail)?;
    if mode == Mode::Move {
        #[cfg(any(test, feature = "test-hooks"))]
        if fault("source-add").is_some() && is_dir {
            let _ = fs::write(src.join("added during move.md"), "simulated"); // simulated
        }
        // Folders could not be renamed or deleted (held), and files not changed, but something new
        // may have been put into one of the folders. Then stop: it would be left behind.
        let now = inventory(src).map_err(|e| fail(friendly_error(&e)))?;
        if now.len() != t.nodes.len() || t.nodes.iter().any(|n| !now.contains_key(&n.rel)) {
            return Err(fail("Something in it changed while it was being moved. Nothing was moved; try again.".into()));
        }
    }
    #[cfg(any(test, feature = "test-hooks"))]
    if let Some(n) = fault("place-taken") {
        let _ = fs::write(dest_dir.join(if n.is_empty() { name_of(src) } else { n }), "simulated"); // simulated
    }
    let mut target = None;
    for _ in 0..5 {
        let n = match &naming {
            Naming::Exact(n) => n.clone(),
            Naming::Free { name, always_copy } => free_name(dest_dir, name, is_dir, *always_copy).map_err(fail)?,
        };
        let p = dest_dir.join(&n);
        match move_no_replace(&stage, &p) {
            Ok(()) => {
                target = Some(p);
                break;
            }
            Err(e) if e.raw_os_error() == Some(80) || e.raw_os_error() == Some(183) => {
                if let Naming::Exact(n) = &naming {
                    return Err(fail(format!("EXISTS:{n}")));
                }
            }
            Err(e) => return Err(fail(friendly_error(&e))),
        }
    }
    let target = target.ok_or_else(|| fail("Could not find a free name for the copy.".into()))?;
    let mut r = OpResult {
        path: target.to_string_lossy().into_owned(),
        outcome: "copied",
        skipped: t.omitted_links,
        streams: t.dropped_streams,
        ..Default::default()
    };
    if mode == Mode::Copy {
        return Ok(r);
    }
    // Remove the original, deepest items first, each through its own held handle.
    let fail_after: Option<usize> = fault("remove-fail-after").and_then(|v| v.parse().ok());
    let total = t.nodes.len();
    let mut removed = 0;
    let mut first_err: Option<String> = None;
    for n in t.nodes.iter_mut().rev() {
        let f = n.handle.take().expect("held");
        let res = if fail_after.map(|k| removed >= k).unwrap_or(false) {
            Err("simulated removal failure".to_string())
        } else {
            dispose(&f, n.attrs).map_err(|e| friendly_error(&e))
        };
        drop(f);
        match res {
            Ok(()) => removed += 1,
            Err(e) => {
                first_err.get_or_insert_with(|| format!("\"{}\": {e}", shown(&n.rel, src)));
            }
        }
    }
    r.left = total - removed;
    if removed == total && !exists(src) {
        r.outcome = "moved";
    } else {
        r.outcome = if removed == 0 { "copied" } else { "partial" };
        r.left = r.left.max(1);
        r.warning = Some(if removed == 0 {
            format!(
                "It was copied to the new place and checked, but the original could not be removed ({}). The original is unchanged, so there are now two copies.",
                first_err.unwrap_or_default()
            )
        } else {
            format!(
                "It was copied to the new place and checked, but {} of {} items of the original could not be removed ({}). The copy is complete; what is left of the original is still in the old place.",
                r.left,
                total,
                first_err.unwrap_or_default()
            )
        });
    }
    Ok(r)
}

/// Make a copy (same folder: "X copy.md"), or copy into another folder (Explorer drops):
/// keeps the name if it is free there, else "X copy". `src` may be outside the Vault (a drop).
pub fn copy(v: &Vault, src: &Path, dest_dir: &Path) -> Result<OpResult, String> {
    let _dest = v.pin_dir(dest_dir).map_err(|e| {
        if e == LINK_MSG {
            "Links can't be used as a destination: the Vault never follows links.".into()
        } else if e.starts_with("It no longer") {
            "The destination folder no longer exists.".into()
        } else {
            e
        }
    })?;
    let _parent = if v.contains(src) { Some(v.pin_parent(src)?) } else { None };
    let m = fs::symlink_metadata(src).map_err(|_| "It no longer exists.".to_string())?;
    if link_kind(src).unwrap_or(false) {
        return Err("Links are not copied (they are never followed).".into());
    }
    if m.is_dir() && is_within(dest_dir, src)? {
        return Err("A folder can't be copied into itself.".into());
    }
    let src_key = {
        let f = open_raw(src, win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE, 0).map_err(|e| friendly_error(&e))?;
        final_key(&f).map_err(|e| friendly_error(&e))?
    };
    let in_place = src.parent().map(|p| same_dir(p, dest_dir)).unwrap_or(false);
    copy_checked(src, &src_key, dest_dir, Naming::Free { name: name_of(src), always_copy: in_place }, Mode::Copy)
}

#[tauri::command]
pub async fn cmd_vault_copy(root: String, src: String, dest_dir: String) -> Result<OpResult, String> {
    blocking(move || copy(&Vault::open(Path::new(&root))?, Path::new(&src), Path::new(&dest_dir))).await
}

/// Moves into `dest_dir`. A taken name fails with "EXISTS:<name>" unless `keep_both` (then "X copy").
/// On the same drive this is one rename. Across drives: see `copy_checked`.
pub fn move_to(v: &Vault, src: &Path, dest_dir: &Path, keep_both: bool) -> Result<OpResult, String> {
    let _parent = v.pin_parent(src)?;
    let _dest = v.pin_dest(dest_dir).map_err(|e| if e.starts_with("It no longer") { "The destination folder no longer exists.".into() } else { e })?;
    let m = fs::symlink_metadata(src).map_err(|_| "It no longer exists.".to_string())?;
    let link = link_kind(src).unwrap_or(false);
    if src.parent().map(|p| same_dir(p, dest_dir)).unwrap_or(false) {
        return Err("It is already in that folder.".into());
    }
    if m.is_dir() && !link && is_within(dest_dir, src)? {
        return Err("A folder can't be moved into itself or one of its own folders.".into());
    }
    let name = name_of(src);
    let is_dir = m.is_dir();
    let target_name = if exists(&dest_dir.join(&name)) {
        if !keep_both {
            return Err(format!("EXISTS:{name}"));
        }
        free_name(dest_dir, &name, is_dir, true)?
    } else {
        name.clone()
    };
    let target = dest_dir.join(&target_name);
    match move_no_replace(src, &target) {
        // A link is moved itself; what it points to is not touched.
        Ok(()) => Ok(OpResult { path: target.to_string_lossy().into_owned(), outcome: "moved", ..Default::default() }),
        Err(e) if e.raw_os_error() == Some(ERROR_NOT_SAME_DEVICE) => {
            if link {
                return Err("Links can't be moved to another drive.".into());
            }
            let src_key = v.expected(src).ok_or(OUTSIDE_MSG)?;
            let naming = if keep_both { Naming::Free { name: target_name, always_copy: false } } else { Naming::Exact(target_name) };
            copy_checked(src, &src_key, dest_dir, naming, Mode::Move)
        }
        Err(e) if e.raw_os_error() == Some(80) || e.raw_os_error() == Some(183) => Err(format!("EXISTS:{name}")),
        Err(e) => Err(friendly_error(&e)),
    }
}

#[tauri::command]
pub async fn cmd_vault_move(root: String, src: String, dest_dir: String, keep_both: Option<bool>) -> Result<OpResult, String> {
    blocking(move || move_to(&Vault::open(Path::new(&root))?, Path::new(&src), Path::new(&dest_dir), keep_both.unwrap_or(false))).await
}

/* ---------------- delete ---------------- */

/// Whether Windows keeps a Recycle Bin for this path: only local fixed drives do.
fn has_recycle_bin(p: &Path) -> bool {
    let s = p.to_string_lossy().replace('/', "\\");
    let s = s.strip_prefix(r"\\?\").unwrap_or(&s).to_string();
    if s.starts_with(r"\\") || s.to_ascii_uppercase().starts_with(r"UNC\") {
        return false; // network share
    }
    let b = s.as_bytes();
    if b.len() < 2 || b[1] != b':' {
        return false;
    }
    let root: Vec<u16> = format!("{}:\\", &s[..1]).encode_utf16().chain(std::iter::once(0)).collect();
    unsafe { win::GetDriveTypeW(root.as_ptr()) == 3 } // DRIVE_FIXED
}

fn recycle(path: &Path, hwnd: isize) -> Result<(), String> {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::Shell::{SHFileOperationW, SHFILEOPSTRUCTW};
    // Double-NUL-terminated list with one path.
    let mut from: Vec<u16> = path.as_os_str().encode_wide().collect();
    from.extend_from_slice(&[0, 0]);
    // FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI | FOF_WANTNUKEWARNING:
    // to the Recycle Bin, no questions, except Windows' own warning if it would be permanent.
    let flags: u16 = 0x40 | 0x10 | 0x4 | 0x400 | 0x4000;
    let mut op = SHFILEOPSTRUCTW {
        hwnd: HWND(hwnd as *mut core::ffi::c_void),
        wFunc: 3, // FO_DELETE
        pFrom: windows::core::PCWSTR(from.as_ptr()),
        fFlags: flags,
        ..Default::default()
    };
    let rc = unsafe { SHFileOperationW(&mut op) };
    if op.fAnyOperationsAborted.as_bool() {
        return Err("CANCELLED".into());
    }
    if rc != 0 {
        return Err(format!("Windows could not move it to the Recycle Bin (error {rc:#x})."));
    }
    if exists(path) {
        return Err("Windows could not move it to the Recycle Bin.".into());
    }
    Ok(())
}

/// Removes a link itself, through a handle opened on the link (never on what it points to).
fn remove_link_only(p: &Path) -> Result<(), String> {
    let f = open_raw(p, win::DELETE | win::FILE_READ_ATTRIBUTES | win::SYNCHRONIZE, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE, win::FLAG_OPEN_REPARSE_POINT)
        .map_err(|e| not_found_or(&e, p))?;
    let t = attr_tag(&f).map_err(|e| friendly_error(&e))?;
    if !is_link_tag(&t) {
        return Err("It is no longer a link. Nothing was deleted.".into());
    }
    dispose(&f, t.attrs).map_err(|e| friendly_error(&e))
}

/// Deletes one file or folder. `permanent: false` uses the Recycle Bin and fails with "NO_RECYCLE"
/// where there isn't one. A link is removed on its own ("unlinked"); what it points to stays.
pub fn delete(v: &Vault, p: &Path, permanent: bool, hwnd: isize) -> Result<&'static str, String> {
    let _parent = v.pin_parent(p)?;
    if !exists(p) {
        return Err("It no longer exists.".into());
    }
    if link_kind(p).map_err(|e| friendly_error(&e))? {
        remove_link_only(p)?;
        return Ok("unlinked");
    }
    if permanent {
        remove_any(p).map_err(|e| friendly_error(&e))?;
        return Ok("deleted");
    }
    if !has_recycle_bin(p) {
        return Err("NO_RECYCLE".into());
    }
    recycle(p, hwnd)?;
    Ok("recycled")
}

#[tauri::command]
pub async fn cmd_vault_delete(window: tauri::WebviewWindow, root: String, path: String, permanent: bool) -> Result<&'static str, String> {
    let hwnd = window.hwnd().map(|h| h.0 as isize).unwrap_or(0);
    blocking(move || delete(&Vault::open(Path::new(&root))?, Path::new(&path), permanent, hwnd)).await
}

/* ---------------- Show in Explorer ---------------- */

/// A file: opens its folder in Explorer with it selected. A folder: opens it.
#[tauri::command]
pub async fn cmd_vault_reveal(path: String) -> Result<(), String> {
    blocking(move || {
        let p = PathBuf::from(&path);
        let m = fs::symlink_metadata(&p).map_err(|_| "It no longer exists.".to_string())?;
        if m.is_dir() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0 {
            return open::that_detached(&p).map_err(|e| e.to_string());
        }
        use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
        use windows::Win32::UI::Shell::{ILCreateFromPathW, ILFree, SHOpenFolderAndSelectItems};
        let w = wide(p.as_os_str());
        unsafe {
            let init = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
            let pidl = ILCreateFromPathW(windows::core::PCWSTR(w.as_ptr()));
            if pidl.is_null() {
                if init.is_ok() {
                    CoUninitialize();
                }
                return Err("Explorer could not find it.".into());
            }
            // No child list: the full item ID itself is selected in its folder.
            let r = SHOpenFolderAndSelectItems(pidl, None, 0);
            ILFree(Some(pidl));
            if init.is_ok() {
                CoUninitialize();
            }
            r.map_err(|e| e.message().to_string())
        }
    })
    .await
}

/* ---------------- search ---------------- */

#[derive(serde::Serialize, Clone, Debug)]
pub struct LineHit {
    pub(crate) line: usize,
    /// Column of the match in UTF-16 units (what the editor counts).
    pub(crate) col: usize,
    pub(crate) before: String,
    pub(crate) hit: String,
    pub(crate) after: String,
}

#[derive(serde::Serialize, Clone, Debug)]
pub struct SearchHit {
    pub(crate) path: String,
    pub(crate) name: String,
    pub(crate) dir: bool,
    pub(crate) link: bool,
    /// Matching lines (content search), at most MAX_LINES_PER_FILE.
    pub(crate) lines: Vec<LineHit>,
    /// All matching lines in the file.
    pub(crate) count: usize,
    /// v2.4.2: the AI relevance score (`ai::relevance`), 0 for an ordinary search.
    #[serde(skip)]
    pub(crate) score: u64,
}

#[derive(serde::Serialize, Clone)]
struct SearchBatch {
    gen: u64,
    hits: Vec<SearchHit>,
}

/// How a search ended. Anything that makes it incomplete is counted, so the page can say why.
#[derive(serde::Serialize, Default, Debug)]
pub struct SearchDone {
    gen: u64,
    pub(crate) cancelled: bool,
    /// The search could not start (scope gone, a link...).
    pub(crate) error: Option<String>,
    /// Any limit below was reached: the search is incomplete.
    pub(crate) truncated: bool,
    /// Folders with more entries than the listing limit (only the first ones were looked at).
    dir_limited: usize,
    /// Stopped after looking at the most files and folders one search may look at.
    visit_limited: bool,
    /// Folders hidden in the Vault panel that were left out (v2.2.2).
    pub(crate) hidden: usize,
    /// Stopped at the most results one search shows.
    result_limited: bool,
    /// Files and folders looked at.
    pub(crate) visited: usize,
    /// Folders read.
    folders: usize,
    /// Files searched inside (content search).
    pub(crate) searched: usize,
    /// Text files left out because they are bigger than the size limit.
    too_big: usize,
    /// Files with a text extension that turned out not to be text (left out).
    not_text: usize,
    /// Links not followed.
    links: usize,
    /// Names that aren't valid Unicode (left out).
    bad_names: usize,
    /// Files or folders that could not be read (left out).
    pub(crate) errors: usize,
    first_error: Option<String>,
    /// The limits that applied (so the page can name them).
    limit_list: usize,
    limit_file_bytes: u64,
    /// A property query (key:value filters): only saved Markdown notes' Properties were checked.
    props: bool,
    /// The query itself could not be used (`error` says why); nothing was searched.
    pub(crate) query_error: bool,
    /// Markdown notes whose Properties could not be read (left out, never searched as text).
    meta_invalid: usize,
    meta_first: Option<String>,
    /// A property search stopped early: "bytes" (read too much in all) or "time".
    prop_stop: Option<String>,
    limit_prop_bytes: u64,
    limit_prop_ms: u64,
}

pub(crate) fn is_text_file(name: &str) -> bool {
    match name.rfind('.') {
        Some(i) => TEXT_EXTS.contains(&name[i + 1..].to_ascii_lowercase().as_str()),
        None => false,
    }
}

fn lc(c: char) -> char {
    c.to_lowercase().next().unwrap_or(c)
}

fn lower_chars(s: &str) -> Vec<char> {
    s.chars().map(lc).collect()
}

fn utf16_len(cs: &[char]) -> usize {
    cs.iter().map(|c| c.len_utf16()).sum()
}

struct Cancelled;

/// Case-insensitive literal search in one line, the first match only. Characters are compared
/// one by one in lower case, so positions stay those of the original text. A line longer than
/// LINE_CHUNK characters is looked at in overlapping pieces; columns still count from the line's
/// start in UTF-16 units.
fn find_in_raw_line(raw: &str, q: &[char], token: &AtomicBool) -> Result<Option<LineHit>, Cancelled> {
    if q.is_empty() {
        return Ok(None);
    }
    let mut it = raw.chars();
    let mut buf: Vec<char> = Vec::new();
    let (mut base_u16, mut dropped) = (0usize, 0usize);
    let keep = (q.len() - 1).max(40);
    loop {
        if token.load(Ordering::Relaxed) {
            return Err(Cancelled);
        }
        let mut eof = false;
        while buf.len() < LINE_CHUNK + keep {
            match it.next() {
                Some(c) => buf.push(c),
                None => {
                    eof = true;
                    break;
                }
            }
        }
        let lower: Vec<char> = buf.iter().map(|c| lc(*c)).collect();
        if lower.len() >= q.len() {
            if let Some(at) = (0..=lower.len() - q.len()).find(|&i| lower[i..i + q.len()] == *q) {
                let from = at.saturating_sub(40);
                let end = at + q.len();
                let take = (buf.len() - end).min(80);
                let mut after: String = buf[end..end + take].iter().collect();
                let mut more = buf.len() > end + take;
                if !more {
                    let mut need = 80 - take;
                    while need > 0 {
                        match it.next() {
                            Some(c) => {
                                after.push(c);
                                need -= 1;
                            }
                            None => break,
                        }
                    }
                    more = it.clone().next().is_some();
                }
                let before: String = buf[from..at].iter().collect();
                return Ok(Some(LineHit {
                    line: 0,
                    col: base_u16 + utf16_len(&buf[..at]),
                    before: (if from > 0 || dropped > 0 { "…" } else { "" }).to_string() + before.trim_start(),
                    hit: buf[at..end].iter().collect(),
                    after: after + if more { "…" } else { "" },
                }));
            }
        }
        if eof {
            return Ok(None);
        }
        let drop = buf.len() - keep;
        base_u16 += utf16_len(&buf[..drop]);
        dropped += drop;
        buf.drain(..drop);
    }
}

/// True when `q` (ASCII, lower case, not empty) is in the ASCII line `h`, case ignored. Same answer
/// as find_in_raw_line for an ASCII line and query (an ASCII char's lower case is its ASCII lower
/// case), without its per-line copies: v2.4.0 measured matching as most of an AI search's time.
fn ascii_contains(h: &[u8], q: &[u8]) -> bool {
    if q.len() > h.len() {
        return false;
    }
    let (f, fu) = (q[0], q[0].to_ascii_uppercase());
    (0..=h.len() - q.len()).any(|i| (h[i] == f || h[i] == fu) && h[i + 1..i + q.len()].iter().zip(&q[1..]).all(|(a, b)| a.to_ascii_lowercase() == *b))
}

/// Matching lines of a decoded text: (first few hits, number of matching lines).
fn search_text(text: &str, q: &[char], token: &AtomicBool) -> Result<(Vec<LineHit>, usize), Cancelled> {
    let mut hits = Vec::new();
    let mut count = 0;
    // An ASCII line that can't hold an ASCII query is passed over without copying it; a line that
    // can, and every other line, goes through find_in_raw_line as before.
    let qa: Option<Vec<u8>> = (!q.is_empty() && q.iter().all(|c| c.is_ascii())).then(|| q.iter().map(|c| *c as u8).collect());
    for (i, raw) in text.split('\n').enumerate() {
        if i % 256 == 0 && token.load(Ordering::Relaxed) {
            return Err(Cancelled);
        }
        let raw = raw.strip_suffix('\r').unwrap_or(raw);
        if raw.len() < q.len() {
            continue; // a char is at least one byte
        }
        if let Some(qa) = &qa {
            if raw.is_ascii() && !ascii_contains(raw.as_bytes(), qa) {
                continue;
            }
        }
        if let Some(mut h) = find_in_raw_line(raw, q, token)? {
            count += 1;
            if hits.len() < MAX_LINES_PER_FILE {
                h.line = i + 1;
                hits.push(h);
            }
        }
    }
    Ok((hits, count))
}

enum FileResult {
    Hits(Vec<LineHit>, usize),
    NoMatch,
    NotText,
    TooBig,
    Link,
    Cancelled,
    Error(String),
}

/// Reads and decodes one text file (BOM removed), at most `budget` bytes, after checking that it
/// is still the file the listing saw (reached without links). Err: why it was left out.
fn read_text(path: &Path, expected: &str, budget: u64, token: &AtomicBool) -> Result<String, FileResult> {
    if let Some(ms) = fault("search-delay").and_then(|v| v.parse::<u64>().ok()) {
        std::thread::sleep(Duration::from_millis(ms)); // simulated slow disk: one uninterruptible read
    }
    // Test-only: a file whose path contains the value can't be read (deterministic read errors).
    if let Some(m) = fault("read-error").filter(|m| !m.is_empty()) {
        if path.to_string_lossy().contains(m.as_str()) {
            return Err(FileResult::Error("Access is denied (test fault).".into()));
        }
    }
    let mut f = match open_raw(path, win::GENERIC_READ, win::SHARE_READ | win::SHARE_WRITE | win::SHARE_DELETE, 0) {
        Ok(f) => f,
        Err(e) => return Err(FileResult::Error(friendly_error(&e))),
    };
    match final_key(&f) {
        Ok(k) if k == expected => {}
        Ok(_) => return Err(FileResult::Link),
        Err(e) => return Err(FileResult::Error(friendly_error(&e))),
    }
    let mut bytes = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        if token.load(Ordering::Relaxed) {
            return Err(FileResult::Cancelled);
        }
        match f.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if bytes.len() as u64 + n as u64 > budget {
                    return Err(FileResult::TooBig);
                }
                bytes.extend_from_slice(&chunk[..n]);
            }
            Err(e) => return Err(FileResult::Error(friendly_error(&e))),
        }
    }
    drop(f);
    if token.load(Ordering::Relaxed) {
        return Err(FileResult::Cancelled);
    }
    match crate::fileio::decode(&bytes) {
        Ok((text, _)) => Ok(text),
        Err(_) => Err(FileResult::NotText), // binary or broken
    }
}

/// Looks for `q` (lower case) in one text file, reading at most `budget` bytes.
fn search_file(path: &Path, expected: &str, q: &[char], budget: u64, token: &AtomicBool) -> FileResult {
    let text = match read_text(path, expected, budget, token) {
        Ok(t) => t,
        Err(r) => return r,
    };
    match search_text(&text, q, token) {
        Err(Cancelled) => FileResult::Cancelled,
        Ok((_, 0)) => FileResult::NoMatch,
        Ok((hits, count)) => FileResult::Hits(hits, count),
    }
}

/// Folders the user hid in the Vault panel (v2.2.2): not listed in results and not searched inside.
/// `paths` are full folder paths (see `hidden_key`); `dots` hides every folder whose name starts
/// with a dot. The scope itself is always searched, even when it is one of them.
#[derive(Default)]
pub struct HiddenFolders {
    pub paths: std::collections::HashSet<String>,
    pub dots: bool,
    /// Single files the user hid (v2.3.0 018): full paths, matched exactly (see `hidden_key`):
    /// never a prefix or a pattern, so "a.md" hides neither "a.md.bak" nor another folder's "a.md".
    pub files: std::collections::HashSet<String>,
}

/// Lower case, backslashes, no trailing backslash: how hidden folder paths are compared.
pub(crate) fn hidden_key(p: &str) -> String {
    p.replace('/', "\\").trim_end_matches('\\').to_lowercase()
}

impl HiddenFolders {
    fn hides(&self, path: &str, name: &str) -> bool {
        (self.dots && name.starts_with('.')) || (!self.paths.is_empty() && self.paths.contains(&hidden_key(path)))
    }
    pub(crate) fn hides_file(&self, path: &str) -> bool {
        !self.files.is_empty() && self.files.contains(&hidden_key(path))
    }
}

/// Walks `scope` (links not followed, hidden items skipped, folders in Explorer order) and reports
/// matches through `emit` in batches. Stops as soon as `token` is set.
pub fn search(v: &Vault, scope: &Path, query: &str, contents: bool, token: &AtomicBool, lim: Limits, hidden: &HiddenFolders, emit: impl FnMut(Vec<SearchHit>)) -> SearchDone {
    search_with(v, scope, query, contents, None, token, lim, hidden, emit)
}

/// The AI's ranked content search (v2.4.2, NMD-241-05): the same walk, reads and limits as
/// `search`, with each readable text file scored by `rank` (its name and text) instead of matched
/// as one phrase: Some((score, matching lines, lines to show)) is a hit.
pub type Rank<'a> = &'a dyn Fn(&str, &str) -> Option<(u64, usize, Vec<usize>)>;

#[allow(clippy::too_many_arguments)]
pub fn search_ranked(v: &Vault, scope: &Path, rank: Rank, token: &AtomicBool, lim: Limits, hidden: &HiddenFolders, emit: impl FnMut(Vec<SearchHit>)) -> SearchDone {
    search_with(v, scope, "", true, Some(rank), token, lim, hidden, emit)
}

#[allow(clippy::too_many_arguments)]
fn search_with(v: &Vault, scope: &Path, query: &str, contents: bool, rank: Option<Rank>, token: &AtomicBool, lim: Limits, hidden: &HiddenFolders, mut emit: impl FnMut(Vec<SearchHit>)) -> SearchDone {
    let mut done = SearchDone {
        limit_list: lim.list,
        limit_file_bytes: lim.file_bytes,
        limit_prop_bytes: lim.prop_bytes,
        limit_prop_ms: lim.prop_ms,
        ..Default::default()
    };
    // The query is understood before anything is read: a bad one searches nothing.
    let parsed = if rank.is_some() { Ok(props::Query::Plain(String::new())) } else { props::parse_query(query) };
    let (q, filters) = match parsed {
        Ok(props::Query::Plain(s)) => (lower_chars(&s), None),
        Ok(props::Query::Props { filters, phrase }) => (phrase.as_deref().map(lower_chars).unwrap_or_default(), Some(filters)),
        Err(e) => {
            done.query_error = true;
            done.error = Some(e);
            return done;
        }
    };
    done.props = filters.is_some();
    if q.is_empty() && filters.is_none() && rank.is_none() {
        return done;
    }
    let started = Instant::now();
    let mut prop_read: u64 = 0;
    let Some(scope_key) = v.expected(scope) else {
        done.error = Some(OUTSIDE_MSG.into());
        return done;
    };
    if let Err(e) = v.pin_dir(scope) {
        done.error = Some(e);
        return done;
    }
    let live = || !token.load(Ordering::Relaxed);
    let mut found = 0;
    let mut batch = Vec::new();
    let mut last_emit = Instant::now();
    let mut stack = vec![(scope.to_path_buf(), scope_key)];
    'walk: while let Some((dir, key)) = stack.pop() {
        if !live() {
            break;
        }
        // Held while it is read, and checked to be reached without links.
        let listing = match pin_expect(&dir, &key) {
            Ok(_pin) => read_listing(&dir, lim.list),
            Err(e) if e == LINK_MSG => {
                done.links += 1;
                continue;
            }
            Err(e) => Err(e),
        };
        let listing = match listing {
            Ok(l) => l,
            Err(e) => {
                done.errors += 1;
                done.first_error.get_or_insert(format!("{}: {}", dir.display(), e));
                continue;
            }
        };
        done.folders += 1;
        if listing.truncated {
            done.dir_limited += 1;
            done.truncated = true;
        }
        done.errors += listing.errors;
        if let Some(e) = listing.first_error {
            done.first_error.get_or_insert(e);
        }
        done.bad_names += listing.skipped;
        let mut subdirs = Vec::new();
        for e in listing.entries {
            if !live() {
                break 'walk;
            }
            done.visited += 1;
            if done.visited > lim.visit {
                done.visit_limited = true;
                done.truncated = true;
                break 'walk;
            }
            if e.dir && !e.link && hidden.hides(&e.path, &e.name) {
                done.hidden += 1;
                continue;
            }
            if !e.dir && hidden.hides_file(&e.path) {
                done.hidden += 1;
                continue;
            }
            let ekey = format!("{key}\\{}", e.name.to_lowercase());
            if e.link {
                done.links += 1;
            } else if e.dir {
                subdirs.push((PathBuf::from(&e.path), ekey.clone()));
            }
            if let Some(filters) = &filters {
                // Property query: only saved Markdown notes, matched on their Properties.
                if e.dir || e.link || !props::is_markdown(&e.name) {
                    // not a note
                } else if !contents && !q.is_empty() && !lower_chars(&e.name).windows(q.len()).any(|w| w == q.as_slice()) {
                    // Names: the phrase must be in the name (checked before reading)
                } else if e.size > lim.file_bytes {
                    done.too_big += 1;
                } else if prop_read.saturating_add(e.size) > lim.prop_bytes || started.elapsed() > Duration::from_millis(lim.prop_ms) {
                    done.prop_stop = Some(if started.elapsed() > Duration::from_millis(lim.prop_ms) { "time" } else { "bytes" }.into());
                    done.truncated = true;
                    break 'walk;
                } else {
                    prop_read += e.size;
                    done.searched += 1;
                    match read_text(Path::new(&e.path), &ekey, lim.file_bytes, token) {
                        Ok(text) => {
                            let text = props::normalize_eol(&text);
                            match props::note_meta(&text) {
                                props::NoteMeta::None => {}
                                props::NoteMeta::Invalid(why) => {
                                    done.meta_invalid += 1;
                                    done.meta_first.get_or_insert(format!("{}: {}", e.path, why));
                                }
                                props::NoteMeta::Props { props: p, body, body_line } => {
                                    if props::matches(&p, filters) {
                                        if contents && !q.is_empty() {
                                            // The phrase in the body only (never the Properties), lines as in the file.
                                            match search_text(body, &q, token) {
                                                Err(Cancelled) => break 'walk,
                                                Ok((_, 0)) => {}
                                                Ok((mut lines, count)) => {
                                                    for l in &mut lines {
                                                        l.line += body_line;
                                                    }
                                                    batch.push(SearchHit { path: e.path, name: e.name, dir: false, link: false, lines, count, score: 0 });
                                                    found += 1;
                                                }
                                            }
                                        } else {
                                            batch.push(SearchHit { path: e.path, name: e.name, dir: false, link: false, lines: vec![], count: 0, score: 0 });
                                            found += 1;
                                        }
                                    }
                                }
                            }
                        }
                        Err(FileResult::Cancelled) => break 'walk,
                        Err(FileResult::NotText) => done.not_text += 1,
                        Err(FileResult::TooBig) => {
                            done.searched -= 1;
                            done.too_big += 1;
                        }
                        Err(FileResult::Link) => done.links += 1,
                        Err(FileResult::Error(err)) => {
                            done.errors += 1;
                            done.first_error.get_or_insert(format!("{}: {}", e.path, err));
                        }
                        Err(_) => {}
                    }
                }
            } else if !contents {
                if lower_chars(&e.name).windows(q.len()).any(|w| w == q.as_slice()) {
                    batch.push(SearchHit { path: e.path, name: e.name, dir: e.dir, link: e.link, lines: vec![], count: 0, score: 0 });
                    found += 1;
                }
            } else if !e.dir && !e.link && is_text_file(&e.name) {
                if e.size > lim.file_bytes {
                    done.too_big += 1;
                    continue;
                }
                done.searched += 1;
                let res = match rank {
                    Some(rank) => match read_text(Path::new(&e.path), &ekey, lim.file_bytes, token) {
                        Ok(text) => match rank(&e.name, &text) {
                            Some((score, count, lines)) => {
                                let lines = lines.into_iter().map(|line| LineHit { line, col: 0, before: String::new(), hit: String::new(), after: String::new() }).collect();
                                batch.push(SearchHit { path: e.path.clone(), name: e.name.clone(), dir: false, link: false, lines, count, score });
                                found += 1;
                                FileResult::NoMatch
                            }
                            None => FileResult::NoMatch,
                        },
                        Err(r) => r,
                    },
                    None => search_file(Path::new(&e.path), &ekey, &q, lim.file_bytes, token),
                };
                match res {
                    FileResult::Hits(lines, count) => {
                        batch.push(SearchHit { path: e.path, name: e.name, dir: false, link: false, lines, count, score: 0 });
                        found += 1;
                    }
                    FileResult::NoMatch => {}
                    FileResult::NotText => done.not_text += 1,
                    FileResult::TooBig => {
                        done.searched -= 1;
                        done.too_big += 1;
                    }
                    FileResult::Link => done.links += 1,
                    FileResult::Cancelled => break 'walk,
                    FileResult::Error(err) => {
                        done.errors += 1;
                        done.first_error.get_or_insert(format!("{}: {}", e.path, err));
                    }
                }
            }
            let cap = if contents { lim.files } else { lim.names };
            if found >= cap {
                done.result_limited = true;
                done.truncated = true;
                break 'walk;
            }
            if batch.len() >= 50 || (!batch.is_empty() && last_emit.elapsed() > Duration::from_millis(150)) {
                emit(std::mem::take(&mut batch));
                last_emit = Instant::now();
            }
        }
        // Depth-first, in the tree's own order.
        stack.extend(subdirs.into_iter().rev());
    }
    if !live() {
        done.cancelled = true;
    } else if !batch.is_empty() {
        emit(batch);
    }
    done
}

/// Searches that have started and not finished, each with its own stop flag.
static SEARCHES: Mutex<Vec<(u64, Arc<AtomicBool>)>> = Mutex::new(Vec::new());
/// How many searches are reading the disk now, and the most there have been at once.
static WORKERS: (Mutex<usize>, Condvar) = (Mutex::new(0), Condvar::new());
static PEAK_WORKERS: AtomicUsize = AtomicUsize::new(0);

/// A new search: every older one is told to stop; this one gets its own flag.
fn begin_search(gen: u64) -> Arc<AtomicBool> {
    let token = Arc::new(AtomicBool::new(false));
    let mut all = SEARCHES.lock().unwrap_or_else(|e| e.into_inner());
    for (_, t) in all.iter() {
        t.store(true, Ordering::SeqCst);
    }
    all.push((gen, token.clone()));
    token
}

fn end_search(token: &Arc<AtomicBool>) {
    SEARCHES.lock().unwrap_or_else(|e| e.into_inner()).retain(|(_, t)| !Arc::ptr_eq(t, token));
}

/// Runs `f` once one of the MAX_SEARCH_WORKERS slots is free. None: stopped while waiting.
pub(crate) fn with_worker<T>(token: &AtomicBool, f: impl FnOnce() -> T) -> Option<T> {
    let (m, cv) = &WORKERS;
    let mut n = m.lock().unwrap_or_else(|e| e.into_inner());
    while *n >= MAX_SEARCH_WORKERS {
        if token.load(Ordering::SeqCst) {
            return None;
        }
        n = cv.wait_timeout(n, Duration::from_millis(20)).unwrap_or_else(|e| e.into_inner()).0;
    }
    *n += 1;
    PEAK_WORKERS.fetch_max(*n, Ordering::SeqCst);
    drop(n);
    struct Release;
    impl Drop for Release {
        fn drop(&mut self) {
            let (m, cv) = &WORKERS;
            *m.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
            cv.notify_all();
        }
    }
    let _r = Release;
    Some(f())
}

/// Starts a search (every earlier one stops). Matches arrive as "vault-search" events
/// ({gen, hits}); the returned summary says when it is complete and whether it is complete.
#[tauri::command]
pub async fn cmd_vault_search(app: tauri::AppHandle, root: String, scope: String, query: String, mode: String, gen: u64, hidden: Option<Vec<String>>, hide_dots: Option<bool>, hidden_files: Option<Vec<String>>) -> Result<SearchDone, String> {
    // A query that can't be used is reported before the Vault is even opened (nothing is read).
    if let Err(e) = props::parse_query(&query) {
        return Ok(SearchDone { gen, query_error: true, error: Some(e), ..Default::default() });
    }
    let token = begin_search(gen);
    let t2 = token.clone();
    let r = blocking(move || {
        let v = Vault::open(Path::new(&root))?;
        let lim = limits();
        let hidden = HiddenFolders {
            paths: hidden.unwrap_or_default().iter().map(|p| hidden_key(p)).collect(),
            dots: hide_dots.unwrap_or(false),
            files: hidden_files.unwrap_or_default().iter().take(10_000).map(|p| hidden_key(p)).collect(),
        };
        let done = with_worker(&t2, || {
            search(&v, Path::new(&scope), &query, mode == "contents", &t2, lim, &hidden, |hits| {
                let _ = app.emit("vault-search", SearchBatch { gen, hits });
            })
        });
        Ok(done.unwrap_or(SearchDone { cancelled: true, ..Default::default() }))
    })
    .await;
    end_search(&token);
    r.map(|mut d| {
        d.gen = gen;
        d
    })
}

#[derive(serde::Serialize)]
pub struct ParsedQuery {
    /// "empty", "plain", "props" or "error".
    kind: &'static str,
    message: Option<String>,
    filters: Vec<(String, String)>,
    phrase: Option<String>,
}

/// How the search box's text is understood (the page asks before it searches, so it can say
/// whether this is a property query; the search itself parses it again).
#[tauri::command]
pub fn cmd_vault_parse_query(query: String) -> ParsedQuery {
    match props::parse_query(&query) {
        Ok(props::Query::Plain(s)) if s.trim().is_empty() => ParsedQuery { kind: "empty", message: None, filters: vec![], phrase: None },
        Ok(props::Query::Plain(s)) => ParsedQuery { kind: "plain", message: None, filters: vec![], phrase: Some(s) },
        Ok(props::Query::Props { filters, phrase }) => {
            ParsedQuery { kind: "props", message: None, filters: filters.into_iter().map(|f| (f.key, f.value)).collect(), phrase }
        }
        Err(e) => ParsedQuery { kind: "error", message: Some(e), filters: vec![], phrase: None },
    }
}

/// Stops one search (the one with this number); newer searches are not touched.
#[tauri::command]
pub fn cmd_vault_search_cancel(gen: u64) {
    for (g, t) in SEARCHES.lock().unwrap_or_else(|e| e.into_inner()).iter() {
        if *g == gen {
            t.store(true, Ordering::SeqCst);
        }
    }
}

/// For tests and benchmarks: searches running now, the most at once since the last reset.
#[tauri::command]
pub fn cmd_vault_search_stats(reset: bool) -> (usize, usize) {
    let running = *WORKERS.0.lock().unwrap_or_else(|e| e.into_inner());
    let peak = if reset { PEAK_WORKERS.swap(running, Ordering::SeqCst) } else { PEAK_WORKERS.load(Ordering::SeqCst) };
    (running, peak)
}

pub mod props;
pub mod wikilink;

#[cfg(test)]
mod tests;
