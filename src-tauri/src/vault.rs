//! The Vault: one folder the user picked, shown as a tree at the left. Everything here works on
//! ordinary files and folders; there is no index, database or settings folder inside the Vault.
//!
//! Safety rules used by every command below:
//! - Nothing is ever overwritten: creating, renaming, copying and moving all fail (or pick a free
//!   "X copy" name when asked to) if the target name is taken. Renames and moves go through
//!   MoveFileExW without MOVEFILE_REPLACE_EXISTING, so even a file that appears between the check
//!   and the move is not replaced.
//! - Links (symbolic links, junctions, other reparse points) are never followed by recursive work:
//!   folder copies, cross-drive moves and searches skip them, so a link can't lead them outside the
//!   chosen folder or round in a loop. The tree lists them (marked) but doesn't open link folders.
//! - "Is this folder inside that one?" is answered on canonical paths, component by component
//!   (Path::starts_with), never by comparing strings.
//! - Copies are built under a temporary hidden name and only renamed into place once complete, so a
//!   failed copy never leaves a half-copied folder that looks finished.
//! - Delete goes to the Recycle Bin. Where a drive has none (network shares, USB sticks) the page is
//!   told so and asks for an explicit "delete permanently" first; Windows' own warning also appears
//!   if a recycle turns out to be impossible after all (FOF_WANTNUKEWARNING).

use std::fs;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use tauri::Emitter;

use crate::fileio::friendly_error;

const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
const FILE_ATTRIBUTE_SYSTEM: u32 = 0x4;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const ERROR_NOT_SAME_DEVICE: i32 = 17;

/// Most entries one folder listing returns (the rest are reported as cut off).
const MAX_LIST: usize = 20_000;
/// Searches stop after looking at this many files and folders.
const MAX_VISIT: usize = 300_000;
const MAX_NAME_RESULTS: usize = 500;
const MAX_CONTENT_FILES: usize = 300;
const MAX_LINES_PER_FILE: usize = 5;
/// Files bigger than this are not searched inside (they still open normally).
const MAX_SEARCH_FILE_BYTES: u64 = 20 * 1024 * 1024;

/// Text files whose contents Search > Contents looks in (lower case, without the dot).
const TEXT_EXTS: &[&str] = &[
    "md", "markdown", "mdown", "mkd", "txt", "text", "log", "bbcode", "bb", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "xml",
    "ini", "cfg", "conf", "properties", "env", "csv", "tsv", "html", "htm", "css", "js", "mjs", "ts", "py", "rs", "ps1", "psm1", "bat",
    "cmd", "sh", "sql", "c", "h", "cpp", "hpp", "cs", "java", "go", "rb", "php", "lua", "reg", "tex", "rst", "adoc", "org",
];

#[link(name = "kernel32")]
extern "system" {
    fn MoveFileExW(existing: *const u16, new: *const u16, flags: u32) -> i32;
    fn GetDriveTypeW(root: *const u16) -> u32;
}
#[link(name = "shlwapi")]
extern "system" {
    fn StrCmpLogicalW(a: *const u16, b: *const u16) -> i32;
}

fn wide(s: &std::ffi::OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

/// Windows Explorer's order: "file2" before "file10", case ignored.
fn natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    let (wa, wb) = (wide(a.as_ref()), wide(b.as_ref()));
    unsafe { StrCmpLogicalW(wa.as_ptr(), wb.as_ptr()) }.cmp(&0)
}

/// Rename / move that never replaces an existing item.
fn move_no_replace(from: &Path, to: &Path) -> std::io::Result<()> {
    let ok = unsafe { MoveFileExW(wide(from.as_os_str()).as_ptr(), wide(to.as_os_str()).as_ptr(), 0) };
    if ok != 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

fn is_reparse(m: &fs::Metadata) -> bool {
    m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 || m.file_type().is_symlink()
}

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

#[derive(serde::Serialize, Clone)]
pub struct Entry {
    name: String,
    path: String,
    dir: bool,
    /// A symbolic link, junction or other reparse point (not opened as a folder).
    link: bool,
    size: u64,
    mtime: u64,
}

#[derive(serde::Serialize)]
pub struct Listing {
    entries: Vec<Entry>,
    truncated: bool,
    /// Names that aren't valid Unicode (can't be shown or opened safely), left out.
    skipped: usize,
}

fn entry_for(path: PathBuf, m: &fs::Metadata) -> Option<Entry> {
    let name = path.file_name()?.to_str()?.to_string();
    let path_s = path.to_str()?.to_string();
    let link = is_reparse(m);
    // A link to a folder reports itself as a folder (directory attribute) without being opened.
    let dir = m.is_dir() || (link && m.file_attributes() & 0x10 != 0);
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

pub fn list_dir(dir: &Path) -> Result<Listing, String> {
    let meta = fs::metadata(dir).map_err(|e| friendly_error(&e))?;
    if !meta.is_dir() {
        return Err("That is not a folder.".into());
    }
    let mut entries = Vec::new();
    let mut skipped = 0;
    let mut truncated = false;
    for item in fs::read_dir(dir).map_err(|e| friendly_error(&e))? {
        let Ok(item) = item else { continue };
        let Ok(m) = fs::symlink_metadata(item.path()) else { continue };
        let Some(name) = item.file_name().to_str().map(String::from) else {
            skipped += 1;
            continue;
        };
        if !listable(&name, &m) {
            continue;
        }
        if entries.len() >= MAX_LIST {
            truncated = true;
            break;
        }
        match entry_for(item.path(), &m) {
            Some(e) => entries.push(e),
            None => skipped += 1,
        }
    }
    sort_entries(&mut entries);
    Ok(Listing { entries, truncated, skipped })
}

#[tauri::command]
pub async fn cmd_vault_list(path: String) -> Result<Listing, String> {
    blocking(move || list_dir(Path::new(&path))).await
}

/// For each path: "file", "dir" or null (gone). Used for bookmarks and the Vault folder itself.
#[tauri::command]
pub async fn cmd_vault_kinds(paths: Vec<String>) -> Vec<Option<&'static str>> {
    blocking(move || {
        Ok(paths
            .iter()
            .map(|p| fs::metadata(p).ok().map(|m| if m.is_dir() { "dir" } else { "file" }))
            .collect())
    })
    .await
    .unwrap_or_default()
}

/* ---------------- creating ---------------- */

/// New empty note. A name without an extension gets ".md".
pub fn create_note(dir: &Path, name: &str) -> Result<PathBuf, String> {
    let mut n = validate_name(name)?;
    let has_ext = n.rfind('.').map(|i| i > 0 && i < n.len() - 1).unwrap_or(false);
    if !has_ext {
        n.push_str(".md");
    }
    if !dir.is_dir() {
        return Err("The folder no longer exists.".into());
    }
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

pub fn create_folder(dir: &Path, name: &str) -> Result<PathBuf, String> {
    let n = validate_name(name)?;
    if !dir.is_dir() {
        return Err("The folder no longer exists.".into());
    }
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

#[tauri::command]
pub async fn cmd_vault_create_note(dir: String, name: String) -> Result<String, String> {
    blocking(move || create_note(Path::new(&dir), &name).map(|p| p.to_string_lossy().into_owned())).await
}

#[tauri::command]
pub async fn cmd_vault_create_folder(dir: String, name: String) -> Result<String, String> {
    blocking(move || create_folder(Path::new(&dir), &name).map(|p| p.to_string_lossy().into_owned())).await
}

/* ---------------- rename ---------------- */

pub fn rename(path: &Path, new_name: &str) -> Result<PathBuf, String> {
    let n = validate_name(new_name)?;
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
pub async fn cmd_vault_rename(path: String, name: String) -> Result<String, String> {
    blocking(move || rename(Path::new(&path), &name).map(|p| p.to_string_lossy().into_owned())).await
}

/* ---------------- copy & move ---------------- */

#[derive(serde::Serialize, Default, Debug)]
pub struct OpResult {
    path: String,
    /// Links that were left out of a folder copy (they are not followed).
    skipped: usize,
    /// Something to tell the user although the operation itself succeeded.
    warning: Option<String>,
}

static NEXT_TMP: AtomicU64 = AtomicU64::new(0);

fn staging_path(dir: &Path, name: &str) -> PathBuf {
    let n = NEXT_TMP.fetch_add(1, Ordering::Relaxed);
    dir.join(format!(".{}.notepadmd-copy-{}-{}", name, std::process::id(), n))
}

/// Copies a file or a whole folder, never following links (they are counted in `skipped`).
fn copy_tree(src: &Path, dst: &Path, skipped: &mut usize) -> Result<(), String> {
    let m = fs::symlink_metadata(src).map_err(|e| format!("{}: {}", src.display(), friendly_error(&e)))?;
    if is_reparse(&m) {
        *skipped += 1;
        return Ok(());
    }
    if m.is_dir() {
        fs::create_dir(dst).map_err(|e| format!("{}: {}", dst.display(), friendly_error(&e)))?;
        for item in fs::read_dir(src).map_err(|e| format!("{}: {}", src.display(), friendly_error(&e)))? {
            let item = item.map_err(|e| friendly_error(&e))?;
            copy_tree(&item.path(), &dst.join(item.file_name()), skipped)?;
        }
    } else {
        fs::copy(src, dst).map_err(|e| format!("{}: {}", src.display(), friendly_error(&e)))?;
    }
    Ok(())
}

/// (files, total bytes) below `p`, links left out: used to check a cross-drive copy is complete.
fn tree_size(p: &Path) -> std::io::Result<(u64, u64)> {
    let m = fs::symlink_metadata(p)?;
    if is_reparse(&m) {
        return Ok((0, 0));
    }
    if !m.is_dir() {
        return Ok((1, m.len()));
    }
    let (mut files, mut bytes) = (0, 0);
    for item in fs::read_dir(p)? {
        let (f, b) = tree_size(&item?.path())?;
        files += f;
        bytes += b;
    }
    Ok((files, bytes))
}

fn remove_any(p: &Path) -> std::io::Result<()> {
    let m = fs::symlink_metadata(p)?;
    if m.is_dir() && !is_reparse(&m) {
        // std's remove_dir_all does not follow links or junctions inside the folder.
        fs::remove_dir_all(p)
    } else if m.is_dir() {
        fs::remove_dir(p) // a folder link: only the link goes
    } else {
        fs::remove_file(p)
    }
}

/// Copies `src` into `dest_dir` under a hidden name, then gives it its final name. Returns the
/// final path. On any failure the partial copy is removed again.
fn copy_into(src: &Path, dest_dir: &Path, final_name: impl Fn() -> Result<String, String>, verify: bool) -> Result<OpResult, String> {
    let name = name_of(src);
    let stage = staging_path(dest_dir, &name);
    let mut skipped = 0;
    let cleanup = |e: String| {
        let _ = remove_any(&stage);
        e
    };
    copy_tree(src, &stage, &mut skipped).map_err(cleanup)?;
    if verify {
        let a = tree_size(src).map_err(|e| cleanup(friendly_error(&e)))?;
        let b = tree_size(&stage).map_err(|e| cleanup(friendly_error(&e)))?;
        if a != b {
            return Err(cleanup("The copy did not match the original, so nothing was moved.".into()));
        }
    }
    // Someone may take the name in the meantime: then try the next free one.
    for _ in 0..5 {
        let n = final_name().map_err(cleanup)?;
        let target = dest_dir.join(&n);
        match move_no_replace(&stage, &target) {
            Ok(()) => return Ok(OpResult { path: target.to_string_lossy().into_owned(), skipped, warning: None }),
            Err(e) if e.raw_os_error() == Some(80) || e.raw_os_error() == Some(183) => continue, // exists
            Err(e) => return Err(cleanup(friendly_error(&e))),
        }
    }
    Err(cleanup("Could not find a free name for the copy.".into()))
}

/// Make a copy (same folder: "X copy.md"), or copy into another folder (Explorer drops):
/// keeps the name if it is free there, else "X copy".
pub fn copy(src: &Path, dest_dir: &Path) -> Result<OpResult, String> {
    let m = fs::symlink_metadata(src).map_err(|_| "It no longer exists.".to_string())?;
    if !dest_dir.is_dir() {
        return Err("The destination folder no longer exists.".into());
    }
    if is_reparse(&m) && m.is_dir() {
        return Err("Links to folders are not copied (they are never followed).".into());
    }
    if m.is_dir() && is_within(dest_dir, src)? {
        return Err("A folder can't be copied into itself.".into());
    }
    let name = name_of(src);
    let in_place = src.parent().map(|p| same_dir(p, dest_dir)).unwrap_or(false);
    let is_dir = m.is_dir();
    let dd = dest_dir.to_path_buf();
    copy_into(src, dest_dir, move || free_name(&dd, &name, is_dir, in_place), false)
}

#[tauri::command]
pub async fn cmd_vault_copy(src: String, dest_dir: String) -> Result<OpResult, String> {
    blocking(move || copy(Path::new(&src), Path::new(&dest_dir))).await
}

/// Moves into `dest_dir`. A taken name fails with "EXISTS:<name>" unless `keep_both` (then "X copy").
/// Across drives: copy, check the copy is complete, then remove the original.
pub fn move_to(src: &Path, dest_dir: &Path, keep_both: bool) -> Result<OpResult, String> {
    let m = fs::symlink_metadata(src).map_err(|_| "It no longer exists.".to_string())?;
    if !dest_dir.is_dir() {
        return Err("The destination folder no longer exists.".into());
    }
    if src.parent().map(|p| same_dir(p, dest_dir)).unwrap_or(false) {
        return Err("It is already in that folder.".into());
    }
    if m.is_dir() && !is_reparse(&m) && is_within(dest_dir, src)? {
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
        Ok(()) => Ok(OpResult { path: target.to_string_lossy().into_owned(), ..Default::default() }),
        Err(e) if e.raw_os_error() == Some(ERROR_NOT_SAME_DEVICE) => {
            if is_reparse(&m) {
                return Err("Links can't be moved to another drive.".into());
            }
            let dd = dest_dir.to_path_buf();
            let mut r = copy_into(src, dest_dir, move || free_name(&dd, &target_name, is_dir, false), true)?;
            if let Err(e) = remove_any(src) {
                r.warning = Some(format!(
                    "It was copied to the new place, but the original could not be removed ({}). Both copies now exist.",
                    friendly_error(&e)
                ));
            }
            Ok(r)
        }
        Err(e) if e.raw_os_error() == Some(80) || e.raw_os_error() == Some(183) => Err(format!("EXISTS:{name}")),
        Err(e) => Err(friendly_error(&e)),
    }
}

#[tauri::command]
pub async fn cmd_vault_move(src: String, dest_dir: String, keep_both: Option<bool>) -> Result<OpResult, String> {
    blocking(move || move_to(Path::new(&src), Path::new(&dest_dir), keep_both.unwrap_or(false))).await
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
    unsafe { GetDriveTypeW(root.as_ptr()) == 3 } // DRIVE_FIXED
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

/// Deletes one file or folder. `permanent: false` uses the Recycle Bin and fails with "NO_RECYCLE"
/// where there isn't one; the page then asks before calling again with `permanent: true`.
#[tauri::command]
pub async fn cmd_vault_delete(window: tauri::WebviewWindow, path: String, permanent: bool) -> Result<&'static str, String> {
    let hwnd = window.hwnd().map(|h| h.0 as isize).unwrap_or(0);
    blocking(move || {
        let p = PathBuf::from(&path);
        if !exists(&p) {
            return Err("It no longer exists.".into());
        }
        if permanent {
            remove_any(&p).map_err(|e| friendly_error(&e))?;
            return Ok("deleted");
        }
        if !has_recycle_bin(&p) {
            return Err("NO_RECYCLE".into());
        }
        recycle(&p, hwnd)?;
        Ok("recycled")
    })
    .await
}

/* ---------------- Show in Explorer ---------------- */

/// A file: opens its folder in Explorer with it selected. A folder: opens it.
#[tauri::command]
pub async fn cmd_vault_reveal(path: String) -> Result<(), String> {
    blocking(move || {
        let p = PathBuf::from(&path);
        let m = fs::metadata(&p).map_err(|_| "It no longer exists.".to_string())?;
        if m.is_dir() {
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

/// The search the page wants now. A search stops as soon as this no longer holds its number.
static SEARCH_GEN: AtomicU64 = AtomicU64::new(0);

#[derive(serde::Serialize, Clone)]
pub struct LineHit {
    line: usize,
    /// Column of the match in UTF-16 units (what the editor counts).
    col: usize,
    before: String,
    hit: String,
    after: String,
}

#[derive(serde::Serialize, Clone)]
pub struct SearchHit {
    path: String,
    name: String,
    dir: bool,
    /// Matching lines (content search), at most MAX_LINES_PER_FILE.
    lines: Vec<LineHit>,
    /// All matching lines in the file.
    count: usize,
}

#[derive(serde::Serialize, Clone)]
struct SearchBatch {
    gen: u64,
    hits: Vec<SearchHit>,
}

#[derive(serde::Serialize, Default, Debug)]
pub struct SearchDone {
    gen: u64,
    cancelled: bool,
    truncated: bool,
    /// Files and folders looked at.
    visited: usize,
    /// Files searched inside (content search).
    searched: usize,
    /// Files or folders that could not be read (left out).
    errors: usize,
    first_error: Option<String>,
}

fn is_text_file(name: &str) -> bool {
    match name.rfind('.') {
        Some(i) => TEXT_EXTS.contains(&name[i + 1..].to_ascii_lowercase().as_str()),
        None => false,
    }
}

/// Case-insensitive literal search in one line. Characters are compared one by one in lower case,
/// so positions stay those of the original text.
fn find_in_line(line: &[char], lower: &[char], q: &[char]) -> Option<LineHit> {
    if q.is_empty() || lower.len() < q.len() {
        return None;
    }
    let at = (0..=lower.len() - q.len()).find(|&i| lower[i..i + q.len()] == *q)?;
    let from = at.saturating_sub(40);
    let to = (at + q.len() + 80).min(line.len());
    let s = |a: usize, b: usize| line[a..b].iter().collect::<String>();
    Some(LineHit {
        line: 0,
        col: line[..at].iter().map(|c| c.len_utf16()).sum(),
        before: (if from > 0 { "…" } else { "" }).to_string() + s(from, at).trim_start(),
        hit: s(at, at + q.len()),
        after: s(at + q.len(), to) + if to < line.len() { "…" } else { "" },
    })
}

fn lower_chars(s: &str) -> Vec<char> {
    s.chars().map(|c| c.to_lowercase().next().unwrap_or(c)).collect()
}

/// Looks for `q` (already lower case) in a text file. None: not a readable text file.
fn search_file(path: &Path, q: &[char]) -> Result<Option<(Vec<LineHit>, usize)>, String> {
    let bytes = fs::read(path).map_err(|e| friendly_error(&e))?;
    let Ok((text, _)) = crate::fileio::decode(&bytes) else { return Ok(None) }; // binary or broken
    let mut hits = Vec::new();
    let mut count = 0;
    for (i, raw) in text.split('\n').enumerate() {
        let line: Vec<char> = raw.strip_suffix('\r').unwrap_or(raw).chars().collect();
        let lower: Vec<char> = line.iter().map(|c| c.to_lowercase().next().unwrap_or(*c)).collect();
        if let Some(mut h) = find_in_line(&line, &lower, q) {
            count += 1;
            if hits.len() < MAX_LINES_PER_FILE {
                h.line = i + 1;
                hits.push(h);
            }
        }
    }
    Ok(Some((hits, count)))
}

/// Walks `scope` (links not followed, hidden items skipped, folders in Explorer order) and reports
/// matches through `emit` in batches. Stops when `SEARCH_GEN` moves on.
pub fn search(scope: &Path, query: &str, contents: bool, gen: u64, mut emit: impl FnMut(Vec<SearchHit>)) -> SearchDone {
    let mut done = SearchDone { gen, ..Default::default() };
    let q = lower_chars(query.trim());
    if q.is_empty() {
        return done;
    }
    let live = || SEARCH_GEN.load(Ordering::SeqCst) == gen;
    let mut found = 0;
    let mut batch = Vec::new();
    let mut last_emit = Instant::now();
    let mut stack = vec![scope.to_path_buf()];
    while let Some(dir) = stack.pop() {
        if !live() {
            done.cancelled = true;
            break;
        }
        let listing = match list_dir(&dir) {
            Ok(l) => l,
            Err(e) => {
                done.errors += 1;
                done.first_error.get_or_insert(format!("{}: {}", dir.display(), e));
                continue;
            }
        };
        let mut subdirs = Vec::new();
        for e in listing.entries {
            done.visited += 1;
            if done.visited > MAX_VISIT {
                done.truncated = true;
                break;
            }
            if e.dir && !e.link {
                subdirs.push(PathBuf::from(&e.path));
            }
            if !contents {
                if lower_chars(&e.name).windows(q.len()).any(|w| w == q.as_slice()) {
                    batch.push(SearchHit { path: e.path, name: e.name, dir: e.dir, lines: vec![], count: 0 });
                    found += 1;
                }
            } else if !e.dir && !e.link && is_text_file(&e.name) && e.size <= MAX_SEARCH_FILE_BYTES {
                if !live() {
                    break;
                }
                done.searched += 1;
                match search_file(Path::new(&e.path), &q) {
                    Ok(Some((lines, count))) if count > 0 => {
                        batch.push(SearchHit { path: e.path, name: e.name, dir: false, lines, count });
                        found += 1;
                    }
                    Ok(_) => {}
                    Err(err) => {
                        done.errors += 1;
                        done.first_error.get_or_insert(format!("{}: {}", e.path, err));
                    }
                }
            }
            let cap = if contents { MAX_CONTENT_FILES } else { MAX_NAME_RESULTS };
            if found >= cap {
                done.truncated = true;
                break;
            }
            if batch.len() >= 50 || (!batch.is_empty() && last_emit.elapsed() > Duration::from_millis(150)) {
                emit(std::mem::take(&mut batch));
                last_emit = Instant::now();
            }
        }
        if done.truncated {
            break;
        }
        // Depth-first, in the tree's own order.
        stack.extend(subdirs.into_iter().rev());
    }
    if !batch.is_empty() && live() {
        emit(batch);
    }
    if !live() {
        done.cancelled = true;
    }
    done
}

/// Starts a search (any earlier one stops). Matches arrive as "vault-search" events
/// ({gen, hits}); the returned summary says when it is complete.
#[tauri::command]
pub async fn cmd_vault_search(app: tauri::AppHandle, scope: String, query: String, mode: String, gen: u64) -> Result<SearchDone, String> {
    SEARCH_GEN.store(gen, Ordering::SeqCst);
    blocking(move || {
        Ok(search(Path::new(&scope), &query, mode == "contents", gen, |hits| {
            let _ = app.emit("vault-search", SearchBatch { gen, hits });
        }))
    })
    .await
}

/// Stops the running search (if any).
#[tauri::command]
pub fn cmd_vault_search_cancel(gen: u64) {
    SEARCH_GEN.store(gen, Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A fresh folder under the system temp folder, removed when the test ends.
    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let n = NEXT_TMP.fetch_add(1, Ordering::Relaxed);
            let p = std::env::temp_dir().join(format!("notepadmd-vault-test-{}-{}-{}", tag, std::process::id(), n));
            let _ = fs::remove_dir_all(&p);
            fs::create_dir_all(&p).unwrap();
            TempDir(p)
        }
        fn file(&self, rel: &str, text: &str) -> PathBuf {
            let p = self.0.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, text).unwrap();
            p
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// The search tests share SEARCH_GEN, so they take turns.
    static SEARCH_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn names(l: &Listing) -> Vec<String> {
        l.entries.iter().map(|e| e.name.clone()).collect()
    }

    #[test]
    fn names_are_checked_against_windows_rules() {
        assert!(validate_name("Notes.md").is_ok());
        assert!(validate_name("Ünïcødé 日本.md").is_ok());
        for bad in ["", "  ", ".", "..", "a/b", "a\\b", "a:b", "what?", "x*", "trail.", "trail ", "CON", "con.md", "LPT1.txt", "COM9", "NUL", "tab\there"] {
            assert!(validate_name(bad).is_err(), "{bad:?} should be refused");
        }
        assert!(validate_name("CONFIG.md").is_ok());
        assert!(validate_name("COM10").is_ok());
        assert!(validate_name(&"a".repeat(256)).is_err());
    }

    #[test]
    fn listing_puts_folders_first_in_natural_order() {
        let t = TempDir::new("list");
        for n in ["file10.md", "file2.md", "B.md", "a.md"] {
            t.file(n, "x");
        }
        fs::create_dir(t.0.join("zeta")).unwrap();
        fs::create_dir(t.0.join("Alpha")).unwrap();
        t.file(".x.md.123-0.notepadmd-tmp", "temp");
        let l = list_dir(&t.0).unwrap();
        assert_eq!(names(&l), ["Alpha", "zeta", "a.md", "B.md", "file2.md", "file10.md"]);
        assert!(l.entries[0].dir && !l.entries[2].dir);
        assert!(list_dir(&t.0.join("missing")).is_err());
    }

    #[test]
    fn create_never_overwrites() {
        let t = TempDir::new("create");
        let p = create_note(&t.0, "Note").unwrap();
        assert_eq!(name_of(&p), "Note.md");
        fs::write(&p, "keep me").unwrap();
        assert!(create_note(&t.0, "Note.md").is_err());
        assert_eq!(fs::read_to_string(&p).unwrap(), "keep me");
        assert_eq!(name_of(&create_note(&t.0, "log.txt").unwrap()), "log.txt");
        create_folder(&t.0, "Sub").unwrap();
        assert!(create_folder(&t.0, "sub").is_err());
        assert!(create_note(&t.0, "bad|name").is_err());
    }

    #[test]
    fn rename_refuses_taken_names_but_allows_case_changes() {
        let t = TempDir::new("rename");
        let a = t.file("a.md", "A");
        t.file("b.md", "B");
        assert!(rename(&a, "b.md").is_err());
        assert_eq!(fs::read_to_string(t.0.join("b.md")).unwrap(), "B");
        let up = rename(&a, "A.md").unwrap();
        assert_eq!(names(&list_dir(&t.0).unwrap()), ["A.md", "b.md"]);
        let moved = rename(&up, "c.txt").unwrap();
        assert_eq!(fs::read_to_string(moved).unwrap(), "A");
        assert!(rename(&t.0.join("c.txt"), "..\\escape.md").is_err());
    }

    #[test]
    fn copies_get_free_names() {
        let t = TempDir::new("copy");
        let p = t.file("Procedures.md", "text");
        let c1 = copy(&p, &t.0).unwrap();
        let c2 = copy(&p, &t.0).unwrap();
        assert_eq!(name_of(Path::new(&c1.path)), "Procedures copy.md");
        assert_eq!(name_of(Path::new(&c2.path)), "Procedures copy 2.md");
        // Into another folder: the same name while it is free.
        let other = create_folder(&t.0, "Other").unwrap();
        assert_eq!(name_of(Path::new(&copy(&p, &other).unwrap().path)), "Procedures.md");
        assert_eq!(name_of(Path::new(&copy(&p, &other).unwrap().path)), "Procedures copy.md");
    }

    #[test]
    fn folder_copy_is_recursive_and_cannot_nest_in_itself() {
        let t = TempDir::new("copydir");
        t.file("Work/a.md", "A");
        t.file("Work/deep/b.md", "B");
        let work = t.0.join("Work");
        let r = copy(&work, &t.0).unwrap();
        assert_eq!(name_of(Path::new(&r.path)), "Work copy");
        assert_eq!(fs::read_to_string(Path::new(&r.path).join("deep/b.md")).unwrap(), "B");
        assert!(copy(&work, &work.join("deep")).is_err());
        assert!(copy(&work, &work).is_err());
        // No staging folders left behind.
        assert!(list_dir(&t.0).unwrap().entries.iter().all(|e| !e.name.contains("notepadmd")));
        assert!(fs::read_dir(&t.0).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().contains("notepadmd")));
    }

    #[test]
    fn move_checks_targets() {
        let t = TempDir::new("move");
        let a = t.file("a.md", "A");
        let dest = create_folder(&t.0, "Dest").unwrap();
        t.file("Dest/a.md", "other");
        assert_eq!(move_to(&a, &dest, false).unwrap_err(), "EXISTS:a.md");
        assert_eq!(fs::read_to_string(dest.join("a.md")).unwrap(), "other");
        let r = move_to(&a, &dest, true).unwrap();
        assert_eq!(name_of(Path::new(&r.path)), "a copy.md");
        assert!(!a.exists());
        assert!(move_to(Path::new(&r.path), &dest, false).unwrap_err().contains("already in that folder"));
        let sub = t.file("Dest/Sub/x.md", "x").parent().unwrap().to_path_buf();
        assert!(move_to(&dest, &sub, false).unwrap_err().contains("into itself"));
        assert!(move_to(&dest, &dest, false).is_err());
        let r = move_to(&sub, &t.0, false).unwrap();
        assert_eq!(fs::read_to_string(Path::new(&r.path).join("x.md")).unwrap(), "x");
    }

    #[test]
    fn search_finds_names_and_lines() {
        let t = TempDir::new("search");
        t.file("Work/Meetings.md", "first line\nThe Quick brown fox\r\nnothing\nquick again");
        t.file("Personal/quicklist.txt", "milk");
        t.file("bin.md", "has\0binary quick");
        t.file("utf16.txt", "");
        let mut u16 = vec![0xFF, 0xFE];
        for u in "line one\nQUICK in UTF-16".encode_utf16() {
            u16.extend_from_slice(&u.to_le_bytes());
        }
        fs::write(t.0.join("utf16.txt"), u16).unwrap();
        let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        SEARCH_GEN.store(7, Ordering::SeqCst);
        let mut names_found = vec![];
        let d = search(&t.0, "QUICK", false, 7, |h| names_found.extend(h.into_iter().map(|x| x.name)));
        assert_eq!(names_found, ["quicklist.txt"]);
        assert!(!d.cancelled);
        let mut hits = vec![];
        search(&t.0, "quick", true, 7, |h| hits.extend(h));
        hits.sort_by(|a, b| a.name.cmp(&b.name));
        let names: Vec<_> = hits.iter().map(|h| h.name.as_str()).collect();
        assert_eq!(names, ["Meetings.md", "utf16.txt"]);
        let m = &hits[0];
        assert_eq!(m.count, 2);
        assert_eq!((m.lines[0].line, m.lines[0].col), (2, 4));
        assert_eq!((m.lines[0].before.as_str(), m.lines[0].hit.as_str(), m.lines[0].after.as_str()), ("The ", "Quick", " brown fox"));
        assert_eq!(hits[1].lines[0].line, 2);
        // Scoped to one folder.
        let mut scoped = vec![];
        search(&t.0.join("Personal"), "quick", true, 7, |h| scoped.extend(h));
        assert!(scoped.is_empty());
    }

    #[test]
    fn a_newer_search_stops_the_old_one() {
        let t = TempDir::new("cancel");
        for i in 0..50 {
            t.file(&format!("d{i}/n.md"), "needle");
        }
        let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        SEARCH_GEN.store(2, Ordering::SeqCst); // the page has moved on to search 2
        let mut got = 0;
        let d = search(&t.0, "needle", true, 1, |h| got += h.len());
        assert!(d.cancelled);
        assert_eq!(got, 0);
    }

    #[test]
    fn recycle_bin_only_on_fixed_drives() {
        assert!(!has_recycle_bin(Path::new(r"\\server\share\notes")));
        assert!(!has_recycle_bin(Path::new(r"\\?\UNC\server\share\notes")));
        assert!(has_recycle_bin(&std::env::temp_dir()));
    }

    #[test]
    fn utf16_columns_count_surrogate_pairs() {
        let line: Vec<char> = "😀 needle".chars().collect();
        let lower = lower_chars("😀 needle");
        let h = find_in_line(&line, &lower, &lower_chars("needle")).unwrap();
        assert_eq!(h.col, 3);
    }
}
