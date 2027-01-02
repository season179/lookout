import assert from 'node:assert/strict';
import { symlinkSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { openRepo, withSnapshot } from '../lib/git.mjs';
import { loadsOf } from '../lib/imports.mjs';
import { inputResolver } from '../lib/plan.mjs';
import { environment } from './project.mjs';
import { random, sandbox } from './sandbox.mjs';

// Each of these loads src/secret.js.
const LOADS = {
  plain: "import { a } from '@/secret';\n", effect: "import '@/secret';\n", multiline: "const later = import(\n  '@/secret'\n);\n", comment: "/* don't */ import { a } from '@/secret';\n",
  'inner comment': "import { a } from /* it's here */ '@/secret';\n", 'line comment': "import { a } // don't\n  from\n  // can't\n  '@/secret';\n", escaped: 'const q = "a\\""; import { a } from "@/secret";\n',
  jsx: "const x = <p>Don't</p>; export { a } from '@/secret';\n", regex: "const r = /['\"`]/; const s = require('@/secret');\n", star: "export * as s from '@/secret';\n", type: "/** @type {import('@/secret').A} */\nlet a;\n",
  template: 'const s = import(`@/secret`);\n', hint: "const s = import(/* @vite-ignore */ '@/secret');\n", mock: "vi.mock('@/secret');\n", joined: "import{a}from'@/secret'\n", reference: '/// <reference path="./secret.js" />\n',
  resolve: "const s = require.resolve('@/secret');\n", options: "const s = import('@/secret', { with: { type: 'json' } });\n", relative: "import { a } from './secret.js?raw';\n",
};
// The name in each of these is only known when the code runs.
const DYNAMIC = {
  variable: 'const s = (p) => import(p);\n', 'commented template': 'const s = (n) => import(/* @vite-ignore */ `./${n}.js`);\n', sum: "const s = (n) => import('./' + n);\n", require: 'const s = (n) => require(n);\n', alias: "const load = require;\nload('x');\n",
  glob: "const s = import.meta.glob('./*.js');\n", context: "const s = require.context('.', true);\n", created: "import { createRequire } from 'node:module';\nconst load = createRequire(import.meta.url);\n", 'escaped name': "import a from './sec\\u0072et.js';\n",
};
const QUIET = { words: "// switch from 'a' to 'b'\nconst x = Array.from('abc');\n", method: 'api.import(file);\n', text: "const note = './not-a-file';\n", url: 'const here = import.meta.url;\n', create: "import { createRequire } from 'node:module';\nconst require = createRequire(import.meta.url);\n" };

test('every way to load a file counts as an input, or makes every file count', () => {
  const secret = (text) => {
    const { needed, possible, unclear } = loadsOf(text, ['@/']);
    return { found: [...needed, ...possible].some((name) => /secret/.test(name)), unclear: Boolean(unclear) };
  };
  for (const [name, text] of Object.entries(LOADS)) assert.deepEqual(secret(text), { found: true, unclear: false }, name);
  for (const [name, text] of Object.entries(DYNAMIC)) assert.equal(secret(text).unclear, true, name);
  for (const [name, text] of Object.entries(QUIET)) assert.equal(secret(text).unclear, false, name);

  // Comments, line breaks and quotes around an import never hide it.
  const noise = [' ', '\n', '\t', "/* don't */", "// it's\n", '/* " */', '/* ` */', '/* from */', '/* import */', '/**/'];
  const lines = ["const a = 'x';\n", 'const b = "don\'t";\n', "const c = /['\"]/g;\n", 'const d = `it\'s ${a}`;\n', "const e = <p>Can't</p>;\n", '/* " */\n', "// '\n", 'const f = "\\"";\n', "const g = a / 2; // '\n"];
  const SEED = Number(process.env.SEED ?? 20270102);
  for (let seed = SEED; seed < SEED + 4000; seed += 1) {
    const next = random(seed);
    const pick = (items) => items[Math.floor(next() * items.length)];
    const gap = (least = 0) => Array.from({ length: least + Math.floor(next() * 3) }, () => pick(noise)).join('');
    const quote = pick(["'", '"']);
    const name = `${quote}@/secret${quote}`;
    const load = pick([() => `import${gap(1)}{ a }${gap()}from${gap()}${name}`, () => `import${gap()}(${gap()}${name}${gap()})`, () => `import${gap()}${name}`, () => `require${gap()}(${gap()}${name}${gap()})`, () => `export${gap(1)}*${gap()}from${gap()}${name}`, () => `import${gap(1)}type${gap(1)}A${gap(1)}from${gap()}${name}`])();
    const text = `${pick(lines)}${pick(lines)}${load};\n${pick(lines)}`;
    assert.ok(Object.values(secret(text)).some(Boolean), `SEED=${seed}: ${JSON.stringify(text)}`);
  }
});

test('inputs follow imports, and an unclear import widens them to every file', (t) => {
  const files = {
    'src/start.ts': "import { one } from './one.js';\nexport {\n  two,\n} from './two';\nconst later = () => import('./later');\n",
    'src/one.ts': "import '@/alias/deep';\n", 'src/two/index.ts': "import { ui } from '@work/ui/button';\n", 'src/later.tsx': "const data = new URL('./data.json', import.meta.url);\n",
    'src/data.json': '{}', 'src/alias/deep.ts': "import react from 'react';\nimport { join } from 'node:path';\nimport type { Node } from 'estree';\n", 'src/unused.ts': "import x from '@/alias/deep';\n",
    'packages/ui/package.json': '{ "author": { "name": "left-pad" }, "name": "@work/ui", "dependencies": { "react": "20", "@work/gone": "workspace:*" }, "devDependencies": { "@types/estree": "1" } }', 'packages/ui/button.ts': 'export const ui = 1;\n',
    'app.config.ts': "export default { include: ['src/**/*.ts'] };\n", 'README.md': 'text\n',
    'bad/alias.ts': "import x from '~/secret';\n", 'bad/folder.ts': "import x from 'src/one';\n", 'bad/missing.ts': "import x from './generated';\n", 'bad/dynamic.ts': 'const x = (name) => import(`./${name}.ts`);\n',
    'bad/undeclared.ts': "import x from 'utils';\n", 'bad/scoped.ts': "import x from '@app/secret';\n", 'bad/gone.ts': "import x from '@work/gone';\n", 'bad/nested.ts': "import x from 'left-pad';\n", 'bad/part.ts': "import './page.vue';\n", 'bad/page.vue': '<script>import x from "./x"</script>\n',
    'bad/text.ts': "const note = './not-a-file';\n", 'both/start.ts': "import './x';\n", 'both/x.ts': '', 'both/x/index.ts': '', 'both/x.js': '',
  };
  const box = sandbox(t, { files, plan: {} });
  symlinkSync('../src/unused.ts', join(box.repo, 'bad/link.ts'));
  symlinkSync('/etc/hosts', join(box.repo, 'bad/outside.ts'));
  const check = (inputs, change = {}) => ({ id: 'x', stage: 'focused', inputs, environment: {}, ...change });
  withSnapshot(openRepo(box.repo), (snapshot) => {
    const resolve = inputResolver({ aliases: { '@/': 'src/' } }, snapshot);
    const start = resolve(check(['src/start.ts']));
    assert.equal(start.whole, false, start.why);
    assert.deepEqual([...start.files].sort(), ['app.config.ts', 'packages/ui/button.ts', 'packages/ui/package.json', 'src/alias/deep.ts', 'src/data.json', 'src/later.tsx', 'src/one.ts', 'src/start.ts', 'src/two/index.ts']);
    for (const name of ['alias', 'folder', 'missing', 'dynamic', 'undeclared', 'scoped', 'gone', 'nested', 'part', 'outside']) assert.equal(resolve(check([`bad/${name}.ts`])).whole, true, name);
    assert.equal(resolve(check(['bad/text.ts'])).whole, false, 'ordinary text is not an import');
    assert.ok(resolve(check(['bad/link.ts'])).files.has('src/alias/deep.ts'), 'a link counts with its target');
    assert.deepEqual([...resolve(check(['both/start.ts'])).files].filter((path) => path.startsWith('both')).sort(), ['both/start.ts', 'both/x.js', 'both/x.ts', 'both/x/index.ts'], 'every file that the name could mean');
    assert.equal(resolve(check(['nothing/**'])).whole, true);
    assert.equal(resolve(check(undefined)).whole, true);
    assert.equal(resolve(check(['src/start.ts'], { environment: undefined })).whole, true, 'without an environment, nothing can be reused across commits');
    assert.equal(resolve(check(['src/start.ts'], { stage: 'final' })).whole, false, 'a final check can declare its inputs too');
    assert.equal(resolve(check(undefined, { stage: 'final' })).whole, true);
  });
});

test('a pass is not reused after a change to a file that it loads in an unusual way', (t) => {
  const names = ['multiline', 'comment', 'escaped'];
  const forms = { ...Object.fromEntries(names.map((name) => [name, LOADS[name]])), variable: DYNAMIC.variable };
  const box = sandbox(t, {
    files: { 'src/secret.js': 'export const a = 1;\n', 'src/other.js': 'export const o = 1;\n', ...Object.fromEntries(Object.entries(forms).map(([name, text]) => [`src/${name}.js`, text])) },
    plan: { schema: 1, aliases: { '@/': 'src/' }, checks: [...Object.keys(forms).map((name) => ({ id: name, stage: 'focused', argv: ['check', name], inputs: [`src/${name}.js`], environment })), { id: 'full', stage: 'final', argv: ['check', 'full'] }] },
  });
  const run = () => box.cli('run', ...Object.keys(forms).flatMap((name) => ['--only', name])).data.results.map((item) => item.action);
  assert.deepEqual(run(), ['ran', 'ran', 'ran', 'ran']);
  box.write('src/secret.js', 'export const a = 2;\n');
  assert.deepEqual(run(), ['ran', 'ran', 'ran', 'ran']);
  box.write('src/other.js', 'export const o = 2;\n');
  assert.deepEqual(run(), ['reused', 'reused', 'reused', 'ran'], 'an unclear import makes every file an input');
});
