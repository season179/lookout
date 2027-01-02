import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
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

/** The faults that the task remembers, one list per saved event. */
const learned = (box) => {
  const log = join(box.at('state'), readdirSync(box.at('state'))[0], 'tasks/work/events');
  return readdirSync(log).sort().map((name) => JSON.parse(readFileSync(join(log, name), 'utf8'))).filter((event) => event.kind === 'faults').map((event) => event.cases);
};

test('a rejected run leaves no trace in the known faults, so a correct run passes after it', (t) => {
  const { box, faults, run } = setup(t, [focused('ids', ...only('dates.js:M2')), focused('names', ...only('early'))]);
  const before = { [KEY.early]: 'killed', [KEY.late]: 'killed' };
  faults(before);
  assert.equal(run('ids').ok, true);
  faults({ [KEY.early]: 'killed', [KEY.fresh]: 'killed', [KEY.late]: 'killed' });
  assert.match(run('ids').why, /now names another fault/);
  assert.match(run('names').why, /no result for early/);
  assert.deepEqual(learned(box), [{ [KEY.late]: 'killed' }], 'neither the moved id nor the unknown name taught anything');
  faults({ ...before, more: 'killed' });
  const reverted = run('ids');
  assert.deepEqual([reverted.action, reverted.ok], ['ran', true], reverted.why);

  // A complete run with a real gap does count: the gap stays on the list of repairs, and a later catch is a repair.
  faults({ ...before, early: 'survived' });
  assert.match(run('names').why, /not caught: early/);
  assert.deepEqual(box.cli('select').data.repair, [{ suite: 'dates', faults: ['early'] }]);
  faults({ ...before, early: 'killed' });
  assert.deepEqual(run('names').repaired, ['early']);
});

test('a partial answer for a final check teaches nothing, and the real run passes', (t) => {
  const { box } = setup(t, [focused('faults', ...only('early,late'))]);
  box.commit({ 'oracles/dates.md': 'x\n' });
  box.cli('run');
  box.record(box.handoff().data);
  const answer = (changes) => {
    const mine = box.cli('claim', '--check', 'all-faults', '--worker', 'wsl');
    assert.equal(mine.code, 0, mine.err);
    writeFileSync(box.at('answer.json'), JSON.stringify({ ...mine.data.answer, host: 'wsl', evidence: 'results.json', cases: { ...FAULTS, bogus: 'killed' }, ...changes }));
    return box.cli('finish', '--job', mine.data.job, '--result', box.at('answer.json')).data;
  };
  assert.deepEqual([answer({ partial: true }).state, answer({ partial: false, cases: {} }).state], ['incomplete', 'incomplete']);
  assert.equal(answer({ partial: false, cases: { bogus: 'uncovered' } }).ok, false);
  assert.equal(learned(box).some((cases) => 'bogus' in cases), false);
  const real = box.cli('run', '--stage', 'final', '--retry', 'the real run');
  assert.equal(real.code, 0, JSON.stringify(real.data?.results));
  assert.equal(box.cli('status').data.ready, true);
});

test('a key or a folder with "=" works as its own item', (t) => {
  const key = 'src/dates.js#eq:if-true:if ( day === 1 ) return a == b';
  const { box, faults, run } = setup(t, []);
  const folder = box.at('faults=1');
  const mutants = (outcome) => writeFileSync(join(folder, 'a.json'), JSON.stringify([{ id: 'x', outcome }]));
  mkdirSync(folder);
  mutants('killed');
  box.savePlan({ ...PLAN, checks: [focused('equal', ...only(key), '--mutants', folder), { ...full, argv: ['oracle-gaps', '--package', '.', '--mutants', folder, '--out', '{report}'] }] });
  faults({ ...FAULTS, [key]: 'killed' });
  assert.deepEqual([run('equal').ok, run('equal').action], [true, 'reused']);
  mutants('survived');
  assert.equal(run('equal').action, 'ran', 'the files in that folder are inputs');
});

test('the shell file of pnpm counts with its own content', (t) => {
  const { box, run, faults } = setup(t, [focused('faults', ...only('early,late'))]);
  const shim = box.at('node_modules/.bin/oracle-gaps');
  const write = (more = '') => {
    mkdirSync(dirname(shim), { recursive: true });
    writeFileSync(shim, `#!/bin/sh\nbasedir=$(dirname "$0")\n${more}exec node "$basedir/../@tanstack/oracles/oracle-gaps/index.mjs" "$@"\n# cmd-shim-target=../@tanstack/oracles/oracle-gaps/index.mjs\n`);
    chmodSync(shim, 0o755);
  };
  write();
  box.env.PATH = `${dirname(shim)}:${box.env.PATH}`;
  faults({ ...FAULTS, more: 'killed' });
  const first = run('faults');
  assert.deepEqual([first.ok, run('faults').action], [true, 'reused'], first.why);
  write('export NODE_OPTIONS=\n');
  box.write('oracles/other.md', '');
  rmSync(join(box.repo, 'oracles/other.md'));
  assert.equal(run('faults').action, 'ran', 'an edited shell file is another tool');
});
