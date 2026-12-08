//! GitHub Sync: settings, a read-only status check (stage 1) and a sync that commits the folder's
//! changes and pushes them (stage 2, see sync.rs).
//!
//! - Off by default. While it is off no Git command runs at all (the check, validation and the
//!   startup check all refuse before resolving Git).
//! - Settings live in their own file (github-sync.json in the app's data folder), not in the
//!   page's general settings, so importing a settings file can never turn sync on or point it at a
//!   repository.
//! - The check never changes the working tree, the index, branches, the remote or Git config. It
//!   fetches the remote branch into one temporary ref under refs/notepadmd/sync/ and deletes that
//!   ref again before it returns. Fetched objects stay in the object store (as with any fetch).
//! - Messages name what is wrong in plain words; they never contain paths, URLs or Git's own output.
//! - Only the main window may use these commands.

// A Report is the error of the discovery steps on purpose (it is what the page shows); it is built
// once per check, so its size does not matter.
#![allow(clippy::result_large_err)]

mod repo;
mod run;
mod sync;
mod url;

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use serde::{Deserialize, Serialize};

pub use repo::Report;
use run::Git;

pub const MIN_GIT: (u32, u32) = (2, 40);
pub const MAX_INTERVAL: u32 = 10080;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    pub version: u32,
    pub enabled: bool,
    pub remote_url: String,
    pub git_path: String,
    pub folder: String,
    pub hide_success: bool,
    pub check_on_startup: bool,
    /// Stored only; stage 1 does not sync.
    pub auto_sync_on_startup: bool,
    /// Stored only; stage 1 does not sync. 0 = off.
    pub interval_minutes: u32,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            version: 1,
            enabled: false,
            remote_url: String::new(),
            git_path: String::new(),
            folder: String::new(),
            hide_success: false,
            check_on_startup: true,
            auto_sync_on_startup: false,
            interval_minutes: 0,
        }
    }
}

struct State {
    cfg: Mutex<Option<Config>>,
    busy: AtomicBool,
    cancel: Mutex<Arc<AtomicBool>>,
    /// Bumped on every settings change, so a check that started before it is reported as stale.
    generation: AtomicU64,
}

fn state() -> &'static State {
    static S: OnceLock<State> = OnceLock::new();
    S.get_or_init(|| State {
        cfg: Mutex::new(None),
        busy: AtomicBool::new(false),
        cancel: Mutex::new(Arc::new(AtomicBool::new(false))),
        generation: AtomicU64::new(0),
    })
}

/// Test builds only: local file:// remotes for fixtures.
pub fn fixture_mode() -> bool {
    cfg!(feature = "ghsync-fixture") && std::env::var_os("NOTEPADMD_GHSYNC_FIXTURE").is_some_and(|v| v == "1")
}

fn data_dir() -> Result<PathBuf, String> {
    crate::instance::data_dir().ok_or_else(|| "The app's data folder isn't available.".to_string())
}

fn config_path() -> Result<PathBuf, String> {
    Ok(data_dir()?.join("github-sync.json"))
}

fn load() -> Config {
    let Ok(path) = config_path() else {
        return Config::default();
    };
    let Ok(text) = std::fs::read_to_string(path) else {
        return Config::default();
    };
    match serde_json::from_str::<Config>(&text) {
        Ok(c) if c.version == 1 => sanitize(c),
        // Unreadable or from a newer version: start from the safe defaults (sync off).
        _ => Config::default(),
    }
}

/// A stored file is trusted no more than the page: anything invalid is dropped back to blank.
fn sanitize(mut c: Config) -> Config {
    let e = field_errors(&c);
    if e.iter().any(|(f, _)| *f == "remoteUrl") {
        c.remote_url.clear();
    }
    if e.iter().any(|(f, _)| *f == "gitPath") {
        c.git_path.clear();
    }
    if e.iter().any(|(f, _)| *f == "folder") {
        c.folder.clear();
    }
    c.interval_minutes = c.interval_minutes.min(MAX_INTERVAL);
    c.version = 1;
    c
}

fn save(c: &Config) -> Result<(), String> {
    let path = config_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|_| "The GitHub Sync settings couldn't be saved.".to_string())?;
    }
    let json = serde_json::to_vec_pretty(c).map_err(|_| "The GitHub Sync settings couldn't be saved.".to_string())?;
    crate::fileio::save_file(&path, &json).map_err(|_| "The GitHub Sync settings couldn't be saved.".to_string())
}

pub fn current() -> Config {
    let mut g = state().cfg.lock().unwrap_or_else(|p| p.into_inner());
    g.get_or_insert_with(load).clone()
}

fn plain_text_ok(s: &str) -> bool {
    s.len() <= 1024 && !s.chars().any(|c| c.is_control()) && s.trim() == s
}

fn absolute_windows_path(s: &str) -> bool {
    let p = Path::new(s);
    p.is_absolute() && !s.starts_with(r"\\?\") && !s.starts_with(r"\\.\")
}

/// Problems with the values themselves (nothing on disk is looked at here).
fn field_errors(c: &Config) -> Vec<(&'static str, &'static str)> {
    let mut e = Vec::new();
    if !c.remote_url.is_empty() && url::parse_configured(&c.remote_url, fixture_mode()).is_none() {
        e.push(("remoteUrl", "Use https://github.com/OWNER/REPO.git or git@github.com:OWNER/REPO.git (no user name, password or token in the URL)."));
    }
    if !c.git_path.is_empty() && !(plain_text_ok(&c.git_path) && absolute_windows_path(&c.git_path)) {
        e.push(("gitPath", "Enter a full path, such as C:\\Program Files\\Git\\cmd, or leave it blank to use PATH."));
    }
    if !c.folder.is_empty() && !(plain_text_ok(&c.folder) && absolute_windows_path(&c.folder)) {
        e.push(("folder", "Choose a folder with Browse."));
    }
    if c.interval_minutes > MAX_INTERVAL {
        e.push(("intervalMinutes", "Use 0 to 10080 minutes."));
    }
    e
}

/* ---------------- finding Git ---------------- */

#[derive(Debug, PartialEq)]
pub enum GitError {
    NotFound,
    NotGitExe,
}

/// `setting` blank: the first git.exe in an absolute PATH entry (the current folder is never
/// searched). Otherwise a folder containing git.exe, or the full path of git.exe itself.
pub fn resolve_git(setting: &str) -> Result<PathBuf, GitError> {
    if setting.is_empty() {
        let path = std::env::var_os("PATH").ok_or(GitError::NotFound)?;
        for dir in std::env::split_paths(&path) {
            if !dir.is_absolute() {
                continue;
            }
            let exe = dir.join("git.exe");
            if exe.is_file() {
                return Ok(exe);
            }
        }
        return Err(GitError::NotFound);
    }
    if !plain_text_ok(setting) || !absolute_windows_path(setting) {
        return Err(GitError::NotGitExe);
    }
    let p = PathBuf::from(setting);
    let exe = if p.is_dir() { p.join("git.exe") } else { p };
    let named_git = exe.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.eq_ignore_ascii_case("git.exe"));
    if !named_git {
        return Err(GitError::NotGitExe);
    }
    if !exe.is_file() {
        return Err(GitError::NotFound);
    }
    Ok(exe)
}

/// "git version 2.54.0.windows.1" -> (2, 54)
fn parse_version(out: &[u8]) -> Option<(u32, u32)> {
    let s = std::str::from_utf8(out).ok()?.trim();
    let v = s.strip_prefix("git version ")?;
    let mut it = v.split('.');
    let major = it.next()?.parse().ok()?;
    let minor = it.next()?.parse().ok()?;
    Some((major, minor))
}

/// An empty folder of the app's own, used as core.hooksPath so no repository hook can run.
fn hooks_dir() -> Result<PathBuf, String> {
    let dir = data_dir()?.join("github-sync").join("no-hooks");
    std::fs::create_dir_all(&dir).map_err(|_| "GitHub Sync couldn't prepare its working folder.".to_string())?;
    let link = crate::vault::link_kind(&dir).unwrap_or(true);
    let empty = std::fs::read_dir(&dir).map(|mut r| r.next().is_none()).unwrap_or(false);
    if link || !empty {
        return Err("GitHub Sync's own hooks folder isn't empty, so the check didn't run.".to_string());
    }
    Ok(dir)
}

fn prepare_git(cfg: &Config, cancel: &AtomicBool) -> Result<Git, Report> {
    let exe = resolve_git(&cfg.git_path).map_err(|e| match e {
        GitError::NotFound if cfg.git_path.is_empty() => {
            Report::blocked("git_not_found", "Git wasn't found on PATH. Install Git for Windows, or set the Git binary path.")
        }
        GitError::NotFound => Report::blocked("git_not_found", "git.exe wasn't found at the Git binary path."),
        _ => Report::blocked("git_invalid", "The Git binary path must be a folder containing git.exe, or git.exe itself."),
    })?;
    let hooks = hooks_dir().map_err(|m| Report::blocked("internal", &m))?;
    let git = Git { exe, hooks_dir: hooks, allow_file_transport: fixture_mode() };
    let out = git.run(&std::env::temp_dir(), &[std::ffi::OsStr::new("--version")], &[], Duration::from_secs(20), cancel).map_err(repo::run_error)?;
    match parse_version(&out.stdout) {
        Some(v) if out.code == Some(0) && v >= MIN_GIT => Ok(git),
        Some(_) if out.code == Some(0) => Err(Report::blocked("git_too_old", "Git 2.40 or later is needed. Update Git for Windows.")),
        _ => Err(Report::blocked("git_failed", "Git couldn't be run.")),
    }
}

/* ---------------- the check ---------------- */

#[derive(Clone, Copy, PartialEq)]
enum Job {
    Validate,
    Check,
    Sync,
}

fn sync_paths() -> Result<sync::Paths, Report> {
    let base = data_dir().map_err(|m| Report::blocked("internal", &m))?.join("github-sync");
    Ok(sync::Paths { work: base.join("work"), guard: base.join("push-guard"), leases: base.join("leases"), recovery: base.join("recovery") })
}

fn run_check(network: bool) -> Report {
    run_job(if network { Job::Check } else { Job::Validate })
}

fn run_job(job: Job) -> Report {
    let s = state();
    if s.busy.swap(true, Ordering::SeqCst) {
        return Report::blocked("busy", "GitHub Sync is already running.");
    }
    struct Release;
    impl Drop for Release {
        fn drop(&mut self) {
            state().busy.store(false, Ordering::SeqCst);
        }
    }
    let _release = Release;
    let cancel = {
        let fresh = Arc::new(AtomicBool::new(false));
        *s.cancel.lock().unwrap_or_else(|p| p.into_inner()) = fresh.clone();
        fresh
    };
    let generation = s.generation.load(Ordering::SeqCst);
    let cfg = current();
    let mut report = check_with(&cfg, job, &cancel);
    if s.generation.load(Ordering::SeqCst) != generation {
        report.stale = true;
    }
    report
}

fn check_with(cfg: &Config, job: Job, cancel: &AtomicBool) -> Report {
    if !cfg.enabled {
        return Report::blocked("disabled", "GitHub Sync is turned off.");
    }
    if !field_errors(cfg).is_empty() {
        return Report::blocked("invalid_settings", "Some GitHub Sync settings need fixing.");
    }
    let Some(remote) = url::parse_configured(&cfg.remote_url, fixture_mode()) else {
        return Report::blocked("no_url", "Enter the Remote URL in Settings > GitHub Sync.");
    };
    if cfg.folder.is_empty() {
        return Report::blocked("no_folder", "Choose the Local Repository Folder in Settings > GitHub Sync.");
    }
    let paths = match sync_paths() {
        Ok(p) => p,
        Err(r) => return r,
    };
    // An interrupted sync blocks checks too, until it is resolved.
    if job != Job::Sync && paths.journal().exists() {
        return sync::recovery_report();
    }
    let git = match prepare_git(cfg, cancel) {
        Ok(g) => g,
        Err(r) => return r,
    };
    match job {
        Job::Sync => sync::sync(&git, &remote, Path::new(&cfg.folder), &paths, cancel),
        _ => repo::check(&git, &remote, Path::new(&cfg.folder), job == Job::Check, cancel),
    }
}

/* ---------------- commands (main window only) ---------------- */

fn main_only(window: &tauri::WebviewWindow) -> Result<(), String> {
    if window.label() == "main" {
        Ok(())
    } else {
        Err("GitHub Sync is only available in the main window.".into())
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SetResult {
    config: Config,
    /// Field name -> message. Fields with errors keep their previous value.
    errors: std::collections::BTreeMap<&'static str, &'static str>,
}

fn changed() {
    let s = state();
    s.generation.fetch_add(1, Ordering::SeqCst);
    s.cancel.lock().unwrap_or_else(|p| p.into_inner()).store(true, Ordering::SeqCst);
}

#[tauri::command]
pub fn cmd_ghsync_get(window: tauri::WebviewWindow) -> Result<Config, String> {
    main_only(&window)?;
    Ok(current())
}

#[tauri::command]
pub fn cmd_ghsync_set(window: tauri::WebviewWindow, config: Config) -> Result<SetResult, String> {
    main_only(&window)?;
    let old = current();
    let errors = field_errors(&config);
    let mut next = config;
    next.version = 1;
    for (f, _) in &errors {
        match *f {
            "remoteUrl" => next.remote_url = old.remote_url.clone(),
            "gitPath" => next.git_path = old.git_path.clone(),
            "folder" => next.folder = old.folder.clone(),
            "intervalMinutes" => next.interval_minutes = old.interval_minutes,
            _ => {}
        }
    }
    if next != old {
        save(&next)?;
        *state().cfg.lock().unwrap_or_else(|p| p.into_inner()) = Some(next.clone());
        changed();
    }
    Ok(SetResult { config: next, errors: errors.into_iter().collect() })
}

#[tauri::command]
pub fn cmd_ghsync_reset(window: tauri::WebviewWindow) -> Result<Config, String> {
    main_only(&window)?;
    let d = Config::default();
    save(&d)?;
    *state().cfg.lock().unwrap_or_else(|p| p.into_inner()) = Some(d.clone());
    changed();
    Ok(d)
}

/// Local checks only (Git, folder, repository, remote, branch): no network.
#[tauri::command]
pub async fn cmd_ghsync_validate(window: tauri::WebviewWindow) -> Result<Report, String> {
    main_only(&window)?;
    tauri::async_runtime::spawn_blocking(|| run_check(false)).await.map_err(|_| "The check failed.".to_string())
}

/// The status check: local checks, then a fetch into a temporary ref and a comparison.
#[tauri::command]
pub async fn cmd_ghsync_check(window: tauri::WebviewWindow) -> Result<Report, String> {
    main_only(&window)?;
    tauri::async_runtime::spawn_blocking(|| run_check(true)).await.map_err(|_| "The check failed.".to_string())
}

/// Commits the sync folder's saved changes and pushes them. `dirty_paths` are the open tabs with
/// unsaved changes; if any is inside the folder nothing runs (the app never saves for the user).
#[tauri::command]
pub async fn cmd_ghsync_sync(window: tauri::WebviewWindow, dirty_paths: Vec<String>) -> Result<Report, String> {
    main_only(&window)?;
    let cfg = current();
    if cfg.enabled && !cfg.folder.is_empty() && dirty_paths.iter().any(|p| sync::path_inside(Path::new(&cfg.folder), p)) {
        return Ok(Report::blocked("unsaved", "Save or close edited sync files first."));
    }
    tauri::async_runtime::spawn_blocking(|| run_job(Job::Sync)).await.map_err(|_| "The sync failed.".to_string())
}

/// After an interrupted sync the user checks the repository themselves; this sets the journal
/// aside (kept as journal.json.bak) so syncing can start again.
#[tauri::command]
pub fn cmd_ghsync_clear_recovery(window: tauri::WebviewWindow) -> Result<(), String> {
    main_only(&window)?;
    if state().busy.load(Ordering::SeqCst) {
        return Err("GitHub Sync is running.".into());
    }
    let paths = sync_paths().map_err(|r| r.message)?;
    let j = paths.journal();
    if j.exists() {
        std::fs::rename(&j, paths.work.join("journal.json.bak")).map_err(|_| "The recovery note couldn't be cleared.".to_string())?;
    }
    Ok(())
}

#[tauri::command]
pub fn cmd_ghsync_cancel(window: tauri::WebviewWindow) -> Result<(), String> {
    main_only(&window)?;
    state().cancel.lock().unwrap_or_else(|p| p.into_inner()).store(true, Ordering::SeqCst);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_off_and_blank() {
        let d = Config::default();
        assert!(!d.enabled && d.remote_url.is_empty() && d.git_path.is_empty() && d.folder.is_empty());
        assert!(d.check_on_startup && !d.auto_sync_on_startup && !d.hide_success && d.interval_minutes == 0);
    }

    #[test]
    fn missing_fields_fall_back_to_defaults() {
        let c: Config = serde_json::from_str(r#"{"version":1,"enabled":true}"#).unwrap();
        assert!(c.enabled && c.check_on_startup && c.remote_url.is_empty());
    }

    #[test]
    fn stored_values_are_checked_like_page_values() {
        let c = Config {
            remote_url: "https://user:tok@github.com/o/r.git".into(),
            git_path: "git".into(),
            folder: "relative\\dir".into(),
            interval_minutes: 99999,
            ..Config::default()
        };
        let s = sanitize(c);
        assert!(s.remote_url.is_empty() && s.git_path.is_empty() && s.folder.is_empty());
        assert_eq!(s.interval_minutes, MAX_INTERVAL);
    }

    #[test]
    fn git_path_rules() {
        assert_eq!(resolve_git("git.exe"), Err(GitError::NotGitExe));
        assert_eq!(resolve_git(" C:\\Program Files\\Git\\cmd"), Err(GitError::NotGitExe));
        assert_eq!(resolve_git("C:\\Windows\\System32\\cmd.exe"), Err(GitError::NotGitExe));
        assert_eq!(resolve_git("C:\\nowhere-at-all\\git.exe"), Err(GitError::NotFound));
        assert_eq!(resolve_git("C:\\Windows\\System32"), Err(GitError::NotFound));
    }

    #[test]
    fn version_parsing() {
        assert_eq!(parse_version(b"git version 2.54.0.windows.1\n"), Some((2, 54)));
        assert_eq!(parse_version(b"git version 2.39.2\n"), Some((2, 39)));
        assert_eq!(parse_version(b"nonsense"), None);
        assert!((2, 39) < MIN_GIT && (2, 40) >= MIN_GIT && (3, 0) >= MIN_GIT);
    }

    #[test]
    fn disabled_runs_no_git() {
        // A Git path that would fail loudly if it were ever resolved: disabled must stop first.
        let c = Config { enabled: false, git_path: "C:\\nowhere-at-all\\git.exe".into(), ..Config::default() };
        let r = check_with(&c, Job::Check, &AtomicBool::new(false));
        assert_eq!(r.code, "disabled");
    }
}
