# GitHub Release — v2.1.2

| Field | Value |
|---|---|
| **Tag** | `v2.1.2` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.2` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.2-win-x64.exe` (4.9 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.2

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New
- **Vault: a folder of notes beside the editor.** The button at the top left of the window opens a panel with two tabs, **Vault** and **Outline**. Choose a folder once, and it is remembered.
  - Browse its folders. Click a file to open it, or to switch to it if it is already open. The keyboard works too: arrow keys, Enter, F2 to rename, Delete.
  - **Search** at the top of the panel. **Names** finds files and folders as you type, including inside closed folders. **Contents** (press Enter) lists the matching lines in each file. Click a line to go to it.
  - **Right-click a file** for: Open in new tab, Open to the right, Make a copy, Move file to, Bookmark, Merge entire file with, Copy path, Show in system explorer, Rename and Delete.
  - **Right-click a folder** for: New note, New folder, Make a copy, Move folder to, Search in folder, Bookmark, Copy path, Show in system explorer, Rename and Delete.
  - **Drag and drop.** Drag a file or folder onto a folder to move it there. Drag a file onto the editor to open it. Drag files from Explorer onto a folder to copy them in.
  - **Your work is safe.** Nothing is ever overwritten: if a name is taken, you choose to keep both or cancel. Open tabs follow files that are renamed or moved, and unsaved text is kept. Delete uses the Recycle Bin. A file with unsaved changes is never closed without asking.
  - **Bookmarks.** Bookmark files and folders. They are listed under the tree and follow renames and moves.
  - **Resize the panel** by dragging its right edge. Double-click the edge to go back to the standard width. The width is remembered.
  - The Vault is just a folder: notepad.md adds no hidden files or index to it.
- **Automatic update check.** notepad.md now checks for a new version a few seconds after it starts, then once a day. When one is available, a yellow bar says so. Click it to see the release notes and update, or click **✕** to hide it until the next day's check. If you are offline, nothing happens.

### Changed
- **Log layouts have simpler names:** Auto, Recording Log, Application Log, Syslog, Web Server Access Log, JSON Lines, IIS / W3C Extended Log, CSV and Other. The list shows just "Auto"; the layout it found is still shown in the summary. Your saved layouts and column settings are kept.
- **Outline** now opens in the same left panel as the Vault (`Ctrl+Shift+O` as before).

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.1.2-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.2/notepad.md-v2.1.2-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `D76C194CCFFC0E4A581F3314DC36829E73C7293E70AEFA0D90B555DA98E5691B`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
