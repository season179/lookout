import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { replay, replayText } from '../lib/replay.mjs';
import { REVIEWER, finding, random, sandbox } from './sandbox.mjs';

const load = (name) => JSON.parse(readFileSync(new URL(`../cases/${name}.json`, import.meta.url), 'utf8'));

test('schedule case: a test repair needs a small review once all faults are tried, and a trigger change a full one', () => {
  const result = replay(load('schedule'));
  assert.deepEqual(result.decisions.map(({ revision, scope, prior, deltaAfter }) => [revision, scope, prior, deltaAfter?.at ?? null]), [
    ['r1', 'full', null, null], ['r2', 'full', '186-187', null], ['r3', 'full', '186-187', '230-231'], ['r5', 'full', '228-229', null],
  ]);
  assert.match(result.decisions[2].reasons.join(' '), /did not try 9 faults/);
  assert.equal(result.decisions[2].deltaAfter.minutes, 3.4);
  assert.deepEqual(result.decisions[2].files, ['oracles/list.oracle.ts', 'oracles/list.md']);
  assert.match(result.decisions[1].reasons.join(' '), /has not passed/);
  assert.match(result.decisions[3].reasons.join(' '), /touches timing, recovery/);
  assert.deepEqual(result.time.ready, [{ revision: 'r3', minutes: 111.5 }]);
  assert.equal(result.time.lastRevisionReady, false, 'the approval of r3 does not cover r5');
  const needed = Object.fromEntries(result.repeats.map((item) => [`${item.check} ${item.revision}`, item.needed]));
  assert.match(needed['full faults r3'], /crashed/, 'a repeat after a crash is needed');
  assert.match(needed['format and build r3'], /cancelled/);
  assert.equal(needed['typecheck r3'], null);
  assert.match(replayText(result), /typecheck on r3 .*a candidate only/);
  assert.match(result.recommendation.because, /exact order is unknown/);
  assert.equal(result.recommendation.id, 'check-before-review');
  assert.deepEqual(result.recommendation.evidence, ['209-210', '219+231']);
});

test('dashboard case: one topic returns in five of six reviews', () => {
  const result = replay(load('dashboard'));
  assert.equal(result.decisions.length, 6);
  assert.equal(result.decisions.every((item) => item.scope === 'full' && !item.deltaAfter), true);
  assert.deepEqual(result.decisions.filter((item) => item.steered).map((item) => item.at), ['204-205', '373-374']);
  assert.deepEqual(result.topics.map(({ topic, reviews, of, findings }) => [topic, reviews, of, findings]), [['failure recovery', 5, 6, 8], ['narrow layout', 4, 6, 7]]);
  const needed = Object.fromEntries(result.repeats.map((item) => [`${item.check} ${item.revision}`, item.needed]));
  for (const name of ['focused tests r10', 'lint r10']) assert.match(needed[name], /covered only a part/, 'a partial run says nothing about a duplicate');
  assert.equal(needed['typecheck r10'], null);
  assert.equal(result.recommendation.id, 'cover-the-whole-topic');
  assert.match(result.recommendation.action, /"failure recovery"/);
  assert.deepEqual(result.time.ready, [], 'unknown readiness stays empty');
  assert.match(replayText(result), /every listed final check: never in this case/);
  assert.match(replayText(result), /Waits: not recorded, so unknown/);
  assert.match(replayText(result), /selected, renamed and incomplete/);
  assert.doesNotMatch(replayText(result), /stop after|limit the number|approve automatically/i);
});

test('the recommendation does not depend on event order, names or positions', () => {
  for (const name of ['schedule', 'dashboard']) {
    const source = load(name);
    const expected = replay(source);
    for (let seed = 1; seed <= 40; seed += 1) {
      const next = random(seed);
      const events = source.events.map((event) => [next(), event]).sort((a, b) => a[0] - b[0]).map(([, event]) => event);
      const mixed = replay({ ...source, events });
      assert.deepEqual(mixed.recommendation, expected.recommendation, `seed ${seed}`);
      assert.deepEqual(mixed.time, expected.time, `seed ${seed}`);
    }
    // The rules read facts, so other labels give the same decisions.
    const renamed = JSON.parse(JSON.stringify(source).replace(/"r(\d+)"/g, '"x$1"').replace(/"at":"/g, '"at":"z'));
    const again = replay(renamed);
    assert.equal(again.recommendation.id, expected.recommendation.id);
    assert.deepEqual(again.decisions.map((item) => item.scope), expected.decisions.map((item) => item.scope));
  }
});

test('the decisions change with the facts', () => {
  const source = load('schedule');
  const change = (edit) => {
    const copy = structuredClone(source);
    edit(copy, (at) => copy.events.find((event) => event.at === at), (id) => copy.revisions.find((item) => item.id === id));
    return replay(copy);
  };
  const r3 = (result) => {
    const decision = result.decisions.find((item) => item.revision === 'r3');
    return decision.deltaAfter ? 'delta' : decision.scope;
  };
  const all = (event) => event('230-231').runs[0].faults;
  assert.equal(r3(change(() => {})), 'delta');
  assert.equal(r3(change((copy, event) => (all(event)['early-trigger'] = 'survived'))), 'full', 'a fault that still survives');
  assert.equal(r3(change((copy, event) => (all(event)['earlier-1'] = 'survived'))), 'full', 'a fault that was caught before');
  assert.equal(r3(change((copy, event, revision) => revision('r3').delta.push({ path: 'src/x.ts', area: null, risks: [], references: [] }))), 'full', 'a product file');
  assert.equal(r3(change((copy, event) => delete all(event)['earlier-9'])), 'full', 'a known fault that was not tried');
  assert.equal(change((copy, event) => Object.assign(event('218-219').runs[1].faults, all(event))).decisions[2].scope, 'delta', 'with all faults tried before the review');
  assert.deepEqual(change((copy, event) => (event('299-300').runs[0].targeted = true)).time.ready, [], 'some faults never stand for all');
  assert.deepEqual(change((copy, event) => (event('255-256').runs[0].partial = 'one file')).time.ready, [], 'some tests never stand for all');
  assert.equal(r3(change((copy, event) => (event('186-187').reviewer = 'anthropic:claude'))), 'full', 'an earlier reviewer that is not independent');
  assert.equal(change((copy, event) => Object.assign(event('209-210'), { outcome: 'approve', scope: 'full' })).recommendation.id, 'share-check-results');
  assert.throws(() => change((copy, event) => (event('186-187').to = -5)), /unclear times/);
  assert.throws(() => change((copy, event) => delete event('186-187').scope), /does not say what it covered/);
  assert.throws(() => change((copy, event, revision) => (revision('r1').parent = 'r3')), /goes in a circle/);
  assert.throws(() => change((copy, event, revision) => (revision('r1').parent = 'r8')), /unknown revision r8/);
  assert.throws(() => change((copy, event) => (event('186-187').revision = 'r9')), /unknown revision/);
});

const change = (path, more = {}) => ({ path, area: 'text', risks: [], references: [], ...more });
/** Three revisions of one text: a full review, then two reviews that cover only the change. */
const small = (edit = () => {}) => {
  const at = (name) => value.events.find((event) => event.at === name);
  const passed = (...names) => names.map((check) => ({ check, result: 'passed' }));
  const value = {
    schema: 1, name: 'small', clock: 'test', base: 'base', contributors: ['anthropic:claude'], finals: ['all'],
    areas: [{ id: 'text', kind: 'code', proof: 'Only the page shows it.', missing: null, checks: ['page'] }],
    revisions: [{ id: 'a', parent: 'base', delta: [] }, { id: 'b', parent: 'a', delta: [change('one')] }, { id: 'c', parent: 'b', delta: [change('one')] }],
    events: [
      { at: '1', kind: 'author', from: 0, to: 60, delivers: 'a', runs: passed('page') },
      { at: '2', kind: 'review', from: 60, to: 120, revision: 'a', reviewer: 'google:gemini', outcome: 'changes', scope: 'full', findings: [{ id: 'F1', severity: 'blocking', topic: 't' }] },
      { at: '3', kind: 'author', from: 120, to: 180, delivers: 'b', runs: passed('page') },
      { at: '4', kind: 'review', from: 180, to: 240, revision: 'b', reviewer: 'google:gemini', outcome: 'changes', scope: 'delta', prior: '2', findings: [{ id: 'F1', severity: 'blocking', topic: 'u' }] },
      { at: '5', kind: 'author', from: 240, to: 300, delivers: 'c', runs: passed('page') },
      { at: '6', kind: 'review', from: 300, to: 360, revision: 'c', reviewer: 'google:gemini', outcome: 'approve', scope: 'delta', prior: '4' },
      { at: '7', kind: 'check', from: 300, to: 420, revision: 'c', runs: passed('all') },
    ],
  };
  edit(value, at);
  return replay(value);
};

test('a recorded revision is ready only with a valid last approval and complete final checks', () => {
  const ready = (edit) => small(edit).time.ready;
  assert.deepEqual(ready(), [{ revision: 'c', minutes: 7 }]);
  assert.deepEqual(small().decisions.map((item) => [item.scope, item.prior]), [['full', null], ['delta', '2'], ['delta', '4']], 'a chain of small reviews holds');
  for (const [why, edit] of Object.entries({
    'the reviewer shares a company': (value, at) => (at('6').reviewer = 'anthropic:claude-opus'),
    'a review in the chain shares a company': (value, at) => (at('4').reviewer = 'anthropic:claude-opus'),
    'the first review was partial': (value, at) => (at('2').outcome = 'partial'),
    'the first review was itself small': (value, at) => Object.assign(at('2'), { scope: 'delta', prior: '0' }, value.events.push({ at: '0', kind: 'review', from: 0, to: 1, revision: 'a', reviewer: 'google:gemini', outcome: 'cancelled' })),
    'a later review rejects it': (value) => value.events.push({ at: '8', kind: 'review', from: 420, to: 480, revision: 'c', reviewer: 'google:gemini', outcome: 'changes', scope: 'full', findings: [] }),
    'a later review ends at the same time': (value) => value.events.push({ at: '8', kind: 'review', from: 300, to: 360, revision: 'c', reviewer: 'google:gemini', outcome: 'changes', scope: 'full', findings: [] }),
    'the final check fails later': (value) => value.events.push({ at: '8', kind: 'check', from: 420, to: 480, revision: 'c', runs: [{ check: 'all', result: 'failed' }] }),
    'the time of the final check is unknown': (value, at) => Object.assign(at('7'), { from: null, to: null }),
    'the final check covered a part': (value, at) => (at('7').runs[0].partial = 'one file'),
    'the final check ran on another revision': (value, at) => (at('7').revision = 'b'),
  })) assert.deepEqual(ready(edit), [], why);
});

test('a replay keeps every doubt about a file and never fills in a missing time', () => {
  const last = (edit) => small((value, at) => {
    at('4').outcome = 'cancelled';
    at('6').prior = '2';
    edit?.(value, at);
  }).decisions.at(-1);
  assert.deepEqual([last().scope, last().prior, last().files], ['delta', '2', ['one']]);
  for (const [index, more, reason] of [
    [1, { risks: ['timing'] }, /touches timing/], [2, { risks: ['timing'] }, /touches timing/],
    [1, { area: null }, /in no area/], [2, { area: null }, /in no area/],
    [1, { shared: 'settings' }, /is shared/], [1, { unsearchable: 'a short name' }, /callers .* unclear/], [1, { unproven: 'no user' }, /no confirmed impact evidence/], [1, { unusual: 'its mode changed' }, /its mode changed/],
    [1, { references: [{ path: 'x', line: 1, expected: false }] }, /used outside its area/],
  ]) {
    const decision = last((value) => (value.revisions[index].delta = [change('one', more)]));
    assert.equal(decision.scope, 'full', JSON.stringify(more));
    assert.match(decision.reasons.join(), reason);
  }

  // No end is known for this run, so no decision can use it, and no order is claimed.
  const unknown = last((value, at) => {
    at('5').runs = [];
    value.events.push({ at: '9', kind: 'check', from: null, to: null, revision: 'c', runs: [{ check: 'page', result: 'passed' }] });
  });
  assert.match(unknown.reasons.join(), /page has not passed: no result is recorded/);
  // It ended before the review started, so it cannot explain why the review was cancelled.
  const gap = (endedBefore) => small((value, at) => {
    Object.assign(at('4'), { outcome: 'cancelled', findings: [] });
    at('6').prior = '2';
    value.events.push({ at: '9', kind: 'check', from: null, to: null, ...(endedBefore === null ? {} : { endedBefore }), revision: 'b', runs: [{ check: 'faults', result: 'failed', faults: { x: 'survived' } }] });
  }).early;
  assert.deepEqual([gap(170).length, gap(180).length, gap(null).length, gap(200).length], [0, 0, 0, 1]);

  assert.throws(() => small((value) => value.events.forEach((event) => Object.assign(event, { from: null, to: null }))), /at least one event with a start and an end/);
  assert.throws(() => small((value, at) => (at('3').endedBefore = 170)), /unclear end/);
  assert.throws(() => small((value, at) => delete at('6').prior), /Name the review that it builds on/);
  assert.throws(() => small((value, at) => (at('6').prior = '6')), /which ended before it/);

  // Events with equal times give the same answer in every order.
  const mixed = Array.from({ length: 30 }, (unused, seed) => JSON.stringify(small((value) => {
    const next = random(seed);
    for (const [name, result] of [['8', 'passed'], ['9', 'failed'], ['10', 'passed']]) value.events.push({ at: name, kind: 'check', from: 300, to: 420, revision: 'c', runs: [{ check: 'all', result }] });
    value.events = value.events.map((event) => [next(), event]).sort((a, b) => a[0] - b[0]).map(([, event]) => event);
  })));
  assert.equal(new Set(mixed).size, 1);
  assert.deepEqual(JSON.parse(mixed[0]).time.ready, [], 'with equal times, the failure counts as the later result');
});

test('schedule case as a real Git history through the public commands', (t) => {
  const environment = { commands: [['node', '--version']], env: ['RUNS'] };
  const faults = (early) => JSON.stringify({ 'earlier-1': 'killed', 'earlier-2': 'killed', ...(early ? { 'early-trigger': early } : {}) });
  const plan = (names) => ({
    schema: 1,
    areas: [{ id: 'list-oracle', kind: 'checks', paths: ['oracles/**'], witness: { file: 'vitest.config.js', contains: "include: ['oracles/**/*.oracle.js']" }, evidence: 'Only the test runner finds these files.' }],
    checks: [
      { id: 'focused-faults', stage: 'focused', suite: 'list', targeted: true, report: 'oracle-gaps', argv: ['oracle-gaps', '--package', '.', '--only', names, '--out', '{report}'], inputs: ['oracles/**', 'src/slot.js'], environment },
      { id: 'scan', stage: 'focused', argv: ['check', 'scan', 'src/scan.js'], inputs: ['src/scan.js'], environment },
      { id: 'full-faults', stage: 'final', suite: 'list', report: 'oracle-gaps', argv: ['oracle-gaps', '--package', '.', '--out', '{report}'], environment },
    ],
  });
  const box = sandbox(t, {
    files: { 'src/slot.js': 'export const slot = 1;\n', 'src/scan.js': "import { slot } from './slot.js';\nexport const scan = slot;\n", 'oracles/faults.json': faults(), 'oracles/list.oracle.js': 'export const law = 1;\n', 'oracles/list.md': 'Law.\n', 'vitest.config.js': "export default { include: ['oracles/**/*.oracle.js'] };\n" },
    plan: plan('earlier-1,earlier-2'),
  });
  const shape = Object.fromEntries(load('schedule').revisions.map((item) => [item.id, item.delta.map((change) => change.path)]));
  assert.deepEqual(shape.r3, ['oracles/list.oracle.ts', 'oracles/list.md'], 'this history has the shape of the real one');

  const r1 = box.commit({ 'src/slot.js': 'export const slot = 6;\n', 'oracles/list.oracle.js': 'export const law = 2;\n' });
  assert.equal(box.cli('run').code, 0);
  const first = box.handoff().data;
  assert.equal(first.scope, 'full');
  box.record(first, { verdict: 'changes', findings: [finding('F1', { topic: 'declared test states' }), finding('F2', { topic: 'stated limits' })] });

  // r2 has a fault that nothing catches, so its review cannot start. In the real case it did, and was cancelled.
  box.savePlan(plan('earlier-1,earlier-2,early-trigger'));
  box.commit({ 'oracles/list.oracle.js': 'export const law = 3;\n', 'oracles/list.md': 'Law and limits.\n', 'oracles/faults.json': faults('survived') });
  assert.equal(box.cli('run').code, 3);
  assert.match(box.handoff().err, /not caught: early-trigger/);

  const r3 = box.commit({ 'oracles/list.oracle.js': "import '../src/slot.js';\nexport const law = 4;\n", 'oracles/list.md': 'Law, limits and early triggers.\n', 'oracles/faults.json': faults('killed') });
  assert.equal(box.cli('run').data.results.find((item) => item.id === 'scan').action, 'reused', 'the product check has the same inputs as in r1');
  const third = box.handoff().data;
  assert.deepEqual([third.prior.head, third.scope], [r1, 'delta'], third.reasons.join('\n'));
  assert.equal(box.record(third).code, 0);
  assert.equal(box.cli('run', '--stage', 'final').code, 0);
  assert.equal(box.cli('status').code, 0);

  box.commit({ 'src/scan.js': "import { slot } from './slot.js';\nexport const scan = (retry) => retry ?? slot;\n" });
  box.cli('run');
  const last = box.handoff().data;
  assert.deepEqual([last.prior.head, last.scope], [r3, 'full']);
  assert.match(last.reasons.join(' '), /src\/scan\.js touches recovery/);
  assert.equal(box.cli('status').data.ready, false);
  assert.equal(box.cli('record', '--handoff', last.id, '--executed', REVIEWER, '--result', box.reply(last, { verdict: 'changes', findings: [finding('F1')] })).code, 0);
  assert.match(box.cli('run', '--stage', 'final').err, /asks for changes/);
});
