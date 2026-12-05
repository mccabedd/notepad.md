# GitHub Release — v2.1.4

| Field | Value |
|---|---|
| **Tag** | `v2.1.4` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.4` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.4-win-x64.exe` (4.9 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.4

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release makes log layouts and pop-out windows sturdier and adds four small Vault improvements.

### New
- **Save to Vault.** In the File menu and the tab menu, between **Save As** and **Save All**. It saves a copy of the note in your Vault folder and the tab switches to it; the original file stays where it was. From the tab menu it works on the tab you right-clicked, even if it isn't the active one. If the name is taken you're asked for another, and nothing is ever overwritten.
- **Open to the left** replaces *Open to the right* in the Vault's file menu. The note opens as the first tab (just after any pinned tabs). If it's already open, its tab moves there instead of opening twice.
- **New folder icons** in the Vault, closed and open. They take the colour of the light or dark theme.

### Changed
- **One click opens or closes a Vault folder,** anywhere on its row, not just on the arrow.
- **Custom log layouts can't freeze the window.** A layout's pattern now runs in the background. If it takes more than about 2 seconds on one line, it is stopped, those lines are shown as *Other*, and the status line says so. The layout editor won't save a pattern it had to stop. The first time Advanced Find opens a log read with your own layout it now takes a little longer (about 0.3 seconds more for a 10 MB log); everything after that is as fast as before.
- **Importing layouts is safer:** files over 1 MB are refused, at most 200 layouts are imported, and anything that isn't a valid layout is left out and counted.

### Fixed
- A filename filter in Advanced Find such as `*a*a*a*a*b` could freeze the window for over a minute. It is now instant.
- Impossible dates in logs (such as 30 February or 25:00) were turned into real ones. They are now ignored, and **From / To** says the date is invalid.
- After closing the app while the editor and Advanced Find were side by side, the editor reopened at half the screen, and no longer maximised if it had been. It now reopens where it was.
- In the spelling menu, pointing at **Translate** before the suggestions had appeared made its submenu close again when they did. It now stays open.
- A window last used on a monitor that's no longer connected could open off-screen and too large. It now opens centred on the main screen and fits on it.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History). Full details of the Vault's safety rules are in [docs/VAULT_SAFETY.md](https://github.com/mccabedd/notepad.md/blob/main/docs/VAULT_SAFETY.md).

### Download
**[notepad.md-v2.1.4-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.4/notepad.md-v2.1.4-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `7BCE7E4D0861ED55FCAFCDFBC6F8B19175C61029EC83FDADDF42C72C92497D19`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
