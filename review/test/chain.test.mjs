import assert from 'node:assert/strict';
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { relabel, reviewed } from './project.mjs';
import { AUTHOR } from './sandbox.mjs';

test('a broken chain of reviews carries nothing forward', (t) => {
  const { box, first } = reviewed(t);
  const second = relabel(box, 'three');
  const verify = () => box.cli('verify', '--bundle', second.folder);
  assert.deepEqual([verify().code, verify().data.scope], [0, 'delta']);
  const alter = (path, change) => {
    const before = readFileSync(path, 'utf8');
    writeFileSync(path, change(before));
    return () => writeFileSync(path, before);
  };
  const json = (change) => (text) => {
    const value = JSON.parse(text);
    change(value);
    return JSON.stringify(value);
  };
  for (const [name, change, pattern] of [
    ['delta.patch', (text) => `${text}\n`, /change since the earlier review does not match/],
    ['handoff.json', json((value) => (value.chain = [])), /earlier review is missing/],
    ['handoff.json', json((value) => (value.prior.patchSha256 = value.chain[0].patchSha256 = 'f'.repeat(64))), /no longer gives the saved hash/],
    ['handoff.json', json((value) => (value.chain[0].review.status = 'partial')), /it was partial/],
    ['handoff.json', json((value) => (value.chain[0].review.executed = AUTHOR)), /shares a company/],
    ['handoff.json', json((value) => (value.chain[0].review.verdict.scope = 'delta')), /review behind it is missing|no longer gives/],
  ]) {
    const restore = alter(join(second.folder, name), change);
    const result = verify();
    assert.equal(result.code, 3, name);
    assert.match(result.data.problems.join(), pattern);
    restore();
  }
  box.record(second);
  assert.equal(box.cli('status').data.approved, true);
  const log = join(box.at('state'), readdirSync(box.at('state'))[0], 'tasks/work/events');
  const saved = readdirSync(log).map((name) => join(log, name)).find((path) => JSON.parse(readFileSync(path, 'utf8')).id === first.id);
  const restore = alter(saved, json((value) => (value.patchSha256 = 'f'.repeat(64))));
  const status = box.cli('status').data;
  assert.equal(status.approved, false);
  assert.match(status.blockers.join(), /does not count: the review behind it is missing or different/);
  restore();
  assert.equal(box.cli('status').data.approved, true);
});
