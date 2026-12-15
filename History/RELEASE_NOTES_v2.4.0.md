# GitHub Release — v2.4.0

| Field | Value |
|---|---|
| **Tag** | `v2.4.0` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.4.0` |
| **Binary to attach** | `notepad.md-v2.4.0-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.4.0

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### AI Assistant: context without choosing it
- **Automatic** is the new default context. It attaches only what your message names: the selected text, the current document, open tabs, or notes found in your Vault when you ask about them (for example *What do my notes say about "budget"?*). **Show** still lists exactly what will be sent, and nothing is sent that you haven't been able to see.
- **One paperclip menu** above the message box replaces the context list and the Vault search controls. Use it to choose the context yourself for one message, or to remove an attachment.
- **Vault search from your message.** Quoted phrases, names, file names, tags and properties are found by a local search. If it is unclear what to look for, you are asked. A search that runs out of time sends only what it found, marked partial; **Retry** searches again and **Stop** ends it.

### AI Assistant: memory (optional, off by default)
- **Use memory** (Settings → AI Assistant) sends what a Markdown file you choose says about you: its **Core** section and up to three other sections that match the message (each at most 2 KB). The file stays where it is, inside or outside your Vault.
- **You stay in control of the file.** notepad.md never changes it on its own. Ask from the file's own tab ("remember that …", "remove … from my memory file") with **Allow edits** on and **Allow changes for this message**: the change is proposed for your review, **Apply** puts it in the tab, and only saving the tab writes it.
- **Not sent with a web search.** For one message you can tick **Use a memory excerpt with this search**: the one part that best matches (never the Core section, never the whole file) is shown first, and goes only if you choose **Allow for this message**. Any change asks again.
- What memory sends goes to your AI provider: keep passwords, keys and other secrets out of the file.

### AI Assistant: shared balance (optional)
- By default each PC keeps its own estimated balance. If several notepad.md installations use the same provider account, they can now share one estimate through a folder you choose (Settings → AI Assistant → Shared balance), for example a folder your sync tool keeps on each PC.
- Each request adds a small record to the folder: an amount, a time and random IDs, with no key, prompt, model, document or file name. Records are never edited or replaced. Records that can't be written yet wait on this PC and are published later.
- **Add top-up**, **Set balance** and **Start new account** correct the estimate. It is marked *may be incomplete*, with the reason, when records are missing, unreadable or conflicting. It is information only and never blocks a request.

### Toolbar and shortcuts
- **Open File** button at the left of the toolbar (the same picker as Ctrl+O).
- **Ctrl+Shift+I** opens the AI Assistant panel while the AI Assistant is turned on. Opening it sends nothing. **Ctrl+Shift+J** still opens the Vault.
- **About → Help → Keyboard shortcuts** now lists every shortcut by area, including the Vault and AI Assistant panels.

### Known limitations
- Automatic context and the Vault search use local rules tuned for English. When they are unsure they ask; you can always choose the context yourself with the paperclip.
- Memory uses one file of up to 256 KB. Only the saved file is read: save your changes first.
- The shared balance counts only linked notepad.md installations. Other apps, the provider's website and unlinked PCs aren't included. A PC sees what has reached the folder; it can't tell whether the other PCs have received the records yet. **Start new account** waits until the account it replaced can be read completely from the folder.
- API balances and costs remain estimates (see v2.3.0).

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.4.0-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.4.0/notepad.md-v2.4.0-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `D36AD8B2C576A098980A48A246AB1155BF3E11FEB1B5FC717A136B7FA584DEF8`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
