//! Property queries for Vault search: `tags:handbrake status:wip "brake service"`.
//!
//! This module is the only place that decides what a query means (the page asks it through
//! `cmd_vault_parse_query` and never parses on its own), how the metadata block at the top of a
//! saved Markdown note is found, and how its simple values are read and compared.
//!
//! Query syntax (the inline help in the Vault panel says the same):
//! - A query without property filters is the old literal phrase, unchanged. A fully quoted query
//!   (`"tags:handbrake"`) is a literal phrase too, and `\:` is a literal colon (`tags\:handbrake`).
//! - A filter is `key:value`. The key is a word that starts with a letter (letters, digits, `_`, `-`
//!   and `.` after it) or any quoted text (`"review date":...`). Only an unescaped colon right after
//!   such a key, at the start of a word, makes a filter. Drive paths (`C:\notes`, `C:`) and URLs
//!   (`https://...`) stay literal, as does anything else with a colon after a non-key (`12:30`).
//! - The value is the rest of the word, or quoted text (`status:"in progress"`). An empty value
//!   must be written `key:""`. In quotes, `\"`, `\\` and `\:` are the only escapes.
//! - Filters all have to match (AND, a repeated key too). At most one free-text phrase may go with
//!   them: neighbouring unquoted words (joined with one space) or one quoted phrase.
//! - At most MAX_QUERY_UNITS UTF-16 units and MAX_FILTERS filters.
//!
//! Matching: a value matches when it equals the whole scalar, or one whole item of a list,
//! compared in Unicode lower case (the same everywhere, no locale). Values are compared as the text
//! written (dates and numbers too: no conversion). A missing key, `null`/`~`/no value and an empty
//! list never match. A note whose keys differ only in upper/lower case has invalid metadata.
//!
//! Metadata (the same envelope as ui/frontmatter.js `frontmatterOf`, checked by shared fixtures):
//! the text (after its byte-order mark, line ends read as \n) starts with a `---` line, and a later
//! `---` or `...` line closes the block; at most FM_MAX_UNITS UTF-16 units and FM_MAX_LINES lines are
//! looked at. Inside, a strict subset of YAML: top-level `key: value` rows with plain or quoted
//! scalars, `[flow, lists]` on one line, `- block` lists, `|` / `>` text and comments. Nested maps,
//! anchors, aliases, tags, directives, merge keys, complex keys and duplicate keys make the metadata
//! invalid: it is counted and never searched as raw text.

use std::collections::HashMap;

pub const MAX_QUERY_UNITS: usize = 1024;
pub const MAX_FILTERS: usize = 16;
pub const FM_MAX_UNITS: usize = 65536;
pub const FM_MAX_LINES: usize = 2048;
/// Bounds on the metadata itself (over them the metadata is reported as unsupported).
pub const MAX_ROWS: usize = 128;
pub const MAX_ITEMS: usize = 128;
pub const MAX_SCALAR: usize = 4096;
/// The Markdown file types (the same as the app's Markdown language: renderer.js LANGS.markdown).
pub const MARKDOWN_EXTS: &[&str] = &["md", "markdown"];

#[derive(Debug, Clone, PartialEq)]
pub struct Filter {
    /// As written (shown back to the user).
    pub key: String,
    pub value: String,
    /// Lower case, for comparing.
    key_lc: String,
    value_lc: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Query {
    /// No filters: the old literal phrase.
    Plain(String),
    /// Filters (at least one) and at most one phrase.
    Props { filters: Vec<Filter>, phrase: Option<String> },
}

fn filter(key: String, value: String) -> Filter {
    Filter { key_lc: key.to_lowercase(), value_lc: value.to_lowercase(), key, value }
}

pub fn is_markdown(name: &str) -> bool {
    match name.rfind('.') {
        Some(i) => MARKDOWN_EXTS.contains(&name[i + 1..].to_ascii_lowercase().as_str()),
        None => false,
    }
}

/* ---------------- the query ---------------- */

enum Tok {
    Word(String),
    Quoted(String),
    Filter(Filter),
}

fn is_ws(c: char) -> bool {
    c.is_whitespace()
}

fn valid_plain_key(k: &[char]) -> bool {
    !k.is_empty() && k[0].is_alphabetic() && k.iter().all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.'))
}

/// Quoted text starting at c[i] == '"'. Returns (text, index after the closing quote).
fn read_quoted(c: &[char], i: usize) -> Result<(String, usize), String> {
    let mut s = String::new();
    let mut j = i + 1;
    while j < c.len() {
        match c[j] {
            '"' => return Ok((s, j + 1)),
            '\\' => {
                let Some(&n) = c.get(j + 1) else { return Err("A \\ at the end of quoted text escapes nothing. Write \\\\ for a backslash.".into()) };
                if !matches!(n, '"' | '\\' | ':') {
                    return Err(format!("\\{n} is not an escape. In quotes, write \\\" for a quote, \\\\ for a backslash and \\: for a colon."));
                }
                s.push(n);
                j += 2;
            }
            ch => {
                s.push(ch);
                j += 1;
            }
        }
    }
    Err("A quote is not closed. Add the closing \" (or write \\\" for a quote character).".into())
}

/// An unquoted run up to the next space, with `\:` read as a colon.
fn read_word(c: &[char], i: usize) -> (String, usize) {
    let mut s = String::new();
    let mut j = i;
    while j < c.len() && !is_ws(c[j]) {
        if c[j] == '\\' && c.get(j + 1) == Some(&':') {
            s.push(':');
            j += 2;
        } else {
            s.push(c[j]);
            j += 1;
        }
    }
    (s, j)
}

/// The value of `key:` starting at c[i]. Returns (value, index after it).
fn read_value(c: &[char], i: usize, key: &str) -> Result<(String, usize), String> {
    if i >= c.len() || is_ws(c[i]) {
        return Err(format!(
            "“{key}:” has no value. Write {key}:value (no space after the colon), {key}:\"\" for an empty value, or put the whole text in quotes to search for it literally."
        ));
    }
    if c[i] == '"' {
        let (v, j) = read_quoted(c, i)?;
        if j < c.len() && !is_ws(c[j]) {
            return Err("Put a space after the closing quote.".into());
        }
        return Ok((v, j));
    }
    Ok(read_word(c, i))
}

/// What a query means, or why it can't be run. Nothing here reads the disk.
pub fn parse_query(raw: &str) -> Result<Query, String> {
    if raw.encode_utf16().count() > MAX_QUERY_UNITS {
        return Err(format!("The search is longer than {MAX_QUERY_UNITS} characters."));
    }
    let trimmed = raw.trim();
    let legacy = || Query::Plain(trimmed.replace("\\:", ":"));
    let toks = match tokenize(trimmed) {
        Ok(t) => t,
        // Without any colon there can be no filter: the old literal phrase, quotes and all.
        Err(_) if !trimmed.contains(':') => return Ok(legacy()),
        Err(e) => return Err(e),
    };
    let filters: Vec<&Filter> = toks.iter().filter_map(|t| if let Tok::Filter(f) = t { Some(f) } else { None }).collect();
    if filters.is_empty() {
        if let [Tok::Quoted(s)] = toks.as_slice() {
            if s.trim().is_empty() {
                return Err("The quotes are empty: there is nothing to search for.".into());
            }
            return Ok(Query::Plain(s.clone()));
        }
        return Ok(legacy());
    }
    if filters.len() > MAX_FILTERS {
        return Err(format!("At most {MAX_FILTERS} property filters can be used in one search."));
    }
    // At most one phrase: neighbouring unquoted words, or one quoted phrase.
    let free: Vec<usize> = toks.iter().enumerate().filter(|(_, t)| !matches!(t, Tok::Filter(_))).map(|(i, _)| i).collect();
    let mut phrase = None;
    if !free.is_empty() {
        let contiguous = free.windows(2).all(|w| w[1] == w[0] + 1);
        let quoted = free.iter().filter(|&&i| matches!(toks[i], Tok::Quoted(_))).count();
        if !contiguous || (quoted > 0 && free.len() > 1) {
            return Err("Only one search phrase can go with property filters. Put the phrase in quotes, or keep its words together.".into());
        }
        let words: Vec<&str> = free
            .iter()
            .map(|&i| match &toks[i] {
                Tok::Word(w) | Tok::Quoted(w) => w.as_str(),
                Tok::Filter(_) => "",
            })
            .collect();
        let p = words.join(" ");
        if p.trim().is_empty() {
            return Err("The quotes are empty: there is nothing to search for.".into());
        }
        phrase = Some(p);
    }
    Ok(Query::Props { filters: filters.into_iter().cloned().collect(), phrase })
}

fn tokenize(q: &str) -> Result<Vec<Tok>, String> {
    let c: Vec<char> = q.chars().collect();
    let mut toks = Vec::new();
    let mut nfilters = 0;
    let mut push_filter = |toks: &mut Vec<Tok>, f: Filter| -> Result<(), String> {
        nfilters += 1;
        if nfilters > MAX_FILTERS {
            return Err(format!("At most {MAX_FILTERS} property filters can be used in one search."));
        }
        toks.push(Tok::Filter(f));
        Ok(())
    };
    let mut i = 0;
    while i < c.len() {
        if is_ws(c[i]) {
            i += 1;
            continue;
        }
        if c[i] == '"' {
            let (s, j) = read_quoted(&c, i)?;
            if j < c.len() && c[j] == ':' {
                if s.trim().is_empty() {
                    return Err("A quoted property name can't be empty.".into());
                }
                if s.chars().any(|ch| ch.is_control()) {
                    return Err("A property name can't contain control characters.".into());
                }
                let (v, k) = read_value(&c, j + 1, &s)?;
                push_filter(&mut toks, filter(s, v))?;
                i = k;
            } else if j < c.len() && !is_ws(c[j]) {
                return Err("Put a space after the closing quote (or a colon, for a quoted property name).".into());
            } else {
                toks.push(Tok::Quoted(s));
                i = j;
            }
            continue;
        }
        // An unquoted word: is its first unescaped colon a filter?
        let end = (i..c.len()).find(|&j| is_ws(c[j])).unwrap_or(c.len());
        let mut colon = None;
        let mut j = i;
        while j < end {
            if c[j] == '\\' && c.get(j + 1) == Some(&':') {
                j += 2;
                continue;
            }
            if c[j] == ':' {
                colon = Some(j);
                break;
            }
            j += 1;
        }
        if let Some(p) = colon {
            let key = &c[i..p];
            let rest = &c[p + 1..end];
            let drive = key.len() == 1 && key[0].is_ascii_alphabetic() && (rest.is_empty() || rest[0] == '\\' || rest[0] == '/');
            let url = rest.len() >= 2 && rest[0] == '/' && rest[1] == '/';
            if !drive && !url && valid_plain_key(key) {
                let k: String = key.iter().collect();
                let (v, n) = read_value(&c, p + 1, &k)?;
                push_filter(&mut toks, filter(k, v))?;
                i = n;
                continue;
            }
        }
        let (w, n) = read_word(&c, i);
        toks.push(Tok::Word(w));
        i = n;
    }
    Ok(toks)
}

/* ---------------- the metadata envelope ---------------- */

#[derive(Debug, PartialEq)]
pub enum Envelope<'a> {
    /// No metadata: the whole text is the body.
    None,
    /// A block: its inner text and where the body starts (byte offset and line index, 0-based).
    Meta { inner: &'a str, body_start: usize, body_line: usize },
    /// A `---` first line with no closing line.
    Unclosed,
    /// Too big to look at.
    Limit,
}

fn is_rule(line: &str, closers: bool) -> bool {
    let rest = if let Some(r) = line.strip_prefix("---") {
        r
    } else if closers {
        match line.strip_prefix("...") {
            Some(r) => r,
            None => return false,
        }
    } else {
        return false;
    };
    rest.chars().all(|c| c == ' ' || c == '\t')
}

/// Line ends as the editor has them: \r\n and \r read as \n.
pub fn normalize_eol(text: &str) -> std::borrow::Cow<'_, str> {
    if !text.contains('\r') {
        return std::borrow::Cow::Borrowed(text);
    }
    std::borrow::Cow::Owned(text.replace("\r\n", "\n").replace('\r', "\n"))
}

/// The metadata block of a decoded text with \n line ends (ui/frontmatter.js `findFrontmatter`).
pub fn envelope(text: &str) -> Envelope<'_> {
    if !text.starts_with("---") {
        return Envelope::None;
    }
    // The first FM_MAX_UNITS UTF-16 units (never half a character).
    let mut units = 0;
    let mut cut = text.len();
    for (b, ch) in text.char_indices() {
        if units + ch.len_utf16() > FM_MAX_UNITS {
            cut = b;
            break;
        }
        units += ch.len_utf16();
    }
    let head = &text[..cut];
    let truncated = cut < text.len();
    let Some(first) = head.find('\n') else { return Envelope::None };
    if !is_rule(&head[..first], false) {
        return Envelope::None;
    }
    let mut pos = first + 1;
    let mut lines = 0;
    loop {
        lines += 1;
        if lines > FM_MAX_LINES {
            return Envelope::Limit;
        }
        let (e, last) = match head[pos..].find('\n') {
            Some(k) => (pos + k, false),
            None => {
                if truncated {
                    return Envelope::Limit;
                }
                (head.len(), true)
            }
        };
        if is_rule(&head[pos..e], true) {
            let inner = &head[first + 1..pos];
            let body_start = if last { e } else { e + 1 };
            if !qualifies_as_metadata(inner) {
                return Envelope::None; // prose between two rules: Markdown
            }
            let body_line = text[..body_start].bytes().filter(|&b| b == b'\n').count();
            return Envelope::Meta { inner, body_start, body_line };
        }
        if last {
            return Envelope::Unclosed;
        }
        pos = e + 1;
    }
}

fn blank_or_comment(l: &str) -> bool {
    let t = l.trim_start_matches([' ', '\t']);
    t.is_empty() || t.starts_with('#')
}

/// A closed block is metadata if it is empty / comments only, or has a top-level "key:" line.
fn qualifies_as_metadata(inner: &str) -> bool {
    let mut content = false;
    let mut lines: Vec<&str> = inner.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    for l in lines {
        if blank_or_comment(l) {
            continue;
        }
        content = true;
        if fm_key_line(l) {
            return true;
        }
    }
    !content
}

/// After a key: `[ \t]*:` followed by a space, a tab or the line end. Returns the index after ':'.
fn colon_after(c: &[char], p: usize) -> Option<usize> {
    let mut j = p;
    while j < c.len() && (c[j] == ' ' || c[j] == '\t') {
        j += 1;
    }
    if j < c.len() && c[j] == ':' && (j + 1 == c.len() || c[j + 1] == ' ' || c[j + 1] == '\t') {
        Some(j + 1)
    } else {
        None
    }
}

/// ui/frontmatter.js FM_KEY_RE: a top-level key in column 0 (plain or quoted) and its colon.
fn fm_key_line(l: &str) -> bool {
    let c: Vec<char> = l.chars().collect();
    if c.is_empty() {
        return false;
    }
    match c[0] {
        '"' => {
            let (mut j, mut n) = (1, 0);
            while j < c.len() && n <= 1024 {
                match c[j] {
                    '"' => return colon_after(&c, j + 1).is_some(),
                    '\\' if j + 1 < c.len() => j += 2,
                    '\\' => return false,
                    _ => j += 1,
                }
                n += 1;
            }
            false
        }
        '\'' => {
            let (mut j, mut n) = (1, 0);
            while j < c.len() && n <= 1024 {
                if c[j] == '\'' {
                    if c.get(j + 1) == Some(&'\'') {
                        j += 2;
                    } else {
                        return colon_after(&c, j + 1).is_some();
                    }
                } else {
                    j += 1;
                }
                n += 1;
            }
            false
        }
        c0 => {
            let start = if c0 == '-' {
                match c.get(1) {
                    Some(&c1) if !c1.is_whitespace() && c1 != '-' => 2,
                    _ => return false,
                }
            } else if c0.is_whitespace() || "#:-?[]{},&*!|>'\"%@`".contains(c0) {
                return false;
            } else {
                1
            };
            // Lazily: the first place where `[ \t]*:` + space/end follows, within 1024 units.
            let mut units = 0;
            let mut p = start;
            loop {
                if colon_after(&c, p).is_some() {
                    return true;
                }
                if p >= c.len() || units >= 1024 {
                    return false;
                }
                units += c[p].len_utf16();
                p += 1;
            }
        }
    }
}

/* ---------------- the metadata values ---------------- */

#[derive(Debug, Clone, PartialEq)]
pub enum PVal {
    /// No value, null or ~ (never matches).
    Null,
    Scalar(String),
    /// Items that are null are left out.
    List(Vec<String>),
}

/// The properties of a note: (key, value) in lower case, for matching.
pub type Props = HashMap<String, PVal>;

fn line_err(i: usize, msg: &str) -> String {
    // Line numbers in the note: line 1 is the opening ---.
    format!("line {}: {msg}", i + 2)
}

/// Reads the metadata (the inner text of a block). Err says why it is invalid or unsupported.
pub fn read_props(inner: &str) -> Result<Props, String> {
    let mut lines: Vec<&str> = inner.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    let mut out: Props = HashMap::new();
    let mut exact: HashMap<String, ()> = HashMap::new();
    let mut i = 0;
    while i < lines.len() {
        let l = lines[i];
        if blank_or_comment(l) {
            i += 1;
            continue;
        }
        if l.starts_with([' ', '\t']) {
            return Err(line_err(i, "an indented line that does not belong to a list."));
        }
        if l.starts_with('%') {
            return Err(line_err(i, "YAML directives are not supported."));
        }
        if l.starts_with('?') {
            return Err(line_err(i, "complex keys are not supported."));
        }
        let Some((key, end)) = read_key(l) else { return Err(line_err(i, "this line is not a \"key: value\" pair.")) };
        if key == "<<" {
            return Err(line_err(i, "merge keys are not supported."));
        }
        if exact.contains_key(&key) {
            return Err(line_err(i, &format!("the key \"{key}\" appears twice.")));
        }
        exact.insert(key.clone(), ());
        let lc = key.to_lowercase();
        if out.contains_key(&lc) {
            return Err(line_err(i, &format!("the key \"{key}\" differs from another key only in upper/lower case.")));
        }
        if out.len() >= MAX_ROWS {
            return Err(line_err(i, &format!("more than {MAX_ROWS} properties.")));
        }
        let rest = strip_comment(&l[end..]).trim();
        let val;
        if rest.is_empty() {
            // A block list may follow ("- item" lines, indented or not); else the value is null.
            let mut items = Vec::new();
            let mut any = false;
            let mut j = i + 1;
            while j < lines.len() {
                let lj = lines[j];
                let t = lj.trim_start_matches([' ', '\t']);
                if t == "-" || t.starts_with("- ") || t.starts_with("-\t") {
                    any = true;
                    if items.len() >= MAX_ITEMS {
                        return Err(line_err(j, &format!("more than {MAX_ITEMS} items in a list.")));
                    }
                    let v = read_scalar(strip_comment(&t[1..]).trim()).map_err(|m| line_err(j, &m))?;
                    if let Some(v) = v {
                        items.push(v);
                    }
                    j += 1;
                    continue;
                }
                if blank_or_comment(lj) {
                    j += 1;
                    continue;
                }
                if lj.starts_with([' ', '\t']) {
                    return Err(line_err(j, "nested values are not supported."));
                }
                break;
            }
            val = if any { PVal::List(items) } else { PVal::Null };
            i = j;
        } else if let Some((fold, chomp, explicit)) = block_header(rest) {
            let (v, j) = read_block(&lines, i + 1, fold, chomp, explicit)?;
            val = PVal::Scalar(v);
            i = j;
        } else if rest.starts_with('[') {
            val = PVal::List(read_flow_list(rest).map_err(|m| line_err(i, &m))?);
            i += 1;
        } else {
            val = match read_scalar(rest).map_err(|m| line_err(i, &m))? {
                Some(s) => PVal::Scalar(s),
                None => PVal::Null,
            };
            i += 1;
        }
        out.insert(lc, val);
    }
    Ok(out)
}

/// A key at the start of a line: Some((key, index after its colon)).
fn read_key(l: &str) -> Option<(String, usize)> {
    let c: Vec<char> = l.chars().collect();
    let byte_at = |k: usize| c[..k].iter().map(|ch| ch.len_utf8()).sum::<usize>();
    match c.first()? {
        '"' => {
            let mut j = 1;
            let mut n = 0;
            while j < c.len() && n <= 1024 {
                match c[j] {
                    '"' => {
                        let end = colon_after(&c, j + 1)?;
                        let raw: String = c[1..j].iter().collect();
                        return unescape_double(&raw).map(|k| (k, byte_at(end)));
                    }
                    '\\' if j + 1 < c.len() => j += 2,
                    '\\' => return None,
                    _ => j += 1,
                }
                n += 1;
            }
            None
        }
        '\'' => {
            let mut j = 1;
            let mut n = 0;
            while j < c.len() && n <= 1024 {
                if c[j] == '\'' {
                    if c.get(j + 1) == Some(&'\'') {
                        j += 2;
                    } else {
                        let end = colon_after(&c, j + 1)?;
                        let raw: String = c[1..j].iter().collect();
                        return Some((raw.replace("''", "'"), byte_at(end)));
                    }
                } else {
                    j += 1;
                }
                n += 1;
            }
            None
        }
        &c0 => {
            if c0.is_whitespace() || "#:-?[]{},&*!|>'\"%@`".contains(c0) {
                return None;
            }
            // Lazily: the shortest key followed by `[ \t]*:` + space/end. Inside a key, ':' only when
            // not followed by a space/end, and '#' only when not after a space.
            let mut p = 1;
            let mut units = 0;
            loop {
                if let Some(end) = colon_after(&c, p) {
                    return Some((c[..p].iter().collect(), byte_at(end)));
                }
                if p >= c.len() || units >= 1024 {
                    return None;
                }
                let ch = c[p];
                let ok = match ch {
                    ':' => c.get(p + 1).is_some_and(|&n| n != ' ' && n != '\t'),
                    '#' => c[p - 1] != ' ' && c[p - 1] != '\t',
                    _ => true,
                };
                if !ok {
                    return None;
                }
                units += ch.len_utf16();
                p += 1;
            }
        }
    }
}

/// A value without its " # comment" (not inside quotes).
fn strip_comment(s: &str) -> &str {
    let mut q: Option<char> = None;
    let mut prev: Option<char> = None;
    let mut skip = false;
    for (b, ch) in s.char_indices() {
        if skip {
            skip = false;
            prev = Some(ch);
            continue;
        }
        if let Some(qc) = q {
            if ch == '\\' && qc == '"' {
                skip = true;
            } else if ch == qc {
                q = None;
            }
        } else if ch == '"' || ch == '\'' {
            if prev.is_none_or(|p| p.is_whitespace() || p == ',' || p == '[') {
                q = Some(ch);
            }
        } else if ch == '#' && prev.is_none_or(|p| p.is_whitespace()) {
            return &s[..b];
        }
        prev = Some(ch);
    }
    s
}

fn unescape_double(s: &str) -> Option<String> {
    let c: Vec<char> = s.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    let hex = |from: usize, n: usize| -> Option<u32> {
        if from + n > c.len() {
            return None;
        }
        let t: String = c[from..from + n].iter().collect();
        if !t.chars().all(|h| h.is_ascii_hexdigit()) {
            return None;
        }
        u32::from_str_radix(&t, 16).ok()
    };
    while i < c.len() {
        if c[i] != '\\' {
            out.push(c[i]);
            i += 1;
            continue;
        }
        let e = *c.get(i + 1)?;
        match e {
            'u' => {
                let v = hex(i + 2, 4)?;
                i += 6;
                if (0xD800..0xDC00).contains(&v) {
                    // A surrogate pair written as two escapes.
                    if c.get(i) == Some(&'\\') && c.get(i + 1) == Some(&'u') {
                        let lo = hex(i + 2, 4)?;
                        if (0xDC00..0xE000).contains(&lo) {
                            out.push(char::from_u32(0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00))?);
                            i += 6;
                            continue;
                        }
                    }
                    return None;
                }
                out.push(char::from_u32(v)?);
            }
            'x' => {
                out.push(char::from_u32(hex(i + 2, 2)?)?);
                i += 4;
            }
            _ => {
                out.push(match e {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    '0' => '\0',
                    ' ' => ' ',
                    _ => return None,
                });
                i += 2;
            }
        }
    }
    Some(out)
}

fn check_len(s: String) -> Result<String, String> {
    if s.chars().count() > MAX_SCALAR {
        Err(format!("a value is longer than {MAX_SCALAR} characters."))
    } else {
        Ok(s)
    }
}

/// One scalar. Ok(None) is null (no value, null or ~). Plain text is kept exactly as written.
fn read_scalar(s: &str) -> Result<Option<String>, String> {
    if s.is_empty() {
        return Ok(None);
    }
    let first = s.chars().next().unwrap_or(' ');
    match first {
        '"' => {
            let inner = s.strip_prefix('"').and_then(|r| r.strip_suffix('"')).filter(|_| s.len() >= 2);
            let ok = inner.filter(|r| {
                // No unescaped quote inside.
                let mut esc = false;
                r.chars().all(|ch| {
                    if esc {
                        esc = false;
                        return true;
                    }
                    if ch == '\\' {
                        esc = true;
                        return true;
                    }
                    ch != '"'
                }) && !esc
            });
            match ok.and_then(unescape_double) {
                Some(v) => check_len(v).map(Some),
                None => Err("a quoted value is not closed or has an unknown escape.".into()),
            }
        }
        '\'' => {
            let inner = s.strip_prefix('\'').and_then(|r| r.strip_suffix('\'')).filter(|_| s.len() >= 2);
            match inner {
                Some(r) if !r.replace("''", "").contains('\'') => check_len(r.replace("''", "'")).map(Some),
                _ => Err("a quoted value is not closed.".into()),
            }
        }
        '&' | '*' => Err("YAML anchors and aliases are not supported.".into()),
        '!' => Err("YAML tags are not supported.".into()),
        '{' => Err("nested values are not supported.".into()),
        '[' => Err("nested lists are not supported.".into()),
        '|' | '>' | '%' | '@' | '`' => Err("this value is not supported.".into()),
        _ => {
            if s == "-" || s.starts_with("- ") || s.starts_with("-\t") {
                return Err("nested lists are not supported.".into());
            }
            if s.contains(": ") || s.contains(":\t") || s.ends_with(':') {
                return Err("nested values are not supported.".into());
            }
            if matches!(s, "~" | "null" | "Null" | "NULL") {
                return Ok(None);
            }
            check_len(s.to_string()).map(Some)
        }
    }
}

/// [a, "b, c", 'd'] on one line; null items are left out.
fn read_flow_list(s: &str) -> Result<Vec<String>, String> {
    let Some(inner) = s.strip_prefix('[').and_then(|r| r.strip_suffix(']')) else {
        return Err("a [list] is not closed on its line.".into());
    };
    let mut raw = Vec::new();
    let mut cur = String::new();
    let mut q: Option<char> = None;
    let mut it = inner.chars().peekable();
    while let Some(ch) = it.next() {
        if let Some(qc) = q {
            cur.push(ch);
            if ch == '\\' && qc == '"' {
                if let Some(n) = it.next() {
                    cur.push(n);
                }
            } else if ch == qc {
                if qc == '\'' && it.peek() == Some(&'\'') {
                    cur.push(it.next().unwrap_or('\''));
                } else {
                    q = None;
                }
            }
            continue;
        }
        match ch {
            '"' | '\'' => {
                q = Some(ch);
                cur.push(ch);
            }
            ',' => {
                raw.push(std::mem::take(&mut cur).trim().to_string());
                if raw.len() > MAX_ITEMS {
                    return Err(format!("more than {MAX_ITEMS} items in a list."));
                }
            }
            '[' | '{' => return Err("nested lists are not supported.".into()),
            _ => cur.push(ch),
        }
    }
    if q.is_some() {
        return Err("a quoted value is not closed.".into());
    }
    if !cur.trim().is_empty() || !raw.is_empty() {
        raw.push(cur.trim().to_string());
    }
    if raw.len() > MAX_ITEMS {
        return Err(format!("more than {MAX_ITEMS} items in a list."));
    }
    let mut out = Vec::new();
    for it in raw {
        if it.is_empty() {
            continue; // [a, ] trailing comma
        }
        if let Some(v) = read_scalar(&it)? {
            out.push(v);
        }
    }
    Ok(out)
}

/// `|` or `>` with optional chomping (+/-) and indentation (1-9) indicators, in either order.
fn block_header(rest: &str) -> Option<(bool, char, Option<usize>)> {
    let mut c = rest.chars();
    let fold = match c.next()? {
        '|' => false,
        '>' => true,
        _ => return None,
    };
    let (mut chomp, mut ind) = (' ', None);
    for ch in c {
        match ch {
            '+' | '-' if chomp == ' ' => chomp = ch,
            '1'..='9' if ind.is_none() => ind = ch.to_digit(10).map(|d| d as usize),
            _ => return None,
        }
    }
    Some((fold, chomp, ind))
}

/// The text of a block scalar starting at line `from`. Returns (text, the next line to read).
fn read_block(lines: &[&str], from: usize, fold: bool, chomp: char, explicit: Option<usize>) -> Result<(String, usize), String> {
    let mut indent = explicit;
    let mut body: Vec<&str> = Vec::new();
    let mut j = from;
    while j < lines.len() {
        let l = lines[j];
        let spaces = l.len() - l.trim_start_matches(' ').len();
        if l.trim().is_empty() {
            body.push(if spaces > indent.unwrap_or(usize::MAX) { &l[indent.unwrap_or(0)..] } else { "" });
            j += 1;
            continue;
        }
        if spaces == 0 {
            break;
        }
        if l[spaces..].starts_with('\t') && indent.is_none_or(|n| spaces < n) {
            return Err(line_err(j, "tabs can't indent YAML text."));
        }
        let n = *indent.get_or_insert(spaces);
        if spaces < n {
            return Err(line_err(j, "a line of the text is indented less than the first one."));
        }
        body.push(&l[n..]);
        j += 1;
    }
    let trailing = body.iter().rev().take_while(|l| l.is_empty()).count();
    let content = &body[..body.len() - trailing];
    let mut s = String::new();
    if fold {
        // Folding: a line break between two ordinary lines is a space; blank lines are line breaks;
        // more-indented lines keep their line breaks.
        let more = |l: &str| l.starts_with([' ', '\t']);
        let mut blanks = 0;
        let mut prev: Option<&str> = None;
        for l in content {
            if l.is_empty() {
                blanks += 1;
                continue;
            }
            if let Some(p) = prev {
                if blanks == 0 && !more(p) && !more(l) {
                    s.push(' ');
                } else if !more(p) && !more(l) {
                    s.push_str(&"\n".repeat(blanks));
                } else {
                    s.push_str(&"\n".repeat(blanks + 1));
                }
            } else {
                s.push_str(&"\n".repeat(blanks));
            }
            s.push_str(l);
            blanks = 0;
            prev = Some(l);
        }
    } else {
        s = content.join("\n");
    }
    match chomp {
        '-' => {}
        '+' => {
            if !content.is_empty() {
                s.push('\n');
            }
            s.push_str(&"\n".repeat(trailing));
        }
        _ => {
            if !content.is_empty() {
                s.push('\n');
            }
        }
    }
    Ok((check_len(s).map_err(|m| line_err(from, &m))?, j))
}

/// Do these properties satisfy every filter?
pub fn matches(props: &Props, filters: &[Filter]) -> bool {
    filters.iter().all(|f| match props.get(&f.key_lc) {
        None | Some(PVal::Null) => false,
        Some(PVal::Scalar(s)) => s.to_lowercase() == f.value_lc,
        Some(PVal::List(items)) => items.iter().any(|s| s.to_lowercase() == f.value_lc),
    })
}

/* ---------------- one note ---------------- */

#[derive(Debug, PartialEq)]
pub enum NoteMeta<'a> {
    /// No metadata block: an ordinary non-match.
    None,
    /// Metadata that can't be used (counted, never searched as raw text).
    Invalid(String),
    Props { props: Props, body: &'a str, body_line: usize },
}

/// The metadata of a note's text (decoded, \n line ends).
pub fn note_meta(text: &str) -> NoteMeta<'_> {
    match envelope(text) {
        Envelope::None => NoteMeta::None,
        Envelope::Unclosed => NoteMeta::Invalid("the first --- line has no closing --- line.".into()),
        Envelope::Limit => NoteMeta::Invalid(format!("the metadata block is bigger than {} KiB or {FM_MAX_LINES} lines.", FM_MAX_UNITS / 1024)),
        Envelope::Meta { inner, body_start, body_line } => match read_props(inner) {
            Ok(props) => NoteMeta::Props { props, body: &text[body_start..], body_line },
            Err(e) => NoteMeta::Invalid(e),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn props(filters: &[(&str, &str)], phrase: Option<&str>) -> Query {
        Query::Props { filters: filters.iter().map(|(k, v)| filter(k.to_string(), v.to_string())).collect(), phrase: phrase.map(String::from) }
    }

    #[test]
    fn plain_queries_stay_literal() {
        assert_eq!(parse_query("brake service"), Ok(Query::Plain("brake service".into())));
        assert_eq!(parse_query("  two  spaces  "), Ok(Query::Plain("two  spaces".into())));
        assert_eq!(parse_query("\"tags:handbrake\""), Ok(Query::Plain("tags:handbrake".into())));
        assert_eq!(parse_query("tags\\:handbrake"), Ok(Query::Plain("tags:handbrake".into())));
        assert_eq!(parse_query("C:\\Users\\notes"), Ok(Query::Plain("C:\\Users\\notes".into())));
        assert_eq!(parse_query("C:"), Ok(Query::Plain("C:".into())));
        assert_eq!(parse_query("d:/x/y"), Ok(Query::Plain("d:/x/y".into())));
        assert_eq!(parse_query("https://example.com/a"), Ok(Query::Plain("https://example.com/a".into())));
        assert_eq!(parse_query("at 12:30"), Ok(Query::Plain("at 12:30".into())));
        assert_eq!(parse_query("it's \"quoted\" text"), Ok(Query::Plain("it's \"quoted\" text".into())));
        assert_eq!(parse_query("say \"hi"), Ok(Query::Plain("say \"hi".into()))); // no colon: old behaviour
        assert_eq!(parse_query("notes\\sub dir"), Ok(Query::Plain("notes\\sub dir".into())));
        assert_eq!(parse_query("\"a \\\"b\\\" c\""), Ok(Query::Plain("a \"b\" c".into())));
    }

    #[test]
    fn filters() {
        assert_eq!(parse_query("tags:handbrake"), Ok(props(&[("tags", "handbrake")], None)));
        assert_eq!(parse_query("date:2026-12-06"), Ok(props(&[("date", "2026-12-06")], None)));
        assert_eq!(parse_query("\"review date\":\"December 6\""), Ok(props(&[("review date", "December 6")], None)));
        assert_eq!(parse_query("tags:handbrake status:wip \"brake service\""), Ok(props(&[("tags", "handbrake"), ("status", "wip")], Some("brake service"))));
        assert_eq!(parse_query("tags:a brake service"), Ok(props(&[("tags", "a")], Some("brake service"))));
        assert_eq!(parse_query("tags:a tags:b"), Ok(props(&[("tags", "a"), ("tags", "b")], None)));
        assert_eq!(parse_query("status:\"\""), Ok(props(&[("status", "")], None)));
        assert_eq!(parse_query("url:\"https://x.y/z\""), Ok(props(&[("url", "https://x.y/z")], None)));
        assert_eq!(parse_query("time:12:30"), Ok(props(&[("time", "12:30")], None)));
        assert_eq!(parse_query("\"Ünïcode, key!\":x"), Ok(props(&[("Ünïcode, key!", "x")], None)));
        assert_eq!(parse_query("\"q\\\"k\":\"a\\\\b\\:c\""), Ok(props(&[("q\"k", "a\\b:c")], None)));
        assert_eq!(parse_query("año:sí"), Ok(props(&[("año", "sí")], None)));
        assert_eq!(parse_query("tags:a it's"), Ok(props(&[("tags", "a")], Some("it's"))));
    }

    #[test]
    fn query_errors() {
        for q in ["tags:", "tags: handbrake", "TODO: fix", "\"k\":", "tags:\"open", "\"k\\n\":v", "tags:\"a\"b", "\"\":x", "\"ab\"cd tags:x", "tags:a \"one\" \"two\"", "one tags:a two", "tags:a \"one\" two", "x:\"\\\""] {
            assert!(parse_query(q).is_err(), "{q} should be refused");
        }
        let many: Vec<String> = (0..17).map(|i| format!("k{i}:v")).collect();
        assert!(parse_query(&many.join(" ")).is_err());
        let sixteen: Vec<String> = (0..16).map(|i| format!("k{i}:v")).collect();
        assert!(parse_query(&sixteen.join(" ")).is_ok());
        assert!(parse_query(&"a".repeat(1024)).is_ok());
        assert!(parse_query(&"a".repeat(1025)).is_err());
        assert!(parse_query(&"😀".repeat(512)).is_ok()); // 1,024 UTF-16 units
        assert!(parse_query(&"😀".repeat(513)).is_err());
    }

    fn meta(text: &str) -> Props {
        match note_meta(text) {
            NoteMeta::Props { props, .. } => props,
            other => panic!("not props: {other:?}"),
        }
    }

    fn q(s: &str) -> Vec<Filter> {
        match parse_query(s).unwrap() {
            Query::Props { filters, .. } => filters,
            _ => panic!(),
        }
    }

    #[test]
    fn envelope_contract() {
        // The shared fixtures (tests/fixtures/frontmatter-contract.json is checked against the JS too).
        let cases = contract_cases();
        for (name, text, want) in cases {
            let got = match envelope(&text) {
                Envelope::None => "none".to_string(),
                Envelope::Unclosed => "unclosed".into(),
                Envelope::Limit => "limit".into(),
                Envelope::Meta { body_start, .. } => format!("recognized:{}", text[..body_start].encode_utf16().count()),
            };
            assert_eq!(got, want, "{name}");
        }
    }

    pub fn contract_cases() -> Vec<(String, String, String)> {
        let json = include_str!("../../../tests/fixtures/frontmatter-contract.json");
        let v: serde_json::Value = serde_json::from_str(json).unwrap();
        v.as_array()
            .unwrap()
            .iter()
            .map(|c| {
                let text = match c.get("repeat") {
                    Some(r) => c["text"].as_str().unwrap().replace("{R}", &r["unit"].as_str().unwrap().repeat(r["count"].as_u64().unwrap() as usize)),
                    None => c["text"].as_str().unwrap().to_string(),
                };
                (c["name"].as_str().unwrap().to_string(), text, c["want"].as_str().unwrap().to_string())
            })
            .collect()
    }

    #[test]
    fn values_and_matching() {
        let p = meta("---\ntags: [HandBrake, \"brake, service\", 'it''s']\nstatus: WIP # comment\ndate: 2026-12-06\nqdate: \"2026-12-06\"\nempty: []\nnothing:\nnul: null\ntilde: ~\nblank: \"\"\nlist:\n  - one\n  - \"two\"\n  -\n  - ~\nn: 1.0\n---\nbody\n");
        assert!(matches(&p, &q("tags:handbrake")));
        assert!(matches(&p, &q("tags:\"brake, service\"")));
        assert!(matches(&p, &q("tags:it's")));
        assert!(!matches(&p, &q("tags:hand"))); // whole items only
        assert!(matches(&p, &q("status:wip")));
        assert!(matches(&p, &q("STATUS:wip")));
        assert!(matches(&p, &q("date:2026-12-06 qdate:2026-12-06")));
        assert!(!matches(&p, &q("date:2026-12")));
        assert!(!matches(&p, &q("empty:\"\"")));
        assert!(!matches(&p, &q("nothing:\"\"")));
        assert!(!matches(&p, &q("nul:null")));
        assert!(!matches(&p, &q("tilde:~")));
        assert!(matches(&p, &q("blank:\"\"")));
        assert!(matches(&p, &q("list:one list:two")));
        assert!(!matches(&p, &q("missing:x")));
        assert!(!matches(&p, &q("n:1")));
        assert!(matches(&p, &q("n:1.0")));
        assert!(!matches(&p, &q("tags:handbrake status:done")));
        // Unicode lower case, no locale.
        let p = meta("---\n\"Review Date\": \"December 6\"\nΣτάτους: ΆΛΦΑ\n---\n");
        assert!(matches(&p, &q("\"review date\":\"december 6\"")));
        assert!(matches(&p, &q("στάτους:άλφα")));
    }

    #[test]
    fn block_text() {
        let p = meta("---\nlit: |\n  a\n  b\nfold: >\n  a\n  b\n\n  c\nstrip: |-\n  x\n---\n");
        assert_eq!(p["lit"], PVal::Scalar("a\nb\n".into()));
        assert_eq!(p["fold"], PVal::Scalar("a b\nc\n".into()));
        assert_eq!(p["strip"], PVal::Scalar("x".into()));
    }

    #[test]
    fn invalid_metadata() {
        for (name, text) in [
            ("duplicate", "---\na: 1\na: 2\n---\n"),
            ("case collision", "---\nTags: a\ntags: b\n---\n"),
            ("nested map", "---\na:\n  b: c\n---\n"),
            ("inline map", "---\na: {b: c}\n---\n"),
            ("nested value", "---\na: b: c\n---\n"),
            ("anchor", "---\na: &x 1\n---\n"),
            ("alias", "---\na: *x\n---\n"),
            ("tag", "---\na: !!str 1\n---\n"),
            ("merge", "---\n<<: x\n---\n"),
            ("directive", "---\n%YAML 1.2\na: 1\n---\n"),
            ("complex key", "---\n? a\na: 1\n---\n"),
            ("nested list", "---\na: [b, [c]]\n---\n"),
            ("open quote", "---\na: \"b\n---\n"),
            ("bad escape", "---\na: \"\\q\"\n---\n"),
            ("indented", "---\na: b\n  c\n---\n"),
            ("top-level list", "---\na: 1\n- b\n---\n"),
            ("unclosed list", "---\na: [b, c\n---\n"),
            ("long value", &format!("---\na: {}\n---\n", "x".repeat(MAX_SCALAR + 1))),
            ("too many rows", &format!("---\n{}---\n", (0..=MAX_ROWS).map(|i| format!("k{i}: v\n")).collect::<String>())),
            ("too many items", &format!("---\na: [{}]\n---\n", vec!["x"; MAX_ITEMS + 1].join(","))),
            ("unclosed", "---\na: 1\n"),
        ] {
            assert!(matches!(note_meta(text), NoteMeta::Invalid(_)), "{name}");
        }
        assert!(matches!(note_meta(&format!("---\na: {}\n---\n", "x".repeat(MAX_SCALAR))), NoteMeta::Props { .. }));
        assert!(matches!(note_meta(&format!("---\n{}---\n", (0..MAX_ROWS).map(|i| format!("k{i}: v\n")).collect::<String>())), NoteMeta::Props { .. }));
        assert!(matches!(note_meta(&format!("---\na: [{}]\n---\n", vec!["x"; MAX_ITEMS].join(","))), NoteMeta::Props { .. }));
        // Not metadata at all: ordinary non-matches.
        assert_eq!(note_meta("# Title\n\ntags: x\n"), NoteMeta::None);
        assert_eq!(note_meta("---\nJust prose between rules.\n---\n"), NoteMeta::None);
        assert_eq!(note_meta("text\n---\ntags: x\n---\n"), NoteMeta::None);
    }

    #[test]
    fn body_position() {
        let NoteMeta::Props { body, body_line, .. } = note_meta("---\na: 1\n...\nline one\nline two") else { panic!() };
        assert_eq!(body, "line one\nline two");
        assert_eq!(body_line, 3);
        assert_eq!(normalize_eol("---\r\na: 1\r---\n"), "---\na: 1\n---\n");
    }
}
