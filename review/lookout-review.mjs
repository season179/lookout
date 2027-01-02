#!/usr/bin/env node
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs';
import { homedir, hostname } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { briefOf } from './lib/brief.mjs';
import { candidateOf, commitOf, diffOf, distance, git, isAncestor, openRepo, requireClean, withSnapshot } from './lib/git.mjs';
import { impactOf } from './lib/impact.mjs';
import { gapsInputs, isPosition } from './lib/gaps.mjs';
import { acquire, compareFaults, drive, environmentNow, environmentOf, jobStore, knownFaults, lastTurn, lifeOf, resultFrom, startWorker, stillValid, teaches, work } from './lib/jobs.mjs';
import { inputResolver, keyOf, loadPlan, selectChecks } from './lib/plan.mjs';
import { replay, replayText } from './lib/replay.mjs';
import { callersOf, chainOf, choosePrior, contributorsOf, decideScope, identity, isIndependent, ledgerOf, parseVerdict, readinessOf, recurringTopics, reviewsOf } from './lib/review.mjs';
import { Refusal, createExclusive, digest, isInside, plural, readJson, realPath, refuse, sha256, short } from './lib/util.mjs';

const SCRIPT = fileURLToPath(import.meta.url);
const USAGE = `Usage: lookout-review.mjs COMMAND [options]

  select   Show the focused checks that the current edits affect. Runs nothing.
  run      Run or reuse focused checks. --stage final runs the final checks after approval.
  handoff  Write the brief, the full diff and its hash for one independent reviewer. The first review
           covers the full diff. A contained repair needs a verdict on the change since then.
  record   Save a reviewer's structured verdict, or that the review was cancelled or partial.
  status   Show what still blocks the candidate. Exit 0 means ready, 3 means not ready.
  claim    Reserve a check for another agent or machine. finish saves its answer.
  release  Give up a reservation, or a job that no longer runs. It never stops work. Needs --reason.
  verify   Check a handoff folder against the repository, with the reviews that it builds on.
  replay   Measure a saved case: time, repeats, recurring topics, one recommendation.

Common options: --repo DIR (default .)  --task NAME  --plan FILE  --base SHA  --head SHA (must be HEAD)
                --state DIR  --json
run:      --stage focused|final  --only ID  --background  --jobs N  --retry REASON
handoff:  --contributor COMPANY:MODEL (repeat)  --reviewer COMPANY:MODEL  --explain ID=TEXT (repeat)
          --full (ask for a full review)  --inline (put the patch in the brief)
record:   --handoff ID  --executed COMPANY:MODEL --result FILE | --cancelled REASON | --partial REASON
claim:    --check ID  --worker LABEL       finish: --job JOB --result FILE       release: --job JOB --reason TEXT
verify:   --bundle DIR                     replay: FILE...

It never approves a change, cancels a review, or runs a command that is not in your plan.`;

const OPTIONS = {
  repo: { type: 'string', default: '.' }, task: { type: 'string' }, plan: { type: 'string' }, base: { type: 'string' }, head: { type: 'string', default: 'HEAD' },
  state: { type: 'string' }, json: { type: 'boolean' }, help: { type: 'boolean', short: 'h' },
  stage: { type: 'string', default: 'focused' }, only: { type: 'string', multiple: true }, background: { type: 'boolean' }, jobs: { type: 'string', default: '4' }, retry: { type: 'string' },
  contributor: { type: 'string', multiple: true, default: [] }, reviewer: { type: 'string' }, explain: { type: 'string', multiple: true, default: [] }, full: { type: 'boolean' }, inline: { type: 'boolean' },
  handoff: { type: 'string' }, executed: { type: 'string' }, result: { type: 'string' }, cancelled: { type: 'string' }, partial: { type: 'string' },
  check: { type: 'string' }, worker: { type: 'string' }, job: { type: 'string' }, reason: { type: 'string' }, bundle: { type: 'string' },
};
const need = (value, name) => (value?.trim?.() ? value : refuse(`Give --${name}.`));

function open(options) {
  const repo = openRepo(options.repo);
  const root = realPath(options.state ?? process.env.LOOKOUT_REVIEW_STATE ?? join(process.env.XDG_STATE_HOME ?? join(homedir(), '.local/state'), 'lookout-review'));
  if (isInside(root, repo.top) || isInside(root, repo.common)) refuse('Keep the state folder outside the repository.');
  const home = join(root, repo.id);
  if (!/^[A-Za-z0-9][\w.-]{0,63}$/.test(need(options.task, 'task'))) refuse('A task name has letters, digits, ".", "-" and "_".');
  const folder = join(home, 'tasks', options.task);
  const events = () => {
    const log = join(folder, 'events');
    const names = existsSync(log) ? readdirSync(log).filter((name) => name.endsWith('.json')).sort() : [];
    return names.map((name, index) => {
      if (Number(name.slice(0, -5)) !== index + 1) refuse(`The record of task ${options.task} has a gap at ${index + 1}.`);
      return readJson(join(log, name));
    });
  };
  /** Adds one event. If another process was faster, the event is built again on the new state. */
  const append = (build) => {
    for (;;) {
      const seen = events();
      const event = { ...build(seen), at: Date.now() };
      if (createExclusive(join(folder, 'events', `${String(seen.length + 1).padStart(6, '0')}.json`), event)) return event;
    }
  };
  return { repo, root, folder, events, append, task: options.task, jobs: (key) => join(folder, 'jobs', key) };
}

const changedFrom = (repo, base, snapshot) => {
  const before = new Map(git(repo.top, ['ls-tree', '-r', '-z', base]).split('\0').filter(Boolean).map((line) => {
    const [meta, path] = [line.slice(0, line.indexOf('\t')), line.slice(line.indexOf('\t') + 1)];
    const [mode, , blob] = meta.split(' ');
    return [path, `${mode} ${blob}`];
  }));
  return [...new Set([...before.keys(), ...snapshot.files.keys()])].filter((path) => before.get(path) !== snapshot.files.get(path)).sort();
};
const checksNow = (ctx, plan, { base, head }, use = (value) => value) =>
  withSnapshot(ctx.repo, (snapshot) => {
    const resolver = inputResolver(plan, snapshot);
    const seen = new Map();
    const inputs = (check) => seen.get(check.id) ?? seen.set(check.id, resolver(check)).get(check.id);
    const changed = changedFrom(ctx.repo, base, snapshot);
    const { selected, uncovered } = selectChecks(plan, inputs, changed);
    const key = (check) => keyOf(check, inputs(check), snapshot, { base, head, outside: check.gaps ? gapsInputs(check.gaps, resolve(ctx.repo.top, check.cwd ?? '.'), `Check ${check.id}`) : {} });
    /** A missing file from outside the repository stops only the check that needs it. */
    const found = (check) => {
      try {
        return { key: key(check) };
      } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        return { key: null, unclear: error.message };
      }
    };
    return use({ changed, selected, uncovered, inputs, key, found, tree: snapshot.tree });
  });

const ago = (ms) => (ms < 90_000 ? `${Math.round(ms / 1000)} s` : `${Math.round(ms / 60_000)} min`);
const faultsOf = (ctx, { suite }) => (suite ? ledgerOf(ctx.events()).faults.filter((event) => event.suite === suite) : []);
const saveFaults = (ctx, check, result, job) => {
  if (teaches(result)) ctx.append(() => ({ kind: 'faults', suite: check.suite, check: check.id, job, cases: result.report.cases, ids: result.report.ids }));
};
/** What decides if a saved result still counts. `known` holds every fault outcome that this task saw. */
const rulesOf = (ctx, plan, check) => ({ now: Date.now(), maxAgeHours: plan.maxAgeHours, retired: plan.retired[check.suite], known: knownFaults(faultsOf(ctx, check)) });
/** What Git says about a saved review: see `chainOf`. */
const linkFacts = (repo, candidate, contributors, seen = new Map()) => (item) => seen.get(item.id) ?? seen.set(item.id, factsOf(repo, candidate, contributors, item)).get(item.id);
function factsOf(repo, candidate, contributors, item) {
  const gives = (hash, from, to) => {
    try {
      return sha256(diffOf(repo, from, to)) === hash;
    } catch (error) {
      if (error instanceof Refusal) return false;
      throw error;
    }
  };
  const ancestor = isAncestor(repo, item.head, candidate.head);
  return {
    inHistory: ancestor, reachable: ancestor || item.patchSha256 === candidate.patchSha256,
    distance: ancestor ? distance(repo, item.head, candidate.head) : 0,
    patchOk: gives(item.patchSha256, item.base, item.head) && (item.review.verdict.scope === 'full' || Boolean(item.prior && gives(item.deltaSha256, item.prior.head, item.head))),
    independent: isIndependent(item.review.executed, contributors),
  };
}
/** The saved state of one check for the content that is there now. */
function stateOf(ctx, plan, check, { key, unclear }) {
  const base = { id: check.id, key, targeted: check.targeted, ok: false };
  if (!key) return { ...base, state: 'cannot run', why: unclear };
  const store = jobStore(ctx.jobs(key));
  const last = lastTurn(store);
  if (!last) return { ...base, state: 'not run', why: null };
  const { turn, claim, result } = last;
  const shared = { ...base, job: `${key}/${turn}`, worker: claim.worker };
  if (!result) {
    const life = lifeOf(claim);
    if (life === 'dead') return { ...shared, state: 'crashed', why: 'its worker ended without a result' };
    const log = store.path(`${turn}.log`);
    const quiet = existsSync(log) ? `, last output ${ago(Date.now() - statSync(log).mtimeMs)} ago` : '';
    return { ...shared, state: 'running', why: `for ${ago(Date.now() - claim.at)}${quiet}${claim.worker ? `, by ${claim.worker}` : life === 'alive' ? '' : `, ${life}`}` };
  }
  const rules = rulesOf(ctx, plan, check);
  const verdict = stillValid(check, result, { environment: environmentNow(check, ctx.repo.top), tree: ctx.tree, ...rules });
  const failedBefore = Array.from({ length: turn - 1 }, (_, index) => index + 1).some((item) => {
    const old = store.read(`${item}.result`);
    return old?.state === 'finished' && old.exitCode !== 0;
  });
  const cases = Object.values(result.report?.cases ?? {});
  const faults = result.report && compareFaults(rules.known, result.report.cases, { full: !check.targeted && !result.report.partial, retired: rules.retired });
  return {
    ...shared, ...verdict, why: verdict.why ?? (failedBefore ? 'an earlier run on the same inputs failed' : null),
    seconds: result.seconds, log: result.log, reused: result.tree !== undefined && result.tree !== ctx.tree,
    faults: cases.length ? { caught: cases.filter((item) => item === 'killed').length, gaps: faults.gaps.length, uncovered: cases.filter((item) => item === 'uncovered').length, lost: faults.lost, notRun: faults.notRun } : undefined,
  };
}

function look(ctx, plan, options) {
  const candidate = candidateOf(ctx.repo, need(options.base, 'base'), options.head);
  const now = checksNow(ctx, plan, candidate, ({ selected, uncovered, found, tree }) => ({
    uncovered, tree,
    focused: selected.map(({ check, inputs, reason }) => ({ check, at: found(check), reason, files: inputs.files, whole: inputs.whole })),
    finals: plan.checks.filter((check) => check.stage === 'final').map((check) => ({ check, at: found(check) })),
  }));
  ctx.tree = now.tree;
  let uncleanWhy = null;
  try {
    requireClean(ctx.repo, candidate.head, now.tree);
  } catch (error) {
    if (!(error instanceof Refusal)) throw error;
    uncleanWhy = error.message;
  }
  const focused = now.focused.map(({ check, at, ...rest }) => ({ ...stateOf(ctx, plan, check, at), ...rest }));
  const finals = now.finals.map(({ check, at }) => stateOf(ctx, plan, check, at));
  const ledger = ledgerOf(ctx.events());
  const last = reviewsOf(ledger, candidate).at(-1);
  const chain = last && chainOf(ledger.handoffs, last, candidate.base, linkFacts(ctx.repo, candidate, contributorsOf(ledger.handoffs)));
  return { candidate, uncleanWhy, focused, finals, ledger, chain, uncovered: now.uncovered, readiness: readinessOf({ candidate, ledger, chain, focused, finals, uncleanWhy }) };
}
const plain = ({ files, whole, ...check }) => check;

async function run(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const limit = Number(options.jobs);
  if (!Number.isInteger(limit) || limit < 1) refuse('--jobs must be a whole number from 1.');
  if (options.retry !== undefined) need(options.retry, 'retry');
  if (!['focused', 'final'].includes(options.stage)) refuse('--stage must be focused or final.');
  for (const id of options.only ?? []) if (!plan.checks.some((check) => check.id === id && check.stage === options.stage)) refuse(`The plan has no ${options.stage} check ${id}.`);
  const base = commitOf(ctx.repo, need(options.base, 'base'));
  const head = commitOf(ctx.repo, 'HEAD');
  let chosen;
  if (options.stage === 'final') {
    const { readiness } = look(ctx, plan, { ...options, head: 'HEAD' });
    if (!readiness.finalsAllowed) refuse(`Final checks wait for green focused checks and an independent approval of ${short(head)}:\n- ${readiness.blockers.join('\n- ')}`);
    chosen = plan.checks.filter((check) => check.stage === 'final');
  } else {
    if (!isAncestor(ctx.repo, base, head)) refuse(`Base ${base} is not an ancestor of ${head}.`);
    chosen = options.only ? plan.checks.filter((check) => check.stage === 'focused') : checksNow(ctx, plan, { base, head }).selected.map(({ check }) => check);
  }
  if (options.only) chosen = chosen.filter((check) => options.only.includes(check.id));
  const job = { top: ctx.repo.top, state: ctx.root, task: ctx.task, plan: plan.file, planSha256: plan.sha256, base, head, retry: options.retry, named: Boolean(options.only) };
  const active = new Set();
  const stopAll = () => active.forEach((worker) => worker.stop());
  if (!options.background) for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, stopAll);
  const one = async (check) => {
    const worker = startWorker(SCRIPT, { ...job, check: check.id });
    active.add(worker);
    let message = await worker.next();
    if (message.state === 'claimed' && !options.background) {
      const store = jobStore(ctx.jobs(message.key));
      await worker.next();
      // The file is the record. A message can be lost when the worker ends.
      const result = store.read(`${message.turn}.result`);
      message = result ? { state: 'done', result, key: message.key, turn: message.turn } : { state: 'crashed', why: 'the worker ended without a result' };
    }
    active.delete(worker);
    worker.release();
    const done = message.result && stillValid(check, message.result, { environment: message.result.environment, tree: message.result.tree, ...rulesOf(ctx, plan, check) });
    const action = { claimed: 'started', done: 'ran', reused: 'reused', running: 'already running', blocked: 'not repeated' }[message.state] ?? message.state;
    return { id: check.id, action, job: message.key && `${message.key}/${message.turn}`, ok: done?.ok ?? null, state: done?.state ?? (message.state === 'claimed' ? 'running' : message.state), why: message.why ?? message.life ?? done?.why ?? null, seconds: message.result?.seconds ?? null, log: message.result?.log ?? null, repaired: message.result?.report?.repaired ?? [] };
  };
  const queue = [...chosen];
  const results = [];
  await Promise.all(Array.from({ length: options.background ? chosen.length : Math.min(limit, chosen.length) }, async () => {
    while (queue.length) results.push(await one(queue.shift()));
  }));
  results.sort((a, b) => chosen.findIndex((check) => check.id === a.id) - chosen.findIndex((check) => check.id === b.id));
  const green = results.every((item) => item.ok);
  const next = options.stage === 'final' || options.background || !green ? null : 'The focused checks are green. Commit, then write the handoff. The independent verdict and the final checks are still pending.';
  const lines = results.map((item) => `${item.ok ? 'ok  ' : item.ok === null ? '... ' : 'FAIL'} ${item.id}: ${item.action}${item.state && !item.ok ? `, ${item.state}` : ''}${item.why ? ` (${item.why})` : ''}${item.action === 'ran' ? ` in ${item.seconds.toFixed(1)} s` : ''}${item.repaired.length ? `. Now caught: ${item.repaired.join(', ')}` : ''}${item.ok === false && item.log ? `\n     log: ${item.log}` : ''}`);
  return { data: { stage: options.stage, head, results, green }, text: [...(lines.length ? lines : ['The change affects no focused check.']), ...(next ? [next] : [])].join('\n'), code: green ? 0 : options.background && results.every((item) => item.ok !== false && !['crashed', 'refused', 'blocked'].includes(item.state)) ? 0 : 3 };
}

async function worker() {
  const job = await new Promise((done) => process.once('message', done));
  let sent = Promise.resolve();
  const tell = (message) => {
    if (process.connected) sent = new Promise((done) => process.send(message, done));
  };
  try {
    const ctx = open({ repo: job.top, state: job.state, task: job.task });
    const plan = loadPlan(job.plan, ctx.repo);
    if (plan.sha256 !== job.planSha256) refuse('The plan changed after this command started.');
    const check = plan.checks.find((item) => item.id === job.check);
    const lookNow = () => {
      if (check.stage === 'final') requireClean(ctx.repo, job.head);
      const now = checksNow(ctx, plan, job, ({ key, tree }) => ({ key: key(check), tree }));
      return { ...now, top: ctx.repo.top, environment: environmentOf(check, ctx.repo.top) };
    };
    const reuse = (result, same, { environment, tree }) => {
      const verdict = stillValid(check, result, { environment, tree, ...rulesOf(ctx, plan, check) });
      // A reason repeats a failed check, or a passed one that the lead named.
      if (verdict.ok && !(job.named && job.retry && same)) return { state: 'reused' };
      if (job.retry && same) return { state: 'rerun' };
      const moved = !result.worker && Object.keys(environment).some((name) => environment[name] !== result.environment[name]);
      if (!['failed', 'incomplete'].includes(verdict.state) || moved) return { state: 'rerun' };
      return { state: 'blocked', why: `${verdict.why}. The inputs are the same. Fix them, or use --retry REASON` };
    };
    await work({
      check, look: lookNow, folder: ctx.jobs, reuse, base: job.base, head: job.head, task: job.task, retry: job.retry, tell,
      history: () => faultsOf(ctx, check), onSaved: (result, key) => saveFaults(ctx, check, result, `${key}/${result.turn}`),
    });
  } catch (error) {
    tell({ state: error instanceof Refusal ? 'refused' : 'crashed', why: error.message });
  }
  await sent;
  // End what the check left behind. This process leads its own group.
  try {
    process.kill(-process.pid, 'SIGKILL');
  } catch {
    process.exit();
  }
}

function handoff(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const seen = ctx.events().length;
  const now = look(ctx, plan, options);
  if (now.uncleanWhy) refuse(now.uncleanWhy);
  const { candidate, ledger, focused, finals } = now;
  if (now.readiness.approved && !options.full) refuse(`${reviewsOf(ledger, candidate).at(-1).id} already approved this exact content. Use --full to ask for another full review.`);
  const blocked = focused.filter((check) => !check.ok && check.state !== 'running');
  if (blocked.length) refuse(`These focused checks are not green. Run them before the handoff:\n- ${blocked.map((check) => `${check.id}: ${check.state}${check.why ? `, ${check.why}` : ''}`).join('\n- ')}`);
  if (!options.contributor.length) refuse('Name everyone who wrote this candidate with --contributor COMPANY:MODEL (human:NAME for a person).');
  const contributors = options.contributor.map((item) => identity(item).text);
  const reviewer = identity(need(options.reviewer, 'reviewer')).text;
  const all = [...new Set([...contributorsOf(ledger.handoffs), ...contributors])].sort();
  if (!isIndependent(reviewer, all)) refuse(`${reviewer} is not independent. These models contributed: ${all.join(', ')}.`);
  const waiting = ledger.handoffs.filter((item) => !item.review);
  if (waiting.length) refuse(`Review ${waiting[0].id} has no result yet. Record its verdict, or record it with --cancelled REASON.`);
  const explain = Object.fromEntries(options.explain.map((item) => {
    const at = item.indexOf('=');
    const id = item.slice(0, at);
    if (at < 1 || !ledger.findings.some((finding) => finding.id === id)) refuse(`--explain needs the ID of a saved finding, such as ID=TEXT. Got ${item}.`);
    return [id, item.slice(at + 1)];
  }));
  const { prior, links, skipped } = choosePrior(ledger.handoffs, candidate.base, linkFacts(ctx.repo, candidate, all));
  const impact = prior ? impactOf(ctx.repo, plan, prior.head, candidate.head) : { delta: [], areas: [] };
  // A check proves something about a file only if the file is in its known inputs. The same "covers" name is no proof,
  // and a check that depends on every file, because its inputs are unclear, is none either.
  const coverage = focused.filter((check) => !check.whole || !check.ok).flatMap((check) => {
    const paths = impact.delta.map((change) => change.path).filter((path) => check.files.has(path));
    return paths.length ? [{ id: check.id, paths, ok: check.ok, why: check.why ?? check.state, caught: check.faults?.caught ?? 0, notRun: check.faults?.notRun ?? 0 }] : [];
  });
  const asked = ledger.handoffs.filter((item) => item.review?.verdict?.needsFull && item.number > (prior?.number ?? 0)).map((item) => ({ id: item.id, why: item.review.verdict.needsFull }));
  const decision = decideScope({ prior, skipped, ...impact, coverage, open: ledger.open.length, asked });
  if (options.full && decision.scope === 'delta') Object.assign(decision, { scope: 'full', reasons: ['The lead asked for a full review.'] });
  const { scope } = decision;
  const callers = scope === 'delta' ? callersOf(impact.delta) : [];
  const deltaPatch = prior ? diffOf(ctx.repo, prior.head, candidate.head) : null;
  const topics = recurringTopics(ledger.handoffs.filter((item) => item.review?.status === 'complete').map((item) => ({ at: item.id, findings: item.review.verdict.findings })));
  const chain = links.map(({ id, number, base, head, patchSha256, deltaSha256, prior: behind, review }) => ({
    id, number, base, head, patchSha256, deltaSha256, prior: behind,
    review: { status: review.status, executed: review.executed, replySha256: review.replySha256, verdict: { scope: review.verdict.scope, verdict: review.verdict.verdict } },
  }));
  let brief;
  const event = ctx.append((events) => {
    if (events.length !== seen) refuse('The task changed while this brief was written. Run the command again.');
    const number = ledger.handoffs.length + 1;
    const value = {
      kind: 'handoff', number, id: `h${number}-${candidate.head.slice(0, 8)}-${randomBytes(3).toString('hex')}`,
      base: candidate.base, head: candidate.head, tree: candidate.tree, patchSha256: candidate.patchSha256, contributors, allContributors: all, reviewer, planSha256: plan.sha256,
      prior: prior && { id: prior.id, head: prior.head, patchSha256: prior.patchSha256 }, deltaSha256: deltaPatch && sha256(deltaPatch), ...decision, callers, asked: ledger.open.map((item) => item.id),
    };
    brief = briefOf({ handoff: value, candidate, chain, skipped, impact, ledger, focused, finals, uncovered: now.uncovered, topics, explain, deltaPatch, inline: options.inline });
    return { ...value, briefSha256: sha256(brief) };
  });
  const folder = join(ctx.folder, 'handoffs', event.id);
  mkdirSync(folder, { recursive: true, mode: 0o700 });
  const save = (name, content) => writeFileSync(join(folder, name), content, { mode: 0o600, flag: 'wx' });
  save('full.patch', candidate.patch);
  if (prior) save('delta.patch', deltaPatch);
  save('brief.md', brief);
  save('handoff.json', `${JSON.stringify({ ...event, chain, seal: digest({ ...event, chain }) }, null, 1)}\n`);
  return {
    data: { ...event, folder, brief: join(folder, 'brief.md'), patch: join(folder, 'full.patch'), chain, skipped, focused: focused.map(plain), finals: finals.map(plain), topics },
    text: `Ready for review: ${event.id}. The independent verdict and the final checks are pending.
Brief (send it as the task text): ${join(folder, 'brief.md')}
Full diff: ${join(folder, 'full.patch')}
SHA-256: ${event.patchSha256}
Scope: ${scope === 'delta' ? `only the change since ${prior.id}, ${plural(event.asked.length, 'open finding')} and ${plural(callers.length, 'caller')}. Earlier reviews cover the rest` : `the full diff. ${decision.reasons[0]}`}`,
  };
}

function record(ctx, options) {
  const id = need(options.handoff, 'handoff');
  const given = ['result', 'cancelled', 'partial'].filter((name) => options[name] !== undefined);
  if (given.length !== 1) refuse('Give exactly one of --result, --cancelled or --partial.');
  let reply;
  if (options.result) reply = existsSync(options.result) ? readFileSync(options.result, 'utf8') : refuse(`There is no reply at ${options.result}.`);
  const event = ctx.append((events) => {
    const ledger = ledgerOf(events);
    const handoff = ledger.handoffs.find((item) => item.id === id) ?? refuse(`Task ${ctx.task} has no handoff ${id}.`);
    if (handoff.review) refuse(`${id} already has a result.`);
    const basic = { kind: 'verdict', handoff: id };
    if (!reply) return { ...basic, status: given[0], reason: need(options[given[0]], given[0]) };
    const verdict = parseVerdict(reply, (name) => ledger.findings.find((finding) => finding.id === name)?.severity === 'optional');
    for (const name of ['handoff', 'base', 'head', 'patchSha256']) {
      const expected = name === 'handoff' ? id : handoff[name];
      if (verdict[name] !== expected) refuse(`The verdict is for ${name} ${verdict[name]}, but this handoff has ${expected}. If the reviewer got a newer revision, write a new handoff for it.`);
    }
    const executed = identity(need(options.executed, 'executed')).text;
    const unknown = verdict.resolved.find((item) => !ledger.findings.some((finding) => finding.id === item.id));
    if (unknown) refuse(`The verdict resolves ${unknown.id}, which is not a saved finding.`);
    const change = verdict.scope === 'delta' && handoff.scope === 'delta';
    if (change && verdict.deltaSha256 !== handoff.deltaSha256) refuse(`The verdict is for a change with SHA-256 ${verdict.deltaSha256}, but this handoff has ${handoff.deltaSha256}.`);
    const missed = handoff.asked.filter((name) => !verdict.resolved.some((item) => item.id === name));
    const unread = change ? handoff.callers.filter((path) => !verdict.callers.includes(path)) : [];
    const reason = !isIndependent(executed, contributorsOf(ledger.handoffs)) ? `${executed} shares a company with a contributor`
      : verdict.needsFull ? `the reviewer asks for a full review: ${verdict.needsFull}`
      : !verdict.complete ? 'the reviewer did not mark it complete'
        : verdict.scope !== 'full' && !change ? `it does not cover the ${handoff.scope === 'full' ? 'full diff' : 'change'}`
          : verdict.pending.length ? `the reviewer still had work: ${verdict.pending[0]}`
            : !verdict.evidence.length ? 'it has no evidence'
              : missed.length ? `it does not answer ${missed.join(', ')}`
                : unread.length ? `it does not cover the callers ${unread.join(', ')}` : null;
    return { ...basic, status: reason ? 'partial' : 'complete', reason, executed, verdict, replySha256: sha256(reply) };
  });
  const complete = event.status === 'complete';
  return {
    data: event, code: complete || !reply ? 0 : 3,
    text: complete
      ? `Saved a complete review of ${id}: ${event.verdict.verdict === 'approve' ? 'approved' : `changes requested, ${plural(event.verdict.findings.filter((item) => item.severity === 'blocking').length, 'new blocking finding')}`}.`
      : `Saved ${id} as ${event.status}: ${event.reason}. It does not count as a review.`,
  };
}

function status(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const now = look(ctx, plan, options);
  const { readiness, candidate } = now;
  const head = readiness.ready ? 'Ready' : readiness.approved ? 'Approved, not ready' : readiness.reviewable ? 'Open for review, not ready' : 'Not ready';
  return {
    data: { base: candidate.base, head: candidate.head, tree: candidate.tree, patchSha256: candidate.patchSha256, ...readiness, coverage: now.chain ?  { broken: now.chain.broken, reviews: now.chain.links.map((item) => ({ id: item.id, scope: item.review.verdict.scope, head: item.head, reviewer: item.review.executed })) } : null, focused: now.focused.map(plain), finals: now.finals.map(plain), uncovered: now.uncovered },
    text: [`${head}: ${short(candidate.head)} against ${short(candidate.base)}`, ...readiness.blockers.map((item) => `- ${item}`),
      ...(readiness.approved ? [`Reviewed: ${now.chain.links.map((item) => `${item.id} covers ${item.review.verdict.scope === 'full' ? `the full diff to ${short(item.head)}` : `the change from ${short(item.prior.head)} to ${short(item.head)}`}`).join('; ')}`] : []),
      ...[...now.focused, ...now.finals].filter((item) => item.ok).map((item) => `ok ${item.id}${item.reused ? ', from an earlier run on the same inputs' : ''}${item.worker ? `, reported by ${item.worker}` : ''}${item.why ? `, ${item.why}` : ''}`)].join('\n'),
    code: readiness.ready ? 0 : 3,
  };
}

function select(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const base = commitOf(ctx.repo, need(options.base, 'base'));
  const head = commitOf(ctx.repo, 'HEAD');
  return checksNow(ctx, plan, { base, head }, ({ changed, selected, uncovered, found, tree }) => {
    ctx.tree = tree;
    const { faults } = ledgerOf(ctx.events());
    const repair = plan.checks.filter((check) => check.report && check.stage === 'final')
      .map(({ suite }) => ({ suite, faults: Object.entries(knownFaults(faults.filter((event) => event.suite === suite))).filter(([, outcome]) => !['killed', 'uncovered'].includes(outcome)).map(([name]) => name) }))
      .filter((item) => item.faults.length);
    const checks = selected.map(({ check, inputs, reason }) => ({ id: check.id, reason, state: stateOf(ctx, plan, check, found(check)).state, files: inputs.files.size, wide: inputs.whole ? inputs.why : null }));
    return {
      data: { changed, checks, uncovered, repair },
      text: [plural(changed.length, 'changed file'), ...checks.map((item) => `${item.id}: ${item.state}. Affected by ${item.reason}${item.wide ? `. Depends on every file, because ${item.wide}` : ''}`),
        ...(uncovered.length ? [`No focused check covers: ${uncovered.join(', ')}`] : []),
        ...repair.map((item) => `Not caught yet in ${item.suite}: ${item.faults.join(', ')}. Name them in a targeted check first.`)].join('\n'),
    };
  });
}

function claim(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const check = plan.checks.find((item) => item.id === options.check) ?? refuse(`The plan has no check ${options.check}.`);
  const label = need(options.worker, 'worker');
  if (check.gaps?.options['gaps-of'] || check.gaps?.names.some(isPosition)) refuse(`Name the faults of ${check.id} with --only and their keys. Another machine has no such gap list, and an id such as price.ts:M3 can mean another fault there.`);
  const now = look(ctx, plan, options);
  if (now.uncleanWhy) refuse(now.uncleanWhy);
  if (check.stage === 'final' && !now.readiness.finalsAllowed) refuse(`Final checks wait:\n- ${now.readiness.blockers.join('\n- ')}`);
  const { base, head, tree } = now.candidate;
  const key = checksNow(ctx, plan, { base, head }, (found) => found.key(check));
  const value = { check: check.id, task: ctx.task, worker: label, host: hostname(), at: Date.now(), token: randomBytes(8).toString('hex'), head, tree };
  const got = drive(acquire(value, (result) => (stillValid(check, result, { environment: environmentNow(check, ctx.repo.top), tree, ...rulesOf(ctx, plan, check) }).ok ? { state: 'reused' } : { state: 'rerun' })), jobStore(ctx.jobs(key)));
  if (got.state !== 'claimed') return { data: { state: got.state, job: `${key}/${got.turn}` }, text: `${check.id} is ${got.state === 'reused' ? 'already green on this content' : `already running (${got.owner.worker ?? got.life})`}. Do not start it again.`, code: 3 };
  const answer = { token: value.token, check: check.id, head, tree, complete: true, exitCode: 0, host: '', evidence: '', ...(check.report ? { partial: false, cases: {} } : {}) };
  return {
    data: { state: 'claimed', job: `${key}/${got.turn}`, argv: check.argv, answer },
    text: `Reserved ${check.id} for ${label}.
Job: ${key}/${got.turn}
Command, in ${check.cwd ?? 'the repository root'} at ${head}: ${JSON.stringify(check.argv.map((part) => part.replace('{base}', base).replace('{head}', head)))}${check.report ? '\nPut the path of a new folder or file for the report in place of {report}.' : ''}
Ask the worker to return this JSON with its real exit code, host and evidence${check.report ? ', and one outcome for each fault' : ''}:
${JSON.stringify(answer, null, 1)}`,
  };
}
const jobOf = (ctx, name) => {
  const [, key, turn] = /^([0-9a-f]{64})\/(\d+)$/.exec(need(name, 'job')) ?? refuse('A job looks like KEY/NUMBER.');
  const store = jobStore(ctx.jobs(key));
  const value = store.read(`${turn}.claim`) ?? refuse(`There is no job ${name}.`);
  return { key, turn: Number(turn), store, claim: value };
};
const ended = (store, turn) => (store.read(`${turn}.result`).state === 'released' ? 'That job was released.' : 'That job already has a result.');
function finish(ctx, options) {
  const plan = loadPlan(options.plan, ctx.repo);
  const { key, turn, store, claim: value } = jobOf(ctx, options.job);
  if (!value.worker) refuse('That job runs on this machine and saves its own result.');
  const check = plan.checks.find((item) => item.id === value.check) ?? refuse(`The plan has no check ${value.check}.`);
  const result = resultFrom(check, readJson(need(options.result, 'result')) ?? refuse('There is no such result file.'), {
    claim: value, turn, tree: value.tree, head: value.head, history: () => faultsOf(ctx, check),
  });
  if (!store.create(`${turn}.result`, result)) refuse(ended(store, turn));
  saveFaults(ctx, check, result, options.job);
  const verdict = stillValid(check, result, { tree: value.tree, ...rulesOf(ctx, plan, check) });
  return { data: { job: options.job, key, ...verdict }, text: `Saved ${check.id}, reported by ${value.worker}: ${verdict.state}${verdict.why ? `, ${verdict.why}` : ''}.`, code: verdict.ok ? 0 : 3 };
}
function release(ctx, options) {
  const reason = need(options.reason, 'reason');
  const { turn, store, claim: value } = jobOf(ctx, options.job);
  const life = lifeOf(value);
  if (store.read(`${turn}.result`)) refuse(ended(store, turn));
  if (life === 'alive') refuse(`${value.check} still runs here as process ${value.pid}. A release never stops work. Wait for its result, or stop it yourself with "kill ${value.pid}". Then it saves its result as cancelled.`);
  if (life === 'its process ended, but a child still runs') refuse(`The worker of ${value.check} ended, but a child still runs in process group ${value.pid}. Wait until it ends. Then the work is free without a release.`);
  if (life.startsWith('unclear')) refuse(`Process ${value.pid} has the number of the worker of ${value.check}, but another start time. Look at it with "ps -o pid,lstart,command -p ${value.pid}". If it is this check, wait until it ends. If it is another program, delete ${store.path('')} to free the work.`);
  if (!store.create(`${turn}.result`, { state: 'released', why: reason, check: value.check, task: ctx.task, turn, finishedAt: Date.now(), life })) refuse(ended(store, turn));
  return { data: { released: options.job }, text: `Released ${value.check} (${life}).` };
}

/** Checks a handoff folder. It finds a change by accident or by one side. It does not prove who wrote the folder. */
function verify(options) {
  const repo = openRepo(options.repo);
  const folder = resolve(need(options.bundle, 'bundle'));
  const { seal, ...saved } = readJson(join(folder, 'handoff.json')) ?? refuse(`${folder} has no handoff.json.`);
  const candidate = candidateOf(repo, saved.base, saved.head);
  const problems = [];
  const has = (name, hash) => existsSync(join(folder, name)) && sha256(readFileSync(join(folder, name))) === hash;
  const check = (problem, holds) => {
    try {
      if (!holds()) problems.push(problem);
    } catch (error) {
      if (!(error instanceof Refusal || error instanceof TypeError)) throw error;
      problems.push(`${problem} ${error instanceof Refusal ? error.message : 'handoff.json is damaged.'}`);
    }
  };
  check('handoff.json was changed after the handoff.', () => digest(saved) === seal);
  check('The repository gives another diff.', () => candidate.patchSha256 === saved.patchSha256);
  check('The repository gives another tree.', () => candidate.tree === saved.tree);
  check('full.patch does not match its hash.', () => has('full.patch', saved.patchSha256));
  check('brief.md does not match its hash.', () => has('brief.md', saved.briefSha256));
  if (saved.prior) check('The change since the earlier review does not match its hash.', () => has('delta.patch', saved.deltaSha256) && sha256(diffOf(repo, saved.prior.head, saved.head)) === saved.deltaSha256);
  if (saved.scope === 'delta') {
    let why = 'the saved chain is damaged';
    check('The earlier reviews do not cover the rest. Ask for a full review.', () => {
      const [first] = saved.chain;
      why = !first || first.id !== saved.prior.id || first.head !== saved.prior.head || first.patchSha256 !== saved.prior.patchSha256 ? 'the earlier review is missing or different'
        : chainOf(saved.chain, first, saved.base, linkFacts(repo, candidate, saved.allContributors)).broken;
      return !why;
    });
    if (why) problems.push(`Reason: ${why}.`);
  }
  const at = commitOf(repo, 'HEAD');
  if (at !== saved.head) problems.push(`The worktree is at ${short(at)}, so this handoff is not for the current revision.`);
  else check('The worktree does not hold exactly this revision.', () => (requireClean(repo, saved.head), true));
  return { data: { handoff: saved.id, scope: saved.scope, fresh: !problems.length, problems }, text: problems.length ? problems.join('\n') : `${saved.id} is fresh: ${short(saved.head)}, ${saved.scope === 'delta' ? `the change since ${short(saved.prior.head)}, and the chain of reviews behind it holds` : 'the full diff'}`, code: problems.length ? 3 : 0 };
}

async function main() {
  const [command, ...rest] = process.argv.slice(2);
  if (command === '_work' && process.send) return worker();
  const { values: options, positionals } = parseArgs({ args: rest, options: OPTIONS, allowPositionals: true });
  const commands = { select, run, handoff, record, status, claim, finish, release };
  if (!command || command === 'help' || command.startsWith('-') || options.help) return console.log(USAGE);
  if (command !== 'replay' && positionals.length) refuse(`Unexpected argument ${positionals[0]}.`);
  if (command !== 'replay' && options.head !== 'HEAD') {
    const repo = openRepo(options.repo);
    const [named, at] = [commitOf(repo, options.head), commitOf(repo, 'HEAD')];
    if (named !== at) refuse(`--head names ${short(named)}, but the worktree is at ${short(at)}. Every command reads the worktree, so check out that commit first.`);
  }
  let out;
  if (command === 'replay') {
    if (!positionals.length) refuse('Give at least one case file.');
    const cases = positionals.map((file) => replay(readJson(file) ?? refuse(`There is no case at ${file}.`)));
    out = { data: cases, text: cases.map(replayText).join('\n\n') };
  } else if (command === 'verify') out = verify(options);
  else if (Object.hasOwn(commands, command)) out = await commands[command](open(options), options);
  else refuse(`Unknown command ${command}. Use --help.`);
  process.stdout.write(`${options.json ? JSON.stringify(out.data, null, 1) : out.text}\n`);
  process.exitCode = out.code ?? 0;
}
main().catch((error) => {
  const expected = error instanceof Refusal || error.code?.startsWith?.('ERR_PARSE_ARGS');
  console.error(expected ? `Refused: ${error.message}` : error.stack);
  process.exitCode = expected ? 2 : 1;
});
