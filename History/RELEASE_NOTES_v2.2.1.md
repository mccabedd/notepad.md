# GitHub Release — v2.2.1

| Field | Value |
|---|---|
| **Tag** | `v2.2.1` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.2.1` |
| **Binary to attach** | `notepad.md-v2.2.1-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.2.1

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This is a one-fix release.

### Fixed
- In dark mode, **wiki links** in the preview are now the same bright blue as ordinary links. Before, with **Use Windows accent colour** on, they took the accent's darker shade and were hard to read.

### Known limitations
- **Layout shortcuts** stay `Ctrl+Alt+1`…`4`.
- **Insert Properties in Preview Only with the plain editor** (the fallback editor used when the default one can't start) still opens the source beside the preview, as before.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.2.1-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.2.1/notepad.md-v2.2.1-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `E4CC456F4E447E695F9115ED5BDFB8393A271698532D5F92458F2C01AFE9B1F0`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
