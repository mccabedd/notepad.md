# GitHub Release — v2.4.4

| Field | Value |
|---|---|
| **Tag** | `v2.4.4` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.4.4` |
| **Binary to attach** | `notepad.md-v2.4.4-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.4.4

A bug fix update. If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install it. It reopens with all your tabs.

### Fixed
- **Saving twice in quick succession.** Pressing Ctrl+S twice quickly, or holding it down, could show a false "Could not save" error or a "changed outside notepad.md" prompt. Rarely, a tab could show as saved while the file still held the earlier text. Saves of a tab now run one after another, and the file always ends up with what the tab holds.
- **Files with very long paths.** A file whose full path was close to the Windows limit of 260 characters opened but could not be saved ("The folder no longer exists"). It now saves.
- **Program file.** The program no longer contains folder paths from the PC it was built on.

### Known limitations
- The limitations of v2.4.3 still apply.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.4.4-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.4.4/notepad.md-v2.4.4-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** AA8F6BFCB900E16321D050B52C62FED5CE297F2F309E811FD4DFBB96A148C2AC

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
