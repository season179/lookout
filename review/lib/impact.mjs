import { posix } from 'node:path';
import { changesOf, diffOf, git, search } from './git.mjs';
import { SHARED } from './plan.mjs';
import { areaOf, risksOf } from './review.mjs';
import { matches, plural } from './util.mjs';

const CODE = /\.([mc]?[jt]sx?|py|rb|rs|go|swift|java|kt|blood|sh)$/;
const GENERIC = /^(index|main|mod|lib|app|types?|utils?|common|constants?|config|helpers?|test)$/i;
const escape = (word) => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Files that name a changed file. A text search finds evidence. It never proves that nothing else exists. */
function referencesTo(repo, at, path) {
  const file = posix.basename(path);
  const word = CODE.test(file) || file.endsWith('.json') ? file.replace(/\.[^.]+$/, '') : file;
  if (word.length < 4 || GENERIC.test(word)) return { rows: [], why: `"${word}" is too general to search for` };
  const exact = new RegExp(`(?<![\\w-])${escape(word)}(?:\\.(?:[mc]?[jt]sx?|d\\.ts|json))?(?![\\w-]|\\.\\w)`, 'i');
  const rows = search((args, options) => git(repo.top, args, options), [word], { at })
    .filter((row) => row.path !== path && !row.path.endsWith('.md') && exact.test(row.text))
    .map(({ path: from, line }) => ({ path: from, line }));
  return { rows, why: null };
}

const shape = (change) => {
  if (/[\x00-\x1f]/.test(change.path)) return 'its name has a control character';
  if (change.after === '160000' || change.before === '160000') return 'it is a submodule';
  if (change.after === '120000' || change.before === '120000') return 'it is a link';
  if (change.status === 'D') return 'it was deleted';
  if (change.status !== 'A' && change.before !== change.after) return 'its mode changed';
  return null;
};

/** The facts about the change from one revision to another that the scope decision needs. */
export function impactOf(repo, plan, from, to) {
  const changes = changesOf(repo, from, to);
  const paths = new Set(changes.map((change) => change.path));
  const once = (make, seen = new Map()) => (path) => seen.get(path) ?? seen.set(path, make(path)).get(path);
  const contentOf = once((path) => {
    try {
      return git(repo.top, ['show', `${to}:${path}`]);
    } catch {
      return '';
    }
  });
  const usesOf = once((path) => referencesTo(repo, to, path));
  const witnessOf = ({ witness, evidence }) => {
    if (paths.has(witness.file)) return { proof: null, missing: `${witness.file} changed too` };
    if (!contentOf(witness.file).includes(witness.contains)) return { proof: null, missing: `${witness.file} does not contain the expected text` };
    return { proof: `${witness.file} still has ${JSON.stringify(witness.contains)}. ${evidence}`, missing: null };
  };
  const isCheck = (path) => areaOf(plan.areas, path)?.kind === 'checks';
  /** A test file can name any subject. It counts as one only with a witness, and if nothing but tests uses it. */
  const onlyTests = once((path) => {
    const { witness, ...area } = areaOf(plan.areas, path) ?? {};
    const uses = usesOf(path);
    return Boolean(area.kind === 'checks' && witness && witnessOf({ witness, ...area }).proof && !uses.why && uses.rows.every((row) => isCheck(row.path)));
  });
  const delta = changes.map((change) => {
    const { path } = change;
    const bytes = diffOf(repo, from, to, path);
    const patch = bytes.toString('utf8');
    // The lines around a change and the function name in its header also say what it touches.
    const hunks = patch.includes('\n@@') ? patch.slice(patch.indexOf('\n@@')) : '';
    const area = areaOf(plan.areas, path);
    const { rows, why } = usesOf(path);
    // A test that names the file does not show who uses it.
    const users = rows.filter((row) => areaOf(plan.areas, row.path)?.id !== area?.id && !isCheck(row.path));
    const expected = (item) => {
      const other = areaOf(plan.areas, item.path);
      return Boolean(area && (other?.id === area.id || other?.kind === 'checks' || matches(item.path, area.callers ?? [])));
    };
    return {
      path,
      status: change.status,
      area: area?.id ?? null,
      unusual: shape(change) ?? (patch.includes('\nGIT binary patch\n') ? 'it is binary' : Buffer.from(patch, 'utf8').equals(bytes) ? null : 'it is not UTF-8 text'),
      shared: plan.risk.find((risk) => matches(path, risk.paths))?.reason ?? (matches(path, SHARED) ? 'settings or dependencies' : null),
      risks: risksOf(path, `${hunks}\n${contentOf(path)}`),
      references: rows.map((row) => ({ ...row, expected: expected(row), risks: onlyTests(row.path) ? [] : risksOf(row.path, contentOf(row.path)) })),
      unsearchable: why,
      unproven: area && !area.witness && !users.length ? 'the search found no file that uses it, and the plan gives no witness' : null,
    };
  });
  const areas = plan.areas.map((area) => {
    const users = new Set(delta.filter((change) => change.area === area.id).flatMap((change) => change.references)
      .filter((row) => areaOf(plan.areas, row.path)?.id !== area.id).map((row) => row.path));
    const { proof, missing } = area.witness ? witnessOf(area)
      : users.size ? { proof: `the search found ${plural(users.size, 'file')} that use it, all expected. ${area.evidence}`, missing: null }
        : { proof: null, missing: 'the search found no caller, and the plan gives no witness' };
    return { id: area.id, kind: area.kind, proof, missing };
  });
  return { delta, areas };
}
