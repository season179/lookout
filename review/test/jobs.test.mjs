import assert from 'node:assert/strict';
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { FILES, byId, make } from './project.mjs';
import { until } from './sandbox.mjs';

test('equal work has one owner, and needed repeats still run', async (t) => {
  const box = make(t);
  box.env.HOLD = box.at('hold');
  writeFileSync(box.at('hold'), '');
  box.write('src/a.js', FILES['src/a.js'] + '// edit\n');
  const rivals = Array.from({ length: 4 }, () => box.start('run', '--only', 'a', '--background'));
  const answers = (await Promise.all(rivals)).map((item) => item.data.results[0].action).sort();
  assert.deepEqual(answers, ['already running', 'already running', 'already running', 'started']);
  box.git('worktree', 'add', '-q', box.at('twin'), 'HEAD');
  writeFileSync(box.at('twin/src/a.js'), FILES['src/a.js'] + '// edit\n');
  const twin = box.cli('run', '--only', 'a', '--background', '--repo', box.at('twin'));
  assert.equal(twin.data.results[0].action, 'already running', 'another worktree with the same content does not repeat it');
  assert.equal(box.runs('a'), 1);
  rmSync(box.at('hold'));
  await until(() => box.cli('run', '--only', 'a').data.results[0].action === 'reused', 'the first run to finish');
  assert.equal(box.runs('a'), 1);

  // An import that the plan does not list still counts as an input.
  box.write('src/c.js', 'export const c = 5;\n');
  assert.equal(box.cli('run', '--only', 'a').data.results[0].action, 'ran');
  box.write('src/b.js', 'export const b = 7;\n');
  assert.equal(box.cli('run', '--only', 'a').data.results[0].action, 'reused', 'an unrelated edit does not');
  assert.equal(box.runs('a'), 2);

  box.write('src/a.js', 'BROKEN');
  assert.equal(box.cli('run', '--only', 'a').data.results[0].state, 'failed');
  const same = box.cli('run', '--only', 'a').data.results[0];
  assert.equal(same.action, 'not repeated');
  assert.equal(box.runs('a'), 3);
  assert.equal(box.cli('run', '--only', 'a', '--retry', 'the disk was full').data.results[0].state, 'failed');
  assert.equal(box.runs('a'), 4, 'a repeat with a reason runs');
  box.write('src/a.js', FILES['src/a.js']);
  assert.equal(box.cli('run', '--only', 'a').data.results[0].ok, true);
});

test('work on another machine has one reservation and needs a structured answer', (t) => {
  const box = make(t);
  box.commit({ 'oracles/dates.md': 'x\n' });
  const claim = (...rest) => box.cli('claim', '--check', 'faults', '--worker', 'wsl', ...rest);
  const mine = claim();
  assert.equal(mine.code, 0, mine.err);
  assert.equal(claim().data.state, 'running', 'a second agent cannot take it');
  assert.equal(box.cli('run').data.results.find((item) => item.id === 'faults').action, 'already running', 'this machine waits too');
  assert.match(byId(box.cli('status').data.focused, 'faults').why, /by wsl/);
  const finish = (answer) => {
    writeFileSync(box.at('answer.json'), JSON.stringify(answer));
    return box.cli('finish', '--job', mine.data.job, '--result', box.at('answer.json'));
  };
  const good = { ...mine.data.answer, host: 'wsl', evidence: 'results.json', partial: true, cases: { early: 'killed', late: 'killed' } };
  for (const [change, pattern] of [[{ head: box.base }, /answer has head/], [{ token: 'x' }, /answer has token/], [{ complete: false }, /not marked/], [{ exitCode: null }, /exit code/], [{ evidence: '' }, /evidence/]])
    assert.match(finish({ ...good, ...change }).err, pattern);
  assert.equal(finish(good).code, 0);
  assert.match(finish(good).err, /already has a result/);
  const handoff = box.handoff();
  assert.match(readFileSync(handoff.data.brief, 'utf8'), /Reported by wsl, not run on this machine/);
  assert.equal(box.runs('gaps'), 0);

  box.commit({ 'oracles/dates.md': 'y\n' });
  const lost = box.cli('claim', '--check', 'faults', '--worker', 'wsl');
  assert.equal(box.cli('release', '--job', lost.data.job, '--reason', 'the worker disappeared').code, 0);
  assert.equal(box.cli('run').data.results.find((item) => item.id === 'faults').action, 'ran');
});
