# GitHub Release — v2.2.2

| Field | Value |
|---|---|
| **Tag** | `v2.2.2` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.2.2` |
| **Binary to attach** | `notepad.md-v2.2.2-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.2.2

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New: hide folders in the Vault
- **Hide Folder**: right-click a folder in the Vault panel to leave it out of the tree and out of Vault search. Use it for folders such as `.obsidian`, `.claude` or `copilot` that you never open.
- **Show Hidden Folders**: on the right-click menu of a folder and of the empty part of the tree. It shows hidden folders dimmed, with **Unhide Folder** on their menu. Turn it off again to hide them.
- **Settings → General → Vault → Hide folders starting with a dot** hides every `.folder` at once.
- **Search in folder** on a hidden folder still searches that folder.
- Nothing in the Vault changes: no files are added and no Windows attributes are set. The list is kept in notepad.md's own settings, so each Vault keeps its own.

### Known limitations
- A hidden folder that is renamed or moved shows again; hide it again under its new name.
- **Layout shortcuts** stay `Ctrl+Alt+1`…`4`.
- **Insert Properties in Preview Only with the plain editor** (the fallback editor used when the default one can't start) still opens the source beside the preview, as before.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.2.2-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.2.2/notepad.md-v2.2.2-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `D92FBDFE853D1DCB7486660E0F8F8B448A62970FC7EBD1AFFD8889D7D0686944`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
