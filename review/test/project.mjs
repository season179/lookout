import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
import { finding, sandbox } from './sandbox.mjs';

export const environment = { commands: [['node', '--version']], env: ['RUNS', 'CRASH'] };
export const hold = { ...environment, env: ['RUNS', 'HOLD', 'TOUCH'] };
export const PLAN = {
  schema: 1,
  areas: [{ id: 'oracle', kind: 'checks', paths: ['oracles/**'], witness: { file: 'test.config.json', contains: 'oracles/**' }, evidence: 'Only the test runner loads these files.', covers: ['dates'] }],
  checks: [
    { id: 'a', stage: 'focused', argv: ['check', 'a', 'src/a.js'], inputs: ['src/a.js'], environment: hold },
    { id: 'b', stage: 'focused', argv: ['check', 'b', 'src/b.js'], inputs: ['src/b.js'], environment },
    { id: 'faults', stage: 'focused', argv: ['oracle-gaps', '--package', '.', '--only', 'early,late', '--out', '{report}'], report: 'oracle-gaps', suite: 'dates', targeted: true, inputs: ['oracles/**'], environment },
    { id: 'full', stage: 'final', argv: ['check', 'full'], environment },
    { id: 'all-faults', stage: 'final', argv: ['oracle-gaps', '--package', '.', '--out', '{report}'], report: 'oracle-gaps', suite: 'dates', environment },
  ],
};
export const FAULTS = { early: 'killed', late: 'killed', other: 'killed' };
export const FILES = {
  'src/a.js': "import { c } from './c.js';\nexport const a = c;\n", 'src/b.js': 'export const b = 1;\n', 'src/c.js': 'export const c = 1;\n',
  'oracles/faults.json': JSON.stringify(FAULTS), 'oracles/dates.md': 'Dates.\n', 'test.config.json': '{"include":"oracles/**"}\n', '.gitignore': 'ignored\n',
};
export const make = (t, plan = PLAN) => sandbox(t, { files: FILES, plan });
export const sha = (data) => createHash('sha256').update(data).digest('hex');
export const byId = (items, id) => items.find((item) => item.id === id);

// A small page that shows one label. The label is an area with a known caller, so its repairs can have a small review.
const LABEL_PLAN = {
  schema: 1,
  areas: [{ id: 'label', kind: 'code', paths: ['src/label.js'], callers: ['src/page.js'], evidence: 'Only the page shows the label.' }],
  checks: [
    { id: 'page', stage: 'focused', argv: ['check', 'page', 'src/page.js'], inputs: ['src/page.js'], environment },
    { id: 'full', stage: 'final', argv: ['check', 'full'], environment },
    { id: 'guide', stage: 'final', argv: ['check', 'guide'], inputs: ['docs/**'], environment },
  ],
};
const LABEL_FILES = { 'src/label.js': "export const label = 'one';\n", 'src/page.js': "import { label } from './label.js';\nexport const page = label;\n", 'docs/guide.md': 'Guide.\n' };
const label = (text) => ({ 'src/label.js': `export const label = '${text}';\n` });
/** A candidate whose first, full review asked for a change. */
export const reviewed = (t) => {
  const box = sandbox(t, { files: LABEL_FILES, plan: LABEL_PLAN });
  box.commit({ ...label('two'), 'docs/guide.md': 'New guide.\n' });
  box.cli('run');
  const first = box.handoff().data;
  assert.equal(first.scope, 'full', 'the first review covers the full diff');
  box.record(first, { verdict: 'changes', findings: [finding('F1', { where: 'src/label.js:1' })] });
  return { box, first };
};
/** Commits a new label, runs the focused checks and writes the handoff. */
export const relabel = (box, text) => {
  box.commit(label(text));
  assert.equal(box.cli('run').code, 0);
  return box.handoff().data;
};
