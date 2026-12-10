//! Wiki links: finding the note a `[[target]]` in a Vault note points to, and opening it.
//!
//! The page sends the raw target text and the path of the note it is in; it never chooses the path
//! that is opened. Everything here goes through the same checks as the rest of the Vault: a note is
//! reached only through plain names below the Vault folder, never through a link (junction,
//! symbolic link, mount point), and the file is checked again, and read through the very handle that
//! was checked, when it is opened.
//!
//! Resolution policy (docs/WIKILINKS.md says the same for users):
//! 1. The target may end in `#Heading` (returned for the page to find) or `#^block` (block
//!    references are not supported: reported, the note itself still opens).
//! 2. Rejected outright ("unsupported"): empty targets, control characters, `: * ? " < > |`, a
//!    leading `/` or `\` (absolute, UNC and device paths), `.` / `..` parts, empty parts, parts
//!    ending in a space or full stop, names Windows reserves (CON, NUL, COM1...). So URLs
//!    (`https:`), drives (`C:`) and alternate data streams (`a:b`) never resolve.
//! 3. A name with a text extension (`Note.md`, `log.txt`) is looked for as written. Without one,
//!    `Note.md` and then `Note.markdown` are looked for; other files are never guessed.
//! 4. A target with `/` or `\` is a path: first from the Vault folder, then from the note's own
//!    folder. The first that exists wins. Nothing else is searched.
//! 5. A plain name: the note's own folder first; otherwise every folder of the Vault (links not
//!    followed, hidden items skipped, within the Vault search limits). One match opens; several are
//!    "ambiguous" and the page asks which; none is "missing". If the walk stopped at a limit or
//!    could not read a folder, the answer is "incomplete", never "missing".
//! Names are compared ignoring case, as Windows does. Unicode is compared code point by code point
//! (no NFC/NFD folding): NTFS keeps names exactly as written, so `é` (one code point) and `e` + `´`
//! are different names there too.

use super::*;

/// The extensions tried for a target written without one.
const NOTE_EXTS: &[&str] = &["md", "markdown"];
/// Longest target accepted (the page's scanner stops at 512 too).
const MAX_TARGET: usize = 512;

#[derive(serde::Serialize, Debug, Default, Clone)]
pub struct WikiResolution {
    /// resolved | ambiguous | missing | incomplete | inaccessible | unsupported
    pub status: &'static str,
    /// The note to open (resolved only).
    pub path: Option<String>,
    /// Every match found (ambiguous / incomplete), in the tree's order.
    pub candidates: Vec<String>,
    /// The `#Heading` part, if any (without the #).
    pub heading: Option<String>,
    /// The target had a `#^block` part (not supported).
    pub block: bool,
    /// What to tell the user.
    pub message: String,
    /// Files and folders looked at by a Vault-wide lookup.
    pub visited: usize,
}

impl WikiResolution {
    fn with(status: &'static str, message: impl Into<String>) -> Self {
        WikiResolution { status, message: message.into(), ..Default::default() }
    }
}

/// The parts of a target: path names, heading, block flag. Err: why it is not supported.
pub(super) struct Target {
    parts: Vec<String>,
    heading: Option<String>,
    block: bool,
}

fn reserved_name(n: &str) -> bool {
    let base = n.split('.').next().unwrap_or("").trim_end().to_ascii_uppercase();
    matches!(base.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$")
        || ((base.starts_with("COM") || base.starts_with("LPT"))
            && base.chars().count() == 4
            && base.chars().nth(3).map(|c| ('0'..='9').contains(&c) || "¹²³".contains(c)).unwrap_or(false))
}

pub(super) fn parse_target(raw: &str) -> Result<Target, String> {
    if raw.chars().count() > MAX_TARGET {
        return Err("That link is too long.".into());
    }
    if raw.chars().any(|c| (c as u32) < 32 || c as u32 == 0x7f || (0x80..0xa0).contains(&(c as u32))) {
        return Err("That link contains control characters.".into());
    }
    let (path, frag) = match raw.find('#') {
        Some(i) => (&raw[..i], Some(&raw[i + 1..])),
        None => (raw, None),
    };
    let (heading, block) = match frag {
        Some(f) if f.starts_with('^') => (None, true),
        Some(f) if !f.trim().is_empty() => (Some(f.trim().to_string()), false),
        Some(_) => (None, false),
        None => (None, false),
    };
    let path = path.trim();
    if path.is_empty() {
        return Err("That link has no note name.".into());
    }
    if path.contains(':') {
        return Err("Links to web addresses, drives or other programs are not followed: wiki links only open notes inside the Vault.".into());
    }
    if path.starts_with('/') || path.starts_with('\\') {
        return Err("Absolute and network paths are not followed: wiki links only open notes inside the Vault.".into());
    }
    if let Some(c) = path.chars().find(|c| "*?\"<>|".contains(*c)) {
        return Err(format!("A note name can't contain {c}."));
    }
    let mut parts = Vec::new();
    for p in path.split(['/', '\\']) {
        if p.is_empty() || p == "." || p == ".." {
            return Err("Links that climb out of a folder (..) or have empty parts are not followed.".into());
        }
        if p.ends_with(' ') || p.ends_with('.') || p.starts_with(' ') {
            return Err("A name in that link starts or ends with a space or ends with a full stop, which Windows doesn't allow.".into());
        }
        if reserved_name(p) {
            return Err(format!("\"{p}\" is a name Windows reserves for devices."));
        }
        parts.push(p.to_string());
    }
    Ok(Target { parts, heading, block })
}

/// The file names to look for: as written when it has a text extension, else with .md / .markdown.
fn file_names(last: &str) -> Vec<String> {
    match last.rfind('.') {
        Some(i) if i > 0 && is_text_file(last) => vec![last.to_string()],
        _ => NOTE_EXTS.iter().map(|e| format!("{last}.{e}")).collect(),
    }
}

enum Probe {
    Note(PathBuf),
    Absent,
    Refused(String),
}

/// `p`'s real name casing (the link may differ in case), as a path below the Vault folder.
fn real_case(v: &Vault, p: &Path) -> PathBuf {
    let (Ok(real), Ok(root)) = (fs::canonicalize(p), fs::canonicalize(&v.root)) else { return p.to_path_buf() };
    let (rs, ro) = (real.to_string_lossy().into_owned(), root.to_string_lossy().into_owned());
    if rs.len() > ro.len() && rs.is_char_boundary(ro.len()) && rs[..ro.len()].to_lowercase() == ro.to_lowercase() {
        let rest = rs[ro.len()..].trim_start_matches('\\');
        return v.root.join(rest);
    }
    p.to_path_buf()
}

/// Is `p` a note that may be opened: inside the Vault, reached without links, a file.
fn probe(v: &Vault, p: &Path) -> Probe {
    match v.pin(p) {
        Ok(f) => match attr_tag(&f) {
            Ok(t) if t.attrs & FILE_ATTRIBUTE_DIRECTORY != 0 => Probe::Absent, // a folder is not a note
            Ok(_) => Probe::Note(real_case(v, p)),
            Err(e) => Probe::Refused(friendly_error(&e)),
        },
        Err(e) if e == LINK_MSG => Probe::Refused(LINK_MSG.into()),
        Err(e) if e == OUTSIDE_MSG => Probe::Refused(e),
        Err(e) if e.starts_with("It no longer exists") => Probe::Absent,
        Err(e) => Probe::Refused(e),
    }
}

/// Every non-link file below the Vault folder whose name (case ignored) is one of `names`.
fn find_everywhere(v: &Vault, names: &[String], lim: Limits) -> (Vec<PathBuf>, bool, usize, Option<String>) {
    let wanted: Vec<String> = names.iter().map(|n| n.to_lowercase()).collect();
    let mut found = Vec::new();
    let mut incomplete = false;
    let mut first_error = None;
    let mut visited = 0usize;
    let mut stack = vec![(v.root.clone(), v.key.clone())];
    'walk: while let Some((dir, key)) = stack.pop() {
        let listing = match pin_expect(&dir, &key) {
            Ok(_pin) => read_listing(&dir, lim.list),
            Err(e) if e == LINK_MSG => continue, // swapped for a link while walking: never entered
            Err(e) => Err(e),
        };
        let listing = match listing {
            Ok(l) => l,
            Err(e) => {
                incomplete = true;
                first_error.get_or_insert(format!("{}: {}", dir.display(), e));
                continue;
            }
        };
        if listing.truncated || listing.errors > 0 {
            incomplete = true;
            if let Some(e) = listing.first_error {
                first_error.get_or_insert(e);
            }
        }
        let mut subdirs = Vec::new();
        for e in listing.entries {
            visited += 1;
            if visited > lim.visit {
                incomplete = true;
                break 'walk;
            }
            if e.link {
                continue;
            }
            let lower = e.name.to_lowercase();
            if e.dir {
                subdirs.push((PathBuf::from(&e.path), format!("{key}\\{lower}")));
            } else if wanted.contains(&lower) {
                found.push(PathBuf::from(&e.path));
                if found.len() >= 200 {
                    incomplete = true;
                    break 'walk;
                }
            }
        }
        stack.extend(subdirs.into_iter().rev());
    }
    (found, incomplete, visited, first_error)
}

fn rel_display(v: &Vault, p: &Path) -> String {
    p.strip_prefix(&v.root).map(|r| r.to_string_lossy().replace('\\', "/")).unwrap_or_else(|_| p.to_string_lossy().into_owned())
}

/// Finds the note `target` (raw link text, without [[ ]] and label) points to, from `source` (the
/// note the link is in; None or outside the Vault: only Vault-relative lookups).
pub fn resolve(v: &Vault, source: Option<&Path>, target: &str, lim: Limits) -> WikiResolution {
    let t = match parse_target(target) {
        Ok(t) => t,
        Err(m) => return WikiResolution::with("unsupported", m),
    };
    let mut out = WikiResolution { heading: t.heading.clone(), block: t.block, ..Default::default() };
    let src_dir = source.filter(|s| rel_parts(&v.root, s).map(|r| !r.is_empty()).unwrap_or(false)).and_then(|s| s.parent()).map(Path::to_path_buf);
    let last = t.parts.last().cloned().unwrap_or_default();
    let names = file_names(&last);
    let found = |o: &mut WikiResolution, p: PathBuf| {
        o.status = "resolved";
        o.message = format!("Opens \"{}\".", rel_display(v, &p));
        o.path = Some(p.to_string_lossy().into_owned());
    };
    let mut refused: Option<String> = None;
    let mut try_dir = |dir: &Path, o: &mut WikiResolution| -> bool {
        for n in &names {
            match probe(v, &dir.join(n)) {
                Probe::Note(p) => {
                    found(o, p);
                    return true;
                }
                Probe::Absent => {}
                Probe::Refused(m) => {
                    refused.get_or_insert(m);
                }
            }
        }
        false
    };
    if t.parts.len() > 1 {
        // A path: from the Vault folder, then from the note's folder.
        let sub: PathBuf = t.parts[..t.parts.len() - 1].iter().collect();
        let mut bases = vec![v.root.clone()];
        if let Some(d) = &src_dir {
            if !d.as_os_str().eq_ignore_ascii_case(v.root.as_os_str()) {
                bases.push(d.clone());
            }
        }
        for b in bases {
            if try_dir(&b.join(&sub), &mut out) {
                return out;
            }
        }
    } else {
        if let Some(d) = &src_dir {
            if try_dir(d, &mut out) {
                return out;
            }
        }
        let (hits, incomplete, visited, first_error) = find_everywhere(v, &names, lim);
        out.visited = visited;
        // Each hit is checked like a direct lookup (a folder swapped for a link meanwhile is refused).
        let mut ok: Vec<PathBuf> = Vec::new();
        for h in hits {
            match probe(v, &h) {
                Probe::Note(p) => ok.push(p),
                Probe::Absent => {}
                Probe::Refused(m) => {
                    refused.get_or_insert(m);
                }
            }
        }
        ok.sort_by(|a, b| natural_cmp(&rel_display(v, a), &rel_display(v, b)));
        out.candidates = ok.iter().map(|p| p.to_string_lossy().into_owned()).collect();
        if incomplete {
            out.status = "incomplete";
            let why = first_error.map(|e| format!(" (first problem: {e})")).unwrap_or_default();
            out.message = if ok.is_empty() {
                format!("\"{target}\" was not found, but the Vault could not be searched completely: it is too big or some folders could not be read{why}.")
            } else {
                format!("The Vault could not be searched completely{why}, so there may be more notes called \"{last}\" than those listed.")
            };
            return out;
        }
        match ok.len() {
            0 => {}
            1 => {
                let p = ok.remove(0);
                out.candidates.clear();
                found(&mut out, p);
                return out;
            }
            n => {
                out.status = "ambiguous";
                out.message = format!("{n} notes are called \"{last}\". Choose one.");
                return out;
            }
        }
    }
    if let Some(m) = refused {
        out.status = "inaccessible";
        out.message = format!("\"{target}\" can't be opened: {m}");
        return out;
    }
    out.status = "missing";
    out.message = format!("No note \"{target}\" was found in the Vault.");
    out
}

/// Reads a note for a wiki link: the path must be inside the Vault, reached without links, a file
/// with a text extension and at most `max` bytes. It is read through the handle that was checked,
/// so it can't be swapped for something else between the check and the read.
pub fn read_note(v: &Vault, p: &Path, max: u64) -> Result<Vec<u8>, String> {
    match rel_parts(&v.root, p) {
        Some(r) if !r.is_empty() => {}
        _ => return Err(OUTSIDE_MSG.into()),
    }
    let name = name_of(p);
    if !is_text_file(&name) {
        return Err("Wiki links only open text notes.".into());
    }
    let mut f = v.pin(p)?;
    if attr_tag(&f).map_err(|e| friendly_error(&e))?.attrs & FILE_ATTRIBUTE_DIRECTORY != 0 {
        return Err("That is a folder, not a note.".into());
    }
    #[cfg(any(test, feature = "test-hooks"))]
    if fault("wiki-swap").is_some() {
        // Simulated: something replaces the file after it was resolved. The handle keeps the
        // checked file; the replacement must fail (delete sharing is denied) and nothing else opens.
        let _ = fs::remove_file(p);
    }
    let mut bytes = Vec::new();
    (&mut f).take(max + 1).read_to_end(&mut bytes).map_err(|e| friendly_error(&e))?;
    if bytes.len() as u64 > max {
        return Err("File is too large to open (over 100 MB)".into());
    }
    Ok(bytes)
}

#[tauri::command]
pub async fn cmd_vault_resolve_wikilink(root: String, source: Option<String>, target: String) -> Result<WikiResolution, String> {
    blocking(move || {
        let v = match Vault::open(Path::new(&root)) {
            Ok(v) => v,
            Err(e) => return Ok(WikiResolution::with("inaccessible", format!("The Vault folder is not available: {}", e.trim_start_matches("LINKROOT:")))),
        };
        Ok(resolve(&v, source.as_deref().map(Path::new), &target, limits()))
    })
    .await
}
