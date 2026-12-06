# GitHub Release — v2.1.6

| Field | Value |
|---|---|
| **Tag** | `v2.1.6` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.6` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.6-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.6

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release makes wiki links clickable, shows a note's Properties in the preview, and makes the preview editable again in notes with a YAML block or wiki links, changing only the part you edit.

### New
- **Wiki links are clickable in the preview.** Click `[[Topic]]`, or move to it with Tab and press Enter or Space, to open the note in your Vault. `[[Topic|label]]`, `[[folder/Topic]]`, `[[Topic#Heading]]` and `[[#Heading]]` (a heading in the same note) work too. If two notes share the name, you choose which one; if the note doesn't exist, you are told so and nothing is created. Links never open anything outside the Vault. See [docs/WIKILINKS.md](https://github.com/mccabedd/notepad.md/blob/main/docs/WIKILINKS.md).
- **Properties in the preview.** A note that starts with a YAML block shows it as a collapsible, read-only **Properties** section at the top of the preview. Whether it is open is remembered.
- **`Ctrl+Shift+J` (View > Vault)** opens the side panel on the Vault, closes it when the Vault is showing, and switches to the Vault when the Outline is showing. If another program already uses that shortcut, View > Vault still works.

### Changed
- **The preview is editable again in notes with a YAML block, wiki links or control characters.** Only the part you edit changes in the source; the rest of the file keeps its exact bytes, including the YAML block, the file's encoding and byte order mark, line endings and NUL characters. In these notes, tables, code blocks, HTML and nested lists or quotes are edited in the source (double-click them, or use **Edit in Source** on the right-click menu). Undo and redo in the preview use the editor's history.
- **An edit that can't be matched to the source exactly isn't written.** You get a message and **Edit in Source**; the file is not rewritten.
- **A note over 1 MB, or one the preview can't match to its source,** has a read-only preview with an **Edit Source** button, instead of having the whole note rewritten from the preview.
- **Advanced Find opens faster.** Opening Find with Advanced on reads the rows once instead of twice (figures in [BENCHMARK.md](https://github.com/mccabedd/notepad.md/blob/main/BENCHMARK.md)).

### Fixed
- **Hidden Characters called a U+FEFF in the text a byte order mark.** It now says *zero-width no-break space in the text (not a byte order mark)*; a real byte order mark is still reported as *BOM at the start*.
- **Log layouts: a busy window could stop a healthy layout worker,** dropping the layout for that tab with *one line took over 2 seconds*. Only time the worker was really silent now counts; a hung worker is still stopped.
- **Text typed or pasted at the end of a paragraph that ends in spaces** now lands after the paragraph's text in the source.

### Known limitations
- **The first preview of a large Markdown note is about 22–24% slower** than in v2.1.5 (for example 431 → 525 ms for 300 KB), the cost of editing block by block. Notes over 1 MB are unaffected.
- **A note that has only a YAML block and no text can't be typed into in the preview.** Start the text with **Edit in Source**.
- **The inline element you edit is written back in a standard form** (for example `__bold__` may come back as `**bold**`); the rest of the note is untouched.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.1.6-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.6/notepad.md-v2.1.6-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `D2AFC5240FB555829E07CEF53619A939D6F8584DC61C8B1643C927103ACEA5A3`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
