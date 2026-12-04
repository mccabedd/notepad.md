# GitHub Release — v2.0.8

| Field | Value |
|---|---|
| **Tag** | `v2.0.8` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.0.8` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.0.8-win-x64.exe` (4.7 MB) |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.0.8

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New: logs of every layout in Advanced Find
- **Layouts:** Advanced Find works out how a log is laid out, and the summary line names it. It reads recording logs, application logs (`time [thread] LEVEL logger - message`), syslog, web server access logs, IIS / W3C logs, JSON lines and CSV exports with a Level column, such as Event Viewer's. **Choose levels** now finds the errors and warnings in all of them, instead of listing most lines as *other*. A new **Layout** list changes the layout for a tab.
- **Stack traces and multi-line messages** stay with their entry. They show *↳ part of line N* and have the entry's level, so **Errors** lists an error together with its stack trace.
- **Readable time** works for every time format, for example `Dec  4 08:14:02`, `04/Dec/2026:08:01:12 +0000` and `12/4/2026 8:00:01 AM`. **From** and **To** understand them too. Dates such as `03/04/2026` are read day first, unless the file shows otherwise.
- **Columns for each layout's fields:** Host and PID for syslog; Method, URL, Status and Bytes for web logs; Thread for application logs; the fields of IIS logs, JSON lines and CSV files. Right-click the column headings to show or hide columns, or to show only the message. Each layout remembers its columns. Click a heading to sort.
- **Filter by a column:** right-click a cell, then choose **Filter by** to list only the rows with that value (for example *Status = "500"*) or to hide them. The filters show above the list; click **✕** on one to remove it.
- **Your own layouts:** **Layout > New layout…** describes a log with a pattern such as `{time} [{device}] {level}: {message}`. You can also give a time format, the words the log uses for its levels, and the file names the layout is for. A preview shows how the lines are read as you type. Your layouts are kept with the settings, and **Export / Import** shares them.
- **Examples:** six example logs are in the `samples\logs` folder.

### Changed
- `.txt` files with *log* or *logs* as a word in their name, such as `server-logs.txt` or `AppLog.txt`, open as logs. Names like *blog*, *catalogue* or *Login* stay text.
- In the Markdown preview, **Enter** starts a new line rather than a new paragraph, the same as in the editor. Press Enter twice for a new paragraph.

### Fixed
- After you switch tabs, pressing `Ctrl+V` replaces text that is still selected in the tab.
- **Alt** shows and hides a switched-off menu bar reliably. It used to stop working until notepad.md was restarted.
- Advanced Find's summary and status lines are no longer cut off when the pane is small.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.0.8-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.0.8/notepad.md-v2.0.8-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `89791EDB127CD40F52FD005DA56145AB20735FEF179787AD92187709D5BDA748`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
