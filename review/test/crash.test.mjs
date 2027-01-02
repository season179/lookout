import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { FILES, byId, make } from './project.mjs';
import { until } from './sandbox.mjs';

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
  assert.equal(run().action, 'already running', 'the check itself still runs, so nothing repeats it');
  process.kill(-pid, 'SIGKILL');
  await until(() => byId(box.cli('status').data.focused, 'a').state === 'crashed', 'the child to end');
  rmSync(box.at('hold'));
  assert.equal(run().ok, true);

  writeFileSync(box.at('hold'), '');
  box.write('src/a.js', FILES['src/a.js'] + '// stop\n');
  const live = box.cli('run', '--only', 'a', '--background').data.results[0];
  assert.equal(box.cli('release', '--job', live.job, '--reason', 'wrong branch').code, 0);
  await until(() => byId(box.cli('status').data.focused, 'a').state === 'cancelled', 'the job to stop');
});
