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
    key: String,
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
    if r.v != 1 || !key_is_valid(&r.key) {
        return Err(());
    }
    Ok(Some(r))
}

pub fn status(profile: &str, endpoint: &str) -> KeyStatus {
    match read_record(profile) {
        Ok(None) => KeyStatus::None,
        Ok(Some(r)) if r.provider == profile && r.endpoint == endpoint => KeyStatus::Saved,
        Ok(Some(_)) => KeyStatus::OtherEndpoint,
        Err(()) => KeyStatus::Unreadable,
    }
}

/// The key for `profile` at `endpoint`, only if it was saved for exactly that endpoint.
pub fn load(profile: &str, endpoint: &str) -> Option<String> {
    match read_record(profile) {
        Ok(Some(r)) if r.provider == profile && r.endpoint == endpoint => Some(r.key),
        _ => None,
    }
}

pub fn save(profile: &str, endpoint: &str, key: &str) -> Result<(), String> {
    if !key_is_valid(key) {
        return Err("That doesn't look like an API key (visible characters only, no spaces or quotes, up to 512).".into());
    }
    let rec = Record { v: 1, provider: profile.to_string(), endpoint: endpoint.to_string(), key: key.to_string() };
    let plain = serde_json::to_vec(&rec).map_err(|_| "The key couldn't be saved.".to_string())?;
    let blob = crypt(&plain, true).map_err(|_| "The key couldn't be encrypted.".to_string())?;
    let d = dir()?;
    std::fs::create_dir_all(&d).map_err(|_| "The key couldn't be saved.".to_string())?;
    crate::fileio::save_file(&path(profile)?, &blob).map_err(|_| "The key couldn't be saved.".to_string())
}

/// Removes the profile's key record. Missing is fine.
pub fn clear(profile: &str) -> Result<(), String> {
    match std::fs::remove_file(path(profile)?) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err("The saved key couldn't be removed.".into()),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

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
