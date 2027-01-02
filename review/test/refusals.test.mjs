import assert from 'node:assert/strict';
import { appendFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { FILES, PLAN, make } from './project.mjs';
import { AUTHOR, REVIEWER } from './sandbox.mjs';

test('unclear candidates are refused', (t) => {
  const box = make(t);
  const head = box.commit({ 'src/b.js': 'export const b = 2;\n' });
  box.cli('run');
  const refused = (pattern, result) => {
    assert.equal(result.code, 2, JSON.stringify(result));
    assert.match(result.err, pattern);
  };
  refused(/branch name can move/, box.handoff('--base', 'main'));
  box.git('branch', 'abcdef1', box.base);
  refused(/names a branch or tag|not in this repository/, box.handoff('--base', 'abcdef1'));
  box.git('branch', '-D', 'abcdef1');
  refused(/no changes/, box.handoff('--base', head));
  refused(/not independent/, box.cli('handoff', '--contributor', AUTHOR, '--contributor', 'openai:gpt-6', '--reviewer', 'openai:gpt-6-mini'));
  refused(/does not name the model/, box.cli('handoff', '--contributor', 'fireworks:fireworks/auto', '--reviewer', REVIEWER));
  refused(/Name everyone/, box.cli('handoff', '--reviewer', REVIEWER));

  box.write('new.txt', 'x');
  refused(/uncommitted work \(new.txt\)/, box.handoff());
  rmSync(join(box.repo, 'new.txt'));
  box.git('update-index', '--skip-worktree', 'src/c.js');
  box.write('src/c.js', 'export const c = 99;\n');
  assert.equal(box.git('status', '--porcelain'), '', 'git status cannot see this edit');
  refused(/git status does not show/, box.handoff());
  box.write('src/c.js', FILES['src/c.js']);

  writeFileSync(join(box.repo, 'ignored'), JSON.stringify(PLAN));
  refused(/plan is inside/, box.handoff('--plan', join(box.repo, 'ignored')));
  box.git('worktree', 'add', '-q', box.at('other'), head);
  writeFileSync(box.at('other/ignored'), JSON.stringify(PLAN));
  refused(/plan is inside/, box.handoff('--plan', box.at('other/ignored')));
  refused(/outside the repository/, box.handoff('--state', join(box.repo, 'state')));
  assert.equal(box.handoff().code, 0, 'the same candidate is accepted when nothing is unclear');
});

test('the plan is the only source of commands', (t) => {
  const box = make(t);
  const check = PLAN.checks[2];
  const refused = (plan, pattern) => {
    box.savePlan(plan);
    const result = box.cli('select');
    assert.equal(result.code, 2);
    assert.match(result.err, pattern);
  };
  const withCheck = (change) => ({ ...PLAN, checks: [{ ...check, ...change }, ...PLAN.checks.slice(3)] });
  refused(withCheck({ targeted: undefined }), /judges only some faults/);
  refused(withCheck({ report: undefined, suite: undefined }), /exits 0 even with gaps/);
  refused(withCheck({ argv: ['oracle-gaps', '--package', '.'] }), /must write its report/);
  refused(withCheck({ comand: 'x' }), /unknown field "comand"/);
  refused({ ...PLAN, checks: PLAN.checks.slice(0, 4) }, /only targeted checks/);
  refused({ ...PLAN, checks: PLAN.checks.slice(0, 2) }, /at least one final check/);
  for (const flag of ['--gaps-of', '--diff-base', '--source', '--sample=3', '--no-mutants'])
    refused(withCheck({ targeted: undefined, argv: ['pnpm', 'exec', 'oracle-gaps', flag, 'x', '--out', '{report}'] }), /judges only some faults/);
  appendFileSync(box.at('plan.json'), 'x');
  assert.match(box.cli('select').err, /damaged/);
});
