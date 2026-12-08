//! Fixture tests for the sync: disposable repositories in the temp folder, a local bare "remote"
//! over file://, a fake identity. Nothing here touches a real GitHub repository.

use super::*;
use crate::ghsync::repo::tests::{fixture, fixture_named, git_exe, sh, sh_raw, write, Fx};
use crate::ghsync::url;

fn paths(f: &Fx) -> Paths {
    let base = f.root.join("app");
    Paths { work: base.join("work"), guard: base.join("push-guard"), leases: base.join("leases"), recovery: base.join("recovery") }
}

fn git(f: &Fx) -> Git {
    let hooks = f.root.join("no-hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    Git { exe: git_exe().unwrap(), hooks_dir: hooks, allow_file_transport: true }
}

/// A fixture the app can commit in: the runner strips GIT_AUTHOR_* and friends, so the identity
/// (fake) lives in the fixture repository's own config, as a user's would.
fn sync_fixture() -> Option<Fx> {
    let f = fixture()?;
    prepare(&f);
    Some(f)
}

fn prepare(f: &Fx) {
    sh(&f.work, &["config", "user.name", "Fixture"]);
    sh(&f.work, &["config", "user.email", "fixture@example.invalid"]);
    sh(&f.work, &["config", "core.autocrlf", "false"]);
}

fn run_sync_in(f: &Fx, folder: &Path) -> Report {
    let setting = url::parse_configured(&f.remote_url, true).unwrap();
    sync(&git(f), &setting, folder, &paths(f), &AtomicBool::new(false))
}

fn run_sync(f: &Fx) -> Report {
    run_sync_in(f, &f.folder())
}

fn head(f: &Fx) -> String {
    sh(&f.work, &["rev-parse", "HEAD"])
}

fn remote_tip(f: &Fx) -> String {
    sh(&f.root.join("remote.git"), &["rev-parse", &f.branch])
}

fn status(f: &Fx) -> String {
    sh(&f.work, &["status", "--porcelain=v2", "--untracked-files=all"])
}

fn blocked_unchanged(f: &Fx, code: &str) {
    let before = (f.snapshot(), remote_tip(f));
    let r = run_sync(f);
    assert_eq!(r.code, code, "{r:?}");
    assert!(!r.ok && !r.committed && r.pushed == 0, "{r:?}");
    assert_eq!((f.snapshot(), remote_tip(f)), before, "a refused sync changed something");
    assert!(!paths(f).journal().exists());
}

/* ---------------- pure helpers ---------------- */

#[test]
fn scope_rules() {
    assert_eq!(scope_of("Github/a.md", "Github/"), Scope::Inside);
    assert_eq!(scope_of("Github/x/y.md", "Github/"), Scope::Inside);
    assert_eq!(scope_of("GithubSibling/a.md", "Github/"), Scope::Outside);
    assert_eq!(scope_of("README.md", "Github/"), Scope::Outside);
    assert_eq!(scope_of("github/a.md", "Github/"), Scope::Clash);
    assert_eq!(scope_of("GITHUB/a.md", "Github/"), Scope::Clash);
    assert_eq!(scope_of("Github", "Github/"), Scope::Clash);
    assert_eq!(scope_of("github", "Github/"), Scope::Clash);
    assert_eq!(scope_of("Notes", "Notes/Github/"), Scope::Clash);
    assert_eq!(scope_of("notes/Github/a.md", "Notes/Github/"), Scope::Clash);
    assert_eq!(scope_of("Notes/other.md", "Notes/Github/"), Scope::Outside);
    assert_eq!(scope_of("anything", ""), Scope::Inside);
}

#[test]
fn dirty_tab_paths() {
    let folder = Path::new(r"C:\Repo\Github");
    assert!(path_inside(folder, r"C:\Repo\Github\note.md"));
    assert!(path_inside(folder, r"c:\repo\github\sub\x.md"));
    assert!(path_inside(folder, "C:/Repo/Github/x.md"));
    assert!(!path_inside(folder, r"C:\Repo\GithubSibling\x.md"));
    assert!(!path_inside(folder, r"C:\Repo\Github"));
    assert!(!path_inside(folder, r"C:\Repo\other.md"));
    assert!(path_inside(Path::new("C:\\Repo\\Github\\"), r"C:\Repo\Github\x.md"));
}

#[test]
fn raw_diff_parsing() {
    let raw = b":100644 100644 aaaa bbbb M\0Github/a.md\0:000000 100755 0000 cccc A\0Github/b c.sh\0";
    let c = parse_raw_diff(raw).unwrap();
    assert_eq!(c.len(), 2);
    assert_eq!((c[1].old_mode.as_str(), c[1].new_mode.as_str(), c[1].path.as_str()), ("000000", "100755", "Github/b c.sh"));
    assert!(parse_raw_diff(b":100644 bad\0x\0").is_none());
    assert!(changes_allowed(&c, "Github/").is_ok());
    assert_eq!(changes_allowed(&c, "Other/").unwrap_err().code, "outside_change");
    let link = parse_raw_diff(b":000000 120000 0 1 A\0Github/l\0").unwrap();
    assert_eq!(changes_allowed(&link, "Github/").unwrap_err().code, "link_or_submodule");
}

#[test]
fn filter_attribute_values() {
    assert!(!filter_attrs_set(b"a.md\0filter\0unspecified\0b.md\0filter\0unset\0"));
    assert!(filter_attrs_set(b"a.md\0filter\0unspecified\0b.bin\0filter\0lfs\0"));
    assert!(filter_attrs_set(b"a.md\0filter\0set\0"));
}

#[test]
fn guard_hook_is_fixed_text() {
    assert!(GUARD_HOOK.starts_with("#!/bin/sh\n"));
    assert!(!GUARD_HOOK.contains('\r'));
}

/* ---------------- syncs ---------------- */

#[test]
fn nothing_to_do() {
    let Some(f) = sync_fixture() else { return };
    let before = (f.snapshot(), remote_tip(&f));
    let r = run_sync(&f);
    assert!(r.ok && r.code == "up_to_date" && !r.committed && r.pushed == 0, "{r:?}");
    assert_eq!((f.snapshot(), remote_tip(&f)), before);
}

#[test]
fn commits_and_pushes_only_the_folder() {
    let Some(f) = sync_fixture() else { return };
    let h = head(&f);
    // Inside: an edit, a new file, a deletion. Outside: an unstaged edit, a staged new file and an
    // ignored file, all of which must stay exactly as they are.
    write(&f.folder().join("note.md"), "# note\nedited\n");
    write(&f.folder().join("new.md"), "new\n");
    std::fs::remove_file(f.folder().join("nested").join("regular.txt")).unwrap();
    write(&f.work.join("GithubSibling").join("unrelated.md"), "outside edited\n");
    write(&f.work.join("staged-outside.md"), "staged\n");
    sh(&f.work, &["add", "--", "staged-outside.md"]);
    write(&f.folder().join("scratch.tmp"), "ignored\n");
    let config_before = std::fs::read(f.work.join(".git").join("config")).unwrap();
    let head_file = std::fs::read(f.work.join(".git").join("HEAD")).unwrap();
    let outside_bytes = std::fs::read(f.work.join("GithubSibling").join("unrelated.md")).unwrap();

    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && r.committed && r.pushed == 1, "{r:?}");
    assert_eq!(r.message, "GitHub Sync complete: 1 commit sent to GitHub.");

    let t = head(&f);
    assert_ne!(t, h);
    assert_eq!(remote_tip(&f), t);
    assert_eq!(sh(&f.work, &["rev-list", "--parents", "-n", "1", &t]), format!("{t} {h}"));
    assert_eq!(sh(&f.work, &["log", "-1", "--format=%s", &t]), COMMIT_MESSAGE);
    assert_eq!(sh(&f.work, &["log", "-1", "--format=%an <%ae>", &t]), "Fixture <fixture@example.invalid>");
    let changed = sh(&f.work, &["diff-tree", "--no-commit-id", "--name-status", "-r", &h, &t]);
    assert_eq!(changed, "D\tGithub/nested/regular.txt\nA\tGithub/new.md\nM\tGithub/note.md");

    // HEAD, config, the user's staging and the outside bytes are as they were.
    assert_eq!(std::fs::read(f.work.join(".git").join("HEAD")).unwrap(), head_file);
    assert_eq!(std::fs::read(f.work.join(".git").join("config")).unwrap(), config_before);
    assert_eq!(std::fs::read(f.work.join("GithubSibling").join("unrelated.md")).unwrap(), outside_bytes);
    let st = status(&f);
    assert!(st.contains(".M N... ") && st.contains("GithubSibling/unrelated.md"), "{st}");
    assert!(st.contains("A. N... ") && st.contains("staged-outside.md"), "{st}");
    assert!(!st.contains("Github/"), "{st}");
    assert_eq!(sh(&f.work, &["rev-parse", "--abbrev-ref", "main@{upstream}"]), "origin/main");
    assert!(!paths(&f).journal().exists());
    assert!(!f.work.join(".git").join("index.lock").exists());
    // Only the guard is in the guard folder.
    let names: Vec<_> = std::fs::read_dir(paths(&f).guard).unwrap().flatten().map(|e| e.file_name()).collect();
    assert_eq!(names, ["pre-push"]);

    // A second sync has nothing to do.
    let r = run_sync(&f);
    assert_eq!(r.code, "up_to_date", "{r:?}");
}

#[test]
fn whole_repository_scope() {
    let Some(f) = sync_fixture() else { return };
    write(&f.work.join("top.md"), "top\n");
    write(&f.folder().join("note.md"), "changed\n");
    let r = run_sync_in(&f, &f.work);
    assert!(r.ok && r.code == "synced" && r.committed, "{r:?}");
    assert_eq!(remote_tip(&f), head(&f));
    assert_eq!(status(&f), "");
}

#[test]
fn pushes_existing_local_commits() {
    let Some(f) = sync_fixture() else { return };
    f.commit_here("a1");
    f.commit_here("a2");
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && !r.committed && r.pushed == 2, "{r:?}");
    assert_eq!(remote_tip(&f), head(&f));
}

#[test]
fn refuses_commits_outside_the_folder() {
    let Some(f) = sync_fixture() else { return };
    write(&f.work.join("GithubSibling").join("unrelated.md"), "changed outside\n");
    sh(&f.work, &["commit", "-q", "-am", "outside"]);
    write(&f.folder().join("note.md"), "inside edit\n");
    blocked_unchanged(&f, "outside_change");
}

#[test]
fn refuses_merges_that_bring_outside_changes() {
    let Some(f) = sync_fixture() else { return };
    sh(&f.work, &["checkout", "-q", "-b", "side"]);
    write(&f.work.join("elsewhere.md"), "x\n");
    sh(&f.work, &["add", "-A"]);
    sh(&f.work, &["commit", "-q", "-m", "side"]);
    sh(&f.work, &["checkout", "-q", "main"]);
    f.commit_here("inside");
    sh(&f.work, &["merge", "-q", "--no-edit", "side"]);
    blocked_unchanged(&f, "outside_change");
}

#[test]
fn refuses_staged_changes_in_the_folder() {
    let Some(f) = sync_fixture() else { return };
    write(&f.folder().join("note.md"), "staged edit\n");
    sh(&f.work, &["add", "--", "Github/note.md"]);
    blocked_unchanged(&f, "staged_in_folder");
    // Intent-to-add counts too.
    sh(&f.work, &["reset", "-q", "--", "Github/note.md"]);
    write(&f.folder().join("ita.md"), "x\n");
    sh(&f.work, &["add", "-N", "--", "Github/ita.md"]);
    blocked_unchanged(&f, "staged_in_folder");
}

#[test]
fn refuses_when_github_is_ahead() {
    let Some(f) = sync_fixture() else { return };
    f.push_from_elsewhere("e1");
    write(&f.folder().join("note.md"), "local\n");
    let before = f.snapshot();
    let r = run_sync(&f);
    assert_eq!((r.code, r.behind, r.committed), ("behind_changed", 1, false), "{r:?}");
    assert!(r.message.contains("1 new commit"), "{}", r.message);
    // Only the fetch's objects differ: refs, index, config, HEAD and status are the same.
    assert_eq!(f.snapshot(), before);
}

#[test]
fn refuses_diverged() {
    let Some(f) = sync_fixture() else { return };
    f.push_from_elsewhere("e1");
    f.commit_here("l1");
    blocked_unchanged(&f, "diverged");
}

#[test]
fn refuses_filters() {
    let Some(f) = sync_fixture() else { return };
    write(&f.folder().join(".gitattributes"), "*.bin filter=lfs\n");
    sh(&f.work, &["add", "-A"]);
    sh(&f.work, &["commit", "-q", "-m", "attrs"]);
    sh(&f.work, &["push", "-q", "origin", "main"]);
    write(&f.folder().join("data.bin"), "x\n");
    blocked_unchanged(&f, "filter");
}

#[test]
fn refuses_nested_repositories() {
    let Some(f) = sync_fixture() else { return };
    let inner = f.folder().join("inner");
    std::fs::create_dir_all(&inner).unwrap();
    sh(&inner, &["init", "-q"]);
    write(&inner.join("x.md"), "x\n");
    blocked_unchanged(&f, "nested_repo");
}

#[test]
fn refuses_signing_and_split_index() {
    let Some(f) = sync_fixture() else { return };
    write(&f.folder().join("note.md"), "edit\n");
    sh(&f.work, &["config", "commit.gpgSign", "true"]);
    blocked_unchanged(&f, "signing");
    sh(&f.work, &["config", "--unset", "commit.gpgSign"]);
    sh(&f.work, &["config", "core.splitIndex", "true"]);
    // Let Git write the split index now (the snapshot's own status would otherwise do it).
    sh(&f.work, &["update-index", "--split-index"]);
    blocked_unchanged(&f, "index_format");
    // Split index files alone (setting removed) block too.
    sh(&f.work, &["config", "--unset", "core.splitIndex"]);
    assert!(std::fs::read_dir(f.work.join(".git")).unwrap().flatten().any(|e| e.file_name().to_string_lossy().starts_with("sharedindex.")));
    blocked_unchanged(&f, "index_format");
}

#[test]
fn repository_hooks_never_run() {
    let Some(f) = sync_fixture() else { return };
    let marker = f.root.join("hook-ran");
    let m = marker.to_string_lossy().replace('\\', "/");
    for hook in ["pre-commit", "commit-msg", "post-commit", "pre-push", "reference-transaction", "post-index-change"] {
        write(&f.work.join(".git").join("hooks").join(hook), &format!("#!/bin/sh\necho {hook} >> \"{m}\"\nexit 0\n"));
    }
    write(&f.folder().join("note.md"), "edit\n");
    let r = run_sync(&f);
    assert_eq!(r.code, "synced", "{r:?}");
    assert!(!marker.exists(), "a repository hook ran: {:?}", std::fs::read_to_string(&marker));
}

#[test]
fn a_held_index_lock_stops_before_committing() {
    let Some(f) = sync_fixture() else { return };
    write(&f.folder().join("note.md"), "edit\n");
    let lock = f.work.join(".git").join("index.lock");
    std::fs::write(&lock, b"someone else").unwrap();
    let h = head(&f);
    let r = run_sync(&f);
    assert!(!r.ok && !r.committed, "{r:?}");
    assert_eq!(head(&f), h);
    assert_eq!(std::fs::read(&lock).unwrap(), b"someone else", "another program's lock was touched");
    assert!(!paths(&f).journal().exists());
    std::fs::remove_file(&lock).unwrap();
}

#[test]
fn lease_is_exclusive() {
    let Some(f) = sync_fixture() else { return };
    let p = paths(&f);
    let common = found(&f).common;
    let held = lease(&p, &common).unwrap();
    assert_eq!(lease(&p, &common).err().unwrap().code, "busy_other");
    write(&f.folder().join("note.md"), "edit\n");
    let r = run_sync(&f);
    assert_eq!(r.code, "busy_other", "{r:?}");
    drop(held);
    assert_eq!(run_sync(&f).code, "synced");
}

/* ---------------- the push guard ---------------- */

fn found(f: &Fx) -> Found {
    let g = git(f);
    let never = AtomicBool::new(false);
    let c = Ctx { git: &g, cancel: &never };
    let setting = url::parse_configured(&f.remote_url, true).unwrap();
    repo::discover(&c, &f.folder(), &setting).unwrap()
}

#[test]
fn guard_refuses_when_github_moved() {
    let Some(f) = sync_fixture() else { return };
    let r0 = remote_tip(&f);
    let g = git(&f);
    let never = AtomicBool::new(false);
    let c = Ctx { git: &g, cancel: &never };
    let p = paths(&f);
    std::fs::create_dir_all(&p.work).unwrap();
    // GitHub moves after the fetch; the local branch includes it, so a plain push would succeed.
    f.push_from_elsewhere("moved");
    let moved = remote_tip(&f);
    sh(&f.work, &["pull", "-q", "--ff-only", "origin", "main"]);
    f.commit_here("local");
    let tip = head(&f);
    let fd = found(&f);
    match push(&c, &fd, &p, &r0, &tip) {
        PushOutcome::Refused(r) => assert_eq!(r.code, "remote_changed", "{r:?}"),
        PushOutcome::Pushed => panic!("pushed over a moved remote"),
        PushOutcome::Unknown => panic!("unknown"),
    }
    assert_eq!(remote_tip(&f), moved, "GitHub's branch was changed");
    // With the right old commit it goes through.
    match push(&c, &fd, &p, &moved, &tip) {
        PushOutcome::Pushed => {}
        PushOutcome::Refused(r) => panic!("{r:?}"),
        PushOutcome::Unknown => panic!("unknown"),
    }
    assert_eq!(remote_tip(&f), tip);
    let _ = sh_raw(&f.work, &["status"]);
}

#[test]
fn guard_folder_must_hold_only_the_guard() {
    let Some(f) = sync_fixture() else { return };
    let p = paths(&f);
    write(&p.guard.join("post-checkout"), "#!/bin/sh\nexit 0\n");
    f.commit_here("local");
    let r = run_sync(&f);
    assert_eq!(r.code, "internal", "{r:?}");
    assert_ne!(remote_tip(&f), head(&f));
}

#[test]
fn push_failure_after_commit_is_reported() {
    let Some(f) = sync_fixture() else { return };
    // A remote that refuses every update.
    let remote = f.root.join("remote.git");
    write(&remote.join("hooks").join("pre-receive"), "#!/bin/sh\necho refused >&2\nexit 1\n");
    write(&f.folder().join("note.md"), "edit\n");
    let r = run_sync(&f);
    assert!(!r.ok && r.committed, "{r:?}");
    assert!(r.message.starts_with("Local changes committed. Push failed"), "{}", r.message);
    assert_ne!(remote_tip(&f), head(&f));
    assert_eq!(status(&f), "");
    // Once GitHub accepts again, a retry pushes the commit without making another.
    std::fs::remove_file(remote.join("hooks").join("pre-receive")).unwrap();
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && !r.committed && r.pushed == 1, "{r:?}");
    assert_eq!(remote_tip(&f), head(&f));
}

/* ---------------- interrupted syncs ---------------- */

fn git_with_index(f: &Fx, index: &Path, args: &[&str]) -> String {
    use std::os::windows::process::CommandExt;
    let o = std::process::Command::new(git_exe().unwrap())
        .creation_flags(0x0800_0000)
        .args(args)
        .current_dir(&f.work)
        .env("GIT_INDEX_FILE", index)
        .output()
        .unwrap();
    assert!(o.status.success(), "{args:?}: {}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8_lossy(&o.stdout).trim().to_string()
}

/// A journal as an interrupted sync would leave it, for a commit T of the folder's changes.
/// Returns (journal, index before, index after).
fn interrupted(f: &Fx) -> (Journal, Vec<u8>, Vec<u8>) {
    let h = head(f);
    write(&f.folder().join("note.md"), "interrupted\n");
    let scratch = f.root.join("scratch-index");
    git_with_index(f, &scratch, &["read-tree", &h]);
    git_with_index(f, &scratch, &["add", "-A", "--", "Github/"]);
    let tree = git_with_index(f, &scratch, &["write-tree"]);
    let t = sh(&f.work, &["commit-tree", "-p", &h, "-m", COMMIT_MESSAGE, &tree]);
    let index = f.work.join(".git").join("index");
    let before = std::fs::read(&index).unwrap();
    let after_file = f.root.join("after-index");
    std::fs::copy(&index, &after_file).unwrap();
    git_with_index(f, &after_file, &["read-tree", "-m", "-i", &h, &t]);
    let after = std::fs::read(&after_file).unwrap();
    let p = paths(f);
    std::fs::create_dir_all(&p.work).unwrap();
    let j = Journal {
        version: 1,
        top: f.work.to_string_lossy().into(),
        git_dir: found(f).git_dir.to_string_lossy().into(),
        index_path: index.to_string_lossy().into(),
        branch_ref: format!("refs/heads/{}", f.branch),
        old_commit: h,
        new_commit: t,
        index_before: p.work.join("index-before").to_string_lossy().into(),
        index_after: p.work.join("index-after").to_string_lossy().into(),
        files: vec![],
    };
    std::fs::write(&j.index_before, &before).unwrap();
    std::fs::write(&j.index_after, &after).unwrap();
    write_journal(&p, &j).unwrap();
    (j, before, after)
}

fn reconcile_now(f: &Fx, j: &Journal) -> Result<(), Report> {
    let g = git(f);
    let never = AtomicBool::new(false);
    reconcile(&Ctx { git: &g, cancel: &never }, &paths(f), j)
}

#[test]
fn interrupted_before_anything_changed() {
    let Some(f) = sync_fixture() else { return };
    let _ = interrupted(&f);
    // Branch and index untouched: the next sync just carries on.
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && r.committed, "{r:?}");
    assert!(!paths(&f).journal().exists());
}

#[test]
fn interrupted_with_lock_written() {
    let Some(f) = sync_fixture() else { return };
    let (j, before, after) = interrupted(&f);
    let lock = f.work.join(".git").join("index.lock");
    std::fs::write(&lock, &after).unwrap();
    reconcile_now(&f, &j).unwrap();
    assert!(!lock.exists());
    assert_eq!(std::fs::read(f.work.join(".git").join("index")).unwrap(), before);
    assert_eq!(head(&f), j.old_commit);
    assert!(!paths(&f).journal().exists());
}

#[test]
fn interrupted_after_branch_moved() {
    let Some(f) = sync_fixture() else { return };
    let (j, _, after) = interrupted(&f);
    let lock = f.work.join(".git").join("index.lock");
    std::fs::write(&lock, &after).unwrap();
    sh(&f.work, &["update-ref", "refs/heads/main", &j.new_commit, &j.old_commit]);
    reconcile_now(&f, &j).unwrap();
    assert!(!lock.exists());
    assert_eq!(std::fs::read(f.work.join(".git").join("index")).unwrap(), after);
    assert_eq!(status(&f), "");
}

#[test]
fn interrupted_after_branch_moved_without_lock() {
    let Some(f) = sync_fixture() else { return };
    let (j, _, after) = interrupted(&f);
    sh(&f.work, &["update-ref", "refs/heads/main", &j.new_commit, &j.old_commit]);
    reconcile_now(&f, &j).unwrap();
    assert_eq!(std::fs::read(f.work.join(".git").join("index")).unwrap(), after);
    assert!(!f.work.join(".git").join("index.lock").exists());
    // The next sync pushes the commit.
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && r.pushed == 1 && !r.committed, "{r:?}");
}

#[test]
fn unknown_states_need_recovery() {
    let Some(f) = sync_fixture() else { return };
    let (j, _, _) = interrupted(&f);
    // Someone committed on top in the meantime: neither state the journal knows.
    sh(&f.work, &["commit", "-q", "--allow-empty", "-m", "meanwhile"]);
    let before = f.snapshot();
    let r = run_sync(&f);
    assert_eq!(r.code, "recovery_required", "{r:?}");
    assert!(paths(&f).journal().exists());
    assert_eq!(f.snapshot(), before);
    assert_eq!(reconcile_now(&f, &j).unwrap_err().code, "recovery_required");
    // An unreadable journal blocks too.
    std::fs::write(paths(&f).journal(), b"{not json").unwrap();
    assert_eq!(run_sync(&f).code, "recovery_required");
}

#[test]
fn other_branch_names_work() {
    let Some(f) = fixture_named("trunk", "Notes") else { return };
    prepare(&f);
    write(&f.folder().join("note.md"), "edit\n");
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && r.committed, "{r:?}");
    assert_eq!(remote_tip(&f), head(&f));
}

/* ---------------- stage 3: pull ---------------- */

/// A second clone makes one commit with `change` and pushes it.
fn elsewhere(f: &Fx, name: &str, change: impl FnOnce(&Path)) {
    elsewhere_raw(f, name, |o| {
        change(o);
        sh(o, &["add", "-A"]);
    });
}

/// Like `elsewhere`, but `stage` stages the commit's content itself.
fn elsewhere_raw(f: &Fx, name: &str, stage: impl FnOnce(&Path)) {
    let other = f.root.join(format!("other-{name}"));
    sh(&f.root, &["clone", "-q", "-b", &f.branch, &f.remote_url, other.to_str().unwrap()]);
    sh(&other, &["config", "core.autocrlf", "false"]);
    stage(&other);
    sh(&other, &["commit", "-q", "-m", name]);
    sh(&other, &["push", "-q", "origin", &f.branch]);
}

fn read(p: &Path) -> String {
    std::fs::read_to_string(p).unwrap()
}

fn pull_refused(f: &Fx, code: &str) -> Report {
    let before = (f.snapshot(), remote_tip(f));
    let r = run_sync(f);
    assert_eq!(r.code, code, "{r:?}");
    assert!(!r.ok && r.pulled == 0, "{r:?}");
    assert_eq!((f.snapshot(), remote_tip(f)), before, "a refused pull changed something");
    assert!(!paths(f).journal().exists());
    r
}

#[test]
fn pulls_changes_additions_and_deletions() {
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p1", |o| {
        write(&o.join("Github").join("note.md"), "# note\nfrom GitHub\n");
        std::fs::remove_file(o.join("Github").join("nested").join("regular.txt")).unwrap();
        write(&o.join("Github").join("new").join("deep.md"), "deep\n");
    });
    // Outside the folder: an edit and a staged file, which the pull must leave as they are.
    write(&f.work.join("GithubSibling").join("unrelated.md"), "edited outside\n");
    write(&f.work.join("GithubSibling").join("staged.md"), "staged\n");
    sh(&f.work, &["add", "GithubSibling/staged.md"]);
    let r = run_sync(&f);
    assert!(r.ok && r.code == "synced" && r.pulled == 1 && r.pushed == 0 && !r.committed, "{r:?}");
    assert!(r.message.contains("1 commit received"), "{}", r.message);
    assert_eq!(head(&f), remote_tip(&f));
    assert_eq!(read(&f.folder().join("note.md")), "# note\nfrom GitHub\n");
    assert_eq!(read(&f.folder().join("new").join("deep.md")), "deep\n");
    assert!(!f.folder().join("nested").exists(), "the emptied folder goes, as Git would do");
    assert_eq!(sh(&f.work, &["status", "--porcelain", "--untracked-files=all"]), "A  GithubSibling/staged.md\n M GithubSibling/unrelated.md");
    assert_eq!(sh(&f.work, &["symbolic-ref", "HEAD"]), "refs/heads/main");
    assert_eq!(sh(&f.work, &["rev-parse", "--abbrev-ref", "main@{upstream}"]), "origin/main");
    assert_eq!(r.updated.len(), 2, "{:?}", r.updated);
    // The deleted file is kept in the recovery folder; nothing else is left behind.
    assert!(!paths(&f).journal().exists());
    let rec = paths(&f).recovery;
    let runs: Vec<_> = std::fs::read_dir(&rec).unwrap().flatten().collect();
    assert_eq!(runs.len(), 1);
    let kept = runs[0].path().join("deleted").join("Github").join("nested").join("regular.txt");
    assert_eq!(read(&kept), "regular\n");
    let leftovers = std::fs::read_dir(runs[0].path()).unwrap().flatten().filter(|e| e.file_name() != "deleted").count();
    assert_eq!(leftovers, 0);
    // And a second sync has nothing to do.
    let r = run_sync(&f);
    assert_eq!(r.code, "up_to_date", "{r:?}");
}

#[test]
fn pull_waits_for_local_changes() {
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p2", |o| write(&o.join("Github").join("other.md"), "x\n"));
    write(&f.folder().join("brand-new.md"), "untracked\n");
    let r = pull_refused(&f, "behind_changed");
    assert!(r.message.contains("1 new commit"), "{}", r.message);
}

#[test]
fn pull_refuses_outside_commits() {
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p3", |o| write(&o.join("GithubSibling").join("unrelated.md"), "changed on GitHub\n"));
    let r = pull_refused(&f, "outside_change");
    assert!(r.message.contains("nothing was pulled"), "{}", r.message);
}

#[test]
fn pull_never_overwrites_an_ignored_file() {
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p4", |o| {
        write(&o.join("Github").join("keep.tmp"), "from GitHub\n");
        sh(o, &["add", "-f", "Github/keep.tmp"]);
    });
    write(&f.folder().join("keep.tmp"), "mine, ignored\n");
    pull_refused(&f, "would_overwrite");
    assert_eq!(read(&f.folder().join("keep.tmp")), "mine, ignored\n");
}

#[test]
fn pull_refuses_names_differing_in_case() {
    let Some(f) = sync_fixture() else { return };
    elsewhere_raw(&f, "p5", |o| {
        let blob = sh(o, &["hash-object", "-w", "--stdin"]);
        for name in ["Github/Same.md", "Github/same.md"] {
            sh(o, &["update-index", "--add", "--cacheinfo", &format!("100644,{blob},{name}")]);
        }
    });
    pull_refused(&f, "case_clash");
}

#[test]
fn pull_refuses_attribute_changes() {
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p6", |o| write(&o.join("Github").join(".gitattributes"), "*.md text eol=crlf\n"));
    pull_refused(&f, "attributes");
}

#[test]
fn pull_stops_when_a_file_is_open_elsewhere() {
    use std::os::windows::fs::OpenOptionsExt;
    let Some(f) = sync_fixture() else { return };
    elsewhere(&f, "p7", |o| write(&o.join("Github").join("note.md"), "changed\n"));
    // Another program has it open for reading (Git can still read it, so the folder is clean).
    let held = std::fs::OpenOptions::new().read(true).share_mode(1).open(f.folder().join("note.md")).unwrap();
    pull_refused(&f, "in_use");
    drop(held);
    let r = run_sync(&f);
    assert!(r.ok && r.pulled == 1, "{r:?}");
    assert_eq!(read(&f.folder().join("note.md")), "changed\n");
}

#[test]
fn pull_uses_the_repositorys_line_endings() {
    let Some(f) = sync_fixture() else { return };
    // Files checked out with LF before autocrlf was turned on still count as clean.
    sh(&f.work, &["config", "core.autocrlf", "true"]);
    elsewhere(&f, "p8", |o| {
        write(&o.join("Github").join("note.md"), "# note\nline two\n");
        write(&o.join("Github").join("added.md"), "a\nb\n");
    });
    let r = run_sync(&f);
    assert!(r.ok && r.pulled == 1, "{r:?}");
    assert_eq!(read(&f.folder().join("note.md")), "# note\r\nline two\r\n");
    assert_eq!(read(&f.folder().join("added.md")), "a\r\nb\r\n");
    // (The helper turns autocrlf off; ask as the repository is configured.)
    assert_eq!(sh(&f.work, &["-c", "core.autocrlf=true", "status", "--porcelain=v2", "--untracked-files=all"]), "");
}

#[test]
fn pull_hooks_never_run() {
    let Some(f) = sync_fixture() else { return };
    let hooks = f.work.join(".git").join("hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    for h in ["post-checkout", "post-merge", "reference-transaction", "post-index-change"] {
        write(&hooks.join(h), "#!/bin/sh\necho ran > hook-ran.txt\n");
    }
    elsewhere(&f, "p9", |o| write(&o.join("Github").join("hooked.md"), "x\n"));
    let r = run_sync(&f);
    assert!(r.ok && r.pulled == 1, "{r:?}");
    assert!(!f.work.join("hook-ran.txt").exists());
}

/// GitHub has one new commit changing note.md (fetched); a journal as the pull would write it.
fn interrupted_pull(f: &Fx) -> (Journal, Vec<u8>, Vec<u8>, PathBuf, Vec<u8>) {
    elsewhere(f, "ip", |o| write(&o.join("Github").join("note.md"), "pulled\n"));
    sh(&f.work, &["fetch", "-q", "origin"]);
    let h = head(f);
    let r = sh(&f.work, &["rev-parse", "origin/main"]);
    let index = f.work.join(".git").join("index");
    let before = std::fs::read(&index).unwrap();
    let after_file = f.root.join("after-index-pull");
    std::fs::copy(&index, &after_file).unwrap();
    git_with_index(f, &after_file, &["read-tree", "-m", "-i", &h, &r]);
    let after = std::fs::read(&after_file).unwrap();
    let p = paths(f);
    let run = p.recovery.join("pull-1");
    std::fs::create_dir_all(&run).unwrap();
    std::fs::create_dir_all(&p.work).unwrap();
    let note = f.folder().join("note.md");
    std::fs::copy(&note, run.join("0.before")).unwrap();
    std::fs::write(run.join("0.after"), "pulled\n").unwrap();
    let j = Journal {
        version: 1,
        top: f.work.to_string_lossy().into(),
        git_dir: found(f).git_dir.to_string_lossy().into(),
        index_path: index.to_string_lossy().into(),
        branch_ref: format!("refs/heads/{}", f.branch),
        old_commit: h,
        new_commit: r,
        index_before: p.work.join("index-before").to_string_lossy().into(),
        index_after: p.work.join("index-after").to_string_lossy().into(),
        files: vec![pull::FileStep {
            path: note.to_string_lossy().into(),
            before: Some(run.join("0.before").to_string_lossy().into()),
            after: Some(run.join("0.after").to_string_lossy().into()),
        }],
    };
    std::fs::write(&j.index_before, &before).unwrap();
    std::fs::write(&j.index_after, &after).unwrap();
    std::fs::write(p.journal(), serde_json::to_vec(&j).unwrap()).unwrap();
    (j, before, after, note, b"pulled\n".to_vec())
}

#[test]
fn interrupted_pull_before_files_changed_is_undone() {
    let Some(f) = sync_fixture() else { return };
    let (j, before, after, _, _) = interrupted_pull(&f);
    let lock = f.work.join(".git").join("index.lock");
    std::fs::write(&lock, &after).unwrap();
    reconcile_now(&f, &j).unwrap();
    assert!(!lock.exists());
    assert_eq!(std::fs::read(f.work.join(".git").join("index")).unwrap(), before);
    assert_eq!(head(&f), j.old_commit);
    assert!(!paths(&f).journal().exists());
    assert!(!paths(&f).recovery.join("pull-1").exists());
}

#[test]
fn interrupted_pull_after_files_written_is_finished() {
    let Some(f) = sync_fixture() else { return };
    let (j, _, after, note, pulled) = interrupted_pull(&f);
    std::fs::write(&note, &pulled).unwrap();
    reconcile_now(&f, &j).unwrap();
    assert_eq!(head(&f), j.new_commit);
    assert_eq!(std::fs::read(f.work.join(".git").join("index")).unwrap(), after);
    assert_eq!(status(&f), "");
    assert!(!paths(&f).journal().exists());
}

#[test]
fn interrupted_pull_in_an_unknown_state_needs_recovery() {
    let Some(f) = sync_fixture() else { return };
    let (j, _, _, note, _) = interrupted_pull(&f);
    std::fs::write(&note, "something else\n").unwrap();
    let r = reconcile_now(&f, &j).unwrap_err();
    assert_eq!(r.code, "recovery_required");
    assert!(paths(&f).journal().exists());
    assert_eq!(head(&f), j.old_commit);
}

#[test]
fn safe_names() {
    for ok in ["Github/note.md", "a/b c/d.txt", "Github/.hidden", "Github/con-tents.md"] {
        assert!(pull::safe_rel(ok), "{ok}");
    }
    for bad in ["Github/CON", "Github/nul.txt", "Github/com1.md", "Github/.git/config", "Github/GIT~1/x", "Github/a.", "Github/a ", "Github/a:b", "Github/a\\b", "Github/../x", "", "Github//x"] {
        assert!(!pull::safe_rel(bad), "{bad}");
    }
}
