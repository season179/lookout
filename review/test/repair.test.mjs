import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { FAULTS, PLAN, byId, make } from './project.mjs';
import { AUTHOR, REVIEWER, finding } from './sandbox.mjs';

test('a repair keeps findings, builds on the right review and asks for a verdict on only the change', (t) => {
  const box = make(t);
  const first = box.commit({ 'oracles/faults.json': JSON.stringify({ ...FAULTS, early: 'survived' }), 'src/b.js': 'export const b = 2;\n' });
  const red = box.cli('run');
  assert.equal(red.code, 3);
  assert.match(byId(red.data.results, 'faults').why, /not caught: early/, 'exit code 0 does not hide the gap');
  assert.match(box.handoff().err, /not green/);
  assert.deepEqual(box.cli('select').data.repair, [{ suite: 'dates', faults: ['early'] }]);

  const second = box.commit({ 'oracles/faults.json': JSON.stringify({ ...FAULTS, extra: 'killed' }) });
  const repaired = box.cli('run');
  assert.deepEqual(byId(repaired.data.results, 'faults').repaired, ['early']);
  assert.equal(byId(repaired.data.results, 'b').action, 'reused');
  const one = box.handoff().data;
  assert.equal(one.scope, 'full');
  box.record(one, { verdict: 'changes', findings: [finding('F1', { where: 'oracles/dates.md:1' }), finding('F2', { severity: 'optional', title: 'A name is long' })] });

  box.commit({ 'oracles/dates.md': 'Dates, and their limits.\n' });
  box.cli('run');
  const two = box.handoff().data;
  assert.equal(two.prior.head, second);
  assert.match(box.handoff().err, /has no result yet/);
  box.cli('record', '--handoff', two.id, '--cancelled', 'a newer revision replaced it');

  const third = box.commit({ 'oracles/dates.md': 'Dates and all their limits.\n' });
  box.cli('run');
  const three = box.handoff('--explain', `${one.id}.F1=The limit is in the text now.`).data;
  assert.equal(three.prior.id, one.id, 'the cancelled review is skipped');
  assert.deepEqual(three.skipped, [{ id: two.id, head: two.head, why: 'it was cancelled' }]);
  assert.equal(three.scope, 'delta', three.reasons.join('\n'));
  const brief = readFileSync(three.brief, 'utf8');
  for (const part of ['fresh, independent verdict on **the change since', 'do not review that again', `\`${one.id}.F1\``, 'The limit is in the text now.', 'A name is long', '+Dates and all their limits.', second, third, one.patchSha256, three.patchSha256, three.deltaSha256])
    assert.ok(brief.includes(part), `the brief has ${part}`);
  assert.ok(brief.indexOf(`${one.id}.F2`) > brief.indexOf('Optional improvements'));

  const silent = box.record(three, { resolved: [] });
  assert.equal(silent.data.status, 'partial');
  assert.match(silent.data.reason, /does not answer/);
  const four = box.handoff().data;
  assert.deepEqual([four.scope, four.prior.id], ['delta', one.id], 'the partial review is skipped too');
  assert.equal(box.record(four).code, 0);
  assert.equal(box.cli('status').data.approved, true);

  // The reviewer writes a fix, so its company cannot review again.
  box.commit({ 'src/c.js': 'export const c = 2;\n' });
  box.cli('run');
  assert.match(box.cli('handoff', '--contributor', REVIEWER, '--reviewer', REVIEWER).err, /not independent/);
  const five = box.cli('handoff', '--contributor', REVIEWER, '--reviewer', 'openai:gpt-6').data;
  assert.equal(five.scope, 'full');
  assert.match(five.reasons.join('\n'), /No earlier review can be used.*shares a company with a contributor/, 'nobody vouches for the work of its own company');
  box.cli('record', '--handoff', five.id, '--cancelled', 'test');
  const six = box.cli('handoff', '--contributor', AUTHOR, '--reviewer', 'openai:gpt-6', '--base', first).data;
  assert.equal(six.prior, null, 'a changed base starts again');
  assert.equal(six.scope, 'full');
  assert.match(six.reasons.join(), /another base/);
});

test('a lost fault blocks even when the totals improve', (t) => {
  const box = make(t);
  box.commit({ 'oracles/dates.md': 'x\n' });
  assert.equal(box.cli('run').code, 0);
  const good = box.handoff().data;
  box.record(good);
  assert.equal(box.cli('run', '--stage', 'final').code, 0);
  assert.equal(box.cli('status').code, 0);

  const more = { early: 'killed', late: 'killed', new1: 'killed', new2: 'killed', new3: 'killed' };
  box.commit({ 'oracles/faults.json': JSON.stringify(more) });
  assert.equal(box.cli('run').code, 0, 'the targeted check did not try the missing fault, so it does not call it lost');
  box.record(box.handoff().data);
  const final = box.cli('run', '--stage', 'final');
  assert.equal(final.code, 3);
  assert.match(byId(final.data.results, 'all-faults').why, /lost coverage of other/);
  assert.match(box.cli('status').data.blockers.join('\n'), /lost coverage of other/);

  box.savePlan({ ...PLAN, retired: { dates: { other: 'The code it changed was removed.' } } });
  assert.equal(box.cli('status').code, 0, 'a recorded reason retires the fault without another run');
});
