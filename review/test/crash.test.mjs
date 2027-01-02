import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
import test from 'node:test';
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
  for (const started of ['Sat Jan  2 11:17:44 2027', null, `${claim.started}1`]) {
    writeFileSync(file, JSON.stringify({ ...claim, started }));
    assert.equal(run().action, 'already running', String(started));
    const { state, why } = byId(box.cli('status').data.focused, 'a');
    assert.equal(state, 'running');
    assert.match(why, /another start time/);
    const refused = box.cli('release', '--job', job, '--reason', 'it looks gone');
    assert.equal(refused.code, 2);
    assert.match(refused.err, new RegExp(`ps -o pid,lstart,command -p ${claim.pid}"`));
  }
  assert.equal(box.runs('a'), 1, 'the check never ran twice');
  rmSync(box.at('hold'));
  await until(() => byId(box.cli('status').data.focused, 'a').ok, 'the first run to finish');
  assert.equal(run().action, 'reused');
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
