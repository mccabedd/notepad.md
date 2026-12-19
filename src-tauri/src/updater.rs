//! Update availability and installation from this repository's GitHub releases.
//!
//! One decision, made here and nowhere else: `cmd_check_update` asks GitHub for the latest release
//! (fresh every time, nothing cached) and says whether it is a newer stable version with a usable
//! Windows x64 download. `cmd_install_update` asks again, makes the same decision, refuses anything
//! that differs from what the user confirmed, then downloads, verifies and swaps the exe.
//!
//! Trust rules:
//! - Metadata comes only from `UPDATE_API` over HTTPS (redirects HTTPS only), with a bounded time.
//! - Versions are strict SemVer (one optional v/V). Drafts, prereleases and prerelease versions are
//!   never offered. Build metadata does not count for precedence.
//! - The download must be the one asset named `notepad.md-vX.Y.Z-win-x64.exe` for that version, at
//!   exactly `https://github.com/mccabedd/notepad.md/releases/download/<tag>/<name>`, with GitHub's
//!   SHA-256 and a positive size. The downloaded bytes must match both before anything is replaced.
//! - Test builds only (cargo feature `update-fixture`): `NOTEPADMD_UPDATE_URL=file:///.../release.json`
//!   reads a local release file instead, and its asset must sit in the same folder. Distribution
//!   builds never read that file; when the variable is set they make no request at all and report
//!   that checks are turned off (so a test run can't reach GitHub, and nothing synthetic is installed).

use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const UPDATE_API: &str = "https://api.github.com/repos/mccabedd/notepad.md/releases/latest";
const RELEASES_PAGE: &str = "https://github.com/mccabedd/notepad.md/releases";
/// Only release files from this repository are ever downloaded as an update.
const TRUSTED_ASSET_PREFIX: &str = "https://github.com/mccabedd/notepad.md/releases/download/";
const USER_AGENT: &str = "User-Agent: notepad.md-Updater";
/// The largest metadata reply read (GitHub's release body is limited to 125,000 characters).
const MAX_METADATA_BYTES: &str = "2097152";
const OVERRIDE_VAR: &str = "NOTEPADMD_UPDATE_URL";

/* ---------------- strict SemVer ---------------- */

#[derive(Debug, Clone, PartialEq, Eq)]
enum Ident {
    Num(u64),
    Alpha(String),
}

/// A SemVer 2.0.0 version. Build metadata is checked for syntax and then dropped (no precedence).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Version {
    major: u64,
    minor: u64,
    patch: u64,
    pre: Vec<Ident>,
}

/// A numeric identifier: digits only, no leading zero (except "0"), fits in u64.
fn numeric_ident(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) || (s.len() > 1 && s.starts_with('0')) {
        return None;
    }
    s.parse().ok()
}

fn ident_chars_ok(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Parses "1.2.3", "v1.2.3", "V1.2.3-rc.1+build.5". Anything else (spaces, missing or extra parts,
/// leading zeros, overflow, empty identifiers, two prefixes) is None.
pub fn parse_semver(s: &str) -> Option<Version> {
    let s = s.strip_prefix(['v', 'V']).unwrap_or(s);
    let (rest, build) = match s.split_once('+') {
        Some((r, b)) => (r, Some(b)),
        None => (s, None),
    };
    if let Some(b) = build {
        if !b.split('.').all(ident_chars_ok) {
            return None;
        }
    }
    let (core, pre) = match rest.split_once('-') {
        Some((c, p)) => (c, Some(p)),
        None => (rest, None),
    };
    let nums: Vec<&str> = core.split('.').collect();
    if nums.len() != 3 {
        return None;
    }
    let (major, minor, patch) = (numeric_ident(nums[0])?, numeric_ident(nums[1])?, numeric_ident(nums[2])?);
    let mut idents = Vec::new();
    if let Some(p) = pre {
        for id in p.split('.') {
            if !ident_chars_ok(id) {
                return None;
            }
            if id.bytes().all(|b| b.is_ascii_digit()) {
                idents.push(Ident::Num(numeric_ident(id)?));
            } else {
                idents.push(Ident::Alpha(id.to_string()));
            }
        }
    }
    Some(Version { major, minor, patch, pre: idents })
}

impl Version {
    pub fn is_stable(&self) -> bool {
        self.pre.is_empty()
    }
    /// "X.Y.Z" (no prefix, no prerelease, no build metadata).
    pub fn core(&self) -> String {
        format!("{}.{}.{}", self.major, self.minor, self.patch)
    }
}

impl Ord for Ident {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        use std::cmp::Ordering::*;
        match (self, other) {
            (Ident::Num(a), Ident::Num(b)) => a.cmp(b),
            (Ident::Num(_), Ident::Alpha(_)) => Less,
            (Ident::Alpha(_), Ident::Num(_)) => Greater,
            (Ident::Alpha(a), Ident::Alpha(b)) => a.as_bytes().cmp(b.as_bytes()),
        }
    }
}
impl PartialOrd for Ident {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

/// SemVer precedence (build metadata already dropped).
impl Ord for Version {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        use std::cmp::Ordering::*;
        let core = (self.major, self.minor, self.patch).cmp(&(other.major, other.minor, other.patch));
        if core != Equal {
            return core;
        }
        match (self.pre.is_empty(), other.pre.is_empty()) {
            (true, true) => Equal,
            (true, false) => Greater, // 1.0.0 > 1.0.0-rc.1
            (false, true) => Less,
            (false, false) => self.pre.cmp(&other.pre), // element-wise, then the longer list wins
        }
    }
}
impl PartialOrd for Version {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

/* ---------------- the decision ---------------- */

/// What the page is told about the latest release.
#[derive(serde::Serialize, Debug, Clone, PartialEq)]
pub struct UpdateInfo {
    current: String,
    /// The release's version without the v (build metadata kept for display).
    latest: String,
    /// A newer stable version exists.
    newer: bool,
    /// ...and it has a usable, verifiable Windows x64 download (only then is installing offered).
    installable: bool,
    /// Why a newer release can't be installed automatically (`newer && !installable`).
    problem: Option<String>,
    page_url: String,
    notes: String,
    asset_name: Option<String>,
    asset_size: Option<u64>,
    /// "sha256:<64 lowercase hex>".
    digest: Option<String>,
}

/// The decision plus the download address (kept on this side; the page never supplies one).
#[derive(Debug, Clone, PartialEq)]
struct Decision {
    info: UpdateInfo,
    asset_url: Option<String>,
}

/// GitHub's SHA-256 for the uploaded file ("sha256:<64 hex>"), lowercased, or None.
fn sha256_of_digest(digest: Option<&str>) -> Option<String> {
    let hex = digest?.strip_prefix("sha256:")?;
    (hex.len() == 64 && hex.bytes().all(|c| c.is_ascii_hexdigit())).then(|| hex.to_ascii_lowercase())
}

/// The shape of a trusted download address: this repository's /releases/download/<tag>/<file>,
/// with nothing that could make it mean somewhere else (no "..", %-escapes, backslashes, query,
/// fragment, credentials or extra path segments).
fn asset_url_trusted(url: &str) -> bool {
    let Some(rest) = url.strip_prefix(TRUSTED_ASSET_PREFIX) else { return false };
    let parts: Vec<&str> = rest.split('/').collect();
    parts.len() == 2
        && parts.iter().all(|p| !p.is_empty() && *p != "." && *p != "..")
        && !rest.contains("..")
        && !rest.chars().any(|c| matches!(c, '%' | '\\' | '?' | '#' | '@' | ':') || c.is_whitespace() || c.is_control())
}

/// Text from GitHub put into a message: printable, short.
fn shown(s: &str) -> String {
    let t: String = s.chars().filter(|c| !c.is_control()).take(64).collect();
    if s.chars().count() > 64 {
        format!("{}…", t)
    } else {
        t
    }
}

/// Where a release's download may come from.
#[derive(Debug, Clone)]
enum Source {
    /// GitHub: the exact repository/tag/file address.
    GitHub,
    /// Test builds: a file:/// address inside this folder (forward slashes, no trailing slash).
    #[allow(dead_code)]
    Fixture(String),
}

/// Makes the decision from GitHub's reply. Err = no decision possible (malformed or inconsistent
/// reply); Ok with `newer && !installable` = a newer release that can't be installed automatically.
fn decide(body: &[u8], current: &str, source: &Source) -> Result<Decision, String> {
    let current_v = parse_semver(current).ok_or("This build's own version is not valid.")?;
    let v: serde_json::Value = serde_json::from_slice(body).map_err(|_| "GitHub sent an unexpected reply.".to_string())?;
    let obj = v.as_object().ok_or("GitHub sent an unexpected reply.")?;
    let tag = obj.get("tag_name").and_then(|t| t.as_str()).unwrap_or("");
    if tag.is_empty() {
        return Err("GitHub's reply names no release.".into());
    }
    // /releases/latest never returns these; if it does, the reply can't be trusted to mean "stable".
    if obj.get("draft").and_then(|d| d.as_bool()) == Some(true) || obj.get("prerelease").and_then(|d| d.as_bool()) == Some(true) {
        return Err(format!("GitHub's latest release ({}) is marked as a draft or prerelease, so no stable version could be determined.", shown(tag)));
    }
    let latest_v = parse_semver(tag).ok_or_else(|| format!("GitHub's latest release has an invalid version ({}), so it was ignored.", shown(tag)))?;
    if !latest_v.is_stable() {
        return Err(format!("GitHub's latest release ({}) is a prerelease version, so it was ignored.", shown(tag)));
    }
    let latest = tag.strip_prefix(['v', 'V']).unwrap_or(tag).to_string();
    let newer = latest_v > current_v;
    let mut info = UpdateInfo {
        current: current.to_string(),
        latest,
        newer,
        installable: false,
        problem: None,
        page_url: format!("{}/tag/{}", RELEASES_PAGE, tag),
        notes: obj.get("body").and_then(|b| b.as_str()).unwrap_or("").chars().take(20000).collect(), // shown whole, as text
        asset_name: None,
        asset_size: None,
        digest: None,
    };
    if !newer {
        return Ok(Decision { info, asset_url: None });
    }
    let expected = format!("notepad.md-v{}-win-x64.exe", latest_v.core());
    let assets = obj.get("assets").and_then(|a| a.as_array()).cloned().unwrap_or_default();
    let named: Vec<&serde_json::Value> = assets
        .iter()
        .filter(|a| a.get("name").and_then(|n| n.as_str()).map(|n| n.eq_ignore_ascii_case(&expected)).unwrap_or(false))
        .collect();
    let problem = |info: &mut UpdateInfo, msg: String| {
        info.problem = Some(msg);
    };
    if named.is_empty() {
        problem(&mut info, format!("the release has no Windows x64 download named {}", expected));
        return Ok(Decision { info, asset_url: None });
    }
    if named.len() > 1 {
        problem(&mut info, format!("the release has more than one download named {}", expected));
        return Ok(Decision { info, asset_url: None });
    }
    let a = named[0];
    let name = a.get("name").and_then(|n| n.as_str()).unwrap_or("");
    let url = a.get("browser_download_url").and_then(|u| u.as_str()).unwrap_or("");
    let size = a.get("size").and_then(|s| s.as_u64()).filter(|s| *s > 0);
    let digest = sha256_of_digest(a.get("digest").and_then(|d| d.as_str()));
    let state_ok = a.get("state").and_then(|s| s.as_str()).map(|s| s == "uploaded").unwrap_or(true);
    info.asset_name = Some(name.to_string());
    info.asset_size = size;
    info.digest = digest.as_ref().map(|h| format!("sha256:{}", h));
    let url_ok = match source {
        Source::GitHub => url == format!("{}{}/{}", TRUSTED_ASSET_PREFIX, tag, expected) && asset_url_trusted(url),
        Source::Fixture(dir) => url
            .strip_prefix("file:///")
            .and_then(|p| p.strip_prefix(dir.as_str()))
            .and_then(|p| p.strip_prefix('/'))
            .map(|f| !f.is_empty() && !f.contains(['/', '\\', '%', '?', '#', ':']) && f != "." && f != "..")
            .unwrap_or(false),
    };
    if name != expected {
        problem(&mut info, format!("the download is named {} instead of {}", shown(name), expected));
    } else if !state_ok {
        problem(&mut info, "the download has not finished uploading".into());
    } else if !url_ok {
        problem(&mut info, "the download's address is not this release on the notepad.md GitHub page".into());
    } else if digest.is_none() {
        problem(&mut info, "the release does not publish a valid SHA-256 checksum for the download".into());
    } else if size.is_none() {
        problem(&mut info, "the release does not state the download's size".into());
    } else {
        info.installable = true;
        return Ok(Decision { info, asset_url: Some(url.to_string()) });
    }
    Ok(Decision { info, asset_url: None })
}

/* ---------------- transport ---------------- */

/// curl arguments for the metadata request: HTTPS only (redirects too), revalidate caches, bounded.
fn metadata_curl_args() -> Vec<&'static str> {
    vec![
        "-sS",
        "-L",
        "--fail",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--max-redirs",
        "3",
        "--connect-timeout",
        "10",
        "--max-time",
        "20",
        "--max-filesize",
        MAX_METADATA_BYTES,
        "-H",
        USER_AGENT,
        "-H",
        "Accept: application/vnd.github+json",
        "-H",
        "Cache-Control: no-cache",
        "-H",
        "Pragma: no-cache",
        UPDATE_API,
    ]
}

/// A curl failure in words. `code` is curl's exit code, `stderr` its message.
fn describe_curl_failure(code: Option<i32>, stderr: &str) -> String {
    let status = stderr
        .split("returned error:")
        .nth(1)
        .and_then(|s| s.trim().split(|c: char| !c.is_ascii_digit()).next())
        .and_then(|s| s.parse::<u16>().ok());
    match (code, status) {
        (Some(22), Some(404)) => "No release has been published on GitHub yet.".into(),
        (Some(22), Some(403)) | (Some(22), Some(429)) => "GitHub refused the request (rate limit or access). Try again later.".into(),
        (Some(22), Some(s)) if s >= 500 => format!("GitHub is not responding properly (HTTP {}). Try again later.", s),
        (Some(22), Some(s)) => format!("GitHub answered with HTTP {}.", s),
        (Some(1), _) => "GitHub redirected to an address that is not HTTPS, so the check was stopped.".into(),
        (Some(5), _) | (Some(6), _) => "Could not reach GitHub (no internet connection, or the name could not be looked up).".into(),
        (Some(7), _) => "Could not connect to GitHub.".into(),
        (Some(28), _) => "The update check timed out.".into(),
        (Some(35), _) | (Some(51), _) | (Some(58), _) | (Some(60), _) | (Some(77), _) | (Some(83), _) => "The secure connection to GitHub failed.".into(),
        (Some(47), _) => "GitHub redirected too many times, so the check was stopped.".into(),
        (Some(63), _) => "GitHub's reply was too large, so it was ignored.".into(),
        (c, _) => format!("The update check failed (curl exit {}).", c.map(|c| c.to_string()).unwrap_or_else(|| "?".into())),
    }
}

/// The release file a test build reads instead of GitHub, if one is set (test builds only).
#[cfg(feature = "update-fixture")]
fn fixture_file() -> Option<PathBuf> {
    let u = std::env::var(OVERRIDE_VAR).ok()?;
    let p = u.strip_prefix("file:///")?;
    if p.contains(['%', '?', '#']) {
        return None;
    }
    Some(PathBuf::from(p.replace('/', "\\")))
}

/// Test builds log each request next to the fixture, so tests can count them.
#[cfg(feature = "update-fixture")]
fn fixture_log(file: &Path, what: &str) {
    use std::io::Write;
    let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    let log = PathBuf::from(format!("{}.requests.log", file.display()));
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(log) {
        let _ = writeln!(f, "{} {}", ms, what);
    }
}

/// A fault a test build can inject into the install (NOTEPADMD_UPDATE_FAULT=stage|swap|spawn).
#[cfg(feature = "update-fixture")]
fn fault(step: &str) -> bool {
    std::env::var("NOTEPADMD_UPDATE_FAULT").map(|f| f == step).unwrap_or(false)
}
#[cfg(not(feature = "update-fixture"))]
fn fault(_step: &str) -> bool {
    false
}

/// Whether this exe is a test build that reads release fixtures.
pub fn fixture_build() -> bool {
    cfg!(feature = "update-fixture")
}

/// Reads the latest release's metadata (blocking: call off the UI thread). Returns the reply and
/// where its download may come from.
fn fetch_metadata() -> Result<(Vec<u8>, Source), String> {
    #[cfg(feature = "update-fixture")]
    if let Some(file) = fixture_file() {
        fixture_log(&file, "metadata");
        // A slow reply, so tests can close the app or start a second check while one is pending.
        if let Some(ms) = std::env::var("NOTEPADMD_UPDATE_DELAY_MS").ok().and_then(|v| v.parse::<u64>().ok()) {
            std::thread::sleep(std::time::Duration::from_millis(ms.min(60_000)));
        }
        let dir = file.parent().map(|d| d.to_string_lossy().replace('\\', "/")).unwrap_or_default();
        let body = std::fs::read(&file).map_err(|_| "Could not reach GitHub (test release file missing).".to_string())?;
        return Ok((body, Source::Fixture(dir.trim_end_matches('/').to_string())));
    }
    if std::env::var_os(OVERRIDE_VAR).is_some() {
        // A distribution build never reads a local release file: no request, no synthetic data.
        return Err(format!("Update checks are turned off: {} is set, and only test builds use it.", OVERRIDE_VAR));
    }
    let out = Command::new(crate::system::system_tool("curl.exe"))
        .args(metadata_curl_args())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("Could not run curl.exe: {}", e))?;
    if !out.status.success() {
        return Err(describe_curl_failure(out.status.code(), &String::from_utf8_lossy(&out.stderr)));
    }
    Ok((out.stdout, Source::GitHub))
}

async fn fresh_decision() -> Result<Decision, String> {
    let (body, source) = tauri::async_runtime::spawn_blocking(fetch_metadata).await.map_err(|e| e.to_string())??;
    decide(&body, env!("CARGO_PKG_VERSION"), &source)
}

#[tauri::command]
pub async fn cmd_check_update() -> Result<UpdateInfo, String> {
    Ok(fresh_decision().await?.info)
}

/* ---------------- install ---------------- */

/// What the user agreed to install: the release and the exact file.
#[derive(serde::Deserialize, Debug, Clone)]
pub struct ConfirmedRelease {
    version: String,
    asset_name: String,
    asset_size: u64,
    digest: String,
}

/// Only one install at a time.
static INSTALLING: AtomicBool = AtomicBool::new(false);

/// SHA-256 via Windows' built-in certutil (avoids adding a hashing library).
fn sha256_file(path: &Path) -> Result<String, String> {
    let out = Command::new(crate::system::system_tool("certutil.exe"))
        .arg("-hashfile")
        .arg(path)
        .arg("SHA256")
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&out.stdout);
    text.lines()
        .map(|l| l.trim().replace(' ', ""))
        .find(|l| l.len() == 64 && l.chars().all(|c| c.is_ascii_hexdigit()))
        .map(|l| l.to_ascii_lowercase())
        .ok_or_else(|| "Could not check the download's checksum.".to_string())
}

fn remove_quietly(p: &Path) {
    let _ = std::fs::remove_file(p);
}

/// The confirmed release must be exactly the one GitHub describes now.
fn matches_confirmed(info: &UpdateInfo, c: &ConfirmedRelease) -> bool {
    info.latest == c.version
        && info.asset_name.as_deref() == Some(c.asset_name.as_str())
        && info.asset_size == Some(c.asset_size)
        && info.digest.as_deref().map(|d| d.eq_ignore_ascii_case(&c.digest)).unwrap_or(false)
}

/// Downloads to `staged` (blocking).
fn download(url: &str, staged: &Path) -> Result<(), String> {
    remove_quietly(staged);
    #[cfg(feature = "update-fixture")]
    if let Some(file) = fixture_file() {
        fixture_log(&file, "asset");
        let src = PathBuf::from(url.strip_prefix("file:///").unwrap_or("").replace('/', "\\"));
        return std::fs::copy(&src, staged).map(|_| ()).map_err(|e| format!("Download failed ({}).", e));
    }
    let staged_s = staged.to_string_lossy().to_string();
    let out = Command::new(crate::system::system_tool("curl.exe"))
        .args(["-sSL", "--fail", "--proto", "=https", "--proto-redir", "=https", "--max-redirs", "5", "--connect-timeout", "15", "--max-time", "600", "-H", USER_AGENT, "-o", &staged_s, url])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("Could not run curl.exe: {}", e))?;
    if !out.status.success() {
        remove_quietly(staged);
        let msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if msg.is_empty() { format!("Download failed (curl exit {:?}).", out.status.code()) } else { format!("Download failed: {}", msg) });
    }
    Ok(())
}

/// Checks the staged file against the release: a Windows program of exactly the stated size and SHA-256.
fn verify(staged: &Path, size: u64, hash: &str) -> Result<(), String> {
    let bytes = std::fs::read(staged).map_err(|e| e.to_string())?;
    if bytes.len() < 500_000 || !bytes.starts_with(b"MZ") {
        return Err("The download is not a valid Windows program.".into());
    }
    if bytes.len() as u64 != size {
        return Err("The download is incomplete (size does not match the release).".into());
    }
    if !sha256_file(staged)?.eq_ignore_ascii_case(hash) {
        return Err("The download failed its checksum test, so it was not installed.".into());
    }
    Ok(())
}

/// Why this user can't create a file in `dir`, if so. Tried for real: the folder's read-only
/// attribute says nothing about permissions (Program Files, for example).
fn write_refused(dir: &Path) -> Option<String> {
    let probe = dir.join(format!("notepad.md.{}.write-test", std::process::id()));
    match std::fs::OpenOptions::new().write(true).create_new(true).open(&probe) {
        Ok(f) => {
            drop(f);
            remove_quietly(&probe);
            None
        }
        Err(e) => Some(e.to_string()),
    }
}

/// Puts the previous exe back after a failed swap; says truthfully whether that worked.
fn roll_back(exe: &Path, old: &Path, what: &str) -> String {
    if exe.exists() {
        remove_quietly(exe);
    }
    match std::fs::rename(old, exe) {
        Ok(()) => format!("{} Your current version was kept.", what),
        Err(e) => format!("{} The previous version could not be put back ({}); it is at {}. Rename it to {} to use it again.", what, e, old.display(), exe.display()),
    }
}

/// Download (staged next to the exe), verify, swap, start the new exe. Blocking.
fn stage_and_swap(url: &str, size: u64, hash: &str) -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = exe.parent().map(Path::to_path_buf).ok_or("The program's folder is unknown.")?;
    let staged = exe.with_extension("exe.download");
    let old = exe.with_extension("old");
    let staged_result = if fault("stage") { Err("Access is denied. (simulated)".to_string()) } else { download(url, &staged) };
    if let Err(e) = staged_result {
        remove_quietly(&staged);
        let refused = if fault("stage") { Some(e.clone()) } else { write_refused(&dir) };
        if let Some(why) = refused {
            return Err(format!("Could not write to {} ({}). Move notepad.md to a folder you can change, or download the update from the releases page.", dir.display(), why));
        }
        return Err(e);
    }
    if let Err(e) = verify(&staged, size, hash) {
        remove_quietly(&staged);
        return Err(e);
    }
    // Swap: running exe -> .old, verified download -> exe. Undo on any failure.
    remove_quietly(&old);
    if let Err(e) = std::fs::rename(&exe, &old) {
        remove_quietly(&staged);
        return Err(format!("Could not replace {} ({}). Nothing was changed.", exe.display(), e));
    }
    let swapped = if fault("swap") { Err(std::io::Error::other("simulated")) } else { std::fs::rename(&staged, &exe) };
    if let Err(e) = swapped {
        remove_quietly(&staged);
        return Err(roll_back(&exe, &old, &format!("Could not install the update ({}).", e)));
    }
    let started = if fault("spawn") { Err(std::io::Error::other("simulated")) } else { Command::new(&exe).arg("--after-update").spawn().map(|_| ()) };
    if let Err(e) = started {
        return Err(roll_back(&exe, &old, &format!("The new version could not start ({}).", e)));
    }
    Ok(exe)
}

/// Installs the release the user confirmed. The page saves the session first, so the new version
/// reopens every tab. Nothing the page sends is used as an address: the release is looked up again
/// here and must match the confirmed version, file name, size and SHA-256 exactly.
#[tauri::command]
pub async fn cmd_install_update(app: tauri::AppHandle, confirmed: Option<ConfirmedRelease>) -> Result<(), String> {
    let confirmed = confirmed.ok_or("Confirm the update first.")?;
    if INSTALLING.swap(true, Ordering::SeqCst) {
        return Err("An update is already being installed.".into());
    }
    let result = async {
        let d = fresh_decision().await?;
        if !d.info.newer {
            return Err("There is no newer version to install.".to_string());
        }
        if !matches_confirmed(&d.info, &confirmed) {
            return Err("The release changed while you were deciding. Check for updates again.".to_string());
        }
        let url = d.asset_url.ok_or_else(|| format!("This release can't be installed automatically: {}.", d.info.problem.clone().unwrap_or_default()))?;
        let size = d.info.asset_size.ok_or("This release does not state the download's size, so it was not installed.")?;
        let hash = sha256_of_digest(d.info.digest.as_deref()).ok_or("This release has no checksum to verify the download against, so it was not installed.")?;
        tauri::async_runtime::spawn_blocking(move || stage_and_swap(&url, size, &hash)).await.map_err(|e| e.to_string())?
    }
    .await;
    match result {
        Ok(_) => {
            // Give the reply a moment to reach the page, then quit; the new version takes over.
            std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(300));
                app.exit(0);
            });
            Ok(())
        }
        Err(e) => {
            INSTALLING.store(false, Ordering::SeqCst);
            Err(e)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> Version {
        parse_semver(s).unwrap_or_else(|| panic!("{} should parse", s))
    }

    #[test]
    fn semver_parsing_is_strict() {
        for ok in ["1.2.3", "v1.2.3", "V1.2.3", "0.0.0", "10.20.30", "1.2.3-rc.1", "1.2.3+build.5", "1.2.3-alpha.0+x-y", "18446744073709551615.0.0"] {
            assert!(parse_semver(ok).is_some(), "{}", ok);
        }
        for bad in [
            "", "v", "1", "1.2", "1.2.3.4", "vv1.2.3", "v 1.2.3", " 1.2.3", "1.2.3 ", "01.2.3", "1.02.3", "1.2.03", "1.2.3-", "1.2.3+", "1.2.3-rc..1", "1.2.3-01",
            "1.2.3+a..b", "1.2.x", "-1.2.3", "1.2.3-rc_1", "18446744073709551616.0.0", "1.2.3-é", "１.2.3",
        ] {
            assert!(parse_semver(bad).is_none(), "{}", bad);
        }
        assert!(v("1.2.3").is_stable());
        assert!(!v("1.2.3-rc.1").is_stable());
        assert!(v("1.2.3+build").is_stable());
        assert_eq!(v("v2.1.8+exp.sha.5114f85").core(), "2.1.8");
    }

    #[test]
    fn a_folder_that_takes_files_is_writable_and_keeps_nothing() {
        let dir = std::env::temp_dir().join(format!("nmd-write-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(write_refused(&dir), None);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        std::fs::remove_dir(&dir).unwrap();
        assert!(write_refused(&dir).is_some());
    }

    #[test]
    fn semver_precedence() {
        assert!(v("2.1.10") > v("2.1.9"));
        assert!(v("2.10.0") > v("2.9.99"));
        assert!(v("10.0.0") > v("9.99.99"));
        assert_eq!(v("v2.1.7").cmp(&v("2.1.7")), std::cmp::Ordering::Equal);
        assert_eq!(v("2.1.7+a").cmp(&v("2.1.7+b")), std::cmp::Ordering::Equal, "build metadata has no precedence");
        // The SemVer spec's own example chain.
        let chain = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"];
        for w in chain.windows(2) {
            assert!(v(w[0]) < v(w[1]), "{} < {}", w[0], w[1]);
        }
        assert!(v("2.1.6") < v("2.1.7"));
        assert!(v("2.1.7-rc.1") < v("2.1.7"));
    }

    fn release(tag: &str, assets: serde_json::Value) -> Vec<u8> {
        serde_json::json!({ "tag_name": tag, "draft": false, "prerelease": false, "body": "<b>notes</b>", "assets": assets }).to_string().into_bytes()
    }
    fn asset(name: &str, url: &str) -> serde_json::Value {
        serde_json::json!({ "name": name, "browser_download_url": url, "size": 5_264_384u64, "digest": format!("sha256:{}", "AB".repeat(32)), "state": "uploaded" })
    }
    fn good(tag: &str, core: &str) -> serde_json::Value {
        let name = format!("notepad.md-v{}-win-x64.exe", core);
        asset(&name, &format!("{}{}/{}", TRUSTED_ASSET_PREFIX, tag, name))
    }

    #[test]
    fn newer_stable_release_with_the_expected_asset_is_installable() {
        let d = decide(&release("v2.1.8", serde_json::json!([good("v2.1.8", "2.1.8")])), "2.1.7", &Source::GitHub).unwrap();
        assert!(d.info.newer && d.info.installable, "{:?}", d.info.problem);
        assert_eq!(d.info.latest, "2.1.8");
        assert_eq!(d.info.digest.as_deref(), Some(format!("sha256:{}", "ab".repeat(32)).as_str()));
        assert_eq!(d.info.notes, "<b>notes</b>", "notes are passed as text, the page shows them as text");
        assert_eq!(d.info.page_url, "https://github.com/mccabedd/notepad.md/releases/tag/v2.1.8");
        // Other files beside it don't matter.
        let d = decide(&release("v2.1.8", serde_json::json!([asset("notes.txt", "x"), good("v2.1.8", "2.1.8"), asset("notepad.md-v2.1.8-win-arm64.exe", "y")])), "2.1.7", &Source::GitHub).unwrap();
        assert!(d.info.installable);
        // Multi-digit components.
        let d = decide(&release("v2.1.10", serde_json::json!([good("v2.1.10", "2.1.10")])), "2.1.9", &Source::GitHub).unwrap();
        assert!(d.info.newer && d.info.installable);
    }

    #[test]
    fn equal_older_and_build_metadata_are_not_newer() {
        for (tag, cur) in [("v2.1.7", "2.1.7"), ("2.1.7", "2.1.7"), ("V2.1.6", "2.1.7"), ("v2.1.7+build.9", "2.1.7"), ("v2.1.9", "2.1.10")] {
            let d = decide(&release(tag, serde_json::json!([])), cur, &Source::GitHub).unwrap();
            assert!(!d.info.newer && !d.info.installable, "{} vs {}", tag, cur);
        }
    }

    #[test]
    fn drafts_prereleases_and_invalid_versions_are_refused() {
        let mut j: serde_json::Value = serde_json::from_slice(&release("v2.1.8", serde_json::json!([good("v2.1.8", "2.1.8")]))).unwrap();
        j["prerelease"] = true.into();
        assert!(decide(j.to_string().as_bytes(), "2.1.7", &Source::GitHub).is_err());
        j["prerelease"] = false.into();
        j["draft"] = true.into();
        assert!(decide(j.to_string().as_bytes(), "2.1.7", &Source::GitHub).is_err());
        for tag in ["v2.1.8-rc.1", "v2.1.8-beta", "2.1.8-0", "v2.1", "v02.1.8", "v2.1.8.1", "latest", "v99999999999999999999.0.0", ""] {
            assert!(decide(&release(tag, serde_json::json!([good(tag, "2.1.8")])), "2.1.7", &Source::GitHub).is_err(), "{}", tag);
        }
        for body in [&b"not json"[..], b"[]", b"{}", b"{\"message\":\"API rate limit exceeded\"}", b"null"] {
            assert!(decide(body, "2.1.7", &Source::GitHub).is_err());
        }
    }

    #[test]
    fn unusable_assets_give_a_reason_and_no_install() {
        let p = |tag: &str, assets: serde_json::Value| decide(&release(tag, assets), "2.1.7", &Source::GitHub).unwrap();
        let prefix = TRUSTED_ASSET_PREFIX;
        let cases: Vec<serde_json::Value> = vec![
            serde_json::json!([]),
            serde_json::json!([asset("notepad.md-v2.1.7-win-x64.exe", &format!("{}v2.1.8/notepad.md-v2.1.7-win-x64.exe", prefix))]), // wrong version
            serde_json::json!([asset("notepad.md-v2.1.8-win-arm64.exe", &format!("{}v2.1.8/notepad.md-v2.1.8-win-arm64.exe", prefix))]), // wrong platform
            serde_json::json!([asset("notepad.md.exe", &format!("{}v2.1.8/notepad.md.exe", prefix))]), // unversioned
            serde_json::json!([good("v2.1.8", "2.1.8"), asset("NOTEPAD.MD-v2.1.8-win-x64.exe", "x")]), // ambiguous
            serde_json::json!([asset("Notepad.md-v2.1.8-win-x64.exe", &format!("{}v2.1.8/Notepad.md-v2.1.8-win-x64.exe", prefix))]), // case differs
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", "https://evil.example/notepad.md-v2.1.8-win-x64.exe")]),
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", &format!("{}v2.1.7/notepad.md-v2.1.8-win-x64.exe", prefix))]), // other tag
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", &format!("{}v2.1.8/other.exe", prefix))]), // other file
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", "http://github.com/mccabedd/notepad.md/releases/download/v2.1.8/notepad.md-v2.1.8-win-x64.exe")]),
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", "https://github.com/someone/notepad.md/releases/download/v2.1.8/notepad.md-v2.1.8-win-x64.exe")]),
            serde_json::json!([asset("notepad.md-v2.1.8-win-x64.exe", "file:///C:/x/notepad.md-v2.1.8-win-x64.exe")]),
        ];
        for c in cases {
            let d = p("v2.1.8", c.clone());
            assert!(d.info.newer && !d.info.installable && d.info.problem.is_some() && d.asset_url.is_none(), "{}", c);
        }
        let mut bad_digest = good("v2.1.8", "2.1.8");
        for dg in [serde_json::Value::Null, "".into(), "sha256:abc".into(), format!("md5:{}", "a".repeat(64)).into(), format!("sha256:{}", "g".repeat(64)).into()] {
            bad_digest["digest"] = dg.clone();
            let d = p("v2.1.8", serde_json::json!([bad_digest.clone()]));
            assert!(!d.info.installable && d.info.problem.as_deref().unwrap().contains("SHA-256"), "{}", dg);
        }
        let mut bad_size = good("v2.1.8", "2.1.8");
        for s in [serde_json::Value::Null, 0.into(), (-1).into(), "5".into()] {
            bad_size["size"] = s.clone();
            let d = p("v2.1.8", serde_json::json!([bad_size.clone()]));
            assert!(!d.info.installable && d.info.problem.as_deref().unwrap().contains("size"), "{}", s);
        }
        let mut uploading = good("v2.1.8", "2.1.8");
        uploading["state"] = "starter".into();
        assert!(!p("v2.1.8", serde_json::json!([uploading])).info.installable);
    }

    #[test]
    fn fixture_assets_must_stay_in_the_fixture_folder() {
        let src = Source::Fixture("C:/t/rel".into());
        let a = |url: &str| asset("notepad.md-v2.1.8-win-x64.exe", url);
        let ok = decide(&release("v2.1.8", serde_json::json!([a("file:///C:/t/rel/new.exe")])), "2.1.7", &src).unwrap();
        assert!(ok.info.installable);
        for bad in ["file:///C:/t/other/new.exe", "file:///C:/t/rel/../x.exe", "file:///C:/t/rel/sub/x.exe", "file:///C:/t/rel/", "file:///C:/t/relx/new.exe", "https://github.com/mccabedd/notepad.md/releases/download/v2.1.8/notepad.md-v2.1.8-win-x64.exe"] {
            let d = decide(&release("v2.1.8", serde_json::json!([a(bad)])), "2.1.7", &src).unwrap();
            assert!(!d.info.installable, "{}", bad);
        }
        // ...and a GitHub decision never accepts a local file.
        let d = decide(&release("v2.1.8", serde_json::json!([a("file:///C:/t/rel/new.exe")])), "2.1.7", &Source::GitHub).unwrap();
        assert!(!d.info.installable);
    }

    #[test]
    fn install_is_bound_to_the_confirmed_file() {
        let d = decide(&release("v2.1.8", serde_json::json!([good("v2.1.8", "2.1.8")])), "2.1.7", &Source::GitHub).unwrap();
        let c = ConfirmedRelease { version: "2.1.8".into(), asset_name: "notepad.md-v2.1.8-win-x64.exe".into(), asset_size: 5_264_384, digest: format!("sha256:{}", "ab".repeat(32)) };
        assert!(matches_confirmed(&d.info, &c));
        assert!(!matches_confirmed(&d.info, &ConfirmedRelease { version: "2.1.9".into(), ..c.clone() }));
        assert!(!matches_confirmed(&d.info, &ConfirmedRelease { asset_size: 5_264_385, ..c.clone() }));
        assert!(!matches_confirmed(&d.info, &ConfirmedRelease { digest: format!("sha256:{}", "cd".repeat(32)), ..c.clone() }), "same version, other bytes");
        assert!(!matches_confirmed(&d.info, &ConfirmedRelease { asset_name: "x.exe".into(), ..c.clone() }));
    }

    #[test]
    fn metadata_request_is_https_only_bounded_and_uncached() {
        let a = metadata_curl_args();
        let has = |pair: [&str; 2]| a.windows(2).any(|w| w == pair);
        assert!(has(["--proto", "=https"]) && has(["--proto-redir", "=https"]));
        assert!(has(["--max-time", "20"]) && has(["--connect-timeout", "10"]) && has(["--max-redirs", "3"]));
        assert!(has(["-H", "Cache-Control: no-cache"]) && has(["-H", "Pragma: no-cache"]));
        assert!(a.contains(&"--fail"));
        assert_eq!(*a.last().unwrap(), UPDATE_API);
        assert!(UPDATE_API.starts_with("https://api.github.com/repos/mccabedd/notepad.md/"));
        assert!(!a.iter().any(|x| x.contains("file:") || x.contains("http:") || x.contains(",file")));
    }

    #[test]
    fn transport_failures_are_described_truthfully() {
        let e = |code: i32, err: &str| describe_curl_failure(Some(code), err);
        assert!(e(22, "curl: (22) The requested URL returned error: 404").contains("No release"));
        assert!(e(22, "curl: (22) The requested URL returned error: 403").contains("rate limit"));
        assert!(e(22, "curl: (22) The requested URL returned error: 429").contains("rate limit"));
        assert!(e(22, "curl: (22) The requested URL returned error: 503").contains("HTTP 503"));
        assert!(e(6, "curl: (6) Could not resolve host").contains("Could not reach"));
        assert!(e(28, "curl: (28) Operation timed out").contains("timed out"));
        assert!(e(1, "curl: (1) Protocol \"http\" disabled").contains("not HTTPS"));
        assert!(e(35, "").contains("secure connection"));
        for code in [1, 6, 7, 22, 28, 35, 47, 63, 99] {
            assert!(!e(code, "x").to_lowercase().contains("latest version"), "a failure never claims the app is current");
        }
    }

    #[test]
    fn only_this_repositorys_release_addresses_are_trusted() {
        assert!(asset_url_trusted("https://github.com/mccabedd/notepad.md/releases/download/v1.3.0/notepad.md-v1.3.0-win-x64.exe"));
        assert!(!asset_url_trusted("https://github.com/someone-else/notepad-md/releases/download/v1/x.exe"));
        assert!(!asset_url_trusted("https://evil.example/NotepadMD.exe"));
        assert!(!asset_url_trusted("http://github.com/mccabedd/notepad.md/releases/download/v1/x.exe"));
        assert!(!asset_url_trusted("https://github.com/mccabedd/notepad.md.evil.example/releases/download/v1/x.exe"));
        assert!(!asset_url_trusted("https://github.com/mccabedd/notepad-md/releases/download/v1.2.0/NotePad-MD-v1.2.0-win-x64.exe"));
        for bad in ["v1/x%2e%2e/y.exe", "v1/..%2fx.exe", "v1\\x.exe", "v1/x.exe?y=1", "v1/x.exe#y", "v1/sub/x.exe", "v1/", "/x.exe", "v1/x .exe", "v1/x.exe@evil.example", "../../x/x.exe"] {
            assert!(!asset_url_trusted(&format!("{}{}", TRUSTED_ASSET_PREFIX, bad)), "{}", bad);
        }
        assert!(!asset_url_trusted("file:///C:/x.exe"));
        assert_eq!(sha256_of_digest(Some(&format!("sha256:{}", "A".repeat(64)))), Some("a".repeat(64)));
        assert_eq!(sha256_of_digest(Some(&"a".repeat(64))), None, "no sha256: prefix");
        assert_eq!(sha256_of_digest(Some(&format!("sha256:{}", "a".repeat(63)))), None);
    }

    #[test]
    fn this_build_has_a_valid_stable_version() {
        assert!(parse_semver(env!("CARGO_PKG_VERSION")).unwrap().is_stable());
    }

    #[cfg(not(feature = "update-fixture"))]
    #[test]
    fn distribution_builds_ignore_the_release_file_override() {
        assert!(!fixture_build());
        std::env::set_var(OVERRIDE_VAR, "file:///C:/anything/release.json");
        let r = fetch_metadata();
        std::env::remove_var(OVERRIDE_VAR);
        let e = r.expect_err("no request, no fixture");
        assert!(e.contains("turned off"), "{}", e);
    }
}
