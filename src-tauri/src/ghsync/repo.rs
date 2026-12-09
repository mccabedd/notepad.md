//! Finding the repository behind the selected folder, refusing shapes and settings stage 1 doesn't
//! support, and the read-only status check.

// A Report is the error of the discovery steps on purpose (it is what the page shows); it is built
// once per check, so its size does not matter.
#![allow(clippy::result_large_err)]

use std::collections::HashMap;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use serde::Serialize;

use super::run::{Git, Output, RunError};
use super::url::{self, RepoUrl};

pub(super) const LOCAL: Duration = Duration::from_secs(30);
pub(super) const NETWORK: Duration = Duration::from_secs(120);
const TEMP_NS: &str = "refs/notepadmd/sync/";

/// What the page is told. `message` is plain text with no paths, URLs or Git output.
#[derive(Serialize, Debug, Clone, Default)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub ok: bool,
    pub code: &'static str,
    pub message: String,
    /// "equal" | "ahead" | "behind" | "diverged" (network check only).
    pub state: Option<&'static str>,
    pub ahead: u32,
    pub behind: u32,
    pub branch: Option<String>,
    pub remote_branch: Option<String>,
    pub remote_name: Option<String>,
    /// The selected folder inside the repository ("" = the whole repository).
    pub scope: Option<String>,
    /// Uncommitted changes (including new files) inside / outside the selected folder.
    pub changes: u32,
    pub outside_changes: u32,
    /// Settings changed while the check ran: the page should ignore this result.
    pub stale: bool,
    /// Sync only: a commit of the folder's changes was made on the local branch.
    pub committed: bool,
    /// Sync only: commits sent to GitHub.
    pub pushed: u32,
    /// Sync only: commits received from GitHub.
    pub pulled: u32,
    /// Sync only: files the pull wrote, so open tabs can be reloaded (never shown).
    pub updated: Vec<String>,
}

impl Report {
    pub fn blocked(code: &'static str, message: &str) -> Report {
        Report { ok: false, code, message: message.to_string(), ..Default::default() }
    }
}

pub fn run_error(e: RunError) -> Report {
    match e {
        RunError::Cancelled => Report::blocked("cancelled", "The GitHub Sync check was cancelled."),
        RunError::Timeout => Report::blocked("timeout", "Git took too long to answer, so the check was stopped."),
        RunError::TooMuchOutput => Report::blocked("too_large", "The repository is too large for the status check."),
        RunError::Spawn | RunError::Supervise => Report::blocked("git_failed", "Git couldn't be run."),
    }
}

pub(super) struct Ctx<'a> {
    pub git: &'a Git,
    pub cancel: &'a AtomicBool,
}

impl Ctx<'_> {
    pub fn git(&self, cwd: &Path, args: &[&str], timeout: Duration) -> Result<Output, Report> {
        self.git_env(cwd, args, &[], timeout)
    }
    pub fn git_env(&self, cwd: &Path, args: &[&str], env: &[(&str, &OsStr)], timeout: Duration) -> Result<Output, Report> {
        let a: Vec<&OsStr> = args.iter().map(OsStr::new).collect();
        self.git.run(cwd, &a, env, timeout, self.cancel).map_err(run_error)
    }
    /// Runs and requires exit code 0; stdout as UTF-8.
    pub fn text(&self, cwd: &Path, args: &[&str]) -> Result<String, Report> {
        let o = self.git(cwd, args, LOCAL)?;
        if o.code != Some(0) {
            return Err(Report::blocked("git_failed", "Git couldn't read the repository."));
        }
        String::from_utf8(o.stdout).map_err(|_| Report::blocked("git_failed", "Git couldn't read the repository."))
    }
}

fn norm(p: &str) -> String {
    crate::vault::key_of(p)
}

/// Repository config: (scope, key, value). Keys come back from Git with section and variable
/// names lower-cased; subsections (remote names, URLs) keep their case.
fn parse_config(raw: &[u8]) -> Vec<(String, String, String)> {
    let mut out = Vec::new();
    let mut it = raw.split(|b| *b == 0);
    while let (Some(scope), Some(kv)) = (it.next(), it.next()) {
        if scope.is_empty() && kv.is_empty() {
            break;
        }
        let scope = String::from_utf8_lossy(scope).into_owned();
        let kv = String::from_utf8_lossy(kv);
        let (k, v) = match kv.split_once('\n') {
            Some((k, v)) => (k.to_string(), v.to_string()),
            None => (kv.to_string(), String::new()),
        };
        out.push((scope, k, v));
    }
    out
}

pub(super) fn truthy(v: &str) -> bool {
    matches!(v.to_ascii_lowercase().as_str(), "true" | "yes" | "on" | "1" | "")
}

/// Settings that would change what a fetch talks to, run other programs from the repository, or
/// make the comparison untrustworthy. Returns a plain-words label (never the key itself, which can
/// contain a URL).
fn blocked_setting(scope: &str, key: &str, value: &str) -> Option<&'static str> {
    let repo_level = scope == "local" || scope == "worktree";
    let last = key.rsplit('.').next().unwrap_or("");
    if key.starts_with("url.") && (last == "insteadof" || last == "pushinsteadof") {
        return Some("URL rewriting (insteadOf)");
    }
    if key.starts_with("remote.") && (last == "uploadpack" || last == "receivepack") {
        return Some("a custom upload/receive program for a remote");
    }
    if key.starts_with("remote.") && (last == "promisor" || last == "partialclonefilter") || key == "extensions.partialclone" {
        return Some("a partial clone");
    }
    if key == "core.sparsecheckout" && truthy(value) {
        return Some("sparse checkout");
    }
    if key.starts_with("http.") && last == "sslverify" && !truthy(value) {
        return Some("turned-off certificate checks (http.sslVerify)");
    }
    if key == "core.worktree" || key == "core.alternaterefscommand" {
        return Some("an unusual repository layout");
    }
    if repo_level && key == "core.sshcommand" {
        return Some("a repository-specific SSH command");
    }
    if repo_level && key.starts_with("credential.") && last == "helper" {
        return Some("a repository-specific credential helper");
    }
    None
}

pub(super) struct Found {
    pub top: PathBuf,
    pub git_dir: PathBuf,
    pub common: PathBuf,
    pub prefix: String,
    pub branch: String,
    pub head: String,
    pub remote_name: String,
    pub remote_url: String,
    pub remote_branch: String,
    pub ignore_case: bool,
    /// Repository config as (scope, key, value), for checks only the sync needs.
    pub config: Vec<(String, String, String)>,
}

/// `p` with any 8.3 short names (C:\Users\RUNNER~1\...) expanded, so it compares equal to the
/// long path Git reports. Unchanged if Windows can't expand it.
pub(super) fn long_path(p: &Path) -> String {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::GetLongPathNameW;
    let wide: Vec<u16> = p.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    let mut buf = vec![0u16; 512];
    for _ in 0..2 {
        // SAFETY: `wide` is NUL-terminated and outlives the call; `buf` is a valid buffer.
        let n = unsafe { GetLongPathNameW(PCWSTR(wide.as_ptr()), Some(&mut buf)) } as usize;
        if n == 0 {
            break;
        }
        if n < buf.len() {
            return String::from_utf16_lossy(&buf[..n]);
        }
        buf = vec![0u16; n];
    }
    p.to_string_lossy().to_string()
}

/// Everything short of the network. Read-only.
pub(super) fn discover(c: &Ctx, folder: &Path, setting: &RepoUrl) -> Result<Found, Report> {
    let fs = long_path(folder);
    if !folder.is_dir() {
        return Err(Report::blocked("folder_missing", "The Local Repository Folder doesn't exist."));
    }
    if crate::vault::link_kind(folder).unwrap_or(true) {
        return Err(Report::blocked("folder_link", "The Local Repository Folder is a link or junction. Choose the folder it points to."));
    }

    let o = c.git(folder, &["rev-parse", "--is-inside-work-tree", "--is-bare-repository", "--is-shallow-repository", "--show-object-format"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("not_repo", "The Local Repository Folder isn't inside a Git repository."));
    }
    let s = String::from_utf8_lossy(&o.stdout).to_string();
    let l: Vec<&str> = s.lines().collect();
    if l.len() < 4 {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository."));
    }
    if l[1] == "true" {
        return Err(Report::blocked("bare", "The repository is a bare repository, which GitHub Sync doesn't support."));
    }
    if l[0] != "true" {
        return Err(Report::blocked("not_repo", "The Local Repository Folder isn't inside a Git working folder."));
    }
    if l[2] == "true" {
        return Err(Report::blocked("shallow", "The repository is a shallow clone, which GitHub Sync doesn't support."));
    }
    if l[3] != "sha1" {
        return Err(Report::blocked("object_format", "The repository uses SHA-256 object names, which GitHub Sync doesn't support yet."));
    }

    let s = c.text(folder, &["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"])?;
    let l: Vec<&str> = s.lines().collect();
    if l.len() < 3 {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository."));
    }
    let top = PathBuf::from(l[0].replace('/', "\\"));
    let git_dir = PathBuf::from(l[1].replace('/', "\\"));
    let common = PathBuf::from(l[2].replace('/', "\\"));
    if norm(l[1]) != norm(l[2]) {
        return Err(Report::blocked("linked_worktree", "The folder is in a linked worktree, which GitHub Sync doesn't support."));
    }
    if norm(&fs) != norm(l[0]) && !norm(&fs).starts_with(&(norm(l[0]) + "\\")) {
        return Err(Report::blocked("not_repo", "The Local Repository Folder isn't inside its repository's working folder."));
    }

    let s = c.text(folder, &["rev-parse", "--show-prefix", "--show-superproject-working-tree"])?;
    let mut l = s.lines();
    let prefix = l.next().unwrap_or("").to_string();
    if l.any(|x| !x.is_empty()) {
        return Err(Report::blocked("submodule", "The folder is inside a submodule, which GitHub Sync doesn't support."));
    }

    // Branch and commit.
    let o = c.git(folder, &["symbolic-ref", "-q", "HEAD"], LOCAL)?;
    let head_ref = String::from_utf8_lossy(&o.stdout).trim().to_string();
    let Some(branch) = head_ref.strip_prefix("refs/heads/").filter(|_| o.code == Some(0)).map(str::to_string) else {
        return Err(Report::blocked("detached", "The repository isn't on a branch (detached HEAD)."));
    };
    let o = c.git(folder, &["rev-parse", "--verify", "-q", "HEAD^{commit}"], LOCAL)?;
    let head = String::from_utf8_lossy(&o.stdout).trim().to_string();
    if o.code != Some(0) || head.len() != 40 {
        return Err(Report::blocked("unborn", "The branch has no commits yet."));
    }

    // Files on disk Git would honour but config doesn't show.
    for (dir, name, code, msg) in [
        (&common, "objects\\info\\alternates", "alternates", "The repository borrows objects from another repository (alternates)."),
        (&common, "info\\grafts", "grafts", "The repository uses grafts."),
        (&git_dir, "MERGE_HEAD", "in_progress", "A merge is in progress in the repository. Finish or abort it first."),
        (&git_dir, "CHERRY_PICK_HEAD", "in_progress", "A cherry-pick is in progress in the repository. Finish or abort it first."),
        (&git_dir, "REVERT_HEAD", "in_progress", "A revert is in progress in the repository. Finish or abort it first."),
        (&git_dir, "rebase-merge", "in_progress", "A rebase is in progress in the repository. Finish or abort it first."),
        (&git_dir, "rebase-apply", "in_progress", "A rebase or patch is in progress in the repository. Finish or abort it first."),
        (&git_dir, "BISECT_LOG", "in_progress", "A bisect is in progress in the repository. Finish it first."),
        (&git_dir, "sequencer", "in_progress", "A cherry-pick or revert sequence is in progress in the repository."),
        (&git_dir, "index.lock", "locked", "Another Git program is using the repository right now. Try again shortly."),
    ] {
        if dir.join(name).exists() {
            return Err(Report::blocked(code, msg));
        }
    }

    // Config.
    let o = c.git(folder, &["config", "--null", "--list", "--show-scope"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository's settings."));
    }
    let cfg = parse_config(&o.stdout);
    for (scope, k, v) in &cfg {
        if let Some(what) = blocked_setting(scope, k, v) {
            return Err(Report::blocked("config_blocked", &format!("The repository's Git settings use {what}, which GitHub Sync doesn't support.")));
        }
    }
    let get = |key: &str| cfg.iter().rev().find(|(_, k, _)| k == key).map(|(_, _, v)| v.clone());
    let ignore_case = get("core.ignorecase").is_some_and(|v| truthy(&v));

    // Remotes whose URL is the configured repository. Exactly one must match.
    let mut urls: HashMap<String, Vec<String>> = HashMap::new();
    let mut push_urls: HashMap<String, Vec<String>> = HashMap::new();
    for (_, k, v) in &cfg {
        if let Some(rest) = k.strip_prefix("remote.") {
            if let Some(name) = rest.strip_suffix(".url") {
                urls.entry(name.to_string()).or_default().push(v.clone());
            } else if let Some(name) = rest.strip_suffix(".pushurl") {
                push_urls.entry(name.to_string()).or_default().push(v.clone());
            }
        }
    }
    let allow_file = c.git.allow_file_transport;
    let matching: Vec<(&String, &Vec<String>)> =
        urls.iter().filter(|(_, us)| us.iter().any(|u| url::parse_configured(u, allow_file).is_some_and(|p| p.same_repo(setting)))).collect();
    let (remote_name, remote_urls) = match matching.as_slice() {
        [] => return Err(Report::blocked("no_remote", "No remote in the repository points to the Remote URL.")),
        [one] => *one,
        _ => return Err(Report::blocked("ambiguous_remote", "More than one remote in the repository points to the Remote URL.")),
    };
    if remote_urls.len() != 1 {
        return Err(Report::blocked("ambiguous_remote", "The matching remote has more than one URL."));
    }
    if let Some(pu) = push_urls.get(remote_name) {
        if pu.iter().any(|u| !url::parse_configured(u, allow_file).is_some_and(|p| p.same_repo(setting))) {
            return Err(Report::blocked("pushurl_mismatch", "The matching remote pushes to a different repository (pushurl)."));
        }
    }

    // The branch's upstream, if it has one, must be that remote.
    let up_remote = get(&format!("branch.{branch}.remote"));
    let up_merge = get(&format!("branch.{branch}.merge"));
    let remote_branch = match (&up_remote, &up_merge) {
        (Some(r), Some(m)) if r == remote_name => match m.strip_prefix("refs/heads/") {
            Some(b) if !b.is_empty() => b.to_string(),
            _ => return Err(Report::blocked("upstream_mismatch", "The branch's upstream isn't a branch on the matching remote.")),
        },
        (None, None) => branch.clone(),
        _ => return Err(Report::blocked("upstream_mismatch", "The branch tracks a different remote from the Remote URL.")),
    };

    // The index: no conflicts anywhere, no hidden changes in the selected folder.
    let o = c.git(&top, &["ls-files", "-u", "-z"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository."));
    }
    if !o.stdout.is_empty() {
        return Err(Report::blocked("unmerged", "The repository has unresolved merge conflicts."));
    }
    let o = c.git(folder, &["ls-files", "-v", "-z"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository."));
    }
    for e in o.stdout.split(|b| *b == 0).filter(|e| !e.is_empty()) {
        let tag = e[0];
        if tag.is_ascii_lowercase() || tag == b'S' {
            return Err(Report::blocked("hidden_changes", "Some files in the folder are marked assume-unchanged or skip-worktree."));
        }
    }

    Ok(Found {
        top,
        git_dir,
        common,
        prefix,
        branch,
        head,
        remote_name: remote_name.clone(),
        remote_url: remote_urls[0].clone(),
        remote_branch,
        ignore_case,
        config: cfg,
    })
}

/// Counts uncommitted changes (porcelain v2 records) inside and outside the selected folder.
pub(super) fn count_changes(raw: &[u8], prefix: &str, ignore_case: bool) -> (u32, u32) {
    let (mut inside, mut outside) = (0u32, 0u32);
    let in_scope = |p: &str| {
        if prefix.is_empty() {
            true
        } else if ignore_case {
            p.len() >= prefix.len() && p[..prefix.len()].eq_ignore_ascii_case(prefix)
        } else {
            p.starts_with(prefix)
        }
    };
    for rec in raw.split(|b| *b == 0).filter(|r| !r.is_empty()) {
        let r = String::from_utf8_lossy(rec);
        let path = match r.as_bytes()[0] {
            b'1' => r.splitn(9, ' ').nth(8),
            b'u' => r.splitn(11, ' ').nth(10),
            b'?' => r.get(2..),
            // '2' (renames) is off; '#' headers and '!' ignored aren't requested.
            _ => None,
        };
        let Some(path) = path else { continue };
        if in_scope(path) {
            inside += 1;
        } else {
            outside += 1;
        }
    }
    (inside, outside)
}

pub(super) fn classify_fetch_error(stderr: &[u8]) -> Report {
    let e = String::from_utf8_lossy(stderr).to_ascii_lowercase();
    let any = |xs: &[&str]| xs.iter().any(|x| e.contains(x));
    if any(&["couldn't find remote ref", "could not find remote ref"]) {
        Report::blocked("remote_branch_missing", "The branch doesn't exist on GitHub yet.")
    } else if any(&[
        "authentication failed",
        "could not read username",
        "could not read password",
        "terminal prompts disabled",
        "permission denied (publickey",
        "repository not found",
        "access denied",
        "403",
        "host key verification failed",
    ]) {
        Report::blocked("auth_failed", "GitHub didn't accept the sign-in. Check that Git can reach this repository from a terminal (git fetch).")
    } else if any(&[
        "could not resolve host",
        "failed to connect",
        "connection timed out",
        "connection refused",
        "network is unreachable",
        "timed out",
        "unable to access",
        "ssl",
        "could not read from remote repository",
    ]) {
        Report::blocked("network", "GitHub couldn't be reached. Check the network connection.")
    } else {
        Report::blocked("fetch_failed", "Fetching from GitHub failed.")
    }
}

fn temp_ref_name() -> String {
    use std::hash::{BuildHasher, Hasher};
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
    h.write_u32(std::process::id());
    let a = h.finish();
    h.write_u64(a);
    format!("{TEMP_NS}{:016x}{:016x}/incoming", a, h.finish())
}

/// Status of the selected folder's repository. With `network` false it stops after the local
/// checks (used by the settings page); otherwise it fetches and compares.
pub fn check(git: &Git, setting: &RepoUrl, folder: &Path, network: bool, cancel: &AtomicBool) -> Report {
    let c = Ctx { git, cancel };
    let f = match discover(&c, folder, setting) {
        Ok(f) => f,
        Err(r) => return r,
    };
    let mut rep = base_report(&f);

    let o = match status_raw(&c, &f) {
        Ok(o) => o,
        Err(r) => return r,
    };
    (rep.changes, rep.outside_changes) = count_changes(&o, &f.prefix, f.ignore_case);

    if !network {
        rep.code = "ready";
        rep.message = "Repository found.".into();
        return rep;
    }

    let remote = match fetch_remote(&c, &f) {
        Ok(r) => r,
        Err(r) => return r,
    };
    if let Err(r) = relate(&c, &f, &remote, &mut rep) {
        return r;
    }
    rep.message = describe(&rep);
    rep
}

pub(super) fn base_report(f: &Found) -> Report {
    Report {
        ok: true,
        code: "ok",
        branch: Some(f.branch.clone()),
        remote_branch: Some(f.remote_branch.clone()),
        remote_name: Some(f.remote_name.clone()),
        scope: Some(f.prefix.clone()),
        ..Default::default()
    }
}

/// Full porcelain v2 status of the whole working tree (NUL-separated records).
pub(super) fn status_raw(c: &Ctx, f: &Found) -> Result<Vec<u8>, Report> {
    let o = c.git(&f.top, &["status", "--porcelain=v2", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=none"], LOCAL)?;
    if o.code != Some(0) {
        return Err(Report::blocked("git_failed", "Git couldn't read the repository's status."));
    }
    Ok(o.stdout)
}

/// Fetches the remote branch into a temporary ref, reads the commit it points at, and deletes the
/// ref again. The branch, FETCH_HEAD, remote-tracking refs and tags are not touched.
pub(super) fn fetch_remote(c: &Ctx, f: &Found) -> Result<String, Report> {
    let git = c.git;
    let temp = temp_ref_name();
    let spec = format!("refs/heads/{}:{temp}", f.remote_branch);
    let fetched = c.git(
        &f.top,
        &[
            "fetch",
            "--no-tags",
            "--no-prune",
            "--no-recurse-submodules",
            "--no-write-fetch-head",
            "--no-auto-maintenance",
            "--no-write-commit-graph",
            "--no-show-forced-updates",
            "--refmap=",
            "-q",
            "--",
            &f.remote_url,
            &spec,
        ],
        NETWORK,
    );
    // From here on the temporary ref is removed whatever happens (only if it still holds what we read).
    let remote_head = match &fetched {
        Ok(o) if o.code == Some(0) => match c.git(&f.top, &["rev-parse", "--verify", "-q", &format!("{temp}^{{commit}}")], LOCAL) {
            Ok(o) if o.code == Some(0) => Some(String::from_utf8_lossy(&o.stdout).trim().to_string()),
            _ => None,
        },
        _ => None,
    };
    cleanup(git, &f.top, &temp, remote_head.as_deref());
    match (fetched, remote_head) {
        (Err(r), _) => Err(r),
        (Ok(o), _) if o.code != Some(0) => Err(classify_fetch_error(&o.stderr)),
        (Ok(_), Some(r)) if r.len() == 40 => Ok(r),
        _ => Err(Report::blocked("fetch_failed", "Fetching from GitHub failed.")),
    }
}

/// Sets state, ahead and behind for the local commit against `remote`.
pub(super) fn relate(c: &Ctx, f: &Found, remote: &str, rep: &mut Report) -> Result<(), Report> {
    if remote == f.head {
        rep.state = Some("equal");
        (rep.ahead, rep.behind) = (0, 0);
    } else {
        let range = format!("{}...{}", f.head, remote);
        let s = c.text(&f.top, &["rev-list", "--left-right", "--count", &range, "--"])?;
        let mut n = s.split_whitespace().map(|x| x.parse::<u32>().unwrap_or(0));
        rep.ahead = n.next().unwrap_or(0);
        rep.behind = n.next().unwrap_or(0);
        rep.state = Some(match (rep.ahead, rep.behind) {
            (0, 0) => "equal",
            (_, 0) => "ahead",
            (0, _) => "behind",
            _ => "diverged",
        });
    }
    Ok(())
}

/// Deletes the temporary ref. Uses a fresh cancel flag: cleanup must run even after a cancel.
fn cleanup(git: &Git, top: &Path, temp: &str, expected: Option<&str>) {
    let never = AtomicBool::new(false);
    let mut args: Vec<&OsStr> = vec![OsStr::new("update-ref"), OsStr::new("-d"), OsStr::new(temp)];
    if let Some(e) = expected {
        args.push(OsStr::new(e));
    }
    let _ = git.run(top, &args, &[], LOCAL, &never);
}

pub(super) fn plural(n: u32, one: &str, many: &str) -> String {
    format!("{n} {}", if n == 1 { one } else { many })
}

pub(super) fn describe(r: &Report) -> String {
    let mut m = match r.state {
        Some("equal") => "Up to date with GitHub.".to_string(),
        Some("ahead") => format!("{} not on GitHub yet.", plural(r.ahead, "local commit", "local commits")),
        Some("behind") => format!("GitHub has {}.", plural(r.behind, "new commit", "new commits")),
        Some("diverged") => {
            format!("Local and GitHub have both changed: {} here, {} on GitHub.", plural(r.ahead, "commit", "commits"), plural(r.behind, "commit", "commits"))
        }
        _ => String::new(),
    };
    if r.changes > 0 {
        m.push_str(&format!(" {} in the folder.", plural(r.changes, "uncommitted change", "uncommitted changes")));
    }
    m
}

#[cfg(test)]
pub(super) mod tests;
