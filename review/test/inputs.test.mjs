import assert from 'node:assert/strict';
import test from 'node:test';
import { openRepo, withSnapshot } from '../lib/git.mjs';
import { inputResolver } from '../lib/plan.mjs';
import { sandbox } from './sandbox.mjs';

test('inputs follow imports, and an unclear import widens them to every file', (t) => {
  const files = {
    'src/start.ts': "import { one } from './one.js';\nexport {\n  two,\n} from './two';\nconst later = () => import('./later');\n",
    'src/one.ts': "import '@/alias/deep';\n", 'src/two/index.ts': "import { ui } from '@work/ui/button';\n", 'src/later.tsx': "const data = new URL('./data.json', import.meta.url);\n",
    'src/data.json': '{}', 'src/alias/deep.ts': "import react from 'react';\n", 'src/unused.ts': "import x from '@/alias/deep';\n",
    'packages/ui/package.json': '{ "name": "@work/ui" }', 'packages/ui/button.ts': 'export const ui = 1;\n',
    'app.config.ts': "export default { include: ['src/**/*.ts'] };\n", 'README.md': 'text\n',
    'bad/alias.ts': "import x from '~/secret';\n", 'bad/folder.ts': "import x from 'src/one';\n", 'bad/missing.ts': "import x from './generated';\n", 'bad/dynamic.ts': 'const x = (name) => import(`./${name}.ts`);\n',
    'bad/text.ts': "const note = './not-a-file';\n",
  };
  const box = sandbox(t, { files, plan: {} });
  const check = (inputs, change = {}) => ({ id: 'x', stage: 'focused', inputs, environment: {}, ...change });
  withSnapshot(openRepo(box.repo), (snapshot) => {
    const resolve = inputResolver({ aliases: { '@/': 'src/' } }, snapshot);
    const start = resolve(check(['src/start.ts']));
    assert.equal(start.whole, false, start.why);
    assert.deepEqual([...start.files].sort(), ['app.config.ts', 'packages/ui/button.ts', 'packages/ui/package.json', 'src/alias/deep.ts', 'src/data.json', 'src/later.tsx', 'src/one.ts', 'src/start.ts', 'src/two/index.ts']);
    for (const name of ['alias', 'folder', 'missing', 'dynamic']) assert.equal(resolve(check([`bad/${name}.ts`])).whole, true, name);
    assert.equal(resolve(check(['bad/text.ts'])).whole, false, 'ordinary text is not an import');
    assert.equal(resolve(check(['nothing/**'])).whole, true);
    assert.equal(resolve(check(undefined)).whole, true);
    assert.equal(resolve(check(['src/start.ts'], { environment: undefined })).whole, true, 'without an environment, nothing can be reused across commits');
    assert.equal(resolve(check(['src/start.ts'], { stage: 'final' })).whole, false, 'a final check can declare its inputs too');
    assert.equal(resolve(check(undefined, { stage: 'final' })).whole, true);
  });
});
