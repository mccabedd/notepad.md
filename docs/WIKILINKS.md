# Wiki links

From v2.1.6 a `[[wiki link]]` in the Markdown preview can be clicked (or focused with Tab and
followed with Enter or Space) to open a note in your **Vault** folder.

| Link | What happens |
|---|---|
| `[[Plan]]` | Opens `Plan.md` (or `Plan.markdown`): first next to the current note, then anywhere in the Vault. |
| `[[Plan\|My plan]]` | Shows "My plan"; opens Plan. |
| `[[Projects/Plan]]` | A path from the Vault folder (then from the current note's folder). |
| `[[Plan#Steps]]` | Opens Plan at the heading "Steps" (case, accents and extra spaces are ignored). |
| `[[#Steps]]` | Goes to the heading in this note. |
| `[[Plan#^block]]` | Opens Plan; block links are not supported and you are told so. |

- **Two or more notes with the same name**: a list asks which one. Escape cancels.
- **No such note**: a dialog says so and offers *Copy target*. Nothing is created.
- **Vault too big, or folders unreadable**: you are told the search was incomplete, not that the note is missing.
- A link is never followed out of the Vault: `..`, absolute paths, drive letters, UNC and device
  paths, URLs, `./` paths, alternate data streams and Windows device names are refused, and so is any
  folder or file in the Vault that is a symbolic link, junction or other reparse point.
- Following a link never changes the note it is in.
- Escaped (`\[[x]]`), inline code, fenced code and embeds (`![[x]]`) stay plain text.
- Exported HTML and printouts show wiki links as plain labels.
- In the cut-down preview of a very large file, wiki links are plain labels.

## How it is protected

The preview marks each link the parser made with a random per-render token, which the sanitizer
keeps. After sanitizing, only spans carrying a valid token become links; the token is removed and
the target kept in memory. HTML in a note that imitates a link stays an inert label.

Resolution and reading happen in the Rust side (`cmd_vault_resolve_wikilink`,
`cmd_vault_open_note`), through the same checked Vault handle as Vault search: every path component
is opened without following reparse points, and the file opened is re-checked to be the one
resolved.
