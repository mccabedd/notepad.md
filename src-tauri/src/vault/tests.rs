use super::*;

/// A fresh folder, removed when the test ends. `new` is under the system temp folder; `other_drive`
/// is on the drive the source tree is on (F: here), for cross-drive moves.
struct TempDir(PathBuf);
impl TempDir {
    fn new(tag: &str) -> Self {
        Self::under(&std::env::temp_dir(), tag)
    }
    fn under(base: &Path, tag: &str) -> Self {
        let n = NEXT_TMP.fetch_add(1, Ordering::Relaxed);
        let p = base.join(format!("notepadmd-vault-test-{}-{}-{}", tag, std::process::id(), n));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        TempDir(p)
    }
    /// A folder on another drive than the temp folder, or None (then cross-drive tests skip).
    fn other_drive(tag: &str) -> Option<Self> {
        let base = std::env::var_os("NOTEPADMD_XVOL_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target").join("xvol-tests"));
        fs::create_dir_all(&base).ok()?;
        let drive = |p: &Path| p.to_string_lossy().chars().next().map(|c| c.to_ascii_uppercase());
        if drive(&base) == drive(&std::env::temp_dir()) {
            eprintln!("cross-drive test skipped: {} is on the same drive as the temp folder", base.display());
            return None;
        }
        Some(Self::under(&base, tag))
    }
    fn file(&self, rel: &str, text: &str) -> PathBuf {
        let p = self.0.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, text).unwrap();
        p
    }
    fn vault(&self) -> Vault {
        Vault::open(&self.0).unwrap()
    }
}
impl Drop for TempDir {
    fn drop(&mut self) {
        set_faults("");
        // Junctions first (remove_dir_all does not follow them, but be explicit).
        let _ = remove_stage_like(&self.0);
    }
}

fn remove_stage_like(p: &Path) -> std::io::Result<()> {
    remove_stage(p);
    Ok(())
}

/// The search tests share the global worker slots and the search list, so they take turns.
static SEARCH_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn names(l: &Listing) -> Vec<String> {
    l.entries.iter().map(|e| e.name.clone()).collect()
}

fn junction(link: &Path, target: &Path) {
    let bs = |p: &Path| p.to_string_lossy().replace('/', "\\");
    let out = std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(bs(link)).arg(bs(target)).output().unwrap();
    assert!(out.status.success(), "mklink failed: {}", String::from_utf8_lossy(&out.stderr));
}

fn tree(p: &Path) -> Vec<(String, Option<Vec<u8>>)> {
    let mut v: Vec<_> = inventory(p)
        .unwrap()
        .into_iter()
        .map(|(rel, (dir, _, _))| {
            let content = if dir { None } else { Some(fs::read(at(p, &rel)).unwrap()) };
            (rel.to_string_lossy().into_owned(), content)
        })
        .collect();
    v.sort();
    v
}

fn no_staging_left(dir: &Path) -> bool {
    fs::read_dir(dir).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().contains("notepadmd"))
}

fn run_search(v: &Vault, scope: &Path, q: &str, contents: bool) -> (Vec<SearchHit>, SearchDone) {
    let token = AtomicBool::new(false);
    let mut hits = vec![];
    let d = search(v, scope, q, contents, &token, limits(), &HiddenFolders::default(), |h| hits.extend(h));
    (hits, d)
}

#[test]
fn search_skips_hidden_folders() {
    let t = TempDir::new("hidden");
    t.file("top.md", "needle");
    t.file("Keep/a.md", "needle");
    t.file("Copilot/b.md", "needle");
    t.file(".obsidian/c.md", "needle");
    t.file("Keep/.dot/d.md", "needle");
    let v = t.vault();
    let names = |scope: &Path, h: &HiddenFolders| {
        let token = AtomicBool::new(false);
        let mut hits = vec![];
        let d = search(&v, scope, "needle", true, &token, limits(), h, |x| hits.extend(x));
        let mut n: Vec<String> = hits.into_iter().map(|x| x.name).collect();
        n.sort();
        (n, d.hidden)
    };
    let all = |n: &[&str]| n.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(names(&t.0, &HiddenFolders::default()), (all(&["a.md", "b.md", "c.md", "d.md", "top.md"]), 0));
    // Listed paths match whatever the case, slashes or trailing separator.
    let listed = format!("{}/COPILOT/", t.0.to_string_lossy().replace('\\', "/"));
    let h = HiddenFolders { paths: [hidden_key(&listed)].into_iter().collect(), dots: false, files: Default::default() };
    assert_eq!(names(&t.0, &h), (all(&["a.md", "c.md", "d.md", "top.md"]), 1));
    let h = HiddenFolders { paths: h.paths, dots: true, files: Default::default() };
    assert_eq!(names(&t.0, &h), (all(&["a.md", "top.md"]), 3));
    // The scope itself is always searched, even when it is hidden.
    assert_eq!(names(&t.0.join("Copilot"), &h), (all(&["b.md"]), 0));
}

#[test]
fn search_skips_hidden_files_by_exact_path_only() {
    // v2.3.0 018: single files, exact normalized path; no prefix, no pattern, no other folder.
    let t = TempDir::new("hidefiles");
    t.file("a.md", "needle");
    t.file("a.md.txt", "needle");
    t.file("Sub/a.md", "needle");
    t.file("Sp ace/Ünï 日本.md", "needle");
    t.file("Deep/In/x.md", "needle");
    let v = t.vault();
    let names = |h: &HiddenFolders| {
        let token = AtomicBool::new(false);
        let mut hits = vec![];
        let d = search(&v, &t.0, "needle", true, &token, limits(), h, |x| hits.extend(x));
        let mut n: Vec<String> = hits.into_iter().filter(|x| !x.dir).map(|x| x.path.replace(&*t.0.to_string_lossy(), "")).collect();
        n.sort();
        (n, d.hidden)
    };
    let all = |n: &[&str]| n.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let base = t.0.to_string_lossy().to_string();
    // Listed with forward slashes and other case: still the same file.
    let f = |rel: &str| hidden_key(&format!("{}/{}", base.replace('\\', "/"), rel).to_uppercase());
    let h = HiddenFolders { files: [f("a.md"), f("Sp ace/Ünï 日本.md"), f("Gone/missing.md")].into_iter().collect(), ..Default::default() };
    assert_eq!(names(&h), (all(&["\\Deep\\In\\x.md", "\\Sub\\a.md", "\\a.md.txt"]), 2));
    // A folder path in the file list hides nothing (files only), and a file prefix hides nothing.
    let h = HiddenFolders { files: [f("Sub"), f("a")].into_iter().collect(), ..Default::default() };
    assert_eq!(names(&h).1, 0);
    // A hidden file inside a hidden folder: the folder hides it anyway (counted once, as the folder).
    let h = HiddenFolders { paths: [hidden_key(&format!("{base}\\Deep"))].into_iter().collect(), files: [f("Deep/In/x.md")].into_iter().collect(), ..Default::default() };
    assert_eq!(names(&h), (all(&["\\Sp ace\\Ünï 日本.md", "\\Sub\\a.md", "\\a.md", "\\a.md.txt"]), 1));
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
    assert!(!l.truncated && l.errors == 0);
    assert!(list_dir(&t.0.join("missing")).is_err());
}

#[test]
fn listing_reports_when_it_is_cut_off() {
    let t = TempDir::new("listlimit");
    for i in 0..5 {
        t.file(&format!("n{i}.md"), "x");
    }
    set_faults("limit-list=3");
    let l = list_in(&t.vault(), &t.0).unwrap();
    assert_eq!(l.entries.len(), 3);
    assert!(l.truncated);
}

#[test]
fn create_never_overwrites() {
    let t = TempDir::new("create");
    let v = t.vault();
    let p = create_note(&v, &t.0, "Note").unwrap();
    assert_eq!(name_of(&p), "Note.md");
    fs::write(&p, "keep me").unwrap();
    assert!(create_note(&v, &t.0, "Note.md").is_err());
    assert_eq!(fs::read_to_string(&p).unwrap(), "keep me");
    assert_eq!(name_of(&create_note(&v, &t.0, "log.txt").unwrap()), "log.txt");
    create_folder(&v, &t.0, "Sub").unwrap();
    assert!(create_folder(&v, &t.0, "sub").is_err());
    assert!(create_note(&v, &t.0, "bad|name").is_err());
}

#[test]
fn rename_refuses_taken_names_but_allows_case_changes() {
    let t = TempDir::new("rename");
    let v = t.vault();
    let a = t.file("a.md", "A");
    t.file("b.md", "B");
    assert!(rename(&v, &a, "b.md").is_err());
    assert_eq!(fs::read_to_string(t.0.join("b.md")).unwrap(), "B");
    let up = rename(&v, &a, "A.md").unwrap();
    assert_eq!(names(&list_dir(&t.0).unwrap()), ["A.md", "b.md"]);
    let moved = rename(&v, &up, "c.txt").unwrap();
    assert_eq!(fs::read_to_string(moved).unwrap(), "A");
    assert!(rename(&v, &t.0.join("c.txt"), "..\\escape.md").is_err());
    assert!(rename(&v, &t.0, "x").is_err(), "the Vault folder itself is not renamed");
}

#[test]
fn copies_get_free_names() {
    let t = TempDir::new("copy");
    let v = t.vault();
    let p = t.file("Procedures.md", "text");
    let c1 = copy(&v, &p, &t.0).unwrap();
    let c2 = copy(&v, &p, &t.0).unwrap();
    assert_eq!(name_of(Path::new(&c1.path)), "Procedures copy.md");
    assert_eq!(name_of(Path::new(&c2.path)), "Procedures copy 2.md");
    assert_eq!(c1.outcome, "copied");
    let other = create_folder(&v, &t.0, "Other").unwrap();
    assert_eq!(name_of(Path::new(&copy(&v, &p, &other).unwrap().path)), "Procedures.md");
    assert_eq!(name_of(Path::new(&copy(&v, &p, &other).unwrap().path)), "Procedures copy.md");
}

#[test]
fn folder_copy_is_recursive_exact_and_cannot_nest_in_itself() {
    let t = TempDir::new("copydir");
    let v = t.vault();
    t.file("Work/a.md", "A");
    t.file("Work/deep/b.md", "B");
    fs::create_dir_all(t.0.join("Work/empty/inner")).unwrap();
    let work = t.0.join("Work");
    let r = copy(&v, &work, &t.0).unwrap();
    assert_eq!(name_of(Path::new(&r.path)), "Work copy");
    assert_eq!(tree(Path::new(&r.path)), tree(&work), "same names, kinds and bytes, empty folders included");
    assert!(copy(&v, &work, &work.join("deep")).is_err());
    assert!(copy(&v, &work, &work).is_err());
    assert!(no_staging_left(&t.0));
}

#[test]
fn a_copy_that_does_not_match_is_discarded() {
    let t = TempDir::new("copybad");
    let v = t.vault();
    t.file("Work/a.md", "A");
    set_faults("copy-corrupt");
    let e = copy(&v, &t.0.join("Work"), &t.0).unwrap_err();
    assert!(e.contains("did not match"), "{e}");
    assert!(no_staging_left(&t.0));
    assert!(!t.0.join("Work copy").exists());
}

#[test]
fn a_copy_notices_a_same_size_change_to_the_source() {
    let t = TempDir::new("copywrite");
    let v = t.vault();
    t.file("Work/a.md", "AAAA");
    set_faults("source-write");
    let e = copy(&v, &t.0.join("Work"), &t.0).unwrap_err();
    assert!(e.contains("did not match"), "{e}");
    assert!(no_staging_left(&t.0));
}

#[test]
fn move_checks_targets() {
    let t = TempDir::new("move");
    let v = t.vault();
    let a = t.file("a.md", "A");
    let dest = create_folder(&v, &t.0, "Dest").unwrap();
    t.file("Dest/a.md", "other");
    assert_eq!(move_to(&v, &a, &dest, false).unwrap_err(), "EXISTS:a.md");
    assert_eq!(fs::read_to_string(dest.join("a.md")).unwrap(), "other");
    let r = move_to(&v, &a, &dest, true).unwrap();
    assert_eq!((name_of(Path::new(&r.path)).as_str(), r.outcome), ("a copy.md", "moved"));
    assert!(!a.exists());
    assert!(move_to(&v, Path::new(&r.path), &dest, false).unwrap_err().contains("already in that folder"));
    let sub = t.file("Dest/Sub/x.md", "x").parent().unwrap().to_path_buf();
    assert!(move_to(&v, &dest, &sub, false).unwrap_err().contains("into itself"));
    assert!(move_to(&v, &dest, &dest, false).is_err());
    assert!(move_to(&v, &t.0, &sub, false).is_err(), "the Vault folder itself is not moved");
    let r = move_to(&v, &sub, &t.0, false).unwrap();
    assert_eq!(fs::read_to_string(Path::new(&r.path).join("x.md")).unwrap(), "x");
}

/// A source tree with nested folders, an empty folder, a read-only file and a hidden file.
fn sample(t: &TempDir) -> PathBuf {
    t.file("Proj/a.md", "alpha");
    t.file("Proj/deep/b.md", &"b".repeat(200_000));
    fs::create_dir_all(t.0.join("Proj/empty")).unwrap();
    let ro = t.file("Proj/ro.md", "read only");
    let mut perm = fs::metadata(&ro).unwrap().permissions();
    perm.set_readonly(true);
    fs::set_permissions(&ro, perm).unwrap();
    let hid = t.file("Proj/hidden.md", "hidden");
    unsafe { win::SetFileAttributesW(wide(hid.as_os_str()).as_ptr(), FILE_ATTRIBUTE_HIDDEN) };
    t.0.join("Proj")
}

#[test]
fn cross_drive_move_is_exact_then_removes_the_original() {
    let t = TempDir::new("xmove");
    let Some(d) = TempDir::other_drive("xmove-dest") else { return };
    let v = t.vault();
    let src = sample(&t);
    let before = tree(&src);
    let r = move_to(&v, &src, &d.0, false).unwrap();
    assert_eq!(r.outcome, "moved", "{r:?}");
    assert!(!src.exists());
    assert_eq!(tree(Path::new(&r.path)), before);
    let attrs = fs::metadata(Path::new(&r.path).join("ro.md")).unwrap().file_attributes();
    assert!(attrs & FILE_ATTRIBUTE_READONLY != 0, "read-only kept");
    let attrs = fs::metadata(Path::new(&r.path).join("hidden.md")).unwrap().file_attributes();
    assert!(attrs & FILE_ATTRIBUTE_HIDDEN != 0, "hidden kept");
    assert!(no_staging_left(&d.0));
}

#[test]
fn cross_drive_move_of_a_single_file() {
    let t = TempDir::new("xmovefile");
    let Some(d) = TempDir::other_drive("xmovefile-dest") else { return };
    let v = t.vault();
    let f = t.file("one.md", "just one");
    let r = move_to(&v, &f, &d.0, false).unwrap();
    assert_eq!(r.outcome, "moved");
    assert!(!f.exists());
    assert_eq!(fs::read_to_string(&r.path).unwrap(), "just one");
}

#[test]
fn cross_drive_move_refuses_a_file_in_use_and_changes_nothing() {
    // The P1 bug: v2.1.2 copied, failed to remove the locked file, and still said "moved".
    let t = TempDir::new("xmovelocked");
    let Some(d) = TempDir::other_drive("xmovelocked-dest") else { return };
    let v = t.vault();
    let src = sample(&t);
    let before = tree(&src);
    let _held = fs::OpenOptions::new().read(true).share_mode(win::SHARE_READ | win::SHARE_WRITE).open(src.join("a.md")).unwrap();
    let e = move_to(&v, &src, &d.0, false).unwrap_err();
    assert!(e.contains("Nothing was moved"), "{e}");
    assert_eq!(tree(&src), before);
    assert!(fs::read_dir(&d.0).unwrap().next().is_none(), "nothing written at the destination");
}

#[test]
fn cross_drive_move_failures_leave_everything_as_it_was() {
    let t = TempDir::new("xmovefail");
    let Some(d) = TempDir::other_drive("xmovefail-dest") else { return };
    let v = t.vault();
    let src = sample(&t);
    let before = tree(&src);
    for f in ["copy-corrupt", "source-add"] {
        set_faults(f);
        let e = move_to(&v, &src, &d.0, false).unwrap_err();
        assert!(e.contains("Nothing was"), "{f}: {e}");
        let _ = fs::remove_file(src.join("added during move.md"));
        assert_eq!(tree(&src), before, "{f}");
        assert!(fs::read_dir(&d.0).unwrap().next().is_none(), "{f}: nothing left at the destination");
    }
    // A name taken at the last moment: refused, nothing replaced.
    set_faults("place-taken");
    assert_eq!(move_to(&v, &src, &d.0, false).unwrap_err(), "EXISTS:Proj");
    assert_eq!(fs::read_to_string(d.0.join("Proj")).unwrap(), "simulated");
    assert_eq!(tree(&src), before);
    assert!(no_staging_left(&d.0));
}

#[test]
fn cross_drive_move_holds_the_source_against_same_size_writes() {
    let t = TempDir::new("xmovewrite");
    let Some(d) = TempDir::other_drive("xmovewrite-dest") else { return };
    let v = t.vault();
    let src = sample(&t);
    let before = tree(&src);
    set_faults("source-write");
    let r = move_to(&v, &src, &d.0, false).unwrap();
    assert_eq!(r.outcome, "moved");
    assert_eq!(tree(Path::new(&r.path)), before, "the write was refused while the move held the file");
}

#[test]
fn cross_drive_move_reports_copied_and_partial_honestly() {
    let t = TempDir::new("xmovepartial");
    let Some(d) = TempDir::other_drive("xmovepartial-dest") else { return };
    let v = t.vault();
    let src = sample(&t);
    let before = tree(&src);
    set_faults("remove-fail-after=0");
    let r = move_to(&v, &src, &d.0, false).unwrap();
    assert_eq!(r.outcome, "copied", "{r:?}");
    assert!(r.warning.is_some());
    assert_eq!(tree(&src), before, "original untouched");
    assert_eq!(tree(Path::new(&r.path)), before, "complete copy");
    remove_stage(Path::new(&r.path));

    set_faults("remove-fail-after=2");
    let r = move_to(&v, &src, &d.0, false).unwrap();
    assert_eq!(r.outcome, "partial", "{r:?}");
    assert!(r.left > 0 && r.warning.as_deref().unwrap().contains("could not be removed"));
    assert!(src.exists());
    assert_eq!(tree(Path::new(&r.path)), before, "complete copy");
}

#[test]
fn cross_drive_move_refuses_what_it_cannot_carry_exactly() {
    let t = TempDir::new("xmoveexact");
    let Some(d) = TempDir::other_drive("xmoveexact-dest") else { return };
    let v = t.vault();
    // A link inside.
    t.file("WithLink/a.md", "a");
    let target = t.file("Elsewhere/x.md", "x").parent().unwrap().to_path_buf();
    junction(&t.0.join("WithLink/jn"), &target);
    let e = move_to(&v, &t.0.join("WithLink"), &d.0, false).unwrap_err();
    assert!(e.contains("link"), "{e}");
    assert!(t.0.join("WithLink/a.md").exists() && target.join("x.md").exists());
    // An alternate data stream.
    let f = t.file("Streams/a.md", "a");
    fs::write(format!("{}:Zone.Identifier", f.display()), "[ZoneTransfer]\r\nZoneId=3").unwrap();
    let e = move_to(&v, &t.0.join("Streams"), &d.0, false).unwrap_err();
    assert!(e.contains("alternate data stream"), "{e}");
    // A hard link.
    let hl = t.file("Hard/a.md", "a");
    fs::hard_link(&hl, t.0.join("Hard/b.md")).unwrap();
    let e = move_to(&v, &t.0.join("Hard"), &d.0, false).unwrap_err();
    assert!(e.contains("hard links"), "{e}");
    assert!(fs::read_dir(&d.0).unwrap().next().is_none());
    // A copy of the folder with a stream works, and says the stream was left out.
    let r = copy(&v, &t.0.join("Streams"), &t.0).unwrap();
    assert_eq!((r.outcome, r.streams), ("copied", 1));
}

#[test]
fn links_are_shown_but_never_followed() {
    let t = TempDir::new("links");
    let outside = TempDir::new("links-outside");
    outside.file("secret.md", "needle outside");
    outside.file("props.md", "---\ntags: [secret]\n---\nneedle\n");
    t.file("Notes/in.md", "needle inside");
    t.file("Notes/inprops.md", "---\ntags: [secret]\n---\nbody\n");
    junction(&t.0.join("Notes/Out"), &outside.0);
    let v = t.vault();
    // Listed as a link.
    let l = list_in(&v, &t.0.join("Notes")).unwrap();
    let e = l.entries.iter().find(|e| e.name == "Out").unwrap();
    assert!(e.link && e.dir);
    // Not listable, not a destination, not a search scope, not searched through.
    assert_eq!(list_in(&v, &t.0.join("Notes/Out")).unwrap_err(), LINK_MSG);
    assert!(create_note(&v, &t.0.join("Notes/Out"), "x").is_err());
    assert!(copy(&v, &t.0.join("Notes/in.md"), &t.0.join("Notes/Out")).unwrap_err().contains("Links"));
    assert!(move_to(&v, &t.0.join("Notes/in.md"), &t.0.join("Notes/Out"), false).unwrap_err().contains("Links"));
    let (_, d) = run_search(&v, &t.0.join("Notes/Out"), "needle", true);
    assert_eq!(d.error.as_deref(), Some(LINK_MSG));
    let (hits, d) = run_search(&v, &t.0, "needle", true);
    assert_eq!(hits.iter().map(|h| h.name.as_str()).collect::<Vec<_>>(), ["in.md"]);
    assert_eq!(d.links, 1);
    // Property queries don't go through the link either (Names and Contents), and can't start there.
    for contents in [false, true] {
        let (hits, d) = run_search(&v, &t.0, "tags:secret", contents);
        assert_eq!(hits.iter().map(|h| h.name.as_str()).collect::<Vec<_>>(), ["inprops.md"], "{d:?}");
        assert!(d.props && d.links == 1, "{d:?}");
    }
    let (_, d) = run_search(&v, &t.0.join("Notes/Out"), "tags:secret", false);
    assert_eq!(d.error.as_deref(), Some(LINK_MSG));
    // Paths through the link are refused as well.
    assert!(rename(&v, &t.0.join("Notes/Out/secret.md"), "y.md").is_err());
    assert!(delete(&v, &t.0.join("Notes/Out/secret.md"), true, 0).is_err());
    assert!(outside.0.join("secret.md").exists());
    assert_eq!(kind_of(Some(&v), &t.0.join("Notes/Out/secret.md")), Some("link"));
    assert_eq!(kind_of(Some(&v), &t.0.join("Notes/Out")), Some("link"));
    assert_eq!(kind_of(Some(&v), &t.0.join("Notes/in.md")), Some("file"));
    // A copy of the folder leaves the link out and says so.
    let r = copy(&v, &t.0.join("Notes"), &t.0).unwrap();
    assert_eq!(r.skipped, 1);
    assert!(!Path::new(&r.path).join("Out").exists());
    // Renaming the link renames only the link; deleting it removes only the link.
    let renamed = rename(&v, &t.0.join("Notes/Out"), "Out2").unwrap();
    assert_eq!(delete(&v, &renamed, false, 0).unwrap(), "unlinked");
    assert!(!renamed.exists());
    assert_eq!(fs::read_to_string(outside.0.join("secret.md")).unwrap(), "needle outside");
}

#[test]
fn a_linked_vault_folder_is_refused() {
    let real = TempDir::new("linkroot-real");
    let holder = TempDir::new("linkroot");
    let link = holder.0.join("Vault");
    junction(&link, &real.0);
    let e = Vault::open(&link).err().unwrap();
    assert!(e.starts_with("LINKROOT:"), "{e}");
    assert_eq!(kind_of(None, &link), Some("link"));
}

#[test]
fn a_folder_swapped_for_a_link_is_caught() {
    // Path replacement between check and use: the real path no longer matches.
    let t = TempDir::new("swap");
    let outside = TempDir::new("swap-outside");
    outside.file("o.md", "o");
    fs::create_dir(t.0.join("Sub")).unwrap();
    let v = t.vault();
    assert!(list_in(&v, &t.0.join("Sub")).is_ok());
    fs::remove_dir(t.0.join("Sub")).unwrap();
    junction(&t.0.join("Sub"), &outside.0);
    assert_eq!(list_in(&v, &t.0.join("Sub")).unwrap_err(), LINK_MSG);
    // And while a folder is held by a command, it can't be swapped.
    fs::remove_dir(t.0.join("Sub")).unwrap();
    fs::create_dir(t.0.join("Sub")).unwrap();
    let pin = v.pin_dir(&t.0.join("Sub")).unwrap();
    assert!(fs::rename(t.0.join("Sub"), t.0.join("Sub2")).is_err(), "held folder can't be renamed away");
    drop(pin);
}

#[test]
fn property_search_ends_on_a_junction_loop() {
    // S08: a junction back to the Vault folder and one to its own parent folder.
    let t = TempDir::new("proploop");
    t.file("Notes/a.md", "---\ntags: [x]\n---\nbody\n");
    t.file("Notes/Deep/b.md", "---\ntags: [x]\n---\nbody\n");
    junction(&t.0.join("Notes/Deep/Up"), &t.0);
    junction(&t.0.join("Notes/Self"), &t.0.join("Notes"));
    let v = t.vault();
    for contents in [false, true] {
        let (hits, d) = run_search(&v, &t.0, "tags:x", contents);
        let mut got: Vec<_> = hits.iter().map(|h| h.name.as_str()).collect();
        got.sort();
        assert_eq!(got, ["a.md", "b.md"], "each note once: {d:?}");
        assert!(d.links == 2 && !d.truncated && !d.cancelled && d.errors == 0, "{d:?}");
        assert!(hits.iter().all(|h| !h.link && !h.path.contains("\\Up\\") && !h.path.contains("\\Self\\")));
    }
    for scope in ["Notes/Self", "Notes/Deep/Up", "Notes/Deep/Up/Notes"] {
        let (hits, d) = run_search(&v, &t.0.join(scope), "tags:x", false);
        assert!(hits.is_empty() && d.error.as_deref() == Some(LINK_MSG), "{scope}: {d:?}");
    }
}

#[test]
fn property_search_catches_a_folder_swapped_before_the_read() {
    // S08: the note's folder is replaced by a junction to outside after the walk listed it and
    // before the note is read (the read is held back by the test-only "search-delay" fault).
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("propswap");
    let outside = TempDir::new("propswap-out");
    outside.file("a.md", "---\ntags: [x]\n---\nsecret outside\n");
    t.file("Notes/a.md", "---\ntags: [y]\n---\ninside\n");
    let v = t.vault();
    for (contents, q) in [(false, "tags:x"), (true, "tags:x secret")] {
        let _ = fs::remove_dir(t.0.join("Notes")); // the junction from the previous round
        if t.0.join("Notes-moved").exists() {
            fs::rename(t.0.join("Notes-moved"), t.0.join("Notes")).unwrap();
        }
        // The junction is made beforehand under another name (mklink is slow to start), so the swap
        // itself is two renames, done long before the held-back read.
        let staged = TempDir::new("propswap-stage");
        junction(&staged.0.join("J"), &outside.0);
        set_faults("search-delay=2000");
        let root = t.0.clone();
        let j = staged.0.join("J");
        let swapper = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            fs::rename(root.join("Notes"), root.join("Notes-moved")).unwrap();
            fs::rename(&j, root.join("Notes")).unwrap();
        });
        let (hits, d) = run_search(&v, &t.0, q, contents);
        swapper.join().unwrap();
        set_faults("");
        assert!(t.0.join("Notes-moved/a.md").exists() && link_kind(&t.0.join("Notes")).unwrap(), "the swap happened");
        assert!(hits.is_empty(), "nothing from outside: {hits:?}");
        assert!(d.searched == 1 && d.links == 1 && d.errors == 0, "counted as a link: {d:?}");
        // Without the delay, the walk now sees the link and does not enter it; the moved real
        // folder (tags: y) is still searched.
        let (hits, d) = run_search(&v, &t.0, q, contents);
        assert!(hits.is_empty() && d.links == 1 && d.searched == 1, "{d:?}");
    }
    // The checked note reader refuses the swapped path too.
    assert_eq!(wikilink::read_note(&v, &t.0.join("Notes/a.md"), 1 << 20).unwrap_err(), LINK_MSG);
}

#[test]
fn property_search_does_not_follow_a_file_symlink() {
    // S08: a file symbolic link inside the Vault to a note outside. Creating one needs Developer
    // Mode or admin rights; without them this test says so and checks nothing.
    let t = TempDir::new("propsym");
    let outside = TempDir::new("propsym-out");
    let target = outside.file("o.md", "---\ntags: [x]\n---\nsecret\n");
    t.file("in.md", "---\ntags: [x]\n---\nbody\n");
    if let Err(e) = std::os::windows::fs::symlink_file(&target, t.0.join("link.md")) {
        eprintln!("S08 file symlink test NOT RUN: could not create a symbolic link ({e})");
        return;
    }
    let v = t.vault();
    for (contents, q) in [(false, "tags:x"), (true, "tags:x secret")] {
        let (hits, d) = run_search(&v, &t.0, q, contents);
        assert!(hits.iter().all(|h| h.name != "link.md"), "{hits:?}");
        assert_eq!(d.links, 1, "{d:?}");
    }
}

/* ---- opening a file from the tree or from search (vault::read_file, Pack 5 open-after-swap) ---- */

#[test]
fn open_file_reads_supported_types_through_the_handle() {
    let t = TempDir::new("openfile");
    let mut u16 = vec![0xFF, 0xFE];
    for u in "UTF-16 note".encode_utf16() {
        u16.extend_from_slice(&u.to_le_bytes());
    }
    fs::create_dir_all(t.0.join("Notes")).unwrap();
    fs::write(t.0.join("Notes/u16.txt"), &u16).unwrap();
    let files = [("Notes/a.md", "# A\nbody\n"), ("Notes/b.txt", "plain"), ("Notes/c.json", "{\"k\":1}"), ("Notes/d.csv", "a,b\n1,2"), ("Notes/e.ini", "[s]\nk=v")];
    for (rel, text) in files {
        t.file(rel, text);
    }
    let v = t.vault();
    for (rel, text) in files {
        let p = t.0.join(rel);
        let o = read_file(&v, None, &p, 1 << 20).unwrap();
        assert_eq!(o.bytes, text.as_bytes(), "{rel}");
        let m = fs::metadata(&p).unwrap();
        let mt = m.modified().unwrap().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        assert_eq!((o.mtime, o.size), (mt, m.len()), "{rel}: same time and size as the save check uses");
    }
    assert_eq!(read_file(&v, None, &t.0.join("Notes/u16.txt"), 1 << 20).unwrap().bytes, u16, "bytes as stored: decoding is the caller's");
    // Same path in other letter case and with forward slashes.
    assert_eq!(read_file(&v, None, &t.0.join("NOTES/A.MD"), 1 << 20).unwrap().bytes, b"# A\nbody\n");
    let fwd = PathBuf::from(t.0.to_string_lossy().replace('\\', "/") + "/Notes/b.txt");
    assert_eq!(read_file(&v, None, &fwd, 1 << 20).unwrap().bytes, b"plain");
    // Refusals.
    assert_eq!(read_file(&v, None, &t.0.join("Notes/gone.md"), 1 << 20).unwrap_err(), "It no longer exists.");
    assert_eq!(read_file(&v, None, &t.0.join("Notes"), 1 << 20).unwrap_err(), "That is a folder, not a file");
    assert_eq!(read_file(&v, None, &t.0, 1 << 20).unwrap_err(), OUTSIDE_MSG);
    assert_eq!(read_file(&v, None, &t.0.join("Notes/../Notes/a.md"), 1 << 20).unwrap_err(), OUTSIDE_MSG);
    let outside = TempDir::new("openfile-out");
    let o = outside.file("x.md", "OUTSIDE SECRET");
    assert_eq!(read_file(&v, None, &o, 1 << 20).unwrap_err(), OUTSIDE_MSG);
    assert_eq!(read_file(&v, None, &t.0.join("Notes/a.md"), 4).unwrap_err(), "File is too large to open (over 100 MB)");
}

#[test]
fn open_file_stays_inside_the_searched_folder() {
    let t = TempDir::new("openscope");
    t.file("Notes/a.md", "in scope");
    t.file("Notes/Sub/b.md", "deeper, in scope");
    t.file("Other/c.md", "out of scope");
    let outside = TempDir::new("openscope-out");
    let v = t.vault();
    let scope = t.0.join("Notes");
    assert_eq!(read_file(&v, Some(&scope), &t.0.join("Notes/a.md"), 1 << 20).unwrap().bytes, b"in scope");
    assert_eq!(read_file(&v, Some(&scope), &t.0.join("notes/sub/B.md"), 1 << 20).unwrap().bytes, b"deeper, in scope");
    assert_eq!(read_file(&v, Some(&t.0), &t.0.join("Other/c.md"), 1 << 20).unwrap().bytes, b"out of scope", "Vault-wide search");
    assert_eq!(read_file(&v, Some(&scope), &t.0.join("Other/c.md"), 1 << 20).unwrap_err(), SCOPE_MSG);
    assert_eq!(read_file(&v, Some(&scope), &scope, 1 << 20).unwrap_err(), SCOPE_MSG);
    assert_eq!(read_file(&v, Some(&outside.0), &t.0.join("Notes/a.md"), 1 << 20).unwrap_err(), SCOPE_MSG);
    // A search folder reached through a junction is never read through.
    junction(&t.0.join("Link"), &t.0.join("Notes"));
    assert_eq!(read_file(&v, Some(&t.0.join("Link")), &t.0.join("Link/a.md"), 1 << 20).unwrap_err(), LINK_MSG);
}

#[test]
fn open_file_refuses_a_folder_swapped_for_a_junction() {
    // The Pack 5 finding: a search result or tree row for Notes/a.md, then Notes is moved away and
    // a junction to a folder outside the Vault takes its name. Opening the same path must not read
    // the outside file, whatever scope the open came with.
    let t = TempDir::new("openswap");
    let outside = TempDir::new("openswap-out");
    outside.file("a.md", "OUTSIDE SECRET");
    let p = t.file("Notes/a.md", "inside note");
    let v = t.vault();
    assert_eq!(read_file(&v, None, &p, 1 << 20).unwrap().bytes, b"inside note", "before the swap");
    fs::rename(t.0.join("Notes"), t.0.join("Notes-moved")).unwrap();
    junction(&t.0.join("Notes"), &outside.0);
    assert_eq!(fs::read(&p).unwrap(), b"OUTSIDE SECRET", "the general reader would follow the junction");
    for scope in [None, Some(t.0.clone()), Some(t.0.join("Notes"))] {
        let e = read_file(&v, scope.as_deref(), &p, 1 << 20).err();
        assert_eq!(e.as_deref(), Some(LINK_MSG), "scope {scope:?}");
    }
    // The checked wiki-link reader agrees, and the real note is still readable where it went.
    assert_eq!(wikilink::read_note(&v, &p, 1 << 20).unwrap_err(), LINK_MSG);
    assert_eq!(read_file(&v, None, &t.0.join("Notes-moved/a.md"), 1 << 20).unwrap().bytes, b"inside note");
    // A junction whose target is gone: nothing to read, reported as missing (as wiki links do).
    fs::remove_dir(t.0.join("Notes")).unwrap();
    junction(&t.0.join("Notes"), &t.0.join("Nowhere"));
    assert_eq!(read_file(&v, None, &p, 1 << 20).unwrap_err(), "It no longer exists.");
    fs::remove_dir(t.0.join("Notes")).unwrap();
}

#[test]
fn open_file_holds_its_folder_while_reading() {
    // Simulated ("open-swap" fault): after the check, the note's folder is renamed so a junction
    // could take its place. The held handle must make that rename fail, and the read returns the
    // checked file.
    let t = TempDir::new("openhold");
    let p = t.file("Notes/a.md", "inside note");
    let v = t.vault();
    set_faults("open-swap");
    let r = read_file(&v, None, &p, 1 << 20);
    set_faults("");
    assert_eq!(r.unwrap().bytes, b"inside note");
    assert!(t.0.join("Notes/a.md").exists() && !t.0.join("Notes-swapped").exists(), "the folder could not be moved while held");
    // Once the handle is closed the folder can be moved again (the fault really tried).
    fs::rename(t.0.join("Notes"), t.0.join("Notes-swapped")).unwrap();
}

#[test]
fn search_finds_names_and_lines() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("search");
    t.file("Work/Meetings.md", "first line\nThe Quick brown fox\r\nnothing\nquick again");
    t.file("Personal/quicklist.txt", "milk");
    // A real binary file (PNG signature) is skipped; readable text with a stray NUL is searched.
    fs::write(t.0.join("bin.md"), b"\x89PNG\r\n\x1A\nbinary quick").unwrap();
    t.file("nul.md", "has\0a quick note");
    let mut u16 = vec![0xFF, 0xFE];
    for u in "line one\nQUICK in UTF-16".encode_utf16() {
        u16.extend_from_slice(&u.to_le_bytes());
    }
    fs::write(t.0.join("utf16.txt"), u16).unwrap();
    let v = t.vault();
    let (h, d) = run_search(&v, &t.0, "QUICK", false);
    assert_eq!(h.iter().map(|x| x.name.as_str()).collect::<Vec<_>>(), ["quicklist.txt"]);
    assert!(!d.cancelled && !d.truncated);
    let (mut hits, d) = run_search(&v, &t.0, "quick", true);
    assert_eq!(d.not_text, 1);
    hits.sort_by(|a, b| a.name.cmp(&b.name));
    assert_eq!(hits.iter().map(|h| h.name.as_str()).collect::<Vec<_>>(), ["Meetings.md", "nul.md", "utf16.txt"]);
    let m = &hits[0];
    assert_eq!(m.count, 2);
    assert_eq!((m.lines[0].line, m.lines[0].col), (2, 4));
    assert_eq!((m.lines[0].before.as_str(), m.lines[0].hit.as_str(), m.lines[0].after.as_str()), ("The ", "Quick", " brown fox"));
    assert_eq!(hits[1].lines[0].line, 1);
    assert_eq!(hits[2].lines[0].line, 2);
    let (scoped, _) = run_search(&v, &t.0.join("Personal"), "quick", true);
    assert!(scoped.is_empty());
}

#[test]
fn search_says_why_it_is_incomplete() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("searchlimits");
    for i in 0..6 {
        t.file(&format!("n{i}.md"), "needle");
    }
    t.file("big.md", &format!("{}needle", "x".repeat(5000)));
    let v = t.vault();
    set_faults("limit-list=4");
    let (_, d) = run_search(&v, &t.0, "nothing-matches", true);
    assert!(d.truncated && d.dir_limited == 1, "{d:?}");
    set_faults("limit-visit=3");
    let (_, d) = run_search(&v, &t.0, "nothing-matches", false);
    assert!(d.truncated && d.visit_limited, "{d:?}");
    set_faults("limit-files=2");
    let (h, d) = run_search(&v, &t.0, "needle", true);
    assert!(h.len() == 2 && d.result_limited && d.truncated, "{d:?}");
    set_faults("limit-file-bytes=1000");
    let (h, d) = run_search(&v, &t.0, "needle", true);
    assert_eq!((h.len(), d.too_big), (6, 1), "{d:?}");
    set_faults("");
    let (h, d) = run_search(&v, &t.0, "needle", true);
    assert_eq!(h.len(), 7);
    assert!(!d.truncated && d.too_big == 0 && d.errors == 0);
}

fn sorted_names(h: &[SearchHit]) -> Vec<String> {
    let mut n: Vec<String> = h.iter().map(|x| x.name.clone()).collect();
    n.sort();
    n
}

#[test]
fn property_queries_match_saved_markdown_properties_only() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("props");
    t.file("Car/brakes.md", "---\ntype: guide\ntags:\n  - Handbrake\n  - car\n---\nCheck the handbrake cable.\nhandbrake again\n");
    t.file("Car/brakes-crlf.markdown", "---\r\nType: Guide\r\ntags: [handbrake]\r\n---\r\n\r\nthe handbrake\r\n");
    t.file("Car/notes.md", "tags: handbrake\nno Properties here, only text\n");
    t.file("Car/other.md", "---\ntype: note\ntags: [handbrake-cable]\n---\nhandbrake\n");
    t.file("Car/handbrake.txt", "---\ntags: [handbrake]\n---\n"); // not Markdown
    t.file("Car/broken.md", "---\ntags: [handbrake\n---\nhandbrake\n");
    t.file("Car/unclosed.md", "---\ntags: [handbrake]\nhandbrake\n");
    t.file("Car/handbrake folder/x.txt", "x");
    let bom = [&b"\xEF\xBB\xBF"[..], b"---\ntags: handbrake\n---\nbody\n"].concat();
    fs::write(t.0.join("Car/bom.md"), bom).unwrap();
    let v = t.vault();

    // Names: a whole tag (case-insensitive), never "handbrake-cable", never raw text or folders.
    let (h, d) = run_search(&v, &t.0, "tags:handbrake", false);
    assert_eq!(sorted_names(&h), ["bom.md", "brakes-crlf.markdown", "brakes.md"], "{d:?}");
    assert!(d.props && !d.truncated && h.iter().all(|x| x.lines.is_empty()), "{d:?}");
    assert_eq!(d.meta_invalid, 2, "{d:?}");
    assert!(d.meta_first.as_deref().is_some_and(|m| m.contains("broken.md") || m.contains("unclosed.md")), "{d:?}");

    // AND across filters; keys and values ignore case.
    let (h, _) = run_search(&v, &t.0, "TAGS:handbrake type:GUIDE", false);
    assert_eq!(sorted_names(&h), ["brakes-crlf.markdown", "brakes.md"]);
    let (h, _) = run_search(&v, &t.0, "tags:handbrake type:note", false);
    assert!(h.is_empty());

    // Names with a phrase: the phrase must be in the file name.
    let (h, _) = run_search(&v, &t.0, "tags:handbrake crlf", false);
    assert_eq!(sorted_names(&h), ["brakes-crlf.markdown"]);

    // Contents with a phrase: lines from the body only, numbered as in the file.
    let (mut h, _) = run_search(&v, &t.0, "tags:handbrake handbrake", true);
    h.sort_by(|a, b| a.name.cmp(&b.name));
    assert_eq!(h.iter().map(|x| x.name.as_str()).collect::<Vec<_>>(), ["brakes-crlf.markdown", "brakes.md"]);
    assert_eq!(h[0].lines.iter().map(|l| l.line).collect::<Vec<_>>(), [6]);
    assert_eq!((h[1].count, h[1].lines[0].line, h[1].lines[1].line), (2, 7, 8));
    // Contents without a phrase: the notes, no lines.
    let (h, _) = run_search(&v, &t.0, "type:guide", true);
    assert_eq!(sorted_names(&h), ["brakes-crlf.markdown", "brakes.md"]);
    assert!(h.iter().all(|x| x.lines.is_empty()));

    // Plain queries are unchanged: a literal search that finds the text in notes.md too.
    for q in ["\"tags: handbrake\"", "tags\\: handbrake"] {
        let (h, d) = run_search(&v, &t.0, q, true);
        assert!(!d.props && h.iter().any(|x| x.name == "notes.md"), "{q} {d:?}");
    }
    let (h, d) = run_search(&v, &t.0, "brake pads", true);
    assert!(!d.props && !d.query_error && h.is_empty(), "{d:?}");
    // "key: value" with a space is not a filter and not silently a text search: it says how to write it.
    let (h, d) = run_search(&v, &t.0, "tags: handbrake", true);
    assert!(h.is_empty() && d.query_error, "{d:?}");
    let (h, d) = run_search(&v, &t.0, "\"tags:handbrake\"", true);
    assert!(!d.props && h.is_empty(), "{d:?}");

    // A bad query searches nothing and says why.
    let (h, d) = run_search(&v, &t.0, "tags:", true);
    assert!(h.is_empty() && d.query_error && d.error.is_some() && d.searched == 0, "{d:?}");
}

#[test]
fn property_search_has_aggregate_limits() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("propslimits");
    for i in 0..5 {
        t.file(&format!("n{i}.md"), "---\ntags: [x]\n---\nbody\n");
    }
    let v = t.vault();
    set_faults("limit-prop-bytes=60");
    let (h, d) = run_search(&v, &t.0, "tags:x", false);
    assert!(d.truncated && d.prop_stop.as_deref() == Some("bytes") && h.len() < 5, "{d:?}");
    set_faults("limit-prop-ms=0");
    let (_, d) = run_search(&v, &t.0, "tags:x", false);
    assert!(d.truncated && d.prop_stop.as_deref() == Some("time"), "{d:?}");
    set_faults("");
    let (h, d) = run_search(&v, &t.0, "tags:x", false);
    assert!(h.len() == 5 && !d.truncated && d.prop_stop.is_none(), "{d:?}");
}

#[test]
fn a_cancelled_search_stops() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let t = TempDir::new("cancel");
    for i in 0..50 {
        t.file(&format!("d{i}/n.md"), "needle");
    }
    let token = AtomicBool::new(true);
    let mut got = 0;
    let d = search(&t.vault(), &t.0, "needle", true, &token, limits(), &HiddenFolders::default(), |h| got += h.len());
    assert!(d.cancelled);
    assert_eq!(got, 0);
}

#[test]
fn a_new_search_cancels_older_ones_only() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let a = begin_search(101);
    let b = begin_search(102);
    assert!(a.load(Ordering::SeqCst) && !b.load(Ordering::SeqCst));
    cmd_vault_search_cancel(101); // a late cancel for the old one
    assert!(!b.load(Ordering::SeqCst), "the newest search keeps running");
    cmd_vault_search_cancel(102);
    assert!(b.load(Ordering::SeqCst));
    end_search(&a);
    end_search(&b);
}

#[test]
fn search_workers_are_bounded() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    cmd_vault_search_stats(true);
    let go = Arc::new(AtomicBool::new(false));
    let threads: Vec<_> = (0..5)
        .map(|_| {
            let go = go.clone();
            std::thread::spawn(move || {
                let never = AtomicBool::new(false);
                with_worker(&never, || {
                    while !go.load(Ordering::SeqCst) {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                })
            })
        })
        .collect();
    std::thread::sleep(Duration::from_millis(150));
    assert_eq!(cmd_vault_search_stats(false).0, MAX_SEARCH_WORKERS);
    go.store(true, Ordering::SeqCst);
    for t in threads {
        t.join().unwrap();
    }
    assert_eq!(cmd_vault_search_stats(false).1, MAX_SEARCH_WORKERS);
    // A waiting search that is cancelled gives up without running.
    let stop = AtomicBool::new(true);
    let (m, _) = &WORKERS;
    *m.lock().unwrap() += MAX_SEARCH_WORKERS;
    assert!(with_worker(&stop, || ()).is_none());
    *m.lock().unwrap() -= MAX_SEARCH_WORKERS;
}

#[test]
fn long_lines_keep_exact_utf16_columns() {
    let never = AtomicBool::new(false);
    let q = lower_chars("needle");
    let h = find_in_raw_line("😀 needle", &q, &never).ok().flatten().unwrap();
    assert_eq!(h.col, 3);
    // A match far into a very long line, across a chunk boundary, after surrogate pairs.
    for pad in [LINE_CHUNK - 3, LINE_CHUNK * 3 + 17] {
        let line = format!("{}{}NeEdLe tail", "😀".repeat(10), "x".repeat(pad));
        let h = find_in_raw_line(&line, &q, &never).ok().flatten().unwrap();
        assert_eq!(h.col, 20 + pad, "pad {pad}");
        assert_eq!(h.hit, "NeEdLe");
        assert!(h.before.starts_with('…') && h.after.starts_with(" tail"));
    }
    assert!(find_in_raw_line(&"x".repeat(LINE_CHUNK * 2), &q, &never).ok().flatten().is_none());
    let stop = AtomicBool::new(true);
    assert!(find_in_raw_line("needle", &q, &stop).is_err());
}

#[test]
fn recycle_bin_only_on_fixed_drives() {
    assert!(!has_recycle_bin(Path::new(r"\\server\share\notes")));
    assert!(!has_recycle_bin(Path::new(r"\\?\UNC\server\share\notes")));
    assert!(has_recycle_bin(&std::env::temp_dir()));
}

#[test]
fn rel_parts_only_accepts_plain_names_below_the_root() {
    let r = Path::new(r"C:\Vault");
    assert_eq!(rel_parts(r, Path::new(r"c:\vault\A\b.md")), Some(vec!["a".into(), "b.md".into()]));
    assert_eq!(rel_parts(r, Path::new(r"C:\Vault")), Some(vec![]));
    assert_eq!(rel_parts(r, Path::new(r"C:\Vault\..\x")), None);
    assert_eq!(rel_parts(r, Path::new(r"C:\Vaultx\y")), None);
    assert_eq!(rel_parts(r, Path::new(r"D:\Vault\y")), None);
    assert_eq!(key_of(r"\\?\UNC\srv\share\X\"), r"\\srv\share\x");
    assert_eq!(key_of(r"\\?\C:\Vault"), r"c:\vault");
}

/// Benchmark (run on purpose: `cargo test --release bench_search -- --ignored --nocapture`).
/// Builds ~8,500 entries and one large file under NOTEPADMD_BENCH_DIR (or target\bench) and times
/// a name search, a contents search, the first result and cancelling. `NOTEPADMD_BENCH_DELAY_MS`
/// adds a simulated per-file read delay, labelled in the output.
#[test]
#[ignore]
fn bench_search() {
    let _turn = SEARCH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let base = std::env::var_os("NOTEPADMD_BENCH_DIR").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target").join("bench"));
    let t = TempDir::under(&base, "bench");
    let mut n = 0;
    for a in 0..20 {
        for b in 0..20 {
            let d = t.0.join(format!("area {a}")).join(format!("topic {b}"));
            fs::create_dir_all(&d).unwrap();
            n += 1;
            for c in 0..20 {
                let body = if (a * 400 + b * 20 + c) % 97 == 0 { "some text\nthe NEEDLE is here\nmore" } else { "some ordinary text\nnothing to see\n" };
                fs::write(d.join(format!("note {c}.md")), body).unwrap();
                n += 1;
            }
        }
    }
    let big = format!("{}\nneedle at the end\n", "lorem ipsum dolor sit amet ".repeat(600_000)); // ~16 MB
    fs::write(t.0.join("big.md"), &big).unwrap();
    n += 1;
    let delay = std::env::var("NOTEPADMD_BENCH_DELAY_MS").ok();
    if let Some(ms) = &delay {
        set_faults(&format!("search-delay={ms}"));
    }
    let label = delay.as_ref().map(|d| format!(" [SIMULATED {d} ms per file read]")).unwrap_or_default();
    // n counts the 8,001 files and the 400 "topic" folders; the 20 "area" folders come on top.
    println!("fixture: {} entries (8001 files, 420 folders), big.md {} MB, on {}", n + 20, big.len() / 1_000_000, base.display());
    let v = t.vault();
    for contents in [false, true] {
        let token = AtomicBool::new(false);
        let start = Instant::now();
        let mut first = None;
        let mut hits = 0;
        let q = if contents { "needle" } else { "topic 7" };
        let d = search(&v, &t.0, q, contents, &token, limits(), &HiddenFolders::default(), |h| {
            first.get_or_insert(start.elapsed());
            hits += h.len();
        });
        println!(
            "{} \"{q}\"{label}: first result {:?}, total {:?}, {hits} hits, visited {}, searched {}, truncated {}",
            if contents { "contents" } else { "names" },
            first,
            start.elapsed(),
            d.visited,
            d.searched,
            d.truncated
        );
    }
    // Cancellation latency: cancel a contents search 50 ms in.
    let token = Arc::new(AtomicBool::new(false));
    let t2 = token.clone();
    let root = t.0.clone();
    let worker = std::thread::spawn(move || {
        let v = Vault::open(&root).unwrap();
        let d = search(&v, &root, "zzz-not-there", true, &t2, limits(), &HiddenFolders::default(), |_| {});
        (Instant::now(), d.cancelled)
    });
    std::thread::sleep(Duration::from_millis(50));
    let at = Instant::now();
    token.store(true, Ordering::SeqCst);
    let (end, cancelled) = worker.join().unwrap();
    println!("cancel{label}: stopped {:?} after the request (cancelled={cancelled})", end.duration_since(at));
    // Peak workers with 8 overlapping searches, each newer one cancelling the older ones.
    cmd_vault_search_stats(true);
    let hs: Vec<_> = (0..8u64)
        .map(|i| {
            let root = t.0.clone();
            let tok = begin_search(1000 + i);
            std::thread::spawn(move || {
                let v = Vault::open(&root).unwrap();
                with_worker(&tok, || search(&v, &root, "needle", true, &tok, limits(), &HiddenFolders::default(), |_| {}));
                end_search(&tok);
            })
        })
        .collect();
    for h in hs {
        h.join().unwrap();
    }
    println!("overlapping searches: peak workers {} (limit {MAX_SEARCH_WORKERS})", cmd_vault_search_stats(false).1);
}

/* ---------------- wiki links ---------------- */

mod wiki {
    use super::*;
    use crate::vault::wikilink::{read_note, resolve};

    fn res(v: &Vault, src: Option<&Path>, t: &str) -> crate::vault::wikilink::WikiResolution {
        resolve(v, src, t, Limits::default())
    }

    fn sample(t: &TempDir) -> PathBuf {
        t.file("Home.md", "# Home\n[[Plan]]");
        t.file("Projects/Plan.md", "# Plan\n## Steps\n## Steps\n");
        t.file("Projects/Sub/Deep.md", "deep");
        t.file("Projects/Twin.md", "a");
        t.file("Archive/Twin.md", "b");
        t.file("Archive/Old.markdown", "old");
        t.file("Notes/Café ünï 😀.md", "uni");
        t.file("Notes/log.txt", "log");
        t.file("Notes/Plan.v2.md", "dotted");
        t.0.join("Home.md")
    }

    #[test]
    fn plain_names_resolve_uniquely_or_say_why_not() {
        let t = TempDir::new("wl-basic");
        let home = sample(&t);
        let v = t.vault();
        let r = res(&v, Some(&home), "Plan");
        assert_eq!(r.status, "resolved", "{r:?}");
        assert!(r.path.unwrap().ends_with("Projects\\Plan.md"));
        // Case is ignored, the real name is returned.
        let r = res(&v, Some(&home), "pLAN");
        assert_eq!(r.status, "resolved");
        assert!(r.path.unwrap().ends_with("Projects\\Plan.md"), "real casing");
        // .markdown is tried after .md.
        assert_eq!(res(&v, Some(&home), "Old").status, "resolved");
        // Explicit extension, not doubled.
        assert!(res(&v, Some(&home), "Plan.md").path.unwrap().ends_with("Projects\\Plan.md"));
        // A dot that is not a text extension: .md is appended.
        assert!(res(&v, Some(&home), "Plan.v2").path.unwrap().ends_with("Notes\\Plan.v2.md"));
        // .txt only when written.
        assert_eq!(res(&v, Some(&home), "log").status, "missing");
        assert_eq!(res(&v, Some(&home), "log.txt").status, "resolved");
        // Non-ASCII names.
        assert_eq!(res(&v, Some(&home), "café ÜNÏ 😀").status, "resolved");
        // NFD spelling of the same name is a different name on NTFS: reported missing, not guessed.
        assert_eq!(res(&v, Some(&home), "Cafe\u{301} ünï 😀").status, "missing");
        // Duplicates: never chosen silently.
        let r = res(&v, Some(&home), "Twin");
        assert_eq!(r.status, "ambiguous");
        assert_eq!(r.candidates.len(), 2);
        assert!(r.candidates[0].contains("Archive") && r.candidates[1].contains("Projects"), "tree order: {:?}", r.candidates);
        assert!(r.path.is_none());
        // Same folder wins over a duplicate elsewhere.
        let twin_src = t.0.join("Projects/Plan.md");
        assert!(res(&v, Some(&twin_src), "Twin").path.unwrap().contains("Projects"));
        assert_eq!(res(&v, Some(&home), "Nope").status, "missing");
        // A folder is not a note.
        fs::create_dir_all(t.0.join("Folder.md")).unwrap();
        assert_eq!(res(&v, Some(&home), "Folder").status, "missing");
    }

    #[test]
    fn paths_headings_and_blocks() {
        let t = TempDir::new("wl-paths");
        let home = sample(&t);
        let v = t.vault();
        assert!(res(&v, Some(&home), "Projects/Sub/Deep").path.unwrap().ends_with("Sub\\Deep.md"));
        assert!(res(&v, Some(&home), "Projects\\Sub\\Deep.md").path.unwrap().ends_with("Sub\\Deep.md"));
        // Relative to the note's own folder when not found from the Vault folder.
        let plan = t.0.join("Projects/Plan.md");
        assert!(res(&v, Some(&plan), "Sub/Deep").path.unwrap().ends_with("Sub\\Deep.md"));
        // A path is never searched for elsewhere.
        assert_eq!(res(&v, Some(&home), "Elsewhere/Plan").status, "missing");
        let r = res(&v, Some(&home), "Plan#Steps");
        assert_eq!((r.status, r.heading.as_deref(), r.block), ("resolved", Some("Steps"), false));
        let r = res(&v, Some(&home), "Plan#^abc123");
        assert_eq!((r.status, r.block), ("resolved", true));
        assert_eq!(res(&v, Some(&home), "#Steps").status, "unsupported", "local headings are the page's job");
    }

    #[test]
    fn escapes_are_refused_even_when_called_directly() {
        let t = TempDir::new("wl-attack");
        let home = sample(&t);
        let outside = TempDir::new("wl-outside");
        outside.file("Secret.md", "secret");
        outside.file("Plan.md", "outside plan");
        let v = t.vault();
        let out = outside.0.to_string_lossy().into_owned();
        for bad in [
            "../Secret".to_string(),
            "Projects/../../Secret".into(),
            "..\\Secret".into(),
            format!("{out}\\Secret"),
            format!("{}/Secret", out.replace('\\', "/")),
            "C:\\Windows\\win.ini".into(),
            "C:Secret".into(),
            "\\\\server\\share\\Secret".into(),
            "//server/share/Secret".into(),
            "\\\\?\\C:\\Windows\\win.ini".into(),
            "\\\\.\\PhysicalDrive0".into(),
            "https://example.com/x".into(),
            "file:///C:/Windows/win.ini".into(),
            "javascript:alert(1)".into(),
            "NUL".into(),
            "Projects/CON".into(),
            "com1.md".into(),
            "Plan.md:stream".into(),
            "Pl\u{0}an".into(),
            "Plan\u{1b}[31m".into(),
            "./Plan".into(),
            "Projects//Plan".into(),
            "Plan.".into(),
            "Pl*n".into(),
            "".into(),
            "   ".into(),
        ] {
            let r = res(&v, Some(&home), &bad);
            assert_eq!(r.status, "unsupported", "{bad:?} -> {r:?}");
            assert!(r.path.is_none() && r.candidates.is_empty(), "{bad:?}");
        }
        // A source outside the Vault gives no extra authority (only Vault-relative lookups).
        let osrc = outside.0.join("Secret.md");
        let r = res(&v, Some(&osrc), "Plan");
        assert!(r.path.unwrap().starts_with(&*t.0.to_string_lossy()), "never the outside Plan.md");
        // read_note refuses anything outside the Vault or not a text note.
        assert_eq!(read_note(&v, &outside.0.join("Secret.md"), 1 << 20).unwrap_err(), OUTSIDE_MSG);
        assert_eq!(read_note(&v, &t.0.join("Projects/../../x/Secret.md"), 1 << 20).unwrap_err(), OUTSIDE_MSG);
        assert!(read_note(&v, &t.0, 1 << 20).is_err(), "the Vault folder itself");
        t.file("tool.exe", "MZ");
        assert!(read_note(&v, &t.0.join("tool.exe"), 1 << 20).unwrap_err().contains("text"));
        fs::create_dir_all(t.0.join("Dir.md")).unwrap();
        assert!(read_note(&v, &t.0.join("Dir.md"), 1 << 20).is_err());
        assert_eq!(read_note(&v, &t.0.join("Projects/Plan.md"), 1 << 20).unwrap(), b"# Plan\n## Steps\n## Steps\n");
        assert!(read_note(&v, &t.0.join("Projects/Plan.md"), 4).unwrap_err().contains("too large"));
    }

    #[test]
    fn links_inside_the_vault_are_never_followed() {
        let t = TempDir::new("wl-links");
        let home = sample(&t);
        let outside = TempDir::new("wl-links-out");
        outside.file("Secret.md", "secret");
        junction(&t.0.join("Out"), &outside.0);
        junction(&t.0.join("In"), &t.0.join("Projects"));
        let v = t.vault();
        // Through a junction to outside: refused as a link, not opened.
        let r = res(&v, Some(&home), "Out/Secret");
        assert_eq!(r.status, "inaccessible", "{r:?}");
        assert!(r.message.contains("link"));
        // Even a junction to a folder inside the Vault is not followed.
        assert_eq!(res(&v, Some(&home), "In/Plan").status, "inaccessible");
        // The walk does not enter junctions: Secret is not found by name.
        assert_eq!(res(&v, Some(&home), "Secret").status, "missing");
        // Plan is found once (not again through In).
        assert_eq!(res(&v, Some(&home), "Plan").status, "resolved");
        assert_eq!(read_note(&v, &t.0.join("Out/Secret.md"), 1 << 20).unwrap_err(), LINK_MSG);
    }

    #[test]
    fn a_note_swapped_after_resolving_is_caught_when_opened() {
        let t = TempDir::new("wl-swap");
        let home = sample(&t);
        let outside = TempDir::new("wl-swap-out");
        outside.file("Plan.md", "outside");
        let v = t.vault();
        let p = PathBuf::from(res(&v, Some(&home), "Projects/Plan").path.unwrap());
        // The folder is replaced by a junction to outside between resolve and open.
        fs::remove_dir_all(t.0.join("Projects")).unwrap();
        junction(&t.0.join("Projects"), &outside.0);
        assert_eq!(read_note(&v, &p, 1 << 20).unwrap_err(), LINK_MSG);
        // Simulated replacement during the read: the checked handle denies delete, the bytes read
        // are the checked file's.
        fs::remove_dir(t.0.join("Projects")).unwrap();
        t.file("Projects/Plan.md", "inside");
        set_faults("wiki-swap");
        assert_eq!(read_note(&v, &p, 1 << 20).unwrap(), b"inside");
        set_faults("");
        assert!(p.exists(), "the held file could not be deleted");
    }

    #[test]
    fn limits_make_the_answer_incomplete_not_missing() {
        let t = TempDir::new("wl-limits");
        let home = sample(&t);
        for i in 0..30 {
            t.file(&format!("Many/n{i}.md"), "x");
        }
        let v = t.vault();
        let lim = Limits { visit: 10, ..Limits::default() };
        let r = resolve(&v, Some(&home), "Nothing", lim);
        assert_eq!(r.status, "incomplete", "{r:?}");
        let r = resolve(&v, Some(&home), "Deep", Limits { list: 3, ..Limits::default() });
        assert_eq!(r.status, "incomplete");
        // No Vault-wide walk needed when the note is in the same folder.
        let r = resolve(&v, Some(&home), "Home", lim);
        assert_eq!(r.status, "resolved");
        // A large Vault, complete: timing for the report.
        for i in 0..2000 {
            t.file(&format!("Big/d{}/n{i}.md", i % 50), "x");
        }
        let start = Instant::now();
        let r = resolve(&v, Some(&home), "Deep", Limits::default());
        eprintln!("wiki lookup over {} entries: {:?}", r.visited, start.elapsed());
        assert_eq!(r.status, "resolved");
    }
}

/// v2.4.0 Stage 2 measurement (not a test): where an AI Vault search spends its time on a large
/// Vault. Run with NOTEPADMD_BENCH_VAULT=<folder> NOTEPADMD_BENCH_QUERY=<text>, release, --ignored --nocapture.
#[test]
#[ignore]
fn bench_ai_search_workload() {
    let Some(root) = std::env::var_os("NOTEPADMD_BENCH_VAULT").map(PathBuf::from) else { return };
    let query = std::env::var("NOTEPADMD_BENCH_QUERY").unwrap_or_else(|_| "halvorsen".into());
    let v = Vault::open(&root).unwrap();
    let hf = || HiddenFolders { paths: Default::default(), dots: true, files: Default::default() };
    let free = AtomicBool::new(false);
    // 1. Traversal: a name search that matches nothing lists every folder and reads no file.
    let t = Instant::now();
    let d = search(&v, v.root(), "zzqq-no-such-name", false, &free, Limits::default(), &hf(), |_| {});
    eprintln!("walk: {:?} visited={} folders={} hidden={}", t.elapsed(), d.visited, d.folders, d.hidden);
    // 2. The whole content search, no deadline.
    let t = Instant::now();
    let mut hits = 0;
    let d = search(&v, v.root(), &query, true, &free, Limits::default(), &hf(), |b| hits += b.len());
    eprintln!("content search: {:?} searched={} hits={} truncated={}", t.elapsed(), d.searched, hits, d.truncated);
    // 3. The same files split into reading and matching.
    let q = lower_chars(&query);
    let (mut files, mut bytes, mut matched) = (0usize, 0usize, 0usize);
    let (mut t_read, mut t_match) = (Duration::ZERO, Duration::ZERO);
    let mut stack = vec![root.clone()];
    while let Some(dir) = stack.pop() {
        for e in fs::read_dir(&dir).unwrap().flatten() {
            let p = e.path();
            let name = e.file_name().to_string_lossy().to_string();
            if name.starts_with('.') {
                continue;
            }
            if e.file_type().unwrap().is_dir() {
                stack.push(p);
            } else if is_text_file(&name) {
                let key = v.expected(&p).unwrap();
                let t = Instant::now();
                let Ok(text) = read_text(&p, &key, MAX_SEARCH_FILE_BYTES, &free) else { continue };
                t_read += t.elapsed();
                let t = Instant::now();
                let (_, n) = search_text(&text, &q, &free).ok().unwrap();
                t_match += t.elapsed();
                files += 1;
                bytes += text.len();
                matched += (n > 0) as usize;
            }
        }
    }
    eprintln!("read: {t_read:?} match: {t_match:?} files={files} bytes={bytes} matchedFiles={matched}");
    // 4. The AI search as the app runs it (8 s deadline, excerpts of the best 8).
    let t = Instant::now();
    let r = crate::ai::context::search(&root, &query, &[], &[], 1);
    eprintln!("ai search: {:?} matched={} found={} timedOut={} incomplete={} cancelled={} err={:?}", t.elapsed(), r.matched, r.found.len(), r.timed_out, r.incomplete, r.cancelled, r.error);
}

/// v2.4.0: the ASCII line pre-check finds exactly the lines find_in_raw_line finds, with the same
/// hits, for ASCII and non-ASCII lines and queries (a Kelvin sign is a "k" in lower case).
#[test]
fn ascii_precheck_matches_the_full_line_search() {
    let free = AtomicBool::new(false);
    let text = "Budget plan\nno match here\nBUDGET\r\nthe \u{212A}ettle budget\ncaf\u{e9} BuDgEt caf\u{e9}\nbudge\nxbudgetx\n\u{130}stanbul budget\n";
    for query in ["budget", "Kettle", "caf\u{e9}", "b", "istanbul", "t b"] {
        let q = lower_chars(query);
        let (hits, count) = search_text(text, &q, &free).ok().unwrap();
        let mut want = Vec::new();
        for (i, raw) in text.split('\n').enumerate() {
            let raw = raw.strip_suffix('\r').unwrap_or(raw);
            if let Some(mut h) = find_in_raw_line(raw, &q, &free).ok().unwrap() {
                h.line = i + 1;
                want.push(h);
            }
        }
        assert_eq!(count, want.len(), "{query}");
        let key = |h: &LineHit| (h.line, h.col, h.before.clone(), h.hit.clone(), h.after.clone());
        assert_eq!(hits.iter().map(key).collect::<Vec<_>>(), want.iter().take(MAX_LINES_PER_FILE).map(key).collect::<Vec<_>>(), "{query}");
    }
    assert_eq!(search_text("the \u{212A}ettle\n", &lower_chars("kettle"), &free).ok().unwrap().1, 1);
}
