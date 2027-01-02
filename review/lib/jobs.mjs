import { fork, spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { accessSync, constants, existsSync, mkdirSync, openSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { arch, homedir, hostname, platform } from 'node:os';
import { delimiter, join, resolve } from 'node:path';
import { createExclusive, readJson, realPath, refuse, sha256 } from './util.mjs';

// A check gets these variables and the ones its plan names. Others stay out, so they cannot change a result unseen.
const BASE_ENV = ['PATH', 'HOME', 'USER', 'LOGNAME', 'SHELL', 'TMPDIR', 'LANG', 'LC_ALL', 'LC_CTYPE', 'TZ', 'TERM', 'NVM_DIR', 'PNPM_HOME'];
const SHOWN_ENV = ['LANG', 'LC_ALL', 'TZ'];

const childEnv = (names = []) =>
  Object.fromEntries([...BASE_ENV, ...names].filter((name) => process.env[name] !== undefined).map((name) => [name, process.env[name]]));

function programOf(name, cwd) {
  const places = name.includes('/') ? [resolve(cwd, name)] : (process.env.PATH ?? '').split(delimiter).map((folder) => join(folder, name));
  for (const place of places) {
    try {
      accessSync(place, constants.X_OK);
      if (statSync(place).isFile()) return realPath(place);
    } catch {}
  }
  return refuse(`Cannot find the program ${name}.`);
}

/** What the check runs on besides the repository: host, tools, dependencies and settings. */
export function environmentOf(check, top) {
  const cwd = resolve(top, check.cwd ?? '.');
  const parts = { host: hostname(), system: `${platform()} ${arch()}`, program: programOf(check.argv[0], cwd) };
  for (const command of check.environment?.commands ?? []) {
    const run = spawnSync(command[0], command.slice(1), { cwd, env: childEnv(check.environment.env), encoding: 'utf8', timeout: 30_000 });
    if (run.error || run.status !== 0) refuse(`Check ${check.id}: cannot read its environment with ${command.join(' ')}.`);
    parts[command.join(' ')] = `${run.stdout}${run.stderr}`.trim().slice(0, 200);
  }
  for (const file of check.environment?.files ?? []) {
    const path = resolve(cwd, file.replace(/^~(?=\/)/, homedir()));
    if (!existsSync(path) || !statSync(path).isFile()) refuse(`Check ${check.id}: its environment file ${file} is missing. Install the dependencies first.`);
    parts[`file ${file}`] = sha256(readFileSync(path));
  }
  for (const name of [...SHOWN_ENV, ...(check.environment?.env ?? [])])
    parts[`env ${name}`] = process.env[name] === undefined ? 'unset' : sha256(process.env[name]).slice(0, 16);
  return parts;
}
export const environmentChange = (before, after) =>
  [...new Set([...Object.keys(before), ...Object.keys(after)])].find((name) => before[name] !== after[name]);

// Liveness. A worker leads its own process group, so a child that outlives it still counts.
const startOf = (pid) => spawnSync('ps', ['-o', 'lstart=', '-p', String(pid)], { encoding: 'utf8', env: { PATH: '/usr/bin:/bin', LC_ALL: 'C', TZ: 'UTC' } }).stdout?.trim() || null;
const signalable = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === 'EPERM';
  }
};
export function lifeOf(claim) {
  if (claim.worker) return 'reported elsewhere';
  if (claim.host !== hostname()) return `unknown: started on ${claim.host}`;
  const start = signalable(claim.pid) ? startOf(claim.pid) : null;
  if (start && start === claim.started) return 'alive';
  if (!start && signalable(-claim.pid)) return 'its process ended, but a child still runs';
  return 'dead';
}

/** One folder per run identity. Files are only added, so a number has one owner for ever. */
export function jobStore(folder) {
  return {
    list: () => (existsSync(folder) ? readdirSync(folder) : []),
    read: (name) => readJson(join(folder, `${name}.json`)) ?? null,
    create: (name, value) => createExclusive(join(folder, `${name}.json`), value),
    alive: lifeOf,
    path: (name) => join(folder, name),
  };
}
const latest = (names) => Math.max(0, ...names.map((name) => Number(/^(\d+)\.claim\.json$/.exec(name)?.[1] ?? 0)));

/**
 * Takes the right to run, or says why not. Each `yield` is one file operation,
 * so a test can try every order of several workers on this same code.
 */
export function* acquire(claim, reuse) {
  let seen;
  for (;;) {
    const turn = latest(yield ['list']);
    seen ??= turn;
    if (turn) {
      let result = yield ['read', `${turn}.result`];
      if (!result) {
        const owner = yield ['read', `${turn}.claim`];
        const released = yield ['read', `${turn}.released`];
        if (!released) {
          const life = yield ['alive', owner];
          if (life !== 'dead') return { state: 'running', turn, owner, life };
        }
        // The owner can finish between the two reads.
        result = yield ['read', `${turn}.result`];
      }
      if (result) {
        const use = reuse(result, turn === seen);
        if (use.state !== 'rerun') return { ...use, turn, result };
      }
    }
    if (yield ['create', `${turn + 1}.claim`, claim]) return { state: 'claimed', turn: turn + 1 };
  }
}
export function drive(steps, store) {
  let step = steps.next();
  while (!step.done) step = steps.next(store[step.value[0]](...step.value.slice(1)));
  return step.value;
}

/** Turns a tool report into one outcome per fault. An exit code alone never decides. */
export function readReport(kind, path) {
  const report = readJson(kind === 'oracle-gaps' ? join(path, 'results.json') : path);
  const incomplete = (why) => ({ complete: false, why, cases: {} });
  if (!report) return incomplete('the command wrote no report');
  if (kind === 'cases') {
    const cases = report.cases;
    if (!cases || typeof cases !== 'object' || Object.values(cases).some((item) => typeof item !== 'string')) return incomplete('the report has no cases');
    return { complete: report.complete === true, why: report.complete === true ? null : 'the report is not marked complete', partial: report.partial !== false, cases };
  }
  if (!Array.isArray(report.results)) return incomplete(`the gap check ended as ${report.status ?? 'unknown'}`);
  const { only, sample, diffBase, gapsOf, noMutants } = report.options ?? {};
  const cases = {};
  for (const item of report.results) {
    if (item.probeGuard) continue;
    if (!item.key || cases[item.key] !== undefined) return incomplete('the report names a fault twice or not at all');
    cases[item.key] = item.outcome;
  }
  const failing = (report.baseline ?? []).some((file) => file.failed > 0);
  const why = !report.options ? 'the report does not say what it selected'
    : noMutants ? 'no fault was tried'
      : report.provisional || failing ? 'its baseline failed'
        : report.nondeterministic?.length ? 'its baseline is not deterministic' : null;
  return { complete: !why, why, partial: Boolean(only || sample || diffBase || gapsOf), cases };
}

const GAP = (outcome) => outcome !== 'killed' && outcome !== 'uncovered';
/** Compares faults one by one. Better totals never hide a fault that was caught before. */
export function compareFaults(before, now, { full, retired = {} }) {
  const caught = Object.keys(before).filter((name) => before[name] === 'killed');
  const gone = caught.filter((name) => (now[name] === undefined ? full : now[name] !== 'killed'));
  return {
    lost: gone.filter((name) => !retired[name]).sort(),
    retired: gone.filter((name) => retired[name]).sort(),
    gaps: Object.keys(now).filter((name) => GAP(now[name])).sort(),
    repaired: Object.keys(now).filter((name) => now[name] === 'killed' && before[name] !== undefined && GAP(before[name])).sort(),
    notRun: caught.filter((name) => now[name] === undefined && !full).length,
  };
}
/** Every fault that some earlier complete run of the suite caught, and the latest outcome of the others. */
export function knownFaults(entries) {
  const known = {};
  for (const { cases } of entries) for (const [name, outcome] of Object.entries(cases)) if (known[name] !== 'killed') known[name] = outcome;
  return known;
}

/** What a saved result means now. `known` has every fault that this task saw, also after the result was saved. */
export function judge(check, result, { retired = {}, known = {} } = {}) {
  const lasted = result.state;
  if (lasted !== 'finished') return { ok: false, state: lasted, why: result.why ?? lasted };
  if (result.exitCode !== 0) return { ok: false, state: 'failed', why: `exit code ${result.exitCode}` };
  if (!check.report) return { ok: true, state: 'passed', why: null };
  const { report } = result;
  if (!report?.complete) return { ok: false, state: 'incomplete', why: report?.why ?? 'there is no report' };
  if (report.partial && !check.targeted) return { ok: false, state: 'incomplete', why: 'the report covers only some faults' };
  const { lost } = compareFaults(known, report.cases, { full: !check.targeted && !report.partial, retired });
  const list = (names) => names.slice(0, 3).join(', ') + (names.length > 3 ? ` and ${names.length - 3} more` : '');
  if (lost.length) return { ok: false, state: 'failed', why: `lost coverage of ${list(lost)}` };
  if (report.gaps.length) return { ok: false, state: 'failed', why: `not caught: ${list(report.gaps)}` };
  if (!Object.values(report.cases).includes('killed')) return { ok: false, state: 'incomplete', why: 'the report shows no caught fault' };
  return { ok: true, state: 'passed', why: null };
}

/** Whether a saved result still counts for the current environment and time. */
export function stillValid(check, result, { environment, now, maxAgeHours, retired, known }) {
  const verdict = judge(check, result, { retired, known });
  if (!verdict.ok) return verdict;
  const age = now - result.finishedAt;
  if (age < 0) return { ok: false, state: 'stale', why: 'its time is in the future. Check the clock' };
  if (age > maxAgeHours * 3_600_000) return { ok: false, state: 'stale', why: `it is older than ${maxAgeHours} hours` };
  if (!result.worker) {
    const change = environmentChange(result.environment, environment);
    if (change) return { ok: false, state: 'stale', why: `its environment changed: ${change}` };
  }
  return verdict;
}

/** Starts one worker per check. It answers once, and can go on after this program ends. */
export function startWorker(script, job) {
  const child = fork(script, ['_work'], { detached: true, stdio: ['ignore', 'ignore', 'pipe', 'ipc'], execArgv: [] });
  const messages = [];
  const waiting = [];
  const push = (message) => (waiting.length ? waiting.shift()(message) : messages.push(message));
  let errors = '';
  child.stderr.on('data', (data) => (errors += data));
  child.on('message', push);
  // The channel closes after its last message, so an answer cannot arrive behind this.
  child.on('disconnect', () => push({ state: 'crashed', why: errors.trim().slice(0, 500) || 'the worker ended without an answer' }));
  child.send(job);
  return {
    pid: child.pid,
    next: () => new Promise((done) => (messages.length ? done(messages.shift()) : waiting.push(done))),
    stop: () => child.kill('SIGTERM'),
    release: () => {
      if (child.connected) child.disconnect();
      child.stderr.destroy();
      child.unref();
    },
  };
}

/**
 * Runs inside the worker: claim, run, check that the content stayed the same, save.
 * `look` returns the identity of the check for the content that is there now.
 */
export async function work({ check, look, folder, reuse, base, head, task, retry, before, onSaved, tell }) {
  const first = look();
  const store = jobStore(folder(first.key));
  const claim = { check: check.id, task, host: hostname(), pid: process.pid, started: startOf(process.pid), at: Date.now(), token: randomBytes(8).toString('hex'), retry };
  const got = drive(acquire(claim, (result, same) => reuse(result, same, first.environment)), store);
  tell({ ...got, key: first.key });
  if (got.state !== 'claimed') return;
  const report = store.path(`${got.turn}.report`);
  const log = store.path(`${got.turn}.log`);
  const values = { base, head, report };
  const argv = check.argv.map((part) => part.replace(/\{(base|head|report)\}/g, (_, name) => values[name]));
  if (check.report === 'oracle-gaps') mkdirSync(report, { mode: 0o700 });
  const at = Date.now();
  const clock = process.hrtime.bigint();
  const output = openSync(log, 'a', 0o600);
  let ended;
  const child = spawn(argv[0], argv.slice(1), { cwd: resolve(first.top, check.cwd ?? '.'), env: childEnv(check.environment?.env), stdio: ['ignore', output, output] });
  const stop = (state, why) => {
    ended ??= { state, why };
    child.kill('SIGTERM');
    setTimeout(() => child.kill('SIGKILL'), 5_000).unref();
  };
  const timer = setTimeout(() => stop('timed out', `no result after ${check.timeoutMinutes} minutes`), check.timeoutMinutes * 60_000);
  for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, () => stop('cancelled', `stopped by ${signal}`));
  const exit = await new Promise((done) => {
    child.on('error', (error) => done({ error: error.message }));
    child.on('exit', (code, signal) => done({ code, signal }));
  });
  clearTimeout(timer);
  const seconds = Number(process.hrtime.bigint() - clock) / 1e9;
  if (exit.error) ended ??= { state: 'crashed', why: exit.error };
  if (exit.signal) ended ??= { state: 'crashed', why: `the command ended by ${exit.signal}` };
  let after;
  try {
    after = look();
  } catch (error) {
    ended ??= { state: 'void', why: error.message };
  }
  if (after && after.key !== first.key) ended ??= { state: 'void', why: 'its inputs changed during the run' };
  const change = after && environmentChange(first.environment, after.environment);
  if (change) ended ??= { state: 'void', why: `its environment changed during the run: ${change}` };
  const result = { state: 'finished', why: null, ...ended, check: check.id, task, turn: got.turn, exitCode: exit.code ?? null, startedAt: at, finishedAt: Date.now(), seconds, environment: first.environment, tree: first.tree, log, logSha256: sha256(readFileSync(log)) };
  if (check.report && result.state === 'finished') {
    const read = readReport(check.report, report);
    result.report = { ...read, ...compareFaults(before(), read.cases, { full: !check.targeted && !read.partial }) };
  }
  store.create(`${got.turn}.result`, result);
  onSaved(result, first.key);
  tell({ state: 'done', result });
}

/** Saves the structured answer of a job that an agent or another machine ran. */
export function resultFrom(check, answer, { claim, turn, tree, head, before }) {
  const expect = { token: claim.token, check: check.id, head, tree };
  for (const [name, value] of Object.entries(expect)) if (answer?.[name] !== value) refuse(`The answer has ${name} ${JSON.stringify(answer?.[name])}, but this job is for ${JSON.stringify(value)}.`);
  if (answer.complete !== true) refuse('The answer is not marked "complete": true. Release the job if its worker stopped.');
  if (!Number.isInteger(answer.exitCode)) refuse('The answer needs the exit code of the command.');
  if (typeof answer.host !== 'string' || !answer.host.trim() || typeof answer.evidence !== 'string' || !answer.evidence.trim()) refuse('The answer needs "host" and "evidence".');
  const result = { state: 'finished', why: null, check: check.id, task: claim.task, turn, worker: claim.worker, host: answer.host, evidence: answer.evidence, exitCode: answer.exitCode, startedAt: claim.at, finishedAt: Date.now(), seconds: null, environment: { host: answer.host }, tree };
  if (check.report) {
    const cases = answer.cases && typeof answer.cases === 'object' ? answer.cases : {};
    const partial = answer.partial !== false;
    result.report = { complete: Object.keys(cases).length > 0, why: Object.keys(cases).length ? null : 'the answer lists no faults', partial, cases, ...compareFaults(before(), cases, { full: !check.targeted && !partial }) };
  }
  return result;
}
