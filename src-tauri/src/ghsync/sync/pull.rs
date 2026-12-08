//! Stage 3: bring GitHub's new commits into the folder (fast-forward only).
//!
//! Only when the branch is strictly behind GitHub, the folder has no local changes and every new
//! commit (against every parent) changes plain files inside the folder only. Each file is written
//! through a handle the app holds without sharing, after checking that the file on disk is exactly
//! the last committed version (as Git would check it out), so another program can't change it in
//! between. New files are created only where nothing exists (not even an ignored file). Deleted
//! files are copied to the app's recovery folder first and kept there. Before anything is written
//! the journal lists every file with copies of its before and after bytes, so an interruption can
//! be finished or recognised.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::windows::fs::OpenOptionsExt;

use super::*;

const MAX_FILES: usize = 5000;
const MAX_FILE: usize = 64 * 1024 * 1024;
const MAX_TOTAL: usize = 512 * 1024 * 1024;
const SHARE_DELETE: u32 = 4;
const DELETE: u32 = 0x0001_0000;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;

/// One file in the journal: where it is, and copies of what it was and will be (None = no file).
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct FileStep {
    pub path: String,
    pub before: Option<String>,
    pub after: Option<String>,
}

struct Step {
    abs: PathBuf,
    before: Option<Vec<u8>>,
    after: Option<Vec<u8>>,
    handle: Option<File>,
}

pub struct Incoming {
    steps: Vec<Step>,
    pub files: Vec<FileStep>,
}

fn blocked(code: &'static str, msg: &str) -> Report {
    Report::blocked(code, msg)
}

fn changed() -> Report {
    blocked("changed_during", "A file in the folder changed while syncing, so nothing was pulled. Try again.")
}

/// A path from GitHub that Windows can hold safely and that names nothing special.
pub fn safe_rel(rel: &str) -> bool {
    const BAD: &[char] = &['<', '>', ':', '"', '|', '?', '*', '\\'];
    if rel.is_empty() || rel.len() > 1024 {
        return false;
    }
    rel.split('/').all(|c| {
        let lower = c.to_ascii_lowercase();
        let stem = lower.split('.').next().unwrap_or("");
        let device = matches!(stem, "con" | "prn" | "aux" | "nul" | "conin$" | "conout$")
            || ((stem.starts_with("com") || stem.starts_with("lpt")) && stem.len() == 4 && stem.as_bytes()[3].is_ascii_digit())
            || ((stem.starts_with("com") || stem.starts_with("lpt")) && ["¹", "²", "³"].iter().any(|s| stem[3..] == **s));
        let git_alias = lower == ".git" || (lower.starts_with("git~") && lower[4..].bytes().all(|b| b.is_ascii_digit()));
        !c.is_empty()
            && c != "."
            && c != ".."
            && c.len() <= 255
            && !c.ends_with('.')
            && !c.ends_with(' ')
            && !c.chars().any(|ch| (ch as u32) < 0x20 || BAD.contains(&ch))
            && !device
            && !git_alias
    })
}

/// The bytes Git would check out for `rev:path` (line endings and encoding as the working tree has them).
fn checkout_bytes(c: &Ctx, f: &Found, rev: &str, path: &str) -> Result<Vec<u8>, Report> {
    let spec = format!("{rev}:{path}");
    let o = c.git(&f.top, &["cat-file", "--filters", &spec], LOCAL)?;
    if o.code != Some(0) {
        return Err(blocked("git_failed", "Git couldn't read the new files from GitHub."));
    }
    if o.stdout.len() > MAX_FILE {
        return Err(blocked("too_big", "A new file from GitHub is too large for GitHub Sync. Pull with Git yourself."));
    }
    Ok(o.stdout)
}

/// Every existing folder from the repository's top down to `abs`'s parent is a real folder (no
/// link or junction). Returns whether the parent exists.
fn parents_plain(top: &Path, abs: &Path) -> Result<bool, Report> {
    let rel = abs.strip_prefix(top).map_err(|_| changed())?;
    let mut p = top.to_path_buf();
    let comps: Vec<_> = rel.components().collect();
    for comp in &comps[..comps.len().saturating_sub(1)] {
        p.push(comp);
        match std::fs::symlink_metadata(&p) {
            Ok(m) => {
                if !m.is_dir() || crate::vault::link_kind(&p).unwrap_or(true) {
                    return Err(blocked("link_or_submodule", "The folder contains a link or junction, which GitHub Sync doesn't support."));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(_) => return Err(changed()),
        }
    }
    Ok(true)
}

/// Opens an existing file without sharing (deletion is shared only for files to delete), and
/// proves it is the file at `abs` itself (no link on the way), has one name, and holds exactly `expect`.
fn open_verified(abs: &Path, expect: &[u8], for_delete: bool) -> Result<File, Report> {
    let mut o = OpenOptions::new();
    if for_delete {
        o.access_mode(GENERIC_READ | DELETE).share_mode(SHARE_DELETE);
    } else {
        o.access_mode(GENERIC_READ | GENERIC_WRITE).share_mode(0);
    }
    let mut h = o.open(abs).map_err(|_| blocked("in_use", "A file in the folder is open in another program, so nothing was pulled. Close it and try again."))?;
    let same_place = crate::vault::final_key(&h).is_ok_and(|k| k == crate::vault::key_of(&abs.to_string_lossy()));
    if !same_place || crate::vault::link_kind(abs).unwrap_or(true) {
        return Err(blocked("link_or_submodule", "The folder contains a link or junction, which GitHub Sync doesn't support."));
    }
    if crate::vault::file_links(&h) != 1 {
        return Err(blocked("hard_link", "A file in the folder has more than one name (a hard link), so nothing was pulled."));
    }
    let mut now = Vec::new();
    if Read::by_ref(&mut h).take(MAX_FILE as u64 + 1).read_to_end(&mut now).is_err() || now != expect {
        return Err(changed());
    }
    Ok(h)
}

/// Works out and checks every file the pull will write, and keeps the files to replace or delete
/// open so they can't change before they are written. Nothing in the repository is changed.
pub(super) fn prepare(c: &Ctx, f: &Found, paths: &Paths, remote: &str) -> Result<Incoming, Report> {
    let o = c.git(&f.top, &["diff-tree", "--no-commit-id", "--raw", "-r", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", &f.head, remote, "--"], LOCAL)?;
    let changes = parse_raw_diff(&o.stdout).filter(|_| o.code == Some(0)).ok_or_else(|| blocked("git_failed", "Git couldn't read the repository's history."))?;
    if changes.len() > MAX_FILES {
        return Err(blocked("too_many", "GitHub's new commits change too many files to check. Pull them with Git yourself."));
    }
    for ch in &changes {
        if !safe_rel(&ch.path) {
            return Err(blocked("bad_name", "A new file on GitHub has a name Windows can't use safely, so nothing was pulled."));
        }
        let base = ch.path.rsplit('/').next().unwrap_or("");
        if base.eq_ignore_ascii_case(".gitattributes") {
            return Err(blocked("attributes", "GitHub's new commits change .gitattributes, which GitHub Sync can't pull. Pull with Git yourself."));
        }
    }
    let all: Vec<String> = changes.iter().map(|ch| ch.path.clone()).collect();
    check_filters(c, f, &all)?;

    // Names in GitHub's folder that differ only in letter case can't both exist on Windows.
    let spec = if f.prefix.is_empty() { "." } else { f.prefix.as_str() };
    let o = c.git(&f.top, &["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", remote, "--", spec], LOCAL)?;
    if o.code != Some(0) {
        return Err(blocked("git_failed", "Git couldn't read the repository's history."));
    }
    let mut keys: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    for name in o.stdout.split(|b| *b == 0).filter(|n| !n.is_empty()) {
        let n = String::from_utf8_lossy(name);
        // Folders too: "A/x.md" and "a/y.md" would land in one folder.
        let mut acc = String::new();
        for part in n.split('/') {
            if !acc.is_empty() {
                acc.push('/');
            }
            acc.push_str(part);
            if let Some(other) = keys.insert(acc.to_lowercase(), acc.clone()) {
                if other != acc {
                    return Err(blocked("case_clash", "GitHub has two names that differ only in letter case, which Windows can't hold, so nothing was pulled."));
                }
            }
        }
    }

    let mut steps = Vec::new();
    let mut total = 0usize;
    for ch in &changes {
        let before = if ch.old_mode != "000000" { Some(checkout_bytes(c, f, &f.head, &ch.path)?) } else { None };
        let after = if ch.new_mode != "000000" { Some(checkout_bytes(c, f, remote, &ch.path)?) } else { None };
        total += before.as_ref().map_or(0, Vec::len) + after.as_ref().map_or(0, Vec::len);
        if total > MAX_TOTAL {
            return Err(blocked("too_big", "GitHub's new commits are too large for GitHub Sync. Pull with Git yourself."));
        }
        let abs = f.top.join(ch.path.replace('/', "\\"));
        let parent_exists = parents_plain(&f.top, &abs)?;
        let mut before = before;
        let handle = match &before {
            Some(b) => {
                if !parent_exists {
                    return Err(changed());
                }
                match open_verified(&abs, b, after.is_none()) {
                    Ok(h) => Some(h),
                    // A file checked out before a line-ending setting changed holds Git's stored
                    // bytes as they are; that is a clean copy too (git status agreed).
                    Err(r) if r.code == "changed_during" => {
                        let raw = c.git(&f.top, &["cat-file", "blob", &format!("{}:{}", f.head, ch.path)], LOCAL)?;
                        if raw.code != Some(0) || raw.stdout == *b {
                            return Err(r);
                        }
                        let h = open_verified(&abs, &raw.stdout, after.is_none())?;
                        before = Some(raw.stdout);
                        Some(h)
                    }
                    Err(r) => return Err(r),
                }
            }
            None => {
                if parent_exists {
                    match std::fs::symlink_metadata(&abs) {
                        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                        _ => {
                            return Err(blocked(
                                "would_overwrite",
                                "A new file from GitHub would replace a file Git doesn't track (perhaps an ignored file), so nothing was pulled.",
                            ))
                        }
                    }
                }
                None
            }
        };
        steps.push(Step { abs, before, after, handle });
    }

    // Copies for the journal (and the kept copies of deleted files).
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    let run = paths.recovery.join(format!("pull-{stamp}"));
    std::fs::create_dir_all(&run).map_err(|_| internal())?;
    let mut files = Vec::new();
    for (i, s) in steps.iter().enumerate() {
        let save = |name: PathBuf, bytes: &Option<Vec<u8>>| -> Result<Option<String>, Report> {
            match bytes {
                None => Ok(None),
                Some(b) => {
                    if let Some(p) = name.parent() {
                        std::fs::create_dir_all(p).map_err(|_| internal())?;
                    }
                    crate::fileio::save_file(&name, b).map_err(|_| internal())?;
                    Ok(Some(name.to_string_lossy().into()))
                }
            }
        };
        // A file to delete keeps its own name in the recovery folder, so it is easy to find.
        let before_name = if s.after.is_none() {
            let rel = s.abs.strip_prefix(&f.top).map_err(|_| internal())?;
            run.join("deleted").join(rel)
        } else {
            run.join(format!("{i}.before"))
        };
        files.push(FileStep { path: s.abs.to_string_lossy().into(), before: save(before_name, &s.before)?, after: save(run.join(format!("{i}.after")), &s.after)? });
    }
    Ok(Incoming { steps, files })
}

impl Incoming {
    /// The writes. Err(touched): whether anything on disk was changed before the failure.
    pub(super) fn apply(&mut self, top: &Path) -> Result<(), bool> {
        let mut touched = false;
        // Deletions, then replacements, then new files.
        for pass in 0..3 {
            for s in self.steps.iter_mut() {
                let kind = match (&s.before, &s.after) {
                    (Some(_), None) => 0,
                    (Some(_), Some(_)) => 1,
                    _ => 2,
                };
                if kind != pass {
                    continue;
                }
                let ok = match kind {
                    0 => std::fs::remove_file(&s.abs).is_ok(),
                    1 => {
                        let h = s.handle.as_mut().expect("held");
                        let after = s.after.as_deref().unwrap_or_default();
                        h.seek(SeekFrom::Start(0)).is_ok() && h.set_len(0).is_ok() && h.write_all(after).is_ok() && h.sync_all().is_ok()
                    }
                    _ => {
                        let parent = s.abs.parent().map(Path::to_path_buf).unwrap_or_default();
                        let after = s.after.as_deref().unwrap_or_default();
                        std::fs::create_dir_all(&parent).is_ok()
                            && parents_plain(top, &s.abs).is_ok()
                            && OpenOptions::new()
                                .write(true)
                                .create_new(true)
                                .share_mode(0)
                                .open(&s.abs)
                                .and_then(|mut h| h.write_all(after).and_then(|_| h.sync_all()))
                                .is_ok()
                    }
                };
                if !ok {
                    self.release();
                    return Err(touched);
                }
                touched = true;
                if kind == 0 {
                    s.handle = None;
                    // Folders the deletion left empty go too, as Git would do (never the top).
                    let mut p = s.abs.parent().map(Path::to_path_buf);
                    while let Some(d) = p {
                        if d == top || !d.starts_with(top) || std::fs::remove_dir(&d).is_err() {
                            break;
                        }
                        p = d.parent().map(Path::to_path_buf);
                    }
                }
            }
        }
        self.release();
        Ok(())
    }

    fn release(&mut self) {
        for s in self.steps.iter_mut() {
            s.handle = None;
        }
    }

    /// Re-reads every file: each holds exactly the new bytes, or is gone.
    pub(super) fn verify_after(&self) -> bool {
        file_states(&self.files).is_ok_and(|(_, after)| after)
    }

    /// Files whose bytes changed (for reloading open tabs; never shown).
    pub(super) fn updated(&self) -> Vec<String> {
        self.files.iter().filter(|s| s.after.is_some()).map(|s| s.path.clone()).collect()
    }
}

fn read_opt(p: &Path) -> Result<Option<Vec<u8>>, ()> {
    match std::fs::symlink_metadata(p) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(()),
        Ok(m) if !m.is_file() || m.len() > MAX_FILE as u64 => Err(()),
        Ok(_) => std::fs::read(p).map(Some).map_err(|_| ()),
    }
}

/// (every file as before, every file as after). Err when a copy can't be read.
pub fn file_states(files: &[FileStep]) -> Result<(bool, bool), ()> {
    let (mut all_before, mut all_after) = (true, true);
    for s in files {
        let copy = |c: &Option<String>| -> Result<Option<Vec<u8>>, ()> {
            match c {
                None => Ok(None),
                Some(p) => std::fs::read(p).map(Some).map_err(|_| ()),
            }
        };
        let (b, a) = (copy(&s.before)?, copy(&s.after)?);
        let now = read_opt(Path::new(&s.path)).ok();
        all_before &= now.as_ref() == Some(&b);
        all_after &= now.as_ref() == Some(&a);
    }
    Ok((all_before, all_after))
}

/// Removes the journal's copies, except the copy of a file that was deleted.
pub fn clear_copies(files: &[FileStep]) {
    let mut dirs = Vec::new();
    for s in files {
        let deleted = s.after.is_none() && !Path::new(&s.path).exists();
        for (copy, keep) in [(&s.before, deleted), (&s.after, false)] {
            if let Some(p) = copy {
                let p = PathBuf::from(p);
                if !keep {
                    let _ = std::fs::remove_file(&p);
                }
                if let Some(d) = p.parent() {
                    dirs.push(d.to_path_buf());
                }
            }
        }
    }
    // Empty folders left in the recovery folder (deepest first).
    dirs.sort_by_key(|d| std::cmp::Reverse(d.components().count()));
    for d in dirs {
        let mut p = Some(d);
        while let Some(x) = p {
            if std::fs::remove_dir(&x).is_err() || x.file_name().is_some_and(|n| n.to_string_lossy().starts_with("pull-")) {
                break;
            }
            p = x.parent().map(Path::to_path_buf);
        }
    }
}
