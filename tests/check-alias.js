// v2.4.1 Keyword Aliases: the page's rules (ui/ai-alias.js) against the vectors alias.rs reads too.
// Run: node tests/check-alias.js
const path = require('path');
const fs = require('fs');
const ak = require(path.join(__dirname, '..', 'ui', 'ai-alias.js'));
const v = JSON.parse(fs.readFileSync(path.join(__dirname, 'alias-vectors.json'), 'utf8'));
let pass = 0, fail = 0;
const ok = (c, name) => { if (c) pass++; else { fail++; console.log('FAIL', name); } };
for (const c of v.resolve) ok(ak.akResolve(c.text, c.aliases) === c.effective, 'resolve: ' + c.name);
for (const c of v.validate) ok((ak.akValidate(c.aliases.items) === null) === c.ok, 'validate: ' + c.name);
// Codex v2.4.1 review 2: the settings file keeps exactly what alias.rs from_saved keeps (each entry
// checked as the page checks it at Save), and every kept keyword can be invoked.
for (const c of v.sanitize) {
  const seen = new Set();
  const kept = [];
  for (const it of c.saved.items) {
    if (!it || typeof it.keyword !== 'string' || typeof it.instruction !== 'string') continue;
    if (ak.akKeywordError(it.keyword) || ak.akInstructionError(it.instruction) || seen.has(ak.akFold(it.keyword))) continue;
    seen.add(ak.akFold(it.keyword));
    kept.push(it);
  }
  ok(JSON.stringify(kept.map((x) => x.keyword)) === JSON.stringify(c.kept), 'sanitize: ' + c.name);
  const a = { enabled: true, items: kept };
  ok(kept.every((x) => ak.akResolve(x.keyword + ' x', a) === x.instruction + ' x'), 'sanitize, every kept keyword invokable: ' + c.name);
}
for (const q of ['"', "'", '`', '\u2018', '\u2019', '\u201c', '\u201d', '\u201e', '\u00ab', '\u00bb', '\u2039', '\u203a']) {
  ok(ak.akKeywordError(q + 'tldr') !== '', 'quoted keyword refused: ' + q);
  ok(ak.akResolve(q + 'tldr x', { enabled: true, items: [{ keyword: q + 'tldr', instruction: 'WRONG' }] }) === null, 'quoted word literal: ' + q);
}
// Limits measured as alias.rs measures them (characters, UTF-8 bytes).
ok(ak.akKeywordError('😀'.repeat(64)) === '', '64 astral characters is a 64-character keyword');
ok(ak.akKeywordError('😀'.repeat(65)) !== '', '65 astral characters is too long');
ok(ak.akInstructionError('é'.repeat(2048)) === '', '4096 UTF-8 bytes');
ok(ak.akInstructionError('é'.repeat(2048) + 'x') !== '', '4097 UTF-8 bytes');
ok(ak.akInstructionError('a\r\nb') !== '', 'carriage return refused as in alias.rs');
ok(ak.akKeywordError('a\u0085b') !== '', 'NEL refused');
const many = Array.from({ length: 40 }, (_, n) => ({ keyword: 'k' + n, instruction: 'x'.repeat(4000) }));
ok(ak.akValidate(many) && /128 KB/.test(ak.akValidate(many).message), 'total cap');
ok(ak.akValidate(Array.from({ length: 129 }, (_, n) => ({ keyword: 'k' + n, instruction: 'x' }))) !== null, '129 aliases refused');
// The expansion is applied once: an instruction that starts with a keyword is not expanded again.
const a = { enabled: true, items: [{ keyword: 'a', instruction: 'b then' }, { keyword: 'b', instruction: 'never' }] };
ok(ak.akResolve('a x', a) === 'b then x', 'one expansion per message');
ok(ak.akKey({ enabled: false, items: a.items }) === '' && ak.akKey(a) !== '', 'key empty when nothing can expand');
console.log(`PASS ${pass} / FAIL ${fail}`);
process.exit(fail ? 1 : 0);
