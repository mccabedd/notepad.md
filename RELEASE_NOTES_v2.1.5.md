# GitHub Release — v2.1.5

| Field | Value |
|---|---|
| **Tag** | `v2.1.5` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.5` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.5-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.5

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release opens notes that contain stray NUL characters, keeps every byte of a file you save, and understands the YAML block at the top of Obsidian-style notes.

### New
- **Properties.** A note that starts with a YAML block (`---` … `---`) shows it as a tidy **Properties** list above the Outline: text, lists and tags. Click **Edit in Source** to change them. If the block can't be shown (for example a key appears twice), it says which line to look at instead of guessing.
- **Wiki links** such as `[[Topic]]` and `[[Topic|label]]` show as their label in the preview, the Outline and exported HTML. They aren't clickable yet.

### Changed
- **The preview leaves the YAML block out,** so it no longer shows up as a stray heading and a line of text. Export as HTML leaves it out too.
- **The Outline is read the same way the preview is,** so the YAML block, code blocks and `---` lines can't create headings that aren't there, and a heading written as a wiki link shows its label.
- **A preview that can't safely be edited in place is read-only.** That is a note with a YAML block, wiki links or control characters: editing it in the preview could have rewritten parts of the source you didn't touch. A bar at the top says so and has an **Edit Source** button.

### Fixed
- **Notes with NUL characters wouldn't open.** A note with a few NUL bytes in it (some tools leave a run of them in a file) was refused as *a binary file*. It now opens as text, the NULs stay exactly where they were when you save, and **Show hidden characters** counts them. Files that really are binary are still refused.
- **Files with mixed line endings came back with only one kind.** A file whose lines end in a mix of CRLF, LF and CR was saved with them all the same. Each line now keeps its own ending, and a new line takes the ending of the line you typed it in.
- **Some files that aren't text opened as gibberish.** A UTF-32 file, or data with no NUL bytes in it, could open as garbled text and be saved back damaged. They are now refused, and the message says why. UTF-16 files without a byte order mark now open.
- **Saving an ANSI file with characters ANSI can't hold** asks before saving it as UTF-8. Cancel leaves the file on disk as it was and your edits unsaved.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.1.5-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.5/notepad.md-v2.1.5-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `9A41D0638DF73169A35AB675F7DBD0B1A3FBDEB8C8BEF56839A832367CE1A9E1`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
