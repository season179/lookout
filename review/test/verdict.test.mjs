import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { make } from './project.mjs';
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
