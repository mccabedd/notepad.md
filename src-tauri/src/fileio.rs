//! Reading and writing documents: encoding detection, Windows-1252 ("ANSI") support and
//! crash-safe saving (write a temporary file next to the document, then swap it in).

use std::fs;
use std::io::Write;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// Windows-1252 bytes 0x80..=0x9F. The five bytes Windows leaves undefined (0x81, 0x8D, 0x8F,
/// 0x90, 0x9D) map to the matching control characters, like Windows itself does, so every byte
/// still reads and writes back unchanged.
const CP1252_HIGH: [char; 32] = [
    '\u{20AC}', '\u{0081}', '\u{201A}', '\u{0192}', '\u{201E}', '\u{2026}', '\u{2020}', '\u{2021}',
    '\u{02C6}', '\u{2030}', '\u{0160}', '\u{2039}', '\u{0152}', '\u{008D}', '\u{017D}', '\u{008F}',
    '\u{0090}', '\u{2018}', '\u{2019}', '\u{201C}', '\u{201D}', '\u{2022}', '\u{2013}', '\u{2014}',
    '\u{02DC}', '\u{2122}', '\u{0161}', '\u{203A}', '\u{0153}', '\u{009D}', '\u{017E}', '\u{0178}',
];

fn cp1252_decode(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|&b| if (0x80..0xA0).contains(&b) { CP1252_HIGH[(b - 0x80) as usize] } else { b as char })
        .collect()
}

fn cp1252_byte(c: char) -> Option<u8> {
    let u = c as u32;
    if u < 0x80 || (0xA0..0x100).contains(&u) {
        return Some(u as u8);
    }
    CP1252_HIGH.iter().position(|&h| h == c).map(|i| 0x80 + i as u8)
}

/// Encoded bytes, or None when some character cannot be stored in ANSI.
fn cp1252_encode(content: &str) -> Option<Vec<u8>> {
    content.chars().map(cp1252_byte).collect()
}

/// Said when a file is refused; the file itself is never touched by a refused open.
const NOT_CHANGED: &str = "It was not opened, and the file has not been changed.";

/// Well-known binary file signatures (the start of the file). An extension is never used.
const BINARY_SIGNATURES: &[&[u8]] = &[
    b"MZ",                                    // Windows programs and libraries (checked further below)
    b"\x7FELF",                               // Linux programs
    b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08", // ZIP, and Office / JAR / APK files built on it
    b"\x89PNG\r\n\x1A\n",
    b"GIF87a", b"GIF89a",
    b"\xFF\xD8\xFF",                          // JPEG
    b"%PDF-",
    b"\x1F\x8B",                              // gzip
    b"Rar!\x1A\x07",
    b"7z\xBC\xAF\x27\x1C",
    b"\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1",      // old Office documents
    b"SQLite format 3\x00",
    b"\xCA\xFE\xBA\xBE",                      // Java class / macOS universal binary
    b"\x00asm",                               // WebAssembly
    b"wOFF", b"wOF2", b"OTTO",                // fonts
];

fn has_binary_signature(b: &[u8]) -> bool {
    BINARY_SIGNATURES.iter().any(|sig| {
        if !b.starts_with(sig) {
            return false;
        }
        if *sig == b"MZ" {
            // "MZ" can start ordinary text: only a real program header counts (offset of "PE\0\0" at 0x3C).
            if b.len() < 0x40 {
                return false;
            }
            let pe = u32::from_le_bytes([b[0x3C], b[0x3D], b[0x3E], b[0x3F]]) as usize;
            return pe + 4 <= b.len() && &b[pe..pe + 4] == b"PE\0\0";
        }
        true
    })
}

/// Bytes that ordinary text never needs: C0 controls other than tab, LF, VT, FF, CR and ESC, and DEL.
fn is_odd_control(c: u8) -> bool {
    (c < 0x20 && !matches!(c, 0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x1B)) || c == 0x7F
}

/// Text that contains NUL bytes is still text when the NULs are few and local (a run of 33 in the
/// middle of a note, a stray NUL in a log): everything else must be valid UTF-8, the NULs must sit
/// in a handful of runs and make up a minority of the file, and most of the other bytes must be
/// printable. Data padded with zeros all through it (records, images, programs) fails at least one.
fn nul_text_is_plausible(b: &[u8]) -> bool {
    let nuls = b.iter().filter(|&&c| c == 0).count();
    if nuls * 2 >= b.len() {
        return false;
    }
    let mut runs = 0;
    let mut prev_nul = false;
    for &c in b {
        if c == 0 && !prev_nul {
            runs += 1;
        }
        prev_nul = c == 0;
    }
    if runs > 8 {
        return false;
    }
    if std::str::from_utf8(b).is_err() {
        return false;
    }
    let printable = b.iter().filter(|&&c| c >= 0x20 && c != 0x7F || matches!(c, 0x09 | 0x0A | 0x0D)).count();
    printable * 2 >= b.len()
}

/// Bytes that are not UTF-8 are read as Windows ANSI only when they look like Western text:
/// few odd control bytes and at least half plain ASCII. Patterned data (all 0xFF) has far more
/// high bytes than any Western-language text, and random or compressed data has about one odd
/// control byte in ten. The limit on high bytes is loose on purpose: a short line of accented
/// words with smart quotes can be a third high bytes, and v2.1.4 opened every such file.
fn ansi_text_is_plausible(b: &[u8]) -> bool {
    let odd = b.iter().filter(|&&c| is_odd_control(c)).count();
    let high = b.iter().filter(|&&c| c >= 0x80).count();
    odd * 20 <= b.len() && high * 2 <= b.len()
}

/// UTF-16 without a byte order mark, recognised only from strong evidence: an even length, one
/// byte of almost every pair zero (ASCII-range text) and the other almost never, and the whole
/// file decoding strictly. Returns true for little-endian.
fn bomless_utf16(b: &[u8]) -> Option<bool> {
    if b.len() < 16 || b.len() % 2 != 0 {
        return None;
    }
    let pairs = b.len() / 2;
    let zero_even = b.iter().step_by(2).filter(|&&c| c == 0).count();
    let zero_odd = b.iter().skip(1).step_by(2).filter(|&&c| c == 0).count();
    let le = if zero_odd * 10 >= pairs * 7 && zero_even * 20 <= pairs {
        true
    } else if zero_even * 10 >= pairs * 7 && zero_odd * 20 <= pairs {
        false
    } else {
        return None;
    };
    let units = utf16_units(b, le);
    let s = String::from_utf16(&units).ok()?;
    // Plausible text: hardly any odd control characters once decoded.
    let odd = s.chars().filter(|&c| (c as u32) < 0x80 && is_odd_control(c as u8)).count();
    (odd * 20 <= s.chars().count()).then_some(le)
}

fn utf16_units(b: &[u8], le: bool) -> Vec<u16> {
    b.chunks_exact(2).map(|c| if le { u16::from_le_bytes([c[0], c[1]]) } else { u16::from_be_bytes([c[0], c[1]]) }).collect()
}

/// Strict UTF-16: an odd trailing byte or an unpaired surrogate is refused rather than dropped or
/// replaced, because saving the text back could not reproduce those bytes.
fn decode_utf16(b: &[u8], le: bool, what: &str) -> Result<String, String> {
    if b.len() % 2 != 0 {
        return Err(format!("This {what} file has an odd number of bytes (a stray byte at the end), so it can't be saved back exactly. {NOT_CHANGED}"));
    }
    String::from_utf16(&utf16_units(b, le)).map_err(|_| format!("This {what} file contains broken characters (unpaired surrogates) that can't be saved back exactly. {NOT_CHANGED}"))
}

/// Returns the text and the encoding name the page keeps for saving it back: utf8, utf8bom,
/// utf16le, utf16be (with a byte order mark), utf16le-nobom, utf16be-nobom, or latin1 (Windows
/// ANSI / Windows-1252; the name stays "latin1" so saved sessions still match).
///
/// Every accepted file decodes to text that `encode` turns back into exactly the same bytes.
/// Anything that could not be written back exactly is refused (with the file untouched), never
/// repaired, replaced or truncated: NUL and other control characters are kept as text.
pub fn decode(bytes: &[u8]) -> Result<(String, &'static str), String> {
    // UTF-32 before UTF-16: FF FE 00 00 also starts with the UTF-16 LE mark.
    if bytes.starts_with(&[0xFF, 0xFE, 0x00, 0x00]) || bytes.starts_with(&[0x00, 0x00, 0xFE, 0xFF]) {
        return Err(format!("This file is UTF-32 text, which notepad.md does not support. {NOT_CHANGED}"));
    }
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8(bytes[3..].to_vec())
            .map(|s| (s, "utf8bom"))
            .map_err(|_| format!("This file starts with a UTF-8 marker but contains bytes that are not valid UTF-8, so it can't be saved back exactly. {NOT_CHANGED}"));
    }
    if bytes.starts_with(&[0xFF, 0xFE]) || bytes.starts_with(&[0xFE, 0xFF]) {
        let le = bytes[0] == 0xFF;
        return decode_utf16(&bytes[2..], le, "UTF-16").map(|s| (s, if le { "utf16le" } else { "utf16be" }));
    }
    if bytes.is_empty() {
        return Ok((String::new(), "utf8"));
    }
    if has_binary_signature(bytes) {
        return Err(format!("This is a binary file (a program, archive, image or similar), not text. {NOT_CHANGED}"));
    }
    if bytes.contains(&0) {
        if let Some(le) = bomless_utf16(bytes) {
            return decode_utf16(bytes, le, "UTF-16").map(|s| (s, if le { "utf16le-nobom" } else { "utf16be-nobom" }));
        }
        if nul_text_is_plausible(bytes) {
            // Valid UTF-8 was checked above.
            return Ok((String::from_utf8(bytes.to_vec()).unwrap_or_default(), "utf8"));
        }
        return Err(format!("This looks like a binary file, not text. {NOT_CHANGED}"));
    }
    match String::from_utf8(bytes.to_vec()) {
        Ok(s) => Ok((s, "utf8")),
        Err(_) if ansi_text_is_plausible(bytes) => Ok((cp1252_decode(bytes), "latin1")),
        Err(_) => Err(format!("This looks like a binary file, not text. {NOT_CHANGED}")),
    }
}

/// Said by `encode` when the text can't be stored in the file's encoding: the page asks the user
/// before saving it in another encoding (never as a side effect of Save).
pub const NEEDS_CONVERSION: &str = "NEEDS_CONVERSION";

/// The bytes to write for `content` in `encoding`. ANSI text holding a character ANSI cannot
/// store is refused with NEEDS_CONVERSION; the page then asks whether to save it as UTF-8.
pub fn encode(content: &str, encoding: &str) -> Result<(Vec<u8>, &'static str), String> {
    Ok(match encoding {
        "utf8bom" => {
            let mut v = vec![0xEF, 0xBB, 0xBF];
            v.extend_from_slice(content.as_bytes());
            (v, "utf8bom")
        }
        "utf16le" | "utf16be" | "utf16le-nobom" | "utf16be-nobom" => {
            let le = encoding.starts_with("utf16le");
            let bom = !encoding.ends_with("-nobom");
            let mut v = Vec::with_capacity(content.len() * 2 + 2);
            if bom {
                v.extend_from_slice(if le { &[0xFF, 0xFE] } else { &[0xFE, 0xFF] });
            }
            for u in content.encode_utf16() {
                v.extend_from_slice(&if le { u.to_le_bytes() } else { u.to_be_bytes() });
            }
            let used = match (le, bom) {
                (true, true) => "utf16le",
                (false, true) => "utf16be",
                (true, false) => "utf16le-nobom",
                (false, false) => "utf16be-nobom",
            };
            (v, used)
        }
        "latin1" => match cp1252_encode(content) {
            Some(v) => (v, "latin1"),
            None => return Err(NEEDS_CONVERSION.into()),
        },
        _ => (content.as_bytes().to_vec(), "utf8"),
    })
}

#[link(name = "kernel32")]
extern "system" {
    fn ReplaceFileW(
        replaced: *const u16,
        replacement: *const u16,
        backup: *const u16,
        flags: u32,
        exclude: *const core::ffi::c_void,
        reserved: *const core::ffi::c_void,
    ) -> i32;
}

fn wide(p: &Path) -> Vec<u16> {
    p.as_os_str().encode_wide().chain(std::iter::once(0)).collect()
}

/// The `\\?\` form of a path, for a Win32 call that (unlike Rust's own fs functions) does not get it
/// automatically: without it ReplaceFileW fails once a path passes 260 characters. A save makes the
/// temporary and backup names about 25 characters longer than the document's, so a document whose own
/// path was 236-259 characters opened fine but could not be saved ("The folder no longer exists").
/// The path is made absolute first (GetFullPathNameW: `/` becomes `\`, `.` and `..` are resolved),
/// because the `\\?\` form is taken literally.
fn verbatim(p: &Path) -> PathBuf {
    let s = p.as_os_str().to_string_lossy();
    if s.starts_with(r"\\?\") || s.starts_with(r"\\.\") {
        return p.to_path_buf();
    }
    let Ok(abs) = std::path::absolute(p) else { return p.to_path_buf() };
    let a = abs.to_string_lossy().to_string();
    if let Some(unc) = a.strip_prefix(r"\\") {
        PathBuf::from(format!(r"\\?\UNC\{unc}"))
    } else if a.as_bytes().get(1) == Some(&b':') {
        PathBuf::from(format!(r"\\?\{a}"))
    } else {
        abs
    }
}

/// Turns a Windows error into something a person can act on.
pub fn friendly_error(e: &std::io::Error) -> String {
    match e.raw_os_error() {
        Some(5) => "Windows refused access. The file may be read-only, or you may not have permission to change it.".into(),
        Some(32) | Some(33) => "The file is in use by another program. Close it there and try again.".into(),
        Some(39) | Some(112) => "There is not enough free disk space.".into(),
        Some(3) => "The folder no longer exists.".into(),
        Some(19) => "The disk is write-protected.".into(),
        _ => e.to_string(),
    }
}

fn temp_path_for(path: &Path) -> PathBuf {
    let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    // Unique per save, so two saves of the same file at once never share a temporary file.
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    path.with_file_name(format!(".{}.{}-{}.notepadmd-tmp", name, std::process::id(), n))
}

/// Where ReplaceFileW moves the original while it swaps the files in (same folder, so same volume).
fn backup_path_for(tmp: &Path) -> PathBuf {
    tmp.with_extension("notepadmd-bak")
}

/// After ReplaceFileW failed: make sure a document is back at `path`.
///
/// Some failures happen after Windows has already moved the original out of the way (error 1176
/// "the replaced file no longer exists", 1177 "still exists with a different name"). Deleting the
/// temporary file then, as a plain cleanup would, leaves no file at all. So: if the document is
/// missing, the new contents (what the user asked to save) are moved into place; if that fails too,
/// the original is put back from the backup. Only when the document is safely at `path` are the
/// leftovers removed. Returns true when the new contents ended up saved.
fn recover_after_failed_replace(path: &Path, tmp: &Path, backup: &Path) -> bool {
    let mut saved = false;
    if !path.exists() {
        if tmp.exists() && fs::rename(tmp, path).is_ok() {
            saved = true;
        } else if backup.exists() {
            let _ = fs::rename(backup, path);
        }
    }
    if path.exists() {
        let _ = fs::remove_file(tmp);
        let _ = fs::remove_file(backup);
    }
    saved
}

/// Saves `bytes` to `path` without ever leaving a half-written document behind:
/// the new contents go to a temporary file in the same folder, are flushed to disk, and then
/// replace the original in one step (ReplaceFileW keeps its attributes, permissions and creation
/// time). If writing the temporary file fails, the original is untouched. If the swap itself fails
/// part-way (Windows had already moved the original aside), the document is put back in place,
/// with the new contents when possible, otherwise the original.
pub fn save_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
    // A symbolic link: save into the file it points to and keep the link itself.
    let resolved;
    let path = match fs::symlink_metadata(path) {
        Ok(m) if m.file_type().is_symlink() => {
            resolved = fs::canonicalize(path).map_err(|e| friendly_error(&e))?;
            resolved.as_path()
        }
        _ => path,
    };
    if let Ok(meta) = fs::metadata(path) {
        if meta.is_dir() {
            return Err("That is a folder, not a file.".into());
        }
        if meta.permissions().readonly() {
            return Err("The file is read-only. Use Save As to save a copy somewhere else.".into());
        }
    }
    let tmp = temp_path_for(path);
    let write_tmp = || -> std::io::Result<()> {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()
    };
    if let Err(e) = write_tmp() {
        let _ = fs::remove_file(&tmp);
        // Some folders let you change a file but not create new ones. Writing over the original
        // there could leave it half-written if anything failed part-way, so the save is refused
        // instead (the original stays exactly as it was) and Save As is suggested.
        if e.kind() == std::io::ErrorKind::PermissionDenied {
            return Err("This folder doesn't allow new files to be created, which a safe save needs (the document is first written to a temporary file next to it). Your file has not been changed. Use Save As to save it somewhere else.".into());
        }
        return Err(friendly_error(&e));
    }
    if !path.exists() {
        return fs::rename(&tmp, path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            friendly_error(&e)
        });
    }
    // The original is moved to a backup name during the swap, so a failure part-way through can
    // always be undone (see recover_after_failed_replace).
    let backup = backup_path_for(&tmp);
    // 0x2 = REPLACEFILE_IGNORE_MERGE_ERRORS
    let ok = unsafe { ReplaceFileW(wide(&verbatim(path)).as_ptr(), wide(&verbatim(&tmp)).as_ptr(), wide(&verbatim(&backup)).as_ptr(), 0x2, std::ptr::null(), std::ptr::null()) };
    if ok != 0 {
        let _ = fs::remove_file(&backup);
        return Ok(());
    }
    let e = std::io::Error::last_os_error();
    if recover_after_failed_replace(path, &tmp, &backup) {
        return Ok(());
    }
    if !path.exists() {
        // Nothing could be put back (very unlikely): say exactly where the copies are.
        return Err(format!(
            "{} The file could not be put back in place. Your text is still open here (use Save As), and copies may be next to it: {} (new) or {} (previous).",
            friendly_error(&e),
            tmp.display(),
            backup.display()
        ));
    }
    Err(friendly_error(&e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ansi_smart_quotes_euro_and_accents() {
        let bytes = b"\x93Caf\xe9\x94 costs \x8010 \x96 na\xefve\x85";
        let (s, enc) = decode(bytes).unwrap();
        assert_eq!(enc, "latin1");
        assert_eq!(s, "\u{201C}Caf\u{e9}\u{201D} costs \u{20AC}10 \u{2013} na\u{ef}ve\u{2026}");
        let (back, used) = encode(&s, enc).unwrap();
        assert_eq!(used, "latin1");
        assert_eq!(back, bytes.to_vec());
        // A short line that is a third accented letters and smart quotes still opens (it did in v2.1.4).
        let short = b"\x93Caf\xe9\x94 \x8010 \x96 na\xefve\x85\r\n";
        let (s, enc) = decode(short).unwrap();
        assert_eq!(enc, "latin1");
        assert_eq!(encode(&s, enc).unwrap().0, short.to_vec());
    }

    #[test]
    fn random_bytes_without_nul_are_refused() {
        // Compressed or random data: no NUL, not UTF-8, about one odd control byte in ten.
        let mut x: u32 = 12345;
        let data: Vec<u8> = (0..4096).map(|_| { x = x.wrapping_mul(1103515245).wrapping_add(12345); (x >> 16) as u8 }).map(|c| if c == 0 { 1 } else { c }).collect();
        assert!(decode(&data).is_err());
    }

    #[test]
    fn every_ansi_byte_round_trips() {
        // The table itself is a bijection over all 256 bytes, including the five undefined ones.
        let bytes: Vec<u8> = (0u8..=255).collect();
        let s = cp1252_decode(&bytes);
        assert_eq!(cp1252_encode(&s).unwrap(), bytes);
        // And a Western-looking file with every high byte in it opens as ANSI and saves back exactly.
        let mut text = b"Plain Western text with a few accents. ".repeat(10);
        text.extend((0x80u8..=0xFF).collect::<Vec<_>>());
        text.extend(b" The end.".repeat(10));
        let (s, enc) = decode(&text).unwrap();
        assert_eq!(enc, "latin1");
        assert_eq!(encode(&s, enc).unwrap().0, text);
    }

    #[test]
    fn ansi_with_unrepresentable_text_needs_a_decision() {
        assert_eq!(encode("caf\u{e9} \u{65E5}\u{672C}", "latin1").unwrap_err(), NEEDS_CONVERSION);
        // Saving as UTF-8 is a separate, explicit request.
        assert_eq!(encode("caf\u{e9} \u{65E5}", "utf8").unwrap().0, "caf\u{e9} \u{65E5}".as_bytes());
    }

    #[test]
    fn utf_encodings_round_trip() {
        let text = "h\u{e9}llo \u{20AC} \u{1F600}\r\nline2 with a \0 NUL and plain ASCII text";
        for enc in ["utf8", "utf8bom", "utf16le", "utf16be", "utf16le-nobom", "utf16be-nobom"] {
            let (bytes, used) = encode(text, enc).unwrap();
            assert_eq!(used, enc);
            let (back, got) = decode(&bytes).unwrap();
            assert_eq!(back, text, "{}", enc);
            assert_eq!(got, enc);
        }
    }

    /// The layout of the owner's NVCleanInstall.md (a run of 33 NULs between two lines of a
    /// frontmatter note), rebuilt from its structure without its text.
    #[test]
    fn a_run_of_nuls_in_a_note_is_text_and_round_trips() {
        let mut b = b"---\ntype: guide\ntags:\n  - x\n---\n\n**Enable:**\nA\nB\nAnsel\n".to_vec();
        b.extend([0u8; 33]);
        b.extend(b"\n\n## Related\n- [[Some note]]\n");
        let (s, enc) = decode(&b).unwrap();
        assert_eq!(enc, "utf8");
        assert_eq!(s.matches('\0').count(), 33);
        assert_eq!(encode(&s, enc).unwrap().0, b);
        // An edit elsewhere keeps the run intact.
        let edited = s.replacen("Ansel", "Ansel!", 1);
        let out = encode(&edited, enc).unwrap().0;
        assert_eq!(out.len(), b.len() + 1);
        assert_eq!(out.iter().filter(|&&c| c == 0).count(), 33);
        // Separate single NULs and every C0 control with ANSI escape sequences are text too.
        for t in [&b"# Alpha\nleft\0right\r# Beta\n\0last"[..], &b"C0: \0\x01\x02\x03\x07\x08\t\n\x0b\x0c\r\x0e\x1a\x1b\x1f\x7f\r\n\x1b[31mred\x1b[0m end\n"[..]] {
            let (s, enc) = decode(t).unwrap();
            assert_eq!(encode(&s, enc).unwrap().0, t);
        }
    }

    #[test]
    fn binary_is_refused() {
        for b in [
            &[0u8; 4096][..],                                 // all zero
            &[0xFFu8; 4096][..],                              // no NUL, not text
            b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR",                 // signature
            b"PK\x03\x04 a zip file",                         // signature, no NUL
            &b"rec1\0\0\0\0rec2\0\0\0\0rec3\0\0\0\0rec4\0\0\0\0rec5\0\0\0\0rec6\0\0\0\0rec7\0\0\0\0rec8\0\0\0\0rec9\0\0\0\0"[..], // zero-padded records
            b"\xFF\xFE\0\0A\0\0\0",                           // UTF-32 LE
            b"\0\0\xFE\xFF\0\0\0A",                           // UTF-32 BE
        ] {
            assert!(decode(b).is_err(), "{:?}", &b[..b.len().min(12)]);
        }
        // Text that merely starts with "MZ" is not a program.
        assert_eq!(decode(b"MZ is a postcode area").unwrap().1, "utf8");
    }

    #[test]
    fn broken_unicode_is_refused_not_repaired() {
        // UTF-16 with an odd trailing byte, or an unpaired surrogate: refused (the odd byte used to vanish).
        assert!(decode(b"\xFF\xFEL\0M\0G").unwrap_err().contains("odd number"));
        assert!(decode(b"\xFF\xFEL\0\0\xD8M\0").unwrap_err().contains("unpaired"));
        assert!(decode(b"\xFE\xFF\0L\xDC\0").unwrap_err().contains("unpaired"));
        // A UTF-8 marker is authoritative: malformed bytes after it are refused, not reinterpreted.
        assert!(decode(b"\xEF\xBB\xBFok \x80 bad").is_err());
        // An embedded FEFF is text, not a marker.
        let t = "a\u{FEFF}b";
        assert_eq!(decode(t.as_bytes()).unwrap(), (t.to_string(), "utf8"));
    }

    #[test]
    fn utf16_without_a_marker_needs_strong_evidence() {
        let text = "Plain text saved as UTF-16 without a byte order mark.\r\n";
        let le: Vec<u8> = text.encode_utf16().flat_map(|u| u.to_le_bytes()).collect();
        let be: Vec<u8> = text.encode_utf16().flat_map(|u| u.to_be_bytes()).collect();
        assert_eq!(decode(&le).unwrap(), (text.to_string(), "utf16le-nobom"));
        assert_eq!(decode(&be).unwrap(), (text.to_string(), "utf16be-nobom"));
        assert_eq!(encode(text, "utf16le-nobom").unwrap().0, le);
        // Too short to tell: not guessed.
        assert!(decode(b"A\0B\0").is_err());
    }

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("notepadmd-fileio-test-{}-{}", std::process::id(), name));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn save_creates_and_replaces_without_leftovers() {
        let d = scratch("save");
        let p = d.join("doc.txt");
        save_file(&p, b"first").unwrap();
        save_file(&p, b"second, longer").unwrap();
        assert_eq!(fs::read(&p).unwrap(), b"second, longer");
        save_file(&p, b"3").unwrap();
        assert_eq!(fs::read(&p).unwrap(), b"3");
        let names: Vec<_> = fs::read_dir(&d).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names.len(), 1, "temporary files left behind: {:?}", names);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn verbatim_forms() {
        assert_eq!(verbatim(Path::new(r"C:/a/b/../c.md")), PathBuf::from(r"\\?\C:\a\c.md"));
        assert_eq!(verbatim(Path::new(r"\\srv\share\x.md")), PathBuf::from(r"\\?\UNC\srv\share\x.md"));
        assert_eq!(verbatim(Path::new(r"\\?\C:\already.md")), PathBuf::from(r"\\?\C:\already.md"));
    }

    /// A document whose path is just under 260 characters: its temporary and backup names pass 260,
    /// which ReplaceFileW could not handle without the \\?\ form (regression in the v2.4.3 full run).
    #[test]
    fn save_replaces_a_file_whose_temporary_name_passes_max_path() {
        let d = scratch("longpath");
        let base = d.to_string_lossy().len();
        for total in [240usize, 255, 259] {
            let p = d.join(format!("{}.md", "n".repeat(total - base - 4)));
            assert_eq!(p.to_string_lossy().len(), total);
            save_file(&p, b"first").unwrap();
            save_file(&p, b"second").unwrap_or_else(|e| panic!("path of {total} characters: {e}"));
            assert_eq!(fs::read(&p).unwrap(), b"second");
        }
        let names: Vec<_> = fs::read_dir(&d).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names.len(), 3, "temporary files left behind: {:?}", names);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn read_only_file_is_left_alone() {
        let d = scratch("ro");
        let p = d.join("ro.txt");
        fs::write(&p, b"original").unwrap();
        let mut perm = fs::metadata(&p).unwrap().permissions();
        perm.set_readonly(true);
        fs::set_permissions(&p, perm.clone()).unwrap();
        let e = save_file(&p, b"new").unwrap_err();
        assert!(e.contains("read-only"), "{}", e);
        assert_eq!(fs::read(&p).unwrap(), b"original");
        #[allow(clippy::permissions_set_readonly_false)]
        perm.set_readonly(false);
        fs::set_permissions(&p, perm).unwrap();
        let _ = fs::remove_dir_all(&d);
    }

    /// A folder where the file may be changed but no new file may be created: the save is refused
    /// (no writing over the original in place) and the original is left exactly as it was.
    #[test]
    fn folder_without_create_rights_never_overwrites_in_place() {
        let d = scratch("nocreate");
        let p = d.join("doc.txt");
        fs::write(&p, b"original").unwrap();
        let user = std::env::var("USERNAME").unwrap();
        let ds = d.to_string_lossy().to_string();
        // Deny "create files" (WD on a folder) for this folder only; the file keeps its own rights.
        let icacls = |args: &[&str]| std::process::Command::new("icacls").args(args).output().unwrap();
        let out = icacls(&[&ds, "/deny", &format!("{}:(WD)", user)]);
        assert!(out.status.success(), "icacls: {}", String::from_utf8_lossy(&out.stdout));
        assert!(fs::File::create(d.join("probe.txt")).is_err(), "the folder should refuse new files");
        let e = save_file(&p, b"new contents");
        icacls(&[&ds, "/remove:d", &user]);
        let e = e.unwrap_err();
        assert!(e.contains("Save As") && e.contains("has not been changed"), "{}", e);
        assert_eq!(fs::read(&p).unwrap(), b"original");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 1, "no temporary file left behind");
        let _ = fs::remove_dir_all(&d);
    }

    /// The states ReplaceFileW can leave behind when it fails part-way (Microsoft's documentation,
    /// errors 1176 / 1177): each one ends with a document at the path and no leftovers.
    #[test]
    fn failed_swap_always_leaves_a_document() {
        let d = scratch("swap");
        let p = d.join("doc.txt");
        let tmp = d.join(".doc.txt.1-0.notepadmd-tmp");
        let bak = backup_path_for(&tmp);
        // 1176 without a backup name: the original is gone, the new text is still in the temporary file.
        fs::write(&tmp, b"new").unwrap();
        assert!(recover_after_failed_replace(&p, &tmp, &bak));
        assert_eq!(fs::read(&p).unwrap(), b"new");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 1);
        // 1177: the original was moved to the backup name and the temporary file can't be moved
        // either (here: it's gone): the original comes back.
        fs::rename(&p, &bak).unwrap();
        assert!(!recover_after_failed_replace(&p, &tmp, &bak));
        assert_eq!(fs::read(&p).unwrap(), b"new");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 1);
        // 1175 and other early failures: nothing moved, the document is untouched, leftovers go.
        fs::write(&tmp, b"newer").unwrap();
        fs::write(&bak, b"stale").unwrap();
        assert!(!recover_after_failed_replace(&p, &tmp, &bak));
        assert_eq!(fs::read(&p).unwrap(), b"new");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 1);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn locked_file_keeps_its_contents() {
        use std::os::windows::fs::OpenOptionsExt;
        let d = scratch("locked");
        let p = d.join("locked.txt");
        fs::write(&p, b"original").unwrap();
        // Open with no sharing at all, like an editor holding the file exclusively.
        let held = fs::OpenOptions::new().read(true).share_mode(0).open(&p).unwrap();
        let e = save_file(&p, b"new").unwrap_err();
        assert!(e.contains("in use"), "{}", e);
        drop(held);
        assert_eq!(fs::read(&p).unwrap(), b"original");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 1, "temporary file left behind");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn saving_through_a_symlink_keeps_the_link() {
        let d = scratch("link");
        let target = d.join("real.txt");
        let link = d.join("link.txt");
        fs::write(&target, b"old").unwrap();
        // Creating symlinks needs Developer Mode or admin rights; skip quietly without them.
        if std::os::windows::fs::symlink_file(&target, &link).is_err() {
            let _ = fs::remove_dir_all(&d);
            return;
        }
        save_file(&link, b"new").unwrap();
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&target).unwrap(), b"new");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn missing_folder_gives_a_clear_error() {
        let d = scratch("missing");
        let e = save_file(&d.join("no-such-folder").join("x.txt"), b"x").unwrap_err();
        assert!(e.contains("folder"), "{}", e);
        let _ = fs::remove_dir_all(&d);
    }
}
