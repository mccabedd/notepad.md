# GitHub Release — v2.3.0

| Field | Value |
|---|---|
| **Tag** | `v2.3.0` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.3.0` |
| **Binary to attach** | `notepad.md-v2.3.0-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.3.0

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

v2.2.3 was never published; everything planned for it is included here.

### New: AI Assistant (optional, off by default)
- **Your own provider and key**: OpenAI, Anthropic, Google Gemini or an OpenAI-compatible endpoint. Turn it on in **Settings → AI Assistant**, enter your key, test the connection (it lists the models and never generates text) and pick a model or type its ID. While it is off, nothing is sent anywhere.
- **Keys stay on this PC**, encrypted for your Windows account. They are never shown again, never put on a command line, and never in settings files, history, logs or Import / Export.
- **You choose what is sent**: nothing, the current document, open tabs, Vault files you choose, or a Vault search. **Show** lists exactly what will be sent before you send it. The context you saw is the context that is sent: if it changed since, you are asked to check it and send again.
- **Selected text**: text you select in the editor or the preview is kept as the selection while you move to the message box and type. With **Include selected text only**, only that text is sent. A click in the document, an edit, another tab or a context change clears it; it never falls back to the whole document.
- **Proposed changes**: with **Allow edits** on and **Edit** chosen for a message, the assistant can propose changes to an attached tab or a new note. You **Apply** or **Reject** each one (unless you turn off **Ask before applying changes**). An applied change is an ordinary, unsaved editor change that **Undo** reverses. A change to text you edited after it was proposed is refused, never forced. The assistant never saves, deletes or renames files, runs commands or changes settings.
- **Web search** (OpenAI and Anthropic, models whose search tools support it): allow it in Settings, then turn on the **Web** button. It works with the context None, Current document or selected text only, and is paused with open tabs or Vault context and while **Edit** is on. Only your message, that context and recent earlier messages that used the same context are sent (at most 16 and 8 KB); your custom instructions are not. Sources open in your browser. The provider may charge for each search.
- **Conversation**: replies can be copied, and the latest one regenerated; **Chat font size** (10–20 px) in Settings. Your messages no longer list their sources (the context preview still does). History is kept on this PC for as long as you choose, or not at all.
- **Usage, cost and API balances**: the last request, today and this month, estimated by notepad.md from the usage the provider reports and built-in prices (with the date they were checked) or prices you enter. An unknown cost is shown as unknown, never as $0. You can enter your **available API balance** for each provider; the status bar then shows the **estimated** remaining balance. It is information only: it **never blocks a request**, counts only notepad.md's requests on this PC, and isn't your provider's actual balance.

### Vault
- **Hide File** (right-click a file) hides one file by its full path, like Hide Folder does for folders. **Show Hidden Folders** shows hidden files too, dimmed. Settings → General → Vault lists them, with **Unhide**. Hidden files are left out of the AI Assistant's Vault search; a file you choose for the AI yourself is still sent, labelled hidden. Nothing on disk, in Git or in GitHub Sync changes.

### Fixes
- **Google Cloud Translation key** (Settings → Translate): removing the key now says so when the file can't be deleted (for example while another program has it open), instead of reporting success while the key stayed saved and kept being used. Saving a new key now replaces the old one in a single step: if the save fails, the previous key is kept whole and the message says so.
- **Text typed in the preview keeps its backslashes and underscores.** A path such as `Computer\HKEY_CURRENT_USER\Software` used to be written to the Markdown as `Computer\\HKEY\_CURRENT\_USER\\Software`. Escapes are now added only where Markdown would otherwise read the text differently. Notes already saved with the extra backslashes are not changed.
- **Security**: `curl.exe` and `certutil.exe` are always started from Windows' own System32 folder. Helper processes (curl for the AI Assistant, git for GitHub Sync) end when their task is stopped or the app closes. Test-only hooks that change or delete files are not compiled into release builds.

### Known limitations
- **API balances and costs are estimates.** Other apps, other PCs and the provider's console aren't counted, and prices can change. Requests whose cost is unknown aren't deducted, so the estimate can be higher than your real balance; it is then marked as possibly incomplete. Providers don't tell an API key how much credit is left: **Open billing page** opens your provider's page.
- Web search is available for OpenAI and Anthropic only, on models their search tools support. Google Gemini and OpenAI-compatible endpoints are chat only, and costs aren't estimated for OpenAI-compatible endpoints.
- A prepared context expires after 10 minutes, and changing the provider or model makes it stale: you are asked to review it and send again.
- Proposed changes from an earlier conversation, reopened from history, can't be applied.
- A hidden file or folder that is renamed or moved shows again; hide it again under its new name.
- The AI Assistant needs Windows' built-in curl (7.67.0 or later, included in current Windows 10 and 11) and an internet connection.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.3.0-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.3.0/notepad.md-v2.3.0-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `1E2A4161EBFC5B255C4B51B7D46B918F772B4FA1489C69CC93E779625E2A0445`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
