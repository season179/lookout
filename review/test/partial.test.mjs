import assert from 'node:assert/strict';
import test from 'node:test';
import { make } from './project.mjs';

test('a partial or dependent review is saved, and never approves', (t) => {
  const box = make(t);
  box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  let current = box.handoff().data;
  const partial = (changes, pattern, executed) => {
    const saved = box.record(current, changes, executed);
    assert.equal(saved.code, 3);
    assert.equal(saved.data.status, 'partial');
    assert.match(saved.data.reason, pattern);
    assert.equal(box.cli('status').data.approved, false);
    current = box.handoff().data;
  };
  partial({ scope: 'partial' }, /full diff/);
  partial({ complete: false }, /complete/);
  partial({ pending: ['one probe'] }, /still had work/);
  partial({ evidence: [] }, /no evidence/);
  partial({}, /shares a company/, 'anthropic:claude-sonnet');
  assert.equal(box.record(current).code, 0);
  assert.equal(box.cli('status').data.approved, true);
  assert.match(box.record(current).err, /already has a result/);
  assert.match(box.handoff().err, /already approved this exact content/, 'approved work is not reviewed again');
  assert.equal(box.handoff('--full').data.scope, 'full', 'unless the lead asks for it');
});
