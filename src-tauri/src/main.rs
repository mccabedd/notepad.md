#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod ai;
mod fileio;
mod fonts;
mod ghsync;
mod help;
mod instance;
mod job;
mod linkmenu;
mod printpdf;
mod savedialog;
mod system;
mod translate;
mod updater;
mod vault;

use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu};
use std::collections::HashMap;
use tauri::{Emitter, Manager, State, WindowEvent};

/// Files larger than this are refused. Big files (logs) open in a lighter "large file" mode in the page.
const MAX_FILE_BYTES: u64 = 100 * 1024 * 1024;

/// View-menu items that show a tick; the page tells us when their state changes.
struct MenuChecks(Mutex<HashMap<String, CheckMenuItem<tauri::Wry>>>);

/// File > Recent Files (rebuilt by the page whenever the list changes).
struct RecentMenu(Mutex<Option<Submenu<tauri::Wry>>>);

#[derive(serde::Serialize, serde::Deserialize, Clone, Copy, PartialEq, Debug)]
struct FileStat {
    mtime: u64,
    size: u64,
}

/// Last-modified time (ms since 1970) and size, used to notice changes made by other programs.
fn stat_of(path: &str) -> Option<FileStat> {
    let m = fs::metadata(path).ok()?;
    if !m.is_file() {
        return None;
    }
    let mtime = m
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    Some(FileStat { mtime, size: m.len() })
}

struct AppState {
    initial_files: Mutex<Vec<PathBuf>>,
    /// Set once the window has started closing, so a second close request goes straight through.
    closing: AtomicBool,
    /// The page confirmed it is handling the close (it may be showing a save prompt), so the
    /// safety-net timer must not destroy the window.
    close_acked: AtomicBool,
    /// The menu bar was shown by pressing Alt while it is switched off: the next menu command hides it again.
    menu_peek: AtomicBool,
}

#[derive(serde::Serialize)]
struct FileData {
    path: String,
    content: String,
    /// One of: utf8, utf8bom, utf16le, utf16be, utf16le-nobom, utf16be-nobom, latin1. Used to
    /// write the file back the same way (see fileio::decode).
    encoding: String,
    mtime: u64,
    size: u64,
}

fn read_file_data(path: &str) -> Result<FileData, String> {
    let meta = fs::metadata(path).map_err(|e| e.to_string())?;
    if meta.is_dir() {
        return Err("That is a folder, not a file".into());
    }
    if meta.len() > MAX_FILE_BYTES {
        return Err("File is too large to open (over 100 MB)".into());
    }
    // Read at most one byte past the limit, so a file that grows after the size check can't make
    // the read unbounded.
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    {
        use std::io::Read;
        fs::File::open(path).and_then(|f| f.take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes)).map_err(|e| e.to_string())?;
    }
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err("File is too large to open (over 100 MB)".into());
    }
    let (content, encoding) = fileio::decode(&bytes)?;
    let st = stat_of(path).unwrap_or(FileStat { mtime: 0, size: bytes.len() as u64 });
    Ok(FileData {
        path: path.to_string(),
        content,
        encoding: encoding.to_string(),
        mtime: st.mtime,
        size: st.size,
    })
}

#[tauri::command]
async fn cmd_read_file(path: String) -> Result<FileData, String> {
    read_file_data(&path)
}

/// Opens a note a wiki link resolved to. Unlike cmd_read_file (File > Open, any path the user
/// picked), this only reads a text file inside the Vault reached without links, checked again now
/// and read through the checked handle (vault::wikilink::read_note).
#[tauri::command]
async fn cmd_vault_open_note(root: String, path: String) -> Result<FileData, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let v = vault::Vault::open(std::path::Path::new(&root))?;
        let bytes = vault::wikilink::read_note(&v, std::path::Path::new(&path), MAX_FILE_BYTES)?;
        let (content, encoding) = fileio::decode(&bytes)?;
        let st = stat_of(&path).unwrap_or(FileStat { mtime: 0, size: bytes.len() as u64 });
        Ok(FileData { path, content, encoding: encoding.to_string(), mtime: st.mtime, size: st.size })
    })
    .await
    .map_err(|e| e.to_string())?
}

/// Opens a file from the Vault tree or Vault search. Unlike cmd_read_file, the file must be inside
/// the Vault (and inside `scope`, the folder a search was limited to, when given), reached without
/// links, and is checked and read through one handle (vault::read_file). Any type File > Open
/// accepts is accepted.
#[tauri::command]
async fn cmd_vault_open_file(root: String, path: String, scope: Option<String>) -> Result<FileData, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let v = vault::Vault::open(std::path::Path::new(&root)).map_err(|e| e.trim_start_matches("LINKROOT:").to_string())?;
        let o = vault::read_file(&v, scope.as_deref().map(std::path::Path::new), std::path::Path::new(&path), MAX_FILE_BYTES)?;
        let (content, encoding) = fileio::decode(&o.bytes)?;
        Ok(FileData { path, content, encoding: encoding.to_string(), mtime: o.mtime, size: o.size })
    })
    .await
    .map_err(|e| e.to_string())?
}

/// Returned when the file changed on disk between the page's check and the write.
const CHANGED_ON_DISK: &str = "CHANGED_ON_DISK";

#[derive(serde::Serialize)]
struct SavedFile {
    mtime: Option<u64>,
    size: Option<u64>,
    /// Encoding actually written (ANSI text that no longer fits in ANSI is saved as UTF-8).
    encoding: &'static str,
}

/// Saves a document crash-safely. `expect` is the file's state when the page last checked it:
/// if another program changed it since, nothing is written and the page asks the user again.
#[tauri::command]
async fn cmd_write_file(path: String, content: String, encoding: Option<String>, expect: Option<FileStat>) -> Result<SavedFile, String> {
    if let Some(e) = expect {
        if stat_of(&path) != Some(e) {
            return Err(CHANGED_ON_DISK.into());
        }
    }
    let (bytes, used) = fileio::encode(&content, encoding.as_deref().unwrap_or("utf8"))?;
    let memory = ai::memory::before_save(&path);
    fileio::save_file(std::path::Path::new(&path), &bytes)?;
    ai::memory::after_save(&path, memory);
    let st = stat_of(&path);
    Ok(SavedFile { mtime: st.map(|s| s.mtime), size: st.map(|s| s.size), encoding: used })
}

/// Last-modified time and size of each file (None when it no longer exists).
#[tauri::command]
async fn cmd_file_stat(paths: Vec<String>) -> Vec<Option<FileStat>> {
    paths.iter().map(|p| stat_of(p)).collect()
}

/// Rebuilds File > Recent Files (ids recent_0, recent_1, ...).
#[tauri::command]
async fn cmd_set_recent(app: tauri::AppHandle, state: State<'_, RecentMenu>, paths: Vec<String>) -> Result<(), String> {
    let menu = state.0.lock().map_err(|e| e.to_string())?.clone();
    let Some(menu) = menu else { return Ok(()) };
    let e = |e: tauri::Error| e.to_string();
    for item in menu.items().map_err(e)? {
        menu.remove(&item).map_err(e)?;
    }
    if paths.is_empty() {
        menu.append(&MenuItem::with_id(&app, "recent_none", "(No recent files)", false, None::<&str>).map_err(e)?).map_err(e)?;
    }
    for (i, p) in paths.iter().take(10).enumerate() {
        // "&1 C:\path\file.md": the number is the keyboard shortcut; a real "&" must be doubled.
        let label = format!("&{} {}", (i + 1) % 10, p.replace('&', "&&"));
        menu.append(&MenuItem::with_id(&app, format!("recent_{i}"), label, true, None::<&str>).map_err(e)?).map_err(e)?;
    }
    menu.append(&PredefinedMenuItem::separator(&app).map_err(e)?).map_err(e)?;
    menu.append(&MenuItem::with_id(&app, "recent_clear", "Clear Recent Files", !paths.is_empty(), None::<&str>).map_err(e)?).map_err(e)?;
    Ok(())
}

#[tauri::command]
fn cmd_get_initial_files(state: State<AppState>) -> Vec<String> {
    let mut guard = state.initial_files.lock().unwrap();
    guard.drain(..).filter_map(|p| p.to_str().map(String::from)).collect()
}

#[tauri::command]
fn cmd_force_close(window: tauri::Window) {
    let _ = window.destroy();
}

#[tauri::command]
fn cmd_close_ack(state: State<AppState>) {
    state.close_acked.store(true, Ordering::SeqCst);
}

/// The user cancelled closing (e.g. in a save prompt): the next close request starts afresh.
#[tauri::command]
fn cmd_close_cancelled(state: State<AppState>) {
    state.close_acked.store(false, Ordering::SeqCst);
    state.closing.store(false, Ordering::SeqCst);
}

#[tauri::command]
fn cmd_set_menu_visible(window: tauri::Window, state: State<AppState>, visible: bool, peek: Option<bool>) -> Result<(), String> {
    state.menu_peek.store(visible && peek.unwrap_or(false), Ordering::SeqCst);
    let r = if visible { window.show_menu() } else { window.hide_menu() };
    r.map_err(|e| e.to_string())
}

/// Alt on its own while the menu bar is switched off: shows it if it is hidden and hides it if
/// it is shown. Goes by the menu bar itself, not by what the page thinks, so the two can't drift
/// apart (Windows sometimes keeps an Alt press for its own menu handling). Returns whether it is shown.
#[tauri::command]
fn cmd_toggle_menu_peek(window: tauri::Window, state: State<AppState>) -> Result<bool, String> {
    let shown = window.is_menu_visible().map_err(|e| e.to_string())?;
    if shown {
        state.menu_peek.store(false, Ordering::SeqCst);
        window.hide_menu().map_err(|e| e.to_string())?;
    } else {
        state.menu_peek.store(true, Ordering::SeqCst);
        window.show_menu().map_err(|e| e.to_string())?;
    }
    Ok(!shown)
}

/// Sets the ticks in the View menu (async so it doesn't run on, and wait for, the main thread).
#[tauri::command]
async fn cmd_set_menu_checks(state: State<'_, MenuChecks>, checks: HashMap<String, bool>) -> Result<(), String> {
    let items: Vec<(CheckMenuItem<tauri::Wry>, bool)> = {
        let map = state.0.lock().map_err(|e| e.to_string())?;
        checks.iter().filter_map(|(id, on)| map.get(id).map(|i| (i.clone(), *on))).collect()
    };
    for (item, on) in items {
        item.set_checked(on).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Renames a file in place (double-clicking a tab's name). Refuses to overwrite another file.
#[tauri::command]
fn cmd_rename_file(from: String, to: String) -> Result<(), String> {
    let src = PathBuf::from(&from);
    let dst = PathBuf::from(&to);
    if !src.is_file() {
        return Err("The file no longer exists.".into());
    }
    if src.parent() != dst.parent() {
        return Err("Only the name can change, not the folder.".into());
    }
    // A change of case only ("notes.md" -> "Notes.md") is the same file on Windows.
    if dst.exists() && !from.eq_ignore_ascii_case(&to) {
        return Err(format!("A file named \"{}\" already exists there.", dst.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()));
    }
    fs::rename(&src, &dst).map_err(|e| e.to_string())
}

#[tauri::command]
fn cmd_delete_file(path: String) -> Result<(), String> {
    fs::remove_file(&path).map_err(|e| e.to_string())
}

#[tauri::command]
fn cmd_open_url(url: String) -> Result<(), String> {
    if !(url.starts_with("http://") || url.starts_with("https://")) {
        return Err("Only http/https URLs can be opened".into());
    }
    open::that(url).map_err(|e| e.to_string())
}

fn session_path(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    // NOTEPADMD_DATA_DIR lets automated tests use a throwaway folder instead of the real session.
    let dir = match std::env::var_os("NOTEPADMD_DATA_DIR") {
        Some(d) => PathBuf::from(d),
        None => app.path().app_data_dir().map_err(|e| e.to_string())?,
    };
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    Ok(dir.join("session.json"))
}

#[tauri::command]
fn cmd_session_load(app: tauri::AppHandle) -> Option<String> {
    let path = session_path(&app).ok()?;
    fs::read_to_string(path).ok()
}

#[tauri::command]
async fn cmd_session_save(app: tauri::AppHandle, json: String) -> Result<(), String> {
    let path = session_path(&app)?;
    fileio::save_file(&path, json.as_bytes())
}

/// Pop-out windows opened by the page (Advanced Find): label prefix.
const POPOUT_PREFIX: &str = "popout-";
static POPOUT_COUNT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// The main window, built here (not from the config alone) so the page may open a pop-out
/// window: only an empty window that the page itself fills (Advanced Find). Every other
/// window.open is refused, as before.
fn build_main_window(app: &tauri::App) -> tauri::Result<()> {
    let config = app.config().app.windows.iter().find(|w| w.label == "main").cloned().expect("main window config");
    let handle = app.handle().clone();
    tauri::WebviewWindowBuilder::from_config(app.handle(), &config)?
        .on_new_window(move |url, features| {
            if url.as_str() != "about:blank" {
                return tauri::webview::NewWindowResponse::Deny;
            }
            let n = POPOUT_COUNT.fetch_add(1, Ordering::SeqCst);
            let blank = match "about:blank".parse() {
                Ok(u) => u,
                Err(_) => return tauri::webview::NewWindowResponse::Deny,
            };
            let built = tauri::WebviewWindowBuilder::new(&handle, format!("{POPOUT_PREFIX}{n}"), tauri::WebviewUrl::External(blank))
                .window_features(features)
                .title("Advanced Find - notepad.md")
                .on_document_title_changed(|w, title| {
                    let _ = w.set_title(&title);
                })
                .build();
            match built {
                Ok(window) => {
                    // No menu bar in the pop-out. It would get the app's own menu, and Windows destroys a
                    // window's menu with the window: closing the pop-out then took the main window's menu
                    // bar with it (Alt no longer showed it).
                    let _ = window.remove_menu();
                    tauri::webview::NewWindowResponse::Create { window }
                }
                Err(_) => tauri::webview::NewWindowResponse::Deny,
            }
        })
        .build()?;
    Ok(())
}

/// Every app command checks which window called it, at the command boundary: only the main window
/// and its Advanced Find pop-outs, never the Help window. (Tauri's own and plugin commands are held
/// to "main" by capabilities/default.json.)
fn only_app_windows<F>(handler: F) -> impl Fn(tauri::ipc::Invoke<tauri::Wry>) -> bool + Send + Sync + 'static
where
    F: Fn(tauri::ipc::Invoke<tauri::Wry>) -> bool + Send + Sync + 'static,
{
    move |invoke| {
        if !help::invoke_allowed(invoke.message.webview_ref().label()) {
            invoke.resolver.reject("This window can't use the app's commands.");
            return true;
        }
        handler(invoke)
    }
}

fn close_popouts(app: &tauri::AppHandle) {
    for (label, w) in app.webview_windows() {
        if label.starts_with(POPOUT_PREFIX) {
            let _ = w.destroy();
        }
    }
}

/// The page put Advanced Find back: make sure its pop-out window is gone.
#[tauri::command]
fn cmd_close_popouts(app: tauri::AppHandle) {
    close_popouts(&app);
}

/// Where the two windows were before Side by side (size, position, maximised), to put them back.
static BEFORE_TILE: Mutex<Option<(WindowSpot, Option<WindowSpot>)>> = Mutex::new(None);

#[derive(Clone, Copy)]
struct WindowSpot(windows::Win32::UI::WindowsAndMessaging::WINDOWPLACEMENT);
// Only plain numbers (no handles) inside.
unsafe impl Send for WindowSpot {}

fn window_spot(hwnd: isize) -> Option<WindowSpot> {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::WindowsAndMessaging::{GetWindowPlacement, WINDOWPLACEMENT};
    let mut p = WINDOWPLACEMENT { length: std::mem::size_of::<WINDOWPLACEMENT>() as u32, ..Default::default() };
    unsafe { GetWindowPlacement(HWND(hwnd as *mut core::ffi::c_void), &mut p).ok().map(|_| WindowSpot(p)) }
}

fn set_window_spot(hwnd: isize, spot: &WindowSpot) {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::WindowsAndMessaging::{SetWindowPlacement, SW_SHOWMINIMIZED, SW_SHOWNORMAL};
    let mut p = spot.0;
    if p.showCmd == SW_SHOWMINIMIZED.0 as u32 {
        p.showCmd = SW_SHOWNORMAL.0 as u32;
    }
    unsafe {
        let _ = SetWindowPlacement(HWND(hwnd as *mut core::ffi::c_void), &p);
    }
}

fn popout_window(app: &tauri::AppHandle) -> Option<tauri::WebviewWindow> {
    app.webview_windows().into_iter().find(|(label, _)| label.starts_with(POPOUT_PREFIX)).map(|(_, w)| w)
}

/// Side by side ended: the windows go back to where they were before it.
#[tauri::command]
fn cmd_untile_side_by_side(app: tauri::AppHandle) {
    let Some((main_spot, pop_spot)) = BEFORE_TILE.lock().ok().and_then(|mut b| b.take()) else { return };
    if let Some(Ok(h)) = app.get_webview_window("main").map(|w| w.hwnd()) {
        set_window_spot(h.0 as isize, &main_spot);
    }
    if let (Some(spot), Some(Ok(h))) = (pop_spot, popout_window(&app).map(|w| w.hwnd())) {
        set_window_spot(h.0 as isize, &spot);
    }
}

/// Side by side: the main window fills the left half of its screen (above the taskbar) and the
/// Advanced Find pop-out the right half. `pop_was_out`: the pop-out was open before (its place is
/// then kept to go back to as well).
#[tauri::command]
fn cmd_tile_side_by_side(app: tauri::AppHandle, pop_was_out: bool) -> Result<(), String> {
    let main = app.get_webview_window("main").ok_or("no main window")?;
    let pop = popout_window(&app).ok_or("Advanced Find is not in its own window")?;
    if let (Ok(mh), Ok(ph)) = (main.hwnd(), pop.hwnd()) {
        if let Some(m) = window_spot(mh.0 as isize) {
            let p = if pop_was_out { window_spot(ph.0 as isize) } else { None };
            if let Ok(mut b) = BEFORE_TILE.lock() {
                *b = Some((m, p));
            }
        }
    }
    let monitor = match main.current_monitor().map_err(|e| e.to_string())? {
        Some(m) => m,
        None => main.primary_monitor().map_err(|e| e.to_string())?.ok_or("no screen")?,
    };
    let area = *monitor.work_area();
    let (x, y) = (area.position.x, area.position.y);
    let (w, h) = (area.size.width as i32, area.size.height as i32);
    let half = w / 2;
    for (win, left, width) in [(&main, x, half), (&pop, x + half, w - half)] {
        if win.is_minimized().unwrap_or(false) {
            let _ = win.unminimize();
        }
        if win.is_maximized().unwrap_or(false) {
            let _ = win.unmaximize();
        }
        let hwnd = win.hwnd().map_err(|e| e.to_string())?.0 as isize;
        // Twice: a window coming from a screen with another scale is resized by Windows on the way.
        place_window(hwnd, left, y, width, h);
        place_window(hwnd, left, y, width, h);
    }
    let _ = pop.set_focus();
    Ok(())
}

/// Moves a window so that its visible frame is exactly this rectangle (physical pixels). Windows 10
/// and 11 windows have invisible resize borders outside the frame; they are added back here so the
/// two halves meet without a gap.
fn place_window(hwnd: isize, x: i32, y: i32, w: i32, h: i32) {
    use windows::Win32::Foundation::{HWND, RECT};
    use windows::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
    use windows::Win32::UI::WindowsAndMessaging::{GetWindowRect, SetWindowPos, SWP_NOACTIVATE, SWP_NOZORDER};
    let hwnd = HWND(hwnd as *mut core::ffi::c_void);
    unsafe {
        let mut outer = RECT::default();
        let mut frame = RECT::default();
        let (mut l, mut t, mut r, mut b) = (0, 0, 0, 0);
        if GetWindowRect(hwnd, &mut outer).is_ok()
            && DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &mut frame as *mut RECT as *mut core::ffi::c_void, std::mem::size_of::<RECT>() as u32).is_ok()
        {
            l = frame.left - outer.left;
            t = frame.top - outer.top;
            r = outer.right - frame.right;
            b = outer.bottom - frame.bottom;
        }
        let _ = SetWindowPos(hwnd, None, x - l, y - t, w + l + r, h + t + b, SWP_NOZORDER | SWP_NOACTIVATE);
    }
}

fn main() {
    system::cleanup_after_update();
    let initial_files: Vec<PathBuf> = std::env::args()
        .skip(1)
        .filter(|a| !a.starts_with('-'))
        .map(PathBuf::from)
        .filter(|p| p.is_file())
        .map(|p| if p.is_absolute() { p } else { std::env::current_dir().map(|d| d.join(&p)).unwrap_or(p) })
        .collect();
    let after_update = std::env::args().any(|a| a == "--after-update");
    if !instance::acquire(&initial_files, after_update) {
        return; // handed to the running window
    }

    // NOTEPADMD_EDITOR=textarea (or codemirror) chooses the editor for
    // this run (the tests run both). Set before any page script runs; see ui/editor-facade.js.
    let editor_mode = match std::env::var("NOTEPADMD_EDITOR").as_deref() {
        Ok("textarea") => "textarea",
        Ok("codemirror") => "codemirror",
        _ => "",
    };
    tauri::Builder::default()
        .plugin(
            tauri::plugin::Builder::<tauri::Wry>::new("np-editor-mode")
                .js_init_script(format!("window.__NP_EDITOR_MODE = '{}';", editor_mode))
                .build(),
        )
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_clipboard_manager::init())
        .register_uri_scheme_protocol("localimg", |_ctx, req| instance::serve_local_image(&req))
        .manage(linkmenu::HoverLink(Mutex::new(None)))
        .manage(linkmenu::TranslateMenu(Mutex::new(None)))
        .manage(AppState {
            initial_files: Mutex::new(initial_files),
            closing: AtomicBool::new(false),
            close_acked: AtomicBool::new(false),
            menu_peek: AtomicBool::new(false),
        })
        .invoke_handler(only_app_windows(tauri::generate_handler![
            cmd_read_file,
            cmd_write_file,
            cmd_get_initial_files,
            cmd_force_close,
            cmd_delete_file,
            cmd_open_url,
            cmd_session_load,
            cmd_session_save,
            cmd_close_ack,
            cmd_close_cancelled,
            cmd_set_menu_visible,
            cmd_toggle_menu_peek,
            cmd_set_menu_checks,
            cmd_rename_file,
            cmd_file_stat,
            cmd_set_recent,
            cmd_close_popouts,
            cmd_tile_side_by_side,
            cmd_untile_side_by_side,
            printpdf::cmd_print_to_pdf,
            linkmenu::cmd_set_hover_link,
            linkmenu::cmd_set_translate_menu,
            translate::cmd_translate,
            translate::cmd_translate_key_status,
            translate::cmd_translate_key_set,
            fonts::cmd_list_fonts,
            system::cmd_app_info,
            system::cmd_register_file_types,
            system::cmd_unregister_file_types,
            system::cmd_file_types_status,
            system::cmd_file_type_states,
            system::cmd_set_file_types,
            system::cmd_repair_registrations,
            system::cmd_open_default_apps,
            system::cmd_system_accent,
            system::cmd_set_context_menu,
            system::cmd_context_menu_status,
            system::cmd_download_url,
            savedialog::cmd_save_dialog,
            updater::cmd_check_update,
            updater::cmd_install_update,
            vault::cmd_vault_list,
            vault::cmd_vault_kinds,
            vault::cmd_vault_create_note,
            vault::cmd_vault_save_new,
            vault::cmd_vault_create_folder,
            vault::cmd_vault_rename,
            vault::cmd_vault_copy,
            vault::cmd_vault_move,
            vault::cmd_vault_delete,
            vault::cmd_vault_reveal,
            vault::cmd_vault_search,
            vault::cmd_vault_parse_query,
            vault::cmd_vault_search_cancel,
            vault::cmd_vault_search_stats,
            vault::wikilink::cmd_vault_resolve_wikilink,
            cmd_vault_open_note,
            cmd_vault_open_file,
            vault::cmd_vault_test_faults,
            help::cmd_help_open,
            help::cmd_help_theme,
            ghsync::cmd_ghsync_get,
            ghsync::cmd_ghsync_set,
            ghsync::cmd_ghsync_reset,
            ghsync::cmd_ghsync_validate,
            ghsync::cmd_ghsync_check,
            ghsync::cmd_ghsync_cancel,
            ghsync::cmd_ghsync_sync,
            ghsync::cmd_ghsync_clear_recovery,
            ai::cmd_ai_enabled,
            ai::cmd_ai_get,
            ai::cmd_ai_set,
            ai::cmd_ai_reset,
            ai::cmd_ai_key_set,
            ai::cmd_ai_key_clear,
            ai::cmd_ai_models,
            ai::cmd_ai_refresh_models,
            ai::cmd_ai_test_connection,
            ai::cmd_ai_cancel,
            ai::cmd_ai_chat_start,
            ai::cmd_ai_usage,
            ai::cmd_ai_usage_reset,
            ai::cmd_ai_balance_set,
            ai::cmd_ai_shared,
            ai::cmd_ai_shared_accounts,
            ai::cmd_ai_context_prepare,
            ai::cmd_ai_context_files,
            ai::cmd_ai_context_search,
            ai::cmd_ai_context_cancel,
            ai::cmd_ai_source_open,
            ai::cmd_ai_chat_cancel,
            ai::cmd_ai_chat_cancel_all,
            ai::cmd_ai_chat_active,
            ai::cmd_ai_edit_apply,
            ai::cmd_ai_edit_apply_group,
            ai::cmd_ai_edit_target,
            ai::cmd_ai_edit_reject,
            ai::cmd_ai_edit_forget,
            ai::cmd_ai_history_list,
            ai::cmd_ai_history_get,
            ai::cmd_ai_history_put,
            ai::cmd_ai_history_rename,
            ai::cmd_ai_history_delete,
            ai::cmd_ai_history_clear,
            ai::cmd_ai_history_export,
            ai::memory::cmd_ai_memory_pick,
            ai::memory::cmd_ai_memory_status,
            ai::memory::cmd_ai_memory_source,
            ai::memory::cmd_ai_memory_clear,
        ]))
        .setup(|app| {
            build_main_window(app)?;
            instance::listen(app.handle().clone());
            if let Some(w) = app.get_webview_window("main") {
                linkmenu::install(&w);
            }
            // Accelerator strings below are display-only hint text: every shortcut is actually
            // handled by the JS keydown handler in ui/renderer.js.
            let recent_submenu = Submenu::with_items(
                app,
                "Recent Files",
                true,
                &[&MenuItem::with_id(app, "recent_none", "(No recent files)", false, None::<&str>)?],
            )?;
            app.manage(RecentMenu(Mutex::new(Some(recent_submenu.clone()))));
            let file_submenu = Submenu::with_items(
                app,
                "File",
                true,
                &[
                    &MenuItem::with_id(app, "new", "New", true, Some("CmdOrCtrl+N"))?,
                    &MenuItem::with_id(app, "open", "Open...", true, Some("CmdOrCtrl+O"))?,
                    &recent_submenu,
                    &MenuItem::with_id(app, "reopen_closed", "Reopen Closed Tab", true, Some("CmdOrCtrl+Shift+T"))?,
                    &MenuItem::with_id(app, "reload_file", "Reload from Disk", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "save", "Save", true, Some("CmdOrCtrl+S"))?,
                    &MenuItem::with_id(
                        app,
                        "save_as",
                        "Save As...",
                        true,
                        Some("CmdOrCtrl+Shift+S"),
                    )?,
                    &MenuItem::with_id(app, "save_to_vault", "Save to Vault...", true, None::<&str>)?,
                    &MenuItem::with_id(app, "save_all", "Save All", true, Some("CmdOrCtrl+Alt+S"))?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "print", "Print...", true, Some("CmdOrCtrl+P"))?,
                    &MenuItem::with_id(app, "export_pdf", "Export as PDF...", true, None::<&str>)?,
                    &MenuItem::with_id(app, "export_html", "Export as HTML...", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "close_tab", "Close Tab", true, Some("CmdOrCtrl+W"))?,
                    &MenuItem::with_id(app, "delete_file", "Delete File", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "settings", "Settings...\tCtrl+,", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "exit", "Exit", true, Some("Alt+F4"))?,
                ],
            )?;

            let edit_submenu = Submenu::with_items(
                app,
                "Edit",
                true,
                &[
                    &PredefinedMenuItem::undo(app, None)?,
                    &PredefinedMenuItem::redo(app, None)?,
                    &PredefinedMenuItem::separator(app)?,
                    &PredefinedMenuItem::cut(app, None)?,
                    &PredefinedMenuItem::copy(app, None)?,
                    &PredefinedMenuItem::paste(app, None)?,
                    &PredefinedMenuItem::select_all(app, None)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "goto_line", "Go to Line...", true, Some("CmdOrCtrl+G"))?,
                    &MenuItem::with_id(app, "fmt_bold", "Bold", true, Some("CmdOrCtrl+B"))?,
                    &MenuItem::with_id(app, "fmt_italic", "Italic", true, Some("CmdOrCtrl+I"))?,
                ],
            )?;

            // Items with a tick. The page keeps the ticks in step with its state
            // (cmd_set_menu_checks), whichever way a setting was changed.
            let mut checks: HashMap<String, CheckMenuItem<tauri::Wry>> = HashMap::new();
            let mut check = |id: &str, text: &str, accel: Option<&str>| -> tauri::Result<CheckMenuItem<tauri::Wry>> {
                let item = CheckMenuItem::with_id(app, id, text, true, false, accel)?;
                checks.insert(id.to_string(), item.clone());
                Ok(item)
            };

            let spelling_submenu = Submenu::with_items(
                app,
                "Spelling",
                true,
                &[
                    &check("spell_toggle", "Spell Check", Some("F7"))?,
                    &PredefinedMenuItem::separator(app)?,
                    &check("spell_en_gb", "English (UK)", None)?,
                    &check("spell_en_us", "English (US)", None)?,
                ],
            )?;

            // Search > Bookmark. The colour is the one a click in the bookmark margin (and Ctrl+F2) uses.
            let bookmark_colour_submenu = Submenu::with_items(
                app,
                "Bookmark Colour",
                true,
                &[
                    &check("bookmark_colour_green", "Green", None)?,
                    &check("bookmark_colour_orange", "Orange", None)?,
                    &check("bookmark_colour_red", "Red", None)?,
                ],
            )?;
            let bookmark_submenu = Submenu::with_items(
                app,
                "Bookmark",
                true,
                &[
                    &MenuItem::with_id(app, "bookmark_toggle", "Toggle Bookmark", true, Some("CmdOrCtrl+F2"))?,
                    &MenuItem::with_id(app, "bookmark_next", "Next Bookmark", true, Some("F2"))?,
                    &MenuItem::with_id(app, "bookmark_prev", "Previous Bookmark", true, Some("Shift+F2"))?,
                    &MenuItem::with_id(app, "bookmark_clear", "Clear All Bookmarks...", true, None::<&str>)?,
                    &bookmark_colour_submenu,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "bookmark_cut", "Cut Bookmarked Lines", true, None::<&str>)?,
                    &MenuItem::with_id(app, "bookmark_copy", "Copy Bookmarked Lines", true, None::<&str>)?,
                    &MenuItem::with_id(app, "bookmark_paste", "Paste to (Replace) Bookmarked Lines", true, None::<&str>)?,
                    &MenuItem::with_id(app, "bookmark_remove", "Remove Bookmarked Lines", true, None::<&str>)?,
                    &MenuItem::with_id(app, "bookmark_remove_others", "Remove Non-Bookmarked Lines", true, None::<&str>)?,
                    &MenuItem::with_id(app, "bookmark_inverse", "Inverse Bookmarks", true, None::<&str>)?,
                ],
            )?;

            let search_submenu = Submenu::with_items(
                app,
                "Search",
                true,
                &[
                    &MenuItem::with_id(
                        app,
                        "find_replace",
                        "Find && Replace...",
                        true,
                        Some("CmdOrCtrl+F"),
                    )?,
                    &MenuItem::with_id(
                        app,
                        "find_advanced",
                        "Advanced Find...",
                        true,
                        Some("CmdOrCtrl+Shift+F"),
                    )?,
                    &MenuItem::with_id(app, "find_next", "Find Next", true, Some("F3"))?,
                    &MenuItem::with_id(app, "find_prev", "Find Previous", true, Some("Shift+F3"))?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "diag_next", "Next Problem", true, Some("F8"))?,
                    &MenuItem::with_id(app, "diag_prev", "Previous Problem", true, Some("Shift+F8"))?,
                    &MenuItem::with_id(app, "diag_check", "Check Syntax Now", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &bookmark_submenu,
                ],
            )?;

            // View > Language: every language a tab can be shown as (ids match LANGS in ui/renderer.js).
            // Text formats at the top, the rest grouped (same groups as the status-bar language menu).
            const TEXT_LANGUAGES: [(&str, &str); 4] = [
                ("markdown", "Markdown"),
                ("plaintext", "Plain Text"),
                ("bbcode", "BBCode"),
                ("log", "Log File"),
            ];
            const LANGUAGE_GROUPS: [(&str, &[(&str, &str)]); 5] = [
                (
                    "Web and Data",
                    &[
                        ("xml", "XML"),
                        ("html", "HTML"),
                        ("css", "CSS"),
                        ("json", "JSON"),
                        ("jsonc", "JSON with Comments"),
                        ("json5", "JSON5"),
                        ("jsonl", "JSON Lines"),
                        ("yaml", "YAML"),
                        ("toml", "TOML"),
                        ("sql", "SQL"),
                        ("diff", "Diff / Patch"),
                    ],
                ),
                (
                    "Scripts",
                    &[
                        ("bash", "Shell / Bash"),
                        ("powershell", "PowerShell"),
                        ("dos", "MS-DOS Batch"),
                        ("python", "Python"),
                        ("javascript", "JavaScript"),
                        ("php", "PHP"),
                        ("perl", "Perl"),
                        ("ruby", "Ruby"),
                        ("awk", "AWK (no colouring)"),
                        ("sed", "sed (no colouring)"),
                    ],
                ),
                (
                    "Configuration",
                    &[
                        ("ini", "INI"),
                        ("env", "Environment (.env)"),
                        ("systemd", "systemd Unit"),
                        ("desktop", "Desktop Entry"),
                        ("compose", "Docker Compose"),
                        ("dockerfile", "Dockerfile"),
                        ("makefile", "Makefile"),
                        ("nginx", "NGINX"),
                        ("apache", "Apache (.htaccess)"),
                        ("hcl", "HCL / Terraform"),
                        ("ignore", "Ignore File (.gitignore)"),
                        ("requirements", "pip Requirements"),
                        ("cmake", "CMake (no colouring)"),
                        ("htpasswd", "Password File (.htpasswd)"),
                    ],
                ),
                (
                    "Programming",
                    &[
                        ("java", "Java"),
                        ("groovy", "Groovy / Jenkinsfile"),
                        ("c", "C"),
                        ("cpp", "C++"),
                        ("csharp", "C#"),
                    ],
                ),
                ("Certificates and Keys", &[("pem", "Certificate / Key (PEM)")]),
            ];
            let language_submenu = Submenu::with_id(app, "language_submenu", "Language", true)?;
            language_submenu.append(&check("lang_auto", "Auto-detect from File Name", None)?)?;
            language_submenu.append(&PredefinedMenuItem::separator(app)?)?;
            for (id, label) in TEXT_LANGUAGES {
                language_submenu.append(&check(&format!("lang_{id}"), label, None)?)?;
            }
            for (title, langs) in LANGUAGE_GROUPS {
                let group = Submenu::with_items(app, title, true, &[])?;
                for (id, label) in langs {
                    group.append(&check(&format!("lang_{id}"), label, None)?)?;
                }
                language_submenu.append(&group)?;
            }

            let view_submenu = Submenu::with_items(
                app,
                "View",
                true,
                &[
                    &check("toolbar", "Toolbar", Some("CmdOrCtrl+T"))?,
                    &check("sidebar", "Sidebar", Some("CmdOrCtrl+Shift+E"))?,
                    // While it is switched off, Alt shows it until a command is picked.
                    &check("menu_bar", "Menu Bar", None)?,
                    &check("status_bar", "Status Bar", None)?,
                    &check("vault", "Vault", Some("CmdOrCtrl+Shift+J"))?,
                    &check("outline", "Outline", Some("CmdOrCtrl+Shift+O"))?,
                    &check("word_wrap", "Word Wrap", Some("Alt+Z"))?,
                    &check("toggle_line_numbers", "Line Numbers", Some("CmdOrCtrl+Shift+L"))?,
                    &check("show_hidden", "Show Hidden Characters", Some("CmdOrCtrl+Shift+H"))?,
                    &check("follow_file", "Follow File (Tail)", None)?,
                    &PredefinedMenuItem::separator(app)?,
                    // Order (and Ctrl+Alt+1..4): Edit, Preview, Edit/Preview, Preview/Edit.
                    &check("layout_edit_only", "Edit Only", Some("CmdOrCtrl+Alt+1"))?,
                    &check("layout_preview_only", "Preview Only", Some("CmdOrCtrl+Alt+2"))?,
                    &check("layout_edit_left", "Edit Left / Preview Right", Some("CmdOrCtrl+Alt+3"))?,
                    &check("layout_preview_left", "Preview Left / Edit Right", Some("CmdOrCtrl+Alt+4"))?,
                    &PredefinedMenuItem::separator(app)?,
                    &check("preview_markdown", "Preview as Markdown", Some("CmdOrCtrl+Alt+M"))?,
                    &check("preview_bbcode", "Preview as BBCode", Some("CmdOrCtrl+Alt+B"))?,
                    &language_submenu,
                    &PredefinedMenuItem::separator(app)?,
                    &spelling_submenu,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(
                        app,
                        "font_increase",
                        "Increase Font Size\tCtrl++",
                        true,
                        None::<&str>,
                    )?,
                    &MenuItem::with_id(
                        app,
                        "font_decrease",
                        "Decrease Font Size",
                        true,
                        Some("CmdOrCtrl+-"),
                    )?,
                    &MenuItem::with_id(app, "font_reset", "Reset Font Size", true, Some("CmdOrCtrl+0"))?,
                    &PredefinedMenuItem::separator(app)?,
                    &check("toggle_theme", "Dark Theme", Some("CmdOrCtrl+Shift+D"))?,
                ],
            )?;

            let about_submenu = Submenu::with_items(
                app,
                "About",
                true,
                &[
                    &MenuItem::with_id(app, "help", "Help", true, None::<&str>)?,
                    &PredefinedMenuItem::separator(app)?,
                    &MenuItem::with_id(app, "about", "About notepad.md...", true, None::<&str>)?,
                ],
            )?;

            app.manage(MenuChecks(Mutex::new(checks)));
            // File > Edit > View > Search > About
            let menu = Menu::with_items(app, &[&file_submenu, &edit_submenu, &view_submenu, &search_submenu, &about_submenu])?;
            app.set_menu(menu)?;

            // The window starts hidden so the page can restore its saved size/position first and then
            // show it. Safety net: show it anyway after a few seconds if the page never does.
            if let Some(w) = app.get_webview_window("main") {
                std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_secs(3));
                    if !w.is_visible().unwrap_or(true) {
                        let _ = w.show();
                    }
                });
            }

            app.on_menu_event(move |app_handle, event| {
                let id = event.id().0.as_str();
                match id {
                    "exit" => {
                        if let Some(w) = app_handle.get_webview_window("main") {
                            let _ = w.close();
                        }
                    }
                    _ => {
                        // A menu bar shown with Alt (while switched off) goes away again once used.
                        if app_handle.state::<AppState>().menu_peek.swap(false, Ordering::SeqCst) {
                            if let Some(w) = app_handle.get_webview_window("main") {
                                let _ = w.hide_menu();
                            }
                            let _ = app_handle.emit("menu-peek-ended", ());
                        }
                        let _ = app_handle.emit(&format!("menu-{}", id.replace('_', "-")), ());
                    }
                }
            });

            Ok(())
        })
        .on_window_event(|window, event| {
            // A pop-out window just closes (the page puts its contents back). When the main window
            // goes, its pop-outs go with it, so the app never stays running without it.
            if window.label() == help::HELP_LABEL {
                if let WindowEvent::Destroyed = event {
                    help::closed(window.app_handle());
                }
                return;
            }
            if window.label() != "main" {
                return;
            }
            if let WindowEvent::Destroyed = event {
                ai::cancel_all_chats();
                close_popouts(window.app_handle());
                help::close(window.app_handle());
                return;
            }
            if let WindowEvent::CloseRequested { api, .. } = event {
                let state = window.state::<AppState>();
                // First close request: let the page snapshot the session (all tabs, including
                // unsaved edits) and then call cmd_force_close. A watchdog closes the window
                // anyway after a few seconds so a broken page can never block quitting.
                if !state.closing.swap(true, Ordering::SeqCst) {
                    api.prevent_close();
                    state.close_acked.store(false, Ordering::SeqCst);
                    let _ = window.emit("close-requested", ());
                    let w = window.clone();
                    std::thread::spawn(move || {
                        std::thread::sleep(Duration::from_secs(4));
                        let acked = w.state::<AppState>().close_acked.load(Ordering::SeqCst);
                        if !acked {
                            let _ = w.destroy();
                        }
                    });
                }
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
