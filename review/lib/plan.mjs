import { posix } from 'node:path';
import { git, search } from './git.mjs';
import { digest, isInside, matches, readJson, realPath, refuse, sha256 } from './util.mjs';

// A change to one of these can affect every check, whatever its inputs say.
export const SHARED = [
  '**/{package.json,package-lock.json,pnpm-lock.yaml,pnpm-workspace.yaml,yarn.lock,bun.lock,bun.lockb,turbo.json}',
  '**/{Cargo.toml,Cargo.lock,go.mod,go.sum,pyproject.toml,uv.lock,Dockerfile,Makefile}',
  '**/tsconfig*.json', '**/*.config.*', '**/.env*', '**/{.npmrc,.nvmrc,.node-version,.tool-versions,.gitattributes}',
  '.github/**',
];
const CODE = '**/*.{ts,tsx,mts,cts,js,jsx,mjs,cjs}';
const ENDINGS = ['', '.ts', '.tsx', '.mts', '.cts', '.js', '.jsx', '.mjs', '.cjs', '.d.ts', '.json',
  '/index.ts', '/index.tsx', '/index.js', '/index.jsx', '/index.mjs'];
// These options make oracle-gaps judge only part of the faults.
const PARTIAL = /^--(only|gaps-of|diff-base|source|sample|no-mutants)(=|$)/;

const KEYS = {
  plan: ['schema', 'maxAgeHours', 'aliases', 'risk', 'areas', 'checks', 'retired'],
  check: ['id', 'stage', 'argv', 'cwd', 'inputs', 'environment', 'timeoutMinutes', 'report', 'suite', 'targeted', 'covers'],
  area: ['id', 'kind', 'paths', 'callers', 'witness', 'evidence', 'covers'],
  environment: ['commands', 'files', 'env'],
};
const known = (value, kind, name) => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) refuse(`${name} must be an object.`);
  const extra = Object.keys(value).find((key) => !KEYS[kind].includes(key));
  if (extra) refuse(`${name} has an unknown field "${extra}".`);
};
const texts = (value, name, { empty = true } = {}) => {
  if (!Array.isArray(value) || value.some((item) => typeof item !== 'string' || !item) || (!empty && !value.length))
    refuse(`${name} must be a list of text${empty ? '' : ' with at least one item'}.`);
  return value;
};

/** Checks a plan. It is the only source of commands, so an unclear field stops here. */
export function validatePlan(plan) {
  known(plan, 'plan', 'The plan');
  if (plan.schema !== 1) refuse('The plan needs "schema": 1.');
  const maxAgeHours = plan.maxAgeHours ?? 12;
  if (!(maxAgeHours > 0 && maxAgeHours <= 168)) refuse('maxAgeHours must be from 0 to 168.');
  const ids = new Set();
  const named = (value, name) => {
    if (typeof value !== 'string' || !/^[A-Za-z0-9][\w-]{0,63}$/.test(value) || ids.has(`${name} ${value}`))
      refuse(`Each ${name} needs its own short id (letters, digits, - and _).`);
    ids.add(`${name} ${value}`);
  };
  const checks = (plan.checks ?? []).map((check) => {
    known(check, 'check', `Check ${check?.id}`);
    named(check.id, 'check');
    const where = `Check ${check.id}`;
    if (!['focused', 'final'].includes(check.stage)) refuse(`${where}: stage must be "focused" or "final".`);
    texts(check.argv, `${where}: argv`, { empty: false });
    for (const field of ['inputs', 'covers']) if (check[field]) texts(check[field], `${where}: ${field}`);
    if (check.cwd && (posix.isAbsolute(check.cwd) || posix.normalize(check.cwd).startsWith('..'))) refuse(`${where}: cwd must be inside the repository.`);
    const timeoutMinutes = check.timeoutMinutes ?? 30;
    if (!(timeoutMinutes > 0 && timeoutMinutes <= 1440)) refuse(`${where}: timeoutMinutes must be from 0 to 1440.`);
    if (check.environment) {
      known(check.environment, 'environment', `${where}: environment`);
      for (const field of ['files', 'env']) texts(check.environment[field] ?? [], `${where}: environment.${field}`);
      for (const command of check.environment.commands ?? []) texts(command, `${where}: environment.commands`, { empty: false });
    }
    const gaps = check.argv.some((part) => /(^|\/)oracle-gaps$/.test(part));
    if (gaps && check.report !== 'oracle-gaps') refuse(`${where}: oracle-gaps exits 0 even with gaps. Add "report": "oracle-gaps" and "--out", "{report}".`);
    if (check.report && !['oracle-gaps', 'cases'].includes(check.report)) refuse(`${where}: report must be "oracle-gaps" or "cases".`);
    if (check.report && !check.argv.some((part) => part.includes('{report}'))) refuse(`${where}: argv must write its report to {report}.`);
    const partial = check.report === 'oracle-gaps' && check.argv.some((part) => PARTIAL.test(part));
    if (partial && !check.targeted) refuse(`${where}: this oracle-gaps command judges only some faults. Mark it "targeted": true.`);
    if (check.targeted && check.stage === 'final') refuse(`${where}: a targeted check cannot be a final check.`);
    if (check.suite && !check.report) refuse(`${where}: a suite needs a report.`);
    return { ...check, timeoutMinutes, suite: check.report ? (check.suite ?? check.id) : undefined };
  });
  if (!checks.some((check) => check.stage === 'final')) refuse('The plan needs at least one final check.');
  for (const { suite, targeted } of checks)
    if (targeted && !checks.some((check) => check.stage === 'final' && check.suite === suite))
      refuse(`Suite ${suite} has only targeted checks. Add its complete check as a final check.`);
  const areas = (plan.areas ?? []).map((area) => {
    known(area, 'area', `Area ${area?.id}`);
    named(area.id, 'area');
    if (!['checks', 'code'].includes(area.kind)) refuse(`Area ${area.id}: kind must be "checks" or "code".`);
    texts(area.paths, `Area ${area.id}: paths`, { empty: false });
    for (const field of ['callers', 'covers']) if (area[field]) texts(area[field], `Area ${area.id}: ${field}`);
    if (!area.evidence || typeof area.evidence !== 'string') refuse(`Area ${area.id}: say in "evidence" why its effect stays contained.`);
    if (area.kind === 'checks' && area.callers) refuse(`Area ${area.id}: only checks may use a checks area, so it has no "callers".`);
    if (area.witness && !(typeof area.witness.file === 'string' && typeof area.witness.contains === 'string' && area.witness.contains.trim())) refuse(`Area ${area.id}: witness needs "file" and "contains".`);
    return area;
  });
  for (const risk of plan.risk ?? []) {
    texts(risk?.paths, 'risk: paths', { empty: false });
    if (typeof risk.reason !== 'string') refuse('Each risk needs a "reason".');
  }
  for (const [suite, cases] of Object.entries(plan.retired ?? {}))
    for (const [name, reason] of Object.entries(cases))
      if (typeof reason !== 'string' || !reason.trim()) refuse(`Retired fault ${suite}/${name} needs a reason.`);
  return { ...plan, maxAgeHours, aliases: plan.aliases ?? {}, risk: plan.risk ?? [], areas, checks, retired: plan.retired ?? {} };
}

/** Reads the lead's plan. A plan inside a checkout of the candidate could be changed by it. */
export function loadPlan(file, repo) {
  if (!file) refuse('Give the plan with --plan FILE.');
  const path = realPath(file);
  const folders = git(repo.top, ['worktree', 'list', '--porcelain']).split('\n')
    .filter((line) => line.startsWith('worktree ')).map((line) => line.slice(9));
  for (const folder of [repo.top, repo.common, ...folders])
    if (isInside(path, folder)) refuse(`The plan is inside ${folder}. Keep it outside the repository, so a candidate cannot change its commands.`);
  const plan = readJson(path) ?? refuse(`There is no plan at ${file}.`);
  return { ...validatePlan(plan), file: path, sha256: digest(plan) };
}

/**
 * Finds the files that each check depends on. Declared inputs count only when
 * the check also declares its environment and every import can be followed.
 */
export function inputResolver(plan, snapshot) {
  const paths = [...snapshot.files.keys()];
  let graph;
  const build = () => {
    const links = new Map();
    const top = new Set(paths.filter((path) => path.includes('/')).map((path) => path.split('/')[0]));
    const packages = new Map();
    for (const { path, text } of search(snapshot.run, ['"name"'], { paths: [':(glob)**/package.json'] })) {
      const name = /"name"\s*:\s*"([^"]+)"/.exec(text)?.[1];
      if (name && path.includes('/')) packages.set(name, posix.dirname(path));
    }
    const find = (target) => {
      const plain = target.replace(/[?#].*$/, '');
      const swapped = plain.replace(/\.([mc]?)js(x?)$/, '.$1ts$2');
      return ENDINGS.flatMap((ending) => [plain + ending, swapped + ending]).find((path) => snapshot.files.has(path));
    };
    const rows = search(snapshot.run, ['(from|import|require)[ (]*[\'"`]', '[\'"`]\\.\\.?[/\'"`]'],
      { regex: true, paths: [`:(glob)**`] }).filter(({ path }) => matches(path, [CODE]));
    for (const { path, text } of rows) {
      const entry = links.get(path) ?? { files: new Set(), folders: new Set(), unclear: null };
      links.set(path, entry);
      for (const [, loads, , name] of text.matchAll(/(\b(?:from|import|require)[ (]*)?(['"`])((?:(?!\2).)+)\2/g)) {
        const relative = /^\.\.?(\/|$)/.test(name);
        const alias = Object.keys(plan.aliases).filter((prefix) => name.startsWith(prefix)).sort((a, b) => b.length - a.length)[0];
        if (!relative && !loads) continue;
        if (relative || alias !== undefined) {
          const target = posix.normalize(relative ? posix.join(posix.dirname(path), name) : plan.aliases[alias] + name.slice(alias.length));
          const found = name.includes('${') ? undefined : find(target);
          if (found) entry.files.add(found);
          else if (loads) entry.unclear ??= `${path} loads ${name}, which is not a tracked file`;
          continue;
        }
        const owner = [...packages.keys()].find((item) => name === item || name.startsWith(`${item}/`));
        if (owner) entry.folders.add(packages.get(owner));
        else if (/^(@\/|~|#)/.test(name) || (name.includes('/') && top.has(name.split('/')[0]))) entry.unclear ??= `${path} loads ${name} through an alias that the plan does not list`;
      }
    }
    return links;
  };
  return (check) => {
    const whole = (why) => ({ files: new Set(paths), whole: true, why });
    if (!check.inputs) return whole('the check does not declare inputs');
    if (!check.environment) return whole('the check does not declare its environment');
    graph ??= build();
    const files = new Set();
    const queue = paths.filter((path) => matches(path, [...check.inputs, ...SHARED]));
    if (!paths.some((path) => matches(path, check.inputs))) return whole('its inputs match no file');
    while (queue.length) {
      const path = queue.pop();
      if (files.has(path)) continue;
      files.add(path);
      const entry = graph.get(path);
      if (!entry) continue;
      if (entry.unclear) return whole(entry.unclear);
      queue.push(...entry.files);
      for (const folder of entry.folders) queue.push(...paths.filter((item) => item.startsWith(`${folder}/`)));
    }
    return { files, whole: false, why: null };
  };
}

/** The identity of one run: the same command on the same content. A new commit with the same content keeps it. */
export function keyOf(check, inputs, snapshot, { base, head }) {
  const { id, stage, argv, cwd, environment, report, suite, targeted } = check;
  const content = inputs.whole ? snapshot.tree : sha256([...inputs.files].sort().map((path) => `${path}\0${snapshot.files.get(path)}\n`).join(''));
  const uses = (name) => argv.some((part) => part.includes(`{${name}}`));
  // A final check without declared inputs can also depend on the base. The commit itself never matters.
  return digest({
    id, stage, argv, cwd, environment, report, suite, targeted, content,
    base: uses('base') || (stage === 'final' && inputs.whole) ? base : null,
    head: uses('head') ? head : null,
  });
}

/** The focused checks that a set of changed paths affects, with the reason for each. */
export function selectChecks(plan, resolve, changed) {
  const touched = plan.areas.filter((area) => changed.some((path) => matches(path, area.paths)));
  const covers = new Set(touched.flatMap((area) => area.covers ?? []));
  const covered = new Set();
  const selected = [];
  for (const check of plan.checks.filter((item) => item.stage === 'focused')) {
    const inputs = resolve(check);
    const hits = changed.filter((path) => inputs.files.has(path) || inputs.whole || matches(path, [...(check.inputs ?? []), ...SHARED]));
    const rule = (check.covers ?? []).find((name) => covers.has(name));
    if (!hits.length && !rule) continue;
    if (!inputs.whole) for (const path of hits) covered.add(path);
    selected.push({ check, inputs, reason: hits.length ? `${hits[0]}${hits.length > 1 ? ` and ${hits.length - 1} more` : ''}` : `covers ${rule}` });
  }
  const whole = selected.some(({ inputs }) => inputs.whole);
  return { selected, uncovered: whole ? [] : changed.filter((path) => !covered.has(path)) };
}
