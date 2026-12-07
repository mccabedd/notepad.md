# GitHub Release — v2.1.8

| Field | Value |
|---|---|
| **Tag** | `v2.1.8` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.1.8` |
| **Binary to attach** | `src-tauri\target\release\notepad.md-v2.1.8-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.1.8

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

This release adds an inline title, clickable tags, **Insert Hyperlink** and starting values for Properties. It also tidies how notes open and how Properties are shown.

### New
- **Show Inline Title** (Settings → Markdown, off by default). The file name shows as a large title above Properties in the preview.
  - Editing the title renames the file, with the same checks as **Rename**. In an unsaved tab it only changes the tab title.
  - Renaming the tab updates the title too.
  - The title is never written into the document.
  - In a new note, the caret is ready in the body below the title.
- **Clickable tags.** Tags in Properties are buttons, in the preview and in the Outline's Properties.
  - Click one, or press **Enter** or **Space** on it, to search the Vault for `tags:name` (quoted when needed).
  - With no Vault folder, the Vault panel opens and says so.
- **Insert Hyperlink** (toolbar, first in the Insert group). It asks for the text and the address, then inserts `[Google](https://www.google.com)`. It works in the editor and in the preview.
  - Selected text becomes the link text. With the caret in a link, the dialog edits that link.
  - Only https, http and mailto addresses are accepted. Parentheses in an address are escaped.
  - Text that only looks like a link (in a code span or code block, for example) is never edited. No link is added inside code or the front matter.
  - In the preview, the change is checked against the source. If it didn't land exactly, it is undone and nothing changes.
  - The link is one undo step: **Ctrl+Z** removes it and **Ctrl+Y** (or **Ctrl+Shift+Z**) puts it back, in the editor and in the preview.
  - The view and the caret stay where they were.
- **Starting values for Properties** (Settings → Properties, optional).
  - In a starting value, `{{date}}` and `<% tp.date.now("YYYY-MM-DD") %>` become today's local date when the block is inserted.
  - Values are printable ASCII, up to 200 characters.
  - Older versions ignore them.
- **Settings → Markdown** page.

### Changed
- **Opening views:**
  - A saved `.md` note with tags opens in Preview; any other saved `.md` note opens in Edit.
  - New Markdown tabs always start in Edit, whatever **Default view** says. The Default view setting itself is not changed.
  - New Plain Text tabs, and the `.markdown`, text and BBCode files you open, still follow **Default view**.
- **Properties, in the preview and in the Outline:**
  - The section starts collapsed, with a chevron. **Enter** or **Space** opens and closes it.
  - Each tab remembers whether its preview Properties and its Outline Properties are open, each on its own. **Expand Properties by Default** starts them open.
  - In the preview, the text is now the same size as the preview text.
- **Insert Properties in Preview Only** keeps the Preview Only layout and puts the caret in the note's body.
- **Advanced Find:** clicking the toolbar button again hides Advanced Find. **Ctrl+Shift+F** still only opens it. If it also opened the find bar, the toolbar button closes both.
- **Code blocks** in the preview wrap long lines.
- **Tab strip:** the active tab is always scrolled fully into view.
- **Rename** (Rename and the inline title):
  - A file can't be renamed to the name of a file that is open in another tab.
  - Recent files follows the new name.
- **Properties disclosure:** closing the section while a value or tag in it has focus moves focus back to its heading.
- **Toolbar order**, with a separator line between groups: Undo, Redo | Line numbers | H1–H4 | Bold, Italic, Underline, Strikethrough | Copy, Paste, Cut | Insert Hyperlink, Code block, Table, Image, Insert Properties | Checklist, Translate | Bullet list, Numbered list, Decrease indent, Increase indent | Find, Advanced Find.
  - On the right, the two font-size buttons form a group of their own, outside that order.
  - Delete file stays at the far right.

### Known limitations
- **Layout shortcuts** stay `Ctrl+Alt+1`…`4`.
- **Insert Properties in Preview Only with the plain editor** (the fallback editor used when the default one can't start) still opens the source beside the preview, as before.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.1.8-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.1.8/notepad.md-v2.1.8-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `9E93D706CF13FDA88AFC86EC5F21D37F7119CA80934139C1624243990C192942`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
