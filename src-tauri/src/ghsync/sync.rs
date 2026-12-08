//! GitHub Sync, stage 2: commit the selected folder's changes and push them.
//!
//! What a sync may do, and nothing more:
//! - Make one commit on the current branch with the folder's saved changes ("capture"), built in a
//!   scratch index of the app's own, so the user's staging is never used.
//! - Move the branch from the commit it was on (H) to that new commit (T) with a compare-and-swap,
//!   and update the real index for the folder's paths only, while holding Git's own index.lock.
//!   Nothing in the working tree is written.
//! - Push T to the same branch on GitHub without force, guarded by a pre-push hook of the app's own
//!   that refuses unless GitHub's branch is still exactly the commit that was fetched (R).
//!
//! When GitHub has commits the branch doesn't have and the folder has no local changes, they are
//! pulled (see `pull`): each is proved to touch only the folder, the files are checked against
//! the old commit and changed through handles held open, and the branch moves only after that.
//! A deleted file is kept in the app's recovery folder. Otherwise it refuses (and changes
//! nothing) when GitHub has commits the branch doesn't have, when a commit to be pushed touches anything outside the folder, when something in the
//! folder is staged, and when an open tab with unsaved changes is inside the folder.
//!
//! Before the branch and index are changed, a journal is written to the app's data folder. If the
//! app stops part-way, the next sync looks at the journal and finishes or undoes only states it can
//! prove exactly; anything else is reported as needing recovery and blocks further syncs.

#![allow(clippy::result_large_err)]

use std::ffi::OsStr;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use serde::{Deserialize, Serialize};

use super::repo::{self, Ctx, Found, Report, LOCAL, NETWORK};
use super::run::Git;
use super::url::RepoUrl;

pub const COMMIT_MESSAGE: &str = "Sync files with notepad.md";
/// Most commits a single sync will check and push.
const MAX_OUTGOING: usize = 500;
/// The index is read whole; larger ones are refused.
const MAX_INDEX: u64 = 256 * 1024 * 1024;

/// The app's own folders for a sync.
pub struct Paths {
    /// Scratch files of the current run and the journal (journal.json).
    pub work: PathBuf,
    /// Holds only the push guard (pre-push), used as core.hooksPath for the push alone.
    pub guard: PathBuf,
    /// Lock files, one per repository, held while a sync runs (shared by every copy of the app).
    pub leases: PathBuf,
    /// Copies of files a pull deleted (kept), and the journal's file copies during a pull.
    pub recovery: PathBuf,
}

impl Paths {
    pub fn journal(&self) -> PathBuf {
        self.work.join("journal.json")
    }
}

/// The fixed pre-push hook. Git gives it one line per ref being pushed on stdin:
/// "<local ref> <local oid> <remote ref> <remote oid>". It allows exactly one line, for exactly the
/// commit, branch and old remote commit the app expects; anything else stops the push before any
/// object is sent. It leaves a mark so the app can tell it really ran.
pub const GUARD_HOOK: &str = "#!/bin/sh\n\
# notepad.md GitHub Sync push guard. Written by the app; do not edit.\n\
n=0\n\
while read lref loid rref roid; do\n\
  n=$((n+1))\n\
  [ \"$loid\" = \"$NMD_GUARD_NEW\" ] || exit 1\n\
  [ \"$rref\" = \"$NMD_GUARD_REF\" ] || exit 1\n\
  [ \"$roid\" = \"$NMD_GUARD_OLD\" ] || exit 1\n\
done\n\
[ \"$n\" = 1 ] || exit 1\n\
[ -n \"$NMD_GUARD_MARK\" ] || exit 1\n\
echo ok > \"$NMD_GUARD_MARK\" || exit 1\n\
exit 0\n";

/* ---------------- paths and scope ---------------- */

#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Scope {
    Inside,
    Outside,
    /// Names the selected folder (or a folder above it) with different letter case, or is a file
    /// that would replace it: refused, since on Windows it is the same place.
    Clash,
}

/// `path` is a repository path as Git prints it ('/'-separated); `prefix` is the selected folder
/// ("" = whole repository, otherwise ending in '/').
pub fn scope_of(path: &str, prefix: &str) -> Scope {
    if prefix.is_empty() {
        return Scope::Inside;
    }
    if path.starts_with(prefix) && path.len() > prefix.len() {
        return Scope::Inside;
    }
    let lp = path.to_ascii_lowercase();
    let lx = prefix.to_ascii_lowercase();
    if lp.starts_with(&lx) {
        // The folder itself under another case, or a different-case spelling of it.
        return Scope::Clash;
    }
    // A file at the folder's own place or at one of the folders above it.
    if lx.starts_with(&(lp.clone() + "/")) {
        return Scope::Clash;
    }
    Scope::Outside
}

/// Whether a full path (an open tab) is inside the selected folder.
pub fn path_inside(folder: &Path, file: &str) -> bool {
    let f = crate::vault::key_of(&folder.to_string_lossy());
    let p = crate::vault::key_of(file);
    let f = f.trim_end_matches('\\').to_string();
    p.len() > f.len() && p.starts_with(&f) && p[f.len()..].starts_with('\\')
}

/* ---------------- raw Git output ---------------- */

/// One record of `diff-tree --raw -z --no-renames`.
#[derive(Debug, PartialEq)]
pub struct Change {
    pub old_mode: String,
    pub new_mode: String,
    pub path: String,
}

pub fn parse_raw_diff(raw: &[u8]) -> Option<Vec<Change>> {
    let mut out = Vec::new();
    let mut it = raw.split(|b| *b == 0);
    while let Some(meta) = it.next() {
        if meta.is_empty() {
            break;
        }
        let meta = std::str::from_utf8(meta).ok()?;
        let path = std::str::from_utf8(it.next()?).ok()?;
        let m: Vec<&str> = meta.strip_prefix(':')?.split(' ').collect();
        if m.len() != 5 || path.is_empty() {
            return None;
        }
        out.push(Change { old_mode: m[0].into(), new_mode: m[1].into(), path: path.into() });
    }
    Some(out)
}

fn plain_file_mode(m: &str) -> bool {
    matches!(m, "000000" | "100644" | "100755")
}

/// Every change must be a plain file inside the folder.
fn changes_allowed(changes: &[Change], prefix: &str) -> Result<(), Report> {
    for ch in changes {
        if !plain_file_mode(&ch.old_mode) || !plain_file_mode(&ch.new_mode) {
            return Err(Report::blocked("link_or_submodule", "A change includes a link or a submodule, which GitHub Sync doesn't support."));
        }
        match scope_of(&ch.path, prefix) {
            Scope::Inside => {}
            Scope::Outside => {
                return Err(Report::blocked(
                    "outside_change",
                    "A local commit changes files outside the sync folder, so nothing was pushed. Push it with Git yourself.",
                ))
            }
            Scope::Clash => return Err(Report::blocked("case_clash", "A change names the sync folder with different letter case, so nothing was pushed.")),
        }
    }
    Ok(())
}

/// The sync's view of `git status` for the folder.
#[derive(Debug, Default, PartialEq)]
pub struct FolderStatus {
    /// Paths in the folder that are modified, type-changed or new (filters are checked on these).
    pub changed: Vec<String>,
    /// Any change in the folder at all (including deletions).
    pub any: bool,
}

pub fn folder_status(raw: &[u8], prefix: &str) -> Result<FolderStatus, Report> {
    let mut st = FolderStatus::default();
    for rec in raw.split(|b| *b == 0).filter(|r| !r.is_empty()) {
        let r = std::str::from_utf8(rec).map_err(|_| Report::blocked("bad_name", "A file name in the repository isn't valid UTF-8."))?;
        let (path, xy, sub) = match r.as_bytes()[0] {
            b'1' => {
                let f: Vec<&str> = r.splitn(9, ' ').collect();
                if f.len() != 9 {
                    return Err(Report::blocked("git_failed", "Git couldn't read the repository's status."));
                }
                (f[8], f[1], f[2])
            }
            b'?' => (r.get(2..).unwrap_or(""), "??", "N..."),
            b'u' => return Err(Report::blocked("unmerged", "The repository has unresolved merge conflicts.")),
            b'2' => return Err(Report::blocked("git_failed", "Git couldn't read the repository's status.")),
            _ => continue,
        };
        match scope_of(path, prefix) {
            Scope::Outside => continue,
            Scope::Clash => return Err(Report::blocked("case_clash", "A file names the sync folder with different letter case.")),
            Scope::Inside => {}
        }
        if sub != "N..." {
            return Err(Report::blocked("link_or_submodule", "The folder contains a submodule, which GitHub Sync doesn't support."));
        }
        if xy == "??" {
            if path.ends_with('/') {
                return Err(Report::blocked("nested_repo", "The folder contains another Git repository, which GitHub Sync doesn't support."));
            }
            st.changed.push(path.to_string());
            st.any = true;
            continue;
        }
        let (x, y) = (xy.as_bytes()[0], xy.as_bytes()[1]);
        if x != b'.' || y == b'A' {
            return Err(Report::blocked(
                "staged_in_folder",
                "Some changes in the sync folder are staged in Git. Commit or unstage them first, so GitHub Sync doesn't mix them up.",
            ));
        }
        if y == b'M' || y == b'T' {
            st.changed.push(path.to_string());
        }
        st.any = true;
    }
    Ok(st)
}

/// `git check-attr -z filter` output: path, attribute, value triples.
pub fn filter_attrs_set(raw: &[u8]) -> bool {
    let parts: Vec<&[u8]> = raw.split(|b| *b == 0).collect();
    parts.chunks(3).filter(|c| c.len() == 3).any(|c| c[2] != b"unspecified" && c[2] != b"unset")
}

/* ---------------- journal ---------------- */

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Journal {
    pub version: u32,
    pub top: String,
    pub git_dir: String,
    pub index_path: String,
    pub branch_ref: String,
    pub old_commit: String,
    pub new_commit: String,
    /// Copies of the index before and after, kept next to the journal.
    pub index_before: String,
    pub index_after: String,
    /// Pull only: the files written, with copies of their bytes before and after.
    #[serde(default)]
    pub files: Vec<pull::FileStep>,
}

fn write_journal(paths: &Paths, j: &Journal) -> Result<(), Report> {
    let bytes = serde_json::to_vec_pretty(j).map_err(|_| internal())?;
    crate::fileio::save_file(&paths.journal(), &bytes).map_err(|_| internal())
}

pub fn read_journal(paths: &Paths) -> Option<Result<Journal, ()>> {
    let p = paths.journal();
    if !p.exists() {
        return None;
    }
    Some(std::fs::read(&p).ok().and_then(|b| serde_json::from_slice::<Journal>(&b).ok()).ok_or(()))
}

fn clear_journal(paths: &Paths, j: &Journal) {
    let _ = std::fs::remove_file(paths.journal());
    let _ = std::fs::remove_file(&j.index_before);
    let _ = std::fs::remove_file(&j.index_after);
    pull::clear_copies(&j.files);
}

pub fn recovery_report() -> Report {
    Report::blocked(
        "recovery_required",
        "Sync interrupted. Recovery required: check the repository with Git, then choose Clear recovery in Settings > GitHub Sync.",
    )
}

fn internal() -> Report {
    Report::blocked("internal", "GitHub Sync couldn't use its working folder.")
}

fn changed_during() -> Report {
    Report::blocked("changed_during", "The repository changed while syncing, so nothing was changed. Try again.")
}

fn lock_path(index: &Path) -> PathBuf {
    let mut s = index.as_os_str().to_owned();
    s.push(".lock");
    PathBuf::from(s)
}

fn read_capped(p: &Path) -> Option<Vec<u8>> {
    let m = std::fs::metadata(p).ok()?;
    if !m.is_file() || m.len() > MAX_INDEX {
        return None;
    }
    std::fs::read(p).ok()
}

/// Looks at a journal left by an interrupted sync. Finishes or undoes it only for the exact states
/// below; Ok(()) means the repository is in a known state and the journal is gone.
fn reconcile(c: &Ctx, paths: &Paths, j: &Journal) -> Result<(), Report> {
    let top = Path::new(&j.top);
    let index = Path::new(&j.index_path);
    let lock = lock_path(index);
    let (Some(before), Some(after)) = (read_capped(Path::new(&j.index_before)), read_capped(Path::new(&j.index_after))) else {
        return Err(recovery_report());
    };
    if !top.is_dir() {
        return Err(recovery_report());
    }
    let o = c.git(top, &["rev-parse", "--verify", "-q", &j.branch_ref], LOCAL)?;
    let at = String::from_utf8_lossy(&o.stdout).trim().to_string();
    let real = read_capped(index);
    let locked = if lock.exists() { Some(read_capped(&lock)) } else { None };
    let is_old = at == j.old_commit;
    let is_new = at == j.new_commit;
    // A pull's files: all as before, or all as after (both true when there are none).
    let (fb, fa) = pull::file_states(&j.files).map_err(|_| recovery_report())?;
    let pulled = !j.files.is_empty();
    match (is_old, is_new, real.as_deref(), locked) {
        // Finished, or never started.
        (_, true, Some(r), None) if r == after && fa => {}
        (true, _, Some(r), None) if r == before && fb => {}
        // Stopped with our lock written but the branch not moved: remove our lock.
        (true, _, Some(r), Some(Some(l))) if r == before && l == after && fb => {
            std::fs::remove_file(&lock).map_err(|_| recovery_report())?;
        }
        // A pull's files all written, the branch not yet moved: move it (only from H) and finish.
        (true, _, Some(r), Some(Some(l))) if pulled && fa && r == before && l == after => {
            let o = c.git(top, &["update-ref", "-m", "notepad.md: sync", &j.branch_ref, &j.new_commit, &j.old_commit], LOCAL)?;
            if o.code != Some(0) || std::fs::rename(&lock, index).is_err() {
                return Err(recovery_report());
            }
        }
        (true, _, Some(r), None) if pulled && fa && r == before => {
            if !write_lock(&lock, &after) {
                return Err(recovery_report());
            }
            let o = c.git(top, &["update-ref", "-m", "notepad.md: sync", &j.branch_ref, &j.new_commit, &j.old_commit], LOCAL);
            if !o.is_ok_and(|o| o.code == Some(0)) || std::fs::rename(&lock, index).is_err() {
                return Err(recovery_report());
            }
        }
        // Branch moved, index not yet replaced: finish replacing it.
        (_, true, Some(r), Some(Some(l))) if r == before && l == after && fa => {
            std::fs::rename(&lock, index).map_err(|_| recovery_report())?;
        }
        (_, true, Some(r), None) if r == before && fa => {
            if !write_lock(&lock, &after) || std::fs::rename(&lock, index).is_err() {
                let _ = std::fs::remove_file(&lock);
                return Err(recovery_report());
            }
        }
        _ => return Err(recovery_report()),
    }
    clear_journal(paths, j);
    Ok(())
}

/// Takes Git's index lock (only if free) and fills it with `bytes`.
fn write_lock(lock: &Path, bytes: &[u8]) -> bool {
    let Ok(mut f) = OpenOptions::new().write(true).create_new(true).open(lock) else { return false };
    let ok = f.write_all(bytes).and_then(|_| f.sync_all()).is_ok();
    drop(f);
    if !ok {
        let _ = std::fs::remove_file(lock);
    }
    ok
}

/* ---------------- one sync per repository ---------------- */

/// Held for the whole sync: an exclusive (no sharing) handle on a lock file named after the
/// repository's Git folder, so two copies of the app can't sync the same repository at once.
pub struct Lease(#[allow(dead_code)] std::fs::File);

fn lease(paths: &Paths, common: &Path) -> Result<Lease, Report> {
    use std::hash::{Hash, Hasher};
    use std::os::windows::fs::OpenOptionsExt;
    std::fs::create_dir_all(&paths.leases).map_err(|_| internal())?;
    let mut h = std::collections::hash_map::DefaultHasher::new();
    crate::vault::key_of(&common.to_string_lossy()).hash(&mut h);
    let file = paths.leases.join(format!("{:016x}.lock", h.finish()));
    match OpenOptions::new().read(true).write(true).create(true).truncate(false).share_mode(0).open(&file) {
        Ok(f) => Ok(Lease(f)),
        Err(_) => Err(Report::blocked("busy_other", "Another notepad.md window is syncing this repository. Try again shortly.")),
    }
}

/* ---------------- the sync ---------------- */

/// Checks only a sync needs (status-only checks don't use these).
fn sync_checks(c: &Ctx, f: &Found) -> Result<(), Report> {
    let get = |key: &str| f.config.iter().rev().find(|(_, k, _)| k == key).map(|(_, _, v)| v.clone());
    if get("commit.gpgsign").is_some_and(|v| repo::truthy(&v)) {
        return Err(Report::blocked("signing", "Git is set to sign every commit (commit.gpgSign), which GitHub Sync can't do yet."));
    }
    if get("core.splitindex").is_some_and(|v| repo::truthy(&v)) || get("index.sparse").is_some_and(|v| repo::truthy(&v)) {
        return Err(Report::blocked("index_format", "The repository uses a split or sparse index, which GitHub Sync doesn't support."));
    }
    if std::fs::read_dir(&f.git_dir).map(|rd| rd.flatten().any(|e| e.file_name().to_string_lossy().starts_with("sharedindex."))).unwrap_or(true) {
        return Err(Report::blocked("index_format", "The repository uses a split index, which GitHub Sync doesn't support."));
    }
    for who in ["GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"] {
        let o = c.git(&f.top, &["var", who], LOCAL)?;
        if o.code != Some(0) || o.stdout.is_empty() {
            return Err(Report::blocked("no_identity", "Git doesn't know your name and email yet. Set user.name and user.email in Git first."));
        }
    }
    Ok(())
}

/// Every commit in old..new, against every one of its parents, and the range as a whole, may only
/// change plain files inside the folder.
fn prove_outgoing(c: &Ctx, f: &Found, old: &str, new: &str) -> Result<u32, Report> {
    let range = format!("{old}..{new}");
    let s = c.text(&f.top, &["rev-list", "--topo-order", "--parents", &range, "--"])?;
    let lines: Vec<&str> = s.lines().filter(|l| !l.is_empty()).collect();
    if lines.len() > MAX_OUTGOING {
        return Err(Report::blocked("too_many", "There are too many local commits to check. Push them with Git yourself."));
    }
    for line in &lines {
        let ids: Vec<&str> = line.split(' ').collect();
        if ids.iter().any(|x| x.len() != 40 || !x.bytes().all(|b| b.is_ascii_hexdigit())) {
            return Err(Report::blocked("git_failed", "Git couldn't read the repository's history."));
        }
        if ids.len() < 2 {
            return Err(Report::blocked("root_commit", "A local commit has no parent, which GitHub Sync doesn't support."));
        }
        for parent in &ids[1..] {
            diff_allowed(c, f, parent, ids[0])?;
        }
    }
    diff_allowed(c, f, old, new)?;
    Ok(lines.len() as u32)
}

fn diff_allowed(c: &Ctx, f: &Found, a: &str, b: &str) -> Result<(), Report> {
    let o = c.git(&f.top, &["diff-tree", "--no-commit-id", "--raw", "-r", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", a, b, "--"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository's history."));
    }
    let changes = parse_raw_diff(&o.stdout).ok_or_else(|| Report::blocked("git_failed", "Git couldn't read the repository's history."))?;
    changes_allowed(&changes, &f.prefix)
}

/// No checked-in clean/smudge filter may run on the files being committed.
fn check_filters(c: &Ctx, f: &Found, paths: &[String]) -> Result<(), Report> {
    for chunk in paths.chunks(60) {
        let mut args: Vec<&str> = vec!["check-attr", "-z", "filter", "--"];
        args.extend(chunk.iter().map(String::as_str));
        let o = c.git(&f.top, &args, LOCAL)?;
        if o.code != Some(0) {
            return Err(Report::blocked("git_failed", "Git couldn't read the repository's attributes."));
        }
        if filter_attrs_set(&o.stdout) {
            return Err(Report::blocked("filter", "Some files in the folder use a Git filter (such as Git LFS), which GitHub Sync doesn't support."));
        }
    }
    Ok(())
}

fn oid(s: &str) -> Option<String> {
    let s = s.trim();
    (s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit())).then(|| s.to_string())
}

/// Builds a commit of the folder's saved state in a scratch index. Returns None when the folder's
/// state is already what H has (for example only line-ending differences).
fn capture(c: &Ctx, f: &Found, paths: &Paths) -> Result<Option<String>, Report> {
    let scratch = paths.work.join("scratch-index");
    let _ = std::fs::remove_file(&scratch);
    let env = [("GIT_INDEX_FILE", scratch.as_os_str())];
    let failed = || Report::blocked("commit_failed", "The folder's changes couldn't be prepared for a commit.");
    let run = |args: &[&str]| -> Result<String, Report> {
        let o = c.git_env(&f.top, args, &env, LOCAL)?;
        if o.code != Some(0) {
            return Err(failed());
        }
        Ok(String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let spec = if f.prefix.is_empty() { "." } else { f.prefix.as_str() };
    let result = (|| {
        run(&["read-tree", &f.head])?;
        run(&["--literal-pathspecs", "add", "-A", "--", spec])?;
        let tree = oid(&run(&["write-tree"])?).ok_or_else(failed)?;
        let head_tree = oid(&c.text(&f.top, &["rev-parse", &format!("{}^{{tree}}", f.head)])?).ok_or_else(failed)?;
        if tree == head_tree {
            return Ok(None);
        }
        // The new tree against H: plain files inside the folder only.
        diff_allowed(c, f, &f.head, &tree)?;
        let o = c.git(&f.top, &["commit-tree", "--no-gpg-sign", "-p", &f.head, "-m", COMMIT_MESSAGE, &tree], LOCAL)?;
        let commit = oid(&String::from_utf8_lossy(&o.stdout)).filter(|_| o.code == Some(0)).ok_or_else(failed)?;
        // Read it back: exactly this tree, exactly one parent (H), not signed.
        let body = c.text(&f.top, &["cat-file", "commit", &commit])?;
        let header = body.split("\n\n").next().unwrap_or("");
        let parents: Vec<&str> = header.lines().filter_map(|l| l.strip_prefix("parent ")).collect();
        let tree_line = header.lines().find_map(|l| l.strip_prefix("tree "));
        if tree_line != Some(tree.as_str()) || parents != [f.head.as_str()] || header.lines().any(|l| l.starts_with("gpgsig")) {
            return Err(failed());
        }
        Ok(Some(commit))
    })();
    let _ = std::fs::remove_file(&scratch);
    result
}

/// `ls-files -s -z` records outside the folder (mode, object, stage and path all compared).
fn outside_entries(raw: &[u8], prefix: &str) -> Vec<Vec<u8>> {
    raw.split(|b| *b == 0)
        .filter(|r| !r.is_empty())
        .filter(|r| {
            let s = String::from_utf8_lossy(r);
            let path = s.split_once('\t').map(|(_, p)| p).unwrap_or("");
            scope_of(path, prefix) != Scope::Inside
        })
        .map(|r| r.to_vec())
        .collect()
}

/// Moves the branch from H to T and updates the folder's entries in the real index, nothing else.
/// For a pull, `incoming` holds the files to write; they are written with the index lock held, after
/// the journal (which lists them) and before the branch moves.
fn publish_local(c: &Ctx, f: &Found, paths: &Paths, commit: &str, mut incoming: Option<&mut pull::Incoming>) -> Result<(), Report> {
    let index = PathBuf::from(c.text(&f.top, &["rev-parse", "--path-format=absolute", "--git-path", "index"])?.trim().replace('/', "\\"));
    let lock = lock_path(&index);
    let branch_ref = format!("refs/heads/{}", f.branch);
    let before = read_capped(&index).ok_or_else(|| Report::blocked("index_format", "The repository's index couldn't be read."))?;

    // The new index: a copy of the real one, with the folder's entries moved from H to T.
    let next = paths.work.join("index-next");
    std::fs::write(&next, &before).map_err(|_| internal())?;
    let env = [("GIT_INDEX_FILE", next.as_os_str())];
    let o = c.git_env(&f.top, &["read-tree", "-m", "-i", &f.head, commit], &env, LOCAL)?;
    if o.code != Some(0) {
        let _ = std::fs::remove_file(&next);
        return Err(changed_during());
    }
    // Proof: what the user staged against H is exactly what the new index has staged against T,
    // and every entry outside the folder is identical.
    let staged_real = c.git(&f.top, &["diff-index", "--cached", "--raw", "-z", "--no-renames", &f.head, "--"], LOCAL)?;
    let staged_next = c.git_env(&f.top, &["diff-index", "--cached", "--raw", "-z", "--no-renames", commit, "--"], &env, LOCAL)?;
    let ls_real = c.git(&f.top, &["ls-files", "-s", "-z"], LOCAL)?;
    let ls_next = c.git_env(&f.top, &["ls-files", "-s", "-z"], &env, LOCAL)?;
    let after = read_capped(&next);
    let _ = std::fs::remove_file(&next);
    let all_ok = [&staged_real, &staged_next, &ls_real, &ls_next].iter().all(|o| o.code == Some(0));
    if !all_ok || staged_real.stdout != staged_next.stdout || outside_entries(&ls_real.stdout, &f.prefix) != outside_entries(&ls_next.stdout, &f.prefix) {
        return Err(changed_during());
    }
    let after = after.ok_or_else(internal)?;

    if c.cancel.load(Ordering::SeqCst) {
        return Err(repo::run_error(super::run::RunError::Cancelled));
    }

    // Journal first, so an interruption from here on can be recognised.
    let j = Journal {
        version: 1,
        top: f.top.to_string_lossy().into(),
        git_dir: f.git_dir.to_string_lossy().into(),
        index_path: index.to_string_lossy().into(),
        branch_ref: branch_ref.clone(),
        old_commit: f.head.clone(),
        new_commit: commit.to_string(),
        index_before: paths.work.join("index-before").to_string_lossy().into(),
        index_after: paths.work.join("index-after").to_string_lossy().into(),
        files: incoming.as_ref().map(|i| i.files.clone()).unwrap_or_default(),
    };
    std::fs::write(&j.index_before, &before).map_err(|_| internal())?;
    std::fs::write(&j.index_after, &after).map_err(|_| internal())?;
    write_journal(paths, &j)?;

    // The short critical section. Git commands here can't be cancelled half-way.
    let never = AtomicBool::new(false);
    let cs = Ctx { git: c.git, cancel: &never };
    let abandon = |lock_held: bool, r: Report| -> Report {
        if lock_held {
            let _ = std::fs::remove_file(&lock);
        }
        clear_journal(paths, &j);
        r
    };
    let mut lf = match OpenOptions::new().write(true).create_new(true).open(&lock) {
        Ok(h) => h,
        Err(_) => return Err(abandon(false, Report::blocked("locked", "Another Git program is using the repository right now. Try again shortly."))),
    };
    // With the lock held, nothing else may have changed the index, HEAD or the branch.
    let head_now = cs.git(&f.top, &["symbolic-ref", "-q", "HEAD"], LOCAL);
    let tip_now = cs.git(&f.top, &["rev-parse", "--verify", "-q", &branch_ref], LOCAL);
    let same = read_capped(&index).as_deref() == Some(before.as_slice())
        && head_now.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == branch_ref)
        && tip_now.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == f.head);
    if !same {
        drop(lf);
        return Err(abandon(true, changed_during()));
    }
    if let Some(inc) = incoming.as_deref_mut() {
        if let Err(touched) = inc.apply(&f.top) {
            drop(lf);
            if !touched {
                return Err(abandon(true, Report::blocked("changed_during", "A file in the folder couldn't be written, so nothing was pulled. Try again.")));
            }
            // Some files changed: the journal stays so the next sync can recognise the state.
            let _ = std::fs::remove_file(&lock);
            return Err(recovery_report());
        }
    }
    // Once a pull's files are written, a failure can't be undone here: keep the journal.
    let wrote = incoming.is_some();
    if lf.write_all(&after).and_then(|_| lf.sync_all()).is_err() {
        drop(lf);
        if wrote {
            let _ = std::fs::remove_file(&lock);
            return Err(recovery_report());
        }
        return Err(abandon(true, internal()));
    }
    drop(lf);
    // Compare-and-swap: only moves the branch if it is still exactly H.
    let moved = cs.git(&f.top, &["update-ref", "-m", "notepad.md: sync", &branch_ref, commit, &f.head], LOCAL);
    if !moved.as_ref().is_ok_and(|o| o.code == Some(0)) {
        // The branch may or may not have moved if Git couldn't be run; check before undoing.
        let tip = cs.git(&f.top, &["rev-parse", "--verify", "-q", &branch_ref], LOCAL);
        if !wrote && tip.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == f.head) {
            return Err(abandon(true, changed_during()));
        }
        return Err(recovery_report());
    }
    if std::fs::rename(&lock, &index).is_err() {
        return Err(recovery_report());
    }
    // Read back before calling it done.
    let head_after = cs.git(&f.top, &["symbolic-ref", "-q", "HEAD"], LOCAL);
    let tip_after = cs.git(&f.top, &["rev-parse", "--verify", "-q", &branch_ref], LOCAL);
    let good = head_after.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == branch_ref)
        && tip_after.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim() == commit)
        && read_capped(&index).as_deref() == Some(after.as_slice())
        && incoming.as_ref().is_none_or(|i| i.verify_after());
    if !good {
        return Err(recovery_report());
    }
    clear_journal(paths, &j);
    Ok(())
}

pub enum PushOutcome {
    Pushed,
    /// Nothing was sent: GitHub changed since the fetch, or refused the update.
    Refused(Box<Report>),
    /// The push may or may not have been accepted (timeout, cancel, unreadable answer).
    Unknown,
}

fn write_guard(dir: &Path) -> Result<(), Report> {
    std::fs::create_dir_all(dir).map_err(|_| internal())?;
    if crate::vault::link_kind(dir).unwrap_or(true) {
        return Err(internal());
    }
    // Only the guard may be in this folder.
    for e in std::fs::read_dir(dir).map_err(|_| internal())?.flatten() {
        if e.file_name() != "pre-push" {
            return Err(internal());
        }
    }
    let hook = dir.join("pre-push");
    if std::fs::read(&hook).ok().as_deref() != Some(GUARD_HOOK.as_bytes()) {
        std::fs::write(&hook, GUARD_HOOK).map_err(|_| internal())?;
    }
    if std::fs::read(&hook).ok().as_deref() != Some(GUARD_HOOK.as_bytes()) {
        return Err(internal());
    }
    Ok(())
}

/// Pushes `commit` to the remote branch, only if GitHub's branch is still `remote`.
fn push(c: &Ctx, f: &Found, paths: &Paths, remote: &str, commit: &str) -> PushOutcome {
    if let Err(r) = write_guard(&paths.guard) {
        return PushOutcome::Refused(Box::new(r));
    }
    let mark = paths.work.join("push-mark");
    let _ = std::fs::remove_file(&mark);
    if mark.exists() {
        return PushOutcome::Refused(Box::new(internal()));
    }
    let guarded = Git { exe: c.git.exe.clone(), hooks_dir: paths.guard.clone(), allow_file_transport: c.git.allow_file_transport };
    let dest = format!("refs/heads/{}", f.remote_branch);
    let spec = format!("{commit}:{dest}");
    let mark_s = mark.to_string_lossy().replace('\\', "/");
    let env: [(&str, &OsStr); 4] =
        [("NMD_GUARD_NEW", OsStr::new(commit)), ("NMD_GUARD_REF", OsStr::new(&dest)), ("NMD_GUARD_OLD", OsStr::new(remote)), ("NMD_GUARD_MARK", OsStr::new(&mark_s))];
    let args = [
        "-c",
        "push.pushOption=",
        "-c",
        "push.gpgSign=false",
        "-c",
        "push.followTags=false",
        "-c",
        "push.recurseSubmodules=no",
        "push",
        "--porcelain",
        "--no-follow-tags",
        "--recurse-submodules=no",
        "--no-signed",
        "--no-atomic",
        "--",
        &f.remote_url,
        &spec,
    ];
    let a: Vec<&OsStr> = args.iter().map(OsStr::new).collect();
    let out = guarded.run(&f.top, &a, &env, NETWORK, c.cancel);
    let guard_ran = mark.exists();
    let _ = std::fs::remove_file(&mark);
    let o = match out {
        Ok(o) => o,
        Err(super::run::RunError::Spawn) => return PushOutcome::Refused(Box::new(Report::blocked("git_failed", "Git couldn't be run."))),
        Err(_) => return PushOutcome::Unknown,
    };
    let text = String::from_utf8_lossy(&o.stdout);
    // Porcelain: "<flag>\t<from>:<to>\t<summary>" for our one ref.
    let line = text.lines().find(|l| l.split('\t').nth(1).is_some_and(|ft| ft.ends_with(&format!(":{dest}"))));
    let flag = line.and_then(|l| l.chars().next());
    match (o.code, flag) {
        (Some(0), Some(' ')) if guard_ran => PushOutcome::Pushed,
        (Some(0), _) => PushOutcome::Unknown,
        (_, Some('!')) => {
            let summary = line.and_then(|l| l.split('\t').nth(2)).unwrap_or("").to_ascii_lowercase();
            if summary.contains("fetch first") || summary.contains("non-fast-forward") || summary.contains("stale") {
                PushOutcome::Refused(Box::new(remote_changed()))
            } else {
                PushOutcome::Refused(Box::new(Report::blocked("push_rejected", "GitHub refused the push (for example, the branch is protected).")))
            }
        }
        _ => {
            let r = repo::classify_fetch_error(&o.stderr);
            if r.code == "auth_failed" || r.code == "network" {
                PushOutcome::Refused(Box::new(r))
            } else if !guard_ran && line.is_none() {
                // The guard stopped it: GitHub's branch isn't the commit that was fetched any more.
                PushOutcome::Refused(Box::new(remote_changed()))
            } else {
                PushOutcome::Refused(Box::new(Report::blocked("push_failed", "Pushing to GitHub failed.")))
            }
        }
    }
}

fn remote_changed() -> Report {
    Report::blocked("remote_changed", "Remote history changed during the sync. Sync again.")
}

/// Every commit in old..new (GitHub's new commits), proved like outgoing ones, with messages about pulling.
fn prove_incoming(c: &Ctx, f: &Found, old: &str, new: &str) -> Result<u32, Report> {
    prove_outgoing(c, f, old, new).map_err(|mut r| {
        let m = match r.code {
            "outside_change" => "A new commit on GitHub changes files outside the sync folder, so nothing was pulled. Pull it with Git yourself.",
            "root_commit" => "A new commit on GitHub has no parent, which GitHub Sync doesn't support.",
            "too_many" => "GitHub has too many new commits to check. Pull them with Git yourself.",
            "case_clash" => "A new commit on GitHub names the sync folder with different letter case, so nothing was pulled.",
            _ => return r,
        };
        r.message = m.into();
        r
    })
}

/// Fast-forwards the branch from H to GitHub's commit R and writes the folder's files to match.
fn pull_now(c: &Ctx, f: &Found, paths: &Paths, remote: &str, mut rep: Report) -> Report {
    let n = match prove_incoming(c, f, &f.head, remote) {
        Ok(n) => n,
        Err(r) => return r,
    };
    let mut inc = match pull::prepare(c, f, paths, remote) {
        Ok(i) => i,
        Err(r) => return r,
    };
    let result = publish_local(c, f, paths, remote, Some(&mut inc));
    if let Err(r) = result {
        return r;
    }
    rep.ok = true;
    rep.code = "synced";
    rep.pulled = n;
    rep.updated = inc.updated();
    rep.state = Some("equal");
    rep.behind = 0;
    rep.message = format!("GitHub Sync complete: {} received from GitHub.", repo::plural(n, "commit", "commits"));
    rep
}

/// The whole sync. `dirty_in_folder` is checked by the caller before any Git runs.
pub fn sync(git: &Git, setting: &RepoUrl, folder: &Path, paths: &Paths, cancel: &AtomicBool) -> Report {
    let c = Ctx { git, cancel };
    if std::fs::create_dir_all(&paths.work).is_err() {
        return internal();
    }
    // A broken journal blocks before anything else; a readable one is looked at under the lease.
    let journal = match read_journal(paths) {
        None => None,
        Some(Err(())) => return recovery_report(),
        Some(Ok(j)) => Some(j),
    };
    let f = match repo::discover(&c, folder, setting) {
        Ok(f) => f,
        Err(r) => return r,
    };
    let _lease = match lease(paths, &f.common) {
        Ok(l) => l,
        Err(r) => return r,
    };
    if let Some(j) = journal {
        // Only a journal for this repository can be resolved here.
        if crate::vault::key_of(&j.git_dir) != crate::vault::key_of(&f.git_dir.to_string_lossy()) {
            return recovery_report();
        }
        if let Err(r) = reconcile(&c, paths, &j) {
            return r;
        }
    }
    let mut rep = repo::base_report(&f);
    if let Err(r) = sync_checks(&c, &f) {
        return r;
    }
    let st = match repo::status_raw(&c, &f).and_then(|raw| {
        let (inside, outside) = repo::count_changes(&raw, &f.prefix, f.ignore_case);
        rep.changes = inside;
        rep.outside_changes = outside;
        folder_status(&raw, &f.prefix)
    }) {
        Ok(s) => s,
        Err(r) => return r,
    };
    // Index entries in the folder that are links or submodules.
    let spec = if f.prefix.is_empty() { "." } else { f.prefix.as_str() };
    match c.git(&f.top, &["--literal-pathspecs", "ls-files", "-s", "-z", "--", spec], LOCAL) {
        Ok(o) if o.code == Some(0) => {
            if o.stdout.split(|b| *b == 0).any(|r| r.starts_with(b"120000 ") || r.starts_with(b"160000 ")) {
                return Report::blocked("link_or_submodule", "The folder contains a link or a submodule, which GitHub Sync doesn't support.");
            }
        }
        Ok(_) => return Report::blocked("git_failed", "Git couldn't read the repository."),
        Err(r) => return r,
    }

    let remote = match repo::fetch_remote(&c, &f) {
        Ok(r) => r,
        Err(r) => return r,
    };
    if let Err(r) = repo::relate(&c, &f, &remote, &mut rep) {
        return r;
    }
    match rep.state {
        Some("behind") => {
            if st.any {
                let mut r = Report::blocked(
                    "behind_changed",
                    &format!(
                        "GitHub has {} and the folder has local changes, so nothing was synced. Pull with Git, or undo the folder's changes, then sync again.",
                        repo::plural(rep.behind, "new commit", "new commits")
                    ),
                );
                (r.state, r.behind) = (rep.state, rep.behind);
                return r;
            }
            return pull_now(&c, &f, paths, &remote, rep);
        }
        Some("diverged") => {
            let mut r = Report::blocked("diverged", "Remote history changed: local and GitHub both have new commits. Check the repository.");
            (r.state, r.ahead, r.behind) = (rep.state, rep.ahead, rep.behind);
            return r;
        }
        _ => {}
    }
    // Existing local commits first: refuse before committing anything if they can't be pushed.
    if rep.ahead > 0 {
        if let Err(r) = prove_outgoing(&c, &f, &remote, &f.head) {
            return r;
        }
    }

    let mut tip = f.head.clone();
    if st.any {
        if let Err(r) = check_filters(&c, &f, &st.changed) {
            return r;
        }
        match capture(&c, &f, paths) {
            Ok(Some(commit)) => {
                if let Err(r) = publish_local(&c, &f, paths, &commit, None) {
                    return r;
                }
                rep.committed = true;
                tip = commit;
            }
            Ok(None) => {}
            Err(r) => return r,
        }
    }
    if tip == remote {
        rep.code = "up_to_date";
        rep.message = "Up to date with GitHub.".into();
        return rep;
    }
    let count = match prove_outgoing(&c, &f, &remote, &tip) {
        Ok(n) => n,
        Err(mut r) => {
            r.committed = rep.committed;
            if rep.committed {
                r.message = format!("Local changes committed. Push failed: {}", r.message);
            }
            return r;
        }
    };
    match push(&c, &f, paths, &remote, &tip) {
        PushOutcome::Pushed => {
            rep.code = "synced";
            rep.pushed = count;
            rep.state = Some("equal");
            rep.ahead = 0;
            rep.message = format!("GitHub Sync complete: {} sent to GitHub.", repo::plural(count, "commit", "commits"));
            rep
        }
        PushOutcome::Refused(mut r) => {
            r.committed = rep.committed;
            if rep.committed {
                r.code = if r.code == "remote_changed" { "remote_changed" } else { "push_failed" };
                r.message = format!("Local changes committed. Push failed: {}", r.message);
            }
            *r
        }
        PushOutcome::Unknown => {
            let mut r = Report::blocked("push_unknown", "The push didn't finish, so whether GitHub has the changes is unknown. Sync again to check.");
            r.committed = rep.committed;
            r
        }
    }
}

mod pull;

#[cfg(test)]
mod tests;
