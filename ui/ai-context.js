/* ---------- AI Assistant: document context and sources (Stage 3) ----------
 * What the composer attaches to a message, chosen in the picker above it (None by default):
 *
 * - Current document / Open tabs: a snapshot of the editor text as it is now, saved or not
 *   (labelled "unsaved" when it differs from the file).
 * - v2.3.0 Stage C (REF-17/18): with Current document, a selection in it is marked inside the
 *   document sent (not sent twice); "Include selected text only" sends just the selected text.
 *   The selection is captured with its document, position and the document's text at that moment
 *   (in Edit, Preview or Split), so moving to the chat box keeps it. If the selection goes, can't
 *   be placed exactly, or the document changes or closes, it is dropped: selected text only then
 *   waits for a new selection (or for the box to be cleared), never sending the whole document.
 * - Chosen Vault files: files picked with "Add file..." or the Vault's "Attach to AI chat". The Rust
 *   side reads them (checked against the Vault folder: no links, nothing outside it) and keeps the
 *   text under an opaque reference; the page only ever sends the reference back.
 * - Vault search: the Vault's own search, run separately (it can't stop the Vault panel's search,
 *   and that can't stop it), leaving out hidden folders and dot folders; the top 8 files are
 *   attached as excerpts around the matching lines.
 *
 * The preview shows exactly what will be sent (cmd_ai_context_prepare applies the limits); Send
 * sends that and nothing else: if the context changed since it was shown, the preview is updated
 * and the message waits for another Send.
 *
 * Replies cite sources as [S1]. A citation becomes a button only when that label was attached to
 * this message; it opens the source in the main editor after the Rust side checks it again
 * (same Vault, same file, still inside it). Nothing is ever rendered as markup from a document,
 * and nothing here can change a document.
 */

const AC_CTX_PREVIEW_MS = 250;
const AC_CTX_MAX_CHARS = 32768; // per editor snapshot sent for preparing (more than a source can hold)
// v2.4.2 (NMD-241-03): an Open Tabs question scans every open tab's current text (up to these
// limits; past them the scan is partial and the framing says so); only the best matches go.
const AC_CTX_SCAN_TABS = 64;
const AC_CTX_SCAN_CHARS = 1048576;
const AC_CTX_SCAN_TOTAL = 8388608;
const AC_CTX_MAX_TABS = 16;
const AC_CTX_MAX_FILES = 8;
const AC_CTX_LIMIT = 64 * 1024;

const acCtx = {
  mode: 'none', // the picker: auto (Automatic), none, document, tabs, vaultFiles, vaultSearch
  base: 'auto', // Settings' default context: auto, none or selection
  manual: false, // v2.4.0: the picker was set for the draft being written (a grant of that draft)
  draft: null, // { id, conv, removed: Set of "kind:ref", presented: the composition shown }
  files: [], // Found (chosen Vault files)
  // Results belong to one draft, message revision and Vault folder (Codex re-review 2, 4, 5).
  // Stage 2: done, the search for that revision finished (outcome: how, from the backend);
  // auto, Automatic ran it for the message's derived query.
  search: { gen: 0, running: false, query: '', byName: false, found: [], note: '', draft: '', ask: '', root: '', done: false, outcome: '', auto: false },
  vtimer: 0,
  root: '', // vkey of the Vault folder the files and results came from
  comp: null, // the Composition shown
  shownKey: '', // the items behind it
  shownItems: [],
  note: '',
  timer: 0,
  seq: 0,
  // The selection last made in a document: its tab, text, UTF-16 position in the document text
  // (-1 when it can't be placed exactly), and the document text it was made in.
  sel: { doc: null, text: '', start: -1, end: -1, content: null },
  // Corrective 013: after an explicit clear the editor's selection is not read again (held) until
  // a new one is made; heldAt keeps, per document, the selection that was forgotten.
  held: false,
  heldAt: {},
  selOnly: false, // Current document: Include selected text only
  open: false,
  wired: false,
  last: null, // { convId, items, scope, prep, comp } of the last message sent (Regenerate reuses it)
  prep: '', // corrective A2: the backend's sealed handle for the preview shown
  prepAt: 0,
};

/** Corrective A2: a preparation is good only for the conversation, provider and model it was made
 *  for; any change makes the shown preview stale, so it is prepared (and shown) again. */
function acCtxFor() {
  const conv = typeof aiChat !== 'undefined' && aiChat.conv ? aiChat.conv.id : '';
  const cfg = (typeof aiChat !== 'undefined' && aiChat.config) || {};
  // 018: hiding or unhiding a Vault item also makes a shown preview stale.
  return { conv, provider: cfg.provider || '', model: typeof acModel === 'function' ? acModel() : '', hid: acCtx.hiddenGen || 0 };
}

/** Corrective 018: what is hidden in the Vault changed. A Vault search (running or shown) is run
 *  again so it leaves the newly hidden files out, and a shown preview is prepared again. */
function acCtxHiddenChanged() {
  acCtx.hiddenGen = (acCtx.hiddenGen || 0) + 1;
  if (typeof aiChat === 'undefined' || !aiChat.on) return;
  const q = acCtx.search;
  if (q.query && acCtx.draft && q.draft === acCtx.draft.id && (q.running || q.done)) {
    if (q.running) invoke('cmd_ai_context_cancel', { gen: q.gen }).catch(() => {});
    q.gen++;
    q.running = false;
    q.found = [];
    acCtxSearch(q.query, q.auto, q.byName);
    return;
  }
  acCtxSchedule();
}

/** The composition as shown, without its handle: what a re-preparation must reproduce. */
function acCtxCompKey(c) {
  if (!c) return '';
  const o = Object.assign({}, c);
  delete o.prep;
  delete o.over; // CTX-09: about the message's length, not what is attached
  return JSON.stringify(o);
}
/* ---------- v2.4.0 Stage 1: what a message asks for, and the grants of one draft ----------
 * With Automatic (Settings' default) the message itself names what is attached, resolved here,
 * locally and deterministically, before anything is prepared: a general question attaches nothing;
 * "the selected text", "this document", "my open tabs", "my Vault" attach only that. A mention
 * inside quotes or code, a negated one ("don't use my document") and an incidental one ("how do I
 * save my document?") attach nothing. "Summarize this" means the selection when there is one, a
 * follow-up to the conversation when there is none (the earlier replies carry it; no source is
 * read again), and otherwise asks which. Selected text with no valid selection, or a Vault
 * question with no checked search results, holds the message: nothing is sent.
 *
 * A context chosen in the picker overrides Automatic, for the draft being written only. Choosing
 * it, removing a source (✕) and No context are grants of that draft: they last while it is retried
 * and end when it is sent, or abandoned (another or a new conversation, the assistant off). Each
 * draft has its own id, which the backend binds into the preparation's seal.
 */

const AC_CTX_BASES = ['auto', 'none', 'selection'];
const AC_CTX_CHANGED = 'The attached context changed since it was shown. Check it, then press Send again.';
const AC_ALIAS_OVER = "This message is too long for the model's limit once its keyword is expanded. Nothing was sent. Shorten the message or the alias's instruction.";
const AC_ALIAS_UNPREPARED = 'The message could not be prepared. Nothing was sent.';
const AC_CTX_OVER = "This message and its attached context are too long for the model's limit. Nothing was sent. Remove an attachment or shorten the message.";

// Clause boundaries: a negation never reaches past one.
const AC_I_SPLIT = /[.;!?\n]+|,\s*(?=(?:just|only|but|instead|rather|then|and then|use|focus)\b)|\b(?:but|however|instead)\b/;
// Not negations: "not just the selection, the whole document".
const AC_I_NOTNEG = /\b(?:not|don't|do not) (?:just|only|merely|simply)\b/g;
const AC_I_NEG = /\b(?:don't|dont|do not|doesn't|does not|never|without|no need to|not|ignore|exclude|excluding|except|leave out|skip|instead of|rather than|no)\b/;
const AC_I_ACT = /\b(?:summari[sz]e|summary|tl;?dr|explain|review|proof ?read|re-?write|rephrase|reword|paraphrase|translate|check|fix|correct|improve|edit|shorten|condense|expand|elaborate|analy[sz]e|critique|outline|extract|list|find|quote|compare|read|look|go over|go through|tell me|describe|simplify|clarify|continue|finish|polish|tighten|reformat|format|grade|assess|evaluate|use|using|search|answer|mean|means|say|says|said|make|turn|convert|cut|trim|split|count)\b/;
const AC_I_WH = /^(?:what|what's|whats|who|whom|whose|when|where|why|which|how many|how much|is|are|does|do|did|can|could|would|will|should)\b/;
// Questions about the app, not about a document, unless the document is linked by a preposition.
const AC_I_HELP = /\bhow (?:do|can|could|would|should) (?:i|you|we)\b|\bhow to\b|\bis there a way\b|\bshortcut\b|\bkeyboard\b|\bmenu\b|\bthe app\b/;
// v2.4.2 (NMD-241-02): "settings" alone is a weak marker: a search or containment question about
// a named scope ("which open documents mention registry settings") is not a question about the app.
const AC_I_HELP_WEAK = /\bsettings?\b/;
const AC_I_CONTAIN = /\b(?:contains?|containing|mention(?:s|ed|ing)?|search(?:es|ing)?|find|look(?:ing)? for|which of|refer(?:s|ring)? to|info(?:rmation)? (?:about|on|regarding)|anything|everything)\b/;
const AC_I_LINK = /\b(?:in|from|of|on|about|based on|according to|within|across|inside|throughout|regarding|using|with)\s+$/;
const AC_I_REFS = [
  ['sel', /\b(?:(?:the |my |this |that )?(?:selected|highlighted|marked) (?:text|part|bit|lines?|paragraphs?|passage|section|words?|sentences?)|(?:the|my|this|current) selection|what i(?:'ve| have)? (?:just )?(?:selected|highlighted|marked)|(?:the )?(?:text|part|bit|passage|lines?|paragraph) (?:that )?i(?:'ve| have)? (?:just )?(?:selected|highlighted|marked))\b/g],
  ['doc', /\b(?:(?:this|the current|the active|my current|the open|this open|current|active) (?:document|doc|note|file|page|draft|text|tab|article|essay|chapter|post|piece)|(?:the|my) (?:document|doc|note|draft|essay|article|chapter)|what i(?:'m| am) (?:writing|editing|working on)|(?:the )?(?:whole|entire|full) (?:document|doc|note|file|text|draft))\b/g],
  ['tabs', /\b(?:(?:my |the |all |all my |all the |all of my |all of the )?(?:(?:currently|presently) )?(?:open|opened) (?:(?:document|doc|note|file|editor) )?(?:tabs|documents|docs|files|notes)|(?:documents|docs|files|notes|tabs) (?:that are |i have |i've got )?(?:currently |presently )?open\b|(?:all|every|each)(?: of)?(?: my| the)? tabs?|(?:my|the) other tabs?|across (?:my |the |all )?tabs)\b/g],
  ['vault', /\b(?:(?:my|the|our) vault|vault|(?:my|our|all my|all of my) (?:notes|knowledge base|notebooks?|archive|journal)|(?:the|my) notes (?:folder|library))\b/g],
];
// "this", "it"... on their own (not "this week"), as what an action is about.
// Codex re-review 1: in a clause that names the selection, "in this document" says where the
// selection is, not that the document is wanted too; only "the whole/entire/full document" widens it.
const AC_I_LOCATES = /^\s*(?:(?:that|which) (?:is|are|i(?:'ve| have)?(?: just)? (?:selected|highlighted|marked)) )?(?:in|of|from|on|within|inside|at)\s+$/;
const AC_I_WHOLE = /\b(?:whole|entire|full|rest of|all of)\b/;
const AC_I_THIS = /\b(?:this|that|it|these|those|the above)\b(?=\s*(?:$|[.,!?;:)]|(?:for|to|in|into|so|please|again|more|less|better|up|down|as|and|briefly|quickly|simply|shorter|longer|clearer|simpler|formal|casual|mean|means|say|says)\b))/;

/* v2.4.0 Stage 4A (MEM-09/10): an explicit request to change the memory file. Only the user's own
 * draft is read, and only clear requests count: "remember that ...", "add/save/note ... to my
 * memory (file)", "update/change my memory (file)", "remove/delete/forget ... from my memory
 * (file)". A question about remembering, a negated or quoted request, a how-to question and an
 * incidental mention ("my memory is bad") are not requests. "Forget that ..." without naming the
 * memory file is unclear and asks; so does a request that names another context too. */
// v2.4.0 Stage 4A (owner decision 3): “my (AI) profile” names the memory file too.
const AC_M_FILE = String.raw`(?:(?:my|the|your)\s+(?:ai\s+)?memory(?:\s+file)?|my\s+(?:ai\s+)?profile)\b`;
const AC_M_POLITE = String.raw`^(?:(?:please|ok|okay|also|and|now|so)\s+)*(?:(?:can|could|would|will) you\s+(?:please\s+)?)?`;
const AC_M_OPS = [
  ['add', new RegExp(String.raw`\b(?:add|save|put|note|store|record|write|keep)\b.*\b(?:to|in|into|on)\s+` + AC_M_FILE)],
  ['update', new RegExp(String.raw`\b(?:update|change|edit|correct|fix|amend|revise|modify)\s+` + AC_M_FILE + String.raw`|\b(?:update|change|correct|fix|amend|revise|modify|replace)\b.*\bin\s+` + AC_M_FILE)],
  ['forget', new RegExp(String.raw`\b(?:remove|delete|forget|erase|drop|clear|take)\b.*\b(?:from|out of)\s+` + AC_M_FILE)],
  ['add', new RegExp(AC_M_POLITE + String.raw`(?:remember|memori[sz]e)(?:\s*:|\s+(?!(?:when|what|how|if|whether|why|where|who|which|to)\b)\S)`)],
  // Owner decision 3: “note that I …”, “keep in mind that my …”: only at the start of a
  // clause and only about the user (“note that the function …” is not a request).
  ['add', new RegExp(AC_M_POLITE + String.raw`(?:(?:make|take)\s+(?:a\s+)?note(?:\s+of\s+this)?|note(?:\s+down)?|keep\s+in\s+mind|bear\s+in\s+mind)\s*(?::|that\b)?\s*(?:i|i'm|i've|i'd|i'll|my|me|we|our)\b`)],
];
const AC_M_FORGET = new RegExp(AC_M_POLITE + String.raw`forget\s+(?:that|about|what|my|the|this|it)\b`);
const AC_M_UNCLEAR = 'Do you want something removed from your memory file? Say so (\u201cremove \u2026 from my memory file\u201d), or choose a context to send this as it is.';
const AC_M_MIXED = 'A change to your memory file is made with that file alone. Ask for it in a message of its own, or choose a context.';

/** { op: 'add' | 'update' | 'forget' } for a clear request to change the memory file, { note }
 *  when it is unclear, or null when the message doesn't ask for one. */
function acMemIntent(text) {
  const t = acINorm(text);
  let op = '';
  let unclear = false;
  for (const raw of t.split(/[.;!\n]+/)) {
    const c = raw.trim();
    if (!c || AC_I_HELP.test(c)) continue;
    let hit = '';
    for (const [k, re] of AC_M_OPS) {
      const m = c.match(re);
      if (m && !AC_I_NEG.test(c.slice(0, m.index + m[0].length).replace(AC_I_NOTNEG, ' '))) {
        hit = k;
        break;
      }
    }
    if (hit) op = op || hit;
    else if (AC_M_FORGET.test(c)) unclear = true;
  }
  if (!op) return unclear ? { note: AC_M_UNCLEAR } : null;
  // Any other context named with it (the selection, a document, tabs, the Vault) asks.
  const other = acIntent(text, { sel: false, doc: true, turns: false });
  const bare = t.replace(new RegExp(AC_M_FILE, 'g'), ' ');
  if (other.mode !== 'none' || other.blocked || AC_I_REFS.some(([, re]) => new RegExp(re.source).test(bare))) return { note: AC_M_MIXED };
  return { op };
}

/** Whether Search the web is turned on for the next message (awEffective is not asked: it asks
 *  for the context, which would ask here again). */
function acMemWeb() {
  return typeof awState !== 'undefined' && !!awState.requested && typeof awAllowed === 'function' && awAllowed() && (typeof awSupported !== 'function' || awSupported());
}

/** The context for a request to change the memory file (Automatic only): its tab alone, while
 *  memory is on, write access is on and Search the web is off; otherwise the message waits. */
function acMemRes(mi) {
  const held = (note, extra) => Object.assign({ mode: 'none', blocked: true, why: 'memory-edit', note }, extra || {});
  if (mi.note) return held(mi.note);
  const m = typeof aiChat !== 'undefined' && aiChat.config && aiChat.config.memory;
  if (!m || !m.path) return held('There is no memory file to change. Choose or create one in Settings > AI Assistant.');
  if (!m.enabled) return held('Memory is off. Turn it on in Settings > AI Assistant to change your memory file.');
  if (typeof aeWriteOn === 'function' && !aeWriteOn()) return held('Write access is off in Settings > AI Assistant: your memory file can\u2019t be changed.');
  if (acMemWeb()) return held('A change to your memory file can\u2019t be asked for with a web search. Turn off Search the web.');
  // v2.4.7: any view will do (Markdown opens in Preview Only): the whole tab is the source, not a selection.
  const d = typeof getActive === 'function' ? getActive() : null;
  if (!d || !d.path || vkey(d.path) !== vkey(m.path)) return held('To change your memory file, open it and send this message from its tab.', { memOpen: true });
  // Codex 4A finding 2: unsaved work in the memory tab is allowed. The change is proposed against
  // the tab as it is now; Apply keeps that work, and only saving the tab writes the file.
  if (acCtxDraft().removed.has('editor:' + d.id)) return held('You removed your memory file from this message, so it can\u2019t be changed. Choose a context to send this as it is.');
  return { mode: 'document', why: 'memory-' + mi.op, memEdit: true, op: mi.op };
}

/** Text as compared: compatibility forms folded, accents and zero-width marks removed, straight
 *  quotes, lower case, and anything quoted or in code taken out (a mention, not a request). */
function acINorm(text) {
  let t = String(text || '')
    .normalize('NFKC')
    .normalize('NFD')
    .replace(/[\u0300-\u036f\u200b-\u200d\u2060\ufeff]/g, '')
    .toLowerCase()
    .replace(/[\u2018\u2019\u201a\u201b\u2032\u02bc]/g, "'")
    .replace(/[\u201c\u201d\u201e\u201f\u2033\u00ab\u00bb]/g, '"');
  t = t.replace(/```[\s\S]*?(?:```|$)/g, ' ').replace(/`[^`\n]*`/g, ' ').replace(/"[^"]*"/g, ' ');
  t = t.replace(/(^|[\s(])'[^'\n]{1,200}'(?=[\s.,!?;:)]|$)/g, '$1 ');
  return t.replace(/^\s*(?:no|nope|nah|ok|okay|yes)\s*[,!.]+/, ' ').replace(/[ \t]+/g, ' ');
}

/* ---------- v2.4.0 Stage 2 (VLT-01): what a Vault question searches for ----------
 * Derived locally from the message as written (case, accents and other scripts kept), for the
 * one literal phrase or property query the Vault search takes. In order: deliberate property
 * syntax (status:wip, with at most one quoted phrase), one quoted phrase, one #tag, one file name
 * (its name without the extension, as notes link to it), the object of "about", "regarding",
 * "named"... (or of "for"/"on" right after a search verb or the Vault named), and last one proper
 * name. Conversational scaffolding is taken off conservatively (articles, "notes about"). When
 * nothing useful is left, or there are two candidates, it asks instead of guessing.
 */
// v2.4.2 (NMD-241-02/08): one query extraction for the Vault and for open tabs: where to look
// is either one (only one of them is ever named in a message that is searched).
const AC_VQ_TABS = String.raw`(?:(?:my|the|all|all(?: of)? (?:my|the))\s+)?(?:(?:currently|presently)\s+)?(?:open|opened)\s+(?:(?:document|doc|note|file|editor)\s+)?(?:tabs|documents|docs|files|notes)|(?:all|every|each)(?:\s+of)?(?:\s+(?:my|the))?\s+tabs?|(?:my|the)\s+other\s+tabs?`;
const AC_VQ_HOLDER = String.raw`(?:(?:my|the|our|all(?: of)? my)\s+(?:vault|notes?|knowledge base|notebooks?|archive|journal)(?:\s+(?:folder|library))?|vault|${AC_VQ_TABS})`;
const AC_VQ_CUE = new RegExp(String.raw`\b(?:about|regarding|concerning|mentioning|mentions?|that mentions?|related to|to do with|named|called|titled|tagged|containing|that contains?|contains?|with the (?:words?|phrases?|names?|terms?))\s+`, 'iu');
const AC_VQ_SOFT = new RegExp(String.raw`\b(?:(?:search|searching|look|looking|find|check|scan|dig|hunt|grep)(?:\s+(?:in|through|across|inside|within))?(?:\s+${AC_VQ_HOLDER})?\s+for|${AC_VQ_HOLDER}(?:\s+(?:notes?|files?|entries))?\s+(?:for|on))\s+`, 'iu');
const AC_VQ_TAIL = new RegExp(String.raw`\s*,?\s*\b(?:in|from|across|within|inside|throughout|through|using|of|according to)\s+${AC_VQ_HOLDER}\b[\s\S]*$`, 'iu');
const AC_VQ_LEAD = /^(?:(?:the|a|an|my|our|your|any|some|all|every|each|of|these|those)\s+)+/iu;
const AC_VQ_FILLER = /^(?:(?:the|a|an|my|our|any|all|some|every)\s+)?(?:notes?|files?|documents?|docs|entries|entry|pages?|anything|everything|something|stuff|things|info(?:rmation)?|mentions?|references?|text|whatever)\s+(?:about|on|regarding|for|mentioning|that mentions?|with|of|related to|concerning|named|called|titled|containing|that contains?)\s+|^(?:anything|everything|something|any(?:\s+info(?:rmation)?)?|info(?:rmation)?)\s+(?=\S)/iu;
const AC_VQ_EMPTY = /^(?:it|this|that|these|those|them|they|anything|everything|something|nothing|stuff|things?|notes?|files?|info(?:rmation)?|me|us|you|here|there|vault|what|which|who|how|why|when|where|now|today)$/iu;
const AC_VQ_STOP = new Set(['i', "i'm", "i've", "i'd", "i'll", 'vault', 'my', 'the', 'what', 'who', 'when', 'where', 'why', 'how', 'which', 'please', 'can', 'could', 'would', 'should', 'did', 'do', 'does', 'is', 'are', 'search', 'find', 'check', 'look', 'tell', 'show', 'list', 'summarize', 'summarise', 'notes', 'note', 'ok', 'okay', 'thanks', 'hi', 'hello', 'and', 'or', 'but', 'in', 'on', 'for', 'about']);
const AC_VQ_ASK = 'What should I look for in your Vault? Name a word or a short phrase (in quotes for an exact one), a #tag, or a property such as status:done.';
const AC_VQ_TWO = 'Your message names more than one thing to look for. A Vault search looks for one phrase at a time: put the one you mean in quotes.';
const AC_VQ_LONG = 'That is too long to look for as one phrase in your Vault. Name a word or a short phrase (in quotes for an exact one).';
const AC_VQ_MAX_WORDS = 6;
const AC_VQ_FILE = /^[^"\n]*[^\s."\\/]\.(?:md|markdown|mdown|mkd|txt)$/iu;

/** A query as shown to the user: one quoted phrase without its quotes. */
function acVqShow(q) {
  const m = /^"((?:[^"\\]|\\.)*)"$/.exec(String(q || ''));
  return m ? m[1].replace(/\\(.)/g, '$1') : String(q || '');
}

function acVqTrim(s) {
  return String(s || '')
    .replace(/^[\s,:;\-–—"'“”‘’(]+|[\s,:;\-–—.?!"'“”‘’)]+$/gu, '')
    .replace(/\s+/g, ' ');
}

/** { query } to search for, or { note } asking for one. */
function acVaultQuery(text) {
  const raw = String(text || '').normalize('NFC').slice(0, 2000);
  const one = (list, as) => {
    const u = [...new Set(list.map((x) => x.toLowerCase()))];
    if (u.length > 1) return { note: AC_VQ_TWO };
    return u.length ? { query: as(list[0]) } : null;
  };
  // v2.4.2 (NMD-241-08): quote spans are parsed once and protected: clauses, cues and follow-up
  // instructions are found in the text outside them, so a quoted file name or version with a
  // period ("7.3.0.41978", "Bundles.md") is never split or compared against a cut-off part.
  const quoted = [];
  const spans = [];
  const masked = raw.replace(/"([^"\n]+)"|“([^”\n]+)”|«([^»\n]+)»|`([^`\n]+)`|(^|[\s(])'([^'\n]{1,200})'(?=[\s.,!?;:)]|$)|(^|[\s(])‘([^’\n]{1,200})’(?=[\s.,!?;:)]|$)/gu, (m, a, b, c, d, lead1, e, lead2, f) => {
    const inner = [a, b, c, d, e, f].find((x) => x !== undefined);
    const q = acVqTrim(inner);
    if (q) quoted.push(q);
    spans.push(q || '');
    return (lead1 || lead2 || '') + '\uE000' + (spans.length - 1) + '\uE001';
  });
  const unmask = (s) => s.replace(/\uE000(\d+)\uE001/g, (_, i) => '"' + spans[+i] + '"');
  // The object of the request, in each clause that asks it: two different ones ("search for the
  // budget. Actually, search for budget 2025 instead.") are asked about, never guessed. Worked
  // out before any candidate (filter, quoted phrase, tag, file name) is taken, so a later clause
  // that redirects the search always holds it (Codex Stage 2 review 1, rounds 1-2).
  const objs = [];
  for (const re of [AC_VQ_CUE, AC_VQ_SOFT]) {
    for (const cue of masked.matchAll(new RegExp(re.source, re.flags.includes('g') ? re.flags : re.flags + 'g'))) {
      let obj = masked.slice(cue.index + cue[0].length);
      // A sentence ends at a period followed by a space (or the end): "7.3" and "notes.md" stay whole.
      obj = obj.split(/[.?!](?=\s|$)|[;\n]|,\s*(?:and|then|but|so)\b|\s+@\S|\s+(?:and then|and (?:summari[sz]e|tell|list|explain|give|show|write|draft|compare|make|identify|find|answer|say|describe)|so (?:that|i)|because)\b/iu)[0];
      obj = unmask(obj.replace(AC_VQ_TAIL, ''));
      for (let k = 0; k < 3; k++) obj = acVqTrim(obj.replace(AC_VQ_FILLER, '').replace(AC_VQ_LEAD, ''));
      obj = obj.replace(/\s+(?:please|pls|for me|again|too|as well|there|in there|in it|instead)$/iu, '');
      // "garden notes": the notes are where to look, not words in them.
      obj = acVqTrim(obj.replace(/\s+(?:notes?|files?|entries|pages?|documents?|docs?)$/iu, '').replace(/\s+related$/iu, ''));
      if (AC_VQ_EMPTY.test(obj)) obj = '';
      if (obj && !objs.some((o) => o.at === cue.index)) objs.push({ at: cue.index, obj });
    }
  }
  const distinct = [...new Set(objs.map((o) => o.obj.toLowerCase()))];
  // Two clauses asking for different things: held, whatever overlaps (no substring pass).
  if (distinct.length > 1) return { note: AC_VQ_TWO };
  // One clause: its object must be the candidate, or the candidate written within it.
  const within = (c) => !distinct.length || distinct[0].includes(String(c).toLowerCase());
  // Property filters, outside quotes: key:value, key:"a b". Not a URL, a drive or a time.
  const bare = raw.replace(/"(?:[^"\\\n]|\\.)*"|“[^”\n]*”|`[^`\n]*`/g, (s, at) => (/^"/.test(s) && /[\p{L}\p{N}_.\-]:$/u.test(raw.slice(0, at)) ? s : ' '.repeat(s.length)));
  const filters = [];
  for (const m of bare.matchAll(/(?<![\p{L}\p{N}_.\-:/\\])(\p{L}[\p{L}\p{N}_.\-]*):("(?:[^"\\\n]|\\.)*"|[^\s"]+)/gu)) {
    const key = m[1];
    let val = m[2];
    if (/^(?:https?|ftp|file|mailto|obsidian|data)$/i.test(key) || /^[\\/]/.test(val) || (key.length === 1 && /^[\\/]?$/.test(val))) continue;
    if (!/^"/.test(val)) val = val.replace(/[.,!?;:)]+$/u, '');
    if (!val) continue;
    filters.push(key + ':' + val);
  }
  if (filters.length) {
    const free = quoted.filter((q) => !filters.some((f) => f.includes('"' + q + '"')));
    if (free.length > 1) return { note: AC_VQ_TWO };
    return { query: (filters.join(' ') + (free.length ? ' "' + free[0].replace(/["\\]/g, '\\$&') + '"' : '')).slice(0, 500) };
  }
  // A quoted phrase is literal: v2.4.2 sends it quoted, so the search matches it exactly (and
  // "status:done" is looked for as text, never read as a property filter). A quoted complete
  // file name is looked up by name (NMD-241-08).
  const lit = (s) => '"' + s.replace(/["\\]/g, '\\$&') + '"';
  const pick = (r, ok) => (r && r.query !== undefined && !ok ? { note: AC_VQ_TWO } : r);
  const q = pick(one(quoted, lit), within(quoted[0]));
  if (q && q.query !== undefined && AC_VQ_FILE.test(quoted[0]) && !/[*?<>|]/.test(quoted[0])) return { query: quoted[0].split(/[\\/]/).pop(), byName: true };
  if (q) return q;
  const tags = [...raw.matchAll(/(?:^|[\s(,])(#[\p{L}\p{N}_][\p{L}\p{N}_/\-]*)/gu)].map((m) => m[1]).filter((t) => /\p{L}/u.test(t));
  const t = pick(one(tags, (s) => s), within(tags[0]));
  if (t) return t;
  // A file name: looked up by name (Codex Stage 2 review 2), its contents need not mention it.
  const names = [...raw.matchAll(/(?:^|[\s(\[])([^\s"'()\[\]<>|*?]+\.(?:md|markdown|mdown|mkd|txt))(?=$|[\s.,!?;:)\]])/giu)].map((m) => m[1].split(/[\\/]/).pop()).filter(Boolean);
  const f = pick(one(names, (s) => s), !names.length || within(names[0].replace(/\.[^.]+$/, '')));
  if (f) return f.query !== undefined ? { query: f.query, byName: true } : f;
  if (distinct.length > 1) return { note: AC_VQ_TWO };
  if (distinct.length === 1) {
    const obj = objs[0].obj;
    if (obj.split(/\s+/).length > AC_VQ_MAX_WORDS) return { note: AC_VQ_LONG };
    return { query: obj.slice(0, 500) };
  }
  // A proper name (capitalized, not starting a sentence, not a common word).
  const runs = [];
  const nameRe = /(?<![\p{L}\p{N}'’])\p{Lu}[\p{L}\p{M}\p{N}'’\-]*(?:\s+\p{Lu}[\p{L}\p{M}\p{N}'’\-]*)*/gu;
  for (const m of raw.matchAll(nameRe)) {
    const before = raw.slice(0, m.index);
    let words = m[0].replace(/['’]s$/u, '').split(/\s+/);
    if (/(?:^|[.?!:\n]\s*|["“(]\s*)$/u.test(before)) words = words.slice(1); // a sentence starts with it
    words = words.filter((w) => !AC_VQ_STOP.has(w.toLowerCase().replace(/['’]s$/u, '')));
    const run = words.join(' ').replace(/['’]s$/u, '');
    if (run && !/^\p{Lu}$/u.test(run)) runs.push(run);
  }
  const p = one(runs, (s) => s);
  if (p) return p;
  return { note: AC_VQ_ASK };
}

/**
 * What a message asks to attach, from its text and the editor's state (env: sel, a valid selection
 * in the current document; doc, a document open; turns, earlier messages in the conversation).
 * Returns { mode, ed, blocked, note, why }: mode none | selection | document | tabs | vaultSearch |
 * mixed (ed: the editor part with Vault search results).
 */
function acIntent(text, env) {
  const t = acINorm(text);
  const pos = { sel: false, doc: false, tabs: false, vault: false };
  let negated = false;
  let deictic = false;
  for (const raw of t.split(AC_I_SPLIT)) {
    const c = (raw || '').replace(AC_I_NOTNEG, ' ').trim();
    if (!c) continue;
    const help = AC_I_HELP.test(c) || (AC_I_HELP_WEAK.test(c) && !AC_I_CONTAIN.test(c));
    const act = AC_I_ACT.test(c);
    const wh = AC_I_WH.test(c);
    const selAt = []; // where each selection mention in this clause ends
    let selHere = false;
    for (const [k, re] of AC_I_REFS) {
      for (const m of c.matchAll(re)) {
        const before = c.slice(0, m.index);
        if (k === 'sel') selAt.push(m.index + m[0].length);
        if (!(AC_I_LINK.test(before) || (!help && (act || wh)))) continue; // incidental
        if (AC_I_NEG.test(before)) negated = true;
        else if (k === 'doc' && selHere && !AC_I_WHOLE.test(m[0]) && (selAt.some((e) => e <= m.index && AC_I_LOCATES.test(c.slice(e, m.index))) || (selAt.some((e) => e > m.index) && /\b(?:in|within|inside|from)\s+$/.test(before))))
          continue; // locates the selection ("the highlighted text in this document")
        else {
          pos[k] = true;
          if (k === 'sel') selHere = true;
        }
      }
    }
    if (!help && act && AC_I_THIS.test(c) && !AC_I_NEG.test(c)) deictic = true;
  }
  if (pos.sel && !env.sel) return { mode: 'selection', blocked: true, why: 'selection-missing', note: 'This message asks about selected text, and no text is selected in the current document. Select it, or choose a context.' };
  if (pos.tabs && pos.vault) return { mode: 'none', blocked: true, why: 'ambiguous', note: 'This message names both your open tabs and your Vault. Choose one context for it.' };
  if (pos.tabs) {
    // v2.4.2 (NMD-241-02): a search or containment question about the open tabs searches all of
    // them (same query extraction as the Vault); any other request about them is as before.
    if (AC_I_CONTAIN.test(t)) {
      const q = acVaultQuery(text);
      if (q.query && !q.byName) return { mode: 'tabs', why: 'tabs', query: q.query };
    }
    return { mode: 'tabs', why: 'tabs' };
  }
  const ed = pos.sel ? (pos.doc ? 'document' : 'selection') : pos.doc ? 'document' : '';
  if (ed && !env.doc) return { mode: ed, blocked: true, why: 'no-document', note: 'No document is open.' };
  if (pos.vault) {
    // Stage 2 (VLT-01): what to look for comes from the message itself; without it, ask.
    const vq = acVaultQuery(text);
    if (!vq.query) return { mode: ed ? 'mixed' : 'vaultSearch', ed, blocked: true, why: 'vault-query', note: vq.note };
    return { mode: ed ? 'mixed' : 'vaultSearch', ed, why: 'vault', query: vq.query, byName: !!vq.byName };
  }
  if (ed) return { mode: ed, why: ed };
  if (deictic) {
    // Codex re-review 1: both the selection and the conversation could be what "this" is.
    if (env.sel && env.turns) return { mode: 'none', blocked: true, why: 'ambiguous-this', note: 'It isn\u2019t clear whether \u201cthis\u201d is the selected text or the conversation so far. Name it (\u201cthe selected text\u201d), or choose a context.' };
    if (env.sel) return { mode: 'selection', why: 'this-selection' };
    if (env.turns) return { mode: 'none', why: 'follow-up' };
    return { mode: 'none', blocked: true, why: 'ambiguous', note: 'It isn\u2019t clear what \u201cthis\u201d is. Select the text, name the document, or choose a context.' };
  }
  return { mode: 'none', why: negated ? 'negated' : 'general' };
}

/** What was typed in the message box, as it is. */
function acCtxTypedText() {
  const i = typeof acEl === 'function' ? acEl('ai-input') : null;
  return i ? i.value : '';
}

/** v2.4.1: the message as it would be sent now. With a Keyword Alias, the typed message with its
 *  first word replaced by the alias's instruction (expanded once, here). `raw`: as typed;
 *  `text`: as sent; `typed`: the typed text when it expanded (else null); `key`: the aliases it
 *  was expanded under ('' when none can expand), to which pending results are bound. */
function acAlias() {
  const raw = acCtxTypedText();
  const a = typeof aiChat !== 'undefined' && aiChat.config ? aiChat.config.aliases : null;
  const eff = typeof akResolve === 'function' ? akResolve(raw, a) : null;
  return { raw, text: eff === null ? raw : eff, typed: eff === null ? null : raw, key: typeof akKey === 'function' ? akKey(a) : '' };
}

/** The message as it is sent (v2.4.1: expanded): what context, Vault search, memory and the
 *  budget are worked out from. */
function acCtxDraftText() {
  return acAlias().text;
}

function acCtxHasTurns() {
  return !!(typeof aiChat !== 'undefined' && aiChat.conv && aiChat.conv.messages.some((m) => m.role === 'user' && !m.local && !m.pending && m.text && m.text.trim()));
}

function acCtxNewDraft() {
  return { id: 'd' + Date.now().toString(36) + Math.random().toString(36).slice(2, 10), conv: acCtxFor().conv, removed: new Set(), presented: '', webMem: false };
}

/** The picker goes back to Settings' default (a legacy Selection stays narrow). */
function acCtxApplyBase() {
  const b = acCtx.base;
  acCtx.selOnly = b === 'selection';
  acCtx.mode = b === 'selection' ? 'document' : b === 'vaultSearch' ? 'auto' : b; // Stage 2: no search mode
  acCtx.comp = null;
  acCtx.shownKey = '';
  acCtx.shownItems = [];
}

/** Ends the draft's grants (sent, or abandoned): a context chosen for it, its removals and the
 *  preview it was shown. The remembered selection stays (nothing was done to it). */
function acCtxEndDraft() {
  acCtx.draft = acCtxNewDraft();
  acCtxDropSearch();
  if (acCtx.manual) {
    acCtx.manual = false;
    acCtxApplyBase();
  }
}

/** Codex re-review 2: checked Vault results are evidence for the draft (and query) they were
 *  checked for. A new draft starts without them; a search still running for the old one is
 *  stopped and its results, when they come, are dropped. The query text stays in its box. */
function acCtxDropSearch() {
  const q = acCtx.search;
  clearTimeout(acCtx.vtimer);
  acCtx.vtimer = 0;
  if (q.running && typeof invoke === 'function') invoke('cmd_ai_context_cancel', { gen: q.gen }).catch(() => {});
  q.gen++;
  q.running = false;
  q.found = [];
  q.note = '';
  q.draft = '';
  q.ask = '';
  q.root = '';
  q.done = false;
  q.outcome = '';
}

/** Codex re-review 4: the message's request, as Vault results are bound to it (spacing and case
 *  aside). */
function acCtxAsk() {
  // v2.4.1: an expanded message's results are bound to the aliases it was expanded under, too.
  const al = acAlias();
  return (al.typed === null ? '' : 'alias\u0000' + al.key + '\u0000') + al.text.trim();
}

/** The Vault results usable now: found for this draft, in this Vault folder, for the exact
 *  message revision they were searched for (Codex re-review 5). Any change to the message,
 *  appended text included, sets them aside; Automatic then searches again for the message as it
 *  is now (Stage 2). `mine`: the search (running or finished) is for this revision. */
function acCtxVaultFound() {
  const q = acCtx.search;
  const mine = !!acCtx.draft && q.draft === acCtx.draft.id && q.root === acCtxVaultKey() && acCtxAsk() === (q.ask || '');
  if (q.running || !mine) return { found: [], note: '', mine, stale: !q.running && q.found.length > 0 };
  return { found: q.found, note: q.note, mine };
}

const AC_CTX_VAULT_MS = 350; // after the preview's own pause: the message has settled

/** Codex re-review 4: what authorizes reading Vault files for the chat: this draft, in this
 *  conversation, this Vault folder and this choice of context. Captured before the picker opens
 *  or files are read; a result is used only while all of it still holds. */
function acCtxAuthority() {
  const d = acCtxDraft();
  return { draft: d.id, conv: d.conv, root: acCtxVaultKey(), mode: acCtx.mode, manual: !!acCtx.manual };
}

function acCtxAuthorityHolds(a) {
  return !!a && !!acCtx.draft && acCtx.draft.id === a.draft && acCtxFor().conv === a.conv && acCtxVaultKey() === a.root && acCtx.mode === a.mode && !!acCtx.manual === a.manual;
}

const AC_CTX_PICK_STALE = 'The message or its context changed while the files were being read. Nothing was attached: choose them again.';

const AC_CTX_VAULT_GONE = 'No Vault result is left to send with this message. Search again, or choose another context.';

/** The draft being written; another conversation starts a new one, without grants. */
function acCtxDraft() {
  if (!acCtx.draft || acCtx.draft.conv !== acCtxFor().conv) acCtxEndDraft();
  return acCtx.draft;
}

/** The message was admitted (handed to the backend): its grants end with it. */
function acCtxAdmitted() {
  acCtxEndDraft();
  acCtxRender();
}

/** Another conversation is shown (or a new one): the draft's grants end. */
function acCtxConvChanged() {
  if (typeof aiChat === 'undefined' || !aiChat.on) return;
  acCtxAbandonDraft();
}

/** v2.4.2 (NMD-241-09): the draft being written is abandoned (New Chat, another conversation from
 *  history). Every derived state goes at once, before anything is worked out again: a preparation
 *  or search still on its way is invalidated (its result, error or seal is dropped when it comes),
 *  the timers are cancelled, and the composition shown, its seal, removals, chosen files, memory
 *  consent, the Vault search, notes and the remembered selection are reset; the picker goes back
 *  to Settings' default. Provider, model, Custom Instructions, aliases, memory settings and the
 *  Web preference are settings and stay. The message box is the caller's (New Chat clears it). */
function acCtxAbandonDraft() {
  acCtx.seq++;
  clearTimeout(acCtx.timer);
  acCtx.timer = 0;
  acCtx.draft = acCtxNewDraft();
  acCtxDropSearch();
  acCtx.search.query = '';
  acCtx.search.byName = false;
  acCtx.search.auto = false;
  acCtx.files = [];
  acCtx.root = '';
  acCtx.manual = false;
  acCtx.open = false;
  acCtx.stale = false;
  acCtx.note = '';
  acCtx.prep = '';
  acCtx.prepAt = 0;
  acCtx.shownScope = null;
  acCtxClearSel();
  acCtxApplyBase();
  acCtxSchedule();
  acCtxRender();
}

/** v2.4.2 (NMD-241-09): the message was typed in or replaced. What was shown for the old text no
 *  longer stands: a preparation on its way is dropped and the composition, its seal and the send
 *  eligibility it gave are set aside at once; the new text is worked out after the usual pause.
 *  Choices made for this draft (the picker, removals, chosen files) stay, checked again. */
function acCtxInputChanged() {
  acCtx.seq++;
  if (acCtx.comp || acCtx.shownKey) {
    acCtx.comp = null;
    acCtx.prep = '';
    acCtx.shownKey = '';
    acCtx.shownItems = [];
    acCtx.stale = true;
  }
  if (acCtx.mode !== 'none') acCtxSchedule();
  acCtxRender();
}

/** The effective context now: the picker's, or with Automatic what the message asks for.
 *  scopeMode: what the backend is told (selected text only is "selection"). */
function acCtxRes() {
  let r;
  // Codex re-review 5: 'mixed' chosen in the composer is the editor choice plus chosen Vault files.
  if (acCtx.mode !== 'auto') r = { mode: acCtx.mode, selOnly: (acCtx.mode === 'document' || acCtx.mode === 'mixed') && acCtx.selOnly, auto: false, files: acCtx.mode === 'mixed' };
  else {
    const d = typeof getActive === 'function' ? getActive() : null;
    if (d && acCtxSurface() === 'editor' && layoutMode !== 'preview-only') acCtxCapture();
    // v2.4.0 Stage 4A: a request to change the memory file comes first.
    const mi = acMemIntent(acCtxDraftText());
    r = mi ? acMemRes(mi) : acIntent(acCtxDraftText(), { sel: !!acCtxSelection(d), doc: !!d, turns: acCtxHasTurns() });
    r.auto = true;
    r.selOnly = r.mode === 'selection';
  }
  // v2.4.2 (NMD-241-03): Open tabs picked in the composer scans them as Automatic does when the
  // message asks what they contain.
  if (r.mode === 'tabs' && !r.auto && AC_I_CONTAIN.test(acINorm(acCtxDraftText()))) {
    const q = acVaultQuery(acCtxDraftText());
    if (q.query && !q.byName) r.query = q.query;
  }
  r.scopeMode = r.mode === 'document' && r.selOnly ? 'selection' : r.mode;
  return r;
}


const AC_CTX_PREP_REFRESH_MS = 8 * 60 * 1000; // the backend accepts a handle for 10 minutes

/* ---------- what is attached ---------- */

/** At most n UTF-16 units, never splitting a surrogate pair. */
function acCtxCut(s, n) {
  if (s.length <= n) return s;
  let t = s.slice(0, n);
  const c = t.charCodeAt(t.length - 1);
  if (c >= 0xd800 && c <= 0xdbff) t = t.slice(0, -1);
  return t;
}

function acCtxEditorItem(doc, part, text) {
  // path: the saved file, whose identity is recorded when the message is sent.
  return { kind: 'editor', ref: doc.id, label: tabTitle(doc), text: acCtxCut(String(text || ''), AC_CTX_MAX_CHARS), unsaved: !!doc.dirty || !doc.path, part, path: doc.path || '' };
}

function acCtxDocText(doc) {
  return typeof doc.content === 'string' ? doc.content : '';
}

function acCtxVaultKey() {
  return settings.vaultRoot ? vkey(settings.vaultRoot) : '';
}

/** Vault files and results belong to the Vault folder they came from. */
function acCtxCheckRoot() {
  if (!acCtx.root || acCtx.root === acCtxVaultKey()) return '';
  acCtx.files = [];
  acCtx.search.found = [];
  acCtx.search.note = '';
  acCtx.root = '';
  return 'The Vault folder changed: choose files or search again.';
}

/** Where the selected text is in the document text: its position when it occurs exactly once
 *  (the preview shows rendered text, which may not occur as it is), otherwise -1. */
function acCtxPlace(content, text) {
  const i = content.indexOf(text);
  return i >= 0 && content.indexOf(text, i + 1) < 0 ? i : -1;
}

/** The page's selection when it lies in the preview (anchor and focus both inside), else null.
 *  Corrective 013: a preview that can't be edited (a large or unmapped document) never takes the
 *  focus, so its selection is found by where it is, not by what has focus. */
function acCtxPreviewSel() {
  const s = window.getSelection();
  return s && s.rangeCount && preview.contains(s.anchorNode) && preview.contains(s.focusNode) ? s : null;
}

/** Corrective 013: the one remembered selection (per window) is cleared only by an explicit act:
 *  a new, collapsed selection in the document itself (a click there), an edit, another tab, another
 *  context, turning off selected text only, or closing the panel. Focus moving to the chat box (or
 *  anywhere else) only hides it on screen and keeps it. */
/** Whether the focus is in the editor. The editor is a facade over CodeMirror (or the plain
 *  textarea), never document.activeElement itself: ask it whether it holds the focused node. */
function acCtxInEditor(a) {
  return !!a && a !== document.body && typeof editor.contains === 'function' && editor.contains(a);
}

function acCtxClearSel() {
  // Remember what is being forgotten: the remembered range in its own document (a tab switch
  // clears after the other tab is shown) and the editor's current range in the shown one.
  const s = acCtx.sel;
  if (s && s.doc != null && s.end > s.start) acCtx.heldAt[s.doc] = s.start + ':' + s.end;
  const d = typeof getActive === 'function' ? getActive() : null;
  if (d && editor.selectionEnd > editor.selectionStart) acCtx.heldAt[d.id] = editor.selectionStart + ':' + editor.selectionEnd;
  acCtx.sel = { doc: null, text: '', start: -1, end: -1, content: null };
  acHeld = null;
  acHeldPaint();
  // The editor keeps its (now hidden) selection: it is not read again until a new selection is
  // made in the document.
  acCtx.held = true;
}

/** Which of the two had the selection last ('editor' or 'preview'): in Split View the remembered
 *  selection comes from that one. */
function acCtxSurface() {
  return acCtx.surface || (typeof lastFocused !== 'undefined' ? lastFocused : 'editor');
}

/** Remembers the selection as it is now in the active document (editor or preview). */
function acCtxCapture() {
  const d = typeof getActive === 'function' ? getActive() : null;
  if (!d) return;
  const a = document.activeElement;
  const inPreview = a === preview || (a && preview.contains(a));
  const ps = acCtxPreviewSel();
  const content = acCtxDocText(d);
  // The editor keeps its selection while the chat box has focus: it counts when the editor was
  // the last of the two with a selection. In Preview mode the editor is hidden, so its (old)
  // selection never counts; in Edit mode the preview's never does.
  const edVisible = typeof layoutMode === 'undefined' || layoutMode !== 'preview-only';
  const pvVisible = typeof layoutMode === 'undefined' || layoutMode !== 'edit-only';
  if (acCtxInEditor(a) || (!acCtx.held && !inPreview && !ps && edVisible && acCtxSurface() === 'editor')) {
    const st = editor.selectionStart;
    const en = editor.selectionEnd;
    // The editor gives a document its old selection back when it gets the focus again (the tab
    // shown again, the panel closed): that is not a new selection, so it stays forgotten.
    // An empty selection (a caret) changes nothing either, but after it the same range selected
    // again is a new selection.
    if (acCtx.held) {
      if (en <= st) {
        delete acCtx.heldAt[d.id];
        return;
      }
      if (acCtx.heldAt[d.id] === st + ':' + en) return;
    }
    acCtx.held = false;
    acCtx.heldAt = {};
    const text = editor.value.slice(st, en);
    const ok = en > st && content.slice(st, en) === text;
    acCtx.sel = { doc: d.id, text, start: ok ? st : -1, end: ok ? en : -1, content };
    acCtx.surface = 'editor';
    acHeld = null;
  } else if ((inPreview || ps) && pvVisible) {
    acCtx.held = false;
    acCtx.heldAt = {};
    const text = ps ? ps.toString() : '';
    const at = text ? acCtxPlace(content, text) : -1;
    acCtx.sel = { doc: d.id, text, start: at, end: at < 0 ? -1 : at + text.length, content };
    acCtx.surface = 'preview';
    acHeld = ps && text ? { range: ps.getRangeAt(0).cloneRange(), doc: d.id, text, content } : null;
  }
}

/* v2.4.2 (NMD-241-06): the held selection stays visible while the focus is in the assistant.
 * CodeMirror draws its own selection when it does not have the focus. The preview's selection is
 * the page's, which the chat box takes over, so the range captured there is painted as a CSS
 * highlight: no markup in the preview (nothing editable, copied or written back), never a grant
 * (the capture above stays the only authority), shown only while that capture is still valid, its
 * nodes are still in the preview (a new render drops it) and the preview is shown. */
let acHeld = null;

function acHeldPaint() {
  if (typeof CSS === 'undefined' || !CSS.highlights || typeof Highlight === 'undefined') return;
  const h = acHeld;
  const d = h && typeof getActive === 'function' ? getActive() : null;
  const a = document.activeElement;
  const inPreview = a === preview || (a && preview.contains(a));
  const ok =
    !!d &&
    h.doc === d.id &&
    acCtx.surface === 'preview' &&
    acCtx.sel.text === h.text &&
    h.content === acCtxDocText(d) &&
    !!acCtxSelection(d) &&
    h.range.startContainer.isConnected &&
    h.range.endContainer.isConnected &&
    preview.contains(h.range.commonAncestorContainer) &&
    (typeof layoutMode === 'undefined' || layoutMode !== 'edit-only') &&
    !inPreview &&
    !acCtxPreviewSel();
  if (ok) CSS.highlights.set('nmd-held', new Highlight(h.range));
  else CSS.highlights.delete('nmd-held');
}

/** The selection in the active document, while it is still valid: the same tab, text not blank,
 *  and the document unchanged since it was made. `placed`: its position is known exactly. */
function acCtxSelection(d) {
  const s = acCtx.sel;
  if (!d || s.doc !== d.id || !s.text || !s.text.trim() || s.content !== acCtxDocText(d)) return null;
  const placed = s.start >= 0 && s.content.slice(s.start, s.end) === s.text;
  return { text: s.text, start: placed ? s.start : -1, end: placed ? s.end : -1, placed };
}

/** The context the composer names to the backend: its mode (selected text only is "selection"). */
function acCtxScopeMode() {
  return acCtxRes().scopeMode;
}

/** The items for the effective context, the scope they are sent under, a note when there are
 *  none, and `blocked` when nothing may be sent (selected text without a valid selection, a
 *  message whose context is unclear, a Vault question with no results). Sources removed from the
 *  draft (✕) are left out. */
function acCtxItems() {
  const res = acCtxRes();
  const r = res.blocked ? { items: [], note: res.note, blocked: true } : acCtxItemsFor(res);
  const rm = acCtxDraft().removed;
  if (rm.size) {
    const had = r.items.some((it) => it.kind === 'vault');
    r.items = r.items.filter((it) => !rm.has(it.kind + ':' + it.ref));
    // Codex re-review 2: a message that depends on Vault results waits when the last is removed.
    if (had && acCtxVaultDependent(res) && !r.items.some((it) => it.kind === 'vault')) Object.assign(r, { items: [], note: AC_CTX_VAULT_GONE, blocked: true });
  }
  // Codex 4B finding 2: a draft that asked for a memory excerpt with its web search waits when
  // that search can't run now (Web off, paused or suspended by the context, memory off or No
  // context): it is never sent as ordinary chat with ordinary memory instead.
  if (!r.blocked && acCtxWebMemLost()) Object.assign(r, { items: [], note: AC_WEBMEM_LOST, blocked: true });
  const d = typeof getActive === 'function' ? getActive() : null;
  // v2.4.0 Stage 4B (WEB-01): with a web search, memory goes only when this draft asks for it.
  const webMem = !r.blocked && !res.memEdit && acCtxWebMemOn();
  r.scope = { mode: res.scopeMode, doc: d && ['document', 'selection', 'mixed'].includes(res.scopeMode) ? d.id : '', auto: !!res.auto, memoryConfirmed: acCtxDraft().memoryOk || '', memoryEdit: !!res.memEdit, webMemory: webMem };
  if (r.scan) Object.assign(r.scope, r.scan);
  // v2.4.0 Stage 3: memory goes with the message (the backend picks the excerpts for its text),
  // unless No context is picked, it is a web search, it was left out of this draft, or the
  // message waits for something else.
  // Stage 4A: with a request to change the memory file, that file goes whole, not as excerpts.
  if (!r.blocked && !res.memEdit && (acCtxMemoryOn() || webMem) && !rm.has('memory:memory')) {
    const text = acCtxDraftText();
    if (text.trim()) r.items = r.items.concat([{ kind: 'memory', ref: 'memory', text }]);
  }
  r.res = res;
  return r;
}

/** v2.4.0 Stage 3: memory is used for messages now (on and set in Settings, not a web search,
 *  not No context). */
function acCtxMemoryOn() {
  const m = typeof aiChat !== 'undefined' && aiChat.config && aiChat.config.memory;
  if (!m || !m.enabled || !m.path) return false;
  if (acCtx.mode === 'none') return false;
  return !(typeof awEffective === 'function' && awEffective());
}

/** v2.4.0 Stage 4B (WEB-01): the draft-only offer to send one memory excerpt with a web search
 *  is shown (memory on and set, a web search that will run, a context other than No context). */
function acCtxWebMemOffered() {
  const m = typeof aiChat !== 'undefined' && aiChat.config && aiChat.config.memory;
  if (!m || !m.enabled || !m.path || acCtx.mode === 'none') return false;
  return typeof awEffective === 'function' && awEffective();
}

/** ...and this draft asked for it. Off by default; a new draft starts without it. */
function acCtxWebMemOn() {
  return !!acCtxDraft().webMem && acCtxWebMemOffered();
}

/** ...and this draft asked for it, but the search with it can't run now (Codex 4B finding 2). */
function acCtxWebMemLost() {
  return !!acCtxDraft().webMem && !acCtxWebMemOffered();
}

const AC_WEBMEM_LOST = 'This message asked for a memory excerpt with a web search, and that search can\u2019t run now. Nothing was sent. Turn the web search back on, or untick Use a memory excerpt to send it as usual.';
const AC_WEBMEM_ALLOW = 'A memory excerpt goes with this web search only if you allow it for this message. Allow it, or remove it.';

/** A message whose context is Vault search results (alone, or with the editor part). */
function acCtxVaultDependent(res) {
  return !!res && (res.mode === 'vaultSearch' || (res.mode === 'mixed' && !res.files));
}

/** Current document (the selection marked in it), or its selected text only. */
function acCtxEditorFor(d, selOnly) {
  if (!d) return { items: [], note: 'No document is open.', blocked: selOnly };
  // The editor's selection is read as it is now (a collapsed one means there is none).
  if (acCtxSurface() === 'editor' && layoutMode !== 'preview-only') acCtxCapture();
  const sel = acCtxSelection(d);
  if (selOnly) {
    if (!sel) return { items: [], note: 'Select text in the document, or turn off Include selected text only.', blocked: true };
    return { items: [acCtxEditorItem(d, 'selection', sel.text)], note: '' };
  }
  const item = acCtxEditorItem(d, 'document', acCtxDocText(d));
  if (sel && sel.placed) item.sel = [sel.start, sel.end];
  return { items: [item], note: sel && !sel.placed ? 'The selection can\u2019t be placed exactly in the document text, so it isn\u2019t marked.' : '' };
}

/** What a held Vault question is waiting for. */
function acCtxVaultWait(res, v) {
  const q = acCtx.search;
  if (!settings.vaultRoot) return 'This message asks about your Vault, and no Vault folder is open. Open one, or choose another context.';
  if (v.mine && (q.running || q.done)) return q.note;
  return 'Searching your Vault for \u201c' + acVqShow(res.query || q.query) + '\u201d\u2026';
}

/** v2.4.2 (NMD-241-03): every open tab (current tab first) with its current text, for the
 *  backend to rank; a tab cut to the limits is marked, so the scan reads as partial. Never with
 *  write access to the whole text (aeAttachFull skips scan items). */
function acCtxScanTabs(order, query) {
  let room = AC_CTX_SCAN_TOTAL;
  const items = [];
  for (const x of order.slice(0, AC_CTX_SCAN_TABS)) {
    const t = String(acCtxDocText(x) || '');
    if (room <= 0 && t.length) break;
    const it = acCtxEditorItem(x, 'document', '');
    it.text = acCtxCut(t, Math.min(AC_CTX_SCAN_CHARS, room));
    it.clipped = it.text.length < t.length;
    it.scan = true;
    room -= it.text.length;
    items.push(it);
  }
  return { items, note: '', scan: { query: String(query).slice(0, 500), open: order.length } };
}

function acCtxItemsFor(res) {
  const changed = acCtxCheckRoot();
  const d = typeof getActive === 'function' ? getActive() : null;
  switch (res.mode) {
    case 'document':
      return acCtxEditorFor(d, !!res.selOnly);
    case 'selection':
      return acCtxEditorFor(d, true);
    case 'tabs': {
      const order = d ? [d, ...docs.filter((x) => x !== d)] : docs.slice();
      if (res.query) return acCtxScanTabs(order, res.query);
      const items = order.slice(0, AC_CTX_MAX_TABS).map((x) => acCtxEditorItem(x, 'document', acCtxDocText(x)));
      const more = order.length - items.length;
      return { items, note: more > 0 ? more + ' more tab' + (more === 1 ? ' is' : 's are') + ' not offered (only 8 sources fit).' : '' };
    }
    case 'vaultFiles':
      if (!acCtx.files.length) return { items: [], note: changed || 'Choose files with Add file… or right-click a file in the Vault > Attach to AI chat.' };
      return { items: acCtx.files.map((f) => ({ kind: 'vault', ref: f.ref })), note: changed };
    case 'mixed':
      if (res.files) {
        // Codex re-review 5: Current document (or its selected text) and the chosen Vault files,
        // as chosen in the composer; each can be taken out on its own.
        const e = acCtxEditorFor(d, !!res.selOnly);
        if (e.blocked) return e;
        const files = acCtx.files.map((f) => ({ kind: 'vault', ref: f.ref }));
        return { items: e.items.concat(files).slice(0, AC_CTX_MAX_FILES), note: changed || e.note };
      }
    // falls through: Automatic's document-and-Vault-search request
    case 'vaultSearch': {
      // A Vault question is held until its search found something to show (never sent without):
      // while it runs, and after a search that found nothing, stopped or could not run.
      const v = acCtxVaultFound();
      const found = v.found.map((f) => ({ kind: 'vault', ref: f.ref }));
      if (!found.length) return { items: [], note: changed || acCtxVaultWait(res, v), blocked: true };
      if (res.mode === 'vaultSearch') return { items: found, note: changed || v.note };
      const e = acCtxEditorFor(d, res.ed === 'selection');
      if (e.blocked) return e;
      return { items: e.items.concat(found).slice(0, AC_CTX_MAX_FILES), note: changed || e.note || v.note };
    }
    default:
      return { items: [], note: '' };
  }
}

/** Regenerate (v2.4.0): what the original message's scope would attach now, read as Send reads
 *  it, with that draft's removals. Vault sources are named by the references sent (the backend
 *  reads them again; the composition is compared). */
function acCtxItemsForScope(last) {
  const d = typeof getActive === 'function' ? getActive() : null;
  const mode = last.scope && last.scope.mode;
  const vault = last.items.filter((it) => it.kind === 'vault');
  let r;
  if (mode === 'document' || mode === 'selection') r = acCtxEditorFor(d, mode === 'selection');
  else if (mode === 'tabs') r = acCtxItemsFor({ mode: 'tabs', query: last.scope && typeof last.scope.query === 'string' ? last.scope.query : '' });
  else if (mode === 'vaultFiles' || mode === 'vaultSearch') r = { items: vault };
  else if (mode === 'mixed') {
    const ed = last.items.find((it) => it.kind === 'editor');
    const e = ed ? acCtxEditorFor(d, ed.part === 'selection') : { items: [] };
    r = { items: e.items.concat(vault), blocked: e.blocked };
  } else r = { items: [] };
  const rm = new Set(last.removed || []);
  // v2.4.0 Stage 3: memory again only as it went (the same message), while it is still on.
  const mem = last.items.find((it) => it.kind === 'memory');
  const items = r.items.filter((it) => !rm.has(it.kind + ':' + it.ref));
  // Stage 4B: an excerpt sent with a web search is never sent again without new consent
  // (acRegenerateWith holds before this).
  if (mem && acCtxMemoryOn() && !(last.scope && last.scope.webMemory)) items.push(mem);
  const ls = last.scope || {};
  return {
    items,
    blocked: !!r.blocked,
    scope: { mode, doc: d && ['document', 'selection', 'mixed'].includes(mode) ? d.id : '', auto: !!ls.auto, memoryConfirmed: typeof ls.memoryConfirmed === 'string' ? ls.memoryConfirmed : '', memoryEdit: !!ls.memoryEdit, webMemory: !!ls.webMemory, ...(r.scan || {}) },
  };
}

function acCtxKey(items) {
  return JSON.stringify(items);
}

/** v2.4.0 Stage 4A (Codex re-review): a request to change the memory file is prepared with the
 *  tab's whole text (aeAttachFull), so its grant is sealed with that text and the file on disk; an
 *  edit anywhere in the tab, even past what the preview shows, makes the preview stale. */
function acCtxPrepItems(items, scope) {
  return scope && scope.memoryEdit && typeof aeAttachFull === 'function' ? aeAttachFull(items) : items;
}

/** Works out what would be sent now and shows it. Resolves to true when it is shown. */
async function acCtxPrepare() {
  clearTimeout(acCtx.timer);
  acCtx.timer = 0;
  const seq = ++acCtx.seq;
  const draft = acCtxDraft();
  const { items, note, scope, res } = acCtxItems();
  acCtxAutoSearch(res);
  const at = acCtxFor();
  const sent = acCtxPrepItems(items, scope);
  // v2.4.1: prepared for the message as typed and the aliases it expands under (both bound).
  const al = acAlias();
  const key = acCtxKey({ items: sent, scope, at, draft: draft.id, typed: al.typed, akey: al.key });
  let comp = null;
  let problem = '';
  if (items.length) {
    // v2.4.0: bound to this draft; its length says whether it fits the model's limit (CTX-09).
    const draftChars = [...al.text].length;
    const web = typeof awEffective === 'function' && awEffective();
    try {
      comp = await invoke('cmd_ai_context_prepare', { items: sent, scope, conversationId: at.conv || null, draft: draft.id, draftChars, web, typed: al.typed });
    } catch (e) {
      problem = typeof e === 'string' ? e : 'The context could not be prepared.';
    }
    if (seq !== acCtx.seq) return false; // a newer one is on its way
    // Checked again after the preparation: another conversation, provider, model or draft, or
    // other items (an edit, another tab, a closed one, another selection) make it stale.
    // v2.4.1: so do another typed message or other aliases, for an expanded one (or one that
    // expands now).
    const now = acAlias();
    if (acCtx.draft !== draft || acCtxKey(acCtxFor()) !== acCtxKey(at) || acCtxKey(acCtxPrepItems(acCtxItems().items, scope)) !== acCtxKey(sent) || now.typed !== al.typed || (al.typed !== null && now.key !== al.key)) {
      acCtxSchedule();
      return false;
    }
  }
  if (seq !== acCtx.seq) return false;
  acCtx.stale = false;
  acCtx.comp = comp;
  acCtx.prep = (comp && comp.prep) || '';
  acCtx.prepAt = Date.now();
  acCtx.shownKey = comp || !items.length ? key : '';
  acCtx.shownItems = comp ? items : [];
  acCtx.shownScope = scope;
  acCtx.note = problem || note;
  acCtxRender();
  return true;
}

function acCtxSchedule() {
  if (!aiChat.on) return;
  if (acCtx.mode === 'none') return awSyncToggle();
  clearTimeout(acCtx.timer);
  acCtx.timer = setTimeout(acCtxPrepare, AC_CTX_PREVIEW_MS);
}

/** v2.4.1 (Codex review 1): an expanded message with nothing attached (an alias alone, or memory
 *  with no excerpt to send) is still prepared by the backend, which seals this exact expansion to
 *  this draft and the settings revision; Send carries the seal and admission consumes it. Resolves
 *  to { prep } or { error } (nothing is sent). */
async function acAliasPrep(scope, draft, al) {
  const conv = acCtxFor().conv;
  const web = typeof awEffective === 'function' && awEffective();
  let c = null;
  try {
    c = await invoke('cmd_ai_context_prepare', { items: [], scope, conversationId: conv || null, draft: draft.id, draftChars: [...al.text].length, web, typed: al.typed });
  } catch (e) {
    return { error: typeof e === 'string' && e ? e : AC_ALIAS_UNPREPARED };
  }
  const now = acAlias();
  if (acCtx.draft !== draft || acCtxFor().conv !== conv || now.raw !== al.raw || now.key !== al.key) return { error: AC_CTX_CHANGED };
  if (c.over) return { error: AC_ALIAS_OVER };
  if (!c.prep) return { error: AC_ALIAS_UNPREPARED };
  return { prep: c.prep };
}

/**
 * The context to send with a message: exactly what the preview shows. With an attachment it is
 * prepared again now and sent only when that reproduces the composition already shown for this
 * draft; otherwise (Send revealed it, or it changed) the preview is updated and the message waits
 * for another Send. Returns null when nothing may be sent.
 */
async function acCtxForSend() {
  const s = acEl('ai-status');
  const hold = (msg) => {
    acAnnounce(msg);
    s.textContent = msg;
    s.hidden = false;
    return null;
  };
  const draft = acCtxDraft();
  // v2.4.1: `text` is the message as sent (expanded), `raw` as typed; `typed` and `aliasRev` go to
  // the backend for an expanded message, which admits it only under the same aliases.
  const al = acAlias();
  const text = al.text;
  const alias = { raw: al.raw, typed: al.typed, aliasKey: al.key, aliasRev: typeof ai !== 'undefined' && ai.view ? ai.view.revision : null };
  const r = acCtxItems();
  if (r.blocked) {
    await acCtxPrepare();
    return hold(r.note);
  }
  const removed = [...draft.removed];
  // v2.4.1: with nothing attached, an expanded message goes only with its own prepared grant.
  const bare = async () => {
    if (al.typed === null) return { items: [], scope: r.scope, prep: '', draft: draft.id, text, removed, ...alias };
    const g = await acAliasPrep(r.scope, draft, al);
    return g.error ? hold(g.error) : { items: [], scope: r.scope, prep: g.prep, draft: draft.id, text, removed, ...alias };
  };
  if (!r.items.length) return bare();
  const was = draft.presented;
  if (!(await acCtxPrepare()) || acCtx.draft !== draft) return hold(AC_CTX_CHANGED);
  const now = acAlias();
  if (now.raw !== al.raw || now.key !== al.key) return hold(AC_CTX_CHANGED);
  const c = acCtx.comp;
  if (!c) return hold(acCtx.note || 'The context could not be prepared. Nothing was sent.');
  if (c.over) return hold(AC_CTX_OVER);
  // v2.4.0 Stage 3: memory alone, with nothing from it to send (no match, or a file problem shown
  // in the preview): the message goes without context.
  // Stage 4B (Codex 4B finding 2): a draft that asked for a memory excerpt waits when none may go
  // (the backend says why), until it is changed or the user unticks the excerpt.
  if (c.webMemoryHold) return hold(c.webMemoryHold);
  if (r.scope.webMemory && !c.sources.some((x) => x.kind === 'memory')) return hold(AC_CTX_CHANGED);
  if (!c.sources.length && r.items.every((x) => x.kind === 'memory')) return bare();
  // v2.4.0 Stage 3: the memory file as an attachment goes only with consent for this message.
  // Codex Stage 3 finding 2: the backend asks again (a new token) whenever the consent given no
  // longer names this draft, this memory file association and these files.
  if (c.memoryConfirm) return hold(r.scope.webMemory ? AC_WEBMEM_ALLOW : r.res.memEdit ? 'This message asks to change your memory file. Allow changes for this message, or choose a context.' : 'This attachment is your memory file. Allow it for this message, or remove it.');
  // Codex re-review 2: the backend may leave a Vault result out (gone, changed, too large); a
  // message that depends on Vault results waits when none of them is in the composition.
  if (acCtxVaultDependent(r.res) && !c.sources.some((x) => x.kind === 'vault')) return hold(AC_CTX_VAULT_GONE);
  if (acCtxCompKey(c) !== was) return hold(AC_CTX_CHANGED);
  return { items: acCtx.shownItems, scope: acCtx.shownScope, prep: acCtx.prep, comp: c, draft: draft.id, text, removed, ...alias };
}

/* ---------- the preview ---------- */

function acCtxSize(n) {
  return n < 1024 ? n + ' bytes' : (n / 1024).toFixed(n < 10240 ? 1 : 0) + ' KB';
}

function acCtxTags(s) {
  const t = [];
  if (s.kind === 'memory') t.push('memory excerpt (saved file)');
  else if (s.kind === 'vault') t.push(s.part === 'excerpt' ? 'excerpt' : 'Vault file');
  else t.push(s.part === 'selection' ? 'selected text only' : s.part === 'excerpt' ? 'excerpt' : 'document');
  if (s.memory && s.kind !== 'memory') t.push('your memory file');
  if (s.partial) t.push('partial search: other notes may also match');
  if (s.hidden) t.push('hidden folder');
  if (s.unsaved) t.push('unsaved');
  if (s.truncated) t.push('cut to fit');
  if (s.selection === 'marked') t.push('selection marked (' + s.selLines + ')');
  if (s.selection === 'cut') t.push('selection not marked: it is in the part cut off');
  return t;
}

/** v2.4.2 (NMD-241-03/04): what an Open Tabs scan covered, as the preview states it. */
function acCtxCoverage(c, lead) {
  const v = c && c.coverage;
  if (!v || v.kind !== 'tabs') return '';
  const what = '\u201c' + acVqShow(v.query) + '\u201d';
  if (!v.complete) return lead + v.examined + ' of ' + v.eligible + ' open tabs searched in full for ' + what + ': other tabs may also match';
  if (!v.matched) return lead + 'No open tab matches ' + what + ' (' + v.eligible + ' searched); the assistant is told so.';
  return lead + v.matched + ' of ' + v.eligible + ' open tabs match ' + what;
}

function acCtxRender() {
  const box = acEl('ai-ctx');
  if (!box) return;
  const draft = acCtxDraft();
  const res = acCtxRes();
  const mode = res.mode; // effective: with Automatic, what the message asks for
  acCtxRenderPick();
  // "Include selected text only": with Current document, while there is a valid selection (or the
  // box is ticked, so it can be cleared).
  const d = typeof getActive === 'function' ? getActive() : null;
  const so = acEl('ai-ctx-selonly-row');
  if (so) {
    so.hidden = !((acCtx.mode === 'document' || acCtx.mode === 'mixed') && (acCtx.selOnly || acCtxSelection(d)));
    acEl('ai-ctx-selonly').checked = acCtx.selOnly;
  }
  if (typeof awSyncToggle === 'function') awSyncToggle();
  // Stage 2: a Vault search shows Stop while it runs, and Retry after one that found nothing,
  // only part, or could not finish, for this message as it is.
  const q = acCtx.search;
  const vd = acCtxVaultDependent(res) && !(res.blocked && res.why === 'vault-query');
  acEl('ai-ctx-cancel').hidden = !q.running;
  acEl('ai-ctx-retry').hidden = !(vd && !q.running && q.done && q.outcome !== 'hits' && acCtxVaultFound().mine);
  // v2.4.0 Stage 3: Automatic with nothing named still shows memory going with the message.
  const memOnly = mode === 'none' && res.auto && (acCtxMemoryOn() || acCtxWebMemOn());
  // Stage 4B: the draft-only offer of one memory excerpt with a web search.
  const wr = acEl('ai-ctx-webmem-row');
  if (wr) {
    // Kept visible while this draft asks for the excerpt, so it can always be unticked.
    wr.hidden = !draft.webMem && (!acCtxWebMemOffered() || !!res.memEdit || res.why === 'memory-edit');
    acEl('ai-ctx-webmem').checked = !!draft.webMem;
  }
  const c = (mode === 'none' && !memOnly) || res.blocked ? null : acCtx.comp;
  draft.presented = c && c.sources.length ? acCtxCompKey(c) : '';
  const auto = res.auto ? 'Automatic: ' : '';
  const sum = acEl('ai-ctx-summary');
  const toggle = acEl('ai-ctx-toggle');
  const list = acEl('ai-ctx-list');
  if (res.blocked) {
    sum.textContent = auto + res.note;
  } else if (mode === 'none' && !(c && c.sources.length)) {
    sum.textContent = auto + (res.why === 'follow-up' ? 'nothing from your documents is sent; the conversation so far is.' : res.auto ? 'nothing from your documents is sent.' : 'Nothing from your documents is sent.');
  } else if (acCtx.stale && !c) {
    sum.textContent = auto + 'checking what goes with this message\u2026';
  } else if (c && c.sources.length) {
    sum.textContent =
      auto +
      c.sources.length + ' source' + (c.sources.length === 1 ? '' : 's') + ' ready to send · ' + acCtxSize(c.bytes) + ' of ' + acCtxSize(c.limit) +
      (c.skipped.length ? ' · ' + c.skipped.length + ' left out' : '') + (acCtx.note ? ' · ' + acCtx.note : '') + acCtxCoverage(c, ' · ') +
      (c.over ? ' · Too long for the model with this message: remove an attachment or shorten it.' : '');
  } else if (c && c.coverage && c.coverage.kind === 'tabs') {
    // v2.4.2 (NMD-241-03): no open tab matches; what was searched still goes with the message.
    sum.textContent = auto + acCtxCoverage(c, '').trim();
  } else {
    sum.textContent = auto + (acCtx.note || (c && c.skipped.length ? 'Nothing can be attached: see the details.' : 'Nothing is attached.'));
  }
  const has = !!(c && (c.sources.length || c.skipped.length));
  // v2.3.0 (005): with None the chip says so and the line below is noise; it stays the select's description.
  const quiet = mode === 'none' && !res.blocked && !(c && (c.sources.length || c.skipped.length));
  acEl('ai-ctx-sumrow').hidden = quiet;
  box.classList.toggle('ai-ctx-empty', quiet);
  const nc = acEl('ai-ctx-nocontext');
  if (nc) nc.hidden = !(c && c.sources.length);
  acEl('ai-ctx-chip').title = 'Context: ' + sum.textContent;
  // v2.4.0 Stage 3: an attachment that is the memory file waits for consent for this message.
  const mc = acEl('ai-ctx-memconfirm');
  if (mc) {
    mc.hidden = !(c && c.memoryConfirm);
    // Stage 4B: with a web search the excerpt itself is shown, with what the provider may do with it.
    const wm = !!(c && c.memoryConfirm && acCtxWebMemOn());
    const ex = wm ? c.sources.find((x) => x.kind === 'memory') : null;
    const pre = acEl('ai-ctx-memexcerpt');
    if (pre) {
      pre.hidden = !ex;
      pre.textContent = ex ? ex.text : '';
    }
    // Stage 4A: consent to changes is asked in its own words.
    acEl('ai-ctx-memconfirm-text').textContent = wm
      ? 'This excerpt from your AI memory file (' + (ex ? ex.name.replace(/^Memory: /, '') : 'memory') + ') would go with this web search. The search provider receives it and may use it to formulate searches. It is sent only if you allow it for this message.'
      : res.memEdit
      ? 'This message asks to change your AI memory file. The assistant can only propose changes to that file, for you to review: Apply puts them in its tab, and nothing is written until you save it.'
      : 'This attachment is your AI memory file. It is sent only if you allow it for this message.';
    acEl('ai-ctx-memallow').textContent = res.memEdit ? 'Allow changes for this message' : 'Allow for this message';
  }
  const mo = acEl('ai-ctx-memopen-row');
  if (mo) mo.hidden = !(res.blocked && res.memOpen);
  toggle.hidden = !has;
  toggle.setAttribute('aria-expanded', acCtx.open && has ? 'true' : 'false');
  toggle.textContent = acCtx.open && has ? 'Hide' : 'Show';
  list.hidden = !(acCtx.open && has);
  if (list.hidden) return list.replaceChildren();
  const rows = [];
  for (const s of c.sources) {
    const li = document.createElement('li');
    li.className = 'ai-ctx-item';
    const head = document.createElement('div');
    head.className = 'ai-ctx-head';
    const lab = document.createElement('span');
    lab.className = 'ai-ctx-label';
    lab.textContent = s.label;
    const name = document.createElement('span');
    name.className = 'ai-ctx-name';
    name.textContent = s.name + (s.folder ? ' (' + s.folder + ')' : '');
    name.title = name.textContent;
    const meta = document.createElement('span');
    meta.className = 'ai-ctx-meta';
    meta.textContent = acCtxTags(s).join(', ') + ' · ' + acCtxSize(s.bytes);
    head.append(lab, name, meta);
    if (s.kind === 'memory') {
      // Memory excerpts: all left out of this draft together.
      const rm = document.createElement('button');
      rm.type = 'button';
      rm.className = 'ai-ctx-remove';
      rm.dataset.key = 'memory:memory';
      rm.textContent = '✕';
      rm.title = 'Leave memory out of this message';
      rm.setAttribute('aria-label', 'Leave memory out of this message');
      head.appendChild(rm);
    } else if (s.ref) {
      // Chosen Vault files: taken off the list. Anything else: left out of this draft (v2.4.0).
      const rm = document.createElement('button');
      rm.type = 'button';
      rm.className = 'ai-ctx-remove';
      const chosen = mode === 'vaultFiles' || (res.files && s.kind === 'vault');
      if (chosen) rm.dataset.ref = s.ref;
      else rm.dataset.key = s.kind + ':' + s.ref;
      rm.textContent = '✕';
      rm.title = chosen ? 'Remove' : 'Leave out of this message';
      rm.setAttribute('aria-label', 'Remove ' + s.name);
      head.appendChild(rm);
    }
    li.appendChild(head);
    const det = document.createElement('details');
    const ds = document.createElement('summary');
    ds.textContent = 'Text to send';
    const pre = document.createElement('pre');
    pre.className = 'ai-ctx-text';
    // Text only, never markup. A marked selection is shown highlighted where it is.
    const f = Number.isInteger(s.selFrom) && Number.isInteger(s.selTo) && s.selFrom < s.selTo && s.selTo <= s.text.length ? [s.selFrom, s.selTo] : null;
    if (f) {
      const mark = document.createElement('mark');
      mark.className = 'ai-ctx-sel';
      mark.textContent = s.text.slice(f[0], f[1]);
      pre.append(document.createTextNode(s.text.slice(0, f[0])), mark, document.createTextNode(s.text.slice(f[1])));
    } else pre.textContent = s.text;
    det.append(ds, pre);
    li.appendChild(det);
    rows.push(li);
  }
  for (const k of c.skipped) {
    const li = document.createElement('li');
    li.className = 'ai-ctx-item skipped';
    li.textContent = 'Left out: ' + k.name + ': ' + k.reason;
    rows.push(li);
  }
  list.replaceChildren(...rows);
}

/* ---------- v2.4.0 Stage 2 (CTX-02/04): the paperclip menu ----------
 * One menu in the composer for what is attached: Automatic (the message decides), Selected text,
 * Current document, Open tabs, Vault files… (the native picker) and No context. A choice is for
 * the draft being written (manual precedence); its ✕ goes back to the default. */
const AC_CTX_LABELS = { auto: 'Automatic', none: 'No context', document: 'Current document', tabs: 'Open tabs', vaultFiles: 'Vault files', mixed: 'Current document + Vault files' };

function acCtxPickKey() {
  return acCtx.mode === 'document' && acCtx.selOnly ? 'selection' : acCtx.mode;
}

function acCtxRenderPick() {
  const k = acCtxPickKey();
  const lab = acEl('ai-ctx-pick-label');
  if (!lab) return;
  const files = acCtx.mode === 'vaultFiles' || acCtx.mode === 'mixed' ? ' (' + acCtx.files.length + ')' : '';
  lab.textContent = (k === 'selection' ? 'Selected text' : AC_CTX_LABELS[acCtx.mode] || 'Automatic') + files;
  for (const b of acEl('ai-ctx-menu').querySelectorAll('[data-mode]')) {
    if (b.getAttribute('role') === 'menuitemradio') b.setAttribute('aria-checked', b.dataset.mode === k || (k === 'mixed' && b.dataset.mode === 'document') ? 'true' : 'false');
  }
  acEl('ai-ctx-unpick').hidden = !acCtx.manual;
}

function acCtxMenuItems() {
  return [...acEl('ai-ctx-menu').querySelectorAll('[role^="menuitem"]')];
}

function acCtxMenu(open, focus) {
  const m = acEl('ai-ctx-menu');
  const b = acEl('ai-ctx-pick');
  if (!m || m.hidden === !open) return;
  m.hidden = !open;
  b.setAttribute('aria-expanded', open ? 'true' : 'false');
  if (open) {
    const items = acCtxMenuItems();
    const at = focus === 'last' ? items[items.length - 1] : items.find((x) => x.getAttribute('aria-checked') === 'true') || items[0];
    at.focus();
  } else if (focus) b.focus();
}

function acCtxMenuChoose(mode) {
  acCtxMenu(false, true);
  if (mode === 'vaultFiles') return acCtxPickFiles();
  if (mode === 'document') acCtx.selOnly = false;
  acCtxSetMode(mode, true);
}

/** ✕ on the choice: back to Settings' default (Automatic unless set otherwise), for this draft. */
function acCtxUnpick() {
  if (!acCtx.manual) return;
  acCtx.manual = false;
  acCtxApplyBase();
  acCtxPrepare();
  acEl('ai-ctx-pick').focus();
}

/** Sets the picker. `manual`: chosen for the draft being written (it overrides Automatic until
 *  that draft is sent or abandoned). */
function acCtxSetMode(mode, manual) {
  acCtxDraft();
  // A legacy "Selection" (Settings' default, or a saved choice) is Current document with selected
  // text only: never wider than before.
  if (mode === 'selection') {
    mode = 'document';
    acCtx.selOnly = true;
  }
  // Stage 2: a Vault search is asked for in the message (Automatic); there is no search mode.
  if (mode === 'vaultSearch') mode = 'auto';
  const was = acCtx.mode;
  acCtx.mode = ['auto', 'none', 'document', 'tabs', 'vaultFiles', 'mixed'].includes(mode) ? mode : 'none';
  if (manual) acCtx.manual = true;
  // 013: another context forgets the selection. Not when leaving Automatic (v2.4.0): it reads the
  // live selection itself, and it is where the picker returns after every message, so choosing a
  // context for the next one must not drop a selection still shown in the document.
  // Adding Vault files to Current document (or taking them all off again) keeps its selection.
  const sameEditor = ['document', 'mixed'].includes(was) && ['document', 'mixed'].includes(acCtx.mode);
  if (was !== acCtx.mode && was !== 'auto' && !sameEditor) acCtxClearSel();
  acCtx.comp = null;
  acCtx.shownKey = '';
  acCtx.shownItems = [];
  if (acCtx.mode === 'none') {
    acCtx.note = '';
    acCtxRender();
  } else acCtxPrepare();
}

/* ---------- Vault files and search ---------- */

function acCtxMerge(found) {
  const have = new Set(acCtx.files.map((f) => f.rel.toLowerCase()));
  for (const f of found) {
    if (acCtx.files.length >= AC_CTX_MAX_FILES) break;
    if (have.has(f.rel.toLowerCase())) continue;
    have.add(f.rel.toLowerCase());
    acCtx.files.push(f);
  }
}

/** Reads Vault files for the chat (checked on the Rust side) and adds them to the chosen files.
 *  auth: the authority captured before the picker opened (else now); the files are added only
 *  while it still holds after the read (Codex re-review 4). */
async function acCtxAddPaths(paths, auth) {
  if (!settings.vaultRoot) {
    showToast('Open a Vault folder first.', 3000);
    return;
  }
  if (auth && !acCtxAuthorityHolds(auth)) return showToast(AC_CTX_PICK_STALE, 5000);
  acCtxCheckRoot();
  const a = auth || acCtxAuthority();
  const root = settings.vaultRoot;
  // Codex re-review 5: with Current document chosen in the composer, chosen files are added to it
  // (Current document + Vault files) instead of replacing it.
  const combine = (acCtx.mode === 'document' && acCtx.manual) || acCtx.mode === 'mixed';
  let r;
  try {
    r = await invoke('cmd_ai_context_files', { root: vNorm(root), paths: paths.map(vNorm), hidden: settings.vaultHidden || [], hiddenFiles: settings.vaultHiddenFiles || [] });
  } catch (e) {
    if (!acCtxAuthorityHolds(a)) return;
    showToast(typeof e === 'string' ? e : 'The files could not be read.', 4000);
    return;
  }
  // The draft was sent or abandoned, the conversation, Vault folder or context changed: dropped.
  if (!acCtxAuthorityHolds(a) || settings.vaultRoot !== root) return showToast(AC_CTX_PICK_STALE, 5000);
  if (r.error) {
    showToast(r.error, 4000);
    return;
  }
  acCtx.root = acCtxVaultKey();
  if (combine && acCtx.mode === 'document') acCtx.files = []; // files chosen for an earlier message don't come along
  const before = acCtx.files.length;
  acCtxMerge(r.found);
  const added = acCtx.files.length - before;
  const left = r.skipped.map((s) => s.name + ' (' + s.reason + ')');
  if (r.found.length > added) left.push(r.found.length - added + ' already chosen or over the limit of ' + AC_CTX_MAX_FILES);
  if (left.length) showToast('Not attached: ' + left.join('; '), 5000);
  if (combine) {
    if (acCtx.mode !== 'mixed' && acCtx.files.length) acCtxSetMode('mixed', true);
    else acCtxPrepare();
  } else if (acCtx.mode !== 'vaultFiles') acCtxSetMode('vaultFiles', true);
  else acCtxPrepare();
}

async function acCtxPickFiles() {
  if (!settings.vaultRoot) {
    showToast('Open a Vault folder first.', 3000);
    return;
  }
  const auth = acCtxAuthority(); // Codex re-review 4: before the picker opens
  let picked;
  try {
    picked = await dialogApi.open({ multiple: true, defaultPath: vNorm(settings.vaultRoot), title: 'Attach Vault files to the AI chat' });
  } catch (_) {
    return;
  }
  if (!picked) return;
  if (!acCtxAuthorityHolds(auth)) return showToast(AC_CTX_PICK_STALE, 5000);
  const paths = (Array.isArray(picked) ? picked : [picked]).map((p) => (typeof p === 'string' ? p : p && p.path)).filter(Boolean);
  if (paths.length) await acCtxAddPaths(paths, auth);
}

/** The Vault's "Attach to AI chat" (a file row). Opens the panel to show what is attached. */
function aiAttachVaultFile(path) {
  if (!aiChat.on) return;
  if (!aiPanelVisible()) aiOpenPanel(false);
  acCtxAddPaths([path]);
}

/** Stage 2 (VLT-01/02): with Automatic, a Vault question searches the Vault for what it names,
 *  once per exact message revision (and draft and Vault folder), when the message settles. An edit
 *  meanwhile stops a search for the old revision. A search only prepares the preview: nothing is
 *  sent from here, and Send sends only what was shown. A search the user stopped stays stopped
 *  (Retry runs it again). */
function acCtxAutoSearch(res) {
  const q = acCtx.search;
  const want = !!(res && res.auto && !res.blocked && res.query && acCtxVaultDependent(res) && settings.vaultRoot);
  const mine = !!acCtx.draft && q.draft === acCtx.draft.id && q.root === acCtxVaultKey() && q.ask === acCtxAsk();
  if (q.running && q.auto && !(want && mine)) {
    invoke('cmd_ai_context_cancel', { gen: q.gen }).catch(() => {});
    q.gen++;
    q.running = false;
    q.done = false;
    q.note = '';
  }
  if (!want || (mine && (q.running || q.done))) {
    clearTimeout(acCtx.vtimer);
    acCtx.vtimer = 0;
    return;
  }
  if (acCtx.vtimer) return; // already waiting for this message to settle
  const ask = acCtxAsk();
  acCtx.vtimer = setTimeout(() => {
    acCtx.vtimer = 0;
    const r = acCtxRes();
    if (acCtxAsk() !== ask || !r.auto || r.blocked || !r.query || !acCtxVaultDependent(r)) return acCtxSchedule();
    acCtxSearch(r.query, true, r.byName);
  }, AC_CTX_VAULT_MS);
}

/** What a finished search found, said for the composer (and the screen reader). */
function acCtxOutcomeNote(r, query, byName) {
  const what = '\u201c' + acVqShow(query) + '\u201d';
  const n = (k, one, many) => k + ' ' + (k === 1 ? one : many);
  const hid = r.hiddenLeftOut ? ' Hidden items were left out.' : '';
  const limit = r.timedOut ? 'at the time limit' : 'at the search limits';
  // Codex Stage 2 review 3: files or folders that could not be read leave the result incomplete.
  const unread = r.readErrors && !r.timedOut && !r.limited;
  const stopped = unread ? 'could not read ' + n(r.readErrors, 'file or folder', 'files or folders') + ' in your Vault, so other notes may also match' : 'stopped ' + limit + ' before every note was read';
  switch (r.outcome) {
    case 'hits':
      return n(r.matched, 'note matches', 'notes match') + ' ' + what + (r.matched > r.found.length ? ', the best ' + r.found.length + ' attached as excerpts.' : ', attached as excerpts.') + hid;
    case 'partial':
      return 'Partial result: the search for ' + what + ' ' + stopped + '. ' + n(r.found.length, 'match found so far is', 'matches found so far are') + ' attached, marked as partial. Send them, or Retry.' + hid;
    case 'none':
      if (byName) return 'No note in your Vault is named exactly ' + what + '. Nothing is sent.' + hid;
      return 'No note in your Vault contains ' + what + '. Nothing is sent.' + hid;
    case 'incomplete':
      if (unread) return 'The search for ' + what + ' ' + stopped + '; it found no match in what it could read. Nothing is sent: Retry.';
      return 'The search for ' + what + ' stopped ' + limit + ' before every note was read, with no match so far. Nothing is sent: Retry, or look for something more specific.';
    case 'cancelled':
      return AC_CTX_SEARCH_STOPPED;
    case 'noEligible':
      return 'Your Vault has no notes that can be searched (hidden items and dot folders are left out). Nothing is sent.';
    case 'unreadable':
      return n(r.matched, 'note matches', 'notes match') + ' ' + what + ' but could not be read. Nothing is sent.';
    case 'unavailable':
    case 'query':
      return (r.error || 'The Vault could not be searched.') + ' Nothing is sent.';
    default:
      return (r.error || 'The Vault could not be searched.') + ' Nothing is sent.';
  }
}

const AC_CTX_SEARCH_STOPPED = 'Vault search stopped. Nothing is sent: Retry to search again.';

/** Searches the Vault for `query` for the message as it is now. `auto`: Automatic's own search. */
async function acCtxSearch(query, auto, byName) {
  const q = (typeof query === 'string' ? query : '').trim();
  if (!q) return;
  if (!settings.vaultRoot) {
    acCtx.search.note = 'Open a Vault folder first.';
    return acCtxPrepare();
  }
  acCtxCheckRoot();
  clearTimeout(acCtx.vtimer);
  acCtx.vtimer = 0;
  const draft = acCtxDraft().id;
  const root = acCtxVaultKey();
  const s = acCtx.search;
  const gen = ++s.gen;
  s.running = true;
  s.query = q;
  s.byName = !!byName; // a file name, looked up by name (Codex Stage 2 review 2)
  s.draft = draft;
  s.root = root;
  s.ask = acCtxAsk(); // Codex re-review 4/5: the exact message revision it was searched for
  s.found = [];
  s.done = false;
  s.outcome = '';
  s.auto = !!auto;
  s.note = 'Searching your Vault for \u201c' + q + '\u201d\u2026';
  acAnnounce(s.note);
  acCtxRender();
  let r = null;
  let err = '';
  try {
    r = await invoke('cmd_ai_context_search', { root: vNorm(settings.vaultRoot), query: q, byName: !!byName, hidden: settings.vaultHidden || [], hiddenFiles: settings.vaultHiddenFiles || [], gen });
  } catch (e) {
    err = typeof e === 'string' ? e : 'The search failed.';
  }
  if (gen !== s.gen) return; // replaced or stopped
  if (!acCtx.draft || acCtx.draft.id !== draft) return; // its draft was sent or abandoned (Codex re-review 2)
  if (acCtxVaultKey() !== root) {
    // Codex re-review 4: another Vault folder meanwhile; nothing from the old one is kept.
    acCtxDropSearch();
    return acCtxPrepare();
  }
  s.running = false;
  s.done = true;
  if (err || !r) {
    s.outcome = 'error';
    s.note = (err || 'The search failed.') + ' Nothing is sent.';
  } else {
    acCtx.root = acCtxVaultKey();
    s.outcome = r.outcome || (r.error ? 'unavailable' : r.found.length ? 'hits' : 'none');
    s.found = r.error ? [] : r.found;
    s.note = acCtxOutcomeNote(r, q, s.byName);
  }
  acAnnounce(s.note);
  acCtxPrepare(); // shows what would be sent; never sends
}

function acCtxStopSearch() {
  const s = acCtx.search;
  if (!s.running) return;
  const gen = s.gen;
  s.gen++;
  s.running = false;
  s.done = true;
  s.outcome = 'cancelled';
  s.found = [];
  s.note = AC_CTX_SEARCH_STOPPED;
  invoke('cmd_ai_context_cancel', { gen }).catch(() => {});
  acAnnounce(s.note);
  acCtxPrepare();
}

/** Retry: the same search again, for the message as it is now. */
function acCtxRetrySearch() {
  const r = acCtxRes();
  const own = !!(r.auto && r.query);
  const query = own ? r.query : acCtx.search.query;
  if (query) acCtxSearch(query, !!r.auto, own ? r.byName : acCtx.search.byName);
}

/* ---------- sources on messages, and citations ---------- */

/** The start event's sources, without text. A saved editor source carries its path and file
 *  identity from the backend (recorded when sent), never a path added here. */
function acCtxSourcesFrom(list) {
  if (!Array.isArray(list)) return [];
  return list.slice(0, 8).map((s) => {
    const o = Object.assign({}, s);
    delete o.text;
    return o;
  });
}

function acCiteButton(s) {
  const b = document.createElement('button');
  b.type = 'button';
  b.className = 'ai-cite';
  b.dataset.act = 'cite';
  b.dataset.label = s.label;
  b.textContent = s.label;
  const where = s.kind === 'memory' ? 'your memory file (' + s.name + ')' : s.kind === 'vault' ? s.rel || s.name : s.path || s.name;
  b.title = 'Open ' + where + (s.partial ? ' (from an incomplete Vault search)' : '');
  b.setAttribute('aria-label', 'Source ' + s.label + ': open ' + s.name);
  return b;
}

/**
 * Turns [S1] in a rendered reply into source buttons, for the labels attached to that message
 * only; any other [S...] stays plain text. Code is left as it is.
 */
function acLinkCitations(frag, sources) {
  if (!sources || !sources.length) return frag;
  const known = new Map(sources.map((s) => [s.label, s]));
  const walker = document.createTreeWalker(frag, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) => (n.parentElement && n.parentElement.closest('code, pre, a') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
  });
  const nodes = [];
  while (walker.nextNode()) if (/\[S\d{1,2}\]/.test(walker.currentNode.nodeValue)) nodes.push(walker.currentNode);
  for (const node of nodes) {
    const parts = node.nodeValue.split(/(\[S\d{1,2}\])/);
    const out = document.createDocumentFragment();
    for (const p of parts) {
      const m = /^\[(S\d{1,2})\]$/.exec(p);
      if (m && known.has(m[1])) out.appendChild(acCiteButton(known.get(m[1])));
      else if (p) out.appendChild(document.createTextNode(p));
    }
    node.replaceWith(out);
  }
  return frag;
}

function acSourceProblem(s, e) {
  const why = typeof e === 'string' ? e : 'It can’t be opened.';
  acAnnounce(why);
  showToast(why, 5000);
}

/** Opens a cited source in the main editor (focusing its tab if it's open), after checking it.
 *  The file's identity recorded with the citation is carried into the check: a Vault source is
 *  checked even when its tab is open (then focused, keeping any unsaved changes); a closed one is
 *  read through the handle that was checked, so a file put in its place is refused, not opened. */
async function acOpenSource(s) {
  if (!s) return;
  // v2.4.0 Stage 3: a memory excerpt (or the memory file attached as a document) opens the
  // memory file in the ordinary editor, only while it is still the file the citation came from
  // (Codex Stage 3 finding 2: checked by the backend from the citation's association tag).
  if (s.kind === 'memory' || s.memory) {
    let path;
    try {
      path = await invoke('cmd_ai_memory_source', { tag: s.memoryTag || '' });
    } catch (e) {
      return acSourceProblem(s, e);
    }
    return openPath(path);
  }
  const root = settings.vaultRoot ? vNorm(settings.vaultRoot) : '';
  const check = (source, read) => invoke('cmd_ai_source_open', { root, source, read });
  // Its tab, if open: focused as it is (openPath doesn't reload an open tab).
  const focusOpen = (path) => (docs.some((x) => x.path && samePath(x.path, path)) ? openPath(path) : null);
  const readAndOpen = async (source) => {
    let o;
    try {
      o = await check(source, true);
    } catch (e) {
      return acSourceProblem(s, e);
    }
    // A tab opened for it meanwhile is focused, never duplicated (openPath checks again too).
    return (await focusOpen(o.path)) || openPath(o.path, { data: o.data });
  };
  if (s.kind === 'vault') {
    if (!root) return acSourceProblem(s, '"' + s.name + '" is in a Vault folder, and no Vault folder is open.');
    const source = { kind: 'vault', ref: s.ref || '', vault: s.vault || '', rel: s.rel || '', fid: s.fid || '' };
    let o;
    try {
      o = await check(source, false);
    } catch (e) {
      return acSourceProblem(s, e);
    }
    return (await focusOpen(o.path)) || readAndOpen(source);
  }
  if (s.kind !== 'editor') return;
  // A saved document: its tab if open, otherwise the original file, checked by identity first
  // (and by the Vault rules when it is in the Vault). An unsaved one: its tab, only while that
  // same tab is still open.
  let d = s.path ? docs.find((x) => x.path && samePath(x.path, s.path)) : null;
  if (!d && s.doc) d = docs.find((x) => x.id === s.doc && (s.path ? !x.path || samePath(x.path, s.path) : tabTitle(x) === s.name));
  if (d) {
    setActiveTab(d.id);
    return d;
  }
  if (!s.path) return acSourceProblem(s, '"' + s.name + '" was an unsaved document that is no longer open.');
  return readAndOpen({ kind: 'editor', path: s.path, fid: s.fid || '' });
}

/* ---------- wiring ---------- */

function acCtxWire() {
  if (acCtx.wired) return;
  acCtx.wired = true;
  const pick = acEl('ai-ctx-pick');
  const menu = acEl('ai-ctx-menu');
  pick.addEventListener('click', () => acCtxMenu(menu.hidden));
  pick.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      acCtxMenu(true, e.key === 'ArrowUp' ? 'last' : '');
    }
  });
  menu.addEventListener('click', (e) => {
    const b = e.target.closest('[data-mode]');
    if (b) acCtxMenuChoose(b.dataset.mode);
  });
  menu.addEventListener('keydown', (e) => {
    const items = acCtxMenuItems();
    const i = items.indexOf(document.activeElement);
    const go = (k) => {
      e.preventDefault();
      items[(k + items.length) % items.length].focus();
    };
    if (e.key === 'ArrowDown') go(i + 1);
    else if (e.key === 'ArrowUp') go(i - 1);
    else if (e.key === 'Home') go(0);
    else if (e.key === 'End') go(items.length - 1);
    else if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      acCtxMenu(false, true);
    } else if (e.key === 'Tab') acCtxMenu(false);
  });
  document.addEventListener('mousedown', (e) => {
    if (!menu.hidden && !menu.contains(e.target) && !pick.contains(e.target)) acCtxMenu(false);
  });
  acEl('ai-ctx-unpick').addEventListener('click', acCtxUnpick);
  const nc = acEl('ai-ctx-nocontext');
  if (nc) nc.addEventListener('click', () => acCtxSetMode('none', true)); // this draft only
  // v2.4.0 Stage 4A: opens the memory file through the ordinary editor; the message is checked again.
  const mo = acEl('ai-ctx-memopen');
  if (mo) mo.addEventListener('click', async () => {
    const m = typeof aiChat !== 'undefined' && aiChat.config && aiChat.config.memory;
    if (!m || !m.path) return;
    await openPath(m.path);
    acCtxSchedule();
    acCtxRender();
  });
  // v2.4.0 Stage 3: consent to send the memory file as an attachment, for this draft only.
  const ma = acEl('ai-ctx-memallow');
  if (ma) ma.addEventListener('click', () => {
    // The token the backend offered for exactly this draft, association and file.
    const c = acCtx.comp;
    if (!c || !c.memoryConfirm) return;
    acCtxDraft().memoryOk = c.memoryConfirm;
    acCtxPrepare();
  });
  acEl('ai-ctx-toggle').addEventListener('click', () => {
    acCtx.open = !acCtx.open;
    acCtxRender();
  });
  acEl('ai-ctx-cancel').addEventListener('click', acCtxStopSearch);
  acEl('ai-ctx-retry').addEventListener('click', acCtxRetrySearch);
  acEl('ai-ctx-list').addEventListener('click', (e) => {
    const b = e.target.closest('.ai-ctx-remove');
    if (!b) return;
    if (b.dataset.key) acCtxDraft().removed.add(b.dataset.key);
    else {
      acCtx.files = acCtx.files.filter((f) => f.ref !== b.dataset.ref);
      // The last Vault file taken off Current document + Vault files: Current document again.
      if (acCtx.mode === 'mixed' && !acCtx.files.length) return acCtxSetMode('document', true);
    }
    acCtxPrepare();
  });
  // v2.4.0 Stage 4B: one memory excerpt with this search, for this draft only.
  const wmb = acEl('ai-ctx-webmem');
  if (wmb) wmb.addEventListener('change', (e) => {
    const d = acCtxDraft();
    d.webMem = !!e.target.checked;
    d.memoryOk = '';
    if (!d.webMem) d.removed.delete('memory:memory');
    acCtxPrepare();
  });
  acEl('ai-ctx-selonly').addEventListener('change', (e) => {
    acCtx.selOnly = !!e.target.checked;
    if (!acCtx.selOnly) acCtxClearSel(); // 013: turning it off forgets the selection
    acCtxPrepare();
  });
  // The selection is remembered as it changes, with where it is (the editor's is lost when the
  // chat box takes focus; the chat box's own selection never counts).
  document.addEventListener('selectionchange', () => {
    acHeldPaint();
    const a = document.activeElement;
    if (!(acCtxInEditor(a) || a === preview || (a && preview.contains(a)) || acCtxPreviewSel())) return;
    acCtxCapture();
    if (acCtx.mode === 'document' || acCtx.mode === 'auto') acCtxSchedule();
  });
  // 013: where the selection is being made (a preview that can't be edited takes no focus).
  editor.addEventListener('focus', () => (acCtx.surface = 'editor'));
  preview.addEventListener('mousedown', () => (acCtx.surface = 'preview'));
  preview.addEventListener('focus', () => (acCtx.surface = 'preview'));
  // Typing in a document, or switching tabs, updates what Current document / Open tabs would send.
  // An edit to the document also forgets the remembered selection (013).
  for (const el of [editor, preview])
    el.addEventListener('input', () => {
      if (el === preview || !acCtxInEditor(document.activeElement)) acCtxClearSel();
      if (acCtx.mode !== 'none') acCtxSchedule();
    });
  editor.addEventListener('select', () => {
    acCtxCapture();
    if (acCtx.mode === 'document' || acCtx.mode === 'auto') acCtxSchedule();
  });
  acEl('ai-input').addEventListener('focus', () => acCtx.mode !== 'none' && acCtxPrepare());
  // NMD-241-06: focus moving (to the chat box, back to the document, another view) repaints it.
  document.addEventListener('focusin', acHeldPaint);
  document.addEventListener('focusout', () => setTimeout(acHeldPaint, 0));
  // v2.4.0: with Automatic the message decides what is attached, and its length whether it fits.
  acEl('ai-input').addEventListener('input', acCtxInputChanged);
  const tabs = document.getElementById('tabbar');
  if (tabs) tabs.addEventListener('click', () => acCtx.mode !== 'none' && acCtxSchedule());
}

/** Settings were read or saved: the picker starts at Settings' default context. */
function acCtxSync(config) {
  acCtxWire();
  const on = !!(config && config.enabled);
  if (!on) {
    // The Rust side forgets every Vault source when the assistant is turned off.
    acCtx.files = [];
    clearTimeout(acCtx.vtimer);
    acCtx.search = { gen: acCtx.search.gen + 1, running: false, query: '', byName: false, found: [], note: '', draft: '', ask: '', root: '', done: false, outcome: '', auto: false };
    acCtx.last = null;
    acCtx.mode = 'none';
    acCtx.manual = false;
    acCtx.draft = null;
    acCtx.selOnly = false;
    acCtx.comp = null;
    acCtx.shownKey = '';
    acCtx.shownItems = [];
    acCtx.inited = false;
    acCtxRender();
    return;
  }
  // MIG-01: a former broad default (document, tabs, Vault) restores no grant: it is Automatic.
  const dc = config && config.defaultContext;
  acCtx.base = AC_CTX_BASES.includes(dc) ? dc : 'auto';
  if (!acCtx.inited) {
    acCtx.inited = true;
    acCtx.selOnly = false;
    acCtx.manual = false;
    acCtx.draft = acCtxNewDraft();
    acCtxSetMode(acCtx.base);
  }
  // v2.4.0 Stage 4B: turning memory off (even on again) or choosing another file voids the
  // consent this draft gave; it is asked for again.
  const m = config.memory || {};
  const mk = [!!m.enabled, m.path || '', m.assoc || ''].join('\u001f');
  if (acCtx.memKey !== undefined && acCtx.memKey !== mk && acCtx.draft) acCtx.draft.memoryOk = '';
  acCtx.memKey = mk;
  // v2.4.1: other aliases may change what the message says: the preview is worked out again.
  const ak = typeof akKey === 'function' ? akKey(config.aliases) : '';
  // Consent given for this draft's memory is asked for again (it was given for what the message
  // said under the old aliases).
  if (acCtx.aliasKey !== undefined && acCtx.aliasKey !== ak) {
    if (acCtx.draft) acCtx.draft.memoryOk = '';
    acCtxSchedule();
  }
  acCtx.aliasKey = ak;
}
