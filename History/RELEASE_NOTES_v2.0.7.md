# GitHub Release — v2.0.7

| Field | Value |
|---|---|
| **Tag** | `v2.0.7` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.0.7` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.0.7-win-x64.exe` (4.7 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.0.7

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New
- **Pop out Advanced Find** into its own window with the new button between *Reset* and *Maximize*. Click the same button in that window to put it back in the main window. The window closes when notepad.md closes.
- **Advanced Find on the toolbar:** a magnifying glass with a small **+**, to the right of Find.
- **Fit a column to its text:** in Advanced Find, double-click the line between two column headers to make the column as wide as its longest text.
- **Overtype:** press `Insert` to type over the text after the cursor. The cursor becomes an underscore and the status bar shows *Overtype*; press `Insert` again, or click *Overtype*, to go back. It never types over the end of a line.

### Changed
- New toolbar icons for bullet list, numbered list, decrease indent and increase indent.

### Fixed
- Typing something like `*.txt` in a Markdown file no longer makes the rest of the text italic until the next `*`. A `*` or `_` only starts italics or bold when its closing partner is on the same line.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.0.7-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.0.7/notepad.md-v2.0.7-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `CB12F7F05170DC4A6B4214BF0BC75B3325D9AB066D4FB72A4152B15A7708C45A`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
