import assert from 'node:assert/strict';
import test from 'node:test';
import { environment } from './project.mjs';
import { finding, sandbox } from './sandbox.mjs';

const check = (id, ...inputs) => ({ id, stage: 'focused', argv: ['check', id], inputs, environment });
const FINAL = { id: 'full', stage: 'final', argv: ['check', 'full'], environment };
const ui = { id: 'ui', kind: 'code', paths: ['src/label.js', 'src/ghost.js'], callers: ['src/page.js'], evidence: 'Only the page shows them.' };
const PAGE = "import { label } from './label.js';\nexport const page = label;\n";
const FILES = {
  'src/label.js': "export const label = 'one';\n", 'src/ghost.js': "export const ghost = 'one';\n", 'src/page.js': PAGE,
  'oracles/price.oracle.js': 'export const law = 1;\n', 'oracles/extra.oracle.js': 'export const law = 1;\n', 'src/price.test.js': 'export const t = 1;\n', 'test.config.json': '{"include":"oracles/**"}\n',
};
/** The scope of the second review: the first one covers everything, and then \`repair\` is committed. */
const second = (t, { areas = [ui], checks = [check('unit', 'src/label.js', 'src/ghost.js', 'src/page.js')], files = {}, repair }) => {
  const box = sandbox(t, { files: { ...FILES, ...files }, plan: { schema: 1, areas, checks: [...checks, FINAL] } });
  box.commit({ 'docs/start.txt': 'x\n' });
  box.cli('run');
  box.record(box.handoff().data, { verdict: 'changes', findings: [finding('F1')] });
  box.commit(repair);
  box.cli('run');
  const { data, err } = box.handoff();
  assert.ok(data, err);
  return { scope: data.scope, reasons: data.reasons.join('\n') };
};
const label = { 'src/label.js': "export const label = 'two';\n" };
const ghost = { 'src/ghost.js': "export const ghost = 'two';\n" };

test('one covered file says nothing about another file of its area', (t) => {
  assert.equal(second(t, { repair: label }).scope, 'delta');
  const sibling = second(t, { checks: [check('unit', 'src/label.js')], repair: { ...label, ...ghost } });
  assert.equal(sibling.scope, 'full');
  assert.match(sibling.reasons, /No check is known to read src\/ghost\.js/);
  assert.match(sibling.reasons, /src\/ghost\.js has no confirmed impact evidence: the search found no file that uses it/);
});

test('a shared "covers" name, an unclear check and a test are no proof', (t) => {
  const oracle = { id: 'oracle', kind: 'checks', paths: ['oracles/**'], witness: { file: 'test.config.json', contains: 'oracles/**' }, evidence: 'Only the test runner loads these files.', covers: ['prices'] };
  const repair = { 'oracles/extra.oracle.js': 'export const law = 2;\n' };
  const named = second(t, { areas: [oracle], checks: [{ ...check('price', 'src/price.test.js'), covers: ['prices'] }], repair });
  assert.equal(named.scope, 'full');
  assert.match(named.reasons, /No check is known to read oracles\/extra\.oracle\.js/);
  assert.equal(second(t, { areas: [oracle], checks: [check('law', 'oracles/**')], repair }).scope, 'delta');
  const wide = second(t, { areas: [oracle], checks: [{ id: 'wide', stage: 'focused', argv: ['check', 'wide'], environment }], repair });
  assert.match(wide.reasons, /No check is known to read/, 'a check with unknown inputs can pass without reading the file');

  // Only a test names the changed file, so nobody knows who uses it in the product.
  const tested = second(t, { areas: [ui, oracle], files: { 'oracles/ghost.oracle.js': "import '../src/ghost.js';\n" }, repair: ghost });
  assert.equal(tested.scope, 'full');
  assert.match(tested.reasons, /src\/ghost\.js has no confirmed impact evidence/);
});

test('the content of a caller counts, not only its name', (t) => {
  for (const [line, risk] of [['checkPermission(label)', 'permissions'], ['setTimeout(() => label, 9)', 'timing'], ['retry(() => label)', 'recovery']]) {
    const result = second(t, { files: { 'src/page.js': `${PAGE}export const run = () => ${line};\n` }, repair: label });
    assert.equal(result.scope, 'full', line);
    assert.match(result.reasons, new RegExp(`is used in src/page\\.js, which touches ${risk}`));
  }
  // An attribute or a stray zero byte makes a file binary for Git. It is still a user of the change.
  for (const files of [{ '.gitattributes': 'src/other.js -diff\n', 'src/other.js': PAGE }, { 'src/other.js': `${PAGE}// \0\n` }]) {
    const hidden = second(t, { files, repair: label });
    assert.equal(hidden.scope, 'full');
    assert.match(hidden.reasons, /src\/label\.js is used outside its area, for example in src\/other\.js/);
  }
  const own = second(t, { files: { 'src/label.js': `${FILES['src/label.js']}${'// space\n'.repeat(9)}export const late = () => setTimeout(() => label, 9);\n` }, repair: { 'src/label.js': `${label['src/label.js']}${'// space\n'.repeat(9)}export const late = () => setTimeout(() => label, 9);\n` } });
  assert.match(own.reasons, /src\/label\.js touches timing/, 'the rest of the changed file uses the change too');

  // An area of tests that holds product code does not hide it: the product uses that file.
  const mislabeled = { id: 'tests', kind: 'checks', paths: ['src/page.js'], witness: { file: 'test.config.json', contains: 'oracles/**' }, evidence: 'They are tests.' };
  const hidden = second(t, { areas: [ui, mislabeled], files: { 'src/page.js': `${PAGE}export const run = () => checkPermission(label);\n`, 'src/start.js': "import './page.js';\n" }, repair: label });
  assert.equal(hidden.scope, 'full');
  assert.match(hidden.reasons, /src\/page\.js, which touches permissions/);
});
