//! AI API keys, one record per provider profile, encrypted for the current Windows user (DPAPI, as
//! Translate's key) in `ai-keys\<profile>.bin` under the app's data folder.
//!
//! - A record holds the provider, the exact endpoint the key was entered for, and the key. A record
//!   whose provider or endpoint doesn't match the profile's current one is not used: the key must be
//!   entered again for the new endpoint.
//! - The page can save or clear a key and learn its status; it can never read a key back.
//! - A record that can't be decrypted or read is treated as no key (never as plain text).
//! - DPAPI's boundary is the Windows user: anything running as this user can decrypt it, as with
//!   any per-user secret store. Another user or another PC can't.
//! - v2.3.0 Stage C: every save writes a new random credential tag into the record, and removing a
//!   key replaces the record with a key-less one holding a new tag (in one atomic write each). The
//!   usage ledger binds an entered API balance to the tag, so the balance is used only while that
//!   exact key record is in place. The tag is random (never derived from the key), stays inside the
//!   encrypted record and the ledger, and is never shown or logged.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use windows::Win32::Foundation::{LocalFree, HLOCAL};
use windows::Win32::Security::Cryptography::{CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB};

/// Extra entropy: AI key blobs can't be swapped with other DPAPI blobs of this app.
const ENTROPY: &[u8] = b"notepad.md ai key record v1";
pub const MAX_KEY_LEN: usize = 512;
const MAX_RECORD_BYTES: u64 = 16 * 1024;

#[derive(Serialize, Deserialize)]
struct Record {
    v: u32,
    provider: String,
    endpoint: String,
    /// Empty only in a removal record (with a tag).
    key: String,
    /// The credential tag (Stage C). Missing in records written by it9 and earlier.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    cred: String,
}

impl Record {
    fn removed(&self) -> bool {
        self.key.is_empty()
    }
}

/// A profile's credential state, for binding an API balance (v2.3.0 Stage C).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Epoch {
    /// No key file has ever been written for this profile.
    Absent,
    /// The record's tag: a key saved (for any endpoint) or removed.
    Tagged(String),
    /// A key saved by an earlier build, without a tag: when its file was last written (Unix ms)
    /// and the endpoint it was saved for.
    Legacy { modified_ms: u64, endpoint: String },
    /// A file that can't be read: no balance applies until the key is entered again.
    Unreadable,
}

/// A new random credential tag (128 bits; std's hasher keys are random per process and per use).
fn new_tag() -> String {
    use std::hash::{BuildHasher, Hasher};
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let mut s = String::with_capacity(32);
    for i in 0..2u64 {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u128(nanos);
        h.write_u64(i);
        h.write_u32(std::process::id());
        s.push_str(&format!("{:016x}", h.finish()));
    }
    s
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum KeyStatus {
    /// No key saved for this profile.
    None,
    /// A key is saved for this profile and its current endpoint.
    Saved,
    /// A key is saved, but for a different endpoint: enter it again.
    OtherEndpoint,
    /// A key file is there but can't be read (another Windows user, corruption): enter it again.
    Unreadable,
}

fn crypt(data: &[u8], protect: bool) -> Result<Vec<u8>, ()> {
    unsafe {
        let input = CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 };
        let entropy = CRYPT_INTEGER_BLOB { cbData: ENTROPY.len() as u32, pbData: ENTROPY.as_ptr() as *mut u8 };
        let mut out = CRYPT_INTEGER_BLOB::default();
        let r = if protect {
            CryptProtectData(&input, windows::core::w!("notepad.md AI key"), Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        } else {
            CryptUnprotectData(&input, None, Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        r.map_err(|_| ())?;
        let v = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
        let _ = LocalFree(Some(HLOCAL(out.pbData as _)));
        Ok(v)
    }
}

/// A key may only hold visible ASCII: no spaces, quotes, backslashes, line breaks or other header
/// delimiters, so it can't change the request it is put in.
pub fn key_is_valid(key: &str) -> bool {
    !key.is_empty() && key.len() <= MAX_KEY_LEN && key.bytes().all(|b| b.is_ascii_graphic() && b != b'"' && b != b'\\' && b != b',' && b != b';')
}

fn dir() -> Result<PathBuf, String> {
    crate::instance::data_dir().map(|d| d.join("ai-keys")).ok_or_else(|| "The app's data folder isn't available.".to_string())
}

fn path(profile: &str) -> Result<PathBuf, String> {
    Ok(dir()?.join(format!("{}.bin", profile)))
}

fn read_record(profile: &str) -> Result<Option<Record>, ()> {
    let p = path(profile).map_err(|_| ())?;
    let meta = match std::fs::metadata(&p) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(()),
    };
    if !meta.is_file() || meta.len() > MAX_RECORD_BYTES {
        return Err(());
    }
    let bytes = std::fs::read(&p).map_err(|_| ())?;
    let plain = crypt(&bytes, false)?;
    let r: Record = serde_json::from_slice(&plain).map_err(|_| ())?;
    if r.v != 1 || !(key_is_valid(&r.key) || (r.removed() && !r.cred.is_empty())) {
        return Err(());
    }
    Ok(Some(r))
}

pub fn status(profile: &str, endpoint: &str) -> KeyStatus {
    match read_record(profile) {
        Ok(None) => KeyStatus::None,
        Ok(Some(r)) if r.removed() => KeyStatus::None,
        Ok(Some(r)) if r.provider == profile && r.endpoint == endpoint => KeyStatus::Saved,
        Ok(Some(_)) => KeyStatus::OtherEndpoint,
        Err(()) => KeyStatus::Unreadable,
    }
}

/// The key for `profile` at `endpoint`, only if it was saved for exactly that endpoint.
pub fn load(profile: &str, endpoint: &str) -> Option<String> {
    match read_record(profile) {
        Ok(Some(r)) if !r.removed() && r.provider == profile && r.endpoint == endpoint => Some(r.key),
        _ => None,
    }
}

/// The profile's credential state (see `Epoch`). Reads the record; never returns the key.
pub fn epoch(profile: &str) -> Epoch {
    epoch_of(profile, read_record(profile))
}

/// The key for the profile and endpoint, and the credential state, from one read of the record:
/// a request's balance is bound to the same record its key came from.
pub fn load_with_epoch(profile: &str, endpoint: &str) -> (Option<String>, Epoch) {
    let r = read_record(profile);
    let key = match &r {
        Ok(Some(r)) if !r.removed() && r.provider == profile && r.endpoint == endpoint => Some(r.key.clone()),
        _ => None,
    };
    (key, epoch_of(profile, r))
}

fn epoch_of(profile: &str, r: Result<Option<Record>, ()>) -> Epoch {
    match r {
        Ok(None) => Epoch::Absent,
        Ok(Some(r)) if r.provider != profile => Epoch::Unreadable,
        Ok(Some(r)) if !r.cred.is_empty() => Epoch::Tagged(r.cred),
        Ok(Some(r)) => {
            let modified_ms = path(profile)
                .ok()
                .and_then(|p| std::fs::metadata(p).ok())
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as u64);
            match modified_ms {
                Some(modified_ms) => Epoch::Legacy { modified_ms, endpoint: r.endpoint },
                None => Epoch::Unreadable,
            }
        }
        Err(()) => Epoch::Unreadable,
    }
}

/// Gives a key record saved by an earlier build (no tag) a tag, keeping its key and endpoint: one
/// atomic rewrite. Returns the tag. Anything else (no record, already tagged, unreadable) fails.
pub fn adopt(profile: &str) -> Result<String, ()> {
    match read_record(profile) {
        Ok(Some(mut r)) if r.provider == profile && r.cred.is_empty() && !r.removed() => {
            r.cred = new_tag();
            write_record(profile, &r).map_err(|_| ())?;
            Ok(r.cred)
        }
        _ => Err(()),
    }
}

fn write_record(profile: &str, rec: &Record) -> Result<(), String> {
    let plain = serde_json::to_vec(rec).map_err(|_| "The key couldn't be saved.".to_string())?;
    let blob = crypt(&plain, true).map_err(|_| "The key couldn't be encrypted.".to_string())?;
    let d = dir()?;
    std::fs::create_dir_all(&d).map_err(|_| "The key couldn't be saved.".to_string())?;
    crate::fileio::save_file(&path(profile)?, &blob).map_err(|_| "The key couldn't be saved.".to_string())
}

/// Saves the key for the profile and endpoint with a new credential tag (one atomic write).
pub fn save(profile: &str, endpoint: &str, key: &str) -> Result<(), String> {
    if !key_is_valid(key) {
        return Err("That doesn't look like an API key (visible characters only, no spaces or quotes, up to 512).".into());
    }
    write_record(profile, &Record { v: 1, provider: profile.to_string(), endpoint: endpoint.to_string(), key: key.to_string(), cred: new_tag() })
}

/// Removes the profile's key: the record is replaced by a key-less one with a new tag (one atomic
/// write), so the removal and the end of the old tag happen together. If that can't be written
/// the file is deleted instead; only if both fail is the key still there (an error).
pub fn clear(profile: &str) -> Result<(), String> {
    let rec = Record { v: 1, provider: profile.to_string(), endpoint: String::new(), key: String::new(), cred: new_tag() };
    if write_record(profile, &rec).is_ok() {
        return Ok(());
    }
    match std::fs::remove_file(path(profile)?) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err("The saved key couldn't be removed.".into()),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A key record as it9 and earlier wrote it (no credential tag). Tests only.
    pub fn save_untagged(profile: &str, endpoint: &str, key: &str) {
        write_record(profile, &Record { v: 1, provider: profile.into(), endpoint: endpoint.into(), key: key.into(), cred: String::new() }).unwrap();
    }

    #[test]
    fn every_save_and_removal_writes_a_new_tag_and_removal_keeps_no_key() {
        with_data_dir(|d| {
            let ep = "https://api.openai.com/v1";
            assert_eq!(epoch("openai"), Epoch::Absent);
            save("openai", ep, SENTINEL).unwrap();
            let Epoch::Tagged(a) = epoch("openai") else { panic!() };
            save("openai", ep, SENTINEL).unwrap();
            let Epoch::Tagged(b) = epoch("openai") else { panic!() };
            assert!(a != b && a.len() == 32 && !a.contains(SENTINEL), "same key saved again: a new tag");
            clear("openai").unwrap();
            let Epoch::Tagged(c) = epoch("openai") else { panic!("a removal record") };
            assert!(c != b);
            assert_eq!((status("openai", ep), load("openai", ep)), (KeyStatus::None, None));
            assert_eq!(load_with_epoch("openai", ep), (None, Epoch::Tagged(c.clone())));
            // The removal record holds no key, and the tag is not in the clear on disk.
            let raw = std::fs::read(d.join("ai-keys").join("openai.bin")).unwrap();
            let plain = crypt(&raw, false).unwrap();
            let r: Record = serde_json::from_slice(&plain).unwrap();
            assert_eq!((r.key.as_str(), r.endpoint.as_str()), ("", ""));
            assert!(!String::from_utf8_lossy(&raw).contains(&c));
            // The removal record can't be written: the file is deleted instead (still no old tag).
            save("openai", ep, SENTINEL).unwrap();
            let f = d.join("ai-keys").join("openai.bin");
            let mut perm = std::fs::metadata(&f).unwrap().permissions();
            perm.set_readonly(true);
            std::fs::set_permissions(&f, perm.clone()).unwrap();
            let r = clear("openai");
            perm.set_readonly(false);
            let _ = std::fs::set_permissions(&f, perm);
            if r.is_ok() {
                assert!(matches!(epoch("openai"), Epoch::Absent | Epoch::Tagged(_)));
                assert_eq!(load("openai", ep), None);
            }
        });
    }

    #[test]
    fn an_untagged_record_is_adopted_once_with_its_key_and_endpoint() {
        with_data_dir(|_| {
            let ep = "https://api.openai.com/v1";
            assert!(adopt("openai").is_err(), "nothing to adopt");
            save_untagged("openai", ep, SENTINEL);
            let Epoch::Legacy { endpoint, modified_ms } = epoch("openai") else { panic!() };
            assert!(endpoint == ep && modified_ms > 0);
            assert_eq!(load("openai", ep).as_deref(), Some(SENTINEL), "it9 records still load");
            let t = adopt("openai").unwrap();
            assert_eq!(epoch("openai"), Epoch::Tagged(t));
            assert_eq!(load("openai", ep).as_deref(), Some(SENTINEL));
            assert!(adopt("openai").is_err(), "already tagged");
        });
    }

    /// Tests that touch the data folder run one at a time, each in its own folder.
    pub fn with_data_dir<T>(f: impl FnOnce(&std::path::Path) -> T) -> T {
        static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let _g = LOCK.lock().unwrap_or_else(|p| p.into_inner());
        let n = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let d = std::env::temp_dir().join(format!("nmd-ai-test-{}-{}", std::process::id(), n));
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var("NOTEPADMD_DATA_DIR", &d);
        let r = f(&d);
        std::env::remove_var("NOTEPADMD_DATA_DIR");
        let _ = std::fs::remove_dir_all(&d);
        r
    }

    const SENTINEL: &str = "sk-SENTINEL-do-not-leak-0123456789abcdef";

    #[test]
    fn keys_are_checked() {
        assert!(key_is_valid(SENTINEL));
        assert!(key_is_valid("AIzaSyA-abc_123.x"));
        for bad in ["", "has space", "quote\"x", "new\nline", "cr\rx", "tab\tx", "back\\slash", "semi;colon", "comma,x", "é-non-ascii"] {
            assert!(!key_is_valid(bad), "{bad:?}");
        }
        assert!(!key_is_valid(&"a".repeat(MAX_KEY_LEN + 1)));
    }

    #[test]
    fn a_key_is_bound_to_its_profile_and_endpoint() {
        with_data_dir(|d| {
            assert_eq!(status("openai", "https://api.openai.com/v1"), KeyStatus::None);
            save("openai", "https://api.openai.com/v1", SENTINEL).unwrap();
            assert_eq!(status("openai", "https://api.openai.com/v1"), KeyStatus::Saved);
            assert_eq!(load("openai", "https://api.openai.com/v1").as_deref(), Some(SENTINEL));
            // Other profiles see nothing.
            assert_eq!(status("anthropic", "https://api.anthropic.com/v1"), KeyStatus::None);
            assert_eq!(load("anthropic", "https://api.openai.com/v1"), None);
            // The record is encrypted: the key is nowhere in the file.
            let bytes = std::fs::read(d.join("ai-keys").join("openai.bin")).unwrap();
            assert!(!String::from_utf8_lossy(&bytes).contains("SENTINEL"));
        });
    }

    #[test]
    fn a_changed_endpoint_needs_the_key_again() {
        with_data_dir(|_| {
            save("compatible", "http://localhost:1234/v1", SENTINEL).unwrap();
            assert_eq!(status("compatible", "https://other.example/v1"), KeyStatus::OtherEndpoint);
            assert_eq!(load("compatible", "https://other.example/v1"), None);
            assert_eq!(load("compatible", "http://localhost:1234/v1").as_deref(), Some(SENTINEL));
        });
    }

    #[test]
    fn a_record_copied_to_another_profile_is_not_used() {
        with_data_dir(|d| {
            save("openai", "https://api.openai.com/v1", SENTINEL).unwrap();
            let k = d.join("ai-keys");
            std::fs::copy(k.join("openai.bin"), k.join("anthropic.bin")).unwrap();
            assert_eq!(status("anthropic", "https://api.openai.com/v1"), KeyStatus::OtherEndpoint);
            assert_eq!(load("anthropic", "https://api.openai.com/v1"), None);
        });
    }

    #[test]
    fn replace_and_clear() {
        with_data_dir(|_| {
            save("gemini", "e", "first-key").unwrap();
            save("gemini", "e", "second-key").unwrap();
            assert_eq!(load("gemini", "e").as_deref(), Some("second-key"));
            clear("gemini").unwrap();
            assert_eq!(status("gemini", "e"), KeyStatus::None);
            clear("gemini").unwrap(); // already gone is fine
            assert!(save("gemini", "e", "bad key").is_err());
            assert_eq!(status("gemini", "e"), KeyStatus::None);
        });
    }

    #[test]
    fn a_corrupt_record_is_unreadable_never_plain_text() {
        with_data_dir(|d| {
            let k = d.join("ai-keys");
            std::fs::create_dir_all(&k).unwrap();
            std::fs::write(k.join("openai.bin"), format!(r#"{{"v":1,"provider":"openai","endpoint":"x","key":"{}"}}"#, SENTINEL)).unwrap();
            assert_eq!(status("openai", "x"), KeyStatus::Unreadable);
            assert_eq!(load("openai", "x"), None);
            std::fs::write(k.join("openai.bin"), vec![0u8; 20]).unwrap();
            assert_eq!(status("openai", "x"), KeyStatus::Unreadable);
            std::fs::write(k.join("openai.bin"), vec![1u8; 20_000]).unwrap();
            assert_eq!(status("openai", "x"), KeyStatus::Unreadable);
            // Saving again recovers.
            save("openai", "x", SENTINEL).unwrap();
            assert_eq!(status("openai", "x"), KeyStatus::Saved);
        });
    }
}
