import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { make, relabel, reviewed } from './project.mjs';
import { REVIEWER, finding } from './sandbox.mjs';

test('only one exact, structured verdict is accepted', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  const item = box.handoff().data;
  const raw = (text) => {
    writeFileSync(box.at('raw.md'), text);
    return box.cli('record', '--handoff', item.id, '--executed', REVIEWER, '--result', box.at('raw.md'));
  };
  const good = readFileSync(box.reply(item), 'utf8');
  for (const [text, pattern] of [
    ['Verdict: APPROVE. Looks good to me, 0 findings.', /no lookout-verdict block/],
    [good + good, /more than one/],
    [good.replace('"approve"', '"fine"'), /approve or changes/],
    [good.replace(item.head, item.base), /verdict is for head/],
    [good.replace(item.patchSha256, 'f'.repeat(64)), /verdict is for patchSha256/],
    [good.replace(item.id, 'h9-00000000-aaaaaa'), /verdict is for handoff/],
    [good.replace('"findings":[]', `"findings":[${JSON.stringify(finding('F1'))}]`), /approves and also/],
    [good.replace('"approve"', '"changes"'), /no blocking finding/],
    [good.replace('"resolved":[]', '"resolved":[{"id":"h0.F1","status":"open","evidence":"still fails"}]'), /leaves a finding open/],
    [good.replace('"complete":true', '"complete":true,"needsFull":"shared"'), /also asks for a full review/],
  ]) {
    const result = raw(text);
    assert.equal(result.code, 2, text.slice(0, 60));
    assert.match(result.err, pattern);
  }
  assert.match(box.cli('record', '--handoff', item.id, '--executed', 'fireworks:fireworks/auto', '--result', box.reply(item)).err, /does not name the model/);
  assert.equal(box.cli('status').data.approved, false, 'a refused reply leaves no approval');
});

test('a finding has one answer, and only a real blocker asks for changes', (t) => {
  const { box, first } = reviewed(t);
  const two = relabel(box, 'three');
  const mine = `${first.id}.F1`;
  const answer = (id, status) => ({ id, status, evidence: 'ran the reproduction again' });
  for (const states of [['open', 'fixed'], ['fixed', 'open'], ['fixed', 'fixed']]) {
    for (const verdict of ['approve', 'changes']) {
      const refused = box.record(two, { verdict, resolved: states.map((status) => answer(mine, status)) });
      assert.equal(refused.code, 2, `${verdict}: ${states}`);
      assert.match(refused.err, /answers .*F1 more than once/);
    }
  }
  assert.match(box.cli('status').data.blockers.join('\n'), /F1 is open/, 'the blocker is still there');
  box.record(two, { verdict: 'changes', resolved: [answer(mine, 'fixed')], findings: [finding('F1'), finding('F2', { severity: 'optional' })] });

  const three = relabel(box, 'four');
  const [blocker, idea] = ['F1', 'F2'].map((id) => `${two.id}.${id}`);
  assert.match(box.record(three, { verdict: 'changes', resolved: [answer(blocker, 'fixed'), answer(idea, 'open')] }).err, /no blocking finding/);
  assert.match(box.record(three, { resolved: [answer(blocker, 'open')] }).err, /leaves a finding open/);
  assert.equal(box.record(three, { resolved: [answer(blocker, 'fixed'), answer(idea, 'open')] }).code, 0, 'an open idea does not hold back an approval');
  assert.equal(box.cli('status').data.approved, true);

  // Another revision gets a blocker. Going back to the approved content does not answer it.
  box.record(relabel(box, 'five'), { verdict: 'changes', findings: [finding('F9')] });
  box.commit({ 'src/label.js': "export const label = 'four';\n" });
  const back = box.cli('status').data;
  assert.deepEqual([back.approved, back.ready], [false, false]);
  assert.match(back.blockers.join('\n'), /F9 is open/);
  const again = box.handoff();
  assert.equal(again.code, 0, again.err);
  assert.deepEqual(again.data.asked.map((id) => id.split('.')[1]), ['F9']);
  assert.equal(box.record(again.data).code, 0);
  assert.equal(box.cli('status').data.approved, true);
});

test('a reviewer with an unclear or shared company is refused', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  for (const [contributor, reviewer] of [
    ['openai:gpt-6', 'google:openai/o3'], ['openai:gpt-6', 'google:o3'], ['anthropic:claude', 'google:claude-opus'], ['google:gemini', 'anthropic:gemini-neon'],
    ['anthropic:claude', 'google:gemini_auto'], ['anthropic:claude', 'google:auto'], ['anthropic:claude', 'gemini'], ['google:gemini_auto', 'openai:gpt-6'],
  ]) {
    const result = box.cli('handoff', '--contributor', contributor, '--reviewer', reviewer);
    assert.equal(result.code, 2, `${contributor} by ${reviewer}`);
  }
  assert.equal(box.cli('handoff', '--contributor', 'anthropic:claude', '--reviewer', 'openai:gpt-6').code, 0);
});
