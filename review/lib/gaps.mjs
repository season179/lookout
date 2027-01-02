import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { realPath, refuse, sha256 } from './util.mjs';

// The options of @tanstack/oracles 0.0.11. Its report shows some of them, but not --source,
// so only a command that this file can read in full proves what a run tried.
const VALUED = ['package', 'source', 'env-prefix', 'seed', 'mutants', 'out', 'only', 'gaps-of', 'diff-base', 'pool', 'config', 'tsconfig', 'audit-reuse',
  'contexts', 'sample', 'test-timeout', 'hang-limit', 'first-limit', 'mutant-limit'];
const FLAGS = ['ordinary', 'no-store'];
const TARGETING = ['only', 'gaps-of', 'diff-base', 'source', 'sample'];
const DIRECT = /^(?:(?:.*\/)?node_modules\/\.bin\/)?oracle-gaps$/;
const ENTRY = '@tanstack/oracles/oracle-gaps/index.mjs';

/** True if some part of a command names the tool, also inside a shell text. */
export const namesGaps = (argv) => argv.some((part) => /(^|[\s/"'])oracle-gaps(\/index\.mjs)?($|[\s"';])/.test(part));
/** An id such as `price.ts:M3` is a position. An edit can give it to another fault. */
export const isPosition = (name) => !name.includes('#') && /:M\d+$/.test(name);

/** Reads a direct oracle-gaps command the way the tool does, or refuses it. */
export function readGapsCommand(argv, where) {
  const pnpm = argv[0] === 'pnpm' && argv[1] === 'exec';
  const [program, ...rest] = pnpm ? argv.slice(2) : argv;
  if (!DIRECT.test(program ?? '') || (pnpm && program !== 'oracle-gaps'))
    refuse(`${where}: call oracle-gaps directly, as "pnpm exec oracle-gaps", "node_modules/.bin/oracle-gaps" or "oracle-gaps". A script can hide options such as --source, and the report does not show them. Use "cwd" for another folder.`);
  const options = {};
  const names = [];
  for (let index = 0; index < rest.length; index += 1) {
    const given = rest[index];
    const [name, inline, more] = given.replace(/^--/, '').split('=');
    if (!given.startsWith('--') || ![...VALUED, ...FLAGS].includes(name)) refuse(`${where}: oracle-gaps with ${given} is not a check that can count as evidence.`);
    if (more !== undefined) refuse(`${where}: oracle-gaps cuts ${given} at its second "=". Give the value as its own item: "--${name}", "VALUE".`);
    if (FLAGS.includes(name) && inline !== undefined) refuse(`${where}: oracle-gaps ignores the value in ${given}. Write only "--${name}", or leave it out.`);
    const value = FLAGS.includes(name) ? true : (inline ?? rest[(index += 1)]);
    if (!value) refuse(`${where}: --${name} has no value.`);
    if (name === 'only') names.push(...(value.includes('#') ? [value] : value.split(',')));
    else if (options[name] !== undefined) refuse(`${where}: --${name} is given twice.`);
    options[name] = value;
  }
  if (options.out !== '{report}') refuse(`${where}: argv must write its report to {report}. Use "--out", "{report}".`);
  if (options['diff-base'] && !/^(\{base\}|\{head\}|[0-9a-f]{40,64})$/.test(options['diff-base'])) refuse(`${where}: --diff-base needs {base} or a full commit SHA. Another name can move.`);
  return { options, names, targeting: TARGETING.filter((name) => options[name] !== undefined) };
}

/** Hashes what the command reads outside the repository content: a gap list, authored faults and settings. */
export function gapsInputs({ options }, cwd, where) {
  const found = {};
  const read = (name, path) => {
    try {
      found[name] = sha256(readFileSync(path));
    } catch {
      refuse(`${where}: cannot read ${path}, which ${name.split(' ')[0]} needs.`);
    }
  };
  if (options['gaps-of']) read('--gaps-of', join(resolve(cwd, options['gaps-of']), 'results.json'));
  for (const name of ['config', 'tsconfig']) if (options[name]) read(`--${name}`, resolve(cwd, options.package ?? '.', options[name]));
  if (options.mutants) {
    const folder = resolve(cwd, options.mutants);
    let files = [];
    try {
      files = readdirSync(folder).filter((name) => name.endsWith('.json')).sort();
    } catch {}
    if (!files.length) refuse(`${where}: ${folder} has no fault files, which --mutants needs.`);
    for (const name of files) read(`--mutants ${name}`, join(folder, name));
  }
  return found;
}

/** Finds the real tool behind the command and its version. Another program with the same name is refused. */
export function gapsTool(argv, cwd, top, programOf) {
  let program;
  if (argv[0] === 'pnpm') {
    for (let folder = cwd; !program; folder = dirname(folder)) {
      const place = join(folder, 'node_modules/.bin/oracle-gaps');
      if (existsSync(place)) program = place;
      else if (folder === top || folder === dirname(folder)) refuse('Cannot find the program oracle-gaps in node_modules. Install the dependencies first.');
    }
  } else program = programOf(argv[0], cwd);
  let entry = realPath(program);
  let shim = '';
  if (!entry.endsWith(`/${ENTRY}`) && dirname(entry).endsWith('/node_modules/.bin')) {
    // pnpm writes a small shell file that names its target.
    const text = readFileSync(entry, 'utf8');
    const target = /^# cmd-shim-target=(.+)$/m.exec(text)?.[1];
    if (target) [entry, shim] = [realPath(resolve(dirname(entry), target)), ` by way of a shell file ${sha256(text).slice(0, 16)}`];
  }
  if (!entry.endsWith(`/${ENTRY}`) || !existsSync(entry)) refuse(`${program} is not the oracle-gaps of @tanstack/oracles.`);
  const manifest = resolve(dirname(entry), '../package.json');
  return `${entry} ${existsSync(manifest) ? sha256(readFileSync(manifest)).slice(0, 16) : 'without package.json'}${shim}`;
}
