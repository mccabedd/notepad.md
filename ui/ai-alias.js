/* ---------- AI Assistant: Keyword Aliases (v2.4.1) ----------
 * A message whose first word (after optional leading whitespace) is a keyword the user defined in
 * Settings > AI Assistant is sent with that word replaced by its instruction, once. The same rules
 * as src-tauri/src/ai/alias.rs (shared vectors: tests/alias-vectors.json); the backend checks the
 * expansion again when the message is prepared and admitted. An alias supplies text only. */

// Whitespace: exactly JavaScript's \s, spelled out so alias.rs can match it character for character.
const AK_WS = '\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff';
const AK_WS_RE = new RegExp('[' + AK_WS + ']');
const AK_LEAD_RE = new RegExp('^[' + AK_WS + ']*');
const AK_TRIM_RE = new RegExp('^[' + AK_WS + ']+|[' + AK_WS + ']+$', 'g');
const AK_CC_RE = /[\u0000-\u001f\u007f-\u009f]/;
const AK_CC_INSTR_RE = /[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/; // a line break (\n) and tab stay
// Quotation marks, straight and curly (alias.rs is_quote): a quoted first word is sent as typed.
const AK_QUOTE_RE = /^["'`\u2018\u2019\u201a\u201b\u201c\u201d\u201e\u201f\u00ab\u00bb\u2039\u203a]/;
const AK_MAX = 128;
const AK_MAX_KEYWORD = 64;
const AK_MAX_INSTRUCTION = 4096;
const AK_MAX_TOTAL = 128 * 1024;

/** The lookup form: lowercase, final sigma read as sigma (alias.rs fold). */
function akFold(s) {
  return String(s).toLowerCase().replace(/ς/g, 'σ');
}

function akBytes(s) {
  return new TextEncoder().encode(s).length;
}

function akKeywordError(k) {
  if (!k) return 'Enter a keyword for each alias.';
  if ([...k].length > AK_MAX_KEYWORD) return 'A keyword can be up to 64 characters.';
  if (AK_WS_RE.test(k) || AK_CC_RE.test(k)) return 'A keyword is one word: no spaces or line breaks.';
  if (AK_QUOTE_RE.test(k)) return "A keyword can't start with a quotation mark: a quoted word is always sent as typed.";
  return '';
}

function akInstructionError(i) {
  if (!String(i).replace(AK_TRIM_RE, '')) return 'Enter an instruction for each alias.';
  if (akBytes(i) > AK_MAX_INSTRUCTION) return 'An instruction can be up to 4 KB.';
  if (AK_CC_INSTR_RE.test(i)) return "An instruction can't contain control characters.";
  return '';
}

/** The whole list: the first problem as { index, field, message }, or null (alias.rs validate). */
function akValidate(items) {
  if (items.length > AK_MAX) return { index: AK_MAX, field: 'keyword', message: 'You can have up to 128 aliases.' };
  const seen = new Set();
  let total = 0;
  for (let n = 0; n < items.length; n++) {
    const it = items[n];
    const k = akKeywordError(it.keyword);
    if (k) return { index: n, field: 'keyword', message: k };
    const i = akInstructionError(it.instruction);
    if (i) return { index: n, field: 'instruction', message: i };
    const f = akFold(it.keyword);
    if (seen.has(f)) return { index: n, field: 'keyword', message: "Each keyword can be used once (capitals don't make a different keyword)." };
    seen.add(f);
    total += akBytes(it.instruction);
  }
  if (total > AK_MAX_TOTAL) return { index: items.length - 1, field: 'instruction', message: 'All instructions together can be up to 128 KB.' };
  return null;
}

/** The message as sent, or null when nothing expands (alias.rs resolve). The first word ends at
 *  the first whitespace, which stays: everything but that word is kept exactly as typed. */
function akResolve(text, aliases) {
  const a = aliases;
  if (!a || !a.enabled || !Array.isArray(a.items) || !a.items.length) return null;
  const t = String(text);
  const lead = t.match(AK_LEAD_RE)[0];
  const rest = t.slice(lead.length);
  const m = rest.search(AK_WS_RE);
  const end = m < 0 ? rest.length : m;
  const word = rest.slice(0, end);
  if (!word || AK_QUOTE_RE.test(word)) return null; // quoted: literal, whatever the list holds
  const w = akFold(word);
  const it = a.items.find((x) => x && typeof x.keyword === 'string' && akFold(x.keyword) === w);
  return it ? lead + it.instruction + rest.slice(end) : null;
}

/** What the aliases are now, for binding a pending result to them ('' when none can expand). */
function akKey(aliases) {
  const a = aliases;
  return a && a.enabled && Array.isArray(a.items) && a.items.length ? JSON.stringify(a.items) : '';
}

if (typeof module !== 'undefined') module.exports = { akResolve, akValidate, akFold, akKey, akKeywordError, akInstructionError };
