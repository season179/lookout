import { createHash, randomBytes } from 'node:crypto';
import { linkSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, resolve, sep } from 'node:path';

/** A problem that the caller can fix. The CLI prints it and exits 2. */
export class Refusal extends Error {}
export const refuse = (message) => {
  throw new Refusal(message);
};

export const sha256 = (data) => createHash('sha256').update(data).digest('hex');

const ordered = (value) =>
  Array.isArray(value)
    ? value.map(ordered)
    : value && typeof value === 'object'
      ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, ordered(value[key])]))
      : value;
export const digest = (value) => sha256(JSON.stringify(ordered(value)));

export function readJson(file) {
  let text;
  try {
    text = readFileSync(file, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
  try {
    return JSON.parse(text);
  } catch {
    return refuse(`${file} is damaged: it does not hold valid JSON.`);
  }
}

/**
 * Creates `file` with its whole content, or returns false if it exists.
 * The link gives one winner, and no reader sees half of a file.
 */
export function createExclusive(file, value) {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const draft = `${file}.${process.pid}.${randomBytes(4).toString('hex')}.tmp`;
  writeFileSync(draft, `${JSON.stringify(value, null, 1)}\n`, { mode: 0o600 });
  try {
    linkSync(draft, file);
    return true;
  } catch (error) {
    if (error.code === 'EEXIST') return false;
    throw error;
  } finally {
    rmSync(draft, { force: true });
  }
}

/** The real path of `path`, even if its last parts do not exist yet. */
export function realPath(path) {
  const full = resolve(path);
  try {
    return realpathSync(full);
  } catch {
    const parent = dirname(full);
    return parent === full ? full : join(realPath(parent), relative(parent, full));
  }
}
export const isInside = (path, folder) => {
  const [child, root] = [realPath(path), realPath(folder)];
  return child === root || child.startsWith(root.endsWith(sep) ? root : root + sep);
};

const patterns = new Map();
/** Matches `*`, `**`, `?` and `{a,b}`. Every other character is literal, so `[id].tsx` works. */
export function matches(path, globs) {
  return globs.some((glob) => {
    if (!patterns.has(glob)) {
      let depth = 0;
      const source = glob.replace(/\*\*\/|\*\*|\*|\?|[{},]|[.+^$()|[\]\\]/g, (part) => {
        if (part === '**/') return '(?:[^/]+/)*';
        if (part === '**') return '.*';
        if (part === '*') return '[^/]*';
        if (part === '?') return '[^/]';
        if (part === '{') return (depth += 1) && '(?:';
        if (part === '}') return depth > 0 ? ((depth -= 1), ')') : '\\}';
        if (part === ',') return depth > 0 ? '|' : ',';
        return `\\${part}`;
      });
      if (depth !== 0) refuse(`The pattern ${glob} has an open brace.`);
      patterns.set(glob, new RegExp(`^${source}$`));
    }
    return patterns.get(glob).test(path);
  });
}

export const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`;
export const short = (sha) => (sha ? sha.slice(0, 12) : 'none');
