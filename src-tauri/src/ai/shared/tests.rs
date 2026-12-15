//! v2.4.0 shared accounting: merge rules, folder I/O, settlement through the ledger, several
//! installations on one account (direct shared folder and shuffled replicated delivery).

use super::*;
use crate::ai::chat::{Outcome, Usage};
use crate::ai::endpoint::Provider;
use crate::ai::search;
use crate::ai::usage::{Begin, Ticket};

fn dir(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let n = N.fetch_add(1, Ordering::SeqCst);
    let d = std::env::temp_dir().join(format!("nmd-shared-{tag}-{}-{}-{n}", std::process::id(), usage::now_ms()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn day() -> Day {
    Day::new(2026, 12, 14)
}

const IDENT: &str = "openai";

/// One installation: its own usage file and its own read cache.
struct Inst {
    book: Mutex<Book>,
    eng: Engine,
    cred: String,
    home: PathBuf,
}

impl Inst {
    fn new(cred: &str) -> Inst {
        let home = dir("home");
        Inst { book: Mutex::new(Book::new(Some(home.join("ai-usage.json")))), eng: Engine::new(Some(home.join("ai-shared-cache.json"))), cred: cred.into(), home }
    }
    /// The same installation after a restart (same files, nothing in memory).
    fn restart(&self) -> Inst {
        Inst { book: Mutex::new(Book::new(Some(self.home.join("ai-usage.json")))), eng: Engine::new(Some(self.home.join("ai-shared-cache.json"))), cred: self.cred.clone(), home: self.home.clone() }
    }
    fn b(&self) -> std::sync::MutexGuard<'_, Book> {
        lock(&self.book)
    }
    fn begin(&self) -> Ticket {
        self.b().begin_tagged(&Begin { provider: Provider::OpenAi, model: "gpt-5-mini".into(), web: false }, IDENT, Some(&self.cred), &[], &day())
    }
    /// A complete request: returns its estimated cost.
    fn spend(&self, i: u64, o: u64) -> i64 {
        let t = self.begin();
        self.b().finish(&t, &done(i, o)).micro.unwrap()
    }
    fn sync(&self) -> Run {
        let mut last = Run::default();
        for _ in 0..40 {
            last = run_once(&self.book, &self.eng, &day());
            if !last.backlog && !last.more {
                break;
            }
        }
        last
    }
    fn view(&self) -> View {
        view(&mut self.b(), &self.eng, Some(IDENT), Some(&self.cred), &day())
    }
    fn fig(&self) -> Figures {
        self.view().figures.unwrap()
    }
    fn outbox(&self) -> usize {
        let mut b = self.b();
        b.load(&day().month);
        b.data.shared_outbox.len()
    }
    fn correct(&self, amount: i64) -> Result<(), String> {
        let l = self.b().data.shared_links.get(IDENT).cloned().unwrap();
        let head = self.fig().head;
        let m = merge_now(&self.book, &self.eng, &l.account, &l.folder, &day())?;
        correct(&mut self.b(), IDENT, &self.cred, amount, &head, &m, usage::now_ms(), &day())
    }
    fn merge(&self) -> Merged {
        self.b().load(&day().month);
        let l = self.b().data.shared_links.get(IDENT).cloned().unwrap();
        merge_now(&self.book, &self.eng, &l.account, &l.folder, &day()).unwrap()
    }
}

fn done(i: u64, o: u64) -> Outcome {
    Outcome {
        status: "complete",
        finish: Some("stop"),
        usage: Usage { input_tokens: Some(i), output_tokens: Some(o), ..Usage::default() },
        error: None,
        citations: search::Citations::default(),
        reached: true,
        http_status: None,
        never_sent: false,
    }
}

fn folder() -> String {
    dir("folder").to_string_lossy().to_string()
}

/// A new account in `f` created by `a` with `open` micro-USD; `others` join it.
fn account(f: &str, a: &Inst, open: i64, others: &[&Inst]) -> String {
    let acct = prepare_account(f).unwrap();
    create(&mut a.b(), IDENT, &a.cred, f, &acct, open, &day()).unwrap();
    for o in others {
        join(&mut o.b(), IDENT, &o.cred, f, &acct, &day()).unwrap();
    }
    acct
}

fn files(f: &str, acct: &str) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(account_dir(f, acct)).unwrap().flatten().map(|e| e.path()).collect();
    v.sort();
    v
}

fn ev(account: &str, kind: &str, micro: i64, at: u64) -> Event {
    let mut e = Event::new(account, kind, micro, at);
    if kind == "spend" {
        e.q = "estimate".into();
    }
    e
}

fn set(evs: &[Event]) -> BTreeMap<String, Event> {
    evs.iter().map(|e| (e.id.clone(), e.clone())).collect()
}

fn sorted(mut v: Vec<String>) -> Vec<String> {
    v.sort();
    v
}

/// Deterministic shuffle (xorshift).
fn shuffle<T>(v: &mut [T], seed: u64) {
    let mut x = seed | 1;
    for i in (1..v.len()).rev() {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        v.swap(i, (x % (i as u64 + 1)) as usize);
    }
}

/* ---------------- records ---------------- */

#[test]
fn events_are_validated() {
    let a = new_id();
    let ok = ev(&a, "spend", 5, 1000);
    assert!(ok.check(&a));
    assert!(!ok.check(&new_id()), "another account");
    let bad = |f: &dyn Fn(&mut Event)| {
        let mut e = ok.clone();
        f(&mut e);
        e.check(&a)
    };
    assert!(!bad(&|e| e.v = 2));
    assert!(!bad(&|e| e.id = "ABC".into()));
    assert!(!bad(&|e| e.id = "g".repeat(32)));
    assert!(!bad(&|e| e.cur = "EUR".into()));
    assert!(!bad(&|e| e.micro = -1));
    assert!(!bad(&|e| e.micro = MAX_BALANCE_MICRO + 1));
    assert!(!bad(&|e| e.at = 0));
    assert!(!bad(&|e| e.at = MAX_AT));
    assert!(!bad(&|e| e.q = "maybe".into()));
    assert!(!bad(&|e| e.q = "unknown".into()), "unknown with an amount");
    assert!(bad(&|e| {
        e.q = "unknown".into();
        e.micro = 0
    }));
    assert!(!bad(&|e| e.kind = "withdraw".into()));
    assert!(!bad(&|e| e.covers = vec![new_id()]), "covers on a spend");
    let mut t = ev(&a, "topup", 0, 5);
    assert!(!t.check(&a), "a zero top-up");
    t.micro = 1;
    assert!(t.check(&a));
    let mut c = ev(&a, "correct", 10, 9);
    let (x, y) = (new_id(), new_id());
    c.covers = sorted(vec![x.clone(), y.clone()]);
    assert!(c.check(&a));
    c.heads = vec![x.clone()];
    assert!(c.check(&a));
    c.heads = vec![new_id()];
    assert!(!c.check(&a), "a head it doesn't cover");
    c.heads.clear();
    c.covers.reverse();
    assert!(!c.check(&a), "unsorted covers");
    c.covers = vec![c.id.clone()];
    assert!(!c.check(&a), "covers itself");
    let mut r = ev(&a, "rotate", 10, 9);
    assert!(!r.check(&a), "rotate without a target");
    r.to = a.clone();
    assert!(!r.check(&a), "rotate to itself");
    r.to = new_id();
    assert!(r.check(&a));
    // Unknown fields and oversized files are refused.
    let mut j: serde_json::Value = serde_json::from_slice(&ok.bytes()).unwrap();
    j["model"] = "gpt".into();
    assert!(parse(&serde_json::to_vec(&j).unwrap(), &a).is_none());
    assert!(parse(&ok.bytes(), &a).is_some());
    let mut big = ok.bytes();
    big.splice(1..1, std::iter::repeat_n(b' ', MAX_EVENT_BYTES as usize));
    assert!(parse(&big, &a).is_none());
}

#[test]
fn records_hold_only_minimum_financial_metadata() {
    let a = new_id();
    let mut c = ev(&a, "correct", 10, 9);
    c.covers = vec![new_id()];
    c.marks = c.covers.clone();
    for e in [ev(&a, "open", 1, 1), ev(&a, "spend", 2, 2), c] {
        let j: serde_json::Value = serde_json::from_slice(&e.bytes()).unwrap();
        let keys: BTreeSet<&str> = j.as_object().unwrap().keys().map(String::as_str).collect();
        let allowed: BTreeSet<&str> = ["v", "id", "account", "kind", "micro", "cur", "at", "q", "ref", "heads", "covers", "marks"].into();
        assert!(keys.is_subset(&allowed), "{keys:?}");
        assert!(e.bytes().len() < 400);
    }
}

/* ---------------- merge ---------------- */

#[test]
fn merge_sums_exactly_and_ignores_order() {
    let a = new_id();
    let mut v = vec![ev(&a, "open", 20_000_000, 1), ev(&a, "topup", 5_000_000, 2), ev(&a, "topup", 1, 3)];
    let mut spent = 0;
    for i in 0..50 {
        let m = 12_345 + i * 7;
        spent += m;
        v.push(ev(&a, "spend", m, 10 + i as u64));
    }
    let base = figure(&a, &set(&v), &BTreeSet::new());
    assert!(base.complete(), "{:?}", base.issues);
    assert_eq!(base.balance, 25_000_001 - spent);
    assert_eq!(base.spent, spent);
    assert_eq!(base.added, 25_000_001);
    for seed in 1..20 {
        let mut w = v.clone();
        shuffle(&mut w, seed);
        // Duplicates delivered again change nothing.
        w.extend(v.iter().take(5).cloned());
        assert_eq!(figure(&a, &set(&w), &BTreeSet::new()), base);
    }
}

#[test]
fn opening_balance_and_unknown_spend() {
    let a = new_id();
    let f = figure(&a, &set(&[ev(&a, "spend", 5, 1)]), &BTreeSet::new());
    assert!(!f.opened && f.issues.contains(&"noopen".to_string()));
    let f = figure(&a, &set(&[ev(&a, "open", 5, 1), ev(&a, "open", 7, 2)]), &BTreeSet::new());
    assert!(f.issues.contains(&"opens".to_string()), "two openings");
    let mut u = ev(&a, "spend", 0, 3);
    u.q = "unknown".into();
    let f = figure(&a, &set(&[ev(&a, "open", 5, 1), u]), &BTreeSet::new());
    assert_eq!((f.unknown, f.balance), (1, 5));
    assert!(f.complete(), "unknown spend is shown as uncertain, not as an incomplete merge");
}

#[test]
fn corrections_cover_named_events_and_later_ones_count_once() {
    let a = new_id();
    let o = ev(&a, "open", 10_000_000, 1);
    let s1 = ev(&a, "spend", 1_000, 2);
    let mut c = ev(&a, "correct", 8_000_000, 10);
    c.covers = sorted(vec![o.id.clone(), s1.id.clone()]);
    let s2 = ev(&a, "spend", 500, 20);
    let t = ev(&a, "topup", 2_000_000, 21);
    let f = figure(&a, &set(&[o.clone(), s1.clone(), c.clone(), s2.clone(), t.clone()]), &BTreeSet::new());
    assert!(f.complete(), "{:?}", f.issues);
    assert_eq!(f.balance, 8_000_000 - 500 + 2_000_000);
    assert_eq!(f.heads, vec![c.id.clone()]);
    // A spend made before the correction but delivered after it: uncertain, flagged as late.
    let late = ev(&a, "spend", 700, 5);
    let f = figure(&a, &set(&[o.clone(), s1.clone(), c.clone(), s2.clone(), late.clone()]), &BTreeSet::new());
    assert!(f.issues.contains(&"late".to_string()));
    assert_eq!(f.balance, 8_000_000 - 500 - 700, "counted once, never twice");
    // Two corrections that didn't see each other: branches until one covers both.
    let mut c2 = ev(&a, "correct", 7_000_000, 11);
    c2.covers = c.covers.clone();
    let evs = [o.clone(), s1.clone(), c.clone(), c2.clone(), s2.clone()];
    let f = figure(&a, &set(&evs), &BTreeSet::new());
    assert!(f.issues.contains(&"branches".to_string()));
    assert_eq!(f.heads.len(), 2);
    let mut r = ev(&a, "correct", 6_000_000, 30);
    r.covers = sorted(evs.iter().map(|e| e.id.clone()).collect());
    r.heads = sorted(vec![c.id.clone(), c2.id.clone()]);
    assert!(r.check(&a));
    let mut all = evs.to_vec();
    all.push(r.clone());
    let f = figure(&a, &set(&all), &BTreeSet::new());
    assert!(f.complete(), "{:?}", f.issues);
    assert_eq!((f.balance, f.heads.clone()), (6_000_000, vec![r.id.clone()]));
}

#[test]
fn conflicting_contents_are_excluded_until_corrected() {
    let a = new_id();
    let o = ev(&a, "open", 100, 1);
    let s = ev(&a, "spend", 10, 2);
    let mut conflicts = BTreeSet::new();
    conflicts.insert(s.id.clone());
    let f = figure(&a, &set(std::slice::from_ref(&o)), &conflicts);
    assert!(f.issues.contains(&"conflict".to_string()));
    let mut c = ev(&a, "correct", 80, 5);
    c.covers = sorted(vec![o.id.clone(), s.id.clone()]);
    let f = figure(&a, &set(&[o, c]), &conflicts);
    assert!(f.complete() && f.balance == 80, "{:?}", f.issues);
}

/* ---------------- folder I/O ---------------- */

#[test]
fn writing_never_replaces_and_reads_back() {
    let f = folder();
    let a = new_id();
    std::fs::create_dir_all(account_dir(&f, &a)).unwrap();
    let e = ev(&a, "spend", 9, 4);
    assert_eq!(write_event(&f, &e).unwrap(), Wrote::New);
    assert_eq!(write_event(&f, &e).unwrap(), Wrote::Same);
    let mut other = e.clone();
    other.micro = 10;
    assert_eq!(write_event(&f, &other).unwrap(), Wrote::Conflict);
    let on_disk: Event = serde_json::from_slice(&std::fs::read(account_dir(&f, &a).join(format!("{}.json", e.id))).unwrap()).unwrap();
    assert_eq!(on_disk, e, "never replaced");
    let mut marker = e.clone();
    marker.q = "unknown".into();
    marker.micro = 0;
    assert_eq!(write_event(&f, &marker).unwrap(), Wrote::Superseded);
    // No temporary files are left.
    assert!(files(&f, &a).iter().all(|p| !p.file_name().unwrap().to_string_lossy().starts_with('.')));
    // A missing folder is an error (never created).
    let gone = format!("{f}-missing");
    assert!(write_event(&gone, &e).is_err());
    assert!(!Path::new(&gone).exists());
}

/* ---------------- installations ---------------- */

#[test]
fn three_installations_converge_on_one_account() {
    let f = folder();
    let (a, b, c) = (Inst::new("tagA"), Inst::new("tagB"), Inst::new("tagC"));
    account(&f, &a, 50 * usage::MICRO, &[&b, &c]);
    // Joining adds no balance and no history.
    assert_eq!(b.outbox(), 0);
    let mut total = 0;
    std::thread::scope(|s| {
        let hs: Vec<_> = [&a, &b, &c]
            .into_iter()
            .map(|i| {
                s.spawn(move || {
                    let mut t = 0;
                    for k in 0..15 {
                        t += i.spend(100_000 + k, 50_000);
                        // Simultaneous publication from every installation.
                        i.sync();
                    }
                    t
                })
            })
            .collect();
        for h in hs {
            total += h.join().unwrap();
        }
    });
    for i in [&a, &b, &c] {
        i.sync();
    }
    for i in [&a, &b, &c] {
        i.sync();
        let g = i.fig();
        assert!(g.complete(), "{:?}", g.issues);
        assert_eq!(g.balance, 50 * usage::MICRO - total, "exact integer total");
        assert_eq!(g.records, 46, "one open + 45 spends, none twice");
        assert_eq!(i.outbox(), 0);
        let v = i.view();
        assert_eq!(v.mode, "shared");
        assert!(v.verified.is_some());
    }
    assert_eq!(a.fig().head, b.fig().head);
    assert_eq!(b.fig().head, c.fig().head);
}

#[test]
fn shuffled_replicated_delivery_converges() {
    // Each installation has its own replica of the folder; a "sync tool" copies files between
    // them in random order, with duplicate conflict copies.
    let (fa, fb) = (folder(), folder());
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    let acct = account(&fa, &a, 10 * usage::MICRO, &[]);
    a.sync();
    std::fs::create_dir_all(account_dir(&fb, &acct)).unwrap();
    join(&mut b.b(), IDENT, &b.cred, &fb, &acct, &day()).unwrap();
    let mut total = 0;
    for k in 0..10 {
        total += a.spend(1000 + k, 10);
        total += b.spend(2000 + k, 10);
    }
    a.sync();
    b.sync();
    let copy = |from: &str, to: &str, seed: u64, conflict: bool| {
        let mut v = files(from, &acct);
        shuffle(&mut v, seed);
        for (n, p) in v.iter().enumerate() {
            let name = p.file_name().unwrap().to_string_lossy().to_string();
            let dest = account_dir(to, &acct).join(&name);
            if !dest.exists() {
                std::fs::copy(p, &dest).unwrap();
            } else if conflict && n % 3 == 0 {
                let alt = name.replace(".json", ".sync-conflict-20261214-000000-ABC.json");
                std::fs::copy(p, account_dir(to, &acct).join(alt)).unwrap();
            }
            if n % 4 == 0 {
                // Partial delivery is seen part way: never double counted, possibly incomplete.
                let _ = (a.sync(), b.sync());
            }
        }
    };
    copy(&fa, &fb, 7, false);
    copy(&fb, &fa, 11, true);
    copy(&fa, &fb, 13, true);
    a.sync();
    b.sync();
    let (ga, gb) = (a.fig(), b.fig());
    assert!(ga.complete() && gb.complete(), "{:?} {:?}", ga.issues, gb.issues);
    assert_eq!(ga.balance, 10 * usage::MICRO - total);
    assert_eq!(ga.balance, gb.balance);
    assert_eq!(ga.head, gb.head);
}

#[test]
fn separate_accounts_never_mix() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    account(&f, &a, 5 * usage::MICRO, &[]);
    account(&f, &b, 7 * usage::MICRO, &[]);
    let x = a.spend(10, 10);
    let y = b.spend(20, 20);
    a.sync();
    b.sync();
    assert_eq!(a.fig().balance, 5 * usage::MICRO - x);
    assert_eq!(b.fig().balance, 7 * usage::MICRO - y);
    assert_eq!(list_accounts(&f).len(), 2);
}

#[test]
fn offline_restart_and_folder_return() {
    let parent = dir("offline");
    let f = parent.join("shared").to_string_lossy().to_string();
    std::fs::create_dir_all(&f).unwrap();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 3 * usage::MICRO, &[]);
    a.sync();
    // The folder goes away (unplugged drive): records stay queued, the last complete figures stay.
    let away = parent.join("away");
    std::fs::rename(&f, &away).unwrap();
    let x = a.spend(100, 100);
    let r = a.sync();
    assert!(r.failed);
    assert_eq!(a.outbox(), 1);
    let v = a.view();
    assert!(!v.error.is_empty());
    assert!(v.verified.is_some(), "verified figures kept");
    assert!(!Path::new(&f).exists(), "the chosen folder is never recreated");
    // Restart while offline: the queue is in the usage file.
    let a2 = a.restart();
    assert_eq!(a2.outbox(), 1);
    std::fs::rename(&away, &f).unwrap();
    a2.sync();
    assert_eq!(a2.outbox(), 0);
    let g = a2.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, 3 * usage::MICRO - x);
    assert_eq!(files(&f, &acct).len(), 2);
}

#[test]
fn interrupted_request_reconciles_with_an_unknown_marker() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 3 * usage::MICRO, &[]);
    let t = a.begin();
    assert!(t.share.is_some());
    // The app stops before the request ends; the next start settles it as unknown.
    let a2 = a.restart();
    a2.sync();
    let g = a2.fig();
    assert_eq!((g.unknown, g.balance), (1, 3 * usage::MICRO));
    let v = a2.view();
    let bal = as_balance(&v, &usage::BalanceView::default()).unwrap();
    assert!(bal.shared && bal.uncertain);
    // The same ticket can't be settled twice in the restarted book.
    assert_eq!(a2.b().finish(&t, &done(1, 1)).kind, "duplicate");
}

#[test]
fn restored_backup_keeps_ids_and_never_double_counts() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 3 * usage::MICRO, &[]);
    a.sync();
    let backup = std::fs::read(a.home.join("ai-usage.json")).unwrap();
    let t = a.begin();
    let pending = std::fs::read(a.home.join("ai-usage.json")).unwrap();
    let x = a.b().finish(&t, &done(500, 500)).micro.unwrap();
    a.sync();
    // An older backup is restored: the request is pending again and settles as unknown under the
    // same ID, which the folder's real settlement supersedes.
    std::fs::write(a.home.join("ai-usage.json"), &pending).unwrap();
    let a2 = a.restart();
    a2.sync();
    assert_eq!(a2.outbox(), 0);
    let g = a2.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!((g.balance, g.unknown, g.conflicts), (3 * usage::MICRO - x, 0, 0));
    // An even older backup (before the request) changes nothing shared.
    std::fs::write(a.home.join("ai-usage.json"), &backup).unwrap();
    let a3 = a.restart();
    a3.sync();
    assert_eq!(a3.fig().balance, 3 * usage::MICRO - x);
}

#[test]
fn key_replacement_pauses_the_link_until_confirmed() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 3 * usage::MICRO, &[]);
    let new_key = Inst { cred: "tagA2".into(), ..a.restart() };
    assert!(new_key.begin().share.is_none(), "a new key counts locally only");
    assert_eq!(new_key.view().mode, "paused");
    assert!(as_balance(&new_key.view(), &usage::BalanceView::default()).is_none());
    assert!(topup(&mut new_key.b(), IDENT, &new_key.cred, 1, &day()).is_err());
    confirm(&mut new_key.b(), IDENT, &new_key.cred, &day()).unwrap();
    assert!(new_key.begin().share.is_some());
    // A missing key record never links.
    assert!(target_for(&new_key.b().data, IDENT, usage::NO_TAG).is_none());
}

#[test]
fn mode_and_folder_switches_keep_queued_records_bound() {
    let (f1, f2) = (folder(), folder());
    let a = Inst::new("tagA");
    let acct1 = account(&f1, &a, 3 * usage::MICRO, &[]);
    a.spend(10, 10);
    // Back to local before anything was published: the queue still goes to the first folder.
    leave(&mut a.b(), IDENT, &day()).unwrap();
    assert!(a.begin().share.is_none());
    assert_eq!(a.view().mode, "local");
    let acct2 = account(&f2, &a, 4 * usage::MICRO, &[]);
    a.sync();
    assert_eq!(files(&f1, &acct1).len(), 2);
    assert_eq!(files(&f2, &acct2).len(), 1);
    assert_eq!(a.outbox(), 0);
    // The local ledger was kept throughout.
    assert!(a.b().summary(&day()).month.requests >= 1);
}

#[test]
fn malformed_missing_and_limits_mark_the_estimate_incomplete() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 3 * usage::MICRO, &[]);
    let x = a.spend(10, 10);
    a.sync();
    let good = a.fig();
    assert!(good.complete());
    let d = account_dir(&f, &acct);
    std::fs::write(d.join(format!("{}.json", new_id())), b"{not json").unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.issues.contains(&"malformed".to_string()));
    assert_eq!(g.balance, 3 * usage::MICRO - x, "a bad file never changes the figures");
    assert_eq!(a.view().verified.unwrap().head, good.head, "the verified figures are kept");
    // A record read earlier disappears: missing until a correction accounts for it.
    for p in files(&f, &acct) {
        if std::fs::read(&p).unwrap().starts_with(b"{not") {
            std::fs::remove_file(&p).unwrap();
        }
    }
    let spend_file = files(&f, &acct).into_iter().find(|p| std::fs::read_to_string(p).unwrap().contains("\"spend\"")).unwrap();
    std::fs::remove_file(spend_file).unwrap();
    a.sync();
    assert!(a.fig().issues.contains(&"missing".to_string()));
    a.correct(2 * usage::MICRO).unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, 2 * usage::MICRO);
}

#[test]
fn reads_are_bounded_per_pass_and_cached() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, usage::MICRO, &[]);
    a.sync();
    for i in 0..(MAX_READ_PER_PASS + 50) {
        write_event(&f, &ev(&acct, "spend", 1, 10 + i as u64)).unwrap();
    }
    let r = run_once(&a.book, &a.eng, &day());
    assert!(r.backlog);
    assert!(a.fig().issues.contains(&"backlog".to_string()));
    let r = run_once(&a.book, &a.eng, &day());
    assert!(!r.backlog);
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, usage::MICRO - (MAX_READ_PER_PASS as i64 + 50));
    // Cached: a restart reads nothing again (the cache file has every record).
    let a2 = a.restart();
    assert!(!run_once(&a2.book, &a2.eng, &day()).backlog);
}

#[test]
fn outbox_capacity_counts_lost_spend_and_admission_continues() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, usage::MICRO, &[]);
    {
        let mut b = a.b();
        let acct = b.data.shared_links[IDENT].account.clone();
        while b.data.shared_outbox.len() < MAX_OUTBOX {
            let e = ev(&acct, "topup", 1, 5);
            assert!(try_queue(&mut b.data, &f, e));
        }
    }
    // The request is admitted and settled locally; its shared record couldn't be queued.
    let t = a.begin();
    assert!(t.share.is_some());
    a.b().finish(&t, &done(10, 10));
    assert_eq!(a.b().data.shared_lost.values().sum::<u64>(), 1);
    assert!(a.view().outbox_full);
    assert!(a.fig().issues.contains(&"lost".to_string()));
    assert!(topup(&mut a.b(), IDENT, &a.cred, 1, &day()).is_err(), "owner actions are refused, not lost");
    // Recovery: the folder takes the queue, then a correction reconciles the lost request.
    for _ in 0..10 {
        a.sync();
    }
    assert_eq!(a.outbox(), 0);
    a.correct(usage::MICRO / 2).unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, usage::MICRO / 2);
}

#[test]
fn concurrent_corrections_and_late_spend() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    account(&f, &a, 10 * usage::MICRO, &[&b]);
    a.sync();
    b.sync();
    // B spends without publishing while A and B both correct.
    b.spend(1000, 1000);
    a.correct(9 * usage::MICRO).unwrap();
    // B's correction covers its own queued spend; A's doesn't know it.
    b.correct(8 * usage::MICRO).unwrap();
    a.sync();
    b.sync();
    a.sync();
    let g = a.fig();
    assert!(g.issues.contains(&"branches".to_string()), "{:?}", g.issues);
    // A replacement covering both heads resolves it.
    a.correct(7 * usage::MICRO).unwrap();
    a.sync();
    b.sync();
    let (ga, gb) = (a.fig(), b.fig());
    assert!(ga.complete() && gb.complete(), "{:?} {:?}", ga.issues, gb.issues);
    assert_eq!((ga.balance, gb.balance), (7 * usage::MICRO, 7 * usage::MICRO));
    // A spend after the correction counts once.
    let y = b.spend(10, 10);
    b.sync();
    a.sync();
    assert_eq!(a.fig().balance, 7 * usage::MICRO - y);
}

#[test]
fn corrections_need_the_figures_the_owner_saw() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    account(&f, &a, 10 * usage::MICRO, &[&b]);
    a.sync();
    let seen = a.fig().head;
    b.spend(10, 10);
    b.sync();
    let l = a.b().data.shared_links[IDENT].clone();
    let m = merge_now(&a.book, &a.eng, &l.account, &l.folder, &day()).unwrap();
    assert!(correct(&mut a.b(), IDENT, &a.cred, 1, &seen, &m, usage::now_ms(), &day()).is_err(), "new records since");
    assert!(correct(&mut a.b(), IDENT, &a.cred, 1, &m.figures.head, &m, usage::now_ms() - RECENT_MERGE_MS - 1, &day()).is_err(), "an old merge");
    assert!(correct(&mut a.b(), IDENT, &a.cred, 1, &m.figures.head, &m, usage::now_ms(), &day()).is_ok());
}

#[test]
fn rotation_carries_a_reconciled_balance_and_keeps_old_records() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    let old = account(&f, &a, 10 * usage::MICRO, &[&b]);
    let x = a.spend(100, 100);
    a.sync();
    let l = a.b().data.shared_links[IDENT].clone();
    let m = merge_now(&a.book, &a.eng, &l.account, &l.folder, &day()).unwrap();
    let new = prepare_account(&f).unwrap();
    rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!((g.balance, g.rotated_from.clone()), (10 * usage::MICRO - x, old.clone()));
    assert_eq!(files(&f, &old).len(), 3, "old records kept");
    // B is still on the old account: its later spend there is flagged.
    b.spend(10, 10);
    b.sync();
    let gb = b.fig();
    assert!(gb.issues.contains(&"afterRotation".to_string()), "{:?}", gb.issues);
    assert_eq!(gb.rotated_to, new);
}

#[test]
fn storage_failure_never_blocks_admission() {
    let a = Inst::new("tagA");
    let parent = dir("gone");
    let f = parent.join("x").to_string_lossy().to_string();
    std::fs::create_dir_all(&f).unwrap();
    account(&f, &a, usage::MICRO, &[]);
    std::fs::remove_dir_all(&parent).unwrap();
    for _ in 0..5 {
        let t = a.begin();
        assert!(t.share.is_some());
        a.b().finish(&t, &done(1, 1));
    }
    assert!(a.sync().failed);
    assert_eq!(a.outbox(), 6);
}

#[test]
fn shared_files_hold_no_sensitive_bytes() {
    let f = folder();
    let a = Inst::new("SENTINELTAG0123");
    let acct = account(&f, &a, usage::MICRO, &[]);
    a.spend(100, 100);
    a.sync();
    let home = a.home.to_string_lossy().to_string();
    for p in files(&f, &acct) {
        let s = std::fs::read_to_string(&p).unwrap();
        for bad in ["SENTINEL", IDENT, "gpt", &home, "model", "provider"] {
            assert!(!s.contains(bad), "{bad} in {s}");
        }
    }
}

#[test]
fn stored_state_is_validated_on_load() {
    let mut d = Data::default();
    d.shared_links.insert("x".into(), Link { account: "bad".into(), folder: "f".into(), ..Link::default() });
    let a = new_id();
    d.shared_outbox.push(Queued { folder: "f".into(), event: ev(&a, "spend", -5, 1), sent: false });
    d.shared_outbox.push(Queued { folder: "f".into(), event: ev(&a, "spend", 5, 1), sent: false });
    d.shared_lost.insert("nope".into(), 1);
    assert!(validate(&mut d));
    assert!(d.shared_links.is_empty() && d.shared_lost.is_empty());
    assert_eq!(d.shared_outbox.len(), 1);
}

#[test]
fn worker_is_coalesced() {
    let f = folder();
    let a: &'static Inst = Box::leak(Box::new(Inst::new("tagA")));
    account(&f, a, usage::MICRO, &[]);
    let book: &'static Mutex<Book> = &a.book;
    let eng: &'static Engine = &a.eng;
    for _ in 0..20 {
        kick_in(book, eng);
    }
    for _ in 0..200 {
        if !eng.syncing() && a.outbox() == 0 {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    assert!(!eng.syncing());
    assert_eq!(a.outbox(), 0);
}

#[test]
fn folder_checks() {
    assert!(check_folder("").is_err());
    assert!(check_folder("relative").is_err());
    assert!(check_folder(&format!("{}-nope", folder())).is_err());
    let f = folder();
    assert!(check_folder(&f).is_ok());
}

/* ---------------- re-review: containment and safe publication ---------------- */

#[cfg(windows)]
fn junction(link: &Path, target: &Path) {
    let bs = |p: &Path| p.to_string_lossy().replace('/', "\\");
    let out = std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(bs(link)).arg(bs(target)).output().unwrap();
    assert!(out.status.success(), "mklink failed: {}", String::from_utf8_lossy(&out.stderr));
}

fn empty(p: &Path) -> bool {
    std::fs::read_dir(p).map(|mut r| r.next().is_none()).unwrap_or(true)
}

#[cfg(windows)]
#[test]
fn redirected_folders_are_refused_for_scan_publish_create_and_export() {
    // The account's folder is replaced by a junction leading outside the chosen folder.
    let f = folder();
    let outside = dir("outside");
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 5 * usage::MICRO, &[]);
    a.spend(10, 10);
    std::fs::remove_dir(account_dir(&f, &acct)).unwrap();
    junction(&account_dir(&f, &acct), &outside);
    let r = a.sync();
    assert!(r.failed);
    assert_eq!(a.outbox(), 2, "queued records kept");
    assert!(empty(&outside), "nothing written through the junction");
    let v = a.view();
    assert_eq!(v.error, reason(REDIRECTED));
    assert!(v.figures.unwrap().unreadable, "nothing read through the junction");
    let l = a.b().data.shared_links[IDENT].clone();
    assert_eq!(merge_now(&a.book, &a.eng, &l.account, &l.folder, &day()).unwrap_err(), reason(REDIRECTED));
    let b = Inst::new("tagB");
    assert_eq!(join(&mut b.b(), IDENT, &b.cred, &f, &acct, &day()).unwrap_err(), reason(REDIRECTED));
    // A record placed outside and reached through the junction is never read.
    std::fs::write(outside.join("x.json"), ev(&acct, "topup", 9, 5).bytes()).unwrap();
    a.sync();
    assert_eq!(a.fig().added, 5 * usage::MICRO, "only this PC's queued opening balance");

    // The accounting folder itself is a junction: create, list and export are refused.
    let f2 = folder();
    let outside2 = dir("outside2");
    junction(&Path::new(&f2).join(DIR), &outside2);
    assert_eq!(prepare_account(&f2).unwrap_err(), reason(REDIRECTED));
    assert!(list_accounts(&f2).is_empty());
    assert_eq!(export(&a.book, &f2, &day()).unwrap_err(), reason(REDIRECTED));
    assert!(write_event(&f2, &ev(&acct, "topup", 1, 5)).is_err());
    assert!(empty(&outside2), "nothing created through the junction");

    // A healthy folder still works, and the queue drains there once the folder is fixed.
    std::fs::remove_dir(account_dir(&f, &acct)).unwrap();
    std::fs::create_dir(account_dir(&f, &acct)).unwrap();
    a.sync();
    assert_eq!(a.outbox(), 0);
    assert!(a.fig().complete());
}

fn set_pin_hook(f: Option<Box<dyn FnMut(u8, &Path)>>) {
    PIN_HOOK.with(|h| *h.borrow_mut() = f);
}

/// Every file and folder beneath `p` (its own name included), for "nothing changed here" checks.
fn tree(p: &Path) -> Vec<(PathBuf, u64)> {
    let mut v = Vec::new();
    if let Ok(rd) = std::fs::read_dir(p) {
        for e in rd.flatten() {
            let m = std::fs::symlink_metadata(e.path()).unwrap();
            v.push((e.path(), m.len()));
            if m.is_dir() {
                v.extend(tree(&e.path()));
            }
        }
    }
    v.sort();
    v
}

#[cfg(windows)]
#[test]
fn a_folder_changed_after_its_check_is_never_written_through() {
    // 1. The account's folder is swapped for a junction after it was checked but before it is held.
    let f = folder();
    let outside = dir("outside");
    std::fs::write(outside.join("keep.txt"), b"outside").unwrap();
    let before = tree(&outside);
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 5 * usage::MICRO, &[]);
    a.spend(10, 10);
    let ad = account_dir(&f, &acct);
    let moved = Path::new(&f).join(DIR).join("moved");
    let (ad2, moved2, out2) = (ad.clone(), moved.clone(), outside.clone());
    let mut swapped = 0;
    set_pin_hook(Some(Box::new(move |stage, p| {
        if stage == 1 && swapped == 0 && p.file_name() == ad2.file_name() {
            std::fs::rename(&ad2, &moved2).unwrap();
            junction(&ad2, &out2);
            swapped += 1;
        }
    })));
    let r = run_once(&a.book, &a.eng, &day());
    set_pin_hook(None);
    assert!(r.failed);
    assert_eq!(a.outbox(), 2, "queued records kept");
    assert_eq!(tree(&outside), before, "nothing created, written, moved or removed outside");
    assert!(empty(&moved), "nothing written to the folder that was moved away either");
    assert_eq!(a.view().error, reason(REDIRECTED));
    std::fs::remove_dir(&ad).unwrap();
    std::fs::rename(&moved, &ad).unwrap();
    a.sync();
    assert_eq!(a.outbox(), 0, "drains once the folder is put back");
    assert!(a.fig().complete());

    // 2. The accounting folder above it is swapped for a junction to a folder that has an account
    //    folder of the same name.
    let f = folder();
    let outside = dir("outside");
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 5 * usage::MICRO, &[]);
    std::fs::create_dir(outside.join(&acct)).unwrap();
    let before = tree(&outside);
    let top = Path::new(&f).join(DIR);
    let away = Path::new(&f).join("away");
    let (top2, away2, out2) = (top.clone(), away.clone(), outside.clone());
    let mut swapped = 0;
    set_pin_hook(Some(Box::new(move |stage, p| {
        if stage == 1 && swapped == 0 && p.file_name() == top2.file_name() {
            std::fs::rename(&top2, &away2).unwrap();
            junction(&top2, &out2);
            swapped += 1;
        }
    })));
    let r = run_once(&a.book, &a.eng, &day());
    set_pin_hook(None);
    assert!(r.failed);
    assert_eq!(a.outbox(), 1);
    assert_eq!(tree(&outside), before, "nothing written through the swapped accounting folder");
    assert!(empty(&away.join(&acct)));

    // 3. Once the account's folder is held, swapping it (or any folder above it) is refused by the
    //    system, and the record is written where it was checked.
    let f = folder();
    let outside = dir("outside");
    let before = tree(&outside);
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 5 * usage::MICRO, &[]);
    let ad = account_dir(&f, &acct);
    let (ad2, root2) = (ad.clone(), PathBuf::from(&f));
    let refused = std::rc::Rc::new(std::cell::Cell::new(0));
    let r2 = refused.clone();
    set_pin_hook(Some(Box::new(move |stage, _| {
        if stage == 2 {
            for p in [ad2.clone(), ad2.parent().unwrap().to_path_buf(), root2.clone()] {
                let to = p.with_file_name("swapped-away");
                if std::fs::rename(&p, &to).is_err() {
                    r2.set(r2.get() + 1);
                } else {
                    std::fs::rename(&to, &p).unwrap();
                }
            }
        }
    })));
    a.sync();
    set_pin_hook(None);
    assert_eq!(refused.get(), 3, "the account folder, the accounting folder and the chosen folder were all held");
    assert_eq!(a.outbox(), 0);
    assert_eq!(files(&f, &acct).len(), 1, "the opening balance, written inside");
    assert_eq!(tree(&outside), before);
    // Released afterwards: the folders can be renamed again.
    std::fs::rename(&ad, ad.with_file_name("renamed")).unwrap();
}

#[test]
fn competing_publication_through_the_fallback_never_replaces() {
    for mode in [0u8, 1] {
        for round in 0..20 {
            let f = folder();
            let acct = new_id();
            std::fs::create_dir_all(account_dir(&f, &acct)).unwrap();
            let base = ev(&acct, "spend", 1, 7);
            // Half the rounds race identical copies, half different contents under one ID.
            let same = round % 2 == 0;
            let n = 8;
            let barrier = std::sync::Barrier::new(n);
            let results: Vec<(Event, Wrote)> = std::thread::scope(|sc| {
                let hs: Vec<_> = (0..n)
                    .map(|k| {
                        let (f, barrier) = (&f, &barrier);
                        let mut e = base.clone();
                        if !same {
                            e.micro = 1 + k as i64;
                        }
                        sc.spawn(move || {
                            PLACE_MODE.with(|m| m.set(mode));
                            barrier.wait();
                            let w = write_event(f, &e).unwrap();
                            (e, w)
                        })
                    })
                    .collect();
                hs.into_iter().map(|h| h.join().unwrap()).collect()
            });
            let winners: Vec<&Event> = results.iter().filter(|r| r.1 == Wrote::New).map(|r| &r.0).collect();
            assert_eq!(winners.len(), 1, "mode {mode} round {round}: {results:?}");
            let other = if same { Wrote::Same } else { Wrote::Conflict };
            assert!(results.iter().filter(|r| r.1 != Wrote::New).all(|r| r.1 == other), "{results:?}");
            let on_disk: Event = serde_json::from_slice(&std::fs::read(account_dir(&f, &acct).join(format!("{}.json", base.id))).unwrap()).unwrap();
            assert_eq!(&on_disk, winners[0], "the first record stays");
            assert_eq!(files(&f, &acct).len(), 1, "no temporary files or extra names");
        }
    }
}

#[test]
fn no_safe_placement_keeps_the_queue_and_says_why() {
    let f = folder();
    let a = Inst::new("tagA");
    PLACE_MODE.with(|m| m.set(2));
    account(&f, &a, 5 * usage::MICRO, &[]);
    a.spend(10, 10);
    let r = a.sync();
    assert!(r.failed);
    assert_eq!(a.outbox(), 2);
    assert_eq!(a.view().error, reason(UNSAFE));
    assert!(files(&f, &a.b().data.shared_links[IDENT].account.clone()).is_empty(), "nothing placed, no temporary files");
    assert_eq!(export(&a.book, &folder(), &day()).unwrap_err(), reason(UNSAFE));
    PLACE_MODE.with(|m| m.set(1));
    a.sync();
    assert_eq!(a.outbox(), 0, "drains once a safe placement works");
    assert!(a.view().error.is_empty());
    PLACE_MODE.with(|m| m.set(0));
}

/* ---------------- re-review: markers and final settlements ---------------- */

/// A marker and the final settlement for one request (same ID).
fn marker_and_final(acct: &str, micro: i64) -> (Event, Event) {
    let fin = ev(acct, "spend", micro, 50);
    let mut m = fin.clone();
    m.q = "unknown".into();
    m.micro = 0;
    m.at = 40;
    (m, fin)
}

#[test]
fn markers_and_final_settlements_converge_in_any_order() {
    let mut seen_orders = BTreeSet::new();
    for seed in 1..=24u64 {
        let f = folder();
        let a = Inst::new("tagA");
        let acct = account(&f, &a, 10 * usage::MICRO, &[]);
        a.sync();
        let (m, fin) = marker_and_final(&acct, 3);
        let mut m2 = m.clone();
        m2.at = 45; // a second restart's marker
        let mut order = vec![m.clone(), fin.clone(), fin.clone(), m2.clone(), m.clone()];
        shuffle(&mut order, seed);
        seen_orders.insert(order.iter().map(|e| if e.marker() { 'm' } else { 'f' }).collect::<String>());
        for e in &order {
            write_event(&f, e).unwrap();
        }
        let main = account_dir(&f, &acct).join(format!("{}.json", fin.id));
        let first = std::fs::read(&main).unwrap();
        // Sync tools' duplicate copies of whatever is there.
        for p in files(&f, &acct).into_iter().filter(|p| p.to_string_lossy().contains(&fin.id)) {
            let name = p.file_name().unwrap().to_string_lossy().replace(".json", ".sync-conflict-20261214-000000-XYZ.json");
            std::fs::copy(&p, account_dir(&f, &acct).join(name)).unwrap();
        }
        a.sync();
        let g = a.fig();
        assert!(g.complete(), "seed {seed}: {:?}", g.issues);
        assert_eq!((g.balance, g.spent, g.unknown, g.conflicts), (10 * usage::MICRO - 3, 3, 0, 0), "seed {seed}");
        assert_eq!(std::fs::read(&main).unwrap(), first, "published records never change");
        // A different final under the same ID stays a conflict.
        let mut other = fin.clone();
        other.micro = 4;
        std::fs::write(account_dir(&f, &acct).join(format!("{}.sync-conflict-20261214-000001-OTH.json", fin.id)), other.bytes()).unwrap();
        a.sync();
        let g = a.fig();
        assert_eq!((g.conflicts, g.balance), (1, 10 * usage::MICRO), "seed {seed}");
    }
    assert!(seen_orders.len() > 6, "orders covered: {seen_orders:?}");
}

#[test]
fn markers_and_finals_converge_across_shuffled_replicas() {
    let (fa, fb) = (folder(), folder());
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    let acct = account(&fa, &a, 10 * usage::MICRO, &[]);
    a.sync();
    std::fs::create_dir_all(account_dir(&fb, &acct)).unwrap();
    for p in files(&fa, &acct) {
        std::fs::copy(&p, account_dir(&fb, &acct).join(p.file_name().unwrap())).unwrap();
    }
    join(&mut b.b(), IDENT, &b.cred, &fb, &acct, &day()).unwrap();
    let mut total = 0;
    for k in 0..12i64 {
        let (m, fin) = marker_and_final(&acct, 100 + k);
        total += 100 + k;
        // Replica A got the marker first, replica B the settlement first (alternating).
        let (x, y) = if k % 2 == 0 { (&fa, &fb) } else { (&fb, &fa) };
        write_event(x, &m).unwrap();
        write_event(x, &fin).unwrap();
        write_event(y, &fin).unwrap();
        write_event(y, &m).unwrap();
    }
    for (seed, (from, to)) in [(3u64, (&fa, &fb)), (5, (&fb, &fa)), (9, (&fa, &fb))] {
        let mut v = files(from, &acct);
        shuffle(&mut v, seed);
        for (n, p) in v.iter().enumerate() {
            let name = p.file_name().unwrap().to_string_lossy().to_string();
            let dest = account_dir(to, &acct).join(&name);
            if !dest.exists() {
                std::fs::copy(p, &dest).unwrap();
            } else if std::fs::read(&dest).unwrap() != std::fs::read(p).unwrap() || n % 3 == 0 {
                let alt = name.replace(".json", &format!(".sync-conflict-{seed}-{n}.json"));
                std::fs::copy(p, account_dir(to, &acct).join(alt)).unwrap();
            }
            if n % 5 == 0 {
                let _ = (a.sync(), b.sync());
            }
        }
    }
    a.sync();
    b.sync();
    let (ga, gb) = (a.fig(), b.fig());
    assert!(ga.complete() && gb.complete(), "{:?} {:?}", ga.issues, gb.issues);
    assert_eq!(ga.balance, 10 * usage::MICRO - total);
    assert_eq!((ga.balance, ga.spent, ga.unknown), (gb.balance, gb.spent, gb.unknown));
}

/* ---------------- re-review: corrections bound to what was seen ---------------- */

#[test]
fn a_settlement_between_merge_and_commit_is_a_stale_view() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    let seen = a.fig().head;
    let m = a.merge();
    assert_eq!(m.figures.head, seen, "nothing changed yet");
    // A request settles (queued locally) after the merge, before the owner commits.
    a.spend(10, 10);
    assert_eq!(correct(&mut a.b(), IDENT, &a.cred, 1, &seen, &m, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
    // So does one this PC couldn't queue (lost).
    a.sync();
    let seen = a.fig().head;
    let m = a.merge();
    {
        let acct = a.b().data.shared_links[IDENT].account.clone();
        let mut b = a.b();
        b.data.shared_lost.insert(acct, 1);
    }
    assert_eq!(correct(&mut a.b(), IDENT, &a.cred, 1, &seen, &m, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
    a.b().data.shared_lost.clear();
    // After a refresh the correction covers exactly what was merged.
    a.sync();
    let seen = a.fig().head;
    let m = a.merge();
    correct(&mut a.b(), IDENT, &a.cred, 2 * usage::MICRO, &seen, &m, usage::now_ms(), &day()).unwrap();
    let q = a.b().data.shared_outbox.iter().find(|q| q.event.kind == "correct").cloned().unwrap();
    assert_eq!(q.event.covers, m.ids.iter().cloned().collect::<Vec<_>>());
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, 2 * usage::MICRO);
}

#[test]
fn a_changed_record_or_new_conflict_under_a_known_id_changes_the_view() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 10 * usage::MICRO, &[]);
    a.spend(10, 10);
    a.sync();
    let seen = a.fig().head;
    let spend = files(&f, &acct).into_iter().find(|p| serde_json::from_slice::<Event>(&std::fs::read(p).unwrap()).unwrap().kind == "spend").unwrap();
    let mut e: Event = serde_json::from_slice(&std::fs::read(&spend).unwrap()).unwrap();
    // A sync conflict copy with different contents under the same ID.
    e.micro += 1;
    let alt = spend.to_string_lossy().replace(".json", ".sync-conflict-1.json");
    std::fs::write(&alt, e.bytes()).unwrap();
    let m = a.merge();
    assert_ne!(m.figures.head, seen);
    assert_eq!(correct(&mut a.b(), IDENT, &a.cred, 1, &seen, &m, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
    // Same ID, contents replaced in place (no new ID, same count of records).
    std::fs::remove_file(&alt).unwrap();
    a.sync();
    let seen = a.fig().head;
    e.micro += 1;
    std::fs::write(&spend, e.bytes()).unwrap();
    let m = a.merge();
    assert_ne!(m.figures.head, seen, "contents, not just IDs, are bound");
    assert!(correct(&mut a.b(), IDENT, &a.cred, 1, &seen, &m, usage::now_ms(), &day()).is_err());
    // The refreshed view works.
    assert!(correct(&mut a.b(), IDENT, &a.cred, 1, &m.figures.head, &m, usage::now_ms(), &day()).is_ok());
}

/* ---------------- re-review: fair, drainable passes ---------------- */

#[test]
fn many_queued_records_drain_over_several_passes() {
    let f = folder();
    let a: &'static Inst = Box::leak(Box::new(Inst::new("tagA")));
    account(&f, a, 100 * usage::MICRO, &[]);
    for k in 0..150 {
        a.spend(10 + k, 10);
    }
    assert_eq!(a.outbox(), 151);
    let r = run_once(&a.book, &a.eng, &day());
    assert!(r.more, "more left after one bounded pass");
    assert_eq!(a.outbox(), 151 - PUBLISH_PER_PASS);
    // The worker keeps going on its own while work remains.
    let passes = work(&a.book, &a.eng, &mut |_| {});
    assert!(passes >= 2, "{passes}");
    assert_eq!(a.outbox(), 0);
    assert!(a.fig().complete());
}

#[test]
fn a_blocked_folder_never_strands_another_folders_records() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 5 * usage::MICRO, &[]);
    a.sync();
    let gone = format!("{}-gone", folder());
    let other = new_id();
    {
        let mut b = a.b();
        b.load(&day().month);
        // More records for a missing folder than one pass may publish, queued first.
        for k in 0..(PUBLISH_PER_PASS + 10) {
            b.data.shared_outbox.push(Queued { folder: gone.clone(), event: ev(&other, "spend", 1, 10 + k as u64), sent: false });
        }
        for k in 0..5 {
            b.data.shared_outbox.push(Queued { folder: f.clone(), event: ev(&acct, "spend", 1, 100 + k), sent: false });
        }
        b.save().unwrap();
    }
    let r = run_once(&a.book, &a.eng, &day());
    assert!(r.failed);
    assert_eq!(a.outbox(), PUBLISH_PER_PASS + 10, "only the blocked folder's records are left");
    assert_eq!(files(&f, &acct).len(), 6);
    assert!(!r.more, "nothing publishable left");
}

#[test]
fn more_than_eight_accounts_all_get_merged() {
    let f = folder();
    let a: &'static Inst = Box::leak(Box::new(Inst::new("tagA")));
    let n = MAX_ACCOUNTS + 5;
    let mut accts = Vec::new();
    for k in 0..n {
        let acct = prepare_account(&f).unwrap();
        create(&mut a.b(), &format!("id{k}"), &a.cred, &f, &acct, usage::MICRO, &day()).unwrap();
        accts.push(acct);
    }
    let r = run_once(&a.book, &a.eng, &day());
    assert_eq!(r.cycle, 2);
    let merged = |a: &Inst| {
        let mut st = lock(&a.eng.store);
        st.load();
        accts.iter().filter(|x| st.cache.accounts.get(&key(x, &f)).is_some_and(|s| s.last_merge > 0)).count()
    };
    assert_eq!(merged(a), MAX_ACCOUNTS);
    run_once(&a.book, &a.eng, &day());
    assert_eq!(merged(a), n, "the next pass starts where the last stopped");
    // The worker gives every pair a turn in one go.
    let fresh: &'static Inst = Box::leak(Box::new(a.restart()));
    lock(&fresh.eng.store).cache.accounts.clear();
    let _ = std::fs::remove_file(fresh.home.join("ai-shared-cache.json"));
    let fresh: &'static Inst = Box::leak(Box::new(fresh.restart()));
    work(&fresh.book, &fresh.eng, &mut |_| {});
    assert_eq!(merged(fresh), n);
}

/* ---------------- re-review: rotation keeps the accounting ---------------- */

#[test]
fn a_negative_balance_is_never_rotated() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 1, &[]);
    a.spend(100_000, 100_000);
    a.sync();
    assert!(a.fig().balance < 0);
    let m = a.merge();
    let new = prepare_account(&f).unwrap();
    let err = rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap_err();
    assert!(err.contains("below zero"), "{err}");
    assert_eq!(a.outbox(), 0, "nothing queued");
    // Reconciled to zero, it rotates with exactly that balance.
    a.correct(0).unwrap();
    a.sync();
    let m = a.merge();
    rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.balance, 0);
}

#[test]
fn a_delayed_spend_is_flagged_whatever_its_time() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    let old = account(&f, &a, 10 * usage::MICRO, &[&b]);
    a.spend(10, 10);
    a.sync();
    let m = a.merge();
    let rot_at = usage::now_ms();
    let new = prepare_account(&f).unwrap();
    rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, rot_at, &new, &day()).unwrap();
    a.sync();
    b.sync();
    assert!(b.fig().issues.is_empty(), "{:?}", b.fig().issues);
    // A spend made long before the rotation arrives after it (a slow sync).
    let late = ev(&old, "spend", 7, 1_000);
    assert!(late.at < rot_at);
    write_event(&f, &late).unwrap();
    b.sync();
    let g = b.fig();
    assert_eq!(g.after_rotation, 1);
    assert!(g.issues.contains(&"afterRotation".to_string()));
    // The rotation's own snapshot names the old records exactly.
    let r: Event = files(&f, &old).iter().map(|p| serde_json::from_slice::<Event>(&std::fs::read(p).unwrap()).unwrap()).find(|e| e.kind == "rotate").unwrap();
    assert_eq!(r.covers, m.ids.iter().cloned().collect::<Vec<_>>());
    assert_eq!(r.covers.len(), 2);
}

/// Writes `n` small spend records straight into an account's folder.
fn fill(f: &str, acct: &str, n: usize) {
    for k in 0..n {
        let e = ev(acct, "spend", 1, 1_000 + k as u64);
        std::fs::write(account_dir(f, acct).join(format!("{}.json", e.id)), e.bytes()).unwrap();
    }
}

#[test]
fn rotation_near_the_cap_works_and_at_the_cap_says_what_to_do() {
    let f = folder();
    let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
    let old = account(&f, &a, 10 * usage::MICRO, &[&b]);
    a.sync();
    fill(&f, &old, MAX_ACCOUNT_FILES - 10);
    b.sync();
    assert!(b.view().near_limit, "the rotation notice shows");
    let m = a.merge();
    assert!(m.figures.complete(), "{:?}", m.figures.issues);
    let new = prepare_account(&f).unwrap();
    rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap();
    a.sync();
    assert_eq!(a.outbox(), 0);
    b.sync();
    let gb = b.fig();
    assert_eq!(gb.rotated_to, new, "other PCs can still read the rotation");
    assert!(gb.issues.is_empty(), "{:?}", gb.issues);
    let ga = a.fig();
    assert_eq!(ga.balance, 10 * usage::MICRO - (MAX_ACCOUNT_FILES as i64 - 10));

    // At the cap there's no room for the rotation's own record.
    let f2 = folder();
    let c = Inst::new("tagC");
    let full = account(&f2, &c, 10 * usage::MICRO, &[]);
    c.sync();
    fill(&f2, &full, MAX_ACCOUNT_FILES - 1);
    let m = c.merge();
    let new = prepare_account(&f2).unwrap();
    assert_eq!(rotate(&mut c.b(), IDENT, &c.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap_err(), AT_LIMIT);
    assert_eq!(c.outbox(), 0);
    // Beyond it, the merge itself says the same.
    fill(&f2, &full, 1);
    let l = c.b().data.shared_links[IDENT].clone();
    assert_eq!(merge_now(&c.book, &c.eng, &l.account, &l.folder, &day()).unwrap_err(), AT_LIMIT);
}

/* ---------------- re-review: several processes writing at once ---------------- */

/// A child process for `several_processes_never_replace_a_record` (not run on its own).
#[test]
#[ignore]
fn child_writer() {
    let Ok(f) = std::env::var("NMD_CHILD_FOLDER") else { return };
    let acct = std::env::var("NMD_CHILD_ACCOUNT").unwrap();
    let tag: i64 = std::env::var("NMD_CHILD_TAG").unwrap().parse().unwrap();
    let mode: u8 = std::env::var("NMD_CHILD_MODE").unwrap().parse().unwrap();
    let n: u64 = std::env::var("NMD_CHILD_N").unwrap().parse().unwrap();
    PLACE_MODE.with(|m| m.set(mode));
    let go = Path::new(&f).join("go");
    while !go.exists() {
        std::thread::sleep(std::time::Duration::from_millis(2));
    }
    let mut out = String::new();
    for i in 0..n {
        let mut e = ev(&acct, "spend", 1, 1_000 + i);
        e.id = format!("{:032x}", i + 1);
        // Even IDs: every process writes the same record; odd: each its own contents.
        if i % 2 == 1 {
            e.micro = tag;
        }
        let w = write_event(&f, &e).unwrap();
        out.push_str(&format!("{i} {w:?}\n"));
    }
    std::fs::write(Path::new(&f).join(format!("result-{tag}")), out).unwrap();
}

#[test]
fn several_processes_never_replace_a_record() {
    let exe = std::env::current_exe().unwrap();
    for mode in [0u8, 1] {
        let f = folder();
        let acct = new_id();
        std::fs::create_dir_all(account_dir(&f, &acct)).unwrap();
        let (procs, n) = (4i64, 200u64);
        let kids: Vec<_> = (1..=procs)
            .map(|tag| {
                std::process::Command::new(&exe)
                    .args(["--exact", "ai::shared::tests::child_writer", "--ignored", "--test-threads=1"])
                    .env("NMD_CHILD_FOLDER", &f)
                    .env("NMD_CHILD_ACCOUNT", &acct)
                    .env("NMD_CHILD_TAG", tag.to_string())
                    .env("NMD_CHILD_MODE", mode.to_string())
                    .env("NMD_CHILD_N", n.to_string())
                    .stdout(std::process::Stdio::null())
                    .spawn()
                    .unwrap()
            })
            .collect();
        std::thread::sleep(std::time::Duration::from_millis(300));
        std::fs::write(Path::new(&f).join("go"), b"").unwrap();
        for mut k in kids {
            assert!(k.wait().unwrap().success());
        }
        // Per ID: which process got New, and what the others got.
        let mut news: BTreeMap<u64, Vec<i64>> = BTreeMap::new();
        for tag in 1..=procs {
            let r = std::fs::read_to_string(Path::new(&f).join(format!("result-{tag}"))).unwrap();
            assert_eq!(r.lines().count() as u64, n);
            for line in r.lines() {
                let (i, w) = line.split_once(' ').unwrap();
                let i: u64 = i.parse().unwrap();
                match w {
                    "New" => news.entry(i).or_default().push(tag),
                    "Same" => assert_eq!(i % 2, 0, "mode {mode}: Same only for identical records"),
                    "Conflict" => assert_eq!(i % 2, 1, "mode {mode}: Conflict only for different contents"),
                    other => panic!("mode {mode}: {other}"),
                }
            }
        }
        for i in 0..n {
            let w = news.get(&i).cloned().unwrap_or_default();
            assert_eq!(w.len(), 1, "mode {mode}, id {i}: exactly one process published it ({w:?})");
            let e: Event = serde_json::from_slice(&std::fs::read(account_dir(&f, &acct).join(format!("{:032x}.json", i + 1))).unwrap()).unwrap();
            if i % 2 == 1 {
                assert_eq!(e.micro, w[0], "mode {mode}, id {i}: the publisher's record was never replaced");
            }
        }
        assert_eq!(files(&f, &acct).len() as u64, n, "mode {mode}: no temporary files left");
    }
}

/* ---------------- round 3: stale commits, marker coverage, delivery state ---------------- */

#[test]
fn a_settlement_published_and_drained_between_merge_and_commit_is_a_stale_view() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    for what in ["correct", "rotate"] {
        let seen = a.fig().head;
        let m = a.merge();
        assert_eq!(m.figures.head, seen);
        // A request settles after the merge, is published, merged and gone from the queue
        // before the owner commits.
        a.spend(10, 10);
        a.sync();
        assert_eq!(a.outbox(), 0, "{what}: the settlement has drained");
        let err = if what == "correct" {
            correct(&mut a.b(), IDENT, &a.cred, usage::MICRO, &seen, &m, usage::now_ms(), &day()).unwrap_err()
        } else {
            let new = prepare_account(&f).unwrap();
            rotate(&mut a.b(), IDENT, &a.cred, &seen, &m, usage::now_ms(), &new, &day()).unwrap_err()
        };
        assert_eq!(err, STALE_VIEW, "{what}");
        assert_eq!(a.outbox(), 0, "{what}: nothing queued");
    }
    // The revision survives a restart.
    let seen = a.fig().head;
    let m = a.merge();
    a.spend(10, 10);
    a.sync();
    let r = a.restart();
    assert_eq!(correct(&mut r.b(), IDENT, &r.cred, usage::MICRO, &seen, &m, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
}

#[test]
fn a_same_length_replacement_with_its_time_kept_is_read_by_the_commit_merge() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 10 * usage::MICRO, &[]);
    let e = ev(&acct, "spend", 5, 100);
    write_event(&f, &e).unwrap();
    a.sync();
    assert_eq!(a.fig().spent, 5);
    let seen = a.fig().head;
    let p = account_dir(&f, &acct).join(format!("{}.json", e.id));
    let (len, when) = {
        let m = std::fs::metadata(&p).unwrap();
        (m.len(), m.modified().unwrap())
    };
    let mut x = e.clone();
    x.micro = 6;
    assert_eq!(x.bytes().len() as u64, len, "same length");
    std::fs::write(&p, x.bytes()).unwrap();
    std::fs::File::options().write(true).open(&p).unwrap().set_modified(when).unwrap();
    let m = std::fs::metadata(&p).unwrap();
    assert_eq!((m.len(), m.modified().unwrap()), (len, when), "length and time unchanged");
    // A background pass trusts its cache for an unchanged file...
    a.sync();
    assert_eq!(a.fig().spent, 5);
    // ...a correction's or rotation's merge reads it again.
    let mg = a.merge();
    assert_eq!(mg.figures.spent, 6);
    assert_ne!(mg.figures.head, seen);
    assert_eq!(correct(&mut a.b(), IDENT, &a.cred, usage::MICRO, &seen, &mg, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
    let new = prepare_account(&f).unwrap();
    assert_eq!(rotate(&mut a.b(), IDENT, &a.cred, &seen, &mg, usage::now_ms(), &new, &day()).unwrap_err(), STALE_VIEW);
    assert_eq!(a.fig().spent, 6, "the stored merge shows what's there now");
}

/// Copies every record of `acct` from one folder to another, keeping a sync tool's conflict copy
/// of any that differ, and an extra duplicate of every `dup`-th one.
fn replicate(from: &str, to: &str, acct: &str, dup: usize) {
    std::fs::create_dir_all(account_dir(to, acct)).unwrap();
    for (n, p) in files(from, acct).iter().enumerate() {
        let name = p.file_name().unwrap().to_string_lossy().to_string();
        let dest = account_dir(to, acct).join(&name);
        if !dest.exists() {
            std::fs::copy(p, &dest).unwrap();
        } else if std::fs::read(&dest).unwrap() != std::fs::read(p).unwrap() || n % dup == 0 {
            std::fs::copy(p, account_dir(to, acct).join(name.replace(".json", &format!(".sync-conflict-r3-{n}.json")))).unwrap();
        }
    }
}

/// Every copy of `fin` in the folder gets a sync tool's duplicate.
fn duplicate(f: &str, acct: &str, id: &str) {
    for p in files(f, acct).into_iter().filter(|p| p.to_string_lossy().contains(id)) {
        let name = p.file_name().unwrap().to_string_lossy().replace(".json", ".sync-conflict-20261215-000000-DUP.json");
        std::fs::copy(&p, account_dir(f, acct).join(name)).unwrap();
    }
}

#[test]
fn a_final_after_a_correction_that_covered_only_its_marker_stays_unreconciled() {
    for replicated in [false, true] {
        let (fa, fb) = (folder(), folder());
        let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
        let acct = account(&fa, &a, 10 * usage::MICRO, &[]);
        let fb = if replicated { fb } else { fa.clone() };
        a.sync();
        if replicated {
            replicate(&fa, &fb, &acct, 1000);
        }
        join(&mut b.b(), IDENT, &b.cred, &fb, &acct, &day()).unwrap();
        let (m, fin) = marker_and_final(&acct, 3);
        write_event(&fa, &m).unwrap();
        a.sync();
        assert_eq!(a.fig().unknown, 1);
        a.correct(9 * usage::MICRO).unwrap();
        let c = a.b().data.shared_outbox.iter().find(|q| q.event.kind == "correct").cloned().unwrap().event;
        assert_eq!(c.marks, vec![m.id.clone()], "replicated {replicated}: the marker is named");
        a.sync();
        assert!(a.fig().complete(), "{:?}", a.fig().issues);
        // The final settlement arrives later, with sync tools' duplicates, possibly through the
        // other replica first.
        write_event(&fb, &fin).unwrap();
        duplicate(&fb, &acct, &fin.id);
        if replicated {
            replicate(&fa, &fb, &acct, 2);
            replicate(&fb, &fa, &acct, 2);
        }
        for i in [&a, &b] {
            i.sync();
            let g = i.fig();
            assert_eq!((g.unreconciled, g.unreconciled_micro), (1, 3), "replicated {replicated}: {:?}", g.issues);
            assert!(g.issues.contains(&"unreconciled".to_string()));
            assert_eq!((g.balance, g.spent), (9 * usage::MICRO, 0), "replicated {replicated}: not deducted, not lost");
            let v = i.view();
            assert!(v.messages.iter().any(|t| t.contains("final settlement") && t.contains("isn't")), "{:?}", v.messages);
        }
        // A later correction accounts for it.
        a.correct(9 * usage::MICRO - 3).unwrap();
        a.sync();
        if replicated {
            replicate(&fa, &fb, &acct, 1000);
        }
        for i in [&a, &b] {
            i.sync();
            let g = i.fig();
            assert!(g.complete(), "replicated {replicated}: {:?}", g.issues);
            assert_eq!((g.balance, g.unreconciled), (9 * usage::MICRO - 3, 0));
        }
    }
}

#[test]
fn a_final_after_a_rotation_that_covered_only_its_marker_stays_unreconciled() {
    for replicated in [false, true] {
        let (fa, fb) = (folder(), folder());
        let (a, b) = (Inst::new("tagA"), Inst::new("tagB"));
        let old = account(&fa, &a, 10 * usage::MICRO, &[]);
        let fb = if replicated { fb } else { fa.clone() };
        a.sync();
        if replicated {
            replicate(&fa, &fb, &old, 1000);
        }
        join(&mut b.b(), IDENT, &b.cred, &fb, &old, &day()).unwrap();
        let (m, fin) = marker_and_final(&old, 3);
        write_event(&fa, &m).unwrap();
        a.sync();
        let mg = a.merge();
        let new = prepare_account(&fa).unwrap();
        rotate(&mut a.b(), IDENT, &a.cred, &mg.figures.head, &mg, usage::now_ms(), &new, &day()).unwrap();
        let r = a.b().data.shared_outbox.iter().find(|q| q.event.kind == "rotate").cloned().unwrap().event;
        assert_eq!(r.marks, vec![m.id.clone()]);
        a.sync();
        a.sync();
        assert!(a.fig().complete(), "{:?}", a.fig().issues);
        assert_eq!(a.fig().balance, 10 * usage::MICRO);
        // The delayed final reaches the old account, with duplicates.
        write_event(&fb, &fin).unwrap();
        duplicate(&fb, &old, &fin.id);
        if replicated {
            replicate(&fa, &fb, &old, 2);
            replicate(&fb, &fa, &old, 2);
            replicate(&fa, &fb, &new, 1000);
        }
        // This PC (on the new account) sees it as a record of the replaced one.
        a.sync();
        let g = a.fig();
        assert_eq!((g.prior, g.prior_micro), (1, 3), "replicated {replicated}: {:?}", g.issues);
        assert!(g.issues.contains(&"previous".to_string()));
        assert_eq!(g.balance, 10 * usage::MICRO, "not deducted");
        assert!(a.view().messages.iter().any(|t| t.contains("replaced") && t.contains("isn't")), "{:?}", a.view().messages);
        let r2 = a.restart();
        assert_eq!(r2.fig().prior, 1, "after a restart too");
        // The PC still on the old account sees it as unreconciled.
        b.sync();
        let gb = b.fig();
        assert_eq!((gb.unreconciled, gb.unreconciled_micro), (1, 3), "replicated {replicated}: {:?}", gb.issues);
        assert_eq!(gb.rotated_to, new);
        // A correction on the new account accounts for it.
        a.correct(10 * usage::MICRO - 3).unwrap();
        a.sync();
        let g = a.fig();
        assert!(g.complete(), "replicated {replicated}: {:?}", g.issues);
        assert_eq!((g.balance, g.prior), (10 * usage::MICRO - 3, 0));
    }
}

#[test]
fn a_published_record_outside_this_passs_slice_is_counted_once() {
    let f = folder();
    let a = Inst::new("tagA");
    let x = account(&f, &a, 10 * usage::MICRO, &[]);
    for k in 0..MAX_ACCOUNTS + 2 {
        let acct = prepare_account(&f).unwrap();
        create(&mut a.b(), &format!("id{k}"), &a.cred, &f, &acct, usage::MICRO, &day()).unwrap();
    }
    a.sync();
    a.sync();
    let pairs: Vec<String> = {
        let b = a.b();
        let s: BTreeSet<(String, String)> = b.data.shared_links.values().map(|l| (l.account.clone(), l.folder.clone())).collect();
        s.into_iter().map(|p| p.0).collect()
    };
    let n = pairs.len();
    assert_eq!(n, MAX_ACCOUNTS + 3);
    let i = pairs.iter().position(|p| *p == x).unwrap();
    let charge = a.spend(10, 10);
    let skip = |e: &Engine| e.cursor.store(i + 1, Ordering::SeqCst);
    for pass in 0..3 {
        skip(&a.eng);
        run_once(&a.book, &a.eng, &day());
        assert_eq!(a.fig().spent, charge, "pass {pass}: shown once");
        let q = a.b().data.shared_outbox.clone();
        assert_eq!(q.len(), 1, "pass {pass}: kept until a merge of its account includes it");
        assert!(q[0].sent, "pass {pass}");
        assert_eq!(files(&f, &x).len(), 2, "pass {pass}: written once");
        assert_eq!(a.fig().spent, charge, "pass {pass}");
        let r = a.restart();
        assert_eq!(r.fig().spent, charge, "pass {pass}: after a restart");
    }
    let r = a.restart();
    skip(&r.eng);
    run_once(&r.book, &r.eng, &day());
    assert_eq!(files(&f, &x).len(), 2, "not written again after the restart");
    // A pass that reads the account drains it.
    r.eng.cursor.store(i, Ordering::SeqCst);
    run_once(&r.book, &r.eng, &day());
    assert_eq!(r.outbox(), 0);
    assert_eq!(r.fig().spent, charge);
    assert_eq!(r.restart().fig().spent, charge);
}

#[test]
fn a_published_record_in_a_read_backlog_is_counted_once() {
    let f = folder();
    let a = Inst::new("tagA");
    let x = account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    for k in 0..MAX_READ_PER_PASS + 100 {
        let mut e = ev(&x, "spend", 0, 1_000 + k as u64);
        e.id = format!("00000000{}", &e.id[8..]);
        std::fs::write(account_dir(&f, &x).join(format!("{}.json", e.id)), e.bytes()).unwrap();
    }
    let charge = a.spend(10, 10);
    let mine = a.b().data.shared_outbox[0].event.id.clone();
    assert!(!mine.starts_with("00000000"));
    let r = run_once(&a.book, &a.eng, &day());
    assert!(r.backlog, "ours is past this pass's reads");
    assert_eq!(a.fig().spent, charge, "shown once");
    assert_eq!(a.outbox(), 1);
    assert_eq!(a.restart().fig().spent, charge, "after a restart");
    let a = a.restart();
    for pass in 0..4 {
        run_once(&a.book, &a.eng, &day());
        assert_eq!(a.fig().spent, charge, "pass {pass}");
        assert_eq!(a.restart().fig().spent, charge, "pass {pass}: after a restart");
    }
    assert_eq!(a.outbox(), 0, "drained once read");
    assert_eq!(files(&f, &x).iter().filter(|p| p.to_string_lossy().contains(&mine)).count(), 1);
}

#[test]
fn a_sent_record_removed_from_the_folder_is_published_again() {
    let f = folder();
    let a = Inst::new("tagA");
    let x = account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    let charge = a.spend(10, 10);
    // Published, then not yet merged: mark it sent the way a pass outside its slice would.
    let id = a.b().data.shared_outbox[0].event.id.clone();
    let e = a.b().data.shared_outbox[0].event.clone();
    write_event(&f, &e).unwrap();
    a.b().data.shared_outbox[0].sent = true;
    let _ = a.b().save();
    std::fs::remove_file(account_dir(&f, &x).join(format!("{id}.json"))).unwrap();
    a.sync();
    assert_eq!(a.outbox(), 0);
    assert!(account_dir(&f, &x).join(format!("{id}.json")).exists(), "written again");
    assert_eq!(a.fig().spent, charge);
}

/* ---------------- round 4: predecessor coverage, durable delivery ---------------- */

/// Rotates `i`'s linked account to a new one in `f` and syncs; returns the new account.
fn rotate_now(i: &Inst, f: &str) -> String {
    let m = i.merge();
    let new = prepare_account(f).unwrap();
    rotate(&mut i.b(), IDENT, &i.cred, &m.figures.head, &m, usage::now_ms(), &new, &day()).unwrap();
    i.sync();
    i.sync();
    new
}

fn has(g: &Figures, code: &str) -> bool {
    g.issues.iter().any(|x| x == code)
}

/// Forgets what `i` has read of `acct` (cache entry gone, on disk too).
fn forget(i: &Inst, acct: &str, f: &str) {
    let mut st = lock(&i.eng.store);
    st.load();
    st.cache.accounts.remove(&key(acct, f));
    assert!(st.save());
}

#[test]
fn a_successor_whose_predecessor_cant_be_checked_is_incomplete_and_never_rotates() {
    let f = folder();
    let a = Inst::new("tagA");
    let old = account(&f, &a, 10 * usage::MICRO, &[]);
    a.spend(10, 10);
    a.sync();
    let new = rotate_now(&a, &f);
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.rotated_from, old);
    let rotate_err = |i: &Inst| {
        let m = i.merge();
        let n = prepare_account(&f).unwrap();
        rotate(&mut i.b(), IDENT, &i.cred, &m.figures.head, &m, usage::now_ms(), &n, &day()).unwrap_err()
    };

    // 1. Missing: nothing read of the predecessor (cache lost), before any pass.
    forget(&a, &old, &f);
    let r = a.restart();
    let g = r.fig();
    assert!(has(&g, "predecessor"), "{:?}", g.issues);
    assert!(r.view().messages.iter().any(|t| t.contains("replaced") && t.contains("can't be shown")), "{:?}", r.view().messages);
    r.sync();
    assert!(r.fig().complete(), "read again: {:?}", r.fig().issues);

    // 2. Unreadable: the predecessor's folder is gone.
    let od = account_dir(&f, &old);
    let away = od.with_file_name("away");
    std::fs::rename(&od, &away).unwrap();
    r.sync();
    assert!(has(&r.fig(), "predecessor"), "{:?}", r.fig().issues);
    let err = rotate_err(&r);
    assert!(err.contains("incomplete") || err.contains("couldn't be read") || err.contains("can't be read"), "{err}");
    assert_eq!(r.outbox(), 0, "nothing queued");
    assert_eq!(r.b().data.shared_links[IDENT].account, new, "still on the same account");
    std::fs::rename(&away, &od).unwrap();
    r.sync();
    assert!(r.fig().complete(), "{:?}", r.fig().issues);

    // 3. Incomplete: the predecessor is only partly read (backlog). An incomplete view never
    //    authorizes a rotation, even when the commit's own merge reads everything.
    for k in 0..MAX_READ_PER_PASS + 50 {
        let mut e = ev(&old, "spend", 0, 1_000 + k as u64);
        e.id = format!("00000000{}", &e.id[8..]);
        std::fs::write(od.join(format!("{}.json", e.id)), e.bytes()).unwrap();
    }
    forget(&r, &old, &f);
    let r = r.restart();
    run_once(&r.book, &r.eng, &day());
    let g = r.fig();
    assert!(has(&g, "predecessor"), "{:?}", g.issues);
    let seen = g.head;
    let m = r.merge();
    let n = prepare_account(&f).unwrap();
    assert_eq!(rotate(&mut r.b(), IDENT, &r.cred, &seen, &m, usage::now_ms(), &n, &day()).unwrap_err(), STALE_VIEW);
    // Read completely, the filler records are late arrivals in A themselves: shown, then
    // accounted for with a correction.
    r.sync();
    let g = r.fig();
    assert_eq!((g.prior, g.issues.clone()), ((MAX_READ_PER_PASS + 50) as u64, vec!["previous".to_string()]));
    let bal = g.balance;
    r.correct(bal).unwrap();
    r.sync();
    assert!(r.fig().complete(), "{:?}", r.fig().issues);

    // 4. Not matching: the predecessor's latest rotation names another account.
    let mut other = Event::new(&old, "rotate", 0, usage::now_ms() + 60_000);
    other.to = new_id();
    write_event(&f, &other).unwrap();
    r.sync();
    let g = r.fig();
    assert!(has(&g, "predecessor"), "{:?}", g.issues);
    assert!(rotate_err(&r).contains("incomplete"));
}

#[test]
fn late_spending_in_the_first_account_shows_after_two_rotations() {
    let f = folder();
    let a = Inst::new("tagA");
    let acc_a = account(&f, &a, 10 * usage::MICRO, &[]);
    a.spend(10, 10);
    a.sync();
    let before: BTreeSet<String> = files(&f, &acc_a).iter().filter_map(|p| serde_json::from_slice::<Event>(&std::fs::read(p).unwrap()).ok()).map(|e| e.id).collect();
    let acc_b = rotate_now(&a, &f);
    let acc_c = rotate_now(&a, &f);
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!(g.rotated_from, acc_b);
    let carried = g.balance;
    // A PC still on A settles late, with a sync tool's duplicate.
    let late1 = ev(&acc_a, "spend", 7, 1_000);
    write_event(&f, &late1).unwrap();
    duplicate(&f, &acc_a, &late1.id);
    a.sync();
    let g = a.fig();
    assert_eq!((g.prior, g.prior_micro), (1, 7), "{:?}", g.issues);
    assert!(has(&g, "previous"));
    assert_eq!(g.balance, carried, "not deducted");
    assert_eq!(a.restart().fig().prior, 1, "after a restart");
    // Shown on the active account, so C can't be rotated while it's there.
    {
        let m = a.merge();
        let n = prepare_account(&f).unwrap();
        assert!(rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &n, &day()).unwrap_err().contains("incomplete"));
    }
    // The owner looks; another late spend reaches A before they commit: stale.
    let seen = a.fig().head;
    let late2 = ev(&acc_a, "spend", 8, 1_001);
    write_event(&f, &late2).unwrap();
    let m = a.merge();
    assert_eq!(m.figures.prior, 2);
    assert_eq!(correct(&mut a.b(), IDENT, &a.cred, carried - 15, &seen, &m, usage::now_ms(), &day()).unwrap_err(), STALE_VIEW);
    // After a refresh the correction covers exactly the two late records it showed, none of A's
    // earlier ones, and C's own.
    a.sync();
    let seen = a.fig().head;
    let m = a.merge();
    assert!(m.ids.contains(&late1.id) && m.ids.contains(&late2.id));
    assert!(before.iter().all(|id| !m.ids.contains(id)), "A's records before its rotation aren't covered again");
    let own: BTreeSet<String> = files(&f, &acc_c).iter().filter_map(|p| serde_json::from_slice::<Event>(&std::fs::read(p).unwrap()).ok()).map(|e| e.id).collect();
    assert_eq!(m.ids, own.union(&[late1.id.clone(), late2.id.clone()].into()).cloned().collect::<BTreeSet<_>>());
    correct(&mut a.b(), IDENT, &a.cred, carried - 15, &seen, &m, usage::now_ms(), &day()).unwrap();
    a.sync();
    let g = a.fig();
    assert!(g.complete(), "{:?}", g.issues);
    assert_eq!((g.balance, g.prior), (carried - 15, 0));
    // A third arrives after that correction: shown again.
    let late3 = ev(&acc_a, "spend", 9, 1_002);
    write_event(&f, &late3).unwrap();
    a.sync();
    let g = a.fig();
    assert_eq!((g.prior, g.prior_micro), (1, 9), "{:?}", g.issues);
    assert_eq!(g.balance, carried - 15);
}

#[test]
fn rotations_beyond_the_chain_limit_leave_the_estimate_incomplete() {
    let f = folder();
    let a = Inst::new("tagA");
    account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    for k in 0..MAX_CHAIN {
        rotate_now(&a, &f);
        assert!(a.fig().complete(), "rotation {k}: {:?}", a.fig().issues);
    }
    rotate_now(&a, &f);
    let g = a.fig();
    assert!(has(&g, "chain"), "{:?}", g.issues);
    let m = a.merge();
    let n = prepare_account(&f).unwrap();
    assert!(rotate(&mut a.b(), IDENT, &a.cred, &m.figures.head, &m, usage::now_ms(), &n, &day()).unwrap_err().contains("incomplete"));
}

fn fail_save(i: &Inst, on: bool) {
    lock(&i.eng.store).fail_save = on;
}

#[test]
fn delivered_charges_survive_a_cache_that_cant_be_saved() {
    let f = folder();
    let a = Inst::new("tagA");
    let acct = account(&f, &a, 10 * usage::MICRO, &[]);
    a.sync();
    let base = std::fs::read(a.home.join("ai-shared-cache.json")).unwrap();

    // The worker: published and found, but the merge can't be saved.
    let charge = a.spend(10, 10);
    fail_save(&a, true);
    let r = run_once(&a.book, &a.eng, &day());
    assert!(r.failed);
    assert_eq!(files(&f, &acct).len(), 2, "published");
    let q = a.b().data.shared_outbox.clone();
    assert_eq!(q.len(), 1, "kept until the merge is on disk");
    assert!(q[0].sent);
    assert_eq!(a.fig().spent, charge);
    assert_eq!(a.view().error, CACHE_UNSAVED);
    assert_eq!(std::fs::read(a.home.join("ai-shared-cache.json")).unwrap(), base, "the previous cache is what's on disk");
    // Restart with the previous cache: shown exactly once, still queued, not written again.
    let r1 = a.restart();
    assert_eq!(r1.fig().spent, charge);
    fail_save(&r1, true);
    run_once(&r1.book, &r1.eng, &day());
    assert_eq!((r1.outbox(), r1.fig().spent, files(&f, &acct).len()), (1, charge, 2));
    let r2 = r1.restart();
    assert_eq!(r2.fig().spent, charge);
    // Saving works again: drained, still shown once, also after a restart.
    r2.sync();
    assert_eq!(r2.outbox(), 0);
    assert_eq!(r2.fig().spent, charge);
    assert_eq!(r2.restart().fig().spent, charge);

    // merge_now: a published record found by a correction's merge that can't be saved.
    let charge2 = r2.spend(10, 10);
    let snap = std::fs::read(r2.home.join("ai-shared-cache.json")).unwrap();
    fail_save(&r2, true);
    run_once(&r2.book, &r2.eng, &day());
    let r3 = r2.restart();
    assert_eq!(std::fs::read(r3.home.join("ai-shared-cache.json")).unwrap(), snap);
    fail_save(&r3, true);
    let m = r3.merge();
    assert_eq!(m.figures.spent, charge + charge2);
    assert_eq!(r3.outbox(), 1, "merge_now keeps it too");
    assert!(r3.b().data.shared_outbox[0].sent);
    let r4 = r3.restart();
    assert_eq!(r4.fig().spent, charge + charge2, "exactly once after a restart");
    let _ = r4.merge();
    assert_eq!(r4.outbox(), 0, "drained once the merge is saved");
    assert_eq!(r4.fig().spent, charge + charge2);
    assert_eq!(r4.restart().fig().spent, charge + charge2);
}
