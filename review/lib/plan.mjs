import { posix } from 'node:path';
import { isBuiltin } from 'node:module';
import { blobsOf, git } from './git.mjs';
import { namesGaps, readGapsCommand } from './gaps.mjs';
import { loadsOf, pathsIn } from './imports.mjs';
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
const listed = (value, name) => (value === undefined ? [] : Array.isArray(value) ? value : refuse(`${name} must be a list.`));
const mapped = (value, name) => (value === undefined ? {} : value && typeof value === 'object' && !Array.isArray(value) ? value : refuse(`${name} must be an object.`));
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
  const checks = listed(plan.checks, 'checks').map((check) => {
    known(check, 'check', `Check ${check?.id}`);
    named(check.id, 'check');
    const where = `Check ${check.id}`;
    if (!['focused', 'final'].includes(check.stage)) refuse(`${where}: stage must be "focused" or "final".`);
    texts(check.argv, `${where}: argv`, { empty: false });
    for (const field of ['inputs', 'covers']) if (check[field] !== undefined) texts(check[field], `${where}: ${field}`);
    if (check.targeted !== undefined && typeof check.targeted !== 'boolean') refuse(`${where}: targeted must be true or false.`);
    if (check.cwd !== undefined && typeof check.cwd !== 'string') refuse(`${where}: cwd must be text.`);
    if (check.cwd && (posix.isAbsolute(check.cwd) || posix.normalize(check.cwd).startsWith('..'))) refuse(`${where}: cwd must be inside the repository.`);
    const timeoutMinutes = check.timeoutMinutes ?? 30;
    if (!(timeoutMinutes > 0 && timeoutMinutes <= 1440)) refuse(`${where}: timeoutMinutes must be from 0 to 1440.`);
    if (check.environment) {
      known(check.environment, 'environment', `${where}: environment`);
      for (const field of ['files', 'env']) texts(check.environment[field] ?? [], `${where}: environment.${field}`);
      for (const command of listed(check.environment.commands, `${where}: environment.commands`)) texts(command, `${where}: environment.commands`, { empty: false });
    }
    if (namesGaps(check.argv) && check.report !== 'oracle-gaps') refuse(`${where}: oracle-gaps exits 0 even with gaps. Add "report": "oracle-gaps" and "--out", "{report}".`);
    if (check.report && !['oracle-gaps', 'cases'].includes(check.report)) refuse(`${where}: report must be "oracle-gaps" or "cases".`);
    if (check.report && !check.argv.some((part) => part.includes('{report}'))) refuse(`${where}: argv must write its report to {report}.`);
    const gaps = check.report === 'oracle-gaps' ? readGapsCommand(check.argv, where) : undefined;
    if (gaps?.targeting.length && !check.targeted) refuse(`${where}: this oracle-gaps command judges only some faults. Mark it "targeted": true.`);
    if (gaps && !gaps.targeting.length && (check.targeted || check.stage === 'focused')) refuse(`${where}: this oracle-gaps command tries every fault. Make it a final check, or name the faults of this repair with --only and mark it "targeted": true.`);
    if (check.targeted && check.stage === 'final') refuse(`${where}: a targeted check cannot be a final check.`);
    if (check.suite && !check.report) refuse(`${where}: a suite needs a report.`);
    return { ...check, timeoutMinutes, gaps, suite: check.report ? (check.suite ?? check.id) : undefined };
  });
  if (!checks.some((check) => check.stage === 'final')) refuse('The plan needs at least one final check.');
  // Relative to the repository, with every leading "..", because the place of the repository is not part of the plan.
  const mutantsOf = ({ cwd, gaps }) => {
    const folder = gaps?.options.mutants;
    return folder && (posix.isAbsolute(folder) ? posix.resolve(folder) : posix.join(cwd ?? '.', folder).replace(/\/$/, ''));
  };
  for (const check of checks.filter((item) => item.targeted)) {
    const { id, suite } = check;
    const finals = checks.filter((item) => item.stage === 'final' && item.suite === suite);
    if (suite && !finals.length) refuse(`Suite ${suite} has only targeted checks. Add its complete check as a final check.`);
    if (mutantsOf(check) && !finals.some((item) => mutantsOf(item) === mutantsOf(check))) refuse(`Check ${id} uses --mutants ${check.gaps.options.mutants}, but no final check of suite ${suite} uses the same folder. The final check would never try those faults.`);
  }
  const areas = listed(plan.areas, 'areas').map((area) => {
    known(area, 'area', `Area ${area?.id}`);
    named(area.id, 'area');
    if (!['checks', 'code'].includes(area.kind)) refuse(`Area ${area.id}: kind must be "checks" or "code".`);
    texts(area.paths, `Area ${area.id}: paths`, { empty: false });
    for (const field of ['callers', 'covers']) if (area[field] !== undefined) texts(area[field], `Area ${area.id}: ${field}`);
    if (!area.evidence || typeof area.evidence !== 'string') refuse(`Area ${area.id}: say in "evidence" why its effect stays contained.`);
    if (area.kind === 'checks' && area.callers) refuse(`Area ${area.id}: only checks may use a checks area, so it has no "callers".`);
    if (area.witness && !(typeof area.witness.file === 'string' && typeof area.witness.contains === 'string' && area.witness.contains.trim())) refuse(`Area ${area.id}: witness needs "file" and "contains".`);
    return area;
  });
  const risks = listed(plan.risk, 'risk');
  for (const risk of risks) {
    texts(risk?.paths, 'risk: paths', { empty: false });
    if (typeof risk.reason !== 'string') refuse('Each risk needs a "reason".');
  }
  const aliases = mapped(plan.aliases, 'aliases');
  for (const [name, target] of Object.entries(aliases)) if (!name || typeof target !== 'string') refuse('Each alias needs a name and a folder.');
  const retired = mapped(plan.retired, 'retired');
  for (const [suite, cases] of Object.entries(retired))
    for (const [name, reason] of Object.entries(mapped(cases, `retired.${suite}`)))
      if (typeof reason !== 'string' || !reason.trim()) refuse(`Retired fault ${suite}/${name} needs a reason.`);
  return { ...plan, maxAgeHours, aliases, risk: risks, areas, checks, retired };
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
  const aliases = Object.keys(plan.aliases).sort((a, b) => b.length - a.length);
  const links = new Map();
  const read = (wanted) => blobsOf(snapshot.run, wanted.map((path) => snapshot.files.get(path).split(' ')[1])).map((blob) => blob.toString('utf8'));
  let names;
  /** The packages of this repository, and the ones that it declares as installed. */
  const packages = () => {
    if (names) return names;
    names = { own: new Map(), installed: new Set() };
    const manifests = paths.filter((path) => posix.basename(path) === 'package.json');
    for (const [index, text] of read(manifests).entries()) {
      let value;
      try {
        value = JSON.parse(text);
      } catch {
        continue;
      }
      if (value?.name && typeof value.name === 'string' && manifests[index].includes('/')) names.own.set(value.name, posix.dirname(manifests[index]));
      for (const field of ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'])
        for (const [name, version] of Object.entries(value?.[field] ?? {})) if (!/^(workspace|file|link|portal):/.test(version)) names.installed.add(name);
    }
    return names;
  };
  // Every match counts, because the order in which a tool tries them is not known here.
  const find = (target) => {
    const plain = target.replace(/[?#].*$/, '');
    const other = [plain, plain.replace(/\.([mc]?)js(x?)$/, '.$1ts$2'), plain.replace(/\.js$/, '.tsx')];
    return [...new Set(other.flatMap((name) => ENDINGS.map((ending) => posix.normalize(name + ending))))].filter((path) => snapshot.files.has(path));
  };
  const targetOf = (path, name) => {
    if (/^\.\.?(\/|$)/.test(name)) return posix.join(posix.dirname(path), name);
    const alias = aliases.find((prefix) => name.startsWith(prefix));
    return alias === undefined ? null : plan.aliases[alias] + name.slice(alias.length);
  };
  const isInstalled = (name) => {
    const owner = name.split('/').slice(0, name.startsWith('@') ? 2 : 1).join('/');
    return isBuiltin(name) || packages().installed.has(owner) || packages().installed.has(`@types/${owner.replace('@', '').replace('/', '__')}`);
  };
  const ownerOf = (name) => [...packages().own.keys()].find((item) => name === item || name.startsWith(`${item}/`));
  const linksOf = (path, text) => {
    const entry = { files: new Set(), folders: new Set(), unclear: null };
    if (snapshot.files.get(path).startsWith('120000')) {
      const target = posix.join(posix.dirname(path), text);
      if (snapshot.files.has(target)) entry.files.add(target);
      else if (paths.some((item) => item.startsWith(`${target}/`))) entry.folders.add(target);
      else entry.unclear = `${path} is a link to ${text}, which is not tracked`;
      return entry;
    }
    const { needed, possible, unclear } = matches(path, [CODE]) ? loadsOf(text, [...aliases, ...packages().own.keys()]) : { needed: [], possible: pathsIn(text), unclear: null };
    if (unclear) entry.unclear = `${path}, ${unclear}`;
    for (const name of possible) {
      const target = targetOf(path, name);
      if (target !== null) for (const found of find(target)) entry.files.add(found);
      else if (ownerOf(name)) entry.folders.add(packages().own.get(ownerOf(name)));
    }
    for (const name of needed) {
      const target = targetOf(path, name);
      if (target !== null) {
        const found = find(target);
        if (!found.length) entry.unclear ??= `${path} loads ${name}, which is not a tracked file`;
        for (const file of found) entry.files.add(file);
        continue;
      }
      const owner = ownerOf(name);
      if (owner) entry.folders.add(packages().own.get(owner));
      else if (!isInstalled(name)) entry.unclear ??= `${path} loads ${name}, which is no tracked file and no declared dependency. If it is an alias, add it to the plan`;
    }
    return entry;
  };
  const load = (wanted) => {
    const readable = [];
    for (const path of wanted.filter((item) => !links.has(item))) {
      if (/\.(vue|svelte|astro|mdx)$/.test(path)) links.set(path, { files: [], folders: [], unclear: `the helper cannot read the imports of ${path}` });
      else if (matches(path, [CODE, '**/tsconfig*.json']) || snapshot.files.get(path).startsWith('120000')) readable.push(path);
      else links.set(path, { files: [], folders: [], unclear: null });
    }
    for (const [index, text] of read(readable).entries()) links.set(readable[index], linksOf(readable[index], text));
  };
  return (check) => {
    const whole = (why) => ({ files: new Set(paths), whole: true, why });
    if (!check.inputs) return whole('the check does not declare inputs');
    if (!check.environment) return whole('the check does not declare its environment');
    if (!paths.some((path) => matches(path, check.inputs))) return whole('its inputs match no file');
    const files = new Set();
    let queue = paths.filter((path) => matches(path, [...check.inputs, ...SHARED]));
    while (queue.length) {
      const next = [...new Set(queue)].filter((path) => !files.has(path));
      for (const path of next) files.add(path);
      load(next);
      queue = [];
      for (const entry of next.map((path) => links.get(path))) {
        if (entry.unclear) return whole(entry.unclear);
        queue.push(...entry.files);
        for (const folder of entry.folders) queue.push(...paths.filter((item) => item.startsWith(`${folder}/`)));
      }
    }
    return { files, whole: false, why: null };
  };
}

/**
 * The identity of one run: the same command on the same content. A new commit with the same content keeps it.
 * `outside` has the hashes of files that the command reads from elsewhere, such as a list of gaps.
 */
export function keyOf(check, inputs, snapshot, { base, head, outside = {} }) {
  const { id, stage, argv, cwd, environment, report, suite, targeted } = check;
  const content = inputs.whole ? snapshot.tree : sha256([...inputs.files].sort().map((path) => `${path}\0${snapshot.files.get(path)}\n`).join(''));
  const uses = (name) => argv.some((part) => part.includes(`{${name}}`));
  // A final check without declared inputs can also depend on the base. The commit itself never matters.
  return digest({
    id, stage, argv, cwd, environment, report, suite, targeted, content, outside,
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
