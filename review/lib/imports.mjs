/**
 * Finds what a JavaScript or TypeScript file loads. It starts at every `import`, `export` and `require`, also in
 * comments and text, and reads forward from there, so it does not depend on what stands before. A wrong hit only
 * adds an input. A place without one clear, fixed name makes the file unclear.
 */
const WORD = /(?<![\w$])(import|export|require)(?![\w$])/g;
const SPACE = /\s+|\/\*[\s\S]*?\*\/|\/\/[^\n\r\u2028\u2029]*/y;
const NAME = /[\p{ID_Continue}$\\\u200c\u200d]+/uy;
// A fixed text, and any text. The second one can have escapes, so its real value is not read here.
const LITERAL = /(['"])((?:(?!\1)[^\\\n])*)\1|`((?:[^`\\$]|\$(?!\{))*)`/y;
const TEXT = /(['"])(?:\\(?:\r\n|[\s\S])|(?!\1)[^\\\n])*\1|`(?:\\[\s\S]|[^`\\])*`/y;
const match = (pattern, text, at) => {
  pattern.lastIndex = at;
  return pattern.exec(text);
};
const skip = (text, at) => {
  for (let part; (part = match(SPACE, text, at)); ) at += part[0].length;
  return at;
};
const isQuote = (char) => char === "'" || char === '"' || char === '`';
const escape = (word) => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Reads `{ a, b as c } from` and its other forms, and gives the place of the text behind `from`, or -1. */
function afterFrom(text, at) {
  for (;;) {
    at = skip(text, at);
    const name = match(NAME, text, at)?.[0];
    const part = name ?? (/[{}*,]/.test(text[at] ?? '') ? text[at] : match(TEXT, text, at)?.[0]);
    if (!part) return -1;
    at += part.length;
    const next = name === 'from' ? skip(text, at) : at;
    if (name === 'from' && isQuote(text[next])) return next;
  }
}

/** `needed` must be found. `possible` are other texts that look like a path, such as the argument of a mock. */
export function loadsOf(text, aliases = []) {
  const needed = new Set();
  let unclear = null;
  const doubt = (index) => (unclear ??= `line ${text.slice(0, index).split('\n').length} loads a name that is only known when it runs`);
  for (const { index, 0: word } of text.matchAll(WORD)) {
    const before = text.slice(Math.max(0, index - 40), index);
    if (word === 'import' && /(^|[^.])\.$/.test(before)) continue;
    let at = skip(text, index + word.length);
    const from = word === 'require' ? -1 : word === 'import' && isQuote(text[at]) ? at : afterFrom(text, at);
    if (from >= 0) {
      const name = match(LITERAL, text, from);
      if (name) needed.add(name[2] ?? name[3]);
      else if (match(TEXT, text, from)) doubt(index);
      continue;
    }
    if (word === 'export') continue;
    let member = null;
    while (text[at] === '.' && (member === null || member === 'meta')) {
      at = skip(text, at + 1);
      member = match(NAME, text, at)?.[0] ?? '';
      at = skip(text, at + member.length);
    }
    if (/^(glob|globEager|context)$/.test(member)) doubt(index);
    if (member !== null && !/^(resolve|resolveWeak|defer|source)$/.test(member)) continue;
    if (text[at] !== '(') {
      if (word === 'require' && !/[:=]/.test(text[at] ?? '') && (/[=(,:?>{[|&]\s*$/.test(before) || /^[;,)}\]|&?[]?$/.test(text[at] ?? ''))) doubt(index);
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

/** Every fixed text that starts like a relative path or one of `aliases`. */
export function pathsIn(text, aliases = []) {
  const starts = ['\\.\\.?(?=[/\'"`])', ...aliases.map(escape)].join('|');
  return new Set([...text.matchAll(new RegExp(`(['"\`])((?:${starts})(?:(?!\\1)[^\\\\\\n])*)\\1`, 'g'))].map((hit) => hit[2]));
}
