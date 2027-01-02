import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import test from 'node:test';
import { FAULTS, PLAN, byId, environment, make } from './project.mjs';

test('a check has a time limit, sees only declared variables, and belongs to one task', (t) => {
  const reads = (id, env) => ({ id, stage: 'focused', argv: ['node', '-e', 'process.exit(process.env.EXTRA ? 1 : 0)'], inputs: ['src/b.js'], environment: { commands: [['node', '--version']], env } });
  const box = make(t, { ...PLAN, checks: [{ ...PLAN.checks[0], timeoutMinutes: 0.01 }, reads('hidden', []), reads('shown', ['EXTRA']), ...PLAN.checks.slice(2)] });
  Object.assign(box.env, { HOLD: box.at('hold'), EXTRA: 'yes' });
  writeFileSync(box.at('hold'), '');
  box.commit({ 'src/a.js': "export const a = 'slow';\n", 'src/b.js': 'export const b = 2;\n' });
  const { results } = box.cli('run').data;
  assert.deepEqual([byId(results, 'a').state, byId(results, 'a').ok], ['timed out', false]);
  assert.equal(byId(results, 'hidden').ok, true, 'a variable that the plan does not name never reaches the check');
  assert.equal(byId(results, 'shown').ok, false);
  assert.match(box.handoff().err, /a: timed out/);

  assert.equal(box.cli('run', '--only', 'hidden').data.results[0].action, 'reused');
  assert.equal(box.cli('run', '--only', 'hidden', '--task', 'other').data.results[0].action, 'ran', 'another task has its own results');
});

test('a retry repeats only what failed, and a partial review still keeps its findings open', (t) => {
  const box = make(t);
  box.commit({ 'oracles/faults.json': JSON.stringify({ ...FAULTS, other: 'survived' }) });
  box.cli('run');
  const first = box.handoff().data;
  const finding = { id: 'F1', severity: 'blocking', topic: 'limits', title: 'A limit is wrong', where: 'oracles/dates.md:1', evidence: 'a probe' };
  assert.equal(box.record(first, { scope: 'partial', verdict: 'changes', findings: [finding] }).data.status, 'partial');
  assert.match(box.cli('status').data.blockers.join('\n'), /F1 is open/);
  const second = box.handoff().data;
  assert.deepEqual([second.scope, second.asked], ['full', [`${first.id}.F1`]]);
  box.record(second);

  const gaps = box.runs('gaps');
  assert.match(byId(box.cli('run', '--stage', 'final').data.results, 'all-faults').why, /not caught: other/);
  const again = box.cli('run', '--stage', 'final').data.results;
  assert.deepEqual(again.map((item) => item.action), ['reused', 'not repeated']);
  const retried = box.cli('run', '--stage', 'final', '--retry', 'the tool was updated').data.results;
  assert.deepEqual(retried.map((item) => item.action), ['reused', 'ran']);
  assert.deepEqual([box.runs('full'), box.runs('gaps') - gaps], [1, 2]);
  assert.equal(box.cli('run', '--stage', 'final', '--only', 'full', '--retry', 'the lead wants a second run').data.results[0].action, 'ran', 'a passed check repeats only by name');
});
