import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { chmodSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { FILES, PLAN, byId, environment, make } from './project.mjs';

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

test('another PATH, HOME or tool folder makes a result stale', (t) => {
  const tool = { id: 'tool', stage: 'focused', argv: ['/bin/sh', '-c', 'myhelper'], inputs: ['src/b.js'], environment };
  const box = make(t, { ...PLAN, checks: [tool, ...PLAN.checks.slice(3)] });
  for (const [name, code] of [['one', 0], ['two', 1]]) {
    mkdirSync(box.at(name));
    writeFileSync(box.at(`${name}/myhelper`), `#!/bin/sh\nexit ${code}\n`);
    chmodSync(box.at(`${name}/myhelper`), 0o755);
  }
  const path = box.env.PATH;
  const use = (name) => (box.env.PATH = `${box.at(name)}:${path}`);
  const run = () => box.cli('run', '--only', 'tool').data.results[0];
  use('one');
  assert.deepEqual([run().action, run().action], ['ran', 'reused']);
  use('two');
  const other = run();
  assert.deepEqual([other.action, other.ok], ['ran', false], 'the program in the script comes from another folder now');
  use('one');
  assert.equal(run().ok, true);
  for (const name of ['HOME', 'NVM_DIR', 'PNPM_HOME', 'LC_CTYPE', 'TMPDIR']) {
    const before = box.env[name];
    box.env[name] = box.at('one');
    assert.equal(run().action, 'ran', name);
    if (before === undefined) delete box.env[name];
    else box.env[name] = before;
    assert.equal(run().action, 'ran', name);
  }
});

test('a missing environment file makes only its own check stale', (t) => {
  const box = make(t);
  const file = box.at('dependencies.lock');
  writeFileSync(file, 'one');
  box.savePlan({ ...PLAN, checks: [{ ...PLAN.checks[0], environment: { ...environment, files: [file] } }, ...PLAN.checks.slice(1)] });
  box.commit({ 'src/a.js': 'export const a = 3;\n', 'src/b.js': 'export const b = 3;\n' });
  assert.equal(box.cli('run').code, 0);
  rmSync(file);
  const status = box.cli('status');
  assert.equal(status.code, 3, status.err);
  assert.equal(byId(status.data.focused, 'a').state, 'stale');
  assert.match(byId(status.data.focused, 'a').why, /environment file .*dependencies\.lock is missing/);
  assert.equal(byId(status.data.focused, 'b').ok, true);
  assert.deepEqual(box.cli('select').data.checks.map((item) => item.state), ['stale', 'passed']);
  const again = box.cli('run');
  assert.equal(again.code, 3);
  assert.deepEqual(again.data.results.map((item) => item.action), ['refused', 'reused']);
  assert.match(box.handoff().err, /a: stale/);
});
