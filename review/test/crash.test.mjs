import assert from 'node:assert/strict';
import { execSync, spawn } from 'node:child_process';
import { existsSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { lifeOf, tickOf } from '../lib/jobs.mjs';
import { FILES, byId, make } from './project.mjs';
import { until } from './sandbox.mjs';

test('another start time never frees work that can still run', async (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.env.HOLD = box.at('hold');
  writeFileSync(box.at('hold'), '');
  box.write('src/a.js', FILES['src/a.js'] + '// clock\n');
  const run = () => box.cli('run', '--only', 'a', '--background').data.results[0];
  const { job } = run();
  const [key] = job.split('/');
  await until(() => box.runs('a') === 1, 'the check to start');
  const file = execSync(`find '${box.at('state')}' -path '*${key}/1.claim.json'`, { encoding: 'utf8' }).trim();
  const claim = JSON.parse(readFileSync(file, 'utf8'));
  // After a clock change, `ps` on Linux gives another start time for the same process.
  for (const started of ['Sat Jan  2 11:17:44 2027', null, 'tick undefined', `${claim.started}1`]) {
    writeFileSync(file, JSON.stringify({ ...claim, started }));
    assert.equal(run().action, 'already running', String(started));
    const { state, why } = byId(box.cli('status').data.focused, 'a');
    assert.equal(state, 'running');
    assert.match(why, started ? /another start time/ : /start time is unknown/);
    const refused = box.cli('release', '--job', job, '--reason', 'it looks gone');
    assert.equal(refused.code, 2);
    assert.match(refused.err, new RegExp(`ps -o pid,lstart,command -p ${claim.pid}"`));
    assert.doesNotMatch(refused.err, /\bkill\b|delete|remove/i, 'it can be another program, and the record is still needed');
    assert.ok(existsSync(file));
  }
  assert.equal(box.runs('a'), 1, 'the check never ran twice');
  rmSync(box.at('hold'));
  await until(() => byId(box.cli('status').data.focused, 'a').ok, 'the first run to finish');
  assert.equal(run().action, 'reused');
});

test('a start time that nobody can read never counts as a match', async () => {
  const group = spawn('sleep', ['60'], { detached: true, stdio: 'ignore' });
  try {
    const started = 'tick 7';
    const life = (saved, now) => lifeOf({ pid: group.pid, started: saved }, () => now);
    assert.equal(life(started, started), 'alive');
    for (const [saved, now] of [[null, null], [undefined, null], ['', ''], [started, null], [null, started]]) assert.match(life(saved, now), /^unclear: .* start time is unknown$/, `${saved} and ${now}`);
    assert.match(life(started, 'tick 8'), /^unclear: .* another start time$/);
  } finally {
    group.kill();
  }
  const fields = ['S', ...Array.from({ length: 30 }, (_, index) => index + 100)];
  for (const name of ['node', 'a b', 'x) S 1 (y', 'line\nbreak']) assert.equal(tickOf(`42 (${name}) ${fields.join(' ')}\n`), 'tick 118', name);
  for (const broken of ['', '42', '42 (node', '42 (node) S 1 2', `42 (node) ${fields.with(19, '').join(' ')}`, `42 (node) ${fields.with(19, '-1').join(' ')}`, `42 (node) ${fields.slice(0, 19).join(' ')}\n`]) assert.equal(tickOf(broken), null, JSON.stringify(broken));
});

test('a killed worker blocks a repeat while its child runs, and then frees the work', async (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  const run = () => box.cli('run', '--only', 'a').data.results[0];
  box.env.HOLD = box.at('hold');
  writeFileSync(box.at('hold'), '');
  box.write('src/a.js', FILES['src/a.js'] + '// crash\n');
  const started = box.cli('run', '--only', 'a', '--background').data.results[0];
  const [crashed] = started.job.split('/');
  const claimFile = execSync(`find '${box.at('state')}' -path '*${crashed}/1.claim.json'`, { encoding: 'utf8' }).trim();
  const before = box.runs('a');
  const { pid } = JSON.parse(readFileSync(claimFile, 'utf8'));
  await until(() => box.runs('a') >= before && execSync(`ps -ax -o pgid=`, { encoding: 'utf8' }).split('\n').filter((line) => Number(line) === pid).length > 1, 'the check to start');
  process.kill(pid, 'SIGKILL');
  await until(() => byId(box.cli('status').data.focused, 'a').why.includes('child still runs'), 'the worker to end');
  const orphan = box.cli('release', '--job', started.job, '--reason', 'the worker is gone');
  assert.deepEqual([orphan.code, /a child still runs/.test(orphan.err)], [2, true], orphan.err);
  assert.doesNotThrow(() => process.kill(-pid, 0), 'a refused release stops nothing');
  assert.equal(run().action, 'already running', 'the check itself still runs, so nothing repeats it');
  process.kill(-pid, 'SIGKILL');
  await until(() => byId(box.cli('status').data.focused, 'a').state === 'crashed', 'the child to end');
  rmSync(box.at('hold'));
  assert.equal(run().ok, true);

  writeFileSync(box.at('hold'), '');
  box.write('src/a.js', FILES['src/a.js'] + '// stop\n');
  const live = box.cli('run', '--only', 'a', '--background').data.results[0];
  const refused = box.cli('release', '--job', live.job, '--reason', 'wrong branch');
  assert.equal(refused.code, 2);
  const owner = Number(/kill (\d+)/.exec(refused.err)[1]);
  assert.equal(byId(box.cli('status').data.focused, 'a').state, 'running', 'a release never stops work');
  process.kill(owner, 'SIGTERM');
  await until(() => byId(box.cli('status').data.focused, 'a').state === 'cancelled', 'the job to stop');
});
