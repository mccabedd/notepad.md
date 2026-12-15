// Checks npEscapeMarkdown() in ui/renderer.js: how text edited in the preview is written to the
// Markdown source. Each case gives the exact source wanted, and the source is rendered with the
// app's own marked (vendor) to check it shows the text exactly as typed, at the start of a line
// and in the middle of one.   node tests/check-preview-escape.js
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const root = path.join(__dirname, '..');
const renderer = fs.readFileSync(path.join(root, 'ui', 'renderer.js'), 'utf8');
const start = renderer.indexOf('function npEscapeMarkdown(');
const end = renderer.indexOf('\n}\n', start) + 3;
if (start < 0 || end < 3) { console.log('FAIL  npEscapeMarkdown not found in ui/renderer.js'); process.exit(1); }
const ctx = vm.createContext({ console });
vm.runInContext(renderer.slice(start, end) + '\n;globalThis.__esc = npEscapeMarkdown;', ctx, { filename: 'renderer.js' });
const markedCtx = vm.createContext({ console, exports: {}, module: { exports: {} } });
vm.runInContext(fs.readFileSync(path.join(root, 'ui', 'vendor', 'marked.min.js'), 'utf8'), markedCtx, { filename: 'marked.min.js' });
const marked = markedCtx.exports.marked || markedCtx.exports;
marked.setOptions({ gfm: true, breaks: true });

// [typed text, exact source wanted]
const cases = [
  ['Computer\\HKEY_CURRENT_USER\\Software', 'Computer\\HKEY_CURRENT_USER\\Software'],
  ['C:\\Program Files\\Example Vendor', 'C:\\Program Files\\Example Vendor'],
  ['%LOCALAPPDATA%\\Example Vendor', '%LOCALAPPDATA%\\Example Vendor'],
  ['\\\\care.local\\shared\\scans', '\\\\\\care.local\\shared\\scans'],
  ['\\\\care.local\\shared\\%USERNAME%', '\\\\\\care.local\\shared\\\\%USERNAME%'],
  ['C:\\Users\\me\\', 'C:\\Users\\me\\\\'],
  ['ends in a slash \\', 'ends in a slash \\\\'],
  ['snake_case and x_y and __init__ file', 'snake_case and x_y and \\_\\_init\\_\\_ file'],
  ['_not emphasis_', '\\_not emphasis\\_'],
  ['trailing_ and _leading', 'trailing\\_ and \\_leading'],
  ['*not bold* and **not strong**', '\\*not bold\\* and \\*\\*not strong\\*\\*'],
  ['5*3 and a*b*c', '5\\*3 and a\\*b\\*c'],
  ['2 * 3 = 6', '2 * 3 = 6'],
  ['literal \\* star', 'literal \\\\\\* star'],
  ['literal \\_ underscore', 'literal \\\\\\_ underscore'],
  ['[not a link](x)', '\\[not a link\\](x)'],
  ['`not code`', '\\`not code\\`'],
  ['# not a heading', '\\# not a heading'],
  ['- not a list', '\\- not a list'],
  ['+ not a list', '\\+ not a list'],
  ['1. not a list', '1\\. not a list'],
  ['> not a quote', '\\> not a quote'],
  ['=== not a heading line', '\\=== not a heading line'],
  ['naïve_café über_straße', 'naïve_café über_straße'],
  ['plain text', 'plain text'],
];

function decode(html) {
  return html.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
}
function shows(src) {
  // Whole line (block rules apply) and mid-line (after other text).
  const block = marked.parse(src).trim();
  const m = /^<p>([\s\S]*)<\/p>$/.exec(block);
  const inline = marked.parseInline('x ' + src);
  return { block: m && !/<[a-z]/i.test(m[1]) ? decode(m[1]) : null, inline: /<[a-z]/i.test(inline) ? null : decode(inline).slice(2) };
}

let fail = 0, n = 0;
function check(name, ok, detail) {
  n++;
  if (!ok) fail++;
  console.log((ok ? 'PASS  ' : 'FAIL  ') + name + (ok ? '' : '  ' + detail));
}
for (const [typed, want] of cases) {
  const got = ctx.__esc(typed);
  check('source of ' + JSON.stringify(typed), got === want, '(got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want) + ')');
  const r = shows(got);
  check('shows as typed, own line: ' + JSON.stringify(typed), r.block === typed, '(shows ' + JSON.stringify(r.block) + ')');
  check('shows as typed, mid-line: ' + JSON.stringify(typed), r.inline === typed, '(shows ' + JSON.stringify(r.inline) + ')');
}
console.log('PASS: ' + (n - fail) + '  FAIL: ' + fail);
process.exit(fail ? 1 : 0);
