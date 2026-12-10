# GitHub Release — v2.2.3

| Field | Value |
|---|---|
| **Tag** | `v2.2.3` |
| **Target** | `main` |
| **Release title** | `notepad.md v2.2.3` |
| **Binary to attach** | `notepad.md-v2.2.3-win-x64.exe` |
| **Set as the latest release** | ✔ |

Everything below the line is the release description. If you attach a file built on another PC, its SHA-256 differs: put that file's own value in the Download section.

---

## notepad.md v2.2.3

If you have v1.3.0 or later, open **About → About notepad.md → Check for Updates** to install this one. It reopens with all your tabs.

### New: AI Assistant (optional, off by default)
- **Your own provider and key**: OpenAI, Anthropic, Google Gemini (chat only) or an OpenAI-compatible endpoint (chat only). Turn it on in **Settings → AI Assistant**. While it is off, nothing is sent anywhere.
- **Keys stay on this PC**, encrypted for your Windows account. They are never shown again and never in settings files or Import / Export.
- **You choose what is sent**: the current document, the selection, open tabs or chosen Vault files. The context picker lists it before you send.
- **Proposed changes**: with **Allow edits** on, ask for a change to an attached tab or a new note. You approve each change, and an applied change can be undone. The assistant never saves, deletes or renames files, runs commands or changes settings.
- **Web search** (OpenAI and Anthropic): per message, off by default. Only that message is sent, without your documents or earlier messages. Sources are shown as links.
- **Usage and cost**: the last request, today and this month, estimated by notepad.md on this PC. An unknown cost is shown as unknown, never as $0. Enter your own prices if you prefer.
- **Monthly spending limit** (off by default): notepad.md stops sending requests once its own estimate for the month would pass it. It is not a cap on your provider account. When it isn't clear whether the provider charged for a request (a server error, a timeout or a broken connection), the actual cost is shown as unknown and the amount reserved for it counts toward the limit.
- **Chat history**: kept in the app's data folder for as long as you choose, or not at all.

### Also in this version
- **Text typed in the preview keeps its backslashes and underscores.** A path such as `Computer\HKEY_CURRENT_USER\Software` used to be written to the Markdown as `Computer\\HKEY\_CURRENT\_USER\\Software`. Escapes are now added only where Markdown would otherwise read the text differently, for example `_word_` or `*word*`; a network path such as `\\server\share` gets one extra backslash. Notes already saved with the extra backslashes are not changed.
- Test-only fault hooks are no longer compiled into release builds.

### Known limitations
- Remaining credit can't be shown: providers don't report it to an API key. **Open billing page** opens your provider's page.
- Web search is available for OpenAI and Anthropic only. Google Gemini and OpenAI-compatible endpoints are chat only.
- Cost figures are estimates for notepad.md only. Requests made elsewhere with the same key aren't counted.
- A hidden folder that is renamed or moved shows again; hide it again under its new name.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.2.3-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.2.3/notepad.md-v2.2.3-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `(set from the release build)`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
