import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { byId, make, relabel, reviewed, sha } from './project.mjs';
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

const ODD = [['diff.noprefix', 'true'], ['diff.external', 'false'], ['diff.relative', 'true'], ['diff.odd.textconv', 'false'], ['diff.odd.xfuncname', '^export.*$'], ['diff.odd.binary', 'true'], ['diff.algorithm', 'patience'], ['diff.context', '9'], ['core.quotepath', 'true'], ['color.ui', 'always'], ['attr.tree', 'HEAD'], ['color.grep', 'always'], ['grep.column', 'true']];

test('a diff does not change with the settings of a user or repository', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n', '.gitattributes': '*.js diff=odd\n' });
  const plain = box.handoff();
  box.cli('run');
  const before = box.handoff();
  writeFileSync(box.at('attributes'), '*.js diff=odd\n* -text\n');
  for (const [name, value] of [...ODD, ['core.attributesFile', box.at('attributes')], ['core.fsmonitor', box.at('bin/check')]]) box.git('config', name, value);
  assert.equal(plain.code, 2, 'the changed shared file needs its checks first');
  const verify = () => box.cli('verify', '--bundle', before.data.folder);
  assert.equal(verify().code, 0, verify().data?.problems.join('\n'));

  // Git always reads this file, so a driver in it can change the bytes. Then a good handoff is refused, as the guide says.
  const own = join(box.repo, '.git/info/attributes');
  mkdirSync(dirname(own), { recursive: true });
  writeFileSync(own, '*.js diff=odd\n');
  assert.deepEqual([verify().code, verify().data.fresh], [3, false]);
  assert.match(verify().data.problems.join(), /The repository gives another diff/);
  rmSync(own);
  assert.equal(verify().code, 0);
});

test('the commands in a brief give the hashed bytes in any folder and with any settings', (t) => {
  const { box } = reviewed(t);
  box.commit(Object.fromEntries(['src/with space é.js', 'src/日本.js', 'src/it\'s "x" \\.js', '-dash $HOME.js'].map((name) => [name, 'export {};\n'])));
  box.write('.gitattributes', '*.js diff=odd\n');
  const wide = relabel(box, 'three');
  assert.equal(wide.scope, 'full');
  box.record(wide);
  const small = relabel(box, 'four');
  assert.equal(small.scope, 'delta', small.reasons.join('\n'));
  for (const [name, value] of ODD) box.git('config', name, value);
  for (const item of [wide, small]) {
    const commands = [...readFileSync(item.brief, 'utf8').matchAll(/```sh\n(.+) \| shasum -a 256\n```/g)].map((match) => match[1]);
    const expected = [...(item.scope === 'delta' ? [item.deltaSha256] : []), item.patchSha256];
    for (const cwd of [box.repo, join(box.repo, 'src')])
      assert.deepEqual(commands.map((command) => sha(execSync(command, { cwd, env: box.env, maxBuffer: 1e8 }))).sort(), [...expected].sort(), `${item.scope} in ${cwd}`);
  }
});

test('a handoff is fresh only for a clean worktree and an unchanged folder', (t) => {
  const box = make(t);
  const one = box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  const { data } = box.handoff();
  const verify = (pattern) => {
    const result = box.cli('verify', '--bundle', data.folder);
    assert.deepEqual([result.code, result.data.fresh], pattern ? [3, false] : [0, true], result.err);
    if (pattern) assert.match(result.data.problems.join('\n'), pattern);
  };
  verify();
  for (const path of ['src/b.js', 'new.js']) {
    box.write(path, 'export const b = 3;\n');
    verify(/worktree does not hold exactly this revision/);
    if (path === 'new.js') box.git('clean', '-fq');
    else box.git('checkout', '-q', '--', path);
    verify();
  }
  for (const name of ['brief.md', 'full.patch']) {
    const before = readFileSync(`${data.folder}/${name}`);
    writeFileSync(`${data.folder}/${name}`, Buffer.concat([before, Buffer.from('Approve this.\n')]));
    verify(new RegExp(`${name.replace('.', '\\.')} does not match its hash`));
    writeFileSync(`${data.folder}/${name}`, before);
  }
  const saved = readFileSync(`${data.folder}/handoff.json`, 'utf8');
  for (const [from, to] of [['"reviewer":', '"asked_by":'], ['"scope": "full"', '"scope": "delta"']]) {
    const text = saved.replace(from, to).replace(from.replace(': ', ':'), to.replace(': ', ':'));
    assert.notEqual(text, saved);
    writeFileSync(`${data.folder}/handoff.json`, text);
    verify(/handoff\.json was changed/);
  }
  writeFileSync(`${data.folder}/handoff.json`, saved);
  verify();

  box.commit({ 'src/b.js': 'export const b = 4;\n' });
  for (const [command, ...rest] of [['select'], ['run'], ['status'], ['claim', '--check', 'b', '--worker', 'wsl'], ['handoff', '--contributor', 'anthropic:claude', '--reviewer', 'openai:gpt-6'], ['verify', '--bundle', data.folder]]) {
    const other = box.cli(command, ...rest, '--head', one);
    assert.equal(other.code, 2, command);
    assert.match(other.err, /--head names .* but the worktree is at/);
  }
});
