# GitHub Release — v2.0.6

| Field | Value |
|---|---|
| **Tag** | `v2.0.6` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.0.6` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.0.6-win-x64.exe` (4.7 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.0.6

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New
- **Log view in Advanced Find** for `.log` files and `.txt` files with "log" in the name:
  - a summary of the entries by level;
  - **Show: Choose levels** — All levels, Errors, Warnings, Info, Debug, Events (Trace for detailed application logs), Other / unparsed, Review prompts and Bookmarks, each with its count;
  - **Readable time**, which shows `20261029T100158` as `2026-10-29 10:01:58`;
  - the columns Line #, Time (as logged), Level, Source, Review flag and Original log line.
- **Copy button in code blocks:** after a click, the icon turns into a green tick and a "Code Copied" message appears at the bottom, both for 2 seconds.

### Changed
- **Each tab has its own find bar.** Opening Find or Advanced Find in one tab no longer shows it in the others, and each tab keeps its own Find, Replace, Hide, From and To text. Match case, Whole word, Regex, Wildcard, the pane's size and the recent searches are still shared.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.0.6-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.0.6/notepad.md-v2.0.6-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `064948DB2AD4BF1AA1A80E13C71AEF321FC060E767EE559F70146A7E3F2BF98B`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
