//! Fixture tests: disposable repositories in the temp folder, a local bare "remote" over file://,
//! a fake identity. Nothing here touches a real GitHub repository.

use super::*;
use std::process::Command;
use std::sync::atomic::{AtomicU32, Ordering};

static N: AtomicU32 = AtomicU32::new(0);

pub(crate) struct Fx {
    pub root: PathBuf,
    pub work: PathBuf,
    pub remote_url: String,
    pub branch: String,
    pub folder_name: String,
}

pub(crate) fn git_exe() -> Option<PathBuf> {
    super::super::resolve_git("").ok()
}

/// Plain Git for building fixtures (not the supervised runner under test).
pub(crate) fn sh(cwd: &Path, args: &[&str]) -> String {
    let out = sh_raw(cwd, args);
    assert!(out.status.success(), "git {args:?} in {cwd:?}: {:?} {}", out.status, String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

/// No console (CREATE_NO_WINDOW), like the app's runner: a console Ctrl+C event can't reach it.
pub(crate) fn sh_raw(cwd: &Path, args: &[&str]) -> std::process::Output {
    use std::os::windows::process::CommandExt;
    Command::new(git_exe().unwrap())
        .creation_flags(0x0800_0000)
        .args(["-c", "protocol.file.allow=always", "-c", "init.defaultBranch=unused", "-c", "core.autocrlf=false"])
        .args(args)
        .current_dir(cwd)
        .env("GIT_AUTHOR_NAME", "Fixture")
        .env("GIT_AUTHOR_EMAIL", "fixture@example.invalid")
        .env("GIT_COMMITTER_NAME", "Fixture")
        .env("GIT_COMMITTER_EMAIL", "fixture@example.invalid")
        .env_remove("GIT_DIR")
        .output()
        .unwrap()
}

pub(crate) fn write(p: &Path, s: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, s).unwrap();
}

pub(crate) fn fixture_named(branch: &str, folder: &str) -> Option<Fx> {
    git_exe()?;
    let root = std::env::temp_dir().join(format!("nmd-ghsync-fx-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    sh(&root, &["init", "-q", "--bare", "-b", branch, "remote.git"]);
    sh(&root, &["init", "-q", "-b", branch, "work"]);
    let work = root.join("work");
    write(&work.join(folder).join("note.md"), "# note\n");
    write(&work.join(folder).join("nested").join("regular.txt"), "regular\n");
    write(&work.join(format!("{folder}Sibling")).join("unrelated.md"), "outside\n");
    write(&work.join(".gitignore"), "*.tmp\n");
    sh(&work, &["add", "-A"]);
    sh(&work, &["commit", "-q", "-m", "seed"]);
    let remote_url = format!("file:///{}", root.join("remote.git").to_string_lossy().replace('\\', "/"));
    sh(&work, &["remote", "add", "origin", &remote_url]);
    sh(&work, &["push", "-q", "-u", "origin", branch]);
    Some(Fx { root, work, remote_url, branch: branch.into(), folder_name: folder.into() })
}

pub(crate) fn fixture() -> Option<Fx> {
    fixture_named("main", "Github")
}

impl Fx {
    pub fn folder(&self) -> PathBuf {
        self.work.join(&self.folder_name)
    }
    pub fn check(&self, network: bool) -> Report {
        self.check_url(&self.remote_url.clone(), network)
    }
    fn check_url(&self, u: &str, network: bool) -> Report {
        let hooks = self.root.join("no-hooks");
        std::fs::create_dir_all(&hooks).unwrap();
        let git = Git { exe: git_exe().unwrap(), hooks_dir: hooks, allow_file_transport: true };
        let setting = url::parse_configured(u, true).unwrap();
        check(&git, &setting, &self.folder(), network, &AtomicBool::new(false))
    }
    /// A second clone that pushes one commit to the remote.
    pub fn push_from_elsewhere(&self, name: &str) {
        let other = self.root.join(format!("other-{name}"));
        sh(&self.root, &["clone", "-q", "-b", &self.branch, &self.remote_url, other.to_str().unwrap()]);
        write(&other.join(&self.folder_name).join(format!("{name}.md")), "from elsewhere\n");
        sh(&other, &["add", "-A"]);
        sh(&other, &["commit", "-q", "-m", name]);
        sh(&other, &["push", "-q", "origin", &self.branch]);
    }
    pub fn commit_here(&self, name: &str) {
        write(&self.folder().join(format!("{name}.md")), "here\n");
        sh(&self.work, &["add", "-A"]);
        sh(&self.work, &["commit", "-q", "-m", name]);
    }
    /// Everything a status check must leave alone.
    pub fn snapshot(&self) -> (String, Vec<u8>, Vec<u8>, String, String) {
        let g = self.work.join(".git");
        (
            sh(&self.work, &["for-each-ref", "--format=%(refname) %(objectname)"]),
            std::fs::read(g.join("index")).unwrap(),
            std::fs::read(g.join("config")).unwrap(),
            std::fs::read_to_string(g.join("HEAD")).unwrap(),
            sh(&self.work, &["status", "--porcelain=v2", "--untracked-files=all"]),
        )
    }
}

impl Drop for Fx {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// The 8.3 short form of `p`, or None when the drive doesn't keep short names.
fn short_path(p: &Path) -> Option<PathBuf> {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::GetShortPathNameW;
    let wide: Vec<u16> = p.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    let mut buf = vec![0u16; 1024];
    // SAFETY: `wide` is NUL-terminated and outlives the call; `buf` is a valid buffer.
    let n = unsafe { GetShortPathNameW(PCWSTR(wide.as_ptr()), Some(&mut buf)) } as usize;
    let s = PathBuf::from(String::from_utf16_lossy(buf.get(..n).filter(|_| n > 0)?));
    (s != p).then_some(s)
}

#[test]
fn short_path_folders_work() {
    // GitHub's Windows runners have TEMP under C:\Users\RUNNER~1, and Git reports long paths.
    let Some(mut f) = fixture_named("main", "LongFolderName") else { return };
    let Some(short) = short_path(&f.folder()) else {
        eprintln!("short-path test skipped: no 8.3 names for {}", f.folder().display());
        return;
    };
    assert_eq!(norm(&long_path(&short)), norm(&long_path(&f.folder())));
    f.work = short.parent().unwrap().to_path_buf();
    f.folder_name = short.file_name().unwrap().to_string_lossy().into();
    let r = f.check(true);
    assert!(r.ok && r.state == Some("equal"), "{r:?}");
}

#[test]
fn equal() {
    let Some(f) = fixture() else { return };
    let r = f.check(true);
    assert!(r.ok, "{r:?}");
    assert_eq!(r.state, Some("equal"));
    assert_eq!(r.scope.as_deref(), Some("Github/"));
    assert_eq!(r.branch.as_deref(), Some("main"));
    assert_eq!(r.remote_name.as_deref(), Some("origin"));
    assert_eq!((r.ahead, r.behind, r.changes, r.outside_changes), (0, 0, 0, 0));
    assert_eq!(r.message, "Up to date with GitHub.");
}

#[test]
fn ahead_behind_diverged() {
    let Some(f) = fixture() else { return };
    f.commit_here("a1");
    let r = f.check(true);
    assert_eq!((r.state, r.ahead, r.behind), (Some("ahead"), 1, 0), "{r:?}");

    f.push_from_elsewhere("b1");
    f.push_from_elsewhere("b2");
    let r = f.check(true);
    assert_eq!((r.state, r.ahead, r.behind), (Some("diverged"), 1, 2), "{r:?}");
}

#[test]
fn behind_and_nothing_changes() {
    let Some(f) = fixture() else { return };
    f.push_from_elsewhere("b1");
    let before = f.snapshot();
    let r = f.check(true);
    assert_eq!((r.state, r.ahead, r.behind), (Some("behind"), 0, 1), "{r:?}");
    assert_eq!(r.message, "GitHub has 1 new commit.");
    let after = f.snapshot();
    assert_eq!(before, after, "refs, index, config, HEAD and working tree must be untouched");
    assert!(!after.0.contains("refs/notepadmd"), "temporary ref left behind");
    // Not even a fetch of the remote-tracking branch: origin/main still points at the old commit.
    assert!(!f.work.join(".git").join("FETCH_HEAD").exists());
}

#[test]
fn local_changes_counted_by_scope() {
    let Some(f) = fixture() else { return };
    write(&f.folder().join("note.md"), "# changed\n");
    write(&f.folder().join("nested").join("new.md"), "new\n");
    write(&f.folder().join("scratch.tmp"), "ignored\n");
    write(&f.work.join("GithubSibling").join("unrelated.md"), "changed outside\n");
    let r = f.check(false);
    assert!(r.ok, "{r:?}");
    assert_eq!(r.code, "ready");
    assert_eq!((r.changes, r.outside_changes), (2, 1));
    let r = f.check(true);
    assert_eq!(r.message, "Up to date with GitHub. 2 uncommitted changes in the folder.");
}

#[test]
fn other_names_work_too() {
    let Some(f) = fixture_named("trunk", "Notes") else {
        return;
    };
    f.push_from_elsewhere("x");
    let r = f.check(true);
    assert_eq!((r.state, r.branch.as_deref(), r.scope.as_deref()), (Some("behind"), Some("trunk"), Some("Notes/")), "{r:?}");
}

#[test]
fn whole_repository_scope() {
    let Some(f) = fixture() else { return };
    write(&f.work.join("GithubSibling").join("unrelated.md"), "changed\n");
    let hooks = f.root.join("no-hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    let git = Git { exe: git_exe().unwrap(), hooks_dir: hooks, allow_file_transport: true };
    let setting = url::parse_configured(&f.remote_url, true).unwrap();
    let r = check(&git, &setting, &f.work, true, &AtomicBool::new(false));
    assert_eq!((r.scope.as_deref(), r.changes, r.outside_changes), (Some(""), 1, 0), "{r:?}");
}

#[test]
fn repository_hooks_never_run() {
    let Some(f) = fixture() else { return };
    let marker = f.root.join("hook-ran");
    let hook = format!("#!/bin/sh\necho ran > \"{}\"\n", marker.to_string_lossy().replace('\\', "/"));
    for name in ["reference-transaction", "post-checkout", "post-merge"] {
        write(&f.work.join(".git").join("hooks").join(name), &hook);
    }
    // Control: plain Git does run the hook here, so the assertion below can fail.
    sh(&f.work, &["update-ref", "refs/control", "HEAD"]);
    assert!(marker.exists(), "fixture hook didn't run under plain Git");
    std::fs::remove_file(&marker).unwrap();
    sh(&f.work, &["update-ref", "-d", "refs/control"]);
    std::fs::remove_file(&marker).unwrap();
    f.push_from_elsewhere("b1");
    let r = f.check(true);
    assert_eq!(r.state, Some("behind"), "{r:?}");
    assert!(!marker.exists(), "a repository hook ran during the check");
}

#[test]
fn remote_branch_missing() {
    let Some(f) = fixture() else { return };
    sh(&f.work, &["config", "branch.main.merge", "refs/heads/not-there"]);
    let r = f.check(true);
    assert_eq!(r.code, "remote_branch_missing", "{r:?}");
    assert!(!f.snapshot().0.contains("refs/notepadmd"));
}

fn blocked(f: &Fx, code: &str) {
    let r = f.check(true);
    assert!(!r.ok, "{r:?}");
    assert_eq!(r.code, code, "{r:?}");
    assert!(!r.message.contains(":\\") && !r.message.contains("file:") && !r.message.contains("://"), "{}", r.message);
}

#[test]
fn blocks_shapes() {
    let Some(f) = fixture() else { return };
    // Not a repository.
    let lone = f.root.join("lone");
    std::fs::create_dir_all(&lone).unwrap();
    let hooks = f.root.join("no-hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    let git = Git { exe: git_exe().unwrap(), hooks_dir: hooks, allow_file_transport: true };
    let setting = url::parse_configured(&f.remote_url, true).unwrap();
    let r = check(&git, &setting, &lone, true, &AtomicBool::new(false));
    // (The temp folder itself might sit inside some repository on an odd machine; either way it's blocked.)
    assert!(!r.ok);
    let r = check(&git, &setting, &f.root.join("missing"), true, &AtomicBool::new(false));
    assert_eq!(r.code, "folder_missing");

    // Linked worktree.
    sh(&f.work, &["worktree", "add", "-q", "-b", "side", f.root.join("wt").to_str().unwrap()]);
    let r = check(&git, &setting, &f.root.join("wt").join("Github"), true, &AtomicBool::new(false));
    assert_eq!(r.code, "linked_worktree", "{r:?}");

    // Detached HEAD.
    let head = sh(&f.work, &["rev-parse", "HEAD"]);
    sh(&f.work, &["checkout", "-q", "--detach", &head]);
    blocked(&f, "detached");
    sh(&f.work, &["checkout", "-q", "main"]);
    assert!(f.check(true).ok);
}

#[test]
fn blocks_remote_mismatches() {
    let Some(f) = fixture() else { return };
    let other = format!("file:///{}", f.root.join("elsewhere.git").to_string_lossy().replace('\\', "/"));
    assert_eq!(f.check_url(&other, true).code, "no_remote");

    sh(&f.work, &["remote", "add", "second", &f.remote_url]);
    blocked(&f, "ambiguous_remote");
    sh(&f.work, &["remote", "remove", "second"]);

    sh(&f.work, &["remote", "set-url", "--push", "origin", &other]);
    blocked(&f, "pushurl_mismatch");
    sh(&f.work, &["config", "--unset", "remote.origin.pushurl"]);

    sh(&f.work, &["remote", "add", "upstream", &other]);
    sh(&f.work, &["config", "branch.main.remote", "upstream"]);
    blocked(&f, "upstream_mismatch");
    sh(&f.work, &["config", "branch.main.remote", "origin"]);
    assert!(f.check(true).ok);
}

#[test]
fn blocks_config() {
    let Some(f) = fixture() else { return };
    for (k, v) in [
        ("url.file:///C:/elsewhere/.insteadOf", "file:///"),
        ("http.sslVerify", "false"),
        ("core.sshCommand", "ssh -i C:/key"),
        ("credential.helper", "!evil"),
        ("remote.origin.uploadpack", "evil"),
        ("remote.origin.promisor", "true"),
        ("core.sparseCheckout", "true"),
    ] {
        sh(&f.work, &["config", k, v]);
        blocked(&f, "config_blocked");
        sh(&f.work, &["config", "--unset", k]);
    }
    assert!(f.check(true).ok);
}

#[test]
fn blocks_operations_in_progress() {
    let Some(f) = fixture() else { return };
    let g = f.work.join(".git");
    for (name, code) in [("MERGE_HEAD", "in_progress"), ("index.lock", "locked"), ("CHERRY_PICK_HEAD", "in_progress")] {
        write(&g.join(name), "0000000000000000000000000000000000000000\n");
        blocked(&f, code);
        std::fs::remove_file(g.join(name)).unwrap();
    }
    write(&g.join("objects").join("info").join("alternates"), "C:/nowhere\n");
    blocked(&f, "alternates");
    std::fs::remove_file(g.join("objects").join("info").join("alternates")).unwrap();
    assert!(f.check(true).ok);
}

#[test]
fn blocks_hidden_changes_and_conflicts() {
    let Some(f) = fixture() else { return };
    sh(&f.work, &["update-index", "--assume-unchanged", "Github/note.md"]);
    blocked(&f, "hidden_changes");
    sh(&f.work, &["update-index", "--no-assume-unchanged", "Github/note.md"]);
    sh(&f.work, &["update-index", "--skip-worktree", "Github/note.md"]);
    blocked(&f, "hidden_changes");
    sh(&f.work, &["update-index", "--no-skip-worktree", "Github/note.md"]);
    // Outside the folder these flags are the user's business.
    sh(&f.work, &["update-index", "--assume-unchanged", "GithubSibling/unrelated.md"]);
    assert!(f.check(true).ok);
    sh(&f.work, &["update-index", "--no-assume-unchanged", "GithubSibling/unrelated.md"]);

    // A real conflict, anywhere in the repository.
    sh(&f.work, &["checkout", "-q", "-b", "other"]);
    write(&f.work.join("GithubSibling").join("unrelated.md"), "other side\n");
    sh(&f.work, &["commit", "-q", "-am", "other"]);
    sh(&f.work, &["checkout", "-q", "main"]);
    write(&f.work.join("GithubSibling").join("unrelated.md"), "main side\n");
    sh(&f.work, &["commit", "-q", "-am", "main"]);
    let merged = sh_raw(&f.work, &["merge", "-q", "other"]);
    assert!(!merged.status.success(), "the fixture merge should stop on a conflict");
    assert!(f.work.join(".git").join("MERGE_HEAD").exists());
    let r = f.check(true);
    assert!(!r.ok && (r.code == "in_progress" || r.code == "unmerged"), "{r:?}");
    std::fs::remove_file(f.work.join(".git").join("MERGE_HEAD")).unwrap();
    blocked(&f, "unmerged");
}

#[test]
fn cancel_stops_before_git_runs() {
    let Some(f) = fixture() else { return };
    let git = Git { exe: git_exe().unwrap(), hooks_dir: f.root.clone(), allow_file_transport: true };
    let setting = url::parse_configured(&f.remote_url, true).unwrap();
    let r = check(&git, &setting, &f.folder(), true, &AtomicBool::new(true));
    assert_eq!(r.code, "cancelled");
}

#[test]
fn change_counting() {
    let raw = b"1 .M N... 100644 100644 100644 aaa bbb Github/a b.md\0? Github/new.md\0? Other/x.md\0u UU N... 100644 100644 100644 100644 a b c github/c.md\0";
    assert_eq!(count_changes(raw, "Github/", false), (2, 2));
    assert_eq!(count_changes(raw, "Github/", true), (3, 1));
    assert_eq!(count_changes(raw, "", false), (4, 0));
}

#[test]
fn fetch_errors_are_classified_without_details() {
    let r = classify_fetch_error(b"fatal: could not read Username for 'https://github.com': terminal prompts disabled");
    assert_eq!(r.code, "auth_failed");
    assert!(!r.message.contains("github.com"));
    assert_eq!(classify_fetch_error(b"fatal: unable to access 'x': Could not resolve host: github.com").code, "network");
    assert_eq!(classify_fetch_error(b"fatal: couldn't find remote ref refs/heads/x").code, "remote_branch_missing");
    assert_eq!(classify_fetch_error(b"weird").code, "fetch_failed");
}

#[test]
fn temp_refs_are_unique() {
    let a = temp_ref_name();
    let b = temp_ref_name();
    assert_ne!(a, b);
    assert!(a.starts_with(TEMP_NS) && a.ends_with("/incoming"));
}
