import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join, resolve } from 'node:path';
import { realPath, refuse, sha256 } from './util.mjs';

// Settings of the user or the repository must not change the diff or run a program.
const ENV = { LC_ALL: 'C', GIT_OPTIONAL_LOCKS: '0', GIT_NO_REPLACE_OBJECTS: '1' };
const commandIn = (folder, args) => ['--no-pager', '-c', 'core.quotepath=off', '-c', 'core.fsmonitor=false', '-c', 'color.ui=false', '-C', folder, ...args];
// Git reads .gitattributes from its work tree. A diff runs inside the Git folder, where there is none, so a local diff
// driver cannot change it. This works in every Git version. Since Git 2.43, attr.tree can name a commit to read them from,
// and an empty value turns that off. Only .git/info/attributes still counts.
const DIFF_ENV = { GIT_ATTR_NOSYSTEM: '1' };
const DIFF = [
  '--git-dir=.', '--work-tree=.', '-c', 'core.attributesFile=/dev/null', '-c', 'attr.tree=', '-c', 'diff.noprefix=false', '-c', 'diff.mnemonicPrefix=false', '-c', 'diff.algorithm=myers',
  '-c', 'diff.indentHeuristic=true', '-c', 'diff.context=3', '-c', 'diff.interHunkContext=0',
  '-c', 'diff.suppressBlankEmpty=false', '-c', 'diff.submodule=short',
  'diff', '-O/dev/null', '--binary', '--full-index', '--no-renames', '--no-ext-diff', '--no-textconv', '--no-color',
  '--src-prefix=a/', '--dst-prefix=b/', '--ignore-submodules=none',
];
/** The command that a reviewer runs, in any folder of the repository. It has every setting that `diffOf` uses. */
export const diffCommand = (base, head) => {
  const folder = '"$(git rev-parse --git-dir)"';
  const args = commandIn(folder, [...DIFF, base, head, '--']).map((part) => (part === folder || /^[\w./=:-]+$/.test(part) ? part : `'${part}'`));
  return [...Object.entries({ ...ENV, ...DIFF_ENV }).map((pair) => pair.join('=')), 'git', ...args].join(' ');
};

const cleanEnv = () =>
  Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_')));

export function git(repo, args, { input, env, codes = [0], raw = false } = {}) {
  const run = spawnSync('git', commandIn(repo, args), {
    input,
    maxBuffer: 2 ** 30,
    env: { ...cleanEnv(), ...ENV, ...env },
  });
  if (run.error) throw run.error;
  if (!codes.includes(run.status))
    refuse(`git ${args.find((arg) => !arg.startsWith('-') && !arg.includes('=')) ?? ''} failed: ${run.stderr.toString().trim()}`);
  return raw ? run.stdout : run.stdout.toString('utf8').replace(/\n$/, '');
}
const split = (text) => text.split('\0').filter(Boolean);

/** The worktree, and an ID that all worktrees of one repository share. */
export function openRepo(path) {
  const [top, own, shared] = git(path, ['rev-parse', '--path-format=absolute', '--show-toplevel', '--git-dir', '--git-common-dir']).split('\n');
  const common = realPath(shared);
  const name = basename(common) === '.git' ? basename(resolve(common, '..')) : basename(common);
  return { top: realPath(top), own, common, id: `${name.replace(/[^\w.-]/g, '_')}-${sha256(common).slice(0, 12)}` };
}

/** The full SHA of a commit. Branch names move, so only a SHA or HEAD is accepted. */
export function commitOf(repo, name) {
  if (name !== 'HEAD' && !/^[0-9a-f]{7,64}$/.test(name ?? ''))
    refuse(`Give a commit SHA, not ${JSON.stringify(name ?? '')}. A branch name can move.`);
  const sha = git(repo.top, ['rev-parse', '--verify', '--quiet', `${name}^{commit}`], { codes: [0, 1, 128] });
  if (!sha) refuse(`Commit ${name} is not in this repository.`);
  if (name !== 'HEAD' && !sha.startsWith(name)) refuse(`${name} names a branch or tag here, not a commit.`);
  return sha;
}
/** False also when the older commit is not in this repository. */
export const isAncestor = (repo, older, newer) => {
  try {
    git(repo.top, ['merge-base', '--is-ancestor', older, newer]);
    return true;
  } catch {
    return false;
  }
};
export const distance = (repo, older, newer) =>
  Number(git(repo.top, ['rev-list', '--count', `${older}..${newer}`]));

/** With `path`, only that file. */
export const diffOf = (repo, from, to, path) =>
  git(repo.own, [...DIFF, from, to, '--', ...(path ? [`:(literal)${path}`] : [])], { raw: true, env: DIFF_ENV });
/** Changed paths with their status and modes. A rename is a deletion and an addition. */
export function changesOf(repo, from, to) {
  const parts = split(git(repo.top, ['diff-tree', '-r', '-z', '--no-renames', '--ignore-submodules=none', from, to]));
  const changes = [];
  for (let index = 0; index < parts.length; index += 2) {
    const [before, after, , , status] = parts[index].slice(1).split(' ');
    changes.push({ path: parts[index + 1], status, before, after });
  }
  return changes;
}

/** The exact diff between two commits, with proof that it rebuilds the head. */
export function candidateOf(repo, baseName, headName = 'HEAD') {
  const base = commitOf(repo, baseName);
  const head = commitOf(repo, headName);
  if (!isAncestor(repo, base, head)) refuse(`Base ${base} is not an ancestor of ${head}. Use the merge base.`);
  const changes = changesOf(repo, base, head);
  if (changes.length === 0) refuse('The candidate has no changes against its base.');
  const patch = diffOf(repo, base, head);
  const tree = git(repo.top, ['rev-parse', `${head}^{tree}`]);
  withIndex(repo, (run) => {
    run(['read-tree', base]);
    run(['apply', '--cached', '--binary', '--whitespace=nowarn', '-'], { input: patch });
    if (run(['write-tree']) !== tree) refuse('The diff does not rebuild the candidate tree.');
  });
  return { base, head, tree, changes, patch, patchSha256: sha256(patch) };
}

// Works on a private index and object folder, so the repository stays as it is.
function withIndex(repo, use) {
  const folder = mkdtempSync(join(tmpdir(), 'lookout-review-'));
  try {
    mkdirSync(join(folder, 'objects'));
    const env = {
      GIT_INDEX_FILE: join(folder, 'index'),
      GIT_OBJECT_DIRECTORY: join(folder, 'objects'),
      GIT_ALTERNATE_OBJECT_DIRECTORIES: JSON.stringify(join(repo.common, 'objects')),
    };
    return use((args, options = {}) => git(repo.top, args, { ...options, env }));
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

/**
 * The exact content of the worktree, committed or not, without ignored files.
 * `use` gets the files and a Git runner whose index holds that content.
 */
export function withSnapshot(repo, use) {
  return withIndex(repo, (run) => {
    run(['read-tree', 'HEAD']);
    run(['add', '-A', '--', '.']);
    const files = new Map(
      split(run(['ls-files', '-s', '-z'])).map((line) => {
        const [meta, path] = [line.slice(0, line.indexOf('\t')), line.slice(line.indexOf('\t') + 1)];
        return [path, meta.split(' ').slice(0, 2).join(' ')];
      }),
    );
    return use({ files, tree: run(['write-tree']), run });
  });
}

/** Refuses unless the worktree holds exactly the candidate. `tree` is its content, if the caller has read it. */
export function requireClean(repo, head, tree) {
  const at = git(repo.top, ['rev-parse', 'HEAD']);
  if (at !== head) refuse(`The worktree is at ${at}, not at the candidate ${head}.`);
  const dirty = split(git(repo.top, ['status', '--porcelain=v1', '-z', '--untracked-files=all', '--ignore-submodules=none']));
  if (dirty.length) refuse(`The worktree has uncommitted work (${dirty.slice(0, 5).map((line) => line.slice(3)).join(', ')}). Commit it first.`);
  // Flags such as skip-worktree can hide an edit from git status.
  tree ??= withSnapshot(repo, (snapshot) => snapshot.tree);
  if (tree !== git(repo.top, ['rev-parse', `${head}^{tree}`])) refuse('The worktree has an edit that git status does not show.');
}

/** The content of several blobs, in the same order. */
export function blobsOf(run, ids) {
  if (!ids.length) return [];
  const out = run(['cat-file', '--batch'], { input: `${ids.join('\n')}\n`, raw: true });
  let at = 0;
  return ids.map((id) => {
    const end = out.indexOf(10, at);
    const [, type, size] = out.subarray(at, end).toString().split(' ');
    if (type !== 'blob') refuse(`Git cannot read ${id}.`);
    at = end + 2 + Number(size);
    return out.subarray(end + 1, end + 1 + Number(size));
  });
}

/**
 * Lines of a commit that contain `word`. Every file counts as text, because an attribute such as `-diff` would hide it.
 * Colors and columns from the settings would change each row. A row in another form stops the search, so no caller gets lost.
 */
export function search(repo, word, at) {
  const out = git(repo.top, ['grep', '--text', '--no-color', '--no-column', '-n', '-z', '-i', '--full-name', '-F', '-e', word, at, '--', '.'], { codes: [0, 1] });
  // The name comes first and can hold a line break. The text ends only at a line feed, and can hold any other character.
  const row = /([^\0]+)\0([^\0]*)\0([^\n]*)(?:\n|$)/gy;
  const rows = [];
  for (let end = 0; end < out.length; end = row.lastIndex) {
    const [, name, line, text] = row.exec(out) ?? [];
    if (!name?.startsWith(`${at}:`) || !/^\d+$/.test(line)) refuse(`Git gives the search for ${JSON.stringify(word)} in an unknown form, so its callers are unclear.`);
    rows.push({ path: name.slice(at.length + 1), line: Number(line), text });
  }
  return rows;
}
