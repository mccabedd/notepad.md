// Checks ui/frontmatter.js (the preview) against tests/fixtures/frontmatter-contract.json, the same
// cases the Rust Vault search (src-tauri/src/vault/props.rs) is tested with, so both find the same
// Properties block.   node tests/check-frontmatter-contract.js
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const root = path.join(__dirname, '..');
const src = fs.readFileSync(path.join(root, 'ui', 'frontmatter.js'), 'utf8');
const ctx = vm.createContext({ console });
vm.runInContext(src + '\n;globalThis.__find = findFrontmatter;', ctx, { filename: 'frontmatter.js' });
const cases = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixtures', 'frontmatter-contract.json'), 'utf8'));
let fail = 0;
for (const c of cases) {
  const text = c.repeat ? c.text.replace('{R}', c.repeat.unit.repeat(c.repeat.count)) : c.text;
  const r = ctx.__find(text);
  const got = r.state === 'recognized' ? 'recognized:' + r.bodyStart : r.state;
  const ok = got === c.want;
  if (!ok) fail++;
  console.log((ok ? 'PASS  ' : 'FAIL  ') + c.name + (ok ? '' : '  (got ' + got + ', want ' + c.want + ')'));
}
console.log('PASS: ' + (cases.length - fail) + '  FAIL: ' + fail);
process.exit(fail ? 1 : 0);
