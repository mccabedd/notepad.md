//! The font families installed on this PC (DirectWrite), for the Font lists in Settings.

use windows::core::w;
use windows::Win32::Graphics::DirectWrite::*;
use windows_core::BOOL;

fn family_names() -> windows::core::Result<Vec<String>> {
    unsafe {
        let factory: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
        let mut coll: Option<IDWriteFontCollection> = None;
        factory.GetSystemFontCollection(&mut coll, false)?;
        let Some(coll) = coll else { return Ok(Vec::new()) };
        let mut out = Vec::new();
        for i in 0..coll.GetFontFamilyCount() {
            let Ok(fam) = coll.GetFontFamily(i) else { continue };
            let Ok(names) = fam.GetFamilyNames() else { continue };
            // The English name where the font has one (what CSS font-family matches), else its first name.
            let mut idx = 0u32;
            let mut exists = BOOL::default();
            if names.FindLocaleName(w!("en-us"), &mut idx, &mut exists).is_err() || !exists.as_bool() {
                idx = 0;
            }
            let Ok(len) = names.GetStringLength(idx) else { continue };
            let mut buf = vec![0u16; len as usize + 1];
            if names.GetString(idx, &mut buf).is_err() {
                continue;
            }
            out.push(String::from_utf16_lossy(&buf[..len as usize]));
        }
        Ok(out)
    }
}

/// Sorted, without duplicates and without vertical-writing ("@...") families. Empty if DirectWrite fails.
pub fn installed_fonts() -> Vec<String> {
    let mut v: Vec<String> = family_names().unwrap_or_default().into_iter().filter(|n| !n.is_empty() && !n.starts_with('@')).collect();
    v.sort_by_key(|n| n.to_lowercase());
    v.dedup_by(|a, b| a.eq_ignore_ascii_case(b));
    v
}

#[tauri::command]
pub async fn cmd_list_fonts() -> Vec<String> {
    tauri::async_runtime::spawn_blocking(installed_fonts).await.unwrap_or_default()
}

#[cfg(test)]
mod tests {
    #[test]
    fn lists_installed_fonts() {
        let v = super::installed_fonts();
        assert!(v.iter().any(|n| n == "Arial"), "Arial is on every Windows PC: {:?}", v.len());
        assert!(v.iter().all(|n| !n.starts_with('@')));
        assert!(v.windows(2).all(|w| w[0].to_lowercase() <= w[1].to_lowercase()));
    }
}
