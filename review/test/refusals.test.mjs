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
  refused({ ...PLAN, checks: 'all' }, /checks must be a list/);
  refused({ ...PLAN, retired: { dates: ['early'] } }, /needs a reason|must be an object/);
  const gaps = (...argv) => withCheck({ argv });
  const tool = ['oracle-gaps', '--package', '.'];
  const out = ['--out', '{report}'];
  for (const flag of [['--gaps-of', 'x'], ['--diff-base', '{base}'], ['--source', 'x'], ['--source=x'], ['--sample=3'], ['--only', 'a#b:c']])
    refused(withCheck({ targeted: undefined, argv: ['pnpm', 'exec', ...tool, ...flag, ...out] }), /judges only some faults/);
  // Each of these could hide a selection that the report does not show.
  for (const argv of [['sh', 'gaps.sh', '{report}'], ['pnpm', 'run', 'gaps', ...out], ['pnpm', 'oracle-gaps', ...out], ['npx', ...tool, ...out], ['env', ...tool, ...out], ['scripts/oracle-gaps', ...out]])
    refused({ ...PLAN, checks: [{ ...PLAN.checks.at(-1), argv }] }, /call oracle-gaps directly/);
  refused(withCheck({ report: undefined, suite: undefined, argv: ['sh', '-c', 'oracle-gaps --package .'] }), /exits 0 even with gaps/);
  refused(gaps('sh', '-c', 'oracle-gaps --package . --out "$1"', 'sh', '{report}'), /call oracle-gaps directly/);
  for (const flag of ['--no-mutants', '--daemon', '--help', 'start', '--surprise']) refused(gaps(...tool, flag, ...out), /not a check that can count/);
  refused(gaps(...tool, '--diff-base', 'main', ...out), /full commit SHA/);
  // The real tool cuts a value at its second "=", so the plan would show something else than what runs.
  for (const flag of ['--only=src/a.js#eq:if-true:if ( day === 1 )', '--mutants=/faults=1', '--gaps-of=/lists=1', '--diff-base={base}=bogus', '--source=a=b']) refused(gaps(...tool, flag, ...out), /cuts .* at its second "="\. Give the value as its own item/);
  refused(gaps(...tool, '--only', 'early', '--out={report}=extra'), /cuts --out=\{report\}=extra/);
  for (const flag of ['--ordinary=false', '--no-store=', '--ordinary=true']) refused(gaps(...tool, '--only', 'early', flag, ...out), /ignores the value/);
  for (const flag of ['--source=', '--only=', '--gaps-of=']) refused(gaps(...tool, flag, ...out), /has no value/);
  refused(gaps(...tool, '--only', 'early', '--out', 'elsewhere', '{report}'), /write its report|not a check/);
  refused(gaps(...tool, '--only', 'early', ...out, '--out', 'elsewhere'), /given twice/);
  refused(gaps(...tool, ...out), /tries every fault/);
  refused({ ...PLAN, checks: [{ ...PLAN.checks.at(-1), stage: 'focused' }, ...PLAN.checks.slice(3)].map((item, index) => ({ ...item, id: `c${index}` })) }, /tries every fault/);
  refused(gaps(...tool, '--mutants', 'faults', '--only', 'authored:x', ...out), /final check would never try those faults/);
  // The tool reads --mutants from its own folder, so the same text can mean two folders.
  const final = (change, folder) => ({ ...PLAN.checks.at(-1), ...change, argv: [...tool, '--mutants', folder, ...out] });
  const pair = (cwd, folder, other) => ({ ...PLAN, checks: [{ ...check, cwd, argv: [...tool, '--mutants', folder, '--only', 'authored:x', ...out] }, other] });
  refused(pair('src', 'faults', final({ cwd: 'oracles' }, 'faults')), /uses the same folder/);
  refused(pair('src', 'faults', final({}, 'faults')), /uses the same folder/);
  for (const same of [pair('src', 'faults', final({}, './src/faults/')), pair('src', '../faults', final({ cwd: 'oracles' }, '../faults')), pair('src', '/shared/faults/', final({}, '/shared/faults'))]) {
    box.savePlan(same);
    assert.equal(box.cli('select').code, 0);
  }
  appendFileSync(box.at('plan.json'), 'x');
  assert.match(box.cli('select').err, /damaged/);
});

test('a final check must use the same folder of faults, wherever the repository is', (t) => {
  const box = make(t);
  const check = (id, [cwd, folder], ...only) => ({ ...PLAN.checks.find((item) => item.id === id), cwd, argv: ['oracle-gaps', '--package', '.', '--mutants', folder, ...only, '--out', '{report}'] });
  const select = (focused, final) => {
    box.savePlan({ ...PLAN, checks: [check('faults', focused, '--only', 'authored:x'), check('all-faults', final)] });
    return box.cli('select');
  };
  const root = undefined;
  for (const [focused, final] of [
    [[root, '../faults'], [root, '../../faults']], [[root, '../faults'], [root, '/faults']], [[root, '../repository/faults'], [root, 'faults']],
    [['src', '../../../faults'], ['src', '../../faults']], [['src', '../../faults'], [root, '../../faults']], [[root, 'repository/faults'], [root, '/repository/faults']], [[root, '..'], [root, '/']],
  ]) {
    for (const [one, two] of [[focused, final], [final, focused]]) {
      const result = select(one, two);
      assert.equal(result.code, 2, JSON.stringify([one, two]));
      assert.match(result.err, /uses the same folder/);
    }
  }
  for (const [focused, final] of [
    [['src', '../../faults'], [root, '../faults']], [['src/deep/', '../../../faults/'], ['oracles', './../../faults']], [['src', '..'], [root, './']], [['src', '../src/./faults//'], ['./src', 'faults']],
    [['src', '/shared/x/../faults/'], [root, '/shared/faults']],
  ]) assert.equal(select(focused, final).code, 0, JSON.stringify([focused, final]));
});
