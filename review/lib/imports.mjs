/**
 * Finds what a JavaScript or TypeScript file loads. It looks at every place that could be an import, also in
 * comments and text, so it does not depend on reading the whole language correctly. A wrong hit only adds
 * an input. A place without one clear, fixed name makes the file unclear.
 */
const WORD = /(?<![\w$])(import|require|from)(?![\w$])/g;
const SPACE = /\s+|\/\*[\s\S]*?\*\/|\/\/[^\n]*/y;
const LITERAL = /(['"])((?:(?!\1)[^\\\n])*)\1|`((?:[^`\\$]|\$(?!\{))*)`/y;
const MEMBER = /\.\s*(?:meta\s*\.\s*)?(\w+)/y;
// What stands before the `from` of an import or export. Other uses, such as "switch from 'a' to 'b'", load nothing.
const CLAUSE = /(?:[}*]|\*\/|\bas\s+[\w$]+|(?<![\w$])import(?![\w$])(?:(?!from\s*['"])[^;=(){}])*)\s*$/;
const match = (pattern, text, at) => {
  pattern.lastIndex = at;
  return pattern.exec(text);
};
const skip = (text, at) => {
  for (let part; (part = match(SPACE, text, at)); ) at += part[0].length;
  return at;
};
const escape = (word) => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** `needed` must be found. `possible` are other texts that look like a path, such as the argument of a mock. */
export function loadsOf(text, aliases = []) {
  const needed = new Set();
  let unclear = null;
  const doubt = (index) => (unclear ??= `line ${text.slice(0, index).split('\n').length} loads a name that is only known when it runs`);
  for (const { index, 0: word } of text.matchAll(WORD)) {
    const before = text.slice(Math.max(0, index - 40), index);
    if (word === 'import' && /(^|[^.])\.\s*$/.test(before)) continue;
    if (word === 'from' && !CLAUSE.test(text.slice(Math.max(0, index - 1000), index))) continue;
    let at = skip(text, index + word.length);
    const direct = word === 'require' ? null : match(LITERAL, text, at);
    if (direct) {
      needed.add(direct[2] ?? direct[3]);
      continue;
    }
    if (word === 'from') {
      if (/['"]/.test(text[at] ?? '')) doubt(index);
      continue;
    }
    const member = match(MEMBER, text, at);
    if (member) {
      if (/^(glob|globEager|context)$/.test(member[1])) doubt(index);
      if (!/^(resolve|resolveWeak|defer|source)$/.test(member[1])) continue;
      at = skip(text, at + member[0].length);
    }
    if (text[at] !== '(') {
      if (word === 'require' && /[=(,:?]\s*$/.test(before) && !/^\s*[:=]/.test(text.slice(at, at + 9))) doubt(index);
      continue;
    }
    at = skip(text, at + 1);
    if (text[at] === ')') continue;
    const name = match(LITERAL, text, at);
    if (name && /[,)]/.test(text[skip(text, at + name[0].length)] ?? '')) needed.add(name[2] ?? name[3]);
    else doubt(index);
  }
  for (const { index } of text.matchAll(/\bcreateRequire\s*\(/g)) if (!/\brequire\s*=\s*([\w$]+\s*\.\s*)?$/.test(text.slice(Math.max(0, index - 60), index))) doubt(index);
  for (const [, , path] of text.matchAll(/<reference\s+path\s*=\s*(['"])(.+?)\1/g)) needed.add(/^\.\.?\//.test(path) ? path : `./${path}`);
  return { needed, possible: pathsIn(text, aliases), unclear };
}

/** Every fixed text that starts like a relative path or an alias. */
export function pathsIn(text, aliases = []) {
  const starts = ['\\.\\.?(?=[/\'"`])', ...aliases.map(escape)].join('|');
  return new Set([...text.matchAll(new RegExp(`(['"\`])((?:${starts})(?:(?!\\1)[^\\\\\\n])*)\\1`, 'g'))].map((hit) => hit[2]));
}
