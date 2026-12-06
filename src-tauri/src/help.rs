//! About > Help: the offline manual in its own window.
//!
//! - One window, label "help", always the bundled page `help.html` (a fixed route: the page that
//!   asks for it can't pass a URL or HTML). Opening it again restores and focuses the same window.
//! - It has no powers. The capability file only names "main", so no Tauri API is allowed there,
//!   and `invoke_allowed` (used for every app command in main.rs) refuses any window but the main
//!   one and its Advanced Find pop-outs. Navigation is held to help.html itself, new windows are
//!   refused, and WebView2's own right-click menu, browser keys (print, save, find, reload),
//!   downloads, permission requests, autofill and the status bar are turned off.
//! - It has no menu bar: the app menu it would inherit is removed (Windows destroys a window's menu
//!   with the window, which would take the main window's menu bar with it).
//! - The theme (light / dark, as the main window shows it) is passed as one of two fixed values; the
//!   page also follows Windows high contrast.
//! - It closes with the main window. Closing it (✕ or Esc) gives the focus back to the main window.

use std::sync::Mutex;

use tauri::{AppHandle, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder};
use webview2_com::Microsoft::Web::WebView2::Win32::{
    ICoreWebView2Settings3, ICoreWebView2Settings4, ICoreWebView2_4, COREWEBVIEW2_PERMISSION_STATE_DENY,
};
use webview2_com::{
    DownloadStartingEventHandler, PermissionRequestedEventHandler, WindowCloseRequestedEventHandler,
};
use windows_core::Interface;

pub const HELP_LABEL: &str = "help";
const HELP_PAGE: &str = "help.html";
const HELP_HOST: &str = "tauri.localhost";

/// Held while the window is looked up or built, so quick repeated requests make one window.
static OPENING: Mutex<()> = Mutex::new(());

/// Which windows may call the app's commands: the main window and its Advanced Find pop-outs
/// (which run the main page's own code). Never the Help window.
pub fn invoke_allowed(label: &str) -> bool {
    label == "main" || label.starts_with(crate::POPOUT_PREFIX)
}

fn theme_value(theme: &str) -> &'static str {
    if theme == "dark" {
        "dark"
    } else {
        "light"
    }
}

/// Only the bundled help page (any #section of it) may be shown in the Help window.
fn help_url_allowed(url: &tauri::Url) -> bool {
    let origin_ok = match url.scheme() {
        "http" | "https" => url.host_str() == Some(HELP_HOST),
        "tauri" => url.host_str() == Some("localhost"),
        _ => false,
    };
    origin_ok
        && url.port().is_none()
        && url.username().is_empty()
        && url.path() == format!("/{HELP_PAGE}")
        && url.query().is_none()
}

fn set_page_theme(w: &WebviewWindow, theme: &str) {
    // Fixed text only: no caller text goes into the script.
    let js = match theme_value(theme) {
        "dark" => "window.npHelpSetTheme && window.npHelpSetTheme('dark')",
        _ => "window.npHelpSetTheme && window.npHelpSetTheme('light')",
    };
    let _ = w.eval(js);
}

fn lock_down(app: &AppHandle, w: &WebviewWindow) {
    let app = app.clone();
    let _ = w.with_webview(move |wv| unsafe {
        let Ok(core) = wv.controller().CoreWebView2() else { return };
        // Esc in the page calls window.close(). WebView2 then closes only the page and would
        // leave an empty Help window on screen, so the window itself is closed here (later, on the
        // event loop, not inside WebView2's callback). Closing it runs `closed` (main.rs).
        let mut close_token = 0i64;
        let _ = core.add_WindowCloseRequested(
            &WindowCloseRequestedEventHandler::create(Box::new(move |_, _| {
                let app2 = app.clone();
                let _ = app.run_on_main_thread(move || close(&app2));
                Ok(())
            })),
            &mut close_token,
        );
        if let Ok(s) = core.Settings() {
            let _ = s.SetAreDefaultContextMenusEnabled(false);
            let _ = s.SetAreDevToolsEnabled(false);
            let _ = s.SetIsStatusBarEnabled(false);
            let _ = s.SetAreDefaultScriptDialogsEnabled(false);
            if let Ok(s3) = s.cast::<ICoreWebView2Settings3>() {
                let _ = s3.SetAreBrowserAcceleratorKeysEnabled(false);
            }
            if let Ok(s4) = s.cast::<ICoreWebView2Settings4>() {
                let _ = s4.SetIsGeneralAutofillEnabled(false);
                let _ = s4.SetIsPasswordAutosaveEnabled(false);
            }
        }
        let mut token = 0i64;
        let _ = core.add_PermissionRequested(
            &PermissionRequestedEventHandler::create(Box::new(|_, args| {
                if let Some(args) = args {
                    args.SetState(COREWEBVIEW2_PERMISSION_STATE_DENY)?;
                }
                Ok(())
            })),
            &mut token,
        );
        if let Ok(core4) = core.cast::<ICoreWebView2_4>() {
            let _ = core4.add_DownloadStarting(
                &DownloadStartingEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            );
        }
    });
}

/// Sizes the window to fit the main window's screen and centres it on the main window.
fn place(app: &AppHandle, w: &WebviewWindow) {
    let Some(main) = app.get_webview_window("main") else {
        let _ = w.center();
        return;
    };
    let monitor = match main.current_monitor() {
        Ok(Some(m)) => m,
        _ => {
            let _ = w.center();
            return;
        }
    };
    let area = *monitor.work_area();
    let margin = (24.0 * monitor.scale_factor()) as i32;
    let (aw, ah) = (area.size.width as i32, area.size.height as i32);
    let Ok(size) = w.outer_size() else { return };
    let (mut ww, mut wh) = (size.width as i32, size.height as i32);
    if ww > aw - 2 * margin || wh > ah - 2 * margin {
        ww = ww.min((aw - 2 * margin).max(200));
        wh = wh.min((ah - 2 * margin).max(200));
        let _ = w.set_size(tauri::PhysicalSize::new(ww as u32, wh as u32));
    }
    let (mx, my, mw, mh) = match (main.outer_position(), main.outer_size(), main.is_minimized()) {
        (Ok(p), Ok(s), Ok(false)) => (p.x, p.y, s.width as i32, s.height as i32),
        _ => (area.position.x, area.position.y, aw, ah),
    };
    let x = (mx + (mw - ww) / 2).clamp(area.position.x, area.position.x + (aw - ww).max(0));
    let y = (my + (mh - wh) / 2).clamp(area.position.y, area.position.y + (ah - wh).max(0));
    let _ = w.set_position(tauri::PhysicalPosition::new(x, y));
}

fn show(w: &WebviewWindow) {
    if w.is_minimized().unwrap_or(false) {
        let _ = w.unminimize();
    }
    let _ = w.show();
    let _ = w.set_focus();
}

fn open(app: &AppHandle, theme: &str) -> Result<(), String> {
    let _guard = OPENING.lock().map_err(|_| "Help is busy".to_string())?;
    if let Some(w) = app.get_webview_window(HELP_LABEL) {
        set_page_theme(&w, theme);
        show(&w);
        return Ok(());
    }
    let w = WebviewWindowBuilder::new(app, HELP_LABEL, WebviewUrl::App(HELP_PAGE.into()))
        .title("notepad.md Help")
        .inner_size(900.0, 720.0)
        .min_inner_size(360.0, 300.0)
        .visible(false)
        .focused(true)
        .drag_and_drop(false)
        .initialization_script(match theme_value(theme) {
            "dark" => "window.__npHelpTheme = 'dark';",
            _ => "window.__npHelpTheme = 'light';",
        })
        .on_navigation(help_url_allowed)
        .on_new_window(|_, _| tauri::webview::NewWindowResponse::Deny)
        .build()
        .map_err(|e| e.to_string())?;
    // The app menu is removed before anything else can happen to the window (see the module notes).
    let _ = w.remove_menu();
    lock_down(app, &w);
    place(app, &w);
    show(&w);
    Ok(())
}

/// About > Help, or the Help button in the About dialog. `theme`: "light" or "dark" (anything
/// else counts as light). Async: building a window from a synchronous command can deadlock.
#[tauri::command]
pub async fn cmd_help_open(app: AppHandle, theme: String) -> Result<(), String> {
    open(&app, &theme)
}

/// The main window's theme changed: the Help window (if open) follows it.
#[tauri::command]
pub fn cmd_help_theme(app: AppHandle, theme: String) {
    if let Some(w) = app.get_webview_window(HELP_LABEL) {
        set_page_theme(&w, &theme);
    }
}

/// The main window is going: the Help window goes with it.
pub fn close(app: &AppHandle) {
    if let Some(w) = app.get_webview_window(HELP_LABEL) {
        let _ = w.destroy();
    }
}

/// The Help window was closed: the focus goes back to the main window (if it is still there).
pub fn closed(app: &AppHandle) {
    if let Some(main) = app.get_webview_window("main") {
        if main.is_visible().unwrap_or(false) && !main.is_minimized().unwrap_or(true) {
            let _ = main.set_focus();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn help_window_shows_only_the_bundled_page() {
        let ok = |s: &str| help_url_allowed(&s.parse().unwrap());
        assert!(ok("http://tauri.localhost/help.html"));
        assert!(ok("http://tauri.localhost/help.html#vault"));
        assert!(!ok("http://tauri.localhost/index.html"));
        assert!(!ok("http://tauri.localhost/help.html?x=1"));
        assert!(!ok("http://tauri.localhost/sub/help.html"));
        assert!(!ok("https://example.com/help.html"));
        assert!(!ok("http://evil.tauri.localhost/help.html"));
        assert!(!ok("http://localhost/help.html"));
        assert!(!ok("http://tauri.localhost:8080/help.html"));
        assert!(!ok("file:///C:/help.html"));
        assert!(!ok("about:blank"));
        assert!(!ok("javascript:alert(1)"));
    }

    #[test]
    fn only_the_main_window_and_its_popouts_call_commands() {
        assert!(invoke_allowed("main"));
        assert!(invoke_allowed("popout-0"));
        assert!(!invoke_allowed("help"));
        assert!(!invoke_allowed(""));
        assert!(!invoke_allowed("Main"));
    }

    #[test]
    fn theme_is_one_of_two_fixed_values() {
        assert_eq!(theme_value("dark"), "dark");
        assert_eq!(theme_value("light"), "light");
        assert_eq!(theme_value("');alert(1);//"), "light");
    }
}
