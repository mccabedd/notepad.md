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
- **Your own provider and key**: OpenAI, Anthropic, Google Gemini (chat only) or an OpenAI-compatible endpoint (chat only). Turn it on in **Settings → AI Assistant**, enter your key, test the connection and pick a model from the provider's list (or type a model ID). While it is off, nothing is sent anywhere.
- **Keys stay on this PC**, encrypted for your Windows account. They are never shown again, never put on a command line, and never in settings files, history, logs or Import / Export.
- **You choose what is sent**: nothing, the selection, the current document, open tabs, Vault files you choose, or a Vault search. The exact text is shown before you send. References in a reply open the source they came from.
- **Proposed changes**: with **Allow edits** on and **Edit** chosen for a message, the assistant can propose changes to an open tab or a Vault file you chose by name, or a new unsaved note. Search results never become editable. With **Ask before applying changes** on (the default) you review each change and **Apply** or **Reject** it; with it off, changes to those same chosen documents are applied without asking. An applied change is an ordinary, unsaved editor change that **Undo** reverses. A change is refused if the document changed after it was proposed, or while GitHub Sync is running. The assistant never saves, deletes or renames files, runs commands or changes settings.
- **Web search** (OpenAI and Anthropic, models that support it): turn it on in Settings, then choose **Web** for a message. Only that message is sent, without your documents, earlier messages or custom instructions. Sources open in your normal browser.
- **Usage and cost**: the last request, today and this month, estimated by notepad.md from the usage the provider reports and built-in prices checked on 2026-12-10 (or your own prices). An unknown cost is shown as unknown, never as $0.
- **Monthly spending limit** (off by default): notepad.md refuses a request when its own estimate for the month could pass the limit. A request reserves its highest possible cost before it is sent. When it isn't clear whether the provider charged (any error code other than a Google Gemini 4xx refusal, which Google documents as not billed, or a server error, a timeout, a broken connection or a stopped reply), the actual cost is shown as unknown and the reserved amount keeps counting toward the limit. While the limit is on, web search is sent only when its cost has a documented upper bound (OpenAI gpt-4o-mini and gpt-4.1-mini), and requests are refused while this month has requests of unknown cost. **Reset figures** asks first and starts a new accounting period. Prices you enter replace a model's rates but not the provider's billing rules.
- **Chat history**: kept on this PC in the app's data folder for as long as you choose, or not at all. It keeps which sources were used, not their text.

### Also in this version
- **Text typed in the preview keeps its backslashes and underscores.** A path such as `Computer\HKEY_CURRENT_USER\Software` used to be written to the Markdown as `Computer\\HKEY\_CURRENT\_USER\\Software`. Escapes are now added only where Markdown would otherwise read the text differently, for example `_word_` or `*word*`; a network path such as `\\server\share` gets one extra backslash. Notes already saved with the extra backslashes are not changed.
- **Security**: `curl.exe` and `certutil.exe` are always started from Windows' own System32 folder. Helper processes (curl for the AI Assistant, git for GitHub Sync) end when their task is stopped or the app closes.
- Test-only hooks that change or delete files are no longer compiled into release builds.

### Known limitations
- **The spending limit is notepad.md's own estimate, not your provider's bill or a cap on your account.** Prices can change and other apps using the same key aren't counted. Because providers other than Google don't document whether a refused request is billed, a refused key or a rate limit from them keeps its reservation, so the limit may be reached sooner than your bill. With the limit on, web search with Anthropic and with OpenAI models other than gpt-4o-mini and gpt-4.1-mini is refused, because its cost can't be bounded in advance; regular chat is unaffected.
- Remaining credit can't be shown: providers don't report it to an API key. **Open billing page** opens your provider's page.
- Web search is available for OpenAI and Anthropic only. Google Gemini and OpenAI-compatible endpoints are chat only.
- The AI Assistant needs Windows' built-in curl (version 7.67.0 or later, included in current Windows 10 and 11) and an internet connection.
- A hidden folder that is renamed or moved shows again; hide it again under its new name.
- GitHub Sync doesn't combine changes made on both sides. When the folder and GitHub have both changed, bring GitHub's changes in with Git yourself, then sync.

The notes for each version are in the [History folder](https://github.com/mccabedd/notepad.md/tree/main/History).

### Download
**[notepad.md-v2.2.3-win-x64.exe](https://github.com/mccabedd/notepad.md/releases/download/v2.2.3/notepad.md-v2.2.3-win-x64.exe)** is portable: download it, save it as `notepad.md.exe` and run it. It needs Windows 10 or 11 (64-bit).

- **SHA-256:** `137956A92F473C6AF337A3BAC762171649C7E86D2D40BB2FC8D44C2F34C5B9D8`

### Licence
notepad.md is open source under the [MIT licence](https://github.com/mccabedd/notepad.md/blob/main/LICENSE). Bundled components keep their own licences: see [THIRD_PARTY_NOTICES.md](https://github.com/mccabedd/notepad.md/blob/main/THIRD_PARTY_NOTICES.md).
