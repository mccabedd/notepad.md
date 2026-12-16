//! v2.4.2 (NMD-241-05, 03): the local relevance plan for an AI search of the Vault or of the open
//! tabs. One query is understood once and scored against a note's name, title and lines, so the
//! Vault and the open tabs rank the same way. Nothing here reads a file or the network.
//!
//! A query is quoted phrases (literal, required, matched case-insensitively; one that starts or
//! ends with a digit must not run on into a longer number) and words. A dotted numeric version
//! ("7.3") is one term matched component by component, so it matches 7.3.0.41978 and never 7.30;
//! when the query names one, a note without it is not a match. A number alone ("41978") matches a
//! number or any component of a version. Common filler words ("the", "notes", "about") are left
//! out. A word of four letters or more also matches words it starts ("firmware", "firmwares").
//!
//! Score, from the most to the least significant: the tier (5 the file name is the query, 4 every
//! term is in the title (file name and first heading), 3 every term is on one line or one table
//! row read with its header, 2 every term is in the note, 1 some), then a full version in the
//! query written exactly in the note, the number of distinct terms found, the most found on one
//! line or row, and last the number of matching lines. Callers break ties by normalized path.

/// At most this many terms are scored (the rest of a long query is ignored).
const MAX_TERMS: usize = 16;
/// Lines reported per note (excerpts are centred on them).
pub const MAX_LINES: usize = 6;

const STOP: &[&str] = &[
    "a", "an", "the", "of", "for", "about", "and", "or", "in", "on", "to", "with", "by", "at", "from", "is", "are", "was", "be", "my", "me", "our", "your", "any", "some", "all", "information", "info", "notes", "note", "files", "file", "documents", "document", "docs", "doc", "tabs", "tab", "related", "anything", "everything", "something", "stuff", "things", "what", "which", "that", "this", "these", "those", "vs", "versus", "does", "do", "did", "contain", "contains", "containing", "mention", "mentions", "regarding", "concerning",
];

#[derive(Clone, Debug, PartialEq)]
enum Term {
    /// Lower case, literal.
    Phrase(String),
    /// Numeric components ("7", "3").
    Version(Vec<String>),
    /// Lower case letters and digits.
    Word(String),
}

#[derive(Clone, Debug, Default)]
pub struct Plan {
    terms: Vec<Term>,
    /// The query's words, normalized, for an exact file name.
    whole: String,
}

#[derive(Clone, Debug, PartialEq)]
enum Tok {
    Word(String),
    Version(Vec<String>),
}

/// Words and dotted numeric versions of lower-case `s`, in order.
fn tokens(s: &str) -> Vec<Tok> {
    let mut out = Vec::new();
    let c: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < c.len() {
        if !c[i].is_alphanumeric() {
            i += 1;
            continue;
        }
        let start = i;
        while i < c.len() && c[i].is_alphanumeric() {
            i += 1;
        }
        let w: String = c[start..i].iter().collect();
        if w.chars().all(|x| x.is_ascii_digit()) {
            let mut parts = vec![w];
            while i + 1 < c.len() && c[i] == '.' && c[i + 1].is_ascii_digit() {
                let s2 = i + 1;
                let mut j = s2;
                while j < c.len() && c[j].is_ascii_digit() {
                    j += 1;
                }
                if j < c.len() && c[j].is_alphabetic() {
                    break; // "1.2rc": not a clean version component
                }
                parts.push(c[s2..j].iter().collect());
                i = j;
            }
            out.push(if parts.len() > 1 { Tok::Version(parts) } else { Tok::Word(parts.pop().unwrap()) });
        } else {
            out.push(Tok::Word(w));
        }
    }
    out
}

fn norm_words(s: &str) -> String {
    tokens(&s.to_lowercase())
        .into_iter()
        .map(|t| match t {
            Tok::Word(w) => w,
            Tok::Version(v) => v.join("."),
        })
        .collect::<Vec<_>>()
        .join(" ")
}

impl Plan {
    /// The plan for `query` as the composer sends it (quoted phrases with `\"` escapes).
    pub fn new(query: &str) -> Plan {
        let mut terms = Vec::new();
        let mut rest = String::new();
        let mut it = query.chars().peekable();
        while let Some(ch) = it.next() {
            if ch == '"' {
                let mut p = String::new();
                let mut closed = false;
                while let Some(x) = it.next() {
                    if x == '\\' {
                        if let Some(y) = it.next() {
                            p.push(y);
                        }
                    } else if x == '"' {
                        closed = true;
                        break;
                    } else {
                        p.push(x);
                    }
                }
                let p = p.trim().to_lowercase();
                if closed && !p.is_empty() {
                    if !terms.contains(&Term::Phrase(p.clone())) {
                        terms.push(Term::Phrase(p));
                    }
                } else {
                    rest.push(' ');
                    rest.push_str(&p);
                }
                rest.push(' ');
            } else {
                rest.push(ch);
            }
        }
        for t in tokens(&rest.to_lowercase()) {
            let term = match t {
                Tok::Version(v) => Term::Version(v),
                Tok::Word(w) if STOP.contains(&w.as_str()) => continue,
                Tok::Word(w) if w.chars().count() < 2 && !w.chars().all(|c| c.is_ascii_digit()) => continue,
                Tok::Word(w) => Term::Word(w),
            };
            if !terms.contains(&term) {
                terms.push(term);
            }
        }
        terms.truncate(MAX_TERMS);
        Plan { terms, whole: norm_words(&query.replace('"', " ")) }
    }

    pub fn is_empty(&self) -> bool {
        self.terms.is_empty()
    }

    fn all(&self) -> u32 {
        (1u32 << self.terms.len()) - 1
    }

    /// Which terms `s` (lower case) holds, and whether it writes a query version exactly.
    fn mask(&self, s: &str) -> (u32, bool) {
        let toks = tokens(s);
        let mut m = 0u32;
        let mut exact = false;
        for (i, t) in self.terms.iter().enumerate() {
            let hit = match t {
                Term::Phrase(p) => phrase_in(s, p),
                Term::Version(q) => toks.iter().any(|x| match x {
                    Tok::Version(v) => {
                        let ok = v.len() >= q.len() && v[..q.len()] == q[..];
                        exact |= ok && v.len() == q.len();
                        ok
                    }
                    Tok::Word(_) => false,
                }),
                Term::Word(w) if w.chars().all(|c| c.is_ascii_digit()) => toks.iter().any(|x| match x {
                    Tok::Word(y) => y == w,
                    Tok::Version(v) => v.iter().any(|c| c == w),
                }),
                Term::Word(w) => toks.iter().any(|x| matches!(x, Tok::Word(y) if y == w || (w.chars().count() >= 4 && y.starts_with(w.as_str())))),
            };
            if hit {
                m |= 1 << i;
            }
        }
        (m, exact)
    }

    /// Terms that must be present: every phrase and version.
    fn required(&self) -> u32 {
        self.terms.iter().enumerate().filter(|(_, t)| !matches!(t, Term::Word(_))).fold(0, |m, (i, _)| m | 1 << i)
    }

    /// Scores a note: `name` its file name, `text` its contents. None: not a match. Otherwise the
    /// score (higher first), the matching line count and up to MAX_LINES best lines (1-based).
    pub fn score(&self, name: &str, text: &str) -> Option<(u64, usize, Vec<usize>)> {
        if self.terms.is_empty() {
            return None;
        }
        let all = self.all();
        let stem = name.rsplit_once('.').map(|(s, _)| s).filter(|s| !s.is_empty()).unwrap_or(name);
        let lines: Vec<&str> = text.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).collect();
        let heading = lines.iter().find(|l| l.trim_start().starts_with("# ")).map(|l| l.trim_start()[2..].trim()).unwrap_or("");
        let (title_mask, title_exact) = {
            let (a, ea) = self.mask(&stem.to_lowercase());
            let (b, eb) = self.mask(&heading.to_lowercase());
            let (c, _) = self.mask(&name.to_lowercase());
            (a | b | c, ea || eb)
        };
        let tables = tables(&lines);
        let mut exact = title_exact;
        let mut file_mask = title_mask;
        let mut count = 0usize;
        let mut best: Vec<(u32, usize)> = Vec::new(); // (terms on the line or row, line)
        let mut own: Vec<u32> = vec![0; lines.len()];
        for (i, l) in lines.iter().enumerate() {
            let (m, e) = self.mask(&l.to_lowercase());
            own[i] = m;
            if m != 0 {
                count += 1;
                exact |= e;
                file_mask |= m;
            }
        }
        for (i, &m) in own.iter().enumerate() {
            if m == 0 {
                continue;
            }
            // A table row is read with its header: "| Product | firmware |" names the columns.
            let row = match tables.get(i) {
                Some(Some(h)) if *h != i => m | own[*h],
                _ => m,
            };
            best.push((row.count_ones(), i + 1));
        }
        let req = self.required();
        if file_mask & req != req || file_mask == 0 {
            return None;
        }
        best.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
        let top = best.first().map(|b| b.0).unwrap_or(0);
        let tier: u64 = if !self.whole.is_empty() && norm_words(stem) == self.whole {
            5
        } else if title_mask == all {
            4
        } else if top as usize == self.terms.len() {
            3
        } else if file_mask == all {
            2
        } else {
            1
        };
        let has_full = self.terms.iter().any(|t| matches!(t, Term::Version(_)));
        let score = tier << 56 | ((has_full && exact) as u64) << 52 | (file_mask.count_ones() as u64) << 44 | (top as u64) << 36 | (count as u64).min((1 << 36) - 1);
        let mut pick: Vec<usize> = best.iter().take(MAX_LINES).map(|b| b.1).collect();
        pick.sort_unstable();
        Some((score, count, pick))
    }
}

/// `p` in `s` (both lower case); a phrase that starts or ends with a digit is not part of a
/// longer number ("41978" is not in "141978", "7.3" is not in "7.30").
fn phrase_in(s: &str, p: &str) -> bool {
    let first = p.chars().next().is_some_and(|c| c.is_ascii_digit());
    let last = p.chars().last().is_some_and(|c| c.is_ascii_digit());
    let mut from = 0;
    while let Some(k) = s[from..].find(p) {
        let at = from + k;
        let end = at + p.len();
        let before: Vec<char> = s[..at].chars().rev().take(1).collect();
        let after: Vec<char> = s[end..].chars().take(2).collect();
        // A quoted number is a whole number or version component: "41978" is in "7.3.0.41978",
        // not in "141978"; "7.3.0.41978" is not in "7.3.0.419781".
        let bad_before = first && before.first().is_some_and(|c| c.is_ascii_digit());
        let bad_after = last && after.first().is_some_and(|c| c.is_ascii_digit());
        if !bad_before && !bad_after {
            return true;
        }
        from = at + s[at..].chars().next().map(|c| c.len_utf8()).unwrap_or(1);
    }
    false
}

/// Cells of a Markdown table line split at unescaped pipes (outer pipes dropped), or None.
fn cells(line: &str) -> Option<Vec<String>> {
    let t = line.trim();
    if !t.contains('|') {
        return None;
    }
    let mut out = vec![String::new()];
    let mut esc = false;
    let mut code = false;
    for ch in t.chars() {
        if esc {
            out.last_mut().unwrap().push(ch);
            esc = false;
        } else if ch == '\\' {
            out.last_mut().unwrap().push(ch);
            esc = true;
        } else if ch == '`' {
            code = !code;
            out.last_mut().unwrap().push(ch);
        } else if ch == '|' && !code {
            out.push(String::new());
        } else {
            out.last_mut().unwrap().push(ch);
        }
    }
    if t.starts_with('|') {
        out.remove(0);
    }
    if t.ends_with('|') && !t.ends_with("\\|") && !out.is_empty() {
        out.pop();
    }
    if out.len() < 2 && !t.starts_with('|') {
        return None;
    }
    Some(out)
}

fn is_separator(line: &str) -> bool {
    match cells(line) {
        Some(c) if !c.is_empty() => c.iter().all(|x| {
            let x = x.trim();
            let x = x.strip_prefix(':').unwrap_or(x);
            let x = x.strip_suffix(':').unwrap_or(x);
            !x.is_empty() && x.chars().all(|ch| ch == '-')
        }),
        _ => false,
    }
}

/// For each line (0-based), the header line of the Markdown table it is in (the header's own
/// entry is itself; the separator's is the header), or None outside a table. A table is a header
/// line and a separator with the same number of cells, then rows while lines hold a pipe.
pub fn tables(lines: &[&str]) -> Vec<Option<usize>> {
    let mut out = vec![None; lines.len()];
    let mut i = 0;
    let mut fence = false;
    while i < lines.len() {
        let t = lines[i].trim_start();
        if t.starts_with("```") || t.starts_with("~~~") {
            fence = !fence;
            i += 1;
            continue;
        }
        if fence || i + 1 >= lines.len() {
            i += 1;
            continue;
        }
        let (Some(h), true) = (cells(lines[i]), is_separator(lines[i + 1])) else {
            i += 1;
            continue;
        };
        if cells(lines[i + 1]).map(|c| c.len()) != Some(h.len()) {
            i += 1;
            continue;
        }
        out[i] = Some(i);
        out[i + 1] = Some(i);
        let mut j = i + 2;
        while j < lines.len() && cells(lines[j]).is_some() && !lines[j].trim().is_empty() {
            out[j] = Some(i);
            j += 1;
        }
        i = j;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const BUNDLES: &str = "# Bundles\n\n| Sleepware | T3s/A1s firmware |\n|---|---|\n| 7.3.0.41978 | 3.1.3.2929 |\n| 7.2.1.40000 | 3.0.9.2000 |\n";

    #[test]
    fn versions_match_by_component() {
        let p = Plan::new("7.3 firmware");
        assert!(p.score("x.md", "release 7.3.0.41978 firmware").is_some());
        assert!(p.score("x.md", "release 7.30 firmware").is_none());
        assert!(p.score("x.md", "release 17.3 firmware").is_none());
        assert!(p.score("x.md", "firmware only").is_none(), "a named version is required");
        let n = Plan::new("41978 firmware");
        assert!(n.score("x.md", "build 7.3.0.41978").is_some());
        assert!(n.score("x.md", "build 141978").is_none() || n.score("x.md", "build 141978").unwrap().0 < n.score("x.md", "build 7.3.0.41978 firmware").unwrap().0);
    }

    #[test]
    fn quoted_phrases_are_literal_and_required() {
        let p = Plan::new("\"41978\"");
        assert!(p.score("x.md", "| 7.3.0.41978 | 3.1 |").is_some());
        assert!(p.score("x.md", "id 141978").is_none());
        let v = Plan::new("\"7.3.0.41978\"");
        assert!(v.score("x.md", BUNDLES).is_some());
        assert!(v.score("x.md", "7.3.0.419781").is_none());
        let f = Plan::new("\"Firmware Bundles\"");
        assert!(f.score("Sleepware & Firmware Bundles.md", "nothing").is_some(), "a phrase may be in the name");
        assert!(f.score("other.md", "firmware and bundles").is_none());
        let s = Plan::new("\"status:done\"");
        assert!(s.score("x.md", "Status:Done here").is_some());
    }

    #[test]
    fn table_rows_are_read_with_their_header() {
        let p = Plan::new("Sleepware 7.3 firmware");
        let (s, _, lines) = p.score("Sleepware & Firmware Bundles.md", BUNDLES).unwrap();
        assert_eq!(s >> 56, 3, "the row and its header hold every term");
        assert!(lines.contains(&5));
        // Repeated brand names without the version never compete.
        let noisy = "Sleepware firmware\n".repeat(50);
        assert!(p.score("noise.md", &noisy).is_none());
        let decoy = "Sleepware 7.30 firmware\n".repeat(50);
        assert!(p.score("decoy.md", &decoy).is_none());
        // An incidental mention of every term in different paragraphs ranks below the row.
        let spread = "Sleepware\n\nsee 7.3.1\n\nfirmware\n".repeat(20);
        assert!(p.score("spread.md", &spread).unwrap().0 < s);
        let t = tables(&BUNDLES.split('\n').collect::<Vec<_>>());
        assert_eq!(t[2], Some(2));
        assert_eq!(t[4], Some(2));
        assert_eq!(t[0], None);
    }

    #[test]
    fn exact_versions_and_names_rank_first() {
        let p = Plan::new("Sleepware 7.3.0.41978 firmware");
        let a = p.score("a.md", "Sleepware firmware 7.3.0.41978").unwrap().0;
        let b = p.score("b.md", "Sleepware firmware 7.3.0.41978.2").unwrap().0;
        assert!(a > b);
        let n = Plan::new("Firmware Bundles");
        assert_eq!(n.score("Sleepware & Firmware Bundles.md", "x").unwrap().0 >> 56, 4);
        assert_eq!(n.score("Firmware-Bundles.md", "x").unwrap().0 >> 56, 5);
        assert!(Plan::new("the notes about").is_empty());
    }

    #[test]
    fn escaped_pipes_and_code_stay_in_their_cell() {
        assert_eq!(cells("| a \\| b | `x|y` |").unwrap().len(), 2);
        assert!(is_separator("|:--|--:|"));
        assert!(!is_separator("| a | b |"));
    }
}
