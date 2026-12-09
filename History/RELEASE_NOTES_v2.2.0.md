# GitHub Release — v2.2.0

| Field | Value |
|---|---|
| **Tag** | `v2.2.0` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.2.0` |
| **Binary to attach** | `notepad.md-v2.2.0-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.2.0

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release adds **GitHub Sync**: keep a folder of notes in step with a GitHub repository, using the Git already installed on your PC.

### New
- **GitHub Sync** (Settings → GitHub Sync, off by default).
  - Choose the repository's address and the cloned folder on your PC (or a folder inside it). A **GitHub Sync** button appears on the toolbar.
  - A sync either **sends** your saved changes as one commit and pushes them, or **receives** GitHub's new commits when the folder has no local changes. In every other case it changes nothing and says what to do.
  - It never merges, rebases or force-pushes, never changes your branch, remotes or Git settings, and never touches files outside the chosen folder.
  - A tab with unsaved changes in the folder stops the sync. notepad.md never saves for you.
  - Open tabs without unsaved changes show the new text after a sync brings it in. When a received commit deletes a file, a copy is kept in the app's data folder.
  - Sign-in is Git's own (Git Credential Manager). notepad.md never asks for or stores a password or token.
  - **Check status on startup** (on by default once sync is on) tells you when GitHub has new commits, without changing anything.
  - **Auto sync on startup** and **Auto sync at interval** (minutes, counted from the latest sync) sync for you. They run the same checks as the button, stay quiet when there is nothing to do, and show a problem once rather than every time.
  - If a sync is ever cut off part-way, syncing stops until you check the repository and choose **Clear recovery** in Settings.
  - While GitHub Sync is off, notepad.md runs no Git at all.
- **Help → GitHub Sync** explains setting it up, and **Help → GitHub Sync messages** lists every message it can show, what it means and what to do.

### Fixed
- In **Preview Only**, closing Settings or Find, or following a wiki link, no longer scrolls the document back to the top.

### Requirements for GitHub Sync
- Git for Windows 2.40 or later, with your name and email set in Git, and the repository cloned once with `git clone`.
- Repositories that use commit signing, Git LFS or other filters, submodules, sparse or shallow clones, and similar setups are left to Git: GitHub Sync explains and does nothing.

### Known limitations
- **Layout shortcuts** stay `Ctrl+Alt+1`…`4`.
- **Insert Properties in Preview Only with the plain editor** (the fallback editor used when the default one can't start) still opens the source beside the preview, as before.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.2.0-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.2.0/notepad.md-v2.2.0-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `AF4223392D52B6CB71B83B4F161B2ED671A09ADCB8081180DE5A7D89E9EBC9C1`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
