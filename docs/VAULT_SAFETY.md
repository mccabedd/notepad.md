# Vault safety: moves, links and search

This page describes exactly what the Vault does when it moves or copies files, how it treats links,
and how far a search goes. It applies from notepad.md v2.1.3.

## Moving and copying

### On the same drive
A move is one Windows rename (`MoveFileEx` without "replace"). It is all-or-nothing: either the item
is in the new place under the new name, or nothing happened. An existing item is never replaced.

### To another drive
Windows can't rename across drives, so the Vault copies, checks, and only then removes the original:

1. **Scan and hold.** Every file and folder of what is being moved is opened and *held* until the end.
   Files are held so that no other program can write to, rename or delete them; folders so that they
   can't be renamed or deleted. If anything can't be opened this way, the move is refused before
   anything is written, with "Nothing was moved." This includes a file another program has open
   (for example a document open in Word).
2. **Refuse what can't be carried over exactly.** The move is refused up front (nothing is written) if
   the tree contains:
   - a link (junction, symbolic link, mount point), anywhere inside;
   - a file with more than one name (hard links), which a copy would split;
   - a file with an alternate data stream (such as Windows' "downloaded from the internet" marker),
     which the Vault can't check on the other drive;
   - an encrypted (EFS) file;
   - more than 50,000 items (use Explorer for something that big).
3. **Copy into a staging folder** next to the destination (named `.<name>.notepadmd-move-…`, which the
   Vault never shows). Everything is created exclusively, so nothing that already exists is touched.
   Empty folders are copied too. Read-only, hidden and system attributes are copied last.
4. **Verify** the staged copy against the held originals: the same names, the same kinds (file or
   folder, empty folders included), no links, the same attributes, and the same bytes in every file
   (compared in full, not by size or date).
5. **Check the original is unchanged.** Because the files were held, nobody could change their bytes.
   Something could still have been *added* to one of the folders; if the folder no longer lists exactly
   what was scanned, the staged copy is deleted and the move is refused ("Something in it changed
   while it was being moved. Nothing was moved").
6. **Put it in place** with one rename of the staging folder to the final name (never replacing
   anything). If the name was taken in the meantime, the staged copy is removed and you are asked
   again, as for any taken name.
7. **Remove the original,** deepest items first, each through the handle held since step 1.

If anything fails in steps 1 to 6, the staged copy is removed and the original is exactly as it was.

### Outcomes
A cross-drive move ends in one of three outcomes, and the app reports each one differently:

| Outcome | What is on disk | Open tabs, Recent files, bookmarks |
|---|---|---|
| **moved** | Only the new copy. | Follow to the new place. |
| **copied** | A complete, verified copy in the new place; the original could not be removed at all and is unchanged. | Stay on the original (it is still the real file). |
| **partial** | A complete, verified copy in the new place; part of the original could not be removed. | A tab follows only if its own file is gone from the old place; tabs whose files are still in the old place stay there. |

After **copied** or **partial** a dialog says so and how many items of the original are left, so
nothing is silently duplicated.

### Unsaved changes
Tabs with unsaved edits keep them in every outcome. A tab only switches to the new path when its old
file is gone; otherwise it stays on the original file, which is unchanged, so the unsaved text can still
be saved over the file it was opened from.

## Links (junctions, symbolic links, mount points)

The Vault never follows a link. The rule is enforced in the Rust back end, not just in the page:

- **Listing:** a link is shown as a row with a link badge and is never expanded. Asking the back end to
  list a link, or any folder reached through one, is refused.
- **Renaming, moving, copying, deleting:** every path is opened and its real path compared with the
  path it must have if no link were involved; any difference means a link is on the way, and the
  operation is refused.
- **Opening a file from the Vault** (see [Opening files](#opening-files-from-the-vault)) is checked the
  same way, on the very handle the text is then read from.
- **Moving a link** on the same drive moves the link itself. Across drives it is refused.
- **Copying a folder** that contains links leaves the links out and says how many.
- **Deleting a link** removes the link itself, through a handle opened on the link: what it points to is
  not touched.
- **Search** does not go through links and says how many it did not follow.
- **Bookmarks:** a link can't be bookmarked.

## Opening files from the Vault

The tree and the search results list what was on disk when they were drawn. A folder can be replaced
by a junction afterwards, so a row can name a path that now leads outside the Vault. Every Vault open
therefore goes through one back-end command, `cmd_vault_open_file`, which:

1. checks that the path is inside the Vault folder and, for a search result, inside the folder that
   search looked in (otherwise "That is not inside the folder that was searched.");
2. opens the file once and asks Windows for that handle's real path; if it differs from the path the
   file must have with no link involved, the open is refused with the link message. The handle denies
   delete sharing, so neither the file nor the folders above it can be renamed or replaced while it is
   held;
3. reads the text (at most 100 MB), its size and its time from that same handle. The path is not opened
   a second time.

Routes that use it: clicking a row, `Enter` in the tree, the tree menu's **Open in new tab** and **Open
to the left**, dragging a row into the editor, a new note or file, **Merge Files**, every search result
(click, `Enter`, line results, **Open in new tab** / **Open to the left** in the results menu) and
bookmarks that point inside the Vault. A tab that is already open for the path is switched to without
reading again. Encoding detection is the same as for any other file.

If the check fails, or the file has gone, the app says so ("That is a link … The Vault never follows links.", "It no longer exists.") and
nothing else changes: no tab opens and the current note is left as it was.

Not covered by this path, and unchanged: **File > Open**, files dropped from Explorer, Recent files,
files passed on the command line, and bookmarks that point outside the Vault. These open whatever the
user chose, through the ordinary reader. **Reload from disk** and **Save** of a tab that is already open
use the ordinary reader and writer too.

## Search

### Names and contents
- **Names** searches as you type (after a short pause).
- **Contents** searches only when you press `Enter` or click **Search**. Typing just shows "Press Enter
  to search inside the files".

### Limits (what keeps a search bounded)
| Limit | Value |
|---|---|
| Files and folders looked at in one search | 300,000 |
| Entries read from one folder | 20,000 |
| Results shown (names) | 500 |
| Files with matches shown (contents) | 300 |
| Matching lines shown per file | 5 (the total is still counted) |
| Largest file searched inside | 20 MB (bigger files still open normally) |
| Searches reading the disk at once | 2 (a new search stops the older ones first) |
| Text read by one property search | 512 MB in all |
| Time one property search runs | 60 seconds |

A very long line is searched in 64 KB pieces with an overlap, so one huge line never needs much memory,
and the columns reported are still exact.

### Complete or incomplete
When a search finishes, the status line says whether it was **complete**. If anything was left out it
says **Incomplete** and why, for example:

- stopped after looking at the most files and folders one search looks at;
- stopped at the most results one search shows;
- a folder had more entries than one listing reads;
- files bigger than 20 MB, or files that turned out not to be text;
- links not followed;
- names that aren't valid Unicode, or items Windows would not let it read.

"No matches" is only shown when the search was complete; otherwise it says "No matches in what was
searched".

### Property searches
A search with `key:value` filters (`tags:handbrake status:"in progress"`) looks at the properties
block at the top of saved `.md` / `.markdown` notes. What a search means is decided in one place, the
program itself (the page asks it and never parses a query on its own); the same rules for finding the
block are shared with the preview and checked by `tests/fixtures/frontmatter-contract.json`.

- **Only on Enter.** Typing a property search never starts it: the panel says what will be searched
  and waits for `Enter` or **Search**, in Names and Contents alike.
- **Syntax.** A filter is a key (a word starting with a letter, or quoted text) and a colon straight
  after it at the start of a word. The value is the rest of the word or quoted text; an empty value is
  `key:""`. All filters must match (AND), up to 16 of them, and the whole search may be at most 1,024
  characters. At most one phrase goes with them.
- **Plain text stays plain.** A search with no filters is the same literal search as before. A fully
  quoted search, or `\:`, searches for a colon as text; drive paths, URLs and `12:30` are never filters.
- **Refused, not guessed.** `tags:` with no value, `TODO: fix` (a space after the colon), `""`, too
  many filters or a search that is too long is not run; the panel says why and how to write it.
- **Matching.** A value matches the whole value or one whole item of a list, ignoring case (Unicode
  lower case, no locale). Values are compared as written: dates and numbers are not converted. A missing
  key, a key with no value (or `null` / `~`) and an empty list never match.
- **What is read.** Saved Markdown notes only: other files, folders, links and unsaved tabs are not
  looked at. A `---` block that is never closed is not a properties block.
- **Unreadable properties.** Nested maps, anchors, aliases, duplicate keys and similar make a note's
  properties invalid. Such notes are counted, the first one is named, and the search is reported
  incomplete; their properties are never searched as raw text.
- **Contents.** The phrase is searched only in the text below the properties, and the line numbers
  are the file's own.
- **Bounded.** Besides the usual limits, one property search reads at most 512 MB of text and runs at
  most 60 seconds; reaching either stops it and the status line says so.
- **Status line (v2.1.9).** A property search shows a short summary (`3 notes found · 48 scanned`).
  When anything was left out, a second line starts **Partial results** and names each gap from the
  search's own counts (`Partial results · 24 links skipped · 10 unreadable`); opening it shows the
  full reasons, including the first unreadable note's path. With no second line, every note in
  scope was checked. Only the display changed: the search and its limits are as above.

### Results in tabs with unsaved edits
Contents search reads the files on disk. If you open a result in a tab with unsaved edits that moved
the text, the app says that the result describes the saved file.

### Keyboard
From the search box, `↓` moves into the results; `↑` / `↓`, `Home` / `End`, `Page Up` / `Page Down`
move through them; `Enter` opens the selected file or line; `Esc` (or `↑` at the top) goes back to
the search box. The results are a list box for screen readers.

### Windows I/O limits
- Search cancellation is checked between files and between pieces of a file. A single read that Windows
  is slow to answer (a sleeping network drive, say) is not interrupted, but its result is thrown away
  and the next search starts at once.
- Folders on network drives are listed by Windows' own calls; how quickly they answer depends on the
  network, not the app.
- A move between a local drive and a network share (SMB) is always a cross-drive move: Windows will
  not rename across them, so the copy, verify and remove steps above are used, in both directions.
  `tests/test-vaultsmb.ps1` checks this against a real share.

## Tests
- Rust unit tests (`cd src-tauri; cargo test`) cover staging, verification, abort paths, outcomes,
  links and search limits.
- `tests/test-vaultsafety.ps1` drives the real app against disposable folders (one on a second fixed
  drive). Checks named **REAL** use failures Windows gives on demand (a file held open by another
  program); checks named **SIMULATED** use test-only fault hooks that work only when the app is
  started with `NOTEPADMD_TEST_HOOKS=1`, and are refused otherwise.
- `tests/test-vaultopen.ps1` lists a disposable Vault, then replaces one of its folders with a real
  junction to a folder outside, and opens the stale row and search results by every route: each is
  refused, the current note stays as it was, and no text from outside appears. It also checks normal
  opens (Markdown, .txt, .json, .ini, UTF-16), tab reuse, line navigation, search-folder scope and stale
  results.
