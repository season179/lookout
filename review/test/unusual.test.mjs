import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { chmodSync, mkdirSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { openRepo, search } from '../lib/git.mjs';
import { make } from './project.mjs';

test('unusual Git changes stay exact, and never get a small review', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  box.record(box.handoff().data);

  box.write('oracles/empty.txt', '');
  box.write('oracles/latin.txt', Buffer.from([0x63, 0x61, 0x66, 0xe9, 0x0a]));
  box.write('oracles/picture.bin', Buffer.from([0, 1, 2, 0, 255]));
  box.write('oracles/a "quoted"\tname.txt', 'x\n');
  chmodSync(join(box.repo, 'oracles/dates.md'), 0o755);
  symlinkSync('dates.md', join(box.repo, 'oracles/link'));
  box.git('add', '-A');
  mkdirSync(join(box.repo, 'oracles/module'));
  box.git('update-index', '--add', '--cacheinfo', `160000,${box.base},oracles/module`);
  box.git('rm', '-q', '--cached', 'src/c.js');
  box.git('commit', '-qm', 'unusual');
  box.git('clean', '-qf');

  box.cli('run');
  const next = box.handoff();
  assert.equal(next.code, 0, next.err);
  const { data } = next;
  assert.equal(data.scope, 'full');
  const reasons = data.reasons.join('\n');
  for (const [path, why] of [['latin.txt', 'not UTF-8'], ['picture.bin', 'binary'], ['name.txt', 'control character'], ['dates.md', 'mode changed'], ['link', 'a link'], ['module', 'a submodule'], ['src/c.js', 'deleted']])
    assert.ok(reasons.split('\n').some((line) => line.includes(path) && line.includes(why)), `${path}: ${why}\n${reasons}`);
  execSync(`git clone -q '${box.repo}' '${box.at('clone')}' && cd '${box.at('clone')}' && git checkout -q ${box.base} && git apply --index --binary '${data.patch}'`, { env: box.env });
  assert.equal(execSync(`git -C '${box.at('clone')}' write-tree`, { env: box.env, encoding: 'utf8' }).trim(), data.tree);
});

test('the search gives exact rows for any name, text and setting', (t) => {
  const box = make(t);
  const files = { 'docs/a\nb.txt': 'one\nWidget\n', 'docs/a:3:b.txt': 'x widget\0y', 'docs/é "q".txt': '  widget' };
  const head = box.commit(files);
  const expected = [{ path: 'docs/a\nb.txt', line: 2, text: 'Widget' }, { path: 'docs/a:3:b.txt', line: 1, text: 'x widget\0y' }, { path: 'docs/é "q".txt', line: 1, text: '  widget' }];
  const rows = () => search(openRepo(box.repo), 'widget', head);
  assert.deepEqual(rows(), expected);
  for (const [name, value] of [['grep.column', 'true'], ['color.grep', 'always'], ['color.grep.filename', 'red'], ['grep.lineNumber', 'false'], ['grep.fullName', 'false'], ['grep.extendedRegexp', 'true'], ['core.quotepath', 'true']]) {
    box.git('config', name, value);
    assert.deepEqual(rows(), expected, name);
  }
  assert.deepEqual(search(openRepo(box.repo), 'nothing-has-this', head), []);
});

test('a search row ends only at a line feed', (t) => {
  const box = make(t);
  const ends = { windows: 'widget;\r', 'old mac': 'a\rwidget\rb', 'line separator': 'a\u2028widget\u2028b', 'paragraph separator': 'a\u2029widget\u2029b', 'zero byte': 'a\0widget\0b', 'next line': 'a\u0085widget' };
  const head = box.commit(Object.fromEntries(Object.entries(ends).map(([name, text]) => [`docs/${name}\nx.txt`, `first\r\n${text}\nlast`])));
  const expected = Object.entries(ends).map(([name, text]) => ({ path: `docs/${name}\nx.txt`, line: 2, text }));
  const byPath = (a, b) => (a.path < b.path ? -1 : 1);
  assert.deepEqual(search(openRepo(box.repo), 'widget', head).sort(byPath), expected.sort(byPath));
});
