# notepad.md

*Formerly called NotePad-MD (up to v1.2.0). The app, its exe and this repository were renamed to notepad.md to keep the name unique; settings, sessions and file-type registrations carry over.*

A Notepad-like desktop app for viewing and editing Markdown, text, BBCode and code/config files, with a live, directly-editable Markdown preview.

Built with [Tauri](https://tauri.app) (Rust backend + the OS's built-in WebView2 — no bundled Chromium), so the whole app is a single ~4 MB executable instead of the 250–300 MB a Chromium-bundling framework would produce.

## Features

### Files and tabs
- New / Open / Save / Save As / **Save All** (`Ctrl+Alt+S`) / Delete File via the File menu; Open accepts several files at once. Files can also be **dragged onto the window** or passed on the command line. Files up to 100 MB open; files over 5 MB (big logs) open in Edit Only without spell checking. Files over about 300,000 characters (up to 4 MB) are coloured in the background: the text shows plainly while you type and the colours return a moment after you pause. Above 4 MB the editor shows plain text. Typing in multi-megabyte files is slow (a limit of the browser's text box).
- **Recent Files** (File menu) lists the last 10 files you opened or saved; **Reopen Closed Tab** (`Ctrl+Shift+T`) brings back tabs you closed, including any unsaved text.
- **Files changed by other programs** — notepad.md notices when an open file is changed, deleted or moved outside it. A tab without unsaved edits simply reloads; one with unsaved edits shows a bar asking whether to reload or keep your version. Save never silently overwrites a file someone else changed: it asks first. **File > Reload from Disk** re-reads a file on demand.
- **Follow File (Tail)** (View menu) — for log files: new lines appear as the file grows, and the view stays at the end. The status bar shows *Following*; click it to stop.
- **Print** (`Ctrl+P`), **Export as PDF** and **Export as HTML** (File menu) — the rendered Markdown / BBCode (or coloured code) on a clean white page. Exported HTML is a single file with its styles built in.
- **Session restore** — closing the app never prompts; every open tab, including unsaved edits, untitled documents, pins, bookmarks, per-tab view and font size, comes back on the next launch. Files on disk only change when you save. (Can be turned off in Settings; closing then offers to save unsaved changes: Yes, No or Cancel.) Closing a tab with unsaved changes asks the same: Yes saves, No closes it without saving, Cancel keeps it open.
- **Remembered state** — window size/position, theme, toolbar, menu bar, sidebar, status bar, line numbers, word wrap, spelling, the find bar / Advanced pane (filters, options, height) and all Settings survive a restart. Everything is kept in `%APPDATA%\com.notepadmd.app\session.json`, including the text of unsaved tabs (there are no separate temp files). `instance.json` next to it lets a second launch find the running window.
- **Tabs** — always shown. Unsaved tabs show a `*` before the name; the active tab has a red bar along its top. `Ctrl+Tab` / `Ctrl+Shift+Tab` cycle, `Ctrl+W` or middle-click closes, double-click the empty tab bar for a new document. When there are many tabs, the mouse wheel steps through them exactly like the ‹ › buttons.
- **Drag tabs** to rearrange them (pinned tabs stay together at the left). The order is remembered.
- **Rename a tab** by double-clicking its name: an untitled tab just gets the new name; a saved file is renamed on disk (in the same folder; it won't overwrite another file).
- **One window** — opening a file while notepad.md is already running (double-click, *Open with*, command line) opens it as a tab in the running window instead of starting a second copy.
- New documents are numbered: a new tab takes the lowest free number (*Untitled*, *Untitled 2*, …). Empty untitled tabs are kept across restarts too.
- **New tab** — the little **+** tab after the last tab (always there, even when the tabs scroll), `Ctrl+N`, or double-click the empty part of the tab bar. The caret is already in the new tab (in the editor, or in the preview in Preview Only), so you can start typing straight away.
- **Tab right-click menu** — Save, Save As, Save All, Reload from Disk, Pin/Unpin, Close, Close Others / Close All (both keep pinned tabs), Reopen Closed Tab, Copy Full Path.
- **Pinned tabs** — pin icon on the tab; pinned tabs stay at the left.
- **Responsive with bigger files** — the editor's colours are redrawn line by line, so only the lines you change are redone; previews of medium files update after a short pause in typing; switching back to a tab reuses its preview when the text hasn't changed. In big files (logs), Find highlights every hit too.
- Files keep their encoding (UTF-8, UTF-8 BOM, UTF-16, ANSI / Windows-1252) and line endings (CRLF/LF) when saved. ANSI files show smart quotes, € and accents correctly; if you type something ANSI can't store (e.g. Japanese), the file is saved as UTF-8 instead and the status bar tells you.
- **Safe saving** — a save writes to a temporary file next to the document and then swaps it in, so a crash, full disk or locked file never leaves a half-written document. It never writes straight over the original: in a folder that doesn't allow new files (which the temporary file needs), the save is refused, the file is left as it was, and you can use Save As instead. (The swap itself is a single step; whether the new contents survive a sudden power cut also depends on the disk.) If another program changed the file since you opened it (even a moment before saving), you're asked before it is overwritten.
- **Safe preview** — HTML inside a Markdown document is shown, but anything that could run code or load another page (scripts, frames, forms, `onclick`-style attributes, `javascript:` links) is left out. It stays in your Markdown source, even when you edit in the preview. Text pasted into the preview goes through the same filter. The app's security policy also stops any script from running, as a second line of defence.

### Vault (a folder of notes)
- The button at the top left of the window opens a side panel with two tabs, **Vault** and **Outline**. Its **✕** hides it. `Ctrl+Shift+J` (View > Vault) opens it on the Vault, closes it when the Vault is showing, and switches to the Vault when the Outline is showing. Drag its right edge to resize it (the editor always keeps at least 300 px); double-click the edge to go back to 240 px. The width is remembered, even when a narrow window shows the panel narrower for a while.
- **Choose Vault Folder** picks the folder; it is remembered, along with the folders you opened. It is an ordinary folder: notepad.md adds no hidden files, index or settings to it. Folders are read only when you open them, so a big folder opens quickly. If the folder can't be reached (a network drive, say), the panel offers Retry, Change Folder and Disable.
- Click a file to open it (or switch to its tab). Keys: arrows, `Home` / `End`, `Enter`, `F2` rename, `Delete`. **Refresh** (⟳) shows changes made by other programs.
- **Search** at the top: **Names** filters files and folders as you type, inside closed folders too, ignoring case. **Contents** (press `Enter`) lists each file with its matching lines highlighted; click a line to open the file there. Binary files and files over 20 MB are skipped. Every search has fixed limits (how many files and folders it looks at, how many results it shows), and when one is reached, or links or unreadable items were left out, the status line says **Incomplete** and why; "No matches" means a complete search found nothing. From the search box, `↓` moves into the results (arrows, `Home` / `End`, `Page Up` / `Page Down`, `Enter` to open, `Esc` back to the box). `Esc` in the box clears the search.
- **Property search**: `tags:handbrake status:"in progress"` finds saved Markdown notes whose properties block (the `---` block at the top) has those values. Every filter has to match; a value matches the whole value or one whole item of a list, ignoring case. At most one phrase can go with the filters: in **Names** it must be in the file name, in **Contents** it is searched in the note's text below the properties (with the file's real line numbers). Property searches run only when you press `Enter`. To search for a colon as plain text, quote the whole search (`"tags: handbrake"`) or write `\:`; drive paths (`C:\notes`), URLs and times (`12:30`) are plain text already. A search like `TODO: fix` (a space after the colon) is not run: the panel says how to write it either way. Notes with properties the app can't read are counted and named in the status line, never searched as raw text. Details: [docs/VAULT_SAFETY.md](docs/VAULT_SAFETY.md#property-searches).
- **File menu** (right-click): Open in new tab, Open to the right, Make a copy, Move file to..., Bookmark, Merge entire file with... (adds one file to the end of the other in the editor; nothing is saved until you save), Copy path (absolute, relative to the Vault, or just the name), Show in system explorer, Rename, Delete.
- **Folder menu**: New note, New folder, Make a copy, Move folder to..., Search in folder, Bookmark, Copy path, Show in system explorer, Rename, Delete.
- **Drag and drop**: a file or folder onto a folder moves it there; a file onto the editor opens it; files from Explorer onto a Vault folder are copied into it.
- **Safety**: nothing is ever overwritten (if a name is taken you can keep both, as "name copy", or cancel); open tabs follow renamed and moved files and keep unsaved text; deleting goes to the Recycle Bin (on drives without one, such as network shares, you're asked before anything is deleted for good); a file with unsaved changes is never closed without asking. Links (junctions, symbolic links) are shown with a link badge and never followed: the program itself refuses to list, open, copy or search through one, and deleting one removes only the link. File names are always shown as plain text.
- **Moves to another drive** are copied to a hidden staging folder, checked byte for byte, put in place with one rename, and only then is the original removed. Anything that can't be carried over exactly (a file another program has open, a link inside the folder, hard links, alternate data streams, encrypted files) stops the move before anything is written. If the original can't be removed afterwards, you're told whether it was **copied** (two complete copies) or moved **in part**, and open tabs only follow files that really moved. Details: [docs/VAULT_SAFETY.md](docs/VAULT_SAFETY.md).
- **Bookmarks** for files and folders (up to 200) are listed under the tree and follow renames and moves; one whose file was removed by another program is shown as missing.

### Views
- **Keeping your place** — switching between Edit, Preview and split view shows the same part of the document, and the caret moves to the matching place (in rendered Markdown: the same paragraph, heading, list or table, and the same words where they can be found). Scrolling without moving the caret counts too: the view you were looking at is what stays.
- **Synchronised scrolling** in split view (Settings > General, on by default): scrolling either side, or moving the caret, brings the other side to the same content (matched paragraph by paragraph for Markdown, not by percentage).
- **Links in the preview** — hovering a link shows its full address, with buttons to open or copy it. A URL pasted into the preview becomes a link straight away. Links you have opened from notepad.md show in purple (remembered between sessions; File > Recent Files > Clear Recent Files forgets them). In dark mode links are a brighter blue.
- **Per-tab layout** — Edit Only, Preview Only, Edit Left/Preview Right, Preview Left/Edit Right (`Ctrl+Alt+1`…`4`, View menu, or the right-hand **sidebar** icons). Drag the divider to resize the split.
- **Per-tab preview mode / language** — the `MD` / `BB` button in the sidebar flips a tab between a Markdown and a BBCode preview (`Ctrl+Alt+M` / `Ctrl+Alt+B`, or View > Preview as…). **View > Language** lists every language (the current one is ticked): pick one to colour the tab that way — e.g. type HTML into a new tab and choose *HTML* — or go back to *Auto-detect from File Name*. Clicking the language in the status bar does the same. Choosing a code language while in Preview Only switches the tab to Edit Only. The choice is remembered per tab.
- **Recognised files** — besides Markdown, text and BBCode: XML, HTML, CSS, JSON, JSON with Comments, JSON5, JSON Lines (`.jsonl`, `.ndjson`), YAML, TOML, SQL, diff/patch; shell scripts (`.sh`, `.bash`, `.zsh`, `.ksh`, `.fish`), PowerShell, batch, Python, JavaScript, PHP, Perl, Ruby, AWK and sed; INI and `.properties`, `.env`, systemd units (`.service`, `.timer`, `.socket`, `.mount`, `.target`, `.network`, `.netdev`, `.link`), `.desktop`, `.editorconfig`, Docker Compose, Dockerfiles, Makefiles, NGINX, Apache `.htaccess`, HCL / Terraform (`.tf`, `.tfvars`, `.hcl`); certificates and keys (`.pem`, `.crt`, `.cer`, `.csr`, `.pub`, `.asc`, shown as text and never imported); Java, Groovy, C, C++, C#; logs. Files are also recognised by name: `Dockerfile`, `Dockerfile.*`, `Containerfile`, `Makefile`, `GNUmakefile`, `Jenkinsfile`, `Vagrantfile`, `Gemfile`, `Pipfile`, `.env` and `.env.*`, `.bashrc`, `.bash_profile`, `.profile`, `.zshrc`, `.gitignore`, `.gitattributes`, `.gitmodules`, `.dockerignore`, `.htaccess`, `.htpasswd`, `requirements.txt`, `CMakeLists.txt`, `compose.yaml` / `docker-compose.yml` (and `compose.*.yaml` / `docker-compose.*.yml`), `nginx.conf` and `.conf` files in an `nginx` folder. **View > Language** groups them (Web and Data, Scripts, Configuration, Programming, Certificates and Keys).
- **Per-tab font size** — `Ctrl`+mouse wheel, `Ctrl++` / `Ctrl+-`, `Ctrl+0` to reset (or click the % in the status bar).
- **Overtype** — press `Insert` to type over the text after the cursor instead of pushing it along; the cursor becomes an underscore and the status bar shows *Overtype* (click it, or press `Insert` again, to go back). It never types over the end of a line.
- **Word wrap** on/off (`Alt+Z`, View menu).
- Show/hide the **menu bar** (View menu; while it is hidden, tap `Alt` to show it until you pick a command), **sidebar** (`Ctrl+Shift+E`), **toolbar** (`Ctrl+T`) and **status bar** (View menu).
- Light / dark theme (`Ctrl+Shift+D`) or follow Windows.
- The **View** menu shows a tick next to whatever is on (toolbar, outline, word wrap, line numbers, follow file, current layout, preview mode, spelling, dark theme). Menus: File, Edit, View, Search, About.
- Line numbers (`Ctrl+Shift+L`) beside the editor (not the preview); they stay beside their line when word wrap folds a long line, and the column is exactly as wide as the biggest line number (narrow in short files, wider for 5- and 6-digit numbers). Click a number to select that line. Numbers stay beside their lines with word wrap on even in files too big for colouring (where each line wraps is worked out from the editor's font and width).
- **Bookmark margin** to the right of the line numbers: click it to bookmark a line (or click the dot to remove it), Shift+click another line to do the same to every line in between, right-click it to choose Green, Orange or Red. The colour you choose is used for the next clicks and for `Ctrl+F2`. Bookmarks show in the same colours in the editor, the margin and the Advanced pane, whichever way they were made.
- **Show Hidden Characters** (`Ctrl+Shift+H`, View menu): dots for spaces, arrows for tabs, a red tint on spaces and tabs at the end of a line, each line's ending (CRLF or LF), a BOM marker, and a red marker with the code for characters you can't normally see (zero-width spaces, control characters); look-alike spaces such as the no-break space get an orange dot. Switching it on also reports in the status bar what the file contains, e.g. `1 × zero-width space (U+200B, first: line 4)`.
- **Outline** (`Ctrl+Shift+O`, View menu) — the Outline tab of the left panel (shared with the Vault), listing the headings of a Markdown document; click one to jump to it. It follows your typing and highlights the section you are in.
- **Go to Line** (`Ctrl+G`, Edit menu).

### Editing
- Edit directly in the rendered Markdown preview — changes sync back to the Markdown source, and vice versa. Only the part you edit changes in the source; the rest of the file keeps its exact bytes. An edit that can't be matched to the source exactly isn't written (you get a message and **Edit in Source**). In notes with front matter, control characters or `[[wiki links]]`, tables, code blocks, HTML and nested lists or quotes are edited in the source (double-click them). A note over 1 MB, or one the preview can't match to its source, has a read-only preview with an **Edit Source** button.
- Every new line in the source is a new line in the preview, so a list of links or log lines isn't run together. The other way round too: `Enter` in a preview paragraph is one new line in the source, and `Enter` twice leaves a blank line (a new paragraph). Several blank lines in a row show as one gap in the preview, as Markdown does. Plain links stay plain links when the preview is edited.
- **Tab key** inserts a tab in the editor; with several lines selected, `Tab` / `Shift+Tab` indent / outdent them. In a preview list, `Tab` / `Shift+Tab` nest / un-nest the item. Lists are written as `- item` (no growing indents).
- **Indent guides** — faint vertical lines at each indent step in the editor.
- **Bold / italic** — `Ctrl+B` / `Ctrl+I` (or Edit menu) wrap the selection in `**…**` / `_…_` (BBCode: `[b]…[/b]` / `[i]…[/i]`); press again to remove. They also work in the preview.
- **BBCode tabs** — the preview can be typed into like a Markdown preview, and what you type is written back as BBCode. The toolbar writes BBCode in the editor (`[b]`, `[i]`, `[u]`, `[s]`, `[h1]`–`[h3]`, `[list]`/`[list=1]` with `[*]`, `[table]`, `[code]`, `[img]`, `[indent]`), and its tooltips show the tags; buttons BBCode has no tag for (checklist, H4) are greyed out.
- **Auto-closing brackets and quotes** — typing `(`, `[`, `{`, `"`, `'` or `` ` `` adds the closing one; typing it again steps over it, and `Backspace` removes both. With text selected, it wraps the selection (in Markdown also `*`, `_`, `~`). Apostrophes (*don't*) are left alone. Can be turned off in Settings.
- **Links in the editor** are underlined; double-click (or `Ctrl`+click) opens them in your browser. Right-clicking a link adds Open link in new window, Save link as and Copy link to the top of the normal right-click menu.
- **Translate** — right-click in the editor > **Translate** > **Translate to English** (or the language set in Settings > Translate) or **Choose Language...** (133 languages). The selection is translated, or the whole document when nothing is selected, in place (`Ctrl+Z` undoes it), keeping line breaks and indentation. The toolbar's **Translate to English** button translates every line of the document that isn't English and leaves the English lines exactly as they are. Also in the spelling menu (right-click on an underlined word), handy for text in another language. The text is sent to Google: by default to the free Google Translate service (no key; unofficial, so Google may limit it), or to Google Cloud Translation with your own API key (Settings > Translate; stored encrypted for your Windows account), which charges per character beyond its free monthly allowance; with a key, notepad.md asks before sending more than 20,000 characters.
- **Text cursor** — Line, Block or Underscore, and your own colours for the cursor and the selection (Settings > Editor).
- **Code blocks in the preview** — `Arrow Down` at the end, or `Enter` on an empty last line, takes you out of the block (there is always a line below it to click into).
- **Tables in the preview** — right-click a cell: add row above/below, add column left/right, move row up/down, move column left/right, align column (left/center/right), delete row/column/table. `Tab` / `Shift+Tab` move between cells (Tab in the last cell adds a row), `Enter` moves down.
- **Syntax colouring** for XML, HTML, CSS, YAML, JSON, INI, TOML, Python, JavaScript, Java, C, C#, C++, PowerShell (`.ps1`), MS-DOS batch (`.bat` / `.cmd`), PHP, Markdown, **BBCode** (`.bbcode` / `.bb`) and **log files**. A file named `log.txt` (any upper/lower case) opens as a Log File: error/fail words in red, warnings amber, info blue, debug grey, success words green, plus timestamps, `[thread]` tags, `key=value` names, paths, numbers, IDs and stack-trace lines. Other `.txt` files stay plain text; any tab can be switched to Log File from View > Language. Code files show a read-only coloured view in the preview pane; BBCode shows a formatted, read-only preview (bold/italic/underline, links, images, quotes, lists, colours, sizes, code, tables, spoilers).
- **Spell checking** in English (UK) or English (US) in the editor and preview; right-click a red-underlined word for suggestions, *Add to dictionary* or *Ignore*. `F7` toggles it; click the language in the status bar to switch. Plain text and Markdown are checked at any size; log files only with **Settings > Spelling > Spell-check log files** (off by default).
- **Toolbar** (off by default) with undo/redo, headings, bold/italic/strike/underline, copy/cut/paste, table, code block, checklist, bullet and numbered lists, Insert Properties, decrease / increase indent, font size, Translate to English, Find, Advanced Find (the magnifying glass with a +), delete file.
- **Insert Properties** (toolbar, Markdown tabs) — adds a Properties block (YAML front matter) at the top of the document from the names in **Settings > Properties** (by default `type: ""`, `status: ""`, `tags: []`) and puts the cursor in the first value. It is one edit (`Ctrl+Z` removes it) and only the new lines are added: the rest of the file keeps its exact bytes, encoding and line endings. If the document already has Properties, or starts with something that might be the start of them (an unfinished block, a lone `---`), nothing is changed and the editor shows the top of the file. Values are always left empty: nothing (such as a date) is filled in for you.
- **Insert image** (toolbar) — pick a picture and it's added as `![name](path)`, relative to the document when it has been saved (spaces become `%20`), otherwise as a full path. Local images show in the preview; editing in the preview keeps the path as written.
- Code blocks in the preview have a hover copy button: after a click it shows a green tick and a "Code Copied" message for 2 seconds; `http(s)` links open in your browser.

### Find, Advanced find and bookmarks
- **Find bar at the bottom** (`Ctrl+F`): the Find box, the match count (*2 of 26*), ↑ / ↓ (`Shift+F3` / `F3`), Clear, Match case / Whole word / Regex / In selection, the Replace box, Replace, Replace All, Bookmark All, and an **Advanced** checkbox (`Ctrl+Shift+F`). All matches are highlighted in the editor and preview. The toolbar's Find and Advanced Find buttons show them and, clicked again, hide them.
  - **Clear** empties the Find box.
  - **Aa** (Match case), **ab** (Whole word) and **.\*** (Regular expression) are the same settings as the Advanced pane's checkboxes.
  - **In selection**: select text in the editor, then click it. Find and Replace All then work only inside that text, until you click it again.
  - **▾** in the Find and Replace boxes lists your last 20 searches and replacements, remembered between sessions.
  - **Bookmark All** bookmarks every line with a match, in the current bookmark colour.
  - **Each tab has its own find bar**: opening Find or Advanced Find in one tab doesn't show it in the others, and each tab keeps its own Find, Replace, Hide, From and To text. Match case, Whole word, Regex, Wildcard, the pane's size and the recent searches are shared.
- **Advanced pane** — a resizable list of lines, modelled on the Noxturnal Monitoring Tool's Timeline:
  - Filters: **Find** (comma-separated terms, any of them), **Hide** (comma-separated terms to exclude), **From / To** (line numbers like `120` / `#120`, or times like `14:30`, `2024-10-14 14:30:05`, `20241014`; inclusive to the precision typed; lines without a timestamp inherit the previous one), Match case, Whole word, Regex, **Wildcard** (`*` stands for any characters within a line, e.g. `error*timeout`; Regex and Wildcard are either/or), and *This tab* / *All open tabs*. The filters are on the first line (Show, Find, Hide, From, To, Layout) and the options on the second (Readable time, Match case, Whole word, Regex, Wildcard, In, Add Bookmarks, Bookmarks ◀ ▶).
  - Columns: Line #, Time (detected timestamps), File (all-tabs mode), Text — each column is as wide as its longest text, and the Text column as wide as its longest line, so the list scrolls sideways rather than cutting lines short. Click a header to sort, drag a header edge to set a width of your own (kept until you double-click the edge, which fits the column to its text again).
  - Click a row to jump to that line; double-click a **Time** cell to copy the time, or a **Text** cell to copy the line's text (double-click the line number, or press `Enter`, to start editing there); `Shift`/`Ctrl`+click and arrow keys select.
  - Right-click menu: Bookmark (Green / Orange / Red, remove, clear all in file), Remove from the list, Copy cell / lines / line numbers / table, Show from here, Show up to here, Filter by (show only / hide rows containing this), Go to line, Select all.
  - Keys: `Ctrl+Shift+B` bookmark / remove bookmark, `Delete` remove from list, `Ctrl+C` / `Ctrl+Shift+C` copy lines / line numbers, `Ctrl+A` select all.
  - **Add Bookmarks** checkbox always lists bookmarked lines; the **◀ / ▶** buttons beside *Bookmarks* move between blocks of bookmarked lines; **Reset** clears filters and brings back removed rows; **side by side** (two panes, beside Reset) moves Advanced Find into its own window and puts the two windows side by side, the editor on the left half of the screen and Advanced Find on the right (click it again, or put Advanced Find back, and the windows return to where they were); the **pop-out** button (between side by side and Maximize) moves Advanced Find into its own window, and the same button in that window puts it back (closing the window does too); **Maximize** (one square, as on a window's title bar) makes the list fill the window and **Restore** (two squares) gives the editor its space back; **✕** closes the pane.
  - Replace All in Advanced mode only changes the listed lines.
  - **Log view** for `.log` files and `.txt` files with "log" or "logs" as a word of the name (`server-logs.txt`, `App Log.txt`, `syslog.txt`; not `blog.txt`, `catalogue.txt` or `login.txt`, which open as text), laid out like the Noxturnal Monitoring Tool's LOG.TXT tab: a summary of the entries by level; **Show: Choose levels** (All levels, Errors, Warnings, Info, Debug, Events or Trace, Other / unparsed, Review prompts, Bookmarks); **Readable time**, which shows every logged time the same way (`20261029T100158`, `Dec  4 08:14:02`, `04/Dec/2026:08:01:12 +0000` and `12/4/2026 8:00:01 AM` all as `yyyy-MM-dd HH:mm:ss`); and the columns Line #, Time (as logged), Level, Source, Review flag and Original log line.
  - **Log layouts:** the log view works out how a log is laid out from its first few hundred lines, and the summary says what it found; **Layout** changes it for that tab (Auto, Recording Log, Application Log, Syslog, Web Server Access Log, JSON Lines, IIS / W3C Extended Log, CSV, Other). It reads recording logs (`20261029T100158 sys:info …`, `CODE;20261029T100158;event …`); application logs (`<time> [thread] LEVEL logger - message`, as log4j and logback write them); syslog (`<3>`-style priorities, or words such as *error* and *warning*); web server access logs and IIS / W3C logs (the HTTP status: 5xx is an error, 4xx a warning); JSON lines (the `level`, `logger` and time fields, including numeric levels and times); and CSV exports with a Level column, such as Event Viewer's. Any other log: a level word near the time stamp. Lines that carry on an entry (stack traces, multi-line messages) belong to it: they share its level, so *Errors* lists an error with its stack trace. Dates such as `03/04/2026` are read day first unless the file shows otherwise (a month over 12, or AM/PM times). Examples of each layout are in `samples\logs`.
  - **Columns of each layout:** besides Level and Source, each layout's own fields get columns: Host and PID for syslog; Method, URL, Status and Bytes for web access logs (Client, User, Referrer, User agent and more can be ticked); Thread for application logs; the `#Fields` of IIS logs; the keys that most JSON lines have; the other columns of a CSV export. Right-click the column headings to show or hide any of them, or to show only the message in the last column; each layout remembers its choice. Click a heading to sort (numbers in order, empty values last). Right-click a cell and choose **Filter by** to list only the rows with that value (*Status = "500"*) or to hide them; the filters show above the list, ✕ removes one, and **Clear filters** removes them all. Stack-trace lines stay with their entry. The list scrolls sideways when the columns don't fit.
  - **Your own layouts:** **Layout > New layout…** opens a dialog with the first lines of the tab and a first guess at a pattern such as `{time} [{thread}] {level} {source} - {message}`. `{time}`, `{level}`, `{source}` and `{message}` fill those columns, any other `{name}` becomes a column, and `{*}` skips text; a regular expression in slashes with named groups also works. You can also give a time format (`dd.MM.yyyy HH:mm:ss`, `yyyyMMdd'T'HHmmss`, `epoch`…), the words the log uses for its levels (`E=error, W=warning`), whether lines that don't fit belong to the entry above, and file names the layout is for (`*_device.log`). A preview shows how the lines are read as you type. Your layouts are listed under Layout, are tried by Auto, and are kept with the settings; **Export / Import** saves them to a file to share.
- **Bookmarks in the editor** — click the margin beside a line number, or `Ctrl+F2` to toggle, `F2` / `Shift+F2` next / previous. **Search > Bookmark** also has Clear All Bookmarks, Bookmark Colour, Cut / Copy Bookmarked Lines, Paste to (Replace) Bookmarked Lines, Remove Bookmarked Lines, Remove Non-Bookmarked Lines and Inverse Bookmarks (each change is one undo step). Bookmarks follow their text when lines are inserted or deleted above them, and are saved with the session.

### Settings (`Ctrl+,` or File > Settings)
Four pages: **General**, **File Types**, **Syntax Validation** and **Properties** (the last one used is reopened; arrow keys switch pages). **Properties** lists the property names Insert Properties adds, in order (up to 6; each starts with a letter, then letters, digits, `-` or `_`, at most 64; upper case becomes lower case; no name twice). Names can be added, renamed, removed and moved up or down with the keyboard; a list with a problem is explained in place and the last valid list keeps being used. An empty list turns the toolbar button off. **Reset this page** brings back the defaults; the list is exported and imported with the other settings, and a settings file with an invalid list is refused as a whole. General has:
Theme; use the Windows accent colour (on by default; links, selected items and buttons follow your Windows colour); reopen tabs on start; menu bar / toolbar / sidebar / status bar; outline panel; tab header font size; line numbers; word wrap; auto-close brackets and quotes; tab width; editor font, size, style (regular/bold/italic), text colour and background; preview font, size, style, text colour and background ("Use theme" returns a colour to the light/dark theme); default new tab format (Markdown or Plain Text; Plain Text tabs show their text exactly as written, also in Preview); synchronise Edit/Preview scrolling; default view for new tabs (each tab can still be zoomed with Ctrl+wheel; Ctrl+0 goes back to the editor and preview sizes); spell checking and language; Reset to defaults.

- **Import / Export** — save all settings (plus your spelling dictionary) to a `.json` file and load them on another PC. Importing merges the dictionary.
- **Edit in notepad.md** — a checkbox adds *Edit in notepad.md* (with the app's icon) to Explorer's right-click menu for every file (per user, no admin needed). On Windows 11 it's under *Show more options* / Shift+right-click, because the new compact menu only lists packaged (Store/MSIX) apps.
- **File Types page** — one box per supported extension (three columns, alphabetical down each column), plus **All / None** (which also shows when only some are ticked). Ticking a box adds notepad.md to that extension's Windows "Open with" list straight away; unticking removes it (per user, no admin needed). The boxes always show what Windows really has, including changes made elsewhere and registrations by another copy of the app. If another copy that still exists owns them, ticking a box asks first, because every ticked type would then open this copy. Registering never changes a default app: scripts such as `.bat`, `.cmd`, `.ps1` still run when double-clicked. Names such as `Dockerfile` are recognised when opened but are not Windows extensions, so they are not listed. After moving or replacing the exe, **Use this copy** points the existing registrations at the copy you are running. Windows only lets you pick the *default* app yourself, so **Open Windows Default Apps** takes you there (or right-click a file > Open with > Choose another app > notepad.md > Always).

### Syntax validation (Settings > Syntax Validation)
- **Full syntax checks**: JSON (strict), JSON with Comments, JSON5, JSON Lines, YAML, TOML, XML (well-formedness) and JavaScript (with the acorn parser).
- **File format checks**: Docker Compose (after the YAML itself: unknown settings with a "did you mean", port and volume syntax, `restart` values, `depends_on` services, networks and named volumes that are not defined; reported separately from YAML errors), Dockerfile (unknown instructions with a suggested fix, FROM first, exec form that is not valid JSON, unfinished here-documents), `.env` (NAME=value lines, spaces round `=`, trailing spaces in a value, invisible characters, CRLF line endings, duplicates, unclosed quotes), systemd units, INI and desktop entries.
- **Structure checks** (brackets, quotes, strings, comments, here-documents and block keywords; *not* full syntax checks, and labelled as such): Python (also indentation, the way Python's own tokenizer checks it), shell scripts (if/fi, case/esac, do/done, quotes, `$( )`, here-documents), PowerShell, CSS (missing colons and semicolons as warnings), NGINX (blocks and the `;` after each directive), HCL / Terraform and Apache `.htaccess` sections.
- Checks run while you type, after a short pause, in the background. Files are only read: nothing is run, imported or fetched (no DTDs or external entities).
- **Shows** a red (error) or amber (warning) marker beside the line number, next to any bookmark, a wavy underline, and a count in the status bar. Point at a marker or underline (or press `F8` / `Shift+F8` for the next / previous problem) for an explanation with the line and column, e.g. *Line 6, Column 6 — YAML syntax error: The indentation of this line does not fit the keys around it*.
- **Suggested fixes** for clear-cut cases only (a missing or trailing comma in JSON, an unquoted key, single quotes, `True`/`False`/`None`, an unclosed string or bracket, a bad backslash). Nothing changes until you click **Apply fix**; it is one undo step, and it is refused if the text has changed since the check. YAML indentation is never changed for you.
- **Large files**: up to 1 MB checked automatically; 1–5 MB only with *Also check files from 1 MB to 5 MB*; larger files only with **Search > Check Syntax Now**.
- Other languages (HTML, PHP, SQL, C, Java...) are coloured but not checked: the status bar says *No syntax check*. JSON stops at the first error it cannot safely step over; YAML, TOML, XML, JavaScript and the structure checks report the first error.

### Moving from NotePad-MD (v1.2.0 and earlier) to notepad.md
Updates from NotePad-MD don't reach the renamed app, so replace the exe once by hand:
1. Close NotePad-MD (File > Exit) and check in Task Manager that no `notepad-md` process is left.
2. Back up `%APPDATA%m.notepadmd.app` (your tabs, unsaved text and settings live there; notepad.md keeps using this same folder).
3. Put `notepad.md.exe` where you keep the app. Keep the old exe for now (rename it, e.g. `notepad-md.exe.bak`), in case you need to go back. Never run the old and new apps at the same time.
4. Start `notepad.md.exe`: your tabs, unsaved text, bookmarks and settings should all be there.
5. Open **Settings > File Types**. If it says the registrations open another copy, click **Use this copy**: the ticked file types and the *Edit in notepad.md* Explorer item then open the new exe, and entries left by copies that no longer exist are removed. Default apps are not changed.
6. Once everything works, delete the old exe, and click **Use this copy** again if it is offered (it also tidies up the old exe's entry).

To go back: close notepad.md, put the old exe back, start it, and click **Use this copy** in its own Settings (the app data folder is shared, so nothing else needs restoring).

### About and updates
**About > About notepad.md** shows the version, the GitHub link and the author, plus **Check for Updates**. It asks GitHub for the latest release of `mccabedd/notepad.md` (afresh each time; drafts, prereleases and versions that aren't plain `vX.Y.Z` are ignored). If it's newer and has the Windows download `notepad.md-vX.Y.Z-win-x64.exe` with a size and GitHub's SHA-256 checksum, it shows all of the release notes (as plain text, in a box that scrolls) and asks first; a newer release without such a download is reported with a link to its page instead. After you agree, it looks the release up again and stops if anything changed (version, file, size or checksum). It then downloads that `.exe` and checks it: a valid program, the expected size, and the SHA-256 checksum. Finally it swaps it in for the running exe, restarts, and reopens every tab. If the app sits in a folder you can't write to, it says so and leaves the download in `%TEMP%\notepadmd-update`. If the PC loses power at the exact moment the exe is being swapped (a few milliseconds), you may find `notepad.md.old` and `notepad.md.exe.download` but no `notepad.md.exe`: rename `notepad.md.old` back to `notepad.md.exe` and start it (your tabs are safe in the app data folder), then update again.

notepad.md also checks by itself, a few seconds after each start and then 24 hours after the latest check, whether that was automatic or **Check for Updates**, and whether it worked or not (until v2.1.6 a failed check was retried after an hour; now it waits the full 24 hours). Nothing about updates is remembered across restarts, so each start asks again. If the PC was asleep past the 24 hours, it checks once shortly after waking; a clock that is set back can't hold checks off. When a newer version exists, a yellow bar under the tabs says *An update is available. Click here to download and restart.* Clicking it checks GitHub again, then opens the same release-notes box as Check for Updates; **✕** hides the bar until a later check finds the update again. If GitHub can't be reached, nothing is shown and the bar is hidden. **About > Check for Updates** always checks straight away and says why if it couldn't.

To publish an update: bump `version` in `src-tauri/Cargo.toml` and `src-tauri/tauri.conf.json`, build, create a GitHub release tagged `vX.Y.Z`, and attach the `.exe`.

## Prerequisites (build only)

Running the built `.exe` needs nothing extra on a modern Windows install (WebView2 ships with Windows 10/11). To build it yourself you need:

- [Rust](https://rustup.rs) (stable, MSVC toolchain)
- MSVC Build Tools (via Visual Studio Build Tools or Visual Studio, "Desktop development with C++")

## Build and run

```bash
powershell -ExecutionPolicy Bypass -File build.ps1
```

The resulting executable is `src-tauri\target\release\notepad.md.exe` — a single standalone file, no installer or extra DLLs required. (Cargo itself builds `notepad-md.exe`: a program built by Cargo cannot have a dot in its name, so `build.ps1` copies it to `notepad.md.exe`. `build.ps1 -Release` also makes the release download, `notepad.md-vX.Y.Z-win-x64.exe`, and prints its SHA-256.)

For development with faster incremental builds (unoptimized, includes debug info):

```bash
cd src-tauri
cargo run
```

## Project layout

- `ui/` — static frontend loaded into the native WebView (no build step):
  - `renderer.js` — documents, tabs, layouts, spelling, session, shortcuts (and the colour layer of the previous editor)
  - `editor-codemirror.js` — the editor (CodeMirror 6): colours, find hits, bookmarks, spelling, links and the line-number margins, drawn for the lines in view
  - `editor-facade.js` — lets the rest of the app use the editor as if it were a plain text box (and picks the editor)
  - `find.js` — bottom find bar, Advanced pane, bookmarks
  - `vault.js` — the Vault panel: folder tree, search, file and folder menus, drag and drop, Vault bookmarks
  - `settings.js` — Settings dialog, word wrap / sidebar / menu bar / status bar
  - `table.js` — table editing in the preview
  - `bbcode.js` — BBCode grammar and preview renderer
  - `config-grammars.js` — colouring for Dockerfile, NGINX, Apache, HCL / Terraform, `.env`, ignore files and PEM
  - `validate.js` / `validate-worker.js` — syntax validation (markers, explanations, fixes / the checks themselves, off the UI thread)
  - `validate-more.js` — the JavaScript, structure and file-format checks (loaded by the worker)
  - `bbcode-edit.js` — typing in the BBCode preview (turned back into BBCode) and the BBCode toolbar
  - `preview-links.js` — pasting into the preview (links, sanitised HTML) and the link box on hover
  - `position-sync.js` — the source-to-preview mapping behind synchronised scrolling and keeping your place when switching view
  - `sanitize.js` — cleans HTML in documents with DOMPurify before the preview, printouts and HTML exports show it (plus the app's own rules, and the round trip of removed HTML when editing the preview)
  - `spell-worker.js` — spellchecker (runs off the UI thread)
- `ui/vendor/` — third-party libraries (see below)
- `src-tauri/` — Rust backend (`linkmenu.rs` adds the link items to the editor's right-click menu): `main.rs` (window/menu setup, file commands, session storage, menu-bar visibility), `fileio.rs` (encoding detection incl. Windows-1252, crash-safe saving) `system.rs` (file-type registration, self-update via Windows' built-in `curl.exe` / `certutil`: only from this repository's GitHub releases, and only when the download matches the SHA-256 GitHub publishes for it), `instance.rs` (single instance, local images for the preview) and `vault.rs` (the Vault's listing, search, create, rename, copy, move and delete: never overwrites, never follows links, deletes to the Recycle Bin)

## Tests

- Rust unit tests (encoding, saving, registration in a throwaway registry key, updater checks): `cd src-tauri` then `cargo test`.
- App tests drive the real exe through WebView2's DevTools port: `powershell -ExecutionPolicy Bypass -File tests\run-all.ps1` (build the release exe first). They work in `%TEMP%\notepadmd-tests` (or `NOTEPADMD_TEST_DIR`) with their own session, WebView2 profile and registry key, so your real settings, documents and file associations are never touched. `tests\bench.ps1 -Exe <path>` measures startup, typing, rendering and saving.
- On GitHub, every push is built and checked on a clean Windows machine (vendored-file hashes, JavaScript syntax, Clippy, Rust tests, `cargo audit`), and the built `.exe` is kept with its SHA-256 (`.github/workflows/ci.yml`; the app suites can be started from the Actions tab). `tests\check-vendor.ps1` checks the vendored libraries locally.
- `tests\test-security.ps1` throws a corpus of known HTML attacks (script injection, parser tricks, hostile links, DOM clobbering) at the preview, and checks the editable preview's round trip, HTML export and BBCode.

## Known limitations

- **Very large files.** Typing, scrolling, Go to Line and switching tabs stay quick up to the 100 MB limit: the editor (CodeMirror 6) only lays out and draws the lines in view. Measured on one PC (Intel Core Ultra 5, 32 GB): a key appears in about 20 ms in a 25 MB log. Files over 5 MB open in Edit Only; colours cover files up to 16 MB; the preview of a document over 4 MB shows its first 4 MB, read-only, with a note (the editor has the whole file). A big file still takes a fair amount of memory: about 1.4 GB for a 10 MB log.
- **Pictures from the web in a document are loaded when it is previewed** (as in a browser), so whoever hosts a picture can see that it was opened.
- **Windows only** (10 and 11, 64-bit). The release `.exe` is not code-signed, so Windows SmartScreen may warn the first time it is run.

### Checking a download

Each release lists the SHA-256 of its `.exe`. To check yours, run this in PowerShell and compare:

```powershell
Get-FileHash .\notepad.md-vX.Y.Z-win-x64.exe -Algorithm SHA256
```

Security problems: see [SECURITY.md](SECURITY.md).

## Licence

notepad.md is released under the [MIT licence](LICENSE). The bundled third-party components keep their own licences; their full texts are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Third-party components

- [marked](https://github.com/markedjs/marked) (MIT) — Markdown rendering
- [Turndown](https://github.com/mixmark-io/turndown) + turndown-plugin-gfm (MIT) — HTML → Markdown
- [highlight.js](https://highlightjs.org) 11.9.0 (BSD-3-Clause) — syntax colouring
- [Typo.js](https://github.com/cfinke/Typo.js) 1.2.4 (BSD-3-Clause) — Hunspell-compatible spellchecker
- [js-yaml](https://github.com/nodeca/js-yaml) 5.5.0 (MIT) — YAML syntax checking
- [smol-toml](https://github.com/squirrelchat/smol-toml) 1.9.1 (BSD-3-Clause) — TOML syntax checking
- [acorn](https://github.com/acornjs/acorn) 8.19.0 (MIT) — JavaScript syntax checking
- [DOMPurify](https://github.com/cure53/DOMPurify) 3.4.18 (Apache-2.0) — cleaning HTML in documents
- [CodeMirror 6](https://codemirror.net) (MIT) with its Lezer, style-mod, w3c-keyname, crelt and find-cluster-break packages — the text editor (setting the environment variable `NOTEPADMD_EDITOR=textarea` starts the previous, simpler editor instead)
- en-GB / en-US Hunspell dictionaries from [SCOWL / wordlist.sourceforge.net](http://wordlist.sourceforge.net), via the `dictionary-en` and `dictionary-en-gb` packages (permissive SCOWL licence)

## Project status and support

notepad.md was created and reviewed with AI assistance.

Its source code was written for this project and does not copy source code from other applications. The third-party components it bundles are used under their own licences (listed above), and its icons and artwork were drawn for this project.

The repository and release files are provided **as is**.

Issues and pull requests are not actively monitored, so individual troubleshooting and support cannot be guaranteed.

Forks and adaptations are welcome. If you reuse the project, please keep the attribution or otherwise acknowledge the original project.

## Acknowledgements

Thanks to Notepad++ and Obsidian for the inspiration.
