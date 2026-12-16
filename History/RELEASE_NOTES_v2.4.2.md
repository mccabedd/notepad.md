# GitHub Release — v2.4.2

| Field | Value |
|---|---|
| **Tag** | `v2.4.2` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.4.2` |
| **Binary to attach** | `notepad.md-v2.4.2-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.4.2

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### Preview
- **Edit table cells in the preview.** Typing in a cell changes only that cell's text in the source. The pipes, spacing, alignment row and escaped pipes around it are kept exactly, and a `|` you type is written as `\|`. A cell holds one line, so a paste of several lines is refused with a message. Tab, Shift+Tab, Enter and the table menu (rows, columns, alignment) work as before. A table whose cells can't be matched to the source exactly is still edited in the source.
- **Right-click in a table cell.** On text selected within one cell you get the app's editing menu (Cut, Copy, Paste, Select All, and Translate when it is set up), so a cut or paste changes only that cell; elsewhere in the cell, the table menu. A selection across several cells keeps Windows' own menu.

### AI Assistant
- **Open tabs are searched in full.** A question about your open tabs searches every open tab (up to 64, 1 MB each) and sends the best-matching parts of up to 8. What is sent says how many tabs were examined and how many matched, so a missing answer isn't taken as proof that none of your tabs mention it.
- **Better Vault search.** Exact matches, such as a version number like `7.3.0`, and notes that contain all the words you asked about rank above partial matches. A match in a table is sent with the table's header row.
- **The search words are worked out once**, in one place, for automatic context, the context preview and the search itself.
- **Your Preview selection stays visible** while you type in the message box. It is cleared when you edit, change the selection or view, switch tabs, close the panel or start a new chat.
- **New Chat clears the message box** and anything prepared for the message you were writing.
- **A proposed change appears once**, as its panel under the reply, and the reply's text no longer repeats the block. Refused blocks, ordinary code and replies reopened from history are shown in full. Copy, export and history keep the reply exactly as it arrived.
- **Clearer wording above the message box**: *N sources ready to send* and *Text to send*.
- **Keyword Aliases in a narrow Settings window**: each row stacks (keyword and Remove, then the instruction) when there isn't room for all three side by side.

### Known limitations
- In notes that get the stricter preview protection (for example ones with control characters), tables are still edited in the source.
- The held selection highlight is shown in the preview; the editor keeps its own selection. If the preview is re-rendered, the highlight goes rather than moving with the text.
- A proposed change whose block can't be matched exactly to the reply is also shown in the reply text, as before.
- Selected link text inside a table cell gets the editing menu, not Windows' link items. Clicking the link still opens it.
- The limitations of v2.4.1 still apply.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.4.2-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.4.2/notepad.md-v2.4.2-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `0E6945E4D2EF5A35D74F81EDF6C1B8C9CF2BCD4CE1A346118973860CAE4ACF89`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
