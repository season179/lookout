import assert from 'node:assert/strict';
import test from 'node:test';
import { relabel, reviewed } from './project.mjs';
import { finding } from './sandbox.mjs';

test('a verdict on a change counts only when it is exact and covers every caller', (t) => {
  const { box, first } = reviewed(t);
  let item = relabel(box, 'three');
  assert.match(box.record(item, { deltaSha256: 'f'.repeat(64) }).err, /change with SHA-256/);
  const partial = (changes, pattern) => {
    const saved = box.record(item, changes);
    assert.deepEqual([saved.code, saved.data.status], [3, 'partial']);
    assert.match(saved.data.reason, pattern);
    assert.equal(box.cli('status').data.approved, false);
    item = box.handoff().data;
  };
  partial({ callers: [] }, /callers src\/page\.js/);
  partial({ resolved: [] }, /does not answer/);
  partial({ scope: 'partial' }, /does not cover the change/);
  assert.equal(item.scope, 'delta');
  partial({ verdict: 'changes', needsFull: 'the label is also a key' }, /asks for a full review/);
  assert.equal(item.scope, 'full', 'the reviewer can ask for more');
  assert.match(item.reasons.join(), /the label is also a key/);
  partial({ scope: 'delta' }, /does not cover the full diff/);
  box.record(item, { verdict: 'changes', findings: [finding('F2')] });

  // The lead disputes the finding. Nothing changed, so only the finding needs an answer.
  const disputed = box.handoff('--explain', `${item.id}.F2=The guide asks for this.`).data;
  assert.deepEqual([disputed.scope, disputed.asked, disputed.callers], ['delta', [`${item.id}.F2`], []]);
  assert.equal(box.record(disputed, { resolved: [{ id: `${item.id}.F2`, status: 'withdrawn', evidence: 'read the guide' }] }).code, 0);
  assert.equal(box.cli('status').data.approved, true);
  assert.notEqual(first.id, item.id);
});
