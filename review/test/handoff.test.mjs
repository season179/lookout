import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { byId, make, sha } from './project.mjs';
import { until } from './sandbox.mjs';

test('a candidate goes from edits to ready through the public commands', async (t) => {
  const box = make(t);
  box.write('src/a.js', "import { c } from './c.js';\nexport const a = c + 1;\n");
  const selected = box.cli('select');
  assert.deepEqual(selected.data.checks.map((item) => item.id), ['a'], 'only the affected check is selected during edits');
  assert.equal(box.runs(), 0, 'select runs nothing');

  const first = box.cli('run');
  assert.equal(first.code, 0, first.err);
  const head = box.commit({ 'image.bin': Buffer.from([0, 255, 1, 2, 0]), 'src/with space.js': 'export {};\n' });
  const again = box.cli('run');
  assert.equal(byId(again.data.results, 'a').action, 'reused', 'the commit has the same inputs, so the result counts');
  assert.equal(box.runs('a'), 1);

  const early = box.cli('run', '--stage', 'final');
  assert.equal(early.code, 2);
  assert.match(early.err, /wait for green focused checks and an independent approval/);
  assert.equal(box.runs('full'), 0);

  const ready = box.handoff('--inline');
  assert.equal(ready.code, 0, ready.err);
  const { data } = ready;
  const patch = readFileSync(data.patch);
  assert.equal(data.head, head);
  assert.equal(sha(patch), data.patchSha256);
  const brief = readFileSync(data.brief, 'utf8');
  for (const part of [box.base, head, data.patchSha256, data.id, 'The independent verdict is pending', '`full`: **not run**', '`all-faults`: **not run**', 'GIT binary patch'])
    assert.ok(brief.includes(part), `the brief has ${part}`);
  const command = /```sh\n(.+)\n```/.exec(brief)[1];
  assert.equal(execSync(command.replace('| shasum -a 256', ''), { cwd: box.repo, env: box.env, maxBuffer: 1e8 }).equals(patch), true, 'the command in the brief gives the same bytes');
  const clone = box.at('clone');
  execSync(`git clone -q '${box.repo}' '${clone}' && cd '${clone}' && git checkout -q ${box.base} && git apply --index --binary '${data.patch}' && git write-tree`, { env: box.env });
  assert.equal(execSync(`git -C '${clone}' write-tree`, { env: box.env, encoding: 'utf8' }).trim(), data.tree, 'the patch rebuilds the head in another clone');

  const waiting = box.cli('status');
  assert.equal(waiting.code, 3);
  assert.equal(waiting.data.reviewable, true);
  assert.equal(waiting.data.ready, false);
  assert.equal(box.record(data).code, 0);
  assert.equal(box.cli('status').data.approved, true);
  assert.equal(box.cli('status').data.ready, false, 'approval alone is not ready');

  const background = box.cli('run', '--stage', 'final', '--background');
  assert.equal(background.code, 0, background.err);
  assert.deepEqual(background.data.results.map((item) => item.action), ['started', 'started']);
  await until(() => box.cli('status').code === 0, 'the final checks to finish in the background');
  assert.deepEqual(box.cli('status').data.blockers, []);
  assert.deepEqual(box.cli('run', '--stage', 'final').data.results.map((item) => item.action), ['reused', 'reused']);
  assert.equal(box.runs('full'), 1, 'a final check runs once for a candidate');
  assert.equal(box.cli('verify', '--bundle', data.folder).code, 0);

  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  const objects = box.git('count-objects', '-v');
  const stale = box.cli('status');
  assert.equal(stale.code, 3);
  assert.match(stale.data.blockers.join('\n'), /No review of/);
  assert.equal(stale.data.finals.every((item) => !item.ok), true, 'old final results do not count for a new head');
  assert.equal(box.cli('verify', '--bundle', data.folder).code, 3);
  assert.equal(box.git('status', '--porcelain'), '', 'the repository stays clean');
  assert.equal(box.git('count-objects', '-v'), objects, 'the helper adds nothing to the object store');
});

test('a diff does not change with the settings of a user or repository', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n', '.gitattributes': '*.js diff=odd\n' });
  const plain = box.handoff();
  box.cli('run');
  const before = box.handoff();
  for (const [name, value] of [['diff.noprefix', 'true'], ['diff.external', 'false'], ['diff.odd.textconv', 'false'], ['diff.algorithm', 'patience'], ['diff.context', '9'], ['core.fsmonitor', box.at('bin/check')]]) box.git('config', name, value);
  assert.equal(plain.code, 2, 'the changed shared file needs its checks first');
  assert.equal(box.cli('verify', '--bundle', before.data.folder).code, 0);
});
