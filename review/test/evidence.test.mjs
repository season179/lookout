import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { FILES, byId, environment, make } from './project.mjs';


test('old, moved or changed evidence does not count', async (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.write('src/a.js', FILES['src/a.js'] + '// edit\n');
  const run = () => box.cli('run', '--only', 'a').data.results[0];
  assert.equal(run().action, 'ran');
  const job = run().job;
  const [key, turn] = job.split('/');
  const saved = execSync(`find '${box.at('state')}' -path '*${key}/${turn}.result.json'`, { encoding: 'utf8' }).trim();
  const alter = (change) => writeFileSync(saved, JSON.stringify({ ...JSON.parse(readFileSync(saved, 'utf8')), ...change }));
  const original = JSON.parse(readFileSync(saved, 'utf8'));
  for (const [change, why] of [
    [{ finishedAt: Date.now() + 3_600_000 }, /future/],
    [{ finishedAt: Date.now() - 13 * 3_600_000 }, /older than 12 hours/],
    [{ environment: { ...original.environment, 'node --version': 'v1.0.0' } }, /environment changed: node --version/],
    [{ environment: { ...original.environment, host: 'another-machine' } }, /environment changed: host/],
  ]) {
    alter({ ...original, ...change });
    const shown = box.cli('status');
    assert.match(byId(shown.data.focused, 'a').why, why);
    assert.equal(byId(shown.data.focused, 'a').ok, false);
  }
  alter({ finishedAt: Date.now() - 13 * 3_600_000 });
  assert.equal(run().action, 'ran', 'stale evidence is replaced');

  box.env.TOUCH = join(box.repo, 'src/a.js');
  box.write('src/a.js', FILES['src/a.js'] + '// again\n');
  const moved = run();
  assert.deepEqual([moved.state, moved.ok], ['void', false], 'inputs that move during a run make it void');
  delete box.env.TOUCH;
});
