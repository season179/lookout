import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import test from 'node:test';
import { FAULTS, PLAN, byId, environment, make } from './project.mjs';

const KEY = { early: 'src/dates.js#early:if-true:if ( day < 1 )', late: 'src/dates.js#late:if-true:if ( day > 30 )', fresh: 'src/dates.js#fresh:if-true:if ( day > 99 )' };
const [full] = PLAN.checks.filter((check) => check.id === 'all-faults');
const focused = (id, ...options) => ({ id, stage: 'focused', argv: ['oracle-gaps', '--package', '.', ...options, '--out', '{report}'], report: 'oracle-gaps', suite: 'dates', targeted: true, inputs: ['oracles/**'], environment });
const only = (...names) => names.flatMap((name) => ['--only', name]);
const setup = (t, checks, changes = {}) => {
  const box = make(t, { ...PLAN, checks: [...checks, full], ...changes });
  const faults = (value) => box.write('oracles/faults.json', JSON.stringify(value));
  const run = (id, ...rest) => {
    const done = box.cli('run', '--only', id, ...rest);
    return done.data ? byId(done.data.results, id) : done;
  };
  return { box, faults, run };
};

test('a pass does not survive a change to a gap list or to authored faults outside the repository', (t) => {
  const mutants = (box, outcome) => {
    mkdirSync(box.at('mutants'), { recursive: true });
    writeFileSync(box.at('mutants/a.json'), JSON.stringify([{ id: 'late-price', outcome }]));
  };
  const gaps = (box, ...keys) => {
    mkdirSync(box.at('gaps'), { recursive: true });
    writeFileSync(box.at('gaps/results.json'), JSON.stringify({ results: keys.map((key) => ({ key, outcome: 'survived' })) }));
  };
  const { box, run } = setup(t, [{ id: 'a', stage: 'focused', argv: ['check', 'a', 'src/a.js'], inputs: ['src/a.js'], environment }]);
  box.savePlan({ ...PLAN, checks: [PLAN.checks[0], focused('list', '--gaps-of', box.at('gaps')), focused('authored', '--mutants', box.at('mutants'), ...only('authored:late-price')), { ...full, argv: ['oracle-gaps', '--package', '.', '--mutants', box.at('mutants'), '--out', '{report}'] }] });
  gaps(box, 'early');
  mutants(box, 'killed');
  assert.deepEqual([run('list').ok, run('authored').ok], [true, true]);
  assert.deepEqual([run('list').action, run('authored').action], ['reused', 'reused']);

  gaps(box, 'early', 'removed-fault');
  const other = run('list');
  assert.deepEqual([other.action, other.state], ['ran', 'incomplete'], 'the same path now holds another list');
  assert.match(other.why, /no result for removed-fault/);
  mutants(box, 'survived');
  const weaker = run('authored');
  assert.deepEqual([weaker.action, weaker.ok], ['ran', false], 'the same folder now holds another fault');

  // A list that is gone stops its own check, and nothing else.
  box.write('src/a.js', 'export const a = 1;\n');
  box.write('oracles/dates.md', 'x\n');
  rmSync(box.at('gaps/results.json'));
  assert.match(run('list').why, /cannot read .*results\.json, which --gaps-of needs/);
  assert.equal(run('a').ok, true);
  const shown = box.cli('select').data.checks;
  assert.deepEqual([byId(shown, 'list').state, byId(shown, 'a').state], ['cannot run', 'passed']);
  box.git('add', '-A');
  box.git('commit', '-qm', 'x');
  assert.match(byId(box.cli('status').data.focused, 'list').why, /--gaps-of needs/);
  assert.match(box.cli('claim', '--check', 'list', '--worker', 'wsl').err, /their keys/);
});

test('a targeted check passes only if the report has each named fault, and an id cannot hide an earlier one', (t) => {
  const { box, faults, run } = setup(t, [
    focused('ids', ...only('dates.js:M2')), focused('unknown', ...only('dates.js:M2,dates.js:M99')), focused('plain', ...only('late-price')), focused('keys', ...only(KEY.late, KEY.early)),
  ]);
  faults({ [KEY.early]: 'killed', [KEY.late]: 'killed' });
  assert.equal(run('ids').ok, true);
  const unknown = run('unknown');
  assert.deepEqual([unknown.ok, unknown.state], [false, 'incomplete']);
  assert.match(unknown.why, /no result for dates\.js:M99\. Use the key/);
  assert.match(run('plain').why, /no result for late-price.*authored:ID with --mutants/);
  assert.equal(run('keys').ok, true);

  // A new branch takes the position M2, and the old fault is lost. The tool exits 0 and shows one caught fault.
  faults({ [KEY.early]: 'killed', [KEY.fresh]: 'killed', [KEY.late]: 'survived' });
  const shifted = run('ids');
  assert.deepEqual([shifted.ok, shifted.state], [false, 'incomplete']);
  assert.ok(shifted.why.includes(KEY.fresh) && shifted.why.includes(KEY.late), shifted.why);
  assert.match(run('ids', '--retry', 'again').why, /now names another fault/, 'a repeat does not accept the new meaning');
  assert.match(run('keys').why, /lost coverage of src\/dates\.js#late/, 'the key still names the lost fault');

  const moved = { dates: { [KEY.late]: 'The branch was removed.' } };
  box.savePlan({ ...PLAN, checks: [focused('ids', ...only('dates.js:M2')), full], retired: moved });
  faults({ [KEY.early]: 'killed', [KEY.fresh]: 'killed' });
  assert.equal(run('ids').ok, true, 'a fault that was retired on purpose does not block');
});

test('only the real tool counts, and a failed run says nothing about the faults', (t) => {
  const { box, faults, run } = setup(t, [focused('faults', ...only('early,late'))]);
  box.env.CRASH = 'yes';
  faults({ ...FAULTS, early: 'killed', late: 'killed', ghost: 'killed' });
  box.savePlan({ ...PLAN, checks: [focused('faults', ...only('early,late,ghost')), full] });
  assert.match(run('faults').why, /exit code 1/);
  delete box.env.CRASH;
  box.savePlan({ ...PLAN, checks: [focused('faults', ...only('early,late')), full] });
  faults(FAULTS);
  assert.equal(run('faults').ok, true);
  box.git('add', '-A');
  box.commit({ 'oracles/dates.md': 'x\n' });
  assert.equal(box.cli('run').code, 0);
  assert.equal(byId(box.cli('status').data.focused, 'faults').faults.notRun, 0, 'the failed run is no baseline');

  // A wrapper with the same name on PATH can hide --source.
  mkdirSync(box.at('fake'));
  writeFileSync(box.at('fake/oracle-gaps'), `#!/bin/sh\nexec "${box.at('bin/oracle-gaps')}" "$@" --source src\n`);
  chmodSync(box.at('fake/oracle-gaps'), 0o755);
  box.env.PATH = `${box.at('fake')}:${box.env.PATH}`;
  box.write('oracles/dates.md', 'y\n');
  assert.match(run('faults').why, /is not the oracle-gaps of @tanstack\/oracles/);
});

test('a remote answer with a failed exit code or unknown names teaches and proves nothing', (t) => {
  const { box } = setup(t, [focused('faults', ...only('early,late')), focused('ids', ...only('dates.js:M2'))]);
  box.commit({ 'oracles/dates.md': 'x\n' });
  assert.match(box.cli('claim', '--check', 'ids', '--worker', 'wsl').err, /can mean another fault/);
  const finish = (changes) => {
    const mine = box.cli('claim', '--check', 'faults', '--worker', 'wsl').data;
    writeFileSync(box.at('answer.json'), JSON.stringify({ ...mine.answer, host: 'wsl', evidence: 'results.json', partial: true, cases: { early: 'killed', late: 'killed' }, ...changes }));
    return box.cli('finish', '--job', mine.job, '--result', box.at('answer.json'));
  };
  assert.equal(finish({ exitCode: 1, cases: { early: 'killed', late: 'killed', bogus: 'killed' } }).data.state, 'failed');
  assert.match(finish({ cases: { early: 'killed' } }).data.why, /no result for late/);
  assert.equal(finish({}).data.ok, true);
  assert.equal(byId(box.cli('status').data.focused, 'faults').faults.notRun, 0, 'the fault of the failed run is not known');
});
