# GitHub Release — v2.1.9

| Field | Value |
|---|---|
| **Tag** | `v2.1.9` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.9` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.9-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.9

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This is a small maintenance release. New notes can start with your Properties, and the Vault's property and tag search gives a shorter summary.

### New
- **Automatically insert Properties in new documents** (Settings → Properties, off by default).
  - When it's on, a new Markdown tab opened with **Ctrl+N**, **File → New** or the **+** beside the tabs starts with your Properties template. The names, starting values, order and `{{date}}` work the same as **Insert Properties**.
  - The block is added once, at the top. The caret is below it, ready for writing, in Edit.
  - The new tab counts as unsaved, like any untitled tab with text in it. Closing it asks whether to save.
  - Nothing is added to Plain Text tabs, files you open, tabs restored from your last session, or the blank tab left when you close the last tab.
  - With no names in the template, nothing is added. No empty block.
  - Turning it off keeps your template. Notes you already have are never changed.

### Changed
- **Vault property and tag search** (for example `tags:unicodes`) shows a short summary, such as `3 notes found · 48 scanned`.
  - When some notes couldn't be checked, a second line says so, such as `Partial results · 24 links skipped · 10 unreadable`.
  - Click that line, or press **Enter** on it, to see the full details, including the paths of notes whose Properties couldn't be read.
  - Hovering over the search box gives a short hint. The full search rules are in **Help → Vault**.
  - Only the display changed. The search itself, its syntax, modes and limits are the same as in v2.1.8.

### Known limitations
- **Layout shortcuts** stay `Ctrl+Alt+1`…`4`.
- **Insert Properties in Preview Only with the plain editor** (the fallback editor used when the default one can't start) still opens the source beside the preview, as before.
- Plain Vault searches (file names and contents without a `name:value` filter) keep their existing status text.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.1.9-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.9/notepad.md-v2.1.9-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `19F43E16468AE0538A972270484577750558A8DE9AEF74DE52BBC86230E51C57`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
