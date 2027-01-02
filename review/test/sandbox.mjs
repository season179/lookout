import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CLI = fileURLToPath(new URL('../lookout-review.mjs', import.meta.url));
export const AUTHOR = 'anthropic:claude-opus';
export const REVIEWER = 'google:gemini-neon';

// A stand-in with the report format and exit code of @tanstack/oracles 0.0.11. It exits 0 even with gaps.
const GAPS = `#!/usr/bin/env node
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
const value = (name) => args[args.indexOf(name) + 1];
appendFileSync(process.env.RUNS, 'gaps\\n');
const faults = JSON.parse(readFileSync('oracles/faults.json', 'utf8'));
const only = args.includes('--only') ? value('--only').split(',') : undefined;
const results = Object.entries(faults).filter(([key]) => !only || only.includes(key)).map(([key, outcome]) => ({ key, outcome }));
writeFileSync(value('--out') + '/results.json', JSON.stringify({ options: { only }, provisional: false, baseline: [{ failed: 0 }], nondeterministic: [], results }));
`;
// Records each real run. The names tell a test how the command must behave.
const CHECK = `#!/usr/bin/env node
import { appendFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
const [name, file] = process.argv.slice(2);
appendFileSync(process.env.RUNS, name + '\\n');
if (process.env.HOLD && existsSync(process.env.HOLD)) while (existsSync(process.env.HOLD)) await new Promise((done) => setTimeout(done, 20));
if (process.env.TOUCH) writeFileSync(process.env.TOUCH, 'changed by the check');
if (file && readFileSync(file, 'utf8').includes('BROKEN')) { console.log(name + ' failed'); process.exit(1); }
console.log(name + ' passed');
`;

export function sandbox(t, { files, plan }) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'lookout-review-test-')));
  t.after(() => rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }));
  const at = (name) => join(root, name);
  const repo = at('repo');
  for (const folder of ['repo', 'bin', 'home']) mkdirSync(at(folder));
  for (const [name, text] of [['oracle-gaps', GAPS], ['check', CHECK]]) {
    writeFileSync(at(`bin/${name}`), text);
    chmodSync(at(`bin/${name}`), 0o755);
  }
  writeFileSync(at('bin/package.json'), '{"type":"module"}');
  writeFileSync(at('runs'), '');
  const env = { PATH: `${at('bin')}:${process.env.PATH}`, HOME: at('home'), TMPDIR: tmpdir(), RUNS: at('runs'), GIT_CONFIG_GLOBAL: '/dev/null' };
  const git = (...args) => execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@example.invalid', '-c', 'commit.gpgsign=false', '-C', repo, ...args], { encoding: 'utf8', env, stdio: ['pipe', 'pipe', 'pipe'] }).trim();
  const write = (path, text, folder = repo) => {
    mkdirSync(dirname(join(folder, path)), { recursive: true });
    writeFileSync(join(folder, path), text);
  };
  const commit = (changes, message = 'change') => {
    for (const [path, text] of Object.entries(changes)) if (text === null) rmSync(join(repo, path)); else write(path, text);
    git('add', '-A');
    git('commit', '-qm', message);
    return git('rev-parse', 'HEAD');
  };
  git('init', '-q', '-b', 'main');
  const base = commit(files, 'base');
  const savePlan = (value) => writeFileSync(at('plan.json'), JSON.stringify(value));
  savePlan(plan);
  const args = (command, rest) => [CLI, command, '--repo', repo, '--state', at('state'), '--task', 'work', '--json',
    ...(['record', 'release', 'verify'].includes(command) ? [] : ['--plan', at('plan.json')]),
    ...(['select', 'run', 'handoff', 'status', 'claim'].includes(command) && !rest.includes('--base') ? ['--base', base] : []), ...rest];
  const parse = (code, out, err) => ({ code, err, data: out.trim().startsWith('{') ? JSON.parse(out) : null });
  const cli = (command, ...rest) => {
    const done = spawnSync(process.execPath, args(command, rest), { encoding: 'utf8', env, timeout: 60_000 });
    return parse(done.status, done.stdout, done.stderr);
  };
  const start = (command, ...rest) => {
    const child = spawn(process.execPath, args(command, rest), { env });
    let [out, err] = ['', ''];
    child.stdout.on('data', (data) => (out += data));
    child.stderr.on('data', (data) => (err += data));
    return new Promise((done) => child.on('close', (code) => done(parse(code, out, err))));
  };
  const runs = (name) => readFileSync(at('runs'), 'utf8').split('\n').filter((line) => line && (!name || line === name)).length;
  const reply = (handoff, changes = {}) => {
    const value = {
      handoff: handoff.id, base: handoff.base, head: handoff.head, patchSha256: handoff.patchSha256, deltaSha256: handoff.deltaSha256, scope: handoff.scope, callers: handoff.callers, complete: true, verdict: 'approve',
      findings: [], resolved: handoff.asked.map((id) => ({ id, status: 'fixed', evidence: 'ran the reproduction again' })), evidence: ['read the full diff'], pending: [], ...changes,
    };
    writeFileSync(at('reply.md'), `Report.\n\n\`\`\`lookout-verdict\n${JSON.stringify(value)}\n\`\`\`\n`);
    return at('reply.md');
  };
  const handoff = (...rest) => cli('handoff', '--contributor', AUTHOR, '--reviewer', REVIEWER, ...rest);
  const record = (item, changes, executed = REVIEWER) => cli('record', '--handoff', item.id, '--executed', executed, '--result', reply(item, changes));
  return { at, repo, base, env, git, write, commit, savePlan, cli, start, runs, reply, handoff, record, exists: (name) => existsSync(at(name)) };
}

export const finding = (id, changes = {}) => ({ id, severity: 'blocking', topic: 'declared states', title: 'A state is wrong', where: 'src/a.js:1', evidence: 'ran a probe', ...changes });
/** Waits for a condition with a clear limit. */
export async function until(test, what, limit = 10_000) {
  const end = Date.now() + limit;
  while (!test()) {
    if (Date.now() > end) throw new Error(`Timed out after ${limit} ms waiting for ${what}.`);
    await new Promise((done) => setTimeout(done, 20));
  }
}
/** Small repeatable random numbers. The seed is in each failure message. */
export const random = (seed) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let value = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  value = (value + Math.imul(value ^ (value >>> 7), 61 | value)) ^ value;
  return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
};
