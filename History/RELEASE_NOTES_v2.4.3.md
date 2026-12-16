# GitHub Release — v2.4.3

| Field | Value |
|---|---|
| **Tag** | `v2.4.3` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.4.3` |
| **Binary to attach** | `notepad.md-v2.4.3-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.4.3

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### Preview
- **Fewer protected blocks in notes with Properties or wiki links.** Notes that have a Properties block, `[[wiki links]]` or control characters no longer protect every table, code block, HTML block and nested list or quote. These now edit in the preview as in any other note, and their tables edit cell by cell, including cells that contain a wiki link (the link is kept exactly as written). What stays protected in every note: a block that contains control characters, a table whose cells can't be matched to the source exactly (for example a row with a missing cell), and any change that can't be written back to the source exactly.

### Fixed
- **Keyword Aliases in Settings:** the keyword box no longer runs under the instruction box. The keyword, instruction and Remove now sit side by side, and stack when the window is narrow.

### Known limitations
- The limitations of v2.4.2 still apply, apart from the stricter table protection, which is gone.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.4.3-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.4.3/notepad.md-v2.4.3-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** E7B1B8CC7B3D8430DF258DCAA460C259A81963C8763C1A8E109A8CDFAC9446BA

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
