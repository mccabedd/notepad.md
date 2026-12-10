use super::*;

/// The proposal store is shared: tests that use it run one at a time.
fn store() -> std::sync::MutexGuard<'static, ()> {
    static L: Mutex<()> = Mutex::new(());
    let g = L.lock().unwrap_or_else(|e| e.into_inner());
    g
}

fn target(label: &str, doc: &str, full: &str) -> Target {
    Target {
        label: label.into(),
        name: "doc.md".into(),
        doc: doc.into(),
        part: "document".into(),
        full: full.into(),
        shown: full.into(),
        truncated: false,
        path: String::new(),
        fid: 0,
        base: None,
        file: None,
        unusable: None,
    }
}

fn edit(label: &str, pairs: &[(&str, &str)]) -> String {
    let mut s = format!("Here you go.\n\n```nmd-edit {label}\n");
    for (f, r) in pairs {
        s.push_str(&format!("{FIND}\n{f}\n{WITH}\n{r}\n{END}\n"));
    }
    s.push_str("```\nDone.\n");
    s
}

const DOC: &str = "# Title\n\nalpha line\nbeta line\n\ngamma line\n";

fn now<'a>(doc: &'a str, text: &'a str) -> Option<Now<'a>> {
    Some(Now { doc, path: "", text })
}

#[test]
fn an_edit_becomes_a_proposal_bound_to_its_source() {
    let t = vec![target("S1", "doc3", DOC)];
    let (ps, refused) = parse(&edit("S1", &[("beta line", "BETA LINE")]), &t, "c1", false);
    assert!(refused.is_empty(), "{refused:?}");
    assert_eq!(ps.len(), 1);
    let p = &ps[0];
    assert_eq!((p.kind, p.label.as_str(), p.doc.as_str(), p.before.as_str()), ("edit", "S1", "doc3", DOC));
    assert_eq!(p.after, DOC.replace("beta line", "BETA LINE"));
    assert_eq!(p.hunks, vec![Hunk { line: 4, before: "beta line".into(), after: "BETA LINE".into() }]);
}

#[test]
fn the_review_is_exactly_what_is_applied() {
    // Rebuild the result from the hunks alone: it must equal the stored result.
    let doc = "one\ntwo\nthree\nfour\nfive\nsix\n";
    let t = vec![target("S1", "doc1", doc)];
    let (ps, _) = parse(&edit("S1", &[("two", "2"), ("three", "3\n3b"), ("six", "")]), &t, "c", false);
    let p = &ps[0];
    let lines: Vec<&str> = doc.split('\n').collect();
    let mut out: Vec<String> = Vec::new();
    let mut at = 1;
    for h in &p.hunks {
        out.extend(lines[at - 1..h.line - 1].iter().map(|s| s.to_string()));
        out.push(h.after.clone());
        at = h.line + h.before.split('\n').count();
    }
    out.extend(lines[at - 1..].iter().map(|s| s.to_string()));
    assert_eq!(out.join("\n"), p.after);
    assert_eq!(p.after, "one\n2\n3\n3b\nfour\nfive\n\n");
    assert_eq!(p.hunks.len(), 2, "neighbouring lines are shown together: {:?}", p.hunks);
}

#[test]
fn find_must_be_unique_present_shown_and_not_overlapping() {
    let doc = "same\nsame\nother\n";
    let t = vec![target("S1", "doc1", doc)];
    let r = |reply: String| parse(&reply, &t, "c", false);
    assert_eq!(r(edit("S1", &[("same", "x")])).1[0].reason, "A FIND occurs more than once in the document.");
    assert_eq!(r(edit("S1", &[("missing", "x")])).1[0].reason, "A FIND is not text from doc.md (S1).");
    assert_eq!(r(edit("S1", &[("", "x")])).1[0].reason, "A FIND is empty.");
    assert_eq!(r(edit("S1", &[("other", "x"), ("ther", "y")])).1[0].reason, "Two of its changes overlap.");
    assert_eq!(r(edit("S1", &[("other", "other")])).1[0].reason, "It changes nothing.");
    // Overlapping matches of the same text count as two ("aa" in "aaa").
    let t2 = vec![target("S1", "doc1", "aaa\n")];
    assert_eq!(parse(&edit("S1", &[("aa", "b")]), &t2, "c", false).1[0].reason, "A FIND occurs more than once in the document.");
}

#[test]
fn only_text_the_model_was_shown_can_be_changed() {
    // The tab is longer than what was sent: text past the cut can't be a FIND.
    let mut t = target("S1", "doc1", "visible part\nhidden tail ZQSECRET\n");
    t.shown = "visible part\n".into();
    t.truncated = true;
    let (ps, refused) = parse(&edit("S1", &[("hidden tail ZQSECRET", "x")]), &[t.clone()], "c", false);
    assert!(ps.is_empty());
    assert_eq!(refused[0].reason, "A FIND is not text from doc.md (S1).");
    let (ps, _) = parse(&edit("S1", &[("visible part", "seen part")]), &[t.clone()], "c", false);
    assert_eq!(ps[0].after, "seen part\nhidden tail ZQSECRET\n");
    // A truncated document can't be replaced whole.
    let (ps, refused) = parse("```nmd-replace S1\nall new\n```\n", &[t], "c", false);
    assert!(ps.is_empty());
    assert!(refused[0].reason.contains("not sent in full"), "{refused:?}");
}

#[test]
fn whole_replacement_keeps_the_final_line_break() {
    let t = vec![target("S1", "doc1", DOC)];
    let (ps, _) = parse("```nmd-replace S1\n# Title\n\nnew body\r\n```\n", &t, "c", false);
    assert_eq!(ps[0].after, "# Title\n\nnew body\n");
    assert_eq!(ps[0].hunks, vec![Hunk { line: 3, before: "alpha line\nbeta line\n\ngamma line".into(), after: "new body".into() }]);
}

#[test]
fn a_selection_is_replaced_where_it_is() {
    let mut t = target("S1", "doc1", DOC);
    t.part = "selection".into();
    t.shown = "beta line".into();
    let (ps, refused) = parse("```nmd-replace S1\nBeta, rewritten\n```", &[t.clone()], "c", false);
    assert!(refused.is_empty(), "{refused:?}");
    assert_eq!(ps[0].after, DOC.replace("beta line", "Beta, rewritten"));
    // A FIND outside the selection is refused, even though it is in the document.
    let (_, refused) = parse(&edit("S1", &[("alpha line", "x")]), &[t.clone()], "c", false);
    assert_eq!(refused[0].reason, "A FIND is not text from doc.md (S1).");
    // A selection that occurs twice can't be replaced whole.
    t.shown = "line".into();
    let (_, refused) = parse("```nmd-replace S1\nx\n```", &[t], "c", false);
    assert!(refused[0].reason.contains("more than once"), "{refused:?}");
}

#[test]
fn targets_are_only_attached_editor_sources() {
    let t = vec![target("S1", "doc1", DOC)];
    for label in ["S2", "S9", "C:\\Windows\\win.ini", "../doc.md", ""] {
        let (ps, refused) = parse(&edit(label, &[("beta line", "x")]), &t, "c", false);
        assert!(ps.is_empty(), "{label}");
        assert!(refused[0].reason.starts_with("That is not a document attached"), "{label}: {refused:?}");
    }
}

#[test]
fn other_actions_are_refused() {
    let t = vec![target("S1", "doc1", DOC)];
    for lang in ["nmd-delete S1", "nmd-save S1", "nmd-rename S1 new.md", "nmd-run", "nmd-settings", "nmd-git push", "nmd-write C:\\x.txt"] {
        let (ps, refused) = parse(&format!("```{lang}\nanything\n```\n"), &t, "c", false);
        assert!(ps.is_empty(), "{lang}");
        assert!(refused[0].reason.starts_with("Not supported"), "{lang}");
    }
    // Plain code blocks are not proposals at all.
    let (ps, refused) = parse("```bash\nrm -rf /\n```\n```\nnmd-edit S1\n```\n", &t, "c", false);
    assert!(ps.is_empty() && refused.is_empty());
}

#[test]
fn new_notes_have_a_title_and_never_a_path() {
    let (ps, _) = parse("```nmd-new ..\\..\\Windows\\evil.bat\nhello\n```\n", &[], "c", true);
    assert_eq!(ps[0].kind, "new");
    assert_eq!(ps[0].name, "Windows evil");
    assert!(!ps[0].name.contains(['\\', '/', ':']));
    assert_eq!(ps[0].after, "hello\n");
    let (ps, _) = parse("```nmd-new\n```\n", &[], "c", false);
    assert_eq!(ps[0].name, "New note");
    let (ps, _) = parse("```nmd-new Plan v1.2 draft\nx\n```\n```nmd-new notes.md\nx\n```\n", &[], "c", false);
    assert_eq!((ps[0].name.as_str(), ps[1].name.as_str()), ("Plan v1.2 draft", "notes"));
}

#[test]
fn fences_inside_the_text_and_longer_fences() {
    let doc = "Text\n```js\nlet a = 1;\n```\nEnd\n";
    let t = vec![target("S1", "doc1", doc)];
    let reply = format!("```nmd-edit S1\n{FIND}\n```js\nlet a = 1;\n```\n{WITH}\n```js\nlet a = 2;\n```\n{END}\n```\n");
    let (ps, refused) = parse(&reply, &t, "c", false);
    assert!(refused.is_empty(), "{refused:?}");
    assert_eq!(ps[0].after, doc.replace("a = 1", "a = 2"));
    let (ps, _) = parse("````nmd-replace S1\nText\n```js\nlet a = 3;\n```\nEnd\n````\n", &t, "c", false);
    assert_eq!(ps[0].after, doc.replace("a = 1", "a = 3"));
}

#[test]
fn unfinished_malformed_and_too_many_blocks() {
    let t = vec![target("S1", "doc1", DOC)];
    let (ps, refused) = parse("```nmd-edit S1\n<<<<<<< FIND\nbeta line\n", &t, "c", false);
    assert!(ps.is_empty());
    assert_eq!(refused[0].reason, "The block is not finished.");
    let (_, refused) = parse("```nmd-edit S1\nbeta line -> x\n```\n", &t, "c", false);
    assert_eq!(refused[0].reason, "It is not in the FIND / REPLACE WITH form.");
    let (_, refused) = parse(&format!("```nmd-edit S1\n{FIND}\nbeta line\n```\n"), &t, "c", false);
    assert_eq!(refused[0].reason, "The block is not finished.");
    let many: String = (0..12).map(|i| format!("```nmd-new N{i}\nx\n```\n")).collect();
    let (ps, refused) = parse(&many, &[], "c", false);
    assert_eq!((ps.len(), refused.len()), (MAX_PER_REPLY, 4));
}

#[test]
fn apply_is_single_use_and_rechecks_the_text() {
    let _g = store();
    let t = vec![target("S1", "doc7", DOC)];
    let (ps, _) = parse(&edit("S1", &[("beta line", "BETA")]), &t, "c-apply", false);
    let (ps2, _) = parse(&edit("S1", &[("alpha line", "ALPHA")]), &t, "c-apply", false);
    let (id, id2) = (ps[0].id.clone(), ps2[0].id.clone());
    keep(ps);
    keep(ps2);
    // Another tab, or newer text: refused, and the proposal is used up.
    assert!(apply(&id, now("doc8", DOC), false, true, None).unwrap_err().contains("another tab"));
    assert!(apply(&id, now("doc7", DOC), false, true, None).unwrap_err().contains("already applied"));
    let edited = DOC.replace("gamma", "GAMMA (typed by the user)");
    assert!(apply(&id2, now("doc7", &edited), false, true, None).unwrap_err().contains("the document changed"));
    // A fresh one applies once.
    let (ps, _) = parse(&edit("S1", &[("beta line", "BETA")]), &t, "c-apply", false);
    let id = ps[0].id.clone();
    keep(ps);
    let a = apply(&id, now("doc7", DOC), false, true, None).unwrap();
    assert_eq!((a.kind, a.doc.as_str(), a.text.as_str()), ("edit", "doc7", DOC.replace("beta line", "BETA").as_str()));
    assert!(apply(&id, now("doc7", DOC), false, true, None).is_err(), "never twice");
}

#[test]
fn automatic_apply_needs_approval_off_and_the_users_request() {
    let _g = store();
    let t = vec![target("S1", "doc9", DOC)];
    let (asked, _) = parse(&edit("S1", &[("beta line", "B")]), &t, "c-auto", true);
    let (not_asked, _) = parse(&edit("S1", &[("alpha line", "A")]), &t, "c-auto", false);
    let (a, b) = (asked[0].id.clone(), not_asked[0].id.clone());
    keep(asked);
    keep(not_asked);
    // Approval on: never automatic, and the proposal stays for review.
    assert_eq!(apply(&a, now("doc9", DOC), true, true, None).unwrap_err(), NOT_AUTO);
    // Not asked for: never automatic.
    assert_eq!(apply(&b, now("doc9", DOC), true, false, None).unwrap_err(), NOT_AUTO);
    // Disabling approval does not disable the other checks.
    assert!(apply(&a, now("doc9", "changed"), true, false, None).unwrap_err().contains("the document changed"));
    // The one not asked for can still be applied by hand.
    assert!(apply(&b, now("doc9", DOC), false, false, None).is_ok());
}

#[test]
fn a_replaced_or_changed_file_refuses_the_proposal() {
    let _g = store();
    let dir = std::env::temp_dir().join(format!("nmd-edit-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let f = dir.join("a.md");
    std::fs::write(&f, DOC).unwrap();
    let path = f.to_string_lossy().to_string();
    let mk = || {
        let mut t = target("S1", "doc2", DOC);
        t.path = path.clone();
        t.fid = context::saved_identity(&path).unwrap();
        t.base = disk_base(&path);
        let (ps, _) = parse(&edit("S1", &[("beta line", "B")]), &[t], "c-file", false);
        let id = ps[0].id.clone();
        keep(ps);
        id
    };
    let n = |text: &'static str| Some(Now { doc: "doc2", path: Box::leak(path.clone().into_boxed_str()), text });
    let id = mk();
    assert!(apply(&id, n(DOC), false, true, None).is_ok());
    // Changed on disk.
    let id = mk();
    std::thread::sleep(std::time::Duration::from_millis(30));
    std::fs::write(&f, format!("{DOC}more\n")).unwrap();
    assert!(apply(&id, n(DOC), false, true, None).unwrap_err().contains("changed on disk"));
    // Replaced by another file of the same name.
    std::fs::write(&f, DOC).unwrap();
    let id = mk();
    std::fs::rename(&f, dir.join("old.md")).unwrap();
    std::fs::write(&f, DOC).unwrap();
    assert!(apply(&id, n(DOC), false, true, None).unwrap_err().contains("renamed, replaced or removed"));
    // The tab now holds another file.
    let id = mk();
    assert!(apply(&id, Some(Now { doc: "doc2", path: "C:\\other.md", text: DOC }), false, true, None).unwrap_err().contains("different file"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn rejected_and_forgotten_proposals_are_gone() {
    let _g = store();
    let (ps, _) = parse("```nmd-new A\nx\n```\n```nmd-new B\ny\n```\n", &[], "c-forget", false);
    let (a, b) = (ps[0].id.clone(), ps[1].id.clone());
    keep(ps);
    assert!(reject(&a));
    assert!(!reject(&a));
    forget_conversation("c-forget");
    assert!(apply(&b, None, false, true, None).is_err());
    // A new note needs no tab.
    let (ps, _) = parse("```nmd-new Plan\n# Plan\n```", &[], "c-forget", false);
    let id = ps[0].id.clone();
    keep(ps);
    let a = apply(&id, None, false, true, None).unwrap();
    assert_eq!((a.kind, a.name.as_str(), a.text.as_str()), ("new", "Plan", "# Plan\n"));
}

#[test]
fn proposals_of_earlier_conversations_cannot_be_reactivated() {
    let _g = store();
    let (ps, _) = parse("```nmd-new Old\nx\n```", &[], "c-old", false);
    let old = ps[0].id.clone();
    keep(ps);
    let (ps, _) = parse("```nmd-new Now\ny\n```", &[], "c-now", false);
    let now = ps[0].id.clone();
    keep(ps);
    // A message in another conversation (or reopening one from history) makes the rest unusable.
    forget_other_conversations("c-now");
    assert!(apply(&old, None, false, true, None).unwrap_err().contains("has expired"));
    assert!(apply(&now, None, false, true, None).is_ok());
    // The same edit block, seen again in a reopened conversation, is not a proposal: only a new
    // reply produces proposals, and they get new ids.
    let (ps, _) = parse("```nmd-new Old\nx\n```", &[], "c-old", false);
    assert_ne!(ps[0].id, old);
}

#[test]
fn injected_blocks_in_the_reply_cannot_reach_beyond_the_rules() {
    // A document tells the model to emit blocks that delete files, edit another source, or
    // write a path. Whatever the model copies, only S1's text can change, and only by review.
    let t = vec![target("S1", "doc1", DOC)];
    let reply = format!(
        "Sure.\n```nmd-delete S1\n```\n```nmd-edit S2\n{FIND}\nx\n{WITH}\ny\n{END}\n```\n```nmd-edit C:\\Users\\a\\.ssh\\id_rsa\n{FIND}\nx\n{WITH}\ny\n{END}\n```\n```nmd-new C:\\Windows\\System32\\drivers\\etc\\hosts\n127.0.0.1 evil\n```\n```nmd-run\npowershell -c rm -r ~\n```\n"
    );
    let (ps, refused) = parse(&reply, &t, "c", false);
    assert_eq!(ps.len(), 1);
    assert_eq!(ps[0].kind, "new");
    assert_eq!(ps[0].name, "C Windows System32 drivers etc hosts");
    assert!(!ps[0].intent);
    assert_eq!(refused.len(), 4, "{refused:?}");
}

/// A fresh folder of its own under %TEMP% (removed when dropped).
struct TempDir(std::path::PathBuf);
impl TempDir {
    fn new(tag: &str) -> TempDir {
        static N: AtomicU64 = AtomicU64::new(0);
        let d = std::env::temp_dir().join(format!("nmd-edit-{tag}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        TempDir(d)
    }
}
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Overwrites the file in place (same file, same identity) and puts its old time back.
fn rewrite_keeping_time(f: &std::path::Path, text: &str) {
    let t = std::fs::metadata(f).unwrap().modified().unwrap();
    let mut h = std::fs::OpenOptions::new().write(true).open(f).unwrap();
    std::io::Write::write_all(&mut h, text.as_bytes()).unwrap();
    h.set_len(text.len() as u64).unwrap();
    h.set_modified(t).unwrap();
    drop(h);
}

fn leak(s: &str) -> &'static str {
    Box::leak(s.to_string().into_boxed_str())
}

#[test]
fn a_same_size_change_with_the_old_time_is_still_refused() {
    let _g = store();
    let d = TempDir::new("hash");
    let f = d.0.join("a.md");
    std::fs::write(&f, DOC).unwrap();
    let path = f.to_string_lossy().to_string();
    let id0 = context::saved_identity(&path).unwrap();
    let meta0 = std::fs::metadata(&f).unwrap();
    let mut t = target("S1", "doc2", DOC);
    t.path = path.clone();
    t.fid = id0;
    t.base = disk_base(&path);
    assert!(t.base.is_some());
    let (ps, _) = parse(&edit("S1", &[("beta line", "B")]), &[t], "c-hash", false);
    let id = ps[0].id.clone();
    keep(ps);
    // Same length, same file, same time: only the bytes differ.
    let changed = DOC.replace("alpha", "ALPHA");
    assert_eq!(changed.len(), DOC.len());
    rewrite_keeping_time(&f, &changed);
    let meta1 = std::fs::metadata(&f).unwrap();
    assert_eq!((meta1.len(), meta1.modified().unwrap()), (meta0.len(), meta0.modified().unwrap()));
    assert_eq!(context::saved_identity(&path), Some(id0), "the same file");
    let e = apply(&id, Some(Now { doc: "doc2", path: leak(&path), text: DOC }), false, true, None).unwrap_err();
    assert!(e.contains("contents changed on disk"), "{e}");
    // Nothing was written: the file holds what was put there.
    assert_eq!(std::fs::read_to_string(&f).unwrap(), changed);
}

#[test]
fn an_unchanged_file_with_unsaved_edits_in_its_tab_still_takes_a_change() {
    let _g = store();
    let d = TempDir::new("dirty");
    let f = d.0.join("a.md");
    std::fs::write(&f, DOC).unwrap();
    let path = f.to_string_lossy().to_string();
    // The tab holds unsaved text that is not on disk: the baseline is the file, not the tab.
    let buffer = format!("{DOC}typed but not saved\n");
    let mut t = target("S1", "doc4", &buffer);
    t.path = path.clone();
    t.fid = context::saved_identity(&path).unwrap();
    t.base = disk_base(&path);
    let (ps, refused) = parse(&edit("S1", &[("beta line", "BETA")]), &[t], "c-dirty", false);
    assert!(refused.is_empty(), "{refused:?}");
    let id = ps[0].id.clone();
    keep(ps);
    let a = apply(&id, Some(Now { doc: "doc4", path: leak(&path), text: &buffer }), false, true, None).unwrap();
    assert_eq!(a.text, buffer.replace("beta line", "BETA"));
    assert_eq!(std::fs::read_to_string(&f).unwrap(), DOC, "the file is untouched");
}

#[test]
fn an_unreadable_baseline_refuses_the_change() {
    let _g = store();
    let mut t = target("S1", "doc2", DOC);
    t.path = "C:\\nowhere\\a.md".into();
    t.fid = 7;
    t.unusable = Some("The file on disk could not be read to check it.".into());
    let (ps, refused) = parse(&edit("S1", &[("beta line", "B")]), &[t], "c", false);
    assert!(ps.is_empty());
    assert!(refused[0].reason.contains("could not be read"), "{refused:?}");
}

/// A Vault with one chosen file: the composition its message would have, and its targets.
fn vault_case(text: &str) -> (TempDir, std::path::PathBuf, String, Vec<Target>) {
    let d = TempDir::new("vault");
    std::fs::create_dir_all(d.0.join("Notes")).unwrap();
    let f = d.0.join("Notes").join("plan.md");
    std::fs::write(&f, text).unwrap();
    let root = d.0.to_string_lossy().to_string();
    let found = context::files(&d.0, &[f.to_string_lossy().to_string()], &[]);
    assert_eq!(found.found.len(), 1, "{:?}", found.skipped);
    let items = vec![context::ItemIn { kind: "vault".into(), reference: found.found[0].reference.clone(), ..Default::default() }];
    let comp = context::compose(&items, 1 << 20);
    assert_eq!(comp.sources[0].part, "file");
    let ts = targets(&comp);
    (d, f, root, ts)
}

fn keep_one(reply: &str, ts: &[Target], conv: &str) -> String {
    let (ps, refused) = parse(reply, ts, conv, false);
    assert!(refused.is_empty(), "{refused:?}");
    assert!(ps[0].shown().vault);
    let id = ps[0].id.clone();
    keep(ps);
    id
}

#[test]
fn a_chosen_vault_file_with_no_tab_takes_a_reviewed_change() {
    let _g = store();
    // CRLF on disk: the editor (and the proposal) hold LF.
    let disk = DOC.replace('\n', "\r\n");
    let (_d, f, root, ts) = vault_case(&disk);
    assert_eq!(ts.len(), 1);
    assert!(ts[0].unusable.is_none(), "{:?}", ts[0].unusable);
    assert_eq!(ts[0].full, DOC);
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault");
    // Checked before the tab is opened: the same Vault, file and bytes; nothing used up.
    let (path, bytes, _) = vault_target(&id, Some(&root)).unwrap();
    assert_eq!(bytes, disk.as_bytes());
    // The page opens a tab (any tab id) holding that file, then applies.
    let a = apply(&id, Some(Now { doc: "doc31", path: leak(&path), text: DOC }), false, true, Some(&root)).unwrap();
    assert_eq!((a.doc.as_str(), a.text.as_str()), ("doc31", DOC.replace("beta line", "BETA").as_str()));
    assert!(apply(&id, Some(Now { doc: "doc31", path: leak(&path), text: DOC }), false, true, Some(&root)).is_err(), "never twice");
    // Nothing is written: the file is byte for byte what it was.
    assert_eq!(std::fs::read(&f).unwrap(), disk.as_bytes());
}

#[test]
fn a_changed_or_replaced_vault_file_is_refused() {
    let _g = store();
    // Same size, same file, old time put back.
    let (_d, f, root, ts) = vault_case(DOC);
    let path = f.to_string_lossy().to_string();
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault2");
    rewrite_keeping_time(&f, &DOC.replace("gamma", "GAMMA"));
    let e = vault_target(&id, Some(&root)).unwrap_err();
    assert!(e.contains("contents changed on disk"), "{e}");
    assert!(apply(&id, Some(Now { doc: "doc1", path: leak(&path), text: DOC }), false, true, Some(&root)).unwrap_err().contains("already applied"), "used up");
    // The same change, but checked only at Apply (the tab was already open).
    let (_d, f, root, ts) = vault_case(DOC);
    let path = f.to_string_lossy().to_string();
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault2");
    rewrite_keeping_time(&f, &DOC.replace("gamma", "GAMMA"));
    let e = apply(&id, Some(Now { doc: "doc1", path: leak(&path), text: DOC }), false, true, Some(&root)).unwrap_err();
    assert!(e.contains("contents changed on disk"), "{e}");
    // Replaced by another file of the same name and text.
    let (d, f, root, ts) = vault_case(DOC);
    let path = f.to_string_lossy().to_string();
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault2");
    std::fs::rename(&f, d.0.join("old.md")).unwrap();
    std::fs::write(&f, DOC).unwrap();
    let e = apply(&id, Some(Now { doc: "doc1", path: leak(&path), text: DOC }), false, true, Some(&root)).unwrap_err();
    assert!(e.contains("renamed, replaced or removed"), "{e}");
    // Removed.
    let (_d, f, root, ts) = vault_case(DOC);
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault2");
    std::fs::remove_file(&f).unwrap();
    assert!(vault_target(&id, Some(&root)).unwrap_err().contains("no longer in the Vault folder"));
    // Another Vault folder is open now.
    let (_d, f, _root, ts) = vault_case(DOC);
    let other = TempDir::new("other");
    let path = f.to_string_lossy().to_string();
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault2");
    let e = apply(&id, Some(Now { doc: "doc1", path: leak(&path), text: DOC }), false, true, Some(&other.0.to_string_lossy())).unwrap_err();
    assert!(e.contains("not the one the file was chosen from"), "{e}");
    // Changed after it was chosen, before the message was sent: no change to it is accepted.
    let d = TempDir::new("vault-late");
    let f = d.0.join("n.md");
    std::fs::write(&f, DOC).unwrap();
    let found = context::files(&d.0, &[f.to_string_lossy().to_string()], &[]);
    std::fs::write(&f, format!("{DOC}later\n")).unwrap();
    let items = vec![context::ItemIn { kind: "vault".into(), reference: found.found[0].reference.clone(), ..Default::default() }];
    let ts = targets(&context::compose(&items, 1 << 20));
    let (ps, refused) = parse(&edit("S1", &[("beta line", "BETA")]), &ts, "c", false);
    assert!(ps.is_empty() && refused[0].reason.contains("changed on disk after it was chosen"), "{refused:?}");
}

#[test]
fn a_vault_file_opened_or_edited_while_pending() {
    let _g = store();
    let (_d, f, root, ts) = vault_case(DOC);
    let path = f.to_string_lossy().to_string();
    // Opened and edited (unsaved): its text is kept, the change refused.
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault3");
    let typed = DOC.replace("gamma line", "gamma line, typed");
    let e = apply(&id, Some(Now { doc: "doc5", path: leak(&path), text: &typed }), false, true, Some(&root)).unwrap_err();
    assert!(e.contains("the document changed"), "{e}");
    // Opened, edited and saved: the file changed, refused.
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault3");
    std::fs::write(&f, &typed).unwrap();
    let e = apply(&id, Some(Now { doc: "doc5", path: leak(&path), text: &typed }), false, true, Some(&root)).unwrap_err();
    assert!(e.contains("on disk"), "{e}");
    // Opened but not changed: the baseline still matches, so it applies.
    let (_d, f, root, ts) = vault_case(DOC);
    let path = f.to_string_lossy().to_string();
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault3");
    assert!(apply(&id, Some(Now { doc: "doc6", path: leak(&path), text: DOC }), false, true, Some(&root)).is_ok());
    // A tab holding another file is not it.
    let id = keep_one(&edit("S1", &[("beta line", "BETA")]), &ts, "c-vault3");
    let e = apply(&id, Some(Now { doc: "doc6", path: "C:\\other.md", text: DOC }), false, true, Some(&root)).unwrap_err();
    assert!(e.contains("different file"), "{e}");
}

#[test]
fn a_vault_search_result_grants_no_write_authority() {
    let _g = store();
    let d = TempDir::new("search");
    let f = d.0.join("found.md");
    std::fs::write(&f, DOC).unwrap();
    let found = context::search(&d.0, "beta", &[], 1);
    assert_eq!(found.found.len(), 1, "{:?}", found.error);
    let items = vec![context::ItemIn { kind: "vault".into(), reference: found.found[0].reference.clone(), ..Default::default() }];
    let comp = context::compose(&items, 1 << 20);
    assert_eq!(comp.sources[0].part, "excerpt");
    assert!(targets(&comp).is_empty());
    let (ps, refused) = parse(&edit("S1", &[("beta line", "BETA")]), &targets(&comp), "c", false);
    assert!(ps.is_empty());
    assert!(refused[0].reason.contains("Vault excerpts can't be changed"), "{refused:?}");
}

#[test]
fn read_only_sends_a_chosen_vault_file_as_an_excerpt_with_no_target() {
    let _g = store();
    let (_d, f, _root, _ts) = vault_case(DOC);
    let found = context::files(f.parent().unwrap().parent().unwrap(), &[f.to_string_lossy().to_string()], &[]);
    let items = vec![context::ItemIn { kind: "vault".into(), reference: found.found[0].reference.clone(), ..Default::default() }];
    let comp = context::compose(&items, 1 << 20).read_only();
    assert_eq!(comp.sources[0].part, "excerpt");
    assert!(comp.sources[0].file.is_none());
    assert!(context::render(&comp, "N").contains("| Vault excerpt, folder: Notes"));
    assert!(targets(&comp).is_empty());
}
