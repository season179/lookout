import assert from 'node:assert/strict';
import { execSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { byId, relabel, reviewed } from './project.mjs';

test('a contained repair needs a verdict on only the change, and keeps what still holds', (t) => {
  const { box, first } = reviewed(t);
  const second = relabel(box, 'three');
  assert.deepEqual([second.scope, second.prior.id, second.callers, second.asked], ['delta', first.id, ['src/page.js'], [`${first.id}.F1`]], second.reasons.join('\n'));
  const brief = readFileSync(second.brief, 'utf8');
  for (const part of [`the change since \`${first.id}\``, '- `src/page.js`', `\`${first.id}.F1\``, first.patchSha256, second.patchSha256, second.deltaSha256, "+export const label = 'three';", 'full.patch'])
    assert.ok(brief.includes(part), `the brief has ${part}`);
  const [change, full] = [...brief.matchAll(/```sh\n(.+) \| shasum -a 256\n```/g)].map(([, command]) => execSync(command, { cwd: box.repo, env: box.env }));
  assert.ok(change.equals(readFileSync(join(second.folder, 'delta.patch'))), 'the first command gives the exact change');
  assert.ok(full.equals(readFileSync(second.patch)), 'the second command gives the full diff');
  assert.equal(box.cli('status').data.approved, false);

  assert.equal(box.record(second).code, 0);
  const approved = box.cli('status').data;
  assert.equal(approved.approved, true);
  assert.deepEqual(approved.coverage.reviews.map(({ id, scope }) => [id, scope]), [[second.id, 'delta'], [first.id, 'full']]);
  assert.equal(box.cli('run', '--stage', 'final').code, 0);
  assert.equal(box.cli('status').code, 0);

  box.git('commit', '--amend', '-qm', 'only a new message');
  assert.equal(box.cli('status').code, 0, 'a new commit with the same content keeps its review and its checks');
  assert.match(box.handoff().err, /already approved this exact content/);

  const third = relabel(box, 'four');
  const finals = box.cli('status').data.finals;
  assert.deepEqual([byId(finals, 'guide').ok, byId(finals, 'full').state], [true, 'not run'], 'only the affected final check is open again');
  assert.deepEqual([third.scope, third.prior.id], ['delta', first.id], 'the amended commit is not in this history, so the repair builds on the review before it');
  box.record(third);
  const fourth = relabel(box, 'five');
  assert.equal(fourth.scope, 'delta');
  box.record(fourth);
  assert.deepEqual(box.cli('run', '--stage', 'final').data.results.map((item) => item.action), ['ran', 'reused']);
  assert.deepEqual([box.runs('full'), box.runs('guide')], [2, 1]);
  assert.equal(box.cli('status').code, 0);

  const sensitive = (box.commit({ 'src/label.js': "export const label = 'retry';\n", 'src/other.js': "export { label } from './label.js';\n" }), box.cli('run'), box.handoff().data);
  assert.equal(sensitive.scope, 'full');
  assert.match(sensitive.reasons.join(), /src\/label\.js touches recovery/);
  assert.match(sensitive.reasons.join(), /used outside its area, for example in src\/other\.js:1/);
});
