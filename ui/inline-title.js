/* ---------- Inline title (Settings > Markdown > Show Inline Title) ----------
 * A large, editable title above Properties at the top of a Markdown preview, as in Obsidian. It is
 * not part of the document: it is outside every preview block (like the Properties section), so it
 * never reaches the text, the metadata, the Outline or the source mapping. It shows the file name
 * without a final .md / .markdown (an unsaved tab: its tab title). Editing it renames the file
 * through the same path as renaming a tab (renameDoc -> cmd_rename_file), keeping the extension;
 * an unsaved tab only gets a new tab title. A # Heading in the text never renames anything. */

const INLINE_TITLE_MAX = 200; // characters of the name without its extension
const INLINE_TITLE_RESERVED = /^(con|prn|aux|nul|com[0-9]|lpt[0-9])$/i;

/** The extension kept on rename: a final .md or .markdown ('' for anything else). */
function inlineTitleExt(name) {
  const m = /\.(md|markdown)$/i.exec(name);
  return m ? m[0] : '';
}

/** What the inline title shows for this tab. */
function inlineTitleText(doc) {
  const name = tabTitle(doc);
  if (!doc.path) return name;
  const ext = inlineTitleExt(name);
  return ext ? name.slice(0, name.length - ext.length) : name;
}

function hasControlChar(s) {
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 32 || c === 127) return true;
  }
  return false;
}

/**
 * Checks a typed title as a Windows file name (with the extension that will be kept). Returns an
 * error message, or '' when it is fine. Folders can't be named (no \ or /), so the file stays put.
 */
function inlineTitleProblem(stem, ext) {
  if (!stem) return 'The title can\'t be empty.';
  if (stem.length > INLINE_TITLE_MAX) return 'The title is too long (at most ' + INLINE_TITLE_MAX + ' characters).';
  if (hasControlChar(stem)) return 'The title can\'t contain control characters or line breaks.';
  if (/[\\/:*?"<>|]/.test(stem)) return 'A file name can\'t contain any of these characters:  \\ / : * ? " < > |';
  if (/^\.+$/.test(stem)) return 'A file name can\'t be only dots.';
  if (/[. ]$/.test(stem) && !ext) return 'A file name can\'t end with a dot or a space.';
  if (/ $/.test(stem)) return 'A file name can\'t end with a space before its extension.';
  const base = stem.split('.')[0].trim();
  if (INLINE_TITLE_RESERVED.test(base)) return '"' + base + '" is a name Windows keeps for itself.';
  return '';
}

/** The title element for the preview of doc, or null when the setting is off. */
function inlineTitleBox(doc) {
  if (!settings.inlineTitle) return null;
  const wrap = document.createElement('div');
  wrap.className = 'preview-inline-title';
  wrap.setAttribute('contenteditable', 'false');
  wrap.dataset.docId = doc.id;
  const input = document.createElement('input');
  input.type = 'text';
  input.className = 'preview-inline-title-input';
  input.spellcheck = false;
  input.maxLength = INLINE_TITLE_MAX + 20;
  input.setAttribute('aria-label', doc.path ? 'Title (edit to rename the file)' : 'Title (edit to rename the tab)');
  input.value = inlineTitleText(doc);
  wrap.appendChild(input);
  let busy = false;
  const revert = () => {
    input.value = inlineTitleText(doc);
  };
  const commit = async () => {
    if (busy) return;
    const stem = input.value.trim();
    if (stem === inlineTitleText(doc)) {
      input.value = stem;
      return;
    }
    const ext = doc.path ? inlineTitleExt(basename(doc.path)) : '';
    const problem = inlineTitleProblem(stem, ext);
    if (problem) {
      revert();
      await dialogApi.message(problem, { title: 'Rename', kind: 'warning' });
      return;
    }
    busy = true;
    let ok = false;
    try {
      ok = await renameDoc(doc, stem + ext);
    } finally {
      busy = false;
    }
    // Success or not, show the name the tab really has now (a failed rename keeps the old one).
    if (input.isConnected) input.value = inlineTitleText(doc);
    if (ok) {
      renderTabs();
      if (doc.id === activeId) updateStatusBar();
    }
  };
  input.addEventListener('keydown', (e) => {
    // Keep the preview's own editing keys (Enter, Backspace at the start...) away from the title.
    e.stopPropagation();
    if (e.key === 'Enter') {
      e.preventDefault();
      input.blur(); // commits
    } else if (e.key === 'Escape') {
      e.preventDefault();
      revert();
      input.blur();
    }
  });
  for (const t of ['beforeinput', 'input', 'paste', 'cut', 'drop', 'keyup', 'keypress']) input.addEventListener(t, (e) => e.stopPropagation());
  input.addEventListener('blur', () => {
    commit();
  });
  return wrap;
}

/**
 * Shows the tab's name as it is now (after a tab rename, Save As or a rename on disk), so both ways
 * of renaming show the same name. Never while the title itself is being typed in.
 */
function refreshInlineTitle() {
  const wrap = preview.querySelector(':scope > .preview-inline-title');
  const input = wrap && wrap.querySelector('input');
  if (!input || document.activeElement === input) return;
  const doc = docs.find((d) => String(d.id) === wrap.dataset.docId);
  if (!doc) return;
  const t = inlineTitleText(doc);
  if (input.value !== t) input.value = t;
}

/** Shows or hides the title in the current preview after the setting changes (no re-render). */
function syncInlineTitle() {
  const doc = typeof getActive === 'function' ? getActive() : null;
  const old = preview.querySelector(':scope > .preview-inline-title');
  if (old) old.remove();
  if (!doc || !settings.inlineTitle || !isMarkdownPreview(doc) || preview.dataset.cut) return;
  // An empty note: the full render adds the paragraph to type in (see renderPreview).
  if (pbActive(doc) && ![...preview.childNodes].some((n) => !pbIgnorable(n))) {
    renderPreview(doc);
    return;
  }
  const box = inlineTitleBox(doc);
  if (box) preview.prepend(box);
}
