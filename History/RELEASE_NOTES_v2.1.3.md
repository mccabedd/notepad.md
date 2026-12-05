# GitHub Release — v2.1.3

| Field | Value |
|---|---|
| **Tag** | `v2.1.3` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.3` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.3-win-x64.exe` (4.9 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.3

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release makes the Vault safer and clearer. Nothing else changes.

### New
- **Search results work from the keyboard.** In the Vault search box, press `↓` to move into the results. Use the arrow keys, `Home` / `End` or `Page Up` / `Page Down` to move, `Enter` to open, and `Esc` to go back to the search box.
- **Search tells you when it didn't look everywhere.** Every search has fixed limits. When a search reaches one, or skips links, very large files or files it can't read, the status line says **Incomplete** and why. "No matches" now always means the whole folder was searched.

### Changed
- **Moving to another drive is now checked before anything is removed.** The Vault copies the file or folder into a hidden staging folder on the other drive and compares every byte. Then it puts the copy in place and only then removes the original.
  - If something can't be moved exactly, nothing is moved and you're told why. That includes a file open in another program, a link inside the folder, or a file with extra Windows data.
  - If the original can't be removed afterwards, you're told whether you now have two complete copies or a move that finished only in part. Open tabs only follow files that really moved, and unsaved text is always kept.
  - Moves on the same drive are unchanged: one instant rename.
- **Links are never followed.** Links are junctions and symbolic links. The Vault shows them with a link badge, and the program itself now refuses to open, list, copy or search through them. Deleting a link removes only the link.
- **Contents search starts when you press Enter** (or click **Search**), not while you type.
- **Bookmarks:** up to 200.
- **Update checks:** after a failed automatic check, notepad.md waits an hour before trying again, even if you restart it. **Check for Updates** in About always works straight away.

### Fixed
- A move to another drive could leave a folder split between the two drives when a file in it was open in another program, while saying it had moved.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History). Full details of the Vault's safety rules are in [docs/VAULT_SAFETY.md](https://github.com/mccabedd/notepad.md/blob/main/docs/VAULT_SAFETY.md).

### Download
**[notepad.md-v2.1.3-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.3/notepad.md-v2.1.3-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `648011128A9F242776087CB054A97ECEDE7F1BA04D828989E050403FE44465E3`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
