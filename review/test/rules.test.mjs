import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { compareFaults, judge, readReport } from '../lib/jobs.mjs';
import { chainOf, choosePrior, decideScope, identity, recurringTopics } from '../lib/review.mjs';
import { union } from '../lib/replay.mjs';
import { validatePlan } from '../lib/plan.mjs';
import { matches } from '../lib/util.mjs';
import { random } from './sandbox.mjs';

const SEED = Number(process.env.SEED ?? 20270102);
const cases = (count, body) => {
  for (let index = 0; index < count; index += 1) {
    const next = random(SEED + index);
    const pick = (items) => items[Math.floor(next() * items.length)];
    try {
      body({ next, pick, int: (max) => Math.floor(next() * max) });
    } catch (error) {
      error.message = `SEED=${SEED + index}: ${error.message}`;
      throw error;
    }
  }
};

test('patterns match whole paths, and brackets are ordinary characters', () => {
  for (const [glob, yes, no] of [
    ['src/**', ['src/a', 'src/a/b.ts'], ['lib/src/a', 'srcs/a']],
    ['**/*.config.*', ['vite.config.ts', 'apps/web/vite.config.ts'], ['config.ts']],
    ['a/*.{js,ts}', ['a/b.js', 'a/b.ts'], ['a/b.tsx', 'a/b/c.js']],
    ['routes/[id].tsx', ['routes/[id].tsx'], ['routes/i.tsx']],
    ['a?c', ['abc'], ['a/c', 'ac']], ['a.b', ['a.b'], ['axb']],
  ]) {
    for (const path of yes) assert.equal(matches(path, [glob]), true, `${glob} ${path}`);
    for (const path of no) assert.equal(matches(path, [glob]), false, `${glob} ${path}`);
  }
});

test('a model has one known company, or is refused', () => {
  assert.equal(identity('antigravity:gemini-neon').company, 'google');
  assert.equal(identity('codex:astra-6.3').company, 'openai');
  assert.equal(identity('human:owner').company, 'human');
  for (const bad of ['', 'google', 'google:', 'openai:claude-opus', 'pi:fireworks/auto', 'openrouter:mystery-1', 'google:auto', 'x:claude-or-gpt']) assert.throws(() => identity(bad), undefined, bad);
});

test('a review counts only if complete, independent reviews cover every step up to its revision', () => {
  cases(3000, ({ pick, int, next }) => {
    // Handoff n is at revision head. Revisions are a line, so "covered" is a set of steps from the base.
    const facts = new Map();
    const handoffs = [];
    for (let number = 1; number <= 1 + int(6); number += 1) {
      const behind = handoffs.length && next() < 0.7 ? pick(handoffs) : null;
      const scope = behind ? pick(['delta', 'delta', 'delta', 'full']) : pick(['full', 'full', 'full', 'delta']);
      const item = {
        id: `h${number}`, number, base: next() < 0.95 ? 'b1' : 'b2', head: (behind?.head ?? 0) + int(3) + (behind ? 0 : 1), patchSha256: `p${number}`,
        prior: behind && { id: next() < 0.96 ? behind.id : 'h99', head: behind.head, patchSha256: next() < 0.96 ? behind.patchSha256 : 'other' },
        review: next() < 0.06 ? null : { status: pick([...Array(12).fill('complete'), 'cancelled', 'partial']), verdict: { scope } },
      };
      facts.set(item.id, { reachable: next() < 0.9, distance: 10 - item.head, patchOk: next() < 0.96, independent: next() < 0.96 });
      handoffs.push(item);
    }
    const steps = (from, to) => Array.from({ length: to - from }, (_, index) => from + index + 1);
    const covered = (item) => {
      const fact = facts.get(item.id);
      if (item.review?.status !== 'complete' || item.base !== 'b1' || !fact.patchOk || !fact.independent) return new Set();
      if (item.review.verdict.scope === 'full') return new Set(['root', ...steps(0, item.head)]);
      const behind = handoffs.find((other) => other.id === item.prior?.id && other.patchSha256 === item.prior.patchSha256);
      const before = behind ? covered(behind) : new Set();
      return before.has('root') ? new Set([...before, ...steps(item.prior.head, item.head)]) : new Set();
    };
    const good = handoffs.filter((item) => facts.get(item.id).reachable && ['root', ...steps(0, item.head)].every((step) => covered(item).has(step)));
    for (const item of handoffs) assert.equal(chainOf(handoffs, item, 'b1', (link) => facts.get(link.id)).broken === null, good.includes(item), item.id);
    const { prior, links, skipped } = choosePrior(handoffs, 'b1', (link) => facts.get(link.id));
    assert.equal(skipped.length, handoffs.length - good.length);
    if (!good.length) return assert.equal(prior, null);
    assert.ok(good.includes(prior));
    assert.equal(links[0], prior);
    assert.equal(links.at(-1).review.verdict.scope, 'full');
    for (const item of good) assert.ok(facts.get(prior.id).distance <= facts.get(item.id).distance);
  });
});

test('a smaller scope needs every piece of evidence, and any single doubt gives the full diff', () => {
  const change = (path) => ({ path, area: 'x', risks: [], references: [{ path: 'src/b', line: 1, expected: true, risks: [] }], unusual: null, shared: null, unsearchable: null });
  const good = () => ({ prior: { id: 'h1' }, skipped: [], delta: [change('src/a'), change('src/c')], areas: [{ id: 'x', kind: 'code', proof: 'seen', missing: null }], coverage: [{ id: 'unit', area: 'x', ok: true, caught: 0, notRun: 0 }], open: 0, asked: [] });
  assert.equal(decideScope(good()).scope, 'delta');
  const doubts = {
    'no earlier review': (facts) => (facts.prior = null),
    'nothing to review': (facts) => (facts.delta = []),
    'no area': (facts) => (facts.delta[1].area = null),
    permissions: (facts) => facts.delta[1].risks.push('permissions'),
    timing: (facts) => facts.delta[1].risks.push('timing'),
    recovery: (facts) => facts.delta[0].risks.push('recovery'),
    'a sensitive caller': (facts) => facts.delta[0].references[0].risks.push('permissions'),
    shared: (facts) => (facts.delta[0].shared = 'settings'),
    'many callers': (facts) => (facts.delta[0].references = Array.from({ length: 13 }, (_, index) => ({ path: `src/u${index}`, line: 1, expected: true, risks: [] }))),
    'unusual file': (facts) => (facts.delta[0].unusual = 'it was deleted'),
    'unexpected caller': (facts) => facts.delta[0].references.push({ path: 'src/z', line: 2, expected: false }),
    'unclear callers': (facts) => (facts.delta[0].unsearchable = 'too general'),
    'no proof': (facts) => Object.assign(facts.areas[0], { proof: null, missing: 'none' }),
    'no check': (facts) => (facts.coverage = []),
    'check not green': (facts) => Object.assign(facts.coverage[0], { ok: false, why: 'failed' }),
    'known fault not tried': (facts) => (facts.coverage[0].notRun = 1),
    'the reviewer asked': (facts) => facts.asked.push({ id: 'h2', why: 'it changes a shared rule' }),
  };
  for (const [name, doubt] of Object.entries(doubts)) {
    const facts = good();
    doubt(facts);
    const decision = decideScope(facts);
    assert.equal(decision.scope, 'full', name);
    assert.ok(decision.reasons.length > 0, name);
  }
  assert.equal(decideScope({ ...good(), delta: [], open: 1 }).scope, 'delta', 'a disputed finding needs no second review of unchanged work');
  // A change to a check cannot change the product, but its shared settings and its coverage still matter.
  const checks = good();
  checks.areas[0].kind = 'checks';
  checks.delta[0].risks.push('timing');
  assert.equal(decideScope(checks).scope, 'delta');
  checks.coverage[0].notRun = 1;
  assert.equal(decideScope(checks).scope, 'full');
});

test('faults are compared one by one', () => {
  const outcomes = ['killed', 'survived', 'uncovered', 'timeout', undefined];
  cases(500, ({ pick, next }) => {
    const names = ['a', 'b', 'c', 'd', 'e'];
    const some = () => Object.fromEntries(names.map((name) => [name, pick(outcomes)]).filter(([, outcome]) => outcome));
    const [before, now, full] = [some(), some(), next() < 0.5];
    const retired = next() < 0.3 ? { a: 'removed' } : {};
    const result = compareFaults(before, now, { full, retired });
    for (const name of names) {
      const gone = before[name] === 'killed' && now[name] !== 'killed' && (now[name] !== undefined || full);
      assert.equal(result.lost.includes(name), gone && !retired[name], name);
      assert.equal(result.gaps.includes(name), ['survived', 'timeout'].includes(now[name]), name);
      assert.equal(result.repaired.includes(name), now[name] === 'killed' && ['survived', 'timeout'].includes(before[name]), name);
    }
  });
});

test('a gap report is complete only when it says so itself', (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'lookout-report-'));
  t.after(() => rmSync(folder, { recursive: true }));
  const good = { options: { sources: ['a.ts'] }, provisional: false, baseline: [{ failed: 0 }], nondeterministic: [], results: [{ key: 'a#f:x', outcome: 'killed' }, { key: 'a#g:x', outcome: 'uncovered' }, { key: 'p', outcome: 'survived', probeGuard: true }] };
  const read = (value) => {
    writeFileSync(join(folder, 'results.json'), JSON.stringify(value));
    return readReport('oracle-gaps', folder);
  };
  const state = (value, check = {}) => {
    const report = read(value);
    return judge({ report: 'oracle-gaps', ...check }, { state: 'finished', exitCode: 0, report: { ...report, ...compareFaults({}, report.cases, { full: true }) } });
  };
  assert.deepEqual(state(good), { ok: true, state: 'passed', why: null });
  for (const [name, change] of Object.entries({
    refused: { results: undefined, status: 'refused' }, provisional: { provisional: true }, 'failed baseline': { baseline: [{ failed: 1 }] }, unstable: { nondeterministic: ['t'] },
    'no options': { options: undefined }, 'no mutants': { options: { noMutants: true } }, only: { options: { only: ['a'] } }, sample: { options: { sample: 3 } }, diff: { options: { diffBase: { rev: 'x' } } },
    empty: { results: [] }, 'same fault twice': { results: [good.results[0], good.results[0]] }, 'only uncovered': { results: [good.results[1]] }, survivor: { results: [...good.results, { key: 'z', outcome: 'survived' }] },
  })) assert.equal(state({ ...good, ...change }).ok, false, name);
  assert.equal(state({ ...good, options: { only: ['a'] } }, { targeted: true }).ok, true, 'a declared targeted check can pass');
  const saved = { state: 'finished', exitCode: 0, report: { ...read(good), gaps: [] } };
  assert.match(judge({ report: 'oracle-gaps' }, saved, { known: { later: 'killed' } }).why, /lost coverage of later/, 'a saved pass does not hide a fault that a later run caught');
  assert.equal(judge({ report: 'oracle-gaps' }, saved, { known: { later: 'killed' }, retired: { later: 'removed' } }).ok, true);
  rmSync(join(folder, 'results.json'));
  assert.equal(readReport('oracle-gaps', folder).complete, false);
});

test('parallel time counts once', () => {
  cases(300, ({ int }) => {
    const intervals = Array.from({ length: 1 + int(6) }, () => [int(40), 0]).map(([from]) => [from, from + int(15)]);
    const seconds = new Set(intervals.flatMap(([from, to]) => Array.from({ length: to - from }, (_, index) => from + index)));
    assert.equal(union(intervals).reduce((total, [from, to]) => total + to - from, 0), seconds.size);
  });
});

test('a topic recurs only after three reviews with new blocking findings', () => {
  const review = (...topics) => ({ at: topics.join(), findings: topics.map((topic) => ({ topic, severity: 'blocking' })) });
  assert.deepEqual(recurringTopics([review('a', 'a', 'a'), review('a')]), []);
  assert.equal(recurringTopics([review('a'), review('a'), review('a')])[0].reviews, 3);
  assert.deepEqual(recurringTopics([review('a'), review('a'), { at: 'x', findings: [{ topic: 'a', severity: 'optional' }] }]), []);
});

test('the plan in the guide is valid', () => {
  const guide = readFileSync(new URL('../README.md', import.meta.url), 'utf8');
  const plan = validatePlan(JSON.parse(/```json\n([\s\S]+?)\n```/.exec(guide)[1]));
  assert.deepEqual(plan.checks.map((check) => check.stage), ['focused', 'focused', 'final', 'final']);
});
